"""Decode recorded picture and sound, and flag continuity issues for a human review."""

import argparse
from collections import Counter, defaultdict
from contextlib import closing
from dataclasses import dataclass
from datetime import datetime
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
import tempfile

from . import catalog, hasher, media


def timecode_frames(value, fps):
    """Convert a SMPTE timecode to frames since midnight, including drop-frame."""
    match = re.fullmatch(r"(\d\d):(\d\d):(\d\d)([:;])(\d\d\d?)", value or "")
    if not match or not fps:
        return None
    h, m, s, sep, f = match.groups()
    h, m, s, f = map(int, (h, m, s, f))
    rate = round(fps)
    if h >= 24 or m >= 60 or s >= 60 or f >= rate:
        return None
    minutes = h * 60 + m
    total = (minutes * 60 + s) * rate + f
    if sep == ";":
        if rate not in (30, 60, 120) or abs(fps - rate * 1000 / 1001) > 0.005:
            return None
        drop = rate // 15
        if minutes % 10 and not s and f < drop:
            return None
        total -= drop * (minutes - minutes // 10)
    return total


def _tc_follows(previous, current, frames, fps):
    first, second = timecode_frames(previous, fps), timecode_frames(current, fps)
    if first is None or second is None:
        return False
    last = timecode_frames(f"23:59:59{';' if ';' in previous else ':'}{round(fps) - 1:02}", fps)
    return last is not None and (first + frames) % (last + 1) == second


def sequence(name):
    folder, base = os.path.split(name.upper())
    if match := re.fullmatch(r"(.+_)(\d{3,5})\.R3D", base):
        return (folder, match[1], "RED"), int(match[2]), 1
    if match := re.fullmatch(r"(G[HXPL])(\d{2})(\d{4})\.MP4", base):
        return (folder, match[1], match[3]), int(match[2]), 1 if match[1] in ("GH", "GX") else 0
    if match := re.fullmatch(r"GOPR(\d{4})\.MP4", base):
        return (folder, "GP", match[1]), 0, 0
    if match := re.fullmatch(r"(.*?)(\d{3,})\.(DPX|EXR|DNG|ARI|ARX)", base):
        return (folder, match[1], match[3]), int(match[2]), None
    return None


def _plural(count, singular):
    return f"{count} {singular}" if count == 1 else f"{count} {singular}s"


def _number(value):
    try:
        n = float(value)
        return n if math.isfinite(n) else 0.0
    except (ValueError, TypeError):
        return 0.0


@dataclass
class StreamCheck:
    count: int = 0
    last_pts: float | None = None
    last_duration: float = 0
    seconds: float = 0
    last_tc: str = ""
    last_tc_index: int = 0
    gaps: int = 0
    errors: int = 0
    tc_errors: int = 0

    def frame(self, fields, fps):
        self.count += 1
        if _number(fields.get("decode_error_flags")):
            self.errors += 1
        duration = _number(fields.get("duration_time"))
        stamp = fields.get("best_effort_timestamp_time")
        if stamp and stamp != "N/A":
            pts = _number(stamp)
            if (self.last_pts is not None and self.last_duration > 0
                    and abs(pts - self.last_pts - self.last_duration) > max(0.002, self.last_duration * 0.45)):
                self.gaps += 1
            self.last_pts = pts
        self.last_duration = duration or (1 / fps if fps and fields.get("media_type") == "video" else 0)
        self.seconds += duration
        tc = fields.get("tag:timecode")
        if tc and fps:
            if self.last_tc and not _tc_follows(self.last_tc, tc, self.count - self.last_tc_index, fps):
                self.tc_errors += 1
            self.last_tc, self.last_tc_index = tc, self.count

    def findings(self, info):
        kind = info["codec_type"]
        prefix = f"{kind.capitalize()} stream {info['index']}"
        if not self.count:
            return [f"{prefix} has no decodable frames."]
        issues = []
        if self.errors:
            issues.append(f"{prefix} has {_plural(self.errors, 'damaged frame')}.")
        if self.gaps:
            issues.append(f"{prefix} has {_plural(self.gaps, 'timestamp gap')}.")
        if self.tc_errors:
            issues.append(f"{prefix} has {_plural(self.tc_errors, 'timecode jump')}.")
        declared = int(_number(info.get("nb_frames")))
        duration = _number(info.get("duration"))
        if kind == "video" and declared and self.count != declared:
            issues.append(f"{prefix} decoded {self.count} of {declared} declared frames.")
        if self.seconds and duration - self.seconds > max(0.1, self.last_duration * 2):
            issues.append(f"{prefix} ends {duration - self.seconds:.2f} s before its declared duration.")
        return issues


def decode(path, fps):
    """Stream frame records to keep memory bounded for long takes."""
    command = [
        "ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-err_detect", "explode",
        "-show_entries", "frame=media_type,stream_index,best_effort_timestamp_time,duration_time,"
        "decode_error_flags:frame_tags=timecode:stream=index,codec_type,duration,nb_frames",
        "-of", "compact", path,
    ]
    frames = defaultdict(StreamCheck)
    streams, errors = [], []
    with tempfile.TemporaryFile() as messages, subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=messages, text=True, errors="replace") as process:
        try:
            for line in process.stdout:
                fields = line.strip().split("|")
                values = dict(item.split("=", 1) for item in fields[1:] if "=" in item)
                if fields[0] == "frame" and values.get("media_type") in ("video", "audio"):
                    frames[values["stream_index"]].frame(values, fps)
                elif fields[0] == "stream" and values.get("codec_type") in ("video", "audio"):
                    streams.append(values)
        finally:
            if sys.exc_info()[0] is not None and process.poll() is None:
                process.terminate()
        rc = process.wait()
        messages.seek(0)
        errors.extend(line[:240] for line in messages.read(3072).decode(errors="replace").splitlines()[:3]
                      if line.strip())
    if rc or not streams:
        errors.append("No complete picture or audio decode. Check the media in the camera software.")
    count = 0
    for info in streams:
        stream = frames[info["index"]]
        errors.extend(stream.findings(info))
        if info["codec_type"] == "video" and not count:
            count = stream.count
    return errors, count, bool(streams and any(f.count for f in frames.values()))


@dataclass
class Result:
    uid: str
    name: str
    path: str
    probe: dict
    findings: list
    status: str
    frames: int = 0
    mismatch: bool = False

    def flag(self, note):
        self.findings.append(note)
        if self.status == "Passed":
            self.status = "Check"

    @property
    def fps(self):
        return _number((self.probe.get("video") or {}).get("fps"))


def check(row, path, expected_fps=None):
    result = Result(row["id"], row["relative"], path or "", catalog.metadata(row), [], "Untested")
    if not path or not os.path.isfile(path):
        result.status = "Offline"
        result.flag("The recorded copy is offline or missing.")
        return result
    try:
        before = os.stat(path)
        if (before.st_size != row["bytes"] or (row["digest"]
                and hasher.hash_file(path, ["xxh64"])["xxh64"] != row["digest"])):
            result.status = "Check"
            result.mismatch = True
            result.flag("This file differs from its original receipt. Recheck the drive before handoff.")
            return result
        probe = media.probe(path)
        if probe:
            result.probe = catalog._metadata(probe)
        fps = result.fps
        if os.path.splitext(path)[1].lower() in (".r3d", ".braw", ".ari", ".arx", ".arri"):
            result.flag("Use the camera decoder for a full RAW check. Only the recorded bytes were checked.")
            return result
        findings, result.frames, decoded = decode(path, fps)
        if decoded:
            result.status = "Passed"
        for issue in findings:
            result.flag(issue)
        if not row["digest"]:
            result.flag("No original checksum was recorded for this clip.")
        if expected_fps and fps and abs(fps - expected_fps) > 0.005:
            result.flag(f"Recorded at {fps:g} fps. Project expects {expected_fps:g} fps.")
        tc = result.probe.get("timecode")
        if tc and fps and timecode_frames(tc, fps) is None:
            result.flag(f"Invalid starting timecode {tc}.")
        if hasher.file_identity(before) != hasher.file_identity(os.stat(path)):
            result.flag("File changed during the check. Scan it again.")
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        result.flag(f"Could not finish the media check. {exc}")
    return result


def continuity(results):
    groups = defaultdict(dict)
    rates, formats = Counter(), Counter()
    for item in results:
        member = sequence(item.name)
        if member:
            group, index, first = member
            groups[group, first][index] = item
        video = item.probe.get("video")
        if video and item.fps and item.frames:
            rates[item.fps] += 1
            formats[(video.get("codec"), video.get("width"), video.get("height"))] += 1
    for (_, first), parts in groups.items():
        previous, prior_index = None, None
        for index, item in sorted(parts.items()):
            expected = prior_index + 1 if previous else first
            if expected is not None and index > expected:
                missing = f"number {expected}" if expected == index - 1 else f"numbers {expected} through {index - 1}"
                item.flag(f"Missing segment or frame {missing}.")
            elif previous and previous.frames and item.fps and previous.fps == item.fps:
                a, b = previous.probe.get("timecode"), item.probe.get("timecode")
                if a and b and not _tc_follows(a, b, previous.frames, previous.fps):
                    item.flag(f"Timecode jumps after {os.path.basename(previous.name)}.")
            previous, prior_index = item, index
    common_format = formats.most_common(1)[0][0] if len(formats) > 1 else None
    common_rate = rates.most_common(1)[0][0] if len(rates) > 1 else None
    if common_format is None and common_rate is None:
        return
    for item in results:
        video = item.probe.get("video")
        if not video or not item.frames:
            continue
        fmt = (video.get("codec"), video.get("width"), video.get("height"))
        if common_format is not None and fmt != common_format:
            item.flag("This roll mixes codecs or frame sizes. Confirm the format change.")
        if common_rate is not None and item.fps != common_rate:
            item.flag("Frame rate differs from other clips on this roll.")


def save(db, result):
    with db:
        db.execute("""INSERT INTO reviews (id,status,findings,checked,checkedPath,probe)
            VALUES (?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET
            status=excluded.status, findings=excluded.findings, checked=excluded.checked,
            checkedPath=excluded.checkedPath, probe=excluded.probe""",
                   (result.uid, result.status, json.dumps(result.findings),
                    datetime.now().astimezone().isoformat(timespec="seconds"),
                    result.path, json.dumps(result.probe, allow_nan=False)))


def scan(db, run, root, clip=None, expected_fps=None, notify=None, *, selected_path=None):
    ids = [r[0] for r in db.execute("SELECT id FROM clips WHERE run=? ORDER BY relative", (run.lower(),))]
    if not ids or (clip and clip not in ids):
        raise ValueError("Refresh the catalog and select a recorded copy.")
    if clip:
        ids = [clip]
    reviewed = []
    for i, uid in enumerate(ids, 1):
        row = catalog.find(db, uid)
        if notify:
            notify("progress", f"{i} of {len(ids)} · {row['relative']}")
        location = next((c for c in catalog.copies(db, row, path=selected_path if clip else None)
                         if c["root"] == root and (clip or c["run"] == row["run"])), None)
        result = check(row, location["path"] if location and location["online"] else None, expected_fps)
        if notify and result.mismatch:
            notify("mismatch", os.path.relpath(result.path, root))
        reviewed.append(result)
    if not clip:
        continuity(reviewed)
    for result in reviewed:
        save(db, result)
    return reviewed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run")
    parser.add_argument("--root", required=True)
    parser.add_argument("--clip")
    parser.add_argument("--path")
    parser.add_argument("--expected-fps", type=float)
    args = parser.parse_args()

    def emit(event, text):
        print(json.dumps(dict(event=event, text=text)), flush=True)

    try:
        with closing(catalog.connect()) as db:
            results = scan(db, args.run, args.root, args.clip, args.expected_fps, emit,
                           selected_path=args.path)
        counts = Counter(item.status for item in results)
        parts = [f"{counts[status]} {label}" for status, label in (
            ("Passed", "passed"), ("Check", "need review"),
            ("Untested", "untested"), ("Offline", "offline")) if counts[status]]
        emit("complete", "QC finished · " + (" · ".join(parts) or "0 clips"))
        return 0
    except KeyboardInterrupt:
        return 130
    except (OSError, sqlite3.Error, ValueError) as exc:
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

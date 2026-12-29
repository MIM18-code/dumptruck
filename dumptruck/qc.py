"""Decode recorded picture and sound, and flag continuity issues for a human review."""

import argparse
from array import array
from bisect import bisect_right
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from dataclasses import dataclass, field, replace
from datetime import datetime
import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

from . import catalog, hasher, macio, media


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


def frame_timecode(start, index, fps):
    """The timecode `index` frames after `start`, or elapsed time without one."""
    first = timecode_frames(start, fps)
    if first is None:
        seconds = index / fps if fps else 0
        return f"{int(seconds // 3600)}:{int(seconds // 60 % 60):02}:{seconds % 60:05.2f}"
    rate, sep = round(fps), ";" if ";" in start else ":"
    total = first + index
    if sep == ";":
        drop = rate // 15
        ten = rate * 600 - drop * 9
        tens, rest = divmod(total, ten)
        total += drop * 9 * tens
        if rest >= rate * 60:
            total += drop * (1 + (rest - rate * 60) // (rate * 60 - drop))
    seconds, frames = divmod(total, rate)
    return f"{seconds // 3600 % 24:02}:{seconds // 60 % 60:02}:{seconds % 60:02}{sep}{frames:02}"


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
    stamps: array = field(default_factory=lambda: array("q"))

    def frame(self, fields, fps):
        self.count += 1
        if fields.get("media_type") == "video":
            try:
                self.stamps.append(int(fields.get("best_effort_timestamp")))
            except (TypeError, ValueError):
                pass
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


# Editors decode these through VideoToolbox on a Mac. FFmpeg's own decoders
# accept some damaged ProRes frames that Apple's decoder refuses.
APPLE_CODECS = {"prores", "h264", "hevc"}
REJECTED = "that Apple's decoder rejects"
# Apple's decoder refuses a damaged ProRes frame on some Macs and draws it on
# others: an M5 Max refused nine frames, and an M1 Ultra drew eight of them.
# So ProRes frames are also checked bit by bit, the same way on every Mac.
DAMAGED = "with damaged picture data"


# FFmpeg can lose the drive partway, report this and still exit 0.
READ_FAILED = b"Error during demuxing"


def _apple_pass(path, index, running=None):
    """Return the timestamps Apple's decoder produced, or None if it cannot run.

    The process joins `running` so another thread can stop it.

    The format filter accepts only VideoToolbox frames. Without it FFmpeg
    falls back to its own decoder and a clip nobody checked would pass.
    """
    with tempfile.TemporaryDirectory() as folder:
        stats = os.path.join(folder, "frames")
        with subprocess.Popen(
            ["ffmpeg", "-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe",
             "-copyts", "-max_error_rate", "1",
             "-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld",
             "-i", path, "-map", f"0:{index}", "-vf", "format=videotoolbox_vld",
             "-fps_mode", "passthrough", "-stats_enc_pre", stats,
             "-stats_enc_pre_fmt", "{ptsi}", "-f", "null", "-"],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) as done:
            if running is not None:
                running.append(done)
            try:
                errors = done.communicate()[1]
            except BaseException:
                done.kill()
                raise
        try:
            with open(stats) as lines:
                stamps = array("q", (int(line) for line in lines if line.strip()))
        except FileNotFoundError:
            stamps = array("q")
    if READ_FAILED in errors:
        return None
    refused = b"Decoding error" in errors or b"Error submitting packet" in errors
    if (done.returncode or not stamps) and not refused:
        return None
    if done.returncode and stamps:
        return None  # It stopped partway, so the frames after that are unknown.
    return stamps


def _prores_checker():
    """prores-check sits beside ffmpeg in the app, or in a checkout's build folder."""
    checkout = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    return (shutil.which("prores-check")
            or shutil.which("prores-check", path=os.path.join(checkout, "DumptruckApp", ".build", "release")))


def _prores_walk(path, index):
    """Check the compressed data of every frame in a ProRes stream.

    Returns (frame timestamps in file order, positions of damaged frames), or
    None if the check did not finish. Every packet holds one whole frame.
    """
    checker = _prores_checker()
    if not checker:
        return None
    with tempfile.TemporaryDirectory() as folder:
        listing, messages = os.path.join(folder, "packets"), os.path.join(folder, "messages")
        copy = ["-map", f"0:{index}", "-c", "copy", "-f"]
        with open(messages, "wb") as errors, subprocess.Popen(
                ["ffmpeg", "-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe", "-copyts",
                 "-i", path, *copy, "data", "pipe:1", *copy, "framecrc", listing],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=errors) as reader:
            walk = subprocess.run([checker], stdin=reader.stdout, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True)
        with open(messages, "rb") as errors:
            if reader.returncode or walk.returncode or READ_FAILED in errors.read():
                return None
        stamps, starts, total = [], [], 0
        with open(listing) as lines:
            for line in lines:
                if line.startswith("#"):
                    continue
                _, _, pts, _, size = line.split(",")[:5]
                stamps.append(int(pts) if pts.strip().lstrip("-").isdigit() else None)
                starts.append(total)
                total += int(size)
    *frames, last = (line.split() for line in walk.stdout.splitlines())
    if last != ["done", str(total)]:
        return None
    # A packet is sound only if a sound frame starts exactly where it does and
    # nothing inside it was reported.
    sound = {int(at) for verdict, at, *_ in frames if verdict == "ok"}
    known = set(starts)
    damaged = {bisect_right(starts, int(at)) - 1 for verdict, at, *_ in frames
               if verdict == "bad" or int(at) not in known}
    damaged.update(i for i, at in enumerate(starts) if at not in sound)
    return stamps, sorted(damaged)


def _clock(info, first, start_tc, fps):
    """The timecode and rate for a stream. The clip's own describe only its first picture."""
    if first:
        return start_tc, fps
    top, _, bottom = info.get("avg_frame_rate", "").partition("/")
    return None, _number(top) / (_number(bottom) or 1)


def _at(frames, start_tc, fps):
    where = ", ".join(frame_timecode(start_tc, i, fps) for i in frames[:8])
    if len(frames) > 8:
        where += f" and {len(frames) - 8} more"
    return f", at {where}" if where else ""


NOT_WALKED = "was not checked for damaged picture data"


def prores_findings(path, info, start_tc, fps, stream=None):
    """Run the bit check and Apple's decoder together. Returns (issues, notes, frames).

    The frames come from the file's own packets. The software decode's
    `stream` stands in only if the bit check could not run.
    """
    index, issues, notes, running = info["index"], [], [], []
    with ThreadPoolExecutor(1) as pool:
        apple = pool.submit(_apple_pass, path, index, running)
        try:
            walked = _prores_walk(path, index)
            seen = apple.result()
        except BaseException:  # Stop must not wait for the rest of a long clip.
            while not apple.done():
                for process in running:
                    process.kill()
                time.sleep(0.05)
            raise
    refused = set()
    if walked is None:
        notes.append(f"Video stream {index} {NOT_WALKED}. The check did not finish. Check the clip again.")
    else:
        stamps, damaged = walked
        refused = {stamps[i] for i in damaged}
        if damaged:
            issues.append(f"Video stream {index} has {_plural(len(damaged), 'frame')} of {len(stamps)} {DAMAGED}"
                          f"{_at(damaged, start_tc, fps)}. Resolve and Final Cut can fail to render there.")
        stream = StreamCheck()
        for stamp in stamps:
            stream.frame({"media_type": "video", "best_effort_timestamp": stamp}, 0)
    if stream is None or not stream.count:
        return issues, notes, 0
    more, unchecked = apple_findings(path, info, stream, start_tc, fps, seen, refused)
    return issues + more, notes + unchecked, stream.count


def apple_findings(path, info, stream, start_tc, fps, seen, known=frozenset()):
    """Compare Apple's decoder with the recorded frames, frame by frame.

    `seen` is the first pass. `known` holds the timestamps of frames already
    reported as damaged. Returns (issues, notes). A note does not change the
    clip's status.
    """
    prefix = f"Video stream {info['index']}"
    total = stream.count
    unchecked = f"{prefix} was not checked with Apple's decoder. This Mac could not run it for this format."
    if seen is None:
        return [], [unchecked]
    placed = len(stream.stamps) == total and len(set(stream.stamps)) == total
    if (set(seen) | known >= set(stream.stamps) if placed
            else len(seen) + len(known) >= total):
        return [], []
    # A busy or reset media engine can drop frames too. Only report frames
    # that two separate passes refuse.
    again = _apple_pass(path, info["index"])
    if again is None:
        return [f"{prefix} gave different results in two passes of Apple's decoder. Check the clip again."], []
    if placed:
        decoded = set(seen) | set(again) | known
        bad = [i for i, stamp in enumerate(sorted(stream.stamps)) if stamp not in decoded]
        count = len(bad)
    else:
        bad, count = [], total - len(known) - max(len(seen), len(again))
    if count <= 0:
        return [f"{prefix} gave different results in two passes of Apple's decoder. Check the clip again."], []
    return [f"{prefix} has {_plural(count, 'frame')} of {total} {REJECTED}{_at(bad, start_tc, fps)}"
            ". Resolve and Final Cut can fail to render there."], []


def decode(path, fps, start_tc=None, *, video_codec=None):
    """Stream frame records to keep memory bounded for long takes.

    Returns (issues, notes, video frame count, whether anything decoded).
    """
    # ffprobe defaults to one decoder thread. Split each ProRes frame into
    # slices, keeping frame order and error reporting on the same timeline.
    # The probe identifies only the first video stream.
    threads = (["-threads:v:0", "0", "-thread_type:v:0", "slice"]
               if video_codec == "prores" else [])
    command = [
        "ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-err_detect", "explode",
        *threads,
        "-show_entries", "frame=media_type,stream_index,best_effort_timestamp,best_effort_timestamp_time,"
        "duration_time,decode_error_flags:frame_tags=timecode:"
        "stream=index,codec_type,codec_name,duration,nb_frames,avg_frame_rate",
        "-of", "compact", path,
    ]
    frames = defaultdict(StreamCheck)
    streams, errors, notes = [], [], []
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
    count, pictures = 0, 0
    for info in streams:
        stream = frames[info["index"]]
        errors.extend(stream.findings(info))
        if info["codec_type"] == "video" and not count:
            count = stream.count
        pictures += info["codec_type"] == "video"
        if info["codec_type"] == "video" and stream.count and info.get("codec_name") in APPLE_CODECS:
            clock = _clock(info, pictures == 1, start_tc, fps)
            if info["codec_name"] == "prores":
                issues, unchecked, _ = prores_findings(path, info, *clock, stream)
            else:
                issues, unchecked = apple_findings(path, info, stream, *clock,
                                                   _apple_pass(path, info["index"]))
            # Apple's decoder does not support every format, so its absence is
            # a note. The ProRes check runs on any Mac: without it, no pass.
            errors.extend(issues + [note for note in unchecked if NOT_WALKED in note])
            notes.extend(note for note in unchecked if NOT_WALKED not in note)
    return errors, notes, count, bool(streams and any(f.count for f in frames.values()))


def prores_streams(path):
    """Each ProRes stream's index, rate and declared frame count, from the header."""
    done = subprocess.run(
        ["ffprobe", "-v", "error", "-protocol_whitelist", "file,pipe", "-select_streams", "V",
         "-show_entries", "stream=index,codec_name,nb_frames,avg_frame_rate", "-of", "json", path],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    streams = json.loads(done.stdout or b"{}").get("streams", [])
    return [dict(s, first=s is streams[0]) for s in streams if s.get("codec_name") == "prores"]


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
    compared: bool = False  # a quick check read the checksum of a file that held still
    comparison_failed: bool = False

    def flag(self, note):
        self.findings.append(note)
        if self.status == "Passed":
            self.status = "Check"

    @property
    def unstable(self):
        return catalog.CHANGED in self.findings or catalog.UNWATCHED in self.findings

    @property
    def fps(self):
        return _number((self.probe.get("video") or {}).get("fps"))


def _begin_check(path, watch):
    # HFS+ and FAT can keep both timestamps across a change. Keep a vnode
    # watch alive from the first read through the final checksum comparison.
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    try:
        watch.include(fd)
        watch.track(fd, source=True)
        return os.fstat(fd)
    finally:
        os.close(fd)


def _file_warning(before, path, watch):
    try:
        after = os.stat(path)
    except OSError:
        return catalog.CHANGED
    if hasher.file_identity(before) != hasher.file_identity(after):
        return catalog.CHANGED
    issue = watch.issue()
    if issue == watch.UNAVAILABLE:
        return catalog.UNWATCHED
    return catalog.CHANGED if issue else None


def _finish_check(result, before, path, watch):
    if warning := _file_warning(before, path, watch):
        result.status = "Check"
        result.flag(warning)
    return result


def check(row, path, expected_fps=None):
    result = Result(row["id"], row["relative"], path or "", catalog.metadata(row), [], "Untested")
    if not path or not os.path.isfile(path):
        result.status = "Offline"
        result.flag("The recorded copy is offline or missing.")
        return result
    watch = macio.WriteWatch()
    try:
        before = _begin_check(path, watch)
        if (before.st_size != row["bytes"] or (row["digest"]
                and hasher.hash_file(path, ["xxh64"])["xxh64"] != row["digest"])):
            result.status = "Check"
            result.mismatch = True
            result.flag(catalog.DIFFERS)
            return result
        probe = media.probe(path)
        if probe:
            result.probe = catalog._metadata(probe)
        fps = result.fps
        if os.path.splitext(path)[1].lower() in (".r3d", ".braw", ".ari", ".arx", ".arri"):
            result.flag("Use the camera decoder for a full RAW check. Only the recorded bytes were checked.")
            return _finish_check(result, before, path, watch)
        findings, notes, result.frames, decoded = decode(
            path, fps, result.probe.get("timecode"),
            video_codec=((probe or {}).get("video") or {}).get("codec"))
        if decoded:
            result.status = "Passed"
        for issue in findings:
            result.flag(issue)
        _finish_check(result, before, path, watch)
        if row["digest"] and not result.unstable and any(REJECTED in issue or DAMAGED in issue for issue in findings):
            result.flag(catalog.BAD_ON_CARD)
        result.findings.extend(notes)
        if not row["digest"]:
            result.flag("No original checksum was recorded for this clip.")
        if expected_fps and fps and abs(fps - expected_fps) > 0.005:
            result.flag(f"Recorded at {fps:g} fps. Project expects {expected_fps:g} fps.")
        tc = result.probe.get("timecode")
        if tc and fps and timecode_frames(tc, fps) is None:
            result.flag(f"Invalid starting timecode {tc}.")
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        result.flag(f"Could not finish the media check. {exc}")
    finally:
        watch.close()
    return result


def quick_check(row, path):
    """Check only the picture data of a ProRes clip. The status is "" for other clips.

    This skips the software decode and the sound. The checksum is compared only after a frame is
    rejected, to tell a damaged copy from a frame the camera wrote badly.
    """
    result = Result(row["id"], row["relative"], path or "", catalog.metadata(row), [], "Offline")
    if not path or not os.path.isfile(path):
        result.flag("The recorded copy is offline or missing.")
        return result
    result.status = "Untested"
    watch = macio.WriteWatch()
    try:
        before = _begin_check(path, watch)
        if before.st_size != row["bytes"]:
            result.status, result.mismatch = "Check", True
            result.flag(catalog.DIFFERS)
            return result
        if probe := media.probe(path):
            result.probe = catalog._metadata(probe)
        streams = prores_streams(path)
        # A movie file nobody can open might be ProRes, so it is not skipped.
        if not streams and (probe or os.path.splitext(path)[1].lower() not in (".mov", ".mxf")):
            result.status = ""
            return _finish_check(result, before, path, watch)
        issues, notes, total = [], [], 0
        for info in streams:
            found, unchecked, frames = prores_findings(
                path, info, *_clock(info, info["first"], result.probe.get("timecode"), result.fps))
            issues += found
            notes += unchecked
            total += frames
            declared = int(_number(info.get("nb_frames")))
            if not unchecked and declared > frames:
                issues.append(f"Video stream {info['index']} holds {frames} of {declared} declared frames.")
        # Keep the decoder's findings even when the next read hits a bad sector.
        result.findings = issues + notes
        if issues:
            result.status = "Check"
        if not total and not notes:
            result.flag("No readable frames. Check the media in the camera software.")
            return _finish_check(result, before, path, watch)
        matches = None
        if issues and row["digest"]:
            try:
                matches = hasher.hash_file(path, ["xxh64"])["xxh64"] == row["digest"]
            except OSError as exc:
                result.comparison_failed = True
                result.flag(f"Could not compare the checksum. {exc}")
                return _finish_check(result, before, path, watch)
        _finish_check(result, before, path, watch)
        if matches is not None:
            result.compared = not result.unstable
            if not matches:
                result.mismatch = True
                result.flag(catalog.DIFFERS)
            elif result.compared and any(REJECTED in issue or DAMAGED in issue for issue in issues):
                result.flag(catalog.BAD_ON_CARD)
        if not result.findings:
            result.status = "Quick pass"
            result.findings.append("Picture only. Sound, timecode and checksums were not checked.")
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        result.status = "Check"
        result.flag(f"Could not finish the quick check. {exc}")
    finally:
        watch.close()
    return result


def save_quick(db, row, result):
    """Keep a full QC result unless the quick check found something new."""
    if not result.status:
        return
    if result.status == "Check":
        if row["status"] == "Check" and row["checkedPath"] == result.path:
            stale = set()
            if result.compared:
                stale.update((catalog.DIFFERS, catalog.BAD_ON_CARD, catalog.CHANGED, catalog.UNWATCHED))
            if result.unstable or result.mismatch or result.comparison_failed:
                # Don't carry an earlier attribution to the camera into a check
                # that couldn't establish what was read from this copy.
                stale.update((catalog.BAD_ON_CARD, catalog.RECORDED, catalog.READ_ONCE_WRONG, catalog.READ_ERROR))
            result.findings += [note for note in json.loads(row["findings"])
                                if note not in result.findings and note not in stale]
    elif row["status"] not in ("", "Offline", "Quick pass"):
        return
    save(db, result)


# How each finding from continuity() starts.
_CONTINUITY = ("Missing segment or frame ", "Timecode jumps after ",
               "This roll mixes codecs or frame sizes.", "Frame rate differs from other clips on this roll.")


def save_interim(db, row, result):
    """Keep a finished clip if the roll check stops before continuity() runs."""
    kept = replace(result, findings=list(result.findings))
    for note in json.loads(row["findings"]):
        if note.startswith(_CONTINUITY):
            kept.flag(note)
    kept.findings.append("Roll continuity was not checked.")
    save(db, kept)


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


def scan(db, run, root, clip=None, expected_fps=None, notify=None, *, selected_path=None,
         quick=False):
    ids = [r[0] for r in db.execute("SELECT id FROM clips WHERE run=? ORDER BY relative", (run.lower(),))]
    if not ids or (clip and clip not in ids):
        raise ValueError("Refresh the catalog and select a recorded copy.")
    if clip:
        ids = [clip]
    reviewed = []
    for i, uid in enumerate(ids, 1):
        row = catalog.find(db, uid)
        if notify:
            notify("progress", f"{i} of {len(ids)}: {row['relative']}")
        location = next((c for c in catalog.copies(db, row, path=selected_path if clip else None)
                         if c["root"] == root and (clip or c["run"] == row["run"])), None)
        path = location["path"] if location and location["online"] else None
        result = quick_check(row, path) if quick else check(row, path, expected_fps)
        # What the card said still stands unless this copy changed or its frames are fine.
        if (answer := catalog.reread_answer(row)) and not result.mismatch \
                and not result.unstable and result.status in ("Check", "Untested", "Offline"):
            result.findings = [f for f in result.findings if f != catalog.BAD_ON_CARD] + [answer]
        if notify and result.mismatch:
            notify("mismatch", os.path.relpath(result.path, root))
        reviewed.append(result)
        if quick:
            save_quick(db, row, result)
        elif not clip:
            save_interim(db, row, result)
    if quick:
        return reviewed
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
    parser.add_argument("--quick", action="store_true",
                        help="check only the picture data, on ProRes clips")
    args = parser.parse_args()

    def emit(event, text, **more):
        print(json.dumps(dict(event=event, text=text, **more)), flush=True)

    try:
        with closing(catalog.connect()) as db:
            results = scan(db, args.run, args.root, args.clip, args.expected_fps, emit,
                           selected_path=args.path, quick=args.quick)
        counts = Counter(item.status for item in results)
        parts = [f"{counts[status]} {label}" for status, label in (
            ("Passed", "passed"), ("Quick pass", "passed"), ("Check", "need review"),
            ("Untested", "untested"), ("Offline", "offline"), ("", "not ProRes, skipped")) if counts[status]]
        emit("complete", ("Quick check finished: " if args.quick else "QC finished: ") + (", ".join(parts) or "0 clips"),
             clean=counts["Passed"] + counts["Quick pass"] > 0 and not (counts["Check"] or counts["Untested"] or counts["Offline"]))
        return 0
    except KeyboardInterrupt:
        return 130
    except (OSError, sqlite3.Error, ValueError) as exc:
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

"""Offline clip index. Receipts describe historical copies, never card clearance."""

import argparse
from contextlib import closing
import json
import math
import os
import sqlite3
import sys
import uuid

from . import media, receipts, report

_IMAGE_EXTS = {".dng", ".exr", ".dpx", ".tif", ".tiff", ".jpg", ".jpeg", ".png"}
MEDIA = media.MEDIA_EXTS | _IMAGE_EXTS
PAGE_SIZE = 60

# Phrases in clip check findings.
DIFFERS = "This file differs from its original receipt. Recheck the drive before handoff."
CHANGED = "File changed during the check. Scan it again."
UNWATCHED = "Could not watch the file for changes. Scan it again."
BAD_ON_CARD = ("This copy matches its offload checksum, so the frames were already bad when "
               "the card was read. Keep the card and check the original clip.")
# What a second look at the card found. It replaces BAD_ON_CARD.
RECORDED = ("The card returned the same data, so the frames were recorded damaged. "
            "Another offload will not fix them.")
READ_ONCE_WRONG = ("The frames were recorded damaged. One of two card reads returned bad data, "
                   "so try another reader or cable before the next offload.")
READ_ERROR = ("Read error. Two card reads did not match this copy. Keep the card, try another "
              "reader or cable, and offload the card again under a new name.")
NOT_COMPARED = "Not compared. "


def connect():
    root = receipts.home()
    root.mkdir(parents=True, exist_ok=True)
    path = root / "clips.sqlite3"
    if path.is_symlink():
        raise ValueError("The clip index must be a local file.")
    db = sqlite3.connect(path, timeout=10)
    db.row_factory = sqlite3.Row
    db.executescript("""
        PRAGMA foreign_keys = ON;
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS imports (
            path TEXT PRIMARY KEY, stamp TEXT NOT NULL, run TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS clips (
            id TEXT PRIMARY KEY, run TEXT NOT NULL, project TEXT NOT NULL,
            day TEXT NOT NULL, generated TEXT NOT NULL, label TEXT NOT NULL,
            camera TEXT NOT NULL, reel TEXT NOT NULL, relative TEXT NOT NULL,
            bytes INTEGER NOT NULL, digest TEXT NOT NULL, metadata TEXT NOT NULL,
            secondary INTEGER NOT NULL, search TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS clip_hash ON clips(digest,bytes);
        CREATE INDEX IF NOT EXISTS clip_run ON clips(run);
        CREATE INDEX IF NOT EXISTS clip_date ON clips(day DESC,generated DESC,relative);
        CREATE INDEX IF NOT EXISTS clip_repeat ON clips(relative,day,label,project);
        CREATE TABLE IF NOT EXISTS copies (
            id TEXT REFERENCES clips ON DELETE CASCADE,
            root TEXT NOT NULL, path TEXT NOT NULL, state TEXT NOT NULL,
            PRIMARY KEY(id,path)
        );
        CREATE TABLE IF NOT EXISTS reviews (
            id TEXT PRIMARY KEY, flagged INTEGER NOT NULL DEFAULT 0,
            notes TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT '',
            findings TEXT NOT NULL DEFAULT '[]', checked TEXT NOT NULL DEFAULT '',
            checkedPath TEXT NOT NULL DEFAULT '', probe TEXT NOT NULL DEFAULT '{}'
        );
    """)
    return db


def _text(value, limit=512):
    return value[:limit] if isinstance(value, str) else ""


def _metadata(probe):
    if not isinstance(probe, dict):
        return {}
    out = {}
    for field in ("timecode", "duration_s", "container", "video", "audio"):
        value = probe.get(field)
        if field in ("video", "audio"):
            if not isinstance(value, dict):
                continue
            value = {k: v for k, v in value.items() if k in
                     ("codec", "width", "height", "fps", "sample_rate", "channels", "bits")
                     and isinstance(v, (int, float, str))}
        elif field == "duration_s":
            if not isinstance(value, (int, float)):
                continue
        elif not isinstance(value, str):
            continue
        if isinstance(value, str):
            value = value[:256]
        if isinstance(value, (int, float, str, dict)):
            out[field] = value
    json.dumps(out, allow_nan=False)
    return out


def _stamp(path):
    st = path.stat()
    return f"{st.st_ino}/{st.st_size}/{st.st_mtime_ns}"


def refresh(db):
    """Backfill old jobs once. Notes stay attached when a receipt is reindexed."""
    known = dict(db.execute("SELECT path, stamp FROM imports"))
    skipped = 0
    for path in receipts.local_receipts():
        try:
            stamp = _stamp(path)
            if known.get(str(path)) == stamp:
                continue
            receipt = report.load_and_validate_receipt(path)
            if _stamp(path) != stamp:
                raise ValueError("Receipt changed during import.")
            with db:
                _import(db, path, stamp, receipt)
        except (ValueError, OSError, TypeError, KeyError, OverflowError, sqlite3.IntegrityError):
            skipped += 1
    return skipped


def _import(db, path, stamp, receipt):
    run = receipt["job_id"].lower()
    project = _text(receipt.get("project"))
    label = receipt["label"]
    generated = _text(receipt.get("generated"))
    day = _text(receipt.get("shoot_day")) or generated[:10]
    camera, reel = _text(receipt.get("camera")), _text(receipt.get("reel"))
    old = db.execute("SELECT run FROM imports WHERE path=?", (str(path),)).fetchone()
    if old and old[0] != run:
        raise ValueError("The receipt file changed while being read.")
    db.execute("DELETE FROM clips WHERE run=?", (run,))
    for item in receipt.get("files", []):
        relative = item["path"]
        if os.path.splitext(relative)[1].lower() not in MEDIA:
            continue
        digest = item.get("hashes", {}).get("xxh64", "")
        uid = str(uuid.uuid5(uuid.NAMESPACE_URL, f"dumptruck:{run}/{relative}/{digest}"))
        meta = _metadata(item.get("media"))
        copies = list(receipts.locations(receipt, item))
        if not copies:
            continue
        search = "\n".join([project, label, day, camera, reel, relative, digest,
                            _text(meta.get("timecode")), *(os.path.join(r, f) for r, f, _ in copies)])
        db.execute("INSERT INTO clips VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                   (uid, run, project, day, generated, label, camera, reel, relative,
                    item["size"], digest, json.dumps(meta), int(bool(receipt.get("secondary_of"))),
                    search.casefold()))
        db.executemany("INSERT INTO copies VALUES (?,?,?,?)",
                       [(uid, root, os.path.join(root, name), state) for root, name, state in copies])
    db.execute("INSERT OR REPLACE INTO imports VALUES (?,?,?)", (str(path), stamp, run))


_SELECT = """SELECT c.*, coalesce(r.flagged,0) AS flagged, coalesce(r.notes,'') AS notes,
    coalesce(r.status,'') AS status, coalesce(r.findings,'[]') AS findings,
    coalesce(r.checked,'') AS checked, coalesce(r.checkedPath,'') AS checkedPath,
    coalesce(r.probe,'{}') AS probe FROM clips c LEFT JOIN reviews r ON c.id=r.id"""


def find(db, uid, *, run="", project=None, day=None):
    row = db.execute(_SELECT + " WHERE c.id=?", (uid,)).fetchone()
    if row is None:
        raise ValueError("This clip is no longer in the catalog. Refresh the list.")
    if ((run and row["run"] != run.lower()) or (project is not None and row["project"] != project)
            or (day is not None and row["day"] != day)):
        raise ValueError("This clip is outside the requested project, day or roll.")
    return row


def metadata(row):
    return json.loads(row["probe"]) or json.loads(row["metadata"])


_CODEC_NAMES = {"prores": "ProRes", "h264": "H.264", "hevc": "HEVC", "dnxhd": "DNxHD"}


def facts(probe):
    parts = []
    video = probe.get("video")
    if isinstance(video, dict):
        parts.append(f'{video.get("width", "?")} × {video.get("height", "?")}, '
                     f'{_CODEC_NAMES.get(video.get("codec"), video.get("codec", "?"))}, {video.get("fps", "?")} fps')
    audio = probe.get("audio")
    if isinstance(audio, dict):
        parts.append(", ".join(str(s) for s in (
            audio.get("codec"), f'{audio.get("channels", "?")} ch',
            f'{audio.get("sample_rate", "?")} Hz',
            f'{audio["bits"]} bit' if audio.get("bits") else "") if s))
    seconds = probe.get("duration_s")
    if isinstance(seconds, (float, int)) and math.isfinite(seconds) and seconds > 0:
        parts.append(f"{seconds:.2f} s")
    return ", ".join(parts)[:1024]


def summary(row):
    probe = metadata(row)
    return {**{k: row[k] for k in ("id", "run", "project", "day", "camera", "reel", "label",
                                   "bytes", "relative", "status", "digest", "generated")},
            "timecode": _text(probe.get("timecode")), "spec": facts(probe),
            "flagged": bool(row["flagged"]), "secondary": bool(row["secondary"])}


def search(db, query="", run="", flagged=False, offset=0, issues=False, *, project=None, day=None):
    conditions, values = [], []
    if query.strip():
        term = query.strip().casefold()
        conditions.append("(instr(c.search,?) OR instr(lower(r.notes),?) OR instr(lower(r.probe),?))")
        values.extend([term, term, term])
    if run:
        conditions.append("c.run=?")
        values.append(run.lower())
    if project is not None:
        conditions.append("c.project=?")
        values.append(project)
    if day is not None:
        conditions.append("c.day=?")
        values.append(day)
    if flagged:
        conditions.append("r.flagged=1")
    if issues:
        conditions.append("r.status IN ('Check','Untested','Offline')")
    clause = " WHERE " + " AND ".join(conditions) if conditions else ""
    total = db.execute("SELECT COUNT(*) FROM clips c LEFT JOIN reviews r ON c.id=r.id" + clause,
                       values).fetchone()[0]
    rows = db.execute(_SELECT + clause + " ORDER BY c.day DESC,c.generated DESC,c.relative,c.id"
                      " LIMIT ? OFFSET ?", [*values, PAGE_SIZE, max(0, offset)])
    return dict(total=total, pageSize=PAGE_SIZE,
                rows=[{**summary(row), "repeated": _repeated(db, row)} for row in rows])


def _repeated(db, row):
    """Another offload lists this clip under the same roll, on this page or any other."""
    return db.execute("""SELECT 1 FROM clips WHERE day=? AND project=? AND label=? AND relative=?
                         AND secondary=? AND id<>? LIMIT 1""",
                      [row[k] for k in ("day", "project", "label", "relative", "secondary", "id")]).fetchone() is not None


def copies(db, row, *, path=None):
    matches = db.execute("""
        SELECT k.root,k.path,k.state,c.run,c.secondary,c.label AS roll,c.day FROM copies k JOIN clips c ON c.id=k.id
        WHERE c.id=? OR (c.digest=? AND c.bytes=? AND c.digest <> '')
        ORDER BY c.id=? DESC, c.generated DESC
    """, (row["id"], row["digest"], row["bytes"], row["id"]))
    seen = set()
    for loc in matches:
        if path is not None and loc["path"] != path:
            continue
        candidate = loc["path"]
        if candidate in seen:
            continue
        seen.add(candidate)
        connected = (os.path.isfile(candidate) and not os.path.islink(candidate)
                     and os.path.realpath(candidate) == candidate)
        yield {**dict(loc), "online": connected, "secondary": bool(loc["secondary"])}


def _suspect(row):
    """Damaged frames in a copy that was found to match its offload checksum."""
    findings = json.loads(row["findings"])
    return (not row["secondary"] and DIFFERS not in findings
            and CHANGED not in findings and UNWATCHED not in findings
            and (BAD_ON_CARD in findings or reread_answer(row) is not None))


def suspects(db, run):
    rows = db.execute(_SELECT + " WHERE c.run=? AND r.status='Check' ORDER BY c.relative", (run.lower(),))
    return [row for row in rows if _suspect(row)]


def reread_answer(row):
    """What the last reread of the card said about this clip, or None."""
    known = (RECORDED, READ_ONCE_WRONG, READ_ERROR)
    return next((line for line in json.loads(row["findings"]) if line in known), None)


def runs_with(db, row):
    """Every offload that recorded the same data. A folder of the card names it differently."""
    refresh(db)
    return [r["run"] for r in db.execute(
        "SELECT DISTINCT run FROM clips WHERE digest=? AND bytes=?", (row["digest"], row["bytes"]))]


def save_reread(db, uid, finding):
    with db:
        # Read again here: notes may have been saved during a long read.
        findings = [line for line in json.loads(find(db, uid)["findings"]) if not line.startswith(NOT_COMPARED)]
        if not finding.startswith(NOT_COMPARED):
            findings = [line for line in findings
                        if line not in (BAD_ON_CARD, RECORDED, READ_ONCE_WRONG, READ_ERROR)]
        db.execute("UPDATE reviews SET findings=? WHERE id=?", (json.dumps([*findings, finding]), uid))


def detail(db, uid, **scope):
    row = find(db, uid, **scope)
    damaged = [r["id"] for r in suspects(db, row["run"])]
    return dict(clip=summary(row), notes=row["notes"], findings=json.loads(row["findings"]),
                suspect=uid in damaged, suspects=len(damaged),
                checked=row["checked"], checkedPath=row["checkedPath"], copies=list(copies(db, row)))


def annotate(db, uid, flag=None, notes=None, **scope):
    """Save a flag, notes or both. None leaves what is saved."""
    if notes is not None and len(notes.encode("utf-8")) > 8192:
        raise ValueError("Notes are limited to 8 KB.")
    flag = None if flag is None else int(flag)
    with db:
        # The catalog may have refreshed since the caller resolved a name.
        # Check the receipt and write the note in the same transaction.
        if not db.in_transaction:
            db.execute("BEGIN IMMEDIATE")
        find(db, uid, **scope)
        db.execute("""INSERT INTO reviews (id,flagged,notes) VALUES (:id,coalesce(:flag,0),coalesce(:notes,''))
            ON CONFLICT(id) DO UPDATE SET flagged=coalesce(:flag,flagged), notes=coalesce(:notes,notes)""",
                   {"id": uid, "flag": flag, "notes": notes})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    lookup = actions.add_parser("search")
    lookup.add_argument("--query", default="")
    lookup.add_argument("--flagged", action="store_true")
    lookup.add_argument("--issues", action="store_true")
    lookup.add_argument("--offset", type=int, default=0)
    show = actions.add_parser("show")
    show.add_argument("id")
    save = actions.add_parser("note")
    save.add_argument("id")
    save.add_argument("--flag", choices=["on", "off"])
    save.add_argument("--notes")
    for command in (lookup, show, save):
        command.add_argument("--run", default="")
        command.add_argument("--day")
        command.add_argument("--project")
    args = parser.parse_args()
    scope = dict(run=args.run, project=args.project, day=args.day)
    try:
        with closing(connect()) as db:
            if args.action == "search":
                skipped = refresh(db)
                result = search(db, args.query, flagged=args.flagged, offset=args.offset, issues=args.issues, **scope)
                result["skipped"] = skipped
            else:
                if args.action == "note":
                    annotate(db, args.id, args.flag and args.flag == "on", args.notes, **scope)
                result = detail(db, args.id, **scope)
            print(json.dumps(result, allow_nan=False), flush=True)
        return 0
    except (OSError, ValueError, sqlite3.Error) as exc:
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

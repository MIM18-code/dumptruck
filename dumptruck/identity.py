"""Dataset identity: the core object is NOT a mounted volume.

A SourceDataset persists across insertions of the same physical media: its
fingerprint, label, pinned destination roots, mount history, and offload
history. This is what powers "A001 — previously offloaded, continue?" and the
collision warning when a DIFFERENT card would land in an existing card folder.

Volume label is display metadata, never the identity key (duplicate UNTITLED
cards are normal). Identity = volume UUID when available, else a structure
fingerprint over the OLDEST files (appending new clips doesn't change it;
formatting the card does — which is exactly the desired boundary).
"""

import contextlib
import fcntl
import json
import os
import plistlib
import subprocess
import time
import uuid

from .engine import scan_source
from .media import MEDIA_EXTS

_HOME_ENV = "DUMPTRUCK_HOME"


def _db_path():
    home = os.environ.get(_HOME_ENV) or os.path.expanduser(
        "~/Library/Application Support/Dumptruck"
    )
    os.makedirs(home, exist_ok=True)
    return os.path.join(home, "datasets.json")


def _load():
    path = _db_path()
    try:
        with open(path, encoding="utf-8") as f:
            db = json.load(f)
        # A registry of the wrong shape used to crash inspect and every job.
        if (not isinstance(db, dict) or not isinstance(db.get("datasets"), list)
                or not all(isinstance(r, dict) for r in db["datasets"])):
            raise ValueError("the registry has the wrong shape")
        return db
    except FileNotFoundError:
        return {"datasets": []}
    except (OSError, ValueError) as e:  # bad JSON and bad UTF-8 are ValueErrors
        # A corrupt registry must never be silently discarded and overwritten:
        # quarantine it loudly so history/collision guards can be recovered.
        import sys
        quarantine = f"{path}.corrupt-{time.time_ns()}"  # a second one must not overwrite the first
        try:
            os.replace(path, quarantine)
            moved = True
        except OSError:
            moved = False
        print(f"WARNING: card registry was unreadable ({e}); moved to {quarantine}. "
              "Card name history and duplicate protection start fresh. Review that file.",
              file=sys.stderr)
        db = {"datasets": [], "recovered_from": quarantine}
        if moved:
            # Inspect usually reads first; the job that follows must still
            # see the notice. Never write over a file that was not moved.
            try:
                _save(db)
            except OSError:
                pass
        return db


@contextlib.contextmanager
def _registry_lock():
    # Two jobs finishing together each loaded, changed and saved the
    # registry; the last save dropped the other card's record.
    fd = os.open(_db_path() + ".lock", os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)  # held only for a JSON load and one write
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def _save(db):
    tmp = f"{_db_path()}.{os.getpid()}.tmp"
    with open(tmp, "w") as f:
        json.dump(db, f, indent=2)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, _db_path())
    # Flush the directory too, or a crash can silently revert the registry
    # to the previous generation after the rename.
    try:
        dfd = os.open(os.path.dirname(_db_path()) or ".", os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass


def volume_uuid(path) -> str | None:
    try:
        out = subprocess.run(
            ["diskutil", "info", "-plist", path],
            capture_output=True, timeout=15, check=True,
        ).stdout
        info = plistlib.loads(out)
        return info.get("VolumeUUID") or info.get("DiskUUID")
    except (subprocess.SubprocessError, plistlib.InvalidFileException, OSError):
        return None


# Files a recorder rewrites by itself while the card stays the same card.
# As an anchor, one of these made a re-inserted card a stranger to its own
# folder: a Sound Devices MixPre updates SOUNDDEV/SDINFO.TXT with every
# recording, so the topped-up card was offloaded into MixPre_2 (2026-11-17).
_VOLATILE_ANCHORS = {"sounddev/sdinfo.txt"}


def _volatile(rel_path):
    return rel_path.replace("\\", "/").lower() in _VOLATILE_ANCHORS


def _is_media(rel_path):
    return os.path.splitext(rel_path)[1].lower() in MEDIA_EXTS


def anchors(source_root, entries=None):
    """The up-to-16 OLDEST media files as [rel_path, size, mtime_s] tuples,
    or the oldest files of any kind when the card has no media.

    Identity is subset-based: a card matches a record when every recorded
    anchor is still present. Appending new clips never breaks identity
    (anchors stay, and get refreshed each offload so the set only deepens);
    a format destroys the anchors — exactly the intended identity boundary.
    Content is deliberately not read: this is identity, not integrity.
    """
    if entries is None:
        entries, _dirs, _warn = scan_source(source_root)
    stable = [e for e in entries if not _volatile(e.rel_path)]
    # Cameras rewrite their index files (MEDIAPRO.XML, STATUS.BIN, LASTCLIP.TXT,
    # INDEX.BDM...) after every clip; a recorded clip is never rewritten. Anchor
    # on clips when the card has any, so a topped-up card stays itself.
    media = [e for e in stable if _is_media(e.rel_path)]
    oldest = sorted(media or stable, key=lambda e: (e.mtime_ns, e.rel_path))[:16]
    return [[e.rel_path, e.size, e.mtime_ns // 1_000_000_000] for e in oldest]


def _source_index(source_root, entries=None):
    if entries is None:
        entries, _dirs, _warn = scan_source(source_root)
    return {e.rel_path: (e.size, e.mtime_ns // 1_000_000_000) for e in entries}, entries


def identify(source_root, entries=None):
    """Match a mounted source against known datasets.
    Returns (record | None, vol_uuid, source_anchors, ambiguous: bool).

    Hardened (bug-hunt findings): a record whose stored volume UUID disagrees
    with the source's UUID is DISQUALIFIED, not merely uncorroborated — a card
    carrying a copied folder from another card must not inherit its identity.
    Multiple surviving matches are ambiguous and treated as no-match by
    callers, loudly."""
    vol = volume_uuid(source_root)
    index, entries = _source_index(source_root, entries)
    src_anchors = anchors(source_root, entries)
    matches = []
    for rec in _load()["datasets"]:
        # Records written before the volatile list still carry those files.
        rec_anchors = [a for a in rec.get("anchors") or [] if not _volatile(a[0])]
        # Records written before media-first anchoring may hold index files the
        # camera has since rewritten; when the record has clips, match on clips.
        media_anchors = [a for a in rec_anchors if _is_media(a[0])]
        if media_anchors:
            rec_anchors = media_anchors
        if not rec_anchors:
            continue
        if not all(index.get(rel) == (size, mtime_s) for rel, size, mtime_s in rec_anchors):
            continue
        rec_vol = rec.get("volume_uuid")
        if vol and rec_vol and rec_vol != vol:
            continue  # anchors match but the physical volume differs: different card
        matches.append(rec)
    if len(matches) == 1:
        return matches[0], vol, src_anchors, False
    return None, vol, src_anchors, len(matches) > 1


import unicodedata


def _label_key(label: str) -> str:
    """Case-insensitive + Unicode-normalized: 'A001' and 'a001' are ONE folder
    on APFS/exFAT, so they are one label."""
    return unicodedata.normalize("NFC", label).casefold()


def label_collision(label, dataset_id=None):
    """A DIFFERENT dataset already owns this label -> its card folder would be
    invaded. Returns the offending record or None."""
    key = _label_key(label)
    for rec in _load()["datasets"]:
        if _label_key(rec["label"]) == key and rec["id"] != dataset_id:
            return rec
    return None


def _path_key(path):
    """One spelling per folder: symlinks resolved, case folded (APFS and
    exFAT are case-insensitive), Unicode normalized."""
    return unicodedata.normalize("NFC", os.path.normpath(os.path.realpath(path))).casefold()


def folder_owner(card_root):
    """The dataset that wrote this card folder before, or None. Ownership of
    a FOLDER is what protects footage: a name is only a hint, and two cards
    may carry the same reel name on different drives (Codex review
    2026-09-21, P1: a name-based check let the second card into the first
    card's folder on the first card's drive)."""
    key = _path_key(card_root)
    for rec in _load()["datasets"]:
        if any(_path_key(d) == key for d in rec.get("destinations", [])):
            return rec
    return None


def record_offload(source_root, label, card_info, result, known_id=None, vol=None,
                   fallback_anchors=None):
    """Create/update the dataset record after an offload attempt.

    `fallback_anchors` are the anchors read when the job began. A source
    pulled mid-copy cannot be read here any more. Where its path survived as
    an empty folder (a mount point, a folder source that was emptied), its
    anchors were recorded as empty; the record then matched nothing, so the
    source came back as a stranger to the folder it had half-filled and its
    own retry was refused as "another card's footage" (soak pass,
    2026-11-12). Where the path was gone the scan raised and nothing was
    recorded at all. Both now keep the anchors the job started with."""
    # The slow reads (diskutil, a card scan) run before the lock is taken.
    if vol is None:
        vol = volume_uuid(source_root)
    try:
        current_anchors = anchors(source_root)
    except Exception:
        if not fallback_anchors:
            raise
        current_anchors = []
    now = time.time()
    with _registry_lock():
        return _record_locked(source_root, label, card_info, result, known_id, vol,
                              fallback_anchors, current_anchors, now)


def _record_locked(source_root, label, card_info, result, known_id, vol,
                   fallback_anchors, current_anchors, now):
    db = _load()
    rec = None
    if known_id:
        rec = next((r for r in db["datasets"] if r["id"] == known_id), None)
    if rec is None:
        rec = {"id": str(uuid.uuid4()), "first_seen": now, "mounts": 0,
               "destinations": []}
        db["datasets"].append(rec)
    rec.update({
        "label": label,
        "format": card_info.format_id,
        "format_name": card_info.format_name,
        "reel_name": card_info.reel_name,
        "volume_uuid": vol,
        "volume_name": os.path.basename(os.path.normpath(source_root)),
        "anchors": current_anchors or fallback_anchors or rec.get("anchors") or [],
        "last_seen": now,
        "mounts": rec.get("mounts", 0) + 1,
    })
    for dest in result.destinations:
        card_root = os.path.join(dest, label)
        if card_root not in rec["destinations"]:
            rec["destinations"].append(card_root)
    rec["last_offload"] = _offload_summary(result, now)
    db.pop("recovered_from", None)  # the first job after a reset has shown the notice
    _save(db)
    return rec


def _offload_summary(result, now):
    copied = [f for f in result.files if f.outcome() in ("verified", "size-only")]
    return {
        "when": now,
        "files_total": len(result.files),
        "files_copied": len(copied),
        "bytes_copied": sum(f.size for f in copied),
        "fully_verified": result.fully_verified,
    }


def revise_failed_offload(dataset, result):
    """Withdraw an earlier success without changing a newer mount or counting a second visit."""
    previous = dataset["last_offload"]
    if result.ok:
        return
    revised = _offload_summary(result, previous["when"])
    if previous == revised:
        return
    with _registry_lock():
        db = _load()
        for row in db["datasets"]:
            if row["id"] == dataset["id"] and row.get("last_offload") == previous:
                row["last_offload"] = revised
                _save(db)
                return


def all_datasets():
    return _load()["datasets"]


def recovery_notice():
    """Plain words for the operator when the registry was reset, else None."""
    q = _load().get("recovered_from")
    if not q:
        return None
    return (f"Dumptruck's list of known cards could not be read, so it starts empty. "
            f"The old file is at {q}. Card names and which card wrote each folder "
            "are not remembered from before.")

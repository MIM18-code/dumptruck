"""Fan-out offload engine: read the source once, write to N destinations,
hash on the fly, verify with cache-honest re-reads.

Per file:

    reader thread ──> per-destination bounded queues ──> writer threads
         └─> hashers (xxh64 always; extras on the same buffer)

Writers set F_NOCACHE before the first byte so the verify re-read is a real
device read, and F_FULLFSYNC before close so bytes reach media, not the drive
cache. Writers commit (rename into place) ONLY on an explicit commit sentinel
carrying the expected byte count; any abort removes the partial. Verification
re-reads each destination copy and compares hashes.

Duplicate policy (bug-hunt hardened): size+mtime is only a prefilter. A file
is skipped as "already offloaded" only when the destination's own ASC MHL
history records that exact path+size — i.e. it was hash-verified by a prior
sealed generation. Anything else with a same-name file at the destination is
adjudicated by content hash and NEVER overwritten.
"""

import ctypes
import contextlib
import errno
import fcntl
import itertools
import json
import os
import queue
import signal
import stat as stat_mod
import threading
import time
import unicodedata
from dataclasses import dataclass, field

from . import custody, hasher, macio
from .ignore import is_junk

# Chunks in flight per destination. 32 x 4 MiB = 128 MiB of write buffer per
# drive: enough to ride out transient destination hiccups (exFAT metadata
# flushes, drive-cache stalls) without pausing the shared card read — the
# reader stalling on a full queue is the #1 avoidable throughput loss in the
# fan-out design (Joshua's speed pass, 2026-08-21). Memory stays bounded:
# 2 dests = 256 MiB peak.
QUEUE_DEPTH = 32

# Copy progress is a display heartbeat; ten a second is smooth enough.
PROGRESS_INTERVAL_S = 0.1

# job_done carries at most this many errors and warnings; the totals and the
# receipt give the rest.
JOB_DONE_MESSAGE_CAP = 200

ASCMHL_DIRNAME = "ascmhl"
CAMERA_MHL_QUARANTINE = "ascmhl_camera"

# A GUI selection set: files picked on a drive, copied straight from it.
# The set folder holds only this manifest; a set of clones is flat files,
# so a folder inside a set can never be mistaken for a dropped file.
SELECTION_MANIFEST = os.path.join(".selection", "manifest.json")


class SourceChangedError(OSError):
    """The card file changed after the scan: not a read fault, so no errno
    is printed that would point at a failing card."""
    def __str__(self):
        return self.args[0] if self.args else "source changed"


class _Commit:
    def __init__(self, expected_bytes):
        self.expected_bytes = expected_bytes


_ABORT = object()


@dataclass
class FileEntry:
    rel_path: str
    size: int
    mtime_ns: int
    # Scan-time file identity catches replacements and same-size rewrites
    # even when the camera's modification date was restored.
    identity: tuple | None = None

    @classmethod
    def from_stat(cls, path, st):
        return cls(path, st.st_size, st.st_mtime_ns, hasher.file_identity(st))


@dataclass
class FileResult:
    rel_path: str
    size: int
    mtime_ns: int
    hashes: dict = field(default_factory=dict)  # fmt -> hex (from source read)
    skipped: bool = False  # trusted from a prior verified generation everywhere
    dest_status: dict = field(default_factory=dict)  # card_root -> status
    errors: list = field(default_factory=list)
    # card_root -> path below it, only where the file was saved beside an
    # existing different file of the same name (see _reader_loop).
    dest_names: dict = field(default_factory=dict)
    # card_root -> stat identity of the committed, verified copy, taken right
    # after the commit. The app checks its post-verdict watch baseline against
    # this instead of reading every copied byte a third time.
    dest_identity: dict = field(default_factory=dict)
    # The engine also checks files already on the drive. These identities
    # are only for the checks around sealing and never go out to the app.
    seal_identity: dict = field(default_factory=dict)

    def dest_rel(self, card_root) -> str:
        """Where this file is under card_root: its own path, unless that name
        was already another file's and this one was saved beside it."""
        return self.dest_names.get(card_root, self.rel_path)

    def outcome(self) -> str:
        if self.skipped:
            return "skipped"
        if not self.dest_status:
            return "failed"
        statuses = set(self.dest_status.values())
        if "failed" in statuses:
            return "failed"
        if "conflict" in statuses:
            return "conflict"
        if "size-only" in statuses:
            return "size-only"
        if statuses <= {"skipped", "trusted"}:
            return "skipped"
        return "verified"


class _ShareWatch(threading.Thread):
    """Re-checks every counted share while the job runs. A share mounted by an
    IP address counts only while that address belongs to another machine; if
    it ever answers as this Mac's (an interface flap can hide a self-mount at
    pin time, Sol S11), or the mount changes, the share stops counting."""

    INTERVAL_S = 2.0

    def __init__(self, volumes):
        super().__init__(daemon=True, name="dumptruck-share-watch")
        self.volumes = dict(volumes)  # {card_root: describe_volume() at pin time}
        self.revoked = set()
        self._halt = threading.Event()

    def _check(self):
        for cr, vol in self.volumes.items():
            if cr not in self.revoked and macio.share_on_this_mac(vol):
                self.revoked.add(cr)

    def run(self):
        while not self._halt.wait(self.INTERVAL_S):
            self._check()

    def begin(self):
        if self.volumes:
            self.start()

    def halt(self):
        self._halt.set()
        if self.is_alive():
            self.join()

    def finish(self, root_fds):
        """Stop watching, check once more through the pinned descriptors, and
        return every card root that must not count."""
        self.halt()
        self._check()
        for cr, vol in self.volumes.items():
            if macio.describe_volume(root_fds[cr]) != vol:
                self.revoked.add(cr)
        return set(self.revoked)


def _note_flush(result, card_root, reason, hard):
    """Record why card_root could not flush to media. A failed plain fsync
    outranks a share's routine "can't confirm" note, whichever came first."""
    if hard:
        result.flush_hard_roots.add(card_root)
        result.flush_failures[card_root] = reason
    elif card_root not in result.flush_hard_roots:
        result.flush_failures.setdefault(card_root, reason)


# Every counted network share maps to this one store: shares are one device
# together, so two mounts of one NAS (or two NASes) never make two copies.
NETWORK_SHARE_STORES = frozenset({"network-share"})


@dataclass
class OffloadResult:
    label: str
    source: str
    destinations: list
    files: list = field(default_factory=list)  # FileResult
    started_at: float = 0.0
    finished_at: float = 0.0
    verify_mode: str = "full"
    verify_schedule: str = "overlap"
    source_reread_ok: bool | None = None
    # False when the operator turned the second card read off. Wipe
    # authorization then rests on the copy-time source hash plus 2+ verified
    # drives, like OffShoot's Transfer mode plus full destination hashing.
    source_reread_requested: bool = True
    errors: list = field(default_factory=list)
    warnings: list = field(default_factory=list)
    trusted_prior_files: int = 0
    io_source_nocache_all: bool = True
    io_nocache_all: bool = True   # every write fd got F_NOCACHE(_EXT)
    io_flush_all: bool = True     # every write fd got F_FULLFSYNC
    # {card_root: why it could not flush to media}, for the operator only.
    flush_failures: dict = field(default_factory=dict)
    # Card roots whose flush failed even the plain fsync: never excused.
    flush_hard_roots: set = field(default_factory=set)
    # {card_root: "FOLIAGE (SMB)"} for destinations on network shares, read
    # during the pinned lifetime.
    network_roots: dict = field(default_factory=dict)
    # Network roots that count as a drive: diskutil could not resolve their
    # disks and their server provably isn't this Mac (macio.share_on_this_mac:
    # the SMB connection's own server address, else an IP literal). All
    # of them TOGETHER count as one device (attestation), so one NAS mounted
    # twice is never two copies.
    counted_shares: set = field(default_factory=set)
    # Counted shares withdrawn because their address answered as this Mac's
    # (or their mount changed) at some point during the job.
    revoked_shares: set = field(default_factory=set)
    io_verify_nocache_all: bool = True
    source_grew_after_scan: bool = False  # new files appeared mid-job
    empty_clip_count: int = 0           # media warning, independent of copy verification
    uncopied_source_objects: int = 0      # symlinks etc. deliberately not copied
    camera_history_failed: bool = False   # camera ascmhl/ preservation failed
    identity_failed_roots: list = field(default_factory=list)  # mount swapped mid-job
    # Physical topology SNAPSHOT, taken while the root descriptors were pinned:
    # {card_root: frozenset(disks) | UNKNOWN_DEVICE}. attestation() consumes
    # ONLY this — re-resolving live paths after the pinned lifetime let a
    # post-run volume swap fabricate a second "independent device"
    # (round-10 CRITICAL, reproduced).
    physical_stores_by_root: dict = field(default_factory=dict)
    # The source's physical disks, snapshotted while its descriptor was
    # pinned. A destination sharing any of them is not a separate copy.
    source_stores: object = macio.UNKNOWN_DEVICE
    manifests: list = field(default_factory=list)  # sealed inside the pinned lifetime
    # ascmhl/ (dev, ino) per root, captured when trusted history was loaded:
    # sealing re-checks it so the custody directory consumed for trust is
    # PROVABLY the one still at the canonical name when success is reported
    # (round-14 finding 1 — the in-call binding checks did not span the
    # engine's consumption of what they validated).
    history_binding_by_root: dict = field(default_factory=dict)
    camera_file_identities: dict = field(default_factory=dict, repr=False)
    # Loose files staged by the GUI as a folder of clones. The originals are
    # not a card and stay where they are, so the wipe verdict is never
    # authorized no matter how clean the copy was.
    loose_files: bool = False
    # A successful folder copy proves nothing about the rest of the card.
    # Only a mounted root established while the source was pinned qualifies.
    whole_volume: bool = False
    # Keep the identities, not open descriptors, for the report writer.
    source_identity: tuple[int, int] | None = None
    # Temporary metadata for rechecking an otherwise releasable card after
    # media analysis and report delivery. Never saved as part of a receipt.
    clearance_check: "_ClearanceCheck | None" = field(default=None, repr=False)
    write_watch: macio.WriteWatch | None = field(default=None, repr=False)
    watch_blocker: str = ""
    destination_identities: dict = field(default_factory=dict)
    incoming: custody.SourceProof = field(default_factory=custody.SourceProof, repr=False)
    incoming_unusable: bool = False
    incoming_mismatches: set = field(default_factory=set)
    retained_files: dict = field(default_factory=dict)
    damaged_roots: set = field(default_factory=set)
    required_copies: int = 2
    require_qc: bool = False
    require_editorial: bool = False
    project: str = ""
    shoot_day: str = ""
    run_id: str = ""
    secondary_of: str = ""

    @property
    def incoming_failed(self):
        return self.incoming_unusable or bool(self.incoming_mismatches)

    @property
    def ok(self) -> bool:
        if self.errors:
            return False
        return all(
            f.outcome() in ("verified", "size-only", "skipped") for f in self.files
        )

    @property
    def fully_verified(self) -> bool:
        return self.ok and self.verify_mode == "full" and self.source_reread_ok is not False

    def attestation(self) -> dict:
        """Machine-readable record of exactly what was proven — never one green
        word. (Copy integrity only; codec validity is a different layer.)"""
        verified_roots = []
        card_roots = []
        seen = set()
        for d in self.destinations:
            cr = os.path.join(d, self.label)
            if cr in seen:
                continue  # duplicate destination is not a second copy
            seen.add(cr)
            card_roots.append(cr)
        # A destination is an independently verified copy only when EVERY
        # file on it was read this run: 'verified' (written + read back) or
        # 'skipped' (content-adjudicated: cold read + hash match). A single
        # 'trusted' status means bytes on that destination were accepted
        # from recorded history without being read, and the R3-06 round-3
        # reproduction planted a corrupt copy exactly there. One trusted
        # file therefore disqualifies the whole destination, and a pure
        # continuation (everything trusted) verifies nothing.
        for cr in card_roots:
            if cr in self.identity_failed_roots:
                continue
            statuses = [f.dest_status.get(cr) for f in self.files if not f.skipped]
            if (cr not in self.damaged_roots and not self.incoming_failed
                    and statuses and not any(f.skipped for f in self.files)
                    and all(s in ("verified", "skipped") for s in statuses)):
                verified_roots.append(cr)
        # Two volumes on one SSD/RAID are ONE copy: count PHYSICAL devices,
        # and unknown topology counts as zero (fail closed). Fused/RAID
        # containers report SETS of member disks — destinations whose store
        # sets intersect at all share hardware and merge into one group
        # (pairwise-disjoint groups are the only independent copies).
        groups: list[set] = []
        on_source = []
        src_stores = self.source_stores
        for cr in verified_roots:
            # ONLY the pinned-lifetime snapshot: a live re-resolve here would
            # attest whatever volume sits at the path NOW, not the one that
            # received the verified bytes. Missing snapshot = fail closed.
            stores = self.physical_stores_by_root.get(cr, macio.UNKNOWN_DEVICE)
            if stores == macio.UNKNOWN_DEVICE and cr in self.counted_shares:
                # A verified NAS copy is a backup, as every DIT tool treats it
                # (field report 2026-10-27). Shares share one synthetic store,
                # so all of them together are at most one device.
                stores = NETWORK_SHARE_STORES
            if stores == macio.UNKNOWN_DEVICE or not stores:
                continue  # unverifiable topology earns zero independence
            # A copy on the card's own disk goes with it, and so does a copy
            # on a share when the source is on a share. An unknown source
            # still permits a count of the backup disks, but never clearance.
            if (src_stores != macio.UNKNOWN_DEVICE and src_stores
                    and set(stores) & set(src_stores)):
                on_source.append(cr)
                continue
            merged = set(stores)
            keep = []
            for g in groups:
                if g & merged:
                    merged |= g
                else:
                    keep.append(g)
            keep.append(merged)
            groups = keep
        devices = groups
        # A share never confirms F_FULLFSYNC; its plain fsync is the server
        # flush request. So a share whose disks did not resolve is excused
        # when that fsync succeeded. A local failure, a failed fsync, or a
        # failure with no recorded root stays fatal (fail closed).
        excused_shares = {
            cr for cr in self.network_roots
            if self.physical_stores_by_root.get(cr, macio.UNKNOWN_DEVICE)
            == macio.UNKNOWN_DEVICE and cr not in self.flush_hard_roots}
        flush_ok = self.io_flush_all or (
            bool(self.flush_failures)
            and set(self.flush_failures) <= excused_shares)
        # Wipe authorization demands: a consistent SECOND source read unless
        # the operator turned it off (a failed one always blocks), honest
        # cache/flush syscalls, a source tree that did not grow after
        # scanning, and 2+ real devices.
        reread_ok = (self.source_reread_ok is True
                     or (self.source_reread_ok is None
                         and not self.source_reread_requested))
        known_source = bool(src_stores) and src_stores != macio.UNKNOWN_DEVICE
        eligible = (
            self.fully_verified
            and len(devices) >= self.required_copies
            and known_source
            and reread_ok
            and self.io_source_nocache_all
            and self.io_nocache_all
            and flush_ok
            and self.io_verify_nocache_all
            and not self.watch_blocker
            and not self.source_grew_after_scan
            and self.uncopied_source_objects == 0
            and not self.camera_history_failed
            and self.trusted_prior_files == 0
            and self.whole_volume
            and not self.loose_files
            and not self.incoming.opaque
            and not self.damaged_roots
            and not self.incoming_failed
        )
        safe = eligible and not self.require_qc and not self.require_editorial
        blockers = []
        if self.require_qc:
            blockers.append("Pending approval: picture and sound QC")
        if self.require_editorial:
            blockers.append("Pending approval: editorial sign-off")
        if self.required_copies == 3 and len(devices) < 3:
            blockers.append(f"Project requires 3 independent copies. {len(devices)} verified.")
        if self.loose_files:
            blockers.append("picked files: this run copied chosen files, not a whole card")
        elif not self.whole_volume:
            blockers.append("selected folder: this run copied a folder, not a whole card")
        if self.incoming.opaque:
            blockers.append("An incoming checksum history could not be validated. Keep the source.")
        if self.incoming_failed:
            blockers.append("The source failed its incoming ASC MHL check. Keep the source.")
        if self.damaged_roots:
            blockers.append("A damaged or inconsistent file remains at its original name. "
                            "Keep the card and repair the damaged copy before handoff.")
        if not self.fully_verified:
            blockers.append("copy is not fully verified")
        revoked = sorted({self.network_roots[cr] for cr in verified_roots
                          if cr in self.revoked_shares and cr in self.network_roots})
        uncounted = sorted({self.network_roots[cr] for cr in verified_roots
                            if cr in self.network_roots and cr not in self.counted_shares
                            and cr not in self.revoked_shares})
        counted = [cr for cr in verified_roots if cr in self.counted_shares]
        if len(devices) < 2:
            if not verified_roots and self.trusted_prior_files:
                # Nothing was fully read: say that, not "0 devices", which
                # reads as unknown topology (round-3 fix review, R3-06-B).
                blockers.append("no destination copy was fully read this run")
            elif revoked:
                blockers.append(
                    f"SAFE TO WIPE needs verified copies on 2 separate drives; this run "
                    f"has {len(devices)}. {', '.join(revoked)} stopped counting: its "
                    "network address answered as this Mac's, or its connection changed, "
                    "during the job")
            elif on_source and src_stores == NETWORK_SHARE_STORES:
                blockers.append(
                    f"SAFE TO WIPE needs verified copies on 2 separate drives; this run "
                    f"has {len(devices)}. The source is on a network share. Other shares "
                    "count together with it, so they add no independent backup.")
            elif on_source:
                folders = sorted(os.path.dirname(cr) for cr in on_source)
                names = ", ".join(folders)
                tail = ("is on the same physical disk as the source, so it can't "
                        "count as a separate copy" if len(folders) == 1 else
                        "are on the same physical disk as the source, so they "
                        "can't count as separate copies")
                blockers.append(
                    f"SAFE TO WIPE needs verified copies on 2 separate drives; this run "
                    f"has {len(devices)}. {names} {tail}")
            elif uncounted:
                blockers.append(
                    f"SAFE TO WIPE needs verified copies on 2 separate drives; this run "
                    f"has {len(devices)}. {', '.join(uncounted)} doesn't count: it is on "
                    "this Mac, or Dumptruck couldn't confirm it's a different machine. "
                    "If it's a NAS, connecting by IP address (Go > Connect to Server, "
                    "smb://192.168.x.x) lets Dumptruck check it")
            elif len(counted) > 1:
                blockers.append(
                    f"copies span only {len(devices)} known physical device(s); 2+ "
                    "required (network shares count as one drive together)")
            else:
                blockers.append(
                    f"copies span only {len(devices)} known physical device(s); 2+ required")
        if self.whole_volume and not known_source:
            blockers.append("Dumptruck couldn't identify the source disk to confirm the backups "
                            "are separate from it. Keep the card and reconnect it.")
        if not reread_ok:
            blockers.append("no consistent second source read this run")
        if not self.io_source_nocache_all:
            blockers.append("cache bypass failed on at least one source read")
        if not self.io_nocache_all:
            blockers.append("cache bypass failed on at least one destination write")
        if not self.io_verify_nocache_all:
            blockers.append("cache bypass failed on at least one destination verify read")
        if not flush_ok:
            reasons = "; ".join(sorted(set(self.flush_failures.values())))
            blockers.append("full flush-to-media failed on at least one destination file"
                            + (f" ({reasons})" if reasons else ""))
        if self.source_grew_after_scan:
            blockers.append("source tree changed after the initial scan")
        if self.watch_blocker:
            blockers.append(self.watch_blocker)
        if self.uncopied_source_objects:
            blockers.append(
                f"{self.uncopied_source_objects} source object(s) were not copied")
        if self.camera_history_failed:
            blockers.append("camera-written MHL custody was not preserved consistently")
        if self.trusted_prior_files:
            # Trusted-prior files were accepted on metadata + recorded history
            # alone: zero bytes of them were read this run, and the recorded
            # hash was never compared against anything. That is honest evidence
            # for "the copy exists" but NOT for wipe authorization — the core
            # promise is byte-verified copies. Counted per file when ANY
            # destination trusted it (round-3 R3-06: a file trusted on one
            # drive and freshly copied to the other was counted nowhere).
            blockers.append(
                f"{self.trusted_prior_files} file(s) accepted on prior-"
                "generation trust on at least one destination without "
                "re-verification this run (--reverify-existing re-reads them)")
        # Honest read count: 2 only when the second full pass ran, 1 when at
        # least one source byte was hashed this run, 0 for pure-trust runs
        # in which the source was never read at all.
        hashed_any = any(f.hashes for f in self.files)
        return {
            "source_scope": ("picked_files" if self.loose_files else
                             "whole_volume" if self.whole_volume else "folder"),
            "source_disk_identified": known_source,
            "source_read_count": (2 if self.source_reread_ok is not None
                                  else (1 if hashed_any else 0)),
            "destination_readback": self.verify_mode == "full",
            "verify_schedule": self.verify_schedule,
            "source_fd_nocache": self.io_source_nocache_all,
            "write_fd_nocache": self.io_nocache_all,
            "verify_fd_nocache": self.io_verify_nocache_all,
            "full_flush_before_close": self.io_flush_all,
            "source_reread_consistent": self.source_reread_ok,
            "source_reread_requested": self.source_reread_requested,
            "source_grew_after_scan": self.source_grew_after_scan,
            "uncopied_source_objects": self.uncopied_source_objects,
            "empty_clip_count": self.empty_clip_count,
            "codec_validation": "not performed",
            "incoming_manifests": len(self.incoming.scopes),
            "incoming_files": len(self.incoming.expected),
            "incoming_failed": self.incoming_failed,
            "damaged_destinations": len(self.damaged_roots),
            "required_copies": self.required_copies,
            "requires_qc": self.require_qc,
            "requires_editorial": self.require_editorial,
            "eligible_for_approval": eligible,
            "files_trusted_from_prior_generations": self.trusted_prior_files,
            "independently_verified_destinations": len(verified_roots),
            "distinct_physical_devices": len(devices),
            # Shares form one conservative group, not a known physical disk.
            "copies_on_source_disk": 0 if src_stores == NETWORK_SHARE_STORES else len(on_source),
            "safe_to_wipe_source": safe,
            "safe_to_wipe_blockers": blockers,
        }


def load_selection(set_dir):
    """Read a selection set's manifest: (root, [rel paths]).
    Refuses anything but absolute normalized root and plain relative paths
    below it, so a hand-edited manifest cannot reach outside the root."""
    path = os.path.join(set_dir, SELECTION_MANIFEST)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        raise RuntimeError(f"cannot read the picked-files list at {path}: {e}") from e

    def bad(why):
        return RuntimeError(f"picked-files list at {path} is invalid: {why}")

    if not isinstance(data, dict) or data.get("version") != 1:
        raise bad("unknown version")
    root, files = data.get("root"), data.get("files")
    if not isinstance(root, str) or not os.path.isabs(root) or os.path.normpath(root) != root:
        raise bad("the drive folder is not an absolute path")
    if not isinstance(files, list) or not files:
        raise bad("no files")
    seen = set()
    for rel in files:
        if (not isinstance(rel, str) or not rel or os.path.isabs(rel)
                or os.path.normpath(rel) != rel or rel == "."
                or rel == ".." or rel.startswith(".." + os.sep)
                or any(ord(c) < 32 or ord(c) == 0x7f for c in rel)
                or "\\" in rel):
            raise bad(f"{rel!r} is not a plain path inside the drive folder")
        if rel in seen:
            raise bad(f"{rel!r} is listed twice")
        seen.add(rel)
    return root, list(files)


def scan_selected(source_root, rel_paths, strict=True):
    """scan_source for files the operator picked inside source_root: only
    those files, and only the folders that lead to them. Nothing else on
    the drive is walked, so an unreadable folder elsewhere on an 8 TB
    volume cannot refuse the job. The plan scan (strict) refuses a picked
    file that is missing or not a plain file; the final rescan leaves it
    out instead, which lands in the ordinary removed-file path."""
    source_root = os.path.abspath(source_root)
    if not os.path.isdir(source_root):
        raise RuntimeError(f"source is not a readable directory: {source_root}")
    entries, dirs = [], set()
    for rel in sorted(set(rel_paths)):
        parts = rel.split(os.sep)
        problem = None
        # Every folder on the way must be a real folder: a symlinked one
        # would let the plan read from somewhere other than the drive.
        for i in range(1, len(parts)):
            try:
                st = os.lstat(os.path.join(source_root, *parts[:i]))
            except FileNotFoundError:
                problem = "is gone"
                break
            except OSError as e:
                raise RuntimeError(f"cannot read {os.sep.join(parts[:i])}: {e}") from e
            if not stat_mod.S_ISDIR(st.st_mode):
                problem = f"sits under {os.sep.join(parts[:i])}, which is not a real folder"
                break
        if problem is None:
            try:
                st = os.lstat(os.path.join(source_root, rel))
            except FileNotFoundError:
                problem = "is gone"
            except OSError as e:
                raise RuntimeError(f"cannot stat source file {rel}: {e}") from e
            else:
                if not stat_mod.S_ISREG(st.st_mode):
                    problem = "is not a plain file"
        if problem is not None:
            if strict:
                raise RuntimeError(f"Picked file {rel} {problem}. Pick it again.")
            continue
        entries.append(FileEntry.from_stat(rel, st))
        for i in range(1, len(parts)):
            dirs.add(os.sep.join(parts[:i]))
    return entries, sorted(dirs), []


def scan_source(source_root):
    """Walk the source, junk-filtered, deterministic order.
    Returns ([FileEntry], [dir rel paths], [warnings]).
    - Raises on a missing/unreadable root or any traversal error (a vanished
      card must never look like an empty, fully-verified one).
    - Symlinks are skipped LOUDLY via warnings, never silently pruned or
      dereferenced (type changes falsify the tree).
    - ascmhl/ history folders are pruned here; the engine quarantine-copies
      them separately (they are history, not media).
    Every warning returned is an object NOT copied; the engine counts them as
    uncopied_source_objects."""
    source_root = os.path.abspath(source_root)
    if not os.path.isdir(source_root):
        raise RuntimeError(f"source is not a readable directory: {source_root}")

    def _onerror(err):
        raise RuntimeError(f"source traversal failed at {getattr(err, 'filename', '?')}: {err}")

    entries, dirs, warnings = [], [], []
    for dirpath, dirnames, filenames in os.walk(source_root, onerror=_onerror):
        at_root = os.path.normpath(dirpath) == os.path.normpath(source_root)
        kept = []
        for d in sorted(dirnames):
            full = os.path.join(dirpath, d)
            if is_junk(d):
                continue
            if os.path.islink(full):
                warnings.append(f"symlinked directory skipped (not followed): "
                                f"{os.path.relpath(full, source_root)}")
                continue
            if at_root and d == ASCMHL_DIRNAME:
                continue  # root camera history is quarantined separately
            if at_root and d.casefold() == ASCMHL_DIRNAME:
                # ASCMHL/ on a case-insensitive card is the same folder the
                # lowercase history lookup preserves: never copy it as media.
                canon = os.path.join(source_root, ASCMHL_DIRNAME)
                if (os.path.isdir(canon) and not os.path.islink(canon)
                        and os.path.samefile(canon, full)):
                    continue
            kept.append(d)
        dirnames[:] = kept
        for d in kept:
            dirs.append(os.path.relpath(os.path.join(dirpath, d), source_root))
        for name in sorted(filenames):
            if is_junk(name):
                continue
            full = os.path.join(dirpath, name)
            if os.path.islink(full):
                warnings.append(f"symlink skipped (would change type if copied): "
                                f"{os.path.relpath(full, source_root)}")
                continue
            try:
                st = os.stat(full)
            except OSError as e:
                raise RuntimeError(f"cannot stat source file {full}: {e}") from e
            rel = os.path.relpath(full, source_root)
            import stat as _stat
            if not _stat.S_ISREG(st.st_mode):
                warnings.append(f"non-regular file skipped (FIFO/socket/device): {rel}")
                continue
            if any(ord(c) < 32 for c in rel) or "\\" in rel:
                warnings.append(f"file skipped: name contains control characters "
                                f"or a backslash, which checksum manifests can't "
                                f"record: {rel!r}")
                continue
            entries.append(FileEntry.from_stat(rel, st))
    return entries, dirs, warnings


def _load_history(card_root, warn=None, root_fd=None):
    """Load the sealed history a trusted skip may rest on — but ONLY after the
    chain validates, and only as ONE atomic snapshot under the chain lock
    (validate-then-read as two unlocked steps let a concurrent writer slip an
    un-blessed generation into trusted history), and — round 12 — only through
    the caller's PINNED root descriptor. A tampered/rotted/incomplete chain
    grants zero trust."""
    from . import mhl
    try:
        problems, history, ident = mhl.load_validated_history_bound(
            card_root, root_fd=root_fd)
    except OSError as e:
        problems, history, ident = [f"chain unreadable: {e}"], {}, None
    if problems:
        real = [p for p in problems if "no ascmhl/ generations" not in p]
        if real and warn:
            warn(f"{card_root}: saved checksum history NOT trusted this run: {'; '.join(real)}")
        return {}, None
    return history, ident


# ---------------------------------------------------------------------------
# Descriptor-pinned destination I/O.
#
# Path-based writes are open to a TOCTOU attack the preflight walk cannot
# close: a directory inside the card folder is swapped for a symlink AFTER
# preflight, and every subsequent open/verify/rename follows it — two
# "verified copies" that are really the source itself (round-7 reproduced).
# Every destination open, verify read, and commit therefore goes through
# directory descriptors walked one component at a time with O_NOFOLLOW.

def _open_dir_nofollow(name, dir_fd=None):
    return os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dir_fd)


def _dest_path_problem(err):
    """Plain cause for a destination folder that could not be opened. Only
    ENOTDIR or ELOOP means a symlink or file took a folder's place; a pulled
    drive used to read as tampering."""
    code = getattr(err, "errno", None)
    if code in (errno.ENOTDIR, errno.ELOOP):
        return "destination path changed or became a symlink mid-job"
    if code == errno.ENOENT:
        return "destination folder is missing (removed, renamed, or the drive was unplugged)"
    return "destination drive stopped responding (unplugged, or an I/O error)"


def _secure_leaf_fd(root_fd, rel_dir):
    """Walk rel_dir from root_fd one component at a time (O_NOFOLLOW at every
    step) and return a descriptor for the leaf directory; caller closes it.
    Raises OSError if any component is a symlink, not a directory, or gone."""
    components = [c for c in rel_dir.split(os.sep) if c and c != "."]
    if any(c == ".." for c in components):
        raise OSError(errno.EINVAL, "destination path escapes its pinned root", rel_dir)
    fd = os.dup(root_fd)
    try:
        for comp in components:
            nfd = _open_dir_nofollow(comp, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return fd
    except BaseException:
        os.close(fd)
        raise


JOB_LOCK_NAME = ".dumptruck-job.lock"


def _ensure_dir_tree(root_fd, rel_dir, created=None):
    """Create/open a relative directory tree without following a symlink at
    any component. Returns an owned descriptor for the leaf. Components this
    call had to make are appended to `created`."""
    components = [c for c in rel_dir.split(os.sep) if c and c != "."]
    if any(c == ".." for c in components):
        raise OSError(errno.EINVAL, "destination path escapes its pinned root", rel_dir)
    fd = os.dup(root_fd)
    try:
        for comp in components:
            try:
                os.mkdir(comp, dir_fd=fd)
                if created is not None:
                    created.append(comp)
            except FileExistsError:
                pass
            nfd = _open_dir_nofollow(comp, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return fd
    except BaseException:
        os.close(fd)
        raise


def _lock_is_named(root_fd, lock_fd):
    """True while the lock this descriptor holds is the file the card folder
    names. _leave_as_found unlinks a lock, so a descriptor opened before
    that can win a flock on a file nobody else will ever open: every holder
    checks this after the flock, and one that fails it holds nothing."""
    try:
        named = os.stat(JOB_LOCK_NAME, dir_fd=root_fd, follow_symlinks=False)
        held = os.fstat(lock_fd)
    except OSError:
        return False
    return (named.st_dev, named.st_ino) == (held.st_dev, held.st_ino)


def _leave_as_found(destinations, card_roots, label, made_roots, held_locks,
                    root_fds, root_pins):
    """A job that stops before its first byte takes back what it put on the
    drive: the card folder it made and the lock inside it. A folder that was
    already there keeps its lock. Only while the job lock is ours, so no
    other offload can be working in the folder, and only when the lock is
    all the folder holds.

    The lock goes first, then the folder by rmdir, which removes only an
    empty folder (on macOS, also one holding nothing but "._" attribute
    files). If a file lands in between, the folder stays without a lock;
    _lock_is_named keeps an offload that opened the old lock from
    believing it holds the folder. rmdir takes whatever folder has the
    name at that instant: one swapped in after the identity check is
    removed only if it is empty in that same sense. Moving the folder
    aside first would close that, but a move takes a folder with files in
    it just as readily, so the worse mistake would be the possible one."""
    for dest, cr in zip(destinations, card_roots):
        lock_fd = held_locks.get(cr)
        if cr not in made_roots or lock_fd is None or cr not in root_fds:
            continue
        try:
            dest_fd = _open_dir_nofollow(dest)
        except OSError:
            continue
        try:
            st = os.stat(label, dir_fd=dest_fd, follow_symlinks=False)
            if (st.st_dev, st.st_ino) != root_pins.get(cr):
                continue
            if not _lock_is_named(root_fds[cr], lock_fd):
                continue
            # On exFAT and other volumes without extended attributes macOS
            # keeps the lock's attributes in a "._" file beside it, and
            # removes that file itself when the lock is unlinked. It is
            # never unlinked here: a file of that name macOS leaves behind
            # is somebody else's, and keeps the folder like any other.
            sidecar = "._" + JOB_LOCK_NAME
            if set(os.listdir(root_fds[cr])) - {JOB_LOCK_NAME, sidecar}:
                continue
            os.unlink(JOB_LOCK_NAME, dir_fd=root_fds[cr])
            # Listed again, because rmdir on macOS is not strict about
            # "._" files: it removes a folder that holds nothing else, and
            # them with it.
            if os.listdir(root_fds[cr]):
                continue
            os.rmdir(label, dir_fd=dest_fd)
        except OSError:
            pass
        finally:
            os.close(dest_fd)


def _assert_no_symlinks_fd(root_fd, rel="", subtree=None):
    """Fail closed if a pinned destination tree contains any symlink.
    Traversal itself is descriptor-relative so a path swap cannot redirect the
    audit outside the card root. An entry that VANISHES between listdir and
    stat is skipped — a gone entry cannot be a symlink, and third-party churn
    (Spotlight, Finder dotfiles) must not abort a job (round-9 finding 5).
    subtree, if given, restricts the audit to that top-level directory."""
    device = os.fstat(root_fd).st_dev
    for name in sorted(os.listdir(root_fd)):
        if subtree is not None and not rel and name != subtree:
            continue
        try:
            st = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
        except FileNotFoundError:
            continue
        child = os.path.join(rel, name) if rel else name
        if st.st_dev != device:
            raise RuntimeError(f"{child} is on a different volume inside the destination. "
                               "Choose a folder on one drive.")
        if stat_mod.S_ISLNK(st.st_mode):
            raise RuntimeError(
                f"symlink inside the card folder: {child}. A link here can "
                "redirect verified copies outside the destination. Refused.")
        if stat_mod.S_ISDIR(st.st_mode):
            try:
                child_fd = _open_dir_nofollow(name, dir_fd=root_fd)
            except FileNotFoundError:
                continue
            try:
                _assert_no_symlinks_fd(child_fd, child)
            finally:
                os.close(child_fd)


def _remove_stale_partials_fd(root_fd, partial_re, result, rel=""):
    """Remove only Dumptruck's exact partial suffixes beneath a pinned root."""
    for name in sorted(os.listdir(root_fd)):
        try:
            st = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
        except FileNotFoundError:
            continue  # vanished mid-walk: nothing to clean
        child = os.path.join(rel, name) if rel else name
        if stat_mod.S_ISDIR(st.st_mode):
            try:
                child_fd = _open_dir_nofollow(name, dir_fd=root_fd)
            except FileNotFoundError:
                continue
            try:
                _remove_stale_partials_fd(child_fd, partial_re, result, child)
            finally:
                os.close(child_fd)
        elif stat_mod.S_ISREG(st.st_mode) and partial_re.search(name):
            try:
                os.remove(name, dir_fd=root_fd)
                result.warnings.append(
                    f"removed stale partial from an interrupted run: {child}")
            except OSError:
                pass


def _mtime_matches(dest_ns, src_ns, coarse=False):
    if abs(dest_ns - src_ns) < 10_000_000:
        return True
    # HFS+ stores whole seconds (truncated), so the writer's exact time lands
    # as floor(source). Accept only that exact value. FAT32's 2 s rounding is
    # not covered.
    return (coarse and dest_ns % 1_000_000_000 == 0
            and dest_ns == src_ns - src_ns % 1_000_000_000)


def _metadata_match_at(dir_fd, name, entry, coarse=False):
    """Descriptor-relative metadata prefilter; never follows the final name."""
    try:
        st = os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
    except FileNotFoundError:
        return False
    if not stat_mod.S_ISREG(st.st_mode) or st.st_size != entry.size:
        return False
    return _mtime_matches(st.st_mtime_ns, entry.mtime_ns, coarse)


_RENAME_EXCL = 0x4  # sys/stdio.h RENAME_EXCL
_libc = ctypes.CDLL(None, use_errno=True) if macio.IS_MACOS else None


def _commit_noreplace(dir_fd, tmp_name, final_name):
    """Rename tmp -> final REFUSING to replace an existing file. A file that
    appears at the final path after adjudication must surface as a collision,
    never be silently clobbered (round-7 reproduced). renameatx_np(RENAME_EXCL)
    where the filesystem supports it; elsewhere (e.g. exFAT) a NOFOLLOW
    existence check narrows the window — exFAT cannot hold symlinks, and
    adjudication has already run, so the residue is a benign moment."""
    if _libc is not None:
        ctypes.set_errno(0)
        r = _libc.renameatx_np(dir_fd, os.fsencode(tmp_name),
                               dir_fd, os.fsencode(final_name), _RENAME_EXCL)
        if r == 0:
            return
        err = ctypes.get_errno()
        if err == errno.EEXIST:
            raise FileExistsError(errno.EEXIST,
                                  "file appeared at the destination while copying",
                                  final_name)
        if err not in (errno.ENOTSUP, errno.EINVAL):
            raise OSError(err, os.strerror(err), final_name)
    try:
        os.stat(final_name, dir_fd=dir_fd, follow_symlinks=False)
    except FileNotFoundError:
        pass
    else:
        raise FileExistsError(errno.EEXIST,
                              "file appeared at the destination while copying",
                              final_name)
    os.rename(tmp_name, final_name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)


# Staged names carry a per-process counter, not the thread ident: idents are
# reused once a writer joins, while its staged file may still wait for verify.
_STAGE_SEQ = itertools.count(1)


def _staging_name(final_name):
    """The staged name for final_name, kept inside the 255-byte name limit.
    The stem is trimmed, never the suffix the stale-partial cleanup matches."""
    suffix = f".dumptruck-partial-{os.getpid()}-{next(_STAGE_SEQ)}"
    stem = final_name
    while stem and len((stem + suffix).encode("utf-8")) > 255:
        stem = stem[:-1]
    return stem + suffix


class _DestWriter(threading.Thread):
    def __init__(self, dest_file, entry, root_fd, rel_path):
        super().__init__(daemon=True)
        self.dest_file = dest_file  # absolute, for reporting only
        self.entry = entry
        self.root_fd = root_fd      # pinned card-root descriptor (shared, dir_fd use only)
        self.rel_dir = os.path.dirname(rel_path)
        self.final_name = os.path.basename(rel_path)
        self.q = queue.Queue(maxsize=QUEUE_DEPTH)
        self.error = None
        self.got_sentinel = False  # drain must not wait for a sentinel already consumed
        self.tmp_path = None       # absolute, for reporting only
        self.tmp_name = None       # basename, valid relative to leaf_fd
        self.leaf_fd = None        # ownership passes to the verify task on success
        self.nocache_ok = False
        self.flush_ok = False
        self.flush_failure = None  # operator-facing reason when flush_ok is False
        self.flush_hard = False    # even the plain fsync failed

    def _write_all(self, fd, chunk):
        macio.write_all(fd, chunk)

    def run(self):
        # The writer STAGES the file: it never renames into place. The engine
        # verifies the staged temp and only then commits it — a copy that fails
        # its checksum must never exist at the final path (round-3 finding:
        # post-rename verification left dumptruck's own bad copies looking like
        # name collisions on the next run).
        self.tmp_name = _staging_name(self.final_name)
        self.tmp_path = os.path.join(os.path.dirname(self.dest_file), self.tmp_name)
        fd = None
        written = 0
        staged = False
        try:
            # Descriptor-pinned: every component NOFOLLOW-walked from the
            # pinned card root. The tree was created at preflight — a missing
            # or symlinked component here is tampering, and fails loudly.
            self.leaf_fd = _secure_leaf_fd(self.root_fd, self.rel_dir)
            fd = os.open(self.tmp_name,
                         os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o644, dir_fd=self.leaf_fd)
            self.nocache_ok = macio.setup_dest_write_fd(fd)
            while True:
                item = self.q.get()
                if item is _ABORT:
                    self.got_sentinel = True
                    raise OSError(5, "aborted: source read failed or changed mid-copy")
                if isinstance(item, _Commit):
                    self.got_sentinel = True
                    if written != item.expected_bytes:
                        raise OSError(5, f"short write: {written} of {item.expected_bytes} bytes")
                    break
                self._write_all(fd, item)
                written += len(item)
            flush_err, fsync_err = macio.flush_to_media(fd)
            self.flush_ok = flush_err is None
            self.flush_hard = fsync_err is not None
            if not self.flush_ok:
                self.flush_failure = macio.flush_failure_text(
                    flush_err, macio.describe_volume(fd), fsync_err)
            if fsync_err is not None:
                # Even the plain fsync failed: the drive reported that it may
                # not have saved this file. A read-back can still match from
                # the page cache, so the copy must fail here, never be sealed
                # as verified. (A share's refused F_FULLFSYNC with a working
                # fsync is not this case and still commits.)
                raise OSError(fsync_err, "the drive reported an error saving this file "
                              f"(fsync: {os.strerror(fsync_err)}); the copy is not known "
                              "to be on the drive")
            os.close(fd)
            fd = None
            os.utime(self.tmp_name, ns=(self.entry.mtime_ns, self.entry.mtime_ns),
                     dir_fd=self.leaf_fd)
            staged = True
        except BaseException as e:  # noqa: BLE001 — a dead writer must never deadlock the reader
            self.error = e
        finally:
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
            if not staged and self.leaf_fd is not None:
                try:
                    os.remove(self.tmp_name, dir_fd=self.leaf_fd)
                except OSError:
                    pass
                try:
                    os.close(self.leaf_fd)
                except OSError:
                    pass
                self.leaf_fd = None
            # Drain so the reader never blocks on a dead writer — but ONLY
            # until the sentinel we have NOT yet consumed. A writer whose
            # error was raised BY the sentinel must never wait for a second
            # one that will never come (reproduced deadlock).
            if self.error is not None and not self.got_sentinel:
                while True:
                    try:
                        item = self.q.get_nowait()
                        if item is _ABORT or isinstance(item, _Commit):
                            break
                    except queue.Empty:
                        if not threading.main_thread().is_alive():
                            break
                        time.sleep(0.005)


@contextlib.contextmanager
def _defer_sigint():
    """Finish thread cleanup before delivering Ctrl-C on the main thread."""
    if threading.current_thread() is not threading.main_thread():
        yield
        return
    previous = signal.getsignal(signal.SIGINT)
    if not callable(previous):
        yield
        return
    pending = []
    signal.signal(signal.SIGINT, lambda signum, frame: pending.append((signum, frame)))
    try:
        yield
    finally:
        signal.signal(signal.SIGINT, previous)
        if pending:
            previous(*pending[0])


def _copy_one(source_file, entry, dest_specs, hash_formats, progress,
              source_fd=None, src_rel=None, staged_out=None, write_watch=None):
    """Read source once; hash + fan out. dest_specs = [(dest_file, root_fd)],
    or (dest_file, root_fd, rel) to stage under a path other than the
    source's own. Commits writers only when the byte count matches the scan snapshot and the
    source stayed stable. Returns (hashes|None,
    {dest_file: (error, tmp_name, leaf_fd)}, source_error|None, io_flags).
    With source_fd, the source opens through a NOFOLLOW component walk from
    that pinned descriptor (src_rel relative to it; defaults to
    entry.rel_path) — a path swapped mid-job can never redirect the read
    (round-12 structural pass). staged_out, if supplied, receives ownership
    before the writer drain delivers any deferred interrupt."""
    hashers = hasher.make_hashers(hash_formats)  # may raise: BEFORE writers start
    writers = [_DestWriter(spec[0], entry, spec[1],
                           spec[2] if len(spec) > 2 else entry.rel_path)
               for spec in dest_specs]
    read = 0
    source_error = None
    reraise = None
    clean_read = False  # commit only after EVERY source invariant passed
    source_nocache = False
    try:
        with _defer_sigint():
            for w in writers:
                w.start()
        if source_fd is not None:
            _sr = src_rel if src_rel is not None else entry.rel_path
            _sleaf = _secure_leaf_fd(source_fd, os.path.dirname(_sr))
            try:
                _sfd = _open_reg_nofollow(os.path.basename(_sr), dir_fd=_sleaf)
            finally:
                os.close(_sleaf)
        else:
            _sfd = _open_reg_nofollow(source_file)
        try:
            _f_ctx = os.fdopen(_sfd, "rb", buffering=0)
        except BaseException:
            os.close(_sfd)
            raise
        with _f_ctx as f:
            if write_watch is not None:
                write_watch.track(f.fileno(), source=True)
            source_nocache = macio.setup_source_fd(f.fileno())
            pre = os.fstat(f.fileno())
            if pre.st_size != entry.size or abs(pre.st_mtime_ns - entry.mtime_ns) >= 10_000_000:
                raise SourceChangedError(
                    f"{entry.rel_path} changed on the card after Dumptruck listed it "
                    "(still recording, or rewritten by the camera). Run the offload "
                    "again once the camera is done.")
            while True:
                chunk = f.read(hasher.CHUNK_SIZE)
                if not chunk:
                    break
                for h in hashers.values():
                    h.update(chunk)
                for w in writers:
                    if w.error is None and w.is_alive():
                        w.q.put(chunk)
                read += len(chunk)
                if progress:
                    progress(entry.rel_path, read, entry.size)
            post = os.fstat(f.fileno())
            if read != entry.size or post.st_size != entry.size \
                    or abs(post.st_mtime_ns - entry.mtime_ns) >= 10_000_000:
                raise SourceChangedError(
                    f"{entry.rel_path} changed on the card while it was being copied "
                    f"(read {read} of {entry.size} bytes). It may still be recording. "
                    "Run the offload again once the camera is done.")
            clean_read = True
    except OSError as e:
        source_error = e
    except BaseException as e:  # noqa: BLE001 — e.g. a progress callback dying:
        # writers must ABORT (never commit on an incomplete validation), and
        # the exception still propagates after they are safely joined.
        source_error = OSError(5, f"aborted by unexpected error: {e}")
        reraise = e
    finally:
        sentinel = _Commit(entry.size) if clean_read else _ABORT
        try:
            with _defer_sigint():
                for w in writers:
                    if w.ident is not None:
                        w.q.put(sentinel)
                for w in writers:
                    if w.ident is not None:
                        w.join()
                if staged_out is not None:
                    staged_out.update({w.dest_file: (w.error, w.tmp_name, w.leaf_fd)
                                       for w in writers})
        except BaseException:
            # A deferred interrupt can arrive after writers have staged data
            # but before the reader receives ownership of their descriptors.
            with _defer_sigint():
                for w in writers:
                    if w.leaf_fd is not None:
                        try:
                            os.remove(w.tmp_name, dir_fd=w.leaf_fd)
                        except OSError:
                            pass
                        try:
                            os.close(w.leaf_fd)
                        except OSError:
                            pass
                if staged_out is not None:
                    staged_out.clear()
            raise
    if reraise is not None:
        raise reraise
    hashes = None if source_error else {fmt: h.hexdigest() for fmt, h in hashers.items()}
    live = [w for w in writers if w.error is None]
    # A writer whose plain fsync failed raised (its file fails), but the
    # durability summary must still say the flush failed.
    flushed = live + [w for w in writers if w.error is not None and w.flush_hard]
    flags = {
        "source_nocache": source_nocache,
        "writers_nocache": all(w.nocache_ok for w in live) if live else True,
        "writers_flush": all(w.flush_ok for w in flushed) if flushed else True,
        "flush_failures": {w.dest_file: w.flush_failure for w in flushed if not w.flush_ok},
        "flush_hard": {w.dest_file for w in flushed if w.flush_hard},
    }
    staged = {w.dest_file: (w.error, w.tmp_name, w.leaf_fd) for w in writers}
    return hashes, staged, source_error, flags


def _open_reg_nofollow(path, dir_fd=None):
    """Open a REGULAR file read-only such that the open itself cannot hang:
    a FIFO planted in place of a media or custody file blocks a plain
    O_RDONLY open forever, before any fstat could reject it (round-13
    finding 4). O_NONBLOCK makes the open return immediately; the fd is
    verified S_ISREG and switched back to blocking before it is returned."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    try:
        if not stat_mod.S_ISREG(os.fstat(fd).st_mode):
            raise OSError(errno.EINVAL, "not a regular file", path)
        flags = fcntl.fcntl(fd, fcntl.F_GETFL)
        fcntl.fcntl(fd, fcntl.F_SETFL, flags & ~os.O_NONBLOCK)
    except BaseException:
        os.close(fd)
        raise
    return fd


def _cold_hash(path, result=None, progress=None, dir_fd=None, *, source=False):
    """Cold xxh64 of a file; tracks whether cache bypass succeeded on EVERY
    verification read (conflict adjudication and source re-reads included —
    the attestation must never overstate the cache-bypass guarantee).
    progress, if given, is called with the byte count of each chunk read.
    dir_fd, if given, opens `path` relative to that descriptor with O_NOFOLLOW
    (destination reads must never traverse a planted symlink)."""
    fd = _open_reg_nofollow(path, dir_fd=dir_fd)
    try:
        f_ctx = os.fdopen(fd, "rb", buffering=0)
    except BaseException:
        os.close(fd)
        raise
    with f_ctx as f:
        if result is not None and result.write_watch is not None:
            result.write_watch.track(f.fileno(), source=source)
        setup = macio.setup_source_fd if source else macio.setup_copy_read_fd
        flag = setup(f.fileno())
        # Monotonic write-only-on-failure: concurrent verify workers share this
        # flag, and a read-modify-write (&=) can resurrect True over a False.
        if result is not None and macio.IS_MACOS and not flag:
            if source:
                result.io_source_nocache_all = False
            else:
                result.io_verify_nocache_all = False
        h = hasher.make_hashers(["xxh64"])["xxh64"]
        while True:
            chunk = f.read(hasher.CHUNK_SIZE)
            if not chunk:
                break
            h.update(chunk)
            if progress is not None:
                progress(len(chunk))
    return h.hexdigest()


def _camera_history_inventory(src_history, hash_fn=None):
    """Inventory camera-written ASC MHL without following links. Camera
    history is evidence, so unsupported objects fail preservation rather than
    being silently dereferenced or omitted. With hash_fn, each file row also
    carries hash_fn(rel) — size+mtime alone cannot catch a same-size rewrite
    under coarse timestamps (round-13 finding 2)."""
    files, dirs = [], []

    def _onerror(err):
        raise RuntimeError(f"camera history traversal failed: {err}")

    for dirpath, dirnames, filenames in os.walk(src_history, onerror=_onerror):
        kept = []
        for name in sorted(dirnames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, src_history)
            if os.path.islink(full):
                raise RuntimeError(f"camera history contains a directory symlink: {rel}")
            kept.append(name)
            dirs.append(rel)
        dirnames[:] = kept
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, src_history)
            st = os.lstat(full)
            if stat_mod.S_ISLNK(st.st_mode):
                raise RuntimeError(f"camera history contains a file symlink: {rel}")
            if not stat_mod.S_ISREG(st.st_mode):
                raise RuntimeError(f"camera history contains a non-regular object: {rel}")
            if hash_fn is not None:
                files.append((rel, st.st_size, st.st_mtime_ns, hash_fn(rel)))
            else:
                files.append((rel, st.st_size, st.st_mtime_ns))
    return files, dirs


def _preserve_camera_history(src_history, card_root, root_fd, result,
                             source_fd=None, archive=CAMERA_MHL_QUARANTINE):
    """Verified, no-overwrite preservation into ascmhl_camera/ through the
    pinned destination descriptor. Existing identical files are retained;
    divergent files are evidence of a custody conflict and fail closed."""
    initial_files, dirs = _camera_history_inventory(src_history)
    hist_hashes = {}  # rel -> verified source content hash (round-13 finding 2)
    identities = result.camera_file_identities.setdefault(card_root, {})
    qfd = _ensure_dir_tree(root_fd, archive)
    os.close(qfd)
    for rel_dir in dirs:
        fd = _ensure_dir_tree(root_fd, os.path.join(archive, rel_dir))
        os.close(fd)

    def _hist_hash(rel):
        """Hash a camera-history source file through the pinned source
        descriptor (round-12: path-based source reads are gone)."""
        hist_rel = os.path.join(ASCMHL_DIRNAME, rel)
        if source_fd is None:
            return _cold_hash(os.path.join(src_history, rel), result, source=True)
        leaf = _secure_leaf_fd(source_fd, os.path.dirname(hist_rel))
        try:
            return _cold_hash(os.path.basename(hist_rel), result, dir_fd=leaf, source=True)
        finally:
            os.close(leaf)

    for rel, size, mtime_ns in initial_files:
        source_file = os.path.join(src_history, rel)
        dest_rel = os.path.join(archive, rel)
        leaf_fd = _secure_leaf_fd(root_fd, os.path.dirname(dest_rel))
        name = os.path.basename(dest_rel)
        try:
            try:
                st = os.stat(name, dir_fd=leaf_fd, follow_symlinks=False)
            except FileNotFoundError:
                st = None
            if st is not None:
                if not stat_mod.S_ISREG(st.st_mode) or st.st_size != size:
                    raise RuntimeError(
                        f"camera history conflict at {card_root}/{dest_rel}")
                source_hash = _hist_hash(rel)
                if _cold_hash(name, result, dir_fd=leaf_fd) != source_hash:
                    raise RuntimeError(
                        f"camera history differs from the preserved copy at "
                        f"{card_root}/{dest_rel}; existing evidence was not overwritten")
                identities[dest_rel] = hasher.file_identity(st)
                if _hist_hash(rel) != source_hash:
                    raise RuntimeError(
                        f"camera history changed while verifying: {rel}")
                hist_hashes[rel] = source_hash
                continue
        finally:
            os.close(leaf_fd)

        entry = FileEntry(dest_rel, size, mtime_ns)
        staged = {}
        try:
            hashes, staged, source_error, flags = _copy_one(
                source_file, entry, [(os.path.join(card_root, dest_rel), root_fd)],
                ("xxh64",), None, source_fd=source_fd,
                src_rel=os.path.join(ASCMHL_DIRNAME, rel), staged_out=staged,
                write_watch=result.write_watch)
            if macio.IS_MACOS:
                if not flags.get("source_nocache"):
                    result.io_source_nocache_all = False
                result.io_nocache_all &= flags["writers_nocache"]
                result.io_flush_all &= flags["writers_flush"]
                reason = flags.get("flush_failures", {}).get(os.path.join(card_root, dest_rel))
                if reason:
                    _note_flush(result, card_root, reason,
                                os.path.join(card_root, dest_rel) in flags.get("flush_hard", ()))
            err, tmp, staged_leaf = staged[os.path.join(card_root, dest_rel)]
            if source_error is not None or err is not None:
                raise RuntimeError(
                    f"camera history copy failed for {rel}: {source_error or err}")
            if _cold_hash(tmp, result, dir_fd=staged_leaf) != hashes["xxh64"]:
                raise RuntimeError(f"camera history verify mismatch for {rel}")
            _commit_noreplace(staged_leaf, tmp, os.path.basename(dest_rel))
            identities[dest_rel] = hasher.file_identity_at(root_fd, dest_rel)
            full_err, sync_err = macio.flush_to_media(staged_leaf)
            if full_err is not None:
                # The committed name is not provably on media either.
                result.io_flush_all = False
                _note_flush(result, card_root, macio.flush_failure_text(
                    full_err, macio.describe_volume(staged_leaf), sync_err),
                    sync_err is not None)
            if _hist_hash(rel) != hashes["xxh64"]:
                raise RuntimeError(f"camera history changed during preservation: {rel}")
            hist_hashes[rel] = hashes["xxh64"]
        finally:
            # Failed writers clean themselves; successful staging is owned
            # here even if the copy call is interrupted before returning.
            with _defer_sigint():
                for _err, tmp, staged_leaf in staged.values():
                    if staged_leaf is not None:
                        try:
                            os.remove(tmp, dir_fd=staged_leaf)
                        except OSError:
                            pass
                        try:
                            os.close(staged_leaf)
                        except OSError:
                            pass

    final_files, final_dirs = _camera_history_inventory(src_history)
    if (initial_files, dirs) != (final_files, final_dirs):
        raise RuntimeError("camera history tree changed during preservation")
    # The returned snapshot carries the VERIFIED content hash per file: two
    # destinations that each preserved self-consistent but different bytes
    # (same-size rewrite, restored mtime) must compare unequal (round-13
    # finding 2).
    return [(rel, size, mt, hist_hashes[rel])
            for rel, size, mt in initial_files], dirs


def _ancestor_idents(path):
    """(st_dev, st_ino) of path and every parent up to /. Identity, not
    spelling: case and Unicode aliases on APFS/exFAT resolve to one inode."""
    out, p = set(), path
    while True:
        try:
            st = os.stat(p)
            out.add((st.st_dev, st.st_ino))
        except OSError:
            pass
        parent = os.path.dirname(p)
        if parent == p:
            return out
        p = parent


def _reject_containment(source_root, dest_roots):
    src = os.path.realpath(source_root)
    s_st = os.stat(src)
    s_id = (s_st.st_dev, s_st.st_ino)
    src_chain = _ancestor_idents(src)
    for d in dest_roots:
        dr = os.path.realpath(d)
        common = os.path.commonpath([src, dr])
        d_st = os.stat(dr)
        d_id = (d_st.st_dev, d_st.st_ino)
        # The string test misses case aliases (/work/media vs /work/Media),
        # so also compare directory identities along both parent chains.
        if (common == src or common == dr
                or s_id in _ancestor_idents(dr)
                or d_id in src_chain):
            raise RuntimeError(
                f"destination {d} and source {source_root} overlap. "
                "A destination inside the source would copy into itself; "
                "a source inside a destination invites overwrites. Refused.")


def _still_pinned(path, pin):
    try:
        st = os.lstat(path)
        return (stat_mod.S_ISDIR(st.st_mode)
                and (st.st_dev, st.st_ino) == pin
                and os.path.realpath(path) == path)
    except OSError:
        return False


def _is_volume_root(source_fd, source_root, source_pin):
    """Require the mounted root to be the very directory we opened.

    On macOS fstatfs identifies the mount through the pinned descriptor.
    A similarly named folder, including a stale /Volumes entry, is not
    evidence that this run covered the volume. Unknown means folder only.
    """
    if macio.IS_MACOS:
        volume = macio.describe_volume(source_fd)
        if not volume or not volume[2] or volume[0] == "/" or not os.path.isabs(volume[0]):
            return False
        mount = volume[0]
    else:
        if not os.path.ismount(source_root):
            return False
        mount = source_root
    try:
        st = os.lstat(mount)
    except OSError:
        return False
    return stat_mod.S_ISDIR(st.st_mode) and (st.st_dev, st.st_ino) == source_pin


def _ascmhl_ident(root_fd):
    """(st_dev, st_ino) of the ascmhl/ DIRECTORY at its canonical name under
    the pinned root, or None when absent/non-directory. Appending generations
    never changes the directory's own inode, so an ident change means the
    custody directory itself was renamed, removed, or replaced."""
    try:
        st = os.stat(ASCMHL_DIRNAME, dir_fd=root_fd, follow_symlinks=False)
    except OSError:
        return None
    return (st.st_dev, st.st_ino) if stat_mod.S_ISDIR(st.st_mode) else None


class _SealBindingError(RuntimeError):
    """ascmhl/ stopped being the directory trust/sealing ran against — every
    manifest path reported for that root is unreliable."""


@dataclass
class _SealBinding:
    directory: tuple
    history: dict
    legacy: tuple | None

    def intact(self, root_fd):
        from . import mhl
        if _ascmhl_ident(root_fd) != self.directory:
            return False
        if self.history and not mhl.history_matches(root_fd, self.history):
            return False
        if self.legacy:
            name, identity = self.legacy
            try:
                return mhl.manifest_identity(root_fd, name) == identity
            except OSError:
                return False
        return True


def _drop_vanished_copies(result, cr, root_fd, ev):
    """Check copies through the pinned root before and after sealing.

    A replacement can preserve both size and mtime. Where a share or exFAT
    driver renumbers a file, prove the content again instead of silently
    accepting an identity change. The ordinary path is metadata only.
    """
    dropped = False
    device = result.destination_identities[cr][0] & 0xFFFFFFFF
    for fr in result.files:
        status = fr.dest_status.get(cr)
        if status not in ("verified", "skipped", "trusted", "size-only"):
            continue
        rel = fr.dest_rel(cr)
        leaf = None
        try:
            leaf = _secure_leaf_fd(root_fd, os.path.dirname(rel))
            name = os.path.basename(rel)
            current = _stat_identity(name, leaf)
            expected = fr.seal_identity.get(cr) or fr.dest_identity.get(cr)
            ok = (current is not None and current["size"] == fr.size
                  and current["dev"] == device)
            if ok and status != "size-only" and current != expected:
                # A trusted skip alone carries no hash from this run.
                ok = (status != "trusted"
                      and (expected is None or current["mtime_ns"] == expected["mtime_ns"])
                      and _cold_hash(name, result, dir_fd=leaf) == fr.hashes.get("xxh64")
                      and _stat_identity(name, leaf) == current)
                if ok:
                    fr.seal_identity[cr] = current
                    fr.dest_identity.pop(cr, None)
        except OSError:
            ok = False
        finally:
            if leaf is not None:
                os.close(leaf)
        if not ok:
            dropped = True
            msg = (f"{rel} -> {cr}: the verified copy went missing or changed "
                   "before the job finished; it does not count as a copy")
            # Only the first loss changes the job total. Every affected
            # destination loses a copy, even if a different one failed first.
            previous = fr.outcome()
            fr.dest_status[cr] = "failed"
            fr.dest_identity.pop(cr, None)
            fr.seal_identity.pop(cr, None)
            # No longer "already offloaded": the receipt and report must show
            # this file as failed on this drive.
            fr.skipped = False
            fr.errors.append(msg)
            result.errors.append(msg)
            ev({"event": "file_failed", "path": fr.rel_path, "error": msg,
                "withdrawn": {"root": cr, "status": status, "outcome": previous, "bytes": fr.size}})
    return dropped


def _seal_manifests(result, card_roots, root_fds, root_pins, ev):
    """Seal ASC MHL + legacy manifests INSIDE the pinned-root/job-lock
    lifetime (round-12 structural pass): sealing in the CLI after the engine
    closed its descriptors left a window where a swapped namespace could
    receive manifests describing another volume's files. Every write here
    flows through the SAME pinned descriptor the copies were verified under,
    re-checked against its identity pin immediately before sealing."""
    from . import mhl
    bindings = {}
    for cr in card_roots:
        if cr in result.identity_failed_roots:
            result.errors.append(
                f"{cr}: the checksum list was not written because the drive "
                "changed during the job. Offload again.")
            continue
        warn_before = len(result.warnings)
        m_before = len(result.manifests)
        try:
            if not _still_pinned(cr, root_pins[cr]):
                result.identity_failed_roots.append(cr)
                raise RuntimeError("destination changed while writing checksums")
            _drop_vanished_copies(result, cr, root_fds[cr], ev)
            # Binding reference: the ascmhl/ identity trusted history was
            # loaded from (round-14 finding 1). A fresh card has none yet —
            # the identity write_ascmhl creates becomes the reference.
            expected = result.history_binding_by_root.get(cr)
            # Record each manifest the moment ITS writer returns: a legacy
            # failure after a committed ASC generation must not erase the ASC
            # path from the result (round-13 finding 5 — the report and
            # receipt enumerate what actually exists on the card).
            del mhl.flush_degraded()[:]
            history = {}
            gen, gen_ident = mhl.write_ascmhl_bound(
                cr, result.files, warnings=result.warnings,
                root_fd=root_fds[cr], snapshot=history)
            if gen:
                result.manifests.append(gen)
                # gen_ident was captured UNDER the chain lock — sampling the
                # canonical name here instead would adopt an impostor planted
                # after write_ascmhl returned (round-15 PR review finding 1).
                if expected is not None and gen_ident != expected:
                    raise _SealBindingError(
                        f"{ASCMHL_DIRNAME}/ was replaced before "
                        "writing checksums, so the checksum list did not land where "
                        "this run checked")
                expected = gen_ident
            legacy = mhl.write_mhl_v11(cr, result.files, result.started_at,
                                       result.finished_at, root_fd=root_fds[cr])
            legacy_file = None
            if legacy:
                name = os.path.basename(legacy)
                legacy_file = (name, mhl.manifest_identity(root_fds[cr], name))
                result.manifests.append(legacy)
            # End-of-sealing recheck closes the whole span: history load ->
            # trusted-skip consumption -> both writers. A pure continuation
            # (nothing recordable, gen is None) is covered by the history
            # token alone.
            if expected is not None and _ascmhl_ident(root_fds[cr]) != expected:
                raise _SealBindingError(
                    f"{ASCMHL_DIRNAME}/ was renamed or replaced during "
                    "writing checksums, so what is there now is not what this run "
                    "verified")
            if expected is not None:
                bindings[cr] = _SealBinding(expected, history, legacy_file)
        except _SealBindingError as e:
            # Nothing reported for this root can be trusted to exist at its
            # canonical path — retract, fail, never attest.
            del result.manifests[m_before:]
            result.errors.append(f"{cr}: the checksum list could not be saved ({e}). Offload again.")
            ev({"event": "file_failed", "path": "(manifest)", "destination": cr, "error": str(e)})
        except (OSError, RuntimeError) as e:
            result.errors.append(f"{cr}: manifest write failed: {e}")
            ev({"event": "file_failed", "path": "(manifest)", "destination": cr, "error": str(e)})
        finally:
            notes = mhl.flush_degraded()
            if notes:
                # Same rule as footage: a full flush that did not reach the
                # drive withholds the flush claim for this root, whether or
                # not the seal itself then failed. A failed plain fsync
                # outranks a share's routine refusal, whichever came first.
                _name, full_err, sync_err = next(
                    (n for n in notes if n[2] is not None), notes[0])
                result.io_flush_all = False
                _note_flush(result, cr, macio.flush_failure_text(
                    full_err, macio.describe_volume(root_fds[cr]), sync_err),
                    sync_err is not None)
                del notes[:]
            # Quarantine and custody warnings must reach the live stream even
            # when a later writer failed (round-13 finding 5).
            for w in result.warnings[warn_before:]:
                ev({"event": "source_warning", "message": w})
    return bindings


def _invalidate_copy_root(result, root):
    """A failed volume cannot leave positive per-file claims in the receipt."""
    for fr in result.files:
        if fr.dest_status.get(root) in ("verified", "trusted", "skipped", "size-only"):
            fr.dest_status[root] = "failed"
            fr.dest_identity.pop(root, None)
            fr.seal_identity.pop(root, None)
            fr.skipped = False


def _check_sealed_copies(result, root_fds, held_locks, bindings, ev):
    """An earlier drive can change while another writes its manifests.

    Check the data after the *last* writer. Then check all folder bindings
    together, so losing an earlier root during a later scan also counts.
    """
    lost = set()
    for cr, fd in root_fds.items():
        if cr in result.identity_failed_roots:
            continue
        if not _still_pinned(cr, result.destination_identities[cr]):
            lost.add(cr)
            continue
        for name, identity in result.camera_file_identities.get(cr, {}).items():
            try:
                if (identity[0] == result.destination_identities[cr][0]
                        and hasher.file_identity_at(fd, name) == identity):
                    continue
            except OSError:
                pass
            result.camera_history_failed = True
            msg = f"Camera checksum records changed or disappeared at {cr}/{name}. Keep the card."
            result.warnings.append(msg)
            ev({"event": "source_warning", "message": msg})
            break
        if _drop_vanished_copies(result, cr, fd, ev):
            # That drive's checksum lists were sealed before the loss. Keep
            # the actual history for diagnosis and Verify Old Copies, but
            # do not hand out stale lists in this run's receipt or GUI.
            result.manifests = [path for path in result.manifests
                                if not path.startswith(cr + os.sep)]
    for cr, fd in root_fds.items():
        if (cr in result.identity_failed_roots or cr in lost
                or not _still_pinned(cr, result.destination_identities[cr])
                or not _lock_is_named(fd, held_locks[cr])):
            _invalidate_copy_root(result, cr)
            if cr in result.identity_failed_roots:
                continue  # The engine already reported this failure before sealing.
            result.identity_failed_roots.append(cr)
            reason = "the destination changed or disconnected"
        elif cr in bindings and not bindings[cr].intact(fd):
            reason = "a checksum file or folder changed, went missing or was replaced"
        else:
            continue
        result.manifests = [path for path in result.manifests if not path.startswith(cr + os.sep)]
        msg = f"{cr}: {reason} while finishing the job. Keep the card and offload again."
        result.errors.append(msg)
        ev({"event": "file_failed", "path": "(manifest)", "error": msg})


def _recheck_source(result, source_fd, entries, initial_dirs, initial_warnings,
                    early_camera_inventory, selection, ev):
    source_root = result.source
    src_history = os.path.join(source_root, ASCMHL_DIRNAME)
    warning_count = len(result.warnings)
    # Final source-tree rescan: a clip recorded OR APPENDED-TO mid-job must
    # never be silently absent from a card that then gets wipe authorization.
    # Compare metadata, not just path sets (round-3: a grown clip slipped by).
    try:
        if not _still_pinned(source_root, result.source_identity):
            raise RuntimeError("source identity lost before the final rescan")
        if selection is not None:
            final_entries, final_dirs, final_warnings = scan_selected(
                source_root, selection, strict=False)
        else:
            final_entries, final_dirs, final_warnings = scan_source(source_root)
        if not _still_pinned(source_root, result.source_identity):
            raise RuntimeError("source identity lost during the final rescan")
        if result.incoming.scopes:
            try:
                if result.incoming.original:
                    custody.require_present(result.incoming.original, final_entries)
                again = custody.source_proof(
                    source_fd, final_entries, final_dirs, early_camera_inventory is not None,
                    _secure_leaf_fd, source_root, partial=selection is not None)
                if again != result.incoming:
                    raise RuntimeError("incoming checksums changed during transfer")
            except (OSError, RuntimeError) as e:
                result.incoming_unusable = True
                # job_done has already sent its error list.
                msg = f"Incoming ASC MHL recheck failed: {e}"
                result.errors.append(msg)
                ev({"event": "file_failed", "path": "(source)", "error": msg})
        initial = {e.rel_path: e for e in entries}
        changed, appeared = [], []
        final_map = {e.rel_path: e for e in final_entries}
        for rel, meta in final_map.items():
            if rel not in initial:
                appeared.append(rel)
            elif meta != initial[rel]:
                changed.append(rel)
        removed = sorted(set(initial) - set(final_map))
        # Warnings and directories are source inventory too: an uncopyable
        # object (bad name, symlink, FIFO) that appears mid-job carries bytes
        # the destinations do NOT have — it must block wipe authorization just
        # as a new regular file would (round-7 reproduced). New empty dirs
        # likewise falsify the "tree unchanged" claim.
        new_warnings = sorted(set(final_warnings) - set(initial_warnings))
        dir_changes = sorted(set(final_dirs) ^ set(initial_dirs))
        if new_warnings:
            result.source_grew_after_scan = True
            result.uncopied_source_objects += len(new_warnings)
            result.warnings.append(
                f"{len(new_warnings)} uncopyable {'item' if len(new_warnings) == 1 else 'items'} appeared on the card "
                f"DURING the offload (for example {new_warnings[0]}). Their content is "
                "NOT at the destinations. Check the card and run the offload again.")
        if dir_changes:
            result.source_grew_after_scan = True
            result.warnings.append(
                f"folders on the card changed during the offload "
                f"(for example {dir_changes[0]}). Run the offload again.")
        if appeared or changed:
            result.source_grew_after_scan = True
            examples = (appeared + changed)[0]
            msg = (f"{len(appeared)} file(s) appeared and {len(changed)} changed on the "
                   f"card DURING the offload (for example {examples}). Those bytes were NOT "
                   "copied. Run the offload again.")
            result.warnings.append(msg)
            ev({"event": "source_changed_after_scan",
                "appeared": sorted(appeared)[:20], "changed": sorted(changed)[:20]})
        if removed:
            # "Tree unchanged" is load-bearing. A deletion is still a source
            # mutation during the proof window, even when the already-verified
            # destination bytes remain useful; never authorize wiping on it.
            result.source_grew_after_scan = True
            result.warnings.append(
                f"{len(removed)} file(s) were deleted from the source during the offload "
                f"(e.g. {removed[0]}); destination copies are preserved, but this run "
                "cannot prove an unchanged source tree. Run the offload again.")
            ev({"event": "source_changed_after_scan", "appeared": [],
                "changed": [], "removed": removed[:20]})
        # The scanner deliberately skips the camera's root ascmhl folder.
        # Check for one appearing after the copy, even on a previously bare card.
        if selection is None and early_camera_inventory is None and os.path.isdir(src_history):
            result.source_grew_after_scan = True
            result.camera_history_failed = True
            result.warnings.append("The camera added checksum records during the offload. "
                                   "Keep the card and offload it again.")
        if early_camera_inventory is not None:
            # Rehash through the pinned source descriptor: the final rescan
            # must prove the preserved BYTES are still on the card, not just
            # matching sizes and timestamps (round-13 finding 2).
            def _final_hist_hash(rel):
                hist_rel = os.path.join(ASCMHL_DIRNAME, rel)
                leaf = _secure_leaf_fd(source_fd, os.path.dirname(hist_rel))
                try:
                    return _cold_hash(os.path.basename(hist_rel), result,
                                      dir_fd=leaf, source=True)
                finally:
                    os.close(leaf)
            try:
                camera_history_final = _camera_history_inventory(
                    src_history, hash_fn=_final_hist_hash)
            except (RuntimeError, OSError) as e:
                camera_history_final = None
                result.warnings.append(f"final camera-history rescan failed: {e}")
            if camera_history_final != early_camera_inventory:
                result.source_grew_after_scan = True
                result.camera_history_failed = True
                result.warnings.append(
                    "camera-written ascmhl/ changed after it was copied. "
                    "Run the offload again before clearing the card")
    except (OSError, RuntimeError) as e:
        if result.incoming.scopes:
            result.incoming_unusable = True
            result.errors.append(f"Could not recheck incoming ASC MHL: {e}")
        result.source_grew_after_scan = True
        result.warnings.append(f"final source rescan failed: {e}")
    for message in result.warnings[warning_count:]:
        ev({"event": "source_warning", "message": message})


def _check_writes(result, ev):
    watch = result.write_watch
    issue = watch.issue()
    if not issue:
        return
    if watch.source_changed and not result.source_grew_after_scan:
        result.source_grew_after_scan = True
        result.warnings.append(watch.SOURCE)
        ev({"event": "source_warning", "message": watch.SOURCE})
    if watch.changed_devices:
        changed = [root for root, (device, _) in result.destination_identities.items()
                   if device & 0xFFFFFFFF in watch.changed_devices]
        for root in changed:
            if root not in result.identity_failed_roots:
                # The watcher identifies the volume, even if it has gone
                # away. Withdraw the same claims as for a disconnected root.
                _invalidate_copy_root(result, root)
                result.identity_failed_roots.append(root)
                result.manifests = [p for p in result.manifests if not p.startswith(root + os.sep)]
        if watch.COPY not in result.errors:
            result.errors.append(watch.COPY)
            if not changed:
                ev({"event": "file_failed", "path": "(backup)", "error": watch.COPY})
        # Name each drive once, so the app does not blame the others for it.
        for root in changed:
            if root not in watch.named:
                watch.named.add(root)
                ev({"event": "file_failed", "path": "(backup)", "destination": root, "error": watch.COPY})
    if issue == watch.UNAVAILABLE and not result.watch_blocker:
        result.watch_blocker = issue
        result.warnings.append(issue)
        ev({"event": "source_warning", "message": issue})


@dataclass
class _ClearanceCheck:
    """Reopen the same folders after reporting. This can only revoke a verdict."""

    entries: list
    dirs: list
    camera_history: tuple | None
    bindings: dict
    shares: dict

    def confirm(self, result, ev):
        def reopen(path, pin):
            fd = _open_dir_nofollow(path)
            stack.callback(os.close, fd)
            st = os.fstat(fd)
            if (st.st_dev, st.st_ino) != pin or not _still_pinned(path, pin):
                raise RuntimeError(f"{path} changed or disconnected")
            return fd

        with contextlib.ExitStack() as stack:
            try:
                source_fd = reopen(result.source, result.source_identity)
                roots, locks = {}, {}
                for path, pin in result.destination_identities.items():
                    roots[path] = reopen(path, pin)
                    lock = os.open(JOB_LOCK_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                                   dir_fd=roots[path])
                    stack.callback(os.close, lock)
                    fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    locks[path] = lock
                _recheck_source(result, source_fd, self.entries, self.dirs, [],
                                self.camera_history, None, ev)
                _check_sealed_copies(result, roots, locks, self.bindings, ev)
                for cr in _ShareWatch(self.shares).finish(roots):
                    result.counted_shares.discard(cr)
                    result.revoked_shares.add(cr)
                _check_writes(result, ev)
                if not _still_pinned(result.source, result.source_identity):
                    raise RuntimeError("the card changed or disconnected")
            except (OSError, RuntimeError) as exc:
                msg = f"Could not confirm the card and backups after reporting ({exc}). Keep the card."
                result.errors.append(msg)
                ev({"event": "file_failed", "path": "(final check)", "error": msg})


def _snapshot_source_stores(result, source_root, source_fd, source_pin):
    # Snapshot the source's disks while pinned, so a remount mid-job
    # cannot hide that a destination shares the card's disk.
    _src_probed = macio.physical_stores(source_root)
    try:
        _now = os.lstat(source_root)
        if (_now.st_dev, _now.st_ino) == source_pin:
            result.source_stores = _src_probed
    except OSError:
        pass
    if result.source_stores == macio.UNKNOWN_DEVICE:
        # A source read off a network share has no disk to compare. It
        # counts as the one store all shares are, so a copy sent back to a
        # share is never a separate copy from it. Local drives still are.
        _src_vol = macio.describe_volume(source_fd)
        if _src_vol is not None and not _src_vol[2] and not macio.share_on_this_mac(_src_vol):
            result.source_stores = NETWORK_SHARE_STORES


def _snapshot_destination_stores(result, card_roots, root_fds, root_pins):
    """Record which disks hold each copy. Returns the network shares to watch."""
    # Snapshot the physical topology NOW, bracketed by pin checks —
    # attestation() must consume this snapshot, never re-resolve live
    # paths after the pinned lifetime (a post-run mount swap fabricated
    # a second "independent device"; round-10 CRITICAL, reproduced).
    def _pinned_now(cr):
        try:
            pst = os.lstat(cr)
            return (pst.st_dev, pst.st_ino) == root_pins[cr]
        except OSError:
            return False
    share_volumes = {}
    for cr in card_roots:
        stores = macio.UNKNOWN_DEVICE
        if _pinned_now(cr):
            probed = macio.physical_stores(cr)
            if _pinned_now(cr):
                stores = probed
        result.physical_stores_by_root[cr] = stores
        volume = macio.describe_volume(root_fds[cr])
        if volume is not None and not volume[2]:
            result.network_roots[cr] = macio.share_label(volume)
            if stores == macio.UNKNOWN_DEVICE and not macio.share_on_this_mac(volume):
                result.counted_shares.add(cr)
                share_volumes[cr] = volume
    return share_volumes


def _dest_is_case_sensitive(path):
    """True only when the filesystem holding `path` is probed case-sensitive."""
    try:
        return os.pathconf(path, 11) == 1  # _PC_CASE_SENSITIVE (macOS)
    except (OSError, ValueError):
        return False  # unknown filesystem behavior = assume it collapses


def offload(
    source_root,
    dest_roots,
    label,
    hash_formats=("xxh64",),
    verify_mode="full",  # "full" | "fast"
    source_reread=True,
    reverify_existing=False,  # re-hash trusted-prior files at the destinations
    event=None,  # callback(dict) for progress/JSON-lines
    loose_files=False,  # GUI-staged clones of loose files: never wipe-authorized
    selection=None,  # rel paths under source_root: copy only these files
    required_copies=2, require_qc=False, require_editorial=False,
    project="", shoot_day="", original=None, write_watch=None,
):
    """Offload source_root into <dest_root>/<label>/ for each destination.
    With `selection`, only those files (and the folders leading to them)
    are planned, rescanned and copied. Returns OffloadResult."""
    ev = event or (lambda d: None)
    if required_copies not in (2, 3):
        raise ValueError("Card release requires two or three independent copies.")
    if "xxh64" not in hash_formats:
        hash_formats = ("xxh64", *hash_formats)
    if label != os.path.basename(label) or os.path.isabs(label) or label in ("", ".", ".."):
        raise RuntimeError(f"invalid card name {label!r}: must be a single folder name")

    # Duplicate destinations are one copy; overlapping roles are refused.
    # Roots are pinned to their REAL paths: a symlinked root must never let
    # the containment/eject/identity logic reason about a different location
    # than the one actually written.
    deduped, seen_real = [], set()
    for d in dest_roots:
        rp = os.path.realpath(d)
        if rp not in seen_real:
            seen_real.add(rp)
            deduped.append(rp)
    dest_roots = deduped
    # Two destinations on one drive are allowed (the app's extra-folder
    # option), but one card folder inside another would make the outer copy
    # absorb the inner one's files. Refuse before anything is created.
    card_folders = [os.path.join(d, label) for d in dest_roots]
    # Unicode aliases are always one name (APFS and HFS+ are normalization-
    # insensitive). Case aliases are one name unless BOTH folders of a pair
    # sit on volumes probed case-sensitive, where Shoot and shoot are
    # distinct folders that main always accepted. The decision is per pair:
    # an unrelated case-insensitive destination must not fold names on a
    # case-sensitive one. Unknown or missing roots fold (fail closed).
    case_sensitive = [_dest_is_case_sensitive(d) for d in dest_roots]
    nfc_keys = [unicodedata.normalize("NFC", p) for p in card_folders]
    folded_keys = [k.casefold() for k in nfc_keys]
    for i in range(len(card_folders)):
        for j in range(i + 1, len(card_folders)):
            keys = nfc_keys if case_sensitive[i] and case_sensitive[j] else folded_keys
            a, b = keys[i], keys[j]
            # Equal keys are one folder spelled two ways (X9/Shoot and
            # X9/shoot): realpath dedupe above compares exact spellings.
            if a == b or a.startswith(b + os.sep) or b.startswith(a + os.sep):
                raise RuntimeError(
                    f"destinations nest one card folder inside another "
                    f"({card_folders[i]} and {card_folders[j]}). "
                    "Choose folders that sit side by side. Refused.")
    # Destination roots must pre-exist: creating a vanished /Volumes/<name>
    # root would silently write the "backup" onto the boot disk.
    for d in dest_roots:
        if not os.path.isdir(d):
            raise RuntimeError(f"The destination does not exist: {d}. "
                               "Is the drive still connected? Nothing was copied.")
    # The SOURCE gets the same identity discipline as destinations: pin its
    # real path now; the reread and final-scan phases are bracketed against
    # this pin (a source swapped for a symlink to a verified destination
    # would otherwise forge the second-read proof — round-11 CRITICAL).
    source_root = os.path.realpath(source_root)
    _reject_containment(source_root, dest_roots)

    result = OffloadResult(
        label=label,
        source=os.path.abspath(source_root),
        destinations=[os.path.abspath(d) for d in dest_roots],
        started_at=time.time(),
        verify_mode=verify_mode,
        source_reread_requested=bool(source_reread),
        loose_files=bool(loose_files or selection is not None),
        required_copies=required_copies, require_qc=require_qc,
        require_editorial=require_editorial, project=project, shoot_day=shoot_day,
    )
    card_roots = [os.path.join(d, label) for d in result.destinations]
    # The initial scan is the copy PLAN — tie its identity to the pin taken
    # moments later: a source swapped between scan and pin must refuse.
    _scan_st = os.lstat(source_root)
    if not stat_mod.S_ISDIR(_scan_st.st_mode):
        raise RuntimeError(f"source is not a directory: {source_root}")
    _scan_pin = (_scan_st.st_dev, _scan_st.st_ino)
    if selection is not None:
        entries, source_dirs, scan_warnings = scan_selected(source_root, selection)
    else:
        entries, source_dirs, scan_warnings = scan_source(source_root)
    # A folder swapped in meanwhile says nothing about the backup. The pin
    # below refuses it.
    if original is not None and _still_pinned(source_root, _scan_pin):
        custody.require_present(original, entries)
    if not entries:
        # A wrong mount point, failed automount, or already-wiped card scans
        # empty. all([]) is True, so letting this continue would report a
        # green fully-verified job in which nothing was read or written.
        if scan_warnings:
            # Files are visibly there, so "empty" would be wrong: say why
            # they were left out.
            raise RuntimeError(
                f"There are no copyable files on {source_root}: "
                f"{len(scan_warnings)} {'item was' if len(scan_warnings) == 1 else 'items were'} skipped, for example "
                f"{scan_warnings[0]}. Nothing was copied.")
        raise RuntimeError(
            f"There are no copyable files on {source_root}. The card is empty, "
            "or the wrong one is mounted. Nothing was copied.")
    # Camera-history is source inventory too: snapshot its existence and
    # contents BEFORE copying, so its disappearance/mutation mid-job can
    # never escape both the source-change and camera-history gates
    # (round-11 finding 3).
    _early_hist_dir = os.path.join(source_root, ASCMHL_DIRNAME)
    early_camera_inventory = None
    # Picked files are not the card: the camera's history describes clips
    # this job does not copy, so it is left on the drive.
    if selection is None and os.path.isdir(_early_hist_dir) \
            and not os.path.islink(_early_hist_dir):
        # Content-hashed baseline (round-13 finding 2): size+mtime rows let a
        # same-size rewrite with a restored timestamp impersonate the
        # scan-time evidence at every later comparison.
        early_camera_inventory = _camera_history_inventory(
            _early_hist_dir,
            hash_fn=lambda rel: _cold_hash(os.path.join(_early_hist_dir, rel), result, source=True))

    # Distinct source paths that alias one name on a case-insensitive or
    # Unicode-normalizing destination (macOS APFS default, exFAT cards) would
    # silently collapse into one destination file — and identical content
    # would even pass adjudication. Refuse before writing anything.
    # Case-ONLY collisions are legal when every destination is genuinely
    # case-sensitive (probed, fail-closed); normalization collisions are
    # always refused (even case-sensitive APFS is normalization-insensitive).
    all_dests_case_sensitive = all(_dest_is_case_sensitive(d) for d in dest_roots)
    if not all_dests_case_sensitive:
        # A distinct ASCMHL/ (case-sensitive card) would land inside this
        # app's own history folders on a case-insensitive destination.
        for e in entries:
            top = e.rel_path.split(os.sep)[0]
            if top.casefold() in (ASCMHL_DIRNAME, CAMERA_MHL_QUARANTINE) \
                    and top not in (ASCMHL_DIRNAME, CAMERA_MHL_QUARANTINE):
                raise RuntimeError(
                    f"source folder {top!r} would collide with Dumptruck's "
                    f"{top.casefold()}/ history folder on this destination. "
                    "Rename it, or use a case-sensitive destination. Refused.")
    seen_names: dict = {}
    for e in entries:
        nfc = unicodedata.normalize("NFC", e.rel_path)
        key = nfc.casefold()
        prior = seen_names.get(key)
        if prior is not None and prior[1] != e.rel_path:
            prior_nfc, prior_raw = prior
            # Same NFC form = normalization-only collision: ALWAYS refused.
            # Different NFC form = case-only collision: legal only when every
            # destination is probed case-sensitive.
            if prior_nfc == nfc or not all_dests_case_sensitive:
                raise RuntimeError(
                    f"source contains files that collide on this destination's "
                    f"filesystem: {prior_raw!r} vs {e.rel_path!r}. One would "
                    "silently shadow the other. Rename one, or use a fully "
                    "case-sensitive destination. Refused.")
        seen_names[key] = (nfc, e.rel_path)
    result.warnings.extend(scan_warnings)
    # Every scan warning is an object left behind; count them all, not by wording.
    result.uncopied_source_objects = len(scan_warnings)
    for w in scan_warnings:
        ev({"event": "source_warning", "message": w})
    # A 0-byte clip usually means the camera never finished writing it. It
    # still copies as it is; the warning goes to result.warnings, not
    # scan_warnings, so it neither counts as left behind nor trips the rescan.
    from . import media
    empty = [e.rel_path for e in entries if media.is_empty_clip(e.rel_path, e.size)]
    result.empty_clip_count = len(empty)
    if empty:
        shown = ", ".join(empty[:5]) + (f" and {len(empty) - 5} more" if len(empty) > 5 else "")
        what = "1 clip on this card is" if len(empty) == 1 else f"{len(empty)} clips on this card are"
        msg = (f"{what} empty (0 bytes): {shown}. The camera may not have finished "
               "writing them. They will be copied as they are. Check with the camera "
               "team before clearing this card.")
        result.warnings.append(msg)
        ev({"event": "source_warning", "message": msg, "empty_clip_count": len(empty)})
    total_bytes = sum(e.size for e in entries)
    ev({"event": "job_started", "label": label, "files": len(entries), "bytes": total_bytes,
        "destinations": card_roots, "verify_mode": verify_mode})

    # Pin the pre-existing destination roots, create/open the card folders
    # through dirfds, then take the per-card locks through those same
    # descriptors. Path-based makedirs/open here would sit outside the
    # round-7 NOFOLLOW boundary and could create folders or a lock file
    # through a directory swapped to a symlink after preflight.
    import fcntl as _fcntl
    root_fds = {}
    root_pins = {}
    job_locks = []
    made_roots = set()   # card folders this run created
    held_locks = {}      # card root -> its lock descriptor, once the flock is ours
    writing = []         # non-empty once every refusal point has passed

    def _begin_writing():
        # The source's folders are made only now. A job refused for space,
        # history or identity has put nothing on the drive but the card
        # folder and its lock, and _leave_as_found takes those back.
        # Created descriptor-relatively (directory structure is data).
        writing.append(True)
        for cr in card_roots:
            for d in source_dirs:
                os.close(_ensure_dir_tree(root_fds[cr], d))
    source_fd = None
    verify_admission = None
    try:
        source_fd = _open_dir_nofollow(source_root)
        _sst = os.fstat(source_fd)
        source_pin = (_sst.st_dev, _sst.st_ino)
        if source_pin != _scan_pin:
            raise RuntimeError(
                "The source changed between the scan and the start "
                "(the card was swapped or remounted). Start again. Nothing was copied.")
        result.source_identity = source_pin
        result.whole_volume = original is None and not result.loose_files and _is_volume_root(
            source_fd, source_root, source_pin)
        if result.whole_volume and any(e.identity and e.identity[0] != source_pin[0] for e in entries):
            raise RuntimeError("The card contains a second mounted drive. "
                               "Disconnect it and offload each volume separately. Nothing was copied.")
        try:
            result.incoming = custody.source_proof(
                source_fd, entries, source_dirs, early_camera_inventory is not None,
                _secure_leaf_fd, source_root, partial=selection is not None)
        except (OSError, RuntimeError) as exc:
            if not result.whole_volume:
                raise
            # A camera may be the only copy in existence. Save its readable
            # files, but never certify a new baseline from an unusable history.
            result.incoming_unusable = True
            message = (f"Cannot verify the incoming ASC MHL: {exc} "
                       "Copying for recovery only. Keep the card.")
            result.errors.append(message)
            ev({"event": "source_warning", "message": message})
        if result.incoming.scopes or result.incoming_unusable:
            reverify_existing = True
            hash_formats = tuple(dict.fromkeys((*hash_formats, *sorted(result.incoming.formats))))
        if original is not None:
            result.incoming.require_original(original, entries)
        _snapshot_source_stores(result, source_root, source_fd, source_pin)
        for dest, cr in zip(result.destinations, card_roots):
            dest_fd = _open_dir_nofollow(dest)
            made = []
            try:
                card_fd = _ensure_dir_tree(dest_fd, label, created=made)
            except OSError as e:
                # A read-only or locked drive failed with only the card name,
                # so the operator could not tell which drive to fix.
                if e.errno not in (errno.EACCES, errno.EPERM, errno.EROFS):
                    raise
                raise OSError(e.errno, f"could not create the card folder {label} "
                              f"on {dest}: {e.strerror}") from e
            finally:
                os.close(dest_fd)
            root_fds[cr] = card_fd
            if made:
                made_roots.add(cr)
            st = os.fstat(card_fd)
            root_pins[cr] = (st.st_dev, st.st_ino)
            # Second guard behind _reject_containment, in case a folder was
            # swapped between the preflight and here.
            if root_pins[cr] == source_pin:
                raise RuntimeError(
                    f"destination card folder {cr} is the source folder "
                    "itself. Refused.")

        result.destination_identities = dict(root_pins)
        share_volumes = _snapshot_destination_stores(result, card_roots, root_fds, root_pins)
        verify_admission = _VerifyAdmissionGovernor(
            card_roots, result.physical_stores_by_root)
        result.verify_schedule = verify_admission.schedule

        for cr in card_roots:
            # Another offload refused before writing takes its folder and
            # lock back (_leave_as_found). Caught in the middle of that,
            # this one finds no folder to open the lock in, or wins a flock
            # on a lock that is no longer the folder's.
            gone = RuntimeError(
                f"{cr} was being removed by another offload while this one "
                "was starting. Start this card again. Nothing was copied.")
            try:
                lfd = os.open(JOB_LOCK_NAME,
                              os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o644,
                              dir_fd=root_fds[cr])
            except FileNotFoundError:
                raise gone from None
            job_locks.append(lfd)  # tracked BEFORE flock: any failure releases all
            try:
                _fcntl.flock(lfd, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
            except OSError:
                raise RuntimeError(f"Another offload is already writing to {cr}. Wait for it "
                                   "to finish, then start this card again. Nothing was copied.")
            if not _lock_is_named(root_fds[cr], lfd):
                raise gone
            held_locks[cr] = lfd

        # Camera offload folders never legitimately contain symlinks. Audit the
        # pinned tree BEFORE creating anything below it.
        for cr in card_roots:
            _assert_no_symlinks_fd(root_fds[cr])
    except BaseException:
        _leave_as_found(result.destinations, card_roots, label, made_roots,
                        held_locks, root_fds, root_pins)
        for held in job_locks:
            try:
                os.close(held)
            except OSError:
                pass
        for fd in root_fds.values():
            try:
                os.close(fd)
            except OSError:
                pass
        if source_fd is not None:
            try:
                os.close(source_fd)
            except OSError:
                pass
        raise

    share_watch = _ShareWatch(share_volumes)
    try:
        # A CLI caller keeps the same watch alive through receipt delivery.
        # Library callers get a watch for the pinned lifetime of this call.
        result.write_watch = write_watch or macio.WriteWatch()
        if result.whole_volume:
            result.write_watch.include(source_fd)
        if verify_mode == "full":
            for fd in root_fds.values():
                result.write_watch.include(fd)
        share_watch.begin()
        result = _offload_locked(source_root, result, card_roots, entries, hash_formats,
                               verify_mode, source_reread, reverify_existing, ev,
                               source_dirs, scan_warnings, root_fds, root_pins,
                               source_pin, early_camera_inventory, source_fd,
                               verify_admission, _begin_writing,
                               selection=selection)
        # Manifests and final checks run with the descriptors and job flocks
        # still held. Keep watching shares through the manifest writes too.
        bindings = {}
        if not result.incoming_unusable and (result.whole_volume or not result.incoming_mismatches):
            bindings = _seal_manifests(result, card_roots, root_fds, root_pins, ev)
        for cr in share_watch.finish(root_fds):
            result.counted_shares.discard(cr)
            result.revoked_shares.add(cr)
        _check_sealed_copies(result, root_fds, held_locks, bindings, ev)
        # Sealing and rechecking a large copy can take time. A still-mounted
        # card alone says nothing about footage recorded during that window.
        if not result.source_grew_after_scan and not result.incoming_unusable:
            _recheck_source(result, source_fd, entries, source_dirs, scan_warnings,
                            early_camera_inventory, selection, ev)
        _check_writes(result, ev)
        if write_watch is not None and result.whole_volume and result.attestation()["eligible_for_approval"]:
            result.clearance_check = _ClearanceCheck(entries, source_dirs, early_camera_inventory,
                                                     bindings, share_volumes)
        if not _still_pinned(source_root, source_pin) and not result.errors:
            msg = "The source changed or disconnected while finishing the job. Offload again."
            result.errors.append(msg)
            ev({"event": "file_failed", "path": "(source)", "error": msg})
        return result
    finally:
        share_watch.halt()
        if write_watch is None and result.write_watch is not None:
            result.write_watch.close()
            result.write_watch = None
        if not writing:
            _leave_as_found(result.destinations, card_roots, label, made_roots,
                            held_locks, root_fds, root_pins)
        for lfd in job_locks:
            # Nested finally: a failing explicit unlock must never leak the
            # descriptor (closing releases the flock anyway; round-13).
            try:
                try:
                    _fcntl.flock(lfd, _fcntl.LOCK_UN)
                finally:
                    os.close(lfd)
            except OSError:
                pass
        for fd in root_fds.values():
            try:
                os.close(fd)
            except OSError:
                pass
        # The pinned source descriptor was leaked on every successful job
        # (round-13 finding 3): harmless under one-process-per-job, EMFILE
        # and a busy volume for any long-lived caller.
        if source_fd is not None:
            try:
                os.close(source_fd)
            except OSError:
                pass



def _device_is_solid_state(device_or_mount):
    """Return True/False for a known medium, None when diskutil cannot tell."""
    if not macio.IS_MACOS:
        return True
    import plistlib
    import subprocess

    try:
        out = subprocess.run(
            ["diskutil", "info", "-plist", device_or_mount],
            capture_output=True, timeout=15, check=True,
        ).stdout
        info = plistlib.loads(out)
        solid_state = info.get("SolidState")
        return solid_state if isinstance(solid_state, bool) else None
    except (subprocess.SubprocessError, plistlib.InvalidFileException, OSError):
        return None


class _RereadAborted(Exception):
    pass


class _SourceRereadWorker(threading.Thread):
    """Second source read, overlapped with the copy: each file is read from
    the card again as soon as the copy pass has hashed it, using the time the
    card would otherwise sit idle behind slower destinations. Results are
    only evidence; the end-of-job pass adjudicates them and re-reads anything
    this worker did not reach."""

    def __init__(self, source_fd, result):
        super().__init__(daemon=True)
        self.source_fd = source_fd
        self.result = result
        self.q = queue.Queue()
        self.hashes = {}  # id(FileResult) -> hex digest or OSError
        self._abort = threading.Event()
        self.submitted_bytes = 0
        self.done_bytes = 0

    def submit(self, fr):
        self.submitted_bytes += fr.size
        self.q.put(fr)

    def finish(self):
        self.q.put(None)

    def abort(self):
        self._abort.set()
        self.q.put(None)

    @property
    def aborted(self):
        return self._abort.is_set()

    def _check(self, n):
        if self._abort.is_set():
            raise _RereadAborted()
        self.done_bytes += n

    def drain(self, ev):
        """Wait for the remaining re-reads. When the card is slower than the
        destinations this can take minutes after the last verify, so report it
        as the re-read phase with live progress; a silent wait reads as a
        stalled drive in the app."""
        self.join(timeout=0.5)
        if not self.is_alive():
            return
        base = self.done_bytes
        total = max(self.submitted_bytes - base, 0)
        try:
            ev({"event": "source_reread_started", "total": total})
        except Exception:  # noqa: BLE001 — progress is advisory
            pass
        while self.is_alive():
            self.join(timeout=1.0)
            try:
                ev({"event": "source_reread_progress",
                    "done": min(self.done_bytes - base, total), "total": total})
            except Exception:  # noqa: BLE001
                pass

    def run(self):
        while True:
            fr = self.q.get()
            if fr is None or self._abort.is_set():
                return
            try:
                leaf = _secure_leaf_fd(self.source_fd, os.path.dirname(fr.rel_path))
                try:
                    got = _cold_hash(os.path.basename(fr.rel_path), self.result,
                                     progress=self._check, dir_fd=leaf, source=True)
                finally:
                    os.close(leaf)
            except _RereadAborted:
                return
            except OSError as e:
                got = e
            self.hashes[id(fr)] = got


def _overlap_source_reread(source_root):
    """Overlap the second source read with the copy unless the source is a
    spinning disk, where two concurrent streams would seek against each
    other. Cards and SSDs (or media diskutil cannot classify) overlap."""
    override = os.environ.get("DUMPTRUCK_OVERLAP_REREAD")
    if override in ("0", "1"):
        return override == "1"
    stores = macio.physical_stores(source_root)
    if stores == macio.UNKNOWN_DEVICE:
        return True
    return not any(_device_is_solid_state(s) is False for s in stores)


def _verify_schedule(card_roots, physical_stores_by_root, solid_state_by_store=None):
    """Choose once from the pinned topology. Unknown media retain overlap."""
    override = os.environ.get("DUMPTRUCK_VERIFY_PER_FILE")
    if override == "1":
        return "per_file"
    if override == "0":
        return "overlap"
    stores = set()
    for cr in card_roots:
        root_stores = physical_stores_by_root.get(cr, macio.UNKNOWN_DEVICE)
        if root_stores == macio.UNKNOWN_DEVICE or not root_stores:
            return "overlap"
        stores.update(root_stores)
    if len(stores) != 1:
        return "overlap"
    try:
        store = next(iter(stores))
        solid = (solid_state_by_store[store] if solid_state_by_store is not None
                 else _device_is_solid_state(store))
        return "per_file" if solid is True else "overlap"
    except Exception:
        return "overlap"


class _VerifyAdmissionGovernor:
    """Exclude rotational destination reads from writes on the same device."""

    def __init__(self, card_roots, physical_stores_by_root):
        solid_state_by_store = {}
        locks_by_store = {}
        self._stores_by_root = {}
        self.media = {}
        for cr in card_roots:
            stores = physical_stores_by_root.get(cr, macio.UNKNOWN_DEVICE)
            if stores == macio.UNKNOWN_DEVICE or not stores:
                self._stores_by_root[cr] = ()
                continue
            rotational = []
            for store in sorted(stores):
                if store not in solid_state_by_store:
                    try:
                        solid_state_by_store[store] = _device_is_solid_state(store)
                    except Exception:  # Unknown media retain overlap.
                        solid_state_by_store[store] = None
                if solid_state_by_store[store] is False:
                    locks_by_store.setdefault(store, threading.Lock())
                    rotational.append(store)
            self._stores_by_root[cr] = tuple(rotational)
            if stores == NETWORK_SHARE_STORES:
                self.media[cr] = "network"
            elif rotational:
                self.media[cr] = "rotational"
            elif all(solid_state_by_store.get(store) is True for store in stores):
                self.media[cr] = "ssd"
        self._locks_by_store = locks_by_store
        # Use this job's medium probe for both decisions. A second diskutil
        # call on the same whole disk delays even a fully duplicated roll.
        self.schedule = _verify_schedule(card_roots, physical_stores_by_root, solid_state_by_store)

    @contextlib.contextmanager
    def _admit(self, stores):
        held = []
        try:
            for store in sorted(set(stores)):
                lock = self._locks_by_store[store]
                with _defer_sigint():
                    lock.acquire()
                    held.append(lock)
            yield
        finally:
            with _defer_sigint():
                for lock in reversed(held):
                    lock.release()

    def writes(self, card_roots):
        stores = []
        for cr in card_roots:
            stores.extend(self._stores_by_root.get(cr, ()))
        return self._admit(stores)

    def verify(self, card_root):
        return self._admit(self._stores_by_root.get(card_root, ()))


class _VerifyCommitWorker(threading.Thread):
    """Per-destination verify+commit pipeline. SSD readback remains fully
    overlapped; the admission governor serializes rotational readback against
    writes and other reads on the same device. All fr/result mutation happens
    under the shared lock; verify-before-commit semantics are unchanged."""

    # Bounded: a kill/power loss discards staged-but-unverified partials, so
    # never let an arbitrarily deep backlog of fsynced temps pile up ahead of
    # verification (backpressure on the reader is the correct behavior).
    QUEUE_DEPTH = 8

    def __init__(self, result, lock, ev, card_root, pin, admission):
        super().__init__(daemon=True)
        self.q = queue.Queue(maxsize=self.QUEUE_DEPTH)
        self.result = result
        self.lock = lock
        self.ev = ev
        self.card_root = card_root
        self.pin = pin  # (st_dev, st_ino) of the card root at job start
        self.admission = admission
        self.read_bytes = 0
        self.read_seconds = 0.0
        self.normal_exit = False

    def _root_intact(self):
        """The card root must still be the SAME directory it was at preflight —
        a volume that vanished and was replaced by another mount at the same
        path must never receive commits attributed to the original."""
        try:
            st = os.lstat(self.card_root)
        except OSError:
            return False
        return stat_mod.S_ISDIR(st.st_mode) and (st.st_dev, st.st_ino) == self.pin

    def submit(self, task):
        while self.is_alive():
            try:
                self.q.put(task, timeout=0.1)
                return
            except queue.Full:
                pass
        raise RuntimeError(f"verify worker stopped: {self.card_root}")

    def finish(self):
        while self.is_alive():
            try:
                self.q.put(None, timeout=0.1)
                return
            except queue.Full:
                pass
        self.discard_queued()

    def discard_queued(self):
        # A dead worker cannot consume its queue. Discard every staged task
        # before the pinned descriptors and job lock are released.
        while True:
            try:
                task = self.q.get_nowait()
            except queue.Empty:
                break
            if task is None:
                continue
            try:
                os.remove(task["tmp"], dir_fd=task["leaf_fd"])
            except OSError:
                pass
            try:
                os.close(task["leaf_fd"])
            except OSError:
                pass
            with self.lock:
                task["fr"].dest_status[task["cr"]] = "failed"
                self.result.errors.append(
                    f"{task['entry'].rel_path} -> {task['cr']}: verify worker stopped")
            task["pending"]["failed"].set()
            task["pending"]["done"].set()

    def run(self):
        while True:
            task = self.q.get()
            if task is None:
                self.normal_exit = True
                return
            try:
                self._process(task)
            except BaseException as e:  # noqa: BLE001 — a dead worker must fail files, not vanish
                fr, entry, cr = task["fr"], task["entry"], task["cr"]
                with self.lock:
                    # Never demote a copy that already verified and committed
                    # (the exception can come from event emission AFTER commit).
                    if fr.dest_status.get(cr) not in ("verified", "size-only"):
                        fr.dest_status[cr] = "failed"
                    self.result.errors.append(
                        f"{entry.rel_path} -> {cr}: verify worker error: {e}")
            finally:
                # Per-task invariants hold on EVERY exit path: the staged temp
                # never outlives its task uncommitted, the pending counter
                # decrements exactly once, and the leaf descriptor closes.
                if not task.get("committed"):
                    try:
                        os.remove(task["tmp"], dir_fd=task["leaf_fd"])
                    except OSError:
                        pass
                try:
                    os.close(task["leaf_fd"])
                except OSError:
                    pass
                if not task.get("done_called"):
                    task["done_called"] = True
                    try:
                        self._maybe_done(task)
                    except BaseException as e:
                        with self.lock:
                            self.result.errors.append(
                                f"{task['entry'].rel_path}: verify task completion failed: {e}")
                        task["pending"]["failed"].set()
                        task["pending"]["done"].set()

    def _commit(self, task):
        """No-replace commit through the pinned leaf descriptor, then durably
        flush the directory. Returns None on success, the error otherwise."""
        try:
            _commit_noreplace(task["leaf_fd"], task["tmp"], task["final"])
            # Before the flush: a change during it must move the ctime past
            # this record, never into it.
            task["committed_identity"] = _stat_identity(task["final"], task["leaf_fd"])
            flush_err, fsync_err = macio.flush_to_media(task["leaf_fd"])
            if flush_err is not None:
                # The rename itself is not durably on media: a power cut can
                # roll the committed name back even though the file data
                # flushed. That must degrade the flush attestation, not pass.
                reason = macio.flush_failure_text(
                    flush_err, macio.describe_volume(task["leaf_fd"]), fsync_err)
                with self.lock:
                    self.result.io_flush_all = False
                    _note_flush(self.result, task["cr"], reason, fsync_err is not None)
            return None
        except FileExistsError:
            return FileExistsError(
                errno.EEXIST,
                "NAME COLLISION: a file appeared at the destination while "
                "copying. Existing file kept; new copy discarded.")
        except OSError as e:
            return e

    def _process(self, task):
        fr, entry, cr = task["fr"], task["entry"], task["cr"]
        tmp, verify_mode = task["tmp"], task["verify_mode"]
        if verify_mode == "full":
            read_error = None
            ok = False
            beat = {"done": 0, "last_emit_time": time.monotonic()}

            def _verify_progress(n):
                # A heartbeat, not evidence. Source reads pause while the last
                # copies are read back, and without this the GUI saw zero
                # bytes and called a healthy verify an I/O stall. Advisory
                # only: a failing event sink must never fail the verify.
                beat["done"] += n
                now = time.monotonic()
                # The last read always reports, so a drive that finishes
                # before the other doesn't look stuck short of the end.
                if now - beat["last_emit_time"] < 1.0 and beat["done"] < entry.size:
                    return
                beat["last_emit_time"] = now
                try:
                    self.ev({"event": "verify_progress", "path": entry.rel_path,
                             "destination": cr, "done": beat["done"],
                             "size": entry.size})
                except Exception:  # noqa: BLE001
                    pass

            # The rename moves ctime, so continuity from this readback to the
            # committed file rests on inode, size and mtime: any ordinary
            # write after this stat moves the mtime and drops the identity.
            pre_read = _stat_identity(tmp, task["leaf_fd"])
            try:
                with self.admission.verify(cr):
                    started_read = time.monotonic()
                    ok = _cold_hash(tmp, self.result, progress=_verify_progress,
                                    dir_fd=task["leaf_fd"]) == fr.hashes["xxh64"]
                    if ok:
                        self.read_seconds += time.monotonic() - started_read
                        self.read_bytes += entry.size
            except OSError as e:
                read_error = e
                with self.lock:
                    fr.errors.append(f"verify read failed at {cr}: {e}")
            if ok and not self._root_intact():
                ok = False
                read_error = OSError(5, "destination volume changed mid-job "
                                        "(mount replaced?)")
                with self.lock:
                    fr.errors.append(f"commit refused at {cr}: {read_error}")
            if ok:
                commit_error = self._commit(task)
                if commit_error is None:
                    task["committed"] = True
                    identity = task.get("committed_identity")
                    if pre_read is None or identity is None or any(
                            pre_read[k] != identity[k] for k in ("dev", "ino", "size", "mtime_ns")):
                        # Some volumes renumber files on rename. Recheck the
                        # final name in this drive's worker while the other
                        # drives can keep moving. Send the proven identity to
                        # the app so neither sealing nor the app needs a third
                        # full read. A new inode alone cannot prove continuity.
                        beat["done"] = 0
                        try:
                            with self.admission.verify(cr):
                                matched = (identity is not None and identity["size"] == entry.size
                                           and _cold_hash(task["final"], self.result,
                                                          progress=_verify_progress,
                                                          dir_fd=task["leaf_fd"]) == fr.hashes["xxh64"]
                                           and _stat_identity(task["final"], task["leaf_fd"]) == identity)
                        except OSError as e:
                            matched = False
                            read_error = e
                        if not matched:
                            reason = str(read_error or "copy changed or disappeared after rename")
                            with self.lock:
                                fr.dest_status[cr] = "failed"
                                self.result.errors.append(f"{entry.rel_path} -> {cr}: {reason}")
                            self.ev({"event": "verification_failed", "path": entry.rel_path,
                                     "destination": cr, "error": reason})
                            return
                    with self.lock:
                        if task.get("recovery"):
                            # Readback confirms what was rescued, not the
                            # original recorded by the camera. Never seal it.
                            fr.dest_status[cr] = "failed"
                        else:
                            fr.dest_status[cr] = "verified"
                            fr.dest_identity[cr] = identity
                else:
                    with self.lock:
                        fr.dest_status[cr] = ("conflict"
                                              if isinstance(commit_error, FileExistsError)
                                              else "failed")
                        self.result.errors.append(
                            f"{entry.rel_path} -> {cr}: commit failed: {commit_error}")
                    if isinstance(commit_error, FileExistsError):
                        self.ev({"event": "name_collision", "path": entry.rel_path,
                                 "destination": cr, "reason": "race"})
            else:
                with self.lock:
                    fr.dest_status[cr] = "failed"
                    reason = (f"VERIFY READ FAILED ({read_error})" if read_error
                              else "CHECKSUM MISMATCH (staged copy discarded, "
                                   "nothing committed)")
                    self.result.errors.append(f"{entry.rel_path} -> {cr}: {reason}")
                self.ev({"event": "verification_failed", "path": entry.rel_path,
                         "destination": cr,
                         "error": str(read_error) if read_error else None})
        else:
            try:
                st = os.stat(tmp, dir_fd=task["leaf_fd"], follow_symlinks=False)
                if st.st_size != entry.size:
                    with self.lock:
                        fr.dest_status[cr] = "failed"
                        self.result.errors.append(
                            f"{entry.rel_path} -> {cr}: size mismatch")
                elif not self._root_intact():
                    with self.lock:
                        fr.dest_status[cr] = "failed"
                        self.result.errors.append(
                            f"{entry.rel_path} -> {cr}: commit refused: destination "
                            "volume changed mid-job (mount replaced?)")
                else:
                    commit_error = self._commit(task)
                    if commit_error is None:
                        with self.lock:
                            fr.dest_status[cr] = "size-only"
                        task["committed"] = True
                    else:
                        with self.lock:
                            fr.dest_status[cr] = ("conflict"
                                                  if isinstance(commit_error, FileExistsError)
                                                  else "failed")
                            self.result.errors.append(
                                f"{entry.rel_path} -> {cr}: commit failed: {commit_error}")
                        if isinstance(commit_error, FileExistsError):
                            self.ev({"event": "name_collision", "path": entry.rel_path,
                                     "destination": cr, "reason": "race"})
            except OSError as e:
                with self.lock:
                    fr.dest_status[cr] = "failed"
                    self.result.errors.append(f"{entry.rel_path} -> {cr}: {e}")

    def _maybe_done(self, task):
        pending = task["pending"]
        with self.lock:
            pending["remaining"] -= 1
            last = pending["remaining"] == 0
        if last:
            fr, entry = task["fr"], task["entry"]
            try:
                self.ev(_file_done_event(fr, entry))
            except BaseException as e:  # noqa: BLE001 — a dying event sink must
                # never kill the worker (an unjoined worker hangs the drain).
                with self.lock:
                    self.result.errors.append(
                        f"{entry.rel_path}: event emission failed: {e}")
            finally:
                # Releases a reader waiting at the file boundary (per-file
                # verify scheduling); set on every path so it can never hang.
                pending["done"].set()


# How far "_2", "_3"… go before a second file of one name is given up on.
BESIDE_LIMIT = 999


def _beside_name(name, n):
    """"C0001.MP4" -> "C0001_2.MP4": the name a file takes when a different
    file already has its own. The number goes before the extension so the
    file still opens as what it is; the stem is trimmed, never the number or
    the extension, to stay inside the 255-byte name limit."""
    stem, ext = os.path.splitext(name)
    tail = f"_{n}{ext}"
    while stem and len((stem + tail).encode("utf-8")) > 255:
        stem = stem[:-1]
    return stem + tail


def _size_text(n):
    """Decimal units, to match the sizes the app shows everywhere else."""
    for unit in ("bytes", "KB", "MB", "GB", "TB"):
        if n < 1000 or unit == "TB":
            return f"{n} bytes" if unit == "bytes" else f"{n:.1f} {unit}"
        n /= 1000


def _name_key(rel):
    """One key per destination name: APFS and exFAT fold case and Unicode."""
    return unicodedata.normalize("NFC", rel.replace(os.sep, "/")).casefold()


def _place_beside(root_fd, rel_path, size, want_hash, result, reserved, *, recovery=False):
    """Where a file goes when a DIFFERENT file already has its name at this
    destination. Returns ("match", rel, identity) when an earlier run
    already saved these exact bytes beside it, else ("free", rel, None) for
    the first numbered name nothing uses. `reserved` holds name keys that are spoken for: every
    path the source carries, and names handed out earlier in this run.
    Raises OSError when the folder cannot be read or no name is free."""
    rel_dir, name = os.path.dirname(rel_path), os.path.basename(rel_path)
    leaf = _secure_leaf_fd(root_fd, rel_dir)
    try:
        for n in range(1 if recovery else 2, BESIDE_LIMIT + 1):
            if recovery:
                suffix = ".mismatch" if n == 1 else f"_{n}.mismatch"
                candidate = name.encode("utf-8")[:255 - len(suffix)].decode("utf-8", "ignore") + suffix
            else:
                candidate = _beside_name(name, n)
            rel = os.path.join(rel_dir, candidate) if rel_dir else candidate
            if _name_key(rel) in reserved:
                continue
            try:
                st = os.stat(candidate, dir_fd=leaf, follow_symlinks=False)
            except FileNotFoundError:
                return "free", rel, None
            if stat_mod.S_ISREG(st.st_mode) and st.st_size == size \
                    and _cold_hash(candidate, result, dir_fd=leaf) == want_hash:
                # The stat was taken before the read: the pre-seal recheck
                # compares against it.
                return "match", rel, _file_identity(st)
        raise OSError(errno.EEXIST, f"every name up to "
                                    f"{_beside_name(name, BESIDE_LIMIT)} is in use")
    finally:
        os.close(leaf)


def _file_identity(st):
    return {"dev": st.st_dev & 0xFFFFFFFF, "ino": st.st_ino, "size": st.st_size,
            "mtime_ns": st.st_mtime_ns, "ctime_ns": st.st_ctime_ns}


def _identity_fields(identity):
    """hasher.file_identity's tuple in the form the app reads."""
    dev, ino, size, mtime_ns, ctime_ns = identity
    return {"dev": dev & 0xFFFFFFFF, "ino": ino, "size": size,
            "mtime_ns": mtime_ns, "ctime_ns": ctime_ns}


def _stat_identity(name, leaf_fd):
    """Stat identity of a destination file, or None. Taken right after the
    commit of a verified copy, any later write or replacement changes the
    inode, size, mtime or ctime, so a match lets the app trust this run's
    readback instead of hashing again. A miss only costs the app a re-hash."""
    try:
        st = os.stat(name, dir_fd=leaf_fd, follow_symlinks=False)
    except OSError:
        return None
    if not stat_mod.S_ISREG(st.st_mode):
        return None
    return _file_identity(st)


def _file_done_event(fr, entry):
    """A file's closing event. "saved_as" is present only when the file sits
    under another name at some destination (card folder -> path there): the
    app watches the copies it was told about, and the hash in this event
    belongs to that file, not to the one at the card path."""
    event = {"event": "file_done", "path": entry.rel_path, "bytes": entry.size,
             "outcome": fr.outcome(), "xxh64": fr.hashes.get("xxh64"),
             "status": fr.dest_status}
    if fr.dest_names:
        event["saved_as"] = dict(fr.dest_names)
    if fr.dest_identity:
        event["identity"] = {cr: dict(i) for cr, i in fr.dest_identity.items()
                             if fr.dest_status.get(cr) == "verified"}
    return event


def _space_needed(card_root, entry, reserved=frozenset()):
    """Bytes this file will add under card_root, for the free-space
    preflight. A file not there yet adds its size. So does one whose name a
    different-sized file already has: it is saved beside that file, unless
    an earlier run already saved it there. A file of the same size adds
    nothing: it is the same file, or content decides later (a same-size
    different file is rare, and running out of room for it fails that file
    cleanly, not the files before it). `reserved` is the name keys of the
    card's own paths; numbered names are walked the way _place_beside walks
    them, skipping those."""
    dest = os.path.join(card_root, entry.rel_path)
    try:
        if os.stat(dest).st_size == entry.size:
            return 0
    except OSError:
        return entry.size
    rel_dir, name = os.path.split(entry.rel_path)
    for n in range(2, BESIDE_LIMIT + 1):
        candidate = os.path.join(rel_dir, _beside_name(name, n))
        if _name_key(candidate) in reserved:
            continue
        try:
            if os.stat(os.path.join(card_root, candidate)).st_size == entry.size:
                return 0
        except OSError:
            break
    return entry.size


def _reader_loop(source_root, result, card_roots, entries, hash_formats,
                 verify_mode, reverify_existing, history, verify_workers,
                 iolock, ev, root_fds, source_fd, verify_admission,
                 on_source_hashed=None, source_pin=None, root_pins=None,
                 fat_roots=None):
    """The card-reader producer: one sequential pass over the source, staging
    writes and handing verify/commit to the per-destination pipeline workers.
    All destination I/O flows through the pinned root descriptors in root_fds."""
    progress_beat = {"last_emit_time": 0.0}
    # Names a file saved beside another may not take: a path the card itself
    # carries would collide with that file when its turn comes.
    reserved_names = {_name_key(e.rel_path) for e in entries}
    # Destinations that stopped taking files (full, read-only or unplugged).
    # Retrying them for every remaining file only buried the one real cause
    # under thousands of identical errors.
    dead = {}  # card root -> plain reason

    def _root_gone(path, pin):
        # The same identity test _source_intact and _require_pinned use: a
        # pulled card or drive fails it, one unreadable file does not.
        return pin is not None and not _still_pinned(path, pin)

    def _dead_reason(cr, err):
        # Not on ENOSPC: a full drive may still take the smaller files after
        # the one that did not fit.
        code = getattr(err, "errno", None)
        if code == errno.EROFS:
            return "the drive became read-only"
        if _root_gone(cr, (root_pins or {}).get(cr)):
            return "the drive was unplugged or its folder was moved"
        return None  # possibly one bad file: keep trying this drive

    def _mark_dead(cr, entry, reason):
        if cr in dead:
            return
        dead[cr] = reason
        msg = (f"{cr} stopped accepting files at {entry.rel_path} ({reason}). "
               "The files after it were not copied to it.")
        with iolock:
            result.errors.append(msg)
        ev({"event": "source_warning", "message": msg})

    def _not_copied(rest, why):
        # Recorded as failed so the counts and the receipt cover every file
        # on the card; nothing is read for them.
        for e in rest:
            fr_ = FileResult(rel_path=e.rel_path, size=e.size, mtime_ns=e.mtime_ns)
            fr_.dest_status = {cr: "failed" for cr in card_roots}
            fr_.errors.append(f"not copied: {why}")
            result.files.append(fr_)
            ev({"event": "file_done", "path": e.rel_path, "bytes": e.size,
                "outcome": "failed", "xxh64": None, "status": fr_.dest_status})

    for i, entry in enumerate(entries):
        if card_roots and len(dead) == len(card_roots):
            _not_copied(entries[i:], "no destination drive was accepting files")
            break
        source_file = os.path.join(source_root, entry.rel_path)
        fr = FileResult(rel_path=entry.rel_path, size=entry.size, mtime_ns=entry.mtime_ns)
        result.files.append(fr)
        dest_files = {cr: os.path.join(cr, entry.rel_path) for cr in card_roots}
        histkey = entry.rel_path.replace(os.sep, "/")

        # Per destination: trusted-prior (metadata match AND recorded in the
        # destination's own verified history), conflict (exists otherwise), absent.
        state = {}
        state_errors = {}
        twins = set()  # destinations whose file has the source's size and date
        for cr in dest_files:
            if cr in dead:
                state[cr] = "dead"
                continue
            if entry.rel_path in (fat_roots or {}).get(cr, ()):
                state[cr] = "too_big"
                continue
            hist = history[cr].get(histkey)
            leaf_fd = None
            try:
                leaf_fd = _secure_leaf_fd(root_fds[cr], os.path.dirname(entry.rel_path))
                try:
                    st = os.stat(os.path.basename(entry.rel_path), dir_fd=leaf_fd,
                                 follow_symlinks=False)
                    exists = True
                except FileNotFoundError:
                    st = None
                    exists = False
                twin = exists and _metadata_match_at(
                    leaf_fd, os.path.basename(entry.rel_path), entry)
                # The damage label also accepts HFS+'s whole-second time;
                # trust (and so the verdict) still needs the exact match.
                if twin or (exists and _metadata_match_at(
                        leaf_fd, os.path.basename(entry.rel_path), entry, coarse=True)):
                    twins.add(cr)
                if (twin and hist and hist.get("size") == entry.size
                        and not reverify_existing):
                    state[cr] = "trusted"
                    fr.seal_identity[cr] = _file_identity(st)
                elif exists:
                    state[cr] = "conflict"
                else:
                    state[cr] = "absent"
            except OSError as e:
                # A vanished/non-directory/symlinked parent is destination
                # tampering, not an absent file that may be recreated through
                # a path. Hash the source as usual but fail this destination.
                state[cr] = "unreadable"
                state_errors[cr] = e
                reason = _dead_reason(cr, e)
                if reason is not None:
                    _mark_dead(cr, entry, reason)
                    state[cr] = "dead"
            finally:
                if leaf_fd is not None:
                    os.close(leaf_fd)

        if state and all(s == "trusted" for s in state.values()):
            fr.skipped = True
            result.trusted_prior_files += 1
            # 'trusted' is a DISTINCT status: these bytes were NOT read this
            # run and must never be re-sealed into a new manifest generation.
            fr.dest_status = {cr: "trusted" for cr in card_roots}
            ev({"event": "file_skipped_duplicate", "path": entry.rel_path,
                "bytes": entry.size, "basis": "prior verified generation"})
            continue

        to_write = {cr: dest_files[cr] for cr, s in state.items() if s == "absent"}
        ev({"event": "file_started", "path": entry.rel_path, "bytes": entry.size})

        def _progress(rel, done, size):
            # One event per 4 MiB chunk reached the app hundreds of times a
            # second per card, and each one re-laid out SwiftUI on the main
            # thread: two cards pinned a core at 100% (Joshua, 2026-10-12).
            # done is cumulative, so skipped events lose nothing; the last
            # chunk of a file always goes out.
            now = time.monotonic()
            if done < size and now - progress_beat["last_emit_time"] < PROGRESS_INTERVAL_S:
                return
            progress_beat["last_emit_time"] = now
            ev({"event": "file_progress", "path": rel, "done": done, "size": size})

        write_errors = {}
        # Staged by the second read of a file saved beside another. Kept
        # apart from write_errors: _copy_one clears the dictionary it is
        # handed when an interrupt lands mid-drain, and that must not drop
        # the first read's staged copies from this loop's cleanup.
        beside_staged = {}
        try:
            with verify_admission.writes(to_write):
                fr_hashes, write_errors, source_error, io_flags = _copy_one(
                    source_file, entry,
                    [(df, root_fds[cr]) for cr, df in to_write.items()],
                    hash_formats, _progress, source_fd=source_fd,
                    staged_out=write_errors, write_watch=result.write_watch)
            if macio.IS_MACOS and not io_flags.get("source_nocache"):
                result.io_source_nocache_all = False
            if macio.IS_MACOS and to_write:
                result.io_nocache_all &= io_flags["writers_nocache"]
                result.io_flush_all &= io_flags["writers_flush"]
                for cr, df in to_write.items():
                    if df in io_flags.get("flush_failures", {}):
                        _note_flush(result, cr, io_flags["flush_failures"][df],
                                    df in io_flags.get("flush_hard", ()))
            if source_error is not None:
                if isinstance(source_error, SourceChangedError):
                    # The message already names the file.
                    fr.errors.append(str(source_error))
                    result.errors.append(str(source_error))
                else:
                    fr.errors.append(f"source read failed: {source_error}")
                    result.errors.append(
                        f"{entry.rel_path}: source read failed: {source_error}")
                for cr in to_write:
                    fr.dest_status[cr] = "failed"
                # The non-write destinations were adjudicated before the read:
                # record them so the receipt and file_done status are complete
                # and a trusted copy still counts as accepted on trust (review
                # of the round-3 R3-06 fix, finding A). The run is failed
                # regardless; this keeps the counts honest.
                for cr, s in state.items():
                    if s == "trusted":
                        fr.dest_status[cr] = "trusted"
                    elif s in ("unreadable", "dead", "too_big", "conflict"):
                        # A same-named file that could not be compared, since
                        # the card could not be read, is not a copy either.
                        fr.dest_status[cr] = "failed"
                if any(s == "trusted" for s in state.values()):
                    result.trusted_prior_files += 1
                ev({"event": "file_failed", "path": entry.rel_path, "error": str(source_error)})
                ev({"event": "file_done", "path": entry.rel_path, "bytes": entry.size,
                    "outcome": "failed", "xxh64": None, "status": fr.dest_status})
                if _root_gone(source_root, source_pin):
                    # The card is gone, so every later file would fail the
                    # same way. Stop reading and fall through to sealing, so
                    # the files already verified are still recorded.
                    msg = (f"The card was removed or stopped responding at file "
                           f"{i + 1} of {len(entries)}. Files already verified stay "
                           "on the drives. Reinsert the card and run it again to "
                           "copy the rest.")
                    result.errors.append(msg)
                    ev({"event": "source_warning", "message": msg})
                    _not_copied(entries[i + 1:], "the card was removed")
                    break
                continue
            mismatch = result.incoming.compare(entry.rel_path, fr_hashes)
            if mismatch:
                result.incoming_mismatches.add(entry.rel_path)
                if result.whole_volume:
                    mismatch += " Saving available bytes separately with a .mismatch suffix."
                fr.errors.append(mismatch)
                result.errors.append(mismatch)
                ev({"event": "file_failed", "path": entry.rel_path, "error": mismatch})
                if not result.whole_volume:
                    fr.dest_status = {cr: "failed" for cr in card_roots}
                    ev(_file_done_event(fr, entry))
                    continue
            fr.hashes = fr_hashes
            if on_source_hashed is not None:
                on_source_hashed(fr)

            # Trusted/conflict adjudication FIRST (workers must see final statuses
            # for every non-write destination before they compute the outcome).
            differs = []  # destinations holding a DIFFERENT file under this name
            damaged = {}  # cr -> why the file already there looks damaged
            for cr, st_ in state.items():
                if mismatch and st_ in ("absent", "conflict"):
                    differs.append(cr)
                elif st_ == "dead":
                    fr.dest_status[cr] = "failed"
                    fr.errors.append(f"not copied to {cr}: {dead[cr]}")
                elif st_ == "too_big":
                    # Named once up front in a warning; no file_failed here.
                    fr.dest_status[cr] = "failed"
                    fr.errors.append(f"not copied to {cr}: too large for a FAT32 drive")
                    with iolock:
                        result.errors.append(
                            f"{entry.rel_path} -> {cr}: larger than 4 GB, which a FAT32 "
                            "drive cannot hold. Not copied there.")
                elif st_ == "unreadable":
                    fr.dest_status[cr] = "failed"
                    err = state_errors[cr]
                    fr.errors.append(f"{_dest_path_problem(err)} at {cr}: {err}")
                    with iolock:
                        result.errors.append(
                            f"{entry.rel_path} -> {cr}: {_dest_path_problem(err)}: {err}")
                elif st_ == "trusted":
                    hist_hash = (history[cr].get(histkey) or {}).get("hashes", {}).get("xxh64")
                    if fr.hashes and hist_hash and hist_hash != fr.hashes.get("xxh64"):
                        fr.dest_status[cr] = "failed"
                        with iolock:
                            result.errors.append(
                                f"{entry.rel_path} -> {cr}: earlier copy no longer matches current "
                                "source (the source changed, or the saved checksum history no "
                                "longer matches). Nothing skipped. Compare both files before clearing the card.")
                        ev({"event": "trusted_divergence", "path": entry.rel_path,
                            "destination": cr})
                        continue
                    fr.dest_status[cr] = "trusted"
                elif st_ == "conflict":
                    # Same path at destination but NOT backed by verified history
                    # with matching metadata: content decides, never timestamps.
                    # Read through a NOFOLLOW-walked descriptor: a symlink planted
                    # after preflight must never adjudicate as "matching content".
                    try:
                        _adj_leaf = _secure_leaf_fd(root_fds[cr],
                                                    os.path.dirname(entry.rel_path))
                        try:
                            # Before the read: a rewrite during or after it
                            # moves the mtime past this record.
                            _adj_st = os.stat(os.path.basename(entry.rel_path),
                                              dir_fd=_adj_leaf, follow_symlinks=False)
                            existing = _cold_hash(os.path.basename(entry.rel_path),
                                                  result, dir_fd=_adj_leaf)
                        finally:
                            os.close(_adj_leaf)
                    except OSError as e:
                        existing = None
                        fr.errors.append(f"conflict read failed at {cr}: {e}")
                    if existing == fr.hashes.get("xxh64"):
                        fr.dest_status[cr] = "skipped"
                        fr.seal_identity[cr] = _file_identity(_adj_st)
                        ev({"event": "file_skipped_content_match", "path": entry.rel_path,
                            "bytes": entry.size, "destination": cr})
                    elif existing is None:
                        # The file there could not be read, so nothing says
                        # what it is. Leave it and do not guess a second name.
                        fr.dest_status[cr] = "conflict"
                        with iolock:
                            result.errors.append(
                                f"{entry.rel_path} -> {cr}: a file with this name is already "
                                "there and could not be read to compare. It was left as it "
                                "is and this one was not copied.")
                        ev({"event": "name_collision", "path": entry.rel_path, "destination": cr,
                            "reason": "unreadable"})
                    else:
                        differs.append(cr)
                        # An older version of a file is ordinary. A file that
                        # no longer matches its own sealed checksum, or that
                        # has the card file's exact size and date but other
                        # bytes, is damage, and the operator is told.
                        sealed = (history[cr].get(histkey) or {}).get("hashes", {}).get("xxh64")
                        if ASCMHL_DIRNAME in entry.rel_path.casefold().split("/")[:-1]:
                            damaged[cr] = ("is part of a different checksum history. "
                                           "Choose a new shuttle label")
                        elif sealed and sealed != existing:
                            damaged[cr] = ("no longer matches its own checksum record, "
                                           "so it is damaged")
                        elif cr in twins:
                            damaged[cr] = ("has the same size and date as the card's file "
                                           "but different contents, so one of the two is damaged")
                        elif not sealed:
                            damaged[cr] = ("has no original checksum to confirm that it is "
                                           "an intact earlier version")

            # Saving the good bytes beside a damaged prior copy protects
            # them, but the original path is still wrong for editorial.
            result.damaged_roots.update(damaged)
            # A different file already has this name. Nothing is overwritten
            # and the copy does not stop: this file is saved beside it under
            # the next free number ("C0001_2.MP4"). Cameras rewrite their index
            # files and reuse clip numbers, so a card dumped twice into one
            # folder hit this every time and failed the whole job (Joshua,
            # 2026-11-09: copy it safely, overwrite nothing, do not refuse).
            # The second read is checked against the first, and the staged
            # copy goes through the same verify-then-commit path as any file.
            beside = {}  # cr -> (absolute path, path below the card root)
            for cr in differs:
                try:
                    kind, rel, matched = _place_beside(
                        root_fds[cr], entry.rel_path, entry.size,
                        fr.hashes.get("xxh64"), result, reserved_names, recovery=bool(mismatch))
                except OSError as e:
                    to_write.pop(cr, None)
                    fr.dest_status[cr] = "conflict"
                    with iolock:
                        result.errors.append(
                            f"{entry.rel_path} -> {cr}: a different file with this name is "
                            f"already there and a second copy could not be saved beside it "
                            f"({e}). The existing file was left as it is and this one was "
                            "not copied.")
                    ev({"event": "name_collision", "path": entry.rel_path, "destination": cr,
                        "reason": "no_free_name"})
                    continue
                fr.dest_names[cr] = rel
                if mismatch and kind == "match":
                    to_write.pop(cr, None)
                    fr.dest_status[cr] = "failed"
                elif mismatch and cr in to_write:
                    # Already staged in this directory. Commit to the recovery
                    # name without asking the camera to read the file again.
                    continue
                elif kind == "match":
                    fr.dest_status[cr] = "skipped"
                    fr.seal_identity[cr] = matched
                    ev({"event": "file_skipped_content_match", "path": entry.rel_path,
                        "bytes": entry.size, "destination": cr})
                    if cr in damaged:
                        # Still there and still damaged: say so on every run
                        # that reads it, not only the one that saved the copy.
                        note = (f"{entry.rel_path} on {cr}: the copy that was already "
                                f"there {damaged[cr]}. The card's file is saved beside "
                                f"it as {os.path.basename(rel)}.")
                        with iolock:
                            result.warnings.append(note)
                        ev({"event": "source_warning", "message": note})
                else:
                    beside[cr] = (os.path.join(cr, rel), rel)
            if mismatch:
                reserved_names.update(_name_key(rel) for rel in fr.dest_names.values())
            if beside:
                with verify_admission.writes({cr: df for cr, (df, _rel) in beside.items()}):
                    again, _staged, again_error, again_flags = _copy_one(
                        source_file, entry,
                        [(df, root_fds[cr], rel) for cr, (df, rel) in beside.items()],
                        # Progress here too: a silent re-read of a 2 GB clip
                        # showed "I/O stalled, check cables" on a healthy card.
                        hash_formats, _progress, source_fd=source_fd,
                        staged_out=beside_staged, write_watch=result.write_watch)
                if again_error is None and again.get("xxh64") != fr.hashes.get("xxh64"):
                    again_error = OSError(5, "the card returned different bytes on a second read")
                if again_error is not None:
                    # The staged copies stay in beside_staged: the finally
                    # below removes them, since no worker ever owned them.
                    for cr in beside:
                        fr.dest_status[cr] = "failed"
                        fr.dest_names.pop(cr, None)
                        lead = ("" if isinstance(again_error, SourceChangedError)
                                else "source read failed: ")
                        fr.errors.append(f"{lead}{again_error}")
                        with iolock:
                            result.errors.append(
                                f"{entry.rel_path} -> {cr}: {lead}{again_error}")
                    ev({"event": "file_failed", "path": entry.rel_path,
                        "error": str(again_error)})
                else:
                    # One table from here on: submission and cleanup both
                    # read write_errors. Moved under a deferred interrupt so
                    # no staged copy is ever in neither table.
                    with _defer_sigint():
                        write_errors.update(beside_staged)
                        beside_staged.clear()
                    if macio.IS_MACOS:
                        if not again_flags.get("source_nocache"):
                            result.io_source_nocache_all = False
                        result.io_nocache_all &= again_flags["writers_nocache"]
                        result.io_flush_all &= again_flags["writers_flush"]
                    for cr, (df, rel) in beside.items():
                        if macio.IS_MACOS and df in again_flags.get("flush_failures", {}):
                            _note_flush(result, cr, again_flags["flush_failures"][df],
                                        df in again_flags.get("flush_hard", ()))
                        reserved_names.add(_name_key(rel))
                        to_write[cr] = df
                    ev({"event": "file_kept_both", "path": entry.rel_path,
                        "saved_as": {cr: rel for cr, (_df, rel) in beside.items()}})
                    for cr, (_df, rel) in beside.items():
                        if cr in damaged:
                            note = (f"{entry.rel_path} on {cr}: the copy that was already "
                                    f"there {damaged[cr]}. The card's file was saved beside "
                                    f"it as {os.path.basename(rel)}.")
                            with iolock:
                                result.warnings.append(note)
                            ev({"event": "source_warning", "message": note})
            if any(s == "trusted" for s in fr.dest_status.values()):
                # Mixed run: trusted on some destinations, written or adjudicated
                # on the rest. The trusted copies were still never read, so the
                # file counts against wipe authorization exactly like a file
                # trusted everywhere (round-3 R3-06).
                result.trusted_prior_files += 1

            # Hand staged temps to the per-destination verify pipeline. SSD roots
            # remain overlapped; rotational roots may consume the natural gap.
            tasks = []
            for cr, df in to_write.items():
                err, tmp, leaf_fd = write_errors[df]
                if err is not None:
                    fr.dest_status[cr] = "failed"
                    fr.errors.append(f"write failed at {cr}: {err}")
                    with iolock:
                        result.errors.append(f"{entry.rel_path} -> {cr}: {err}")
                    reason = _dead_reason(cr, err)
                    if reason is not None:
                        _mark_dead(cr, entry, reason)
                    continue
                tasks.append((cr, tmp, leaf_fd))
            if tasks:
                pending = {"remaining": len(tasks), "done": threading.Event(),
                           "failed": threading.Event()}
                for cr, tmp, leaf_fd in tasks:
                    with _defer_sigint():
                        verify_workers[cr].submit({
                            "fr": fr, "entry": entry, "cr": cr,
                            "tmp": tmp, "leaf_fd": leaf_fd,
                            "final": os.path.basename(fr.dest_rel(cr)),
                            "verify_mode": "full" if mismatch else verify_mode,
                            "recovery": bool(mismatch), "pending": pending})
                        # The worker now owns this temp and descriptor.
                        write_errors[to_write[cr]] = (None, tmp, None)
                if result.verify_schedule == "per_file":
                    while not pending["done"].wait(0.1):
                        if any(not verify_workers[cr].is_alive() for cr, _, _ in tasks):
                            raise RuntimeError(
                                f"verify worker stopped while waiting for {entry.rel_path}")
                    if pending["failed"].is_set():
                        raise RuntimeError(
                            f"verify task completion failed for {entry.rel_path}")
            else:
                ev(_file_done_event(fr, entry))
        finally:
            # Adjudication and task submission can both raise after staging.
            # Release only copies whose ownership never reached a worker.
            with _defer_sigint():
                for _err, tmp, leaf_fd in (list(write_errors.values())
                                           + list(beside_staged.values())):
                    if leaf_fd is not None:
                        try:
                            os.remove(tmp, dir_fd=leaf_fd)
                        except OSError:
                            pass
                        try:
                            os.close(leaf_fd)
                        except OSError:
                            pass



def _archive_candidate(result, root):
    """A mixed continuation can verify one drive while trusting another from history.
    Match the individual file states required by receipts.original_files.
    The archive still has to read the finished receipt and verify every file.
    """
    if (not result.files or result.incoming_failed or result.damaged_roots
            or root in result.identity_failed_roots or result.secondary_of):
        return False
    names = set()
    for item in result.files:
        name = item.dest_rel(root)
        if (item.skipped or not item.hashes.get("xxh64") or name in names
                or item.dest_status.get(root) not in ("verified", "skipped")):
            return False
        names.add(name)
    return all(name not in names and isinstance(digest, str) and len(digest) == 16
               for name, (_, digest) in result.retained_files.get(root, {}).items())


def _archive_source(worker, network=False):
    """Only time successful verification reads, never waits for writes or another drive."""
    info = {"deviceID": str(worker.pin[0]), "folderID": str(worker.pin[1]),
            "medium": "network" if network else worker.admission.media.get(worker.card_root, "unknown")}
    # Ignore short bursts and tiny metadata files. The rate describes this
    # roll's checks, not a benchmark of the drive or a clearance signal.
    if worker.read_bytes >= 16 * 1024 * 1024 and worker.read_seconds >= 0.25:
        info["readBps"] = int(worker.read_bytes / worker.read_seconds)
    return info


def _offload_locked(source_root, result, card_roots, entries, hash_formats,
                    verify_mode, source_reread, reverify_existing, ev,
                    initial_dirs, initial_warnings, root_fds, root_pins,
                    source_pin, early_camera_inventory, source_fd,
                    verify_admission, begin_writing, selection=None):
    label = result.label

    def _source_intact(when):
        """The source path must still be the SAME directory it was at pin time
        — a source swapped for a symlink to a verified destination would let
        the re-read 'prove' the copy against itself (round-11 CRITICAL)."""
        ok = _still_pinned(source_root, source_pin)
        if not ok:
            result.errors.append(
                f"The source changed {when} (the card was swapped or "
                "remounted), so this run's read of the card proves nothing. "
                "Offload again from the card.")
        return ok
    iolock = threading.Lock()
    _raw_ev = ev
    _ev_lock = threading.Lock()

    def ev(d):  # noqa: A001 — thread-safe event emission (workers + reader)
        with _ev_lock:
            _raw_ev(d)

    # Reconcile stale partials from a previous kill/power loss (ours alone —
    # match the exact generated suffix, never a legitimate filename that merely
    # contains the substring).
    import re as _re
    _partial_re = _re.compile(r"\.dumptruck-partial-\d+-\d+$")
    for cr in card_roots:
        _remove_stale_partials_fd(root_fds[cr], _partial_re, result)

    # Prior sealed generations are the ONLY basis for skipping a file — and
    # only when their chain validates end-to-end. mhl's history API is
    # path-based (dirfd-native mhl I/O is the structural backlog item), so
    # every path-based read inside the pinned lifetime is BRACKETED by
    # identity checks: trust must never be granted from a directory that is
    # not the pinned destination (round-9 finding 4).
    def _require_pinned(cr, when):
        if not _still_pinned(cr, root_pins[cr]):
            raise RuntimeError(
                f"{cr}: the destination changed {when} (the drive was "
                "swapped or remounted). Start again. Nothing was copied.")

    def _hist_warn(msg):
        result.warnings.append(msg)
        ev({"event": "source_warning", "message": msg})
    history = {}
    for cr in card_roots:
        _require_pinned(cr, "before reading checksum history")
        history[cr], _hist_ident = _load_history(cr, warn=_hist_warn,
                                                 root_fd=root_fds[cr])
        _require_pinned(cr, "after reading checksum history")
        if history[cr]:
            # Custody identity captured UNDER the validation lock, for the
            # sealing-time binding recheck (round-14 finding 1): trust
            # granted from this history is void if ascmhl/ is renamed and
            # replaced at any point before sealing completes. A post-return
            # stat here would already be too late — it could pin an impostor.
            result.history_binding_by_root[cr] = _hist_ident

    # A numbered chain file would leave a nested roll unreadable. Check every
    # drive before adding a new take or generation to any existing shuttle.
    custody.check_shuttle_chains(source_fd, entries, root_fds)

    # Free-space preflight: refuse before the first byte, not at ENOSPC.
    # Files not there yet consume space, and so do files saved beside a
    # different file of the same name (_space_needed); trusted and
    # content-matched files are hashed, never written. Destinations sharing
    # one filesystem or one APFS container share one pool.
    needed_by_dev, free_by_dev, roots_by_dev = {}, {}, {}
    reserved_names = frozenset(_name_key(e.rel_path) for e in entries)
    for cr in card_roots:
        _require_pinned(cr, "before the free-space check")
        try:
            dev = os.stat(cr).st_dev
            # APFS volumes of one container (/dev/diskNsM, same diskN) have
            # their own st_dev but draw on the container's free space.
            vol = macio.describe_volume(root_fds[cr])
            if vol is not None and vol[1] == "apfs":
                m = _re.match(r"/dev/(disk\d+)s\d+", vol[3])
                if m:
                    dev = ("apfs-container", m.group(1))
            st = os.statvfs(cr)
            free = st.f_bavail * st.f_frsize
            free_by_dev[dev] = min(free, free_by_dev.get(dev, free))
            roots_by_dev.setdefault(dev, []).append(cr)
            # Each file takes whole allocation units (exFAT clusters run to
            # 128 KiB or more). On macOS that unit is f_frsize; f_bsize is
            # the I/O size (1 MiB on APFS). Capped at 1 MiB so a network
            # share reporting a huge block size does not inflate the estimate.
            unit = min(max(st.f_frsize or 1, 512), 1024 * 1024)
            needed = 0
            # A FAT32 drive never receives the clips over 4 GiB (see below),
            # so they must not count against its free space.
            fat = vol is not None and vol[1] == "msdos"
            for e in entries:
                if fat and e.size > 0xFFFFFFFF:
                    continue
                n = _space_needed(cr, e, reserved_names)
                needed += -(-n // unit) * unit  # 0 stays 0
            needed_by_dev[dev] = needed_by_dev.get(dev, 0) + needed
        except OSError as e:
            raise RuntimeError(
                f"{cr}: free-space check could not inspect "
                f"destination: {e}") from e
        finally:
            _require_pinned(cr, "after the free-space check")
    for dev, needed in needed_by_dev.items():
        free = free_by_dev[dev]
        need = int(needed * 1.02 + 64 * 1024 * 1024)
        if needed and free < need:
            raise RuntimeError(
                f"not enough space on the drive holding "
                f"{', '.join(roots_by_dev[dev])}: this card needs about "
                f"{_size_text(need)} including a small safety margin, and "
                f"{_size_text(free)} is free. Nothing was written. Free some "
                f"space or choose a bigger drive.")

    # FAT32 cannot hold a file over 4 GiB - 1. Warn, and fail only those
    # files at that drive; everything else still copies (warn, don't gate).
    fat_roots = {}
    for cr in card_roots:
        vol = macio.describe_volume(root_fds[cr])
        too_big = [e for e in entries if e.size > 0xFFFFFFFF]
        if vol is not None and vol[1] == "msdos" and too_big:
            fat_roots[cr] = {e.rel_path for e in too_big}
            biggest = max(too_big, key=lambda e: e.size)
            what = "1 file" if len(too_big) == 1 else f"{len(too_big)} files"
            msg = (f"{cr} is formatted FAT32 (MS-DOS), which cannot hold files over "
                   f"4 GB. {what} will not be copied there (largest: {biggest.rel_path}, "
                   f"{_size_text(biggest.size)}). Reformat the drive as exFAT or APFS "
                   "to copy them.")
            result.warnings.append(msg)
            ev({"event": "source_warning", "message": msg})

    # Every refusal point has passed: from here the job writes.
    begin_writing()

    # Workers start only after every preflight refusal point has passed, and
    # the drain lives in a finally: no exit path — ENOSPC mid-loop, a dying
    # event sink, a source that vanishes — may release the job flock while
    # worker threads are still renaming files into the card folder.
    verify_workers = {cr: _VerifyCommitWorker(result, iolock, ev, cr, root_pins[cr],
                                               verify_admission)
                      for cr in card_roots}
    reread_worker = (_SourceRereadWorker(source_fd, result)
                     if source_reread and verify_mode == "full" and source_fd is not None
                     and _overlap_source_reread(source_root) else None)
    try:
        with _defer_sigint():
            for _w in verify_workers.values():
                _w.start()
            if reread_worker is not None:
                reread_worker.start()
        _reader_loop(source_root, result, card_roots, entries, hash_formats,
                     verify_mode, reverify_existing, history, verify_workers,
                     iolock, ev, root_fds, source_fd, verify_admission,
                     on_source_hashed=reread_worker.submit if reread_worker else None,
                     source_pin=source_pin, root_pins=root_pins, fat_roots=fat_roots)
    except BaseException:
        if reread_worker is not None:
            reread_worker.abort()
        raise
    finally:
        try:
            with _defer_sigint():
                if reread_worker is not None and reread_worker.ident is not None:
                    reread_worker.finish()
                for w in verify_workers.values():
                    if w.ident is not None:
                        w.finish()
                for w in verify_workers.values():
                    if w.ident is not None:
                        w.join()
                    w.discard_queued()
                    if not w.normal_exit:
                        result.errors.append(f"verify worker stopped: {w.card_root}")
        except BaseException:
            # A Ctrl-C deferred through the verify drain lands here.
            if reread_worker is not None:
                reread_worker.abort()
            raise
        finally:
            # The worker reads through source_fd: it must be done before the
            # caller closes that descriptor, on every exit path. Its drain may
            # take minutes on a slow card, so it stays interruptible: Ctrl-C
            # there cancels the remaining reads; only the join is deferred.
            if reread_worker is not None and reread_worker.ident is not None:
                try:
                    if not reread_worker.aborted:
                        reread_worker.drain(ev)
                except BaseException:
                    reread_worker.abort()
                    raise
                finally:
                    with _defer_sigint():
                        reread_worker.join()
    early_rereads = reread_worker.hashes if reread_worker is not None else {}

    # Post-drain audits + camera history can take minutes on a large
    # accumulated card folder — tell the GUI a phase is running (round-9
    # finding 8: a silent stretch reads as a hang).
    ev({"event": "finalizing"})

    # Final identity check: if ANY card root was swapped at any point, the
    # per-file "verified" statuses may be split across two different volumes —
    # neither holds the complete tree. Fail the whole job for that root and
    # keep its manifests unwritten (cli honors identity_failed_roots).
    for cr in card_roots:
        try:
            st = os.lstat(cr)
            intact = (stat_mod.S_ISDIR(st.st_mode)
                      and (st.st_dev, st.st_ino) == root_pins[cr])
            if intact:
                _assert_no_symlinks_fd(root_fds[cr])
        except OSError:
            intact = False
        except RuntimeError:
            intact = False
        if not intact:
            result.identity_failed_roots.append(cr)
            result.errors.append(
                f"{cr}: destination volume changed during the job (unmounted or "
                "replaced). The verified files may be split across two drives. "
                "Nothing at this destination counts as verified. Run the offload again.")

    # Preserve camera-written ASC MHL history: copied verbatim into a
    # quarantine folder so OUR chain in ascmhl/ never mutates verified bytes.
    src_history = os.path.join(result.source, ASCMHL_DIRNAME)
    camera_history_snapshot = None
    _hist_now = (selection is None and os.path.isdir(src_history)
                 and not os.path.islink(src_history))
    if early_camera_inventory is not None and not _hist_now:
        # Camera history existed at scan time and is GONE (or a link) now:
        # source custody evidence was lost mid-job — close BOTH gates
        # (round-11 finding 3: this previously escaped every gate).
        result.camera_history_failed = True
        result.source_grew_after_scan = True
        result.warnings.append(
            f"The camera's own {ASCMHL_DIRNAME}/ checksum records disappeared "
            "from the card during the offload. Keep the card.")
    elif early_camera_inventory is None and _hist_now:
        result.source_grew_after_scan = True
        result.warnings.append(
            f"camera-written {ASCMHL_DIRNAME}/ appeared on the source during "
            "the offload. The card changed; run the offload again.")
    if _hist_now and not _source_intact("before camera-history preservation"):
        result.camera_history_failed = True
        _hist_now = False
    if _hist_now:
        # On a third hop the previous quarantine is already part of the
        # payload. Keep this hop's chain alongside it without overwriting
        # any earlier history. Retries pick the same unused source name.
        archive = CAMERA_MHL_QUARANTINE
        if archive in initial_dirs:
            names = {item.casefold() for item in initial_dirs}
            names.update(item.rel_path.casefold() for item in entries)
            for n in itertools.count(1):
                candidate = os.path.join(archive, f"transfer-{n:04d}")
                if candidate.casefold() not in names:
                    archive = candidate
                    break
        for cr in card_roots:
            if cr in result.identity_failed_roots:
                result.camera_history_failed = True
                continue
            try:
                snapshot = _preserve_camera_history(src_history, cr, root_fds[cr],
                                                    result, source_fd=source_fd, archive=archive)
                if camera_history_snapshot is None:
                    camera_history_snapshot = snapshot
                elif camera_history_snapshot != snapshot:
                    raise RuntimeError("camera history changed between destinations")
                if early_camera_inventory is not None \
                        and snapshot != early_camera_inventory:
                    # Preserved bytes exist, but they are NOT what the source
                    # held at scan time: the tree mutated mid-job.
                    result.source_grew_after_scan = True
                    result.camera_history_failed = True
                    result.warnings.append(
                        f"camera-written {ASCMHL_DIRNAME}/ changed between the "
                        "initial scan and the copy, so the saved records are not the "
                        "ones first scanned. Keep the card and run the offload again.")
                result.warnings.append(
                    f"camera-written {ASCMHL_DIRNAME}/ preserved as {archive}/ at {cr}")
            except (OSError, RuntimeError) as e:
                result.camera_history_failed = True
                result.warnings.append(f"could not preserve camera MHL history at {cr}: {e}")
        ev({"event": "camera_history_preserved", "destinations": card_roots})

        # Camera-history preservation is destination I/O too. Re-check the
        # visible root and symlink-free tree after it, not only after media
        # commits, before any result can be attested.
        for cr in card_roots:
            if cr in result.identity_failed_roots:
                continue
            try:
                st = os.lstat(cr)
                intact = (stat_mod.S_ISDIR(st.st_mode)
                          and (st.st_dev, st.st_ino) == root_pins[cr])
                if intact:
                    # Only ascmhl_camera/ changed since the full post-drain
                    # audit — scope the re-walk to it (round-9 finding 8).
                    _assert_no_symlinks_fd(root_fds[cr],
                                           subtree=CAMERA_MHL_QUARANTINE)
            except (OSError, RuntimeError):
                intact = False
            if not intact:
                result.identity_failed_roots.append(cr)
                result.errors.append(
                    f"{cr}: destination changed during camera-history preservation; "
                    "manifests will not be written")

    if source_reread and verify_mode == "full" and not result.errors \
            and _source_intact("before the source re-read"):
        # The re-read pass covers every byte hashed this run — feed the GUI a
        # determinate progress stream (a minutes-long silent phase reads as a
        # hang to the operator).
        # Files the overlapped worker already re-read need no second pass.
        reread_total = sum(fr.size for fr in result.files
                           if not fr.skipped and fr.hashes
                           and id(fr) not in early_rereads)
        if reread_total:
            ev({"event": "source_reread_started", "total": reread_total})
        _rr = {"done": 0, "last_emit_time": time.monotonic()}

        def _reread_progress(n):
            _rr["done"] += n
            now = time.monotonic()
            if now - _rr["last_emit_time"] >= 1.0 \
                    or _rr["done"] == reread_total:
                _rr["last_emit_time"] = now
                ev({"event": "source_reread_progress",
                    "done": _rr["done"], "total": reread_total})

        result.source_reread_ok = None  # only claim a re-read that happened
        for fr in result.files:
            if fr.skipped or not fr.hashes:
                continue
            if result.source_reread_ok is None:
                result.source_reread_ok = True
            try:
                again = early_rereads.get(id(fr))
                if isinstance(again, OSError):
                    raise again
                if again is None:
                    _rleaf = _secure_leaf_fd(source_fd, os.path.dirname(fr.rel_path))
                    try:
                        again = _cold_hash(os.path.basename(fr.rel_path), result,
                                           progress=_reread_progress, dir_fd=_rleaf, source=True)
                    finally:
                        os.close(_rleaf)
            except OSError as e:
                result.source_reread_ok = False
                result.errors.append(f"{fr.rel_path}: source re-read failed: {e}")
                continue
            if again != fr.hashes["xxh64"]:
                result.source_reread_ok = False
                result.errors.append(
                    f"{fr.rel_path}: SOURCE INCONSISTENT between reads "
                    "(card or reader may be failing)"
                )
                ev({"event": "source_inconsistent", "path": fr.rel_path})
    elif source_reread and verify_mode == "full" and early_rereads:
        # The end pass was skipped (earlier errors, or the card went away
        # after the last copy), but mismatches the overlapped worker
        # already found still say the card or reader read differently. No
        # new reads; source_reread_ok stays None unless a mismatch is found.
        # Not gated on the card still being there: these reads went through
        # the pinned source, and a failing card is the one that drops out.
        for fr in result.files:
            if fr.skipped or not fr.hashes:
                continue
            again = early_rereads.get(id(fr))
            if isinstance(again, str) and again != fr.hashes["xxh64"]:
                result.source_reread_ok = False
                result.errors.append(
                    f"{fr.rel_path}: SOURCE INCONSISTENT between reads "
                    "(card or reader may be failing)"
                )
                ev({"event": "source_inconsistent", "path": fr.rel_path})

    if result.source_reread_ok is True and not _source_intact("after the source re-read"):
        # The path stopped being the pinned card at some point around the
        # re-read: the second-read proof cannot be attributed to the source.
        result.source_reread_ok = False

    # Incoming ASC MHL must be checked before sealing anything. An ordinary
    # card needs only the later scan, after all the manifest writes.
    if result.incoming.scopes:
        _recheck_source(result, source_fd, entries, initial_dirs, initial_warnings,
                        early_camera_inventory, selection, ev)

    # A camera index rewritten at wrap can leave both versions in a roll.
    # Keep the older sealed records separate from this run's verified files.
    # Archiving the roll must account for both, without accepting later edits.
    if result.fully_verified:
        for cr, previous in history.items():
            if not previous:
                continue
            current = {custody.key(fr.dest_rel(cr)) for fr in result.files}
            retained = {path: (info["size"], info["hashes"].get("xxh64"))
                        for path, info in previous.items() if custody.key(path) not in current}
            if retained:
                result.retained_files[cr] = retained
    result.finished_at = time.time()
    # The app stops an engine whose line passes 16 MiB, and a failing
    # 100k-file card has that many errors. The receipt keeps the full lists.
    ev({"event": "job_done", "label": label, "ok": result.ok,
        "fully_verified": result.fully_verified,
        "archive_sources": {cr: _archive_source(w, cr in result.network_roots)
                            for cr, w in verify_workers.items() if _archive_candidate(result, cr)}
        if result.fully_verified else {},
        "errors": result.errors[:JOB_DONE_MESSAGE_CAP],
        "errors_total": len(result.errors),
        "warnings": result.warnings[:JOB_DONE_MESSAGE_CAP],
        "warnings_total": len(result.warnings),
        "empty_clip_count": result.empty_clip_count,
        "seconds": round(result.finished_at - result.started_at, 3)})
    return result

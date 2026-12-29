"""Read a card and its copies again so a pending review can resume.

A sign-off can release a card only while the app has watched the card and the
copies since they were checked. Quitting ends that watch. This check replaces
it with new evidence, all of it read now:

- the card is a whole mounted volume with exactly the files in this run's
  receipt, and every byte still has its original checksum
- every copy holds the same bytes under the names the receipt gives
- the copies still sit on enough separate drives
- nothing changed between the first read and the last

Nothing is written to the card or the drives. Any doubt refuses, and the card
then needs a new offload.
"""

import argparse
from contextlib import ExitStack
import fcntl
import json
import os
import sys
import threading
import time
import unicodedata

from . import engine, hasher, macio, media, mhl, receipts
from .ignore import is_junk
from .maintenance import emit

_ACCEPTED = ("verified", "skipped")


class Refused(RuntimeError):
    """The evidence does not hold. `folder` is set when a copy is damaged."""

    def __init__(self, message, *, folder=None, name="", missing=False):
        super().__init__(message)
        self.folder = folder
        self.name = name
        self.missing = missing


class _Stopped(Exception):
    pass


def _some(names):
    names = sorted(names)
    return names[0] if len(names) == 1 else f"{names[0]} and {len(names) - 1} more"


def _receipt(run, label, source):
    receipt = receipts.transfer(label, run)
    if receipt is None:
        raise Refused("This Mac no longer has the receipt for this offload. "
                      "Offload the card again before you reuse it.")
    att = receipt["attestation"]
    if (receipt.get("secondary_of") or receipt["errors"] or receipt["label"] != label
            or att.get("source_scope") != "whole_volume"
            or att.get("eligible_for_approval") is not True):
        raise Refused("This offload did not end with only approvals pending.")
    if receipt["source"] != source:
        raise Refused("The receipt is for a card at a different location.")
    return receipt


def _copies(receipt):
    """{card folder: {original path: name there}}, complete on every drive."""
    roots = [os.path.join(d, receipt["label"]) for d in receipt["destinations"]]
    copies = {root: {} for root in roots}
    for item in receipt["files"]:
        if not item["hashes"].get("xxh64"):
            raise Refused(f"The receipt has no checksum for {item['path']}.")
        for root, name, state in receipts.locations(receipt, item):
            if root in copies and state in _ACCEPTED:
                copies[root][item["path"]] = name
    if (not roots or not receipt["files"] or len(receipt["files"]) != receipt["files_total"]
            or any(len(names) != len(receipt["files"]) for names in copies.values())):
        raise Refused("The receipt does not list a complete verified copy on every drive.")
    return copies


def _check_names(copies):
    """Two files on the card must never share one file in a copy."""
    for root, names in copies.items():
        sensitive = engine._dest_is_case_sensitive(root)
        saved = {n if sensitive else n.casefold()
                 for n in (unicodedata.normalize("NFC", name) for name in names.values())}
        if len(saved) != len(names):
            raise Refused(f"The receipt gives two files the same name in {root}.")


def _check_inventory(source, planned):
    """The card must hold the recorded files and nothing else."""
    entries, _, skipped = engine.scan_source(source)
    found = {e.rel_path: e for e in entries}
    added, gone = found.keys() - planned.keys(), planned.keys() - found.keys()
    if added and gone:
        raise Refused("The files on this card do not match the offload. It may be another "
                      "card with the same name, or it was reused. Keep the card.")
    if added:
        raise Refused(f"The card has files the offload did not copy: {_some(added)}.")
    if gone:
        raise Refused(f"The card is missing files that were offloaded: {_some(gone)}.")
    resized = {p for p, e in found.items() if e.size != planned[p]["size"]}
    if resized:
        raise Refused(f"Files on the card changed size since the offload: {_some(resized)}.")
    if skipped:
        raise Refused(f"The card has items that cannot be copied: {skipped[0]}.")
    return {p: e.identity for p, e in found.items()}


def _camera_history(folder, result, *, source=False):
    """The camera's own checksum records in `folder`, or None without any."""
    if not os.path.lexists(folder):
        return None
    if os.path.islink(folder) or not os.path.isdir(folder):
        raise Refused(f"{folder} is not a folder.")
    files, dirs = engine._camera_history_inventory(
        folder, hash_fn=lambda rel: engine._cold_hash(os.path.join(folder, rel), result,
                                                     source=source))

    # Opening the folder in Finder leaves files that are no part of the records.
    def ours(rel):
        return not any(is_junk(part) for part in rel.split("/"))
    return (sorted((rel, size, digest) for rel, size, _, digest in files if ours(rel)),
            sorted(rel for rel in dirs if ours(rel)))


def _check_camera_history(source, copies, planned, result):
    if any(p.casefold().startswith(engine.CAMERA_MHL_QUARANTINE + "/") for p in planned):
        raise Refused("This roll has checksum records from an earlier transfer.")
    card = _camera_history(os.path.join(source, engine.ASCMHL_DIRNAME), result, source=True)
    for root in copies:
        if _camera_history(os.path.join(root, engine.CAMERA_MHL_QUARANTINE), result) != card:
            raise Refused("The camera's own checksum records on the card do not match the ones "
                          f"saved in {root}.")
    return card


def _copy_history(root, fd, names, planned):
    """Each backup still needs its own valid record of the offload."""
    files = {}
    problems, history, directory = mhl.load_validated_history_bound(root, root_fd=fd, snapshot=files)
    if problems:
        raise Refused(f"Cannot confirm the checksum history at {root}: {problems[0]}")
    for path, name in names.items():
        recorded = history.get(name)
        if (not recorded or recorded["size"] != planned[path]["size"]
                or recorded["hashes"].get("xxh64") != planned[path]["hashes"]["xxh64"]):
            raise Refused(f"The checksum history for {name} in {root} does not match this offload.")
    return engine._SealBinding(directory, files, None)


def _groups(source, copies, result):
    """Folders that share a disk are read one after another, never at once."""
    groups = []
    for root in (source, *copies):
        stores = (result.source_stores if root == source
                  else result.physical_stores_by_root[root])
        stores = {"unknown"} if stores == macio.UNKNOWN_DEVICE or not stores else set(stores)
        merged, rest = [root], []
        for disks, roots in groups:
            if disks & stores:
                stores |= disks
                merged = roots + merged
            else:
                rest.append((disks, roots))
        groups = [*rest, (stores, merged)]
    return [roots for _, roots in groups]


class _Reader:
    """Reads every folder in full, one thread per physical disk."""

    def __init__(self, source, copies, planned, fds, pins, notify, write_watch):
        self.source, self.copies, self.planned = source, copies, planned
        self.write_watch = write_watch
        self.fds, self.pins, self.notify = fds, pins, notify
        self.identities = {root: {} for root in fds}
        self.source_cold = self.copies_cold = True
        self.problem = None
        self.total = len(fds) * sum(item["size"] for item in planned.values())
        self._done = 0
        self._told = time.monotonic()
        self._lock = threading.Lock()
        self._stop = threading.Event()

    def _tick(self, count):
        if self._stop.is_set():
            raise _Stopped
        with self._lock:
            self._done += count
            now = time.monotonic()
            if now - self._told < 0.5:
                return
            self._told = now
            done = self._done
            self.notify("progress", done=done, total=self.total)

    def _read(self, root):
        names = self.copies.get(root)
        source = root == self.source

        def setup(fd):
            self.write_watch.track(fd, source=source)
            return macio.setup_source_fd(fd) if source else macio.setup_copy_read_fd(fd)

        for path, item in self.planned.items():
            name = names[path] if names else path
            where = "the card" if root == self.source else root
            try:
                hashes, cold, identity = hasher.hash_file_at(
                    self.fds[root], name, ["xxh64"], fd_setup=setup,
                    with_identity=True, progress=self._tick)
            except FileNotFoundError as exc:
                raise Refused(f"{name} is missing from {where}.",
                              folder=None if root == self.source else root, name=name,
                              missing=True) from exc
            except OSError as exc:
                raise Refused(f"{name} could not be read from {where}: {exc.strerror or exc}.") from exc
            if macio.IS_MACOS and not cold:
                if root == self.source:
                    self.source_cold = False
                else:
                    self.copies_cold = False
            # Another drive mounted inside the folder would be counted as this one.
            if identity[0] != self.pins[root][0]:
                raise Refused(f"{name} in {where} is on a different drive.")
            if identity[2] != item["size"] or hashes["xxh64"] != item["hashes"]["xxh64"]:
                raise Refused(f"{name} on {where} no longer matches its original checksum.",
                              folder=None if root == self.source else root, name=name)
            self.identities[root][path] = identity

    def _work(self, roots):
        try:
            for root in roots:
                self._read(root)
        except _Stopped:
            pass
        except BaseException as exc:  # reported on the main thread
            with self._lock:
                self.problem = self.problem or exc
            self._stop.set()

    def run(self, groups):
        threads = [threading.Thread(target=self._work, args=(roots,), daemon=True)
                   for roots in groups]
        try:
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
        finally:
            self._stop.set()
            for thread in threads:
                if thread.ident is not None:
                    thread.join()
        if self.problem:
            raise self.problem


def _attest(result):
    """The offload's own release rules, applied to what is connected now."""
    proof = result.attestation()
    if not proof["eligible_for_approval"]:
        reasons = [b for b in proof["safe_to_wipe_blockers"]
                   if not b.startswith("Pending approval:")]
        raise Refused(reasons[0] if reasons else "Could not confirm the backup copies. "
                      "Connect all backup drives and check again.")
    return proof


def _still_the_same(root, names, fd, pin, identities):
    """Every name still leads to the file that was just read."""
    if not engine._still_pinned(root, pin):
        return False
    try:
        return all(hasher.file_identity_at(fd, names[path] if names else path) == identity
                   for path, identity in identities.items())
    except OSError:
        return False


def review(run, label, source, notify=emit):
    source = os.path.realpath(source)
    receipt = _receipt(run, label, source)
    planned = {item["path"]: item for item in receipt["files"]}
    copies = _copies(receipt)
    att = receipt["attestation"]
    result = engine.OffloadResult(
        label=label, source=source, destinations=list(receipt["destinations"]),
        required_copies=att["required_copies"], require_qc=att["requires_qc"],
        require_editorial=att["requires_editorial"],
        # Receipts from before 0.8.4 have no count. Take it from the file sizes.
        empty_clip_count=sum(media.is_empty_clip(path, item["size"]) for path, item in planned.items()))
    with ExitStack() as stack:
        fds, pins = {}, {}
        for root in (source, *copies):
            if os.path.realpath(root) != root:
                raise Refused(f"{root} is now a link to another folder.")
            try:
                fds[root] = engine._open_dir_nofollow(root)
            except OSError as exc:
                raise Refused(f"{root} is not available. Connect the original drive.") from exc
            stack.callback(os.close, fds[root])
            st = os.fstat(fds[root])
            pins[root] = (st.st_dev, st.st_ino)
        _check_names(copies)
        for root in copies:
            # An offload holds this lock while it writes to the folder.
            try:
                lock = os.open(engine.JOB_LOCK_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                               dir_fd=fds[root])
            except FileNotFoundError:
                continue
            stack.callback(os.close, lock)
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise Refused(f"Another offload is writing to {root}. "
                              "Wait for it to finish, then check again.") from exc

        result.source_identity = pins[source]
        result.whole_volume = engine._is_volume_root(fds[source], source, pins[source])
        result.write_watch = stack.enter_context(macio.WriteWatch())
        for fd in fds.values():
            result.write_watch.include(fd)
        inventory = _check_inventory(source, planned)
        history = _check_camera_history(source, copies, planned, result)
        engine._snapshot_source_stores(result, source, fds[source], pins[source])
        shares = engine._snapshot_destination_stores(
            result, list(copies), {r: fds[r] for r in copies}, {r: pins[r] for r in copies})
        watch = engine._ShareWatch(shares)
        stack.callback(watch.halt)
        watch.begin()
        # The recorded checksum came from the offload's own read of the card.
        # The read below must agree with it, so the card is read twice.
        result.source_reread_ok = True
        result.files = [
            engine.FileResult(path, item["size"], 0, hashes={"xxh64": item["hashes"]["xxh64"]},
                              dest_status={root: "skipped" for root in copies},
                              dest_names={root: names[path] for root, names in copies.items()
                                          if names[path] != path})
            for path, item in planned.items()]
        # Refuse a missing second drive now, not after an hour of reading.
        # This grants nothing: the answer that counts is taken after the reads.
        _attest(result)

        seals = {root: _copy_history(root, fds[root], names, planned)
                 for root, names in copies.items()}
        reader = _Reader(source, copies, planned, fds, pins, notify, result.write_watch)
        notify("progress", done=0, total=reader.total)
        reader.run(_groups(source, copies, result))
        notify("progress", done=reader.total, total=reader.total)

        # Last, prove nothing moved while the slower drives were being read.
        if _check_inventory(source, planned) != inventory \
                or _check_camera_history(source, copies, planned, result) != history:
            raise Refused("The card changed during the check. Check it again.")
        for root in (source, *copies):
            if not _still_the_same(root, copies.get(root), fds[root], pins[root],
                                   reader.identities[root]):
                where = "The card" if root == source else root
                raise Refused(f"{where} changed or disconnected during the check. "
                              "Check the connection and run the check again.")
            if root in seals and not seals[root].intact(fds[root]):
                raise Refused(f"The checksum history changed at {root}. Check it again.")
        for root in watch.finish({r: fds[r] for r in copies}):
            result.counted_shares.discard(root)
            result.revoked_shares.add(root)

        result.io_source_nocache_all &= reader.source_cold
        result.io_verify_nocache_all &= reader.copies_cold
        if issue := result.write_watch.issue():
            raise Refused(issue)
        proof = _attest(result)
        # Nothing was written now. What the offload said about its writes stands.
        for field in ("write_fd_nocache", "full_flush_before_close", "source_read_count"):
            proof[field] = att.get(field)
        for file in result.files:
            notify("file", path=file.rel_path, xxh64=file.hashes["xxh64"],
                   saved_as=file.dest_names,
                   identity={root: engine._identity_fields(reader.identities[root][file.rel_path])
                             for root in copies})
        notify("complete", run_id=receipt["job_id"], files=len(planned),
               bytes=sum(item["size"] for item in planned.values()),
               folders={root: "%d:%d" % (pins[root][0] & 0xFFFFFFFF, pins[root][1]) for root in copies},
               attestation=proof)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source")
    parser.add_argument("--run", required=True)
    parser.add_argument("--label", required=True)
    args = parser.parse_args()
    try:
        review(args.run, args.label, args.source)
        return 0
    except KeyboardInterrupt:
        return 130
    except Refused as exc:
        if exc.folder:
            emit("damaged", folder=exc.folder, path=exc.name, missing=exc.missing)
        print(str(exc), file=sys.stderr)
    except (OSError, ValueError, RuntimeError) as exc:
        print(str(exc), file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())

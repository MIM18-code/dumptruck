"""Read-only drive audits and operator-initiated, checksum-bound repairs."""

import argparse
from contextlib import ExitStack, contextmanager, suppress
import ctypes
import errno
import fcntl
import hashlib
import json
import os
import stat
import sys
import time
from uuid import uuid4

from . import cli, engine, hasher, macio, mhl
from .ignore import is_junk


def emit(event, **fields):
    print(json.dumps(dict(event=event, **fields), allow_nan=False), flush=True)


def _system_path(path):
    """Expand only the two system aliases Foundation shortens in file URLs."""
    path = os.path.abspath(path)
    if sys.platform == "darwin":
        for alias in ("/var", "/tmp"):
            if (path == alias or path.startswith(alias + "/")) and os.path.realpath(alias) == "/private" + alias:
                return "/private" + path
    return path


@contextmanager
def directory(path):
    # Anchor every component, including the parent of a roll being repaired.
    path = _system_path(path)
    fd = engine._open_dir_nofollow("/")
    try:
        for name in path.split("/"):
            if not name:
                continue
            child = engine._open_dir_nofollow(name, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def _bound(folder, fd):
    if not os.path.samestat(os.lstat(folder), os.fstat(fd)):
        raise RuntimeError(f"Folder was replaced or disconnected: {folder}")


def _repair_unavailable(fd):
    # Apple's FAT drivers lack both RENAME_SWAP and RENAME_EXCL. Even a
    # missing file can reappear before an ordinary rename overwrites it.
    volume = macio.describe_volume(fd)
    if volume and volume[1].lower() in macio.FAT_FILESYSTEMS:
        return ("This drive cannot safely replace files in place. Keep the damaged roll "
                "and make a fresh copy in a new folder from a verified backup.")
    return None


def _discover(root, fd):
    """Find active histories. Record inaccessible trees instead of skipping them."""
    rolls, problems = {}, []
    count = 0
    device = os.fstat(fd).st_dev

    def visit(path, current, depth):
        nonlocal count
        if depth > cli._VERIFY_MAX_DEPTH:
            raise RuntimeError(f"Folder depth limit reached at {path}")
        names = sorted(os.listdir(current))
        count += len(names)
        if count > cli._VERIFY_MAX_TREE_ENTRIES:
            raise RuntimeError("This tree is too large. Choose one project folder at a time.")
        if any(name.casefold() == mhl.ASCMHL_DIR for name in names):
            info = os.fstat(current)
            rolls[path] = (info.st_dev, info.st_ino)
        for name in names:
            if is_junk(name) or name.casefold() in (mhl.ASCMHL_DIR, engine.CAMERA_MHL_QUARANTINE):
                continue
            child_path = os.path.join(path, name)
            try:
                st = os.lstat(name, dir_fd=current)
                if stat.S_ISLNK(st.st_mode):
                    problems.append(f"Skipped link: {child_path}")
                elif stat.S_ISDIR(st.st_mode):
                    if st.st_dev != device:
                        problems.append(f"Separate mount: {child_path}")
                        continue
                    child = engine._open_dir_nofollow(name, dir_fd=current)
                    try:
                        if not os.path.samestat(st, os.fstat(child)):
                            raise OSError("Folder changed during discovery")
                        visit(child_path, child, depth + 1)
                    finally:
                        os.close(child)
            except OSError as exc:
                problems.append(f"{child_path}: {exc}")
    visit(root, fd, 0)
    return rolls, problems


def _byte_progress(notify, **fields):
    """Repeat a roll's progress event with byte counts, at most once a second."""
    last = time.monotonic()

    def report(done, total):
        nonlocal last
        now = time.monotonic()
        if now - last >= 1:
            last = now
            notify("progress", **fields, done=done, bytes=total)
    return report


def audit(root, notify=emit):
    root = os.path.abspath(root)
    with directory(root) as fd:
        rolls, problems = _discover(root, fd)
        if not rolls:
            problems.append("No ASC MHL histories found. Choose a backup whose rolls have saved checksums.")
        failed = 0
        for number, (folder, pin) in enumerate(rolls.items(), 1):
            place = dict(path=folder, index=number, total=len(rolls))
            notify("progress", **place)
            _bound(root, fd)
            confirmation = None
            unavailable = None
            try:
                with directory(folder) as roll:
                    if (os.fstat(roll).st_dev, os.fstat(roll).st_ino) != pin:
                        raise OSError("Roll changed after discovery")
                    changes = {}
                    result, status = cli.verify_folder(folder, expected_pin=pin, repairs=changes,
                                                       progress=_byte_progress(notify, **place))
                    if changes and not any(result[k + "_count"] for k in
                                           ("chain_problems", "unverifiable", "new")):
                        unavailable = _repair_unavailable(roll)
                        if not unavailable:
                            confirmation = repair_token(pin, _records(folder, roll), changes)
                    _bound(folder, roll)
            except (OSError, RuntimeError, ValueError) as exc:
                confirmation = None
                result, status = cli._verify_done(unverifiable=[str(exc)]), 1
            failed += int(bool(status))
            notify("roll", path=folder, summary=result, confirmation=confirmation,
                   repair_unavailable=unavailable)
        _bound(root, fd)
        final, skipped = _discover(root, fd)
        if final != rolls:
            problems.append("The set of rolls changed during the scan. Verify again.")
        problems = list(dict.fromkeys(problems + skipped))
        notify("complete", total=len(rolls), failed=failed,
               problems=problems[:100], skipped=len(problems))
        return not failed and not problems


def _records(path, fd):
    errors, records, pin = mhl.load_validated_history_bound(path, root_fd=fd)
    if errors or not records:
        raise RuntimeError(errors[0] if errors else f"No files with saved checksums at {path}")
    return records, pin


def repair_token(pin, history, changes):
    manifest, history_pin = history
    selected = [(path, identity, manifest[path]["size"], manifest[path]["hashes"])
                for path, identity in sorted(changes.items())]
    return hashlib.sha256(json.dumps([pin, history_pin, selected], sort_keys=True).encode()).hexdigest()


def _check_repair_name(rel):
    parts = hasher._validate_relative_path(rel)
    if any(is_junk(p) or p.casefold() in (mhl.ASCMHL_DIR, engine.CAMERA_MHL_QUARANTINE)
           for p in parts):
        raise RuntimeError(f"Refusing to replace a bookkeeping file: {rel}")


class DonorError(RuntimeError):
    """The backup chosen for a repair could not give a good file."""


def _stage(donor, rel, staging, record):
    def unreadable(exc):
        return DonorError(f"Could not read {rel} on the backup ({exc.strerror or exc}). "
                            "Choose another copy.")

    try:
        source, owned, _, _, _ = hasher._open_relative_regular(donor, rel)
    except OSError as exc:
        raise unreadable(exc) from exc
    with ExitStack() as stack:
        for fd in owned:
            stack.callback(os.close, fd)
        data = stack.enter_context(os.fdopen(source, "rb"))
        info = os.fstat(source)
        macio.setup_source_fd(source)
        parent, leaf = os.path.split(rel)
        out = engine._ensure_dir_tree(staging, parent)
        stack.callback(os.close, out)
        target = os.open(leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o600, dir_fd=out)

        def discard(failure, *_):
            # Nothing was displaced yet. Don't leave a bad file in a folder
            # named for recovered originals.
            if failure:
                with suppress(OSError):
                    os.unlink(leaf, dir_fd=out)
        stack.push(discard)
        # F_NOCACHE_EXT on HFS+ can reject a buffered flush of a partial block
        # with ERANGE. Use the same direct writes as a card offload.
        with os.fdopen(target, "wb", buffering=0):
            macio.setup_dest_write_fd(target)
            while True:
                try:
                    chunk = data.read(hasher.CHUNK_SIZE)
                except OSError as exc:
                    raise unreadable(exc) from exc
                if not chunk:
                    break
                macio.write_all(target, chunk)
            os.utime(target, ns=(info.st_atime_ns, info.st_mtime_ns))
            os.fchmod(target, info.st_mode & 0o666)
            _, error = macio.flush_to_media(target)
            if error:
                raise OSError(error, os.strerror(error), rel)
        if hasher.file_identity_at(donor, rel) != hasher.file_identity(info):
            raise RuntimeError(f"The donor changed during repair: {rel}")
        hashes, cold, identity = hasher.hash_file_at(
            staging, rel, record["hashes"], fd_setup=macio.setup_copy_read_fd, with_identity=True)
        if macio.IS_MACOS and not cold:
            raise RuntimeError(f"Could not read the replacement directly from the drive for {rel}")
        if identity[2] != record["size"] or hashes != record["hashes"]:
            raise DonorError(f"{rel} on the backup does not match the original checksum. "
                             "Choose another copy.")
        return identity


def _move_exclusive(src, old, dst, new):
    if engine._libc.renameatx_np(src, os.fsencode(old), dst, os.fsencode(new),
                                engine._RENAME_EXCL) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err), new)


def _restore_without_swap(src, dst, leaf, rel, original, staged):
    """HFS+ permits exclusive moves but not a two-file swap.

    Leave the original at its relative path in the recovery folder and
    never use an overwriting rename, even when rolling back a failed move.
    """
    ready = f"Verified replacement {uuid4().hex}"
    _move_exclusive(src, leaf, src, ready)
    # A rename changes ctime. The replacement's other markers must match.
    if (hasher.file_identity(os.lstat(ready, dir_fd=src))[:4] != staged[:4]
            or hasher.file_identity(os.lstat(leaf, dir_fd=dst)) != original):
        raise RuntimeError(f"Files changed while preparing the repair: {rel}")
    _move_exclusive(dst, leaf, src, leaf)
    try:
        os.fsync(src)
        if hasher.file_identity(os.lstat(leaf, dir_fd=src))[:4] != original[:4]:
            raise RuntimeError(f"File changed during repair: {rel}")
        _move_exclusive(src, ready, dst, leaf)
    except BaseException:
        try:
            if hasher.file_identity(os.lstat(leaf, dir_fd=src))[:4] != original[:4]:
                raise RuntimeError(f"Check the recovered original before restoring {rel}.")
            _move_exclusive(src, leaf, dst, leaf)
            os.fsync(dst)
        except OSError as rollback:
            raise RuntimeError(f"Could not finish repairing {rel}. Check the roll and the "
                               "Recovered originals folder before using either.") from rollback
        raise


def _restore(roll, staging, rel, original, staged):
    parent, leaf = os.path.split(rel)
    with ExitStack() as stack:
        src = engine._secure_leaf_fd(staging, parent)
        stack.callback(os.close, src)
        dst = engine._ensure_dir_tree(roll, parent)
        stack.callback(os.close, dst)
        if hasher.file_identity(os.lstat(leaf, dir_fd=src)) != staged:
            raise RuntimeError(f"Staged file changed before repair: {rel}")
        # RENAME_SWAP leaves the displaced bytes at the staged path in the
        # sibling recovery folder. RENAME_EXCL cannot clobber a late arrival.
        if original is None:
            _move_exclusive(src, leaf, dst, leaf)
        else:
            if hasher.file_identity(os.lstat(leaf, dir_fd=dst)) != original:
                raise RuntimeError(f"File changed since verification: {rel}")
            name = os.fsencode(leaf)
            if engine._libc.renameatx_np(src, name, dst, name, 0x2) != 0:  # RENAME_SWAP
                err = ctypes.get_errno()
                if err not in (errno.ENOTSUP, errno.EOPNOTSUPP):
                    raise OSError(err, os.strerror(err), rel)
                _restore_without_swap(src, dst, leaf, rel, original, staged)
        os.fsync(dst)
        os.fsync(src)


def _recovery_parent(folder):
    """Keep displaced files outside every enclosing roll, including shuttles."""
    device = os.lstat(folder).st_dev
    base = current = os.path.dirname(folder)
    while os.lstat(current).st_dev == device:
        parent = os.path.dirname(current)
        try:
            os.lstat(os.path.join(current, mhl.ASCMHL_DIR))
        except FileNotFoundError:
            pass
        else:
            if parent == current or os.lstat(parent).st_dev != device:
                raise RuntimeError("No space outside the enclosing roll on this volume for recovery.")
            base = parent
        if parent == current:
            break
        current = parent
    return base


def repair(folder, donor, notify=emit, *, confirmed):
    """Preserve every displaced file. No deletion or new checksum generation."""
    if engine._libc is None:
        raise RuntimeError("Atomic recovery requires macOS.")
    # The app binds every roll event to the exact paths it requested. Expand
    # the aliases only for containment and the no-follow directory walk.
    folder, donor = map(os.path.abspath, (folder, donor))
    physical = (_system_path(folder), _system_path(donor))
    if os.path.commonpath(physical) in physical:
        raise RuntimeError("Choose a separate backup of the same roll.")
    parent = _recovery_parent(folder)
    with ExitStack() as stack:
        roll, good, base = [stack.enter_context(directory(p)) for p in (folder, donor, parent)]
        if problem := _repair_unavailable(roll):
            raise RuntimeError(problem)
        original = os.fstat(roll)
        pin = (original.st_dev, original.st_ino)
        if original.st_dev != os.fstat(base).st_dev:
            raise RuntimeError("Choose a checked roll folder on this volume.")
        if os.path.samestat(original, os.fstat(good)):
            raise RuntimeError("Choose another copy of this roll.")
        lock = os.open(engine.JOB_LOCK_NAME, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW
                       | os.O_NONBLOCK, 0o644, dir_fd=roll)
        stack.callback(os.close, lock)
        if not stat.S_ISREG(os.fstat(lock).st_mode):
            raise RuntimeError("Refusing an invalid roll lock.")
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        history = _records(folder, roll)
        manifest, _ = history
        place = dict(path=folder, index=1, total=2)
        notify("progress", **place)
        changes = {}
        result, _ = cli.verify_folder(folder, expected_pin=pin, repairs=changes,
                                      progress=_byte_progress(notify, **place))
        notify("roll", path=folder, summary=result)
        if (result["chain_problems_count"] or result["new_count"]
                or result["unverifiable_count"] or not changes):
            raise RuntimeError("Repair needs missing or damaged files and an otherwise intact roll.")
        if confirmed != repair_token(pin, history, changes):
            raise RuntimeError("The original damage or manifest changed. Scan again before repairing.")
        # Only the needed files are read there. _stage checks each one against
        # the target's own record, so other damage on the donor does not matter.
        def report_donor():
            """A bad file here may be another job's cleared copy. Check the
            whole roll and report it, so its clearance is withdrawn."""
            where = dict(path=donor, index=2, total=2)
            notify("progress", **where)
            found, bad = cli.verify_folder(donor, progress=_byte_progress(notify, **where))
            if bad:
                notify("roll", path=donor, summary=found)

        try:
            source, _ = _records(donor, good)
        except (OSError, RuntimeError):
            report_donor()
            raise
        for rel in changes:
            _check_repair_name(rel)
            row = source.get(rel)
            wanted = manifest[rel]
            if (not row or row["size"] != wanted["size"]
                    or not row["hashes"].items() & wanted["hashes"].items()):
                raise RuntimeError(f"Donor does not have the recorded original of {rel}")
        _bound(parent, base)
        if _recovery_parent(folder) != parent:
            raise RuntimeError("The enclosing roll changed. Check the drive again.")
        name = f"Recovered originals {uuid4().hex[:12]}"
        recovery = os.path.join(parent, name)
        os.mkdir(name, 0o700, dir_fd=base)
        staging = engine._open_dir_nofollow(name, dir_fd=base)
        stack.callback(os.close, staging)
        notify("recovery", path=recovery)
        staged = {}
        for index, rel in enumerate(changes, 1):
            notify("progress", path=rel, index=index, total=len(changes))
            try:
                staged[rel] = _stage(good, rel, staging, manifest[rel])
            except BaseException as exc:
                # Nothing was displaced yet, so these are only the donor's
                # files. Don't leave them named as recovered originals.
                for done, identity in staged.items():
                    with suppress(OSError):
                        if hasher.file_identity_at(staging, done) == identity:
                            at = engine._secure_leaf_fd(staging, os.path.dirname(done))
                            try:
                                os.unlink(os.path.basename(done), dir_fd=at)
                            finally:
                                os.close(at)
                if isinstance(exc, DonorError):
                    report_donor()
                raise
        if _records(folder, roll) != history:
            raise RuntimeError("The original roll's checksum record changed during recovery.")
        for rel, before in changes.items():
            _bound(folder, roll)
            _bound(recovery, staging)
            _bound(donor, good)
            if not engine._lock_is_named(roll, lock):
                raise RuntimeError("The roll lock changed during recovery.")
            _restore(roll, staging, rel, before, staged[rel])
        place["index"] = 2
        notify("progress", **place)
        final, status = cli.verify_folder(folder, expected_pin=pin,
                                          progress=_byte_progress(notify, **place))
        notify("roll", path=folder, summary=final)
        if status or _records(folder, roll) != history:
            raise RuntimeError(f"Recheck failed. Inspect the roll and {recovery} before using it.")
        notify("complete", total=1, failed=0, repaired=len(changes), path=recovery)
        return recovery


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("audit").add_argument("folder")
    restore = actions.add_parser("repair")
    restore.add_argument("folder")
    restore.add_argument("donor")
    restore.add_argument("--confirmed", required=True)
    args = parser.parse_args()
    try:
        if args.action == "audit":
            audit(args.folder)
        else:
            repair(args.folder, args.donor, confirmed=args.confirmed)
        return 0
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError, RuntimeError) as exc:
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

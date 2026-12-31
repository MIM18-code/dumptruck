"""Dumptruck adversarial self-test: prove the safety engine catches every case.

Run:  .venv/bin/python tests/adversarial.py
Each scenario deliberately sabotages an offload and asserts the engine screams.
"""

import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import xml.etree.ElementTree as ET
from types import SimpleNamespace
from unittest.mock import patch

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

from dumptruck import PROTOCOL_VERSION, engine, hasher, media, mhl, report  # noqa: E402

PASS = []
FAIL = []


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(f"  {'PASS' if cond else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not cond else ""))


def make_card(root, files):
    for rel, size in files.items():
        full = os.path.join(root, rel)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(os.urandom(size))


def run_verify(card_root):
    """Returns (exit_code, summary_line)."""
    r = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "verify", card_root],
        capture_output=True, text=True, cwd=HERE,
    )
    return r.returncode, (r.stdout + r.stderr)



def scenario_refused_drive_left_as_found(base):
    """[101] Issue #31. A drive refused for lack of space used to keep the
    card folder, the card's empty folder tree and the job lock."""
    print("[101] a destination refused before writing is left as it was found")
    import types
    src = os.path.join(base, "CARD101")
    make_card(src, {"DCIM/100MEDIA/a.mov": 4096, "DCIM/100MEDIA/b.mov": 4096,
                    "PRIVATE/M4ROOT/CLIP/c.mxf": 4096})
    os.makedirs(os.path.join(src, "DCIM/EMPTY"))
    real_statvfs = engine.os.statvfs
    space_said = []

    def refused_for_space(dests, on_stat=None):
        def _full(path):
            if on_stat:
                on_stat(path)
            return types.SimpleNamespace(f_bavail=0, f_frsize=4096)
        engine.os.statvfs = _full
        try:
            engine.offload(src, dests, label="CARD101", source_reread=False)
            return False
        except RuntimeError as e:
            space_said.append(str(e))
            return "not enough space" in str(e)
        finally:
            engine.os.statvfs = real_statvfs

    def tree(root):
        out = []
        for dirpath, dirnames, filenames in os.walk(root):
            rel = os.path.relpath(dirpath, root)
            out += [os.path.normpath(os.path.join(rel, n)) for n in dirnames + filenames]
        return sorted(out)

    fresh_a = os.path.join(base, "D101A")
    fresh_b = os.path.join(base, "D101B")
    os.makedirs(fresh_a)
    os.makedirs(fresh_b)
    check("the too-small drive is refused", refused_for_space([fresh_a, fresh_b]))
    check("the space refusal reads plainly: paths and sizes, no list or MB counts",
          space_said and "[" not in space_said[-1] and "'" not in space_said[-1]
          and (" MB" in space_said[-1] or " GB" in space_said[-1])
          and "Nothing was written" in space_said[-1]
          and fresh_a in space_said[-1] and fresh_b in space_said[-1], str(space_said))
    check("a refused drive keeps no card folder, folder tree or lock file",
          tree(fresh_a) == [] and tree(fresh_b) == [],
          f"{tree(fresh_a)} {tree(fresh_b)}")

    # Small files take whole clusters: 300 x 1 KiB on 128 KiB clusters needs
    # about 37.5 MB, more than the raw bytes plus margin leave on 80 MB.
    src_small = os.path.join(base, "CARD101S")
    make_card(src_small, {f"DCIM/S{i:03d}.JPG": 1024 for i in range(300)})

    def run_on_clusters(unit, dest):
        free = 80 * 1024 * 1024
        engine.os.statvfs = lambda path: types.SimpleNamespace(
            f_bavail=free // unit, f_frsize=unit, f_bsize=1024 * 1024)
        try:
            engine.offload(src_small, [dest], label="CARD101S", source_reread=False)
            return True
        except RuntimeError as e:
            return "not enough space" not in str(e) and str(e)
        finally:
            engine.os.statvfs = real_statvfs
    small_a, small_b = os.path.join(base, "D101SA"), os.path.join(base, "D101SB")
    os.makedirs(small_a)
    os.makedirs(small_b)
    check("many small files are counted in whole 128 KiB clusters and refused",
          run_on_clusters(128 * 1024, small_a) is False)
    check("the same files on 4 KiB blocks fit and copy",
          run_on_clusters(4096, small_b) is True)

    # Two APFS volumes of one container have their own device numbers but
    # share free space: 40 files of 1 MiB clusters fit one drive, not two.
    src_pool = os.path.join(base, "CARD101P")
    make_card(src_pool, {f"DCIM/P{i:02d}.JPG": 1024 for i in range(40)})
    real_stat101, real_describe101 = engine.os.stat, engine.macio.describe_volume

    def pooled(containers):
        dests = [os.path.join(base, f"D101P{containers[0]}{containers[1]}{i}") for i in (0, 1)]
        for d in dests:
            os.makedirs(d)
        second = os.path.realpath(os.path.join(dests[1], "CARD101P"))

        def stat101(path, *a, **kw):
            st = real_stat101(path, *a, **kw)
            if path == second:
                st = os.stat_result((st.st_mode, st.st_ino, st.st_dev + 1) + tuple(st)[3:])
            return st

        def describe101(fd):
            vol = real_describe101(fd)
            # The engine now checks the pinned source before it creates
            # either destination. Only fake the two destination volumes.
            if os.path.samestat(os.fstat(fd), real_stat101(src_pool)):
                return vol
            n = containers[1] if os.fstat(fd).st_ino == real_stat101(second).st_ino \
                else containers[0]
            return vol and (vol[0], "apfs", vol[2], f"/dev/disk{n}s1")
        engine.os.stat, engine.macio.describe_volume = stat101, describe101
        engine.os.statvfs = lambda path: types.SimpleNamespace(
            f_bavail=120, f_frsize=1024 * 1024, f_bsize=1024 * 1024)
        try:
            engine.offload(src_pool, dests, label="CARD101P", source_reread=False)
            return ""
        except RuntimeError as e:
            return str(e)
        finally:
            engine.os.stat, engine.macio.describe_volume = real_stat101, real_describe101
            engine.os.statvfs = real_statvfs
    said_one = pooled((8, 8))
    check("two volumes of one APFS container share one free-space pool",
          "not enough space" in said_one and "D101P880" in said_one
          and "D101P881" in said_one, said_one)
    said_two = pooled((8, 9))
    check("volumes of two different containers are checked one by one",
          said_two == "", said_two)

    # A FAT32 drive cannot hold a file over 4 GB: one warning, that file
    # fails at that drive only, and the small files still copy.
    src_fat = os.path.join(base, "CARD101F")
    make_card(src_fat, {"DCIM/SMALL.MOV": 4096})
    with open(os.path.join(src_fat, "DCIM", "BIG.MOV"), "wb") as f:
        f.truncate(0x100000000 + 4096)  # sparse: no real space used
    d_fat = os.path.join(base, "D101F")
    os.makedirs(d_fat)
    fat_ino = {}

    def describe_fat(fd):
        vol = real_describe101(fd)
        if os.fstat(fd).st_ino == fat_ino.get("ino"):
            return vol and (vol[0], "msdos", vol[2], vol[3])
        return vol
    events_fat = []
    engine.macio.describe_volume = describe_fat
    # The drive has room for the small file only. The file it will never
    # receive must not count against its free space.
    real_statvfs_fat = engine.os.statvfs

    class _SmallDrive:
        f_frsize, f_bavail = 4096, (200 * 1024 * 1024) // 4096

    def statvfs_fat(path, *a, **kw):
        if os.path.basename(path) == "CARD101F" and "D101F" in path:
            return _SmallDrive
        return real_statvfs_fat(path, *a, **kw)
    engine.os.statvfs = statvfs_fat
    try:
        os.makedirs(os.path.join(d_fat, "CARD101F"))
        fat_ino["ino"] = os.stat(os.path.join(d_fat, "CARD101F")).st_ino
        r_fat = engine.offload(src_fat, [d_fat], label="CARD101F", source_reread=False,
                               event=events_fat.append)
    finally:
        engine.macio.describe_volume = real_describe101
        engine.os.statvfs = real_statvfs_fat
    cr_fat = os.path.realpath(os.path.join(d_fat, "CARD101F"))
    fat_said = [e["message"] for e in events_fat if e.get("event") == "source_warning"]
    by_fat = {f.rel_path: f for f in r_fat.files}
    check("a FAT32 drive gets one plain warning naming the file over 4 GB",
          len(fat_said) == 1 and "FAT32" in fat_said[0] and "DCIM/BIG.MOV" in fat_said[0]
          and "1 file will not be copied" in fat_said[0], str(fat_said))
    check("the big file fails at the FAT32 drive; the small one still verifies",
          by_fat["DCIM/BIG.MOV"].dest_status.get(cr_fat) == "failed"
          and by_fat["DCIM/SMALL.MOV"].dest_status.get(cr_fat) == "verified"
          and not any(e.get("event") == "file_failed" for e in events_fat)
          and not os.path.exists(os.path.join(cr_fat, "DCIM", "BIG.MOV"))
          and not [n for n in os.listdir(os.path.join(cr_fat, "DCIM"))
                   if ".dumptruck-partial" in n], str(r_fat.errors))

    # A folder that was there before the job belongs to whoever made it.
    kept = os.path.join(base, "D101KEPT")
    os.makedirs(os.path.join(kept, "CARD101"))
    with open(os.path.join(kept, "CARD101", "notes.txt"), "w") as f:
        f.write("mine")
    refused_for_space([kept])
    check("a card folder that was already there stays, with what it held",
          "CARD101/notes.txt" in tree(kept)
          and not any(p.startswith("CARD101/DCIM") for p in tree(kept)),
          str(tree(kept)))

    # Something landing in the new folder before the job gives up keeps it.
    busy = os.path.join(base, "D101BUSY")
    os.makedirs(busy)
    def drop_file(path):
        with open(os.path.join(busy, "CARD101", "arrived.txt"), "w") as f:
            f.write("x")
    refused_for_space([busy], on_stat=drop_file)
    check("a new card folder that gained a file is not removed",
          tree(busy) == ["CARD101", "CARD101/.dumptruck-job.lock", "CARD101/arrived.txt"],
          str(tree(busy)))

    # exFAT: macOS keeps the lock's attributes in a "._" file beside it and
    # removes it with the lock, so the cleanup lets that name through (the
    # real thing is checked on an exFAT image, not here). An ordinary file
    # with that name is somebody's file: it stays, and so does the folder.
    named = os.path.join(base, "D101SIDECAR")
    os.makedirs(named)
    def add_plain_file(path):
        with open(os.path.join(named, "CARD101", "._.dumptruck-job.lock"), "w") as f:
            f.write("x")
    refused_for_space([named], on_stat=add_plain_file)
    check("an ordinary file named like the lock's ._ sidecar is never deleted",
          tree(named) == ["CARD101", "CARD101/._.dumptruck-job.lock"], str(tree(named)))

    # Another offload holding the folder: this run is refused and takes nothing.
    import fcntl
    peer = os.path.join(base, "D101PEER")
    os.makedirs(os.path.join(peer, "CARD101"))
    peer_lock = os.open(os.path.join(peer, "CARD101", ".dumptruck-job.lock"),
                        os.O_CREAT | os.O_RDWR, 0o644)
    fcntl.flock(peer_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    try:
        try:
            engine.offload(src, [peer], label="CARD101", source_reread=False)
            peer_refused = False
        except RuntimeError as e:
            peer_refused = "is already writing" in str(e) and "—" not in str(e)
    finally:
        os.close(peer_lock)
    check("a folder another offload holds is refused and left alone",
          peer_refused and tree(peer) == ["CARD101", "CARD101/.dumptruck-job.lock"],
          str(tree(peer)))

    # Sol, PR #32: a second offload opens the lock, then the first one
    # unlinks it and a file landing in the folder makes rmdir fail. The
    # folder survives without a lock. The second offload must not go on
    # believing the unlinked lock it now holds is the folder's.
    race = os.path.join(base, "D101RACE")
    os.makedirs(race)
    race_card = os.path.join(race, "CARD101")
    first = threading.current_thread()
    second_at_flock, first_done = threading.Event(), threading.Event()
    second_said = []
    real_unlink, real_rmdir, real_flock = os.unlink, os.rmdir, fcntl.flock

    def second_offload():
        try:
            engine.offload(src, [race], label="CARD101", source_reread=False)
            second_said.append("copied")
        except RuntimeError as e:
            second_said.append(str(e))

    def flock_paused(fd, operation):
        if threading.current_thread() is not first and operation & fcntl.LOCK_EX:
            second_at_flock.set()
            first_done.wait(20)
        return real_flock(fd, operation)

    def unlink_after_second_opens(path, *args, **kwargs):
        if path == ".dumptruck-job.lock" and not second_at_flock.is_set():
            threading.Thread(target=second_offload, name="second").start()
            second_at_flock.wait(20)
        return real_unlink(path, *args, **kwargs)

    def rmdir_loses_to_a_file(path, *args, **kwargs):
        if path == "CARD101":
            with open(os.path.join(race_card, "arrived.txt"), "w") as f:
                f.write("x")
        return real_rmdir(path, *args, **kwargs)

    def full_for_first_only(path):
        if threading.current_thread() is first:
            return types.SimpleNamespace(f_bavail=0, f_frsize=4096)
        return real_statvfs(path)

    fcntl.flock, os.unlink, os.rmdir = flock_paused, unlink_after_second_opens, rmdir_loses_to_a_file
    engine.os.statvfs = full_for_first_only
    try:
        try:
            engine.offload(src, [race], label="CARD101", source_reread=False)
            first_refused = False
        except RuntimeError as e:
            first_refused = "not enough space" in str(e)
        first_done.set()
        for t in threading.enumerate():
            if t.name == "second":
                t.join(30)
    finally:
        first_done.set()
        fcntl.flock, os.unlink, os.rmdir = real_flock, real_unlink, real_rmdir
        engine.os.statvfs = real_statvfs
    check("the race is the one meant: refused, lock unlinked, folder kept by a late file",
          first_refused and tree(race) == ["CARD101", "CARD101/arrived.txt"],
          f"{first_refused} {tree(race)}")
    check("an offload holding the unlinked lock is refused, not left to write",
          len(second_said) == 1 and "being removed by another offload" in second_said[0],
          str(second_said))
    r_race = engine.offload(src, [race], label="CARD101", source_reread=False)
    check("the folder then takes an offload under a fresh lock",
          r_race.ok and "CARD101/.dumptruck-job.lock" in tree(race))

    # The same drive takes the card once there is room, empty folders included.
    r = engine.offload(src, [fresh_a], label="CARD101", source_reread=False)
    after = tree(fresh_a)
    check("the refused drive takes the card on the next run",
          r.ok and "CARD101/DCIM/100MEDIA/a.mov" in after
          and "CARD101/PRIVATE/M4ROOT/CLIP/c.mxf" in after
          and "CARD101/DCIM/EMPTY" in after,
          str(after))


def scenario_read_only_destination_named(base):
    """[102] A read-only destination failed with only the card name, so the
    operator could not tell which drive to fix."""
    print("[102] a read-only destination is named in the failure")
    src = os.path.join(base, "CARD102")
    make_card(src, {"DCIM/100MEDIA/a.mov": 4096})
    ro = os.path.join(base, "D102RO")
    rw = os.path.join(base, "D102RW")
    os.makedirs(ro)
    os.makedirs(rw)
    os.chmod(ro, 0o555)
    said = ""
    try:
        engine.offload(src, [ro, rw], label="CARD102", source_reread=False)
    except PermissionError as e:
        said = str(e)
    finally:
        os.chmod(ro, 0o755)
    check("the failure names the read-only drive and the card folder",
          ro in said and "CARD102" in said, said)
    check("the writable drive is left without a card folder",
          os.listdir(rw) == [], str(os.listdir(rw)))


def scenario_scope_and_last_seal(base):
    """[103] Only a complete volume with both copies still there can clear."""
    print("[103] source scope and destination checks after the last checksum write")
    src = os.path.join(base, "CARD103")
    first, second = (os.path.join(base, name) for name in ("D103A", "D103B"))
    os.mkdir(first)
    os.mkdir(second)
    make_card(src, {"DCIM/A.mov": 1024, "PRIVATE/B.mov": 128})
    dests = [first, second]

    def stores(path):
        return frozenset({next((d for d in dests if path.startswith(d + os.sep)), src)})

    # Exercise the engine's actual comparison of the mount and source pins.
    with patch.object(engine.macio, "physical_stores", stores), \
            patch.object(engine.macio, "describe_volume", return_value=(src, "apfs", True, "")), \
            patch.object(os.path, "ismount", side_effect=lambda path: path == src):
        folder = engine.offload(os.path.join(src, "DCIM"), dests, label="FOLDER103")
        partial = folder.attestation()
        check("a folder verifies on two independent drives without clearing its card",
              folder.fully_verified and partial["distinct_physical_devices"] == 2
              and not partial["safe_to_wipe_source"] and partial["source_scope"] == "folder"
              and len(partial["safe_to_wipe_blockers"]) == 1
              and partial["safe_to_wipe_blockers"][0].startswith("selected folder:")
              and all(not os.path.exists(os.path.join(d, "FOLDER103/PRIVATE")) for d in dests),
              str(partial))
        picked = engine.offload(src, dests, label="PICK103", selection=["DCIM/A.mov"])
        att = picked.attestation()
        check("selection alone blocks clearing even at a mounted root",
              picked.fully_verified and not att["safe_to_wipe_source"]
              and att["source_scope"] == "picked_files"
              and att["safe_to_wipe_blockers"][0].startswith("picked files:"), str(att))
        whole = engine.offload(src, dests, label="WHOLE103")
        att = whole.attestation()
        check("copying the mounted root includes the other folder and permits clearance",
              whole.fully_verified and att["safe_to_wipe_source"]
              and att["source_scope"] == "whole_volume" and att["copies_on_source_disk"] == 0
              and all(os.path.isfile(os.path.join(d, "WHOLE103/PRIVATE/B.mov")) for d in dests),
              str(att))
        if engine.macio.IS_MACOS:
            with patch.object(engine.macio, "describe_volume", return_value=None):
                unknown = engine.offload(src, dests, label="UNKNOWN103").attestation()
            check("unknown mount identity never grants clearance",
                  not unknown["safe_to_wipe_source"] and unknown["source_scope"] == "folder")

        # Simulate an inode change on rename and a discrepancy at the
        # committed name. Re-read only when necessary, before file_done.
        real_stat = engine._stat_identity
        real_cold = engine._cold_hash

        def renumbered(name, leaf):
            ident = real_stat(name, leaf)
            if ident is not None and name == "A.mov":
                return dict(ident, ino=ident["ino"] + 1)
            return ident

        for mismatch in (False, True):
            rechecks = []
            def cold(name, *args, **kwargs):
                digest = real_cold(name, *args, **kwargs)
                if name == "A.mov":
                    rechecks.append(callable(kwargs.get("progress")))
                    if mismatch:
                        return "bad"
                return digest

            with patch.object(engine, "_stat_identity", renumbered), patch.object(engine, "_cold_hash", cold):
                result = engine.offload(src, dests, label="RENUMBER103" + str(int(mismatch)),
                                        source_reread=False)
            a = next(f for f in result.files if f.rel_path == "DCIM/A.mov")
            check(f"renumbered copy rechecked once per drive with progress (mismatch={mismatch})",
                  rechecks == [True, True] and result.ok != mismatch
                  and len(a.dest_identity) == (0 if mismatch else 2)
                  and set(a.dest_status.values()) == ({"failed"} if mismatch else {"verified"}),
                  f"{rechecks} {a.dest_status} {result.errors}")

        write_legacy = mhl.write_mhl_v11
        for change in ("removed", "rewritten", "replaced", "root", "custody"):
            label = "LATE103_" + change
            cr1, cr2 = [os.path.join(d, label) for d in dests]
            victim = os.path.join(cr1, "DCIM/A.mov")

            def change_first_during_last(cr, *args, **kwargs):
                if cr == cr2:
                    if change == "removed":
                        os.unlink(victim)
                    elif change in ("rewritten", "replaced"):
                        before = os.stat(victim)
                        if change == "replaced":
                            os.rename(victim, victim + ".old")
                        with open(victim, "wb") as f:
                            f.write(os.urandom(before.st_size))
                        os.utime(victim, ns=(before.st_atime_ns, before.st_mtime_ns))
                    else:
                        path = cr1 if change == "root" else os.path.join(cr1, mhl.ASCMHL_DIR)
                        os.rename(path, path + ".old")
                        os.mkdir(path)
                return write_legacy(cr, *args, **kwargs)

            with patch.object(mhl, "write_mhl_v11", change_first_during_last):
                res = engine.offload(src, dests, label=label, source_reread=False)
            att = res.attestation()
            _, receipt = report.build_report(res, att, SimpleNamespace(format_name="Generic"), {})
            row = next(f for f in receipt["files"] if f["path"] == "DCIM/A.mov")
            check(f"last manifest catches a late change on the first drive ({change})",
                  not res.ok and not res.fully_verified and not att["safe_to_wipe_source"]
                  and not receipt["attestation"]["safe_to_wipe_source"]
                  and row["status"][cr2] == "verified"
                  and (change == "custody" or (row["status"][cr1] == "failed"
                                               and att["distinct_physical_devices"] == 1))
                  and not any(p.startswith(cr1 + os.sep) for p in res.manifests),
                  f"{row} {res.errors}")
            check(f"receipt lists only the unaffected drive's manifests ({change})",
                  bool(receipt["manifests"])
                  and all(p.startswith(cr2 + os.sep) and os.path.isfile(p)
                          for p in receipt["manifests"])
                  and (change in ("root", "custody")
                       or any(n.endswith(".mhl") for n in os.listdir(os.path.join(cr1, mhl.ASCMHL_DIR)))),
                  str(receipt["manifests"]))


@patch.object(engine, "_is_volume_root", new=lambda *_: True)
def scenario_mixed_trust_blocks_wipe(base):
    """[85] Desktop QA round 3, R3-06 (critical). A run that mixes a copy
    trusted from history on one destination with a fresh copy on the other
    must never say SAFE TO WIPE: the trusted bytes were not read this run,
    and the corrupt copy the reproduction plants is exactly what the verdict
    would have wiped the card over."""
    print("[85] history-trusted copy on one destination never earns a fresh wipe verdict")
    src85 = os.path.join(base, "CARD85")
    d85a, d85b = os.path.join(base, "D85A"), os.path.join(base, "D85B")
    os.makedirs(d85a), os.makedirs(d85b)
    make_card(src85, {"mixed_unique.txt": 35})
    # Whole-second source mtime, as the round-3 fixture had.
    whole = (int(time.time()) - 60) * 1_000_000_000
    os.utime(os.path.join(src85, "mixed_unique.txt"), ns=(whole, whole))
    real_stores85 = engine.macio.physical_stores

    def _stores85(path):
        if "D85A" in path:
            return frozenset({"disk85a"})
        if "D85B" in path:
            return frozenset({"disk85b"})
        return real_stores85(path)

    copy_a = os.path.join(d85a, "R3_MIXED_TRUST/mixed_unique.txt")
    copy_b = os.path.join(d85b, "R3_MIXED_TRUST/mixed_unique.txt")
    try:
        engine.macio.physical_stores = _stores85
        res85 = engine.offload(src85, [d85a, d85b], label="R3_MIXED_TRUST")
        att85 = res85.attestation()
        check("baseline two-device offload is SAFE", att85["safe_to_wipe_source"], str(att85))
        # K283: each wipe gate on its own must drop SAFE on this baseline.
        for field85, bad85, msg85 in [
            ("io_nocache_all", False, "cache bypass failed on at least one destination write"),
            ("io_verify_nocache_all", False,
             "cache bypass failed on at least one destination verify read"),
            ("uncopied_source_objects", 1, "source object(s) were not copied"),
            ("camera_history_failed", True, "camera-written MHL custody"),
            ("loose_files", True, "picked files:"),
            ("whole_volume", False, "selected folder:"),
        ]:
            keep85 = getattr(res85, field85)
            setattr(res85, field85, bad85)
            a85 = res85.attestation()
            setattr(res85, field85, keep85)
            check(f"{field85} alone blocks SAFE on a two-device baseline",
                  not a85["safe_to_wipe_source"]
                  and a85["safe_to_wipe_blockers"]
                  and all(msg85 in b for b in a85["safe_to_wipe_blockers"]),
                  str(a85["safe_to_wipe_blockers"]))
        if engine.macio.IS_MACOS:
            for fn85, msg85 in [("setup_dest_write_fd", "destination write"),
                                ("setup_verify_fd", "destination verify read")]:
                orig85 = getattr(engine.macio, fn85)
                setattr(engine.macio, fn85, lambda fd: False)
                try:
                    r85n = engine.offload(src85, [d85a, d85b], label="NOCACHE_" + fn85)
                finally:
                    setattr(engine.macio, fn85, orig85)
                a85n = r85n.attestation()
                check(f"{fn85} returning False drops SAFE with the cache-bypass blocker",
                      r85n.ok and not a85n["safe_to_wipe_source"]
                      and any("cache bypass failed" in b and msg85 in b
                              for b in a85n["safe_to_wipe_blockers"]),
                      str(a85n["safe_to_wipe_blockers"]))

        # Second card read off (the app default): one read plus two fully
        # verified drives still earns SAFE; a failed or missing requested
        # second read still blocks.
        res85one = engine.offload(src85, [d85a, d85b], label="ONE_READ", source_reread=False)
        att85one = res85one.attestation()
        check("second read off still earns SAFE on two verified drives",
              att85one["safe_to_wipe_source"] and att85one["source_read_count"] == 1
              and att85one["source_reread_requested"] is False, str(att85one))
        res85one.source_reread_ok = False
        check("a second read that disagreed always blocks SAFE",
              not res85one.attestation()["safe_to_wipe_source"])
        res85one.source_reread_ok = None
        res85one.source_reread_requested = True
        check("a requested second read that never ran blocks SAFE",
              not res85one.attestation()["safe_to_wipe_source"])

        # Step 2: one byte flips on A, size and mtime intact; B's copy goes.
        st_a = os.stat(copy_a)
        with open(copy_a, "r+b") as f:
            f.seek(7)
            b = f.read(1)
            f.seek(7)
            f.write(bytes([b[0] ^ 0xFF]))
        os.utime(copy_a, ns=(st_a.st_mtime_ns, st_a.st_mtime_ns))
        os.remove(copy_b)

        # Step 3: one-file rerun. A trusts from history, B copies fresh.
        res85b = engine.offload(src85, [d85a, d85b], label="R3_MIXED_TRUST")
        att85b = res85b.attestation()
        check("one-file mixed run counts the history-trusted file",
              att85b["files_trusted_from_prior_generations"] == 1, str(att85b))
        check("one-file mixed run: only the fresh destination is independently verified",
              att85b["independently_verified_destinations"] == 1, str(att85b))
        check("one-file mixed run is not SAFE and names prior-history trust",
              not att85b["safe_to_wipe_source"]
              and any("prior-generation trust" in x for x in att85b["safe_to_wipe_blockers"]),
              str(att85b["safe_to_wipe_blockers"]))

        # Step 4: a second, new file on both; B's copy of the first goes again.
        make_card(src85, {"new_on_both.txt": 30})
        os.remove(copy_b)
        res85c = engine.offload(src85, [d85a, d85b], label="R3_MIXED_TRUST")
        att85c = res85c.attestation()
        statuses_a = sorted(f.dest_status.get(os.path.join(d85a, "R3_MIXED_TRUST"))
                            for f in res85c.files)
        check("two-file mixed run: A holds one trusted and one verified status",
              statuses_a == ["trusted", "verified"], str(statuses_a))
        check("two-file mixed run counts the trusted file (round-3 R3-06)",
              att85c["files_trusted_from_prior_generations"] == 1, str(att85c))
        check("two-file mixed run: A is not an independently verified destination",
              att85c["independently_verified_destinations"] == 1
              and att85c["distinct_physical_devices"] == 1, str(att85c))
        check("two-file mixed run is NOT SAFE TO WIPE over the corrupt trusted copy",
              not att85c["safe_to_wipe_source"], str(att85c))
        check("two-file mixed run names prior-history trust as a blocker",
              any("prior-generation trust" in x for x in att85c["safe_to_wipe_blockers"]),
              str(att85c["safe_to_wipe_blockers"]))
        src_hash85 = next(f for f in res85c.files
                          if f.rel_path == "mixed_unique.txt").hashes["xxh64"]
        check("the corrupt copy is still corrupt (trust read nothing)",
              hasher.hash_file(copy_a, ["xxh64"])["xxh64"] != src_hash85)
        check("receipt counts agree: trusted files and verified destinations are consistent",
              (att85c["files_trusted_from_prior_generations"] > 0)
              == (att85c["independently_verified_destinations"] < 2), str(att85c))

        # Re-verification must surface the damage explicitly, never SAFE.
        os.remove(copy_b)
        res85d = engine.offload(src85, [d85a, d85b], label="R3_MIXED_TRUST",
                                reverify_existing=True)
        att85d = res85d.attestation()
        # The damage is named and the card's good bytes are saved beside
        # the damaged copy; the dump itself does not fail (Joshua
        # 2026-11-09: copy safely, overwrite nothing, never refuse).
        good85 = os.path.join(d85a, "R3_MIXED_TRUST", "mixed_unique_2.txt")
        # Both drives have the bytes, but only one has a good roll under
        # the original names. The damaged roll cannot count toward release.
        check("--reverify-existing names the damaged copy and saves the card's file beside it",
              res85d.ok and att85d["independently_verified_destinations"] == 1
              and not att85d["safe_to_wipe_source"]
              and any("mixed_unique.txt" in w and "damaged" in w for w in res85d.warnings)
              and os.path.isfile(good85)
              and hasher.hash_file(good85, ["xxh64"])["xxh64"] == src_hash85
              and hasher.hash_file(copy_a, ["xxh64"])["xxh64"] != src_hash85,
              f"{res85d.errors} {res85d.warnings}")
        # The damaged file is still there on the next read, so it is named
        # again; the good copy beside it is recognised, not copied a third
        # time (Sol r1, S1).
        res85d2 = engine.offload(src85, [d85a, d85b], label="R3_MIXED_TRUST",
                                 reverify_existing=True)
        check("a later re-verify still names the damaged copy and adds no third file",
              res85d2.ok and not res85d2.attestation()["safe_to_wipe_source"]
              and any("mixed_unique.txt" in w and "damaged" in w for w in res85d2.warnings)
              and not os.path.exists(os.path.join(d85a, "R3_MIXED_TRUST", "mixed_unique_3.txt")),
              f"{res85d2.errors} {res85d2.warnings}")
        # The wrap report's hash for the clip belongs to the numbered file,
        # and the row says so (Sol r1, S2).
        _doc85d, receipt85d = report.build_report(
            res85d, att85d, SimpleNamespace(format_name="Generic"), {})
        wrap85d, _ = report.build_wrap_report([receipt85d])
        check("the wrap report says where a saved-beside file is",
              "saved beside it as mixed_unique_2.txt" in wrap85d
              and "saved beside it as mixed_unique_2.txt" in _doc85d)
        check("--reverify-existing trusts nothing",
              att85d["files_trusted_from_prior_generations"] == 0, str(att85d))

        # Interrupted-destination retry shape: A holds a verified subset from a
        # prior sealed run, B has nothing. Every file on A is trusted, every
        # file on B is fresh. Never SAFE, and A is not independently verified.
        src85e = os.path.join(base, "CARD85E")
        d85ea, d85eb = os.path.join(base, "D85A/RETRY"), os.path.join(base, "D85B/RETRY")
        os.makedirs(d85ea), os.makedirs(d85eb)
        make_card(src85e, {"one.mov": 4096, "two.mov": 4096, "three.mov": 4096})
        res85e = engine.offload(src85e, [d85ea], label="R3_RETRY")
        check("retry setup: single-destination run sealed", res85e.ok and res85e.manifests,
              str(res85e.manifests))
        res85f = engine.offload(src85e, [d85ea, d85eb], label="R3_RETRY")
        att85f = res85f.attestation()
        check("retry with one fully trusted destination counts every trusted file",
              att85f["files_trusted_from_prior_generations"] == 3, str(att85f))
        check("retry with one fully trusted destination is not SAFE",
              not att85f["safe_to_wipe_source"]
              and att85f["independently_verified_destinations"] == 1
              and any("prior-generation trust" in x for x in att85f["safe_to_wipe_blockers"]),
              str(att85f))
        res85g = engine.offload(src85e, [d85ea, d85eb], label="R3_RETRY", reverify_existing=True)
        att85g = res85g.attestation()
        check("retry re-verified on both devices earns SAFE honestly",
              res85g.ok and att85g["safe_to_wipe_source"]
              and att85g["files_trusted_from_prior_generations"] == 0
              and att85g["independently_verified_destinations"] == 2, str(att85g))
        # Source read failure on a file trusted on A and absent on B: the
        # run fails, and the trusted copy is still counted and recorded.
        os.remove(os.path.join(d85eb, "R3_RETRY/one.mov"))
        locked85 = os.path.join(src85e, "one.mov")
        os.chmod(locked85, 0)
        try:
            res85h = engine.offload(src85e, [d85ea, d85eb], label="R3_RETRY",
                                    source_reread=False)
        finally:
            os.chmod(locked85, 0o644)
        att85h = res85h.attestation()
        one85 = next(f for f in res85h.files if f.rel_path == "one.mov")
        check("source read failure still records the trusted destination status",
              not res85h.ok and one85.dest_status.get(os.path.join(d85ea, "R3_RETRY")) == "trusted"
              and one85.dest_status.get(os.path.join(d85eb, "R3_RETRY")) == "failed",
              str(one85.dest_status))
        # one.mov trusted on A only (counted in the failure path) plus
        # two.mov and three.mov trusted everywhere: three files on trust.
        check("source read failure still counts the file accepted on trust",
              att85h["files_trusted_from_prior_generations"] == 3
              and not att85h["safe_to_wipe_source"], str(att85h))
        # Pure continuation: the blocker says nothing was read, not "0 devices".
        res85i = engine.offload(src85e, [d85ea, d85eb], label="R3_RETRY")
        att85i = res85i.attestation()
        check("continuation blocker names the unread copies, not a device count",
              att85i["independently_verified_destinations"] == 0
              and any("no destination copy was fully read" in b for b in att85i["safe_to_wipe_blockers"])
              and not any("span only" in b for b in att85i["safe_to_wipe_blockers"]),
              str(att85i["safe_to_wipe_blockers"]))
        doc85, receipt85 = report.build_report(res85i, att85i, SimpleNamespace(format_name="Generic"), {})
        wrap85, _ = report.build_wrap_report([receipt85])
        wording85 = "none fully read this run, prior generations trusted"
        check("receipt explains why no whole copy was read", wording85 in doc85)
        check("wrap uses the same unread-copy wording", wording85 in wrap85)
        check("missing copy counts stay unknown", report._copies_devices_text({}) == "Not recorded / Not recorded")
    finally:
        engine.macio.physical_stores = real_stores85



def scenario_verify_normalizes_unicode_names(base):
    """[86] Desktop QA round 3, R3-02. Verify Existing Custody compares the
    on-disk listing with the manifest in NFC, so an untouched accented name
    on an HFS+ destination (which lists NFD) is not a phantom new file."""
    print("[86] later custody check compares names in NFC (HFS+ lists NFD)")
    from dumptruck import cli as _cli
    nfc_name = unicodedata.normalize("NFC", "café 日本語.txt")
    nfd_name = unicodedata.normalize("NFD", nfc_name)
    check("fixture: NFC and NFD spellings differ as strings", nfc_name != nfd_name)
    manifest = {"hello.txt": {}, nfc_name: {}, "CLIPS/" + nfc_name: {}}
    check("NFD listing of manifested names is not new",
          _cli._unmanifested_names({"hello.txt", nfd_name, "CLIPS/" + nfd_name}, manifest)
          == set())
    check("a genuinely new file is still new",
          _cli._unmanifested_names({"hello.txt", nfd_name, "extra.bin"}, manifest)
          == {"extra.bin"})
    both = _cli._unmanifested_names({nfc_name, nfd_name}, manifest)
    check("two on-disk spellings of one manifested name: exactly one stays new",
          len(both) == 1 and both <= {nfc_name, nfd_name}, str(both))
    check("NFC listing against an NFD-sealed manifest is not new either",
          _cli._unmanifested_names({nfc_name}, {nfd_name: {}}) == set())
    # Two manifest rows that differ only by normalization (a
    # normalization-sensitive share): each spelling claims its own row.
    check("two rows differing only by normalization, both present: nothing new",
          _cli._unmanifested_names({nfc_name, nfd_name}, {nfc_name: {}, nfd_name: {}}) == set())
    check("two such rows with a third spelling on disk: only the third is new",
          _cli._unmanifested_names({nfc_name, nfd_name, "x" + nfc_name},
                                   {nfc_name: {}, nfd_name: {}}) == {"x" + nfc_name})
    check("an exact spelling keeps its own row when a cross-spelling would steal it",
          _cli._unmanifested_names({nfc_name, nfd_name}, {nfc_name: {}}) in ({nfd_name},))

    # Round trip on a real HFS+ volume when hdiutil is available: offload an
    # NFC-named file, then run the CLI verify against the HFS+ copy.
    if os.environ.get("DUMPTRUCK_TEST_SKIP_DISK_IMAGE") == "1":
        print("  NOTE  HFS+ round trip skipped by test environment")
        return
    hdiutil = shutil.which("hdiutil")
    if not hdiutil:
        print("  NOTE  HFS+ round trip skipped (hdiutil unavailable)")
        return
    image = os.path.join(base, "hfs86.sparseimage")
    volname = f"DTR3_02_{os.getpid()}"
    # macOS can refuse a mount point on an external disk. Keep the image
    # and generated footage in the test arena, only the mount point local.
    mountpoint = tempfile.mkdtemp(prefix="dumptruck-hfs-", dir="/private/tmp")
    attach_attempted = False
    try:
        # Sparse: the engine's free-space margin refuses tiny volumes.
        r = subprocess.run([hdiutil, "create", "-size", "1g", "-type", "SPARSE",
                            "-fs", "HFS+J", "-volname", volname, "-quiet", image],
                           capture_output=True, text=True, timeout=60)
        r.check_returncode()
        attach_attempted = True
        r = subprocess.run([hdiutil, "attach", "-nobrowse", "-mountpoint", mountpoint, "-plist", image],
                           capture_output=True, text=True, timeout=60)
        r.check_returncode()
        import plistlib
        plist = plistlib.loads(r.stdout.encode())
        check("HFS+ image mounted in local scratch", any(
            ent.get("mount-point") == mountpoint for ent in plist.get("system-entities", [])))
        src86 = os.path.join(base, "CARD86")
        make_card(src86, {"hello.txt": 64, nfc_name: 96, "CLIPS/" + nfc_name: 128})
        res86 = engine.offload(src86, [mountpoint], label="R3_LATER_VERIFY",
                               source_reread=False)
        check("offload to HFS+ sealed", res86.ok and res86.manifests, str(res86.errors))
        listed = os.listdir(os.path.join(mountpoint, "R3_LATER_VERIFY"))
        check("HFS+ lists the accented name decomposed",
              nfd_name in listed and nfc_name not in listed, str(listed))
        code, out = run_verify(os.path.join(mountpoint, "R3_LATER_VERIFY"))
        check("untouched HFS+ card passes a later custody check with zero new files",
              code == 0 and "0 new" in out and "3/3" in out, out.strip())
        with open(os.path.join(mountpoint, "R3_LATER_VERIFY/hello.txt"), "r+b") as f:
            f.seek(3)
            old_byte = f.read(1)
            f.seek(3)
            f.write(bytes([old_byte[0] ^ 0xff]))
        code, out = run_verify(os.path.join(mountpoint, "R3_LATER_VERIFY"))
        check("damage on the HFS+ card is still one checksum failure, zero new",
              code == 1 and "1 failed" in out and "0 new" in out, out.strip())
    finally:
        if attach_attempted:
            # Identify our image even if attach timed out or returned bad plist.
            # Never leave a mounted filesystem for the arena cleanup to recurse into.
            import plistlib
            info = subprocess.run([hdiutil, "info", "-plist"], capture_output=True,
                                  check=True, timeout=30)
            images = plistlib.loads(info.stdout).get("images", [])
            for mounted in images:
                if os.path.realpath(mounted.get("image-path", "")) != os.path.realpath(image):
                    continue
                devices = [e["dev-entry"] for e in mounted.get("system-entities", [])
                           if e.get("dev-entry")]
                if not devices:
                    raise RuntimeError("HFS+ test image is attached without a detachable device")
                subprocess.run([hdiutil, "detach", devices[0], "-force"],
                               capture_output=True, text=True, timeout=60, check=True)
        if os.path.isdir(mountpoint):
            os.rmdir(mountpoint)


def scenario_report_limits_and_pdf_failure(base):
    """[87] Desktop QA round 5, R5-03 and R5-04: a 60k-row receipt must stay
    inspectable, and a PDF that cannot be printed is reported, not dropped."""
    print("[87] receipt caps fit real cards; PDF failure is named")
    check("receipt byte cap fits a 60,001-file receipt with room",
          report.MAX_RECEIPT_BYTES >= 64 * 1024 * 1024
          and report.MAX_FILES_PER_RECEIPT >= 200_000)
    # K227: one error per file on a dead destination must not push the
    # receipt past the 10,000-error limit its readers enforce.
    src227 = os.path.join(base, "CARD227")
    d227 = os.path.join(base, "D227")
    os.makedirs(d227)
    make_card(src227, {"A001.mov": 512})
    res227 = engine.offload(src227, [d227], label="CARD227")
    res227.errors = [f"CLIPS/F{i:05d}.dng -> D2: No such device" for i in range(10_050)]
    res227.errors.append("x" * 9000)
    _doc227, rec227 = report.build_report(
        res227, res227.attestation(), SimpleNamespace(format_name="Generic", reel_name=None), {})
    try:
        valid227 = report.validate_receipt_dict(json.loads(json.dumps(rec227))) is not None
    except ValueError as e:
        valid227 = str(e)
    check("a receipt with more than 10,000 errors is capped and still validates",
          len(rec227["errors"]) == report.MAX_ERRORS_PER_RECEIPT
          and rec227["errors"][-1].startswith("... and") and valid227 is True,
          str(valid227))
    # K235: the Destinations table says which drive holds a good copy.
    src235 = os.path.join(base, "CARD235")
    d235a, d235b = os.path.join(base, "D235A"), os.path.join(base, "D235B")
    os.makedirs(d235a), os.makedirs(d235b)
    make_card(src235, {"A001.mov": 512, "A002.mov": 512, "A003.mov": 512})
    res235 = engine.offload(src235, [d235a, d235b], label="CARD235")
    for f235 in res235.files:
        f235.dest_status[os.path.join(res235.destinations[1], "CARD235")] = "failed"
    doc235, _rec235 = report.build_report(
        res235, res235.attestation(), SimpleNamespace(format_name="Generic", reel_name=None), {})
    dests235 = doc235.split("<h2>Destinations</h2>", 1)[-1].split("</table>", 1)[0]
    check("each destination row counts its own verified and failed files",
          f'{os.path.join(res235.destinations[0], "CARD235")}</td><td>3 verified</td>' in dests235
          and f'{os.path.join(res235.destinations[1], "CARD235")}</td><td>3 failed</td>' in dests235,
          dests235)
    # K239: decimal sizes like the app, and job time as hours:minutes:seconds.
    res235.finished_at = res235.started_at + 5423.7
    doc239, _rec239 = report.build_report(
        res235, res235.attestation(), SimpleNamespace(format_name="Generic", reel_name=None), {})
    check("report sizes are decimal and the job duration is h:mm:ss",
          report._human(128_000_000_000) == "128.00 GB" and report._human(999) == "999 B"
          and "<td>Job duration</td><td>01:30:24</td>" in doc239)
    # K241: a second card read that did not match says so in its own row.
    def reread241(consistent, requested=True):
        att241 = dict(res235.attestation(), source_reread_consistent=consistent,
                      source_reread_requested=requested, source_read_count=2)
        d241, _r241 = report.build_report(
            res235, att241, SimpleNamespace(format_name="Generic", reel_name=None), {})
        return d241.split("<td>Source read passes</td><td>", 1)[-1].split("</td></tr>", 1)[0]
    bad241, good241, none241 = reread241(False), reread241(True), reread241(None)
    check("a mismatched second card read is called out in the read-passes row",
          "did not match" in bad241 and 'class="bad"' in bad241
          and "(re-read consistent)" in good241 and "did not match" not in good241
          and "consistent" not in none241 and "did not match" not in none241,
          str((bad241, good241, none241)))
    # K245: a picked-files run is not called a card in its report.
    from dumptruck import cards as cards245
    from dataclasses import replace
    loose245 = replace(res235, loose_files=True)
    whole245 = replace(res235, whole_volume=True)
    doc245, _r245 = report.build_report(
        loose245, loose245.attestation(), cards245.CardInfo("loose", "Picked files"), {})
    card245, _r245b = report.build_report(
        whole245, whole245.attestation(), cards245.CardInfo("generic", "Generic"), {})
    check("a picked-files report says picked, a card report says on card",
          "Files picked / copied this run" in doc245 and "Picked files card" not in doc245
          and "on card" not in doc245
          and "Files on card / copied this run" in card245 and "Generic card ·" in card245)
    # K240: AAC/MP3 have no bit depth; no dangling 'bit' in the report.
    def audio240(bits):
        return {"probe": {"duration_s": 1.0, "container": "mov", "timecode": None, "video": None,
                          "audio": {"codec": "aac", "channels": 2, "sample_rate": "48000", "bits": bits}},
                "thumbs": []}
    doc240, _r240 = report.build_report(
        res235, res235.attestation(), SimpleNamespace(format_name="Generic", reel_name=None),
        {"A001.mov": audio240(""), "A002.mov": audio240("0"), "A003.mov": audio240("24")})
    check("audio without a bit depth prints no dangling 'bit'",
          "2ch 48000Hz bit" not in doc240 and "0bit" not in doc240
          and "2ch 48000Hz 24bit" in doc240 and "aac 2ch 48000Hz<" in doc240, doc240[-2500:])
    # K238: the client-facing report puts engine reasons in plain words and
    # shows anything unknown as written.
    att238 = dict(res235.attestation(), safe_to_wipe_source=False, safe_to_wipe_blockers=[
        "copies span only 1 known physical device(s); 2+ required",
        "no consistent second source read this run",
        "2 file(s) were trusted from earlier offloads (--reverify-existing re-reads them)",
        "a brand new engine reason"])
    doc238, rec238 = report.build_report(
        res235, att238, SimpleNamespace(format_name="Generic", reel_name=None), {})
    row238 = doc238.split("Why not safe to clear</td><td>", 1)[-1].split("</td></tr>", 1)[0]
    visible238 = re.sub(r'<span class="mono" title="engine reason">.*?</span>', "", row238)
    check("report blockers read in plain words, unknown ones verbatim",
          "Clearing a card requires two." in visible238
          and "second read of the card" in visible238
          and "Maximum verification" in visible238
          and "--reverify-existing" not in visible238 and "2+ required" not in visible238
          and "a brand new engine reason" in visible238
          and rec238["attestation"]["safe_to_wipe_blockers"] == att238["safe_to_wipe_blockers"],
          row238)
    big_html = os.path.join(base, "big87.html")
    with open(big_html, "w") as f:
        f.write("<html><body>" + ("<p>row</p>\n" * (report.MAX_PDF_HTML_BYTES // 10 + 1)) + "</body></html>")
    ok, detail = report.html_to_pdf_detail(big_html, os.path.join(base, "big87.pdf"))
    check("oversized HTML skips the PDF with a named reason",
          not ok and "PDF limit" in detail and not os.path.exists(os.path.join(base, "big87.pdf")),
          detail)
    small_html = os.path.join(base, "small87.html")
    with open(small_html, "w") as f:
        f.write("<html><body><p>one row</p></body></html>")
    # An unwritable PDF path: Chrome cannot produce the file, so the print
    # fails and the reason must come back as text, never a silent False.
    ok2, detail2 = report.html_to_pdf_detail(small_html,
                                             os.path.join(base, "no_such_dir87/out.pdf"))
    check("a failed print returns a reason string", not ok2 and bool(detail2), detail2)
    # K034: '#', '?' and '%' in a drive or card name must not break the
    # file URL Chrome loads.
    if any(os.path.exists(c) for c in report.CHROME_PATHS):
        for name34 in ("SSD #2", "A?b 100%"):
            d34 = os.path.join(base, name34)
            os.makedirs(d34, exist_ok=True)
            h34 = os.path.join(d34, "r.html")
            with open(h34, "w") as f:
                f.write("<html><body><p>one row</p></body></html>")
            # Chrome is occasionally flaky when other renders run at once;
            # a few tries keep this about URLs, not machine load.
            for _try34 in range(3):
                ok34, det34 = report.html_to_pdf_detail(h34, os.path.join(d34, "r.pdf"))
                if ok34:
                    break
            check(f"PDF prints from a folder named {name34!r}",
                  ok34 and os.path.isfile(os.path.join(d34, "r.pdf")), det34)
    else:
        print("  SKIP  no Chrome installed; '#' and '%' path PDF check not run")
    real_run34 = report.subprocess.run
    try:
        report.subprocess.run = lambda *a, **k: subprocess.CompletedProcess(
            a[0], 0, b"", b"[ERROR:externally_managed_app_manager.cc] https://mail.google.com/x")
        ok34b, det34b = report.html_to_pdf_detail(small_html, os.path.join(base, "none34.pdf"))
    finally:
        report.subprocess.run = real_run34
    check("a clean Chrome exit with no PDF says so instead of quoting stderr",
          not ok34b and det34b == "Chrome finished but wrote no PDF", det34b)

    # R6-01: --no-report still writes the checksum receipt and names it.
    src88 = os.path.join(base, "CARD88")
    d88 = os.path.join(base, "D88")
    os.makedirs(d88)
    make_card(src88, {"A001.mov": 4096, "B001.mov": 2048})
    p88 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src88, d88, "--label", "R6_NO_REPORT",
         "--no-report", "--no-source-verify", "--json"],
        capture_output=True, text=True, cwd=HERE,
        env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME88")))
    events88 = [json.loads(l) for l in p88.stdout.splitlines() if l.startswith("{")]
    rw88 = next((e for e in events88 if e.get("event") == "report_written"), None)
    check("reports off still emits report_written with receipt paths",
          rw88 is not None and rw88.get("paths") == [] and rw88.get("receipt_paths"),
          str(rw88))
    receipts88 = (rw88 or {}).get("receipt_paths") or []
    check("the receipt exists on disk and parses as a receipt",
          all(os.path.isfile(r) and r.endswith(".receipt.json") for r in receipts88)
          and receipts88 and report.validate_receipt_dict(json.load(open(receipts88[0])), receipts88[0]) is not None,
          str(receipts88))
    check("reports off writes no HTML",
          not any(f.endswith(".html") for dp, _, fs in os.walk(d88) for f in fs))
    check("reports off emits no media_analyzed",
          not any(e.get("event") == "media_analyzed" for e in events88))

    # K029: the report phase reports per-clip progress by card path, after
    # the manifests are sealed and before the report is written.
    d88p = os.path.join(base, "D88P")
    os.makedirs(d88p)
    p88p = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src88, d88p, "--label", "R6_PROGRESS",
         "--no-thumbs", "--no-source-verify", "--json"],
        capture_output=True, text=True, cwd=HERE,
        env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME88P")))
    kinds88p = [json.loads(l) for l in p88p.stdout.splitlines() if l.startswith("{")]
    names88p = [e.get("event") for e in kinds88p]
    ma88p = [e for e in kinds88p if e.get("event") == "media_analyzed"]
    check("report phase emits media_analyzed per clip with card paths",
          sorted(e.get("n") for e in ma88p) == [1, 2]
          and all(e.get("of") == 2 for e in ma88p)
          and sorted(e.get("path") for e in ma88p) == ["A001.mov", "B001.mov"],
          str(ma88p))
    check("media_analyzed falls between manifests_written and report_written",
          "manifests_written" in names88p and "report_written" in names88p and ma88p
          and names88p.index("manifests_written") < names88p.index("media_analyzed")
          and max(i for i, k in enumerate(names88p) if k == "media_analyzed")
          < names88p.index("report_written"),
          str(names88p))

    # K032: report media comes from a destination that holds good copies,
    # and a clip with no good copy there is never probed.
    code88q = """
import json, os, sys
from dumptruck import cli, engine, media
real = engine.offload
mode = sys.argv[1]
def offload(source, dests, **kw):
    res = real(source, dests, **kw)
    first = os.path.join(res.destinations[0], kw["label"])
    for f in res.files:
        if mode == "dropped" or f.rel_path == "A001.mov":
            f.dest_status[first] = "failed" if mode == "dropped" else "conflict"
    return res
engine.offload = offload
def analyze(card_root, rel_paths, **kw):
    print(json.dumps({"root": card_root, "rels": sorted(rel_paths)}), file=sys.stderr)
    return {}
media.analyze_card = analyze
cli.main(["offload"] + sys.argv[2:])
"""
    probes88q = {}
    for mode88q, dests88q in (("dropped", ["D88QA", "D88QB"]), ("conflict", ["D88QC"])):
        roots88q = [os.path.join(base, d) for d in dests88q]
        for r in roots88q:
            os.makedirs(r)
        p88q = subprocess.run(
            [sys.executable, "-c", code88q, mode88q, src88] + roots88q
            + ["--label", "R6_" + mode88q.upper(), "--no-thumbs", "--no-source-verify", "--json"],
            capture_output=True, text=True, cwd=HERE,
            env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME88Q" + mode88q)))
        probes88q[mode88q] = next((json.loads(l) for l in p88q.stderr.splitlines()
                                   if l.startswith('{"root"')), {})
        probes88q[mode88q]["dests"] = roots88q
    dropped88q = probes88q["dropped"]
    check("a dropped first drive moves the report probe to the drive with good copies",
          os.path.realpath(dropped88q.get("root", ""))
          == os.path.realpath(os.path.join(dropped88q["dests"][1], "R6_DROPPED"))
          and dropped88q.get("rels") == ["A001.mov", "B001.mov"], str(dropped88q))
    conflict88q = probes88q["conflict"]
    check("a clip with no good copy at the probed drive is not probed",
          os.path.realpath(conflict88q.get("root", ""))
          == os.path.realpath(os.path.join(conflict88q["dests"][0], "R6_CONFLICT"))
          and conflict88q.get("rels") == ["B001.mov"], str(conflict88q))
    out88 = os.path.join(base, "WRAP88")
    w88 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "wrap-report", receipts88[0], "--out", out88,
         "--json", "--no-pdf"], capture_output=True, text=True, cwd=HERE,
        env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME88"))) if receipts88 else None
    check("a reports-off receipt wraps",
          w88 is not None and w88.returncode == 0 and '"ok": true' in w88.stdout,
          (w88.stdout + w88.stderr)[-300:] if w88 else "no receipt")

    # R6-02: a wrap whose PDF cannot be printed carries the real reason.
    real_detail = report.html_to_pdf_detail
    try:
        report.html_to_pdf_detail = lambda h, p: (False, "HTML report is 12 MB, above the 8 MB PDF limit; open the HTML")
        w88b = subprocess.run(
            [sys.executable, "-c",
             "import json,sys; sys.path.insert(0, %r); from dumptruck import report\n"
             "report.html_to_pdf_detail = lambda h, p: (False, 'HTML report is 12 MB, above the 8 MB PDF limit; open the HTML')\n"
             "try:\n    report.write_wrap_report(receipt_paths=[%r], out_dir=%r, title=None, no_pdf=False)\n"
             "except report.WrapReportPDFUnavailable as e:\n    print(json.dumps({'reason': e.reason, 'html': e.html_path}))"
             % (HERE, receipts88[0], os.path.join(base, "WRAP88B"))],
            capture_output=True, text=True, cwd=HERE) if receipts88 else None
    finally:
        report.html_to_pdf_detail = real_detail
    got88 = json.loads(w88b.stdout.strip().splitlines()[-1]) if w88b and w88b.stdout.strip() else {}
    check("wrap PDF failure names the real reason and keeps the HTML",
          "8 MB PDF limit" in got88.get("reason", "") and os.path.isfile(got88.get("html", "")),
          (w88b.stdout + w88b.stderr)[-300:] if w88b else "no receipt")

    # K033: exFAT has no hard links or RENAME_EXCL. The wrap PDF must still
    # publish, and any save failure must keep the finished HTML path.
    def wrap33(extra, out):
        return subprocess.run(
            [sys.executable, "-c",
             ("import errno,json,os,sys; sys.path.insert(0, %r); from dumptruck import report, engine\n"
              "def fake(h, p):\n    open(p, 'wb').write(b'%%PDF-1.4 stub')\n    return True, ''\n"
              "report.html_to_pdf_detail = fake\n"
              "def nolink(*a, **k):\n    raise OSError(errno.ENOTSUP, 'Operation not supported')\n"
              "os.link = nolink\n%s"
              "try:\n    r = report.write_wrap_report(receipt_paths=[%r], out_dir=%r, title=None, no_pdf=False)\n"
              "    print(json.dumps({'pdf': r['pdf_path'], 'ok': r['pdf_generated']}))\n"
              "except report.WrapReportPDFUnavailable as e:\n    print(json.dumps({'reason': e.reason, 'html': e.html_path}))")
             % (HERE, extra, receipts88[0], out)],
            capture_output=True, text=True, cwd=HERE)
    if receipts88:
        w33 = wrap33("engine._libc = None\n", os.path.join(base, "WRAP33"))
        got33 = json.loads(w33.stdout.strip().splitlines()[-1]) if w33.stdout.strip() else {}
        check("wrap PDF publishes without hard links or RENAME_EXCL (exFAT)",
              got33.get("ok") is True and os.path.isfile(got33.get("pdf") or ""),
              (w33.stdout + w33.stderr)[-300:])
        w33b = wrap33("def boom(*a):\n    raise OSError(errno.EIO, 'Input/output error')\n"
                      "engine._commit_noreplace = boom\n", os.path.join(base, "WRAP33B"))
        got33b = json.loads(w33b.stdout.strip().splitlines()[-1]) if w33b.stdout.strip() else {}
        check("a PDF that cannot be saved keeps the HTML path and names the reason",
              os.path.isfile(got33b.get("html", "")) and "could not be saved" in got33b.get("reason", ""),
              (w33b.stdout + w33b.stderr)[-300:])

    # K318: a linked Reports folder is followed, with a warning that names
    # the real folder; the wrap auto-target skips a linked Wrap folder.
    src318 = os.path.join(base, "CARD318")
    d318 = os.path.join(base, "D318")
    shared318 = os.path.join(base, "SHARED318")
    os.makedirs(d318), os.makedirs(shared318)
    os.symlink(shared318, os.path.join(d318, "Reports"))
    make_card(src318, {"A001.mov": 2048})
    home318 = os.path.join(base, "HOME318")
    p318 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src318, d318, "--label", "LINK318",
         "--no-report", "--no-source-verify", "--json"],
        capture_output=True, text=True, cwd=HERE, env=dict(os.environ, DUMPTRUCK_HOME=home318))
    ev318 = [json.loads(l) for l in p318.stdout.splitlines() if l.startswith("{")]
    warn318 = [e.get("message", "") for e in ev318 if e.get("event") == "source_warning"
               and e.get("message", "").startswith("Report folder ")]
    done318 = next((e for e in ev318 if e.get("event") == "offload_complete"), {})
    check("a linked Reports folder warns and names the real folder",
          len(warn318) == 1 and os.path.realpath(os.path.join(shared318, "LINK318")) in warn318[0],
          str(warn318))
    check("a linked Reports folder still gets the receipt and leaves the copy alone",
          done318.get("ok") is True
          and any(n.endswith(".receipt.json") for n in os.listdir(os.path.join(shared318, "LINK318"))),
          str(done318))
    plain318 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src318, os.path.join(base, "D318P"),
         "--label", "PLAIN318", "--no-report", "--no-source-verify", "--json"],
        capture_output=True, text=True, cwd=HERE, env=dict(os.environ, DUMPTRUCK_HOME=home318))
    check("a plain Reports folder under a linked temp path does not warn",
          "Report folder " not in plain318.stdout, plain318.stdout[-300:])

    # K244: a destination whose Reports folder cannot be written warns by
    # name instead of being dropped while another target succeeds.
    src244 = os.path.join(base, "CARD244")
    d244a, d244b = os.path.join(base, "D244A"), os.path.join(base, "D244B")
    os.makedirs(d244a), os.makedirs(d244b)
    open(os.path.join(d244b, "Reports"), "w").write("not a folder")
    make_card(src244, {"A001.mov": 2048})
    p244 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src244, d244a, d244b, "--label", "R244",
         "--no-report", "--no-source-verify", "--json"],
        capture_output=True, text=True, cwd=HERE,
        env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME244")))
    ev244 = [json.loads(l) for l in p244.stdout.splitlines() if l.startswith("{")]
    warn244 = [e.get("message", "") for e in ev244 if e.get("event") == "source_warning"
               and e.get("message", "").startswith("Report not written")]
    check("a receipt that fails on one destination warns and names it",
          len(warn244) == 1 and d244b in warn244[0]
          and next((e for e in ev244 if e.get("event") == "offload_complete"), {}).get("ok") is True
          and any(n.endswith(".receipt.json")
                  for n in os.listdir(os.path.join(d244a, "Reports", "R244"))),
          str(warn244) + p244.stderr[-300:])
    os.unlink(os.path.join(d318, "Reports"))
    os.makedirs(os.path.join(d318, "Reports"))
    os.symlink(shared318, os.path.join(d318, "Reports", "Wrap"))
    w318 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "wrap-report",
         *[os.path.join(shared318, "LINK318", n) for n in os.listdir(os.path.join(shared318, "LINK318"))
           if n.endswith(".receipt.json")][:1], "--json", "--no-pdf"], capture_output=True, text=True, cwd=HERE,
        env=dict(os.environ, DUMPTRUCK_HOME=home318))
    check("the wrap auto-target skips a linked Wrap folder for the local library",
          w318.returncode == 0 and os.path.isdir(os.path.join(home318, "reports", "wrap"))
          and not any(n.startswith("wrap_report_") for n in os.listdir(shared318)),
          (w318.stdout + w318.stderr)[-300:])

    scenario_report_targets(base)


def scenario_report_targets(base):
    """Reports and receipts must never modify the original or its sealed copies."""
    from pathlib import Path
    from unittest.mock import patch

    root = Path(base).resolve() / "report-targets"
    src, first, second, home = (root / name for name in ("source", "one", "two", "local"))
    files = {"still.JPG": 42, "notes.txt": 17, "broken.mov": 19}
    make_card(src, files)
    first.mkdir()
    second.mkdir()
    result = engine.offload(src, [first, second], label="TEST")
    att = result.attestation()
    card = SimpleNamespace(format_name="Generic")
    events = []
    with patch.object(media, "probe", return_value=None) as probe:
        info = media.analyze_card(first / "TEST", list(files), thumbs=False, event=events.append)
    doc, receipt = report.build_report(result, att, card, info)
    check("unprobed files keep their checksums without a false media warning",
          probe.call_count == 1 and probe.call_args.args[0].endswith("broken.mov")
          and events[-1]["n"] == events[-1]["of"] == len(files)
          and doc.count("ffprobe could not read this file") == 1
          and len(receipt["files"]) == len(files)
          and all(f["path"] in doc and f["hashes"]["xxh64"] in doc for f in receipt["files"]))
    check("folder receipts and HTML withhold whole-card clearance",
          "Files in folder / copied this run" in doc and "Files on card" not in doc
          and "Only the selected folder was copied. Keep the card." in doc
          and receipt["verdict"] == "FOLDER VERIFIED · KEEP CARD"
          and receipt["attestation"]["source_scope"] == "folder"
          and not receipt["attestation"]["safe_to_wipe_source"])

    def deliver(html=False):
        with patch.dict(os.environ, DUMPTRUCK_HOME=str(home)):
            return report.write_receipts_and_report(result, att, card, info, html=html)

    with patch.object(report.json, "dump", wraps=json.dump) as encode, \
            patch.object(report, "_human", side_effect=AssertionError("unexpected HTML")):
        paths, receipts = deliver()
    payloads = [Path(p).read_bytes() for p in receipts]
    check("reports off encodes one identical receipt for both destinations and this Mac",
          not paths and encode.call_count == 1 and len(payloads) == 3
          and len(set(payloads)) == 1
          and payloads[0] == json.dumps(json.loads(payloads[0]), indent=2).encode())

    # Both link positions, including an alias of a renamed source.
    first_dir, second_dir = first / "Reports", second / "Reports" / "TEST"
    first_dir.rename(first / "previous")
    second_dir.rename(second / "previous")
    original = root / "renamed"
    src.rename(original)
    src.mkdir()
    first_dir.symlink_to(src)
    second_dir.symlink_to(original)
    _, receipts = deliver()
    check("linked Reports and label folders cannot even create a directory on the source",
          not list(src.iterdir()) and set(os.listdir(original)) == set(files)
          and len(receipts) == 1 and Path(receipts[0]).is_relative_to(home)
          and sum(w.startswith("Report not written") for w in result.warnings) == 2)
    first_dir.unlink()
    second_dir.unlink()
    first_dir.mkdir()
    second_dir.symlink_to(first / "TEST")
    mkdir = os.mkdir

    def switch_parent(path, *args, **kwargs):
        if path == "TEST" and os.path.samestat(os.fstat(kwargs["dir_fd"]), first_dir.stat()):
            first_dir.rename(first / "moved")
            first_dir.symlink_to(src)
        return mkdir(path, *args, **kwargs)

    with patch.object(os, "mkdir", side_effect=switch_parent):
        _, receipts = deliver()
    check("a swapped parent and a link into a sealed copy cannot redirect writes",
          first_dir.is_symlink() and not list(src.iterdir())
          and not list((first / "TEST").glob("*.receipt.json"))
          and len(receipts) == 1 and Path(receipts[0]).is_relative_to(home))
    first_dir.unlink()
    second_dir.unlink()

    def render(page, pdf):
        # Redirect the first target and occupy the second PDF name with
        # a link to a real source file while the renderer is running.
        first_dir.rename(first / "moved-again")
        first_dir.symlink_to(src)
        next(second_dir.glob("*.html")).with_suffix(".pdf").symlink_to(original / "notes.txt")
        Path(pdf).write_bytes(b"%PDF synthetic")
        return True, ""

    notes = (original / "notes.txt").read_bytes()
    with patch.object(report, "html_to_pdf_detail", side_effect=render):
        paths, receipts = deliver(html=True)
    check("PDF rendering uses the local copy when both destination paths change",
          (original / "notes.txt").read_bytes() == notes and not list(src.iterdir())
          and any(Path(p).is_relative_to(home) and p.endswith(".pdf") for p in paths)
          and all(Path(p).is_file() for p in paths + receipts)
          and sum(w.startswith("PDF report not generated") for w in result.warnings) == 2)



def scenario_arri_sdk_helper_preferred(base):
    """[88] The ARRI Image SDK helper is preferred over the Reference Tool,
    its output is validated, and a helper failure falls back to art-cmd
    with both reasons reported. A fake helper stands in for the SDK."""
    print("[88] ARRI SDK helper: preferred, validated, falls back")
    fake = os.path.join(base, "fake-arri-probe")
    jpeg_src = os.path.join(base, "fake88.jpg")
    subprocess.run([sys.executable, "-c",
                    "import struct,zlib;"
                    "open(%r,'wb').write(bytes.fromhex('ffd8ffe000104a46494600010100000100010000ffdb004300080606070605080707070909080a0c140d0c0b0b0c1912130f141d1a1f1e1d1a1c1c20242e2720222c231c1c2837292c30313434341f27393d38323c2e333432ffc0000b080001000101011100ffc4001f0000010501010101010100000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffda0008010100003f00fbd0ffd9'))" % jpeg_src],
                   check=True)
    with open(fake, "w") as f:
        f.write("#!/bin/sh\n"
                "if [ \"$1\" = --version ]; then echo 'ARRI Image SDK Version 9.1.1 / ARRI MXF Library Version 4.4.16.0'; exit 0; fi\n"
                "case \"$1\" in *broken*) echo 'arri-probe: injected decode failure' >&2; exit 1;; esac\n"
                "[ \"$2\" = - ] || cp %r \"$2\"\n"
                "echo '{\"container\": \"mxf\", \"codec\": \"ARRIRAW\", \"resolution\": {\"width\": 3072, \"height\": 3072}, "
                "\"fps\": 24, \"frames\": 4, \"duration_s\": 0.1666, \"start_timecode\": \"10:10:36:01\", "
                "\"thumbnail\": null, \"sdk\": {\"image_sdk\": \"9.1.1\"}}'\n" % jpeg_src)
    os.chmod(fake, 0o755)
    clip = os.path.join(base, "clip88.mxf")
    open(clip, "wb").write(os.urandom(256))
    broken = os.path.join(base, "broken88.mxf")
    open(broken, "wb").write(os.urandom(256))
    real_probe_path, real_art = media.ARRI_PROBE, media.probe_art
    art_calls = []
    try:
        media.ARRI_PROBE = fake
        def _art(path, fallback_info=None, want_thumbnail=True):
            art_calls.append(path)
            return None, "injected Reference Tool failure"
        media.probe_art = _art
        entry, err = media.probe_arri(clip, want_thumbnail=True)
        check("SDK helper answers first: metadata parsed and thumbnail attached",
              err is None and entry["probe"]["video"]["width"] == 3072
              and entry["probe"]["video"]["fps"] == 24.0
              and entry["probe"]["timecode"] == "10:10:36:01"
              and entry["probe"]["container"] == "arriraw"
              and len(entry["thumbs"]) == 1 and not art_calls, str((entry, err)))
        entry2, err2 = media.probe_arri(clip, want_thumbnail=False)
        check("metadata-only mode skips the thumbnail and still parses",
              err2 is None and entry2["thumbs"] == [] and entry2["probe"]["arri"]["codec"] == "ARRIRAW",
              str((entry2, err2)))
        entry3, err3 = media.probe_arri(broken, want_thumbnail=True)
        check("helper failure falls back to the Reference Tool and reports both reasons",
              entry3 is None and art_calls == [broken]
              and "injected Reference Tool failure" in err3 and "injected decode failure" in err3,
              str((entry3, err3)))
        media.ARRI_PROBE = os.path.join(base, "missing-arri-probe")
        entry4, err4 = media.probe_arri(clip, want_thumbnail=True)
        check("a missing helper is reported and never blocks the fallback",
              entry4 is None and "not built" in err4, str(err4))
    finally:
        media.ARRI_PROBE, media.probe_art = real_probe_path, real_art
    check("the fake helper never counted as a copy verdict input",
          not hasattr(media, "safe_to_wipe"))


def scenario_source_reread_after_drain(base):
    """[85b] A source change after copy and destination verify must fail the
    final source read, even when size and mtime are unchanged, when that read
    runs at the end of the job. With the read overlapped onto the copy
    (Joshua, 2026-11-17, matching OffShoot's Source mode) a rewrite after a
    file's second read that restores its size and mtime is an accepted gap;
    this check pins the end-of-job pass that still runs on spinning sources."""
    from dumptruck import engine
    print("[85b] late source change remains visible to the final re-read")
    src = os.path.join(base, "CARD85B")
    make_card(src, {"A.braw": 4096})
    source_file = os.path.join(src, "A.braw")
    original_mtime = os.stat(source_file).st_mtime_ns
    real_cold, real_stores = engine._cold_hash, engine.macio.physical_stores
    worker_read = threading.Event()

    def observed_cold(*a, **k):
        digest = real_cold(*a, **k)
        if type(threading.current_thread()).__name__ == "_SourceRereadWorker":
            worker_read.set()
        return digest

    def change_after_drain(evt):
        if evt.get("event") == "finalizing" and hasattr(engine, "_SourceRereadWorker"):
            worker_read.wait(timeout=5)
        if evt.get("event") == "source_reread_started":
            with open(source_file, "r+b") as f:
                f.seek(0)
                f.write(b"changed after the early read")
            os.utime(source_file, ns=(original_mtime, original_mtime))

    try:
        engine.macio.physical_stores = lambda p: frozenset({"disk85b"})
        engine._cold_hash = observed_cold
        os.environ["DUMPTRUCK_OVERLAP_REREAD"] = "0"
        d = os.path.join(base, "D85B_LATE"); os.makedirs(d)
        res = engine.offload(src, [d], label="CARD85B", event=change_after_drain)
        os.environ.pop("DUMPTRUCK_OVERLAP_REREAD", None)
        check("late same-size source change fails the second read",
              res.source_reread_ok is False and not res.fully_verified
              and any("A.braw: SOURCE INCONSISTENT" in e for e in res.errors),
              f"worker_read={worker_read.is_set()} errors={res.errors[:3]}")
    finally:
        os.environ.pop("DUMPTRUCK_OVERLAP_REREAD", None)
        engine._cold_hash, engine.macio.physical_stores = real_cold, real_stores

    # A failing event sink after the verify drain must not return while the
    # source worker still holds its descriptor and reads the card.
    src2 = os.path.join(base, "CARD85B_EXIT")
    make_card(src2, {"B.braw": 4096})
    d2 = os.path.join(base, "D85B_EXIT"); os.makedirs(d2)
    worker_entered = threading.Event()

    def slow_worker_cold(*a, **k):
        if type(threading.current_thread()).__name__ == "_SourceRereadWorker":
            worker_entered.set()
            time.sleep(0.5)
        return real_cold(*a, **k)

    def dying_sink(evt):
        if evt.get("event") == "finalizing":
            if hasattr(engine, "_SourceRereadWorker"):
                worker_entered.wait(timeout=5)
            raise RuntimeError("event sink failed after drain")

    try:
        engine.macio.physical_stores = lambda p: frozenset({"disk85b"})
        engine._cold_hash = slow_worker_cold
        try:
            engine.offload(src2, [d2], label="CARD85B_EXIT", event=dying_sink)
        except RuntimeError as e:
            raised = "event sink failed after drain" in str(e)
        else:
            raised = False
        live = [t for t in threading.enumerate()
                if type(t).__name__ == "_SourceRereadWorker"]
        check("post-drain exception joins the source reader before returning",
              raised and not live, f"raised={raised} live={live}")
        for t in live:
            t.join(timeout=5)
    finally:
        engine._cold_hash, engine.macio.physical_stores = real_cold, real_stores


def scenario_verify_heartbeat(base):
    """[85c] Destination read-back emits verify_progress heartbeats. Source
    reads pause while the last copies are read back, and a GUI counting only
    source bytes called that healthy wait an I/O stall."""
    from dumptruck import engine
    print("[85c] destination verify emits a heartbeat that can never fail it")
    real_cold = engine._cold_hash

    def slow_verify_cold(*a, **k):
        # Hold each destination read-back past the 1s heartbeat interval.
        if (type(threading.current_thread()).__name__ == "_VerifyCommitWorker"
                and k.get("progress") is not None):
            time.sleep(1.1)
        return real_cold(*a, **k)

    src = os.path.join(base, "CARD85C")
    make_card(src, {"A.braw": 4096})
    d = os.path.join(base, "D85C"); os.makedirs(d)
    events = []
    try:
        engine._cold_hash = slow_verify_cold
        res = engine.offload(src, [d], label="CARD85C", event=events.append)
    finally:
        engine._cold_hash = real_cold
    beats = [e for e in events if e.get("event") == "verify_progress"]
    check("verify read-back emits verify_progress naming file and destination",
          res.fully_verified and bool(beats)
          and all(b.get("path") == "A.braw" and b.get("destination")
                  and b.get("done", 0) > 0 and b.get("size") == 4096 for b in beats),
          f"beats={beats[:2]} errors={res.errors[:2]}")

    # A drive's last read always reports, even inside the one-second
    # throttle, so a drive done before the other never looks short of the
    # end in the app.
    src3 = os.path.join(base, "CARD85C2")
    make_card(src3, {"A.braw": 4096, "B.braw": 8192})
    d3a = os.path.join(base, "D85C2A"); os.makedirs(d3a)
    d3b = os.path.join(base, "D85C2B"); os.makedirs(d3b)
    ends = []
    res3 = engine.offload(src3, [d3a, d3b], label="CARD85C2", event=ends.append)
    finals = {(e["path"], e["destination"]) for e in ends
              if e.get("event") == "verify_progress" and e.get("done") == e.get("size")}
    check("every file's read-back reports its end on every drive",
          res3.fully_verified and len(finals) == 4, f"finals={sorted(finals)}")

    src2 = os.path.join(base, "CARD85D")
    make_card(src2, {"B.braw": 4096})
    d2 = os.path.join(base, "D85D"); os.makedirs(d2)

    def broken_on_beat(evt):
        if evt.get("event") == "verify_progress":
            raise BrokenPipeError(32, "event sink went away")

    try:
        engine._cold_hash = slow_verify_cold
        res2 = engine.offload(src2, [d2], label="CARD85D", event=broken_on_beat)
    finally:
        engine._cold_hash = real_cold
    check("a failing heartbeat sink never fails the verify",
          res2.fully_verified and not res2.errors, f"errors={res2.errors[:2]}")


def scenario_file_done_identity(base):
    """[85e] file_done carries each verified copy's post-commit stat
    identity, so the app can arm its watcher without a third full read. It
    must describe the committed file exactly, and only verified copies."""
    from dumptruck import engine
    print("[85e] file_done carries the committed copy's identity")
    src = os.path.join(base, "CARD_ID1")
    make_card(src, {"A.braw": 8192, "SUB/B.braw": 4096})
    d1 = os.path.join(base, "D_ID1A"); os.makedirs(d1)
    d2 = os.path.join(base, "D_ID1B"); os.makedirs(d2)
    events = []
    res = engine.offload(src, [d1, d2], label="CARD_ID1", event=events.append)
    done = [e for e in events if e.get("event") == "file_done"]
    ok = res.fully_verified and len(done) == 2
    detail = f"fully_verified={res.fully_verified} done={len(done)} errors={res.errors[:2]}"
    for e in done:
        ident = e.get("identity") or {}
        if set(ident) != {cr for cr, s in e["status"].items() if s == "verified"} or len(ident) != 2:
            ok = False; detail = f"roots {sorted(ident)} vs {e['status']}"
        for cr, i in ident.items():
            st = os.stat(os.path.join(cr, e["path"]), follow_symlinks=False)
            want = {"dev": st.st_dev & 0xFFFFFFFF, "ino": st.st_ino, "size": st.st_size,
                    "mtime_ns": st.st_mtime_ns, "ctime_ns": st.st_ctime_ns}
            if i != want:
                ok = False; detail = f"{e['path']} at {cr}: {i} != {want}"
    check("file_done identity matches each committed verified copy", ok, detail)

    # A same-size rewrite after the readback must never earn an identity the
    # app would accept without hashing (Sol review, 2026-11-17).
    from dumptruck import macio

    def _rewrite(name, dir_fd):
        fd = os.open(name, os.O_RDWR, dir_fd=dir_fd)
        try:
            os.pwrite(fd, bytes([os.pread(fd, 1, 0)[0] ^ 0xff]), 0)
        finally:
            os.close(fd)

    real_commit = engine._commit_noreplace
    real_flush = macio.flush_to_media

    def commit_after_rewrite(dir_fd, tmp_name, final_name):
        _rewrite(tmp_name, dir_fd)
        return real_commit(dir_fd, tmp_name, final_name)

    flushed = {}

    def flush_after_rewrite(fd, *a, **k):
        import stat as _st
        if not _st.S_ISDIR(os.fstat(fd).st_mode):
            return real_flush(fd, *a, **k)
        for name in os.listdir(fd):
            if name.endswith(".braw") and name not in flushed:
                flushed[name] = True
                _rewrite(name, fd)
        return real_flush(fd, *a, **k)

    for label, patch in (("before the commit", ("commit", commit_after_rewrite)),
                         ("during the flush", ("flush", flush_after_rewrite))):
        tag = "CARD_ID3" if patch[0] == "commit" else "CARD_ID4"
        src3 = os.path.join(base, tag)
        make_card(src3, {"D.braw": 4096})
        d4 = os.path.join(base, "D_" + tag); os.makedirs(d4)
        events3 = []
        try:
            if patch[0] == "commit":
                engine._commit_noreplace = patch[1]
            else:
                macio.flush_to_media = patch[1]
            # The name is checked before file_done. A change during the
            # later flush is caught by comparing the pre-flush identity
            # when sealing. Copy the event as the CLI would stream it.
            result3 = engine.offload(src3, [d4], label=tag,
                                     event=lambda e: events3.append(json.loads(json.dumps(e))))
        finally:
            engine._commit_noreplace = real_commit
            macio.flush_to_media = real_flush
        stale = []
        done3 = [e for e in events3 if e.get("event") == "file_done"]
        outcome = "failed" if patch[0] == "commit" else "verified"
        check(f"a rewrite {label} fails the job and never authorizes clearing",
              len(done3) == 1 and list(done3[0]["status"].values()) == [outcome]
              and not result3.ok and not result3.fully_verified
              and not result3.attestation()["safe_to_wipe_source"]
              and list(result3.files[0].dest_status.values()) == ["failed"], str(done3))
        for e in events3:
            if e.get("event") != "file_done":
                continue
            for cr, i in (e.get("identity") or {}).items():
                st = os.stat(os.path.join(cr, e["path"]), follow_symlinks=False)
                now = {"dev": st.st_dev & 0xFFFFFFFF, "ino": st.st_ino, "size": st.st_size,
                       "mtime_ns": st.st_mtime_ns, "ctime_ns": st.st_ctime_ns}
                if i == now:
                    stale.append((e["path"], cr))
        check(f"a rewrite {label} leaves no identity matching the changed copy",
              not stale, str(stale))

    src2 = os.path.join(base, "CARD_ID2")
    make_card(src2, {"C.braw": 4096})
    d3 = os.path.join(base, "D_ID2"); os.makedirs(d3)
    events2 = []
    engine.offload(src2, [d3], label="CARD_ID2", verify_mode="fast", event=events2.append)
    done2 = [e for e in events2 if e.get("event") == "file_done"]
    check("a size-only copy carries no identity",
          done2 and all("identity" not in e for e in done2), str(done2[:1]))


def scenario_overlapped_source_reread(base):
    """[85g] The second source read overlaps the copy: every hashed file is
    re-read from the card by the background worker, the end-of-job pass has
    nothing left (no source_reread_started), and a bad second read is still
    caught as SOURCE INCONSISTENT. With overlap off the old end pass runs."""
    from dumptruck import engine
    print("[85g] the second source read overlaps the copy")
    real_cold = engine._cold_hash
    saved = os.environ.get("DUMPTRUCK_OVERLAP_REREAD")
    worker_reads = []

    def counting_cold(*a, **k):
        if type(threading.current_thread()).__name__ == "_SourceRereadWorker":
            worker_reads.append(a[0])
        return real_cold(*a, **k)

    try:
        os.environ["DUMPTRUCK_OVERLAP_REREAD"] = "1"
        engine._cold_hash = counting_cold
        src = os.path.join(base, "CARD_OV1")
        make_card(src, {"A.braw": 8192, "B.braw": 4096, "SUB/C.braw": 2048})
        d1 = os.path.join(base, "D_OV1A"); os.makedirs(d1)
        ev1 = []
        res = engine.offload(src, [d1], label="CARD_OV1", event=ev1.append)
        started = [e for e in ev1 if e.get("event") == "source_reread_started"]
        check("overlapped: every hashed file is re-read by the worker during the copy",
              sorted(worker_reads) == ["A.braw", "B.braw", "C.braw"], str(worker_reads))
        check("overlapped: the end pass has nothing left and the re-read still counts",
              not started and res.source_reread_ok is True and res.fully_verified,
              f"started={started} ok={res.source_reread_ok} errors={res.errors[:2]}")

        def bad_second_read(*a, **k):
            got = real_cold(*a, **k)
            if (type(threading.current_thread()).__name__ == "_SourceRereadWorker"
                    and a[0] == "B.braw"):
                return "0" * 16
            return got

        engine._cold_hash = bad_second_read
        src2 = os.path.join(base, "CARD_OV2")
        make_card(src2, {"A.braw": 4096, "B.braw": 4096})
        d2 = os.path.join(base, "D_OV2"); os.makedirs(d2)
        ev2 = []
        res2 = engine.offload(src2, [d2], label="CARD_OV2", event=ev2.append)
        check("overlapped: a bad second read is caught as SOURCE INCONSISTENT",
              res2.source_reread_ok is False
              and any("B.braw: SOURCE INCONSISTENT" in e for e in res2.errors)
              and any(e.get("event") == "source_inconsistent" for e in ev2),
              str(res2.errors[:2]))

        # K214: a destination error must not throw away a mismatch the
        # overlapped worker already found. SUB/ is read-only on one drive.
        for bad214 in (True, False):
            engine._cold_hash = bad_second_read if bad214 else real_cold
            tag214 = "CARD_OV214" + ("BAD" if bad214 else "OK")
            src214 = os.path.join(base, tag214)
            make_card(src214, {"B.braw": 4096, "SUB/C.braw": 4096})
            d214a = os.path.join(base, "D_" + tag214 + "A"); os.makedirs(d214a)
            d214b = os.path.join(base, "D_" + tag214 + "B")
            locked214 = os.path.join(d214b, tag214, "SUB")
            os.makedirs(locked214)
            os.chmod(locked214, 0o555)
            ev214 = []
            try:
                res214 = engine.offload(src214, [d214a, d214b], label=tag214,
                                        event=ev214.append)
            finally:
                os.chmod(locked214, 0o755)
            inconsistent214 = any("B.braw: SOURCE INCONSISTENT" in e for e in res214.errors)
            if bad214:
                check("overlapped: a mismatch is still reported beside a drive error",
                      not res214.ok and inconsistent214
                      and res214.source_reread_ok is False
                      and any(e.get("event") == "source_inconsistent" for e in ev214),
                      str(res214.errors[:3]))
            else:
                check("overlapped: matching reads beside a drive error claim nothing",
                      not res214.ok and not inconsistent214
                      and res214.source_reread_ok is None,
                      f"{res214.source_reread_ok} {res214.errors[:3]}")
        engine._cold_hash = bad_second_read

        # A card slower than the drives leaves re-reads after the last verify:
        # the wait must show as the re-read phase with progress, never as
        # silence the app reads as a stalled drive (Codex review, PR 39).
        def slow_second_read(*a, **k):
            if type(threading.current_thread()).__name__ == "_SourceRereadWorker":
                time.sleep(1.5)
            return real_cold(*a, **k)

        engine._cold_hash = slow_second_read
        src5 = os.path.join(base, "CARD_OV5")
        make_card(src5, {"A.braw": 4096, "B.braw": 4096})
        d5 = os.path.join(base, "D_OV5"); os.makedirs(d5)
        ev5 = []
        res5 = engine.offload(src5, [d5], label="CARD_OV5", event=ev5.append)
        names5 = [e.get("event") for e in ev5]
        prog5 = [e for e in ev5 if e.get("event") == "source_reread_progress"]
        check("overlapped: a lagging second read reports the re-read phase before finalizing",
              "source_reread_started" in names5 and "finalizing" in names5
              and names5.index("source_reread_started") < names5.index("finalizing")
              and prog5 and prog5[-1]["done"] == prog5[-1]["total"] > 0
              and res5.source_reread_ok is True,
              f"events={[n for n in names5 if 'reread' in n or n == 'finalizing']} "
              f"last={prog5[-1:] } ok={res5.source_reread_ok}")

        # A sink that raises a BaseException during that drain must still
        # leave no worker reading the card after offload() returns (Sol
        # review, PR 39).
        class _Cancelled(BaseException):
            pass

        def cancel_on_drain(evt):
            if evt.get("event") == "source_reread_started":
                raise _Cancelled()

        src6 = os.path.join(base, "CARD_OV6")
        make_card(src6, {"A.braw": 4096, "B.braw": 4096})
        d6 = os.path.join(base, "D_OV6"); os.makedirs(d6)
        try:
            engine.offload(src6, [d6], label="CARD_OV6", event=cancel_on_drain)
            raised6 = False
        except _Cancelled:
            raised6 = True
        live6 = [t for t in threading.enumerate()
                 if type(t).__name__ == "_SourceRereadWorker" and t.is_alive()]
        check("overlapped: a BaseException during the drain still joins the worker",
              raised6 and not live6, f"raised={raised6} live={live6}")
        for t in live6:
            t.join(timeout=10)

        # Ctrl-C while the job waits on a slow card re-read cancels the
        # remaining reads promptly instead of waiting them out (Codex
        # review, PR 39); the worker is still joined before return.
        import signal as _signal
        src7 = os.path.join(base, "CARD_OV7")
        make_card(src7, {f"F{i}.braw": 4096 for i in range(6)})
        d7 = os.path.join(base, "D_OV7"); os.makedirs(d7)
        sent7 = {}

        def interrupt_on_drain(evt):
            if evt.get("event") == "source_reread_started" and "t" not in sent7:
                sent7["t"] = time.monotonic()
                os.kill(os.getpid(), _signal.SIGINT)

        try:
            engine.offload(src7, [d7], label="CARD_OV7", event=interrupt_on_drain)
            raised7 = False
        except KeyboardInterrupt:
            raised7 = True
        waited7 = time.monotonic() - sent7.get("t", time.monotonic())
        live7 = [t for t in threading.enumerate()
                 if type(t).__name__ == "_SourceRereadWorker" and t.is_alive()]
        check("overlapped: Ctrl-C during the re-read wait cancels it promptly",
              raised7 and "t" in sent7 and waited7 < 4.0 and not live7,
              f"raised={raised7} waited={waited7:.1f}s live={live7}")
        for t in live7:
            t.join(timeout=15)

        engine._cold_hash = real_cold
        # Overlap took the re-read off the end, not the end-of-job identity
        # checks: a source swapped for its own copy after the drain still
        # voids the proof.
        src4, d4 = os.path.join(base, "CARD_OV4"), os.path.join(base, "D_OV4")
        os.makedirs(d4)
        make_card(src4, {"A.braw": 4096})
        swapped4 = {"done": False}

        def swap_at_finalizing(evt):
            if evt.get("event") == "finalizing" and not swapped4["done"]:
                swapped4["done"] = True
                os.rename(src4, src4 + ".real")
                os.symlink(os.path.join(d4, "CARD_OV4"), src4)

        res4 = engine.offload(src4, [d4], label="CARD_OV4", event=swap_at_finalizing)
        try:
            check("overlapped: a source swapped after the drain still fails the job",
                  swapped4["done"] and not res4.ok
                  and any("source changed" in e for e in res4.errors)
                  and not res4.attestation()["safe_to_wipe_source"],
                  str(res4.errors)[:300])
        finally:
            os.remove(src4)
            os.rename(src4 + ".real", src4)

        os.environ["DUMPTRUCK_OVERLAP_REREAD"] = "0"
        src3 = os.path.join(base, "CARD_OV3")
        make_card(src3, {"A.braw": 4096})
        d3 = os.path.join(base, "D_OV3"); os.makedirs(d3)
        ev3 = []
        res3 = engine.offload(src3, [d3], label="CARD_OV3", event=ev3.append)
        check("overlap off: the end-of-job pass runs as before",
              any(e.get("event") == "source_reread_started" for e in ev3)
              and res3.source_reread_ok is True, str(res3.errors[:2]))
    finally:
        engine._cold_hash = real_cold
        if saved is None:
            os.environ.pop("DUMPTRUCK_OVERLAP_REREAD", None)
        else:
            os.environ["DUMPTRUCK_OVERLAP_REREAD"] = saved


def scenario_source_watcher_junk_matches_engine():
    """[85e] The app's source watcher ignores exactly the engine's junk. A
    name the engine copies must never be ignorable by the watcher, and a
    name the engine skips should not fail an offload when Finder writes it
    (Joshua, 2026-09-28)."""
    from dumptruck import ignore
    print("[85e] source watcher junk list matches the engine's ignore list")
    swift = open(os.path.join(HERE, "DumptruckApp", "Sources", "Dumptruck",
                              "SourceMutationMonitor.swift"), encoding="utf-8").read()
    block = re.search(r"engineJunkNames: Set<String> = \[(.*?)\]", swift, re.S)
    names = set(re.findall(r'"([^"]+)"', block.group(1))) if block else set()
    check("watcher junk names equal the engine's IGNORE_NAMES",
          names == set(ignore.IGNORE_NAMES),
          f"only app={sorted(names - set(ignore.IGNORE_NAMES))} "
          f"only engine={sorted(set(ignore.IGNORE_NAMES) - names)}")
    mirrored = {"._*": 'hasPrefix("._")', ".dumptruck-*": 'hasPrefix(".dumptruck-")',
                "*.dumptruck-partial-*": 'contains(".dumptruck-partial-")',
                ".DocumentRevisions-V100*": 'hasPrefix(".DocumentRevisions-V100")',
                ".Spotlight-V100*": 'hasPrefix(".Spotlight-V100")',
                ".MobileBackups*": 'hasPrefix(".MobileBackups")'}
    check("every engine ignore pattern has a watcher counterpart",
          set(ignore.IGNORE_PATTERNS) == set(mirrored)
          and all(test in swift for test in mirrored.values()),
          f"patterns={ignore.IGNORE_PATTERNS}")


def scenario_final_verify_lifecycle(base):
    print("[90] final review: overlap and resource ownership on exceptional exits")
    real_classify = engine._device_is_solid_state
    try:
        engine._device_is_solid_state = lambda _: None
        governor = engine._VerifyAdmissionGovernor(["root"], {"root": frozenset({"disk"})})
        with governor.writes(["root"]):
            entered = threading.Event()
            def verify_unknown():
                with governor.verify("root"):
                    entered.set()
            thread = threading.Thread(target=verify_unknown)
            thread.start()
            concurrent = entered.wait(1)
        thread.join()
        check("unknown media preserve main's concurrent verify admission", concurrent)
    finally:
        engine._device_is_solid_state = real_classify

    first_lock = threading.Lock()
    def interrupted_acquire():
        raise KeyboardInterrupt()
    governor._locks_by_store = {
        "one": first_lock,
        "two": SimpleNamespace(acquire=interrupted_acquire),
    }
    try:
        with governor._admit(["one", "two"]):
            raise AssertionError("interrupted admission succeeded")
    except KeyboardInterrupt:
        pass
    released = first_lock.acquire(blocking=False)
    check("interrupted multi-store admission releases earlier locks", released)
    if released:
        first_lock.release()

    code = r'''
import contextlib
import fcntl
import inspect
import os
import queue
import signal
import sys
import threading
import time
from dumptruck import engine

base, fault, early_failure = sys.argv[1:]
src = os.path.join(base, 'src')
destinations = [os.path.join(base, name) for name in ('one', 'two')]
for path in [src, *destinations]:
    os.makedirs(path)
with open(os.path.join(src, 'A.mov'), 'wb') as f:
    f.write(b'a' * 4096)
workers, leaves, releases = [], set(), []
fault_hits, unlock_checks, ownership_errors, owner_closes = [], [], [], []
submitted_owners = {}
job_locks = set()
original_init = engine._VerifyCommitWorker.__init__
original_copy = engine._copy_one
original_process = engine._VerifyCommitWorker._process
original_finish = engine._VerifyCommitWorker.finish
original_flock = fcntl.flock
original_start = threading.Thread.start
original_put = queue.Queue.put
original_submit = engine._VerifyCommitWorker.submit
original_run = engine._VerifyCommitWorker.run
original_open, original_close = os.open, os.close
original_remove = os.remove
original_writes = engine._VerifyAdmissionGovernor.writes
started = []
drain_release = threading.Event()
submission_release = threading.Event()
target_copy = False
double_interrupts = ('writer_cleanup_interrupt', 'reader_cleanup_interrupt',
                     'camera_writer_cleanup_interrupt', 'camera_cleanup_interrupt')
copy_lines, copy_start = inspect.getsourcelines(original_copy)
return_boundary = copy_start + next(i for i, line in enumerate(copy_lines)
                                   if line.lstrip().startswith('hashes = None if source_error'))

def init(self, *args, **kwargs):
    original_init(self, *args, **kwargs)
    workers.append(self)
def copy(*args, **kwargs):
    global target_copy
    target_copy = bool(kwargs.get('src_rel')) == fault.startswith('camera_')
    previous_trace = sys.gettrace()
    def interrupt_return(frame, event, arg):
        if frame.f_code is original_copy.__code__ and event == 'line' and frame.f_lineno == return_boundary:
            sys.settrace(previous_trace)
            fault_hits.append(fault)
            os.kill(os.getpid(), signal.SIGINT)
        return interrupt_return
    if target_copy and fault in ('copy_return_interrupt', 'camera_copy_return_interrupt',
                                 'camera_cleanup_interrupt'):
        sys.settrace(interrupt_return)
    try:
        result = original_copy(*args, **kwargs)
    finally:
        sys.settrace(previous_trace)
        target_copy = False
    leaves.update(fd for err, tmp, fd in result[1].values() if fd is not None)
    return result
@contextlib.contextmanager
def writes(self, roots):
    with original_writes(self, roots):
        yield
    if fault in ('admission_exit_interrupt', 'reader_cleanup_interrupt'):
        fault_hits.append(fault)
        os.kill(os.getpid(), signal.SIGINT)
def process(self, task):
    if fault == 'submit_interrupt':
        assert submission_release.wait(5), 'submission worker was not released'
    if fault == 'drain_interrupt':
        time.sleep(0.3)
    original_process(self, task)
def start(self):
    selected = ((fault == 'verify_start' and isinstance(self, engine._VerifyCommitWorker))
                or (fault == 'writer_start' and isinstance(self, engine._DestWriter)))
    if selected:
        if started:
            fault_hits.append(fault)
            raise RuntimeError('injected thread start failure')
        started.append(self)
    original_start(self)
def put(self, item, *args, **kwargs):
    if fault in ('writer_drain_interrupt', 'writer_cleanup_interrupt',
                 'camera_writer_cleanup_interrupt') and target_copy and isinstance(item, engine._Commit) and not releases:
        releases.append(True)
        fault_hits.append(fault)
        os.kill(os.getpid(), signal.SIGINT)
    return original_put(self, item, *args, **kwargs)
def submit(self, task):
    original_submit(self, task)
    if fault in ('wait_exception', 'wait_interrupt'):
        def fail_wait(timeout=None):
            fault_hits.append(fault)
            if fault == 'wait_interrupt':
                raise KeyboardInterrupt()
            raise RuntimeError('injected boundary wait failure')
        task['pending']['done'].wait = fail_wait
    if fault == 'submit_interrupt' and not releases:
        submitted_owners[task['leaf_fd']] = self
        releases.append(True)
        fault_hits.append(fault)
        os.kill(os.getpid(), signal.SIGINT)
def finish(self):
    if fault == 'submit_interrupt':
        submission_release.set()
    if fault == 'full_drain' and not releases:
        assert self.q.full(), 'drain did not exercise a full queue'
        releases.append(True)
        fault_hits.append(fault)
        threading.Timer(0.2, drain_release.set).start()
    if fault == 'drain_interrupt' and not releases:
        releases.append(True)
        fault_hits.append(fault)
        os.kill(os.getpid(), signal.SIGINT)
    original_finish(self)
def run(self):
    if fault == 'worker_death':
        while not self.q.full():
            time.sleep(0.005)
        fault_hits.append(fault)
        return
    if fault == 'full_drain':
        assert drain_release.wait(5), 'drain failed to release worker'
    original_run(self)
def open_fd(path, *args, **kwargs):
    fd = original_open(path, *args, **kwargs)
    if path == '.dumptruck-job.lock':
        job_locks.add(fd)
    if '.dumptruck-partial-' in os.fsdecode(path):
        leaves.add(kwargs['dir_fd'])
    return fd
def close_fd(fd):
    owner = submitted_owners.pop(fd, None)
    if owner is not None:
        owner_closes.append(fd)
        if threading.current_thread() is not owner:
            ownership_errors.append('submitted leaf closed outside its verify worker')
    original_close(fd)
    leaves.discard(fd)
    job_locks.discard(fd)
def remove(path, *args, **kwargs):
    if fault in double_interrupts and fault_hits == [fault] \
            and threading.current_thread() is threading.main_thread() \
            and '.dumptruck-partial-' in os.fsdecode(path):
        fault_hits.append('cleanup_sigint')
        os.kill(os.getpid(), signal.SIGINT)
    return original_remove(path, *args, **kwargs)
def flock(fd, operation):
    if operation == fcntl.LOCK_UN and fd in job_locks:
        unlock_checks.append(fd)
        # Record at the actual ownership boundary, before any delayed worker
        # could hide an early unlock by finishing after offload returns.
        assert all(not w.is_alive() for w in workers), 'worker alive at job unlock'
        assert not any(isinstance(w, engine._DestWriter) for w in threading.enumerate()), 'writer alive at job unlock'
        assert not leaves, 'staged leaf fd open at job unlock'
        for dest in destinations:
            assert not any('.dumptruck-partial-' in name
                           for _, _, names in os.walk(dest) for name in names), 'staged temp at job unlock'
    return original_flock(fd, operation)
def event(evt):
    if fault == 'adjudication_sink' and evt['event'] == 'file_kept_both':
        fault_hits.append(fault)
        raise RuntimeError('injected adjudication sink failure')

engine._VerifyCommitWorker.__init__ = init
engine._VerifyCommitWorker._process = process
engine._VerifyCommitWorker.finish = finish
engine._VerifyCommitWorker.submit = submit
engine._VerifyCommitWorker.run = run
engine._VerifyCommitWorker.QUEUE_DEPTH = 1
engine._copy_one = copy
engine._VerifyAdmissionGovernor.writes = writes
threading.Thread.start = start
queue.Queue.put = put
fcntl.flock = flock
os.open, os.close = open_fd, close_fd
os.remove = remove
if fault.startswith('camera_'):
    os.makedirs(os.path.join(src, 'ascmhl'))
    with open(os.path.join(src, 'ascmhl', 'camera.mhl'), 'wb') as f:
        f.write(b'camera history fixture')
if fault == 'adjudication_sink':
    root = os.path.join(destinations[1], 'CARD')
    os.makedirs(root)
    with open(os.path.join(root, 'A.mov'), 'wb') as f:
        f.write(b'preserve me')
if early_failure == '1':
    def fail_early(*args, **kwargs):
        raise RuntimeError('unrelated early failure')
    engine.offload = fail_early
caught = None
try:
    result = engine.offload(src, destinations, label='CARD', source_reread=False, event=event)
except (KeyboardInterrupt, RuntimeError) as exc:
    caught = exc
assert fault_hits, 'intended fault did not fire'
if fault in double_interrupts:
    assert fault_hits == [fault, 'cleanup_sigint'], fault_hits
assert len(unlock_checks) == len(destinations), 'job unlock checks did not run'
assert not ownership_errors, ownership_errors
if fault == 'submit_interrupt':
    assert len(owner_closes) == 1 and not submitted_owners, 'submitted leaf ownership not observed'
if fault == 'full_drain':
    assert caught is None, repr(caught)
    assert result.ok, result.errors
elif fault == 'worker_death' and os.environ['DUMPTRUCK_VERIFY_PER_FILE'] == '0':
    assert caught is None, repr(caught)
    assert not result.ok and any('verify worker stopped' in e for e in result.errors), result.errors
else:
    expected = {
        'adjudication_sink': (RuntimeError, 'injected adjudication sink failure'),
        'verify_start': (RuntimeError, 'injected thread start failure'),
        'writer_start': (RuntimeError, 'injected thread start failure'),
        'wait_exception': (RuntimeError, 'injected boundary wait failure'),
        'worker_death': (RuntimeError, 'verify worker stopped while waiting for A.mov'),
    }.get(fault, (KeyboardInterrupt, ''))
    assert type(caught) is expected[0] and str(caught) == expected[1], (repr(caught), expected)
assert all(not w.is_alive() for w in workers), 'worker survived offload'
'''
    for fault in ("adjudication_sink", "drain_interrupt", "writer_drain_interrupt",
                  "verify_start", "writer_start", "submit_interrupt", "worker_death",
                  "wait_exception", "wait_interrupt", "full_drain", "admission_exit_interrupt",
                  "writer_cleanup_interrupt", "reader_cleanup_interrupt", "copy_return_interrupt",
                  "camera_writer_cleanup_interrupt", "camera_copy_return_interrupt", "camera_cleanup_interrupt"):
        for schedule in ("0", "1"):
            if fault.startswith("wait_") and schedule == "0":
                continue
            if fault == "full_drain" and schedule == "1":
                continue
            for early_failure in ("0", "1"):
                arena = os.path.join(base, "final-" + fault + schedule + early_failure)
                name = (f"{fault}, schedule={schedule}: " +
                        ("rejects unrelated early failure" if early_failure == "1"
                         else "resources released before flock"))
                try:
                    proc = subprocess.run(
                        [sys.executable, "-c", code, arena, fault, early_failure], cwd=HERE,
                        capture_output=True, text=True, timeout=10,
                        env=dict(os.environ, DUMPTRUCK_VERIFY_PER_FILE=schedule))
                    passed = (proc.returncode != 0 and 'intended fault did not fire' in proc.stderr
                              if early_failure == "1" else proc.returncode == 0)
                    check(name, passed, (proc.stdout + proc.stderr)[-1000:])
                except subprocess.TimeoutExpired:
                    check(name, False, "timed out")


def scenario_final_verify_topology():
    from unittest.mock import patch
    import plistlib
    print("[91] topology resolution and conservative schedule selection")
    mount = "/review-mount"
    cases = (
        ("APFS volume", {"APFSPhysicalStores": [{"APFSPhysicalStore": "disk4s2"}]},
         {"SolidState": True}, frozenset({"disk4"}), "per_file"),
        ("APFS multiple stores", {"APFSPhysicalStores": [
            {"APFSPhysicalStore": "disk4s2"}, {"APFSPhysicalStore": "disk5s2"}]},
         {"SolidState": True}, frozenset({"disk4", "disk5"}), "overlap"),
        # K009: an image whose backing drive is unknown earns no device.
        ("disk image", {"ParentWholeDisk": "disk9", "BusProtocol": "Disk Image"},
         {"VirtualOrPhysical": "Virtual"}, engine.macio.UNKNOWN_DEVICE, "overlap"),
        ("unknown device", {"Error": "not a disk"}, {}, engine.macio.UNKNOWN_DEVICE, "overlap"),
        ("unknown medium", {"ParentWholeDisk": "disk4"}, {}, frozenset({"disk4"}), "overlap"),
        ("rotational", {"ParentWholeDisk": "disk4"}, {"SolidState": False},
         frozenset({"disk4"}), "overlap"),
    )
    saved = os.environ.pop("DUMPTRUCK_VERIFY_PER_FILE", None)
    try:
        for name, info, medium, expected, schedule in cases:
            calls = []
            def diskutil(args, **kwargs):
                calls.append(args[-1])
                return SimpleNamespace(stdout=plistlib.dumps(info if args[-1] == mount else medium))
            with patch.object(engine.macio, "IS_MACOS", True), \
                    patch.object(engine.macio, "_device_cache", {}), \
                    patch("os.stat", return_value=SimpleNamespace(st_dev=123)), \
                    patch("os.path.realpath", side_effect=lambda path: path), \
                    patch("os.path.ismount", side_effect=lambda path: path == mount), \
                    patch("subprocess.run", side_effect=diskutil):
                roots = [mount + "/folder/one/CARD", mount + "/folder/two/CARD"]
                stores = {root: engine.macio.physical_stores(root) for root in roots}
                selected = engine._verify_schedule(roots, stores)
            check(f"{name}: folders resolve through mount, schedule={schedule}",
                  all(value == expected for value in stores.values())
                  and selected == schedule and calls.count(mount) == 1,
                  f"stores={stores} selected={selected} calls={calls}")
        # K009: a disk image resolves to the drive that holds its file, so
        # two images on one SSD (or an image plus that SSD) are one device.
        img, host = "/img-mount", "/host-mount"
        volumes = {
            img: {"APFSPhysicalStores": [{"APFSPhysicalStore": "disk9s1"}],
                  "BusProtocol": "Disk Image"},
            host: {"APFSPhysicalStores": [{"APFSPhysicalStore": "disk4s2"}],
                   "BusProtocol": "PCI-Express"},
            "/other-mount": {"ParentWholeDisk": "disk5", "BusProtocol": "USB"},
        }
        # A link on the host drive to an image kept on another drive.
        links = {host + "/imgs/link.sparseimage": "/other-mount/real.sparseimage"}
        def images_on(path):
            return {"images": [{"image-path": path, "system-entities": [
                {"dev-entry": "/dev/disk9"}, {"dev-entry": "/dev/disk9s1"},
                {"dev-entry": "/dev/disk10"}, {"dev-entry": "/dev/disk10s1"}]}]}
        image_cases = (
            ("image on a drive resolves to that drive", img,
             images_on(host + "/imgs/x.sparseimage"), frozenset({"disk4"})),
            ("image hdiutil cannot place is unknown", img, None,
             engine.macio.UNKNOWN_DEVICE),
            ("image not listed by hdiutil is unknown", img, {"images": []},
             engine.macio.UNKNOWN_DEVICE),
            ("image nested past the depth cap is unknown", img,
             images_on(img + "/inner.sparseimage"), engine.macio.UNKNOWN_DEVICE),
            ("plain drive needs no hdiutil call", host,
             images_on(host + "/imgs/x.sparseimage"), frozenset({"disk4"})),
            ("image whose file is gone is unknown", img,
             images_on(host + "/imgs/gone.sparseimage"), engine.macio.UNKNOWN_DEVICE),
            ("a link to an image counts as the drive holding the image", img,
             images_on(host + "/imgs/link.sparseimage"), frozenset({"disk5"})),
        )
        for name, target, hd, expected in image_cases:
            calls = []
            def tools(args, hd=hd, **kwargs):
                calls.append(args[0])
                if args[0] == "hdiutil":
                    if hd is None:
                        raise subprocess.CalledProcessError(1, args)
                    return SimpleNamespace(stdout=plistlib.dumps(hd))
                return SimpleNamespace(stdout=plistlib.dumps(volumes.get(args[-1], {})))
            with patch.object(engine.macio, "IS_MACOS", True), \
                    patch.object(engine.macio, "_device_cache", {}), \
                    patch("os.stat", return_value=SimpleNamespace(st_dev=123)), \
                    patch("os.path.realpath", side_effect=lambda path: links.get(path, path)), \
                    patch("os.path.exists", side_effect=lambda path: "gone" not in path), \
                    patch("os.path.ismount", side_effect=lambda path: path in volumes), \
                    patch("subprocess.run", side_effect=tools):
                got = engine.macio.physical_stores(target + "/CARD")
            ok = got == expected
            if target == host:
                ok = ok and "hdiutil" not in calls
            check(f"{name}", ok, f"got={got} calls={calls}")
        # K008: a pause that outlasts diskutil's deadline gets one more ask.
        for name, timeouts, expected in (
                ("a diskutil timeout is asked once more", 1, frozenset({"disk9"})),
                ("two diskutil timeouts stay unknown", 2, engine.macio.UNKNOWN_DEVICE)):
            calls = []
            def slow(args, timeouts=timeouts, **kwargs):
                calls.append(args)
                if len(calls) <= timeouts:
                    raise subprocess.TimeoutExpired(args, 15)
                return SimpleNamespace(stdout=plistlib.dumps(
                    {"DeviceIdentifier": "disk9s1", "ParentWholeDisk": "disk9",
                     "BusProtocol": "USB"}))
            with patch.object(engine.macio, "IS_MACOS", True), \
                    patch.object(engine.macio, "_device_cache", {}), \
                    patch("os.stat", return_value=SimpleNamespace(st_dev=123)), \
                    patch("os.path.realpath", side_effect=lambda path: path), \
                    patch("os.path.ismount", side_effect=lambda path: path == mount), \
                    patch("subprocess.run", side_effect=slow):
                got = engine.macio.physical_stores(mount + "/CARD")
            check(name, got == expected and len(calls) == 2, f"got={got} calls={len(calls)}")
    finally:
        if saved is not None:
            os.environ["DUMPTRUCK_VERIFY_PER_FILE"] = saved


def scenario_nested_destination_card_folders(base):
    """Two destinations on one drive may sit side by side; a card folder
    nested inside another destination's card folder is refused up front."""
    from dumptruck import engine
    print("[92] destinations on one drive: side by side ok, nested card folders refused")
    src = os.path.join(base, "CARD92")
    make_card(src, {"A.mov": 4096})
    drive = os.path.join(base, "D92")
    side_a, side_b = os.path.join(drive, "one"), os.path.join(drive, "two")
    os.makedirs(side_a), os.makedirs(side_b)
    from unittest.mock import patch
    # The card sits on its own disk: only the two folders share one.
    with patch.object(engine.macio, "physical_stores",
                      side_effect=lambda p: frozenset({"disk92"}) if os.sep + "D92" + os.sep in p
                      else frozenset({"disk92src"})):
        res = engine.offload(src, [side_a, side_b], label="CARD92")
    att = res.attestation()
    check("two verified folders on one device never authorize wiping",
          att["independently_verified_destinations"] == 2
          and att["distinct_physical_devices"] == 1
          and att["safe_to_wipe_source"] is False, str(att))
    check("two side-by-side folders on one drive both verify",
          res.fully_verified and all(
              os.path.isfile(os.path.join(d, "CARD92", "A.mov")) for d in (side_a, side_b)),
          str(res.errors)[:300])
    outer = os.path.join(drive, "outer")
    inner = os.path.join(outer, "CARD92")
    os.makedirs(inner)
    try:
        engine.offload(src, [outer, inner], label="CARD92", source_reread=False)
        refused, message = False, ""
    except RuntimeError as e:
        refused, message = True, str(e)
    check("a destination inside another destination's card folder is refused",
          refused and "nest one card folder inside another" in message, message)
    check("the refusal created no card folder", os.listdir(inner) == [], str(os.listdir(inner)))

    # APFS/HFS+ can resolve a different spelling to the same card folder.
    # Refuse aliases before creating a card directory or taking a job lock.
    for kind, card_label, folder_name in (
        ("case", "CARD92", "card92"),
        ("unicode", "CAFÉ92", "CAFE\u030192"),
    ):
        alias_outer = os.path.join(drive, kind)
        alias_inner = os.path.join(alias_outer, folder_name)
        os.makedirs(alias_inner)
        try:
            engine.offload(src, [alias_outer, alias_inner], label=card_label,
                           source_reread=False)
            refused = False
        except RuntimeError as e:
            refused = "nest one card folder inside another" in str(e)
        check(f"{kind}-aliased nested card folders are refused", refused)
        check(f"{kind}-alias refusal writes nothing", os.listdir(alias_inner) == [],
              str(os.listdir(alias_inner)))

    # Two roots that are one folder spelled two ways would put both lanes in
    # the same card folder; realpath keeps both spellings, so the guard must.
    same = os.path.join(drive, "Shoot")
    os.makedirs(same)
    other_spelling = os.path.join(drive, "shoot")
    if os.path.isdir(other_spelling):  # case-insensitive volume (the macOS default)
        try:
            engine.offload(src, [same, other_spelling], label="CARD92", source_reread=False)
            refused = False
        except RuntimeError as e:
            refused = "nest one card folder inside another" in str(e)
        check("one folder spelled two ways is refused as two destinations", refused)
        check("that refusal writes nothing", os.listdir(same) == [], str(os.listdir(same)))
    else:
        print("  NOTE  case-sensitive volume: same-folder spelling case not applicable")


def scenario_case_sensitive_destinations(base):
    """On a case-sensitive volume, Shoot and shoot are two real folders.
    Main accepted them as two destinations; the alias guard must too (Sol
    regression review, 2026-10-12). Unicode aliases stay refused there."""
    from dumptruck import engine
    print("[93] case-sensitive volume: case-distinct folders stay distinct")
    if os.environ.get("DUMPTRUCK_TEST_SKIP_DISK_IMAGE") == "1":
        print("  NOTE  case-sensitive volume skipped by test environment")
        return
    hdiutil = shutil.which("hdiutil")
    if not hdiutil:
        print("  NOTE  case-sensitive volume skipped (hdiutil unavailable)")
        return
    import plistlib
    image = os.path.join(base, "cs93.sparseimage")
    mountpoint = tempfile.mkdtemp(prefix="dumptruck-case-", dir="/private/tmp")
    attach_attempted = False
    try:
        subprocess.run([hdiutil, "create", "-size", "1g", "-type", "SPARSE",
                        "-fs", "Case-sensitive APFS", "-volname", f"DT93_{os.getpid()}",
                        "-quiet", image],
                       capture_output=True, text=True, timeout=60, check=True)
        attach_attempted = True
        subprocess.run([hdiutil, "attach", "-nobrowse", "-mountpoint", mountpoint, image],
                       capture_output=True, text=True, timeout=60, check=True)
        check("probe reports the image case-sensitive",
              engine._dest_is_case_sensitive(mountpoint))
        src = os.path.join(base, "CARD93")
        make_card(src, {"A.mov": 4096})
        upper, lower = os.path.join(mountpoint, "Shoot"), os.path.join(mountpoint, "shoot")
        os.makedirs(upper), os.makedirs(lower)
        res = engine.offload(src, [upper, lower], label="CARD93", source_reread=False)
        check("case-distinct folders on a case-sensitive volume both verify",
              res.fully_verified and all(
                  os.path.isfile(os.path.join(d, "CARD93", "A.mov")) for d in (upper, lower)),
              str(res.errors)[:300])
        # Per pair: a third destination on the (case-insensitive) scratch
        # volume must not fold the names on the case-sensitive image.
        ci_dest = os.path.join(base, "CI93")
        os.makedirs(ci_dest)
        upper2, lower2 = os.path.join(mountpoint, "Take2"), os.path.join(mountpoint, "take2")
        os.makedirs(upper2), os.makedirs(lower2)
        res2 = engine.offload(src, [upper2, lower2, ci_dest], label="CARD93",
                              source_reread=False)
        check("an unrelated case-insensitive destination leaves them distinct",
              res2.fully_verified and all(
                  os.path.isfile(os.path.join(d, "CARD93", "A.mov"))
                  for d in (upper2, lower2, ci_dest)),
              str(res2.errors)[:300])
        outer = os.path.join(mountpoint, "outer")
        alias_inner = os.path.join(outer, "CAFE\u030193")
        os.makedirs(alias_inner)
        try:
            engine.offload(src, [outer, alias_inner], label="CAF\u00c993",
                           source_reread=False)
            refused = False
        except RuntimeError as e:
            refused = "nest one card folder inside another" in str(e)
        check("a Unicode alias still nests on a case-sensitive volume", refused)
    finally:
        if attach_attempted:
            info = subprocess.run([hdiutil, "info", "-plist"], capture_output=True,
                                  check=True, timeout=30)
            for mounted in plistlib.loads(info.stdout).get("images", []):
                if os.path.realpath(mounted.get("image-path", "")) != os.path.realpath(image):
                    continue
                devices = [e["dev-entry"] for e in mounted.get("system-entities", [])
                           if e.get("dev-entry")]
                if devices:
                    subprocess.run([hdiutil, "detach", devices[0], "-force"],
                                   capture_output=True, text=True, timeout=60, check=True)
        if os.path.isdir(mountpoint):
            os.rmdir(mountpoint)


def _ctl_listener(path, replies):
    """A fake app on a Unix socket: answers one connection per entry in
    replies (bytes, or None to accept and never answer) and records what
    each client sent."""
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    srv.listen(4)
    seen = []

    def serve():
        for reply in replies:
            conn, _ = srv.accept()
            with conn:
                data = b""
                while not data.endswith(b"\n"):
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                if not data:
                    continue  # the client hung up without asking
                seen.append(json.loads(data))
                if reply is None:
                    time.sleep(1.5)
                else:
                    conn.sendall(reply)
        srv.close()

    threading.Thread(target=serve, daemon=True).start()
    return seen


def scenario_ctl_client(base):
    """[ctl] dumptruck-ctl checks who answers on the socket, and a socket
    error ends in exit 3 with a reason."""
    print("[ctl] dumptruck-ctl trusts only a listener run by the same user")
    import contextlib
    import io
    from dumptruck import ctl
    job = {"id": "deadbeef", "label": "A001", "verdictCurrent": False,
           "verdictLine": "VERIFIED · SAFE TO CLEAR"}
    retired = ctl.job_line(job)
    check("ctl hides a retired SAFE line even with an older app",
          "KEEP CARD" in retired and "SAFE TO CLEAR" not in retired, retired)
    checking = ctl.job_line(dict(job, liveClearanceNote="Checking copies. Keep the card."))
    check("ctl uses live clearance guidance while the app checks copies",
          "Checking copies" in checking and "SAFE TO CLEAR" not in checking, checking)
    media_warning = "1 empty clip. Check with the camera team before clearing the card."
    check("ctl shows the media warning even after a verified copy",
          media_warning in ctl.job_line(dict(job, verdictCurrent=True, mediaWarning=media_warning)))
    check("ctl retains current clearance", "SAFE TO CLEAR" in ctl.job_line(dict(job, verdictCurrent=True)))
    kept = {"id": "deadbeef", "label": "A001", "verdict": "verified", "verdictLine": "VERIFIED"}
    note = "Keep the card. Clearing it requires two independent backups."
    check("ctl says why a verified card must be kept", ctl.job_line(dict(kept, keepCardNote=note)).endswith(note))
    check("ctl says to keep a verified card with an older app", ctl.job_line(kept).endswith("VERIFIED  Keep the card."),
          ctl.job_line(kept))
    amber = ctl.job_line(dict(kept, verdict="verified_attention", verdictLine="VERIFIED · KEEP CARD"))
    check("ctl says keep the card once", amber.lower().count("keep") == 1, amber)
    starting = ctl.job_line(dict(kept, running=True, activity="Starting", progress=0, bytesDone=0, bytesTotal=0))
    check("ctl leaves out the counts before there are any", starting.endswith("Starting"), starting)
    work = os.path.join(base, "CTL")
    os.makedirs(work)
    cwd = os.getcwd()
    # Relative socket names: the arena path can be near the 103-byte limit.
    os.chdir(work)
    real_getuid = ctl.os.getuid

    def run(argv):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            code = ctl.main(argv)
        return code, err.getvalue()
    try:
        safe = (json.dumps({"ok": True, "job": {"id": "deadbeef", "label": "A001",
                                                "verdict": "safe_to_clear"}}) + "\n").encode()
        _ctl_listener("peer.sock", [safe, safe, safe])
        ctl.os.getuid = lambda: real_getuid() + 1
        try:
            ctl.request("peer.sock", {"command": "status"}, 5)
            refused = ""
        except ctl.Unreachable as exc:
            refused = str(exc)
        check("a listener run by another user is not trusted", "another user" in refused, refused)
        code, err = run(["--socket", "peer.sock", "status"])
        check("ctl exits 3 when another user answers", code == ctl.EXIT_UNREACHABLE, err)
        ctl.os.getuid = real_getuid
        reply = ctl.request("peer.sock", {"command": "job", "job": "A001"}, 5)
        check("a listener run by the same user is trusted", reply.get("ok") is True, str(reply))

        # start --wait pins the card and its destinations from the first reply.
        reading = (json.dumps({"ok": False, "retryable": True, "error": "Reading card…",
                               "bench": {"session": "S1", "destinations": ["/Volumes/D1"],
                                         "mirrorFolder": "Raws", "extraFolders": ["/Volumes/D1/X"]},
                               "pins": {"/Volumes/D1": "UUID:2"}})
                   + "\n").encode()
        started = (json.dumps({"ok": True, "message": "Started A001.", "jobs": []}) + "\n").encode()
        seen = _ctl_listener("start.sock", [reading, started])
        code, err = run(["--socket", "start.sock", "start", "--wait", "5"])
        retried = seen[1] if len(seen) > 1 else {}
        check("start --wait retries with the card and destinations it first saw",
              code == ctl.EXIT_OK and retried.get("expectSession") == "S1"
              and retried.get("expectDestinations") == ["/Volumes/D1"]
              and retried.get("expectMirrorFolder") == "Raws"
              and retried.get("expectPins") == {"/Volumes/D1": "UUID:2"}
              and retried.get("expectExtraFolders") == ["/Volumes/D1/X"], f"{code} {err} {seen}")

        # wait holds until the app has rechecked the copies.
        def reply(**state):
            return (json.dumps({"ok": True, "job": dict(kept, **state)}) + "\n").encode()

        def say(argv):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
                code = ctl.main(argv)
            return code, out.getvalue(), err.getvalue()
        safe_line = {"verdict": "safe_to_clear", "verdictLine": "VERIFIED · SAFE TO CLEAR", "verdictCurrent": True}
        pending = reply(**dict(safe_line, clearanceChecking=True, verdictCurrent=False))
        withdrawn = reply(verdict="verified_attention", verdictLine="VERIFIED · KEEP CARD", needsAttention=True,
                          verdictWithdrawn="a copy changed", clearanceChecking=False)
        abandoned = reply(**dict(safe_line, clearanceChecking=False, verdictCurrent=False, clearanceCheckAbandoned=True))
        for name, last, want in (("withdrawn", withdrawn, ctl.EXIT_REFUSED), ("abandoned", abandoned, ctl.EXIT_REFUSED),
                                 ("clear", reply(**dict(safe_line, clearanceChecking=False)), ctl.EXIT_OK)):
            seen = _ctl_listener(f"{name}.sock", [pending, pending, pending, last])
            code, out, err = say(["--socket", f"{name}.sock", "wait", "A001", "--interval", "0.2"])
            check(f"wait follows the copy check to its end ({name})",
                  code == want and len(seen) == 4 and out.count("Checking copies. Keep the card.") == 1, f"{code} {out} {err}")
        _ctl_listener("slow.sock", [pending] * 20)
        code, out, err = say(["--socket", "slow.sock", "--json", "wait", "A001", "--interval", "0.2", "--timeout", "0.3"])
        check("a wait that times out still prints JSON",
              code == ctl.EXIT_TIMEOUT and json.loads(out)["job"]["clearanceChecking"] is True
              and json.loads(out)["ok"] is False and json.loads(out)["error"] == err.strip()
              and "still checking copies" in err, f"{code} {out} {err}")

        # Old apps ignore the new flags. Never send them a scoped write or stop.
        for limits in (["clip-note", "A.mov", "--project", "Second", "--notes", "wrong"],
                       ["stop-task", "drive", "--id", "old"], ["rolls", "--pending-approvals"]):
            with patch.object(ctl, "request", return_value={"ok": False}) as ask:
                code, out, err = say(["--json", *limits])
                check(f"an old app never receives {limits}", code == ctl.EXIT_REFUSED and ask.call_count == 1
                      and ask.call_args.args[1] == {"command": "capabilities"}, str(ask.call_args_list))

        # A long interval cannot extend a short wait, even when replies are instant.
        with patch.object(ctl, "time") as clock, patch.object(ctl, "request") as ask:
            now = [0.0]
            clock.monotonic.side_effect = lambda: now[0]
            clock.sleep.side_effect = lambda seconds: now.__setitem__(0, now[0] + seconds)
            ask.return_value = json.loads(pending)
            code, out, err = say(["--json", "wait", "A001", "--interval", "120", "--timeout", "1"])
            check("a one-second deadline limits sleep and each request",
                  code == ctl.EXIT_TIMEOUT and now[0] == 1 and all(0 < call.args[2] <= 1 for call in ask.call_args_list)
                  and json.loads(out)["job"]["clearanceChecking"], f"{code} {now} {ask.call_args_list}")
            ask.reset_mock()
            ask.return_value = json.loads(reading)
            code, out, err = say(["--json", "start", "--wait", "0.1"])
            check("no late Start after the read deadline", code == ctl.EXIT_REFUSED and ask.call_count == 1
                  and now[0] <= 1.1, f"{code} {now} {ask.call_args_list}")
            ask.reset_mock()
            ask.return_value = json.loads(reply(**safe_line))
            code, out, err = say(["--json", "wait", "A001"])
            check("a settled job needs one request", code == ctl.EXIT_OK and ask.call_count == 1, str(ask.call_args_list))

        # Ctrl-C ends the wait with a sentence, not a traceback.
        real_request = ctl.request

        def interrupted(*_):
            raise KeyboardInterrupt
        ctl.request = interrupted
        try:
            for argv, words in ((["wait", "A001"], "The transfer goes on"), (["status"], "may still be working")):
                code, out, err = say(["--socket", "none.sock", *argv])
                check(f"Ctrl-C during {argv[0]} exits 130 with a reason", code == 130 and words in err, f"{code} {err}")
            following = {"ok": True, "message": "Checking.", "task": {"name": "roll", "id": "1", "running": True}}
            ctl.request = lambda path, payload, timeout: interrupted() if payload["command"] == "task" else following
            code, out, err = say(["--socket", "none.sock", "check-roll", "A001"])
            check("Ctrl-C while following a check exits 130", code == 130 and "still running" in err, f"{code} {err}")
        finally:
            ctl.request = real_request

        # What the window shows about the bench, status prints too.
        eject = {"offered": True, "oneClick": True,
                 "hold": {"kind": "verified_not_safe", "summary": "Verified to one drive only. Keep the card."}}
        state = {"app": {"destinationsRemovedNotice": "X9 went offline."}, "jobs": [],
                 "volumes": [{"name": "A001", "path": "/Volumes/A001", "eject": eject},
                             {"name": "B001", "path": "/Volumes/B001",
                              "eject": dict(eject, hold={"kind": "not_offloaded", "summary": "Eject asks first."})}],
                 "bench": {"warnings": ["X8 is read-only."], "batch": [], "batchError": "No room.", "batchNotice": "One was skipped.",
                           "continues": {"folders": ["/Volumes/X8/A001"], "missing": 1}}}
        _ctl_listener("state.sock", [(json.dumps({"ok": True, "state": state}) + "\n").encode()])
        code, out, err = say(["--socket", "state.sock", "status"])
        check("status prints what the window warns about",
              all(line in out for line in ("destinations: X9 went offline.", "note: X8 is read-only.", "batch: No room.",
                                           "batch: One was skipped.", "not connected: 1 earlier location",
                                           "ejects on one click. Verified to one drive only. Keep the card.")), out + err)
        check("status does not say a one-click eject asks first", "asks first" not in out, out)
        for cmd, empty, words in (("batch", {"batch": []}, "The batch is empty."),
                                  ("preset", {"presets": []}, "No presets are saved.")):
            for message, want in (("", words + "\n"), ("Cleared.", "Cleared.\n")):
                name = f"{cmd}{len(message)}.sock"
                _ctl_listener(name, [(json.dumps(dict({"ok": True, "message": message}, **empty)) + "\n").encode()])
                code, out, err = say(["--socket", name, cmd, "list"])
                check(f"an empty {cmd} list says so once ({message or 'no message'})", out == want, out + err)
        _ctl_listener("job.sock", [reply(keepCardNote=note, keepReasons=["Reason one.", "Reason two."])])
        code, out, err = say(["--socket", "job.sock", "job", "A001"])
        check("job lists every reason to keep the card", "reason: Reason one.\n  reason: Reason two." in out, out + err)

        _ctl_listener("failed.sock", [reply(verdict="failed", failure="X9 disconnected.", nextStep="Reconnect it.")])
        code, out, err = say(["--socket", "failed.sock", "job", "A001"])
        check("a failed job says why and what to do", "X9 disconnected. Reconnect it." in out, out + err)

        # Error cases end in exit 3 with a reason, never a traceback.
        code, err = run(["--socket", "x" * 120 + ".sock", "status"])
        check("ctl names the 103-byte limit for a long socket path",
              code == ctl.EXIT_UNREACHABLE and "103 bytes" in err, err)
        open("plain", "w").close()
        code, err = run(["--socket", "plain/x.sock", "status"])
        check("ctl exits 3 when the socket's folder is a file", code == ctl.EXIT_UNREACHABLE, err)
        _ctl_listener("http.sock", [b"HTTP/1.0 400\n"])
        code, err = run(["--socket", "http.sock", "status"])
        check("ctl exits 3 on a reply that is not JSON",
              code == ctl.EXIT_UNREACHABLE and "not with Dumptruck's JSON" in err, err)
        real_env = os.environ.get("DUMPTRUCK_CONTROL_SOCKET")
        os.environ["DUMPTRUCK_CONTROL_SOCKET"] = "off"
        try:
            code, err = run(["status"])
        finally:
            if real_env is None:
                os.environ.pop("DUMPTRUCK_CONTROL_SOCKET", None)
            else:
                os.environ["DUMPTRUCK_CONTROL_SOCKET"] = real_env
        check("ctl says the socket is turned off for DUMPTRUCK_CONTROL_SOCKET=off",
              code == ctl.EXIT_UNREACHABLE and "turned off" in err, err)
        _ctl_listener("mute.sock", [None])
        code, err = run(["--socket", "mute.sock", "--timeout", "0.5", "status"])
        check("a listener that never answers still gives the timeout message",
              code == ctl.EXIT_UNREACHABLE and "did not answer within" in err, err)
    finally:
        ctl.os.getuid = real_getuid
        os.chdir(cwd)


# One real command line for every dumptruck-ctl command.
CTL_SAMPLES = """
capabilities
status --all | status --json | stage A001 --label A001 | stage A001 B001 | add-dest X9 X8 | messages A001 --out m.txt | stage-files a.mov b.mov --add | label A001 | reread | unstage
add-dest X9 | add-folder X9/Extra | remove-dest X9 | clear-dests | last-dests | mirror X9/Raws | clear-mirror
batch | batch list | batch add A001 B001 | batch label A001 A002 | batch remove A001 | batch clear --confirm | batch recheck
batch start --verify fast | preset | preset list | preset apply Day | preset save Day --replace | preset delete Day --confirm
start --verify fast | continue | job A001 --messages | pause A001 | pause --all | resume A001 | resume --all
stop A001 --confirm | retry A001 --settings saved | queue | queue list | queue hold | queue release
queue earlier A001 | queue later A001 | queue remove A001 | eject-check A001 | eject A001 --confirm | eject-dumped
approve A001 qc --by Ann --confirm | review A001
project --name Show --day today --copies 3 --qc on --editorial off --fps 23.976 --archive off
rolls --day all --issues --csv out.csv | rolls --pending-approvals | roll A001 | expect A001 A002 --unit Sound | unexpect A001 | received A001
handoff A001 --to Ann | card-return A001 --to Ann | roll-note A001 --unit Sound --notes Hiss
backup | backup list | backup add A001 | backup retry A001 | backup cancel A001 --confirm | backup check
backup sources A001 | backup add A001 --from X9/A001
events | events --after 0F806457-0F84-4A8B-960D-53AFFF70DB1B:7 --follow
clips day --roll A001 --flagged --page 2 | clip C1.mov --roll A001 | clip-note C1.mov --flag on --notes Best
clips --project Show --day 2026-10-02 | clip-note C1.mov --project Show --day 2026-10-02 --notes Best
task drive --id run-123 | stop-task drive --id run-123
check-clip C1.mov --copy X9/C1.mov | check-roll A001 --quick --copy X9/A001 | reread-clip C1.mov | reread-roll A001
check-drive X9 | repair X9/A001 --from X8/A001 --confirm | verify-copy X9/A001 | task | task drive | stop-task drive
history --search A --status attention --when 7d --from 2026-01-01 --to 2026-01-02 --sort size --csv out.csv
wrap-report A001 B001 --out reports | settings | settings verify fast | test-webhook | test-engine
update | update status | update check | update download --image d.dmg | update cancel | update hide
update install --confirm | recovery-check | new-history --confirm
"""


def scenario_ctl_covers_the_app(base):
    """[ctl] Every command the app answers can be sent with dumptruck-ctl, and
    every dumptruck-ctl command names one the app answers."""
    print("[ctl] dumptruck-ctl covers every command the app answers")
    import argparse
    import contextlib
    import io
    from dumptruck import ctl
    tables = {"ControlInterface": "transferCommands", "ControlSetup": "setupCommands",
              "ControlShootDay": "shootDayCommands"}
    app = set()
    for name, table in tables.items():
        with open(os.path.join(HERE, "DumptruckApp/Sources/Dumptruck", name + ".swift"), encoding="utf-8") as f:
            body = f.read().split(f" let {table}: [String: Handler] = [", 1)[1].split("\n    ]", 1)[0]
        app.update(re.findall(r'^ {8}"([a-z-]+)": ', body, re.M))
    parser = ctl.build_parser()
    argvs = [line.split() for line in CTL_SAMPLES.replace("\n", "|").split("|") if line.strip()]
    sent = {}
    for argv in argvs:
        args = parser.parse_args(argv)
        payload = json.loads(json.dumps(args.make(args)))
        sent.setdefault(payload["command"], []).append(payload)
    check("every app command can be sent with dumptruck-ctl", app and app == set(sent),
          f"app only {sorted(app - set(sent))}, ctl only {sorted(set(sent) - app)}")

    def names(node, prefix=()):
        for action in node._actions:
            if isinstance(action, argparse._SubParsersAction):
                for name, child in action.choices.items():
                    yield prefix + (name,)
                    yield from names(child, prefix + (name,))
    known = set(names(parser)) - {("wait",), ("raw",)}
    tried = {tuple(argv[:n]) for argv in argvs for n in (1, 2)}
    check("every dumptruck-ctl command has a sample here", known <= tried, str(sorted(known - tried)))
    listed = ctl.__doc__
    for argv in (["--json", "status"], ["status", "--json"], ["batch", "list", "--json"], ["--json", "batch", "list"]):
        check(f"--json works in `{' '.join(argv)}`", parser.parse_args(argv).json is True)
    check("--json stays off when it is not given", parser.parse_args(["batch", "list"]).json is False)
    check("the help text lists every command",
          all(re.search(rf"(?<![\w-]){re.escape(path[0])}(?![\w-])", listed) for path in known),
          str([p[0] for p in known if not re.search(rf"(?<![\w-]){re.escape(p[0])}(?![\w-])", listed)]))

    check("pending approvals are separate from copy issues", any(r["pendingApprovals"] and not r["issues"] for r in sent["rolls"]))
    for name in ("task", "stop-task"):
        check(f"{name} can name the exact check", {"command": name, "name": "drive", "id": "run-123"} in sent[name])
    for name in ("clips", "clip-note"):
        check(f"{name} can limit the day and project without a roll",
              any(r.get("project") == "Show" and r.get("day") == "2026-10-02" and "roll" not in r for r in sent[name]))

    # What a person confirmed reaches the app, and only when they said so.
    needs = {"approve A001 qc --by Ann": "approve", "preset delete Day": "delete-preset",
             "backup cancel A001": "cancel-backup", "repair X9/A --from X8/A": "repair-roll",
             "update install": "update", "batch clear": "batch", "new-history": "new-history", "stop A001": "stop"}
    for line, name in needs.items():
        without, given = (a.make(a) for a in map(parser.parse_args, (line.split(), line.split() + ["--confirm"])))
        check(f"{name} is confirmed only by --confirm",
              without["confirm"] is False and given["confirm"] is True, f"{without} {given}")
    check("approve sends the person's name", sent["approve"][0]["reviewer"] == "Ann", str(sent["approve"]))
    with contextlib.redirect_stderr(io.StringIO()):
        try:
            parser.parse_args(["approve", "A001", "qc", "--confirm"])
            named = False
        except SystemExit:
            named = True
    check("approve needs the reviewer's name", named)
    # An unset shell variable must not turn into "the default copy" or "today".
    def blank(*argv):
        with contextlib.redirect_stderr(io.StringIO()) as err:
            try:
                return ctl.main(["--socket", "/nonexistent/dumptruck.sock", *argv]), err.getvalue()
            except SystemExit as exc:
                return exc.code, err.getvalue()
    for argv in (["wait", "A001", "--timeout", "-1"], ["wait", "A001", "--interval", "nan"],
                 ["start", "--wait", "inf"], ["--timeout", "0", "status"], ["task", "--id", "run-123"]):
        check(f"reject invalid arguments: {argv}", blank(*argv)[0] == ctl.EXIT_USAGE)
    for argv in (["check-roll", "A001", "--copy", ""], ["check-clip", "C1", "--copy", " "], ["rolls", "--csv", ""],
                 ["add-dest", "X9", ""], ["project", "--archive", ""], ["handoff", "A001", "--to", ""]):
        code, text = blank(*argv)
        check(f"{argv[0]} refuses an empty argument", code == ctl.EXIT_USAGE and "cannot be empty" in text, f"{code} {text}")
    for argv in (["label", ""], ["roll-note", "A001", "--notes", ""], ["settings", "project", ""], ["clips", ""]):
        check(f"{argv[0]} can take an empty value", blank(*argv)[0] == ctl.EXIT_UNREACHABLE, str(blank(*argv)))
    one, two = (a.make(a) for a in map(parser.parse_args, (["add-dest", "X9"], ["add-dest", "X9", "X8"])))
    check("several places go to the app together", (one.get("path"), two.get("paths")) == ("X9", ["X9", "X8"]), f"{one} {two}")
    note = parser.parse_args(["clip-note", "C1.mov", "--flag", "off"])
    check("clip-note leaves out what the caller did not set",
          note.make(note) == {"command": "clip-note", "clip": "C1.mov", "flag": False}, str(note.make(note)))

    # A check is followed by its id, and its exit code says what it found.
    work = os.path.join(base, "CTLCHECKS")
    os.makedirs(work)
    cwd = os.getcwd()
    os.chdir(work)
    try:
        def line(**task):
            return (json.dumps({"ok": True, "message": "Checking.",
                                "task": dict({"name": "drive", "id": "T1"}, **task)}) + "\n").encode()
        for clean, code in ((True, ctl.EXIT_OK), (False, ctl.EXIT_REFUSED), (None, ctl.EXIT_REFUSED)):
            path = f"check{clean}.sock"
            last = dict({"running": False, "result": "Done."}, **({} if clean is None else {"clean": clean}))
            seen = _ctl_listener(path, [line(running=True), line(running=True, detail="1 of 2"), line(**last)])
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                got = ctl.main(["--socket", path, "check-drive", "X9"])
            check(f"a check that ends clean={clean} exits {code}",
                  got == code and "1 of 2" in out.getvalue()
                  and seen[1:] == [{"command": "task", "name": "drive", "id": "T1"}] * 2,
                  f"{got} {out.getvalue()} {seen}")
        # A download that was cancelled is not a finished one.
        for phase, code in (("ready", ctl.EXIT_OK), ("idle", ctl.EXIT_REFUSED)):
            state = {"phase": phase, "current": "0.8.1"}
            _ctl_listener(f"down{phase}.sock", [
                (json.dumps({"ok": True, "message": "", "update": update}) + "\n").encode()
                for update in (dict(state, phase="verifying"), state)])
            with contextlib.redirect_stdout(io.StringIO()):
                got = ctl.main(["--socket", f"down{phase}.sock", "update", "download"])
            check(f"an update download that ends {phase} exits {code}", got == code, str(got))
        seen = _ctl_listener("nowait.sock", [line(running=True)])
        with contextlib.redirect_stdout(io.StringIO()):
            got = ctl.main(["--socket", "nowait.sock", "check-drive", "X9", "--no-wait"])
        check("--no-wait returns once the check starts", got == ctl.EXIT_OK and len(seen) == 1, f"{got} {seen}")
    finally:
        os.chdir(cwd)


def scenario_flush_failure_names_the_volume(base):
    """[100] Field report 2026-10-27 (0.5.11, tester riggieri): a DIT used to
    Silverstack and Offshoot copied cards to /Volumes/FOLIAGE, an SMB share,
    and read "DEGRADED, flush-to-media failed, 0 physical devices" as a bug.
    F_FULLFSYNC fails on network volumes (measured ENOTTY on WebDAV) and
    diskutil can't resolve a share's disks. 0.5.14: a verified NAS copy
    mounted by a foreign IP address counts as one drive, all shares together
    count once, a named or local share never counts, and a share whose plain
    fsync fails still blocks."""
    import errno as _errno
    import fcntl as _fcntl
    print("[100] a NAS copy counts as one drive; shares count once; failures still block")
    src100 = os.path.join(base, "CARD100")
    make_card(src100, {"CS7357.wav": 4096, "CS7358.wav": 2048})
    unknown = engine.macio.UNKNOWN_DEVICE

    probe100 = os.path.join(base, "PROBE100")
    os.makedirs(probe100)
    fd100 = os.open(probe100, os.O_RDONLY)
    try:
        vol100 = engine.macio.describe_volume(fd100)
    finally:
        os.close(fd100)
    check("describe_volume reads a real local volume (statfs layout is right)",
          not engine.macio.IS_MACOS
          or (vol100 is not None and len(vol100) == 4 and vol100[2] is True
              and vol100[1] in ("apfs", "hfs")
              and os.stat(vol100[0]).st_dev == os.stat(probe100).st_dev),
          str(vol100))
    if not engine.macio.IS_MACOS:
        return

    def _fd_path(fd):
        return _fcntl.fcntl(fd, 50, b"\0" * 1024).split(b"\0", 1)[0].decode()  # F_GETPATH

    nas = {"flush": (_errno.ENOTTY, None), "stores": unknown,
           "vol": ("/Volumes/FOLIAGE", "smbfs", False, "//dit@192.0.2.40/OCM")}
    nas2 = dict(nas, vol=("/Volumes/ARCHIVE", "smbfs", False, "//dit@192.0.2.41/OCM"))
    self_share = dict(nas, vol=("/Volumes/LOOP", "smbfs", False, "//me@localhost/x"))
    nas_hard = dict(nas, flush=(_errno.ENOTTY, _errno.EIO))
    local_a, local_b = {"stores": frozenset({"disk100a"})}, {"stores": frozenset({"disk100b"})}
    real_flush, real_desc = engine.macio.flush_to_media, engine.macio.describe_volume
    real_stores = engine.macio.physical_stores
    runs = [0]

    def _run(layout, src=src100):
        runs[0] += 1
        tag = f"R100_{runs[0]}"
        dests = []
        for name in layout:
            dests.append(os.path.join(base, tag, name))
            os.makedirs(dests[-1])

        def prof(path):
            for name, p in layout.items():
                if f"/{tag}/{name}/" in path + "/":
                    return p
            return None

        def flush(fd):
            p = prof(_fd_path(fd))
            if p and "flush" in p:
                return p["flush"](fd) if callable(p["flush"]) else p["flush"]
            return real_flush(fd)

        def desc(fd):
            p = prof(_fd_path(fd))
            if p and "vol" in p:
                return p["vol"]() if callable(p["vol"]) else p["vol"]
            return real_desc(fd)

        def stores(path):
            p = prof(path)
            return p["stores"] if p and "stores" in p else real_stores(path)

        try:
            engine.macio.flush_to_media, engine.macio.describe_volume = flush, desc
            engine.macio.physical_stores = stores
            with patch.object(engine, "_is_volume_root", return_value=True):
                r = engine.offload(src, dests, label="SR" + tag)
        finally:
            engine.macio.flush_to_media, engine.macio.describe_volume = real_flush, real_desc
            engine.macio.physical_stores = real_stores
        att = r.attestation()
        doc, receipt = report.build_report(r, att, SimpleNamespace(format_name="Generic"), {})
        return r, att, doc, receipt

    r, att, doc, _ = _run({"NAS": nas})
    check("a NAS-only copy is one drive: KEEP CARD with the ordinary one-drive blocker",
          not att["safe_to_wipe_source"] and att["distinct_physical_devices"] == 1
          and att["safe_to_wipe_blockers"]
          == ["copies span only 1 known physical device(s); 2+ required"],
          str(att["safe_to_wipe_blockers"]))
    card = os.path.realpath(os.path.join(base, f"R100_{runs[0]}", "NAS", "SR" + f"R100_{runs[0]}"))
    check("the share is recorded, counted, and its flush reason kept",
          list(r.network_roots) == [card] and r.counted_shares == {card}
          and list(r.flush_failures) == [card] and not r.flush_hard_roots,
          str((r.network_roots, r.counted_shares, r.flush_failures)))
    check("the report reads like a normal NAS offload, not a fault",
          "DEGRADED" not in doc
          and "FOLIAGE (SMB) is a network share: the server accepted the sync" in doc
          and "network share, counts as one drive: FOLIAGE (SMB)" in doc
          and "Why not safe to clear" in doc, doc[doc.find("Durability"):][:900])

    r, att, doc, receipt = _run({"RAID": local_a, "NAS": nas})
    check("a local drive + the post-house NAS is SAFE TO WIPE",
          att["safe_to_wipe_source"] and att["distinct_physical_devices"] == 2
          and not att["full_flush_before_close"], str(att["safe_to_wipe_blockers"]))
    report.validate_receipt_dict(json.loads(json.dumps(receipt)))
    wrap, _ = report.build_wrap_report([receipt])
    check("a wrap report explains why a SAFE card shows flush not confirmed, and which share counted",
          "Flush not confirmed: FOLIAGE (SMB) is a network share" in wrap
          and "network share, counts as one drive: FOLIAGE (SMB)" in wrap
          and receipt["network_shares"] == {"counted": ["FOLIAGE (SMB)"], "not_counted": []},
          wrap[wrap.find("FOLIAGE") - 200:][:400])
    from dumptruck import cli as _cli
    check("the CLI says a NAS synced through its server, not DEGRADED",
          _cli._flush_word(att) == "network share synced by its server")

    _r, att, _doc, _ = _run({"RAID": local_a, "SHUTTLE": local_b, "NAS": nas})
    check("two local drives + a NAS is SAFE TO WIPE",
          att["safe_to_wipe_source"] and att["distinct_physical_devices"] == 3,
          str(att["safe_to_wipe_blockers"]))

    _r, att, _doc, _ = _run({"NAS": nas, "NAS2": nas2})
    check("two network shares count as one drive together",
          not att["safe_to_wipe_source"] and att["distinct_physical_devices"] == 1
          and any("network shares count as one drive together" in b
                  for b in att["safe_to_wipe_blockers"]), str(att["safe_to_wipe_blockers"]))

    r, att, doc, _ = _run({"RAID": local_a, "SELF": self_share})
    check("a share served from this Mac never counts as a second drive",
          not att["safe_to_wipe_source"] and att["distinct_physical_devices"] == 1
          and not r.counted_shares
          and any("LOOP (SMB) doesn't count: it is on this Mac, or Dumptruck couldn't confirm" in b
                  for b in att["safe_to_wipe_blockers"])
          and "network share, not counted as a drive: LOOP (SMB)" in doc,
          str(att["safe_to_wipe_blockers"]))

    r, att, doc, _ = _run({"RAID": local_a, "NAS": nas_hard})
    nas_files = [f.dest_status.get(c) for f in r.files for c in f.dest_status if "/NAS/" in c + "/"]
    check("a share whose plain fsync fails on a file fails that file, never verifies it",
          not att["safe_to_wipe_source"] and not r.ok and not r.fully_verified
          and nas_files and all(s == "failed" for s in nas_files)
          and any("fsync: Input/output error" in e for e in r.errors),
          f"{nas_files} {r.errors[:2]}")

    local_hard = {"flush": (_errno.EIO, _errno.EIO), "stores": frozenset({"disk100h"}),
                  "vol": ("/Volumes/HARD", "exfat", True, "/dev/disk8s1")}
    r, att, doc, _ = _run({"RAID": local_a, "HARD": local_hard})
    hard_root = next(c for f in r.files for c in f.dest_status if "/HARD/" in c + "/")
    leftovers = [n for _d, _s, names in os.walk(hard_root) for n in names
                 if ".dumptruck-partial" in n] if os.path.isdir(hard_root) else []
    check("a local drive whose plain fsync fails leaves no verified copy and no partial",
          not r.ok and all(f.dest_status[hard_root] == "failed" for f in r.files)
          and all(f.dest_status[c] == "verified" for f in r.files for c in f.dest_status
                  if c != hard_root)
          and not leftovers, f"{[f.dest_status for f in r.files]} {leftovers}")
    check("the failed fsync still shows in the durability record and report",
          not att["full_flush_before_close"] and hard_root in r.flush_hard_roots
          and "F_FULLFSYNC succeeded per file before close" not in doc and "DEGRADED" in doc,
          f"{att['full_flush_before_close']} {r.flush_hard_roots}")

    # Sol rounds 2-5: a name can point back to this Mac, and whether it does
    # can change mid-job, so only an IP literal that bind() proves foreign
    # (EADDRNOTAVAIL) counts. Malformed authorities fail closed.
    named = ("/Volumes/NAMED", "smbfs", False, "//dit@foliage-nas._smb._tcp.local/OCM")
    by_ip = ("/Volumes/BYIP", "smbfs", False, "//dit@192.0.2.44/OCM")
    verdicts = {src: engine.macio.share_on_this_mac(("/V", "smbfs", False, src)) for src in (
        "//dit@foliage-nas._smb._tcp.local/OCM", "//dit@nas-alias.example/OCM",
        "//dit@0.0.0.0/OCM", "//dit@127.0.0.1/OCM", "//dit@[::1]:1445/OCM",
        "//dit@[::1/OCM", "//dit@fe80::1/OCM", "//dit@nas:abc/OCM", "",
        "//dit@192.0.2.44/OCM", "//dit@[2001:db8::5]:445/OCM")}
    remote = {"//dit@192.0.2.44/OCM", "//dit@[2001:db8::5]:445/OCM"}
    check("only a share mounted by a foreign IP address is another machine",
          all(v == (src not in remote) for src, v in verdicts.items()), str(verdicts))
    real_socket = socket.socket

    class _BindFails:
        err = _errno.EPERM

        def __init__(self, *a, **k):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def bind(self, addr):
            raise OSError(_BindFails.err, "injected")
    try:
        socket.socket = _BindFails
        ip_eperm = engine.macio.share_on_this_mac(by_ip)
        _BindFails.err = _errno.EADDRNOTAVAIL
        ip_remote = engine.macio.share_on_this_mac(by_ip)
    finally:
        socket.socket = real_socket
    check("an IP share counts only when bind() says EADDRNOTAVAIL; other errors fail closed",
          ip_eperm and not ip_remote, str((ip_eperm, ip_remote)))
    r, att, doc, _ = _run({"RAID": local_a, "NAMED": dict(nas, vol=named)})
    check("a NAS mounted by name with no readable connection doesn't count, and says why",
          not att["safe_to_wipe_source"] and not r.counted_shares
          and any("connecting by IP address (Go > Connect to Server, smb://192.168.x.x)" in b
                  for b in att["safe_to_wipe_blockers"])
          and "network share, not counted as a drive: NAMED (SMB)" in doc,
          str(att["safe_to_wipe_blockers"]))

    # 0.5.15: an SMB mount is judged by the server address its own connection
    # uses, read from `smbutil multichannel -m <mount> -x -f json`. The JSON
    # below is the real output for a share of this Mac mounted as localhost
    # (Samba 4.25.1 on port 1445, 2026-10-28), with the mount path shortened.
    import subprocess as _sp
    real_json = (
        '{\n  "\\/Volumes\\/FOLIAGE" : {\n    "multi_channel_status" : {\n'
        '      "0" : {\n        "flags" : [\n          "main"\n        ],\n'
        '        "iod_id" : "0",\n        "port" : "1445",\n'
        '        "server_inet" : "127.0.0.1",\n'
        '        "session_setup_time" : "2026-10-28 00:31:37",\n'
        '        "state" : "session active"\n      }\n    }\n  }\n}\n')
    real_run = _sp.run

    def smbutil_says(stdout, rc=0):
        _sp.run = lambda *a, **k: SimpleNamespace(returncode=rc, stdout=stdout, stderr="")
        try:
            return engine.macio.smb_server_addresses("/Volumes/FOLIAGE")
        finally:
            _sp.run = real_run
    parsed = {
        "real output": smbutil_says(real_json),
        "foreign server": smbutil_says(real_json.replace("127.0.0.1", "192.0.2.44")),
        "bracketed IPv6": smbutil_says(real_json.replace("127.0.0.1", "[2001:db8::5]")),
        "other mount's entry": smbutil_says(real_json.replace("FOLIAGE", "OTHER")),
        "smbutil error": smbutil_says("{\n\n}", rc=64),
        "not JSON": smbutil_says("smbutil: Invalid parameter"),
        "no server_inet": smbutil_says(real_json.replace('"server_inet"', '"server_x"')),
        "no channels": smbutil_says('{"/Volumes/FOLIAGE": {"multi_channel_status": {}}}'),
    }
    check("smbutil output parses to this mount's server addresses; anything odd is unknown",
          parsed == {"real output": {"127.0.0.1"}, "foreign server": {"192.0.2.44"},
                     "bracketed IPv6": {"2001:db8::5"}, "other mount's entry": None,
                     "smbutil error": None, "not JSON": None, "no server_inet": None,
                     "no channels": None}, str(parsed))

    # 0.6.0: the app pauses a transfer by suspending the engine. A pause that
    # lands inside this query outlives its deadline, so one timeout is asked
    # again; a share that times out twice is still unknown.
    asked_once, asked_twice = [], []

    def times_out_once(*a, **k):
        asked_once.append(1)
        if len(asked_once) == 1:
            raise _sp.TimeoutExpired(a[0], k.get("timeout"))
        return SimpleNamespace(returncode=0, stdout=real_json, stderr="")

    def times_out(*a, **k):
        asked_twice.append(1)
        raise _sp.TimeoutExpired(a[0], k.get("timeout"))
    try:
        _sp.run = times_out_once
        after_pause = engine.macio.smb_server_addresses("/Volumes/FOLIAGE")
        _sp.run = times_out
        unreadable = engine.macio.smb_server_addresses("/Volumes/FOLIAGE")
    finally:
        _sp.run = real_run
    check("a share query that timed out once is asked again; twice is unknown",
          after_pause == {"127.0.0.1"} and len(asked_once) == 2
          and unreadable is None and len(asked_twice) == 2,
          f"{after_pause} after {len(asked_once)} asks; {unreadable} after {len(asked_twice)}")

    real_smb = engine.macio.smb_server_addresses
    named_smb = dict(nas, vol=("/Volumes/FOLIAGE", "smbfs", False,
                               "//dit@foliage-nas._smb._tcp.local/OCM"))
    two_channels = {"192.0.2.44", "127.0.0.1"}
    outcomes = {}
    try:
        for name, answer in (("NAS by name, connected elsewhere", {"192.0.2.44"}),
                             ("NAS by name, connected to this Mac", {"127.0.0.1"}),
                             ("one of two channels is this Mac", two_channels),
                             ("smbutil unreadable, mounted by name", None)):
            engine.macio.smb_server_addresses = lambda mount, a=answer: a
            r, att, _doc, _ = _run({"RAID": local_a, "NAS": named_smb})
            outcomes[name] = att["safe_to_wipe_source"]
        engine.macio.smb_server_addresses = lambda mount: None
        r, att, _doc, _ = _run({"RAID": local_a, "NAS": nas})
        outcomes["smbutil unreadable, mounted by foreign IP"] = att["safe_to_wipe_source"]
    finally:
        engine.macio.smb_server_addresses = real_smb
    check("a NAS from Finder's sidebar counts when its own connection goes elsewhere",
          outcomes == {"NAS by name, connected elsewhere": True,
                       "NAS by name, connected to this Mac": False,
                       "one of two channels is this Mac": False,
                       "smbutil unreadable, mounted by name": False,
                       "smbutil unreadable, mounted by foreign IP": True}, str(outcomes))

    # S1 (Sol, round 11): smbutil reports IPv6 link-local addresses without
    # their interface, and an unscoped bind of this Mac's own fe80:: address
    # fails with EADDRNOTAVAIL, the "another machine" answer. Real addresses
    # of this Mac, no stubs.
    own_ll = sorted(set(re.findall(r"inet6 (fe80:[0-9a-f:]+)",
                                   subprocess.run(["ifconfig"], capture_output=True,
                                                  text=True).stdout)))
    ll_answers = {a: engine.macio._ip_is_this_mac(a) for a in own_ll}
    check("this Mac's own link-local addresses never read as another machine",
          own_ll and all(ll_answers.values())
          and engine.macio._ip_is_this_mac("fe80::dead:beef:1234:5678") is False,
          str(ll_answers))

    flips = [0]

    def flipping(mount):
        flips[0] += 1
        return {"192.0.2.44"} if flips[0] == 1 else {"127.0.0.1"}
    try:
        engine.macio.smb_server_addresses = flipping
        r, att, _doc, _ = _run({"RAID": local_a, "NAS": named_smb})
    finally:
        engine.macio.smb_server_addresses = real_smb
    check("an SMB mount whose connection moves to this Mac mid-job stops counting",
          not att["safe_to_wipe_source"] and r.revoked_shares, str(att["safe_to_wipe_blockers"]))

    # S11 (Sol): a share's address can vanish at pin time (interface flap)
    # and return for the copy. The share is re-checked during and after the
    # job; an address that ever answers as this Mac's, or a changed mount,
    # withdraws it.
    real_ip_check = engine.macio._ip_is_this_mac
    calls = [0]

    def flapping(addr):
        calls[0] += 1
        return calls[0] > 1  # foreign at pin time, this Mac's afterwards
    try:
        engine.macio._ip_is_this_mac = flapping
        r, att, _doc, _ = _run({"RAID": local_a, "NAS": nas})
    finally:
        engine.macio._ip_is_this_mac = real_ip_check
    check("a share whose address turns out to be this Mac's mid-job stops counting",
          not att["safe_to_wipe_source"] and not r.counted_shares and r.revoked_shares
          and any("stopped counting: its network address answered as this Mac's" in b
                  for b in att["safe_to_wipe_blockers"]), str(att["safe_to_wipe_blockers"]))
    seen = [0]

    def changing_mount():
        seen[0] += 1
        return nas["vol"] if seen[0] == 1 else ("/Volumes/FOLIAGE", "smbfs", False,
                                                 "//dit@192.0.2.99/OCM")
    r, att, _doc, _ = _run({"RAID": local_a, "NAS": dict(nas, vol=changing_mount)})
    check("a share whose mount source changes during the job stops counting",
          not att["safe_to_wipe_source"] and r.revoked_shares, str(att["safe_to_wipe_blockers"]))

    # S2/S4 (Sol): the camera-history folder sync is checked like any commit,
    # and a failed plain fsync replaces the share's earlier routine note.
    cam100 = os.path.join(base, "CAM100")
    make_card(cam100, {"CLIP.mov": 4096})
    clip100 = os.path.join(cam100, "CLIP.mov")
    mhl.write_ascmhl(cam100, [engine.FileResult(
        "CLIP.mov", 4096, os.stat(clip100).st_mtime_ns, hasher.hash_file(clip100, ["xxh64"]))])
    _r, att, _doc, _ = _run({"RAID": local_a, "NAS": nas}, src=cam100)
    check("baseline: a camera card to local + NAS is SAFE TO WIPE",
          att["safe_to_wipe_source"], str(att["safe_to_wipe_blockers"]))
    nas_cam_hard = dict(nas, flush=lambda fd: (
        (_errno.ENOTTY, _errno.EIO) if _fd_path(fd).endswith("/ascmhl_camera")
        else (_errno.ENOTTY, None)))
    r, att, doc, _ = _run({"RAID": local_a, "NAS": nas_cam_hard}, src=cam100)
    check("a failed camera-history folder sync on the NAS blocks the wipe and its reason wins",
          not att["safe_to_wipe_source"] and "DEGRADED" in doc and r.flush_hard_roots
          and any("plain fsync also failed (EIO)" in b for b in att["safe_to_wipe_blockers"])
          and "the server accepted the sync" not in doc,
          str(att["safe_to_wipe_blockers"]))

    _r, att, _doc, _ = _run({"RAID": local_a,
                             "ODD": dict(nas, stores=frozenset({"disk100n"}))})
    check("a 'network' label on a volume whose disk resolves excuses nothing",
          not att["safe_to_wipe_source"]
          and any(b.startswith("full flush-to-media failed")
                  for b in att["safe_to_wipe_blockers"]), str(att["safe_to_wipe_blockers"]))

    _r, att, doc, _ = _run({"LOCAL": {"flush": (_errno.EIO, None), "stores": frozenset({"disk100l"}),
                                      "vol": ("/Volumes/LOCAL", "exfat", True, "/dev/disk9s1")}})
    check("a local drive that rejects the flush is still flagged DEGRADED",
          "DEGRADED" in doc
          and any(b.startswith("full flush-to-media failed on at least one destination file")
                  and "/Volumes/LOCAL (exfat, local) rejected F_FULLFSYNC (EIO)" in b
                  for b in att["safe_to_wipe_blockers"]), str(att["safe_to_wipe_blockers"]))

    r, att, _doc, _ = _run({"CLEAN": {}})
    check("a clean flush records no reason and no flush blocker",
          att["full_flush_before_close"] and not r.flush_failures and not r.network_roots
          and not any("flush-to-media" in b for b in att["safe_to_wipe_blockers"]),
          str(att["safe_to_wipe_blockers"]))


def main():
    # realpath: the engine pins destinations to REAL paths (macOS /var -> /private/var)
    base = os.path.realpath(tempfile.mkdtemp(prefix="dumptruck-adversarial-"))
    # Keep the card registry and reports inside the arena, never the operator's real ones.
    os.environ["DUMPTRUCK_HOME"] = os.path.join(base, "HOME")
    print(f"arena: {base}\n")
    src = os.path.join(base, "CARD")
    d1, d2 = os.path.join(base, "D1"), os.path.join(base, "D2")
    os.makedirs(d1), os.makedirs(d2)
    make_card(src, {
        "CLIPS/A001_C001.braw": 4 * 1024 * 1024,
        "CLIPS/A001_C002.braw": 2 * 1024 * 1024 + 777,
        "CLIPS/A001_C001.sidecar": 64,
        "AUDIO/SC01_T01.wav": 1 * 1024 * 1024,
    })
    os.makedirs(os.path.join(src, "EMPTY/NESTED"))
    open(os.path.join(src, ".DS_Store"), "w").write("junk")
    open(os.path.join(src, "CLIPS/._A001_C001.braw"), "w").write("junk")

    print("[1] clean offload to two destinations")
    res = engine.offload(src, [d1, d2], label="CARD")
    att = res.attestation()
    check("offload fully verified", res.fully_verified)
    check("4 files copied, junk excluded", sum(1 for f in res.files) == 4)
    check("empty dirs recreated", os.path.isdir(os.path.join(d1, "CARD/EMPTY/NESTED")))
    check("no junk at destination",
          not os.path.exists(os.path.join(d1, "CARD/.DS_Store"))
          and not os.path.exists(os.path.join(d1, "CARD/CLIPS/._A001_C001.braw")))
    # Round 12: the ENGINE seals manifests inside its pinned lifetime.
    check("engine sealed ASC + legacy manifests at both destinations",
          len(res.manifests) == 4, str(res.manifests))
    check("2 verified volume copies", att["independently_verified_destinations"] == 2)
    check("topology honesty: same physical device -> NOT safe to wipe",
          att["distinct_physical_devices"] <= 1 and not att["safe_to_wipe_source"],
          f"devices={att['distinct_physical_devices']}")

    print("[2] cold verify passes clean")
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("clean verify exit 0", code == 0, out.strip())

    print("[3] corrupt one byte mid-file")
    victim = os.path.join(d1, "CARD/CLIPS/A001_C001.braw")
    with open(victim, "r+b") as f:
        f.seek(1_000_000)
        b = f.read(1)
        f.seek(1_000_000)
        f.write(bytes([b[0] ^ 0xFF]))
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("single flipped byte detected", code == 1 and "1 failed" in out, out.strip())
    with open(victim, "r+b") as f:  # heal for later scenarios
        f.seek(1_000_000)
        f.write(b)

    print("[4] truncate a destination file")
    victim2 = os.path.join(d2, "CARD/AUDIO/SC01_T01.wav")
    with open(victim2, "r+b") as f:
        f.truncate(512 * 1024)
    code, out = run_verify(os.path.join(d2, "CARD"))
    check("truncation detected", code == 1 and "1 failed" in out, out.strip())
    shutil.copyfile(os.path.join(src, "AUDIO/SC01_T01.wav"), victim2)

    print("[5] delete + rename at destination")
    os.remove(os.path.join(d1, "CARD/CLIPS/A001_C002.braw"))
    os.rename(os.path.join(d1, "CARD/AUDIO/SC01_T01.wav"),
              os.path.join(d1, "CARD/AUDIO/RENAMED.wav"))
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("missing + renamed surfaced", code == 1 and "2 missing" in out and "1 new" in out, out.strip())
    shutil.copyfile(os.path.join(src, "CLIPS/A001_C002.braw"), os.path.join(d1, "CARD/CLIPS/A001_C002.braw"))
    os.rename(os.path.join(d1, "CARD/AUDIO/RENAMED.wav"), os.path.join(d1, "CARD/AUDIO/SC01_T01.wav"))
    # deleted-then-restored copy differs in mtime only; content matches manifest
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("restored copies verify clean again", code == 0, out.strip())

    print("[6] card continuation: only new clips copy, new MHL generation")
    make_card(src, {"CLIPS/A001_C003.braw": 3 * 1024 * 1024})
    res2 = engine.offload(src, [d1, d2], label="CARD")
    # Scenario 5's restore reset one file's mtime, so the engine must NOT fast-skip
    # it: it hash-adjudicates and skips on content match. Count both skip paths.
    effectively_skipped = sum(
        1 for f in res2.files
        if f.skipped or (f.dest_status
                         and all(s in ("skipped", "trusted") for s in f.dest_status.values()))
    )
    copied_new = [f for f in res2.files
                  if any(s == "verified" for s in f.dest_status.values())]
    check("4 old files skipped (incl. hash-adjudicated), only C003 copied",
          effectively_skipped == 4 and [f.rel_path for f in copied_new] == ["CLIPS/A001_C003.braw"])
    check("continuation fully verified", res2.fully_verified)
    gens = [n for n in os.listdir(os.path.join(d1, "CARD/ascmhl")) if n.endswith(".mhl")]
    check("second MHL generation appended", len(gens) == 2, str(gens))
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("merged-history verify covers all 5 files", code == 0 and "5/5" in out, out.strip())

    print("[7] in-camera filename reuse (same path, different content)")
    orig_hash = hasher.hash_file(os.path.join(d1, "CARD/CLIPS/A001_C002.braw"), ["xxh64"])["xxh64"]
    st = os.stat(os.path.join(src, "CLIPS/A001_C002.braw"))
    with open(os.path.join(src, "CLIPS/A001_C002.braw"), "wb") as f:
        f.write(os.urandom(2 * 1024 * 1024 + 777))  # same size, new content
    os.utime(os.path.join(src, "CLIPS/A001_C002.braw"), ns=(st.st_mtime_ns + 5_000_000_000,) * 2)
    # A reused name is not a reason to stop (Joshua 2026-11-09: copy safely,
    # overwrite nothing, never refuse the dump). The earlier clip stays
    # exactly as it was and the new one is saved beside it, verified.
    new_hash = hasher.hash_file(os.path.join(src, "CLIPS/A001_C002.braw"), ["xxh64"])["xxh64"]
    events7 = []
    res3 = engine.offload(src, [d1, d2], label="CARD", event=events7.append)
    check("a reused clip name does not fail the job",
          res3.ok and res3.fully_verified and not res3.errors, str(res3.errors))
    after_hash = hasher.hash_file(os.path.join(d1, "CARD/CLIPS/A001_C002.braw"), ["xxh64"])["xxh64"]
    check("prior verified copy preserved bit-for-bit", after_hash == orig_hash)
    fr7 = next(f for f in res3.files if f.rel_path == "CLIPS/A001_C002.braw")
    for root in (d1, d2):
        beside7 = os.path.join(root, "CARD/CLIPS/A001_C002_2.braw")
        check(f"the new clip is saved beside it, bit for bit, at {os.path.basename(root)}",
              os.path.isfile(beside7)
              and hasher.hash_file(beside7, ["xxh64"])["xxh64"] == new_hash
              and fr7.dest_status.get(os.path.join(root, "CARD")) == "verified"
              and fr7.dest_rel(os.path.join(root, "CARD")) == "CLIPS/A001_C002_2.braw")
    kept7 = [e for e in events7 if e.get("event") == "file_kept_both"]
    check("one event says where the clip was saved, and nothing calls it a collision",
          len(kept7) == 1 and kept7[0]["path"] == "CLIPS/A001_C002.braw"
          and set(kept7[0]["saved_as"].values()) == {"CLIPS/A001_C002_2.braw"}
          and not any(e.get("event") == "name_collision" for e in events7), str(kept7))
    done7 = [e for e in events7 if e.get("event") == "file_done"]
    check("the clip's done event says where it was saved; other files carry no such note",
          [e.get("saved_as") for e in done7 if e["path"] == "CLIPS/A001_C002.braw"]
          == [{os.path.join(root, "CARD"): "CLIPS/A001_C002_2.braw" for root in (d1, d2)}]
          and not any("saved_as" in e for e in done7 if e["path"] != "CLIPS/A001_C002.braw"),
          str([e for e in done7 if "saved_as" in e]))
    i_start7 = next(i for i, e in enumerate(events7) if e.get("event") == "file_started"
                    and e["path"] == "CLIPS/A001_C002.braw")
    i_kept7 = events7.index(kept7[0])
    reads7 = [e for e in events7[i_start7:i_kept7] if e.get("event") == "file_progress"
              and e["path"] == "CLIPS/A001_C002.braw" and e["done"] == e["size"]]
    check("the second read of a clip saved beside another reports progress too",
          len(reads7) == 2, str(reads7))
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("the folder still verifies, both clips included", code == 0 and "6/6" in out, out.strip())
    # The same card again: the bytes saved beside the old clip are recognised,
    # so nothing is copied a third time and no "_3" appears.
    res3b = engine.offload(src, [d1, d2], label="CARD")
    fr7b = next(f for f in res3b.files if f.rel_path == "CLIPS/A001_C002.braw")
    check("a later run recognises the clip it saved beside the old one",
          res3b.ok and set(fr7b.dest_status.values()) == {"skipped"}
          and not os.path.exists(os.path.join(d1, "CARD/CLIPS/A001_C002_3.braw")),
          f"{res3b.errors} {fr7b.dest_status}")
    # The camera reuses the name once more: a third version takes the next number.
    with open(os.path.join(src, "CLIPS/A001_C002.braw"), "wb") as f:
        f.write(os.urandom(1024 * 1024 + 5))
    res3c = engine.offload(src, [d1, d2], label="CARD")
    check("a third version of the name takes the next number",
          res3c.ok and os.path.isfile(os.path.join(d1, "CARD/CLIPS/A001_C002_3.braw"))
          and hasher.hash_file(os.path.join(d1, "CARD/CLIPS/A001_C002.braw"), ["xxh64"])["xxh64"] == orig_hash
          and hasher.hash_file(os.path.join(d1, "CARD/CLIPS/A001_C002_2.braw"), ["xxh64"])["xxh64"] == new_hash,
          str(res3c.errors))
    # The free-space preflight counts a file that will be saved beside
    # another (Codex review of PR 18): different size at the name -> its
    # bytes are needed; already saved beside, or same size -> none.
    probe7 = engine.FileEntry("CLIPS/A001_C002.braw", 4321, 0)
    card7 = os.path.join(d1, "CARD")
    check("preflight counts a file that will be saved beside another",
          engine._space_needed(card7, probe7) == 4321
          and engine._space_needed(card7, engine.FileEntry("CLIPS/NEW.braw", 99, 0)) == 99)
    check("preflight counts nothing for a file already there or already saved beside",
          engine._space_needed(card7, engine.FileEntry(
              "CLIPS/A001_C002.braw", os.path.getsize(os.path.join(card7, "CLIPS/A001_C002.braw")), 0)) == 0
          and engine._space_needed(card7, engine.FileEntry(
              "CLIPS/A001_C002.braw", 1024 * 1024 + 5, 0)) == 0)
    # A name the card itself carries is never handed out: with a real
    # "X_2.braw" on the card, a second "X.braw" goes to "X_3.braw".
    src7, d7 = os.path.join(base, "SRC-BESIDE"), os.path.join(base, "D-BESIDE")
    os.makedirs(d7)
    make_card(src7, {"X.braw": 64 * 1024, "X_2.braw": 32 * 1024})
    check("fixture card copies", engine.offload(src7, [d7], label="CARD").ok)
    with open(os.path.join(src7, "X.braw"), "wb") as f:
        f.write(os.urandom(48 * 1024))
    res7d = engine.offload(src7, [d7], label="CARD")
    check("a saved-beside name never lands on a name the card carries",
          res7d.ok and os.path.isfile(os.path.join(d7, "CARD/X_3.braw"))
          and os.path.getsize(os.path.join(d7, "CARD/X_2.braw")) == 32 * 1024,
          str(res7d.errors))
    # The preflight walks numbered names the way the copy does (Sol r3, S4):
    # the card's own X_2.braw is not a saved copy of X.braw, whatever its
    # size, and a saved X_3.braw past it is found.
    card7d = os.path.join(d7, "CARD")
    names7 = frozenset({"x.braw", "x_2.braw"})
    check("preflight does not mistake the card's own numbered file for a saved copy",
          engine._space_needed(card7d, engine.FileEntry("X.braw", 32 * 1024, 0), names7) == 32 * 1024)
    check("preflight finds a saved copy past a name the card carries",
          engine._space_needed(card7d, engine.FileEntry("X.braw", 48 * 1024, 0), names7) == 0)

    print("[7e] names near the 255-byte limit stage, copy and save beside")
    src7e = os.path.join(base, "CARD7E")
    long7e = "A" * 249  # 253-byte names; "_2" brings the beside name to 255
    make_card(src7e, {f"DCIM/{long7e}.MOV": 4096, f"DCIM/{long7e}.MXF": 4096})
    d7e = os.path.join(base, "D7E")
    os.makedirs(os.path.join(d7e, "CARD7E", "DCIM"))
    # A different file already holds the .MOV name, so the card's clip is
    # saved beside it under a name trimmed to exactly 255 bytes.
    with open(os.path.join(d7e, "CARD7E", "DCIM", f"{long7e}.MOV"), "wb") as f:
        f.write(b"older clip")
    r7e = engine.offload(src7e, [d7e], label="CARD7E", source_reread=False)
    fr7e = {f.rel_path: f for f in r7e.files}
    card7e = os.path.realpath(os.path.join(d7e, "CARD7E"))
    beside7e = engine._beside_name(f"{long7e}.MOV", 2)
    left7e = [n for _, _, ns in os.walk(d7e) for n in ns if ".dumptruck-partial" in n]
    check("long names copy and verify, the beside copy too, and no staged file is left",
          not r7e.errors and len(beside7e.encode()) == 255
          and all(f.dest_status.get(card7e) == "verified" for f in fr7e.values())
          and fr7e[f"DCIM/{long7e}.MOV"].dest_rel(card7e) == f"DCIM/{beside7e}"
          and os.path.isfile(os.path.join(card7e, "DCIM", beside7e)) and not left7e,
          f"{r7e.errors} {left7e}")
    check("staged names stay inside 255 bytes and keep the cleanup's suffix",
          all(len(engine._staging_name(n).encode()) <= 255
              and re.search(r"\.dumptruck-partial-\d+-\d+$", engine._staging_name(n))
              for n in (beside7e, f"{long7e}.MOV", "C0001.MP4")))

    print("[8] fast mode is never 'fully verified'")
    d3 = os.path.join(base, "D3")
    os.makedirs(d3)
    res4 = engine.offload(src, [d3], label="CARD", verify_mode="fast", source_reread=False)
    check("fast mode ok but not fully verified", res4.ok and not res4.fully_verified)
    check("fast mode never safe-to-wipe", not res4.attestation()["safe_to_wipe_source"])
    # One destination can never be safe, so prove fast mode itself blocks on two devices.
    d3a, d3b = os.path.join(base, "D3FA"), os.path.join(base, "D3FB")
    d3c, d3d = os.path.join(base, "D3VA"), os.path.join(base, "D3VB")
    for d8 in (d3a, d3b, d3c, d3d):
        os.makedirs(d8)
    real_stores8 = engine.macio.physical_stores
    try:
        # The card sits on its own disk: a copy on the source's disk never
        # counts (polish/engine), and this check is about the two copies.
        engine.macio.physical_stores = lambda p: (frozenset({"disk8a"})
                                                  if "D3FA" in p or "D3VA" in p
                                                  else frozenset({"disk8b"})
                                                  if "D3FB" in p or "D3VB" in p
                                                  else frozenset({"disk8src"}))
        with patch.object(engine, "_is_volume_root", return_value=True):
            att4b = engine.offload(src, [d3a, d3b], label="CARD", verify_mode="fast",
                                   source_reread=False).attestation()
            att4c = engine.offload(src, [d3c, d3d], label="CARD", source_reread=False).attestation()
    finally:
        engine.macio.physical_stores = real_stores8
    check("fast mode on two devices is still never safe-to-wipe",
          not att4b["safe_to_wipe_source"]
          and any("not fully verified" in b for b in att4b["safe_to_wipe_blockers"]),
          str(att4b["safe_to_wipe_blockers"]))
    check("full mode on the same two devices is safe-to-wipe",
          att4c["safe_to_wipe_source"], str(att4c["safe_to_wipe_blockers"]))

    print("[9] same metadata, different bytes, NO manifest backing -> conflict, never skip")
    d4 = os.path.join(base, "D4")
    os.makedirs(os.path.join(d4, "CARD", "CLIPS"))
    victim_rel = "CLIPS/A001_C001.braw"
    src_file = os.path.join(src, victim_rel)
    fake = os.path.join(d4, "CARD", victim_rel)
    st = os.stat(src_file)
    with open(fake, "wb") as f:
        f.write(os.urandom(st.st_size))  # same size, different bytes
    os.utime(fake, ns=(st.st_mtime_ns, st.st_mtime_ns))  # same mtime
    fake_hash = hasher.hash_file(fake, ["xxh64"])["xxh64"]
    res5 = engine.offload(src, [d4], label="CARD", source_reread=False)
    fr = next(f for f in res5.files if f.rel_path == victim_rel)
    # Adjudicated by content, never trusted on its metadata: the card's clip
    # is copied and verified beside the twin instead of being skipped.
    check("metadata-twin without history is adjudicated, not trusted",
          fr.dest_status.get(os.path.join(d4, "CARD")) == "verified" and res5.ok
          and fr.dest_rel(os.path.join(d4, "CARD")) == "CLIPS/A001_C001_2.braw"
          and hasher.hash_file(os.path.join(d4, "CARD/CLIPS/A001_C001_2.braw"), ["xxh64"])["xxh64"]
          == hasher.hash_file(src_file, ["xxh64"])["xxh64"],
          f"{fr.dest_status} {res5.errors}")
    check("metadata-twin preserved untouched",
          hasher.hash_file(fake, ["xxh64"])["xxh64"] == fake_hash)

    print("[10] label traversal + containment + duplicate destinations refused")
    for bad in ("../ESCAPE", "/abs/path", "a/b", ".."):
        try:
            engine.offload(src, [d3], label=bad)
            check(f"label {bad!r} refused", False)
        except RuntimeError:
            check(f"label {bad!r} refused", True)
    # The nested destination exists, so the containment check runs rather
    # than the missing-root check.
    nested = os.path.join(src, "NESTED_DEST")
    os.makedirs(nested)
    try:
        engine.offload(src, [nested], label="CARD")
        check("destination inside source refused", False)
    except RuntimeError as e:
        check("destination inside source refused", "overlap" in str(e), str(e))
    os.rmdir(nested)
    # K027: a case alias of the source (or of its parent) is the same folder
    # on a case-insensitive volume and must be refused before any write.
    if not engine._dest_is_case_sensitive(base):
        ka = os.path.join(base, "KMedia", "A001")
        make_card(ka, {"DCIM/k1.mov": 2048})
        kd3 = os.path.join(base, "KD3")
        os.makedirs(kd3, exist_ok=True)
        try:
            engine.offload(ka, [os.path.join(base, "kmedia"), kd3], label="A001",
                           source_reread=False)
            check("case alias of the source's parent refused", False)
        except RuntimeError as e:
            check("case alias of the source's parent refused", "overlap" in str(e), str(e))
        check("case-alias refusal wrote nothing to the source",
              not os.path.exists(os.path.join(ka, ".dumptruck-job.lock"))
              and not os.path.exists(os.path.join(ka, "ascmhl")),
              str(os.listdir(ka)))
        kc = os.path.join(base, "KCARD")
        make_card(kc, {"DCIM/k2.mov": 2048})
        os.makedirs(os.path.join(base, "kcard", "BACKUP"), exist_ok=True)
        try:
            engine.offload(kc, [os.path.join(base, "kcard", "BACKUP")], label="A001",
                           source_reread=False)
            check("case-alias destination inside the source refused", False)
        except RuntimeError as e:
            check("case-alias destination inside the source refused",
                  "overlap" in str(e), str(e))
        check("case-alias refusal created no card folder on the source",
              not os.path.exists(os.path.join(kc, "BACKUP", "A001")))
        sib = os.path.join(base, "KSIB")
        os.makedirs(sib, exist_ok=True)
        rs = engine.offload(kc, [sib], label="A001", verify_mode="fast",
                            source_reread=False)
        check("sibling folder on the same volume still accepted",
              not rs.errors, str(rs.errors))
    res6 = engine.offload(src, [d3, d3], label="CARD", verify_mode="fast", source_reread=False)
    check("duplicate destinations counted once",
          res6.attestation()["independently_verified_destinations"] <= 1)

    print("[11] symlinks skipped loudly, never dereferenced")
    os.symlink("/etc/hosts", os.path.join(src, "sneaky_link"))
    os.makedirs(os.path.join(base, "D5"), exist_ok=True)
    res7 = engine.offload(src, [os.path.join(base, "D5")], label="CARD", source_reread=False)
    os.remove(os.path.join(src, "sneaky_link"))
    check("symlink not copied as a file",
          not os.path.exists(os.path.join(base, "D5", "CARD", "sneaky_link")))
    check("symlink surfaced as warning",
          any("symlink" in w for w in res7.warnings))
    # K288: every scan-time object left behind blocks SAFE on two devices,
    # whatever its warning says.
    real_stores11 = engine.macio.physical_stores
    try:
        engine.macio.physical_stores = lambda p: (
            frozenset({"disk11a"}) if "D11A" in p else
            frozenset({"disk11b"}) if "D11B" in p else real_stores11(p))
        for kind11 in ("file symlink", "dir symlink", "fifo", "control name"):
            tag = kind11.replace(" ", "_")
            card11 = os.path.join(base, "CARD11_" + tag)
            make_card(card11, {"A.mov": 2048})
            if kind11 == "file symlink":
                os.symlink(os.path.join(card11, "A.mov"), os.path.join(card11, "L.mov"))
            elif kind11 == "dir symlink":
                os.symlink(base, os.path.join(card11, "LDIR"))
            elif kind11 == "fifo":
                os.mkfifo(os.path.join(card11, "P.mov"))
            else:
                make_card(card11, {"bad\x01.mov": 64})
            da11, db11 = os.path.join(base, "D11A_" + tag), os.path.join(base, "D11B_" + tag)
            os.makedirs(da11), os.makedirs(db11)
            r11 = engine.offload(card11, [da11, db11], label="CARD", source_reread=False)
            a11 = r11.attestation()
            check(f"scan-time {kind11} blocks SAFE",
                  r11.uncopied_source_objects == 1 and not a11["safe_to_wipe_source"]
                  and any("were not copied" in b for b in a11["safe_to_wipe_blockers"]),
                  f"{r11.uncopied_source_objects} {a11['safe_to_wipe_blockers']}")
        # K305: a backslash name is skipped loudly, so the custody records
        # stay readable by Verify.
        card305 = os.path.join(base, "CARD305")
        make_card(card305, {"CLIPS/B.mov": 2048, "CLIPS/Take\\01.mov": 2048})
        da305, db305 = os.path.join(base, "D11A_305"), os.path.join(base, "D11B_305")
        os.makedirs(da305), os.makedirs(db305)
        r305 = engine.offload(card305, [da305, db305], label="CARD", source_reread=False)
        cr305 = os.path.join(da305, "CARD")
        check("backslash name is skipped, named, and blocks SAFE",
              not os.path.exists(os.path.join(cr305, "CLIPS", "Take\\01.mov"))
              and any("Take\\\\01.mov" in w or "Take\\01.mov" in w for w in r305.warnings)
              and r305.uncopied_source_objects == 1
              and not r305.attestation()["safe_to_wipe_source"],
              f"{r305.warnings} {r305.uncopied_source_objects}")
        check("custody history with a skipped backslash name stays readable",
              mhl.load_validated_history_bound(cr305)[0] == [],
              str(mhl.load_validated_history_bound(cr305)[0]))
    finally:
        engine.macio.physical_stores = real_stores11

    print("[12] writer crash (non-OSError) fails cleanly, never deadlocks")
    from dumptruck import macio as _macio
    orig = _macio.setup_dest_write_fd
    _macio.setup_dest_write_fd = lambda fd: (_ for _ in ()).throw(ValueError("boom"))
    t0 = time.time()
    try:
        os.makedirs(os.path.join(base, "D6"), exist_ok=True)
        res8 = engine.offload(src, [os.path.join(base, "D6")], label="CARD", source_reread=False)
    finally:
        _macio.setup_dest_write_fd = orig
    check("writer crash -> job fails within 30s, no deadlock",
          time.time() - t0 < 30 and not res8.ok)

    print("[13] unmanifested new files fail verify (completeness)")
    with open(os.path.join(d1, "CARD/CLIPS/UNMANIFESTED.braw"), "wb") as f:
        f.write(os.urandom(1024))
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("new unmanifested file -> verify exit 1", code == 1 and "1 new" in out, out.strip())
    os.remove(os.path.join(d1, "CARD/CLIPS/UNMANIFESTED.braw"))

    print("[13b] Reports inside the sealed folder participates in completeness")
    reports13 = os.path.join(d1, "CARD/Reports")
    os.makedirs(reports13)
    with open(os.path.join(reports13, "UNMANIFESTED.braw"), "wb") as f:
        f.write(b"unmanifested footage")
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("unmanifested footage in Reports -> verify exit 1",
          code == 1 and "1 new" in out, out.strip())
    shutil.rmtree(reports13)
    external_reports13 = os.path.join(d1, "Reports/CARD")
    os.makedirs(external_reports13)
    with open(os.path.join(external_reports13, "report.html"), "w") as f:
        f.write("Generated report outside the sealed card folder")
    code, out = run_verify(os.path.join(d1, "CARD"))
    check("sibling generated reports do not affect card verification",
          code == 0, out.strip())

    print("[14] xxh128 manifest validates against the official XSD")
    d7 = os.path.join(base, "D7")
    os.makedirs(d7)
    res9 = engine.offload(src, [d7], label="CARD", hash_formats=("xxh64", "xxh128", "c4"),
                          source_reread=False)
    gen = mhl.write_ascmhl(os.path.join(d7, "CARD"), res9.files)
    r = subprocess.run(
        [os.path.join(HERE, ".venv/bin/ascmhl-debug"), "xsd-schema-check", gen],
        capture_output=True, text=True, cwd=HERE)
    check("multi-hash manifest is XSD-valid", r.returncode == 0, r.stdout + r.stderr)

    print("[14b] the reference ascmhl tool verifies a healthy card folder")
    src14 = os.path.join(base, "CARD14B")
    make_card(src14, {"CLIP.mov": 4096, "DCIM/SUB/nested.mhl": 300})
    r = subprocess.run([os.path.join(HERE, ".venv/bin/ascmhl"), "create", src14, "-h", "xxh64"],
                       capture_output=True, text=True, cwd=HERE)
    check("camera history made for the source", r.returncode == 0, r.stdout + r.stderr)
    d14 = os.path.join(base, "D14B")
    os.makedirs(d14)
    res14 = engine.offload(src14, [d14], label="CARD", source_reread=False)
    card14 = os.path.join(d14, "CARD")
    check("card with a camera history sealed, sidecar and quarantine written",
          res14.fully_verified and os.path.isdir(os.path.join(card14, "ascmhl_camera"))
          and any(n.endswith(".mhl") for n in os.listdir(card14)), str(res14.warnings))
    ref_verify = [os.path.join(HERE, ".venv/bin/ascmhl-debug"), "verify", card14]
    r = subprocess.run(ref_verify, capture_output=True, text=True, cwd=HERE)
    check("reference verify passes: our own sidecar and ascmhl_camera/ are ignored",
          r.returncode == 0, r.stdout + r.stderr)
    gen14 = os.path.join(card14, "ascmhl", max(
        n for n in os.listdir(os.path.join(card14, "ascmhl")) if n.endswith(".mhl")))
    r = subprocess.run([os.path.join(HERE, ".venv/bin/ascmhl-debug"), "xsd-schema-check", gen14],
                       capture_output=True, text=True, cwd=HERE)
    check("generation with the new ignore patterns is XSD-valid", r.returncode == 0,
          r.stdout + r.stderr)
    # A .mhl that is card content stays checked: a bare "*.mhl" would hide it.
    with open(os.path.join(card14, "DCIM/SUB/nested.mhl"), "ab") as f:
        f.write(b"y")
    r = subprocess.run(ref_verify, capture_output=True, text=True, cwd=HERE)
    check("reference verify still catches a changed .mhl that is card content",
          r.returncode != 0, r.stdout + r.stderr)

    print("[15] fast-mode copies are never sealed, so trust can't be inherited")
    d8 = os.path.join(base, "D8")
    os.makedirs(d8)
    res10 = engine.offload(src, [d8], label="CARD", verify_mode="fast", source_reread=False)
    gen10 = mhl.write_ascmhl(os.path.join(d8, "CARD"), res10.files)
    v11 = mhl.write_mhl_v11(os.path.join(d8, "CARD"), res10.files, res10.started_at, res10.finished_at)
    check("fast-mode files not sealed into ASC MHL", gen10 is None, str(gen10))
    check("fast-mode files not sealed into legacy MHL", v11 is None, str(v11))
    rot = os.path.join(d8, "CARD/CLIPS/A001_C001.braw")
    st8 = os.stat(rot)
    with open(rot, "r+b") as f:
        f.seek(500)
        f.write(b"\x00" * 16)
    os.utime(rot, ns=(st8.st_mtime_ns, st8.st_mtime_ns))
    rot_hash = hasher.hash_file(rot, ["xxh64"])["xxh64"]
    res11 = engine.offload(src, [d8], label="CARD", source_reread=False)
    good11 = os.path.join(d8, "CARD/CLIPS/A001_C001_2.braw")
    check("post-fast corruption is caught, never inherited as trusted",
          res11.attestation()["files_trusted_from_prior_generations"] == 0
          and any("A001_C001.braw" in w and "damaged" in w for w in res11.warnings),
          str(res11.warnings))
    check("the card's good clip is saved beside the damaged one, which is left as found",
          res11.ok and os.path.isfile(good11)
          and hasher.hash_file(good11, ["xxh64"])["xxh64"]
          == hasher.hash_file(os.path.join(src, "CLIPS/A001_C001.braw"), ["xxh64"])["xxh64"]
          and hasher.hash_file(rot, ["xxh64"])["xxh64"] == rot_hash, str(res11.errors))

    # HFS+ keeps whole seconds, so a copy's time lands as floor(source).
    # Same size, that time and other bytes is still named as damage; a time
    # a second off is an ordinary older file.
    src15h = os.path.join(base, "CARD15H")
    make_card(src15h, {"CLIPS/H.MOV": 8192})
    mt15h = 1_700_000_000_250_000_000
    os.utime(os.path.join(src15h, "CLIPS/H.MOV"), ns=(mt15h, mt15h))
    said15h = {}
    for tag, dest_mt in (("floor", mt15h - 250_000_000), ("older", mt15h - 1_250_000_000)):
        d15h = os.path.join(base, f"D15H{tag}")
        os.makedirs(os.path.join(d15h, "CARD15H", "CLIPS"))
        there = os.path.join(d15h, "CARD15H", "CLIPS", "H.MOV")
        with open(there, "wb") as f:
            f.write(os.urandom(8192))
        os.utime(there, ns=(dest_mt, dest_mt))
        said15h[tag] = engine.offload(src15h, [d15h], label="CARD15H",
                                      source_reread=False).warnings
    check("a whole-second copy time with other bytes is named as damage",
          any("has the same size and date as the card's file" in w for w in said15h["floor"]),
          str(said15h["floor"]))
    check("a copy a second older is not called damaged",
          not any("damaged" in w for w in said15h["older"]), str(said15h["older"]))

    print("[16] unreadable source file fails cleanly (writer-sentinel deadlock regression)")
    locked = os.path.join(src, "CLIPS/LOCKED.braw")
    with open(locked, "wb") as f:
        f.write(os.urandom(256 * 1024))
    os.chmod(locked, 0)
    d9 = os.path.join(base, "D9")
    os.makedirs(d9)
    t0 = time.time()
    res12 = engine.offload(src, [d9], label="CARD", source_reread=False)
    elapsed = time.time() - t0
    os.chmod(locked, 0o644)
    os.remove(locked)
    check("source-read failure completes within 30s (no deadlock)",
          elapsed < 30 and not res12.ok, f"{elapsed:.1f}s")
    check("no partial or final file committed for the unreadable source",
          not os.path.exists(os.path.join(d9, "CARD/CLIPS/LOCKED.braw")))

    print("[16b] a file still changing on the card is not reported as a card read fault")
    src16b, d16b = os.path.join(base, "CARD16B"), os.path.join(base, "D16B")
    os.makedirs(d16b)
    make_card(src16b, {"A.mov": 4096, "B.mov": 4096})
    real_copy16b = engine._copy_one
    def _touch16b(source_file, entry, *args, **kwargs):
        if entry.rel_path == "A.mov":
            os.utime(source_file, ns=(entry.mtime_ns + 5_000_000_000,) * 2)
        if entry.rel_path == "B.mov":
            return None, {}, OSError(5, "Input/output error"), {
                "writers_nocache": True, "writers_flush": True}
        return real_copy16b(source_file, entry, *args, **kwargs)
    events16b = []
    try:
        engine._copy_one = _touch16b
        res16b = engine.offload(src16b, [d16b], label="CARD16B", source_reread=False,
                                event=events16b.append)
    finally:
        engine._copy_one = real_copy16b
    a16b = [e for e in res16b.errors if e.startswith("A.mov")]
    check("a changed file still fails, says so plainly, and shows no errno",
          not res16b.ok and len(a16b) == 1 and "changed on the card" in a16b[0]
          and "Errno" not in a16b[0]
          and not os.path.exists(os.path.join(d16b, "CARD16B", "A.mov")), str(res16b.errors))
    check("a real read fault still reads as one",
          any(e.startswith("B.mov: source read failed: [Errno 5]") for e in res16b.errors),
          str(res16b.errors))

    print("[17] pure continuation attests honestly (no phantom re-read)")
    # Round-13 finding 7: the ENGINE must have sealed the successful rows of
    # the partially failed job itself — no manual write_ascmhl allowed here,
    # it would mask a regression in engine-side failed-job sealing.
    check("engine sealed the good rows of the partially failed job",
          any(os.sep + "ascmhl" + os.sep in m for m in res12.manifests),
          str(res12.manifests))
    res13 = engine.offload(src, [d9], label="CARD")
    att13 = res13.attestation()
    check("all files trusted, zero copied", all(f.skipped for f in res13.files) or
          att13["files_trusted_from_prior_generations"] > 0)
    check("pure-trust run honestly reports zero source reads",
          att13["source_read_count"] == 0, str(att13["source_read_count"]))
    check("pure continuation never grants safe-to-wipe", not att13["safe_to_wipe_source"])
    check("unverified trust is an explicit wipe blocker",
          any("prior-generation trust" in b for b in att13["safe_to_wipe_blockers"]),
          str(att13["safe_to_wipe_blockers"]))

    print("[17b] top-up run: trust blocks wipe until re-verified this run")
    make_card(src, {"CLIPS/TOPUP17.braw": 64 * 1024})
    res13b = engine.offload(src, [d9], label="CARD")
    att13b = res13b.attestation()
    check("top-up copies the new file and trusts the priors",
          res13b.ok and att13b["files_trusted_from_prior_generations"] > 0,
          str(att13b))
    check("mixed continuation still blocked from wipe by unverified trust",
          not att13b["safe_to_wipe_source"]
          and any("prior-generation trust" in b
                  for b in att13b["safe_to_wipe_blockers"]),
          str(att13b["safe_to_wipe_blockers"]))
    res13c = engine.offload(src, [d9], label="CARD", reverify_existing=True)
    att13c = res13c.attestation()
    check("reverify-existing re-reads priors and clears the trust blocker",
          att13c["files_trusted_from_prior_generations"] == 0
          and not any("prior-generation trust" in b
                      for b in att13c["safe_to_wipe_blockers"]),
          str(att13c["safe_to_wipe_blockers"]))

    print("[17d] macOS system litter at a volume root never blocks the scan")
    src17d = os.path.join(base, "CARD17D")
    make_card(src17d, {"CLIPS/A001.mov": 64 * 1024})
    sysdir = os.path.join(src17d, ".DocumentRevisions-V100")
    os.makedirs(sysdir)
    os.chmod(sysdir, 0)  # permission-protected, like the real thing
    try:
        entries17d, _dirs17d, _warn17d = engine.scan_source(src17d)
        check("protected OS system dir is pruned, not walked into",
              [e.rel_path for e in entries17d] == ["CLIPS/A001.mov"],
              str([e.rel_path for e in entries17d]))
    finally:
        os.chmod(sysdir, 0o755)

    print("[17e] an unreadable REAL directory refuses with its actual reason")
    realdir = os.path.join(src17d, "LOCKED_FOOTAGE")
    os.makedirs(realdir)
    os.chmod(realdir, 0)
    try:
        engine.scan_source(src17d)
        check("unreadable non-junk directory still fails closed", False)
    except RuntimeError as e:
        check("unreadable non-junk directory still fails closed",
              "LOCKED_FOOTAGE" in str(e), str(e))
    finally:
        os.chmod(realdir, 0o755)
    import subprocess as _sp
    r17e = _sp.run(
        [sys.executable,
         "-m", "dumptruck.cli", "inspect", src17d],
        capture_output=True, text=True,
        cwd=HERE)
    os.chmod(realdir, 0)
    try:
        r17e2 = _sp.run(
            [sys.executable,
             "-m", "dumptruck.cli", "inspect", src17d],
            capture_output=True, text=True,
            cwd=HERE)
        obj17e = json.loads(r17e2.stdout.strip().splitlines()[-1])
        check("inspect refusal is protocol JSON naming the real reason",
              r17e2.returncode == 1 and obj17e.get("protocol") == 3
              and "LOCKED_FOOTAGE" in obj17e.get("error", ""),
              r17e2.stdout[:200] + r17e2.stderr[:200])
    finally:
        os.chmod(realdir, 0o755)
    check("healthy source still inspects clean after the refusal",
          r17e.returncode == 0 and '"error"' not in r17e.stdout,
          r17e.stdout[:200])

    print("[17c] empty source refuses to report success")
    src_empty = os.path.join(base, "CARD_EMPTY17")
    os.makedirs(src_empty)
    try:
        engine.offload(src_empty, [d9], label="EMPTYCARD17")
        check("empty source refused, never a green job", False)
    except RuntimeError as e:
        check("empty source refused, never a green job",
              "no copyable files" in str(e), str(e))
        check("a truly empty card keeps the empty-card wording",
              "card is empty" in str(e), str(e))
    for kind17c in ("symlink", "fifo"):
        src17c = os.path.join(base, f"CARD_SKIPONLY_{kind17c}")
        d17c = os.path.join(base, f"D_SKIPONLY_{kind17c}")
        os.makedirs(os.path.join(src17c, "DCIM")), os.makedirs(d17c)
        target17c = os.path.join(base, f"target17c_{kind17c}.mov")
        open(target17c, "wb").write(b"x" * 64)
        if kind17c == "symlink":
            os.symlink(target17c, os.path.join(src17c, "DCIM", "A.MOV"))
        else:
            os.mkfifo(os.path.join(src17c, "DCIM", "A.MOV"))
        try:
            engine.offload(src17c, [d17c], label=f"SKIPONLY{kind17c.upper()}")
            check(f"a card holding only a {kind17c} is refused with the skip reason", False)
        except RuntimeError as e:
            check(f"a card holding only a {kind17c} is refused with the skip reason",
                  "no copyable files" in str(e) and "skipped" in str(e)
                  and "card is empty" not in str(e) and os.listdir(d17c) == [], str(e))

    print("[17f] a 0-byte clip copies with one warning and changes no verdict")
    att17f = {}
    for with_empty in (False, True):
        tag = "E" if with_empty else "N"
        src17f = os.path.join(base, f"CARD17F{tag}")
        files17f = {"DCIM/A001C002.MOV": 4096, "DCIM/sidecar.XML": 0}
        if with_empty:
            files17f["DCIM/A001C001.MOV"] = 0
        make_card(src17f, files17f)
        dests17f = [os.path.join(base, f"D17F{tag}A"), os.path.join(base, f"D17F{tag}B")]
        for d in dests17f:
            os.makedirs(d)
        evs17f = []
        r17f = engine.offload(src17f, dests17f, label="CARD17F", source_reread=False,
                              event=evs17f.append)
        att17f[with_empty] = r17f.attestation()
        check("receipt and completion event count empty camera clips and ignore sidecars",
              att17f[with_empty]["empty_clip_count"] == int(with_empty)
              and [e.get("empty_clip_count") for e in evs17f if e.get("event") == "job_done"]
              == [int(with_empty)])
        if with_empty:
            warned17f = [e["message"] for e in evs17f if e.get("event") == "source_warning"]
            check("the app gets the count before copying starts",
                  [e.get("empty_clip_count") for e in evs17f if e.get("event") == "source_warning"] == [1])
            check("one warning names the empty clip and not the empty sidecar",
                  len(warned17f) == 1 and "1 clip on this card is empty" in warned17f[0]
                  and "A001C001.MOV" in warned17f[0] and "sidecar.XML" not in warned17f[0]
                  and "dump" not in warned17f[0].lower(), str(warned17f))
            check("the empty clip copies and verifies at both drives, nothing left behind",
                  r17f.ok and r17f.uncopied_source_objects == 0
                  and not r17f.source_grew_after_scan
                  and all(os.path.getsize(os.path.join(d, "CARD17F", "DCIM", "A001C001.MOV")) == 0
                          for d in dests17f), str(r17f.errors))
    check("the empty clip leaves the clear-card verdict and its reasons unchanged",
          att17f[True]["safe_to_wipe_source"] == att17f[False]["safe_to_wipe_source"]
          and [b.replace("D17FE", "D17FN") for b in att17f[True]["safe_to_wipe_blockers"]]
          == att17f[False]["safe_to_wipe_blockers"],
          f"{att17f[True]['safe_to_wipe_blockers']} vs {att17f[False]['safe_to_wipe_blockers']}")

    print("[18] chain laundering refused: tampered generation is never re-blessed")
    d10 = os.path.join(base, "D10")
    os.makedirs(d10)
    res14 = engine.offload(src, [d10], label="CARD", source_reread=False)
    mhl.write_ascmhl(os.path.join(d10, "CARD"), res14.files)
    mdir = os.path.join(d10, "CARD", "ascmhl")
    gen_file = next(os.path.join(mdir, n) for n in os.listdir(mdir) if n.endswith(".mhl"))
    with open(gen_file, "r+b") as f:
        f.seek(300)
        b = f.read(1)
        f.seek(300)
        f.write(b"Z" if b != b"Z" else b"Q")
    probs = mhl.verify_chain(os.path.join(d10, "CARD"))
    check("tamper detected by verify_chain", any("C4 MISMATCH" in p for p in probs), str(probs))
    make_card(src, {"CLIPS/A001_C009.braw": 128 * 1024})
    res15 = engine.offload(src, [d10], label="CARD", source_reread=False)
    check("tampered history grants ZERO trust",
          res15.attestation()["files_trusted_from_prior_generations"] == 0)
    try:
        mhl.write_ascmhl(os.path.join(d10, "CARD"), res15.files)
        check("resealing over tampered chain refused", False)
    except RuntimeError:
        check("resealing over tampered chain refused", True)
    probs2 = mhl.verify_chain(os.path.join(d10, "CARD"))
    check("tamper evidence PRESERVED after refused reseal",
          any("C4 MISMATCH" in p for p in probs2), str(probs2))
    os.remove(os.path.join(src, "CLIPS/A001_C009.braw"))

    print("[19] verify-before-commit: a failed checksum never reaches the final path")
    d11 = os.path.join(base, "D11")
    os.makedirs(d11)
    real_cold = engine._cold_hash
    engine._cold_hash = lambda path, result=None, **kw: "deadbeefdeadbeef"  # force mismatch
    try:
        res16 = engine.offload(src, [d11], label="CARD", source_reread=False)
    finally:
        engine._cold_hash = real_cold
    check("forced mismatch fails the job", not res16.ok)
    check("nothing committed to final paths, no partials left",
          not os.path.exists(os.path.join(d11, "CARD/CLIPS/A001_C001.braw"))
          and not any(".dumptruck-partial-" in n
                      for _d, _s, fs in os.walk(os.path.join(d11, "CARD")) for n in fs))

    print("[19b] a copy that cannot be read back is not called a checksum mismatch")
    import contextlib as _ctx19b
    import io as _io19b
    from dumptruck import cli as _cli19b
    d11b = os.path.join(base, "D11B")
    os.makedirs(d11b)
    events19b = []
    def _cold_eio19b(path, result=None, **kw):
        if ".dumptruck-partial-" in os.fsdecode(path):
            raise OSError(5, "Input/output error")
        return real_cold(path, result, **kw)
    engine._cold_hash = _cold_eio19b
    try:
        res19b = engine.offload(src, [d11b], label="CARD", source_reread=False,
                                event=events19b.append)
    finally:
        engine._cold_hash = real_cold
    failed19b = [e for e in events19b if e["event"] == "verification_failed"]
    check("a read-back fault carries its error in verification_failed",
          not res19b.ok and failed19b and all(e["error"] for e in failed19b),
          str(failed19b)[:300])
    err19b = _io19b.StringIO()
    with _ctx19b.redirect_stderr(err19b):
        _cli19b._make_printer(False)(failed19b[0])
        _cli19b._make_printer(False)(dict(failed19b[0], error=None))
    check("the CLI says VERIFY READ FAILED for a read fault and keeps CHECKSUM MISMATCH",
          "VERIFY READ FAILED" in err19b.getvalue().splitlines()[0]
          and "CHECKSUM MISMATCH" in err19b.getvalue().splitlines()[1], err19b.getvalue())
    src19c, d19c = os.path.join(base, "CARD19C"), os.path.join(base, "D19C")
    make_card(src19c, {"A.mov": 4096})
    make_card(os.path.join(d19c, "CARD19C"), {"A.mov": 1000})
    events19c = []
    def _cold_unreadable19c(path, result=None, **kw):
        if os.fsdecode(path) == "A.mov":
            raise OSError(5, "Input/output error")
        return real_cold(path, result, **kw)
    engine._cold_hash = _cold_unreadable19c
    try:
        engine.offload(src19c, [d19c], label="CARD19C", source_reread=False,
                       event=events19c.append)
    finally:
        engine._cold_hash = real_cold
    check("an unreadable same-named file says so in its name_collision reason",
          [e.get("reason") for e in events19c if e["event"] == "name_collision"]
          == ["unreadable"], str(events19c)[:400])

    print("[20] trusted copy diverging from current source is caught")
    d12, d13 = os.path.join(base, "D12"), os.path.join(base, "D13")
    os.makedirs(d12), os.makedirs(d13)
    res17 = engine.offload(src, [d12], label="CARD", source_reread=False)
    mhl.write_ascmhl(os.path.join(d12, "CARD"), res17.files)
    victim_src = os.path.join(src, "CLIPS/A001_C003.braw")
    stv = os.stat(victim_src)
    with open(victim_src, "r+b") as f:
        f.seek(100)
        f.write(b"\xff" * 8)  # same size, new content
    os.utime(victim_src, ns=(stv.st_mtime_ns, stv.st_mtime_ns))  # same mtime
    res18 = engine.offload(src, [d12, d13], label="CARD", source_reread=False)
    check("divergence between trusted copy and current source fails loudly",
          not res18.ok and any("earlier copy no longer matches" in e for e in res18.errors))

    print("[21] vanished destination root is refused (never recreated on the boot disk)")
    ghost = os.path.join(base, "GHOST_DEST")  # never created
    try:
        engine.offload(src, [ghost], label="CARD", source_reread=False)
        check("nonexistent dest root refused", False)
    except RuntimeError as e:
        check("nonexistent dest root refused", "does not exist" in str(e), str(e))
    check("refused root was not created", not os.path.exists(ghost))

    print("[21b] a pulled card or drive stops the copy once, with one plain reason")
    real_copy21_k = engine._copy_one
    files21_k = {f"{n}.mov": 64 * 1024 for n in "ABCDEF"}
    # Card pulled after file 2 of 6.
    src21_k, d21_k = os.path.join(base, "CARD21P"), os.path.join(base, "D21P")
    os.makedirs(d21_k)
    make_card(src21_k, files21_k)
    calls21_k, events21_k = {"n": 0}, []
    def _pull_card21k(*args, **kwargs):
        calls21_k["n"] += 1
        out = real_copy21_k(*args, **kwargs)
        if calls21_k["n"] == 2:
            shutil.rmtree(src21_k)
        return out
    try:
        engine._copy_one = _pull_card21k
        res21_k = engine.offload(src21_k, [d21_k], label="CARD21P", source_reread=False,
                                 event=events21_k.append)
    finally:
        engine._copy_one = real_copy21_k
    removed21_k = [e for e in res21_k.errors if "card was removed" in e]
    check("a pulled card gives one plain error and stops reading",
          len(removed21_k) == 1 and "file 3 of 6" in removed21_k[0] and calls21_k["n"] == 3
          and sum(e["event"] == "file_failed" for e in events21_k) == 1,
          f"calls={calls21_k['n']} {res21_k.errors}")
    check("every card file is still accounted for after the pull",
          len(res21_k.files) == 6
          and [f.outcome() for f in res21_k.files][:2] == ["verified", "verified"]
          and all(f.dest_status.get(os.path.join(d21_k, "CARD21P")) == "failed"
                  for f in res21_k.files[2:]),
          str([(f.rel_path, f.dest_status) for f in res21_k.files]))
    check("files verified before the pull are still sealed, and the job is not SAFE",
          any(os.sep + "ascmhl" + os.sep in m for m in res21_k.manifests)
          and not res21_k.ok and not res21_k.attestation()["safe_to_wipe_source"],
          str(res21_k.manifests))
    # One of two drives turns read-only at file 3 of 6.
    src21b_k = os.path.join(base, "CARD21B")
    d21a_k, d21f_k = os.path.join(base, "D21A"), os.path.join(base, "D21F")
    os.makedirs(d21a_k), os.makedirs(d21f_k)
    make_card(src21b_k, files21_k)
    calls21b_k, specs21b_k, events21b_k = {"n": 0}, [], []
    def _fill_drive21k(*args, **kwargs):
        calls21b_k["n"] += 1
        specs21b_k.append([s[0] for s in args[2]])
        hashes, staged, src_err, flags = real_copy21_k(*args, **kwargs)
        if calls21b_k["n"] == 3:
            for df, (err, tmp, leaf) in list(staged.items()):
                if df.startswith(d21f_k + os.sep):
                    staged[df] = (OSError(30, "Read-only file system"), tmp, leaf)
        return hashes, staged, src_err, flags
    try:
        engine._copy_one = _fill_drive21k
        res21b_k = engine.offload(src21b_k, [d21a_k, d21f_k], label="CARD21B",
                                  source_reread=False, event=events21b_k.append)
    finally:
        engine._copy_one = real_copy21_k
    cr21a_k, cr21f_k = os.path.join(d21a_k, "CARD21B"), os.path.join(d21f_k, "CARD21B")
    full21_k = [e for e in res21b_k.errors if "stopped accepting files" in e]
    check("a read-only drive is reported once and not tried again",
          len(full21_k) == 1 and "read-only" in full21_k[0]
          and sum(e["event"] == "source_warning" and "stopped accepting" in e["message"]
                  for e in events21b_k) == 1
          and all(not any(df.startswith(d21f_k + os.sep) for df in s)
                  for s in specs21b_k[3:])
          and not any(os.path.exists(os.path.join(cr21f_k, f"{n}.mov")) for n in "CDEF"),
          f"{res21b_k.errors} {specs21b_k}")
    check("the other drive still gets every file, sealed",
          all(f.dest_status.get(cr21a_k) == "verified" for f in res21b_k.files)
          and len(res21b_k.files) == 6
          and any(m.startswith(cr21a_k + os.sep + "ascmhl") for m in res21b_k.manifests),
          str([f.dest_status for f in res21b_k.files]) + str(res21b_k.manifests))
    # Both drives unplugged at file 3 of 6: the card is not read for nothing.
    src21c_k = os.path.join(base, "CARD21C")
    d21x_k, d21y_k = os.path.join(base, "D21X"), os.path.join(base, "D21Y")
    os.makedirs(d21x_k), os.makedirs(d21y_k)
    make_card(src21c_k, files21_k)
    calls21c_k = {"n": 0}
    def _unplug21k(*args, **kwargs):
        calls21c_k["n"] += 1
        if calls21c_k["n"] == 3:
            os.rename(d21x_k, d21x_k + "-gone")
            os.rename(d21y_k, d21y_k + "-gone")
        hashes, staged, src_err, flags = real_copy21_k(*args, **kwargs)
        if calls21c_k["n"] >= 3:
            for df, (err, tmp, leaf) in list(staged.items()):
                staged[df] = (OSError(5, "Input/output error"), tmp, leaf)
        return hashes, staged, src_err, flags
    try:
        engine._copy_one = _unplug21k
        res21c_k = engine.offload(src21c_k, [d21x_k, d21y_k], label="CARD21C",
                                  source_reread=False)
    finally:
        engine._copy_one = real_copy21_k
    check("with every drive gone the card is not read to the end",
          calls21c_k["n"] == 3 and len(res21c_k.files) == 6
          and sum("stopped accepting files" in e and "unplugged" in e
                  for e in res21c_k.errors) == 2
          and not res21c_k.ok,
          f"calls={calls21c_k['n']} {res21c_k.errors}")

    print("[21c] a destination folder that cannot be opened is described by its cause")
    real_leaf21c = engine._secure_leaf_fd
    for code21c, expect21c in ((5, "stopped responding"), (20, "became a symlink")):
        src21c2 = os.path.join(base, f"CARD21E{code21c}")
        d21c2 = os.path.join(base, f"D21E{code21c}")
        os.makedirs(d21c2)
        make_card(src21c2, {"A.mov": 4096, "SUB/B.mov": 4096})
        cr21c2 = os.path.join(d21c2, f"CARD21E{code21c}")
        def _leaf21c(root_fd, rel_dir, _cr=cr21c2, _code=code21c):
            if rel_dir == "SUB" and os.path.isdir(_cr):
                st_root, st_fd = os.stat(_cr), os.fstat(root_fd)
                if (st_root.st_dev, st_root.st_ino) == (st_fd.st_dev, st_fd.st_ino):
                    raise OSError(_code, os.strerror(_code))
            return real_leaf21c(root_fd, rel_dir)
        try:
            engine._secure_leaf_fd = _leaf21c
            res21c2 = engine.offload(src21c2, [d21c2], label=f"CARD21E{code21c}",
                                     source_reread=False)
        finally:
            engine._secure_leaf_fd = real_leaf21c
        lines21c = [e for e in res21c2.errors if "SUB/B.mov" in e]
        check(f"errno {code21c} on a destination folder reads as '{expect21c}'",
              not res21c2.ok and lines21c and all(expect21c in e for e in lines21c)
              and (code21c != 5 or not any("symlink" in e for e in res21c2.errors)),
              str(res21c2.errors))

    print("[22] a dying event sink mid-loop still drains the verify workers (no hang)")
    d14 = os.path.join(base, "D14")
    os.makedirs(d14)
    import threading as _threading
    before_threads = {t.ident for t in _threading.enumerate()}
    calls = {"n": 0}
    def _bomb(evt):
        if evt.get("event") == "file_started":
            calls["n"] += 1
            if calls["n"] >= 2:
                raise RuntimeError("sink died")
    try:
        engine.offload(src, [d14], label="CARD", source_reread=False, event=_bomb)
        check("dying sink propagates", False)
    except RuntimeError:
        check("dying sink propagates", True)
    time.sleep(0.5)
    leaked = [t for t in _threading.enumerate()
              if t.ident not in before_threads and t.is_alive()
              and "_VerifyCommitWorker" in type(t).__name__]
    check("no verify worker outlives the failed job", not leaked, str(leaked))

    print("[23] worker never demotes a committed copy when file_done emission dies")
    d15 = os.path.join(base, "D15")
    os.makedirs(d15)
    def _done_bomb(evt):
        if evt.get("event") == "file_done":
            raise RuntimeError("done sink died")
    res19 = engine.offload(src, [d15], label="CARD", source_reread=False, event=_done_bomb)
    check("job records the emission failures instead of dying",
          any("event emission failed" in e for e in res19.errors), str(res19.errors)[:300])
    check("committed copies stay verified on disk despite the dying sink",
          os.path.exists(os.path.join(d15, "CARD/CLIPS/A001_C001.braw"))
          and any(st == "verified"
                  for fr in res19.files for st in fr.dest_status.values()),
          str([fr.dest_status for fr in res19.files])[:300])

    print("[24] symlink planted inside a card folder is refused before any write")
    d16 = os.path.join(base, "D16")
    os.makedirs(os.path.join(d16, "CARD"))
    os.symlink(os.path.join(src, "CLIPS"), os.path.join(d16, "CARD", "CLIPS"))
    try:
        engine.offload(src, [d16], label="CARD", source_reread=False)
        check("dest symlink to source refused", False)
    except RuntimeError as e:
        check("dest symlink to source refused", "symlink inside the card folder" in str(e), str(e))
    check("source untouched by the refused job",
          not any(".dumptruck" in n for n in os.listdir(os.path.join(src, "CLIPS"))))

    print("[25] source names that collide on case-insensitive destinations are refused")
    real_scan = engine.scan_source
    def _colliding_scan(root):
        entries, dirs, warns = real_scan(root)
        if entries and root == os.path.abspath(src):
            import copy as _copy
            twin = _copy.copy(entries[0])
            twin.rel_path = entries[0].rel_path.swapcase()
            entries = entries + [twin]
        return entries, dirs, warns
    engine.scan_source = _colliding_scan
    d17 = os.path.join(base, "D17")
    os.makedirs(d17)
    try:
        engine.offload(src, [d17], label="CARD", source_reread=False)
        check("case-colliding source names refused", False)
    except RuntimeError as e:
        check("case-colliding source names refused", "collide" in str(e), str(e))
    finally:
        engine.scan_source = real_scan

    print("[26] destination volume swapped mid-job voids the whole destination")
    d18 = os.path.join(base, "D18")
    os.makedirs(d18)
    cr18 = os.path.join(d18, "CARD")
    swapped = {"done": False}
    def _swapper(evt):
        # After the first file finishes, replace the card root with a fresh
        # directory at the same path (new inode = a different mounted volume).
        if evt.get("event") == "file_done" and not swapped["done"]:
            swapped["done"] = True
            os.rename(cr18, cr18 + ".oldvol")
            for dp, _ds, _fs in os.walk(cr18 + ".oldvol"):
                os.makedirs(cr18 + os.path.relpath(dp, cr18 + ".oldvol").lstrip("."),
                            exist_ok=True)
            os.makedirs(os.path.join(cr18, "CLIPS"), exist_ok=True)
    res20 = engine.offload(src, [d18], label="CARD", source_reread=False, event=_swapper)
    check("mid-job root swap fails the job",
          not res20.ok and any("changed during the job" in e for e in res20.errors),
          str(res20.errors)[:300])
    check("swapped root recorded for manifest refusal",
          cr18 in res20.identity_failed_roots, str(res20.identity_failed_roots))
    check("swap can never be safe to wipe",
          not res20.attestation()["safe_to_wipe_source"])

    print("[27] overlapping multi-store devices never count as independent copies")
    d19a, d19b = os.path.join(base, "D19A"), os.path.join(base, "D19B")
    os.makedirs(d19a), os.makedirs(d19b)
    res21 = engine.offload(src, [d19a, d19b], label="CARD", source_reread=True)
    check("two-dest offload verified", res21.fully_verified, str(res21.errors)[:200])
    from dumptruck import macio as _macio
    # attestation() consumes the pinned-lifetime SNAPSHOT (round-10 fix), so
    # topology is simulated by editing the snapshot, not the live resolver.
    cr21a, cr21b = os.path.join(d19a, "CARD"), os.path.join(d19b, "CARD")
    res21.physical_stores_by_root = {cr21a: frozenset({"disk4", "disk5"}),
                                     cr21b: frozenset({"disk4", "disk6"})}
    att_overlap = res21.attestation()
    res21.physical_stores_by_root = {cr21a: frozenset({"disk4"}),
                                     cr21b: frozenset({"disk6"})}
    att_disjoint = res21.attestation()
    check("shared physical store collapses to ONE device (no wipe)",
          att_overlap["distinct_physical_devices"] == 1
          and not att_overlap["safe_to_wipe_source"], str(att_overlap))
    check("disjoint stores still count as two devices",
          att_disjoint["distinct_physical_devices"] == 2, str(att_disjoint))
    # K212: a destination on the source card's own disk goes with the card.
    res21.physical_stores_by_root = {cr21a: frozenset({"disk4"}),
                                     cr21b: frozenset({"disk5"})}
    res21.source_stores = frozenset({"disk4"})
    att_on_src = res21.attestation()
    check("destination on the source's disk is not a separate copy",
          att_on_src["distinct_physical_devices"] == 1
          and att_on_src["copies_on_source_disk"] == 1
          and not att_on_src["safe_to_wipe_source"]
          and any("same physical disk as the source" in b
                  for b in att_on_src["safe_to_wipe_blockers"]), str(att_on_src))
    res21.source_stores = _macio.UNKNOWN_DEVICE
    att_src_unknown = res21.attestation()
    check("unknown source disk leaves the device count alone",
          att_src_unknown["distinct_physical_devices"] == 2, str(att_src_unknown))
    # A source on a network share and a copy sent to a share are one store.
    saved21 = (dict(res21.physical_stores_by_root), set(res21.counted_shares),
               dict(res21.network_roots), res21.source_stores)
    try:
        res21.physical_stores_by_root = {cr21a: _macio.UNKNOWN_DEVICE,
                                         cr21b: frozenset({"disk5"})}
        res21.counted_shares = {cr21a}
        res21.network_roots = {cr21a: "//nas/share"}
        res21.source_stores = _macio.UNKNOWN_DEVICE
        att_share_dest = res21.attestation()
        res21.source_stores = engine.NETWORK_SHARE_STORES
        att_share_both = res21.attestation()
    finally:
        (res21.physical_stores_by_root, res21.counted_shares,
         res21.network_roots, res21.source_stores) = saved21
    check("a share copy counts when the source is not on a share",
          att_share_dest["distinct_physical_devices"] == 2, str(att_share_dest))
    check("a share copy is not a separate copy from a source on a share",
          att_share_both["distinct_physical_devices"] == 1
          and att_share_both["copies_on_source_disk"] == 0
          and any("source is on a network share" in b for b in att_share_both["safe_to_wipe_blockers"])
          and not att_share_both["safe_to_wipe_source"], str(att_share_both))
    real_stores212 = _macio.physical_stores
    try:
        vol212 = os.path.join(base, "K212VOL")
        make_card(os.path.join(vol212, "DCIM"), {"A.mov": 4096})
        os.makedirs(os.path.join(vol212, "BACKUP"))
        other212 = os.path.join(base, "K212OTHER")
        os.makedirs(other212)
        _macio.physical_stores = lambda p: (frozenset({"disk4"}) if "K212VOL" in p
                                            else frozenset({"disk5"}))
        res212 = engine.offload(os.path.join(vol212, "DCIM"),
                                [os.path.join(vol212, "BACKUP"), other212],
                                label="CARD", source_reread=False)
        att212 = res212.attestation()
        check("offload records the source's disk and withholds SAFE for a copy on it",
              res212.ok and res212.source_stores == frozenset({"disk4"})
              and att212["distinct_physical_devices"] == 1
              and not att212["safe_to_wipe_source"], str(att212))
    finally:
        _macio.physical_stores = real_stores212
    print("[27b] attestation never re-resolves live paths after the run")
    real_stores = _macio.physical_stores
    try:
        # A post-run mount swap changes what the PATH resolves to — the
        # attestation must not care (it reads only the pinned snapshot).
        _macio.physical_stores = lambda p: frozenset({"diskSWAPPED_A"}) \
            if "D19A" in p else frozenset({"diskSWAPPED_B"})
        att_swapped = res21.attestation()
    finally:
        _macio.physical_stores = real_stores
    check("post-run resolver changes cannot alter the attested topology",
          att_swapped["distinct_physical_devices"]
          == att_disjoint["distinct_physical_devices"], str(att_swapped))

    print("[28] verify: a directory symlink hiding content makes the card incomplete")
    mhl.write_ascmhl(os.path.join(d19a, "CARD"), res21.files)
    outside = os.path.join(base, "OUTSIDE_TREE")
    os.makedirs(outside)
    with open(os.path.join(outside, "UNSEALED.MOV"), "wb") as f:
        f.write(b"x" * 1024)
    os.symlink(outside, os.path.join(d19a, "CARD", "EXTRA_TREE"))
    code, out = run_verify(os.path.join(d19a, "CARD"))
    check("dir symlink fails cold verify completeness", code != 0, out.strip()[:300])
    os.remove(os.path.join(d19a, "CARD", "EXTRA_TREE"))
    code, out = run_verify(os.path.join(d19a, "CARD"))
    check("clean again after removing the symlink", code == 0, out.strip()[:300])

    print("[29] generation 10000 is a real generation, not an invisible one")
    gen_dir = os.path.join(base, "GEN10K", mhl.ASCMHL_DIR)
    os.makedirs(gen_dir)
    for name in ("0001_CARD_2026-01-01_000000Z.mhl", "10000_CARD_2026-01-01_000001Z.mhl"):
        with open(os.path.join(gen_dir, name), "w") as f:
            f.write("<hashlist/>")
    gens = mhl._generations(gen_dir)
    check("five-digit generation is seen by the chain/verifier",
          [g[0] for g in gens] == [1, 10000], str(gens))

    print("[30] file appearing at the final path AFTER adjudication is never overwritten")
    d20 = os.path.join(base, "D20")
    os.makedirs(d20)
    planted = {}
    def _planter(evt):
        if evt.get("event") == "file_started" and not planted:
            target = os.path.join(d20, "CARD", evt["path"])
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as f:
                f.write(b"PLANTED-DIFFERENT-CONTENT")
            planted["path"] = target
    res22 = engine.offload(src, [d20], label="CARD", source_reread=False, event=_planter)
    check("post-adjudication appearance fails the job as a collision",
          not res22.ok and any("appeared at the destination" in e for e in res22.errors),
          str(res22.errors)[:300])
    check("planted file preserved bit-for-bit",
          open(planted["path"], "rb").read() == b"PLANTED-DIFFERENT-CONTENT")

    print("[31] destination subdir swapped for a symlink MID-JOB fails loudly")
    d21 = os.path.join(base, "D21")
    os.makedirs(d21)
    swapped2 = {"done": False}
    def _mid_swapper(evt):
        # After preflight passed (first file streaming), redirect CLIPS/ back
        # at the source — the round-7 TOCTOU that manufactured fake copies.
        if evt.get("event") == "file_started" and not swapped2["done"]:
            swapped2["done"] = True
            victim_dir = os.path.join(d21, "CARD", "CLIPS")
            shutil.rmtree(victim_dir, ignore_errors=True)
            os.symlink(os.path.join(src, "CLIPS"), victim_dir)
    res23 = engine.offload(src, [d21], label="CARD", source_reread=False, event=_mid_swapper)
    check("mid-job symlink swap fails the job",
          not res23.ok and not res23.attestation()["safe_to_wipe_source"],
          str(res23.errors)[:300])
    check("no partials or writes leaked into the SOURCE through the link",
          not any("dumptruck-partial" in n for n in os.listdir(os.path.join(src, "CLIPS"))))

    print("[32] uncopyable object appearing mid-job blocks wipe authorization")
    # Two devices, so only the late object can be what blocks the wipe; [8] has the safe control.
    d22, d22b = os.path.join(base, "D22"), os.path.join(base, "D22B")
    os.makedirs(d22), os.makedirs(d22b)
    late = {"done": False}
    def _late_symlink(evt):
        if evt.get("event") == "file_started" and not late["done"]:
            late["done"] = True
            os.symlink("/etc/hosts", os.path.join(src, "LATE_LINK"))
    real_stores32 = engine.macio.physical_stores
    try:
        engine.macio.physical_stores = lambda p: (frozenset({"disk32b"}) if "D22B" in p
                                                  else frozenset({"disk32a"}))
        res24 = engine.offload(src, [d22, d22b], label="CARD", source_reread=False,
                               event=_late_symlink)
        att24 = res24.attestation()
        check("late uncopyable object flips source_grew_after_scan",
              res24.source_grew_after_scan
              and not att24["safe_to_wipe_source"]
              and any("source tree changed after the initial scan" in b
                      for b in att24["safe_to_wipe_blockers"]),
              str(res24.warnings)[:300] + str(att24["safe_to_wipe_blockers"]))
    finally:
        engine.macio.physical_stores = real_stores32
        os.remove(os.path.join(src, "LATE_LINK"))

    print("[33] source deletion during final-rescan window blocks wipe authorization")
    src33 = os.path.join(base, "CARD33")
    d33a, d33b = os.path.join(base, "D33A"), os.path.join(base, "D33B")
    os.makedirs(d33a), os.makedirs(d33b)
    make_card(src33, {"ONLY.mov": 256 * 1024})
    deleted33 = {"done": False}
    def _delete_after_reread(evt):
        if evt.get("event") == "source_reread_progress" and not deleted33["done"]:
            deleted33["done"] = True
            os.remove(os.path.join(src33, "ONLY.mov"))
    real_stores33 = _macio.physical_stores
    try:
        _macio.physical_stores = lambda p: (frozenset({"disk33a"})
                                             if "D33A" in p else frozenset({"disk33b"}))
        # This exercises the end-of-job re-read window, so the second read
        # must not have been overlapped with the copy.
        os.environ["DUMPTRUCK_OVERLAP_REREAD"] = "0"
        res33 = engine.offload(src33, [d33a, d33b], label="CARD33",
                               event=_delete_after_reread)
        att33 = res33.attestation()
    finally:
        os.environ.pop("DUMPTRUCK_OVERLAP_REREAD", None)
        _macio.physical_stores = real_stores33
    check("deleted source file marks the tree changed and refuses wipe",
          deleted33["done"] and res33.source_grew_after_scan
          and not att33["safe_to_wipe_source"], str(res33.warnings)[:300])

    print("[34] an unchained generation is QUARANTINED, never blessed; sealing resumes")
    src34, d34 = os.path.join(base, "CARD34"), os.path.join(base, "D34")
    os.makedirs(d34)
    make_card(src34, {"A.mov": 64 * 1024})
    res34a = engine.offload(src34, [d34], label="CARD34", source_reread=False)
    cr34 = os.path.join(d34, "CARD34")
    gen34 = next(m for m in res34a.manifests if "/ascmhl/" in m)
    rogue34 = os.path.join(os.path.dirname(gen34),
                           "9999_CARD34_2026-08-19_000000Z.mhl")
    shutil.copyfile(gen34, rogue34)
    make_card(src34, {"B.mov": 64 * 1024})
    # The ENGINE's in-lifetime seal must quarantine the orphan and resume.
    res34b = engine.offload(src34, [d34], label="CARD34", source_reread=False)
    gen34b = next((m for m in res34b.manifests if "/ascmhl/" in m), None)
    check("sealing resumes after quarantining the orphan (was: refused forever)",
          gen34b is not None
          and any("set aside incomplete ASC MHL manifest" in w for w in res34b.warnings),
          str(res34b.warnings)[:300])
    mhl_dir34 = os.path.dirname(gen34)
    check("orphan preserved as evidence, never blessed, chain stays clean",
          any(".unchained.quarantine" in n for n in os.listdir(mhl_dir34))
          and mhl.verify_chain(cr34) == [],
          str(mhl.verify_chain(cr34)) + " / " + str(os.listdir(mhl_dir34)))

    print("[35] only root ascmhl is quarantined; nested media folders are copied")
    src35, d35 = os.path.join(base, "CARD35"), os.path.join(base, "D35")
    os.makedirs(d35)
    make_card(src35, {"MEDIA/ascmhl/payload.bin": 4096})
    res35 = engine.offload(src35, [d35], label="CARD35", source_reread=False)
    check("nested ascmhl payload is copied and represented as media",
          any(f.rel_path == "MEDIA/ascmhl/payload.bin" for f in res35.files)
          and os.path.isfile(os.path.join(d35, "CARD35/MEDIA/ascmhl/payload.bin")))

    print("[36] camera history preservation never overwrites divergent evidence")
    src36, d36 = os.path.join(base, "CARD36"), os.path.join(base, "D36")
    os.makedirs(d36)
    make_card(src36, {"CLIP.mov": 4096, "ascmhl/camera.mhl": 1024})
    res36a = engine.offload(src36, [d36], label="CARD36", source_reread=False)
    preserved36 = os.path.join(d36, "CARD36", engine.CAMERA_MHL_QUARANTINE,
                               "camera.mhl")
    before36 = open(preserved36, "rb").read()
    with open(os.path.join(src36, "ascmhl/camera.mhl"), "wb") as f:
        f.write(os.urandom(1024))
    res36b = engine.offload(src36, [d36], label="CARD36", source_reread=False)
    check("divergent camera history fails closed and preserves prior bytes",
          res36a.camera_history_failed is False and res36b.camera_history_failed
          and open(preserved36, "rb").read() == before36
          and not res36b.attestation()["safe_to_wipe_source"])

    # K303: camera history spelled ASCMHL/ on a case-insensitive card is the
    # same folder as ascmhl/: preserved as history, never copied as media.
    probe36 = os.path.join(base, "CASEPROBE36")
    os.makedirs(os.path.join(probe36, "ascmhl"))
    if os.path.isdir(os.path.join(probe36, "ASCMHL")):
        src36u, d36u = os.path.join(base, "CARD36U"), os.path.join(base, "D36U")
        os.makedirs(d36u)
        # Same media as the seal below. Substituting a random same-size
        # clip must now fail the incoming history check.
        os.makedirs(src36u)
        shutil.copy2(os.path.join(src36, "CLIP.mov"), src36u)
        shutil.copytree(os.path.join(d36, "CARD36", "ascmhl"),
                        os.path.join(src36u, "ASCMHL"))
        res36u = engine.offload(src36u, [d36u], label="CARD36U", source_reread=False)
        cr36u = os.path.join(d36u, "CARD36U")
        kept36u = os.path.join(cr36u, engine.CAMERA_MHL_QUARANTINE, "ascmhl_chain.xml")
        check("uppercase camera history is not copied as media",
              not any(f.rel_path.split(os.sep)[0].casefold() == "ascmhl"
                      for f in res36u.files), str([f.rel_path for f in res36u.files]))
        check("uppercase camera history is preserved byte for byte",
              os.path.isfile(kept36u) and open(kept36u, "rb").read()
              == open(os.path.join(src36u, "ASCMHL", "ascmhl_chain.xml"), "rb").read())
        check("the card's own history stays valid",
              res36u.ok and mhl.load_validated_history_bound(cr36u)[0] == [],
              str(res36u.errors))

    print("[37] same-second legacy manifests never overwrite a prior delivery")
    v37a = mhl.write_mhl_v11(os.path.join(d35, "CARD35"), res35.files,
                             res35.started_at, res35.finished_at)
    v37b = mhl.write_mhl_v11(os.path.join(d35, "CARD35"), res35.files,
                             res35.started_at, res35.finished_at)
    check("legacy manifest allocator chooses a fresh path",
          v37a != v37b and os.path.isfile(v37a) and os.path.isfile(v37b),
          f"{v37a} vs {v37b}")

    print("[38] chain-valid but malformed history fails closed without escaping")
    src38, d38 = os.path.join(base, "CARD38"), os.path.join(base, "D38")
    os.makedirs(d38)
    make_card(src38, {"A.mov": 4096})
    res38 = engine.offload(src38, [d38], label="CARD38", source_reread=False)
    cr38 = os.path.join(d38, "CARD38")
    gen38 = mhl.write_ascmhl(cr38, res38.files)
    gt38 = ET.parse(gen38)
    ns38 = {"m": mhl.ASCMHL_NS}
    hash38 = gt38.getroot().find("m:hashes/m:hash", ns38)
    hash38.remove(hash38.find("m:path", ns38))
    gt38.write(gen38, encoding="UTF-8", xml_declaration=True)
    chain38 = os.path.join(cr38, mhl.ASCMHL_DIR, "ascmhl_chain.xml")
    ct38 = ET.parse(chain38)
    cns38 = {"c": mhl.ASCMHL_CHAIN_NS}
    for row in ct38.getroot().findall("c:hashlist", cns38):
        if row.findtext("c:path", namespaces=cns38) == os.path.basename(gen38):
            row.find("c:c4", cns38).text = hasher.c4_of_file(gen38)
    ct38.write(chain38, encoding="UTF-8", xml_declaration=True)
    problems38, history38 = mhl.load_validated_history(cr38)
    check("malformed sealed record grants no trust and returns a clean problem",
          bool(problems38) and history38 == {}, str(problems38))

    print("[39] JSON protocol is framed by hello and terminal events")
    src39, d39 = os.path.join(base, "CARD39"), os.path.join(base, "D39")
    home39 = os.path.join(base, "HOME39")
    os.makedirs(d39)
    make_card(src39, {"A.mov": 4096})
    env39 = dict(os.environ, DUMPTRUCK_HOME=home39)
    p39 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src39, d39,
         "--label", "CARD39", "--json", "--no-report", "--no-source-verify"],
        capture_output=True, text=True, cwd=HERE, env=env39)
    events39 = [json.loads(line) for line in p39.stdout.splitlines() if line.strip()]
    check("protocol 3 hello is first and matching offload_complete is last",
          p39.returncode == 0 and events39[0].get("event") == "engine_hello"
          and events39[0].get("protocol") == 3
          and events39[-1].get("event") == "offload_complete"
          and events39[-1].get("protocol") == 3,
          (p39.stdout + p39.stderr)[-500:])
    # Round-13 finding 7: lock down the full intermediate ordering, not just
    # the frame — a reorder of sealing/attestation must fail loudly.
    kinds39 = [e.get("event") for e in events39]
    def _idx39(k):
        return kinds39.index(k) if k in kinds39 else -1
    check("job_done -> attestation -> manifests_written -> offload_complete order",
          0 <= _idx39("job_done") < _idx39("attestation")
          < _idx39("manifests_written") < _idx39("offload_complete"),
          str(kinds39))
    # Uniqueness: first-occurrence indexing alone would tolerate duplicated
    # framing/terminal events (round-14 finding 7).
    check("framing and terminal events occur exactly once",
          all(kinds39.count(k) == 1 for k in
              ("engine_hello", "job_done", "attestation",
               "manifests_written", "offload_complete")),
          str(kinds39))

    print("[39b] job_done stays small on a card with many errors; the receipt keeps all")
    src39b, d39b = os.path.join(base, "CARD39B"), os.path.join(base, "D39B")
    os.makedirs(d39b)
    make_card(src39b, {f"F{n}.mov": 1024 for n in range(5)})
    real_copy39b, real_cap39b = engine._copy_one, engine.JOB_DONE_MESSAGE_CAP
    def _fail_read39b(source_file, entry, *args, **kwargs):
        return None, {}, OSError(5, f"injected read failure {entry.rel_path}"), {
            "writers_nocache": True, "writers_flush": True}
    events39b = []
    try:
        engine._copy_one = _fail_read39b
        engine.JOB_DONE_MESSAGE_CAP = 2
        res39b = engine.offload(src39b, [d39b], label="CARD39B", source_reread=False,
                                event=events39b.append)
    finally:
        engine._copy_one, engine.JOB_DONE_MESSAGE_CAP = real_copy39b, real_cap39b
    done39b = [e for e in events39b if e["event"] == "job_done"]
    _, receipt39b = report.build_report(res39b, res39b.attestation(),
                                        SimpleNamespace(format_name="Generic"), {})
    check("job_done carries the capped list and the true totals",
          len(done39b) == 1 and done39b[0]["errors"] == res39b.errors[:2]
          and done39b[0]["errors_total"] == len(res39b.errors) >= 5
          and done39b[0]["warnings_total"] == len(res39b.warnings),
          str(done39b))
    check("the receipt still lists every error",
          receipt39b["errors"] == res39b.errors, str(receipt39b["errors"])[:300])
    big39b = {"event": "job_done", "errors": ["x" * 170] * 120_000}
    big39b["errors"] = big39b["errors"][:engine.JOB_DONE_MESSAGE_CAP]
    check("a capped job_done line for 120k errors is far under the app's 16 MiB cap",
          len(json.dumps(big39b)) < 1024 * 1024)

    print("[40] camera-history writer failure degrades and never removes from CWD")
    src40, d40 = os.path.join(base, "CARD40"), os.path.join(base, "D40")
    os.makedirs(d40)
    make_card(src40, {"CLIP.mov": 64 * 1024, "ascmhl/camera.mhl": 2048})
    canary40 = os.path.join(base, "camera-history-cwd-canary")
    open(canary40, "wb").write(b"must survive")
    real_copy_one40 = engine._copy_one
    old_cwd40 = os.getcwd()
    def _fail_camera_writer40(source_file, entry, dest_specs, hash_formats, progress,
                              source_fd=None, src_rel=None, staged_out=None, write_watch=None):
        if source_file.startswith(os.path.join(src40, "ascmhl") + os.sep):
            staged = {dest_specs[0][0]:
                      (OSError(5, "injected writer failure"),
                       os.path.basename(canary40), None)}
            return None, staged, OSError(5, "injected source failure"), {
                "writers_nocache": True, "writers_flush": True}
        return real_copy_one40(source_file, entry, dest_specs, hash_formats, progress,
                               source_fd=source_fd, src_rel=src_rel, staged_out=staged_out,
                               write_watch=write_watch)
    try:
        engine._copy_one = _fail_camera_writer40
        os.chdir(base)
        res40 = engine.offload(src40, [d40], label="CARD40", source_reread=False)
    finally:
        os.chdir(old_cwd40)
        engine._copy_one = real_copy_one40
    check("media verified ok despite camera-history failure (no TypeError crash)",
          res40.ok and res40.camera_history_failed
          and any("could not preserve camera MHL history" in w for w in res40.warnings),
          str(res40.errors)[:200] + str(res40.warnings)[:200])
    check("failed camera-history cleanup never resolves a relative temp against CWD",
          open(canary40, "rb").read() == b"must survive")
    check("camera-history failure still blocks wipe",
          not res40.attestation()["safe_to_wipe_source"])

    print("[41] append hashes each generation once; committed rollback is preserved")
    make_card(src34, {"C.mov": 16 * 1024})
    res41 = engine.offload(src34, [d34], label="CARD34", source_reread=False)
    # Custody hashing now flows through mhl._c4_pinned (fd-pinned, round-11
    # finding 2) — count THAT to prove each generation is hashed exactly once.
    real_c4_41 = mhl._c4_pinned
    c4_calls41 = []
    def _count_c4_41(name, dir_fd=None):
        c4_calls41.append(os.path.basename(name))
        return real_c4_41(name, dir_fd=dir_fd)
    try:
        mhl._c4_pinned = _count_c4_41
        mhl.write_ascmhl(cr34, res41.files)
    finally:
        mhl._c4_pinned = real_c4_41
    gens41 = [name for _seq, name in mhl._generations(mhl_dir34)]
    check("C4 append reads every existing generation and the new one exactly once",
          len(c4_calls41) == len(gens41) and sorted(c4_calls41) == sorted(gens41),
          f"calls={c4_calls41}, gens={gens41}")

    make_card(src34, {"D.mov": 16 * 1024})
    res41b = engine.offload(src34, [d34], label="CARD34", source_reread=False)
    real_write_generation41 = mhl._write_generation_locked
    def _raise_after_commit41(*args, **kwargs):
        real_write_generation41(*args, **kwargs)
        raise RuntimeError("injected exception after committed chain update")
    try:
        mhl._write_generation_locked = _raise_after_commit41
        try:
            mhl.write_ascmhl(cr34, res41b.files)
            raised41 = False
        except RuntimeError:
            raised41 = True
    finally:
        mhl._write_generation_locked = real_write_generation41
    chain_names41 = set(mhl._read_chain(os.path.join(mhl_dir34, "ascmhl_chain.xml")))
    check("rollback never deletes a generation already referenced by the committed chain",
          raised41 and chain_names41
          and all(os.path.isfile(os.path.join(mhl_dir34, n)) for n in chain_names41)
          and mhl.verify_chain(cr34) == [], str(mhl.verify_chain(cr34)))

    print("[42] path-based history and free-space reads are identity-bracketed")
    src42, d42 = os.path.join(base, "CARD42"), os.path.join(base, "D42")
    os.makedirs(d42)
    make_card(src42, {"A.mov": 32 * 1024})
    res42a = engine.offload(src42, [d42], label="CARD42", source_reread=False)
    cr42 = os.path.join(d42, "CARD42")
    mhl.write_ascmhl(cr42, res42a.files)
    parked42 = cr42 + ".pinned"
    real_load42 = engine._load_history
    def _swap_after_history42(path, warn=None, root_fd=None):
        history = real_load42(path, warn=warn, root_fd=root_fd)
        os.rename(cr42, parked42)
        os.mkdir(cr42)
        return history
    try:
        engine._load_history = _swap_after_history42
        try:
            engine.offload(src42, [d42], label="CARD42", source_reread=False)
            refused_history42 = False
        except RuntimeError as e:
            refused_history42 = "after reading checksum history" in str(e)
    finally:
        engine._load_history = real_load42
        if os.path.isdir(cr42):
            os.rmdir(cr42)
        if os.path.isdir(parked42):
            os.rename(parked42, cr42)
    check("history path swap is refused after the read; no trusted skip can proceed",
          refused_history42)

    parked42b = cr42 + ".pinned-space"
    real_statvfs42 = engine.os.statvfs
    swapped42 = {"done": False}
    def _swap_during_space42(path):
        out = real_statvfs42(path)
        if path == cr42 and not swapped42["done"]:
            swapped42["done"] = True
            os.rename(cr42, parked42b)
            os.mkdir(cr42)
        return out
    try:
        engine.os.statvfs = _swap_during_space42
        try:
            engine.offload(src42, [d42], label="CARD42", source_reread=False)
            refused_space42 = False
        except RuntimeError as e:
            refused_space42 = "after the free-space check" in str(e)
    finally:
        engine.os.statvfs = real_statvfs42
        if os.path.isdir(cr42):
            os.rmdir(cr42)
        if os.path.isdir(parked42b):
            os.rename(parked42b, cr42)
    check("free-space path swap is refused after the stats return",
          swapped42["done"] and refused_space42)

    print("[43] destination walkers tolerate per-entry disappearance")
    churn43 = os.path.join(base, "CHURN43")
    os.makedirs(os.path.join(churn43, "gone-dir"))
    open(os.path.join(churn43, ".gone-file"), "wb").write(b"x")
    fd43 = os.open(churn43, os.O_RDONLY | os.O_DIRECTORY)
    real_stat43 = engine.os.stat
    def _vanish_stat43(path, *args, **kwargs):
        if path == ".gone-file" and kwargs.get("dir_fd") == fd43:
            try:
                os.remove(os.path.join(churn43, path))
            except FileNotFoundError:
                pass
            raise FileNotFoundError(path)
        return real_stat43(path, *args, **kwargs)
    try:
        engine.os.stat = _vanish_stat43
        engine._assert_no_symlinks_fd(fd43)
        audit_stat_ok43 = True
    except Exception:
        audit_stat_ok43 = False
    finally:
        engine.os.stat = real_stat43
    real_open43 = engine._open_dir_nofollow
    def _vanish_open43(name, dir_fd=None):
        if name == "gone-dir" and dir_fd == fd43:
            try:
                os.rmdir(os.path.join(churn43, name))
            except FileNotFoundError:
                pass
            raise FileNotFoundError(name)
        return real_open43(name, dir_fd=dir_fd)
    try:
        engine._open_dir_nofollow = _vanish_open43
        engine._remove_stale_partials_fd(fd43, re.compile(r"\.dumptruck-partial-\d+-\d+$"),
                                         res40)
        stale_open_ok43 = True
    except Exception:
        stale_open_ok43 = False
    finally:
        engine._open_dir_nofollow = real_open43
        os.close(fd43)
    check("symlink audit skips a file vanished after listdir", audit_stat_ok43)
    check("stale-partial walker skips a directory vanished before recursive open",
          stale_open_ok43)

    print("[44] inspect is protocol-versioned; finalization phase is emitted")
    inspect44 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "inspect", src39],
        capture_output=True, text=True, cwd=HERE, env=env39)
    inspect_obj44 = json.loads(inspect44.stdout)
    check("inspect output requires protocol 3", inspect_obj44.get("protocol") == 3)
    check("post-drain finalizing event is visible to the GUI",
          any(e.get("event") == "finalizing" for e in events39))

    print("[43] source swapped for a symlink to a verified copy voids the re-read proof")
    src43, d43 = os.path.join(base, "CARD43"), os.path.join(base, "D43")
    os.makedirs(d43)
    make_card(src43, {"CLIPS/A.mov": 256 * 1024})
    swapped43 = {"done": False}
    def _swap_source(evt):
        if evt.get("event") == "source_reread_started" and not swapped43["done"]:
            swapped43["done"] = True
            os.rename(src43, src43 + ".real")
            os.symlink(os.path.join(d43, "CARD43"), src43)
    # The swap rides the end-of-job re-read event: run that pass.
    os.environ["DUMPTRUCK_OVERLAP_REREAD"] = "0"
    try:
        res43 = engine.offload(src43, [d43], label="CARD43", event=_swap_source)
    finally:
        os.environ.pop("DUMPTRUCK_OVERLAP_REREAD", None)
    try:
        check("re-read against a swapped source fails the job",
              swapped43["done"] and not res43.ok
              and any("source changed" in e for e in res43.errors),
              str(res43.errors)[:300])
        check("swapped source can never be safe to wipe",
              not res43.attestation()["safe_to_wipe_source"])
    finally:
        os.remove(src43)
        os.rename(src43 + ".real", src43)

    print("[44] symlinked custody files are refused")
    src44, d44 = os.path.join(base, "CARD44"), os.path.join(base, "D44")
    os.makedirs(d44)
    make_card(src44, {"A.mov": 64 * 1024})
    res44 = engine.offload(src44, [d44], label="CARD44", source_reread=False)
    cr44 = os.path.join(d44, "CARD44")
    gen44 = mhl.write_ascmhl(cr44, res44.files)
    aside44 = os.path.join(base, "EXTERNAL_COPY.mhl")
    shutil.copyfile(gen44, aside44)
    os.remove(gen44)
    os.symlink(aside44, gen44)
    probs44 = mhl.verify_chain(cr44)
    check("a symlinked generation is never valid custody",
          probs44 != [], str(probs44)[:200])
    os.remove(gen44)
    shutil.copyfile(aside44, gen44)
    check("restored regular file verifies clean again", mhl.verify_chain(cr44) == [])

    print("[45] duplicate chain rows are custody corruption, not a merge")
    chain44 = os.path.join(cr44, mhl.ASCMHL_DIR, "ascmhl_chain.xml")
    ct45 = ET.parse(chain44)
    root45 = ct45.getroot()
    ns45 = {"c": mhl.ASCMHL_CHAIN_NS}
    row45 = root45.find("c:hashlist", ns45)
    root45.append(row45)  # exact duplicate row
    ct45.write(chain44, encoding="UTF-8", xml_declaration=True)
    probs45 = mhl.verify_chain(cr44)
    check("duplicate chain rows refuse validation",
          any("unreadable" in p for p in probs45), str(probs45)[:200])

    print("[46] camera history vanishing mid-job closes both wipe gates")
    src46, d46 = os.path.join(base, "CARD46"), os.path.join(base, "D46")
    os.makedirs(d46)
    make_card(src46, {"CLIP.mov": 64 * 1024, "ascmhl/camera.mhl": 512})
    gone46 = {"done": False}
    def _vanish_history(evt):
        if evt.get("event") == "file_done" and not gone46["done"]:
            gone46["done"] = True
            shutil.rmtree(os.path.join(src46, "ascmhl"))
    res46 = engine.offload(src46, [d46], label="CARD46", source_reread=False,
                           event=_vanish_history)
    check("vanished camera history sets BOTH gates",
          gone46["done"] and res46.camera_history_failed
          and res46.source_grew_after_scan
          and not res46.attestation()["safe_to_wipe_source"],
          f"cam_failed={res46.camera_history_failed} grew={res46.source_grew_after_scan}")

    print("[46b] a verified copy deleted or replaced before sealing is not attested")
    src46b = os.path.join(base, "CARD46B")
    make_card(src46b, {"DCIM/100/A.MOV": 1024, "DCIM/100/B.MOV": 4 * 1024 * 1024})
    for how in ("deleted", "replaced"):
        d1, d2 = os.path.join(base, f"D46B1{how}"), os.path.join(base, f"D46B2{how}")
        os.makedirs(d1), os.makedirs(d2)
        victim = os.path.join(d2, "CARD", "DCIM", "100", "A.MOV")
        hit = {"done": False}
        def _tamper(evt, victim=victim, how=how, hit=hit):
            if (evt.get("event") == "file_done" and evt.get("path") == "DCIM/100/A.MOV"
                    and not hit["done"]):
                hit["done"] = True
                os.remove(victim)
                if how == "replaced":
                    with open(victim, "wb") as f:
                        f.write(os.urandom(1024))
        res46b = engine.offload(src46b, [d1, d2], label="CARD", source_reread=False,
                                event=_tamper)
        fa = next(f for f in res46b.files if f.rel_path == "DCIM/100/A.MOV")
        cr1, cr2 = os.path.join(d1, "CARD"), os.path.join(d2, "CARD")
        check(f"copy {how} before sealing fails that destination only",
              hit["done"] and not res46b.ok and fa.dest_status.get(cr2) == "failed"
              and fa.dest_status.get(cr1) == "verified"
              and any("A.MOV" in e and cr2 in e for e in res46b.errors),
              f"{fa.dest_status} {res46b.errors}")
        gens = sorted(g for g in res46b.manifests
                      if g.startswith(cr2) and g.endswith(".mhl") and mhl.ASCMHL_DIR in g)
        text = open(gens[-1], encoding="utf-8").read() if gens else ""
        block = next((b for b in text.split("<hash>") if "DCIM/100/A.MOV" in b), "")
        check(f"copy {how} before sealing is not sealed as original or verified",
              block and 'action="original"' not in block and 'action="verified"' not in block,
              block[:300])

    # A file trusted from an earlier run that then goes missing is a failed
    # file in the receipt and report, not "skipped (already offloaded)".
    d1c, d2c = os.path.join(base, "D46B1cont"), os.path.join(base, "D46B2cont")
    os.makedirs(d1c), os.makedirs(d2c)
    engine.offload(src46b, [d1c, d2c], label="CARD", source_reread=False)
    victim_c = os.path.join(d2c, "CARD", "DCIM", "100", "A.MOV")
    hit_c = {"done": False}
    def _tamper_c(evt):
        if (evt.get("event") == "file_skipped_duplicate"
                and evt.get("path") == "DCIM/100/A.MOV" and not hit_c["done"]):
            hit_c["done"] = True
            os.remove(victim_c)
    res46c = engine.offload(src46b, [d1c, d2c], label="CARD", source_reread=False,
                            event=_tamper_c)
    fc = next(f for f in res46c.files if f.rel_path == "DCIM/100/A.MOV")
    check("an already-offloaded file that went missing is reported failed, not skipped",
          hit_c["done"] and not res46c.ok and fc.outcome() == "failed" and not fc.skipped,
          f"{hit_c} ok={res46c.ok} outcome={fc.outcome()} {fc.dest_status}")

    # A file already on the drive that matched by content, then rewritten at
    # the same size before sealing, is not sealed under the old checksum.
    d1m, d2m = os.path.join(base, "D46B1match"), os.path.join(base, "D46B2match")
    os.makedirs(d1m), os.makedirs(os.path.join(d2m, "CARD", "DCIM", "100"))
    victim_m = os.path.join(d2m, "CARD", "DCIM", "100", "A.MOV")
    shutil.copy2(os.path.join(src46b, "DCIM", "100", "A.MOV"), victim_m)
    hit_m = {"done": False}
    def _tamper_m(evt):
        if (evt.get("event") == "file_skipped_content_match"
                and evt.get("path") == "DCIM/100/A.MOV" and not hit_m["done"]):
            hit_m["done"] = True
            with open(victim_m, "r+b") as f:
                f.write(os.urandom(1024))
            st_m = os.stat(victim_m)
            os.utime(victim_m, ns=(st_m.st_atime_ns, st_m.st_mtime_ns + 2_000_000_000))
    res46m = engine.offload(src46b, [d1m, d2m], label="CARD", source_reread=False,
                            event=_tamper_m)
    fm = next(f for f in res46m.files if f.rel_path == "DCIM/100/A.MOV")
    check("a content-matched file rewritten at the same size before sealing fails",
          hit_m["done"] and not res46m.ok
          and fm.dest_status.get(os.path.join(d2m, "CARD")) == "failed",
          f"{hit_m} ok={res46m.ok} {fm.dest_status} {res46m.errors}")

    # The same rule for a match found under a numbered name beside a
    # different file of the same name.
    d1n, d2n = os.path.join(base, "D46B1beside"), os.path.join(base, "D46B2beside")
    leaf_n = os.path.join(d2n, "CARD", "DCIM", "100")
    os.makedirs(d1n), os.makedirs(leaf_n)
    with open(os.path.join(leaf_n, "A.MOV"), "wb") as f:
        f.write(os.urandom(1024))  # another clip that has the name
    victim_n = os.path.join(leaf_n, engine._beside_name("A.MOV", 2))
    shutil.copy2(os.path.join(src46b, "DCIM", "100", "A.MOV"), victim_n)
    hit_n = {"done": False}
    def _tamper_n(evt):
        if (evt.get("event") == "file_skipped_content_match"
                and evt.get("path") == "DCIM/100/A.MOV" and not hit_n["done"]):
            hit_n["done"] = True
            with open(victim_n, "r+b") as f:
                f.write(os.urandom(1024))
            st_n = os.stat(victim_n)
            os.utime(victim_n, ns=(st_n.st_atime_ns, st_n.st_mtime_ns + 2_000_000_000))
    res46n = engine.offload(src46b, [d1n, d2n], label="CARD", source_reread=False,
                            event=_tamper_n)
    fn = next(f for f in res46n.files if f.rel_path == "DCIM/100/A.MOV")
    check("a match under a numbered name rewritten before sealing fails too",
          hit_n["done"] and not res46n.ok
          and fn.dest_status.get(os.path.join(d2n, "CARD")) == "failed",
          f"{hit_n} ok={res46n.ok} {fn.dest_status} {fn.dest_names} {res46n.errors}")

    print("[47] a FIFO planted mid-job fails the copy instead of hanging forever")
    # Runs in a KILLABLE child with a hard timeout (round-14: an in-process
    # regression would block this very test before its <30s assertion could
    # execute). The child plants the FIFO inside _copy_one — the pipelined
    # reader outruns event-driven sabotage — then attacks the chain file and
    # the cli-verify hash path, so no blocking open can pass vacuously.
    src47, d47 = os.path.join(base, "CARD47"), os.path.join(base, "D47")
    os.makedirs(d47)
    make_card(src47, {"A.mov": 32 * 1024, "B.mov": 32 * 1024})
    script47 = f'''
import os, sys
sys.path.insert(0, {HERE!r})
from dumptruck import engine, mhl, hasher
src, dst = {src47!r}, {d47!r}
real = engine._copy_one
state = {{"planted": False}}
def plant(source_file, entry, *a, **kw):
    if entry.rel_path == "B.mov" and not state["planted"]:
        state["planted"] = True
        t = os.path.join(src, "B.mov")
        os.remove(t); os.mkfifo(t)
    return real(source_file, entry, *a, **kw)
engine._copy_one = plant
res = engine.offload(src, [dst], label="CARD47", source_reread=False)
print("PLANTED" if state["planted"] else "NOT_PLANTED")
print("OFFLOAD_FAILED_CLOSED" if not res.ok else "OFFLOAD_OK")
card = os.path.join(dst, "CARD47")
chain = os.path.join(card, "ascmhl", "ascmhl_chain.xml")
print("CHAIN_EXISTS" if os.path.isfile(chain) else "NO_CHAIN")
if os.path.isfile(chain):
    os.remove(chain); os.mkfifo(chain)
    print("CHAIN_PROBLEMS" if mhl.verify_chain(card) else "CHAIN_CLEAN")
    os.remove(chain)
media = os.path.join(card, "A.mov")
os.remove(media); os.mkfifo(media)
try:
    hasher.hash_file(media, ["xxh64"])
    print("HASHFILE_ACCEPTED_FIFO")
except OSError:
    print("HASHFILE_REFUSED_FIFO")
'''
    try:
        p47 = subprocess.run([sys.executable, "-c", script47],
                             capture_output=True, text=True, cwd=HERE, timeout=90)
        out47 = p47.stdout
    except subprocess.TimeoutExpired:
        out47 = "TIMEOUT — a blocking open hung the child"
    check("FIFO source fails closed (killable child, hard timeout)",
          "PLANTED" in out47 and "OFFLOAD_FAILED_CLOSED" in out47, out47[:300])
    check("FIFO custody file is a chain problem, not a hang",
          "CHAIN_EXISTS" in out47 and "CHAIN_PROBLEMS" in out47, out47[:300])
    check("cli-verify hash path refuses a FIFO instead of blocking",
          "HASHFILE_REFUSED_FIFO" in out47, out47[:300])

    print("[48] ascmhl/ renamed-and-replaced during sealing voids the seal")
    src48, d48 = os.path.join(base, "CARD48"), os.path.join(base, "D48")
    os.makedirs(d48)
    make_card(src48, {"A.mov": 16 * 1024})
    mdir48 = os.path.join(d48, "CARD48", "ascmhl")
    real_write_gen48 = mhl._write_generation_locked
    def _hijack48(mhl_fd, fname, now, recordable, author, chain_c4s):
        real_write_gen48(mhl_fd, fname, now, recordable, author, chain_c4s)
        # After the seal lands, swap the canonical name to an impostor dir.
        os.rename(mdir48, mdir48 + ".hijacked")
        os.mkdir(mdir48)
    try:
        mhl._write_generation_locked = _hijack48
        res48 = engine.offload(src48, [d48], label="CARD48", source_reread=False)
    finally:
        mhl._write_generation_locked = real_write_gen48
    check("replaced ascmhl/ fails the seal and the job",
          not res48.ok and any("renamed or replaced" in e for e in res48.errors),
          str(res48.errors))
    check("no manifest path reported for the hijacked root",
          not any("CARD48" in m for m in res48.manifests), str(res48.manifests))

    print("[49] chain lock refuses a missing ascmhl descriptor (no CWD lock file)")
    canary49 = os.path.join(base, "CWD49")
    os.makedirs(canary49)
    old_cwd49 = os.getcwd()
    try:
        os.chdir(canary49)
        try:
            mhl._ChainLock(None)
            check("ChainLock(None) raises", False)
        except ValueError:
            check("ChainLock(None) raises", True)
    finally:
        os.chdir(old_cwd49)
    check("no lock file leaked into the CWD",
          not os.path.exists(os.path.join(canary49, ".dumptruck-lock")))

    print("[50] same-size camera-history rewrite between destinations is caught")
    src50 = os.path.join(base, "CARD50")
    d50a, d50b = os.path.join(base, "D50A"), os.path.join(base, "D50B")
    os.makedirs(d50a), os.makedirs(d50b)
    make_card(src50, {"CLIP.mov": 32 * 1024, "ascmhl/camera.mhl": 1024})
    hist50 = os.path.join(src50, "ascmhl", "camera.mhl")
    st50 = os.lstat(hist50)
    real_preserve50 = engine._preserve_camera_history
    calls50 = {"n": 0}
    def _mutating_preserve50(src_history, card_root, root_fd, result, **kwargs):
        snap = real_preserve50(src_history, card_root, root_fd, result, **kwargs)
        calls50["n"] += 1
        if calls50["n"] == 1:
            # Rewrite with DIFFERENT bytes, same size, restored mtime — the
            # metadata-only snapshot missed this entirely (round-13 finding 2).
            with open(hist50, "r+b") as f:
                f.write(b"X" * st50.st_size)
            os.utime(hist50, ns=(st50.st_atime_ns, st50.st_mtime_ns))
        return snap
    try:
        engine._preserve_camera_history = _mutating_preserve50
        res50 = engine.offload(src50, [d50a, d50b], label="CARD50",
                               source_reread=False)
    finally:
        engine._preserve_camera_history = real_preserve50
    check("divergent same-metadata camera history closes the wipe gate",
          calls50["n"] == 2 and res50.camera_history_failed
          and not res50.attestation()["safe_to_wipe_source"],
          f"calls={calls50['n']} cam_failed={res50.camera_history_failed}")

    print("[51] the pinned source descriptor is closed by offload()")
    # Deterministic: capture the EXACT fd the engine pins for the source and
    # assert it is invalid (EBADF) the moment offload() returns. Net
    # /dev/fd counting was environment-dependent (round-14 finding 7).
    src51, d51 = os.path.join(base, "CARD51"), os.path.join(base, "D51")
    os.makedirs(d51)
    make_card(src51, {"A.mov": 8 * 1024})
    captured51 = {}
    real_open_dir51 = engine._open_dir_nofollow
    def _capture51(path, dir_fd=None):
        fd = real_open_dir51(path, dir_fd=dir_fd)
        if dir_fd is None and path == os.path.realpath(src51):
            captured51["fd"] = fd
        return fd
    try:
        engine._open_dir_nofollow = _capture51
        engine.offload(src51, [d51], label="CARD51", source_reread=False)
    finally:
        engine._open_dir_nofollow = real_open_dir51
    closed51 = False
    if "fd" in captured51:
        try:
            os.fstat(captured51["fd"])
        except OSError:
            closed51 = True
    check("source pin fd is EBADF after offload returns",
          "fd" in captured51 and closed51, str(captured51))

    print("[52] a committed ASC generation survives a legacy-manifest failure")
    src52, d52 = os.path.join(base, "CARD52"), os.path.join(base, "D52")
    os.makedirs(d52)
    make_card(src52, {"A.mov": 8 * 1024})
    real_v11_52 = mhl.write_mhl_v11
    def _fail_v11_52(*a, **kw):
        raise OSError(28, "injected ENOSPC during legacy manifest write")
    try:
        mhl.write_mhl_v11 = _fail_v11_52
        res52 = engine.offload(src52, [d52], label="CARD52", source_reread=False)
    finally:
        mhl.write_mhl_v11 = real_v11_52
    check("job fails closed on the legacy write failure",
          not res52.ok and any("manifest write failed" in e for e in res52.errors),
          str(res52.errors))
    check("the sealed ASC generation is still reported in result.manifests",
          any(os.sep + "ascmhl" + os.sep in m for m in res52.manifests),
          str(res52.manifests))
    asc52 = next((m for m in res52.manifests if os.sep + "ascmhl" + os.sep in m), None)
    check("the reported ASC path exists on disk and its chain validates",
          asc52 is not None and os.path.isfile(asc52)
          and mhl.verify_chain(os.path.join(d52, "CARD52")) == [],
          str(asc52))
    # K304: a manifest flush that fails outright is a failed seal; a share
    # that only refuses F_FULLFSYNC still seals.
    import errno as _errno52
    real_flush52, real_write52 = mhl.macio.flush_to_media, mhl._write_atomic
    for case52, result52 in (("hard", (_errno52.EIO, _errno52.EIO)),
                             ("share", (_errno52.ENOTTY, None))):
        in_write52 = {"on": False}
        def _flush52(fd, result52=result52, in_write52=in_write52):
            return result52 if in_write52["on"] else real_flush52(fd)
        def _write52(*a, in_write52=in_write52, **kw):
            in_write52["on"] = True
            try:
                return real_write52(*a, **kw)
            finally:
                in_write52["on"] = False
        src52b = os.path.join(base, "CARD52" + case52)
        d52b = os.path.join(base, "D52" + case52)
        os.makedirs(d52b)
        make_card(src52b, {"A.mov": 8 * 1024})
        try:
            mhl.macio.flush_to_media, mhl._write_atomic = _flush52, _write52
            res52b = engine.offload(src52b, [d52b], label="CARD52", source_reread=False)
        finally:
            mhl.macio.flush_to_media, mhl._write_atomic = real_flush52, real_write52
        kept52b = os.path.isfile(os.path.join(d52b, "CARD52", "A.mov"))
        if case52 == "hard":
            check("a hard manifest flush failure fails the seal and keeps the footage",
                  not res52b.ok and any("manifest write failed" in e for e in res52b.errors)
                  and not res52b.manifests and kept52b,
                  f"{res52b.errors} {res52b.manifests}")
        else:
            check("a share that refuses only F_FULLFSYNC still seals",
                  res52b.ok and res52b.manifests and kept52b,
                  f"{res52b.errors} {res52b.manifests}")
            check("a checksum list whose full flush did not reach the drive "
                  "withholds the flush claim, like footage",
                  not res52b.io_flush_all
                  and not res52b.attestation()["full_flush_before_close"],
                  f"{res52b.io_flush_all} {res52b.flush_failures}")
    # K243: the legacy manifest name is UTC and says so with a Z.
    os.makedirs(os.path.join(base, "D243"))
    res243 = engine.offload(src52, [os.path.join(base, "D243")], label="CARD243", source_reread=False)
    legacy243 = [os.path.basename(m) for m in res243.manifests if os.sep + "ascmhl" + os.sep not in m]
    check("the legacy MHL file name carries a UTC Z marker",
          legacy243 and all(re.match(r"^CARD243_\d{4}-\d{2}-\d{2}_\d{6}Z(_\d+)?\.mhl$", n)
                            for n in legacy243), str(res243.manifests))

    print("[53] ascmhl/ swapped after history load voids a pure continuation")
    src53, d53 = os.path.join(base, "CARD53"), os.path.join(base, "D53")
    os.makedirs(d53)
    make_card(src53, {"A.mov": 16 * 1024})
    res53a = engine.offload(src53, [d53], label="CARD53", source_reread=False)
    card53 = os.path.join(d53, "CARD53")
    mdir53 = os.path.join(card53, "ascmhl")
    real_lvh53 = mhl.load_validated_history_bound
    def _swap_after_load53(card_root, root_fd=None):
        out = real_lvh53(card_root, root_fd=root_fd)
        # Trust has been granted from the loaded history; now replace the
        # custody directory at its canonical name (round-14 finding 1: no
        # recordable rows on a pure continuation meant NO later binding
        # check ever ran).
        if os.path.isdir(mdir53) and not os.path.isdir(mdir53 + ".hijack"):
            os.rename(mdir53, mdir53 + ".hijack")
            os.mkdir(mdir53)
        return out
    try:
        mhl.load_validated_history_bound = _swap_after_load53
        res53b = engine.offload(src53, [d53], label="CARD53", source_reread=False)
    finally:
        mhl.load_validated_history_bound = real_lvh53
    check("pure continuation over a swapped ascmhl/ fails the seal",
          res53a.ok and not res53b.ok
          and any("voided" in e or "replaced" in e for e in res53b.errors),
          str(res53b.errors))
    check("swapped-custody continuation never grants safe-to-wipe",
          not res53b.attestation()["safe_to_wipe_source"])

    print("[54] ascmhl/ swapped between the ASC and legacy writers is caught")
    src54, d54 = os.path.join(base, "CARD54"), os.path.join(base, "D54")
    os.makedirs(d54)
    make_card(src54, {"A.mov": 16 * 1024})
    card54 = os.path.join(d54, "CARD54")
    mdir54 = os.path.join(card54, "ascmhl")
    real_v11_54b = mhl.write_mhl_v11
    def _swap_then_v11_54(card_root, *a, **kw):
        if os.path.isdir(mdir54) and not os.path.isdir(mdir54 + ".hijack"):
            os.rename(mdir54, mdir54 + ".hijack")
            os.mkdir(mdir54)
        return real_v11_54b(card_root, *a, **kw)
    try:
        mhl.write_mhl_v11 = _swap_then_v11_54
        res54 = engine.offload(src54, [d54], label="CARD54", source_reread=False)
    finally:
        mhl.write_mhl_v11 = real_v11_54b
    check("mid-seal ascmhl/ swap fails the job and retracts its manifests",
          not res54.ok and not any("CARD54" in m for m in res54.manifests)
          and any("voided" in e or "replaced" in e for e in res54.errors),
          f"manifests={res54.manifests} errors={res54.errors[:2]}")

    print("[55] report manifest grouping is exact for nested destination roots")
    parent55 = os.path.join(base, "D55")
    child55 = os.path.join(parent55, "nested")
    fake55 = engine.OffloadResult(
        label="CARD55", source=os.path.join(base, "SRC55"),
        destinations=[parent55, child55], started_at=0.0,
        finished_at=1.0, verify_mode="full")
    fake55.manifests = [
        os.path.join(parent55, "CARD55", "ascmhl", "parent_asc.mhl"),
        os.path.join(parent55, "CARD55", "parent_legacy.mhl"),
        os.path.join(child55, "CARD55", "ascmhl", "child_asc.mhl"),
        os.path.join(child55, "CARD55", "child_legacy.mhl"),
    ]
    card55 = type("Card", (), {"format_name": "Generic"})()
    att55 = fake55.attestation()
    doc55, _receipt55 = report.build_report(fake55, att55, card55, {})
    footer55 = doc55.split("manifests written this job: ", 1)[1].split("</div>", 1)[0]
    parent_part55, child_part55 = footer55.split(" · ", 1)
    check("parent footer excludes child manifests",
          "parent_asc.mhl" in parent_part55
          and "parent_legacy.mhl" in parent_part55
          and "child_asc.mhl" not in parent_part55
          and "child_legacy.mhl" not in parent_part55,
          parent_part55)
    check("child footer lists only child manifests",
          "child_asc.mhl" in child_part55
          and "child_legacy.mhl" in child_part55
          and "parent_asc.mhl" not in child_part55,
          child_part55)

    print("[56] hash_file closes its raw fd when fdopen construction fails")
    raw56 = os.path.join(base, "hash56.bin")
    with open(raw56, "wb") as f:
        f.write(b"hash me")
    real_fdopen56 = hasher.os.fdopen
    captured56 = {}
    def _fail_fdopen56(fd, *a, **kw):
        captured56["fd"] = fd
        raise RuntimeError("injected fdopen failure")
    try:
        hasher.os.fdopen = _fail_fdopen56
        try:
            hasher.hash_file(raw56, ["xxh64"])
        except RuntimeError:
            pass
    finally:
        hasher.os.fdopen = real_fdopen56
    closed56 = False
    try:
        os.fstat(captured56["fd"])
    except OSError:
        closed56 = True
    check("hash_file fd is EBADF after fdopen failure", closed56,
          str(captured56))

    print("[57] protocol epoch and wipe-blocker reasons are authoritative")
    check("post-fix engine protocol epoch is 3", PROTOCOL_VERSION == 3,
          str(PROTOCOL_VERSION))
    blockers57 = res53b.attestation().get("safe_to_wipe_blockers", [])
    check("unsafe attestation supplies concrete blocker reasons",
          bool(blockers57) and not res53b.attestation()["safe_to_wipe_source"],
          str(blockers57))

    print("[58] fresh-card ascmhl swap right after the ASC writer returns")
    # Round-15 PR review finding 1: with no trusted history (expected=None),
    # the engine used to establish the binding reference by sampling the
    # canonical name AFTER write_ascmhl returned — a swap in that gap made it
    # adopt the impostor's identity. The identity now comes from INSIDE the
    # chain lock, so the same swap must void the seal.
    src58, d58 = os.path.join(base, "CARD58"), os.path.join(base, "D58")
    os.makedirs(d58)
    make_card(src58, {"A.mov": 16 * 1024})
    card58 = os.path.join(d58, "CARD58")
    mdir58 = os.path.join(card58, "ascmhl")
    real_wab58 = mhl.write_ascmhl_bound
    def _swap_after_write58(card_root, *a, **kw):
        out = real_wab58(card_root, *a, **kw)
        if os.path.isdir(mdir58) and not os.path.isdir(mdir58 + ".hijack"):
            os.rename(mdir58, mdir58 + ".hijack")
            os.mkdir(mdir58)
        return out
    try:
        mhl.write_ascmhl_bound = _swap_after_write58
        res58 = engine.offload(src58, [d58], label="CARD58", source_reread=False)
    finally:
        mhl.write_ascmhl_bound = real_wab58
    check("post-return swap on a FRESH card voids the seal and retracts manifests",
          not res58.ok and not any("CARD58" in m for m in res58.manifests)
          and any("voided" in e or "replaced" in e for e in res58.errors),
          f"ok={res58.ok} manifests={res58.manifests} errors={res58.errors[:2]}")
    check("fresh-card swap never grants safe-to-wipe",
          not res58.attestation()["safe_to_wipe_source"])

    print("[59] every JSON pre-engine refusal ends with a strict v3 terminal")
    src59, d59 = os.path.join(base, "CARD59"), os.path.join(base, "D59")
    os.makedirs(src59), os.makedirs(d59)
    env59 = dict(os.environ)
    env59["DUMPTRUCK_HOME"] = os.path.join(base, "state59")
    p59 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src59, d59,
         "--label", "../BAD", "--json"],
        capture_output=True, text=True, cwd=HERE, env=env59,
    )
    events59 = [json.loads(line) for line in p59.stdout.splitlines() if line.strip()]
    terminal59 = events59[-1] if events59 else {}
    check("invalid-label refusal emits exactly one all-false v3 terminal",
          p59.returncode == 2
          and sum(e.get("event") == "offload_complete" for e in events59) == 1
          and terminal59 == {"event": "offload_complete", "ok": False,
                             "protocol": PROTOCOL_VERSION,
                             "fully_verified": False,
                             "safe_to_wipe_source": False, "safe_to_clear": False},
          f"exit={p59.returncode} events={events59}")
    # K229: an unknown --hash is refused before any card folder or lock is made.
    make_card(src59, {"A.mov": 1024})
    p59h = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src59, d59,
         "--label", "A001", "--json", "--no-report", "--hash", "bogus"],
        capture_output=True, text=True, cwd=HERE, env=env59,
    )
    events59h = [json.loads(line) for line in p59h.stdout.splitlines() if line.strip()]
    check("an unknown --hash is refused before the copy starts",
          p59h.returncode == 2
          and not any(e.get("event") in ("job_started", "file_started") for e in events59h)
          and any(e.get("event") == "job_failed"
                  and "unknown checksum type: bogus" in e.get("error", "") for e in events59h)
          and events59h[-1].get("event") == "offload_complete" and events59h[-1].get("ok") is False
          and not os.path.exists(os.path.join(d59, "A001")),
          f"exit={p59h.returncode} events={events59h}")
    p59k = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src59, d59,
         "--label", "A001", "--json", "--no-report", "--no-source-verify", "--hash", "md5,sha1"],
        capture_output=True, text=True, cwd=HERE, env=env59,
    )
    check("known --hash names still copy", p59k.returncode == 0, p59k.stdout[-300:] + p59k.stderr[-300:])
    p59r = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src59, d59,
         "--label", "Reports", "--json"],
        capture_output=True, text=True, cwd=HERE, env=env59,
    )
    errors59r = [json.loads(line).get("error", "") for line in p59r.stdout.splitlines() if line.strip()]
    check("a reserved card name is refused for that reason, not as a bad path",
          p59r.returncode == 2
          and any("folder Dumptruck uses for its own files" in e for e in errors59r)
          and not any("single folder name" in e for e in errors59r),
          f"exit={p59r.returncode} errors={errors59r}")

    print("[60] rotational admission preserves complete verification and attestation")
    src60 = os.path.join(base, "CARD60")
    d60sa, d60sb = os.path.join(base, "D60SA"), os.path.join(base, "D60SB")
    d60ra, d60rb = os.path.join(base, "D60RA"), os.path.join(base, "D60RB")
    for d in (d60sa, d60sb, d60ra, d60rb):
        os.makedirs(d)
    make_card(src60, {"A.mov": 256 * 1024, "B.mov": 192 * 1024})
    real_stores60 = engine.macio.physical_stores
    real_classify60 = engine._device_is_solid_state
    def _stores60(path):
        if "D60SA" in path or "D60RA" in path:
            return frozenset({"disk60a"})
        if "D60SB" in path or "D60RB" in path:
            return frozenset({"disk60b"})
        return real_stores60(path)
    try:
        engine.macio.physical_stores = _stores60
        with patch.object(engine, "_is_volume_root", return_value=True):
            engine._device_is_solid_state = lambda _device: True
            res60s = engine.offload(src60, [d60sa, d60sb], label="CARD60")
            engine._device_is_solid_state = lambda _device: False
            res60r = engine.offload(src60, [d60ra, d60rb], label="CARD60")
    finally:
        engine.macio.physical_stores = real_stores60
        engine._device_is_solid_state = real_classify60
    proof60s = [(f.rel_path, sorted(f.dest_status.values()), f.hashes)
                for f in res60s.files]
    proof60r = [(f.rel_path, sorted(f.dest_status.values()), f.hashes)
                for f in res60r.files]
    check("rotational deferral produces the same complete wipe-safe attestation",
          res60s.fully_verified and res60r.fully_verified
          and proof60s == proof60r
          and {k: v for k, v in res60s.attestation().items() if k != "verify_schedule"}
          == {k: v for k, v in res60r.attestation().items() if k != "verify_schedule"}
          and res60r.attestation()["safe_to_wipe_source"],
          f"ssd={res60s.attestation()} rotational={res60r.attestation()}")

    print("[61] one rotational device never mixes copy writes and verify reads")
    src61 = os.path.join(base, "CARD61")
    d61a, d61b = os.path.join(base, "D61A"), os.path.join(base, "D61B")
    os.makedirs(d61a), os.makedirs(d61b)
    make_card(src61, {"A.mov": 256 * 1024, "B.mov": 256 * 1024,
                      "C.mov": 256 * 1024})
    real_stores61 = engine.macio.physical_stores
    real_classify61 = engine._device_is_solid_state
    real_copy61 = engine._copy_one
    real_cold61 = engine._cold_hash
    observed61 = {"writes": 0, "verify": 0, "max_verify": 0,
                  "reads": 0, "overlaps": 0}
    observed_lock61 = threading.Lock()
    def _copy_observed61(*args, **kwargs):
        with observed_lock61:
            observed61["writes"] += 1
        try:
            return real_copy61(*args, **kwargs)
        finally:
            with observed_lock61:
                observed61["writes"] -= 1
    def _cold_observed61(path, *args, **kwargs):
        staged = ".dumptruck-partial-" in os.fsdecode(path)
        if not staged:
            return real_cold61(path, *args, **kwargs)
        with observed_lock61:
            observed61["reads"] += 1
            observed61["overlaps"] += int(observed61["writes"] > 0)
            observed61["verify"] += 1
            observed61["max_verify"] = max(
                observed61["max_verify"], observed61["verify"])
        try:
            time.sleep(0.01)
            return real_cold61(path, *args, **kwargs)
        finally:
            with observed_lock61:
                observed61["verify"] -= 1
    try:
        engine.macio.physical_stores = lambda _path: frozenset({"disk61"})
        engine._device_is_solid_state = lambda _device: False
        engine._copy_one = _copy_observed61
        engine._cold_hash = _cold_observed61
        res61 = engine.offload(src61, [d61a, d61b], label="CARD61",
                               source_reread=False)
    finally:
        engine.macio.physical_stores = real_stores61
        engine._device_is_solid_state = real_classify61
        engine._copy_one = real_copy61
        engine._cold_hash = real_cold61
    check("shared rotational governor defers and serializes every verify read",
          res61.fully_verified and observed61["reads"] == 6
          and observed61["overlaps"] == 0 and observed61["max_verify"] == 1,
          str(observed61))

    print("[62] classification failure retains solid-state overlap")
    src62, d62 = os.path.join(base, "CARD62"), os.path.join(base, "D62")
    os.makedirs(d62)
    make_card(src62, {"A.mov": 256 * 1024, "B.mov": 256 * 1024})
    real_stores62 = engine.macio.physical_stores
    real_classify62 = engine._device_is_solid_state
    def _classification_fails62(_device):
        raise OSError(5, "injected diskutil failure")
    try:
        engine.macio.physical_stores = lambda _path: frozenset({"disk62"})
        engine._device_is_solid_state = _classification_fails62
        probe_root62 = os.path.join(d62, "CARD62")
        governor62 = engine._VerifyAdmissionGovernor(
            [probe_root62], {probe_root62: frozenset({"disk62"})})
        fallback_ssd62 = (governor62._stores_by_root[probe_root62] == ()
                          and governor62._locks_by_store == {})
        res62 = engine.offload(src62, [d62], label="CARD62",
                               source_reread=False)
    finally:
        engine.macio.physical_stores = real_stores62
        engine._device_is_solid_state = real_classify62
    check("classification failure falls back to fully overlapped SSD scheduling",
          res62.fully_verified and fallback_ssd62,
          f"fully_verified={res62.fully_verified} fallback_ssd={fallback_ssd62}")

    print("[63] verify terminal is strict v3 and discloses cache-bypass status")
    src63, d63 = os.path.join(base, "CARD63"), os.path.join(base, "D63")
    os.makedirs(d63)
    make_card(src63, {"A.mov": 4096})
    res63 = engine.offload(src63, [d63], label="CARD63", source_reread=False)
    p63 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "verify",
         os.path.join(d63, "CARD63"), "--json"],
        capture_output=True, text=True, cwd=HERE)
    terminal63 = json.loads(p63.stdout.strip().splitlines()[-1])
    check("verify JSON terminal carries exact protocol 3",
          p63.returncode == 0 and terminal63.get("event") == "verify_done"
          and terminal63.get("protocol") == PROTOCOL_VERSION,
          str(terminal63))
    check("verify JSON terminal carries boolean F_NOCACHE status",
          isinstance(terminal63.get("f_nocache"), bool), str(terminal63))
    # K030: verifying the drive instead of the card folder names the card
    # folders inside it, and still fails.
    p63p = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "verify", d63, "--json"],
        capture_output=True, text=True, cwd=HERE)
    terminal63p = json.loads(p63p.stdout.strip().splitlines()[-1])
    problems63p = terminal63p.get("chain_problems", [])
    check("verify on a parent folder fails and names the card folders inside",
          p63p.returncode == 1 and terminal63p.get("passed") == 0
          and "no ascmhl/ generations found" in problems63p
          and any(p.startswith("this folder holds card folders (CARD63)") for p in problems63p),
          str(terminal63p))

    print("[64] escaping manifest paths are rejected, never omitted")
    cr64 = os.path.join(d63, "CARD63")
    gen64 = next(m for m in res63.manifests if "/ascmhl/" in m)
    gt64 = ET.parse(gen64)
    path64 = gt64.getroot().find("m:hashes/m:hash", {"m": mhl.ASCMHL_NS})
    path64.find("m:path", {"m": mhl.ASCMHL_NS}).text = "../ESCAPE.mov"
    gt64.write(gen64, encoding="UTF-8", xml_declaration=True)
    chain64 = os.path.join(cr64, mhl.ASCMHL_DIR, "ascmhl_chain.xml")
    ct64 = ET.parse(chain64)
    cns64 = {"c": mhl.ASCMHL_CHAIN_NS}
    for row64 in ct64.getroot().findall("c:hashlist", cns64):
        if row64.findtext("c:path", namespaces=cns64) == os.path.basename(gen64):
            row64.find("c:c4", cns64).text = hasher.c4_of_file(gen64)
    ct64.write(chain64, encoding="UTF-8", xml_declaration=True)
    p64 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "verify", cr64, "--json"],
        capture_output=True, text=True, cwd=HERE)
    terminal64 = json.loads(p64.stdout.strip().splitlines()[-1])
    check("escaping manifest path fails verification with a visible problem",
          p64.returncode == 1 and terminal64.get("protocol") == PROTOCOL_VERSION
          and terminal64.get("passed") == 0
          and any("escaping or malformed" in p for p in terminal64.get("chain_problems", [])),
          str(terminal64))

    print("[64b] a badly damaged card still gives a verify terminal the app can read")
    import contextlib as _ctx64b
    import io as _io64b
    from dumptruck import cli as _cli64b
    names64b = [f"A001_C{i:05d}/A001_C{i:05d}_000001.dng" for i in range(30000)]
    term64b = _cli64b._verify_done(missing=names64b, new=["CLIP\x07.mov", "\udcff.mov"])
    line64b = json.dumps(term64b).encode("utf-8")
    check("30,000 missing names fit the app's 1 MiB line with the true count",
          len(line64b) < 1024 * 1024 and term64b["missing_count"] == 30000
          and 0 < len(term64b["missing"]) < 30000
          and term64b["missing"] == names64b[:len(term64b["missing"])],
          f"bytes={len(line64b)} shown={len(term64b['missing'])}")
    check("control characters and undecodable bytes never reach the app",
          term64b["new_count"] == 2
          and all(s and all(ord(c) >= 0x20 and not 0xD800 <= ord(c) <= 0xDFFF for c in s)
                  for s in term64b["new"]), str(term64b["new"]))
    huge64b = ["é" * 4096 + str(i) for i in range(3000)]
    worst64b = _cli64b._verify_done(failed=huge64b, missing=huge64b, new=huge64b,
                                    unverifiable=huge64b, chain_problems=["x" * 40000] * 50)
    check("long non-ASCII names in every list still fit one line, items under 16 KiB",
          len(json.dumps(worst64b).encode("utf-8")) < 1024 * 1024
          and all(len(s.encode("utf-8")) <= 16 * 1024
                  for k in ("failed", "missing", "new", "unverifiable", "chain_problems")
                  for s in worst64b[k]),
          str(len(json.dumps(worst64b))))
    real_hist64b = mhl.load_validated_history_bound
    problems64b = [f"generation {i} failed its chain check " + "y" * 900 for i in range(40)]
    out64b = _io64b.StringIO()
    try:
        mhl.load_validated_history_bound = lambda *_a, **_k: (list(problems64b), {}, None)
        with _ctx64b.redirect_stdout(out64b):
            rc64b = _cli64b.cmd_verify(SimpleNamespace(folder=cr64, json=True,
                                                       allow_new=False))
    finally:
        mhl.load_validated_history_bound = real_hist64b
    chain64b = json.loads(out64b.getvalue().strip().splitlines()[-1])
    check("many chain problems stay separate items instead of one joined string",
          rc64b == 1 and chain64b["chain_problems"] == problems64b
          and chain64b["chain_problems_count"] == 40,
          str(chain64b.get("chain_problems_count")))

    print("[65] nested directory replacement during checksum read fails closed")
    nested65 = os.path.join(base, "PIN65")
    os.makedirs(os.path.join(nested65, "N"))
    with open(os.path.join(nested65, "N", "A.mov"), "wb") as f:
        f.write(os.urandom(64 * 1024))
    rootfd65 = os.open(nested65, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    real_hash65 = hasher._hash_open_fd
    swapped65 = {"done": False}
    def swap_nested65(*args, **kwargs):
        if not swapped65["done"]:
            swapped65["done"] = True
            os.rename(os.path.join(nested65, "N"), os.path.join(nested65, "N.real"))
            os.mkdir(os.path.join(nested65, "N"))
            with open(os.path.join(nested65, "N", "A.mov"), "wb") as f:
                f.write(b"replacement")
        return real_hash65(*args, **kwargs)
    try:
        hasher._hash_open_fd = swap_nested65
        try:
            hasher.hash_file_at(rootfd65, "N/A.mov", ["xxh64"])
            nested_failed65 = False
        except OSError:
            nested_failed65 = True
    finally:
        hasher._hash_open_fd = real_hash65
        os.close(rootfd65)
    check("nested replacement is detected after descriptor-pinned read",
          swapped65["done"] and nested_failed65)

    print("[66] wrap report rejects malformed receipt files and schemas")
    wr66 = os.path.join(base, "WRAP66")
    os.makedirs(wr66)
    # Corrupt JSON
    bad_json66 = os.path.join(wr66, "bad_syntax.receipt.json")
    with open(bad_json66, "w") as f:
        f.write("{ invalid json")
    try:
        report.load_and_validate_receipt(bad_json66)
        bad_json_caught = False
    except ValueError:
        bad_json_caught = True
    check("corrupted JSON receipt is rejected", bad_json_caught)

    # Missing required keys (missing job_id / label / verdict / attestation)
    missing_keys66 = os.path.join(wr66, "missing_keys.receipt.json")
    with open(missing_keys66, "w") as f:
        json.dump({"label": "CARD_A"}, f)
    try:
        report.load_and_validate_receipt(missing_keys66)
        missing_keys_caught = False
    except ValueError:
        missing_keys_caught = True
    check("receipt missing required fields is rejected", missing_keys_caught)

    # Empty file
    empty66 = os.path.join(wr66, "empty.receipt.json")
    with open(empty66, "w") as f:
        pass
    try:
        report.load_and_validate_receipt(empty66)
        empty_caught = False
    except ValueError:
        empty_caught = True
    check("empty receipt file is rejected", empty_caught)

    # Directory passed instead of file
    try:
        report.load_and_validate_receipt(wr66)
        dir_caught = False
    except ValueError:
        dir_caught = True
    check("directory path as receipt is rejected", dir_caught)

    print("[67] wrap report neutralizes HTML injection across all metadata fields")
    wr67 = os.path.join(base, "WRAP67")
    os.makedirs(wr67)
    xss_payload = "<script>alert('pwned')</script><img src=x onerror=alert(1)>"
    xss_receipt67 = {
        "job_id": "XSS-JOB-001",
        "label": f"CARD_XSS_{xss_payload}",
        "source": f"/Volumes/SRC_{xss_payload}",
        "destinations": [f"/Volumes/DEST_{xss_payload}"],
        "verdict": f"FULLY VERIFIED_{xss_payload}",
        "attestation": {
            "safe_to_wipe_source": True,
            "distinct_physical_devices": 2,
            "independently_verified_destinations": 1,
            "source_read_count": 2,
            "source_reread_consistent": True,
            "write_fd_nocache": True,
            "verify_fd_nocache": True,
            "full_flush_before_close": True,
            "destination_readback": True,
        },
        "files_total": 1,
        "files_copied": 1,
        "bytes_copied": 1024,
        "errors": [f"Error with payload {xss_payload}"],
        "files": [
            {
                "path": f"Clips/{xss_payload}.mov",
                "size": 1024,
                "outcome": "verified",
                "hashes": {"xxh64": "0123456789abcdef"},
                "status": {},
            }
        ],
    }
    xss_path67 = os.path.join(wr67, "xss.receipt.json")
    with open(xss_path67, "w") as f:
        json.dump(xss_receipt67, f)

    doc67, _ = report.build_wrap_report([report.load_and_validate_receipt(xss_path67)])
    check("HTML injection is escaped in output",
          "<script>" not in doc67 and "<img" not in doc67
          and "&lt;script&gt;" in doc67 and "&lt;img" in doc67 and "CARD_XSS_" in doc67)


    print("[68] wrap report rejects duplicate receipts and duplicate job IDs")
    wr68 = os.path.join(base, "WRAP68")
    os.makedirs(wr68)
    valid_receipt68_a = {
        "job_id": "JOB-68-DUP",
        "label": "CARD_68_A",
        "source": "/Volumes/CARD_A",
        "destinations": ["/Volumes/DEST_1"],
        "verdict": "FULLY VERIFIED",
        "attestation": {"safe_to_wipe_source": True},
        "files_total": 1, "files_copied": 1, "bytes_copied": 2048,
        "files": [{"path": "A.mov", "size": 2048, "outcome": "verified", "hashes": {"xxh64": "1111111111111111"}}],
    }
    valid_receipt68_b = {
        "job_id": "JOB-68-DUP",
        "label": "CARD_68_B",
        "source": "/Volumes/CARD_B",
        "destinations": ["/Volumes/DEST_1"],
        "verdict": "FULLY VERIFIED",
        "attestation": {"safe_to_wipe_source": True},
        "files_total": 1, "files_copied": 1, "bytes_copied": 4096,
        "files": [{"path": "B.mov", "size": 4096, "outcome": "verified", "hashes": {"xxh64": "2222222222222222"}}],
    }
    path68_a = os.path.join(wr68, "a.receipt.json")
    path68_b = os.path.join(wr68, "b.receipt.json")
    with open(path68_a, "w") as f:
        json.dump(valid_receipt68_a, f)
    with open(path68_b, "w") as f:
        json.dump(valid_receipt68_b, f)

    try:
        report.write_wrap_report([path68_a, path68_a], out_dir=wr68, no_pdf=True)
        dup_path_caught = False
    except ValueError:
        dup_path_caught = True
    check("duplicate receipt paths are rejected", dup_path_caught)

    try:
        report.write_wrap_report([path68_a, path68_b], out_dir=wr68, no_pdf=True)
        dup_id_caught = False
    except ValueError:
        dup_id_caught = True
    check("duplicate job_id across receipts is rejected", dup_id_caught)

    print("[69] wrap report guarantees fresh, never-overwritten output names")
    wr69 = os.path.join(base, "WRAP69")
    os.makedirs(wr69)
    valid_receipt69 = {
        "job_id": "JOB-69-FRESH",
        "label": "CARD_69",
        "source": "/Volumes/CARD_69",
        "destinations": ["/Volumes/DEST_1"],
        "verdict": "FULLY VERIFIED",
        "attestation": {"safe_to_wipe_source": True},
        "files_total": 1, "files_copied": 1, "bytes_copied": 1024,
        "files": [{"path": "A.mov", "size": 1024, "outcome": "verified", "hashes": {"xxh64": "3333333333333333"}}],
    }
    path69 = os.path.join(wr69, "card69.receipt.json")
    with open(path69, "w") as f:
        json.dump(valid_receipt69, f)

    res69_1 = report.write_wrap_report([path69], out_dir=wr69, no_pdf=True)
    res69_2 = report.write_wrap_report([path69], out_dir=wr69, no_pdf=True)
    check("sequential wrap reports produce distinct filenames",
          res69_1["html_path"] != res69_2["html_path"] and os.path.exists(res69_1["html_path"]) and os.path.exists(res69_2["html_path"]))

    print("[70] wrap report truth aggregation preserves mixed verdicts without recomputing")
    wr70 = os.path.join(base, "WRAP70")
    os.makedirs(wr70)
    # Card 1: fully verified & safe to wipe
    r70_1 = {
        "job_id": "JOB-70-1",
        "label": "CARD_70_SAFE",
        "source": "/Volumes/CARD_70_1",
        "destinations": ["/Volumes/DEST_1", "/Volumes/DEST_2"],
        "verdict": "FULLY VERIFIED",
        "attestation": {
            "safe_to_wipe_source": True,
            "distinct_physical_devices": 2,
            "independently_verified_destinations": 2,
            "source_reread_consistent": True,
            "destination_readback": True,
        },
        "files_total": 2, "files_copied": 2, "bytes_copied": 10000,
        "files": [
            {"path": "A001.mov", "size": 5000, "outcome": "verified", "hashes": {"xxh64": "aaaaaaaaaaaaaaaa"}},
            {"path": "A002.mov", "size": 5000, "outcome": "verified", "hashes": {"xxh64": "bbbbbbbbbbbbbbbb"}},
        ],
    }
    # Card 2: fast mode / unverified
    r70_2 = {
        "job_id": "JOB-70-2",
        "label": "CARD_70_FAST",
        "source": "/Volumes/CARD_70_2",
        "destinations": ["/Volumes/DEST_1"],
        "verdict": "DESTINATION NOT VERIFIED (fast mode)",
        "attestation": {
            "safe_to_wipe_source": False,
            "distinct_physical_devices": 1,
            "independently_verified_destinations": 1,
            "source_reread_consistent": None,
            "destination_readback": False,
        },
        "files_total": 1, "files_copied": 1, "bytes_copied": 2000,
        "files": [{"path": "B001.mov", "size": 2000, "outcome": "size-only", "hashes": {}}],
    }
    # Card 3: failed copy
    r70_3 = {
        "job_id": "JOB-70-3",
        "label": "CARD_70_FAILED",
        "source": "/Volumes/CARD_70_3",
        "destinations": ["/Volumes/DEST_1"],
        "verdict": "FAILED",
        "attestation": {
            "safe_to_wipe_source": False,
            "distinct_physical_devices": 1,
            "independently_verified_destinations": 0,
            "source_reread_consistent": False,
            "destination_readback": True,
        },
        "files_total": 1, "files_copied": 0, "bytes_copied": 0,
        "errors": ["Checksum mismatch on C001.mov"],
        "files": [{"path": "C001.mov", "size": 3000, "outcome": "failed", "hashes": {}}],
    }
    p70_1 = os.path.join(wr70, "r1.receipt.json")
    p70_2 = os.path.join(wr70, "r2.receipt.json")
    p70_3 = os.path.join(wr70, "r3.receipt.json")
    for p, r in [(p70_1, r70_1), (p70_2, r70_2), (p70_3, r70_3)]:
        with open(p, "w") as f:
            json.dump(r, f)

    res70 = report.write_wrap_report([p70_1, p70_2, p70_3], out_dir=wr70, no_pdf=True)
    check("mixed verdicts truthfully aggregated",
          res70["total_cards"] == 3 and res70["safe_cards"] == 1 and not res70["all_safe"]
          and res70["total_files"] == 3 and res70["total_bytes"] == 12000)
    with open(res70["html_path"]) as f:
        h70 = f.read()
    check("mixed verdict report highlights attention and card errors",
          "RECORDED RECEIPTS · SAFETY NOT RECOMPUTED" in h70
          and "Checksum mismatch on C001.mov" in h70
          and "CARD_70_SAFE" in h70 and "CARD_70_FAST" in h70 and "CARD_70_FAILED" in h70)
    # K242: the attestation table speaks plain words, not raw true/false.
    att70 = h70.split("<td>Full destination readback</td>", 1)
    check("wrap attestation table uses plain words, keeps Not recorded",
          len(att70) == 2 and "Fast: size check only, destination not verified" in h70
          and "reads agree" in h70 and "second read did not match" in h70
          and "Not recorded" in h70
          and not re.search(r"<td>(true|false)</td>", h70)
          and "passes=" not in h70 and "write=" not in h70, h70[-3000:])

    print("[71] wrap report enforces size bounds and DOS limits")
    wr71 = os.path.join(base, "WRAP71")
    os.makedirs(wr71)
    oversized71 = os.path.join(wr71, "oversized.receipt.json")
    with open(oversized71, "wb") as f:
        f.write(b"{" + b" " * (17 * 1024 * 1024) + b"}")
    try:
        report.load_and_validate_receipt(oversized71)
        oversized_caught = False
    except ValueError:
        oversized_caught = True
    check("oversized receipt file (>16MB) is rejected", oversized_caught)

    print("[72] wrap report CLI integration and PDF fallback")
    p72_cli = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "wrap-report", p70_1, p70_2, "--out", wr70, "--json", "--no-pdf"],
        capture_output=True, text=True, cwd=HERE)
    term72 = json.loads(p72_cli.stdout.strip().splitlines()[-1])
    check("wrap-report CLI succeeds with JSON output",
          p72_cli.returncode == 0 and term72.get("event") == "wrap_report_complete"
          and term72.get("ok") is True and term72.get("pdf_generated") is False
          and term72.get("pdf_path") is None and os.path.exists(term72.get("html_path", "")))

    p72_err = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "wrap-report", bad_json66, "--json"],
        capture_output=True, text=True, cwd=HERE)
    term72_err = json.loads(p72_err.stdout.strip().splitlines()[-1])
    check("wrap-report CLI fails closed with JSON error for malformed receipt",
          p72_err.returncode == 1 and term72_err.get("event") == "wrap_report_complete"
          and term72_err.get("ok") is False and "invalid" in term72_err.get("error", "").lower())

    print("[73] unavailable PDF is a visible failure, never a claimed artifact")
    old_html_to_pdf73 = report.html_to_pdf_detail
    report.html_to_pdf_detail = lambda _html, _pdf: (False, "Chrome exited 1: renderer stub")
    try:
        pdf_failure73 = None
        try:
            report.write_wrap_report([p70_1], out_dir=wr70)
        except report.WrapReportPDFUnavailable as exc:
            pdf_failure73 = exc
    finally:
        report.html_to_pdf_detail = old_html_to_pdf73
    check("PDF renderer failure is visible and HTML remains available",
          pdf_failure73 is not None
          and os.path.exists(pdf_failure73.html_path)
          and "no PDF was claimed" in str(pdf_failure73)
          and "renderer stub" in pdf_failure73.reason
          and not os.path.exists(os.path.splitext(pdf_failure73.html_path)[0] + ".pdf"))

    print("[74] strict receipt bounds reject booleans, traversal, duplicate rows, and byte overflow")
    base74 = json.loads(json.dumps(r70_1))
    cases74 = []
    bool_size74 = json.loads(json.dumps(base74))
    bool_size74["files"][0]["size"] = True
    cases74.append((bool_size74, "boolean file size"))
    traversal74 = json.loads(json.dumps(base74))
    traversal74["files"][0]["path"] = "../escape.mov"
    cases74.append((traversal74, "relative path traversal"))
    duplicate_file74 = json.loads(json.dumps(base74))
    duplicate_file74["files"].append(dict(duplicate_file74["files"][0]))
    duplicate_file74["files_total"] = 2
    duplicate_file74["files_copied"] = 2
    cases74.append((duplicate_file74, "duplicate clip path"))
    overflow74 = json.loads(json.dumps(base74))
    overflow74["bytes_copied"] = 10**30
    cases74.append((overflow74, "byte bound"))
    strict_pass74 = True
    for candidate74, _label74 in cases74:
        try:
            report.validate_receipt_dict(candidate74)
            strict_pass74 = False
        except ValueError:
            pass
    check("malformed bounded fields are rejected", strict_pass74)

    print("[75] DTD/entity-bearing manifests and chains are refused before parse")
    src75, d75 = os.path.join(base, "CARD75"), os.path.join(base, "D75")
    os.makedirs(d75)
    make_card(src75, {"A.mov": 4096})
    res75 = engine.offload(src75, [d75], label="CARD75", source_reread=False)
    cr75 = os.path.join(d75, "CARD75")
    gen75 = mhl.write_ascmhl(cr75, res75.files)
    with open(gen75, "r", encoding="utf-8") as f:
        doc75 = f.read()
    # Keep the manifest well-formed and re-sign its chain row so only the
    # DTD gate can refuse it (a c4 mismatch would mask the finding).
    with open(gen75, "w", encoding="utf-8") as f:
        f.write(doc75.replace(
            "?>", "?>\n<!DOCTYPE hashlist [<!ENTITY a \"aaaaaaaa\">]>", 1))
    chain75 = os.path.join(cr75, mhl.ASCMHL_DIR, "ascmhl_chain.xml")
    ct75 = ET.parse(chain75)
    cns75 = {"c": mhl.ASCMHL_CHAIN_NS}
    for row in ct75.getroot().findall("c:hashlist", cns75):
        if row.findtext("c:path", namespaces=cns75) == os.path.basename(gen75):
            row.find("c:c4", cns75).text = hasher.c4_of_file(gen75)
    ct75.write(chain75, encoding="UTF-8", xml_declaration=True)
    problems75, history75 = mhl.load_validated_history(cr75)
    check("DTD-bearing generation manifest is refused with no trust",
          bool(problems75) and history75 == {}
          and any("DTD" in p or "entity" in p for p in problems75),
          str(problems75))
    rc75, _out75 = run_verify(cr75)
    check("verify exits nonzero on a DTD-bearing generation", rc75 != 0)
    with open(chain75, "r", encoding="utf-8") as f:
        cdoc75 = f.read()
    with open(chain75, "w", encoding="utf-8") as f:
        f.write(cdoc75.replace(
            "?>", "?>\n<!DOCTYPE hashlists [<!ENTITY b \"bbbbbbbb\">]>", 1))
    problems75c, history75c = mhl.load_validated_history(cr75)
    check("DTD-bearing chain file is refused with no trust",
          bool(problems75c) and history75c == {}, str(problems75c))

    print("[76] a sealed history with zero hash entries never verifies clean")
    src76, d76 = os.path.join(base, "CARD76"), os.path.join(base, "D76")
    os.makedirs(d76)
    make_card(src76, {"A.mov": 4096})
    res76 = engine.offload(src76, [d76], label="CARD76", source_reread=False)
    cr76 = os.path.join(d76, "CARD76")
    gen76 = mhl.write_ascmhl(cr76, res76.files)
    gt76 = ET.parse(gen76)
    ns76 = {"m": mhl.ASCMHL_NS}
    hashes76 = gt76.getroot().find("m:hashes", ns76)
    for h76 in list(hashes76):
        hashes76.remove(h76)
    gt76.write(gen76, encoding="UTF-8", xml_declaration=True)
    chain76 = os.path.join(cr76, mhl.ASCMHL_DIR, "ascmhl_chain.xml")
    ct76 = ET.parse(chain76)
    cns76 = {"c": mhl.ASCMHL_CHAIN_NS}
    for row in ct76.getroot().findall("c:hashlist", cns76):
        if row.findtext("c:path", namespaces=cns76) == os.path.basename(gen76):
            row.find("c:c4", cns76).text = hasher.c4_of_file(gen76)
    ct76.write(chain76, encoding="UTF-8", xml_declaration=True)
    os.remove(os.path.join(cr76, "A.mov"))
    rc76, out76 = run_verify(cr76)
    check("zero-entry history exits nonzero even with nothing contradicting it",
          rc76 != 0, out76[-300:])

    print("[77] wrap report never creates directories at bare receipt-controlled paths")
    home77 = os.path.join(base, "HOME77")
    attacker77 = os.path.join(base, "ATTACK77")
    legit77 = os.path.join(base, "LEGIT77")
    os.makedirs(attacker77)
    man77 = os.path.join(legit77, "CARD77", mhl.ASCMHL_DIR, "0001_CARD77.mhl")
    os.makedirs(os.path.dirname(man77))
    with open(man77, "w") as f:
        f.write("sealed")
    evil77 = json.loads(json.dumps(r70_1))
    evil77["destinations"] = [attacker77]
    evil77["manifests"] = []
    good77 = json.loads(json.dumps(r70_1))
    good77["job_id"] = "JOB-77-G"
    good77["destinations"] = [legit77]
    good77["manifests"] = [man77]
    p77_e = os.path.join(base, "evil77.receipt.json")
    p77_g = os.path.join(base, "good77.receipt.json")
    for p77, r77 in [(p77_e, evil77), (p77_g, good77)]:
        with open(p77, "w") as f:
            json.dump(r77, f)
    old_home77 = os.environ.get("DUMPTRUCK_HOME")
    os.environ["DUMPTRUCK_HOME"] = home77
    try:
        report.write_wrap_report([p77_e], no_pdf=True)
        report.write_wrap_report([p77_g], no_pdf=True)
    finally:
        if old_home77 is None:
            os.environ.pop("DUMPTRUCK_HOME", None)
        else:
            os.environ["DUMPTRUCK_HOME"] = old_home77
    wrap_local77 = os.path.join(home77, "reports", "wrap")
    check("receipt-controlled destination with no evidence is never created into",
          not os.path.exists(os.path.join(attacker77, "Reports")))
    check("unevidenced destinations fall back to the local reports home",
          os.path.isdir(wrap_local77)
          and any(n.startswith("wrap_report_") for n in os.listdir(wrap_local77)))
    check("a destination actually holding the receipt's manifest is auto-targeted",
          os.path.isdir(os.path.join(legit77, "Reports", "Wrap")))

    print("[78] corrupt BRAW thumbnail failure cannot affect verified-copy state")
    src78 = os.path.join(base, "CARD78")
    d78a, d78b = os.path.join(base, "D78A"), os.path.join(base, "D78B")
    os.makedirs(d78a), os.makedirs(d78b)
    make_card(src78, {"CLIPS/CORRUPT.braw": 4096})
    res78 = engine.offload(src78, [d78a, d78b], label="CARD78")
    att78_before = res78.attestation()
    media78 = media.analyze_card(
        os.path.join(d78a, "CARD78"), ["CLIPS/CORRUPT.braw"])
    att78_after = res78.attestation()
    doc78, _receipt78 = report.build_report(
        res78, att78_after,
        SimpleNamespace(format_name="BRAW test", reel_name=None), media78)
    check("corrupt BRAW still offloads and verifies normally",
          res78.ok and res78.fully_verified
          and att78_before == att78_after)
    check("corrupt BRAW report states thumbnail unavailable",
          "thumbnail unavailable" in doc78
          and not media78["CLIPS/CORRUPT.braw"]["thumbs"])

    # A direct launch of the embedded engine has no agreement from the app.
    resources = os.path.join(base, "Example.app", "Contents", "Resources")
    terms = os.path.join(resources, "legal", "cameras", "CAMERA_COMPONENT_TERMS.txt")
    os.makedirs(os.path.dirname(terms))
    module = os.path.join(resources, "engine", "dumptruck", "media.py")
    with patch.object(media, "__file__", module), patch.dict(os.environ):
        os.environ["DUMPTRUCK_CAMERA_HELPERS"] = "1"
        os.environ["DUMPTRUCK_CAMERA_TERMS_SHA256"] = hashlib.sha256(b"test terms").hexdigest()
        check("missing component terms disable bundled helpers", not media.camera_helpers_enabled())
        with open(terms, "wb") as f:
            f.write(b"test terms")
        check("a matching answer enables bundled helpers", media.camera_helpers_enabled())
        os.environ["DUMPTRUCK_CAMERA_HELPERS"] = "0"
        check("explicit disable wins over an earlier answer", not media.camera_helpers_enabled())
        os.environ.pop("DUMPTRUCK_CAMERA_HELPERS")
        with open(terms, "wb") as f:
            f.write(b"updated terms")
        check("changed component terms disable bundled helpers", not media.camera_helpers_enabled())

    # K237: thumbnails off still reads BRAW format, TC and duration.
    fake237 = os.path.join(base, "fake-braw-probe")
    with open(fake237, "w") as f:
        f.write("#!/bin/sh\n"
                "case \"$1\" in *BROKEN*) echo 'braw-probe: injected failure' >&2; exit 7;; esac\n"
                "printf '\\377\\330\\377\\331' > \"$2\"\n"
                "echo '{\"codec\": \"Blackmagic RAW\", \"resolution\": {\"width\": 4096, \"height\": 2160}, "
                "\"fps\": 24, \"duration_s\": 2.5, \"start_timecode\": \"01:00:00:00\"}'\n")
    os.chmod(fake237, 0o755)
    src237 = os.path.join(base, "CARD237")
    make_card(src237, {"CLIPS/A.braw": 1024, "CLIPS/BROKEN.braw": 1024})
    real_braw237, old_helpers237 = media.BRAW_PROBE, os.environ.get("DUMPTRUCK_CAMERA_HELPERS")
    try:
        media.BRAW_PROBE = fake237
        os.environ["DUMPTRUCK_CAMERA_HELPERS"] = "1"
        media237 = media.analyze_card(src237, ["CLIPS/A.braw", "CLIPS/BROKEN.braw"], thumbs=False)
    finally:
        media.BRAW_PROBE = real_braw237
        if old_helpers237 is None:
            os.environ.pop("DUMPTRUCK_CAMERA_HELPERS", None)
        else:
            os.environ["DUMPTRUCK_CAMERA_HELPERS"] = old_helpers237
    ok237 = media237["CLIPS/A.braw"]
    check("thumbnails off still reports BRAW format, TC and duration",
          (ok237["probe"].get("video") or {}).get("width") == 4096
          and ok237["probe"].get("timecode") == "01:00:00:00"
          and ok237["probe"].get("duration_s") == 2.5 and ok237["thumbs"] == [], str(ok237))
    check("a failing BRAW helper with thumbnails off says why",
          bool(media237["CLIPS/BROKEN.braw"].get("thumbnail_unavailable")),
          str(media237["CLIPS/BROKEN.braw"]))

    print("[79] corrupt registered RAW probes degrade reports, never verdicts")
    src79 = os.path.join(base, "CARD79")
    d79a, d79b = os.path.join(base, "D79A"), os.path.join(base, "D79B")
    os.makedirs(d79a), os.makedirs(d79b)
    raw79 = ["CLIPS/CORRUPT.r3d", "CLIPS/CORRUPT.ari"]
    make_card(src79, {rel: 4096 for rel in raw79})
    res79 = engine.offload(src79, [d79a, d79b], label="CARD79")
    att79_before = res79.attestation()
    media79 = media.analyze_card(os.path.join(d79a, "CARD79"), raw79)
    att79_after = res79.attestation()
    doc79, _receipt79 = report.build_report(
        res79, att79_after,
        SimpleNamespace(format_name="registered RAW test", reel_name=None), media79)
    check("corrupt R3D and ARI still offload and verify normally",
          res79.ok and res79.fully_verified and att79_before == att79_after)
    check("corrupt R3D and ARI each retain an honest report placeholder",
          all(rel in media79 and media79[rel].get("thumbnail_unavailable")
              and not media79[rel]["thumbs"] for rel in raw79), str(media79)[:500])
    check("corrupt registered RAW report states both degradations",
          doc79.count("thumbnail unavailable") >= 2)
    report_verdicts79 = report.verdict_display_line
    check("reports use the app's one exact terminal verdict vocabulary",
          report_verdicts79(ok=True, fully_verified=True, safe_to_wipe=True)[0]
          == "VERIFIED · SAFE TO CLEAR"
          and report_verdicts79(ok=True, fully_verified=True,
                                safe_to_wipe=False)[0]
          == "VERIFIED"
          and report_verdicts79(ok=True, fully_verified=True, safe_to_wipe=False,
                                blockers=["picked files: this run copied chosen files, not a whole card",
                                          "copies span only 1 known physical device(s); 2+ required"])[0]
          == "VERIFIED"
          and report_verdicts79(ok=True, fully_verified=True, safe_to_wipe=False,
                                blockers=["copies span only 1 known physical device(s); 2+ required",
                                          "source tree changed after the initial scan"])
          == ("VERIFIED · KEEP CARD", "warn")
          and report_verdicts79(ok=True, fully_verified=True, safe_to_wipe=False,
                                blockers=["no destination copy was fully read this run"])
          == ("VERIFIED · KEEP CARD", "warn")
          and report_verdicts79(ok=True, fully_verified=True, safe_to_wipe=False,
                                blockers=["a reason added by some later version"])
          == ("VERIFIED · KEEP CARD", "warn")
          and report_verdicts79(ok=True, fully_verified=False,
                                safe_to_wipe=False)[0]
          == "COPIED · NOT VERIFIED"
          and report_verdicts79(ok=False, fully_verified=False,
                                safe_to_wipe=False)[0]
          == "FAILED · KEEP CARD")

    print("[80] registry and ARRI MXF fallback are explicit and fail honestly")
    check("RAW probe registry covers BRAW, R3D, ARI, ARX, and ARRI",
          set((".braw", ".r3d", ".ari", ".arx", ".arri"))
          <= set(media.PROBE_REGISTRY), str(sorted(media.PROBE_REGISTRY)))
    real_find_art80 = media._find_art_cmd
    try:
        media._find_art_cmd = lambda: None
        missing80, reason80 = media.probe_art(
            os.path.join(d79a, "CARD79", "CLIPS/CORRUPT.ari"))
    finally:
        media._find_art_cmd = real_find_art80
    check("missing ART requests the real vendor tool, never a substitute",
          missing80 is None and "install ARRI Reference Tool" in reason80,
          str(reason80))
    real_redline80 = media.REDLINE_PROBE
    try:
        media.REDLINE_PROBE = os.path.join(base, "missing-redline")
        missing_red80, reason_red80 = media.probe_redline(
            os.path.join(d79a, "CARD79", "CLIPS/CORRUPT.r3d"))
    finally:
        media.REDLINE_PROBE = real_redline80
    check("missing REDline requests REDCINE-X PRO, never a substitute",
          missing_red80 is None and "install REDCINE-X PRO" in reason_red80,
          str(reason_red80))

    fake_mxf80 = os.path.join(src79, "CLIPS/UNSUPPORTED.mxf")
    touch80 = open(fake_mxf80, "wb")
    try:
        touch80.write(os.urandom(512))
    finally:
        touch80.close()
    real_probe80, real_art80 = media.probe, media.probe_art
    called80 = []
    try:
        media.probe = lambda _path: {
            "duration_s": 1.0, "container": "mxf", "timecode": None,
            "video": {"codec": "?", "width": 0, "height": 0, "fps": 24.0},
            "audio": None,
        }
        def _art80(path, fallback_info=None, want_thumbnail=True):
            called80.append((path, fallback_info, want_thumbnail))
            return None, "injected unsupported ARRIRAW essence"
        media.probe_art = _art80
        mxf80 = media.analyze_card(src79, ["CLIPS/UNSUPPORTED.mxf"])
    finally:
        media.probe, media.probe_art = real_probe80, real_art80
    check("unsupported MXF video essence falls through from ffmpeg to ART",
          len(called80) == 1
          and "injected unsupported ARRIRAW essence" in
          mxf80["CLIPS/UNSUPPORTED.mxf"]["thumbnail_unavailable"])

    print("[81] R3D analysis orders native SDK, REDline, then placeholder")
    corrupt_r3d81 = os.path.join(
        d79a, "CARD79", "CLIPS/CORRUPT.r3d")
    real_sdk81, real_redline81 = media.probe_r3d_sdk, media.probe_redline
    calls81 = []
    try:
        def _sdk81(_path, want_thumbnail=True):
            calls81.append(("r3d-sdk", want_thumbnail))
            return None, "injected corrupt native decode"
        def _redline81(_path, want_thumbnail=True):
            calls81.append(("redline", want_thumbnail))
            return ({
                "probe": media._placeholder_probe(".r3d"),
                "thumbs": [],
            }, None)
        media.probe_r3d_sdk, media.probe_redline = _sdk81, _redline81
        tiered81, error81 = media.probe_r3d(corrupt_r3d81)
    finally:
        media.probe_r3d_sdk, media.probe_redline = real_sdk81, real_redline81
    check("corrupt R3D falls from native SDK to REDline in that order",
          calls81 == [("r3d-sdk", True), ("redline", True)]
          and error81 is None
          and tiered81["probe"].get("probe_backend") == "redline")
    check("successful REDline fallback records the native failure reason",
          tiered81["probe"].get("probe_fallbacks") == [{
              "backend": "r3d-sdk",
              "reason": "injected corrupt native decode",
          }], str(tiered81))

    native_note81 = {
        "probe": {
            **media._placeholder_probe(".r3d"),
            "probe_backend": "r3d-sdk",
        },
        "thumbs": [],
    }
    native_doc81, _native_receipt81 = report.build_report(
        res79, att79_after,
        SimpleNamespace(format_name="native R3D test", reel_name=None),
        {"CLIPS/CORRUPT.r3d": native_note81})
    fallback_doc81, _fallback_receipt81 = report.build_report(
        res79, att79_after,
        SimpleNamespace(format_name="fallback R3D test", reel_name=None),
        {"CLIPS/CORRUPT.r3d": tiered81})
    check("report discloses native R3D use and any REDline fallback",
          "R3D probe: native SDK (REDline not used)" in native_doc81
          and "R3D probe: REDline fallback" in fallback_doc81
          and "injected corrupt native decode" in fallback_doc81)

    real_r3d_path81, real_redline81 = media.R3D_PROBE, media.probe_redline
    called_redline81 = []
    try:
        media.R3D_PROBE = os.path.join(base, "missing-r3d-probe")
        def _present_redline81(_path, want_thumbnail=True):
            called_redline81.append(want_thumbnail)
            return ({
                "probe": media._placeholder_probe(".r3d"),
                "thumbs": [],
            }, None)
        media.probe_redline = _present_redline81
        missing_native81, missing_native_error81 = media.probe_r3d(
            corrupt_r3d81)
    finally:
        media.R3D_PROBE, media.probe_redline = (
            real_r3d_path81, real_redline81)
    check("missing native helper falls through to REDline",
          called_redline81 == [True] and missing_native_error81 is None
          and missing_native81["probe"].get("probe_backend") == "redline")
    check("missing native helper reason remains attached to REDline output",
          "not built or executable" in
          missing_native81["probe"]["probe_fallbacks"][0]["reason"])

    real_r3d_path81, real_redline_path81 = (
        media.R3D_PROBE, media.REDLINE_PROBE)
    try:
        media.R3D_PROBE = os.path.join(base, "missing-r3d-probe")
        media.REDLINE_PROBE = os.path.join(base, "missing-redline")
        missing_both81 = media.analyze_card(
            os.path.join(d79a, "CARD79"), ["CLIPS/CORRUPT.r3d"])
    finally:
        media.R3D_PROBE, media.REDLINE_PROBE = (
            real_r3d_path81, real_redline_path81)
    missing_both_reason81 = missing_both81[
        "CLIPS/CORRUPT.r3d"]["thumbnail_unavailable"]
    check("missing native helper and REDline end in the honest placeholder",
          not missing_both81["CLIPS/CORRUPT.r3d"]["thumbs"]
          and "r3d-sdk: native R3D helper is not built or executable" in
          missing_both_reason81
          and "redline: install REDCINE-X PRO" in missing_both_reason81,
          missing_both_reason81)

    print("[82] --loose-files: no card identity, no label memory, never wipe-authorized")
    src82 = os.path.join(base, "LOOSE82-STAGE")
    d82a, d82b = os.path.join(base, "D82A"), os.path.join(base, "D82B")
    home82 = os.path.join(base, "HOME82")
    os.makedirs(d82a), os.makedirs(d82b), os.makedirs(home82)
    make_card(src82, {"clip one.mov": 96 * 1024, "notes.txt": 512})
    # Another dataset owns the label OWNED82. Neither a card offload nor a
    # loose-files offload may file into its folder; LOOSE82 is free.
    with open(os.path.join(home82, "datasets.json"), "w") as f:
        json.dump({"datasets": [{"id": "owner-82", "label": "OWNED82",
                                 "format_name": "Generic data", "last_seen": 0,
                                 "anchors": [["never/present.mov", 1, 1]],
                                 "destinations": [], "mounts": 1}]}, f)
    env82 = dict(os.environ, DUMPTRUCK_HOME=home82)
    p82 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src82, d82a, d82b,
         "--label", "LOOSE82", "--json", "--no-report", "--loose-files"],
        capture_output=True, text=True, cwd=HERE, env=env82)
    events82 = [json.loads(line) for line in p82.stdout.splitlines() if line.strip()]
    kinds82 = [e.get("event") for e in events82]
    recognized82 = next((e for e in events82 if e.get("event") == "card_recognized"), {})
    att82 = next((e for e in events82 if e.get("event") == "attestation"), {})
    done82 = events82[-1] if events82 else {}
    check("loose offload completes verified without a label-collision refusal",
          p82.returncode == 0 and "refused_label_collision" not in kinds82
          and done82.get("event") == "offload_complete"
          and done82.get("fully_verified") is True,
          (p82.stdout + p82.stderr)[-600:])
    check("loose source is recognized as 'Picked files', never a known card",
          recognized82.get("format") == "Picked files"
          and recognized82.get("known") is False and recognized82.get("mounts") == 0,
          str(recognized82))
    check("loose offload is never wipe-authorized and says why",
          att82.get("safe_to_wipe_source") is False
          and any(b.startswith("picked files:") for b in att82.get("safe_to_wipe_blockers", []))
          and done82.get("safe_to_wipe_source") is False,
          str(att82.get("safe_to_wipe_blockers")))
    with open(os.path.join(home82, "datasets.json")) as f:
        registry82 = json.load(f)["datasets"]
    check("loose offload leaves the card registry untouched",
          [r["id"] for r in registry82] == ["owner-82"], str(registry82))
    for root in (d82a, d82b):
        check(f"loose files landed flat under the label at {os.path.basename(root)}",
              os.path.isfile(os.path.join(root, "LOOSE82", "clip one.mov"))
              and os.path.isfile(os.path.join(root, "LOOSE82", "notes.txt")))
    # The owner's footage is at D82A, so the name is taken there in both modes.
    os.makedirs(os.path.join(d82a, "OWNED82"))
    with open(os.path.join(d82a, "OWNED82", "old.mov"), "wb") as f:
        f.write(b"x" * 1024)
    for flag_desc, extra in (("with --loose-files", ["--loose-files"]), ("without the flag", [])):
        p82c = subprocess.run(
            [sys.executable, "-m", "dumptruck.cli", "offload", src82, d82a,
             "--label", "OWNED82", "--json", "--no-report"] + extra,
            capture_output=True, text=True, cwd=HERE, env=env82)
        kinds82c = [json.loads(line).get("event") for line in p82c.stdout.splitlines() if line.strip()]
        check(f"a label another card owns is refused {flag_desc}",
              p82c.returncode != 0 and "refused_label_collision" in kinds82c
              and os.listdir(os.path.join(d82a, "OWNED82")) == ["old.mov"], str(kinds82c))
    # Where the owner has no footage the name is free, for picked files as
    # much as for a card (Joshua 2026-11-09: files picked off B001 and C001
    # were refused into an empty destination because cards on record had
    # carried those names). The registry stays untouched: picks own nothing.
    d82c = os.path.join(base, "D82C")
    os.makedirs(d82c)
    p82d = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src82, d82c,
         "--label", "OWNED82", "--json", "--no-report", "--loose-files"],
        capture_output=True, text=True, cwd=HERE, env=env82)
    events82d = [json.loads(line) for line in p82d.stdout.splitlines() if line.strip()]
    kinds82d = [e.get("event") for e in events82d]
    check("picked files take a remembered card name where that card has no footage",
          p82d.returncode == 0 and "refused_label_collision" not in kinds82d
          and (events82d[-1] if events82d else {}).get("fully_verified") is True
          and os.path.isfile(os.path.join(d82c, "OWNED82", "clip one.mov")),
          (p82d.stdout + p82d.stderr)[-600:])
    check("taking the name is silent: no warning about the other card",
          not any("card name" in e.get("message", "") for e in events82d
                  if e.get("event") == "source_warning"), str(kinds82d))
    with open(os.path.join(home82, "datasets.json")) as f:
        check("picked files under a card's name still leave the registry untouched",
              [r["id"] for r in json.load(f)["datasets"]] == ["owner-82"])
    # At D82B the owner has no footage either. A card takes the name: it
    # passes to the card and both records keep it (Joshua 2026-09-21: a
    # blank card folder must not block a real card).
    p82e = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src82, d82b,
         "--label", "OWNED82", "--json", "--no-report"],
        capture_output=True, text=True, cwd=HERE, env=env82)
    events82e = [json.loads(line) for line in p82e.stdout.splitlines() if line.strip()]
    kinds82e = [e.get("event") for e in events82e]
    warnings82e = [e.get("message", "") for e in events82e if e.get("event") == "source_warning"]
    check("a card takes a remembered name whose owner has no footage here",
          p82e.returncode == 0 and "refused_label_collision" not in kinds82e
          and os.path.isfile(os.path.join(d82b, "OWNED82", "clip one.mov")),
          (p82e.stdout + p82e.stderr)[-600:])
    check("the pass-through is silent (every project reuses A001/B001)",
          not any("card name" in w for w in warnings82e), str(warnings82e))
    with open(os.path.join(home82, "datasets.json")) as f:
        registry82e = {r["id"]: r for r in json.load(f)["datasets"]}
    check("both cards keep the name; the folder each wrote is what it owns",
          registry82e["owner-82"]["label"] == "OWNED82"
          and any(r["label"] == "OWNED82" and os.path.join(d82b, "OWNED82") in r["destinations"]
                  for r in registry82e.values() if r["id"] != "owner-82"),
          str(registry82e))
    # ...and that new owner is still refused at D82A, where owner-82's
    # footage sits (Codex review 2026-09-21, P1).
    with open(os.path.join(home82, "datasets.json")) as f:
        db82 = json.load(f)
    for r in db82["datasets"]:
        if r["id"] == "owner-82":
            r["destinations"] = [os.path.join(d82a, "OWNED82")]
    with open(os.path.join(home82, "datasets.json"), "w") as f:
        json.dump(db82, f)
    p82f = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src82, d82a,
         "--label", "OWNED82", "--json", "--no-report"],
        capture_output=True, text=True, cwd=HERE, env=env82)
    kinds82f = [json.loads(line).get("event") for line in p82f.stdout.splitlines() if line.strip()]
    check("a card that shares a name is refused at the folder the other card wrote",
          p82f.returncode != 0 and "refused_label_collision" in kinds82f
          and os.listdir(os.path.join(d82a, "OWNED82")) == ["old.mov"], str(kinds82f))
    # A failed run leaves its lock and a staged partial in the card folder.
    # That is Dumptruck's scratch, not another card's footage: the retry
    # must not be refused (Joshua 2026-11-19, A001 retry after a failure).
    d82g = os.path.join(base, "D82G")
    os.makedirs(os.path.join(d82g, "OWNED82"))
    open(os.path.join(d82g, "OWNED82", ".dumptruck-job.lock"), "w").close()
    with open(os.path.join(d82g, "OWNED82",
                           "clip one.mov.dumptruck-partial-99999-1"), "wb") as f:
        f.write(b"y" * 4096)
    p82g = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src82, d82g,
         "--label", "OWNED82", "--json", "--no-report"],
        capture_output=True, text=True, cwd=HERE, env=env82)
    events82g = [json.loads(line) for line in p82g.stdout.splitlines() if line.strip()]
    kinds82g = [e.get("event") for e in events82g]
    check("a folder holding only a failed run's lock and partial is not footage",
          p82g.returncode == 0 and "refused_label_collision" not in kinds82g
          and (events82g[-1] if events82g else {}).get("fully_verified") is True
          and os.path.isfile(os.path.join(d82g, "OWNED82", "clip one.mov")),
          (p82g.stdout + p82g.stderr)[-600:])

    print("[83] root-locked macOS system folders with a -bad-N suffix are pruned, not fatal")
    src83 = os.path.join(base, "DRIVE83")
    make_card(src83, {"CLIP.mov": 4096})
    locked83 = [os.path.join(src83, ".DocumentRevisions-V100-bad-1"),
                os.path.join(src83, ".Spotlight-V100-bad-2")]
    for d in locked83:
        os.makedirs(d)
        os.chmod(d, 0o111)  # search-only, like macOS leaves them: listing is EACCES
    try:
        entries83, _dirs83, warn83 = engine.scan_source(src83)
        check("scan prunes the locked stores and keeps the footage",
              [e.rel_path for e in entries83] == ["CLIP.mov"] and not warn83,
              str([e.rel_path for e in entries83]) + str(warn83))
        p83 = subprocess.run(
            [sys.executable, "-m", "dumptruck.cli", "inspect", src83],
            capture_output=True, text=True, cwd=HERE,
            env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME83")))
        info83 = json.loads(p83.stdout or "{}")
        check("inspect succeeds on a drive that carries a locked -bad-1 store",
              p83.returncode == 0 and info83.get("files") == 1 and not info83.get("error"),
              (p83.stdout + p83.stderr)[-400:])
    finally:
        for d in locked83:
            os.chmod(d, 0o755)

    print("[84] wrap report keeps long lane paths and every card column on the printed page")
    src84 = os.path.join(base, "CARD84")
    d84 = os.path.join(base, "D84", "A_VERY_LONG_PROJECT_NAME_FOR_THE_WRAP_REPORT", "Raws", "SHOOT_DAY_ONE")
    os.makedirs(d84)
    make_card(src84, {"CLIP.mov": 4096})
    p84 = subprocess.run(
        [sys.executable, "-m", "dumptruck.cli", "offload", src84, d84,
         "--label", "R2_WRAP_CARD_WITH_A_LONG_LABEL", "--json", "--no-thumbs"],
        capture_output=True, text=True, cwd=HERE,
        env=dict(os.environ, DUMPTRUCK_HOME=os.path.join(base, "HOME84")))
    receipts84 = [p for p in
                  (json.loads(l).get("paths", []) for l in p84.stdout.splitlines()
                   if l.strip() and json.loads(l).get("event") == "report_written")
                  for p in p for p in ([p] if p.endswith(".receipt.json") else [])]
    receipts84 = [p for p in receipts84 if p.endswith(".receipt.json")]
    if not receipts84:
        receipts84 = [os.path.join(dp, f) for dp, _, fs in os.walk(os.path.join(base, "D84"))
                      for f in fs if f.endswith(".receipt.json")]
    check("offload for the wrap test produced a receipt", bool(receipts84), (p84.stdout + p84.stderr)[-400:])
    out84 = os.path.join(base, "WRAP84")
    wrap_args84 = [sys.executable, "-m", "dumptruck.cli", "wrap-report",
                   *receipts84, "--out", out84, "--json"]
    if os.environ.get("DUMPTRUCK_TEST_NO_PDF") == "1":
        wrap_args84.append("--no-pdf")
    w84 = subprocess.run(
        wrap_args84,
        capture_output=True, text=True, cwd=HERE)
    html84 = [os.path.join(out84, f) for f in os.listdir(out84)] if os.path.isdir(out84) else []
    html_file84 = next((f for f in html84 if f.endswith(".html")), None)
    pdf_file84 = next((f for f in html84 if f.endswith(".pdf")), None)
    check("wrap report wrote HTML", w84.returncode == 0 and html_file84 is not None, (w84.stdout + w84.stderr)[-400:])
    if html_file84:
        css84 = open(html_file84).read()
        check("wrap CSS wraps long paths and prints landscape",
              "table-layout:fixed" in css84 and "overflow-wrap:anywhere" in css84
              and "size:A4 landscape" in css84)
    pdftotext = shutil.which("pdftotext")
    if pdf_file84 and pdftotext:
        # Reading order (no -layout): a wrapped cell comes out as one run of
        # text, so the whole path must be contiguous once whitespace goes.
        text84 = subprocess.run([pdftotext, pdf_file84, "-"],
                                capture_output=True, text=True).stdout
        flat84 = "".join(text84.split())
        check("PDF text keeps the whole destination path, not a clipped prefix",
              "A_VERY_LONG_PROJECT_NAME_FOR_THE_WRAP_REPORT/Raws/SHOOT_DAY_ONE" in flat84, flat84[:800])
        check("PDF text keeps the label, verdict, wipe and runtime columns",
              "R2_WRAP_CARD_WITH_A_LONG_LABEL" in flat84 and "safe_to_wipe_source=false" in flat84
              and "VERIFIED" in flat84 and "RUNTIME" in flat84.upper(), flat84[:800])
    else:
        print("  NOTE  wrap PDF text check skipped (chrome or pdftotext unavailable)")

    scenario_scope_and_last_seal(base)
    scenario_mixed_trust_blocks_wipe(base)
    scenario_verify_normalizes_unicode_names(base)
    scenario_report_limits_and_pdf_failure(base)
    scenario_arri_sdk_helper_preferred(base)
    scenario_nested_destination_card_folders(base)
    scenario_case_sensitive_destinations(base)
    scenario_source_reread_after_drain(base)
    scenario_verify_heartbeat(base)
    scenario_file_done_identity(base)
    scenario_overlapped_source_reread(base)
    scenario_source_watcher_junk_matches_engine()
    scenario_flush_failure_names_the_volume(base)

    print("[87] a failed completion callback cannot strand a per-file reader")
    src86, dst86 = os.path.join(base, "CARD86"), os.path.join(base, "D86")
    os.makedirs(dst86)
    make_card(src86, {"A.mov": 4096, "B.mov": 4096})
    code86 = """
import sys
from dumptruck import engine
def die(self, task):
    raise RuntimeError('injected worker death')
engine._VerifyCommitWorker._maybe_done = die
try:
    engine.offload(sys.argv[1], [sys.argv[2]], label='CARD86', source_reread=False)
except RuntimeError as exc:
    if 'verify task completion failed' not in str(exc):
        raise AssertionError(str(exc))
else:
    raise AssertionError('completion failure was accepted')
"""
    # The defect is a permanent hang, so a generous limit still catches it without
    # failing a fresh interpreter on a busy machine.
    try:
        p86 = subprocess.run([sys.executable, "-c", code86, src86, dst86],
                             capture_output=True, text=True, cwd=HERE, timeout=60,
                             env=dict(os.environ, DUMPTRUCK_VERIFY_PER_FILE="1"))
        check("failed completion callback exits without a stranded wait",
              p86.returncode == 0, (p86.stdout + p86.stderr)[-500:])
    except subprocess.TimeoutExpired:
        check("failed completion callback exits without a stranded wait", False, "timed out")

    code86_dead = """
import sys
from dumptruck import engine
engine._VerifyCommitWorker.run = lambda self: None
try:
    engine.offload(sys.argv[1], [sys.argv[2]], label='CARD86', source_reread=False)
except RuntimeError as exc:
    if 'verify worker stopped' not in str(exc):
        raise AssertionError(str(exc))
else:
    raise AssertionError('dead worker was accepted')
"""
    dead_dst86 = os.path.join(base, "D86dead")
    os.makedirs(dead_dst86)
    try:
        p86dead = subprocess.run([sys.executable, "-c", code86_dead, src86, dead_dst86],
                                 capture_output=True, text=True, cwd=HERE, timeout=60,
                                 env=dict(os.environ, DUMPTRUCK_VERIFY_PER_FILE="1"))
        check("dead worker fails the job without hanging",
              p86dead.returncode == 0, (p86dead.stdout + p86dead.stderr)[-500:])
    except subprocess.TimeoutExpired:
        check("dead worker fails the job without hanging", False, "timed out")

    print("[88] pinned topology selects a schedule only for one known SSD")
    roots87 = ["one", "two"]
    stores87 = {"one": frozenset({"ssd"}), "two": frozenset({"ssd"})}
    real_classify87 = engine._device_is_solid_state
    saved_override87 = os.environ.pop("DUMPTRUCK_VERIFY_PER_FILE", None)
    try:
        engine._device_is_solid_state = lambda _store: True
        check("one SSD, including two roots on it, selects per-file",
              engine._verify_schedule(roots87, stores87) == "per_file")
        check("distinct stores retain overlap",
              engine._verify_schedule(roots87, dict(stores87, two=frozenset({"other"})))
              == "overlap")
        check("unknown topology retains overlap",
              engine._verify_schedule(roots87, dict(stores87, two=engine.macio.UNKNOWN_DEVICE))
              == "overlap")
        engine._device_is_solid_state = lambda _store: False
        check("rotational media retain governor scheduling",
              engine._verify_schedule(roots87, stores87) == "overlap")
        engine._device_is_solid_state = lambda _store: None
        check("unknown media retain overlap",
              engine._verify_schedule(roots87, stores87) == "overlap")
        os.environ["DUMPTRUCK_VERIFY_PER_FILE"] = "1"
        check("benchmark override forces per-file",
              engine._verify_schedule(roots87, {}) == "per_file")
        os.environ["DUMPTRUCK_VERIFY_PER_FILE"] = "0"
        check("benchmark override forces overlap",
              engine._verify_schedule(roots87, stores87) == "overlap")
    finally:
        engine._device_is_solid_state = real_classify87
        if saved_override87 is None:
            os.environ.pop("DUMPTRUCK_VERIFY_PER_FILE", None)
        else:
            os.environ["DUMPTRUCK_VERIFY_PER_FILE"] = saved_override87

    print("[89] per-file boundary survives write, verify, and event failures")
    real_stores88 = engine.macio.physical_stores
    real_classify88 = engine._device_is_solid_state
    real_write88 = engine._DestWriter._write_all
    real_hash88 = engine._cold_hash
    try:
        engine.macio.physical_stores = lambda _path: frozenset({"disk88"})
        engine._device_is_solid_state = lambda _store: True
        for fault in ("none", "write", "verify", "event"):
            src88 = os.path.join(base, "CARD88" + fault)
            dst88 = os.path.join(base, "D88" + fault)
            os.makedirs(dst88)
            dst88other = os.path.join(base, "D88" + fault + "OTHER")
            if fault == "write":
                os.makedirs(dst88other)
            make_card(src88, {"A.mov": 4096, "B.mov": 4096})
            events88 = []
            def _sink88(evt):
                events88.append((evt["event"], evt.get("path")))
                if fault == "event" and evt["event"] == "file_done" and evt.get("path") == "A.mov":
                    raise RuntimeError("injected file_done sink failure")
            def _write88(self, fd, chunk):
                if (fault == "write" and self.entry.rel_path == "A.mov"
                        and self.dest_file.startswith(dst88 + os.sep)):
                    raise OSError(28, "injected write failure")
                return real_write88(self, fd, chunk)
            def _hash88(path, *args, **kwargs):
                if fault == "verify" and ".dumptruck-partial-" in os.fsdecode(path) \
                        and os.fsdecode(path).startswith("A.mov"):
                    return "bad digest"
                return real_hash88(path, *args, **kwargs)
            engine._DestWriter._write_all = _write88
            engine._cold_hash = _hash88
            dests88 = [dst88, dst88other] if fault == "write" else [dst88]
            result88 = engine.offload(src88, dests88, label="CARD88",
                                      source_reread=False, event=_sink88)
            cr88 = os.path.join(dst88, "CARD88")
            i_done88 = events88.index(("file_done", "A.mov"))
            i_next88 = events88.index(("file_started", "B.mov"))
            check(f"{fault} path waits for A before starting B",
                  result88.verify_schedule == "per_file" and i_done88 < i_next88,
                  str(events88))
            check(f"{fault} path records honest result and commits B",
                  result88.ok == (fault == "none")
                  and os.path.isfile(os.path.join(cr88, "B.mov"))
                  and (fault == "none" or not os.path.exists(os.path.join(cr88, "A.mov"))
                       or fault == "event")
                  and (fault != "write" or os.path.isfile(
                      os.path.join(dst88other, "CARD88", "A.mov"))), str(result88.errors))
            check(f"{fault} schedule appears in attestation",
                  result88.attestation()["verify_schedule"] == "per_file")
            _, receipt88 = report.build_report(
                result88, result88.attestation(), SimpleNamespace(format_name="Generic"), {})
            report.validate_receipt_dict(receipt88)
            wrap88, _ = report.build_wrap_report([receipt88])
            check(f"{fault} receipt and wrap accept the added schedule field",
                  receipt88["attestation"]["verify_schedule"] == "per_file" and bool(wrap88))
    finally:
        engine.macio.physical_stores = real_stores88
        engine._device_is_solid_state = real_classify88
        engine._DestWriter._write_all = real_write88
        engine._cold_hash = real_hash88

    print("[99] --selection: picked files copy straight from their drive folder, nothing else")
    original90, shuttle90 = os.path.join(base, "CARD90"), os.path.join(base, "SHUTTLE90")
    make_card(original90, {"A001/x.braw": 64 * 1024, "A001/y.braw": 32 * 1024,
                           "B001/z.braw": 16 * 1024})
    os.makedirs(shuttle90)
    sealed90 = engine.offload(original90, [shuttle90], "DRIVE90")
    check("the picked files belong to a verified roll", sealed90.fully_verified)
    drive90 = os.path.join(shuttle90, "DRIVE90")
    locked90 = os.path.join(drive90, "Locked")
    os.makedirs(locked90)
    os.chmod(locked90, 0)
    set90 = os.path.join(base, "Loose 2026-10-27 13.31.00")
    os.makedirs(os.path.join(set90, ".selection"))

    def write_manifest90(files, root=drive90):
        with open(os.path.join(set90, ".selection", "manifest.json"), "w") as f:
            json.dump({"version": 1, "root": root, "files": files}, f)

    write_manifest90(["A001/x.braw", "B001/z.braw"])
    d90a, d90b = os.path.join(base, "D90A"), os.path.join(base, "D90B")
    home90 = os.path.join(base, "HOME90")
    os.makedirs(d90a), os.makedirs(d90b), os.makedirs(home90)
    env90 = dict(os.environ, DUMPTRUCK_HOME=home90)
    try:
        i90 = subprocess.run(
            [sys.executable, "-m", "dumptruck.cli", "inspect", set90, "--selection"],
            capture_output=True, text=True, cwd=HERE, env=env90)
        ins90 = json.loads(i90.stdout or "{}")
        check("inspect counts only the picked files and suggests the set's name",
              i90.returncode == 0 and ins90.get("files") == 2
              and ins90.get("bytes") == 80 * 1024
              and ins90.get("suggested_label") == os.path.basename(set90)
              and ins90.get("known") is False, i90.stdout + i90.stderr)
        p90 = subprocess.run(
            [sys.executable, "-m", "dumptruck.cli", "offload", set90, d90a, d90b,
             "--label", "PICKED90", "--json", "--no-report", "--loose-files", "--selection"],
            capture_output=True, text=True, cwd=HERE, env=env90)
        events90 = [json.loads(line) for line in p90.stdout.splitlines() if line.strip()]
        att90 = next((e for e in events90 if e.get("event") == "attestation"), {})
        done90 = events90[-1] if events90 else {}
        check("a selection offload completes fully verified with a second source read",
              p90.returncode == 0 and done90.get("event") == "offload_complete"
              and done90.get("fully_verified") is True
              and att90.get("source_read_count") == 2, (p90.stdout + p90.stderr)[-600:])
        check("a selection offload is never wipe-authorized",
              att90.get("safe_to_wipe_source") is False
              and any(b.startswith("picked files:") for b in att90.get("safe_to_wipe_blockers", [])),
              str(att90.get("safe_to_wipe_blockers")))
        for root in (d90a, d90b):
            card90 = os.path.join(root, "PICKED90")
            copied90 = sorted(os.path.relpath(os.path.join(dp, n), card90)
                              for dp, _dn, names in os.walk(card90) for n in names
                              if n.endswith(".braw"))
            check(f"only the picked files, in their drive folders, at {os.path.basename(root)}",
                  copied90 == ["A001/x.braw", "B001/z.braw"], str(copied90))
            check(f"the camera history of unpicked clips stays on the drive at {os.path.basename(root)}",
                  not os.path.exists(os.path.join(card90, "ascmhl_camera")))
            with open(os.path.join(drive90, "A001/x.braw"), "rb") as a, \
                    open(os.path.join(card90, "A001/x.braw"), "rb") as b:
                check(f"picked bytes match the drive at {os.path.basename(root)}", a.read() == b.read())

        def refused90(files, root=drive90):
            write_manifest90(files, root)
            dest = os.path.join(base, f"D90R{len(os.listdir(base))}")
            os.makedirs(dest)
            p = subprocess.run(
                [sys.executable, "-m", "dumptruck.cli", "offload", set90, dest,
                 "--label", "PICKED90", "--json", "--no-report", "--loose-files", "--selection"],
                capture_output=True, text=True, cwd=HERE, env=env90)
            return p.returncode != 0 and not os.path.exists(os.path.join(dest, "PICKED90"))

        check("a manifest path that climbs out of the drive folder is refused",
              refused90(["../LOOSE82-STAGE/notes.txt"]))
        check("an absolute manifest path is refused", refused90([os.path.join(drive90, "A001/x.braw")]))
        check("a relative drive folder is refused", refused90(["A001/x.braw"], root="DRIVE90"))
        check("a picked file that is gone refuses the job before writing",
              refused90(["A001/x.braw", "A001/gone.braw"]))
        os.symlink(os.path.join(drive90, "A001"), os.path.join(drive90, "LinkDir"))
        check("a picked file under a symlinked folder is refused", refused90(["LinkDir/x.braw"]))
    finally:
        os.chmod(locked90, 0o755)

    scenario_refused_drive_left_as_found(base)
    scenario_read_only_destination_named(base)
    scenario_final_verify_lifecycle(base)
    scenario_final_verify_topology()
    scenario_ctl_client(base)
    scenario_ctl_covers_the_app(base)

    print(f"\n{'='*50}\n{len(PASS)} passed, {len(FAIL)} failed")
    if FAIL:
        print("FAILED:", *FAIL, sep="\n  - ")
    shutil.rmtree(base, ignore_errors=True)
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())

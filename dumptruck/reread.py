"""Read clips with damaged frames from the card again and compare checksums.

A damaged frame in a verified copy was either recorded that way or misread
from the card. When the card still gives the original checksum, the damage is
on the card. When two reads both give something else, the copies hold data the
card does not, and the card has to be offloaded again.

Nothing is written to the card or the copies.
"""

import argparse
from contextlib import closing
import json
import os
import sqlite3
import sys
import time

from . import catalog, engine, hasher, macio, receipts
from .maintenance import emit


def _same_recording(st, path):
    """The copy keeps the camera's file date. FAT rounds it and can shift time zones."""
    try:
        apart = abs(st.st_mtime - os.stat(path).st_mtime)
    except OSError:
        return False
    return apart <= 26 * 3600 and min(apart % 900, 900 - apart % 900) <= 2


def compare(root_fd, row, paths, progress=None):
    """Return the finding for one clip. Reads it a second time only if the first read differs."""
    name = row["relative"]
    try:
        identity = hasher.file_identity_at(root_fd, name)
        for attempt in range(2):
            hashes, cold, read = hasher.hash_file_at(root_fd, name, ["xxh64"], fd_setup=macio.setup_fresh_fd,
                                                  with_identity=True, progress=progress)
            if read != identity:
                return catalog.NOT_COMPARED + "The clip changed during the read. Try again."
            if macio.IS_MACOS and not cold:
                # Data from memory says nothing about the card.
                return (catalog.NOT_COMPARED + "This read may have come from the Mac's cache, not the card. "
                        "Reconnect the card and try again.")
            if hashes["xxh64"] == row["digest"]:
                return catalog.READ_ONCE_WRONG if attempt else catalog.RECORDED
            if not paths:
                return (catalog.NOT_COMPARED + "The card gave different data. "
                        "Connect a drive with a copy of this clip and try again.")
            leaf = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
            if leaf.st_size != row["bytes"] or not any(_same_recording(leaf, p) for p in paths):
                return catalog.NOT_COMPARED + "The card has a different file with this name."
    except FileNotFoundError:
        return catalog.NOT_COMPARED + "The clip is no longer on the card."
    except OSError as exc:
        return (f"{catalog.NOT_COMPARED}Could not read the clip: {exc.strerror or exc}. "
                "Keep the card and try another reader or cable.")
    return catalog.READ_ERROR


def reread(db, run, source, clip=None, notify=emit):
    rows = [row for row in catalog.suspects(db, run) if not clip or row["id"] == clip]
    if not rows:
        raise ValueError("No clips with damaged frames to reread. Check the roll first.")
    receipt = receipts.transfer(rows[0]["label"], run)
    if receipt is None:
        raise ValueError("This Mac no longer has the receipt for this offload.")
    source = os.path.realpath(source)
    if receipt["source"] != source:
        raise ValueError("The receipt is for a card at a different location.")
    root_fd = engine._open_dir_nofollow(source)
    counts, same = {"recorded": 0, "wrong": 0, "unknown": 0}, True
    try:
        for i, row in enumerate(rows, 1):
            told, done = 0.0, 0

            def tick(count):
                nonlocal told, done
                done += count
                if time.monotonic() - told >= 0.5:
                    told = time.monotonic()
                    notify("progress", text=f"{i} of {len(rows)}: {row['relative']}, "
                                            f"{100 * (done % max(row['bytes'], 1)) // max(row['bytes'], 1)}%")

            paths = [c["path"] for c in catalog.copies(db, row) if c["online"] and c["run"] == row["run"]]
            finding = compare(root_fd, row, paths, tick)
            if finding == catalog.READ_ERROR:
                for run_id in catalog.runs_with(db, row):
                    notify("readError", text=row["relative"], run=run_id)
            kind = ("recorded" if finding in (catalog.RECORDED, catalog.READ_ONCE_WRONG)
                    else "wrong" if finding == catalog.READ_ERROR else "unknown")
            counts[kind] += 1
            same = same and finding == catalog.RECORDED
            catalog.save_reread(db, row["id"], finding)
    finally:
        os.close(root_fd)
    parts = [f"{counts[k]} {label}" for k, label in (
        ("recorded", "recorded damaged"), ("wrong", "read error" if counts["wrong"] == 1 else "read errors"), ("unknown", "not compared")) if counts[k]]
    notify("complete", text="Card reread: " + ", ".join(parts), clean=same)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run")
    parser.add_argument("--source", required=True)
    parser.add_argument("--clip")
    args = parser.parse_args()
    try:
        with closing(catalog.connect()) as db:
            reread(db, args.run, args.source, args.clip)
        return 0
    except KeyboardInterrupt:
        return 130
    except (OSError, sqlite3.Error, ValueError, RuntimeError) as exc:
        print(str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

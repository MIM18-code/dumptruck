"""Read local offload receipts without requiring the original drives."""

import os
from pathlib import Path
from uuid import UUID

from . import hasher, report


def home():
    return Path(os.environ.get("DUMPTRUCK_HOME") or
                os.path.expanduser("~/Library/Application Support/Dumptruck"))


def local_receipts(label=None):
    root = home() / "reports"
    if not root.is_dir() or root.is_symlink():
        return
    for folder in ([root / label] if label else root.iterdir()):
        if folder.is_symlink() or not folder.is_dir():
            continue
        for path in folder.glob("*.receipt.json"):
            if not path.is_symlink() and path.is_file():
                yield path


def locations(receipt, item):
    """Yield the path actually used on each reported destination."""
    label = receipt["label"]
    if not label or label in (".", "..") or os.path.basename(label) != label:
        raise ValueError("Receipt has an invalid roll name.")
    for destination in receipt.get("destinations", []):
        root = os.path.join(destination, label)
        if not os.path.isabs(root) or os.path.normpath(root) != root:
            continue
        state = item.get("status", {}).get(root)
        if state not in ("verified", "skipped", "trusted", "size-only"):
            continue
        relative = item.get("saved_as", {}).get(root, item["path"])
        hasher._validate_relative_path(relative)
        yield root, relative, state


def transfer(label, run):
    """This Mac's receipt for exactly this run, or None."""
    run = str(UUID(run))
    for path in local_receipts(label):
        if path.name.endswith(f"_{run[:8]}.receipt.json"):
            receipt = report.load_and_validate_receipt(path)
            if receipt["job_id"] == run:
                return receipt
    return None


def original_files(source, label, run):
    """Match a deferred source to the exact transfer, including numbered files."""
    receipt = transfer(label, run)
    if receipt is not None:
        if (receipt.get("secondary_of") or receipt.get("errors")
                or receipt["attestation"].get("damaged_destinations", 0)):
            raise ValueError("Choose a verified original transfer with no errors.")
        files = {}
        for item in receipt["files"]:
            copies = {root: (name, state) for root, name, state in locations(receipt, item)}
            if source not in copies:
                raise ValueError(f"The receipt for {item['path']} has no copy at {source}.")
            name, state = copies[source]
            digest = item["hashes"].get("xxh64")
            if not digest or state not in ("verified", "skipped") or name in files:
                raise ValueError("The original receipt does not verify this complete source.")
            files[name] = (item["size"], digest)
        if files and len(files) == receipt["files_total"]:
            retained = receipt.get("retained_files", {})
            if not isinstance(retained, dict) or not isinstance(retained.get(source, {}), dict):
                raise ValueError("The prior file list in this receipt is invalid.")
            for name, record in retained.get(source, {}).items():
                hasher._validate_relative_path(name)
                if (name in files or not isinstance(record, list) or len(record) != 2
                        or type(record[0]) is not int or record[0] < 0
                        or not isinstance(record[1], str) or len(record[1]) != 16):
                    raise ValueError("A retained file has no usable original checksum.")
                files[name] = tuple(record)
            return files
    raise ValueError("The local receipt for this transfer is unavailable. Keep the original copies.")

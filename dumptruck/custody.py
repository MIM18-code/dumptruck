"""Validate incoming ASC MHL histories on the source before committing copies."""

from dataclasses import dataclass, field
import os
from pathlib import Path
import re
import unicodedata

from . import hasher, mhl

_GENERATION = re.compile(r"^[0-9]{4,}_.*\.mhl$")
_SIDECAR = re.compile(r"^.+_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}Z?(?:_[0-9]+)?\.mhl$")


def key(path):
    return unicodedata.normalize("NFC", path)


def require_present(original, entries):
    """Name the first clip of the original offload an archive source lost.

    Runs before anything that needs the backup's own checksum history, which
    can be gone too. The app reads this wording as damage to that backup.
    """
    sizes = {key(e.rel_path): e.size for e in entries}
    for path, (size, _digest) in original.items():
        if sizes.get(key(path)) != size:
            raise RuntimeError(f"Incoming ASC MHL: {path} is missing or has changed size.")


def check_shuttle_chains(source_fd, entries, destinations):
    """An existing nested roll must keep its original, single chain file."""
    for entry in entries:
        path = entry.rel_path
        if not path.casefold().endswith("/ascmhl/ascmhl_chain.xml"):
            continue
        incoming = None
        for root, fd in destinations.items():
            try:
                existing = hasher.file_identity_at(fd, path)
            except FileNotFoundError:
                continue
            if existing[2] == entry.size:
                if incoming is None:
                    incoming, _ = hasher.hash_file_at(source_fd, path, ["xxh64"])
                current, _ = hasher.hash_file_at(fd, path, ["xxh64"])
                if current == incoming:
                    continue
            raise RuntimeError(f"{root} already contains a different checksum history at {path}. "
                               "Choose a new shuttle label to keep both rolls intact.")


@dataclass
class SourceProof:
    expected: dict = field(default_factory=dict)
    scopes: dict = field(default_factory=dict)
    formats: set = field(default_factory=set)
    # Non-ASC or legacy manifest present; preserve it without clearing the source.
    opaque: bool = False
    # What an archive's source held at its original offload, for the recheck.
    original: dict = field(default=None, compare=False)

    def require_original(self, original, entries):
        self.original = original
        if "" not in self.scopes or self.opaque or not original:
            raise RuntimeError("The archive source needs a complete ASC MHL history.")
        sizes = {key(e.rel_path): e.size for e in entries}
        expected = {key(path): record for path, record in original.items()}
        actual = {path: (sizes[path], hashes.get("xxh64")) for path, hashes in self.expected.items()}
        if len(expected) != len(original) or actual != expected:
            raise RuntimeError("The archive source differs from its original offload receipt.")

    def compare(self, path, hashes):
        expected = self.expected.get(key(path), {})
        for fmt, value in expected.items():
            if hashes.get(fmt) != value:
                return (f"{path} does not match the incoming ASC MHL ({fmt}). "
                        "Keep the original and recover this file from another copy.")
        return None


def _is_metadata(relative):
    if relative.startswith(("ascmhl/", "ascmhl_camera/")):
        return True
    return "/" not in relative and (
        relative.endswith(".receipt.json") or bool(_SIDECAR.fullmatch(relative))
    )


def _merge_records(prefix, pin, records, sizes, proof, *, partial=False, child=""):
    scope = key(prefix)
    proof.scopes[scope] = pin
    covered = set()
    for name, info in records.items():
        rel = key(name)
        if child:
            if not rel.startswith(child + "/"):
                continue
            rel = rel[len(child) + 1:]
        else:
            rel = key(os.path.join(prefix, name))
        if partial and rel not in sizes:
            continue
        if rel in covered or not info["hashes"]:
            raise RuntimeError(f"Ambiguous or unsupported incoming checksum for {rel}")
        covered.add(rel)
        if sizes.get(rel) != info["size"]:
            raise RuntimeError(f"Incoming ASC MHL: {rel} is missing or has changed size.")
        hashes = proof.expected.setdefault(rel, {})
        for fmt, digest in info["hashes"].items():
            if fmt in hashes and hashes[fmt] != digest:
                raise RuntimeError(f"Incoming ASC MHL histories disagree about {rel}")
            hashes[fmt] = digest
            proof.formats.add(fmt)
        if len(proof.expected) > mhl.MAX_MANIFEST_ENTRIES:
            raise RuntimeError("Too many incoming checksum records.")
    return scope, covered


def _load_scope(root_fd, prefix, required, open_dir, sizes, proof, partial):
    folder = open_dir(root_fd, prefix)
    try:
        try:
            fd = open_dir(folder, mhl.ASCMHL_DIR)
        except FileNotFoundError:
            if required:
                raise RuntimeError(f"Incoming ASC MHL at {prefix or 'source'} is unavailable.")
            return None
        try:
            names = os.listdir(fd)
        finally:
            os.close(fd)
        if not any(n == "ascmhl_chain.xml" or _GENERATION.fullmatch(n) for n in names):
            if not names or any(n == ".dumptruck-lock" or n.startswith("ascmhl_chain.")
                                or re.match(r"^\d{4,}_.+\.mhl\.", n) for n in names):
                raise RuntimeError(f"Incoming ASC MHL at {prefix or 'source'} has no readable history.")
            # Some cameras place unrelated vendor files in a folder named
            # ascmhl. Preserve those files but withhold release.
            proof.opaque = True
            return None
        problems, records, pin = mhl.load_validated_history_bound(
            prefix or ".", root_fd=folder)
        if problems or not records:
            why = problems[0] if problems else "no usable checksums"
            raise RuntimeError(f"Incoming ASC MHL at {prefix or 'source'}: {why}. "
                               "Verify the source before copying.")
        return _merge_records(prefix, pin, records, sizes, proof, partial=partial)
    finally:
        os.close(folder)


def _parent_histories(source, device, sizes, proof):
    """A selected subfolder inherits its containing roll's recorded checksums."""
    root = Path(source).resolve()
    for parent in root.parents:
        if parent.stat().st_dev != device:
            break
        try:
            (parent / mhl.ASCMHL_DIR).lstat()
        except FileNotFoundError:
            continue
        problems, records, pin = mhl.load_validated_history_bound(str(parent))
        if problems or not records:
            raise RuntimeError(f"Incoming ASC MHL at {parent}: {problems[0] if problems else 'no checksums'}")
        child = key(str(root.relative_to(parent)))
        _, covered = _merge_records(str(parent), pin, records, sizes, proof, partial=True, child=child)
        for path in sizes:
            if path not in covered and not _is_metadata(os.path.join(child, path)):
                raise RuntimeError(f"Incoming ASC MHL at {parent} does not account for {path}.")


def source_proof(root_fd, entries, directories, has_root_history, open_dir, source, partial=False):
    """Read incoming ASC MHL histories from pinned source descriptors.

    Never writes to the source and never opens paths from XML; every manifest
    entry must match a file from the source scan. Non-ASC folders stay opaque,
    and broken chains fail closed.
    """
    proof = SourceProof()
    candidates = {os.path.dirname(p) for p in directories
                  if os.path.basename(p).casefold() == mhl.ASCMHL_DIR}
    if has_root_history:
        candidates.add("")
    sidecars = {os.path.dirname(e.rel_path) for e in entries
                if _SIDECAR.fullmatch(os.path.basename(e.rel_path))}
    required = candidates.copy()
    if partial:
        # A pick enumerates only its own ancestors, never their siblings.
        candidates.update(directories)
        candidates.add("")
    sizes = {key(e.rel_path): e.size for e in entries}
    if len(sizes) != len(entries):
        raise RuntimeError("Ambiguous Unicode paths in the source inventory.")
    _parent_histories(source, os.fstat(root_fd).st_dev, sizes, proof)
    accounted = {}
    for prefix in sorted(candidates):
        loaded = _load_scope(root_fd, prefix, prefix in required, open_dir, sizes, proof, partial)
        if loaded is not None:
            scope, covered = loaded
            accounted[scope] = covered
    # Standalone legacy .mhl sidecars do not clear the source.
    if any(key(prefix) not in proof.scopes for prefix in sidecars):
        proof.opaque = True
    # Check each file against its ancestor histories only.
    for path in sizes:
        scope = os.path.dirname(path)
        while True:
            covered = accounted.get(scope)
            if covered is not None and path not in covered:
                relative = path[len(scope) + 1:] if scope else path
                if not _is_metadata(relative):
                    raise RuntimeError(f"Incoming ASC MHL does not account for {path}. "
                                       "Verify the original roll before copying.")
            if not scope:
                break
            scope = os.path.dirname(scope)
    return proof

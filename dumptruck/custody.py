"""Validate histories that arrive *with* the source, including a shuttle of rolls.

A destination hash proves agreement with the bytes delivered by the reader.
An incoming manifest supplies an independent expectation for those bytes.
Read the small manifests first and compare with the streaming source hashes
before allowing a staged file to be committed.
"""

from dataclasses import dataclass, field
import os
import re
import unicodedata

from . import mhl

_GENERATION = re.compile(r"^[0-9]{4,}_.*\.mhl$")
_SIDECAR = re.compile(r"^.+_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{6}Z?(?:_[0-9]+)?\.mhl$")


def key(path):
    return unicodedata.normalize("NFC", path)


@dataclass
class SourceProof:
    expected: dict = field(default_factory=dict)
    scopes: dict = field(default_factory=dict)
    formats: set = field(default_factory=set)
    # A non-ASC vendor history can still be preserved as opaque data. Do
    # not represent an unreadable manifest as an independently checked one.
    opaque: bool = False

    def compare(self, path, hashes):
        expected = self.expected.get(key(path), {})
        for fmt, value in expected.items():
            if hashes.get(fmt) != value:
                return (f"{path} does not match the incoming ASC MHL ({fmt}). "
                        "Keep the original and recover this file from another copy.")
        return None


def source_proof(root_fd, entries, directories, has_root_history, open_dir):
    """Read the pinned histories without creating files on the source.

    A folder named ascmhl with arbitrary vendor data is not an ASC chain.
    A *broken* chain, including one missing its XML index, must never be
    mistaken for a new original. Never trust a path taken from an XML file
    as a path to open. It must match a member of the source scan.
    """
    proof = SourceProof()
    candidates = {os.path.dirname(p) for p in directories
                  if os.path.basename(p).casefold() == mhl.ASCMHL_DIR}
    if has_root_history:
        candidates.add("")
    sidecars = {os.path.dirname(e.rel_path) for e in entries
                if _SIDECAR.fullmatch(os.path.basename(e.rel_path))}
    if not candidates and not sidecars:
        return proof
    sizes = {key(e.rel_path): e.size for e in entries}
    if len(sizes) != len(entries):
        raise RuntimeError("Ambiguous Unicode paths in the source inventory.")
    accounted = {}
    for prefix in sorted(candidates):
        folder = open_dir(root_fd, prefix)
        try:
            try:
                fd = open_dir(folder, mhl.ASCMHL_DIR)
            except FileNotFoundError:
                # Case-sensitive source with a differently named directory.
                if prefix or not has_root_history:
                    continue
                raise
            try:
                names = os.listdir(fd)
            finally:
                os.close(fd)
            if not any(n == "ascmhl_chain.xml" or _GENERATION.fullmatch(n) for n in names):
                if not prefix:
                    proof.opaque = True
                continue
            problems, records, pin = mhl.load_validated_history_bound(
                prefix or ".", root_fd=folder)
            if problems or not records:
                why = problems[0] if problems else "no usable checksums"
                raise RuntimeError(f"Incoming ASC MHL at {prefix or 'source'}: {why}. "
                                   "Verify the source before copying.")
            scope = key(prefix)
            proof.scopes[scope] = pin
            covered = accounted[scope] = set()
            for name, info in records.items():
                rel = key(os.path.join(prefix, name))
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
        finally:
            os.close(folder)
    for prefix in sidecars:
        if key(prefix) not in proof.scopes:
            # A legacy .mhl alone may belong to another product. Preserve
            # the data but withhold independent clearance for this source.
            proof.opaque = True
    # Compare each file only with its ancestor histories. Avoid a scan per
    # roll when a drive contains hundreds of unrelated cards.
    for path in sizes:
        scope = os.path.dirname(path)
        while True:
            if scope in accounted and path not in accounted[scope]:
                relative = path[len(scope) + 1:] if scope else path
                if not (relative.startswith(("ascmhl/", "ascmhl_camera/"))
                        or ("/" not in relative and
                            (relative.endswith(".receipt.json") or _SIDECAR.fullmatch(relative)))):
                    raise RuntimeError(f"Incoming ASC MHL does not account for {path}. "
                                       "Verify the original roll before copying.")
            if not scope:
                break
            scope = os.path.dirname(scope)
    return proof

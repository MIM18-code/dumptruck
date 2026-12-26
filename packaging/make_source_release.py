#!/usr/bin/env python3
"""Export the reviewed public files without private assets or Git history."""
import argparse
import gzip
import hashlib
import io
from pathlib import Path, PurePosixPath
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parent.parent
FILE_LIST = ROOT / "packaging/public-source-files.txt"
# Directories whose files the public build needs. A file here that is not in
# the list would export an archive that does not compile.
GUARDED = ('dumptruck/', 'DumptruckApp/', 'tests/', 'assets/', 'xsd/', 'LICENSES/')
# Private files under a guarded directory, each with a one-line reason.
PRIVATE_EXCLUDE = frozenset()


def collect(root=ROOT, file_list=FILE_LIST):
    names = file_list.read_text().splitlines()
    if not names or len(names) != len(set(names)):
        raise ValueError("Public source list is empty or contains duplicates")
    result = []
    for name in names:
        rel = PurePosixPath(name)
        if not name or rel.is_absolute() or '..' in rel.parts or str(rel) != name:
            raise ValueError(f"Invalid release path: {name}")
        path = root / name
        if any(p.is_symlink() for p in [path, *path.parents] if p != root.parent):
            raise ValueError(f"Release symlink is forbidden: {name}")
        if not path.is_file():
            raise ValueError(f"Missing release input: {name}")
        result.append((name, path.read_bytes(), 0o755 if path.stat().st_mode & 0o111 else 0o644))
    return result


def check_complete(root, names):
    try:
        out = subprocess.run(['git', '-C', str(root), 'ls-files', '--cached', '--others', '--exclude-standard', '-z'],
                             check=True, capture_output=True).stdout.decode()
        tracked = set(subprocess.run(['git', '-C', str(root), 'ls-files', '--cached', '-z'],
                                     check=True, capture_output=True).stdout.decode().split('\0'))
    except (OSError, subprocess.CalledProcessError) as error:
        raise ValueError(f"Cannot compare the file list with git (run this in the private checkout): {error}")
    missing = sorted(f for f in out.split('\0') if f.startswith(GUARDED) and f not in names and f not in PRIVATE_EXCLUDE)
    if missing:
        raise ValueError("Files missing from public-source-files.txt: " + ', '.join(missing))
    # A listed file that was never committed would publish work nobody reviewed.
    untracked = sorted(names - tracked)
    if untracked:
        raise ValueError("Listed files not committed to git: " + ', '.join(untracked))


def stage_engine(destination, root=ROOT, file_list=FILE_LIST):
    """Both disk images must contain exactly the engine in the public sources.

    This also runs in an extracted source release, where there is no .git.
    """
    expected = {name for name in file_list.read_text().splitlines()
                if name.startswith("dumptruck/") and name.endswith(".py")}
    package = root / "dumptruck"
    actual = {path.relative_to(root).as_posix() for path in package.glob("*.py")}
    if not expected or expected != actual:
        raise ValueError("Engine differs from public-source-files.txt: "
                         + ", ".join(sorted(expected ^ actual)))
    paths = [root / name for name in sorted(expected)]
    if package.is_symlink() or any(p.is_symlink() or not p.is_file() for p in paths):
        raise ValueError("Engine sources must be regular files in dumptruck/")
    destination.mkdir()
    for path in paths:
        (destination / path.name).write_bytes(path.read_bytes())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage-engine", type=Path, metavar="DIR",
                        help="copy only reviewed engine modules into a new bundle directory")
    args = parser.parse_args()
    if args.stage_engine:
        stage_engine(args.stage_engine)
        return
    files = collect()
    names = {name for name, _, _ in files}
    check_complete(ROOT, names)
    if not {'LICENSE', 'NOTICE', 'THIRD_PARTY_NOTICES.md'} <= names:
        raise ValueError("Release must contain license and notices")
    manifest = ''.join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data, _ in files)
    dist = ROOT / 'packaging/dist'
    dist.mkdir(parents=True, exist_ok=True)
    # A content-derived name preserves previous exports and identifies dirty-tree changes.
    digest = hashlib.sha256(manifest.encode()).hexdigest()[:16]
    output = dist / f'dumptruck-source-{digest}.tar.gz'
    with output.open('xb') as stream:
        # mtime=0 and no filename keep the gzip header fixed, so the same tree
        # always gives the same archive bytes and checksum.
        with gzip.GzipFile(filename='', fileobj=stream, mode='wb', mtime=0) as packed:
            with tarfile.open(fileobj=packed, mode='w') as archive:
                for name, data, mode in files + [('SOURCE_SHA256SUMS', manifest.encode(), 0o644)]:
                    info = tarfile.TarInfo('dumptruck/' + name)
                    info.size, info.mode, info.mtime = len(data), mode, 0
                    archive.addfile(info, io.BytesIO(data))
    print(output)
    print(f'{len(files)} files; archive SHA-256 {hashlib.sha256(output.read_bytes()).hexdigest()}')


if __name__ == '__main__':
    main()

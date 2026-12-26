#!/usr/bin/env python3
"""Reject an incomplete or changed prepared runtime before app packaging."""
import hashlib
import json
from pathlib import Path
import sys

if sys.version_info < (3, 11):
    raise SystemExit('Dumptruck packaging needs Python 3.11 or later (hashlib.file_digest); put a newer python3 first on PATH.')


def verify(root):
    root = root.resolve()
    records = json.loads((root / 'MANIFEST.json').read_text())
    actual = {p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file() or p.is_symlink()}
    if actual != set(records) | {'MANIFEST.json'}:
        raise ValueError('Runtime file inventory changed; prepare it again.')
    for name, record in records.items():
        path = root / name
        if not path.resolve().is_relative_to(root):
            raise ValueError(f'Runtime path escapes its directory: {name}')
        if 'symlink' in record:
            if not path.is_symlink() or str(path.readlink()) != record['symlink']:
                raise ValueError(f'Runtime symlink changed: {name}')
        else:
            with path.open('rb') as stream:
                digest = hashlib.file_digest(stream, 'sha256').hexdigest()
            if path.is_symlink() or digest != record['sha256']:
                raise ValueError(f'Runtime file changed: {name}')
    for name in ['.venv/bin/python', '.venv/bin/ffmpeg', '.venv/bin/ffprobe', 'legal/PYTHON.json', 'legal/python/LICENSE.zlib-ng.txt', 'legal/runtime-sources.json', 'legal/ffmpeg/build_ffmpeg.sh']:
        if name not in records:
            raise ValueError(f'Missing runtime component or notice: {name}')
    # An older runtime can be perfectly consistent with its own inventory.
    # Check it against the inputs of the checkout being built as well.
    recipes = Path(__file__).resolve().parent
    sources = json.loads((recipes / 'runtime-sources.json').read_text())
    if (sources != json.loads((root / 'legal/runtime-sources.json').read_text())
            or (recipes / 'build_ffmpeg.sh').read_bytes()
            != (root / 'legal/ffmpeg/build_ffmpeg.sh').read_bytes()):
        raise ValueError('Runtime pins or FFmpeg build script changed. Prepare the runtime again.')
    notice = f"legal/ffmpeg/{sources['ffmpeg']['file']}"
    if notice not in records:
        raise ValueError(f'Missing runtime component or notice: {notice}')
    if records[notice]['sha256'] != sources['ffmpeg']['sha256']:
        raise ValueError('Bundled FFmpeg source does not match the pinned archive.')
    print('Prepared runtime inventory and hashes verified.')


if __name__ == '__main__':
    verify(Path(sys.argv[1]))

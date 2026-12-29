"""Read-only drive lookup for the Mac backup queue. No result grants clearance."""

import json
import os
import re
import sys

from . import macio


def lookup(path):
    if not os.path.isabs(path) or os.path.realpath(path) != path:
        return None
    try:
        fd = os.open(path, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
        try:
            volume = macio.describe_volume(fd)
            if not volume or not volume[2]:
                return None
            original = os.fstat(fd)
            stores = macio.physical_stores(path)
            if not stores or stores == macio.UNKNOWN_DEVICE or not os.path.samestat(original, os.stat(path)):
                return None
            if not all(re.fullmatch(r"disk[0-9]+", drive) for drive in stores):
                return None
            return {"fileID": f"{original.st_dev}:{original.st_ino}", "disks": sorted(stores)}
        finally:
            os.close(fd)
    except OSError:
        return None


if __name__ == "__main__":
    print(json.dumps({path: info for path in sys.argv[1:] if (info := lookup(path))}))

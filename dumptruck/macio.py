"""macOS-specific fd flags for cache-honest I/O + physical device topology.

The load-bearing rule (measured): F_NOCACHE does NOT purge pages already in the
unified buffer cache, so it must be set on the DESTINATION WRITE fd before the
first byte is written. Then the verify re-read is a guaranteed device read.
Plain fsync() on macOS only reaches the drive cache; F_FULLFSYNC reaches media.

Every setter returns whether the syscall actually succeeded — the attestation
must reflect reality, never assumption (bug-hunt finding: hard-coded flags).
"""

import fcntl
import sys

IS_MACOS = sys.platform == "darwin"

# Not exposed by the fcntl module by name; from this SDK's sys/fcntl.h.
F_NOCACHE_EXT = 112

# Shared fail-closed sentinel: unresolvable topology must NEVER count as an
# independent device (bug-hunt finding: fail-open st_dev fallback).
UNKNOWN_DEVICE = "unknown"


def _set(fd, cmd, arg=1) -> bool:
    try:
        fcntl.fcntl(fd, cmd, arg)
        return True
    except OSError:
        return False


def setup_source_fd(fd) -> bool:
    if not IS_MACOS:
        return False
    ok = _set(fd, fcntl.F_NOCACHE)
    _set(fd, fcntl.F_RDAHEAD)
    return ok


def setup_dest_write_fd(fd) -> bool:
    if not IS_MACOS:
        return False
    # F_NOCACHE_EXT relaxes the size/alignment restrictions for uncached writes;
    # fall back to plain F_NOCACHE where unsupported.
    return _set(fd, F_NOCACHE_EXT) or _set(fd, fcntl.F_NOCACHE)


def setup_verify_fd(fd) -> bool:
    if not IS_MACOS:
        return False
    ok = _set(fd, fcntl.F_NOCACHE)
    _set(fd, fcntl.F_RDAHEAD)
    return ok


def setup_fresh_fd(fd) -> bool:
    """setup_verify_fd for a file another app may have read already.

    F_NOCACHE still returns pages that are in memory. This drops them first
    and reports True only when macOS says none are left.
    """
    return _drop_cached(fd) and setup_verify_fd(fd)


def _drop_cached(fd, window=1 << 30):
    if not IS_MACOS:
        return False
    import ctypes
    import mmap
    import os

    libc = ctypes.CDLL(None, use_errno=True)
    libc.mmap.restype = ctypes.c_void_p
    libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                          ctypes.c_int, ctypes.c_int, ctypes.c_longlong]
    libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    libc.msync.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
    libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p]
    MS_INVALIDATE = 2  # sys/mman.h
    size = os.fstat(fd).st_size
    for start in range(0, size, window):
        length = min(window, size - start)
        pages = (length + mmap.PAGESIZE - 1) // mmap.PAGESIZE
        resident = ctypes.create_string_buffer(pages)
        at = libc.mmap(None, length, mmap.PROT_READ, mmap.MAP_SHARED, fd, start)
        if at == ctypes.c_void_p(-1).value:
            return False
        try:
            if (libc.msync(at, length, MS_INVALIDATE) != 0
                    or libc.mincore(at, length, resident) != 0
                    or any(page & 1 for page in resident.raw)):
                return False
        finally:
            libc.munmap(at, length)
    return True


def full_fsync(fd) -> bool:
    """True only when the full flush-to-media primitive succeeded."""
    return flush_to_media(fd)[0] is None


def flush_to_media(fd):
    """(full_err, fsync_err). full_err is None when F_FULLFSYNC reached media,
    else its errno; then plain fsync() runs so the bytes get as far as they
    can, and fsync_err is its errno or None. Network volumes (SMB, WebDAV)
    refuse F_FULLFSYNC outright (measured ENOTTY on WebDAV) while fsync()
    succeeds: on SMB that fsync is the server flush request."""
    import errno
    import os

    err = errno.ENOTSUP
    if IS_MACOS:
        try:
            fcntl.fcntl(fd, fcntl.F_FULLFSYNC, 0)
            return None, None
        except OSError as e:
            err = e.errno
    try:
        os.fsync(fd)
    except OSError as e:
        return err, e.errno
    return err, None


MNT_LOCAL = 0x00001000


def describe_volume(fd):
    """(mount point, filesystem type, is_local, mounted-from) for the volume
    holding fd, or None. Read during the pinned lifetime; the engine counts a
    network share as a drive only through share_counts()."""
    if not IS_MACOS:
        return None
    try:
        import ctypes
        import platform

        class _Statfs(ctypes.Structure):
            # struct statfs, 64-bit inode layout (sys/mount.h).
            _fields_ = [
                ("f_bsize", ctypes.c_uint32), ("f_iosize", ctypes.c_int32),
                ("f_blocks", ctypes.c_uint64), ("f_bfree", ctypes.c_uint64),
                ("f_bavail", ctypes.c_uint64), ("f_files", ctypes.c_uint64),
                ("f_ffree", ctypes.c_uint64), ("f_fsid", ctypes.c_int32 * 2),
                ("f_owner", ctypes.c_uint32), ("f_type", ctypes.c_uint32),
                ("f_flags", ctypes.c_uint32), ("f_fssubtype", ctypes.c_uint32),
                ("f_fstypename", ctypes.c_char * 16),
                ("f_mntonname", ctypes.c_char * 1024),
                ("f_mntfromname", ctypes.c_char * 1024),
                ("f_flags_ext", ctypes.c_uint32), ("f_reserved", ctypes.c_uint32 * 7),
            ]

        libc = ctypes.CDLL(None, use_errno=True)
        name = "fstatfs$INODE64" if platform.machine() == "x86_64" else "fstatfs"
        fn = getattr(libc, name)
        fn.argtypes = [ctypes.c_int, ctypes.POINTER(_Statfs)]
        st = _Statfs()
        if fn(fd, ctypes.byref(st)) != 0:
            return None
        return (st.f_mntonname.decode("utf-8", "replace"),
                st.f_fstypename.decode("utf-8", "replace"),
                bool(st.f_flags & MNT_LOCAL),
                st.f_mntfromname.decode("utf-8", "replace"))
    except Exception:  # noqa: BLE001 — a description must never break a copy
        return None


def fsync_dir(path) -> bool:
    """Sync a directory so a just-renamed entry survives power loss."""
    import os

    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return False
    try:
        return full_fsync(fd)
    finally:
        os.close(fd)


_SHARE_KINDS = {"smbfs": "SMB", "nfs": "NFS", "webdav": "WebDAV", "afpfs": "AFP"}


def share_label(volume):
    """'FOLIAGE (SMB)' for a network volume from describe_volume()."""
    import os

    mount, fstype = volume[0], volume[1]
    return f"{os.path.basename(mount) or mount} ({_SHARE_KINDS.get(fstype, fstype)})"


def share_endpoint(volume):
    """(host, port) a network volume is mounted from; host None if unparseable.
    //user@host[:port]/share (SMB, AFP), host:/path (NFS), http(s)://host/."""
    from urllib.parse import unquote, urlsplit

    src = volume[3] if len(volume) > 3 else ""
    port = None
    if src.startswith("//"):
        host = src[2:].split("/", 1)[0].rsplit("@", 1)[-1]
        if host.startswith("["):
            # [IPv6]:port. Anything else after the bracket is malformed.
            inner, sep, rest = host[1:].partition("]")
            if not sep or (rest and not (rest.startswith(":") and rest[1:].isdigit())):
                return None, None
            host, port = inner, (int(rest[1:]) if rest else None)
        elif host.count(":") == 1:
            host, _, p = host.partition(":")
            if not p.isdigit():
                return None, None
            port = int(p)
        elif ":" in host:
            return None, None  # bare IPv6 without brackets: ambiguous
    elif src.startswith(("http://", "https://")):
        parts = urlsplit(src)
        host = parts.hostname or ""
        try:
            port = parts.port or (443 if parts.scheme == "https" else 80)
        except ValueError:
            return None, None
    elif ":/" in src:
        host = src.split(":/", 1)[0]
    else:
        return None, None
    host = unquote(host).strip().strip("[]").lower().rstrip(".")
    return (host or None), port


def _ip_is_this_mac(addr):
    """True unless binding to addr fails with EADDRNOTAVAIL, the one answer
    that proves it belongs to another machine. Any other error fails closed."""
    import errno
    import ipaddress
    import socket

    try:
        ip = ipaddress.ip_address(addr)
    except ValueError:
        return True
    if ip.is_loopback or ip.is_unspecified:
        return True
    if ip.version == 6 and ip.is_link_local:
        # smbutil drops the interface scope, and an unscoped bind of this
        # Mac's own link-local address fails with EADDRNOTAVAIL. Try it on
        # every interface; it is remote only if no interface owns it.
        try:
            scopes = [index for index, _name in socket.if_nameindex()]
        except OSError:
            return True
        if not scopes:
            return True
        bare = str(ip).split("%")[0]
        for scope in scopes:
            try:
                with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as sock:
                    sock.bind((bare, 0, 0, scope))
                return True
            except OSError as e:
                if e.errno != errno.EADDRNOTAVAIL:
                    return True
        return False
    family = socket.AF_INET6 if ip.version == 6 else socket.AF_INET
    try:
        with socket.socket(family, socket.SOCK_DGRAM) as sock:
            sock.bind((addr, 0))
        return True
    except OSError as e:
        return e.errno != errno.EADDRNOTAVAIL


def smb_server_addresses(mount):
    """The server addresses the SMB share mounted at `mount` is actually
    connected to, one per channel, as macOS reports them; None when that
    can't be read for certain. Unlike the name in the mount source, this is
    the live connection of this one mount."""
    import json
    import subprocess

    # A timeout gets one more ask. The app pauses a transfer by suspending
    # this process. A pause that lands inside the query outlives the
    # deadline, and the answer smbutil gave meanwhile is thrown away with
    # it; "unknown" then withdraws a healthy share for the rest of the job
    # (Codex review of the Pause change, 2026-11-12). A share that really
    # cannot be read times out the second time too.
    out = None
    for _attempt in range(2):
        try:
            out = subprocess.run(["smbutil", "multichannel", "-m", mount, "-x", "-f", "json"],
                                 capture_output=True, text=True, timeout=10)
            break
        except subprocess.TimeoutExpired:
            continue
        except (OSError, subprocess.SubprocessError):
            return None
    if out is None:
        return None
    if out.returncode != 0:
        return None
    try:
        data = json.loads(out.stdout)
    except ValueError:
        return None
    if not isinstance(data, dict) or list(data) != [mount]:
        return None
    channels = data[mount].get("multi_channel_status") if isinstance(data[mount], dict) else None
    if not isinstance(channels, dict) or not channels:
        return None
    addrs = set()
    for channel in channels.values():
        addr = channel.get("server_inet") if isinstance(channel, dict) else None
        if not isinstance(addr, str) or not addr.strip():
            return None
        addrs.add(addr.strip().strip("[]"))
    return addrs


def share_on_this_mac(volume):
    """True unless the share provably lives on another machine. An SMB mount
    is judged by the server address its own connection uses (smbutil); any
    other share, or an SMB mount whose connection can't be read, only by an
    IP literal in its mount source. A name alone is never proof: it can point
    back to this Mac (Sol rounds 2-5). Everything else fails closed."""
    import ipaddress

    if volume[1] == "smbfs":
        addrs = smb_server_addresses(volume[0])
        if addrs:
            return any(_ip_is_this_mac(addr) for addr in addrs)
    host, _port = share_endpoint(volume)
    if not host:
        return True
    try:
        ipaddress.ip_address(host)
    except ValueError:
        return True
    return _ip_is_this_mac(host)


def flush_failure_text(err, volume, fsync_err=None):
    """Operator-facing reason a destination could not flush to media."""
    import errno as _errno

    code = _errno.errorcode.get(err, str(err))
    if fsync_err is not None:
        sync_code = _errno.errorcode.get(fsync_err, str(fsync_err))
        where = share_label(volume) if volume is not None else "the destination"
        return (f"F_FULLFSYNC failed ({code}) and plain fsync also failed "
                f"({sync_code}) on {where}")
    if volume is None:
        return f"F_FULLFSYNC failed ({code}); plain fsync was used"
    mount, fstype, local = volume[0], volume[1], volume[2]
    if not local and err in (_errno.ENOTTY, _errno.ENOTSUP):
        # A DIT reads this, not a kernel engineer: network shares never
        # confirm a flush, and that is normal, not a fault.
        # Durability only: verification results live elsewhere (a Fast run
        # never reads back, so this must not claim it did).
        return (f"{share_label(volume)} is a network share: the server accepted "
                "the sync, but macOS can't confirm from this Mac that the copy "
                "is on the server's disks")
    where = "network" if not local else "local"
    return f"{mount} ({fstype}, {where}) rejected F_FULLFSYNC ({code}); plain fsync was used"


_device_cache: dict = {}


def physical_device_id(path) -> str:
    """Display-friendly physical identity string, or UNKNOWN_DEVICE.
    Independence decisions must use physical_stores() — a fused/multi-store
    container flattened to one string hides shared underlying disks."""
    stores = physical_stores(path)
    if stores == UNKNOWN_DEVICE or not stores:
        return UNKNOWN_DEVICE
    return "+".join(sorted(stores))


def physical_stores(path, _depth=0):
    """Resolve a path to the SET of underlying whole disks (frozenset), or
    UNKNOWN_DEVICE.

    Two destinations are not two copies if they're volumes on one device (two
    APFS volumes on one SSD, two shares on one RAID). The key must therefore be
    the PHYSICAL disks: for APFS volumes that means the container's physical
    stores' whole disks — never the per-volume DiskUUID (which made every APFS
    volume look like its own device) and never st_dev (fail-open). Fusion/RAID
    containers return EVERY member disk so callers can require pairwise-disjoint
    sets (two containers sharing one member disk are NOT independent copies).
    Anything unresolvable returns the shared UNKNOWN_DEVICE sentinel, which the
    attestation must count as zero independent devices.
    """
    import os
    import plistlib
    import re
    import subprocess

    try:
        dev = os.stat(path).st_dev
    except OSError:
        return UNKNOWN_DEVICE
    if dev in _device_cache:
        return _device_cache[dev]

    result = UNKNOWN_DEVICE
    if IS_MACOS:
        try:
            # diskutil answers for mount points/devices, not arbitrary paths:
            # walk up to the containing mount point first.
            mount = os.path.realpath(path)
            while not os.path.ismount(mount):
                parent = os.path.dirname(mount)
                if parent == mount:
                    break
                mount = parent
            # A timeout gets one more ask, as in smb_server_addresses: Pause
            # suspends this process, and a pause that outlasts the deadline
            # throws away the answer diskutil already gave. Cached UNKNOWN
            # would then cost a healthy drive its place as a copy.
            out = None
            for _attempt in range(2):
                try:
                    out = subprocess.run(
                        ["diskutil", "info", "-plist", mount],
                        capture_output=True, timeout=15, check=True,
                    ).stdout
                    break
                except subprocess.TimeoutExpired:
                    continue
            if out is None:
                raise OSError(f"diskutil timed out twice for {mount}")
            info = plistlib.loads(out)
            if "Error" in info:
                raise OSError(f"diskutil error for {mount}")
            # APFS: resolve through the container to the physical store(s).
            stores = info.get("APFSPhysicalStores") or []
            wholes = {re.sub(r"s\d+$", "", s.get("APFSPhysicalStore", ""))
                      for s in stores if s.get("APFSPhysicalStore")}
            if not wholes:
                whole = info.get("ParentWholeDisk")
                if not whole and info.get("DeviceIdentifier"):
                    whole = re.sub(r"s\d+.*$", "", info["DeviceIdentifier"])
                if whole:
                    wholes = {whole}
            if wholes:
                result = _resolve_disk_images(wholes, info, _depth)
        except (subprocess.SubprocessError, plistlib.InvalidFileException, OSError):
            pass
    # An answer cut short by the nesting limit is not cached: asked from the
    # top, the same volume may resolve.
    if _depth == 0 or result != UNKNOWN_DEVICE:
        _device_cache[dev] = result
    return result


def _image_backing_paths():
    """{whole disk id: image file path} from `hdiutil info`, or None."""
    import plistlib
    import re
    import subprocess

    out = None
    for _attempt in range(2):  # one more ask after a timeout, as for diskutil
        try:
            out = subprocess.run(["hdiutil", "info", "-plist"],
                                 capture_output=True, timeout=15, check=True).stdout
            break
        except subprocess.TimeoutExpired:
            continue
        except (subprocess.SubprocessError, OSError):
            return None
    try:
        info = plistlib.loads(out) if out is not None else None
    except plistlib.InvalidFileException:
        return None
    if info is None:
        return None
    paths = {}
    for image in info.get("images") or []:
        path = image.get("image-path")
        if not path:
            continue
        for entity in image.get("system-entities") or []:
            entry = entity.get("dev-entry") or ""
            if entry.startswith("/dev/"):
                paths[re.sub(r"s\d+.*$", "", entry[len("/dev/"):])] = path
    return paths


def _resolve_disk_images(wholes, volume_info, depth):
    """Swap any disk-image whole disk for the disks of the drive that holds
    the image file. An image's own disk id is new on every attach, so two
    images on one SSD would otherwise count as two devices. Unresolvable
    images give UNKNOWN_DEVICE, which earns no independence."""
    import os
    import plistlib
    import subprocess

    bus = volume_info.get("BusProtocol")
    if bus is not None and bus != "Disk Image":
        return frozenset(wholes)  # a real drive: no extra queries
    resolved = set()
    images = None
    for w in wholes:
        if bus is None:
            # The volume did not say; ask its whole disk. A timeout gets one
            # more ask, as in physical_stores: a pause can outlast the first.
            wout = None
            for _attempt in range(2):
                try:
                    wout = subprocess.run(
                        ["diskutil", "info", "-plist", w],
                        capture_output=True, timeout=15, check=True).stdout
                    break
                except subprocess.TimeoutExpired:
                    continue
            if wout is None:
                return UNKNOWN_DEVICE
            winfo = plistlib.loads(wout)
            if winfo.get("BusProtocol") != "Disk Image":
                resolved.add(w)
                continue
        if images is None:
            images = _image_backing_paths() or {}
        backing = images.get(w)
        if not backing or depth >= 3:
            return UNKNOWN_DEVICE
        # Judge by where the image file really is: a link to an image on
        # another disk, or an image that has gone, must not borrow the disk
        # of the folder its path names.
        real = os.path.realpath(backing)
        if not os.path.exists(real):
            return UNKNOWN_DEVICE
        host = physical_stores(os.path.dirname(real), _depth=depth + 1)
        if host == UNKNOWN_DEVICE or not host:
            return UNKNOWN_DEVICE
        resolved |= host
    return frozenset(resolved) if resolved else UNKNOWN_DEVICE

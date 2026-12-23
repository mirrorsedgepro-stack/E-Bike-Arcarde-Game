#!/usr/bin/env python3
"""List what is inside a Godot .pck (the dedicated-server pack).

    deploy/pack-list.py build/server/ebike-server.pck            # "<bytes>  <path>" per file
    deploy/pack-list.py build/server/ebike-server.pck --summary  # bytes and files per top directory
    deploy/pack-list.py <pck> --require-file=list.txt            # exit 1 unless every path (or prefix*) is there

Reads only the pack directory (no engine needed). Understands the Godot 4
pack header: "GDPC", format version, engine version, flags, file base and,
from format 3 on, the offset of the directory; then per file: path, offset,
size, MD5, flags. Exported scripts appear as `<name>.gdc` plus a
`<name>.gd.remap`, imported resources under `.godot/exported|imported/`.
"""
import struct
import sys


def read_directory(path):
    with open(path, "rb") as f:
        head = f.read(40)
        if len(head) < 40 or head[:4] != b"GDPC":
            raise SystemExit(f"{path}: not a Godot pack (no GDPC magic)")
        fmt, major, minor, patch, flags = struct.unpack("<5I", head[4:24])
        if fmt < 2:
            raise SystemExit(f"{path}: pack format {fmt} is not supported (Godot 4 packs are format 2+)")
        if flags & 1:
            raise SystemExit(f"{path}: the pack directory is encrypted")
        (file_base,) = struct.unpack("<Q", head[24:32])
        if fmt >= 3:
            (dir_offset,) = struct.unpack("<Q", head[32:40])
            f.seek(dir_offset)
        else:
            f.seek(32 + 16 * 4)
        (count,) = struct.unpack("<I", f.read(4))
        if count > 5_000_000:
            raise SystemExit(f"{path}: implausible file count {count} (unknown pack layout?)")
        files = []
        for _ in range(count):
            (n,) = struct.unpack("<I", f.read(4))
            name = f.read(n).rstrip(b"\0").decode("utf-8", "replace")
            _offset, size = struct.unpack("<QQ", f.read(16))
            f.read(16)  # md5
            f.read(4)   # per-file flags
            files.append((name, size))
        return {"format": fmt, "engine": f"{major}.{minor}.{patch}", "base": file_base, "files": files}


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__)
        return 2
    info = read_directory(argv[1])
    files = sorted(info["files"])
    if "--summary" in argv:
        groups = {}
        for name, size in files:
            parts = name.split("/")
            top = "/".join(parts[:2]) if parts[0] in (".godot", "assets") and len(parts) > 2 else (parts[0] if len(parts) > 1 else "(root)")
            g = groups.setdefault(top, [0, 0])
            g[0] += size
            g[1] += 1
        for top, (size, n) in sorted(groups.items(), key=lambda kv: -kv[1][0]):
            print(f"{size / 1048576:9.2f} MiB {n:6d} files  {top}")
        total = sum(size for _, size in files)
        print(f"{total / 1048576:9.2f} MiB {len(files):6d} files  total (pack format {info['format']}, Godot {info['engine']})")
    else:
        for name, size in files:
            print(f"{size:10d}  {name}")
    status = 0
    for arg in argv[2:]:
        if arg.startswith("--require-file="):
            names = {name for name, _ in files}
            with open(arg.split("=", 1)[1]) as f:
                for line in f:
                    want = line.strip()
                    if not want or want.startswith("#"):
                        continue
                    ok = any(n.startswith(want[:-1]) for n in names) if want.endswith("*") else want in names
                    if not ok:
                        print(f"MISSING in pack: {want}", file=sys.stderr)
                        status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))

#!/usr/bin/env python3
"""Safely extract the user-supplied model archives (untrusted data).

    python3 -I scripts/models/extract_user_models.py "<repo>/3d models" <repo>/assets_cache/user_models

Each archive goes into its own directory <out>/<archive stem>/. Nested .zip
members (Sketchfab "source/model.zip") are extracted into <member>.d/ next to
them. Every entry is checked for path traversal, absolute paths, symlinks and
silly sizes before anything is written; nothing from the archives is executed.
Re-running is a no-op for archives whose marker file matches (size+mtime).
"""
import json
import os
import stat
import sys
import zipfile
from pathlib import Path

MAX_MEMBER = 2 * 1024 ** 3      # 2 GiB per file
MAX_TOTAL = 6 * 1024 ** 3       # per archive
MAX_DEPTH = 2                   # nested zips


def safe_members(zf: zipfile.ZipFile, dest: Path):
    total = 0
    dest_r = dest.resolve()
    for info in zf.infolist():
        name = info.filename
        if name.startswith(("/", "\\")) or (len(name) > 1 and name[1] == ":"):
            raise SystemExit(f"refusing absolute path in archive: {name!r}")
        parts = Path(name.replace("\\", "/")).parts
        if ".." in parts:
            raise SystemExit(f"refusing path traversal in archive: {name!r}")
        mode = info.external_attr >> 16
        if mode and stat.S_ISLNK(mode):
            raise SystemExit(f"refusing symlink in archive: {name!r}")
        target = (dest / Path(*parts)).resolve() if parts else dest_r
        if dest_r != target and dest_r not in target.parents:
            raise SystemExit(f"refusing entry escaping destination: {name!r}")
        if info.file_size > MAX_MEMBER:
            raise SystemExit(f"refusing oversized entry: {name!r} ({info.file_size} bytes)")
        total += info.file_size
        if total > MAX_TOTAL:
            raise SystemExit("refusing archive: uncompressed total too large")
        yield info, target


def extract(zip_path: Path, dest: Path, depth: int = 0) -> list:
    dest = dest.resolve()
    listing = []
    dest.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path) as zf:
        for info, target in list(safe_members(zf, dest)):
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with zf.open(info) as src, open(target, "wb") as out:
                while True:
                    buf = src.read(1 << 20)
                    if not buf:
                        break
                    out.write(buf)
            os.chmod(target, 0o644)     # never executable
            listing.append({"path": str(target.relative_to(dest)), "bytes": info.file_size})
            if target.suffix.lower() == ".zip" and depth < MAX_DEPTH:
                sub = target.with_name(target.name + ".d")
                for e in extract(target, sub, depth + 1):
                    listing.append({"path": str(sub.relative_to(dest) / e["path"]), "bytes": e["bytes"]})
    return listing


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    src_dir, out_dir = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    for z in sorted(src_dir.glob("*.zip")):
        dest = out_dir / z.stem
        st = z.stat()
        stamp = {"archive": z.name, "bytes": st.st_size, "mtime": int(st.st_mtime)}
        marker = dest / ".extracted.json"
        if marker.exists():
            try:
                old = json.loads(marker.read_text())
                if all(old.get(k) == v for k, v in stamp.items()):
                    print(f"extract: {z.name}: up to date")
                    continue
            except ValueError:
                pass
        if dest.exists() and any(dest.iterdir()):
            raise SystemExit(f"{dest} exists and is not a completed extraction; remove it first")
        listing = extract(z, dest)
        stamp["files"] = listing
        marker.write_text(json.dumps(stamp, indent=1))
        print(f"extract: {z.name}: {len(listing)} files, {sum(e['bytes'] for e in listing) / 1e6:.1f} MB -> {dest}")


main()

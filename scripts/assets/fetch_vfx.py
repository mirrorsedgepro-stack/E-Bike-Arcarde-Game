#!/usr/bin/env python3
"""VFX sprites and flipbooks.

  1. Kenney Particle Pack (CC0): resolved through the Godot AssetLib API
     (asset 784), downloaded from the pinned GitHub commit and unpacked into
     <project>/addons/kenney_particle_pack/ (res://addons/kenney_particle_pack).
  2. Procedural 512 px flipbooks + dirt mask + droplet and a VfxTextureSet
     resource (flipbook_tool.py), so the game has real texture files in every
     slot without any third-party download.
  3. Optional (--opengameart): the verified CC0 smoke sheets listed in
     vfx_manifest.json, downloaded raw into the cache for an artist to re-slice.

Unity's VisualEffectGraph-Samples are NOT fetched: Unity Companion License.

    fetch_vfx.py --dry-run
    fetch_vfx.py
    fetch_vfx.py --no-kenney --grid 8
"""
from __future__ import annotations

import argparse
import sys
import zipfile
from pathlib import Path, PurePosixPath

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
from common import FetchError, human, log, warn  # noqa: E402

MANIFEST = Path(__file__).resolve().parent / "vfx_manifest.json"
KEEP_EXT = {".png", ".txt", ".md", ".url"}


def fetch_kenney(cfg: dict, a) -> int:
    info = common.http_json(cfg["assetlib_api"])
    if "kenney" not in info.get("title", "").lower() or info.get("cost") != "CC0":
        raise FetchError(f"AssetLib asset {cfg['assetlib_id']} is '{info.get('title')}' ({info.get('cost')}), "
                         "not the CC0 Kenney Particle Pack: refusing to install it")
    url, commit = info["download_url"], info.get("download_commit", "")
    if commit != cfg["pinned_commit"]:
        warn(f"AssetLib now points at commit {commit[:12]}, manifest pins {cfg['pinned_commit'][:12]}; "
             "using the pinned commit (update vfx_manifest.json after reviewing the new one)")
        url = f"{cfg['repo_url']}/archive/{cfg['pinned_commit']}.zip"
    target = (a.kenney_dir or a.dest.parent / cfg["install_dir"]).resolve()
    log(f"[kenney] {info['title']} v{info.get('version_string')} ({info['cost']}) -> {target}")
    log(f"         {url}")
    if a.dry_run:
        return 0
    zpath = a.cache / "downloads" / "kenney" / f"kenney-particle-pack-{cfg['pinned_commit'][:12]}.zip"
    common.download(url, zpath)
    n = total = 0
    with zipfile.ZipFile(zpath) as z:
        if z.testzip():
            zpath.unlink()
            raise FetchError("corrupt archive removed; run again")
        for zi in z.infolist():
            parts = PurePosixPath(zi.filename).parts[1:]   # drop the "<repo>-<commit>/" folder
            if zi.is_dir() or not parts or any(p in ("..", "") or p.startswith(".") for p in parts):
                continue
            # The repository already nests everything under addons/<name>/.
            if len(parts) > 2 and parts[0] == "addons":
                parts = parts[2:]
            elif parts[0] == "addons" or PurePosixPath(*parts).suffix.lower() == ".png":
                continue  # project icon etc. outside the add-on folder
            rel = PurePosixPath(*parts)
            if rel.suffix.lower() not in KEEP_EXT:
                continue  # project.godot, .import, scenes: not needed, Godot re-imports the PNGs
            out = target / rel
            if not out.resolve().is_relative_to(target):
                continue
            out.parent.mkdir(parents=True, exist_ok=True)
            if not out.exists() or out.stat().st_size != zi.file_size:
                out.write_bytes(z.read(zi))
            n += 1
            total += zi.file_size
    log(f"         {n} files, {human(total)}")
    return n


def fetch_opengameart(items: list, a) -> None:
    for item in items:
        log(f"[opengameart] {item['title']} by {item['author']} ({item['license']})")
        for url in item["files"]:
            dest = a.cache / "downloads" / "opengameart" / item["id"] / url.rsplit("/", 1)[-1]
            if a.dry_run:
                log(f"         would download {url}")
            else:
                common.download(url, dest)
    if not a.dry_run:
        log(f"  raw sheets are in {a.cache / 'downloads' / 'opengameart'}; "
            "re-slice with flipbook_tool.py assemble --src-grid COLSxROWS")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    ap.add_argument("--manifest", type=Path, default=MANIFEST)
    ap.add_argument("--kenney-dir", type=Path, help="default: <dest>/../addons/kenney_particle_pack")
    ap.add_argument("--no-kenney", action="store_true")
    ap.add_argument("--no-procedural", action="store_true")
    ap.add_argument("--opengameart", action="store_true", help="also download the optional CC0 smoke sheets")
    ap.add_argument("--grid", type=int, default=4, choices=[4, 8], help="frames per row of the generated flipbooks")
    a = ap.parse_args(argv)
    a.dest = a.dest.resolve()
    m = common.load_json(a.manifest)
    rc = 0
    for ex in m.get("excluded", []):
        log(f"[skipped] {ex['title']}: {ex['license']}. {ex['reason']}")
    try:
        if not a.no_kenney:
            fetch_kenney(m["kenney_particle_pack"], a)
        if a.opengameart:
            fetch_opengameart(m["opengameart"], a)
    except (FetchError, OSError, zipfile.BadZipFile) as e:
        warn(str(e))
        rc = 1
    if not a.no_procedural:
        out = a.dest / "vfx"
        if a.dry_run:
            log(f"[procedural] would write {a.grid}x{a.grid} dust / smoke / mist flipbooks, dirt_mask, droplet "
                f"and vfx_texture_set.tres to {out}")
        else:
            try:
                import flipbook_tool
            except SystemExit as e:
                warn(str(e))
                return 1
            files = flipbook_tool.generate_set(out, a.grid, res_prefix=a.res_prefix, dest_root=a.dest)
            for k, p in files.items():
                bad = [x for x in flipbook_tool.validate(p, a.grid) if not x.startswith("warning:")] \
                    if k.endswith("_flipbook") else []
                log(f"[procedural] {k:15s} {p.name}  {p.stat().st_size} bytes{'  INVALID: ' + '; '.join(bad) if bad else ''}")
                rc = rc or (1 if bad else 0)
    return rc


if __name__ == "__main__":
    sys.exit(main())

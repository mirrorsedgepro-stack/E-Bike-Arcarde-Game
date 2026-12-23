#!/usr/bin/env python3
"""Fetch CC0 PBR texture sets (ambientCG, Poly Haven) and make them engine-ready.

Driven by texture_manifest.json. For every slot:
  1. ask the source API for the files of the pinned asset id at the wanted
     resolution (OpenGL normals only; DirectX normals are never downloaded
     from Poly Haven and never extracted from an ambientCG archive);
  2. download into assets_cache/downloads/ (resumable, size + md5 verified);
  3. pack <slot>_albedo/_normal/_orm[/_height].png with pack_orm.py;
  4. write Godot `.import` sidecars and an ORMMaterial3D `<slot>.tres`.

    fetch_textures.py --dry-run                 # plan + sizes, nothing written
    fetch_textures.py                           # everything -> game/assets/textures
    fetch_textures.py --only asphalt_dry --only bike_carbon --res 1K
    fetch_textures.py --dest assets_cache/out   # keep it out of the Godot project

Needs Pillow (pacman: python-pillow). Network access to ambientcg.com,
api.polyhaven.com and dl.polyhaven.org.
"""
from __future__ import annotations

import argparse
import sys
import urllib.parse
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
from common import FetchError, human, log, warn  # noqa: E402

MANIFEST = Path(__file__).resolve().parent / "texture_manifest.json"
RES_PX = {"1K": 1024, "2K": 2048, "4K": 4096}

# ambientCG file-name suffix -> our map role. NormalDX is listed so it can be
# recognised and skipped on purpose.
AMBIENTCG_SUFFIX = {
    "Color": "albedo", "NormalGL": "normal", "NormalDX": "normal_dx", "Roughness": "roughness",
    "Glossiness": "gloss", "Metalness": "metallic", "AmbientOcclusion": "ao",
    "Displacement": "height", "Opacity": "opacity",
}
# Poly Haven map key (lower-cased) -> role.
POLYHAVEN_KEYS = {
    "diffuse": "albedo", "diff": "albedo", "color": "albedo", "nor_gl": "normal", "nor_dx": "normal_dx",
    "rough": "roughness", "roughness": "roughness", "ao": "ao", "metal": "metallic",
    "metalness": "metallic", "displacement": "height", "disp": "height", "arm": "arm",
}


# ------------------------------------------------------------------ resolve --
def resolve_ambientcg(asset_id: str, res: str, fmt: str, api: str) -> dict:
    """-> {'archive': {url, size, name}} for the `<res>-<FMT>` zip of an asset."""
    q = urllib.parse.urlencode({"id": asset_id, "include": "downloadData"})
    data = common.http_json(f"{api}?{q}")
    found = [a for a in data.get("foundAssets", []) if a.get("assetId") == asset_id]
    if not found:
        raise FetchError(f"ambientCG has no asset '{asset_id}'")
    want = f"{res}-{fmt.upper()}"
    try:
        downloads = found[0]["downloadFolders"]["default"]["downloadFiletypeCategories"]["zip"]["downloads"]
    except KeyError as e:
        raise FetchError(f"ambientCG response for {asset_id} has an unexpected shape (missing {e})") from e
    for d in downloads:
        if d.get("attribute") == want:
            return {"archive": {"url": d["downloadLink"], "size": int(d["size"]), "name": d["fileName"]}}
    have = ", ".join(d.get("attribute", "?") for d in downloads)
    raise FetchError(f"ambientCG {asset_id}: no '{want}' download (available: {have})")


def resolve_polyhaven(asset_id: str, res: str, fmt: str, api: str) -> dict:
    """-> {'files': {role: {url, size, md5, name}}} for one resolution."""
    data = common.http_json(f"{api}/files/{urllib.parse.quote(asset_id)}")
    if not isinstance(data, dict) or not data:
        raise FetchError(f"Poly Haven has no files for '{asset_id}'")
    files: dict[str, dict] = {}
    for key, per_res in data.items():
        role = POLYHAVEN_KEYS.get(key.lower())
        if role is None or role == "normal_dx" or not isinstance(per_res, dict):
            continue
        entry = per_res.get(res.lower(), {})
        f = entry.get(fmt.lower()) or entry.get("png") or entry.get("jpg")
        if not f:
            continue
        files.setdefault(role, {"url": f["url"], "size": int(f["size"]), "md5": f.get("md5"),
                                "name": f["url"].rsplit("/", 1)[-1]})
    if "albedo" not in files:
        raise FetchError(f"Poly Haven {asset_id}: no diffuse map at {res} (keys: {', '.join(data)})")
    if "normal" not in files:
        warn(f"Poly Haven {asset_id}: no nor_gl map at {res}")
    return {"files": files}


# ----------------------------------------------------------------- download --
def fetch_ambientcg(slot: dict, plan: dict, cache: Path, need_height: bool) -> dict:
    arc = plan["archive"]
    zpath = cache / "downloads" / "ambientcg" / arc["name"]
    common.download(arc["url"], zpath, size=arc["size"])
    out_dir = cache / "extracted" / "ambientcg" / zpath.stem
    out_dir.mkdir(parents=True, exist_ok=True)
    maps: dict[str, Path] = {}
    with zipfile.ZipFile(zpath) as z:
        bad = z.testzip()
        if bad:
            zpath.unlink()
            raise FetchError(f"{zpath.name}: corrupt member {bad}; archive removed, run again")
        for info in z.infolist():
            name = Path(info.filename).name  # never trust archive paths
            stem, _, ext = name.rpartition(".")
            if ext.lower() not in ("jpg", "jpeg", "png") or "_" not in stem:
                continue
            role = AMBIENTCG_SUFFIX.get(stem.rsplit("_", 1)[-1])
            if role is None or role == "normal_dx":
                continue  # previews, usd/mtlx, and the DirectX normal are dropped here
            if role == "height" and not need_height:
                continue
            target = out_dir / name
            if not target.exists() or target.stat().st_size != info.file_size:
                with z.open(info) as src, open(target, "wb") as dst:
                    dst.write(src.read())
            maps[role] = target
    if "albedo" not in maps:
        raise FetchError(f"{zpath.name}: no *_Color map inside")
    return maps


def fetch_polyhaven(slot: dict, plan: dict, cache: Path, need_height: bool) -> dict:
    files = dict(plan["files"])
    # `arm` (AO/rough/metal already packed) is only a fallback for sets that
    # ship no separate roughness map.
    if "roughness" in files:
        files.pop("arm", None)
    if not need_height:
        files.pop("height", None)
    maps: dict[str, Path] = {}
    for role, f in files.items():
        p = cache / "downloads" / "polyhaven" / slot["asset_id"] / f["name"]
        common.download(f["url"], p, size=f["size"], md5=f.get("md5"))
        maps[role] = p
    return maps


def plan_bytes(plan: dict, need_height: bool) -> int:
    if "archive" in plan:
        return plan["archive"]["size"]
    files = dict(plan["files"])
    if "roughness" in files:
        files.pop("arm", None)
    if not need_height:
        files.pop("height", None)
    return sum(f["size"] for f in files.values())


# --------------------------------------------------------------------- pack --
def write_godot_files(slot: dict, outputs: dict, dest: Path, res_prefix: str, res: str) -> Path:
    import godot_resources as gr
    kinds = {"albedo": "albedo", "normal": "normal", "orm": "orm", "height": "height", "wetmask": "mask"}
    outputs = dict(outputs)
    has_alpha = bool(outputs.pop("has_alpha", False))
    for role, p in outputs.items():
        gr.write_texture_import(p, kinds.get(role, "albedo"))
    rp = lambda p: common.res_path(dest, p, res_prefix)  # noqa: E731
    meta = {"slot": slot["slot"], "source": slot["source"], "license": slot.get("license", "CC0-1.0"),
            "tile_size_m": float(slot.get("tile_size_m", 1.0)), "resolution": res}
    if slot.get("asset_id"):
        meta["asset_id"] = slot["asset_id"]
    if slot.get("surface"):
        meta["surface"] = slot["surface"]
    text = gr.orm_material_text(
        albedo=rp(outputs["albedo"]), orm=rp(outputs["orm"]),
        normal=rp(outputs["normal"]) if "normal" in outputs else None,
        height=rp(outputs["height"]) if "height" in outputs else None,
        albedo_color=tuple(slot.get("albedo_color", (1.0, 1.0, 1.0, 1.0))),
        anisotropic=bool(slot.get("anisotropic")), metadata=meta,
        alpha_scissor=has_alpha)
    tres = outputs["albedo"].parent / f"{slot['slot']}.tres"
    tres.write_text(text, encoding="utf-8")
    return tres


def process_slot(slot: dict, a, manifest: dict, lock: dict, derive_bases: set[str]) -> dict | None:
    import pack_orm
    name = slot["slot"]
    res = a.res or slot.get("res", "2K")
    fmt = a.format or manifest.get("default_format", "jpg")
    out_dir = a.dest / "textures" / manifest.get("subdir", "") / name     # "subdir": optional, e.g. "oran_park"
    need_height = bool(slot.get("keep_height")) or name in derive_bases
    entry = {"slot": name, "source": slot["source"], "asset_id": slot.get("asset_id"), "res": res,
             "format": fmt, "license": slot.get("license"), "page_url": slot.get("page_url")}

    if slot["source"] == "derived":
        base_name = slot["derive"]["from"]
        base = lock.get(base_name)
        if a.dry_run:
            log(f"[{name}] derived from {base_name} (no download)")
            return None
        if not base or not all(Path(a.dest / p).is_file() for p in base["outputs"].values()):
            raise FetchError(f"{name}: base slot '{base_name}' has not been fetched yet "
                             f"(run with --only {base_name} --only {name})")
        base_paths = {k: a.dest / p for k, p in base["outputs"].items()}
        height = Path(base["height_source"]) if base.get("height_source") else None
        if height is not None and not height.is_file():
            height = None
        params = {k: v for k, v in slot["derive"].items() if k != "from"}
        log(f"[{name}] deriving wet variant from {base_name}"
            + ("" if height else " (no height map: puddle mask from AO)"))
        outputs = pack_orm.derive_wet_variant(name, out_dir, base=base_paths, height=height, **params)
        entry["res"] = base["res"]
        entry["derived_from"] = base_name
    else:
        src = manifest["sources"][slot["source"]]
        if slot["source"] == "ambientcg":
            plan = resolve_ambientcg(slot["asset_id"], res, fmt, src["api"])
        elif slot["source"] == "polyhaven":
            plan = resolve_polyhaven(slot["asset_id"], res, fmt, src["api"])
        else:
            raise FetchError(f"{name}: unknown source '{slot['source']}'")
        nbytes = plan_bytes(plan, need_height)
        if a.dry_run:
            what = plan["archive"]["name"] if "archive" in plan else ", ".join(sorted(plan["files"]))
            log(f"[{name}] {slot['source']}:{slot['asset_id']} {res}-{fmt.upper()}  {human(nbytes)}  ({what})")
            return {"bytes": nbytes}
        done = lock.get(name)
        if (not a.force and done and done.get("asset_id") == slot["asset_id"] and done.get("res") == res
                and done.get("format") == fmt
                and all((a.dest / p).is_file() for p in done.get("outputs", {}).values())
                and (out_dir / f"{name}.tres").is_file()):
            log(f"[{name}] up to date ({slot['source']}:{slot['asset_id']} {res})")
            return done
        log(f"[{name}] {slot['source']}:{slot['asset_id']} {res}-{fmt.upper()}  {human(nbytes)}")
        fetch = fetch_ambientcg if slot["source"] == "ambientcg" else fetch_polyhaven
        maps = fetch(slot, plan, a.cache, need_height)
        kw = {}
        if "arm" in maps:  # Poly Haven pre-packed AO/rough/metal: split it back into roles
            from PIL import Image
            arm = Image.open(maps["arm"]).convert("RGB")
            kw.update(ao=arm.getchannel("R"), roughness=arm.getchannel("G"), metallic=arm.getchannel("B"))
        else:
            kw.update(ao=maps.get("ao"), roughness=maps.get("roughness"), metallic=maps.get("metallic"))
        outputs = pack_orm.pack_set(
            name, out_dir, albedo=maps["albedo"], normal=maps.get("normal"), gloss=maps.get("gloss"),
            height=maps.get("height"), opacity=maps.get("opacity"), size=RES_PX[res],
            ao_const=int(slot.get("ao_const", 255)), roughness_const=int(slot.get("roughness_const", 128)),
            metallic_const=int(slot.get("metallic_const", 0)), keep_height=bool(slot.get("keep_height")), **kw)
        entry["download_bytes"] = nbytes
        entry["source_maps"] = sorted(maps)
        if "height" in maps:
            entry["height_source"] = str(maps["height"])
        if "archive" in plan:
            entry["download_url"] = plan["archive"]["url"]
        else:
            entry["download_urls"] = {k: v["url"] for k, v in plan["files"].items() if k in maps}
            entry["md5"] = {k: v.get("md5") for k, v in plan["files"].items() if k in maps}

    with_alpha = "opacity" in entry.get("source_maps", [])
    tres = write_godot_files(slot, {**outputs, **({"has_alpha": True} if with_alpha else {})},
                             a.dest, a.res_prefix, entry["res"])
    entry["outputs"] = {k: str(p.relative_to(a.dest)) for k, p in outputs.items()}
    entry["material"] = str(tres.relative_to(a.dest))
    entry["output_bytes"] = {k: p.stat().st_size for k, p in outputs.items()}
    for k, p in outputs.items():
        log(f"    {k:8s} {p.name}  {p.stat().st_size} bytes")
    log(f"    material {tres.name}")
    return entry


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    ap.add_argument("--manifest", type=Path, default=MANIFEST)
    ap.add_argument("--only", action="append", default=[], metavar="SLOT",
                    help="fetch only this slot (repeatable); a derived slot needs its base fetched")
    ap.add_argument("--res", choices=sorted(RES_PX), help="override the per-slot resolution")
    ap.add_argument("--format", choices=["jpg", "png"], help="source format (default from manifest: jpg)")
    ap.add_argument("--force", action="store_true", help="re-pack even when the outputs exist")
    ap.add_argument("--list", action="store_true", help="list the slots and exit")
    a = ap.parse_args(argv)

    manifest = common.load_json(a.manifest)
    slots = manifest["slots"]
    names = [s["slot"] for s in slots]
    if a.list:
        for s in slots:
            print(f"{s['slot']:20s} {s['source']:10s} {s.get('asset_id') or '-':28s} {s.get('res', ''):3s} "
                  f"{s.get('surface') or '-'}")
        return 0
    unknown = [n for n in a.only if n not in names]
    if unknown:
        print(f"error: unknown slot(s): {', '.join(unknown)}  (see --list)", file=sys.stderr)
        return 2
    chosen = [s for s in slots if not a.only or s["slot"] in a.only]
    # Bases first, derived slots last.
    chosen.sort(key=lambda s: s["source"] == "derived")
    derive_bases = {s["derive"]["from"] for s in slots if s["source"] == "derived"}

    a.dest = a.dest.resolve()
    lock_path = a.dest / "textures" / manifest.get("subdir", "") / "textures.lock.json"
    lock = common.load_json(lock_path).get("slots", {}) if lock_path.is_file() else {}
    total = 0
    failed = []
    for slot in chosen:
        try:
            entry = process_slot(slot, a, manifest, lock, derive_bases)
        except (FetchError, OSError, ValueError, zipfile.BadZipFile) as e:
            warn(f"[{slot['slot']}] {e}")
            failed.append(slot["slot"])
            continue
        if a.dry_run:
            total += (entry or {}).get("bytes", 0)
        elif entry:
            lock[slot["slot"]] = entry
            common.save_json(lock_path, {"generated_by": "scripts/assets/fetch_textures.py", "slots": lock})
    if a.dry_run:
        log(f"dry run: {len(chosen)} slot(s), about {human(total)} to download; nothing written")
    if failed:
        print(f"error: {len(failed)} slot(s) failed: {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

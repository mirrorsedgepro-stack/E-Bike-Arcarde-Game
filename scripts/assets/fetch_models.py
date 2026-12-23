#!/usr/bin/env python3
"""3D models and animations: checklist + ledger validation (no downloads).

Why nothing is fetched automatically (checked 2026-12-23):
  * Sketchfab: the download endpoint answers 401 without a user token, and every
    model carries its own licence;
  * Mixamo: needs an Adobe ID and has no public API;
  * kenney.nl and quaternius.com: the download buttons resolve to generated
    links, not stable URLs.

    fetch_models.py                 # print the checklist
    fetch_models.py check           # validate models_manifest.json against the files
    fetch_models.py tris a.glb ...  # triangle count of .glb / .gltf files
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402

MANIFEST = Path(__file__).resolve().parent / "models_manifest.json"

CHECKLIST = """\
3D models and animations: manual steps (details and licences: docs/ASSETS.md §5)

  Kenney kits (CC0)      https://kenney.nl/assets/category:3D
      [ ] City Kit (Roads), City Kit (Commercial), City Kit (Suburban), Car Kit, Nature Kit
      [ ] unzip the GLB folder of each into  <dest>/models/kits/kenney_<kit>/
  Quaternius packs (CC0) https://quaternius.com/
      [ ] Ultimate Modular Men / Women or Animated Men / Women (pedestrians), Cars, Downtown City
      [ ] unzip the glTF folder into         <dest>/models/kits/quaternius_<pack>/
  Sketchfab (per-model licence)   https://sketchfab.com/search?type=models
      [ ] filters: Downloadable = on, Licence = CC0 or CC BY only (never NC / ND / SA / Standard / Editorial)
      [ ] need: MTB frame, MX / e-moto frame, sedan, SUV, ute, highway-patrol style sedan, light helicopter
      [ ] download glTF (.glb); strip every real brand logo, badge, number plate and police marking
      [ ] blender --background --python scripts/assets/blender_lod.py -- in.glb out.glb --category hero_bike
      [ ] add an entry to scripts/assets/models_manifest.json (author, URL, licence, attribution)
  Mixamo (Adobe ID)      https://www.mixamo.com/
      [ ] upload the rider / pedestrian mesh, auto-rig, download clips as FBX "With Skin" once,
          then "Without Skin": walk, run, dodge (jump away), cheer, idle
      [ ] convert to .glb in Blender; keep them in <dest>/models/_private/ (never commit, see ASSETS.md)
  Then:
      [ ] scripts/assets/fetch_models.py check
      [ ] scripts/assets/gen_attribution.py
"""


def glb_json(path: Path) -> dict:
    with open(path, "rb") as f:
        if path.suffix.lower() == ".gltf":
            return json.load(f)
        magic, _version, _length = struct.unpack("<4sII", f.read(12))
        if magic != b"glTF":
            raise ValueError("not a GLB file")
        chunk_len, chunk_type = struct.unpack("<I4s", f.read(8))
        if chunk_type != b"JSON":
            raise ValueError("first GLB chunk is not JSON")
        return json.loads(f.read(chunk_len))


def triangle_count(path: Path) -> int:
    """Triangles of all mesh primitives, counted once per scene node instance."""
    doc = glb_json(path)
    acc = doc.get("accessors", [])

    def mesh_tris(mesh: dict) -> int:
        total = 0
        for prim in mesh.get("primitives", []):
            mode = prim.get("mode", 4)
            n = acc[prim["indices"]]["count"] if "indices" in prim else acc[prim["attributes"]["POSITION"]]["count"]
            total += n // 3 if mode == 4 else max(0, n - 2) if mode in (5, 6) else 0
        return total

    per_mesh = [mesh_tris(m) for m in doc.get("meshes", [])]
    used = [n["mesh"] for n in doc.get("nodes", []) if "mesh" in n]
    return sum(per_mesh[i] for i in used) if used else sum(per_mesh)


def lod0_triangles(path: Path) -> int:
    """Like triangle_count, but ignores nodes named *_LOD1, *_LOD2 ... (explicit LODs)."""
    doc = glb_json(path)
    nodes = [n for n in doc.get("nodes", []) if "mesh" in n]
    lod_nodes = [n for n in nodes if "_LOD" in n.get("name", "") and not n["name"].endswith("_LOD0")]
    if not lod_nodes:
        return triangle_count(path)
    keep = {n["mesh"] for n in nodes if n not in lod_nodes}
    doc2 = dict(doc)
    doc2["nodes"] = [n for n in nodes if n["mesh"] in keep and n not in lod_nodes]
    acc = doc.get("accessors", [])
    total = 0
    for n in doc2["nodes"]:
        for prim in doc["meshes"][n["mesh"]].get("primitives", []):
            if prim.get("mode", 4) == 4:
                total += (acc[prim["indices"]]["count"] if "indices" in prim
                          else acc[prim["attributes"]["POSITION"]]["count"]) // 3
    return total


def check(manifest: dict, models_dir: Path) -> list[str]:
    problems = []
    budgets, allowed = manifest["budgets_tris"], set(manifest["allowed_licenses"])
    required = ("file", "category", "title", "source", "source_url", "author", "license", "attribution")
    listed = set()
    for i, m in enumerate(manifest.get("models", [])):
        tag = m.get("file", f"#{i}")
        for key in required:
            if not m.get(key):
                problems.append(f"{tag}: missing '{key}'")
        lic = m.get("license")
        if lic and lic not in allowed:
            problems.append(f"{tag}: licence '{lic}' is not allowed ({', '.join(sorted(allowed))})")
        if m.get("category") not in budgets:
            problems.append(f"{tag}: unknown category '{m.get('category')}'")
            continue
        if m.get("source") == "mixamo" and m.get("redistributable", True):
            problems.append(f"{tag}: Mixamo files must have redistributable=false")
        if m.get("redistributable") is False and "_private/" not in m.get("file", ""):
            problems.append(f"{tag}: non-redistributable files must live under models/_private/")
        path = models_dir / m.get("file", "")
        listed.add(path.resolve())
        if not path.is_file():
            problems.append(f"{tag}: file not found in {models_dir}")
            continue
        budget = budgets[m["category"]]
        if budget and path.suffix.lower() in (".glb", ".gltf"):
            try:
                tris = lod0_triangles(path)
            except (ValueError, KeyError, OSError, json.JSONDecodeError) as e:
                problems.append(f"{tag}: cannot read triangle count ({e})")
                continue
            if tris > budget:
                problems.append(f"{tag}: {tris} triangles at LOD0, budget for {m['category']} is {budget} "
                                "(run blender_lod.py)")
    if models_dir.is_dir():
        for p in sorted(models_dir.rglob("*")):
            if p.suffix.lower() in (".glb", ".gltf", ".fbx", ".obj") and p.resolve() not in listed \
                    and "kits" not in p.relative_to(models_dir).parts:
                problems.append(f"{p.relative_to(models_dir)}: on disk but not in models_manifest.json "
                                "(no recorded source / licence)")
    return problems


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    ap.add_argument("--manifest", type=Path, default=MANIFEST)
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("checklist")
    sub.add_parser("check")
    t = sub.add_parser("tris")
    t.add_argument("files", nargs="+", type=Path)
    a = ap.parse_args(argv)
    if a.cmd == "tris":
        for f in a.files:
            print(f"{triangle_count(f):>9d} tris ({lod0_triangles(f)} at LOD0)  {f}")
        return 0
    if a.cmd == "check":
        manifest = common.load_json(a.manifest)
        problems = check(manifest, a.dest.resolve() / "models")
        for p in problems:
            print(f"FAIL {p}")
        print(f"{len(manifest.get('models', []))} model(s) in the ledger, {len(problems)} problem(s)")
        return 1 if problems else 0
    print(CHECKLIST.replace("<dest>", str(a.dest)))
    return 0


if __name__ == "__main__":
    sys.exit(main())

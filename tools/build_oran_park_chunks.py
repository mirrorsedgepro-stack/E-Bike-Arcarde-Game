#!/usr/bin/env python3
"""Buildings of the Oran Park 1:1 map: footprints + DEM -> 1 km visual and collision chunks.

Headless Blender (the brief's way; meshes are assembled with bpy and written by Blender's glTF exporter):

    blender --background --python tools/build_oran_park_chunks.py -- --chunks 7,7,9,9 --jobs 4

Plain Python (same geometry, written by scripts/assets/glb_writer.py; several times faster, no Blender needed):

    python3 tools/build_oran_park_chunks.py --chunks 7,7,9,9 --jobs 8
    python3 tools/build_oran_park_chunks.py                       # all 256 chunks

Options: --chunks x0,z0,x1,z1 (inclusive; several blocks joined with ';'), --jobs N (one process per
chunk range), --force (rebuild finished chunks), --osm-only (ignore the Microsoft footprint supplement),
--writer blender|direct (default: blender inside Blender, direct otherwise), --cells N (visual cells per
chunk side, default from tools/oran_park.json; 1 = at most 8 surfaces per chunk and LOD),
--rails / --no-rails (default --rails: after the buildings, run the grindable-rail stage for the same chunks;
it is the same code as `python3 tools/extract_oran_park_rails.py --chunks ...`, which also runs on its own).

Inputs : raw_data/osm/oran_park_16km.osm.pbf, optional raw_data/footprints/ms_buildings.geojson,
         raw_data/work/height_conformed.npy (tools/build_oran_park_terrain.py)
Outputs: assets_cache/oran_park/map_data/chunks/visual/chunk_XX_YY.glb        LOD0 + LOD1 per cell, LOD2 per chunk
         assets_cache/oran_park/map_data/chunks/visual_lod/chunk_XX_YY_lod{0,1,2}.glb  the same, one file per LOD
                                                                               (--lod-split, default on)
         assets_cache/oran_park/map_data/chunks/collision/chunk_XX_YY_col.glb  prisms only, no materials
         assets_cache/oran_park/map_data/chunks/collision/chunk_XX_YY_bld.json footprints + heights
         assets_cache/oran_park/map_data/chunks/buildings_index.json           counts, triangles, roof methods
         assets_cache/oran_park/map_data/chunks/rails/                         grindable rails (docs/GRIND_RAILS.md)

Format details: docs/ORAN_PARK.md section 7. Deterministic: the same inputs give byte-identical direct-writer
files; every random choice is a hash of the building id.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import numpy as np  # noqa: E402

import common  # noqa: E402
from common import human, log  # noqa: E402
import glb_writer  # noqa: E402
import oranpark  # noqa: E402
import oranpark_buildings as bld  # noqa: E402
import oranpark_roads as roads  # noqa: E402

try:
    import bpy  # type: ignore
    IN_BLENDER = True
except ImportError:
    bpy = None
    IN_BLENDER = False

VERSION = 4   # bump to invalidate finished chunks after a geometry change


def srgb_to_linear_u8(c: np.ndarray) -> np.ndarray:
    """glTF COLOR_0 is linear. 8 bits are enough for a tint that multiplies a texture."""
    v = c[:, :3].astype(np.float64) / 255.0
    lin = np.where(v <= 0.04045, v / 12.92, ((v + 0.055) / 1.055) ** 2.4)
    out = np.empty((len(c), 4), dtype=np.uint8)
    out[:, :3] = np.round(lin * 255.0)
    out[:, 3] = 255
    return out


def build_key(cfg: oranpark.Config, a) -> str:
    h = hashlib.sha1()
    h.update(json.dumps([VERSION, cfg.raw["buildings"], cfg.raw["grid"], a.osm_only, a.cells], sort_keys=True).encode())
    for p in (cfg.work_dir / "height_conformed.npy", cfg.p(cfg.raw["osm"]["clip"]),
              cfg.raw_dir / "footprints" / "ms_buildings.geojson"):
        if p.is_file():
            h.update(f"{p.name}:{p.stat().st_size}:{int(p.stat().st_mtime)}".encode())
    return h.hexdigest()[:16]


# ----------------------------------------------------------------- writers --
def write_direct(path: Path, nodes: list[dict], scene_extras: dict, with_materials: bool = True) -> tuple[int, int]:
    g = glb_writer.Glb()
    for nd in nodes:
        prims = []
        for mat, arr in nd["prims"]:
            p = {"positions": arr["positions"], "indices": arr["indices"]}
            if with_materials:
                col, rough, metal = bld.MATERIALS.get(mat, ((0.7, 0.7, 0.7), 0.9, 0.0))
                g.material(mat, base_color=col, roughness=rough, metallic=metal)
                p.update(material=mat, normals=arr["normals"], uvs=arr["uvs"], colors=srgb_to_linear_u8(arr["colors"]))
            prims.append(p)
        if g.add_mesh(nd["name"], prims, extras=nd.get("extras")) is None:
            g.add_node(nd["name"], extras=nd.get("extras"))
    if not nodes:
        g.add_node("empty")
    size = g.save(path, scene_extras=scene_extras)
    return size, g.triangles


def write_blender(path: Path, nodes: list[dict], scene_extras: dict, with_materials: bool = True) -> tuple[int, int]:
    """Assemble the same arrays as Blender meshes and export a GLB. Game (x, y, z) = Blender (x, -z, y)."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    for k, v in scene_extras.items():
        scene[k] = json.dumps(v) if isinstance(v, (dict, list)) else v
    mats = {}
    tris = 0
    for nd in nodes:
        prims = [(m, a) for m, a in nd["prims"] if len(a["indices"])]
        mesh = bpy.data.meshes.new(nd["name"])
        if prims:
            pos = np.vstack([a["positions"] for _, a in prims]).astype(np.float32)
            co = np.column_stack([pos[:, 0], -pos[:, 2], pos[:, 1]]).astype(np.float32)
            offs = np.cumsum([0] + [len(a["positions"]) for _, a in prims])
            idx = np.concatenate([a["indices"].astype(np.int64) + offs[i] for i, (_, a) in enumerate(prims)])
            nt = len(idx) // 3
            tris += nt
            mesh.vertices.add(len(co))
            mesh.vertices.foreach_set("co", co.reshape(-1))
            mesh.loops.add(len(idx))
            mesh.loops.foreach_set("vertex_index", idx.astype(np.int32))
            mesh.polygons.add(nt)
            mesh.polygons.foreach_set("loop_start", np.arange(nt, dtype=np.int32) * 3)
            mesh.polygons.foreach_set("loop_total", np.full(nt, 3, dtype=np.int32))
            if with_materials:
                mi = np.concatenate([np.full(len(a["indices"]) // 3, i, dtype=np.int32) for i, (_, a) in enumerate(prims)])
                mesh.polygons.foreach_set("material_index", mi)
                for m, _ in prims:
                    if m not in mats:
                        col, rough, metal = bld.MATERIALS.get(m, ((0.7, 0.7, 0.7), 0.9, 0.0))
                        mat = bpy.data.materials.new(m)
                        mat.use_nodes = True
                        bsdf = mat.node_tree.nodes.get("Principled BSDF")
                        if bsdf is not None:
                            bsdf.inputs["Base Color"].default_value = (*col, 1.0)
                            bsdf.inputs["Roughness"].default_value = rough
                            bsdf.inputs["Metallic"].default_value = metal
                        mats[m] = mat
                    mesh.materials.append(mats[m])
                uv = np.vstack([a["uvs"] for _, a in prims])[idx]
                uv[:, 1] = 1.0 - uv[:, 1]                      # Blender's V is up, glTF's is down
                layer = mesh.uv_layers.new(name="UVMap")
                layer.data.foreach_set("uv", uv.astype(np.float32).reshape(-1))
                col = np.vstack([a["colors"] for _, a in prims])[idx].astype(np.float32) / 255.0
                attr = mesh.color_attributes.new(name="Color", type="BYTE_COLOR", domain="CORNER")
                attr.data.foreach_set("color_srgb", col.reshape(-1))
            mesh.update()
            mesh.validate(clean_customdata=False)
            if with_materials:
                nrm = np.vstack([a["normals"] for _, a in prims])[idx]
                nb = np.column_stack([nrm[:, 0], -nrm[:, 2], nrm[:, 1]]).astype(np.float32)
                try:
                    mesh.normals_split_custom_set([tuple(v) for v in nb])
                except Exception:
                    pass
        obj = bpy.data.objects.new(nd["name"], mesh)
        for k, v in (nd.get("extras") or {}).items():
            obj[k] = v
        scene.collection.objects.link(obj)
    path.parent.mkdir(parents=True, exist_ok=True)
    kw = dict(filepath=str(path), export_format="GLB", export_yup=True, export_apply=False, export_extras=True,
              export_animations=False, export_cameras=False, export_lights=False, export_skins=False,
              export_morph=False)
    if with_materials:
        kw.update(export_materials="EXPORT", export_texcoords=True, export_normals=True)
    else:
        kw.update(export_materials="NONE", export_texcoords=False, export_normals=False)
    for extra in ({"export_vertex_color": "ACTIVE", "export_all_vertex_colors": False} if with_materials
                  else {"export_vertex_color": "NONE"}, {}):
        try:
            bpy.ops.export_scene.gltf(**kw, **extra)
            break
        except TypeError:
            continue
    return path.stat().st_size, tris


# ------------------------------------------------------------------ worker --
def worker(cfg: oranpark.Config, a, keys: list[tuple]) -> list[dict]:
    import shapely
    from shapely.geometry import LineString
    data = oranpark.load_osm(cfg, quiet=True)
    footprints = bld.load_footprints(cfg, data, osm_only=a.osm_only)
    height = oranpark.HeightGrid.load(cfg, "conformed")
    landuse = bld.landuse_index(cfg, data)
    ways = [w for w in roads.collect_ways(cfg, data) if w["kind"] == "road" and not w["rec"]["tunnel"]
            and w["hw"] not in ("motorway", "motorway_link", "trunk")]
    road_lines = [LineString(w["pts"]) for w in ways]
    road_tree = shapely.STRtree(road_lines)
    by_chunk: dict[tuple, list] = {k: [] for k in keys}
    for b in footprints:
        c = b["poly"].centroid
        k = cfg.chunk_of(c.x, c.y)
        if k in by_chunk:
            by_chunk[k].append(b)
    key = build_key(cfg, a)
    writer = write_blender if a.writer == "blender" else write_direct
    vdir, cdir = cfg.map_dir / "chunks" / "visual", cfg.map_dir / "chunks" / "collision"
    vdir.mkdir(parents=True, exist_ok=True)
    cdir.mkdir(parents=True, exist_ok=True)
    low = bool(common.load_json(cfg.map_dir / "heightmaps" / "tiles.json").get("low_res_fallback"))
    results = []
    for ck in keys:
        name = oranpark.stem(*ck)
        vis, col, rec_path = vdir / f"{name}.glb", cdir / f"{name}_col.glb", cdir / f"{name}_bld.json"
        if not a.force and vis.is_file() and col.is_file() and rec_path.is_file():
            try:
                old = common.load_json(rec_path)
                if old.get("build_key") == key and old.get("writer") == a.writer:
                    results.append(old["stats"])
                    continue
            except (ValueError, KeyError):
                pass
        t0 = time.monotonic()
        res = bld.build_chunk(cfg, ck, by_chunk[ck], height, landuse, road_tree, road_lines)
        x0, z0 = cfg.chunk_origin(*ck)
        ncell = int(cfg.raw["buildings"]["cells_per_chunk"])
        cell = cfg.size / ncell
        nodes = []
        for (lod, ci, cj), mats in sorted(res["cells"].items()):
            ys = np.concatenate([arr["positions"][:, 1] for arr in mats.values()])
            nodes.append({"name": f"lod{lod}_c{ci}{cj}" if ncell > 1 else f"lod{lod}",
                          "prims": sorted(mats.items()),
                          "extras": {"lod": lod, "cell_x": ci, "cell_z": cj,
                                     "centre_x": round((ci + 0.5) * cell, 1), "centre_z": round((cj + 0.5) * cell, 1),
                                     "y_min": round(float(ys.min()), 1), "y_max": round(float(ys.max()), 1)}})
        if res["lod2"] is not None:
            nodes.append({"name": "lod2", "prims": [(bld.LOD2_MATERIAL, res["lod2"])], "extras": {"lod": 2}})
        scene_extras = {"map": cfg.raw["name"], "chunk_x": ck[0], "chunk_z": ck[1], "origin_x": x0, "origin_z": z0,
                        "cells_per_chunk": ncell, "low_res_fallback": low}
        vsize, vtris = writer(vis, nodes, scene_extras)
        cnodes = [{"name": "buildings_col", "prims": [(None, res["collision"])],
                   "extras": {"role": "collision", "kind": "buildings"}}] if res["collision"] is not None else []
        csize, ctris = writer(col, cnodes, scene_extras, with_materials=False)
        st = dict(res["stats"])
        st.update({"chunk": list(ck), "visual_bytes": vsize, "collision_bytes": csize,
                   "nodes_lod0": sum(1 for n in nodes if n["extras"]["lod"] == 0),
                   "surfaces_lod0": sum(len(n["prims"]) for n in nodes if n["extras"]["lod"] == 0),
                   "surfaces_lod1": sum(len(n["prims"]) for n in nodes if n["extras"]["lod"] == 1),
                   "seconds": round(time.monotonic() - t0, 2)})
        common.save_json(rec_path, {"schema": 1, "map": cfg.raw["name"], "chunk": list(ck),
                                    "chunk_id": ck[1] * cfg.n + ck[0], "origin": [x0, z0],
                                    "axes": "+x east, +z south, +y up; footprints in GLOBAL game metres",
                                    "fields": {"y0": "floor (terrain) height", "y1": "wall top / eave", "ytop": "ridge",
                                               "ycol": "top of the collision prism", "fp": "footprint ring, x/z pairs, "
                                               "counter-clockwise in (x, z), not closed", "aabb": "[min x, min z, max x, max z]"},
                                    "low_res_fallback": low, "build_key": key, "writer": a.writer, "stats": st,
                                    "buildings": res["records"]}, compact=True)
        st["bld_json_bytes"] = rec_path.stat().st_size
        results.append(st)
        print(f"  {name}: {st['buildings']:5d} buildings, LOD0 {st.get('tris_lod0', 0):7d} tris in {st['surfaces_lod0']:3d} "
              f"surfaces, LOD1 {st.get('tris_lod1', 0):6d}, LOD2 {st['tris_lod2']:5d}, col {st['tris_collision']:6d}; "
              f"{human(vsize)} + {human(csize)}; {st['seconds']} s", flush=True)
    return results


def main(argv=None) -> int:
    if argv is None:
        argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else (sys.argv[1:] if not IN_BLENDER else [])
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--chunks", help="x0,z0,x1,z1 inclusive, several joined with ';' (default: all 256)")
    ap.add_argument("--jobs", type=int, default=1)
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--osm-only", action="store_true")
    ap.add_argument("--writer", choices=["blender", "direct"], default="blender" if IN_BLENDER else "direct")
    ap.add_argument("--cells", type=int, help="visual cells per chunk side (overrides the config)")
    ap.add_argument("--dressing", action=argparse.BooleanOptionalAction, default=True,
                    help="after the rails, place the world dressing of the same chunks (default: on)")
    ap.add_argument("--rails", action=argparse.BooleanOptionalAction, default=True,
                    help="after the buildings, build the grindable rails of the same chunks (default: on)")
    ap.add_argument("--lod-split", action=argparse.BooleanOptionalAction, default=True,
                    help="after the buildings, write chunks/visual_lod/chunk_XX_YY_lod{0,1,2}.glb (default: on)")
    ap.add_argument("--worker", help=argparse.SUPPRESS)
    a = ap.parse_args(argv)
    if a.writer == "blender" and not IN_BLENDER:
        print("error: --writer blender needs to run inside Blender:\n"
              "  blender --background --python tools/build_oran_park_chunks.py -- [options]", file=sys.stderr)
        return 2
    cfg = oranpark.Config(a.config)
    if a.cells:
        cfg.raw["buildings"]["cells_per_chunk"] = a.cells
    try:
        chunks = cfg.parse_chunks(a.chunks)
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    if a.worker:
        out = worker(cfg, a, chunks)
        common.save_json(Path(a.worker), out, compact=True)
        return 0
    t0 = time.monotonic()
    # Warm the caches once, so that workers only read them.
    data = oranpark.load_osm(cfg)
    n_fp = len(bld.load_footprints(cfg, data, osm_only=a.osm_only))
    log(f"{len(chunks)} chunk(s), {n_fp} footprints in the data set, writer: {a.writer}, jobs: {a.jobs}")
    jobs = max(1, min(a.jobs, len(chunks)))
    if jobs == 1:
        results = worker(cfg, a, chunks)
    else:
        parts = [chunks[i::jobs] for i in range(jobs)]
        procs = []
        for i, part in enumerate(parts):
            spec = ";".join(f"{cx},{cz}" for cx, cz in part)
            res_file = cfg.work_dir / f"chunks_worker_{i}.json"
            res_file.unlink(missing_ok=True)
            tail = ["--chunks", spec, "--writer", a.writer, "--worker", str(res_file)] \
                + (["--force"] if a.force else []) + (["--osm-only"] if a.osm_only else []) \
                + (["--cells", str(a.cells)] if a.cells else []) + (["--config", str(a.config)] if a.config else [])
            if a.writer == "blender":
                cmd = [bpy.app.binary_path, "--background", "--python", str(HERE), "--"] + tail
            else:
                cmd = [sys.executable, str(HERE)] + tail
            procs.append((subprocess.Popen(cmd, stdout=None if a.writer == "direct" else subprocess.DEVNULL), res_file))
        results = []
        failed = 0
        for p, res_file in procs:
            if p.wait() != 0 or not res_file.is_file():
                failed += 1
                continue
            results += common.load_json(res_file)
        if failed:
            print(f"error: {failed} worker(s) failed; finished chunks are kept, run again to resume", file=sys.stderr)
            return 1
    results.sort(key=lambda s: (s["chunk"][1], s["chunk"][0]))
    # Merge into the index (other chunks keep their earlier entries).
    idx_path = cfg.map_dir / "chunks" / "buildings_index.json"
    prev = {tuple(c["chunk"]): c for c in common.load_json(idx_path).get("chunks", [])} if idx_path.is_file() else {}
    for s in results:
        prev[tuple(s["chunk"])] = s
    allc = [prev[k] for k in sorted(prev, key=lambda k: (k[1], k[0]))]
    tot, methods, arch = Counter(), Counter(), Counter()
    for s in allc:
        for k in ("buildings", "from_osm", "from_ms", "tris_lod0", "tris_lod1", "tris_lod2", "tris_collision",
                  "visual_bytes", "collision_bytes", "bld_json_bytes", "openings"):
            tot[k] += s.get(k, 0)
        methods.update(s.get("roof_methods", {}))
        arch.update(s.get("archetypes", {}))
    nb = max(tot["buildings"], 1)
    elapsed = time.monotonic() - t0
    built = [s for s in results if "seconds" in s]
    common.save_json(idx_path, {
        "schema": 1, "map": cfg.raw["name"], "chunks_built": len(allc), "totals": dict(tot),
        "roof_methods": dict(methods), "roof_method_share": {k: round(v / nb, 4) for k, v in methods.items()},
        "archetypes": dict(arch),
        "tris_per_building": {"lod0": round(tot["tris_lod0"] / nb, 1), "lod1": round(tot["tris_lod1"] / nb, 1),
                              "lod2": round(tot["tris_lod2"] / nb, 1), "collision": round(tot["tris_collision"] / nb, 1)},
        "materials": {k: {"base_color": v[0], "roughness": v[1], "metallic": v[2]} for k, v in bld.MATERIALS.items()},
        "lod2_material": bld.LOD2_MATERIAL,
        "lod_ranges_m": {"lod0_end": 300.0, "lod1_end": 1500.0, "lod2_begin": 1500.0},
        "cells_per_chunk": int(cfg.raw["buildings"]["cells_per_chunk"]), "chunks": allc})
    nres = sum(s["buildings"] for s in results)
    log(f"{len(results)} chunk(s), {nres} buildings in {elapsed:.1f} s ({nres / max(elapsed, 1e-6):.0f} buildings/s wall clock)")
    log(f"index now covers {len(allc)} chunk(s): {tot['buildings']} buildings ({tot['from_osm']} OSM, {tot['from_ms']} "
        f"supplement); LOD0 {tot['tris_lod0']} tris, LOD1 {tot['tris_lod1']}, LOD2 {tot['tris_lod2']}, "
        f"collision {tot['tris_collision']}; visual {human(tot['visual_bytes'])}, collision {human(tot['collision_bytes'])}, "
        f"footprint JSON {human(tot['bld_json_bytes'])}")
    log(f"roof methods: {dict(methods)}")
    if a.lod_split:
        # Stage: one file per LOD (FAR chunks load lod2 alone, LOD0 / LOD1 upload separately). Skips chunks
        # whose split files are newer than the combined file. Same code as tools/split_oran_park_lods.py.
        import oranpark_lodsplit
        oranpark_lodsplit.run(cfg, chunks, jobs=a.jobs, force=a.force)
    if a.rails:
        # Stage: grindable rails (stairs, guardrails, ledges, benches). Skips chunks that are up to date.
        import oranpark_rails
        try:
            oranpark_rails.run(cfg, chunks, jobs=a.jobs, force=a.force)
        except FileNotFoundError as e:
            print(f"error: rails stage: {e}", file=sys.stderr)
            return 1
    if a.dressing:
        # Stage: world dressing (trees, street lights, signs, fences) of the same chunks; it reads the rails of
        # the stage above. Same code as `python3 tools/extract_oran_park_dressing.py --chunks ...`.
        import oranpark_dressing
        try:
            oranpark_dressing.run(cfg, chunks, jobs=a.jobs, force=a.force)
        except FileNotFoundError as e:
            print(f"error: dressing stage: {e}", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    rc = main()
    if IN_BLENDER and rc:
        sys.exit(rc)
    elif not IN_BLENDER:
        sys.exit(rc)

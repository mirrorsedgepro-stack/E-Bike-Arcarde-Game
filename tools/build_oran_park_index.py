#!/usr/bin/env python3
"""Write map_data/index.json and map_data/ATTRIBUTION.txt for the Oran Park map.

    tools/build_oran_park_index.py

Run last (after terrain, roads, buildings). Collects the per-stage reports, the file layout, sizes on disk and
the credits that have to ship with the data. Nothing is rebuilt.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import common  # noqa: E402
import gen_attribution as ga  # noqa: E402
import oranpark  # noqa: E402

MS_CREDIT = ("Building footprints outside OpenStreetMap coverage: Microsoft GlobalMLBuildingFootprints, "
             "Community Data License Agreement - Permissive 2.0.")


def tree_size(d: Path, pattern: str) -> tuple[int, int]:
    files = [p for p in d.glob(pattern) if p.is_file()]
    return len(files), sum(p.stat().st_size for p in files)


def main() -> int:
    cfg = oranpark.Config()
    md = cfg.map_dir

    def rep(name):
        p = md / name
        return json.loads(p.read_text()) if p.is_file() else None

    terrain, roads, bidx = rep("terrain_report.json"), rep("roads_report.json"), rep("chunks/buildings_index.json")
    low = bool((terrain or {}).get("base", {}).get("low_res_fallback", True))
    layout = {
        "heightmaps/chunk_XX_YY.exr": "512 x 512 float32 metres (client terrain, roads sunk)",
        "heightmaps/chunk_XX_YY.r16": "512 x 512 uint16 little-endian, same grid, scale in heightmaps/tiles.json",
        "surface/s_XX_YY.png": "512 x 512 8-bit ebike::Surface id (255 = water)",
        "server/heightfields/chunk_XX_YY.h16": "65 x 65 uint16 (true ground), .s8 = 64 x 64 surface ids",
        "chunks/chunk_XX_YY.json": "roads, paths, intersections, areas, points (Phase 0 schema, extended)",
        "chunks/roads/chunk_XX_YY_roads.glb": "road, kerb, footpath, marking meshes; collision surface in material extras",
        "chunks/visual/chunk_XX_YY.glb": "buildings: lod0_cIJ, lod1_cIJ, lod2",
        "chunks/collision/chunk_XX_YY_col.glb": "building collision prisms",
        "chunks/collision/chunk_XX_YY_bld.json": "building footprints and heights for the server",
        "road_graph.json / road_graph.bin": "left-hand-traffic lane graph",
    }
    sizes = {}
    for key, (sub, pat) in {
        "heightmaps_exr": ("heightmaps", "*.exr"), "heightmaps_r16": ("heightmaps", "*.r16"), "surface": ("surface", "*.png"),
        "server_heightfields": ("server/heightfields", "*"), "chunk_json": ("chunks", "chunk_*.json"),
        "roads_glb": ("chunks/roads", "*.glb"), "buildings_visual_glb": ("chunks/visual", "*.glb"),
        "buildings_collision_glb": ("chunks/collision", "*.glb"), "buildings_footprints_json": ("chunks/collision", "*.json"),
        "road_graph": ("", "road_graph.*"),
    }.items():
        n, b = tree_size(md / sub, pat)
        sizes[key] = {"files": n, "bytes": b, "mib": round(b / 1048576, 1)}
    server = sum(sizes[k]["bytes"] for k in ("server_heightfields", "buildings_collision_glb", "buildings_footprints_json")) \
        + ((md / "road_graph.bin").stat().st_size if (md / "road_graph.bin").is_file() else 0)
    credits = [ga.OSM_CREDIT + " https://www.openstreetmap.org/copyright"]
    credits.append(ga.GLO30_CREDIT if low else ga.NSW_CREDIT)
    if bidx and bidx.get("totals", {}).get("from_ms", 0):
        credits.append(MS_CREDIT)
    credits.append("Textures: Poly Haven (polyhaven.com) and ambientCG (ambientcg.com), CC0.")
    doc = {
        "schema": 2, "map": "oran_park", "title": "Oran Park NSW, 1:1, 16 km x 16 km",
        "crs": "EPSG:7856", "origin_lonlat": cfg.raw["origin_lonlat"], "origin_en": [round(v, 3) for v in cfg.origin_en],
        "axes": {"x": "east", "y": "up", "z": "south", "unit": "metre (MGA56 grid metre)"},
        "grid": {"chunks": 16, "chunk_size_m": 1000, "world_min": -8000, "chunk_id": "cz * 16 + cx",
                 "chunk_origin": "(cx * 1000 - 8000, cz * 1000 - 8000)", "stem": "chunk_%02d_%02d % (cx, cz)"},
        "distortion": cfg.distortion_report(),
        "low_res_fallback": low,
        "layout": layout, "sizes": sizes,
        "server_subset_mib": round(server / 1048576, 1),
        "total_mib": round(sum(v["bytes"] for v in sizes.values()) / 1048576, 1),
        "venues": {k: v for k, v in cfg.raw.get("venues", {}).items() if isinstance(v, dict)},
        "reports": {"terrain": "terrain_report.json", "roads": "roads_report.json", "buildings": "chunks/buildings_index.json"},
        "credits": credits,
        "odbl_note": "chunk JSON, road_graph.* and the OSM part of *_bld.json are a database derived from OpenStreetMap: "
                     "share alike under ODbL 1.0 when distributed.",
    }
    common.save_json(md / "index.json", doc)
    (md / "ATTRIBUTION.txt").write_text("\n".join(credits) + "\n", encoding="utf-8")
    for k, v in sizes.items():
        print(f"  {k:28s} {v['files']:4d} files {v['mib']:8.1f} MiB")
    print(f"  total {doc['total_mib']} MiB, server subset {doc['server_subset_mib']} MiB; low_res_fallback={low}")
    print(f"wrote {md / 'index.json'} and ATTRIBUTION.txt")
    return 0


if __name__ == "__main__":
    sys.exit(main())

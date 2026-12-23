#!/usr/bin/env python3
"""Roads of the Oran Park 1:1 map: left-hand lane graph, per-chunk JSON, road meshes.

    tools/build_oran_park_roads.py                  # graph + all 256 chunks
    tools/build_oran_park_roads.py --chunks 7,7,9,9 # chunk JSON / meshes for a block (the graph is always global)
    tools/build_oran_park_roads.py --no-meshes

Needs: raw_data/osm/oran_park_16km.osm.pbf and the conformed height grid
(tools/build_oran_park_terrain.py). Outputs under assets_cache/oran_park/map_data:

    road_graph.json + road_graph.bin    directed lane graph, whole map (schema: docs/ORAN_PARK.md section 5)
    roads_report.json                   validation report (connectivity, roundabouts, lane counts)
    chunks/chunk_XX_YY.json             Phase 0 chunk schema (roads, paths, intersections, edges, buildings,
                                        areas, points) + schema-2 additions; read by game/ai/road_graph_osm.gd
    chunks/roads/chunk_XX_YY_roads.glb  visual road / kerb / footpath / island meshes + per-surface collision
    index.json                          what was built
"""
from __future__ import annotations

import argparse
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts" / "assets"))
import numpy as np  # noqa: E402

import build_map_data as bmd  # noqa: E402
import common  # noqa: E402
from common import human, log  # noqa: E402
import glb_writer  # noqa: E402
import oranpark  # noqa: E402
import oranpark_roads as roads  # noqa: E402
import surfaces as sf  # noqa: E402


class _Zone:
    """The whole square as one Phase 0 zone (scale 1, no rotation, centred on the map origin)."""

    key, name = "oran_park", "oran_park"

    def __init__(self, cfg: oranpark.Config):
        self.cfg = cfg
        self.x0 = self.z0 = -cfg.half
        self.x1 = self.z1 = cfg.half
        self.default_surface = sf.SURFACE_ID[cfg.raw["terrain"]["default_surface"]]

    def contains_chunk(self, cx, cz):
        return self.cfg.in_world(cx, cz)

    def lonlat_to_world(self, lon, lat):
        return self.cfg.lonlat_to_game(lon, lat)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--chunks", help="x0,z0,x1,z1 inclusive (default: all)")
    ap.add_argument("--no-meshes", action="store_true")
    ap.add_argument("--no-chunk-json", action="store_true")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    t0 = time.monotonic()
    try:
        chunks = cfg.parse_chunks(a.chunks)
        data = oranpark.load_osm(cfg)
        height = oranpark.HeightGrid.load(cfg, "conformed")
    except (ValueError, FileNotFoundError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    tiles = common.load_json(cfg.map_dir / "heightmaps" / "tiles.json")
    low_res = bool(tiles.get("low_res_fallback"))
    ways = roads.collect_ways(cfg, data)

    # ---- lane graph (always the whole map) ------------------------------------
    g = roads.build_graph(cfg, ways, data["nodes"], height)
    report = roads.validate_graph(cfg, g)
    doc, blob = roads.graph_document(cfg, g, report)
    doc["low_res_fallback_heights"] = low_res
    common.save_json(cfg.map_dir / "road_graph.json", doc, compact=True)
    (cfg.map_dir / "road_graph.bin").write_bytes(blob)
    pub = {k: v for k, v in report.items() if not k.startswith("_")}
    pub["roundabout_list"] = [{k: v for k, v in r.items() if not k.startswith("_")} for r in g["roundabouts"]]
    pub["inconsistent_roundabouts"] = [r["id"] for r in g["roundabouts"] if not r.get("consistent")]
    common.save_json(cfg.map_dir / "roads_report.json", pub)
    t_graph = time.monotonic() - t0
    log(f"lane graph: {report['nodes']} nodes, {report['lane_edges']} lane edges ({report['car_lane_edges']} car), "
        f"{report['connections']} connections, {report['lane_km_total']} lane-km "
        f"({report['car_lane_km']} car) in {t_graph:.1f} s")
    log(f"  connectivity: largest strongly connected component = {report['largest_scc_share_of_car_lane_km']:.2%} "
        f"of car lane-km ({report['scc_count']} components, {report['car_lanes_without_exit']} car lanes with no exit)")
    log(f"  roundabouts: {report['roundabouts']} ({report['roundabouts_clockwise_consistent']} clockwise + one-way "
        f"consistent, {report['roundabouts_closed_ring']} closed rings), mini-roundabouts {report['mini_roundabouts']}, "
        f"signals {report['signal_nodes']}, give-way {report['give_way_nodes']}, stop {report['stop_nodes']}, "
        f"crossings {report['crossing_nodes']}")
    log(f"  segments by lane count: {report['segments_by_total_lanes']}")
    log(f"  road_graph.json {human((cfg.map_dir / 'road_graph.json').stat().st_size)}, "
        f"road_graph.bin {human(len(blob))}")

    # ---- per-chunk JSON in the Phase 0 schema ---------------------------------
    rb_of_way = {wid: r["id"] for r in g["roundabouts"] for wid in r["ways"]}
    way_of = {w["id"]: w for w in ways}
    totals = Counter()
    index_chunks = {}
    if not a.no_chunk_json:
        t1 = time.monotonic()
        heights = {k: height.tile(*k) for k in chunks}
        chunk_data = {k: {"roads": [], "paths": [], "intersections": [], "edges": [], "buildings": [],
                          "areas": [], "coastlines": [], "points": []} for k in chunks}
        bmd.process_osm(data, _Zone(cfg), set(chunks), cfg.grid, heights, chunk_data)
        rbs_by_chunk = defaultdict(list)
        for r in doc["roundabouts"]:
            rbs_by_chunk[tuple(r["chunk"])].append(r)
        tile_of = {tuple(t["chunk"]): t for t in tiles["tiles"]}
        cdir = cfg.map_dir / "chunks"
        cdir.mkdir(parents=True, exist_ok=True)
        for key in chunks:
            cd = chunk_data[key]
            for lst in cd.values():
                lst.sort(key=lambda r: (r.get("id", 0), r.get("piece", 0), r.get("from", 0), r.get("to", 0),
                                        r.get("area_m2", 0)))
            for r in cd["roads"] + cd["paths"]:
                w = way_of.get(r["id"])
                if w is None:
                    continue
                # Schema-2 additions (the Phase 0 keys above are untouched).
                r["maxspeed_kmh"], r["maxspeed_source"] = w["rec"]["maxspeed_kmh"], w["rec"]["maxspeed_source"]
                r["roundabout_id"] = rb_of_way.get(r["id"], 0)
                r["kerbed"] = w["kerbed"]
                r["sidewalk"] = {"left": w["sidewalk"][0], "right": w["sidewalk"][1]}
                r["junction"] = w["tags"].get("junction")
                for k in ("turn:lanes", "turn:lanes:forward", "turn:lanes:backward", "cycleway", "foot", "footway",
                          "crossing", "segregated", "service"):
                    if k in w["tags"]:
                        r.setdefault("tags", {})[k] = w["tags"][k]
            x0, z0 = cfg.chunk_origin(*key)
            t = tile_of.get(key, {})
            stats = {k: len(cd[k]) for k in ("roads", "paths", "intersections", "edges", "buildings", "areas", "points")}
            stats["road_km"] = round(sum(r["length_m"] for r in cd["roads"]) / 1000, 2)
            stats["path_km"] = round(sum(r["length_m"] for r in cd["paths"]) / 1000, 2)
            stats["roundabouts"] = len(rbs_by_chunk.get(key, []))
            name = oranpark.stem(*key)
            out = {"schema": 2, "map": cfg.raw["name"], "chunk": list(key), "chunk_id": key[1] * cfg.n + key[0],
                   "origin": [x0, z0], "size_m": cfg.size, "zone": "oran_park", "crs": cfg.crs,
                   "driving_side": sf.DRIVING_SIDE, "axes": "+x east, +z south, +y up (global game metres)",
                   "height": {"tile": f"heightmaps/{name}.exr", "r16": f"heightmaps/{name}.r16",
                              "min_m": t.get("min_m"), "max_m": t.get("max_m"), "low_res_fallback": low_res},
                   "surface_map": f"surface/s_{key[0]:02d}_{key[1]:02d}.png", "surface_enum": sf.SURFACES,
                   "files": {"buildings_visual": f"chunks/visual/{name}.glb",
                             "buildings_collision": f"chunks/collision/{name}_col.glb",
                             "buildings_footprints": f"chunks/collision/{name}_bld.json",
                             "roads": f"chunks/roads/{name}_roads.glb",
                             "server_heightfield": f"server/heightfields/{name}.h16"},
                   "lane_graph": {"file": "road_graph.json", "edges": doc["chunk_edges"].get(str(key[1] * cfg.n + key[0]), [])},
                   "roundabouts": rbs_by_chunk.get(key, []),
                   "attribution": oranpark.OSM_CREDIT, "stats": stats, **cd}
            path = cdir / f"{name}.json"
            common.save_json(path, out, compact=True)
            for k, v in stats.items():
                totals[k] += v
            index_chunks[key] = {"chunk": list(key), "file": f"chunks/{name}.json", "bytes": path.stat().st_size, **stats}
        log(f"chunk JSON: {len(chunks)} files, {human(sum(c['bytes'] for c in index_chunks.values()))} "
            f"in {time.monotonic() - t1:.1f} s; totals {dict(totals)}")

    # ---- road meshes ----------------------------------------------------------
    mesh_tot = Counter()
    if not a.no_meshes:
        t1 = time.monotonic()
        meshes = roads.build_road_meshes(cfg, ways, g["roundabouts"], height, set(chunks))
        rdir = cfg.map_dir / "chunks" / "roads"
        rdir.mkdir(parents=True, exist_ok=True)
        for key in chunks:
            m = meshes[key]
            name = oranpark.stem(*key)
            glb = glb_writer.Glb()
            prims = []
            col_tris = 0
            for mat in sorted(m["visual"]):
                arr = m["visual"][mat].arrays()
                if arr:
                    col, rough, surf = roads.ROAD_MATERIALS[mat]
                    # Collision is not stored twice: every primitive whose material carries a "surface" is a
                    # collider for that ebike::Surface (docs/ORAN_PARK.md section 6).
                    glb.material(mat, base_color=col, roughness=rough,
                                 extras={"collision": surf is not None,
                                         **({"surface": sf.SURFACE_ID[surf], "surface_name": surf} if surf else {})})
                    prims.append({"material": mat, **arr})
                    if surf:
                        col_tris += len(arr["indices"]) // 3
            vis_tris = sum(len(p["indices"]) // 3 for p in prims)
            glb.add_mesh("roads", prims, extras={"role": "visual+collision"})
            x0, z0 = cfg.chunk_origin(*key)
            path = rdir / f"{name}_roads.glb"
            size = glb.save(path, scene_extras={"map": cfg.raw["name"], "chunk": list(key), "origin": [x0, z0],
                                                "low_res_fallback": low_res})
            st = {"roads_glb_bytes": size, "road_tris_visual": vis_tris, "road_tris_collision": col_tris,
                  **{k: round(v, 1) if isinstance(v, float) else v for k, v in m["stats"].items()}}
            index_chunks.setdefault(key, {"chunk": list(key)}).update(st)
            mesh_tot["bytes"] += size
            mesh_tot["tris_visual"] += vis_tris
            mesh_tot["tris_collision"] += col_tris
            mesh_tot["max_tris_visual"] = max(mesh_tot["max_tris_visual"], vis_tris)
        log(f"road meshes: {len(chunks)} files, {human(mesh_tot['bytes'])}, {mesh_tot['tris_visual']} visual tris "
            f"(max {mesh_tot['max_tris_visual']} in one chunk), {mesh_tot['tris_collision']} collision tris "
            f"in {time.monotonic() - t1:.1f} s")

    common.save_json(cfg.map_dir / "roads_index.json", {
        "schema": 1, "map": cfg.raw["name"], "low_res_fallback_heights": low_res,
        "graph": {"file": "road_graph.json", "binary": "road_graph.bin", **pub},
        "totals": dict(totals), "mesh_totals": dict(mesh_tot),
        "road_materials": {k: {"base_color": v[0], "roughness": v[1], "surface": v[2]} for k, v in roads.ROAD_MATERIALS.items()},
        "chunks": [index_chunks[k] for k in chunks if k in index_chunks],
        "seconds": round(time.monotonic() - t0, 1), "attribution": oranpark.OSM_CREDIT})
    log(f"done in {time.monotonic() - t0:.1f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())

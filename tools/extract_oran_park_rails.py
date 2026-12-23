#!/usr/bin/env python3
"""Grindable rails of the Oran Park 1:1 map: OSM features + height grid -> per-chunk rail data.

    python3 tools/extract_oran_park_rails.py --chunks all             # all 256 chunks, one process per core
    python3 tools/extract_oran_park_rails.py --chunks 7,7,9,9 --jobs 4
    python3 tools/extract_oran_park_rails.py --chunks all --force     # rebuild chunks that are up to date
    python3 tools/extract_oran_park_rails.py --verify                 # independent check of what is on disk

Options: --chunks all | x0,z0,x1,z1 (inclusive; several blocks joined with ';'), --jobs N (default: all cores),
--force (rebuild chunks whose inputs and settings did not change), --verify (no build; exit code 1 on a failure).

Runs on its own: it does not rebuild terrain, roads or buildings, and writes ONLY rail outputs. It is also a stage
of tools/build_oran_park_chunks.py (--rails / --no-rails).

Inputs : raw_data/osm/oran_park_16km.osm.pbf (+ raw_data/work/osm_parsed.pkl), raw_data/work/height_conformed.npy,
         raw_data/work/footprints_all.pkl, raw_data/work/surface.npy, assets_cache/oran_park/map_data/road_graph.json,
         game/world/hero_spots/hero_sites.json (pads to keep clear; tools/propose_oran_park_hero_sites.py),
         game/world/hero_spots/hero_rails.json (optional: curated rails merged into the chunk JSON and the index)
Outputs: assets_cache/oran_park/map_data/chunks/rails/chunk_XX_YY_rails.json     grind splines, every chunk
         assets_cache/oran_park/map_data/chunks/rails/chunk_XX_YY_rails.glb      visuals (chunks with geometry)
         assets_cache/oran_park/map_data/chunks/rails/col/chunk_XX_YY_rails_col.glb   collision (+ .gdignore)
         assets_cache/oran_park/map_data/chunks/rails/index.json                 totals, per-chunk numbers, spots

Rules, settings (the "rails" section of tools/oran_park.json) and formats: docs/GRIND_RAILS.md, "Pipeline".
Deterministic: the same inputs give byte-identical files; every random choice is a hash of the feature id.
"""
from __future__ import annotations

import argparse
import json
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import numpy as np  # noqa: E402

import common  # noqa: E402
from common import human, log  # noqa: E402
import glb_writer  # noqa: E402
import oranpark  # noqa: E402
import oranpark_rails as rails  # noqa: E402

# Expected "top of the grind edge minus ground" per generator (m). Ground = the height grid at the rail point.
# Bridge edges have no upper bound: the deck is a straight line between its ends and the ground may dip under it.
BANDS = {"st": (0.70, 1.30), "gr": (0.45, 1.0), "br": (0.45, 99.0), "ac": (0.45, 1.0), "lg": (0.38, 0.67),
         "bn": (0.38, 0.52)}


def verify(cfg: oranpark.Config, samples: int = 2000) -> int:
    """Check the files on disk without the generator's own clearance code. -> number of failed checks."""
    import shapely
    from shapely.geometry import LineString, Polygon
    out_dir = cfg.map_dir / "chunks" / "rails"
    rc = rails.rails_config(cfg.raw.get("rails"))
    height = oranpark.HeightGrid.load(cfg, "conformed")
    fails = 0
    ids = Counter()
    allr = []
    missing = bad_schema = outside = nan = 0
    mats, prim_max, tris, ctris = Counter(), 0, [], []
    wrong_winding = bad_colour = 0
    for key in cfg.all_chunks():
        name = oranpark.stem(*key)
        p = out_dir / f"{name}_rails.json"
        if not p.is_file():
            missing += 1
            continue
        raw = p.read_text()
        doc = json.loads(raw)
        if raw != json.dumps(doc, separators=(",", ":")):          # compact, no whitespace
            bad_schema += 1
        err = rails.validate_chunk_doc(doc, cfg.size, cfg.half, rc["min_piece_m"], rc["ledges"]["bench_length_m"])
        if err:
            bad_schema += 1
            print(f"  {name}: {err[:3]}")
        x0, z0 = cfg.chunk_origin(*key)
        for r in doc["rails"]:
            ids[r["rail_id"]] += 1
            pts = np.asarray(r["curve_points"], dtype=np.float64)
            if not np.isfinite(pts).all():
                nan += 1
            if not r["rail_id"].startswith("hero_"):
                if (pts[:, 0] < x0 - 0.01001).any() or (pts[:, 0] > x0 + cfg.size + 0.01001).any() \
                        or (pts[:, 2] < z0 - 0.01001).any() or (pts[:, 2] > z0 + cfg.size + 0.01001).any():
                    outside += 1
                allr.append((key, r, pts))
        vis, col = out_dir / f"{name}_rails.glb", out_dir / "col" / f"{name}_rails_col.glb"
        if vis.is_file():
            doc_g, blob = glb_writer.read_glb(vis)
            names = [m["name"] for m in doc_g.get("materials", [])]
            mats.update(names)
            prims = doc_g["meshes"][0]["primitives"]
            prim_max = max(prim_max, len(prims))
            if len(doc_g["meshes"]) != 1 or len(prims) > 3 or any("COLOR_0" not in q["attributes"] for q in prims):
                bad_schema += 1
            tris.append(sum(doc_g["accessors"][q["indices"]]["count"] // 3 for q in prims))
            for q in prims:                       # counter-clockwise winding must agree with the stored normals
                def arr(i, dt, w):
                    acc = doc_g["accessors"][i]
                    v = doc_g["bufferViews"][acc["bufferView"]]
                    return np.frombuffer(blob, dtype=dt, count=acc["count"] * w, offset=v.get("byteOffset", 0)).reshape(-1, w)
                pos, nrm = arr(q["attributes"]["POSITION"], "<f4", 3), arr(q["attributes"]["NORMAL"], "<f4", 3)
                ia = doc_g["accessors"][q["indices"]]
                idx = arr(q["indices"], "<u2" if ia["componentType"] == 5123 else "<u4", 1).reshape(-1, 3).astype(np.int64)
                t = pos[idx].astype(np.float64)
                fn = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])
                ok = np.linalg.norm(fn, axis=1) > 1e-10
                wrong_winding += int(((fn[ok] * nrm[idx][ok].mean(axis=1)).sum(axis=1) <= 0.0).sum())
                vc = arr(q["attributes"]["COLOR_0"], "u1", 4)
                bad_colour += int(((vc[:, 1] != 255) | (vc[:, 2] != 0) | (vc[:, 3] != 255)).sum())
            for acc in doc_g["accessors"]:
                if acc["type"] == "VEC3" and "min" in acc and not np.isfinite(acc["min"] + acc["max"]).all():
                    nan += 1
        if col.is_file():
            doc_c, _ = glb_writer.read_glb(col)
            q = doc_c["meshes"][0]["primitives"][0]
            if doc_c.get("materials") or set(q["attributes"]) != {"POSITION"}:
                bad_schema += 1
            ctris.append(doc_c["accessors"][q["indices"]]["count"] // 3)

    def check(label, n, detail=""):
        nonlocal fails
        fails += 1 if n else 0
        print(f"  [{'FAIL' if n else ' ok '}] {label}: {n}{detail}")

    print(f"verify: {len(allr)} generated rails in {len(cfg.all_chunks()) - missing} chunk files")
    check("chunk JSON files missing", missing)
    check("schema / format errors", bad_schema)
    check("rails with a point outside their chunk (+-0.01 m)", outside)
    check("non-finite values", nan)
    check("duplicate rail ids", sum(1 for v in ids.values() if v > 1))
    extra = set(mats) - {v[0] for v in rails.GLB_MATERIALS.values()}
    check("material names outside the three rail materials", len(extra), f" {sorted(extra)}" if extra else "")
    check("visual triangles whose winding disagrees with the stored normals", wrong_winding)
    check("vertices whose COLOR_0 is not (R, 255, 0, 255)", bad_colour)
    check("col/.gdignore missing", 0 if (out_dir / "col" / ".gdignore").is_file() else 1)
    # Heights: sample rail points against the height grid.
    rng = np.random.default_rng(20261223)
    bad_band, n_s = Counter(), Counter()
    dev = {}
    if allr:
        for i in rng.integers(0, len(allr), size=samples):
            key, r, pts = allr[int(i)]
            j = int(rng.integers(0, len(pts) - 1))
            t = float(rng.random())
            q = pts[j] + (pts[j + 1] - pts[j]) * t
            gen = r["rail_id"][2:4]
            d = float(q[1] - height.sample(q[0], q[2]))
            n_s[gen] += 1
            dev.setdefault(gen, []).append(d)
            lo, hi = BANDS[gen]
            if not lo <= d <= hi:
                bad_band[gen] += 1
    for gen in sorted(n_s):
        a = np.array(dev[gen])
        print(f"      {gen}: {n_s[gen]} samples, top - ground min {a.min():.2f} / median {np.median(a):.2f} / max {a.max():.2f} m, "
              f"band {BANDS[gen]}, outside {bad_band[gen]}" + (f"; {int((a > 1.3).sum())} more than 1.3 m above the ground "
              f"under the bridge" if gen == "br" else ""))
    check(f"sampled points outside the height band of their kind ({sum(n_s.values())} samples)", sum(bad_band.values()))
    # Clearances of ledges and benches, from the installed footprints and the lane graph (not the generator's indexes).
    fps = []
    for path in sorted((cfg.map_dir / "chunks" / "collision").glob("chunk_*_bld.json")):
        for b in json.loads(path.read_text())["buildings"]:
            if len(b["fp"]) >= 3:
                fps.append(Polygon(b["fp"]))
    btree = shapely.STRtree(fps)
    g = common.load_json(cfg.map_dir / "road_graph.json")["edges"]
    xyz = np.asarray(g["poly_xyz"], dtype=np.float64).reshape(-1, 3)
    off = g["poly_offset"]
    lanes = [LineString(xyz[off[i]:off[i + 1]][:, [0, 2]]) for i in range(g["count"]) if off[i + 1] - off[i] >= 2]
    ltree = shapely.STRtree(lanes)
    pads = [(k["id"], k["rect"], k["margin_m"]) for k in rc["keep_out"]]
    sites_path = cfg.p(rc["hero_sites"])
    if sites_path.is_file():
        pads += [(s["id"], s["aabb"], rc["hero_site_margin_m"]) for s in common.load_json(sites_path)["sites"]]
    in_b = near_b = near_l = in_pad_item = in_pad_any = n_items = 0
    for key, r, pts in allr:
        line = LineString(pts[:, [0, 2]])
        for _, (x0, z0, x1, z1), m in pads:
            if line.intersects(shapely.box(x0 - m, z0 - m, x1 + m, z1 + m)):
                in_pad_any += 1
        gen = r["rail_id"][2:4]
        if gen not in ("lg", "bn"):
            continue
        n_items += 1
        a, b = pts[0, [0, 2]], pts[-1, [0, 2]]
        d = (b - a) / np.hypot(*(b - a))
        left = np.array([d[1], -d[0]])
        depth = rc["ledges"]["width_m"] if gen == "lg" else rc["ledges"]["bench_depth_m"]
        body = Polygon([a, b, b + left * depth, a + left * depth])
        in_b += int(len(btree.query(body, predicate="intersects")) > 0)
        near_b += int(len(btree.query(body, predicate="dwithin", distance=rc["ledges"]["clear_building_m"] - 0.02)) > 0)
        near_l += int(len(ltree.query(body, predicate="dwithin", distance=rc["ledges"]["clear_lane_m"] - 0.02)) > 0)
    print(f"      {n_items} ledges / benches against {len(fps)} footprints (chunks/collision/*_bld.json) and {len(lanes)} lanes")
    check("ledge / bench bodies intersecting a building footprint", in_b)
    check(f"ledge / bench bodies within {rc['ledges']['clear_building_m']} m of a footprint", near_b)
    check(f"ledge / bench bodies within {rc['ledges']['clear_lane_m']} m of a lane centre-line", near_l)
    check("generated rails touching a venue pad + margin or a hero-site pad + margin", in_pad_any)
    if tris:
        print(f"      visual: {len(tris)} files, triangles max {max(tris)} / mean {np.mean(tris):.0f}, at most {prim_max} surfaces; "
              f"collision: {len(ctris)} files, triangles max {max(ctris) if ctris else 0} / mean {np.mean(ctris) if ctris else 0:.0f}")
    print("verify: " + ("all checks passed" if not fails else f"{fails} check(s) FAILED"))
    return fails


def report(cfg: oranpark.Config) -> None:
    out_dir = cfg.map_dir / "chunks" / "rails"
    idx = common.load_json(out_dir / "index.json")
    t = idx["totals"]
    ch = idx["chunks"]
    n = np.array([e["rails"] for e in ch.values()])
    tris = np.array([e["tris"] for e in ch.values()])
    ct = np.array([e["col_tris"] for e in ch.values()])
    surf = np.array([e.get("surfaces", 0) for e in ch.values()])
    files = [f for f in out_dir.rglob("*") if f.is_file() and f.suffix != ".import"]     # Godot's sidecars are not ours
    size = sum(f.stat().st_size for f in files)
    log(f"OSM features in the square: {idx.get('osm_counts')}")
    log(f"generation counters: {idx.get('generation')}")
    log(f"rails {t['rails']} ({t['length_m'] / 1000:.1f} km): by kind {t['by_kind']}, by material {t['by_material']}, "
        f"by source {t['by_source']}, by generator {t['by_generator']}, by tier {t['by_tier']}")
    top = sorted(ch.items(), key=lambda kv: -kv[1]["rails"])[:5]
    log(f"chunks with rails {int((n > 0).sum())} of {len(n)}; rails per chunk max {n.max()}, median {np.median(n):.0f}, "
        f"mean {n.mean():.1f} (chunks with rails: median {np.median(n[n > 0]) if (n > 0).any() else 0:.0f}); "
        f"top 5: {[(k, v['rails']) for k, v in top]}")
    has = tris > 0
    log(f"visual triangles total {tris.sum()}, per chunk max {tris.max()}, mean {tris.mean():.0f} "
        f"(over the {int(has.sum())} chunks with a .glb: {tris[has].mean() if has.any() else 0:.0f}); draw surfaces max {surf.max()}, "
        f"mean {surf[has].mean() if has.any() else 0:.2f}")
    log(f"collision triangles total {ct.sum()}, per chunk max {ct.max()}, mean {ct.mean():.0f}")
    log(f"output: {human(size)} in {len(files)} files "
        f"(JSON {human(t['json_bytes'])}, visual {human(t['glb_bytes'])}, collision {human(t['col_bytes'])}); "
        f"hero spots: {len(idx['spots'])}")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--chunks", help="'all' or x0,z0,x1,z1 inclusive, several joined with ';' (default: all 256)")
    ap.add_argument("--jobs", type=int, default=0, help="processes (default 0 = one per core)")
    ap.add_argument("--force", action="store_true", help="rebuild chunks that are up to date")
    ap.add_argument("--verify", action="store_true", help="check the files on disk instead of building")
    ap.add_argument("--samples", type=int, default=2000, help="rail points sampled against the height grid by --verify")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    if a.verify:
        return 1 if verify(cfg, a.samples) else 0
    try:
        chunks = cfg.parse_chunks(None if a.chunks in (None, "", "all") else a.chunks)
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    try:
        res = rails.run(cfg, chunks, jobs=a.jobs, force=a.force)
    except FileNotFoundError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    report(cfg)
    log(f"done: {res['built']} chunk(s) built with {res['jobs']} process(es) in {res['seconds']:.1f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())

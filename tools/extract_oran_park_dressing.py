#!/usr/bin/env python3
"""World dressing of the Oran Park 1:1 map: OSM + density rules -> per-chunk instance lists (trees, lights, signs, fences).

    python3 tools/extract_oran_park_dressing.py --chunks all            # all 256 chunks, one process per core
    python3 tools/extract_oran_park_dressing.py --chunks 7,7,9,9 --jobs 4
    python3 tools/extract_oran_park_dressing.py --chunks all --force    # rebuild chunks that are up to date
    python3 tools/extract_oran_park_dressing.py --verify                # independent check of what is on disk
    python3 tools/extract_oran_park_dressing.py --out game/assets/map_data/chunks/dressing   # write somewhere else

Options: --chunks all | x0,z0,x1,z1 (inclusive; several blocks joined with ';'), --jobs N (default: all cores),
--force, --verify (no build; exit code 1 on a failure), --out DIR (default <paths.out>/map_data/chunks/dressing;
in a --link install game/assets/map_data/chunks points there, so the game sees the files at once).

Runs on its own: it reads the pipeline's inputs and writes ONLY the dressing sidecar.

Inputs : raw_data/osm/oran_park_16km.osm.pbf (+ raw_data/work/osm_parsed.pkl, dressing_osm_extras.pkl),
         raw_data/work/height_conformed.npy, raw_data/work/footprints_all.pkl, raw_data/work/surface.npy,
         assets_cache/oran_park/map_data/road_graph.json, game/world/hero_spots/hero_sites.json (pads to keep clear)
Outputs: <out>/chunk_XX_YY_dressing.bin   10 bytes per instance (format: scripts/assets/oranpark_dressing.py)
         <out>/index.json                 totals, per-chunk counts
         <out>/.gdignore                  Godot does not scan the directory; the loader reads the files directly

Settings: optional "dressing" section of tools/oran_park.json over oranpark_dressing.DEFAULTS (one level deep).
Deterministic: the same inputs give byte-identical files; every random choice is an integer hash.
"""
from __future__ import annotations

import argparse
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import numpy as np  # noqa: E402

import common  # noqa: E402
from common import human, log  # noqa: E402
import oranpark  # noqa: E402
import oranpark_dressing as dressing  # noqa: E402


def verify(cfg: oranpark.Config, out_dir: Path) -> int:
    """Check the files on disk against the installed lane graph, footprints and height grid, without the
    generator's own clearance code. -> number of failed checks."""
    import json
    import shapely
    from shapely.geometry import LineString, Polygon
    height = oranpark.HeightGrid.load(cfg, "conformed")
    idx = common.load_json(out_dir / "index.json")
    fails = 0
    fps = []
    for path in sorted((cfg.map_dir / "chunks" / "collision").glob("chunk_*_bld.json")):
        for b in json.loads(path.read_text())["buildings"]:
            if len(b["fp"]) >= 3:
                fps.append(Polygon(b["fp"]))
    btree = shapely.STRtree(fps)
    g = common.load_json(cfg.map_dir / "road_graph.json")
    e = g["edges"]
    xyz = np.asarray(e["poly_xyz"], dtype=np.float64).reshape(-1, 3)
    off = e["poly_offset"]
    kinds = e.get("kind") or e.get("lane_kind")
    lanes = []
    for i in range(e["count"]):
        if off[i + 1] - off[i] >= 2 and (kinds is None or kinds[i] in (0, "car", "drive", "driving")):
            lanes.append(LineString(xyz[off[i]:off[i + 1]][:, [0, 2]]))
    ltree = shapely.STRtree(lanes)
    n = Counter()
    bad_file = in_bld = on_lane = outside = bad_y = wrong_count = 0
    dev = []
    per_chunk = []
    for key in cfg.all_chunks():
        tag = f"{key[0]:02d}_{key[1]:02d}"
        p = dressing.chunk_path(out_dir, key)
        want = idx["chunks"].get(tag, {}).get("count", 0)
        if not p.is_file():
            wrong_count += 1 if want else 0
            per_chunk.append(0)
            continue
        x0, z0 = cfg.chunk_origin(*key)
        try:
            doc = dressing.decode_chunk(p.read_bytes(), (x0, z0), cfg.size)
        except ValueError:
            bad_file += 1
            continue
        total = sum(len(v["x"]) for v in doc.values())
        per_chunk.append(total)
        wrong_count += int(total != want)
        for name, v in doc.items():
            n[name] += len(v["x"])
            p2 = np.column_stack([v["x"], v["z"]])
            pts = shapely.points(p2)
            outside += int(((v["x"] < x0 - 0.01) | (v["x"] > x0 + cfg.size + 0.01) | (v["z"] < z0 - 0.01)
                            | (v["z"] > z0 + cfg.size + 0.01)).sum())
            qi, ti = btree.query(pts, predicate="within")
            if name.startswith("fence"):
                # A fence may run along a wall: only panels whose centre is more than 0.35 m inside count.
                if len(qi):
                    deep = shapely.distance(pts[qi], shapely.boundary(np.array(fps, dtype=object)[ti])) > 0.35
                    in_bld += len(np.unique(qi[deep]))
                continue
            in_bld += len(np.unique(qi))
            # Trunk / pole centre closer than 1.0 m to a driving-lane centre-line = standing in the lane.
            qi, _ = ltree.query(pts, predicate="dwithin", distance=1.0)
            on_lane += len(np.unique(qi))
            d = v["y"] - height.sample(v["x"], v["z"])
            dev.append(d)
            bad_y += int(((d > 0.02) | (d < -0.6)).sum())

    def check(label, count, detail=""):
        nonlocal fails
        fails += 1 if count else 0
        print(f"  [{'FAIL' if count else ' ok '}] {label}: {count}{detail}")

    print(f"verify: {sum(n.values())} instances {dict(sorted(n.items()))} against {len(fps)} footprints and {len(lanes)} lanes")
    check("unreadable chunk files", bad_file)
    check("chunk counts that differ from index.json", wrong_count)
    check("instances outside their chunk (+-0.01 m)", outside)
    check("instances inside a building footprint (fence panels: deeper than 0.35 m)", in_bld)
    check("trees / poles within 1.0 m of a driving-lane centre-line", on_lane)
    check("trees / poles above the ground (> 0.02 m) or buried (> 0.6 m)", bad_y)
    if dev:
        d = np.concatenate(dev)
        print(f"      base - ground: min {d.min():.2f} / median {np.median(d):.2f} / max {d.max():.2f} m")
    check(".gdignore missing", 0 if (out_dir / ".gdignore").is_file() else 1)
    a = np.array(per_chunk)
    print(f"      per chunk: max {a.max()}, median {np.median(a):.0f}, chunks with dressing {int((a > 0).sum())}")
    print("verify: " + ("all checks passed" if not fails else f"{fails} check(s) FAILED"))
    return fails


def report(out_dir: Path) -> None:
    idx = common.load_json(out_dir / "index.json")
    t = idx["totals"]
    ch = idx["chunks"]
    log(f"OSM features: {idx.get('osm_counts')}")
    log(f"generation counters: {idx.get('generation')}")
    log(f"instances {t['instances']}: {t['by_kind']}")
    per_kind_max = Counter()
    for e in ch.values():
        for k, v in e["kinds"].items():
            per_kind_max[k] = max(per_kind_max[k], v)
    top = sorted(ch.items(), key=lambda kv: -kv[1]["count"])[:5]
    n = np.array([e["count"] for e in ch.values()])
    log(f"chunks with dressing {t['chunks_with_dressing']} of {t['chunks']}; per chunk max {n.max()}, "
        f"median {np.median(n):.0f}, mean {n.mean():.0f}; per-kind max {dict(per_kind_max)}; "
        f"top 5: {[(k, v['count']) for k, v in top]}")
    files = [f for f in out_dir.iterdir() if f.is_file()]
    size = sum(f.stat().st_size for f in files)
    log(f"output: {human(size)} in {len(files)} files under {out_dir} (chunk files {human(t['bytes'])}, "
        f"largest {human(max(e['bytes'] for e in ch.values()))}, index {human((out_dir / 'index.json').stat().st_size)})")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--chunks", help="'all' or x0,z0,x1,z1 inclusive, several joined with ';' (default: all 256)")
    ap.add_argument("--jobs", type=int, default=0, help="processes (default 0 = one per core)")
    ap.add_argument("--force", action="store_true", help="rebuild chunks that are up to date")
    ap.add_argument("--verify", action="store_true", help="check the files on disk instead of building")
    ap.add_argument("--out", type=Path, help="output directory (default <paths.out>/map_data/chunks/dressing)")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    out_dir = (a.out if a.out.is_absolute() else Path.cwd() / a.out) if a.out else cfg.map_dir / "chunks" / "dressing"
    if a.verify:
        return 1 if verify(cfg, out_dir) else 0
    try:
        chunks = cfg.parse_chunks(None if a.chunks in (None, "", "all") else a.chunks)
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    try:
        res = dressing.run(cfg, chunks, jobs=a.jobs, force=a.force, out_dir=out_dir)
    except FileNotFoundError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    (out_dir / ".gdignore").touch()
    report(out_dir)
    log(f"done: {res['built']} chunk(s) built with {res['jobs']} process(es) in {res['seconds']:.1f} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())

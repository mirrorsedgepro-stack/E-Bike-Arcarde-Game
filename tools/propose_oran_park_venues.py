#!/usr/bin/env python3
"""Propose anchors for the three custom riding venues on the Oran Park map.

    tools/propose_oran_park_venues.py            # print the proposals
    tools/propose_oran_park_venues.py --write    # also store them under "venues" in tools/oran_park.json

Needs the terrain build (raw_data/work/height_conformed.npy, surface.npy), the OSM layers and, when present, the
building footprints written by tools/build_oran_park_chunks.py.

Method (16 m cells over the whole 16 km square):
  blocked  = any building (+24 m), any sealed road or path painted in the surface raster (+16 m), water (+16 m),
             and OSM land use that is not free to build on (residential, industrial, retail, commercial, cemetery,
             school grounds, golf course, pitches, woods / forest / nature reserve / wetland)
  slope    = gradient of the conformed height grid, averaged over the candidate rectangle
A venue is a W x H rectangle (axis-aligned, both orientations tried) with no blocked cell. Among the free
rectangles the tool takes the one with the lowest cost = distance to the preferred spot (km) + slope penalty.
Sizes are PLACEHOLDERS until the venue builders say what they need: change VENUES below and run again.
With the 30 m fallback elevation model the slopes are smoothed; run again after NSW LiDAR is ingested.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import oranpark  # noqa: E402

CELL = 16.0
# name: size (m), preferred lon/lat, slope window (mean %, lo..hi), max search radius (m), note
VENUES = {
    "pump_track": {
        "title": "Pump track", "size_m": (64, 48), "prefer_lonlat": (150.7440, -33.9996), "slope_pct": (0.0, 3.0),
        "max_dist_m": 1500, "prefer_note": "Oran Park town centre / Dawson-Damer Park"},
    "race_track": {
        "title": "Race circuit (tribute to the former Oran Park Raceway)", "size_m": (960, 640),
        "prefer_lonlat": (150.7330, -34.0060), "slope_pct": (0.0, 4.0), "max_dist_m": 6000,
        "prefer_note": "site of the former raceway (now housing), then the flats toward Bringelly"},
    "mx_track": {
        "title": "Motocross track", "size_m": (420, 320), "prefer_lonlat": (150.7000, -34.0050), "slope_pct": (4.0, 14.0),
        "max_dist_m": 5000, "prefer_note": "rolling clay hills toward Cobbitty"},
}
BLOCK_LANDUSE = {"residential", "industrial", "retail", "commercial", "cemetery", "education", "schoolyard", "school",
                 "golf_course", "pitch", "wood", "forest", "nature_reserve", "wetland", "religious", "sports_centre",
                 "swimming_pool", "playground", "farmyard", "orchard", "plant_nursery", "railway", "military",
                 "quarry", "landfill", "garden", "water", "reservoir", "basin"}


def _window_sum(a: np.ndarray, h: int, w: int) -> np.ndarray:
    ii = np.zeros((a.shape[0] + 1, a.shape[1] + 1), dtype=np.float64)
    ii[1:, 1:] = a.cumsum(0).cumsum(1)
    return ii[h:, w:] - ii[:-h, w:] - ii[h:, :-w] + ii[:-h, :-w]


def _dilate(mask: np.ndarray, r: int) -> np.ndarray:
    if r <= 0:
        return mask
    k = 2 * r + 1
    pad = np.pad(mask.astype(np.float64), r)
    return _window_sum(pad, k, k) > 0


def analyse(cfg: oranpark.Config):
    from PIL import Image, ImageDraw
    work = cfg.raw_dir / "work"
    size_m = cfg.size * 16
    n = int(size_m / CELL)                                 # 1000 cells
    surf = np.load(work / "surface.npy", mmap_mode="r")
    f = surf.shape[0] // n                                     # 8 surface pixels per cell (rounded down)
    s = np.asarray(surf[: n * f, : n * f]).reshape(n, f, n, f)
    sealed = ((s == 0) | (s == 3) | (s == 5)).any(axis=(1, 3))
    water = (s == 255).any(axis=(1, 3))
    del s
    # Land use and buildings, rasterised at cell resolution. Row 0 = north, x east.
    img = Image.new("L", (n, n), 0)
    d = ImageDraw.Draw(img)
    sq = cfg.square_en()
    e0, n1 = sq[0], sq[3]

    def px(ring):
        return [((x - e0) / CELL, (n1 - y) / CELL) for x, y in ring]

    layers = cfg.raw_dir / "osm" / "layers"
    for feat in json.loads((layers / "landuse.geojson").read_text())["features"]:
        p = feat["properties"]
        kinds = {p.get(k) for k in ("landuse", "leisure", "natural", "amenity", "kind")} - {None}
        if not (kinds & BLOCK_LANDUSE):
            continue
        g = feat["geometry"]
        polys = [g["coordinates"]] if g["type"] == "Polygon" else g["coordinates"] if g["type"] == "MultiPolygon" else []
        for poly in polys:
            if len(poly[0]) >= 3:
                d.polygon(px(poly[0]), fill=1)
    land = np.asarray(img) > 0
    bimg = Image.new("L", (n, n), 0)
    bd = ImageDraw.Draw(bimg)
    count = 0
    half = size_m / 2
    for path in sorted((cfg.out_dir / "map_data" / "chunks" / "collision").glob("chunk_*_bld.json")):
        for b in json.loads(path.read_text())["buildings"]:
            ring = [((x + half) / CELL, (z + half) / CELL) for x, z in b["fp"]]
            if len(ring) >= 3:
                bd.polygon(ring, fill=1, outline=1)
                count += 1
    if count == 0:                                             # buildings not built yet: OSM footprints only
        for feat in json.loads((layers / "buildings.geojson").read_text())["features"]:
            g = feat["geometry"]
            if g["type"] == "Polygon":
                bd.polygon(px(g["coordinates"][0]), fill=1, outline=1)
    built = np.asarray(bimg) > 0
    blocked = _dilate(built, 2) | _dilate(sealed, 1) | _dilate(water, 1) | land
    hg = np.load(work / "height_conformed.npy", mmap_mode="r")
    step = (hg.shape[0] - 1) // n
    h = np.asarray(hg[::step, ::step][: n + 1, : n + 1], dtype=np.float64)
    gz, gx = np.gradient(h, CELL)
    slope = (np.hypot(gx, gz) * 100.0)[:n, :n]                 # percent
    relief = h[:n, :n]
    return blocked, slope, relief, count


def propose(cfg, blocked, slope, relief, spec) -> dict | None:
    n = blocked.shape[0]
    half = cfg.size * 8
    px_, pz_ = cfg.lonlat_to_game(*spec["prefer_lonlat"])
    best = None
    for w_m, h_m in {tuple(spec["size_m"]), tuple(spec["size_m"])[::-1]}:
        w, h = int(np.ceil(w_m / CELL)), int(np.ceil(h_m / CELL))
        free = _window_sum(blocked.astype(np.float64), h, w) == 0
        mean_slope = _window_sum(slope, h, w) / (w * h)
        jj, ii = np.nonzero(free)
        if len(jj) == 0:
            continue
        cx = (ii + w / 2) * CELL - half
        cz = (jj + h / 2) * CELL - half
        dist = np.hypot(cx - px_, cz - pz_)
        ms = mean_slope[jj, ii]
        lo, hi = spec["slope_pct"]
        pen = np.where(ms < lo, (lo - ms) * 0.4, np.where(ms > hi, (ms - hi) * 0.8, 0.0))
        cost = dist / 1000.0 + pen
        cost[dist > spec["max_dist_m"]] = np.inf
        k = int(np.argmin(cost))
        if not np.isfinite(cost[k]):
            continue
        if best is None or cost[k] < best["_cost"]:
            j, i = int(jj[k]), int(ii[k])
            win = relief[j:j + h, i:i + w]
            x, z = float(cx[k]), float(cz[k])
            e, nn = cfg.game_to_en(x, z)
            lon, lat = cfg.game_to_lonlat(x, z)
            x0, z0, x1, z1 = x - w_m / 2, z - h_m / 2, x + w_m / 2, z + h_m / 2
            chunks = sorted({cfg.chunk_of(a, b) for a in (x0, x1 - 0.01) for b in (z0, z1 - 0.01)})
            best = {
                "_cost": float(cost[k]), "title": spec["title"], "status": "proposed",
                "game_xz": [round(x, 1), round(z, 1)], "ground_y_m": round(float(np.median(win)), 2),
                "mga56_en": [round(e, 1), round(nn, 1)], "lonlat": [round(lon, 6), round(lat, 6)],
                "footprint_m": [w_m, h_m], "aabb_game": [round(v, 1) for v in (x0, z0, x1, z1)],
                "chunks": [list(c) for c in chunks],
                "mean_slope_pct": round(float(ms[k]), 2), "relief_m": round(float(win.max() - win.min()), 2),
                "distance_to_preferred_m": round(float(dist[k])), "preferred": spec["prefer_note"],
                "clear_of": "buildings +24 m, sealed roads and paths +16 m, water +16 m, built-up / wooded land use",
            }
    if best:
        del best["_cost"]
    return best


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--write", action="store_true", help='store the result under "venues" in tools/oran_park.json')
    a = ap.parse_args(argv)
    cfg = oranpark.Config()
    blocked, slope, relief, nb = analyse(cfg)
    print(f"free land: {100.0 * (1.0 - blocked.mean()):.1f}% of the map at {CELL:g} m cells ({nb} building footprints)")
    out = {}
    for key, spec in VENUES.items():
        r = propose(cfg, blocked, slope, relief, spec)
        if r is None:
            print(f"{key}: no free {spec['size_m']} m rectangle within {spec['max_dist_m']} m")
            continue
        out[key] = r
        print(f"{key}: centre x {r['game_xz'][0]}, z {r['game_xz'][1]}, y {r['ground_y_m']}  E {r['mga56_en'][0]} N {r['mga56_en'][1]}"
              f"  ({r['lonlat'][1]}, {r['lonlat'][0]})  {r['footprint_m'][0]} x {r['footprint_m'][1]} m, slope {r['mean_slope_pct']}%,"
              f" relief {r['relief_m']} m, {r['distance_to_preferred_m']} m from preferred, chunks {r['chunks']}")
    if a.write and out:
        path = HERE.parent / "oran_park.json"
        doc = json.loads(path.read_text())
        dem = json.loads((cfg.out_dir / "map_data" / "terrain_report.json").read_text()) if (cfg.out_dir / "map_data" / "terrain_report.json").is_file() else {}
        doc["venues"] = {"_note": "Proposals from tools/propose_oran_park_venues.py. Footprint sizes are placeholders; "
                                  "slopes come from the elevation model in use when the tool ran.",
                         "low_res_elevation": bool(dem.get("base", {}).get("low_res_fallback", True)), **out}
        path.write_text(json.dumps(doc, indent=2) + "\n")
        print(f"wrote venues to {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

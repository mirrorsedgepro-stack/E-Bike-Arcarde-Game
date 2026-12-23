#!/usr/bin/env python3
"""Build the Sydney map data set: height tiles + per-chunk OSM JSON.

    build_map_data.py --dry-run
    build_map_data.py --chunks 7,5,8,6            # 2 x 2 km around the CBD
    build_map_data.py                             # all 256 chunks, preset "simple"
    build_map_data.py --preset condensed
    build_map_data.py --osm-source geofabrik --yes
    build_map_data.py --dem-dir ~/Downloads/elvis # LiDAR GeoTIFFs from the ELVIS portal

Output (under <dest>/map_data, i.e. res://assets/map_data):

    heightmaps/h_XX_YY.png   513 x 513, 16-bit grey, shared edge row/column with neighbours
    heightmaps/h_XX_YY.r16   512 x 512 little-endian uint16 (Terrain3D region; with --r16)
    heightmaps/tiles.json    height scale, metres per pixel, world origin, per-tile min/max/source
    surface/s_XX_YY.png      256 x 256, 8-bit: ebike::Surface id per cell (255 = water)
    chunks/chunk_XX_YY.json  roads, paths, intersections, graph edges, buildings, areas
    index.json               what was built, counts, sources, attribution

XX = cx (0 west .. 15 east), YY = cz (0 north .. 15 south). All coordinates
in the JSON are global game metres: +x east, +z south, y up; chunk (cx, cz)
starts at (cx*1000 - 8000, cz*1000 - 8000).

Python packages: numpy, pyproj, shapely, Pillow, and GDAL's binding *or*
rasterio for the DEM. pacman: python-numpy python-pyproj python-shapely
python-pillow python-gdal (+ python-osmium only for .osm.pbf input).
"""
from __future__ import annotations

import argparse
import math
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
from common import FetchError, human, log, warn  # noqa: E402

try:
    import numpy as np
    import pyproj
    import shapely
    from shapely.geometry import Polygon, box
    from PIL import Image, ImageDraw
except ImportError as _e:  # pragma: no cover
    sys.exit(f"build_map_data.py: missing Python module ({_e.name}).\n"
             "  Arch:  sudo scripts/install-deps-sudo.sh   (python-numpy python-pyproj python-shapely python-pillow python-gdal)\n"
             "  venv:  python3 -m venv .venv && .venv/bin/pip install numpy pyproj shapely Pillow rasterio osmium\n"
             "         then run this script with .venv/bin/python")

import mapdata_dem as dem  # noqa: E402
import mapdata_osm as osm  # noqa: E402
import surfaces as sf  # noqa: E402

ZONES_FILE = Path(__file__).resolve().parent / "map_zones.json"
OSM_CREDIT = "Map data © OpenStreetMap contributors, available under the Open Database Licence (ODbL) 1.0"


# ------------------------------------------------------------------ geometry --
class Zone:
    """A rectangle of chunks mapped onto a real-world window by a similarity transform."""

    def __init__(self, cfg: dict, grid: dict, crs: pyproj.CRS):
        self.key, self.name = cfg["key"], cfg["name"]
        d = cfg["dest"]
        self.cx0, self.cz0, self.w, self.h = d["cx"], d["cz"], d["w"], d["h"]
        self.scale = float(cfg.get("scale", 1.0))
        self.exag = float(cfg.get("height_exaggeration", 1.0))
        self.default_surface = sf.SURFACE_ID[cfg.get("default_surface", "Grass")]
        size, half = grid["chunk_size_m"], grid["chunks"] * grid["chunk_size_m"] / 2
        self.x0, self.z0 = self.cx0 * size - half, self.cz0 * size - half
        self.x1, self.z1 = self.x0 + self.w * size, self.z0 + self.h * size
        self.xc, self.zc = (self.x0 + self.x1) / 2, (self.z0 + self.z1) / 2
        self.crs = crs
        self._to_crs = pyproj.Transformer.from_crs("EPSG:4326", crs, always_xy=True)
        self._to_ll = pyproj.Transformer.from_crs(crs, "EPSG:4326", always_xy=True)
        self.ea, self.na = self._to_crs.transform(*cfg["anchor_lonlat"])
        th = math.radians(float(cfg.get("rotation_deg", 0.0)))
        self.cos, self.sin = math.cos(th), math.sin(th)

    def contains_chunk(self, cx: int, cz: int) -> bool:
        return self.cx0 <= cx < self.cx0 + self.w and self.cz0 <= cz < self.cz0 + self.h

    def world_to_source(self, x, z):
        """Game metres -> (easting, northing) in the metric CRS."""
        e = (np.asarray(x, dtype=np.float64) - self.xc) / self.scale
        n = -(np.asarray(z, dtype=np.float64) - self.zc) / self.scale
        return self.ea + e * self.cos - n * self.sin, self.na + e * self.sin + n * self.cos

    def source_to_world(self, east, north):
        de, dn = np.asarray(east, dtype=np.float64) - self.ea, np.asarray(north, dtype=np.float64) - self.na
        e = de * self.cos + dn * self.sin
        n = -de * self.sin + dn * self.cos
        return self.xc + e * self.scale, self.zc - n * self.scale

    def lonlat_to_world(self, lon, lat):
        return self.source_to_world(*self._to_crs.transform(lon, lat))

    def lonlat_bounds(self, x0, z0, x1, z1, margin_m=60.0):
        """Geographic bbox (w, s, e, n) of a world-space rectangle, with a margin."""
        xs = np.array([x0 - margin_m, x1 + margin_m, x0 - margin_m, x1 + margin_m])
        zs = np.array([z0 - margin_m, z0 - margin_m, z1 + margin_m, z1 + margin_m])
        lon, lat = self._to_ll.transform(*self.world_to_source(xs, zs))
        return float(np.min(lon)), float(np.min(lat)), float(np.max(lon)), float(np.max(lat))


def chunk_origin(cx: int, cz: int, grid: dict) -> tuple[float, float]:
    size, half = grid["chunk_size_m"], grid["chunks"] * grid["chunk_size_m"] / 2
    return cx * size - half, cz * size - half


def split_polyline_by_grid(pts: np.ndarray, ids: list[int], size: float, half: float):
    """Cut a polyline at chunk boundaries.

    pts: (N, 2) world x/z. Yields ((cx, cz), points (M, 2), node ids) per run
    of consecutive segments inside one chunk. Boundary points are inserted
    (node id 0) so neighbouring pieces share an exact end point.
    """
    out_pts, out_ids = [pts[0]], [ids[0]]
    for i in range(1, len(pts)):
        a, b = pts[i - 1], pts[i]
        ts = []
        for axis in (0, 1):
            lo, hi = sorted((a[axis], b[axis]))
            if hi - lo < 1e-9:
                continue
            k0, k1 = math.floor((lo + half) / size) + 1, math.ceil((hi + half) / size) - 1
            for k in range(k0, k1 + 1):
                t = (k * size - half - a[axis]) / (b[axis] - a[axis])
                if 1e-9 < t < 1 - 1e-9:
                    ts.append(t)
        for t in sorted(set(ts)):
            out_pts.append(a + (b - a) * t)
            out_ids.append(0)
        out_pts.append(b)
        out_ids.append(ids[i])
    run_pts, run_ids, run_key = [out_pts[0]], [out_ids[0]], None
    for i in range(1, len(out_pts)):
        mid = (out_pts[i - 1] + out_pts[i]) / 2
        key = (int(math.floor((mid[0] + half) / size)), int(math.floor((mid[1] + half) / size)))
        if run_key is not None and key != run_key:
            yield run_key, np.array(run_pts), run_ids
            run_pts, run_ids = [out_pts[i - 1]], [out_ids[i - 1]]
        run_key = key
        run_pts.append(out_pts[i])
        run_ids.append(out_ids[i])
    if run_key is not None and len(run_pts) >= 2:
        yield run_key, np.array(run_pts), run_ids


def sample_height(grid_h: np.ndarray | None, x0: float, z0: float, step: float, x, z):
    """Bilinear lookup in one chunk's height grid (float metres)."""
    if grid_h is None:
        return np.zeros(np.shape(x), dtype=np.float32)
    n = grid_h.shape[0] - 1
    fx = np.clip((np.asarray(x) - x0) / step, 0, n)
    fz = np.clip((np.asarray(z) - z0) / step, 0, n)
    ix, iz = np.minimum(fx.astype(int), n - 1), np.minimum(fz.astype(int), n - 1)
    tx, tz = fx - ix, fz - iz
    return (grid_h[iz, ix] * (1 - tx) * (1 - tz) + grid_h[iz, ix + 1] * tx * (1 - tz)
            + grid_h[iz + 1, ix] * (1 - tx) * tz + grid_h[iz + 1, ix + 1] * tx * tz)


def r2(v) -> float:
    return round(float(v), 2)


# ----------------------------------------------------------------- elevation --
def _window_reduce(a: np.ndarray, r: int, fn) -> np.ndarray:
    """Separable sliding min / max / mean over a (2r + 1) window, edge-padded."""
    from numpy.lib.stride_tricks import sliding_window_view
    for axis in (0, 1):
        padded = np.pad(a, [(r, r) if ax == axis else (0, 0) for ax in (0, 1)], mode="edge")
        a = fn(sliding_window_view(padded, 2 * r + 1, axis=axis), axis=-1)
    return a


def ground_filter(h: np.ndarray, r: int) -> np.ndarray:
    """Crude bare-earth estimate for a surface model: grey opening, then a blur.

    Copernicus GLO-30 measures roofs and tree canopy. An opening (min then max
    over a window of radius r) removes bumps narrower than the window, such as
    single buildings, while keeping hills and ridges. It cannot remove a whole
    district of towers, and it rounds off real cliffs: it only makes the
    fallback rideable until LiDAR tiles are supplied.
    """
    opened = _window_reduce(_window_reduce(h, r, np.min), r, np.max)
    return _window_reduce(opened, max(1, r // 3), np.mean).astype(np.float32)


def build_heights(chunks, zone_of, grid, rasters, crs, out_dir: Path, write_r16: bool,
                  ground_filter_m: float = 0.0):
    """-> ({(cx, cz): float32 grid in game metres}, tiles.json entries)."""
    px, size = grid["tile_px"], grid["chunk_size_m"]
    step = size / px
    hmin, hmax = grid["height_min_m"], grid["height_max_m"]
    hm_dir = out_dir / "heightmaps"
    hm_dir.mkdir(parents=True, exist_ok=True)
    # Raw height tiles are importer input, not run-time resources: keep the
    # Godot editor from importing 256 PNGs as (8-bit) textures.
    (hm_dir / ".gdignore").write_text("", encoding="utf-8")
    heights, tiles = {}, []
    lin = np.arange(px + 1, dtype=np.float64) * step
    for cx, cz in chunks:
        x0, z0 = chunk_origin(cx, cz, grid)
        zone = zone_of.get((cx, cz))
        used = {}
        if zone is None:
            h = np.zeros((px + 1, px + 1), dtype=np.float32)
        else:
            # Sample with a margin so the ground filter sees the same
            # neighbourhood on both sides of a chunk edge (no seams).
            pad = int(math.ceil(ground_filter_m / step)) * 2 if ground_filter_m > 0 else 0
            ext = (np.arange(px + 1 + 2 * pad, dtype=np.float64) - pad) * step
            gx, gz = np.meshgrid(x0 + ext, z0 + ext)
            e, n = zone.world_to_source(gx, gz)
            h, used = dem.sample_sources(rasters, e, n, crs)
            sea = np.isnan(h)
            h = np.where(sea, 0.0, h)
            if pad and dem.GLO30_LABEL in used and "elvis_user_dem" not in used:
                h = ground_filter(h, pad // 2)
                used["ground_filter_m"] = ground_filter_m
            if pad:
                h, sea = h[pad:-pad, pad:-pad], sea[pad:-pad, pad:-pad]
            if sea.any():
                used["sea_level_fill"] = float(sea.mean())
            h = (h * zone.scale * zone.exag).astype(np.float32)
        clipped = float(((h < hmin) | (h > hmax)).mean())
        if clipped > 0:
            warn(f"chunk {cx},{cz}: {clipped:.1%} of heights outside [{hmin}, {hmax}] m were clamped")
        h = np.clip(h, hmin, hmax)
        q = np.round((h - hmin) / (hmax - hmin) * 65535.0).astype(np.uint16)
        name = f"h_{cx:02d}_{cz:02d}"
        Image.fromarray(q).save(hm_dir / f"{name}.png", compress_level=6)
        if write_r16:
            q[:px, :px].astype("<u2").tofile(hm_dir / f"{name}.r16")
        # Keep what the game will actually see (after quantisation).
        heights[(cx, cz)] = q.astype(np.float32) / 65535.0 * (hmax - hmin) + hmin
        tiles.append({
            "chunk": [cx, cz], "file": f"{name}.png", **({"r16": f"{name}.r16"} if write_r16 else {}),
            "world_origin": [x0, z0], "zone": zone.key if zone else None,
            "min_m": r2(h.min()), "max_m": r2(h.max()),
            "sources": {k: round(v, 4) for k, v in used.items() if k != "ground_filter_m"},
            "low_res_fallback": dem.GLO30_LABEL in used,
            "ground_filter_m": used.pop("ground_filter_m", 0.0),
        })
    return heights, tiles


# ----------------------------------------------------------------------- OSM --
def classify_way(tags: dict):
    hw = tags.get("highway", "")
    if hw in sf.SKIP_CLASSES or not hw:
        return None
    if tags.get("area") == "yes":
        return None
    if hw in sf.ROAD_CLASSES:
        return "road"
    if hw in sf.PATH_CLASSES:
        return "path"
    return None


def way_record(way: dict, kind: str) -> dict:
    """Everything about a way that does not depend on geometry."""
    tags = way["tags"]
    hw = tags["highway"]
    surface, why = sf.way_surface(tags)
    oneway = sf.oneway_direction(tags) if kind == "road" else (1 if tags.get("oneway") == "yes" else 0)
    speed, speed_src = sf.parse_maxspeed(tags, hw)
    rec = {
        "id": way["id"], "class": hw, "name": tags.get("name"), "ref": tags.get("ref"),
        "surface": sf.SURFACE_ID[surface], "surface_name": surface, "surface_tag": tags.get("surface"),
        "surface_source": why,
        "oneway": bool(oneway),
        "maxspeed_kmh": speed, "maxspeed_source": speed_src,
        "bridge": tags.get("bridge") not in (None, "no"), "tunnel": tags.get("tunnel") not in (None, "no"),
        "layer": int(sf.parse_float(tags.get("layer"), 0.0)),
        "lit": tags.get("lit") == "yes", "access": tags.get("access"),
    }
    if kind == "road":
        rec["lanes"] = sf.lane_layout(tags, hw, 1 if oneway else 0)
        rec["width_m"] = rec["lanes"]["carriageway_width_m"]
        rec["laneway"] = hw == "service" and tags.get("service") in ("alley", "driveway")
        rec["service"] = tags.get("service")
        rec["roundabout"] = tags.get("junction") in ("roundabout", "circular")
        rec["car_passable"] = tags.get("motor_vehicle") != "no" and tags.get("access") != "no"
    else:
        rec["width_m"] = r2(sf.parse_length_m(tags.get("width")) or sf.PATH_WIDTH.get(hw, 1.5))
        rec["steps"] = hw == "steps"
        if hw == "steps":
            rec["step_count"] = int(sf.parse_float(tags.get("step_count"), 0)) or None
            rec["ramp"] = tags.get("ramp") in ("yes", "bicycle") or tags.get("ramp:bicycle") == "yes"
        if hw == "track":
            rec["tracktype"] = tags.get("tracktype")
            rec["fire_trail"] = "fire" in (tags.get("name", "") + tags.get("description", "")).lower() \
                or tags.get("emergency") in ("yes", "designated")
        rec["bicycle"] = tags.get("bicycle")
        # Tracks are drivable by a 4WD; nothing else in this list takes a car.
        rec["car_passable"] = hw == "track" and tags.get("motor_vehicle") != "no"
    rec["_reverse"] = oneway == -1
    return rec


def process_osm(data: dict, zone: Zone, wanted: set, grid: dict, heights: dict, chunk_data: dict) -> None:
    size, half, px = grid["chunk_size_m"], grid["chunks"] * grid["chunk_size_m"] / 2, grid["tile_px"]
    step = size / px

    def y_at(key, x, z):
        x0, z0 = chunk_origin(*key, grid)
        return sample_height(heights.get(key), x0, z0, step, x, z)

    def chunk_of(x, z):
        return int(math.floor((x + half) / size)), int(math.floor((z + half) / size))

    def in_zone(key) -> bool:
        return key in wanted and zone.contains_chunk(*key)

    # ---- ways: roads, paths, coastline --------------------------------------
    node_use: dict[int, list] = {}        # node id -> [way id, ...] (one entry per incident way end / pass)
    node_pos: dict[int, tuple] = {}
    graph_ways = []
    for way in data["ways"]:
        tags = way["tags"]
        lon = np.array([c[0] for c in way["coords"]])
        lat = np.array([c[1] for c in way["coords"]])
        x, z = zone.lonlat_to_world(lon, lat)
        pts = np.column_stack([x, z])
        ids = list(way["nodes"])
        if tags.get("natural") == "coastline" and "highway" not in tags:
            for key, p, _ in split_polyline_by_grid(pts, ids, size, half):
                if in_zone(key):
                    chunk_data[key]["coastlines"].append({"id": way["id"], "points": [[r2(a), r2(b)] for a, b in p]})
            continue
        kind = classify_way(tags)
        if kind is None:
            continue
        rec = way_record(way, kind)
        if rec.pop("_reverse"):
            pts, ids = pts[::-1], ids[::-1]
        graph_ways.append((way["id"], kind, rec, pts, ids))
        for j, nid in enumerate(ids):
            if nid:
                # Passing through a node counts as two segment ends, an end point as one.
                node_use.setdefault(nid, []).extend([way["id"]] * (1 if j in (0, len(ids) - 1) else 2))
                node_pos[nid] = (pts[j][0], pts[j][1])
        piece = 0
        for key, p, pid in split_polyline_by_grid(pts, ids, size, half):
            if not in_zone(key):
                continue
            ys = y_at(key, p[:, 0], p[:, 1])
            seg = np.hypot(np.diff(p[:, 0]), np.diff(p[:, 1]))
            out = dict(rec)
            out.update({"piece": piece, "length_m": r2(seg.sum()),
                        "points": [[r2(a), r2(h), r2(b)] for (a, b), h in zip(p, ys)], "nodes": pid})
            chunk_data[key]["roads" if kind == "road" else "paths"].append(out)
            piece += 1

    # ---- intersections and graph edges --------------------------------------
    tagged_nodes = {n["id"]: n["tags"] for n in data["nodes"]}
    junction = {nid for nid, use in node_use.items() if len(use) != 2 or len(set(use)) > 1}
    for nid in junction:
        x, z = node_pos[nid]
        key = chunk_of(x, z)
        if not in_zone(key):
            continue
        use = node_use[nid]
        t = tagged_nodes.get(nid, {})
        chunk_data[key]["intersections"].append({
            "id": nid, "pos": [r2(x), r2(y_at(key, x, z)), r2(z)], "degree": len(use),
            "ways": sorted(set(use)),
            "kind": {1: "dead_end", 2: "join"}.get(len(use), "junction"),
            "signals": t.get("highway") == "traffic_signals",
            "control": t.get("highway") if t.get("highway") in ("stop", "give_way", "mini_roundabout") else None,
        })
    for wid, kind, rec, pts, ids in graph_ways:
        start = 0
        for j in range(1, len(ids)):
            if ids[j] in junction or j == len(ids) - 1:
                a, b = ids[start], ids[j]
                if a and b:
                    key = chunk_of(*pts[start])
                    if in_zone(key):
                        seg = pts[start:j + 1]
                        chunk_data[key]["edges"].append({
                            "way": wid, "from": a, "to": b, "kind": kind, "class": rec["class"],
                            "length_m": r2(np.hypot(np.diff(seg[:, 0]), np.diff(seg[:, 1])).sum()),
                            "oneway": rec["oneway"], "car_passable": rec["car_passable"],
                            "maxspeed_kmh": rec["maxspeed_kmh"]})
                start = j

    # ---- point features ------------------------------------------------------
    for n in data["nodes"]:
        x, z = zone.lonlat_to_world(n["lon"], n["lat"])
        key = chunk_of(float(x), float(z))
        if not in_zone(key):
            continue
        t = n["tags"]
        kind = t.get("barrier") or t.get("highway")
        chunk_data[key]["points"].append({"id": n["id"], "kind": kind, "pos": [r2(x), r2(y_at(key, x, z)), r2(z)],
                                          **({"crossing": t["crossing"]} if "crossing" in t else {})})

    # ---- buildings and land-use areas ---------------------------------------
    zone_box = box(zone.x0, zone.z0, zone.x1, zone.z1)
    for area in data["areas"]:
        tags = area["tags"]
        polys = []
        for outer, inners in area["polygons"]:
            ox, oz = zone.lonlat_to_world(np.array([c[0] for c in outer]), np.array([c[1] for c in outer]))
            holes = []
            for inner in inners:
                if len(inner) >= 4:
                    ix, iz = zone.lonlat_to_world(np.array([c[0] for c in inner]), np.array([c[1] for c in inner]))
                    holes.append(np.column_stack([ix, iz]))
            try:
                poly = Polygon(np.column_stack([ox, oz]), holes)
            except (ValueError, shapely.errors.GEOSException):
                continue
            if not poly.is_valid:
                poly = poly.buffer(0)
            if poly.is_empty or poly.area < 1.0:
                continue
            polys.extend(shapely.normalize(p) for p in getattr(poly, "geoms", [poly]) if p.geom_type == "Polygon")
        if not polys:
            continue
        if "building" in tags and tags["building"] != "no":
            height, h_src = sf.building_height(tags)
            for poly in polys:
                c = poly.centroid
                key = chunk_of(c.x, c.y)
                if not in_zone(key):
                    continue
                chunk_data[key]["buildings"].append({
                    "id": area["id"], "kind": tags["building"], "name": tags.get("name"),
                    "height_m": height, "height_source": h_src,
                    "levels": sf.parse_float(tags.get("building:levels")),
                    "min_height_m": sf.parse_length_m(tags.get("min_height")),
                    "ground_y": r2(y_at(key, c.x, c.y)), "area_m2": round(poly.area, 1),
                    "footprint": [[r2(a), r2(b)] for a, b in poly.exterior.coords],
                    "holes": [[[r2(a), r2(b)] for a, b in ring.coords] for ring in poly.interiors],
                })
            continue
        cls = sf.area_class(tags)
        if cls is None:
            continue
        kind, surface = cls
        for poly in polys:
            if not poly.intersects(zone_box):
                continue
            minx, minz, maxx, maxz = poly.bounds
            for cx in range(int(math.floor((minx + half) / size)), int(math.floor((maxx + half) / size)) + 1):
                for cz in range(int(math.floor((minz + half) / size)), int(math.floor((maxz + half) / size)) + 1):
                    key = (cx, cz)
                    if not in_zone(key):
                        continue
                    x0, z0 = chunk_origin(cx, cz, grid)
                    # normalize(): canonical ring start/orientation, so the output does
                    # not depend on the GEOS build that did the clipping.
                    part = shapely.normalize(poly.intersection(box(x0, z0, x0 + size, z0 + size)))
                    for g in getattr(part, "geoms", [part]):
                        if g.geom_type != "Polygon" or g.area < 4.0:
                            continue
                        chunk_data[key]["areas"].append({
                            "id": area["id"], "kind": kind, "surface": surface,
                            "surface_name": sf.SURFACES[surface] if surface < len(sf.SURFACES) else None,
                            "name": tags.get("name"), "area_m2": round(g.area, 1),
                            "ring": [[r2(a), r2(b)] for a, b in g.exterior.coords],
                            "holes": [[[r2(a), r2(b)] for a, b in ring.coords] for ring in g.interiors],
                        })


# Painter's order for the surface raster: later entries win.
AREA_DRAW_ORDER = ["grass", "park", "wood", "wetland", "pitch", "construction", "rock", "beach",
                   "parking", "skatepark", "pier", "water"]


def write_surface_map(key, cd: dict, zone: Zone | None, grid: dict, out_dir: Path) -> str:
    n = grid["surface_map_px"]
    x0, z0 = chunk_origin(*key, grid)
    k = n / grid["chunk_size_m"]
    img = Image.new("L", (n, n), zone.default_surface if zone else sf.SURFACE_NONE)
    draw = ImageDraw.Draw(img)
    to_px = lambda ring: [((x - x0) * k, (z - z0) * k) for x, z in ring]  # noqa: E731
    for kind in AREA_DRAW_ORDER:
        for a in cd["areas"]:
            if a["kind"] == kind and len(a["ring"]) >= 3:
                draw.polygon(to_px(a["ring"]), fill=a["surface"])
                for hole in a["holes"]:
                    if len(hole) >= 3:
                        draw.polygon(to_px(hole), fill=zone.default_surface if zone else sf.SURFACE_NONE)
    for group in ("paths", "roads"):
        for r in cd[group]:
            if r["tunnel"]:
                continue
            w = max(1, int(round(r["width_m"] * k)))
            draw.line([((p[0] - x0) * k, (p[2] - z0) * k) for p in r["points"]], fill=r["surface"], width=w)
    d = out_dir / "surface"
    d.mkdir(parents=True, exist_ok=True)
    (d / ".gdignore").write_text("", encoding="utf-8")
    name = f"s_{key[0]:02d}_{key[1]:02d}.png"
    img.save(d / name, optimize=True)
    return f"surface/{name}"


# ---------------------------------------------------------------------- main --
def parse_chunks(spec: str | None, n: int) -> list[tuple[int, int]]:
    if not spec:
        return [(cx, cz) for cz in range(n) for cx in range(n)]
    parts = [int(v) for v in spec.split(",")]
    if len(parts) == 2:
        parts += parts
    if len(parts) != 4:
        raise ValueError("--chunks wants cx0,cz0,cx1,cz1 (inclusive) or cx,cz")
    cx0, cz0, cx1, cz1 = parts
    if not (0 <= cx0 <= cx1 < n and 0 <= cz0 <= cz1 < n):
        raise ValueError(f"--chunks out of range 0..{n - 1}")
    return [(cx, cz) for cz in range(cz0, cz1 + 1) for cx in range(cx0, cx1 + 1)]


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    ap.add_argument("--zones", type=Path, default=ZONES_FILE)
    ap.add_argument("--preset", help="preset in map_zones.json (default: its default_preset)")
    ap.add_argument("--chunks", help="cx0,cz0,cx1,cz1 inclusive (default: all 256)")
    ap.add_argument("--dem-dir", type=Path, help="GeoTIFF DEMs from ELVIS (default: <cache>/dem/elvis)")
    ap.add_argument("--no-fallback-dem", action="store_true", help="fail instead of using Copernicus GLO-30")
    ap.add_argument("--dem-ground-filter", type=float, default=90.0, metavar="METRES",
                    help="radius of the bare-earth filter applied to the fallback surface model only "
                         "(default 90; 0 = keep roofs and canopy)")
    ap.add_argument("--skip-dem", action="store_true", help="flat terrain, no elevation download")
    ap.add_argument("--skip-osm", action="store_true", help="height tiles only")
    ap.add_argument("--osm-source", choices=["overpass", "geofabrik", "file"], default="overpass")
    ap.add_argument("--osm-file", type=Path, help=".osm.pbf / .osm / Overpass .json for --osm-source file")
    ap.add_argument("--yes", action="store_true", help="confirm the ~1 GB Geofabrik download")
    ap.add_argument("--r16", action="store_true", help="also write 512x512 .r16 tiles for Terrain3D")
    ap.add_argument("--list-zones", action="store_true")
    a = ap.parse_args(argv)
    t_start = time.monotonic()

    cfg = common.load_json(a.zones)
    grid = cfg["grid"]
    crs = pyproj.CRS.from_user_input(cfg["crs"])
    preset_name = a.preset or cfg["default_preset"]
    if preset_name not in cfg["presets"]:
        print(f"error: no preset '{preset_name}' (have: {', '.join(cfg['presets'])})", file=sys.stderr)
        return 2
    zones = [Zone(z, grid, crs) for z in cfg["presets"][preset_name]["zones"]]
    try:
        chunks = parse_chunks(a.chunks, grid["chunks"])
    except ValueError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    zone_of = {}
    for key in chunks:
        for z in zones:
            if z.contains_chunk(*key):
                zone_of[key] = z
                break
    log(f"preset '{preset_name}': {len(zones)} zone(s), {len(chunks)} chunk(s) requested, "
        f"{len(zone_of)} on land zones; CRS {crs.to_string()} ({crs.name})")
    if a.list_zones or a.dry_run:
        for z in zones:
            w, s, e, n = z.lonlat_bounds(z.x0, z.z0, z.x1, z.z1, 0.0)
            log(f"  zone {z.key} {z.name}: chunks cx {z.cx0}..{z.cx0 + z.w - 1}, cz {z.cz0}..{z.cz0 + z.h - 1}; "
                f"scale {z.scale}; real-world bbox W {w:.5f} S {s:.5f} E {e:.5f} N {n:.5f}")
        if a.list_zones:
            return 0

    # Real-world bbox per zone for the chunks that were asked for.
    zone_bbox = {}
    size = grid["chunk_size_m"]
    for z in zones:
        keys = [k for k, zz in zone_of.items() if zz is z]
        if not keys:
            continue
        xs = [chunk_origin(*k, grid)[0] for k in keys]
        zs = [chunk_origin(*k, grid)[1] for k in keys]
        zone_bbox[z.key] = z.lonlat_bounds(min(xs), min(zs), max(xs) + size, max(zs) + size)

    out_dir = a.dest.resolve() / "map_data"
    timing = {}
    try:
        # ---- elevation -------------------------------------------------------
        t0 = time.monotonic()
        rasters, dem_note = [], "flat (--skip-dem)"
        if not a.skip_dem:
            dem_dir = a.dem_dir or (a.cache / "dem" / "elvis")
            user = dem.find_user_dems(dem_dir)
            log(f"elevation: {len(user)} user GeoTIFF(s) in {dem_dir}; raster backend: {dem.backend_name()}")
            rasters = list(user)
            if a.no_fallback_dem:
                if not user:
                    raise FetchError(f"no GeoTIFFs in {dem_dir} and --no-fallback-dem given "
                                     "(see docs/ASSETS.md for the ELVIS checklist)")
            else:
                if not user:
                    warn("no ELVIS LiDAR GeoTIFFs found: using the LOW-RESOLUTION fallback DEM "
                         "(Copernicus GLO-30, 30 m surface model). See docs/ASSETS.md.")
                for bb in zone_bbox.values():
                    for r in dem.fetch_glo30(bb, a.cache, a.dry_run):
                        if all(r.path != q.path for q in rasters):
                            rasters.append(r)
            dem_note = ", ".join(sorted({("ELVIS/user GeoTIFF" if r.label.startswith("user:") else r.label)
                                         for r in rasters})) or "none"
        if a.dry_run:
            for key, bb in zone_bbox.items():
                log(f"zone {key}: OSM via {a.osm_source}, bbox W {bb[0]:.5f} S {bb[1]:.5f} E {bb[2]:.5f} N {bb[3]:.5f}")
                if not a.skip_osm:
                    osm.load(a.osm_source, bb, a.cache, osm_file=a.osm_file, dry_run=True, assume_yes=a.yes)
            log(f"dry run: would write {len(chunks)} height tile(s) and chunk JSON file(s) to {out_dir}")
            return 0
        heights, tiles = build_heights(chunks, zone_of, grid, rasters, crs, out_dir, a.r16,
                                       ground_filter_m=a.dem_ground_filter)
        timing["elevation_s"] = round(time.monotonic() - t0, 2)

        # ---- OSM -------------------------------------------------------------
        t0 = time.monotonic()
        chunk_data = {k: {"roads": [], "paths": [], "intersections": [], "edges": [], "buildings": [],
                          "areas": [], "coastlines": [], "points": []} for k in chunks}
        wanted = set(chunks)
        osm_counts = {}
        if not a.skip_osm:
            for z in zones:
                if z.key not in zone_bbox:
                    continue
                log(f"zone {z.key} {z.name}: OSM via {a.osm_source}")
                data = osm.load(a.osm_source, zone_bbox[z.key], a.cache, osm_file=a.osm_file, assume_yes=a.yes)
                osm_counts[z.key] = {k: len(v) for k, v in data.items()}
                log(f"    parsed {len(data['ways'])} ways, {len(data['areas'])} areas, {len(data['nodes'])} tagged nodes")
                process_osm(data, z, wanted, grid, heights, chunk_data)
        timing["osm_s"] = round(time.monotonic() - t0, 2)
    except (FetchError, RuntimeError, OSError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1

    # ---- write ---------------------------------------------------------------
    t0 = time.monotonic()
    px = grid["tile_px"]
    common.save_json(out_dir / "heightmaps" / "tiles.json", {
        "schema": 1, "format": "PNG 16-bit greyscale, (tile_px + 1)^2 samples, last row/column shared with the neighbour",
        "r16_format": "little-endian uint16, tile_px^2 samples, row 0 = north (min z), no header" if a.r16 else None,
        "crs": crs.to_string(), "crs_name": crs.name, "preset": preset_name,
        "tile_px": px, "samples_per_side": px + 1, "metres_per_pixel": size / px, "chunk_size_m": size,
        "height_min_m": grid["height_min_m"], "height_max_m": grid["height_max_m"],
        "height_formula": "metres = height_min_m + value / 65535 * (height_max_m - height_min_m)",
        "height_step_m": (grid["height_max_m"] - grid["height_min_m"]) / 65535.0,
        "world_origin_of_chunk_0_0": list(chunk_origin(0, 0, grid)),
        "axes": "+x east, +z south, +y up; image row 0 is the north edge, column 0 the west edge",
        "dem_sources": dem_note,
        "low_res_fallback": any(t["low_res_fallback"] for t in tiles),
        "dem_credit": dem.GLO30_CREDIT if any(t["low_res_fallback"] for t in tiles) else None,
        "tiles": tiles})
    chunk_dir = out_dir / "chunks"
    chunk_dir.mkdir(parents=True, exist_ok=True)
    totals = {k: 0 for k in ("roads", "paths", "intersections", "edges", "buildings", "areas", "points")}
    index_chunks, json_bytes = [], 0
    tile_of = {tuple(t["chunk"]): t for t in tiles}
    for key in chunks:
        cd = chunk_data[key]
        zone = zone_of.get(key)
        x0, z0 = chunk_origin(*key, grid)
        for lst in cd.values():
            lst.sort(key=lambda r: (r.get("id", 0), r.get("piece", 0), r.get("from", 0), r.get("to", 0),
                                    r.get("area_m2", 0)))
        smap = write_surface_map(key, cd, zone, grid, out_dir)
        t = tile_of[key]
        stats = {k: len(cd[k]) for k in totals}
        stats["road_km"] = round(sum(r["length_m"] for r in cd["roads"]) / 1000, 2)
        stats["path_km"] = round(sum(r["length_m"] for r in cd["paths"]) / 1000, 2)
        doc = {"schema": 1, "chunk": list(key), "origin": [x0, z0], "size_m": size,
               "zone": zone.key if zone else None, "crs": crs.to_string(), "driving_side": sf.DRIVING_SIDE,
               "axes": "+x east, +z south, +y up (global game metres)",
               "height": {"tile": f"heightmaps/{t['file']}", "min_m": t["min_m"], "max_m": t["max_m"],
                          "low_res_fallback": t["low_res_fallback"]},
               "surface_map": smap, "surface_enum": sf.SURFACES, "attribution": OSM_CREDIT,
               "stats": stats, **cd}
        path = chunk_dir / f"chunk_{key[0]:02d}_{key[1]:02d}.json"
        common.save_json(path, doc, compact=True)
        json_bytes += path.stat().st_size
        for k in totals:
            totals[k] += stats[k]
        index_chunks.append({"chunk": list(key), "file": f"chunks/{path.name}", "bytes": path.stat().st_size,
                             "zone": zone.key if zone else None, **stats})
    timing["write_s"] = round(time.monotonic() - t0, 2)
    timing["total_s"] = round(time.monotonic() - t_start, 2)
    hm_bytes = sum((out_dir / "heightmaps" / t["file"]).stat().st_size for t in tiles)
    common.save_json(out_dir / "index.json", {
        "schema": 1, "preset": preset_name, "crs": crs.to_string(), "grid": grid,
        "zones": [{"key": z.key, "name": z.name, "scale": z.scale,
                   "dest_chunks": [z.cx0, z.cz0, z.w, z.h], "real_bbox_wsen": zone_bbox.get(z.key)} for z in zones],
        "osm_source": None if a.skip_osm else a.osm_source, "osm_elements": osm_counts,
        "dem_sources": dem_note, "totals": totals,
        "bytes": {"chunk_json": json_bytes, "height_png": hm_bytes}, "timing": timing,
        "attribution": [OSM_CREDIT] + ([dem.GLO30_CREDIT] if any(t["low_res_fallback"] for t in tiles) else []),
        "chunks": index_chunks})
    (out_dir / "ATTRIBUTION.txt").write_text(
        OSM_CREDIT + "\nhttps://www.openstreetmap.org/copyright\n"
        + (dem.GLO30_CREDIT + "\n" if any(t["low_res_fallback"] for t in tiles) else "")
        + "Elevation from user-supplied ELVIS GeoTIFFs must be credited as their metadata requires.\n",
        encoding="utf-8")
    log(f"wrote {len(chunks)} chunk(s) to {out_dir}")
    log(f"  height tiles: {human(hm_bytes)} total ({human(hm_bytes / len(chunks))} each); source: {dem_note}")
    log(f"  chunk JSON  : {human(json_bytes)} total ({human(json_bytes / len(chunks))} each)")
    log("  totals      : " + ", ".join(f"{v} {k}" for k, v in totals.items()))
    log("  timing      : " + ", ".join(f"{k} {v}" for k, v in timing.items()))
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""Grindable rails of the Oran Park map: OSM features + height grid -> per-chunk rail data.

Used by tools/extract_oran_park_rails.py (stand-alone), tools/build_oran_park_chunks.py (as a stage) and
tools/propose_oran_park_hero_sites.py (shared loaders). Formats and rules: docs/GRIND_RAILS.md, "Pipeline".

Everything is in game metres (+x east, +z south, +y up). "Right of travel" for a direction (dx, dz) is
(-dz, dx), as in oranpark_roads.right_normals.

Outputs per chunk, under <map_data>/chunks/rails/:
    chunk_XX_YY_rails.json      the grind splines (global coordinates), always written
    chunk_XX_YY_rails.glb       visuals, chunk-local, <= 3 primitives (only when there is geometry)
    col/chunk_XX_YY_rails_col.glb   collision, positions + indices only (only when there is geometry)
    index.json                  totals, per-chunk numbers, hero spots

Deterministic: every random choice is oranpark.hash01(feature id, ...); the same inputs give byte-identical files.
"""
from __future__ import annotations

import hashlib
import json
import math
import pickle
import re
import sys
from collections import Counter
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_map_data as bmd  # noqa: E402
import common  # noqa: E402
import glb_writer  # noqa: E402
import oranpark  # noqa: E402
import oranpark_roads as roads  # noqa: E402
import surfaces as sf  # noqa: E402
from oranpark import hash01  # noqa: E402

SCHEMA = 1
VERSION = 3          # bump to invalidate finished chunks after a geometry change
GENERATED_BY = "tools/extract_oran_park_rails.py (scripts/assets/oranpark_rails.py)"
MATERIAL_TYPES = ("stainless", "painted_steel", "waxed_concrete")
KINDS = ("flat", "down", "kinked", "curved", "ledge", "guardrail")
GLB_MATERIALS = {
    # material_type: (glTF material name, base colour, roughness, metallic)
    "stainless": ("mat_rail_stainless", (0.72, 0.73, 0.75), 0.35, 1.0),
    "painted_steel": ("mat_rail_painted_steel", (0.62, 0.64, 0.66), 0.55, 0.6),
    "waxed_concrete": ("mat_rail_waxed_concrete", (0.60, 0.59, 0.56), 0.8, 0.0),
}
ID_RE = re.compile(r"^[a-z0-9_]{1,40}$")
TUBE_R = 0.03
TUBE_SIDES = 8
STAIR_LIFT = 0.02    # stair surfaces sit this far above the graded ground (the roads build draws a flat ribbon there)
BORDER_KEEP_M = 3.0  # ledges and benches stay this far inside their chunk, so they are never split

DEFAULTS = {
    "min_piece_m": 2.5,
    "max_rails_per_chunk": 150,
    "chord_tolerance_m": 0.03,
    "max_point_gap_m": 2.0,
    "hero_sites": "game/world/hero_spots/hero_sites.json",
    "hero_site_margin_m": 10.0,
    "hero_rails": "game/world/hero_spots/hero_rails.json",
    "keep_out": [
        {"id": "pump_track", "rect": [10.0, 132.5, 86.0, 172.5], "margin_m": 12.0},
        {"id": "race_circuit", "rect": [272.0, -4697.0, 812.0, -3907.0], "margin_m": 60.0},
        {"id": "mx_track", "rect": [-4196.0, 639.0, -3884.0, 996.0], "margin_m": 30.0},
    ],
    "stairs": {
        "enabled": True, "default_width_m": 2.0, "centre_rail_min_width_m": 2.4, "rail_height_m": 0.90,
        "rail_inset_m": 0.06, "max_riser_m": 0.18, "min_going_m": 0.26, "flat_drop_m": 0.3, "steep_deg": 25.0,
        "long_m": 12.0, "post_spacing_m": 1.5, "ground_sample_m": 2.0, "ground_tolerance_m": 0.08,
    },
    "guardrail": {
        "osm_guard_rails": True, "edge_offset_m": 0.6, "height_m": 0.72, "post_spacing_m": 2.0,
        "curved_min_turn_deg": 15.0, "cut_clearance_m": 0.3, "sample_m": 2.0,
    },
    "ledges": {
        "osm_benches": True, "height_m": [0.45, 0.60], "width_m": 0.5, "length_m": [4.0, 12.0],
        "path_offset_m": [1.2, 2.0], "bench_length_m": 1.8, "bench_height_m": 0.45, "bench_depth_m": 0.45,
        "spacing_m": 35.0, "bench_share": 0.4, "max_per_area": 12, "max_slope": 0.08, "max_ground_dev_m": 0.05,
        "clear_lane_m": 1.0, "clear_building_m": 1.0, "clear_driveway_m": 1.0, "clear_road_m": 1.5,
        "clear_path_m": 0.3, "clear_item_m": 3.0, "areas": ["park", "school", "plaza"],
    },
    "supplement": {
        "arterial_curve_guardrails": True, "bridge_edges": True, "park_ledges": True, "park_benches": True,
        "arterial_classes": ["primary", "trunk", "secondary"], "arterial_curve_radius_m": 250.0,
        "arterial_curve_min_length_m": 20.0, "arterial_curve_window_m": 32.0, "bridge_min_length_m": 6.0,
    },
}


def rails_config(raw: dict | None) -> dict:
    """DEFAULTS overlaid with the "rails" section of tools/oran_park.json (one level deep)."""
    out = json.loads(json.dumps(DEFAULTS))
    for k, v in (raw or {}).items():
        if k.startswith("_"):
            continue
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k].update({a: b for a, b in v.items() if not a.startswith("_")})
        else:
            out[k] = v
    return out


# ------------------------------------------------------------- small geometry --
def seg_lengths(p: np.ndarray) -> np.ndarray:
    return np.linalg.norm(p[1:] - p[:-1], axis=1)


def polyline_length(p) -> float:
    p = np.asarray(p, dtype=np.float64)
    return float(seg_lengths(p).sum()) if len(p) >= 2 else 0.0


def polyline_mid(p) -> np.ndarray:
    """Point at half the arc length."""
    p = np.asarray(p, dtype=np.float64)
    d = seg_lengths(p)
    s = np.concatenate([[0.0], np.cumsum(d)])
    h = s[-1] / 2.0
    i = int(min(np.searchsorted(s, h, side="right") - 1, len(d) - 1))
    t = (h - s[i]) / d[i] if d[i] > 1e-12 else 0.0
    return p[i] + (p[i + 1] - p[i]) * t


def at_arc(p: np.ndarray, s: np.ndarray, q) -> np.ndarray:
    """Points of polyline p (arc lengths s) at arc positions q."""
    return np.column_stack([np.interp(q, s, p[:, k]) for k in range(p.shape[1])])


def dp_mask(p: np.ndarray, tol: float) -> np.ndarray:
    """Douglas-Peucker keep mask (any dimension)."""
    n = len(p)
    keep = np.zeros(n, dtype=bool)
    keep[[0, n - 1]] = True
    stack = [(0, n - 1)]
    while stack:
        a, b = stack.pop()
        if b <= a + 1:
            continue
        ab = p[b] - p[a]
        den = float(ab @ ab)
        q = p[a + 1:b] - p[a]
        if den < 1e-18:
            d = np.linalg.norm(q, axis=1)
        else:
            t = np.clip((q @ ab) / den, 0.0, 1.0)
            d = np.linalg.norm(q - t[:, None] * ab, axis=1)
        k = int(np.argmax(d))
        if d[k] > tol:
            m = a + 1 + k
            keep[m] = True
            stack += [(a, m), (m, b)]
    return keep


def simplify(p: np.ndarray, tol: float, max_gap: float | None = None, dims: int = 3) -> np.ndarray:
    """Rows of p that keep the polyline of the first `dims` columns within tol; optional largest gap."""
    keep = dp_mask(p[:, :dims], tol)
    if max_gap is not None:
        last = 0
        for j in range(1, len(p)):
            if keep[j]:
                last = j
            elif np.linalg.norm(p[j + 1, :dims] - p[last, :dims]) > max_gap:
                keep[j] = True
                last = j
    return p[keep]


def turn_deg(p2: np.ndarray) -> tuple[float, float]:
    """(|net heading change|, sum of |heading changes|) of an x/z polyline, degrees."""
    d = p2[1:] - p2[:-1]
    d = d[np.hypot(d[:, 0], d[:, 1]) > 1e-6]
    if len(d) < 2:
        return 0.0, 0.0
    h = np.arctan2(d[:, 1], d[:, 0])
    dh = (h[1:] - h[:-1] + np.pi) % (2 * np.pi) - np.pi
    return abs(float(np.degrees(dh.sum()))), float(np.degrees(np.abs(dh).sum()))


def rect_poly(a, b, into, depth: float, back: float = 0.0):
    """Rectangle from the edge a-b (x/z) reaching `depth` along the unit vector `into` (and `back` behind it)."""
    from shapely.geometry import Polygon
    a, b, n = np.asarray(a, float), np.asarray(b, float), np.asarray(into, float)
    return Polygon([a - n * back, b - n * back, b + n * depth, a + n * depth])


def rotated_rect(cx: float, cz: float, yaw_deg: float, w: float, d: float) -> np.ndarray:
    """Corners (x, z) of a w x d rectangle; yaw about +Y as Godot's Basis(Vector3.UP, yaw): local +X -> (cos, -sin)."""
    c, s = math.cos(math.radians(yaw_deg)), math.sin(math.radians(yaw_deg))
    ux, uz = np.array([c, -s]), np.array([s, c])
    o = np.array([cx, cz])
    return np.array([o + ux * (sx * w / 2) + uz * (sz * d / 2) for sx, sz in ((-1, -1), (1, -1), (1, 1), (-1, 1))])


def left_of(a, b) -> np.ndarray:
    """Unit x/z vector pointing LEFT of the direction a -> b seen from above (the body side of a ledge)."""
    d = np.asarray(b, float)[[0, -1]] - np.asarray(a, float)[[0, -1]] if len(a) == 3 else np.asarray(b, float) - np.asarray(a, float)
    d = d / max(float(np.hypot(*d)), 1e-9)
    return np.array([d[1], -d[0]])


# ------------------------------------------------------------------- world --
def make_way(wid: int, hw: str, pts, width: float | None = None, kind: str | None = None, bridge: bool = False,
             tunnel: bool = False, tags: dict | None = None) -> dict:
    """A way record in the shape oranpark_roads.collect_ways produces (for tests and synthetic worlds)."""
    kind = kind or ("road" if hw in sf.ROAD_CLASSES else "path")
    t = {"highway": hw}
    t.update(tags or {})
    if width is None:
        width = 7.0 if kind == "road" else sf.PATH_WIDTH.get(hw, 1.5)
    return {"id": wid, "kind": kind, "hw": hw, "tags": t, "pts": np.asarray(pts, dtype=np.float64),
            "ids": list(range(len(pts))), "width": float(width), "kerbed": False, "sidewalk": (False, False),
            "roundabout": False, "paved": True, "rec": {"bridge": bridge, "tunnel": tunnel, "steps": hw == "steps"}}


class FlatHeight:
    """Stand-in for oranpark.HeightGrid: y = f(x, z)."""

    def __init__(self, fn=None, y: float = 0.0):
        self.fn = fn or (lambda x, z: np.full(np.shape(x), y, dtype=np.float64))

    def sample(self, x, z):
        return np.asarray(self.fn(np.asarray(x, dtype=np.float64), np.asarray(z, dtype=np.float64)), dtype=np.float64)


class World:
    """Everything the generators read, with spatial indexes. Built from the real data by load_world().

    ways: records as oranpark_roads.collect_ways (make_way for synthetic ones); areas: {"id", "type", "poly"};
    avoid / water / buildings: shapely polygons in (x, z); lanes: (N, 2) arrays of x, z; benches: {"id", "x", "z"};
    guard_rails: {"id", "pts" (N, 2)}; hero_sites: the "sites" of hero_sites.json."""

    def __init__(self, rc: dict | None = None, *, height=None, ways=(), areas=(), avoid=(), water=(), buildings=(),
                 lanes=(), benches=(), guard_rails=(), hero_sites=(), surface=None, size: float = 1000.0,
                 half: float = 8000.0, n: int = 16, roads_cfg: dict | None = None):
        import shapely
        from shapely.geometry import LineString, Point, box
        self.rc = rails_config(rc)
        self.height = height or FlatHeight()
        self.size, self.half, self.n = float(size), float(half), int(n)
        self.roads_cfg = roads_cfg or {"kerb_width_m": 0.3, "verge_width_m": 1.2, "footpath_width_m": 1.5}
        self.ways = sorted(ways, key=lambda w: w["id"])
        self.way_lines = [LineString(w["pts"]) for w in self.ways]
        self.way_tree = shapely.STRtree(self.way_lines) if self.ways else None
        self.way_arr = np.empty(len(self.way_lines), dtype=object)
        self.way_arr[:] = self.way_lines
        self._clear = None
        self.way_width = np.array([w["width"] for w in self.ways], dtype=np.float64)
        self.way_id = np.array([w["id"] for w in self.ways], dtype=np.int64)
        self.way_tunnel = np.array([bool(w["rec"].get("tunnel")) for w in self.ways], dtype=bool)
        self.way_is_road = np.array([w["kind"] == "road" for w in self.ways], dtype=bool)
        self.way_driveway = np.array([w["hw"] == "service" and w["tags"].get("service") == "driveway"
                                      for w in self.ways], dtype=bool)
        self.way_sidewalk = np.array([any(w["sidewalk"]) for w in self.ways], dtype=bool)
        self.areas = sorted(areas, key=lambda a: a["id"])
        self.area_tree = shapely.STRtree([a["poly"] for a in self.areas]) if self.areas else None
        self.avoid = list(avoid)
        self.avoid_tree = shapely.STRtree(self.avoid) if self.avoid else None
        self.water = list(water)
        self.water_tree = shapely.STRtree(self.water) if self.water else None
        self.buildings = list(buildings)
        self.bld_tree = shapely.STRtree(self.buildings) if self.buildings else None
        self.lanes = [LineString(np.asarray(p)[:, :2]) for p in lanes if len(p) >= 2]
        self.lane_tree = shapely.STRtree(self.lanes) if self.lanes else None
        self.benches = sorted(benches, key=lambda b: b["id"])
        self.bench_pts = [Point(b["x"], b["z"]) for b in self.benches]
        self.bench_tree = shapely.STRtree(self.bench_pts) if self.benches else None
        self.guard_rails = sorted(guard_rails, key=lambda g: g["id"])
        self.guard_lines = [LineString(g["pts"]) for g in self.guard_rails]
        self.guard_tree = shapely.STRtree(self.guard_lines) if self.guard_rails else None
        self.hero_sites = list(hero_sites)
        self.surface = surface
        # Keep-out boxes, already grown: venue pads by their blend margin, hero-site pads by the site margin.
        self.keep_out = []
        for k in self.rc["keep_out"]:
            x0, z0, x1, z1 = k["rect"]
            m = float(k.get("margin_m", 0.0))
            self.keep_out.append((k["id"], box(x0 - m, z0 - m, x1 + m, z1 + m)))
        m = float(self.rc["hero_site_margin_m"])
        for s in self.hero_sites:
            x0, z0, x1, z1 = s["aabb"]
            self.keep_out.append((s["id"], box(x0 - m, z0 - m, x1 + m, z1 + m)))
        self.keep_tree = shapely.STRtree([b for _, b in self.keep_out]) if self.keep_out else None

    # -- chunks --
    def chunk_origin(self, cx: int, cz: int) -> tuple[float, float]:
        return cx * self.size - self.half, cz * self.size - self.half

    def chunk_of(self, x: float, z: float) -> tuple[int, int]:
        return int(math.floor((x + self.half) / self.size)), int(math.floor((z + self.half) / self.size))

    def chunk_box(self, key, grow: float = 0.0):
        from shapely.geometry import box
        x0, z0 = self.chunk_origin(*key)
        return box(x0 - grow, z0 - grow, x0 + self.size + grow, z0 + self.size + grow)

    def y(self, p2: np.ndarray) -> np.ndarray:
        p2 = np.asarray(p2, dtype=np.float64).reshape(-1, 2)
        return np.asarray(self.height.sample(p2[:, 0], p2[:, 1]), dtype=np.float64)

    # -- queries --
    def in_keep_out(self, geom) -> bool:
        return self.keep_tree is not None and len(self.keep_tree.query(geom, predicate="intersects")) > 0

    def is_water(self, geom) -> bool:
        if self.water_tree is not None and len(self.water_tree.query(geom, predicate="intersects")):
            return True
        if self.surface is not None:
            c = np.array(geom.exterior.coords if hasattr(geom, "exterior") else geom.coords)
            c = np.vstack([c, c.mean(axis=0)])
            step = 2 * self.half / self.surface.shape[0]
            i = np.clip(((c[:, 0] + self.half) / step).astype(int), 0, self.surface.shape[1] - 1)
            j = np.clip(((c[:, 1] + self.half) / step).astype(int), 0, self.surface.shape[0] - 1)
            if (np.asarray(self.surface[j, i]) == 255).any():
                return True
        return False

    def way_clearance(self, own_id: int | None = None) -> np.ndarray:
        """Per way: how far a ledge or bench has to stay from its centre-line."""
        if self._clear is not None:
            return self._clear
        lc, rcf = self.rc["ledges"], self.roads_cfg
        side = np.where(self.way_sidewalk, rcf["kerb_width_m"] + rcf["verge_width_m"] + rcf["footpath_width_m"] + 0.3,
                        lc["clear_road_m"])
        c = np.where(self.way_is_road, self.way_width / 2 + side, self.way_width / 2 + lc["clear_path_m"])
        self._clear = np.where(self.way_driveway, self.way_width / 2 + lc["clear_driveway_m"], c)
        return self._clear

    def item_blocked(self, body, own_way: int | None = None) -> str | None:
        """Why a ledge / bench body (shapely polygon, x/z) may not be placed, or None when it is clear."""
        import shapely
        lc = self.rc["ledges"]
        if self.in_keep_out(body):
            return "pad"
        if self.bld_tree is not None and len(self.bld_tree.query(body, predicate="dwithin", distance=lc["clear_building_m"])):
            return "building"
        if self.lane_tree is not None and len(self.lane_tree.query(body, predicate="dwithin", distance=lc["clear_lane_m"])):
            return "lane"
        if self.way_tree is not None:
            idx = self.way_tree.query(body, predicate="dwithin", distance=14.0)
            if len(idx):
                clear = self.way_clearance()[idx]
                d = shapely.distance(body, self.way_arr[idx])
                hit = (d < clear) & ~self.way_tunnel[idx] & (self.way_id[idx] != (own_way if own_way is not None else -1))
                if hit.any():
                    k = idx[hit]
                    return "driveway" if self.way_driveway[k].any() else ("road" if self.way_is_road[k].any() else "path")
        if self.is_water(body):
            return "water"
        if self.avoid_tree is not None and len(self.avoid_tree.query(body, predicate="intersects")):
            return "avoid"
        return None

    def cut_mask(self, p2: np.ndarray, own_id: int | None) -> np.ndarray:
        """True where a guardrail sample must be removed: inside another way, a building or a keep-out box."""
        import shapely
        gc = self.rc["guardrail"]
        pts = shapely.points(p2)
        bad = np.zeros(len(p2), dtype=bool)
        if self.way_tree is not None:
            qi, ti = self.way_tree.query(pts, predicate="dwithin", distance=14.0)
            if len(qi):
                d = shapely.distance(pts[qi], self.way_arr[ti])
                hit = (d < self.way_width[ti] / 2 + gc["cut_clearance_m"]) & ~self.way_tunnel[ti] \
                    & (self.way_id[ti] != (own_id if own_id is not None else -1))
                bad[qi[hit]] = True
        if self.bld_tree is not None:
            qi, _ = self.bld_tree.query(pts, predicate="dwithin", distance=0.5)
            bad[qi] = True
        if self.keep_tree is not None:
            qi, _ = self.keep_tree.query(pts, predicate="intersects")
            bad[qi] = True
        return bad


def load_extras(cfg: oranpark.Config) -> dict:
    """What the parsed OSM cache does not keep: bench nodes, plazas, guard-rail ways, place nodes. Cached."""
    clip = cfg.p(cfg.raw["osm"]["clip"])
    cache = cfg.work_dir / "rails_osm_extras.pkl"
    if cache.is_file() and clip.is_file() and cache.stat().st_mtime > clip.stat().st_mtime:
        with open(cache, "rb") as f:
            out = pickle.load(f)
        if out.get("version") == 2:
            return out
    import osmium
    out = {"version": 2, "benches": [], "plazas": [], "guard_rails": [], "places": [], "squares": 0,
           "pedestrian_areas": 0}

    def xz(nodes):
        ll = np.array([(nd.location.lon, nd.location.lat) for nd in nodes if nd.location.valid()], dtype=np.float64)
        if len(ll) < 2:
            return None
        x, z = cfg.lonlat_to_game(ll[:, 0], ll[:, 1])
        return np.column_stack([x, z])

    for o in osmium.FileProcessor(str(clip), osmium.osm.NODE | osmium.osm.WAY).with_locations():
        t = o.tags
        if o.is_node():
            if t.get("amenity") == "bench":
                x, z = cfg.lonlat_to_game(o.location.lon, o.location.lat)
                out["benches"].append({"id": int(o.id), "x": float(x), "z": float(z), "direction": t.get("direction")})
            elif "place" in t and t.get("name"):
                x, z = cfg.lonlat_to_game(o.location.lon, o.location.lat)
                out["places"].append({"place": t["place"], "name": t["name"], "x": float(x), "z": float(z)})
        else:
            sq = t.get("place") == "square"
            ped = t.get("highway") == "pedestrian" and t.get("area") == "yes"
            if sq or ped:
                p = xz(o.nodes)
                if p is not None and len(p) >= 4 and np.allclose(p[0], p[-1]):
                    out["plazas"].append({"id": f"w{o.id}", "name": t.get("name"), "pts": p})
                    out["squares" if sq else "pedestrian_areas"] += 1
            if t.get("barrier") == "guard_rail" and "highway" not in t:
                p = xz(o.nodes)
                if p is not None:
                    out["guard_rails"].append({"id": int(o.id), "pts": p})
    with open(cache, "wb") as f:
        pickle.dump(out, f, protocol=pickle.HIGHEST_PROTOCOL)
    return out


def area_polygons(cfg: oranpark.Config, data: dict, want) -> list[dict]:
    """Polygons of data["areas"] whose tags satisfy want(tags) -> type or None. [{"id", "type", "name", "poly"}]"""
    import shapely
    from shapely.geometry import Polygon
    out = []
    lim = cfg.half + 50.0
    for area in data["areas"]:
        typ = want(area["tags"])
        if not typ:
            continue
        for k, (outer, inners) in enumerate(area["polygons"]):
            a = np.asarray(outer, dtype=np.float64)
            if len(a) < 4:
                continue
            x, z = cfg.lonlat_to_game(a[:, 0], a[:, 1])
            if x.min() > lim or x.max() < -lim or z.min() > lim or z.max() < -lim:
                continue
            holes = []
            for inner in inners:
                if len(inner) >= 4:
                    b = np.asarray(inner, dtype=np.float64)
                    holes.append(np.column_stack(cfg.lonlat_to_game(b[:, 0], b[:, 1])))
            try:
                poly = Polygon(np.column_stack([x, z]), holes)
            except (ValueError, shapely.errors.GEOSException):
                continue
            if not poly.is_valid:
                poly = poly.buffer(0)
            for g in getattr(poly, "geoms", [poly]):
                if g.geom_type == "Polygon" and g.area > 4.0:
                    aid = f"{'r' if area.get('relation') else 'w'}{area['id']}" + (f"p{k}" if k else "")
                    out.append({"id": aid, "type": typ, "name": area["tags"].get("name"), "poly": g})
    return out


def _area_type(tags: dict) -> str | None:
    if tags.get("leisure") == "park":
        return "park"
    if tags.get("amenity") == "school":
        return "school"
    return None


def _avoid_type(tags: dict) -> str | None:
    if tags.get("leisure") in ("pitch", "swimming_pool", "playground", "track", "golf_course") \
            or tags.get("amenity") in ("parking", "parking_space") or tags.get("natural") == "wetland":
        return "avoid"
    return None


def _water_type(tags: dict) -> str | None:
    if tags.get("natural") == "water" or "water" in tags or tags.get("landuse") in ("basin", "reservoir") \
            or tags.get("waterway") in ("riverbank", "dock"):
        return "water"
    return None


def load_lanes(cfg: oranpark.Config) -> list[np.ndarray]:
    """Lane centre-line polylines (N, 3) of road_graph.json (every lane kind, footpaths included)."""
    doc = common.load_json(cfg.map_dir / "road_graph.json")
    e = doc["edges"]
    xyz = np.asarray(e["poly_xyz"], dtype=np.float64).reshape(-1, 3)
    off = e["poly_offset"]
    return [xyz[off[i]:off[i + 1]][:, [0, 2]] for i in range(e["count"]) if off[i + 1] - off[i] >= 2]


def load_hero_sites(cfg: oranpark.Config, rc: dict) -> list[dict]:
    p = cfg.p(rc["hero_sites"])
    if not p.is_file():
        return []
    return list(common.load_json(p).get("sites", []))


def load_world(cfg: oranpark.Config, *, quiet: bool = False) -> World:
    import oranpark_buildings as bld
    rc = rails_config(cfg.raw.get("rails"))
    data = oranpark.load_osm(cfg, quiet=quiet)
    extras = load_extras(cfg)
    ways = roads.collect_ways(cfg, data)
    areas = area_polygons(cfg, data, _area_type)
    from shapely.geometry import Polygon
    for p in extras["plazas"]:
        poly = Polygon(p["pts"])
        if not poly.is_valid:
            poly = poly.buffer(0)
        if poly.geom_type == "Polygon" and poly.area > 20.0:
            areas.append({"id": p["id"], "type": "plaza", "name": p["name"], "poly": poly})
    areas = [a for a in areas if a["type"] in rc["ledges"]["areas"]]
    world = World(
        cfg.raw.get("rails"), height=oranpark.HeightGrid.load(cfg, "conformed"), ways=ways, areas=areas,
        avoid=[a["poly"] for a in area_polygons(cfg, data, _avoid_type)],
        water=[a["poly"] for a in area_polygons(cfg, data, _water_type)],
        buildings=[b["poly"] for b in bld.load_footprints(cfg, data)], lanes=load_lanes(cfg),
        benches=extras["benches"], guard_rails=extras["guard_rails"], hero_sites=load_hero_sites(cfg, rc),
        surface=np.load(cfg.work_dir / "surface.npy", mmap_mode="r") if (cfg.work_dir / "surface.npy").is_file() else None,
        size=cfg.size, half=cfg.half, n=cfg.n, roads_cfg=cfg.raw["roads"])
    world.extras = extras
    return world


def osm_counts(world: World) -> dict:
    """What OpenStreetMap really has inside the square (for the report)."""
    h = world.half

    def inside(p):
        p = np.asarray(p)
        return bool(((np.abs(p[:, 0]) <= h) & (np.abs(p[:, 1]) <= h)).any())

    ways = [w for w in world.ways if inside(w["pts"])]
    bridges = [w for w in ways if w["rec"].get("bridge")]
    art = set(world.rc["supplement"]["arterial_classes"])
    c = {
        "steps_ways": sum(1 for w in ways if w["hw"] == "steps"),
        "guard_rail_ways": sum(1 for g in world.guard_rails if inside(g["pts"])),
        "guard_rail_m": round(sum(polyline_length(g["pts"]) for g in world.guard_rails if inside(g["pts"])), 1),
        "bridge_ways": len(bridges),
        "bridge_road_ways": sum(1 for w in bridges if w["kind"] == "road"),
        "bridge_path_ways": sum(1 for w in bridges if w["kind"] == "path"),
        "bridge_road_m": round(sum(polyline_length(w["pts"]) for w in bridges if w["kind"] == "road"), 1),
        "arterial_ways": sum(1 for w in ways if w["hw"] in art),
        "arterial_km": round(sum(polyline_length(w["pts"]) for w in ways if w["hw"] in art) / 1000.0, 1),
        "parks": sum(1 for a in world.areas if a["type"] == "park" and inside(np.array(a["poly"].exterior.coords))),
        "schools": sum(1 for a in world.areas if a["type"] == "school" and inside(np.array(a["poly"].exterior.coords))),
        "plazas_pedestrian_area": sum(1 for a in world.areas if a["type"] == "plaza" and inside(np.array(a["poly"].exterior.coords))),
        "plazas_place_square": int(getattr(world, "extras", {}).get("squares", 0)),
        "bench_nodes": sum(1 for b in world.benches if abs(b["x"]) <= h and abs(b["z"]) <= h),
        "footpath_ways": sum(1 for w in ways if _is_footpath(w)),
        "driveway_ways": sum(1 for w in ways if w["hw"] == "service" and w["tags"].get("service") == "driveway"),
    }
    return c


def _is_footpath(w: dict) -> bool:
    return w["kind"] == "path" and w["hw"] in ("footway", "path", "cycleway", "pedestrian") \
        and not w["rec"].get("bridge") and not w["rec"].get("tunnel") and w["tags"].get("indoor") != "yes"


# ------------------------------------------------------------- generators --
def _rail(rid: str, src: str, gen: str, style: str, material: str, pts4: np.ndarray, **meta) -> dict:
    return {"id": rid, "src": src, "gen": gen, "style": style, "material": material,
            "pts": np.asarray(pts4, dtype=np.float64), "meta": meta}


def stair_feature(world: World, w: dict, stats: Counter | None = None) -> tuple[list[dict], dict | None]:
    """highway=steps way -> (handrails ordered top -> bottom, stair body). Heights from the height grid only."""
    sc = world.rc["stairs"]
    stats = stats if stats is not None else Counter()
    t = w["tags"]
    if t.get("indoor") == "yes" or t.get("conveying") not in (None, "no") or "level" in t or w["rec"].get("tunnel"):
        stats["steps_skipped_indoor_or_escalator"] += 1
        return [], None
    pts = np.asarray(w["pts"], dtype=np.float64)
    if world.bld_tree is not None:
        from shapely.geometry import Point
        mid = polyline_mid(pts)
        if len(world.bld_tree.query(Point(mid[0], mid[1]), predicate="within")):
            stats["steps_skipped_inside_building"] += 1
            return [], None
    from shapely.geometry import LineString
    if world.in_keep_out(LineString(pts)):
        stats["steps_skipped_pad"] += 1
        return [], None
    # Heights are measured, never invented: the ends decide which way is down, and a long flight gets a vertex
    # wherever the ground leaves the straight line between its ends by more than stairs.ground_tolerance_m.
    pts, _ = roads.resample(pts, sc["ground_sample_m"])
    g = world.y(pts)
    if g[0] < g[-1]:
        pts, g = pts[::-1].copy(), g[::-1].copy()
    keep = dp_mask(np.column_stack([pts[:, 0], g, pts[:, 1]]), sc["ground_tolerance_m"])
    pts, g = pts[keep], g[keep]
    length = polyline_length(pts)
    if length < 0.6:
        stats["steps_skipped_too_short"] += 1
        return [], None
    drop = float(g[0] - g[-1])
    width = sf.parse_length_m(t.get("width")) or float(sc["default_width_m"])
    fall = float(np.abs(np.diff(g)).sum())          # every flight counts, also one that climbs over a hump
    n_total = max(1, min(int(math.ceil(fall / sc["max_riser_m"] - 1e-9)), max(1, int(length / sc["min_going_m"]))))
    rise = fall / n_total
    stats["steps_built"] += 1
    if drop < sc["flat_drop_m"]:
        stats["steps_nearly_flat"] += 1
    offs = [("l", -(width / 2 - sc["rail_inset_m"])), ("r", width / 2 - sc["rail_inset_m"])]
    if width >= sc["centre_rail_min_width_m"]:
        offs.append(("c", 0.0))
    rails = []
    for tag, off in offs:
        p2 = roads.offset_polyline(pts, off)
        rails.append(_rail(f"o_st_{w['id']}_{tag}", "osm", "stairs", "tube", "stainless",
                           np.column_stack([p2[:, 0], g + rise + sc["rail_height_m"], p2[:, 1], g - 0.05]),
                           post_spacing=sc["post_spacing_m"]))
    body = {"id": w["id"], "pts": pts, "g": g, "width": width, "rise": rise, "drop": drop, "length": length}
    return rails, body


def way_profile(world: World, w: dict, step: float) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Centre-line samples of a way and the height of its road surface there, as the road mesh has it:
    graded terrain T, or (bridges) a straight line between the ends of each chunk piece - and never below T,
    because the terrain is not carved under bridges and shows through the deck where it is higher."""
    c, s = roads.resample(np.asarray(w["pts"], dtype=np.float64), step)
    y = world.y(c)
    if w["rec"].get("bridge"):
        s0 = 0.0
        for _, piece, _ in bmd.split_polyline_by_grid(w["pts"], w["ids"], world.size, world.half):
            ln = polyline_length(piece)
            ye = world.y(piece[[0, -1]])
            m = (s >= s0 - 1e-6) & (s <= s0 + ln + 1e-6)
            y[m] = np.maximum(y[m], ye[0] + (ye[1] - ye[0]) * np.clip((s[m] - s0) / max(ln, 1e-6), 0.0, 1.0))
            s0 += ln
    return c, s, y


def _runs(mask: np.ndarray) -> list[tuple[int, int]]:
    """[first, last] index pairs of the True runs."""
    out, i, n = [], 0, len(mask)
    while i < n:
        if mask[i]:
            j = i
            while j + 1 < n and mask[j + 1]:
                j += 1
            out.append((i, j))
            i = j + 1
        else:
            i += 1
    return out


def edge_guardrails(world: World, w: dict, side: int, rid: str, src: str, gen: str, keep: np.ndarray | None = None,
                    min_len: float = 2.5) -> list[dict]:
    """W-beam along one edge of way w. side: +1 = right of the way direction, -1 = left.

    The spline is the top edge, guardrail.height_m above the road surface, offset carriageway half-width +
    guardrail.edge_offset_m from the centre-line. Samples inside other ways / buildings / pads are cut out.
    """
    gc = world.rc["guardrail"]
    c, s, y = way_profile(world, w, gc["sample_m"])
    off = side * (w["width"] / 2 + gc["edge_offset_m"])
    p2 = roads.offset_polyline(c, off)
    ok = ~world.cut_mask(p2, w["id"])
    if keep is not None:
        ok &= keep(s) if callable(keep) else keep
    ground = np.minimum(world.y(p2), y)
    ground = np.maximum(ground, y - 1.5) - 0.1
    p4 = np.column_stack([p2[:, 0], y + gc["height_m"], p2[:, 1], ground])
    out = []
    for k, (i, j) in enumerate(_runs(ok)):
        if j <= i or s[j] - s[i] < min_len:
            continue
        seg = p4[i:j + 1]
        if side > 0:
            seg = seg[::-1]            # traffic is on the RIGHT of the stored direction
        out.append(_rail(f"{rid}_{k}" if len(_runs(ok)) > 1 else rid, src, gen, "wbeam", "painted_steel", seg,
                         post_spacing=gc["post_spacing_m"]))
    return out


def curve_runs(world: World, w: dict) -> list[tuple[float, float, int]]:
    """Arc ranges of an arterial way that turn tighter than the threshold: (s0, s1, outside side)."""
    sp = world.rc["supplement"]
    step = 4.0
    c, s = roads.resample(np.asarray(w["pts"], dtype=np.float64), step)
    if s[-1] < sp["arterial_curve_min_length_m"]:
        return []
    # Heading at even arc positions, then its change over the window.
    q = np.arange(0.0, s[-1] + 1e-6, step)
    if len(q) < 4:
        return []
    p = at_arc(c, s, q)
    d = p[1:] - p[:-1]
    h = np.unwrap(np.arctan2(d[:, 1], d[:, 0]))
    k = max(1, int(round(sp["arterial_curve_window_m"] / step / 2)))
    n = len(h)
    lo, hi = np.maximum(np.arange(n) - k, 0), np.minimum(np.arange(n) + k, n - 1)
    dh = h[hi] - h[lo]
    arc = (hi - lo) * step
    radius = np.where(np.abs(dh) > 1e-6, arc / np.maximum(np.abs(dh), 1e-6), np.inf)
    tight = (radius < sp["arterial_curve_radius_m"]) & (arc >= step * k)
    out = []
    for i, j in _runs(tight):
        s0, s1 = q[i], q[j + 1]
        if s1 - s0 < sp["arterial_curve_min_length_m"]:
            continue
        turn = float(dh[i:j + 1].sum())
        # heading grows (x east, z south) = turning right; the outside of a right turn is the left edge.
        out.append((float(s0), float(s1), -1 if turn > 0 else 1))
    return out


def way_guardrails(world: World, w: dict) -> list[dict]:
    """Procedural supplement for one road way: bridge edges, outside of arterial curves."""
    sp = world.rc["supplement"]
    rec = w["rec"]
    if w["kind"] != "road" or rec.get("tunnel"):
        return []
    out = []
    if rec.get("bridge"):
        if sp["bridge_edges"] and polyline_length(w["pts"]) >= sp["bridge_min_length_m"]:
            for side, tag in ((-1, "l"), (1, "r")):
                out += edge_guardrails(world, w, side, f"p_br_{w['id']}_{tag}", "procedural", "bridge",
                                       min_len=sp["bridge_min_length_m"])
        return out
    if sp["arterial_curve_guardrails"] and w["hw"] in sp["arterial_classes"] and not w.get("roundabout"):
        for k, (s0, s1, side) in enumerate(curve_runs(world, w)):
            out += edge_guardrails(world, w, side, f"p_ac_{w['id']}_{k}", "procedural", "curve",
                                   keep=lambda s, a=s0, b=s1: (s >= a - 1e-6) & (s <= b + 1e-6),
                                   min_len=sp["arterial_curve_min_length_m"])
    return out


def osm_guard_rail(world: World, g: dict) -> list[dict]:
    """barrier=guard_rail way: the mapped line IS the rail; it faces the nearest road."""
    import shapely
    gc = world.rc["guardrail"]
    c, s = roads.resample(np.asarray(g["pts"], dtype=np.float64), gc["sample_m"])
    y = world.y(c)
    ok = ~world.cut_mask(c, None)
    p4 = np.column_stack([c[:, 0], y + gc["height_m"], c[:, 1], y - 0.1])
    # Which side is the traffic on? The nearest road centre-line decides.
    flip = False
    if world.way_tree is not None:
        mid = shapely.points(*polyline_mid(c))
        idx = world.way_tree.query(mid, predicate="dwithin", distance=30.0)
        idx = idx[world.way_is_road[idx]] if len(idx) else idx
        if len(idx):
            lines = world.way_arr[idx]
            k = int(np.argmin(shapely.distance(mid, lines)))
            near = lines[k].interpolate(lines[k].project(mid))
            d = c[-1] - c[0]
            to = np.array([near.x - mid.x, near.y - mid.y])
            flip = float(-d[1] * to[0] + d[0] * to[1]) < 0.0     # road on the left -> reverse
    out = []
    runs = _runs(ok)
    for k, (i, j) in enumerate(runs):
        if j <= i or s[j] - s[i] < world.rc["min_piece_m"]:
            continue
        seg = p4[i:j + 1]
        out.append(_rail(f"o_gr_{g['id']}_{k}" if len(runs) > 1 else f"o_gr_{g['id']}", "osm", "guard_rail", "wbeam",
                         "painted_steel", seg[::-1] if flip else seg, post_spacing=gc["post_spacing_m"]))
    return out


def make_item(world: World, kind: str, a2, b2, into, fid: str, src: str, own_way: int | None = None,
              stats: Counter | None = None, area=None) -> dict | None:
    """One ledge or bench whose grind edge runs a2 -> b2 (x/z) with its body reaching toward `into`.

    Returns the rail (point order so that the body is on the LEFT) or None when a clearance check fails.
    """
    lc = world.rc["ledges"]
    stats = stats if stats is not None else Counter()
    a2, b2, into = np.asarray(a2, float), np.asarray(b2, float), np.asarray(into, float)
    if float(left_of(a2, b2) @ into) < 0.0:
        a2, b2 = b2, a2
    nl = left_of(a2, b2)
    depth = lc["width_m"] if kind == "ledge" else lc["bench_depth_m"]
    body = rect_poly(a2, b2, nl, depth, back=0.04 if kind == "bench" else 0.0)
    # Never split: the body stays inside one chunk.
    key = world.chunk_of(*((a2 + b2) / 2))
    if not world.chunk_box(key, -BORDER_KEEP_M).contains(body):
        stats["item_rejected_chunk_border"] += 1
        return None
    if area is not None and not area.contains(body):
        stats["item_rejected_outside_area"] += 1
        return None
    why = world.item_blocked(body, own_way)
    if why:
        stats[f"item_rejected_{why}"] += 1
        return None
    length = float(np.hypot(*(b2 - a2)))
    ya, yb = world.y(np.array([a2, b2]))
    far = world.y(np.array([a2 + nl * depth, b2 + nl * depth, (a2 + b2) / 2]))
    gmin, gmax = float(min(ya, yb, far.min())), float(max(ya, yb, far.max()))
    if abs(ya - yb) / max(length, 1e-6) > lc["max_slope"] or gmax - gmin > 0.35:
        stats["item_rejected_slope"] += 1
        return None
    # The top edge is a straight line between the two ends: the ground under it may not bulge or sag.
    tt = np.linspace(0.0, 1.0, max(3, int(math.ceil(length)) + 1))
    edge = a2[None, :] + (b2 - a2)[None, :] * tt[:, None]
    if np.abs(world.y(edge) - (ya + (yb - ya) * tt)).max() > lc["max_ground_dev_m"]:
        stats["item_rejected_uneven_ground"] += 1
        return None
    if kind == "ledge":
        h = round(lc["height_m"][0] + (lc["height_m"][1] - lc["height_m"][0]) * hash01(fid, "h"), 2)
        p4 = np.array([[a2[0], ya + h, a2[1], gmin - 0.2], [b2[0], yb + h, b2[1], gmin - 0.2]])
        return _rail(fid, src, "ledge", "ledge", "waxed_concrete", p4, body=body, key=key, depth=depth)
    top = float(ya + yb) / 2 + lc["bench_height_m"]
    p4 = np.array([[a2[0], top, a2[1], gmin - 0.1], [b2[0], top, b2[1], gmin - 0.1]])
    return _rail(fid, src, "bench", "bench", "stainless", p4, body=body, key=key, depth=depth)


def _path_parts(line, poly):
    g = line.intersection(poly)
    return [p for p in getattr(g, "geoms", [g]) if p.geom_type == "LineString" and p.length >= 6.0]


def area_items(world: World, area: dict, stats: Counter | None = None) -> list[dict]:
    """Procedural ledges and benches of one park / school / plaza, parallel to its footpaths."""
    from shapely.geometry import LineString
    from shapely.ops import substring
    lc, sp = world.rc["ledges"], world.rc["supplement"]
    stats = stats if stats is not None else Counter()
    if not (sp["park_ledges"] or sp["park_benches"]):
        return []
    poly = area["poly"]
    guides = []       # (guide id, line, half width, own way id or None)
    if world.way_tree is not None:
        for i in sorted(int(k) for k in world.way_tree.query(poly, predicate="intersects")):
            w = world.ways[i]
            if _is_footpath(w):
                for k, part in enumerate(_path_parts(world.way_lines[i], poly)):
                    guides.append((f"{w['id']}.{k}", part, w["width"] / 2, w["id"]))
    if area["type"] == "plaza":
        ring = LineString(poly.exterior.coords)
        guides.append(("ring", ring, 0.0, None))
    out, bodies = [], []
    n = 0
    for gid, line, half_w, own in guides:
        L = line.length
        s = lc["spacing_m"] * (0.25 + 0.5 * hash01(area["id"], gid, "s0"))
        k = 0
        while s < L - 2.0 and len(out) < lc["max_per_area"]:
            seed = (area["id"], gid, k)
            k += 1
            step = lc["spacing_m"] * (0.7 + 0.6 * hash01(*seed, "step"))
            bench = hash01(*seed, "type") < lc["bench_share"]
            if bench and not sp["park_benches"]:
                bench = False
            if not bench and not sp["park_ledges"]:
                if not sp["park_benches"]:
                    break
                bench = True
            length = lc["bench_length_m"] if bench else round(
                (lc["length_m"][0] + (lc["length_m"][1] - lc["length_m"][0]) * hash01(*seed, "len")) * 2) / 2
            gap = lc["path_offset_m"][0] + (lc["path_offset_m"][1] - lc["path_offset_m"][0]) * hash01(*seed, "off")
            sides = [1, -1] if hash01(*seed, "side") < 0.5 else [-1, 1]
            placed = None
            while placed is None and length >= (lc["bench_length_m"] if bench else lc["length_m"][0]) - 1e-6:
                s0, s1 = s - length / 2, s + length / 2
                if s0 < 0.5 or s1 > L - 0.5:
                    break
                pa, pb = line.interpolate(s0), line.interpolate(s1)
                a2, b2 = np.array([pa.x, pa.y]), np.array([pb.x, pb.y])
                chord = LineString([a2, b2])
                sub = substring(line, s0, s1)
                if chord.length < length * 0.98 or sub.hausdorff_distance(chord) > 0.3:
                    if bench:
                        break
                    length = max(lc["length_m"][0], length - 2.0) if length > lc["length_m"][0] else 0.0
                    continue
                d = (b2 - a2) / chord.length
                mid2 = (a2 + b2) / 2                      # exactly `length` long, centred on the chord
                a2, b2 = mid2 - d * (length / 2), mid2 + d * (length / 2)
                right = np.array([-d[1], d[0]])
                for side in sides:
                    nrm = right * side
                    e_a, e_b = a2 + nrm * (half_w + gap), b2 + nrm * (half_w + gap)
                    fid = f"p_{'bn' if bench else 'lg'}_{area['id']}_{n}"
                    cand = make_item(world, "bench" if bench else "ledge", e_a, e_b, nrm, fid, "procedural",
                                     own_way=own, stats=stats, area=poly)
                    if cand is None:
                        continue
                    body = cand["meta"]["body"]
                    if any(body.distance(b) < lc["clear_item_m"] for b in bodies):
                        stats["item_rejected_other_item"] += 1
                        continue
                    if world.bench_tree is not None and len(world.bench_tree.query(
                            body, predicate="dwithin", distance=lc["clear_item_m"] + 1.0)):
                        stats["item_rejected_osm_bench"] += 1
                        continue
                    placed = cand
                    break
                break
            stats["item_candidates"] += 1
            if placed is not None:
                out.append(placed)
                bodies.append(placed["meta"]["body"])
                n += 1
            s += step
    return out


def osm_bench(world: World, b: dict, stats: Counter | None = None) -> dict | None:
    """amenity=bench node -> a bench at that spot, parallel to the nearest path (1.2 m off its edge) when there is one."""
    import shapely
    from shapely.geometry import Point
    lc = world.rc["ledges"]
    stats = stats if stats is not None else Counter()
    p = np.array([b["x"], b["z"]])
    half = lc["bench_length_m"] / 2
    fid = f"o_bn_{b['id']}"
    pt = Point(p)
    if world.way_tree is not None:
        idx = world.way_tree.query(pt, predicate="dwithin", distance=6.0)
        idx = [int(i) for i in idx if world.ways[int(i)]["kind"] == "path" or world.ways[int(i)]["hw"] in
               ("residential", "living_street", "service", "tertiary", "unclassified", "pedestrian")]
        if idx:
            lines = world.way_arr[idx]
            k = int(np.argmin(shapely.distance(pt, lines)))
            line, w = lines[k], world.ways[idx[k]]
            s = line.project(pt)
            q0, q1 = line.interpolate(max(s - half, 0.0)), line.interpolate(min(s + half, line.length))
            d = np.array([q1.x - q0.x, q1.y - q0.y])
            if np.hypot(*d) > 0.5:
                d = d / np.hypot(*d)
                near = line.interpolate(s)
                c = np.array([near.x, near.y])
                out = p - c
                right = np.array([-d[1], d[0]])
                side = 1.0 if float(out @ right) >= 0 else -1.0
                clear = world.way_clearance()[idx[k]] if w["kind"] == "road" else w["width"] / 2 + lc["path_offset_m"][0]
                dist = max(abs(float(out @ right)), clear + 0.05)
                e = c + right * side * dist
                return make_item(world, "bench", e - d * half, e + d * half, right * side, fid, "osm", stats=stats)
    ang = math.radians(float(b["direction"])) if str(b.get("direction") or "").replace(".", "").isdigit() \
        else hash01(fid, "yaw") * math.pi
    d = np.array([math.cos(ang), math.sin(ang)])
    return make_item(world, "bench", p - d * half, p + d * half, np.array([-d[1], d[0]]), fid, "osm", stats=stats)


# ---------------------------------------------------------- split / classify --
def split_at_chunks(world: World, p4: np.ndarray) -> list[tuple[tuple[int, int], np.ndarray]]:
    """Cut a polyline (rows x, y, z, ...) at chunk borders -> [(chunk, rows)] in order along the line."""
    size, half = world.size, world.half
    rows = [p4[0]]
    for i in range(1, len(p4)):
        a, b = p4[i - 1], p4[i]
        ts = []
        for axis in (0, 2):
            lo, hi = sorted((a[axis], b[axis]))
            if hi - lo < 1e-9:
                continue
            k0, k1 = math.floor((lo + half) / size) + 1, math.ceil((hi + half) / size) - 1
            for k in range(k0, k1 + 1):
                t = (k * size - half - a[axis]) / (b[axis] - a[axis])
                if 1e-9 < t < 1 - 1e-9:
                    ts.append((t, axis, k * size - half))
        for t, axis, v in sorted(set(ts)):
            q = a + (b - a) * t
            q[axis] = v                      # exactly on the border
            rows.append(q)
        rows.append(b)
    out, run, run_key = [], [rows[0]], None
    for i in range(1, len(rows)):
        mid = (rows[i - 1] + rows[i]) / 2
        key = (int(math.floor((mid[0] + half) / size)), int(math.floor((mid[2] + half) / size)))
        if run_key is not None and key != run_key:
            out.append((run_key, np.array(run)))
            run = [rows[i - 1]]
        run_key = key
        run.append(rows[i])
    if run_key is not None and len(run) >= 2:
        out.append((run_key, np.array(run)))
    return out


def classify(world: World, r: dict, p: np.ndarray) -> tuple[str, int]:
    """(kind, difficulty_tier) of a finished piece. The rule is documented in docs/GRIND_RAILS.md."""
    if r["style"] == "ledge":
        return "ledge", 1
    if r["style"] == "bench":
        return "flat", 1
    if r["style"] == "wbeam":
        net, total = turn_deg(p[:, [0, 2]])
        lim = world.rc["guardrail"]["curved_min_turn_deg"]
        return ("curved", 3) if (net >= lim or total >= 2 * lim) else ("guardrail", 2)
    sc = world.rc["stairs"]
    drop = abs(float(p[0, 1] - p[-1, 1]))
    run = polyline_length(p[:, [0, 2]])
    length = polyline_length(p[:, :3])
    kinked = len(p) > 2
    flat = drop < sc["flat_drop_m"]
    if flat and not kinked:
        return "flat", 2
    steep = math.degrees(math.atan2(drop, max(run, 1e-6))) > sc["steep_deg"]
    tier = (2 if flat else 3) + int(kinked) + int(steep) + int(length > sc["long_m"] and not flat)
    return ("kinked" if kinked else "down"), min(tier, 5)


def finish_rail(world: World, r: dict) -> list[dict]:
    """Simplify, split at chunk borders, drop short pieces, classify. -> pieces with "key"."""
    rc = world.rc
    p = r["pts"]
    if r["style"] in ("ledge", "bench"):
        key = world.chunk_of(*polyline_mid(p[:, [0, 2]]))
        kind, tier = classify(world, r, p)
        return [dict(r, key=key, kind=kind, tier=tier, pts=p)]
    if r["style"] == "wbeam":
        net, total = turn_deg(p[:, [0, 2]])
        lim = rc["guardrail"]["curved_min_turn_deg"]
        curved = net >= lim or total >= 2 * lim
        p = simplify(p, rc["chord_tolerance_m"], rc["max_point_gap_m"] if curved else None)
    else:
        p = simplify(p, rc["chord_tolerance_m"])
    parts = split_at_chunks(world, p)
    out = []
    for k, (key, q) in enumerate(parts):
        if not (0 <= key[0] < world.n and 0 <= key[1] < world.n):
            continue
        if polyline_length(q[:, :3]) < rc["min_piece_m"]:
            continue
        kind, tier = classify(world, r, q)
        out.append(dict(r, id=f"{r['id']}_{k + 1}" if len(parts) > 1 else r["id"], key=key, kind=kind, tier=tier, pts=q))
    return out


def rail_json(piece: dict) -> dict:
    pts = [[round(float(x), 2), round(float(y), 2), round(float(z), 2)] for x, y, z in piece["pts"][:, :3]]
    pts = [p for i, p in enumerate(pts) if i == 0 or p != pts[i - 1]]
    return {"rail_id": piece["id"], "material_type": piece["material"], "difficulty_tier": int(piece["tier"]),
            "kind": piece["kind"], "curve_points": pts}


# ------------------------------------------------------------------- meshes --
class RailMesh:
    """Visual triangles per material (flat arrays) and one collision soup, all chunk-local."""

    def __init__(self, origin=(0.0, 0.0)):
        self.o = np.array([origin[0], 0.0, origin[1]], dtype=np.float64)
        self.v = {m: {"p": [], "n": [], "uv": [], "c": [], "i": [], "count": 0} for m in MATERIAL_TYPES}
        self.cp, self.ci, self.ccount = [], [], 0

    @staticmethod
    def _orient(P: np.ndarray, hint) -> np.ndarray:
        """Reverse polygons (rows of K points) whose normal points against hint."""
        fn = np.cross(P[:, 1] - P[:, 0], P[:, -1] - P[:, 0])
        if hint is not None:
            flip = (fn * np.asarray(hint, dtype=np.float64).reshape(-1, 3)).sum(axis=1) < 0.0
            if flip.any():
                P = P.copy()
                P[flip] = P[flip][:, ::-1]
                return P, flip
        return P, np.zeros(len(P), dtype=bool)

    def quads(self, mat: str, P, hint=None, R=0, uv=None, normals=None):
        """P (n, 4, 3) corners in perimeter order. hint (n, 3): direction the face must look toward.
        R (n, 4) wear mask 0..255; uv (n, 4, 2); normals (n, 4, 3) or None = flat."""
        P = np.asarray(P, dtype=np.float64).reshape(-1, 4, 3)
        n = len(P)
        if n == 0:
            return
        P, flip = self._orient(P, hint)
        R = np.broadcast_to(np.asarray(R, dtype=np.float64), (n, 4)).copy() if np.ndim(R) < 2 else np.array(R, dtype=np.float64)
        uv = np.zeros((n, 4, 2)) if uv is None else np.array(uv, dtype=np.float64)
        if normals is not None:
            normals = np.array(normals, dtype=np.float64)
        if flip.any():
            R[flip] = R[flip][:, ::-1]
            uv[flip] = uv[flip][:, ::-1]
            if normals is not None:
                normals[flip] = normals[flip][:, ::-1]
        if normals is None:
            fn = np.cross(P[:, 1] - P[:, 0], P[:, 3] - P[:, 0])
            bad = np.linalg.norm(fn, axis=1) < 1e-12
            fn[bad] = np.cross(P[bad, 2] - P[bad, 1], P[bad, 3] - P[bad, 1])
            fn /= np.maximum(np.linalg.norm(fn, axis=1), 1e-12)[:, None]
            normals = np.repeat(fn[:, None, :], 4, axis=1)
        else:
            normals = normals / np.maximum(np.linalg.norm(normals, axis=2), 1e-12)[:, :, None]
        b = self.v[mat]
        base = b["count"] + 4 * np.arange(n, dtype=np.int64)
        b["p"].append((P - self.o).reshape(-1, 3))
        b["n"].append(normals.reshape(-1, 3))
        b["uv"].append(uv.reshape(-1, 2))
        col = np.zeros((n * 4, 4), dtype=np.uint8)
        col[:, 0] = np.clip(np.round(R.reshape(-1)), 0, 255)
        col[:, 1], col[:, 3] = 255, 255
        b["c"].append(col)
        b["i"].append((base[:, None] + np.array([0, 1, 2, 0, 2, 3])).reshape(-1))
        b["count"] += 4 * n

    def fan(self, mat: str, ring, hint, R=0):
        """One convex polygon (K, 3) as a triangle fan, flat-shaded."""
        ring = np.asarray(ring, dtype=np.float64)
        K = len(ring)
        P, _ = self._orient(ring[None, :, :], np.asarray(hint, dtype=np.float64)[None, :])
        P = P[0]
        fn = np.cross(P[1] - P[0], P[-1] - P[0])
        fn /= max(float(np.linalg.norm(fn)), 1e-12)
        b = self.v[mat]
        b["p"].append(P - self.o)
        b["n"].append(np.tile(fn, (K, 1)))
        b["uv"].append(np.zeros((K, 2)))
        col = np.zeros((K, 4), dtype=np.uint8)
        col[:, 0], col[:, 1], col[:, 3] = R, 255, 255
        b["c"].append(col)
        b["i"].append(b["count"] + np.array([[0, k, k + 1] for k in range(1, K - 1)], dtype=np.int64).reshape(-1))
        b["count"] += K

    def cquads(self, P, hint=None):
        P = np.asarray(P, dtype=np.float64).reshape(-1, 4, 3)
        if len(P) == 0:
            return
        P, _ = self._orient(P, hint)
        base = self.ccount + 4 * np.arange(len(P), dtype=np.int64)
        self.cp.append((P - self.o).reshape(-1, 3))
        self.ci.append((base[:, None] + np.array([0, 1, 2, 0, 2, 3])).reshape(-1))
        self.ccount += 4 * len(P)

    # -- composite shapes --
    def box(self, mat: str | None, c, u, hu: float, hv: float, y0, y1a, y1b=None, *, faces="sides+top", R=0,
            collide: bool = False, uvscale: float = 0.5):
        """Upright box: centre c (x, z), long axis u (unit x/z), half sizes hu (along u) / hv (across),
        bottom y0, top y1a at the -u end and y1b at the +u end (default level)."""
        c, u = np.asarray(c, float), np.asarray(u, float)
        v = np.array([-u[1], u[0]])
        y1b = y1a if y1b is None else y1b
        cor = [c - u * hu - v * hv, c + u * hu - v * hv, c + u * hu + v * hv, c - u * hu + v * hv]
        top = [y1a, y1b, y1b, y1a]
        lo = [np.array([p[0], y0, p[1]]) for p in cor]
        hi = [np.array([p[0], t, p[1]]) for p, t in zip(cor, top)]
        mid = np.array([c[0], (y0 + max(y1a, y1b)) / 2, c[1]])
        Q, H = [], []
        if "sides" in faces:
            for k in range(4):
                k2 = (k + 1) % 4
                Q.append([lo[k], lo[k2], hi[k2], hi[k]])
                H.append((lo[k] + lo[k2] + hi[k2] + hi[k]) / 4 - mid)
        if "top" in faces:
            Q.append(hi)
            H.append(np.array([0.0, 1.0, 0.0]))
        if "bottom" in faces:
            Q.append(lo)
            H.append(np.array([0.0, -1.0, 0.0]))
        Q, H = np.array(Q), np.array(H)
        if mat is not None:
            uv = np.zeros((len(Q), 4, 2))
            for q in range(len(Q)):
                e = np.linalg.norm(Q[q][1] - Q[q][0]) * uvscale
                f = np.linalg.norm(Q[q][3] - Q[q][0]) * uvscale
                uv[q] = [[0, 0], [e, 0], [e, f], [0, f]]
            self.quads(mat, Q, H, R=R, uv=uv)
        if collide:
            self.cquads(Q, H)

    def extrude(self, mat: str, path: np.ndarray, prof, Rpairs, *, smooth: bool = False, caps: bool = True):
        """Sweep a closed profile [(right, up)] along path (N, 3): horizontal mitred right vectors, vertical up.
        Rpairs[k] = wear mask at both ends of the face from profile point k to k + 1."""
        path = np.asarray(path, dtype=np.float64)
        prof = np.asarray(prof, dtype=np.float64)
        K, N = len(prof), len(path)
        nrm, mitre = roads.right_normals(path[:, [0, 2]])
        right = np.column_stack([nrm[:, 0], np.zeros(N), nrm[:, 1]]) * mitre[:, None]
        V = path[:, None, :] + right[:, None, :] * prof[None, :, 0:1] + np.array([0.0, 1.0, 0.0]) * prof[None, :, 1:2]
        C = V.mean(axis=1)
        s = np.concatenate([[0.0], np.cumsum(seg_lengths(path))])
        Q, H, RR, UV, NN = [], [], [], [], []
        for k in range(K):
            k2 = (k + 1) % K
            q = np.stack([V[:-1, k], V[1:, k], V[1:, k2], V[:-1, k2]], axis=1)
            Q.append(q)
            H.append(q.mean(axis=1) - (C[:-1] + C[1:]) / 2)
            ra, rb = Rpairs[k]
            RR.append(np.tile([ra, ra, rb, rb], (N - 1, 1)))
            u0, u1 = s[:-1] / 2.0, s[1:] / 2.0
            v0, v1 = k / K, (k + 1) / K
            UV.append(np.stack([np.column_stack([u0, np.full(N - 1, v0)]), np.column_stack([u1, np.full(N - 1, v0)]),
                                np.column_stack([u1, np.full(N - 1, v1)]), np.column_stack([u0, np.full(N - 1, v1)])], axis=1))
            if smooth:
                NN.append(np.stack([V[:-1, k] - C[:-1], V[1:, k] - C[1:], V[1:, k2] - C[1:], V[:-1, k2] - C[:-1]], axis=1))
        # A profile that runs counter-clockwise in (right, up) gives outward faces in this vertex order: no hint needed
        # (a centroid hint would be wrong on the concave W-beam section).
        self.quads(mat, np.concatenate(Q), None, R=np.concatenate(RR), uv=np.concatenate(UV),
                   normals=np.concatenate(NN) if smooth else None)
        if caps:
            self.fan(mat, V[0], path[0] - path[1])
            self.fan(mat, V[-1], path[-1] - path[-2])


def _tube_profile():
    ang = np.radians(90.0 + 360.0 / TUBE_SIDES * np.arange(TUBE_SIDES))
    prof = np.column_stack([np.cos(ang) * TUBE_R, np.sin(ang) * TUBE_R])
    Rv = [255] + [0] * (TUBE_SIDES - 1)          # the top vertex: the mask fades to 0 at +-45 degrees
    return prof, [(Rv[k], Rv[(k + 1) % TUBE_SIDES]) for k in range(TUBE_SIDES)]


# W-beam cross-section, (toward traffic, up) from the grind spline (centre of the top lip): 0.31 m tall, 0.08 m deep.
WBEAM_PROFILE = [(0.015, 0.0), (-0.015, 0.0), (-0.015, -0.31), (0.065, -0.235), (0.015, -0.155), (0.065, -0.075),
                 (0.025, -0.025)]
WBEAM_R = [(255, 255), (0, 0), (0, 0), (0, 0), (0, 0), (0, 0), (0, 255)]     # top face, then the 2.5 cm fade below it


def _posts(p: np.ndarray, spacing: float, inset: float) -> np.ndarray:
    """Rows of p (x, y, z, ground) at even arc positions, at most `spacing` apart, `inset` in from both ends."""
    s = np.concatenate([[0.0], np.cumsum(seg_lengths(p[:, [0, 2]]))])
    L = s[-1]
    inset = min(inset, L / 4)
    n = max(2, int(math.ceil((L - 2 * inset) / spacing)) + 1)
    return at_arc(p, s, np.linspace(inset, L - inset, n))


def mesh_tube_rail(m: RailMesh, piece: dict):
    p = piece["pts"]
    prof, rp = _tube_profile()
    m.extrude("stainless", p[:, :3] - np.array([0.0, TUBE_R, 0.0]), prof, rp, smooth=True)
    for q in _posts(p, piece["meta"].get("post_spacing", 1.5), 0.05):
        m.box("stainless", (q[0], q[2]), (1.0, 0.0), 0.02, 0.02, q[3], q[1] - TUBE_R, faces="sides")


def mesh_wbeam(m: RailMesh, piece: dict):
    p = piece["pts"]
    m.extrude("painted_steel", p[:, :3], WBEAM_PROFILE, WBEAM_R, caps=False)
    nrm, _ = roads.right_normals(p[:, [0, 2]])
    s = np.concatenate([[0.0], np.cumsum(seg_lengths(p[:, [0, 2]]))])
    rows = np.column_stack([p, nrm])
    for q in _posts(rows, piece["meta"].get("post_spacing", 2.0), 0.15):
        along = np.array([q[5], -q[4]])
        c = np.array([q[0], q[2]]) - np.array([q[4], q[5]]) * 0.055
        m.box("painted_steel", c, along, 0.05, 0.04, q[3], q[1] - 0.02)
    # Collision: a slab as thick as the beam, from the ground to the spline height.
    N = len(p)
    r3 = np.column_stack([nrm[:, 0], np.zeros(N), nrm[:, 1]])
    top = p[:, :3]
    bot = np.column_stack([p[:, 0], p[:, 3], p[:, 2]])
    a_t, b_t, a_b, b_b = top - r3 * 0.015, top + r3 * 0.065, bot - r3 * 0.015, bot + r3 * 0.065
    up = np.array([0.0, 1.0, 0.0])
    m.cquads(np.stack([a_t[:-1], a_t[1:], b_t[1:], b_t[:-1]], axis=1), np.tile(up, (N - 1, 1)))
    m.cquads(np.stack([a_b[:-1], a_b[1:], a_t[1:], a_t[:-1]], axis=1), -(r3[:-1] + r3[1:]))
    m.cquads(np.stack([b_b[:-1], b_b[1:], b_t[1:], b_t[:-1]], axis=1), r3[:-1] + r3[1:])
    m.cquads([[a_b[0], b_b[0], b_t[0], a_t[0]]], [top[0] - top[1]])
    m.cquads([[a_b[-1], b_b[-1], b_t[-1], a_t[-1]]], [top[-1] - top[-2]])
    del s


def mesh_ledge(m: RailMesh, piece: dict):
    p = piece["pts"]
    a, b = p[0, :3], p[1, :3]
    w = float(piece["meta"].get("depth", 0.5))
    nl2 = left_of(a, b)
    nl = np.array([nl2[0], 0.0, nl2[1]])
    y0 = float(p[0, 3])
    L = float(np.linalg.norm((b - a)[[0, 2]]))
    up = np.array([0.0, 1.0, 0.0])
    u1 = L / 2.0

    def strip(o0, o1, r0, r1):
        return [a + nl * o0, b + nl * o0, b + nl * o1, a + nl * o1], [r0, r0, r1, r1], \
            [[0, o0 / 2], [u1, o0 / 2], [u1, o1 / 2], [0, o1 / 2]]

    Q, R, UV, H = [], [], [], []
    for o0, o1, r0, r1 in ((0.0, 0.08, 255, 255), (0.08, 0.105, 255, 0), (0.105, w, 0, 0)):      # top
        q, r, uv = strip(o0, o1, r0, r1)
        Q.append(q), R.append(r), UV.append(uv), H.append(up)
    for d0, d1, r0, r1 in ((0.0, 0.04, 255, 255), (0.04, 0.065, 255, 0), (0.065, None, 0, 0)):   # free (grind) face
        pa0, pb0 = a - up * d0, b - up * d0
        if d1 is None:
            pa1, pb1 = np.array([a[0], y0, a[2]]), np.array([b[0], y0, b[2]])
            va, vb = (a[1] - y0) / 2, (b[1] - y0) / 2
        else:
            pa1, pb1 = a - up * d1, b - up * d1
            va = vb = d1 / 2
        Q.append([pa0, pb0, pb1, pa1]), R.append([r0, r0, r1, r1]), H.append(-nl)
        UV.append([[0, d0 / 2], [u1, d0 / 2], [u1, vb], [0, va]])
    ab, bb = a + nl * w, b + nl * w
    lo = lambda q: np.array([q[0], y0, q[2]])  # noqa: E731
    for q, h in (([ab, bb, lo(bb), lo(ab)], nl), ([a, ab, lo(ab), lo(a)], a - b), ([b, bb, lo(bb), lo(b)], b - a)):
        Q.append(q), R.append([0, 0, 0, 0]), H.append(h)
        e = np.linalg.norm(np.array(q[1]) - np.array(q[0])) / 2
        UV.append([[0, 0], [e, 0], [e, (q[1][1] - y0) / 2], [0, (q[0][1] - y0) / 2]])
    m.quads("waxed_concrete", np.array(Q), np.array(H), R=np.array(R), uv=np.array(UV))
    # Collision: the same box, five faces.
    cq = [[a, b, bb, ab], [a, b, lo(b), lo(a)], [ab, bb, lo(bb), lo(ab)], [a, ab, lo(ab), lo(a)], [b, bb, lo(bb), lo(b)]]
    m.cquads(np.array(cq), np.array([up, -nl, nl, a - b, b - a]))


def mesh_bench(m: RailMesh, piece: dict):
    p = piece["pts"]
    a, b = p[0, :3], p[1, :3]
    depth = float(piece["meta"].get("depth", 0.45))
    nl2 = left_of(a, b)
    d2 = (b - a)[[0, 2]]
    L = float(np.hypot(*d2))
    d2 = d2 / L
    y, y0 = float(a[1]), float(p[0, 3])
    prof, rp = _tube_profile()
    m.extrude("stainless", p[:, :3] - np.array([0.0, TUBE_R, 0.0]), prof, rp, smooth=True)
    mid = (a + b)[[0, 2]] / 2
    # Seat slab behind the front rail, two leg frames.
    m.box("stainless", mid + nl2 * (0.03 + (depth - 0.03) / 2), d2, L / 2, (depth - 0.03) / 2, y - 0.06, y - 0.02,
          faces="sides+top+bottom")
    for sgn in (-1.0, 1.0):
        m.box("stainless", mid + d2 * sgn * (L / 2 - 0.25) + nl2 * (depth / 2), d2, 0.025, depth / 2 - 0.03, y0, y - 0.06,
              faces="sides")
    m.box(None, mid + nl2 * ((depth - 0.03) / 2), d2, L / 2, (depth + 0.03) / 2, y0, y - 0.005, collide=True)


def mesh_stairs(m: RailMesh, body: dict):
    """Concrete treads / risers / cheek walls per flight, and a collision ramp along the nosing line."""
    pts, g, width = body["pts"], body["g"], body["width"]
    rise_all = body["rise"]
    up = np.array([0.0, 1.0, 0.0])
    hw = width / 2
    nfl = len(pts) - 1
    for i in range(nfl):
        A, B = pts[i], pts[i + 1]
        ga, gb = float(g[i]), float(g[i + 1])
        last = i == nfl - 1
        if gb > ga:                      # this flight climbs (a hump in the ground): build it from its upper end
            A, B, ga, gb, last = B, A, gb, ga, False
        Li = float(np.hypot(*(B - A)))
        if Li < 0.05:
            continue
        t2 = (B - A) / Li
        r2 = np.array([-t2[1], t2[0]])
        d = ga - gb
        n = max(1, int(round(d / rise_all))) if rise_all > 1e-6 else 1
        n = max(1, min(n, int(Li / 0.2)))
        rise = d / n
        going = Li / n
        j = np.arange(n)
        s0, s1 = j * going, (j + 1) * going
        yt = ga - j * rise + STAIR_LIFT
        yn = np.where(j < n - 1, ga - (j + 1) * rise + STAIR_LIFT, gb - 0.05)
        gl0, gl1 = ga - d * s0 / Li - 0.2, ga - d * s1 / Li - 0.2

        def P(s, y, side):
            xz = A[None, :] + t2[None, :] * np.asarray(s)[:, None] + r2[None, :] * (side * hw)
            return np.column_stack([xz[:, 0], y, xz[:, 1]])

        t3, r3 = np.array([t2[0], 0.0, t2[1]]), np.array([r2[0], 0.0, r2[1]])
        ua, ub = s0 / 2, s1 / 2
        zeros, wv = np.zeros(n), np.full(n, width / 2)
        tread_uv = np.stack([np.column_stack([ua, zeros]), np.column_stack([ub, zeros]), np.column_stack([ub, wv]),
                             np.column_stack([ua, wv])], axis=1)
        m.quads("waxed_concrete", np.stack([P(s0, yt, -1), P(s1, yt, -1), P(s1, yt, 1), P(s0, yt, 1)], axis=1),
                np.tile(up, (n, 1)), uv=tread_uv)
        riser_uv = np.stack([np.column_stack([zeros, zeros]), np.column_stack([wv, zeros]),
                             np.column_stack([wv, (yt - yn) / 2]), np.column_stack([zeros, (yt - yn) / 2])], axis=1)
        m.quads("waxed_concrete", np.stack([P(s1, yt, -1), P(s1, yt, 1), P(s1, yn, 1), P(s1, yn, -1)], axis=1),
                np.tile(t3, (n, 1)), uv=riser_uv)
        for side in (-1, 1):
            side_uv = np.stack([np.column_stack([ua, zeros]), np.column_stack([ub, zeros]),
                                np.column_stack([ub, (yt - gl1) / 2]), np.column_stack([ua, (yt - gl0) / 2])], axis=1)
            m.quads("waxed_concrete", np.stack([P(s0, yt, side), P(s1, yt, side), P(s1, gl1, side), P(s0, gl0, side)], axis=1),
                    np.tile(r3 * side, (n, 1)), uv=side_uv)
        # Collision ramp: level over the first tread, then the nosing line; a short toe at the very bottom.
        cs = [0.0, going, Li] if n > 1 else [0.0, Li]
        cy = [ga + STAIR_LIFT, ga + STAIR_LIFT, gb + rise + STAIR_LIFT] if n > 1 else [ga + STAIR_LIFT, ga + STAIR_LIFT]
        if last and rise > 0.03:
            cs.append(Li + 0.3)
            cy.append(gb - 0.02)
        cs, cy = np.array(cs), np.array(cy)
        cg = ga - d * np.minimum(cs, Li) / Li - 0.2
        Lt, Rt = P(cs, cy, -1), P(cs, cy, 1)
        Lb, Rb = P(cs, np.minimum(cg, cy - 0.02), -1), P(cs, np.minimum(cg, cy - 0.02), 1)
        k = len(cs) - 1
        m.cquads(np.stack([Lt[:-1], Lt[1:], Rt[1:], Rt[:-1]], axis=1), np.tile(up, (k, 1)))
        m.cquads(np.stack([Lb[:-1], Lb[1:], Lt[1:], Lt[:-1]], axis=1), np.tile(-r3, (k, 1)))
        m.cquads(np.stack([Rb[:-1], Rb[1:], Rt[1:], Rt[:-1]], axis=1), np.tile(r3, (k, 1)))
        m.cquads([[Lb[-1], Rb[-1], Rt[-1], Lt[-1]]], [t3])
        m.cquads([[Lb[0], Rb[0], Rt[0], Lt[0]]], [-t3])


MESHERS = {"tube": mesh_tube_rail, "wbeam": mesh_wbeam, "ledge": mesh_ledge, "bench": mesh_bench}


# --------------------------------------------------------------- chunk build --
def generate_chunk(world: World, key: tuple[int, int]) -> dict:
    """All generated rails (finished pieces) and stair bodies of one chunk, plus counters."""
    rc = world.rc
    stats = Counter()
    box = world.chunk_box(key)
    pieces, stairs = [], []
    way_idx = sorted(int(i) for i in world.way_tree.query(box, predicate="intersects")) if world.way_tree is not None else []
    for i in way_idx:
        w = world.ways[i]
        raw = []
        if w["hw"] == "steps":
            if rc["stairs"]["enabled"]:
                st = Counter()
                raw, body = stair_feature(world, w, st)
                mid = polyline_mid(np.asarray(w["pts"], dtype=np.float64))
                if world.chunk_of(mid[0], mid[1]) == key:       # count and draw each staircase once
                    stats.update(st)
                    if body is not None:
                        stairs.append(body)
        else:
            raw = way_guardrails(world, w)
        for r in raw:
            pieces += [p for p in finish_rail(world, r) if p["key"] == key]
    if rc["guardrail"]["osm_guard_rails"] and world.guard_tree is not None:
        for i in sorted(int(k) for k in world.guard_tree.query(box, predicate="intersects")):
            for r in osm_guard_rail(world, world.guard_rails[i]):
                pieces += [p for p in finish_rail(world, r) if p["key"] == key]
    # Ledges and benches: OSM bench nodes first, then the procedural ones of every area that touches the chunk.
    items = []
    if rc["ledges"]["osm_benches"] and world.bench_tree is not None:
        for i in sorted(int(k) for k in world.bench_tree.query(box, predicate="intersects")):
            b = world.benches[i]
            if world.chunk_of(b["x"], b["z"]) != key:
                continue
            stats["osm_bench_nodes"] += 1
            it = osm_bench(world, b, stats)
            if it is not None and it["meta"]["key"] == key:
                items.append(it)
    if world.area_tree is not None:
        for i in sorted(int(k) for k in world.area_tree.query(box, predicate="intersects")):
            st = Counter()
            got = [it for it in area_items(world, world.areas[i], st) if it["meta"]["key"] == key]
            c = world.areas[i]["poly"].representative_point()
            if world.chunk_of(c.x, c.y) == key:
                stats.update(st)
                stats[f"areas_{world.areas[i]['type']}"] += 1
            items += got
    kept = []
    for it in items:                       # areas overlap in OSM (a park mapped twice): first come, first kept
        if any(it["meta"]["body"].distance(o["meta"]["body"]) < rc["ledges"]["clear_item_m"] for o in kept):
            stats["item_rejected_other_item"] += 1
            continue
        kept.append(it)
    for it in kept:
        pieces += finish_rail(world, it)
    # Density cap: tagged OSM features stay, procedural ones are thinned by a hash.
    cap = int(rc["max_rails_per_chunk"])
    if len(pieces) > cap:
        osm = [p for p in pieces if p["src"] == "osm"]
        proc = sorted((p for p in pieces if p["src"] != "osm"), key=lambda p: hash01(p["id"], "cap"))
        keep = max(0, cap - len(osm))
        stats["dropped_by_chunk_cap"] += len(proc) - keep
        pieces = osm + proc[:keep]
    pieces.sort(key=lambda p: p["id"])
    return {"key": key, "pieces": pieces, "stairs": stairs, "stats": stats}


def build_meshes(world: World, gen: dict) -> RailMesh:
    m = RailMesh(world.chunk_origin(*gen["key"]))
    for body in gen["stairs"]:
        mesh_stairs(m, body)
    for p in gen["pieces"]:
        MESHERS[p["style"]](m, p)
    return m


def write_chunk(out_dir: Path, key: tuple[int, int], gen: dict, mesh: RailMesh, hero: list[dict] | None = None,
                origin=(0.0, 0.0), map_name: str = "oran_park") -> dict:
    """Write the JSON (always) and the two GLBs (when there is geometry). -> index entry."""
    out_dir = Path(out_dir)
    name = oranpark.stem(*key)
    (out_dir / "col").mkdir(parents=True, exist_ok=True)
    gd = out_dir / "col" / ".gdignore"
    if not gd.is_file():
        gd.write_text("")
    rails = [rail_json(p) for p in gen["pieces"]] + sorted(hero or [], key=lambda r: r["rail_id"])
    jpath = out_dir / f"{name}_rails.json"
    js = json.dumps({"schema": SCHEMA, "chunk": [int(key[0]), int(key[1])], "rails": rails}, separators=(",", ":"))
    jpath.write_text(js, encoding="utf-8")
    entry = {"rails": len(rails), "tris": 0, "col_tris": 0, "json_bytes": len(js.encode("utf-8")), "surfaces": 0,
             "glb_bytes": 0, "col_bytes": 0, "stairs": len(gen["stairs"])}
    extras = {"map": map_name, "chunk": [int(key[0]), int(key[1])], "origin": [float(origin[0]), float(origin[1])]}
    vis, col = out_dir / f"{name}_rails.glb", out_dir / "col" / f"{name}_rails_col.glb"
    prims = []
    g = glb_writer.Glb()
    for mt in MATERIAL_TYPES:
        b = mesh.v[mt]
        if not b["count"]:
            continue
        gname, colr, rough, metal = GLB_MATERIALS[mt]
        g.material(gname, base_color=colr, roughness=rough, metallic=metal)
        prims.append({"material": gname, "positions": np.vstack(b["p"]), "normals": np.vstack(b["n"]),
                      "uvs": np.vstack(b["uv"]), "colors": np.vstack(b["c"]), "indices": np.concatenate(b["i"])})
    if prims:
        g.add_mesh("rails", prims, extras={"role": "visual", "kind": "rails"})
        entry["glb_bytes"] = g.save(vis, scene_extras=extras)
        entry["tris"], entry["surfaces"] = g.triangles, len(prims)
    else:
        vis.unlink(missing_ok=True)
    if mesh.ccount:
        c = glb_writer.Glb()
        c.add_mesh("rails_col", [{"positions": np.vstack(mesh.cp), "indices": np.concatenate(mesh.ci)}],
                   extras={"role": "collision", "kind": "rails"})
        entry["col_bytes"] = c.save(col, scene_extras=extras)
        entry["col_tris"] = c.triangles
    else:
        col.unlink(missing_ok=True)
    return entry


# ---------------------------------------------------------------- hero rails --
def validate_rail(r: dict) -> list[str]:
    """Schema errors of one rail object (empty list = valid)."""
    err = []
    rid = r.get("rail_id")
    if not isinstance(rid, str) or not ID_RE.match(rid):
        err.append(f"bad rail_id {rid!r}")
    if r.get("material_type") not in MATERIAL_TYPES:
        err.append(f"{rid}: material_type {r.get('material_type')!r}")
    if r.get("kind") not in KINDS:
        err.append(f"{rid}: kind {r.get('kind')!r}")
    if not isinstance(r.get("difficulty_tier"), int) or not 1 <= r["difficulty_tier"] <= 5:
        err.append(f"{rid}: difficulty_tier {r.get('difficulty_tier')!r}")
    pts = r.get("curve_points")
    if not isinstance(pts, list) or len(pts) < 2 or any(not isinstance(p, list) or len(p) != 3 for p in pts):
        err.append(f"{rid}: curve_points")
    elif not np.isfinite(np.asarray(pts, dtype=np.float64)).all():
        err.append(f"{rid}: non-finite point")
    extra = set(r) - {"rail_id", "material_type", "difficulty_tier", "kind", "curve_points", "spot_id"}
    if extra:
        err.append(f"{rid}: unknown keys {sorted(extra)}")
    return err


def validate_chunk_doc(doc: dict, size: float = 1000.0, half: float = 8000.0, min_len: float = 2.5,
                       bench_len: float = 1.8) -> list[str]:
    """Schema and placement errors of a chunk_XX_YY_rails.json document."""
    err = []
    if doc.get("schema") != SCHEMA or set(doc) != {"schema", "chunk", "rails"}:
        err.append("top-level keys / schema")
        return err
    cx, cz = doc["chunk"]
    x0, z0 = cx * size - half, cz * size - half
    seen = set()
    for r in doc["rails"]:
        e = validate_rail(r)
        err += e
        if e:
            continue
        if r["rail_id"] in seen:
            err.append(f"duplicate id {r['rail_id']}")
        seen.add(r["rail_id"])
        if r["rail_id"].startswith("hero_"):
            continue
        p = np.asarray(r["curve_points"], dtype=np.float64)
        if (p[:, 0] < x0 - 0.011).any() or (p[:, 0] > x0 + size + 0.011).any() \
                or (p[:, 2] < z0 - 0.011).any() or (p[:, 2] > z0 + size + 0.011).any():
            err.append(f"{r['rail_id']}: point outside the chunk")
        need = bench_len - 0.02 if (r["kind"] == "flat" and r["rail_id"][2:4] == "bn") else min_len - 0.02
        if polyline_length(p) < need:
            err.append(f"{r['rail_id']}: shorter than {need:.2f} m")
    return err


def load_hero(path: Path, world: World | None = None, size: float = 1000.0, half: float = 8000.0) -> dict:
    """hero_rails.json -> {chunk: [rail objects]} (each rail whole, in the chunk of its arc midpoint)."""
    path = Path(path)
    if not path.is_file():
        return {}
    doc = common.load_json(path)
    if world is not None:
        size, half = world.size, world.half
    out: dict = {}
    seen = set()
    for r in doc.get("rails", []):
        e = validate_rail(r)
        if e or not r["rail_id"].startswith("hero_") or r["rail_id"] in seen:
            raise ValueError(f"{path}: invalid hero rail: {e or r.get('rail_id')}")
        seen.add(r["rail_id"])
        mid = polyline_mid(np.asarray(r["curve_points"], dtype=np.float64))
        key = (int(math.floor((mid[0] + half) / size)), int(math.floor((mid[2] + half) / size)))
        keep = {k: r[k] for k in ("rail_id", "material_type", "difficulty_tier", "kind", "curve_points", "spot_id") if k in r}
        out.setdefault(key, []).append(keep)
    return out


def spot_entry(r: dict, key) -> dict:
    p = np.asarray(r["curve_points"], dtype=np.float64)
    return {"spot_id": r["spot_id"], "rail_id": r["rail_id"], "chunk": [int(key[0]), int(key[1])],
            "length_m": round(polyline_length(p), 2), "material_type": r["material_type"], "kind": r["kind"],
            "difficulty_tier": r["difficulty_tier"], "mid": [round(float(v), 2) for v in polyline_mid(p)]}


# ----------------------------------------------------------------------- run --
_WORLD: World | None = None
_JOB: dict = {}


def build_chunk(world: World, key, out_dir: Path, hero: dict | None = None, build_key: str = "") -> dict:
    gen = generate_chunk(world, key)
    mesh = build_meshes(world, gen)
    entry = write_chunk(out_dir, key, gen, mesh, (hero or {}).get(key), origin=world.chunk_origin(*key))
    entry["key"] = build_key
    return {"chunk": key, "entry": entry, "stats": dict(gen["stats"])}


def _job(key):
    return build_chunk(_WORLD, key, _JOB["out"], _JOB["hero"], _JOB["build_key"])


def input_key(cfg: oranpark.Config, rc: dict) -> str:
    h = hashlib.sha1()
    h.update(json.dumps([VERSION, rc, cfg.raw["grid"], cfg.raw["roads"]], sort_keys=True).encode())
    for p in (cfg.work_dir / "height_conformed.npy", cfg.p(cfg.raw["osm"]["clip"]), cfg.map_dir / "road_graph.json",
              cfg.work_dir / "footprints_all.pkl", cfg.work_dir / "surface.npy"):
        if p.is_file():
            h.update(f"{p.name}:{p.stat().st_size}:{int(p.stat().st_mtime)}".encode())
    for p in (cfg.p(rc["hero_sites"]), cfg.p(rc["hero_rails"])):
        if p.is_file():
            h.update(p.read_bytes())
    return h.hexdigest()[:16]


def collect_totals(out_dir: Path, keys) -> tuple[dict, list[dict]]:
    """Totals by kind / material / source and the hero spots, read back from the chunk JSON files."""
    kind, mat, src, gen, tier = Counter(), Counter(), Counter(), Counter(), Counter()
    spots = []
    names = {"st": "stair_handrail", "gr": "osm_guard_rail", "bn": "bench", "br": "bridge_edge", "ac": "arterial_curve",
             "lg": "ledge"}
    length = 0.0
    for key in keys:
        p = Path(out_dir) / f"{oranpark.stem(*key)}_rails.json"
        if not p.is_file():
            continue
        for r in common.load_json(p)["rails"]:
            kind[r["kind"]] += 1
            mat[r["material_type"]] += 1
            tier[str(r["difficulty_tier"])] += 1
            rid = r["rail_id"]
            s = "hero" if rid.startswith("hero_") else "osm" if rid.startswith("o_") else "procedural"
            src[s] += 1
            gen["hero" if s == "hero" else f"{rid[:1]}_{names.get(rid[2:4], rid[2:4])}"] += 1
            length += polyline_length(r["curve_points"])
            if "spot_id" in r and s == "hero":
                spots.append(spot_entry(r, key))
    totals = {"rails": sum(kind.values()), "length_m": round(length, 1), "by_kind": dict(sorted(kind.items())),
              "by_material": dict(sorted(mat.items())), "by_source": dict(sorted(src.items())),
              "by_generator": dict(sorted(gen.items())), "by_tier": dict(sorted(tier.items()))}
    spots.sort(key=lambda s: (s["spot_id"], s["rail_id"]))
    return totals, spots


def run(cfg: oranpark.Config, chunks=None, jobs: int = 0, force: bool = False, quiet: bool = False) -> dict:
    """Build the rail outputs of `chunks` (default: all) with `jobs` processes (0 = all cores). -> summary."""
    import multiprocessing as mp
    import os
    import time
    global _WORLD
    t0 = time.monotonic()
    say = (lambda *_: None) if quiet else common.log
    rc = rails_config(cfg.raw.get("rails"))
    chunks = list(chunks) if chunks is not None else cfg.all_chunks()
    out_dir = cfg.map_dir / "chunks" / "rails"
    (out_dir / "col").mkdir(parents=True, exist_ok=True)
    idx_path = out_dir / "index.json"
    prev = common.load_json(idx_path) if idx_path.is_file() else {}
    prev_chunks = prev.get("chunks", {}) if prev.get("schema") == SCHEMA else {}
    bkey = input_key(cfg, rc)
    todo = []
    for key in chunks:
        tag = f"{key[0]:02d}_{key[1]:02d}"
        e = prev_chunks.get(tag)
        if not force and e and e.get("key") == bkey and (out_dir / f"{oranpark.stem(*key)}_rails.json").is_file():
            continue
        todo.append(key)
    jobs = jobs or os.cpu_count() or 1
    jobs = max(1, min(jobs, len(todo) or 1))
    results = []
    counts = {}
    if todo:
        world = load_world(cfg, quiet=quiet)
        counts = osm_counts(world)
        hero = load_hero(cfg.p(rc["hero_rails"]), world)
        say(f"rails: {len(todo)} chunk(s) to build ({len(chunks) - len(todo)} up to date), {jobs} process(es); "
            f"inputs loaded in {time.monotonic() - t0:.1f} s")
        _WORLD = world
        _JOB.update(out=out_dir, hero=hero, build_key=bkey)
        if jobs == 1:
            results = [_job(k) for k in todo]
        else:
            # Fork: the workers share the loaded world (read-only) instead of loading it 16 times.
            with mp.get_context("fork").Pool(jobs) as pool:
                results = list(pool.imap_unordered(_job, todo, chunksize=1))
        _WORLD = None
    entries = dict(prev_chunks)
    stats = Counter()
    for r in results:
        entries[f"{r['chunk'][0]:02d}_{r['chunk'][1]:02d}"] = r["entry"]
        stats.update(r["stats"])
    entries = dict(sorted(entries.items()))
    keys = [tuple(int(v) for v in k.split("_")) for k in entries]
    totals, spots = collect_totals(out_dir, keys)
    for k in ("tris", "col_tris", "json_bytes", "glb_bytes", "col_bytes", "stairs"):
        totals[k] = sum(e.get(k, 0) for e in entries.values())
    totals["chunks"] = len(entries)
    totals["chunks_with_rails"] = sum(1 for e in entries.values() if e["rails"])
    index = {"schema": SCHEMA, "generated_by": GENERATED_BY, "map": cfg.raw["name"], "config": rc, "totals": totals,
             "osm_counts": counts or prev.get("osm_counts", {}),
             "generation": dict(sorted(stats.items())) if len(todo) == len(cfg.all_chunks()) else prev.get("generation", {}),
             "chunks": entries, "spots": spots}
    common.save_json(idx_path, index, compact=True)
    elapsed = time.monotonic() - t0
    say(f"rails: built {len(results)} chunk(s) in {elapsed:.1f} s; index covers {len(entries)} chunk(s): "
        f"{totals['rails']} rails ({totals['by_source']}), {totals['tris']} visual tris, {totals['col_tris']} collision tris")
    return {"built": len(results), "seconds": elapsed, "jobs": jobs, "totals": totals, "stats": dict(stats),
            "osm_counts": counts, "index": idx_path}

"""World dressing of the Oran Park 1:1 map: trees, street lights, signs and fences as per-chunk instance lists.

Library of tools/extract_oran_park_dressing.py. Placement comes from OpenStreetMap (natural=tree nodes,
natural=tree_row ways, landuse / leisure / natural polygons, highway ways, barrier=fence ways, give-way / stop /
speed-sign nodes) plus density rules, and uses the data the rest of the pipeline already has (oranpark_rails.World:
ways with their carriageway width, building footprints, water, venue pads, the surface raster, the height grid).

Every random choice is an integer hash of a feature id or of a global grid index, so the same inputs give
byte-identical files on every machine. Nothing is placed on a carriageway, inside a building footprint, in water,
on a venue / hero pad or within `junction_clear_m` of an intersection.

Sidecar: <map_dir>/chunks/dressing/chunk_XX_YY_dressing.bin (little-endian) + index.json

    header   4s "EBDR", u16 version, u16 kind count, f32 y_base (m), u32 total instances
    table    per kind: u8 kind id, u8 layout, u16 0, u32 count
    records  10 bytes each, kind after kind in table order, sorted by priority inside a kind
      layout 0 (point: trees, lights, signs)
        u16 x, u16 z    chunk-local, value / 65535 * chunk size
        u16 y           (value * 0.01) m above y_base
        u8 yaw          value * 360 / 256 degrees about +Y
        u8 scale        0.4 + value / 255 * 1.6
        u8 var          tint variation (trees), sign face (signs), 0 (lights)
        u8 prio         shown when prio <= density * 255 (0 = always: mapped trees, signs)
      layout 1 (span: fence panels, centre + length)
        u16 x, u16 z, u16 y     as above (panel centre, ground level)
        u16 yaw         value * 360 / 65536 degrees
        u8 length       value * 0.0125 m
        i8 pitch        value * 0.5 degrees (+ = rising along local +X)

Yaw turns local +X to (cos, 0, -sin): a light's arm and a fence panel run along local +X, a sign faces local +Z.
The loader is game/world/chunk_dressing_loader.gd.
"""
from __future__ import annotations

import hashlib
import json
import math
import pickle
import struct
import sys
from collections import Counter
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
import oranpark  # noqa: E402

SCHEMA = 1
VERSION = 6          # bump to invalidate finished chunks after a rule change
FORMAT_VERSION = 1   # of the .bin layout (the loader checks it)
MAGIC = b"EBDR"
GENERATED_BY = "tools/extract_oran_park_dressing.py (scripts/assets/oranpark_dressing.py)"
RECORD_BYTES = 10
HEADER = struct.Struct("<4sHHfI")
TABLE = struct.Struct("<BBHI")

# kind id -> (name, layout)
KINDS = {0: ("gum", 0), 1: ("street_tree", 0), 2: ("paperbark", 0), 3: ("light", 0), 4: ("sign", 0),
         5: ("fence_panel", 1), 6: ("fence_wire", 1)}
KIND_ID = {v[0]: k for k, v in KINDS.items()}
TREE_KINDS = (0, 1, 2)
SIGN_FACES = {"stop": 0, "give_way": 1, 40: 2, 50: 3, 60: 4, 70: 5, 80: 6, 100: 7}
SURFACE_GRASS = 8
SURFACE_HARDPACK = 4
SURFACE_WATER = 255

ROAD_RANK = {"motorway": 7, "trunk": 6, "primary": 5, "secondary": 4, "tertiary": 3, "unclassified": 2,
             "residential": 2, "living_street": 1, "service": 0}

DEFAULTS = {
    "seed": 20261223,
    "max_trees_per_chunk": 8000,
    "max_fence_panels_per_chunk": 6000,
    "urban_building_reach_m": 45.0,    # untagged ground this close to a building counts as built-up
    "junction_clear_m": 12.0,          # trees and lights keep this far from an intersection node
    "sign_junction_back_m": 5.0,       # give-way / stop signs stand this far before the junction
    "tree": {
        "clear_road_m": 1.0,           # trunk centre beyond the carriageway edge (kerb line)
        "clear_path_m": 0.6,
        "clear_building_m": 1.6,
        "clear_driveway_m": 0.8,
        "min_gap_m": 3.2,
        "sink_m": 0.08,                # trunks start this far under the ground (more on a slope)
        "row_spacing_m": 8.0,          # natural=tree_row
    },
    "street_trees": {
        "classes": ["residential", "living_street", "unclassified", "tertiary", "secondary", "primary"],
        "spacing_m": 15.0,
        "arterial_spacing_m": 19.0,
        "bare_street_share": 0.10,     # streets with no trees at all
        "fill": [0.45, 0.95],          # share of the slots that hold a tree, per street
        "verge_offset_m": 1.6,         # behind the kerb where the way has no mapped footpath
        "unkerbed_offset_m": 2.6,
        "rural_spacing_m": 12.0,
        "rural_fill": 0.34,
        "rural_offset_m": [4.0, 9.0],
    },
    "lights": {
        "spacing_m": {"residential": 44.0, "living_street": 44.0, "unclassified": 44.0, "tertiary": 40.0,
                      "secondary": 40.0, "primary": 46.0, "trunk": 48.0, "motorway": 55.0, "service": 36.0},
        "kerb_offset_m": 0.75,         # pole centre behind the carriageway edge
        "both_sides_from_width_m": 10.5,
        "clear_building_m": 0.8,
        "min_gap_m": 14.0,
    },
    "signs": {
        "edge_offset_m": 0.9,          # behind the carriageway edge, on the left of the travel direction
        "give_way_share": 0.55,        # of the minor-into-major approaches that have no mapped sign
        "stop_share": 0.08,
        "speed_share": 0.30,           # of the collector / arterial ways longer than speed_min_way_m
        "speed_min_way_m": 180.0,
        "speed_from_start_m": 28.0,
    },
    "fence": {"panel_m": 2.4, "min_segment_m": 0.5, "clear_road_m": 0.3},
    # Scatter: trees per hectare by ground type, on a jittered grid of `grid_m`.
    "scatter": {
        "grid_m": 6.0,
        "per_ha": {"wood": 95.0, "scrub": 48.0, "park": 24.0, "garden": 28.0, "golf": 9.0, "cemetery": 10.0,
                   "residential": 24.0, "industrial": 6.0, "retail": 7.0, "farm": 2.6, "rural": 5.5},
        "clump_m": 140.0,              # size of the clumps of the open-country gums
        "clear_road_m": 3.0,
        "clear_path_m": 1.2,
        "clear_building_m": 2.2,
    },
}

# Species mix (gum, street_tree, paperbark) per ground type.
MIX = {"wood": (0.74, 0.10, 0.16), "scrub": (0.28, 0.07, 0.65), "park": (0.42, 0.34, 0.24),
       "garden": (0.30, 0.36, 0.34), "golf": (0.60, 0.25, 0.15), "cemetery": (0.40, 0.35, 0.25),
       "residential": (0.20, 0.40, 0.40), "industrial": (0.65, 0.15, 0.20), "retail": (0.30, 0.45, 0.25),
       "farm": (0.88, 0.02, 0.10), "rural": (0.86, 0.02, 0.12), "street": (0.14, 0.58, 0.28),
       "arterial": (0.45, 0.45, 0.10), "roadside": (0.84, 0.03, 0.13), "row": (0.30, 0.20, 0.50)}
# Scale range (of the species' nominal height) per ground type.
SCALE = {"wood": (0.85, 1.35), "scrub": (0.45, 0.75), "park": (0.75, 1.25), "garden": (0.6, 1.0),
         "golf": (0.8, 1.3), "cemetery": (0.7, 1.1), "residential": (0.55, 0.95), "industrial": (0.7, 1.1),
         "retail": (0.6, 0.9), "farm": (0.9, 1.4), "rural": (0.85, 1.4), "street": (0.6, 0.95),
         "arterial": (0.75, 1.1), "roadside": (0.8, 1.3), "row": (0.7, 1.05), "osm": (0.7, 1.15)}
# Ground type of a tagged polygon; earlier entries win where polygons overlap. "none" = never scatter there.
GROUND_ORDER = ("none", "wood", "scrub", "park", "garden", "golf", "cemetery", "industrial", "retail",
                "residential", "farm")
URBAN = ("residential", "industrial", "retail")


def dressing_config(raw: dict | None) -> dict:
    """DEFAULTS overridden one level deep by the "dressing" section of tools/oran_park.json (optional)."""
    cfg = json.loads(json.dumps(DEFAULTS))
    for k, v in (raw or {}).items():
        if k.startswith("_"):
            continue
        if isinstance(v, dict) and isinstance(cfg.get(k), dict):
            cfg[k].update(v)
        else:
            cfg[k] = v
    return cfg


def ground_type(tags: dict) -> str | None:
    """Scatter class of an OSM area, or None when the area says nothing about trees."""
    lu, nat, lei, am = tags.get("landuse"), tags.get("natural"), tags.get("leisure"), tags.get("amenity")
    if nat in ("water", "wetland", "bare_rock", "rock", "scree", "sand", "beach") or "water" in tags \
            or lu in ("basin", "reservoir", "construction", "quarry", "railway", "brownfield", "greenfield",
                      "military", "garages", "landfill") \
            or lei in ("pitch", "swimming_pool", "playground", "track", "sports_centre", "dog_park", "stadium") \
            or am in ("parking", "parking_space"):
        return "none"
    if nat == "wood" or lu == "forest":
        return "wood"
    if nat in ("scrub", "heath"):
        return "scrub"
    if lei in ("park", "nature_reserve") or lu in ("recreation_ground", "park", "village_green"):
        return "park"
    if lei == "garden" or lu in ("orchard", "plant_nursery", "flowerbed"):
        return "garden"
    if lei == "golf_course":
        return "golf"
    if lu in ("cemetery", "religious"):
        return "cemetery"
    if lu == "industrial":
        return "industrial"
    if lu in ("retail", "commercial", "education"):
        return "retail"
    if lu == "residential":
        return "residential"
    if lu in ("farmland", "meadow", "farmyard", "grass") or nat == "grassland":
        return "farm"
    return None


# ------------------------------------------------------------------ hashing --
def hash_u64(*parts) -> np.ndarray:
    """splitmix64-style mix of integer arrays / scalars (broadcast). Stable across machines and numpy versions."""
    with np.errstate(over="ignore"):
        h = np.uint64(0x9E3779B97F4A7C15)
        for p in parts:
            v = np.asarray(p).astype(np.int64).astype(np.uint64)
            h = (h ^ v) * np.uint64(0xBF58476D1CE4E5B9)
            h = (h ^ (h >> np.uint64(29))) * np.uint64(0x94D049BB133111EB)
            h = h ^ (h >> np.uint64(32))
        return np.asarray(h, dtype=np.uint64)


def hash01(*parts) -> np.ndarray:
    """Uniform [0, 1) from integer parts (see hash_u64)."""
    return (hash_u64(*parts) >> np.uint64(11)).astype(np.float64) / float(1 << 53)


def value_noise(x: np.ndarray, z: np.ndarray, cell: float, seed: int) -> np.ndarray:
    """Smooth value noise in [0, 1) with features of `cell` metres."""
    fx, fz = np.asarray(x, dtype=np.float64) / cell, np.asarray(z, dtype=np.float64) / cell
    ix, iz = np.floor(fx).astype(np.int64), np.floor(fz).astype(np.int64)
    tx, tz = fx - ix, fz - iz
    tx, tz = tx * tx * (3 - 2 * tx), tz * tz * (3 - 2 * tz)
    a, b = hash01(seed, ix, iz), hash01(seed, ix + 1, iz)
    c, d = hash01(seed, ix, iz + 1), hash01(seed, ix + 1, iz + 1)
    return (a * (1 - tx) + b * tx) * (1 - tz) + (c * (1 - tx) + d * tx) * tz


def pick_species(mix, u: np.ndarray) -> np.ndarray:
    """Kind id (0 gum, 1 street_tree, 2 paperbark) from a uniform value and a (gum, street, paperbark) mix."""
    g, s, _ = mix
    return np.where(u < g, 0, np.where(u < g + s, 1, 2)).astype(np.int64)


# -------------------------------------------------------------------- world --
class DressWorld:
    """What the generators read. `base` is an oranpark_rails.World (ways, buildings, water, pads, surface, height).

    trees: [{"id", "x", "z", "kind" (optional kind id)}]; tree_rows / fences: [{"id", "pts" (N, 2), ...}];
    lamps: [{"id", "x", "z"}]; signs: [{"id", "x", "z", "face", "direction" (optional)}] (mapped sign nodes,
    `node` = OSM node id when the sign sits on a way); grounds: [{"id", "type", "poly"}] with a type of GROUND_ORDER.
    """

    def __init__(self, base, dc: dict | None = None, *, trees=(), tree_rows=(), fences=(), lamps=(), signs=(),
                 grounds=()):
        import shapely
        self.base = base
        self.dc = dressing_config(dc)
        self.size, self.half, self.n = base.size, base.half, base.n
        self.trees = sorted(trees, key=lambda t: t["id"])
        self.tree_rows = sorted(tree_rows, key=lambda t: t["id"])
        self.fences = sorted(fences, key=lambda t: t["id"])
        self.lamps = sorted(lamps, key=lambda t: t["id"])
        self.signs = sorted(signs, key=lambda t: t["id"])
        self.grounds = sorted(grounds, key=lambda g: (GROUND_ORDER.index(g["type"]), str(g["id"])))
        self.ground_rank = np.array([GROUND_ORDER.index(g["type"]) for g in self.grounds], dtype=np.int64)
        self.ground_tree = shapely.STRtree([g["poly"] for g in self.grounds]) if self.grounds else None
        from shapely.geometry import LineString, Point
        self._pt_tree = {}
        for name, items in (("trees", self.trees), ("lamps", self.lamps), ("signs", self.signs)):
            self._pt_tree[name] = shapely.STRtree([Point(t["x"], t["z"]) for t in items]) if items else None
        self._line_tree = {}
        for name, items in (("tree_rows", self.tree_rows), ("fences", self.fences)):
            self._line_tree[name] = shapely.STRtree([LineString(t["pts"]) for t in items]) if items else None
        # Ways: per-way arrays for the clearance test and the junction nodes of the street network.
        b = base
        # Footprints without their courtyards: the building meshes are extruded from the outer ring.
        from shapely.geometry import Polygon
        self.solid = [Polygon(g.exterior) if getattr(g, "interiors", None) is not None and len(g.interiors) else g
                      for g in b.buildings]
        self.bld_tree = shapely.STRtree(self.solid) if self.solid else None
        self.way_bridge = np.array([bool(w["rec"].get("bridge")) for w in b.ways], dtype=bool)
        self.way_minor = np.array([w["hw"] == "service" and w["tags"].get("service") in
                                   ("driveway", "parking_aisle", "drive-through") for w in b.ways], dtype=bool)
        self.way_rank = np.array([way_rank(w) for w in b.ways], dtype=np.float64)
        self.max_half = float(b.way_width.max()) / 2 if len(b.ways) else 0.0
        use: dict[int, list] = {}
        for i, w in enumerate(b.ways):
            if w["kind"] != "road" or self.way_minor[i] or w["rec"].get("tunnel"):
                continue
            ids = w["ids"]
            for j, nid in enumerate(ids):
                end = j in (0, len(ids) - 1)
                use.setdefault(nid, []).append((i, j, 1 if end else 2))
        self.node_use = use
        jn = sorted(nid for nid, u in use.items() if sum(k for _, _, k in u) >= 3)
        self.junction_ids = set(jn)
        self.junction_xy = np.array([b.ways[use[n][0][0]]["pts"][use[n][0][1]] for n in jn],
                                    dtype=np.float64).reshape(-1, 2)
        self.junction_tree = shapely.STRtree(shapely.points(self.junction_xy)) if len(jn) else None
        self.node_way = {}
        for i, w in enumerate(b.ways):
            if w["kind"] == "road":
                for j, nid in enumerate(w["ids"]):
                    self.node_way.setdefault(nid, (i, j))

    # -- queries (all vectorised over an (N, 2) array of x, z) --
    def ground_of(self, p2: np.ndarray) -> np.ndarray:
        """Index into GROUND_ORDER per point; len(GROUND_ORDER) where no polygon covers it ("rural")."""
        import shapely
        out = np.full(len(p2), len(GROUND_ORDER), dtype=np.int64)
        if self.ground_tree is None or not len(p2):
            return out
        qi, ti = self.ground_tree.query(shapely.points(p2), predicate="within")
        if len(qi):
            np.minimum.at(out, qi, self.ground_rank[ti])
        return out

    def near_building(self, p2: np.ndarray, reach: float) -> np.ndarray:
        import shapely
        out = np.zeros(len(p2), dtype=bool)
        if self.bld_tree is not None and len(p2):
            qi, _ = self.bld_tree.query(shapely.points(p2), predicate="dwithin", distance=reach)
            out[qi] = True
        return out

    def is_urban(self, p2: np.ndarray, ground: np.ndarray | None = None) -> np.ndarray:
        """Built-up ground: mapped housing / retail / industry, or (new estates are often not mapped as landuse yet)
        untagged ground with a building within `urban_building_reach_m`."""
        g = self.ground_of(p2) if ground is None else ground
        urban = np.isin(g, [GROUND_ORDER.index(t) for t in URBAN])
        open_ground = g >= GROUND_ORDER.index("farm")
        if open_ground.any():
            urban[open_ground] = self.near_building(p2[open_ground], float(self.dc["urban_building_reach_m"]))
        return urban

    def surface_at(self, p2: np.ndarray) -> np.ndarray | None:
        s = self.base.surface
        if s is None:
            return None
        step = 2 * self.half / s.shape[0]
        i = np.clip(((p2[:, 0] + self.half) / step).astype(np.int64), 0, s.shape[1] - 1)
        j = np.clip(((p2[:, 1] + self.half) / step).astype(np.int64), 0, s.shape[0] - 1)
        return np.asarray(s[j, i])

    def blocked(self, p2: np.ndarray, *, clear_road: float, clear_path: float, clear_building: float,
                clear_driveway: float | None = None, own_way: int | None = None, own_clear: float = 0.0,
                junction: float = 0.0, need_grass: bool = False, paths: bool = True,
                bare_ok: np.ndarray | None = None) -> np.ndarray:
        """True where a point may not hold an object.

        Roads: closer to a centre-line than half the carriageway + clear_road (driveways: clear_driveway; the
        object's own road `own_way` (index into base.ways): own_clear). Paths likewise with clear_path. Buildings
        within clear_building, water (polygons and the surface raster), venue / hero pads, and a junction node of
        the street network within `junction` metres. need_grass also wants the surface raster to say grass."""
        import shapely
        b = self.base
        n = len(p2)
        bad = np.zeros(n, dtype=bool)
        if not n:
            return bad
        pts = shapely.points(p2)
        if b.way_tree is not None:
            reach = self.max_half + max(clear_road, clear_path, clear_driveway or 0.0)
            qi, ti = b.way_tree.query(pts, predicate="dwithin", distance=reach)
            if len(qi):
                d = shapely.distance(pts[qi], b.way_arr[ti])
                clear = np.where(b.way_is_road[ti], clear_road, clear_path if paths else -1.0e9)
                if clear_driveway is not None:
                    clear = np.where(self.way_minor[ti], clear_driveway, clear)
                if own_way is not None:
                    clear = np.where(ti == own_way, own_clear, clear)
                hit = (d < b.way_width[ti] / 2 + clear) & ~b.way_tunnel[ti]
                bad[qi[hit]] = True
        if self.bld_tree is not None and clear_building >= 0.0:
            qi, _ = self.bld_tree.query(pts, predicate="dwithin", distance=clear_building)
            bad[qi] = True
        if b.keep_tree is not None:
            qi, _ = b.keep_tree.query(pts, predicate="intersects")
            bad[qi] = True
        if b.water_tree is not None:
            qi, _ = b.water_tree.query(pts, predicate="intersects")
            bad[qi] = True
        surf = self.surface_at(p2)
        if surf is not None:
            bad |= surf == SURFACE_WATER
            if need_grass:
                # The terrain paints woodland floor as hardpack: fine for a tree where `bare_ok` says so.
                ok = surf == SURFACE_GRASS
                if bare_ok is not None:
                    ok |= bare_ok & (surf == SURFACE_HARDPACK)
                bad |= ~ok
        if junction > 0.0 and self.junction_tree is not None:
            qi, _ = self.junction_tree.query(pts, predicate="dwithin", distance=junction)
            bad[qi] = True
        return bad

    def ground_y(self, p2: np.ndarray, sink: float = 0.0, radius: float = 0.0) -> np.ndarray:
        """Height of the terrain under each point, lowered by `sink` and by the fall across `radius`."""
        y = self.base.y(p2)
        if radius > 0.0 and len(p2):
            e = 1.0
            gx = (self.base.y(p2 + [e, 0.0]) - self.base.y(p2 - [e, 0.0])) / (2 * e)
            gz = (self.base.y(p2 + [0.0, e]) - self.base.y(p2 - [0.0, e])) / (2 * e)
            y = y - np.minimum(np.hypot(gx, gz), 1.0) * radius
        return y - sink


def way_rank(w: dict) -> float:
    hw = w["hw"]
    if hw.endswith("_link"):
        return ROAD_RANK.get(hw[:-5], 0) - 0.5
    return float(ROAD_RANK.get(hw, 0))


def _along(pts: np.ndarray, s: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Points and unit directions at arc lengths `s` of a polyline (N, 2)."""
    seg = pts[1:] - pts[:-1]
    ln = np.hypot(seg[:, 0], seg[:, 1])
    cum = np.concatenate([[0.0], np.cumsum(ln)])
    k = np.clip(np.searchsorted(cum, s, side="right") - 1, 0, len(seg) - 1)
    t = (s - cum[k]) / np.maximum(ln[k], 1e-9)
    d = seg[k] / np.maximum(ln[k], 1e-9)[:, None]
    return pts[k] + seg[k] * t[:, None], d


def _length(pts: np.ndarray) -> float:
    d = pts[1:] - pts[:-1]
    return float(np.hypot(d[:, 0], d[:, 1]).sum())


def _yaw_of_x(dx, dz) -> np.ndarray:
    """Yaw (degrees, 0..360) that turns local +X to the x/z direction (dx, dz)."""
    return np.degrees(np.arctan2(-np.asarray(dz), np.asarray(dx))) % 360.0


def _yaw_of_z(nx, nz) -> np.ndarray:
    """Yaw that turns local +Z to the x/z direction (nx, nz)."""
    return np.degrees(np.arctan2(np.asarray(nx), np.asarray(nz))) % 360.0


def _empty() -> dict:
    return {"x": np.zeros(0), "z": np.zeros(0), "kind": np.zeros(0, dtype=np.int64), "yaw": np.zeros(0),
            "scale": np.zeros(0), "var": np.zeros(0, dtype=np.int64), "prio": np.zeros(0, dtype=np.int64),
            "rank": np.zeros(0, dtype=np.int64), "src": np.zeros(0, dtype=np.int64)}


SRC = ("osm_tree", "osm_tree_row", "osm_lamp", "osm_sign", "street_light", "sign", "street_tree", "roadside_tree",
       "scatter")
SRC_ID = {s: i for i, s in enumerate(SRC)}
# Placement order of the overlap pass: earlier sources keep their spot.
SRC_RANK = {"osm_lamp": 0, "street_light": 1, "osm_sign": 2, "sign": 3, "osm_tree": 4, "osm_tree_row": 5,
            "street_tree": 6, "roadside_tree": 7, "scatter": 8}


def _points(x, z, kind, yaw, scale, var, prio, src: str) -> dict:
    n = len(x)

    def arr(v, dt):
        return np.broadcast_to(np.asarray(v, dtype=dt), (n,)).copy()
    return {"x": arr(x, np.float64), "z": arr(z, np.float64), "kind": arr(kind, np.int64), "yaw": arr(yaw, np.float64),
            "scale": arr(scale, np.float64), "var": arr(var, np.int64), "prio": arr(prio, np.int64),
            "rank": arr(SRC_RANK[src], np.int64), "src": arr(SRC_ID[src], np.int64)}


def _concat(parts: list[dict]) -> dict:
    parts = [p for p in parts if len(p["x"])]
    if not parts:
        return _empty()
    return {k: np.concatenate([p[k] for p in parts]) for k in parts[0]}


def _take(p: dict, mask) -> dict:
    return {k: v[mask] for k, v in p.items()}


def _tree_scale(kind: str, u: np.ndarray) -> np.ndarray:
    lo, hi = SCALE[kind]
    return lo + (hi - lo) * u


# --------------------------------------------------------------- generators --
def osm_trees(world: DressWorld, key) -> dict:
    """Mapped natural=tree nodes: always shown (priority 0)."""
    tree = world._pt_tree["trees"]
    if tree is None:
        return _empty()
    idx = np.sort(tree.query(world.base.chunk_box(key)))
    if not len(idx):
        return _empty()
    items = [world.trees[i] for i in idx]
    p2 = np.array([[t["x"], t["z"]] for t in items], dtype=np.float64)
    ids = np.array([t["id"] for t in items], dtype=np.int64)
    seed = world.dc["seed"]
    street = world.is_urban(p2)
    kind = np.where(street, pick_species(MIX["street"], hash01(seed, 11, ids)), pick_species(MIX["park"], hash01(seed, 11, ids)))
    given = np.array([t.get("kind", -1) for t in items], dtype=np.int64)
    kind = np.where(given >= 0, given, kind)
    bad = world.blocked(p2, clear_road=0.3, clear_path=0.1, clear_building=0.6, clear_driveway=0.2)
    out = _points(p2[:, 0], p2[:, 1], kind, hash01(seed, 12, ids) * 360.0, _tree_scale("osm", hash01(seed, 13, ids)),
                  (hash01(seed, 14, ids) * 256).astype(np.int64), 0, "osm_tree")
    return _take(out, ~bad)


def tree_rows(world: DressWorld, key) -> dict:
    tree = world._line_tree["tree_rows"]
    if tree is None:
        return _empty()
    seed, tc = world.dc["seed"], world.dc["tree"]
    parts = []
    for i in np.sort(tree.query(world.base.chunk_box(key, 1.0))):
        row = world.tree_rows[i]
        pts = np.asarray(row["pts"], dtype=np.float64)
        total = _length(pts)
        n = int(total // tc["row_spacing_m"]) + 1
        if total < 2.0:
            continue
        s = (np.arange(n) + 0.5) * (total / n)
        p, _ = _along(pts, s)
        k = np.arange(n)
        rid = int(row["id"])
        kind = int(pick_species(MIX["row"], hash01(seed, 21, rid)))          # one species per row
        parts.append(_points(p[:, 0], p[:, 1], kind, hash01(seed, 22, rid, k) * 360.0,
                             _tree_scale("row", hash01(seed, 23, rid, k)), (hash01(seed, 24, rid, k) * 256).astype(np.int64),
                             (hash01(seed, 25, rid, k) * 70).astype(np.int64), "osm_tree_row"))
    out = _concat(parts)
    if not len(out["x"]):
        return out
    out = _take(out, _in_chunk(world, key, out["x"], out["z"]))
    p2 = np.column_stack([out["x"], out["z"]]).reshape(-1, 2)
    bad = world.blocked(p2, clear_road=tc["clear_road_m"], clear_path=0.3, clear_building=tc["clear_building_m"],
                        clear_driveway=tc["clear_driveway_m"])
    return _take(out, ~bad)


def _chunk_ways(world: DressWorld, key, grow: float) -> np.ndarray:
    b = world.base
    if b.way_tree is None:
        return np.zeros(0, dtype=np.int64)
    return np.sort(b.way_tree.query(b.chunk_box(key, grow)))


def _in_chunk(world: DressWorld, key, x, z) -> np.ndarray:
    x0, z0 = world.base.chunk_origin(*key)
    return (x >= x0) & (x < x0 + world.size) & (z >= z0) & (z < z0 + world.size)


def street_lights(world: DressWorld, key) -> dict:
    """Poles behind the kerb at a regular spacing, staggered left / right; the arm points at the road."""
    b, lc, seed = world.base, world.dc["lights"], world.dc["seed"]
    parts = []
    for i in _chunk_ways(world, key, 12.0):
        w = b.ways[i]
        hw = w["hw"][:-5] if w["hw"].endswith("_link") else w["hw"]
        if w["kind"] != "road" or hw not in lc["spacing_m"] or w["roundabout"] or world.way_bridge[i] \
                or b.way_tunnel[i] or world.way_minor[i]:
            continue
        lit = w["tags"].get("lit")
        if lit == "no":
            continue
        need_lit = hw in ("service", "motorway")
        if need_lit and lit not in ("yes", "24/7", "automatic"):
            continue
        pts = w["pts"]
        total = _length(pts)
        spacing = float(lc["spacing_m"][hw])
        n = int(total // spacing)
        wid = int(w["id"])
        if n < 1:
            if total < spacing * 0.45 or hash01(seed, 31, wid) > total / spacing:
                continue
            n = 1
        s = (np.arange(n) + 0.5) * (total / n)
        p, d = _along(pts, s)
        right = np.column_stack([-d[:, 1], d[:, 0]])
        both = w["width"] >= lc["both_sides_from_width_m"]
        first = 1.0 if hash01(seed, 32, wid) < 0.5 else -1.0
        sides = [first * np.where(np.arange(n) % 2 == 0, 1.0, -1.0)]
        if both:
            sides.append(-sides[0])
        for side in sides:
            off = w["width"] / 2 + lc["kerb_offset_m"]
            q = p + right * (side * off)[:, None]
            keep = _in_chunk(world, key, q[:, 0], q[:, 1])
            if lit not in ("yes", "24/7", "automatic"):
                keep &= world.is_urban(q) if keep.any() else keep
            if not keep.any():
                continue
            q, dd, sd, kk = q[keep], d[keep], side[keep], np.arange(n)[keep]
            bad = world.blocked(q, clear_road=0.25, clear_path=-0.2, clear_building=lc["clear_building_m"],
                                clear_driveway=0.6, own_way=int(i), own_clear=lc["kerb_offset_m"] - 0.15,
                                junction=world.dc["junction_clear_m"] * 0.6, paths=False)
            arm = -right[keep] * sd[:, None]                      # toward the centre-line
            del dd
            scale = 0.82 if world.way_rank[i] <= 2 else (1.0 if world.way_rank[i] < 5 else 1.15)
            pr = (hash01(seed, 33, wid, kk, (sd > 0).astype(np.int64)) * 128).astype(np.int64)
            parts.append(_take(_points(q[:, 0], q[:, 1], KIND_ID["light"], _yaw_of_x(arm[:, 0], arm[:, 1]), scale, 0, pr,
                                       "street_light"), ~bad))
    return _concat(parts)


def osm_lamps(world: DressWorld, key) -> dict:
    """Mapped highway=street_lamp nodes; the arm points at the nearest road."""
    import shapely
    tree = world._pt_tree["lamps"]
    if tree is None:
        return _empty()
    idx = np.sort(tree.query(world.base.chunk_box(key)))
    if not len(idx):
        return _empty()
    b = world.base
    p2 = np.array([[world.lamps[i]["x"], world.lamps[i]["z"]] for i in idx], dtype=np.float64)
    ids = np.array([world.lamps[i]["id"] for i in idx], dtype=np.int64)
    yaw = hash01(world.dc["seed"], 35, ids) * 360.0
    if b.way_tree is not None:
        pts = shapely.points(p2)
        roads_only = np.where(b.way_is_road)[0]
        if len(roads_only):
            sub = shapely.STRtree(b.way_arr[roads_only])
            near = sub.nearest(pts)
            foot = shapely.get_coordinates(shapely.line_interpolate_point(
                b.way_arr[roads_only][near], shapely.line_locate_point(b.way_arr[roads_only][near], pts)))
            v = foot - p2
            ok = np.hypot(v[:, 0], v[:, 1]) > 0.05
            yaw = np.where(ok, _yaw_of_x(v[:, 0], v[:, 1]), yaw)
    bad = world.blocked(p2, clear_road=0.05, clear_path=-0.3, clear_building=0.3, paths=False)
    return _take(_points(p2[:, 0], p2[:, 1], KIND_ID["light"], yaw, 0.9, 0, 0, "osm_lamp"), ~bad)


def _sign_at(world: DressWorld, i: int, s: float, direction: int) -> tuple[np.ndarray, float]:
    """Sign position and yaw for traffic on way i moving in `direction` (+1 = point order) at arc length s."""
    w = world.base.ways[i]
    p, d = _along(w["pts"], np.array([s]))
    d = d[0] * direction
    left = np.array([d[1], -d[0]])                                 # left of the travel direction (drive on the left)
    q = p[0] + left * (w["width"] / 2 + world.dc["signs"]["edge_offset_m"])
    return q, float(_yaw_of_z(-d[0], -d[1]))                        # the face looks at the approaching traffic


def signs(world: DressWorld, key) -> dict:
    """Mapped give-way / stop / speed signs, plus give-way signs where a minor street meets a bigger road and
    speed signs on a share of the collector roads."""
    b, sc, seed = world.base, world.dc["signs"], world.dc["seed"]
    xs, zs, yaws, faces, srcs = [], [], [], [], []
    box = b.chunk_box(key, 25.0)
    mapped_nodes = set()
    tree = world._pt_tree["signs"]
    if tree is not None:
        for k in np.sort(tree.query(box)):
            sg = world.signs[k]
            face = SIGN_FACES.get(sg["face"])
            if face is None:
                continue
            hit = world.node_way.get(sg.get("node"))
            if hit is None:                                         # not on a way: stand where it is mapped
                near = _nearest_road(world, sg["x"], sg["z"])
                if near is None:
                    continue
                i, s_at = near
                direction = 1
                q, yaw = _sign_at(world, i, s_at, direction)
            else:
                i, j = hit
                w = b.ways[i]
                seg = np.hypot(*(w["pts"][1:] - w["pts"][:-1]).T)
                s_at = float(seg[:j].sum())
                total = float(seg.sum())
                dirn = sg.get("direction")
                if dirn in ("forward", "backward"):
                    direction = 1 if dirn == "forward" else -1
                else:                                               # facing the nearer end of the way
                    direction = 1 if s_at > total / 2 else -1
                q, yaw = _sign_at(world, i, min(max(s_at, 0.5), total - 0.5), direction)
                mapped_nodes.add((i, direction))
            xs.append(q[0]); zs.append(q[1]); yaws.append(yaw); faces.append(face); srcs.append("osm_sign")
    for i in _chunk_ways(world, key, 25.0):
        w = b.ways[i]
        if w["kind"] != "road" or world.way_minor[i] or b.way_tunnel[i] or world.way_bridge[i] or w["roundabout"]:
            continue
        wid = int(w["id"])
        total = _length(w["pts"])
        rank = world.way_rank[i]
        oneway = bool(w["rec"].get("oneway"))
        # Minor way ending at a junction with a bigger road.
        if total > 25.0 and rank <= 3:
            for end, direction in ((len(w["ids"]) - 1, 1), (0, -1)):
                if oneway and direction < 0:
                    continue
                nid = w["ids"][end]
                others = [world.way_rank[o] for o, _, _ in world.node_use.get(nid, ()) if o != i]
                if nid not in world.junction_ids or not others or max(others) < rank + 1 or (i, direction) in mapped_nodes:
                    continue
                u = float(hash01(seed, 41, wid, end))
                if u >= sc["give_way_share"] + sc["stop_share"]:
                    continue
                face = SIGN_FACES["stop"] if u < sc["stop_share"] else SIGN_FACES["give_way"]
                back = world.dc["sign_junction_back_m"] + max(b.way_width[o] for o, _, _ in world.node_use[nid]) / 2
                s_at = total - back if direction > 0 else back
                q, yaw = _sign_at(world, int(i), s_at, direction)
                xs.append(q[0]); zs.append(q[1]); yaws.append(yaw); faces.append(face); srcs.append("sign")
        if rank >= 3 and w["hw"] != "motorway" and total >= sc["speed_min_way_m"] \
                and float(hash01(seed, 42, wid)) < sc["speed_share"]:
            kmh = int(w["rec"].get("maxspeed_kmh", 50))
            face = SIGN_FACES.get(min((40, 50, 60, 70, 80, 100), key=lambda v: abs(v - kmh)))
            for direction in ((1,) if oneway else (1, -1)):
                s_at = sc["speed_from_start_m"] if direction > 0 else total - sc["speed_from_start_m"]
                q, yaw = _sign_at(world, int(i), s_at, direction)
                xs.append(q[0]); zs.append(q[1]); yaws.append(yaw); faces.append(face); srcs.append("sign")
    if not xs:
        return _empty()
    x, z = np.array(xs), np.array(zs)
    parts = []
    for src in ("osm_sign", "sign"):
        m = np.array([s == src for s in srcs]) & _in_chunk(world, key, x, z)
        if m.any():
            parts.append(_points(x[m], z[m], KIND_ID["sign"], np.array(yaws)[m], 1.0, np.array(faces)[m], 0, src))
    out = _concat(parts)
    if not len(out["x"]):
        return out
    p2 = np.column_stack([out["x"], out["z"]])
    bad = world.blocked(p2, clear_road=0.3, clear_path=-0.3, clear_building=0.4, clear_driveway=0.3, paths=False)
    return _take(out, ~bad)


def _nearest_road(world: DressWorld, x: float, z: float, reach: float = 15.0):
    import shapely
    from shapely.geometry import Point
    b = world.base
    if b.way_tree is None:
        return None
    pt = Point(x, z)
    idx = b.way_tree.query(pt, predicate="dwithin", distance=reach)
    idx = idx[b.way_is_road[idx]] if len(idx) else idx
    if not len(idx):
        return None
    d = shapely.distance(pt, b.way_arr[idx])
    i = int(idx[int(np.argmin(d))])
    return i, float(shapely.line_locate_point(b.way_arr[i], pt))


def street_trees(world: DressWorld, key) -> dict:
    """Trees in the verge of urban streets (one species per street) and gums beside rural roads."""
    b, sc, tc, seed = world.base, world.dc["street_trees"], world.dc["tree"], world.dc["seed"]
    rcf = b.roads_cfg
    parts = []
    for i in _chunk_ways(world, key, 14.0):
        w = b.ways[i]
        if w["kind"] != "road" or w["hw"] not in sc["classes"] or w["roundabout"] or world.way_bridge[i] \
                or b.way_tunnel[i]:
            continue
        wid = int(w["id"])
        pts = w["pts"]
        total = _length(pts)
        if total < 12.0:
            continue
        arterial = world.way_rank[i] >= 4
        for side_i, side in enumerate((-1.0, 1.0)):                # -1 = left of the point order
            # Urban verge slots.
            spacing = sc["arterial_spacing_m"] if arterial else sc["spacing_m"]
            n = max(1, int(total // spacing))
            k = np.arange(n)
            s = (k + 0.5 + (hash01(seed, 51, wid, side_i, k) - 0.5) * 0.3) * (total / n)
            p, d = _along(pts, s)
            right = np.column_stack([-d[:, 1], d[:, 0]])
            has_path = bool(w["sidewalk"][side_i])
            if w["kerbed"] or has_path:
                off = rcf["kerb_width_m"] + (rcf["verge_width_m"] / 2 if has_path else sc["verge_offset_m"])
            else:
                off = sc["unkerbed_offset_m"]
            q = p + right * (side * (w["width"] / 2 + off))
            keep = _in_chunk(world, key, q[:, 0], q[:, 1])
            if keep.any():
                urban = world.is_urban(q)
                bare = float(hash01(seed, 52, wid)) < sc["bare_street_share"]
                fill = sc["fill"][0] + (sc["fill"][1] - sc["fill"][0]) * float(hash01(seed, 53, wid))
                m = keep & urban & (hash01(seed, 54, wid, side_i, k) < (0.0 if bare else fill))
                if m.any():
                    kind = int(pick_species(MIX["arterial" if arterial else "street"], hash01(seed, 55, wid)))
                    bad = world.blocked(q[m], clear_road=tc["clear_road_m"], clear_path=0.25,
                                        clear_building=tc["clear_building_m"], clear_driveway=tc["clear_driveway_m"],
                                        own_way=int(i), own_clear=off - 0.2, junction=world.dc["junction_clear_m"])
                    kk = k[m]
                    parts.append(_take(_points(
                        q[m, 0], q[m, 1], kind, hash01(seed, 56, wid, side_i, kk) * 360.0,
                        _tree_scale("arterial" if arterial else "street", 0.25 + 0.75 * hash01(seed, 57, wid, side_i, kk)
                                    * float(0.5 + 0.5 * hash01(seed, 58, wid))),
                        (hash01(seed, 59, wid, side_i, kk) * 256).astype(np.int64),
                        (hash01(seed, 60, wid, side_i, kk) * 256).astype(np.int64), "street_tree"), ~bad))
            # Rural roadside gums, in clumps.
            spacing = sc["rural_spacing_m"]
            n = max(1, int(total // spacing))
            k = np.arange(n)
            s = (k + hash01(seed, 61, wid, side_i, k)) * (total / n)
            p, d = _along(pts, np.minimum(s, total))
            right = np.column_stack([-d[:, 1], d[:, 0]])
            lo, hi = sc["rural_offset_m"]
            off_r = lo + (hi - lo) * hash01(seed, 62, wid, side_i, k)
            q = p + right * (side * (w["width"] / 2 + off_r))[:, None]
            keep = _in_chunk(world, key, q[:, 0], q[:, 1])
            if keep.any():
                clump = value_noise(q[:, 0], q[:, 1], 90.0, seed + 7)
                gq = world.ground_of(q)
                m = keep & ~world.is_urban(q, gq) & (gq != GROUND_ORDER.index("none")) \
                    & (hash01(seed, 63, wid, side_i, k) < sc["rural_fill"] * 2.0 * clump)
                if m.any():
                    kk = k[m]
                    bad = world.blocked(q[m], clear_road=2.5, clear_path=tc["clear_path_m"],
                                        clear_building=tc["clear_building_m"] + 1.0, junction=world.dc["junction_clear_m"],
                                        need_grass=True, bare_ok=gq[m] == GROUND_ORDER.index("wood"))
                    parts.append(_take(_points(
                        q[m, 0], q[m, 1], pick_species(MIX["roadside"], hash01(seed, 64, wid, side_i, kk)),
                        hash01(seed, 65, wid, side_i, kk) * 360.0, _tree_scale("roadside", hash01(seed, 66, wid, side_i, kk)),
                        (hash01(seed, 67, wid, side_i, kk) * 256).astype(np.int64),
                        (hash01(seed, 68, wid, side_i, kk) * 256).astype(np.int64), "roadside_tree"), ~bad))
    return _concat(parts)


def scatter(world: DressWorld, key) -> dict:
    """Trees by ground type on a jittered global grid: woods, parks, back yards, paddocks."""
    sc, seed = world.dc["scatter"], world.dc["seed"]
    g = float(sc["grid_m"])
    x0, z0 = world.base.chunk_origin(*key)
    i0, i1 = int(math.ceil((x0 + world.half) / g - 0.5)), int(math.ceil((x0 + world.size + world.half) / g - 0.5))
    j0, j1 = int(math.ceil((z0 + world.half) / g - 0.5)), int(math.ceil((z0 + world.size + world.half) / g - 0.5))
    ii, jj = np.meshgrid(np.arange(i0, i1), np.arange(j0, j1))
    ii, jj = ii.ravel(), jj.ravel()
    # Jitter stays inside the cell, so a tree belongs to exactly one chunk.
    x = (ii + 0.5 + (hash01(seed, 71, ii, jj) - 0.5) * 0.86) * g - world.half
    z = (jj + 0.5 + (hash01(seed, 72, ii, jj) - 0.5) * 0.86) * g - world.half
    keep = _in_chunk(world, key, x, z)
    ii, jj, x, z = ii[keep], jj[keep], x[keep], z[keep]
    p2 = np.column_stack([x, z])
    ground = world.ground_of(p2)
    names = list(GROUND_ORDER) + ["rural"]
    open_ground = ground >= names.index("farm")
    if open_ground.any():                                          # unmapped estates get the yard trees of housing
        built = world.near_building(p2[open_ground], float(world.dc["urban_building_reach_m"]))
        idx = np.where(open_ground)[0][built]
        ground[idx] = names.index("residential")
    per_cell = np.zeros(len(names))
    for t, v in sc["per_ha"].items():
        per_cell[names.index(t)] = v * g * g / 10000.0
    prob = per_cell[ground]
    rural = (ground == names.index("rural")) | (ground == names.index("farm"))
    if rural.any():
        clump = value_noise(x[rural], z[rural], sc["clump_m"], seed + 3)
        prob[rural] *= np.clip((clump - 0.42) * 6.0, 0.0, 3.2)
    wood = ground == names.index("wood")
    if wood.any():
        prob[wood] *= 0.55 + 0.9 * value_noise(x[wood], z[wood], 60.0, seed + 5)
    m = hash01(seed, 73, ii, jj) < prob
    if not m.any():
        return _empty()
    ii, jj, p2, ground = ii[m], jj[m], p2[m], ground[m]
    bad = world.blocked(p2, clear_road=sc["clear_road_m"], clear_path=sc["clear_path_m"],
                        clear_building=sc["clear_building_m"], need_grass=True,
                        bare_ok=np.isin(ground, [names.index("wood"), names.index("scrub")]))
    ii, jj, p2, ground = ii[~bad], jj[~bad], p2[~bad], ground[~bad]
    n = len(ii)
    kind = np.zeros(n, dtype=np.int64)
    scale = np.ones(n)
    u, v = hash01(seed, 74, ii, jj), hash01(seed, 75, ii, jj)
    for gi in np.unique(ground):
        sel = ground == gi
        kind[sel] = pick_species(MIX[names[gi]], u[sel])
        scale[sel] = _tree_scale(names[gi], v[sel])
    return _points(p2[:, 0], p2[:, 1], kind, hash01(seed, 76, ii, jj) * 360.0, scale,
                   (hash01(seed, 77, ii, jj) * 256).astype(np.int64), (hash01(seed, 78, ii, jj) * 256).astype(np.int64),
                   "scatter")


def fences(world: DressWorld, key) -> dict:
    """barrier=fence ways cut into panels of at most `panel_m`. -> {"x", "z", "yaw", "len", "y0", "y1", "kind"}"""
    import shapely
    tree = world._line_tree["fences"]
    out = {k: [] for k in ("x", "z", "dx", "dz", "len", "kind", "ord")}
    if tree is not None:
        fc = world.dc["fence"]
        for i in np.sort(tree.query(world.base.chunk_box(key, 2.0))):
            f = world.fences[i]
            pts = np.asarray(f["pts"], dtype=np.float64)
            seg = pts[1:] - pts[:-1]
            ln = np.hypot(seg[:, 0], seg[:, 1])
            for j in np.where(ln >= fc["min_segment_m"])[0]:
                n = int(math.ceil(ln[j] / fc["panel_m"]))
                t = (np.arange(n) + 0.5) / n
                c = pts[j] + seg[j] * t[:, None]
                out["x"].append(c[:, 0]); out["z"].append(c[:, 1])
                out["dx"].append(np.full(n, seg[j, 0] / ln[j])); out["dz"].append(np.full(n, seg[j, 1] / ln[j]))
                out["len"].append(np.full(n, ln[j] / n))
                out["kind"].append(np.full(n, f.get("kind", -1), dtype=np.int64))
                out["ord"].append(hash_u64(int(f["id"]), int(j), np.arange(n)))
    if not out["x"]:
        return {k: np.zeros(0) for k in ("x", "z", "yaw", "len", "y", "pitch", "kind")}
    o = {k: np.concatenate(v) for k, v in out.items()}
    keep = _in_chunk(world, key, o["x"], o["z"])
    o = {k: v[keep] for k, v in o.items()}
    p2 = np.column_stack([o["x"], o["z"]])
    b = world.base
    bad = world.blocked(p2, clear_road=world.dc["fence"]["clear_road_m"], clear_path=-0.2, clear_building=-1.0, paths=False)
    if world.bld_tree is not None and len(p2):                        # touching a wall is fine, standing inside is not
        qi, _ = world.bld_tree.query(shapely.points(p2), predicate="within")
        bad[qi] = True
    o = {k: v[~bad] for k, v in o.items()}
    p2 = p2[~bad]
    half = o["len"][:, None] / 2 * np.column_stack([o["dx"], o["dz"]])
    y0, y1 = world.base.y(p2 - half), world.base.y(p2 + half)
    kind = o["kind"].astype(np.int64)
    if (kind < 0).any():                                          # untagged: solid panels in housing, wire elsewhere
        res = world.ground_of(p2) == GROUND_ORDER.index("residential")
        kind = np.where(kind >= 0, kind, np.where(res, KIND_ID["fence_panel"], KIND_ID["fence_wire"]))
    order = np.argsort(o["ord"], kind="stable")
    res = {"x": o["x"], "z": o["z"], "yaw": _yaw_of_x(o["dx"], o["dz"]), "len": o["len"], "y": (y0 + y1) / 2,
           "pitch": np.degrees(np.arctan2(y1 - y0, np.maximum(o["len"], 1e-6))), "kind": kind}
    res = {k: v[order] for k, v in res.items()}
    cap = int(world.dc["max_fence_panels_per_chunk"])
    return {k: v[:cap] for k, v in res.items()}


# ------------------------------------------------------------------ assembly --
RADIUS = {0: 1.6, 1: 1.6, 2: 1.4, 3: 0.9, 4: 0.5}


def resolve_overlaps(pts: dict, tree_gap: float, light_gap: float) -> np.ndarray:
    """Greedy keep mask: sources in SRC_RANK order, then priority. Two objects keep the sum of their radii apart
    (trees: tree_gap between trunks, lights: light_gap between poles)."""
    n = len(pts["x"])
    keep = np.zeros(n, dtype=bool)
    if not n:
        return keep
    order = np.lexsort((pts["z"], pts["x"], pts["prio"], pts["rank"]))
    cell = max(tree_gap, 4.0)
    grid: dict[tuple[int, int], list[int]] = {}
    lights: dict[tuple[int, int], list[int]] = {}
    lcell = max(light_gap, 1.0)
    x, z, kind = pts["x"], pts["z"], pts["kind"]
    for i in order:
        k = int(kind[i])
        cx, cz = int(x[i] // cell), int(z[i] // cell)
        ok = True
        for ax in (cx - 1, cx, cx + 1):
            for az in (cz - 1, cz, cz + 1):
                for j in grid.get((ax, az), ()):
                    kj = int(kind[j])
                    need = tree_gap if (k in TREE_KINDS and kj in TREE_KINDS) else RADIUS[k] + RADIUS[kj]
                    if (x[i] - x[j]) ** 2 + (z[i] - z[j]) ** 2 < need * need:
                        ok = False
                        break
                if not ok:
                    break
            if not ok:
                break
        if ok and k == 3:
            lx, lz = int(x[i] // lcell), int(z[i] // lcell)
            for ax in (lx - 1, lx, lx + 1):
                for az in (lz - 1, lz, lz + 1):
                    for j in lights.get((ax, az), ()):
                        if (x[i] - x[j]) ** 2 + (z[i] - z[j]) ** 2 < light_gap * light_gap:
                            ok = False
            if ok:
                lights.setdefault((lx, lz), []).append(i)
        if ok:
            keep[i] = True
            grid.setdefault((cx, cz), []).append(i)
    return keep


GENERATORS = (osm_lamps, street_lights, signs, osm_trees, tree_rows, street_trees, scatter)


def generate_chunk(world: DressWorld, key) -> dict:
    """-> {"points": dict of arrays (with "y"), "fences": dict of arrays, "stats": Counter}"""
    dc = world.dc
    stats = Counter()
    pts = _concat([g(world, key) for g in GENERATORS])
    stats["candidates"] = len(pts["x"])
    keep = resolve_overlaps(pts, dc["tree"]["min_gap_m"], dc["lights"]["min_gap_m"])
    stats["dropped_overlap"] = int((~keep).sum())
    pts = _take(pts, keep)
    # Per-chunk cap on trees: lowest priority goes first.
    is_tree = np.isin(pts["kind"], TREE_KINDS)
    cap = int(dc["max_trees_per_chunk"])
    if int(is_tree.sum()) > cap:
        idx = np.where(is_tree)[0]
        order = idx[np.lexsort((pts["z"][idx], pts["x"][idx], pts["prio"][idx]))]
        drop = np.zeros(len(pts["x"]), dtype=bool)
        drop[order[cap:]] = True
        stats["dropped_cap"] = int(drop.sum())
        pts = _take(pts, ~drop)
        is_tree = np.isin(pts["kind"], TREE_KINDS)
    p2 = np.column_stack([pts["x"], pts["z"]]) if len(pts["x"]) else np.zeros((0, 2))
    y = world.ground_y(p2) if len(p2) else np.zeros(0)
    if is_tree.any():
        y[is_tree] = world.ground_y(p2[is_tree], dc["tree"]["sink_m"], 0.35)
    if (~is_tree).any():
        y[~is_tree] = world.ground_y(p2[~is_tree], 0.03, 0.12)
    pts["y"] = y
    for s, c in zip(*np.unique(pts["src"], return_counts=True)):
        stats["src_" + SRC[int(s)]] = int(c)
    fen = fences(world, key)
    return {"points": pts, "fences": fen, "stats": stats}


def encode_chunk(gen: dict, origin: tuple[float, float], size: float) -> tuple[bytes, dict]:
    """-> (file bytes, {kind name: count})."""
    pts, fen = gen["points"], gen["fences"]
    ys = np.concatenate([pts["y"], fen["y"]]) if len(pts["x"]) + len(fen["x"]) else np.zeros(1)
    y_base = float(np.float32(math.floor(float(ys.min()) * 100.0) / 100.0 - 0.5))
    x0, z0 = origin

    def q16(v, lo, span):
        return np.clip(np.rint((v - lo) / span * 65535.0), 0, 65535).astype("<u2")

    def qy(v):
        return np.clip(np.rint((v - y_base) * 100.0), 0, 65535).astype("<u2")

    blocks, table, counts = [], [], {}
    for kid, (name, layout) in KINDS.items():
        if layout == 0:
            m = pts["kind"] == kid
            n = int(m.sum())
            if not n:
                continue
            sub = {k: v[m] for k, v in pts.items()}
            order = np.lexsort((sub["z"], sub["x"], sub["prio"]))
            rec = np.zeros(n, dtype=[("x", "<u2"), ("z", "<u2"), ("y", "<u2"), ("yaw", "u1"), ("scale", "u1"),
                                     ("var", "u1"), ("prio", "u1")])
            rec["x"], rec["z"], rec["y"] = q16(sub["x"], x0, size)[order], q16(sub["z"], z0, size)[order], qy(sub["y"])[order]
            rec["yaw"] = (np.rint(sub["yaw"][order] / 360.0 * 256.0).astype(np.int64) % 256).astype("u1")
            rec["scale"] = np.clip(np.rint((sub["scale"][order] - 0.4) / 1.6 * 255.0), 0, 255).astype("u1")
            rec["var"] = np.clip(sub["var"][order], 0, 255).astype("u1")
            rec["prio"] = np.clip(sub["prio"][order], 0, 255).astype("u1")
        else:
            m = fen["kind"] == kid
            n = int(m.sum())
            if not n:
                continue
            sub = {k: v[m] for k, v in fen.items()}
            rec = np.zeros(n, dtype=[("x", "<u2"), ("z", "<u2"), ("y", "<u2"), ("yaw", "<u2"), ("len", "u1"), ("pitch", "i1")])
            rec["x"], rec["z"], rec["y"] = q16(sub["x"], x0, size), q16(sub["z"], z0, size), qy(sub["y"])
            rec["yaw"] = (np.rint(sub["yaw"] / 360.0 * 65536.0).astype(np.int64) % 65536).astype("<u2")
            rec["len"] = np.clip(np.rint(sub["len"] / 0.0125), 1, 255).astype("u1")
            rec["pitch"] = np.clip(np.rint(sub["pitch"] / 0.5), -127, 127).astype("i1")
        assert rec.dtype.itemsize == RECORD_BYTES
        blocks.append(rec.tobytes())
        table.append(TABLE.pack(kid, layout, 0, n))
        counts[name] = n
    total = sum(counts.values())
    data = HEADER.pack(MAGIC, FORMAT_VERSION, len(table), y_base, total) + b"".join(table) + b"".join(blocks)
    return data, counts


def decode_chunk(data: bytes, origin: tuple[float, float] = (0.0, 0.0), size: float = 1000.0) -> dict:
    """Inverse of encode_chunk (tests, --verify): {kind name: dict of arrays in world units}."""
    magic, version, n_kinds, y_base, total = HEADER.unpack_from(data, 0)
    if magic != MAGIC or version != FORMAT_VERSION:
        raise ValueError("not a dressing chunk")
    at = HEADER.size
    table = []
    for _ in range(n_kinds):
        table.append(TABLE.unpack_from(data, at))
        at += TABLE.size
    out = {}
    seen = 0
    for kid, layout, _, n in table:
        name = KINDS[kid][0]
        if layout == 0:
            rec = np.frombuffer(data, dtype=[("x", "<u2"), ("z", "<u2"), ("y", "<u2"), ("yaw", "u1"), ("scale", "u1"),
                                             ("var", "u1"), ("prio", "u1")], count=n, offset=at)
            out[name] = {"x": origin[0] + rec["x"] / 65535.0 * size, "z": origin[1] + rec["z"] / 65535.0 * size,
                         "y": y_base + rec["y"] * 0.01, "yaw": rec["yaw"] * (360.0 / 256.0),
                         "scale": 0.4 + rec["scale"] / 255.0 * 1.6, "var": rec["var"].astype(np.int64),
                         "prio": rec["prio"].astype(np.int64)}
        else:
            rec = np.frombuffer(data, dtype=[("x", "<u2"), ("z", "<u2"), ("y", "<u2"), ("yaw", "<u2"), ("len", "u1"),
                                             ("pitch", "i1")], count=n, offset=at)
            out[name] = {"x": origin[0] + rec["x"] / 65535.0 * size, "z": origin[1] + rec["z"] / 65535.0 * size,
                         "y": y_base + rec["y"] * 0.01, "yaw": rec["yaw"] * (360.0 / 65536.0),
                         "len": rec["len"] * 0.0125, "pitch": rec["pitch"] * 0.5}
        at += n * RECORD_BYTES
        seen += n
    if seen != total or at != len(data):
        raise ValueError("dressing chunk size does not match its header")
    return out


def chunk_path(out_dir: Path, key) -> Path:
    return Path(out_dir) / f"{oranpark.stem(*key)}_dressing.bin"


def build_chunk(world: DressWorld, key, out_dir: Path, build_key: str = "") -> dict:
    gen = generate_chunk(world, key)
    data, counts = encode_chunk(gen, world.base.chunk_origin(*key), world.size)
    path = chunk_path(out_dir, key)
    total = sum(counts.values())
    if total:
        tmp = path.with_suffix(".tmp")
        tmp.write_bytes(data)
        tmp.replace(path)
    else:
        path.unlink(missing_ok=True)
    entry = {"count": total, "bytes": len(data) if total else 0, "kinds": counts, "key": build_key}
    return {"chunk": key, "entry": entry, "stats": dict(gen["stats"])}


# ----------------------------------------------------------- real-data world --
EXTRAS_VERSION = 2
GUM_GENERA = ("eucalyptus", "corymbia", "angophora")
PAPERBARK_GENERA = ("melaleuca", "callistemon", "leptospermum", "casuarina", "allocasuarina")


def _tree_kind(tags: dict) -> int:
    name = (tags.get("genus") or tags.get("species") or tags.get("taxon") or "").lower()
    if any(name.startswith(g) for g in GUM_GENERA):
        return 0
    if any(name.startswith(g) for g in PAPERBARK_GENERA):
        return 2
    return -1


def _fence_kind(tags: dict) -> int:
    ft = (tags.get("fence_type") or tags.get("material") or "").lower()
    if ft in ("chain_link", "wire", "metal", "railing", "bars", "barbed_wire", "electric", "net", "pole", "split_rail",
              "roundpole", "temporary", "steel"):
        return KIND_ID["fence_wire"]
    if ft in ("wood", "panel", "paling", "slatted", "corrugated_metal", "concrete", "privacy", "colorbond", "timber"):
        return KIND_ID["fence_panel"]
    return -1


def load_extras(cfg: oranpark.Config) -> dict:
    """One pass over the OSM clip for what the parsed cache does not keep: tree / lamp / speed-sign nodes,
    tree rows and fences. Cached as raw_data/work/dressing_osm_extras.pkl."""
    clip = cfg.p(cfg.raw["osm"]["clip"])
    cache = cfg.work_dir / "dressing_osm_extras.pkl"
    if cache.is_file() and clip.is_file() and cache.stat().st_mtime > clip.stat().st_mtime:
        with open(cache, "rb") as f:
            out = pickle.load(f)
        if out.get("version") == EXTRAS_VERSION:
            return out
    if not clip.is_file():
        raise FileNotFoundError(f"{clip} is missing: run tools/fetch_oran_park_osm.sh first")
    import osmium
    out = {"version": EXTRAS_VERSION, "trees": [], "lamps": [], "speed_signs": [], "tree_rows": [], "fences": []}
    lim = cfg.half + 30.0

    def xz(nodes):
        ll = np.array([(nd.location.lon, nd.location.lat) for nd in nodes if nd.location.valid()], dtype=np.float64)
        if len(ll) < 2:
            return None
        x, z = cfg.lonlat_to_game(ll[:, 0], ll[:, 1])
        p = np.column_stack([x, z])
        if (np.abs(p) > lim).any(axis=1).all():
            return None
        return p

    for o in osmium.FileProcessor(str(clip), osmium.osm.NODE | osmium.osm.WAY).with_locations():
        t = o.tags
        if o.is_node():
            nat, hw, ts = t.get("natural"), t.get("highway"), t.get("traffic_sign")
            if nat != "tree" and hw != "street_lamp" and ts is None:
                continue
            x, z = cfg.lonlat_to_game(o.location.lon, o.location.lat)
            x, z = float(x), float(z)
            if abs(x) > lim or abs(z) > lim:
                continue
            if nat == "tree":
                out["trees"].append({"id": int(o.id), "x": x, "z": z, "kind": _tree_kind({k.k: k.v for k in t})})
            elif hw == "street_lamp":
                out["lamps"].append({"id": int(o.id), "x": x, "z": z})
            elif ts and "maxspeed" in ts:
                try:
                    kmh = int(str(t.get("maxspeed", "")).split()[0])
                except (ValueError, IndexError):
                    kmh = 0
                if kmh:
                    out["speed_signs"].append({"id": int(o.id), "x": x, "z": z, "kmh": kmh,
                                               "direction": t.get("direction")})
        else:
            if t.get("natural") == "tree_row":
                p = xz(o.nodes)
                if p is not None:
                    out["tree_rows"].append({"id": int(o.id), "pts": p})
            elif t.get("barrier") == "fence" and "highway" not in t and "building" not in t:
                p = xz(o.nodes)
                if p is not None:
                    out["fences"].append({"id": int(o.id), "pts": p, "kind": _fence_kind({k.k: k.v for k in t})})
    with open(cache, "wb") as f:
        pickle.dump(out, f, protocol=pickle.HIGHEST_PROTOCOL)
    return out


def load_world(cfg: oranpark.Config, *, quiet: bool = False) -> DressWorld:
    import oranpark_rails as rails
    base = rails.load_world(cfg, quiet=quiet)
    data = oranpark.load_osm(cfg, quiet=quiet)
    extras = load_extras(cfg)
    grounds = rails.area_polygons(cfg, data, ground_type)
    signs_in = []
    for nd in data["nodes"]:
        hw = nd["tags"].get("highway")
        if hw in ("give_way", "stop"):
            x, z = cfg.lonlat_to_game(nd["lon"], nd["lat"])
            signs_in.append({"id": int(nd["id"]), "x": float(x), "z": float(z), "face": hw, "node": int(nd["id"]),
                             "direction": nd["tags"].get("direction")})
    for s in extras["speed_signs"]:
        face = min((40, 50, 60, 70, 80, 100), key=lambda v: abs(v - s["kmh"]))
        signs_in.append({"id": s["id"], "x": s["x"], "z": s["z"], "face": face, "node": s["id"],
                         "direction": s.get("direction")})
    world = DressWorld(base, cfg.raw.get("dressing"), trees=extras["trees"], tree_rows=extras["tree_rows"],
                       fences=extras["fences"], lamps=extras["lamps"], signs=signs_in, grounds=grounds)
    world.osm_counts = {"tree_nodes": len(extras["trees"]), "tree_rows": len(extras["tree_rows"]),
                        "fence_ways": len(extras["fences"]),
                        "fence_km": round(sum(_length(f["pts"]) for f in extras["fences"]) / 1000.0, 1),
                        "street_lamp_nodes": len(extras["lamps"]), "sign_nodes": len(signs_in),
                        "ground_polygons": len(grounds), "junction_nodes": len(world.junction_ids)}
    return world


def input_key(cfg: oranpark.Config, dc: dict) -> str:
    h = hashlib.sha1()
    rails_raw = cfg.raw.get("rails") or {}
    h.update(json.dumps([VERSION, FORMAT_VERSION, dc, cfg.raw["grid"], cfg.raw["roads"], rails_raw.get("keep_out"),
                         rails_raw.get("hero_site_margin_m")], sort_keys=True).encode())
    for p in (cfg.work_dir / "height_conformed.npy", cfg.p(cfg.raw["osm"]["clip"]), cfg.map_dir / "road_graph.json",
              cfg.work_dir / "footprints_all.pkl", cfg.work_dir / "surface.npy"):
        if p.is_file():
            h.update(f"{p.name}:{p.stat().st_size}:{int(p.stat().st_mtime)}".encode())
    sites = cfg.p(rails_raw.get("hero_sites", "game/world/hero_spots/hero_sites.json"))
    if sites.is_file():
        h.update(sites.read_bytes())
    return h.hexdigest()[:16]


_WORLD: DressWorld | None = None
_JOB: dict = {}


def _job(key):
    return build_chunk(_WORLD, key, _JOB["out"], _JOB["build_key"])


def run(cfg: oranpark.Config, chunks=None, jobs: int = 0, force: bool = False, quiet: bool = False,
        out_dir: Path | None = None) -> dict:
    """Build the dressing sidecar of `chunks` (default: all) with `jobs` processes (0 = all cores). -> summary."""
    import multiprocessing as mp
    import os
    import time
    global _WORLD
    t0 = time.monotonic()
    say = (lambda *_: None) if quiet else common.log
    dc = dressing_config(cfg.raw.get("dressing"))
    chunks = list(chunks) if chunks is not None else cfg.all_chunks()
    out_dir = Path(out_dir) if out_dir is not None else cfg.map_dir / "chunks" / "dressing"
    out_dir.mkdir(parents=True, exist_ok=True)
    idx_path = out_dir / "index.json"
    prev = common.load_json(idx_path) if idx_path.is_file() else {}
    prev_chunks = prev.get("chunks", {}) if prev.get("schema") == SCHEMA else {}
    bkey = input_key(cfg, dc)
    todo = []
    for key in chunks:
        e = prev_chunks.get(f"{key[0]:02d}_{key[1]:02d}")
        if not force and e and e.get("key") == bkey and (not e["count"] or chunk_path(out_dir, key).is_file()):
            continue
        todo.append(key)
    jobs = jobs or os.cpu_count() or 1
    jobs = max(1, min(jobs, len(todo) or 1))
    results, counts = [], {}
    if todo:
        world = load_world(cfg, quiet=quiet)
        counts = world.osm_counts
        say(f"dressing: {len(todo)} chunk(s) to build ({len(chunks) - len(todo)} up to date), {jobs} process(es); "
            f"inputs loaded in {time.monotonic() - t0:.1f} s")
        _WORLD = world
        _JOB.update(out=out_dir, build_key=bkey)
        if jobs == 1:
            results = [_job(k) for k in todo]
        else:
            with mp.get_context("fork").Pool(jobs) as pool:      # fork: the workers share the loaded world
                results = list(pool.imap_unordered(_job, todo, chunksize=1))
        _WORLD = None
    entries = dict(prev_chunks)
    stats = Counter()
    for r in results:
        entries[f"{r['chunk'][0]:02d}_{r['chunk'][1]:02d}"] = r["entry"]
        stats.update(r["stats"])
    entries = dict(sorted(entries.items()))
    by_kind = Counter()
    for e in entries.values():
        by_kind.update(e["kinds"])
    totals = {"instances": sum(e["count"] for e in entries.values()), "bytes": sum(e["bytes"] for e in entries.values()),
              "by_kind": {KINDS[k][0]: by_kind.get(KINDS[k][0], 0) for k in KINDS}, "chunks": len(entries),
              "chunks_with_dressing": sum(1 for e in entries.values() if e["count"]),
              "max_chunk": max((e["count"] for e in entries.values()), default=0)}
    index = {"schema": SCHEMA, "format": FORMAT_VERSION, "generated_by": GENERATED_BY, "map": cfg.raw["name"],
             "record_bytes": RECORD_BYTES, "kinds": {str(k): {"name": v[0], "layout": v[1]} for k, v in KINDS.items()},
             "config": dc, "totals": totals, "osm_counts": counts or prev.get("osm_counts", {}),
             "generation": dict(sorted(stats.items())) if len(todo) == len(cfg.all_chunks()) else prev.get("generation", {}),
             "chunks": entries}
    common.save_json(idx_path, index, compact=True)
    elapsed = time.monotonic() - t0
    say(f"dressing: built {len(results)} chunk(s) in {elapsed:.1f} s; index covers {len(entries)} chunk(s), "
        f"{totals['instances']} instances, {common.human(totals['bytes'])}")
    return {"built": len(results), "seconds": elapsed, "jobs": jobs, "totals": totals, "stats": dict(stats),
            "osm_counts": counts, "index": idx_path, "out_dir": out_dir}

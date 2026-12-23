"""Buildings of the Oran Park map: footprints -> grounded, roofed, UV-mapped meshes.

Pure numpy + shapely (no bpy), so it runs inside Blender's Python and in the
unit tests alike. tools/build_oran_park_chunks.py turns the arrays into .glb
files, through Blender's exporter or through glb_writer.py.

Geometry conventions: game metres, +x east, +z south, +y up. Rings are kept
counter-clockwise in (x, z) (positive shoelace area), so the outward normal of
an edge (dx, dz) is (dz, -dx). Triangles are counter-clockwise seen from
outside (glTF / Godot front face).
"""
from __future__ import annotations

import json
import math
import pickle
import sys
from collections import Counter
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
import oranpark  # noqa: E402
from oranpark import hash01  # noqa: E402

MATERIALS = {
    # slot: (fallback base colour, roughness, metallic)
    "mat_wall_brick": ((0.62, 0.50, 0.42), 0.9, 0.0),
    "mat_wall_render": ((0.86, 0.85, 0.82), 0.9, 0.0),
    "mat_wall_commercial": ((0.72, 0.72, 0.70), 0.75, 0.0),
    "mat_wall_industrial": ((0.66, 0.68, 0.70), 0.55, 0.4),
    "mat_roof_colorbond": ((0.55, 0.57, 0.60), 0.5, 0.5),
    "mat_roof_tile": ((0.50, 0.42, 0.38), 0.85, 0.0),
    "mat_windows_trim": ((0.25, 0.30, 0.36), 0.3, 0.2),
    "mat_foundation": ((0.55, 0.54, 0.52), 0.9, 0.0),
}
LOD2_MATERIAL = "mat_lod2_silhouette"

# sRGB tints written as vertex colours (materials multiply albedo by them).
TINTS = {
    "brick": [(0.94, 0.86, 0.74), (0.36, 0.34, 0.34), (0.72, 0.45, 0.36), (0.80, 0.72, 0.62), (0.55, 0.50, 0.47)],
    "render": [(0.96, 0.95, 0.92), (0.80, 0.80, 0.79), (0.62, 0.63, 0.64), (0.90, 0.86, 0.78), (0.45, 0.46, 0.48)],
    "commercial": [(0.85, 0.85, 0.84), (0.70, 0.71, 0.72), (0.93, 0.91, 0.86), (0.58, 0.60, 0.62)],
    "industrial": [(0.82, 0.84, 0.86), (0.93, 0.92, 0.88), (0.60, 0.63, 0.66), (0.74, 0.78, 0.76)],
    # Common Australian steel-roof colours, named generically: dark grey, mid grey, off-white, light grey, deep red.
    "colorbond": [(0.27, 0.28, 0.30), (0.45, 0.47, 0.49), (0.90, 0.89, 0.84), (0.66, 0.68, 0.69), (0.42, 0.20, 0.17)],
    "tile": [(0.30, 0.30, 0.31), (0.66, 0.36, 0.26), (0.42, 0.38, 0.36), (0.55, 0.30, 0.24)],
    "trim": [(1.0, 1.0, 1.0)],
    "foundation": [(0.85, 0.84, 0.82)],
}

HOUSE = {"house", "detached", "residential", "semidetached_house", "bungalow", "terrace", "cabin", "farm",
         "static_caravan", "duplex"}
SHED = {"shed", "garage", "garages", "carport", "roof", "farm_auxiliary", "greenhouse", "hut", "barn", "stable",
        "toilets", "kiosk", "pavilion", "service", "container"}
INDUSTRIAL = {"industrial", "warehouse", "hangar", "manufacture", "storage_tank", "depot"}
COMMERCIAL = {"retail", "commercial", "supermarket", "office", "hotel", "fuel", "parking", "construction"}
CIVIC = {"school", "university", "college", "kindergarten", "hospital", "church", "civic", "public", "government",
         "fire_station", "train_station", "chapel", "temple", "convent", "stadium", "grandstand", "sports_centre",
         "sports_hall", "library", "community_centre", "police"}
FLATS = {"apartments", "dormitory"}

# Window / door atlas: 4 x 4 cells. name -> (cell index, quad width m, quad height m, sill height m).
ATLAS_N = 4
ATLAS = {
    "house_window": (0, 2.1, 1.25, 0.95), "house_window_small": (1, 1.0, 1.25, 0.95),
    "front_door": (2, 1.02, 2.1, 0.0), "garage_door": (3, 4.8, 2.25, 0.0),
    "shopfront": (4, 3.4, 2.7, 0.0), "strip_window": (5, 3.2, 1.4, 1.0),
    "glass_door": (6, 1.9, 2.3, 0.0), "roller_door": (7, 4.6, 4.6, 0.0),
    "office_window": (8, 3.0, 1.7, 0.9), "solar_panel": (9, 1.0, 1.7, 0.0),
    "hvac_top": (10, 1.0, 1.0, 0.0), "steel_door": (11, 0.95, 2.1, 0.0),
    "sliding_door": (12, 2.4, 2.1, 0.0), "highlight_window": (13, 3.0, 0.9, 5.2),
    "louvre": (14, 1.2, 0.8, 2.2), "blank": (15, 1.0, 1.0, 0.0),
}


def atlas_uv(name: str) -> tuple[float, float, float, float]:
    """(u0, v0, u1, v1) of a cell, v0 = top (glTF / Godot convention), with a small inset against bleeding."""
    i = ATLAS[name][0]
    c, r = i % ATLAS_N, i // ATLAS_N
    e = 0.004
    return c / ATLAS_N + e, r / ATLAS_N + e, (c + 1) / ATLAS_N - e, (r + 1) / ATLAS_N - e


# -------------------------------------------------------------- footprints --
def _clean(poly, min_area: float):
    """-> list of valid, oriented Polygons (slivers and tiny parts dropped)."""
    import shapely
    from shapely.geometry.polygon import orient
    if poly.is_empty:
        return []
    if not poly.is_valid:
        poly = shapely.make_valid(poly)
    out = []
    for g in getattr(poly, "geoms", [poly]):
        if g.geom_type != "Polygon" or g.area < min_area:
            continue
        # Opening by 5 cm removes zero-width spikes; keep the original if that destroys it.
        o = g.buffer(-0.05, join_style="mitre").buffer(0.05, join_style="mitre")
        if o.geom_type == "Polygon" and o.area > 0.8 * g.area:
            g = o
        g = g.simplify(0.08)
        if g.geom_type != "Polygon" or g.area < min_area or len(g.exterior.coords) < 4:
            continue
        # Width test: a sliver has almost no area left after a 0.4 m erosion.
        if g.buffer(-0.4).is_empty:
            continue
        holes = [h for h in g.interiors if abs(shapely.Polygon(h).area) >= 4.0]
        g = shapely.Polygon(g.exterior, holes)
        out.append(orient(g, 1.0))
    return out


def load_footprints(cfg: oranpark.Config, data: dict | None = None, *, osm_only: bool = False) -> list[dict]:
    """All building footprints (OSM, plus the optional Microsoft supplement), in game x / z.

    -> [{"id", "source", "tags", "poly", "ms_height"}], sorted by id. Cached in raw_data/work.
    """
    import shapely
    from shapely.geometry import Polygon, shape
    ms_path = cfg.raw_dir / "footprints" / "ms_buildings.geojson"
    use_ms = ms_path.is_file() and not osm_only
    clip = cfg.p(cfg.raw["osm"]["clip"])
    cache = cfg.work_dir / ("footprints_osm.pkl" if not use_ms else "footprints_all.pkl")
    newest = max([p.stat().st_mtime for p in (clip, ms_path, Path(__file__)) if p.is_file()] or [0])
    if cache.is_file() and cache.stat().st_mtime > newest:
        with open(cache, "rb") as f:
            return pickle.load(f)
    if data is None:
        data = oranpark.load_osm(cfg)
    min_area = float(cfg.raw["buildings"]["min_area_m2"])
    lim = cfg.half + 50.0
    out = []
    for area in data["areas"]:
        tags = area["tags"]
        if "building" not in tags or tags["building"] == "no":
            continue
        if tags.get("location") == "underground" or tags.get("building") == "roof" and tags.get("layer", "0").startswith("-"):
            continue
        k = 0
        for outer, inners in area["polygons"]:
            a = np.asarray(outer, dtype=np.float64)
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
            for g in _clean(poly, min_area):
                pre = "r" if area.get("relation") else "w"
                out.append({"id": f"{pre}{area['id']}" + (f"_{k}" if k else ""), "source": "osm", "tags": tags,
                            "poly": g, "ms_height": None})
                k += 1
    n_osm = len(out)
    n_ms = n_ms_drop = 0
    if use_ms:
        e0, n0 = cfg.origin_en
        tree = shapely.STRtree([b["poly"] for b in out]) if out else None
        with open(ms_path, encoding="utf-8") as f:
            doc = json.load(f)
        for feat in doc["features"]:
            g = shape(feat["geometry"])
            c = np.asarray(g.exterior.coords)
            poly = Polygon(np.column_stack([c[:, 0] - e0, -(c[:, 1] - n0)]))
            parts = _clean(poly, max(min_area, 12.0))
            if not parts:
                continue
            g = max(parts, key=lambda p: p.area)
            if tree is not None and len(tree.query(g, predicate="intersects")):
                n_ms_drop += 1
                continue
            cx, cz = g.centroid.x, g.centroid.y
            out.append({"id": f"m{int(round(cx * 10)) + 100000:06d}_{int(round(cz * 10)) + 100000:06d}",
                        "source": "microsoft_ml", "tags": {"building": "yes"}, "poly": g,
                        "ms_height": feat["properties"].get("ms_height")})
            n_ms += 1
    out.sort(key=lambda b: b["id"])
    common.log(f"footprints: {n_osm} from OSM" + (f", {n_ms} from the Microsoft supplement "
                                                  f"({n_ms_drop} dropped: they touch an OSM building)" if use_ms else ""))
    with open(cache, "wb") as f:
        pickle.dump(out, f, protocol=pickle.HIGHEST_PROTOCOL)
    return out


# ------------------------------------------------------------ classification --
def landuse_index(cfg: oranpark.Config, data: dict):
    """STRtree over the land-use polygons that change how an untagged building is read."""
    import shapely
    from shapely.geometry import Polygon
    polys, kinds = [], []
    for area in data["areas"]:
        lu = area["tags"].get("landuse")
        am = area["tags"].get("amenity")
        kind = lu if lu in ("industrial", "commercial", "retail", "residential", "education", "farmland", "farmyard") \
            else ("education" if am in ("school", "university", "college", "kindergarten") else None)
        if kind is None:
            continue
        for outer, _ in area["polygons"]:
            a = np.asarray(outer, dtype=np.float64)
            x, z = cfg.lonlat_to_game(a[:, 0], a[:, 1])
            try:
                p = Polygon(np.column_stack([x, z]))
            except ValueError:
                continue
            if p.is_valid and not p.is_empty:
                polys.append(p)
                kinds.append(kind)
    return (shapely.STRtree(polys) if polys else None), kinds


def classify(b: dict, cfg: oranpark.Config, landuse: str | None) -> dict:
    """Archetype, heights, roof and material choice. Deterministic in the building id."""
    bc = cfg.raw["buildings"]
    tags, bid = b["tags"], b["id"]
    kind = tags.get("building", "yes")
    area = b["poly"].area
    h = lambda salt: hash01(bid, salt)  # noqa: E731
    if kind in HOUSE:
        arch = "house"
    elif kind in SHED:
        arch = "shed"
    elif kind in INDUSTRIAL:
        arch = "industrial"
    elif kind in COMMERCIAL or any(k in tags for k in ("shop", "office")) or \
            tags.get("amenity") in ("fuel", "restaurant", "fast_food", "cafe", "bank", "pub", "pharmacy", "cinema"):
        arch = "commercial"
    elif kind in CIVIC or tags.get("amenity") in ("school", "place_of_worship", "community_centre", "library",
                                                  "hospital", "clinic", "childcare", "kindergarten"):
        arch = "civic"
    elif kind in FLATS:
        arch = "flats"
    else:
        if area < 30.0:
            arch = "shed"
        elif landuse == "industrial":
            arch = "industrial" if area > 180 else "shed"
        elif landuse in ("commercial", "retail"):
            arch = "commercial"
        elif landuse == "education":
            arch = "civic" if area > 60 else "shed"
        elif area > 2500.0:
            arch = "industrial"
        elif area > 650.0:
            arch = "commercial" if landuse != "farmland" else "industrial"
        elif landuse in ("farmland", "farmyard") and area > 300.0:
            arch = "shed"
        else:
            arch = "house"
    import surfaces as sf
    tag_h = sf.parse_length_m(tags.get("height") or tags.get("building:height"))
    levels = sf.parse_float(tags.get("building:levels"))
    roof_rise_hint = None
    if tag_h and tag_h > 1.5:
        total, src = float(tag_h), "height"
        levels = levels or max(1, round(total / bc["level_height_m"]))
        wall = total if arch in ("commercial", "industrial", "flats") else max(2.4, total - min(2.2, total * 0.3))
        roof_rise_hint = total - wall
    elif levels and levels > 0:
        wall, src = levels * bc["level_height_m"], "levels"
    else:
        src = "default"
        ms = b.get("ms_height")
        if arch == "house":
            two = h("storeys") < (0.42 if area < 260 else 0.22)
            if ms:                       # eave-to-ridge average: > 5.2 m reads as two storeys
                two, src = ms > 5.2, "ms_height"
            levels = 2 if two else 1
            wall = (6.2 if two else 3.2) + (h("jit") - 0.5) * 0.3
        elif arch == "shed":
            levels, wall = 1, 2.8 + (h("jit") - 0.5) * 0.4
            if area > 150:
                wall = 4.2
        elif arch == "industrial":
            levels, wall = 1, 8.5 + (h("jit") - 0.5) * 2.0
            if ms and ms > 4:
                wall, src = float(min(max(ms, 5.0), 16.0)), "ms_height"
        elif arch == "flats":
            levels = 3 + int(h("lv") * 2)
            wall = levels * bc["level_height_m"]
        elif arch == "civic":
            levels = 1 if h("lv") < 0.7 else 2
            wall = 4.5 if levels == 1 else 7.6
        else:
            wall = 6.0 + 6.0 * min(1.0, (area / 3000.0) ** 0.5) * (0.5 + 0.5 * h("jit"))
            if ms and ms > 3.5:
                wall, src = float(min(max(ms, 4.0), 20.0)), "ms_height"
            levels = max(1, int(wall // 4.0))
    levels = int(max(1, min(levels or 1, 40)))
    # Roof.
    shape_tag = (tags.get("roof:shape") or "").lower()
    if arch in ("commercial", "industrial", "flats") or shape_tag == "flat":
        roof = "flat"
    elif shape_tag in ("gabled", "gable", "half-hipped", "saltbox"):
        roof = "gabled"
    elif shape_tag in ("hipped", "pyramidal", "hip"):
        roof = "hipped"
    elif arch == "shed":
        roof = "gabled" if area > 20 else "flat"
    elif arch == "civic":
        roof = "hipped" if area < 1500 else "flat"
    else:
        roof = "hipped" if h("roof") < 0.72 else "gabled"
    pitch = float(bc["roof_pitch_deg"]) + (h("pitch") - 0.5) * 6.0
    if arch == "shed":
        pitch = 12.0
    if arch == "civic":
        pitch = 15.0
    # Materials + tints.
    mat_tag = (tags.get("building:material") or "").lower()
    roof_tag = (tags.get("roof:material") or "").lower()
    if arch == "house" or arch == "flats":
        brick = mat_tag in ("brick", "bricks") or (mat_tag == "" and h("wall") < (0.58 if levels == 1 else 0.35))
        if arch == "flats":
            brick = h("wall") < 0.3
        wall_mat, wall_tint = ("mat_wall_brick", "brick") if brick else ("mat_wall_render", "render")
        tile = roof_tag in ("roof_tiles", "tile", "tiles") or (roof_tag == "" and h("roofmat") < 0.45)
        roof_mat, roof_tint = ("mat_roof_tile", "tile") if tile and roof != "flat" else ("mat_roof_colorbond", "colorbond")
    elif arch == "shed":
        wall_mat, wall_tint = ("mat_wall_industrial", "industrial") if h("wall") < 0.7 else ("mat_wall_brick", "brick")
        roof_mat, roof_tint = "mat_roof_colorbond", "colorbond"
    elif arch == "industrial":
        wall_mat, wall_tint = ("mat_wall_industrial", "industrial") if h("wall") < 0.45 else ("mat_wall_commercial", "commercial")
        roof_mat, roof_tint = "mat_roof_colorbond", "colorbond"
    elif arch == "civic":
        wall_mat, wall_tint = ("mat_wall_brick", "brick") if h("wall") < 0.6 else ("mat_wall_render", "render")
        roof_mat, roof_tint = "mat_roof_colorbond", "colorbond"
    else:
        r = h("wall")
        wall_mat, wall_tint = ("mat_wall_commercial", "commercial") if r < 0.55 else \
            (("mat_wall_render", "render") if r < 0.85 else ("mat_wall_brick", "brick"))
        roof_mat, roof_tint = "mat_roof_colorbond", "colorbond"

    def pick(group, salt):
        t = TINTS[group]
        return t[int(hash01(bid, salt) * len(t)) % len(t)]
    flat_roof_tint = TINTS["colorbond"][2] if h("rt") < 0.6 else TINTS["colorbond"][3]
    return {"arch": arch, "levels": levels, "wall_h": round(float(wall), 2), "height_source": src,
            "roof": roof, "pitch_deg": pitch, "roof_rise_hint": roof_rise_hint,
            "wall_mat": wall_mat, "wall_tint": pick(wall_tint, "walltint"),
            "roof_mat": roof_mat, "roof_tint": flat_roof_tint if roof == "flat" else pick(roof_tint, "rooftint"),
            "uv_off": (round(hash01(bid, "u") * 8.0, 3), round(hash01(bid, "v") * 8.0, 3))}


# ------------------------------------------------------------------- roofs --
def dominant_angle(poly) -> float:
    """Direction (radians, in x / z) of the long side of the minimum rotated rectangle."""
    r = np.asarray(poly.minimum_rotated_rectangle.exterior.coords)[:4]
    e0, e1 = r[1] - r[0], r[2] - r[1]
    e = e0 if np.hypot(*e0) >= np.hypot(*e1) else e1
    return math.atan2(e[1], e[0])


def _rot(pts: np.ndarray, c: np.ndarray, ang: float) -> np.ndarray:
    """Rotate points by -ang about c (into the building frame)."""
    ca, sa = math.cos(ang), math.sin(ang)
    d = pts - c
    return np.column_stack([d[:, 0] * ca + d[:, 1] * sa, -d[:, 0] * sa + d[:, 1] * ca])


def _unrot(uv: np.ndarray, c: np.ndarray, ang: float) -> np.ndarray:
    ca, sa = math.cos(ang), math.sin(ang)
    return np.column_stack([uv[:, 0] * ca - uv[:, 1] * sa, uv[:, 0] * sa + uv[:, 1] * ca]) + c


def _cluster(vals: np.ndarray, tol: float) -> np.ndarray:
    v = np.sort(vals)
    groups, cur = [], [v[0]]
    for x in v[1:]:
        if x - cur[-1] <= tol:
            cur.append(x)
        else:
            groups.append(float(np.mean(cur)))
            cur = [x]
    groups.append(float(np.mean(cur)))
    return np.array(groups)


def rect_cover(poly, max_rects: int = 4) -> tuple[str, list[dict], float]:
    """Cover a footprint with a few axis-parallel rectangles in its own frame.

    -> (method, rects, angle). method: 'rect' (one rectangle), 'rect_multi' (L / T / U shapes),
    'mrr' (not rectilinear but close to its bounding rectangle), 'pyramid' (convex-ish), 'flat'.
    A rect is {"c": centre (x, z), "a": half length along the angle, "b": half width, "ang": radians}.
    """
    import shapely
    ang = dominant_angle(poly)
    c = np.array([poly.centroid.x, poly.centroid.y])
    simple = poly.simplify(0.4)
    if simple.geom_type != "Polygon" or simple.is_empty:
        simple = poly
    ring = np.asarray(simple.exterior.coords)
    loc = _rot(ring, c, ang)
    hole_share = 1.0 - poly.area / shapely.Polygon(poly.exterior).area
    mrr = poly.minimum_rotated_rectangle
    fill = poly.area / max(mrr.area, 1e-6)

    def mrr_rect():
        lo, hi = loc.min(axis=0), loc.max(axis=0)
        cu = (lo + hi) / 2
        return {"c": _unrot(cu[None, :], c, ang)[0], "a": float(hi[0] - lo[0]) / 2, "b": float(hi[1] - lo[1]) / 2, "ang": ang}

    def not_rectilinear():
        if fill >= 0.80:
            return "mrr", [mrr_rect()], ang
        if poly.area / max(poly.convex_hull.area, 1e-6) >= 0.88:
            return "pyramid", [], ang
        return "flat", [], ang

    if hole_share > 0.15:
        return "flat", [], ang
    d = loc[1:] - loc[:-1]
    ln = np.hypot(d[:, 0], d[:, 1])
    dev = np.degrees(np.abs(np.arctan2(d[:, 1], d[:, 0]))) % 90.0
    dev = np.minimum(dev, 90.0 - dev)
    long_edges = ln > 0.8
    if (dev[long_edges] > 14.0).any():
        return not_rectilinear()
    us, vs = _cluster(loc[:, 0], 0.6), _cluster(loc[:, 1], 0.6)
    if len(us) < 2 or len(vs) < 2 or len(us) > 14 or len(vs) > 14:
        return not_rectilinear()
    if len(us) == 2 and len(vs) == 2 and fill > 0.9:
        r = mrr_rect()
        return "rect", [r], ang
    cu, cv = (us[:-1] + us[1:]) / 2, (vs[:-1] + vs[1:]) / 2
    gu, gv = np.meshgrid(cu, cv, indexing="ij")
    centres = _unrot(np.column_stack([gu.ravel(), gv.ravel()]), c, ang)
    inside = shapely.contains_xy(poly, centres[:, 0], centres[:, 1]).reshape(gu.shape)
    if not inside.any():
        return not_rectilinear()
    du, dv = np.diff(us), np.diff(vs)
    cell_area = du[:, None] * dv[None, :]
    covered = np.zeros_like(inside)
    nu, nv = inside.shape
    rects = []
    # Integral image of "outside" cells: a rectangle is valid when it contains none.
    outside = np.zeros((nu + 1, nv + 1), dtype=np.int32)
    outside[1:, 1:] = np.cumsum(np.cumsum(~inside, axis=0), axis=1)
    while (inside & ~covered).any() and len(rects) < max_rects + 2:
        gain_i = np.zeros((nu + 1, nv + 1))
        gain_i[1:, 1:] = np.cumsum(np.cumsum(np.where(inside & ~covered, cell_area, 0.0), axis=0), axis=1)
        best, best_key = None, (0.0, 0.0)
        for i0 in range(nu):
            for i1 in range(i0 + 1, nu + 1):
                for j0 in range(nv):
                    for j1 in range(j0 + 1, nv + 1):
                        if outside[i1, j1] - outside[i0, j1] - outside[i1, j0] + outside[i0, j0]:
                            continue
                        gain = gain_i[i1, j1] - gain_i[i0, j1] - gain_i[i1, j0] + gain_i[i0, j0]
                        if gain <= 0:
                            continue
                        total = (us[i1] - us[i0]) * (vs[j1] - vs[j0])
                        key = (round(gain, 3), total)
                        if key > best_key:
                            best, best_key = (i0, i1, j0, j1), key
        if best is None:
            break
        i0, i1, j0, j1 = best
        covered[i0:i1, j0:j1] = True
        w, hgt = us[i1] - us[i0], vs[j1] - vs[j0]
        if min(w, hgt) < 1.6 or best_key[0] < 3.0:
            continue      # a sliver of a wing: it keeps a flat cap (leftover) instead of its own roof
        cu0 = np.array([[(us[i0] + us[i1]) / 2, (vs[j0] + vs[j1]) / 2]])
        if w >= hgt:
            rects.append({"c": _unrot(cu0, c, ang)[0], "a": w / 2, "b": hgt / 2, "ang": ang})
        else:
            rects.append({"c": _unrot(cu0, c, ang)[0], "a": hgt / 2, "b": w / 2, "ang": ang + math.pi / 2})
    if not rects or len(rects) > max_rects:
        return not_rectilinear()
    roofed = sum(4 * r["a"] * r["b"] for r in rects)
    if roofed < 0.7 * poly.area:
        return not_rectilinear()
    return ("rect" if len(rects) == 1 else "rect_multi"), rects, ang


class Buf:
    """Triangle soup for one (lod, cell, material): positions, normals, uvs, colours."""

    __slots__ = ("p", "n", "uv", "c")

    def __init__(self):
        self.p, self.n, self.uv, self.c = [], [], [], []

    def tris(self, pos, uv, tint, normal=None):
        """pos (3k, 3) counter-clockwise triangles; flat normals unless one is given."""
        pos = np.asarray(pos, dtype=np.float64).reshape(-1, 3)
        if len(pos) == 0:
            return
        t = pos.reshape(-1, 3, 3)
        if normal is None:
            fn = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])
            ln = np.maximum(np.linalg.norm(fn, axis=1), 1e-12)
            nrm = np.repeat(fn / ln[:, None], 3, axis=0)
        else:
            nrm = np.tile(np.asarray(normal, dtype=np.float64), (len(pos), 1))
        self.p.append(pos)
        self.n.append(nrm)
        self.uv.append(np.asarray(uv, dtype=np.float64).reshape(-1, 2))
        col = np.empty((len(pos), 4), dtype=np.uint8)
        col[:, :3] = np.round(np.clip(np.asarray(tint[:3]), 0, 1) * 255)
        col[:, 3] = 255
        self.c.append(col)

    def quad(self, p0, p1, p2, p3, uv0, uv1, uv2, uv3, tint, normal=None):
        """Counter-clockwise quad p0 p1 p2 p3."""
        self.tris([p0, p1, p2, p0, p2, p3], [uv0, uv1, uv2, uv0, uv2, uv3], tint, normal)

    @property
    def count(self) -> int:
        return sum(len(p) for p in self.p) // 3

    def arrays(self, origin=(0.0, 0.0)) -> dict | None:
        """Welded, indexed arrays relative to a chunk origin (x0, z0)."""
        if not self.p:
            return None
        p = np.vstack(self.p)
        p = p - np.array([origin[0], 0.0, origin[1]])
        n, uv, c = np.vstack(self.n), np.vstack(self.uv), np.vstack(self.c)
        key = np.concatenate([np.round(p * 1000).astype(np.int64), np.round(n * 100).astype(np.int64),
                              np.round(uv * 2000).astype(np.int64), c[:, :3].astype(np.int64)], axis=1)
        _, first, inv = np.unique(key, axis=0, return_index=True, return_inverse=True)
        order = np.argsort(first)                # keep first-appearance order: deterministic and cache friendly
        rank = np.empty_like(order)
        rank[order] = np.arange(len(order))
        sel = first[order]
        return {"positions": p[sel].astype(np.float32), "normals": n[sel].astype(np.float32),
                "uvs": uv[sel].astype(np.float32), "colors": c[sel], "indices": rank[inv.reshape(-1)].astype(np.uint32)}


def _roof_rect(buf: Buf, wall_buf: Buf, soffit: Buf, r: dict, y1: float, kind: str, pitch: float, over: float,
               uvm: float, off, tint, wall_tint, soffit_tint, solar: Buf | None = None, solar_seed: float = 1.0):
    """Hipped or gabled roof over one rectangle. Returns the ridge height."""
    tan = math.tan(math.radians(pitch))
    ca, sa = math.cos(r["ang"]), math.sin(r["ang"])
    ax, bx = np.array([ca, sa]), np.array([-sa, ca])       # long axis, short axis in x / z
    cx, cz = r["c"]
    a, b = r["a"], r["b"]
    go = 0.25 if kind == "gabled" else over                # gable ends overhang less
    A, B = a + go, b + over
    y_eave = y1 - over * tan
    rise = B * tan
    y_ridge = y_eave + rise

    def P(u, v, y):
        return (cx + ax[0] * u + bx[0] * v, y, cz + ax[1] * u + bx[1] * v)

    slope = math.hypot(B, rise)
    ou, ov = off
    if kind == "gabled" or A - B < 0.05:
        ridge_a = A if kind == "gabled" else 0.0
    else:
        ridge_a = A - B
    e = [P(-A, -B, y_eave), P(A, -B, y_eave), P(A, B, y_eave), P(-A, B, y_eave)]
    r0, r1 = P(-ridge_a, 0, y_ridge), P(ridge_a, 0, y_ridge)
    # Texture: u along the eave, v down the slope (v = 0 at the ridge) so ribs / tile courses run true.
    def uv(u_along, s_down):
        return (u_along / uvm + ou, s_down / uvm + ov)
    # Side v = -B (triangle winding checked against +Y in the tests).
    buf.quad(e[1], e[0], r0, r1, uv(A, slope), uv(-A, slope), uv(-ridge_a, 0), uv(ridge_a, 0), tint)
    buf.quad(e[3], e[2], r1, r0, uv(-A, slope), uv(A, slope), uv(ridge_a, 0), uv(-ridge_a, 0), tint)
    if kind == "gabled":
        # Gable walls at the wall line (u = +-a), in the wall material.
        wr = b * tan
        for sgn in (-1, 1):
            g0, g1, g2 = P(sgn * a, -sgn * b, y1), P(sgn * a, sgn * b, y1), P(sgn * a, 0, y1 + wr)
            wall_buf.tris([g1, g0, g2], [(0 + ou, wr / uvm + ov), (2 * b / uvm + ou, wr / uvm + ov),
                                         (b / uvm + ou, ov)], wall_tint)
    else:
        hip = math.hypot(A - ridge_a, rise)
        buf.tris([e[0], e[3], r0], [uv(-B, hip), uv(B, hip), uv(0, 0)], tint)
        buf.tris([e[2], e[1], r1], [uv(-B, hip), uv(B, hip), uv(0, 0)], tint)
    # Soffit: closes the eave from below.
    soffit.quad(e[0], e[1], e[2], e[3], (0, 0), (2 * A / uvm, 0), (2 * A / uvm, 2 * B / uvm), (0, 2 * B / uvm),
                soffit_tint, normal=(0, -1, 0))
    if solar is not None and solar_seed < 0.28 and a > 3.0 and b > 2.5:
        # A solar array on the v = -B slope, 5 cm above the sheeting.
        n_cols = max(2, int(min(6, (2 * ridge_a + 1.0) // 1.05)))
        w = n_cols * 1.02
        s0, s1 = 0.25 * slope, min(0.25 * slope + 1.7 * (2 if slope > 5.2 else 1), 0.85 * slope)
        u0 = -w / 2 + (solar_seed - 0.14) * 2.0
        lift = 0.05
        def Q(u, s):
            v = -B + s * (B / slope)
            return P(u, v, y_eave + s * (rise / slope) + lift)
        c0u, c0v, c1u, c1v = atlas_uv("solar_panel")
        rows = 2 if s1 - s0 > 3.0 else 1
        # Repeat the cell across the array by emitting one quad per panel column (cheap: <= 6 quads).
        for k in range(n_cols):
            ua, ub = u0 + k * 1.02, u0 + (k + 1) * 1.02
            for j in range(rows):
                sa_, sb_ = s0 + (s1 - s0) * j / rows, s0 + (s1 - s0) * (j + 1) / rows
                solar.quad(Q(ub, sa_), Q(ua, sa_), Q(ua, sb_), Q(ub, sb_), (c1u, c1v), (c0u, c1v), (c0u, c0v), (c1u, c0v),
                           (1, 1, 1))
    return y_ridge


def _cap(buf: Buf, poly, y: float, uvm: float, off, tint, down: bool = False):
    """Flat cap over a polygon (constrained Delaunay), facing up (or down)."""
    import shapely
    tri = shapely.constrained_delaunay_triangles(poly)
    pos, uv = [], []
    for t in tri.geoms:
        c = np.asarray(t.exterior.coords)[:3]
        # Counter-clockwise in (x, z) with z south is CLOCKWISE seen from above: reverse for an up-facing cap.
        area2 = (c[1, 0] - c[0, 0]) * (c[2, 1] - c[0, 1]) - (c[1, 1] - c[0, 1]) * (c[2, 0] - c[0, 0])
        up_order = c[::-1] if area2 > 0 else c
        if down:
            up_order = up_order[::-1]
        for x, z in up_order:
            pos.append((x, y, z))
            uv.append((x / uvm + off[0], z / uvm + off[1]))
    buf.tris(pos, uv, tint, normal=(0, -1, 0) if down else (0, 1, 0))


def _walls(buf: Buf, ring: np.ndarray, y0: float, y1: float, uvm: float, off, tint, v_origin: float | None = None,
           inward: bool = False):
    """Extrude a ring between two heights. u follows the perimeter (true metric scale at any wall angle)."""
    d = ring[1:] - ring[:-1]
    ln = np.hypot(d[:, 0], d[:, 1])
    s = np.concatenate([[0.0], np.cumsum(ln)])
    vo = y1 if v_origin is None else v_origin
    for i in range(len(ring) - 1):
        if ln[i] < 1e-4:
            continue
        a, b = ring[i], ring[i + 1]
        ua, ub = s[i] / uvm + off[0], s[i + 1] / uvm + off[0]
        vt, vb = (vo - y1) / uvm + off[1], (vo - y0) / uvm + off[1]
        p0, p1, p2, p3 = (a[0], y0, a[1]), (b[0], y0, b[1]), (b[0], y1, b[1]), (a[0], y1, a[1])
        if inward:
            buf.quad(p0, p1, p2, p3, (ua, vb), (ub, vb), (ub, vt), (ua, vt), tint)
        else:
            buf.quad(p1, p0, p3, p2, (ub, vb), (ua, vb), (ua, vt), (ub, vt), tint)


def _openings(buf: Buf, ring: np.ndarray, y0: float, info: dict, bid: str, front: int | None, level_h: float):
    """Window / door quads from the trim atlas, 4 cm proud of the wall. Returns the number of quads."""
    arch, levels = info["arch"], info["levels"]
    if arch == "shed":
        bay, levels = 3.2, 1
    elif arch in ("house", "flats"):
        bay = 3.4
    elif arch == "industrial":
        bay, levels = 7.5, 1
    else:
        bay = 4.2
    d = ring[1:] - ring[:-1]
    ln = np.hypot(d[:, 0], d[:, 1])
    n_quads = 0
    wall_top = info["wall_h"]
    for i in range(len(ring) - 1):
        L = ln[i]
        if L < 2.2:
            continue
        t = d[i] / L
        nrm = np.array([t[1], -t[0]])               # outward for a counter-clockwise (x, z) ring
        nb = max(1, int(L // bay))
        is_front = front == i
        for lv in range(levels):
            base = y0 + lv * level_h
            for k in range(nb):
                r = hash01(bid, "win", i, lv, k)
                name = None
                if arch == "house" or arch == "flats":
                    if lv == 0 and is_front and k == nb // 2:
                        name = "front_door"
                    elif lv == 0 and is_front and k == 0 and L / nb >= 5.2 and arch == "house":
                        name = "garage_door"
                    elif lv == 0 and is_front and k == 0 and L >= 9.5 and nb >= 3 and arch == "house":
                        name = "garage_door"
                    elif r < 0.62:
                        name = "house_window" if L / nb >= 2.6 else "house_window_small"
                    elif r < 0.72 and lv == 0 and not is_front and L / nb >= 2.9:
                        name = "sliding_door"
                    elif r < 0.80:
                        name = "house_window_small"
                elif arch == "shed":
                    if is_front and k == 0 and L >= 3.0:
                        name = "garage_door" if L / nb >= 5.0 else "steel_door"
                elif arch == "industrial":
                    if is_front and r < 0.6 and wall_top >= 5.2:
                        name = "roller_door"
                    elif is_front and k == nb - 1:
                        name = "steel_door"
                    elif r < 0.35 and wall_top >= 6.4:
                        name = "highlight_window"
                    elif r < 0.42:
                        name = "louvre"
                elif arch == "commercial":
                    if lv == 0 and is_front:
                        name = "glass_door" if k == nb // 2 else "shopfront"
                    elif lv == 0:
                        name = "strip_window" if r < 0.35 else ("steel_door" if r < 0.42 else None)
                    else:
                        name = "office_window" if r < 0.8 else None
                else:  # civic
                    if lv == 0 and is_front and k == nb // 2:
                        name = "glass_door"
                    elif r < 0.7:
                        name = "strip_window" if lv == 0 else "office_window"
                if name is None:
                    continue
                _, w, hgt, sill = ATLAS[name]
                seg = L / nb
                w = min(w, seg - 0.35)
                if w < 0.7:
                    continue
                if base + sill + hgt > y0 + wall_top - 0.1:
                    if sill > 0 and base + 0.3 + hgt <= y0 + wall_top - 0.1:
                        sill = 0.3
                    else:
                        continue
                mid = (k + 0.5) * seg
                a = ring[i] + t * (mid - w / 2) + nrm * 0.04
                b = ring[i] + t * (mid + w / 2) + nrm * 0.04
                yb, yt = base + sill, base + sill + hgt
                u0, v0, u1, v1 = atlas_uv(name)
                # Seen from outside the wall runs right-to-left along the ring direction.
                buf.quad((b[0], yb, b[1]), (a[0], yb, a[1]), (a[0], yt, a[1]), (b[0], yt, b[1]),
                         (u0, v1), (u1, v1), (u1, v0), (u0, v0), (1, 1, 1))
                n_quads += 1
    return n_quads


def _box(buf: Buf, c, ang, a, b, y0, y1, uvm, tint, top_buf=None, top_uv=None):
    ca, sa = math.cos(ang), math.sin(ang)
    corners = [(-a, -b), (a, -b), (a, b), (-a, b)]
    ring = np.array([(c[0] + ca * u - sa * v, c[1] + sa * u + ca * v) for u, v in corners])
    # (x, z) orientation: make it counter-clockwise.
    area2 = sum(ring[i][0] * ring[(i + 1) % 4][1] - ring[(i + 1) % 4][0] * ring[i][1] for i in range(4))
    if area2 < 0:
        ring = ring[::-1]
    closed = np.vstack([ring, ring[:1]])
    _walls(buf, closed, y0, y1, uvm, (0, 0), tint)
    p = [(x, y1, z) for x, z in ring]
    tb = top_buf or buf
    uvs = top_uv or [(x / uvm, z / uvm) for x, z in ring]
    # Counter-clockwise in (x, z) is clockwise from above: reverse.
    tb.quad(p[3], p[2], p[1], p[0], uvs[3], uvs[2], uvs[1], uvs[0], tint if top_buf is None else (1, 1, 1), normal=(0, 1, 0))
    return ring


def build_building(b: dict, info: dict, y0: float, cfg: oranpark.Config, bufs: dict, front_dir=None) -> dict:
    """Append one building to the per-material buffers. bufs: {(lod, material): Buf}. -> per-building stats."""
    import shapely
    bc = cfg.raw["buildings"]
    uvm, over, skirt = float(bc["uv_metres_per_unit"]), float(bc["eave_overhang_m"]), float(bc["skirt_m"])
    poly, bid = b["poly"], b["id"]
    y1 = y0 + info["wall_h"]
    off = info["uv_off"]
    ring = np.asarray(poly.exterior.coords)
    holes = [np.asarray(h.coords) for h in poly.interiors]

    def buf(lod, mat):
        k = (lod, mat)
        if k not in bufs:
            bufs[k] = Buf()
        return bufs[k]

    before = {k: v.count for k, v in bufs.items()}
    wall0, roof0, trim0, found0 = buf(0, info["wall_mat"]), buf(0, info["roof_mat"]), buf(0, "mat_windows_trim"), buf(0, "mat_foundation")
    wall1, roof1 = buf(1, info["wall_mat"]), buf(1, info["roof_mat"])
    wt, rt = info["wall_tint"], info["roof_tint"]
    ft = TINTS["foundation"][0]

    # Which edge faces the street (for doors): the long edge whose outward normal points at the nearest road.
    front = None
    d = ring[1:] - ring[:-1]
    ln = np.hypot(d[:, 0], d[:, 1])
    if front_dir is not None and len(ln):
        nrm = np.column_stack([d[:, 1], -d[:, 0]]) / np.maximum(ln, 1e-9)[:, None]
        score = (nrm @ np.asarray(front_dir)) * np.minimum(ln, 12.0)
        score[ln < 2.6] = -1e9
        front = int(np.argmax(score)) if score.max() > 0 else None
    elif len(ln):
        front = int(np.argmax(ln))

    # --- roof --------------------------------------------------------------
    method, rects, ang = ("flat", [], 0.0)
    y_top = y1
    if info["roof"] != "flat":
        method, rects, ang = rect_cover(poly)
    pitch = info["pitch_deg"]
    if info["roof_rise_hint"] and rects:
        bmax = max(r["b"] for r in rects) + over
        pitch = max(6.0, min(45.0, math.degrees(math.atan2(info["roof_rise_hint"], bmax))))
    if method in ("rect", "rect_multi", "mrr"):
        soffit_tint = TINTS["render"][0]
        for k, r in enumerate(rects):
            yr = _roof_rect(roof0, wall0, found0, r, y1, info["roof"], pitch, over, uvm, off, rt, wt, soffit_tint,
                            solar=trim0 if (k == 0 and info["arch"] == "house") else None,
                            solar_seed=hash01(bid, "solar"))
            y_top = max(y_top, yr)
        # Parts of the footprint that no rectangle covers keep a flat lid at the wall top.
        from shapely.geometry import Polygon
        cover = shapely.union_all([Polygon(_rect_ring(r, over * 0.5)) for r in rects])
        left = poly.difference(cover)
        if not left.is_empty and left.area > 1.0:
            for g in getattr(left, "geoms", [left]):
                if g.geom_type == "Polygon" and g.area > 0.5:
                    _cap(roof0, g, y1, uvm, off, rt)
        # LOD1: one roof on the biggest rectangle, flat lid elsewhere is dropped (walls close the volume visually).
        big = max(rects, key=lambda r: r["a"] * r["b"])
        if method == "rect_multi":
            lo_r = dict(big)
        else:
            lo_r = big
        _roof_rect(roof1, wall1, Buf(), lo_r, y1, "hipped", pitch, 0.0, uvm, off, rt, wt, soffit_tint)
        if method == "rect_multi":
            rest = poly.difference(Polygon(_rect_ring(big, 0.0)))
            for g in getattr(rest, "geoms", [rest]):
                if g.geom_type == "Polygon" and g.area > 2.0:
                    _cap(roof1, g, y1, uvm, off, rt)
    elif method == "pyramid":
        hull = poly.convex_hull
        c = np.array([poly.centroid.x, poly.centroid.y])
        hr = np.asarray(shapely.geometry.polygon.orient(hull.buffer(over, join_style="mitre"), 1.0).exterior.coords)
        inr = math.sqrt(poly.area) / 2
        rise = min(2.4, inr * math.tan(math.radians(min(pitch, 18.0))))
        y_top = y1 + rise
        apex = (c[0], y_top, c[1])
        for rb, lod_buf in ((roof0, 0), (roof1, 1)):
            for i in range(len(hr) - 1):
                p, q = hr[i], hr[i + 1]
                e = math.hypot(*(q - p))
                sl = math.hypot(inr, rise)
                # ring is counter-clockwise in (x, z) = clockwise from above: (q, p, apex) faces up / out.
                rb.tris([(q[0], y1, q[1]), (p[0], y1, p[1]), apex],
                        [(off[0], sl / uvm + off[1]), (e / uvm + off[0], sl / uvm + off[1]), (e / 2 / uvm + off[0], off[1])], rt)
    else:
        parapet = 0.0
        if info["arch"] in ("commercial", "industrial", "flats", "civic") and info["wall_h"] > 3.5:
            parapet = 0.6 if info["arch"] != "industrial" else 0.9
        y_roof = y1 - parapet
        _cap(roof0, poly, y_roof, uvm, off, rt)
        _cap(roof1, poly, y1, uvm, off, rt)
        if parapet:
            _walls(wall0, ring, y_roof, y1, uvm, off, wt, v_origin=y1, inward=True)
        # Rooftop plant: a few boxes with a grille top, kept away from the edge.
        if info["arch"] in ("commercial", "industrial", "flats") and poly.area > 220.0:
            inner = poly.buffer(-3.0)
            n_units = int(min(6, max(1, poly.area // 500)))
            if not inner.is_empty:
                minx, minz, maxx, maxz = inner.bounds
                placed = 0
                for k in range(n_units * 6):
                    if placed >= n_units:
                        break
                    x = minx + hash01(bid, "hx", k) * (maxx - minx)
                    z = minz + hash01(bid, "hz", k) * (maxz - minz)
                    if not shapely.contains_xy(inner, x, z):
                        continue
                    u0, v0, u1, v1 = atlas_uv("hvac_top")
                    _box(buf(0, "mat_wall_industrial"), (x, z), ang if ang else dominant_angle(poly),
                         1.1 + 0.6 * hash01(bid, "ha", k), 0.8, y_roof, y_roof + 1.1 + 0.5 * hash01(bid, "hh", k), uvm,
                         TINTS["industrial"][1], top_buf=trim0, top_uv=[(u0, v1), (u1, v1), (u1, v0), (u0, v0)])
                    placed += 1
        y_top = y1

    # --- walls, skirt, openings -------------------------------------------
    level_h = info["wall_h"] / info["levels"] if info["levels"] > 1 else info["wall_h"]
    level_h = min(max(level_h, 2.6), 4.5)
    for rg in [ring] + holes:
        _walls(wall0, rg, y0, y1, uvm, off, wt)
        _walls(found0, rg, y0 - skirt, y0, uvm, off, ft, v_origin=y0)
        # LOD1: wall and skirt as one quad per edge, in the wall material.
        _walls(wall1, rg, y0 - skirt, y1, uvm, off, wt, v_origin=y1)
    n_open = _openings(trim0, ring, y0, info, bid, front, level_h)

    after = {k: v.count for k, v in bufs.items()}
    t0 = sum(after[k] - before.get(k, 0) for k in after if k[0] == 0)
    t1 = sum(after[k] - before.get(k, 0) for k in after if k[0] == 1)
    return {"roof_method": method if info["roof"] != "flat" else "flat_parapet", "y_top": y_top, "tris_lod0": t0,
            "tris_lod1": t1, "openings": n_open}


def _rect_ring(r: dict, grow: float) -> np.ndarray:
    ca, sa = math.cos(r["ang"]), math.sin(r["ang"])
    a, b = r["a"] + grow, r["b"] + grow
    return np.array([(r["c"][0] + ca * u - sa * v, r["c"][1] + sa * u + ca * v)
                     for u, v in ((-a, -b), (a, -b), (a, b), (-a, b))])


def lod2_box(buf: Buf, b: dict, info: dict, y0: float, y_top: float, skirt: float):
    """Silhouette: the minimum rotated rectangle as a box, vertex-coloured (walls / roof)."""
    r = np.asarray(b["poly"].minimum_rotated_rectangle.exterior.coords)[:4]
    area2 = sum(r[i][0] * r[(i + 1) % 4][1] - r[(i + 1) % 4][0] * r[i][1] for i in range(4))
    if area2 < 0:
        r = r[::-1]
    y1 = y0 + info["wall_h"] + 0.5 * (y_top - y0 - info["wall_h"])
    closed = np.vstack([r, r[:1]])
    _walls(buf, closed, y0 - skirt, y1, 2.0, (0, 0), info["wall_tint"])
    p = [(x, y1, z) for x, z in r]
    buf.quad(p[3], p[2], p[1], p[0], (0, 0), (1, 0), (1, 1), (0, 1), info["roof_tint"], normal=(0, 1, 0))


def collision_prism(buf: Buf, b: dict, y0: float, y_coll: float, skirt: float) -> np.ndarray:
    """Simplified footprint prism (walls + lid, no floor). Returns the simplified ring."""
    from shapely.geometry.polygon import orient
    poly = b["poly"].simplify(0.5)
    if poly.geom_type != "Polygon" or poly.is_empty or not poly.is_valid:
        poly = b["poly"]
    poly = orient(poly, 1.0)
    ring = np.asarray(poly.exterior.coords)
    _walls(buf, ring, y0 - skirt, y_coll, 2.0, (0, 0), (1, 1, 1))
    for h in poly.interiors:
        _walls(buf, np.asarray(h.coords), y0 - skirt, y_coll, 2.0, (0, 0), (1, 1, 1))
    _cap(buf, poly, y_coll, 2.0, (0, 0), (1, 1, 1))
    return ring


def ground_height(b: dict, height) -> float:
    """Floor level: the lowest conformed terrain height under the footprint."""
    poly = b["poly"]
    ring = np.asarray(poly.exterior.coords)
    mids = (ring[1:] + ring[:-1]) / 2
    c = np.array([[poly.centroid.x, poly.centroid.y]])
    pts = np.vstack([ring, mids, c])
    return float(np.min(height.sample(pts[:, 0], pts[:, 1])))


def build_chunk(cfg: oranpark.Config, key: tuple, buildings: list[dict], height, landuse, road_tree=None,
                road_lines=None) -> dict:
    """All geometry of one chunk.

    -> {"cells": {(lod, ci, cj): {material: arrays}}, "lod2": arrays, "collision": arrays,
        "records": [...], "stats": {...}}
    """
    import shapely
    bc = cfg.raw["buildings"]
    ncell = int(bc["cells_per_chunk"])
    skirt = float(bc["skirt_m"])
    x0, z0 = cfg.chunk_origin(*key)
    cell = cfg.size / ncell
    tree, kinds = landuse
    cell_bufs: dict[tuple, dict] = {}
    lod2, coll = Buf(), Buf()
    records = []
    stats = Counter()
    methods = Counter()
    arch_count = Counter()
    for b in buildings:
        poly = b["poly"]
        c = poly.centroid
        lu = None
        if tree is not None:
            hits = tree.query(c, predicate="within")
            if len(hits):
                order = ["industrial", "commercial", "retail", "education", "farmyard", "residential", "farmland"]
                lu = min((kinds[i] for i in hits), key=order.index)
        info = classify(b, cfg, lu)
        y0 = ground_height(b, height)
        front_dir = None
        if road_tree is not None:
            i = road_tree.nearest(c)
            near = shapely.get_coordinates(shapely.shortest_line(c, road_lines[i]))[1]
            v = np.array([near[0] - c.x, near[1] - c.y])
            dist = float(np.hypot(*v))
            if 0.5 < dist < 80.0:
                front_dir = v / dist
        ci = min(ncell - 1, max(0, int((c.x - x0) // cell)))
        cj = min(ncell - 1, max(0, int((c.y - z0) // cell)))
        bufs = cell_bufs.setdefault((ci, cj), {})
        st = build_building(b, info, y0, cfg, bufs, front_dir)
        if poly.area >= 30.0:
            lod2_box(lod2, b, info, y0, st["y_top"], skirt)
        y_coll = y0 + info["wall_h"] + 0.5 * (st["y_top"] - y0 - info["wall_h"])
        ring = collision_prism(coll, b, y0, y_coll, skirt)
        minx, minz, maxx, maxz = poly.bounds
        rec = {"id": b["id"], "src": "osm" if b["source"] == "osm" else "ms", "arch": info["arch"],
               "levels": info["levels"], "y0": round(y0, 2), "y1": round(y0 + info["wall_h"], 2),
               "ytop": round(st["y_top"], 2), "ycol": round(y_coll, 2), "roof": st["roof_method"],
               "hsrc": info["height_source"],
               "aabb": [round(minx, 2), round(minz, 2), round(maxx, 2), round(maxz, 2)],
               "fp": [[round(float(x), 2), round(float(z), 2)] for x, z in ring[:-1]]}
        name = b["tags"].get("name")
        if name:
            rec["name"] = name
        if b["poly"].interiors:
            rec["holes"] = [[[round(float(x), 2), round(float(z), 2)] for x, z in np.asarray(h.coords)[:-1]]
                            for h in b["poly"].interiors]
        records.append(rec)
        stats["tris_lod0"] += st["tris_lod0"]
        stats["tris_lod1"] += st["tris_lod1"]
        stats["openings"] += st["openings"]
        stats["max_tris_building"] = max(stats["max_tris_building"], st["tris_lod0"])
        methods[st["roof_method"]] += 1
        arch_count[info["arch"]] += 1
    cells = {}
    for (ci, cj), bufs in sorted(cell_bufs.items()):
        for (lod, mat), bf in sorted(bufs.items()):
            arr = bf.arrays((x0, z0))
            if arr is not None:
                cells.setdefault((lod, ci, cj), {})[mat] = arr
    out_stats = dict(stats)
    out_stats.update({"buildings": len(buildings), "tris_lod2": lod2.count, "tris_collision": coll.count,
                      "roof_methods": dict(methods), "archetypes": dict(arch_count),
                      "from_osm": sum(1 for b in buildings if b["source"] == "osm"),
                      "from_ms": sum(1 for b in buildings if b["source"] != "osm")})
    return {"cells": cells, "lod2": lod2.arrays((x0, z0)), "collision": coll.arrays((x0, z0)),
            "records": records, "stats": out_stats}

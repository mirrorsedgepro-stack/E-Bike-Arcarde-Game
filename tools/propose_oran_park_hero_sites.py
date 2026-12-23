#!/usr/bin/env python3
"""Find the six rectangular sites of the five curated grind zones on the Oran Park map.

    python3 tools/propose_oran_park_hero_sites.py            # print the sites
    python3 tools/propose_oran_park_hero_sites.py --write    # also write game/world/hero_spots/hero_sites.json
                                                             # and the "hero_sites" block of tools/oran_park.json

A site = centre (x, z), yaw_deg (rotation about +Y as Godot's Basis(Vector3.UP, deg_to_rad(yaw)): local +X, the
WIDTH axis, points along (cos yaw, -sin yaw) in (x, z); local Z is the depth axis) and size [width, depth].
The game grades an axis-aligned pad = the AABB of the rotated rectangle, blended over 8 m, so a site is accepted
only when its AABB grown by 10 m is free of:
    building footprints (OSM + supplement, raw_data/work/footprints_all.pkl),
    road / path / water cells of the surface raster (ids 0, 3, 5, 9, 255),
    every lane polyline of road_graph.json (+3 m), driveways (+1 m),
    the venue rectangles grown by 4 m (overlapping a venue's blend margin is allowed), the other sites.
The search runs on the 1.953 m surface grid (window sums over a blocked mask, one pass per yaw) and the winner is
checked again with exact geometry (shapely). Method adapted from tools/propose_oran_park_venues.py.
Heights come from raw_data/work/height_conformed.npy: with the 30 m fallback elevation the relief is smoothed.
"""
from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import common  # noqa: E402
import oranpark  # noqa: E402
import oranpark_rails as rails  # noqa: E402
import oranpark_roads as roads  # noqa: E402

PAD_GROW = 10.0
VENUE_GROW = 4.0
LANE_CLEAR = 3.0
ARTERIAL = ("primary", "trunk", "secondary")
SITES = [
    {"id": "pump_plaza", "zone": 1, "title": "Pump Track Plaza", "size": (44.0, 30.0)},
    {"id": "town_podium", "zone": 2, "title": "Town Centre Podium", "size": (60.0, 40.0)},
    {"id": "industrial_dock", "zone": 3, "title": "Industrial Dock", "size": (90.0, 30.0)},
    {"id": "overpass_flow", "zone": 4, "title": "Overpass Flow Line", "size": (80.0, 24.0)},
    {"id": "race_pits", "zone": 5, "title": "Raceway Pits", "size": (70.0, 20.0)},
    {"id": "mx_deck", "zone": 5, "title": "MX Deck", "size": (60.0, 20.0)},
]


def _window_sum(a: np.ndarray, h: int, w: int) -> np.ndarray:
    ii = np.zeros((a.shape[0] + 1, a.shape[1] + 1), dtype=np.int32)
    ii[1:, 1:] = a.cumsum(0, dtype=np.int32).cumsum(1, dtype=np.int32)
    return ii[h:, w:] - ii[:-h, w:] - ii[h:, :-w] + ii[:-h, :-w]


class Finder:
    def __init__(self, cfg: oranpark.Config):
        import shapely
        from PIL import Image, ImageDraw
        from shapely.geometry import LineString, box
        import oranpark_buildings as bld
        self.cfg = cfg
        self.rc = rails.rails_config(cfg.raw.get("rails"))
        self.height = oranpark.HeightGrid.load(cfg, "conformed")
        surf = np.load(cfg.work_dir / "surface.npy", mmap_mode="r")
        self.n = surf.shape[0]
        self.cell = 2 * cfg.half / self.n
        blocked = np.isin(np.asarray(surf), (0, 3, 5, 9, 255))
        self.surface_blocked = blocked.copy()
        img = Image.new("L", (self.n, self.n), 0)
        d = ImageDraw.Draw(img)
        data = oranpark.load_osm(cfg)
        self.data = data
        self.footprints = [b["poly"] for b in bld.load_footprints(cfg, data)]
        for p in self.footprints:
            d.polygon([self.px(x, z) for x, z in p.exterior.coords], fill=1, outline=1)
        self.lanes = rails.load_lanes(cfg)
        lw = int(math.ceil(2 * LANE_CLEAR / self.cell)) + 1
        for ln in self.lanes:
            d.line([self.px(x, z) for x, z in ln], fill=1, width=lw)
        self.ways = roads.collect_ways(cfg, data)
        self.driveways = [w for w in self.ways if w["hw"] == "service" and w["tags"].get("service") == "driveway"]
        for w in self.driveways:
            d.line([self.px(x, z) for x, z in w["pts"]], fill=1, width=int(math.ceil((w["width"] + 2.0) / self.cell)) + 1)
        self.venues = [(k["id"], k["rect"], k["margin_m"]) for k in self.rc["keep_out"]]
        for _, (x0, z0, x1, z1), _m in self.venues:
            d.rectangle([self.px(x0 - VENUE_GROW, z0 - VENUE_GROW), self.px(x1 + VENUE_GROW, z1 + VENUE_GROW)], fill=1)
        self.blocked = blocked | (np.asarray(img) > 0)
        self.bld_tree = shapely.STRtree(self.footprints)
        self.lane_lines = [LineString(ln) for ln in self.lanes]
        self.lane_tree = shapely.STRtree(self.lane_lines)
        self.drive_lines = [LineString(w["pts"]) for w in self.driveways]
        self.drive_tree = shapely.STRtree(self.drive_lines)
        self.extras = rails.load_extras(cfg)
        self.landuse = rails.area_polygons(cfg, data, lambda t: t.get("landuse") if t.get("landuse") in
                                           ("industrial", "retail", "commercial") else None)
        self.parks = rails.area_polygons(cfg, data, lambda t: "park" if t.get("leisure") == "park" else None)
        self.taken: list = []
        self._box = box

    def px(self, x, z):
        return ((x + self.cfg.half) / self.cell, (z + self.cfg.half) / self.cell)

    # -- candidates ---------------------------------------------------------
    def free_centres(self, w: float, d: float, yaw: float, region: tuple[float, float, float, float]):
        """Centres (x, z) on the grid whose AABB + PAD_GROW is free, inside region (x0, z0, x1, z1)."""
        c, s = abs(math.cos(math.radians(yaw))), abs(math.sin(math.radians(yaw)))
        hx, hz = w / 2 * c + d / 2 * s + PAD_GROW, w / 2 * s + d / 2 * c + PAD_GROW
        wx, wz = int(math.ceil(2 * hx / self.cell)) + 1, int(math.ceil(2 * hz / self.cell)) + 1
        i0 = max(0, int((region[0] - hx + self.cfg.half) / self.cell))
        j0 = max(0, int((region[1] - hz + self.cfg.half) / self.cell))
        i1 = min(self.n, int((region[2] + hx + self.cfg.half) / self.cell) + 2)
        j1 = min(self.n, int((region[3] + hz + self.cfg.half) / self.cell) + 2)
        if i1 - i0 <= wx or j1 - j0 <= wz:
            return np.zeros((0, 2))
        blk = self.blocked[j0:j1, i0:i1].copy()
        for t in self.taken:                       # the other sites' pads
            a0 = int((t[0] - PAD_GROW + self.cfg.half) / self.cell) - i0
            b0 = int((t[1] - PAD_GROW + self.cfg.half) / self.cell) - j0
            a1 = int((t[2] + PAD_GROW + self.cfg.half) / self.cell) + 1 - i0
            b1 = int((t[3] + PAD_GROW + self.cfg.half) / self.cell) + 1 - j0
            blk[max(b0, 0):max(b1, 0), max(a0, 0):max(a1, 0)] = True
        free = _window_sum(blk, wz, wx) == 0
        jj, ii = np.nonzero(free)
        x = (i0 + ii + wx / 2) * self.cell - self.cfg.half
        z = (j0 + jj + wz / 2) * self.cell - self.cfg.half
        return np.column_stack([x, z])

    def relief(self, x: float, z: float, w: float, d: float, yaw: float) -> tuple[float, float, list]:
        cor = rails.rotated_rect(x, z, yaw, w, d)
        x0, z0, x1, z1 = cor[:, 0].min(), cor[:, 1].min(), cor[:, 0].max(), cor[:, 1].max()
        gx, gz = np.meshgrid(np.arange(x0, x1 + 0.01, 2.0), np.arange(z0, z1 + 0.01, 2.0))
        h = self.height.sample(gx, gz)
        return float(h.max() - h.min()), float(h.mean()), [float(x0), float(z0), float(x1), float(z1)]

    def exact(self, x: float, z: float, w: float, d: float, yaw: float) -> dict | None:
        """Exact-geometry acceptance test and the numbers of the site. None = rejected."""
        import shapely
        from shapely.geometry import Polygon
        x, z, yaw = round(x, 2), round(z, 2), round(yaw, 1)          # exactly what the file will say
        rel, mean, aabb = self.relief(x, z, w, d, yaw)
        pad = self._box(aabb[0] - PAD_GROW, aabb[1] - PAD_GROW, aabb[2] + PAD_GROW, aabb[3] + PAD_GROW)
        if len(self.bld_tree.query(pad, predicate="intersects")):
            return None
        if len(self.lane_tree.query(pad, predicate="dwithin", distance=LANE_CLEAR)):
            return None
        if len(self.drive_tree.query(pad, predicate="dwithin", distance=1.0)):
            return None
        for _, (x0, z0, x1, z1), _m in self.venues:
            if pad.intersects(self._box(x0 - VENUE_GROW, z0 - VENUE_GROW, x1 + VENUE_GROW, z1 + VENUE_GROW)):
                return None
        for t in self.taken:
            if pad.intersects(self._box(t[0] - PAD_GROW, t[1] - PAD_GROW, t[2] + PAD_GROW, t[3] + PAD_GROW)):
                return None
        i0, j0 = (int(v) for v in self.px(aabb[0] - PAD_GROW, aabb[1] - PAD_GROW))
        i1, j1 = (int(v) + 1 for v in self.px(aabb[2] + PAD_GROW, aabb[3] + PAD_GROW))
        if self.surface_blocked[max(j0, 0):j1, max(i0, 0):i1].any():
            return None
        rect = Polygon(rails.rotated_rect(x, z, yaw, w, d))
        nb = self.bld_tree.nearest(rect)
        nl = self.lane_tree.nearest(rect)
        return {"origin": [x, z], "yaw_deg": yaw, "size": [w, d],
                "aabb": [round(v, 2) for v in aabb], "chunk": list(self.cfg.chunk_of(x, z)),
                "natural_y": round(mean, 2), "relief_m": round(rel, 2),
                "nearest_building_m": round(float(shapely.distance(rect, self.footprints[int(nb)])), 1),
                "nearest_lane_m": round(float(shapely.distance(rect, self.lane_lines[int(nl)])), 1)}

    def best(self, w: float, d: float, yaws, region, cost, top: int = 400) -> dict | None:
        """Lowest cost(x, z, yaw) + relief over free centres; cost may return inf to reject."""
        cands = []
        for yaw in yaws:
            c = self.free_centres(w, d, yaw, region)
            if not len(c):
                continue
            inside = (c[:, 0] >= region[0]) & (c[:, 0] <= region[2]) & (c[:, 1] >= region[1]) & (c[:, 1] <= region[3])
            c = c[inside]
            k = np.array([cost(x, z, yaw) for x, z in c]) if len(c) else np.zeros(0)
            ok = np.isfinite(k)
            for (x, z), v in zip(c[ok], k[ok]):
                cands.append((float(v), float(x), float(z), float(yaw)))
        cands.sort()
        scored = []
        for v, x, z, yaw in cands[:top]:
            rel, _, _ = self.relief(x, z, w, d, yaw)
            scored.append((v + rel * 20.0, x, z, yaw))
        scored.sort()
        for _, x, z, yaw in scored:
            r = self.exact(x, z, w, d, yaw)
            if r is not None:
                self.taken.append(r["aabb"])
                return r
        return None

    def locality(self, x: float, z: float) -> str:
        sub = [p for p in self.extras["places"] if p["place"] in ("suburb", "town", "village")]
        p = min(sub, key=lambda p: math.hypot(p["x"] - x, p["z"] - z))
        return p["name"]

    def near_named(self, polys: list[dict], x: float, z: float, radius: float) -> list[str]:
        from shapely.geometry import Point
        pt = Point(x, z)
        out = sorted((round(a["poly"].distance(pt)), a["name"] or "(unnamed)") for a in polys if a["poly"].distance(pt) <= radius)
        return [f"{n} ({d} m)" for d, n in out]


def find_sites(cfg: oranpark.Config, verbose: bool = True) -> tuple[list[dict], dict]:
    from shapely.geometry import LineString, Point, box
    import shapely
    f = Finder(cfg)
    say = print if verbose else (lambda *_: None)
    spec = {s["id"]: s for s in SITES}
    out, facts = {}, {}
    venue = {k: (r, m) for k, r, m in f.venues}

    def done(sid: str, r: dict | None, notes: str):
        if r is None:
            say(f"{sid}: NO free site found")
            return
        s = spec[sid]
        x, z = r["origin"]
        out[sid] = {"id": sid, "zone": s["zone"], "title": s["title"], "locality": f.locality(x, z), **r, "notes": notes}
        say(f"{sid}: origin {r['origin']}, yaw {r['yaw_deg']}, size {r['size']}, aabb {r['aabb']}, chunk {r['chunk']}, "
            f"y {r['natural_y']}, relief {r['relief_m']} m, nearest building {r['nearest_building_m']} m, "
            f"nearest lane {r['nearest_lane_m']} m, {out[sid]['locality']}; {notes}")

    def ring_dist(x, z, w, d, yaw, rect):
        from shapely.geometry import Polygon
        return Polygon(rails.rotated_rect(x, z, yaw, w, d)).distance(box(*rect))

    # 5a / 5b first: they have the least freedom. Within 40 m of the venue rectangle, aligned with it.
    for sid, vid in (("race_pits", "race_circuit"), ("mx_deck", "mx_track")):
        w, d = spec[sid]["size"]
        rect, _m = venue[vid]
        region = (rect[0] - 80, rect[1] - 80, rect[2] + 80, rect[3] + 80)
        vc = ((rect[0] + rect[2]) / 2, (rect[1] + rect[3]) / 2)

        def cost(x, z, yaw, rect=rect, w=w, d=d, vc=vc):
            dist = ring_dist(x, z, w, d, yaw, rect)
            if dist > 40.0 or dist < VENUE_GROW + PAD_GROW:
                return math.inf
            # long axis parallel to the nearest venue edge, as a pit lane would be
            dx = max(rect[0] - x, 0, x - rect[2])
            dz = max(rect[1] - z, 0, z - rect[3])
            along_x = dz > dx
            if along_x != (yaw == 0.0):
                return math.inf
            return dist + 0.02 * math.hypot(x - vc[0], z - vc[1])
        r = f.best(w, d, (0.0, 90.0), region, cost)
        if r:
            dist = ring_dist(*r["origin"], w, d, r["yaw_deg"], rect)
            done(sid, r, f"{dist:.1f} m outside the {vid.replace('_', ' ')} rectangle (inside its blend margin is allowed), "
                         f"long axis parallel to the nearest venue edge")
        else:
            done(sid, None, "")

    # 1: pump plaza, beside the pump-track venue.
    w, d = spec["pump_plaza"]["size"]
    rect, _m = venue["pump_track"]
    anchor = (48.0, 152.0)
    grown = box(rect[0] - 14, rect[1] - 14, rect[2] + 14, rect[3] + 14)

    def cost_pump(x, z, yaw):
        from shapely.geometry import Polygon
        if Polygon(rails.rotated_rect(x, z, yaw, w, d)).intersects(grown):
            return math.inf
        dist = math.hypot(x - anchor[0], z - anchor[1])
        return dist if dist <= 120.0 else math.inf
    r = f.best(w, d, (0.0, 90.0), (anchor[0] - 130, anchor[1] - 130, anchor[0] + 130, anchor[1] + 130), cost_pump)
    parks_near = f.near_named(f.parks, anchor[0], anchor[1], 600.0)
    facts["parks_within_600m_of_pump_track"] = parks_near
    if r:
        from shapely.geometry import Polygon
        rp = Polygon(rails.rotated_rect(*r["origin"], r["yaw_deg"], w, d))
        inpark = [a["name"] or "(unnamed park)" for a in f.parks if a["poly"].intersects(rp)]
        done("pump_plaza", r, f"{math.hypot(r['origin'][0] - anchor[0], r['origin'][1] - anchor[1]):.0f} m from the pump-track origin, "
             f"{rp.distance(box(*rect)):.1f} m from its rectangle; "
             + (f"inside the OSM park {inpark}" if inpark else "not inside any OSM park polygon (open ground in the data)")
             + f"; nearest OSM parks: {parks_near[:3]}")
    else:
        done("pump_plaza", None, "")

    # 2: town podium. The OSM retail polygon "Oran Park Podium" and the pedestrian areas around it.
    w, d = spec["town_podium"]["size"]
    podium = [a for a in f.landuse if (a["name"] or "").lower().startswith("oran park podium")]
    plazas = [p for p in f.extras["plazas"] if math.hypot(*(p["pts"].mean(axis=0))) < 900.0]
    ped = shapely.STRtree([shapely.Polygon(p["pts"]) for p in plazas]) if plazas else None
    ped_geoms = [shapely.Polygon(p["pts"]) for p in plazas]
    facts["town_centre"] = {"podium_polygons": [a["id"] for a in podium],
                            "pedestrian_areas_within_900m": len(plazas)}

    def cost_town(x, z, yaw):
        dist = math.hypot(x, z)
        if dist > 900.0:
            return math.inf
        dp = min((g.distance(Point(x, z)) for g in ped_geoms), default=0.0)
        return dist + 0.5 * dp + (0.0 if yaw in (0.0, 90.0) else 15.0)
    r = None
    for rad in (400.0, 650.0, 900.0):
        r = f.best(w, d, tuple(float(a) for a in range(0, 180, 15)), (-rad, -rad, rad, rad),
                   lambda x, z, yaw, rad=rad: cost_town(x, z, yaw) if math.hypot(x, z) <= rad else math.inf)
        if r:
            break
    if r:
        x, z = r["origin"]
        dp = min((g.distance(Point(x, z)) for g in ped_geoms), default=float("nan"))
        dpod = min((a["poly"].distance(Point(x, z)) for a in podium), default=float("nan"))
        done("town_podium", r, f"{math.hypot(x, z):.0f} m from the town-centre origin, {dpod:.0f} m from the OSM retail polygon "
             f"'Oran Park Podium', {dp:.0f} m from the nearest OSM pedestrian area; nearest parks: "
             f"{f.near_named(f.parks, x, z, 250.0)[:3]}")
    else:
        done("town_podium", None, "")
    del ped

    # 3: industrial dock. Which industrial land is in the box?
    w, d = spec["industrial_dock"]["size"]
    ind = [a for a in f.landuse if a["type"] == "industrial"]
    itree = shapely.STRtree([a["poly"] for a in ind])
    places = {p["name"]: p for p in f.extras["places"] if p["place"] in ("suburb", "town", "village")}
    est = {}
    for name in ("Smeaton Grange", "Gregory Hills", "Narellan"):
        p = places.get(name)
        if p is None:
            est[name] = {"in_box": False}
            continue
        near = [a for a in ind if a["poly"].distance(Point(p["x"], p["z"])) < 1200.0]
        est[name] = {"in_box": abs(p["x"]) <= cfg.half and abs(p["z"]) <= cfg.half, "place_node": [round(p["x"]), round(p["z"])],
                     "industrial_polygons_within_1200m": len(near),
                     "industrial_ha_within_1200m": round(sum(a["poly"].area for a in near) / 1e4, 1)}
    facts["industrial_estates"] = est
    sg = places.get("Smeaton Grange", {"x": 1483.0, "z": 4430.0})
    pref = (1483.0, 4430.0)

    def cost_ind(x, z, yaw, whole=True):
        if whole:                                        # the whole rectangle inside one industrial polygon
            ok = len(itree.query(shapely.Polygon(rails.rotated_rect(x, z, yaw, w, d)), predicate="within"))
        else:                                            # fallback: the centre on industrial land
            ok = len(itree.query(Point(x, z), predicate="dwithin", distance=1.0))
        if not ok:
            return math.inf
        return 0.05 * math.hypot(x - pref[0], z - pref[1]) + (0.0 if yaw in (0.0, 90.0) else 5.0)
    region = (pref[0] - 1300, pref[1] - 1300, pref[0] + 1300, pref[1] + 1300)
    r = f.best(w, d, tuple(float(a) for a in range(0, 180, 15)), region, cost_ind, top=600)
    if r is None:
        r = f.best(w, d, tuple(float(a) for a in range(0, 180, 15)), region,
                   lambda x, z, yaw: cost_ind(x, z, yaw, False), top=600)
    if r:
        x, z = r["origin"]
        from shapely.geometry import Polygon
        rp = Polygon(rails.rotated_rect(x, z, r["yaw_deg"], w, d))
        share = sum(a["poly"].intersection(rp).area for a in ind) / rp.area
        done("industrial_dock", r, f"{100 * share:.0f} % of the rectangle is OSM landuse=industrial; {math.hypot(x - pref[0], z - pref[1]):.0f} m "
             f"from (1483, 4430) and {math.hypot(x - sg['x'], z - sg['z']):.0f} m from the Smeaton Grange place node")
    else:
        done("industrial_dock", None, "")

    # 4: overpass flow line, beside a real arterial bridge, long axis parallel to the road.
    w, d = spec["overpass_flow"]["size"]
    bridges = [wy for wy in f.ways if wy["kind"] == "road" and wy["rec"]["bridge"] and wy["hw"] in ARTERIAL
               and (np.abs(wy["pts"]) < cfg.half - 150).all()]
    facts["arterial_bridges"] = {"ways": len(bridges),
                                 "names": sorted({wy["tags"].get("name") or "(unnamed)" for wy in bridges})}
    road_ways = [wy for wy in f.ways if wy["kind"] == "road" and not wy["rec"]["tunnel"]]
    road_lines = [LineString(wy["pts"]) for wy in road_ways]
    road_tree = shapely.STRtree(road_lines)
    road_half = np.array([wy["width"] / 2 for wy in road_ways])
    best = None
    for wy in bridges:
        bline = LineString(wy["pts"])
        mid = rails.polyline_mid(wy["pts"])
        name = wy["tags"].get("name") or ""
        pref_name = -200.0 if name in ("The Northern Road", "Oran Park Drive") else 0.0
        # The ground beside a bridge is what it spans (a creek, another road), so the site sits beside the
        # approach: anchors along the same road up to 200 m either side of the bridge.
        near = [int(i) for i in road_tree.query(bline, predicate="dwithin", distance=200.0)
                if road_ways[int(i)]["hw"] in ARTERIAL and (road_ways[int(i)]["tags"].get("name") or "") == name]
        for i in near:
            rw = road_ways[i]
            c2, s2 = roads.resample(rw["pts"], 10.0)
            nrm, _ = roads.right_normals(c2)
            for a2, n2 in zip(c2, nrm):
                dist_b = float(bline.distance(Point(a2)))
                if dist_b > 200.0:
                    continue
                yaw = math.degrees(math.atan2(n2[0], n2[1])) % 180.0        # tangent = (n.z, -n.x); yaw = atan2(-t.z, t.x)
                for side in (-1, 1):
                    for gap in np.arange(6.0, 25.01, 1.0):
                        c = a2 + n2 * side * (rw["width"] / 2 + gap + d / 2)
                        score = pref_name + 0.1 * math.hypot(*c) + 0.5 * dist_b + gap
                        if best is not None and score >= best[0]:
                            continue
                        cor = rails.rotated_rect(c[0], c[1], yaw, w, d)
                        i0, j0 = (int(v) for v in f.px(cor[:, 0].min() - PAD_GROW, cor[:, 1].min() - PAD_GROW))
                        i1, j1 = (int(v) + 1 for v in f.px(cor[:, 0].max() + PAD_GROW, cor[:, 1].max() + PAD_GROW))
                        if i0 < 0 or j0 < 0 or i1 >= f.n or j1 >= f.n or f.blocked[j0:j1, i0:i1].any():
                            continue
                        r = f.exact(float(c[0]), float(c[1]), w, d, yaw)
                        if r is None:
                            continue
                        # Real clearances: 6-25 m from the edge of this road, at least 6 m from any carriageway.
                        rect = shapely.Polygon(cor)
                        own = float(rect.distance(road_lines[i])) - rw["width"] / 2
                        idx = road_tree.query(rect, predicate="dwithin", distance=40.0)
                        anyc = min((float(rect.distance(road_lines[int(k)])) - road_half[int(k)] for k in idx), default=99.0)
                        if not (6.0 <= own <= 25.0) or anyc < 6.0:
                            continue
                        total = score + r["relief_m"] * 20.0
                        if best is None or total < best[0]:
                            best = (total, r, wy, own, float(rect.distance(bline)))
    if best:
        _, r, wy, own, dist_b = best
        f.taken.append(r["aabb"])
        done("overpass_flow", r, f"alongside {wy['tags'].get('name') or 'an unnamed road'} (highway={wy['hw']}) at its bridge "
             f"(OSM way {wy['id']}, {rails.polyline_length(wy['pts']):.0f} m, centre {[round(float(v)) for v in rails.polyline_mid(wy['pts'])]}): "
             f"long axis parallel to the road, {own:.1f} m from the carriageway edge, {dist_b:.0f} m from the bridge way")
    else:
        done("overpass_flow", None, "")
    sites = [out[s["id"]] for s in SITES if s["id"] in out]
    return sites, facts


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--write", action="store_true", help="write hero_sites.json and the hero_sites block of tools/oran_park.json")
    a = ap.parse_args(argv)
    cfg = oranpark.Config()
    sites, facts = find_sites(cfg)
    print("facts:", json.dumps(facts, indent=1))
    if len(sites) != len(SITES):
        print(f"error: only {len(sites)} of {len(SITES)} sites found", file=sys.stderr)
    if a.write and sites:
        rc = rails.rails_config(cfg.raw.get("rails"))
        path = cfg.p(rc["hero_sites"])
        path.parent.mkdir(parents=True, exist_ok=True)
        low = bool(common.load_json(cfg.map_dir / "heightmaps" / "tiles.json").get("low_res_fallback", True))
        path.write_text(json.dumps({"schema": 1, "sites": sites}, indent=1) + "\n")
        doc = json.loads(cfg.path.read_text())
        doc["hero_sites"] = {"_note": "Written by tools/propose_oran_park_hero_sites.py --write (same block as "
                                      "game/world/hero_spots/hero_sites.json). yaw_deg about +Y as Godot's Basis(Vector3.UP, yaw); "
                                      "size = [width along local X, depth along local Z]; aabb = pad the game grades.",
                             "low_res_elevation": low, "clear_of": f"AABB + {PAD_GROW:g} m: buildings, road / path / water raster "
                             f"cells, lanes + {LANE_CLEAR:g} m, driveways, venue rectangles + {VENUE_GROW:g} m, the other sites",
                             "sites": sites}
        cfg.path.write_text(json.dumps(doc, indent=2) + "\n")
        print(f"wrote {path} and the hero_sites block of {cfg.path}")
    return 0 if len(sites) == len(SITES) else 1


if __name__ == "__main__":
    sys.exit(main())

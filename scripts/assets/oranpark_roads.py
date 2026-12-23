"""Roads of the Oran Park map: ways, left-hand lane graph, roundabouts, meshes.

Used by tools/build_oran_park_roads.py and tools/build_oran_park_terrain.py.
Numeric kinds, flags and turn codes are those of game/ai/road_graph.gd.
All geometry is in game metres (+x east, +z south, +y up).
"""
from __future__ import annotations

import math
import struct
import sys
from collections import Counter, defaultdict
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_map_data as bmd  # noqa: E402
import surfaces as sf  # noqa: E402
import oranpark  # noqa: E402

# game/ai/road_graph.gd
KIND_ROAD, KIND_LANEWAY, KIND_FOOTPATH, KIND_STEPS, KIND_TRAIL, KIND_CROSSING = range(6)
KIND_NAMES = ["road", "laneway", "footpath", "steps", "trail", "crossing"]
EF_ONEWAY, EF_ARTERIAL, EF_BRIDGE, EF_TUNNEL, EF_CAR_OK, EF_PED_OK, EF_BIKE_ONLY = (1 << i for i in range(7))
EF_JUNCTION, EF_SIGNAL, EF_GIVE_WAY, EF_DEAD_END, EF_ROUNDABOUT = (1 << i for i in range(7, 12))
# Extensions (bits the GDScript class does not use yet).
EF_LINK, EF_SHARED_LANE, EF_LIT, EF_STOP, EF_SHARED_PATH = (1 << i for i in range(12, 17))
FLAG_NAMES = {"oneway": EF_ONEWAY, "arterial": EF_ARTERIAL, "bridge": EF_BRIDGE, "tunnel": EF_TUNNEL,
              "car_ok": EF_CAR_OK, "ped_ok": EF_PED_OK, "bike_only": EF_BIKE_ONLY, "junction": EF_JUNCTION,
              "signal": EF_SIGNAL, "give_way": EF_GIVE_WAY, "dead_end": EF_DEAD_END,
              "roundabout": EF_ROUNDABOUT, "link": EF_LINK, "shared_lane": EF_SHARED_LANE, "lit": EF_LIT,
              "stop": EF_STOP, "shared_path": EF_SHARED_PATH}
TURN_NONE, TURN_STRAIGHT, TURN_LEFT, TURN_RIGHT, TURN_UTURN = range(5)

ARTERIAL = {"motorway", "trunk", "primary", "secondary"}
RANK = {"motorway": 9, "trunk": 8, "primary": 7, "secondary": 6, "tertiary": 5, "unclassified": 4,
        "residential": 3, "living_street": 2, "service": 1, "road": 3, "busway": 3}
KERBED = {"residential", "living_street", "tertiary", "tertiary_link", "secondary", "secondary_link",
          "primary", "primary_link", "unclassified", "road"}
MAX_EDGE_STEP_M = 15.0


# ------------------------------------------------------------------- ways --
def nsw_speed(tags: dict, hw: str, rec: dict) -> tuple[int, str]:
    """NSW defaults on top of the Phase 0 parser: 50 built-up, 10 shared zone, 40 tagged school zone."""
    speed, src = rec["maxspeed_kmh"], rec["maxspeed_source"]
    if src != "tag":
        if hw == "living_street" or tags.get("living_street") == "yes":
            return 10, "nsw_shared_zone"
        if tags.get("maxspeed:type") == "AU:school" or "school" in (tags.get("hazard") or ""):
            return 40, "nsw_school_zone"
        if hw in ("residential", "unclassified", "road", "tertiary", "tertiary_link"):
            return 50, "nsw_built_up_default"
        if hw in ("secondary", "secondary_link"):
            return 60, "nsw_arterial_default"
        if hw in ("primary", "primary_link"):
            return 70, "nsw_arterial_default"
        if hw in ("trunk",):
            return 80, "nsw_arterial_default"
    return speed, src


def collect_ways(cfg: oranpark.Config, data: dict) -> list[dict]:
    """Every usable highway way, in game metres, direction normalised (oneway=-1 reversed)."""
    out = []
    lim = cfg.half + cfg.raw.get("envelope_margin_m", 300.0)
    for way in data["ways"]:
        tags = way["tags"]
        kind = bmd.classify_way(tags)
        if kind is None or len(way["coords"]) < 2:
            continue
        a = np.asarray(way["coords"], dtype=np.float64)
        x, z = cfg.lonlat_to_game(a[:, 0], a[:, 1])
        pts = np.column_stack([x, z])
        if (np.abs(pts) > lim).all(axis=1).all() or pts[:, 0].min() > lim or pts[:, 0].max() < -lim \
                or pts[:, 1].min() > lim or pts[:, 1].max() < -lim:
            continue
        ids = list(way["nodes"])
        rec = bmd.way_record(way, kind)
        if rec.pop("_reverse"):
            pts, ids = pts[::-1].copy(), ids[::-1]
        # Drop repeated points (zero-length segments break offsets).
        keep = np.ones(len(pts), dtype=bool)
        keep[1:] = np.hypot(*(pts[1:] - pts[:-1]).T) > 1e-3
        if keep.sum() < 2:
            continue
        pts, ids = pts[keep], [i for i, k in zip(ids, keep) if k]
        hw = tags["highway"]
        rec["maxspeed_kmh"], rec["maxspeed_source"] = nsw_speed(tags, hw, rec)
        sw = (tags.get("sidewalk") or "").lower()
        left = sw in ("both", "left") or tags.get("sidewalk:left") == "yes" or tags.get("sidewalk:both") == "yes"
        right = sw in ("both", "right") or tags.get("sidewalk:right") == "yes" or tags.get("sidewalk:both") == "yes"
        kerbed = kind == "road" and hw in KERBED and rec["maxspeed_kmh"] <= 70 \
            and not rec["bridge"] and not rec["tunnel"]
        out.append({"id": way["id"], "kind": kind, "hw": hw, "tags": tags, "rec": rec, "pts": pts, "ids": ids,
                    "width": float(rec["width_m"]), "kerbed": kerbed, "sidewalk": (left, right),
                    "roundabout": bool(rec.get("roundabout")),
                    "paved": rec["surface_name"] in ("DryAsphalt", "PumpTarmac", "Wood", "PaintMetal")})
    out.sort(key=lambda w: w["id"])
    return out


def corridor_half_width(cfg: oranpark.Config, w: dict) -> tuple[float, float]:
    """(level half-width, blend distance) of the terrain corridor of a way."""
    r, t = cfg.raw["roads"], cfg.raw["terrain"]
    if w["kind"] == "road":
        extra = r["kerb_width_m"] + 1.0 if w["kerbed"] else 0.6
        if any(w["sidewalk"]):
            extra = r["kerb_width_m"] + r["verge_width_m"] + r["footpath_width_m"]
        return w["width"] / 2 + extra, float(t["road_shoulder_m"])
    return w["width"] / 2 + 0.3, 2.0


def resample(pts: np.ndarray, step: float) -> tuple[np.ndarray, np.ndarray]:
    """Keep every vertex, insert points so that no gap exceeds `step`. -> (points, arc length)."""
    seg = np.hypot(*(pts[1:] - pts[:-1]).T)
    out = [pts[0]]
    for i, d in enumerate(seg):
        n = max(1, int(math.ceil(d / step)))
        for k in range(1, n + 1):
            out.append(pts[i] + (pts[i + 1] - pts[i]) * (k / n))
    out = np.array(out)
    s = np.concatenate([[0.0], np.cumsum(np.hypot(*(out[1:] - out[:-1]).T))])
    return out, s


def right_normals(pts: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """Per-vertex unit normal pointing RIGHT of the direction of travel, and a mitre factor (clamped).

    Game x east / z south, seen from above with north up: heading east (1, 0) has
    its right hand to the south (0, 1), so right = (-dz, dx).
    """
    d = pts[1:] - pts[:-1]
    ln = np.maximum(np.hypot(d[:, 0], d[:, 1]), 1e-9)
    d = d / ln[:, None]
    t = np.zeros_like(pts)
    t[:-1] += d
    t[1:] += d
    tl = np.maximum(np.hypot(t[:, 0], t[:, 1]), 1e-9)
    t = t / tl[:, None]
    nrm = np.column_stack([-t[:, 1], t[:, 0]])
    # Mitre: 1 / cos(half the turn angle), clamped so hairpins do not explode.
    cos_half = np.ones(len(pts))
    cos_half[1:-1] = np.clip((d[:-1] * t[1:-1]).sum(axis=1), 0.5, 1.0)
    return nrm, 1.0 / cos_half


def offset_polyline(pts: np.ndarray, offset: float) -> np.ndarray:
    """Positive offset = to the right of travel, negative = left (as in lane_layout)."""
    if abs(offset) < 1e-6:
        return pts.copy()
    nrm, mitre = right_normals(pts)
    return pts + nrm * (offset * mitre)[:, None]


# ------------------------------------------------------------------ graph --
def find_junctions(ways: list[dict]) -> tuple[set, dict]:
    use: dict[int, list] = {}
    pos: dict[int, tuple] = {}
    for w in ways:
        ids = w["ids"]
        for j, nid in enumerate(ids):
            if nid:
                use.setdefault(nid, []).extend([w["id"]] * (1 if j in (0, len(ids) - 1) else 2))
                pos[nid] = (float(w["pts"][j][0]), float(w["pts"][j][1]))
    junction = {nid for nid, u in use.items() if len(u) != 2 or len(set(u)) > 1}
    return junction, use


def roundabout_groups(ways: list[dict]) -> list[dict]:
    """Connected groups of junction=roundabout ways -> ring description + direction check."""
    rb = [w for w in ways if w["roundabout"] and w["kind"] == "road"]
    parent = {}

    def find(a):
        while parent.setdefault(a, a) != a:
            parent[a] = parent[parent[a]]
            a = parent[a]
        return a

    node_way = {}
    for w in rb:
        find(("w", w["id"]))
        for nid in w["ids"]:
            if nid in node_way:
                parent[find(("w", w["id"]))] = find(("w", node_way[nid]))
            else:
                node_way[nid] = w["id"]
    groups = defaultdict(list)
    for w in rb:
        groups[find(("w", w["id"]))].append(w)
    out = []
    for gid, (_, members) in enumerate(sorted(groups.items(), key=lambda kv: min(m["id"] for m in kv[1])), 1):
        pts = np.vstack([m["pts"] for m in members])
        # Area centroid of the ring is biased by vertex density only slightly; use the bbox-robust mean of
        # resampled points instead.
        dense = np.vstack([resample(m["pts"], 1.0)[0] for m in members])
        c = dense.mean(axis=0)
        radius = float(np.hypot(*(dense - c).T).mean())
        cw = ccw = 0.0
        for m in members:
            a, b = m["pts"][:-1] - c, m["pts"][1:] - c
            cross = a[:, 0] * b[:, 1] - a[:, 1] * b[:, 0]   # > 0 in x/z (z south) = clockwise seen from above
            cw += float(cross[cross > 0].sum())
            ccw += float(-cross[cross < 0].sum())
        length = float(sum(np.hypot(*(m["pts"][1:] - m["pts"][:-1]).T).sum() for m in members))
        ring_nodes = set()
        for m in members:
            ring_nodes.update(n for n in m["ids"] if n)
        closed = abs(length - 2 * math.pi * radius) < 0.35 * 2 * math.pi * radius + 6.0
        width = float(np.mean([m["width"] for m in members]))
        out.append({"id": gid, "ways": sorted(m["id"] for m in members), "centre": [float(c[0]), float(c[1])],
                    "radius_m": round(radius, 2), "ring_length_m": round(length, 1),
                    "carriageway_width_m": round(width, 2),
                    "lanes": int(max(m["rec"]["lanes"]["forward"] for m in members)),
                    "clockwise": cw > ccw, "clockwise_share": round(cw / max(cw + ccw, 1e-9), 4),
                    "closed": bool(closed), "name": next((m["rec"]["name"] for m in members if m["rec"]["name"]), None),
                    "_nodes": ring_nodes, "_npts": len(pts)})
    return out


def parse_turn_lanes(value: str | None, n: int) -> list[set] | None:
    """'left|through|through;right' -> [{2}, {1}, {1, 3}] (TURN_* sets), kerbside (left) lane first."""
    if not value:
        return None
    parts = value.split("|")
    if len(parts) != n:
        return None
    out = []
    for p in parts:
        s = set()
        for tok in p.split(";"):
            tok = tok.strip()
            if tok in ("left", "slight_left", "sharp_left", "merge_to_left"):
                s.add(TURN_LEFT)
            elif tok in ("right", "slight_right", "sharp_right", "merge_to_right"):
                s.add(TURN_RIGHT)
            elif tok == "through":
                s.add(TURN_STRAIGHT)
            elif tok == "reverse":
                s.add(TURN_UTURN)
            elif tok in ("", "none"):
                s.update((TURN_STRAIGHT, TURN_LEFT, TURN_RIGHT))
        out.append(s or {TURN_STRAIGHT, TURN_LEFT, TURN_RIGHT})
    return out


def classify_turn(d_in: np.ndarray, d_out: np.ndarray) -> int:
    """Turn type from the heading at the end of the incoming lane to the start of the outgoing one."""
    cross = d_in[0] * d_out[1] - d_in[1] * d_out[0]   # > 0: clockwise seen from above = to the RIGHT
    dot = float(d_in @ d_out)
    ang = math.degrees(math.atan2(cross, dot))
    if abs(ang) <= 35.0:
        return TURN_STRAIGHT
    if abs(ang) >= 155.0:
        return TURN_UTURN
    return TURN_RIGHT if ang > 0 else TURN_LEFT


def build_graph(cfg: oranpark.Config, ways: list[dict], tagged_nodes: list[dict], height) -> dict:
    """Lane-level directed graph for left-hand traffic. `height` is an oranpark.HeightGrid (or None = flat)."""
    junction, use = find_junctions(ways)
    tag_of = {n["id"]: n["tags"] for n in tagged_nodes}
    rbs = [r for r in roundabout_groups(ways) if abs(r["centre"][0]) <= cfg.half and abs(r["centre"][1]) <= cfg.half]
    for k, r in enumerate(rbs, 1):
        r["id"] = k
    rb_of_way = {wid: r["id"] for r in rbs for wid in r["ways"]}
    rb_of_node = {nid: r["id"] for r in rbs for nid in r["_nodes"]}
    lim = cfg.half

    def yat(p):
        return np.asarray(height.sample(p[:, 0], p[:, 1]), dtype=np.float64) if height is not None else np.zeros(len(p))

    node_index: dict[int, int] = {}
    nodes = {"osm_id": [], "x": [], "y": [], "z": [], "control": [], "roundabout": [], "degree": []}
    CONTROL = {"traffic_signals": 1, "stop": 2, "give_way": 3, "mini_roundabout": 4, "crossing": 5,
               "turning_circle": 6}

    def node(nid: int, p) -> int:
        if nid not in node_index:
            node_index[nid] = len(nodes["x"])
            nodes["osm_id"].append(nid)
            nodes["x"].append(float(p[0]))
            nodes["z"].append(float(p[1]))
            nodes["y"].append(float(yat(np.array([p]))[0]))
            nodes["control"].append(CONTROL.get(tag_of.get(nid, {}).get("highway"), 0))
            nodes["roundabout"].append(rb_of_node.get(nid, 0))
            nodes["degree"].append(len(use.get(nid, [])))
        return node_index[nid]

    segments, edges = [], []
    CTRL_KIND = {"traffic_signals": 1, "stop": 2, "give_way": 3}
    # Split ways into segments between junction nodes.
    for w in ways:
        ids, pts = w["ids"], w["pts"]
        last_junction = max((j for j in range(1, len(ids)) if ids[j] in junction or j == len(ids) - 1), default=0)
        start = 0
        for j in range(1, len(ids)):
            if ids[j] in junction or j == len(ids) - 1:
                seg_pts = pts[start:j + 1]
                a_id, b_id = ids[start], ids[j]
                start_j, start = start, j
                if not a_id or not b_id or len(seg_pts) < 2:
                    continue
                # Keep a segment when any part of it is inside the square.
                if (np.abs(seg_pts) > lim).any(axis=1).all():
                    continue
                dense, s = resample(seg_pts, MAX_EDGE_STEP_M)
                if s[-1] < 0.05:
                    continue
                rec = w["rec"]
                # Bridges and tunnels do not follow the terrain: straight grade between the ends.
                if rec["bridge"] or rec["tunnel"]:
                    y_ends = yat(dense[[0, -1]])
                    y = y_ends[0] + (y_ends[1] - y_ends[0]) * (s / s[-1])
                else:
                    y = yat(dense)
                # Signs and signals are usually mapped on the approach (a node of the way just before the
                # junction), not on the junction node: remember them with their position along the segment.
                ctrl = []
                if w["kind"] == "road":
                    arc = np.concatenate([[0.0], np.cumsum(np.hypot(*(seg_pts[1:] - seg_pts[:-1]).T))])
                    for q in range(start_j, j + 1):
                        t = tag_of.get(ids[q])
                        if t and t.get("highway") in CTRL_KIND:
                            ctrl.append((CTRL_KIND[t["highway"]], float(arc[q - start_j]),
                                         t.get("traffic_signals:direction") or t.get("direction")))
                segments.append({"way": w, "a": node(a_id, seg_pts[0]), "b": node(b_id, seg_pts[-1]),
                                 "pts": dense, "y": y, "length": float(s[-1]), "first_vertex": start_j,
                                 "ctrl": ctrl, "first": start_j == 0, "last": j == last_junction})

    # Lanes.
    by_seg: dict[int, list[int]] = defaultdict(list)
    for si, seg in enumerate(segments):
        w, rec = seg["way"], seg["way"]["rec"]
        hw = w["hw"]
        base_flags = 0
        if rec["bridge"]:
            base_flags |= EF_BRIDGE
        if rec["tunnel"]:
            base_flags |= EF_TUNNEL
        if rec["lit"]:
            base_flags |= EF_LIT
        rb_id = rb_of_way.get(w["id"], 0)
        if w["kind"] == "road":
            lanes = rec["lanes"]
            kind = KIND_LANEWAY if rec.get("laneway") else KIND_ROAD
            flags = base_flags | (EF_CAR_OK if rec["car_passable"] else 0)
            if rec["oneway"]:
                flags |= EF_ONEWAY
            if hw in ARTERIAL:
                flags |= EF_ARTERIAL
            if hw.endswith("_link"):
                flags |= EF_LINK
            if rb_id:
                flags |= EF_ROUNDABOUT
            if hw not in ("motorway", "motorway_link") and w["tags"].get("foot") != "no":
                flags |= EF_PED_OK if hw in ("living_street", "service") else 0
            centres = list(lanes["centres"])
            if lanes["shared_single_lane"]:
                centres = [{"dir": 1, "index": 0, "offset_m": 0.0}, {"dir": -1, "index": 0, "offset_m": 0.0}]
                flags |= EF_SHARED_LANE
            # turn:lanes describes the END of the way: only its last segment (first, for the backward lanes).
            turn_f = parse_turn_lanes(w["tags"].get("turn:lanes") or w["tags"].get("turn:lanes:forward"),
                                      lanes["forward"]) if seg["last"] else None
            turn_b = parse_turn_lanes(w["tags"].get("turn:lanes:backward"), lanes["backward"]) if seg["first"] else None

            def approach_control(direction: int) -> int:
                best = 0
                for kind_c, pos, dtag in seg["ctrl"]:
                    to_end = seg["length"] - pos if direction > 0 else pos
                    if dtag in ("forward", "backward") and (dtag == "forward") != (direction > 0):
                        continue
                    if dtag not in ("forward", "backward") and to_end > seg["length"] / 2 + 0.01 and not rec["oneway"]:
                        continue
                    if to_end > 90.0:
                        continue
                    best = kind_c if best == 0 else min(best, kind_c)
                return best
            for c in centres:
                poly = offset_polyline(seg["pts"], c["offset_m"])
                y = seg["y"]
                if c["dir"] < 0:
                    poly, y = poly[::-1], y[::-1]
                tl = (turn_f if c["dir"] > 0 else turn_b)
                edges.append({"seg": si, "from": seg["a"] if c["dir"] > 0 else seg["b"],
                              "to": seg["b"] if c["dir"] > 0 else seg["a"], "dir": c["dir"], "lane": c["index"],
                              "lanes_in_dir": lanes["forward"] if c["dir"] > 0 else max(lanes["backward"], 1),
                              "kind": kind, "flags": flags, "width": lanes["lane_width_m"],
                              "speed": rec["maxspeed_kmh"] / 3.6, "surface": rec["surface"],
                              "pts": poly, "y": y, "length": seg["length"], "roundabout": rb_id,
                              "turns": tl[c["index"]] if tl and c["index"] < len(tl) else None,
                              "ctrl": approach_control(c["dir"]),
                              "rank": RANK.get(hw.replace("_link", ""), 1) + (10 if rb_id else 0)})
                by_seg[si].append(len(edges) - 1)
        else:
            if rec.get("steps"):
                kind = KIND_STEPS
            elif hw in ("track", "bridleway") or (hw == "path" and not w["paved"]):
                kind = KIND_TRAIL
            elif hw == "footway" and w["tags"].get("footway") == "crossing":
                kind = KIND_CROSSING
            else:
                kind = KIND_FOOTPATH
            flags = base_flags | EF_PED_OK
            foot = w["tags"].get("foot")
            if hw == "cycleway":
                if foot in ("yes", "designated") or w["tags"].get("segregated") == "no":
                    flags |= EF_SHARED_PATH
                else:
                    flags = (flags & ~EF_PED_OK) | EF_BIKE_ONLY
            if rec["car_passable"]:
                flags |= EF_CAR_OK
            if rec["oneway"]:
                flags |= EF_ONEWAY
            if kind == KIND_CROSSING and w["tags"].get("crossing") == "traffic_signals":
                flags |= EF_SIGNAL
            for d in ((1,) if rec["oneway"] else (1, -1)):
                poly, y = (seg["pts"], seg["y"]) if d > 0 else (seg["pts"][::-1], seg["y"][::-1])
                edges.append({"seg": si, "from": seg["a"] if d > 0 else seg["b"], "to": seg["b"] if d > 0 else seg["a"],
                              "dir": d, "lane": 0, "lanes_in_dir": 1, "kind": kind, "flags": flags,
                              "width": w["width"], "speed": rec["maxspeed_kmh"] / 3.6, "surface": rec["surface"],
                              "pts": poly, "y": y, "length": seg["length"], "roundabout": 0, "turns": None, "rank": 0,
                              "ctrl": 0})
                by_seg[si].append(len(edges) - 1)

    # Lane neighbours within a segment.
    for si, eids in by_seg.items():
        look = {(edges[e]["dir"], edges[e]["lane"]): e for e in eids}
        nf = max((edges[e]["lane"] for e in eids if edges[e]["dir"] > 0), default=-1) + 1
        nb = max((edges[e]["lane"] for e in eids if edges[e]["dir"] < 0), default=-1) + 1
        for e in eids:
            ed = edges[e]
            d, i = ed["dir"], ed["lane"]
            n_same = nf if d > 0 else nb
            n_opp = nb if d > 0 else nf
            ed["left"] = look.get((d, i - 1), -1)          # lane 0 is the kerbside = leftmost lane
            ed["right"] = look.get((d, i + 1), -1)
            # Oncoming lane next to the centre line: the innermost lane of the other direction.
            ed["opposite"] = look.get((-d, n_opp - 1), -1) if (n_opp and i == n_same - 1) else \
                (look.get((-d, 0), -1) if ed["kind"] != KIND_ROAD and ed["kind"] != KIND_LANEWAY else -1)

    # Connections at nodes.
    out_at, in_at = defaultdict(list), defaultdict(list)
    for ei, ed in enumerate(edges):
        out_at[ed["from"]].append(ei)
        in_at[ed["to"]].append(ei)

    def heading(ed, end: bool):
        p = ed["pts"]
        v = (p[-1] - p[-2]) if end else (p[1] - p[0])
        return v / max(np.hypot(*v), 1e-9)

    for ed in edges:
        if ed["ctrl"] == 1 and nodes["control"][ed["to"]] in (0, 5):
            nodes["control"][ed["to"]] = 1
    connections = []
    is_car = lambda ed: ed["kind"] in (KIND_ROAD, KIND_LANEWAY) and ed["flags"] & EF_CAR_OK  # noqa: E731
    for n_idx in range(len(nodes["x"])):
        ins, outs = in_at.get(n_idx, []), out_at.get(n_idx, [])
        control = nodes["control"][n_idx]
        car_ins = [e for e in ins if is_car(edges[e])]
        car_outs = [e for e in outs if is_car(edges[e])]
        segs_here = {edges[e]["seg"] for e in car_ins + car_outs}
        top_rank = max((edges[e]["rank"] for e in car_ins), default=0)
        n_top = len({edges[e]["seg"] for e in car_ins if edges[e]["rank"] == top_rank})
        for ei in car_ins:
            a = edges[ei]
            n_before = len(connections)
            d_in = heading(a, True)
            options = []
            for eo in car_outs:
                b = edges[eo]
                if b["seg"] == a["seg"]:
                    if len(segs_here) == 1 and b["dir"] != a["dir"]:
                        options.append((eo, TURN_UTURN))
                    continue
                options.append((eo, classify_turn(d_in, heading(b, False))))
            if not options:
                continue
            n_in = a["lanes_in_dir"]
            allowed = a["turns"]
            # Give way: lower class than the best approach, or a sign, or entering a roundabout.
            entering_rb = bool(nodes["roundabout"][n_idx]) and not a["roundabout"]
            minor = a["rank"] < top_rank or (n_top > 2 and not a["roundabout"])
            turns_present = {t for _, t in options}
            for eo, turn in options:
                b = edges[eo]
                n_out = b["lanes_in_dir"]
                if turn == TURN_UTURN:
                    ok, lane_to = a["lane"] == n_in - 1, n_out - 1
                elif allowed is not None:
                    ok = turn in allowed or (turn not in turns_present)
                    lane_to = 0 if turn == TURN_LEFT else n_out - 1 if turn == TURN_RIGHT else min(a["lane"], n_out - 1)
                elif turn == TURN_LEFT:
                    ok, lane_to = a["lane"] == 0, 0
                elif turn == TURN_RIGHT:
                    ok, lane_to = a["lane"] == n_in - 1, n_out - 1
                else:
                    ok, lane_to = True, min(a["lane"], n_out - 1)
                    if n_out > n_in and a["lane"] == n_in - 1:
                        lane_to = None  # the inner lane may fan out into every extra lane
                if b["roundabout"] or a["roundabout"]:
                    # Entering / circulating / leaving: any lane pairing that keeps the lane order.
                    ok, lane_to = True, min(a["lane"], n_out - 1)
                    if n_out > n_in and a["lane"] == n_in - 1:
                        lane_to = None
                    if a["roundabout"] and not b["roundabout"]:
                        ok = a["lane"] == 0 or n_in == 1 or n_out > 1   # exits leave from the outer (kerb) lane
                        lane_to = min(a["lane"], n_out - 1)
                if not ok:
                    continue
                if lane_to is not None and b["lane"] != lane_to:
                    continue
                if lane_to is None and b["lane"] < n_in - 1:
                    continue
                f = 0
                if control == 1:
                    f |= EF_SIGNAL
                if entering_rb and b["roundabout"]:
                    f |= EF_GIVE_WAY
                elif control == 2 or a["ctrl"] == 2:
                    f |= EF_STOP | EF_GIVE_WAY
                elif control in (3, 4) or a["ctrl"] == 3:
                    f |= EF_GIVE_WAY
                elif minor and control != 1:
                    f |= EF_GIVE_WAY
                if turn == TURN_RIGHT and control != 1 and not b["roundabout"]:
                    f |= EF_GIVE_WAY          # right turns cross the oncoming stream in left-hand traffic
                if turn == TURN_UTURN:
                    f |= EF_DEAD_END
                if b["roundabout"] or a["roundabout"]:
                    f |= EF_ROUNDABOUT
                connections.append((ei, eo, turn, f))
            if len(connections) == n_before:
                # The lane rules left this lane without a way out (odd tagging, lane drops): fall back to
                # "every way out, nearest lane", so that traffic never strands at an interior junction.
                for eo, turn in options:
                    b = edges[eo]
                    if b["lane"] == min(a["lane"], b["lanes_in_dir"] - 1):
                        connections.append((ei, eo, turn, EF_GIVE_WAY | (EF_SIGNAL if control == 1 else 0)))
    # Dead ends that the loop above could not turn around (the only other arm is one-way inbound).
    has_out = {c[0] for c in connections}
    for ei, a in enumerate(edges):
        if ei in has_out or not is_car(a) or a["flags"] & EF_ONEWAY:
            continue
        back = [eo for eo in out_at.get(a["to"], []) if edges[eo]["seg"] == a["seg"] and edges[eo]["dir"] != a["dir"]
                and is_car(edges[eo])]
        if back:
            connections.append((ei, max(back, key=lambda e: edges[e]["lane"]), TURN_UTURN, EF_DEAD_END | EF_GIVE_WAY))
    # Lanes that reach a junction without any way out (data errors, map edge) are reported.
    has_out = {c[0] for c in connections}
    # Approach flags on the lane itself (what the lane meets at its end).
    for ei, ed in enumerate(edges):
        c = nodes["control"][ed["to"]]
        if ed["kind"] not in (KIND_ROAD, KIND_LANEWAY):
            continue
        if c == 1:
            ed["flags"] |= EF_SIGNAL
        elif c in (2, 3, 4) or ed["ctrl"] in (2, 3):
            ed["flags"] |= EF_GIVE_WAY | (EF_STOP if (c == 2 or ed["ctrl"] == 2) else 0)
        if nodes["roundabout"][ed["to"]] and not ed["roundabout"] and is_car(ed):
            ed["flags"] |= EF_GIVE_WAY
    # Signal controllers: signalised nodes closer than 45 m form one junction (dual carriageways).
    sig_nodes = [i for i, c in enumerate(nodes["control"]) if c == 1]
    parent = {i: i for i in sig_nodes}

    def find(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i
    cell = defaultdict(list)
    for i in sig_nodes:
        cell[(int(nodes["x"][i] // 45), int(nodes["z"][i] // 45))].append(i)
    for (gx, gz), members in cell.items():
        for dx in (-1, 0, 1):
            for dz in (-1, 0, 1):
                for j in cell.get((gx + dx, gz + dz), ()):
                    for i in members:
                        if i < j and math.hypot(nodes["x"][i] - nodes["x"][j], nodes["z"][i] - nodes["z"][j]) < 45.0:
                            parent[find(i)] = find(j)
    groups = defaultdict(list)
    for i in sig_nodes:
        groups[find(i)].append(i)
    nodes["signal"] = [0] * len(nodes["x"])
    signals = []
    for sid, (_, members) in enumerate(sorted(groups.items(), key=lambda kv: min(kv[1])), 1):
        for i in members:
            nodes["signal"][i] = sid
        signals.append({"id": sid, "nodes": sorted(members),
                        "centre": [round(float(np.mean([nodes[k][i] for i in members])), 2) for k in ("x", "y", "z")],
                        "approach_edges": sorted(e for i in members for e in in_at.get(i, []) if is_car(edges[e]))})
    return {"nodes": nodes, "segments": segments, "edges": edges, "connections": connections, "signals": signals,
            "roundabouts": rbs, "node_index": node_index, "junction": junction,
            "dead_lanes": [ei for ei, ed in enumerate(edges) if is_car(ed) and ei not in has_out]}


def strongly_connected(n: int, adj: list[list[int]]) -> list[int]:
    """Iterative Tarjan. -> component id per vertex."""
    index = [-1] * n
    low = [0] * n
    on = [False] * n
    comp = [-1] * n
    stack, counter, ncomp = [], 0, 0
    for root in range(n):
        if index[root] != -1:
            continue
        work = [(root, 0)]
        index[root] = low[root] = counter
        counter += 1
        stack.append(root)
        on[root] = True
        while work:
            v, i = work[-1]
            if i < len(adj[v]):
                work[-1] = (v, i + 1)
                u = adj[v][i]
                if index[u] == -1:
                    index[u] = low[u] = counter
                    counter += 1
                    stack.append(u)
                    on[u] = True
                    work.append((u, 0))
                elif on[u]:
                    low[v] = min(low[v], index[u])
            else:
                work.pop()
                if work:
                    low[work[-1][0]] = min(low[work[-1][0]], low[v])
                if low[v] == index[v]:
                    while True:
                        u = stack.pop()
                        on[u] = False
                        comp[u] = ncomp
                        if u == v:
                            break
                    ncomp += 1
    return comp


def validate_graph(cfg: oranpark.Config, g: dict) -> dict:
    edges, conns = g["edges"], g["connections"]
    car = [i for i, e in enumerate(edges) if e["kind"] in (KIND_ROAD, KIND_LANEWAY) and e["flags"] & EF_CAR_OK]
    idx = {e: k for k, e in enumerate(car)}
    adj = [[] for _ in car]
    for a, b, _, _ in conns:
        if a in idx and b in idx:
            adj[idx[a]].append(idx[b])
    comp = strongly_connected(len(car), adj)
    km = defaultdict(float)
    for k, e in enumerate(car):
        km[comp[k]] += edges[e]["length"] / 1000.0
    total_km = sum(km.values())
    biggest = max(km.values()) if km else 0.0
    main = max(km, key=km.get) if km else -1
    # Weak connectivity (direction ignored): separates "one-way carriageway that enters or leaves the map"
    # from lanes that are really cut off.
    wp = list(range(len(car)))

    def wfind(i):
        while wp[i] != i:
            wp[i] = wp[wp[i]]
            i = wp[i]
        return i
    for k, outs in enumerate(adj):
        for u in outs:
            wp[wfind(k)] = wfind(u)
    wkm = defaultdict(float)
    for k, e in enumerate(car):
        wkm[wfind(k)] += edges[e]["length"] / 1000.0
    weak_share = (max(wkm.values()) / total_km) if total_km else 0.0
    lane_hist = Counter()
    for s in g["segments"]:
        if s["way"]["kind"] == "road":
            lane_hist[int(s["way"]["rec"]["lanes"]["total"])] += 1
    by_kind = defaultdict(float)
    for e in edges:
        by_kind[KIND_NAMES[e["kind"]]] += e["length"] / 1000.0
    rb = g["roundabouts"]
    ring_ok = 0
    for r in rb:
        # Every ring lane must be one-way and the ring must run clockwise (left-hand traffic).
        ring_edges = [e for e in edges if e["roundabout"] == r["id"]]
        r["ring_lanes"] = len(ring_edges)
        r["consistent"] = bool(r["clockwise"] and r["clockwise_share"] > 0.98
                               and all(e["flags"] & EF_ONEWAY for e in ring_edges) and ring_edges)
        ring_ok += r["consistent"]
    nodes = g["nodes"]
    return {
        "nodes": len(nodes["x"]), "segments": len(g["segments"]), "lane_edges": len(edges),
        "car_lane_edges": len(car), "connections": len(conns),
        "lane_km_total": round(sum(by_kind.values()), 1),
        "lane_km_by_kind": {k: round(v, 1) for k, v in by_kind.items()},
        "car_lane_km": round(total_km, 1),
        "largest_scc_share_of_car_lane_km": round(biggest / total_km, 4) if total_km else 0.0,
        "largest_weakly_connected_share_of_car_lane_km": round(weak_share, 4),
        "scc_count": len(km), "signal_controllers": len(g.get("signals", [])), "car_lanes_outside_main_scc": int(sum(1 for k in comp if k != main)),
        "segments_by_total_lanes": {str(k): v for k, v in sorted(lane_hist.items())},
        "roundabouts": len(rb), "roundabouts_clockwise_consistent": int(ring_ok),
        "roundabouts_closed_ring": int(sum(r["closed"] for r in rb)),
        "mini_roundabouts": int(sum(1 for c in nodes["control"] if c == 4)),
        "signal_nodes": int(sum(1 for c in nodes["control"] if c == 1)),
        "stop_nodes": int(sum(1 for c in nodes["control"] if c == 2)),
        "give_way_nodes": int(sum(1 for c in nodes["control"] if c == 3)),
        "crossing_nodes": int(sum(1 for c in nodes["control"] if c == 5)),
        "car_lanes_without_exit": len(g["dead_lanes"]),
        "_main_scc": {car[k] for k in range(len(car)) if comp[k] == main},
    }


# ------------------------------------------------------------ serialising --
def graph_document(cfg: oranpark.Config, g: dict, report: dict) -> tuple[dict, bytes]:
    """-> (road_graph.json document, road_graph.bin bytes). Schema in docs/ORAN_PARK.md."""
    nodes, edges = g["nodes"], g["edges"]
    main = report.get("_main_scc", set())
    r2 = lambda v: round(float(v), 2)  # noqa: E731
    e0, n0 = cfg.origin_en
    poly_off, flat = [0], []
    chunk_edges = defaultdict(set)
    for ei, e in enumerate(edges):
        for (x, z), y in zip(e["pts"], e["y"]):
            flat += [r2(x), r2(y), r2(z)]
            cx, cz = cfg.chunk_of(x, z)
            if cfg.in_world(cx, cz):
                chunk_edges[cz * cfg.n + cx].add(ei)
        poly_off.append(len(flat) // 3)
    rbs = []
    for r in g["roundabouts"]:
        cy = 0.0
        ids = [g["node_index"][n] for n in sorted(r["_nodes"]) if n in g["node_index"]]
        if ids:
            cy = float(np.mean([nodes["y"][i] for i in ids]))
        rbs.append({"id": r["id"], "centre": [r2(r["centre"][0]), r2(cy), r2(r["centre"][1])],
                    "radius_m": r["radius_m"], "carriageway_width_m": r["carriageway_width_m"],
                    "lanes": r["lanes"], "clockwise": r["clockwise"], "consistent": r.get("consistent", False),
                    "closed": r["closed"], "name": r["name"], "ways": r["ways"], "nodes": ids,
                    "chunk": list(cfg.chunk_of(*r["centre"]))})
    segs = [{"way": s["way"]["id"], "class": s["way"]["hw"], "name": s["way"]["rec"]["name"],
             "ref": s["way"]["rec"]["ref"], "a": s["a"], "b": s["b"], "length_m": r2(s["length"])}
            for s in g["segments"]]
    doc = {
        "schema": 1, "map": cfg.raw["name"], "crs": cfg.crs, "origin_en": [round(e0, 3), round(n0, 3)],
        "axes": "+x east, +z south, +y up; game metres, origin = Oran Park Town Centre",
        "driving_side": "left", "roundabout_direction": "clockwise",
        "kinds": KIND_NAMES, "flags": FLAG_NAMES,
        "turns": ["none", "straight", "left", "right", "uturn"],
        "node_controls": ["none", "traffic_signals", "stop", "give_way", "mini_roundabout", "crossing", "turning_circle"],
        "attribution": oranpark.OSM_CREDIT,
        "report": {k: v for k, v in report.items() if not k.startswith("_")},
        "nodes": {"count": len(nodes["x"]), "osm_id": nodes["osm_id"],
                  "pos": [v for i in range(len(nodes["x"])) for v in (r2(nodes["x"][i]), r2(nodes["y"][i]), r2(nodes["z"][i]))],
                  "control": nodes["control"], "roundabout": nodes["roundabout"], "degree": nodes["degree"],
                  "signal": nodes.get("signal", [0] * len(nodes["x"]))},
        "segments": segs,
        "edges": {"count": len(edges),
                  "from": [e["from"] for e in edges], "to": [e["to"] for e in edges],
                  "segment": [e["seg"] for e in edges], "dir": [e["dir"] for e in edges],
                  "lane": [e["lane"] for e in edges], "lanes_in_dir": [e["lanes_in_dir"] for e in edges],
                  "kind": [e["kind"] for e in edges], "flags": [e["flags"] for e in edges],
                  "length_m": [r2(e["length"]) for e in edges], "width_m": [r2(e["width"]) for e in edges],
                  "speed_mps": [r2(e["speed"]) for e in edges], "surface": [e["surface"] for e in edges],
                  "left": [e["left"] for e in edges], "right": [e["right"] for e in edges],
                  "opposite": [e["opposite"] for e in edges], "roundabout": [e["roundabout"] for e in edges],
                  "in_main_component": [1 if i in main else 0 for i in range(len(edges))],
                  "poly_offset": poly_off, "poly_xyz": flat},
        "connections": {"count": len(g["connections"]), "from_edge": [c[0] for c in g["connections"]],
                        "to_edge": [c[1] for c in g["connections"]], "turn": [c[2] for c in g["connections"]],
                        "flags": [c[3] for c in g["connections"]]},
        "roundabouts": rbs, "signals": g.get("signals", []),
        "chunk_edges": {str(k): sorted(v) for k, v in sorted(chunk_edges.items())},
    }
    # Binary twin: little-endian, see docs/ORAN_PARK.md. Strings (names) stay in the JSON only.
    ed = doc["edges"]
    conn = doc["connections"]
    parts = [struct.pack("<4sIIIIII", b"OPRG", 1, len(nodes["x"]), len(edges), len(conn["from_edge"]),
                         len(flat) // 3, len(rbs))]
    parts.append(np.asarray(doc["nodes"]["pos"], dtype="<f4").tobytes())
    parts.append(np.asarray(nodes["control"], dtype="u1").tobytes() + b"\0" * ((4 - len(nodes["x"]) % 4) % 4))
    parts.append(np.asarray(nodes["roundabout"], dtype="<u2").tobytes() + b"\0" * ((4 - (2 * len(nodes["x"])) % 4) % 4))
    for key, dt in (("from", "<i4"), ("to", "<i4"), ("flags", "<u4"), ("left", "<i4"), ("right", "<i4"),
                    ("opposite", "<i4"), ("length_m", "<f4"), ("width_m", "<f4"), ("speed_mps", "<f4"),
                    ("poly_offset", "<u4")):
        parts.append(np.asarray(ed[key], dtype=dt).tobytes())
    packed = np.zeros((len(edges), 4), dtype="u1")
    packed[:, 0] = ed["kind"]
    packed[:, 1] = ed["surface"]
    packed[:, 2] = ed["lane"]
    packed[:, 3] = ed["lanes_in_dir"]
    parts.append(packed.tobytes())
    parts.append(np.asarray(ed["roundabout"], dtype="<u2").tobytes() + b"\0" * ((4 - (2 * len(edges)) % 4) % 4))
    parts.append(np.asarray(flat, dtype="<f4").tobytes())
    c = np.zeros((len(conn["from_edge"]), 3), dtype="<u4")
    c[:, 0], c[:, 1] = conn["from_edge"], conn["to_edge"]
    c[:, 2] = np.asarray(conn["turn"], dtype=np.uint32) | (np.asarray(conn["flags"], dtype=np.uint32) << 8)
    parts.append(c.tobytes())
    rb = np.zeros((len(rbs), 5), dtype="<f4")
    for i, r in enumerate(rbs):
        rb[i] = (*r["centre"], r["radius_m"], r["lanes"])
    parts.append(rb.tobytes())
    return doc, b"".join(parts)


# ------------------------------------------------------------------ meshes --
class MeshBuf:
    """Accumulates indexed triangles for one material."""

    def __init__(self):
        self.p, self.n, self.uv, self.i = [], [], [], []
        self.count = 0

    def add(self, pos, nrm, uv, idx):
        pos = np.asarray(pos, dtype=np.float32)
        self.p.append(pos)
        self.n.append(np.asarray(nrm, dtype=np.float32))
        self.uv.append(np.asarray(uv, dtype=np.float32))
        self.i.append(np.asarray(idx, dtype=np.uint32) + self.count)
        self.count += len(pos)

    def strip(self, a: np.ndarray, b: np.ndarray, uva: np.ndarray, uvb: np.ndarray, normal=None, mask=None):
        """Quad strip between polylines a and b ((N, 3) each, a on the LEFT of travel): faces up."""
        n = len(a)
        if n < 2:
            return
        pos = np.empty((2 * n, 3), dtype=np.float32)
        pos[0::2], pos[1::2] = a, b
        uv = np.empty((2 * n, 2), dtype=np.float32)
        uv[0::2], uv[1::2] = uva, uvb
        k = np.arange(n - 1, dtype=np.uint32) * 2
        if mask is not None:
            k = k[np.asarray(mask[:-1]) & np.asarray(mask[1:])]
            if len(k) == 0:
                return
        # a = left, b = right of travel: (a0, b0, a1) is counter-clockwise seen from above (+Y) in game
        # space (x east, z south), so the strip faces up. tests/test_oran_park.py checks the normal.
        idx = np.column_stack([k, k + 1, k + 2, k + 1, k + 3, k + 2]).reshape(-1)
        if normal is None:
            tri = pos[idx].reshape(-1, 3, 3)
            fn = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
            nrm = np.zeros_like(pos)
            np.add.at(nrm, idx, np.repeat(fn, 3, axis=0))
            ln = np.maximum(np.linalg.norm(nrm, axis=1), 1e-9)
            nrm = nrm / ln[:, None]
            nrm[ln < 1e-8] = (0, 1, 0)
        else:
            nrm = np.tile(np.asarray(normal, dtype=np.float32), (2 * n, 1))
        self.add(pos, nrm, uv, idx)

    def arrays(self):
        if not self.p:
            return None
        return {"positions": np.vstack(self.p), "normals": np.vstack(self.n), "uvs": np.vstack(self.uv),
                "indices": np.concatenate(self.i)}

    @property
    def triangles(self) -> int:
        return sum(len(i) for i in self.i) // 3


ROAD_MATERIALS = {
    # name: (base colour, roughness, ebike::Surface name or None = no collision)
    "mat_road_asphalt": ((0.16, 0.16, 0.17), 0.9, "DryAsphalt"),
    "mat_road_asphalt_arterial": ((0.27, 0.27, 0.28), 0.85, "DryAsphalt"),
    "mat_kerb_concrete": ((0.62, 0.62, 0.60), 0.8, "PumpTarmac"),
    "mat_footpath_concrete": ((0.68, 0.67, 0.64), 0.85, "PumpTarmac"),
    "mat_road_marking": ((0.92, 0.92, 0.90), 0.6, None),
    "mat_roundabout_island": ((0.33, 0.40, 0.22), 0.95, "Grass"),
    "mat_bridge_deck": ((0.55, 0.55, 0.54), 0.8, "PumpTarmac"),
}
# u ranges of the road-marking atlas (4 columns): solid, dashed lane line (3 m on / 9 m off), double solid, give-way.
MARK_U = {"solid": (0.0, 0.25), "dashed": (0.25, 0.5), "double": (0.5, 0.75), "giveway": (0.75, 1.0)}
MARK_V_METRES = 12.0


def build_road_meshes(cfg: oranpark.Config, ways: list[dict], rbs: list[dict], height, chunks: set) -> dict:
    """-> {(cx, cz): {"visual": {material: MeshBuf}, "collision": {surface name: MeshBuf}, "stats": {...}}}"""
    import shapely
    from shapely.geometry import LineString
    r = cfg.raw["roads"]
    step, uvm = float(r["mesh_step_m"]), float(r["uv_metres_per_unit"])
    kerb_h, kerb_w = float(r["kerb_height_m"]), float(r["kerb_width_m"])
    fp_w, verge_w = float(r["footpath_width_m"]), float(r["verge_width_m"])
    apron = 0.14
    out = {k: {"visual": defaultdict(MeshBuf), "collision": defaultdict(MeshBuf),
               "stats": Counter()} for k in chunks}

    # Carriageway polygons, to cut kerbs and footpaths where another road crosses them.
    car_ways = [w for w in ways if w["kind"] == "road"]
    polys = [LineString(w["pts"]).buffer(w["width"] / 2 + 0.05, cap_style="flat", join_style="mitre", mitre_limit=2.0)
             for w in car_ways]
    tree = shapely.STRtree(polys)
    poly_way = np.array([w["id"] for w in car_ways])

    def clear_of_roads(pts: np.ndarray, own_id: int) -> np.ndarray:
        """True where a point is not inside ANOTHER way's carriageway."""
        geoms = shapely.points(pts)
        qi, ti = tree.query(geoms, predicate="within")
        ok = np.ones(len(pts), dtype=bool)
        ok[qi[poly_way[ti] != own_id]] = False
        return ok

    def yat(p):
        return np.asarray(height.sample(p[:, 0], p[:, 1]), dtype=np.float64) if height is not None else np.zeros(len(p))

    def xyz(p, y):
        return np.column_stack([p[:, 0], y, p[:, 1]])

    for w in ways:
        rec = w["rec"]
        if rec["tunnel"]:
            continue
        if w["kind"] == "path" and not w["paved"] and not rec.get("steps"):
            continue  # unsealed tracks and trails are terrain (control map), no mesh
        arterial = w["hw"] in ARTERIAL or w["hw"] in ("motorway_link", "trunk_link", "primary_link")
        for key, piece, _ in bmd.split_polyline_by_grid(w["pts"], w["ids"], cfg.size, cfg.half):
            if key not in out:
                continue
            c, s = resample(piece, step)
            if len(c) < 2:
                continue
            # Arc length continues along the whole way so dashes do not jump at chunk borders.
            s = s + float(np.hypot(*(piece[0] - w["pts"][0])))
            x0, z0 = cfg.chunk_origin(*key)
            origin = np.array([x0, z0])
            nrm, mitre = right_normals(c)
            half = w["width"] / 2
            if rec["bridge"]:
                ye = yat(c[[0, -1]])
                yc = ye[0] + (ye[1] - ye[0]) * ((s - s[0]) / max(s[-1] - s[0], 1e-6))
                y_of = lambda p: yc  # noqa: E731
            else:
                y_of = yat
            L = c - nrm * (half * mitre)[:, None]
            R = c + nrm * (half * mitre)[:, None]
            yl, yr, ycen = y_of(L), y_of(R), y_of(c)
            if not rec["bridge"]:
                # Level cross-section: both edges at the centre-line height (the terrain was graded that way).
                yl = yr = ycen
            vis, col, st = out[key]["visual"], out[key]["collision"], out[key]["stats"]
            Ll, Rl = L - origin, R - origin
            if w["kind"] == "road":
                mat = "mat_bridge_deck" if rec["bridge"] else ("mat_road_asphalt_arterial" if arterial else "mat_road_asphalt")
            else:
                mat = "mat_road_asphalt" if rec["surface_name"] == "DryAsphalt" else "mat_footpath_concrete"
            # World-planar UVs: overlapping strips at junctions show the same texel.
            uvl, uvr = L / uvm, R / uvm
            a3, b3 = xyz(Ll, yl), xyz(Rl, yr)
            vis[mat].strip(a3, b3, uvl, uvr)
            st["road_m" if w["kind"] == "road" else "path_m"] += float(s[-1] - s[0])
            # Aprons: hide the 8 cm between the mesh edge and the lowered terrain.
            if not w["kerbed"]:
                for edge, y_e, uv_e, left in ((Ll, yl, uvl, True), (Rl, yr, uvr, False)):
                    top, bot = xyz(edge, y_e), xyz(edge, y_e - apron)
                    if left:
                        vis[mat].strip(bot, top, uv_e, uv_e)
                    else:
                        vis[mat].strip(top, bot, uv_e, uv_e)
            if rec["bridge"]:
                continue
            # Kerb and gutter, both sides, cut at junction mouths.
            if w["kerbed"]:
                for side in (-1, 1):
                    e0 = c + nrm * (side * half * mitre)[:, None]
                    e1 = c + nrm * (side * (half + kerb_w) * mitre)[:, None]
                    ok = clear_of_roads(c + nrm * (side * (half + kerb_w * 0.5) * mitre)[:, None], w["id"])
                    if not ok.any():
                        continue
                    yk = ycen
                    p0, p1 = xyz(e0 - origin, yk), xyz(e0 - origin, yk + kerb_h)
                    p2, p3 = xyz(e1 - origin, yk + kerb_h), xyz(e1 - origin, yk - 0.12)
                    u0 = np.column_stack([s / uvm, np.zeros(len(s))])
                    u1 = np.column_stack([s / uvm, np.full(len(s), kerb_h / uvm)])
                    u2 = np.column_stack([s / uvm, np.full(len(s), (kerb_h + kerb_w) / uvm)])
                    u3 = np.column_stack([s / uvm, np.full(len(s), (2 * kerb_h + kerb_w + 0.12) / uvm)])
                    for a, b, ua, ub in ((p0, p1, u0, u1), (p1, p2, u1, u2), (p2, p3, u2, u3)):
                        if side < 0:   # left side: the strip's "left" polyline is the outer one
                            a, b, ua, ub = b, a, ub, ua
                        vis["mat_kerb_concrete"].strip(a, b, ua, ub, mask=ok)
                    st["kerb_m"] += float(np.hypot(*(c[1:] - c[:-1]).T)[ok[:-1] & ok[1:]].sum())
                    # Footpath behind the verge where the way is tagged with a sidewalk on this side.
                    if w["sidewalk"][0 if side < 0 else 1]:
                        f0 = c + nrm * (side * (half + kerb_w + verge_w) * mitre)[:, None]
                        f1 = c + nrm * (side * (half + kerb_w + verge_w + fp_w) * mitre)[:, None]
                        okf = clear_of_roads((f0 + f1) / 2, w["id"])
                        a, b = xyz(f0 - origin, yk + kerb_h), xyz(f1 - origin, yk + kerb_h)
                        ua, ub = f0 / uvm, f1 / uvm
                        if side < 0:
                            a, b, ua, ub = b, a, ub, ua
                        vis["mat_footpath_concrete"].strip(a, b, ua, ub, mask=okf)
                        st["tagged_footpath_m"] += float(s[-1] - s[0])
            # Markings (visual only, 6 mm above the asphalt).
            if w["kind"] == "road" and not w["roundabout"]:
                lanes = rec["lanes"]
                lines = []
                if not rec["oneway"] and lanes["total"] >= 2 and w["hw"] not in ("residential", "living_street", "service"):
                    lines.append((0.0, "double" if arterial else "dashed", 0.30 if arterial else 0.12))
                lw = lanes["lane_width_m"]
                for d, n in ((1, lanes["forward"]), (-1, lanes["backward"])):
                    for i in range(1, n):
                        off = (-lanes["carriageway_width_m"] / 2 + i * lw) if d > 0 else (lanes["carriageway_width_m"] / 2 - i * lw)
                        lines.append((off, "dashed", 0.12))
                if arterial:
                    lines += [(-half + 0.25, "solid", 0.12), (half - 0.25, "solid", 0.12)]
                for off, style, lw_m in lines:
                    okm = clear_of_roads(c + nrm * (off * mitre)[:, None], w["id"]) if style != "solid" or True else None
                    a = c + nrm * ((off - lw_m / 2) * mitre)[:, None] - origin
                    b = c + nrm * ((off + lw_m / 2) * mitre)[:, None] - origin
                    u_lo, u_hi = MARK_U[style]
                    ua = np.column_stack([np.full(len(s), u_lo), s / MARK_V_METRES])
                    ub = np.column_stack([np.full(len(s), u_hi), s / MARK_V_METRES])
                    vis["mat_road_marking"].strip(xyz(a, ycen + 0.006), xyz(b, ycen + 0.006), ua, ub,
                                                  normal=(0, 1, 0), mask=okm)

    # Roundabout centre islands: a raised disc with a kerb ring.
    for rb in rbs:
        key = cfg.chunk_of(*rb["centre"])
        if key not in out or not rb["closed"]:
            continue
        rad = rb["radius_m"] - rb["carriageway_width_m"] / 2 - 0.1
        if rad < 0.8:
            continue
        x0, z0 = cfg.chunk_origin(*key)
        cxz = np.array(rb["centre"])
        ang = np.linspace(0, 2 * math.pi, max(12, int(rad * 2.5)) + 1)
        ring = np.column_stack([np.cos(ang), np.sin(ang)]) * rad + cxz
        yc = float(yat(cxz[None, :])[0])
        n = len(ring)
        top_y = yc + kerb_h
        centre = np.array([[cxz[0] - x0, top_y + min(0.6, rad * 0.08), cxz[1] - z0]])
        ring3 = np.column_stack([ring[:, 0] - x0, np.full(n, top_y), ring[:, 1] - z0])
        base3 = ring3.copy()
        base3[:, 1] = yc - 0.12
        vis, col = out[key]["visual"], out[key]["collision"]
        # Top fan. Angle grows from +x towards +z (south) = clockwise seen from above, so the fan
        # (centre, i + 1, i) is counter-clockwise from above.
        pos = np.vstack([centre, ring3])
        k = np.arange(1, n, dtype=np.uint32)
        idx = np.column_stack([np.zeros(n - 1, dtype=np.uint32), k + 1, k]).reshape(-1)
        nrm = np.tile(np.array([0, 1, 0], dtype=np.float32), (len(pos), 1))
        uv = np.column_stack([pos[:, 0] + x0, pos[:, 2] + z0]) / uvm
        vis["mat_roundabout_island"].add(pos, nrm, uv, idx)
        # Kerb face (outward normal).
        out_n = np.column_stack([np.cos(ang), np.zeros(n), np.sin(ang)])
        pos = np.vstack([ring3, base3])
        k = np.arange(n - 1, dtype=np.uint32)
        idx = np.column_stack([k, k + 1, k + n, k + 1, k + n + 1, k + n]).reshape(-1)
        uvk = np.column_stack([np.concatenate([ang, ang]) * rad / uvm,
                               np.concatenate([np.zeros(n), np.full(n, (kerb_h + 0.12) / uvm)])])
        vis["mat_kerb_concrete"].add(pos, np.vstack([out_n, out_n]), uvk, idx)
        out[key]["stats"]["roundabout_islands"] += 1
    return out

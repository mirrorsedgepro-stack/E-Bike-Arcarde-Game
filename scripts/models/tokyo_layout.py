#!/usr/bin/env python3
"""Extended Tokyo map layout (numpy only): street grid + re-arranged buildings.

    python3 -I scripts/models/tokyo_layout.py <out_dir> [--extent-m 1000] [--seed 7] [--world-scale 2.0]

Reads  <out_dir>/tokyo_map.json, tokyo_parts.json, tokyo_raster.npz
Writes <out_dir>/tokyo_layout.json        everything the game needs to assemble the map
       <out_dir>/tokyo_ext_collision.glb  road markings of the extension roads, one mesh per surface
       <out_dir>/tokyo_road_hints.json    road centre-lines of the WHOLE network, world metres
       <out_dir>/previews/tokyo_layout.png

Layout rules
  * The original scene stays untouched in the middle ("centre tile").
  * Its two through roads are continued straight out of all four edges: the boulevard
    (runs along X) and the avenue (runs along Z), with their measured widths.
  * More roads of the same two types are added parallel to them. The spacing repeats the
    original scene's own block pattern (the distance from the crossing to each edge of the
    scene), so new blocks are the size of the original half-blocks; the first new road on
    each side runs along the edge of the original scene.
  * Roads are marked by repeating one straight slice of the original road (`mod_ew_e`,
    `mod_ns_n`), stretched by a few percent so a whole number fits between two crossings;
    every crossing gets the original crossing's pads/zebras (`mod_ix_*`).
  * Each new block gets a kerbed paving slab and a ring of buildings facing the streets:
    drawn from a shuffled deck of the 99 original buildings, rotated in 90 degree steps so
    their original street side faces the new street, never mirrored (signs stay readable),
    never the same building twice in a row, setbacks varied a little.
All coordinates in the JSON are in SOURCE units (the scene's own metres); the game
multiplies by `world_scale`. `--extent-m` is in world metres.
"""
import json
import math
import random
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import glbio  # noqa: E402
from tokyo_common import KERB_H, SURFACE_NAMES  # noqa: E402


def arg(name, default, cast=float):
    if name in sys.argv:
        return cast(sys.argv[sys.argv.index(name) + 1])
    return default


def main():
    out_dir = Path(sys.argv[1])
    extent_world = arg("--extent-m", 1000.0)
    seed = arg("--seed", 7, int)
    scale = arg("--world-scale", 2.0)
    rng = random.Random(seed)
    m = json.loads((out_dir / "tokyo_map.json").read_text())
    parts = json.loads((out_dir / "tokyo_parts.json").read_text())
    ras = np.load(out_dir / "tokyo_raster.npz")
    is_road, rlo, rc = ras["is_road"], ras["lo"], float(ras["cell"])
    rects = m["modules"]["rects"]
    zb0, zb1 = m["modules"]["boulevard_z"]
    xa0, xa1 = m["modules"]["avenue_x"]
    wa, wb = xa1 - xa0, zb1 - zb0
    xa, zb = (xa0 + xa1) * 0.5, (zb0 + zb1) * 0.5
    lo = [m["bounds_min"][0], m["bounds_min"][2]]
    hi = [m["bounds_max"][0], m["bounds_max"][2]]
    half = extent_world / scale * 0.5

    def grid(centre, first_neg, first_pos):
        d_pos, d_neg = first_pos - centre, centre - first_neg
        lines = [centre]
        v, k = first_pos, 0
        while True:
            lines.append(v)
            if v - centre >= half:
                break
            v += d_neg if k % 2 == 0 else d_pos
            k += 1
        v, k = first_neg, 0
        while True:
            lines.insert(0, v)
            if centre - v >= half:
                break
            v -= d_pos if k % 2 == 0 else d_neg
            k += 1
        return [round(x, 3) for x in lines]

    xs = grid(xa, lo[0] - wa * 0.5, hi[0] + wa * 0.5)
    zs = grid(zb, lo[1] - wb * 0.5, hi[1] + wb * 0.5)
    ia, ib = xs.index(round(xa, 3)), zs.index(round(zb, 3))

    core = rects["ix_core"]
    ccx, ccz = (core[0] + core[2]) * 0.5, (core[1] + core[3]) * 0.5
    stub = {"w": core[0] - rects["ix_w"][0], "e": rects["ix_e"][2] - core[2],
            "n": core[1] - rects["ix_n"][1], "s": rects["ix_s"][3] - core[3]}
    mod_nodes = {k: v["node"] for k, v in parts["modules"].items()}

    placements = []          # {node, module, x, z, sx, sz}
    intersections = []

    def place(module, x, z, sx=1.0, sz=1.0):
        if mod_nodes.get(module):
            placements.append({"module": module, "node": mod_nodes[module], "x": round(x, 3), "z": round(z, 3),
                               "sx": round(sx, 5), "sz": round(sz, 5)})

    has_stub = {}
    for i, x in enumerate(xs):
        for j, z in enumerate(zs):
            if i == ia and j == ib:
                has_stub[(i, j)] = {"w": True, "e": True, "n": True, "s": True}     # the original crossing
                intersections.append({"id": f"ix_{i}_{j}", "x": x, "z": z, "original": True})
                continue
            st = {"w": i > 0, "e": i < len(xs) - 1, "n": j > 0, "s": j < len(zs) - 1}
            # no stub pointing into the centre tile (its own markings are there)
            if j == ib and i == ia + 1:
                st["w"] = False
            if j == ib and i == ia - 1:
                st["e"] = False
            if i == ia and j == ib + 1:
                st["n"] = False
            if i == ia and j == ib - 1:
                st["s"] = False
            has_stub[(i, j)] = st
            place("ix_core", x, z)
            for side in "wens":
                if st[side]:
                    r = rects["ix_" + side]
                    place("ix_" + side, x + (r[0] + r[2]) * 0.5 - ccx, z + (r[1] + r[3]) * 0.5 - ccz)
            intersections.append({"id": f"ix_{i}_{j}", "x": x, "z": z, "original": False})

    ew_len = rects["ew_e"][2] - rects["ew_e"][0]
    ns_len = rects["ns_n"][3] - rects["ns_n"][1]
    seg_stats = []
    for j, z in enumerate(zs):                       # roads along X
        for i in range(len(xs) - 1):
            if j == ib and i in (ia - 1, ia):
                continue                               # inside the centre tile
            a = xs[i] + (wa * 0.5 + (stub["e"] if has_stub[(i, j)]["e"] else 0.0))
            b = xs[i + 1] - (wa * 0.5 + (stub["w"] if has_stub[(i + 1, j)]["w"] else 0.0))
            n = max(1, round((b - a) / ew_len))
            s = (b - a) / (n * ew_len)
            seg_stats.append(s)
            for k in range(n):
                place("ew_e", a + (k + 0.5) * ew_len * s, z, sx=s)
    for i, x in enumerate(xs):                       # roads along Z
        for j in range(len(zs) - 1):
            if i == ia and j in (ib - 1, ib):
                continue
            a = zs[j] + (wb * 0.5 + (stub["s"] if has_stub[(i, j)]["s"] else 0.0))
            b = zs[j + 1] - (wb * 0.5 + (stub["n"] if has_stub[(i, j + 1)]["n"] else 0.0))
            n = max(1, round((b - a) / ns_len))
            s = (b - a) / (n * ns_len)
            seg_stats.append(s)
            for k in range(n):
                place("ns_n", x, a + (k + 0.5) * ns_len * s, sz=s)

    # ---- buildings: which side faced a street in the original scene
    gh, gw = is_road.shape
    fronts = {}
    for b in parts["buildings"]:
        cx, cz = b["centre"]
        sx, sz = b["size"]
        best = None
        for d, (ex, ez) in (((1, 0), (cx + sx / 2, cz)), ((-1, 0), (cx - sx / 2, cz)),
                            ((0, 1), (cx, cz + sz / 2)), ((0, -1), (cx, cz - sz / 2))):
            dist = None
            for step in range(1, 81):
                px, pz = ex + d[0] * step * rc, ez + d[1] * step * rc
                ix, iz = int((px - rlo[0]) / rc), int((pz - rlo[2]) / rc)
                if not (0 <= ix < gw and 0 <= iz < gh):
                    break
                if is_road[iz, ix]:
                    dist = step * rc
                    break
            if dist is not None and (best is None or dist < best[0]):
                best = (dist, d)
        fronts[b["id"]] = best[1] if best else (0, -1)
        b["front"] = list(fronts[b["id"]])
        b["front_distance"] = best[0] if best else None

    def rotate(front, want):
        """yaw (deg, about +Y) that turns `front` into `want`, and whether x/z swap."""
        for k in range(4):
            a = math.radians(90 * k)
            c, s = round(math.cos(a)), round(math.sin(a))
            if (front[0] * c + front[1] * s, -front[0] * s + front[1] * c) == tuple(want):
                return 90 * k, k % 2 == 1
        return 0, False

    pool = [b for b in parts["buildings"] if min(b["size"]) >= 4.0 and max(b["size"]) <= 26.0]
    deck = []

    def draw(max_w, max_d, want, avoid):
        nonlocal deck
        for _ in range(2):
            for idx, b in enumerate(deck):
                yaw, swap = rotate(fronts[b["id"]], want)
                w, d = (b["size"][1], b["size"][0]) if swap else (b["size"][0], b["size"][1])
                if want[0] != 0:          # facing +-x: width runs along z
                    w, d = d, w
                if b["id"] != avoid and w <= max_w and d <= max_d:
                    deck.pop(idx)
                    return b, yaw, w, d
            deck = deck + rng.sample(pool, len(pool))
        return None

    slab_mats = [k for k in parts["materials"] if k != "Asphalt"]
    blocks, instances, trees, solids = [], [], [], []
    tree_nodes = [p["node"] for p in parts["props"]]
    for i in range(len(xs) - 1):
        for j in range(len(zs) - 1):
            if i in (ia - 1, ia) and j in (ib - 1, ib):
                continue
            x0, x1 = xs[i] + wa * 0.5, xs[i + 1] - wa * 0.5
            z0, z1 = zs[j] + wb * 0.5, zs[j + 1] - wb * 0.5
            bid = len(blocks)
            blocks.append({"id": bid, "rect": [round(x0, 3), round(z0, 3), round(x1, 3), round(z1, 3)],
                           "material": rng.choice(slab_mats)})
            footpath = 2.6
            placed = []          # (x0, z0, x1, z1)

            def put(b, yaw, cx, cz, w_x, w_z):
                box = (cx - w_x / 2, cz - w_z / 2, cx + w_x / 2, cz + w_z / 2)
                for o in placed:
                    if box[0] < o[2] + 0.3 and box[2] > o[0] - 0.3 and box[1] < o[3] + 0.3 and box[3] > o[1] - 0.3:
                        return False
                if box[0] < x0 + 1.0 or box[2] > x1 - 1.0 or box[1] < z0 + 1.0 or box[3] > z1 - 1.0:
                    return False
                placed.append(box)
                instances.append({"building": b["id"], "node": b["node"], "x": round(cx, 3), "z": round(cz, 3),
                                  "yaw": yaw, "block": bid})
                solids.append([round(cx, 3), round(cz, 3), round(w_x, 3), round(w_z, 3), round(b["height"] + KERB_H, 2)])
                return True

            depth_ns = (z1 - z0) * 0.5 - footpath - 1.0
            row_depth = {}
            for side, want in (("n", (0, -1)), ("s", (0, 1))):
                cur = x0 + footpath
                last = -1
                deepest = 0.0
                while True:
                    got = draw(x1 - footpath - cur, depth_ns, want, last)
                    if got is None:
                        break
                    b, yaw, w, d = got
                    set_back = footpath + rng.uniform(0.0, 0.9)
                    cz = z0 + set_back + d / 2 if side == "n" else z1 - set_back - d / 2
                    if put(b, yaw, cur + w / 2, cz, w, d):
                        deepest = max(deepest, set_back + d)
                        last = b["id"]
                    cur += w + rng.uniform(0.3, 1.8)
                row_depth[side] = deepest
            depth_ew = (x1 - x0) * 0.5 - footpath - 1.0
            for side, want in (("w", (-1, 0)), ("e", (1, 0))):
                cur = z0 + row_depth["n"] + 1.2
                end = z1 - row_depth["s"] - 1.2
                last = -1
                while True:
                    got = draw(end - cur, depth_ew, want, last)
                    if got is None:
                        break
                    b, yaw, w, d = got           # w along z, d along x
                    set_back = footpath + rng.uniform(0.0, 0.9)
                    cx = x0 + set_back + d / 2 if side == "w" else x1 - set_back - d / 2
                    if put(b, yaw, cx, cur + w / 2, d, w):
                        last = b["id"]
                    cur += w + rng.uniform(0.3, 1.8)
            # street trees on the footpath
            if tree_nodes:
                for (ax0, az0, ax1, az1) in ((x0 + 6, z0 + 1.0, x1 - 6, z0 + 1.0), (x0 + 6, z1 - 1.0, x1 - 6, z1 - 1.0),
                                             (x0 + 1.0, z0 + 8, x0 + 1.0, z1 - 8), (x1 - 1.0, z0 + 8, x1 - 1.0, z1 - 8)):
                    length = math.hypot(ax1 - ax0, az1 - az0)
                    t = rng.uniform(0.0, 6.0)
                    while t < length:
                        if rng.random() > 0.3:
                            u = t / length
                            tx, tz = ax0 + (ax1 - ax0) * u, az0 + (az1 - az0) * u
                            trees.append({"node": rng.choice(tree_nodes), "x": round(tx, 3), "z": round(tz, 3),
                                          "yaw": rng.choice((0, 90, 180, 270)), "block": bid})
                            solids.append([round(tx, 3), round(tz, 3), 0.4, 0.4, 2.2])
                        t += rng.uniform(11.0, 17.0)

    centre_buildings = [{"building": b["id"], "node": b["node"], "x": b["centre"][0], "z": b["centre"][1],
                         "y": b["base_y"], "yaw": 0} for b in parts["buildings"]]

    # ---- extension road-marking collision
    surf = {}
    for p in placements:
        r = rects[p["module"]]
        cx, cz = (r[0] + r[2]) * 0.5, (r[1] + r[3]) * 0.5
        for key in ras.files:
            if not key.startswith(p["module"] + "__s"):
                continue
            sid = int(key.split("__s")[1])
            t = ras[key].astype(np.float64).copy()
            t[:, :, 0] = (t[:, :, 0] - cx) * p["sx"] + p["x"]
            t[:, :, 2] = (t[:, :, 2] - cz) * p["sz"] + p["z"]
            surf.setdefault(sid, []).append(t)
    meshes = [(f"ground_s{sid}_{SURFACE_NAMES[sid]}", np.concatenate(v), {"surface": sid}) for sid, v in sorted(surf.items())]
    glbio.write_glb(str(out_dir / "tokyo_ext_collision.glb"), meshes)

    wx0, wx1 = xs[0] - wa * 0.5, xs[-1] + wa * 0.5
    wz0, wz1 = zs[0] - wb * 0.5, zs[-1] + wb * 0.5
    asphalt_rects = [[wx0, wz0, wx1, lo[1]], [wx0, hi[1], wx1, wz1], [wx0, lo[1], lo[0], hi[1]], [hi[0], lo[1], wx1, hi[1]]]

    # ---- road hints (world metres)
    S = scale
    roads = []
    for j, z in enumerate(zs):
        roads.append({"id": f"ew_{j}", "kind": "boulevard", "lanes_each_way": 4, "lane_width": round(wb / 8 * S, 3),
                      "carriageway_width": round(wb * S, 3), "footpath_width": round(2.6 * S, 3),
                      "points": [[round(xs[0] * S, 3), 0.0, round(z * S, 3)], [round(xs[-1] * S, 3), 0.0, round(z * S, 3)]],
                      "confidence": "exact (generated); lane split is nominal" if j != ib else
                      "centre-line exact; inside the original scene the lane layout varies (median, turn lanes)"})
    for i, x in enumerate(xs):
        roads.append({"id": f"ns_{i}", "kind": "avenue", "lanes_each_way": 2, "lane_width": round(wa / 5 * S, 3),
                      "carriageway_width": round(wa * S, 3), "footpath_width": round(2.6 * S, 3),
                      "points": [[round(x * S, 3), 0.0, round(zs[0] * S, 3)], [round(x * S, 3), 0.0, round(zs[-1] * S, 3)]],
                      "confidence": "exact (generated); lane split is nominal" if i != ia else
                      "centre-line exact; lane layout inside the original scene is approximate"})
    for k, (c0, c1) in enumerate(m["corridors"]["along_z"]):
        if abs((c0 + c1) * 0.5 - xa) < 1.0 or c0 <= lo[0] + 0.5 or c1 >= hi[0] - 0.5:
            continue
        cx = (c0 + c1) * 0.5
        roads.append({"id": f"side_ns_{k}", "kind": "side_street", "lanes_each_way": 1,
                      "lane_width": round((c1 - c0) / 2 * S, 3), "carriageway_width": round((c1 - c0) * S, 3),
                      "footpath_width": round(2.0 * S, 3),
                      "points": [[round(cx * S, 3), 0.0, round(zs[ib - 1] * S, 3)], [round(cx * S, 3), 0.0, round(zs[ib + 1] * S, 3)]],
                      "confidence": "derived from the footpath raster of the original scene (+-0.25 m source)"})
    hints = {"format": 1, "units": "world metres (source x world_scale), +Y up, y = 0 street surface",
             "world_scale": S, "left_hand_traffic": True,
             "schema": "roads[]: {id, kind, lanes_each_way, lane_width, carriageway_width, footpath_width, points[[x,y,z]...], confidence}",
             "note": "All roads are straight. Arrows painted inside the original scene are drawn for right-hand "
                     "traffic; ignore them. Fine-grained lane lines of the original scene: tokyo_map.json lane_hints (source units).",
             "roads": roads,
             "intersections": [{"id": n["id"], "position": [round(n["x"] * S, 3), 0.0, round(n["z"] * S, 3)],
                                "original": n["original"]} for n in intersections]}
    (out_dir / "tokyo_road_hints.json").write_text(json.dumps(hints, indent=1))

    doc = {
        "format": 1, "seed": seed, "world_scale": scale, "extent_world_m": extent_world,
        "units": "source metres; multiply by world_scale. +Y up, street surface y = 0, footpath slabs y = %.3f" % KERB_H,
        "kerb_height": KERB_H,
        "x_lines": xs, "z_lines": zs, "avenue_width": round(wa, 3), "boulevard_width": round(wb, 3),
        "centre_tile": {"min": lo, "max": hi},
        "world_min": [round(wx0, 3), round(wz0, 3)], "world_max": [round(wx1, 3), round(wz1, 3)],
        "asphalt_rects": [[round(v, 3) for v in r] for r in asphalt_rects],
        "intersections": intersections,
        "module_placements": placements,
        "blocks": blocks,
        "buildings": instances,
        "centre_buildings": centre_buildings,
        "trees": trees,
        "solid_boxes_layout": "[centre_x, centre_z, size_x, size_z, height]",
        "solid_boxes": solids,
        "spawns": m["spawns"],
        "stats": {"blocks": len(blocks), "building_instances": len(instances), "unique_buildings_used": len({b["building"] for b in instances}),
                  "trees": len(trees), "module_placements": len(placements),
                  "module_stretch_min_max": [round(min(seg_stats), 4), round(max(seg_stats), 4)],
                  "extent_world": [round((wx1 - wx0) * scale, 1), round((wz1 - wz0) * scale, 1)],
                  "road_km_world": round(sum(math.dist(r["points"][0], r["points"][1]) for r in roads) / 1000.0, 2)},
    }
    tri_by_id = {b["id"]: b["tris"] for b in parts["buildings"]}
    doc["stats"]["building_instance_tris_total"] = int(sum(tri_by_id[b["building"]] for b in instances))
    (out_dir / "tokyo_layout.json").write_text(json.dumps(doc, separators=(",", ":")))

    try:
        from PIL import Image, ImageDraw
        k = 2.0
        W, H = int((wx1 - wx0) * k), int((wz1 - wz0) * k)
        im = Image.new("RGB", (W, H), (60, 60, 64))
        d = ImageDraw.Draw(im)

        def P(x, z):
            return ((x - wx0) * k, (z - wz0) * k)
        for b in blocks:
            r = b["rect"]
            d.rectangle([P(r[0], r[1]), P(r[2], r[3])], fill=(150, 140, 125))
        d.rectangle([P(lo[0], lo[1]), P(hi[0], hi[1])], outline=(255, 255, 0), width=3)
        rnd = random.Random(1)
        cols = {b["id"]: (rnd.randrange(60, 255), rnd.randrange(60, 255), rnd.randrange(60, 255)) for b in parts["buildings"]}
        for s_, inst in zip(solids, [None] * len(solids)):
            pass
        bi = 0
        for sbox in solids:
            if sbox[2] <= 0.5:
                d.ellipse([P(sbox[0] - 1, sbox[1] - 1), P(sbox[0] + 1, sbox[1] + 1)], fill=(40, 120, 40))
        for inst, sbox in zip(instances, [s for s in solids if s[2] > 0.5]):
            d.rectangle([P(sbox[0] - sbox[2] / 2, sbox[1] - sbox[3] / 2), P(sbox[0] + sbox[2] / 2, sbox[1] + sbox[3] / 2)],
                        fill=cols[inst["building"]])
        for b in parts["buildings"]:
            cx, cz = b["centre"]
            d.rectangle([P(cx - b["size"][0] / 2, cz - b["size"][1] / 2), P(cx + b["size"][0] / 2, cz + b["size"][1] / 2)],
                        fill=cols[b["id"]])
        for p in placements:
            r = rects[p["module"]]
            hw, hd = (r[2] - r[0]) * p["sx"] / 2, (r[3] - r[1]) * p["sz"] / 2
            d.rectangle([P(p["x"] - hw, p["z"] - hd), P(p["x"] + hw, p["z"] - hd + 0.1)], fill=(230, 230, 230))
            d.rectangle([P(p["x"] - hw, p["z"] - hd), P(p["x"] + hw, p["z"] + hd)],
                        outline=(200, 200, 90) if p["module"].startswith("ix") else (110, 110, 120))
        (out_dir / "previews").mkdir(exist_ok=True)
        im.save(out_dir / "previews" / "tokyo_layout.png")
    except ImportError:
        pass
    print("tokyo_layout:", json.dumps(doc["stats"]))
    print("tokyo_layout: x lines", xs, "z lines", zs)


main()

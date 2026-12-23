#!/usr/bin/env python3
"""Tokyo scene (centre tile) -> collision + gameplay data (numpy only, no Blender).

    python3 -I scripts/models/tokyo_collision.py <scene.glb> <out_dir>

Writes into <out_dir>:
    tokyo_collision.glb   one mesh per ebike::Surface id, named `ground_s<id>_<name>`:
                          every rideable face (road, paint, footpaths, kerb risers,
                          platforms, planters). Trimesh, y = 0 at the asphalt.
    tokyo_map.json        solids (axis-aligned boxes: buildings, piers, poles, railings,
                          bollards, tree trunks), spawn points, bounds, through-road
                          corridors, the material -> surface table that was used, lane
                          hints for the traffic AI, and numbers.
    previews/tokyo_collision_top.png   top-down picture: surfaces + solids + spawns

Why boxes for the solids: the bike body is a fast rigid body; thin one-sided
triangle walls can be tunnelled at speed, closed convex boxes cannot. They are
derived per source object group by rasterising its geometry between 0.36 m and
2.0 m above the street into a 0.2 m grid, filling enclosed cells (building
interiors) and merging cells into rectangles.

Everything is in the SOURCE scale and axes (+Y up) with the street surface moved
to y = 0; the game applies `world_scale` on top (see game/maps).
"""
import json
import sys
from collections import defaultdict
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import glbio  # noqa: E402
from tokyo_common import (CELL, FLATTEN_BELOW, FLATTEN_GAIN, GROUND_MAX_Y, JUNK_PREFIXES, ROAD_Y,  # noqa: E402
                          SLAB_TOP, SURFACE_NAMES, SURFACE_RULES, DEFAULT_SURFACE, SOLID_SURFACE,
                          TREE_SLAB_TOP, TREE_SOLID_H, flood_outside, label, rectangles, sample_points,
                          split_ground, surface_for)


def clip_tris_rect(tris, x0, z0, x1, z1):
    """Clip triangles to the XZ rectangle (Sutherland-Hodgman, fan re-triangulated)."""
    out = []
    planes = ((0, x0, 1.0), (0, x1, -1.0), (2, z0, 1.0), (2, z1, -1.0))
    lo_ = tris.min(1)
    hi_ = tris.max(1)
    cand = tris[(hi_[:, 0] > x0) & (lo_[:, 0] < x1) & (hi_[:, 2] > z0) & (lo_[:, 2] < z1)]
    for tri in cand:
        poly = [p for p in tri]
        for axis, val, sign in planes:
            if not poly:
                break
            nxt = []
            for i, p in enumerate(poly):
                q = poly[(i + 1) % len(poly)]
                dp, dq = (p[axis] - val) * sign, (q[axis] - val) * sign
                if dp >= 0:
                    nxt.append(p)
                if (dp >= 0) != (dq >= 0):
                    nxt.append(p + (q - p) * (dp / (dp - dq)))
            poly = nxt
        for i in range(1, len(poly) - 1):
            tri2 = np.array([poly[0], poly[i], poly[i + 1]])
            if np.linalg.norm(np.cross(tri2[1] - tri2[0], tri2[2] - tri2[0])) > 1e-8:
                out.append(tri2)
    return np.array(out).reshape(-1, 3, 3)


def main():
    src, out_dir = Path(sys.argv[1]), Path(sys.argv[2])
    out_dir.mkdir(parents=True, exist_ok=True)
    ground = defaultdict(list)            # surface id -> [tris]
    ground_mats = defaultdict(lambda: defaultdict(int))
    groups = defaultdict(list)            # top name -> [tris] (non-ground)
    total = 0
    lines = defaultdict(list)             # painted long lines
    markings = []
    for e in glbio.iter_triangles(str(src)):
        if e["top"].startswith(JUNK_PREFIXES):
            continue
        t = e["tris"].copy()
        t[:, :, 1] -= ROAD_Y
        total += len(t)
        g, rest = split_ground(t)
        if len(g):
            sid = surface_for(e["material"])
            ground[sid].append(g)
            ground_mats[sid][e["material"]] += len(g)
        if len(rest):
            groups[e["top"]].append(rest)
        if e["material"] == "Paint":
            for k in range(0, len(t) - 1, 2):
                q = t[k:k + 2].reshape(-1, 3)
                lo, hi = q.min(0), q.max(0)
                dx, dz = hi[0] - lo[0], hi[2] - lo[2]
                if dz <= 0.2 and dx > 1.0:
                    lines[("x", round(float(lo[2] + hi[2]) / 2, 2))].append((float(lo[0]), float(hi[0])))
                    kind = "line"
                elif dx <= 0.2 and dz > 1.0:
                    lines[("z", round(float(lo[0] + hi[0]) / 2, 2))].append((float(lo[2]), float(hi[2])))
                    kind = "line"
                else:
                    kind = "block"          # zebra stripe, stop bar, arrow part
                markings.append({"kind": kind, "min": [round(float(lo[0]), 2), round(float(lo[2]), 2)],
                                 "max": [round(float(hi[0]), 2), round(float(hi[2]), 2)]})

    # ---- ground meshes per surface
    meshes = []
    all_ground = []
    ground_stats = {}
    for sid in sorted(ground):
        t = np.concatenate(ground[sid])
        y = t[:, :, 1]
        t[:, :, 1] = np.where(y < FLATTEN_BELOW, y * FLATTEN_GAIN, y)
        meshes.append((f"ground_s{sid}_{SURFACE_NAMES[sid]}", t, {"surface": sid}))
        all_ground.append((sid, t))
        ground_stats[SURFACE_NAMES[sid]] = {"surface": sid, "tris": int(len(t)), "materials": dict(ground_mats[sid])}
    glbio.write_glb(str(out_dir / "tokyo_collision.glb"), meshes)

    lo = np.min([t.reshape(-1, 3).min(0) for _, t in all_ground], 0)
    hi = np.max([t.reshape(-1, 3).max(0) for _, t in all_ground], 0)

    # ---- top-surface raster (0.25 m): which surface is on top, and its height
    RC = 0.25
    gw = int(np.ceil((hi[0] - lo[0]) / RC))
    gh = int(np.ceil((hi[2] - lo[2]) / RC))
    top_y = np.full((gh, gw), -1e9)
    top_s = np.full((gh, gw), -1, np.int16)
    for sid, t in all_ground:
        n = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])
        up = n[:, 1] > 0.5 * np.linalg.norm(n, axis=1)
        p, _ = sample_points(t[up], RC * 0.45)
        ix = np.clip(((p[:, 0] - lo[0]) / RC).astype(int), 0, gw - 1)
        iz = np.clip(((p[:, 2] - lo[2]) / RC).astype(int), 0, gh - 1)
        order = np.argsort(p[:, 1], kind="stable")
        ix, iz, py = ix[order], iz[order], p[order, 1]
        better = py > top_y[iz, ix] + 1e-6
        top_y[iz[better], ix[better]] = py[better]     # ascending: the highest lands last
        top_s[iz[better], ix[better]] = sid

    # ---- through-road corridors: rows / columns that are road from edge to edge
    is_road = np.isin(top_s, (0, 2)) & (top_y < 0.03)
    low_ground = (top_s >= 0) & (top_y < 0.05)       # also crossing pads; not kerbs/hedges
    corridors = {}
    for axis, frac, origin in (("x", low_ground.mean(1), lo[2]), ("z", low_ground.mean(0), lo[0])):
        runs = []
        start = None
        for i, f in enumerate(list(frac > 0.97) + [False]):
            if f and start is None:
                start = i
            elif not f and start is not None:
                a, b = origin + start * RC, origin + i * RC
                if runs and a - runs[-1][1] < 1.5:      # a median hedge splits the boulevard
                    runs[-1][1] = round(float(b), 2)
                else:
                    runs.append([round(float(a), 2), round(float(b), 2)])
                start = None
        corridors["along_" + axis] = [r for r in runs if r[1] - r[0] >= 4.0]

    # ---- solids
    boxes = []
    solid_stats = {}
    group_boxes = {}
    solid_mask_img = np.zeros((gh, gw), bool)
    for name in sorted(groups):
        t = np.concatenate(groups[name])
        is_tree = name.startswith(("Elm", "Street_tree"))
        slab_top = TREE_SLAB_TOP if is_tree else SLAB_TOP
        ymin = t[:, :, 1].min(1)
        slab = t[ymin < slab_top]
        if len(slab) == 0:
            continue
        glo = slab.reshape(-1, 3).min(0)
        ghi = slab.reshape(-1, 3).max(0)
        w = int(np.ceil((ghi[0] - glo[0]) / CELL)) + 1
        h = int(np.ceil((ghi[2] - glo[2]) / CELL)) + 1
        occ = np.zeros((h, w), bool)
        p, tid = sample_points(slab, CELL * 0.45)
        keep = (p[:, 1] > GROUND_MAX_Y * 0.5) & (p[:, 1] < slab_top)
        p = p[keep]
        ix = np.clip(((p[:, 0] - glo[0]) / CELL).astype(int), 0, w - 1)
        iz = np.clip(((p[:, 2] - glo[2]) / CELL).astype(int), 0, h - 1)
        occ[iz, ix] = True
        solid = ~flood_outside(occ)
        hmax = np.zeros((h, w))
        if is_tree:
            hmax[:] = TREE_SOLID_H
        else:
            pa, _ = sample_points(t, CELL * 0.9)
            inb = (pa[:, 0] >= glo[0]) & (pa[:, 0] <= ghi[0]) & (pa[:, 2] >= glo[2]) & (pa[:, 2] <= ghi[2])
            pa = pa[inb]
            jx = np.clip(((pa[:, 0] - glo[0]) / CELL).astype(int), 0, w - 1)
            jz = np.clip(((pa[:, 2] - glo[2]) / CELL).astype(int), 0, h - 1)
            np.maximum.at(hmax, (jz, jx), pa[:, 1])
        lab, ncomp = label(solid)
        mine = []
        for c in range(1, ncomp + 1):
            m = lab == c
            height = float(min(max(hmax[m].max(), 0.4), 40.0))
            for (y0, x0, y1, x1) in rectangles(m):
                cx = glo[0] + (x0 + x1) * 0.5 * CELL
                cz = glo[2] + (y0 + y1) * 0.5 * CELL
                mine.append([round(float(cx), 3), round(float(cz), 3), round((x1 - x0) * CELL, 3),
                             round((y1 - y0) * CELL, 3), round(height, 2)])
        boxes.extend(mine)
        group_boxes[name] = mine
        solid_stats[name] = len(mine)
        zz, xx = np.nonzero(solid)
        px = np.clip(((glo[0] + (xx + 0.5) * CELL - lo[0]) / RC).astype(int), 0, gw - 1)
        pz = np.clip(((glo[2] + (zz + 0.5) * CELL - lo[2]) / RC).astype(int), 0, gh - 1)
        solid_mask_img[pz, px] = True

    # ---- lane hints: mid-lines between long parallel painted lines
    lanes = []
    for axis in ("x", "z"):
        offs = sorted((k[1], v) for k, v in lines.items() if k[0] == axis and sum(b - a for a, b in v) >= 30.0)
        cands = []
        for off, segs in offs:
            a0, a1 = min(s[0] for s in segs), max(s[1] for s in segs)
            for sign in (-1, 1):
                cands.append((off + sign * 0.75, a0, a1))
        seen = set()
        for c, a0, a1 in cands:
            key = (round(c, 1), round(a0), round(a1))
            if key in seen:
                continue
            seen.add(key)
            ts = np.arange(a0, a1, RC)
            if axis == "x":
                ix = ((ts - lo[0]) / RC).astype(int)
                iz = np.full_like(ix, int((c - lo[2]) / RC))
            else:
                iz = ((ts - lo[2]) / RC).astype(int)
                ix = np.full_like(iz, int((c - lo[0]) / RC))
            ok = (ix >= 0) & (ix < gw) & (iz >= 0) & (iz < gh)
            road = np.zeros(len(ts), bool)
            road[ok] = is_road[iz[ok], ix[ok]] & ~solid_mask_img[iz[ok], ix[ok]]
            start = None
            for i, r in enumerate(list(road) + [False]):
                if r and start is None:
                    start = i
                elif not r and start is not None:
                    if (i - start) * RC >= 10.0:
                        lanes.append({"axis": axis, "offset": round(float(c), 2),
                                      "from": round(float(ts[start]), 2), "to": round(float(ts[i - 1]), 2)})
                    start = None
    by_road = defaultdict(list)
    for ln in lanes:
        by_road[(ln["axis"], round(ln["from"] / 20), round(ln["to"] / 20))].append(ln)
    for road in by_road.values():
        centre = (min(l["offset"] for l in road) + max(l["offset"] for l in road)) * 0.5
        for ln in road:
            # heading +X keeps left = -Z side; heading +Z keeps left = +X side
            if ln["axis"] == "x":
                ln["heading"] = [1, 0] if ln["offset"] < centre else [-1, 0]
            else:
                ln["heading"] = [0, 1] if ln["offset"] > centre else [0, -1]
            ln["width"] = 1.5

    def clear(x, z, r=1.5):
        ix0, ix1 = int((x - r - lo[0]) / RC), int((x + r - lo[0]) / RC) + 1
        iz0, iz1 = int((z - r - lo[2]) / RC), int((z + r - lo[2]) / RC) + 1
        if ix0 < 0 or iz0 < 0 or ix1 > gw or iz1 > gh:
            return False
        return bool(is_road[iz0:iz1, ix0:ix1].all() and not solid_mask_img[iz0:iz1, ix0:ix1].any())

    spawns = []
    xl = sorted((l for l in lanes if l["axis"] == "x"), key=lambda l: -(l["to"] - l["from"]))
    zl = sorted((l for l in lanes if l["axis"] == "z"), key=lambda l: -(l["to"] - l["from"]))
    for pool, label_ in ((xl, "boulevard"), (zl, "avenue")):
        for heading_sign in (1, -1):
            for ln in pool:
                hd = ln["heading"]
                if (hd[0] + hd[1]) != heading_sign:
                    continue
                s = ln["from"] + 4.0 if heading_sign > 0 else ln["to"] - 4.0
                x, z = (s, ln["offset"]) if ln["axis"] == "x" else (ln["offset"], s)
                if clear(x, z):
                    spawns.append({"name": f"{label_}_{'pos' if heading_sign > 0 else 'neg'}",
                                   "position": [round(x, 2), 0.0, round(z, 2)], "heading": [hd[0], 0, hd[1]]})
                    break
    if not spawns:
        spawns.append({"name": "fallback", "position": [-40.0, 0.0, -6.0], "heading": [1, 0, 0]})

    # ---- reusable road modules (for the extended map)
    modules = {}
    module_tris = {}
    inner_x = [r for r in corridors["along_x"] if r[0] > lo[2] + 1 and r[1] < hi[2] - 1]
    inner_z = [r for r in corridors["along_z"] if r[0] > lo[0] + 1 and r[1] < hi[0] - 1]
    if inner_x and inner_z:
        zb0, zb1 = max(inner_x, key=lambda r: r[1] - r[0])      # boulevard (runs along x)
        xa0, xa1 = max(inner_z, key=lambda r: r[1] - r[0])      # avenue (runs along z)
        # exact kerb lines: snap the raster run to the nearest slab edge
        edges_x = np.unique(np.round(np.concatenate([t.reshape(-1, 3)[:, 0] for s_, t in all_ground if s_ == 3]), 3))
        edges_z = np.unique(np.round(np.concatenate([t.reshape(-1, 3)[:, 2] for s_, t in all_ground if s_ == 3]), 3))

        def snap(v, edges):
            return float(edges[np.argmin(np.abs(edges - v))])
        zb0, zb1, xa0, xa1 = snap(zb0, edges_z), snap(zb1, edges_z), snap(xa0, edges_x), snap(xa1, edges_x)
        long_x = [(k[1], min(a for a, _ in v), max(b for _, b in v)) for k, v in lines.items()
                  if k[0] == "x" and zb0 < k[1] < zb1 and sum(b - a for a, b in v) >= 30.0]
        long_z = [(k[1], min(a for a, _ in v), max(b for _, b in v)) for k, v in lines.items()
                  if k[0] == "z" and xa0 < k[1] < xa1 and sum(b - a for a, b in v) >= 30.0]
        stub_w = max((b for _, a, b in long_x if b < xa0), default=xa0 - 8.0)
        stub_e = min((a for _, a, b in long_x if a > xa1), default=xa1 + 8.0)
        stub_n = max((b for _, a, b in long_z if b < zb0), default=zb0 - 8.0)
        stub_s = min((a for _, a, b in long_z if a > zb1), default=zb1 + 8.0)

        def clean_stretch(axis, c0, c1, a_lo, a_hi, max_len=24.0):
            """Longest interval along the road without arrows/zebras/stop bars."""
            busy = []
            for m in markings:
                (mx0, mz0), (mx1, mz1) = m["min"], m["max"]
                u0, u1, v0, v1 = (mx0, mx1, mz0, mz1) if axis == "x" else (mz0, mz1, mx0, mx1)
                if v1 < c0 or v0 > c1 or u1 < a_lo or u0 > a_hi:
                    continue
                if m["kind"] == "line" and (u1 - u0) >= 30.0:
                    continue
                busy.append((u0 - 0.3, u1 + 0.3))
            busy.sort()
            best = (0.0, a_lo, a_lo)
            cur = a_lo
            for u0, u1 in busy + [(a_hi, a_hi)]:
                if u0 - cur > best[0]:
                    best = (u0 - cur, cur, u0)
                cur = max(cur, u1)
            length, s0, s1 = best
            use = min(length, max_len)
            mid = (s0 + s1) * 0.5
            return round(mid - use * 0.5, 2), round(mid + use * 0.5, 2)

        ew_e = clean_stretch("x", zb0, zb1, stub_e + 1.0, hi[0] - 6.0)
        ew_w = clean_stretch("x", zb0, zb1, lo[0] + 12.0, stub_w - 1.0)
        ns_n = clean_stretch("z", xa0, xa1, lo[2] + 12.0, stub_n - 1.0)
        ns_s = clean_stretch("z", xa0, xa1, stub_s + 1.0, hi[2] - 12.0)
        modules = {
            "boulevard_z": [zb0, zb1], "avenue_x": [xa0, xa1],
            "rects": {      # [x0, z0, x1, z1] in centre-tile coordinates
                "ew_e": [ew_e[0], zb0, ew_e[1], zb1], "ew_w": [ew_w[0], zb0, ew_w[1], zb1],
                "ns_n": [xa0, ns_n[0], xa1, ns_n[1]], "ns_s": [xa0, ns_s[0], xa1, ns_s[1]],
                "ix_core": [xa0, zb0, xa1, zb1],
                "ix_w": [round(stub_w, 2), zb0, xa0, zb1], "ix_e": [xa1, zb0, round(stub_e, 2), zb1],
                "ix_n": [xa0, round(stub_n, 2), xa1, zb0], "ix_s": [xa0, zb1, xa1, round(stub_s, 2)],
            },
        }
        for mname, (rx0, rz0, rx1, rz1) in modules["rects"].items():
            for sid, t in all_ground:
                if sid == 0 and not mname.startswith("ix"):
                    pass
                c = clip_tris_rect(t, rx0, rz0, rx1, rz1)
                if sid == 0:      # the asphalt itself is procedural; keep only overlays (pads)
                    c = c[c[:, :, 1].max(1) > 0.002] if len(c) else c
                if len(c):
                    module_tris[f"{mname}__s{sid}"] = c.astype(np.float32)
    np.savez_compressed(out_dir / "tokyo_raster.npz", top_s=top_s, top_y=top_y.astype(np.float32),
                        solid=solid_mask_img, is_road=is_road, lo=lo, hi=hi, cell=RC, **module_tris)

    doc = {
        "format": 1,
        "modules": modules,
        "source": src.name,
        "units": "metres, +Y up, street surface at y = 0 (source y - %.3f)" % ROAD_Y,
        "recommended_world_scale": 2.0,
        "bounds_min": [round(float(lo[0]), 3), -1.0, round(float(lo[2]), 3)],
        "bounds_max": [round(float(hi[0]), 3), 40.0, round(float(hi[2]), 3)],
        "corridors": corridors,
        "surface_names": SURFACE_NAMES,
        "surface_rules": [[k, s] for k, s in SURFACE_RULES],
        "default_surface": DEFAULT_SURFACE,
        "ground": ground_stats,
        "solid_surface": SOLID_SURFACE,
        "solid_boxes_layout": "[centre_x, centre_z, size_x, size_z, height] ; box spans y = -0.25 .. height",
        "solid_boxes": boxes,
        "spawns": spawns,
        "lane_hints": {
            "note": "Centre lines midway between long painted lane lines (1.5 m lanes in the source scale). "
                    "Headings follow the keep-left rule about each road's centre; the arrows painted in "
                    "the scene are drawn for right-hand traffic, so they disagree with these headings.",
            "lanes": lanes,
            "painted_markings": markings,
        },
        "stats": {"source_tris": int(total), "ground_tris": int(sum(len(t) for _, t in all_ground)),
                  "solid_boxes": len(boxes), "solid_groups": len(solid_stats)},
    }
    (out_dir / "tokyo_map.json").write_text(json.dumps(doc, ensure_ascii=False, separators=(",", ":")))
    (out_dir / "tokyo_group_boxes.json").write_text(json.dumps(group_boxes, ensure_ascii=False, separators=(",", ":")))

    try:
        from PIL import Image, ImageDraw
        col = {-1: (0, 0, 0), 0: (70, 70, 75), 2: (235, 235, 220), 3: (150, 140, 125), 8: (60, 140, 60)}
        img = np.zeros((gh, gw, 3), np.uint8)
        for s, c in col.items():
            img[top_s == s] = c
        img[solid_mask_img] = (200, 60, 50)
        S = 2
        im = Image.fromarray(img).resize((gw * S, gh * S), Image.NEAREST)
        d = ImageDraw.Draw(im)
        for ln in lanes:
            if ln["axis"] == "x":
                p0 = ((ln["from"] - lo[0]) / RC * S, (ln["offset"] - lo[2]) / RC * S)
                p1 = ((ln["to"] - lo[0]) / RC * S, (ln["offset"] - lo[2]) / RC * S)
            else:
                p0 = ((ln["offset"] - lo[0]) / RC * S, (ln["from"] - lo[2]) / RC * S)
                p1 = ((ln["offset"] - lo[0]) / RC * S, (ln["to"] - lo[2]) / RC * S)
            d.line([p0, p1], fill=(60, 200, 255) if sum(ln["heading"]) > 0 else (255, 160, 40), width=1)
        for s in spawns:
            x = (s["position"][0] - lo[0]) / RC * S
            z = (s["position"][2] - lo[2]) / RC * S
            d.ellipse([x - 5, z - 5, x + 5, z + 5], outline=(255, 0, 255), width=2)
            d.line([x, z, x + s["heading"][0] * 14, z + s["heading"][2] * 14], fill=(255, 0, 255), width=2)
        (out_dir / "previews").mkdir(exist_ok=True)
        im.save(out_dir / "previews" / "tokyo_collision_top.png")
    except ImportError:
        pass
    print(f"tokyo_collision: ground {doc['stats']['ground_tris']} tris in {len(meshes)} surface meshes "
          f"{ {k: v['tris'] for k, v in ground_stats.items()} }, {len(boxes)} solid boxes from "
          f"{len(solid_stats)} groups, {len(lanes)} lane hints, {len(spawns)} spawns")
    print("tokyo_collision: corridors", corridors)
    print("tokyo_collision: spawns", spawns)


main()

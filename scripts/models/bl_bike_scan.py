"""Photogrammetry scan of a bike on the ground -> rigged game model (Blender batch script).

    blender --background --python scripts/models/bl_bike_scan.py -- \
        <config.json> <user_models_dir> <out_dir> [--previews]

Input: ONE fused, textured mesh of a bike standing on a patch of ground, in
any orientation and scale (what a phone/RealityCapture scan gives you).
Output in <out_dir>:
    <id>.glb    nodes Frame, Fork, ForkLower, FrontWheel, RearWheel, Swingarm (pivots at
                the steering axis / axles / swingarm pivot), each with <Part>_LOD0/1/2 meshes
    <id>.json   measured geometry + rider mounts in the model frame (see below)
    previews/   renders: textured and one-colour-per-part

How (all automatic, tuned by the per-bike config):
  1. fit the ground plane (PCA), cut the ground away, keep the biggest island;
  2. find both wheels: plane + circle fit on the tyres' lower arcs, refined on the whole tread;
  3. bike frame from the REAR wheel plane (the scan may stand on its side stand and have its
     bars turned, neither matters); scale so the wheelbase equals `wheelbase_m`;
  4. re-cut the ground keeping the tyres whole; remove the side stand below the belly;
  5. split by position: wheel annuli, everything forward of / above the steering axis (fork,
     bars), fork lowers, swingarm region; turn the fork back to straight ahead;
  6. decimate each part to its budget (+2 LODs), 2048 albedo, measure grips/pegs/seat.
A fused scan has no clean part boundaries: cuts are jagged and leave open holes where the
parts were welded together. docs/USER_MODELS.md says what to fix by hand.

Model frame (glTF): +X right, +Y up, -Z forward; y = 0 ground, x = 0 frame plane,
z = 0 midway between the axles.
"""
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bmesh  # noqa: E402
import bpy  # noqa: E402
import numpy as np  # noqa: E402
from mathutils import Matrix, Vector  # noqa: E402

import blib  # noqa: E402


def verts_np(ob):
    co = np.empty(len(ob.data.vertices) * 3, np.float64)
    ob.data.vertices.foreach_get("co", co)
    return co.reshape(-1, 3)


def face_centres(ob):
    c = np.empty(len(ob.data.polygons) * 3, np.float64)
    ob.data.polygons.foreach_get("center", c)
    return c.reshape(-1, 3)


def pca(p):
    c = p.mean(0)
    w, v = np.linalg.eigh(np.cov((p - c).T))
    return c, w, v          # ascending eigenvalues; v[:, i] is the i-th axis


def fit_circle(u, v):
    a = np.c_[2 * u, 2 * v, np.ones(len(u))]
    b = u * u + v * v
    (cu, cv, k), *_ = np.linalg.lstsq(a, b, rcond=None)
    return cu, cv, math.sqrt(max(k + cu * cu + cv * cv, 1e-12))


def delete_faces(ob, kill_mask):
    bm = bmesh.new()
    bm.from_mesh(ob.data)
    bm.faces.ensure_lookup_table()
    dead = [f for f, k in zip(bm.faces, kill_mask) if k]
    bmesh.ops.delete(bm, geom=dead, context="FACES")
    bm.to_mesh(ob.data)
    bm.free()
    ob.data.update()


def keep_largest_island(ob):
    bm = bmesh.new()
    bm.from_mesh(ob.data)
    seen = set()
    islands = []
    for f0 in bm.faces:
        if f0.index in seen:
            continue
        seen.add(f0.index)
        stack, isl = [f0], []
        while stack:
            f = stack.pop()
            isl.append(f)
            for e in f.edges:
                for g in e.link_faces:
                    if g.index not in seen:
                        seen.add(g.index)
                        stack.append(g)
        islands.append(isl)
    islands.sort(key=len, reverse=True)
    dead = [f for isl in islands[1:] for f in isl]
    bmesh.ops.delete(bm, geom=dead, context="FACES")
    bm.to_mesh(ob.data)
    bm.free()
    ob.data.update()
    return len(islands)


def fit_wheel(pts, up, along, centre_guess, r_guess):
    """Plane + circle of a tyre. pts: candidate points near the wheel. Returns (centre, normal, radius)."""
    normal = np.cross(up, along)
    normal /= np.linalg.norm(normal)
    centre = centre_guess.copy()
    r = r_guess
    for it in range(4):
        rel = pts - centre
        lat = rel @ normal
        inpl = rel - np.outer(lat, normal)
        u, v = inpl @ along, inpl @ up
        rad = np.hypot(u, v)
        band = 0.25 if it == 0 else 0.10
        sel = (np.abs(rad - r) < band * r) & (np.abs(lat - np.median(lat[np.abs(rad - r) < band * r])) < 0.25 * r)
        if sel.sum() < 50:
            break
        tyre = pts[sel]
        # plane: least-variance axis of the tyre ring
        c0, w, vec = pca(tyre)
        n2 = vec[:, 0]
        if n2 @ normal < 0:
            n2 = -n2
        if abs(n2 @ normal) > 0.8:
            normal = n2
        up_p = up - (up @ normal) * normal
        up_p /= np.linalg.norm(up_p)
        al_p = np.cross(normal, up_p)
        if al_p @ along < 0:
            al_p = -al_p
        rel = tyre - c0
        u, v = rel @ al_p, rel @ up_p
        # outer envelope per angle bin -> tread
        ang = np.arctan2(v - (centre - c0) @ up_p, u - (centre - c0) @ al_p)
        rr = np.hypot(u - (centre - c0) @ al_p, v - (centre - c0) @ up_p)
        bins = np.floor((ang + math.pi) / (2 * math.pi) * 72).astype(int) % 72
        eu, ev = [], []
        for b in range(72):
            m = bins == b
            if m.sum() >= 5:
                k = np.argsort(rr[m])[-max(1, m.sum() // 20):]
                eu.append(u[m][k].mean())
                ev.append(v[m][k].mean())
        if len(eu) < 12:
            break
        cu, cv, r = fit_circle(np.array(eu), np.array(ev))
        lat_c = np.median((tyre - c0) @ normal)
        centre = c0 + al_p * cu + up_p * cv + normal * lat_c
    return centre, normal, r


def main():
    a = blib.script_args()
    cfg = json.load(open(a[0]))
    src_root, out_dir = a[1], a[2]
    os.makedirs(os.path.join(out_dir, "previews"), exist_ok=True)
    blib.reset()
    objs = blib.meshes(blib.import_model(os.path.join(src_root, cfg["source"])))
    ob = blib.join(objs, "scan")
    blib.apply_world([ob])
    blib.triangulate(ob)
    report = {"source_tris": blib.tri_count(ob), "source_verts": len(ob.data.vertices)}

    # ---- 1. ground plane
    V = verts_np(ob)
    c, w, vec = pca(V)
    n = vec[:, 0]
    h = (V - c) @ n
    if abs(h.max()) < abs(h.min()):
        n = -n
        h = -h
    for _ in range(3):
        near = np.abs(h - np.median(h)) < 0.03 * (h.max() - h.min())
        c, w, vec = pca(V[near])
        n2 = vec[:, 0]
        n = n2 if n2 @ n > 0 else -n2
        h = (V - c) @ n
    H = float(h.max())
    cut = 0.035 * H
    fc = face_centres(ob)
    pre = blib.duplicate(ob, "pre")          # untouched copy for the second cut
    delete_faces(ob, ((fc - c) @ n) < cut)
    report["islands_after_ground_cut"] = keep_largest_island(ob)

    # ---- 2. wheels
    P = verts_np(ob)
    used = np.zeros(len(P), bool)
    idx = np.empty(len(ob.data.loops), np.int64)
    ob.data.loops.foreach_get("vertex_index", idx)
    used[idx] = True
    P = P[used]
    hp = (P - c) @ n
    flat = P - np.outer(hp, n)
    c2, w2, v2 = pca(flat)
    e1 = v2[:, 2]
    s = (flat - c2) @ e1
    low = hp < 0.30 * H
    mid = 0.5 * (s[low].min() + s[low].max())
    wheels = []
    for sign in (-1, 1):
        m = low & ((s - mid) * sign > 0)
        base = m & (hp < np.percentile(hp[m], 15))
        s0 = np.median(s[base])
        r0 = 0.30 * H
        near = (np.abs(s - s0) < 1.6 * r0) & (hp < 2.6 * r0)
        centre_guess = c + n * r0 + (c2 - c - ((c2 - c) @ n) * n) + e1 * s0
        centre_guess = centre_guess + (np.median((flat[base] - c2) @ np.cross(n, e1))) * np.cross(n, e1)
        wheels.append(fit_wheel(P[near], n, e1, centre_guess, r0))
    top = P[np.argmax(hp)]
    d0 = abs((top - wheels[0][0]) @ e1)
    d1 = abs((top - wheels[1][0]) @ e1)
    front, rear = (wheels[0], wheels[1]) if d0 < d1 else (wheels[1], wheels[0])
    Cf, nf, Rf = front
    Cr, nr, Rr = rear

    # ---- 3. bike frame from the rear wheel plane
    fwd = Cf - Cr
    fwd -= (fwd @ nr) * nr
    wb_src = float(np.linalg.norm(fwd))
    fwd /= wb_src
    up = np.cross(nr, fwd)
    if up @ n < 0:
        up = -up
    right = np.cross(fwd, up)                # Blender: X right, Y forward, Z up
    tilt = math.asin(max(-1.0, min(1.0, (Rf - Rr) / wb_src)))   # ground line tangent to both tyres
    fwd2 = fwd * math.cos(tilt) + up * math.sin(tilt)
    up2 = up * math.cos(tilt) - fwd * math.sin(tilt)
    scale = cfg["wheelbase_m"] / wb_src
    origin = Cr + fwd * (wb_src * 0.5) - up2 * Rr - fwd2 * 0.0
    origin = (Cr + (Cf - (((Cf - Cr) @ right) * right))) * 0.5
    origin = origin - up2 * (((origin - Cr) @ up2) + Rr)
    R3 = np.stack([right, fwd2, up2])        # rows: model axes in source coords
    M = np.eye(4)
    M[:3, :3] = R3 * scale
    M[:3, 3] = -(R3 @ origin) * scale
    Mb = Matrix(M.tolist())

    def to_model(p):
        return (R3 @ (np.asarray(p) - origin)) * scale

    cf, cr = to_model(Cf), to_model(Cr)
    rf, rr = Rf * scale, Rr * scale
    nf_m = R3 @ nf
    if nf_m[0] < 0:
        nf_m = -nf_m
    lean_deg = math.degrees(math.acos(max(-1.0, min(1.0, abs(up2 @ n)))))
    report.update(scale=scale, wheelbase_source_units=wb_src, lean_on_stand_deg=round(lean_deg, 1),
                  ground_height_span_source=H, wheel_dia_over_wheelbase=round((rf + rr) / cfg["wheelbase_m"], 3))

    # ---- 4. second cut on the untouched copy, now in metres
    blib.remove([ob])
    ob = pre
    ob.name = "bike"
    ob.data.transform(Mb)
    ob.data.update()
    fc = face_centres(ob)
    hw = cfg["tyre_half_width_m"]

    def wheel_coords(pts, centre, normal):
        rel = pts - centre
        lat = rel @ normal
        rad = np.linalg.norm(rel - np.outer(lat, normal), axis=1)
        return rad, lat

    x_axis = np.array([1.0, 0.0, 0.0])
    rad_r, lat_r = wheel_coords(fc, cr, x_axis)
    rad_f, lat_f = wheel_coords(fc, cf, nf_m)
    in_r = (rad_r <= rr + 0.006) & (np.abs(lat_r) <= hw + 0.01)
    in_f = (rad_f <= rf + 0.006) & (np.abs(lat_f) <= hw + 0.01)
    # the bike may lean on its stand, so the real ground is NOT the model's y = 0 plane:
    # cut against the fitted ground plane, expressed in the model frame
    n_m = R3 @ n
    c_m = to_model(c)
    ground_h = (fc - c_m) @ n_m
    kill = (ground_h < cfg.get("ground_cut_m", 0.045)) & ~in_r & ~in_f
    # side stand and anything else hanging under the belly between the wheels
    between = (fc[:, 1] > cr[1] + rr * 0.6) & (fc[:, 1] < cf[1] - rf * 0.6)
    kill |= between & (fc[:, 2] < cfg["underside_cut_m"]) & (rad_r > rr + 0.03) & (rad_f > rf + 0.03)
    delete_faces(ob, kill)
    keep_largest_island(ob)
    report["clean_tris"] = blib.tri_count(ob)
    blib.weld(ob, 1e-5)
    blib.decimate_to(ob, 160000)

    # ---- 5. split into rig parts
    theta = math.radians(cfg["head_angle_deg"])
    axis = np.array([0.0, -math.cos(theta), math.sin(theta)])          # up the head tube (Y fwd, Z up)
    perp = np.array([0.0, math.sin(theta), math.cos(theta)])           # forward-up, perpendicular to the axis
    cf_plane = cf.copy()
    cf_plane[0] = 0.0
    Q = cf_plane - perp * cfg["fork_offset_m"]                         # a point on the steering axis
    # steer angle baked into the scan: front wheel normal vs frame X, about the axis
    def flat_on_axis(v):
        v = v - (v @ axis) * axis
        return v / np.linalg.norm(v)
    a0, a1 = flat_on_axis(x_axis), flat_on_axis(nf_m)
    steer = math.atan2(np.cross(a0, a1) @ axis, a0 @ a1)
    report["steer_in_scan_deg"] = round(math.degrees(steer), 1)

    fc = face_centres(ob)
    rad_r, lat_r = wheel_coords(fc, cr, x_axis)
    rad_f, lat_f = wheel_coords(fc, cf, nf_m)
    inner = cfg["wheel_annulus_inner"]
    part = np.zeros(len(fc), np.int8)                                   # 0 Frame
    rel = fc - Q
    t = rel @ axis
    d = rel @ perp
    lat = fc[:, 0]
    head_top = cfg["head_tube_top_m"]
    is_fork = (d > 0.035) | ((t > head_top) & (d > -0.30)) | ((np.abs(lat) > 0.06) & (d > -0.015) & (t < head_top))
    is_fork &= fc[:, 1] > Q[1] - 0.45                                   # never the rear half
    part[is_fork] = 1
    part[is_fork & (t < cfg["fork_lower_split_m"])] = 2                 # ForkLower
    pz, py = cfg["swing_pivot_m"][0], cr[1] + cfg["swing_pivot_m"][1]   # pivot height, pivot y (forward of rear axle)
    u = np.clip((py - fc[:, 1]) / max(py - cr[1], 1e-6), 0.0, 1.5)      # 0 at the pivot .. 1 at the axle
    line_z = pz + (cr[2] - pz) * u
    is_swing = (fc[:, 1] < py - 0.02) & (fc[:, 2] < line_z + 0.075) & (fc[:, 2] > line_z - 0.16) & ~is_fork
    part[is_swing] = 5
    part[(rad_f >= inner * rf) & (rad_f <= rf + 0.02) & (np.abs(lat_f) <= hw + 0.012)] = 3
    part[(rad_r >= inner * rr) & (rad_r <= rr + 0.02) & (np.abs(lat_r) <= hw + 0.012)] = 4
    names = ["Frame", "Fork", "ForkLower", "FrontWheel", "RearWheel", "Swingarm"]
    parts = {}
    for i, name in enumerate(names):
        o = blib.duplicate(ob, name + "_LOD0")
        delete_faces(o, part != i)
        parts[name] = o
    blib.remove([ob])
    # small stray islands look like floating crumbs once the parts move
    for name, o in parts.items():
        blib.keep_big_islands(o, 40)
    # un-steer everything that turns with the bars
    unsteer = Matrix.Translation(Vector(Q)) @ Matrix.Rotation(-steer, 4, Vector(axis)) @ Matrix.Translation(-Vector(Q))
    for name in ("Fork", "ForkLower", "FrontWheel"):
        parts[name].data.transform(unsteer)
    cf_straight = np.array(unsteer @ Vector(cf))
    report["front_axle_off_plane_after_unsteer_m"] = round(float(cf_straight[0]), 4)
    cf_straight[0] = 0.0

    # ---- 6. material, pivots, LODs
    img = bpy.data.images.load(os.path.join(src_root, cfg["albedo"]))
    size = cfg.get("texture_size", 2048)
    report["albedo_source_px"] = list(img.size)
    if img.size[0] > size:
        img.scale(size, size)
    img.pack()
    mat = blib.pbr_material(cfg["id"].capitalize() + "Body", albedo=img, rough=cfg.get("roughness", 0.8), metal=0.0)
    pivots = {"Frame": np.zeros(3), "Fork": Q, "ForkLower": Q, "FrontWheel": cf_straight,
              "RearWheel": np.array([0.0, cr[1], cr[2]]), "Swingarm": np.array([0.0, py, pz])}
    export, tri_report = [], {}
    root = bpy.data.objects.new(cfg["id"], None)
    bpy.context.scene.collection.objects.link(root)
    export.append(root)
    for name in names:
        o = parts[name]
        o.data.materials.clear()
        o.data.materials.append(mat)
        blib.shade_smooth(o)
        before = blib.tri_count(o)
        blib.decimate_to(o, cfg["tris"][name])
        piv = bpy.data.objects.new(name, None)
        bpy.context.scene.collection.objects.link(piv)
        piv.parent = root
        piv.location = Vector(pivots[name])
        export.append(piv)
        o.data.transform(Matrix.Translation(-Vector(pivots[name])))
        o.parent = piv
        o.matrix_parent_inverse = Matrix.Identity(4)
        o.location = (0, 0, 0)
        lods = [o]
        tri_report[name] = {"cut": before, "LOD0": blib.tri_count(o)}
        for li, ratio in enumerate(cfg.get("lod_ratios", []), start=1):
            lo = blib.duplicate(o, f"{name}_LOD{li}")
            lo.parent = piv
            lo.matrix_parent_inverse = Matrix.Identity(4)
            blib.decimate_to(lo, max(60, int(cfg["tris"][name] * ratio)))
            tri_report[name][f"LOD{li}"] = blib.tri_count(lo)
            lods.append(lo)
        export.extend(lods)
    bpy.context.view_layer.update()

    # ---- measurements (Blender model coords -> glTF: (x, z, -y))
    def g(p):
        return [round(float(p[0]), 4), round(float(p[2]), 4), round(float(-p[1]), 4)]

    def world_pts(name):
        o = parts[name]
        return verts_np(o) + pivots[name]

    fork_pts = world_pts("Fork")
    frame_pts = world_pts("Frame")
    lx, rx = fork_pts[:, 0].min(), fork_pts[:, 0].max()
    grip_l = fork_pts[fork_pts[:, 0] < lx + 0.07].mean(0)
    grip_r = fork_pts[fork_pts[:, 0] > rx - 0.07].mean(0)
    mid_y = 0.5 * (cr[1] + cf[1])
    peg_zone = frame_pts[(frame_pts[:, 2] > 0.22) & (frame_pts[:, 2] < 0.50) & (np.abs(frame_pts[:, 1] - mid_y) < 0.35)]
    if len(peg_zone) > 20:
        plx, prx = peg_zone[:, 0].min(), peg_zone[:, 0].max()
        peg_l = peg_zone[peg_zone[:, 0] < plx + 0.04].mean(0)
        peg_r = peg_zone[peg_zone[:, 0] > prx - 0.04].mean(0)
        half = 0.5 * (abs(peg_l[0]) + abs(peg_r[0]))          # a scan is rarely symmetric: average the sides
        py_, pz_ = 0.5 * (peg_l[1] + peg_r[1]), 0.5 * (peg_l[2] + peg_r[2])
        peg_l, peg_r = np.array([-half, py_, pz_]), np.array([half, py_, pz_])
    else:
        peg_l, peg_r = np.array([-0.2, mid_y - 0.1, 0.33]), np.array([0.2, mid_y - 0.1, 0.33])
    seat_zone = frame_pts[(np.abs(frame_pts[:, 0]) < 0.07) & (frame_pts[:, 1] < mid_y) & (frame_pts[:, 1] > cr[1] + 0.05)]
    # seat = top surface about a third of the way from the bike's middle to the rear axle
    sy = mid_y - 0.33 * (mid_y - cr[1])
    near = seat_zone[np.abs(seat_zone[:, 1] - sy) < 0.05]
    seat = np.array([0.0, sy, near[:, 2].max() if len(near) else 0.83])
    top_back = seat_zone[seat_zone[:, 2] > seat[2] - 0.12]
    tail_y = top_back[:, 1].min() if len(top_back) else cr[1]
    tail = np.array([0.0, tail_y, seat[2]])
    gh = 0.5 * (abs(grip_l[0]) + abs(grip_r[0]))
    gy, gz = 0.5 * (grip_l[1] + grip_r[1]), 0.5 * (grip_l[2] + grip_r[2])
    allp = np.concatenate([world_pts(nm) for nm in names])
    doc = {
        "format": 1, "id": cfg["id"], "title": cfg.get("title", cfg["id"]), "glb": cfg["id"] + ".glb",
        "frame": "glTF model frame: +X right, +Y up, -Z forward; y = 0 ground, x = 0 frame plane, z = 0 midway between the axles; metres",
        "scale_assumption": "scan has no scale: wheelbase set to %.3f m from the config" % cfg["wheelbase_m"],
        "geometry": {
            "wheelbase": round(float(cr[1] and (cf_straight[1] - cr[1])), 4),
            "front_wheel_radius": round(float(rf), 4), "rear_wheel_radius": round(float(rr), 4),
            "head_angle_deg": cfg["head_angle_deg"], "head_angle_source": "config (not measurable reliably from the scan)",
            "fork_offset": cfg["fork_offset_m"],
            "seat_height": round(float(seat[2]), 4),
            "overall": {"length": round(float(allp[:, 1].max() - allp[:, 1].min()), 3),
                        "width": round(float(allp[:, 0].max() - allp[:, 0].min()), 3),
                        "height": round(float(allp[:, 2].max()), 3)},
        },
        "parts": {name: {"pivot": g(pivots[name])} for name in names},
        "axles": {"front": g(cf_straight), "rear": g([0.0, cr[1], cr[2]])},
        "steer_axis": {"point": g(Q), "direction": g(axis)},
        "swing_pivot": g(pivots["Swingarm"]),
        "mounts": {"grip_left": g([-gh, gy, gz]), "grip_right": g([gh, gy, gz]), "peg_left": g(peg_l), "peg_right": g(peg_r),
                   "seat": g(seat), "tail": g(tail)},
        "spec_override": {"wheelbase": round(float(cf_straight[1] - cr[1]), 4), "head_angle_deg": cfg["head_angle_deg"],
                          "fork_offset": cfg["fork_offset_m"], "front_wheel_radius": round(float(rf), 4),
                          "rear_wheel_radius": round(float(rr), 4)},
        "lods": ["LOD0", "LOD1", "LOD2"], "lod_distances_m": [0.0, 18.0, 60.0],
        "materials": {mat.name: {"tintable": bool(cfg.get("tintable", False)), "maps": ["albedo"]}},
        "tintable": bool(cfg.get("tintable", False)),
        "mass_class": cfg.get("mass_class", ""),
        "tris": tri_report,
        "tris_total": {k: sum(v[k] for v in tri_report.values()) for k in ("LOD0", "LOD1", "LOD2") if all(k in v for v in tri_report.values())},
        "report": report,
    }
    out_glb = os.path.join(out_dir, cfg["id"] + ".glb")
    # previews before export (export changes selection only)
    if "--previews" in a:
        lod0 = [parts[nm] for nm in names]
        pv = os.path.join(out_dir, "previews", cfg["id"])
        blib.render_views(lod0, pv + "_tex", views=("side", "side_r", "front", "quarter", "top", "quarter_rear"), forward="+Y")
        blib.render_views(lod0, pv + "_parts", views=("side", "quarter", "top"), color_type="RANDOM", forward="+Y")
        for li in (1, 2):
            lo = [o for o in export if o.name.endswith(f"_LOD{li}")]
            if lo:
                blib.render_views(lo, pv + f"_lod{li}", views=("side", "quarter"), forward="+Y")
    bpy.context.scene.collection.objects.link  # noqa: B018 (keep linter quiet)
    deselect = blib.deselect_all
    deselect()
    doc["bytes"] = blib.export_glb(out_glb, export, apply=False)
    with open(os.path.join(out_dir, cfg["id"] + ".json"), "w") as f:
        json.dump(doc, f, indent=1)
    print("bike_scan:", json.dumps({"geometry": doc["geometry"], "tris_total": doc["tris_total"], "report": report,
                                    "mounts": doc["mounts"], "bytes": doc["bytes"]}))


main()

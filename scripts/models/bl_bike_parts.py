"""Multi-object bike model (OBJ/glTF with separate wheels/chassis/bodywork) -> rigged game model.

    blender --background --python scripts/models/bl_bike_parts.py -- \
        <config.json> <user_models_dir> <out_dir> [--previews]

Output: same contract as bl_bike_scan.py (<id>.glb with pivot nodes Frame, Fork, FrontWheel,
RearWheel, Swingarm and <Part>_LOD0/1/2 meshes; <id>.json with geometry and mounts).

Steps: find the two wheels in the wheel object (split along the length, circle fit), orient
(-Z forward in glTF, wider tyre = rear unless `front` says otherwise), scale by `wheelbase_m`,
split the chassis object by connected islands (islands near the front axle -> Fork, near the
rear axle -> Swingarm), decimate to budget, textures resized, ORM packed (AO = 1, G = roughness
map, B = metal map). "Specular" maps have no slot in glTF metal-rough and are dropped.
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


def islands_split(ob, classify):
    """Split `ob` by connected islands. classify(points) -> part name. Returns {name: object}."""
    bm = bmesh.new()
    bm.from_mesh(ob.data)
    bm.faces.ensure_lookup_table()
    label = {}
    seen = set()
    for f0 in bm.faces:
        if f0.index in seen:
            continue
        seen.add(f0.index)
        stack, isl = [f0], []
        while stack:
            f = stack.pop()
            isl.append(f)
            for v in f.verts:
                for g in v.link_faces:
                    if g.index not in seen:
                        seen.add(g.index)
                        stack.append(g)
        pts = np.array([v.co[:] for f in isl for v in f.verts])
        name = classify(pts)
        for f in isl:
            label[f.index] = name
    bm.free()
    out = {}
    for name in sorted(set(label.values())):
        o = blib.duplicate(ob, name + "_src")
        b2 = bmesh.new()
        b2.from_mesh(o.data)
        b2.faces.ensure_lookup_table()
        bmesh.ops.delete(b2, geom=[f for f in b2.faces if label[f.index] != name], context="FACES")
        b2.to_mesh(o.data)
        b2.free()
        out[name] = o
    return out


def load_scaled(path, size, non_color=False):
    img = bpy.data.images.load(path)
    if non_color:
        img.colorspace_settings.name = "Non-Color"
    if max(img.size) > size:
        img.scale(size, size)
    return img


def pixels(img):
    a = np.empty(img.size[0] * img.size[1] * 4, np.float32)
    img.pixels.foreach_get(a)
    return a.reshape(img.size[1], img.size[0], 4)


def save_packed(img, path, fmt="PNG"):
    img.filepath_raw = path
    img.file_format = fmt
    img.save()
    out = bpy.data.images.load(path)
    out.pack()
    return out


def main():
    a = blib.script_args()
    cfg = json.load(open(a[0]))
    src_root, out_dir = a[1], a[2]
    tmp = os.path.join(out_dir, "tex")
    os.makedirs(os.path.join(out_dir, "previews"), exist_ok=True)
    os.makedirs(tmp, exist_ok=True)
    blib.reset()
    objs = blib.meshes(blib.import_model(os.path.join(src_root, cfg["source"])))
    blib.apply_world(objs)
    report = {"source_tris": blib.total_tris(objs), "source_objects": {o.name: blib.tri_count(o) for o in objs}}

    def pick(key):
        return next(o for o in objs if o.name.startswith(cfg["objects"][key]))

    wheels_ob = pick("wheels")
    W = verts_np(wheels_ob)
    ext = W.max(0) - W.min(0)
    length_axis = int(np.argmax(ext))
    up_axis = 2
    side_axis = 3 - length_axis - up_axis
    mid = 0.5 * (W[:, length_axis].min() + W[:, length_axis].max())
    ends = []
    for sign in (-1, 1):
        p = W[(W[:, length_axis] - mid) * sign > 0]
        c = 0.5 * (p.min(0) + p.max(0))
        r = 0.25 * ((p[:, length_axis].max() - p[:, length_axis].min()) + (p[:, up_axis].max() - p[:, up_axis].min()))
        ends.append({"c": c, "r": float(r), "w": float(p[:, side_axis].max() - p[:, side_axis].min()), "sign": sign})
    front_cfg = cfg.get("front")
    if front_cfg:
        front = ends[1] if front_cfg.startswith("+") else ends[0]
    else:
        front = min(ends, key=lambda e: e["w"])          # the rear tyre is the wide one
    rear = ends[0] if front is ends[1] else ends[1]
    report["front_guess"] = {"front_end_sign": front["sign"], "tyre_widths_src": [ends[0]["w"], ends[1]["w"]], "length_axis": "XYZ"[length_axis]}
    wb_src = abs(front["c"][length_axis] - rear["c"][length_axis])
    scale = cfg["wheelbase_m"] / wb_src
    ground = W[:, up_axis].min()
    # model frame in Blender: X right, Y forward, Z up; origin on the ground midway between the axles
    fwd = np.zeros(3)
    fwd[length_axis] = float(front["sign"])
    upv = np.array([0.0, 0.0, 1.0])
    right = np.cross(fwd, upv)
    R3 = np.stack([right, fwd, upv])
    origin = 0.5 * (front["c"] + rear["c"])
    origin[up_axis] = ground
    M = np.eye(4)
    M[:3, :3] = R3 * scale
    M[:3, 3] = -(R3 @ origin) * scale
    Mb = Matrix(M.tolist())
    for o in objs:
        o.data.transform(Mb)
        if Mb.determinant() < 0:
            o.data.flip_normals()
        o.data.update()
    to_m = lambda p: (R3 @ (np.asarray(p) - origin)) * scale  # noqa: E731
    cf, cr = to_m(front["c"]), to_m(rear["c"])
    cf[0] = cr[0] = 0.0
    rf, rr = front["r"] * scale, rear["r"] * scale
    report.update(scale=scale, wheelbase_source_units=wb_src)

    # ---- parts
    wh = islands_split(wheels_ob, lambda p: "FrontWheel" if p[:, 1].mean() > 0 else "RearWheel")
    fr_cap, sw_cap = cfg.get("fork_capture_radius", 1.25) * rf, cfg.get("swing_capture_radius", 1.25) * rr

    def chassis_class(p):
        c = p.mean(0)
        hi = p.max(0)
        lo = p.min(0)
        if math.hypot(c[1] - cf[1], c[2] - cf[2]) < fr_cap and lo[1] > cf[1] - 1.6 * rf:
            return "Fork"
        if math.hypot(c[1] - cr[1], c[2] - cr[2]) < sw_cap and hi[1] < cr[1] + 1.6 * rr:
            return "Swingarm"
        return "ChassisFrame"

    ch = islands_split(pick("chassis"), chassis_class)
    pieces = {"FrontWheel": [wh.get("FrontWheel")], "RearWheel": [wh.get("RearWheel")],
              "Fork": [ch.get("Fork")], "Swingarm": [ch.get("Swingarm")],
              "Frame": [ch.get("ChassisFrame"), pick("bodywork"), pick("electrics")]}
    budget_key = {id(ch.get("ChassisFrame")): "ChassisFrame", id(pick("bodywork")): "Bodywork", id(pick("electrics")): "Elec_comp"}

    # ---- materials
    mats = {}
    mat_doc = {}
    for mname, m in cfg["materials"].items():
        tdir = os.path.join(src_root, cfg["textures_dir"])
        size = m.get("size", 2048)
        alb = load_scaled(os.path.join(tdir, m["albedo"]), size)
        alb = save_packed(alb, os.path.join(tmp, f"{mname}_albedo.png"))
        def chan(key):
            if not m.get(key):
                return None
            im = bpy.data.images.load(os.path.join(tdir, m[key]))
            im.colorspace_settings.name = "Non-Color"
            t = min(size, max(im.size)) if key == first else orm_size[0]
            orm_size[0] = t
            if tuple(im.size) != (t, t):
                im.scale(t, t)
            return pixels(im)[:, :, 0]

        first = "metal" if m.get("metal") else "rough"
        orm_size = [size]
        metal = chan("metal")
        rough = chan("rough")
        h, w = (metal if metal is not None else rough).shape
        orm = np.ones((h, w, 4), np.float32)
        orm[:, :, 1] = rough if rough is not None else m.get("rough_value", 0.5)
        orm[:, :, 2] = metal if metal is not None else 0.0
        oi = bpy.data.images.new(f"{mname}_orm", w, h, alpha=False, is_data=True)
        oi.pixels.foreach_set(orm.ravel())
        oi = save_packed(oi, os.path.join(tmp, f"{mname}_orm.png"))
        nrm = save_packed(load_scaled(os.path.join(tdir, m["normal"]), size, True), os.path.join(tmp, f"{mname}_normal.png")) if m.get("normal") else None
        emi = save_packed(load_scaled(os.path.join(tdir, m["emission"]), min(size, 1024)), os.path.join(tmp, f"{mname}_emission.png")) if m.get("emission") else None
        mats[mname] = blib.pbr_material("MotoE" + mname, albedo=alb, orm=oi, normal=nrm, emission=emi, emission_strength=float(m.get("emission_strength", 0.5)))
        mat_doc[mats[mname].name] = {"tintable": bool(m.get("tintable", False)), "size": size,
                                     "maps": ["albedo", "orm"] + (["normal"] if nrm else []) + (["emission"] if emi else []),
                                     "emissive": bool(emi)}
    for o in objs + list(wh.values()) + list(ch.values()):
        src_name = o.data.materials[0].name if o.data.materials and o.data.materials[0] else ""
        key = next((k for k in mats if src_name.lower().startswith(k.lower()[:5])), None)
        if key:
            o.data.materials.clear()
            o.data.materials.append(mats[key])
            for poly in o.data.polygons:
                poly.material_index = 0

    # ---- pivots, decimation, LODs
    theta = math.radians(cfg["head_angle_deg"])
    axis = np.array([0.0, -math.cos(theta), math.sin(theta)])
    perp = np.array([0.0, math.sin(theta), math.cos(theta)])
    Q = cf - perp * cfg["fork_offset_m"]
    sw_pts = verts_np(ch["Swingarm"]) if ch.get("Swingarm") else np.array([[0, cr[1] + 0.4, cr[2]]])
    sw_front = sw_pts[sw_pts[:, 1] > sw_pts[:, 1].max() - 0.03].mean(0)
    pivots = {"Frame": np.zeros(3), "Fork": Q, "FrontWheel": cf, "RearWheel": cr, "Swingarm": np.array([0.0, sw_front[1], sw_front[2]])}
    root = bpy.data.objects.new(cfg["id"], None)
    bpy.context.scene.collection.objects.link(root)
    export, tri_report, lod0 = [root], {}, []
    world = {}
    for part in ("Frame", "Fork", "FrontWheel", "RearWheel", "Swingarm"):
        srcs = [o for o in pieces[part] if o is not None]
        if not srcs:
            continue
        for o in srcs:
            blib.triangulate(o)
            blib.decimate_to(o, cfg["tris"][budget_key.get(id(o), part)])
        variants = [srcs]
        for ratio in cfg.get("lod_ratios", []):
            lv = []
            for o in srcs:
                d = blib.duplicate(o, o.name + "_l")
                blib.decimate_to(d, max(40, int(cfg["tris"][budget_key.get(id(o), part)] * ratio)))
                lv.append(d)
            variants.append(lv)
        piv = bpy.data.objects.new(part, None)
        bpy.context.scene.collection.objects.link(piv)
        piv.parent = root
        piv.location = Vector(pivots[part])
        export.append(piv)
        tri_report[part] = {}
        for li, group in enumerate(variants):
            o = blib.join(group, f"{part}_LOD{li}") if len(group) > 1 else group[0]
            o.name = f"{part}_LOD{li}"
            blib.shade_smooth(o)
            if li == 0:
                world[part] = verts_np(o).copy()
                lod0.append(o)
            o.data.transform(Matrix.Translation(-Vector(pivots[part])))
            o.parent = piv
            o.matrix_parent_inverse = Matrix.Identity(4)
            o.location = (0, 0, 0)
            tri_report[part][f"LOD{li}"] = blib.tri_count(o)
            export.append(o)
    bpy.context.view_layer.update()

    # ---- measurements
    def g(p):
        return [round(float(p[0]), 4), round(float(p[2]), 4), round(float(-p[1]), 4)]

    F = world["Frame"]
    allp = np.concatenate(list(world.values()))
    mid_y = 0.5 * (cf[1] + cr[1])
    # seat: lowest point of the top profile between the middle and the rear axle (the dip the rider sits in)
    best = None
    for y in np.arange(cr[1] + 0.15, mid_y + 0.25, 0.03):
        sl = F[(np.abs(F[:, 1] - y) < 0.02) & (np.abs(F[:, 0]) < 0.08)]
        if len(sl) > 5 and (best is None or sl[:, 2].max() < best[2]):
            best = np.array([0.0, y, sl[:, 2].max()])
    seat = best if best is not None else np.array([0.0, mid_y - 0.2, 0.75])
    # grips: widest points in the upper front quarter (bars or the fairing ends when the bars are hidden)
    fq = allp[(allp[:, 1] > mid_y + 0.15) & (allp[:, 1] < cf[1] + 0.1) & (allp[:, 2] > seat[2] + 0.02)]
    if len(fq) < 20:
        fq = allp[(allp[:, 1] > mid_y + 0.15) & (allp[:, 2] > 0.6 * allp[:, 2].max())]
    wmax = np.percentile(np.abs(fq[:, 0]), 99)
    tips = fq[np.abs(fq[:, 0]) > wmax - 0.04]
    grip = np.array([min(wmax - 0.03, 0.36), tips[:, 1].mean(), tips[:, 2].mean()])
    lowmid = F[(np.abs(F[:, 1] - (seat[1] + 0.25)) < 0.25) & (F[:, 2] < seat[2] - 0.30) & (F[:, 2] > 0.12)]
    if len(lowmid) > 20:
        pw = np.percentile(np.abs(lowmid[:, 0]), 98)
        edge = lowmid[np.abs(lowmid[:, 0]) > pw - 0.03]
        peg = np.array([pw, edge[:, 1].mean(), edge[:, 2].mean()])
    else:
        peg = np.array([0.22, seat[1] + 0.45, max(0.2, seat[2] - 0.05)])   # feet-forward guess
    tail = np.array([0.0, max(cr[1] - 0.1, F[:, 1].min() + 0.1), seat[2] + 0.08])
    doc = {
        "format": 1, "id": cfg["id"], "title": cfg.get("title", cfg["id"]), "glb": cfg["id"] + ".glb",
        "frame": "glTF model frame: +X right, +Y up, -Z forward; y = 0 ground, x = 0 frame plane, z = 0 midway between the axles; metres",
        "scale_assumption": "source has no unit: wheelbase set to %.3f m from the config" % cfg["wheelbase_m"],
        "geometry": {"wheelbase": round(float(cf[1] - cr[1]), 4), "front_wheel_radius": round(rf, 4), "rear_wheel_radius": round(rr, 4),
                     "head_angle_deg": cfg["head_angle_deg"], "head_angle_source": "config (hub-centre steering: no head tube to measure)",
                     "fork_offset": cfg["fork_offset_m"], "seat_height": round(float(seat[2]), 4),
                     "overall": {"length": round(float(allp[:, 1].max() - allp[:, 1].min()), 3),
                                 "width": round(float(allp[:, 0].max() - allp[:, 0].min()), 3), "height": round(float(allp[:, 2].max()), 3)}},
        "parts": {k: {"pivot": g(v)} for k, v in pivots.items() if k in tri_report},
        "axles": {"front": g(cf), "rear": g(cr)},
        "steer_axis": {"point": g(Q), "direction": g(axis)},
        "swing_pivot": g(pivots["Swingarm"]),
        "mounts": {"grip_left": g([-grip[0], grip[1], grip[2]]), "grip_right": g(grip), "peg_left": g([-peg[0], peg[1], peg[2]]),
                   "peg_right": g(peg), "seat": g(seat), "tail": g(tail)},
        "spec_override": {"wheelbase": round(float(cf[1] - cr[1]), 4), "head_angle_deg": cfg["head_angle_deg"], "fork_offset": cfg["fork_offset_m"],
                          "front_wheel_radius": round(rf, 4), "rear_wheel_radius": round(rr, 4)},
        "lods": ["LOD0", "LOD1", "LOD2"], "lod_distances_m": [0.0, 18.0, 60.0],
        "materials": mat_doc, "tintable": any(m["tintable"] for m in mat_doc.values()),
        "dropped_maps": ["Specular_* (no slot in glTF metal-rough)"],
        "mass_class": cfg.get("mass_class", ""), "tris": tri_report,
        "tris_total": {k: sum(v.get(k, 0) for v in tri_report.values()) for k in ("LOD0", "LOD1", "LOD2")},
        "report": report,
    }
    if "--previews" in a:
        pv = os.path.join(out_dir, "previews", cfg["id"])
        blib.render_views(lod0, pv + "_tex", views=("side", "side_r", "front", "quarter", "top", "quarter_rear"), forward="+Y")
        blib.render_views(lod0, pv + "_parts", views=("side", "quarter"), color_type="RANDOM", forward="+Y")
        for li in (1, 2):
            blib.render_views([o for o in export if o.name.endswith(f"_LOD{li}")], pv + f"_lod{li}", views=("side", "quarter"), forward="+Y")
    doc["bytes"] = blib.export_glb(os.path.join(out_dir, cfg["id"] + ".glb"), export, apply=False, tangents=True)
    json.dump(doc, open(os.path.join(out_dir, cfg["id"] + ".json"), "w"), indent=1)
    for f in os.listdir(tmp):
        os.remove(os.path.join(tmp, f))
    os.rmdir(tmp)
    print("bike_parts:", json.dumps({k: doc[k] for k in ("geometry", "tris_total", "tris", "mounts", "report", "bytes")}))


main()

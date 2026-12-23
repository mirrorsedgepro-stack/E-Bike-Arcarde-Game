"""High-poly showroom car (glTF, ~1M tris, flat-colour materials) -> traffic car (Blender batch).

    blender --background --python scripts/models/bl_car.py -- \
        <source.glb> <out_dir> <id> [--title "..."] [--debadge] [--tris 5000] [--tex 1024] [--previews]

Output: <id>.glb with nodes
    Body          meshes Body_LOD0 (<= --tris incl. wheels), Body_LOD1 (~1500), Body_LOD2 (~300)
    Wheel_FL, Wheel_FR, Wheel_RL, Wheel_RR   (origin on the axle, spin about local X)
materials CarBody, CarGlass-free single atlas: CarBody, LightHead, LightTail (same textures; the
game switches emission on the two light materials), WheelTyre, WheelRim;
<id>_paintmask.png (white where the body paint is: lets the game recolour cars) and <id>.json.

How: wheels are found by node name and replaced by one procedural wheel; everything else is
voxel-remeshed into a watertight hull, faces that cannot be seen from outside are dropped, the hull
is decimated and unwrapped, and every texel takes colour / roughness / metal from the NEAREST source
surface (the source is flat-colour PBR, so no renderer is needed). Interior, engine bay, door
animations and transparency are gone: glass becomes dark glossy paint.

Car frame (glTF): -Z forward, +Y up, y = 0 ground, origin under the middle of the wheelbase.
--debadge drops source nodes named like logos / badges / lettering before anything else, so the
maker's marks neither bump the hull nor colour the texture. Not applied by default.
"""
import json
import math
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bmesh  # noqa: E402
import bpy  # noqa: E402
import numpy as np  # noqa: E402
from mathutils import Matrix, Vector  # noqa: E402
from mathutils.bvhtree import BVHTree  # noqa: E402

import blib  # noqa: E402

BADGE_RE = re.compile(r"logo|badge|emblem|letter|script|nameplate|hyundai|brandname|wordmark", re.I)
WHEEL_RE = re.compile(r"^trim_.*wheel", re.I)


def opt(a, name, default=None):
    return a[a.index(name) + 1] if name in a else default


def verts_np(ob):
    co = np.empty(len(ob.data.vertices) * 3, np.float64)
    ob.data.vertices.foreach_get("co", co)
    return co.reshape(-1, 3)


def has_ancestor(o, rx):
    p = o
    while p is not None:
        if rx.search(p.name):
            return True
        p = p.parent
    return False


def classify(name, rgba):
    n = name.lower()
    if "headlight" in n or "glassbulb" in n or n.startswith("clearglass"):
        return "lamp"
    if "red" in n and ("light" in n or "taillight" in n):
        return "tail"
    if "orange" in n and "light" in n:
        return "indicator"
    if "glass" in n:
        return "glass"
    if n.startswith("material-"):
        return "paint"
    return "body"


def wheel_mesh(radius, width, rim_ratio=0.62, seg=14):
    """Lathe wheel about the X axis, centred on the origin. Returns object with 2 material slots."""
    w = width * 0.5
    r, rr = radius, radius * rim_ratio
    prof = [(-w * 0.6, 0.0, 1), (-w * 0.85, rr * 0.95, 1), (-w, rr * 1.03, 0), (-w * 0.75, r, 0),
            (w * 0.75, r, 0), (w, rr * 1.03, 0), (w * 0.6, 0.0, 0)]
    verts, faces, mats = [], [], []
    for i in range(seg):
        ang = 2 * math.pi * i / seg
        for x, rad, _ in prof:
            verts.append((x, rad * math.cos(ang), rad * math.sin(ang)))
    n = len(prof)
    for i in range(seg):
        j = (i + 1) % seg
        for k in range(n - 1):
            a, b, c, d = i * n + k, i * n + k + 1, j * n + k + 1, j * n + k
            if prof[k][1] == 0.0:
                faces.append((a, b, c))
            elif prof[k + 1][1] == 0.0:
                faces.append((a, b, d))
            else:
                faces.append((a, b, c, d))
            mats.append(1 if (prof[k][2] and prof[k + 1][2]) else 0)
    ob = blib.new_object("WheelMesh", verts, faces)
    return ob, mats


def main():
    a = blib.script_args()
    src, out_dir, cid = a[0], a[1], a[2]
    budget = int(opt(a, "--tris", 5000))
    tex = int(opt(a, "--tex", 1024))
    debadge = "--debadge" in a
    os.makedirs(os.path.join(out_dir, "previews"), exist_ok=True)
    blib.reset()
    blib.import_model(src)
    blib.clear_animation()
    objs = [o for o in bpy.data.objects if o.type == "MESH"]
    report = {"source_tris": blib.total_tris(objs), "source_mesh_objects": len(objs), "source_materials": len(bpy.data.materials)}
    wheel_objs = [o for o in objs if has_ancestor(o, WHEEL_RE)]
    badge_objs = [o for o in objs if o not in wheel_objs and has_ancestor(o, BADGE_RE)]
    report["badge_nodes_found"] = sorted({o.name for o in badge_objs})[:40]
    report["debadged"] = debadge
    body_objs = [o for o in objs if o not in wheel_objs and not (debadge and o in badge_objs)]
    blib.apply_world(objs)
    if debadge:
        blib.remove(badge_objs)

    # ---- wheels: four clusters by quadrant
    wp = np.concatenate([verts_np(o) for o in wheel_objs])
    cx, cy = 0.5 * (wp[:, 0].min() + wp[:, 0].max()), 0.5 * (wp[:, 1].min() + wp[:, 1].max())
    ground = float(wp[:, 2].min())
    quads = {}
    for sx in (-1, 1):
        for sy in (-1, 1):
            q = wp[((wp[:, 0] - cx) * sx > 0) & ((wp[:, 1] - cy) * sy > 0)]
            lo, hi = q.min(0), q.max(0)
            quads[(sx, sy)] = {"c": 0.5 * (lo + hi), "r": 0.25 * ((hi[1] - lo[1]) + (hi[2] - lo[2])), "w": hi[0] - lo[0]}
    radius = float(np.mean([q["r"] for q in quads.values()]))
    width = float(np.mean([q["w"] for q in quads.values()]))
    rim_rgb = [0.55, 0.56, 0.58]
    blib.remove(wheel_objs)

    # ---- frame: source front is Blender -Y (glTF +Z); turn so the nose is +Y, origin under the wheelbase centre
    T = Matrix.Rotation(math.pi, 4, "Z") @ Matrix.Translation(Vector((-cx, -cy, -ground)))
    for o in body_objs:
        o.data.transform(T)

    def tp(p):
        return np.array(T @ Vector(p))

    wheels = {}
    for (sx, sy), q in quads.items():
        c = tp(q["c"])
        name = "Wheel_" + ("F" if c[1] > 0 else "R") + ("L" if c[0] < 0 else "R")
        wheels[name] = c

    # ---- source lookup: per-face material class and PBR values
    src_ob = blib.join(body_objs, "source")
    blib.triangulate(src_ob)
    mats = []
    for m in src_ob.data.materials:
        pv = blib.principled_values(m)
        rgba, rough, metal = (*pv[0], pv[1]), pv[3], pv[2]
        mats.append({"name": m.name if m else "", "rgba": list(rgba), "rough": rough, "metal": metal, "cls": classify(m.name if m else "", rgba)})
    nfaces = len(src_ob.data.polygons)
    fm = np.empty(nfaces, np.int32)
    src_ob.data.polygons.foreach_get("material_index", fm)
    SV = verts_np(src_ob)
    lo, hi = SV.min(0), SV.max(0)
    length, wid, height = float(hi[1] - lo[1]), float(hi[0] - lo[0]), float(hi[2])
    idx = np.empty(nfaces * 3, np.int32)
    src_ob.data.polygons.foreach_get("vertices", idx)
    bvh = BVHTree.FromPolygons([Vector(v) for v in SV], idx.reshape(-1, 3).tolist())
    paint = max((m for m in mats if m["cls"] == "paint"), key=lambda m: int((fm == mats.index(m)).sum()), default=None)

    # ---- hull
    hull = blib.duplicate(src_ob, "Body_LOD0")
    # body panels are open one-sided sheets: a voxel remesh needs volume, so thicken them first
    sol = hull.modifiers.new("sol", "SOLIDIFY")
    sol.thickness = float(opt(a, "--shell", 0.03))
    sol.offset = 0.0
    blib.apply_modifier(hull, sol)
    blib.voxel_remesh(hull, float(opt(a, "--voxel", 0.02)))
    report["hull_voxel_tris"] = blib.tri_count(hull)
    blib.cull_hidden_faces(hull, n_dirs=40)
    blib.keep_big_islands(hull, 200)
    report["hull_visible_tris"] = blib.tri_count(hull)
    wheel_ob, wheel_face_mats = wheel_mesh(radius, width)
    wheel_tris = blib.tri_count(wheel_ob) if hasattr(blib, "tri_count") else 0
    blib.triangulate(hull)
    blib.decimate_to(hull, budget - 4 * wheel_tris)
    blib.shade_smooth(hull)
    blib.smart_uv(hull, angle=60.0, margin=0.004)

    # ---- nearest-surface texture transfer
    me = hull.data
    me.calc_loop_triangles()
    uv = np.empty(len(me.loops) * 2, np.float64)
    me.uv_layers.active.data.foreach_get("uv", uv)
    uv = uv.reshape(-1, 2)
    HV = verts_np(hull)
    albedo = np.zeros((tex, tex, 3), np.float32)
    orm = np.zeros((tex, tex, 3), np.float32)
    pmask = np.zeros((tex, tex), np.float32)
    filled = np.zeros((tex, tex), bool)
    face_cls = {}
    pal = np.array([m["rgba"][:3] for m in mats], np.float32)
    LAMP, TAIL, GLASS = (0.86, 0.87, 0.9), (0.45, 0.02, 0.02), (0.035, 0.04, 0.05)
    for lt in me.loop_triangles:
        p3 = HV[list(lt.vertices)]
        t2 = uv[list(lt.loops)] * tex
        x0, y0 = np.floor(t2.min(0)).astype(int) - 1
        x1, y1 = np.ceil(t2.max(0)).astype(int) + 1
        x0, y0, x1, y1 = max(x0, 0), max(y0, 0), min(x1, tex - 1), min(y1, tex - 1)
        if x1 < x0 or y1 < y0:
            continue
        gx, gy = np.meshgrid(np.arange(x0, x1 + 1) + 0.5, np.arange(y0, y1 + 1) + 0.5)
        d = (t2[1, 1] - t2[2, 1]) * (t2[0, 0] - t2[2, 0]) + (t2[2, 0] - t2[1, 0]) * (t2[0, 1] - t2[2, 1])
        if abs(d) < 1e-9:
            continue
        w0 = ((t2[1, 1] - t2[2, 1]) * (gx - t2[2, 0]) + (t2[2, 0] - t2[1, 0]) * (gy - t2[2, 1])) / d
        w1 = ((t2[2, 1] - t2[0, 1]) * (gx - t2[2, 0]) + (t2[0, 0] - t2[2, 0]) * (gy - t2[2, 1])) / d
        w2 = 1.0 - w0 - w1
        inside = (w0 > -0.08) & (w1 > -0.08) & (w2 > -0.08)
        ys, xs = np.nonzero(inside)
        votes = {}
        for yy, xx in zip(ys, xs):
            b = np.clip([w0[yy, xx], w1[yy, xx], w2[yy, xx]], 0.0, 1.0)
            b /= b.sum()
            hit = bvh.find_nearest(Vector(b @ p3))
            m = mats[fm[hit[2]]] if hit[2] is not None else mats[0]
            cls = m["cls"]
            py, px = y0 + yy, x0 + xx
            if cls == "lamp":
                col, r, mt = LAMP, 0.15, 0.3
            elif cls == "tail":
                col, r, mt = TAIL, 0.25, 0.2
            elif cls == "glass":
                col, r, mt = GLASS, 0.06, 0.6
            else:
                col, r, mt = m["rgba"][:3], m["rough"], m["metal"]
                if cls == "paint":
                    r, mt = 0.28, 0.35
            albedo[py, px] = col
            orm[py, px] = (1.0, r, mt)
            pmask[py, px] = 1.0 if (cls == "paint" and m is paint) else 0.0
            filled[py, px] = True
            votes[cls] = votes.get(cls, 0) + 1
        if votes:
            total = sum(votes.values())
            lit = votes.get("lamp", 0) + votes.get("tail", 0)
            if lit >= 0.3 * total:                       # light strips are thin: a third of a face is enough
                face_cls[lt.polygon_index] = "tail" if votes.get("tail", 0) >= votes.get("lamp", 0) else "lamp"
            else:
                face_cls[lt.polygon_index] = max(votes, key=votes.get)
    for _ in range(6):                                   # padding so mip-maps do not bleed black
        for dy, dx in ((0, 1), (0, -1), (1, 0), (-1, 0)):
            sh = np.roll(filled, (dy, dx), (0, 1))
            new = sh & ~filled
            for arr in (albedo, orm):
                arr[new] = np.roll(arr, (dy, dx), (0, 1))[new]
            pmask[new] = np.roll(pmask, (dy, dx), (0, 1))[new]
            filled |= new
    albedo[~filled] = albedo[filled].mean(0) if filled.any() else 0.5
    orm[~filled] = (1.0, 0.5, 0.0)

    def to_image(name, arr, non_color, path):
        h, w = arr.shape[:2]
        rgba = np.ones((h, w, 4), np.float32)
        rgba[:, :, :3] = arr if arr.ndim == 3 else arr[:, :, None]
        img = bpy.data.images.new(name, w, h, alpha=False, is_data=non_color)
        img.pixels.foreach_set(rgba.ravel())
        img.filepath_raw = path
        img.file_format = "PNG"
        img.save()
        out = bpy.data.images.load(path)
        if non_color:
            out.colorspace_settings.name = "Non-Color"
        out.pack()
        return out

    # the albedo array holds linear glTF factors: store as sRGB
    srgb = np.where(albedo <= 0.0031308, albedo * 12.92, 1.055 * np.power(np.maximum(albedo, 1e-6), 1 / 2.4) - 0.055)
    tmp_a, tmp_o = os.path.join(out_dir, "_albedo.png"), os.path.join(out_dir, "_orm.png")
    img_a = to_image(cid + "_albedo", srgb, True, tmp_a)
    img_a.colorspace_settings.name = "sRGB"
    img_o = to_image(cid + "_orm", orm, True, tmp_o)
    to_image(cid + "_paintmask", pmask, True, os.path.join(out_dir, cid + "_paintmask.png"))

    m_body = blib.pbr_material("CarBody", albedo=img_a, orm=img_o)
    m_head = blib.pbr_material("LightHead", albedo=img_a, orm=img_o)
    m_tail = blib.pbr_material("LightTail", albedo=img_a, orm=img_o)
    me.materials.clear()
    for m in (m_body, m_head, m_tail):
        me.materials.append(m)
    centres = np.empty(len(me.polygons) * 3)
    me.polygons.foreach_get("center", centres)
    centres = centres.reshape(-1, 3)
    counts = {"LightHead": 0, "LightTail": 0}
    for p in me.polygons:
        cls = face_cls.get(p.index, "body")
        y = centres[p.index][1]
        if cls == "lamp" and y > 0.30 * length:
            p.material_index = 1
            counts["LightHead"] += 1
        elif cls in ("tail", "lamp") and y < -0.25 * length:
            p.material_index = 2
            counts["LightTail"] += 1
        else:
            p.material_index = 0
    report["light_faces"] = counts

    # ---- LODs, wheels, export
    m_tyre = blib.pbr_material("WheelTyre", color=(0.03, 0.03, 0.03, 1), rough=0.85)
    m_rim = blib.pbr_material("WheelRim", color=(*rim_rgb, 1), rough=0.35, metal=0.9)
    wheel_ob.data.materials.append(m_tyre)
    wheel_ob.data.materials.append(m_rim)
    for p, mi in zip(wheel_ob.data.polygons, wheel_face_mats):
        p.material_index = mi
        p.use_smooth = True
    root = bpy.data.objects.new(cid, None)
    bpy.context.scene.collection.objects.link(root)
    body = bpy.data.objects.new("Body", None)
    bpy.context.scene.collection.objects.link(body)
    body.parent = root
    export = [root, body, hull]
    hull.parent = body
    tris = {"LOD0": blib.tri_count(hull) + 4 * wheel_tris}
    lod_src = hull
    for li, target in ((1, 1500), (2, 300)):
        lo_ob = blib.duplicate(lod_src, f"Body_LOD{li}")
        lo_ob.parent = body
        blib.decimate_to(lo_ob, target - (4 * wheel_tris if li == 1 else 0))
        tris[f"LOD{li}"] = blib.tri_count(lo_ob) + (4 * wheel_tris if li == 1 else 0)
        export.append(lo_ob)
    wheel_nodes = {}
    for i, (name, c) in enumerate(sorted(wheels.items())):
        wo = wheel_ob if i == 0 else bpy.data.objects.new(name, wheel_ob.data)
        if i:
            bpy.context.scene.collection.objects.link(wo)
        wo.name = name
        wo.parent = root
        wo.location = Vector((c[0], c[1], radius))
        export.append(wo)
        wheel_nodes[name] = [round(float(c[0]), 4), round(radius, 4), round(float(-c[1]), 4)]
    bpy.context.view_layer.update()
    if "--previews" in a:
        pv = os.path.join(out_dir, "previews", cid)
        show = [hull] + [o for o in export if o.name.startswith("Wheel_")]
        blib.render_views(show, pv, views=("side", "front", "quarter", "quarter_rear", "top"), forward="+Y")
        blib.render_views([o for o in export if o.name == "Body_LOD1"], pv + "_lod1", views=("quarter",), forward="+Y")
        blib.render_views([o for o in export if o.name == "Body_LOD2"], pv + "_lod2", views=("quarter",), forward="+Y")
    size = blib.export_glb(os.path.join(out_dir, cid + ".glb"), export, apply=False)
    os.remove(tmp_a)
    os.remove(tmp_o)
    HV = verts_np(hull)
    cabin = HV[HV[:, 2] > 0.62 * height]
    doc = {
        "format": 1, "id": cid, "title": opt(a, "--title", cid), "glb": cid + ".glb", "paint_mask": cid + "_paintmask.png",
        "frame": "glTF: -Z forward, +Y up, y = 0 ground, origin under the middle of the wheelbase; metres",
        "length": round(length, 3), "width": round(wid, 3), "height": round(height, 3),
        "wheelbase": round(float(abs(wheels["Wheel_FL"][1] - wheels["Wheel_RL"][1])), 3),
        "track": round(float(abs(wheels["Wheel_FL"][0] - wheels["Wheel_FR"][0])), 3),
        "wheel_radius": round(radius, 4), "wheel_width": round(width, 4), "wheels": wheel_nodes,
        "front_wheels": ["Wheel_FL", "Wheel_FR"],
        "materials": {"body": "CarBody", "head_lights": "LightHead", "tail_lights": "LightTail", "tyre": "WheelTyre", "rim": "WheelRim"},
        "paint_rgb_linear": [round(float(x), 3) for x in (paint["rgba"][:3] if paint else (0.5, 0.5, 0.5))],
        "lods": ["Body_LOD0", "Body_LOD1", "Body_LOD2"], "lod_distances_m": [0.0, 35.0, 110.0], "wheels_hidden_beyond_m": 110.0,
        "collision": {"boxes": [
            {"centre": [0.0, round(0.5 * (0.62 * height) + 0.09, 3), round(float(-(lo[1] + hi[1]) * 0.5), 3)], "size": [round(wid * 0.94, 3), round(0.62 * height - 0.18, 3), round(length, 3)]},
            {"centre": [0.0, round(0.81 * height, 3), round(float(-(cabin[:, 1].min() + cabin[:, 1].max()) * 0.5), 3)],
             "size": [round(wid * 0.8, 3), round(0.38 * height, 3), round(float(cabin[:, 1].max() - cabin[:, 1].min()), 3)]}]},
        "tris": tris, "texture_px": tex, "bytes": size, "debadged": debadge, "report": report,
    }
    json.dump(doc, open(os.path.join(out_dir, cid + ".json"), "w"), indent=1)
    print("car:", json.dumps({k: doc[k] for k in ("id", "length", "width", "height", "wheelbase", "track", "wheel_radius", "tris", "bytes", "report")}))


main()

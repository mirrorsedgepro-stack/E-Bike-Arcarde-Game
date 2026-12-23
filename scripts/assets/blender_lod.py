"""Decimate a model to its triangle budget and add explicit LODs (Blender batch script).

    blender --background --python scripts/assets/blender_lod.py -- in.glb out.glb \
        --category traffic_car            # budgets below
    blender --background --python scripts/assets/blender_lod.py -- in.fbx out.glb \
        --tris 12000 --lods 0.5,0.2 --no-merge

What it does:
  1. imports .glb / .gltf / .fbx / .obj into an empty scene;
  2. applies modifiers, triangulates, optionally merges by distance;
  3. if the scene has more triangles than the budget, decimates every mesh by
     the same ratio (Collapse; UV seams and sharp edges are respected as far
     as the modifier allows) so the total lands on the budget;
  4. for each ratio in --lods makes a decimated copy named <name>_LOD1,
     <name>_LOD2, ... and renames the original to <name>_LOD0;
  5. exports .glb (+Y up) and prints the triangle count per LOD.

Godot also generates automatic mesh LODs at import time. Explicit LODs are for
the cases where that is not enough: hero bike silhouettes, and traffic cars
where LOD2 should drop the interior and wheels' detail entirely. Pass
--lods "" to only enforce the budget and leave the rest to Godot.

Written for Blender 4.x / 5.x. No add-ons needed.
"""
import argparse
import sys

import bmesh
import bpy

BUDGETS = {"hero_bike": 25000, "rider": 20000, "traffic_car": 5000, "police_car": 8000,
           "helicopter": 8000, "pedestrian": 3000, "prop": 1500}


def parse_args():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    ap = argparse.ArgumentParser(prog="blender_lod.py")
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--category", choices=sorted(BUDGETS))
    ap.add_argument("--tris", type=int, help="LOD0 triangle budget (overrides --category)")
    ap.add_argument("--lods", default="0.5,0.2", help="ratios of LOD0 for LOD1, LOD2, ... ('' = none)")
    ap.add_argument("--no-merge", action="store_true", help="do not merge vertices by distance")
    ap.add_argument("--merge-distance", type=float, default=0.0001)
    a = ap.parse_args(argv)
    if a.tris is None:
        if not a.category:
            ap.error("give --category or --tris")
        a.tris = BUDGETS[a.category]
    a.lod_ratios = [float(x) for x in a.lods.split(",") if x.strip()]
    return a


def import_model(path: str) -> None:
    low = path.lower()
    if low.endswith((".glb", ".gltf")):
        bpy.ops.import_scene.gltf(filepath=path)
    elif low.endswith(".fbx"):
        bpy.ops.import_scene.fbx(filepath=path)
    elif low.endswith(".obj"):
        bpy.ops.wm.obj_import(filepath=path)
    else:
        raise SystemExit(f"unsupported input format: {path}")


def tri_count(obj) -> int:
    obj.data.calc_loop_triangles()
    return len(obj.data.loop_triangles)


def clean(obj, merge: bool, dist: float) -> None:
    bpy.context.view_layer.objects.active = obj
    for mod in list(obj.modifiers):
        if mod.type != "ARMATURE":
            try:
                bpy.ops.object.modifier_apply(modifier=mod.name)
            except RuntimeError:
                obj.modifiers.remove(mod)
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    if merge:
        bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=dist)
    bmesh.ops.triangulate(bm, faces=bm.faces)
    bm.to_mesh(obj.data)
    bm.free()
    obj.data.update()


def decimate(obj, ratio: float) -> None:
    if ratio >= 0.999 or tri_count(obj) < 8:
        return
    bpy.context.view_layer.objects.active = obj
    mod = obj.modifiers.new("lod_decimate", "DECIMATE")
    mod.decimate_type = "COLLAPSE"
    mod.ratio = max(0.01, ratio)
    mod.use_collapse_triangulate = True
    # Put the modifier in front of an armature so skinning survives.
    while obj.modifiers[0] != mod:
        bpy.ops.object.modifier_move_up(modifier=mod.name)
    bpy.ops.object.modifier_apply(modifier=mod.name)


def main() -> None:
    a = parse_args()
    bpy.ops.wm.read_factory_settings(use_empty=True)
    import_model(a.src)
    meshes = [o for o in bpy.context.scene.objects if o.type == "MESH"]
    if not meshes:
        raise SystemExit("no mesh objects in the file")
    for o in meshes:
        clean(o, not a.no_merge, a.merge_distance)
    before = sum(tri_count(o) for o in meshes)
    if before > a.tris:
        ratio = a.tris / before
        for o in meshes:
            decimate(o, ratio)
    lod0 = sum(tri_count(o) for o in meshes)
    report = [("LOD0", lod0)]
    for level, ratio in enumerate(a.lod_ratios, start=1):
        total = 0
        for o in meshes:
            copy = o.copy()
            copy.data = o.data.copy()
            copy.name = f"{o.name}_LOD{level}"
            copy.data.name = f"{o.data.name}_LOD{level}"
            for coll in o.users_collection:
                coll.objects.link(copy)
            decimate(copy, ratio)
            total += tri_count(copy)
        report.append((f"LOD{level}", total))
    if a.lod_ratios:
        for o in meshes:
            o.name = f"{o.name}_LOD0"
    bpy.ops.export_scene.gltf(filepath=a.dst, export_format="GLB", export_apply=False,
                              export_yup=True, export_animations=True)
    print(f"blender_lod: {a.src}: {before} tris in, budget {a.tris}")
    for name, n in report:
        print(f"blender_lod:   {name}: {n} tris")
    print(f"blender_lod: wrote {a.dst}")
    if lod0 > a.tris * 1.02:
        print("blender_lod: WARNING: still over budget (decimation hit a floor); reduce by hand")
        sys.exit(3)


main()

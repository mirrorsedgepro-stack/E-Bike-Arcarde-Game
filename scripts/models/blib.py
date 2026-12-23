"""Shared Blender helpers for the user-model pipeline (Blender 4.2+ / 5.x).

Imported by the bl_*.py scripts in this directory via sys.path; never run
directly. Everything here is deterministic: no random seeds, fixed iteration
orders (objects sorted by name) so re-runs give the same output.
"""
import math
import os
import sys

import bmesh
import bpy
from mathutils import Matrix, Vector
from mathutils.bvhtree import BVHTree


def script_args():
    return sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []


def reset():
    bpy.ops.wm.read_factory_settings(use_empty=True)
    sc = bpy.context.scene
    sc.unit_settings.system = "METRIC"
    return sc


def import_model(path):
    before = set(bpy.data.objects)
    low = path.lower()
    if low.endswith((".glb", ".gltf")):
        bpy.ops.import_scene.gltf(filepath=path)
    elif low.endswith(".obj"):
        # Keep the file's axes: the scripts decide orientation explicitly.
        bpy.ops.wm.obj_import(filepath=path, forward_axis="NEGATIVE_Z", up_axis="Y")
    elif low.endswith(".fbx"):
        bpy.ops.import_scene.fbx(filepath=path)
    else:
        raise SystemExit(f"unsupported input: {path}")
    return sorted((o for o in bpy.data.objects if o not in before), key=lambda o: o.name)


def meshes(objs=None):
    objs = bpy.context.scene.objects if objs is None else objs
    return sorted((o for o in objs if o.type == "MESH"), key=lambda o: o.name)


def tri_count(obj):
    return sum(len(p.vertices) - 2 for p in obj.data.polygons)


def total_tris(objs):
    return sum(tri_count(o) for o in objs)


def deselect_all():
    bpy.context.view_layer.update()
    for o in bpy.context.view_layer.objects:
        if o is not None:
            o.select_set(False)


def set_active(obj, select_only=True):
    if select_only:
        deselect_all()
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj


def clear_animation():
    """Drop all animation so objects stay at their rest (frame 0) pose."""
    bpy.context.scene.frame_set(0)
    for o in bpy.data.objects:
        if o.animation_data:
            o.animation_data_clear()
    for a in list(bpy.data.actions):
        bpy.data.actions.remove(a)


def apply_world(objs):
    """Bake world transforms into mesh data and unparent (keeps world shape)."""
    bpy.context.view_layer.update()
    mats = {o: o.matrix_world.copy() for o in objs}
    for o in objs:
        mw = mats[o]
        if o.data.users > 1:
            o.data = o.data.copy()
        o.parent = None
        o.data.transform(mw)
        if mw.determinant() < 0:
            o.data.flip_normals()
        o.matrix_world = Matrix.Identity(4)
    bpy.context.view_layer.update()


def join(objs, name):
    objs = [o for o in objs if o.type == "MESH"]
    if not objs:
        return None
    if len(objs) > 1:
        deselect_all()
        for o in objs:
            o.select_set(True)
        bpy.context.view_layer.objects.active = objs[0]
        bpy.ops.object.join()
    res = objs[0]
    res.name = name
    res.data.name = name
    return res


def duplicate(obj, name):
    c = obj.copy()
    c.data = obj.data.copy()
    c.name = name
    c.data.name = name
    bpy.context.scene.collection.objects.link(c)
    return c


def new_object(name, verts, faces, uvs=None):
    me = bpy.data.meshes.new(name)
    me.from_pydata(verts, [], faces)
    me.update()
    if uvs is not None:
        layer = me.uv_layers.new(name="UVMap")
        for li, uv in enumerate(uvs):
            layer.data[li].uv = uv
    ob = bpy.data.objects.new(name, me)
    bpy.context.scene.collection.objects.link(ob)
    return ob


def remove(objs):
    for o in list(objs):
        me = o.data if o.type == "MESH" else None
        bpy.data.objects.remove(o, do_unlink=True)
        if me is not None and me.users == 0:
            bpy.data.meshes.remove(me)


def apply_modifier(obj, mod):
    set_active(obj)
    bpy.ops.object.modifier_apply(modifier=mod.name)


def triangulate(obj):
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bmesh.ops.triangulate(bm, faces=bm.faces)
    bm.to_mesh(obj.data)
    bm.free()


def weld(obj, dist=0.0002):
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bmesh.ops.remove_doubles(bm, verts=bm.verts, dist=dist)
    bm.to_mesh(obj.data)
    bm.free()


def decimate_to(obj, target_tris):
    """Collapse-decimate to about target_tris (no-op when already below)."""
    n = tri_count(obj)
    if n <= target_tris or n < 8:
        return n
    mod = obj.modifiers.new("dec", "DECIMATE")
    mod.decimate_type = "COLLAPSE"
    mod.ratio = max(0.0005, target_tris / n)
    mod.use_collapse_triangulate = True
    apply_modifier(obj, mod)
    return tri_count(obj)


def decimate_planar(obj, angle_deg=1.0):
    mod = obj.modifiers.new("planar", "DECIMATE")
    mod.decimate_type = "DISSOLVE"
    mod.angle_limit = math.radians(angle_deg)
    mod.delimit = {"MATERIAL", "UV"}
    apply_modifier(obj, mod)
    triangulate(obj)
    return tri_count(obj)


def voxel_remesh(obj, voxel):
    mod = obj.modifiers.new("vox", "REMESH")
    mod.mode = "VOXEL"
    mod.voxel_size = voxel
    mod.adaptivity = 0.0
    mod.use_smooth_shade = True
    apply_modifier(obj, mod)


def shade_smooth(obj, smooth=True):
    obj.data.polygons.foreach_set("use_smooth", [smooth] * len(obj.data.polygons))
    obj.data.update()


def bounds(objs):
    import numpy as np
    lo = np.full(3, 1e18)
    hi = np.full(3, -1e18)
    for o in objs:
        n = len(o.data.vertices)
        if n == 0:
            continue
        co = np.empty(n * 3, dtype=np.float32)
        o.data.vertices.foreach_get("co", co)
        co = co.reshape(-1, 3)
        m = np.array(o.matrix_world)
        w = co @ m[:3, :3].T + m[:3, 3]
        lo = np.minimum(lo, w.min(0))
        hi = np.maximum(hi, w.max(0))
    return Vector(lo.tolist()), Vector(hi.tolist())


def bvh_of(obj):
    dg = bpy.context.evaluated_depsgraph_get()
    return BVHTree.FromObject(obj, dg)


def sphere_dirs(n):
    """n roughly uniform unit vectors (Fibonacci sphere), deterministic."""
    out = []
    ga = math.pi * (3.0 - math.sqrt(5.0))
    for i in range(n):
        z = 1.0 - 2.0 * (i + 0.5) / n
        r = math.sqrt(max(0.0, 1.0 - z * z))
        out.append(Vector((math.cos(ga * i) * r, math.sin(ga * i) * r, z)))
    return out


def cull_hidden_faces(obj, n_dirs=24, min_hits=1, eps=0.004):
    """Delete faces that cannot see the outside in any of n_dirs directions."""
    bvh = bvh_of(obj)
    dirs = sphere_dirs(n_dirs)
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    bm.faces.ensure_lookup_table()
    dead = []
    for f in bm.faces:
        c = f.calc_center_median()
        n = f.normal
        seen = 0
        for d in dirs:
            if d.dot(n) <= 0.05:
                continue
            if bvh.ray_cast(c + n * eps, d)[0] is None:
                seen += 1
                if seen >= min_hits:
                    break
        if seen < min_hits:
            dead.append(f)
    removed = len(dead)
    bmesh.ops.delete(bm, geom=dead, context="FACES")
    bm.to_mesh(obj.data)
    bm.free()
    return removed


def keep_big_islands(obj, min_faces):
    """Remove loose islands smaller than min_faces faces."""
    bm = bmesh.new()
    bm.from_mesh(obj.data)
    seen = set()
    dead = []
    for f0 in bm.faces:
        if f0.index in seen:
            continue
        stack = [f0]
        seen.add(f0.index)
        isl = []
        while stack:
            f = stack.pop()
            isl.append(f)
            for e in f.edges:
                for g in e.link_faces:
                    if g.index not in seen:
                        seen.add(g.index)
                        stack.append(g)
        if len(isl) < min_faces:
            dead.extend(isl)
    bmesh.ops.delete(bm, geom=dead, context="FACES")
    bm.to_mesh(obj.data)
    bm.free()
    return len(dead)


# ---------------------------------------------------------------- materials --

def principled_values(mat):
    """(rgb, alpha, metallic, roughness, emission_rgb, emission_strength, base_image)."""
    rgb, alpha, metal, rough = (0.8, 0.8, 0.8), 1.0, 0.0, 0.5
    emis, estr, img = (0.0, 0.0, 0.0), 0.0, None
    if mat is None:
        return rgb, alpha, metal, rough, emis, estr, img
    bsdf = None
    if mat.node_tree:
        for n in mat.node_tree.nodes:
            if n.type == "BSDF_PRINCIPLED":
                bsdf = n
                break
    if bsdf is None:
        c = mat.diffuse_color
        return tuple(c[:3]), c[3], mat.metallic, mat.roughness, emis, estr, img
    bc = bsdf.inputs["Base Color"]
    rgb = tuple(bc.default_value[:3])
    if bc.is_linked:
        rgb = (1.0, 1.0, 1.0)
        todo = [bc.links[0].from_node]
        hops = 0
        while todo and hops < 12:
            hops += 1
            node = todo.pop()
            if node.type == "TEX_IMAGE":
                img = node.image
                break
            for inp in node.inputs:
                if inp.is_linked:
                    todo.append(inp.links[0].from_node)
                elif inp.type == "RGBA" and node.type in ("MIX", "MIX_RGB"):
                    v = tuple(inp.default_value[:3])
                    if v != (0.5, 0.5, 0.5):
                        rgb = v
    alpha = bsdf.inputs["Alpha"].default_value
    metal = bsdf.inputs["Metallic"].default_value
    rough = bsdf.inputs["Roughness"].default_value
    if "Emission Color" in bsdf.inputs:
        emis = tuple(bsdf.inputs["Emission Color"].default_value[:3])
        estr = bsdf.inputs["Emission Strength"].default_value
    return rgb, alpha, metal, rough, emis, estr, img


def node_image(mat, socket):
    """Image feeding a Principled socket (searching upstream), or None."""
    if mat is None or not mat.node_tree:
        return None
    bsdf = next((n for n in mat.node_tree.nodes if n.type == "BSDF_PRINCIPLED"), None)
    if bsdf is None or socket not in bsdf.inputs or not bsdf.inputs[socket].is_linked:
        return None
    todo = [bsdf.inputs[socket].links[0].from_node]
    hops = 0
    while todo and hops < 16:
        hops += 1
        node = todo.pop()
        if node.type == "TEX_IMAGE":
            return node.image
        for inp in node.inputs:
            if inp.is_linked:
                todo.append(inp.links[0].from_node)
    return None


def emission_material(name, color=None, image=None):
    """Unlit material: constant colour or an image (optionally x colour)."""
    mat = bpy.data.materials.new(name)
    mat.use_nodes = True
    nt = mat.node_tree
    nt.nodes.clear()
    out = nt.nodes.new("ShaderNodeOutputMaterial")
    em = nt.nodes.new("ShaderNodeEmission")
    nt.links.new(em.outputs[0], out.inputs[0])
    if image is not None:
        tex = nt.nodes.new("ShaderNodeTexImage")
        tex.image = image
        if color is not None and tuple(color[:3]) != (1.0, 1.0, 1.0):
            mix = nt.nodes.new("ShaderNodeMix")
            mix.data_type = "RGBA"
            mix.blend_type = "MULTIPLY"
            mix.inputs[0].default_value = 1.0
            nt.links.new(tex.outputs[0], mix.inputs[6])
            mix.inputs[7].default_value = (*color[:3], 1.0)
            nt.links.new(mix.outputs[2], em.inputs[0])
        else:
            nt.links.new(tex.outputs[0], em.inputs[0])
    else:
        em.inputs[0].default_value = (*color[:3], 1.0)
    return mat


def pbr_material(name, albedo=None, orm=None, normal=None, emission=None, color=(1, 1, 1, 1),
                 rough=0.5, metal=0.0, emission_color=None, emission_strength=1.0, alpha_blend=False):
    """glTF-exportable Principled material. `orm` (AO=R, rough=G, metal=B) is
    wired so the exporter writes it as occlusion+metallicRoughness."""
    mat = bpy.data.materials.new(name)
    mat.use_nodes = True
    nt = mat.node_tree
    bsdf = next(n for n in nt.nodes if n.type == "BSDF_PRINCIPLED")
    bsdf.inputs["Base Color"].default_value = tuple(color)
    bsdf.inputs["Alpha"].default_value = color[3]
    bsdf.inputs["Roughness"].default_value = rough
    bsdf.inputs["Metallic"].default_value = metal
    if albedo is not None:
        t = nt.nodes.new("ShaderNodeTexImage")
        t.image = albedo
        nt.links.new(t.outputs["Color"], bsdf.inputs["Base Color"])
        if alpha_blend:
            nt.links.new(t.outputs["Alpha"], bsdf.inputs["Alpha"])
    if orm is not None:
        t = nt.nodes.new("ShaderNodeTexImage")
        t.image = orm
        orm.colorspace_settings.name = "Non-Color"
        sep = nt.nodes.new("ShaderNodeSeparateColor")
        nt.links.new(t.outputs["Color"], sep.inputs[0])
        nt.links.new(sep.outputs[1], bsdf.inputs["Roughness"])
        nt.links.new(sep.outputs[2], bsdf.inputs["Metallic"])
        grp = bpy.data.node_groups.get("glTF Material Output")
        if grp is None:
            grp = bpy.data.node_groups.new("glTF Material Output", "ShaderNodeTree")
            grp.interface.new_socket("Occlusion", in_out="INPUT", socket_type="NodeSocketFloat")
        gn = nt.nodes.new("ShaderNodeGroup")
        gn.node_tree = grp
        nt.links.new(sep.outputs[0], gn.inputs[0])
    if normal is not None:
        t = nt.nodes.new("ShaderNodeTexImage")
        t.image = normal
        normal.colorspace_settings.name = "Non-Color"
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nt.links.new(t.outputs["Color"], nm.inputs["Color"])
        nt.links.new(nm.outputs[0], bsdf.inputs["Normal"])
    if emission is not None:
        t = nt.nodes.new("ShaderNodeTexImage")
        t.image = emission
        nt.links.new(t.outputs["Color"], bsdf.inputs["Emission Color"])
        bsdf.inputs["Emission Strength"].default_value = emission_strength
    elif emission_color is not None:
        bsdf.inputs["Emission Color"].default_value = (*emission_color[:3], 1.0)
        bsdf.inputs["Emission Strength"].default_value = emission_strength
    if alpha_blend and hasattr(mat, "surface_render_method"):
        mat.surface_render_method = "BLENDED"
    return mat


# --------------------------------------------------------------------- bake --

def setup_cycles(samples=1):
    sc = bpy.context.scene
    sc.render.engine = "CYCLES"
    sc.cycles.device = "CPU"
    sc.cycles.samples = samples
    sc.cycles.use_denoising = False
    return sc


def _bake_target(low, image):
    for mat in low.data.materials:
        nt = mat.node_tree
        node = nt.nodes.get("__bake_target") or nt.nodes.new("ShaderNodeTexImage")
        node.name = "__bake_target"
        node.image = image
        for n in nt.nodes:
            n.select = False
        node.select = True
        nt.nodes.active = node


def bake_emit(low, highs, image, extrusion=0.03, max_ray=0.0, margin=8, clear=True):
    """Bake the EMIT pass of `highs` onto the active UV map of `low` into
    `image` (selected-to-active)."""
    setup_cycles(1)
    _bake_target(low, image)
    deselect_all()
    for h in highs:
        h.hide_render = False
        h.select_set(True)
    low.select_set(True)
    bpy.context.view_layer.objects.active = low
    bpy.ops.object.bake(type="EMIT", use_selected_to_active=True, cage_extrusion=extrusion,
                        max_ray_distance=max_ray, margin=margin, use_clear=clear)


def bake_ao(low, image, samples=24, margin=8):
    setup_cycles(samples)
    _bake_target(low, image)
    set_active(low)
    bpy.ops.object.bake(type="AO", use_selected_to_active=False, margin=margin, use_clear=True)


def new_image(name, size, color=(0, 0, 0, 1), non_color=False, alpha=False):
    img = bpy.data.images.new(name, size, size, alpha=alpha)
    img.generated_color = color
    if non_color:
        img.colorspace_settings.name = "Non-Color"
    return img


def save_image(img, path, fmt="PNG"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    img.filepath_raw = path
    img.file_format = fmt
    img.save()


def smart_uv(obj, angle=66.0, margin=0.01):
    set_active(obj)
    if not obj.data.uv_layers:
        obj.data.uv_layers.new(name="UVMap")
    bpy.ops.object.mode_set(mode="EDIT")
    bpy.ops.mesh.select_all(action="SELECT")
    bpy.ops.uv.smart_project(angle_limit=math.radians(angle), island_margin=margin, area_weight=0.0,
                             correct_aspect=True, scale_to_bounds=False)
    bpy.ops.object.mode_set(mode="OBJECT")


# ------------------------------------------------------------------- render --

def render_views(objs, out_prefix, views=("side", "front", "top", "quarter"), res=(960, 600),
                 color_type="TEXTURE", forward="-Y", center=None, radius=None):
    """Workbench orthographic previews of `objs` (other meshes hidden).
    Blender axes: +Z up, the model's nose toward `forward`."""
    sc = bpy.context.scene
    sc.render.engine = "BLENDER_WORKBENCH"
    sh = sc.display.shading
    sh.light = "STUDIO"
    sh.color_type = color_type
    sh.show_shadows = False
    sh.show_cavity = True
    sc.render.resolution_x, sc.render.resolution_y = res
    sc.render.resolution_percentage = 100
    sc.render.film_transparent = False
    sc.view_settings.view_transform = "Standard"
    if sc.world is None:
        sc.world = bpy.data.worlds.new("w")
    sc.world.color = (0.55, 0.58, 0.62)
    hidden = []
    keep = set(objs)
    for o in sc.objects:
        if o.type == "MESH" and o not in keep and not o.hide_render:
            o.hide_render = True
            hidden.append(o)
    for o in objs:
        o.hide_render = False
    lo, hi = bounds(objs)
    c = (lo + hi) * 0.5 if center is None else Vector(center)
    size = hi - lo
    r = max(size.length * 0.5, 0.01) if radius is None else radius
    cam = bpy.data.cameras.new("pv")
    co = bpy.data.objects.new("pv", cam)
    sc.collection.objects.link(co)
    sc.camera = co
    fwd = {"-Y": Vector((0, -1, 0)), "+Y": Vector((0, 1, 0)), "-X": Vector((-1, 0, 0)), "+X": Vector((1, 0, 0))}[forward]
    upv = Vector((0, 0, 1))
    right = fwd.cross(upv)
    dirs = {"side": -right, "side_r": right, "front": fwd, "rear": -fwd, "top": upv,
            "quarter": (fwd * 0.8 - right * 0.9 + upv * 0.55).normalized(),
            "quarter_rear": (-fwd * 0.8 + right * 0.9 + upv * 0.55).normalized(),
            "under": (-upv * 0.9 - right * 0.4).normalized()}
    aspect = res[0] / res[1]
    paths = []
    for v in views:
        d = dirs[v].normalized()
        co.location = c + d * (r * 3.0 + 1.0)
        co.rotation_euler = (-d).to_track_quat("-Z", "Y").to_euler()
        cam.type = "ORTHO"
        if radius is not None or v.startswith(("quarter", "under")):
            cam.ortho_scale = 2.0 * r * 1.05
        elif v == "top":
            cam.ortho_scale = max(size.x, size.y * aspect) * 1.06
        else:
            horiz = size.x if abs(d.y) > abs(d.x) else size.y
            cam.ortho_scale = max(horiz, size.z * aspect) * 1.06
        cam.clip_start = 0.01
        cam.clip_end = r * 10 + 100
        sc.render.filepath = f"{out_prefix}_{v}.png"
        bpy.ops.render.render(write_still=True)
        paths.append(sc.render.filepath)
    bpy.data.objects.remove(co)
    for o in hidden:
        o.hide_render = False
    return paths


def export_glb(path, objs, yup=True, apply=True, tangents=False):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    deselect_all()
    for o in objs:
        o.hide_set(False)
        o.select_set(True)
    bpy.ops.export_scene.gltf(filepath=path, export_format="GLB", use_selection=True, export_yup=yup,
                              export_apply=apply, export_animations=False, export_tangents=tangents,
                              export_extras=True, export_cameras=False, export_lights=False)
    return os.path.getsize(path)

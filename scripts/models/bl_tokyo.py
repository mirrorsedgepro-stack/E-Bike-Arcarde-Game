"""Tokyo scene -> game-ready visuals (Blender batch script).

    blender --background --python scripts/models/bl_tokyo.py -- \
        <scene.glb> <out_dir> [--chunks 3x3] [--tree-ratio 0.3] [--prop-tree-tris 800] [--previews]

Needs <out_dir>/tokyo_map.json (written by tokyo_collision.py: road module rectangles).

Output (in <out_dir>):
    tokyo_visual.glb   the ORIGINAL scene only, merged into `chunk_<ix>_<iz>` + `ground`
                       (fewest draw calls; map "tokyo_centre")
    tokyo_parts.glb    the same scene taken apart for the extended map, every piece once:
                         bld_NNN        one building (facade + rooftop plant + its signs),
                                        origin = footprint centre on the ground
                         prop_tree_N    low-poly street trees for the new blocks
                         centre_ground  the original roads/footpaths/markings (in place)
                         centre_misc_*  original viaduct, shelters, railings, poles, trees (in place)
                         mod_*          road-marking modules sliced from the original streets
                         mat_*          1 m quads that only carry the paving/asphalt materials
    tokyo_parts.json   per-building footprint/height/tris/colour/original position, module
                       sizes, paving UV densities, palette, before/after numbers
    previews/*.png     Workbench renders (with --previews)

Shared processing:
  * junk removed (a stray photogrammetry chunk 4 m under the street);
  * street surface moved to y = 0 (source road top is at y = 1.392);
  * every flat-colour material (27 of 41: glass, aluminium, neon ...) collapsed into ONE
    palette material (64x64 albedo/ORM/emission, faces get the UV of their cell centre);
  * tree canopies decimated (260k triangles of leaf blobs in the source);
  * coplanar faces limited-dissolved after welding (lossless for flat architecture).
Axes: glTF +Y up; the scene's own XZ layout is kept (origin at the main crossing).
"""
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bmesh  # noqa: E402
import bpy  # noqa: E402
import numpy as np  # noqa: E402
from mathutils import Matrix, Vector  # noqa: E402

import blib  # noqa: E402

ROAD_Y = 1.392
JUNK_PREFIXES = ("lod4_room0", "chunk000_group", "chunk001_group")
GROUND_PREFIXES = ("Approach_lanes", "Diagonal_", "Kerb_", "East_Avenue", "Plaza")
INFRA_PREFIXES = ("Double_track", "Station_shelters", "Canopy", "Signal_poles", "Pedestrian_railings")
TREE_PREFIXES = ("Elm", "Street_tree")
ATTACH_PREFIXES = ("Sign_", "Lightbox_", "Roof_")
CARRIER_MATERIALS = ("Asphalt", "Large Floor Tiles", "Interlocking Paver Blocks", "Terracotta Hexagon Tiles",
                     "Pavement Tiles", "Pavement", "Concrete Sidewalk Pavement")
CELL_PX = 8
GRID = 8


def top_name(o):
    while o.parent is not None:
        o = o.parent
    return o.name


def category(top):
    if top.startswith(GROUND_PREFIXES):
        return "ground"
    if top.startswith(INFRA_PREFIXES):
        return "infra"
    if top.startswith(TREE_PREFIXES):
        return "tree"
    if top.startswith(ATTACH_PREFIXES) or "rooftop_plant" in top:
        return "attach"
    return "building"


def remap_palette(ob, cell_uv, pal, flat_rgb):
    """Point flat-colour faces at their palette cell; returns {rgb: faces}."""
    me = ob.data
    slots = [m.name if m else "" for m in me.materials]
    npoly = len(me.polygons)
    if npoly == 0:
        return {}
    mi = np.empty(npoly, np.int32)
    me.polygons.foreach_get("material_index", mi)
    ltot = np.empty(npoly, np.int32)
    me.polygons.foreach_get("loop_total", ltot)
    if not me.uv_layers:
        me.uv_layers.new(name="UVMap")
    uvl = me.uv_layers[0]
    uv = np.empty(len(me.loops) * 2, np.float32)
    uvl.data.foreach_get("uv", uv)
    uv = uv.reshape(-1, 2)
    loop_mi = np.repeat(mi, ltot)
    new_slots = ["TokyoPalette"] + sorted({n for n in slots if n not in cell_uv})
    remap = np.zeros(max(len(slots), 1), np.int32)
    colours = {}
    for si, n in enumerate(slots):
        cnt = int((mi == si).sum())
        if n in cell_uv:
            uv[loop_mi == si] = cell_uv[n]
            remap[si] = 0
            colours[flat_rgb[n]] = colours.get(flat_rgb[n], 0) + cnt
        else:
            remap[si] = new_slots.index(n)
            colours[(0.45, 0.45, 0.45)] = colours.get((0.45, 0.45, 0.45), 0) + cnt
    uvl.data.foreach_set("uv", uv.reshape(-1))
    me.materials.clear()               # (resets every polygon to slot 0)
    for n in new_slots:
        me.materials.append(pal if n == "TokyoPalette" else bpy.data.materials[n])
    me.polygons.foreach_set("material_index", remap[mi])
    me.update()
    return colours


def drop_unused_slots(ob):
    me = ob.data
    npoly = len(me.polygons)
    mi = np.empty(npoly, np.int32)
    me.polygons.foreach_get("material_index", mi)
    used = sorted(set(mi.tolist()))
    if len(used) == len(me.materials):
        return [m.name for m in me.materials]
    mats = [me.materials[i] for i in used]
    lut = np.zeros(len(me.materials), np.int32)
    for new, old in enumerate(used):
        lut[old] = new
    me.materials.clear()
    for m in mats:
        me.materials.append(m)
    me.polygons.foreach_set("material_index", lut[mi])
    me.update()
    return [m.name for m in mats]


def clean(ob):
    blib.weld(ob, 0.0005)          # dissolve needs shared edges
    blib.decimate_planar(ob, 0.5)
    return drop_unused_slots(ob)


def clip_to_rect(ob, x0, x1, y0, y1):
    """Keep only what lies inside the Blender-XY rectangle."""
    bm = bmesh.new()
    bm.from_mesh(ob.data)
    for co, no in (((x0, 0, 0), (-1, 0, 0)), ((x1, 0, 0), (1, 0, 0)), ((0, y0, 0), (0, -1, 0)), ((0, y1, 0), (0, 1, 0))):
        geom = bm.verts[:] + bm.edges[:] + bm.faces[:]
        bmesh.ops.bisect_plane(bm, geom=geom, plane_co=co, plane_no=no, clear_outer=True, clear_inner=False, dist=1e-5)
    bm.to_mesh(ob.data)
    bm.free()


def delete_material_faces(ob, names):
    me = ob.data
    idx = {i for i, m in enumerate(me.materials) if m and m.name in names}
    if not idx:
        return
    bm = bmesh.new()
    bm.from_mesh(me)
    dead = [f for f in bm.faces if f.material_index in idx]
    bmesh.ops.delete(bm, geom=dead, context="FACES")
    bm.to_mesh(me)
    bm.free()


def uv_density(ob, mat_name):
    me = ob.data
    slot = next((i for i, m in enumerate(me.materials) if m and m.name == mat_name), None)
    if slot is None or not me.uv_layers:
        return None
    uvl = me.uv_layers[0].data
    best = None
    for p in me.polygons:
        if p.material_index != slot or p.normal.z < 0.9 or p.area < 0.5:
            continue
        ls = list(p.loop_indices)
        for a, b in zip(ls, ls[1:]):
            d3 = (me.vertices[me.loops[a].vertex_index].co - me.vertices[me.loops[b].vertex_index].co).length
            d2 = (uvl[a].uv - uvl[b].uv).length
            if d3 > 0.5 and d2 > 1e-6:
                best = d2 / d3
                break
        if best:
            break
    return best


def main():
    a = blib.script_args()
    src, out_dir = a[0], a[1]
    nx, nz = 3, 3
    tree_ratio = 0.3
    prop_tree_tris = 800
    if "--chunks" in a:
        nx, nz = (int(v) for v in a[a.index("--chunks") + 1].split("x"))
    if "--tree-ratio" in a:
        tree_ratio = float(a[a.index("--tree-ratio") + 1])
    if "--prop-tree-tris" in a:
        prop_tree_tris = int(a[a.index("--prop-tree-tris") + 1])
    with open(os.path.join(out_dir, "tokyo_map.json")) as f:
        map_doc = json.load(f)
    t0 = time.time()
    blib.reset()
    blib.import_model(src)
    ms = blib.meshes()
    tops = {o: top_name(o) for o in ms}
    junk = [o for o in ms if tops[o].startswith(JUNK_PREFIXES) or o.name.startswith(JUNK_PREFIXES)]
    stats = {"source": os.path.basename(src), "source_tris": blib.total_tris(ms), "source_meshes": len(ms),
             "source_top_level_groups": len(set(tops.values())),
             "source_materials": len({m.name for o in ms for m in o.data.materials if m}),
             "junk_removed": [o.name for o in junk], "junk_tris": blib.total_tris(junk)}
    blib.remove(junk)
    ms = [o for o in ms if o not in junk]
    blib.apply_world(ms)
    shift = Matrix.Translation((0.0, 0.0, -ROAD_Y))    # Blender is Z-up: glTF y -> Blender z
    for o in ms:
        o.data.transform(shift)

    # ---- tree canopies
    tree_before = tree_after = 0
    for o in ms:
        names = [m.name for m in o.data.materials if m]
        if names and all(n.startswith("Elm ") for n in names):
            n0 = blib.tri_count(o)
            tree_before += n0
            tree_after += blib.decimate_to(o, int(n0 * tree_ratio))
    stats["tree_canopy_tris"] = [tree_before, tree_after]

    # ---- palette for flat materials
    flat = {}
    for mat in sorted(bpy.data.materials, key=lambda m: m.name):
        if mat.users == 0:
            continue
        rgb, alpha, metal, rough, emis, estr, img = blib.principled_values(mat)
        if img is None:
            flat[mat.name] = (rgb, metal, rough, tuple(c * estr for c in emis))
    if len(flat) > GRID * GRID:
        raise SystemExit("too many flat materials for the palette")
    size = GRID * CELL_PX
    alb = np.zeros((size, size, 4), np.float32)
    orm = np.zeros((size, size, 4), np.float32)
    emi = np.zeros((size, size, 4), np.float32)
    alb[..., 3] = orm[..., 3] = emi[..., 3] = 1.0
    orm[..., 0] = 1.0
    cell_uv, flat_rgb, palette_doc = {}, {}, {}
    for i, (name, (rgb, metal, rough, em)) in enumerate(flat.items()):
        cx, cy = i % GRID, i // GRID
        sl = (slice(cy * CELL_PX, (cy + 1) * CELL_PX), slice(cx * CELL_PX, (cx + 1) * CELL_PX))
        alb[sl + (slice(0, 3),)] = rgb
        orm[sl + (1,)] = rough
        orm[sl + (2,)] = metal
        emi[sl + (slice(0, 3),)] = em
        cell_uv[name] = ((cx + 0.5) / GRID, (cy + 0.5) / GRID)
        flat_rgb[name] = tuple(round(c, 4) for c in rgb)
        palette_doc[name] = {"cell": [cx, cy], "rgb": [round(c, 4) for c in rgb], "metal": round(metal, 3),
                             "rough": round(rough, 3), "emission": [round(c, 4) for c in em]}
    images = {}
    for key, arr, nc in (("albedo", alb, False), ("orm", orm, True), ("emission", emi, False)):
        img = blib.new_image(f"tokyo_palette_{key}", size, non_color=nc)
        img.pixels.foreach_set(arr.reshape(-1))
        img.pack()
        images[key] = img
    pal = blib.pbr_material("TokyoPalette", albedo=images["albedo"], orm=images["orm"], emission=images["emission"],
                            emission_strength=1.0)
    for n in pal.node_tree.nodes:
        if n.type == "TEX_IMAGE":
            n.interpolation = "Closest"
    stats["palette_materials"] = palette_doc
    colours = {o: remap_palette(o, cell_uv, pal, flat_rgb) for o in ms}

    # ---- classify + cluster buildings
    cats = {o: category(tops[o]) for o in ms}
    by_top = {}
    for o in ms:
        by_top.setdefault(tops[o], []).append(o)
    top_bounds = {t: blib.bounds(objs) for t, objs in by_top.items()}
    bases = sorted(t for t in by_top if category(t) == "building")
    attach = {t: [] for t in bases}
    orphans = []
    for t in sorted(by_top):
        if category(t) != "attach":
            continue
        lo, hi = top_bounds[t]
        c = (lo + hi) * 0.5
        best, best_key = None, None
        for b in bases:
            blo, bhi = top_bounds[b]
            inside = blo.x - 1.0 <= c.x <= bhi.x + 1.0 and blo.y - 1.0 <= c.y <= bhi.y + 1.0
            dist = ((blo + bhi) * 0.5 - c).to_2d().length
            key = (0 if inside else 1, (bhi.x - blo.x) * (bhi.y - blo.y) if inside else dist)
            if best_key is None or key < best_key:
                best, best_key = b, key
        if best is not None and (best_key[0] == 0 or best_key[1] < 25.0):
            attach[best].append(t)
        else:
            orphans.append(t)
    stats["segmentation"] = {"buildings": len(bases), "attachments": sum(len(v) for v in attach.values()),
                             "attachments_unassigned": orphans}

    # ---- (a) the original scene merged into chunks -> tokyo_visual.glb
    lo, hi = blib.bounds(ms)
    groups = {}
    for o in ms:
        if cats[o] == "ground":
            key = "ground"
        else:
            olo, ohi = blib.bounds([o])
            c = (olo + ohi) * 0.5
            ix = min(nx - 1, max(0, int((c.x - lo.x) / (hi.x - lo.x) * nx)))
            iz = min(nz - 1, max(0, int((c.y - lo.y) / (hi.y - lo.y) * nz)))
            key = f"chunk_{ix}_{nz - 1 - iz}"      # Blender +y = glTF -z
        groups.setdefault(key, []).append(o)
    chunks, chunk_stats = [], {}
    for key in sorted(groups):
        objs = sorted(groups[key], key=lambda o: o.name)
        before = blib.total_tris(objs)
        ob = blib.join([blib.duplicate(o, "tmp") for o in objs], key)
        used = clean(ob)
        chunk_stats[key] = {"tris_before_dissolve": before, "tris": blib.tri_count(ob), "surfaces": len(used),
                            "materials": used, "objects_merged": len(objs)}
        chunks.append(ob)
        print(f"tokyo: {key}: {len(objs)} objs, {before} -> {chunk_stats[key]['tris']} tris, {len(used)} surfaces", flush=True)
    os.makedirs(out_dir, exist_ok=True)
    vstats = {"chunks": chunk_stats, "tris": sum(c["tris"] for c in chunk_stats.values()),
              "draw_calls_all_visible": sum(c["surfaces"] for c in chunk_stats.values())}
    vstats["bytes"] = blib.export_glb(os.path.join(out_dir, "tokyo_visual.glb"), chunks)
    stats["centre_merged"] = vstats
    if "--previews" in a:
        pv = os.path.join(out_dir, "previews")
        os.makedirs(pv, exist_ok=True)
        blib.render_views(chunks, os.path.join(pv, "tokyo_visual"), views=("top", "quarter"), res=(1600, 1200))
        blib.render_views(chunks, os.path.join(pv, "tokyo_street"), views=("quarter",), res=(1600, 1000),
                          center=(0, 3, 4), radius=28)
    ground_merged = next(c for c in chunks if c.name == "ground")
    uv_dens = {}
    for mname in CARRIER_MATERIALS:
        d = uv_density(ground_merged, mname)
        if d:
            uv_dens[mname] = round(d, 4)

    parts = []
    # ---- modules (sliced from the merged ground)
    modules_doc = {}
    for mname, (x0, z0, x1, z1) in sorted(map_doc.get("modules", {}).get("rects", {}).items()):
        ob = blib.duplicate(ground_merged, f"mod_{mname}")
        clip_to_rect(ob, x0, x1, -z1, -z0)          # glTF z -> Blender -y
        delete_material_faces(ob, {"Asphalt"})
        cx, cz = (x0 + x1) * 0.5, (z0 + z1) * 0.5
        ob.data.transform(Matrix.Translation((-cx, cz, 0.0)))
        used = drop_unused_slots(ob) if len(ob.data.polygons) else []
        n = blib.tri_count(ob)
        modules_doc[mname] = {"node": ob.name, "rect": [x0, z0, x1, z1], "size": [round(x1 - x0, 3), round(z1 - z0, 3)],
                              "tris": n, "surfaces": len(used)}
        if n:
            parts.append(ob)
        else:
            modules_doc[mname]["node"] = ""
            blib.remove([ob])
    blib.remove(chunks)

    ground_objs = [o for o in ms if cats[o] == "ground"]
    assigned = {t for v in attach.values() for t in v}
    misc = {}
    for t, objs in by_top.items():
        c = category(t)
        if c in ("infra", "tree") or (c == "attach" and t not in assigned):
            tlo, thi = top_bounds[t]
            cc = (tlo + thi) * 0.5
            ix = min(1, max(0, int((cc.x - lo.x) / (hi.x - lo.x) * 2)))
            iz = min(1, max(0, int((cc.y - lo.y) / (hi.y - lo.y) * 2)))
            misc.setdefault(f"centre_misc_{ix}_{1 - iz}", []).extend(objs)

    # ---- (b) parts: buildings
    buildings_doc = []
    for bi, b in enumerate(bases):
        objs = list(by_top[b])
        text = False
        for t in attach[b]:
            objs.extend(by_top[t])
            text = text or t.startswith(("Sign_", "Lightbox_"))
        col = {}
        for o in objs:
            for rgb, cnt in colours[o].items():
                col[rgb] = col.get(rgb, 0) + cnt
        tot = max(1, sum(col.values()))
        mean = [round(sum(rgb[i] * cnt for rgb, cnt in col.items()) / tot, 4) for i in range(3)]
        flo, fhi = top_bounds[b]                      # footprint = the facade group itself
        before = blib.total_tris(objs)
        ob = blib.join(sorted(objs, key=lambda o: o.name), f"bld_{bi:03d}")
        used = clean(ob)
        alo, ahi = blib.bounds([ob])
        cx, cy = (flo.x + fhi.x) * 0.5, (flo.y + fhi.y) * 0.5
        ob.data.transform(Matrix.Translation((-cx, -cy, -flo.z)))
        buildings_doc.append({
            "id": bi, "node": ob.name, "name": b, "attachments": attach[b], "has_text": bool(text),
            "centre": [round(cx, 3), round(-cy, 3)], "base_y": round(flo.z, 3),
            "size": [round(fhi.x - flo.x, 3), round(fhi.y - flo.y, 3)], "height": round(ahi.z - flo.z, 3),
            # overhang of signs etc. beyond the facade box: [-x, +x, -z, +z] (glTF axes)
            "overhang": [round(flo.x - alo.x, 3), round(ahi.x - fhi.x, 3), round(ahi.y - fhi.y, 3), round(flo.y - alo.y, 3)],
            "tris_source": before, "tris": blib.tri_count(ob), "surfaces": len(used), "materials": used,
            "mean_rgb": mean})
        parts.append(ob)
    print(f"tokyo: {len(buildings_doc)} buildings", flush=True)

    # ---- props: two of each tree kind, decimated hard
    props_doc = []
    for prefix in TREE_PREFIXES:
        kinds = sorted(t for t in by_top if t.startswith(prefix))[:2]
        for t in kinds:
            ob = blib.join([blib.duplicate(o, "tmp") for o in sorted(by_top[t], key=lambda o: o.name)],
                           f"prop_tree_{len(props_doc)}")
            blib.weld(ob, 0.0005)
            blib.decimate_to(ob, prop_tree_tris)
            used = drop_unused_slots(ob)
            plo, phi = blib.bounds([ob])
            ob.data.transform(Matrix.Translation((-(plo.x + phi.x) * 0.5, -(plo.y + phi.y) * 0.5, -plo.z)))
            props_doc.append({"node": ob.name, "source": t, "size": [round(phi.x - plo.x, 3), round(phi.y - plo.y, 3)],
                              "height": round(phi.z - plo.z, 3), "tris": blib.tri_count(ob), "surfaces": len(used)})
            parts.append(ob)

    # ---- centre tile: ground + everything that is not a building, in place
    cg = blib.join(ground_objs, "centre_ground")
    used = clean(cg)
    centre_doc = {"centre_ground": {"tris": blib.tri_count(cg), "surfaces": len(used)}}
    parts.append(cg)
    for key in sorted(misc):
        ob = blib.join(sorted(misc[key], key=lambda o: o.name), key)
        used = clean(ob)
        centre_doc[key] = {"tris": blib.tri_count(ob), "surfaces": len(used)}
        parts.append(ob)

    # ---- material carriers
    carriers = {}
    for mname in CARRIER_MATERIALS:
        mat = bpy.data.materials.get(mname)
        if mat is None:
            continue
        node = "mat_" + re.sub(r"[^A-Za-z0-9]+", "_", mname).strip("_").lower()
        ob = blib.new_object(node, [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], [(0, 1, 2, 3)],
                             uvs=[(0, 0), (1, 0), (1, 1), (0, 1)])
        ob.data.materials.append(mat)
        carriers[mname] = {"node": node, "uv_per_m": uv_dens.get(mname, 0.25)}
        parts.append(ob)

    blo, bhi = lo, hi
    doc = {"format": 1, "units": "metres, glTF axes (+Y up), street surface at y = 0",
           "bounds_min": [round(blo.x, 3), round(blo.z, 3), round(-bhi.y, 3)],
           "bounds_max": [round(bhi.x, 3), round(bhi.z, 3), round(-blo.y, 3)],
           "buildings": buildings_doc, "props": props_doc, "modules": modules_doc, "centre": centre_doc,
           "materials": carriers, "stats": stats}
    stats["parts"] = {"building_tris": sum(b["tris"] for b in buildings_doc),
                      "building_surfaces": sum(b["surfaces"] for b in buildings_doc),
                      "centre_tris": sum(c["tris"] for c in centre_doc.values()),
                      "centre_surfaces": sum(c["surfaces"] for c in centre_doc.values())}
    stats["parts"]["bytes"] = blib.export_glb(os.path.join(out_dir, "tokyo_parts.glb"), parts)
    stats["seconds"] = round(time.time() - t0, 1)
    with open(os.path.join(out_dir, "tokyo_parts.json"), "w") as f:
        json.dump(doc, f, indent=1, ensure_ascii=False)
    print(f"tokyo: source {stats['source_tris']} tris / {stats['source_meshes']} meshes; merged centre "
          f"{vstats['tris']} tris, {vstats['draw_calls_all_visible']} surfaces, {vstats['bytes'] / 1e6:.1f} MB; "
          f"parts: {len(buildings_doc)} buildings {stats['parts']['building_tris']} tris "
          f"({stats['parts']['building_surfaces']} surfaces), centre pieces {stats['parts']['centre_tris']} tris, "
          f"{stats['parts']['bytes'] / 1e6:.1f} MB; modules { {k: v['tris'] for k, v in modules_doc.items()} }; "
          f"unassigned attachments {orphans}")
    if "--previews" in a:
        show = [o for o in parts if o.name.startswith("bld_")][:12]
        for i, o in enumerate(show):
            o.location = ((i % 4) * 30.0, -(i // 4) * 30.0, 0.0)
        blib.render_views(show, os.path.join(out_dir, "previews", "tokyo_buildings"), views=("quarter",), res=(1600, 1200))
        mods = [o for o in parts if o.name.startswith("mod_")]
        for i, o in enumerate(mods):
            o.location = ((i % 3) * 30.0, -(i // 3) * 30.0, 0.0)
        if mods:
            blib.render_views(mods, os.path.join(out_dir, "previews", "tokyo_modules"), views=("top",), res=(1600, 1200))


main()

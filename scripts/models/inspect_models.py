#!/usr/bin/env python3
"""Inventory of the extracted user models (no Blender needed, read-only).

    python3 -I scripts/models/inspect_models.py assets_cache/user_models [--json out.json] [--nodes]

For every .glb: asset/copyright/extras metadata, node/mesh/material/texture
counts, triangle and vertex totals, scene bounds (node transforms applied),
per-material triangle counts and image sizes. For every .obj: object/group
names, vertex/face counts, bounds, usemtl list. For loose textures: sizes.
"""
import json
import struct
import sys
from pathlib import Path

import numpy as np

try:
    from PIL import Image
    Image.MAX_IMAGE_PIXELS = None
except ImportError:
    Image = None


def read_glb(path):
    with open(path, "rb") as f:
        magic, ver, length = struct.unpack("<4sII", f.read(12))
        assert magic == b"glTF", "not a glb"
        clen, ctype = struct.unpack("<II", f.read(8))
        assert ctype == 0x4E4F534A
        gltf = json.loads(f.read(clen))
        blob = b""
        if f.tell() < length:
            blen, btype = struct.unpack("<II", f.read(8))
            blob = f.read(blen)
    return gltf, blob


def trs_matrix(n):
    if "matrix" in n:
        return np.array(n["matrix"], dtype=float).reshape(4, 4).T
    m = np.eye(4)
    if "scale" in n:
        m = np.diag(list(n["scale"]) + [1.0]) @ m
    if "rotation" in n:
        x, y, z, w = n["rotation"]
        r = np.array([[1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w), 0],
                      [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w), 0],
                      [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y), 0],
                      [0, 0, 0, 1]])
        m = r @ m
    if "translation" in n:
        t = np.eye(4)
        t[:3, 3] = n["translation"]
        m = t @ m
    return m


def glb_report(path, want_nodes=False):
    g, blob = read_glb(path)
    acc = g.get("accessors", [])
    mats = g.get("materials", [])
    rep = {"file": str(path), "bytes": path.stat().st_size, "asset": g.get("asset", {}),
           "extensions_used": g.get("extensionsUsed", []),
           "scene_extras": [s.get("extras") for s in g.get("scenes", []) if s.get("extras")],
           "nodes": len(g.get("nodes", [])), "meshes": len(g.get("meshes", [])),
           "materials": len(mats), "textures": len(g.get("textures", [])), "images": len(g.get("images", [])),
           "animations": len(g.get("animations", [])), "skins": len(g.get("skins", []))}
    mesh_tris, mesh_verts = [], []
    mat_tris = {}
    for m in g.get("meshes", []):
        t = v = 0
        for p in m["primitives"]:
            pv = acc[p["attributes"]["POSITION"]]["count"]
            pt = (acc[p["indices"]]["count"] if "indices" in p else pv) // 3
            t += pt
            v += pv
            name = mats[p["material"]]["name"] if "material" in p else "<none>"
            mat_tris[name] = mat_tris.get(name, 0) + pt
        mesh_tris.append(t)
        mesh_verts.append(v)
    # walk scene for instanced totals + bounds
    lo, hi = np.full(3, np.inf), np.full(3, -np.inf)
    tot_t = tot_v = prims = inst = 0
    node_rows = []
    nodes = g.get("nodes", [])
    scene = g["scenes"][g.get("scene", 0)]
    stack = [(i, np.eye(4), 0) for i in scene["nodes"]]
    while stack:
        i, parent, depth = stack.pop()
        n = nodes[i]
        w = parent @ trs_matrix(n)
        row = {"depth": depth, "name": n.get("name", f"node{i}")}
        if "mesh" in n:
            mi = n["mesh"]
            inst += 1
            tot_t += mesh_tris[mi]
            tot_v += mesh_verts[mi]
            nlo, nhi = np.full(3, np.inf), np.full(3, -np.inf)
            for p in g["meshes"][mi]["primitives"]:
                prims += 1
                a = acc[p["attributes"]["POSITION"]]
                if "min" in a:
                    mn, mx = np.array(a["min"]), np.array(a["max"])
                    corners = np.array([[x, y, z, 1] for x in (mn[0], mx[0]) for y in (mn[1], mx[1]) for z in (mn[2], mx[2])])
                    wc = (w @ corners.T).T[:, :3]
                    nlo, nhi = np.minimum(nlo, wc.min(0)), np.maximum(nhi, wc.max(0))
            lo, hi = np.minimum(lo, nlo), np.maximum(hi, nhi)
            row.update(tris=mesh_tris[mi], mesh=g["meshes"][mi].get("name"),
                       mats=[mats[p["material"]]["name"] if "material" in p else None for p in g["meshes"][mi]["primitives"]],
                       min=[round(float(x), 3) for x in nlo], max=[round(float(x), 3) for x in nhi])
        node_rows.append(row)
        for c in n.get("children", []):
            stack.append((c, w, depth + 1))
    rep.update(tris=tot_t, verts=tot_v, mesh_instances=inst, primitives_drawn=prims,
               bounds_min=[round(float(x), 3) for x in lo], bounds_max=[round(float(x), 3) for x in hi],
               size=[round(float(x), 3) for x in (hi - lo)])
    # images
    imgs = []
    bvs = g.get("bufferViews", [])
    for im in g.get("images", []):
        e = {"name": im.get("name"), "mime": im.get("mimeType"), "uri": im.get("uri")}
        if "bufferView" in im and Image is not None:
            bv = bvs[im["bufferView"]]
            data = blob[bv.get("byteOffset", 0):bv.get("byteOffset", 0) + bv["byteLength"]]
            e["bytes"] = len(data)
            try:
                import io
                with Image.open(io.BytesIO(data)) as pim:
                    e["size"] = list(pim.size)
                    e["mode"] = pim.mode
            except Exception as ex:  # noqa: BLE001
                e["error"] = str(ex)
        imgs.append(e)
    rep["image_list"] = imgs
    mrep = []
    for m in mats:
        pbr = m.get("pbrMetallicRoughness", {})
        def tex(d):
            if not d:
                return None
            t = g["textures"][d["index"]]
            return t.get("source", t.get("extensions", {}).get("KHR_texture_basisu", {}).get("source"))
        mrep.append({"name": m.get("name"), "tris": mat_tris.get(m.get("name"), 0),
                     "base_color": [round(x, 3) for x in pbr.get("baseColorFactor", [1, 1, 1, 1])],
                     "metal": pbr.get("metallicFactor", 1), "rough": pbr.get("roughnessFactor", 1),
                     "tex_base": tex(pbr.get("baseColorTexture")), "tex_mr": tex(pbr.get("metallicRoughnessTexture")),
                     "tex_normal": tex(m.get("normalTexture")), "tex_occ": tex(m.get("occlusionTexture")),
                     "tex_emis": tex(m.get("emissiveTexture")), "emissive": m.get("emissiveFactor"),
                     "alpha": m.get("alphaMode", "OPAQUE"), "double_sided": m.get("doubleSided", False),
                     "ext": sorted(m.get("extensions", {}).keys()), "extras": m.get("extras")})
    rep["material_list"] = mrep
    if want_nodes:
        rep["node_list"] = node_rows
    return rep


def obj_report(path):
    nv = nf = ntri = 0
    lo, hi = np.full(3, np.inf), np.full(3, -np.inf)
    groups, mtls, mtllib = [], {}, []
    cur = None
    with open(path, "r", errors="replace") as f:
        for line in f:
            if line.startswith("v "):
                p = line.split()
                v = np.array([float(p[1]), float(p[2]), float(p[3])])
                lo, hi = np.minimum(lo, v), np.maximum(hi, v)
                nv += 1
            elif line.startswith("f "):
                k = len(line.split()) - 1
                nf += 1
                ntri += k - 2
                if cur is not None:
                    mtls[cur] = mtls.get(cur, 0) + k - 2
            elif line.startswith(("o ", "g ")):
                groups.append(line.strip())
            elif line.startswith("usemtl"):
                cur = line.split(None, 1)[1].strip()
                mtls.setdefault(cur, 0)
            elif line.startswith("mtllib"):
                mtllib.append(line.split(None, 1)[1].strip())
    return {"file": str(path), "bytes": path.stat().st_size, "verts": nv, "faces": nf, "tris": ntri,
            "bounds_min": [round(float(x), 4) for x in lo], "bounds_max": [round(float(x), 4) for x in hi],
            "size": [round(float(x), 4) for x in (hi - lo)], "objects_groups": groups[:200],
            "n_objects_groups": len(groups), "usemtl_tris": mtls, "mtllib": mtllib}


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    root = Path(args[0])
    want_nodes = "--nodes" in sys.argv
    out = {}
    for d in sorted(p for p in root.iterdir() if p.is_dir()):
        entry = {"glb": [], "obj": [], "textures": [], "other": []}
        for p in sorted(d.rglob("*")):
            if not p.is_file() or p.name == ".extracted.json":
                continue
            s = p.suffix.lower()
            if s == ".glb":
                entry["glb"].append(glb_report(p, want_nodes))
            elif s == ".obj":
                entry["obj"].append(obj_report(p))
            elif s in (".png", ".jpg", ".jpeg", ".tga", ".webp") and Image is not None:
                with Image.open(p) as im:
                    entry["textures"].append({"file": str(p.relative_to(d)), "size": list(im.size), "mode": im.mode, "bytes": p.stat().st_size})
            elif s == ".mtl":
                entry["other"].append({"file": str(p.relative_to(d)), "text": p.read_text(errors="replace")[:2000]})
            elif s != ".zip":
                entry["other"].append({"file": str(p.relative_to(d)), "bytes": p.stat().st_size})
        out[d.name] = entry
    text = json.dumps(out, indent=1)
    if "--json" in sys.argv:
        Path(sys.argv[sys.argv.index("--json") + 1]).write_text(text)
    else:
        print(text)


main()

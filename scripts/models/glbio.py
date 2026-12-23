"""Minimal .glb reader/writer on numpy (positions + indices only).

Used by the collision/analysis scripts so they do not need Blender. Run the
scripts that import this with `python3 -I` when they read untrusted files.
"""
import json
import struct

import numpy as np

_COMP = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
_NUM = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


def read_glb(path):
    with open(path, "rb") as f:
        magic, _ver, length = struct.unpack("<4sII", f.read(12))
        if magic != b"glTF":
            raise ValueError("not a glb file")
        clen, ctype = struct.unpack("<II", f.read(8))
        if ctype != 0x4E4F534A:
            raise ValueError("first chunk is not JSON")
        gltf = json.loads(f.read(clen))
        blob = b""
        if f.tell() < length:
            blen, _btype = struct.unpack("<II", f.read(8))
            blob = f.read(blen)
    return gltf, blob


def accessor(gltf, blob, idx):
    a = gltf["accessors"][idx]
    if "sparse" in a or "bufferView" not in a:
        raise ValueError("sparse/empty accessors are not supported")
    bv = gltf["bufferViews"][a["bufferView"]]
    dt = np.dtype(_COMP[a["componentType"]])
    n = _NUM[a["type"]]
    off = bv.get("byteOffset", 0) + a.get("byteOffset", 0)
    stride = bv.get("byteStride", 0)
    count = a["count"]
    if count < 0 or off < 0 or off + count * max(stride, dt.itemsize * n) > len(blob) + max(stride, 0):
        raise ValueError("accessor out of range")
    if stride and stride != dt.itemsize * n:
        raw = np.frombuffer(blob, np.uint8, count=(count - 1) * stride + dt.itemsize * n, offset=off)
        idxs = (np.arange(count)[:, None] * stride + np.arange(dt.itemsize * n)[None, :]).reshape(-1)
        arr = raw[idxs].view(dt).reshape(count, n)
    else:
        arr = np.frombuffer(blob, dt, count=count * n, offset=off).reshape(count, n)
    if a.get("normalized") and dt != np.float32:
        arr = arr.astype(np.float32) / np.iinfo(dt).max
    return arr


def node_matrix(n):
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


def iter_triangles(path):
    """Yield dicts {top, node, material, tris (n,3,3) float64 world space}
    for every triangle primitive in the default scene."""
    gltf, blob = read_glb(path)
    nodes = gltf.get("nodes", [])
    mats = gltf.get("materials", [])
    scene = gltf["scenes"][gltf.get("scene", 0)]
    stack = [(i, np.eye(4), None) for i in reversed(scene["nodes"])]
    while stack:
        i, parent, top = stack.pop()
        n = nodes[i]
        name = n.get("name", f"node{i}")
        top = name if top is None else top
        w = parent @ node_matrix(n)
        if "mesh" in n:
            for p in gltf["meshes"][n["mesh"]]["primitives"]:
                if p.get("mode", 4) != 4:
                    continue
                pos = accessor(gltf, blob, p["attributes"]["POSITION"]).astype(np.float64)
                if "indices" in p:
                    idx = accessor(gltf, blob, p["indices"]).reshape(-1).astype(np.int64)
                else:
                    idx = np.arange(len(pos))
                idx = idx[: len(idx) // 3 * 3]
                if len(idx) == 0 or idx.max() >= len(pos):
                    continue
                wp = pos @ w[:3, :3].T + w[:3, 3]
                tris = wp[idx].reshape(-1, 3, 3)
                if np.linalg.det(w[:3, :3]) < 0:
                    tris = tris[:, ::-1, :]
                mat = mats[p["material"]].get("name", f"mat{p['material']}") if "material" in p else ""
                yield {"top": top, "node": name, "material": mat, "tris": tris}
        for c in reversed(n.get("children", [])):
            stack.append((c, w, top))


def write_glb(path, meshes, extras=None):
    """meshes: list of (name, tris (n,3,3), extras dict or None). Vertices are
    welded exactly (bit-identical positions share an index)."""
    bin_parts = []
    views, accs, gmeshes, gnodes = [], [], [], []
    off = 0

    def push(data, target):
        nonlocal off
        pad = (-len(data)) % 4
        views.append({"buffer": 0, "byteOffset": off, "byteLength": len(data), "target": target})
        bin_parts.append(data + b"\0" * pad)
        off += len(data) + pad
        return len(views) - 1

    for name, tris, ex in meshes:
        pts = np.asarray(tris, np.float32).reshape(-1, 3)
        if len(pts) == 0:
            continue
        uniq, inv = np.unique(pts, axis=0, return_inverse=True)
        inv = inv.reshape(-1).astype(np.uint32)
        vb = push(uniq.astype("<f4").tobytes(), 34962)
        ib = push(inv.astype("<u4").tobytes(), 34963)
        accs.append({"bufferView": vb, "componentType": 5126, "count": len(uniq), "type": "VEC3",
                     "min": uniq.min(0).tolist(), "max": uniq.max(0).tolist()})
        accs.append({"bufferView": ib, "componentType": 5125, "count": len(inv), "type": "SCALAR"})
        gmeshes.append({"name": name, "primitives": [{"attributes": {"POSITION": len(accs) - 2},
                                                      "indices": len(accs) - 1, "mode": 4}]})
        node = {"name": name, "mesh": len(gmeshes) - 1}
        if ex:
            node["extras"] = ex
        gnodes.append(node)
    doc = {"asset": {"version": "2.0", "generator": "ebike-sim scripts/models/glbio.py"},
           "scene": 0, "scenes": [{"nodes": list(range(len(gnodes)))}], "nodes": gnodes, "meshes": gmeshes,
           "accessors": accs, "bufferViews": views, "buffers": [{"byteLength": off}]}
    if extras:
        doc["scenes"][0]["extras"] = extras
    js = json.dumps(doc, separators=(",", ":")).encode()
    js += b" " * ((-len(js)) % 4)
    binary = b"".join(bin_parts)
    with open(path, "wb") as f:
        f.write(struct.pack("<4sII", b"glTF", 2, 12 + 8 + len(js) + 8 + len(binary)))
        f.write(struct.pack("<II", len(js), 0x4E4F534A))
        f.write(js)
        f.write(struct.pack("<II", len(binary), 0x004E4942))
        f.write(binary)

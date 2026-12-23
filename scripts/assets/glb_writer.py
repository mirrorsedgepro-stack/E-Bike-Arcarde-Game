"""Minimal binary glTF 2.0 writer (numpy + stdlib).

Used for the Oran Park road, building and collision chunks. Coordinates are
written as given: glTF and Godot share the same right-handed, +Y-up space, so
game (x, y, z) goes in unchanged. Materials carry a name and flat PBR factors
only, never textures: the Godot loader swaps in the shared ORM materials by
material NAME (docs/ORAN_PARK.md), which keeps every chunk file tiny.

    g = Glb()
    g.material("mat_wall_brick", base_color=(0.45, 0.33, 0.28))
    g.add_mesh("lod0", [{"material": "mat_wall_brick", "positions": P, "normals": N, "uvs": UV, "indices": I}],
               extras={"lod": 0})
    g.save(path)
"""
from __future__ import annotations

import json
import struct
from pathlib import Path

import numpy as np

FLOAT, UINT, USHORT, UBYTE = 5126, 5125, 5123, 5121
ARRAY_BUFFER, ELEMENT_ARRAY_BUFFER = 34962, 34963


class Glb:
    def __init__(self, generator: str = "ebike-sim oranpark pipeline"):
        self.doc = {"asset": {"version": "2.0", "generator": generator}, "scene": 0,
                    "scenes": [{"nodes": []}], "nodes": [], "meshes": [], "materials": [],
                    "accessors": [], "bufferViews": [], "buffers": []}
        self._bin = bytearray()
        self._mat: dict[str, int] = {}
        self.triangles = 0

    def material(self, name: str, base_color=(0.8, 0.8, 0.8), roughness: float = 0.8, metallic: float = 0.0,
                 double_sided: bool = False, extras: dict | None = None) -> int:
        if name in self._mat:
            return self._mat[name]
        c = list(base_color) + [1.0] * (4 - len(base_color))
        m = {"name": name, "pbrMetallicRoughness": {"baseColorFactor": [float(v) for v in c],
                                                     "roughnessFactor": float(roughness),
                                                     "metallicFactor": float(metallic)}}
        if double_sided:
            m["doubleSided"] = True
        if extras:
            m["extras"] = extras
        self.doc["materials"].append(m)
        self._mat[name] = len(self.doc["materials"]) - 1
        return self._mat[name]

    def _view(self, data: bytes, target: int | None) -> int:
        while len(self._bin) % 4:
            self._bin.append(0)
        v = {"buffer": 0, "byteOffset": len(self._bin), "byteLength": len(data)}
        if target:
            v["target"] = target
        self._bin += data
        self.doc["bufferViews"].append(v)
        return len(self.doc["bufferViews"]) - 1

    def _accessor(self, arr: np.ndarray, ctype: int, kind: str, target: int | None, minmax: bool = False,
                  normalized: bool = False) -> int:
        a = {"bufferView": self._view(arr.tobytes(), target), "componentType": ctype,
             "count": int(arr.shape[0]), "type": kind}
        if normalized:
            a["normalized"] = True
        if minmax:
            a["min"] = [float(v) for v in arr.min(axis=0)]
            a["max"] = [float(v) for v in arr.max(axis=0)]
        self.doc["accessors"].append(a)
        return len(self.doc["accessors"]) - 1

    def add_mesh(self, name: str, primitives: list[dict], extras: dict | None = None,
                 translation=None, parent: int | None = None) -> int | None:
        """primitives: dicts with material, positions (N, 3), indices (M,), optional normals, uvs, colors (N, 4 u8)."""
        prims = []
        for p in primitives:
            pos = np.ascontiguousarray(p["positions"], dtype="<f4")
            idx = np.ascontiguousarray(p["indices"]).reshape(-1)
            if len(pos) == 0 or len(idx) == 0:
                continue
            attrs = {"POSITION": self._accessor(pos, FLOAT, "VEC3", ARRAY_BUFFER, minmax=True)}
            if p.get("normals") is not None:
                attrs["NORMAL"] = self._accessor(np.ascontiguousarray(p["normals"], dtype="<f4"), FLOAT, "VEC3", ARRAY_BUFFER)
            if p.get("uvs") is not None:
                attrs["TEXCOORD_0"] = self._accessor(np.ascontiguousarray(p["uvs"], dtype="<f4"), FLOAT, "VEC2", ARRAY_BUFFER)
            if p.get("colors") is not None:
                c = np.ascontiguousarray(p["colors"])
                if c.dtype == np.uint16:      # linear colour, 16 bit: no banding in dark tints
                    attrs["COLOR_0"] = self._accessor(c.astype("<u2"), USHORT, "VEC4", ARRAY_BUFFER, normalized=True)
                else:
                    attrs["COLOR_0"] = self._accessor(c.astype("u1"), UBYTE, "VEC4", ARRAY_BUFFER, normalized=True)
            if len(pos) > 65535:
                ia = self._accessor(idx.astype("<u4"), UINT, "SCALAR", ELEMENT_ARRAY_BUFFER)
            else:
                ia = self._accessor(idx.astype("<u2"), USHORT, "SCALAR", ELEMENT_ARRAY_BUFFER)
            prim = {"attributes": attrs, "indices": ia, "mode": 4}
            if p.get("material") is not None:
                prim["material"] = self.material(p["material"])
            prims.append(prim)
            self.triangles += len(idx) // 3
        if not prims:
            return None
        self.doc["meshes"].append({"name": name, "primitives": prims})
        return self.add_node(name, mesh=len(self.doc["meshes"]) - 1, extras=extras, translation=translation,
                             parent=parent)

    def add_node(self, name: str, mesh: int | None = None, extras: dict | None = None, translation=None,
                 parent: int | None = None) -> int:
        node = {"name": name}
        if mesh is not None:
            node["mesh"] = mesh
        if extras:
            node["extras"] = extras
        if translation is not None:
            node["translation"] = [float(v) for v in translation]
        self.doc["nodes"].append(node)
        i = len(self.doc["nodes"]) - 1
        if parent is None:
            self.doc["scenes"][0]["nodes"].append(i)
        else:
            self.doc["nodes"][parent].setdefault("children", []).append(i)
        return i

    def save(self, path: Path, scene_extras: dict | None = None) -> int:
        doc = dict(self.doc)
        if scene_extras:
            doc["scenes"] = [dict(doc["scenes"][0], extras=scene_extras)]
        while len(self._bin) % 4:
            self._bin.append(0)
        if self._bin:
            doc["buffers"] = [{"byteLength": len(self._bin)}]
        else:
            for k in ("buffers", "bufferViews", "accessors", "meshes", "materials"):
                if not doc.get(k):
                    doc.pop(k, None)
        js = json.dumps(doc, separators=(",", ":")).encode("utf-8")
        js += b" " * ((4 - len(js) % 4) % 4)
        total = 12 + 8 + len(js) + ((8 + len(self._bin)) if self._bin else 0)
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + ".tmp")
        with open(tmp, "wb") as f:
            f.write(struct.pack("<4sII", b"glTF", 2, total))
            f.write(struct.pack("<I4s", len(js), b"JSON"))
            f.write(js)
            if self._bin:
                f.write(struct.pack("<I4s", len(self._bin), b"BIN\0"))
                f.write(self._bin)
        tmp.replace(path)
        return total


def read_glb(path: Path) -> tuple[dict, bytes]:
    """-> (JSON document, binary chunk). For tests and reports."""
    raw = Path(path).read_bytes()
    magic, version, total = struct.unpack_from("<4sII", raw, 0)
    if magic != b"glTF" or version != 2 or total != len(raw):
        raise ValueError(f"{path}: not a GLB 2 file")
    jlen, jtype = struct.unpack_from("<I4s", raw, 12)
    doc = json.loads(raw[20:20 + jlen])
    off = 20 + jlen
    blob = b""
    if off < len(raw):
        blen, _ = struct.unpack_from("<I4s", raw, off)
        blob = raw[off + 8:off + 8 + blen]
    return doc, blob


def glb_triangles(path: Path) -> dict[str, int]:
    """Triangles per node name."""
    doc, _ = read_glb(path)
    out = {}
    for node in doc.get("nodes", []):
        if "mesh" in node:
            n = 0
            for p in doc["meshes"][node["mesh"]]["primitives"]:
                n += doc["accessors"][p["indices"]]["count"] // 3
            out[node["name"]] = n
    return out

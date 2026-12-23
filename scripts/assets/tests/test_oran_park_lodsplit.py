"""Tests for the per-LOD split of visual chunks (scripts/assets/oranpark_lodsplit.py): synthetic GLBs only."""
from __future__ import annotations

import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import oranpark_lodsplit as lodsplit  # noqa: E402


def _tri_mesh(offset: float, tris: int) -> tuple[bytes, bytes]:
    """(float32 positions, uint16 indices) of `tris` separate triangles."""
    pos = bytearray()
    idx = bytearray()
    for t in range(tris):
        for k, (x, z) in enumerate(((0.0, 0.0), (1.0, 0.0), (0.0, 1.0))):
            pos += struct.pack("<3f", offset + x + t, float(t), z)
            idx += struct.pack("<H", t * 3 + k)
    return bytes(pos), bytes(idx)


def make_combined(path: Path, layout: dict[str, int]) -> dict[str, tuple[bytes, bytes]]:
    """A flat-scene GLB with one mesh per node name -> triangle count; two shared materials. Returns the raw data."""
    blob = bytearray()
    doc = {"asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": []}], "nodes": [], "meshes": [], "accessors": [],
           "bufferViews": [], "materials": [{"name": "mat_wall_brick"}, {"name": "mat_roof_tile"}], "buffers": [{}]}
    raw = {}
    for n, (name, tris) in enumerate(layout.items()):
        pos, idx = _tri_mesh(10.0 * n, tris)
        raw[name] = (pos, idx)
        acc = []
        for data, ctype, typ, count in ((pos, 5126, "VEC3", tris * 3), (idx, 5123, "SCALAR", tris * 3)):
            blob += b"\0" * (-len(blob) % 4)
            doc["bufferViews"].append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(data)})
            blob += data
            doc["accessors"].append({"bufferView": len(doc["bufferViews"]) - 1, "componentType": ctype, "type": typ, "count": count})
            acc.append(len(doc["accessors"]) - 1)
        doc["meshes"].append({"name": name, "primitives": [{"attributes": {"POSITION": acc[0]}, "indices": acc[1], "material": n % 2}]})
        doc["nodes"].append({"name": name, "mesh": n, "translation": [float(n), 0.0, 0.0]})
        doc["scenes"][0]["nodes"].append(n)
    blob += b"\0" * (-len(blob) % 4)
    doc["buffers"][0]["byteLength"] = len(blob)
    lodsplit.write_glb(path, doc, bytes(blob))
    return raw


def mesh_bytes(doc: dict, blob: bytes, node: dict) -> tuple[bytes, bytes]:
    prim = doc["meshes"][node["mesh"]]["primitives"][0]
    out = []
    for ai in (prim["attributes"]["POSITION"], prim["indices"]):
        v = doc["bufferViews"][doc["accessors"][ai]["bufferView"]]
        out.append(blob[v["byteOffset"]:v["byteOffset"] + v["byteLength"]])
    return out[0], out[1]


class LodSplitTest(unittest.TestCase):
    LAYOUT = {"lod0_cell_0_0": 40, "lod0_cell_1_0": 25, "lod1_cell_0_0": 9, "lod1_cell_1_0": 6, "lod2": 3}

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.src = self.dir / "chunk_03_04.glb"
        self.raw = make_combined(self.src, self.LAYOUT)
        self.out = self.dir / "visual_lod"
        self.out.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def test_round_trip_container(self):
        doc, blob = lodsplit.read_glb(self.src)
        self.assertEqual(len(doc["nodes"]), 5)
        self.assertEqual(doc["buffers"][0]["byteLength"], len(blob))
        self.assertEqual(self.src.stat().st_size % 4, 0)

    def test_split_is_a_byte_exact_partition(self):
        rec = lodsplit.split_file(self.src, self.out)
        self.assertFalse(rec["skipped"])
        self.assertEqual(sorted(rec["bytes"]), ["lod0", "lod1", "lod2"])
        seen = {}
        for lod in lodsplit.LODS:
            path = self.out / f"chunk_03_04_{lod}.glb"
            self.assertEqual(path.stat().st_size, rec["bytes"][lod])
            doc, blob = lodsplit.read_glb(path)
            self.assertEqual(doc["scenes"][0]["nodes"], list(range(len(doc["nodes"]))))
            for node in doc["nodes"]:
                self.assertTrue(node["name"].startswith(lod), node["name"])
                seen[node["name"]] = (lod, mesh_bytes(doc, blob, node), node["translation"])
                # Material names survive (the streamer matches shared materials by name).
                prim = doc["meshes"][node["mesh"]]["primitives"][0]
                want = ("mat_wall_brick", "mat_roof_tile")[list(self.LAYOUT).index(node["name"]) % 2]
                self.assertEqual(doc["materials"][prim["material"]]["name"], want)
            # Nothing of another LOD is carried along.
            self.assertEqual(len(doc["meshes"]), len(doc["nodes"]))
            self.assertEqual(len(doc["accessors"]), 2 * len(doc["nodes"]))
        self.assertEqual(sorted(seen), sorted(self.LAYOUT))            # every node in exactly one file
        for name, (_lod, data, translation) in seen.items():
            self.assertEqual(data, self.raw[name], name)               # geometry byte for byte
            self.assertEqual(translation[0], float(list(self.LAYOUT).index(name)))
        tris = {lod: 0 for lod in lodsplit.LODS}
        for name, (lod, data, _t) in seen.items():
            tris[lod] += len(data[1]) // 6
        self.assertEqual(tris, {"lod0": 65, "lod1": 15, "lod2": 3})

    def test_up_to_date_and_force(self):
        lodsplit.split_file(self.src, self.out)
        again = lodsplit.split_file(self.src, self.out)
        self.assertTrue(again["skipped"])
        (self.out / "chunk_03_04_lod1.glb").unlink()
        self.assertFalse(lodsplit.split_file(self.src, self.out)["skipped"])      # a missing part is rebuilt
        self.assertFalse(lodsplit.split_file(self.src, self.out, force=True)["skipped"])

    def test_chunk_without_a_lod_gets_no_file(self):
        src = self.dir / "chunk_00_00.glb"
        make_combined(src, {"lod2": 2})
        rec = lodsplit.split_file(src, self.out)
        self.assertEqual(list(rec["bytes"]), ["lod2"])
        self.assertFalse((self.out / "chunk_00_00_lod0.glb").exists())
        self.assertFalse((self.out / "chunk_00_00_lod1.glb").exists())
        self.assertEqual(json.loads((self.out / "chunk_00_00_lods.json").read_text())["chunk"], "chunk_00_00")

    def test_subset_rejects_hierarchies(self):
        doc, blob = lodsplit.read_glb(self.src)
        doc["nodes"][0]["children"] = [1]
        with self.assertRaises(ValueError):
            lodsplit.subset(doc, blob, lambda name: name.startswith("lod0"))


if __name__ == "__main__":
    unittest.main()

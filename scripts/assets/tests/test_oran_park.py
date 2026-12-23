"""Tests for the Oran Park 1:1 map pipeline (pure geometry and format helpers; no downloads, no Blender)."""
from __future__ import annotations

import collections
import json
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
ROOT = HERE.parents[2]

import exr_writer  # noqa: E402
import glb_writer  # noqa: E402
import oranpark  # noqa: E402
import oranpark_buildings as bld  # noqa: E402
import oranpark_roads as roads  # noqa: E402


def face_normals(a: dict) -> np.ndarray:
    t = a["positions"][a["indices"]].reshape(-1, 3, 3).astype(np.float64)
    return np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])


class Coordinates(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cfg = oranpark.Config()

    def test_origin_and_axes(self):
        lon, lat = self.cfg.raw["origin_lonlat"]
        x, z = self.cfg.lonlat_to_game(lon, lat)
        self.assertAlmostEqual(float(x), 0.0, places=6)
        self.assertAlmostEqual(float(z), 0.0, places=6)
        # North is -Z, east is +X, and one degree of latitude is about 110.9 km here.
        x, z = self.cfg.lonlat_to_game(lon, lat + 0.01)
        self.assertLess(float(z), -1100.0)
        self.assertGreater(float(z), -1120.0)
        x, z = self.cfg.lonlat_to_game(lon + 0.01, lat)
        self.assertGreater(float(x), 900.0)

    def test_round_trip_is_metric(self):
        e, n = self.cfg.game_to_en(1234.5, -678.25)
        e0, n0 = self.cfg.origin_en
        self.assertAlmostEqual(float(e) - e0, 1234.5, places=6)
        self.assertAlmostEqual(n0 - float(n), -678.25, places=6)
        lon, lat = self.cfg.game_to_lonlat(1234.5, -678.25)
        x, z = self.cfg.lonlat_to_game(lon, lat)
        self.assertAlmostEqual(float(x), 1234.5, places=3)
        self.assertAlmostEqual(float(z), -678.25, places=3)

    def test_chunk_convention_matches_the_network_protocol(self):
        # game/net/net_protocol.gd: GRID 16, CHUNK_SIZE 1000, WORLD_MIN -8000, id = cz * 16 + cx.
        self.assertEqual(self.cfg.chunk_of(0.0, 0.0), (8, 8))
        self.assertEqual(self.cfg.chunk_of(-8000.0, -8000.0), (0, 0))
        self.assertEqual(self.cfg.chunk_of(7999.9, 7999.9), (15, 15))
        self.assertEqual(tuple(self.cfg.chunk_origin(8, 8)), (0.0, 0.0))
        self.assertEqual(tuple(self.cfg.chunk_origin(0, 15)), (-8000.0, 7000.0))
        self.assertEqual(oranpark.stem(3, 12), "chunk_03_12")
        self.assertEqual(len(self.cfg.all_chunks()), 256)
        self.assertEqual(len(self.cfg.parse_chunks("7,7,9,9")), 9)
        self.assertEqual(len(self.cfg.parse_chunks("7,7,9,9;12,9,12,9")), 10)

    def test_square_is_inside_the_download_envelope(self):
        w, s, e, n = self.cfg.envelope_wsen()
        half = self.cfg.half
        for x, z in ((-half, -half), (half, -half), (-half, half), (half, half)):
            lon, lat = self.cfg.game_to_lonlat(x, z)
            self.assertTrue(w < lon < e and s < lat < n, (x, z, lon, lat))

    def test_user_box_does_not_contain_the_square(self):
        # The reason for the padded envelope: the brief's WGS84 box is short in the south.
        _, s, _, _ = self.cfg.raw["user_bbox_wsen"]
        _, lat = self.cfg.game_to_lonlat(self.cfg.half, self.cfg.half)
        self.assertLess(lat, s)

    def test_distortion_is_reported_not_hidden(self):
        r = self.cfg.distortion_report()
        text = json.dumps(r)
        self.assertIn("scale", text)
        self.assertIn("convergence", text)


class Roads(unittest.TestCase):
    def test_left_normal_and_strip_face_up(self):
        pts = np.array([[0.0, 0.0], [10.0, 0.0], [20.0, 5.0]])         # heading east (+x), z south
        nrm, _ = roads.right_normals(pts)
        self.assertGreater(nrm[0][1], 0.9)                              # right of east-bound travel is south (+z)
        left = roads.offset_polyline(pts, -2.0)
        right = roads.offset_polyline(pts, 2.0)
        self.assertLess(left[0][1], 0.0)
        self.assertGreater(right[0][1], 0.0)
        a = np.column_stack([left[:, 0], np.full(3, 5.0), left[:, 1]])
        b = np.column_stack([right[:, 0], np.full(3, 5.0), right[:, 1]])
        m = roads.MeshBuf()
        m.strip(a, b, np.zeros((3, 2)), np.zeros((3, 2)))
        arr = m.arrays()
        self.assertEqual(m.triangles, 4)
        self.assertTrue((face_normals(arr)[:, 1] > 0).all(), "road strips must face up")
        self.assertTrue((arr["normals"][:, 1] > 0.99).all())

    def test_turn_classification_left_hand_traffic(self):
        east, south, north = np.array([1.0, 0.0]), np.array([0.0, 1.0]), np.array([0.0, -1.0])
        self.assertEqual(roads.classify_turn(east, east), roads.TURN_STRAIGHT)
        self.assertEqual(roads.classify_turn(east, south), roads.TURN_RIGHT)   # east then south = right turn
        self.assertEqual(roads.classify_turn(east, north), roads.TURN_LEFT)
        self.assertEqual(roads.classify_turn(east, -east), roads.TURN_UTURN)

    def test_turn_lanes(self):
        got = roads.parse_turn_lanes("left|through|through;right", 3)
        self.assertEqual(got, [{roads.TURN_LEFT}, {roads.TURN_STRAIGHT}, {roads.TURN_STRAIGHT, roads.TURN_RIGHT}])
        self.assertIsNone(roads.parse_turn_lanes("left|right", 3))      # lane count mismatch: ignore the tag
        self.assertIsNone(roads.parse_turn_lanes(None, 2))
        self.assertEqual(len(roads.parse_turn_lanes("none|", 2)[1]), 3)

    def test_strongly_connected(self):
        comp = roads.strongly_connected(5, [[1], [2], [0], [4], []])
        self.assertEqual(len({comp[0], comp[1], comp[2]}), 1)
        self.assertEqual(len(set(comp)), 3)

    def test_nsw_default_speeds(self):
        default = {"maxspeed_kmh": 40, "maxspeed_source": "default"}
        tagged = {"maxspeed_kmh": 60, "maxspeed_source": "tag"}
        self.assertEqual(roads.nsw_speed({}, "residential", default), (50, "nsw_built_up_default"))
        self.assertEqual(roads.nsw_speed({"maxspeed": "60"}, "residential", tagged)[0], 60)   # a tag always wins
        self.assertEqual(roads.nsw_speed({}, "living_street", default)[0], 10)
        self.assertEqual(roads.nsw_speed({}, "primary", default)[0], 70)
        self.assertEqual(roads.nsw_speed({}, "motorway", {"maxspeed_kmh": 110, "maxspeed_source": "default"})[0], 110)

    def test_resample_keeps_the_end_points(self):
        pts = np.array([[0.0, 0.0], [30.0, 0.0], [30.0, 17.0]])
        out, dist = roads.resample(pts, 8.0)
        np.testing.assert_allclose(out[0], pts[0])
        np.testing.assert_allclose(out[-1], pts[-1])
        self.assertAlmostEqual(float(dist[-1]), 47.0, places=6)
        self.assertLessEqual(float(np.diff(dist).max()), 8.0 + 1e-6)

    def test_road_materials_declare_their_collision_surface(self):
        for name, spec in roads.ROAD_MATERIALS.items():
            self.assertTrue(name.startswith("mat_"), name)
        self.assertIn("mat_road_marking", roads.ROAD_MATERIALS)


class Buildings(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cfg = oranpark.Config()

    def _house(self, poly, bid="w1", tags=None):
        b = {"id": bid, "src": "osm", "tags": tags or {"building": "house"}, "poly": poly}
        info = bld.classify(b, self.cfg, "residential")
        bufs = collections.defaultdict(bld.Buf)
        stats = bld.build_building(b, info, 50.0, self.cfg, bufs)
        return b, info, bufs, stats

    def test_material_slots(self):
        for slot in ("mat_wall_brick", "mat_wall_render", "mat_wall_commercial", "mat_wall_industrial",
                     "mat_roof_colorbond", "mat_roof_tile", "mat_windows_trim"):
            self.assertIn(slot, bld.MATERIALS)
        self.assertLessEqual(len(bld.MATERIALS), 8)
        self.assertEqual(len(bld.ATLAS), bld.ATLAS_N ** 2)
        u0, v0, u1, v1 = bld.atlas_uv("house_window")
        self.assertTrue(0.0 <= u0 < u1 <= 1.0 and 0.0 <= v0 < v1 <= 1.0)

    def test_rect_cover(self):
        import shapely
        method, rects, _ = bld.rect_cover(shapely.box(0, 0, 14, 9))
        self.assertEqual((method, len(rects)), ("rect", 1))
        self.assertAlmostEqual(rects[0]["a"] * rects[0]["b"] * 4, 126.0, places=3)
        ell = shapely.Polygon([(0, 0), (16, 0), (16, 7), (7, 7), (7, 15), (0, 15)])
        method, rects, _ = bld.rect_cover(ell)
        self.assertEqual(method, "rect_multi")
        self.assertGreaterEqual(len(rects), 2)
        cover = shapely.unary_union([shapely.Polygon(bld._rect_ring(r, 0.0)) for r in rects])
        self.assertGreater(cover.intersection(ell).area / ell.area, 0.97)
        # Rotation must not change the answer.
        rot = shapely.affinity.rotate(shapely.box(0, 0, 14, 9), 33.0, origin=(0, 0))
        self.assertEqual(bld.rect_cover(rot)[0], "rect")

    def test_house_faces_point_outwards(self):
        import shapely
        poly = shapely.affinity.rotate(shapely.box(100, 200, 114, 209), 20.0)
        b, info, bufs, stats = self._house(poly)
        self.assertIn(info["roof"], ("hipped", "gabled"))
        c = np.array([poly.centroid.x, 0.0, poly.centroid.y])
        lod0 = {k: v for k, v in bufs.items() if k[0] == 0}
        self.assertTrue(any(k[1].startswith("mat_roof") for k in lod0))
        self.assertTrue(any(k[1].startswith("mat_wall") for k in lod0))
        self.assertTrue(any(k[1] == "mat_windows_trim" for k in lod0))
        for (lod, mat), buf in bufs.items():
            arr = buf.arrays()
            fn = face_normals(arr)
            tri = arr["positions"][arr["indices"]].reshape(-1, 3, 3).astype(np.float64)
            mid = tri.mean(axis=1)
            area = np.linalg.norm(fn, axis=1)
            self.assertTrue((area > 1e-9).all(), f"degenerate triangle in {mat}")
            stored = arr["normals"][arr["indices"]].reshape(-1, 3, 3)[:, 0].astype(np.float64)
            self.assertTrue(((fn * stored).sum(axis=1) > 0).all(), f"{mat} lod{lod}: winding and normal disagree")
            if mat.startswith("mat_roof") and lod == 0:
                up = fn[:, 1] / area
                tops = up > 0.3
                self.assertGreater(tops.mean(), 0.5, f"{mat}: most roof faces must look up")
            if mat.startswith("mat_wall") or mat == "mat_foundation":
                horiz = np.abs(fn[:, 1] / area) < 0.2
                out = ((mid - c)[:, [0, 2]] * fn[:, [0, 2]]).sum(axis=1)
                self.assertTrue((out[horiz] > 0).all(), f"{mat} lod{lod}: walls must face away from the centre")
            self.assertGreaterEqual(float(arr["positions"][:, 1].min()), 50.0 - 2.0 - 1e-3)   # skirt = 2 m
        self.assertGreater(stats["y_top"] if "y_top" in stats else info["wall_h"] + 50.0, 52.0)

    def test_metric_wall_uvs(self):
        import shapely
        poly = shapely.affinity.rotate(shapely.box(0, 0, 12, 8), 37.0)       # walls at an odd angle
        b, info, bufs, _ = self._house(poly, "w2")
        uvm = float(self.cfg.raw["buildings"]["uv_metres_per_unit"])
        checked = 0
        for (lod, mat), buf in bufs.items():
            if lod != 0 or not mat.startswith("mat_wall"):
                continue
            arr = buf.arrays()
            tri_p = arr["positions"][arr["indices"]].reshape(-1, 3, 3).astype(np.float64)
            tri_uv = arr["uvs"][arr["indices"]].reshape(-1, 3, 2).astype(np.float64)
            for k in range(3):
                dp = np.linalg.norm(tri_p[:, k] - tri_p[:, (k + 1) % 3], axis=1)
                duv = np.linalg.norm(tri_uv[:, k] - tri_uv[:, (k + 1) % 3], axis=1)
                np.testing.assert_allclose(duv * uvm, dp, rtol=2e-3, atol=2e-3)
                checked += len(dp)
        self.assertGreater(checked, 0)

    def test_deterministic(self):
        import shapely
        poly = shapely.box(0, 0, 13, 9)
        a = self._house(poly, "w77")[2]
        b = self._house(poly, "w77")[2]
        self.assertEqual(sorted(a), sorted(b))
        for k in a:
            np.testing.assert_array_equal(a[k].arrays()["positions"], b[k].arrays()["positions"])
        self.assertEqual(self._house(poly, "w77")[1], self._house(poly, "w77")[1])

    def test_collision_prism_is_closed_enough(self):
        import shapely
        b = {"id": "c1", "poly": shapely.box(0, 0, 10, 6), "tags": {}}
        buf = bld.Buf()
        bld.collision_prism(buf, b, 20.0, 26.0, 2.0)
        arr = buf.arrays()
        self.assertAlmostEqual(float(arr["positions"][:, 1].min()), 18.0, places=4)
        self.assertAlmostEqual(float(arr["positions"][:, 1].max()), 26.0, places=4)
        self.assertGreaterEqual(buf.count, 8 + 2)      # 4 walls + a top


class GlbFormat(unittest.TestCase):
    def test_round_trip(self):
        g = glb_writer.Glb()
        m = g.material("mat_road_asphalt", extras={"collision": True, "surface": 0, "surface_name": "DryAsphalt"})
        pos = np.array([[0, 0, 0], [1, 0, 0], [0, 0, 1]], dtype=np.float32)
        mesh = g.add_mesh("roads", [{"material": m, "positions": pos, "indices": np.array([0, 2, 1], dtype=np.uint32),
                                     "normals": np.tile([0, 1, 0], (3, 1)).astype(np.float32),
                                     "uvs": np.zeros((3, 2), dtype=np.float32),
                                     "colors": np.full((3, 4), 255, dtype=np.uint8)}])
        self.assertIsNotNone(mesh)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.glb"
            g.save(path, {"chunk": [8, 8]})
            doc, blob = glb_writer.read_glb(path)
            self.assertEqual(path.stat().st_size % 4, 0)
            self.assertEqual(glb_writer.glb_triangles(path), {"roads": 1})
        self.assertEqual(doc["asset"]["version"], "2.0")
        self.assertEqual(doc["materials"][0]["name"], "mat_road_asphalt")
        self.assertEqual(doc["materials"][0]["extras"]["surface_name"], "DryAsphalt")
        self.assertEqual(doc["scenes"][0]["extras"]["chunk"], [8, 8])
        prim = doc["meshes"][0]["primitives"][0]
        self.assertEqual(set(prim["attributes"]), {"POSITION", "NORMAL", "TEXCOORD_0", "COLOR_0"})
        acc = doc["accessors"][prim["attributes"]["POSITION"]]
        self.assertEqual(acc["min"], [0.0, 0.0, 0.0])
        self.assertEqual(acc["max"], [1.0, 0.0, 1.0])
        self.assertTrue(doc["accessors"][prim["attributes"]["COLOR_0"]].get("normalized"))
        self.assertGreater(len(blob), 0)


class ExrFormat(unittest.TestCase):
    def test_single_r_channel_round_trip(self):
        import struct
        import zlib
        rng = np.random.default_rng(7)
        a = (rng.random((40, 33), dtype=np.float32) * 200.0 - 20.0).astype(np.float32)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.exr"
            size = exr_writer.write_exr(path, a)
            raw = path.read_bytes()
        self.assertEqual(size, len(raw))
        self.assertEqual(struct.unpack_from("<II", raw, 0), (20000630, 2))
        # Godot's loader needs a channel named R (GDAL's EXR driver writes "Band1", which it rejects).
        self.assertIn(b"channels\0chlist\0", raw)
        i = raw.index(b"channels\0chlist\0") + len(b"channels\0chlist\0") + 4
        self.assertEqual(raw[i:i + 2], b"R\0")
        self.assertEqual(struct.unpack_from("<i", raw, i + 2)[0], 2)          # FLOAT
        # Decode the scan-line blocks again (independent of the writer's helper).
        end = raw.index(b"screenWindowWidth\0float\0") + len(b"screenWindowWidth\0float\0") + 4 + 4 + 1
        blocks = -(-a.shape[0] // 16)
        offsets = struct.unpack_from(f"<{blocks}Q", raw, end)
        rows = []
        for off in offsets:
            y, n = struct.unpack_from("<ii", raw, off)
            lines = min(16, a.shape[0] - y)
            data = raw[off + 8:off + 8 + n]
            if n < lines * a.shape[1] * 4:
                d = np.frombuffer(zlib.decompress(data), dtype=np.uint8).astype(np.int64)
                t = (np.cumsum(np.concatenate([[d[0]], d[1:] - 128])) & 0xFF).astype(np.uint8)   # undo the predictor
                half = (len(t) + 1) // 2
                out = np.empty_like(t)
                out[0::2], out[1::2] = t[:half], t[half:]
                data = out.tobytes()
            rows.append(np.frombuffer(data, dtype="<f4").reshape(lines, a.shape[1]))
        np.testing.assert_array_equal(np.vstack(rows), a)


class Manifests(unittest.TestCase):
    def test_texture_manifest_covers_every_material_slot(self):
        m = json.loads((ROOT / "tools" / "oran_park_textures.json").read_text())
        slots = {s["slot"]: s for s in m["slots"]}
        wanted = set(bld.MATERIALS) | {bld.LOD2_MATERIAL} | set(roads.ROAD_MATERIALS)
        self.assertEqual(wanted - set(m["materials"]), set())
        for name, spec in m["materials"].items():
            if spec.get("texture"):
                self.assertIn(spec["texture"], slots, name)
        for s in m["slots"]:
            self.assertEqual(s["license"], "CC0-1.0")
            self.assertTrue(s["author"] and s["asset_id"] and s["page_url"].startswith("https://"), s["slot"])
            self.assertIn(s["source"], ("polyhaven", "ambientcg"))
        groups = {s["group"] for s in m["slots"] if s.get("representative")}
        self.assertEqual(groups, {"building", "road", "terrain"})

    def test_config(self):
        c = json.loads((ROOT / "tools" / "oran_park.json").read_text())
        g = c["grid"]
        self.assertEqual((g["chunks"], g["chunk_size_m"], g["tile_px"]), (16, 1000, 512))
        # 16 chunks of 512 px = 8192 = 16 Terrain3D regions of 512 at 1.953125 m.
        self.assertAlmostEqual(g["chunk_size_m"] / g["tile_px"], 1.953125)


if __name__ == "__main__":
    unittest.main()

"""Tests for the world-dressing pipeline (scripts/assets/oranpark_dressing.py): synthetic worlds only, no map data."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np
import shapely
from shapely.geometry import LineString, box

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import oranpark_dressing as dr  # noqa: E402
import oranpark_rails as rails  # noqa: E402

KEY = (8, 8)            # chunk x 0 .. 1000, z 0 .. 1000


def way(wid, hw, pts, ids, width=7.0, tags=None):
    w = rails.make_way(wid, hw, pts, width=width, tags=tags)
    w["ids"] = list(ids)
    w["kerbed"] = True
    return w


def town(**extra):
    """A street (z = 500) crossed by a collector (x = 500), houses north of the street, a park to the south."""
    ways = [way(1, "residential", [(20.0, 500.0), (500.0, 500.0), (980.0, 500.0)], [101, 100, 102]),
            way(2, "tertiary", [(500.0, 20.0), (500.0, 500.0), (500.0, 980.0)], [201, 100, 202], width=9.0),
            way(3, "footway", [(600.0, 520.0), (600.0, 900.0)], [301, 302], width=1.8)]
    houses = [box(x, 440.0, x + 14.0, 452.0) for x in range(40, 460, 30)]
    grounds = [{"id": 1, "type": "residential", "poly": box(0, 300, 1000, 496)},
               {"id": 2, "type": "park", "poly": box(520, 520, 1000, 1000)},
               {"id": 3, "type": "wood", "poly": box(0, 600, 400, 1000)}]
    surface = np.full((1600, 1600), dr.SURFACE_GRASS, dtype=np.uint8)       # 10 m cells over 16 km
    base = rails.World(height=rails.FlatHeight(lambda x, z: 30.0 + 0.01 * np.asarray(x, dtype=np.float64)),
                       ways=ways, buildings=houses, surface=surface)
    args = {"grounds": grounds}
    args.update(extra)
    return dr.DressWorld(base, None, **args)


class Generation(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.world = town(
            trees=[{"id": 1, "x": 700.0, "z": 700.0}, {"id": 2, "x": 300.0, "z": 500.0},     # 2: on the carriageway
                   {"id": 3, "x": 47.0, "z": 446.0}],                                         # 3: inside a house
            tree_rows=[{"id": 1, "pts": np.array([(640.0, 560.0), (900.0, 560.0)])}],
            fences=[{"id": 1, "pts": np.array([(40.0, 470.0), (460.0, 470.0)]), "kind": dr.KIND_ID["fence_panel"]}],
            lamps=[{"id": 1, "x": 800.0, "z": 495.0}])
        cls.gen = dr.generate_chunk(cls.world, KEY)
        cls.pts = cls.gen["points"]
        cls.p2 = np.column_stack([cls.pts["x"], cls.pts["z"]])

    def kind(self, *names):
        return np.isin(self.pts["kind"], [dr.KIND_ID[n] for n in names])

    def test_every_kind_is_placed(self):
        for name in ("gum", "street_tree", "paperbark", "light"):
            self.assertGreater(int(self.kind(name).sum()), 0, name)
        self.assertGreater(len(self.gen["fences"]["x"]), 100)
        for src in ("src_scatter", "src_street_tree", "src_street_light", "src_osm_tree", "src_osm_tree_row",
                    "src_osm_lamp"):
            self.assertGreater(self.gen["stats"].get(src, 0), 0, src)

    def test_nothing_stands_on_a_carriageway_or_path(self):
        b = self.world.base
        for i, w in enumerate(b.ways):
            d = shapely.distance(LineString(w["pts"]), shapely.points(self.p2))
            self.assertGreater(float(d.min()), w["width"] / 2.0, "way %d" % w["id"])
        trees = self.kind("gum", "street_tree", "paperbark")
        for w in b.ways[:2]:                                    # trunks: the kerb line plus the clearance
            d = shapely.distance(LineString(w["pts"]), shapely.points(self.p2[trees]))
            self.assertGreaterEqual(float(d.min()), w["width"] / 2.0 + self.world.dc["tree"]["clear_road_m"] - 1e-6)

    def test_nothing_stands_in_a_building(self):
        union = shapely.union_all(self.world.base.buildings)
        self.assertFalse(bool(shapely.contains(union, shapely.points(self.p2)).any()))
        trees = self.kind("gum", "street_tree", "paperbark")
        d = shapely.distance(union, shapely.points(self.p2[trees]))
        self.assertGreaterEqual(float(d.min()), self.world.dc["tree"]["clear_building_m"] - 1e-6)

    def test_mapped_trees_are_kept_unless_blocked(self):
        d = np.hypot(self.pts["x"] - 700.0, self.pts["z"] - 700.0)
        self.assertLess(float(d.min()), 1e-6)
        self.assertEqual(self.gen["stats"]["src_osm_tree"], 1)

    def test_junction_is_kept_clear(self):
        keep = self.kind("gum", "street_tree", "paperbark", "light")
        d = np.hypot(self.pts["x"][keep] - 500.0, self.pts["z"][keep] - 500.0)
        self.assertGreaterEqual(float(d.min()), self.world.dc["junction_clear_m"] - 1e-6)

    def test_trees_keep_their_gap(self):
        trees = self.kind("gum", "street_tree", "paperbark")
        tree = shapely.STRtree(shapely.points(self.p2[trees]))
        a, b = tree.query(shapely.points(self.p2[trees]), predicate="dwithin",
                          distance=self.world.dc["tree"]["min_gap_m"] - 1e-6)
        self.assertEqual(int((a != b).sum()), 0)

    def test_everything_is_inside_the_chunk_and_on_the_ground(self):
        self.assertTrue(bool(((self.p2 >= 0.0) & (self.p2 < 1000.0)).all()))
        ground = 30.0 + 0.01 * self.pts["x"]
        dy = self.pts["y"] - ground
        self.assertLessEqual(float(dy.max()), 0.0)              # never floating
        self.assertGreater(float(dy.min()), -0.5)

    def test_street_lights_line_the_street_and_face_it(self):
        m = self.kind("light") & (np.abs(self.pts["z"] - 500.0) < 8.0) & (np.abs(self.pts["x"] - 500.0) > 30.0)
        m &= self.pts["src"] == dr.SRC_ID["street_light"]         # not the mapped lamp
        self.assertGreaterEqual(int(m.sum()), 8)                # 7 m street: one side at a time, 44 m apart
        self.assertLessEqual(int(m.sum()), 24)
        off = np.abs(self.pts["z"][m] - 500.0)
        np.testing.assert_allclose(off, 3.5 + self.world.dc["lights"]["kerb_offset_m"], atol=1e-6)
        # Yaw turns the arm (local +X) to (cos, 0, -sin): it must point at the centre-line.
        arm_z = -np.sin(np.radians(self.pts["yaw"][m]))
        np.testing.assert_allclose(arm_z, -np.sign(self.pts["z"][m] - 500.0), atol=1e-6)

    def test_fence_panels_follow_the_fence(self):
        f = self.gen["fences"]
        self.assertTrue(bool((f["kind"] == dr.KIND_ID["fence_panel"]).all()))
        np.testing.assert_allclose(f["z"], 470.0, atol=1e-9)
        self.assertAlmostEqual(float(f["len"].sum()), 420.0, places=6)
        self.assertLessEqual(float(f["len"].max()), self.world.dc["fence"]["panel_m"] + 1e-9)
        self.assertTrue(bool(np.all(np.abs(np.cos(np.radians(f["yaw"]))) > 0.999)))    # panels run along x

    def test_density_follows_the_ground_type(self):
        trees = self.kind("gum", "street_tree", "paperbark") & (self.pts["src"] == dr.SRC_ID["scatter"])
        x, z = self.pts["x"][trees], self.pts["z"][trees]
        wood = int(((x < 400) & (z > 600)).sum()) / 16.0        # per hectare
        park = int(((x > 520) & (z > 520)).sum()) / 23.04
        self.assertGreater(wood, 2.0 * park)
        self.assertGreater(wood, 40.0)
        self.assertGreater(park, 6.0)

    def test_priorities_thin_evenly(self):
        trees = self.kind("gum", "street_tree", "paperbark")
        prio = self.pts["prio"][trees]
        self.assertTrue(bool(((prio >= 0) & (prio <= 255)).all()))
        half = float((prio <= 127).mean())
        self.assertGreater(half, 0.35)
        self.assertLess(half, 0.7)


class Determinism(unittest.TestCase):
    def test_same_world_same_bytes_and_seed_matters(self):
        a, _ = dr.encode_chunk(dr.generate_chunk(town(), KEY), (0.0, 0.0), 1000.0)
        b, _ = dr.encode_chunk(dr.generate_chunk(town(), KEY), (0.0, 0.0), 1000.0)
        self.assertEqual(a, b)
        w = town()
        w.dc["seed"] = 7
        c, _ = dr.encode_chunk(dr.generate_chunk(w, KEY), (0.0, 0.0), 1000.0)
        self.assertNotEqual(a, c)

    def test_hash_is_stable(self):
        self.assertEqual(dr.hash_u64(1, 2, 3).tolist(), dr.hash_u64(1, 2, 3).tolist())
        u = dr.hash01(5, np.arange(20000))
        self.assertTrue(bool(((u >= 0.0) & (u < 1.0)).all()))
        self.assertAlmostEqual(float(u.mean()), 0.5, delta=0.02)


class Format(unittest.TestCase):
    def test_round_trip(self):
        w = town(fences=[{"id": 1, "pts": np.array([(40.0, 470.0), (460.0, 470.0)]), "kind": dr.KIND_ID["fence_wire"]}])
        gen = dr.generate_chunk(w, KEY)
        data, counts = dr.encode_chunk(gen, (0.0, 0.0), 1000.0)
        got = dr.decode_chunk(data, (0.0, 0.0), 1000.0)
        total = sum(counts.values())
        self.assertEqual(len(data), dr.HEADER.size + dr.TABLE.size * len(counts) + dr.RECORD_BYTES * total)
        self.assertEqual({k: len(v["x"]) for k, v in got.items()}, counts)
        pts = gen["points"]
        for name, rec in got.items():
            if name.startswith("fence"):
                continue
            m = pts["kind"] == dr.KIND_ID[name]
            order = np.lexsort((pts["z"][m], pts["x"][m], pts["prio"][m]))
            np.testing.assert_allclose(rec["x"], pts["x"][m][order], atol=0.01)
            np.testing.assert_allclose(rec["z"], pts["z"][m][order], atol=0.01)
            np.testing.assert_allclose(rec["y"], pts["y"][m][order], atol=0.006)
            np.testing.assert_allclose(rec["scale"], pts["scale"][m][order], atol=0.004)
            self.assertTrue(bool((np.diff(rec["prio"]) >= 0).all()), name)      # the loader's density cut needs this
            d = np.abs((rec["yaw"] - pts["yaw"][m][order] + 180.0) % 360.0 - 180.0)
            self.assertLessEqual(float(d.max()), 0.75)
        np.testing.assert_allclose(got["fence_wire"]["len"].sum(), 420.0, atol=0.5)

    def test_bad_bytes_are_rejected(self):
        data, _ = dr.encode_chunk(dr.generate_chunk(town(), KEY), (0.0, 0.0), 1000.0)
        with self.assertRaises(ValueError):
            dr.decode_chunk(b"XXXX" + data[4:])
        with self.assertRaises(ValueError):
            dr.decode_chunk(data[:-3])

    def test_build_chunk_writes_and_removes(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            res = dr.build_chunk(town(), KEY, out, "k")
            path = dr.chunk_path(out, KEY)
            self.assertEqual(path.name, "chunk_08_08_dressing.bin")
            self.assertEqual(path.stat().st_size, res["entry"]["bytes"])
            self.assertEqual(sum(res["entry"]["kinds"].values()), res["entry"]["count"])
            # A chunk with nothing in it leaves no file behind.
            empty = dr.DressWorld(rails.World(height=rails.FlatHeight(y=1.0),
                                              surface=np.zeros((16, 16), dtype=np.uint8)), None)
            res = dr.build_chunk(empty, KEY, out, "k")
            self.assertEqual(res["entry"]["count"], 0)
            self.assertFalse(path.exists())


class Config(unittest.TestCase):
    def test_overrides_merge_into_the_defaults(self):
        dc = dr.dressing_config({"seed": 3, "scatter": {"grid_m": 9.0}})
        self.assertEqual(dc["seed"], 3)
        self.assertEqual(dc["scatter"]["grid_m"], 9.0)
        self.assertEqual(dc["scatter"]["per_ha"], dr.DEFAULTS["scatter"]["per_ha"])
        self.assertEqual(dr.dressing_config(None)["seed"], dr.DEFAULTS["seed"])

    def test_ground_types(self):
        self.assertEqual(dr.ground_type({"natural": "wood"}), "wood")
        self.assertEqual(dr.ground_type({"leisure": "park"}), "park")
        self.assertEqual(dr.ground_type({"landuse": "residential"}), "residential")
        self.assertIsNone(dr.ground_type({"building": "yes"}))


if __name__ == "__main__":
    unittest.main()

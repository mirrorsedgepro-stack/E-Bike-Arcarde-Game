"""Tests for the grindable-rail pipeline (scripts/assets/oranpark_rails.py): synthetic worlds only, no map data."""
from __future__ import annotations

import json
import math
import re
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

import numpy as np
from shapely.geometry import Polygon, box

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
ROOT = HERE.parents[2]

import glb_writer  # noqa: E402
import oranpark_rails as rails  # noqa: E402


def slope_height(x, z):
    """10 m at x = 500, falling 0.5 m per metre toward +x (26.6 degrees)."""
    return 10.0 - 0.5 * (x - 500.0)


def read_prims(path: Path) -> tuple[dict, list[dict]]:
    """Decode every primitive of a GLB the way game/world/glb_geometry.gd does (plus the other attributes)."""
    doc, blob = glb_writer.read_glb(path)
    ctype = {5126: "<f4", 5125: "<u4", 5123: "<u2", 5121: "u1"}
    width = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}

    def acc(i):
        a = doc["accessors"][i]
        v = doc["bufferViews"][a["bufferView"]]
        n = a["count"] * width[a["type"]]
        arr = np.frombuffer(blob, dtype=ctype[a["componentType"]], count=n, offset=v.get("byteOffset", 0))
        return arr.reshape(a["count"], width[a["type"]]) if width[a["type"]] > 1 else arr

    out = []
    for mesh in doc["meshes"]:
        for p in mesh["primitives"]:
            row = {k: acc(i) for k, i in p["attributes"].items()}
            row["indices"] = acc(p["indices"]).astype(np.int64)
            row["material"] = doc["materials"][p["material"]]["name"] if "material" in p else None
            out.append(row)
    return doc, out


def winding_normals(p: dict) -> np.ndarray:
    t = p["POSITION"][p["indices"]].reshape(-1, 3, 3).astype(np.float64)
    return np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])


def signed_volume(pos: np.ndarray, idx: np.ndarray) -> float:
    t = pos[idx].reshape(-1, 3, 3).astype(np.float64)
    t = t - t.reshape(-1, 3).mean(axis=0)
    return float(np.einsum("ij,ij->i", t[:, 0], np.cross(t[:, 1], t[:, 2])).sum() / 6.0)


class Stairs(unittest.TestCase):
    def setUp(self):
        self.world = rails.World(height=rails.FlatHeight(slope_height))

    def test_handrails_follow_the_stair_slope_top_to_bottom(self):
        for pts in ([(500.0, 400.0), (508.0, 400.0)], [(508.0, 400.0), (500.0, 400.0)]):   # either way order
            st = Counter()
            got, body = rails.stair_feature(self.world, rails.make_way(7, "steps", pts), st)
            self.assertEqual([r["id"] for r in got], ["o_st_7_l", "o_st_7_r"])               # 2.0 m wide: no centre rail
            self.assertAlmostEqual(body["drop"], 4.0, places=6)
            rise = body["rise"]
            self.assertLessEqual(rise, 0.18 + 1e-9)
            self.assertAlmostEqual(rise * round(4.0 / rise), 4.0, places=6)
            for r in got:
                p = r["pts"]
                self.assertEqual(len(p), 2)
                self.assertAlmostEqual(p[0, 0], 500.0, places=6)                              # top first
                self.assertAlmostEqual(p[1, 0], 508.0, places=6)
                self.assertAlmostEqual(abs(p[0, 2] - 400.0), 1.0 - 0.06, places=6)            # width / 2 - inset
                # top of rail = nosing line (ground line + one riser) + 0.90 m
                self.assertAlmostEqual(p[0, 1], 10.0 + rise + 0.90, places=6)
                self.assertAlmostEqual(p[1, 1], 6.0 + rise + 0.90, places=6)
                self.assertAlmostEqual((p[1, 1] - p[0, 1]) / (p[1, 0] - p[0, 0]), -0.5, places=6)
                piece = rails.finish_rail(self.world, r)[0]
                self.assertEqual((piece["kind"], piece["tier"]), ("down", 4))                 # 26.6 degrees: steep
                self.assertEqual(piece["material"], "stainless")
            self.assertEqual(st["steps_built"], 1)
            self.assertEqual(st["steps_nearly_flat"], 0)

    def test_centre_rail_only_on_wide_stairs(self):
        got, _ = rails.stair_feature(self.world, rails.make_way(8, "steps", [(500, 400), (508, 400)], tags={"width": "3"}))
        self.assertEqual([r["id"] for r in got], ["o_st_8_l", "o_st_8_r", "o_st_8_c"])
        self.assertAlmostEqual(got[2]["pts"][0, 2], 400.0, places=6)
        got, _ = rails.stair_feature(self.world, rails.make_way(9, "steps", [(500, 400), (508, 400)], tags={"width": "2.2"}))
        self.assertEqual(len(got), 2)

    def test_flat_ground_gives_flat_stairs_not_invented_height(self):
        world = rails.World(height=rails.FlatHeight(y=20.0))
        st = Counter()
        got, body = rails.stair_feature(world, rails.make_way(5, "steps", [(500, 400), (506, 400)]), st)
        self.assertEqual(body["drop"], 0.0)
        self.assertEqual(st["steps_nearly_flat"], 1)
        piece = rails.finish_rail(world, got[0])[0]
        self.assertEqual((piece["kind"], piece["tier"]), ("flat", 2))
        self.assertAlmostEqual(piece["pts"][0, 1], 20.9, places=6)
        self.assertAlmostEqual(piece["pts"][1, 1], 20.9, places=6)

    def test_bent_stairs_are_one_kinked_rail(self):
        got, body = rails.stair_feature(self.world, rails.make_way(6, "steps", [(500, 400), (506, 400), (506, 408)]))
        piece = rails.finish_rail(self.world, got[0])[0]
        self.assertEqual(piece["kind"], "kinked")
        self.assertEqual(len(piece["pts"]), 3)
        self.assertGreaterEqual(piece["tier"], 4)

    def test_indoor_steps_and_escalators_are_skipped(self):
        for tags in ({"indoor": "yes"}, {"conveying": "yes"}, {"level": "0;1"}):
            got, body = rails.stair_feature(self.world, rails.make_way(4, "steps", [(500, 400), (508, 400)], tags=tags))
            self.assertEqual((got, body), ([], None))

    def test_stair_mesh_has_treads_and_a_collision_ramp(self):
        _, body = rails.stair_feature(self.world, rails.make_way(7, "steps", [(500, 400), (508, 400)]))
        m = rails.RailMesh((0.0, 0.0))
        rails.mesh_stairs(m, body)
        b = m.v["waxed_concrete"]
        pos, nrm, idx = np.vstack(b["p"]), np.vstack(b["n"]), np.concatenate(b["i"])
        n_steps = round(4.0 / body["rise"])
        self.assertEqual(len(idx) // 3, n_steps * 8)                 # tread + riser + two cheeks, two triangles each
        self.assertEqual(int((nrm[:, 1] > 0.99).sum()), n_steps * 4)  # the tread vertices look up
        self.assertGreaterEqual(pos[:, 1].min(), 6.0 - 0.21)
        self.assertLessEqual(pos[:, 1].max(), 10.0 + 0.03)
        cp, ci = np.vstack(m.cp), np.concatenate(m.ci)
        t = cp[ci].reshape(-1, 3, 3)
        up = np.cross(t[:, 1] - t[:, 0], t[:, 2] - t[:, 0])[:, 1]
        self.assertGreater(int((up > 1e-6).sum()), 0)                # the ramp surface faces up
        # the ramp top never drops below the ground line and stays within one riser of it
        top = t[up > 1e-6].reshape(-1, 3)
        ground = slope_height(np.clip(top[:, 0], 500.0, 508.0), 0.0)
        self.assertTrue((top[:, 1] >= ground - 0.03).all())
        self.assertTrue((top[:, 1] <= ground + body["rise"] + 0.03).all())


class Guardrails(unittest.TestCase):
    def test_bridge_edges_offset_and_height(self):
        world = rails.World(height=rails.FlatHeight(y=5.0),
                            ways=[rails.make_way(11, "secondary", [(300.0, 600.0), (360.0, 600.0)], width=7.0, bridge=True)])
        got = rails.way_guardrails(world, world.ways[0])
        self.assertEqual(sorted(r["id"] for r in got), ["p_br_11_l", "p_br_11_r"])
        for r in got:
            p = r["pts"]
            # carriageway half-width 3.5 + 0.6 m, top edge 0.72 m above the road surface
            np.testing.assert_allclose(np.abs(p[:, 2] - 600.0), 4.1, atol=1e-9)
            np.testing.assert_allclose(p[:, 1], 5.72, atol=1e-9)
            self.assertEqual((r["material"], r["style"], r["src"]), ("painted_steel", "wbeam", "procedural"))
            # traffic (the road, z = 600) is on the right of the stored direction
            d = p[-1, [0, 2]] - p[0, [0, 2]]
            right = np.array([-d[1], d[0]])
            self.assertGreater(float(right @ (np.array([330.0, 600.0]) - p[0, [0, 2]])), 0.0)
            piece = rails.finish_rail(world, r)[0]
            self.assertEqual((piece["kind"], piece["tier"]), ("guardrail", 2))
            self.assertEqual(len(piece["pts"]), 2)                           # straight: two points
            self.assertAlmostEqual(rails.polyline_length(piece["pts"][:, :3]), 60.0, places=6)

    def test_guardrail_follows_the_road_height(self):
        world = rails.World(height=rails.FlatHeight(slope_height),
                            ways=[rails.make_way(13, "primary", [(500.0, 600.0), (540.0, 600.0)], width=7.0)])
        r = rails.edge_guardrails(world, world.ways[0], 1, "t", "procedural", "curve")[0]
        np.testing.assert_allclose(r["pts"][:, 1], slope_height(r["pts"][:, 0], 0.0) + 0.72, atol=1e-9)
        np.testing.assert_allclose(r["pts"][:, 2], 604.1, atol=1e-9)

    def test_arterial_curve_gets_a_rail_on_the_outside_only(self):
        radius, cx, cz = 100.0, 400.0, 700.0
        ang = np.radians(np.linspace(0.0, 90.0, 46))
        arc = np.column_stack([cx + radius * np.cos(ang), cz + radius * np.sin(ang)])
        straight = [(200.0, 300.0), (400.0, 300.0)]
        world = rails.World(ways=[rails.make_way(21, "primary", arc, width=7.0), rails.make_way(22, "primary", straight, width=7.0),
                                  rails.make_way(23, "residential", arc + 300.0, width=7.0)])
        self.assertEqual(rails.way_guardrails(world, world.ways[1]), [])       # straight arterial: nothing
        self.assertEqual(rails.way_guardrails(world, world.ways[2]), [])       # tight but not arterial: nothing
        got = rails.way_guardrails(world, world.ways[0])
        self.assertEqual(len(got), 1)
        p = got[0]["pts"]
        r = np.hypot(p[:, 0] - cx, p[:, 2] - cz)
        np.testing.assert_allclose(r, radius + 3.5 + 0.6, atol=0.02)           # outside of the bend
        piece = rails.finish_rail(world, got[0])[0]
        self.assertEqual((piece["kind"], piece["tier"]), ("curved", 3))
        q = piece["pts"]
        self.assertLessEqual(float(rails.seg_lengths(q[:, :3]).max()), 2.0 + 1e-6)
        # chord error against the true circle <= 3 cm
        mid = (q[1:, [0, 2]] + q[:-1, [0, 2]]) / 2
        self.assertLess(float(np.abs(np.hypot(mid[:, 0] - cx, mid[:, 1] - cz) - (radius + 4.1)).max()), 0.03)
        self.assertGreater(rails.polyline_length(q[:, :3]), 100.0)

    def test_supplement_switches(self):
        way = rails.make_way(11, "secondary", [(300.0, 600.0), (360.0, 600.0)], width=7.0, bridge=True)
        world = rails.World({"supplement": {"bridge_edges": False}}, ways=[way])
        self.assertEqual(rails.way_guardrails(world, world.ways[0]), [])

    def test_rail_is_cut_where_another_road_crosses(self):
        world = rails.World(ways=[rails.make_way(11, "secondary", [(300.0, 600.0), (400.0, 600.0)], width=7.0, bridge=True),
                                  rails.make_way(12, "residential", [(350.0, 550.0), (350.0, 650.0)], width=6.0)])
        got = [r for r in rails.way_guardrails(world, world.ways[0]) if r["id"].startswith("p_br_11_l")]
        self.assertEqual(len(got), 2)
        for r in got:
            x = r["pts"][:, 0]
            self.assertTrue(((x < 350.0 - 3.3) | (x > 350.0 + 3.3)).all())

    def test_osm_guard_rail_faces_the_road(self):
        world = rails.World(height=rails.FlatHeight(y=3.0),
                            ways=[rails.make_way(31, "primary", [(300.0, 600.0), (360.0, 600.0)], width=7.0)],
                            guard_rails=[{"id": 99, "pts": np.array([[310.0, 605.0], [350.0, 605.0]])}])
        r = rails.osm_guard_rail(world, world.guard_rails[0])[0]
        self.assertEqual((r["id"], r["src"]), ("o_gr_99", "osm"))
        np.testing.assert_allclose(r["pts"][:, 1], 3.72, atol=1e-9)
        d = r["pts"][-1, [0, 2]] - r["pts"][0, [0, 2]]
        self.assertGreater(float(np.array([-d[1], d[0]]) @ np.array([0.0, -5.0])), 0.0)     # road is on the right


class Clearance(unittest.TestCase):
    def setUp(self):
        self.world = rails.World(
            ways=[rails.make_way(41, "residential", [(200.0, 500.0), (300.0, 500.0)], width=7.0),
                  rails.make_way(42, "service", [(250.0, 560.0), (250.0, 600.0)], width=3.0, tags={"service": "driveway"})],
            lanes=[np.array([[200.0, 498.25], [300.0, 498.25]]), np.array([[200.0, 430.0], [300.0, 430.0]])],      # (x, z)
            buildings=[box(400.0, 400.0, 420.0, 420.0)], water=[box(600.0, 600.0, 650.0, 650.0)],
            hero_sites=[{"id": "site", "aabb": [700.0, 700.0, 740.0, 730.0]}])
        self.into = np.array([0.0, 1.0])

    def place(self, x, z, kind="ledge"):
        st = Counter()
        r = rails.make_item(self.world, kind, (x, z), (x + 6.0, z), self.into, "p_lg_t_0", "procedural", stats=st)
        return r, st

    def test_clear_ground_is_accepted(self):
        r, st = self.place(500.0, 300.0)
        self.assertIsNotNone(r)
        self.assertEqual(sum(st.values()), 0)
        h = r["pts"][0, 1]
        self.assertTrue(0.45 <= h <= 0.60)
        self.assertAlmostEqual(rails.polyline_length(r["pts"][:, :3]), 6.0, places=6)

    def test_rejections(self):
        cases = {"lane": (240.0, 430.6),          # 0.6 m from a lane centre-line
                 "road": (240.0, 502.0),          # inside the carriageway
                 "building": (398.0, 420.8),      # 0.8 m from a footprint
                 "driveway": (247.0, 570.0),      # across a driveway
                 "water": (610.0, 610.0),
                 "pad": (60.0, 180.0),            # 7.5 m outside the pump-track rectangle: inside its 12 m margin
                 "hero": (690.0, 739.0)}          # hero-site AABB + 10 m
        for why, (x, z) in cases.items():
            r, st = self.place(x, z)
            self.assertIsNone(r, why)
            got = [k for k in st if k.startswith("item_rejected_")]
            want = {"lane": "lane", "road": "road", "building": "building", "driveway": "driveway", "water": "water",
                    "pad": "pad", "hero": "pad"}[why]
            self.assertEqual(got, [f"item_rejected_{want}"], why)

    def test_just_outside_the_margins_is_accepted(self):
        self.assertIsNotNone(self.place(240.0, 431.1)[0])       # 1.1 m from the lane
        self.assertIsNotNone(self.place(398.0, 421.1)[0])       # 1.1 m from the footprint
        self.assertIsNotNone(self.place(690.0, 740.6)[0])       # 0.6 m outside the hero pad + 10 m

    def test_items_never_straddle_a_chunk_border(self):
        r, st = self.place(-3.0, 300.0)                          # x = -3 .. 3 crosses x = 0
        self.assertIsNone(r)
        self.assertEqual(st["item_rejected_chunk_border"], 1)

    def test_uneven_or_steep_ground_is_rejected(self):
        world = rails.World(height=rails.FlatHeight(slope_height))
        st = Counter()
        self.assertIsNone(rails.make_item(world, "ledge", (500.0, 300.0), (506.0, 300.0), self.into, "x", "procedural", stats=st))
        self.assertEqual(st["item_rejected_slope"], 1)

    def test_ledge_left_convention(self):
        for into in ((0.0, 1.0), (0.0, -1.0), (1.0, 0.0)):
            a, b = ((500.0, 300.0), (506.0, 300.0)) if into[0] == 0.0 else ((500.0, 300.0), (500.0, 306.0))
            r = rails.make_item(self.world, "ledge", a, b, np.array(into), "p_lg_t_1", "procedural")
            p = r["pts"]
            # the body is on the LEFT of a -> b seen from above: left = (dz, -dx)
            d = p[1, [0, 2]] - p[0, [0, 2]]
            left = np.array([d[1], -d[0]]) / np.hypot(*d)
            np.testing.assert_allclose(left, into, atol=1e-9)
            np.testing.assert_allclose(rails.left_of(p[0, :3], p[1, :3]), into, atol=1e-9)
            m = rails.RailMesh((0.0, 0.0))
            rails.mesh_ledge(m, rails.finish_rail(self.world, r)[0])
            cp, ci = np.vstack(m.cp), np.concatenate(m.ci)
            centre = cp[:, [0, 2]].mean(axis=0)
            self.assertAlmostEqual(float((centre - p[0, [0, 2]]) @ left), 0.25, places=6)      # 0.5 m wide body
            self.assertEqual(len(ci) // 3, 10)
            self.assertGreater(signed_volume(cp, ci), 0.0)                                      # outward, CCW
            self.assertAlmostEqual(cp[:, 1].max(), p[:, 1].max(), places=6)
            self.assertAlmostEqual(cp[:, 1].min(), -0.2, places=6)                              # down to T - 0.2


class Placement(unittest.TestCase):
    def world(self, rc=None):
        park = {"id": "w500", "type": "park", "name": "Test Park", "poly": box(100.0, 200.0, 400.0, 400.0)}
        return rails.World(rc, areas=[park],
                           ways=[rails.make_way(51, "footway", [(100.0, 300.0), (400.0, 300.0)], width=1.8)],
                           lanes=[np.array([[100.0, 300.0], [400.0, 300.0]])])

    def test_park_items_run_parallel_to_the_path(self):
        world = self.world()
        st = Counter()
        items = rails.area_items(world, world.areas[0], st)
        self.assertGreaterEqual(len(items), 4)
        self.assertLessEqual(len(items), world.rc["ledges"]["max_per_area"])
        kinds = Counter(it["style"] for it in items)
        self.assertGreater(kinds["ledge"], 0)
        self.assertGreater(kinds["bench"], 0)
        for it in items:
            p = it["pts"]
            self.assertTrue(it["id"].startswith("p_lg_w500_") or it["id"].startswith("p_bn_w500_"))
            self.assertAlmostEqual(p[0, 2], p[1, 2], places=6)                      # parallel to the path (z = 300)
            gap = abs(p[0, 2] - 300.0) - 0.9                                        # from the path edge
            self.assertTrue(1.2 - 1e-6 <= gap <= 2.0 + 1e-6, gap)
            length = abs(p[1, 0] - p[0, 0])
            if it["style"] == "ledge":
                self.assertTrue(4.0 <= length <= 12.0)
                self.assertTrue(0.45 <= p[0, 1] <= 0.60)
                body_z = (p[0, 2] - 300.0) * rails.left_of(p[0, :3], p[1, :3])[1]   # body away from the path
                self.assertGreater(body_z, 0.0)
            else:
                self.assertAlmostEqual(length, 1.8, places=6)
                self.assertAlmostEqual(p[0, 1], 0.45, places=6)
            piece = rails.finish_rail(world, it)[0]
            self.assertEqual((piece["kind"], piece["tier"]), ("ledge", 1) if it["style"] == "ledge" else ("flat", 1))

    def test_switched_off(self):
        world = self.world({"supplement": {"park_ledges": False, "park_benches": False}})
        self.assertEqual(rails.area_items(world, world.areas[0]), [])
        world = self.world({"supplement": {"park_benches": False}})
        self.assertEqual({it["style"] for it in rails.area_items(world, world.areas[0])}, {"ledge"})

    def test_osm_bench_is_moved_clear_of_the_path(self):
        world = rails.World(ways=[rails.make_way(51, "footway", [(100.0, 300.0), (400.0, 300.0)], width=1.8)],
                            lanes=[np.array([[100.0, 300.0], [400.0, 300.0]])],
                            benches=[{"id": 77, "x": 250.0, "z": 300.6, "direction": None}])
        r = rails.osm_bench(world, world.benches[0])
        self.assertEqual((r["id"], r["src"], r["material"]), ("o_bn_77", "osm", "stainless"))
        self.assertAlmostEqual(abs(r["pts"][0, 0] - r["pts"][1, 0]), 1.8, places=6)
        self.assertGreaterEqual(r["pts"][0, 2], 300.0 + 0.9 + 1.2)               # 1.2 m off the path edge, same side


class ChunkFiles(unittest.TestCase):
    """One synthetic chunk (8, 8) with every generator, written twice."""

    @classmethod
    def setUpClass(cls):
        park = {"id": "w500", "type": "park", "name": "Test Park", "poly": box(100.0, 200.0, 400.0, 400.0)}
        ang = np.radians(np.linspace(0.0, 90.0, 46))
        arc = np.column_stack([600.0 + 100.0 * np.cos(ang), 600.0 + 100.0 * np.sin(ang)])
        cls.mk = lambda: rails.World(
            # gentle everywhere, a 40 % bank (south of z = 800, x 430 .. 500) under the two staircases
            height=rails.FlatHeight(lambda x, z: 50.0 + 0.01 * x - 0.4 * np.maximum(z - 800.0, 0.0) * ((x > 430.0) & (x < 500.0))),
            areas=[park],
            ways=[rails.make_way(51, "footway", [(100.0, 300.0), (400.0, 300.0)], width=1.8),
                  rails.make_way(61, "steps", [(450.0, 802.0), (450.0, 812.0)]),
                  rails.make_way(62, "steps", [(480.0, 795.0), (480.0, 806.0), (486.0, 812.0)], tags={"width": "3"}),
                  rails.make_way(71, "secondary", [(-60.0, 900.0), (80.0, 900.0)], width=7.0, bridge=True),
                  rails.make_way(72, "primary", arc, width=7.0)],
            lanes=[np.array([[100.0, 300.0], [400.0, 300.0]])],
            benches=[{"id": 77, "x": 250.0, "z": 150.0, "direction": "90"}],
            guard_rails=[{"id": 99, "pts": np.array([[810.0, 100.0], [850.0, 100.0]])}])
        cls.tmp = tempfile.TemporaryDirectory()
        cls.dirs = [Path(cls.tmp.name) / "a", Path(cls.tmp.name) / "b"]
        cls.results = [rails.build_chunk(cls.mk(), (8, 8), d) for d in cls.dirs]
        cls.doc = json.loads((cls.dirs[0] / "chunk_08_08_rails.json").read_text())

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_two_runs_are_byte_identical(self):
        names = sorted(str(p.relative_to(self.dirs[0])) for p in self.dirs[0].rglob("*") if p.is_file())
        self.assertEqual(names, ["chunk_08_08_rails.glb", "chunk_08_08_rails.json", "col/.gdignore",
                                 "col/chunk_08_08_rails_col.glb"])
        for n in names:
            self.assertEqual((self.dirs[0] / n).read_bytes(), (self.dirs[1] / n).read_bytes(), n)
        self.assertEqual(self.results[0], self.results[1])

    def test_json_schema(self):
        raw = (self.dirs[0] / "chunk_08_08_rails.json").read_text()
        self.assertNotIn(" ", raw)                                          # compact, no whitespace
        doc = self.doc
        self.assertEqual(list(doc), ["schema", "chunk", "rails"])
        self.assertEqual((doc["schema"], doc["chunk"]), (1, [8, 8]))
        self.assertEqual(rails.validate_chunk_doc(doc), [])
        ids = [r["rail_id"] for r in doc["rails"]]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(ids, sorted(ids))
        kinds, mats, gens = Counter(), Counter(), Counter()
        for r in doc["rails"]:
            self.assertEqual(list(r), ["rail_id", "material_type", "difficulty_tier", "kind", "curve_points"])
            self.assertTrue(re.fullmatch(r"[a-z0-9_]{1,40}", r["rail_id"]), r["rail_id"])
            self.assertIn(r["material_type"], ("stainless", "painted_steel", "waxed_concrete"))
            self.assertIn(r["kind"], ("flat", "down", "kinked", "curved", "ledge", "guardrail"))
            self.assertIn(r["difficulty_tier"], (1, 2, 3, 4, 5))
            pts = np.array(r["curve_points"])
            self.assertGreaterEqual(len(pts), 2)
            self.assertEqual(pts.shape[1], 3)
            np.testing.assert_array_equal(pts, np.round(pts, 2))            # two decimals
            self.assertTrue((pts[:, [0, 2]] >= -0.01).all() and (pts[:, [0, 2]] <= 1000.01).all(), r["rail_id"])
            length = rails.polyline_length(pts)
            self.assertGreaterEqual(length, 1.78 if "_bn_" in r["rail_id"] else 2.48, r["rail_id"])
            kinds[r["kind"]] += 1
            mats[r["material_type"]] += 1
            gens[r["rail_id"][:4]] += 1
        self.assertEqual(set(kinds), {"flat", "down", "kinked", "curved", "ledge", "guardrail"})
        self.assertEqual(set(mats), {"stainless", "painted_steel", "waxed_concrete"})
        self.assertEqual(set(gens), {"o_st", "o_gr", "o_bn", "p_br", "p_ac", "p_lg", "p_bn"})
        self.assertEqual(gens["o_st"], 5)                                   # 2 + 3 (the 3 m wide stairs get a centre rail)
        e = self.results[0]["entry"]
        self.assertEqual(e["rails"], len(doc["rails"]))
        self.assertEqual(e["json_bytes"], len(raw.encode()))
        self.assertEqual(e["stairs"], 2)

    def test_validator_catches_bad_documents(self):
        good = self.doc["rails"][0]
        for patch, word in (({"rail_id": "Bad-Id"}, "rail_id"), ({"material_type": "wood"}, "material_type"),
                            ({"kind": "loop"}, "kind"), ({"difficulty_tier": 6}, "difficulty_tier"),
                            ({"curve_points": [[0, 0, 0]]}, "curve_points"), ({"extra": 1}, "unknown keys"),
                            ({"rail_id": "x" * 41}, "rail_id")):
            err = rails.validate_rail(dict(good, **patch))
            self.assertTrue(any(word in e for e in err), (patch, err))
        dup = {"schema": 1, "chunk": [8, 8], "rails": [good, good]}
        self.assertTrue(any("duplicate" in e for e in rails.validate_chunk_doc(dup)))
        far = dict(good, curve_points=[[1500.0, 0.0, 10.0], [1510.0, 0.0, 10.0]])
        self.assertTrue(any("outside the chunk" in e for e in rails.validate_chunk_doc({"schema": 1, "chunk": [8, 8], "rails": [far]})))
        short = dict(good, curve_points=[[10.0, 0.0, 10.0], [11.0, 0.0, 10.0]])
        self.assertTrue(any("shorter" in e for e in rails.validate_chunk_doc({"schema": 1, "chunk": [8, 8], "rails": [short]})))

    def test_bridge_rail_is_clipped_at_the_chunk_border(self):
        # the bridge runs x = -60 .. 80: chunk (8, 8) keeps x >= 0, the piece ids carry a suffix
        mine = [r for r in self.doc["rails"] if r["rail_id"].startswith("p_br_71_")]
        self.assertEqual(sorted(r["rail_id"] for r in mine), ["p_br_71_l_2", "p_br_71_r_1"])
        for r in mine:
            xs = sorted(p[0] for p in r["curve_points"])
            self.assertEqual((xs[0], xs[-1]), (0.0, 80.0))
        other = rails.generate_chunk(self.mk.__func__(), (7, 8))
        self.assertEqual(sorted(p["id"] for p in other["pieces"]), ["p_br_71_l_1", "p_br_71_r_2"])
        for p in other["pieces"]:
            self.assertEqual((p["pts"][:, 0].min(), p["pts"][:, 0].max()), (-60.0, 0.0))

    def test_visual_glb(self):
        doc, prims = read_prims(self.dirs[0] / "chunk_08_08_rails.glb")
        self.assertEqual([n["name"] for n in doc["nodes"]], ["rails"])
        self.assertEqual(len(doc["meshes"]), 1)
        self.assertNotIn("translation", doc["nodes"][0])
        self.assertEqual([m["name"] for m in doc["materials"]],
                         ["mat_rail_stainless", "mat_rail_painted_steel", "mat_rail_waxed_concrete"])
        self.assertLessEqual(len(prims), 3)
        total = 0
        for p in prims:
            self.assertEqual(set(p) - {"indices", "material"}, {"POSITION", "NORMAL", "TEXCOORD_0", "COLOR_0"})
            c = p["COLOR_0"]
            self.assertEqual(c.dtype, np.uint8)
            self.assertTrue((c[:, 1] == 255).all() and (c[:, 2] == 0).all() and (c[:, 3] == 255).all())
            self.assertTrue((c[:, 0] == 255).any() and (c[:, 0] == 0).any())
            self.assertTrue(np.isfinite(p["POSITION"]).all())
            # chunk-local x / z, absolute heights
            self.assertTrue((p["POSITION"][:, [0, 2]] > -2.0).all() and (p["POSITION"][:, [0, 2]] < 1002.0).all())
            self.assertGreater(p["POSITION"][:, 1].min(), 5.0)
            np.testing.assert_allclose(np.linalg.norm(p["NORMAL"], axis=1), 1.0, atol=1e-4)
            # counter-clockwise winding agrees with the stored normals
            fn = winding_normals(p)
            vn = p["NORMAL"][p["indices"]].reshape(-1, 3, 3).mean(axis=1)
            ok = np.linalg.norm(fn, axis=1) > 1e-9
            self.assertTrue(((fn[ok] * vn[ok]).sum(axis=1) > 0.0).all(), p["material"])
            total += len(p["indices"]) // 3
        self.assertEqual(total, self.results[0]["entry"]["tris"])
        self.assertEqual(self.results[0]["entry"]["surfaces"], 3)

    def test_wear_mask_sits_on_the_grind_edge(self):
        _, prims = read_prims(self.dirs[0] / "chunk_08_08_rails.glb")
        by = {p["material"]: p for p in prims}
        # ledges: every masked vertex is on the top face or the top 4 cm of the free face, within 8 cm of the edge
        ledges = [r for r in self.doc["rails"] if r["kind"] == "ledge"]
        p = by["mat_rail_waxed_concrete"]
        hot = p["POSITION"][p["COLOR_0"][:, 0] == 255].astype(np.float64)
        self.assertGreater(len(hot), 0)
        for v in hot:
            best = 9.0
            for r in ledges:
                a, b = np.array(r["curve_points"][0]), np.array(r["curve_points"][1])
                t = np.clip(((v - a) @ (b - a)) / ((b - a) @ (b - a)), 0.0, 1.0)
                best = min(best, float(np.linalg.norm(v - (a + (b - a) * t))))
            self.assertLess(best, 0.09)
        # tubes: the masked vertices are the top line of a tube, i.e. on the spline itself
        tubes = [r for r in self.doc["rails"] if r["material_type"] == "stainless"]
        p = by["mat_rail_stainless"]
        hot = p["POSITION"][p["COLOR_0"][:, 0] == 255].astype(np.float64)
        self.assertGreater(len(hot), 0)
        for v in hot[:: max(1, len(hot) // 60)]:
            best = 9.0
            for r in tubes:
                q = np.array(r["curve_points"])
                for a, b in zip(q[:-1], q[1:]):
                    t = np.clip(((v - a) @ (b - a)) / ((b - a) @ (b - a)), 0.0, 1.0)
                    best = min(best, float(np.linalg.norm(v - (a + (b - a) * t))))
            self.assertLess(best, 0.02)
        # W-beam: the masked vertices are the 3 cm top lip, at the spline height
        p = by["mat_rail_painted_steel"]
        hot = p["POSITION"][p["COLOR_0"][:, 0] == 255].astype(np.float64)
        beams = [r for r in self.doc["rails"] if r["material_type"] == "painted_steel"]
        for v in hot[:: max(1, len(hot) // 60)]:
            best = 9.0
            for r in beams:
                q = np.array(r["curve_points"])
                for a, b in zip(q[:-1], q[1:]):
                    t = np.clip(((v - a) @ (b - a)) / ((b - a) @ (b - a)), 0.0, 1.0)
                    best = min(best, float(np.linalg.norm(v - (a + (b - a) * t))))
            self.assertLess(best, 0.03)

    def test_geometry_sits_on_the_ground(self):
        world = self.mk.__func__()
        _, prims = read_prims(self.dirs[0] / "chunk_08_08_rails.glb")
        for p in prims:
            pos = p["POSITION"].astype(np.float64)
            ground = world.y(pos[:, [0, 2]])
            self.assertLess(float((pos[:, 1] - ground).min()), 0.0, p["material"])     # something reaches into the ground
            self.assertGreater(float((pos[:, 1] - ground).min()), -1.7)
            self.assertLess(float((pos[:, 1] - ground).max()), 1.6)

    def test_collision_glb_is_positions_and_indices_only(self):
        path = self.dirs[0] / "col" / "chunk_08_08_rails_col.glb"
        self.assertEqual((self.dirs[0] / "col" / ".gdignore").read_bytes(), b"")
        doc, prims = read_prims(path)
        # what game/world/glb_geometry.gd supports: one buffer, float32 VEC3, u16 / u32 indices, triangles, no transforms
        self.assertEqual(len(doc["buffers"]), 1)
        self.assertFalse(doc.get("materials"))
        self.assertEqual(len(prims), 1)
        prim = doc["meshes"][0]["primitives"][0]
        self.assertEqual(set(prim["attributes"]), {"POSITION"})
        self.assertEqual(prim["mode"], 4)
        self.assertNotIn("material", prim)
        pa, ia = doc["accessors"][prim["attributes"]["POSITION"]], doc["accessors"][prim["indices"]]
        self.assertEqual((pa["componentType"], pa["type"]), (5126, "VEC3"))
        self.assertIn(ia["componentType"], (5123, 5125))
        self.assertNotIn("byteStride", doc["bufferViews"][pa["bufferView"]])
        for n in doc["nodes"]:
            self.assertFalse({"translation", "rotation", "scale", "matrix"} & set(n))
        p = prims[0]
        self.assertEqual(len(p["indices"]) % 3, 0)
        self.assertLess(int(p["indices"].max()), len(p["POSITION"]))
        self.assertEqual(len(p["indices"]) // 3, self.results[0]["entry"]["col_tris"])
        self.assertTrue(np.isfinite(p["POSITION"]).all())
        self.assertTrue((np.linalg.norm(winding_normals(p), axis=1) > 1e-9).all())      # no degenerate triangles
        # no collision for handrail tubes: nothing reaches the height of the stair rails (ground + 0.9)
        world = self.mk.__func__()
        pos = p["POSITION"].astype(np.float64)
        self.assertLess(float((pos[:, 1] - world.y(pos[:, [0, 2]])).max()), 0.75)

    def test_empty_chunk_still_gets_a_json(self):
        with tempfile.TemporaryDirectory() as d:
            res = rails.build_chunk(self.mk.__func__(), (2, 2), Path(d))
            self.assertEqual(json.loads((Path(d) / "chunk_02_02_rails.json").read_text()),
                             {"schema": 1, "chunk": [2, 2], "rails": []})
            self.assertFalse((Path(d) / "chunk_02_02_rails.glb").exists())
            self.assertFalse((Path(d) / "col" / "chunk_02_02_rails_col.glb").exists())
            self.assertEqual((res["entry"]["rails"], res["entry"]["tris"], res["entry"]["col_tris"]), (0, 0, 0))


class Clipping(unittest.TestCase):
    def test_split_at_chunk_borders(self):
        world = rails.World()
        p = np.array([[-10.0, 5.0, 985.0, 4.0], [10.0, 7.0, 1005.0, 6.0]])
        parts = rails.split_at_chunks(world, p)
        self.assertEqual([k for k, _ in parts], [(7, 8), (8, 8), (8, 9)])       # x = 0, then z = 1000
        parts = rails.split_at_chunks(world, np.array([[-10.0, 5.0, 500.0, 4.0], [30.0, 9.0, 500.0, 8.0]]))
        self.assertEqual([k for k, _ in parts], [(7, 8), (8, 8)])
        a, b = parts[0][1], parts[1][1]
        np.testing.assert_allclose(a[-1], [0.0, 6.0, 500.0, 5.0])               # exactly on the border, interpolated
        np.testing.assert_allclose(b[0], a[-1])

    def test_short_pieces_are_dropped_and_ids_get_a_suffix(self):
        world = rails.World()
        r = rails._rail("p_br_1_l", "procedural", "bridge", "wbeam", "painted_steel",
                        np.array([[-1.0, 5.0, 500.0, 4.0], [30.0, 5.0, 500.0, 4.0]]))
        pieces = rails.finish_rail(world, r)
        self.assertEqual([(p["id"], p["key"]) for p in pieces], [("p_br_1_l_2", (8, 8))])   # the 1 m stub is gone
        r["pts"] = np.array([[10.0, 5.0, 500.0, 4.0], [30.0, 5.0, 500.0, 4.0]])
        self.assertEqual([p["id"] for p in rails.finish_rail(world, r)], ["p_br_1_l"])      # not split: no suffix
        r["pts"] = np.array([[7990.0, 5.0, 500.0, 4.0], [8030.0, 5.0, 500.0, 4.0]])
        self.assertEqual([p["key"] for p in rails.finish_rail(world, r)], [(15, 8)])         # outside the world: dropped

    def test_simplify_keeps_curves_within_tolerance(self):
        ang = np.radians(np.linspace(0, 90, 181))
        p = np.column_stack([50 * np.cos(ang), np.zeros(181), 50 * np.sin(ang), np.zeros(181)])
        q = rails.simplify(p, 0.03, 2.0)
        self.assertLess(len(q), len(p))
        self.assertLessEqual(float(rails.seg_lengths(q[:, :3]).max()), 2.0 + 1e-9)
        mid = (q[1:, [0, 2]] + q[:-1, [0, 2]]) / 2
        self.assertLess(float((50.0 - np.hypot(mid[:, 0], mid[:, 1])).max()), 0.03)
        line = np.column_stack([np.linspace(0, 40, 21), np.full(21, 3.0), np.zeros(21), np.zeros(21)])
        self.assertEqual(len(rails.simplify(line, 0.03)), 2)


class HeroMerge(unittest.TestCase):
    SAMPLE = {"schema": 1, "rails": [
        {"rail_id": "hero_pump_plaza_r01", "material_type": "stainless", "difficulty_tier": 2, "kind": "flat",
         "spot_id": "pump_plaza", "curve_points": [[-4.0, 100.5, 90.0], [8.0, 100.5, 90.0]]},
        {"rail_id": "hero_pump_plaza_l02", "material_type": "waxed_concrete", "difficulty_tier": 1, "kind": "ledge",
         "spot_id": "pump_plaza", "curve_points": [[30.0, 100.4, 95.0], [36.0, 100.4, 95.0], [36.0, 100.4, 99.0]]},
        {"rail_id": "hero_deco_01", "material_type": "painted_steel", "difficulty_tier": 3, "kind": "curved",
         "curve_points": [[-30.0, 100.0, 95.0], [-24.0, 100.0, 96.0]]}]}

    def test_hero_rails_go_unsplit_into_the_chunk_of_their_midpoint(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "hero_rails.json"
            path.write_text(json.dumps(self.SAMPLE))
            hero = rails.load_hero(path)
            self.assertEqual({k: [r["rail_id"] for r in v] for k, v in hero.items()},
                             {(8, 8): ["hero_pump_plaza_r01", "hero_pump_plaza_l02"], (7, 8): ["hero_deco_01"]})
            # r01 crosses x = 0 (midpoint x = 2): it stays whole, with its points untouched
            self.assertEqual(hero[(8, 8)][0]["curve_points"], self.SAMPLE["rails"][0]["curve_points"])
            world = rails.World()
            res = rails.build_chunk(world, (8, 8), Path(d) / "out", hero)
            doc = json.loads((Path(d) / "out" / "chunk_08_08_rails.json").read_text())
            self.assertEqual([r["rail_id"] for r in doc["rails"]], ["hero_pump_plaza_l02", "hero_pump_plaza_r01"])
            self.assertEqual(doc["rails"][1], self.SAMPLE["rails"][0])
            self.assertEqual(rails.validate_chunk_doc(doc), [])                  # hero rails may leave the chunk
            # no visuals and no collision for hero rails: the Godot prefab draws them
            self.assertFalse((Path(d) / "out" / "chunk_08_08_rails.glb").exists())
            self.assertFalse((Path(d) / "out" / "col" / "chunk_08_08_rails_col.glb").exists())
            self.assertEqual((res["entry"]["rails"], res["entry"]["tris"], res["entry"]["col_tris"]), (2, 0, 0))
            rails.build_chunk(world, (7, 8), Path(d) / "out", hero)
            totals, spots = rails.collect_totals(Path(d) / "out", [(7, 8), (8, 8)])
            self.assertEqual(totals["by_source"], {"hero": 3})
            self.assertEqual([s["rail_id"] for s in spots], ["hero_pump_plaza_l02", "hero_pump_plaza_r01"])   # with a spot_id
            s = spots[1]
            self.assertEqual(s, {"spot_id": "pump_plaza", "rail_id": "hero_pump_plaza_r01", "chunk": [8, 8], "length_m": 12.0,
                                 "material_type": "stainless", "kind": "flat", "difficulty_tier": 2, "mid": [2.0, 100.5, 90.0]})
            self.assertEqual(spots[0]["length_m"], 10.0)
            self.assertEqual(spots[0]["mid"], [35.0, 100.4, 95.0])

    def test_missing_file_and_bad_rails(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(rails.load_hero(Path(d) / "nope.json"), {})
            bad = {"schema": 1, "rails": [dict(self.SAMPLE["rails"][0], rail_id="o_not_hero")]}
            (Path(d) / "h.json").write_text(json.dumps(bad))
            with self.assertRaises(ValueError):
                rails.load_hero(Path(d) / "h.json")


class Sites(unittest.TestCase):
    def test_rotated_rect_matches_godot_yaw(self):
        # Basis(Vector3.UP, 90 degrees) maps local +X to world -Z.
        c = rails.rotated_rect(10.0, 20.0, 90.0, 60.0, 40.0)
        self.assertAlmostEqual(c[:, 0].max() - c[:, 0].min(), 40.0, places=6)
        self.assertAlmostEqual(c[:, 1].max() - c[:, 1].min(), 60.0, places=6)
        east = rails.rotated_rect(0.0, 0.0, 90.0, 2.0, 0.0)          # the two ends of the local X axis
        np.testing.assert_allclose(east[1], [0.0, -1.0], atol=1e-9)
        c = rails.rotated_rect(0.0, 0.0, 30.0, 80.0, 24.0)
        self.assertAlmostEqual(Polygon(c).area, 80.0 * 24.0, places=6)

    def test_config_and_site_file(self):
        cfg = json.loads((ROOT / "tools" / "oran_park.json").read_text())
        rc = rails.rails_config(cfg["rails"])
        for k in ("arterial_curve_guardrails", "bridge_edges", "park_ledges", "park_benches", "arterial_curve_radius_m",
                  "arterial_curve_min_length_m"):
            self.assertIn(k, cfg["rails"]["supplement"])
        self.assertEqual({k["id"] for k in rc["keep_out"]}, {"pump_track", "race_circuit", "mx_track"})
        self.assertEqual(rails.rails_config({"supplement": {"bridge_edges": False}})["supplement"]["park_ledges"], True)
        sites = ROOT / rc["hero_sites"]
        if not sites.is_file():
            self.skipTest("hero_sites.json not written yet")
        doc = json.loads(sites.read_text())
        self.assertEqual(doc["schema"], 1)
        want = {"pump_plaza": (1, [44.0, 30.0]), "town_podium": (2, [60.0, 40.0]), "industrial_dock": (3, [90.0, 30.0]),
                "overpass_flow": (4, [80.0, 24.0]), "race_pits": (5, [70.0, 20.0]), "mx_deck": (5, [60.0, 20.0])}
        self.assertEqual({s["id"]: (s["zone"], s["size"]) for s in doc["sites"]}, want)
        boxes = []
        for s in doc["sites"]:
            for k in ("title", "locality", "origin", "yaw_deg", "aabb", "chunk", "natural_y", "relief_m",
                      "nearest_building_m", "nearest_lane_m", "notes"):
                self.assertIn(k, s)
            c = rails.rotated_rect(*s["origin"], s["yaw_deg"], *s["size"])
            np.testing.assert_allclose([c[:, 0].min(), c[:, 1].min(), c[:, 0].max(), c[:, 1].max()], s["aabb"], atol=0.011)
            self.assertEqual(s["chunk"], [math.floor((s["origin"][0] + 8000) / 1000), math.floor((s["origin"][1] + 8000) / 1000)])
            b = box(*s["aabb"]).buffer(10.0, join_style="mitre")
            for k in rc["keep_out"]:                                  # clear of the venue rectangles grown by 4 m
                self.assertFalse(b.intersects(box(*k["rect"]).buffer(4.0, join_style="mitre")), (s["id"], k["id"]))
            for o in boxes:
                self.assertFalse(b.intersects(o), s["id"])
            boxes.append(b)


if __name__ == "__main__":
    unittest.main()

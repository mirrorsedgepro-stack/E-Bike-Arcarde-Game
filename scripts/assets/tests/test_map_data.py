"""Unit tests for the map-data helpers (no network).

    python3 -m unittest discover -s scripts/assets/tests -v
"""
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

import surfaces as sf  # noqa: E402

try:
    import numpy as np
    import build_map_data as bmd
    import mapdata_dem
    import mapdata_osm
    HAVE_GEO = True
except SystemExit:  # build_map_data exits when numpy / pyproj / shapely are missing
    HAVE_GEO = False

API_HPP = HERE.parents[2] / "native" / "core" / "include" / "ebike" / "api.hpp"


class SurfaceEnum(unittest.TestCase):
    @unittest.skipUnless(API_HPP.is_file(), "api.hpp not present")
    def test_matches_api_hpp(self):
        text = API_HPP.read_text(encoding="utf-8")
        body = re.search(r"enum class Surface\s*:\s*uint8_t\s*\{(.*?)\}", text, re.S).group(1)
        body = re.sub(r"//[^\n]*", "", body)
        names = [n.split("=")[0].strip() for n in body.split(",") if n.strip()]
        self.assertEqual(names[-1], "Count")
        self.assertEqual(names[:-1], sf.SURFACES)

    def test_surface_tags(self):
        self.assertEqual(sf.way_surface({"highway": "residential"})[0], "DryAsphalt")
        self.assertEqual(sf.way_surface({"highway": "residential", "surface": "concrete"})[0], "PumpTarmac")
        self.assertEqual(sf.way_surface({"highway": "track"})[0], "Gravel")
        self.assertEqual(sf.way_surface({"highway": "track", "tracktype": "grade2"})[0], "Hardpack")
        self.assertEqual(sf.way_surface({"highway": "path", "surface": "sand"})[0], "Sand")
        self.assertEqual(sf.way_surface({"highway": "footway", "surface": "wood"})[0], "Wood")
        self.assertEqual(sf.way_surface({"highway": "footway", "surface": "metal_grid"})[0], "PaintMetal")
        self.assertEqual(sf.way_surface({"highway": "steps"})[0], "PumpTarmac")
        for name in sf.OSM_SURFACE.values():
            self.assertIn(name, sf.SURFACE_ID)
        self.assertNotIn("WetAsphalt", sf.OSM_SURFACE.values())  # wetness is run-time state

    def test_area_classes(self):
        self.assertEqual(sf.area_class({"natural": "beach"}), ("beach", sf.SURFACE_ID["Sand"]))
        self.assertEqual(sf.area_class({"leisure": "park"}), ("park", sf.SURFACE_ID["Grass"]))
        self.assertEqual(sf.area_class({"natural": "water"}), ("water", sf.SURFACE_NONE))
        self.assertEqual(sf.area_class({"natural": "wood"})[0], "wood")
        self.assertIsNone(sf.area_class({"landuse": "residential"}))


class Lanes(unittest.TestCase):
    def test_two_way_keeps_left(self):
        lay = sf.lane_layout({"lanes": "2", "width": "7"}, "secondary", 0)
        self.assertEqual((lay["forward"], lay["backward"], lay["driving_side"]), (1, 1, "left"))
        fwd = [c for c in lay["centres"] if c["dir"] == 1][0]
        back = [c for c in lay["centres"] if c["dir"] == -1][0]
        self.assertLess(fwd["offset_m"], 0)     # with the way -> left of the centre-line
        self.assertGreater(back["offset_m"], 0)
        self.assertAlmostEqual(fwd["offset_m"], -1.75)
        self.assertAlmostEqual(back["offset_m"], 1.75)

    def test_four_lanes_kerb_first(self):
        lay = sf.lane_layout({"lanes": "4"}, "primary", 0)
        fwd = [c["offset_m"] for c in lay["centres"] if c["dir"] == 1]
        back = [c["offset_m"] for c in lay["centres"] if c["dir"] == -1]
        self.assertEqual(fwd, [-4.95, -1.65])   # index 0 is the kerb lane, far left
        self.assertEqual(back, [4.95, 1.65])    # their kerb is the way's right edge

    def test_oneway_and_forward_backward_tags(self):
        lay = sf.lane_layout({"lanes": "3"}, "primary", 1)
        self.assertEqual((lay["forward"], lay["backward"]), (3, 0))
        self.assertEqual([c["offset_m"] for c in lay["centres"]], [-3.3, 0.0, 3.3])
        lay = sf.lane_layout({"lanes": "3", "lanes:forward": "1", "lanes:backward": "2"}, "secondary", 0)
        self.assertEqual((lay["forward"], lay["backward"]), (1, 2))

    def test_defaults(self):
        self.assertEqual(sf.lane_layout({}, "residential", 0)["total"], 2)
        self.assertTrue(sf.lane_layout({}, "service", 0)["shared_single_lane"])
        self.assertEqual(sf.lane_layout({}, "motorway", 1)["total"], 2)
        self.assertEqual(sf.oneway_direction({"highway": "motorway"}), 1)
        self.assertEqual(sf.oneway_direction({"junction": "roundabout"}), 1)
        self.assertEqual(sf.oneway_direction({"oneway": "-1"}), -1)
        self.assertEqual(sf.parse_maxspeed({"maxspeed": "40"}, "residential"), (40, "tag"))
        self.assertEqual(sf.parse_maxspeed({}, "motorway"), (110, "default"))
        self.assertEqual(sf.building_height({"building:levels": "10"}), (32.0, "levels"))
        self.assertEqual(sf.building_height({"height": "45 m"}), (45.0, "height"))
        self.assertEqual(sf.building_height({})[0], None)


@unittest.skipUnless(HAVE_GEO, "numpy / pyproj / shapely not installed")
class Geometry(unittest.TestCase):
    GRID = {"chunks": 16, "chunk_size_m": 1000.0, "tile_px": 512, "height_min_m": -32.0,
            "height_max_m": 480.0, "surface_map_px": 256}

    def zone(self, **kw):
        import pyproj
        cfg = {"key": "T", "name": "t", "dest": {"cx": 0, "cz": 0, "w": 16, "h": 16},
               "anchor_lonlat": [151.215, -33.885], "scale": 1.0, "rotation_deg": 0.0}
        cfg.update(kw)
        return bmd.Zone(cfg, self.GRID, pyproj.CRS.from_epsg(7856))

    def test_chunk_origin(self):
        self.assertEqual(bmd.chunk_origin(0, 0, self.GRID), (-8000.0, -8000.0))
        self.assertEqual(bmd.chunk_origin(8, 8, self.GRID), (0.0, 0.0))

    def test_zone_axes_and_round_trip(self):
        z = self.zone()
        x, zz = z.lonlat_to_world(151.215, -33.885)
        self.assertAlmostEqual(float(x), 0.0, places=3)
        self.assertAlmostEqual(float(zz), 0.0, places=3)
        xe, _ = z.lonlat_to_world(151.225, -33.885)   # further east -> +x
        _, zn = z.lonlat_to_world(151.215, -33.875)   # further north -> -z
        self.assertGreater(float(xe), 900)
        self.assertLess(float(zn), -1000)
        for zone in (z, self.zone(scale=0.6, rotation_deg=25.0, dest={"cx": 3, "cz": 2, "w": 4, "h": 6})):
            e, n = zone.world_to_source(np.array([123.0, -4000.0]), np.array([-77.0, 2500.0]))
            bx, bz = zone.source_to_world(e, n)
            np.testing.assert_allclose(bx, [123.0, -4000.0], atol=1e-6)
            np.testing.assert_allclose(bz, [-77.0, 2500.0], atol=1e-6)

    def test_scale_shrinks_the_world(self):
        z = self.zone(scale=0.5)
        e, n = z.world_to_source(np.array([z.xc + 100.0]), np.array([z.zc]))
        self.assertAlmostEqual(float(e[0] - z.ea), 200.0, places=6)  # 100 game m = 200 real m

    def test_split_polyline_at_chunk_edges(self):
        pts = np.array([[-500.0, 10.0], [500.0, 10.0], [1500.0, 10.0], [1500.0, 1200.0]])
        pieces = list(bmd.split_polyline_by_grid(pts, [1, 2, 3, 4], 1000.0, 8000.0))
        self.assertEqual([p[0] for p in pieces], [(7, 8), (8, 8), (9, 8), (9, 9)])
        self.assertEqual(pieces[0][2], [1, 0])            # inserted boundary point has node id 0
        np.testing.assert_allclose(pieces[0][1][-1], [0.0, 10.0])
        np.testing.assert_allclose(pieces[1][1][0], [0.0, 10.0])   # neighbours share the cut point
        self.assertEqual(pieces[1][2], [0, 2, 0])
        total = sum(float(np.hypot(*np.diff(p[1], axis=0).T).sum()) for p in pieces)
        self.assertAlmostEqual(total, 2000.0 + 1190.0)

    def test_sample_height_bilinear(self):
        g = np.array([[0.0, 10.0], [20.0, 30.0]], dtype=np.float32)
        self.assertAlmostEqual(float(bmd.sample_height(g, 0.0, 0.0, 1000.0, 500.0, 500.0)), 15.0)
        self.assertAlmostEqual(float(bmd.sample_height(g, 0.0, 0.0, 1000.0, 1000.0, 0.0)), 10.0)
        self.assertEqual(float(bmd.sample_height(None, 0, 0, 1, 5.0, 5.0)), 0.0)

    def test_ground_filter_removes_a_tower_but_keeps_a_hill(self):
        yy, xx = np.mgrid[0:200, 0:200]
        hill = (40.0 * np.exp(-((xx - 100) ** 2 + (yy - 100) ** 2) / (2 * 60.0 ** 2))).astype(np.float32)
        h = hill.copy()
        h[90:100, 30:40] += 150.0  # a 10 px wide tower
        out = bmd.ground_filter(h, 12)
        self.assertLess(float(out[95, 35]), float(hill[95, 35]) + 2.0)
        self.assertGreater(float(out[100, 100]), 30.0)

    def test_parse_chunks(self):
        self.assertEqual(len(bmd.parse_chunks(None, 16)), 256)
        self.assertEqual(bmd.parse_chunks("7,5,8,6", 16), [(7, 5), (8, 5), (7, 6), (8, 6)])
        self.assertEqual(bmd.parse_chunks("3,4", 16), [(3, 4)])
        with self.assertRaises(ValueError):
            bmd.parse_chunks("0,0,16,0", 16)

    def test_glo30_tile_names(self):
        self.assertEqual(mapdata_dem.glo30_tile_name(-34, 151), ("S34", "E151"))
        self.assertEqual(mapdata_dem.glo30_tile_name(5, -3), ("N05", "W003"))

    def test_overpass_parsing_and_ring_stitching(self):
        doc = {"elements": [
            {"type": "node", "id": 9, "lon": 151.0, "lat": -33.0, "tags": {"highway": "traffic_signals"}},
            {"type": "way", "id": 1, "nodes": [9, 10], "tags": {"highway": "residential"},
             "geometry": [{"lon": 151.0, "lat": -33.0}, {"lon": 151.001, "lat": -33.0}]},
            {"type": "way", "id": 2, "nodes": [20, 21, 22, 20], "tags": {"building": "yes"},
             "geometry": [{"lon": 0, "lat": 0}, {"lon": 1, "lat": 0}, {"lon": 1, "lat": 1}, {"lon": 0, "lat": 0}]},
            {"type": "relation", "id": 3, "tags": {"type": "multipolygon", "leisure": "park"}, "members": [
                {"type": "way", "role": "outer", "geometry": [{"lon": 0, "lat": 0}, {"lon": 4, "lat": 0}, {"lon": 4, "lat": 4}]},
                {"type": "way", "role": "outer", "geometry": [{"lon": 0, "lat": 0}, {"lon": 0, "lat": 4}, {"lon": 4, "lat": 4}]},
                {"type": "way", "role": "inner", "geometry": [{"lon": 1, "lat": 1}, {"lon": 2, "lat": 1}, {"lon": 2, "lat": 2}, {"lon": 1, "lat": 1}]}]},
        ]}
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "o.json"
            p.write_text(json.dumps(doc))
            out = mapdata_osm.parse_overpass([p])
        self.assertEqual([w["id"] for w in out["ways"]], [1])
        self.assertEqual(out["ways"][0]["nodes"], [9, 10])
        self.assertEqual(len(out["nodes"]), 1)
        areas = {a["id"]: a for a in out["areas"]}
        self.assertEqual(set(areas), {2, 3})
        outer, inners = areas[3]["polygons"][0]
        self.assertEqual(outer[0], outer[-1])
        self.assertEqual(len(outer), 5)
        self.assertEqual(len(inners), 1)

    def test_split_bbox_covers_everything(self):
        parts = list(mapdata_osm.split_bbox((151.0, -34.0, 151.1, -33.9)))
        self.assertEqual(len(parts), 9)
        self.assertAlmostEqual(min(p[0] for p in parts), 151.0)
        self.assertAlmostEqual(max(p[3] for p in parts), -33.9)


if __name__ == "__main__":
    unittest.main()

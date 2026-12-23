"""Unit tests for the model ledger checker, flipbook tool, manifests and attribution.

    python3 -m unittest discover -s scripts/assets/tests -v
"""
import json
import struct
import sys
import tempfile
import unittest
import warnings
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
warnings.simplefilter("ignore", ResourceWarning)

import fetch_models  # noqa: E402
import gen_attribution  # noqa: E402
import godot_resources as gr  # noqa: E402

try:
    import flipbook_tool
    from PIL import Image
    HAVE_NUMPY = True
except SystemExit:
    HAVE_NUMPY = False


def write_glb(path: Path, tri_counts: dict) -> None:
    """Minimal GLB (JSON chunk only) with one node + mesh per entry: {name: triangles}."""
    doc = {"asset": {"version": "2.0"}, "accessors": [], "meshes": [], "nodes": []}
    for name, tris in tri_counts.items():
        doc["accessors"].append({"count": tris * 3, "type": "SCALAR", "componentType": 5125})
        doc["meshes"].append({"primitives": [{"indices": len(doc["accessors"]) - 1, "attributes": {}}]})
        doc["nodes"].append({"name": name, "mesh": len(doc["meshes"]) - 1})
    body = json.dumps(doc).encode()
    body += b" " * (-len(body) % 4)
    path.write_bytes(struct.pack("<4sII", b"glTF", 2, 20 + len(body)) + struct.pack("<I4s", len(body), b"JSON") + body)


class ModelLedger(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.manifest = json.loads((HERE.parent / "models_manifest.json").read_text())

    def tearDown(self):
        self.tmp.cleanup()

    def entry(self, **kw):
        e = {"file": "traffic/car.glb", "category": "traffic_car", "title": "Car", "source": "sketchfab",
             "source_url": "https://example.invalid/car", "author": "A", "license": "CC-BY-4.0",
             "attribution": "Car by A, CC BY 4.0"}
        e.update(kw)
        return e

    def test_triangle_count_and_lods(self):
        p = self.dir / "a.glb"
        write_glb(p, {"body_LOD0": 4000, "body_LOD1": 2000, "body_LOD2": 500})
        self.assertEqual(fetch_models.triangle_count(p), 6500)
        self.assertEqual(fetch_models.lod0_triangles(p), 4000)

    def test_budget_licence_and_unlisted_files(self):
        (self.dir / "traffic").mkdir()
        write_glb(self.dir / "traffic" / "car.glb", {"car": 4999})
        write_glb(self.dir / "traffic" / "fat.glb", {"car": 9000})
        write_glb(self.dir / "traffic" / "stray.glb", {"car": 10})
        self.manifest["models"] = [self.entry(), self.entry(file="traffic/fat.glb"),
                                   self.entry(file="traffic/nc.glb", license="CC-BY-NC-4.0")]
        problems = "\n".join(fetch_models.check(self.manifest, self.dir))
        self.assertNotIn("traffic/car.glb", problems)
        self.assertIn("traffic/fat.glb: 9000 triangles at LOD0, budget for traffic_car is 5000", problems)
        self.assertIn("licence 'CC-BY-NC-4.0' is not allowed", problems)
        self.assertIn("stray.glb: on disk but not in models_manifest.json", problems)

    def test_mixamo_must_be_private(self):
        self.manifest["models"] = [self.entry(file="people/walk.glb", source="mixamo", category="pedestrian",
                                              license="project")]
        problems = "\n".join(fetch_models.check(self.manifest, self.dir))
        self.assertIn("Mixamo files must have redistributable=false", problems)
        self.manifest["models"][0].update(redistributable=False)
        self.assertIn("must live under models/_private/", "\n".join(fetch_models.check(self.manifest, self.dir)))

    def test_shipped_manifest_is_clean(self):
        self.assertEqual(fetch_models.check(self.manifest, self.dir), [])


class Manifests(unittest.TestCase):
    def test_texture_manifest_covers_every_required_slot(self):
        m = json.loads((HERE.parent / "texture_manifest.json").read_text())
        slots = {s["slot"]: s for s in m["slots"]}
        required = ["asphalt_dry", "asphalt_cracked", "pump_tarmac", "asphalt_wet", "road_marking_base",
                    "metal_grate", "concrete_cbd", "clay_mx", "mud", "gravel_firetrail", "sand_bondi",
                    "sandstone", "grass", "wood_ramp", "bike_carbon", "bike_aluminium", "bike_steel",
                    "bike_rubber", "bike_plastic_mx"]
        self.assertEqual(sorted(slots), sorted(required))
        import surfaces
        for s in slots.values():
            self.assertEqual(s["license"], "CC0-1.0")
            self.assertIn(s["res"], ("1K", "2K"))
            if s["surface"] is not None:
                self.assertIn(s["surface"], surfaces.SURFACE_ID)
            if s["source"] == "derived":
                self.assertIn(s["derive"]["from"], slots)
            else:
                self.assertTrue(s["asset_id"] and s["page_url"].endswith(s["asset_id"]) and s["author"])

    def test_hdri_manifest_has_four_states(self):
        m = json.loads((HERE.parent / "hdri_manifest.json").read_text())
        self.assertEqual([s["state"] for s in m["states"]], ["midday", "sunset", "overcast", "night"])

    def test_attribution_is_in_sync(self):
        out = HERE.parents[2] / "docs" / "ATTRIBUTION.md"
        self.assertTrue(out.is_file(), "run scripts/assets/gen_attribution.py")
        self.assertEqual(out.read_text(encoding="utf-8"), gen_attribution.render(),
                         "docs/ATTRIBUTION.md is stale: run scripts/assets/gen_attribution.py")

    def test_import_sidecars(self):
        normal = gr.texture_import_text("normal")
        self.assertIn("compress/mode=2", normal)
        self.assertIn("compress/normal_map=1", normal)
        orm = gr.texture_import_text("orm")
        self.assertIn("compress/high_quality=true", orm)
        self.assertIn("mipmaps/generate=true", orm)
        mat = gr.orm_material_text(albedo="res://a.png", normal="res://n.png", orm="res://o.png")
        self.assertIn('type="ORMMaterial3D"', mat)
        self.assertIn('orm_texture = ExtResource("orm")', mat)


@unittest.skipUnless(HAVE_NUMPY, "numpy / Pillow not installed")
class Flipbooks(unittest.TestCase):
    def test_generated_sheets_pass_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            for grid in (4, 8):
                p = Path(tmp) / f"smoke{grid}.png"
                flipbook_tool.generate("smoke", grid).save(p)
                self.assertEqual(Image.open(p).size, (512, 512))
                self.assertEqual([x for x in flipbook_tool.validate(p, grid) if not x.startswith("warning")], [])

    def test_validation_catches_bad_sheets(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "bad.png"
            Image.new("RGB", (512, 512)).save(p)
            self.assertTrue(any("no alpha" in x for x in flipbook_tool.validate(p, 4)))
            Image.new("RGBA", (500, 500)).save(p)
            self.assertTrue(any("expected 512x512" in x for x in flipbook_tool.validate(p, 4)))
            Image.new("RGBA", (512, 512), (255, 255, 255, 0)).save(p)
            self.assertTrue(any("frame 0" in x for x in flipbook_tool.validate(p, 4)))

    def test_assemble_places_frame_zero_top_left(self):
        frames = [Image.new("RGBA", (32, 32), (i * 16, 0, 0, 255)) for i in range(16)]
        sheet = flipbook_tool.assemble(frames, 4)
        self.assertEqual(sheet.size, (512, 512))
        self.assertEqual(sheet.getpixel((10, 10))[0], 0)        # frame 0
        self.assertEqual(sheet.getpixel((128 + 10, 10))[0], 16)  # frame 1 is to its right
        self.assertEqual(sheet.getpixel((10, 128 + 10))[0], 64)  # frame 4 starts the second row
        strip = Image.new("RGBA", (64, 16))
        self.assertEqual(len(flipbook_tool.slice_sheet(strip, 4, 1)), 4)


if __name__ == "__main__":
    unittest.main()

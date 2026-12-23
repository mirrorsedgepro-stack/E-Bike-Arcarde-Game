"""Unit tests for pack_orm.py on synthetic images.

    python3 -m unittest discover -s scripts/assets/tests -v
"""
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from PIL import Image  # noqa: E402

import warnings

import pack_orm  # noqa: E402

warnings.simplefilter("ignore", ResourceWarning)
from pack_orm import PackError  # noqa: E402


def solid(size, value, mode="L"):
    return Image.new(mode, (size, size), value)


class PackOrmImage(unittest.TestCase):
    def test_channel_placement(self):
        orm = pack_orm.pack_orm_image(size=(8, 8), ao=solid(8, 10), roughness=solid(8, 20), metallic=solid(8, 30))
        self.assertEqual(orm.mode, "RGB")
        self.assertEqual(orm.getpixel((3, 3)), (10, 20, 30))  # R = AO, G = roughness, B = metallic

    def test_missing_ao_is_white_and_missing_metal_is_black(self):
        orm = pack_orm.pack_orm_image(size=(4, 4), roughness=solid(4, 99))
        self.assertEqual(orm.getpixel((0, 0)), (255, 99, 0))

    def test_constants_are_used_and_clamped(self):
        orm = pack_orm.pack_orm_image(size=(4, 4), ao_const=200, roughness_const=300, metallic_const=255)
        self.assertEqual(orm.getpixel((1, 1)), (200, 255, 255))

    def test_gloss_is_inverted_into_roughness(self):
        orm = pack_orm.pack_orm_image(size=(4, 4), gloss=solid(4, 200))
        self.assertEqual(orm.getpixel((0, 0))[1], 55)

    def test_gloss_and_roughness_together_is_an_error(self):
        with self.assertRaises(PackError):
            pack_orm.pack_orm_image(size=(4, 4), gloss=solid(4, 1), roughness=solid(4, 1))

    def test_size_mismatch_is_resampled_to_target(self):
        orm = pack_orm.pack_orm_image(size=(16, 16), ao=solid(4, 40), roughness=solid(32, 80), metallic=solid(16, 120))
        self.assertEqual(orm.size, (16, 16))
        self.assertEqual(orm.getpixel((8, 8)), (40, 80, 120))

    def test_rgb_and_16bit_inputs_are_reduced_to_8bit(self):
        rough16 = Image.new("I;16", (4, 4), 65535 // 2)
        ao_rgb = Image.new("RGB", (4, 4), (50, 50, 50))
        orm = pack_orm.pack_orm_image(size=(4, 4), ao=ao_rgb, roughness=rough16)
        r, g, _ = orm.getpixel((0, 0))
        self.assertEqual(r, 50)
        self.assertIn(g, (127, 128))

    def test_spatial_layout_is_preserved(self):
        ao = Image.new("L", (2, 2))
        ao.putdata([0, 64, 128, 255])
        orm = pack_orm.pack_orm_image(size=(2, 2), ao=ao)
        self.assertEqual([orm.getpixel((x, y))[0] for y in range(2) for x in range(2)], [0, 64, 128, 255])


class PackSet(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def save(self, name, im):
        p = self.dir / name
        im.save(p)
        return p

    def test_full_set_naming_and_sizes(self):
        out = pack_orm.pack_set(
            "slot", self.dir / "out", size=32, keep_height=True,
            albedo=self.save("a_Color.png", solid(64, (200, 100, 50), "RGB")),
            normal=self.save("a_NormalGL.png", solid(64, (128, 128, 255), "RGB")),
            ao=self.save("a_AO.png", solid(16, 240)), roughness=self.save("a_Rough.png", solid(64, 180)),
            height=self.save("a_Disp.png", solid(64, 77)))
        self.assertEqual(sorted(out), ["albedo", "height", "normal", "orm"])
        self.assertEqual({p.name for p in out.values()},
                         {"slot_albedo.png", "slot_normal.png", "slot_orm.png", "slot_height.png"})
        for p in out.values():
            self.assertEqual(Image.open(p).size, (32, 32))
        self.assertEqual(Image.open(out["orm"]).getpixel((5, 5)), (240, 180, 0))
        self.assertEqual(Image.open(out["albedo"]).mode, "RGB")
        self.assertEqual(Image.open(out["height"]).mode, "L")

    def test_height_is_dropped_unless_requested(self):
        out = pack_orm.pack_set("s", self.dir / "o", albedo=solid(8, (1, 2, 3), "RGB"), height=solid(8, 9))
        self.assertNotIn("height", out)

    def test_directx_normal_is_refused(self):
        dx = self.save("x_NormalDX.png", solid(8, (128, 100, 255), "RGB"))
        with self.assertRaises(PackError):
            pack_orm.pack_set("s", self.dir / "o", albedo=solid(8, (1, 2, 3), "RGB"), normal=dx)

    def test_directx_normal_can_be_flipped_explicitly(self):
        dx = self.save("x_nor_dx.png", solid(8, (128, 100, 255), "RGB"))
        out = pack_orm.pack_set("s", self.dir / "o", albedo=solid(8, (1, 2, 3), "RGB"), normal=dx, flip_normal=True)
        self.assertEqual(Image.open(out["normal"]).getpixel((0, 0)), (128, 155, 255))

    def test_non_power_of_two_and_non_square_are_errors(self):
        with self.assertRaises(PackError):
            pack_orm.pack_set("s", self.dir / "o", albedo=solid(100, (1, 2, 3), "RGB"))
        with self.assertRaises(PackError):
            pack_orm.pack_set("s", self.dir / "o", albedo=Image.new("RGB", (64, 32)))
        out = pack_orm.pack_set("s", self.dir / "o", albedo=Image.new("RGB", (64, 32)), allow_npot=True)
        self.assertEqual(Image.open(out["orm"]).size, (64, 32))

    def test_opacity_goes_to_albedo_alpha(self):
        out = pack_orm.pack_set("s", self.dir / "o", albedo=solid(8, (9, 9, 9), "RGB"), opacity=solid(8, 77))
        im = Image.open(out["albedo"])
        self.assertEqual(im.mode, "RGBA")
        self.assertEqual(im.getpixel((0, 0)), (9, 9, 9, 77))

    def test_wet_variant(self):
        base = pack_orm.pack_set("dry", self.dir / "dry", albedo=solid(16, (100, 100, 100), "RGB"),
                                 normal=solid(16, (90, 160, 230), "RGB"), roughness=solid(16, 200),
                                 ao=solid(16, 250))
        height = Image.new("L", (16, 16), 255)
        for y in range(16):
            for x in range(8):
                height.putpixel((x, y), 0)  # left half is low ground -> puddle
        wet = pack_orm.derive_wet_variant("wet", self.dir / "wet", base=base, height=height,
                                          albedo_mul=0.5, roughness_mul=0.5, puddle_roughness=13)
        self.assertEqual(Image.open(wet["albedo"]).getpixel((12, 8)), (50, 50, 50))
        orm = Image.open(wet["orm"])
        self.assertEqual(orm.getpixel((15, 8)), (250, 100, 0))   # dry side: film only
        self.assertEqual(orm.getpixel((0, 8)), (250, 13, 0))     # puddle: mirror-like
        self.assertEqual(Image.open(wet["normal"]).getpixel((0, 8)), (128, 128, 255))
        self.assertEqual(Image.open(wet["normal"]).getpixel((15, 8)), (90, 160, 230))
        mask = Image.open(wet["wetmask"])
        self.assertEqual((mask.getpixel((0, 8)), mask.getpixel((15, 8))), (255, 0))


if __name__ == "__main__":
    unittest.main()

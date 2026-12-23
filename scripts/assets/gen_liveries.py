#!/usr/bin/env python3
"""Starter generator for original livery and road-marking textures (Pillow only).

Everything here is generic geometry: a Battenburg chequer, rear chevrons and
standard lane-marking shapes. No real crest, wordmark, logo, fleet number
format or agency name is drawn, and none may be added by copying a real one:
police and brand graphics in the game are original designs "in the style of".
Refine the results in Krita / GIMP (or rebuild them as Material Maker graphs).

    gen_liveries.py                       # -> game/assets/textures/generated/
    gen_liveries.py --dest assets_cache/out --only battenburg

Each texture is written as <name>_albedo.png (RGBA) + <name>_orm.png with the
usual .import sidecars and an ORMMaterial3D .tres. The retro-reflective flare
of the panels is a shader effect (ARCHITECTURE §8.3), not part of the texture.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
import godot_resources as gr  # noqa: E402

try:
    from PIL import Image, ImageDraw, ImageFilter
except ImportError:  # pragma: no cover
    sys.exit("gen_liveries.py needs Pillow: sudo pacman -S python-pillow")

SIZE = 1024
# Generic emergency-vehicle palette (blue / white, yellow / red chevrons).
BLUE, WHITE, YELLOW, RED = (16, 62, 150, 255), (238, 240, 236, 255), (236, 214, 40, 255), (196, 30, 34, 255)
ROAD_WHITE, ROAD_YELLOW = (232, 232, 224, 255), (226, 186, 44, 255)


def _wear(img: Image.Image, seed: int, amount: float = 0.18) -> Image.Image:
    """Knock small chips out of the alpha so paint does not look printed."""
    import random
    rnd = random.Random(seed)
    noise = Image.new("L", (img.size[0] // 8, img.size[1] // 8))
    noise.putdata([rnd.randrange(256) for _ in range(noise.size[0] * noise.size[1])])
    noise = noise.resize(img.size, Image.Resampling.BICUBIC).filter(ImageFilter.GaussianBlur(1.5))
    keep = noise.point(lambda v: 255 if v > 255 * amount * 0.6 else int(255 * (1 - amount * 2)))
    r, g, b, a = img.split()
    from PIL import ImageChops
    return Image.merge("RGBA", (r, g, b, ImageChops.multiply(a, keep)))


def battenburg(rows: int = 2, cols: int = 8, a=BLUE, b=WHITE) -> Image.Image:
    """Tileable two-row chequer band; tiles horizontally, transparent above and below."""
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    band_h = SIZE // 2
    y0 = (SIZE - band_h) // 2
    cw, ch = SIZE / cols, band_h / rows
    for r in range(rows):
        for c in range(cols):
            d.rectangle([c * cw, y0 + r * ch, (c + 1) * cw - 1, y0 + (r + 1) * ch - 1], fill=a if (r + c) % 2 == 0 else b)
    return img


def chevrons(a=YELLOW, b=RED, stripes: int = 8) -> Image.Image:
    """Upward-pointing rear chevrons, mirrored about the centre line."""
    img = Image.new("RGBA", (SIZE, SIZE), a)
    d = ImageDraw.Draw(img)
    w = SIZE / stripes
    half = SIZE // 2
    for i in range(-stripes, stripes * 2):
        if i % 2:
            continue
        y = i * w
        d.polygon([(0, y + half), (half, y), (half, y + w), (0, y + w + half)], fill=b)
        d.polygon([(SIZE, y + half), (half, y), (half, y + w), (SIZE, y + w + half)], fill=b)
    return img


def lane_dashes(colour=ROAD_WHITE) -> Image.Image:
    """Broken lane line: 3 m mark, 9 m gap when the texture spans 12 m; tiles along V."""
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    ImageDraw.Draw(img).rectangle([SIZE * 0.42, 0, SIZE * 0.58, SIZE * 0.25], fill=colour)
    return _wear(img, 3)


def solid_line(colour=ROAD_WHITE, double: bool = False) -> Image.Image:
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    if double:
        d.rectangle([SIZE * 0.30, 0, SIZE * 0.44, SIZE], fill=colour)
        d.rectangle([SIZE * 0.56, 0, SIZE * 0.70, SIZE], fill=colour)
    else:
        d.rectangle([SIZE * 0.42, 0, SIZE * 0.58, SIZE], fill=colour)
    return _wear(img, 5, 0.12)


def zebra(colour=ROAD_WHITE, bars: int = 4) -> Image.Image:
    """Pedestrian crossing bars; tiles across the road."""
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    w = SIZE / (bars * 2)
    for i in range(bars):
        d.rectangle([(i * 2 + 0.5) * w, SIZE * 0.08, (i * 2 + 1.5) * w, SIZE * 0.92], fill=colour)
    return _wear(img, 9)


def give_way_triangles(colour=ROAD_WHITE, count: int = 6) -> Image.Image:
    img = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    w = SIZE / count
    for i in range(count):
        d.polygon([(i * w + w * 0.15, SIZE * 0.35), ((i + 1) * w - w * 0.15, SIZE * 0.35), ((i + 0.5) * w, SIZE * 0.65)], fill=colour)
    return _wear(img, 13)


TEXTURES = {
    # name: (builder, roughness 0-255, surface or None, note)
    "battenburg": (battenburg, 90, None, "generic blue / white chequer band for pursuit vehicles"),
    "chevrons_rear": (chevrons, 90, None, "generic yellow / red rear chevrons"),
    "marking_lane_dashed": (lane_dashes, 150, "PaintMetal", "broken lane line"),
    "marking_line_solid": (solid_line, 150, "PaintMetal", "edge / stop line"),
    "marking_line_double": (lambda: solid_line(double=True), 150, "PaintMetal", "double centre line"),
    "marking_line_yellow": (lambda: solid_line(ROAD_YELLOW), 150, "PaintMetal", "no-stopping kerb line"),
    "marking_zebra": (zebra, 150, "PaintMetal", "pedestrian crossing"),
    "marking_give_way": (give_way_triangles, 150, "PaintMetal", "give-way triangles"),
}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    common.add_common_args(ap)
    ap.add_argument("--only", action="append", default=[], choices=sorted(TEXTURES))
    a = ap.parse_args(argv)
    a.dest = a.dest.resolve()
    out_dir = a.dest / "textures" / "generated"
    for name, (build, rough, surface, note) in TEXTURES.items():
        if a.only and name not in a.only:
            continue
        if a.dry_run:
            print(f"would write {out_dir / name}_albedo.png  ({note})")
            continue
        out_dir.mkdir(parents=True, exist_ok=True)
        albedo = out_dir / f"{name}_albedo.png"
        orm = out_dir / f"{name}_orm.png"
        build().save(albedo)
        Image.new("RGB", (64, 64), (255, rough, 0)).save(orm)
        gr.write_texture_import(albedo, "albedo")
        gr.write_texture_import(orm, "orm")
        meta = {"generated_by": "scripts/assets/gen_liveries.py", "license": "project"}
        if surface:
            meta["surface"] = surface
        (out_dir / f"{name}.tres").write_text(gr.orm_material_text(
            albedo=common.res_path(a.dest, albedo, a.res_prefix), orm=common.res_path(a.dest, orm, a.res_prefix),
            normal=None, alpha_scissor=True, metadata=meta), encoding="utf-8")
        print(f"{name:22s} {albedo.stat().st_size:>7d} bytes  {note}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

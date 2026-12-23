#!/usr/bin/env python3
"""Pack separate PBR maps into the engine-ready set the game expects.

Output per slot (docs/ARCHITECTURE.md §8.1):

    <slot>_albedo.png   sRGB colour (alpha kept only when the source has opacity)
    <slot>_normal.png   tangent-space normal, OpenGL convention (+Y up)
    <slot>_orm.png      R = ambient occlusion, G = roughness, B = metallic (linear)
    <slot>_height.png   optional, 8-bit single channel

Rules:
  * missing AO -> 255 (no occlusion); missing metallic -> 0 or a constant;
  * a gloss / smoothness map is inverted into roughness;
  * all maps are brought to one size (the requested size, else the albedo's);
    a non-square or non-power-of-two set is an error unless --allow-npot;
  * DirectX normals are refused: convert explicitly with --flip-normal-y.

Needs Pillow only (pacman: python-pillow).

    pack_orm.py --slot asphalt --albedo a.jpg --normal n.jpg --roughness r.jpg \
                --ao ao.jpg --out-dir out/ [--size 1024]
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

try:
    from PIL import Image, ImageChops, ImageFilter
except ImportError:  # pragma: no cover
    sys.exit("pack_orm.py needs Pillow: sudo pacman -S python-pillow  (or .venv/bin/pip install Pillow)")

Image.MAX_IMAGE_PIXELS = 8192 * 8192 + 1


class PackError(ValueError):
    pass


def _is_pot(n: int) -> bool:
    return n > 0 and (n & (n - 1)) == 0


def _load(src) -> Image.Image:
    if isinstance(src, Image.Image):
        return src
    return Image.open(src)


def to_gray8(src) -> Image.Image:
    """Any map -> 8-bit single channel (16-bit PNGs are scaled, not clipped)."""
    im = _load(src)
    if im.mode in ("I;16", "I;16L", "I;16B", "I"):
        # Pillow only accepts linear lambdas (scale, offset) on I / F images;
        # the conversion to "L" then clips to 0..255.
        im = im.convert("I").point(lambda v: v * (1.0 / 257.0)).convert("L")
    elif im.mode == "F":
        im = im.point(lambda v: v * 255.0).convert("L")
    elif im.mode != "L":
        im = im.convert("L")
    return im


def _fit(im: Image.Image, size: tuple[int, int]) -> Image.Image:
    if im.size == size:
        return im
    # LANCZOS for shrinking, BICUBIC for the rare upscale of a smaller map.
    down = im.size[0] >= size[0]
    return im.resize(size, Image.Resampling.LANCZOS if down else Image.Resampling.BICUBIC)


def resolve_size(albedo_size: tuple[int, int], size: int | None, allow_npot: bool) -> tuple[int, int]:
    target = (size, size) if size else albedo_size
    if not allow_npot:
        if target[0] != target[1]:
            raise PackError(f"non-square texture set {target[0]}x{target[1]} (use --allow-npot)")
        if not _is_pot(target[0]):
            raise PackError(f"size {target[0]} is not a power of two (use --allow-npot)")
    return target


def pack_orm_image(*, size: tuple[int, int], ao=None, roughness=None, gloss=None, metallic=None,
                   ao_const: int = 255, roughness_const: int = 128, metallic_const: int = 0) -> Image.Image:
    """Build the ORM image. Each input is a path, an Image or None."""
    if roughness is not None and gloss is not None:
        raise PackError("both roughness and gloss given; pass only one")

    def chan(src, const: int, invert: bool = False) -> Image.Image:
        if src is None:
            return Image.new("L", size, max(0, min(255, int(const))))
        g = _fit(to_gray8(src), size)
        return ImageChops.invert(g) if invert else g

    r = chan(ao, ao_const)
    g = chan(gloss, roughness_const, invert=True) if gloss is not None else chan(roughness, roughness_const)
    b = chan(metallic, metallic_const)
    return Image.merge("RGB", (r, g, b))


def flip_normal_y(normal: Image.Image) -> Image.Image:
    """DirectX (-Y) <-> OpenGL (+Y): invert the green channel."""
    r, g, b = normal.convert("RGB").split()
    return Image.merge("RGB", (r, ImageChops.invert(g), b))


def looks_like_directx_name(name: str) -> bool:
    n = name.lower()
    return "normaldx" in n or "nor_dx" in n or "_dx." in n or "directx" in n


def pack_set(slot: str, out_dir: Path, *, albedo, normal=None, ao=None, roughness=None, gloss=None,
             metallic=None, height=None, opacity=None, size: int | None = None,
             ao_const: int = 255, roughness_const: int = 128, metallic_const: int = 0,
             keep_height: bool = False, allow_npot: bool = False, flip_normal: bool = False,
             png_level: int = 6) -> dict:
    """Write the packed set for one slot and return {map: Path}."""
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    if normal is not None and not isinstance(normal, Image.Image) \
            and looks_like_directx_name(Path(normal).name) and not flip_normal:
        raise PackError(f"{Path(normal).name} is a DirectX normal map; the pipeline is OpenGL-only "
                        "(fetch the NormalGL / nor_gl file, or pass --flip-normal-y)")
    alb = _load(albedo)
    target = resolve_size(alb.size, size, allow_npot)
    outputs: dict[str, Path] = {}

    alb = _fit(alb.convert("RGB"), target)
    if opacity is not None:
        alb = alb.convert("RGBA")
        alb.putalpha(_fit(to_gray8(opacity), target))
    p = out_dir / f"{slot}_albedo.png"
    alb.save(p, optimize=False, compress_level=png_level)
    outputs["albedo"] = p

    if normal is not None:
        nrm = _fit(_load(normal).convert("RGB"), target)
        if flip_normal:
            nrm = flip_normal_y(nrm)
        p = out_dir / f"{slot}_normal.png"
        nrm.save(p, compress_level=png_level)
        outputs["normal"] = p

    orm = pack_orm_image(size=target, ao=ao, roughness=roughness, gloss=gloss, metallic=metallic,
                         ao_const=ao_const, roughness_const=roughness_const, metallic_const=metallic_const)
    p = out_dir / f"{slot}_orm.png"
    orm.save(p, compress_level=png_level)
    outputs["orm"] = p

    if height is not None and keep_height:
        p = out_dir / f"{slot}_height.png"
        _fit(to_gray8(height), target).save(p, compress_level=png_level)
        outputs["height"] = p
    return outputs


def derive_wet_variant(slot: str, out_dir: Path, *, base: dict, height=None,
                       albedo_mul: float = 0.62, roughness_mul: float = 0.45,
                       puddle_roughness: int = 13, puddle_level: float = 0.35,
                       puddle_softness: float = 0.12, png_level: int = 6) -> dict:
    """Derive a wet look from an already packed dry set (the roughness-mask approach).

    * albedo is darkened (wet aggregate absorbs more light);
    * roughness is scaled down everywhere (thin water film);
    * a puddle mask is taken from the low parts of the height map (or, without
      one, from the dark end of the AO channel): inside it roughness goes to
      ~0.05 and the normal is flattened towards (0, 0, 1);
    * the mask is also written as <slot>_wetmask.png so a shader can blend the
      dry and wet sets by a global wetness value at run time instead of
      swapping materials.
    """
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    albedo = Image.open(base["albedo"]).convert("RGB")
    orm = Image.open(base["orm"]).convert("RGB")
    size = albedo.size
    src = _fit(to_gray8(height), size) if height is not None else orm.getchannel("R")
    lo = puddle_level * 255.0
    span = max(1.0, puddle_softness * 255.0)
    # 255 inside puddles (low ground), 0 on high ground, soft edge in between.
    mask = src.point(lambda v: int(max(0.0, min(1.0, (lo + span - v) / span)) * 255.0))
    mask = mask.filter(ImageFilter.GaussianBlur(radius=max(1.0, size[0] / 512.0)))
    outputs: dict[str, Path] = {}

    wet_alb = albedo.point(lambda v: int(v * albedo_mul))
    p = out_dir / f"{slot}_albedo.png"
    wet_alb.save(p, compress_level=png_level)
    outputs["albedo"] = p

    ao, rough, metal = orm.split()
    film = rough.point(lambda v: int(v * roughness_mul))
    rough_wet = Image.composite(Image.new("L", size, int(puddle_roughness)), film, mask)
    p = out_dir / f"{slot}_orm.png"
    Image.merge("RGB", (ao, rough_wet, metal)).save(p, compress_level=png_level)
    outputs["orm"] = p

    if base.get("normal"):
        nrm = Image.open(base["normal"]).convert("RGB")
        flat = Image.new("RGB", size, (128, 128, 255))
        p = out_dir / f"{slot}_normal.png"
        Image.composite(flat, nrm, mask).save(p, compress_level=png_level)
        outputs["normal"] = p

    p = out_dir / f"{slot}_wetmask.png"
    mask.save(p, compress_level=png_level)
    outputs["wetmask"] = p
    return outputs


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--slot", required=True, help="output name stem, e.g. asphalt_dry")
    ap.add_argument("--out-dir", type=Path, required=True)
    ap.add_argument("--albedo", type=Path, required=True)
    ap.add_argument("--normal", type=Path, help="OpenGL (+Y) tangent-space normal map")
    ap.add_argument("--ao", type=Path)
    ap.add_argument("--roughness", type=Path)
    ap.add_argument("--gloss", type=Path, help="gloss / smoothness map (inverted into roughness)")
    ap.add_argument("--metallic", type=Path)
    ap.add_argument("--height", type=Path)
    ap.add_argument("--opacity", type=Path)
    ap.add_argument("--size", type=int, help="output edge in pixels (default: albedo size)")
    ap.add_argument("--ao-const", type=int, default=255)
    ap.add_argument("--roughness-const", type=int, default=128)
    ap.add_argument("--metallic-const", type=int, default=0)
    ap.add_argument("--keep-height", action="store_true")
    ap.add_argument("--allow-npot", action="store_true")
    ap.add_argument("--flip-normal-y", action="store_true", help="input normal is DirectX; convert to OpenGL")
    a = ap.parse_args(argv)
    try:
        out = pack_set(a.slot, a.out_dir, albedo=a.albedo, normal=a.normal, ao=a.ao, roughness=a.roughness,
                       gloss=a.gloss, metallic=a.metallic, height=a.height, opacity=a.opacity, size=a.size,
                       ao_const=a.ao_const, roughness_const=a.roughness_const, metallic_const=a.metallic_const,
                       keep_height=a.keep_height, allow_npot=a.allow_npot, flip_normal=a.flip_normal_y)
    except (PackError, OSError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    for k, p in out.items():
        print(f"{k:8s} {p}  {p.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())

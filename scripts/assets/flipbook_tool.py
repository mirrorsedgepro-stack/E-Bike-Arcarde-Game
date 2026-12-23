#!/usr/bin/env python3
"""Assemble, validate and procedurally generate particle flipbook atlases.

The game's contract (game/vfx/README.md, VfxTextureSet): 512 x 512, a 4 x 4 or
8 x 8 grid, frame 0 top-left, frames in reading order, played once over the
particle's life; soft sheets are greyscale RGB + alpha and tinted at run time.

    flipbook_tool.py validate sheet.png --grid 4
    flipbook_tool.py assemble frames/*.png --grid 4 -o smoke_4x4.png
    flipbook_tool.py assemble strip.png --src-grid 15x1 --grid 4 -o smoke_4x4.png
    flipbook_tool.py generate --kind smoke --grid 8 -o smoke_8x8.png
    flipbook_tool.py generate-set --out-dir game/assets/vfx   # everything VfxTextureSet needs

Needs Pillow and numpy.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

try:
    import numpy as np
    from PIL import Image
except ImportError as _e:  # pragma: no cover
    sys.exit(f"flipbook_tool.py needs Pillow and numpy ({_e.name} missing): "
             "sudo pacman -S python-pillow python-numpy")

SHEET = 512
KINDS = ("dust", "smoke", "mist")


# ----------------------------------------------------------------- validate --
def validate(path: Path, grid: int, size: int = SHEET, hard_alpha: bool = False) -> list[str]:
    """-> list of problems (empty = fine). Warnings are prefixed with 'warning:'."""
    problems = []
    try:
        im = Image.open(path)
        im.load()
    except OSError as e:
        return [f"cannot read: {e}"]
    if im.size != (size, size):
        problems.append(f"size is {im.size[0]}x{im.size[1]}, expected {size}x{size}")
    if im.size[0] % grid or im.size[1] % grid:
        problems.append(f"size is not divisible by the {grid}x{grid} grid")
        return problems
    if grid not in (4, 8):
        problems.append(f"grid {grid} is not 4 or 8")
    if im.mode not in ("RGBA", "LA"):
        problems.append(f"mode {im.mode}: no alpha channel (soft sheets must be RGB + alpha)")
        return problems
    a = np.asarray(im.getchannel("A"), dtype=np.uint8)
    cw, ch = im.size[0] // grid, im.size[1] // grid
    empty, bleeding = [], []
    for i in range(grid * grid):
        cy, cx = divmod(i, grid)
        cell = a[cy * ch:(cy + 1) * ch, cx * cw:(cx + 1) * cw]
        if cell.max() < 8:
            empty.append(i)
        edge = max(cell[0].max(), cell[-1].max(), cell[:, 0].max(), cell[:, -1].max())
        if edge > 24:
            bleeding.append(i)
    if 0 in empty:
        problems.append("frame 0 (top-left) is empty")
    if empty:
        problems.append(f"warning: empty frame(s) {empty}: the particle disappears on those frames")
    if bleeding:
        problems.append(f"warning: alpha touches the cell border in frame(s) {bleeding[:8]}"
                        f"{'...' if len(bleeding) > 8 else ''}: neighbouring frames will bleed with mipmaps")
    if hard_alpha:
        mid = np.count_nonzero((a > 40) & (a < 215)) / a.size
        if mid > 0.05:
            problems.append(f"warning: {mid:.0%} of pixels are semi-transparent; clipped atlases want hard alpha")
    return problems


# ----------------------------------------------------------------- assemble --
def assemble(frames: list[Image.Image], grid: int, size: int = SHEET) -> Image.Image:
    want = grid * grid
    if len(frames) < want:
        # Stretch a shorter sequence over the sheet instead of leaving holes.
        frames = [frames[min(len(frames) - 1, int(i * len(frames) / want))] for i in range(want)]
    elif len(frames) > want:
        frames = [frames[int(i * len(frames) / want)] for i in range(want)]
    cell = size // grid
    sheet = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    for i, f in enumerate(frames):
        f = f.convert("RGBA")
        if f.size != (cell, cell):
            f = f.resize((cell, cell), Image.Resampling.LANCZOS)
        sheet.paste(f, ((i % grid) * cell, (i // grid) * cell))
    return sheet


def slice_sheet(im: Image.Image, cols: int, rows: int) -> list[Image.Image]:
    cw, ch = im.size[0] // cols, im.size[1] // rows
    return [im.crop((c * cw, r * ch, (c + 1) * cw, (r + 1) * ch)) for r in range(rows) for c in range(cols)]


# ----------------------------------------------------------------- generate --
def _noise(rng, size: int, octaves=(4, 8, 16, 32), tile: bool = False) -> np.ndarray:
    """Smooth value noise in 0..1 (bicubic-upsampled random grids)."""
    out = np.zeros((size, size), dtype=np.float32)
    amp, total = 1.0, 0.0
    for n in octaves:
        g = rng.random((n, n), dtype=np.float32)
        if tile:
            g = np.pad(g, ((0, 1), (0, 1)), mode="wrap")
            layer = Image.fromarray(g).resize((size + size // n, size + size // n), Image.Resampling.BICUBIC)
            layer = np.asarray(layer, dtype=np.float32)[:size, :size]
        else:
            layer = np.asarray(Image.fromarray(g).resize((size, size), Image.Resampling.BICUBIC), dtype=np.float32)
        out += layer * amp
        total += amp
        amp *= 0.5
    return np.clip(out / total, 0.0, 1.0)


def generate(kind: str, grid: int, size: int = SHEET, seed: int = 7) -> Image.Image:
    """Procedural puff sequence: tight and dense in frame 0, wide and thin at the end."""
    if kind not in KINDS:
        raise ValueError(f"kind must be one of {KINDS}")
    rng = np.random.default_rng(seed + KINDS.index(kind) * 101)
    cell = size // grid
    n = grid * grid
    yy, xx = np.mgrid[0:cell, 0:cell].astype(np.float32)
    u, v = (xx + 0.5) / cell * 2 - 1, (yy + 0.5) / cell * 2 - 1
    # The same noise field is scrolled and re-thresholded over time so the
    # shape evolves coherently instead of flickering.
    big = _noise(rng, cell * 3, octaves=(6, 12, 24, 48))
    detail = _noise(rng, cell * 3, octaves=(24, 48))
    params = {"dust": (0.30, 0.90, 0.95, 0.55), "smoke": (0.26, 0.92, 1.0, 0.75), "mist": (0.38, 0.92, 0.7, 0.35)}
    r0, r1, peak, contrast = params[kind]
    frames = []
    for i in range(n):
        t = i / max(1, n - 1)
        radius = r0 + (r1 - r0) * (1 - (1 - t) ** 2)
        ox, oy = int(cell * (0.4 + 0.9 * t)), int(cell * (0.6 - 0.5 * t))
        field = big[oy:oy + cell, ox:ox + cell] * 0.75 + detail[oy:oy + cell, ox:ox + cell] * 0.25
        # Billow: push the edge in and out with the noise, lift the puff a little.
        lift = -0.08 * t if kind != "mist" else 0.0
        d = np.sqrt(u * u + (v - lift) ** 2) / radius
        shape = np.clip(1.0 - d - (field - 0.5) * (0.9 if kind == "smoke" else 0.6), 0.0, 1.0)
        density = shape ** (1.0 + contrast) * (1.0 + contrast * 1.5)
        erode = np.clip((field - t * 0.42) * 3.0, 0.0, 1.0) if kind != "mist" else 1.0
        fade = (1.0 - 0.9 * t) ** 1.2 * min(1.0, t * n / 1.5 + 0.55)
        alpha = np.clip(density * erode, 0.0, 1.0) * fade * peak
        # Guarantee a clean cell border (no bleeding between frames in the mips).
        border = np.clip((1.0 - np.maximum(np.abs(u), np.abs(v))) * cell / 6.0, 0.0, 1.0)
        alpha *= border
        # Fake top-left lighting so the tinted sprite still reads as a volume.
        light = np.clip(0.78 + 0.22 * (-(u * 0.5 + v * 0.8)) * shape + (field - 0.5) * 0.25, 0.0, 1.0)
        rgba = np.dstack([light, light, light, alpha])
        frames.append(Image.fromarray((rgba * 255.0 + 0.5).astype(np.uint8), "RGBA"))
    return assemble(frames, grid, size)


def generate_dirt_mask(size: int = SHEET, seed: int = 11) -> Image.Image:
    """Seamless breakup mask for the dirt shader: R = mud (blotchy), G = dust (fine)."""
    rng = np.random.default_rng(seed)
    mud = _noise(rng, size, octaves=(4, 8, 16, 32), tile=True)
    mud = np.clip((mud - 0.42) * 3.2, 0.0, 1.0)
    dust = _noise(rng, size, octaves=(16, 32, 64, 128), tile=True)
    dust = np.clip((dust - 0.3) * 2.0, 0.0, 1.0)
    rgb = np.dstack([mud, dust, np.zeros_like(mud)])
    return Image.fromarray((rgb * 255.0 + 0.5).astype(np.uint8), "RGB")


def generate_droplet(size: int = 64) -> Image.Image:
    yy, xx = np.mgrid[0:size, 0:size].astype(np.float32)
    d = np.sqrt(((xx + 0.5) / size * 2 - 1) ** 2 + ((yy + 0.5) / size * 2 - 1) ** 2)
    a = np.clip(1.0 - d, 0.0, 1.0) ** 1.5
    rgba = np.dstack([np.ones_like(a), np.ones_like(a), np.ones_like(a), a])
    return Image.fromarray((rgba * 255.0 + 0.5).astype(np.uint8), "RGBA")


def generate_set(out_dir: Path, grid: int = 4, res_prefix: str | None = None, dest_root: Path | None = None,
                 texture_set_script: str = "res://vfx/vfx_texture_set.gd") -> dict:
    """Write the three soft flipbooks, the dirt mask, the droplet and (when the
    Godot paths are known) a VfxTextureSet .tres that points at them."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import godot_resources as gr
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    files = {}
    for kind in KINDS:
        p = out_dir / f"{kind}_flipbook_{grid}x{grid}.png"
        generate(kind, grid).save(p)
        gr.write_texture_import(p, "flipbook")
        files[f"{kind}_flipbook"] = p
    p = out_dir / "dirt_mask.png"
    generate_dirt_mask().save(p)
    gr.write_texture_import(p, "mask")
    files["dirt_mask"] = p
    p = out_dir / "droplet.png"
    generate_droplet().save(p)
    gr.write_texture_import(p, "flipbook")
    files["droplet"] = p
    if res_prefix and dest_root:
        import common
        ext = "".join(f'[ext_resource type="Texture2D" path="{common.res_path(dest_root, f, res_prefix)}" id="{k}"]\n'
                      for k, f in files.items())
        body = "".join(f'{k} = ExtResource("{k}")\n' for k in files)
        tres = out_dir / "vfx_texture_set.tres"
        tres.write_text(
            f'[gd_resource type="Resource" script_class="VfxTextureSet" load_steps={len(files) + 2} format=3]\n\n'
            f'[ext_resource type="Script" path="{texture_set_script}" id="script"]\n{ext}\n'
            f'[resource]\nscript = ExtResource("script")\n{body}soft_frames = {grid}\n', encoding="utf-8")
        files["texture_set"] = tres
    return files


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    v = sub.add_parser("validate", help="check sheets against the game's flipbook contract")
    v.add_argument("sheets", nargs="+", type=Path)
    v.add_argument("--grid", type=int, default=4, choices=[4, 8])
    v.add_argument("--size", type=int, default=SHEET)
    v.add_argument("--hard-alpha", action="store_true", help="sheet is an alpha-clipped atlas (clods, chips, leaves)")
    s = sub.add_parser("assemble", help="build a sheet from frame images or by re-slicing another sheet")
    s.add_argument("frames", nargs="+", type=Path)
    s.add_argument("--src-grid", help="COLSxROWS of the input when it is one sheet / strip, e.g. 15x1")
    s.add_argument("--grid", type=int, default=4, choices=[4, 8])
    s.add_argument("--size", type=int, default=SHEET)
    s.add_argument("-o", "--out", type=Path, required=True)
    g = sub.add_parser("generate", help="procedural soft puff sequence")
    g.add_argument("--kind", choices=KINDS, required=True)
    g.add_argument("--grid", type=int, default=4, choices=[4, 8])
    g.add_argument("--seed", type=int, default=7)
    g.add_argument("-o", "--out", type=Path, required=True)
    gs = sub.add_parser("generate-set", help="all procedural textures for VfxTextureSet")
    gs.add_argument("--out-dir", type=Path, required=True)
    gs.add_argument("--grid", type=int, default=4, choices=[4, 8])
    a = ap.parse_args(argv)

    if a.cmd == "validate":
        bad = 0
        for p in a.sheets:
            probs = validate(p, a.grid, a.size, a.hard_alpha)
            errors = [x for x in probs if not x.startswith("warning:")]
            print(f"{'FAIL' if errors else 'ok  '} {p}" + "".join(f"\n       {x}" for x in probs))
            bad += bool(errors)
        return 1 if bad else 0
    if a.cmd == "assemble":
        if a.src_grid:
            cols, rows = (int(x) for x in a.src_grid.lower().split("x"))
            frames = [f for p in a.frames for f in slice_sheet(Image.open(p).convert("RGBA"), cols, rows)]
        else:
            frames = [Image.open(p) for p in sorted(a.frames)]
        assemble(frames, a.grid, a.size).save(a.out)
        print(f"wrote {a.out} from {len(frames)} frame(s)")
        return 0
    if a.cmd == "generate":
        generate(a.kind, a.grid, seed=a.seed).save(a.out)
        print(f"wrote {a.out}")
        return 0
    for k, p in generate_set(a.out_dir, a.grid).items():
        print(f"{k:16s} {p}  {p.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())

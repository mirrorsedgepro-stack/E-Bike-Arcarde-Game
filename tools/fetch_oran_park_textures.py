#!/usr/bin/env python3
"""Textures and shared materials for the Oran Park 1:1 map.

    tools/fetch_oran_park_textures.py --dry-run      # resolve every asset id against the live APIs, print sizes
    tools/fetch_oran_park_textures.py                # the representative subset (9 sets, 2K) + atlases + materials
    tools/fetch_oran_park_textures.py --all          # all 18 sets
    tools/fetch_oran_park_textures.py --materials-only   # only (re)generate the atlases and the .tres files

Driven by tools/oran_park_textures.json (same schema as scripts/assets/texture_manifest.json; the download,
NormalGL selection and ORM packing are done by scripts/assets/fetch_textures.py + pack_orm.py, unchanged).

Output (mirror of res://assets, default assets_cache/oran_park; tools/install_oran_park.sh copies it into game/assets):

    textures/oran_park/<slot>/<slot>_albedo.png, _normal.png (OpenGL), _orm.png (AO=R, roughness=G, metallic=B), <slot>.tres
    textures/oran_park/trim_atlas/trim_atlas_albedo.png + _orm.png      4 x 4 window / door cells (procedural)
    textures/oran_park/road_marking_atlas/road_marking_atlas.png        4 columns: solid, dashed, double, give-way
    textures/oran_park/materials/<slot name>.tres                       one material per glb material slot
    textures/oran_park/materials/materials.json                         slot -> file, surface, tint flag

The chunk .glb files carry material NAMES only. The Godot loader replaces each surface's material with
materials/<name>.tres (see tools/examples/oran_park_chunk_loader.gd), so textures are stored once.
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

HERE = Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent / "scripts" / "assets"))
import common  # noqa: E402
from common import log  # noqa: E402
import fetch_textures  # noqa: E402
import godot_resources as gr  # noqa: E402
import oranpark  # noqa: E402
import oranpark_buildings as bld  # noqa: E402
import oranpark_roads as roads  # noqa: E402
import surfaces as sf  # noqa: E402

MANIFEST = HERE.parent / "oran_park_textures.json"
CELL = 512


# ------------------------------------------------------------------ atlases --
def _cell_painters():
    from PIL import ImageDraw

    FRAME, FRAME_L = (38, 40, 44), (225, 226, 224)
    GLASS_A, GLASS_B = (58, 78, 96), (22, 30, 40)

    def glass(d: ImageDraw.ImageDraw, o: ImageDraw.ImageDraw, box):
        x0, y0, x1, y1 = box
        for y in range(y0, y1):
            t = (y - y0) / max(1, y1 - y0)
            col = tuple(int(GLASS_A[i] + (GLASS_B[i] - GLASS_A[i]) * t) for i in range(3))
            d.line([(x0, y), (x1, y)], fill=col)
        # A soft diagonal reflection.
        w = x1 - x0
        d.polygon([(x0 + w * 0.15, y0), (x0 + w * 0.32, y0), (x0 + w * 0.12, y1), (x0, y1), (x0, y0 + (y1 - y0) * 0.7)],
                  fill=(84, 104, 120))
        o.rectangle(box, fill=(255, 20, 0))          # glass: smooth, dielectric

    def frame(d, o, box, w=14, col=FRAME):
        d.rectangle(box, outline=col, width=w)
        x0, y0, x1, y1 = box
        for b in ((x0, y0, x1, y0 + w), (x0, y1 - w, x1, y1), (x0, y0, x0 + w, y1), (x1 - w, y0, x1, y1)):
            o.rectangle(b, fill=(255, 110, 150))     # powder-coated aluminium

    def window(d, o, mullions=1, transom=False, col=FRAME, reveal=FRAME_L):
        d.rectangle((0, 0, CELL, CELL), fill=reveal)
        o.rectangle((0, 0, CELL, CELL), fill=(255, 200, 0))
        box = (18, 18, CELL - 18, CELL - 18)
        glass(d, o, box)
        frame(d, o, box, 16, col)
        for k in range(1, mullions + 1):
            x = box[0] + (box[2] - box[0]) * k // (mullions + 1)
            d.rectangle((x - 7, box[1], x + 7, box[3]), fill=col)
            o.rectangle((x - 7, box[1], x + 7, box[3]), fill=(255, 110, 150))
        if transom:
            y = box[1] + (box[3] - box[1]) // 3
            d.rectangle((box[0], y - 6, box[2], y + 6), fill=col)

    def door(d, o, col=(52, 56, 62), panels=3, glazed=False):
        d.rectangle((0, 0, CELL, CELL), fill=FRAME_L)
        o.rectangle((0, 0, CELL, CELL), fill=(255, 200, 0))
        d.rectangle((26, 14, CELL - 26, CELL), fill=col)
        o.rectangle((26, 14, CELL - 26, CELL), fill=(255, 130, 0))
        for k in range(panels):
            y0 = 40 + k * (CELL - 60) // panels
            y1 = y0 + (CELL - 60) // panels - 22
            box = (70, y0, CELL - 70, y1)
            if glazed and k == 0:
                glass(d, o, box)
            d.rectangle(box, outline=tuple(min(255, c + 26) for c in col), width=6)
        d.ellipse((CELL - 96, CELL // 2 - 14, CELL - 68, CELL // 2 + 14), fill=(190, 190, 186))
        o.ellipse((CELL - 96, CELL // 2 - 14, CELL - 68, CELL // 2 + 14), fill=(255, 70, 255))

    def slats(d, o, col, n, gap_col=None, metal=120):
        d.rectangle((0, 0, CELL, CELL), fill=col)
        o.rectangle((0, 0, CELL, CELL), fill=(255, 115, metal))
        gap_col = gap_col or tuple(max(0, c - 46) for c in col)
        for k in range(1, n):
            y = k * CELL // n
            d.rectangle((0, y - 2, CELL, y + 2), fill=gap_col)
            d.line([(0, y + 4), (CELL, y + 4)], fill=tuple(min(255, c + 18) for c in col), width=2)
        d.rectangle((0, 0, CELL - 1, CELL - 1), outline=tuple(max(0, c - 60) for c in col), width=10)

    def solar(d, o):
        d.rectangle((0, 0, CELL, CELL), fill=(196, 198, 200))
        o.rectangle((0, 0, CELL, CELL), fill=(255, 90, 200))
        d.rectangle((14, 14, CELL - 14, CELL - 14), fill=(16, 24, 48))
        o.rectangle((14, 14, CELL - 14, CELL - 14), fill=(255, 26, 0))
        for k in range(1, 6):
            x = 14 + k * (CELL - 28) // 6
            d.line([(x, 14), (x, CELL - 14)], fill=(52, 66, 100), width=3)
        for k in range(1, 10):
            y = 14 + k * (CELL - 28) // 10
            d.line([(14, y), (CELL - 14, y)], fill=(52, 66, 100), width=3)

    def hvac(d, o):
        d.rectangle((0, 0, CELL, CELL), fill=(168, 172, 174))
        o.rectangle((0, 0, CELL, CELL), fill=(255, 110, 190))
        d.ellipse((60, 60, CELL - 60, CELL - 60), fill=(40, 44, 48))
        for r in range(70, 200, 26):
            d.ellipse((CELL // 2 - r, CELL // 2 - r, CELL // 2 + r, CELL // 2 + r), outline=(120, 124, 128), width=5)
        d.line([(60, CELL // 2), (CELL - 60, CELL // 2)], fill=(120, 124, 128), width=8)
        d.line([(CELL // 2, 60), (CELL // 2, CELL - 60)], fill=(120, 124, 128), width=8)

    def shopfront(d, o):
        d.rectangle((0, 0, CELL, CELL), fill=(60, 62, 66))
        o.rectangle((0, 0, CELL, CELL), fill=(255, 110, 150))
        d.rectangle((0, 0, CELL, 70), fill=(46, 48, 52))                    # awning / sign band
        for k in range(3):
            x0 = 12 + k * (CELL - 24) // 3
            box = (x0 + 6, 84, x0 + (CELL - 24) // 3 - 6, CELL - 46)
            glass(d, o, box)
        d.rectangle((0, CELL - 40, CELL, CELL), fill=(70, 72, 74))          # kick plate

    return {
        "house_window": lambda d, o: window(d, o, 1),
        "house_window_small": lambda d, o: window(d, o, 0),
        "front_door": lambda d, o: door(d, o, (58, 44, 36), 3, glazed=True),
        "garage_door": lambda d, o: slats(d, o, (206, 204, 196), 4, metal=40),
        "shopfront": shopfront,
        "strip_window": lambda d, o: window(d, o, 3, col=(70, 74, 80), reveal=(150, 152, 154)),
        "glass_door": lambda d, o: window(d, o, 1, transom=True, col=(52, 54, 58), reveal=(60, 62, 66)),
        "roller_door": lambda d, o: slats(d, o, (176, 182, 186), 22, metal=170),
        "office_window": lambda d, o: window(d, o, 2, transom=True, col=(64, 68, 74), reveal=(150, 152, 154)),
        "solar_panel": solar,
        "hvac_top": hvac,
        "steel_door": lambda d, o: door(d, o, (88, 96, 104), 1),
        "sliding_door": lambda d, o: window(d, o, 1, col=(38, 40, 44)),
        "highlight_window": lambda d, o: window(d, o, 4, col=(96, 100, 104), reveal=(150, 152, 154)),
        "louvre": lambda d, o: slats(d, o, (150, 154, 158), 12, metal=150),
        "blank": lambda d, o: (d.rectangle((0, 0, CELL, CELL), fill=(128, 128, 128)),
                               o.rectangle((0, 0, CELL, CELL), fill=(255, 200, 0))),
    }


def make_trim_atlas(out_dir: Path) -> dict:
    """4 x 4 cells (512 px each): albedo (sRGB) and ORM. Cell order = oranpark_buildings.ATLAS."""
    from PIL import Image, ImageDraw
    n = bld.ATLAS_N
    albedo = Image.new("RGB", (n * CELL, n * CELL), (128, 128, 128))
    orm = Image.new("RGB", (n * CELL, n * CELL), (255, 200, 0))
    painters = _cell_painters()
    for name, (idx, *_rest) in bld.ATLAS.items():
        a, o = Image.new("RGB", (CELL, CELL)), Image.new("RGB", (CELL, CELL), (255, 200, 0))
        painters[name](ImageDraw.Draw(a), ImageDraw.Draw(o))
        albedo.paste(a, ((idx % n) * CELL, (idx // n) * CELL))
        orm.paste(o, ((idx % n) * CELL, (idx // n) * CELL))
    out_dir.mkdir(parents=True, exist_ok=True)
    pa, po = out_dir / "trim_atlas_albedo.png", out_dir / "trim_atlas_orm.png"
    albedo.save(pa, optimize=True)
    orm.save(po, optimize=True)
    gr.write_texture_import(pa, "albedo")
    gr.write_texture_import(po, "orm")
    return {"albedo": pa, "orm": po}


def make_marking_atlas(out_dir: Path) -> dict:
    """256 x 1024 RGBA, v spans 12 m of road: solid | dashed 3 m on, 9 m off | double | give-way teeth."""
    from PIL import Image, ImageDraw
    w, h = 256, 1024
    img = Image.new("RGBA", (w, h), (235, 235, 230, 0))
    d = ImageDraw.Draw(img)
    white = (235, 235, 230, 255)
    d.rectangle((2, 0, 61, h), fill=white)                               # solid
    d.rectangle((66, 0, 125, h // 4), fill=white)                        # dashed: 3 m of 12 m
    d.rectangle((130, 0, 150, h), fill=white)                            # double: two lines
    d.rectangle((170, 0, 190, h), fill=white)
    for k in range(10):                                                  # give-way: 0.6 m on / 0.6 m off
        d.rectangle((194, k * h // 10, 253, k * h // 10 + h // 20), fill=white)
    out_dir.mkdir(parents=True, exist_ok=True)
    p = out_dir / "road_marking_atlas.png"
    img.save(p, optimize=True)
    gr.write_texture_import(p, "albedo")
    return {"albedo": p}


# ---------------------------------------------------------------- materials --
def _color(c) -> str:
    return f"Color({c[0]:g}, {c[1]:g}, {c[2]:g}, 1)"


def material_text(name: str, spec: dict, tex: dict | None, uv_scale: float) -> str:
    """ORMMaterial3D when textures exist, else a flat StandardMaterial3D with the same options."""
    ext, body = [], []
    kind = "ORMMaterial3D" if tex and "orm" in tex else "StandardMaterial3D"
    if tex:
        ext.append(f'[ext_resource type="Texture2D" path="{tex["albedo"]}" id="albedo"]')
        body.append('albedo_texture = ExtResource("albedo")')
        if "orm" in tex:
            ext.append(f'[ext_resource type="Texture2D" path="{tex["orm"]}" id="orm"]')
            body.append('orm_texture = ExtResource("orm")')
            body.append("ao_enabled = true")
        if "normal" in tex:
            ext.append(f'[ext_resource type="Texture2D" path="{tex["normal"]}" id="normal"]')
            body += ["normal_enabled = true", 'normal_texture = ExtResource("normal")']
    else:
        body.append(f"albedo_color = {_color(spec.get('fallback_color', (0.7, 0.7, 0.7)))}")
    if kind == "StandardMaterial3D":
        body.append(f"roughness = {float(spec.get('roughness', 0.8)):g}")
        body.append(f"metallic = {float(spec.get('metallic', 0.0)):g}")
    if spec.get("vertex_tint"):
        # glTF COLOR_0 is linear; the chunk files store the tint that way.
        body.append("vertex_color_use_as_albedo = true")
    if spec.get("alpha_scissor"):
        body += ["transparency = 2", "alpha_scissor_threshold = 0.5"]
    if uv_scale != 1.0 and tex and not spec.get("atlas"):
        body.append(f"uv1_scale = Vector3({uv_scale:g}, {uv_scale:g}, {uv_scale:g})")
    body.append("texture_filter = 5" if spec.get("surface") else "texture_filter = 3")
    body.append(f'metadata/slot = "{name}"')
    if spec.get("surface"):
        body.append(f'metadata/surface = {sf.SURFACE_ID[spec["surface"]]}')
        body.append(f'metadata/surface_name = "{spec["surface"]}"')
    head = f'[gd_resource type="{kind}" load_steps={len(ext) + 1} format=3]'
    return "\n".join([head, ""] + ext + ([""] if ext else []) + ["[resource]"] + body) + "\n"


def write_materials(manifest: dict, dest: Path, res_prefix: str) -> dict:
    sub = manifest.get("subdir", "")
    tex_root = dest / "textures" / sub
    mdir = tex_root / "materials"
    mdir.mkdir(parents=True, exist_ok=True)
    slots = {s["slot"]: s for s in manifest["slots"]}
    atlas = {"trim_atlas": make_trim_atlas(tex_root / "trim_atlas"),
             "road_marking_atlas": make_marking_atlas(tex_root / "road_marking_atlas")}
    uv_unit = float(oranpark.Config().raw["buildings"]["uv_metres_per_unit"])
    index, textured = {}, 0
    wanted = set(bld.MATERIALS) | {bld.LOD2_MATERIAL} | set(roads.ROAD_MATERIALS)
    missing = wanted - set(manifest["materials"])
    if missing:
        raise SystemExit(f"error: tools/oran_park_textures.json has no material entry for: {sorted(missing)}")
    for name, spec in manifest["materials"].items():
        tex, scale = None, 1.0
        if spec.get("atlas"):
            files = atlas[spec["atlas"]]
            tex = {k: common.res_path(dest, p, res_prefix) for k, p in files.items()}
        elif spec.get("texture"):
            slot = spec["texture"]
            d = tex_root / slot
            if (d / f"{slot}_albedo.png").is_file() and (d / f"{slot}_orm.png").is_file():
                tex = {"albedo": common.res_path(dest, d / f"{slot}_albedo.png", res_prefix),
                       "orm": common.res_path(dest, d / f"{slot}_orm.png", res_prefix)}
                if (d / f"{slot}_normal.png").is_file():
                    tex["normal"] = common.res_path(dest, d / f"{slot}_normal.png", res_prefix)
                # Meshes use 1 UV unit = uv_unit metres; a texture that covers tile_size_m repeats accordingly.
                scale = uv_unit / float(slots[slot].get("tile_size_m", uv_unit))
        path = mdir / f"{name}.tres"
        path.write_text(material_text(name, spec, tex, scale), encoding="utf-8")
        textured += tex is not None
        index[name] = {"file": common.res_path(dest, path, res_prefix), "textured": tex is not None,
                       "texture": spec.get("texture") or spec.get("atlas"), "vertex_tint": bool(spec.get("vertex_tint")),
                       "surface": sf.SURFACE_ID[spec["surface"]] if spec.get("surface") else None}
    common.save_json(mdir / "materials.json", {
        "schema": 1, "note": "glb material name -> shared material. Swap by name at load time.",
        "uv_metres_per_unit": uv_unit, "atlas_cells": {k: v[0] for k, v in bld.ATLAS.items()},
        "atlas_grid": bld.ATLAS_N, "materials": index})
    log(f"materials: {len(index)} written to {mdir} ({textured} textured, {len(index) - textured} flat-colour fallbacks)")
    return index


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--dest", type=Path, help="mirror of res://assets (default: paths.out in tools/oran_park.json)")
    ap.add_argument("--res-prefix", default="res://assets")
    ap.add_argument("--all", action="store_true", help="fetch every set, not only the representative ones")
    ap.add_argument("--only", action="append", default=[], metavar="SLOT")
    ap.add_argument("--res", choices=["1K", "2K", "4K"])
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--materials-only", action="store_true")
    a = ap.parse_args(argv)
    cfg = oranpark.Config()
    dest = (a.dest or cfg.out_dir).resolve()
    manifest = common.load_json(MANIFEST)
    rc = 0
    if not a.materials_only:
        args = ["--manifest", str(MANIFEST), "--dest", str(dest), "--res-prefix", a.res_prefix]
        only = a.only or ([] if (a.all or a.dry_run) else [s["slot"] for s in manifest["slots"] if s.get("representative")])
        for s in only:
            args += ["--only", s]
        for flag, on in (("--dry-run", a.dry_run), ("--force", a.force)):
            if on:
                args.append(flag)
        if a.res:
            args += ["--res", a.res]
        rc = fetch_textures.main(args)
    if not a.dry_run:
        write_materials(manifest, dest, a.res_prefix)
    return rc


if __name__ == "__main__":
    sys.exit(main())

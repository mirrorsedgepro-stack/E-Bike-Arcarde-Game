"""Writers for Godot 4 text resources and `.import` sidecars (stdlib only).

Why sidecars: Godot keeps per-file import settings in `<file>.import`. When a
sidecar that only names the importer and its `[params]` exists before the first
import, the editor (or `godot --headless --import`) uses those parameters and
fills in the rest (uid, cache path) itself. That gives every fetched texture
the right compression settings without an EditorImportPlugin and without
anybody clicking through the Import dock.

Settings follow docs/ARCHITECTURE.md §8.1:
  VRAM Compressed + High Quality  -> BPTC (BC7; BC6H for HDR) on desktop
  normal maps                     -> RGTC two-channel
  mipmaps                         -> always generated
"""
from __future__ import annotations

from pathlib import Path

# compress/mode values of the "texture" importer.
COMPRESS_LOSSLESS = 0
COMPRESS_VRAM = 2


def _fmt(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v)
    return '"' + str(v).replace("\\", "\\\\").replace('"', '\\"') + '"'


def texture_import_text(kind: str) -> str:
    """kind: albedo | normal | orm | height | mask | flipbook | hdri | ui"""
    params = {
        "compress/mode": COMPRESS_VRAM,
        "compress/high_quality": True,
        "compress/lossy_quality": 0.7,
        "compress/hdr_compression": 1,
        "compress/normal_map": 0,
        "compress/channel_pack": 0,
        "mipmaps/generate": True,
        "mipmaps/limit": -1,
        "roughness/mode": 0,
        "roughness/src_normal": "",
        "process/fix_alpha_border": True,
        "process/premult_alpha": False,
        "process/normal_map_invert_y": False,
        "process/hdr_as_srgb": False,
        "process/hdr_clamp_exposure": False,
        "process/size_limit": 0,
        # 0 = leave the file alone when it is first used in 3D. Without this the
        # editor rewrites the sidecar the first time a material samples it.
        "detect_3d/compress_to": 0,
    }
    if kind == "normal":
        params["compress/normal_map"] = 1  # Enable -> RGTC (BC5)
        params["compress/high_quality"] = False
    elif kind in ("height", "mask"):
        params["compress/high_quality"] = False  # single channel: BC4/BC1 is enough
    elif kind == "flipbook":
        params["process/fix_alpha_border"] = True
    elif kind == "hdri":
        params["process/fix_alpha_border"] = False
    elif kind == "ui":
        params["compress/mode"] = COMPRESS_LOSSLESS
        params["mipmaps/generate"] = False
    lines = ["[remap]", "", 'importer="texture"', 'type="CompressedTexture2D"', "", "[params]", ""]
    lines += [f"{k}={_fmt(v)}" for k, v in params.items()]
    return "\n".join(lines) + "\n"


def write_texture_import(image_path: Path, kind: str, *, overwrite: bool = False) -> Path:
    """Write `<image>.import` unless Godot already owns one (it then has a uid)."""
    sidecar = image_path.with_name(image_path.name + ".import")
    if sidecar.exists() and not overwrite:
        try:
            if "uid=" in sidecar.read_text(encoding="utf-8"):
                return sidecar  # imported already; keep the engine's copy
        except OSError:
            pass
    sidecar.write_text(texture_import_text(kind), encoding="utf-8")
    return sidecar


def _vec3(v) -> str:
    return f"Vector3({v[0]:g}, {v[1]:g}, {v[2]:g})"


def orm_material_text(*, albedo: str, normal: str | None, orm: str, height: str | None = None,
                      uv_scale: float = 1.0, albedo_color=(1.0, 1.0, 1.0, 1.0),
                      anisotropic: bool = False, metadata: dict | None = None,
                      normal_scale: float = 1.0, alpha_scissor: bool = False) -> str:
    """An ORMMaterial3D: one texture carries AO (R), roughness (G), metallic (B)."""
    ext = [("albedo", albedo), ("orm", orm)]
    if normal:
        ext.append(("normal", normal))
    if height:
        ext.append(("height", height))
    out = [f'[gd_resource type="ORMMaterial3D" load_steps={len(ext) + 1} format=3]', ""]
    for key, path in ext:
        out.append(f'[ext_resource type="Texture2D" path="{path}" id="{key}"]')
    out += ["", "[resource]"]
    out.append('albedo_texture = ExtResource("albedo")')
    if tuple(albedo_color) != (1.0, 1.0, 1.0, 1.0):
        c = albedo_color
        out.append(f"albedo_color = Color({c[0]:g}, {c[1]:g}, {c[2]:g}, {c[3]:g})")
    if alpha_scissor:
        # Opacity lives in the albedo alpha; clip it (opaque pass, no sorting).
        out.append("transparency = 2")
        out.append("alpha_scissor_threshold = 0.5")
    out.append('orm_texture = ExtResource("orm")')
    if normal:
        out.append("normal_enabled = true")
        if normal_scale != 1.0:
            out.append(f"normal_scale = {normal_scale:g}")
        out.append('normal_texture = ExtResource("normal")')
    out.append("ao_enabled = true")
    if height:
        # Parallax is off by default on the iGPU target; the texture is only
        # referenced so a quality tier can switch heightmap_enabled on.
        out.append("heightmap_enabled = false")
        out.append('heightmap_texture = ExtResource("height")')
    if uv_scale != 1.0:
        out.append(f"uv1_scale = {_vec3((uv_scale, uv_scale, uv_scale))}")
    # BaseMaterial3D.TextureFilter: 3 = linear + mipmaps, 5 = + anisotropic
    out.append(f"texture_filter = {5 if anisotropic else 3}")
    for k, v in (metadata or {}).items():
        out.append(f"metadata/{k} = {_fmt(v)}")
    return "\n".join(out) + "\n"


def environment_text(*, panorama: str, sky_energy: float = 1.0, ambient_energy: float = 1.0,
                     exposure: float = 1.0, sky_rotation_deg: float = 0.0,
                     fog: dict | None = None, glow: bool = False,
                     metadata: dict | None = None) -> str:
    """Environment + Sky + PanoramaSkyMaterial tuned for an integrated GPU.

    No SDFGI / SSR / SSIL / volumetric fog. Radiance 128 px, incremental
    filtering so a time-of-day swap does not hitch.
    """
    import math
    out = ['[gd_resource type="Environment" load_steps=4 format=3]', "",
           f'[ext_resource type="Texture2D" path="{panorama}" id="pano"]', "",
           '[sub_resource type="PanoramaSkyMaterial" id="sky_material"]',
           'panorama = ExtResource("pano")',
           "filter = true",
           f"energy_multiplier = {sky_energy:g}", "",
           '[sub_resource type="Sky" id="sky"]',
           'sky_material = SubResource("sky_material")',
           "process_mode = 2",   # Sky.PROCESS_MODE_INCREMENTAL
           "radiance_size = 2",  # Sky.RADIANCE_SIZE_128
           "", "[resource]",
           "background_mode = 2",  # Environment.BG_SKY
           'sky = SubResource("sky")']
    if sky_rotation_deg:
        out.append(f"sky_rotation = {_vec3((0.0, math.radians(sky_rotation_deg), 0.0))}")
    out += ["ambient_light_source = 3",      # AMBIENT_SOURCE_SKY
            f"ambient_light_sky_contribution = 1.0",
            f"ambient_light_energy = {ambient_energy:g}",
            "reflected_light_source = 2",    # REFLECTION_SOURCE_SKY
            "tonemap_mode = 2",              # TONE_MAPPER_FILMIC
            f"tonemap_exposure = {exposure:g}",
            "tonemap_white = 6.0",
            "ssr_enabled = false",
            "ssao_enabled = false",
            "ssil_enabled = false",
            "sdfgi_enabled = false",
            f"glow_enabled = {_fmt(bool(glow))}",
            "volumetric_fog_enabled = false"]
    if fog:
        c = fog.get("color", (0.6, 0.65, 0.7))
        out += ["fog_enabled = true",
                f"fog_light_color = Color({c[0]:g}, {c[1]:g}, {c[2]:g}, 1)",
                f"fog_density = {fog.get('density', 0.001):g}",
                f"fog_sky_affect = {fog.get('sky_affect', 0.3):g}",
                "fog_aerial_perspective = 0.5"]
    else:
        out.append("fog_enabled = false")
    for k, v in (metadata or {}).items():
        out.append(f"metadata/{k} = {_fmt(v)}")
    return "\n".join(out) + "\n"

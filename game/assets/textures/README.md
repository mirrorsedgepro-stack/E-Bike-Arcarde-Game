# PBR texture sets

One folder per slot of `scripts/assets/texture_manifest.json`:

    <slot>/<slot>_albedo.png   sRGB colour (alpha only when the source has opacity)
    <slot>/<slot>_normal.png   tangent-space normal, OpenGL (+Y)
    <slot>/<slot>_orm.png      R = ambient occlusion, G = roughness, B = metallic
    <slot>/<slot>.tres         ORMMaterial3D using the three maps

`generated/` holds the procedural liveries and road markings from
`gen_liveries.py`. Fetch with `scripts/assets/fetch_textures.py`.

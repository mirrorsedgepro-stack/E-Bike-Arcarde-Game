# Map data

This directory is filled by an install step; nothing here is committed except this file.

## Oran Park 1:1 (primary map)

Built into `assets_cache/oran_park/` by the tools in `tools/` and copied here by
`tools/install_oran_park.sh`. Formats, axes and schemas: `docs/ORAN_PARK.md`.

    index.json, ATTRIBUTION.txt             coordinate facts, sizes, credits
    road_graph.json, road_graph.bin         left-hand-traffic lane graph (whole map)
    heightmaps/chunk_XX_YY.exr              512 x 512 float32 metres (client terrain)
    heightmaps/chunk_XX_YY.r16              same samples, uint16; scale in heightmaps/tiles.json
    surface/s_XX_YY.png                     512 x 512 ebike::Surface id per cell (255 = water)
    server/heightfields/chunk_XX_YY.h16     65 x 65 uint16 for the headless server (+ .s8 surface ids)
    chunks/chunk_XX_YY.json                 roads, paths, intersections, areas, points
    chunks/roads/chunk_XX_YY_roads.glb      road, kerb, footpath, marking meshes
    chunks/visual/chunk_XX_YY.glb           buildings: lod0_cIJ, lod1_cIJ, lod2
    chunks/collision/chunk_XX_YY_col.glb    building collision prisms
    chunks/collision/chunk_XX_YY_bld.json   building footprints and heights

XX = cx (west to east), YY = cz (north to south), both 00-15. Chunk (cx, cz) has
its north-west corner at (cx * 1000 - 8000, cz * 1000 - 8000); +x east, +z south,
+y up; 1 unit = 1 m. Meshes in the .glb files are relative to that corner.
Materials are referenced by name and live in `res://assets/textures/oran_park/materials/`.

`heightmaps/`, `surface/` and `server/` carry a `.gdignore`: they are read as
files, not imported.

## Sydney (Phase 0 tool)

`scripts/assets/build_map_data.py` writes the older layout (`heightmaps/h_XX_YY.png`,
256 px surface rasters, `chunks/chunk_XX_YY.json`, `index.json`) into the same
directory. It is kept for tests and small experiments; do not install both maps.

Map data (c) OpenStreetMap contributors, ODbL 1.0. Other credits: ATTRIBUTION.txt
and docs/ATTRIBUTION.md.

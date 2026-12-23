# Sydney map data

Written by `scripts/assets/build_map_data.py`:

    heightmaps/h_XX_YY.png    513 x 513, 16-bit; scale and origin in heightmaps/tiles.json
    heightmaps/h_XX_YY.r16    512 x 512 raw tiles for Terrain3D (--r16)
    surface/s_XX_YY.png       256 x 256, ebike::Surface id per cell (255 = water)
    chunks/chunk_XX_YY.json   roads, paths, intersections, graph edges, buildings, areas
    index.json                counts, sources, attribution

XX = cx (west to east), YY = cz (north to south). `heightmaps/` and
`surface/` carry a `.gdignore`: they are importer input, not run-time
resources. Map data (c) OpenStreetMap contributors, ODbL 1.0.

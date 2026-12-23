# Oran Park 1:1 map: data pipeline and chunk format

The primary multiplayer map is a 16 km × 16 km square centred on Oran Park Town Centre (NSW) at true scale:
1 Godot unit = 1 MGA56 grid metre. This document is the hand-off for everyone who loads the data (client
streaming, the ARM64 server, traffic and police AI, venue builders). It covers the coordinate system, how to
build the data from a clean clone, the exact file formats, what was run and measured, and every place where the
pipeline departs from the original map brief.

Status on 2026-12-23: the whole map was built end to end (OSM, lane graph, terrain tiles, road meshes, 55,270
buildings, textures). **Elevation is still the 30 m Copernicus fallback**, so every output carries
`low_res_fallback: true`. The 1 m / 2 m NSW LiDAR has to be downloaded by a person (§3); the pipeline ingests it
without code changes.

## 1. Coordinates

| Item | Value |
|---|---|
| CRS | GDA2020 / MGA zone 56, `EPSG:7856` |
| Origin `(0, 0, 0)` | lat −33.9996, lon 150.7440 → E 291,641.982 m, N 6,235,593.872 m |
| Playable square | origin ± 8,000 m in easting and northing: E 283,641.982 … 299,641.982, N 6,227,593.872 … 6,243,593.872 |
| Axes | east → +X, north → −Z, up → +Y. `x = E − E0`, `z = −(N − N0)`, `y` = height in metres (AHD with LiDAR, EGM2008 with the fallback) |
| Chunks | 16 × 16 of 1,000 m. `cx` 0 (west) … 15 (east), `cz` 0 (north) … 15 (south). North-west corner of chunk `(cx, cz)` = `(cx·1000 − 8000, cz·1000 − 8000)`. `chunk_id = cz·16 + cx` |
| File stem | `chunk_%02d_%02d` of `(cx, cz)`, e.g. `chunk_08_08` is the chunk whose north-west corner is the origin |

The chunk convention is the one already used by `game/net/net_protocol.gd` (`GRID 16`, `CHUNK_SIZE 1000`,
`WORLD_MIN −8000`) and by the Phase 0 map data. The town centre sits on the corner shared by chunks (7,7), (8,7),
(7,8) and (8,8).

**The square is defined in metres, not by the WGS84 box of the brief.** The brief's box
(`[150.6517, −34.0717, 150.8363, −33.9275]`) is about 17.0 km wide and does not contain the square: the
south-east corner of the square is at latitude −34.0733. The box is therefore used only as a download envelope,
padded to `[150.6517, −34.07602, 150.8363, −33.92312]` (the square plus 300 m, united with the brief's box).

**A transverse Mercator grid is not distortion-free.** In this square:

| | Origin | West edge | East edge |
|---|---:|---:|---:|
| Grid scale factor | 1.000135 | 1.000177 | 1.000095 |
| Grid convergence (grid north is east of true north) | 1.262° | 1.31° | 1.21° |

A 16 km line in the game is about 2.2 m longer than the same line on the ellipsoid, and the scale varies by
about 1.3 m across the map. Game "north" (−Z) points 1.26° east of true north. Both are far below what a rider
can notice; they matter only when someone overlays GPS tracks or survey data, in which case project through
`EPSG:7856` (as `scripts/assets/oranpark.py` does) instead of assuming a local tangent plane.

`python3 scripts/assets/oranpark.py` prints these numbers; `map_data/index.json` stores them under `distortion`.

## 2. Build from a clean clone

Tools needed (all present on the build machine): Python 3 with `numpy`, `shapely`, `pyproj`, `Pillow`, `osmium`
(pyosmium) and GDAL's Python bindings; `curl`, `jq`, `rsync`; Godot 4.8. Blender is optional (§5.3). The
`osmium` command-line tool, rasterio and SciPy are **not** needed.

```bash
# 1. OpenStreetMap: download Geofabrik Australia (984 MB, resumable, md5-checked), clip, write layers
tools/fetch_oran_park_osm.sh                    # ~4 min after the download; --overpass = small quick mode
# 1b. optional: building footprints for streets OSM has not mapped yet (see §6, deviation 12)
python3 tools/fetch_oran_park_footprints.py
# 2. elevation: put the ELVIS GeoTIFFs into raw_data/dem/ first (§3). Without them the 30 m fallback is used.
python3 tools/build_oran_park_terrain.py        # 36 s
# 3. lane graph, per-chunk JSON, road meshes
python3 tools/build_oran_park_roads.py          # 40 s
# 4. buildings
python3 tools/build_oran_park_chunks.py --jobs 8                                  # 75 s, direct GLB writer
#    or: blender --background --python tools/build_oran_park_chunks.py -- --jobs 8   (same data through bpy)
# 4b. grindable rails (also runs as the last stage of step 4 unless --no-rails; docs/GRIND_RAILS.md)
python3 tools/propose_oran_park_hero_sites.py --write   # once: pads of the curated grind zones (30 s)
python3 tools/extract_oran_park_rails.py --chunks all   # 4-8 s on 16 cores; writes only chunks/rails/
godot --headless --path game -s res://world/hero_spots/export_hero_rails.gd   # only after editing a hero zone; then rerun the line above
# 5. textures, trim atlas, shared materials
python3 tools/fetch_oran_park_textures.py --all # 19 sets, ~300 MiB download; default = 9 representative sets
# 6. venue proposals (optional), index and credits
python3 tools/propose_oran_park_venues.py --write
python3 tools/build_oran_park_index.py
# 7. install into the Godot project (run by the lead; nothing above writes under game/)
tools/install_oran_park.sh                      # copies assets_cache/oran_park/{map_data,textures/oran_park}
godot --headless --path game --import
```

Order matters for 2 → 3 → 4: roads and buildings read the conformed height grid, and both rebuild when it
changes. Every step accepts `--chunks x0,z0,x1,z1` (several blocks separated by `;`) for partial builds; the
building tool skips chunks whose inputs and settings are unchanged. `tools/install_oran_park.sh --chunks …`
installs a block, `--server` installs only what the headless server needs, `--link` symlinks instead of copying.

Working directories (both git-ignored): `raw_data/` (downloads and intermediates, 1.3 GB including the
Australia extract) and `assets_cache/oran_park/` (the installable result, 1.0 GB of map data + 0.35 GB of
textures; the reference renders are in `assets_cache/oran_park/verify_shots/`). Settings live in `tools/oran_park.json`.

## 3. Elevation: what to download from ELVIS

The fallback elevation is Copernicus GLO-30: a 30 m **surface** model (it includes roofs and tree canopy).
The pipeline filters and smooths it into something continuous, but it cannot show kerbs, batters, creek banks
or the shape of a pump track. Real terrain needs the NSW LiDAR, which ELVIS only delivers through an e-mailed
link, so a person has to request it:

- [ ] Open <https://elevation.fsdf.org.au/>.
- [ ] Choose "Order data" and enter the area by coordinates:
      **N −33.9231, S −34.0761, W 150.6517, E 150.8363** (the padded envelope; the brief's box is too short in
      the south). If the portal refuses the area as too large, split it into a north and a south half at
      latitude −34.0.
- [ ] In the result list open **NSW Government – Spatial Services → DEMs** and tick every **1 Metre** tile
      (LiDAR-derived, delivered as 2 km × 2 km GeoTIFFs; expect on the order of 80–100 tiles, roughly
      1–1.5 GB). Where 1 m tiles are missing, tick the **2 Metre** tiles for the gap, then 5 Metre.
      Do not select point clouds (LAS/LAZ) or the 1-second SRTM products.
      The tile and file counts are estimates: they were not checked against the portal.
- [ ] Enter an e-mail address, submit, wait for the link, download and unzip.
- [ ] Put all `.tif` files (any sub-folders are fine) into `raw_data/dem/`. Keep the delivery's metadata /
      licence file next to them.
- [ ] Run steps 2–4 and 6–7 of §2 again. `terrain_report.json` then lists the files used, and
      `low_res_fallback` turns false when they cover the whole square (partly covered builds stay flagged and
      report the fallback share).

The ingest builds a VRT of everything in `raw_data/dem/` (mixed resolutions and CRSs are fine), warps it to
`EPSG:7856` at 2 m as `raw_data/dem/oran_park_16km_2m.tif` (bilinear, the intermediate the brief asks for) and
resamples to the node grid. Holes are filled from the fallback.

Licence: the Spatial Services website states that its material is under CC BY 4.0 with the attribution
"© State of New South Wales" (checked 2026-12-23). The wording that applies to an ELVIS delivery is in the
metadata that comes with it and has **not** been checked, because nothing was ordered. `docs/ATTRIBUTION.md`
carries the notice text to use.

## 4. Terrain

### 4.1 Grids

- **Node grid:** 8,193 × 8,193 heights at 1000 / 512 = **1.953125 m** (not 2 m). 512 samples per 1 km chunk is
  what Terrain3D wants: `region_size 512`, `vertex_spacing 1.953125`, and chunk `(cx, cz)` is exactly region
  `(cx − 8, cz − 8)`. At 2 m a chunk would be 500 samples, which is not a legal region size, and at 1 m the map
  would be 1,024 regions' worth of data (4× the memory) on a machine that already struggles with 256.
- **Two versions of the height grid:**
  - *ground truth* `T`: roads graded, building pads levelled. The lane graph, the server height fields, building
    floors and road meshes all use `T`.
  - *client terrain* = `T` minus 0.08 m under sealed road and path meshes, so that the road mesh (at `T`) never
    z-fights the terrain. This is what the EXR / r16 tiles contain.
- **Conforming pass** (applied to whatever DEM is in use): road centre-lines get a smoothed longitudinal profile
  (60 m window) that is splatted across the carriageway and blended out over a 4 m shoulder; building
  footprints are levelled to their median height with a 3 m blend; water bodies that are already nearly flat
  (height range ≤ 2.5 m) are levelled. Bridges and tunnels are **not** carved: the terrain passes underneath
  untouched and the 353 bridge and tunnel ways are listed in `terrain_report.json`
  (`conform.bridges_and_tunnels_not_carved`: way, class, name, layer, length, chunk, position) for hand work.
  On the fallback DEM the largest changes were a 9.0 m cut and an 8.7 m fill, which says more about the 30 m
  surface model than about the roads.

### 4.2 Files

| File (under `map_data/`) | Content |
|---|---|
| `heightmaps/chunk_XX_YY.exr` | OpenEXR, one 32-bit float channel named `R`, ZIP, **metres**, 512 × 512. Godot loads it as `FORMAT_RF` (checked against the r16 tile: ≤ 4 mm difference, the r16 quantisation). Row 0 = north edge, column 0 = west edge. Sample `(0, 0)` is the chunk's north-west corner node; the tile does **not** repeat the east / south border (the next chunk owns it) |
| `heightmaps/chunk_XX_YY.r16` | Same samples as little-endian `uint16`, no header: `metres = −32 + v / 65535 × 512` (7.8 mm steps, same scale for all tiles) |
| `heightmaps/tiles.json` | Schema 2: `tile_px`, `metres_per_pixel`, `height_min_m`, `height_max_m`, `origin_en`, `terrain3d {region_size, vertex_spacing, region_of_chunk}`, `road_sink_m`, `dem_sources`, `low_res_fallback`, and `tiles[]` with `chunk`, `exr`, `r16`, `surface`, `world_origin`, `min_m`, `max_m` |
| `surface/s_XX_YY.png` | 512 × 512, 8-bit: `ebike::Surface` id per cell (0 DryAsphalt, 3 PumpTarmac, 4 Hardpack, 5 Gravel, 6 Mud, 7 Sand, 8 Grass, 9 Wood; 255 = water). This is the Terrain3D control-map source and the per-hit surface lookup for the terrain collider |
| `server/heightfields/chunk_XX_YY.h16` | 65 × 65 `uint16` (15.625 m spacing), ground truth `T`, **with** shared borders, same height formula. 8,450 bytes |
| `server/heightfields/chunk_XX_YY.s8` | 65 × 65 surface ids, same layout |
| `server/heightfields/index.json` | Format description and per-chunk `origin`, `min_m`, `max_m` |
| `terrain_report.json` | DEM sources, conform statistics, bridges / tunnels, surface shares, timings |

`heightmaps/`, `surface/` and `server/` contain a `.gdignore`: Godot does not import them; they are read as
files. `scripts/assets/examples/import_terrain3d.gd` reads the same `tiles.json` keys as before.

Result of the run: 256 tiles, EXR 202.7 MiB, r16 128.0 MiB, surface 1.4 MiB, server height fields 3.2 MiB;
heights 42–170 m; surface shares grass 88.1 %, hardpack (construction land) 6.1 %, asphalt 3.5 %, water 1.7 %,
concrete paths 0.4 %.

The server's 65 × 65 field is much coarser than the client terrain. It is right for line-of-sight, spawn
heights and "is this point above ground", and it agrees with the client on graded roads (which are smooth), but
it is not a substitute for the client terrain in tyre-contact physics. If the server ever has to simulate
wheels on open ground it should load the r16 tiles of the active chunks instead (0.5 MiB each).

## 5. Per-chunk content

### 5.1 Road network: `road_graph.json`, `road_graph.bin`

A directed lane graph for **left-hand traffic**, for the whole map. Coordinates are global game metres, heights
from `T`. Numeric kinds, flags and turns are those of `game/ai/road_graph.gd`.

```
kinds   0 road, 1 laneway, 2 footpath, 3 steps, 4 trail, 5 crossing
flags   bit 0 oneway, 1 arterial, 2 bridge, 3 tunnel, 4 car_ok, 5 ped_ok, 6 bike_only, 7 junction, 8 signal,
        9 give_way, 10 dead_end, 11 roundabout   (as in road_graph.gd)
        12 link, 13 shared_lane, 14 lit, 15 stop, 16 shared_path   (added here)
turns   0 none, 1 straight, 2 left, 3 right, 4 u-turn
node controls  0 none, 1 traffic_signals, 2 stop, 3 give_way, 4 mini_roundabout, 5 crossing, 6 turning_circle
```

`road_graph.json` (schema 1, structure of arrays; every array under one key has `count` entries):

| Key | Fields |
|---|---|
| `nodes` | `osm_id`, `pos` (flat x, y, z), `control`, `roundabout` (id or 0), `degree`, `signal` (controller id or 0) |
| `segments[]` | `way` (OSM id), `class`, `name`, `ref`, `a`, `b` (node indices), `length_m` |
| `edges` (one per **lane**) | `from`, `to` (nodes), `segment`, `dir` (+1 with the OSM way, −1 against), `lane` (0 = kerbside / leftmost), `lanes_in_dir`, `kind`, `flags`, `length_m`, `width_m`, `speed_mps`, `surface`, `left`, `right` (adjacent lane in the same direction or −1), `opposite` (nearest oncoming lane or −1), `roundabout`, `in_main_component`, `poly_offset` (count + 1 entries), `poly_xyz` (flat lane centre-line points) |
| `connections` | `from_edge`, `to_edge`, `turn`, `flags` (bit 0 = must give way) |
| `roundabouts[]` | `id`, `centre` (x, y, z), `radius_m`, `carriageway_width_m`, `lanes`, `clockwise`, `consistent`, `closed`, `name`, `ways`, `nodes`, `chunk` |
| `signals[]` | controller `id`, `nodes`, `centre`, `approach_edges` (signalised junction nodes within 45 m form one controller) |
| `chunk_edges` | `chunk_id` → lane edge indices that touch the chunk |
| `report` | The validation numbers below |

Lane centre-lines are offset to the **left** of the way direction for forward lanes (lane 0 next to the kerb).
Speeds come from `maxspeed` when tagged, otherwise NSW defaults: 50 km/h built-up (residential, unclassified,
tertiary), 60 secondary, 70 primary, 80 trunk, 110 motorway, 10 shared zone, 40 tagged school zone.
Signals, stop and give-way signs in OSM sit on the approach, not on the junction node (8 of 556 signal nodes
were junction nodes), so the builder looks up to 90 m back along each approach. Roundabout entries always give
way; lanes inside a roundabout run clockwise.

`road_graph.bin` is the same graph without strings, little-endian:

```
header  "OPRG", u32 version = 1, u32 nodes, u32 edges, u32 connections, u32 poly_points, u32 roundabouts
nodes   f32[3] pos × nodes | u8 control × nodes (padded to 4) | u16 roundabout × nodes (padded to 4)
edges   i32 from | i32 to | u32 flags | i32 left | i32 right | i32 opposite | f32 length | f32 width |
        f32 speed_mps | u32 poly_offset × (edges + 1)        (each array complete before the next; poly_offset
        is written with edges + 1 entries)
        u8[4] {kind, surface, lane, lanes_in_dir} × edges | u16 roundabout × edges (padded to 4)
poly    f32[3] × poly_points
conn    u32[3] {from_edge, to_edge, turn | flags << 8} × connections
rbt     f32[5] {cx, cy, cz, radius, lanes} × roundabouts
```

Validation of the run (`roads_report.json`): 29,402 nodes, 40,348 segments, 75,601 lane edges (42,147 for
cars), 67,617 connections, 4,902 lane-km (3,193 for cars). **272 roundabouts, all closed rings, all clockwise
and one-way consistent**; no `mini_roundabout` nodes exist in this area's data. 506 signalised nodes in 113
controllers, 3,091 crossings. The largest strongly connected component holds **94.8 %** of car lane-km (99.1 %
is weakly connected). The rest is mostly one-directional carriageways that enter or leave through the map edge
(the M31 and its ramps, dual carriageways cut by the square) and 47 car lanes with no exit. Edges carry
`in_main_component`, so traffic can spawn only where it can keep driving; map-edge lanes need a despawn /
respawn rule from the traffic system.

### 5.2 Chunk JSON: `chunks/chunk_XX_YY.json`

Schema 2 = the Phase 0 chunk schema (`roads`, `paths`, `intersections`, `edges`, `buildings`, `areas`,
`coastlines`, `points`, each with the fields `build_map_data.py` writes) plus:

| Added key | Content |
|---|---|
| `map`, `chunk_id`, `crs`, `driving_side` | `"oran_park"`, `cz·16 + cx`, `"EPSG:7856"`, `"left"` |
| `files` | Relative paths of this chunk's `buildings_visual`, `buildings_collision`, `buildings_footprints`, `roads`, `server_heightfield` |
| `lane_graph` | `{file: "road_graph.json", edges: [lane edge indices in this chunk]}` |
| `roundabouts[]` | The roundabout records whose centre is in the chunk |
| per road | `roundabout_id`, `kerbed`, `sidewalk`, `junction`, `tags` (lanes, turn:lanes, lit, …) |
| `height.low_res_fallback` | true while the fallback DEM is in use |

Readers of the Phase 0 schema keep working: no key was removed or changed in meaning. `buildings` here are the
OSM buildings only; the built set, with the supplement, is in `_bld.json` (§5.4).

### 5.3 Roads: `chunks/roads/chunk_XX_YY_roads.glb`

One node `roads`, one mesh, one primitive per material. Positions are **chunk-local** (relative to the chunk's
north-west corner, absolute heights). UVs: 1 unit = 2 m across and along the road.

| Material | What | Collision surface (`extras`) |
|---|---|---|
| `mat_road_asphalt` | Local streets, service roads, aprons at junctions | DryAsphalt (0) |
| `mat_road_asphalt_arterial` | Primary, trunk, motorway | DryAsphalt (0) |
| `mat_kerb_concrete` | 0.15 m kerbs, 0.30 m wide, cut at junction mouths | PumpTarmac (3) |
| `mat_footpath_concrete` | Tagged sidewalks (1.5 m, behind a 1.2 m verge) and separately mapped sealed paths | PumpTarmac (3) |
| `mat_roundabout_island` | Central islands | Grass (8) |
| `mat_bridge_deck` | Bridge decks | PumpTarmac (3) |
| `mat_road_marking` | Centre, lane, edge and give-way lines, 6 mm above the road, alpha-scissor atlas | none |

**Collision decision.** The road meshes *are* the road colliders: they are already as simple as a collision
mesh would be (8 m steps, 3.4 M of the 3.7 M triangles are collision-relevant), so a second copy would only
double the file size. Each glTF material carries `extras: {collision, surface, surface_name}`; the shared
`.tres` materials carry the same as metadata. The loader builds **one static body per surface id** from the
primitives of that surface and sets `surface` metadata on it, which is what the bike's ground rays read
(`tools/examples/oran_park_chunk_loader.gd`). Terrain is one collider per chunk whose surface varies per hit:
that lookup goes through the surface raster / Terrain3D control map (lead decision 4). The control map is
painted under roads too, so a build that prefers "no road colliders, terrain only" can still read the right
surface.

Not generated: road LODs, rounded kerb returns (corners are square), median strips, driveways, parking bays,
street furniture, unsealed-path meshes (tracks and dirt paths are terrain surface only).

Run: 256 files, 146.8 MiB, 3,666,028 triangles, at most 58,831 in one chunk.

### 5.4 Buildings

```
python3 tools/build_oran_park_chunks.py [--chunks x0,z0,x1,z1] [--jobs N] [--cells N] [--osm-only] [--force]
blender --background --python tools/build_oran_park_chunks.py -- [same options]
```

The geometry is generated by `scripts/assets/oranpark_buildings.py` (numpy + shapely) in both modes; under
Blender the meshes go through `bpy` and Blender's glTF exporter, otherwise through `scripts/assets/glb_writer.py`.
Both were run on chunk (8,8) and agree to within welding (84,869 vs 84,892 triangles). The direct writer is the
default because it is 2× faster and has no Blender version dependency.

**`chunks/visual/chunk_XX_YY.glb`** (chunk-local positions, like the roads):

| Node | Content |
|---|---|
| `lod0_cIJ` | Full detail for cell `(I, J)` of the chunk's 4 × 4 grid of 250 m cells: walls, 2 m foundation skirt below ground, pitched or parapet roofs with eaves, window / door quads, roof-top solar and HVAC |
| `lod1_cIJ` | Same cell: walls and roofs only, no openings, no eave soffits |
| `lod2` | Whole chunk: one flat-topped prism per building at mean roof height, vertex-coloured, one material (`mat_lod2_silhouette`) |

Node `extras`: `lod`, `cell_x`, `cell_z`, `centre_x`, `centre_z` (chunk-local), `y_min`, `y_max`. Suggested
ranges (also in `buildings_index.json`): LOD0 to 300 m, LOD1 300–1,500 m, LOD2 beyond 1,500 m.

Material slots (glTF material names; primitives are merged per material per node):

| Slot | Used for | Default texture |
|---|---|---|
| `mat_wall_brick` | Most houses | `op_brick_cream` |
| `mat_wall_render` | Rendered houses, flats, civic | `op_render_white` |
| `mat_wall_commercial` | Shops, offices, schools | `op_precast_panel` |
| `mat_wall_industrial` | Warehouses, sheds | `op_roof_corrugated` |
| `mat_roof_colorbond` | Corrugated steel roofs (houses, sheds, industrial) | `op_roof_corrugated` |
| `mat_roof_tile` | Tiled roofs | `op_roof_tile_grey` |
| `mat_windows_trim` | Window / door / roller-door / solar / HVAC quads | `trim_atlas` (4 × 4 cells) |
| `mat_foundation` | Skirt below floor level, soffits, parapet caps | `op_kerb_concrete` |

- **UVs:** 1 UV unit = 2.0 m everywhere. Walls are unwrapped by arc length around the footprint and by height
  (not by a world-axis box projection), so brick courses are metrically right on walls at any angle. Roof UVs
  run along the ridge and down the slope.
- **`COLOR_0`** (RGBA u8, linear) is a per-building tint: materials must multiply it into albedo
  (`vertex_color_use_as_albedo`). One brick texture therefore gives cream, tan, red-brown and charcoal houses.
- **Heights:** `height` / `building:levels` when tagged; then the supplement's own height estimate where it
  has one; otherwise by archetype with a hash variation (house one or two storeys, shed / garage 2.8 m, retail
  and commercial 6–12 m, industrial 8.5 m). In this run 463 buildings had a tagged height or level count,
  34,766 used the supplement's estimate and 20,041 the defaults; 18 % of houses came out two-storey. `hsrc` in
  `_bld.json` records which rule applied.
- **Roofs:** the footprint is covered by up to four rectangles in its own orientation; each gets a hipped or
  gabled roof at 22.5° with 0.45 m eaves. Method shares over the whole map: single rectangle 56.6 %, several
  rectangles (L / T / U plans) 36.5 %, flat with parapet 4.9 %, plain flat 0.9 %, bounding-rectangle fallback
  0.9 %, pyramid 0.3 %. Where rectangles of a multi-part roof meet, the roof planes intersect instead of forming
  proper valleys.
- **Grounding:** floor = median terrain height under the footprint (the terrain is levelled to it), walls extend
  2 m below as a skirt, so no building floats on a slope.

**`chunks/collision/chunk_XX_YY_col.glb`:** one node `buildings_col`, positions and indices only, no normals,
no UVs, no materials. One closed prism per building from 2 m below the floor to `ycol` (mid roof height), from
the simplified footprint. The server builds one trimesh (or one convex hull per building from `_bld.json`)
from it. This is the file police line-of-sight rays and the placeable ramp / rail validation should use; nothing
in it depends on textures or on the client's LODs.

**`chunks/collision/chunk_XX_YY_bld.json`** (schema 1), for servers that prefer primitives over a mesh:

```json
{"schema": 1, "map": "oran_park", "chunk": [8, 8], "chunk_id": 136, "origin": [0.0, 0.0],
 "low_res_fallback": true,
 "buildings": [{"id": "w1352813819", "src": "osm", "arch": "house", "levels": 2,
                "y0": 81.56, "y1": 87.75, "ytop": 88.58, "ycol": 88.17, "roof": "rect", "hsrc": "default",
                "aabb": [755.08, 370.56, 764.38, 377.75],
                "fp": [[755.08, 374.2], [756.8, 370.56], [764.38, 374.12], [762.66, 377.75]]}]}
```

`fp` and `aabb` are **global** game metres (x, z); `y0` floor, `y1` eave, `ytop` ridge, `ycol` collision top;
`src` is `osm` (id `w<way>` / `r<relation>`) or `ms` (id `m<x>_<y>`); `roof` is the roof method; optional
`name` and `holes`.

Run: 55,270 buildings (9,343 OpenStreetMap, 45,927 supplement) in 75 s with 8 processes (743 buildings/s; one
process does about 150/s). LOD0 3.96 M triangles (72 per building), LOD1 1.04 M, LOD2 0.54 M, collision 0.79 M.
Visual 443.5 MiB, collision 22.0 MiB, footprint JSON 15.6 MiB. Archetypes: 50,825 houses, 1,578 sheds, 1,328
commercial, 809 civic, 699 industrial, 31 blocks of flats.

### 5.5 Textures and materials: `textures/oran_park/`

`tools/oran_park_textures.json` lists 19 CC0 sets from ambientCG and Poly Haven (id, author, licence, tile size)
and maps every material slot to one of them. `tools/fetch_oran_park_textures.py` downloads the 2K sets, packs
ORM (AO, roughness, metallic in R, G, B), keeps OpenGL normals, and writes:

- `textures/oran_park/<set>/<set>_{albedo,normal,orm}.png` with `.import` sidecars,
- `textures/oran_park/trim_atlas/` (procedural 2048² window / door atlas; cell names in `materials.json`),
- `textures/oran_park/road_marking_atlas/` (solid, dashed, double, give-way columns),
- `textures/oran_park/materials/<slot>.tres`: one shared `ORMMaterial3D` per slot, named exactly like the glTF
  material, with `vertex_color_use_as_albedo` on the building slots and `surface` metadata on the road slots.

The chunk files reference materials by **name only**. The loader replaces each surface's material with
`materials/<name>.tres`, so 256 chunks share 16 materials. A slot whose texture set has not been fetched gets a
flat-colour material and the map still loads.

All 19 sets were fetched (322 MiB of PNG on disk). The ids were chosen from API tags and preview thumbnails and
corrected once after an in-engine render (a "white corrugated" set turned out to be peeling paint, a
"terracotta" one black slate); nobody has compared them with photographs of Oran Park.

### 5.6 `index.json`, `ATTRIBUTION.txt`

`map_data/index.json` (schema 2) holds the coordinate facts, layout, sizes per file family, the venue
proposals, `low_res_fallback` and the credit lines; `ATTRIBUTION.txt` is the plain-text credit block.

## 6. Deviations from the map brief

1. **Metric square, padded envelope.** The square is origin ± 8,000 m in MGA56; the brief's WGS84 box is only a
   download envelope and was padded south (§1).
2. **"Zero projection distortion" is not achievable**; the grid scale factor and convergence are reported (§1).
3. **No `osmium` CLI.** Clipping is done with pyosmium in `scripts/assets/oranpark_osm.py` (complete ways and
   multipolygon relations); GeoJSON layers are written in `EPSG:7856` by the same module, not by `ogr2ogr`.
4. **Zero-padded chunk names** (`chunk_08_08`, not `chunk_8_8`), so files sort and match the Phase 0 tiles.
5. **Tile spacing 1.953125 m, not 2 m**, to give 512-sample Terrain3D regions (§4.1). The 2 m GeoTIFF of the
   brief exists as an intermediate when LiDAR is present.
6. **Server height fields are 65 × 65** (shared borders) rather than 64 × 64, so neighbouring chunks agree on
   their common edge.
7. **Elevation is the 30 m fallback** until someone orders the LiDAR (§3).
8. **Wall UVs by arc length, not box projection.** A world-axis box projection stretches textures on walls that
   are not axis-aligned, and most of Oran Park's streets are not.
9. **Windows and doors are overlay quads** from an atlas, 3 cm in front of the wall, not holes cut into walls.
10. **More than "6–8 surfaces per chunk".** Each chunk is split into 16 cells for culling and LOD, each with up
    to 8 material surfaces (a dense chunk has about 100 LOD0 surfaces; the measured frame cost is in §8).
    `--cells 1` produces the literal 6–8 surfaces per chunk at the price of drawing whole square kilometres.
11. **A direct GLB writer next to the Blender path**; both produce the same nodes and slots (§5.4).
    Likewise the EXR tiles come from a 60-line writer (`scripts/assets/exr_writer.py`), not from GDAL: GDAL
    names the channel `Band1`, and Godot refuses an EXR without a channel called `R`.
12. **Building footprint supplement.** OpenStreetMap has 9,423 buildings in the square, far fewer than exist
    (whole estates are unmapped). `tools/fetch_oran_park_footprints.py` adds Microsoft GlobalMLBuildingFootprints
    polygons (CDLA-Permissive-2.0) wherever they do not touch an OSM building: 45,927 of the 55,270 buildings.
    They are machine-extracted from imagery of unknown date, so some are skewed, merged or missing, and streets
    built since then are empty. `--osm-only` builds without them.
13. **Road collision through material extras**, not separate collision meshes (§5.3).
14. **Footpaths only where OSM says so:** `sidewalk=*` on the road or a separately mapped footway. Kerbs are
    generated for urban road classes. Unsealed paths have no mesh.
15. **Lane graph in the project's existing numeric scheme** (`game/ai/road_graph.gd`) with added flags, as one
    map-wide file plus per-chunk edge lists, rather than a new per-chunk graph format.
16. **Venues are proposed, not built** (§7): this pipeline delivers anchors; the venue geometry belongs to the
    venue builders.
17. **"Phase 7 placeable ramps / rails"** is not defined anywhere in the repository. The collision chunks and
    `_bld.json` were designed so that such a validator has what it needs (closed prisms, footprints, heights).

## 7. Venue anchors (proposals)

`tools/propose_oran_park_venues.py` searches for free rectangles (no building within 24 m, no sealed road, path
or water within 16 m, no built-up or wooded land use) and scores them by distance to a preferred spot and by
slope. Sizes are placeholders: **the venue builders need to say what footprint each venue needs**, then the
tool is run again. Slopes come from the fallback DEM and will change with LiDAR.

| Venue | Centre (x, y, z) | MGA56 E, N | Lat, lon | Footprint | Slope / relief | Chunks | Note |
|---|---|---|---|---|---|---|---|
| Pump track | (−16, 95.4, 120) | 291,626 / 6,235,474 | −34.00068, 150.74380 | 64 × 48 m | 1.1 % / 0.4 m | (7,8), (8,8) | 121 m from the town-centre origin, by Dawson-Damer Park |
| Race circuit | (304, 68.8, −4032) | 291,946 / 6,239,626 | −33.96332, 150.74825 | 640 × 960 m | 2.7 % / 16.4 m | (7,3), (7,4), (8,3), (8,4) | The former raceway site is housing now; the nearest free land of this size is 4.9 km away, 4 km north of the town centre toward Bringelly |
| MX track | (−4072, 70.8, 752) | 287,570 / 6,234,842 | −34.00556, 150.69976 | 420 × 320 m | 4.0 % / 15.8 m | (3,8), (4,8) | Rolling ground toward Cobbitty |

The proposals are stored under `venues` in `tools/oran_park.json` and copied into `map_data/index.json`. "Free"
means free in the data: with the supplement's gaps, a paddock in the data can be a new street in reality.

## 8. Verification in Godot 4.8

Scratch project (not under `game/`): `tools/install_oran_park.sh --dest <scratch>/assets --chunks "6,6,10,10;8,11,10,13"`,
then `godot --headless --import`: **0 errors, 0 warnings**, 63–94 s for 34 chunks and all textures. A chunk
written through the Blender path was imported and loaded the same way. The EXR tiles load with
`Image.load_from_file()`. Terrain3D itself was **not** exercised here (the add-on is not installed in the
scratch project); the earlier Terrain3D import test in ARCHITECTURE §6.10 used r16 tiles of the same layout.

`tools/examples/oran_park_chunk_loader.gd` loads one chunk (terrain as `HeightMapShape3D` from the r16 tile plus
a vertex-coloured preview mesh, buildings with LOD ranges and material swap by name, building collision, roads
with one collider per surface). `tools/examples/oran_park_verify.gd` loads a block, checks that every material
slot resolves, casts rays, and with a display renders views and measures frame time.

Measured on the Radeon 680M at 1920 × 1080, Forward+, MSAA 2×, one shadowed sun, uncapped, on a private
`kwin_wayland --virtual` display:

| Scene | View | Frame | Draw calls | Primitives |
|---|---|---:|---:|---:|
| 3 × 3 chunks, town centre (7,7)–(9,9) | Aerial 150 m | 6.3–6.5 ms | 276 | 2.68 M |
| | Street level | 5.4–5.9 ms | 221–376 | 2.3–2.9 M |
| 3 × 3 chunks, Smeaton Grange industrial (8,11)–(10,13) | Aerial | 5.8–8.2 ms | 258–315 | 2.4–2.7 M |
| | Street level | 4.6–4.9 ms | 290–360 | 2.1–2.8 M |
| 5 × 5 chunks (6,6)–(10,10) | Aerial | 7.0–7.9 ms | 290–303 | 3.3 M |

Loading the 3 × 3 block took 2–4 s on one thread with collision; video memory was 448 MiB (552 MiB for 5 × 5)
and static memory 170 MiB (261 MiB). About half of the primitives are the stand-in terrain mesh (1.18 M
triangles for nine chunks), which Terrain3D replaces. **These numbers are a floor, not the game's frame time:**
no Terrain3D, no vegetation, no traffic, no rider, no post-processing, and the triangle counts are above the
§1.6 target of 1.2 M because the preview terrain is drawn at full density.

What the pictures show: streets with kerbs and lane markings, roundabouts with islands, detached houses with
hipped roofs in varied brick, render and roof colours, window and door quads, warehouses with parapets and
roller doors, ponds and construction land in the terrain colours. What is wrong or missing in them:

- no trees, fences, driveways, street lights or cars: the suburb looks bare;
- houses have few openings on long walls, and some multi-part roofs show stepped gable ends where rectangles meet;
- industrial walls have a green cast from the corrugated albedo;
- the terrain is a flat-coloured stand-in, and its surface colours bleed a few metres past road edges;
- a thin gap can be seen between road edge and kerb at grazing angles in places, and backyard pools show up
  as blue smears in the stand-in terrain colours;
- everything sits on the smoothed 30 m elevation model, so the ground is implausibly even.

## 9. Sizes and budgets

| Family | Files | Size |
|---|---:|---:|
| Height tiles EXR / r16 | 256 / 256 | 202.7 / 128.0 MiB (ship one of the two) |
| Surface rasters | 256 | 1.4 MiB |
| Server height fields | 512 | 3.2 MiB |
| Chunk JSON | 256 | 34.8 MiB |
| Road meshes | 256 | 146.8 MiB |
| Building visual / collision / footprints | 256 each | 443.5 / 22.0 / 15.6 MiB |
| Lane graph JSON / binary | 2 | 23.1 / 10.7 MiB |
| **Map data total** | | **1,032 MiB** |
| Textures (19 sets, source PNG) | | 322 MiB |

- **Server subset** (height fields, collision GLBs, footprints, binary graph): **51 MiB** on disk for the whole
  map. In memory the whole map's collision is about 0.8 M building triangles + height fields, so the server
  could hold all 256 chunks; loading only occupied chunks is an optimisation, not a necessity.
- **Client, 3 × 3 ring:** 448 MiB video memory measured with all nine chunks at full detail and 15 textured
  materials, against the 1.7 GiB GPU budget of ARCHITECTURE §1.5. Geometry for the ring is roughly 30 MiB.
- **Terrain3D with all 256 regions** is estimated at about 850 MiB (3.33 MiB per region), which does not fit
  comfortably beside everything else on an 8 GB machine. The data supports a cheaper layout without a rebuild:
  the same grid decimated 4× for regions beyond the active ring (see ARCHITECTURE §6.0).
- **Build cost** (Ryzen 7 7735HS, measured): terrain 38–43 s, peak 6.1 GiB resident (the 8,193² grids are
  held in memory several times over; this stage needs a 16 GB machine); roads 39–48 s, 1.1 GiB; buildings
  65–88 s wall with 8 processes (about 6 CPU-minutes), 0.6 GiB per process; a second run with nothing changed
  takes 5 s. Godot's first import of 34 chunks plus all textures took 63–94 s.
- **Determinism:** two complete rebuilds produced byte-identical EXR, r16, surface, height-field, road,
  building and graph files (SHA-256 over each family). Report files contain timings and differ.

## 10. Open items

1. **Order the LiDAR** (§3), rebuild, and re-run the venue proposals.
2. Confirm the ELVIS delivery's licence text; confirm CDLA-Permissive-2.0 is acceptable for shipping the
   supplement footprints (or build `--osm-only` and accept empty estates).
3. Venue footprints from the venue builders.
4. The 353 bridges and tunnels (listed in `terrain_report.json`) need decks, ramps and terrain cuts by hand or a later
   pass; today the road mesh follows the graded terrain there.
5. Traffic rule for lanes that leave the map (5 % of car lane-km is outside the main component).
6. Vegetation, fences and street furniture are not part of this pipeline.
7. Float precision at 8 km without a floating origin is a measured risk in ARCHITECTURE §6.0, not a solved one.

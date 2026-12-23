# World streaming: the Oran Park 1:1 map at runtime

How the 16 km × 16 km Oran Park map (data format: `docs/ORAN_PARK.md`) is loaded, drawn, collided with and
unloaded while the player rides through it, on the client and on the headless server.

All numbers on this page were measured on the target mini PC (Radeon 680M, RADV, Forward+, Godot 4.8, Jolt)
at 1920 × 1080 in a private virtual compositor, with the low-resolution fallback data set
(`low_res_fallback: true`: SRTM-derived heights, OSM / MS footprints). Section 11 says what changes with LiDAR.

## 1. Quick start

```bash
tools/install_oran_park.sh --link game/assets      # symlinks, nothing is copied
godot --headless --path game --import              # once: 84 s (textures 60 s, 768 .glb 24 s), +652 MB in game/.godot
godot --path game res://maps/map_launcher.tscn -- --map=oran_park
#   optional user arguments:  --place=town|pump|race|mx|residential|industrial   --skyline=2|3
#                             --terrain=builtin|terrain3d   --quality=low|minipc|balanced|high
```

In a debug build F5 … F10 teleport to town, pump track, race circuit, MX track, residential, industrial.

Tests (headless, exit code 1 on failure, `SKIP` + exit 0 when the map data is not installed):

```bash
godot --headless --path game --fixed-fps 120 res://tests/world_stream_test.tscn             # 34 checks, about 2.5 min
godot --headless --path game --fixed-fps 120 res://tests/world_ride_test.tscn               # 9 checks, 15 s  (-- --trace)
godot --headless --path game res://tests/world_server_collision_test.tscn                   # 18 checks, 3 s
godot --path game --resolution 1920x1080 res://tests/world_render_check.tscn -- --out=/tmp/shots   # needs a display, section 9
```

## 2. Files

| File | Role |
|---|---|
| `game/world/world_data.gd` | `WorldData`: paths, chunk maths, height tiles (EXR / r16, stitched to 513²), surface rasters, pads |
| `game/world/chunk_streamer.gd` | `ChunkStreamer`: what to load, worker jobs, budgeted main-thread inserts, unloading |
| `game/world/world_chunk.gd` | `WorldChunk`: one loaded chunk (`Far`, `Detail`, `Collision` sub-trees) |
| `game/world/world_terrain.gd` | `WorldTerrain`: terrain backend interface + factory |
| `game/world/world_terrain_builtin.gd`, `terrain_builtin.gdshader` | default backend |
| `game/world/world_terrain_3d.gd` | Terrain3D backend (only when the add-on is installed and asked for) |
| `game/world/terrain_cells.gd` | `TerrainCells`: terrain collision as 125 m height-field cells; mixed cells carry a surface grid (6.1) |
| `scripts/assets/oranpark_lodsplit.py`, `tools/split_oran_park_lods.py` | per-LOD split of the visual chunks (3.1) |
| `native/gdextension/world_native.cpp` | `EBikeWorldNative.has_feature()`: what the loaded libebike can do for the world code |
| `game/world/world_surface.gd` | `WorldSurface.surface_at(global_pos)` |
| `game/world/world_pad.gd` | `WorldPad`: graded platform (venues) |
| `game/world/world_materials.gd` | `WorldMaterials`: one shared material per slot name |
| `game/world/world_road_graph.gd` | `WorldRoadGraph`: reader for `road_graph.bin` (spawns, routes, access roads) |
| `game/world/glb_geometry.gd` | `GlbGeometry`: triangles straight from `.glb` bytes (collision, no GPU round trip) |
| `game/maps/oran_park/oran_park_map.gd` / `.tscn` | `OranParkMap` (a `MapSession`), registered as `oran_park` |
| `game/server/world_collision.gd` | `WorldCollision`: headless heights, surfaces, line of sight |
| `game/tests/world_*.gd` / `.tscn` | tests and the rendered check |

## 3. Architecture

```
                 focus (bike or camera) + velocity
                               │
   ┌───────────────────────────▼────────────────────────────┐
   │ ChunkStreamer._process            main thread, per frame │
   │  1 wanted set: skyline ring FAR, 3 × 3 FULL around the   │
   │    anchor chunk and around the chunk predicted in 8 s    │
   │  2 evict: ONE display change per frame (show / hide /    │
   │    LRU / hand to the garbage list), nearest FULL first   │
   │  3 start jobs (≤ 3 in flight, one new per frame,         │
   │    FULL first, nearest first)                            │
   │  4 collect finished jobs  →  per-chunk list of ops       │
   │  5 run ops for ≤ 2.0 ms   (nearest chunk first)          │
   │  6 free garbage for ≤ 0.6 ms (one leaf node at a time)   │
   └───────┬──────────────────────────────────▲──────────────┘
           │ WorkerThreadPool task            │ ops
   ┌───────▼──────────────────────────────────┴──────────────┐
   │ _job_thread(chunk)                        worker thread  │
   │  heights 513² (+ pads)      surface raster 512²          │
   │  terrain.prepare()          textures, material, nodes    │
   │  buildings scene            shared materials, LOD ranges │
   │  roads scene                                             │
   │  collision: GlbGeometry → pieces ≤ 1,500 triangles       │
   │             TerrainCells → 64 cells × surfaces           │
   └──────────────────────────────────────────────────────────┘
```

### 3.1 Levels

| Level | Where | Content |
|---|---|---|
| FULL | 3 × 3 around the anchor (+ 3 × 3 around the predicted chunk) | terrain patches with LODs, roads, buildings LOD0 (0 … `lod0_end`) and LOD1 (beyond), all colliders |
| FAR | the rest of the 5 × 5 (`skyline_radius` 2) or 7 × 7 (3) | one 32 × 32 terrain mesh with a skirt, the `lod2` building silhouettes; no colliders |
| NONE | everything else | nothing; horizon fog hides the edge at 2.5 / 3.5 km |

A FULL chunk keeps its FAR content (hidden) so stepping down is a visibility switch.

**One file per building LOD.** `chunks/visual/chunk_XX_YY.glb` holds `lod0_*`, `lod1_*` and `lod2` in one
scene. Loading it for a FAR chunk created and uploaded every LOD0 / LOD1 mesh only to free them again, and
a FULL chunk uploaded both detail LODs in one step. The pipeline stage `tools/split_oran_park_lods.py`
(also run by `tools/build_oran_park_chunks.py`, `--no-lod-split` to skip) writes
`chunks/visual_lod/chunk_XX_YY_lod{0,1,2}.glb`: a byte-exact subset of the combined file per LOD (same
accessors, no re-encoding; 256 chunks in 0.5 s on 16 cores, 444 MB next to the 443 MB combined set). The
streamer (`use_lod_split`, default on) loads `lod2` alone for FAR and `lod0`, `lod1` as two separately
gated scene loads for FULL, and falls back to the combined file for any chunk without split files. Run
`godot --headless --path game --import` after the stage. The combined files are still read for building
collision (`GlbGeometry`) and by the headless server, so both sets stay installed.

### 3.2 Why everything is cut small

With Jolt, a shape is built on the **main thread** when its body enters the tree. Measured:

| Insert | Main-thread cost |
|---|---|
| triangle mesh | 0.55 – 0.6 ms per 1,000 triangles (a 58k-triangle road mesh: 38 ms) |
| `HeightMapShape3D` 513² (one chunk) | 11 ms |
| `HeightMapShape3D` 65² (125 m cell) | 0.19 ms |
| visual sub-tree of a chunk (`add_child`) | 0.5 ms |

So collision meshes are split on the worker into pieces of at most `max_piece_tris` = 1,500 triangles (by a
grid over the chunk, one body per piece and surface), the terrain into 8 × 8 height-field cells, and every
insert is one *op* with a cost estimate. `_run_ops` stops when the next op would exceed the frame budget.

### 3.3 Anchor, hysteresis, prediction, LRU

* The anchor chunk changes only when the focus is `hysteresis_m` = 80 m past its border: riding along or
  back and forth over a border loads nothing (tested: weaving over a border starts no job).
* The chunk the focus will be in after `lookahead_s` = 8 s (position + velocity × 8 s) gets a FULL 3 × 3 as
  well. At 150 km/h that is 333 m ahead: the next row is FULL before the border is reached (tested in real
  time: 0 ticks without ground in 4 km over 4 borders).
* Chunks leaving the FULL set go to an LRU list (`lru_size` = 6) with everything kept; coming back is free.
  Evicted chunks are stripped to FAR (still in the skyline) or removed.
* **An anchor change is spread over frames.** When the anchor moves, about a dozen chunks change what
  they display at once (35 changes over the three anchor changes of the benchmark flight): the row behind steps down from FULL to FAR, the skyline row behind is removed, the
  LRU overflows and strips three chunks. Each change touches every mesh instance of the chunk in the
  renderer; all of them in one frame, together with the dressing and rail nodes of the removed chunks
  (freed in that frame by `queue_free()`), were the 20 – 30 ms frame 80 m past a border. `_evict()` now
  makes `changes_per_frame` = 1 change per frame (FULL chunks the player is about to see first, nearest
  first), `_start_jobs()` starts `job_starts_per_frame` = 1 job per frame, and `ChunkDressingLoader` /
  `ChunkRailLoader` free the nodes of an unloaded chunk one at a time under their own 0.3 ms budget
  (`free_budget_ms`). The display changes of one anchor change are through after about a dozen frames
  (50 ms at the flight's frame rate, 0.2 s at 60 fps; none of it is in view: FULL chunks ahead were
  loaded and shown by the look-ahead long before). Blocking loads and `trim()` are not
  limited.
* Unloading never frees a chunk in one call. Its nodes stay in the tree, hidden, and are freed leaf by leaf
  under `free_budget_ms`. (Removing 1,500 bodies at once costs 4.6 ms; freeing a chunk's sub-tree in one call
  costs up to 7.6 ms with the real renderer.)

### 3.4 Worker threads and the RenderingServer

Three lessons that shaped the worker code, all only visible with a real renderer (headless runs pass anyway):

1. **`Mesh.get_faces()` / `surface_get_arrays()` on a worker are synchronous RenderingServer calls.** They
   wait for the main thread, which deadlocks a blocking load. Collision geometry is therefore read from the
   `.glb` bytes (`GlbGeometry`, 4 ms per chunk); glTF winds counter-clockwise, two corners are swapped.
2. **`ResourceLoader.load()` on a worker only finishes when the main loop runs.** During
   `load_around_blocking()` the main loop does not run, so the scenes of the 3 × 3 are loaded first with
   `ResourceLoader.load_threaded_request()` / `load_threaded_get()` on the main thread and handed to the jobs.
   A blocking load that waits more than 20 s prints which job is stuck in which step.
3. **Everything workers queue on the RenderingServer executes in the next frame.** Three chunks' vertex
   buffers in one frame was a 15 – 34 ms frame. The GPU steps of the jobs (terrain textures, buildings scene,
   roads scene) take turns and each waits for two drawn frames (`gate_uploads`). Result: worst frame at a
   border 8.6 ms instead of 34 ms (section 8.2).

Imported scenes are used when Godot imported the `.glb` (15 – 20 ms per dense visual chunk on a worker),
otherwise the file is parsed at runtime with `GLTFDocument` (66 – 91 ms; automatic fallback, e.g. map data
behind a `.gdignore`).

### 3.5 Materials

Chunk files repeat the same 16 material slots. `WorldMaterials.preload_all()` builds one material per slot
name once (textures from `assets/textures/oran_park`, flat colours when they are missing) and
`_share_materials()` swaps every surface material by name on the worker. A loaded map holds 16 materials,
not 16 per chunk; draw calls in town: 310 – 450.

The set belongs to the map, not to the process: when the last `ChunkStreamer` leaves the tree (map switch,
back to the menu) it calls `WorldMaterials.release()` and unbinds `WorldSurface` (the `WorldData` with its
raw-tile cache and up to 64 MiB of surface rasters). Before, about 310 MiB of Oran Park textures stayed in
video memory in the main menu and on every other map after one visit. The next load reads them again.

### 3.6 Missing data

* No height tile for a chunk: a flat collider and a flat far mesh at the height of the neighbourhood
  (`flat_fallback`), so the player never falls out of the world (tested with `WorldData.mark_missing`).
* No map data at all: `oran_park` is not playable in the registry (`required_files`), the launcher falls back
  to the testbed and `MapDef.fallback_note` explains why. An `OranParkMap` instantiated anyway builds a
  flat 600 m pad with the note on screen.
* Safety net in `OranParkMap._physics_process`: a bike more than 4 m below the terrain is put back on it
  (`fall_rescues`, 0 in every test), a bike over a chunk that is not loaded triggers a blocking load.

## 4. ChunkStreamer API and tuning knobs

```gdscript
var streamer := ChunkStreamer.new()
streamer.data = world_data                       # WorldData, opened
add_child(streamer)
streamer.load_around_blocking(spawn, on_progress) # 3 x 3 ready when it returns (ms); skyline keeps filling
streamer.target = bike                            # or streamer.set_focus(pos, velocity) every frame
streamer.height_at(x, z)                          # NAN outside FULL chunks
streamer.is_ground_ready(pos)
streamer.level_of(coord) / wanted_level(coord) / loaded_chunks() / pending_work()
streamer.road_polylines(coord)                    # minimap hook: [{class, width, kind, points}]
streamer.apply_quality(skyline, lod0_end, terrain_detail)
streamer.trim()                                   # drop LRU + free garbage now (after a teleport)
streamer.stats_report()                           # counters, slice percentiles
signal chunk_loaded(coord, level)   signal chunk_unloaded(coord)   signal load_progress(done, total)
```

| Knob | Default | Effect |
|---|---|---|
| `detail_radius` | 1 | FULL ring: 1 = 3 × 3 |
| `skyline_radius` | 3 | FAR ring: 2 = 5 × 5, 3 = 7 × 7 (`OranParkMap` sets it per Quality preset) |
| `hysteresis_m` | 80 | distance past a border before the anchor moves |
| `lookahead_s` | 8 | prediction horizon; lower it and fast riders outrun the loader |
| `budget_ms` | 2.0 | main-thread insert time per frame |
| `free_budget_ms` | 0.6 | main-thread free time per frame |
| `changes_per_frame` | 1 | display changes (show FULL / FAR, hide, remove, strip) per frame after an anchor change |
| `job_starts_per_frame` | 1 | new worker jobs per frame |
| `gate_uploads` | true | one GPU upload step per drawn frame |
| `lru_size` | 6 | FULL chunks kept after leaving the ring |
| `max_parallel_jobs` | 3 | worker jobs in flight |
| `lod0_end` / `lod_margin` | 300 / 30 m | building LOD0 → LOD1 switch |
| `max_piece_tris` | 1,500 | collision piece size (0.9 ms worst insert) |
| `building_shadows` | true | LOD0 buildings cast shadows (LOD1, LOD2, roads never do) |
| `terrain_backend` | `"auto"` | `auto` / `builtin` / `terrain3d` |
| `build_collision`, `build_visuals` | true | server-style or viewer-style use |

## 5. Terrain

### 5.1 Interface

`WorldTerrain` (a `Node3D` child of the streamer): `setup(data)`, `prepare(cx, cz, heights, surf, range,
detail, existing)` on a worker, `insert_far` / `insert_detail` / `remove_detail` / `remove_chunk` on the main
thread, `insert_cost_ms()`, `set_view_target(node)`, `set_detail_scale(f)`. Both backends receive the same
513 × 513 height array the colliders are built from (pads applied), so what is drawn is what is collided with.

Height identity is asserted in `world_stream_test`: collider vs EXR tile worst 0.004 m (2,000 rays),
`height_at()` exact, built-in height texture exact, Terrain3D `get_height()` exact (0.00000 m).

### 5.2 Built-in backend (default)

* Shared flat grid meshes, displaced in the vertex shader from a per-chunk 513² `RF` height texture; normals
  from the same texture. A chunk is 4 × 4 patches of 250 m with three LODs (128 / 32 / 8 quads per side,
  visibility ranges 0 – 190 – 620 m, scaled by the Quality preset) and skirts; the FAR level is one 32-quad
  mesh per chunk. Vertex data: 4 meshes for the whole map.
* Splat in the fragment shader from the 512² `R8` surface-id texture (`textureGather`, bilinear weights
  between the four ids): grass / clay / gravel textures, flat tints for the sealed ids (roads draw their own
  meshes on top), water tint for id 255, macro noise against tiling, distance fade to the average colour.
* Collision is not the backend's business (TerrainCells, section 6).
* Per chunk: 1.0 MiB height texture + 0.26 MiB id texture. Prepare on the worker 3 – 8 ms, insert 0.1 ms.

### 5.3 Terrain3D backend

The add-on (Terrain3D 1.1.0, MIT) is **not installed in the project**. It was exercised for real in a scratch
copy of the project with the release unpacked to `addons/terrain_3d`. To try it: unpack the Terrain3D 1.1.0
release so that `game/addons/terrain_3d/terrain.gdextension` exists, run `godot --headless --path game
--import`, then launch with `--terrain=terrain3d`. Without the add-on the request falls back to the built-in
backend with a warning. What the backend does:

* One `Terrain3D` node, `change_region_size(512)`, `vertex_spacing` 1.953125 → region (cx − 8, cz − 8) =
  chunk (cx, cz), exactly 1 km. Regions are added when a chunk enters the skyline ring
  (`Terrain3DData.import_images([height RF, control RF, null], chunk_origin)`) and removed with the chunk.
* Control map from the surface raster: base texture id = `ebike::Surface` id (`Terrain3DUtil.enc_base`),
  ten texture assets (id = surface id). Terrain3D needs every layer in one size / format / mip state, so the
  layers are decompressed, converted to RGBA8 512² with mipmaps at setup (1.3 s).
* `collision_mode` = disabled: the per-surface cells of section 6 are used with every backend (Terrain3D's
  own collider knows one physics material for the whole terrain and no `surface` meta).
* iGPU settings: `mesh_lods` 6, `mesh_size` 32, no shadows.
* Gotcha: configuring the node before it is in the tree crashes 1.1.0 (SIGSEGV); `setup()` adds it first.

### 5.4 Measured, same places, same build, 5 × 5 skyline

| | Built-in | Terrain3D 1.1.0 |
|---|---|---|
| backend setup | 110 ms | 1,285 ms |
| map ready (spawn, incl. venues 2.0 s) | 3.6 s | 5.5 s |
| blocking 3 × 3 load at spawn | 1,026 ms | 1,804 ms |
| town, street-level 360°: avg / p99 frame | 3.21 / 4.49 ms | 4.19 / 5.21 ms |
| residential, street-level 360°: avg / p99 | 3.08 / 4.60 ms | 4.34 / 5.51 ms |
| video memory town / residential | 509 / 586 MiB | 586 / 715 MiB |
| static memory town / residential / after 3 km | 319 / 410 / 420 MiB | 402 / 558 / 632 MiB |
| main-thread cost per chunk entering | 0.1 ms | 47.5 ms avg, 131 ms max (`import_images`) |
| main-thread cost per chunk leaving | < 0.1 ms | up to 108 ms (`remove_region`) |
| 110 km/h over 4 borders: worst frame | 9.8 ms | 316 ms |
| … frames over 16.7 ms (of ≈ 30,000) | 0 | 22 |
| … streamer slice p99 / max | 2.59 / 3.31 ms | 73.7 / 310.6 ms |

**Default: built-in** (`terrain_backend = "auto"` resolves to it even when the add-on is installed).
Terrain3D rebuilds its region texture arrays on the main thread whenever a region is added or removed; it is
designed for a terrain that is loaded once. Loading all 256 regions up front instead would hold an estimated
770 MiB of height / control / colour maps (3 × 1 MiB per region, not tried) on a machine whose GPU shares
system RAM, and it still draws 1 ms slower. It stays selectable (`--terrain=terrain3d`) for experiments and
for anyone who wants Terrain3D's editor tools on a region; nothing exports an edited region back to a height
tile yet.

## 6. Surfaces

### 6.1 What the bike sees

`native/gdextension/ground_query.cpp` takes the surface of a ray hit from the collider:

* meta `surface` (int): one collider = one surface, cached per collider id. Roads, kerbs, footpaths and
  paths are split into collision pieces by the mesh's surface (glTF `extras.surface` or the material
  slot); buildings are concrete (3); a terrain cell with a single surface is one plain height field.
* meta `surface_grid` (PackedByteArray, n × n raw raster values, row-major from the collider's −x / −z
  corner) + `surface_grid_extent` (metres, square, centred on the collider's origin): **looked up per hit,
  in C++**. A mixed terrain cell is ONE unmasked `HeightMapShape3D` carrying its own 64 × 64 piece of the
  chunk's surface raster (4 kB). Raw values above 9 map as in `WorldData.surface_from_raw` (water = Mud,
  anything else = Grass). `surface` stays on the body as the fallback (the cell's first sample).

`TerrainCells.native_provider` selects the second form. It is probed at load:
`EBikeWorldNative.has_feature("surface_grid")` (native/gdextension/world_native.cpp), so a library built
before this change keeps the masked path below and nothing has to be configured.
`TerrainCells.surface_of_hit(collider, position)` is the same lookup for scripts and tests.

| | masked cells (old library) | surface grid (current) |
|---|---|---|
| terrain bodies of a dense town chunk | 195 – 214 | 64 |
| worker time for the cells of such a chunk | 70 – 120 ms (GDScript loops over 4,096 quads per mixed cell) | under 1 ms (array slices only; 20 ms summed over the 25 chunks of the spawn window, was 1,546 ms) |
| error vs the raster, 6,000 random points over 9 km² of town | 1.00 % of all points, 0.64 % on open terrain | 0 of 6,000, 0 of 4,654 on open terrain |
| height error | up to 7 mm at boundary vertices (`PRIORITY_DROP`) | none |
| cost per wheel ray on mixed terrain | – | one hash lookup + one byte read; no script call |

**Masked path (fallback, still in `TerrainCells`):** a mixed cell becomes one height field per surface
present, with NaN (hole) at every sample that touches no quad of that surface. Jolt drops triangles with a
NaN vertex. Along a boundary two bodies overlap by at most one quad; boundary vertices of the
lower-priority surface are lowered by 1 – 7 mm (`PRIORITY_DROP`: grass yields to everything, mud wins) so
the ray meets the intended one first. All wrong points lie within one raster cell (1.95 m) of a boundary.

The bike's caches are keyed by collider instance id and never shrink, so `OranParkMap` calls
`bike.clear_surface_cache()` on `chunk_unloaded` (it drops the grid references as well).

### 6.2 `WorldSurface.surface_at(global_pos) -> int`

For everything that is not a wheel (VFX, audio, AI, spawn rules) and for the native hook below:
`WorldSurface.bind(world_data)` once, then `surface_at(pos)` returns the `ebike::Surface` id of the raster
(water = Mud). One dictionary lookup of the chunk's cached byte array and one index: 0.93 µs per call from
GDScript. `is_water(pos)`, `raw_at(pos)`, `trim(keep)` (256 KiB per chunk touched).

### 6.3 Why a grid and not a provider Callable

The earlier proposal here was a `surface_provider` Callable meta asked at every hit
(`WorldSurface.surface_at`). The applied patch stores the raster piece on the collider instead: the same
exactness, no GDScript call from inside the bike's physics step (four to six rays per tick), no dependency
of the native code on a script singleton, and it works unchanged on the headless server. The change is
confined to `ground_query.h/.cpp` (`resolve_surface(collider_id, hit_position)`, a second cache
`grid_cache_`) plus the feature probe in `world_native.cpp`; no bike-sim file is touched.

## 7. Venues in the map

The three venues are built by `Venues.create(id).build(parent, transform)` exactly as in their own scenes.
Sites were re-evaluated against the installed data with the real venue bounds: no building footprint, no
road / path / water raster cell inside the footprint grown by 8 – 12 m.

| Venue | Origin x, z | Yaw | Footprint (global x, z) | Natural relief | Pad level | Blend margin |
|---|---|---|---|---|---|---|
| Pump track | 48, 152 | 0° | x 10 … 86, z 132.5 … 172.5 | 0.05 m | 100.30 m | 12 m |
| Race circuit | 572, −4292 | 90° | x 272 … 812, z −4697 … −3907 | 8.7 m | 63.43 m | 60 m |
| MX track | −4036, 820 | 90° | x −4196 … −3884, z 639 … 996 | 2.6 m | 67.27 m | 30 m |

Grading (`WorldPad`): pad level = mean natural height under the footprint (balanced cut and fill). Inside
the rectangle the terrain is levelled to the pad level and sunk a further 0.35 m (reached 3 m in from the
edge) so the venue's own ground grid lies on top without z-fighting; outside it blends back to the natural
terrain over the margin with a smoothstep. The venue floor is lifted 0.03 m above the pad level (pump track
0.15 m: its lawn is at −0.1). The pad is a pure function of position and natural height, so the heights
agree across chunk borders, in both terrain backends, in the colliders and on the server
(`WorldCollision.open()` installs the same three platforms from `ServerVenuePads`, a checked copy of
`OranParkMap.venue_pads()`; inside a footprint the server height is the venue floor, pad level + lift).

Inside the footprint grown by 2 m, building / road meshes and their collision triangles are removed
(`_strip_mesh`, `_split_faces`). With the chosen sites nothing is removed today; the code path is there for
future data.

Access: a gravel ribbon (5 m wide, collider surface Gravel) from the nearest car lane to the venue gate, following
the terrain (pump track 25 m, race circuit 118 m, MX track 443 m). `teleport_to(&"pump" | &"race" | &"mx")` puts the bike on the venue's spawn. While the bike is
inside a venue's bounds `OranParkMap` owns a `VenueTimer` + `VenueHud` for it (`venue_entered` /
`venue_left` signals, `active_venue`).

### 7.1 Grind rails and hero zones

`OranParkMap._build_world` has three more lines: `HeroSpots.plan(data)` (one graded `WorldPad` per curated
grind zone, before any chunk loads), `HeroSpots.place_all(world, places)` (the six zone prefabs, always
present, drawn to 900 m; adds the places `spot_<id>`) and `ChunkRailLoader.install(world, streamer,
data.map_dir)`. The loader listens to `chunk_loaded` (FULL only) / `chunk_unloaded`, reads
`chunks/rails/chunk_XX_YY_rails.json` + `.glb` + `col/*_col.glb` on a worker thread and inserts them with
its own 0.6 ms per-frame budget; the streamer itself is unchanged. Details and numbers: docs/GRIND_RAILS.md.
Rails and dressing follow `chunk_unloaded`, which is only emitted when a chunk leaves the skyline as well
(a chunk stripped to FAR keeps both, out of every visibility range), and both loaders free an unloaded
chunk's nodes a few per frame (section 3.3).

## 8. Budgets and measurements

### 8.1 Loading

| | Time |
|---|---|
| `godot --import` of the linked map (once) | 84 s; `.godot` +652 MB (scenes 331 MB, textures 316 MB) |
| map ready from launch of the scene (rendered) | 3.4 – 3.6 s: setup 0.33 s, three venues 2.0 – 2.1 s, spawn block 0.95 – 1.03 s |
| blocking 3 × 3 at spawn, headless | 744 – 880 ms (3,232 bodies) |
| teleport (blocking 3 × 3): residential / industrial / pump / race / mx | 1.0 / 0.8 / 1.0 / 0.6 / 0.5 s (another run on the busy machine: 1.0 / 2.1 / 3.7 / 1.5 / 1.1 s) |
| skyline complete after the blocking load returns | 0 – 0.3 s at 5 × 5, 0.1 – 1.5 s at 7 × 7 |
| `road_graph.bin` (29,402 nodes, 75,601 lanes) | 19 ms |

### 8.2 Border crossings

Headless (`world_stream_test`, physics 120 Hz, includes Jolt inserts; streamer main-thread time per frame):

| Run | p50 | p95 | p99 | max |
|---|---|---|---|---|
| 150 km/h, 4 km straight, real time, 4 borders | 1.98 ms | 2.25 ms | 2.51 ms | 2.92 ms |
| whole test (300 km/h laps, diagonals, teleports) | 1.85 – 2.10 ms | 2.13 – 2.60 ms | 2.49 – 3.02 ms | 3.76 – 4.87 ms ² |

² Range over three runs. The highest values (and a single 3.7 ms op) are from the last run; the machine is
shared with other test runs and the cause was not established. Largest single op otherwise 1.3 – 1.5 ms (a collision piece). Ground under the player at every one of 73,614 ticks.

Rendered, 1080p, uncapped, camera flight at 110 km/h, 3.2 km diagonal, 4 borders (`world_render_check`):

| | Whole frame | Streamer slice |
|---|---|---|
| p50 | 2.87 ms | 1.94 ms |
| p95 | 3.43 ms | – |
| p99 | 4.00 ms | 2.62 ms |
| max | 8.62 ms | 2.91 ms |
| frames over 6 ms | 18 of 36,489 | |
| frames over 16.7 ms | 0 | |

Three more runs of the same flight: max 9.68 / 9.82 ms (5 × 5) and, at 150 km/h with the 7 × 7 skyline,
p99 4.68 ms, max 12.0 ms. No frame over 16.7 ms and no frame without ground under the camera in any of them.
Before the changes listed below the same flight had frames of 20 – 34 ms.

The worst frame is 5.7 ms above the median. Frames of 8 ms also occur with the streamer idle (HUD and other
per-frame work of the session), so the streamer's own contribution to a frame is the slice column: under
3 ms. The target "no hitch above 4 ms" holds for the streamer's main-thread time; for the whole frame it
holds at p99 and is missed by 18 frames in 36,489 (none of them visible at 60 Hz).

What it took: collision pieces, per-leaf frees, visuals hidden without `Node3D.visible` on the chunk root
(that walks 1,500 bodies: 1 – 3 ms), and the upload gate of section 3.4.

### 8.3 Frame times at rest

Section 9: 2.8 – 3.6 ms average at street level in every district and venue (p99 4.2 – 4.8 ms), 4.1 – 5.8 ms
from 700 m up.

### 8.4 Memory

| | Static RAM | Video memory (textures / buffers) |
|---|---|---|
| town spawn, 9 FULL + 16 FAR | 319 MiB | 509 MiB (311 / 111) |
| residential (1,125 houses in the chunk) | 410 MiB | 587 MiB (313 / 186) |
| industrial | 427 MiB | 597 MiB (317 / 194) |
| after 3 km at 110 km/h (15 FULL incl. LRU + 12 FAR) | 393 – 433 MiB | 534 – 574 MiB |
| 7 × 7 skyline: town / residential / industrial | 351 / 449 / 453 MiB | 589 / 665 / 665 MiB |
| HIGH preset (7 × 7, MSAA 2×): town / industrial | 351 / 444 MiB | 647 / 736 MiB |
| headless (collision only) after repeated laps | 502 – 515 MiB, flat between laps (+0 … 1 MiB) | – |

About 310 MiB of the video memory is the shared texture set (23 sets at 2048², 16 material slots), loaded once. Budget for
the mini PC: under 700 MiB video memory and under 500 MiB static RAM for the world with the 7 × 7 skyline at
the MINI_PC / BALANCED presets (measured maxima 697 / 472 MiB); HIGH reaches 736 MiB. Object
count is stable over repeated laps (+0.85 % between lap 2 and 3, physics-server internals).

## 9. Rendered check

`game/tests/world_render_check.gd` teleports to each place, measures the chase camera at rest, a 360° turn
at street level and two aerial views, saves screenshots, then flies across chunk borders. It needs a display;
for an unattended run use a private virtual compositor, as `scripts/record_demo.sh` does:

```bash
export XDG_RUNTIME_DIR=/run/user/$(id -u)
kwin_wayland --virtual --no-lockscreen --socket wl-world --width 1920 --height 1080 &
WAYLAND_DISPLAY=wl-world godot --display-driver wayland --path game --resolution 1920x1080 \
    res://tests/world_render_check.tscn -- --out=/tmp/shots --seconds=5 --fly=110
```

Last run, built-in terrain, MINI_PC preset (5 × 5 skyline, FSR 0.77), vsync off. Frame times in ms.
"Street 360°" is a camera 2.3 m above the road turning a full circle in 5 s (1,300 – 1,700 frames);
"chase" is the player camera with the bike at rest (2 s).

| Place | View | avg | p95 | p99 | max | Draw calls avg / max | Primitives avg / max | Video memory | Static RAM |
|---|---|---|---|---|---|---|---|---|---|
| Town centre (spawn) | chase | 3.49 | 4.06 | 4.21 | – ¹ | 442 | 375k | 509 MiB | 318 MiB |
| | street 360° | 2.90 | 3.94 | 4.18 | 8.19 | 311 / 447 | 354k / 430k | | |
| | 700 m up | 5.19 | 6.07 | 6.16 | 6.29 | 588 | 434k | | |
| Residential (491, 6432) | chase | 4.25 | 4.87 | 5.09 | – ¹ | 425 | 498k | 587 MiB | 410 MiB |
| | street 360° | 3.05 | 4.28 | 4.55 | 7.30 | 347 / 447 | 388k / 590k | | |
| | 700 m up | 5.32 | 6.40 | 6.59 | 6.66 | 628 | 620k | | |
| Industrial (1483, 4430) | chase | 4.17 | 4.79 | 5.00 | – ¹ | 358 | 331k | 597 MiB | 427 MiB |
| | street 360° | 3.60 | 4.69 | 4.84 | 6.39 | 351 / 417 | 385k / 529k | | |
| | 700 m up | 4.06 | 5.46 | 5.78 | 6.01 | 594 | 456k | | |
| Pump track | chase | 3.92 | 4.73 | 5.18 | – ¹ | 388 | 364k | 588 MiB | 420 MiB |
| | street 360° | 2.81 | 3.84 | 4.20 | 8.43 | 309 / 439 | 406k / 466k | | |
| Race circuit | chase | 3.26 | 4.07 | 4.52 | – ¹ | 308 | 234k | 549 MiB | 382 MiB |
| | street 360° | 3.25 | 4.25 | 4.36 | 6.30 | 204 / 295 | 259k / 371k | | |
| MX track | chase | 4.29 | 4.82 | 5.22 | – ¹ | 224 | 349k | 542 MiB | 368 MiB |
| | street 360° | 3.43 | 4.58 | 4.76 | 7.09 | 177 / 301 | 240k / 394k | | |
| Flight 110 km/h, 4 borders | forward | 3.01 | 3.80 | 4.19 | 9.68 | 309 / 461 | 288k / 378k | 567 MiB | 433 MiB |

¹ In that run the first chase frame contained the PNG encoding of the screenshot (190 – 260 ms); the script
now resets its clock (verified in the preset runs below: chase max 5.0 ms).

Every view runs above 150 fps; the worst p99 is 6.6 ms (aerial view of the housing estate). The map is CPU /
draw-call bound, not fill bound, on this GPU: frame time follows draw calls (300 – 630) more than resolution.

Skyline and presets (street 360° avg / p99 in ms, video memory):

| Setting | Town | Residential | Industrial | Video memory | Notes |
|---|---|---|---|---|---|
| MINI_PC: 5 × 5, LOD0 220 m, FSR 0.77 | 2.90 / 4.18 | 3.05 / 4.55 | 3.60 / 4.84 | 509 – 597 MiB | default |
| same, 7 × 7 skyline (`--skyline=3`) | 2.70 / 4.09 | 3.08 / 4.59 | 3.71 / 4.90 | 589 – 665 MiB | 700 m up: 5.6 – 5.8 ms avg |
| BALANCED: 7 × 7, LOD0 300 m, FSR 0.9 | 3.45 / 4.67 | – | 3.53 / 4.79 | 611 – 697 MiB | |
| HIGH: 7 × 7, LOD0 400 m, MSAA 2×, native | 5.02 / 5.74 | – | 4.43 / 5.74 | 647 – 736 MiB | one 383 ms frame in the town turn (first use of the MSAA pipelines) |

The 7 × 7 skyline costs nothing measurable at street level (the extra chunks are 24 far meshes and 24 `lod2`
meshes, mostly behind houses) and 60 – 80 MiB of video memory; from the air it costs 0.4 ms. Flight at
150 km/h with 7 × 7: p99 4.68 ms, max 12.0 ms, 0 frames over 16.7 ms, 0 frames without ground, streamer
slices p99 2.69 / max 3.85 ms.

What to turn down on a weaker iGPU: the steps below are now the `MINI_PC_LOW` preset
(`--quality=low`, `Quality.LADDER` in `game/settings/quality.gd`; measurements in docs/PERFORMANCE.md):

1. 5 × 5 skyline: −60 … 80 MiB video memory, fewer far chunks to stream.
2. `streamer.building_shadows = false`: LOD0 buildings stop casting shadows.
3. `lod0_end` 220 → 150 m and terrain detail 0.8 → 0.6: fewer primitives.
4. FSR scale 0.6 and shadow distance 80 → 50 m, hard shadow filter.
5. 1k textures: `WorldMaterials.set_texture_limit(1024)` rebuilds the shared 2048² textures from their own
   mip level 1 at load (no second data set on disk, no re-encoding).
6. `--rendering-method mobile` on top: the terrain shader and the materials are compatible; not measured.

What the screenshots show (looked at, `*_chase`, `*_street`, `*_above`, `*_high`, `fly_*`): roads with
markings, kerbs and footpaths sit on the terrain without gaps; houses stand on the ground with their skirts
hidden; the skyline of `lod2` blocks reads as a town up to the fog; the three venues sit level on their pads
with their gantries, fences and HUD; no holes, no z-fighting on the pads, no missing chunks in any view.
Rough: the terrain is a khaki dry-paddock grass with flat tints for clay / water areas and no vegetation, the
venue lawns are saturated green rectangles with a hard edge against it, one large warehouse in the
industrial view is plain grey (flat-colour material slot), there are no trees, street furniture or parked
cars (not in the data), and the low-resolution heights make the land look flatter and smoother than it is.

## 10. Server collision (`game/server/world_collision.gd`)

Pure math on the server subset: `server/heightfields/chunk_XX_YY.h16` (65 × 65 heights, 15.6 m),
`.s8` (surface ids) and `chunks/collision/chunk_XX_YY_bld.json` (footprints with floor / roof heights).
No physics server, no scene tree, works on the ARM64 headless build.

```gdscript
var wc := WorldCollision.new()
wc.open("res://assets/map_data")                       # false when the subset is missing
# open() has already installed the venue pads (ServerVenuePads); wc.set_pads([...]) replaces them
wc.set_active_chunks(interest.active_chunks())         # loads new ids, drops the rest
wc.height_at(pos) -> float                             # bilinear; NAN outside the active chunks
wc.surface_at(pos) -> int                              # ebike::Surface 0..9 (water = Mud)
wc.line_of_sight(a, b) -> bool                         # terrain + building prisms
wc.building_at(pos) -> Dictionary                      # {y0, y1, index, chunk} or {}
wc.lazy = true                                         # tools: load chunks on first query
```

* Buildings are prisms: footprint polygon from floor − 2 m to `ycol` (the top of the collision mesh). They
  are indexed in a 16 × 16 grid of 62.5 m cells per chunk; footprints that reach into a neighbouring chunk are
  listed in a global spill table. A query walks the cells the segment crosses (DDA), does a slab test against
  each candidate's bounding box and then an exact segment / polygon test. Terrain: the height field is
  sampled every 7.8 m along the segment.
* Measured (9 town chunks, 3,645 buildings; idle machine, about twice these under load): **33 µs per `line_of_sight`** (20,000 eye-level segments of
  30 – 300 m, 52 % clear), 1.3 µs per `height_at`, 1.3 µs per `surface_at`; load 5.6 ms per chunk;
  **57 KiB of arrays per chunk** (80 KiB of static memory).
* Agreement with Jolt ray casts against the client's building colliders: 1,939 of 1,940 random segments
  (99.95 %). Server heights vs the client's 512² tile: mean 0.08 m, max 1.4 m (15.6 m sampling).
* Outside the active chunks nothing blocks (`line_of_sight` = true, `height_at` = NAN).

Hook lines for the lead are in section 12.

## 11. Switching to real LiDAR data later

Nothing in the runtime depends on the fallback data set.

1. Re-run the data pipeline with LiDAR heights; keep the tile format (512² EXR, metres, `index.json` with
   `low_res_fallback: false`).
2. `tools/install_oran_park.sh --link game/assets`, `godot --headless --path game --import`.
3. Run the three tests. Expect: more mixed terrain cells (more bodies per chunk, watch `cells` in
   `stats_report()`), larger height ranges per chunk (mesh skirts hang at most 32 m, `_grid_mesh` in
   `world_terrain_builtin.gd`; deepen them if gaps show between LODs), venue pads with more cut and fill (re-check the relief column of
   section 7 with the site script logic in `OranParkMap.venue_pads`).
4. The server `.h16` fields must be regenerated from the same heights, or `height_at` on the server drifts
   from the client.

## 12. Integration hooks (not applied: files outside this work's scope)

Server (`game/server/server_core.gd`):

```gdscript
var world_collision := WorldCollision.new()                       # field
# _init(), after npc_world is configured:
if world_collision.open(MapRegistry.ORAN_PARK_DIR):
	# venue pads: installed by open() from ServerVenuePads (no WorldData needed on the server)
	if npc_world.ctx != null:
		npc_world.ctx.los_override = world_collision.line_of_sight
# where the active chunk list changes (next to npc_world.set_active_chunks(active)):
world_collision.set_active_chunks(active)
```

`game/server/agent_main.gd` (`_on_chunks`): `world_collision.set_active_chunks(d.chunks)`.
`WorldContext.los_override` passes `(a, b)`; `line_of_sight`'s third parameter defaults to terrain on.

Quality: applied. `Quality.apply()` calls `apply_quality(preset)` on every node in the group
`map_session` (and on the group `quality_listener`); `OranParkMap.apply_quality` forwards skyline, LOD0
distance and terrain detail to `streamer.apply_quality()`, which also reads building shadows and the
texture limit from `Quality.settings()` and restyles the building meshes that are already loaded. Table
(`OranParkMap.QUALITY_TABLE`, indexed by preset value): MINI_PC = 5 × 5 skyline, LOD0 220 m, terrain detail
0.8, shadows 80 m; BALANCED = 7 × 7, 300 m, 1.0, 110 m; HIGH = 7 × 7, 400 m, 1.3, 150 m; MINI_PC_LOW (3) =
5 × 5, 150 m, 0.6, 50 m.

Native: section 6.1 (applied).

Minimap: `streamer.road_polylines(coord)` per loaded chunk, `chunk_loaded` / `chunk_unloaded` to add and
remove them; `OranParkMap.places` for markers.

## 13. Known issues and rough edges

* **Whole-frame spikes at borders.** See docs/PERFORMANCE.md for the current numbers. Two different frames
  used to follow a border: a 35 - 45 ms one a tenth of a second later, which was the minimap redrawing its
  road texture with one unbatched draw call per road (fixed in `ui/ride_map.gd`), and a 20 - 30 ms one 80 m
  past the border, which WAS the streaming: every display change of the anchor change plus the dressing and
  rail nodes of the removed chunks in one frame (fixed, section 3.3). Building meshes arrive per LOD
  (section 3.1).
* **Measurements were taken on a shared machine** (other test runs were active at times). One early run
  showed the industrial site at 7.8 ms avg; three later runs showed 3.5 – 3.7 ms. Treat single numbers as
  ± 0.5 ms.
* **Terrain surface error**: none with the surface grid (section 6.1); 0.64 % on open terrain only with a
  library from before it (masked fallback).
* **The surface raster does not mark buildings** (grass runs under them) and has no asphalt id under some
  road edges; the ride test strays onto "grass" for 2.9 s at one roundabout exit while 2.2 m off the lane
  centre (98.7 % asphalt over 2.2 km instead of 100 %).
* **Kerbs are raised steps with square returns.** The AI rider of the ride test falls when it meets one at a
  shallow angle at 40 km/h; the test leaves the road at 16 km/h and 50°. Real players will hit this too.
* **Worker job time**: the per-vertex GDScript loops of mixed terrain cells are gone with the surface grid
  (docs/PERFORMANCE.md has the per-stage times); what is left is scene loading and material sharing.
* **Venue build time** (2.0 s of the 3.4 s start) is spent in the venue builders, all three at start. They
  could be built on first approach.
* **Terrain3D backend**: works (heights exact, control map, textures) but stutters at every border
  (section 5.4), its texture layers are plain albedo / normal without height or roughness packing, and
  1.1.0 leaks one shader at exit. Not the default.
* **Access roads** are straight gravel ribbons draped on the terrain (25 m, 118 m, 443 m), not graded and not
  in the lane graph; AI traffic does not use them.
* **Pads**: the race circuit site has 8.7 m of natural relief, so its pad cuts and fills several metres
  (blended over 60 m); with
  LiDAR heights the site needs re-checking (section 11).
* **`.import` files**: Godot writes 768 `.import` files next to the `.glb` files inside
  `assets_cache/oran_park/map_data` (through the symlinks). Harmless, but they are in the cache directory.
* **Not verified**: the Mobile renderer, an exported build (the runtime `GLTFDocument` fallback path was
  measured in a scratch project but not in an export), machines other than the 680M, the ARM64 server
  binary (the server loader is plain GDScript and was tested on x86_64 only), the native patch (not compiled).

Data-pipeline requests, most useful first:

1. Buildings in the surface raster (an id or a mask bit) and asphalt under the full road width including
   roundabout aprons: removes the last surface mismatches and lets spawn rules trust the raster.
2. Visual `.glb` split into `lod0`, `lod1`, `lod2` files (or `lod2` alone in a small file): FAR chunks then
   load a few kilobytes instead of the whole chunk scene, and uploads spread over more frames.
3. `kerbed` per lane in `road_graph.bin` (it is in the JSON only) and rounded or ramped kerb returns at
   junctions and driveways.
4. A 1k texture set option for 4 GB machines.
5. Landuse per chunk (`residential` / `industrial` / `commercial`) in the chunk JSON: the two district
   teleports were picked from building statistics.
6. `.h16` server fields regenerated together with the client tiles (they must come from the same heights).

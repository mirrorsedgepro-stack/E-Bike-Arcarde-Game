# Grind rails

Permanent grindable rails, handrails, guardrails and waxed ledges across the Oran Park world, the grind
mechanic itself, the hero zones and the named-spot records ("KING OF THE RAIL").

| Part | Where |
|---|---|
| Grind mechanic, rail types, materials, VFX, audio, records client | `game/grind/` |
| Chunk rail streaming | `game/world/chunk_rail_loader.gd` (the spec's `res://scripts/world/`) |
| Hero zone prefabs and sites | `game/world/hero_spots/` (the spec's `res://scenes/world/hero_spots/`) |
| OSM extraction | `tools/extract_oran_park_rails.py`, `scripts/assets/oranpark_rails.py` (see Pipeline) |
| Server records | `game/server/spot_record_store.gd`, protocol v3 (docs/NETWORK.md §12b) |

Tests: `grind_physics_test.tscn` (real bike on rails), `grind_world_test.tscn` (loader, hero zones, baked
rails, static maps), `net_spot_records_test.gd`, `net_spot_loopback.sh`, `spot_records_client_test.tscn`,
`scripts/assets/tests/test_oran_park_rails.py`; rendered: `game/tests/rail_shots.sh` → `build/rail_shots/`.

## Contract

A rail is a polyline through the **top of the grind edge**, in point order. Three forms, all equivalent to
the controller:

* `GrindRailData` (plain data in the static `GrindRailIndex` hash grid, 16 m cells): what the chunk loader
  registers. No node per rail.
* `GrindRail3D extends Path3D` (group `grind_rail`): the node form, used by the hero zones and by Spot
  Builder rails (`SpotCatalog.make_rail()`; registers itself in `GrindRailIndex` on entering the tree). Exports
  `rail_id`, `spot_id`, `material_type` (`&"stainless" | &"painted_steel" | &"waxed_concrete"`), `kind`
  (`&"flat" | &"down" | &"kinked" | &"curved" | &"ledge" | &"guardrail"`), `difficulty_tier` (1 - 5),
  `with_trigger` (adds a `GrindTrigger` Area3D; the lock test itself is analytic and does not need it).
* Any other `Path3D` in group `grind_rail`: picked up by `GrindRailIndex.sync_group()`
  every 0.5 s. The same five names are read as properties or, failing that, as metadata; all are optional.
  Curve points are used as straight segments (bake curved props into points).

The stunt system's first geometry-only sampler (`game/stunts/grind_rail.gd`, `class_name GrindRail`) has been
removed: `game/grind` is the only rail type, and the stunt scorer reads the controller's state. (The node class
keeps the name `GrindRail3D`.)

Ledge convention: the solid is on the LEFT of the point order and the bike grinds on the right, so a ledge
is one-way. Bars and guardrails can be ridden both ways.

`GrindController` (child of the player bike, group `grind_controller`; `GrindKit.attach(bike, map_id, world,
hud_layer)` adds it with `GrindFx`, the map's static rails, `SpotRecords` and the banner):

```gdscript
signal grind_started(state: Dictionary)
signal grind_ended(state: Dictionary, reason: StringName)   # end | pop | fall | stall | reset
signal kink_crossed(angle_rad: float)
func get_grind_state() -> Dictionary
func is_grinding() -> bool
func request_pop_off() -> void
```

State keys: `grinding`, `rail_id`, `spot_id`, `material`, `kind`, `stance` (`&"fifty_fifty" | &"feeble" |
&"smith"`), `distance_m`, `speed`, `roll_error_deg`, `segments_crossed`, `transferred`, `time`; extra:
`rail_length_m`, `entry_speed`, `max_speed`, `tier`, `mode`, `position`, `tangent`, `slope_deg`.

### How the bike is held

No native change. The bike stays a normal `EBikeBody3D`; while grinding, the controller (physics priority
-5, before the step) writes the body's linear and angular velocity every tick as a servo towards the pose
one tick ahead on the spline, pre-compensating gravity, so the native sim sees an airborne bike and Jolt
integrates the pose. Speed along the rail is the controller's own state:

    dv/dt = -g * tangent.y  -  mu * g * cos(slope)  -  0.0026 * v^2

The contact point is a peg point derived per bike (wheel rest height less 30 % of the suspension travel),
offset 0.09 m sideways, so the bike hangs beside the rail. Balance is an inverted pendulum in roll, pushed by
entry error, kinks, curves and a small wobble, corrected by steer / body-lean input; past the fall angle the
grind ends with `fall`. On release (`end`, `pop`, `stall`, `fall`) the body keeps the rail velocity (`pop`
adds 2.6 m/s up). A new lock within 2 s without touching the ground sets `transferred`.

Lock-on needs: airborne (Arcade also locks from the ground when steering into a rail lower than the pegs can
reach), peg point inside the capture window, approach and heading within the limits, speed above the minimum.

### Tuning (`grind_controller.gd`, per mode `[Realistic, Arcade]`)

| Constant | Values | Meaning |
|---|---|---|
| `CAPTURE_RADIUS` | 0.30 / 0.48 m | horizontal reach of the lock |
| `CAPTURE_BELOW`, `CAPTURE_ABOVE` | 0.14 / 0.32, 0.35 / 0.50 m | vertical window |
| `MAX_APPROACH_DEG`, `MAX_HEADING_DEG` | 35 / 50, 45 / 60 | velocity and nose angle to the rail |
| `MIN_SPEED` | 2.0 / 1.5 m/s | |
| `ASSIST`, `ROLL_DAMPING` | 4.6 / 15, 1.3 / 5.5 | self-righting (instability is 6 in both) |
| `KINK_JOLT`, `CURVE_PUSH`, `ENTRY_JOLT`, `WOBBLE` | 1.1 / 0.35, 0.055 / 0.02, 0.9 / 0.3, 0.55 / 0.18 | disturbances |
| `FALL_DEG` | 42 / 62 | |

Exports: `peg_offset` 0.09, `fifty_fifty_deg` 12, `stall_speed` 0.7, `pop_speed` 2.6, `transfer_window` 2.0.

### Materials (`grind_materials.gd`)

| Material | mu | Slide from 8 m/s (measured) | Effect |
|---|---|---|---|
| `stainless` | 0.08 | 36.6 m | bright sparks, crisp ring |
| `painted_steel` | 0.14 | 21.8 m | medium sparks + paint chips, hollow clang |
| `waxed_concrete` | 0.22 | 14.1 m | dust + sparse dull sparks, gritty scrape |

**Part hook (waxed pegs).** One multiplier on the rail friction, `GrindController.friction_multiplier`
(export, 0.1..2, default 1): `mu = GrindMaterials.friction(material) * friction_multiplier`, nothing else
reads it. `set_part_friction_multiplier(m)` / `get_part_friction_multiplier()`. The garage sets it where it
applies a build (`Garage.apply_to_bike()` -> `apply_part_flags(bike, flags)`, on the bike's child controller
and on any node in group `grind_controller` whose `bike` is that bike); a controller that is added later
reads the bike's `garage_flags` meta in `_ready()`. Flag `waxed_pegs` (part `pegs_waxed`) gives
`PartData.WAXED_PEG_GRIND_FRICTION` = 0.6: on waxed concrete the 8 m/s slide goes from 14.1 m to 23.0 m
(`grind_physics_test`, "waxed pegs").

`GrindFx` takes one external slot (priority 85) from the `VfxDirector` budget: at most 110 spark + 70 debris
particles, scaled by the director's grant. Sounds are synthesised at start-up (`GrindAudio`), no files.
All rail visuals use three shared `ShaderMaterial`s (`GrindLook`, `rail_surface.gdshader`); vertex colour
red is the wear mask (polished stripe / scuffed edge / wax strip).

Rail highlight: a rim glow on those three materials within 25 m of the bike. Setting `rail_highlight` in the
SaveGame `settings` section: `auto` (on in Arcade, off in Realistic; default), `on`, `off`; key G cycles it.

## Streaming

`ChunkRailLoader.install(world, streamer, map_dir)` follows the streamer's `chunk_loaded(coord, FULL)` /
`chunk_unloaded(coord)`. Per chunk a worker thread parses the JSON into `GrindRailData` (grid cells planned
there too), loads `chunk_XX_YY_rails.glb` and cuts the collision glb into pieces; the main thread inserts
them within `budget_ms` (0.6) per frame and removes everything on unload. `as_nodes = true` builds
`GrindRail3D` (+ `GrindTrigger` with `node_triggers`) per rail instead. Rails whose id starts with `hero_`
are skipped on the client (the hero prefab owns them); they are in the JSON for the server's spot table.

The rail visuals are separate `chunks/rails/*.glb` files, not merged into `visual/chunk_X_Z.glb`: the
443 MB of chunk visuals need no rebuild or re-import, and the rail stage runs alone in seconds. Cost: one
extra mesh instance per chunk with 1 - 3 surfaces.

## Hero zones

`HeroSpot` (`game/world/hero_spots/hero_spot.gd`) builds a zone in code from `zone_id`; the `.tscn` files
beside it are that node with an id set, so a zone can be dropped into any scene. One mesh (3 rail materials)
plus a ground slab per zone. Sites come from `hero_sites.json`; `HeroSpots.plan(world_data)` adds a graded
`WorldPad` per site (level = natural height, 8 m blend) and `HeroSpots.place_all(world, places)` places them
and adds teleport places `spot_<id>` (`--place=spot_town_podium`).

| Zone | Scene | Site (x, z) | Locality |
|---|---|---|---|
| 1 beginner | `pump_plaza.tscn` | 48.8, 100.6 | Oran Park, beside the pump track |
| 2 technical street | `town_podium.tscn` | -15.6, 85.9 | Oran Park town centre |
| 3 high speed | `industrial_dock.tscn` | 1772.5, 4293.0 | Smeaton Grange industrial estate |
| 4 flow / transfer | `overpass_flow.tscn` | 208.3, 4625.7 | Narellan, beside the Camden Bypass bridge |
| 5 race perimeter | `race_pits.tscn` | 837.9, -4498.1 | race circuit venue |
| 5 MX perimeter | `mx_deck.tscn` | -3925.8, 613.3 | MX venue |

After changing a zone: `godot --headless --path game -s res://world/hero_spots/export_hero_rails.gd`, then
`python3 tools/extract_oran_park_rails.py --chunks all` (merges `hero_rails.json` into the chunk JSON and
the spot table).

Maps that are not streamed get zones from `StaticRails.placements(map_id)`: testbed (five zones at x = 80, z = 42 - 190, clear of the test lanes), `tokyo` (`street_mini` on a footpath), `pump_track` and `mx_track` venue scenes.

## Named spots

Spot ids are `[a-z0-9_]`, at most 40 bytes. `SpotRecords` sends a result at `grind_ended` (distance) and
again when the combo banks (`StuntScorer.grind_scored`, XP); the server keeps the longest distance and the
highest combo XP per spot, separately for Realistic and Arcade, in `leaderboards.json`. Offline the personal
bests are kept in the SaveGame section `spot_records`. `RailKingBanner` shows the holder within 45 m of a
spot and a toast on a new record.

Oran Park spots (44):

* **industrial_dock**: `industrial_barrier_run_01` (ledge, waxed_concrete, tier 3, 32 m), `industrial_barrier_run_02` (ledge, waxed_concrete, tier 3, 36 m), `industrial_dock_edge_01` (flat, stainless, tier 3, 52 m), `industrial_dock_run_01` (flat, stainless, tier 2, 25 m), `industrial_dock_run_02` (flat, stainless, tier 3, 35 m), `industrial_dock_run_03` (flat, stainless, tier 4, 50 m), `industrial_ramp_rail_01` (down, stainless, tier 3, 13 m), `industrial_ramp_rail_02` (down, stainless, tier 3, 13 m)
* **mx_deck**: `mx_deck_rail_01` (flat, stainless, tier 2, 9 m), `mx_kicker_gap_01` (flat, stainless, tier 3, 12 m), `mx_kicker_gap_02` (flat, painted_steel, tier 4, 22 m), `mx_transfer_01` (flat, painted_steel, tier 4, 10 m), `mx_transfer_02` (down, stainless, tier 4, 12 m)
* **town_podium**: `oran_podium_amphi_01` (curved, stainless, tier 3, 19 m), `oran_podium_amphi_02` (curved, stainless, tier 3, 12 m), `oran_podium_amphi_wall_01` (ledge, waxed_concrete, tier 2, 31 m), `oran_podium_hubba_01` (kinked, waxed_concrete, tier 3, 6 m), `oran_podium_hubba_02` (kinked, waxed_concrete, tier 3, 6 m), `oran_podium_kink_01` (kinked, stainless, tier 4, 8 m), `oran_podium_kink_02` (kinked, stainless, tier 4, 8 m), `oran_podium_planter_01` (ledge, waxed_concrete, tier 2, 14 m), `oran_podium_planter_02` (ledge, waxed_concrete, tier 2, 14 m), `oran_podium_planter_03` (ledge, waxed_concrete, tier 2, 14 m), `oran_podium_planter_04` (ledge, waxed_concrete, tier 2, 14 m)
* **overpass_flow**: `overpass_culvert_ledge_01` (ledge, waxed_concrete, tier 2, 22 m), `overpass_culvert_ledge_02` (ledge, waxed_concrete, tier 2, 22 m), `overpass_culvert_ledge_03` (ledge, waxed_concrete, tier 2, 24 m), `overpass_guard_sweep_01` (curved, painted_steel, tier 3, 36 m), `overpass_guard_sweep_02` (curved, painted_steel, tier 3, 36 m), `overpass_ramp_rail_01` (kinked, stainless, tier 3, 41 m), `overpass_ramp_rail_02` (kinked, stainless, tier 3, 41 m)
* **pump_plaza**: `pump_plaza_aframe_01` (kinked, stainless, tier 2, 11 m), `pump_plaza_flatbar_01` (flat, stainless, tier 1, 6 m), `pump_plaza_flatbar_02` (flat, stainless, tier 1, 8 m), `pump_plaza_ledge_01` (ledge, waxed_concrete, tier 1, 9 m), `pump_plaza_ledge_02` (ledge, waxed_concrete, tier 1, 12 m), `pump_plaza_ledge_03` (ledge, waxed_concrete, tier 2, 8 m), `pump_plaza_longbar_01` (flat, stainless, tier 1, 32 m), `pump_plaza_rainbow_01` (curved, stainless, tier 2, 8 m), `pump_plaza_rainbow_02` (curved, stainless, tier 2, 14 m)
* **race_pits**: `race_deck_drop_01` (down, stainless, tier 3, 9 m), `race_deck_rail_01` (flat, stainless, tier 3, 26 m), `race_pit_barrier_01` (guardrail, painted_steel, tier 2, 28 m), `race_pit_barrier_02` (guardrail, painted_steel, tier 3, 28 m)

## Pipeline

Python side of the grindable rails: OpenStreetMap features + the conformed height grid `T` → per-chunk grind
splines, visuals and collision for the Oran Park map. Code: `scripts/assets/oranpark_rails.py` (library),
`tools/extract_oran_park_rails.py` (stand-alone tool), `tools/propose_oran_park_hero_sites.py` (pads of the curated
zones), tests in `scripts/assets/tests/test_oran_park_rails.py`. Coordinates and chunk naming are those of
`docs/ORAN_PARK.md` §1 (x east, z south, y up, 1 unit = 1 m, chunk `(cx, cz)` north-west corner at
`(cx·1000 − 8000, cz·1000 − 8000)`).

### Usage

```bash
python3 tools/propose_oran_park_hero_sites.py --write    # once, and after a terrain / building rebuild (30 s)
python3 tools/extract_oran_park_rails.py --chunks all    # all 256 chunks, one process per core (4-8 s on 16 cores)
python3 tools/extract_oran_park_rails.py --chunks "7,7,9,9;8,11,10,13" --jobs 4
python3 tools/extract_oran_park_rails.py --chunks all --force   # also rebuild chunks that are up to date
python3 tools/extract_oran_park_rails.py --verify        # independent check of the files on disk, exit code 1 on a failure
python3 tools/build_oran_park_chunks.py --jobs 8         # buildings, then the same rail stage (--no-rails skips it)
```

The extractor runs on its own (no terrain, road or building rebuild) and writes only
`assets_cache/oran_park/map_data/chunks/rails/`. A chunk is skipped when its inputs and settings are unchanged
(hash of the `rails` settings, the size / mtime of the height grid, OSM clip, lane graph, footprints and surface
raster, and the content of `hero_sites.json` / `hero_rails.json`); `--force` overrides. `index.json` is merged, so
a partial run keeps the other chunks' entries. Hero rails are placed by chunk: after `hero_rails.json` changes the
key changes and every chunk named by `--chunks` is rebuilt, so run `--chunks all`.

Inputs: `raw_data/osm/oran_park_16km.osm.pbf` (through `raw_data/work/osm_parsed.pkl`, plus one extra pass cached
as `raw_data/work/rails_osm_extras.pkl` for bench nodes, pedestrian areas, `barrier=guard_rail` ways and place
nodes), `raw_data/work/{height_conformed.npy, footprints_all.pkl, surface.npy}`,
`assets_cache/oran_park/map_data/road_graph.json`, `game/world/hero_spots/hero_sites.json`, optional
`game/world/hero_spots/hero_rails.json`.

Install: `tools/install_oran_park.sh` copies the whole of `map_data/`, rails included. `--server` takes
`chunks/rails/*.json` (the chunk files and `index.json`) and `chunks/rails/col/` but never the visual
`chunk_XX_YY_rails.glb`. In this checkout `game/assets/map_data/chunks` is a symlink into `assets_cache`, so the
outputs are visible to Godot as soon as they are written (the visual `.glb` files get imported; `col/` holds a
`.gdignore`).

### Settings: `tools/oran_park.json` → `rails`

Defaults live in `oranpark_rails.DEFAULTS`; the file overrides them one level deep.

| Key | Default | Meaning |
|---|---|---|
| `min_piece_m` | 2.5 | Pieces shorter than this after clipping at chunk borders are dropped (benches are 1.8 m by definition and are never clipped) |
| `max_rails_per_chunk` | 150 | Density cap: OSM-tagged rails stay, procedural ones are thinned by a hash. Not reached today (densest chunk: 69 generated) |
| `chord_tolerance_m`, `max_point_gap_m` | 0.03, 2.0 | Polyline simplification; the gap limit applies to curved rails |
| `keep_out[]` | three venues | `{id, rect [x0, z0, x1, z1], margin_m}`: venue footprints of `docs/WORLD_STREAMING.md` §7, grown by their blend margin (12 / 60 / 30 m). Nothing is generated inside |
| `hero_sites`, `hero_site_margin_m` | `game/world/hero_spots/hero_sites.json`, 10 | Site pads (their `aabb` grown by the margin) are keep-out boxes too |
| `hero_rails` | `game/world/hero_spots/hero_rails.json` | Curated rails merged into the chunk JSON and the index |
| `stairs.*` | | `enabled`, `default_width_m` 2.0, `centre_rail_min_width_m` 2.4, `rail_height_m` 0.90, `rail_inset_m` 0.06, `max_riser_m` 0.18, `min_going_m` 0.26, `flat_drop_m` 0.3, `steep_deg` 25, `long_m` 12, `post_spacing_m` 1.5, `ground_sample_m` 2.0, `ground_tolerance_m` 0.08 |
| `guardrail.*` | | `osm_guard_rails`, `edge_offset_m` 0.6, `height_m` 0.72, `post_spacing_m` 2.0, `curved_min_turn_deg` 15, `cut_clearance_m` 0.3, `sample_m` 2.0 |
| `ledges.*` | | `osm_benches`, `height_m` [0.45, 0.60], `width_m` 0.5, `length_m` [4, 12], `path_offset_m` [1.2, 2.0], `bench_length_m` 1.8, `bench_height_m` 0.45, `bench_depth_m` 0.45, `spacing_m` 35, `bench_share` 0.4, `max_per_area` 12, `max_slope` 0.08, `max_ground_dev_m` 0.05, clearances `clear_lane_m` 1.0, `clear_building_m` 1.0, `clear_driveway_m` 1.0, `clear_road_m` 1.5, `clear_path_m` 0.3, `clear_item_m` 3.0, `areas` [park, school, plaza] |
| `supplement.*` | all on | **The procedural supplement.** Switches `arterial_curve_guardrails`, `bridge_edges`, `park_ledges`, `park_benches`; thresholds `arterial_classes` [primary, trunk, secondary], `arterial_curve_radius_m` 250, `arterial_curve_min_length_m` 20, `arterial_curve_window_m` 32, `bridge_min_length_m` 6 |

### What OpenStreetMap has, and what is supplemented

Counts inside the 16 km square (run of 2026-12-23, fallback elevation):

| OSM feature | In the data | Result |
|---|---:|---|
| `highway=steps` ways | 180 | 152 staircases built (skipped: 15 indoor / escalator / `level=*`, 11 with their midpoint inside a building footprint, 1 shorter than 0.6 m, 1 with its midpoint outside the square) → 238 handrail pieces `o_st_…` on 119 of them; the other 33 are shorter than 2.5 m and get the stair body only. No way has a `width` tag, so all are 2.0 m and none gets a centre rail. **114 of the 152 are nearly flat** (measured drop < 0.3 m on the 30 m elevation model) |
| `barrier=guard_rail` ways | 5 (587 m) | 5 rails `o_gr_…` |
| `bridge=*` ways | 328: 113 road (5.73 km), 215 path | Road bridges only: 256 edge pieces `p_br_…` (9.6 km). Path bridges get nothing |
| arterial ways (primary / trunk / secondary) | 1,820 (272.7 km) | 339 pieces `p_ac_…` (12.1 km) on the outside of bends tighter than 250 m |
| `leisure=park` / `amenity=school` polygons | 318 / 57 | 881 ledges `p_lg_…`, 688 benches `p_bn_…` along the 7,893 footway / path / cycleway / pedestrian ways |
| plazas: `highway=pedestrian` + `area=yes` / `place=square` | 45 / 0 | Included above (ledges along the inside of the outline too) |
| `amenity=bench` nodes | 276 | 185 benches `o_bn_…` at the mapped spot. 53 fail a clearance check (17 building, 14 pitch / playground / car park, 8 slope, 4 lane, 3 water, 3 chunk border, 2 road, 1 path, 1 uneven ground), 38 are within 3 m of a bench already placed |

`rail_id` prefixes: `o_` = the rail stands for a tagged OSM feature of that kind (steps, guard rail, bench node);
`p_` = **procedural supplement** (bridge edges, arterial bends, park ledges and benches: OSM has the bridge, the
road or the park, not the rail); `hero_` = curated, from `hero_rails.json`. The index counts the three sources
separately. Second token: `st` stair handrail, `gr` mapped guard rail, `bn` bench, `br` bridge edge, `ac` arterial
curve, `lg` ledge; then the OSM way / node / area id, `l` / `r` / `c` or a counter, and a piece number when the
rail was cut (by a crossing road, then by a chunk border).

Totals of the run (2,636 rails, 33.7 km; 2,592 generated + 44 hero):

| | |
|---|---|
| By kind | flat 1,019 · ledge 894 · guardrail 439 · curved 169 · kinked 77 · down 38 |
| By material | stainless 1,134 · waxed_concrete 896 · painted_steel 606 |
| By source | procedural 2,164 · osm 428 · hero 44 |
| By tier | 1: 1,759 · 2: 586 · 3: 235 · 4: 32 · 5: 24 |
| Per chunk | 135 of 256 chunks have rails; max 71 (chunk 07_08, 10 of them hero), median 1 (10 among chunks with rails), mean 10.3; top five 07_08 71, 09_13 69, 14_11 65, 14_15 64, 03_14 63 |
| Visual | 284,872 triangles in 133 files; per chunk max 10,964, mean 1,113 over all chunks (2,142 over chunks with a file); 1–3 draw surfaces (mean 2.2) |
| Collision | 54,066 triangles; per chunk max 2,386, mean 211 (407 over chunks with a file) |
| Size | 23.5 MiB in 524 files: JSON 0.53 MiB, visual 21.2 MiB, collision 1.7 MiB, index 0.05 MiB |
| Time | 4–8 s wall for 256 chunks with 16 processes (21 s with one), of which 2.5–4 s is loading the inputs |

### Generation rules

All heights are the conformed grid `T` (bilinear). Nothing is generated inside a keep-out box. Every random
choice is `oranpark.hash01(feature id, …)`: the same inputs give byte-identical files, with 1 or 16 processes.

**Stairs** (`highway=steps`). The way is sampled every 2 m; the higher end is the top. Vertices are kept where
the way bends or where the ground leaves the straight line between kept vertices by more than 8 cm, so a
straight staircase on an even slope is one flight (2 points) and a bent or uneven one is one rail with a vertex
per bend (`kinked`). Heights are measured, never invented: on flat ground the stairs are flat. Number of steps =
total fall / 0.18 m rounded up (at least one, going ≥ 0.26 m). Handrails: left and right, 6 cm inside the stair
edge, plus a centre rail when the stair is ≥ 2.4 m wide (`width` tag, default 2.0 m); the spline is the **top of
the tube**, 0.90 m above the nosing line (= ground line + one riser), ordered top → bottom. Left / right are
seen walking down. Skipped: `indoor=yes`, `conveying=*`, `level=*`, tunnels, stairs whose midpoint is inside a
building footprint. The stair body (treads, risers, cheek walls down to `T − 0.2`, material waxed concrete, 2 cm
above the ground) and a collision ramp along the nosing line are written to the chunk that holds the stair's
midpoint; the rails are clipped per chunk.

Before this stage the chunk build had no stair geometry: `oranpark_roads.build_road_meshes` draws a
`highway=steps` way like any sealed path, as a flat ribbon of the path width (2.0 m, `mat_footpath_concrete` or
asphalt, collision surface PumpTarmac) at terrain height, and the lane graph marks its edges kind 3 (steps).
That ribbon is still there, under the new treads.

**W-beam guardrails.** Spline = the top edge, 0.72 m above the road surface, at carriageway half-width
(`sf.lane_layout` width, as the road mesh uses) + 0.6 m from the centre-line; stored so that **the traffic is on
the right of the point order**. Road surface = `T` at the centre-line; on bridges the straight line between the
ends of each chunk piece (what the bridge deck mesh does), but never below `T`. Sources: `barrier=guard_rail`
ways (the mapped line is the rail, facing the nearest road); both edges of every road `bridge=*` way ≥ 6 m;
the outside edge of arterial bends (heading change over a 32 m window gives the radius; runs with radius < 250 m
and length ≥ 20 m; roundabouts, bridges and tunnels excluded). A rail is cut where a sample is inside another
way (its half-width + 0.3 m: junction mouths, driveways, crossing paths, the road under a bridge), within 0.5 m
of a building or in a keep-out box. Straight rails are simplified to 3 cm (two points when the road is straight
and evenly graded); rails that turn ≥ 15° keep a point every ≤ 2 m.

**Ledges and benches.** In every `leisure=park`, `amenity=school` and pedestrian-area polygon, candidates are
walked along each footway / path / cycleway / pedestrian way inside the polygon (and along the inside of a
plaza's outline) every 35 m ± 30 %: a bench (40 %) or a ledge of 4–12 m in 0.5 m steps, parallel to the path,
its grind edge 1.2–2.0 m off the path edge on a hashed side (the other side is tried next), at most 12 per area.
The path must be straight over the item (0.3 m). Ledge: 0.45–0.60 m high, 0.5 m wide, top edge a straight line
between `T + h` at both ends, body down to `T − 0.2`. Bench: steel, seat-edge tube 1.8 m long with its top
0.45 m above the ground, level. `amenity=bench` nodes become benches at the mapped spot, turned parallel to the
nearest path or minor road within 6 m and pushed out to 1.2 m from its edge. A candidate is dropped when its
body: leaves the area polygon; comes within 1 m of a lane centre-line of `road_graph.json` (any lane kind),
within 1 m of a building footprint (OSM + supplement), inside a road corridor (carriageway half-width + 1.5 m,
or + kerb, verge, footpath and 0.3 m where the road has a tagged sidewalk), within 1 m of a driveway
(`highway=service` + `service=driveway`), within 0.3 m of another path, on water (OSM water polygons or a water
cell of the surface raster), on a pitch, playground, pool, track, golf course, car park or wetland, in a
keep-out box, within 3 m of a chunk border (so it is never clipped) or of another item; or when the ground falls
more than 8 % along it, varies more than 0.35 m under it, or leaves the top edge's line by more than 5 cm.

**Difficulty tier.**

| Rail | Kind | Tier |
|---|---|---|
| Ledge, bench | `ledge`, `flat` | 1 |
| W-beam turning < 15° | `guardrail` | 2 |
| W-beam turning ≥ 15° (net, or 30° summed) | `curved` | 3 |
| Stair rail, one flight, drop < 0.3 m | `flat` | 2 |
| Stair rail, one flight, drop ≥ 0.3 m | `down` | 3, +1 steeper than 25°, +1 longer than 12 m |
| Stair rail with a vertex | `kinked` | 3 when the whole rail drops < 0.3 m, otherwise 4; +1 steeper than 25°, +1 longer than 12 m (only when it drops ≥ 0.3 m); at most 5 |

Kind and tier are computed per piece, after clipping.

### Output: `map_data/chunks/rails/`

**`chunk_XX_YY_rails.json`**, one per chunk, also when empty (`"rails":[]` = built, no rails; no file = not
built). Compact JSON, no whitespace:

```json
{"schema":1,"chunk":[8,8],"rails":[
 {"rail_id":"o_st_1344037551_l","material_type":"stainless","difficulty_tier":3,"kind":"kinked",
  "curve_points":[[874.19,80.3,214.72],[868.49,80.27,207.72],[870.51,80.23,198.78]]},
 {"rail_id":"hero_pump_plaza_r01","material_type":"stainless","difficulty_tier":2,"kind":"flat",
  "curve_points":[[40.0,100.6,95.0],[52.0,100.6,95.0]],"spot_id":"pump_plaza"}]}
```

| Field | |
|---|---|
| `rail_id` | Unique over the map, `[a-z0-9_]`, ≤ 40 characters |
| `material_type` | `stainless` (handrail tubes, benches), `painted_steel` (W-beam), `waxed_concrete` (ledges) |
| `kind` | `flat`, `down`, `kinked`, `curved`, `ledge`, `guardrail` |
| `difficulty_tier` | 1 … 5 |
| `curve_points` | ≥ 2 points `[x, y, z]`, **global** game metres, 2 decimals; `y` is the top of the grindable edge. Linear between points: straight rails have 2 points, kinks are vertices, curves are sampled to ≤ 3 cm chord error and ≤ 2 m spacing |
| `spot_id` | Optional, hero rails only |

Conventions: stair rails run top → bottom. For `kind: "ledge"` the solid body is on the **left** of the point
order seen from above (left of `a → b` = `(dz, −dx)`): the spline is the top edge on the free side. Benches
(`kind: "flat"`, id `…_bn_…`) follow the same rule: the seat is on the left. W-beams have the traffic on the
right. Generated rails are clipped at chunk borders (end points exactly on the border, ids get `_1`, `_2`, …) and
belong to one chunk; no point is more than 0.01 m outside it. Hero rails are copied whole into the chunk that
contains the midpoint (by arc length) of their polyline and may reach into a neighbour. Rails are sorted by id,
hero rails last.

**`chunk_XX_YY_rails.glb`**, only when the chunk has generated geometry. Written by `glb_writer.py`; positions
are chunk-local (x and z relative to the chunk's north-west corner, absolute heights), no node transform. One
node `rails`, one mesh, at most three primitives:

| glTF material | Contents |
|---|---|
| `mat_rail_stainless` | Handrail tubes (radius 0.03 m, 8 sides, end caps) and their 4 cm posts every ≤ 1.5 m; benches (tube, 4 cm seat slab, two leg frames) |
| `mat_rail_painted_steel` | W-beam: 7-point corrugated section 0.31 m tall and 0.08 m deep (3 cm top lip centred on the spline), no end caps; 10 × 8 cm posts every ≤ 2 m behind it |
| `mat_rail_waxed_concrete` | Ledges (box from `T − 0.2` to the top), stair treads, risers and cheek walls |

Attributes: `POSITION`, `NORMAL`, `TEXCOORD_0` (`u` = metres along the rail / 2; `v` = across: fraction of the
section for tubes and beams, metres / 2 on ledges and stairs), `COLOR_0` RGBA u8 = `(R, 255, 0, 255)` with
**R = grind wear mask**: 255 on the top line of a tube, falling to 0 at the next vertices ±45° round (so the
interpolated mask is above one half over the top ±22°); 255 on the top lip of a W-beam with a 2.5 cm fade below
its front edge; 255 on an 8 cm strip of a ledge's top face along the grind edge (fading out over a further
2.5 cm) and on the top 4 cm of its free face (same fade); 0 elsewhere, stairs included. Triangles are
counter-clockwise; tubes are smooth-shaded, everything else flat. Posts reach the ground (handrails `T − 0.05`,
W-beams `T − 0.1`, at most 1.6 m below the deck on bridges).

**`col/chunk_XX_YY_rails_col.glb`**, only when the chunk has collision; `col/` holds a `.gdignore`, the files are
read as bytes by `game/world/glb_geometry.gd`. One node `rails_col`, one primitive: float32 `POSITION` and
uint16 / uint32 indices, triangle list, no normals, no material, chunk-local, counter-clockwise outward. Contents:
ledges as boxes (5 faces); benches as a block from the ground to 5 mm under the rail top; stairs as a ramp of the
stair width (level over the first tread, then the nosing line, with a 0.3 m toe at the bottom) with side walls;
W-beams as a slab 0.08 m thick from the ground to the spline height. Handrail tubes and posts have no collision.

**`index.json`**:

```
{"schema": 1, "generated_by": "...", "map": "oran_park", "config": {the rails settings used},
 "totals": {"rails", "length_m", "by_kind", "by_material", "by_source" {osm, procedural, hero}, "by_generator",
            "by_tier", "tris", "col_tris", "json_bytes", "glb_bytes", "col_bytes", "stairs", "chunks", "chunks_with_rails"},
 "osm_counts": {what OSM has in the square}, "generation": {built / skipped / rejected counters of the last full run},
 "chunks": {"08_08": {"rails": n, "tris": n, "col_tris": n, "json_bytes": n, "surfaces": n, "glb_bytes": n,
                      "col_bytes": n, "stairs": n, "key": "<input hash>"}},
 "spots": [{"spot_id", "rail_id", "chunk": [cx, cz], "length_m", "material_type", "kind", "difficulty_tier", "mid": [x, y, z]}]}
```

`rails` counts hero rails too; `tris`, `col_tris` and the byte counts cover generated geometry only. `spots` lists
the hero rails that carry a `spot_id`, sorted by spot and rail id; `mid` is the point at half the arc length.
The index holds no timings: it is as reproducible as the chunk files.

**Hero merge.** `game/world/hero_spots/hero_rails.json` = `{"schema": 1, "rails": [rail objects as above, global
coordinates, rail_id starting with "hero_"]}`. Each rail is validated (a bad one stops the run), copied unchanged
into its chunk's JSON and counted under source `hero`; no visual and no collision is written for it (the Godot
prefab draws it). Without the file the run is the same minus those rails.

### Hero sites: `tools/propose_oran_park_hero_sites.py`

Writes `game/world/hero_spots/hero_sites.json` (`{"schema": 1, "sites": [{id, zone, title, locality, origin [x, z],
yaw_deg, size [w, d], aabb [x0, z0, x1, z1], chunk, natural_y, relief_m, nearest_building_m, nearest_lane_m,
notes}]}`) and the same block under `hero_sites` in `tools/oran_park.json`. `yaw_deg` is a rotation about +Y as
`Basis(Vector3.UP, deg_to_rad(yaw))`: local +X (the width axis) points along `(cos yaw, −sin yaw)` in `(x, z)`.
`aabb` is the pad the game grades; `natural_y` is the mean and `relief_m` the range of `T` over it. A site is
accepted only when its AABB grown by 10 m holds no building footprint (OSM + supplement), no road / path / water
cell of the surface raster (ids 0, 3, 5, 9, 255), no lane polyline within 3 m, no driveway within 1 m, does not
touch a venue rectangle grown by 4 m or another site's grown pad. The search is a window sum over a blocked mask
on the 1.95 m surface grid, one pass per yaw; the winner is re-checked with exact geometry.

| Site | Origin x, z | Yaw | Size | Locality | Relief | Nearest building / lane | Where |
|---|---|---:|---|---|---:|---|---|
| `pump_plaza` (zone 1) | 48.83, 100.59 | 0° | 44 × 30 | Oran Park | 0.26 m | 38.0 / 24.7 m | 51 m north of the pump-track origin, 16.9 m from its rectangle. Open ground in the data, not an OSM park: the nearest park polygons are Town Park (204 m) and Wayne Gardner Reserve (209 m); Dawson-Damer Park is 429 m away |
| `town_podium` (zone 2) | −15.62, 85.94 | 90° | 60 × 40 | Oran Park | 1.48 m | 32.2 / 18.2 m | 87 m from the origin, the closest free ground to the town centre; 83 m from the OSM retail polygon "Oran Park Podium", 91 m from the nearest mapped pedestrian area |
| `industrial_dock` (zone 3) | 1772.46, 4292.97 | 90° | 90 × 30 | Smeaton Grange | 1.22 m | 22.2 / 17.0 m | Whole rectangle inside one `landuse=industrial` polygon of the Smeaton Grange estate, 320 m from (1483, 4430) |
| `overpass_flow` (zone 4) | 208.3, 4625.68 | 83.4° | 80 × 24 | Narellan | 2.92 m | 66.4 / 19.1 m | Beside the approach of the Camden Bypass bridge (highway=primary, way 159148146, centre (180, 4540)), long axis parallel to the road, 23 m from the carriageway edge, 32 m from the bridge way |
| `race_pits` (zone 5) | 837.89, −4498.05 | 90° | 70 × 20 | Rossmore | 0.12 m | 93.7 / 236.3 m | 15.9 m east of the race-circuit rectangle, parallel to its edge |
| `mx_deck` (zone 5) | −3925.78, 613.28 | 0° | 60 × 20 | Cobbitty | 0.17 m | 446.7 / 469.0 m | 15.7 m north of the MX rectangle, parallel to its edge |

Localities: the place nodes of Smeaton Grange (1135, 3802), Gregory Hills (3052, 3049) and Narellan (−479, 4705)
are all inside the square, with 239 ha, 42 ha and 84 ha of `landuse=industrial` within 1.2 km of them. Smeaton
Grange was used: it is the largest estate and the one the brief pointed at. Arterial bridges: 56 `bridge=*` ways
on primary / trunk / secondary roads. Oran Park Drive has none; The Northern Road has two 27 m ways at
(−1584, −7248), 7.4 km north of the town centre, with no free ground beside them. The ground directly beside a
bridge is what the bridge spans (a creek, another road), and the pad is an axis-aligned box, so the tool looks
along the approaches (same road, within 200 m of the bridge way) for a rectangle 6–25 m from the carriageway
edge. The Dick Johnson Drive bridge, 0.6 km from the town centre, has no rectangle that passes (4,240 candidates
tried); the best-scoring site (distance to the origin, distance to the bridge, relief) is on the Camden Bypass.

### Known gaps

- **Elevation is the 30 m fallback.** Stair drops are what that model says: 114 of 152 staircases are nearly
  flat and their rails come out as `flat`. Bridge edges follow the deck line of the road mesh, which today lies on
  the terrain (bridges are not carved, `docs/ORAN_PARK.md` §10.4): a bridge rail is at ground level across
  whatever the bridge spans and is cut where the road underneath passes. Re-run both tools after LiDAR.
- **Stairs keep the old ribbon.** The roads build still draws its flat path ribbon and PumpTarmac collider under
  every staircase; the treads sit 2 cm above it. Stair treads carry no wear mask and are not grind edges.
- **No `width` on any steps way**, so no centre rails; no `place=square` in the data.
- Arterial bends are found per OSM way: a bend that is split over several short ways can be missed or come out
  as several rails. Dual carriageways are separate ways, so the "outside" of the inner carriageway is the median.
- Path bridges (215 ways) get no railing. Mapped retaining walls (46) and walls (27) are not used as ledges.
- Ledges and benches follow mapped footpaths only; a park or school without one gets nothing. Parks mapped
  twice in OSM are handled by the 3 m spacing rule, first polygon wins.
- 91 of the 276 mapped benches are dropped: 53 by the clearance rules and 38 because mapped benches often stand in
  pairs closer than the 3 m item spacing.
- "Free" means free in the data: the building supplement has gaps, and the hero sites sit on land that may be
  built on in reality. `overpass_flow` has 2.9 m of relief over its pad.
- W-beams have no end caps or terminals, and posts stand on `T`, not on the kerb top.
- Nothing here was loaded in Godot by this pipeline; `--verify` checks files, not rendering.

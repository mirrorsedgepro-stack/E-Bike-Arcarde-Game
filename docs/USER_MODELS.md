# User-supplied 3D models

Six Sketchfab archives the project owner dropped into `3d models/` (git-ignored)
are turned into game-ready files by `scripts/models/`. **Neither the archives
nor anything made from them is in the repository.** A fresh clone runs with
placeholders (flat pad for Tokyo, box bike, box cars) and
`game/tests/models_logic_test.gd` passes in both states.

## Licence and trademarks — read before sharing a build

* **None of the archives contains licence terms.** The glTF `asset` blocks only
  name the exporter; there is no readme, author or licence file. Each model's
  Sketchfab page states its licence (CC-BY, CC-BY-NC, Standard, Editorial …).
  The owner must look up and record the licence and author of all six before
  any build that contains them is given to anyone else, and add the credit
  lines to `docs/ATTRIBUTION.md`. Until then: private local use only.
* The three cars are models of real Hyundai vehicles and carry the maker's
  badges and model lettering (visible in the baked texture). That is fine for
  a private local build; for anything distributed run the cars stage with
  `--debadge` (drops nodes named like logo / badge / emblem / lettering before
  processing) and check the previews, since `game/assets/models/README.md`
  asks for no real brand logos. `--debadge` is not the default and has not
  been visually verified on these three models.
* The moto-e carries fictional race livery ("1MW", "26", "NEOTAYER"); the
  Tokyo scene's shop signs are generic words. The ronny scan shows a real
  bike with its maker's seat logo.

## Inventory

| Archive | Contents | Size as supplied | Notes |
|---|---|---|---|
| `tokyo-scene-gameready.zip` | 1 glb (THREE.GLTFExporter), 30 images 1024² | 809,040 tris, 1,611 meshes, 296 top-level groups, 41 materials | 175 × 135 m street scene; procedural, cleanly grouped; roads about half real width (1.5 m lanes); arrows painted for right-hand traffic |
| `hyundai-elantra-n-2026.zip` | 1 glb (babylon.js / 3ds Max) | 921,507 tris, 479 meshes, 51 materials | full interior, 4 door animations, flat-colour PBR, clearcoat paint; metres, front = +Z |
| `hyundai-santa-fe-2026.zip` | 1 glb | 985,942 tris, 93 materials | as above |
| `hyundai-santa-cruz-2024.zip` | 1 glb | 1,001,424 tris, 81 materials | as above (pickup) |
| `ronny.zip` | OBJ + 4096² diffuse and normal JPG | 539,695 tris, ONE fused mesh | RealityCapture photogrammetry scan of a light e-moto standing on leaf litter: no scale, arbitrary orientation, on its side stand, bars turned 19° |
| `bike-moto-e-randomrepresent.zip` | OBJ (no .mtl) + 19 PBR textures up to 4266² | 241,151 tris, 4 objects (bodywork, electrics, chassis, both wheels) | hub-centre-steered concept moto, arbitrary units (8.3 long); maps named Base_Color / Metal / Normal / "Roughnees" / Specular / Emision |

Full machine-readable inventory: `assets_cache/processed/inventory/inventory.json`.

## From scratch

```sh
scripts/models/process_user_models.sh --previews      # ~4 min: extract, inventory, tokyo, bikes, cars
scripts/models/install_user_models.sh --dry-run       # shows what would be copied and the sizes
scripts/models/install_user_models.sh                 # copies into game/assets/models/ (git-ignored)
godot --headless --path game --import                 # once, ~20 s
godot --path game res://maps/map_launcher.tscn -- --map=tokyo
```

Other maps: `--map=tokyo_centre` (original tile only), `--map=testbed`.
Stages can be run alone (`process_user_models.sh tokyo --extent-m 1500 --seed 3`,
`... cars --debadge`), and the installer takes `tokyo`, `bikes`, `cars` and
`--dest <project>`; it is idempotent (size + mtime) and never deletes.

Safety: archives are unpacked by `extract_user_models.py`, which refuses
absolute paths, `..`, links and oversized entries, into
`assets_cache/user_models/<archive>/`; every Python reader runs with `-I`;
nothing inside an archive is executed.

## Tokyo

### What the pipeline makes (`assets_cache/processed/maps/tokyo/`)

| File | What |
|---|---|
| `tokyo_visual.glb` | original scene merged per material into 3×3 chunks + ground (centre-only mode) |
| `tokyo_parts.glb` | the kit: 99 buildings (each ONE mesh, origin at footprint centre on the ground, signs/roof plant attached), 4 trees, road modules, centre tile pieces |
| `tokyo_collision.glb` | centre tile ground, one mesh per surface id |
| `tokyo_ext_collision.glb` | extension road markings / crossings per surface id |
| `tokyo_map.json` | bounds, corridors, surface table, building boxes, spawns, lane lines of the centre tile |
| `tokyo_parts.json` | per-building footprint, height, triangle count, mean colour |
| `tokyo_layout.json` | the generated city: grid lines, module placements, blocks, building instances, trees, boxes |
| `tokyo_road_hints.json` | road centre-lines for traffic / pedestrians (below) |

The 27 flat-colour materials are folded into one 64×64 palette texture, so a
building is usually 1–3 draw calls. Stray scan debris 4 m below the street
(`lod4_room0_chunk…`) is removed. Tree canopies are decimated to 30 %.

### World scale

The scene's lanes are 1.5 m wide and a storey about 1.6 m: it is modelled at
roughly half size. `world_scale` defaults to **2.0** (lanes 3.0–3.2 m, the
boulevard 25.8 m kerb to kerb, the tile 350 × 270 m). It is one number
(`--world-scale` at layout time, `TokyoMap.world_scale` at run time); with 1.0
the bike looks like a car on a footpath.

### Collision and surfaces

Ground is trimesh, split by `surface` meta (ids as in the native core):
0 DryAsphalt (roadway), 2 PaintMetal (lane paint, zebra crossings, tactile
paving, drain grates), 3 PumpTarmac (pavers, tiles, concrete footpaths — the
closest existing id; a "paving" id would be better), 8 Grass (hedges, tree
pits). Relief under 5 cm is squashed to a quarter so paint does not kick the
wheels; kerbs stay 8.5 cm (×scale). Buildings, piers, poles and trees are
boxes. The extension uses one big asphalt box, a box per block footpath, boxes
per building and a wall round the map.

### How the extension works

`tokyo_layout.py` keeps the original scene untouched as the centre tile and
grows a grid round it:

* The two through roads (boulevard along X, avenue along Z) continue to the
  edge of the map with their own cross-sections; a clean straight slice of
  each (`mod_ew_e`, `mod_ns_n`) is the tileable module, and the original
  crossing's four arms + core are the intersection module.
* Parallel roads repeat at the pitch of the original tile (the distance from
  the crossing to the tile edge), so the first new road each side runs along
  the old tile's edge and hides the seam; blocks come out about 220 × 150 m.
  Modules are stretched 5–23 % along their length to fit whole numbers into a
  segment.
* Each block gets a perimeter ring of buildings from a shuffled deck of the 99
  originals: turned in 90° steps to face the street, never mirrored (signage),
  never the same building twice in a row, footprints kept inside the lot with
  a 2.6–3.5 m footpath setback, overlap-tested, base on the footpath. Block
  interiors are paved courtyards (paving material varies per block).
* Deterministic: same `--seed`, same city. `--extent-m` is the target side
  length; the grid rounds up to whole blocks (1000 → 1113 × 1209 m).

Rendering: every building mesh is loaded once and shared by its instances;
each instance has `visibility_range_end = 380 m`, with one MultiMesh of plain
coloured boxes standing in behind; trees and road modules are MultiMeshes.

| 1920×1080, Radeon 680M, vsync off, riding | centre tile only | extended (seed 7, 1000 m) |
|---|---|---|
| playable area | 350 × 270 m | 1113 × 1209 m, 18.5 road-km, 44 blocks |
| building instances / unique meshes | 99 / 99 | 960 / 123 (incl. props) |
| triangles if nothing were culled | 0.59 M | 4.05 M in extension buildings |
| draw calls in view (max while riding) | 224 | 639 |
| primitives in view (max) | 1.30 M | 1.23 M |
| frame time avg / p95 | 5.3 / 6.4 ms (189 fps) | 4.8–5.2 / 6.0 ms (192–210 fps) |
| scene build time | 1.1 s | 1.8–2.6 s |
| collision | 11,882 tris + 883 boxes | 44,456 tris + 2,342 boxes |

Honest assessment of the look: at street level the extension reads as a
plausible, slightly sparse business district; repetition is not obvious
because 97 different buildings are in the deck, but all new streets use the
same two road slices, so every block edge has the same lane pattern, and the
courtyards are empty paving. Seams: the old tile's edge shows as a change of
footpath paving where the first new road meets it, and new intersections reuse
the one original crossing (same zebra layout everywhere). The elevated railway
and the narrow side street of the original are not continued — the viaduct
simply ends at the tile edge. Asphalt texture is visibly coarse at ×2.

### Road hints (`tokyo_road_hints.json`)

No traffic hints schema existed when this was written (`docs/TRAFFIC.md`,
`game/ai/road_graph_hints.gd` absent), so this is a plain polyline format, in
world metres:

```json
{"left_hand_traffic": true, "world_scale": 2.0,
 "roads": [{"id": "ew_0", "kind": "boulevard", "lanes_each_way": 4, "lane_width": 3.22,
            "carriageway_width": 25.77, "footpath_width": 5.2,
            "points": [[-510.2, 0, -597.4], [587.1, 0, -597.4]], "confidence": "exact (generated); lane split is nominal"}],
 "intersections": [{"id": "ix_0_0", "position": [-510.2, 0, -597.4], "original": false}]}
```

17 roads (kinds `boulevard`, `avenue`, `side_street`), 63 intersections, all straight. Extension roads are exact by
construction; inside the centre tile the centre-lines are measured from the
kerbs (good to about 0.3 m) and lane counts are nominal. Japan drives on the
left and the file says so, **but the arrows painted in the original scene are
laid out for right-hand traffic** — traffic should follow the file, and the
arrows will look wrong until someone decides whether to flip or remove them.

## Bikes

Output per bike (`assets_cache/processed/bikes/<id>/`): `<id>.glb` with pivot
nodes `Frame`, `Fork`, (`ForkLower`,) `FrontWheel`, `RearWheel`, `Swingarm`,
each holding `<Part>_LOD0/1/2`; `<id>.json` with measured geometry, axles,
steering axis, swingarm pivot, rider mounts (grips, pegs, seat, tail), spec
override and material flags. Model frame: −Z forward, y = 0 ground, origin
midway between the axles. Per-bike settings live in `scripts/models/bikes/*.json`.

| | ronny | moto_e |
|---|---|---|
| source | 539,695 tris, 1 mesh, 4096² | 241,151 tris, 4 objects, up to 4266² |
| LOD0 / 1 / 2 | 24,996 / 7,998 / 2,000 | 24,897 / 7,965 / 3,450 |
| textures | 2048² albedo (scan colour only) | 2048² albedo+ORM+normal (bodywork, electrics), 1024² (chassis, wheels), emission |
| file | 2.0 MB | 19.7 MB |
| scale source | **assumed** wheelbase 1.26 m | **assumed** wheelbase 1.60 m |
| measured | wheel radius 0.32 / 0.33 m, seat 0.86 m, 1.91 m long | wheel radius 0.295 m, seat 0.24 m (feet-forward), 2.36 m long |
| tintable | no (baked photo texture) | bodywork yes (multiplies the livery) |

**ronny** (`bl_bike_scan.py`) is a scan, and it shows: surfaces are lumpy,
spokes and most thin parts are missing (the wheels are open tyre rings), the
underside is ragged where the ground and side stand were cut away, and the
part boundaries (fork / frame / swingarm) are cut by position, so they are
jagged and open. The script finds the ground plane and both wheels
automatically, straightens the 12° lean and the 19° steering, and scales from
an assumed wheelbase — if the real bike's wheelbase is known, put it in
`bikes/ronny.json`. Head angle and fork offset are taken from the config, not
measured. Good enough to ride and look at from a chase camera; a proper hero
bike needs a retopologised model.

**moto_e** (`bl_bike_parts.py`) is a clean authored model and survives well at
25k. It has hub-centre steering, so "Fork" is the front upright assembly and
the head angle is nominal. The rider sits in a well only 0.24 m above the
ground with feet forward: the measured seat and the guessed peg / grip
positions are unlikely to suit the current rider rig without hand-tuning the
mounts. LOD2 is rough (only seen beyond 60 m). "Specular" maps are dropped
(no slot in glTF metal-rough); "Roughnees" maps go to ORM green, metal to
blue, AO is white.

Game side: `game/vehicles/model_bike_visual.gd` (`ModelBikeVisual`) — add as a
child of the bike with `model_id`; with `override_spec = true` it writes the
measured wheelbase, wheel radii, head angle and fork offset into the bike spec
and rebuilds, after which the model's axles sit on the physics wheels (tested
to 1 cm). It hides the placeholder parts (not its Rider) and offers
`get_rider_mounts()`.

Roster entries (**applied**: `BikeData.MODEL_BIKES` in `game/data/bikes.gd`;
they exist in the garage only while the model is installed, see "Roster" and
"Bike visuals" in `game/garage/README.md`). Names are fictional.

| model | roster id / name | tier / base preset | geometry override (measured on the model) | price | rider level |
|---|---|---|---|---|---|
| ronny | `wombat_rx7` "Wombat RX7" | Tier 2, `LightEmoto6kW` | wheelbase 1.2475, front/rear radius 0.3219 / 0.3338 (head 64°, offset 0.04 are the preset's) | 9,800 | 6 |
| moto_e | `nullarbor_gt22` "Nullarbor GT22" | Tier 3, `Emoto20kW` | wheelbase 1.60, radii 0.2953 / 0.2952, head 62°, offset 0.03, com_height 0.56, 120 mm travel, slick tyres | 28,000 | 15 |

The prices sit inside their tiers (the earlier suggestions of 4,500 / 18,000
undercut the tier's cheapest bike). The scale of both is still the **assumed**
wheelbase from `scripts/models/bikes/*.json`; if a real wheelbase is supplied,
re-run the pipeline and copy the new measurements into the row's overrides
(`bike_visuals_test.gd` fails when the row and the model disagree by 2 mm).

Rider mounts: the measured ones from the json, with hand-tuned replacements
in the row's `mounts` (model frame). ronny: pegs moved out to x = ±0.15 (the
measured ±0.087 put the boots inside the frame). moto_e: seat moved back into
the bucket (z 0.30, y 0.27) and the feet forward and out (±0.21, 0.22, −0.28);
it is a feet-forward machine, so the rider sits low with the legs ahead, and
at the assumed scale a 1.78 m rider is large for it (helmet above the screen).

## Cars

`bl_car.py`: wheels are found by node name and replaced by one small
procedural wheel on four nodes; all other geometry is thickened, voxel-remeshed
into one watertight hull, stripped of faces that cannot be seen from outside,
decimated and unwrapped; every texel then takes colour / roughness / metal from
the nearest source surface. No interior, no transparency (glass is dark
gloss), doors do not open.

| | sedan_n (Elantra N) | suv_fe (Santa Fe) | ute_cruz (Santa Cruz) |
|---|---|---|---|
| source tris | 921,507 | 985,942 | 1,001,422 |
| LOD0 / 1 / 2 (incl. wheels at LOD0/1) | 5,000 / 1,499 / 299 | 5,000 / 1,499 / 300 | 4,999 / 1,499 / 300 |
| size L × W(mirrors) × H | 4.71 × 2.09 × 1.44 | 4.82 × 2.39 × 1.78 | 5.05 × 2.12 × 1.79 |
| wheelbase / track / wheel radius | 2.73 / 1.56 / 0.33 | 2.81 / 1.77 / 0.38 | 3.04 / 1.67 / 0.38 |
| file (1024² albedo + ORM, paint mask) | 0.39 MB | 0.33 MB | 0.38 MB |
| light faces tagged head / tail | 2 / 86 | 16 / 30 | 0 / 2 |

Nodes: `Body` (`Body_LOD0/1/2`), `Wheel_FL/FR/RL/RR` (origin on the axle, spin
about X). Materials: `CarBody`, `LightHead`, `LightTail` (same textures; the
game turns their emission on), `WheelTyre`, `WheelRim`. `<id>.json` has
dimensions, wheel positions, LOD distances and a two-box collision proxy;
`<id>_paintmask.png` marks the body paint so `TrafficCarVisual.paint` can
recolour a car (one cached texture per model and colour).

Quality: silhouettes and colour blocking are good for traffic at 10 m and
beyond; up close panels are soft, shut lines are gone, and wheels are plain
discs. Light tagging is by source material name and is weak — the ute has no
head-light faces tagged and the sedan nearly none, so those cars only show
tail lights. Badges and model lettering are still in the texture unless
`--debadge` is used.

Game side: `game/vehicles/traffic_models.gd` (`TrafficModels`: ids, sizes,
paints, weighted `pick`) and `game/vehicles/traffic_car_visual.gd`
(`TrafficCarVisual`: `model_id`, `paint`, `set_wheel_state(spin, steer)`,
`set_lights(head, brake, indicator)`, `get_collision_boxes()`); a box car of
the same size is drawn when the model is not installed.

## Tests and pictures

```sh
godot --headless --path game --fixed-fps 120 -s res://tests/models_logic_test.gd
scripts/models/make_scratch_project.sh /tmp/modelproj        # copy of game/ for trying installs
scripts/models/install_user_models.sh --dest /tmp/modelproj && godot --headless --path /tmp/modelproj --import
GAME_DIR=/tmp/modelproj scripts/models/shots.sh tokyo /tmp/shots --bike=ronny
```

The test checks the map registry, that every Tokyo collider has a surface id,
that a ray from the spawn hits asphalt at y = 0, a 10 s ride without falling
through or crashing, reset, bike axle alignment / steering / wheel spin /
triangle budgets, and car budgets / wheel nodes — or, without the files, that
each of those falls back cleanly.

# Venues: pump track, race circuit, MX track

Three riding venues built entirely in code (`game/venues/`): no assets, no
imports, deterministic geometry. Each is a `VenueBuilder` that adds one
`Node3D` of visuals + colliders under a parent at a transform and returns a
`VenueInfo` (bounds, spawns, timing gates, layouts, spectator zones, marshal
posts, features). `VenueScene` wraps one venue as a playable `MapSession`.

```
godot --path game res://venues/pump_track_scene.tscn
godot --path game res://venues/race_circuit_scene.tscn
godot --path game res://venues/mx_track_scene.tscn
```

Extra keys in a venue scene: **L** next layout (race: full / supermoto, pump:
loop / transfer), **O** next spawn point (both remappable in Controls);
everything else as in the city maps (garage, reset, next bike, Esc pause
menu, **P** drone camera). See docs/SHELL.md.

All numbers below were measured on the mini PC (Radeon 680M) with
`game/tests/venue_build_test.gd`, `venue_ride_test` and `venue_shots`.

| | Pump track | Ironbark Park Circuit | Red Gum MX |
|---|---|---|---|
| id | `pump_track` | `race_circuit` | `mx_track` |
| layouts | `main` 156.3 m loop, `transfer` 63.2 m (open) | `main` 1719.8 m, `supermoto` 1624.6 m | `main` 1240.7 m |
| direction | clockwise | anticlockwise | anticlockwise |
| width | 2.4 m + berm walls | 10 m + kerbs | 7 m (9.2 m at bypass lanes) |
| bounds (x, y, z) | 76 x 8 x 40 m | 790 x 22 x 540 m | 357 x 24 x 312 m |
| track elevation | flat lawn | 0 to +10.8 m | +0.6 to +10.2 m |
| station (collision segment) | 0.25 m | 1.0 m (dirt link 0.5 m) | 0.5 m |
| build time | 0.14-0.18 s | 1.35 s | 0.47-0.53 s |
| visual triangles | 35 142 | 112 748 | 93 636 |
| collision triangles | 33 746 | 85 894 | 87 852 |
| trimesh colliders (+ prop body) | 30 (+1) | 71 (+1) | 41 (+1) |
| draw calls on track (whole scene) | ~90 | ~130 | ~100-110 |
| frame time 1920x1080, vsync off | 3.5 ms mean, 5.7 p95 | 3.8 ms mean, 6.1 p95 | 2.7-3.0 ms mean, 4.3-4.7 p95 |
| physics tick, headless (flat testbed: 0.37-0.42 ms) | 0.52-0.55 ms | 0.52-0.56 ms | 0.53-0.56 ms |
| recommended tiers | 1-2 | 2-4 | 2-4 |

The tick cost is the whole headless frame (Jolt + bike core + the scripted
rider + the lap timer) at one tick per frame; the same loop on the flat
testbed with a throttle-only script costs 0.37-0.42 ms (two runs each).

## Shared kit

| file | class | what it does |
|---|---|---|
| `track_path.gd` | `TrackPath` | Centre line from a polygon with corner radii, smoothed and resampled at a fixed station; position / tangent / right / curvature arrays, corner start-mid-end stations, `point(s, u)`, `frame(s, u)`, `nearest_xz()`, `window()`, `ascii()` sketch. `u` = lateral offset, + = right. |
| `track_profile.gd` | `TrackProfile` | Longitudinal height profiles: `rollers`, `pump_double`, `kicker` (lip angle + radius), `tabletop`, `double_jump`, `triple`, `step_up`, `step_down`, `from_points`. Each jump carries `marks` (lip, clear, land_end) and a ballistic `jump` window (`v_min`, `v_max`, `air_s`, `apex_m`). |
| `track_builder.gd` | `TrackBuilder` (+ `Ribbon`) | Turns a path + per-station cross-section columns into a visual `ArrayMesh` (UVs, vertex colours, smooth normals) and `ConcavePolygonShape3D` colliders split per (chunk, surface), each `StaticBody3D` carrying the int `surface` meta, `backface_collision = false`. Ground grid, paint strips, chequer, props (tyre walls and hay bales with box colliders on one shared body; gantry, flag poles, fences, marshal posts visual only), spectator zones, labels. |
| `venue_builder.gd` | `VenueBuilder` | Base class: `build(parent, origin) -> VenueInfo`, `make_layout()`, `medals_from()`, `feature_row()`. |
| `venue_info.gd` | `VenueInfo`, `.Layout`, `.Gate` | The contract with the rest of the game (below). |
| `venue_timer.gd` | `VenueTimer` | Lap / sector timing, track limits, bests, medals, payout. |
| `venue_hud.gd` | `VenueHud` | Timing panel (top right) + lap / trap flash. |
| `venue_ai_rider.gd` | `VenueAiRider` | Scripted rider through `set_input()` only: tests, medal references, demo laps. |
| `venue_scene.gd` | `VenueScene` (extends `MapSession`) | Playable scene of one venue. |
| `venues.gd` | `Venues` | `create(id)`, `map_defs()`, `register_maps()`. |

Layering rule used everywhere two ribbons overlap: asphalt on top, dirt links
2 cm under the tarmac and 2 cm over its grass, runoff 3 cm under the tarmac
edge with a 5 % fall, ground grid sunk under every ribbon. The bike's ground
rays take the topmost surface.

Surface ids are the bike's (`EBikeBody3D.SURFACE_*`): 0 dry asphalt, 2 paint /
metal (kerbs, lines), 3 pump tarmac, 4 hardpack, 5 gravel, 6 mud, 7 sand,
8 grass.

### VenueInfo

```gdscript
var info := Venues.create(&"mx_track").build(world, Transform3D(Basis(Vector3.UP, 0.4), Vector3(900, 0, -300)))
info.bounds            # AABB in the parent's space
info.spawn_points      # Array[Transform3D], origin ON the ground, -Z = riding direction
info.layouts           # StringName -> Layout; info.layout() = default
info.timing_gates      # default layout's gates (Gate: transform, width, kind, name, s)
info.spectator_zones   # Array[PackedVector3Array] ground polygons behind fences
info.marshal_posts     # Array[Transform3D]
info.speed_zones       # [{name, limit_kmh, polygon}]   (race: pit lane 60 km/h)
info.surface_summary   # {"hardpack": 0.58, ...} share of collision triangles
info.recommended_tiers
info.features          # [{name, kind, s, s_lip, s_clear, s_land_end, length, height, v_min, v_max, ...}]
info.road_graph_patch  # {nodes, edges:[{points, width, surface, speed_limit, kind:"track", oneway}]}
info.stats             # tris, collision_tris, colliders, meshes, prop_instances, tris_by_surface, build_ms
```

`Layout`: `id`, `title`, `closed`, `length`, `gates` (gate 0 = start/finish,
then sector gates in riding order), `speed_trap`, `line` (surface points every
`line_step` m) + `half_width`, `spawn`, `medal_times` `{tier: [gold, silver,
bronze]}`, `purse` `[gold, silver, bronze]`, `ai` hints.

Keep the embedding transform level (yaw + translation): banking and jump
faces are built in the venue's own frame. A host map with flat ground at
y = 0 can drop a venue straight on it: each venue brings its own ground grid
(pump: lawn at y ~ -0.1; race / MX: terrain that fades to y = 0 at the edge
of the bounds).

### Timing

`VenueTimer` (add as a child, set `bike`, call `setup(info, layout_id)`):

* gate crossing is a segment test of the bike's last move against the gate
  plane in the gate's frame, time interpolated inside the tick;
* gates must be crossed in order; leaving the layout line by more than
  `half_width + limits_margin` for `limits_grace` s, or by `limits_hard` m at
  once, invalidates the lap (anti-shortcut);
* bests per venue + layout + tier in `SaveGame` section `"times"`, key
  `"<venue>/<layout>/t<tier>"` -> `{best_lap, best_sectors, medal, laps, trap_kmh}`;
* medals pay the purse difference the first time a better medal is reached
  and `repeat_share` (10 %) of the purse on repeats, through the stunt scorer
  (`add_unbanked_bonus(&"time_trial", cash)` then `bank_now()` unless banking
  is blocked) or straight into the `Wallet` when there is no scorer;
* signals: `lap_started`, `sector(index, time, delta_best)`,
  `lap_finished(time, medal, cash)`, `invalidated(reason)`,
  `speed_trap(kmh, best_kmh)`.

Medal targets are the scripted rider's lap per tier x 0.97 (gold), 1.08
(silver), 1.25 (bronze). The scripted rider corners at 0.42-0.56 g and brakes
early, so gold is a clean lap, not a hot one. Retune by editing the
`REF_LAPS` / `REF_MAIN` / `REF_SM` constants (regenerate with
`venue_ride_test -- --refs`).

| layout | T1 ref | T2 ref | T3 ref | T4 ref | purse G / S / B |
|---|---|---|---|---|---|
| pump main | 32.67 | 29.67 | 29.23 | 28.93 | 300 / 120 / 50 |
| race main | 143.2 | 103.5 | 89.1 | 84.0 | 2500 / 1000 / 400 |
| race supermoto | 148.9 | 111.7 | 98.5 | 93.6 | 2000 / 800 / 300 |
| MX main | 202.4 | 152.5 | 140.1 | 124.5 | 2200 / 900 / 350 |

## Pump track

```
      start/finish
      |  A-west rollers        junction      A-east rollers
   ,--|--^--^--^---------------.-----.--------^--^--^--------.
  (berm 4                       `-.   dirt transfer            ) berm 1
  (                                `--. gap     ,-- berm T --. )
  (                                ,--' roller  `------------' )
  (berm 3                       ,-'                            ) berm 2
   `-----^--^--^---------------'-----'----^^--^^--------------'
          B rollers                       rhythm doubles
```

* Main loop: 156.3 m of PumpTarmac, 2.4 m wide, clockwise, four 90 degree
  berms of 5.5 m radius paired into two 180s; berm wall 2.3 m of extra surface
  rising to 66 degrees.
* Straight A (z = -11.5, heading +x): 3 rollers 0.32 m / 4.6 m pitch, then
  3 rollers 0.36 m / 5.0 m pitch.
* Straight B (z = +11.5): two pump doubles (0.45 m, crests 2.6 m apart) as the
  rhythm section, then 3 rollers 0.45 m / 5.0 m.
* Transfer line: 63.2 m of Hardpack leaving straight A at x = -5, S-bend, a
  gap double (0.42 m), a 52 degree bermed 180, a 0.4 m roller, and back onto
  straight B. It is an open layout (no lap timing).
* Gates: start s = 1.0, sector 2 at 79.7 (exit of the first 180), sector 3 at
  125.7 (entry of the second 180).

Rideable lines: stay low in the berms. The bike's lean is world-relative and
capped near 0.7 g, so it rides the lower third of the wall at 5-6 m/s; the
steep top is scenery at these speeds.

**Changed for rideability:** the first version had 4 rollers of 0.40-0.45 m at
3.75-4.25 m pitch. At 5.5 m/s that asks for 1.4 g over the crests: the bike
left the ground on every roller and lost 1.4 m/s in four of them with no
throttle. The rollers are now lower and longer so the bike stays on the
ground at 5.5 m/s. The loop was also widened (straights 23 m apart instead of
18 m) so the transfer berm no longer overlaps straight A.

**Pump gain (honest):** tier 2, zero throttle, regen level 0, entering the
first rollers at 5.49 m/s.

| rider | speed after 25 m | coasts until 1.5 m/s |
|---|---|---|
| does nothing | 4.48 m/s | 61.4 m |
| crouch on up-slopes, stand on down-slopes | 4.59 m/s | 67.9 m |

So pumping is worth +0.11 m/s over six rollers and +11 % coasting distance: a
real but small effect, far from the self-sustaining lap a real pump track
gives. Other timings (crouch on crests, phase leads of 0.6-4 m) gave 0 to
+0.09 m/s. The limit is in the bike model, not the track: the crouch input
moves the rider 0.14 m through a soft 9 rad/s leg servo, and rolling losses
are about 0.2 m/s^2. With the default regen level 1 the bike stops in 14 m
with the throttle shut, so "no throttle" laps need regen 0. A lap without
throttle is not possible today; with throttle the loop flows on tiers 1-2
(32.7 s and 29.7 s scripted).

Tuning knobs (`pump_track.gd`): `roller_amp_a`, `roller_pitch_a_w`,
`roller_pitch_a_e`, `roller_amp_b`, `roller_pitch_b`, `double_sep`,
`double_pitch`, `double_amp`, constants `R_BERM`, `BERM_TOP_DEG`, `WALL_ARC`,
`Z_ROW`, `X_END`, `HALF_W`.

## Ironbark Park Circuit (race / supermoto)

An original club-circuit layout (short lap, one long straight, a fast first
corner, a climb to a crest, a tight infield).

```
                         T4 (crest, +10.8 m)
                 ,-----------------------.
       T5       /                         \  T3 cambered sweeper (6 deg), uphill
      ,--------'      dirt link            \
     /          (supermoto: tabletop)       \
    / T6    ,..............................  \
 ,-'       :                                  ) T2
( T7/T8                                       |
 `--T9----[pit lane]====S/F====>-----trap-----' T1
            grid          main straight 500 m
```

* Main: 1719.8 m, 10 m of DryAsphalt, nine corners (radii 22-90 m), banking
  1-2 degrees except the 6 degree cambered sweeper, 0.18 m PaintMetal edge
  lines, 1.1 m red/white PaintMetal apex and exit kerbs, 6 m grass runoff,
  12 m Gravel traps on the outside of six corners, tyre walls behind them.
* Elevation: flat main straight, climb of about 9 m through T2-T3 to the
  crest at T4 (+10.8 m), downhill infield, a second rise in the west.
* Start grid of 12 slots, chequered line, gantry; pit lane (6 m wide, 5 m
  separator, pit wall, pit building) on the infield side of the straight with
  a 60 km/h `speed_zones` polygon; spawn 2 is in the pit lane.
* Gates: start s = 0, sector 2 at 522.1, sector 3 at 1107.1; speed trap at
  s = 120 on the straight (scripted: 99.5 km/h on 20 kW, 130.1 km/h on 60 kW).
* Supermoto: 1624.6 m. Leaves the tarmac after the sweeper onto a 7 m wide
  Hardpack link (0.5 m stations) with a tabletop (0.8 m, 16 degree lip, 4 m
  table; clear from 8.6 m/s at the lip) and rejoins before the last section.
  Gates at 0, 542.8, 911.0. It is only 95 m shorter than the full lap: the
  link trades the crest and the downhill infield for dirt.
* Max vertical acceleration on the paved lap with wheels on the ground:
  8.5 m/s^2 (20 kW), 10.9 m/s^2 (60 kW) - no kerb or seam spikes.

Tuning knobs (`race_circuit.gd`): `MAIN_PTS`, `MAIN_RADII`, `MAIN_BANK`,
`MAIN_TRAP`, `LINK_PTS`, `LINK_RADII`, widths (`HALF_W`, `KERB_W`, `RUNOFF_W`,
`TRAP_W`, `PIT_W`), `terrain()`, `TRAP_S`, the tabletop line in
`_build_link()`.

## Red Gum MX

```
   downhill   ,-- T-L (big tabletop) ---.-- off-camber --.-- SAND --.
   kicker    /                           `-------------- plateau +10 m
      |     /                                                        |
      |    (                                                    step-up (ramp lane right)
   triple   `                                                        | uphill
      |       ,-- mud rut --- big double (roll lane right) - step-down -- mud rut
      |      (  U-right
      |       `--- T-M (scrub tabletop) ---- whoops x12 ------.
   mud rut                                                      ) first corner berm
      `=== start gate ====> T-S tabletop ---------------------'
```

1240.7 m of Hardpack, 7 m wide, anticlockwise over a hillside (plateau about 8 m
above the start). Sector gates at s = 2.0 (start), 285.0, 766.3.

| # | feature | s (lip) | size | notes |
|---|---|---|---|---|
| 1 | Start straight + Tabletop S | 83 | lip 0.9 m / 18 deg, 5 m table | scrub-friendly low lip |
| 2 | First-corner berm (U-left, r 16) | 150-200 | 2.7 m wall to 42 deg | |
| 3 | Whoops | 237-278 | 12 x 0.42 m at 3.4 m | |
| 4 | Tabletop M | 306 | lip 1.4 m / 20 deg, 9 m table, 12 deg landing | scrub-friendly |
| 5 | U-right with Mud rut | 380-430 | rut 0.34 m wide, 0.12 m deep, 1.5 m from the inside edge | |
| 6 | Big double | 481 | lip 2.0 m / 26 deg, 13 m gap, 14 deg landing | roll lane on the right 2.2 m (two 0.55 m rollers) |
| 7 | Step-down | 552 | 1.7 m drop, 14 deg landing | |
| 8 | Left with Mud rut, uphill leg | 600-650 | | |
| 9 | Step-up | 665 | lip 1.3 m / 28 deg onto a shelf 2.2 m up, 4.5 m gap | ramp lane on the right |
| 10 | Sand section | 776-816 | 40 m, full width | |
| 11 | Off-camber right | 820-850 | -6 deg, no berm, hay bales | |
| 12 | Tabletop L | 943 | lip 2.0 m / 24 deg, 12 m table | |
| 13 | Downhill kicker | 1030 | 0.9 m / 14 deg on the descent, long landing | |
| 14 | Triple | 1124 | 3 x 1.4 m / 22 deg at 8.5 m pitch | rolls as three singles |
| 15 | Last left with Mud rut | 1190-1230 | | |

Marshal posts stand at every corner and jump; fenced spectator strips are
outside the start straight, beside the big double and beside Tabletop L.

### Jump table

`window` is the ballistic lip-speed range that lands on the down-slope
(point mass from the lip; the measured flights agree within 0.5 m/s). Lip
speed is what matters: the bike loses 0.5-1.5 m/s climbing the face.

| feature | gap | window at the lip | air time | apex above lip |
|---|---|---|---|---|
| Supermoto tabletop (race) | 4 m | 8.6-9.8 m/s | 0.48 s | 0.29 m |
| Tabletop S | 5 m | 9.1-10.9 m/s | 0.58 s | 0.41 m |
| Tabletop M | 9 m | 11.7-13.8 m/s | 0.82 s | 0.82 m |
| Big double | 13 m | 12.5-14.5 m/s | 1.15 s | 1.54 m |
| Step-up | 4.5 m, +0.9 m | 9.2-13.5 m/s | 0.55 s | 0.96 m |
| Tabletop L | 12 m | 12.6-14.7 m/s | 1.04 s | 1.34 m |
| Triple, all three | 17 m | 15.5-16.6 m/s | 1.18 s | 1.72 m |
| Step-down | 1.7 m drop | up to 7.9 m/s to land on the slope | 0.38 s | - |

What each tier does with them (scripted rider; "cleared" rows are asserted by
`venue_ride_test`, the rest is what the rider was told to do):

| feature | T1 1 kW | T2 6 kW | T3 20 kW | T4 60 kW |
|---|---|---|---|---|
| Tabletop S | roll | jumps onto the table (3.5 m) | **cleared** 9.1 m/s, 5.5 m | **cleared** 9.5 m/s, 6.0 m |
| Whoops | 4.5 m/s | 6 m/s | 7 m/s | 7 m/s |
| Tabletop M | roll | roll | **cleared** 11.5 m/s, 12.0 m, 1.06 s | cleared 12.0 m/s, 14.0 m |
| Big double | roll lane | roll lane | **roll lane** (asserted: no flight) | jumped 11.9 m/s, 17.5 m, 1.50 s |
| Step-up | ramp lane | ramp lane | ramp lane | **cleared** 9.3 m/s, 6.5 m |
| Tabletop L | roll | roll | roll | **cleared** 13.2 m/s, 19.5 m, 1.52 s |
| Triple | roll | roll | roll | roll |
| scripted lap | 202.4 s | 152.5 s | 140.1 s | 124.5 s |

Not verified: 20 kW over the big double / Tabletop L / step-up (the run-ups
are long enough on paper: 50 m, 36 m, 18 m), anything doubling or tripling
the triple (needs 15.5 m/s with a 100 m downhill run-up), and landing
quality scoring - the worst landing impact the bike reported was 8.8 m/s on
Tabletop L (60 kW), under the 14 m/s wheel-impact crash limit.

**Changed for rideability:** Tabletop L moved from 14 m to 36 m after the
off-camber kink (the bike was still leaned at the lip and landed crooked);
the step-up moved from 10 m to 18 m after its corner and the roll lanes were
widened from 1.4 m to 2.2 m (the 60 kW bike was running wide into the blend
between jump and ramp); the step-up ramp was lengthened so the 1 kW and 6 kW
bikes can climb it; whoops went from 0.45 m at 3.2 m (peaky) to 0.42 m at
3.4 m (sine); the sand section starts 14 m after the corner exit so the bike
enters it upright.

Tuning knobs (`mx_track.gd`): `PTS`, `RADII`, `BERM`, `CAMBER`, `RUT` per
corner, the `_add(...)` feature lines in `_build()` (profile + distance after
a corner + lane mask + bypass profile), `sand_s0/s1`, `terrain()`,
`RUT_HALF`, `RUT_DEPTH`, `AI_HINTS` (scripted take-off speed per tier and
lateral line).

## Tests and tools

```
godot --headless --path game -s res://tests/venue_build_test.gd
godot --headless --path game --fixed-fps 120 res://tests/venue_ride_test.tscn        # ~2 min
godot --headless --path game --fixed-fps 120 res://tests/venue_ride_test.tscn -- --refs
godot --headless --path game --fixed-fps 120 res://tests/venue_dev.tscn -- --venue=mx_track --ride --tier=4 --laps=2 --trace --every=60 --from=640 --to=700
godot --path game --resolution 1920x1080 res://tests/venue_shots.tscn -- --venue=mx_track --out=/tmp/shots
```

* `venue_build_test` (22 checks): budgets, `surface` meta on every collider,
  one-sided trimeshes, zero degenerate triangles, colliders inside the bounds,
  gates in order and facing along the track, spawn behind the line, surfaces
  present, two builds hash identical, embedding at a transform, the map
  registry hook.
* `venue_ride_test`: the scripted rider laps pump (T1, T2, transfer line),
  race main (T3, T4), supermoto (T3) and MX (T3, T4), each twice. Asserts: no
  crash, valid lap with sectors 1-2-3 in order summing to the lap, stays
  inside the track width, never closer than 0.2 m to the ground under the
  body, only the designed surfaces under the wheels, paved vertical
  acceleration under 2.5 g, the listed jumps cleared lip-to-landing, the big
  double rolled, **both passes identical to 1e-6 s**, pump gain not negative,
  records persist through a `SaveGame` reload (`user://test_venues.json`,
  removed afterwards).
* `venue_dev` is a probe, not a test: ASCII sketch (`--ascii`), feature list,
  ride traces (`--trace --from= --to=`), pump experiments (`--pump=slope`),
  step response (`--step=16`).
* `venue_shots` saves an overview and four chase-camera frames and prints the
  frame-time statistics (run it under a private
  `kwin_wayland --virtual --socket <name>` as `scripts/record_demo.sh` does).

## Map registry hook

`VenueScene` extends `MapSession`, so a venue is a map like any other. One
line at the end of `MapRegistry._ensure()` in `game/maps/map_registry.gd`:

```gdscript
	Venues.register_maps()      # pump_track, race_circuit, mx_track
```

then `godot --path game res://maps/map_launcher.tscn -- --map=mx_track`.
(`venue_build_test` calls `Venues.register_maps()` itself and checks that the
three `MapDef`s instantiate a `VenueScene`.) To pick a layout from a menu set
`scene_properties = {"venue_id": &"race_circuit", "layout_id": &"supermoto"}`.

`VenueScene` adds its own Garage, GarageMenu, RiderRig, StuntScorer and
StuntHud inside `_assemble_player()`, i.e. before `session_ready` fires. A
host that attaches those itself on `session_ready` should set
`with_extras = false` in `scene_properties`.

To put a venue inside another map (the testbed, Tokyo, Sydney):

```gdscript
var info := Venues.create(&"pump_track").build(world, Transform3D(Basis(Vector3.UP, PI * 0.5), Vector3(-260, 0, 120)))
var timer := VenueTimer.new()
add_child(timer)
timer.bike = bike
timer.setup(info, &"main")
var hud := VenueHud.new()
canvas_layer.add_child(hud)
hud.set_timer(timer)
# traffic / peds: info.road_graph_patch, info.spectator_zones, info.marshal_posts, info.speed_zones
```

The venue needs a clear, roughly flat footprint of `info.bounds`; nothing is
cut out of the host's ground, so place it where the host ground is at or
below the venue's y = 0 (the venue's own ground grid covers its footprint).

## Limitations

* Pumping barely pays (see the pump-gain table); a no-throttle lap is not
  possible with the current rider model.
* Berm speed is limited by the bike's world-relative lean cap (about 0.7 g),
  so steep berm walls and the MX berms do not let the bike corner faster than
  a flat corner would; they catch a wide line instead.
* The scripted rider follows the centre line: it never uses the mud ruts, so
  the Mud surface is checked for presence in the build test only, not ridden.
* The race circuit collides at 1 m stations (it is smooth tarmac with radii
  of 22 m and more); the pump track, the MX track and the dirt link use
  0.25-0.5 m.
* Props are visual except the hay bales' and tyre walls' shared box-collider
  body; fences, gantries, posts and the pit building do not collide.
* No trackside objects react to the bike, no crowd / marshal agents are
  spawned (zones and posts are data for the pedestrian system), no AI
  opponents, no pit-lane speed enforcement (the zone is data).
* Spectator pads, labels and props are flat-shaded placeholders; there is no
  LOD beyond the chunked meshes (frame time is 3-4 ms at 1080p, so none was
  needed).
* The supermoto layout is only 95 m shorter than the full circuit.
* `VenueTimer.record()` creates an empty record for a layout the moment it is
  queried, so the untimed pump `transfer` layout shows up in the save with
  zero laps.

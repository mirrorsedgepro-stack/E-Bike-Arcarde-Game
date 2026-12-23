# Physics-driven VFX (`res://vfx`)

Everything here is driven by the bike's `get_telemetry()` Dictionary
(`native/core/include/ebike/api.hpp`) and built **in code**: no scenes, no
binary assets. Target hardware is a Radeon 680M iGPU, so the rules are: few
transparent pixels, opaque alpha-clipped debris, one global particle cap,
nothing running when its trigger is false.

## Attach

```gdscript
add_child(VfxDirector.new())        # anywhere in the scene; child of the testbed or of the bike
```

The director finds the node in group `player_bike` (or call
`set_target(bike)`; if its parent has `get_telemetry()` it uses that). The bike
is duck-typed: a `Node3D` with `get_telemetry() -> Dictionary` and
(optionally) `linear_velocity`. No `EBikeBody3D` reference anywhere, so the
scripts parse without the GDExtension.

The player's procedural bike and the rider need no line: the director
registers whatever the bike's children return from `get_dirt_meshes()`
(their own shaders read the same instance uniforms). In a rendered run the
local rider's director also runs every emitter once, out of sight under the
bike, in the first 0.35 s after it found the bike (`VfxDirector.prewarm_enabled`),
so the first skid or crash does not compile particle pipelines mid-ride.

Optional second line, for the dirt shader on other meshes:

```gdscript
vfx.register_dirt_mesh(frame_mesh)  # mesh material = VfxDirtAccumulator.make_material(tint)
```

## Effects

Cap = `particle_cap` (1500-3000, default 2200) *estimated live* particles.
Higher priority wins when the cap binds. Range = camera-to-bike distance
beyond which the effect is silenced (scaled by `cull_range_scale`).

| Effect (`get_effect` name) | Trigger | Layers (max particles, lifetime) | Max | Prio | Range |
|---|---|---|---|---|---|
| Scrape sparks `sparks` | `tail_contact` on Dry/WetAsphalt, PumpTarmac, PaintMetal and `tail_scrape_speed` > 10 km/h | additive HDR velocity-stretched streaks, rigid ground bounce (160, 0.6 s) + **one** shadowless 3 m OmniLight3D | 160 | 90 | 60 m |
| Dirt roost `roost` | rear grounded on Hardpack / Gravel (dust only) / Mud / Grass, `rear_slip_ratio` > 0.15; scaled by `wheel_torque` (40..850 N m) and tread speed. Also, lighter and mostly dust: the rear wheel braked into a slide (slip < -0.15 or locked) or a drift > 12 deg, scaled by road speed; and a tail dragged over a loose surface (the dust layer at the tail, where hard surfaces give sparks) | alpha-clipped clods w/ gravity (320, 1.1 s) + soft 4x4 dust flipbook, terrain tinted (48, 1.4 s) | 368 | 80 | 120 m |
| Burnout `burnout` | per wheel on DryAsphalt / PumpTarmac: `abs(slip_ratio)` > 0.25 or locked; rear also `abs(drift_angle)` > 12 deg above 3 m/s | soft curling smoke, rear 56 + front 24 (1.8 s); tyre marks by the same triggers on EVERY surface (rubber black on dry sealed ones, faint on wet / paint / timber, a dark rut in the terrain colour on loose ground: `VfxSurface.MARK_ALPHA` / `MARK_WIDTH` / `RUT_MASK`): MultiMesh ring buffer, 256 quads, 1 draw call | 80 | 70 | 100 m |
| Landing burst `landing` | first grounded frame after > 0.12 s airborne; strength = max(`landing_impact`, `susp_velocity`) / 7 m/s; fires once | one-shot radial ring: clipped debris (96, 0.8 s) + soft dust (32, 1.1 s), surface tinted; signal `landing_burst(strength, clean)` | 128 | 65 | 100 m |
| Wet spray `wet_spray` | per wheel on a wet-flagged surface, tread speed > 15 km/h | additive droplet cones, rear 220 + front 160 (0.65 s) + soft mist trail (40, 2.0 s); output `lens_droplets` | 420 | 60 | 90 m |
| Sand fan `sand` | rear grounded on Sand; slip, sinkage, speed | clipped grains in a wide flat fan (360, 0.9 s) + soft golden haze (24, 1.0 s) | 384 | 55 | 100 m |
| Gravel kick-up `gravel` | rear grounded on Gravel; slip or speed | clipped stone chips, rigid collision with the ground slab (140, 1.2 s) | 140 | 50 | 70 m |
| Heli rotor wash `heli_wash` (external slot) | `HeliSearchlight` below `wash_max_altitude` | clipped leaves (180) + soft dust (36), 1.6 s, swirling ring | 216 | 40 | n/a |
| Thermal `thermal` | `motor_temp_norm` > 0.9 -> heat haze quad; `thermal_derate` < 1 for > 2 s -> smoke | screen-reading haze quad (no particles) + soft wisps (20, 1.6 s) | 20 | 30 | 40 m |
| Brake steam `brake_steam` | rotor > 160 degC and that wheel on a wet surface: 0.5 s puff, 1.2 s cooldown | soft steam, 12 per wheel (0.7 s); rotor glow is a material output, no particles | 24 | 20 | 40 m |

Sum of all built-in emitter amounts: 1724 (268 of them soft alpha-blended).
The surface-exclusive effects never coexist, so a normal frame is 100-500.

"Wet-flagged" = `WetAsphalt` always; DryAsphalt / PaintMetal / PumpTarmac /
Wood while `vfx.rain >= 0.3`; anything set with `set_surface_wet(id, true)`.

### Budget arbiter (`vfx_budget.gd`)

* Each effect owns a slot: priority, max particles, lifetime, max share (35 %
  of the cap) and a per-frame `demand`.
* Grants are handed out highest priority first; what does not fit is cut from
  the **lowest** priority slots, which scale their `amount_ratio` down.
* `live` is an estimate: `amount_ratio` cannot kill existing particles, so a
  shed slot keeps counting while it drains over its lifetime, bursts count in
  full for one lifetime, and a rising slot only grows into headroom that is
  really free. `total <= cap` therefore holds every frame, not only at rest.
* Outside emitters join with `add_external_slot()` (the helicopter does).

## Public API

`VfxDirector` (Node3D, group `vfx_director`)

| Member | Purpose |
|---|---|
| `set_target(bike)` / `get_target()` | telemetry source |
| `step(dt)` | one tick (called from `_physics_process`) |
| `get_stats() -> Dictionary` | `total`, `cap`, `effects{name: live}`, `active_emitters`, `decals`, `culled_effects`, `lens_droplets`, `camera_distance` (reused dict) |
| `get_effect(name)`, `get_intensity(name)` | effect node / its 0..1 trigger strength |
| `signal landing_burst(strength, clean)` | once per touchdown burst |
| `get_rotor_glow(i)`, `get_rotor_glow_color(i)` | 0..1 and HDR colour for the rotor material (0 front, 1 rear) |
| `get_lens_droplets()` | 0..1 |
| `following_vehicle_spray`, `following_spray_amount` | game code sets these behind traffic / police on wet roads |
| `rain` (0..1), `set_surface_wet(id, bool)`, `is_surface_wet(id)` | wetness inputs |
| `set_terrain_tint(Color)` / `clear_terrain_tint()` | terrain vertex-colour hook (falls back to the per-surface table) |
| `register_dirt_mesh(mesh)`, `dirt` (`VfxDirtAccumulator`) | dirt shader |
| `add_external_slot(name, priority, max, lifetime)` / `remove_external_slot(slot)` | budget for emitters outside the director |
| exports | `particle_cap`, `cull_range_scale`, `enable_heat_haze`, `enable_lens_droplets`, `enable_particle_collision`, `auto_find_target`, `tail_local_offset`, `motor_local_offset`, `tire_widths`, `texture_set` |
| `camera_override` | Node3D used for distance culling instead of the active camera |

`VfxDirtAccumulator` (Node): `mud`, `dust`, `wetness` (0..1);
`register_mesh(mesh, bike_root)`, `unregister_mesh`, `make_material(tint)`
(static), `rinse_puddle(strength)`, `reset_clean()`, `set_state(m, d, w)`;
exported rates.

`PoliceLightbar` (Node3D): `pattern` (`Pattern.OFF / ALTERNATE / DOUBLE_FLASH /
TRIPLE_FLASH / WIG_WAG / ALL_FLASH / STEADY`), `running`, `red_material`,
`blue_material` (StandardMaterial3D, optional: a placeholder bar is built),
`emissive_energy`, `wetness` + `wet_boost`, `light_energy`, `light_range`,
`light_cull_distance`, `state_bits`, `advance(dt)`.

`HeliSearchlight` (Node3D at the lamp): `set_target(node)` / `target_path`,
`smoothing`, `lead_time`, `beam_energy`, `cone_angle_deg`, `cone_length`,
`cone_intensity`, `use_spot_light`, `spot_shadows`, `wash_max_altitude`,
`wash_full_altitude`, `wash_radius`, `ground_height`, `wash_intensity`,
`get_aim_point()`, `set_beam_enabled(bool)`, `advance(dt)`.

`VfxSkidMarks`: `add_segment(from, to, normal, width, alpha, color = rubber)`, `clear()`,
`get_count()`, `set_time(seconds)`, `fade_time`. Swap for a Decal pool by
implementing the same four methods (rationale in the file header).

## Dirt & mud shader (`shaders/dirt_accumulation.gdshader`)

Spatial PBR shader, zero particle cost:

* inputs: `albedo_texture`, `albedo_tint` (anodised parts), `orm_texture`
  (**AO = R, roughness = G, metallic = B**), `normal_texture`;
* tri-planar object-space breakup mask `dirt_mask` (R = mud, G = dust), three
  fetches;
* coverage weighted by height in bike space (`coat_height_low/high`) and by
  the normal, so lower frame / forks / boots coat first;
* `mud_amount`, `dust_amount`, `wetness`, `coat_plane` are **instance
  uniforms**: set them with `set_instance_shader_parameter()` (the
  accumulator does), not on the material. One material is shared by all parts.

Accumulation: Mud -> mud (speed, slip, sinkage); dry Hardpack / Gravel / Sand /
Grass -> dust (rain turns that into mud); wet-flagged surfaces, rain and
`rinse_puddle()` rinse. Parameters are only re-sent when they move > 0.004.

## Art pipeline: where the real textures go

Assign a `VfxTextureSet` resource to `VfxDirector.texture_set` (and
`HeliSearchlight.texture_set`). Empty slots keep the procedural placeholders
from `vfx_textures.gd` (128-256 px, generated at startup).

| Slot | Content | Format |
|---|---|---|
| `dust_flipbook`, `smoke_flipbook`, `mist_flipbook` | 4x4 flipbook (8x8: set `soft_frames = 8`), frame 0 top-left, played once over the particle life; greyscale RGB + alpha, tinted at runtime | 512x512, BC7/BPTC, mipmaps |
| `clod_atlas`, `chip_atlas`, `leaf_atlas` | 4x4 atlas of separate chunks, one random static frame per particle; hard alpha (scissor at 0.5) | 512x512, BC7 (or BC1 + 1-bit alpha), mipmaps |
| `droplet` | single soft dot | <= 64x64 |
| `dirt_mask` | seamless breakup, R = mud, G = dust | 512x512, BC7 (or BC5), mipmaps |
| dirt material `orm_texture` | AO (R), roughness (G), metallic (B), **linear / non-sRGB** | 2048 hero parts, 1024 traffic; BC7/BPTC |
| dirt material `albedo_texture`, `normal_texture` | sRGB albedo; tangent-space normal | BC7; normal as BC5/RGTC |

Import settings: *Compress > Mode = VRAM Compressed*, *High Quality* on (that
is what selects BC7/BPTC on desktop), *Mipmaps > Generate* on. Flipbooks:
*Repeat* off.

## Performance notes (Radeon 680M)

* Debris (clods, chips, grains, leaves, landing debris) is `ALPHA_SCISSOR`:
  it renders in the opaque pass with depth write, so no overdraw and no
  sorting. Only 268 particles in the whole system are soft alpha-blended and
  they are few, short-lived and capped per layer (<= 56).
* No proximity/depth fade on soft sprites (it would force a depth-texture
  read); soft emitters are lifted ~0.3 m instead so quads do not slice into
  the ground.
* All emitters use `fixed_fps = 30` with interpolation (sparks 60), have
  shadows and GI off, and stop emitting when their trigger is false.
* Emitters are top-level and unrotated; `visibility_aabb` is sized for
  `(throw speed + 45 m/s bike speed) * lifetime` so particles left behind by a
  fast bike are not culled.
* Skid marks: one MultiMesh draw call, fade computed in the vertex shader.
* Only one particle collider exists (a 30x1x30 m box slab that follows the
  contact patch); no height-field collider. Particle collision needs the
  Forward+ or Mobile renderer; under Compatibility chips and sparks simply do
  not bounce.
* Screen-texture readers (heat haze quad, lens droplets) force a back-buffer
  copy while visible. Both are hidden at zero strength;
  `enable_heat_haze = false` / `enable_lens_droplets = false` remove them.
* Burnout smoke uses particle turbulence (3D noise per particle) on at most 80
  particles; drop it first if GPU time is tight.
* Per physics frame the script side is: one `get_telemetry()` call unpacked
  into a reused typed snapshot, nine trigger evaluations with early-outs, one
  budget pass. Material parameters are only rewritten when they change.
  The remaining allocation in the hot path is the telemetry Dictionary the
  bike itself returns.
* Police lightbar: properties change only when the strobe step changes; the
  two reflection lights are shadowless OmniLight3D with distance fade.

## Tests

```sh
godot --headless --path game --import                           # once (class cache)
godot --headless --path game -s res://tests/vfx_logic_test.gd   # 22 logic cases, exit code
godot --path game -s res://tests/vfx_render_smoke.gd -- --out=/tmp/vfx_shots   # needs a GPU + display
```

`vfx_render_smoke.gd` is the one that compiles the shaders (the headless
driver never does) and writes one PNG per effect.

## Verification status

Verified: all scripts parse with warnings-as-errors; the logic test passes
headless; all six shaders compiled and every effect rendered on the target
GPU (Vulkan Forward+, RADV, Radeon 680M) through the render smoke test with no
errors in the log.

Not verified / needs eyes on a real scene:

* Look and tuning of every effect (sizes, velocities, colours, counts are
  first-pass values judged from single still frames of placeholder art).
* Frame-time cost: no GPU profiling was done; the budgets are estimates.
* Mobile and Compatibility renderers (only Forward+ was run).
* Heat haze: compiled and drew, but its distortion could not be judged
  against a flat test background.
* Lens droplets: placeholder look; the refraction needs a detailed scene.
* Particle collision bounce (chips, sparks) and the sand `flatness` fan shape
  were not confirmed in motion.
* Skid marks on slopes / kerbs (quads are planar per segment) and z-fighting
  at long view distances.
* Searchlight cone where it intersects the ground (hard ellipse: set
  `cone_length` near the hover altitude) and with 24 radial segments.
* `tail_local_offset` / `motor_local_offset` defaults are guesses until the
  real bike model exists.
* Integration with the real `EBikeBody3D` telemetry (tested against a scripted
  fake only).

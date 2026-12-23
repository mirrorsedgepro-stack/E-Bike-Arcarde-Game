# Controls: keyboard + mouse, controllers, cameras, Spot Builder

Where things live (the module spec's `res://scripts/input/` is `game/input/` here):

| Piece | File |
|---|---|
| Virtual analog filter (pure, node-free) | `game/input/kb_virtual_analog.gd` (`KBVirtualAnalog`) |
| Active device, glyph lookup, bindings, mouse pointer (autoload `InputDeviceManager`) | `game/input/input_device_manager.gd` |
| Default bindings, remaps, conflicts, JSON | `game/input/input_bindings.gd` (`InputBindings`) |
| The one owner of `Input.mouse_mode` | `game/input/mouse_capture.gd` (`MouseCapture`) |
| Bike input (pad path unchanged, keyboard path through the filter) | `game/input/rider_input.gd` (`RiderInput`) |
| Pause / Controls / drone / builder / prompts glue | `game/input/ride_controls.gd` (`RideControls`) |
| Camera rig (the spec's `bike_camera_rig.gd`) | `game/camera/chase_camera.gd` (`ChaseCamera`) |
| Glyphs, prompt bar, pause menu, controls + remap screen | `game/ui/input_glyph.gd`, `input_prompt_bar.gd`, `pause_menu.gd`, `controls_menu.gd` |
| Spot Builder | `game/builder/spot_catalog.gd`, `spot_builder.gd`, `spot_builder_panel.gd` |

`RideControls` is attached by `MapGameplay` (every map) and the testbed. Venue
scenes (`venues/venue_scene.gd`) are not wired to it: they keep their own pause
and their P / L keys; riding, the filter, free-look and the camera key work there.

## Default keyboard + mouse bindings

Single source: `InputBindings.ACTIONS`. `game/tools/gen_input_map.gd` writes them
(with the controller defaults) into `project.godot`; the autoload applies the
player's remaps on top. Controller bindings are fixed.

| Action | Default | Notes |
|---|---|---|
| Throttle / front brake | W, ↑ / S, ↓ | virtual analog |
| Steer / lean | A, ← / D, → | speed-sensitive |
| Rear brake | Space | tap = feather, hold = ramp |
| Weight back / forward | Shift / Ctrl | either side's key |
| Whip / scrub / side lean | Q / E | |
| Jump / bunny hop / rail pop-off | Alt, middle click | the bike's `crouch` input: hold to preload, release to hop. On press it also calls `request_pop_off()` on nodes in group `grind_controller` (if any) |
| Stunt modifier (hold) | F, left click | |
| Air tricks (modifier +, airborne) | 1 One-Footer · 2 No-Footer · 3 Nac-Nac · 4 Superman · 5 Can-Can · 6 Seat-Grab · 7 Heel Clicker | steering left = mirrored variant |
| Wheelie stances (modifier +, front wheel up) | 1 Foot Drag · 2 Knee Knock (second tap within 0.6 s: Knee-to-Knee Hop) · 3 Side Saddle · 4 Seat Stander | inputs only, see below |
| Leg out (modifier +, on the ground) | Q / E | |
| Power map up / down / cycle | X / Z / Tab | Eco, Street, Race, Full |
| Regen | ] / [ | |
| Free look | mouse | springs back 0.4 s after 0.7 s idle |
| Cycle camera | C | Chase, Far, Low Wheelie, Helmet, Handlebar, Side |
| Look back | V | |
| Photo / drone camera | P | W A S D fly, Q / E down / up, Shift ×4, wheel FOV |
| Spot Builder | B | see below |
| Reset / back to spawn | R / Backspace | |
| Garage / next bike | G / N | |
| Handling toggle, LAN browser, debug overlay | H, F2, F3 | |
| Pause | Esc | also frees the pointer at once |

Differences from the module spec, and why:

* Stunt keys are **1–4 only** (plus 5–7 for the three extra air tricks). The spec's
  alternative Z / X / C / V is not used: Z / X are the power map and C is the camera.
* **Look back moved from C to V**, **next bike from Tab to N**, **power map from E / Q
  to X / Z + Tab**, rider weight from I J K L to Shift / Ctrl / Q / E, leg-out from Z / X
  to modifier + Q / E, stunt modifier from Ctrl to F / left click, crouch from Shift to Alt.
* 2 is No-Footer and 5 is Can-Can (the spec lists "No-Footer/Can-Can" on one key);
  4 is Superman and 6 is Seat-Grab.
* The mouse wheel option has three states (off, throttle ceiling, power map); default off.
* Alt is the jump key as specified; some desktops reserve Alt + click / Alt + drag,
  so middle click is bound too and both are remappable.

Keys may be shared only between contexts that cannot be live together: air tricks
and wheelie stances (1–4), rider weight and modifier actions (Q / E), riding and
builder keys (G, Tab, Z / X, mouse buttons). The remap screen refuses anything else
until you pick Replace or Cancel.

### Stunts with nothing behind the input yet

The rider trick library has seven air tricks (one_footer, no_footer, can_can,
nac_nac, heel_clicker, superman, seat_grab); those work. Registered and routed but
**not implemented by the rider today**:

* wheelie stances `foot_drag`, `knee_knock`, `knee_to_knee_hop`, `side_saddle`, `seat_stander`
  (actions `stance_*`). They go through one hook, `RiderInput.request_stance(rider, id, mirror)`,
  which calls `rider.request_stance(id, mirror)` if the rig has it, else
  `rider.request_trick(id, mirror)` if its library knows the id, else nothing;
  `RiderInput.stance_requested(id, mirror, handled)` always fires.
* "auto peg snap in Arcade" for air tricks: nothing in the rider API to drive.
* rail pop-off: only the duck-typed `request_pop_off()` call above.

## Virtual analog layer

`KBVirtualAnalog.step(dt, raw, speed, handling_mode)` → `steer, throttle,
front_brake, rear_brake, body_x, body_y, crouch`. Only the keyboard path uses it.
The controller path is the shaping it always had, and the bike is fed by whichever
device last produced a real event, never the sum. `bike.set_input()` callers (AI,
demo reel, tests) and `Input.action_press()` scripts bypass it. Cost: about 5 µs per
tick (GDScript, measured in `kbm_logic_test`).

All constants are in `KBVirtualAnalog.DEFAULTS` (`filter.tuning` at run time):

| Key | Default | Meaning |
|---|---|---|
| `steer_rise_rate` / `steer_return_rate` / `steer_reverse_rate` | 9 / 14 / 18 1/s | exponential approach while held / released / reversing |
| `steer_authority_lo_mps` / `hi_mps` / `steer_min_authority` | 6 / 32 m/s / 0.38 | full lock below 6 m/s, smoothstep down to 38 % at 32 m/s |
| `throttle_ramp_s` | 0.18 s Realistic, 0.08 s Arcade | 0 → 1, linear |
| `throttle_release_s` | 0.06 s | |
| `throttle_repress_window_s` / `gain` | 0.30 s / ×3 | W pressed again this soon climbs back 3× faster (feathering) |
| `throttle_ceiling_min` / `step` | 0.30 / 0.05 | mouse-wheel ceiling, 30–100 % |
| `rear_tap_window_s` / `level` / `pulse_s` / `attack_s` | 0.12 s / 0.30 / 0.14 s / 0.04 s | tap = 30 % pulse |
| `rear_hold_ramp_s` / `rear_release_s` | 0.32 s / 0.07 s | held past the window: 30 % → 100 % |
| `front_ramp_s` / `front_release_s` | 0.22 s / 0.08 s | |
| `front_abs_initial_cap` / `window_s` / `depth` / `hz` | 0.72 / 0.55 s / 0.16 / 9 Hz | bite capped and pulsed at first, fading to a plain 100 % |
| `body_rate` / `crouch_rate` | 6 1/s | |
| `mouse_balance_px_full` / `return_rate` | 220 px / 0.35 1/s | Pro Mouse-Balance travel and gentle recentre |
| `steer_sensitivity`, `throttle_ramp_scale`, `mouse_balance_sens`, `mouse_balance_invert_y` | 1, 1, 1, false | written from the Controls menu |

Rider weight modes: **Standard** (default) uses Shift / Ctrl / Q / E and the mouse is
free-look. **Pro Mouse-Balance** maps mouse Y to rider pitch (pull back = lean back)
and mouse X to whip; holding right click turns the mouse into free-look for as long
as it is held.

What it does and does not do on the Tier 4 bike (Thylacine MX60 class preset, full
power map, `tests/kbm_ride_test`): Arcade launches cleanly; in Realistic a pinned W
still loops the bike out about 0.7 s after the press (the ramp buys ~0.14 s) - use
the throttle ceiling or a lower power map. With a 45 % ceiling the same launch runs
to 89 km/h without lifting. Wheelies on W + Shift + Space taps are short hops at
human key speed, with or without the filter. A hard S press does not lift the rear
on that bike at 50 km/h (about 7° of dive), so there is no stoppie to balance.

## Devices, glyphs, pointer

* `InputDeviceManager.device` is `KBM`, `PAD_LETTERS` or `PAD_SHAPES` and
  `device_changed` fires on: any key or mouse button; mouse motion adding up to 24 px
  within 0.25 s; any pad button; a stick or trigger past 0.5.
* `glyph(action)` / `label(action)` give what to draw for the active device.
  `InputGlyph` draws keycaps, a mouse with the button lit, face buttons (letters or
  cross / circle / square / triangle), bumpers, triggers, sticks and D-pad as vectors.
  `InputPromptBar` is a row of them.
* Pointer: `MouseCapture` is a request list evaluated every frame. Riding and the
  drone camera ask for CAPTURED; every menu (pause, controls, garage, LAN browser,
  map / handling pickers) asks for VISIBLE while open, and VISIBLE wins. A paused
  tree, a window without focus, Esc and headless runs are VISIBLE. Requests die with
  their owner, so no screen can leave the pointer stuck. The Spot Builder keeps the
  pointer free and captures only while middle mouse is held to look.
* Settings and remaps: Pause → Controls. File `user://input_bindings.json`
  (`version`, `settings`, `bindings`); unknown entries are ignored, an unreadable
  file means defaults. `--input-defaults` on the command line skips the file.

## Cameras

C cycles six views. Helmet and Handlebar ride on the bike (lean and pitch); the
others follow the travel heading. Helmet view puts the camera at the centre of the
rider's head (`RiderRig.get_bone_position(HEAD)`) with the near plane at 0.17 m, so
the head and helmet shell are clipped; nothing on the rider is hidden or re-layered,
and the helmet peak can show at the top edge. Free look: mouse, or hold R3 and point
the right stick (rider weight is cut while R3 is held - the one change on the pad).

Drone camera (P): free flight, no collision. Offline it pauses the scene tree;
online nothing pauses and the rider's inputs are zeroed instead.

## Spot Builder (local, first version)

B opens it. Riding inputs are off and the bike is left standing; the game is not
paused (physics queries must see new pieces). Catalogue: Kicker S / M / L,
Quarter-pipe, Landing ramp, Box / ledge, Flat rail, Down rail, Kinked rail.

| | Keyboard + mouse | Controller |
|---|---|---|
| Aim | pointer ray onto the ground | centre of the screen |
| Place / delete | left click / right click | A / X |
| Rotate | wheel or Z / X, 15° steps; Shift = 3° smooth | LB / RB |
| Slope align | G | Y |
| Next / previous piece | Tab / ` or click the list | D-pad → / ← |
| Camera | W A S D, Q / E, Shift, hold middle mouse to look | sticks, triggers |

64 pieces per map, saved to `user://spots/<map id>.json` after every change and
restored when the map starts (not in headless runs or with `--no-spots`). Solids are
a `StaticBody3D` on the world layer with the `surface` meta and a trimesh of the
drawn triangles.

Rails: `game/grind/grind_rail.gd` did not exist when this was written, so rails are
created by `SpotCatalog.make_rail()`, which picks at run time, in order:
`res://grind/grind_rail.gd`, `res://stunts/grind_rail.gd` (today's `GrindRail`, so the
scorer detects grinds on them now), plain `Path3D`. In every case the node is in group
`grind_rail`, carries the `Curve3D`, and gets `rail_id`, `spot_id`, `material_type`,
`kind`, `difficulty_tier` as properties where the class has them and as node metadata
where it does not. The tube, posts and static collision are built by the catalogue;
no rail physics here.

### Not replicated

Placed pieces exist only on the machine that placed them. While online the builder
does not open ("Spot Builder is offline only...") and local pieces are taken out of
the world until you are offline again. Replication would need: a server-side piece
list per map with the same catalogue ids and limit; place / delete request messages
with server validation (range, limit, overlap, rate) and broadcast; the list in the
join snapshot; server collision for pieces so its bike simulation and NPC paths
agree; ownership / permissions and persistence on the server; and catalogue
versioning in the protocol handshake.

## Tests

* `godot --headless --path game -s res://tests/kbm_logic_test.gd` - filter, hot-swap,
  bindings file, pointer stack, cameras, builder, glyphs.
* `godot --headless --path game --fixed-fps 120 res://tests/kbm_ride_test.tscn` -
  raw binary keys vs the real key-event pipeline on the bike.
* `game/tests/kbm_shots.sh` - rendered screenshots into `build/kbm_shots/`.

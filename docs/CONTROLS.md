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

`RideControls` is attached by `MapGameplay` (every map), the venue scenes and the
testbed.

In-game help: Pause, "How to ride" (also Main menu, "Help and tutorial") explains
riding, power maps and lift control, handling modes, wheelies and stances, air
tricks, grinds and pop-off, and the cameras, with the buttons of the device in use
(`game/ui/help_screen.gd`, text in `help_content.gd`). While riding, short hints
appear under the prompt row the first times something happens
(`game/ui/ride_hints.gd`; Settings, HUD, "Riding hints"). The tutorial is described
in `docs/SHELL.md`.

## Default keyboard + mouse bindings

Single source: `InputBindings.ACTIONS`. `game/tools/gen_input_map.gd` writes them
(with the controller defaults) into `project.godot`; the autoload applies the
player's remaps on top. Controller bindings are fixed (table below).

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
| Wheelie stances (modifier +, front wheel up) | 1 Foot Drag · 2 Knee Knock (second tap within 0.6 s: Knee-to-Knee Hop) · 3 Side Saddle · 4 Seat Stander | `RiderRig.request_stance(id, mirror)`; held while the key is down, see below |
| Leg out (modifier +, on the ground) | Q / E | |
| Power map up / down / cycle | X / Z / Tab | Eco, Street, Race, Full: only the maps the fitted controller has (`garage_flags.power_maps`; the starter bike has Full alone). A bike the garage did not build has all four |
| Regen | ] / [ | |
| Free look | mouse | springs back 0.4 s after 0.7 s idle |
| Cycle camera | C | Chase, Far, Low Wheelie, Helmet, Handlebar, Side |
| Look back | V | |
| Photo / drone camera | P | W A S D fly, Q / E down / up, Shift ×4, wheel FOV |
| Spot Builder | B | see below |
| Map | M | minimap bottom right, M for the full map (maps with roads) |
| Reset / back to spawn | R / Backspace | |
| Garage / next bike | G / N | |
| Handling toggle, LAN browser, debug overlay | H, F2, F3 | |
| Pause | Esc | also frees the pointer at once |

## Default controller bindings

Fixed (not remappable). Letters are for a pad with A / B / X / Y; on a pad with
shapes the prompts say Cross / Circle / Square / Triangle, L1 / R1, Create / Options.

| Action | Controller | Notes |
|---|---|---|
| Throttle / front brake | RT / LT | |
| Steer / lean | left stick | |
| Rear brake | LB | |
| Rider weight (back = wheelie pull) | right stick | |
| Jump / bunny hop / rail pop-off | A | |
| Stunt modifier (hold) | RB | with it: A / X / B / Y and the right stick are the air tricks and wheelie stances |
| Power map up / down, regen up / down | D-pad up / down, right / left | |
| Cycle camera | Y | |
| Look back / free look | R3 (hold) | hold it and point the right stick to look around |
| Photo / drone camera | B | |
| Spot Builder | X | inside it X deletes; **B or Start leaves it** |
| Reset bike | View (tap), touchpad click | |
| Back to spawn | **hold View** for 0.8 s | during an event holding View ends the event instead |
| Map | **R3 + X** | B or Start closes it; also the pause menu's Map row |
| Garage | **R3 + B** | also the Share button on pads that have one, and the pause menu's Garage row |
| Handling: Realistic / Arcade | **R3 + Y** | also the pause menu and Settings |
| LAN servers | **R3 + Start** | on maps with the living world; from the main menu: Multiplayer |
| Next bike | L3 | |
| Pause | Start | |

The combinations and the long press are `InputDeviceManager.PAD_COMBOS`; `glyph()` /
`label()` name them ("R3 + X", "Hold View"), so the first-run primer, the help pages,
the hints and the map's own prompt show them on a controller. They are handled by
`RideControls` (map, garage, back to spawn: sent on as the keyboard's action),
`HandlingControl` (handling) and `LivingWorld` (LAN menu). R3 alone is still look
back and View alone still the reset: no ride control was moved. While R3 is held the
face buttons do nothing else (B does not start the drone camera, X does not open the
builder). A is not used in a combination because it would also load the hop.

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

### Wheelie stances, peg snap and pop-off

The rider trick library has seven air tricks (one_footer, no_footer, can_can,
nac_nac, heel_clicker, superman, seat_grab) and five wheelie stances.

* Wheelie stances `foot_drag`, `knee_knock`, `knee_to_knee_hop`, `side_saddle`, `seat_stander`
  (actions `stance_*`) go through one hook, `RiderInput.request_stance(rider, id, mirror)`,
  which calls `RiderRig.request_stance(id, mirror)`; `RiderInput.stance_requested(id, mirror, handled)`
  always fires. The rig takes a stance only while the front wheel is up and the rear wheel is on the
  ground. Hold the key to hold the pose (a tap shows it for its minimum hold); it also lets go by itself
  when the front wheel comes down, on a jump or a crash. Steering left when pressing gives the mirrored
  side. A stance moves the rider's weight a few centimetres (so the balance point shifts a little) and
  adds a small style multiplier to the wheelie seconds ridden in it. Poses, numbers and API:
  `game/rider/README.md`, "Wheelie stances".
* Auto peg snap: in **Arcade** an air trick still held about 0.3 s before the wheels touch down is put
  away automatically - feet and hands are back in time, the trick counts, no bail. In **Realistic**
  nothing snaps: let go before the landing or be thrown off.
* Rail pop-off: the jump key calls the duck-typed `request_pop_off()` on the grind controller (above).
  On a rail the rider takes the 50-50 / feeble / smith posture of the grind by itself; there is no
  input for it.

### Bike feel: launch, stoppie, air control, kerbs (native core v3)

* **Power maps and the front wheel.** Eco, Street and Race hold the front wheel down by themselves:
  torque fades as the bike's pitch above the ground under the rear wheel goes through a window (Eco
  4..12 deg, Street 6..20, Race 26..54). On the tier 4 bike a pinned throttle in Street now tops out
  at about 11 deg of lift (it looped out in 0.66 s before). Leaning back asks for the wheelie and
  moves the window up (Street 24..52 deg: it holds about 44 deg), Race with the weight back and Full
  in any posture still loop out if you keep it pinned. Telemetry `lift_control` (0..1) says how much
  torque the map is taking away; the HUD shows it after the map name (`MAP  STREET  LIFT
  CONTROL 62%`) while it is above 5 %.
* **Stoppie.** The front brake alone is not enough below about 0.85 of the lever (the keyboard's
  virtual lever stops at 0.72): lean forward first, then brake. Weight forward + 0.72..0.80 lever
  lifts the rear a few degrees at 50 km/h on the tier 4 bike; weight forward + more than 0.85, or the
  full lever without it, goes over the bars. Brake force and weight transfer were checked and left
  alone (about 1 g peak, rear wheel light from 0.9 g).
* **In the air (Realistic).** The body stick turns the bike against the rider (momentum is conserved:
  let go and it comes back): back / forward up to 35 deg of pitch between the two, side up to 90 deg
  of roll, the bars 45 deg of yaw. Throttle spins the rear wheel up and lifts the nose, the rear
  brake drops it. Crouch tucks the rider: a rotation already there gets about 20 % faster. Feet or
  hands off the bike cut the authority. Flips come from the lip (weight back / forward before it),
  not from the stick in the air.
* **In the air (Arcade).** Stick back / forward flips the bike (6.2 rad/s), the bars spin it flat
  (5.6 rad/s), the side stick lays it over (80 deg); let go and it levels out along the flight path.
* **Kerbs.** A kerb up to 0.6 of the wheel radius is rolled over from 20 deg of approach angle and
  more. Shallower than that the tyre's sidewall rides along the face: the bike is pushed away, the
  bars get a kick, the pad knocks (`kerb_strike_count` / `kerb_strike_speed` / `kerb_strike_side` /
  `kerb_contact` in the telemetry) and it either deflects or climbs. Anything taller stays a wall.

## Virtual analog layer

`KBVirtualAnalog.step(dt, raw, speed, handling_mode)` → `steer, throttle,
front_brake, rear_brake, body_x, body_y, crouch`. Only the keyboard path uses it.
The controller path has its own shaping (`PadAnalog`, see "Controller shaping"), and
the bike is fed by whichever device last produced a real event, never the sum; when the
device changes, the new one continues from the inputs the bike has (no jump). `bike.set_input()` callers (AI,
demo reel, tests) and `Input.action_press()` scripts bypass it. Cost: about 5 µs per
tick (GDScript, measured in `kbm_logic_test`).

All constants are in `KBVirtualAnalog.DEFAULTS` (`filter.tuning` at run time):

| Key | Default | Meaning |
|---|---|---|
| `steer_rise_rate` / `steer_return_rate` / `steer_reverse_rate` | 9 / 14 / 18 1/s | exponential approach while held / released / reversing |
| `steer_smooth_rate` | 40 1/s | second stage on the steering request: no step in its rate when a key goes down, comes up or is swapped (largest step per tick 0.26 → 0.16; costs 25 ms) |
| `steer_authority_lo_mps` / `hi_mps` / `steer_min_authority` | 6 / 32 m/s / 0.38 | full lock below 6 m/s, smoothstep down to 38 % at 32 m/s |
| `throttle_ramp_s` | 0.18 s Realistic, 0.08 s Arcade | 0 → 1, linear |
| `throttle_release_s` | 0.06 s | |
| `throttle_repress_window_s` / `gain` | 0.30 s / ×3 | W pressed again this soon climbs back 3× faster (feathering) |
| `throttle_ceiling_min` / `step` | 0.30 / 0.05 | mouse-wheel ceiling, 30–100 % |
| `rear_tap_window_s` / `level` / `pulse_s` / `attack_s` | 0.12 s / 0.30 / 0.14 s / 0.04 s | tap = 30 % pulse |
| `rear_hold_ramp_s` / `rear_release_s` | 0.32 s / 0.07 s | held past the window: 30 % → 100 % |
| `front_ramp_s` / `front_release_s` | 0.22 s / 0.08 s | |
| `front_abs_initial_cap` / `window_s` / `depth` / `hz` | 0.72 / 0.55 s / 0.16 / 9 Hz | bite capped and pulsed at first, fading to a plain 100 % |
| `skill_front_share_lo` / `hi` / `skill_front_floor` | 0.01 / 0.05 / 0.50 | brake skill: S eases from 100 % to 50 % of the lever as the rear tyre's share of the load falls from 5 % to 1 % |
| `skill_grip_upright` / `skill_grip_leaned` / `skill_grip_lean_deg` | 0.95 / 0.82 Realistic, 0.90 / 0.75 Arcade, 6..25 deg | brake skill: the tyre grip usage a held brake key works up to, upright and leaned (cornering uses grip too) |
| `skill_grip_down_rate` / `up_rate` / `p` / `floor` | 14 / 5 1/s per unit, 2.5, 0.06 | how fast the lever eases off over that usage and comes back under it |
| `skill_rear_share_full` / `skill_rear_floor` | 0.15 / 0.06 | brake skill, S + Space: the rear lever follows the load left on the rear tyre |
| `skill_stoppie_body` | 0.3 | rider weight this far forward: S is the plain lever again (stoppie) |
| `body_rate` / `crouch_rate` | 6 1/s | |
| `mouse_balance_px_full` / `return_rate` | 220 px / 0.35 1/s | Pro Mouse-Balance travel and gentle recentre |
| `steer_sensitivity`, `throttle_ramp_scale`, `mouse_balance_sens`, `mouse_balance_invert_y` | 1, 1, 1, false | written from the Controls menu ("Keyboard steering speed", "Throttle ramp speed", ...) |

**Brake skill.** A held brake key is a hand on a lever, not a switch. `RiderInput` passes the
bike's telemetry to `KBVirtualAnalog.step()` while a brake key is down, and the filter eases the
front lever as the rear wheel goes light and keeps each braked tyre just under its grip limit
(`front_grip_usage` / `rear_grip_usage`), so S, or S + Space, held to a standstill stops the bike
on its wheels also in the middle of a lane change (it used to lift the rear wheel on tiers 2..4
and swap ends or go over the bars). Left to the player: Space alone still ramps to a locked rear
wheel (skids, slides), S with the weight forward (Ctrl) is the plain lever (stoppies), and the
controller's levers are not filtered at all. `game/tests/rider_moves_test.gd` (`--only=stops`)
prints the tables and pins them.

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

## Controller shaping

`PadAnalog.step(dt, {steer, body, throttle, front_brake}, speed)` (`game/input/pad_analog.gd`,
pure, like the keyboard filter) is what the sticks and triggers go through. Per axis:

1. **Dead zones with rescale.** Inner 0.10 on the sticks (setting), 0.04 on the triggers;
   outer 0.04 / 0.03, so a worn stick that stops at 0.96 still gives full lock. The
   output starts from 0 at the edge of the dead zone (no step). Steering is cut on its
   own axis (a thumb resting forward must not let X noise through); the rider-weight
   stick is cut radially.
2. **Response curve.** Steering: `(1 - e) x + e x^3` with `e` = 0.45 (setting). Unlike the
   old `x^1.6` it has a slope at the centre, so a small correction does something: stick
   0.25 asks for 0.098 of the steering (0.047 before), 0.5 for 0.30 (0.26), 0.8 for 0.69
   (0.66). **Speed-sensitive:** `e` rises by 0.25 between 8 and 30 m/s, so stick 0.30 is
   0.134 at 18 km/h and 0.079 at 120 km/h; full stick is always full lock. Triggers and
   the weight stick keep their power curves (1.25 throttle, 1.4 brake, 1.3 weight).
3. **Smoothing.** A one-pole low pass whose cut-off rises with the stick's speed (4.5 Hz
   at rest + 1.6 Hz per unit of travel per second; 8 Hz + 2 on the triggers): tremor,
   8-bit steps and the staircase of a stick that is read once per rendered frame are
   levelled, a flick is not held back. The steering request moves at most 24 per second
   (0.2 per physics tick).

Measured (`tests/control_feel_test`, which also pins them): largest steering step per
tick on a flick 0.50 → 0.20 (0.82 → 0.20 when the stick is read at 60 fps); delay added
at half travel 3.8 ms on a flick, 9 ms on a release, 12.5 ms on a small correction; a
stick event reaches the bike's input on the next physics tick (8.3 ms) and half lock
25 ms after a full-stick event; tick-to-tick roughness of a held, noisy stick ×0.19; the
ring of a sprung stick let go from 0.9 no longer steers the other way (0.031 before, 0);
a sweep read at 60 fps is 4× less of a staircase than before (2.4× at 144 fps).

Controls menu rows: **Stick dead zone** (0.02–0.30), **Steering sensitivity** (0.5–2.0;
above 1 full lock comes before the end of the stick), **Steering response curve** (0–1).

Not shaped here: LB (rear brake) keeps its 0.12 s / 0.08 s ramp, A (jump) is a button.
With RB (stunts) or R3 (look) held the weight stick is cut at once, not eased out, and a
trick's left-hand variant goes by where the stick is, not by the smoothed request.

`game/tests/control_feel_trace.tscn` is the measuring tool behind these numbers: scripted
thumbs and fingers as real input events on the testbed, one CSV per scenario (stick,
shaped input, bike response per tick; camera and the bike's place on screen per frame):

    godot --headless --path game --fixed-fps 120 res://tests/control_feel_trace.tscn -- \
        --tier=4 --mode=realistic --kmh=40 --out=/tmp/traces [--only=flick,noise] [--view=3]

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
* The ride's prompt row (top left) is Throttle, Front brake, Rear brake, Wheelie, Hop,
  Stunt, Power map, Camera, Pause. The help pages, the riding hints and the tutorial
  panel draw their buttons through `InputGlyph` too, so they change with the device
  and with rebinding (`bindings_changed`). Combinations that exist only on a
  controller are drawn as one keycap ("R3 + Y", "R3 + X", "Hold View"; see the
  controller table). The garage's footer and the LAN / map pickers' hint line
  name the buttons of the device in use as well.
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

All riding views get a short shake on hard touchdowns, kerb strikes and crashes and up to 4 deg of
extra field of view in the air (`ChaseCamera.shake_gain`, `shake_max_deg`, `air_fov`; 0 turns it off).

The chase views hang back by the bike's low-passed velocity times `1 / position_stiffness`
(0.14 s: 2.8 m at 70 km/h). This is the old lerp-follow in closed form, so the distance
depends on the speed only: the lerp put the camera 7.04 m from the bike at 30 fps, 7.19 m
at 60 fps and 7.28 m at 144 fps at 70 km/h and moved it when a frame was late; now it is
7.34 m at any frame time. The velocity (and, in Helmet view, the rider's head) is taken
between physics ticks like the bike's transform: in Helmet view at 144 fps the eye point
shook up to 9 mm against the bars in a hop, now 1.4 mm.

Controls menu rows: **Field of view** (55–90 deg at a standstill, default 66; it still
widens by 24 deg up to 137 km/h), **Camera smoothing** (0 = bolted to the bike, 1 =
standard, up to 1.5; scales the hang-back and how softly the view comes round to a new
heading), **Camera shake** (0–2, 0 = off, also the air FOV kick). They are stored with the
other control settings (`camera_fov`, `camera_smoothing`, `camera_shake`).

Drone camera (P): free flight, no collision. Offline it pauses the scene tree;
online nothing pauses and the rider's inputs are zeroed instead.

## Spot Builder

B opens it. Riding inputs are off and the bike is left standing; the game is not
paused (physics queries must see new pieces). Catalogue: Kicker S / M / L,
Quarter-pipe, Landing ramp, Box / ledge, Flat rail, Down rail, Kinked rail.

| | Keyboard + mouse | Controller |
|---|---|---|
| Aim | pointer ray onto the ground | centre of the screen |
| Place / delete | left click / right click | A / X |
| Done (leave the builder) | B | B or Start (X is delete while the builder is open, so it cannot also close it; the prompt row shows B) |
| Rotate | wheel or Z / X, 15° steps; Shift = 3° smooth | LB / RB |
| Slope align | G | Y |
| Next / previous piece | Tab / ` or click the list | D-pad → / ← |
| Camera | W A S D, Q / E, Shift, hold middle mouse to look | sticks, triggers |

64 pieces per map, saved to `user://spots/<map id>.json` after every change and
restored when the map starts (not in headless runs or with `--no-spots`). Solids are
a `StaticBody3D` on the world layer with the `surface` meta and a trimesh of the
drawn triangles.

Rails: `SpotCatalog.make_rail()` creates a `GrindRail3D` (`game/grind/grind_rail_3d.gd`)
for every rail piece and for both top edges of the ledge. It is in group `grind_rail`,
carries `rail_id`, `spot_id`, `material_type`, `kind`, `difficulty_tier`, and registers
itself in `GrindRailIndex` when the piece enters the world, so the bike's
`GrindController` can grind it at once. The kinked rail is fed as points every 0.5 m
along its curve (kinks kept). The tube, posts and static collision are built by the
catalogue (the body is in group `grind_solid`); the grind physics is `game/grind`'s.

### Online

On a LAN server (protocol 5, `NETWORK.md` §12f) the pieces are the server's: everyone
on the map sees them, they are solid and grindable for everyone and the server keeps
them per map. Placing and deleting are requests; a piece appears when the server has
accepted it and a refusal shows as a toast ("You have placed your share of pieces on this
server", "Too close to a rider", "Too far from your bike", ...). The server limits
pieces per player and per map, keeps pieces 4.5 m clear of every rider and allows one
request a second; you can delete only your own pieces. The panel counts your pieces
against the server's share. Your offline pieces are not uploaded: they leave the world
while you are online and come back offline. A server can switch the builder off
(`spot_builder=false`); B then answers "This server does not allow the Spot Builder".

## Tests

* `godot --headless --path game -s res://tests/kbm_logic_test.gd` - filter, hot-swap,
  bindings file, pointer stack, cameras, builder, glyphs.
* `godot --headless --path game --fixed-fps 120 res://tests/kbm_ride_test.tscn` -
  raw binary keys vs the real key-event pipeline on the bike.
* `godot --headless --path game --fixed-fps 120 res://tests/control_feel_test.tscn` -
  smoothness of the path from the hands to the bike and of the camera: stick curve
  (monotonic, no step at the dead zone, symmetric), bounded steering step, smoothing
  delay, noise, snap-back, 60 / 120 / 144 Hz reads, event-to-input latency on the real
  pipeline, camera distance against frame time, the settings.
* `game/tests/kbm_shots.sh` - rendered screenshots into `build/kbm_shots/`.

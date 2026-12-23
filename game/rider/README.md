# Rider (`res://rider`)

Procedural, physically coupled rider for the player bike (and for every other
player's bike): a complete human body on a `Skeleton3D`, posed every physics
tick with analytic two-bone IK from the bike's telemetry and the rider's
controls, on top of a spring-damper body driven by the bike's real
accelerations; the freestyle trick system, leg-out cornering and a ragdoll
bail. No imported assets; everything is built in code.

| File | What |
|---|---|
| `rider_rig.gd` | `RiderRig` (Node3D, group `player_rider`): skeleton, pose solve, trick/leg-out/ragdoll glue, writes `feet_off` / `hands_off` / `leg_out` to the bike |
| `two_bone_ik.gd` | `TwoBoneIK`: closed-form two-bone solver, pole direction, allocation-free |
| `rider_mounts.gd` | `RiderMounts` resource: grips, pegs, seat, tail grab, steering axis |
| `trick_def.gd` | `TrickDef` resource: one trick as data |
| `trick_library.gd` | `TrickLibrary`: the seven default tricks, `register()` for more |
| `trick_controller.gd` | `TrickController`: the state machine (no scene access) |
| `stance_def.gd` | `StanceDef` (extends `TrickDef`): a wheelie or grind stance as data - pose, CoM shift, what the bike is told |
| `stance_library.gd` | `StanceLibrary`: five wheelie stances, three grind stances, `register()` for more |
| `stance_controller.gd` | `StanceController`: the wheelie-stance state machine (no scene access) |
| `leg_out.gd` | `LegOutController`: when the inside leg comes out, foot-down at a stop |
| `rider_body_dynamics.gd` | `RiderBodyDynamics`: pelvis / torso / head as damped springs driven by the bike's acceleration |
| `rider_ragdoll.gd` | `RiderRagdoll`: 11 capsule bodies (+ boots) + 10 joints |
| `rider_mesh_builder.gd` | `RiderMeshBuilder`: the body mesh (two LODs), the colour kits, the material |

Tests: `tests/rider_logic_test.gd` (fake bikes, ~500 checks),
`tests/rider_body_test.gd` (the body: parts and proportions, joint limits
over a sweep of everything, response to braking / throttle / lean / jumps,
frame-rate independence, a 60 s ride with crash, ragdoll and re-seat, cost),
`tests/rider_ride_test.tscn` (real bike in the testbed), and three scenes
that need a display: `tests/rider_body_shots.tscn` (three views of each
riding situation, close-ups of hands and feet, a remote rider near and far),
`tests/rider_pose_shots.tscn` (contact sheets of every pose),
`tests/feel_stance_shots.tscn` (three views of every wheelie and grind
stance; `tests/feel_stance_shots.sh` runs it on a private virtual compositor
and writes `build/feel_shots/stance_<id>.png` / `grind_<stance>.png`) and
`tests/rider_render_check.tscn` (kicker jump + bail in the testbed).

```
tools/godot --headless --path game --import
tools/godot --headless --path game -s res://tests/rider_logic_test.gd
tools/godot --headless --path game -s res://tests/rider_body_test.gd
tools/godot --path game res://tests/rider_body_shots.tscn -- --out=../build/rider_shots [--preset=0..3] [--kit=0..5] [--tag=name]
tools/godot --headless --path game --fixed-fps 120 res://tests/rider_ride_test.tscn
tools/godot --path game res://tests/rider_pose_shots.tscn -- --out=/tmp/shots [--preset=0..3]
```

## Hook-up

The rig is a child of the bike with an identity transform; it finds the bike
itself (its parent, else `bike_path`, else group `player_bike`).

```gdscript
# game/bike/player_bike.gd, end of _ready():
var rig := RiderRig.new()
rig.name = "RiderRig"
add_child(rig)
```

or as a node in `player_bike.tscn`:

```
[ext_resource type="Script" path="res://rider/rider_rig.gd" id="2_rider"]
[node name="RiderRig" type="Node3D" parent="."]
script = ExtResource("2_rider")
```

* **Old placeholder rider**: the rig hides `Visual*/Rider` on its own
  (`hide_bike_placeholder`, polled twice a second, so it can flash for up to
  0.5 s after `rebuild()`). Cleaner: do not build it - in
  `PlayerBike._build_visuals()` wrap the "Rider: torso + head" block in
  `if get_node_or_null(^"RiderRig") == null:` and guard the
  `_rider.position = ...` line in `_update_visuals()` with `if _rider != null:`.
* **After `rebuild()` / a preset or garage change**: call
  `rig.rebuild_mounts()` (the rig also notices a changed front-axle rest
  position by itself within 0.5 s).
* **Reset**: after `bike.reset_bike(xf)` / `clear_crash()` call
  `rig.recover()`. In `Testbed.reset_bike()`:
  `var rider := get_tree().get_first_node_in_group(&"player_rider"); if rider != null: rider.recover()`.
  Not strictly needed: with `auto_recover` (default) the rig re-seats the
  rider when telemetry `crashed` goes false, when the bike teleports more
  than 3 m in a tick, or - after a bail the bike did not register as a crash -
  1.2 s after the ragdoll settled.
* **Input**: `RiderInput` finds the rig through the group; nothing to wire.
* **Bars**: `PlayerBike` draws the handlebar as part of the fork node, which
  follows the front *axle*, so the drawn bar dives with the fork. The rig
  detects that (`Visual*/Fork` exists and no `Visual*/Bars`) and lets the grips
  follow the axle so the hands stay on what is drawn. When the bar becomes
  its own chassis-fixed node, name it `Bars` (or set
  `RiderMounts.grips_follow_front_axle = false`) and the hands stay with the
  chassis, as on a real bike.

Contract (`docs/PHASE2_CONTRACTS.md`): `get_trick_state()`, signals
`trick_started`, `trick_completed(trick, hold_time, extension)`,
`bailed(reason)` with `&"landed_mid_trick"` / `&"crash"`. Extra: 
`sketchy_landing(trick, extension)`, `ragdoll_started`, `ragdoll_settled`.
`get_trick_state()` returns the same Dictionary instance each call (no
per-frame allocation): read it, do not keep or modify it.

## Rig structure

Bones (real `Skeleton3D`, 19 bones, parents first):

```
pelvis
├─ spine ─ chest ─ neck ─ head
│            ├─ upper_arm_l ─ lower_arm_l ─ hand_l ─ fingers_l
│            └─ upper_arm_r ─ lower_arm_r ─ hand_r ─ fingers_r
├─ upper_leg_l ─ lower_leg_l ─ foot_l
└─ upper_leg_r ─ lower_leg_r ─ foot_r
```

`fingers_*` are optional in a replacement skeleton (`FIRST_OPTIONAL_BONE`).

### The body

1.78 m standing (`rider_height` scales everything): hip joints at 0.945 m,
thigh 0.43, shin 0.43, upper arm 0.31, forearm 0.26, hips 0.18 wide,
shoulders 0.38, torso (hip to shoulder) 0.485. One skinned `ArrayMesh` per
LOD, one surface, one shared `ShaderMaterial` (vertex colour = albedo, vertex
alpha = roughness), so a rider is one draw call:

| | triangles | shown |
|---|---|---|
| LOD 0 (`Body`) | 3804 | up to `lod_distance` (22 m) |
| LOD 1 (`BodyFar`) | 1232 | beyond it (2 m hysteresis) |

Every limb is a lofted tube of rounded rings that runs *through* its joint
with a blended ring at the joint (two bones per vertex), with a ball at the
shoulder and hip, so elbows, knees, shoulders and hips stay closed at any
bend. Parts: MX helmet with peak, chin bar and a dark visor; neck; jersey
(chest, abdomen) with flank panels; pants (pelvis, thighs, shins) with knee
guards; elbow guards; gloves with cuff, knuckle guard, thumb and a separate
finger block (it curls round the grip, and opens over the brake lever);
tall boots with a sole. No logos or brand marks.

Colours: `kit_preset` picks one of `RiderMeshBuilder.KITS` (Cobalt, Ember,
Lime, Sand, Violet, Slate: jersey, accent, pants, gloves, boots, helmet,
visor); `kit_preset = -1` uses the four `*_color` exports instead;
`set_kit(i)` switches at run time. Meshes are cached per (scale, kit, LOD),
so riders in the same kit share one mesh. Other players' riders take a kit
from their `entity_id` unless one was set.

Solve order per physics tick (all in the bike body frame, +X right, +Y up,
-Z forward, origin = centre of mass):

1. **What the bike does**: the frame's specific force minus 1 g (from the
   change of `linear_velocity`, in bike axes, clipped and low-passed over
   25 ms) and its angular acceleration. Zero when cruising, `(0, -g, 0)` in
   free fall, forward under braking, up in a compression or a banked corner.
2. **What the rider does**: `steer`, `throttle`, `front_brake`,
   `rear_brake`, `body_lat`, `body_fore` are read from the bike when it has
   them (`EBikeBody3D` does: they are what `RiderInput` wrote this tick).
   Bikes without them (AI, other players) get an estimate: throttle / brake
   from the fore-aft acceleration (or the proxy's replicated `throttle`),
   lean and weight from the replicated `rider_offset`, steer from the steer
   angle. `get_control_state()` returns what was used.
3. **Body dynamics** (`RiderBodyDynamics`, see below) turn 1 into a pelvis
   offset, torso pitch / roll and head lag.
4. **Pelvis** = seat + stand-up offset + telemetry `rider_offset` x
   `shift_visual_gain` (so the visible weight shift is the one the sim
   applied) + hang-off + the dynamics' offset + the trick's `pelvis_offset`.
   "Standing" blends in when airborne, on rough ground (suspension
   velocity), on loose surfaces at speed, when the rider shifts fore/aft or
   crouches; it blends out for leg-out.
5. **Torso** pitch / roll / yaw: forward lean (seated 0.36 rad, standing
   0.68), more when weight is forward and in a wheelie, plus the dynamics;
   roll leans *with* the bike on asphalt and stays upright (bike leaned
   under the rider) on dirt. **Hang-off**: lean input moves hips and
   shoulders to the inside, scaled by lean angle and speed (`hang_off`), the
   inside knee opens; a fresh steering input shows as a push of the
   shoulders before the bike has leaned (countersteer). Spread over pelvis,
   spine and chest.
6. **Reach**: the pelvis is moved until every limb that is holding on is
   within its joint range: not straighter than `max_limb_stretch` (elbows /
   knees stop at ~154 degrees) and not folded past `min_arm_fold` /
   `min_leg_fold`. A limb that is letting go stops pulling gradually.
7. **Arms / legs**: `TwoBoneIK`, wrists to the steered grips (the grips turn
   about `steer_axis` by `bike.get_steer_angle()`), ankles to the pegs;
   elbows out, knees forward-out. The bend direction of each elbow / knee
   swings at no more than `joint_swing_rate` rad/s, so it cannot flip.
   Trick limbs follow a quadratic Bezier from their mount to the trick
   target (`limb_via` bulges the path).
8. **Hands**: the right wrist rolls about the bar with the throttle
   (`throttle_wrist_roll`), the fingers of each hand open from the grip onto
   the lever with that hand's brake.
9. **Head**: stays `head_level` (75 %) level against the bike's lean and
   pitch, yaws into the turn (lean + steer), lags the torso (its own
   spring), within neck limits.
10. Bone poses are written as rotations relative to the parent (plus the
    pelvis position).

### Body dynamics

`RiderBodyDynamics` is five damped oscillators `x'' + 2 z w x' + w^2 x =
w^2 * target`, where the target is `-gain * acceleration`: the body is a mass
on the legs / arms / spine, pushed by the bike. Each is integrated with the
exact transition matrix for the tick's `dt` (computed once per `dt`), so the
motion is the same at 60, 120 or 240 Hz and stable at any step (tested).

| Spring | Driven by | Hz / damping | Gain | Limit |
|---|---|---|---|---|
| pelvis up-down, standing | vertical accel | 2.3 / 0.50 | 4.8 mm per m/s^2 | -0.20 .. +0.09 m |
| pelvis up-down, seated | vertical accel | 5.0 / 0.75 | 1.2 mm per m/s^2 | -0.022 .. +0.06 m |
| pelvis fore-aft slide | fore-aft accel | 2.6 / 0.75 | 3.0 (seated) / 6.5 (standing) mm per m/s^2 | 0.09 m |
| torso pitch / roll | fore-aft / lateral accel + angular accel | 1.9 / 0.55 | 0.024 / 0.018 rad per m/s^2 | 0.36 / 0.30 rad |
| head pitch / roll (lag) | same | 2.8 / 0.45 | 0.012 rad per m/s^2 | 0.30 rad |

So: 8 m/s^2 of braking pitches the chest ~0.22 rad forward, slides the hips
2.4 cm forward and bends the elbows ~20 degrees; 6 m/s^2 of drive does the
opposite (-0.16 rad, elbows +18 degrees); in free fall the standing rider
rises 4.6 cm off the bike; a 40 m/s^2 landing sinks the pelvis 12.5 cm into
the legs; in a coordinated corner the force is along the bike's up axis, so
the rider is pressed down, not thrown sideways.

Where to tune: the fields of `RiderBodyDynamics` (`rig.get_dynamics()`) for
each spring; on the rig `dynamics_gain` (all of it, 0 = off), `hang_off`,
`input_response` (control-driven posture), `throttle_wrist_roll`,
`joint_swing_rate`, `max_limb_stretch`, `min_arm_fold`, `min_leg_fold`,
`head_level`, `shift_visual_gain`.

Teleports (more than 3 m in a tick), re-seats and re-binds reset every
velocity history, so nothing lurches. Weight shift and leg-out are low-passed
over 30 ms before posing, lean input twice, so a reversal changes the body's
velocity gradually.

### Other players' riders

`NetWorldView` adds a `RiderRig` to every `RemoteBikeProxy` (group
`remote_bikes`). The rig needs nothing beyond what is already replicated:
the proxy's interpolated transform and velocities (-> the same body
dynamics, over an 80 ms low-pass because velocity arrives in steps),
`rider_offset`, `throttle`, lean / pitch / steer angle, the trick and
leg-out state. Brake fingers and lean input are estimates there. Beyond
`remote_full_rate_distance` (30 m) from the camera the rig solves every 3rd
tick, beyond three times that every 8th.

### Swapping in a real character

Set `skeleton_path` to a `Skeleton3D` below the rig (e.g. an instanced glTF
character). Requirements:

* bones named as above (extra bones - fingers, clavicles, twist bones - are
  fine; a bone between two driven bones is treated as rigidly attached to
  the driven parent);
* rest pose standing upright, **facing -Z**, Y up, arms in an A- or T-pose,
  no scale on bones (rotate the model node 180 degrees if it faces +Z, the
  glTF default);
* 1 unit = 1 m.

Nothing depends on bone roll or bone-local axes: every bone is posed as a
skeleton-space rotation *from its rest pose* (rest direction -> solved
direction, plus a per-bone-class "hint": backward for spine and arms = where
the elbow points, forward for legs = where the knee points, up for feet).
Bone lengths are read from the rest pose, poses scale with leg length. The
placeholder mesh is simply not built. Hands are posed palms-down on the
grips; fingers are not animated.

## Mounts

`RiderMounts` (bike frame, steering straight): `grip_left/right`,
`peg_left/right`, `seat`, `tail_grab`, `steer_pivot`, `steer_axis`,
`grips_follow_front_axle`. With `RiderRig.mounts` empty they come from
`RiderMounts.from_bike()`: bar clamp 0.83 m up the steering axis from the
front axle (matching `PlayerBike`'s fork), grips 0.31 m either side; pegs at
rear-axle height + 0.24 wheel radii, 8 % of the wheelbase behind the CoM;
seat at least 0.46 m above the pegs; tail grab at 40 % of the wheelbase
behind the CoM. For a modelled bike, save a `RiderMounts` `.tres` and assign
it.

## Tricks

Air only: a request stays pending while its input is held and starts once
the bike has been airborne for 0.12 s (`TrickController.min_air_time`).
`TrickDef.allow_grounded` exists per trick (false for all seven). Leg-out is
the any-time "foot off" (ground only).

A started trick goes to full extension and is held for `min_hold` even on a
tap (`TrickController.commit_on_tap`, default on; off = releasing turns
around immediately and `trick_completed` reports the peak extension).
Releasing starts the return, which takes `return_time`.

| id | limbs off | extend / min hold / return (s) | shortest clean (s) | difficulty | controller (with R1 / RB held) | keyboard (with Ctrl) |
|---|---|---|---|---|---|---|
| `one_footer` | 1 foot | 0.20 / 0.12 / 0.24 | 0.56 | 1 | Cross / A | 1 |
| `no_footer` | 2 feet | 0.24 / 0.14 / 0.30 | 0.68 | 2 | Square / X | 2 |
| `can_can` | 1 foot (over the seat, forward) | 0.32 / 0.16 / 0.36 | 0.84 | 3 | Circle / B | 3 |
| `nac_nac` | 1 foot (over the tail, back) | 0.34 / 0.16 / 0.40 | 0.90 | 3 | Triangle / Y | 4 |
| `heel_clicker` | 2 feet (around the arms) | 0.38 / 0.18 / 0.44 | 1.00 | 4 | right stick left or right, in the air | 7 |
| `superman` | 2 feet | 0.40 / 0.20 / 0.50 | 1.10 | 4 | right stick up | 5 |
| `seat_grab` | 2 feet + 1 hand | 0.46 / 0.22 / 0.56 | 1.24 | 5 | right stick down | 6 |
| leg-out (manual) | inside leg | ~0.22 out / ~0.29 in | - | - | right stick left / right, on the ground | Z / X |

One-sided tricks use the right limb; holding the steering left when the
trick is pressed gives the mirrored (left) variant
(`request_trick(id, mirror)`).

While the modifier is held the right stick and the crouch button do not
reach the bike (body weight returns to centre - no blend: a stick flick for
a trick must not throw the rider's weight around mid-air). The trick press
has to happen *while* the modifier is down. `next_bike` moved from
Triangle / Y to L3 because Y is now a trick button.

Actions (all in `tools/gen_input_map.gd`, remappable through `InputMap`):
`trick_one_footer`, `trick_no_footer`, `trick_can_can`, `trick_nac_nac`,
`trick_superman`, `trick_seat_grab`, `trick_heel_clicker`, `leg_out_left`,
`leg_out_right`.

**What the bike is told** (every physics tick, only if the property exists):
`feet_off` = extension x feet off / 2, `hands_off` = extension x hands off / 2,
`leg_out` = -1..1 (+ = right). During a ragdoll: 1, 1, 0.

**Landing**: on the tick telemetry `airborne` goes false,
* extension >= 0.35 (`bail_extension`): `bailed(&"landed_mid_trick")`, the
  rider is thrown off (ragdoll) - `bail_on_bad_landing = false` keeps them on;
* 0 < extension < 0.35: `sketchy_landing`, the limbs snap back 2.5x faster,
  `trick_completed` still fires; the core saw the non-zero `feet_off`.

`TrickDef` poses: per limb an anchor (own mount, pelvis, bars midpoint, tail
grab, seat) + offset in bike axes for the ankle / wrist, an optional path
bulge, plus pelvis offset, torso pitch / yaw / roll, head yaw and knee flare.
Authored for a 1.78 m rider, right-hand variant.

**Arcade peg snap.** In Arcade handling a trick that is still out when the
ground comes up is put away for the player: every tick of an active trick the
rig looks `peg_snap_lead` (0.30 s) ahead - one ray per wheel from the bottom
of the tyre along the ballistic chord of the present velocity
(`predict_touchdown()`, mask `peg_snap_mask`) - and on a hit calls
`TrickController.snap_back(time_to_ground - peg_snap_margin)`: the held input
is dropped and the limbs return fast enough to be on the bike
`peg_snap_margin` (0.13 s) before the touchdown, never slower than the
trick's own return. `peg_snapped(trick, time_to_ground)` fires once,
`trick_completed` follows as usual, so the trick scores and nothing bails.
`peg_snap_mode`: -1 automatic (the scene's `HandlingControl` when there is
one, else the bike's own `assist` section: Arcade only), 0 never, 1 always.
Realistic never snaps: holding a superman into the ground still bails.
`touchdown_probe` (a `Callable` returning seconds) replaces the rays in tests.

**Limb state** (`get_limb_state()`): per hand and per foot whether it is on
its grip / peg, measured on the solved pose - the distance from the wrist /
ankle to where it sits when holding on, against `limb_on_distance` (5 cm).
Keys `left_foot_on`, `right_foot_on`, `left_hand_on`, `right_hand_on`
(bool), `feet_on`, `hands_on` (0..2) and the four distances `*_dist` (m). A
one-footer reads `feet_on == 1` with the side, a no-footer 0, a seat grab 0
feet / 1 hand, a leg out in a corner or a dragging foot 1; in a ragdoll
everything is off. Computed when asked, into a reused Dictionary.
`get_trick_state()` (the detector's contract) is unchanged.

## Wheelie stances

Five poses for the front-wheel-up part of a ride, as `StanceDef` resources in
`StanceLibrary` (same pose data as a trick, plus what the bike is told).
`request_stance(id, mirror) -> bool` starts one; it is refused (false) when
the id is unknown, the rider is ragdolled, an air trick is active or the bike
is not in a wheelie: rear wheel on the ground, front wheel off it, pitch
above `stance_min_pitch` (0.07 rad). `RiderInput` already routes the
`stance_*` actions here (modifier + 1-4, front wheel up).

| id | pose | limbs off | bike `feet_off` | CoM shift (x right, y up, z back; m) | extend / min hold / return (s) |
|---|---|---|---|---|---|
| `foot_drag` | seated low, one boot flat on the ground beside the rear wheel | 1 foot | 0.5 | (0.02, -0.03, 0.03) | 0.26 / 0.30 / 0.28 |
| `knee_knock` | one knee up on the rear of the seat, the other foot on its peg | 1 foot | 0.5 | (-0.02, 0.05, 0) | 0.30 / 0.30 / 0.32 |
| `knee_to_knee_hop` | both knees on the seat, a 9 cm hop at the top | 2 feet | 0.8 | (0, 0.07, 0) | 0.30 / 0.35 / 0.34 |
| `side_saddle` | both legs on one side, torso twisted back to the bars | 2 feet | 0.9 | (0.06, 0, 0) | 0.40 / 0.35 / 0.42 |
| `seat_stander` | crouched with both feet on the seat, hands on the bars | 2 feet | 0.7 | (0, 0.08, 0.04) | 0.42 / 0.40 / 0.44 |

One-sided stances use the right side; `mirror` flips the pose and the x of
the shift. Hands never leave the bars. Interpretation of the two knee
stances (the design only names them): a knee on the seat, then both.

* **Life cycle** (`StanceController`): entering -> held -> exiting. A tap
  still shows the stance for `min_hold` (`commit_on_tap`). It ends on
  `release_stance()`, on a second request of the same id (toggle), when
  another stance is requested (the old one returns, then the new one
  starts), `wheelie_grace` (0.15 s) after the front wheel comes down (a
  bounce shorter than that is forgiven), at once and twice as fast when the
  bike leaves the ground, and immediately on a crash / bail / `recover()`.
  The knee knock tapped twice is what `RiderInput` sends as `knee_knock`
  then `knee_to_knee_hop`: the second replaces the first.
* **Signals**: `stance_started(id, mirror)`,
  `stance_ended(id, hold_time, reason)` with reason `released`,
  `wheelie_ended`, `switched` or `reset`.
* **State** for the scorer / HUD: `get_stance_state()` ->
  `{ id, mirror, phase (0 idle, 1 entering, 2 held, 3 exiting), extension,
  hold_time, time, feet_off, hands_off, com_offset }` (reused Dictionary).
* **Tricks and stances** exclude each other: a stance is refused while a
  trick is active; a trick requested during a stance waits until the limbs
  are back (the stance lets go the moment the bike is airborne).
* **What the bike is told**: `feet_off` = extension x the stance's
  `bike_feet_off` (the larger of trick and stance), and the pose's centre-of
  mass shift through `EBikeBody3D.set_stance_offset(offset)` (body frame,
  +z back; the native side clamps it to 0.15 m per axis and adds it to the
  rider CoM servo target, so telemetry `rider_offset` shows it). Sent only
  when it changes, `Vector3.ZERO` when no stance is on, skipped on a bike
  without the method.
* **Pay**: low. `StuntTuning.style_modifiers` (see `stunts/README.md`,
  "Style") multiplies the wheelie / manual / 12 o'clock seconds ridden in a
  held stance by 1.10 - 1.25.
* **Other players**: `apply_remote_state()` accepts `stance` and
  `stance_mirror` next to the trick keys.

`TrickDef` gained for these: anchor `GROUND` (the ankle is put on the ground
plane under the rear contact point: the dragging foot), `seated` (the pose
keeps its own hip height instead of standing on the pegs) and `feet_flat`.

## Grind stances

On a rail the rig reads the grind controller's `get_grind_state()` (a method
on the bike, a child of the bike, or a node in group `grind_controller` whose
`bike` is this bike) and blends a posture over 0.20 s per stance: `grinding`
switches it, `stance` picks it, the sign of `roll_error_deg` picks the side.
Posture only - feet stay on the pegs, hands on the bars, nothing is told to
the bike:

| stance | posture |
|---|---|
| `fifty_fifty` | centred slight crouch, knees a little out |
| `feeble` | low, hips and shoulders 7 cm and 0.16 rad to the high side of the leaning bike, head down the rail |
| `smith` | tall and upright, slightly to the high side, head turned the other way |

`get_grind_pose_state()` -> `{ grinding, stance, weight (0..1), side (-1..1) }`.
`grind_stances = false` switches the layer off. The offsets are small on
purpose: on a long bike the arms are close to straight already, and larger
ones fought the reach limiter (a pelvis pop in the joint sweep).

## Leg-out

`LegOutController` (see the header of `leg_out.gd` for the numbers):
automatic on the ground between 2.5 and 24 m/s - loose surfaces (gravel,
mud, sand, grass) from 16 degrees of lean, hardpack from 21, when the bike is
drifting (> 4 degrees) or the bars are turned (> 3 degrees); on asphalt only
in a real slide (lean > 28, drift > 12 degrees, below 16 m/s). Hysteresis:
it stays out down to 60 % of the threshold. The inside foot goes forward and
out and skims 5 cm above the ground plane taken from the rear wheel's
contact point and normal; the rider sits down and slides forward.
Separately, below 1 m/s a foot is put down beside the bike (visual only,
not reported to the bike; `foot_down_when_stopped`).

## Ragdoll

On the bike's `crashed` signal (or telemetry `crashed`), on a landing bail,
or `rig.bail(reason)`: 11 `RigidBody3D` capsules sized like the body
(pelvis, chest, head, 2 x upper/lower arm, 2 x upper/lower leg, the lower
legs with a second capsule for the boot; the spec's rider mass, 78 kg by
default, split by standard segment fractions: head 8.1 %, trunk 49.7 %, each
arm 5.0 %, each leg 16.1 %) joined by 6 `ConeTwistJoint3D` (spine, neck,
shoulders, hips) and 4 limited `HingeJoint3D` (elbows, knees; limits offset
by the bend the joint already has, because Jolt takes the spawn pose as
zero). Each body starts with the bike's linear + angular velocity plus its
own limb velocity from the last tick (capped) plus `bail_pop_velocity`.
Bodies are on layer 3 (`ragdoll_layer` = 4) and collide with layer 1 only:
not with the bike (layer 2) and not with each other. CCD is on.

The skeleton is not hidden: while ragdolled it is switched to world space
(`top_level`, the node itself follows the pelvis so culling and the LOD
ranges keep working) and posed from the bodies, so a replacement character
ragdolls too. `ragdoll_settled` fires when the fastest body has been below
0.3 m/s for 0.5 s (or Jolt put them to sleep); 1.5 s later the bodies are
frozen (static) and cost nothing. `recover()` frees the bodies and re-seats
the rider: when the body lies within `recover_blend_radius` (2.5 m) of the
bike the pose blends from where it lay onto the bike over
`recover_blend_time` (0.45 s, `is_reseating()`), else it snaps. A landing
bail with the ragdoll switched off blends the limbs back over 0.3 s.

## Performance

Measured headless on the target mini PC (GDScript, 120 Hz physics):

* rig tick (telemetry + control read, body dynamics, trick + leg-out logic,
  full pose solve, 19 bone writes), best of 12 runs of 960 ticks: ~42 us for
  the local rider (the old 17-bone rig without dynamics: ~29 us measured the
  same way); a single run on a busy machine reads 50-65 us;
* other players' riders: ~42 us within 30 m of the camera, ~14 us per tick
  beyond (every 3rd tick), ~6 us beyond 90 m (every 8th);
* 3804 triangles (LOD 0) / 1232 (LOD 1), one draw call per rider;
* no per-tick allocations in the solve (one shared `TwoBoneIK`, preallocated
  arrays, the contract Dictionary is reused); the only per-tick Dictionary is
  the bike's own `get_telemetry()`;
* one skinned mesh / one draw call / one material; no `BoneAttachment3D`;
* ragdoll: 11 bodies + 10 joints only while bailed, frozen after settling.

## Verified / not verified

Verified by tests: solver accuracy, timings, contract, limb counts, bail
rules, leg-out rule (also against the real bike on gravel / hardpack /
asphalt), hands within 3 mm of the grips through +-40 degrees of steering
(measured on the skeleton's own global poses), ragdoll body count, mass,
velocity inheritance, settling, cleanup; with the real bike: a clean
one-footer off the kicker, a superman held into the landing (bail +
ragdoll), a loop-out crash (ragdoll, automatic recover).

Stances, peg snap and limb state: `rider_logic_test.gd` covers the stance
state machine (refusals, tap, release, toggle, switch, knee tap-tap, wheelie
end with grace, airborne, reset, mirror), every stance on the rig in both
variants (pose landmarks, limb state, `feet_off`, the offset sent and
cleared, crash, a trick waiting for a stance), one-footer / no-footer / seat
grab / leg-out told apart from the limbs, the peg snap in the four
mode x handling combinations and the ray predictor against a floor, and the
three grind postures. `rider_body_test.gd` runs all eight stances through
the joint sweep. `rider_ride_test.tscn`, real bike: the superman held into
the kicker landing snaps back and completes in Arcade (0.29 s before the
ground) and bails in Realistic; a balance-point wheelie with all five
stances in turn - limbs, `feet_off`, `get_stance_offset()` as sent, zero
afterwards, no crash.

Also by `rider_body_test.gd`: every body part has a bone and skin, segment
lengths in adult ranges, both LODs within budget; over a 40 s sweep of lean,
steer, pitch, weight shift, brake, throttle, bumps, jumps, all seven tricks,
the five wheelie and three grind stances, leg-out and stops on three bike
geometries: elbows 34..154 degrees, knees
47..154, none bent the wrong way, no joint step above 0.11 m per tick and no
change of step above 5.2 cm (a knee, when the swing limiter engages); the
response numbers quoted above; 60 / 120 / 240 Hz give the same motion; 60 s
ride with crash, ragdoll and re-seat stays finite and bounded.

Looked at in screenshots (virtual compositor, two placeholder bikes of 1.16
and 1.485 m wheelbase): seated, braking, accelerating, wheelie, full lean,
airborne, landing, tricks, foot-down, standing on dirt, ragdoll, re-seat,
a remote rider near and far (LOD 1), close-ups of hands and boots.
They read as the intended poses.

Not verified:

* the stances in motion and in play: they were looked at as still frames on
  a posed proxy bike (`build/feel_shots/`), not on the garage bikes and not
  moving; whether the 2-8 cm CoM shifts *feel* like anything on the balance
  point is untested - the ride test only shows the wheelie survives them
  under a PD throttle / brake controller;
* the peg snap's lead on steep landings and on moving ground (the ray sees
  static and moving colliders on `peg_snap_mask`, but only the kicker was
  tried);
* motion quality - nobody has watched it move: trick transitions, the
  body springs over whoops, head motion, leg-out timing in real corners;
  the spring rates and gains are by calculation and still frames;
* the re-seat blend passes the body through the bike when it lay in front
  of it (0.45 s);
* full lean with full lean input is a deep hang-off (hips 0.2 m, shoulders
  0.3 m inside); `hang_off` scales it;
* pose tuning beyond "reads correctly" (the legs pass close to the bike in
  can-can / nac-nac, limbs can clip the placeholder bike and each other);
* the trick input on a real controller (no pad attached): thresholds, how
  the stick flicks feel, the mapping itself. Only exercised through
  `Input.action_press()`;
* how much `feet_off` / `hands_off` / `leg_out` change the handling (the
  core has them now and the ride test sees a held trick bail with
  `feet_off` 1.0; the size of the softer effects was not measured here);
* a replacement character through `skeleton_path` (the code path exists and
  is exercised by the placeholder, but no imported skeleton was tried);
* ragdoll joint limits by eye (they hold and nothing explodes; whether the
  tumble looks natural is untested).

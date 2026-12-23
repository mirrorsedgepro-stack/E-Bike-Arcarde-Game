# Rider (`res://rider`)

Procedural, physically coupled rider for the player bike: a `Skeleton3D` posed
every physics tick with analytic two-bone IK from the bike's telemetry, the
freestyle trick system, leg-out cornering and a ragdoll bail. No imported
assets; everything is built in code.

| File | What |
|---|---|
| `rider_rig.gd` | `RiderRig` (Node3D, group `player_rider`): skeleton, pose solve, trick/leg-out/ragdoll glue, writes `feet_off` / `hands_off` / `leg_out` to the bike |
| `two_bone_ik.gd` | `TwoBoneIK`: closed-form two-bone solver, pole direction, allocation-free |
| `rider_mounts.gd` | `RiderMounts` resource: grips, pegs, seat, tail grab, steering axis |
| `trick_def.gd` | `TrickDef` resource: one trick as data |
| `trick_library.gd` | `TrickLibrary`: the seven default tricks, `register()` for more |
| `trick_controller.gd` | `TrickController`: the state machine (no scene access) |
| `leg_out.gd` | `LegOutController`: when the inside leg comes out, foot-down at a stop |
| `rider_ragdoll.gd` | `RiderRagdoll`: 11 capsule bodies + 10 joints |
| `rider_mesh_builder.gd` | `RiderMeshBuilder`: the placeholder's single skinned mesh |

Tests: `tests/rider_logic_test.gd` (fake bikes, ~500 checks),
`tests/rider_ride_test.tscn` (real bike in the testbed), and two scenes that
need a display: `tests/rider_pose_shots.tscn` (contact sheets of every pose)
and `tests/rider_render_check.tscn` (kicker jump + bail in the testbed).

```
tools/godot --headless --path game --import
tools/godot --headless --path game -s res://tests/rider_logic_test.gd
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

Bones (real `Skeleton3D`, 17 bones, parents first):

```
pelvis
├─ spine ─ chest ─ neck ─ head
│            ├─ upper_arm_l ─ lower_arm_l ─ hand_l
│            └─ upper_arm_r ─ lower_arm_r ─ hand_r
├─ upper_leg_l ─ lower_leg_l ─ foot_l
└─ upper_leg_r ─ lower_leg_r ─ foot_r
```

Placeholder proportions: 1.78 m standing (`rider_height` scales everything),
thigh 0.42, shin 0.395, upper arm 0.30, forearm 0.27, hips 0.18 wide,
shoulders 0.38. The body is one rigid-skinned `ArrayMesh` (one surface, one
draw call, ~2 k vertices, vertex colours): MX helmet with peak, chin bar
and goggles, jersey with chest plate, elbow/knee guards, gloves, boots.

Solve order per physics tick (all in the bike body frame, +X right, +Y up,
-Z forward, origin = centre of mass):

1. **Pelvis** = seat + stand-up offset + telemetry `rider_offset` x
   `shift_visual_gain` + a vertical spring (`bob_*`) driven by the bike's
   acceleration along its up axis (the pelvis lags the bike over whoops and
   sinks on landings) + the trick's `pelvis_offset`.
   "Standing" blends in when airborne, on rough ground (suspension
   velocity), on loose surfaces at speed, when the rider shifts fore/aft or
   crouches; it blends out for leg-out.
2. **Torso** pitch / roll / yaw: forward lean (seated 0.36 rad, standing
   0.68), more when weight is forward, in a wheelie and under acceleration;
   roll leans *with* the bike on asphalt and stays upright (bike leaned under
   the rider) on dirt; spread over pelvis, spine and chest.
3. **Reach**: the pelvis is pulled toward the pegs, then the grips, until
   every limb that is holding on can reach (hands win).
4. **Arms / legs**: `TwoBoneIK`, wrists to the steered grips (the grips turn
   about `steer_axis` by `bike.get_steer_angle()`), ankles to the pegs;
   elbows out, knees forward-out. Trick limbs follow a quadratic Bezier from
   their mount to the trick target (`limb_via` bulges the path).
5. **Head**: stays `head_level` (75 %) level against the bike's lean and
   pitch, yaws into the turn (lean + steer), within neck limits.
6. Bone poses are written as rotations relative to the parent (plus the
   pelvis position).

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
or `rig.bail(reason)`: 11 `RigidBody3D` capsules (pelvis, chest, head,
2 x upper/lower arm, 2 x upper/lower leg; mass split of the spec's rider
mass, 78 kg by default) joined by 6 `ConeTwistJoint3D` (spine, neck,
shoulders, hips) and 4 limited `HingeJoint3D` (elbows, knees; limits offset
by the bend the joint already has, because Jolt takes the spawn pose as
zero). Each body starts with the bike's linear + angular velocity plus its
own limb velocity from the last tick (capped) plus `bail_pop_velocity`.
Bodies are on layer 3 (`ragdoll_layer` = 4) and collide with layer 1 only:
not with the bike (layer 2) and not with each other. CCD is on.

The skeleton is not hidden: while ragdolled it is switched to world space
(`top_level`) and posed from the bodies, so a replacement character
ragdolls too. `ragdoll_settled` fires when the fastest body has been below
0.3 m/s for 0.5 s (or Jolt put them to sleep); 1.5 s later the bodies are
frozen (static) and cost nothing. `recover()` frees the bodies and re-seats
the rider.

## Performance

Measured headless on the target mini PC (GDScript, 120 Hz physics):

* rig tick (telemetry read, trick + leg-out logic, full pose solve, 17 bone
  writes): ~37 us riding, ~41 us mid-trick = ~0.5 % of a 60 FPS frame;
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

Looked at in screenshots (virtual compositor, placeholder bike): seated,
standing, wheelie, cornering, leg-out, all seven tricks, foot-down, ragdoll.
They read as the intended poses.

Not verified:

* motion quality - nobody has watched it move: trick transitions, the
  pelvis spring over whoops, head motion, leg-out timing in real corners;
* pose tuning beyond "reads correctly" (the legs pass close to the bike in
  can-can / nac-nac, limbs can clip the placeholder bike and each other);
* the trick input on a real controller (no pad attached): thresholds, how
  the stick flicks feel, the mapping itself. Only exercised through
  `Input.action_press()`;
* the effect of `feet_off` / `hands_off` / `leg_out` on the physics: the core
  did not have those properties when this was written, so they were only
  written to fake bikes;
* a replacement character through `skeleton_path` (the code path exists and
  is exercised by the placeholder, but no imported skeleton was tried);
* ragdoll joint limits by eye (they hold and nothing explodes; whether the
  tumble looks natural is untested).

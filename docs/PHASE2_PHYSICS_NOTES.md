# Phase 2 physics notes (core v2 + binding)

What changed in `native/core`, `native/gdextension` and the tests for Phase 2
(stunts), the tuning constants behind it, and what the game side should know.
All constants named `k...` live at the top of `native/core/src/bike_sim.cpp`.
Numbers quoted here are printed by `ebike_core_tests` (sections `[m]`..`[p]`).

## 1. New rider inputs

`BikeInput` (core) / `EBikeBody3D` properties (Godot): `feet_off` 0..1,
`hands_off` 0..1, `leg_out` -1..1 (+ = right leg, same sign as `steer`).
In Godot they are separate properties plus `set_trick_input(feet_off,
hands_off, leg_out = 0)`. `set_input(...)` is unchanged and does not touch
them. Values are clamped; they persist until written again.

### feet_off

| Effect | Constant | At feet_off = 1 |
|---|---|---|
| crouch / preload authority | `kFeetOffCrouch` 0.85 | preload hop load swing 2260 N -> 609 N |
| fore/aft body authority | `kFeetOffFore` 0.60 | 40 % left |
| lateral body authority | `kFeetOffLat` 0.40 | 60 % left |
| leg damping (landings) | `kFeetOffLegDamp` 0.70 | 30 % left |
| balance-assist authority | `kFeetOffBalance` 0.30 | 70 % left (on the ground, at speed) |

### hands_off

Rider steering torque (lean controller, low-speed balance, steering damping)
is scaled by `1 - hands_off`. At 1 the bars are free: only trail and gyro
steer the bike. At 40 km/h it rides straight indefinitely and the stick does
nothing (lean 26.8 deg hands on, 23.7 deg at 0.5, 0.0 deg at 1.0). At walking
speed a no-hands bike falls over, as it should. Fore/aft body authority drops
by `kHandsOffFore` 0.50.

### Trick landings (the part the game must get right)

A touchdown after at least `kTrickMinFlight` = 0.25 s of air is a trick
landing. For each wheel's first contact, with closing speed `c` (m/s, the
same quantity reported as `landing_impact`):

* **Kick.** `k = max(smoothstep(0.30, 0.90, feet_off), 0.6 * smoothstep(0.30,
  0.90, hands_off))`. The bike gets a roll-rate impulse `kTrickRollKick` 0.45
  x k x c rad/s (direction: the way it is already leaning/rolling, else
  leg_out / body_lat, else right; deterministic) and a nose-down pitch
  impulse `kTrickPitchKick` 0.07 x k x c. Below 0.3 there is no kick.
* **Bail.** Above `kBailLevel` 0.5 a hard enough contact is a crash with
  `CrashReason::TrickBail` (= 6, Godot `CRASH_TRICK_BAIL`):

| limb state | impact that bails |
|---|---|
| feet_off 0.5 -> 1.0 | 7.0 -> 4.5 m/s (linear) |
| hands_off 0.5 -> 1.0 | 4.0 -> 2.0 m/s (linear) |
| both above 0.5 | 0.7 x the lower of the two |

The limb state is sampled at the moment each wheel touches (within 0.30 s of
the first contact), so getting back on the bike before touchdown is a clean
landing, and letting go right after the first wheel is down can still bail on
the second.

Measured on the light e-moto off a 3 m kicker at 30 km/h onto flat ground
(air 0.33 s; rear touches at ~2.8 m/s, the front slaps down at ~5.2-5.7 m/s):

| input at touchdown | result |
|---|---|
| clean | lands, no roll disturbance |
| feet_off 0.4 | lands, 0.6 deg wobble |
| feet_off 0.6 | lands, 1.2 rad/s roll kick, 4.6 deg wobble, recovers |
| feet_off 1.0 | TrickBail on the front slap (5.7 m/s > 4.5) |
| hands_off 0.4 | lands |
| hands_off 1.0 | TrickBail at first contact (2.8 m/s > 2.0) |
| feet + hands 1.0 | TrickBail at first contact |
| either, back on 0.15 s before touchdown | clean landing |

**Guidance for the trick/rig code**

* `landing_impact` on a flat landing is dominated by the second wheel coming
  down. Typical values: small kicker 5-6 m/s, big jump to flat 6-8 m/s (a
  drop of height h arrives at about `sqrt(2 g h)`: 1 m is ~4.4 m/s). Landing on a down-slope cuts it roughly by
  `cos(slope)` of the vertical speed, so transitions are far more forgiving.
* Fully hands-off (`hands_off` = 1) is never landable from a real jump: the
  rig must have the hands back (< 0.5) before touchdown. Half-off hands
  survive up to 4 m/s.
* Fully feet-off survives up to 4.5 m/s: smooth transitions and small hops
  only. `feet_off` <= 0.5 never bails by itself but wobbles above 0.3.
* Ramp the limb values back down over ~0.1-0.2 s before the expected
  touchdown; use `air_time`, vertical velocity and `ground_time` to time it.
* Flights shorter than 0.25 s never kick or bail (kerbs, whoops, bunny hops),
  so wheelie/stoppie tricks with a foot off are safe.
* `SimConfig::crash_detection = false` disables the bail too (the kick stays).

### leg_out

* Small CoM shift to the inside-front (`kLegShiftLat` 0.030 m, `kLegShiftFore`
  0.045 m at full). The rider trims the bike lean by the equivalent angle
  (`kLegLeanTrim` 1.0), so the cornering balance and the grip margin are
  unchanged: dry asphalt at stick 0.5 corners at 0.350 g vs 0.349 g with the
  bike 1.4 deg more upright.
* Outrigger: when the foot can reach the ground it gives a one-sided righting
  roll torque (spring `kLegK` 2.5 x M g h per rad of lean beyond the balanced
  lean, damping ratio `kLegD` 0.9, capped at `kLegTorqueMax` 0.16 x M g h) and
  yaw-rate damping (`kLegYawDamp` 2.0 1/s). It is weighted by:
  grounded; lean on the same side as the leg between `kLegLeanMin` 10 deg
  (starts) / `kLegLeanFull` 18 deg (full) and `kLegLeanMax` 62 deg; speed
  between `kLegSpeedLo` 2 and `kLegSpeedHi` 28 m/s; low grip (full below
  mu ~0.85, 30 % on dry asphalt); the rear actually sliding.
* Effect (40 km/h, stick 0.8, then the rear broken loose for 0.5-2 s by a
  locked rear brake or full throttle), light e-moto and 20 kW on gravel and
  hardpack: without the leg all six cases end in a low-side, loop-out, spin
  to 90 deg or high-side; with the inside leg out all six hold a 25-35 deg
  drift at 21-31 deg of lean and ride out. The outside leg does nothing.
* Upright it does nothing but trim the lean by ~1.4 deg (8 s straight on
  gravel: no speed change; the heading wanders ~2 m over 86 m).

## 2. Telemetry

New in `BikeTelemetry` / the Godot telemetry Dictionary:

| key | meaning |
|---|---|
| `front_wheel_speed`, `rear_wheel_speed` | tread speed, spin x radius, m/s (signed) |
| `front_brake_fade`, `rear_brake_fade` | 0..0.4 share of brake torque lost to heat |
| `ground_time` | s since the last touchdown (0 while airborne; counts from reset) |
| `landing_count` | +1 per real landing |
| `bottom_out_count` | +1 per bump-stop hit (either wheel, re-arms after 50 ms off the stop) |
| `crash_count` | +1 per crash |
| `ctrl_temp_norm` | controller temperature, 0 at ambient .. 1 at `ctrl_temp_limit` |

Changed meaning:

* `airborne` is debounced: true once both wheels have been unloaded for
  `kAirDebounce` 40 ms, false at the first wheel contact. Wheels skipping
  over a 2 cm kerb at 45 km/h or hopping for ~30 ms over in-phase bumps no
  longer read as flights. `air_time` still counts from the actual lift-off
  (its first non-zero value is ~0.042 s).
* A landing needs >= `kMinFlight` 0.10 s of flight. The other wheel touching
  within `kLandWindow` 0.30 s, and a rebound hop shorter than 0.30 s within
  0.45 s of a landing, belong to the same landing. A crashed bike tumbling
  does not count landings.
* `landing_impact` is the largest contact closing speed of either wheel
  within that landing (it used to be the first wheel only; flat-landing
  values roughly doubled, e.g. 2.8 -> 5.2 m/s on the test kicker). It keeps
  its value until the next landing.
* `motor_temp_norm` is 0 at `SimConfig::ambient_temp` and 1 at
  `motor_temp_limit` (formula unchanged, now documented and tested).
* The counters are monotonic for the life of the sim / the node: they survive
  `reset()` / `reset_bike()`, `clear_crash()` and, in the binding, preset and
  spec changes. Poll them instead of edge-detecting `airborne` / `crashed`.
* `clear_crash()` now clears `crashed` / `crash_reason` in the telemetry
  immediately instead of at the next step.

Binding: the `landed(impact)` and `crashed(reason)` signals are driven by the
counters, so `landed` fires once per real landing. `landed` is emitted on the
tick of the first contact, so its `impact` argument is the first wheel's
closing speed; read `landing_impact` ~0.3 s later (or at the next
`ground_time` > 0.3) for the full value. New methods:
`set_trick_input`, `set_state_of_charge(soc)`, `get_state_of_charge()`.
Spec dictionary wheels gain `rotor_thermal_mass`, `rotor_cooling`,
`brake_fade_temp`.

## 3. Phase-1 findings

### (a) Braking high-side (70 km/h, front 0.6 + rear 0.2)

Reproduced in the core on LightEmoto6kW and Apex60kW (and wet / hardpack)
once the run has any asymmetry (a 0.3 s steer tap while braking; perfectly
symmetric runs do not show it): HighSide at ~1.9 s, ~26 km/h.

Root cause: at 0.6 front lever the light bike decelerates at ~0.72 g with the
stoppie limit at ~0.8 g, so the rear wheel carries 10-20 % of its static
load and even 0.2 rear lever (plus regen) locks it. A locked, unloaded rear
makes almost no side force, so the bike's yaw is undamped. The lean
controller's steer law `delta = L a_c / v^2` assumes both wheels track; with
the rear sliding it is a yaw-rate servo that knows nothing about the slide.
Picking the bike up from a small lean yawed it about the front contact, the
rear stepped out further, the lean reversed, the front load collapsed, the
front locked and the bike high-sided.

Fix (rider model, no artificial forces): "steer into the slide" in the lean
controller. The rear slip angle beyond what ordinary cornering needs
(`kSlideDeadband` 0.7 x the tyre's peak slip angle, closing to zero as the
rear gets light or locks) is added to the steer angle (`kSlideSteerGain`
1.0), and while the rear is loose the front is steered for the side force
the lean correction needs rather than for a yaw rate (`kSlideForceGain` 1.0,
`kSlideYawGain` 1.0). The same change makes a locked rear a progressive,
steerable slide.

Results (`[m]`): the reported case stops in 25.4 m (light) / 27.5 m (apex)
with the rear locked for ~2 s, max lean 3 deg, drift <= 12 deg, also when
stepped as the Godot host does (120 Hz x 2). All four bikes, six front/rear
splits from 70 km/h with two steer taps: no crash, lean <= 10.4 deg. Full
rear lock from 50 km/h on dry, wet and gravel with steer taps: no crash, lean
<= 10 deg, drift <= 34 deg.

Not changed: locking the *front* on wet asphalt or gravel (front lever >=
~0.6 there) still crashes. That is what a locked front does; there is no ABS.

### (b) Regen

* Regen is suppressed while the rear wheel is unloaded and fades back in over
  `kRegenFadeIn` 0.15 s after it touches down. Closed throttle in the air no
  longer brakes the rear wheel (it used to pitch the nose down).
* Regen tapers linearly-ish (smoothstep) from full at 95 % SoC to zero at
  98 % SoC. **A freshly reset bike is at 100 % SoC and has no regen braking
  until ~2 % is used.** If a mode wants engine braking from the start, call
  `set_state_of_charge(0.95)` (or lower) after `reset_bike()`.
* Because of that, `wheelie_assist` now also feeds in rear brake past the
  balance point instead of relying on regen alone.

### (c) Temperature norms

`motor_temp_norm` / `ctrl_temp_norm`: 0 at ambient, 1 at the respective limit,
clamped to 0..1.

### (d) Brake thermal parameters and fade

`WheelSpec` gains `rotor_thermal_mass` (J/K; <= 0 derives it from
`brake_torque_max` as before), `rotor_cooling` (multiplier on the convective
cooling) and `brake_fade_temp` (deg C where fade starts). Brake torque is
scaled by `1 - kBrakeFadeMax (0.40) x smoothstep(fade_temp, fade_temp +
kBrakeFadeSpan (220), rotor_temp)`, reported as `brake_fade`.

| preset | front / rear thermal mass J/K | cooling | fade from |
|---|---|---|---|
| DIY hub | 120 / 110 | 0.40 / 0.35 | 240 C |
| Light e-moto | 380 / 300 | 0.80 / 0.75 | 340 C |
| 20 kW | 520 / 380 | 1.00 / 0.90 | 400 C |
| Apex | 700 / 480 | 1.20 / 1.00 | 460 C |

Four minutes down a 16 % grade held at 35 km/h: DIY front rotor 340 C, 17 %
fade (still holds the speed with more lever); Apex 243 C, no fade; DIY with a
2.5x rotor / better cooling / 420 C pads: 158 C, no fade (upgrade hook).

## 4. Band changes in the existing tests

All 470 Phase-1 checks pass with no band edited. Two tests changed their
precondition: the wheelie hold test and the regen-decel test now start at
90 % SoC, because their rider/expectation relies on regen, which a full pack
no longer accepts. Values that moved inside their bands:

* stoppie min pitch -61.3 -> -60.3 deg (light), -61.0 -> -60.2 (apex)
* front lock on paint 0.042 -> 0.038 s
* jump landing impact (now both wheels): neutral 2.84 -> 5.17, throttle 3.10
  -> 5.13, brake 3.66 -> 4.11, hard 5.84 -> 5.96 m/s
* jump d(pitch rate): neutral -0.221 -> +0.020 (no regen in the air), throttle
  +0.771 -> +0.847, brake -0.900 -> -0.579 rad/s (the test acts on the
  debounced `airborne`, 40 ms later)
* wheelie assist max pitch 59.0 -> 59.5 deg; regen decel 1.66 -> 1.64 m/s^2
* low-speed net yaw 143 -> 159 deg (20 kW), 132 -> 162 deg (apex)
* determinism: still bit-identical run to run (final position differs from v1)

## 5. Known limits

* Front-wheel lock on low grip still crashes (see 3a).
* Heavy hang-off (`body_lat`) at high stick on gravel can still low-side;
  that is Phase-1 behaviour and unrelated to `leg_out`.
* The leg-out outrigger is a rider-assist torque, not a simulated foot: no
  foot drag, no load on a contact point. It cannot save a slide once the lean
  exceeds ~62 deg or above ~100 km/h.
* The trick-landing kick direction is deterministic (follows the existing
  lean); a perfectly upright, symmetric landing always kicks right.
* Brake fade is a torque-capacity loss only (no lever travel / boiling model).

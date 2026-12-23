class_name AudioRideModel
extends RefCounted
## Bike telemetry -> what every looping bike voice should be doing.
##
## Pure logic (no nodes, no audio objects): step() reads one VfxBikeState (the
## typed snapshot the VFX director already fills once per physics frame) and
## writes, per layer, the sound id, a final linear gain and a pitch scale; it
## also queues one-shot events (landing, bottom-out, crash). GameAudio applies
## the result to players, the preview tool mixes it offline, the test checks
## the mapping.
##
## Layers:
##   MOTOR   tier loop (hub hum / mid-drive whine / high-voltage scream),
##           pitch = motor rpm, level = load (power fraction / throttle)
##   PWM     inverter whine, level = load, pitch creeps with rpm
##   REGEN   replaces the drive tone while power flows back (power_kw < 0)
##   ROLL_A/B  tyre roll for the surface under the rear wheel; A/B cross-fade
##           when the surface changes
##   SKID    squeal (dry sealed) / hiss (wet sealed) / scrabble (loose), level
##           = how fast the contact patch is sliding
##   WIND    level ~ airspeed^1.5
##   CHAIN   speed + bumps (suspension velocity, bottom-outs, landings)

const L_MOTOR := 0
const L_PWM := 1
const L_REGEN := 2
const L_ROLL_A := 3
const L_ROLL_B := 4
const L_SKID := 5
const L_WIND := 6
const L_CHAIN := 7
const LAYER_COUNT := 8
const LAYER_NAMES: PackedStringArray = ["motor", "pwm", "regen", "roll_a", "roll_b", "skid", "wind", "chain"]

## Mix level of each layer at full intensity (linear). Balanced from the
## loudness table of tools/spectro_summary.py (nobody listened): flat out at
## 100 km/h the bike sums to about -15 dBFS RMS, so the SFX limiter is only
## reached by a skid, a siren or a crash on top of that.
const LEVEL: PackedFloat32Array = [0.50, 0.05, 0.30, 0.32, 0.32, 0.40, 0.50, 0.38]
## Pitch scale of the motor loops at standstill / at 115 % of the no-load rpm.
const MOTOR_PITCH_MIN := 0.4
const MOTOR_PITCH_MAX := 2.2
## The motor is turned down by up to this much (linear) towards the top of its
## pitch range: the ear is ~4 dB more sensitive at 2 kHz than at 500 Hz.
const MOTOR_TOP_TRIM := 0.72
const PWM_PITCH_MIN := 0.94
const PWM_PITCH_MAX := 1.108
## Tyre-roll pitch scale at standstill / at 140 km/h and above.
const ROLL_PITCH_MIN := 0.7
const ROLL_PITCH_MAX := 1.35
## Gain slew, 1/s (full scale per second), rising / falling.
const SLEW_UP: PackedFloat32Array = [9.0, 9.0, 7.0, 6.0, 6.0, 14.0, 3.0, 12.0]
const SLEW_DOWN: PackedFloat32Array = [6.0, 7.0, 6.0, 6.0, 6.0, 9.0, 2.5, 7.0]

const KIND_HUB := 0
const KIND_MID := 1
const KIND_HV := 2
const MOTOR_IDS: Array[StringName] = [&"motor_hub", &"motor_mid", &"motor_hv"]

## Surface id (VfxSurface / ebike::Surface) -> roll loop.
const ROLL_IDS: Array[StringName] = [
	&"roll_asphalt", &"roll_wet", &"roll_asphalt", &"roll_asphalt", &"roll_dirt",
	&"roll_gravel", &"roll_mud", &"roll_sand", &"roll_grass", &"roll_wood",
]
## Sealed surfaces squeal; everything else scrabbles.
const SEALED_MASK := (1 << VfxSurface.DRY_ASPHALT) | (1 << VfxSurface.WET_ASPHALT) | (1 << VfxSurface.PAINT_METAL) \
		| (1 << VfxSurface.PUMP_TARMAC) | (1 << VfxSurface.WOOD)
## How much a surface shakes the chain (0..1).
const ROUGHNESS: PackedFloat32Array = [0.05, 0.05, 0.03, 0.08, 0.35, 0.7, 0.25, 0.15, 0.4, 0.5]

const PRIO_CRASH := 90
const PRIO_LAND_HARD := 70
const PRIO_LAND := 60
const PRIO_CLUNK := 40

# ---- outputs
var ids: Array[StringName] = []
var gains := PackedFloat32Array()        ## final linear gain per layer (slewed)
var pitches := PackedFloat32Array()
## Pending one-shots, each [id, gain 0..1, pitch, priority]; the consumer clears it.
var events: Array[Array] = []

# ---- un-slewed intensities of the last step (tests, debug overlay)
var motor_load := 0.0
var regen := 0.0
var rpm_norm := 0.0
var roll_intensity := 0.0
var skid_intensity := 0.0
var wind_intensity := 0.0
var chain_intensity := 0.0
var roll_id: StringName = &"roll_asphalt"
var skid_id: StringName = &"skid_squeal"

# ---- bike profile (set_spec)
var motor_kind := KIND_MID
var gear_ratio := 7.6
var ref_rpm := 4500.0                    ## motor rpm at which the pitch tops out
var peak_kw := 6.6
var chain_amount := 1.0                  ## 0 = no chain noise at all

var _targets := PackedFloat32Array()
var _roll_active := L_ROLL_A
var _bump := 0.0
var _was_airborne := false
var _air_time := 0.0
var _was_crashed := false
var _was_bottomed := false
var _clunk_cooldown := 0.0
var _primed := false


func _init() -> void:
	ids.resize(LAYER_COUNT)
	gains.resize(LAYER_COUNT)
	pitches.resize(LAYER_COUNT)
	_targets.resize(LAYER_COUNT)
	for i: int in LAYER_COUNT:
		pitches[i] = 1.0
	ids[L_MOTOR] = MOTOR_IDS[motor_kind]
	ids[L_PWM] = &"motor_pwm"
	ids[L_REGEN] = &"motor_regen"
	ids[L_ROLL_A] = &"roll_asphalt"
	ids[L_ROLL_B] = &"roll_asphalt"
	ids[L_SKID] = &"skid_squeal"
	ids[L_WIND] = &"wind"
	ids[L_CHAIN] = &"chain_rattle"


## Reads the powertrain out of EBikeBody3D.get_spec() ("power" section).
## Rear hub -> hum; mid-drive -> gear whine; >= 150 V pack -> inverter scream.
## Every bike in the roster drives a chain (pedal chain on the hub builds,
## final drive on the mid-drives); the spec has no belt flag, so the rattle is
## only scaled down for hub motors.
func set_spec(spec: Dictionary) -> void:
	var power: Dictionary = spec.get("power", {})
	var volts := float(power.get("pack_voltage_nominal", 60.0))
	var kv := float(power.get("motor_kv", 60.0))
	gear_ratio = maxf(float(power.get("gear_ratio", 7.6)), 0.1)
	ref_rpm = maxf(kv * volts, 60.0)
	peak_kw = maxf(volts * float(power.get("battery_amps_max", 110.0)) / 1000.0, 0.2)
	motor_kind = kind_for_spec(spec)
	chain_amount = 0.55 if motor_kind == KIND_HUB else 1.0
	ids[L_MOTOR] = MOTOR_IDS[motor_kind]


## KIND_HUB / KIND_MID / KIND_HV for a bike spec (also used for other
## players' bikes).
static func kind_for_spec(spec: Dictionary) -> int:
	var power: Dictionary = spec.get("power", {})
	if int(power.get("drive", 1)) == 0:
		return KIND_HUB
	return KIND_HV if float(power.get("pack_voltage_nominal", 60.0)) >= 150.0 else KIND_MID


## Pitch scale of the motor loop for a motor speed (monotonic in rpm).
func motor_pitch_for(motor_rpm: float) -> float:
	return lerpf(MOTOR_PITCH_MIN, MOTOR_PITCH_MAX, pow(clampf(absf(motor_rpm) / ref_rpm, 0.0, 1.15) / 1.15, 0.8))


## Sliding speed of wheel `i`'s contact patch, m/s (longitudinal spin/lock
## slip plus the sideways component of the slip angle).
static func slide_speed(s: VfxBikeState, i: int) -> float:
	if not s.grounded[i]:
		return 0.0
	var tread := 0.0 if s.locked[i] else s.surface_speed[i]
	var along := absf(tread - s.forward_speed)
	var across := absf(s.speed * sin(s.slip_angle[i]))
	return sqrt(along * along + across * across)


## One frame. `throttle` 0..1 (EBikeBody3D.get_throttle()).
func step(s: VfxBikeState, throttle: float, dt: float) -> void:
	if s == null or not s.valid:
		silence(dt)
		return
	var rear := VfxBikeState.REAR
	var front := VfxBikeState.FRONT
	var speed := absf(s.speed)

	# ---- motor
	var motor_rpm := absf(s.spin[rear]) * gear_ratio * 60.0 / TAU
	rpm_norm = clampf(motor_rpm / ref_rpm, 0.0, 1.2)
	var pitch := motor_pitch_for(motor_rpm)
	var power_frac := s.power_kw / peak_kw
	regen = clampf(-power_frac * 4.0, 0.0, 1.0) if power_frac < -0.01 else 0.0
	motor_load = clampf(maxf(power_frac, throttle * 0.55), 0.0, 1.0) if regen <= 0.0 else 0.0
	var turning := clampf(motor_rpm / (ref_rpm * 0.03), 0.0, 1.0)
	# A spinning motor is never silent (freewheel whirr), load makes it sing.
	var motor_amp := (0.16 * sqrt(rpm_norm) + 0.84 * pow(motor_load, 0.7)) * (1.0 - 0.75 * regen)
	motor_amp *= maxf(turning, minf(1.0, throttle * 2.0))
	motor_amp *= lerpf(1.0, MOTOR_TOP_TRIM, minf(rpm_norm, 1.0))
	_targets[L_MOTOR] = motor_amp
	pitches[L_MOTOR] = pitch
	_targets[L_PWM] = motor_load * (0.35 + 0.65 * (1.0 if motor_kind == KIND_HV else 0.6))
	pitches[L_PWM] = PWM_PITCH_MIN + (PWM_PITCH_MAX - PWM_PITCH_MIN) * rpm_norm / 1.2
	_targets[L_REGEN] = regen * turning * (0.5 + 0.5 * sqrt(rpm_norm))
	pitches[L_REGEN] = pitch * 0.9

	# ---- tyre roll
	var any_ground := s.grounded[rear] or s.grounded[front]
	var wheel := rear if s.grounded[rear] else front
	if any_ground:
		var surf := clampi(s.surface[wheel], 0, ROLL_IDS.size() - 1)
		var want: StringName = ROLL_IDS[surf]
		if s.wet[wheel] and VfxSurface.in_mask(surf, SEALED_MASK):
			want = &"roll_wet"
		if want != roll_id:
			roll_id = want
			# Cross-fade: the idle layer takes the new surface.
			_roll_active = L_ROLL_B if _roll_active == L_ROLL_A else L_ROLL_A
			ids[_roll_active] = want
		var contact := (0.5 if s.grounded[rear] else 0.0) + (0.5 if s.grounded[front] else 0.0)
		roll_intensity = pow(clampf(speed / 28.0, 0.0, 1.0), 0.7) * (0.5 + 0.5 * contact)
	else:
		roll_intensity = 0.0
	var other := L_ROLL_B if _roll_active == L_ROLL_A else L_ROLL_A
	_targets[_roll_active] = roll_intensity
	_targets[other] = 0.0
	var roll_pitch := lerpf(ROLL_PITCH_MIN, ROLL_PITCH_MAX, clampf(speed / 39.0, 0.0, 1.0))
	pitches[L_ROLL_A] = roll_pitch
	pitches[L_ROLL_B] = roll_pitch

	# ---- skid
	var slide_r := slide_speed(s, rear)
	var slide_f := slide_speed(s, front)
	var slide := maxf(slide_r, slide_f)
	var skid_wheel := rear if slide_r >= slide_f else front
	skid_intensity = smoothstep(1.2, 9.0, slide)
	if skid_intensity > 0.0:
		var ss := clampi(s.surface[skid_wheel], 0, ROLL_IDS.size() - 1)
		var want_skid: StringName = &"skid_scrabble"
		if VfxSurface.in_mask(ss, SEALED_MASK):
			want_skid = &"skid_wet" if s.wet[skid_wheel] else &"skid_squeal"
		if want_skid != skid_id and gains[L_SKID] < 0.02:
			skid_id = want_skid
			ids[L_SKID] = want_skid
		elif want_skid != skid_id:
			skid_intensity = 0.0                         # fade out, then swap
	_targets[L_SKID] = skid_intensity
	pitches[L_SKID] = 0.8 + 0.35 * clampf(slide / 14.0, 0.0, 1.0)

	# ---- wind
	wind_intensity = pow(clampf(speed / 30.0, 0.0, 1.0), 1.5)
	_targets[L_WIND] = wind_intensity
	pitches[L_WIND] = 0.7 + 0.7 * clampf(speed / 40.0, 0.0, 1.0)

	# ---- chain: bumps kick an envelope that decays in ~0.25 s
	var shake := maxf(absf(s.susp_velocity[front]), absf(s.susp_velocity[rear]))
	var kick := smoothstep(0.5, 3.0, shake)
	if s.bottomed[front] or s.bottomed[rear]:
		kick = 1.0
	_bump = maxf(_bump * exp(-dt * 5.0), kick)
	var rough := ROUGHNESS[clampi(s.surface[wheel], 0, ROUGHNESS.size() - 1)] if any_ground else 0.1
	chain_intensity = chain_amount * clampf(clampf(speed / 10.0, 0.0, 1.0) * (0.06 + 0.5 * rough) + _bump * 0.9, 0.0, 1.0)
	_targets[L_CHAIN] = chain_intensity
	pitches[L_CHAIN] = 0.85 + 0.3 * clampf(speed / 20.0, 0.0, 1.0)

	_events(s, speed, dt)
	_slew(dt)


func _events(s: VfxBikeState, speed: float, dt: float) -> void:
	_clunk_cooldown = maxf(0.0, _clunk_cooldown - dt)
	if not _primed:
		# First frame after (re)binding: never fire for a state that was already there.
		_primed = true
		_was_airborne = s.airborne
		_was_crashed = s.crashed
		_was_bottomed = s.bottomed[0] or s.bottomed[1]
		return
	if s.airborne:
		_air_time = maxf(_air_time, s.air_time)
	elif _was_airborne:
		var closing := maxf(s.landing_impact, maxf(absf(s.susp_velocity[0]), absf(s.susp_velocity[1])))
		var strength := clampf(closing / 7.0, 0.0, 1.0)
		if _air_time > 0.12 and strength > 0.06:
			if strength > 0.6:
				events.append([&"land_hard", 0.55 + 0.45 * strength, 1.1 - 0.2 * strength, PRIO_LAND_HARD])
			else:
				events.append([&"land_thump", 0.25 + 0.75 * strength / 0.6, 1.2 - 0.3 * strength, PRIO_LAND])
			_bump = 1.0
			_clunk_cooldown = 0.25
		_air_time = 0.0
	_was_airborne = s.airborne
	var bottomed := s.bottomed[0] or s.bottomed[1]
	if bottomed and not _was_bottomed and _clunk_cooldown <= 0.0:
		events.append([&"bottom_clunk", 0.7, 1.0, PRIO_CLUNK])
		_clunk_cooldown = 0.2
	_was_bottomed = bottomed
	if s.crashed and not _was_crashed:
		events.append([&"crash_clatter", clampf(0.45 + speed / 22.0, 0.45, 1.0), 1.0, PRIO_CRASH])
	_was_crashed = s.crashed


## No bike / paused: every layer fades out at its own rate.
func silence(dt: float) -> void:
	for i: int in LAYER_COUNT:
		_targets[i] = 0.0
	motor_load = 0.0
	regen = 0.0
	roll_intensity = 0.0
	skid_intensity = 0.0
	wind_intensity = 0.0
	chain_intensity = 0.0
	_primed = false
	_slew(dt)


func _slew(dt: float) -> void:
	for i: int in LAYER_COUNT:
		var target := _targets[i] * LEVEL[i]
		var g := gains[i]
		if target > g:
			g = minf(target, g + SLEW_UP[i] * LEVEL[i] * dt)
		else:
			g = maxf(target, g - SLEW_DOWN[i] * LEVEL[i] * dt)
		gains[i] = g


## Layer that currently carries the tyre roll (the other one is fading out).
func roll_layer() -> int:
	return _roll_active

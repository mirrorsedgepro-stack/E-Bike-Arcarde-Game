class_name StuntDetector
extends RefCounted
## Detects and measures stunts from bike telemetry. Pure logic: no nodes, no
## scene access. Feed update() once per physics tick; listen to the signals.
##
## Stunt ids are the constants in StuntTable (wheelie, manual, scrape, stoppie,
## nose_wheelie, air, backflip, frontflip, spin, whip, scrub, burnout, drift,
## leg_out_drift, near_miss and the rider trick ids).
##
## Steady state allocates nothing: all measurements are plain members and a
## detail Dictionary is only built when a stunt ends.

## A stunt passed its minimum time and is now being measured.
signal stunt_started(id: StringName)
## ~10 Hz while a stunt is active: the same two numbers live_value() returns.
signal stunt_progress(id: StringName, primary: float, secondary: float)
## Completed, scoreable stunt. `detail` holds the measurements (see README).
signal stunt_ended(id: StringName, detail: Dictionary)
## A stunt that was active or pending was voided (crash, bail, incomplete trick).
signal stunt_failed(id: StringName, reason: StringName)
## Touchdown verdict after a real flight; quality is a Landing value.
signal landed(quality: int, detail: Dictionary)
signal crashed(reason: int)
## Rider touched down with a trick still extended.
signal bailed(reason: StringName)

enum Landing { CLEAN, SKETCHY, CRASH }

const CRASH_TRICK_BAIL := 6
const DIRT_SURFACE_FIRST := 4   # Hardpack, Gravel, Mud, Sand, Grass
const DIRT_SURFACE_LAST := 8

# ------------------------------------------------------------ thresholds ---
var wheelie_min_pitch := deg_to_rad(10.0)
var wheelie_min_speed := 1.0            # m/s
var wheelie_min_time := 0.3             # s before it counts
var balance_min := deg_to_rad(55.0)     # balance-point band
var balance_max := deg_to_rad(70.0)
var twelve_min := deg_to_rad(75.0)      # 12 o'clock zone (loop-out is at 95)
var manual_throttle := 0.05             # throttle below this = coasting
var manual_fraction := 0.8              # share of the wheelie spent coasting
var scrape_min_speed := 2.8             # m/s (10 km/h)

var stoppie_min_pitch := deg_to_rad(8.0)
var stoppie_min_speed := 0.5
var stoppie_min_time := 0.3
var stoppie_brake_decel := 2.0          # m/s^2; above = braking (rolling stoppie)

var air_min_time := 0.25                # s; anything shorter is a flicker / hop
var flip_tolerance := deg_to_rad(30.0)  # a rotation counts from 330 deg
var spin_tolerance := deg_to_rad(25.0)  # a 180 counts from 155 deg
var whip_min_angle := deg_to_rad(20.0)
var whip_return_angle := deg_to_rad(10.0)
var scrub_min_roll := deg_to_rad(35.0)
var scrub_return_roll := deg_to_rad(15.0)
var scrub_window := 0.45                # s after take-off to get the bike flat
var scrub_min_speed := 6.0              # m/s at take-off
var scrub_height_per_speed := 0.12      # apex height (m) allowed per m/s of take-off speed

var trick_min_extension := 0.6          # pose must get this far to count
var trick_bail_extension := 0.25        # still this far out at touchdown = bail

var burnout_min_slip := 0.5
var burnout_max_speed := 3.5
var burnout_min_time := 0.5
var drift_min_angle := deg_to_rad(12.0)
var drift_min_speed := 4.0
var drift_min_time := 0.5
var leg_out_min := 0.5

var gap_grace := 0.15                   # s a stunt survives its condition dropping out
var landing_window := 0.4               # s after touchdown that decide the verdict
var landing_max_wheel_gap := 0.3        # s between the two wheels touching
var landing_max_drift := deg_to_rad(12.0)
var landing_max_roll := deg_to_rad(20.0)
var landing_impact_base := 3.0          # m/s always forgiven (larger of the two wheels)
var landing_impact_per_s := 4.5         # + this per second of air time
var near_miss_min_speed := 8.0
var near_miss_max_distance := 1.5
var teleport_distance := 5.0            # m in one tick = reset, not a stunt
var progress_interval := 0.1

# ------------------------------------------------------------ live state ---
var time := 0.0

var wheelie_active := false
var wheelie_time := 0.0
var wheelie_distance := 0.0
var wheelie_angle := 0.0                # rad, current
var wheelie_max_angle := 0.0
var wheelie_balance_time := 0.0
var wheelie_twelve_time := 0.0
var scrape_active := false              # tail on the ground right now
var scrape_distance := 0.0
var scrape_time := 0.0

var stoppie_active := false
var stoppie_time := 0.0
var stoppie_distance := 0.0
var stoppie_max_angle := 0.0

var air_active := false
var air_time := 0.0
var air_height := 0.0                   # m above the take-off point (max so far)
var air_distance := 0.0
var flip_angle := 0.0                   # rad, + = backflip
var spin_angle := 0.0                   # rad, + = clockwise seen from above
var whip_angle := 0.0                   # rad, current yaw offset to the flight path
var whip_max_angle := 0.0
var air_roll := 0.0                     # rad, current |roll|
var air_roll_max := 0.0

var trick_id: StringName = &""
var trick_hold := 0.0
var trick_extension := 0.0

var burnout_active := false
var burnout_time := 0.0
var drift_active := false
var drift_time := 0.0
var drift_distance := 0.0
var drift_max_angle := 0.0

var landing_pending := false

# -------------------------------------------------------------- internals ---
var _has_prev := false
var _prev_pos := Vector3.ZERO
var _prev_basis := Basis.IDENTITY
var _prev_fwd_speed := 0.0
var _was_crashed := false
var _prev_crash_count := -1
var _prev_bottom_count := -1
var _progress_t := 0.0

var _wh_candidate := false
var _wh_gap := 0.0
var _wh_angle_sum := 0.0
var _wh_zero_throttle_t := 0.0
var _wh_throttle_known := false
var _scr_started := false

var _st_candidate := false
var _st_gap := 0.0
var _st_brake_t := 0.0

var _air_candidate := false
var _air_takeoff_pos := Vector3.ZERO
var _air_takeoff_speed := 0.0
var _air_early_roll := 0.0
var _air_whip0 := -1.0
var _air_tricks: Array[StringName] = []

var _trick_in_wheelie := false
var _trick_ext_now := 0.0

var _bo_candidate := false
var _bo_gap := 0.0
var _dr_candidate := false
var _dr_gap := 0.0
var _dr_angle_sum := 0.0
var _dr_leg_t := 0.0
var _dr_dirt_t := 0.0

var _land_t := 0.0
var _land_air_time := 0.0
var _land_gap := -1.0
var _land_impact := 0.0
var _land_drift := 0.0
var _land_roll := 0.0
var _land_bottomed := false


## Feed one physics tick.
##  tel      : EBikeBody3D.get_telemetry()
##  basis    : bike world basis (orthonormal; right +X, up +Y, forward -Z)
##  position : bike world position, velocity: world linear velocity
##  trick    : rider get_trick_state() Dictionary, or {} without a rider
##  throttle : 0..1 rider throttle, or < 0 when unknown (no manual detection)
func update(tel: Dictionary, basis: Basis, position: Vector3, velocity: Vector3,
		trick: Dictionary, dt: float, throttle: float = -1.0) -> void:
	if dt <= 0.0:
		return
	time += dt
	if _has_prev and position.distance_squared_to(_prev_pos) > teleport_distance * teleport_distance:
		reset()   # teleport / respawn: drop everything silently

	var front: bool = tel.get("front_grounded", true)
	var rear: bool = tel.get("rear_grounded", true)
	var airborne := not front and not rear
	var pitch: float = tel.get("pitch_angle", 0.0)
	var fwd_speed: float = tel.get("forward_speed", 0.0)
	var speed: float = tel.get("speed", absf(fwd_speed))

	# ---- crash (level or counter, whichever the binding provides) ----
	var is_crashed: bool = tel.get("crashed", false)
	var crash_count: int = tel.get("crash_count", -1)
	var crash_edge := is_crashed and not _was_crashed
	if crash_count >= 0 and _prev_crash_count >= 0 and crash_count > _prev_crash_count:
		crash_edge = true
	_prev_crash_count = crash_count
	_was_crashed = is_crashed
	if crash_edge:
		_on_crash(int(tel.get("crash_reason", 0)))
	if is_crashed or crash_edge:
		_store_prev(basis, position, fwd_speed, tel)
		return

	var bottomed: bool = tel.get("front_bottomed", false) or tel.get("rear_bottomed", false)
	var bottom_count: int = tel.get("bottom_out_count", -1)
	if bottom_count >= 0 and _prev_bottom_count >= 0 and bottom_count > _prev_bottom_count:
		bottomed = true

	_update_trick(trick, airborne, dt)
	_update_air(tel, basis, position, velocity, front, rear, airborne, pitch, dt)
	if landing_pending:
		_update_landing(tel, front, rear, pitch, speed, bottomed, dt)
	_update_wheelie(tel, front, rear, pitch, fwd_speed, throttle, dt)
	_update_stoppie(tel, front, rear, pitch, fwd_speed, dt)
	_update_slides(tel, trick, front, rear, speed, dt)

	_progress_t += dt
	if _progress_t >= progress_interval:
		_progress_t = 0.0
		_emit_progress()
	_store_prev(basis, position, fwd_speed, tel)


## Traffic system hook: the player passed a vehicle at `speed` m/s with
## `distance` m of clearance. Returns true if it counted.
func report_near_miss(speed: float, distance: float) -> bool:
	if speed < near_miss_min_speed or distance > near_miss_max_distance or distance < 0.0 or _was_crashed:
		return false
	stunt_ended.emit(StuntTable.NEAR_MISS, {
		"speed": speed, "distance": distance,
		"closeness": 1.0 - distance / near_miss_max_distance,
	})
	return true


## Drops every stunt in progress without events (teleport, respawn, pause).
func reset() -> void:
	wheelie_active = false
	_wh_candidate = false
	scrape_active = false
	_scr_started = false
	stoppie_active = false
	_st_candidate = false
	air_active = false
	_air_candidate = false
	trick_id = &""
	burnout_active = false
	_bo_candidate = false
	drift_active = false
	_dr_candidate = false
	landing_pending = false
	_has_prev = false


## True while anything is active, pending or still being judged: the scorer
## holds the combo timer for as long as this is true.
func is_busy() -> bool:
	return _wh_candidate or _st_candidate or _air_candidate or _bo_candidate or _dr_candidate \
			or landing_pending or trick_id != &""


## Appends the ids of the stunts being measured right now to `out` (cleared first).
func get_active(out: Array[StringName]) -> void:
	out.clear()
	if wheelie_active:
		out.append(wheelie_id())
		if _scr_started:
			out.append(StuntTable.SCRAPE)
	if stoppie_active:
		out.append(StuntTable.STOPPIE)
	if air_active:
		out.append(StuntTable.AIR)
		if flip_quarter_turns() >= 2:
			out.append(StuntTable.BACKFLIP if flip_angle > 0.0 else StuntTable.FRONTFLIP)
		if whip_max_angle >= whip_min_angle and spin_half_turns() == 0:
			out.append(StuntTable.WHIP)
	if trick_id != &"":
		out.append(trick_id)
	if burnout_active:
		out.append(StuntTable.BURNOUT)
	if drift_active:
		out.append(drift_id())


## Two live numbers per active stunt for the HUD:
##  wheelie/manual (metres, degrees) · scrape (metres, s) · stoppie (metres, peak deg)
##  air (seconds, height m) · flips (quarter turns, degrees) · spin (half turns, degrees)
##  whip (peak deg, current deg) · burnout (s, 0) · drifts (metres, peak deg)
##  tricks (hold s, extension)
func live_value(id: StringName) -> Vector2:
	match id:
		StuntTable.WHEELIE, StuntTable.MANUAL:
			return Vector2(wheelie_distance, rad_to_deg(wheelie_angle))
		StuntTable.SCRAPE:
			return Vector2(scrape_distance, scrape_time)
		StuntTable.STOPPIE, StuntTable.NOSE_WHEELIE:
			return Vector2(stoppie_distance, rad_to_deg(stoppie_max_angle))
		StuntTable.AIR:
			return Vector2(air_time, air_height)
		StuntTable.BACKFLIP, StuntTable.FRONTFLIP:
			return Vector2(flip_quarter_turns(), rad_to_deg(absf(flip_angle)))
		StuntTable.SPIN:
			return Vector2(spin_half_turns(), rad_to_deg(absf(spin_angle)))
		StuntTable.WHIP:
			return Vector2(rad_to_deg(whip_max_angle), rad_to_deg(whip_angle))
		StuntTable.SCRUB:
			return Vector2(rad_to_deg(air_roll_max), air_height)
		StuntTable.BURNOUT:
			return Vector2(burnout_time, 0.0)
		StuntTable.DRIFT, StuntTable.LEG_OUT_DRIFT:
			return Vector2(drift_distance, rad_to_deg(drift_max_angle))
	if id == trick_id and id != &"":
		return Vector2(trick_hold, trick_extension)
	return Vector2.ZERO


## Wheelie or manual, as it would be classified if it ended now.
func wheelie_id() -> StringName:
	if _wh_throttle_known and wheelie_time > 0.0 and _wh_zero_throttle_t >= manual_fraction * wheelie_time:
		return StuntTable.MANUAL
	return StuntTable.WHEELIE


func drift_id() -> StringName:
	if drift_time > 0.0 and _dr_leg_t >= 0.5 * drift_time:
		return StuntTable.LEG_OUT_DRIFT
	return StuntTable.DRIFT


## Quarter turns of pitch rotation in this flight (4 = one full flip).
func flip_quarter_turns() -> int:
	return int((absf(flip_angle) + flip_tolerance) / (PI * 0.5))


func flip_rotations() -> int:
	return int((absf(flip_angle) + flip_tolerance) / TAU)


func spin_half_turns() -> int:
	return int((absf(spin_angle) + spin_tolerance) / PI)


# ------------------------------------------------------------------ crash ---

func _on_crash(reason: int) -> void:
	var why: StringName = &"bail" if reason == CRASH_TRICK_BAIL else &"crash"
	if wheelie_active:
		stunt_failed.emit(wheelie_id(), why)
	if stoppie_active:
		stunt_failed.emit(StuntTable.STOPPIE, why)
	if air_active:
		stunt_failed.emit(StuntTable.AIR, why)
	if trick_id != &"":
		stunt_failed.emit(trick_id, why)
	if burnout_active:
		stunt_failed.emit(StuntTable.BURNOUT, why)
	if drift_active:
		stunt_failed.emit(drift_id(), why)
	if landing_pending:
		landing_pending = false
		landed.emit(Landing.CRASH, {"air_time": _land_air_time, "impact": _land_impact, "flaws": PackedStringArray(["crash"])})
	reset()
	crashed.emit(reason)


func _store_prev(basis: Basis, position: Vector3, fwd_speed: float, tel: Dictionary) -> void:
	_has_prev = true
	_prev_basis = basis
	_prev_pos = position
	_prev_fwd_speed = fwd_speed
	_prev_bottom_count = tel.get("bottom_out_count", -1)


# ----------------------------------------------------------- rider tricks ---

func _update_trick(trick: Dictionary, airborne: bool, dt: float) -> void:
	var tid: StringName = &""
	var phase := 0
	var ext := 0.0
	if not trick.is_empty():
		tid = trick.get("trick", &"")
		phase = trick.get("phase", 0)
		ext = trick.get("extension", 0.0)
	_trick_ext_now = ext
	# Tricks count in the air (from the first airborne tick) or in a wheelie.
	var context_ok := _air_candidate or airborne or wheelie_active
	if trick_id == &"":
		if tid != &"" and phase != 0 and context_ok:
			trick_id = tid
			trick_hold = 0.0
			trick_extension = ext
			_trick_in_wheelie = not (_air_candidate or airborne)
			stunt_started.emit(tid)
		return
	if tid == trick_id and phase != 0:
		if not context_ok:
			# e.g. the wheelie came down with a foot still off: no points, and
			# whether the rider falls is the rider rig's call.
			stunt_failed.emit(trick_id, &"context_lost")
			trick_id = &""
			return
		trick_extension = maxf(trick_extension, ext)
		if phase == 2:
			trick_hold = maxf(trick_hold + dt, trick.get("hold_time", 0.0))
		return
	# Limbs are back (or the rider switched tricks mid-pose).
	var done := trick_id
	trick_id = &""
	if (tid == &"" or phase == 0) and trick_extension >= trick_min_extension:
		if not _trick_in_wheelie and not _air_tricks.has(done):
			_air_tricks.append(done)
		stunt_ended.emit(done, {
			"hold_time": trick_hold, "extension": trick_extension,
			"in_wheelie": _trick_in_wheelie, "air_variety": _air_tricks.size(),
		})
	else:
		stunt_failed.emit(done, &"incomplete")


# -------------------------------------------------------------------- air ---

func _update_air(tel: Dictionary, basis: Basis, position: Vector3, velocity: Vector3,
		front: bool, rear: bool, airborne: bool, pitch: float, dt: float) -> void:
	if not airborne:
		if _air_candidate:
			_air_candidate = false
			if air_active:
				air_active = false
				_touchdown(tel, front, rear, pitch)
		return

	var roll := absf(asin(clampf(basis.x.y, -1.0, 1.0)))
	if not _air_candidate:
		_air_candidate = true
		air_time = 0.0
		air_height = 0.0
		air_distance = 0.0
		flip_angle = 0.0
		spin_angle = 0.0
		whip_angle = 0.0
		whip_max_angle = 0.0
		air_roll_max = 0.0
		_air_early_roll = 0.0
		_air_whip0 = -1.0
		_air_takeoff_pos = _prev_pos if _has_prev else position   # last grounded tick
		_air_takeoff_speed = Vector2(velocity.x, velocity.z).length()
		_air_tricks.clear()
	if _has_prev:
		# Body-frame rotation since the last tick (small angle from the quaternion).
		var q := (_prev_basis.transposed() * basis).get_rotation_quaternion()
		var k := 2.0 if q.w >= 0.0 else -2.0
		flip_angle += q.x * k       # about body right: nose up = backflip
		spin_angle -= q.y * k       # about body up: + = clockwise from above
	air_time += dt
	air_height = maxf(air_height, position.y - _air_takeoff_pos.y)
	air_distance = Vector2(position.x - _air_takeoff_pos.x, position.z - _air_takeoff_pos.z).length()
	air_roll = roll
	air_roll_max = maxf(air_roll_max, roll)
	if air_time <= scrub_window:
		_air_early_roll = maxf(_air_early_roll, roll)

	# Whip: heading vs. flight path, only while roughly level in pitch (the
	# projection is meaningless mid-flip).
	var hv := Vector2(velocity.x, velocity.z)
	var fh := Vector2(-basis.z.x, -basis.z.z)
	if hv.length_squared() > 4.0 and fh.length_squared() > 0.25 and basis.y.y > 0.0:
		whip_angle = absf(fh.angle_to(hv))
		if _air_whip0 < 0.0:
			_air_whip0 = whip_angle
		whip_max_angle = maxf(whip_max_angle, whip_angle)

	if not air_active and air_time >= air_min_time:
		air_active = true
		if landing_pending:
			_finish_landing(true, false, false, 0.0)   # bounced back into the air
		stunt_started.emit(StuntTable.AIR)


func _touchdown(tel: Dictionary, front: bool, rear: bool, pitch: float) -> void:
	# Trick still out: bail. Nothing from this flight counts.
	if trick_id != &"" and not _trick_in_wheelie and _trick_ext_now >= trick_bail_extension:
		var t := trick_id
		trick_id = &""
		stunt_failed.emit(t, &"landed_mid_trick")
		stunt_failed.emit(StuntTable.AIR, &"landed_mid_trick")
		bailed.emit(&"landed_mid_trick")
		return

	stunt_ended.emit(StuntTable.AIR, {
		"air_time": air_time, "height": air_height, "distance": air_distance,
		"takeoff_speed": _air_takeoff_speed,
	})
	var rotations := flip_rotations()
	if rotations >= 1:
		stunt_ended.emit(StuntTable.BACKFLIP if flip_angle > 0.0 else StuntTable.FRONTFLIP, {
			"rotations": rotations, "quarter_turns": flip_quarter_turns(),
			"degrees": rad_to_deg(absf(flip_angle)),
		})
	var halves := spin_half_turns()
	if halves >= 1:
		stunt_ended.emit(StuntTable.SPIN, {
			"half_turns": halves, "degrees": halves * 180,
			"direction": 1 if spin_angle > 0.0 else -1,
		})
	var height_limit := scrub_height_per_speed * _air_takeoff_speed
	if _air_early_roll >= scrub_min_roll and air_roll <= scrub_return_roll \
			and _air_takeoff_speed >= scrub_min_speed and air_height <= height_limit and rotations == 0:
		stunt_ended.emit(StuntTable.SCRUB, {
			"max_lean": rad_to_deg(air_roll_max), "height": air_height,
			"flatness": 1.0 - maxf(air_height, 0.0) / height_limit,
		})
	elif halves == 0 and whip_max_angle >= whip_min_angle and whip_angle <= whip_return_angle \
			and whip_max_angle - maxf(_air_whip0, 0.0) >= whip_min_angle * 0.5:
		stunt_ended.emit(StuntTable.WHIP, {
			"max_angle": rad_to_deg(whip_max_angle), "max_lean": rad_to_deg(air_roll_max),
		})

	landing_pending = true
	_land_t = 0.0
	_land_air_time = air_time
	_land_gap = 0.0 if (front and rear) else -1.0
	_land_impact = tel.get("landing_impact", 0.0)
	_land_drift = 0.0
	_land_roll = air_roll
	_land_bottomed = false


func _update_landing(tel: Dictionary, front: bool, rear: bool, pitch: float, speed: float,
		bottomed: bool, dt: float) -> void:
	_land_t += dt
	_land_impact = maxf(_land_impact, tel.get("landing_impact", 0.0))
	if _land_gap < 0.0 and front and rear:
		_land_gap = _land_t
	if speed > 3.0:
		_land_drift = maxf(_land_drift, absf(tel.get("drift_angle", 0.0)))
	if bottomed:
		_land_bottomed = true
	if _land_t >= landing_window:
		_finish_landing(false, front, rear, pitch)


func _finish_landing(bounced: bool, front: bool, rear: bool, pitch: float) -> void:
	landing_pending = false
	var flaws := PackedStringArray()
	if bounced:
		flaws.append("bounce")
	if _land_impact > landing_impact_base + landing_impact_per_s * _land_air_time:
		flaws.append("hard")
	if _land_bottomed:
		flaws.append("bottom_out")
	if _land_drift > landing_max_drift:
		flaws.append("sideways")
	if _land_roll > landing_max_roll:
		flaws.append("leaned")
	if _land_gap > landing_max_wheel_gap:
		flaws.append("wheel_gap")
	elif _land_gap < 0.0 and not bounced:
		# Still on one wheel: fine if it is a held wheelie, sloppy otherwise.
		if not (rear and not front and pitch > wheelie_min_pitch):
			flaws.append("one_wheel")
	landed.emit(Landing.CLEAN if flaws.is_empty() else Landing.SKETCHY, {
		"air_time": _land_air_time, "impact": _land_impact, "drift": rad_to_deg(_land_drift),
		"wheel_gap": _land_gap, "flaws": flaws,
	})


# ---------------------------------------------------------------- wheelie ---

func _update_wheelie(tel: Dictionary, front: bool, rear: bool, pitch: float, fwd_speed: float,
		throttle: float, dt: float) -> void:
	if rear and not front and pitch > wheelie_min_pitch and fwd_speed > wheelie_min_speed:
		if not _wh_candidate:
			_wh_candidate = true
			wheelie_time = 0.0
			wheelie_distance = 0.0
			wheelie_max_angle = 0.0
			wheelie_balance_time = 0.0
			wheelie_twelve_time = 0.0
			scrape_distance = 0.0
			scrape_time = 0.0
			_wh_angle_sum = 0.0
			_wh_zero_throttle_t = 0.0
			_wh_throttle_known = false
			_scr_started = false
		_wh_gap = 0.0
		wheelie_time += dt
		wheelie_distance += fwd_speed * dt
		wheelie_angle = pitch
		wheelie_max_angle = maxf(wheelie_max_angle, pitch)
		_wh_angle_sum += pitch * dt
		if pitch >= balance_min and pitch <= balance_max:
			wheelie_balance_time += dt
		elif pitch >= twelve_min:
			wheelie_twelve_time += dt
		if throttle >= 0.0:
			_wh_throttle_known = true
			if throttle < manual_throttle:
				_wh_zero_throttle_t += dt
		scrape_active = false
		if tel.get("tail_contact", false):
			var scrape_speed: float = tel.get("tail_scrape_speed", fwd_speed)
			if scrape_speed >= scrape_min_speed:
				scrape_active = true
				scrape_distance += scrape_speed * dt
				scrape_time += dt
				if wheelie_active and not _scr_started:
					_scr_started = true
					stunt_started.emit(StuntTable.SCRAPE)
		if not wheelie_active and wheelie_time >= wheelie_min_time:
			wheelie_active = true
			stunt_started.emit(StuntTable.WHEELIE)
			if scrape_time > 0.0:
				_scr_started = true
				stunt_started.emit(StuntTable.SCRAPE)
	elif _wh_candidate:
		_wh_gap += dt
		scrape_active = false
		if _wh_gap > gap_grace:
			_wh_candidate = false
			if wheelie_active:
				wheelie_active = false
				var id := wheelie_id()
				stunt_ended.emit(id, {
					"distance": wheelie_distance, "duration": wheelie_time,
					"max_angle": rad_to_deg(wheelie_max_angle),
					"avg_angle": rad_to_deg(_wh_angle_sum / wheelie_time),
					"balance_time": wheelie_balance_time, "twelve_time": wheelie_twelve_time,
					"scrape_distance": scrape_distance,
					"coast_fraction": _wh_zero_throttle_t / wheelie_time if _wh_throttle_known else 0.0,
				})
				if scrape_time > 0.0:
					stunt_ended.emit(StuntTable.SCRAPE, {"distance": scrape_distance, "duration": scrape_time})
			_scr_started = false


# ---------------------------------------------------------------- stoppie ---

func _update_stoppie(tel: Dictionary, front: bool, rear: bool, pitch: float, fwd_speed: float, dt: float) -> void:
	if front and not rear and pitch < -stoppie_min_pitch and fwd_speed > stoppie_min_speed:
		if not _st_candidate:
			_st_candidate = true
			stoppie_time = 0.0
			stoppie_distance = 0.0
			stoppie_max_angle = 0.0
			_st_brake_t = 0.0
		_st_gap = 0.0
		stoppie_time += dt
		stoppie_distance += fwd_speed * dt
		stoppie_max_angle = maxf(stoppie_max_angle, -pitch)
		var decel: float = -float(tel.get("accel_long", (fwd_speed - _prev_fwd_speed) / dt if _has_prev else 0.0))
		if decel > stoppie_brake_decel:
			_st_brake_t += dt
		if not stoppie_active and stoppie_time >= stoppie_min_time:
			stoppie_active = true
			stunt_started.emit(StuntTable.STOPPIE)
	elif _st_candidate:
		_st_gap += dt
		if _st_gap > gap_grace:
			_st_candidate = false
			if stoppie_active:
				stoppie_active = false
				# Braking most of the way = rolling stoppie; coasting on the
				# front wheel = nose wheelie.
				var braking := _st_brake_t >= 0.5 * stoppie_time
				stunt_ended.emit(StuntTable.STOPPIE if braking else StuntTable.NOSE_WHEELIE, {
					"distance": stoppie_distance, "duration": stoppie_time,
					"max_angle": rad_to_deg(stoppie_max_angle),
					"brake_fraction": _st_brake_t / stoppie_time,
				})


# ----------------------------------------------------- burnout and drifts ---

func _update_slides(tel: Dictionary, trick: Dictionary, front: bool, rear: bool, speed: float, dt: float) -> void:
	var both := front and rear
	# Burnout: rear wheel spinning up while the bike barely moves.
	var slip: float = tel.get("rear_slip_ratio", 0.0)
	var spinning := slip > burnout_min_slip and float(tel.get("rear_wheel_speed", burnout_max_speed)) >= burnout_max_speed
	if both and spinning and speed < burnout_max_speed:
		if not _bo_candidate:
			_bo_candidate = true
			burnout_time = 0.0
		_bo_gap = 0.0
		burnout_time += dt
		if not burnout_active and burnout_time >= burnout_min_time:
			burnout_active = true
			stunt_started.emit(StuntTable.BURNOUT)
	elif _bo_candidate:
		_bo_gap += dt
		if _bo_gap > gap_grace:
			_bo_candidate = false
			if burnout_active:
				burnout_active = false
				stunt_ended.emit(StuntTable.BURNOUT, {"duration": burnout_time})

	# Power slide / drift: sustained body slip angle with both wheels down.
	var drift := absf(tel.get("drift_angle", 0.0))
	if both and drift > drift_min_angle and speed > drift_min_speed and not landing_pending:
		if not _dr_candidate:
			_dr_candidate = true
			drift_time = 0.0
			drift_distance = 0.0
			drift_max_angle = 0.0
			_dr_angle_sum = 0.0
			_dr_leg_t = 0.0
			_dr_dirt_t = 0.0
		_dr_gap = 0.0
		drift_time += dt
		drift_distance += speed * dt
		drift_max_angle = maxf(drift_max_angle, drift)
		_dr_angle_sum += drift * dt
		if not trick.is_empty() and absf(trick.get("leg_out", 0.0)) >= leg_out_min:
			_dr_leg_t += dt
		var surface: int = tel.get("rear_surface", 0)
		if surface >= DIRT_SURFACE_FIRST and surface <= DIRT_SURFACE_LAST:
			_dr_dirt_t += dt
		if not drift_active and drift_time >= drift_min_time:
			drift_active = true
			stunt_started.emit(StuntTable.DRIFT)
	elif _dr_candidate:
		_dr_gap += dt
		if _dr_gap > gap_grace:
			_dr_candidate = false
			if drift_active:
				drift_active = false
				stunt_ended.emit(drift_id(), {
					"distance": drift_distance, "duration": drift_time,
					"max_angle": rad_to_deg(drift_max_angle),
					"avg_angle": rad_to_deg(_dr_angle_sum / drift_time),
					"on_dirt": _dr_dirt_t >= 0.5 * drift_time,
					"leg_out_fraction": _dr_leg_t / drift_time,
				})


func _emit_progress() -> void:
	if wheelie_active:
		stunt_progress.emit(wheelie_id(), wheelie_distance, rad_to_deg(wheelie_angle))
	if stoppie_active:
		stunt_progress.emit(StuntTable.STOPPIE, stoppie_distance, rad_to_deg(stoppie_max_angle))
	if air_active:
		stunt_progress.emit(StuntTable.AIR, air_time, air_height)
	if trick_id != &"":
		stunt_progress.emit(trick_id, trick_hold, trick_extension)
	if burnout_active:
		stunt_progress.emit(StuntTable.BURNOUT, burnout_time, 0.0)
	if drift_active:
		stunt_progress.emit(drift_id(), drift_distance, rad_to_deg(drift_max_angle))

class_name GrindController
extends Node
## Rail grinding for the player bike. Add as a child of the bike (an
## EBikeBody3D: a Jolt RigidBody3D whose velocities the native BikeSim writes
## every tick); group "grind_controller".
##
## How the bike is held on a rail (no native change): while grinding, this
## node - in _physics_process, i.e. BEFORE the physics step - writes the body's
## linear and angular velocity so that the pose after the step is the pose on
## the spline: peg on the rail top, nose along the tangent, rolled by the
## balance angle. The wheels hang beside the rail in the air, so the native
## sim sees a bike in flight: its only contribution during the step is gravity
## (pre-compensated here), a little drag and the rider's air torques, all of
## which are overwritten again on the next tick. The sim is never paused,
## reset or told about the rail; when the grind ends the bike simply keeps the
## velocity it has and flies / lands like after any jump.
##
## Speed along the rail is this node's own state: it loses mu * g * cos(slope)
## to friction (mu from GrindMaterials) and gains / loses g * sin(slope).
##
## Balance: the roll about the rail is an inverted pendulum. The rider's
## steer / lean input pushes it, an assist term holds it (weak in Realistic:
## left alone the bike topples within a few seconds; strong in Arcade), kinks
## and curves jolt it, and past `fall_angle` the bike falls off sideways.
##
## Contract (docs/GRIND_RAILS.md): get_grind_state(), grind_started(state),
## grind_ended(state, reason), request_pop_off().

signal grind_started(state: Dictionary)
## reason: &"end" (ran off the end of the rail), &"pop" (request_pop_off),
## &"fall" (lost balance), &"stall" (too slow), &"reset" (crash / teleport)
signal grind_ended(state: Dictionary, reason: StringName)
## A corner sharper than GrindRailData.KINK_ANGLE was crossed (FX, audio).
signal kink_crossed(angle: float)

const GROUP := &"grind_controller"
const STANCE_FIFTY := &"fifty_fifty"
const STANCE_FEEBLE := &"feeble"
const STANCE_SMITH := &"smith"
const G := 9.81

## Per handling mode: [Realistic, Arcade].
const CAPTURE_RADIUS: Array[float] = [0.30, 0.48]          # m, horizontal distance pegs - rail
const CAPTURE_BELOW: Array[float] = [0.14, 0.32]           # m the pegs may be under the rail top
const CAPTURE_ABOVE: Array[float] = [0.35, 0.50]           # m above it
const MAX_APPROACH_DEG: Array[float] = [35.0, 50.0]        # velocity vs rail, in plan
const MAX_HEADING_DEG: Array[float] = [45.0, 60.0]         # bike nose vs rail
const MIN_SPEED: Array[float] = [2.0, 1.5]                 # m/s along the rail to lock on
const INSTABILITY: Array[float] = [6.0, 6.0]               # 1/s^2: the pendulum term
const ASSIST: Array[float] = [4.6, 15.0]                   # 1/s^2: rider's own righting (net: 6 - 4.6 topples slowly)
const ROLL_DAMPING: Array[float] = [1.3, 5.5]              # 1/s
const INPUT_AUTHORITY: Array[float] = [9.0, 7.0]           # rad/s^2 at full stick
const WOBBLE: Array[float] = [0.55, 0.18]                  # rad/s^2 rms of the random wobble at 10 m/s
const KINK_JOLT: Array[float] = [1.1, 0.35]                # rad/s of roll rate per radian of kink
const CURVE_PUSH: Array[float] = [0.055, 0.02]             # rad/s per (rad of turn * m/s)
const ENTRY_JOLT: Array[float] = [0.9, 0.3]                # rad/s per rad of approach misalignment
const FALL_DEG: Array[float] = [42.0, 62.0]

## Where the pegs are in the bike's frame. y = 0 (default) derives the height
## from the bike: the axles with the suspension hanging (pegs at axle height,
## so the wheels clear the ground by about a wheel radius under the rail). The
## contact is `peg_offset` to the side of this point.
@export var guard_local := Vector3.ZERO
@export var peg_offset := 0.09
## |roll| up to here is a 50-50; beyond it feeble (leaning away from the rail)
## or smith (leaning over it).
@export var fifty_fifty_deg := 12.0
@export var stall_speed := 0.7
@export var pop_speed := 2.6
## Seconds after a grind ends in which a new lock without touching the ground
## counts as a rail-to-rail transfer.
@export var transfer_window := 2.0
## -1 = follow the HandlingControl node; 0 / 1 force Realistic / Arcade.
@export var mode_override := -1
## Seed of the balance wobble (deterministic for tests).
@export var wobble_seed := 1
## Releasing the crouch input while grinding pops off.
@export var pop_on_crouch_release := true
@export var enabled := true
## THE part hook: every rail's friction coefficient is multiplied by this
## (1.0 = stock pegs). The garage sets it through
## set_part_friction_multiplier() when it applies a build - waxed stunt pegs
## give PartData.WAXED_PEG_GRIND_FRICTION (0.6). It scales mu wherever mu is
## used: the speed lost along the rail and the friction share of the wobble.
@export_range(0.1, 2.0) var friction_multiplier := 1.0

var bike: RigidBody3D
## Counters for tests and the report.
var stats := {"locks": 0, "ends": 0, "falls": 0, "pops": 0, "stalls": 0, "transfers": 0, "resets": 0}

var _rail: GrindRailData
var _seg := 0
var _s := 0.0
var _dir := 1.0                 # +1 = travelling in point order
var _side := 1.0                # +1 = bike to the right of its travel direction's rail
var _v := 0.0
var _roll := 0.0                # rad, + = leaning right (bike frame)
var _roll_rate := 0.0
var _time := 0.0
var _distance := 0.0
var _segments := 0
var _transferred := false
var _entry_speed := 0.0
var _max_speed := 0.0
var _pop_requested := false
var _blend := 0.0
var _ground_time := 0.0
var _clock := 0.0
var _cooldown_until := 0.0
var _last_rail: GrindRailData
var _last_end_clock := -100.0
var _touched_ground := true
var _prev_crouch := 0.0
var _sync_t := 0.0
var _mode := 0
var _has_inputs := false
var _peg := Vector3(0.0, -0.44, 0.0)
var _handling: Node
var _rng := RandomNumberGenerator.new()
var _candidates: Array = []
var _exceptions: Array = []
var _exception_drop_at := -1.0
var _state := {
	"grinding": false, "rail_id": &"", "spot_id": &"", "material": &"", "kind": &"", "stance": STANCE_FIFTY,
	"distance_m": 0.0, "speed": 0.0, "roll_error_deg": 0.0, "segments_crossed": 0, "transferred": false, "time": 0.0,
	# additions
	"rail_length_m": 0.0, "entry_speed": 0.0, "max_speed": 0.0, "tier": 1, "mode": 0, "position": Vector3.ZERO,
	"tangent": Vector3.FORWARD, "slope_deg": 0.0,
}


func _init() -> void:
	add_to_group(GROUP)
	process_mode = Node.PROCESS_MODE_PAUSABLE
	process_physics_priority = -5          # before the scorer / FX read the state


func _ready() -> void:
	if bike == null:
		bike = get_parent() as RigidBody3D
	_rng.seed = wobble_seed
	_has_inputs = bike != null and bike.has_method(&"get_steer") and bike.has_method(&"get_body_lat") \
			and bike.has_method(&"get_crouch")
	GrindRailIndex.sync_group(get_tree())
	_refresh_geometry()
	# A build applied before this node existed (Garage.apply_to_bike leaves
	# the flags on the bike).
	if bike != null and bike.has_meta(&"garage_flags"):
		var flags: Variant = bike.get_meta(&"garage_flags")
		if flags is Dictionary:
			set_part_friction_multiplier(PartData.grind_friction_multiplier(flags))


func _exit_tree() -> void:
	if _rail != null:
		_finish(&"reset", false)
	_drop_exceptions()


# ------------------------------------------------------------------ public ---

## The contract dictionary (reused: copy it if you keep it).
func get_grind_state() -> Dictionary:
	return _state


func is_grinding() -> bool:
	return _rail != null


## Friction multiplier of the fitted pegs (see `friction_multiplier`).
func set_part_friction_multiplier(multiplier: float) -> void:
	friction_multiplier = clampf(multiplier, 0.1, 2.0)


func get_part_friction_multiplier() -> float:
	return friction_multiplier


## Hop off the rail at the next physics tick.
func request_pop_off() -> void:
	if _rail != null:
		_pop_requested = true


func current_rail() -> GrindRailData:
	return _rail


## 0 = Realistic, 1 = Arcade (HandlingMode).
func handling_mode() -> int:
	return _mode


## The peg reference point in the bike's frame (between the two pegs).
func peg_local() -> Vector3:
	return _peg


## The point of the bike that rests on the rail during the current / last grind.
func contact_local() -> Vector3:
	return _peg + Vector3(-peg_offset * _side, 0.0, 0.0)


func _refresh_geometry() -> void:
	if guard_local.y != 0.0:
		_peg = guard_local
		return
	if bike == null or not bike.has_method(&"get_wheel_rest_position") or not bike.has_method(&"get_spec"):
		return
	var spec: Dictionary = bike.call(&"get_spec")
	var y := 0.0
	for i in 2:
		var rest: Vector3 = bike.call(&"get_wheel_rest_position", i)
		var susp: Dictionary = spec.get("front_susp" if i == 0 else "rear_susp", {})
		y += (rest.y - 0.3 * float(susp.get("travel", 0.2))) * 0.5
	_peg = Vector3(guard_local.x, clampf(y, -0.8, -0.2), guard_local.z)


## Tests: start the wobble sequence again.
func reseed(p_seed: int) -> void:
	wobble_seed = p_seed
	_rng.seed = p_seed


# -------------------------------------------------------------------- tick ---

func _physics_process(dt: float) -> void:
	if bike == null or not is_instance_valid(bike) or dt <= 0.0:
		return
	_clock += dt
	_sync_t -= dt
	if _sync_t <= 0.0:
		_sync_t = 0.5
		GrindRailIndex.sync_group(get_tree())
		_refresh_mode()
		if _rail == null:
			_refresh_geometry()
	if _exception_drop_at >= 0.0 and _clock >= _exception_drop_at and _rail == null:
		_drop_exceptions()
	var tel: Dictionary = bike.call(&"get_telemetry")
	var front: bool = tel.get(&"front_grounded", false)
	var rear: bool = tel.get(&"rear_grounded", false)
	var crouch := 0.0
	if pop_on_crouch_release and _has_inputs:
		crouch = float(bike.call(&"get_crouch"))
	if _rail == null:
		if front or rear:
			_touched_ground = true
		if enabled and GrindRailIndex.rail_count() > 0 and _clock >= _cooldown_until \
				and not bool(tel.get(&"crashed", false)):
			_try_lock(front, rear)
	else:
		if pop_on_crouch_release and _prev_crouch > 0.5 and crouch < 0.2 and _time > 0.1:
			_pop_requested = true
		_grind_step(dt, front or rear, bool(tel.get(&"crashed", false)))
	_prev_crouch = crouch


func _refresh_mode() -> void:
	if mode_override >= 0:
		_mode = clampi(mode_override, 0, 1)
		return
	if _handling == null or not is_instance_valid(_handling):
		_handling = get_tree().get_first_node_in_group(&"handling_control")
	_mode = clampi(int(_handling.get(&"mode")), 0, 1) if _handling != null else 0


# ----------------------------------------------------------------- lock-on ---

func _try_lock(front: bool, rear: bool) -> void:
	var xf := bike.global_transform
	var guard := xf * _peg
	GrindRailIndex.query(guard, _candidates)
	if _candidates.is_empty():
		return
	var m := _mode if mode_override < 0 else clampi(mode_override, 0, 1)
	var vel := bike.linear_velocity
	var grounded := front or rear
	var best: GrindRailData = null
	var best_d := INF
	var best_hit: Array = []
	for d: GrindRailData in _candidates:
		if d == _last_rail and _clock < _last_end_clock + 0.6:
			continue
		if guard.y < d.aabb.position.y - 0.6 or guard.y > d.aabb.end.y + 0.6:
			continue
		var hit := d.closest(guard)
		var raw: float = hit[2]
		if raw < -0.1 or raw > d.length + 0.1:
			continue                                  # beside the end of the rail, not over it
		var seg: int = hit[1]
		var p := d.point_at(hit[0], seg)
		var off := guard - p
		var dy := off.y
		if dy < -CAPTURE_BELOW[m] or dy > CAPTURE_ABOVE[m]:
			continue
		var dh := Vector2(off.x, off.z).length()
		if dh > CAPTURE_RADIUS[m]:
			continue
		var t := d.tangent(seg)
		var along := vel.dot(t)
		if absf(along) < MIN_SPEED[m]:
			continue
		var th := Vector2(t.x, t.z)
		var vh := Vector2(vel.x, vel.z)
		if th.length_squared() < 0.0001 or vh.length_squared() < 0.01:
			continue
		if absf(th.normalized().dot(vh.normalized())) < cos(deg_to_rad(MAX_APPROACH_DEG[m])):
			continue
		var fwd := -xf.basis.z
		if absf(Vector2(fwd.x, fwd.z).normalized().dot(th.normalized())) < cos(deg_to_rad(MAX_HEADING_DEG[m])):
			continue
		# Descending onto it or popped level with it: not shooting up past it.
		var rise := vel.y - t.y * along
		if rise > 1.5:
			continue
		if grounded:
			# Wheels on the ground: only Arcade snaps the bike up onto a low rail,
			# and only when the rider is steering into it.
			if m == 0:
				continue
			var side_dir := Vector2(-th.y, th.x).normalized()
			var lateral := Vector2(off.x, off.z).dot(side_dir)
			var closing := -vh.dot(side_dir) * signf(lateral)
			if dh > 0.2 and closing < 0.25:
				continue
		elif m == 0 and dy < -0.02 and rise > 0.4 and dh > 0.12:
			continue                                  # Realistic: still rising from below, beside the rail
		var score := dh + absf(dy) * 0.5
		if score < best_d:
			best_d = score
			best = d
			best_hit = hit
	if best != null:
		_lock(best, best_hit, m)


func _lock(d: GrindRailData, hit: Array, m: int) -> void:
	var xf := bike.global_transform
	var vel := bike.linear_velocity
	_rail = d
	_s = clampf(hit[0], 0.0, d.length)
	_seg = hit[1]
	var t := d.tangent(_seg)
	var along := vel.dot(t)
	_dir = 1.0 if along >= 0.0 else -1.0
	_v = absf(along)
	var fwd := t * _dir
	var up := (Vector3.UP - fwd * fwd.y).normalized()
	var right := fwd.cross(up)
	# Which side of the rail the bike hangs on: where it came from, except on a
	# ledge, whose solid is on the left of the point order.
	var p := d.point_at(_s, _seg)
	var lateral := (xf * _peg - p).dot(right)
	_side = 1.0 if lateral >= 0.0 else -1.0
	if d.kind == GrindMaterials.KIND_LEDGE:
		_side = _dir
	# Balance starts from how the bike arrived.
	var limit := deg_to_rad(FALL_DEG[m])
	_roll = clampf(atan2(xf.basis.y.dot(right), xf.basis.y.dot(up)), -limit * 0.6, limit * 0.6)
	var vh := Vector3(vel.x, 0.0, vel.z)
	var th := Vector3(fwd.x, 0.0, fwd.z)
	var mis := 0.0
	if vh.length_squared() > 0.01 and th.length_squared() > 0.0001:
		mis = vh.normalized().signed_angle_to(th.normalized(), Vector3.UP)
	_roll_rate = clampf(bike.angular_velocity.dot(fwd) * 0.4 + mis * ENTRY_JOLT[m], -2.5, 2.5)
	_time = 0.0
	_distance = 0.0
	_segments = 0
	_entry_speed = _v
	_max_speed = _v
	_pop_requested = false
	_blend = 0.0
	_ground_time = 0.0
	_transferred = not _touched_ground and _last_rail != null and _last_rail != d \
			and _clock - _last_end_clock <= transfer_window
	_touched_ground = false
	stats["locks"] += 1
	if _transferred:
		stats["transfers"] += 1
	_add_exceptions(d)
	_fill_state(true)
	_drive(1.0 / maxf(Engine.physics_ticks_per_second, 1.0))
	grind_started.emit(_state.duplicate())


# ------------------------------------------------------------------- grind ---

func _grind_step(dt: float, wheel_down: bool, crashed: bool) -> void:
	var d := _rail
	var m := _mode if mode_override < 0 else clampi(mode_override, 0, 1)
	if crashed or not d.is_valid() or (d.node != null and not is_instance_valid(d.node)) or d.cells.is_empty():
		_finish(&"reset", false)
		return
	# Teleported or knocked away (reset key, collision with a wall).
	var want := _pose(_s, _seg, _roll)
	if bike.global_position.distance_to(want.origin) > 1.2 and _blend >= 1.0:
		_finish(&"reset", false)
		return
	_ground_time = _ground_time + dt if wheel_down else 0.0
	if _ground_time > 0.2:
		_finish(&"end", true)              # the ground came up under the wheels
		return
	_time += dt
	# --- speed along the rail
	var t := d.tangent(_seg) * _dir
	var mu := GrindMaterials.friction(d.material) * friction_multiplier
	var cosa := sqrt(maxf(1.0 - t.y * t.y, 0.0))
	_v += (-G * t.y - mu * G * cosa - 0.0026 * _v * _v) * dt
	if _v < stall_speed:
		stats["stalls"] += 1
		_finish(&"stall", true)
		return
	_max_speed = maxf(_max_speed, _v)
	# --- advance, crossing vertices
	var step := _v * dt
	var s_new := _s + step * _dir
	var n := d.points.size() - 1
	while true:
		if _dir > 0.0 and _seg < n - 1 and s_new > d.cum[_seg + 1]:
			_cross(_seg + 1, m)
			_seg += 1
		elif _dir < 0.0 and _seg > 0 and s_new < d.cum[_seg]:
			_cross(_seg, m)
			_seg -= 1
		else:
			break
	_distance += step
	if s_new >= d.length or s_new <= 0.0:
		_s = clampf(s_new, 0.0, d.length)
		_finish(&"end", true)
		return
	_s = s_new
	# --- balance
	var u := 0.0
	if _has_inputs:
		u = clampf(float(bike.call(&"get_steer")) + float(bike.call(&"get_body_lat")), -1.0, 1.0)
	var wobble := WOBBLE[m] * _rng.randfn() * clampf(_v / 10.0, 0.3, 1.5) * (1.0 + mu * 3.0)
	var acc := (INSTABILITY[m] - ASSIST[m]) * _roll - ROLL_DAMPING[m] * _roll_rate + INPUT_AUTHORITY[m] * u + wobble
	_roll_rate += acc * dt
	_roll += _roll_rate * dt
	if absf(_roll) > deg_to_rad(FALL_DEG[m]):
		stats["falls"] += 1
		_finish(&"fall", true)
		return
	if _pop_requested:
		stats["pops"] += 1
		_finish(&"pop", true)
		return
	_blend = minf(_blend + dt * 8.0, 1.0)
	_fill_state(true)
	_drive(dt)


func _cross(vertex: int, m: int) -> void:
	var d := _rail
	var a := d.tangent(vertex - 1)
	var b := d.tangent(vertex)
	var angle := a.angle_to(b)
	if angle < 0.0005:
		return
	# Turn in plan pushes the bike outward (centrifugal); a change of slope kicks it either way.
	var turn := Vector3(a.x, 0.0, a.z).signed_angle_to(Vector3(b.x, 0.0, b.z), Vector3.UP) * _dir
	_roll_rate += turn * _v * CURVE_PUSH[m]
	if angle >= GrindRailData.KINK_ANGLE:
		_segments += 1
		var kick := angle * KINK_JOLT[m] * (1.0 if _rng.randf() < 0.5 else -1.0)
		if absf(turn) > 0.02:
			kick = absf(kick) * signf(turn)
		_roll_rate += kick
		kink_crossed.emit(angle)


## Bike transform with the peg at arc length `s`, rolled by `roll`.
func _pose(s: float, seg: int, roll: float) -> Transform3D:
	var d := _rail
	var fwd := d.tangent(seg) * _dir
	var up0 := (Vector3.UP - fwd * fwd.y).normalized()
	var right0 := fwd.cross(up0)
	var c := cos(roll)
	var sn := sin(roll)
	var up := up0 * c + right0 * sn
	var right := right0 * c - up0 * sn
	var basis := Basis(right, up, -fwd)
	var contact := _peg + Vector3(-peg_offset * _side, 0.0, 0.0)
	return Transform3D(basis, d.point_at(s, seg) - basis * contact)


## Writes the velocities that carry the body to its pose one tick ahead.
func _drive(dt: float) -> void:
	var d := _rail
	var ahead := clampf(_s + _v * dt * _dir, 0.0, d.length)
	var seg := d.segment_at(ahead, _seg)
	var want := _pose(ahead, seg, _roll + _roll_rate * dt)
	var cur := bike.global_transform
	var gain := lerpf(0.35, 0.9, _blend)
	var err := want.origin - cur.origin
	var carry := d.tangent(_seg) * _dir * _v
	var lin := carry + (err - carry * dt) * (gain / dt)
	var corr := lin - carry
	if corr.length() > 9.0:
		lin = carry + corr.normalized() * 9.0
	lin.y += G * dt                       # the sim's gravity for this tick
	var q := (want.basis * cur.basis.inverse()).get_rotation_quaternion()
	if q.w < 0.0:
		q = -q
	var ang := Vector3.ZERO
	var angle := 2.0 * acos(clampf(q.w, -1.0, 1.0))
	if angle > 0.0001:
		ang = Vector3(q.x, q.y, q.z).normalized() * (angle * gain / dt)
		if ang.length() > 14.0:
			ang = ang.normalized() * 14.0
	if lin.is_finite() and ang.is_finite():
		bike.linear_velocity = lin
		bike.angular_velocity = ang


func _finish(reason: StringName, release: bool) -> void:
	var d := _rail
	if d == null:
		return
	var m := _mode if mode_override < 0 else clampi(mode_override, 0, 1)
	_fill_state(false)
	if release and d.is_valid():
		var fwd := d.tangent(_seg) * _dir
		var up := (Vector3.UP - fwd * fwd.y).normalized()
		var right := fwd.cross(up)
		var lin := fwd * maxf(_v, 0.0)
		var ang := Vector3.ZERO
		match reason:
			&"pop":
				lin += up * pop_speed + right * (_side * 0.7)
			&"fall":
				var s := signf(_roll)
				lin += right * (s * 1.4) + up * 0.3
				ang = fwd * (s * maxf(absf(_roll_rate), 1.5))
			&"stall":
				lin += right * (_side * 0.9) + up * 0.4
			_:
				ang = fwd * clampf(_roll_rate, -1.0, 1.0) * (0.5 if m == 0 else 0.0)
		if lin.is_finite():
			bike.linear_velocity = lin
			bike.angular_velocity = ang
	if reason == &"reset":
		stats["resets"] += 1
	else:
		stats["ends"] += 1
	_last_rail = d
	_last_end_clock = _clock
	_cooldown_until = _clock + 0.12
	_touched_ground = reason == &"reset"
	_rail = null
	_pop_requested = false
	_exception_drop_at = _clock + 0.35
	var final := _state.duplicate()
	_state["grinding"] = false
	grind_ended.emit(final, reason)


func _fill_state(grinding: bool) -> void:
	var d := _rail
	var st := _state
	st["grinding"] = grinding
	st["rail_id"] = d.rail_id
	st["spot_id"] = d.spot_id
	st["material"] = d.material
	st["kind"] = d.kind
	st["tier"] = d.tier
	var deg := rad_to_deg(_roll)
	var stance := STANCE_FIFTY
	if absf(deg) > fifty_fifty_deg:
		# Leaning to the side the bike hangs on = away from the rail = feeble.
		stance = STANCE_FEEBLE if signf(deg) == _side else STANCE_SMITH
	st["stance"] = stance
	st["distance_m"] = _distance
	st["speed"] = _v
	st["roll_error_deg"] = deg
	st["segments_crossed"] = _segments
	st["transferred"] = _transferred
	st["time"] = _time
	st["rail_length_m"] = d.length
	st["entry_speed"] = _entry_speed
	st["max_speed"] = _max_speed
	st["mode"] = _mode if mode_override < 0 else clampi(mode_override, 0, 1)
	if d.is_valid():
		var t := d.tangent(_seg) * _dir
		st["position"] = d.point_at(_s, _seg)
		st["tangent"] = t
		st["slope_deg"] = rad_to_deg(asin(clampf(t.y, -1.0, 1.0)))


# ------------------------------------------------------ collision exceptions ---

# The pegs sit ON the solid (ledge edge, barrier top): the chassis must not
# collide with rail solids while it is held there.
func _add_exceptions(d: GrindRailData) -> void:
	_exception_drop_at = -1.0
	for body: Node in get_tree().get_nodes_in_group(&"grind_solid"):
		if body is PhysicsBody3D and not _exceptions.has(body):
			bike.add_collision_exception_with(body)
			_exceptions.append(body)
	if d.solid != null and is_instance_valid(d.solid) and not _exceptions.has(d.solid):
		bike.add_collision_exception_with(d.solid)
		_exceptions.append(d.solid)


func _drop_exceptions() -> void:
	_exception_drop_at = -1.0
	for body: Variant in _exceptions:
		if is_instance_valid(body) and is_instance_valid(bike):
			bike.remove_collision_exception_with(body)
	_exceptions.clear()

extends Node
## Real-physics ride through the stunt catalog: the testbed, the tier 4 bike,
## the IK rider, a StuntScorer and scripted rider inputs (throttle, brakes,
## steering, body weight, trick requests - nothing else touches the bike).
## One scenario per stunt; each starts from a bike reset.
##
##   godot --headless --path game --fixed-fps 120 res://tests/stunt_catalog_ride_test.tscn [-- --trace] [-- --only=whip]
##
## REQUIRED stunts must be detected from real physics or the test fails.
## The others are attempted and reported (see game/stunts/README.md for the
## achievability table; grinds need the grind controller of game/grind and
## are not ridden here). Exit code 0 = pass. Save redirected to a scratch file.

const TEST_SAVE := "user://test_stunt_catalog_ride.json"
const STRIP_X := -20.0           # wheelie strip (dry asphalt)
const KICKER_X := -70.0
const KICKER_Z := -60.0          # foot of the take-off; lip at z = -67
const GRAVEL_X := 30.0 + 24.0 * 5.5
const SCENARIO_TIMEOUT := 30.0
var MANUAL_TARGET := deg_to_rad(76.0)     # just past the tier 4 bike's balance point

## Scenario -> stunt ids, any of which satisfies it.
const SCENARIOS := [
	["wheelie", [&"wheelie"]],
	["manual", [&"manual"]],
	["stoppie", [&"stoppie"]],
	["drift", [&"leg_out_drift"]],
	["jump", [&"air"]],
	["leg_trick", [&"one_footer", &"no_footer", &"can_can"]],
	["whip", [&"whip"]],
	["scrub", [&"scrub"]],
	["twelve", [&"twelve_oclock"]],
]
## Whip and scrub are attempted and reported, not required: with rider inputs
## alone the bike reaches about 35 deg of controlled whip off this kicker (the
## stunt needs 55 deg out and back inside 15 deg).
const REQUIRED: PackedStringArray = ["wheelie", "manual", "stoppie", "drift", "jump", "leg_trick", "twelve"]

var _testbed: Testbed
var _bike: EBikeBody3D
var _rig: RiderRig
var _scorer: StuntScorer
var _save: Node
var _trace := false
var _only := ""

var _index := -1
var _name := ""
var _step := 0
var _time := 0.0
var _t0 := 0.0
var _step_t0 := 0.0
var _prev_pitch := 0.0
var _events: Array = []          # [scenario, id, detail] from the detector
var _paid: Array = []            # [scenario, id, xp]
var _landings: Array = []        # [scenario, grade]
var _notes := {}                 # scenario -> String
var _peak := {}                  # scenario -> free-form peak values
var _crashes := 0
var _failures: PackedStringArray = []
var _done := false
var _flag := false
var _flag_reset := false
var _saved_target := 0.0
var _p1 := 0.45
var _w_speed := 17.0
var _w_z := 2.0
var _w_steer := 0.9
var _w_ky := 3.0
var _w_kl := 6.0
var _thrown := false
var _w_t1 := 0.7
var _w_t2 := 1.2
var _p2 := 1.5
var _p3 := 1.2
var _mem := 0.0


func _ready() -> void:
	_save = get_node(^"/root/SaveGame")
	_save.use_path(TEST_SAVE)
	RiderProgression.reset_instance()
	for arg in OS.get_cmdline_user_args():
		if arg == "--trace":
			_trace = true
		elif arg.begins_with("--target="):
			MANUAL_TARGET = deg_to_rad(float(arg.trim_prefix("--target=")))
		elif arg.begins_with("--p1="):
			_p1 = float(arg.trim_prefix("--p1="))
		elif arg.begins_with("--p3="):
			_p3 = float(arg.trim_prefix("--p3="))
		elif arg.begins_with("--ws="):
			_w_speed = float(arg.trim_prefix("--ws="))
		elif arg.begins_with("--wz="):
			_w_z = float(arg.trim_prefix("--wz="))
		elif arg.begins_with("--wst="):
			_w_steer = float(arg.trim_prefix("--wst="))
		elif arg.begins_with("--ky="):
			_w_ky = float(arg.trim_prefix("--ky="))
		elif arg.begins_with("--kl="):
			_w_kl = float(arg.trim_prefix("--kl="))
		elif arg.begins_with("--t1="):
			_w_t1 = float(arg.trim_prefix("--t1="))
		elif arg.begins_with("--t2="):
			_w_t2 = float(arg.trim_prefix("--t2="))
		elif arg.begins_with("--p2="):
			_p2 = float(arg.trim_prefix("--p2="))
		elif arg.begins_with("--only="):
			_only = arg.trim_prefix("--only=")
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_rig = _testbed.rider
	_testbed.rider_input.enabled = false
	_scorer = _testbed.scorer
	_scorer.autosave_on_bank = false
	_scorer.bike_tier_override = 4
	_scorer.detector.stunt_ended.connect(func(id: StringName, detail: Dictionary) -> void:
		_events.append([_name, id, detail.duplicate()])
		_log("detected %s %s" % [id, _brief(detail)]))
	_scorer.stunt_scored.connect(func(id: StringName, xp: int, _detail: Dictionary) -> void:
		_paid.append([_name, id, xp])
		_log("paid %s +%d XP" % [id, xp]))
	_scorer.landing_judged.connect(func(_q: int, detail: Dictionary) -> void:
		_landings.append([_name, detail.get("grade", &""), detail.get("flaws", [])])
		_log("landing %s %s" % [detail.get("grade", &""), _brief(detail)]))
	_scorer.detector.stunt_failed.connect(func(id: StringName, why: StringName) -> void: _log("failed %s (%s)" % [id, why]))
	_bike.crashed.connect(func(reason: int) -> void:
		_crashes += 1
		_log("bike crashed, reason %d" % reason))
	_bike.preset = EBikeBody3D.PRESET_APEX_60KW
	if _bike.has_method(&"rebuild"):
		_bike.call(&"rebuild")
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_next()


func _physics_process(delta: float) -> void:
	if _done:
		return
	_time += delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	if not xf.origin.is_finite():
		_failures.append("%s: bike state is not finite" % _name)
		_finish()
		return
	var pitch: float = t.pitch_angle
	var pitch_rate := (pitch - _prev_pitch) / delta
	_prev_pitch = pitch
	var finished: bool = call("_run_" + _name, t, xf, pitch, pitch_rate, _time - _step_t0)
	if _trace and Engine.get_physics_frames() % 12 == 0:
		var v: Vector3 = _bike.linear_velocity
		print("   %s/%d t %.2f pos (%.1f %.2f %.1f) v %.1f vy %+.1f pitch %+.1f lean %+.1f drift %+.1f F%d R%d air %.2f thr %.2f fb %.2f rb %.2f" % [
			_name, _step, _time - _t0, xf.origin.x, xf.origin.y, xf.origin.z, float(t.forward_speed), v.y, rad_to_deg(pitch),
			rad_to_deg(t.lean_angle), rad_to_deg(t.drift_angle), int(t.front_grounded), int(t.rear_grounded), t.air_time,
			_bike.throttle, _bike.front_brake, _bike.rear_brake], " steer %.2f leg %.2f" % [_bike.steer, _bike.leg_out])
	if finished or _time - _t0 > SCENARIO_TIMEOUT:
		if not finished:
			_notes[_name] = "timed out in step %d" % _step
		_next()


# -------------------------------------------------------------- scenarios ---

func _run_wheelie(t: Dictionary, xf: Transform3D, pitch: float, pitch_rate: float, dt: float) -> bool:
	match _step:
		0:
			if _settle(dt):
				_go(1)
		1:
			_bike.set_input(_lane(xf, STRIP_X), _cruise(t.forward_speed, 5.5), 0.0, 0.0)
			if dt > 3.0:
				_go(2)
		2:
			_bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0)
			if pitch > deg_to_rad(15.0) or dt > 3.0:
				_go(3)
		3:
			# Balance-point wheelie: throttle up, rear brake down.
			var u := 0.15 + 2.5 * (deg_to_rad(50.0) - pitch) - 0.9 * pitch_rate
			_bike.set_input(0.0, clampf(u, 0.0, 1.0), 0.0, clampf(-u * 0.8, 0.0, 1.0), 0.0, -1.0)
			if dt > 3.5:
				_go(4)
		4:
			_bike.set_input(0.0, 0.0, 0.0, 0.25, 0.0, 0.6)
			if t.front_grounded and pitch < deg_to_rad(5.0) and dt > 0.3:
				_go(5)
		5:
			return _roll_out(t, xf, STRIP_X, dt)
	return false


## Lifted with the throttle, then held with the throttle SHUT: rear brake
## when it goes past the balance point, body weight back when it drops.
func _run_manual(t: Dictionary, xf: Transform3D, pitch: float, pitch_rate: float, dt: float) -> bool:
	match _step:
		0:
			if _settle(dt):
				_go(1)
		1:
			_bike.set_input(_lane(xf, STRIP_X), _cruise(t.forward_speed, 7.0), 0.0, 0.0)
			if dt > 3.0:
				_go(2)
		2:
			# Pop it up to the balance point with a short burst of throttle.
			var u := 0.15 + 2.5 * (MANUAL_TARGET - pitch) - 0.9 * pitch_rate
			_bike.set_input(0.0, 1.0 if pitch < deg_to_rad(15.0) else clampf(u, 0.0, 1.0), 0.0, clampf(-u * 0.8, 0.0, 1.0), 0.0, -1.0)
			if pitch > MANUAL_TARGET - deg_to_rad(3.0) or dt > 3.0:
				_go(3)
		3:
			# Throttle shut. Just past the balance point the bike wants to go
			# over backwards; the rear brake catches it, weight back lets it
			# come up again.
			var u := 4.0 * (pitch - MANUAL_TARGET) + 1.0 * pitch_rate
			_bike.set_input(0.0, 0.0, 0.0, clampf(u, 0.0, 1.0), 0.0, clampf(-u * 3.0, -1.0, 1.0))
			_mem += 1.0 / 120.0
			if (t.front_grounded and dt > 0.2) or dt > 12.0 or t.crashed:
				_notes[_name] = "coasted %.1f s on the rear wheel" % _mem
				_go(4)
		4:
			return _roll_out(t, xf, STRIP_X, dt)
	return false


func _run_stoppie(t: Dictionary, xf: Transform3D, pitch: float, pitch_rate: float, dt: float) -> bool:
	match _step:
		0:
			if _settle(dt):
				_go(1)
		1:
			_bike.set_input(_lane(xf, STRIP_X), _cruise(t.forward_speed, 15.0), 0.0, 0.0)
			if float(t.forward_speed) > 14.0 or dt > 6.0:
				_go(2)
		2:
			# Hard on the front brake, weight forward, until the rear comes up;
			# then modulate the lever to hold the bike on its nose.
			var target := -deg_to_rad(34.0)
			var u := 0.55 + 3.0 * (pitch - target) + 0.5 * pitch_rate
			if pitch > -deg_to_rad(8.0):
				u = 1.0
			_bike.set_input(0.0, 0.0, clampf(u, 0.0, 1.0), 0.0, 0.0, 1.0 if pitch > target else 0.2)
			_peak[_name] = maxf(_peak.get(_name, 0.0), -rad_to_deg(pitch))
			if float(t.forward_speed) < 1.5 or dt > 6.0:
				_go(3)
		3:
			_bike.set_input(0.0, 0.0, 0.0, 0.3, 0.0, -0.5)
			return dt > 1.5
	return false


## Flat-track slide on the gravel strip: pitch it in, power on, hold the
## slide with the bars. The rider's inside leg comes out by itself.
func _run_drift(t: Dictionary, xf: Transform3D, _pitch: float, _pitch_rate: float, dt: float) -> bool:
	match _step:
		0:
			if _settle(dt):
				_go(1)
		1:
			_bike.set_input(_lane(xf, GRAVEL_X - 6.0), _cruise(t.forward_speed, 11.0), 0.0, 0.0)
			if float(t.forward_speed) > 10.0 or dt > 6.0:
				_go(2)
		2:
			# Left-hand slide: turn in on a trailing rear brake, then drive it.
			var drift: float = t.drift_angle
			var want := deg_to_rad(26.0)
			var mag := absf(drift)
			_peak[_name] = maxf(_peak.get(_name, 0.0), rad_to_deg(mag))
			# Lean it into a left-hander first, then feed the power in and hold
			# the slide: more throttle when it grips, bars into the slide and
			# a little less throttle (never shut) when it steps out too far.
			var turn_in := dt < _p3
			var steer := -0.4 if turn_in else clampf(-0.4 + _p2 * (mag - want * 0.5), -0.4, 0.6)
			var throttle := 0.15 if turn_in else clampf(_p1 + 1.0 * (want - mag), _p1 * 0.6, _p1 + 0.2)
			_bike.set_input(steer, throttle, 0.0, 0.0, -1.0, 0.3)
			if dt > 4.5 or t.crashed:
				_go(3)
		3:
			_bike.set_input(0.0, 0.0, 0.2, 0.2)
			return dt > 1.5
	return false


func _run_jump(t: Dictionary, xf: Transform3D, pitch: float, _pitch_rate: float, dt: float) -> bool:
	return _kicker_run(t, xf, pitch, dt, 13.0, Callable())


func _run_leg_trick(t: Dictionary, xf: Transform3D, pitch: float, _pitch_rate: float, dt: float) -> bool:
	return _kicker_run(t, xf, pitch, dt, 14.5, func() -> void:
		if not _flag and float(t.air_time) > 0.05:
			_rig.request_trick(&"no_footer")
			_flag = true
		elif _flag and int(_rig.get_trick_state().phase) == 2 and float(_rig.get_trick_state().hold_time) > 0.08:
			_rig.release_trick())


## Whip: the bars and the rider's weight are thrown just before the lip so
## the bike leaves the ground yawing; opposite input brings it back.
func _run_whip(t: Dictionary, xf: Transform3D, pitch: float, _pitch_rate: float, dt: float) -> bool:
	if _step == 1 and not t.airborne and _mem == 0.0 and xf.origin.z < KICKER_Z - _w_z and xf.origin.z > KICKER_Z - 8.0:
		# Carve across the take-off face so the bike leaves the lip turning.
		_bike.set_input(-_w_steer, 0.6, 0.0, 0.0, -1.0, 0.0)
		return false
	return _kicker_run(t, xf, pitch, dt, _w_speed, func() -> void:
		if not _flag:
			_peak[_name] = maxf(_peak.get(_name, 0.0), maxf(rad_to_deg(_scorer.detector.whip_angle), rad_to_deg(absf(t.lean_angle))))
			_flag = xf.origin.y < 1.0 and float(t.air_time) > 0.6
		# Throw it until it is past 55 deg, then bring yaw and roll back to
		# the flight path with the bars and the rider's weight.
		var v: Vector3 = _bike.linear_velocity
		var f := -xf.basis.z
		var yaw := Vector2(f.x, f.z).angle_to(Vector2(v.x, v.z))
		var lean: float = t.lean_angle
		if not _thrown and (_peak.get(_name, 0.0) >= 57.0 or float(t.air_time) > _w_t1):
			_thrown = true
		if _thrown:
			_bike.steer = clampf(_w_ky * yaw, -1.0, 1.0)
			_bike.body_lat = clampf(_w_kl * lean, -1.0, 1.0)
		else:
			_bike.steer = -_w_steer
			_bike.body_lat = -1.0)


## Scrub: laid over off the lip (bars + weight thrown on the take-off face).
func _run_scrub(t: Dictionary, xf: Transform3D, pitch: float, _pitch_rate: float, dt: float) -> bool:
	if _step == 1 and not t.airborne and _mem == 0.0 and xf.origin.z < KICKER_Z - 2.5 and xf.origin.z > KICKER_Z - 8.0:
		_bike.set_input(0.7, 0.2, 0.0, 0.0, 1.0, 1.0, -1.0)
		return false
	return _kicker_run(t, xf, pitch, dt, 15.0, func() -> void:
		if not _flag:
			_peak[_name] = maxf(_peak.get(_name, 0.0), rad_to_deg(absf(t.lean_angle)))
			_flag = xf.origin.y < 1.0 and float(t.air_time) > 0.6
		_bike.body_lat = clampf(6.0 * float(t.lean_angle), -1.0, 1.0) if float(t.air_time) > 0.25 else 1.0)


## 12 o'clock: the same coasting wheelie taken further back, onto the scrape
## bar, and held there with the rear brake.
func _run_twelve(t: Dictionary, xf: Transform3D, pitch: float, pitch_rate: float, dt: float) -> bool:
	if _saved_target == 0.0:
		_saved_target = MANUAL_TARGET
		MANUAL_TARGET = deg_to_rad(79.0)
	var done := _run_manual(t, xf, pitch, pitch_rate, dt)
	if done:
		MANUAL_TARGET = _saved_target
	return done


# ---------------------------------------------------------------- helpers ---

## Run-up, take-off and landing on the kicker. `in_air` is called every
## airborne tick after the default air inputs have been set.
func _kicker_run(t: Dictionary, xf: Transform3D, pitch: float, dt: float, speed: float, in_air: Callable) -> bool:
	match _step:
		0:
			if _settle(dt, Vector3(KICKER_X, 0.0, 30.0)):
				_bike.power_map = EBikeBody3D.POWER_MAP_RACE
				_go(1)
		1:
			if t.airborne:
				# Fly it like a rider: throttle and weight hold the nose.
				var error := deg_to_rad(4.0) - pitch
				_bike.set_input(0.0, clampf(error * 6.0, 0.0, 1.0), 0.0, 0.0, 0.0, clampf(error * 5.0, -1.0, 1.0), 0.0)
				if in_air.is_valid():
					in_air.call()
				if float(t.air_time) > 0.3:
					_mem = maxf(_mem, t.air_time)
			else:
				_bike.set_input(_lane(xf, KICKER_X), _cruise(t.forward_speed, speed), _slow(t.forward_speed, speed), 0.0)
				if _mem > 0.3:
					_go(2)
			if dt > 20.0:
				_go(2)
		2:
			_bike.set_input(_lane(xf, KICKER_X) * 0.6, 0.0, 0.2, 0.1)
			if dt > 1.6:
				_notes[_name] = "air time %.2f s%s" % [_mem, (", peak %.0f deg" % _peak[_name]) if _peak.has(_name) else ""]
				return true
	return false


func _settle(dt: float, at: Vector3 = Vector3(STRIP_X, 0.0, 250.0)) -> bool:
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	if _bike.has_method(&"set_state_of_charge"):
		_bike.call(&"set_state_of_charge", 0.9)
	if not _flag_reset:
		_flag_reset = true
		if _name == "drift":
			at = Vector3(GRAVEL_X - 6.0, 0.0, -10.0)
		var y: float = _bike.get_spec().geo.com_height + 0.03
		_bike.clear_crash()
		_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(at.x, y, at.z)))
	return dt >= 0.8


func _roll_out(t: Dictionary, xf: Transform3D, lane_x: float, dt: float) -> bool:
	_bike.set_input(_lane(xf, lane_x), _cruise(t.forward_speed, 6.0), _slow(t.forward_speed, 6.0), 0.0)
	return dt > 1.2


func _lane(xf: Transform3D, lane_x: float) -> float:
	var f := -xf.basis.z
	var heading := atan2(f.x, -f.z)
	return clampf(-(xf.origin.x - lane_x) * 0.08 - heading * 0.9, -0.35, 0.35)


## Throttle towards a target speed. Capped: the tier 4 bike loops out from a
## standstill on more than this.
func _cruise(speed: float, target: float) -> float:
	return clampf((target - speed) * 0.35 + 0.08, 0.0, 0.45 if speed < 7.0 else 0.6)


func _slow(speed: float, target: float) -> float:
	return clampf((speed - target - 1.0) * 0.12, 0.0, 0.35)


func _go(step: int) -> void:
	_step = step
	_step_t0 = _time
	_log("-> step %d" % step)


func _next() -> void:
	# Let the previous scenario's combo go before the next one starts.
	_scorer.forfeit(&"test_reset")
	_scorer.engine.reset()
	_index += 1
	while _index < SCENARIOS.size() and _only != "" and SCENARIOS[_index][0] != _only:
		_index += 1
	if _index >= SCENARIOS.size():
		_finish()
		return
	_name = SCENARIOS[_index][0]
	_step = 0
	_t0 = _time
	_step_t0 = _time
	_flag = false
	_thrown = false
	_flag_reset = false
	_mem = 0.0
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_bike.clear_crash()
	if _rig != null and _rig.is_ragdolled() and _rig.has_method(&"recover"):
		_rig.call(&"recover")
	_log("==== %s ====" % _name)


func _detected(scenario: String, ids: Array) -> Array:
	for e: Array in _events:
		if e[0] == scenario and ids.has(e[1]):
			return e
	return []


func _finish() -> void:
	_done = true
	_bike.set_input(0.0, 0.0, 0.3, 0.3)
	print("---- stunt catalog ride: %.1f s simulated, %d bike crash(es) ----" % [_time, _crashes])
	for s: Array in SCENARIOS:
		var scenario: String = s[0]
		if _only != "" and scenario != _only:
			continue
		var e := _detected(scenario, s[1])
		var xp := 0
		for p: Array in _paid:
			if p[0] == scenario and (s[1] as Array).has(p[1]):
				xp += int(p[2])
		var others := PackedStringArray()
		for ev: Array in _events:
			if ev[0] == scenario and not (s[1] as Array).has(ev[1]):
				others.append(String(ev[1]))
		var grades := PackedStringArray()
		for l: Array in _landings:
			if l[0] == scenario:
				grades.append(String(l[1]))
		var verdict := "REAL PHYSICS" if not e.is_empty() and xp > 0 else ("detected, not paid" if not e.is_empty() else "NOT TRIGGERED")
		print("  %-10s %-18s %-14s +%-5d %s | also: %s | landings: %s | %s" % [scenario, verdict, e[1] if not e.is_empty() else &"-", xp,
				_brief(e[2]) if not e.is_empty() else "", ", ".join(others), ", ".join(grades), _notes.get(scenario, "")])
		if REQUIRED.has(scenario) and (e.is_empty() or xp <= 0):
			_failures.append("%s: %s" % [scenario, verdict])
	for f in _failures:
		print("  FAIL: " + f)
	print("STUNT CATALOG RIDE: %s" % ("PASS" if _failures.is_empty() else "FAIL"))
	RiderProgression.reset_instance()
	_save.use_path(TEST_SAVE, true)
	get_tree().quit(0 if _failures.is_empty() else 1)


func _brief(detail: Dictionary) -> String:
	var parts := PackedStringArray()
	for key: String in detail:
		var v: Variant = detail[key]
		if v is Dictionary:
			continue
		parts.append("%s=%s" % [key, ("%.2f" % v) if v is float else str(v)])
	return ", ".join(parts)


func _log(what: String) -> void:
	if _trace:
		print("[%7.2f] %s" % [_time, what])

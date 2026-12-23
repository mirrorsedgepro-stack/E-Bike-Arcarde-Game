extends Node
## Realistic vs Arcade on the same bike with the same "keyboard" inputs
## (everything digital: 0 or 1), headless on the testbed.
##
##   godot --headless --path game --fixed-fps 120 res://tests/handling_ride_test.tscn [-- --bike=N]
##
## Scenarios, each run once per mode from a standstill reset:
##   launch   throttle pinned for 6 s on the flat: a strong bike loops out
##            unless the rider modulates; Arcade must stay up.
##   jump     pinned throttle over the 1.4 m kicker, throttle held in the
##            air: land and ride away.
##   slalom   pinned throttle with the steer key slammed side to side.
##   wheelie  lean-back key + pinned throttle for 6 s: Arcade must carry the
##            front wheel (pitch > 20 deg) without looping out.
## Then a mid-ride switch: Arcade is applied at speed and the bike must keep
## its position / velocity (no reset), and the assist section must match.
## Prints one RESULT line per scenario and mode; PASS needs Arcade upright in
## all of them and Realistic down in `launch`.

const MODES: PackedInt32Array = [HandlingMode.REALISTIC, HandlingMode.ARCADE]
const SCENARIOS: PackedStringArray = ["launch", "jump", "slalom", "wheelie"]

var _testbed: Testbed
var _bike: EBikeBody3D
var _queue: Array = []
var _run := {}
var _t := 0.0
var _failures := PackedStringArray()
var _results := {}
var _phase := 0            # 0 runs, 1 mid-ride switch, 2 done
var _switch := {}
var _strict := true        # default bike (60 kW): all assertions; --bike=N: Arcade-stays-up only


func _ready() -> void:
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	_testbed.handling.use_save = false
	var preset := EBikeBody3D.PRESET_APEX_60KW
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--bike="):
			preset = int(arg.substr(7))
			_strict = false
	_bike.preset = preset
	(_bike as PlayerBike).rebuild()
	for sc: String in SCENARIOS:
		for mode: int in MODES:
			_queue.append({"scenario": sc, "mode": mode})
	print("handling_ride_test: bike '%s'" % _bike.get_spec().name)
	_next()


func _next() -> void:
	if _queue.is_empty():
		_begin_switch()
		return
	_run = _queue.pop_front()
	_run.merge({"crashed": false, "crash_t": -1.0, "crash_reason": 0, "max_lean": 0.0, "max_pitch": 0.0,
			"max_speed": 0.0, "air_s": 0.0, "landings": 0, "end_z": 0.0})
	_t = 0.0
	_testbed.handling.set_mode(int(_run.mode), false)
	var xf := Transform3D.IDENTITY
	match str(_run.scenario):
		"jump":
			xf.origin = Vector3(-70.0, 0.0, -12.0)     # kicker lip at z = -67, tabletop after
		"slalom":
			xf.origin = Vector3(30.0, 0.0, 0.0)
		_:
			xf.origin = Vector3(60.0, 0.0, 0.0)
	xf.origin.y = float(_bike.get_spec().geo.com_height) + 0.03
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_bike.reset_bike(xf)
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	_check(HandlingMode.bike_matches(_bike, int(_run.mode)), "%s: spec did not get the %s preset" % [_run.scenario, HandlingMode.title(int(_run.mode))])


func _physics_process(delta: float) -> void:
	if _phase == 2:
		return
	if _phase == 1:
		_tick_switch(delta)
		return
	_t += delta
	var tel := _bike.get_telemetry()
	var limit := 6.0
	var steer := 0.0
	var throttle := 1.0 if _t > 0.5 else 0.0
	match str(_run.scenario):
		"jump":
			limit = 9.0
		"slalom":
			limit = 8.0
			if _t > 2.0:
				steer = 1.0 if int((_t - 2.0) / 0.9) % 2 == 0 else -1.0
	var body_fore := 0.0
	if str(_run.scenario) == "wheelie" and _t > 0.5:
		body_fore = -1.0
	_bike.set_input(steer, throttle, 0.0, 0.0, 0.0, body_fore, 0.0)
	if not bool(tel.crashed) and bool(tel.rear_grounded) and not bool(tel.front_grounded):
		_run.wheelie_s = float(_run.get("wheelie_s", 0.0)) + delta
	if bool(tel.crashed) and not bool(_run.crashed):
		_run.crashed = true
		_run.crash_t = _t
		_run.crash_reason = int(tel.crash_reason)
	if not bool(_run.crashed):
		_run.max_lean = maxf(float(_run.max_lean), absf(rad_to_deg(float(tel.lean_angle))))
		_run.max_pitch = maxf(float(_run.max_pitch), rad_to_deg(float(tel.pitch_angle)))
		_run.max_speed = maxf(float(_run.max_speed), float(tel.speed) * 3.6)
		if bool(tel.airborne):
			_run.air_s = float(_run.air_s) + delta
	if _t >= limit or (bool(_run.crashed) and _t > float(_run.crash_t) + 0.5):
		_run.end_z = _bike.global_position.z
		_run.upright = _bike.global_transform.basis.y.y
		var key := "%s/%s" % [_run.scenario, HandlingMode.IDS[int(_run.mode)]]
		_results[key] = _run
		print("RESULT %-8s %-9s crashed=%s%s  max pitch %5.1f deg  max lean %5.1f deg  top %5.1f km/h  air %.2f s  front up %.2f s  travelled %.0f m" % [
				_run.scenario, HandlingMode.IDS[int(_run.mode)], _run.crashed,
				(" (%s at %.2f s)" % [BikeHud.CRASH_NAMES[clampi(int(_run.crash_reason), 0, 5)], _run.crash_t]) if _run.crashed else "",
				_run.max_pitch, _run.max_lean, _run.max_speed, _run.air_s, float(_run.get("wheelie_s", 0.0)), absf(float(_run.end_z))])
		_next()


# Mid-ride switch: Realistic at ~40 km/h in a gentle turn, flip to Arcade.
func _begin_switch() -> void:
	_phase = 1
	_t = 0.0
	_testbed.handling.set_mode(HandlingMode.REALISTIC, false)
	var xf := Transform3D.IDENTITY
	xf.origin = Vector3(60.0, float(_bike.get_spec().geo.com_height) + 0.03, 0.0)
	_bike.power_map = EBikeBody3D.POWER_MAP_STREET
	_bike.reset_bike(xf)


func _tick_switch(delta: float) -> void:
	_t += delta
	_bike.set_input(0.25 if _t > 2.0 else 0.0, 0.35, 0.0, 0.0)
	if _t >= 3.5 and _switch.is_empty():
		var tel := _bike.get_telemetry()
		_switch = {"pos": _bike.global_position, "vel": _bike.linear_velocity, "lean": float(tel.lean_angle),
				"soc": float(tel.soc), "crash_count": int(tel.crash_count), "landings": int(tel.landing_count)}
		_testbed.handling.set_mode(HandlingMode.ARCADE, false)
		var after := _bike.get_telemetry()
		var dpos := _bike.global_position.distance_to(_switch.pos)
		var dvel := _bike.linear_velocity.distance_to(_switch.vel)
		print("SWITCH at %.1f km/h, lean %.1f deg: position moved %.4f m, velocity changed %.4f m/s, soc %.4f -> %.4f" % [
				(_switch.vel as Vector3).length() * 3.6, rad_to_deg(float(_switch.lean)), dpos, dvel, _switch.soc, float(after.soc)])
		_check(dpos < 0.001 and dvel < 0.001, "switching mode moved the bike (%.4f m, %.4f m/s)" % [dpos, dvel])
		_check((_switch.vel as Vector3).length() > 1.0, "the bike was not moving at the switch")
		_check(absf(float(after.soc) - float(_switch.soc)) < 0.0001, "switching mode reset the battery")
		_check(int(after.crash_count) == int(_switch.crash_count) and not bool(after.crashed), "switching mode touched the crash state")
		_check(HandlingMode.bike_matches(_bike, HandlingMode.ARCADE), "the assist section is not the Arcade preset after the switch")
		_check(_testbed.scorer.handling_mode == &"arcade", "scorer.handling_mode is %s, expected arcade" % _testbed.scorer.handling_mode)
		_check(_testbed.hud.handling_tag == "ARCADE", "HUD tag is '%s'" % _testbed.hud.handling_tag)
	if _t >= 5.5:
		var tel := _bike.get_telemetry()
		var moved := _bike.global_position.distance_to(_switch.pos)
		print("SWITCH +2 s: %.1f km/h, lean %.1f deg, travelled %.1f m since the switch, crashed=%s" % [
				float(tel.speed) * 3.6, rad_to_deg(float(tel.lean_angle)), moved, tel.crashed])
		_check(not bool(tel.crashed) and moved > 2.0, "the bike did not keep riding after the switch")
		# A garage refit keeps the mode (Garage carries the assist section, the control re-applies).
		_testbed.garage.apply_to_bike(_bike)
		_testbed.handling.reapply()
		_check(HandlingMode.bike_matches(_bike, HandlingMode.ARCADE), "the Arcade preset did not survive a garage refit")
		_testbed.handling.set_mode(HandlingMode.REALISTIC, false)
		_check(HandlingMode.bike_matches(_bike, HandlingMode.REALISTIC), "switching back did not restore the Realistic preset")
		_check(_testbed.scorer.handling_mode == &"realistic", "scorer.handling_mode not restored")
		_finish()


func _finish() -> void:
	_phase = 2
	for sc: String in SCENARIOS:
		var a: Dictionary = _results.get(sc + "/arcade", {})
		_check(not a.is_empty() and not bool(a.crashed), "Arcade crashed in '%s'" % sc)
	var wh: Dictionary = _results.get("wheelie/arcade", {})
	_check(not wh.is_empty() and float(wh.get("wheelie_s", 0.0)) > 2.0, "Arcade did not carry the front wheel with the lean-back key")
	if _strict:
		_check(float(wh.max_pitch) > 20.0, "Arcade wheelie only reached %.1f deg" % float(wh.max_pitch))
		var al: Dictionary = _results.get("launch/arcade", {})
		_check(not al.is_empty() and float(al.max_speed) > 60.0, "Arcade did not accelerate on a pinned throttle (%.0f km/h)" % float(al.get("max_speed", 0.0)))
		for sc: String in ["launch", "jump", "wheelie"]:
			var r: Dictionary = _results.get(sc + "/realistic", {})
			_check(not r.is_empty() and bool(r.crashed), "Realistic survived '%s': the scenario does not separate the modes" % sc)
	if _failures.is_empty():
		print("handling_ride_test: PASS")
	else:
		for f: String in _failures:
			print("FAIL: " + f)
		print("handling_ride_test: FAIL (%d)" % _failures.size())
	get_tree().quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, text: String) -> void:
	if not ok:
		_failures.append(text)

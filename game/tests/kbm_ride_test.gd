extends Node
## Keyboard rides on the testbed, headless: the same key presses once as raw
## binary inputs (0 / 1 straight into the bike, what a keyboard was before the
## virtual analog layer) and once as synthetic InputEventKey events through
## the real pipeline (Input -> RiderInput -> KBVirtualAnalog -> bike).
##
##   godot --headless --path game --fixed-fps 120 res://tests/kbm_ride_test.tscn [-- --bike=N]
##
## Bike: the Tier 4 preset on its full-power map, Realistic handling unless
## the scenario says otherwise. Scenarios:
##   launch          W held for 6 s from a standstill.
##   launch_c45      the same with the mouse-wheel throttle ceiling at 45 %
##                   (filtered only: raw keys have no ceiling).
##   launch_arcade   W held, Arcade handling (0.08 s ramp).
##   wheelie         W + Shift, and a scripted "player" for 12 s: W is released
##                   past 12 deg of pitch, Space is tapped past 25 deg and held
##                   past 40 deg (--player=a,b,c). The player sees the bike
##                   0.10 s late and changes a key at most every 0.07 s
##                   (--reaction= / --keymin=; 0 / 0 = a perfect 120 Hz script).
##   wheelie_c65     the same with the throttle ceiling at 65 % (filtered only).
##   wheelie_street  the same on the Street power map.
##   stoppie         rolled up to 50 km/h on scripted inputs, then S held to a stop.
##   slalom          Arcade, Street map: W held with A / D swapped every 0.9 s.
## One RESULT line per scenario and variant. The numbers are the point; PASS
## only asserts that the key events really drove the bike and that the
## filtered keyboard is no worse than the raw one where it claims to help.

const VARIANTS: PackedStringArray = ["raw", "filtered"]
const SCENARIOS: PackedStringArray = ["launch", "launch_c45", "launch_arcade", "wheelie", "wheelie_c65", "wheelie_street", "stoppie", "slalom"]
## Throttle release / Space tap / Space hold pitch thresholds of the scripted "player" (deg).
var player := Vector3(12.0, 25.0, 40.0)
## The "player" sees the bike this late and cannot change a key more often
## than `key_min_s` (0 / 0 = a perfect 120 Hz script).
var reaction_s := 0.10
var wheelie_ceiling := 0.65
var only := ""
var key_min_s := 0.07
var _pitch_log: Array[float] = []
var _key_t := {}
const KEYS := {"throttle": KEY_W, "front_brake": KEY_S, "steer_left": KEY_A, "steer_right": KEY_D,
		"rear_brake": KEY_SPACE, "body_back": KEY_SHIFT}

var _testbed: Testbed
var _bike: EBikeBody3D
var _input: RiderInput
var _queue: Array = []
var _run := {}
var _t := 0.0
var _failures := PackedStringArray()
var _results := {}
var _done := false
var _down := {}
var _tap_until := -1.0
var _tap_next := 0.0
var _start := Vector3.ZERO


func _ready() -> void:
	var mgr := InputHub.manager()
	mgr.bindings_path = "user://kbm_ride_test_bindings.json"
	mgr.bindings.reset_to_defaults()
	mgr.bindings.reset_settings()
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_input = _testbed.rider_input
	_testbed.handling.use_save = false
	var preset := EBikeBody3D.PRESET_APEX_60KW
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--bike="):
			preset = int(arg.substr(7))
		elif arg.begins_with("--ceiling="):
			wheelie_ceiling = float(arg.substr(10))
		elif arg.begins_with("--only="):
			only = arg.substr(7)
		elif arg.begins_with("--reaction="):
			reaction_s = float(arg.substr(11))
		elif arg.begins_with("--keymin="):
			key_min_s = float(arg.substr(9))
		elif arg.begins_with("--player="):
			var p := arg.substr(9).split_floats(",")
			if p.size() == 3:
				player = Vector3(p[0], p[1], p[2])
	_bike.preset = preset
	(_bike as PlayerBike).rebuild()
	for sc: String in SCENARIOS:
		for v: String in VARIANTS:
			if not only.is_empty() and sc != only:
				continue
			if (sc == "launch_c45" or sc == "wheelie_c65") and v == "raw":
				continue
			_queue.append({"scenario": sc, "variant": v})
	print("kbm_ride_test: bike '%s'; player thresholds %s deg, reaction %.2f s, fastest key change %.2f s" % [
			_bike.get_spec().name, player, reaction_s, key_min_s])
	_next()


func _next() -> void:
	_release_all()
	if _queue.is_empty():
		_finish()
		return
	_run = _queue.pop_front()
	_run.merge({"crashed": false, "crash_t": -1.0, "crash_reason": 0, "max_pitch": -90.0, "min_pitch": 90.0, "max_lean": 0.0,
			"top": 0.0, "front_up": 0.0, "longest_up": 0.0, "up_now": 0.0, "rear_up": 0.0, "taps": 0, "thr_peak": 0.0,
			"brake_t0": -1.0, "stop_t": -1.0, "brake_pos": Vector3.ZERO, "stop_dist": 0.0, "phase": 0})
	_t = 0.0
	_pitch_log.clear()
	_key_t.clear()
	_tap_until = -1.0
	_tap_next = 0.0
	var mode := HandlingMode.ARCADE if str(_run.scenario) in ["launch_arcade", "slalom"] else HandlingMode.REALISTIC
	_testbed.handling.set_mode(mode, false)
	_input.enabled = str(_run.variant) == "filtered"
	_input.filter.reset()
	_input.filter.set_ceiling(0.45 if str(_run.scenario) == "launch_c45" else (wheelie_ceiling if str(_run.scenario) == "wheelie_c65" else 1.0))
	var xf := Transform3D.IDENTITY
	xf.origin = Vector3(30.0 if str(_run.scenario) == "slalom" else 60.0, float(_bike.get_spec().geo.com_height) + 0.03, 0.0)
	_start = xf.origin
	_bike.power_map = EBikeBody3D.POWER_MAP_STREET if str(_run.scenario) in ["wheelie_street", "slalom"] else EBikeBody3D.POWER_MAP_FULL
	_bike.reset_bike(xf)
	_bike.set_input(0.0, 0.0, 0.0, 0.0)


# One keyboard key: a real InputEventKey for the filtered run, remembered for the raw one.
func _set_key(action: String, down: bool) -> void:
	if bool(_down.get(action, false)) == down:
		return
	if _t - float(_key_t.get(action, -10.0)) < key_min_s:
		return                      # fingers are not that fast
	_key_t[action] = _t
	_down[action] = down
	if str(_run.get("variant", "")) == "filtered":
		var ev := InputEventKey.new()
		ev.physical_keycode = KEYS[action]
		ev.keycode = KEYS[action]
		ev.pressed = down
		Input.parse_input_event(ev)


func _release_all() -> void:
	for action: String in KEYS:
		if bool(_down.get(action, false)):
			var ev := InputEventKey.new()
			ev.physical_keycode = KEYS[action]
			ev.keycode = KEYS[action]
			ev.pressed = false
			Input.parse_input_event(ev)
		_down[action] = false


func _k(action: String) -> float:
	return 1.0 if bool(_down.get(action, false)) else 0.0


func _physics_process(delta: float) -> void:
	if _done or _run.is_empty():
		return
	_t += delta
	var tel := _bike.get_telemetry()
	var true_pitch := rad_to_deg(float(tel.pitch_angle))
	_pitch_log.append(true_pitch)
	# What the player reacts to: the pitch `reaction_s` ago.
	var pitch: float = _pitch_log[maxi(0, _pitch_log.size() - 1 - int(round(reaction_s * 120.0)))]
	var sc := str(_run.scenario)
	var limit := 6.0
	var scripted := false          # true: both variants get the same direct inputs this tick
	match sc:
		"launch", "launch_c45", "launch_arcade":
			_set_key("throttle", _t > 0.5)
		"slalom":
			limit = 8.0
			_set_key("throttle", _t > 0.5)
			var right := _t > 2.0 and int((_t - 2.0) / 0.9) % 2 == 0
			_set_key("steer_right", right)
			_set_key("steer_left", _t > 2.0 and not right)
		"wheelie", "wheelie_c65", "wheelie_street":
			limit = 12.5
			var go := _t > 0.5
			_set_key("body_back", go)
			_set_key("throttle", go and pitch < player.x)
			# The "player": tap Space when the front is high, hold it when it is going over.
			if pitch > player.z:
				_set_key("rear_brake", true)
				_tap_until = _t
			elif pitch > player.y and _t >= _tap_next and _tap_until < _t:
				_set_key("rear_brake", true)
				_tap_until = _t + 0.06
				_tap_next = _t + 0.22
				_run.taps = int(_run.taps) + 1
			elif _t >= _tap_until:
				_set_key("rear_brake", false)
		"stoppie":
			limit = 14.0
			if int(_run.phase) == 0:
				scripted = true
				_bike.set_input(0.0, 0.45, 0.0, 0.0)
				if float(tel.speed) >= 50.0 / 3.6:
					_run.phase = 1
					_run.brake_t0 = _t
					_run.brake_pos = _bike.global_position
			else:
				_set_key("front_brake", true)
				if float(_run.stop_t) < 0.0 and float(tel.speed) < 0.5:
					_run.stop_t = _t - float(_run.brake_t0)
					_run.stop_dist = _bike.global_position.distance_to(_run.brake_pos)
	if str(_run.variant) == "raw" and not scripted:
		_bike.set_input(_k("steer_right") - _k("steer_left"), _k("throttle"), _k("front_brake"), _k("rear_brake"), 0.0, -_k("body_back"), 0.0)
	elif str(_run.variant) == "filtered":
		# During the scripted roll-up the rider node must not fight the direct inputs.
		_input.enabled = not scripted

	_run.thr_peak = maxf(float(_run.thr_peak), float(tel.get(&"throttle", 0.0)))
	if bool(tel.crashed) and not bool(_run.crashed):
		_run.crashed = true
		_run.crash_t = _t
		_run.crash_reason = int(tel.crash_reason)
	if not bool(_run.crashed):
		var measuring := sc != "stoppie" or int(_run.phase) == 1
		if measuring:
			_run.max_pitch = maxf(float(_run.max_pitch), true_pitch)
			_run.min_pitch = minf(float(_run.min_pitch), true_pitch)
		_run.max_lean = maxf(float(_run.max_lean), absf(rad_to_deg(float(tel.lean_angle))))
		_run.top = maxf(float(_run.top), float(tel.speed) * 3.6)
		if bool(tel.rear_grounded) and not bool(tel.front_grounded):
			_run.front_up = float(_run.front_up) + delta
			_run.up_now = float(_run.up_now) + delta
			_run.longest_up = maxf(float(_run.longest_up), float(_run.up_now))
		else:
			_run.up_now = 0.0
		if bool(tel.front_grounded) and not bool(tel.rear_grounded) and measuring:
			_run.rear_up = float(_run.rear_up) + delta
	var over := _t >= limit or (bool(_run.crashed) and _t > float(_run.crash_t) + 0.5)
	if sc == "stoppie" and float(_run.stop_t) >= 0.0 and _t > float(_run.brake_t0) + float(_run.stop_t) + 0.7:
		over = true
	if over:
		_run.travelled = _bike.global_position.distance_to(_start)
		_results["%s/%s" % [sc, _run.variant]] = _run
		var crash := "no"
		if bool(_run.crashed):
			crash = "YES (%s at %.2f s)" % [BikeHud.CRASH_NAMES[clampi(int(_run.crash_reason), 0, 5)], _run.crash_t]
		var extra := ""
		match sc:
			"wheelie", "wheelie_c65", "wheelie_street":
				extra = "  front up %.2f s (longest %.2f s)  %d Space taps" % [_run.front_up, _run.longest_up, _run.taps]
			"stoppie":
				extra = "  nose-down peak %.1f deg  rear up %.2f s  stopped in %s" % [-float(_run.min_pitch), _run.rear_up,
						("%.2f s / %.1f m" % [_run.stop_t, _run.stop_dist]) if float(_run.stop_t) >= 0.0 else "-"]
			"slalom":
				extra = "  max lean %.1f deg" % float(_run.max_lean)
		print("RESULT %-14s %-8s crashed=%-34s max pitch %5.1f deg  top %5.1f km/h  travelled %5.1f m%s" % [
				sc, _run.variant, crash, _run.max_pitch, _run.top, _run.travelled, extra])
		_next()


func _check(ok: bool, text: String) -> void:
	if not ok:
		_failures.append(text)


func _r(key: String) -> Dictionary:
	return _results.get(key, {})


func _finish() -> void:
	_done = true
	# The synthetic key events really went through Input -> RiderInput -> filter -> bike.
	for sc in ["launch", "launch_c45", "launch_arcade", "wheelie", "wheelie_c65", "wheelie_street", "slalom"]:
		_check(float(_r(sc + "/filtered").get("travelled", 0.0)) > 3.0, "%s/filtered: the key events did not move the bike" % sc)
	_check(_input.is_keyboard_active(), "RiderInput did not switch to the keyboard path")
	_check(float(_r("stoppie/filtered").get("brake_t0", -1.0)) > 0.0 and float(_r("stoppie/filtered").get("stop_t", -1.0)) > 0.0 or bool(_r("stoppie/filtered").get("crashed", false)),
			"stoppie/filtered: the S key did not brake the bike")
	# Where the layer claims to help, it must not be worse than raw keys.
	_check(not bool(_r("launch_arcade/filtered").get("crashed", true)), "Arcade launch on the filtered keyboard crashed")
	_check(not bool(_r("launch_c45/filtered").get("crashed", true)), "Realistic launch at a 45 % throttle ceiling crashed")
	_check(not bool(_r("stoppie/filtered").get("crashed", true)), "filtered front brake put the rider over the bars")
	# Wheelies: NOT asserted as "filtered beats raw" - with a perfect 120 Hz
	# script (--reaction=0 --keymin=0) raw keys hold the front up longer, and at
	# human key speed both loop the full-power bike out on some thresholds. The
	# claim that is checked: with the throttle ceiling the filtered keyboard
	# gets the front up without looping out.
	_check(not bool(_r("wheelie_c65/filtered").get("crashed", true)), "wheelie at a 65 % ceiling looped out")
	_check(float(_r("wheelie_c65/filtered").get("front_up", 0.0)) > 1.0, "wheelie at a 65 %% ceiling: front up only %.2f s" % float(_r("wheelie_c65/filtered").get("front_up", 0.0)))
	_check(not bool(_r("slalom/filtered").get("crashed", true)) or bool(_r("slalom/raw").get("crashed", false)),
			"filtered slalom crashed where raw keys did not")
	DirAccess.remove_absolute(ProjectSettings.globalize_path("user://kbm_ride_test_bindings.json"))
	if _failures.is_empty():
		print("KBM RIDE: PASS")
	else:
		print("KBM RIDE: FAIL (%d)" % _failures.size())
		for f in _failures:
			print("  - ", f)
	get_tree().quit(0 if _failures.is_empty() else 1)

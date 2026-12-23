extends Node
## Real-physics test of the testbed JUMP LINE (Testbed.JUMPS, built with
## JumpKit): the Tier 4 bike in Realistic handling is spawned on each run-up,
## holds the jump's design speed with a throttle P-controller (+ slope
## feed-forward on the take-off), flies with neutral body inputs and rolls out.
##
##   godot --headless --path game --fixed-fps 120 res://tests/jump_line_test.tscn
##   ... -- --only=small,large      some jumps (default: small, medium, large, flip, foam)
##   ... -- --speeds=0.9,1.0,1.1    lip speed factors (default 1.0)
##   ... -- --fore=-0.3             body_fore held in the air (default 0 = neutral)
##   ... -- --trace
##
## Prints one table row per run (air time, landing point, suspension travel,
## bottom-outs, landing_impact, landing grade) and ends with
## `JUMP LINE TEST: PASS` when small / medium / large land without a crash at
## design speed with the measured air time within 20 % of the design, and the
## foam pit catches the bike and puts it back without a crash.
## Exit code 0 = pass, 1 = fail. The save is redirected to user://test_jump_line.json.

const TEST_SAVE := "user://test_jump_line.json"
const REQUIRED: PackedStringArray = ["small", "medium", "large"]
const AIR_TOLERANCE := 0.2

enum Phase { SETTLE, RUN, FLY, ROLL, FOAM, DONE }

var _testbed: Testbed
var _bike: EBikeBody3D
var _scorer: StuntScorer
var _save: Node
var _queue: Array = []
var _run := {}
var _rows: Array = []
var _phase := Phase.DONE
var _t := 0.0
var _phase_t := 0.0
var _failures := PackedStringArray()
var _trace := false
var _air_fore := 0.0
var _ramp_mode := "coast"
var _gain := 0.35
var _ramp_cap := 0.45
var _bias := 0.025           # the rear wheel is still climbing when the front has left: aim 2.5 % high
var _regen := -1
var _ramp_fore := 0.0
var _prev_pitch := 0.0
var _crash_signals := 0
var _lost: Array = []
var _landing := {}


func _ready() -> void:
	var only := PackedStringArray()
	var speeds := PackedFloat64Array([1.0])
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--only="):
			only = arg.substr(7).split(",")
		elif arg.begins_with("--speeds="):
			speeds = arg.substr(9).split_floats(",")
		elif arg.begins_with("--fore="):
			_air_fore = float(arg.substr(7))
		elif arg.begins_with("--ramp="):
			_ramp_mode = arg.substr(7)
		elif arg.begins_with("--gain="):
			_gain = float(arg.substr(7))
		elif arg.begins_with("--ramp-cap="):
			_ramp_cap = float(arg.substr(11))
		elif arg.begins_with("--bias="):
			_bias = float(arg.substr(7))
		elif arg.begins_with("--ramp-fore="):
			_ramp_fore = float(arg.substr(12))
		elif arg.begins_with("--regen="):
			_regen = int(arg.substr(8))
		elif arg == "--trace":
			_trace = true
	_save = get_node(^"/root/SaveGame")
	_save.use_path(TEST_SAVE)
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	_testbed.handling.use_save = false
	_bike.preset = EBikeBody3D.PRESET_APEX_60KW
	(_bike as PlayerBike).rebuild()
	_testbed.handling.set_mode(HandlingMode.REALISTIC, false)
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_scorer = _testbed.scorer
	_scorer.autosave_on_bank = false
	_scorer.landing_judged.connect(func(quality: int, detail: Dictionary) -> void:
		if _landing.is_empty():
			_landing = detail.duplicate()
			_landing["quality"] = quality)
	_scorer.combo_lost.connect(func(score: int, reason: StringName) -> void: _lost.append([score, reason]))
	_bike.crashed.connect(func(_reason: int) -> void: _crash_signals += 1)

	print("jump line (bike '%s', Realistic):" % _bike.get_spec().name)
	for key: String in Testbed.JUMP_ORDER:
		var j: Dictionary = Testbed.JUMPS[key]
		print("  %-6s run_start %s  lip %s  heading %s  design %.1f m/s | %s" % [key, j.run_start, j.lip, j.heading, j.design_speed,
				JumpKit.describe(j.spec)])
		if j.spec.has("fit"):
			var line := "         predicted window:"
			for w: Dictionary in j.spec.fit.window:
				line += "  %+d%% %s %+.0f deg vn %.1f" % [roundi((float(w.f) - 1.0) * 100.0), w.zone, w.impact_angle_to_slope_deg, w.normal_speed]
			print(line + "  | on the slope for %.1f..%.1f m/s" % j.spec.fit.v_on_slope)
		if not only.is_empty() and not only.has(key):
			continue
		for f: float in (speeds if key != "foam" else PackedFloat64Array([1.0])):
			_queue.append({"jump": key, "factor": f})
	_next()


func _next() -> void:
	if _queue.is_empty():
		_finish()
		return
	var q: Dictionary = _queue.pop_front()
	var j: Dictionary = Testbed.JUMPS[q.jump]
	_run = {"jump": q.jump, "factor": q.factor, "target": float(j.design_speed) * float(q.factor), "j": j,
			"lip_speed": 0.0, "launch_deg": 0.0, "lip_pitch": 0.0, "lip_pitch_rate": 0.0, "air": 0.0, "max_y": 0.0, "land_pitch": 0.0, "land_x": 0.0,
			"front_travel": 0.0, "rear_travel": 0.0, "impact": 0.0, "bottom0": int(_bike.get_telemetry().bottom_out_count),
			"crash0": int(_bike.get_telemetry().crash_count), "crash_signals0": _crash_signals, "lost0": _lost.size(), "crashed": false,
			"touch_t": -1.0, "y0": 0.0, "foam_in": -1.0, "foam_out": -1.0, "min_y_foam": INF}
	_landing = {}
	var start: Vector3 = j.run_start
	_bike.reset_bike(Transform3D(Basis.IDENTITY, start + Vector3.UP * (float(_bike.get_spec().geo.com_height) + 0.03)))
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	_enter(Phase.SETTLE)


func _enter(p: Phase) -> void:
	_phase = p
	_phase_t = 0.0
	if _trace:
		print("[%7.2f] %s -> %s" % [_t, _run.jump, Phase.keys()[p]])


func _physics_process(delta: float) -> void:
	if _phase == Phase.DONE:
		return
	_t += delta
	_phase_t += delta
	var tel := _bike.get_telemetry()
	var xf := _bike.global_transform
	var j: Dictionary = _run.j
	var lane_x: float = (j.foot as Vector3).x
	var speed := _bike.linear_velocity.length()      # tel.forward_speed is the horizontal part only
	var pitch := float(tel.pitch_angle)
	var pitch_rate := (pitch - _prev_pitch) / delta
	_prev_pitch = pitch
	var along := (j.foot as Vector3).z - xf.origin.z          # profile x of the bike's centre
	var fwd := -xf.basis.z
	var steer := clampf(-(xf.origin.x - lane_x) * 0.08 - atan2(fwd.x, -fwd.z) * 0.9, -0.35, 0.35)
	if bool(tel.crashed):
		_run.crashed = true

	match _phase:
		Phase.SETTLE:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			_bike.set_state_of_charge(0.9)
			if _regen >= 0:
				_bike.set_regen_level(_regen)
			if _phase_t >= 0.7:
				_enter(Phase.RUN)
		Phase.RUN:
			# P-controller on the speed, plus the slope's share of gravity on the take-off
			# P-controller on the speed. On the flat it holds the approach speed
			# sqrt(v_lip^2 + 2 g h); on the take-off the target follows the same
			# energy line down to the design speed at the lip, so the throttle only
			# covers the losses (drag, engine braking) and the bike coasts up the
			# face with next to no drive force: a neutral take-off.
			var target: float = _run.target
			var climbed := clampf(xf.origin.y - float(_run.y0), 0.0, float(j.lip_height))
			var want := sqrt(target * target + 2.0 * 9.81 * (float(j.lip_height) - climbed)) + _bias * target
			if _ramp_mode == "hold":
				want = target
			var throttle := clampf((want - speed) * _gain + 0.06, 0.0, 0.45 if along < -1.0 else _ramp_cap)
			var brake := clampf((speed - want - 0.8) * 0.12, 0.0, 0.3) if along < -1.0 else 0.0
			if along < -3.0:
				_run.y0 = xf.origin.y
			_bike.set_input(steer, throttle, brake, 0.0, 0.0, _ramp_fore if along > -1.0 else 0.0, 0.0)
			if along > -1.0:
				_run.ramp_front = maxf(float(_run.get("ramp_front", 0.0)), float(tel.front_susp_travel_norm))
				_run.ramp_rear = maxf(float(_run.get("ramp_rear", 0.0)), float(tel.rear_susp_travel_norm))
			if bool(tel.airborne) and along > 0.5:
				var v := _bike.linear_velocity
				_run.lip_speed = v.length()
				_run.launch_deg = rad_to_deg(atan2(v.y, Vector2(v.x, v.z).length()))
				_run.lip_pitch = rad_to_deg(pitch)
				_run.lip_pitch_rate = rad_to_deg(pitch_rate)
				_run.lip_x = along
				_run.bottom_lip = int(tel.bottom_out_count)
				_enter(Phase.FLY)
			elif _phase_t > 30.0 or _run.crashed:
				_fail("%s: never took off (z %.1f, v %.1f%s)" % [_run.jump, xf.origin.z, speed, ", crashed" if _run.crashed else ""])
				_store()
		Phase.FLY:
			_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, _air_fore, 0.0)
			_run.max_y = maxf(_run.max_y, xf.origin.y)
			if _testbed.is_in_foam_pit():
				_run.foam_in = _run.air
				_enter(Phase.FOAM)
			elif bool(tel.airborne):
				_run.air = float(_run.air) + delta
			else:
				_run.touch_t = _t
				_run.land_pitch = rad_to_deg(pitch)
				_run.land_x = along
				_run.land_speed = _bike.linear_velocity.length()
				_enter(Phase.ROLL)
			if _phase_t > 8.0 or (_run.crashed and _phase_t > 0.2):
				if REQUIRED.has(_run.jump) or not _run.crashed:
					_fail("%s: flight never ended in a landing%s" % [_run.jump, " (crashed in the air)" if _run.crashed else ""])
				_store()
		Phase.ROLL:
			_bike.set_input(steer * 0.6, 0.0, 0.0, 0.15 if _phase_t > 0.6 else 0.0)
			_run.front_travel = maxf(_run.front_travel, float(tel.front_susp_travel_norm))
			_run.rear_travel = maxf(_run.rear_travel, float(tel.rear_susp_travel_norm))
			_run.impact = maxf(_run.impact, float(tel.landing_impact))
			if bool(tel.airborne) and _phase_t < 1.0:
				_run.bounce = float(_run.get("bounce", 0.0)) + delta
			if _phase_t >= 2.5 or (_run.crashed and _phase_t > 0.5):
				_store()
		Phase.FOAM:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if _run.foam_out < 0.0 and _testbed.is_in_foam_pit():
				_run.min_y_foam = minf(_run.min_y_foam, xf.origin.y)
			_run.max_y = maxf(_run.max_y, xf.origin.y)
			if xf.origin.distance_to((j.run_start as Vector3)) < 3.0 and _run.foam_out < 0.0:
				_run.foam_out = _phase_t
			if _run.foam_out >= 0.0 and _phase_t > _run.foam_out + 1.0:
				_run.upright = xf.basis.y.y
				_run.end_speed = speed
				_store()
			elif _phase_t > 6.0:
				_fail("foam: bike not back on the run-up 6 s after entering the pit (at %s)" % xf.origin)
				_store()

	if _trace and Engine.get_physics_frames() % 12 == 0 and _phase != Phase.SETTLE and along > -8.0:
		print("[%7.2f] %-5s x %6.2f y %5.2f v %5.2f thr %.2f pitch %+6.1f F%d R%d air %d  ft %.2f rt %.2f" % [_t, Phase.keys()[_phase], along, xf.origin.y, speed, _bike.throttle,
				rad_to_deg(pitch), int(tel.front_grounded), int(tel.rear_grounded), int(tel.airborne), float(tel.front_susp_travel_norm), float(tel.rear_susp_travel_norm)])


func _store() -> void:
	var tel := _bike.get_telemetry()
	_run.bottoms = int(tel.bottom_out_count) - int(_run.get("bottom_lip", _run.bottom0))
	_run.ramp_bottoms = int(_run.get("bottom_lip", _run.bottom0)) - int(_run.bottom0)
	_run.crashes = int(tel.crash_count) - int(_run.crash0)
	_run.crash_signals = _crash_signals - int(_run.crash_signals0)
	_run.lost = _lost.size() - int(_run.lost0)
	_run.landing = _landing.duplicate()
	_rows.append(_run)
	_next()


func _finish() -> void:
	_phase = Phase.DONE
	_bike.set_input(0.0, 0.0, 0.3, 0.3)
	var graded := {}
	print("")
	print("jump    target  lip v  launch  lip pitch (rate)   take-off F / R (bottom)  air s (design)  apex   landed at        slope  pitch err  landing F / R  bottom  impact  crash  grade")
	for r: Dictionary in _rows:
		var j: Dictionary = r.j
		var sp: Dictionary = j.spec
		var design := JumpKit.predict(sp, float(r.target))
		if r.jump == "foam":
			print("%-6s %5.1f  %5.2f  %+5.1f   %+5.1f (%+4.0f/s)    in the foam after %.2f s, sank to y %.2f, back on the run-up %.2f s later (upright %.2f, %.1f m/s) | crashes %d, crash signals %d, combos lost %d, landing verdicts %d" % [
					r.jump, r.target, r.lip_speed, r.launch_deg, r.lip_pitch, r.lip_pitch_rate, r.foam_in, r.min_y_foam, r.foam_out, float(r.get("upright", 0.0)),
					float(r.get("end_speed", 0.0)), r.crashes, r.crash_signals, r.lost, 0 if (r.landing as Dictionary).is_empty() else 1])
			graded["foam"] = true
			_check(r.foam_in >= 0.0, "foam: the bike never entered the pit")
			_check(r.foam_out >= 0.0 and r.foam_out < FOAM_BACK_MAX, "foam: respawn took %.2f s" % r.foam_out)
			_check(r.crashes == 0 and r.crash_signals == 0, "foam: counted as a crash (%d / %d signals)" % [r.crashes, r.crash_signals])
			_check(r.lost == 0, "foam: a combo was lost")
			_check(float(r.get("upright", 0.0)) > 0.95, "foam: bike not upright after the respawn")
			_check(float(r.min_y_foam) > float(_bike.get_spec().geo.com_height) + 0.15, "foam: the bike sank to the floor (y %.2f)" % r.min_y_foam)
			continue
		var pts: PackedVector2Array = JumpKit.profile(sp).points
		var slope := JumpKit.slope_deg_at(pts, float(r.land_x), 0.5)
		var zone := _zone(sp, float(r.land_x))
		var land: Dictionary = r.landing
		var grade := str(land.get("grade", "-"))
		if not (land.get("flaws", []) as Array).is_empty():
			grade += " %s" % [land.flaws]
		print("%-6s %5.1f  %5.2f  %+5.1f   %+5.1f (%+4.0f/s)    %.2f / %.2f (%d)          %.2f (%.2f)    %5.2f  x %5.1f %-8s %+5.1f  %+6.1f    %.2f / %.2f    %d       %5.2f   %s    %s" % [
				r.jump, r.target, r.lip_speed, r.launch_deg, r.lip_pitch, r.lip_pitch_rate, float(r.get("ramp_front", 0.0)), float(r.get("ramp_rear", 0.0)), r.ramp_bottoms, r.air, design.air_time, r.max_y, r.land_x, zone, slope,
				float(r.land_pitch) + slope, r.front_travel, r.rear_travel, r.bottoms, r.impact, "YES" if r.crashed or r.crashes > 0 else "no", grade])
		if REQUIRED.has(r.jump) and is_equal_approx(float(r.factor), 1.0):
			var want: float = j.air_time
			graded[r.jump] = true
			_check(not r.crashed and r.crashes == 0, "%s: crashed" % r.jump)
			_check(absf(float(r.air) - want) <= AIR_TOLERANCE * want, "%s: air time %.2f s, design %.2f s" % [r.jump, r.air, want])
			_check(absf(float(r.lip_speed) - float(r.target)) <= 0.08 * float(r.target), "%s: lip speed %.2f m/s, wanted %.1f" % [r.jump, r.lip_speed, r.target])
	var missing := PackedStringArray()
	for key: String in ["small", "medium", "large", "foam"]:
		if not graded.has(key):
			missing.append(key)
	for f: String in _failures:
		print("  FAIL: " + f)
	if not missing.is_empty() and _failures.is_empty():
		# a partial run (--only / --speeds) proves nothing about the whole line
		print("JUMP LINE TEST: PARTIAL (not run at design speed: %s)" % ", ".join(missing))
	else:
		print("JUMP LINE TEST: %s" % ("PASS" if _failures.is_empty() else "FAIL"))
	_save.use_path(TEST_SAVE, true)
	var abs_path := ProjectSettings.globalize_path(TEST_SAVE)
	if FileAccess.file_exists(abs_path):
		DirAccess.remove_absolute(abs_path)
	get_tree().quit(0 if _failures.is_empty() else 1)


const FOAM_BACK_MAX := 2.5


func _zone(sp: Dictionary, x: float) -> String:
	var pr := JumpKit.profile(sp)
	if not bool(pr.has_landing):
		return "flat"
	if x < float(pr.x_lip):
		return "take-off"
	if x < float(pr.x_knuckle) - 0.5:
		return "table"
	if x <= float(pr.x_slope_end) + 0.3:
		return "landing"
	if x <= float(pr.x_land_end):
		return "run-out"
	return "flat"


func _check(cond: bool, what: String) -> void:
	if not cond:
		_fail(what)


func _fail(what: String) -> void:
	_failures.append(what)

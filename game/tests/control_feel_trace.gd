extends Node
## Control-feel traces: scripted "hands" on a pad or the keyboard, sent as real
## InputEvents through Input -> RiderInput -> bike, with the chase camera
## running. A measuring tool, not a test: it writes one CSV per scenario (one
## row per physics tick, one per rendered frame) and prints a METRIC line.
##
##   godot --headless --path game --fixed-fps 120 res://tests/control_feel_trace.tscn -- \
##       --tier=4 --mode=realistic --kmh=40 --out=/tmp/traces [--only=flick,noise] [--view=0]
##
## --fixed-fps is the render rate (60 / 120 / 144); physics stays at 120 Hz.
## Events are sent from _process, as the engine delivers them: once per frame.
##
## Pad scenarios:  flick, sweep, centre, noise, snapback, trigger, feather, cruise
## Keyboard:       key_tap, key_hold, key_alt, key_throttle
## Tick rows:   T,t,stick,trig,steer,throttle,speed,lean,yaw_rate,steer_angle,pitch,ax
## Frame rows:  F,t,cam_x,cam_y,cam_z,cam_yaw,cam_pitch,cam_roll,fov,bike_az,bike_el,bike_dist

const PAD_SCENARIOS: PackedStringArray = ["flick", "sweep", "centre", "noise", "snapback", "trigger", "feather", "cruise", "hop", "wheelie"]
const KEY_SCENARIOS: PackedStringArray = ["key_tap", "key_hold", "key_alt", "key_throttle"]
const TIERS := {1: 0, 2: 1, 3: 2, 4: 3}
const KEYS := {"throttle": KEY_W, "steer_left": KEY_A, "steer_right": KEY_D}

var tier := 4
var mode := HandlingMode.REALISTIC
var kmh := 40.0
var out_dir := ""
var only := PackedStringArray()
var view := 0

var _testbed: Testbed
var _bike: EBikeBody3D
var _input: RiderInput
var _cam: ChaseCamera
var _queue: PackedStringArray = []
var _scenario := ""
var _phase := 0                 # 0 = getting up to speed, 1 = scripted hands
var _t := 0.0                   # s into phase 1 (frame clock)
var _tick_t := 0.0
var _settle := 0.0
var _rows := PackedStringArray()
var _rng := RandomNumberGenerator.new()
var _stick := 0.0
var _trig := 0.0
var _down := {}
var _axes := {}
var _prev_v := 0.0
var _hold_trig := 0.3
var _speed_i := 0.0
var _done := false


func _ready() -> void:
	process_priority = 1000
	process_physics_priority = 1000
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--tier="):
			tier = int(arg.substr(7))
		elif arg.begins_with("--mode="):
			mode = HandlingMode.ARCADE if arg.substr(7) == "arcade" else HandlingMode.REALISTIC
		elif arg.begins_with("--kmh="):
			kmh = float(arg.substr(6))
		elif arg.begins_with("--out="):
			out_dir = arg.substr(6)
		elif arg.begins_with("--only="):
			only = arg.substr(7).split(",")
		elif arg.begins_with("--view="):
			view = int(arg.substr(7))
	var mgr := InputHub.manager()
	mgr.bindings_path = "user://control_feel_trace_bindings.json"
	mgr.bindings.reset_to_defaults()
	mgr.bindings.reset_settings()
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_input = _testbed.rider_input
	_cam = _testbed.chase_camera
	_testbed.handling.use_save = false
	_bike.preset = TIERS.get(tier, 3)
	(_bike as PlayerBike).rebuild()
	_testbed.handling.set_mode(mode, false)
	_cam.set_mode(view)
	for sc: String in PAD_SCENARIOS + KEY_SCENARIOS:
		if only.is_empty() or only.has(sc):
			_queue.append(sc)
	_next()


func _next() -> void:
	_release()
	if _queue.is_empty():
		_done = true
		DirAccess.remove_absolute(ProjectSettings.globalize_path("user://control_feel_trace_bindings.json"))
		print("CONTROL FEEL TRACE: DONE")
		get_tree().quit(0)
		return
	_scenario = _queue[0]
	_queue.remove_at(0)
	_phase = 0
	_t = 0.0
	_tick_t = 0.0
	_settle = 0.0
	_speed_i = 0.0
	_rows.clear()
	_rng.seed = 12345
	_input.enabled = false
	_input.filter.reset()
	var xf := Transform3D.IDENTITY
	xf.origin = Vector3(60.0, float(_bike.get_spec().geo.com_height) + 0.03, 0.0)
	_bike.power_map = EBikeBody3D.POWER_MAP_STREET
	_bike.reset_bike(xf)
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	_cam.snap()


func _is_key() -> bool:
	return _scenario.begins_with("key_")


func _release() -> void:
	_set_stick(0.0)
	_set_trig(0.0)
	_set_axis(JOY_AXIS_RIGHT_Y, 0.0)
	_button(JOY_BUTTON_A, false)
	for k: String in KEYS:
		_key(k, false)


func _set_stick(v: float) -> void:
	v = clampf(v, -1.0, 1.0)
	if v == _stick:
		return
	_stick = v
	var ev := InputEventJoypadMotion.new()
	ev.device = 0
	ev.axis = JOY_AXIS_LEFT_X
	ev.axis_value = v
	Input.parse_input_event(ev)


func _set_trig(v: float) -> void:
	v = clampf(v, 0.0, 1.0)
	if v == _trig:
		return
	_trig = v
	var ev := InputEventJoypadMotion.new()
	ev.device = 0
	ev.axis = JOY_AXIS_TRIGGER_RIGHT
	ev.axis_value = v
	Input.parse_input_event(ev)


func _button(button: JoyButton, down: bool) -> void:
	if bool(_down.get(button, false)) == down:
		return
	_down[button] = down
	var ev := InputEventJoypadButton.new()
	ev.device = 0
	ev.button_index = button
	ev.pressed = down
	Input.parse_input_event(ev)


func _set_axis(axis: JoyAxis, v: float) -> void:
	if is_equal_approx(float(_axes.get(axis, 0.0)), v):
		return
	_axes[axis] = v
	var ev := InputEventJoypadMotion.new()
	ev.device = 0
	ev.axis = axis
	ev.axis_value = v
	Input.parse_input_event(ev)


func _key(action: String, down: bool) -> void:
	if bool(_down.get(action, false)) == down:
		return
	_down[action] = down
	var ev := InputEventKey.new()
	ev.physical_keycode = KEYS[action]
	ev.keycode = KEYS[action]
	ev.pressed = down
	Input.parse_input_event(ev)


static func _ease(x: float) -> float:
	return smoothstep(0.0, 1.0, x)


# The scripted hands for `t` s into the scenario. Returns false when it is over.
func _hands(t: float) -> bool:
	var noise := _rng.randf_range(-1.0, 1.0)
	match _scenario:
		"flick":
			# Full right in 60 ms, held, let go (the stick is back in 30 ms); then left.
			var x := 0.0
			if t >= 0.5 and t < 1.3:
				x = _ease((t - 0.5) / 0.06)
			elif t >= 1.3 and t < 2.5:
				x = 1.0 - _ease((t - 1.3) / 0.03)
			elif t >= 2.5 and t < 3.3:
				x = -_ease((t - 2.5) / 0.06)
			elif t >= 3.3:
				x = -(1.0 - _ease((t - 3.3) / 0.03))
			_set_stick(x)
			return t < 4.5
		"snapback":
			# Let go from full lock: a sprung stick overshoots centre and rings.
			var x := 0.0
			if t >= 0.5 and t < 1.2:
				x = _ease((t - 0.5) / 0.08) * 0.9
			elif t >= 1.2:
				var u := t - 1.2
				x = 0.9 * exp(-u / 0.012) * cos(TAU * 28.0 * u)
				if absf(x) < 0.004:
					x = 0.0
			_set_stick(x)
			return t < 2.5
		"sweep":
			# Full left to full right over 4 s, and back.
			var x := 0.0
			if t < 0.5:
				x = -_ease(t / 0.5)
			elif t < 4.5:
				x = -1.0 + 2.0 * (t - 0.5) / 4.0
			elif t < 8.5:
				x = 1.0 - 2.0 * (t - 4.5) / 4.0
			else:
				x = -1.0 + _ease((t - 8.5) / 0.5)
			_set_stick(x)
			return t < 9.5
		"centre":
			# Small corrections around centre, with the stick's own noise.
			_set_stick(0.22 * sin(TAU * 0.8 * t) + 0.012 * noise)
			return t < 6.0
		"noise":
			# A thumb holding a third of the travel: 8-bit steps plus tremor.
			var x := 0.35 * _ease(t / 0.3) + 0.02 * noise + 0.015 * sin(TAU * 9.0 * t)
			_set_stick(roundf(x * 127.0) / 127.0)
			return t < 4.0
		"trigger":
			# Off, squeezed to full in 150 ms, held, let go in 60 ms.
			var x := -1.0
			if t >= 0.5 and t < 2.0:
				x = _ease((t - 0.5) / 0.15)
			elif t >= 2.0:
				x = 1.0 - _ease((t - 2.0) / 0.06)
			_set_trig(x)
			return t < 3.0
		"feather":
			_set_trig(0.45 + 0.2 * sin(TAU * 3.0 * t) + 0.01 * noise)
			return t < 4.0
		"cruise":
			return t < 4.0
		"hop":
			# Two bunny hops: jump button held 0.3 s and let go.
			_button(JOY_BUTTON_A, (t >= 0.5 and t < 0.8) or (t >= 2.5 and t < 2.8))
			return t < 4.5
		"wheelie":
			# Weight back and a squeeze of throttle, then let it down.
			var back := _ease((t - 0.5) / 0.15) if t < 2.0 else 1.0 - _ease((t - 2.0) / 0.15)
			_set_axis(JOY_AXIS_RIGHT_Y, back if t >= 0.5 else 0.0)
			_set_trig(0.85 if t >= 0.5 and t < 2.0 else 0.2)
			return t < 4.5
		"key_tap":
			_key("steer_right", t >= 0.5 and t < 0.58)
			_key("steer_left", t >= 1.5 and t < 1.58)
			return t < 2.5
		"key_hold":
			_key("steer_right", t >= 0.5 and t < 1.7)
			return t < 3.0
		"key_alt":
			var right := int(t / 0.35) % 2 == 0
			_key("steer_right", t >= 0.35 and t < 4.0 and right)
			_key("steer_left", t >= 0.35 and t < 4.0 and not right)
			return t < 5.0
		"key_throttle":
			# Taps, then a hold, then feathering.
			var w := (t >= 0.5 and t < 0.6) or (t >= 1.2 and t < 2.4) or (t >= 3.0 and t < 5.0 and fmod(t, 0.25) < 0.12)
			_key("throttle", w)
			return t < 5.5
	return false


func _process(delta: float) -> void:
	if _done:
		return
	if _phase == 1:
		_t += delta
		if not _hands(_t):
			_write()
			_next()
			return
		# Hold the speed with the device's own throttle (not while it is what is being tested).
		var v := _bike.linear_velocity.length()
		if _scenario in ["trigger", "feather", "key_throttle", "wheelie"]:
			pass
		elif _is_key():
			_key("throttle", v < kmh / 3.6)
		else:
			_speed_i = clampf(_speed_i + (kmh / 3.6 - v) * 0.15 * delta, -0.3, 0.6)
			_set_trig(clampf(_hold_trig + (kmh / 3.6 - v) * 0.12 + _speed_i, 0.0, 1.0))
		_frame_row()


func _physics_process(delta: float) -> void:
	if _done:
		return
	var tel := _bike.get_telemetry()
	var v := float(tel.speed)
	if _phase == 0:
		# Up to speed on direct inputs, then hand over to the device.
		_settle += delta
		var err := kmh / 3.6 - v
		_bike.set_input(0.0, clampf(err * 0.4 + 0.15, 0.0, 1.0), 0.0, 0.0)
		if (absf(err) < 0.3 and _settle > 2.0) or _settle > 9.0:
			_phase = 1
			_input.enabled = true
			var ev := InputEventJoypadButton.new() if not _is_key() else null
			if ev != null:
				# A pad button event makes the pad the active device.
				ev.device = 0
				ev.button_index = JOY_BUTTON_DPAD_LEFT
				ev.pressed = false
				Input.parse_input_event(ev)
			else:
				_key("throttle", true)
			_prev_v = v
		return
	_tick_t += delta
	var ax := (v - _prev_v) / delta
	_prev_v = v
	_rows.append("T,%.5f,%.5f,%.5f,%.6f,%.6f,%.4f,%.5f,%.5f,%.5f,%.5f,%.4f" % [
			_tick_t, _stick, _trig, _input._steer, _input._throttle, v,
			float(tel.get("lean_angle", 0.0)), _bike.angular_velocity.y, float(tel.get("steer_angle", 0.0)),
			float(tel.get("pitch_angle", 0.0)), ax]
			+ (",%d" % int(bool(tel.get("airborne", false)))))


func _frame_row() -> void:
	var cx := _cam.global_transform
	var bx := _bike.get_global_transform_interpolated()
	var rel := cx.affine_inverse() * bx.origin
	var e := cx.basis.get_euler(EULER_ORDER_YXZ)
	_rows.append("F,%.5f,%.5f,%.5f,%.5f,%.6f,%.6f,%.6f,%.4f,%.6f,%.6f,%.5f" % [
			_t, cx.origin.x, cx.origin.y, cx.origin.z, e.y, e.x, e.z, _cam.fov,
			atan2(rel.x, -rel.z), atan2(rel.y, -rel.z), rel.length()])


func _write() -> void:
	var name := "%s_t%d_%s_%d_fps%d_v%d" % [_scenario, tier, HandlingMode.IDS[mode], int(kmh), int(_fps()), view]
	if not out_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(out_dir)
		var f := FileAccess.open(out_dir.path_join(name + ".csv"), FileAccess.WRITE)
		if f != null:
			f.store_string("\n".join(_rows) + "\n")
			f.close()
	print("TRACE %s rows=%d speed=%.1f km/h z=%.0f crashed=%s" % [name, _rows.size(), _bike.linear_velocity.length() * 3.6, _bike.global_position.z,
			str(bool(_bike.get_telemetry().get("crashed", false)))])


func _fps() -> float:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--fps="):
			return float(arg.substr(6))
	return 120.0

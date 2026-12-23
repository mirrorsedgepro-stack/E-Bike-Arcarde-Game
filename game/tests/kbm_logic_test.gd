extends SceneTree
## Keyboard + mouse layer, headless logic tests (no bike, no rendering):
##
##   godot --headless --path game -s res://tests/kbm_logic_test.gd
##
## Filter (KBVirtualAnalog): throttle ramp times per mode, ceiling clamp,
## steering authority vs speed, tap / hold rear brake, front brake modulation,
## mouse-balance mapping + right-click override, cost per tick.
## InputDeviceManager: hot-swap from synthetic events incl. the mouse dead-zone.
## InputBindings: JSON round trip, conflicts, corrupted / hostile files.
## MouseCapture: nested menus end in the right mode.
## ChaseCamera: six views cycle, free-look spring-back timing, drone.
## SpotBuilder: place / rotate / delete / save / restore / limit / online.
## Prints "KBM LOGIC: PASS" or the failures.

const DT := 1.0 / 120.0
const TMP_BINDINGS := "user://kbm_test_bindings.json"
const TMP_SPOTS := "user://kbm_test_spots"

var _failures := PackedStringArray()
var _mgr: Node
var _online := false


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	# The autoload (present once the tree runs); stood up by hand if it is not.
	_mgr = root.get_node_or_null(^"InputDeviceManager")
	if _mgr == null:
		_mgr = (load("res://input/input_device_manager.gd") as Script).new()
		_mgr.name = "InputDeviceManager"
		root.add_child(_mgr)
	# Never the player's own file or remaps: defaults, and a scratch path.
	_mgr.bindings_path = TMP_BINDINGS
	_mgr.bindings.reset_to_defaults()
	_mgr.bindings.reset_settings()
	_mgr.set_process(false)          # the tests call mouse.evaluate() themselves

	_test_filter()
	_test_devices()
	_test_bindings()
	_test_mouse_stack()
	await _test_camera()
	await _test_builder()
	_test_glyphs()

	DirAccess.remove_absolute(ProjectSettings.globalize_path(TMP_BINDINGS))
	if _failures.is_empty():
		print("KBM LOGIC: PASS")
	else:
		print("KBM LOGIC: FAIL (%d)" % _failures.size())
		for f in _failures:
			print("  - ", f)
	quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, text: String) -> void:
	if not ok:
		_failures.append(text)


# ------------------------------------------------------------------ filter ---

func _time_to(f: KBVirtualAnalog, raw: Dictionary, key: String, level: float, mode: int, limit := 3.0) -> float:
	var t := 0.0
	while t < limit:
		t += DT
		if float(f.step(DT, raw, 0.0, mode)[key]) >= level:
			return t
	return -1.0


func _test_filter() -> void:
	# Throttle ramp per handling mode.
	for mode in [HandlingMode.REALISTIC, HandlingMode.ARCADE]:
		var f := KBVirtualAnalog.new()
		var want := 0.18 if mode == HandlingMode.REALISTIC else 0.08
		var t := _time_to(f, {"throttle": true}, "throttle", 0.9999, mode)
		print("filter: throttle 0->1 in %.3f s (%s, want %.2f)" % [t, HandlingMode.IDS[mode], want])
		_check(absf(t - want) <= 0.012, "throttle ramp %s: %.3f s, want %.2f" % [HandlingMode.IDS[mode], t, want])
		# Half way at half time (linear, no step).
		f.reset()
		var half := 0.0
		for i in int(round(want * 0.5 / DT)):
			half = f.step(DT, {"throttle": true}, 0.0, mode).throttle
		_check(absf(half - 0.5) < 0.08, "throttle is not a linear ramp (%.2f at half time)" % half)
		var rel := 0.0
		var o := 1.0
		while o > 0.0 and rel < 1.0:
			rel += DT
			o = f.step(DT, {}, 0.0, mode).throttle
		_check(rel <= 0.15, "throttle release too slow (%.3f s)" % rel)
	# User ramp-speed setting.
	var fast := KBVirtualAnalog.new()
	fast.tuning["throttle_ramp_scale"] = 2.0
	var t_fast := _time_to(fast, {"throttle": true}, "throttle", 0.9999, HandlingMode.REALISTIC)
	_check(absf(t_fast - 0.09) <= 0.012, "throttle_ramp_scale 2.0: %.3f s, want 0.09" % t_fast)

	# Ceiling: clamped to 30..100 %, scales the output.
	var c := KBVirtualAnalog.new()
	c.set_ceiling(0.05)
	_check(is_equal_approx(c.throttle_ceiling, 0.30), "ceiling not clamped at 30 %% (%.2f)" % c.throttle_ceiling)
	for i in 60:
		c.step(DT, {"throttle": true}, 0.0, HandlingMode.REALISTIC)
	_check(is_equal_approx(c.out.throttle, 0.30), "throttle above the ceiling (%.3f)" % c.out.throttle)
	for i in 40:
		c.adjust_ceiling(1)
	_check(is_equal_approx(c.throttle_ceiling, 1.0), "ceiling not clamped at 100 %")
	_check(is_equal_approx(c.adjust_ceiling(-3), 0.85), "3 notches down should be 85 %% (%.2f)" % c.throttle_ceiling)
	_check(is_equal_approx(c.step(DT, {"throttle": true}, 0.0, 0).throttle, 0.85), "ceiling change not applied live")

	# Steering authority: 1 at pump-track pace, monotonic down, floors at the minimum.
	var s := KBVirtualAnalog.new()
	var prev := 2.0
	var mono := true
	var curve := PackedStringArray()
	for v in range(0, 61, 2):
		var a := s.steer_authority(float(v))
		mono = mono and a <= prev + 1e-6
		prev = a
		if v % 10 == 0:
			curve.append("%d m/s %.2f" % [v, a])
	print("filter: steer authority  ", "  ".join(curve))
	_check(mono, "steer authority is not monotonic in speed")
	_check(is_equal_approx(s.steer_authority(5.0), 1.0), "no full lock at 5 m/s")
	_check(is_equal_approx(s.steer_authority(45.0), float(s.tuning.steer_min_authority)), "authority floor not reached at 45 m/s")
	# Snappy at low speed, capped at high speed, exponential (no overshoot), fast return.
	var t90 := _time_to(s, {"steer_right": true}, "steer", 0.9, 0)
	_check(t90 > 0.1 and t90 < 0.35, "low-speed steer 0->0.9 took %.3f s" % t90)
	s.reset()
	var peak := 0.0
	for i in 240:
		peak = maxf(peak, s.step(DT, {"steer_left": true}, 40.0, 0).steer * -1.0)
	_check(absf(peak - float(s.tuning.steer_min_authority)) < 0.005, "high-speed steer peak %.3f" % peak)
	var back := 0.0
	while absf(s.out.steer) > 0.02 and back < 2.0:
		back += DT
		s.step(DT, {}, 40.0, 0)
	_check(back < 0.3, "steer return took %.3f s" % back)

	# Rear brake: a tap is a gentle pulse, a hold ramps smoothly to 100 %.
	var r := KBVirtualAnalog.new()
	var tap_peak := 0.0
	var tap_on := 0.0
	var max_step := 0.0
	var last := 0.0
	for i in 120:
		var o: float = r.step(DT, {"rear_brake": i < 8}, 10.0, 0).rear_brake       # 0.067 s press
		tap_peak = maxf(tap_peak, o)
		max_step = maxf(max_step, absf(o - last))
		last = o
		if o > 0.05:
			tap_on += DT
	print("filter: rear tap peak %.2f for %.3f s" % [tap_peak, tap_on])
	_check(tap_peak >= 0.25 and tap_peak <= 0.35, "rear tap peak %.3f outside 25-35 %%" % tap_peak)
	_check(tap_on > 0.08 and tap_on < 0.3, "rear tap pulse lasted %.3f s" % tap_on)
	_check(is_zero_approx(r.out.rear_brake), "rear brake did not release after the tap")
	r.reset()
	var t_full := -1.0
	var at_window := 0.0
	last = 0.0
	var hold_step := 0.0
	for i in 240:
		var o: float = r.step(DT, {"rear_brake": true}, 10.0, 0).rear_brake
		hold_step = maxf(hold_step, o - last)
		_check(o >= last - 1e-6, "rear hold is not monotonic")
		last = o
		if i == 13:
			at_window = o
		if t_full < 0.0 and o >= 0.9999:
			t_full = (i + 1) * DT
	print("filter: rear hold %.2f at 0.12 s, 100 %% at %.3f s, largest step %.3f/tick" % [at_window, t_full, hold_step])
	_check(at_window <= 0.36, "rear hold already %.2f inside the tap window" % at_window)
	_check(t_full > 0.3 and t_full < 0.6, "rear hold reached 100 %% at %.3f s" % t_full)
	_check(hold_step < 0.08, "rear hold jumps (%.3f per tick)" % hold_step)

	# Front brake: capped + modulated at first, full afterwards.
	var fb := KBVirtualAnalog.new()
	var early_peak := 0.0
	var dips := 0
	last = 0.0
	var rising := true
	var full_t := -1.0
	for i in 180:
		var t := (i + 1) * DT
		var o: float = fb.step(DT, {"front_brake": true}, 15.0, 0).front_brake
		if t <= 0.3:
			early_peak = maxf(early_peak, o)
		if t > 0.22 and t < 0.5:
			if rising and o < last - 1e-5:
				dips += 1
				rising = false
			elif o > last + 1e-5:
				rising = true
		if full_t < 0.0 and o >= 0.999:
			full_t = t
		last = o
	print("filter: front brake peak %.2f in the first 0.3 s, %d modulation dips, 100 %% at %.3f s" % [early_peak, dips, full_t])
	_check(early_peak <= float(fb.tuning.front_abs_initial_cap) + 0.03, "front brake bites %.2f on the initial press" % early_peak)
	_check(early_peak >= 0.45, "front brake too weak early (%.2f)" % early_peak)
	_check(dips >= 1, "no anti-lock modulation on the initial press")
	_check(full_t > 0.4 and full_t < 0.8, "front brake reached 100 %% at %.3f s" % full_t)
	_check(is_equal_approx(fb.out.front_brake, 1.0), "front brake not at 100 %% when held")

	# Brake skill: with the bike's telemetry a held key follows the tyres.
	var light := {"front_load": 1500.0, "rear_load": 0.0, "front_grounded": true, "rear_grounded": false,
			"front_grip_usage": 0.6, "rear_grip_usage": 0.0, "front_locked": false, "rear_locked": false}
	var planted := {"front_load": 900.0, "rear_load": 600.0, "front_grounded": true, "rear_grounded": true,
			"front_grip_usage": 0.5, "rear_grip_usage": 0.5, "front_locked": false, "rear_locked": false}
	var sliding := planted.duplicate()
	sliding["front_grip_usage"] = 1.3
	sliding["rear_locked"] = true
	var held := func(raw: Dictionary, tel: Dictionary) -> Dictionary:
		var k := KBVirtualAnalog.new()
		for i in 240:
			k.step(DT, raw, 15.0, 0, tel)
		return k.out
	var both := {"front_brake": true, "rear_brake": true}
	var floor_f: float = fb.tuning.skill_front_floor
	print("filter: S + Space held 2 s: planted F %.2f R %.2f, rear wheel light F %.2f R %.2f, tyres past the limit F %.2f R %.2f" % [
			held.call(both, planted).front_brake, held.call(both, planted).rear_brake, held.call(both, light).front_brake,
			held.call(both, light).rear_brake, held.call(both, sliding).front_brake, held.call(both, sliding).rear_brake])
	_check(is_equal_approx(held.call(both, planted).front_brake, 1.0) and is_equal_approx(held.call(both, planted).rear_brake, 1.0),
			"brake skill holds the levers back on a planted bike (%s)" % [held.call(both, planted)])
	_check(absf(float(held.call(both, light).front_brake) - floor_f) < 0.01, "rear wheel light: front lever %.2f, want %.2f" % [
			held.call(both, light).front_brake, floor_f])
	_check(float(held.call(both, light).rear_brake) < 0.1, "rear wheel in the air: rear lever %.2f" % held.call(both, light).rear_brake)
	_check(float(held.call(both, sliding).front_brake) < 0.1 and float(held.call(both, sliding).rear_brake) < 0.1,
			"tyres past the limit: levers not eased (%s)" % [held.call(both, sliding)])
	_check(is_equal_approx(held.call({"front_brake": true, "lean_fwd": true}, light).front_brake, 1.0),
			"S with the weight forward must stay the whole lever (stoppie): %.2f" % held.call({"front_brake": true, "lean_fwd": true}, light).front_brake)
	_check(is_equal_approx(held.call({"rear_brake": true}, sliding).rear_brake, 1.0),
			"Space alone must still ramp to a lock (skid): %.2f" % held.call({"rear_brake": true}, sliding).rear_brake)
	_check(is_equal_approx(held.call(both, {}).front_brake, 1.0) and is_equal_approx(held.call(both, {}).rear_brake, 1.0),
			"without telemetry the brake keys must be the plain ramps")

	# Rider weight: keys, then Pro Mouse-Balance and the right-click override.
	var b := KBVirtualAnalog.new()
	for i in 60:
		b.step(DT, {"lean_back": true, "whip_right": true}, 0.0, 0)
	_check(is_equal_approx(b.out.body_y, -1.0) and is_equal_approx(b.out.body_x, 1.0), "key weight: %s" % [b.out])
	var m := KBVirtualAnalog.new()
	m.tuning["mouse_balance_return_rate"] = 0.0
	var px: float = m.tuning.mouse_balance_px_full
	m.step(DT, {"mouse_balance": true, "mouse_dy": px * 0.5, "mouse_dx": -px * 0.25}, 0.0, 0)
	_check(absf(float(m.out.body_y) + 0.5) < 0.01, "mouse pulled back half way: body_y %.3f, want -0.5" % m.out.body_y)
	_check(absf(float(m.out.body_x) + 0.25) < 0.01, "mouse left a quarter: body_x %.3f, want -0.25" % m.out.body_x)
	m.step(DT, {"mouse_balance": true, "mouse_look": true, "mouse_dy": -px, "mouse_dx": px}, 0.0, 0)
	_check(absf(float(m.out.body_y) + 0.5) < 0.01 and absf(float(m.out.body_x) + 0.25) < 0.01,
			"right-click held: the mouse still moved the rider (%s)" % [m.out])
	m.step(DT, {"mouse_balance": true, "mouse_dy": -px * 3.0}, 0.0, 0)
	_check(is_equal_approx(m.out.body_y, 1.0), "mouse balance not clamped at +1 (%.3f)" % m.out.body_y)
	m.tuning["mouse_balance_invert_y"] = true
	m.step(DT, {"mouse_balance": true, "mouse_dy": -px}, 0.0, 0)
	_check(is_equal_approx(m.out.body_y, 0.0), "invert Y: %.3f, want 0" % m.out.body_y)
	# Without the mode the mouse does nothing.
	var n := KBVirtualAnalog.new()
	n.step(DT, {"mouse_dy": 500.0, "mouse_dx": 500.0}, 0.0, 0)
	_check(n.out.body_x == 0.0 and n.out.body_y == 0.0, "mouse moved the rider in Standard mode")

	# Cost.
	var p := KBVirtualAnalog.new()
	var raw := {"steer_left": true, "throttle": true, "rear_brake": false, "front_brake": true,
			"lean_back": true, "mouse_balance": true, "mouse_dx": 1.0, "mouse_dy": -1.0}
	var n_steps := 200000
	var t0 := Time.get_ticks_usec()
	for i in n_steps:
		p.step(DT, raw, 12.0, 0)
	var usec := float(Time.get_ticks_usec() - t0) / n_steps
	print("filter: %.2f us per tick (GDScript, %d steps)" % [usec, n_steps])
	_check(usec < 50.0, "filter costs %.1f us per tick" % usec)


# ----------------------------------------------------------------- devices ---

func _key(code: Key, pressed := true) -> InputEventKey:
	var k := InputEventKey.new()
	k.physical_keycode = code
	k.keycode = code
	k.pressed = pressed
	return k


func _test_devices() -> void:
	var changes := []
	_mgr.device_changed.connect(func(d: int) -> void: changes.append(d))
	_mgr.set_device(_mgr.KBM)
	changes.clear()
	var jb := InputEventJoypadButton.new()
	jb.device = 0
	jb.button_index = JOY_BUTTON_A
	jb.pressed = true
	_mgr.observe(jb)
	_check(_mgr.device == _mgr.PAD_LETTERS and changes == [_mgr.PAD_LETTERS], "pad button did not switch to the pad (%s)" % [changes])
	_check(_mgr.pad_device == 0, "pad device id not recorded")
	# Mouse noise: 5 px does not flip, 30 px in one go does.
	var mm := InputEventMouseMotion.new()
	mm.relative = Vector2(3, 4)
	_mgr.observe(mm)
	_check(_mgr.device == _mgr.PAD_LETTERS, "5 px of mouse noise switched the device")
	mm.relative = Vector2(30, 0)
	_mgr.observe(mm)
	_check(_mgr.device == _mgr.KBM, "a real mouse move did not switch to KB+M")
	# Stick drift does not flip, a real deflection does.
	var ja := InputEventJoypadMotion.new()
	ja.device = 0
	ja.axis = JOY_AXIS_LEFT_X
	ja.axis_value = 0.3
	_mgr.observe(ja)
	_check(_mgr.device == _mgr.KBM, "stick drift (0.3) switched the device")
	ja.axis_value = -0.8
	_mgr.observe(ja)
	_check(_mgr.device == _mgr.PAD_LETTERS, "stick deflection did not switch to the pad")
	_mgr.observe(_key(KEY_W, false))
	_check(_mgr.device == _mgr.PAD_LETTERS, "a key RELEASE switched the device")
	_mgr.observe(_key(KEY_W))
	_check(_mgr.device == _mgr.KBM, "a key press did not switch to KB+M")
	var mb := InputEventMouseButton.new()
	mb.button_index = MOUSE_BUTTON_LEFT
	mb.pressed = true
	_mgr.observe(jb)
	_mgr.observe(mb)
	_check(_mgr.device == _mgr.KBM, "a mouse click did not switch to KB+M")
	_check(changes.size() == 6, "device_changed fired %d times, want 6 (%s)" % [changes.size(), changes])
	# Labels per device.
	_check(_mgr.label(&"rear_brake", _mgr.KBM) == "Space", "KB label for rear_brake: %s" % _mgr.label(&"rear_brake", _mgr.KBM))
	_check(_mgr.label(&"rear_brake", _mgr.PAD_LETTERS) == "LB", "pad label: %s" % _mgr.label(&"rear_brake", _mgr.PAD_LETTERS))
	_check(_mgr.label(&"rear_brake", _mgr.PAD_SHAPES) == "L1", "shape-pad label: %s" % _mgr.label(&"rear_brake", _mgr.PAD_SHAPES))
	_check(_mgr.label(&"stunt_modifier", _mgr.KBM) == "F", "KB label for stunt_modifier")
	_check(_mgr.glyph(&"crouch", _mgr.PAD_SHAPES).shape == "face_down", "crouch glyph on a shape pad: %s" % [_mgr.glyph(&"crouch", _mgr.PAD_SHAPES)])
	_check(_mgr.glyph(&"throttle", _mgr.PAD_LETTERS).text == "RT", "throttle on a letter pad")
	# Controller combinations and the long press have a name (they used to draw as "-").
	_check(_mgr.label(&"toggle_map", _mgr.PAD_LETTERS) == "R3 + X" and _mgr.label(&"toggle_map", _mgr.PAD_SHAPES) == "R3 + Square",
			"map on a pad: '%s' / '%s'" % [_mgr.label(&"toggle_map", _mgr.PAD_LETTERS), _mgr.label(&"toggle_map", _mgr.PAD_SHAPES)])
	_check(_mgr.label(&"toggle_handling", _mgr.PAD_LETTERS) == "R3 + Y" and _mgr.label(&"open_garage", _mgr.PAD_LETTERS) == "R3 + B"
			and _mgr.label(&"net_menu", _mgr.PAD_LETTERS) == "R3 + Menu" and _mgr.label(&"reset_to_spawn", _mgr.PAD_LETTERS) == "Hold View",
			"handling / garage / LAN / back to spawn on a pad: %s" % [[_mgr.label(&"toggle_handling", _mgr.PAD_LETTERS), _mgr.label(&"open_garage", _mgr.PAD_LETTERS),
			_mgr.label(&"net_menu", _mgr.PAD_LETTERS), _mgr.label(&"reset_to_spawn", _mgr.PAD_LETTERS)]])
	for action: StringName in _mgr.PAD_COMBOS:
		_check(InputMap.has_action(action) or action == &"net_menu", "pad combo for an action that exists: %s" % action)
		_check(_mgr.glyph(action, _mgr.KBM).kind != "none" or action == &"net_menu", "...which also has a key: %s" % action)
	for entry: Array in FirstRun.PRIMER:
		_check(_mgr.glyph(entry[0], _mgr.PAD_LETTERS).kind != "none" and _mgr.glyph(entry[0], _mgr.KBM).kind != "none", "first-run primer row '%s' has a button on both devices" % entry[1])
	_mgr.set_device(_mgr.KBM)


# ---------------------------------------------------------------- bindings ---

func _test_bindings() -> void:
	var b := InputBindings.new()
	_check(b.all_conflicts().is_empty(), "the default table conflicts with itself: %s" % [b.all_conflicts()])
	# Every default is a real key and labels survive a round trip.
	for id in b.action_ids():
		for spec: String in b.bindings[id]:
			var ev := InputBindings.spec_to_event(spec)
			_check(ev != null, "default %s for %s is not a valid binding" % [spec, id])
			_check(ev == null or InputBindings.event_to_spec(ev) == spec, "%s does not round-trip (%s)" % [spec, InputBindings.event_to_spec(ev) if ev != null else "null"])
	# Conflicts by context.
	_check(b.find_conflicts(&"front_brake", "key:W").size() == 1 and b.find_conflicts(&"front_brake", "key:W")[0] == &"throttle", "W for the front brake: %s" % [b.find_conflicts(&"front_brake", "key:W")])
	_check(b.find_conflicts(&"stance_foot_drag", "key:1").is_empty(), "1 (wheelie stance) must not conflict with 1 (air trick)")
	_check(b.find_conflicts(&"leg_out_left", "key:Q").is_empty(), "Q leg-out (modifier) must not conflict with Q whip")
	_check(b.find_conflicts(&"builder_slope_align", "key:G").is_empty(), "G in the builder must not conflict with the garage")
	_check(b.find_conflicts(&"camera_cycle", "key:G").has(&"open_garage"), "C -> G must conflict with the garage")
	_check(b.find_conflicts(&"trick_one_footer", "key:W").has(&"throttle"), "a trick on W must conflict with throttle")
	_check(b.find_conflicts(&"builder_place", "key:Escape").has(&"pause"), "a builder key on Esc must conflict with pause")
	_check(b.find_conflicts(&"trick_one_footer", "key:2").has(&"trick_no_footer"), "two air tricks on one key must conflict")
	# Remap + settings, save, load into a fresh object.
	b.set_binding(&"throttle", 0, "key:I")
	b.set_binding(&"crouch", 1, "mouse:8")
	b.set_binding(&"look_back", 0, "")
	b.set_setting("steer_sensitivity", 1.4)
	b.set_setting("mouse_balance", true)
	b.set_setting("wheel_mode", "ceiling")
	b.set_setting("look_sensitivity", 99.0)
	_check(b.save_file(TMP_BINDINGS), "could not write %s" % TMP_BINDINGS)
	var c := InputBindings.new()
	_check(c.load_file(TMP_BINDINGS) == "ok", "load status %s" % c.load_status)
	_check(c.bindings[&"throttle"] == ["key:I", "key:Up"], "throttle after reload: %s" % [c.bindings[&"throttle"]])
	_check(c.bindings[&"crouch"] == ["key:Alt", "mouse:8"], "crouch after reload: %s" % [c.bindings[&"crouch"]])
	_check((c.bindings[&"look_back"] as Array).is_empty(), "cleared binding came back")
	_check(is_equal_approx(c.settings.steer_sensitivity, 1.4) and c.settings.mouse_balance == true and c.settings.wheel_mode == "ceiling", "settings after reload: %s" % [c.settings])
	_check(is_equal_approx(c.settings.look_sensitivity, 3.0), "look sensitivity not clamped (%s)" % c.settings.look_sensitivity)
	_check(c.to_dict().version == InputBindings.VERSION, "version missing")
	# Applied to the InputMap: keys replaced, controller events untouched.
	var pad_before := 0
	for ev in InputMap.action_get_events(&"throttle"):
		pad_before += int(ev is InputEventJoypadMotion)
	c.apply()
	var keys := PackedStringArray()
	var pad_after := 0
	for ev in InputMap.action_get_events(&"throttle"):
		pad_after += int(ev is InputEventJoypadMotion)
		if ev is InputEventKey:
			keys.append(InputBindings.event_to_spec(ev))
	_check(keys == PackedStringArray(["key:I", "key:Up"]), "InputMap throttle keys: %s" % [keys])
	_check(pad_after == pad_before and pad_after >= 1, "controller binding of throttle changed (%d -> %d)" % [pad_before, pad_after])
	InputBindings.new().apply()

	# Unknown keys, wrong types, wheel "buttons": ignored.
	var f := FileAccess.open(TMP_BINDINGS, FileAccess.WRITE)
	f.store_string(JSON.stringify({"version": 7, "future": [1, 2], "settings": {"steer_sensitivity": "fast", "nope": 3, "invert_y": true},
			"bindings": {"throttle": ["key:T", "mouse:4", 12, "key:NotAKey", "key:Y", "key:U"], "made_up": ["key:P"], "pause": "Escape"}}))
	f.close()
	var u := InputBindings.new()
	_check(u.load_file(TMP_BINDINGS) == "ok", "a file with unknown keys was rejected")
	_check(u.bindings[&"throttle"] == ["key:T", "key:Y"], "throttle from a messy file: %s" % [u.bindings[&"throttle"]])
	_check(not u.bindings.has(&"made_up") and u.bindings[&"pause"] == ["key:Escape"], "unknown / malformed actions leaked in")
	_check(is_equal_approx(u.settings.steer_sensitivity, 1.0) and u.settings.invert_y == true and not u.settings.has("nope"), "settings from a messy file: %s" % [u.settings])
	# Corrupted file: defaults.
	for junk in ["{ \"bindings\": { \"throttle\": [", "[1, 2, 3]", "", "\u0001garbage {{"]:
		f = FileAccess.open(TMP_BINDINGS, FileAccess.WRITE)
		f.store_string(junk)
		f.close()
		var x := InputBindings.new()
		x.set_binding(&"throttle", 0, "key:I")
		_check(x.load_file(TMP_BINDINGS) == "corrupt", "junk file '%s' loaded as %s" % [junk.left(12), x.load_status])
		_check(x.bindings == InputBindings.defaults() and x.settings == InputBindings.SETTING_DEFAULTS, "junk file did not fall back to the defaults")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(TMP_BINDINGS))
	_check(InputBindings.new().load_file(TMP_BINDINGS) == "missing", "missing file status")

	# The remap screen: capture, conflict, replace, reset.
	var menu := ControlsMenu.new()
	menu.bindings = InputBindings.new()
	menu.save_path = TMP_BINDINGS
	root.add_child(menu)
	menu.open(ControlsMenu.PAGE_REMAP)
	_check(menu.is_open() and menu.current_page() == ControlsMenu.PAGE_REMAP, "remap page did not open")
	menu.begin_capture(&"camera_cycle", 0)
	_check(menu.is_capturing() and menu.slot_text(&"camera_cycle", 0) == "press...", "slot not waiting for a key")
	_check(menu.offer("key:K") == "bound" and menu.bindings.get_binding(&"camera_cycle", 0) == "key:K", "free key was not bound")
	menu.begin_capture(&"camera_cycle", 0)
	_check(menu.offer("key:R") == "conflict", "R (reset bike) was accepted for the camera")
	_check(menu.bindings.get_binding(&"camera_cycle", 0) == "key:K", "a refused key changed the binding")
	menu.confirm_replace()
	_check(menu.bindings.get_binding(&"camera_cycle", 0) == "key:R" and (menu.bindings.bindings[&"reset_bike"] as Array).is_empty(),
			"Replace did not move the key")
	_check(menu.bindings.all_conflicts().is_empty(), "conflicts left after Replace")
	menu.reset_bindings()
	_check(menu.bindings.bindings == InputBindings.defaults(), "reset to defaults")
	menu.bindings.set_binding(&"camera_cycle", 0, "key:K")
	menu.close()
	var saved := InputBindings.new()
	saved.load_file(TMP_BINDINGS)
	_check(saved.get_binding(&"camera_cycle", 0) == "key:K", "closing the menu did not save")
	menu.free()


# ------------------------------------------------------------- mouse stack ---

func _test_mouse_stack() -> void:
	var m := MouseCapture.new()
	m.apply_to_os = false
	_check(m.evaluate() == MouseCapture.VISIBLE, "empty stack must be VISIBLE")
	var riding := [true]
	var ride := m.request(self, MouseCapture.CAPTURED, func() -> bool: return riding[0])
	_check(m.evaluate() == MouseCapture.CAPTURED, "riding must capture")
	# Pause -> Controls on top -> close Controls -> close Pause.
	var open := {"pause": false, "controls": false, "garage": false}
	var owner_a := Node.new()
	var owner_b := Node.new()
	m.request(owner_a, MouseCapture.VISIBLE, func() -> bool: return open.pause)
	m.request(owner_b, MouseCapture.VISIBLE, func() -> bool: return open.controls)
	_check(m.evaluate() == MouseCapture.CAPTURED and not m.menu_open(), "closed menus must not free the pointer")
	open.pause = true
	_check(m.evaluate() == MouseCapture.VISIBLE and m.menu_open(), "pause menu must free the pointer")
	open.controls = true
	_check(m.evaluate() == MouseCapture.VISIBLE, "nested menu")
	open.pause = false
	_check(m.evaluate() == MouseCapture.VISIBLE, "inner menu still open after the outer closed")
	open.controls = false
	_check(m.evaluate() == MouseCapture.CAPTURED, "all menus closed: back to CAPTURED")
	# A screen freed while open cannot leave the cursor stuck either way.
	open.pause = true
	_check(m.evaluate() == MouseCapture.VISIBLE, "re-open")
	owner_a.free()
	_check(m.evaluate() == MouseCapture.CAPTURED, "freed menu still holds the pointer")
	# Explicit ids.
	var id := m.request(null, MouseCapture.VISIBLE)
	_check(m.evaluate() == MouseCapture.VISIBLE, "unconditional request")
	m.release(id)
	_check(m.evaluate() == MouseCapture.CAPTURED, "release(id)")
	# Focus loss, Esc, pause.
	m.focused = false
	_check(m.evaluate() == MouseCapture.VISIBLE, "no focus must be VISIBLE")
	m.focused = true
	m.evaluate()
	m.force_visible()
	_check(m.mode == MouseCapture.VISIBLE, "Esc must free the pointer at once")
	_check(m.evaluate() == MouseCapture.CAPTURED, "after Esc with nothing open the ride re-captures")
	m.paused = true
	_check(m.evaluate() == MouseCapture.VISIBLE, "a paused tree must show the pointer")
	var drone := m.request(self, MouseCapture.CAPTURED_PAUSED)
	_check(m.evaluate() == MouseCapture.CAPTURED, "drone camera keeps the pointer while paused")
	open.controls = true
	_check(m.evaluate() == MouseCapture.VISIBLE, "a menu over the drone camera")
	open.controls = false
	m.release(drone)
	m.paused = false
	riding[0] = false
	_check(m.evaluate() == MouseCapture.VISIBLE, "rider input off: VISIBLE")
	m.release(ride)
	m.release_owner(owner_b)
	_check(m.request_count() == 0, "requests left: %d" % m.request_count())
	_check(m.os_changes == 0, "headless stack touched Input.mouse_mode")
	owner_b.free()
	# The autoload in a headless run never captures.
	_check(DisplayServer.get_name() != "headless" or not _mgr.mouse.apply_to_os, "headless manager would capture the mouse")
	# Mouse motion routing: camera by default, rider in mouse-balance, camera again with right-click / look_only.
	var cap: int = _mgr.mouse.request(self, MouseCapture.CAPTURED)
	_mgr.mouse.evaluate()
	var mm := InputEventMouseMotion.new()
	mm.relative = Vector2(10, -4)
	_mgr.take_look_delta()
	_mgr.observe(mm)
	_check(_mgr.take_look_delta() == Vector2(10, -4) and _mgr.take_balance_delta() == Vector2.ZERO, "mouse motion should be camera look")
	_mgr.bindings.set_setting("mouse_balance", true)
	_mgr.observe(mm)
	_check(_mgr.take_balance_delta() == Vector2(10, -4) and _mgr.take_look_delta() == Vector2.ZERO, "mouse-balance: motion should move the rider")
	_mgr.look_only = true
	_mgr.observe(mm)
	_check(_mgr.take_look_delta() == Vector2(10, -4), "drone / builder: motion is look")
	_mgr.look_only = false
	_mgr.bindings.set_setting("mouse_balance", false)
	_mgr.mouse.release(cap)
	_mgr.mouse.evaluate()
	_mgr.observe(mm)
	_check(_mgr.take_look_delta() == Vector2.ZERO, "mouse motion counted while the pointer is free")


# ------------------------------------------------------------------ camera ---

func _test_camera() -> void:
	var target := RigidBody3D.new()
	target.freeze = true
	target.add_to_group(&"player_bike")
	root.add_child(target)
	target.global_position = Vector3(0, 0.6, 0)
	var cam := ChaseCamera.new()
	root.add_child(cam)
	cam.set_process(false)
	await physics_frame
	var seen := PackedStringArray()
	var signals := []
	cam.mode_changed.connect(func(m: int) -> void: signals.append(m))
	for i in ChaseCamera.MODE_COUNT:
		seen.append(cam.mode_name())
		cam._process(DT)
		_check(cam.global_transform.is_finite(), "%s view: camera transform not finite" % cam.mode_name())
		match cam.mode:
			ChaseCamera.Mode.HELMET:
				_check(cam.global_position.distance_to(target.global_position + cam.helmet_fallback) < 0.05, "helmet camera is not at the head")
				_check(cam.near >= cam.helmet_near - 0.001, "helmet view near plane %.3f" % cam.near)
			ChaseCamera.Mode.HANDLEBAR:
				_check(cam.global_position.distance_to(target.global_position) < 1.2, "handlebar camera is not on the bike")
			ChaseCamera.Mode.FAR:
				_check(cam.global_position.distance_to(target.global_position) > cam.distance + 2.0, "far view is not further away")
			ChaseCamera.Mode.LOW_WHEELIE:
				_check(cam.global_position.y < target.global_position.y + 0.3, "low view is not low")
			ChaseCamera.Mode.SIDE:
				_check(absf(cam.global_position.x - target.global_position.x) > 3.0, "side view is not at the side")
		if cam.mode != ChaseCamera.Mode.HELMET:
			_check(cam.near < 0.1, "near plane not restored in %s view (%.3f)" % [cam.mode_name(), cam.near])
		cam.cycle_mode()
	_check(seen == PackedStringArray(["Chase", "Far", "Low Wheelie", "Helmet", "Handlebar", "Side"]), "camera cycle: %s" % [seen])
	_check(cam.mode == ChaseCamera.Mode.CHASE and signals.size() == 6, "six presses must come back to Chase (%s)" % [signals])

	# Free look: holds while idle < freelook_idle_s, then is back in freelook_return_s.
	cam.add_orbit(1.2, 0.3)
	var t := 0.0
	var started := -1.0
	var done := -1.0
	var half := 0.0
	while t < 3.0 and done < 0.0:
		t += DT
		cam._process(DT)
		var o := cam.get_orbit()
		if started < 0.0 and absf(o.x - 1.2) > 1e-4:
			started = t
		if started >= 0.0 and half == 0.0 and t - started >= cam.freelook_return_s * 0.5:
			half = o.x
		if o == Vector2.ZERO:
			done = t
	print("camera: free-look held %.3f s, spring-back %.3f s (half way: %.2f of 1.20 rad)" % [started, done - started, half])
	_check(absf(started - cam.freelook_idle_s) < 0.03, "spring-back started after %.3f s idle, want %.2f" % [started, cam.freelook_idle_s])
	_check(absf((done - started) - 0.4) < 0.03, "spring-back took %.3f s, want 0.40" % (done - started))
	_check(half > 0.3 and half < 0.9, "spring-back is not smooth (%.2f at half time)" % half)
	# New input during the return cancels it.
	cam.add_orbit(0.5, 0.0)
	for i in int((cam.freelook_idle_s + 0.1) / DT):
		cam._process(DT)
	cam.add_orbit(0.1, 0.0)
	var mid := cam.get_orbit().x
	cam._process(DT)
	_check(is_equal_approx(cam.get_orbit().x, mid), "input during the spring-back did not stop it")
	# Pitch clamp.
	cam.add_orbit(0.0, 5.0)
	_check(cam.get_orbit().y <= deg_to_rad(cam.freelook_pitch_limit_deg) + 1e-4, "free-look pitch not clamped")
	# Mouse through the manager (sensitivity + invert).
	cam.snap()
	var cap: int = _mgr.mouse.request(self, MouseCapture.CAPTURED)
	_mgr.mouse.evaluate()
	var mm := InputEventMouseMotion.new()
	mm.relative = Vector2(100, 50)
	_mgr.observe(mm)
	cam._process(DT)
	_check(cam.get_orbit().x > 0.2 and cam.get_orbit().y < -0.1, "mouse right / down should look right / down: %s" % cam.get_orbit())
	_mgr.mouse.release(cap)
	_mgr.mouse.evaluate()

	# Drone: detaches, flies without the target, FOV clamps, returns behind the bike.
	cam.snap()
	var before := cam.global_transform
	cam.enter_drone()
	_check(cam.is_drone() and cam.process_mode == Node.PROCESS_MODE_ALWAYS, "drone camera must run while paused")
	cam.drone_move(Vector3(0, 0, -5.0), 0.4, -0.2)
	cam._process(DT)
	_check(cam.global_position.distance_to(before.origin) > 4.9, "drone did not fly")
	target.global_position += Vector3(50, 0, 0)
	var at := cam.global_position
	cam._process(DT)
	_check(cam.global_position.is_equal_approx(at), "drone followed the bike")
	for i in 100:
		cam.add_drone_fov(-1.0)
	_check(is_equal_approx(cam.get_drone_fov(), cam.drone_fov_min), "drone FOV min")
	for i in 100:
		cam.add_drone_fov(1.0)
	_check(is_equal_approx(cam.get_drone_fov(), cam.drone_fov_max), "drone FOV max")
	cam.exit_drone()
	_check(not cam.is_drone() and cam.global_position.distance_to(target.global_position) < 6.0, "leaving the drone did not return to the bike")
	cam.free()
	target.free()


# ----------------------------------------------------------------- builder ---

func _clean_spots() -> void:
	var dir := DirAccess.open(TMP_SPOTS)
	if dir != null:
		for file in dir.get_files():
			dir.remove(file)
		DirAccess.remove_absolute(ProjectSettings.globalize_path(TMP_SPOTS))


func _make_builder(world: Node3D) -> SpotBuilder:
	var b := SpotBuilder.new()
	b.world = world
	b.map_id = "kbm_test"
	b.save_dir = TMP_SPOTS
	b.is_online = func() -> bool: return _online
	root.add_child(b)
	b.set_process(false)
	return b


func _test_builder() -> void:
	_clean_spots()
	var world := Node3D.new()
	root.add_child(world)
	var ground := StaticBody3D.new()
	ground.collision_layer = 1
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(400, 1, 400)
	shape.shape = box
	shape.position = Vector3(0, -0.5, 0)
	ground.add_child(shape)
	world.add_child(ground)
	var wall := StaticBody3D.new()
	wall.collision_layer = 1
	var wshape := CollisionShape3D.new()
	var wbox := BoxShape3D.new()
	wbox.size = Vector3(1, 20, 20)
	wshape.shape = wbox
	wall.add_child(wshape)
	wall.position = Vector3(30, 10, 0)
	world.add_child(wall)
	await physics_frame
	await physics_frame

	# Every catalogue piece builds with collision + the surface meta; rails carry a grind path.
	_check(SpotCatalog.PIECES.size() >= 8, "catalogue has %d pieces" % SpotCatalog.PIECES.size())
	for id in SpotCatalog.ids():
		var node := SpotCatalog.build(id, false, &"kbm_test", 1)
		var body := node.get_node_or_null(^"Body") as StaticBody3D
		_check(body != null and body.collision_layer == 1 and body.has_meta(&"surface"), "%s: no world collider with a surface meta" % id)
		_check(body != null and body.find_children("*", "CollisionShape3D", true, false).size() >= 1, "%s: no collision shape" % id)
		_check(node.find_children("*", "MeshInstance3D", true, false).size() >= 1, "%s: no mesh" % id)
		var rails := node.find_children("*", "Path3D", true, false)
		var kind := str(SpotCatalog.info(id).kind)
		_check(rails.size() == (1 if kind == "rail" else (2 if kind == "ledge" else 0)), "%s: %d grind paths" % [id, rails.size()])
		for r: Path3D in rails:
			_check(r is GrindRail3D, "%s: rail is not a GrindRail3D" % id)
			_check(r.is_in_group(&"grind_rail") and r.curve != null and r.curve.point_count >= 2, "%s: rail not adoptable" % id)
			for key: StringName in [&"rail_id", &"spot_id", &"material_type", &"kind", &"difficulty_tier"]:
				_check(key in r or r.has_meta(key), "%s: rail has no %s" % [id, key])
		var ghost := SpotCatalog.build(id, true)
		_check(ghost.find_children("*", "CollisionShape3D", true, false).is_empty() and ghost.find_children("*", "Path3D", true, false).is_empty(),
				"%s: the ghost has collision or a rail" % id)
		ghost.free()
		node.free()
	# Rails placed in the world are GrindRail3D the grind controller finds (GrindRailIndex).
	for id: StringName in [&"rail_flat", &"rail_kinked", &"box_ledge"]:
		var piece := SpotCatalog.build(id, false, &"kbm_test", 7)
		world.add_child(piece)
		piece.global_transform = Transform3D(Basis(Vector3.UP, 0.7), Vector3(300, 0, 300))
		var control: Array = SpotCatalog.info(id).get("points", [])
		for r: Path3D in piece.find_children("*", "Path3D", true, false):
			var g := r as GrindRail3D
			_check(g != null, "%s: placed rail is not a GrindRail3D" % id)
			if g == null:
				continue
			g.refresh()                                   # moved after entering the tree
			var d := GrindRailIndex.data_of(g)
			_check(d != null and d.is_valid() and not d.cells.is_empty(), "%s: rail not in GrindRailIndex" % id)
			if d == null:
				continue
			_check(d.rail_id == g.rail_id and String(d.rail_id).begins_with(String(id)) and d.spot_id == &"kbm_test"
					and d.kind == SpotCatalog.info(id).rail_kind and d.material == SpotCatalog.info(id).material_type
					and d.tier == int(SpotCatalog.info(id).tier), "%s: rail tags %s %s %s %s %d" % [id, d.rail_id, d.spot_id, d.kind, d.material, d.tier])
			var mid := d.point_at(d.length * 0.5, d.segment_at(d.length * 0.5))
			var hits: Array = []
			GrindRailIndex.query(mid, hits)
			_check(hits.has(d) and GrindRailIndex.query_radius(mid, 2.0).has(d), "%s: index query misses the rail" % id)
			_check((piece.get_node(^"Body") as Node).is_in_group(&"grind_solid"), "%s: body not a grind solid" % id)
			if id == &"rail_flat":
				_check(d.points.size() == 2 and absf(d.length - 5.0) < 0.001, "rail_flat: %d points, %.2f m" % [d.points.size(), d.length])
			elif id == &"rail_kinked":
				var want_len := 0.0
				var on_curve := true
				for k in control.size():
					var w: Vector3 = piece.global_transform * (control[k] as Vector3)
					if k > 0:
						want_len += (control[k - 1] as Vector3).distance_to(control[k])
					var c := d.closest(w)
					on_curve = on_curve and d.point_at(c[0], c[1]).distance_to(w) < 0.001
				var max_gap := 0.0
				for k in d.points.size() - 1:
					max_gap = maxf(max_gap, d.points[k].distance_to(d.points[k + 1]))
				_check(d.points.size() > control.size() and g.curve.point_count == d.points.size(), "rail_kinked: %d points for %d control points" % [d.points.size(), control.size()])
				_check(on_curve and absf(d.length - want_len) < 0.001 and max_gap <= SpotCatalog.RAIL_POINT_SPACING + 0.001,
						"rail_kinked: off its curve (length %.3f, want %.3f, gap %.2f)" % [d.length, want_len, max_gap])
				var kinks := 0
				for k in d.points.size():
					if d.corner_angle(k) >= GrindRailData.KINK_ANGLE:
						kinks += 1
				_check(kinks == 2, "rail_kinked: %d kinks" % kinks)
			else:
				# Ledge: the solid (the box centre) is on the left of the point order.
				var t := d.tangent(0)
				var left := Vector3.UP.cross(t)
				_check(left.dot(piece.global_position - d.points[0]) > 0.1, "box_ledge: solid not on the left of %s" % d.rail_id)
		var gone: Array = piece.find_children("*", "Path3D", true, false)
		world.remove_child(piece)
		for r: Node in gone:
			_check(GrindRailIndex.data_of(r) == null, "%s: rail still indexed after removal" % id)
		piece.free()
	# Ramp surface: a ray straight down onto the middle of a kicker hits its face, normal up-ish.
	var kicker := SpotCatalog.build(&"kicker_m", false)
	world.add_child(kicker)
	kicker.global_position = Vector3(-40, 0, -40)
	await physics_frame
	await physics_frame
	var space := world.get_world_3d().direct_space_state
	var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(Vector3(-40, 5, -40.8), Vector3(-40, -1, -40.8), 1))
	_check(not hit.is_empty() and hit.position.y > 0.2 and hit.position.y < 1.1 and hit.normal.y > 0.5,
			"kicker face not solid where it is drawn: %s" % [hit.get("position", "miss")])
	var lip := space.intersect_ray(PhysicsRayQueryParameters3D.create(Vector3(-40, 5, -41.65), Vector3(-40, -1, -41.65), 1))
	_check(not lip.is_empty() and absf(lip.position.y - 1.1) < 0.12, "kicker lip height %s, want 1.1" % [lip.get("position", "miss")])
	kicker.free()

	var b := _make_builder(world)
	# Aim at the ground / at a wall.
	b.select(SpotCatalog.ids().find(&"kicker_m"))
	b.aim_ray(Vector3(5, 6, 5), Vector3(0.2, -1, -0.3))
	_check(bool(b.aim.hit) and bool(b.aim.valid) and absf(float(b.aim.position.y)) < 0.01, "aim at the ground: %s" % [b.aim])
	var node := b.place_at_aim()
	_check(node != null and node.get_parent() == world and b.piece_count() == 1, "place at the aim point")
	b.aim_ray(Vector3(20, 8, 0), Vector3(1, 0, 0))
	_check(bool(b.aim.hit) and not bool(b.aim.valid), "a wall was accepted as ground: %s" % [b.aim.reason])
	_check(b.place_at_aim() == null and b.piece_count() == 1, "placed on a wall")
	b.aim_ray(Vector3(0, 50, 0), Vector3(0, 1, 0))
	_check(not bool(b.aim.hit) and b.place_at_aim() == null, "placed in the sky")
	# Rotation: 15 deg snap, Shift = smooth.
	b.yaw_deg = 0.0
	b.rotate_steps(1)
	b.rotate_steps(1)
	_check(is_equal_approx(b.yaw_deg, 30.0), "two notches = %.1f deg" % b.yaw_deg)
	b.rotate_steps(1, true)
	_check(is_equal_approx(b.yaw_deg, 33.0), "smooth notch = %.1f deg" % b.yaw_deg)
	b.rotate_steps(1)
	_check(is_equal_approx(b.yaw_deg, 45.0), "snap after smooth = %.1f deg" % b.yaw_deg)
	b.rotate_steps(-4)
	_check(is_equal_approx(b.yaw_deg, 345.0), "wrap = %.1f deg" % b.yaw_deg)
	b.yaw_deg = 90.0
	var xf := b.piece_transform(Vector3(10, 0, 10), Vector3.UP)
	_check((-xf.basis.z).is_equal_approx(Vector3.FORWARD.rotated(Vector3.UP, PI * 0.5)) and xf.basis.y.is_equal_approx(Vector3.UP), "yaw 90 transform")
	# Slope align.
	var slope := Vector3(0.0, 1.0, 0.3).normalized()
	_check(b.piece_transform(Vector3.ZERO, slope).basis.y.is_equal_approx(Vector3.UP), "tilted without slope-align")
	b.toggle_slope_align()
	var tilted := b.piece_transform(Vector3.ZERO, slope)
	_check(tilted.basis.y.is_equal_approx(slope) and absf(tilted.basis.determinant() - 1.0) < 1e-4, "slope-align basis")
	b.toggle_slope_align()
	# Delete by aiming at a piece (after physics knows it).
	var rail := b.place(&"rail_flat", b.piece_transform(Vector3(-20, 0, 0), Vector3.UP))
	var ledge := b.place(&"box_ledge", b.piece_transform(Vector3(-20, 0, 12), Vector3.UP))
	_check(rail != null and ledge != null and b.piece_count() == 3, "place rail + ledge")
	await physics_frame
	await physics_frame
	b.aim_ray(Vector3(-20, 5, 12), Vector3.DOWN)
	_check(b.aim.piece == ledge, "aim did not find the ledge: %s" % [b.aim.piece])
	_check(b.delete_at_aim() and b.piece_count() == 2 and not ledge.is_inside_tree(), "delete the ledge")
	b.aim_ray(Vector3(100, 5, 100), Vector3.DOWN)
	_check(not b.delete_at_aim() and b.piece_count() == 2, "deleted the terrain")
	# Too close to the bike.
	var bike := Node3D.new()
	world.add_child(bike)
	bike.global_position = Vector3(60, 0.6, 60)
	b.bike = bike
	_check(not b.check_spot(&"kicker_s", Vector3(60.5, 0, 60), Vector3.UP).is_empty(), "a ramp on top of the bike was allowed")
	_check(b.check_spot(&"kicker_s", Vector3(70, 0, 60), Vector3.UP).is_empty(), "a ramp 10 m from the bike was refused")

	# Save / restore into a second builder (same map id), transforms intact.
	var want := []
	for p in b.pieces():
		want.append([p.id, p.xf])
	_check(FileAccess.file_exists(b.save_path()), "no save file after placing")
	var b2 := _make_builder(world)
	_check(b2.load_saved() == 2, "restored %d pieces, want 2" % b2.piece_count())
	for i in mini(want.size(), b2.piece_count()):
		var got: Dictionary = b2.pieces()[i]
		_check(got.id == want[i][0] and (got.xf as Transform3D).is_equal_approx(want[i][1]), "piece %d changed across save / load" % i)
		_check((got.node as Node3D).get_parent() == world, "restored piece not in the world")
	# Another map has its own (empty) file.
	var b3 := _make_builder(world)
	b3.map_id = "kbm_other"
	_check(b3.load_saved() == 0, "pieces leaked into another map")
	# Corrupt save: empty, no crash.
	var f := FileAccess.open(b3.save_path(), FileAccess.WRITE)
	f.store_string("{ not json")
	f.close()
	_check(b3.load_saved() == 0, "corrupt spot file")
	b2.clear(false)
	b2.free()
	b3.free()

	# Piece limit.
	b.clear()
	b.use_save = false
	var refusals := []
	b.refused.connect(func(reason: String) -> void: refusals.append(reason))
	for i in SpotBuilder.MAX_PIECES + 3:
		b.place(&"kicker_s", Transform3D(Basis.IDENTITY, Vector3(-150.0 + i * 3.0, 0, -100)))
	_check(b.piece_count() == SpotBuilder.MAX_PIECES, "piece limit: %d placed" % b.piece_count())
	_check(refusals.size() == 3 and str(refusals[0]).contains("limit"), "limit refusals: %s" % [refusals])
	b.use_save = true
	b.clear()
	_check(b.piece_count() == 0, "clear")

	# Online: no placement, the builder does not open, local pieces leave the world.
	var kept := b.place(&"kicker_s", Transform3D(Basis.IDENTITY, Vector3(0, 0, -50)))
	refusals.clear()
	_online = true
	_check(b.place(&"kicker_s", Transform3D(Basis.IDENTITY, Vector3(5, 0, -50))) == null and b.piece_count() == 1, "placed while online")
	_check(not b.open() and not b.is_open(), "the builder opened while online")
	_check(refusals.size() == 2 and str(refusals[1]) == SpotBuilder.MSG_ONLINE, "online message: %s" % [refusals])
	b._process(1.0)
	_check(kept.get_parent() == null, "local pieces stayed in the world while online")
	_online = false
	b._process(1.0)
	_check(kept.get_parent() == world, "local pieces did not come back offline")

	# Open with a camera: ghost follows the aim and is tinted; close leaves the drone.
	var target := RigidBody3D.new()
	target.freeze = true
	world.add_child(target)
	target.global_position = Vector3(0, 0.6, 0)
	var cam := ChaseCamera.new()
	cam.target_path = NodePath("../" + str(target.name))
	world.add_child(cam)
	cam.set_process(false)
	b.camera = cam
	b.bike = target
	_check(b.open() and cam.is_drone(), "builder did not take the camera")
	_check(_mgr.look_only, "builder did not claim the mouse for look")
	b._process(DT)
	var ghost := b.get_ghost()
	_check(ghost != null and ghost.is_inside_tree(), "no ghost")
	b.select(b.selected + 1)
	b._process(DT)
	_check(b.get_ghost() != ghost, "ghost did not follow the catalogue selection")
	b.close()
	_check(not b.is_open() and not cam.is_drone() and b.get_ghost() == null and not _mgr.look_only, "builder did not close cleanly")
	b.clear(false)
	b.free()
	world.free()
	_clean_spots()


# ------------------------------------------------------------------ glyphs ---

func _test_glyphs() -> void:
	var bar := InputPromptBar.new()
	root.add_child(bar)
	bar.set_prompts([[&"rear_brake", "Rear brake"], [&"stunt_modifier", "Stunt"], [{"kind": "key", "text": "Scroll"}, "FOV"]])
	var g := bar.glyphs()
	_check(g.size() == 3, "prompt bar has %d glyphs" % g.size())
	_mgr.set_device(_mgr.KBM)
	_check(g[0].get_glyph().text == "Space" and g[0].get_glyph().kind == "key", "KB+M prompt: %s" % [g[0].get_glyph()])
	_check(g[1].get_glyph().text == "F", "KB+M stunt prompt: %s" % [g[1].get_glyph()])
	_mgr.set_device(_mgr.PAD_LETTERS)
	_check(g[0].get_glyph().text == "LB" and g[0].get_glyph().kind == "pad", "pad prompt after the switch: %s" % [g[0].get_glyph()])
	_check(g[1].get_glyph().text == "RB", "pad stunt prompt: %s" % [g[1].get_glyph()])
	_mgr.set_device(_mgr.PAD_SHAPES)
	_check(g[0].get_glyph().text == "L1", "shape-pad prompt: %s" % [g[0].get_glyph()])
	_check(g[2].get_glyph().text == "Scroll", "fixed glyph changed with the device")
	# A remap shows up in the prompt at once.
	_mgr.set_device(_mgr.KBM)
	_mgr.bindings.set_binding(&"rear_brake", 0, "mouse:2")
	_check(g[0].get_glyph().kind == "mouse" and g[0].get_glyph().shape == "right", "remap not reflected in the prompt: %s" % [g[0].get_glyph()])
	_mgr.bindings.reset_to_defaults()
	_check(g[0].get_glyph().text == "Space", "reset not reflected in the prompt")
	bar.free()

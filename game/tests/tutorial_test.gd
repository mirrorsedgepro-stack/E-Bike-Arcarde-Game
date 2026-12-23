extends SceneTree
## The riding tutorial: TutorialModel's rules step by step (pure), then the
## real TutorialMap ridden by a scripted rider through every step - throttle,
## brake, lean, power maps, wheelie, jump (the kicker), grind (the rail
## beside the second kicker), garage, end card - once per handling mode, on
## the starter bike the tutorial lends.
##
##   godot --headless --path game -s res://tests/tutorial_test.gd [-- --verbose-checks]
##
## With a display, `-- --shots=/abs/dir` saves a PNG of each step.

const BASE := "user://tutorial_test"
const STEP_TIMEOUT_S := 30.0

var _failures: PackedStringArray = []
var _checks := 0
var _shots_dir := ""
## The TutorialMap (untyped: its script needs the autoloads, which a -s script compiles before).
var _map: Node
var _mode_name := ""
var _trace := false
var _only_mode := -1


func _initialize() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if OS.get_cmdline_user_args().has("--verbose-checks"):
		print("%s %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		_failures.append(what)


func _frames(count: int) -> void:
	for i: int in count:
		await process_frame


func _shot(shot_name: String) -> void:
	if _shots_dir.is_empty() or DisplayServer.get_name() == "headless":
		return
	await _frames(6)
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	image.save_png(_shots_dir.path_join(shot_name + ".png"))
	print("evt=shot file=%s size=%dx%d" % [shot_name, image.get_width(), image.get_height()])


func _run() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg == "--trace":
			_trace = true
		elif arg == "--arcade":
			_only_mode = HandlingMode.ARCADE
		elif arg == "--realistic":
			_only_mode = HandlingMode.REALISTIC
		if arg.begins_with("--shots="):
			_shots_dir = arg.trim_prefix("--shots=")
			DirAccess.make_dir_recursive_absolute(_shots_dir)
	var save := root.get_node(^"/root/SaveGame")
	save.use_slots(BASE.path_join("saves"), "")
	_test_model()
	_test_content()
	if not ClassDB.class_exists(&"EBikeBody3D"):
		print("SKIP tutorial ride: the native bike extension is not built")
	else:
		for mode: int in [HandlingMode.REALISTIC, HandlingMode.ARCADE]:
			if _only_mode < 0 or _only_mode == mode:
				await _ride(mode)
	if _failures.is_empty():
		print("TUTORIAL TEST: PASS (%d checks)" % _checks)
	else:
		for line: String in _failures:
			print("FAIL: " + line)
		print("TUTORIAL TEST: FAIL (%d of %d)" % [_failures.size(), _checks])
	quit(0 if _failures.is_empty() else 1)


# ------------------------------------------------------------------ model ---

func _feed(m: TutorialModel, seconds: float, state: Dictionary) -> void:
	var t := 0.0
	while t < seconds:
		m.update(1.0 / 60.0, state)
		t += 1.0 / 60.0


func _test_model() -> void:
	var ids := PackedStringArray()
	for s: Dictionary in TutorialModel.STEPS:
		ids.append(str(s.id))
		_check(not str(s.title).is_empty() and not str(s.text).is_empty() and not (s.prompts as Array).is_empty(), "step %s has a title, a text and prompts" % s.id)
		for p: Array in s.prompts:
			_check(InputMap.has_action(p[0]), "step %s: action %s exists" % [s.id, p[0]])
	_check(ids == PackedStringArray(["throttle", "brake", "lean", "power", "wheelie", "jump", "grind", "garage", "lan"]), "the nine steps in order (%s)" % [ids])
	var power: Dictionary = TutorialModel.STEPS[TutorialModel.index_of("power")]
	_check(str(power.text).contains("STREET") and str(power.text).contains("FULL") and str(power.text).contains("LIFT CONTROL"), "the power step explains the maps and lift control")
	_check(str(TutorialModel.STEPS[0].bike) == "starter" and str(power.bike) == "loaner", "the tutorial starts on the starter bike and lends a bigger one for power maps")

	var m := TutorialModel.new()
	var changes := [0]
	m.step_changed.connect(func(_i: int) -> void: changes[0] += 1)
	m.start()
	_check(m.step_id() == "throttle" and changes[0] == 1 and not m.finished, "starts on throttle")
	_feed(m, 1.0, {"speed": 3.0})
	_check(m.step_id() == "throttle" and absf(m.progress() - 3.0 / TutorialModel.THROTTLE_SPEED) < 0.01, "3 m/s is not enough (progress %.2f)" % m.progress())
	_feed(m, 0.1, {"speed": 7.0})
	_check(m.step_id() == "throttle", "the speed must hold for a moment")
	_feed(m, 0.3, {"speed": 7.0})
	_check(m.step_id() == "brake", "23 km/h held -> brake step (%s)" % m.step_id())
	var b := TutorialModel.new()
	b.start(TutorialModel.index_of("brake"))
	_feed(b, 0.5, {"speed": 0.0})
	_check(b.step_id() == "brake", "standing still without having moved does not finish the brake step")
	_feed(m, 0.2, {"speed": 5.0})
	_feed(m, 0.4, {"speed": 0.2})
	_check(m.step_id() == "lean", "rolling, then stopped -> lean step (%s)" % m.step_id())
	_feed(m, 2.0, {"speed": 5.0, "yaw_rate": deg_to_rad(30.0)})
	_check(m.step_id() == "lean" and absf(m.progress() - 0.5) < 0.02, "a left turn alone is half the lean step (%.2f)" % m.progress())
	_feed(m, 1.0, {"speed": 5.0, "yaw_rate": deg_to_rad(-30.0), "front_grounded": false})
	_check(m.step_id() == "lean", "turning with a wheel in the air does not count")
	_feed(m, 1.5, {"speed": 5.0, "yaw_rate": deg_to_rad(-30.0)})
	_check(m.step_id() == "power", "left and right -> power step (%s)" % m.step_id())
	_feed(m, 3.0, {"speed": 5.0, "power_map": 1, "map_count": 2})
	_check(m.step_id() == "power", "the power step waits for a map change")
	_feed(m, 0.1, {"power_map": 1, "map_count": 2, "confirm": true})
	_check(m.step_id() == "power", "...a button press without a change is not enough on a bike with two maps")
	_feed(m, 0.1, {"power_map": 3, "map_count": 2})
	_check(m.step_id() == "power" and is_equal_approx(m.progress(), 0.5), "FULL: half way")
	_feed(m, 0.1, {"power_map": 1, "map_count": 2})
	_check(m.step_id() == "wheelie", "back in STREET -> wheelie step (%s)" % m.step_id())
	var one := TutorialModel.new()
	one.start(TutorialModel.index_of("power"))
	_feed(one, 0.5, {"power_map": 3, "map_count": 1})
	_check(one.step_id() == "power", "a bike with one map waits for the button")
	one.update(1.0 / 60.0, {"power_map": 3, "map_count": 1, "confirm": true})
	_check(one.step_id() == "wheelie", "...and the button finishes the step there")
	var wheelie := {"speed": 4.0, "front_grounded": false, "rear_grounded": true, "pitch": 0.3}
	_feed(m, 0.6, wheelie)
	_feed(m, 0.5, {"speed": 4.0})
	_check(m.step_id() == "wheelie" and m.progress() > 0.55 and m.progress() < 0.65, "wheelie time adds up over attempts (%.2f)" % m.progress())
	_feed(m, 0.3, {"speed": 4.0, "front_grounded": false, "rear_grounded": true, "pitch": 0.02})
	_check(m.step_id() == "wheelie", "a wheel barely off the ground is not a wheelie")
	_feed(m, 0.45, wheelie)
	_check(m.step_id() == "jump", "one second in total -> jump step (%s)" % m.step_id())
	_feed(m, 0.15, {"front_grounded": false, "rear_grounded": false})
	_feed(m, 0.1, {})
	_feed(m, 0.15, {"front_grounded": false, "rear_grounded": false})
	_check(m.step_id() == "jump", "two short hops are not a jump")
	_feed(m, 0.3, {"front_grounded": false, "rear_grounded": false, "crashed": true})
	_check(m.step_id() == "jump", "flying off the bike is not a jump")
	_feed(m, 0.25, {"front_grounded": false, "rear_grounded": false})
	_check(m.step_id() == "grind", "0.22 s of air -> grind step (%s)" % m.step_id())
	_feed(m, 0.3, {"grinding": true})
	_feed(m, 0.3, {})
	_feed(m, 0.35, {"grinding": true})
	_check(m.step_id() == "garage", "grind time adds up -> garage step (%s)" % m.step_id())
	_feed(m, 0.5, {})
	_check(m.step_id() == "garage", "the garage step waits for the garage")
	_feed(m, 0.2, {"garage_open": true})
	_check(m.step_id() == "garage" and is_equal_approx(m.progress(), 0.5), "open: half way")
	_feed(m, 0.1, {"garage_open": false})
	_check(m.step_id() == "lan" and not m.finished, "closed again -> the last step")
	_feed(m, 5.0, {"speed": 9.0, "confirm": true})
	_check(m.step_id() == "lan" and not m.finished, "the last step ends only through its card")
	var done := [0]
	m.completed.connect(func() -> void: done[0] += 1)
	m.skip_step()
	m.skip_step()
	_check(m.finished and done[0] == 1, "skipping the last step finishes, once")
	# Skipping from the start.
	var s := TutorialModel.new()
	s.start()
	for i: int in TutorialModel.step_count() - 1:
		s.skip_step()
	_check(s.step_id() == "lan" and not s.finished, "eight skips reach the last step")
	s.start(TutorialModel.index_of("jump"))
	_check(s.step_id() == "jump" and is_zero_approx(s.progress()), "start(at) for a replay from a step")


func _test_content() -> void:
	for a: StringName in HelpContent.all_actions():
		_check(InputMap.has_action(a), "help: action %s exists" % a)
	var ids := PackedStringArray()
	for p: Dictionary in HelpContent.PAGES:
		ids.append(str(p.id))
	for want: String in ["basics", "power", "handling", "wheelie", "air", "grind", "camera"]:
		_check(ids.has(want), "help page '%s'" % want)
	var all_text := ""
	for p: Dictionary in HelpContent.PAGES:
		all_text += str(p.intro) + " ".join(PackedStringArray(p.notes))
		for row: Dictionary in p.rows:
			all_text += " " + str(row.text)
	for word: String in ["LIFT CONTROL", "STREET", "Foot Drag", "Superman", "pops you off", "ARCADE", "REALISTIC", "Helmet", "combo"]:
		_check(all_text.contains(word), "help text mentions '%s'" % word)
	# Hints: the pure choice.
	_check(RideHints.pick({}, {}) == "", "no state, no hint")
	_check(RideHints.pick({"held": {"wheelie": 0.6}}, {}) == "wheelie", "front wheel up -> wheelie hint")
	_check(RideHints.pick({"held": {"wheelie": 0.6}}, {"wheelie": 2}) == "", "...twice per session at most")
	_check(RideHints.pick({"held": {"air": 0.4, "wheelie": 0.9}}, {}) == "air", "air beats wheelie")
	_check(RideHints.pick({"crashed_now": true, "crash_reason": 3, "held": {"air": 1.0}}, {}) == "loop_out", "a loop-out explains itself first")
	_check(RideHints.pick({"crashed_now": true, "crash_reason": 1}, {}) == "crash", "other crashes show the reset keys")
	_check(RideHints.pick({"held": {"lift": 0.7}}, {}) == "lift", "lift control hint")
	_check(RideHints.pick({"rail_near": true, "speed": 6.0}, {}) == "rail" and RideHints.pick({"rail_near": true, "speed": 1.0}, {}) == "", "rail hint only when moving")
	_check(RideHints.pick({"grinding_now": true, "grinding": true, "rail_near": true, "speed": 6.0}, {}) == "grind", "grind hint when the pegs lock on")
	for id: String in RideHints.LIMITS:
		_check(HelpContent.HINTS.has(id), "hint '%s' has text" % id)
	_check(BikeHud.map_text({"power_map": 1, "lift_control": 0.62}) == "STREET  LIFT CONTROL 62%" and BikeHud.map_text({"power_map": 3}) == "FULL", "HUD map text with lift control")


# ------------------------------------------------------------------- ride ---

func _drive(steer: float, throttle: float, front := 0.0, rear := 0.0, body_y := 0.0, crouch := 0.0) -> void:
	_map.bike.set_input(steer, throttle, front, rear, 0.0, body_y, crouch)


## Runs `control` (called every physics tick with the seconds in the step)
## until the model leaves step `id`. False on timeout.
func _until_done(id: String, control: Callable) -> bool:
	var model: TutorialModel = _map.guide.model
	if model.step_id() != id:
		_check(false, "%s: expected step '%s', on '%s'" % [_mode_name, id, model.step_id()])
		return false
	var t := 0.0
	while model.step_id() == id and not model.finished:
		control.call(t)
		await physics_frame
		if _trace and Engine.get_physics_frames() % 30 == 0:
			var tr: Dictionary = _map.bike.get_telemetry()
			print("trace %s t=%.1f v=%.1f pitch=%.2f f=%s r=%s crashed=%s prog=%.2f pos=%s" % [id, t, float(tr.speed), float(tr.pitch_angle), tr.front_grounded, tr.rear_grounded, tr.crashed, model.progress(), _map.bike.global_position])
		t += 1.0 / Engine.physics_ticks_per_second
		if t > STEP_TIMEOUT_S:
			var tel: Dictionary = _map.bike.get_telemetry()
			_check(false, "%s: step '%s' not finished in %.0f s (progress %.2f, speed %.1f, pos %s, crashed %s)" % [
				_mode_name, id, STEP_TIMEOUT_S, model.progress(), float(tel.speed), _map.bike.global_position, tel.crashed])
			return false
	_check(true, "%s: step '%s' done after %.1f s" % [_mode_name, id, t])
	print("evt=step mode=%s id=%s t=%.2f" % [_mode_name, id, t])
	return true


func _ride(mode: int) -> void:
	_mode_name = HandlingMode.TITLES[mode]
	var gs := root.get_node(^"/root/GameSettings")
	gs.set_handling(mode)
	gs.set_value("tutorial_done", false)
	Shell.boot_handled = true
	_map = (load(Shell.TUTORIAL_SCENE) as PackedScene).instantiate()
	root.add_child(_map)
	current_scene = _map
	await _frames(20)
	for i: int in 30:
		await physics_frame
	var guide: Node = _map.guide
	_check(guide != null and _map.gameplay != null and _map.bike != null, "%s: the yard is up with a bike, gameplay and the guide" % _mode_name)
	if guide == null:
		return
	_check(_map.bike.get_meta(&"garage_bike_id", &"") == BikeData.STARTER_BIKE, "%s: on the starter bike (%s)" % [_mode_name, _map.bike.get_meta(&"garage_bike_id", &"")])
	_check(_map.gameplay.handling.mode == mode, "%s: handling mode applied" % _mode_name)
	_check(guide.model.step_id() == "throttle" and guide._title.text == "THROTTLE" and guide._count.text == "TUTORIAL  1 / 9", "%s: the panel shows step 1 ('%s', '%s')" % [_mode_name, guide._count.text, guide._title.text])
	_check(_map.gameplay.ride_controls.pause_menu.has_tutorial, "%s: the pause menu has the tutorial rows" % _mode_name)
	var hints: RideHints = _map.gameplay.get_meta(&"ride_hints")
	_check(hints != null and hints.suppressed, "%s: riding hints are quiet during the tutorial" % _mode_name)
	_check(GrindRailIndex.rail_count() >= 1, "%s: the tutorial rail is registered (%d)" % [_mode_name, GrindRailIndex.rail_count()])
	_map.rider_input.enabled = false
	await _shot("tutorial_%s_1_throttle" % _mode_name.to_lower())

	var ok := await _until_done("throttle", func(_t: float) -> void: _drive(0.0, 1.0))
	if ok:
		ok = await _until_done("brake", func(_t: float) -> void: _drive(0.0, 0.0, 0.7, 0.6))
	if ok:
		await _shot("tutorial_%s_3_lean" % _mode_name.to_lower())
		ok = await _until_done("lean", func(t: float) -> void:
			var speed := float(_map.bike.get_telemetry().speed)
			_drive(-0.45 if fmod(t, 8.0) < 4.0 else 0.45, 0.5 if speed < 5.0 else 0.0))
	if ok:
		await _shot("tutorial_%s_4_power" % _mode_name.to_lower())
		_drive(0.0, 0.0, 0.5, 0.5)
		for i: int in 30:
			await physics_frame
		var loaner: StringName = _map.tutorial_bike("loaner")
		_check(_map.bike.get_meta(&"garage_bike_id", &"") == loaner and loaner != BikeData.STARTER_BIKE and int(_map.gameplay.garage.catalog.bike(loaner).tier) >= 2,
				"%s: the power step lends a bigger bike (%s)" % [_mode_name, loaner])
		_check(int(_map.bike.power_map) == EBikeBody3D.POWER_MAP_STREET, "%s: ...in STREET (%d)" % [_mode_name, int(_map.bike.power_map)])
		_check(_map.gameplay.garage.get_active_bike_id() == BikeData.STARTER_BIKE and not _map.gameplay.garage.owns_bike(loaner), "%s: the loan changes nothing in the garage" % _mode_name)
		_map.rider_input.enabled = true              # the real power map keys
		for action: StringName in [&"power_map_up", &"power_map_down"]:
			for pressed: bool in [true, false]:
				var ev := InputEventAction.new()
				ev.action = action
				ev.pressed = pressed
				Input.parse_input_event(ev)
				await _frames(2)
				for i: int in 4:
					await physics_frame
			if action == &"power_map_up":
				_check(int(_map.bike.power_map) == EBikeBody3D.POWER_MAP_FULL and guide.model.step_id() == "power", "%s: power map up -> FULL, step still open (map %d, step %s)" % [_mode_name, int(_map.bike.power_map), guide.model.step_id()])
		_map.rider_input.enabled = false
		ok = guide.model.step_id() == "wheelie"
		_check(ok, "%s: FULL and back to STREET finishes the power step (%s, map %d, entry %d)" % [_mode_name, guide.model.step_id(), int(_map.bike.power_map), guide.model._entry_map])
	if ok:
		for i: int in 30:
			await physics_frame               # the station teleport
		_check(_map.bike.global_position.distance_to(_map.station("start").origin) < 3.0, "%s: wheelie step starts at the start pad (%s)" % [_mode_name, _map.bike.global_position])
		await _shot("tutorial_%s_5_wheelie" % _mode_name.to_lower())
		ok = await _until_done("wheelie", func(t: float) -> void:
			var tel: Dictionary = _map.bike.get_telemetry()
			if bool(tel.crashed):
				_map.reset_bike(_map.spawn_transform)
				return
			var pitch := float(tel.pitch_angle)
			# A beginner's wheelie: roll, lean back, throttle; ease off when it gets high.
			if fmod(t, 6.0) < 1.0:
				_drive(0.0, 0.0, 0.0, 0.4, -1.0)          # stopped, weight back
			else:
				_drive(0.0, 1.0 if pitch < 0.55 else 0.15, 0.0, 0.5 if pitch > 0.85 else 0.0, -1.0))
	if ok:
		_drive(0.0, 0.0)
		for i: int in 30:
			await physics_frame
		_check(_map.bike.global_position.distance_to(_map.station("jump").origin) < 3.0, "%s: jump step puts the bike in front of the kicker (%s)" % [_mode_name, _map.bike.global_position])
		_check(guide._beacon.visible and absf(guide._beacon.position.z - float(_map.KICKER_Z)) < 0.1, "%s: the beacon stands at the kicker" % _mode_name)
		await _shot("tutorial_%s_6_jump" % _mode_name.to_lower())
		ok = await _until_done("jump", func(_t: float) -> void:
			if bool(_map.bike.get_telemetry().crashed) or _map.bike.global_position.z < -80.0:
				_map.reset_bike(_map.spawn_transform)
				return
			var speed := float(_map.bike.get_telemetry().speed)
			_drive(clampf(-_map.bike.global_position.x * 0.4, -0.2, 0.2), 1.0 if speed < 8.0 else 0.2))
	if ok:
		_drive(0.0, 0.0)
		for i: int in 30:
			await physics_frame
		_check(_map.bike.global_position.distance_to(_map.station("grind").origin) < 3.0, "%s: grind step puts the bike on the deck (%s)" % [_mode_name, _map.bike.global_position])
		await _shot("tutorial_%s_7_grind" % _mode_name.to_lower())
		var grind: Node = _map.bike.get_node(^"GrindController")
		ok = await _until_done("grind", func(_t: float) -> void:
			var tel: Dictionary = _map.bike.get_telemetry()
			if bool(tel.crashed) or _map.bike.global_position.z < -60.0:
				_map.reset_bike(_map.spawn_transform)
				return
			var speed := float(tel.speed)
			if _trace and Engine.get_physics_frames() % 6 == 0 and _map.bike.global_position.z < -24.0 and _map.bike.global_position.z > -32.0:
				var peg: Vector3 = _map.bike.global_transform * grind.peg_local()
				print("grindtrace z=%.2f pegx=%.2f pegy=%.2f vy=%.2f v=%.1f f=%s r=%s" % [peg.z, peg.x - float(_map.LANE_GRIND_X), peg.y, _map.bike.linear_velocity.y, speed, tel.front_grounded, tel.rear_grounded])
			var off: float = _map.bike.global_position.x - float(_map.LANE_GRIND_X)
			_drive(0.0 if grind.is_grinding() else clampf(-off * 0.4, -0.2, 0.2), 0.6 if speed < 6.0 else 0.1))
		_check(int(grind.stats.locks) >= 1, "%s: the pegs locked onto the rail (%s)" % [_mode_name, grind.stats])
		await _shot("tutorial_%s_7b_grinding" % _mode_name.to_lower())
	if ok:
		_drive(0.0, 0.0, 0.6, 0.6)
		_check(guide.model.step_id() == "garage", "%s: garage step" % _mode_name)
		# G: the real action, through MapGameplay.
		var e := InputEventAction.new()
		e.action = &"open_garage"
		e.pressed = true
		Input.parse_input_event(e)
		await _frames(6)
		_check(_map.gameplay.garage_menu.is_open() and paused, "%s: the garage key opens the garage and pauses" % _mode_name)
		_check(not guide._panel.visible, "%s: the tutorial panel makes room for the garage" % _mode_name)
		await _shot("tutorial_%s_8_garage" % _mode_name.to_lower())
		_map.gameplay.garage_menu.close()
		for i: int in 10:
			await physics_frame
		await _frames(4)
		ok = guide.model.step_id() == "lan"
		_check(ok, "%s: closing the garage reaches the last step (%s)" % [_mode_name, guide.model.step_id()])
	if ok:
		_check(guide.end_card.is_open() and paused and not guide._panel.visible, "%s: the end card is open and the game paused" % _mode_name)
		var mouse := MouseCapture.instance()
		_check(mouse != null and mouse.menu_open(), "%s: the pointer is free on the end card" % _mode_name)
		await _shot("tutorial_%s_9_end" % _mode_name.to_lower())
		var e2 := InputEventJoypadButton.new()
		e2.button_index = JOY_BUTTON_DPAD_DOWN
		e2.pressed = true
		Input.parse_input_event(e2)
		await _frames(3)
		_check(guide.end_card.focused() == guide.end_card.buttons[1], "%s: D-pad moves on the end card" % _mode_name)
		var e3 := InputEventJoypadButton.new()
		e3.button_index = JOY_BUTTON_DPAD_DOWN
		e3.pressed = false
		Input.parse_input_event(e3)
		await _frames(2)
		var choice := [""]
		guide.finished.connect(func(c: String) -> void: choice[0] = c)
		guide.end_card.buttons[2].pressed.emit()          # Keep riding here
		await _frames(4)
		_check(choice[0] == "ride" and not paused and not guide.end_card.is_open(), "%s: 'Keep riding' closes the card and un-pauses ('%s')" % [_mode_name, choice[0]])
		_check(bool(gs.get_value("tutorial_done")), "%s: the tutorial is remembered as done" % _mode_name)
		_check(_map.bike.get_meta(&"garage_bike_id", &"") == _map.gameplay.garage.get_active_bike_id(), "%s: 'Keep riding' puts the rider back on their own bike (%s)" % [_mode_name, _map.bike.get_meta(&"garage_bike_id", &"")])
		_check(not hints.suppressed and not _map.gameplay.ride_controls.pause_menu.has_tutorial, "%s: hints back on, tutorial rows gone" % _mode_name)
	# Skipping: a fresh guide state on the same yard.
	paused = false
	_map.queue_free()
	await _frames(4)
	_map = null

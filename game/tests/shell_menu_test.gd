extends SceneTree
## The game shell end to end, driven with synthetic key / action / controller
## events: main menu navigation, map select (listing, lighting choice,
## not-installed maps), settings (options, tabs), save slots (pick, empty),
## the first-run flow, Continue, the loading screen into a map and back to the
## menu, the pause menu's new rows and the venue scene's remappable keys.
##
##   godot --headless --path game -s res://tests/shell_menu_test.gd
##
## With a display, `-- --shots=/abs/dir` saves a PNG of every screen and
## `--ride=tokyo` adds the in-ride shots (minimap, big map, pause menu) on
## those maps, comma separated (tests/shell_shots.sh runs both). Uses scratch save folders.

const BASE := "user://shell_menu_test"

var _failures: PackedStringArray = []
var _checks := 0
var _save: Node
var _gs: Node
var _shots_dir := ""
var _ride_map := ""
var _menu: MainMenu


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


func _send(event: InputEvent) -> void:
	Input.parse_input_event(event)
	await _frames(2)


func _action(action: StringName) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventAction.new()
		e.action = action
		e.pressed = pressed
		await _send(e)


func _joy(button: JoyButton) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventJoypadButton.new()
		e.button_index = button
		e.pressed = pressed
		await _send(e)


func _key(key: Key) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventKey.new()
		e.keycode = key
		e.physical_keycode = key
		e.pressed = pressed
		await _send(e)


func _stick(x: float) -> void:
	var e := InputEventJoypadMotion.new()
	e.axis = JOY_AXIS_LEFT_X
	e.axis_value = x
	await _send(e)


func _shot(shot_name: String) -> void:
	if _shots_dir.is_empty() or DisplayServer.get_name() == "headless":
		return
	await _frames(8)
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	var err := image.save_png(_shots_dir.path_join(shot_name + ".png"))
	print("evt=shot file=%s size=%dx%d err=%d" % [shot_name, image.get_width(), image.get_height(), err])


func _wait_for(cond: Callable, seconds: float, what: String) -> bool:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < seconds * 1000.0:
		if cond.call():
			return true
		await process_frame
	_check(false, "timed out: " + what)
	return false


func _wipe(dir: String) -> void:
	var d := DirAccess.open(dir)
	if d == null:
		return
	for f: String in d.get_files():
		d.remove(f)
	for sub: String in d.get_directories():
		_wipe(dir.path_join(sub))
		d.remove(sub)


func _find(type_name: String) -> Node:
	for n: Node in root.find_children("*", "", true, false):
		var s: Script = n.get_script()
		while s != null:
			if s.get_global_name() == type_name:
				return n
			s = s.get_base_script()
	return null


func _open_menu() -> void:
	Shell.boot_handled = true
	_menu = (load(Shell.MAIN_MENU_SCENE) as PackedScene).instantiate() as MainMenu
	_menu.auto_first_run = false
	root.add_child(_menu)
	current_scene = _menu
	await _frames(4)


func _run() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--shots="):
			_shots_dir = arg.trim_prefix("--shots=")
			DirAccess.make_dir_recursive_absolute(_shots_dir)
		elif arg.begins_with("--ride="):
			_ride_map = arg.trim_prefix("--ride=")
	_save = root.get_node(^"/root/SaveGame")
	_gs = root.get_node(^"/root/GameSettings")
	_wipe(BASE)
	_save.use_slots(BASE.path_join("saves"), "")
	_gs.apply_all()
	# A map that is registered but not on disk.
	var ghost := MapDef.new()
	ghost.id = &"ghost_valley"
	ghost.title = "Ghost Valley"
	ghost.description = "Registered for the test; its files do not exist."
	ghost.scene_path = "res://maps/tokyo/tokyo_map.tscn"
	ghost.required_files = ["res://assets/does_not_exist/ghost.bin", "res://assets/does_not_exist/ghost2.bin"]
	ghost.fallback_note = "Ghost Valley data is not installed."
	MapRegistry.register(ghost)

	_test_boot_logic()
	await _open_menu()
	await _test_home()
	await _test_first_run()
	await _test_map_select()
	await _test_settings()
	await _test_slots()
	await _test_events()
	await _test_help()
	await _test_garage_and_browser()
	await _test_pause_rows()
	await _test_loading_shot()
	await _test_continue_and_launch()
	await _test_event_launch()
	await _test_venue_keys()
	for map_id: String in _ride_map.split(",", false):
		await _ride_shots(map_id)
	_wipe(BASE)
	if _failures.is_empty():
		print("SHELL MENU TEST: PASS (%d checks)" % _checks)
	else:
		for line: String in _failures:
			print("FAIL: " + line)
		print("SHELL MENU TEST: FAIL (%d of %d)" % [_failures.size(), _checks])
	quit(0 if _failures.is_empty() else 1)


func _test_boot_logic() -> void:
	_check(ProjectSettings.get_setting("application/run/main_scene") == Shell.MAIN_MENU_SCENE, "the main menu is the project's main scene")
	_check(Shell.boot_target(PackedStringArray(), false) == "menu", "no arguments -> main menu")
	_check(Shell.boot_target(PackedStringArray(["--menu"]), false) == "menu", "--menu -> main menu")
	_check(Shell.boot_target(PackedStringArray(["--map=tokyo"]), false) == "map", "--map= on the main scene -> straight into the map")
	_check(Shell.boot_target(PackedStringArray(["--map=tokyo", "--menu"]), false) == "menu", "--menu wins over --map=")
	_check(Shell.boot_target(PackedStringArray(["--map=tokyo"]), true) == "map", "launcher scene + --map= -> the map (as before)")
	_check(Shell.boot_target(PackedStringArray(), true) == "map", "launcher scene alone -> its default map (as before)")
	_check(Shell.boot_target(PackedStringArray(["--menu"]), true) == "menu", "launcher scene + --menu -> main menu")
	_check(Shell.boot_target(PackedStringArray(["--quality=high", "--no-sim"]), false) == "menu", "other flags do not skip the menu")
	_check(Shell.cli_map(PackedStringArray(["--env=night", "--map=oran_park"])) == "oran_park", "cli_map")
	_check(not Shell.launch_map(self, &"ghost_valley"), "a map that is not installed is not launched")
	_check(_find("LoadingScreen") == null, "...and no loading screen appears for it")


func _test_home() -> void:
	var home := _menu.home
	_check(home.is_open(), "home screen is open")
	_check(_menu.bike != null and _menu.camera != null and _menu.camera.current, "turntable: bike and camera")
	_check(home.buttons.size() == 9, "nine rows (%d)" % home.buttons.size())
	_check(home.buttons.has("events") and home.buttons.has("help"), "Events and Help rows")
	var version_shown := false
	for l: Node in home.find_children("*", "Label", true, false):
		if (l as Label).text == BuildInfo.version_string():
			version_shown = true
	_check(version_shown and not BuildInfo.version_string().is_empty(), "the menu shows BuildInfo.version_string() ('%s')" % BuildInfo.version_string())
	var moves := int(ShellTheme.sound_counts.get(&"move", 0))
	_check((home.buttons["continue"] as Button).disabled, "Continue is greyed without a save")
	_check(home.focused_id() == "play", "focus starts on Play without a save (%s)" % home.focused_id())
	var mouse := MouseCapture.instance()
	_check(mouse != null and mouse.menu_open() and mouse.evaluate() == MouseCapture.VISIBLE, "the pointer is free in the menu")
	await _action(&"ui_down")
	_check(home.focused_id() == "events", "ui_down -> Events (%s)" % home.focused_id())
	_check(int(ShellTheme.sound_counts.get(&"move", 0)) == moves + 1, "moving the focus asks for the 'move' sound once (%d -> %d)" % [moves, int(ShellTheme.sound_counts.get(&"move", 0))])
	await _joy(JOY_BUTTON_DPAD_DOWN)
	_check(home.focused_id() == "multiplayer", "D-pad down -> Multiplayer (%s)" % home.focused_id())
	await _key(KEY_DOWN)
	_check(home.focused_id() == "garage", "arrow down -> Garage (%s)" % home.focused_id())
	await _action(&"ui_up")
	await _action(&"ui_up")
	await _action(&"ui_up")
	_check(home.focused_id() == "play", "back up to Play (%s)" % home.focused_id())
	await _action(&"ui_up")
	_check(home.focused_id() == "quit", "up from the first live row wraps to Quit, skipping the greyed Continue (%s)" % home.focused_id())
	await _action(&"ui_down")
	_check(home.focused_id() == "play", "and wraps back (%s)" % home.focused_id())
	var denies := int(ShellTheme.sound_counts.get(&"deny", 0))
	await _joy(JOY_BUTTON_B)
	_check(home.is_open() and home.focused_id() == "play", "B does nothing on the home screen")
	_check(int(ShellTheme.sound_counts.get(&"deny", 0)) == denies + 1, "...but the 'deny' sound")
	await _shot("01_main_menu")


func _test_first_run() -> void:
	_check(not bool(_gs.get_value("first_run_done")), "first run not done yet")
	_menu._open_first_run()
	await _frames(3)
	var fr := _menu.first_run
	_check(fr.is_open() and fr.page == 0 and _menu.home.covered, "first run opens on the handling page")
	_check(fr.focused() == fr._mode_buttons[HandlingMode.REALISTIC], "the saved handling (Realistic) has the focus")
	await _shot("02_first_run_handling")
	await _joy(JOY_BUTTON_B)
	_check(fr.is_open() and fr.page == 0, "B cannot skip the handling choice")
	await _joy(JOY_BUTTON_DPAD_DOWN)
	_check(fr.focused() == fr._mode_buttons[HandlingMode.ARCADE], "D-pad down -> Arcade")
	await _joy(JOY_BUTTON_A)
	_check(fr.page == 1 and _gs.handling() == HandlingMode.ARCADE, "A chooses Arcade and shows the primer (page %d, mode %d)" % [fr.page, _gs.handling()])
	_check(str(_save.get_section("settings").get("handling", "")) == "arcade", "the choice is stored in the save slot")
	_check(fr.focused() == fr._start, "'Ride the tutorial' has the focus on the primer")
	await _shot("03_first_run_controls_kbm")
	var mgr := root.get_node(^"/root/InputDeviceManager")
	mgr.set_device(mgr.PAD_LETTERS)
	await _shot("04_first_run_controls_pad")
	mgr.set_device(mgr.KBM)
	await _key(KEY_ESCAPE)
	_check(fr.page == 0 and fr.focused() == fr._mode_buttons[HandlingMode.ARCADE], "Esc on the primer goes back to the handling page")
	await _key(KEY_ENTER)
	_check(fr.page == 1, "Enter confirms again")
	# The tutorial button: the flow ends and asks for the tutorial (not launched in this test).
	var asked := [0]
	fr.tutorial_requested.disconnect(_menu.start_tutorial)
	fr.tutorial_requested.connect(func() -> void: asked[0] += 1)
	await _key(KEY_ENTER)
	await _frames(2)
	_check(not fr.is_open() and bool(_gs.get_value("first_run_done")) and asked[0] == 1, "'Ride the tutorial' closes the flow, remembers it and asks for the tutorial (%d)" % asked[0])
	_gs.set_value("first_run_done", false)
	_menu._open_first_run()
	await _frames(3)
	await _key(KEY_ENTER)                       # handling page
	await _action(&"ui_down")
	_check(fr.focused() == fr._skip, "down -> Skip to the menu")
	await _key(KEY_ENTER)
	await _frames(2)
	_check(not fr.is_open() and bool(_gs.get_value("first_run_done")) and asked[0] == 1, "Skip closes the flow without the tutorial")
	_check(not bool(_gs.get_value("tutorial_done")), "...and the tutorial is not marked done")
	_check(not _menu.home.covered and _menu.home.focused_id() == "play", "home is back with its focus (%s)" % _menu.home.focused_id())


func _test_map_select() -> void:
	# Model first: the listing.
	var rows := MapSelectModel.rows(_save)
	var ids := PackedStringArray()
	for r: Dictionary in rows:
		ids.append(str(r.id))
	_check(ids.size() == MapRegistry.playable_ids().size(), "every playable map is listed (%d of %d)" % [ids.size(), MapRegistry.playable_ids().size()])
	_check(ids[0] == "tokyo" and ids.has("oran_park") and ids.has("testbed") and ids.has("pump_track") and ids.has("ghost_valley"), "order starts with Tokyo, all kinds present (%s)" % [ids])
	_check(ids.find("ghost_valley") == ids.size() - 1, "unknown maps come last")
	for r: Dictionary in rows:
		var def := MapRegistry.get_map(StringName(str(r.id)))
		_check(str(r.title) == def.title and str(r.description) == def.description, "%s: title and description" % r.id)
		_check(bool(r.installed) == def.is_installed(), "%s: installed flag matches MapDef" % r.id)
		_check(bool(r.installed) or (int(r.missing) > 0 and not str(r.note).is_empty()), "%s: a missing map says what is missing" % r.id)
		if str(r.id) != "ghost_valley":
			_check(not str(r.size).is_empty(), "%s: has a size" % r.id)
	var by_id := {}
	for r: Dictionary in rows:
		by_id[str(r.id)] = r
	_check((by_id["tokyo"].envs as PackedStringArray).size() == 3 and (by_id["oran_park"].envs as PackedStringArray).size() == 3 and (by_id["pump_track"].envs as PackedStringArray).size() == 3,
			"Tokyo, Oran Park and the venues offer day / dusk / night")
	_check((by_id["testbed"].envs as PackedStringArray).is_empty(), "the testbed has no lighting choice")
	_check(not bool(by_id["ghost_valley"].installed) and int(by_id["ghost_valley"].missing) == 2, "ghost map: not installed, 2 files missing")
	_check(bool(by_id["testbed"].installed), "the testbed is always installed")
	# Best scores come from the active slot.
	_check(int(by_id["tokyo"].best_combo) == 0 and MapSelectModel.scores_text(by_id["tokyo"]).begins_with("No scores"), "no scores on a new slot")
	_save.get_section("scores")["tokyo"] = 18400
	_save.get_section("times")["pump_track/main/t2"] = {"best_lap": 31.25, "laps": 4}
	_save.get_section("times")["pump_track/main/t2/arcade"] = {"best_lap": 29.5, "laps": 2}
	_save.get_section("times")["pump_track/transfer/t1"] = {"best_lap": 0.0}
	_check(MapSelectModel.best_combo(_save, "tokyo") == 18400, "best combo read from the slot")
	var laps := MapSelectModel.best_laps(_save, "pump_track")
	_check(laps.size() == 2 and is_equal_approx(float(laps[0].time), 29.5) and str(laps[0].mode) == "arcade" and str(laps[1].mode) == "realistic" and int(laps[1].tier) == 2,
			"best laps: fastest first, per mode, unset records skipped (%s)" % [laps])
	_check(MapSelectModel.lap_text(91.5) == "1:31.500" and MapSelectModel.lap_text(29.5) == "0:29.500", "lap time text")

	# The screen.
	var home := _menu.home
	await _key(KEY_ENTER)                      # Play
	var ms := _menu.map_select
	_check(ms.is_open() and home.covered, "Enter on Play opens the map select")
	_check(ms.rows.size() == rows.size() and ms._buttons.size() == rows.size(), "one row per map (%d)" % ms._buttons.size())
	_check(ms.focused_id() == "tokyo", "focus starts on the first map (%s)" % ms.focused_id())
	_check(ms._title.text == "Tokyo" and ms._scores.text.contains("18400"), "detail panel: title and best combo ('%s')" % ms._scores.text)
	_check(ms.chosen_env("tokyo") == "day", "Tokyo starts in its default lighting")
	await _shot("05_map_select")
	await _joy(JOY_BUTTON_DPAD_RIGHT)
	_check(ms.chosen_env("tokyo") == "dusk" and ms._env.value_text() == "Dusk", "D-pad right -> Dusk (%s)" % ms.chosen_env("tokyo"))
	await _action(&"ui_right")
	_check(ms.chosen_env("tokyo") == "night", "right again -> Night")
	await _stick(0.9)
	_check(ms.chosen_env("tokyo") == "day", "stick right wraps to Day")
	await _stick(0.95)
	_check(ms.chosen_env("tokyo") == "day", "a held stick does not repeat")
	await _stick(0.0)
	await _stick(-0.9)
	await _stick(0.0)
	_check(ms.chosen_env("tokyo") == "night", "stick left -> Night")
	await _action(&"ui_down")
	_check(ms.focused_id() == "oran_park" and ms._title.text.begins_with("Oran Park"), "down -> Oran Park, detail follows (%s)" % ms._title.text)
	_check(ms._size.text.contains("16 x 16 km"), "size shown (%s)" % ms._size.text)
	_check(ms.chosen_env("oran_park") == "day" and ms.chosen_env("tokyo") == "night", "the lighting choice is per map")
	var pump := ms.row_index("pump_track")
	ms._buttons[pump].grab_focus()
	await _frames(2)
	_check(ms._scores.text.contains("0:29.500") and ms._scores.text.contains("0:31.250"), "venue best laps in the detail ('%s')" % ms._scores.text)
	ms._buttons[ms.row_index("testbed")].grab_focus()
	await _frames(2)
	_check(ms._env.disabled and ms.chosen_env("testbed") == "", "no lighting choice on the testbed")
	await _action(&"ui_right")
	_check(ms.chosen_env("testbed") == "", "left / right does nothing there")
	ms._buttons[ms.row_index("ghost_valley")].grab_focus()
	await _frames(2)
	_check(ms._state.text.begins_with("Not installed") and ms._note.text.contains("not installed"), "not-installed state and note ('%s')" % ms._state.text)
	await _shot("06_map_select_not_installed")
	var launched := [0]
	var on_chosen := func(_id: String, _env: String) -> void: launched[0] += 1
	ms.map_chosen.connect(on_chosen)
	await _joy(JOY_BUTTON_A)
	_check(launched[0] == 0 and ms.is_open() and ms._message.text.contains("not installed"), "A on a missing map explains instead of launching")
	ms.map_chosen.disconnect(on_chosen)
	await _joy(JOY_BUTTON_B)
	_check(not ms.is_open() and not home.covered and home.focused_id() == "play", "B goes back to the home screen, focus on Play (%s)" % home.focused_id())
	_save.get_section("scores").erase("tokyo")
	_save.get_section("times").clear()


func _test_settings() -> void:
	var home := _menu.home
	(home.buttons["settings"] as Button).grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	var st := _menu.settings
	_check(st.is_open() and st.tab == 0, "A on Settings opens the Graphics tab")
	_check(st.focused() == st.options["quality"], "focus on the quality preset")
	_check((st.options["quality"] as ShellOption).value_text() == "Mini PC", "quality shows Mini PC")
	_check((st.options["quality"] as ShellOption).choices == PackedStringArray(["Low", "Mini PC", "Balanced", "High"]), "four presets, ordered by quality (%s)" % [(st.options["quality"] as ShellOption).choices])
	await _shot("07_settings_graphics")
	await _joy(JOY_BUTTON_DPAD_RIGHT)
	_check(_gs.get_value("quality") == "balanced" and (st.options["quality"] as ShellOption).value_text() == "Balanced", "D-pad right -> Balanced (%s)" % _gs.get_value("quality"))
	_check(is_equal_approx(root.get_viewport().scaling_3d_scale, 0.9), "...applied at once (scale %.2f)" % root.get_viewport().scaling_3d_scale)
	await _joy(JOY_BUTTON_A)
	_check(_gs.get_value("quality") == "high", "A steps forward -> High")
	await _action(&"ui_left")
	await _action(&"ui_left")
	_check(_gs.get_value("quality") == "minipc", "left twice -> Mini PC")
	await _action(&"ui_left")
	var quality := root.get_node(^"/root/Quality")
	_check(_gs.get_value("quality") == "low" and int(quality.current) == 3 and is_equal_approx(root.get_viewport().scaling_3d_scale, 0.6),
			"left again -> Low = Quality.MINI_PC_LOW, 60 %% (%s, preset %d)" % [_gs.get_value("quality"), int(quality.current)])
	await _action(&"ui_right")
	_check(_gs.get_value("quality") == "minipc" and int(quality.current) == 0, "right -> Mini PC again (preset %d)" % int(quality.current))
	await _action(&"ui_down")
	_check(st.focused() == st.options["render_scale"] and (st.options["render_scale"] as ShellOption).value_text().begins_with("Preset"), "resolution scale row, on Preset")
	await _action(&"ui_right")
	await _action(&"ui_right")
	_check(int(_gs.get_value("render_scale")) == 55 and is_equal_approx(root.get_viewport().scaling_3d_scale, 0.55), "two steps right -> 55 %% (%s)" % _gs.get_value("render_scale"))
	await _action(&"ui_left")
	await _action(&"ui_left")
	await _action(&"ui_left")
	_check(int(_gs.get_value("render_scale")) == 0, "left past 50 %% -> Preset, and it stops there (%s)" % _gs.get_value("render_scale"))
	await _action(&"ui_down")
	await _action(&"ui_right")
	_check(_gs.get_value("upscaler") == "fsr", "upscaler -> FSR")
	await _action(&"ui_left")
	await _action(&"ui_down")
	await _key(KEY_ENTER)
	_check(not bool(_gs.get_value("vsync")), "Enter toggles V-Sync off")
	await _key(KEY_ENTER)
	_check(bool(_gs.get_value("vsync")), "and on again")
	await _action(&"ui_down")
	_check(st.focused() == st.options["frame_cap"] and (st.options["frame_cap"] as ShellOption).value_text() == "Off", "frame rate cap row, Off")
	await _action(&"ui_right")
	await _action(&"ui_right")
	await _action(&"ui_right")
	_check(int(_gs.get_value("frame_cap")) == 60 and (st.options["frame_cap"] as ShellOption).value_text() == "60 fps", "three steps -> 60 fps (%s)" % _gs.get_value("frame_cap"))
	if DisplayServer.get_name() != "headless":
		_check(Engine.max_fps == 60, "...applied to the engine (%d)" % Engine.max_fps)
	_gs.set_value("frame_cap", 0)
	await _action(&"ui_down")
	_check(st.focused() == st.options["fullscreen"], "fullscreen row")
	# Tabs: RB / LB and Q / E.
	await _joy(JOY_BUTTON_RIGHT_SHOULDER)
	_check(st.tab == 1 and st.focused() == st.options["master_volume"], "RB -> Audio, focus on master volume")
	await _action(&"ui_left")
	_check(int(_gs.get_value("master_volume")) == 95, "left -> 95 %% (%s)" % _gs.get_value("master_volume"))
	await _action(&"ui_right")
	await _action(&"ui_right")
	_check(int(_gs.get_value("master_volume")) == 100, "the slider stops at 100 %")
	for key: String in ["master_volume", "sfx_volume", "ambience_volume", "music_volume"]:
		_check(st.options.has(key), "audio page has %s" % key)
	await _action(&"ui_down")
	await _action(&"ui_down")
	_check(st.focused() == st.options["ambience_volume"], "third row: ambience")
	await _action(&"ui_left")
	await _action(&"ui_left")
	var amb := AudioServer.get_bus_index(&"Ambience")
	_check(int(_gs.get_value("ambience_volume")) == 90 and amb >= 0 and absf(AudioServer.get_bus_volume_db(amb) - linear_to_db(0.9)) < 0.01,
			"ambience 90 %% reaches the Ambience bus (%s)" % _gs.get_value("ambience_volume"))
	_gs.set_value("ambience_volume", 100)
	await _shot("08_settings_audio")
	await _key(KEY_E)
	_check(st.tab == 2 and st.focused() == st.options["handling"], "E -> Gameplay")
	_check((st.options["handling"] as ShellOption).value_text() == "Arcade", "handling shows the slot's Arcade")
	await _action(&"ui_right")
	_check(_gs.handling() == HandlingMode.REALISTIC, "right -> Realistic")
	await _action(&"ui_down")
	await _action(&"ui_right")
	_check(_gs.rail_highlight() == "on", "rail highlight -> On (%s)" % _gs.rail_highlight())
	await _shot("09_settings_gameplay")
	await _action(&"ui_down")
	_check(st.focused() == st.options["vibration"], "down -> Controller vibration")
	await _action(&"ui_left")
	_check(int(_gs.get_value("vibration")) == 50, "left -> vibration 50 %% (%s)" % _gs.get_value("vibration"))
	_gs.set_value("vibration", 60)
	await _action(&"ui_down")
	_check(st.focused() == st.options["road_vibration"] and int(_gs.get_value("road_vibration")) == 0, "down -> Road feel vibration, off by default")
	await _action(&"ui_down")
	_check(st.focused() == st._controls, "down -> Controls and key bindings")
	await _joy(JOY_BUTTON_A)
	await _frames(2)
	_check(st._controls_menu != null and st._controls_menu.is_open() and st.covered, "A opens the existing controls screen")
	await _shot("10_settings_controls")
	st._controls_menu.close()
	await _frames(3)
	_check(not st.covered and st.is_open() and st.focused() == st._controls, "closing it returns to Settings with the focus kept")
	await _joy(JOY_BUTTON_RIGHT_SHOULDER)
	_check(st.tab == 3, "RB -> HUD")
	await _joy(JOY_BUTTON_A)
	_check(not bool(_gs.get_value("hud_speedo")), "A toggles the speed readout off")
	await _joy(JOY_BUTTON_A)
	for key: String in ["hud_speedo", "hud_stunts", "hud_scoreboard", "hud_minimap", "hud_prompts", "hud_hints", "hud_name_tags", "hud_telemetry"]:
		_check(st.options.has(key), "HUD page has %s" % key)
	(st.options["hud_name_tags"] as ShellOption).grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	_check(not bool(_gs.get_value("hud_name_tags")), "A toggles rider name tags off")
	await _joy(JOY_BUTTON_A)
	_check(bool(_gs.get_value("hud_name_tags")), "and on again")
	await _shot("11_settings_hud")
	await _joy(JOY_BUTTON_RIGHT_SHOULDER)
	_check(st.tab == 0, "RB wraps to Graphics")
	await _key(KEY_Q)
	_check(st.tab == 3, "Q -> previous tab (wraps)")
	await _action(&"ui_up")
	_check(st.focused() == st._back, "up from the first row wraps to Back")
	await _key(KEY_ESCAPE)
	_check(not st.is_open() and _menu.home.focused_id() == "settings", "Esc closes Settings, home focus on Settings (%s)" % _menu.home.focused_id())
	_gs.set_rail_highlight("auto")


func _test_slots() -> void:
	var home := _menu.home
	_save.get_section("wallet")["cash"] = 7300
	_save.set_last_map("testbed")
	_save.add_play_time(4000.0)
	_save.save_file()
	(home.buttons["slots"] as Button).grab_focus()
	await _frames(2)
	await _key(KEY_ENTER)
	var sp := _menu.slot_picker
	_check(sp.is_open() and sp.focused_slot() == 1, "slot picker opens on the active slot (%d)" % sp.focused_slot())
	var text := (sp._card_labels[0].body as Label).text
	_check(text.contains("$7,300") and text.contains("1 h 06 min") and text.contains("Rider level 1") and text.contains("1 bike") and text.contains("Last: Physics testbed"),
			"slot 1 card: level, cash, bikes, time, last map ('%s')" % text.replace("\n", " | "))
	_check((sp._card_labels[1].body as Label).text.begins_with("Empty"), "slot 2 card says Empty")
	await _shot("12_slot_picker")
	await _joy(JOY_BUTTON_DPAD_RIGHT)
	_check(sp.focused_slot() == 2, "D-pad right -> slot 2")
	await _action(&"ui_right")
	_check(sp.focused_slot() == 3, "right -> slot 3")
	await _action(&"ui_right")
	_check(sp.focused_slot() == 1, "right wraps to slot 1")
	await _joy(JOY_BUTTON_X)
	_check(sp._confirm.is_open(), "X asks before emptying a slot")
	_check(sp._confirm.focused_id() == "keep", "the safe answer has the focus")
	await _shot("13_slot_delete_confirm")
	await _joy(JOY_BUTTON_A)
	await _frames(2)
	_check(str(_save.slot_summary(1).status) == "ok" and not sp._confirm.is_open(), "'Keep' keeps the slot")
	await _action(&"ui_right")
	await _joy(JOY_BUTTON_X)
	_check(not sp._confirm.is_open(), "an empty slot has nothing to empty")
	await _joy(JOY_BUTTON_A)
	await _frames(2)
	_check(_save.slot == 2 and not sp.is_open(), "A makes slot 2 the active slot and closes the picker")
	# The first-run choice (Arcade, above) is the player's default: a slot without a
	# choice of its own rides in it, whichever slot is picked after the first run.
	_check(str(_gs.get_value("default_handling")) == "arcade", "the first-run choice is kept as the default ('%s')" % str(_gs.get_value("default_handling")))
	_check(_gs.handling() == HandlingMode.ARCADE and HandlingMode.load_saved(_save) == HandlingMode.ARCADE,
			"slot 2 rides in the first-run choice (mode %d)" % _gs.handling())
	_check(str(_save.slot_summary(2).status) == "empty", "...without being written to disk for it (status '%s')" % str(_save.slot_summary(2).status))
	var unridden := SlotPicker.summary_text({"status": "ok", "level": 1, "cash": 500, "bikes": 1, "play_time_s": 0, "handling": "arcade"})
	_check(unridden.contains("Not ridden yet") and not unridden.contains("Ridden not"), "an unridden slot's card reads well ('%s')" % unridden.replace("\n", " | "))
	_check((home.buttons["slots"] as Button).text == "Save slot 2" and home._slot_label.text.contains("SLOT 2"), "home shows slot 2 ('%s')" % home._slot_label.text)
	_check(int(root.get_node(^"/root/Wallet").cash) == 500, "the wallet is the new rider's (%d)" % int(root.get_node(^"/root/Wallet").cash))
	# Empty slot 1 from slot 2.
	await _key(KEY_ENTER)
	_check(sp.is_open() and sp.focused_slot() == 2, "picker reopens on slot 2")
	await _action(&"ui_left")
	await _key(KEY_DELETE)
	_check(sp._confirm.is_open(), "Delete asks too")
	await _action(&"ui_down")
	await _key(KEY_ENTER)
	await _frames(3)
	_check(str(_save.slot_summary(1).status) == "empty", "slot 1 was emptied")
	_check(DirAccess.get_files_at(_save.backup_dir()).size() >= 1, "its file is in saves/backup")
	await _key(KEY_ESCAPE)
	_check(not sp.is_open() and home.focused_id() == "slots", "Esc back to home")


func _test_events() -> void:
	var home := _menu.home
	var ev := _menu.events
	# The real catalogue, whatever it holds (none: an empty page, not an error).
	var real := EventsAdapter.rows()
	for r: Dictionary in real:
		_check(not str(r.id).is_empty() and not str(r.title).is_empty() and r.has("map_title") and r.has("installed"), "event row %s is complete" % r.get("id"))
	(home.buttons["events"] as Button).grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	await _frames(2)
	_check(ev.is_open() and home.covered and ev.rows.size() == real.size(), "A on Events opens the page with the catalogue's rows (%d)" % ev.rows.size())
	if real.is_empty():
		_check(ev._empty.visible and ev.focused() == ev._back, "no events: the page says so and Back has the focus")
	await _shot("12a_events")
	await _joy(JOY_BUTTON_B)
	_check(not ev.is_open() and home.focused_id() == "events", "B goes back to the home screen (%s)" % home.focused_id())
	# No API at all: an empty list.
	EventsAdapter.source_override = func() -> Variant: return null
	_check(EventsAdapter.rows().is_empty(), "an absent API gives an empty list")
	# A known list: listing, details, blocked rows, launch.
	var fake := [
		{"id": &"t_tt", "title": "Harbour Sprint", "description": "A lap of the harbour roads.", "map_id": &"testbed", "type_title": "Time trial",
			"best": 44.21, "best_text": "0:44.210", "medal": 2, "runs": 3, "finishes": 2, "target_texts": PackedStringArray(["0:41.300", "0:47.000", "0:55.000"]),
			"cash": PackedInt32Array([600, 250, 100]), "xp": PackedInt32Array([900, 400, 150]), "locked": false, "min_level": 1},
		{"id": &"t_stunt", "title": "Yard Session", "description": "Sixty seconds of stunts.", "map_id": &"testbed", "type_title": "Stunt session",
			"best": 0.0, "best_text": "", "medal": 0, "runs": 0, "target_texts": PackedStringArray(["9000", "5000", "2000"]), "locked": true, "min_level": 7},
		{"id": &"g_run", "title": "Valley Run", "description": "", "map_id": &"ghost_valley", "type_title": "Delivery", "runs": 1},
		{"title": "no id: dropped"}, "not a row",
	]
	EventsAdapter.source_override = func() -> Variant: return fake
	var rows := EventsAdapter.rows()
	_check(rows.size() == 3 and str(rows[0].map_title) == "Physics testbed" and bool(rows[0].installed) and not bool(rows[2].installed), "adapter: bad rows dropped, map title and installed flag added (%d)" % rows.size())
	_check(EventsAdapter.best_text(rows[0]) == "Best 0:44.210 (Silver), 3 runs" and EventsAdapter.best_text(rows[1]) == "Not ridden yet" and EventsAdapter.best_text(rows[2]) == "No finish yet, 1 run",
			"best text ('%s', '%s', '%s')" % [EventsAdapter.best_text(rows[0]), EventsAdapter.best_text(rows[1]), EventsAdapter.best_text(rows[2])])
	_check(EventsAdapter.targets_text(rows[0]).contains("Gold 0:41.300") and EventsAdapter.rewards_text(rows[0]).contains("Gold $600 + 900 XP") and EventsAdapter.targets_text(rows[2]) == "", "targets and rewards text")
	_check(EventsAdapter.blocked_reason(rows[0]) == "" and EventsAdapter.blocked_reason(rows[1]).contains("level 7") and EventsAdapter.blocked_reason(rows[2]).contains("not installed"), "blocked reasons")
	await _key(KEY_ENTER)
	await _frames(2)
	_check(ev.is_open() and ev._buttons.size() == 3 and ev.focused_id() == "t_tt", "the page lists the three events, focus on the first (%s)" % ev.focused_id())
	_check(ev._title.text == "Harbour Sprint" and ev._best.text.contains("Silver") and ev._targets.text.contains("0:47.000") and ev._kind.text.contains("TIME TRIAL"), "detail panel of the focused event")
	_check((ev._buttons[0] as Button).text.contains("SILVER"), "the row shows the medal (%s)" % (ev._buttons[0] as Button).text)
	await _shot("12b_events_list")
	var chosen: Array[String] = []
	ev.event_chosen.disconnect(_menu._on_event_chosen)
	ev.event_chosen.connect(func(row: Dictionary) -> void: chosen.append(str(row.id)))
	await _joy(JOY_BUTTON_DPAD_DOWN)
	_check(ev.focused_id() == "t_stunt" and ev._state.text.contains("level 7") and ev._best.text == "Not ridden yet", "down -> the locked event explains itself")
	await _joy(JOY_BUTTON_A)
	_check(chosen.is_empty() and ev._message.text.contains("level 7"), "A on a locked event does not start it")
	await _joy(JOY_BUTTON_DPAD_DOWN)
	await _joy(JOY_BUTTON_A)
	_check(chosen.is_empty() and ev._message.text.contains("not installed"), "nor one on a map that is not installed")
	await _joy(JOY_BUTTON_DPAD_DOWN)
	_check(ev.focused() == ev._back, "down again -> Back")
	await _joy(JOY_BUTTON_DPAD_DOWN)
	await _joy(JOY_BUTTON_A)
	_check(chosen == ["t_tt"], "A on the first event starts it (%s)" % [chosen])
	_check(not EventsAdapter.launch(self, rows[1]) and EventsAdapter.pending_event == "", "launch() refuses a blocked event")
	await _key(KEY_ESCAPE)
	_check(not ev.is_open(), "Esc closes the page")
	ev.event_chosen.connect(_menu._on_event_chosen)
	EventsAdapter.source_override = Callable()


func _test_help() -> void:
	var home := _menu.home
	var help := _menu.help
	(home.buttons["help"] as Button).grab_focus()
	await _frames(2)
	await _key(KEY_ENTER)
	await _frames(2)
	_check(help.is_open() and home.covered and help.page == 0, "Enter on Help opens How to ride on its first page")
	_check(help._topics.size() == HelpContent.PAGES.size() and help._tutorial.visible, "one topic per page and the tutorial button")
	_check(help.page_text().contains("Throttle and front brake"), "the riding page is shown")
	await _shot("12c_help_riding")
	await _joy(JOY_BUTTON_DPAD_DOWN)
	_check(help.page == 1 and help.page_text().contains("LIFT CONTROL") and help.page_text().contains("STREET"), "down -> power maps and lift control")
	var mgr := root.get_node(^"/root/InputDeviceManager")
	mgr.set_device(mgr.KBM)
	await _frames(2)
	await _shot("12d_help_power")
	var keys: HelpScreen.Keys = null
	for n: Node in help._rows.find_children("*", "", true, false):
		if n is HelpScreen.Keys and keys == null:
			keys = n
	mgr.set_device(mgr.KBM)
	await _frames(2)
	var first := (keys.get_child(0) as InputGlyph).get_glyph()
	_check(str(first.kind) == "key" and str(first.text) == "Z", "keyboard glyph for power map down (%s)" % [first])
	mgr.set_device(mgr.PAD_SHAPES)
	await _frames(2)
	first = (keys.get_child(0) as InputGlyph).get_glyph()
	_check(str(first.kind) == "pad" and bool(first.shapes_pad), "the same row on a shapes pad (%s)" % [first])
	await _shot("12e_help_power_pad")
	mgr.set_device(mgr.KBM)
	# Rebinding shows at once.
	var old: String = mgr.bindings.get_binding(&"power_map_down", 0)
	mgr.bindings.set_binding(&"power_map_down", 0, "key:K")
	await _frames(2)
	first = (keys.get_child(0) as InputGlyph).get_glyph()
	_check(str(first.text) == "K", "a rebound key shows on the help page (%s)" % [first])
	mgr.bindings.set_binding(&"power_map_down", 0, old)
	for id: String in ["handling", "wheelie", "air", "grind", "camera"]:
		help.open_page(id)
		await _frames(2)
		_check(str(HelpContent.PAGES[help.page].id) == id and help.focused() == help._topics[help.page], "open_page('%s')" % id)
		await _shot("12f_help_%s" % id)
	var asked := [0]
	help.tutorial_requested.disconnect(_menu.start_tutorial)
	help.tutorial_requested.connect(func() -> void: asked[0] += 1)
	help._tutorial.grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	_check(asked[0] == 1, "'Play the tutorial' asks for the tutorial")
	await _joy(JOY_BUTTON_B)
	_check(not help.is_open() and home.focused_id() == "help", "B closes Help (%s)" % home.focused_id())


func _test_garage_and_browser() -> void:
	var home := _menu.home
	(home.buttons["garage"] as Button).grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	await _frames(3)
	_check(_menu.garage_menu.is_open() and home.covered, "A on Garage opens the garage menu")
	await _shot("14_garage")
	_menu.garage_menu.close()
	await _frames(3)
	_check(not home.covered and home.focused_id() == "garage", "closing the garage returns to home (%s)" % home.focused_id())
	_check(_menu.bike != null and is_instance_valid(_menu.bike), "the turntable bike was rebuilt")
	(home.buttons["multiplayer"] as Button).grab_focus()
	await _frames(2)
	await _key(KEY_ENTER)
	await _frames(3)
	_check(_menu.browser != null and _menu.browser.visible and home.covered, "Enter on Multiplayer opens the LAN browser")
	await _shot("15_multiplayer")
	_check(Shell.join_map("", "") == Shell.join_map("nonsense", ""), "join_map falls back to an installed city map")
	var jm := Shell.join_map("", "")
	_check(jm.is_empty() or (MapSwitch.is_installed(StringName(jm)) and SimMapData.has_source(MapRegistry.get_map(StringName(jm)))), "join map can host a LAN client ('%s')" % jm)
	_menu.browser.closed.emit()
	await _frames(3)
	_check(not _menu.browser.visible and not home.covered and home.focused_id() == "multiplayer", "leaving the browser returns to home (%s)" % home.focused_id())


func _test_pause_rows() -> void:
	var pause := PauseMenu.new()
	root.add_child(pause)
	await _frames(1)
	pause.handling_text = "Handling: Arcade"
	_check(pause.row_texts() == PackedStringArray(["Resume", "Settings", "Controls", "How to ride", "Handling: Arcade", "Return to main menu", "Quit to desktop"]),
			"pause rows without garage / map (%s)" % [pause.row_texts()])
	pause.has_garage = true
	pause.has_map = true
	_check(pause.row_texts() == PackedStringArray(["Resume", "Map", "Garage", "Settings", "Controls", "How to ride", "Handling: Arcade", "Return to main menu", "Quit to desktop"]),
			"pause rows with garage and map (%s)" % [pause.row_texts()])
	pause.has_tutorial = true
	_check(pause.row_texts().slice(0, 3) == PackedStringArray(["Resume", "Skip this step", "End tutorial"]), "tutorial rows after Resume (%s)" % [pause.row_texts()])
	pause.has_tutorial = false
	var got: Array[String] = []
	pause.settings_requested.connect(func() -> void: got.append("settings"))
	pause.garage_requested.connect(func() -> void: got.append("garage"))
	pause.map_requested.connect(func() -> void: got.append("map"))
	pause.quit_to_menu.connect(func() -> void: got.append("menu"))
	pause.open()
	await _frames(2)
	for i: int in 3:
		await _joy(JOY_BUTTON_DPAD_DOWN)
		await _joy(JOY_BUTTON_A)
	_check(got == ["map", "garage", "settings"], "D-pad + A reach Map, Garage, Settings (%s)" % [got])
	pause.set_covered(true)
	pause.set_covered(false)
	await _frames(2)
	var focus := root.get_viewport().gui_get_focus_owner()
	_check(focus is Button and (focus as Button).text == "Settings", "after a sub-screen the focus returns to the row that opened it")
	pause.close()
	pause.queue_free()
	await _frames(2)


func _test_loading_shot() -> void:
	if _shots_dir.is_empty() or DisplayServer.get_name() == "headless":
		return
	var ls := LoadingScreen.new()
	root.add_child(ls)
	ls._build(MapRegistry.get_map(&"oran_park"), "dusk")
	ls._set_progress(0.62, "Streaming the world in...")
	await _shot("16_loading")
	ls.queue_free()
	await _frames(2)


func _test_continue_and_launch() -> void:
	var home := _menu.home
	# Slot 2 has no ride yet: Continue is offered only once a slot has one.
	_save.set_last_map("testbed")
	_save.save_file()
	_menu._update_continue()
	home._refresh()
	await _frames(2)
	var target := _menu.continue_target()
	_check(int(target.get("slot", 0)) == 2 and str(target.get("map", "")) == "testbed", "Continue targets the last map of the last played slot (%s)" % [target])
	_check(not (home.buttons["continue"] as Button).disabled and (home.buttons["continue"] as Button).text.contains("Physics testbed"),
			"Continue is live and names the map ('%s')" % (home.buttons["continue"] as Button).text)
	await _shot("17_main_menu_continue")
	(home.buttons["continue"] as Button).grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	var ls := _find("LoadingScreen") as LoadingScreen
	_check(ls != null and ls.map_id == "testbed", "A on Continue starts the loading screen for the testbed")
	await _wait_for(func() -> bool: return root.get_tree().get_first_node_in_group(&"map_session") != null, 60.0, "the map is loaded by the launcher")
	_check(current_scene != null and current_scene.scene_file_path == Shell.LAUNCHER_SCENE, "the launcher scene took over")
	_check(_find("MainMenu") == null or not is_instance_valid(_menu), "the menu scene is gone")
	await _wait_for(func() -> bool: return _find("LoadingScreen") == null, 20.0, "the loading screen removes itself")
	if ls != null and is_instance_valid(ls):
		_check(false, "loading screen still alive")
	_check(not paused, "the game is not paused after loading")
	# The testbed has RideControls: its pause menu leads back to the main menu.
	var controls := _find("RideControls") as RideControls
	_check(controls != null, "the testbed carries RideControls")
	if controls != null:
		await _action(&"pause")
		_check(controls.mode == RideControls.PAUSED and controls.pause_menu.is_open(), "pause opens the pause menu")
		_check(controls.pause_menu.row_texts().has("Settings") and controls.pause_menu.row_texts().has("Return to main menu"), "it has Settings and Return to main menu (%s)" % [controls.pause_menu.row_texts()])
		controls.pause_menu.settings_requested.emit()
		await _frames(3)
		_check(controls.settings_menu.is_open(), "Settings opens over the pause menu")
		await _shot("18_pause_settings")
		await _joy(JOY_BUTTON_B)
		await _frames(2)
		_check(not controls.settings_menu.is_open() and controls.pause_menu.is_open() and controls.mode == RideControls.PAUSED, "B closes Settings, still paused")
		controls.pause_menu.quit_to_menu.emit()
	await _wait_for(func() -> bool: return current_scene != null and current_scene is MainMenu and (current_scene as MainMenu).home != null and (current_scene as MainMenu).home.is_open(), 30.0, "Return to main menu shows the menu again")
	_check(not paused, "the tree is not left paused")
	_menu = current_scene as MainMenu
	await _frames(3)
	_check(_menu != null and _menu.home.focused_id() == "continue", "back in the menu, focus on Continue")
	_check(root.get_tree().get_first_node_in_group(&"map_session") == null, "the map is gone")


# Events page -> A on an event -> its map loads -> the map's director runs it.
func _test_event_launch() -> void:
	var id := ""
	for r: Dictionary in EventsAdapter.rows():
		if str(r.map_id) == "testbed" and EventsAdapter.blocked_reason(r).is_empty() and id.is_empty():
			id = str(r.id)
	if id.is_empty() or not ClassDB.class_exists(&"EBikeBody3D"):
		print("SKIP event launch: no startable testbed event in the catalogue")
		return
	_menu.events.open()
	await _frames(3)
	var button: Button = null
	for i: int in _menu.events.rows.size():
		if str(_menu.events.rows[i].id) == id:
			button = _menu.events._buttons[i]
	_check(button != null, "the events page lists %s" % id)
	if button == null:
		return
	button.grab_focus()
	await _frames(2)
	await _joy(JOY_BUTTON_A)
	_check(_find("LoadingScreen") != null, "A on an event starts the loading screen")
	await _wait_for(func() -> bool: return root.get_tree().get_first_node_in_group(&"event_director") != null, 60.0, "the event's map is up with an event director")
	var director := root.get_tree().get_first_node_in_group(&"event_director")
	if director != null:
		await _wait_for(func() -> bool: return bool(director.call(&"is_active")), 25.0, "the director is running an event")
		var def: Variant = director.get(&"active_def")
		_check(def != null and str(def.get(&"id")) == id, "...the one chosen in the menu (%s)" % [def.get(&"id") if def != null else null])
		_check(EventsAdapter.pending_event == "", "the pending event is used up")
		await _shot("19a_event_started")
	Shell.return_to_menu(root.get_tree())
	await _wait_for(func() -> bool: return current_scene != null and current_scene is MainMenu and (current_scene as MainMenu).home != null and (current_scene as MainMenu).home.is_open(), 30.0, "back in the menu after the event")
	_menu = current_scene as MainMenu
	await _frames(3)


func _test_venue_keys() -> void:
	_check(InputMap.has_action(&"venue_next_layout") and InputMap.has_action(&"venue_next_spawn") and InputMap.has_action(&"toggle_map"), "the new actions are registered")
	var bindings := InputHub.bindings()
	_check(bindings != null and bindings.get_binding(&"venue_next_layout", 0) == "key:L" and bindings.get_binding(&"venue_next_spawn", 0) == "key:O"
			and bindings.get_binding(&"toggle_map", 0) == "key:M", "defaults L / O / M")
	_check(bindings != null and bindings.all_conflicts().is_empty(), "no binding conflicts in the defaults (%s)" % [bindings.all_conflicts() if bindings != null else []])
	_check(Shell.launch_map(self, &"pump_track"), "launch the pump track venue from the menu")
	await _wait_for(func() -> bool: return _find("VenueScene") != null and _find("LoadingScreen") == null, 60.0, "venue loaded")
	var venue := _find("VenueScene") as VenueScene
	if venue == null:
		return
	await _frames(5)
	_check(venue.ride_controls != null and venue.ride_controls.pause_menu != null, "the venue scene carries RideControls")
	if venue.ride_controls == null:
		return
	var rc := venue.ride_controls
	_check(rc.pause_menu.has_garage, "venue pause menu offers the garage")
	var layout0 := venue.layout_id
	_check(venue.info.layouts.size() > 1, "the pump track has more than one layout")
	await _key(KEY_L)
	_check(venue.layout_id != layout0, "L (venue_next_layout) switches the layout (%s -> %s)" % [layout0, venue.layout_id])
	var layout1 := venue.layout_id
	var spawn0 := venue._spawn_index
	await _key(KEY_P)
	_check(rc.mode == RideControls.DRONE, "P is the drone camera on a venue now (mode %d)" % rc.mode)
	_check(venue._spawn_index == spawn0, "...and no longer moves the spawn point")
	await _key(KEY_L)
	_check(venue.layout_id == layout1, "venue keys are off while the drone camera is up")
	await _key(KEY_P)
	_check(rc.mode == RideControls.RIDE, "P again returns to the bike")
	if venue.info.spawn_points.size() > 1:
		await _key(KEY_O)
		_check(venue._spawn_index != spawn0, "O (venue_next_spawn) moves to the next start point")
	await _key(KEY_ESCAPE)
	_check(rc.mode == RideControls.PAUSED and rc.pause_menu.is_open() and paused, "Esc pauses the venue")
	await _shot("19_venue_pause")
	await _key(KEY_L)
	_check(venue.layout_id == layout1, "venue keys are off in the pause menu")
	rc.pause_menu.garage_requested.emit()
	await _frames(3)
	_check(venue.garage_menu.is_open() and rc.mode == RideControls.RIDE and paused, "pause menu -> Garage opens the venue's garage (game paused)")
	venue.garage_menu.close()
	await _frames(3)
	_check(not paused, "closing the garage resumes")
	Shell.return_to_menu(self)
	await _wait_for(func() -> bool: return current_scene is MainMenu, 30.0, "back to the menu from the venue")
	_menu = current_scene as MainMenu
	await _frames(3)


class FakeScorer extends Node:
	## What StuntHud reads, frozen in the middle of a long combo.
	signal stunt_scored(id: StringName, points: int, detail: Dictionary)
	signal combo_banked(cash: int, score: int, multiplier: float)
	signal combo_lost(score: int, reason: StringName)
	var detector: StuntDetector = null

	func get_state() -> Dictionary:
		return {"combo_active": true, "combo_score": 12480, "multiplier": 3.5, "active": [StuntTable.WHEELIE],
			"combo_time_left": 1.6, "combo_grace": 2.5, "freshness": 0.65, "pending_xp": 43680, "pending_cash": 1310, "mode_tag": "[SIM]"}


func _joy_hold(button: JoyButton, down: bool) -> void:
	var e := InputEventJoypadButton.new()
	e.button_index = button
	e.pressed = down
	await _send(e)


## Lowest alpha of the registered ride HUD parts (0 = hidden by HudZones.cover).
func _hud_alpha() -> float:
	var a := 1.0
	var n := 0
	for node: Node in get_nodes_in_group(HudZones.GROUP):
		if node is CanvasItem and node != null:
			n += 1
			a = minf(a, (node as CanvasItem).modulate.a) if n > 1 else (node as CanvasItem).modulate.a
	return a if n > 0 else -1.0


func _no_overlap(a: Rect2, b: Rect2, what: String) -> void:
	_check(not a.intersects(b), "%s overlap: %s and %s" % [what, a, b])


## The ride HUD's zones (HudZones) at their fullest: a long combo under a full
## scoreboard, the venue lap panel, the event prompt, then the garage and the
## pad controls on top of the ride. Checks the rectangles and takes the shots.
func _hud_zone_shots(gameplay: Node, session: MapSession, ride_controls: RideControls, ride_map: RideMap) -> void:
	var vp := root.get_visible_rect().size
	var stunt_hud: StuntHud = gameplay.get(&"stunt_hud")
	var scoreboard: ScoreboardHud = gameplay.get(&"scoreboard")
	_check(stunt_hud != null and stunt_hud.size.is_equal_approx(vp), "the stunt HUD fills the screen (%s of %s)" % [stunt_hud.size if stunt_hud != null else Vector2.ZERO, vp])
	if stunt_hud == null or scoreboard == null:
		return
	var mini := Rect2(vp.x - HudZones.MINIMAP_RIGHT - HudZones.MINIMAP_SIZE, vp.y - HudZones.MINIMAP_BOTTOM - HudZones.MINIMAP_SIZE, HudZones.MINIMAP_SIZE, HudZones.MINIMAP_SIZE)
	if ride_map != null:
		_check(ride_map._mini.get_global_rect().is_equal_approx(mini), "the minimap is where HudZones says (%s)" % ride_map._mini.get_global_rect())
	# A long combo: live trick, freshness, three feed lines, score, pot, timer.
	var real_scorer: Node = stunt_hud._scorer
	var fake := FakeScorer.new()
	root.add_child(fake)
	stunt_hud.set_scorer(fake)
	for line: String in ["WHEELIE  +1,240 XP  risk x1.25", "MANUAL  +860 XP  stale x0.65", "50-50 GRIND  +2,310 XP  bike x1.10"]:
		stunt_hud._push_feed(line)
	var title_before := RiderProgression.instance().active_title
	RiderProgression.instance().active_title = "Street Regular"
	stunt_hud._refresh_progression()
	await _frames(20)
	var board := func() -> Rect2: return Rect2(vp.x - ScoreboardHud.RIGHT - ScoreboardHud.WIDTH, ScoreboardHud.TOP, ScoreboardHud.WIDTH, scoreboard.panel_bottom() - ScoreboardHud.TOP)
	var block := stunt_hud.block_rect()
	_check(stunt_hud._panel.visible and stunt_hud._feed_label.text.count("\n") == 2 and stunt_hud._title_label.visible, "solo: the combo panel shows everything (feed '%s')" % stunt_hud._feed_label.text.replace("\n", " | "))
	_check(block.position.x > vp.x * 0.5 and block.end.x <= vp.x - 16.0, "the stunt block is at the right edge (%s)" % block)
	_no_overlap(block, board.call(), "stunt block / scoreboard (solo)")
	_no_overlap(block, mini, "stunt block / minimap (solo)")
	await _shot("24_ride_%s_hud_combo_solo" % _ride_map)
	# The same under a full online board (8 rows): the optional lines go, nothing overlaps.
	var rows: Array = []
	for i: int in 8:
		rows.append({"id": i + 1, "name": "Rider %d" % (i + 1), "mode": i % 2, "best": 9000 - i * 700})
	scoreboard.model.set_rows(rows, 3)
	scoreboard._refresh()
	await _frames(20)
	block = stunt_hud.block_rect()
	_check(scoreboard.panel_bottom() >= HudZones.SCOREBOARD_MAX_BOTTOM - 30.0 and scoreboard.panel_bottom() <= HudZones.SCOREBOARD_MAX_BOTTOM, "8 rows fill the scoreboard zone (bottom %d)" % scoreboard.panel_bottom())
	_no_overlap(block, board.call(), "stunt block / scoreboard (8 rows)")
	_no_overlap(block, mini, "stunt block / minimap (8 rows)")
	_check(stunt_hud._score_label.visible and stunt_hud._live_label.visible, "the score and the live trick stay when lines are dropped")
	await _shot("25_ride_%s_hud_combo_board8" % _ride_map)
	# Venue lap panel and the event prompt at a start line (maps with venues).
	if session.has_method(&"teleport_to") and bool(session.call(&"teleport_to", &"race")):
		await create_timer(1.5).timeout
		var venue_hud: Variant = session.get(&"venue_hud")
		_check(venue_hud is VenueHud, "the circuit's lap panel is up at its start line")
		var panel := VenueHud.panel_rect()
		_no_overlap(panel, board.call(), "venue panel / scoreboard")
		_no_overlap(panel, stunt_hud.block_rect(), "venue panel / stunt block")
		_no_overlap(panel, mini, "venue panel / minimap")
		_no_overlap(panel.grow_individual(0, 0, 0, 44), Rect2(0, vp.y - 250.0, 520, 250), "venue panel and its flash / bike info lines")
		var director := EventDirector.find(self)
		if director != null and director.hud != null:
			await _wait_for(func() -> bool: return not str(director.hud.texts().prompt).is_empty(), 6.0, "the event prompt shows at the start line")
			await _frames(4)
			var prompt: Rect2 = director.hud._prompt.get_global_rect()
			_check(prompt.end.y <= vp.y - HudZones.SPEED_TOP - HudZones.EVENT_PROMPT_GAP + 0.5 and prompt.size.y >= 60.0,
					"the event prompt ends %d px above the speed readout (%s)" % [int(HudZones.EVENT_PROMPT_GAP), prompt])
			_no_overlap(prompt, panel, "event prompt / venue panel")
			_check(not str(director.hud.texts().prompt).contains("1:00.00"), "the prompt shows the event's own targets ('%s')" % str(director.hud.texts().prompt).replace("\n", " | "))
		await _shot("26_ride_%s_venue_event_prompt" % _ride_map)
		session.reset_bike(session.spawn_transform)
	scoreboard.go_offline()
	await _frames(4)
	# The garage over the ride: the HUD is hidden, the footer names this device's buttons.
	var garage_menu: GarageMenu = gameplay.get(&"garage_menu")
	var mgr := root.get_node(^"/root/InputDeviceManager")
	if garage_menu != null:
		mgr.set_device(mgr.KBM)
		ride_controls.garage_requested.emit()
		await _frames(6)
		_check(garage_menu.is_open() and HudZones.is_covered(self) and _hud_alpha() == 0.0, "the garage hides the ride HUD (alpha %.2f)" % _hud_alpha())
		_check(garage_menu._hints.text.begins_with("Enter  ") and garage_menu._hints.text.contains("Esc  Close") and not garage_menu._hints.text.contains("LB"),
				"keyboard: the garage footer shows keys ('%s')" % garage_menu._hints.text)
		await _shot("27_ride_%s_garage_kbm" % _ride_map)
		mgr.set_device(mgr.PAD_LETTERS)
		await _frames(4)
		_check(garage_menu._hints.text.begins_with("A  ") and garage_menu._hints.text.contains("LB  RB  Tab"), "controller: it shows the pad's buttons ('%s')" % garage_menu._hints.text)
		await _shot("27b_ride_%s_garage_pad" % _ride_map)
		mgr.set_device(mgr.KBM)
		garage_menu.close()
		await _frames(6)
		_check(not HudZones.is_covered(self) and _hud_alpha() == 1.0 and not paused, "closing it brings the HUD back (alpha %.2f)" % _hud_alpha())
	# Controller: R3 + B opens the garage too.
	if garage_menu != null:
		await _joy_hold(JOY_BUTTON_RIGHT_STICK, true)
		await _joy(JOY_BUTTON_B)
		await _joy_hold(JOY_BUTTON_RIGHT_STICK, false)
		await _frames(4)
		_check(garage_menu.is_open() and ride_controls.mode == RideControls.RIDE, "pad: R3 + B opens the garage (and not the drone camera)")
		await _joy(JOY_BUTTON_B)
		await _frames(4)
		_check(not garage_menu.is_open() and not paused, "pad: B closes it")
	# Controller: holding View is "back to spawn"; a tap stays the reset in place.
	var spawn := session.spawn_transform.origin
	var away := session.spawn_transform.translated(session.spawn_transform.basis * Vector3(0, 0, -12.0))
	session.reset_bike(away)
	await _frames(6)
	await _joy(JOY_BUTTON_BACK)
	await create_timer(0.3).timeout
	_check(session.bike.global_position.distance_to(spawn) > 6.0, "pad: a tap on View resets in place (%.1f m from the spawn)" % session.bike.global_position.distance_to(spawn))
	await _joy_hold(JOY_BUTTON_BACK, true)
	await create_timer(mgr.LONG_PRESS_S + 0.5).timeout
	await _joy_hold(JOY_BUTTON_BACK, false)
	await _frames(6)
	_check(session.bike.global_position.distance_to(spawn) < 4.0, "pad: holding View goes back to the spawn (%.1f m away)" % session.bike.global_position.distance_to(spawn))
	# Controller in the Spot Builder: X deletes, B is "Done" and says so.
	await _joy(JOY_BUTTON_X)
	await _frames(4)
	if ride_controls.mode == RideControls.BUILDER:
		var last: InputGlyph = ride_controls.prompts.glyphs().back()
		_check(last.caption == "Done" and str(last.get_glyph().text) == "B", "pad: the builder's Done prompt is B ('%s' %s)" % [last.caption, last.get_glyph()])
		await _shot("28_ride_%s_builder_pad" % _ride_map)
		await _joy(JOY_BUTTON_X)
		await _frames(3)
		_check(ride_controls.mode == RideControls.BUILDER, "pad: X in the builder is delete, it does not close it")
		await _joy(JOY_BUTTON_B)
		await _frames(4)
		_check(ride_controls.mode == RideControls.RIDE, "pad: B leaves the builder")
	else:
		_check(false, "pad: X opens the Spot Builder (mode %d)" % ride_controls.mode)
	mgr.set_device(mgr.KBM)
	# Next bike: the HUD line follows.
	var garage: Garage = gameplay.get(&"garage")
	if garage != null and session.hud != null:
		var wallet := root.get_node(^"/root/Wallet")
		if garage.get_owned_bikes().size() < 2:
			wallet.set(&"cash", 999999)
			garage.buy_bike(&"yakka_1000")
		var owned := garage.get_owned_bikes()
		_check(owned.size() >= 2, "a second bike could be bought for the next-bike check (%s)" % [owned])
		if owned.size() >= 2:
			garage.set_active_bike(owned[0])
			gameplay.call(&"_refit_bike")
			await _frames(3)
			var before := str(session.hud.get(&"bike_name"))
			await _key(KEY_N)
			await _frames(20)
			var want := str(garage.catalog.bike(garage.get_active_bike_id()).get("name", ""))
			_check(garage.get_active_bike_id() == owned[1] and str(session.hud.get(&"bike_name")) == want and session.hud._info_label.text.contains(want),
					"next bike: the HUD line follows ('%s' -> '%s', want '%s', line '%s')" % [before, session.hud.get(&"bike_name"), want, session.hud._info_label.text.get_slice("\n", 0)])
			await _shot("29_ride_%s_next_bike" % _ride_map)
	stunt_hud.set_scorer(real_scorer)
	fake.queue_free()
	RiderProgression.instance().active_title = title_before
	stunt_hud._feed_text.clear()
	stunt_hud._feed_age.clear()
	stunt_hud._show_feed()
	stunt_hud._refresh_progression()
	await _frames(3)


# Rendered only: the in-ride screens on a real map.
func _ride_shots(p_map: String) -> void:
	_ride_map = p_map
	if not MapSwitch.is_installed(StringName(_ride_map)):
		print("evt=ride_shots_skipped map=%s (not installed)" % _ride_map)
		return
	_check(Shell.launch_map(self, StringName(_ride_map), "day"), "launch %s" % _ride_map)
	await _wait_for(func() -> bool: return _find("MapGameplay") != null and _find("LoadingScreen") == null, 120.0, "%s loaded" % _ride_map)
	var gameplay := _find("MapGameplay")
	if gameplay == null:
		return
	var ride_controls: RideControls = gameplay.get(&"ride_controls")
	var session: MapSession = gameplay.get(&"session")
	var scoreboard: Control = gameplay.get(&"scoreboard")
	await create_timer(2.5).timeout
	var ride_map: RideMap = gameplay.get_meta(&"ride_map") if gameplay.has_meta(&"ride_map") else null
	_check(ride_map != null, "%s has a ride map" % _ride_map)
	_check(ride_controls.pause_menu.has_map == (ride_map != null) and ride_controls.pause_menu.has_garage, "pause menu rows follow")
	await _shot("20_ride_%s_minimap" % _ride_map)
	var hints: RideHints = gameplay.get_meta(&"ride_hints") if gameplay.has_meta(&"ride_hints") else null
	_check(hints != null and hints.enabled, "%s has riding hints, on by default" % _ride_map)
	if hints != null:
		hints.show_hint("wheelie")
		await _frames(3)
		_check(hints._panel.visible and not hints._text.text.is_empty(), "a hint shows its text")
		await _shot("20b_ride_%s_hint" % _ride_map)
		_gs.set_value("hud_hints", false)
		await _frames(2)
		_check(not hints.enabled and not hints._panel.visible, "Settings, Riding hints off hides and stops them")
		_gs.set_value("hud_hints", true)
	await _hud_zone_shots(gameplay, session, ride_controls, ride_map)
	if ride_map != null:
		# Roads: polylines in the model (Tokyo) or, on a streamed map, one mesh pair per chunk.
		var chunks: Variant = ride_map.get(&"_chunk_meshes")
		var chunk_count: int = (chunks as Dictionary).size() if chunks is Dictionary else 0
		_check(ride_map.model.roads.size() > 0 or chunk_count > 0, "%s: roads on the map (%d polylines, %d chunk meshes)" % [_ride_map, ride_map.model.roads.size(), chunk_count])
		await _key(KEY_M)
		_check(ride_map.is_big_open(), "M opens the big map")
		_check(HudZones.is_covered(self) and _hud_alpha() == 0.0, "the big map hides the ride HUD (alpha %.2f)" % _hud_alpha())
		await create_timer(0.6).timeout
		await _shot("21_ride_%s_big_map" % _ride_map)
		await _key(KEY_ESCAPE)
		_check(not ride_map.is_big_open() and ride_controls.mode == RideControls.RIDE, "Esc closes the map without pausing")
		_check(not HudZones.is_covered(self) and _hud_alpha() == 1.0, "...and the ride HUD is back (alpha %.2f)" % _hud_alpha())
		# Controller: R3 + X opens the map, B closes it.
		await _joy_hold(JOY_BUTTON_RIGHT_STICK, true)
		await _joy(JOY_BUTTON_X)
		await _joy_hold(JOY_BUTTON_RIGHT_STICK, false)
		await _frames(3)
		_check(ride_map.is_big_open() and ride_controls.mode == RideControls.RIDE, "pad: R3 + X opens the big map (and not the Spot Builder)")
		await _shot("21b_ride_%s_big_map_pad" % _ride_map)
		await _joy(JOY_BUTTON_B)
		_check(not ride_map.is_big_open(), "pad: B closes it")
		root.get_node(^"/root/InputDeviceManager").set_device(0)
	# The pointer: captured while riding, free on pause and without window focus.
	var mgr := root.get_node(^"/root/InputDeviceManager")
	var mouse: MouseCapture = mgr.mouse
	var rendered := DisplayServer.get_name() != "headless"
	await _frames(3)
	_check(mouse.wanted() == MouseCapture.CAPTURED and (not rendered or Input.mouse_mode == Input.MOUSE_MODE_CAPTURED), "riding: the pointer is captured (os mode %d)" % Input.mouse_mode)
	mgr.notification(NOTIFICATION_APPLICATION_FOCUS_OUT)
	_check(Input.mouse_mode == Input.MOUSE_MODE_VISIBLE, "focus lost: the pointer is free at once")
	await _frames(4)
	_check(Input.mouse_mode == Input.MOUSE_MODE_VISIBLE and mouse.mode == MouseCapture.VISIBLE, "...and stays free while the window has no focus")
	mgr.notification(NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(3)
	_check(not rendered or Input.mouse_mode == Input.MOUSE_MODE_CAPTURED, "focus back: captured again (os mode %d)" % Input.mouse_mode)
	await _key(KEY_ESCAPE)
	_check(ride_controls.mode == RideControls.PAUSED, "Esc pauses")
	_check(Input.mouse_mode == Input.MOUSE_MODE_VISIBLE and mouse.menu_open(), "paused: the pointer is free")
	mgr.notification(NOTIFICATION_APPLICATION_FOCUS_OUT)
	mgr.notification(NOTIFICATION_APPLICATION_FOCUS_IN)
	await _frames(3)
	_check(Input.mouse_mode == Input.MOUSE_MODE_VISIBLE and ride_controls.mode == RideControls.PAUSED, "focus lost and back while paused: still paused, pointer still free")
	await _shot("22_ride_%s_pause" % _ride_map)
	ride_controls.pause_menu.settings_requested.emit()
	await _frames(3)
	_gs.set_value("hud_minimap", false)
	_gs.set_value("hud_speedo", false)
	_gs.set_value("hud_scoreboard", false)
	ride_controls.resume()
	await _frames(3)
	_check(not rendered or Input.mouse_mode == Input.MOUSE_MODE_CAPTURED, "resumed: the pointer is captured again (os mode %d)" % Input.mouse_mode)
	_check(ride_map == null or not ride_map._mini.visible, "HUD toggle hides the minimap")
	_check(not session.hud.visible and not scoreboard.visible, "HUD toggles hide the speed readout and the scoreboard")
	await _shot("23_ride_%s_hud_off" % _ride_map)
	_gs.set_value("hud_minimap", true)
	_gs.set_value("hud_speedo", true)
	_gs.set_value("hud_scoreboard", true)
	_check(session.hud.visible and (ride_map == null or ride_map._mini.visible), "and bring them back")
	Shell.return_to_menu(self)
	await _wait_for(func() -> bool: return current_scene is MainMenu, 30.0, "back to the menu")
	await _frames(3)

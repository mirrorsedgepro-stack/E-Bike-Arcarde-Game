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
	await _test_garage_and_browser()
	await _test_pause_rows()
	await _test_loading_shot()
	await _test_continue_and_launch()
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
	_check(home.buttons.size() == 7, "seven rows (%d)" % home.buttons.size())
	_check((home.buttons["continue"] as Button).disabled, "Continue is greyed without a save")
	_check(home.focused_id() == "play", "focus starts on Play without a save (%s)" % home.focused_id())
	var mouse := MouseCapture.instance()
	_check(mouse != null and mouse.menu_open() and mouse.evaluate() == MouseCapture.VISIBLE, "the pointer is free in the menu")
	await _action(&"ui_down")
	_check(home.focused_id() == "multiplayer", "ui_down -> Multiplayer (%s)" % home.focused_id())
	await _joy(JOY_BUTTON_DPAD_DOWN)
	_check(home.focused_id() == "garage", "D-pad down -> Garage (%s)" % home.focused_id())
	await _key(KEY_DOWN)
	_check(home.focused_id() == "settings", "arrow down -> Settings (%s)" % home.focused_id())
	await _action(&"ui_up")
	await _action(&"ui_up")
	await _action(&"ui_up")
	_check(home.focused_id() == "play", "back up to Play (%s)" % home.focused_id())
	await _action(&"ui_up")
	_check(home.focused_id() == "quit", "up from the first live row wraps to Quit, skipping the greyed Continue (%s)" % home.focused_id())
	await _action(&"ui_down")
	_check(home.focused_id() == "play", "and wraps back (%s)" % home.focused_id())
	await _joy(JOY_BUTTON_B)
	_check(home.is_open() and home.focused_id() == "play", "B does nothing on the home screen")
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
	_check(fr.focused() == fr._start, "Start has the focus on the primer")
	await _shot("03_first_run_controls_kbm")
	var mgr := root.get_node(^"/root/InputDeviceManager")
	mgr.set_device(mgr.PAD_LETTERS)
	await _shot("04_first_run_controls_pad")
	mgr.set_device(mgr.KBM)
	await _key(KEY_ESCAPE)
	_check(fr.page == 0 and fr.focused() == fr._mode_buttons[HandlingMode.ARCADE], "Esc on the primer goes back to the handling page")
	await _key(KEY_ENTER)
	_check(fr.page == 1, "Enter confirms again")
	await _key(KEY_ENTER)
	await _frames(2)
	_check(not fr.is_open() and bool(_gs.get_value("first_run_done")), "Start closes the flow and remembers it")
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
	await _shot("07_settings_graphics")
	await _joy(JOY_BUTTON_DPAD_RIGHT)
	_check(_gs.get_value("quality") == "balanced" and (st.options["quality"] as ShellOption).value_text() == "Balanced", "D-pad right -> Balanced (%s)" % _gs.get_value("quality"))
	_check(is_equal_approx(root.get_viewport().scaling_3d_scale, 0.9), "...applied at once (scale %.2f)" % root.get_viewport().scaling_3d_scale)
	await _joy(JOY_BUTTON_A)
	_check(_gs.get_value("quality") == "high", "A steps forward -> High")
	await _action(&"ui_left")
	await _action(&"ui_left")
	_check(_gs.get_value("quality") == "minipc", "left twice -> Mini PC")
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
	# Tabs: RB / LB and Q / E.
	await _joy(JOY_BUTTON_RIGHT_SHOULDER)
	_check(st.tab == 1 and st.focused() == st.options["master_volume"], "RB -> Audio, focus on master volume")
	await _action(&"ui_left")
	_check(int(_gs.get_value("master_volume")) == 95, "left -> 95 %% (%s)" % _gs.get_value("master_volume"))
	await _action(&"ui_right")
	await _action(&"ui_right")
	_check(int(_gs.get_value("master_volume")) == 100, "the slider stops at 100 %")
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
	_check(pause.row_texts() == PackedStringArray(["Resume", "Settings", "Controls", "Handling: Arcade", "Return to main menu", "Quit to desktop"]),
			"pause rows without garage / map (%s)" % [pause.row_texts()])
	pause.has_garage = true
	pause.has_map = true
	_check(pause.row_texts() == PackedStringArray(["Resume", "Map", "Garage", "Settings", "Controls", "Handling: Arcade", "Return to main menu", "Quit to desktop"]),
			"pause rows with garage and map (%s)" % [pause.row_texts()])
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
	if ride_map != null:
		_check(ride_map.model.roads.size() > 0, "roads on the map (%d)" % ride_map.model.roads.size())
		await _key(KEY_M)
		_check(ride_map.is_big_open(), "M opens the big map")
		await create_timer(0.6).timeout
		await _shot("21_ride_%s_big_map" % _ride_map)
		await _key(KEY_ESCAPE)
		_check(not ride_map.is_big_open() and ride_controls.mode == RideControls.RIDE, "Esc closes the map without pausing")
	await _key(KEY_ESCAPE)
	_check(ride_controls.mode == RideControls.PAUSED, "Esc pauses")
	await _shot("22_ride_%s_pause" % _ride_map)
	ride_controls.pause_menu.settings_requested.emit()
	await _frames(3)
	_gs.set_value("hud_minimap", false)
	_gs.set_value("hud_speedo", false)
	_gs.set_value("hud_scoreboard", false)
	ride_controls.resume()
	await _frames(3)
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

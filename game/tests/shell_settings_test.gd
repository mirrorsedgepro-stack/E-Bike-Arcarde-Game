extends SceneTree
## Settings round trip: every GameSettings key is stored in the global store,
## survives a restart, is cleaned when the file holds nonsense, and is applied
## (quality preset, resolution scale, upscaler, audio buses). The rider's own
## settings (handling, rail highlight) follow the save slot.
##
##   godot --headless --path game -s res://tests/shell_settings_test.gd

const BASE := "user://shell_settings_test"

var _failures: PackedStringArray = []
var _checks := 0
var _save: Node
var _gs: Node


func _initialize() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if OS.get_cmdline_user_args().has("--verbose-checks"):
		print("%s %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		_failures.append(what)


func _wipe(dir: String) -> void:
	var d := DirAccess.open(dir)
	if d == null:
		return
	for f: String in d.get_files():
		d.remove(f)
	for sub: String in d.get_directories():
		_wipe(dir.path_join(sub))
		d.remove(sub)


func _run() -> void:
	_save = root.get_node(^"/root/SaveGame")
	_gs = root.get_node(^"/root/GameSettings")
	_wipe(BASE)
	var dir := BASE.path_join("saves")
	_save.use_slots(dir, "")
	_gs.apply_all()

	# Defaults.
	for key: String in _gs.DEFAULTS:
		_check(_gs.get_value(key) == _gs.DEFAULTS[key], "default of %s (%s)" % [key, _gs.get_value(key)])
	_check(AudioServer.get_bus_index(&"SFX") > 0 and AudioServer.get_bus_index(&"Music") > 0, "SFX and Music buses exist")
	_check(AudioServer.get_bus_send(AudioServer.get_bus_index(&"SFX")) == &"Master", "SFX sends to Master")
	var vp := root.get_viewport()
	var quality := root.get_node(^"/root/Quality")
	_check(int(quality.current) == 0 and is_equal_approx(vp.scaling_3d_scale, 0.77), "Mini PC preset applied by default (scale %.2f)" % vp.scaling_3d_scale)

	# Changes are applied at once.
	var seen: Array[String] = []
	var on_changed := func(key: String) -> void: seen.append(key)
	_gs.changed.connect(on_changed)
	_gs.set_value("quality", "high")
	_check(int(quality.current) == 2 and is_equal_approx(vp.scaling_3d_scale, 1.0) and vp.msaa_3d == Viewport.MSAA_2X, "High preset applied through Quality.apply")
	_gs.set_value("render_scale", 60)
	_check(is_equal_approx(vp.scaling_3d_scale, 0.6) and int(_gs.effective_scale()) == 60, "resolution scale 60 %% applied (%.2f)" % vp.scaling_3d_scale)
	_gs.set_value("upscaler", "fsr")
	_check(vp.scaling_3d_mode == Viewport.SCALING_3D_MODE_FSR, "FSR forced on top of the High preset")
	_gs.set_value("upscaler", "bilinear")
	_check(vp.scaling_3d_mode == Viewport.SCALING_3D_MODE_BILINEAR, "bilinear upscaler")
	_gs.set_value("master_volume", 50)
	_gs.set_value("sfx_volume", 0)
	_gs.set_value("music_volume", 25)
	var master := AudioServer.get_bus_index(&"Master")
	var sfx := AudioServer.get_bus_index(&"SFX")
	_check(absf(AudioServer.get_bus_volume_db(master) - linear_to_db(0.5)) < 0.01 and not AudioServer.is_bus_mute(master), "master at 50 %% (%.2f dB)" % AudioServer.get_bus_volume_db(master))
	_check(AudioServer.is_bus_mute(sfx), "effects at 0 % are muted")
	_check(absf(AudioServer.get_bus_volume_db(AudioServer.get_bus_index(&"Music")) - linear_to_db(0.25)) < 0.01, "music at 25 %")
	_gs.set_value("vsync", false)
	_gs.set_value("fullscreen", true)
	for key: String in ["hud_speedo", "hud_stunts", "hud_scoreboard", "hud_minimap", "hud_prompts"]:
		_gs.set_value(key, false)
	_gs.set_value("first_run_done", true)
	_gs.set_value("player_name", "  Kai  ")
	_check(seen.has("quality") and seen.has("master_volume") and seen.has("hud_minimap"), "`changed` fired per key (%d)" % seen.size())
	var before := seen.size()
	_gs.set_value("quality", "high")
	_check(seen.size() == before, "setting the same value again is not a change")
	_gs.changed.disconnect(on_changed)

	# A sound player that would play on Master is routed to SFX.
	var player := AudioStreamPlayer.new()
	root.add_child(player)
	_check(player.bus == &"SFX", "new sound players go to the SFX bus (%s)" % player.bus)
	var music := AudioStreamPlayer.new()
	music.bus = &"Music"
	root.add_child(music)
	_check(music.bus == &"Music", "a player that names its bus keeps it")
	player.queue_free()
	music.queue_free()

	# Restart: everything comes back from disk.
	var want := {"quality": "high", "render_scale": 60, "upscaler": "bilinear", "vsync": false, "fullscreen": true,
			"master_volume": 50, "sfx_volume": 0, "music_volume": 25, "hud_speedo": false, "hud_stunts": false,
			"hud_scoreboard": false, "hud_minimap": false, "hud_prompts": false, "first_run_done": true, "player_name": "Kai"}
	_check(FileAccess.file_exists(_save.global_path()), "global.json written")
	quality.apply(0)
	_save.use_slots(dir, "")
	_gs.apply_all()
	for key: String in want:
		_check(_gs.get_value(key) == want[key], "%s after a restart: %s (want %s)" % [key, _gs.get_value(key), want[key]])
	_check(int(quality.current) == 2 and is_equal_approx(vp.scaling_3d_scale, 0.6) and vp.scaling_3d_mode == Viewport.SCALING_3D_MODE_BILINEAR,
			"stored graphics re-applied at start (preset %d, scale %.2f)" % [int(quality.current), vp.scaling_3d_scale])
	_check(AudioServer.is_bus_mute(AudioServer.get_bus_index(&"SFX")), "stored audio re-applied at start")
	_check(str(_save.get_global("settings").get("quality", "")) == "high", "stored in SaveGame's global section 'settings'")

	# The settings are the same on every slot; handling and rail highlight are not.
	_gs.set_handling(HandlingMode.ARCADE)
	_gs.set_rail_highlight("on")
	_check(_gs.handling() == HandlingMode.ARCADE and _gs.rail_highlight() == "on", "handling / rail highlight stored on slot 1")
	_save.select_slot(2)
	_check(_gs.get_value("quality") == "high", "graphics are shared by slot 2")
	_check(_gs.handling() == HandlingMode.REALISTIC and _gs.rail_highlight() == "auto", "slot 2 has its own handling (%d) and rail highlight (%s)" % [_gs.handling(), _gs.rail_highlight()])
	_save.select_slot(1)
	_check(_gs.handling() == HandlingMode.ARCADE and _gs.rail_highlight() == "on", "slot 1 kept its own")

	# Nonsense in the file is cleaned, not trusted.
	var bad := {"settings": {"quality": "ultra", "render_scale": 400, "upscaler": 7, "master_volume": "loud", "sfx_volume": -20,
			"vsync": "yes", "hud_minimap": 3}}
	var f := FileAccess.open(_save.global_path(), FileAccess.WRITE)
	f.store_string(JSON.stringify(bad))
	f.close()
	_save.use_slots(dir, "")
	_gs.apply_all()
	_check(int(_gs.quality_preset()) == 0, "unknown quality id falls back to Mini PC")
	_check(_gs.clean_value("quality", "ultra") == "minipc" and _gs.clean_value("render_scale", 400) == 100 and _gs.clean_value("render_scale", 10) == 50
			and _gs.clean_value("render_scale", 0) == 0 and _gs.clean_value("upscaler", 7) == "auto" and _gs.clean_value("master_volume", "loud") == 100
			and _gs.clean_value("sfx_volume", -20) == 0 and _gs.clean_value("vsync", "yes") == true and _gs.clean_value("hud_minimap", 3) == true,
			"clean_value() for every type")
	_check(is_equal_approx(vp.scaling_3d_scale, 0.77) or is_equal_approx(vp.scaling_3d_scale, 1.0), "a bad file still gives a sane render scale (%.2f)" % vp.scaling_3d_scale)

	_gs.reset_to_defaults()
	_check(_gs.get_value("quality") == "minipc" and int(_gs.get_value("master_volume")) == 100 and bool(_gs.get_value("hud_minimap")), "reset_to_defaults")
	_wipe(BASE)
	if _failures.is_empty():
		print("SHELL SETTINGS TEST: PASS (%d checks)" % _checks)
	else:
		for line: String in _failures:
			print("FAIL: " + line)
		print("SHELL SETTINGS TEST: FAIL (%d of %d)" % [_failures.size(), _checks])
	quit(0 if _failures.is_empty() else 1)

extends Node
## Rendered walk through the join screens on the real game, driven with pad
## events; saves PNGs. Started by tests/join_ui_shots.sh (which also runs the
## server in its lobby and two headless riders):
##
##   godot --path game --display-driver wayland --resolution 1920x1080 \
##       res://tests/join_ui_shots.tscn -- --map=tokyo --join=127.0.0.1:PORT --out=/abs/dir
##
##   join_map_picker.png     first player on a server in its lobby
##   join_mode_picker.png    Realistic / Arcade, after the map is known
##   scoreboard_online.png   top-right board with three riders
##   scoreboard_debug.png    same with the F3 debug overlay (no overlap)
##   scoreboard_solo.png     offline: own best + saved PB
## The player's save is not touched (a scratch save file is used).

var out_dir := ""
var failures: PackedStringArray = []


func _ready() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			out_dir = arg.substr(6)
	if out_dir.is_empty():
		out_dir = ProjectSettings.globalize_path("user://join_ui_shots")
	DirAccess.make_dir_recursive_absolute(out_dir)
	get_node(^"/root/SaveGame").call(&"use_path", "user://join_ui_shots_save.json")
	add_child((load("res://maps/map_launcher.tscn") as PackedScene).instantiate())
	_run.call_deferred()


func _find(type_name: String) -> Node:
	for n: Node in get_tree().root.find_children("*", "", true, false):
		var s: Script = n.get_script()
		if s != null and s.get_global_name() == type_name:
			return n
	return null


func _wait_for(cond: Callable, seconds: float, what: String) -> bool:
	var t := 0.0
	while t < seconds:
		if cond.call():
			return true
		await get_tree().process_frame
		t += get_process_delta_time()
	failures.append("timed out: " + what)
	print("evt=shots_timeout what=\"%s\"" % what)
	return false


func _frames(n: int) -> void:
	for i: int in n:
		await get_tree().process_frame


func _shot(name: String) -> void:
	await _frames(20)
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := out_dir.path_join(name + ".png")
	var err := img.save_png(path)
	print("evt=shot file=%s size=%dx%d err=%d" % [path, img.get_width(), img.get_height(), err])
	if err != OK:
		failures.append("could not save " + name)


func _pad(button: JoyButton) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventJoypadButton.new()
		e.button_index = button
		e.pressed = pressed
		Input.parse_input_event(e)
		await _frames(3)


func _key(code: Key) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventKey.new()
		e.keycode = code
		e.physical_keycode = code
		e.pressed = pressed
		Input.parse_input_event(e)
		await _frames(3)


func _run() -> void:
	var living: LivingWorld = null
	await _wait_for(func() -> bool: return _find("LivingWorld") != null, 120.0, "map loaded with a LivingWorld")
	living = _find("LivingWorld") as LivingWorld
	if living == null:
		return _end()
	var menu: ChoiceMenu = null
	await _wait_for(func() -> bool: return living.menu != null and living.menu.is_open(), 60.0, "map picker opened")
	menu = living.menu
	if menu == null or not menu.is_open():
		return _end()
	print("evt=map_picker entries=%s focus=%s" % [",".join(menu.entry_ids()), menu.focused_id()])
	if menu.focused_id() != "tokyo":
		failures.append("map picker focus '%s', want tokyo" % menu.focused_id())
	await _shot("join_map_picker")
	await _pad(JOY_BUTTON_A)
	await _wait_for(func() -> bool: return menu.is_open() and menu.entry_ids().has("arcade"), 60.0, "mode picker opened after the map was chosen")
	print("evt=mode_picker focus=%s server_map=%s" % [menu.focused_id(), living.client.server_map_id])
	await _shot("join_mode_picker")
	await _pad(JOY_BUTTON_DPAD_DOWN)
	if menu.focused_id() != "arcade":
		failures.append("D-pad down did not reach Arcade (%s)" % menu.focused_id())
	await _pad(JOY_BUTTON_A)
	await _frames(10)
	if living.handling == null or living.handling.mode != HandlingMode.ARCADE:
		failures.append("Arcade was not applied")
	if menu.is_open():
		failures.append("the mode picker stayed open")
	var scorer := _find("StuntScorer")
	if scorer == null:
		failures.append("no StuntScorer")
		return _end()
	scorer.emit_signal(&"combo_started")
	scorer.emit_signal(&"combo_banked", 184, 18400, 4.0)
	await _wait_for(func() -> bool:
		return living.scoreboard != null and living.scoreboard.model.online and living.scoreboard.model.rows.size() >= 3 \
				and int(living.scoreboard.model.rows[0].best) == 30000 and living.scoreboard.model.local_best() == 18400, 40.0,
			"board with three riders, Bo 30000 on top, own best 18400")
	print("evt=board rows=%s" % [living.scoreboard.model.display_rows()])
	await get_tree().create_timer(2.5).timeout          # let the "HANDLING: ARCADE" flash clear
	await _shot("scoreboard_online")
	await _key(KEY_F3)
	await _shot("scoreboard_debug")
	await _key(KEY_F3)
	living.client.disconnect_from("shots done")
	await _wait_for(func() -> bool: return not living.scoreboard.model.online, 10.0, "board back offline")
	scorer.emit_signal(&"combo_banked", 64, 6400, 2.0)
	await _shot("scoreboard_solo")
	_end()


func _end() -> void:
	print("evt=RESULT ok=%s failures=\"%s\"" % [failures.is_empty(), "; ".join(failures)])
	get_tree().quit(0 if failures.is_empty() else 1)

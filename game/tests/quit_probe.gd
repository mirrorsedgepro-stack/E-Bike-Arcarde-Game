extends SceneTree
## Quit-path probe: opens the main menu (optionally rides a map and pauses),
## then leaves the game the way the player does - the menu's Quit row or the
## pause menu's "Quit to desktop". tests/quit_probe.sh runs it many times in a
## rendered session and counts the runs that do not exit.
##
##   godot --path game -s res://tests/quit_probe.gd -- [--ride=tokyo] [--hard]
##
## Prints "QUIT PROBE: quitting" right before the quit call.

var _ride := ""


func _initialize() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--ride="):
			_ride = arg.trim_prefix("--ride=")
	_run.call_deferred()


func _frames(count: int) -> void:
	for i: int in count:
		await process_frame


func _run() -> void:
	Shell.boot_handled = true
	var menu := (load(Shell.MAIN_MENU_SCENE) as PackedScene).instantiate() as MainMenu
	menu.auto_first_run = false
	root.add_child(menu)
	current_scene = menu
	await _frames(60)
	if _ride.is_empty():
		print("QUIT PROBE: quitting")
		menu._on_home_chosen("quit")
		return
	if not Shell.launch_map(self, StringName(_ride)):
		print("SKIP: map %s is not installed" % _ride)
		quit(0)
		return
	var t0 := Time.get_ticks_msec()
	var controls: RideControls = null
	while controls == null and Time.get_ticks_msec() - t0 < 90000:
		await process_frame
		for n: Node in root.find_children("RideControls", "", true, false):
			controls = n as RideControls
	if controls == null:
		print("QUIT PROBE: FAIL no ride")
		quit(1)
		return
	await _frames(120)
	controls.open_pause()
	await _frames(20)
	print("QUIT PROBE: quitting")
	controls.pause_menu.quit_to_desktop.emit()

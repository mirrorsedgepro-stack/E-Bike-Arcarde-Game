extends Node
## Starts the map named on the command line (default: MapRegistry.DEFAULT_MAP).
##
##   godot --path game res://maps/map_launcher.tscn -- --map=tokyo
##   godot --path game res://maps/map_launcher.tscn -- --map=tokyo_centre --env=night
##   godot --path game res://maps/map_launcher.tscn -- --map=testbed
##
##   godot --path game res://maps/map_launcher.tscn -- --menu      (the main menu instead)
##
## The main menu (shell/main_menu.tscn) starts maps through this scene too:
## Shell.launch_map() sets the map (MapSwitch) and the lighting (Shell.take_env()).
##
## Emits `map_loaded(root)` so a host scene can attach Phase-2/3 systems; the
## loaded map is also in the group "map_session".

signal map_loaded(root: Node)

var map: Node


func _ready() -> void:
	var id: StringName = MapRegistry.DEFAULT_MAP
	var env := ""
	if not Shell.boot_handled and MapSwitch.pending_map == &"" and Shell.boot_target(OS.get_cmdline_user_args(), true) == "menu":
		Shell.boot_handled = true
		get_tree().change_scene_to_file.call_deferred(Shell.MAIN_MENU_SCENE)
		return
	Shell.boot_handled = true
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--map="):
			id = StringName(arg.substr(6))
		elif arg.begins_with("--env="):
			env = arg.substr(6)
	# A runtime switch (a LAN server runs another map) wins over the command line.
	var switched := MapSwitch.take_map()
	if switched != &"":
		id = switched
	var menu_env := Shell.take_env()
	if not menu_env.is_empty():
		env = menu_env      # chosen on the map select screen
	var def := MapRegistry.get_map(id)
	if def == null or not def.playable:
		push_warning("map_launcher: unknown or unavailable map '%s' (have %s); loading the testbed" % [id, MapRegistry.playable_ids()])
		def = MapRegistry.get_map(&"testbed")
	map = def.instantiate()
	if map == null:
		push_error("map_launcher: could not load " + def.scene_path)
		return
	if map is MapSession:
		(map as MapSession).map_def = def
		if not env.is_empty():
			map.set(&"environment_preset", env)
	map.add_to_group(&"map_session")
	add_child(map)
	if map is MapSession and (map as MapSession).bike != null and map.get(&"with_extras") != true:   # venue scenes bring their own
		var gameplay := MapGameplay.new()
		gameplay.name = "Gameplay"
		map.add_child(gameplay)
	map_loaded.emit(map)

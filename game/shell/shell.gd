class_name Shell
extends RefCounted
## Glue between the front end (shell/main_menu.tscn, the project's main scene)
## and the map launcher.
##
##   Shell.launch_map(get_tree(), &"oran_park", "dusk")     # loading screen -> launcher
##   Shell.return_to_menu(get_tree())                        # from a ride
##
## Command line (docs/SHELL.md):
##   godot --path game                                   main menu
##   godot --path game -- --menu                         main menu
##   godot --path game -- --map=tokyo [--env=night]      straight into the map
##   godot --path game res://maps/map_launcher.tscn -- --map=tokyo     as before
##   godot --path game res://maps/map_launcher.tscn -- --menu          main menu

const MAIN_MENU_SCENE := "res://shell/main_menu.tscn"
const LAUNCHER_SCENE := "res://maps/map_launcher.tscn"
const TUTORIAL_SCENE := "res://shell/tutorial_map.tscn"
const ENVIRONMENTS: PackedStringArray = ["day", "dusk", "night"]
const ENVIRONMENT_TITLES: PackedStringArray = ["Day", "Dusk", "Night"]

## Lighting preset for the next launcher start ("" = the command line / map default). One-shot.
static var pending_env := ""
## What the main menu should open when it next starts ("multiplayer"). One-shot.
static var menu_request := ""
## The command line was acted on (it is only read for the first scene).
static var boot_handled := false


## --map=<id> on the command line ("" = none).
static func cli_map(args: PackedStringArray) -> String:
	for arg: String in args:
		if arg.begins_with("--map="):
			return arg.substr(6)
	return ""


## What the first scene should be for these user arguments: "menu" or "map".
## `from_launcher`: the launcher scene was started directly (tests, old shortcuts).
static func boot_target(args: PackedStringArray, from_launcher: bool) -> String:
	if args.has("--menu"):
		return "menu"
	if from_launcher:
		return "map"                     # the launcher by itself keeps loading its default map
	return "map" if not cli_map(args).is_empty() else "menu"


static func take_env() -> String:
	var env := pending_env
	pending_env = ""
	return env


## Starts map `id` behind the loading screen. `join` = { ip, port, name } to
## join a LAN server once the map is up. False (nothing changes) when the map
## is not installed.
static func launch_map(tree: SceneTree, id: StringName, env: String = "", join: Dictionary = {}) -> bool:
	if tree == null or not MapSwitch.is_installed(id):
		return false
	var def := MapRegistry.get_map(id)
	MapSwitch.pending_map = id
	MapSwitch.pending_join = join.duplicate()
	pending_env = env if ENVIRONMENTS.has(env) else ""
	boot_handled = true
	var save := tree.root.get_node_or_null(^"SaveGame")
	if save != null and save.has_method(&"set_last_map"):
		save.call(&"set_last_map", String(id), pending_env)
		save.call(&"save_if_dirty")
	tree.paused = false
	var loading := LoadingScreen.new()
	loading.name = "LoadingScreen"
	tree.root.add_child(loading)
	loading.start(def, pending_env)
	return true


## Seconds the engine gets to shut down before the exit watchdog ends the process.
const EXIT_WATCHDOG_S := ExitWatchdog.DEFAULT_S


## Quits to the desktop: saves, frees the pointer, arms the exit watchdog and
## asks the engine to quit. Every "quit" in the game goes through here.
static func quit_game(tree: SceneTree, exit_code := 0) -> void:
	if tree == null:
		return
	var save := tree.root.get_node_or_null(^"SaveGame")
	for ride: Node in tree.get_nodes_in_group(&"shell_ride"):
		ride.call(&"flush")                    # play time of the ride in progress
	if save != null:
		save.call(&"save_if_dirty")
	var mouse := MouseCapture.instance()
	if mouse != null:
		mouse.force_visible()
	arm_exit_watchdog()
	tree.quit(exit_code)


## Starts the exit watchdog (ExitWatchdog: ends the process if the engine
## hangs at shutdown). Returns true when one was started.
static func arm_exit_watchdog(seconds: int = EXIT_WATCHDOG_S) -> bool:
	return ExitWatchdog.arm(seconds)


## Leaves the current scene for the tutorial yard (TutorialMap; saves first).
static func launch_tutorial(tree: SceneTree) -> void:
	if tree == null:
		return
	var save := tree.root.get_node_or_null(^"SaveGame")
	if save != null:
		save.call(&"save_if_dirty")
	boot_handled = true
	tree.paused = false
	tree.change_scene_to_file(TUTORIAL_SCENE)


## Leaves the ride for the main menu (saves first).
static func return_to_menu(tree: SceneTree) -> void:
	if tree == null:
		return
	var save := tree.root.get_node_or_null(^"SaveGame")
	if save != null:
		save.call(&"save_if_dirty")
	boot_handled = true
	tree.paused = false
	tree.change_scene_to_file(MAIN_MENU_SCENE)


## A map with a LivingWorld (and so a LAN client) to start on when joining a
## server from the menu: `wanted` when installed, else the last map ridden,
## else the first installed city map. "" = none.
static func join_map(wanted: String, last_map: String) -> String:
	for id: String in [wanted, last_map, String(MapRegistry.DEFAULT_MAP)]:
		if not id.is_empty() and _can_host_join(StringName(id)):
			return id
	for id: StringName in MapRegistry.ids():
		if _can_host_join(id):
			return String(id)
	return ""


static func _can_host_join(id: StringName) -> bool:
	var def := MapRegistry.get_map(id)
	return def != null and def.is_installed() and SimMapData.has_source(def)

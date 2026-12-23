class_name MapSwitch
extends RefCounted
## Changes the running map through the map launcher, optionally re-joining a
## LAN server once the new map is up (a client whose server runs another map).
##
##   MapSwitch.switch_to(get_tree(), &"tokyo")                       # just the map
##   MapSwitch.switch_to(get_tree(), &"tokyo", "192.168.1.20", 42421, "Kai")
##
## The launcher (maps/map_launcher.gd) reads `pending_map` instead of --map=,
## LivingWorld takes the join target with take_join(). Both are one-shot.

const LAUNCHER_SCENE := "res://maps/map_launcher.tscn"

static var pending_map: StringName = &""
static var pending_join: Dictionary = {}       ## { ip, port, name } or empty


## True when `id` is registered, playable and all its files are on disk.
static func is_installed(id: StringName) -> bool:
	var def := MapRegistry.get_map(id)
	return def != null and def.is_installed()


## Reloads the launcher on map `id`. Returns false (and changes nothing) when
## the map is not installed here.
static func switch_to(tree: SceneTree, id: StringName, join_ip: String = "", join_port: int = 0,
		player_name: String = "") -> bool:
	if tree == null or not is_installed(id):
		return false
	pending_map = id
	pending_join = {} if join_ip.is_empty() else {"ip": join_ip, "port": join_port, "name": player_name}
	tree.paused = false
	return tree.change_scene_to_file(LAUNCHER_SCENE) == OK


## The map the launcher should load instead of its command line (cleared).
static func take_map() -> StringName:
	var id := pending_map
	pending_map = &""
	return id


## The server to re-join after a switch (cleared).
static func take_join() -> Dictionary:
	var j := pending_join
	pending_join = {}
	return j

class_name ShellRide
extends Node
## What the shell adds to a riding scene. One call from the scene's host
## (MapGameplay on every map, VenueScene on a standalone venue):
##
##   ShellRide.attach(session, self)
##
##   * the pause menu's Garage / Map / Settings rows (RideControls signals)
##   * the ride map: minimap + big map on maps with road lines (RideMap)
##   * the contextual riding hints (RideHints)
##   * the HUD toggles of the settings menu (GameSettings.register_ride)
##   * play time and "last map" of the active save slot (what Continue starts)
##
## `host` must have: ride_controls, garage_menu (may be null), and may have
## living, stunt_hud, scoreboard.

const SAVE_EVERY_S := 60.0

var session: MapSession
var host: Node
var ride_map: RideMap
var hints: RideHints

var _unsaved := 0.0
var _since_save := 0.0


static func attach(p_session: MapSession, p_host: Node) -> ShellRide:
	var node := ShellRide.new()
	node.name = "ShellRide"
	node.session = p_session
	node.host = p_host
	p_host.add_child(node)
	return node


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_PAUSABLE       # play time does not run in the pause menu
	add_to_group(&"shell_ride")
	var controls := host.get(&"ride_controls") as RideControls
	var garage_menu: Variant = host.get(&"garage_menu")
	var living: Variant = host.get(&"living")
	ride_map = RideMap.new()
	ride_map.name = "RideMap"
	host.add_child(ride_map)
	if ride_map.setup(session, living if living is Node else null):
		host.set_meta(&"ride_map", ride_map)
	else:
		ride_map.queue_free()
		ride_map = null
	if controls != null and controls.pause_menu != null:
		controls.pause_menu.has_garage = garage_menu is GarageMenu
		controls.pause_menu.has_map = ride_map != null
		controls.garage_requested.connect(open_garage)
		controls.map_requested.connect(func() -> void:
			if ride_map != null:
				ride_map.set_big_open(true))
	if session.bike != null:
		hints = RideHints.new()
		hints.name = "RideHints"
		host.add_child(hints)
		hints.setup(session.bike, host.get(&"handling") as HandlingControl)
		host.set_meta(&"ride_hints", hints)
	var settings := get_node_or_null(^"/root/GameSettings")
	if settings != null:
		settings.call(&"register_ride", host)
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null and save.has_method(&"set_last_map") and session.map_def != null:
		var env: Variant = session.get(&"environment_preset")
		save.call(&"set_last_map", String(session.map_def.id), str(env) if env is String and env != session.map_def.environment else "")


## Opens the host's garage menu the way its G key does (pauses the tree; the
## host un-pauses on `closed`).
func open_garage() -> void:
	var garage_menu: Variant = host.get(&"garage_menu")
	if garage_menu is GarageMenu and not (garage_menu as GarageMenu).is_open():
		get_tree().paused = true
		(garage_menu as GarageMenu).open()


func _process(delta: float) -> void:
	_unsaved += delta
	_since_save += delta
	if _since_save >= SAVE_EVERY_S:
		flush()


## Writes the ride time so far into the save slot.
func flush() -> void:
	_since_save = 0.0
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null and save.has_method(&"add_play_time") and _unsaved > 0.0:
		save.call(&"add_play_time", _unsaved)
		_unsaved = 0.0
		save.call(&"save_if_dirty")


func _exit_tree() -> void:
	if is_instance_valid(host):
		flush()

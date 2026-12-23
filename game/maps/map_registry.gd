class_name MapRegistry
extends RefCounted
## The list of maps the game knows about.
##
##   var def := MapRegistry.get_map(&"tokyo")
##   var map := def.instantiate()          # root is a MapSession
##   get_tree().root.add_child(map)
##
## Launch from the shell:
##   godot --path game res://maps/map_launcher.tscn -- --map=tokyo
##
## `tokyo`        the user's Tokyo scene in the middle of a ~1.1 x 1.2 km street
##                grid built from its own roads and buildings (instanced)
## `tokyo_centre` only the original 175 x 135 m scene, merged for fewest draw calls
## `testbed`      Phase-1 physics testbed (always available)
## `oran_park`    Oran Park, NSW at 1:1 (16 x 16 km, streamed; docs/WORLD_STREAMING.md)
##
## The Tokyo assets are user-supplied and not in git: install them with
## scripts/models/install_user_models.sh. Without them the Tokyo scenes still
## load: a flat asphalt pad plus an on-screen note.

const DEFAULT_MAP := &"tokyo"
const TOKYO_DIR := "res://assets/models/maps/tokyo"
const ORAN_PARK_DIR := "res://assets/map_data"

static var _maps: Dictionary = {}


static func ids() -> Array[StringName]:
	_ensure()
	var out: Array[StringName] = []
	for key: StringName in _maps:
		out.append(key)
	return out


static func has_map(id: StringName) -> bool:
	_ensure()
	return _maps.has(id)


static func get_map(id: StringName) -> MapDef:
	_ensure()
	return _maps.get(id) as MapDef


## Maps that can be started right now (scene exists; assets may be fallback).
static func playable_ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for id in ids():
		if get_map(id).playable:
			out.append(id)
	return out


static func register(def: MapDef) -> void:
	_ensure()
	_maps[def.id] = def


static func _ensure() -> void:
	if not _maps.is_empty():
		return
	var testbed := MapDef.new()
	testbed.id = &"testbed"
	testbed.title = "Physics testbed"
	testbed.description = "Surface lanes, wheelie strip, kicker, whoops."
	testbed.scene_path = "res://testbed/testbed.tscn"
	_maps[testbed.id] = testbed

	var tokyo := MapDef.new()
	tokyo.id = &"tokyo"
	tokyo.title = "Tokyo"
	tokyo.description = "Station-front crossing in the middle of a 1 km street grid."
	tokyo.scene_path = "res://maps/tokyo/tokyo_map.tscn"
	tokyo.scene_properties = {"extended": true}
	tokyo.required_files = [
		TOKYO_DIR + "/tokyo_map.json", TOKYO_DIR + "/tokyo_collision.glb",
		TOKYO_DIR + "/tokyo_parts.glb", TOKYO_DIR + "/tokyo_parts.json",
		TOKYO_DIR + "/tokyo_layout.json", TOKYO_DIR + "/tokyo_ext_collision.glb",
	]
	tokyo.fallback_note = "Tokyo assets are not installed: run scripts/models/process_user_models.sh tokyo && scripts/models/install_user_models.sh"
	tokyo.world_scale = 2.0
	tokyo.road_hints_path = TOKYO_DIR + "/tokyo_road_hints.json"
	tokyo.sim = SimConfig.busy_city().to_dict()      # 14 + 3 + 1 traffic, 10 pedestrians, 4 police of 32 ids per chunk
	tokyo.sim_builder = "res://maps/tokyo/tokyo_sim_data.gd"
	_maps[tokyo.id] = tokyo

	var centre := MapDef.new()
	centre.id = &"tokyo_centre"
	centre.title = "Tokyo (original scene only)"
	centre.description = "The supplied 175 x 135 m scene by itself."
	centre.scene_path = "res://maps/tokyo/tokyo_map.tscn"
	centre.scene_properties = {"extended": false}
	centre.required_files = [
		TOKYO_DIR + "/tokyo_map.json", TOKYO_DIR + "/tokyo_collision.glb", TOKYO_DIR + "/tokyo_visual.glb",
	]
	centre.fallback_note = tokyo.fallback_note
	centre.world_scale = 2.0
	_maps[centre.id] = centre

	var oran := MapDef.new()
	oran.id = &"oran_park"
	oran.title = "Oran Park, NSW (1:1)"
	oran.description = "16 km x 16 km open world at true scale, streamed in 1 km chunks; pump track, race circuit and MX track embedded."
	oran.scene_path = "res://maps/oran_park/oran_park_map.tscn"
	oran.required_files = [
		ORAN_PARK_DIR + "/heightmaps/tiles.json", ORAN_PARK_DIR + "/road_graph.bin",
		ORAN_PARK_DIR + "/heightmaps/chunk_08_08.exr", ORAN_PARK_DIR + "/surface/s_08_08.png",
		ORAN_PARK_DIR + "/chunks/visual/chunk_08_08.glb", ORAN_PARK_DIR + "/chunks/roads/chunk_08_08_roads.glb",
		ORAN_PARK_DIR + "/chunks/collision/chunk_08_08_col.glb",
		"res://assets/textures/oran_park/materials/mat_road_asphalt.tres",
	]
	oran.fallback_note = "Oran Park map data is not installed: build it (docs/ORAN_PARK.md section 2), then tools/install_oran_park.sh --link && godot --headless --path game --import"
	oran.world_scale = 1.0
	oran.left_hand_traffic = true
	oran.sim = OranParkSimData.sim_config().to_dict()     # 6 + 1 + 1 traffic, 6 pedestrians, 6 police; focused on the riders
	oran.sim_builder = "res://maps/oran_park/oran_park_sim_data.gd"
	_maps[oran.id] = oran
	Venues.register_maps()      # pump_track, race_circuit, mx_track

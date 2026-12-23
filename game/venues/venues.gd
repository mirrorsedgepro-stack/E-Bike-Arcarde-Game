class_name Venues
extends RefCounted
## The custom riding venues, by id.
##
##   var info := Venues.create(&"mx_track").build(world, Transform3D(Basis.IDENTITY, Vector3(900, 0, -300)))
##
## As maps (one line at the end of MapRegistry._ensure()):
##
##   Venues.register_maps()

const IDS: Array[StringName] = [&"pump_track", &"race_circuit", &"mx_track"]
const TITLES := {&"pump_track": "Pump track", &"race_circuit": "Ironbark Park Circuit", &"mx_track": "Red Gum MX"}
const DESCRIPTIONS := {
	&"pump_track": "156 m tarmac pump loop with a dirt transfer line. Tier 1-2.",
	&"race_circuit": "1.7 km paved club circuit with a supermoto variant. Tier 2-4.",
	&"mx_track": "1.2 km motocross track on a hillside: tabletops, whoops, a big double. Tier 2-4.",
}


static func create(id: StringName) -> VenueBuilder:
	match id:
		&"pump_track":
			return PumpTrack.new()
		&"race_circuit":
			return RaceCircuit.new()
		&"mx_track":
			return MxTrack.new()
	return null


static func scene_path(id: StringName) -> String:
	return "res://venues/%s_scene.tscn" % id


## One MapDef per venue (scene root = VenueScene, a MapSession).
static func map_defs() -> Array[MapDef]:
	var out: Array[MapDef] = []
	for id in IDS:
		var def := MapDef.new()
		def.id = id
		def.title = TITLES[id]
		def.description = DESCRIPTIONS[id]
		def.scene_path = scene_path(id)
		def.scene_properties = {"venue_id": id}
		out.append(def)
	return out


static func register_maps() -> void:
	for def in map_defs():
		MapRegistry.register(def)

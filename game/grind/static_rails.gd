class_name StaticRails
extends RefCounted
## Built-in rails of the maps that are not streamed (testbed, Tokyo, the
## standalone venues): hero-zone prefabs (res://world/hero_spots) at fixed
## places. The scene side instantiates them (GrindKit.add_static_rails); the
## headless server reads the same records for its spot table
## (RailCatalog.for_map) without building any scene.
##
## Every placement: [zone_id, origin (ground level under the zone's centre), yaw in degrees]

static var _cache := {}


static func map_ids() -> Array[String]:
	return ["testbed", "tokyo", "pump_track", "mx_track"]


static func placements(map_id: String) -> Array:
	match map_id:
		"testbed":
			# Behind and to the right of the spawn point: clear of the test lanes
			# (they run along -z, and the wheelie strip at x = -20 uses the whole length).
			return [[&"pump_plaza", Vector3(80.0, 0.0, 42.0), 0.0], [&"town_podium", Vector3(80.0, 0.0, 84.0), 0.0],
				[&"industrial_dock", Vector3(80.0, 0.0, 126.0), 0.0], [&"overpass_flow", Vector3(80.0, 0.0, 160.0), 0.0],
				[&"mx_deck", Vector3(80.0, 0.0, 190.0), 0.0]]
		"tokyo":
			# A clear stretch of footpath (kerb top 0.17 m) in the block south-west of the crossing.
			return [[&"street_mini", Vector3(-15.05, 0.17, -175.76), 90.0]]
		"pump_track":
			return [[&"pump_plaza", Vector3(0.0, -0.15, 46.0), 0.0]]
		"mx_track":
			return [[&"mx_deck", Vector3(0.0, -0.15, 176.0), 0.0]]
	return []


static func transform_of(row: Array) -> Transform3D:
	# 2 cm proud of the ground it stands on, so the slab never z-fights.
	return Transform3D(Basis(Vector3.UP, deg_to_rad(float(row[2]))), (row[1] as Vector3) + Vector3(0.0, 0.02, 0.0))


## Rail records (RailCatalog.make_record) of a map; empty for unknown maps.
static func records_for(map_id: String) -> Array:
	if _cache.has(map_id):
		return _cache[map_id]
	var out: Array = []
	for row: Array in placements(map_id):
		out.append_array(HeroSpot.records_at(row[0], transform_of(row)))
	_cache[map_id] = out
	return out

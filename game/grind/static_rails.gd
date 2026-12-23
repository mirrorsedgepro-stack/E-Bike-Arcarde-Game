class_name StaticRails
extends RefCounted
## Built-in rails of the maps that are not streamed (testbed, Tokyo, the
## standalone venues). Pure data: the scene side builds nodes from it
## (GrindKit.add_static_rails) and the headless server reads the same records
## for the spot table (RailCatalog.for_map).
##
## Every entry: [rail_id, spot_id, material, kind, tier, [points in the map's world space]]

const S := GrindMaterials.STAINLESS
const P := GrindMaterials.PAINTED_STEEL
const C := GrindMaterials.WAXED_CONCRETE

static var _cache := {}


static func map_ids() -> Array[String]:
	return ["testbed", "tokyo", "tokyo_centre", "pump_track", "mx_track"]


## Rail records (RailCatalog.make_record) of a map; empty for unknown maps.
static func records_for(map_id: String) -> Array:
	if _cache.has(map_id):
		return _cache[map_id]
	var out: Array = []
	for row: Array in _rows(map_id):
		var pts := PackedVector3Array()
		for p: Vector3 in row[5]:
			pts.append(p)
		out.append(RailCatalog.make_record(row[0], row[2], row[3], row[4], pts, row[1]))
	_cache[map_id] = out
	return out


static func _rows(map_id: String) -> Array:
	match map_id:
		"testbed":
			return _testbed()
		"tokyo", "tokyo_centre":
			return _tokyo()
		"pump_track":
			return _pump_track()
		"mx_track":
			return _mx_track()
	return []


static func _testbed() -> Array:
	return []


static func _tokyo() -> Array:
	return []


static func _pump_track() -> Array:
	return []


static func _mx_track() -> Array:
	return []

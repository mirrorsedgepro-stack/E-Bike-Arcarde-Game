class_name TokyoSimData
extends RefCounted
## Living-world data of the Tokyo map (MapDef.sim_builder): the lane graph
## from tokyo_road_hints.json, building footprints for police line of sight
## and three safehouse courtyards, all from the installed map files.
##
##   var data := TokyoSimData.build_sim_data(MapRegistry.get_map(&"tokyo"))
##   data.save_bundle("res://assets/sim")      # what the dedicated server loads
##
## Export for the server (writes game/assets/sim/tokyo.simmap.json + tokyo.rgc,
## git-ignored: derived from the user-supplied scene):
##   godot --headless --path game -s res://sim/export_sim_bundle.gd -- --map=tokyo

const ASSET_DIR := "res://assets/models/maps/tokyo"
## Solid boxes at least this tall and wide (world metres) block sight.
const OCCLUDER_MIN_HEIGHT := 6.0
const OCCLUDER_MIN_SIDE := 4.0
const SAFEHOUSE_RADIUS := 10.0
const SAFEHOUSE_COUNT := 3
const SAFEHOUSE_NAMES: PackedStringArray = ["Courtyard garage", "Back-lot lock-up", "Loading dock"]


static func build_sim_data(def: MapDef) -> SimMapData:
	var hints := def.road_hints_path if def != null and not def.road_hints_path.is_empty() else ASSET_DIR + "/tokyo_road_hints.json"
	var data := SimMapData.from_hints("tokyo", hints)
	if data == null:
		return null
	data.title = "Tokyo"
	data.config = SimConfig.busy_city()
	var layout := _read_json(ASSET_DIR + "/tokyo_layout.json")
	var map := _read_json(ASSET_DIR + "/tokyo_map.json")
	var scale := float(layout.get("world_scale", map.get("recommended_world_scale", def.world_scale if def != null else 2.0)))
	var boxes: Array = (map.get("solid_boxes", []) as Array) + (layout.get("solid_boxes", []) as Array)
	for b: Variant in boxes:
		# [centre x, centre z, size x, size z, height] in source units.
		if typeof(b) != TYPE_ARRAY or (b as Array).size() < 5:
			continue
		var sx := float(b[2]) * scale
		var sz := float(b[3]) * scale
		var h := float(b[4]) * scale
		if h >= OCCLUDER_MIN_HEIGHT and minf(sx, sz) >= OCCLUDER_MIN_SIDE:
			data.add_occluder(Rect2(float(b[0]) * scale - sx * 0.5, float(b[1]) * scale - sz * 0.5, sx, sz), h)
	_add_safehouses(data, layout, scale)
	return data


# The courtyards of the blocks nearest the station crossing, spread apart:
# reached only through the gaps between buildings, where no car fits.
static func _add_safehouses(data: SimMapData, layout: Dictionary, scale: float) -> void:
	var kerb := float(layout.get("kerb_height", 0.085)) * scale
	var centres: Array[Vector3] = []
	for b: Variant in layout.get("blocks", []):
		if typeof(b) != TYPE_DICTIONARY:
			continue
		var r: Array = (b as Dictionary).get("rect", [])
		if r.size() < 4:
			continue
		var c := Vector3((float(r[0]) + float(r[2])) * 0.5 * scale, kerb, (float(r[1]) + float(r[3])) * 0.5 * scale)
		# A courtyard needs a block big enough to have one, and a free centre.
		if minf(float(r[2]) - float(r[0]), float(r[3]) - float(r[1])) * scale < 70.0:
			continue
		var free := true
		for i: int in data.occluder_rects.size():
			if data.occluder_rects[i].grow(SAFEHOUSE_RADIUS * 0.5).has_point(Vector2(c.x, c.z)):
				free = false
				break
		if free:
			centres.append(c)
	centres.sort_custom(func(a: Vector3, b: Vector3) -> bool: return a.length_squared() < b.length_squared())
	var picked: Array[Vector3] = []
	for c: Vector3 in centres:
		var ok := true
		for p: Vector3 in picked:
			if p.distance_to(c) < 300.0:
				ok = false
				break
		if ok:
			picked.append(c)
			data.add_safehouse(c, SAFEHOUSE_RADIUS, SAFEHOUSE_NAMES[(picked.size() - 1) % SAFEHOUSE_NAMES.size()])
			if picked.size() >= SAFEHOUSE_COUNT:
				break


static func _read_json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed if parsed is Dictionary else {}

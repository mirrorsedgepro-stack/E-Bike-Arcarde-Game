class_name WorldMaterials
extends RefCounted
## The shared Oran Park material set: ONE material per slot name for the whole
## map (textures/oran_park/materials/<slot>.tres). Chunk meshes reference
## materials by name only; the streamer replaces every surface material with
## the shared one, so 256 chunks never duplicate a material.
##
## preload_all() runs on the main thread before any chunk job starts; after
## that get_slot() only reads and is safe from worker threads. A slot whose
## .tres or textures are missing gets a flat-colour stand-in from
## materials.json (or a built-in table), with the same `surface` meta.

const FALLBACK := {
	"mat_road_asphalt": [Color(0.16, 0.16, 0.17), 0], "mat_road_asphalt_arterial": [Color(0.13, 0.13, 0.14), 0],
	"mat_kerb_concrete": [Color(0.62, 0.62, 0.60), 3], "mat_footpath_concrete": [Color(0.66, 0.65, 0.62), 3],
	"mat_roundabout_island": [Color(0.33, 0.42, 0.22), 8], "mat_bridge_deck": [Color(0.55, 0.55, 0.54), 3],
	"mat_road_marking": [Color(0.92, 0.92, 0.88), -1],
	"mat_wall_brick": [Color(0.62, 0.50, 0.42), -1], "mat_wall_render": [Color(0.86, 0.85, 0.82), -1],
	"mat_wall_commercial": [Color(0.72, 0.72, 0.70), -1], "mat_wall_industrial": [Color(0.66, 0.68, 0.70), -1],
	"mat_roof_colorbond": [Color(0.42, 0.45, 0.48), -1], "mat_roof_tile": [Color(0.40, 0.36, 0.34), -1],
	"mat_windows_trim": [Color(0.20, 0.24, 0.30), -1], "mat_foundation": [Color(0.55, 0.55, 0.53), -1],
	"mat_lod2_silhouette": [Color(0.75, 0.73, 0.70), -1],
}

static var _slots := {}               # slot name -> Material
static var _surface := {}             # slot name -> ebike::Surface id (road slots)
static var _dir := ""
static var fallback_slots: PackedStringArray = []


static func preload_all(material_dir: String) -> void:
	if _dir == material_dir and not _slots.is_empty():
		return
	_dir = material_dir
	_slots.clear()
	_surface.clear()
	fallback_slots.clear()
	for slot: String in FALLBACK:
		var path := material_dir.path_join(slot + ".tres")
		var mat: Material = null
		if ResourceLoader.exists(path):
			mat = load(path) as Material
		if mat == null:
			mat = _flat(slot)
			fallback_slots.append(slot)
		if mat.resource_name != slot:
			mat.resource_name = slot      # meshes are matched by material name, also after a swap
		_slots[slot] = mat
		if mat.has_meta(&"surface"):
			_surface[slot] = int(mat.get_meta(&"surface"))


static func _flat(slot: String) -> Material:
	var row: Array = FALLBACK[slot]
	var mat := StandardMaterial3D.new()
	mat.resource_name = slot
	mat.albedo_color = row[0]
	mat.roughness = 0.9
	if slot.begins_with("mat_wall") or slot.begins_with("mat_roof") or slot == "mat_foundation" or slot == "mat_lod2_silhouette":
		mat.vertex_color_use_as_albedo = true
	if int(row[1]) >= 0:
		mat.set_meta(&"surface", int(row[1]))
	return mat


## Shared material of a slot, or null for an unknown name.
static func get_slot(slot: String) -> Material:
	return _slots.get(slot)


## ebike::Surface of a road slot, -1 = no collision (markings, building slots).
static func surface_of(slot: String) -> int:
	return _surface.get(slot, -1)


static func slot_count() -> int:
	return _slots.size()

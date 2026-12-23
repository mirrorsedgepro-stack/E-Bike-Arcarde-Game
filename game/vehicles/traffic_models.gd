class_name TrafficModels
extends RefCounted
## Registry of traffic car models. Dimensions below are the fallback values
## (also used for the procedural fallback car, TrafficCarMesh); when a processed model is installed
## under res://assets/models/cars/<id>/ its json overrides them.
##
## Files come from scripts/models/process_user_models.sh cars and are NOT in
## the repository (third-party models, licence unconfirmed).

const CARS_DIR := "res://assets/models/cars"

## Paint colours traffic may pick from (sRGB).
const PAINTS: Array[Color] = [
	Color(0.85, 0.86, 0.87), Color(0.08, 0.08, 0.09), Color(0.42, 0.44, 0.46), Color(0.62, 0.08, 0.07),
	Color(0.10, 0.22, 0.45), Color(0.93, 0.93, 0.90), Color(0.20, 0.30, 0.24), Color(0.70, 0.62, 0.45),
]

const _MODELS := {
	"sedan_n": {"title": "Sedan", "kind": "sedan", "length": 4.71, "width": 1.83, "height": 1.44, "wheelbase": 2.72,
			"track": 1.56, "wheel_radius": 0.33, "mass": 1480.0, "weight": 3.0},
	"suv_fe": {"title": "SUV", "kind": "suv", "length": 4.82, "width": 1.90, "height": 1.78, "wheelbase": 2.81,
			"track": 1.76, "wheel_radius": 0.38, "mass": 1950.0, "weight": 2.0},
	"ute_cruz": {"title": "Ute", "kind": "ute", "length": 5.05, "width": 1.91, "height": 1.79, "wheelbase": 3.04,
			"track": 1.67, "wheel_radius": 0.38, "mass": 1870.0, "weight": 1.5},
}

const WHEEL_NODES: PackedStringArray = ["Wheel_FL", "Wheel_FR", "Wheel_RL", "Wheel_RR"]
const FRONT_WHEELS: PackedStringArray = ["Wheel_FL", "Wheel_FR"]
const MATERIAL_BODY := "CarBody"
const MATERIAL_HEAD := "LightHead"
const MATERIAL_TAIL := "LightTail"

static var _cache: Dictionary = {}
static var _assets_disabled := OS.get_cmdline_user_args().has("--no-car-models")


## Test / debug hook: true makes every model report "not installed" (the
## procedural fallback cars of TrafficCarMesh are drawn) without touching the
## files. The command line flag `--no-car-models` (after `--`) starts with it set.
static func set_assets_disabled(disabled: bool) -> void:
	_assets_disabled = disabled
	_cache.clear()


static func assets_disabled() -> bool:
	return _assets_disabled


static func ids() -> PackedStringArray:
	var out: PackedStringArray = []
	for key: String in _MODELS:
		out.append(key)
	out.sort()
	return out


static func is_installed(id: String) -> bool:
	if _assets_disabled:
		return false
	return ResourceLoader.exists(glb_path(id)) and FileAccess.file_exists("%s/%s/%s.json" % [CARS_DIR, id, id])


static func installed_ids() -> PackedStringArray:
	var out: PackedStringArray = []
	for id in ids():
		if is_installed(id):
			out.append(id)
	return out


static func glb_path(id: String) -> String:
	return "%s/%s/%s.glb" % [CARS_DIR, id, id]


## Dimensions, wheel positions, material and LOD names of one model. Keys:
## title, kind, length, width, height, wheelbase, track, wheel_radius, mass,
## weight (spawn weighting), installed, and - when installed - wheels
## {node: [x, y, z]}, lod_distances_m, collision {boxes}, paint_mask, tris.
static func get_model(id: String) -> Dictionary:
	if _cache.has(id):
		return _cache[id]
	var info: Dictionary = (_MODELS.get(id, {}) as Dictionary).duplicate(true)
	if info.is_empty():
		return info
	info["id"] = id
	info["installed"] = is_installed(id)
	if info["installed"]:
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string("%s/%s/%s.json" % [CARS_DIR, id, id]))
		if parsed is Dictionary:
			for key: String in parsed:
				if key != "title" and key != "report":
					info[key] = parsed[key]
	_cache[id] = info
	return info


## Weighted random model id (works without any model installed).
static func pick(rng: RandomNumberGenerator) -> String:
	var total := 0.0
	for id: String in _MODELS:
		total += float(_MODELS[id].weight)
	var roll := rng.randf() * total
	for id: String in _MODELS:
		roll -= float(_MODELS[id].weight)
		if roll <= 0.0:
			return id
	return "sedan_n"

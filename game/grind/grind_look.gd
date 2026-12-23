class_name GrindLook
extends RefCounted
## The three shared rail materials (one ShaderMaterial each, the same objects
## for every rail in the world: chunk meshes, hero spots, static rails) and the
## Arcade rail highlight that lives in them.
##
##   mat_rail_stainless        polished top stripe, roughness 0.15
##   mat_rail_painted_steel    scuffed top edge showing bare steel
##   mat_rail_waxed_concrete   dark glossy wax strip on the bevel

const SHADER := preload("res://grind/rail_surface.gdshader")
const SLOT_NAMES: Array[String] = ["mat_rail_stainless", "mat_rail_painted_steel", "mat_rail_waxed_concrete"]
const HIGHLIGHT_RANGE := 25.0

const _PARAMS := [
	{   # stainless / galvanised
		"base_color": Color(0.56, 0.58, 0.6), "wear_color": Color(0.9, 0.91, 0.93),
		"base_roughness": 0.42, "wear_roughness": 0.15, "base_metallic": 0.9, "wear_metallic": 1.0,
		"grain": 0.1, "grain_scale": 14.0, "edge_breakup": 0.25, "wear_specular": 0.6,
	},
	{   # painted steel: paint outside the strip, bare steel in it
		"base_color": Color(0.74, 0.77, 0.74), "wear_color": Color(0.42, 0.43, 0.45),
		"base_roughness": 0.55, "wear_roughness": 0.3, "base_metallic": 0.15, "wear_metallic": 0.95,
		"grain": 0.12, "grain_scale": 7.0, "edge_breakup": 0.75, "wear_specular": 0.6,
	},
	{   # waxed concrete: dark glossy wax strip
		"base_color": Color(0.63, 0.62, 0.59), "wear_color": Color(0.13, 0.12, 0.11),
		"base_roughness": 0.9, "wear_roughness": 0.2, "base_metallic": 0.0, "wear_metallic": 0.0,
		"grain": 0.14, "grain_scale": 5.0, "edge_breakup": 0.45, "wear_specular": 0.75,
	},
]

static var _mats: Array[ShaderMaterial] = []
static var _highlight := 0.0
static var _focus := Vector3(0.0, -10000.0, 0.0)


static func material(index: int) -> ShaderMaterial:
	_ensure()
	return _mats[clampi(index, 0, 2)]


static func material_for(material_type: StringName) -> ShaderMaterial:
	return material(GrindMaterials.index_of(material_type))


## The shared material for a glTF material name, or null when it is not a rail slot.
static func material_for_slot(slot: String) -> ShaderMaterial:
	var i := SLOT_NAMES.find(slot)
	return material(i) if i >= 0 else null


static func _ensure() -> void:
	if not _mats.is_empty():
		return
	for i in 3:
		var m := ShaderMaterial.new()
		m.shader = SHADER
		m.resource_name = SLOT_NAMES[i]
		var p: Dictionary = _PARAMS[i]
		for key: String in p:
			m.set_shader_parameter(key, p[key])
		m.set_shader_parameter(&"highlight_range", HIGHLIGHT_RANGE)
		_mats.append(m)


## Arcade rail highlight: strength 0..1 around `focus`. Cheap: only touches
## the three materials, and only when a value changed.
static func set_highlight(strength: float, focus: Vector3) -> void:
	_ensure()
	if absf(strength - _highlight) > 0.004:
		_highlight = strength
		for m in _mats:
			m.set_shader_parameter(&"highlight", strength)
	if strength > 0.0 and focus.distance_squared_to(_focus) > 0.01:
		_focus = focus
		for m in _mats:
			m.set_shader_parameter(&"focus", focus)


static func highlight_strength() -> float:
	return _highlight

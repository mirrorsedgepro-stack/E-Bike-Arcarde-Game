class_name PoliceLightbar
extends Node3D
## NSW Police LED lightbar: alternating red/blue HDR emissive strobes for a
## mesh material + cheap "projected" reflections on the road and buildings.
##
## Emissive : drives emission_energy_multiplier of a red and a blue
##            StandardMaterial3D (assign your lightbar materials, or let the
##            node build a placeholder bar). Energy > 1 so Glow/Bloom blooms.
## Reflection: no decals, no SSR - two shadowless, range-limited OmniLight3D
##            (one red, one blue) toggled with the strobe. On wet roads raise
##            `wetness`: energy, specular and range are boosted so the wet
##            asphalt and walls pick the flashes up.
##
## Material/light properties are only touched when the strobe STEP changes
## (~16 times a second), and nothing is allocated while running.

enum Pattern {
	OFF,
	ALTERNATE,       ## red, blue, red, blue
	DOUBLE_FLASH,    ## red-red, blue-blue (classic pursuit)
	TRIPLE_FLASH,    ## red x3, blue x3
	WIG_WAG,         ## slow alternate, long dwell (parked / scene control)
	ALL_FLASH,       ## both together
	STEADY,          ## both on, no strobe
}

const _RED := 1
const _BLUE := 2
## Step tables: one entry per STEP_TIME, bit 0 = red, bit 1 = blue.
const _STEPS: Array[Array] = [
	[0],
	[1, 1, 2, 2],
	[1, 0, 1, 0, 0, 2, 0, 2, 0, 0],
	[1, 0, 1, 0, 1, 0, 0, 2, 0, 2, 0, 2, 0, 0],
	[1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2],
	[3, 0, 3, 0, 0, 0],
	[3],
]
const STEP_TIME := 0.06

@export var pattern := Pattern.DOUBLE_FLASH:
	set(v):
		pattern = v
		_step = 0
		_clock = 0.0
		_dirty = true
@export var running := true

@export_group("Emissive")
## Materials whose emission is strobed. Leave empty for the placeholder bar.
@export var red_material: StandardMaterial3D
@export var blue_material: StandardMaterial3D
## Emission energy while lit (HDR; > 1 blooms).
@export var emissive_energy := 9.0
## Emission energy while dark (a faint lens tint reads better than black).
@export var emissive_off_energy := 0.03
@export var red_color := Color(1.0, 0.05, 0.03)
@export var blue_color := Color(0.05, 0.18, 1.0)
## Build a simple two-pod bar mesh when no materials are assigned.
@export var build_placeholder_mesh := true

@export_group("Projected reflection")
@export var projected_lights := true
@export var light_energy := 2.5
@export var light_range := 14.0
## Extra energy/range/specular multiplier at wetness = 1.
@export var wet_boost := 1.8
## 0 = dry road, 1 = soaked (set from the weather system).
@export_range(0.0, 1.0) var wetness := 0.0:
	set(v):
		wetness = clampf(v, 0.0, 1.0)
		_apply_wetness()
## Lights fade out between this distance and +20 m from the camera.
@export var light_cull_distance := 90.0
## Sideways offset of the two lights from the bar centre.
@export var light_spread := 0.45

## Current strobe bits (bit 0 red, bit 1 blue) for tests / audio sync.
var state_bits := 0

var _step := 0
var _clock := 0.0
var _dirty := true
var _red_light: OmniLight3D
var _blue_light: OmniLight3D


func _ready() -> void:
	if red_material == null or blue_material == null:
		_build_materials()
	if projected_lights:
		_red_light = _make_light("RedFlash", red_color, -light_spread)
		_blue_light = _make_light("BlueFlash", blue_color, light_spread)
		_apply_wetness()
	_apply(0)


func _process(delta: float) -> void:
	advance(delta)


func set_pattern(p: Pattern) -> void:
	pattern = p


func set_wetness(w: float) -> void:
	wetness = w


## Advances the strobe; public so it can be driven from a fixed clock or tests.
func advance(dt: float) -> void:
	if not running:
		if state_bits != 0 or _dirty:
			_apply(0)
		return
	var steps: Array = _STEPS[pattern]
	_clock += dt
	var changed := _dirty
	while _clock >= STEP_TIME:
		_clock -= STEP_TIME
		_step += 1
		changed = true
	if not changed:
		return
	_step %= steps.size()
	var bits: int = steps[_step]
	if bits != state_bits or _dirty:
		_apply(bits)


func _apply(bits: int) -> void:
	_dirty = false
	state_bits = bits
	var red_on := (bits & _RED) != 0
	var blue_on := (bits & _BLUE) != 0
	if red_material != null:
		red_material.emission_energy_multiplier = emissive_energy if red_on else emissive_off_energy
	if blue_material != null:
		blue_material.emission_energy_multiplier = emissive_energy if blue_on else emissive_off_energy
	if _red_light != null:
		_red_light.visible = red_on
		_blue_light.visible = blue_on


func _apply_wetness() -> void:
	if _red_light == null:
		return
	var boost := lerpf(1.0, wet_boost, wetness)
	for l: OmniLight3D in [_red_light, _blue_light]:
		l.light_energy = light_energy * boost
		l.omni_range = light_range * lerpf(1.0, 1.25, wetness)
		# Wet asphalt is a mirror: lean on the specular lobe for the streaks.
		l.light_specular = lerpf(0.5, 2.0, wetness)


func _make_light(light_name: String, color: Color, x: float) -> OmniLight3D:
	var l := OmniLight3D.new()
	l.name = light_name
	l.light_color = color
	l.shadow_enabled = false
	l.omni_attenuation = 1.2
	l.position = Vector3(x, 0.15, 0.0)
	l.distance_fade_enabled = true
	l.distance_fade_begin = light_cull_distance
	l.distance_fade_length = 20.0
	l.visible = false
	add_child(l)
	return l


func _build_materials() -> void:
	red_material = _emissive(red_color)
	blue_material = _emissive(blue_color)
	if not build_placeholder_mesh:
		return
	var pods: Array[StandardMaterial3D] = [red_material, blue_material]
	for i: int in 2:
		var box := BoxMesh.new()
		box.size = Vector3(0.42, 0.07, 0.22)
		box.material = pods[i]
		var mi := MeshInstance3D.new()
		mi.name = "PodRed" if i == 0 else "PodBlue"
		mi.mesh = box
		mi.position = Vector3(-0.23 if i == 0 else 0.23, 0.0, 0.0)
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		add_child(mi)


func _emissive(color: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color.darkened(0.6)
	m.roughness = 0.25
	m.emission_enabled = true
	m.emission = color
	m.emission_energy_multiplier = emissive_off_energy
	return m

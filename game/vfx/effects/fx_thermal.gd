class_name VfxFxThermal
extends VfxEffect
## Electric powertrain thermal VFX (overloaded DIY hub motors / controllers).
## Stage 1 : motor_temp_norm > 0.9 -> heat-haze distortion quad near the motor
##           (screen-reading shader; gated by director.enable_heat_haze).
## Stage 2 : thermal_derate < 1 that persists (throttling ignored) -> thin
##           electrical smoke wisps.

const TEMP_THRESHOLD := 0.9
## Seconds of continuous derating before smoke starts / reaches full strength.
const SMOKE_DELAY := 2.0
const SMOKE_RAMP := 4.0
const _SHADER := preload("res://vfx/shaders/heat_haze.gdshader")

## 0..1 heat-haze strength (also useful for HUD warnings / audio).
var haze_strength := 0.0
## 0..1 smoke strength.
var smoke_strength := 0.0
## Seconds the motor has been derating while hot.
var derate_time := 0.0

var haze_quad: MeshInstance3D

var _smoke := 0
var _pm: ParticleProcessMaterial
var _haze_material: ShaderMaterial
var _haze_applied := -1.0


func build(textures: VfxTextureSet) -> void:
	fx_name = &"thermal"
	priority = 30
	cull_range = 40.0

	_pm = base_process(12.0, 0.25, 0.6, Vector3(0.0, 0.5, 0.0))
	_pm.scale_min = 0.6
	_pm.scale_max = 1.0
	_pm.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.25), Vector2(1.0, 1.0)]))
	_pm.color = Color(0.55, 0.56, 0.6, 1.0)
	_pm.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.15, 1.0]),
			PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.35), Color(1, 1, 1, 0.0)]))
	_pm.angle_min = -180.0
	_pm.angle_max = 180.0
	_pm.angular_velocity_min = -40.0
	_pm.angular_velocity_max = 40.0
	play_flipbook(_pm)
	_smoke = add_layer("MotorSmokeWisps", 20, 1.6, _pm,
			billboard_material(textures.get_smoke(), textures.soft_frames, MODE_SOFT),
			Vector2(0.35, 0.5), 2.0, 4.0)

	_haze_material = ShaderMaterial.new()
	_haze_material.shader = _SHADER
	var quad := QuadMesh.new()
	quad.size = Vector2(0.55, 0.7)
	quad.material = _haze_material
	haze_quad = MeshInstance3D.new()
	haze_quad.name = "MotorHeatHaze"
	haze_quad.top_level = true
	haze_quad.mesh = quad
	haze_quad.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	haze_quad.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	haze_quad.visible = false
	add_child(haze_quad)


func update(s: VfxBikeState, dt: float) -> void:
	var hot := s.motor_temp_norm > TEMP_THRESHOLD
	haze_strength = clampf((s.motor_temp_norm - TEMP_THRESHOLD) / (1.0 - TEMP_THRESHOLD), 0.0, 1.0) if hot else 0.0
	if hot and s.thermal_derate < 0.999:
		derate_time += dt
	else:
		derate_time = maxf(0.0, derate_time - dt * 2.0)
	smoke_strength = clampf((derate_time - SMOKE_DELAY) / SMOKE_RAMP, 0.0, 1.0)
	intensity = maxf(haze_strength, smoke_strength)
	want[_smoke] = smoke_strength

	if intensity <= 0.0:
		_hide_haze()
		return
	var motor := director.motor_position(s)
	if smoke_strength > 0.0:
		emitters[_smoke].global_position = motor
		_pm.direction = Vector3.UP

	if haze_strength > 0.02 and director.enable_heat_haze:
		haze_quad.global_position = motor + Vector3(0.0, 0.3, 0.0)
		if absf(haze_strength - _haze_applied) > 0.02:
			_haze_applied = haze_strength
			_haze_material.set_shader_parameter(&"strength", haze_strength)
		if not haze_quad.visible:
			haze_quad.visible = true
	else:
		_hide_haze()


func silence() -> void:
	super()
	haze_strength = 0.0
	smoke_strength = 0.0
	_hide_haze()


func _hide_haze() -> void:
	if haze_quad.visible:
		haze_quad.visible = false

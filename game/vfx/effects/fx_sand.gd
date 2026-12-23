class_name VfxFxSand
extends VfxEffect
## Bondi sand spray: a wide, flat golden fan from the rear tyre on deep sand.
## Layers : tiny alpha-clipped grains (opaque pass, lots of them, cheap) + one
##          small soft golden haze sheet.
## Trigger: rear wheel grounded on Sand, scaled by slip, sinkage and speed.

var _grains := 0
var _haze := 0
var _pm_grains: ParticleProcessMaterial
var _pm_haze: ParticleProcessMaterial
var _throw := -1.0
var _tint := Color(0, 0, 0, 0)


func build(textures: VfxTextureSet) -> void:
	fx_name = &"sand"
	priority = 55
	cull_range = 100.0

	_pm_grains = base_process(58.0, 2.0, 6.0, Vector3(0.0, -9.81, 0.0))
	_pm_grains.flatness = 0.72          # wide sideways, shallow vertically = fan
	_pm_grains.scale_min = 0.5
	_pm_grains.scale_max = 1.3
	_pm_grains.damping_min = 0.8
	_pm_grains.damping_max = 2.2
	_pm_grains.angle_min = -180.0
	_pm_grains.angle_max = 180.0
	random_atlas_frame(_pm_grains)
	_grains = add_layer("SandGrains", 360, 0.9, _pm_grains,
			billboard_material(textures.get_chips(), textures.clip_frames, MODE_CLIP, true),
			Vector2(0.045, 0.045), 11.0, 5.0)

	_pm_haze = base_process(50.0, 0.8, 2.5, Vector3(0.0, -0.6, 0.0))
	_pm_haze.flatness = 0.6
	_pm_haze.scale_min = 0.8
	_pm_haze.scale_max = 1.3
	_pm_haze.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.3), Vector2(1.0, 1.0)]))
	_pm_haze.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.2, 1.0]),
			PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.4), Color(1, 1, 1, 0.0)]))
	_pm_haze.damping_min = 1.5
	_pm_haze.damping_max = 2.5
	play_flipbook(_pm_haze)
	_haze = add_layer("SandHaze", 24, 1.0, _pm_haze,
			billboard_material(textures.get_dust(), textures.soft_frames, MODE_SOFT),
			Vector2(1.2, 0.8), 3.0, 4.0)


func update(s: VfxBikeState, _dt: float) -> void:
	if not s.grounded[VfxBikeState.REAR] or s.surface[VfxBikeState.REAR] != VfxSurface.SAND:
		intensity = 0.0
		want[_grains] = 0.0
		want[_haze] = 0.0
		return
	var slip_k := smoothstep(0.06, 0.5, absf(s.slip_ratio[VfxBikeState.REAR]))
	var plough_k := 0.35 * smoothstep(2.0, 12.0, s.speed) \
			+ clampf(s.sinkage[VfxBikeState.REAR] * 6.0, 0.0, 0.3)
	var k := clampf(maxf(slip_k, plough_k), 0.0, 1.0)
	intensity = k
	want[_grains] = k
	want[_haze] = k * 0.8
	if k <= 0.0:
		return

	var p := s.contact_point[VfxBikeState.REAR]
	emitters[_grains].global_position = p
	emitters[_haze].global_position = p + s.contact_normal[VfxBikeState.REAR] * 0.25
	var dir := s.throw_direction(VfxBikeState.REAR, 0.5)
	_pm_grains.direction = dir
	_pm_haze.direction = dir
	var v := clampf(maxf(absf(s.surface_speed[VfxBikeState.REAR]), s.speed) * 0.42, 2.0, 10.0)
	if absf(v - _throw) > 0.3:
		_throw = v
		_pm_grains.initial_velocity_min = v * 0.4
		_pm_grains.initial_velocity_max = v
	var tint := director.terrain_tint(VfxSurface.SAND)
	if not tint.is_equal_approx(_tint):
		_tint = tint
		_pm_grains.color = tint
		_pm_haze.color = tint.lightened(0.1)

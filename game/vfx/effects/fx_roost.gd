class_name VfxFxRoost
extends VfxEffect
## High-torque dirt roost (MX and bush trails).
## Trigger : rear wheel grounded on Hardpack / Gravel (dust only) / Mud / Grass
##           with rear_slip_ratio > 0.15.
## Scale   : wheel torque (1 kW hub = light dust ... 60 kW = heavy arc) and tyre
##           tread speed, which also sets the throw velocity.
## Layers  : alpha-clipped clods with gravity (opaque pass) + one small soft
##           4x4 dust-plume flipbook tinted by the terrain colour.

const SLIP_THRESHOLD := 0.15
## Rear wheel torque (N m) mapped to 0..1 roost weight: ~60 N m is a 1 kW hub
## bike, ~900 N m the 60 kW MX class.
const TORQUE_LIGHT := 40.0
const TORQUE_HEAVY := 850.0

var _clods := 0
var _dust := 0
var _pm_clods: ParticleProcessMaterial
var _pm_dust: ParticleProcessMaterial
var _tint := Color(0, 0, 0, 0)
var _throw := -1.0


func build(textures: VfxTextureSet) -> void:
	fx_name = &"roost"
	priority = 80
	cull_range = 120.0

	_pm_clods = base_process(16.0, 3.0, 7.0, Vector3(0.0, -9.81, 0.0))
	_pm_clods.scale_min = 0.5
	_pm_clods.scale_max = 1.6
	_pm_clods.angle_min = -180.0
	_pm_clods.angle_max = 180.0
	_pm_clods.angular_velocity_min = -360.0
	_pm_clods.angular_velocity_max = 360.0
	_pm_clods.damping_min = 0.2
	_pm_clods.damping_max = 0.8
	random_atlas_frame(_pm_clods)
	_clods = add_layer("RoostClods", 320, 1.1, _pm_clods,
			billboard_material(textures.get_clods(), textures.clip_frames, MODE_CLIP, true),
			Vector2(0.075, 0.075), 16.0, 9.0)

	_pm_dust = base_process(28.0, 1.0, 3.0, Vector3(0.0, 0.4, 0.0))
	_pm_dust.scale_min = 0.8
	_pm_dust.scale_max = 1.3
	_pm_dust.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.25), Vector2(0.35, 0.8), Vector2(1.0, 1.0)]))
	_pm_dust.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.15, 1.0]),
			PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.55), Color(1, 1, 1, 0.0)]))
	_pm_dust.damping_min = 1.5
	_pm_dust.damping_max = 3.0
	_pm_dust.angle_min = -180.0
	_pm_dust.angle_max = 180.0
	play_flipbook(_pm_dust)
	_dust = add_layer("RoostDust", 48, 1.4, _pm_dust,
			billboard_material(textures.get_dust(), textures.soft_frames, MODE_SOFT),
			Vector2(1.3, 1.3), 4.0, 5.0)


func update(s: VfxBikeState, _dt: float) -> void:
	var surf := s.surface[VfxBikeState.REAR]
	var slip := s.slip_ratio[VfxBikeState.REAR]
	if not s.grounded[VfxBikeState.REAR] or slip <= SLIP_THRESHOLD \
			or not VfxSurface.in_mask(surf, VfxSurface.ROOST_MASK):
		intensity = 0.0
		want[_clods] = 0.0
		want[_dust] = 0.0
		return

	var tread := absf(s.surface_speed[VfxBikeState.REAR])
	var torque_k := smoothstep(TORQUE_LIGHT, TORQUE_HEAVY, absf(s.wheel_torque))
	var slip_k := smoothstep(SLIP_THRESHOLD, 0.7, slip)
	var speed_k := clampf(tread / 14.0, 0.0, 1.0)
	# Light dust floor for a 1 kW bike, heavy arc only with real torque + speed.
	var k := (0.1 + 0.9 * torque_k) * (0.35 + 0.65 * slip_k) * (0.3 + 0.7 * speed_k)
	k = clampf(k * VfxSurface.ROOST_AMOUNT[surf], 0.03, 1.0)
	intensity = k
	want[_clods] = k * VfxSurface.CLOD_SHARE[surf]
	want[_dust] = clampf(0.25 + k, 0.0, 1.0) * VfxSurface.DUST_SHARE[surf]

	var p := s.contact_point[VfxBikeState.REAR]
	emitters[_clods].global_position = p
	emitters[_dust].global_position = p + s.contact_normal[VfxBikeState.REAR] * 0.3   # keep sprites out of the ground (no depth-fade pass)
	var dir := s.throw_direction(VfxBikeState.REAR, 0.8)
	_pm_clods.direction = dir
	_pm_dust.direction = dir

	# Clods leave at roughly half the tread speed.
	var v := clampf(tread * 0.5, 2.5, 15.0)
	if absf(v - _throw) > 0.3:
		_throw = v
		_pm_clods.initial_velocity_min = v * 0.45
		_pm_clods.initial_velocity_max = v
		_pm_dust.initial_velocity_min = v * 0.1
		_pm_dust.initial_velocity_max = v * 0.3

	var tint := director.terrain_tint(surf)
	if not tint.is_equal_approx(_tint):
		_tint = tint
		_pm_clods.color = tint.darkened(0.25)
		_pm_dust.color = tint.lightened(0.15)

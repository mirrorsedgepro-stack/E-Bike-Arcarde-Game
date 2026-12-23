class_name VfxFxRoost
extends VfxEffect
## High-torque dirt roost (MX and bush trails).
## Trigger : rear wheel grounded on Hardpack / Gravel (dust only) / Mud / Grass
##           with rear_slip_ratio > 0.15.
## Also    : the same surfaces with the rear wheel braked into a slide
##           (slip below -0.15 or locked) or the bike drifting: a low dust
##           cloud with few clods, scaled by road speed instead of torque. And
##           a tail dragged over loose ground (no sparks there) raises the dust
##           layer at the tail.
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
	var on_dirt := s.grounded[VfxBikeState.REAR] and VfxSurface.in_mask(surf, VfxSurface.ROOST_MASK)
	if not on_dirt or slip <= SLIP_THRESHOLD:
		var slide := _slide_dust(s, surf) if on_dirt else 0.0
		if slide <= 0.0 and _scrape_dust(s):
			return
		intensity = slide
		want[_clods] = slide * 0.35 * VfxSurface.CLOD_SHARE[surf] if slide > 0.0 else 0.0
		want[_dust] = clampf(0.2 + slide, 0.0, 1.0) * maxf(VfxSurface.DUST_SHARE[surf], 0.25) if slide > 0.0 else 0.0
		if slide > 0.0:
			_place(s, surf, clampf(s.speed * 0.35, 2.0, 8.0), 0.45)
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

	# Clods leave at roughly half the tread speed.
	_place(s, surf, clampf(tread * 0.5, 2.5, 15.0), 0.8)


const BRAKE_SLIP := 0.15
const DRIFT_THRESHOLD := deg_to_rad(12.0)
const SCRAPE_SPEED := 2.0

# Rear wheel sliding without drive (brake slide, drift) on a roost surface: 0..0.6.
func _slide_dust(s: VfxBikeState, surf: int) -> float:
	if s.speed < 2.0:
		return 0.0
	var k := 0.0
	var slip := -s.slip_ratio[VfxBikeState.REAR]
	if slip > BRAKE_SLIP or s.locked[VfxBikeState.REAR]:
		k = 0.3 + 0.7 * smoothstep(BRAKE_SLIP, 0.8, maxf(slip, 0.5 if s.locked[VfxBikeState.REAR] else 0.0))
	if absf(s.drift_angle) > DRIFT_THRESHOLD and s.speed > 3.0:
		k = maxf(k, 0.3 + 0.7 * smoothstep(DRIFT_THRESHOLD, deg_to_rad(40.0), absf(s.drift_angle)))
	return k * 0.6 * smoothstep(2.0, 14.0, s.speed) * maxf(VfxSurface.ROOST_AMOUNT[surf], 0.4)


# A dragging tail on loose ground: the dust layer at the tail. True when it took the emitters.
func _scrape_dust(s: VfxBikeState) -> bool:
	if not s.tail_contact or s.tail_scrape_speed <= SCRAPE_SPEED \
			or not VfxSurface.in_mask(s.tail_surface, VfxSurface.SCRAPE_DUST_MASK):
		return false
	var k := clampf(0.2 + 0.5 * (s.tail_scrape_speed - SCRAPE_SPEED) / 10.0, 0.0, 0.7)
	intensity = k
	want[_clods] = 0.0
	want[_dust] = k
	var n := s.contact_normal[VfxBikeState.REAR]
	emitters[_dust].global_position = director.tail_position(s) + n * 0.3
	_pm_dust.direction = (-s.forward + n * 0.5).normalized()
	_set_tint(s.tail_surface)
	return true


func _set_tint(surf: int) -> void:
	var tint := director.terrain_tint(surf)
	if not tint.is_equal_approx(_tint):
		_tint = tint
		_pm_clods.color = tint.darkened(0.25)
		_pm_dust.color = tint.lightened(0.15)


func _place(s: VfxBikeState, surf: int, v: float, up_bias: float) -> void:
	var p := s.contact_point[VfxBikeState.REAR]
	emitters[_clods].global_position = p
	emitters[_dust].global_position = p + s.contact_normal[VfxBikeState.REAR] * 0.3   # keep sprites out of the ground (no depth-fade pass)
	var dir := s.throw_direction(VfxBikeState.REAR, up_bias)
	_pm_clods.direction = dir
	_pm_dust.direction = dir
	if absf(v - _throw) > 0.3:
		_throw = v
		_pm_clods.initial_velocity_min = v * 0.45
		_pm_clods.initial_velocity_max = v
		_pm_dust.initial_velocity_min = v * 0.1
		_pm_dust.initial_velocity_max = v * 0.3

	_set_tint(surf)

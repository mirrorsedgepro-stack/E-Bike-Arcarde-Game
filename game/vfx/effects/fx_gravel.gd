class_name VfxFxGravel
extends VfxEffect
## Gravel kick-up: alpha-clipped stone chips that bounce off the ground through
## the director's shared GPUParticlesCollisionBox3D ground slab (rigid
## collision). The accompanying light dust comes from VfxFxRoost.
## Trigger : rear wheel grounded on Gravel, wheelspin/braking slip or speed.

var _chips := 0
var _pm: ParticleProcessMaterial
var _throw := -1.0
var _tint := Color(0, 0, 0, 0)


func build(textures: VfxTextureSet) -> void:
	fx_name = &"gravel"
	priority = 50
	cull_range = 70.0

	_pm = base_process(24.0, 2.0, 6.0, Vector3(0.0, -9.81, 0.0))
	_pm.scale_min = 0.5
	_pm.scale_max = 1.5
	_pm.angle_min = -180.0
	_pm.angle_max = 180.0
	_pm.angular_velocity_min = -540.0
	_pm.angular_velocity_max = 540.0
	_pm.collision_mode = ParticleProcessMaterial.COLLISION_RIGID
	_pm.collision_bounce = 0.42
	_pm.collision_friction = 0.25
	random_atlas_frame(_pm)
	_chips = add_layer("GravelChips", 140, 1.2, _pm,
			billboard_material(textures.get_chips(), textures.clip_frames, MODE_CLIP, true),
			Vector2(0.04, 0.04), 12.0, 6.0)


func update(s: VfxBikeState, _dt: float) -> void:
	if not s.grounded[VfxBikeState.REAR] or s.surface[VfxBikeState.REAR] != VfxSurface.GRAVEL:
		intensity = 0.0
		want[_chips] = 0.0
		return
	var slip_k := smoothstep(0.08, 0.5, absf(s.slip_ratio[VfxBikeState.REAR]))
	var roll_k := 0.3 * smoothstep(3.0, 16.0, s.speed)
	var k := maxf(slip_k, roll_k)
	intensity = k
	want[_chips] = k
	if k <= 0.0:
		return

	emitters[_chips].global_position = s.contact_point[VfxBikeState.REAR] \
			+ s.contact_normal[VfxBikeState.REAR] * 0.04
	_pm.direction = s.throw_direction(VfxBikeState.REAR, 0.55)
	director.place_ground_collider(s.contact_point[VfxBikeState.REAR], s.contact_normal[VfxBikeState.REAR])

	var v := clampf(maxf(absf(s.surface_speed[VfxBikeState.REAR]), s.speed) * 0.4, 2.0, 11.0)
	if absf(v - _throw) > 0.3:
		_throw = v
		_pm.initial_velocity_min = v * 0.35
		_pm.initial_velocity_max = v
	var tint := director.terrain_tint(VfxSurface.GRAVEL)
	if not tint.is_equal_approx(_tint):
		_tint = tint
		_pm.color = tint

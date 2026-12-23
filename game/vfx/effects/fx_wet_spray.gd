class_name VfxFxWetSpray
extends VfxEffect
## Wet-asphalt rooster tail and mist.
## Trigger : per wheel, grounded on a wet-flagged surface with tyre tread speed
##           above 15 km/h.
## Layers  : small additive droplet cones from both tyres + a low, lingering
##           soft mist trail behind the rear wheel.
## Output  : `lens_droplets` 0..1 for the screen-space lens effect, raised only
##           while game code flags `director.following_vehicle_spray`.

const SPEED_THRESHOLD := 15.0 / 3.6

## Smoothed 0..1 drive for VfxLensDroplets.
var lens_droplets := 0.0

var _drops: Array[int] = [0, 0]
var _mist := 0
var _pm_drops: Array[ParticleProcessMaterial] = []
var _pm_mist: ParticleProcessMaterial
var _throw := PackedFloat32Array([-1.0, -1.0])


func build(textures: VfxTextureSet) -> void:
	fx_name = &"wet_spray"
	priority = 60
	cull_range = 90.0

	var drop_mat := billboard_material(textures.get_droplet(), 1, MODE_ADD)
	drop_mat.albedo_color = Color(0.75, 0.82, 0.9, 0.55)
	var amounts: Array[int] = [160, 220]
	var names: Array[String] = ["SprayFront", "SprayRear"]
	for i: int in 2:
		var pm := base_process(14.0 if i == VfxBikeState.REAR else 32.0, 2.0, 6.0, Vector3(0.0, -9.81, 0.0))
		pm.scale_min = 0.6
		pm.scale_max = 1.4
		pm.damping_min = 0.5
		pm.damping_max = 1.5
		pm.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.7, 1.0]),
				PackedColorArray([Color(1, 1, 1, 1), Color(1, 1, 1, 0.8), Color(1, 1, 1, 0.0)]))
		_pm_drops.append(pm)
		_drops[i] = add_layer(names[i], amounts[i], 0.65, pm, drop_mat, Vector2(0.035, 0.035), 9.0, 5.0)

	_pm_mist = base_process(40.0, 0.3, 1.2, Vector3(0.0, 0.15, 0.0))
	_pm_mist.scale_min = 0.8
	_pm_mist.scale_max = 1.4
	_pm_mist.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.3), Vector2(1.0, 1.0)]))
	_pm_mist.color = Color(0.8, 0.84, 0.88, 1.0)
	_pm_mist.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.2, 1.0]),
			PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.22), Color(1, 1, 1, 0.0)]))
	_pm_mist.damping_min = 0.5
	_pm_mist.damping_max = 1.0
	_pm_mist.angle_min = -180.0
	_pm_mist.angle_max = 180.0
	play_flipbook(_pm_mist)
	_mist = add_layer("SprayMist", 40, 2.0, _pm_mist,
			billboard_material(textures.get_mist(), textures.soft_frames, MODE_SOFT),
			Vector2(1.6, 1.0), 2.0, 4.0)


func update(s: VfxBikeState, dt: float) -> void:
	var strongest := 0.0
	for i: int in 2:
		var tread := absf(s.surface_speed[i])
		if not s.grounded[i] or not s.wet[i] or tread <= SPEED_THRESHOLD:
			want[_drops[i]] = 0.0
			continue
		var k := clampf(0.2 + 0.8 * (tread - SPEED_THRESHOLD) / 14.0, 0.0, 1.0)
		want[_drops[i]] = k
		strongest = maxf(strongest, k)
		var pm := _pm_drops[i]
		emitters[_drops[i]].global_position = s.contact_point[i]
		# Rear: classic rooster tail up the back. Front: low, wide bow spray.
		pm.direction = s.throw_direction(i, 1.1 if i == VfxBikeState.REAR else 0.35)
		var v := clampf(tread * 0.38, 2.0, 9.0)
		if absf(v - _throw[i]) > 0.3:
			_throw[i] = v
			pm.initial_velocity_min = v * 0.4
			pm.initial_velocity_max = v
	intensity = strongest

	var rear_k := want[_drops[VfxBikeState.REAR]]
	want[_mist] = rear_k
	if rear_k > 0.0:
		emitters[_mist].global_position = s.contact_point[VfxBikeState.REAR] \
				+ s.contact_normal[VfxBikeState.REAR] * 0.25
		_pm_mist.direction = s.throw_direction(VfxBikeState.REAR, 0.4)

	_update_lens(s, dt)


func silence() -> void:
	super()
	lens_droplets = move_toward(lens_droplets, 0.0, 0.05)


func _update_lens(s: VfxBikeState, dt: float) -> void:
	# Lens droplets come from OTHER vehicles' spray (traffic / police ahead);
	# game code raises the flag, we only gate it on the road actually being wet.
	var target := 0.0
	if director.following_vehicle_spray:
		var road_wet := s.wet[0] or s.wet[1] or director.rain > 0.05
		if road_wet:
			target = clampf(s.speed / 12.0, 0.25, 1.0) * director.following_spray_amount
	target = maxf(target, director.rain * 0.25)
	# Builds quickly, clears slowly (wind has to blow the drops off).
	var rate := 1.6 if target > lens_droplets else 0.35
	lens_droplets = move_toward(lens_droplets, clampf(target, 0.0, 1.0), rate * dt)

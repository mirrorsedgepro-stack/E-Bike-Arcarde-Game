class_name VfxFxLanding
extends VfxEffect
## Hard landing / scrub impact burst.
## Trigger : first frame a wheel is grounded after a flight (> MIN_AIR_TIME),
##           strength from landing_impact and the suspension compression
##           velocity spike. Fires exactly once per touchdown.
## Layers  : one-shot radial ring of alpha-clipped debris + a small soft dust
##           ring, tinted by the landing surface.
## Signal  : director.landing_burst(strength, clean). `clean` = low lateral
##           slip at touchdown (wheels pointing where the bike travels).
##           A clean landing gets a crisp, fast, wide ring; a sideways/flat one
##           gets a slower, dirtier cloud.

const MIN_AIR_TIME := 0.12
const MIN_STRENGTH := 0.12
## Closing speed (m/s) that maps to a full-strength burst.
const FULL_IMPACT := 7.0
const CLEAN_SLIP_ANGLE := deg_to_rad(9.0)
const CLEAN_DRIFT_ANGLE := deg_to_rad(10.0)

## Bursts fired since start (tests / stats).
var burst_count := 0
var last_strength := 0.0
var last_clean := false

var _debris := 0
var _dust := 0
var _pm_debris: ParticleProcessMaterial
var _pm_dust: ParticleProcessMaterial
var _air := 0.0
var _show := 0.0


func build(textures: VfxTextureSet) -> void:
	fx_name = &"landing"
	priority = 65
	cull_range = 100.0

	_pm_debris = base_process(25.0, 0.8, 2.6, Vector3(0.0, -9.81, 0.0))
	_pm_debris.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_RING
	_pm_debris.emission_ring_axis = Vector3.UP
	_pm_debris.emission_ring_radius = 0.3
	_pm_debris.emission_ring_inner_radius = 0.15
	_pm_debris.emission_ring_height = 0.02
	_pm_debris.radial_velocity_min = 2.0
	_pm_debris.radial_velocity_max = 5.0
	_pm_debris.scale_min = 0.5
	_pm_debris.scale_max = 1.5
	_pm_debris.angle_min = -180.0
	_pm_debris.angle_max = 180.0
	random_atlas_frame(_pm_debris)
	_debris = add_layer("LandingDebris", 96, 0.8, _pm_debris,
			billboard_material(textures.get_clods(), textures.clip_frames, MODE_CLIP, true),
			Vector2(0.05, 0.05), 8.0, 4.0)

	_pm_dust = base_process(20.0, 0.1, 0.5, Vector3(0.0, 0.2, 0.0))
	_pm_dust.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_RING
	_pm_dust.emission_ring_axis = Vector3.UP
	_pm_dust.emission_ring_radius = 0.45
	_pm_dust.emission_ring_inner_radius = 0.3
	_pm_dust.emission_ring_height = 0.05
	_pm_dust.radial_velocity_min = 1.5
	_pm_dust.radial_velocity_max = 3.0
	_pm_dust.damping_min = 1.5
	_pm_dust.damping_max = 2.5
	_pm_dust.scale_min = 0.8
	_pm_dust.scale_max = 1.3
	_pm_dust.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.3), Vector2(1.0, 1.0)]))
	_pm_dust.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.1, 1.0]),
			PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.5), Color(1, 1, 1, 0.0)]))
	_pm_dust.angle_min = -180.0
	_pm_dust.angle_max = 180.0
	play_flipbook(_pm_dust)
	_dust = add_layer("LandingDust", 32, 1.1, _pm_dust,
			billboard_material(textures.get_dust(), textures.soft_frames, MODE_SOFT),
			Vector2(1.1, 1.1), 4.0, 4.0)

	for e: GPUParticles3D in emitters:
		e.one_shot = true
		e.explosiveness = 1.0


func update(s: VfxBikeState, dt: float) -> void:
	_show = maxf(0.0, _show - dt * 2.0)
	intensity = _show
	if s.airborne:
		_air = maxf(_air + dt, s.air_time)
		return
	if _air < MIN_AIR_TIME:
		_air = 0.0
		return
	_air = 0.0          # consume the flight: one burst per touchdown
	_fire(s)


## Culled / no telemetry: keep tracking nothing, never fire a stale burst.
func silence() -> void:
	intensity = 0.0
	_air = 0.0


## One-shot layers are driven by _fire(), not by the continuous grant.
func apply_grant(_grant: float) -> void:
	pass


func demand() -> float:
	return 0.0


## one_shot emitters only clear `emitting` once the renderer has finished the
## cycle; count them by the budget's burst window instead.
func active_emitter_count() -> int:
	return emitters.size() if slot != null and slot.burst > 0.0 else 0


func _fire(s: VfxBikeState) -> void:
	var wheel := VfxBikeState.REAR if s.grounded[VfxBikeState.REAR] else VfxBikeState.FRONT
	var closing := maxf(s.landing_impact, maxf(s.susp_velocity[0], s.susp_velocity[1]))
	var strength := clampf(closing / FULL_IMPACT, 0.0, 1.0)
	if strength < MIN_STRENGTH:
		return
	var lateral := 0.0
	for i: int in 2:
		if s.grounded[i]:
			lateral = maxf(lateral, absf(s.slip_angle[i]))
	var clean := lateral < CLEAN_SLIP_ANGLE and absf(s.drift_angle) < CLEAN_DRIFT_ANGLE and not s.crashed

	burst_count += 1
	last_strength = strength
	last_clean = clean
	_show = strength
	intensity = strength
	director.landing_burst.emit(strength, clean)

	var total := float(total_amount())
	var granted := director.budget.request_burst(slot, total * strength)
	if granted < 4.0:
		return
	var ratio := clampf(granted / total, 0.05, 1.0)
	var surf := s.surface[wheel]
	var tint := director.terrain_tint(surf)
	var n := s.contact_normal[wheel]
	var p := s.contact_point[wheel] + n * 0.05
	# Clean: crisp fast ring. Sloppy: slow, lumpy cloud.
	var ring := (3.0 + 5.0 * strength) * (1.25 if clean else 0.7)
	_pm_debris.radial_velocity_min = ring * 0.5
	_pm_debris.radial_velocity_max = ring
	_pm_debris.color = tint.darkened(0.2)
	_pm_dust.radial_velocity_min = ring * 0.3
	_pm_dust.radial_velocity_max = ring * 0.55
	_pm_dust.color = tint.lightened(0.2 if clean else 0.0)
	var ring_basis := Basis(Quaternion(Vector3.UP, n)) if n.dot(Vector3.UP) < 0.999 else Basis.IDENTITY
	emitters[_debris].global_transform = Transform3D(ring_basis, p)
	# Soft sprites start above the ground so they do not clip into it (there is
	# deliberately no depth-fade pass on the iGPU).
	emitters[_dust].global_transform = Transform3D(ring_basis, p + n * 0.3)
	for e: GPUParticles3D in emitters:
		e.amount_ratio = ratio
		e.restart()
		e.emitting = true

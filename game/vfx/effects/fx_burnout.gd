class_name VfxFxBurnout
extends VfxEffect
## Asphalt burnout smoke + skid marks.
## Trigger : per wheel, grounded on DryAsphalt / PumpTarmac with
##           abs(slip_ratio) > 0.25 (wheelspin or lock-up), or - rear wheel -
##           a body drift angle above 12 degrees while moving.
## Layers  : one soft curling smoke flipbook per wheel (few, short-lived).
## Marks   : VfxSkidMarks ring buffer (256 max), one quad per ~0.35 m of path.
##           Laid on EVERY surface by the same triggers (the smoke stays on dry
##           sealed ones): black rubber on asphalt / tarmac, a faint smear on
##           wet road, paint and timber, a dark rut in the terrain's colour on
##           hardpack, gravel, mud, sand and grass (VfxSurface.MARK_*).

const SLIP_THRESHOLD := 0.25
const DRIFT_THRESHOLD := deg_to_rad(12.0)
const DRIFT_MIN_SPEED := 3.0
const SEGMENT_LENGTH := 0.35
const SEGMENT_RESET := 3.0     ## a jump this long is a teleport, not a skid

var marks: VfxSkidMarks

var _smoke: Array[int] = [0, 0]
var _pm: Array[ParticleProcessMaterial] = []
var _prev := PackedVector3Array([Vector3.ZERO, Vector3.ZERO])
var _has_prev: Array[bool] = [false, false]
var _mark_surface := PackedInt32Array([-1, -1])
var _clock := 0.0


func build(textures: VfxTextureSet) -> void:
	fx_name = &"burnout"
	priority = 70
	cull_range = 100.0

	marks = VfxSkidMarks.new()
	marks.name = "SkidMarks"
	add_child(marks)

	var mat := billboard_material(textures.get_smoke(), textures.soft_frames, MODE_SOFT)
	var amounts: Array[int] = [24, 56]
	var names: Array[String] = ["BurnoutSmokeFront", "BurnoutSmokeRear"]
	for i: int in 2:
		var pm := base_process(35.0, 0.4, 1.6, Vector3(0.0, 0.9, 0.0))
		pm.scale_min = 0.7
		pm.scale_max = 1.3
		pm.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.2), Vector2(0.4, 0.7), Vector2(1.0, 1.0)]))
		pm.color = Color(0.86, 0.86, 0.88, 1.0)
		pm.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.12, 1.0]),
				PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.5), Color(1, 1, 1, 0.0)]))
		pm.angle_min = -180.0
		pm.angle_max = 180.0
		pm.angular_velocity_min = -70.0     # the "curl"
		pm.angular_velocity_max = 70.0
		pm.damping_min = 0.6
		pm.damping_max = 1.4
		# Light curl noise; only ~80 particles ever run it.
		pm.turbulence_enabled = true
		pm.turbulence_noise_strength = 0.6
		pm.turbulence_noise_scale = 2.5
		pm.turbulence_influence_min = 0.05
		pm.turbulence_influence_max = 0.2
		play_flipbook(pm)
		_pm.append(pm)
		_smoke[i] = add_layer(names[i], amounts[i], 1.8, pm, mat, Vector2(1.5, 1.5), 3.0, 6.0)


func update(s: VfxBikeState, dt: float) -> void:
	_clock += dt
	var strongest := 0.0
	for i: int in 2:
		var slide := _slide_strength(s, i)
		var surf := s.surface[i]
		var k := slide if VfxSurface.in_mask(surf, VfxSurface.BURNOUT_MASK) else 0.0
		want[_smoke[i]] = k
		strongest = maxf(strongest, k)
		if slide <= 0.0 or surf != _mark_surface[i]:
			_has_prev[i] = false       # a mark never bridges two surfaces
			_mark_surface[i] = surf
			if slide <= 0.0:
				continue
		var p := s.contact_point[i]
		var n := s.contact_normal[i]
		if k > 0.0:
			emitters[_smoke[i]].global_position = p + n * 0.3
			_pm[i].direction = s.throw_direction(i, 1.2)
		_lay_mark(i, p, n, slide, surf)
	intensity = strongest
	marks.set_time(_clock)


func silence() -> void:
	super()
	_has_prev[0] = false
	_has_prev[1] = false


# How hard wheel `i` slides over the ground, 0..1, on any surface.
func _slide_strength(s: VfxBikeState, i: int) -> float:
	if not s.grounded[i]:
		return 0.0
	var slip := absf(s.slip_ratio[i])
	var k := 0.0
	if slip > SLIP_THRESHOLD or s.locked[i]:
		# Needs relative motion between tread and road to make smoke.
		var rel := maxf(absf(s.surface_speed[i]), s.speed)
		if rel > 0.8:
			k = 0.3 + 0.7 * smoothstep(SLIP_THRESHOLD, 1.2, slip)
	if i == VfxBikeState.REAR and absf(s.drift_angle) > DRIFT_THRESHOLD and s.speed > DRIFT_MIN_SPEED:
		k = maxf(k, 0.3 + 0.7 * smoothstep(DRIFT_THRESHOLD, deg_to_rad(40.0), absf(s.drift_angle)))
	return clampf(k, 0.0, 1.0)


func _lay_mark(i: int, p: Vector3, n: Vector3, k: float, surf: int) -> void:
	if not _has_prev[i]:
		_prev[i] = p
		_has_prev[i] = true
		return
	var d2 := p.distance_squared_to(_prev[i])
	if d2 > SEGMENT_RESET * SEGMENT_RESET:
		_prev[i] = p
		return
	if d2 >= SEGMENT_LENGTH * SEGMENT_LENGTH:
		surf = clampi(surf, 0, VfxSurface.COUNT - 1)
		var color := VfxSurface.RUBBER
		if VfxSurface.in_mask(surf, VfxSurface.RUT_MASK):
			color = director.terrain_tint(surf).darkened(0.55).srgb_to_linear()
		marks.add_segment(_prev[i], p, n, director.tire_width(i) * VfxSurface.MARK_WIDTH[surf],
				(0.35 + 0.65 * k) * VfxSurface.MARK_ALPHA[surf], color)
		_prev[i] = p

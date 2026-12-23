class_name VfxFxSparks
extends VfxEffect
## Wheelie scrape sparks.
## Trigger : tail_contact on DryAsphalt / WetAsphalt / PumpTarmac / PaintMetal
##           with tail_scrape_speed > 10 km/h (2.78 m/s).
## Layer   : additive HDR orange -> yellow -> white velocity-stretched streaks
##           (spark_streak.gdshader, align-to-velocity), bouncing on the shared
##           ground collision slab.
## Light   : exactly ONE small shadowless OmniLight3D at the tail, flickering.
## Scrape bar (VfxBikeState.tail_scrape_bar - a titanium skid under the tail):
##           a denser shower of longer, white-hot streaks thrown further and a
##           brighter, whiter light (the BAR_* constants).

const SPEED_THRESHOLD := 10.0 / 3.6
const _SHADER := preload("res://vfx/shaders/spark_streak.gdshader")
const LIGHT_ENERGY := 2.2
## With a scrape bar: density gain / floor, streak HDR energy and length,
## throw speed gain, light energy gain and colour.
const BAR_DENSITY := 1.6
const BAR_DENSITY_MIN := 0.55
const BAR_HDR_ENERGY := 13.0
const BAR_STREAK_LENGTH := 0.5
const BAR_THROW := 1.3
const BAR_LIGHT := 1.9
const BAR_LIGHT_COLOR := Color(1.0, 0.9, 0.78)
const STOCK_LIGHT_COLOR := Color(1.0, 0.62, 0.25)

var light: OmniLight3D

var _sparks := 0
var _pm: ParticleProcessMaterial
var _throw := -1.0
var _flicker := 0.0
var _mat: ShaderMaterial
var _ramp_stock: Texture2D
var _ramp_bar: Texture2D
# spark_streak.gdshader's own defaults (restored without the bar).
var _stock_hdr := 7.0
var _stock_length := 0.35
## The look in use: false = stock tail, true = scrape bar.
var bar_look := false


func build(_textures: VfxTextureSet) -> void:
	fx_name = &"sparks"
	priority = 90
	cull_range = 60.0

	_pm = base_process(22.0, 3.0, 9.0, Vector3(0.0, -9.81, 0.0))
	_pm.particle_flag_align_y = true
	_pm.scale_min = 0.5
	_pm.scale_max = 1.3
	_pm.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 1.0), Vector2(0.6, 0.7), Vector2(1.0, 0.15)]))
	# Hot white core at birth cooling through yellow to deep orange.
	_ramp_stock = ramp_texture(PackedFloat32Array([0.0, 0.2, 0.6, 1.0]),
			PackedColorArray([Color(1.0, 0.97, 0.85, 1.0), Color(1.0, 0.8, 0.3, 1.0),
			Color(1.0, 0.45, 0.08, 0.9), Color(0.8, 0.2, 0.02, 0.0)]))
	# Titanium: white for most of its life, a short yellow tail.
	_ramp_bar = ramp_texture(PackedFloat32Array([0.0, 0.55, 0.85, 1.0]),
			PackedColorArray([Color(1.0, 1.0, 1.0, 1.0), Color(1.0, 0.98, 0.9, 1.0),
			Color(1.0, 0.8, 0.4, 0.9), Color(0.9, 0.4, 0.1, 0.0)]))
	_pm.color_ramp = _ramp_stock
	_pm.collision_mode = ParticleProcessMaterial.COLLISION_RIGID
	_pm.collision_bounce = 0.55
	_pm.collision_friction = 0.1
	_pm.lifetime_randomness = 0.5

	var mat := ShaderMaterial.new()
	mat.shader = _SHADER
	_mat = mat
	_sparks = add_layer("ScrapeSparks", 160, 0.6, _pm, mat, Vector2.ONE, 14.0, 5.0, 60)
	emitters[_sparks].collision_base_size = 0.01

	light = OmniLight3D.new()
	light.name = "ScrapeSparkLight"
	light.top_level = true
	light.light_color = Color(1.0, 0.62, 0.25)
	light.light_energy = 0.0
	light.omni_range = 3.0
	light.omni_attenuation = 1.5
	light.shadow_enabled = false
	light.light_specular = 0.3
	light.visible = false
	add_child(light)


func update(s: VfxBikeState, dt: float) -> void:
	if not s.tail_contact or s.tail_scrape_speed <= SPEED_THRESHOLD \
			or not VfxSurface.in_mask(s.tail_surface, VfxSurface.SPARK_MASK):
		_stop()
		return
	var k := clampf(0.25 + 0.75 * (s.tail_scrape_speed - SPEED_THRESHOLD) / 12.0, 0.0, 1.0)
	var bar := s.tail_scrape_bar
	if bar != bar_look:
		_set_bar_look(bar)
	if bar:
		k = clampf(maxf(k * BAR_DENSITY, BAR_DENSITY_MIN), 0.0, 1.0)
	intensity = k
	want[_sparks] = k

	var tail := director.tail_position(s)
	emitters[_sparks].global_position = tail
	# Sparks leave backwards relative to the sliding direction, fanned upward.
	var n := s.contact_normal[VfxBikeState.REAR]
	var slide := s.velocity - n * s.velocity.dot(n)
	var back := -slide.normalized() if slide.length_squared() > 0.25 else -s.forward
	_pm.direction = (back + n * 0.45).normalized()
	director.place_ground_collider(tail, n)

	var v := clampf(s.tail_scrape_speed * 0.6, 3.0, 12.0) * (BAR_THROW if bar else 1.0)
	if absf(v - _throw) > 0.3:
		_throw = v
		_pm.initial_velocity_min = v * 0.35
		_pm.initial_velocity_max = v

	# Cheap deterministic flicker: two incommensurate sines, no RNG, no allocs.
	_flicker += dt
	var f := 0.65 + 0.2 * sin(_flicker * 61.0) + 0.15 * sin(_flicker * 143.0 + 1.3)
	light.global_position = tail + n * 0.12
	light.light_energy = LIGHT_ENERGY * k * f * (BAR_LIGHT if bar else 1.0)
	if not light.visible:
		light.visible = true


func _set_bar_look(bar: bool) -> void:
	bar_look = bar
	_pm.color_ramp = _ramp_bar if bar else _ramp_stock
	_mat.set_shader_parameter(&"hdr_energy", BAR_HDR_ENERGY if bar else _stock_hdr)
	_mat.set_shader_parameter(&"streak_length", BAR_STREAK_LENGTH if bar else _stock_length)
	light.light_color = BAR_LIGHT_COLOR if bar else STOCK_LIGHT_COLOR


func silence() -> void:
	_stop()


func _stop() -> void:
	intensity = 0.0
	want[_sparks] = 0.0
	if light.visible:
		light.visible = false

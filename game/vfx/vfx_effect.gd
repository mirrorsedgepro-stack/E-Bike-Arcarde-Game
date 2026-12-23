class_name VfxEffect
extends Node3D
## Base class for one budgeted effect: a handful of GPUParticles3D "layers"
## built in code, one VfxBudget.Slot, one trigger evaluated per physics frame.
##
## Layers are top-level nodes with identity rotation, so the emission direction
## written to the process material is in world space and the visibility AABB is
## axis-aligned around the emitter.

const MODE_SOFT := 0   ## alpha blended (transparent pass, overdraw!) - keep few/small
const MODE_CLIP := 1   ## alpha scissor (opaque pass, depth-tested, no overdraw cost)
const MODE_ADD := 2    ## additive

## How far the bike can outrun its own particles, m/s. Feeds visibility_aabb.
const TRAIL_SPEED := 45.0
const _RATIO_EPSILON := 0.02
const _MIN_RATIO := 0.015

var fx_name: StringName = &"effect"
var priority := 50
var cull_range := 80.0
var max_share := 0.35
## Main 0..1 trigger strength, for tests / HUD / audio hooks.
var intensity := 0.0
var slot: VfxBudget.Slot
var director: VfxDirector

var emitters: Array[GPUParticles3D] = []
var want := PackedFloat32Array()        ## per-layer 0..1 request before budgeting
var _applied := PackedFloat32Array()
var _amounts := PackedFloat32Array()
var _max_lifetime := 0.1


## Virtual: create layers. Called once by the director after add_child().
func build(_textures: VfxTextureSet) -> void:
	pass


## Virtual: evaluate the trigger and fill `want` / place emitters.
func update(_s: VfxBikeState, _dt: float) -> void:
	pass


## Called instead of update() when the effect is distance-culled or there is
## no telemetry: everything winds down.
func silence() -> void:
	intensity = 0.0
	want.fill(0.0)


func total_amount() -> int:
	var sum := 0.0
	for a: float in _amounts:
		sum += a
	return int(sum)


func max_lifetime() -> float:
	return _max_lifetime


func demand() -> float:
	var sum := 0.0
	for i: int in want.size():
		sum += want[i] * _amounts[i]
	return sum


## Scales every layer by the arbiter's grant and toggles emission.
func apply_grant(grant: float) -> void:
	for i: int in emitters.size():
		var ratio := clampf(want[i] * grant, 0.0, 1.0)
		var e := emitters[i]
		if ratio > _MIN_RATIO:
			if absf(ratio - _applied[i]) > _RATIO_EPSILON:
				e.amount_ratio = ratio
				_applied[i] = ratio
			if not e.emitting:
				e.emitting = true
		elif e.emitting:
			e.emitting = false
			_applied[i] = 0.0


## Forget what was last written to the emitters (after something else drove
## them directly: the director's prewarm).
func reset_applied() -> void:
	_applied.fill(-1.0)
	want.fill(0.0)
	intensity = 0.0


func active_emitter_count() -> int:
	var c := 0
	for e: GPUParticles3D in emitters:
		if e.emitting:
			c += 1
	return c


## Horizontal half-extent the visibility AABB needs so particles left behind by
## a fast bike (and thrown at `v_max`) are never culled while still alive.
static func reach_for(v_max: float, lifetime: float) -> float:
	return minf((v_max + TRAIL_SPEED) * lifetime + 1.0, 140.0)


## Adds one GPUParticles3D layer. Returns its index into emitters / want.
func add_layer(layer_name: String, amount: int, lifetime: float, process: ParticleProcessMaterial,
		draw_material: Material, quad_size: Vector2, v_max: float, rise: float = 5.0, fps: int = 30) -> int:
	var p := GPUParticles3D.new()
	p.name = layer_name
	p.top_level = true
	p.amount = amount
	p.lifetime = lifetime
	p.local_coords = false
	p.emitting = false
	p.fixed_fps = fps
	p.interpolate = true
	p.process_material = process
	var quad := QuadMesh.new()
	quad.size = quad_size
	quad.material = draw_material
	p.draw_pass_1 = quad
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	p.collision_base_size = maxf(quad_size.x, quad_size.y) * 0.5
	var reach := reach_for(v_max, lifetime)
	p.visibility_aabb = AABB(Vector3(-reach, -3.0, -reach), Vector3(reach * 2.0, rise + 3.0, reach * 2.0))
	add_child(p)
	emitters.append(p)
	want.append(0.0)
	_applied.append(-1.0)
	_amounts.append(float(amount))
	_max_lifetime = maxf(_max_lifetime, lifetime)
	return emitters.size() - 1


## Camera-facing particle sprite material. `frames` > 1 enables flipbook
## animation (driven by the process material's anim_speed / anim_offset).
static func billboard_material(tex: Texture2D, frames: int, mode: int, lit: bool = false) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_texture = tex
	m.vertex_color_use_as_albedo = true
	m.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	m.billboard_keep_scale = true
	m.particles_anim_h_frames = frames
	m.particles_anim_v_frames = frames
	m.particles_anim_loop = false
	m.shading_mode = BaseMaterial3D.SHADING_MODE_PER_VERTEX if lit else BaseMaterial3D.SHADING_MODE_UNSHADED
	m.specular_mode = BaseMaterial3D.SPECULAR_DISABLED
	m.disable_receive_shadows = true
	match mode:
		MODE_CLIP:
			m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
			m.alpha_scissor_threshold = 0.5
		MODE_ADD:
			m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			m.blend_mode = BaseMaterial3D.BLEND_MODE_ADD
		_:
			m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	return m


static func curve_texture(points: PackedVector2Array) -> CurveTexture:
	var c := Curve.new()
	for p: Vector2 in points:
		c.add_point(p)
	var t := CurveTexture.new()
	t.width = 32
	t.curve = c
	return t


static func ramp_texture(offsets: PackedFloat32Array, colors: PackedColorArray) -> GradientTexture1D:
	var g := Gradient.new()
	g.offsets = offsets
	g.colors = colors
	var t := GradientTexture1D.new()
	t.width = 32
	t.gradient = g
	return t


## Shared starting point for a process material.
static func base_process(spread_deg: float, v_min: float, v_max: float, gravity: Vector3) -> ParticleProcessMaterial:
	var pm := ParticleProcessMaterial.new()
	pm.direction = Vector3.UP
	pm.spread = spread_deg
	pm.initial_velocity_min = v_min
	pm.initial_velocity_max = v_max
	pm.gravity = gravity
	return pm


## Random static frame per particle from a 4x4 atlas (chunks, chips, leaves).
static func random_atlas_frame(pm: ParticleProcessMaterial) -> void:
	pm.anim_speed_min = 0.0
	pm.anim_speed_max = 0.0
	pm.anim_offset_min = 0.0
	pm.anim_offset_max = 1.0


## Play the flipbook once over the particle lifetime.
static func play_flipbook(pm: ParticleProcessMaterial) -> void:
	pm.anim_speed_min = 1.0
	pm.anim_speed_max = 1.0
	pm.anim_offset_min = 0.0
	pm.anim_offset_max = 0.0

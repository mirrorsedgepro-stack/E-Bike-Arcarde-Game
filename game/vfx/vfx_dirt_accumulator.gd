class_name VfxDirtAccumulator
extends Node
## Integrates how dirty the bike + rider are from telemetry and pushes the
## result to meshes using res://vfx/shaders/dirt_accumulation.gdshader.
##
## State (all 0..1): `mud`, `dust`, `wetness`.
##   accumulate : Mud (and rain-soaked dirt) -> mud, scaled by speed, wheel
##                slip and sinkage. Dry Hardpack / Gravel / Sand / Grass -> dust.
##   rinse      : riding wet-flagged surfaces (WetAsphalt, rain-wet roads),
##                rain itself, and rinse_puddle() for puddle/water volumes.
##
## Zero particle cost and near-zero script cost: three floats integrated per
## physics frame, and instance shader parameters are only re-sent when a value
## moves by more than PUSH_EPSILON.

const PUSH_EPSILON := 0.004
const _P_MUD := &"mud_amount"
const _P_DUST := &"dust_amount"
const _P_WET := &"wetness"
const _P_PLANE := &"coat_plane"
const _SHADER := preload("res://vfx/shaders/dirt_accumulation.gdshader")

@export_group("Rates (per second at reference riding)")
@export var mud_rate := 0.085
@export var dust_rate := 0.03
@export var rinse_mud_rate := 0.04
@export var rinse_dust_rate := 0.45
@export var rain_rinse_mud_rate := 0.03
@export var rain_rinse_dust_rate := 0.15
@export var wetting_rate := 1.2
@export var drying_rate := 0.03

var mud := 0.0
var dust := 0.0
var wetness := 0.0

var _meshes: Array = []   # untyped: entries may be freed behind our back
var _pushed_mud := -1.0
var _pushed_dust := -1.0
var _pushed_wet := -1.0


## Registers a mesh (bike part or rider) whose material uses the dirt shader.
## `reference` is the bike root: it defines "down" and the height origin used
## to coat low parts first. With no reference the mesh's own +Y / origin is
## used. Call once per mesh, after it is in the tree.
func register_mesh(mesh: GeometryInstance3D, reference: Node3D = null) -> void:
	if mesh == null or _meshes.has(mesh):
		return
	_meshes.append(mesh)
	var plane := Vector4(0.0, 1.0, 0.0, 0.0)
	if reference != null and mesh.is_inside_tree() and reference.is_inside_tree():
		# Row Y of (bike <- mesh): bike-space height of an object-space point.
		var rel := reference.global_transform.affine_inverse() * mesh.global_transform
		plane = Vector4(rel.basis.x.y, rel.basis.y.y, rel.basis.z.y, rel.origin.y)
	mesh.set_instance_shader_parameter(_P_PLANE, plane)
	_push_to(mesh)


func unregister_mesh(mesh: GeometryInstance3D) -> void:
	_meshes.erase(mesh)


## Convenience: a ready-to-use dirt material with placeholder ORM + mask.
static func make_material(tint: Color = Color.WHITE, textures: VfxTextureSet = null) -> ShaderMaterial:
	var m := ShaderMaterial.new()
	m.shader = _SHADER
	m.set_shader_parameter(&"albedo_tint", tint)
	m.set_shader_parameter(&"orm_texture", VfxTextures.neutral_orm())
	m.set_shader_parameter(&"dirt_mask",
			textures.get_dirt_mask() if textures != null else VfxTextures.noise_mask())
	return m


## Instant wash from a puddle / creek crossing. `strength` 0..1.
func rinse_puddle(strength: float = 1.0) -> void:
	strength = clampf(strength, 0.0, 1.0)
	mud = maxf(0.0, mud - 0.35 * strength)
	dust = maxf(0.0, dust - 0.8 * strength)
	wetness = maxf(wetness, strength)
	_push()


## Garage wash / respawn.
func reset_clean() -> void:
	mud = 0.0
	dust = 0.0
	wetness = 0.0
	_push()


func set_state(new_mud: float, new_dust: float, new_wetness: float) -> void:
	mud = clampf(new_mud, 0.0, 1.0)
	dust = clampf(new_dust, 0.0, 1.0)
	wetness = clampf(new_wetness, 0.0, 1.0)
	_push()


## Called by VfxDirector once per physics frame. `rain` is 0..1.
func integrate(s: VfxBikeState, rain: float, dt: float) -> void:
	var speed_k := clampf(s.speed / 10.0, 0.0, 1.5)
	var add_mud := 0.0
	var add_dust := 0.0
	var rinse := 0.0
	for i: int in 2:
		if not s.grounded[i]:
			continue
		var surf := s.surface[i]
		var slip := absf(s.slip_ratio[i])
		# The rear wheel does most of the throwing.
		var wheel_w := 0.65 if i == VfxBikeState.REAR else 0.35
		var activity := speed_k * 0.6 + minf(slip, 1.0) * 1.6 + s.sinkage[i] * 8.0
		if surf == VfxSurface.MUD:
			add_mud += wheel_w * (0.15 + activity)
		elif VfxSurface.in_mask(surf, VfxSurface.DUSTY_MASK):
			if rain > 0.3:
				# Rain turns dirt to slop: mud instead of dust.
				add_mud += wheel_w * rain * 0.5 * activity
			else:
				add_dust += wheel_w * (speed_k + minf(slip, 1.0))
		elif s.wet[i]:
			rinse += wheel_w * clampf(absf(s.surface_speed[i]) / 8.0, 0.0, 1.5)

	mud += add_mud * mud_rate * dt
	dust += add_dust * dust_rate * dt
	if rinse > 0.0:
		mud -= rinse * rinse_mud_rate * dt
		dust -= rinse * rinse_dust_rate * dt
	if rain > 0.0:
		mud -= rain * rain_rinse_mud_rate * dt
		dust -= rain * rain_rinse_dust_rate * dt
	var wet_target := maxf(rain, minf(rinse * 2.0, 1.0))
	if add_mud > 0.0:
		wet_target = maxf(wet_target, 0.6)      # fresh mud is wet mud
	if wet_target > wetness:
		wetness = move_toward(wetness, wet_target, wetting_rate * dt)
	else:
		wetness = move_toward(wetness, wet_target, drying_rate * dt)
	mud = clampf(mud, 0.0, 1.0)
	dust = clampf(dust, 0.0, 1.0)

	if absf(mud - _pushed_mud) > PUSH_EPSILON or absf(dust - _pushed_dust) > PUSH_EPSILON \
			or absf(wetness - _pushed_wet) > PUSH_EPSILON:
		_push()


func _push() -> void:
	_pushed_mud = mud
	_pushed_dust = dust
	_pushed_wet = wetness
	for i: int in range(_meshes.size() - 1, -1, -1):
		var m: Variant = _meshes[i]
		if not is_instance_valid(m):
			_meshes.remove_at(i)
			continue
		var mesh: GeometryInstance3D = m
		_push_to(mesh)


func _push_to(mesh: GeometryInstance3D) -> void:
	mesh.set_instance_shader_parameter(_P_MUD, mud)
	mesh.set_instance_shader_parameter(_P_DUST, dust)
	mesh.set_instance_shader_parameter(_P_WET, wetness)

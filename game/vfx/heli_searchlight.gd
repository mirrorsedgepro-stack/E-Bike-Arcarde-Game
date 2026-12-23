class_name HeliSearchlight
extends Node3D
## Heat 4-5 police helicopter searchlight + rotor wash. Place this node at the
## helicopter's lamp position (child of the heli).
##
##  * Beam : one SpotLight3D (shadowless by default) + an additive fresnel
##           cone mesh as a fake volumetric (searchlight_cone.gdshader).
##           Both aim at a smoothed, slightly leading point on the target.
##  * Wash : when the heli is low over the ground, a swirling ring of
##           alpha-clipped leaves + a little soft dust around the point under
##           it. Budgeted through VfxDirector when one exists.

@export_group("Tracking")
## Node to follow (normally the player bike). Or call set_target().
@export var target_path: NodePath
## Higher = snappier beam (1/s). 2-4 gives a believable operator lag.
@export_range(0.5, 20.0) var smoothing := 3.0
## Seconds of target velocity to lead by.
@export_range(0.0, 1.0) var lead_time := 0.25

@export_group("Beam")
@export var beam_color := Color(0.82, 0.9, 1.0)
@export var beam_energy := 6.0
@export_range(2.0, 30.0) var cone_angle_deg := 8.0
@export var cone_length := 70.0
## Brightness of the fake volumetric cone.
@export_range(0.0, 2.0) var cone_intensity := 0.35
## Real light on the ground. Disable for distant / background helicopters.
@export var use_spot_light := true
@export var spot_shadows := false

@export_group("Rotor wash")
## Altitude above ground (m) where wash starts / is at full strength.
@export var wash_max_altitude := 28.0
@export var wash_full_altitude := 10.0
@export var wash_radius := 6.0
@export var wash_priority := 40
## World-space ground height under the heli. When NAN the target's Y is used
## (cheap and right for a heli hovering over the bike).
@export var ground_height := NAN
@export var texture_set: VfxTextureSet

const _CONE_SHADER := preload("res://vfx/shaders/searchlight_cone.gdshader")
const WASH_LEAVES := 180
const WASH_DUST := 36
const WASH_LIFETIME := 1.6

## 0..1 rotor-wash strength (also handy for audio / camera shake).
var wash_intensity := 0.0

var _target: Node3D
var _aim := Vector3.ZERO
var _has_aim := false
var _pivot: Node3D
var _light: SpotLight3D
var _cone: MeshInstance3D
var _cone_material: ShaderMaterial
var _leaves: GPUParticles3D
var _dust: GPUParticles3D
var _slot: VfxBudget.Slot
var _director: VfxDirector
var _wash_applied := -1.0
var _last_target_pos := Vector3.ZERO
var _target_velocity := Vector3.ZERO


func _ready() -> void:
	if texture_set == null:
		texture_set = VfxTextureSet.new()
	_build_beam()
	_build_wash()
	if not target_path.is_empty():
		_target = get_node_or_null(target_path) as Node3D
	_director = get_tree().get_first_node_in_group(VfxDirector.GROUP_DIRECTOR) as VfxDirector
	if _director != null:
		_slot = _director.add_external_slot(&"heli_wash", wash_priority, WASH_LEAVES + WASH_DUST, WASH_LIFETIME)


func _exit_tree() -> void:
	if _slot != null and is_instance_valid(_director):
		_director.remove_external_slot(_slot)
		_slot = null


func _physics_process(delta: float) -> void:
	advance(delta)


func set_target(node: Node3D) -> void:
	_target = node
	_has_aim = false


## World point the beam currently hits (smoothed).
func get_aim_point() -> Vector3:
	return _aim


func set_beam_enabled(on: bool) -> void:
	_pivot.visible = on


## One tick; public so tests / cutscenes can drive it manually.
func advance(dt: float) -> void:
	if not is_instance_valid(_target):
		_target = null
		_set_wash(0.0)
		return
	var tp := _target.global_position
	if _has_aim and dt > 0.0:
		_target_velocity = (tp - _last_target_pos) / dt
	_last_target_pos = tp
	var want := tp + _target_velocity * lead_time
	if not _has_aim:
		_aim = want
		_has_aim = true
	else:
		# Frame-rate independent exponential smoothing.
		_aim = _aim.lerp(want, 1.0 - exp(-smoothing * dt))

	var origin := global_position
	var to_aim := _aim - origin
	if to_aim.length_squared() > 0.01:
		var up := Vector3.UP if absf(to_aim.normalized().y) < 0.98 else Vector3.FORWARD
		_pivot.look_at(_aim, up)

	# Rotor wash under the heli.
	var gy := tp.y if is_nan(ground_height) else ground_height
	var altitude := origin.y - gy
	var k := 0.0
	if altitude < wash_max_altitude:
		k = clampf((wash_max_altitude - altitude) / maxf(wash_max_altitude - wash_full_altitude, 0.1), 0.0, 1.0)
	wash_intensity = k
	if k > 0.0:
		var ground := Vector3(origin.x, gy + 0.1, origin.z)
		_leaves.global_position = ground
		_dust.global_position = ground
	_set_wash(k)


func _set_wash(k: float) -> void:
	var grant := 1.0
	if _slot != null:
		_slot.demand = k * float(WASH_LEAVES + WASH_DUST)
		grant = _slot.grant           # last arbitration (one frame late is fine)
	var ratio := k * grant
	if ratio > 0.02:
		if absf(ratio - _wash_applied) > 0.03:
			_wash_applied = ratio
			_leaves.amount_ratio = ratio
			_dust.amount_ratio = ratio
		if not _leaves.emitting:
			_leaves.emitting = true
			_dust.emitting = true
	elif _leaves.emitting:
		_leaves.emitting = false
		_dust.emitting = false
		_wash_applied = 0.0


func _build_beam() -> void:
	_pivot = Node3D.new()
	_pivot.name = "BeamPivot"
	add_child(_pivot)

	var far_radius := tan(deg_to_rad(cone_angle_deg)) * cone_length
	var mesh := CylinderMesh.new()
	mesh.top_radius = 0.15
	mesh.bottom_radius = far_radius
	mesh.height = cone_length
	mesh.radial_segments = 24
	mesh.rings = 1
	mesh.cap_top = false
	mesh.cap_bottom = false
	_cone_material = ShaderMaterial.new()
	_cone_material.shader = _CONE_SHADER
	_cone_material.set_shader_parameter(&"beam_color", beam_color)
	_cone_material.set_shader_parameter(&"intensity", cone_intensity)
	_cone_material.set_shader_parameter(&"cone_height", cone_length)
	mesh.material = _cone_material
	_cone = MeshInstance3D.new()
	_cone.name = "BeamCone"
	_cone.mesh = mesh
	# Cylinder +Y (narrow end) -> pivot +Z, then slide so the lamp end sits on
	# the pivot origin and the wide end is cone_length down -Z (look_at axis).
	_cone.rotation = Vector3(PI * 0.5, 0.0, 0.0)
	_cone.position = Vector3(0.0, 0.0, -cone_length * 0.5)
	_cone.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_cone.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	_pivot.add_child(_cone)

	if use_spot_light:
		_light = SpotLight3D.new()
		_light.name = "BeamLight"
		_light.light_color = beam_color
		_light.light_energy = beam_energy
		_light.spot_range = cone_length * 1.15
		_light.spot_angle = cone_angle_deg
		_light.spot_angle_attenuation = 0.6
		_light.spot_attenuation = 0.6
		_light.shadow_enabled = spot_shadows
		_pivot.add_child(_light)


func _build_wash() -> void:
	var leaves_pm := _wash_process(0.6, 2.2)
	leaves_pm.scale_min = 0.6
	leaves_pm.scale_max = 1.6
	leaves_pm.angular_velocity_min = -400.0
	leaves_pm.angular_velocity_max = 400.0
	leaves_pm.color = Color(0.36, 0.33, 0.16)
	VfxEffect.random_atlas_frame(leaves_pm)
	_leaves = _wash_emitter("RotorWashLeaves", WASH_LEAVES, leaves_pm,
			VfxEffect.billboard_material(texture_set.get_leaves(), texture_set.clip_frames, VfxEffect.MODE_CLIP, true),
			Vector2(0.07, 0.07))

	var dust_pm := _wash_process(0.2, 0.8)
	dust_pm.scale_min = 0.8
	dust_pm.scale_max = 1.4
	dust_pm.color = Color(0.6, 0.52, 0.42)
	dust_pm.color_ramp = VfxEffect.ramp_texture(PackedFloat32Array([0.0, 0.2, 1.0]),
			PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.3), Color(1, 1, 1, 0.0)]))
	VfxEffect.play_flipbook(dust_pm)
	_dust = _wash_emitter("RotorWashDust", WASH_DUST, dust_pm,
			VfxEffect.billboard_material(texture_set.get_dust(), texture_set.soft_frames, VfxEffect.MODE_SOFT),
			Vector2(2.2, 1.4))


func _wash_process(v_min: float, v_max: float) -> ParticleProcessMaterial:
	var pm := ParticleProcessMaterial.new()
	pm.emission_shape = ParticleProcessMaterial.EMISSION_SHAPE_RING
	pm.emission_ring_axis = Vector3.UP
	pm.emission_ring_radius = wash_radius
	pm.emission_ring_inner_radius = wash_radius * 0.55
	pm.emission_ring_height = 0.2
	pm.direction = Vector3.UP
	pm.spread = 35.0
	pm.initial_velocity_min = v_min
	pm.initial_velocity_max = v_max
	pm.gravity = Vector3(0.0, -2.5, 0.0)
	# Swirl: tangential push + outward wash from the downdraft.
	pm.tangential_accel_min = 4.0
	pm.tangential_accel_max = 9.0
	pm.radial_accel_min = 1.5
	pm.radial_accel_max = 4.0
	pm.damping_min = 0.6
	pm.damping_max = 1.2
	pm.angle_min = -180.0
	pm.angle_max = 180.0
	return pm


func _wash_emitter(emitter_name: String, amount: int, pm: ParticleProcessMaterial, mat: Material, quad_size: Vector2) -> GPUParticles3D:
	var p := GPUParticles3D.new()
	p.name = emitter_name
	p.top_level = true
	p.amount = amount
	p.lifetime = WASH_LIFETIME
	p.local_coords = false
	p.emitting = false
	p.fixed_fps = 30
	p.process_material = pm
	var quad := QuadMesh.new()
	quad.size = quad_size
	quad.material = mat
	p.draw_pass_1 = quad
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	# Ring + outward drift + a hovering heli that can slide sideways.
	var reach := wash_radius + 30.0
	p.visibility_aabb = AABB(Vector3(-reach, -2.0, -reach), Vector3(reach * 2.0, 12.0, reach * 2.0))
	add_child(p)
	return p

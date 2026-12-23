class_name NpcProxy
extends Node3D
## Client-side visual for a server-driven NPC (traffic, pedestrian, police
## unit, helicopter, roadblock). Placeholder primitives by type until the art
## exists; same jitter buffer / interpolation as remote bikes. Group
## "npc_proxies"; police types are also in "police_units".
##
## The look is pluggable: `visual_builder` (set by NetWorldView) returns the
## node to show for this proxy; if it has `update_from_proxy(proxy, delta)` it
## is called every frame after interpolation. Pedestrians get no body at all
## while a PedCrowdRenderer (group "ped_crowd") draws them.

const GROUP := &"npc_proxies"
const GROUP_POLICE := &"police_units"
const P := preload("res://net/net_protocol.gd")
const LIGHTBAR_SCRIPT := "res://vfx/police_lightbar.gd"

enum { F_SPEED, F_STEER, F_COUNT }
enum { I_FLAGS, I_STATE, I_COUNT }

var entity_id := 0
var npc_type := -1
var buffer := NetInterpBuffer.new(F_COUNT, I_COUNT)
var linear_velocity := Vector3.ZERO
var speed := 0.0
var steer := 0.0
var flags := 0
var state := 0
var last_update_ms := 0.0
var render_time_ms := 0.0
var mode := NetInterpBuffer.Mode.EMPTY
## `func(proxy: NpcProxy) -> Node3D` or unset (placeholder boxes).
var visual_builder := Callable()
## Hidden by the presentation's distance cull / visual cap (interpolation
## carries on, so colliders and the crowd renderer still get the pose).
var culled := false:
	set(v):
		if culled != v:
			culled = v
			if _body != null:
				_body.visible = not v

var _floats := PackedFloat32Array()
var _ints := PackedInt32Array()
var _body: Node3D
var _head_mat: StandardMaterial3D
var _brake_mat: StandardMaterial3D
var _lightbar: Node
var _bar_red: StandardMaterial3D
var _bar_blue: StandardMaterial3D
var _shown_flags := -1
var _strobe := 0.0
var _custom: Node3D


func _init() -> void:
	_floats.resize(F_COUNT)
	_ints.resize(I_COUNT)
	# NPC records arrive at npc_hz (20-30) with 1 Hz keyframes when idle.
	buffer.max_delay_ms = 170.0          # far NPCs arrive at 7.5 Hz (server distance LOD): interpolate, do not extrapolate
	buffer.max_extrapolation_ms = 400.0


func _ready() -> void:
	add_to_group(GROUP)
	visible = false


static func is_police(type: int) -> bool:
	return type >= P.NPC_POLICE_CAR and type <= P.NPC_ROADBLOCK


func push_state(s: NetNpcState, arrival_ms: float, origin: Vector3) -> void:
	if s.type != npc_type:
		npc_type = s.type
		if is_inside_tree():
			_build()
	_floats[F_SPEED] = s.speed
	_floats[F_STEER] = s.steer
	_ints[I_FLAGS] = s.flags
	_ints[I_STATE] = s.state
	if buffer.push(float(s.time_ms), arrival_ms, s.scene_position(origin), s.velocity(), s.rotation_quat(),
			_floats, _ints, (s.flags & P.NF_TELEPORT) != 0):
		last_update_ms = float(s.time_ms)


func origin_shifted(delta: Vector3) -> void:
	position -= delta
	buffer.clear()


func advance(now_ms: float, delta: float) -> void:
	mode = buffer.sample(now_ms)
	if mode == NetInterpBuffer.Mode.EMPTY:
		return
	if _body == null:
		_build()
	render_time_ms = now_ms - buffer.delay_ms
	transform = Transform3D(Basis(buffer.out_rot), buffer.out_pos)
	visible = true
	linear_velocity = buffer.out_vel
	speed = buffer.out_floats[F_SPEED]
	steer = buffer.out_floats[F_STEER]
	flags = buffer.out_ints[I_FLAGS]
	state = buffer.out_ints[I_STATE]
	if flags != _shown_flags:
		_shown_flags = flags
		_apply_flags()
	if _custom != null:
		if not culled:
			_custom.call(&"update_from_proxy", self, delta)
		return
	if _bar_red != null and (flags & (P.NF_SIREN | P.NF_LIGHTS)) != 0:
		# Fallback strobe when PoliceLightbar is not available.
		_strobe = fposmod(_strobe + delta * 4.0, 1.0)
		_bar_red.emission_energy_multiplier = 4.0 if _strobe < 0.5 else 0.1
		_bar_blue.emission_energy_multiplier = 0.1 if _strobe < 0.5 else 4.0


func _apply_flags() -> void:
	var lights := (flags & P.NF_LIGHTS) != 0
	if _head_mat != null:
		_head_mat.emission_energy_multiplier = 2.0 if lights else 0.0
	if _brake_mat != null:
		_brake_mat.emission_energy_multiplier = 3.0 if (flags & P.NF_BRAKE) != 0 else (0.6 if lights else 0.0)
	if _lightbar != null:
		_lightbar.set(&"running", (flags & (P.NF_SIREN | P.NF_LIGHTS)) != 0)
	if _bar_red != null and (flags & (P.NF_SIREN | P.NF_LIGHTS)) == 0:
		_bar_red.emission_energy_multiplier = 0.0
		_bar_blue.emission_energy_multiplier = 0.0


func _build() -> void:
	if _body != null:
		_body.queue_free()
	_body = Node3D.new()
	_body.name = "Body"
	add_child(_body)
	_lightbar = null
	_bar_red = null
	_bar_blue = null
	_head_mat = null
	_brake_mat = null
	_shown_flags = -1
	_custom = null
	_body.visible = not culled
	if is_police(npc_type):
		add_to_group(GROUP_POLICE)
	if npc_type == P.NPC_PEDESTRIAN and get_tree().get_first_node_in_group(&"ped_crowd") != null:
		return                         # drawn by the crowd renderer (docs/PEDESTRIANS.md)
	if visual_builder.is_valid():
		var v: Variant = visual_builder.call(self)
		if v is Node3D:
			_body.add_child(v)
			if (v as Node3D).has_method(&"update_from_proxy"):
				_custom = v
			return
	match npc_type:
		P.NPC_PEDESTRIAN:
			var cap := CapsuleMesh.new()
			cap.radius = 0.22
			cap.height = 1.75
			_mesh(cap, Vector3(0.0, 0.875, 0.0), _mat(Color(0.75, 0.6, 0.4)))
		P.NPC_POLICE_BIKE:
			_box(Vector3(0.3, 0.9, 1.9), Vector3(0.0, 0.6, 0.0), _mat(Color(0.95, 0.95, 0.95)))
			_police_lights(Vector3(0.0, 1.15, 0.6), 0.3)
		P.NPC_POLICE_HELI:
			_box(Vector3(1.6, 1.6, 5.0), Vector3.ZERO, _mat(Color(0.1, 0.15, 0.4)))
			_box(Vector3(9.0, 0.06, 0.3), Vector3(0.0, 1.0, 0.0), _mat(Color(0.1, 0.1, 0.1)))
			_police_lights(Vector3(0.0, -0.85, 0.0), 0.6)
		P.NPC_ROADBLOCK:
			_box(Vector3(3.2, 1.0, 0.4), Vector3(0.0, 0.5, 0.0), _mat(Color(0.95, 0.75, 0.1)))
			_police_lights(Vector3(0.0, 1.1, 0.0), 1.0)
		P.NPC_BUS:
			_vehicle(Vector3(2.5, 3.0, 11.0), Color(0.2, 0.45, 0.75))
		P.NPC_VAN:
			_vehicle(Vector3(1.95, 2.0, 5.2), Color(0.85, 0.85, 0.85))
		P.NPC_POLICE_CAR, P.NPC_POLICE_HWP:
			_vehicle(Vector3(1.85, 1.45, 4.8), Color(0.95, 0.95, 0.97))
			# Chequer band placeholder (original livery, no real insignia).
			_box(Vector3(1.87, 0.18, 4.0), Vector3(0.0, 0.75, 0.0), _mat(Color(0.1, 0.25, 0.7)))
			_police_lights(Vector3(0.0, 1.5, -0.2), 1.1)
		_:
			var hue := fposmod(entity_id * 0.137, 1.0)
			_vehicle(Vector3(1.8, 1.45, 4.4), Color.from_hsv(hue, 0.55, 0.75))


func _vehicle(size: Vector3, color: Color) -> void:
	_box(Vector3(size.x, size.y * 0.55, size.z), Vector3(0.0, size.y * 0.35, 0.0), _mat(color))
	_box(Vector3(size.x * 0.9, size.y * 0.4, size.z * 0.55), Vector3(0.0, size.y * 0.8, size.z * 0.05), _mat(color.darkened(0.3)))
	_head_mat = _mat(Color(1.0, 1.0, 0.85), true)
	_brake_mat = _mat(Color(1.0, 0.08, 0.04), true)
	for side: float in [-1.0, 1.0]:
		_box(Vector3(0.3, 0.15, 0.06), Vector3(side * size.x * 0.35, size.y * 0.4, -size.z * 0.5), _head_mat)
		_box(Vector3(0.3, 0.12, 0.06), Vector3(side * size.x * 0.35, size.y * 0.45, size.z * 0.5), _brake_mat)


func _police_lights(pos: Vector3, width: float) -> void:
	if ResourceLoader.exists(LIGHTBAR_SCRIPT) and DisplayServer.get_name() != "headless":
		var script: Variant = load(LIGHTBAR_SCRIPT)
		if script is GDScript and (script as GDScript).can_instantiate():
			var bar: Variant = (script as GDScript).new()
			if bar is Node3D:
				(bar as Node3D).position = pos
				_body.add_child(bar)
				_lightbar = bar
				return
	_bar_red = _mat(Color(1.0, 0.05, 0.05), true)
	_bar_blue = _mat(Color(0.05, 0.15, 1.0), true)
	_box(Vector3(width * 0.45, 0.1, 0.25), pos + Vector3(-width * 0.25, 0.0, 0.0), _bar_red)
	_box(Vector3(width * 0.45, 0.1, 0.25), pos + Vector3(width * 0.25, 0.0, 0.0), _bar_blue)


func _box(size: Vector3, pos: Vector3, mat: Material) -> MeshInstance3D:
	var m := BoxMesh.new()
	m.size = size
	return _mesh(m, pos, mat)


func _mesh(mesh: Mesh, pos: Vector3, mat: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = mat
	node.position = pos
	_body.add_child(node)
	return node


func _mat(color: Color, emissive: bool = false) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = color
	m.roughness = 0.6
	if emissive:
		m.emission_enabled = true
		m.emission = color
		m.emission_energy_multiplier = 0.0
	return m

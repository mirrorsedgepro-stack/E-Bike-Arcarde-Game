class_name NetBikeVisual
extends Node3D
## Placeholder bike visual for remote players: the same primitive build as
## res://bike/player_bike.gd, but sized from a spec Dictionary alone and posed
## from replicated scalars instead of from the native body. Node names
## ("Fork", "WheelFront", "WheelRear", "Swingarm", "Rider") match the local
## bike so the rider rig finds the same mounts.

const SAG := 0.3                   ## fraction of travel taken as the drawn rest pose

var frame_color := Color(0.1, 0.55, 0.9)
var rider_color := Color(0.5, 0.15, 0.15)
var show_rider_placeholder := true
## False after build(false): only the named nodes exist (a real bike visual
## draws the bike), no box meshes.
var has_meshes := false

var wheelbase := 1.26
var com_height := 0.62
var rear_bias := 0.54
var head_angle := deg_to_rad(64.0)
var wheel_radius := PackedFloat32Array([0.34, 0.34])
var travel := PackedFloat32Array([0.20, 0.20])
var tire_width := PackedFloat32Array([0.07, 0.09])
var steer_axis := Vector3(0.0, 0.9, 0.44)
var rest := PackedVector3Array([Vector3.ZERO, Vector3.ZERO])

var _wheels: Array[Node3D] = []
var _fork: Node3D
var _swingarm: Node3D
var _rider: Node3D
var _rider_rest := Vector3.ZERO
var _swing_pivot := Vector3.ZERO
var _wheel_xf: Array[Transform3D] = [Transform3D.IDENTITY, Transform3D.IDENTITY]


func _init() -> void:
	name = "Visual"


## Reads the geometry out of a spec (EBikeBody3D.get_spec() layout); missing
## keys keep the defaults (LightEmoto-ish).
func configure(spec: Dictionary) -> void:
	var geo: Dictionary = spec.get("geo", {})
	wheelbase = clampf(float(geo.get("wheelbase", wheelbase)), 0.8, 2.2)
	com_height = clampf(float(geo.get("com_height", com_height)), 0.3, 1.2)
	rear_bias = clampf(float(geo.get("com_rear_bias", rear_bias)), 0.3, 0.7)
	head_angle = deg_to_rad(clampf(float(geo.get("head_angle_deg", 64.0)), 45.0, 80.0))
	var keys_w: Array[String] = ["front_wheel", "rear_wheel"]
	var keys_s: Array[String] = ["front_susp", "rear_susp"]
	for i: int in 2:
		var w: Dictionary = spec.get(keys_w[i], {})
		var su: Dictionary = spec.get(keys_s[i], {})
		wheel_radius[i] = clampf(float(w.get("radius", wheel_radius[i])), 0.15, 0.6)
		tire_width[i] = clampf(float(w.get("tire_width", tire_width[i])), 0.03, 0.3)
		travel[i] = clampf(float(su.get("travel", travel[i])), 0.02, 0.45)
	steer_axis = Vector3(0.0, sin(head_angle), cos(head_angle))
	rest[0] = Vector3(0.0, -com_height + wheel_radius[0], -rear_bias * wheelbase)
	rest[1] = Vector3(0.0, -com_height + wheel_radius[1], (1.0 - rear_bias) * wheelbase)
	_wheel_xf[0] = Transform3D(Basis.IDENTITY, rest[0])
	_wheel_xf[1] = Transform3D(Basis.IDENTITY, rest[1])


func is_built() -> bool:
	return _wheels.size() == 2


## `meshes` = false: the nodes the rider rig and VFX look for ("Fork",
## "WheelFront", "WheelRear", "Swingarm", "Rider") without anything drawn.
func build(meshes := true) -> void:
	for c: Node in get_children():
		remove_child(c)
		c.queue_free()
	_wheels.clear()
	has_meshes = meshes
	if not meshes:
		for i: int in 2:
			var w := Node3D.new()
			w.name = "WheelFront" if i == 0 else "WheelRear"
			add_child(w)
			_wheels.append(w)
		_fork = Node3D.new()
		_fork.name = "Fork"
		add_child(_fork)
		_swing_pivot = Vector3(0.0, -0.10, wheelbase * 0.10)
		_swingarm = Node3D.new()
		_swingarm.name = "Swingarm"
		add_child(_swingarm)
		_rider = Node3D.new()
		_rider.name = "Rider"
		add_child(_rider)
		_rider_rest = Vector3(0.0, 0.52, wheelbase * 0.10)
		_rider.visible = false
		pose(0.0, SAG, SAG, 0.0, 0.0, Vector3.ZERO)
		return
	var frame_mat := _material(frame_color, 0.45, 0.3)
	var dark_mat := _material(Color(0.08, 0.08, 0.09), 0.85)
	var metal_mat := _material(Color(0.7, 0.72, 0.75), 0.35, 0.8)
	var rim_mat := _material(Color(0.85, 0.85, 0.8), 0.5, 0.4)
	_box(self, Vector3(0.10, 0.26, wheelbase * 0.55), Vector3.ZERO, frame_mat)
	_box(self, Vector3(0.14, 0.20, wheelbase * 0.28), Vector3(0.0, -0.06, -0.02), dark_mat)
	_box(self, Vector3(0.17, 0.06, wheelbase * 0.42), Vector3(0.0, 0.22, wheelbase * 0.20), dark_mat)
	for i: int in 2:
		var wheel := Node3D.new()
		wheel.name = "WheelFront" if i == 0 else "WheelRear"
		add_child(wheel)
		var tyre := CylinderMesh.new()
		tyre.top_radius = wheel_radius[i]
		tyre.bottom_radius = wheel_radius[i]
		tyre.height = tire_width[i]
		tyre.radial_segments = 16
		tyre.rings = 1
		var tyre_node := _mesh(wheel, tyre, Vector3.ZERO, dark_mat)
		tyre_node.rotation.z = PI * 0.5
		_box(wheel, Vector3(tire_width[i] * 1.15, wheel_radius[i] * 1.5, 0.04), Vector3.ZERO, rim_mat)
		_box(wheel, Vector3(tire_width[i] * 1.15, 0.04, wheel_radius[i] * 1.5), Vector3.ZERO, rim_mat)
		_wheels.append(wheel)
	_fork = Node3D.new()
	_fork.name = "Fork"
	add_child(_fork)
	var fork_len := 0.78
	var tilt := Basis(Vector3.RIGHT, PI * 0.5 - head_angle)
	for side: float in [-1.0, 1.0]:
		var leg := _box(_fork, Vector3(0.035, fork_len, 0.035), Vector3.ZERO, metal_mat)
		leg.transform = Transform3D(tilt, steer_axis * fork_len * 0.5 + Vector3(side * 0.085, 0.0, 0.0))
	_box(_fork, Vector3(0.70, 0.03, 0.03), steer_axis * (fork_len + 0.05), dark_mat)
	_swing_pivot = Vector3(0.0, -0.10, wheelbase * 0.10)
	_swingarm = Node3D.new()
	_swingarm.name = "Swingarm"
	add_child(_swingarm)
	var arm_len := (rest[1] - _swing_pivot).length()
	_box(_swingarm, Vector3(0.12, 0.05, arm_len), Vector3(0.0, 0.0, -arm_len * 0.5), metal_mat)
	_rider = Node3D.new()
	_rider.name = "Rider"
	add_child(_rider)
	_rider_rest = Vector3(0.0, 0.52, wheelbase * 0.10)
	_rider.visible = show_rider_placeholder
	var rider_mat := _material(rider_color, 0.8)
	var torso := CapsuleMesh.new()
	torso.radius = 0.16
	torso.height = 0.62
	torso.radial_segments = 10
	torso.rings = 2
	_mesh(_rider, torso, Vector3.ZERO, rider_mat).rotation.x = deg_to_rad(-22.0)
	var head := SphereMesh.new()
	head.radius = 0.13
	head.height = 0.26
	head.radial_segments = 10
	head.rings = 5
	_mesh(_rider, head, Vector3(0.0, 0.42, -0.17), _material(Color(0.9, 0.9, 0.92), 0.3))
	_box(self, Vector3(0.10, 0.04, 0.04), Vector3(0.0, 0.20, rest[1].z * 0.95),
			_material(Color(1.0, 0.1, 0.05), 0.4, 0.0, 2.0))
	_box(self, Vector3(0.08, 0.08, 0.04), Vector3(0.0, 0.28, rest[0].z * 0.72),
			_material(Color(1.0, 1.0, 0.9), 0.3, 0.0, 1.5))
	pose(0.0, SAG, SAG, 0.0, 0.0, Vector3.ZERO)


func set_rider_placeholder_visible(on: bool) -> void:
	show_rider_placeholder = on
	if _rider != null:
		_rider.visible = on


## Body-frame wheel transform (same meaning as EBikeBody3D.get_wheel_transform).
func wheel_transform(i: int) -> Transform3D:
	return _wheel_xf[i]


## Poses the moving parts. fork / shock = susp_travel_norm, wheel angles = rad.
func pose(steer: float, fork: float, shock: float, angle_front: float, angle_rear: float, rider_offset: Vector3) -> void:
	var front := rest[0] + steer_axis * ((fork - SAG) * travel[0])
	var rear := rest[1] + Vector3.UP * ((shock - SAG) * travel[1])
	var steer_basis := Basis(steer_axis, -steer)
	_wheel_xf[0] = Transform3D(steer_basis * Basis(Vector3.RIGHT, -angle_front), front)
	_wheel_xf[1] = Transform3D(Basis(Vector3.RIGHT, -angle_rear), rear)
	if _wheels.size() < 2:
		return
	_wheels[0].transform = _wheel_xf[0]
	_wheels[1].transform = _wheel_xf[1]
	_fork.transform = Transform3D(steer_basis, front)
	var to_axle := rear - _swing_pivot
	if to_axle.length_squared() > 0.0001:
		_swingarm.transform = Transform3D(Basis.looking_at(to_axle, Vector3.UP), _swing_pivot)
	_rider.position = _rider_rest + rider_offset * 1.6


func _box(parent: Node3D, size: Vector3, pos: Vector3, mat: Material) -> MeshInstance3D:
	var mesh := BoxMesh.new()
	mesh.size = size
	return _mesh(parent, mesh, pos, mat)


func _mesh(parent: Node3D, mesh: Mesh, pos: Vector3, mat: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.material_override = mat
	node.position = pos
	parent.add_child(node)
	return node


func _material(color: Color, roughness: float, metallic := 0.0, emission := 0.0) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = roughness
	mat.metallic = metallic
	if emission > 0.0:
		mat.emission_enabled = true
		mat.emission = color
		mat.emission_energy_multiplier = emission
	return mat

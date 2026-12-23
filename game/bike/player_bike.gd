class_name PlayerBike
extends EBikeBody3D
## Placeholder player bike: chassis colliders + procedural visuals around the
## native EBikeBody3D. Everything is sized from the active BikeSpec, so
## switching `preset` (or calling rebuild()) reshapes the bike.
##
## Other systems find the bike with
##   get_tree().get_first_node_in_group("player_bike")
## and read get_telemetry() (keys documented in native/core/include/ebike/api.hpp).

const GROUP := &"player_bike"
const LAYER_WORLD := 1
const LAYER_BIKE := 2

@export var frame_color := Color(0.92, 0.38, 0.08)
@export var rider_color := Color(0.15, 0.2, 0.55)
## Visual exaggeration of the rider's CoM shift (the sim moves the CoM, a real
## rider moves much further than their CoM does).
@export var rider_shift_visual_gain := 1.6

var _visual_root: Node3D
var _collider_root: Array[CollisionShape3D] = []
var _wheel_nodes: Array[Node3D] = []
var _fork: Node3D
var _swingarm: Node3D
var _rider: Node3D
var _rider_rest := Vector3.ZERO
var _steer_axis := Vector3.UP
var _swing_pivot := Vector3.ZERO


func _ready() -> void:
	add_to_group(GROUP)
	collision_layer = LAYER_BIKE
	collision_mask = LAYER_WORLD
	ground_mask = LAYER_WORLD
	var mat := PhysicsMaterial.new()
	mat.friction = 0.45
	mat.bounce = 0.0
	physics_material_override = mat
	rebuild()


## Rebuilds colliders and visuals from the current spec.
func rebuild() -> void:
	var spec := get_spec()
	_build_colliders(spec)
	_build_visuals(spec)
	_update_visuals()
	BikeVisuals.refresh(self)   # game/vehicles: procedural / model bike over the placeholder boxes


func _physics_process(_delta: float) -> void:
	_update_visuals()


func _update_visuals() -> void:
	var front := get_wheel_transform(WHEEL_FRONT)
	var rear := get_wheel_transform(WHEEL_REAR)
	_wheel_nodes[WHEEL_FRONT].transform = front
	_wheel_nodes[WHEEL_REAR].transform = rear
	# Fork follows the front axle and turns about the head axis.
	_fork.transform = Transform3D(Basis(_steer_axis, -get_steer_angle()), front.origin)
	# Swingarm pivots on the frame and points at the rear axle.
	var to_axle := rear.origin - _swing_pivot
	if to_axle.length_squared() > 0.0001:
		_swingarm.transform = Transform3D(Basis.looking_at(to_axle, Vector3.UP), _swing_pivot)
	var offset: Vector3 = get_telemetry()[&"rider_offset"]
	_rider.position = _rider_rest + offset * rider_shift_visual_gain


# The wheels are ray-based inside the core, so the chassis shapes must never
# touch the ground while riding: a narrow frame box that clears the ground even
# at full suspension compression and ~55 deg of lean, small "bumper" spheres at
# the axles (so walls stop the wheels), and a rider capsule for crashes.
func _build_colliders(spec: Dictionary) -> void:
	for shape in _collider_root:
		shape.queue_free()
	_collider_root.clear()

	var geo: Dictionary = spec.geo
	var wheelbase: float = geo.wheelbase
	var com_h: float = geo.com_height

	var frame := BoxShape3D.new()
	frame.size = Vector3(0.16, 0.30, wheelbase * 0.62)
	_add_shape(frame, Vector3(0.0, 0.02, 0.02))

	for i in 2:
		var radius := get_wheel_radius(i)
		var travel: float = (spec.front_susp if i == 0 else spec.rear_susp).travel
		var rest := get_wheel_rest_position(i)
		# Keep >= 4 cm of air under the bumper with the suspension bottomed.
		var bumper := SphereShape3D.new()
		bumper.radius = clampf(radius * 0.45, 0.08, 0.18)
		var min_center_y := -com_h + travel + bumper.radius + 0.04
		_add_shape(bumper, Vector3(0.0, maxf(rest.y + 0.10, min_center_y), rest.z))

	var rider := CapsuleShape3D.new()
	rider.radius = 0.19
	rider.height = 0.80
	_add_shape(rider, Vector3(0.0, 0.62, 0.10), Vector3(deg_to_rad(-18.0), 0.0, 0.0))


func _add_shape(shape: Shape3D, pos: Vector3, rot := Vector3.ZERO) -> void:
	var node := CollisionShape3D.new()
	node.shape = shape
	node.position = pos
	node.rotation = rot
	add_child(node)
	_collider_root.append(node)


func _build_visuals(spec: Dictionary) -> void:
	if _visual_root != null:
		remove_child(_visual_root)   # frees the name "Visual" for the new root
		_visual_root.queue_free()
	_visual_root = Node3D.new()
	_visual_root.name = "Visual"
	add_child(_visual_root)
	_wheel_nodes.clear()

	var geo: Dictionary = spec.geo
	var wheelbase: float = geo.wheelbase
	var frame_mat := _material(frame_color, 0.45, 0.3)
	var dark_mat := _material(Color(0.08, 0.08, 0.09), 0.85)
	var metal_mat := _material(Color(0.7, 0.72, 0.75), 0.35, 0.8)
	var rim_mat := _material(Color(0.85, 0.85, 0.8), 0.5, 0.4)

	_steer_axis = get_steer_axis()
	var front_rest := get_wheel_rest_position(WHEEL_FRONT)
	var rear_rest := get_wheel_rest_position(WHEEL_REAR)

	# Frame, battery, seat.
	_box(_visual_root, Vector3(0.10, 0.26, wheelbase * 0.55), Vector3(0.0, 0.0, 0.0), frame_mat)
	_box(_visual_root, Vector3(0.14, 0.20, wheelbase * 0.28), Vector3(0.0, -0.06, -0.02), dark_mat)
	_box(_visual_root, Vector3(0.17, 0.06, wheelbase * 0.42), Vector3(0.0, 0.22, wheelbase * 0.20), dark_mat)

	# Wheels: tyre cylinder + rim cross so spin is visible.
	for i in 2:
		var radius := get_wheel_radius(i)
		var width: float = (spec.front_wheel if i == 0 else spec.rear_wheel).tire_width
		var wheel := Node3D.new()
		wheel.name = "WheelFront" if i == 0 else "WheelRear"
		_visual_root.add_child(wheel)
		var tyre := CylinderMesh.new()
		tyre.top_radius = radius
		tyre.bottom_radius = radius
		tyre.height = width
		tyre.radial_segments = 20
		tyre.rings = 1
		var tyre_node := _mesh(wheel, tyre, Vector3.ZERO, dark_mat)
		tyre_node.rotation.z = PI * 0.5
		_box(wheel, Vector3(width * 1.15, radius * 1.5, 0.04), Vector3.ZERO, rim_mat)
		_box(wheel, Vector3(width * 1.15, 0.04, radius * 1.5), Vector3.ZERO, rim_mat)
		_wheel_nodes.append(wheel)

	# Fork: legs run from the axle up the head axis; bars on top.
	_fork = Node3D.new()
	_fork.name = "Fork"
	_visual_root.add_child(_fork)
	var fork_len := 0.78
	var tilt := Basis(Vector3.RIGHT, PI * 0.5 - deg_to_rad(geo.head_angle_deg))
	for side: float in [-1.0, 1.0]:
		var leg := _box(_fork, Vector3(0.035, fork_len, 0.035), Vector3.ZERO, metal_mat)
		leg.transform = Transform3D(tilt, _steer_axis * fork_len * 0.5 + Vector3(side * 0.085, 0.0, 0.0))
	_box(_fork, Vector3(0.70, 0.03, 0.03), _steer_axis * (fork_len + 0.05), dark_mat)

	# Swingarm.
	_swing_pivot = Vector3(0.0, -0.10, wheelbase * 0.10)
	_swingarm = Node3D.new()
	_swingarm.name = "Swingarm"
	_visual_root.add_child(_swingarm)
	var arm_len := (rear_rest - _swing_pivot).length()
	_box(_swingarm, Vector3(0.12, 0.05, arm_len), Vector3(0.0, 0.0, -arm_len * 0.5), metal_mat)

	# Rider: torso + head + helmet-ish sphere, shifted by telemetry.
	_rider = Node3D.new()
	_rider.name = "Rider"
	_visual_root.add_child(_rider)
	_rider_rest = Vector3(0.0, 0.52, wheelbase * 0.10)
	var rider_mat := _material(rider_color, 0.8)
	var torso := CapsuleMesh.new()
	torso.radius = 0.16
	torso.height = 0.62
	torso.radial_segments = 12
	torso.rings = 3
	var torso_node := _mesh(_rider, torso, Vector3.ZERO, rider_mat)
	torso_node.rotation.x = deg_to_rad(-22.0)
	var head := SphereMesh.new()
	head.radius = 0.13
	head.height = 0.26
	head.radial_segments = 12
	head.rings = 6
	_mesh(_rider, head, Vector3(0.0, 0.42, -0.17), _material(Color(0.9, 0.9, 0.92), 0.3))
	# Tail-light block marks the rear so orientation reads at a glance.
	_box(_visual_root, Vector3(0.10, 0.04, 0.04), Vector3(0.0, 0.20, rear_rest.z * 0.95),
			_material(Color(1.0, 0.1, 0.05), 0.4, 0.0, 2.0))
	_box(_visual_root, Vector3(0.08, 0.08, 0.04), Vector3(0.0, 0.28, front_rest.z * 0.72),
			_material(Color(1.0, 1.0, 0.9), 0.3, 0.0, 1.5))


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

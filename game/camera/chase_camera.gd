class_name ChaseCamera
extends Camera3D
## Smoothed chase camera. Follows the heading the bike is travelling in (not
## its lean or pitch), widens the FOV with speed.

@export var target_path: NodePath
@export var distance := 4.4
@export var height := 1.55
@export var look_ahead := 2.5
@export var look_height := 0.45
## Higher = stiffer follow.
@export var position_stiffness := 7.0
@export var heading_stiffness := 4.0
@export var base_fov := 66.0
@export var max_fov := 90.0
## Speed (m/s) at which max_fov is reached.
@export var fov_speed := 38.0
## Fraction of the bike's lean the camera rolls with.
@export_range(0.0, 1.0, 0.01) var roll_follow := 0.12

var _target: RigidBody3D
var _heading := Vector3.FORWARD
var _fov := 66.0


func _ready() -> void:
	# Moved every rendered frame from the target's interpolated transform.
	physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	top_level = true
	_target = get_node_or_null(target_path) as RigidBody3D
	if _target == null:
		_target = get_tree().get_first_node_in_group(&"player_bike") as RigidBody3D
	_fov = base_fov
	snap()


## Jump straight behind the target (after a reset/teleport).
func snap() -> void:
	if _target == null:
		return
	var xf := _target.global_transform
	_heading = _flat(-xf.basis.z, Vector3.FORWARD)
	global_position = xf.origin - _heading * distance + Vector3.UP * height
	look_at(xf.origin + _heading * look_ahead + Vector3.UP * look_height, Vector3.UP)


func _process(delta: float) -> void:
	if _target == null:
		return
	var xf := _target.get_global_transform_interpolated()
	var vel := _target.linear_velocity
	var speed := vel.length()

	# Blend from "where the bike points" at walking pace to "where it is going".
	var facing := _flat(-xf.basis.z, _heading)
	var travel := _flat(vel, facing)
	var want := facing.slerp(travel, smoothstep(2.0, 8.0, speed)) if facing.dot(travel) > -0.95 else facing
	_heading = _heading.slerp(want, 1.0 - exp(-heading_stiffness * delta)).normalized()

	# Look-back: same rig, mirrored through the bike.
	var view := -_heading if Input.is_action_pressed(&"look_back") else _heading

	var desired := xf.origin - view * distance + Vector3.UP * height
	global_position = global_position.lerp(desired, 1.0 - exp(-position_stiffness * delta))

	var look_target := xf.origin + view * look_ahead + Vector3.UP * look_height
	if global_position.distance_squared_to(look_target) > 0.01:
		look_at(look_target, Vector3.UP)
		var lean := -asin(clampf(xf.basis.x.y, -1.0, 1.0))
		rotate_object_local(Vector3.FORWARD, lean * roll_follow)

	var target_fov := lerpf(base_fov, max_fov, clampf(speed / fov_speed, 0.0, 1.0))
	_fov = lerpf(_fov, target_fov, 1.0 - exp(-3.0 * delta))
	fov = _fov


static func _flat(v: Vector3, fallback: Vector3) -> Vector3:
	var f := Vector3(v.x, 0.0, v.z)
	return f.normalized() if f.length_squared() > 0.0001 else fallback

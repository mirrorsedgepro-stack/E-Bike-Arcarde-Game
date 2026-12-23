class_name RiderMounts
extends Resource
## Where the rider touches the bike. Bike body frame (origin = bike+rider
## centre of mass, +X right, +Y up, -Z forward), metres, steering straight.
##
## RiderRig derives one from the bike's geometry (from_bike) unless its
## `mounts` export is set; make a .tres per bike model once real meshes exist.

## Centre of each grip.
@export var grip_left := Vector3(-0.31, 0.50, -0.28)
@export var grip_right := Vector3(0.31, 0.50, -0.28)
## Top of each footpeg (where the ball of the foot sits).
@export var peg_left := Vector3(-0.16, -0.20, 0.10)
@export var peg_right := Vector3(0.16, -0.20, 0.10)
## Seat surface under the rider's hips when seated.
@export var seat := Vector3(0.0, 0.27, 0.18)
## Rear of the seat / grab handle (seat-grab trick).
@export var tail_grab := Vector3(0.0, 0.27, 0.50)
## Any point on the steering axis, and the axis (pointing up the head tube).
@export var steer_pivot := Vector3(0.0, -0.28, -0.68)
@export var steer_axis := Vector3(0.0, 0.899, 0.438)
## True: the grips ride up and down with the front axle (matches a placeholder
## bike whose bar is parented to the fork lowers). False: grips are fixed to
## the sprung chassis, as on a real bike.
@export var grips_follow_front_axle := false


## Defaults from the bike's geometry. `bike` is duck-typed: it needs
## get_wheel_rest_position(i), get_wheel_radius(i), get_steer_axis().
static func from_bike(bike: Node) -> RiderMounts:
	var m := RiderMounts.new()
	if bike == null or not bike.has_method(&"get_wheel_rest_position"):
		return m
	var front: Vector3 = bike.get_wheel_rest_position(0)
	var rear: Vector3 = bike.get_wheel_rest_position(1)
	var wheelbase := absf(rear.z - front.z)
	var rear_radius: float = bike.get_wheel_radius(1) if bike.has_method(&"get_wheel_radius") else 0.34
	var axis := Vector3(0.0, 0.899, 0.438)
	if bike.has_method(&"get_steer_axis"):
		axis = bike.get_steer_axis()
		if axis.length_squared() < 0.01:
			axis = Vector3(0.0, 0.899, 0.438)
		axis = axis.normalized()
		if axis.y < 0.0:
			axis = -axis
	m.steer_axis = axis
	m.steer_pivot = front
	# Bar clamp 0.83 m up the steering axis from the axle (PlayerBike's fork),
	# grips 0.31 m either side, swept slightly up and back.
	var bar := front + axis * 0.83
	m.grip_left = bar + Vector3(-0.31, 0.02, 0.03)
	m.grip_right = bar + Vector3(0.31, 0.02, 0.03)
	# Pegs a little above rear-axle height, just behind the centre of mass.
	var peg_y := rear.y + rear_radius * 0.24
	var peg_z := wheelbase * 0.08
	m.peg_left = Vector3(-0.16, peg_y, peg_z)
	m.peg_right = Vector3(0.16, peg_y, peg_z)
	# Seat: PlayerBike's seat box is 0.25 above the origin; keep at least a
	# sensible seat-to-peg distance for small bikes.
	m.seat = Vector3(0.0, maxf(0.27, peg_y + 0.46), wheelbase * 0.14)
	m.tail_grab = Vector3(0.0, m.seat.y, wheelbase * 0.40)
	return m

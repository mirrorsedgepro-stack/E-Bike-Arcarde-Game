class_name RiderRagdoll
extends Node3D
## Lightweight physical ragdoll for a bail: 11 capsule RigidBody3Ds (plus a
## boot capsule on each lower leg) joined
## with cone-twist (spine, neck, shoulders, hips) and limited hinge (elbows,
## knees) joints. Built from a snapshot of joint positions + velocities, so
## it starts exactly in the pose and motion the IK rider had.
##
## The node is `top_level` (world space) whatever it is parented to. It has no
## meshes: RiderRig reads the body transforms and poses its skeleton from
## them. Bodies collide with the world only (not the bike, not each other).
##
## Jolt notes: joints are created in the spawn pose, which is their zero, so
## hinge limits are offset by the bend the knee/elbow already has. Godot's
## hinge angle is measured as body A relative to B about the joint's +Z.

signal settled

enum Point {
	PELVIS, CHEST, NECK, HEAD_TOP,
	SHOULDER_L, ELBOW_L, HAND_L, SHOULDER_R, ELBOW_R, HAND_R,
	HIP_L, KNEE_L, FOOT_L, HIP_R, KNEE_R, FOOT_R,
	COUNT,
	## Optional (boot tips): points arrays of size COUNT_WITH_TOES add a boot
	## collider to each lower leg.
	TOE_L = COUNT, TOE_R, COUNT_WITH_TOES,
}
enum Seg {
	PELVIS, CHEST, HEAD,
	UPPER_ARM_L, LOWER_ARM_L, UPPER_ARM_R, LOWER_ARM_R,
	UPPER_LEG_L, LOWER_LEG_L, UPPER_LEG_R, LOWER_LEG_R,
	COUNT,
}
enum JointKind { NONE, CONE, ELBOW, KNEE }

## [name, point a, point b, radius m, mass fraction, parent segment,
##  joint kind, swing deg, twist deg]
const SEGMENTS: Array = [
	# Mass split after Winter (2009): pelvis + abdomen 28.1 %, thorax 21.6 %,
	# head + neck 8.1 %, upper arm 2.8 %, forearm + hand 2.2 %, thigh 10 %,
	# shank + foot 6.1 % (sums to 1; build() normalises anyway). Radii match
	# RiderMeshBuilder's body (helmet, boots included).
	["Pelvis", Point.PELVIS, Point.CHEST, 0.128, 0.281, -1, JointKind.NONE, 0.0, 0.0],
	["Chest", Point.CHEST, Point.NECK, 0.142, 0.216, Seg.PELVIS, JointKind.CONE, 28.0, 22.0],
	["Head", Point.NECK, Point.HEAD_TOP, 0.130, 0.081, Seg.CHEST, JointKind.CONE, 38.0, 35.0],
	["UpperArmL", Point.SHOULDER_L, Point.ELBOW_L, 0.052, 0.028, Seg.CHEST, JointKind.CONE, 80.0, 45.0],
	["LowerArmL", Point.ELBOW_L, Point.HAND_L, 0.042, 0.022, Seg.UPPER_ARM_L, JointKind.ELBOW, 0.0, 0.0],
	["UpperArmR", Point.SHOULDER_R, Point.ELBOW_R, 0.052, 0.028, Seg.CHEST, JointKind.CONE, 80.0, 45.0],
	["LowerArmR", Point.ELBOW_R, Point.HAND_R, 0.042, 0.022, Seg.UPPER_ARM_R, JointKind.ELBOW, 0.0, 0.0],
	["UpperLegL", Point.HIP_L, Point.KNEE_L, 0.080, 0.100, Seg.PELVIS, JointKind.CONE, 60.0, 22.0],
	["LowerLegL", Point.KNEE_L, Point.FOOT_L, 0.058, 0.061, Seg.UPPER_LEG_L, JointKind.KNEE, 0.0, 0.0],
	["UpperLegR", Point.HIP_R, Point.KNEE_R, 0.080, 0.100, Seg.PELVIS, JointKind.CONE, 60.0, 22.0],
	["LowerLegR", Point.KNEE_R, Point.FOOT_R, 0.058, 0.061, Seg.UPPER_LEG_R, JointKind.KNEE, 0.0, 0.0],
]
const BOOT_RADIUS := 0.045

const MAX_FLEX := deg_to_rad(140.0)     # knee / elbow, from straight
const HYPEREXTEND := deg_to_rad(4.0)

## Physics layer bit of the ragdoll bodies (default layer 3) and what they hit.
var body_layer := 4
var body_mask := 1
var linear_damp := 0.12
var angular_damp := 1.4
var friction := 0.8
## Limb speed relative to the mean is capped at spawn so a teleporting IK
## target cannot launch an arm.
var max_relative_speed := 9.0
var max_spin := 14.0
var settle_speed := 0.30      # m/s, fastest body
var settle_time := 0.5        # s below settle_speed
## Seconds after settling until the bodies are frozen (guaranteed zero cost).
var freeze_after := 1.5

var bodies: Array[RigidBody3D] = []
var joints: Array[Joint3D] = []

var _age := 0.0
var _still := 0.0
var _settled := false
var _frozen := false
var _max_speed := 0.0


func _init() -> void:
	top_level = true
	name = "RiderRagdoll"


## points / velocities: world space, indexed by Point. `right` = the rider's
## right-hand direction (world), used to orient the capsules and as the
## fallback knee/elbow axis.
func build(points: PackedVector3Array, velocities: PackedVector3Array, total_mass: float, right: Vector3) -> void:
	assert(bodies.is_empty(), "RiderRagdoll.build() called twice")
	assert(points.size() >= Point.COUNT and velocities.size() >= Point.COUNT)
	var point_count := mini(points.size(), velocities.size())
	transform = Transform3D.IDENTITY
	if right.length_squared() < 0.01 or not right.is_finite():
		right = Vector3.RIGHT
	right = right.normalized()

	var mean_v := Vector3.ZERO
	for i in point_count:
		mean_v += velocities[i]
	mean_v /= float(point_count)
	if not mean_v.is_finite():
		mean_v = Vector3.ZERO

	var fraction_sum := 0.0
	for seg: Array in SEGMENTS:
		fraction_sum += seg[4]

	var material := PhysicsMaterial.new()
	material.friction = friction
	material.bounce = 0.0

	for seg: Array in SEGMENTS:
		var a := points[seg[1]]
		var b := points[seg[2]]
		var radius: float = seg[3]
		var axis := b - a
		var length := axis.length()
		var y := axis / length if length > 1e-4 and is_finite(length) else Vector3.UP
		if not is_finite(length):
			length = 0.2
			a = Vector3.ZERO
			b = Vector3.UP * length

		var body := RigidBody3D.new()
		body.name = seg[0]
		body.transform = Transform3D(_basis_along(y, right), (a + b) * 0.5)
		body.mass = total_mass * float(seg[4]) / fraction_sum
		body.collision_layer = body_layer
		body.collision_mask = body_mask
		body.physics_material_override = material
		body.linear_damp = linear_damp
		body.angular_damp = angular_damp
		body.continuous_cd = true
		body.can_sleep = true

		var va := _limit_velocity(velocities[seg[1]], mean_v)
		var vb := _limit_velocity(velocities[seg[2]], mean_v)
		body.linear_velocity = (va + vb) * 0.5
		if length > 0.02:
			var spin := axis.cross(vb - va) / (length * length)
			body.angular_velocity = spin.limit_length(max_spin)

		var shape := CapsuleShape3D.new()
		shape.radius = radius
		shape.height = maxf(length + radius, radius * 2.0 + 0.02)
		var collider := CollisionShape3D.new()
		collider.shape = shape
		body.add_child(collider)
		add_child(body)
		bodies.append(body)

	# Boots: a second capsule on each lower leg, ankle -> toe.
	if points.size() >= Point.COUNT_WITH_TOES:
		for side: int in 2:
			var ankle := points[Point.FOOT_L if side == 0 else Point.FOOT_R]
			var toe := points[Point.TOE_L if side == 0 else Point.TOE_R]
			var span := toe - ankle
			var span_len := span.length()
			if not is_finite(span_len) or span_len < 0.05:
				continue
			var body := bodies[Seg.LOWER_LEG_L if side == 0 else Seg.LOWER_LEG_R]
			var boot := CapsuleShape3D.new()
			boot.radius = BOOT_RADIUS
			boot.height = span_len + BOOT_RADIUS
			var boot_collider := CollisionShape3D.new()
			boot_collider.shape = boot
			boot_collider.transform = body.transform.affine_inverse() * Transform3D(
					_basis_along(span / span_len, right), ankle + span * 0.55)
			body.add_child(boot_collider)

	for i in SEGMENTS.size():
		var seg: Array = SEGMENTS[i]
		var kind: int = seg[6]
		if kind == JointKind.NONE:
			continue
		var parent_seg: Array = SEGMENTS[seg[5]]
		var pivot := points[seg[1]]
		var child_dir := _dir(points[seg[1]], points[seg[2]], Vector3.DOWN)
		var joint: Joint3D
		if kind == JointKind.CONE:
			var cone := ConeTwistJoint3D.new()
			# Twist axis (joint +X) along the child bone.
			var x := child_dir
			var z := x.cross(right)
			if z.length_squared() < 1e-4:
				z = x.cross(Vector3.UP)
			z = z.normalized()
			cone.transform = Transform3D(Basis(x, z.cross(x), z), pivot)
			cone.swing_span = deg_to_rad(seg[7])
			cone.twist_span = deg_to_rad(seg[8])
			joint = cone
		else:
			var hinge := HingeJoint3D.new()
			var parent_dir := _dir(points[parent_seg[1]], points[parent_seg[2]], Vector3.DOWN)
			# Axis the lower bone is already bent about; straight limb: knees
			# fold backward (-right for a hanging leg), elbows forward.
			var n := parent_dir.cross(child_dir)
			var bend := 0.0
			if n.length() > 0.05:
				bend = parent_dir.angle_to(child_dir)
				n = n.normalized()
			else:
				n = -right if kind == JointKind.KNEE else right
				n = (n - parent_dir * n.dot(parent_dir)).normalized()
			var x := parent_dir.cross(n).normalized()
			hinge.transform = Transform3D(Basis(x, n.cross(x), n), pivot)
			hinge.set_flag(HingeJoint3D.FLAG_USE_LIMIT, true)
			# Godot measures A relative to B: more flex of the child = negative.
			hinge.set_param(HingeJoint3D.PARAM_LIMIT_UPPER, bend + HYPEREXTEND)
			hinge.set_param(HingeJoint3D.PARAM_LIMIT_LOWER, -maxf(MAX_FLEX - bend, 0.0))
			joint = hinge
		joint.name = "Joint" + str(seg[0])
		joint.node_a = NodePath("../" + str(parent_seg[0]))
		joint.node_b = NodePath("../" + str(seg[0]))
		add_child(joint)
		joints.append(joint)


func get_body_count() -> int:
	return bodies.size()


func get_total_mass() -> float:
	var m := 0.0
	for body in bodies:
		m += body.mass
	return m


## Fastest body, m/s (updated every physics tick).
func get_max_speed() -> float:
	return _max_speed


func is_settled() -> bool:
	return _settled


func is_frozen() -> bool:
	return _frozen


func get_lowest_point() -> float:
	var y := INF
	for body in bodies:
		y = minf(y, body.global_position.y)
	return y


func _physics_process(delta: float) -> void:
	if _frozen or bodies.is_empty():
		return
	_age += delta
	var fastest := 0.0
	var asleep := true
	var finite := true
	for body in bodies:
		var v := body.linear_velocity
		if not (v.is_finite() and body.global_position.is_finite()):
			finite = false
			break
		fastest = maxf(fastest, v.length())
		if not body.sleeping:
			asleep = false
	_max_speed = fastest
	if not finite:
		push_warning("RiderRagdoll: non-finite body state, freezing")
		_freeze()
		_settle()
		return
	_still = _still + delta if fastest < settle_speed else 0.0
	if not _settled and _age > 0.4 and (_still >= settle_time or asleep):
		_settle()
	if _settled and (_still >= settle_time + freeze_after or asleep):
		_freeze()


func _settle() -> void:
	if not _settled:
		_settled = true
		settled.emit()


func _freeze() -> void:
	_frozen = true
	_max_speed = 0.0
	for body in bodies:
		body.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
		body.freeze = true


func _limit_velocity(v: Vector3, mean: Vector3) -> Vector3:
	if not v.is_finite():
		return mean
	return mean + (v - mean).limit_length(max_relative_speed)


static func _dir(a: Vector3, b: Vector3, fallback: Vector3) -> Vector3:
	var d := b - a
	var l := d.length()
	return d / l if l > 1e-4 and is_finite(l) else fallback


## Orthonormal basis with +Y along `y`, +X as close to `right` as possible.
static func _basis_along(y: Vector3, right: Vector3) -> Basis:
	var z := right.cross(y)
	if z.length_squared() < 1e-4:
		z = Vector3.FORWARD.cross(y)
		if z.length_squared() < 1e-4:
			z = Vector3.RIGHT.cross(y)
	z = z.normalized()
	return Basis(y.cross(z), y, z)

class_name NetBikeSource
extends NetSnapshotSource
## Captures the local player's bike: an EBikeBody3D found by group
## "player_bike" (duck-typed: any Node3D with get_telemetry(); nothing here
## names the GDExtension class, so this parses without it), plus the rider rig
## in group "player_rider" for the trick pose.

const P := preload("res://net/net_protocol.gd")

var tree: SceneTree
var bike: Node3D
var rider: Node
## Set true for one capture after reset_bike() / a respawn so remote views
## snap instead of interpolating. Also raised automatically on a > 8 m jump.
var teleport_pending := false
## Headlight state (no light system yet): replicated as BF_LIGHTS.
var lights_on := false
## Ship the optional raw IK block (set `ik_provider` to a Callable returning
## 6 body-frame Vector3 targets: hand L/R, foot L/R, pelvis, head).
var send_raw_ik := false
var ik_provider := Callable()

var _has_steer := false
var _has_throttle := false
var _last_pos := Vector3.ZERO
var _have_last := false
var _landing_count := 0
var _was_airborne := false
var _find_cooldown := 0


func _init(p_tree: SceneTree = null) -> void:
	tree = p_tree


func set_bike(node: Node3D) -> void:
	bike = node
	_have_last = false
	if bike != null:
		_has_steer = bike.has_method(&"get_steer_angle")
		_has_throttle = &"throttle" in bike


func capture(out: NetBikeSnapshot, origin: Vector3) -> bool:
	if not is_instance_valid(bike):
		bike = null
		if tree == null:
			return false
		_find_cooldown -= 1
		if _find_cooldown > 0:
			return false
		_find_cooldown = 30
		set_bike(tree.get_first_node_in_group(&"player_bike") as Node3D)
		if bike == null:
			return false
	if not bike.has_method(&"get_telemetry"):
		return false
	if not is_instance_valid(rider) and tree != null:
		rider = tree.get_first_node_in_group(&"player_rider")

	var t: Dictionary = bike.call(&"get_telemetry")
	var xf := bike.global_transform
	out.set_position(xf.origin, origin)
	out.rot = xf.basis.get_rotation_quaternion()
	var lv: Variant = bike.get(&"linear_velocity")
	var av: Variant = bike.get(&"angular_velocity")
	out.lin_vel = lv if typeof(lv) == TYPE_VECTOR3 else Vector3.ZERO
	out.ang_vel = av if typeof(av) == TYPE_VECTOR3 else Vector3.ZERO
	out.steer = bike.call(&"get_steer_angle") if _has_steer else float(t.get(&"steer_angle", 0.0))
	out.fork = t.get(&"front_susp_travel_norm", 0.0)
	out.shock = t.get(&"rear_susp_travel_norm", 0.0)
	out.spin_front = t.get(&"front_spin", 0.0)
	out.spin_rear = t.get(&"rear_spin", 0.0)
	out.throttle = bike.get(&"throttle") if _has_throttle else 0.0
	out.motor_rpm = t.get(&"motor_rpm", 0.0)
	out.slip_front = clampf(t.get(&"front_slip_ratio", 0.0), -2.0, 2.0)
	out.slip_rear = clampf(t.get(&"rear_slip_ratio", 0.0), -2.0, 2.0)
	out.surf_front = t.get(&"front_surface", 0)
	out.surf_rear = t.get(&"rear_surface", 0)
	out.tail_surface = t.get(&"tail_surface", 0)
	out.crash_reason = t.get(&"crash_reason", 0)
	out.tail_scrape_speed = t.get(&"tail_scrape_speed", 0.0)
	out.landing_impact = t.get(&"landing_impact", 0.0)
	out.wheel_torque = t.get(&"wheel_torque", 0.0)
	out.drift_angle = t.get(&"drift_angle", 0.0)
	out.rider_offset = t.get(&"rider_offset", Vector3.ZERO)

	var airborne: bool = t.get(&"airborne", false)
	if t.has(&"landing_count"):
		_landing_count = t[&"landing_count"]
	elif _was_airborne and not airborne:
		_landing_count += 1
	_was_airborne = airborne
	out.landing_count = _landing_count & 0xFF

	var f := 0
	if t.get(&"front_grounded", false): f |= P.BF_FRONT_GROUNDED
	if t.get(&"rear_grounded", false): f |= P.BF_REAR_GROUNDED
	if airborne: f |= P.BF_AIRBORNE
	if t.get(&"tail_contact", false): f |= P.BF_TAIL_CONTACT
	if t.get(&"crashed", false): f |= P.BF_CRASHED
	if t.get(&"front_locked", false): f |= P.BF_FRONT_LOCKED
	if t.get(&"rear_locked", false): f |= P.BF_REAR_LOCKED
	if t.get(&"front_bottomed", false): f |= P.BF_FRONT_BOTTOMED
	if t.get(&"rear_bottomed", false): f |= P.BF_REAR_BOTTOMED
	if float(t.get(&"thermal_derate", 1.0)) < 0.999: f |= P.BF_DERATE
	if float(t.get(&"motor_temp_norm", 0.0)) > 0.9: f |= P.BF_OVERHEAT
	if float(t.get(&"accel_long", 0.0)) < -2.0: f |= P.BF_BRAKING
	if lights_on: f |= P.BF_LIGHTS
	if _have_last and xf.origin.distance_squared_to(_last_pos) > 64.0:
		teleport_pending = true
	if teleport_pending:
		f |= P.BF_TELEPORT
		teleport_pending = false
	_last_pos = xf.origin
	_have_last = true

	# Rider pose (contract: docs/PHASE2_CONTRACTS.md).
	out.trick_id = 0
	out.trick_phase = 0
	out.trick_mirror = false
	out.feet_on_pegs = 2
	out.hands_on_bars = 2
	out.extension = 0.0
	out.leg_out = 0.0
	if rider != null and rider.has_method(&"get_trick_state"):
		var ts: Dictionary = rider.call(&"get_trick_state")
		out.trick_id = P.trick_to_id(ts.get(&"trick", &""))
		out.trick_phase = ts.get(&"phase", 0)
		out.trick_mirror = ts.get(&"mirror", false)
		out.feet_on_pegs = ts.get(&"feet_on_pegs", 2)
		out.hands_on_bars = ts.get(&"hands_on_bars", 2)
		out.extension = ts.get(&"extension", 0.0)
		out.leg_out = ts.get(&"leg_out", 0.0)
		if rider.has_method(&"is_ragdolled") and rider.call(&"is_ragdolled"):
			f |= P.BF_RAGDOLL
	out.flags = f

	out.has_ik = false
	if send_raw_ik and ik_provider.is_valid():
		var targets: Variant = ik_provider.call()
		if typeof(targets) == TYPE_PACKED_VECTOR3_ARRAY and (targets as PackedVector3Array).size() == P.BIKE_IK_TARGETS:
			out.has_ik = true
			for i: int in P.BIKE_IK_TARGETS:
				out.ik[i] = targets[i]
	return true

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
## Set true for one capture after a deliberate reposition so remote views snap
## instead of interpolating and the server's sanity check lets it through.
## Raised automatically by `is_reposition()` for every reset_bike() / respawn /
## put-back that moves the bike further than physics could (the reset key,
## back-to-spawn, venue put-backs, event starts), so callers need not set it.
var teleport_pending := false
## Seconds between two captures; 0 = measure it in physics frames.
var capture_dt := 0.0
## Headlight state (no light system yet): replicated as BF_LIGHTS.
var lights_on := false
## Ship the optional raw IK block (set `ik_provider` to a Callable returning
## 6 body-frame Vector3 targets: hand L/R, foot L/R, pelvis, head).
var send_raw_ik := false
var ik_provider := Callable()

var _has_steer := false
var _has_throttle := false
var _last_pos := Vector3.ZERO
var _last_vel := Vector3.ZERO
var _last_frame := 0
var _have_last := false
var _landing_count := 0
var _was_airborne := false
var _find_cooldown := 0
var _has_controls := false         # steer / brakes / body_* inputs readable on the bike (EBikeBody3D)
var _has_crouch := false
var _grind: Node
var _scorer: Node
var _cover_tick := 0
var _covered := false
var _ray: PhysicsRayQueryParameters3D
## Physics layer of the map collision (MapSession.LAYER_WORLD) for the
## "under a roof" ray, and its length (WorldSimHost.COVER_RAY).
var world_layer := 1
var cover_ray_m := 45.0


func _init(p_tree: SceneTree = null) -> void:
	tree = p_tree


func set_bike(node: Node3D) -> void:
	bike = node
	_have_last = false
	if bike != null:
		_has_steer = bike.has_method(&"get_steer_angle")
		_has_throttle = &"throttle" in bike
		_has_controls = &"front_brake" in bike and &"rear_brake" in bike and &"body_lat" in bike \
				and &"body_fore" in bike and &"steer" in bike
		_has_crouch = &"crouch" in bike
		_grind = null


## True when the step from the last captured state to this one is not something
## the bike's physics did: the bike was put somewhere (reset, respawn, event
## start) or stopped / launched in one step. Such a snapshot carries
## BF_TELEPORT. The limits sit well inside the server's sanity checks
## (server_core.gd `_on_bike_state`: `teleport_slack_m` 6 m beyond 1.5 x the
## distance the speed allows, `max_accel` 400 m/s^2 over at least 50 ms), so
## every step the server would object to is flagged by an honest client:
##   server objects at  dist > 1.5 * S * dt + 6      (S = faster of the two speeds)
##   then               |pos - (prev + prev_vel * dt)| >= dist - S * dt > 0.5 * S * dt + 6
##   client flags at    that deviation > 0.5 * S * dt + P.TELEPORT_FLAG_SLACK_M (1 m).
## A bike that stops dead from S deviates by at most S * dt from its ballistic
## path, which stays under the limit up to send intervals of 1 m / (0.5 * S).
static func is_reposition(prev_pos: Vector3, prev_vel: Vector3, pos: Vector3, vel: Vector3,
		dt: float, crashed: bool = false) -> bool:
	var s := maxf(prev_vel.length(), vel.length())
	if pos.distance_to(prev_pos + prev_vel * dt) > 0.5 * s * dt + P.TELEPORT_FLAG_SLACK_M:
		return true
	return not crashed and (vel - prev_vel).length() > P.TELEPORT_FLAG_DV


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
	var frame := Engine.get_physics_frames()
	if _have_last:
		var dt := capture_dt
		if dt <= 0.0:
			dt = float(frame - _last_frame) / float(maxi(Engine.physics_ticks_per_second, 1))
			if dt <= 0.0:
				dt = 1.0 / 30.0
		if is_reposition(_last_pos, _last_vel, xf.origin + origin, out.lin_vel, dt, (f & P.BF_CRASHED) != 0):
			teleport_pending = true
	if teleport_pending:
		f |= P.BF_TELEPORT
		teleport_pending = false
	_last_pos = xf.origin + origin     # global: a floating-origin shift is not a jump
	_last_vel = out.lin_vel
	_last_frame = frame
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
	_capture_rider(out, t)

	out.has_ik = false
	if send_raw_ik and ik_provider.is_valid():
		var targets: Variant = ik_provider.call()
		if typeof(targets) == TYPE_PACKED_VECTOR3_ARRAY and (targets as PackedVector3Array).size() == P.BIKE_IK_TARGETS:
			out.has_ik = true
			for i: int in P.BIKE_IK_TARGETS:
				out.ik[i] = targets[i]
	return true


# Protocol 4 rider block: the rider's own inputs (so the remote rig shows the
# real brake fingers, weight shift and bar input instead of guessing them from
# the bike's motion), the grind, and the two facts the server's police AI
# cannot see in a snapshot: stunting and "under cover".
func _capture_rider(out: NetBikeSnapshot, t: Dictionary) -> void:
	if _has_controls:
		out.front_brake = clampf(bike.get(&"front_brake"), 0.0, 1.0)
		out.rear_brake = clampf(bike.get(&"rear_brake"), 0.0, 1.0)
		out.body_lat = clampf(bike.get(&"body_lat"), -1.0, 1.0)
		out.body_fore = clampf(bike.get(&"body_fore"), -1.0, 1.0)
		out.steer_input = clampf(bike.get(&"steer"), -1.0, 1.0)
	else:
		out.front_brake = 0.0
		out.rear_brake = 0.0
		out.body_lat = 0.0
		out.body_fore = 0.0
		out.steer_input = clampf(out.steer / 0.4, -1.0, 1.0)
	out.crouch = clampf(bike.get(&"crouch"), 0.0, 1.0) if _has_crouch else 0.0
	out.susp_speed = absf(float(t.get(&"front_susp_velocity", 0.0))) + absf(float(t.get(&"rear_susp_velocity", 0.0)))
	out.kit = 0
	out.stance_id = 0
	out.stance_mirror = false
	if rider != null:
		var kit: Variant = rider.get(&"kit_preset")
		if typeof(kit) == TYPE_INT and kit >= 0:
			out.kit = clampi(kit + 1, 0, 15)       # 0 = not sent
		# The wheelie stance being entered or held (StanceController phase 1 / 2).
		if rider.has_method(&"get_stance_state"):
			var ss: Dictionary = rider.call(&"get_stance_state")
			var phase := int(ss.get(&"phase", 0))
			if phase == 1 or phase == 2:
				out.stance_id = maxi(P.STANCE_IDS.find(StringName(str(ss.get(&"id", "")))), 0)
				out.stance_mirror = bool(ss.get(&"mirror", false))
	out.grinding = false
	out.grind_stance = 0
	out.grind_left = false
	if not is_instance_valid(_grind) and tree != null:
		_grind = null
		for g: Node in tree.get_nodes_in_group(&"grind_controller"):
			if g.get(&"bike") == bike or bike.is_ancestor_of(g):
				_grind = g
				break
	if _grind != null and _grind.has_method(&"get_grind_state"):
		var gs: Dictionary = _grind.call(&"get_grind_state")
		if bool(gs.get("grinding", false)):
			out.grinding = true
			out.grind_stance = maxi(P.GRIND_STANCES.find(StringName(str(gs.get("stance", "")))), 0)
			# The side the local rig's grind posture leans to (it follows the roll).
			if rider != null and rider.has_method(&"get_grind_pose_state"):
				out.grind_left = float((rider.call(&"get_grind_pose_state") as Dictionary).get(&"side", 1.0)) < 0.0
			else:
				out.grind_left = float(gs.get("roll_error_deg", 0.0)) < 0.0
	if not is_instance_valid(_scorer) and tree != null:
		_scorer = tree.get_first_node_in_group(&"stunt_scorer")
	out.stunting = false
	if _scorer != null:
		var det: Variant = _scorer.get(&"detector")
		if det != null and det.has_method(&"is_busy"):
			out.stunting = det.call(&"is_busy")
	# One upward ray on the world layer every 15th capture (4 Hz at 60 Hz).
	_cover_tick -= 1
	if _cover_tick <= 0 and bike.is_inside_tree():
		_cover_tick = 15
		if _ray == null:
			_ray = PhysicsRayQueryParameters3D.new()
			_ray.collision_mask = world_layer
		var pos := bike.global_position
		_ray.from = pos + Vector3(0.0, 2.2, 0.0)
		_ray.to = pos + Vector3(0.0, cover_ray_m, 0.0)
		var space := bike.get_world_3d().direct_space_state if bike.get_world_3d() != null else null
		_covered = space != null and not space.intersect_ray(_ray).is_empty()
	out.covered = _covered

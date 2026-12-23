extends SceneTree
## Headless test of the rider's body: the full-body mesh / skeleton, the joint
## limits over a sweep of everything the rig can be asked to do, the physical
## layer's response (direction and size) to braking, throttle, lean input,
## jumps and landings, frame-rate independence, and stability over a 60 s
## scripted ride with a crash, a ragdoll and a re-seat.
##
##   godot --headless --path game --import
##   godot --headless --path game -s res://tests/rider_body_test.gd
##
## Fake bikes (scripted motion + controls): no native extension needed. The
## ragdoll part runs real Jolt bodies for a few seconds.
## Exit code 0 = all cases passed, 1 = at least one failed.

const DT := 1.0 / 120.0
const B := RiderRig.B

var _failures := 0
var _checks := 0
var _case := ""


## Stand-in for EBikeBody3D: geometry, telemetry, real velocities and the
## control properties the rig reads.
class BodyBike:
	extends Node3D
	signal crashed(reason: int)
	var linear_velocity := Vector3.ZERO
	var angular_velocity := Vector3.ZERO
	var feet_off := 0.0
	var hands_off := 0.0
	var leg_out := 0.0
	var steer := 0.0
	var throttle := 0.0
	var front_brake := 0.0
	var rear_brake := 0.0
	var body_lat := 0.0
	var body_fore := 0.0
	var crouch := 0.0
	var steer_angle := 0.0
	var wheelbase := 1.26
	var com_height := 0.62
	var telemetry: Dictionary = {}
	## The grind controller contract: get_grind_state().
	var grind := {"grinding": false}

	func get_grind_state() -> Dictionary:
		return grind

	func _init() -> void:
		ride(0, 0.0)

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_steer_angle() -> float:
		return steer_angle

	func get_steer_axis() -> Vector3:
		return Vector3(0.0, sin(deg_to_rad(64.0)), cos(deg_to_rad(64.0)))

	func get_wheel_rest_position(wheel: int) -> Vector3:
		return Vector3(0.0, -com_height + 0.34, -0.54 * wheelbase if wheel == 0 else 0.46 * wheelbase)

	func get_wheel_transform(wheel: int) -> Transform3D:
		return Transform3D(Basis.IDENTITY, get_wheel_rest_position(wheel))

	func get_wheel_radius(_wheel: int) -> float:
		return 0.34

	func get_spec() -> Dictionary:
		return {"name": "fake", "rider": {"mass": 78.0, "shift_lat": 0.16, "shift_fore": 0.22, "shift_aft": 0.30},
			"geo": {"wheelbase": wheelbase, "com_height": com_height}}

	func ride(surface: int, speed: float) -> void:
		linear_velocity = global_basis * Vector3(0.0, 0.0, -speed) if is_inside_tree() else Vector3(0.0, 0.0, -speed)
		angular_velocity = Vector3.ZERO
		steer = 0.0; throttle = 0.0; front_brake = 0.0; rear_brake = 0.0
		body_lat = 0.0; body_fore = 0.0; crouch = 0.0; steer_angle = 0.0
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"steer_angle": 0.0, "drift_angle": 0.0, "yaw_rate": 0.0, "accel_long": 0.0,
			"airborne": false, "air_time": 0.0, "landing_impact": 0.0,
			"rider_offset": Vector3.ZERO, "crashed": false, "crash_reason": 0,
			"front_grounded": true, "rear_grounded": true,
			"front_surface": surface, "rear_surface": surface,
			"front_susp_velocity": 0.0, "rear_susp_velocity": 0.0,
			"rear_contact_point": global_position + Vector3(0.0, -com_height, 0.46 * wheelbase) if is_inside_tree() else Vector3(0.0, -com_height, 0.58),
			"rear_contact_normal": Vector3.UP,
		}

	func fly(on: bool, air_time := 0.5) -> void:
		telemetry["airborne"] = on
		telemetry["air_time"] = air_time if on else 0.0
		telemetry["front_grounded"] = not on
		telemetry["rear_grounded"] = not on


## A bike with no control properties at all (AI / remote): the rig must
## estimate what the rider is doing from the motion.
class MuteBike:
	extends Node3D
	var linear_velocity := Vector3.ZERO
	var angular_velocity := Vector3.ZERO
	var telemetry: Dictionary = {}

	func get_telemetry() -> Dictionary:
		return telemetry


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	_test_mesh_and_skeleton()
	_test_response()
	_test_frame_rate_independence()
	_test_joint_sweep()
	_test_fallback_controls()
	_test_ragdoll_build()
	_test_cost()
	await _test_long_ride()
	print("rider body test: %d checks, %d failed" % [_checks, _failures])
	print("RIDER BODY: %s" % ("PASS" if _failures == 0 else "FAIL"))
	quit(0 if _failures == 0 else 1)


func _check(ok: bool, message: String) -> void:
	_checks += 1
	if not ok:
		_failures += 1
		print("  FAIL [%s] %s" % [_case, message])


func _make(wheelbase := 1.26, com_height := 0.62) -> Array:
	var bike := BodyBike.new()
	bike.wheelbase = wheelbase
	bike.com_height = com_height
	root.add_child(bike)
	bike.global_position = Vector3(0.0, com_height, 0.0)
	bike.ride(0, 12.0)
	var rig := RiderRig.new()
	rig.foot_down_when_stopped = false
	bike.add_child(rig)
	rig.set_physics_process(false)
	return [bike, rig]


## Ticks the rig; `accel` (bike axes) really changes the bike's velocity.
func _tick(bike: Node3D, rig: RiderRig, seconds: float, accel := Vector3.ZERO, free_fall := false, dt := DT) -> void:
	for i in roundi(seconds / dt):
		var a := bike.global_basis * accel
		if free_fall:
			a += Vector3.DOWN * 9.81
		bike.linear_velocity += a * dt
		rig._physics_process(dt)


## Interior angle at the middle joint, degrees (180 = straight).
func _joint_angle(rig: RiderRig, upper: int) -> float:
	var a := rig.get_bone_position(upper)
	var m := rig.get_bone_position(upper + 1)
	var e := rig.get_bone_position(upper + 2)
	return rad_to_deg((a - m).angle_to(e - m))


func _pose_finite(rig: RiderRig) -> bool:
	var skel := rig.get_skeleton()
	for i in skel.get_bone_count():
		var pose := skel.get_bone_pose(i)
		if not (pose.origin.is_finite() and pose.basis.x.is_finite() and pose.basis.y.is_finite() and pose.basis.z.is_finite()):
			return false
	for i in B.COUNT:
		if not rig.get_bone_position(i).is_finite():
			return false
	return true


# ---------------------------------------------------------------- cases ----

func _test_mesh_and_skeleton() -> void:
	_case = "body: mesh + skeleton"
	var made := _make()
	var bike: BodyBike = made[0]
	var rig: RiderRig = made[1]
	var skel := rig.get_skeleton()
	_check(skel.get_bone_count() == B.COUNT, "skeleton has %d bones, expected %d" % [skel.get_bone_count(), B.COUNT])
	# A whole human: every part has a bone.
	for part: StringName in [&"pelvis", &"spine", &"chest", &"neck", &"head", &"upper_arm_l", &"lower_arm_l", &"hand_l",
			&"fingers_l", &"upper_arm_r", &"lower_arm_r", &"hand_r", &"fingers_r", &"upper_leg_l", &"lower_leg_l",
			&"foot_l", &"upper_leg_r", &"lower_leg_r", &"foot_r"]:
		_check(skel.find_bone(part) >= 0, "no bone '%s'" % part)
	var rest: Array[Vector3] = []
	for i in B.COUNT:
		rest.append(skel.get_bone_global_rest(skel.find_bone(RiderRig.BONE_NAMES[i])).origin)
	# Segment lengths of a 1.78 m adult (anthropometric ranges, metres).
	var lengths := {
		"thigh": [rest[B.UPPER_LEG_L].distance_to(rest[B.LOWER_LEG_L]), 0.40, 0.47],
		"shin": [rest[B.LOWER_LEG_L].distance_to(rest[B.FOOT_L]), 0.39, 0.46],
		"upper arm": [rest[B.UPPER_ARM_L].distance_to(rest[B.LOWER_ARM_L]), 0.28, 0.35],
		"forearm": [rest[B.LOWER_ARM_L].distance_to(rest[B.HAND_L]), 0.24, 0.29],
		"hip width": [rest[B.UPPER_LEG_L].distance_to(rest[B.UPPER_LEG_R]), 0.15, 0.22],
		"shoulder width": [rest[B.UPPER_ARM_L].distance_to(rest[B.UPPER_ARM_R]), 0.34, 0.42],
		"torso (hip to shoulder)": [rest[B.UPPER_ARM_L].y - rest[B.UPPER_LEG_L].y, 0.44, 0.54],
		"hip height": [rest[B.UPPER_LEG_L].y, 0.90, 0.98],
		"standing height": [rest[B.HEAD].y + RiderRig.HEAD_LEN, 1.76, 1.80],
	}
	var line := ""
	for key: String in lengths:
		var v: Array = lengths[key]
		_check(v[0] >= v[1] and v[0] <= v[2], "%s %.3f m outside %.2f..%.2f" % [key, v[0], v[1], v[2]])
		line += "%s %.3f, " % [key, v[0]]
	print("  segments: " + line.trim_suffix(", "))
	for pair: Array in [[B.UPPER_ARM_L, B.UPPER_ARM_R], [B.LOWER_ARM_L, B.LOWER_ARM_R], [B.UPPER_LEG_L, B.UPPER_LEG_R], [B.FOOT_L, B.FOOT_R]]:
		_check(rest[pair[0]].is_equal_approx(rest[pair[1]] * Vector3(-1.0, 1.0, 1.0)), "bones %d / %d are not mirror images" % pair)

	# Mesh: one skinned surface per LOD, inside the budget, every bone carries skin.
	var counts: Array[int] = []
	for far: bool in [false, true]:
		var mi := rig.get_mesh_instance(far)
		_check(mi != null and mi.mesh != null and mi.skin != null, "LOD %d mesh missing or not skinned" % int(far))
		if mi == null or mi.mesh == null:
			continue
		_check(mi.mesh.get_surface_count() == 1, "LOD %d has %d surfaces (draw calls)" % [int(far), mi.mesh.get_surface_count()])
		var arrays := mi.mesh.surface_get_arrays(0)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
		var bones: PackedInt32Array = arrays[Mesh.ARRAY_BONES]
		var weights: PackedFloat32Array = arrays[Mesh.ARRAY_WEIGHTS]
		var tris := (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
		counts.append(tris)
		var per_bone := PackedInt32Array()
		per_bone.resize(B.COUNT)
		var lo := Vector3.INF
		var hi := -Vector3.INF
		var bad := 0
		for v in verts.size():
			lo = lo.min(verts[v])
			hi = hi.max(verts[v])
			if not (normals[v].is_finite() and absf(normals[v].length() - 1.0) < 0.01):
				bad += 1
			var sum := 0.0
			for k in 4:
				sum += weights[v * 4 + k]
				if weights[v * 4 + k] > 0.3:
					per_bone[bones[v * 4 + k]] += 1
			if absf(sum - 1.0) > 0.01:
				bad += 1
		_check(bad == 0, "LOD %d: %d vertices with a bad normal or weights not summing to 1" % [int(far), bad])
		for i in B.COUNT:
			_check(per_bone[i] >= 4, "LOD %d: bone '%s' carries only %d vertices" % [int(far), RiderRig.BONE_NAMES[i], per_bone[i]])
		# Rest-pose silhouette: helmet above 1.78, boots on the floor, shoulder-wide.
		_check(hi.y > 1.79 and hi.y < 1.86 and lo.y > -0.01 and lo.y < 0.03, "LOD %d: body spans y %.3f..%.3f" % [int(far), lo.y, hi.y])
		_check(hi.x - lo.x > 0.46 and hi.x - lo.x < 0.62, "LOD %d: body is %.3f m wide" % [int(far), hi.x - lo.x])
		_check(mi.material_override == rig.get_mesh_instance().material_override, "LODs do not share one material")
	if counts.size() == 2:
		_check(counts[0] <= 6000 and counts[0] >= 2500, "LOD 0 has %d triangles (budget 6000)" % counts[0])
		_check(counts[1] <= 1600 and counts[1] < counts[0] / 2, "LOD 1 has %d triangles" % counts[1])
		print("  mesh: LOD0 %d triangles, LOD1 %d triangles, 1 surface / 1 material each, switch at %.0f m" % [
			counts[0], counts[1], rig.lod_distance])
	_check(rig.get_mesh_instance().visibility_range_end > 0.0 and rig.get_mesh_instance(true).visibility_range_begin > 0.0, "LOD ranges are not set")
	# Kits: at least three presets, different colours, switchable.
	_check(RiderMeshBuilder.KITS.size() >= 3, "only %d colour presets" % RiderMeshBuilder.KITS.size())
	var first := rig.get_mesh_instance().mesh
	rig.set_kit(1)
	_check(rig.get_mesh_instance().mesh != first, "set_kit() did not change the mesh")
	rig.set_kit(0)
	_check(rig.get_mesh_instance().mesh == first, "meshes of the same kit are not shared (cache)")
	bike.free()


func _test_response() -> void:
	_case = "body: response"
	var made := _make()
	var bike: BodyBike = made[0]
	var rig: RiderRig = made[1]
	var dyn := rig.get_dynamics()

	# Steady ride: nothing moves.
	_tick(bike, rig, 2.0)
	var pitch0 := rig.get_torso_pitch()
	var chest0 := rig.get_bone_position(B.CHEST)
	var pelvis0 := rig.get_bone_position(B.PELVIS)
	var head0 := rig.get_bone_position(B.HEAD)
	var elbow0 := _joint_angle(rig, B.UPPER_ARM_R)
	_check(rig.get_frame_acceleration().length() < 0.05, "steady ride: frame acceleration %s" % rig.get_frame_acceleration())
	_check(dyn.pelvis.length() < 0.001 and absf(dyn.torso_pitch) < 0.001, "steady ride: the body is not at rest")
	var fingers_r0 := rig.get_skeleton().get_bone_pose_rotation(rig.get_skeleton().find_bone(&"fingers_r"))
	var hand_r0 := rig.get_skeleton().get_bone_global_pose(rig.get_skeleton().find_bone(&"hand_r")).basis

	# Hard braking, 8 m/s^2, front lever pulled.
	bike.front_brake = 1.0
	bike.telemetry["accel_long"] = -8.0
	var peak_pitch := pitch0
	for i in 60:
		_tick(bike, rig, DT, Vector3(0.0, 0.0, 8.0))
		peak_pitch = maxf(peak_pitch, rig.get_torso_pitch())
	var brake_pitch := rig.get_torso_pitch() - pitch0
	var brake_chest := rig.get_bone_position(B.CHEST).z - chest0.z
	var brake_elbow := _joint_angle(rig, B.UPPER_ARM_R) - elbow0
	_check(rig.get_frame_acceleration().z > 6.5, "braking: frame acceleration z %.2f, expected ~ +8" % rig.get_frame_acceleration().z)
	_check(brake_pitch > 0.08, "braking: chest pitched %.3f rad forward (expected > 0.08)" % brake_pitch)
	_check(brake_chest < -0.02, "braking: chest moved %.3f m (expected forward, < -0.02)" % brake_chest)
	_check(brake_elbow < -3.0, "braking: elbows changed %.1f deg (expected to bend, < -3)" % brake_elbow)
	_check(dyn.pelvis.z < -0.01, "braking: hips slid %.3f m (expected forward)" % dyn.pelvis.z)
	_check(rig.get_bone_position(B.HEAD).z < head0.z - 0.03, "braking: head did not go forward")
	var fingers_r1 := rig.get_skeleton().get_bone_pose_rotation(rig.get_skeleton().find_bone(&"fingers_r"))
	_check(fingers_r0.angle_to(fingers_r1) > 0.2, "braking: the brake fingers moved %.2f rad" % fingers_r0.angle_to(fingers_r1))
	_check(rig.get_hand_position(true).distance_to(rig.get_grip_position(true)) < 0.012, "braking: right hand left the grip")
	print("  braking 8 m/s^2: chest +%.3f rad (peak +%.3f), chest %.3f m forward, elbows %.1f deg, hips %.3f m" % [
		brake_pitch, peak_pitch - pitch0, -brake_chest, brake_elbow, dyn.pelvis.z])

	# Release, settle, then hard throttle 6 m/s^2.
	bike.front_brake = 0.0
	bike.telemetry["accel_long"] = 0.0
	_tick(bike, rig, 2.5)
	_check(absf(rig.get_torso_pitch() - pitch0) < 0.01, "the torso did not settle after braking (%.3f rad off)" % (rig.get_torso_pitch() - pitch0))
	bike.throttle = 1.0
	_tick(bike, rig, 0.5, Vector3(0.0, 0.0, -6.0))
	var gas_pitch := rig.get_torso_pitch() - pitch0
	var gas_elbow := _joint_angle(rig, B.UPPER_ARM_L) - elbow0
	_check(gas_pitch < -0.06, "throttle: chest pitched %.3f rad (expected back, < -0.06)" % gas_pitch)
	_check(rig.get_bone_position(B.CHEST).z > chest0.z + 0.015, "throttle: chest did not move back")
	_check(gas_elbow > 2.0, "throttle: elbows changed %.1f deg (expected to extend, > 2)" % gas_elbow)
	_check(dyn.pelvis.z > 0.008, "throttle: hips slid %.3f m (expected back)" % dyn.pelvis.z)
	var hand_r1 := rig.get_skeleton().get_bone_global_pose(rig.get_skeleton().find_bone(&"hand_r")).basis
	var wrist_roll := hand_r0.get_rotation_quaternion().angle_to(hand_r1.get_rotation_quaternion())
	_check(wrist_roll > 0.3, "throttle: the right wrist rolled %.2f rad" % wrist_roll)
	_check(rig.get_hand_position(true).distance_to(rig.get_grip_position(true)) < 0.012, "throttle: right palm left the grip")
	print("  throttle 6 m/s^2: chest %.3f rad, elbows +%.1f deg, hips +%.3f m back, wrist roll %.2f rad" % [
		gas_pitch, gas_elbow, dyn.pelvis.z, wrist_roll])
	bike.throttle = 0.0
	_tick(bike, rig, 2.5)

	# Lean input to the right at speed, in a corner: hips and shoulders go inside.
	bike.ride(0, 20.0)
	_tick(bike, rig, 1.0)
	var knee0 := rig.get_bone_position(B.LOWER_LEG_R).x
	var sho0 := (rig.get_bone_position(B.UPPER_ARM_L) + rig.get_bone_position(B.UPPER_ARM_R)) * 0.5
	bike.body_lat = 1.0
	bike.telemetry["rider_offset"] = Vector3(0.12, 0.0, 0.0)      # what the sim's body servo does with it
	bike.telemetry["lean_angle"] = 0.6
	_tick(bike, rig, 1.5)
	var hips := rig.get_bone_position(B.PELVIS).x - pelvis0.x
	var shoulders := (rig.get_bone_position(B.UPPER_ARM_L) + rig.get_bone_position(B.UPPER_ARM_R)).x * 0.5 - sho0.x
	_check(hips > 0.12, "lean right: hips moved %.3f m (expected > 0.12 inside)" % hips)
	_check(shoulders > hips + 0.03, "lean right: shoulders moved %.3f m, hips %.3f (shoulders should lead)" % [shoulders, hips])
	_check(rig.get_torso_roll() > 0.15, "lean right: torso roll %.3f rad" % rig.get_torso_roll())
	_check(rig.get_bone_position(B.LOWER_LEG_R).x > knee0 + 0.10, "lean right: inside knee moved %.3f m" % (rig.get_bone_position(B.LOWER_LEG_R).x - knee0))
	print("  lean input right at 20 m/s, 34 deg: hips %.3f m, shoulders %.3f m, torso roll %.2f rad" % [hips, shoulders, rig.get_torso_roll()])
	bike.body_lat = -1.0
	bike.telemetry["rider_offset"] = Vector3(-0.12, 0.0, 0.0)
	bike.telemetry["lean_angle"] = -0.6
	_tick(bike, rig, 1.5)
	_check(rig.get_bone_position(B.PELVIS).x - pelvis0.x < -0.12 and rig.get_torso_roll() < -0.15, "lean left: the body did not go left")
	# Less of it at walking pace and upright (hang-off scales with lean and speed).
	bike.ride(0, 3.0)
	bike.body_lat = 1.0
	bike.telemetry["rider_offset"] = Vector3(0.12, 0.0, 0.0)
	_tick(bike, rig, 1.5)
	var slow_roll := rig.get_torso_roll()
	_check(slow_roll > 0.05 and slow_roll < 0.6 * 0.4, "lean right at 3 m/s upright: torso roll %.3f rad (smaller than leaned at speed)" % slow_roll)

	# Weight forward / back (the sim reports the shift it applied).
	bike.ride(0, 10.0)
	_tick(bike, rig, 1.5)
	var mid := rig.get_bone_position(B.PELVIS)
	var mid_chest := rig.get_bone_position(B.CHEST)
	bike.body_fore = 1.0
	bike.telemetry["rider_offset"] = Vector3(0.0, 0.0, -0.20)
	_tick(bike, rig, 1.5)
	_check(rig.get_bone_position(B.CHEST).z < mid_chest.z - 0.15, "weight forward: chest moved %.3f m" % (rig.get_bone_position(B.CHEST).z - mid_chest.z))
	bike.body_fore = -1.0
	bike.telemetry["rider_offset"] = Vector3(0.0, 0.0, 0.28)
	_tick(bike, rig, 1.5)
	_check(rig.get_bone_position(B.PELVIS).z > mid.z + 0.15, "weight back: hips moved %.3f m" % (rig.get_bone_position(B.PELVIS).z - mid.z))
	_check(_joint_angle(rig, B.UPPER_ARM_L) > elbow0 + 10.0, "weight back: arms did not extend (%.0f deg)" % _joint_angle(rig, B.UPPER_ARM_L))

	# Steering: the bars turn, the hands stay on them, the elbows stay sane.
	bike.ride(0, 6.0)
	for deg: float in [-30.0, 30.0]:
		bike.steer_angle = deg_to_rad(deg)
		bike.steer = signf(deg)
		_tick(bike, rig, 0.8)
		_check(rig.get_hand_position(true).distance_to(rig.get_grip_position(true)) < 0.012
				and rig.get_hand_position(false).distance_to(rig.get_grip_position(false)) < 0.012,
				"steer %.0f deg: hands off the grips" % deg)
		var inner := _joint_angle(rig, B.UPPER_ARM_R if deg > 0.0 else B.UPPER_ARM_L)
		var outer := _joint_angle(rig, B.UPPER_ARM_L if deg > 0.0 else B.UPPER_ARM_R)
		_check(inner < outer - 5.0, "steer %.0f deg: inside elbow %.0f deg, outside %.0f (inside should bend more)" % [deg, inner, outer])

	# Jump: unweighted in the air, compressed on landing, then back.
	bike.ride(0, 14.0)
	bike.telemetry["front_susp_velocity"] = 1.5      # rough: standing
	bike.telemetry["rear_susp_velocity"] = 1.5
	_tick(bike, rig, 2.0)
	var stand_y := rig.get_bone_position(B.PELVIS).y
	bike.fly(true)
	_tick(bike, rig, 0.6, Vector3.ZERO, true)
	var air_rise := rig.get_bone_position(B.PELVIS).y - stand_y
	_check(absf(rig.get_frame_acceleration().y + 9.81) < 0.3, "free fall: frame acceleration y %.2f, expected -9.81" % rig.get_frame_acceleration().y)
	_check(air_rise > 0.02, "airborne: pelvis rose %.3f m (expected to unweight, > 0.02)" % air_rise)
	_check(rig.get_stance() > 0.95, "airborne: not standing (stance %.2f)" % rig.get_stance())
	bike.fly(false)
	var lowest := INF
	for i in 48:
		_tick(bike, rig, DT, Vector3(0.0, 40.0, 0.0) if i < 12 else Vector3.ZERO)
		lowest = minf(lowest, rig.get_bone_position(B.PELVIS).y)
	var sink := stand_y - lowest
	_check(sink > 0.05 and sink < 0.25, "landing: pelvis sank %.3f m into the legs (expected 0.05..0.25)" % sink)
	_check(_joint_angle(rig, B.UPPER_LEG_L) > 45.0, "landing: knees folded to %.0f deg" % _joint_angle(rig, B.UPPER_LEG_L))
	_tick(bike, rig, 2.5)
	_check(absf(rig.get_bone_position(B.PELVIS).y - stand_y) < 0.01, "pelvis did not come back after the landing (%.3f m off)" % (rig.get_bone_position(B.PELVIS).y - stand_y))
	print("  jump: pelvis +%.3f m unweighted in the air, -%.3f m on a 40 m/s^2 landing" % [air_rise, sink])

	# Seated on smooth road, standing when it is rough / in the air.
	bike.ride(0, 14.0)
	_tick(bike, rig, 2.0)
	_check(rig.get_stance() < 0.05, "smooth road: stance %.2f, expected seated" % rig.get_stance())
	bike.ride(5, 12.0)
	_tick(bike, rig, 2.0)
	_check(rig.get_stance() > 0.5, "gravel at speed: stance %.2f, expected standing" % rig.get_stance())

	# Coordinated corner: pressed into the bike, not thrown sideways.
	bike.ride(0, 18.0)
	var lean := deg_to_rad(40.0)
	bike.global_transform = Transform3D(Basis(Vector3.BACK, -lean), bike.global_position)
	bike.linear_velocity = Vector3(0.0, 0.0, -18.0)
	bike.telemetry["lean_angle"] = lean
	for i in 180:
		bike.linear_velocity += Vector3.RIGHT * (9.81 * tan(lean) * DT)
		rig._physics_process(DT)
	var fa := rig.get_frame_acceleration()
	_check(absf(fa.x) < 0.3 and fa.y > 2.0, "coordinated corner: frame acceleration %s (expected along the bike's up axis)" % fa)
	_check(absf(dyn.torso_roll) < 0.02 and dyn.pelvis.y < -0.001, "coordinated corner: sway %.3f rad, pelvis %.4f m" % [dyn.torso_roll, dyn.pelvis.y])
	# Head stays near level.
	var head := rig.get_skeleton().get_bone_global_pose(rig.get_skeleton().find_bone(&"head")).basis
	var world_up := Basis(Vector3.BACK, -lean) * head.y
	var head_world_roll := rad_to_deg(asin(clampf(absf(world_up.x), 0.0, 1.0)))
	_check(head_world_roll < 28.0, "head rolls %.0f deg in a 40 deg corner (expected well under the bike's 40)" % head_world_roll)
	print("  40 deg coordinated corner: frame acceleration %s, head %.0f deg off level" % [fa, head_world_roll])
	bike.global_transform = Transform3D(Basis.IDENTITY, bike.global_position)

	# Standing still: a foot goes down and nothing jitters.
	rig.foot_down_when_stopped = true
	bike.ride(0, 0.0)
	bike.telemetry["lean_angle"] = -0.08
	_tick(bike, rig, 2.0)
	var foot := rig.get_bone_position(B.FOOT_L)
	_check(foot.y < rig.get_mounts().peg_left.y - 0.10 and foot.x < rig.get_mounts().peg_left.x - 0.12, "stopped: left foot is not down (%s)" % foot)
	var worst := 0.0
	var before := PackedVector3Array()
	for i in B.COUNT:
		before.append(rig.get_bone_position(i))
	for i in 240:
		rig._physics_process(DT)
		for b in B.COUNT:
			worst = maxf(worst, rig.get_bone_position(b).distance_to(before[b]))
	_check(worst < 1e-4, "stopped: joints drift / jitter by %.6f m" % worst)

	# Teleport (respawn): no lurch.
	bike.ride(0, 15.0)
	_tick(bike, rig, 1.0)
	var seated := rig.get_bone_position(B.CHEST)
	bike.global_position += Vector3(500.0, 3.0, -200.0)
	bike.linear_velocity = Vector3(0.0, 0.0, -2.0)
	var jump := 0.0
	for i in 60:
		rig._physics_process(DT)
		jump = maxf(jump, rig.get_bone_position(B.CHEST).distance_to(seated))
	_check(jump < 0.01, "teleport: the chest lurched %.3f m" % jump)
	bike.free()


func _test_frame_rate_independence() -> void:
	_case = "body: frame rate"
	var pitch: Array[float] = []
	var hips: Array[float] = []
	var sink: Array[float] = []
	for hz: float in [60.0, 120.0, 240.0]:
		var made := _make()
		var bike: BodyBike = made[0]
		var rig: RiderRig = made[1]
		var dt := 1.0 / hz
		_tick(bike, rig, 1.0, Vector3.ZERO, false, dt)
		var p0 := rig.get_torso_pitch()
		bike.front_brake = 1.0
		_tick(bike, rig, 0.35, Vector3(0.0, 0.0, 8.0), false, dt)
		pitch.append(rig.get_torso_pitch() - p0)
		hips.append(rig.get_dynamics().pelvis.z)
		_tick(bike, rig, 0.1, Vector3(0.0, 30.0, 0.0), false, dt)
		sink.append(rig.get_dynamics().pelvis.y)
		bike.free()
	_check(absf(pitch[0] - pitch[1]) < 0.012 and absf(pitch[2] - pitch[1]) < 0.012, "torso pitch after 0.35 s of braking: %s rad at 60/120/240 Hz" % [pitch])
	_check(absf(hips[0] - hips[1]) < 0.003 and absf(hips[2] - hips[1]) < 0.003, "hip slide: %s m at 60/120/240 Hz" % [hips])
	_check(absf(sink[0] - sink[1]) < 0.004 and absf(sink[2] - sink[1]) < 0.004, "pelvis sink: %s m at 60/120/240 Hz" % [sink])
	print("  0.35 s of 8 m/s^2 braking at 60 / 120 / 240 Hz: torso %.3f / %.3f / %.3f rad" % [pitch[0], pitch[1], pitch[2]])

	# The spring itself against the closed-form step response.
	var spring := RiderBodyDynamics.Spring.new()
	spring.configure(2.0, 0.5, DT)
	var w := TAU * 2.0
	var wd := w * sqrt(1.0 - 0.25)
	var worst := 0.0
	for i in 240:
		spring.step(1.0)
		var t := (i + 1) * DT
		var exact := 1.0 - exp(-0.5 * w * t) * (cos(wd * t) + 0.5 * w / wd * sin(wd * t))
		worst = maxf(worst, absf(spring.x - exact))
	_check(worst < 1e-6, "spring step response is %.9f off the analytic solution" % worst)
	# Unconditionally stable: a 5 Hz spring stepped at 4 Hz still decays.
	spring.reset(1.0)
	spring.configure(5.0, 0.3, 0.25)
	for i in 40:
		spring.step(0.0)
	_check(absf(spring.x) < 1e-3 and is_finite(spring.x), "spring is unstable at a huge step (x = %f)" % spring.x)


## Everything the rig can be asked for, on two bike geometries: joint angles
## stay in range, nothing inverts, nothing pops between ticks.
func _test_joint_sweep() -> void:
	_case = "body: joint sweep"
	var summary := ""
	var stances_seen := {}
	for geometry: Array in [[1.26, 0.62, "1.26 m wheelbase"], [1.52, 0.70, "1.52 m wheelbase"], [1.02, 0.50, "1.02 m wheelbase"]]:
		var made := _make(geometry[0], geometry[1])
		var bike: BodyBike = made[0]
		var rig: RiderRig = made[1]
		rig.foot_down_when_stopped = true
		rig.ragdoll_enabled = false
		rig.bail_on_bad_landing = false
		var skel := rig.get_skeleton()
		var prev := PackedVector3Array()
		prev.resize(B.COUNT)
		var prev_step := PackedVector3Array()
		prev_step.resize(B.COUNT)
		var stats := {"elbow_min": 180.0, "elbow_max": 0.0, "knee_min": 180.0, "knee_max": 0.0, "pop": 0.0, "kink": 0.0,
			"hand": 0.0, "foot": 0.0, "ticks": 0, "invert": 0, "nan": 0}
		var have_prev := false
		var tricks: Array[StringName] = []
		tricks.assign(TrickLibrary.IDS)
		var steps := roundi(40.0 / DT)
		var trick_on := false
		var trick_slot := -1
		var stance_last := -1
		var offset := Vector3.ZERO
		var speed := 14.0
		var mounts := rig.get_mounts()
		for i in steps:
			var t := i * DT
			# Overlapping slow sweeps of every driver, with steps thrown in.
			var lean := 0.80 * sin(t * 1.3) * (0.4 + 0.6 * absf(sin(t * 0.21)))
			var steer := 0.60 * sin(t * 2.1 + 1.0)
			var pitch := 0.25 + 0.65 * sin(t * 0.7)
			var surface := 5 if fmod(t, 16.0) > 10.0 else 0
			var speed_want := 14.0 + 13.0 * sin(t * 0.33)
			if fmod(t, 13.0) > 10.5:
				speed_want = 0.2                     # stops: foot down
			speed = move_toward(speed, speed_want, 14.0 * DT)
			var airborne := fmod(t, 5.0) > 3.4
			bike.telemetry["lean_angle"] = lean
			bike.telemetry["pitch_angle"] = pitch
			bike.telemetry["speed"] = speed
			bike.telemetry["forward_speed"] = speed
			bike.telemetry["front_surface"] = surface
			bike.telemetry["rear_surface"] = surface
			bike.telemetry["drift_angle"] = 0.3 * sin(t * 0.9)
			bike.telemetry["steer_angle"] = steer
			bike.steer_angle = steer
			bike.steer = clampf(steer * 2.0, -1.0, 1.0)
			bike.body_lat = signf(sin(t * 0.8))
			bike.body_fore = signf(sin(t * 0.55 + 2.0))
			bike.throttle = maxf(0.0, sin(t * 1.7))
			bike.front_brake = maxf(0.0, -sin(t * 1.7))
			bike.rear_brake = maxf(0.0, sin(t * 2.9))
			# The sim moves the rider's mass towards the input at `agility` 9 /s.
			var want := Vector3(0.16 * bike.body_lat, -0.10 * maxf(0.0, sin(t * 1.1)),
					-0.22 if bike.body_fore > 0.0 else 0.30) * absf(sin(t * 0.4))
			offset += (want - offset) * (1.0 - exp(-9.0 * DT))
			bike.telemetry["rider_offset"] = offset
			var susp := 1.5 * absf(sin(t * 0.5))
			bike.telemetry["front_susp_velocity"] = susp
			bike.telemetry["rear_susp_velocity"] = susp
			bike.fly(airborne, fmod(t, 5.0) - 3.4)
			# The bike really accelerates: +-9 m/s^2 fore/aft, bumps, side hits.
			var accel := Vector3(4.0 * sin(t * 3.7), 14.0 * sin(t * 9.0) * absf(sin(t * 0.6)), 9.0 * sin(t * 1.7))
			if airborne:
				accel = Vector3(0.0, -9.81, 0.0)
			if i % 600 == 599:
				accel += Vector3(20.0, 50.0, -30.0)       # a hit
			bike.linear_velocity = (bike.linear_velocity + accel * DT).limit_length(40.0)
			bike.angular_velocity = Vector3(3.0 * sin(t * 2.3), 0.5 * sin(t), 4.0 * cos(t * 1.3))
			# Tricks in the air (every one, alternately mirrored), leg-out on the ground.
			var slot := int(t / 5.0)
			if airborne and not trick_on and slot != trick_slot and fmod(t, 5.0) > 3.55:
				# Every third one is held into the landing (bails are off here:
				# the limbs must come back without a pop).
				rig.request_trick(tricks[slot % tricks.size()], slot % 2 == 1)
				trick_on = true
				trick_slot = slot
			elif trick_on and (fmod(t, 5.0) > 4.3 or not airborne) and (slot % 3 != 2 or not airborne):
				rig.release_trick()
				trick_on = false
			rig.set_manual_leg_out(signf(lean) if fmod(t, 7.0) > 6.0 and not airborne else 0.0)
			# Wheelie stances whenever the front wheel is up on the ground (every
			# one, alternately mirrored); the wheelie ending, a jump or a stop
			# takes them off again.
			var front_up := not airborne and pitch > 0.30 and speed > 3.0
			bike.telemetry["front_grounded"] = not airborne and not front_up
			var stance_slot := int(t / 2.5)
			if front_up and stance_slot != stance_last and rig.get_stance_state().id == &"" and fmod(t, 2.5) < 1.2:
				if rig.request_stance(StanceLibrary.WHEELIE_IDS[stance_slot % StanceLibrary.WHEELIE_IDS.size()], stance_slot % 2 == 1):
					stance_last = stance_slot
					stances_seen[StanceLibrary.WHEELIE_IDS[stance_slot % StanceLibrary.WHEELIE_IDS.size()]] = true
			elif rig.get_stance_state().phase == 2 and fmod(t, 2.5) > 1.9 and stance_slot % 3 != 2:
				rig.release_stance()
			# Grinds: a rail every 9 s, the three stances in turn, leaning either way.
			var grinding := airborne and int(t / 5.0) % 2 == 1 and not trick_on
			bike.grind = {"grinding": grinding, "stance": StanceLibrary.GRIND_IDS[int(t / 10.0) % 3], "roll_error_deg": 16.0 * sin(t * 1.9)}
			rig._physics_process(DT)

			stats.ticks += 1
			if not _pose_finite(rig):
				stats.nan += 1
				continue
			var state := rig.get_trick_state()
			if OS.has_environment("RIDER_DEBUG2") and ((t > 4.96 and t < 5.03) or (t > 9.96 and t < 10.03)):
				print("    t=%.3f foot_r %s foot_l %s state %s legout %.3f dab %.3f air %s" % [t, rig.get_bone_position(B.FOOT_R), rig.get_bone_position(B.FOOT_L), state, rig.get_leg_out(), rig.get_leg_out_controller().dab, airborne])
			var planted: bool = state.feet_on_pegs == 2 and state.hands_on_bars == 2 and state.phase == 0 and rig.get_stance_state().phase == 0 \
					and absf(rig.get_leg_out()) < 0.01 and absf(rig.get_leg_out_controller().dab) < 0.01 and not rig.is_reseating()
			for arm: int in [B.UPPER_ARM_L, B.UPPER_ARM_R]:
				var angle := _joint_angle(rig, arm)
				stats.elbow_min = minf(stats.elbow_min, angle)
				stats.elbow_max = maxf(stats.elbow_max, angle)
				# Never inverted: the elbow stays on the outer / rear side of the
				# shoulder-wrist line, as seen from the chest.
				var chest := skel.get_bone_global_pose(skel.find_bone(&"chest")).basis
				var side := -1.0 if arm == B.UPPER_ARM_L else 1.0
				var mid := (rig.get_bone_position(arm) + rig.get_bone_position(arm + 2)) * 0.5
				var out := rig.get_bone_position(arm + 1) - mid
				if planted and out.dot(chest * Vector3(side * 0.9, 0.0, 0.5)) < -0.02:
					stats.invert += 1
			for leg: int in [B.UPPER_LEG_L, B.UPPER_LEG_R]:
				var angle := _joint_angle(rig, leg)
				stats.knee_min = minf(stats.knee_min, angle)
				stats.knee_max = maxf(stats.knee_max, angle)
				# Knees point forward / up of the hip-ankle line, never backward.
				var pelvis := skel.get_bone_global_pose(skel.find_bone(&"pelvis")).basis
				var mid := (rig.get_bone_position(leg) + rig.get_bone_position(leg + 2)) * 0.5
				var out := rig.get_bone_position(leg + 1) - mid
				if planted and out.dot(pelvis * Vector3(0.0, 0.25, -1.0)) < -0.02:
					stats.invert += 1
			if planted:
				stats.hand = maxf(stats.hand, rig.get_hand_position(true).distance_to(rig.get_grip_position(true)))
				stats.hand = maxf(stats.hand, rig.get_hand_position(false).distance_to(rig.get_grip_position(false)))
				var ankle := Vector3(0.0, 0.085, 0.07)
				stats.foot = maxf(stats.foot, rig.get_bone_position(B.FOOT_L).distance_to(mounts.peg_left + ankle))
				stats.foot = maxf(stats.foot, rig.get_bone_position(B.FOOT_R).distance_to(mounts.peg_right + ankle))
			# Pops: a joint that jumps (speed), or whose speed jumps (a kink).
			if have_prev:
				for b in B.COUNT:
					var step := rig.get_bone_position(b) - prev[b]
					stats.pop = maxf(stats.pop, step.length())
					if stats.ticks > 2:
						var kink := (step - prev_step[b]).length()
						if kink > 0.036 and OS.has_environment("RIDER_DEBUG"):
							print("    kink t=%.3f %s %.3f m trick %s/%d ext %.2f reseat %s" % [t, RiderRig.BONE_NAMES[b], kink,
									rig.get_trick_state().trick, rig.get_trick_state().phase, rig.get_leg_out(), rig.get_leg_out_controller().dab > 0.0])
						stats.kink = maxf(stats.kink, kink)
					prev_step[b] = step
			for b in B.COUNT:
				prev[b] = rig.get_bone_position(b)
			have_prev = true
		var label: String = geometry[2]
		_check(stats.nan == 0, "%s: %d ticks with a non-finite pose" % [label, stats.nan])
		_check(stances_seen.size() == StanceLibrary.WHEELIE_IDS.size(), "%s: the sweep only reached the stances %s" % [label, stances_seen.keys()])
		# Elbow / knee interior angle: 180 = dead straight (hyperextension
		# beyond), small = folded flat. The limits are the rig's stretch / fold.
		_check(stats.elbow_max < 172.0, "%s: an elbow straightened to %.1f deg" % [label, stats.elbow_max])
		_check(stats.elbow_min > 30.0, "%s: an elbow folded to %.1f deg" % [label, stats.elbow_min])
		_check(stats.knee_max < 172.0, "%s: a knee straightened to %.1f deg" % [label, stats.knee_max])
		_check(stats.knee_min > 40.0, "%s: a knee folded to %.1f deg" % [label, stats.knee_min])
		_check(stats.invert == 0, "%s: %d joint-ticks with an elbow / knee bent the wrong way" % [label, stats.invert])
		# No popping: no joint moves faster than 18 m/s (a kicked-out boot in a
		# trick does 8-13), and no joint's step changes by 6 cm or more from one
		# 120 Hz tick to the next: a limb snapping 6 cm would. (The largest
		# seen, ~5 cm, is a knee when the leg-out swing limiter engages.)
		_check(stats.pop < 0.15, "%s: a joint jumped %.3f m in one tick" % [label, stats.pop])
		_check(stats.kink < 0.06, "%s: a joint's step changed by %.3f m between ticks (a pop)" % [label, stats.kink])
		_check(stats.hand < 0.03, "%s: a hand was %.3f m off its grip while holding on" % [label, stats.hand])
		_check(stats.foot < 0.03, "%s: a foot was %.3f m off its peg while planted" % [label, stats.foot])
		summary += "\n    %s: elbows %.0f..%.0f deg, knees %.0f..%.0f deg, largest joint step %.3f m/tick, largest change of step %.4f m, worst hand %.3f m, foot %.3f m (%d ticks)" % [
			label, stats.elbow_min, stats.elbow_max, stats.knee_min, stats.knee_max, stats.pop, stats.kink, stats.hand, stats.foot, stats.ticks]
		bike.free()
	print("  sweep (lean, steer, pitch, weight, brake, throttle, air, 7 tricks, 5 wheelie stances, 3 grind stances, leg-out, stops):" + summary)


func _test_fallback_controls() -> void:
	_case = "body: bikes without controls"
	var bike := MuteBike.new()
	root.add_child(bike)
	bike.linear_velocity = Vector3(0.0, 0.0, -15.0)
	bike.telemetry = {"speed": 15.0, "forward_speed": 15.0, "lean_angle": 0.0, "pitch_angle": 0.0, "steer_angle": 0.0,
		"airborne": false, "rider_offset": Vector3.ZERO, "crashed": false, "rear_grounded": true, "front_grounded": true}
	var rig := RiderRig.new()
	bike.add_child(rig)
	rig.set_physics_process(false)
	_check(rig.get_bike() == bike and not rig.get_control_state().from_inputs, "a bike without control properties was not accepted as such")
	_tick(bike, rig, 1.0)
	var p0 := rig.get_torso_pitch()
	_tick(bike, rig, 0.5, Vector3(0.0, 0.0, 8.0))
	var c := rig.get_control_state()
	_check(c.front_brake > 0.6 and c.throttle < 0.05, "decelerating at 8 m/s^2: brake estimate %.2f, throttle %.2f" % [c.front_brake, c.throttle])
	_check(rig.get_torso_pitch() > p0 + 0.08, "the body of a bike without controls did not react to braking")
	_tick(bike, rig, 0.6, Vector3(0.0, 0.0, -5.0))
	c = rig.get_control_state()
	_check(c.throttle > 0.6 and c.front_brake < 0.05, "accelerating at 5 m/s^2: throttle estimate %.2f, brake %.2f" % [c.throttle, c.front_brake])
	bike.telemetry["rider_offset"] = Vector3(-0.16, 0.0, 0.0)
	_tick(bike, rig, 1.0)
	_check(rig.get_control_state().lean < -0.8, "lean estimate from the replicated weight shift: %.2f" % rig.get_control_state().lean)
	_check(_pose_finite(rig), "non-finite pose on a bike without controls")
	bike.free()

	# Remote bikes (group "remote_bikes"): flagged, own kit, solved less often far away.
	var remote := BodyBike.new()
	remote.add_to_group(&"remote_bikes")
	remote.set_meta(&"entity_id", 4)
	root.add_child(remote)
	var remote_rig := RiderRig.new()
	remote.add_child(remote_rig)
	_check(remote_rig.is_remote(), "a rig on a bike in group 'remote_bikes' is not flagged remote")
	remote.free()


func _test_ragdoll_build() -> void:
	_case = "body: ragdoll"
	var fraction := 0.0
	for seg: Array in RiderRagdoll.SEGMENTS:
		fraction += seg[4]
	_check(absf(fraction - 1.0) < 0.002, "ragdoll mass fractions sum to %.4f" % fraction)
	for mass: float in [78.0, 55.0, 110.0]:
		var points := PackedVector3Array()
		var velocities := PackedVector3Array()
		points.resize(RiderRagdoll.Point.COUNT_WITH_TOES)
		velocities.resize(RiderRagdoll.Point.COUNT_WITH_TOES)
		var r := RiderRig.REST_POS
		var map := {
			RiderRagdoll.Point.PELVIS: r[B.PELVIS], RiderRagdoll.Point.CHEST: r[B.CHEST], RiderRagdoll.Point.NECK: r[B.NECK],
			RiderRagdoll.Point.HEAD_TOP: r[B.HEAD] + Vector3(0.0, RiderRig.HEAD_LEN, 0.0),
			RiderRagdoll.Point.SHOULDER_L: r[B.UPPER_ARM_L], RiderRagdoll.Point.ELBOW_L: r[B.LOWER_ARM_L],
			RiderRagdoll.Point.HAND_L: r[B.HAND_L] + Vector3(0.0, -RiderRig.HAND_LEN, 0.0),
			RiderRagdoll.Point.SHOULDER_R: r[B.UPPER_ARM_R], RiderRagdoll.Point.ELBOW_R: r[B.LOWER_ARM_R],
			RiderRagdoll.Point.HAND_R: r[B.HAND_R] + Vector3(0.0, -RiderRig.HAND_LEN, 0.0),
			RiderRagdoll.Point.HIP_L: r[B.UPPER_LEG_L], RiderRagdoll.Point.KNEE_L: r[B.LOWER_LEG_L], RiderRagdoll.Point.FOOT_L: r[B.FOOT_L],
			RiderRagdoll.Point.HIP_R: r[B.UPPER_LEG_R], RiderRagdoll.Point.KNEE_R: r[B.LOWER_LEG_R], RiderRagdoll.Point.FOOT_R: r[B.FOOT_R],
			RiderRagdoll.Point.TOE_L: r[B.FOOT_L] + Vector3(0.0, -0.035, -RiderRig.FOOT_LEN),
			RiderRagdoll.Point.TOE_R: r[B.FOOT_R] + Vector3(0.0, -0.035, -RiderRig.FOOT_LEN),
		}
		for key: int in map:
			points[key] = map[key]
		var ragdoll := RiderRagdoll.new()
		ragdoll.build(points, velocities, mass, Vector3.RIGHT)
		_check(absf(ragdoll.get_total_mass() - mass) < 0.01, "ragdoll of a %.0f kg rider weighs %.2f kg" % [mass, ragdoll.get_total_mass()])
		_check(ragdoll.get_body_count() == RiderRagdoll.Seg.COUNT and ragdoll.joints.size() == 10, "ragdoll: %d bodies, %d joints" % [ragdoll.get_body_count(), ragdoll.joints.size()])
		if is_equal_approx(mass, 78.0):
			var m := ragdoll.bodies
			var head: float = m[RiderRagdoll.Seg.HEAD].mass
			var trunk: float = m[RiderRagdoll.Seg.PELVIS].mass + m[RiderRagdoll.Seg.CHEST].mass
			var leg: float = m[RiderRagdoll.Seg.UPPER_LEG_L].mass + m[RiderRagdoll.Seg.LOWER_LEG_L].mass
			var arm: float = m[RiderRagdoll.Seg.UPPER_ARM_L].mass + m[RiderRagdoll.Seg.LOWER_ARM_L].mass
			_check(head > 5.0 and head < 7.5 and trunk > 35.0 and trunk < 42.0 and leg > 11.0 and leg < 14.5 and arm > 3.2 and arm < 4.6,
					"segment masses head %.1f, trunk %.1f, leg %.1f, arm %.1f kg" % [head, trunk, leg, arm])
			_check(is_equal_approx(m[RiderRagdoll.Seg.UPPER_ARM_L].mass, m[RiderRagdoll.Seg.UPPER_ARM_R].mass)
					and is_equal_approx(m[RiderRagdoll.Seg.LOWER_LEG_L].mass, m[RiderRagdoll.Seg.LOWER_LEG_R].mass), "left / right masses differ")
			print("  ragdoll 78 kg: head %.1f, trunk %.1f, each leg %.1f, each arm %.1f kg" % [head, trunk, leg, arm])
			# Colliders follow the body's proportions: each capsule spans its bone
			# and is about as thick as the mesh there; the boots have their own.
			var shapes := 0
			for i in ragdoll.bodies.size():
				var seg: Array = RiderRagdoll.SEGMENTS[i]
				var span := points[seg[1]].distance_to(points[seg[2]])
				for child in ragdoll.bodies[i].get_children():
					if child is CollisionShape3D:
						shapes += 1
				var capsule := (ragdoll.bodies[i].get_child(0) as CollisionShape3D).shape as CapsuleShape3D
				_check(capsule.height >= span and capsule.height <= span + 2.0 * capsule.radius + 0.03,
						"%s collider is %.2f m long on a %.2f m bone" % [seg[0], capsule.height, span])
				_check(capsule.radius >= 0.035 and capsule.radius <= 0.16, "%s collider radius %.3f" % [seg[0], capsule.radius])
			_check(shapes == RiderRagdoll.Seg.COUNT + 2, "ragdoll has %d colliders, expected 11 + 2 boots" % shapes)
			# Knees and elbows are limited hinges.
			var hinges := 0
			for joint in ragdoll.joints:
				if joint is HingeJoint3D:
					hinges += 1
					_check((joint as HingeJoint3D).get_flag(HingeJoint3D.FLAG_USE_LIMIT), "%s has no limit" % joint.name)
					var upper := (joint as HingeJoint3D).get_param(HingeJoint3D.PARAM_LIMIT_UPPER)
					var lower := (joint as HingeJoint3D).get_param(HingeJoint3D.PARAM_LIMIT_LOWER)
					_check(upper < deg_to_rad(10.0) + 2.5 and upper - lower < deg_to_rad(150.0) and upper - lower > deg_to_rad(90.0),
							"%s range %.0f deg" % [joint.name, rad_to_deg(upper - lower)])
			_check(hinges == 4, "%d hinge joints, expected 4 (elbows, knees)" % hinges)
		ragdoll.free()


## Cost of one rig tick: the local rider, and other players' riders at three
## distances from the camera (they solve every tick, every 3rd, every 8th).
func _test_cost() -> void:
	_case = "body: cost"
	var camera := Camera3D.new()
	root.add_child(camera)
	camera.make_current()
	var line := ""
	for setup: Array in [["local", false, 0.0], ["remote 10 m", true, 10.0], ["remote 60 m", true, 60.0], ["remote 150 m", true, 150.0]]:
		var bike := BodyBike.new()
		if setup[1]:
			bike.add_to_group(&"remote_bikes")
		root.add_child(bike)
		bike.global_position = Vector3(0.0, 0.62, -float(setup[2]))
		bike.ride(0, 12.0)
		bike.telemetry["lean_angle"] = 0.3
		bike.throttle = 0.5
		bike.body_lat = 0.3
		var rig := RiderRig.new()
		bike.add_child(rig)
		rig.set_physics_process(false)
		for i in 300:
			rig._physics_process(DT)
		# Best of 12 runs of 960 ticks: the machine is shared.
		var best := INF
		for run in 12:
			var start := Time.get_ticks_usec()
			for i in 960:
				bike.linear_velocity.z = -12.0 + sin(i * 0.05)
				rig._physics_process(DT)
			best = minf(best, float(Time.get_ticks_usec() - start) / 960.0)
		line += "%s %.1f us, " % [setup[0], best]
		_check(_pose_finite(rig), "%s: non-finite pose" % setup[0])
		if setup[0] == "local":
			_check(best < 60.0, "local rig tick costs %.1f us (budget 60)" % best)
		elif float(setup[2]) > 100.0:
			_check(best < 15.0, "a far remote rig tick costs %.1f us" % best)
		bike.free()
	camera.free()
	print("  rig tick (best of 12 x 960 ticks at 120 Hz): " + line.trim_suffix(", "))


## 60 simulated seconds: riding with every input moving, jumps and tricks, a
## crash at 38 s (ragdoll on a real floor), the automatic re-seat with its
## blend, then more riding. Nothing may go non-finite or out of bounds.
func _test_long_ride() -> void:
	_case = "body: 60 s ride"
	var floor_body := StaticBody3D.new()
	var floor_shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(400.0, 1.0, 400.0)
	floor_shape.shape = box
	floor_body.add_child(floor_shape)
	floor_body.position = Vector3(0.0, -0.5, 0.0)
	floor_body.collision_layer = 1
	root.add_child(floor_body)
	var made := _make()
	var bike: BodyBike = made[0]
	var rig: RiderRig = made[1]
	bike.global_position = Vector3(-70.0, bike.com_height, 40.0)     # not at the world origin
	bike.ride(0, 12.0)
	rig.recover()
	rig.foot_down_when_stopped = true
	var seat := rig.get_mounts().seat
	var stats := {"nan": 0, "far": 0.0, "ticks": 0, "worst_us": 0.0}
	var signals := {"bailed": 0, "ragdoll": 0, "settled": 0}
	rig.bailed.connect(func(_reason: StringName) -> void: signals.bailed += 1)
	rig.ragdoll_started.connect(func() -> void: signals.ragdoll += 1)
	rig.ragdoll_settled.connect(func() -> void: signals.settled += 1)
	var clock := {"t": 0.0, "us": 0}
	rig.bailed.connect(func(reason: StringName) -> void: print("    bailed: %s at t=%.2f" % [reason, clock.t]))

	var ride := func(seconds: float) -> void:
		for i in roundi(seconds / DT):
			var t: float = clock.t
			clock.t += DT
			var airborne := fmod(t, 6.0) > 4.6
			bike.telemetry["lean_angle"] = 0.6 * sin(t * 0.9)
			bike.telemetry["pitch_angle"] = 0.3 * sin(t * 0.5)
			bike.telemetry["speed"] = 12.0 + 10.0 * sin(t * 0.2)
			bike.telemetry["forward_speed"] = bike.telemetry["speed"]
			bike.steer_angle = 0.3 * sin(t * 1.6)
			bike.steer = clampf(bike.steer_angle * 3.0, -1.0, 1.0)
			bike.throttle = maxf(0.0, sin(t * 1.1))
			bike.front_brake = maxf(0.0, -sin(t * 1.1))
			bike.body_lat = sin(t * 0.9)
			bike.telemetry["rider_offset"] = Vector3(0.14 * sin(t * 0.9), 0.0, 0.2 * sin(t * 0.37))
			bike.fly(airborne, fmod(t, 6.0) - 4.6)
			var accel := Vector3(2.0 * sin(t * 3.0), 10.0 * sin(t * 8.0), 8.0 * sin(t * 1.1))
			if airborne:
				accel = Vector3(0.0, -9.81, 0.0)
			bike.linear_velocity = (bike.linear_velocity + accel * DT).limit_length(35.0)
			if fmod(t, 6.0) > 4.75 and fmod(t, 6.0) < 4.75 + DT * 1.5:
				rig.request_trick(TrickLibrary.IDS[int(t / 6.0) % TrickLibrary.IDS.size()])
			if fmod(t, 6.0) > 5.05 and fmod(t, 6.0) < 5.07:
				rig.release_trick()
			var start := Time.get_ticks_usec()
			rig._physics_process(DT)
			var used := Time.get_ticks_usec() - start
			clock.us += used
			stats.ticks += 1
			if not _pose_finite(rig):
				stats.nan += 1
			elif not rig.is_ragdolled() and not rig.is_reseating():
				# Bounded: the whole body stays within arm's reach of the seat.
				for b in B.COUNT:
					stats.far = maxf(stats.far, rig.get_bone_position(b).distance_to(seat))

	ride.call(38.0)
	_check(signals.bailed == 0, "the rider bailed %d times during the scripted ride" % signals.bailed)
	var riding_us := float(clock.us) / maxf(stats.ticks, 1)

	# Crash: the bike stops dead and reports it; the ragdoll takes over.
	bike.linear_velocity = Vector3(0.5, 0.0, -5.0)
	bike.fly(false)
	bike.telemetry["crashed"] = true
	bike.crashed.emit(1)
	_check(rig.is_ragdolled() and signals.ragdoll == 1 and signals.bailed == 1, "the crash did not start a ragdoll")
	rig.set_physics_process(true)
	var ragdoll := rig.get_ragdoll()
	var rag_ticks := 0
	var rag_far := 0.0
	var rag_finite := true
	var rag_fast := 0.0
	var rag_node_off := 0.0
	var rag_draw_off := 0.0
	while rag_ticks < 600 and ragdoll != null:
		await physics_frame
		rag_ticks += 1
		clock.t += DT
		for body in ragdoll.bodies:
			rag_finite = rag_finite and body.global_position.is_finite()
			rag_far = maxf(rag_far, body.global_position.distance_to(bike.global_position))
		rag_fast = maxf(rag_fast, ragdoll.get_max_speed())
		rag_finite = rag_finite and _pose_finite(rig)
		# The skeleton node travels with the body (culling / LOD go by the node)
		# and the drawn pelvis is where the pelvis body is.
		var skel := rig.get_skeleton()
		var drawn := skel.global_transform * skel.get_bone_global_pose(skel.find_bone(&"pelvis")).origin
		rag_node_off = maxf(rag_node_off, skel.global_position.distance_to(rig.get_bone_position(B.PELVIS)))
		rag_draw_off = maxf(rag_draw_off, drawn.distance_to(rig.get_bone_position(B.PELVIS)))
		if ragdoll.is_settled() and rag_ticks > 240:
			break
	_check(rag_finite, "ragdoll: non-finite state")
	_check(rag_node_off < 0.01, "ragdoll: the skeleton node is %.2f m from the body (it would be culled / LOD-ed wrongly)" % rag_node_off)
	_check(rag_draw_off < 0.01, "ragdoll: the drawn pelvis is %.3f m from the pelvis body" % rag_draw_off)
	_check(rag_far < 12.0 and rag_fast < 20.0, "ragdoll: %.1f m from the bike, %.1f m/s" % [rag_far, rag_fast])
	_check(ragdoll != null and ragdoll.get_lowest_point() > 0.0, "ragdoll: a body is under the floor")

	# The bike is picked up where it lies: crashed goes false -> re-seat.
	bike.linear_velocity = Vector3.ZERO
	var pelvis_world := rig.get_bone_position(B.PELVIS)
	bike.global_position = Vector3(pelvis_world.x + 0.8, bike.com_height, pelvis_world.z + 0.5)
	rig.reset_physics_interpolation()
	bike.ride(0, 0.0)
	await physics_frame
	await physics_frame
	_check(not rig.is_ragdolled(), "the rider did not re-seat when the bike stopped reporting crashed")
	_check(rig.is_reseating(), "no blend back onto the bike (ragdoll lay 1 m away)")
	var blend_ticks := 0
	var blend_step := 0.0
	var last := rig.get_bone_position(B.PELVIS)
	while rig.is_reseating() and blend_ticks < 240:
		await physics_frame
		blend_ticks += 1
		blend_step = maxf(blend_step, rig.get_bone_position(B.PELVIS).distance_to(last))
		last = rig.get_bone_position(B.PELVIS)
		_check(_pose_finite(rig), "non-finite pose during the re-seat blend")
	_check(blend_ticks > 20 and blend_ticks < 120, "the re-seat blend took %d ticks" % blend_ticks)
	_check(blend_step < 0.08, "the re-seat blend jumped %.3f m in a tick" % blend_step)
	rig.set_physics_process(false)
	_tick(bike, rig, 0.3)
	_check(rig.get_hand_position(true).distance_to(rig.get_grip_position(true)) < 0.012, "after the re-seat the right hand is not on its grip")
	_check(rig.get_bone_position(B.PELVIS).distance_to(seat) < 0.35, "after the re-seat the pelvis is %.2f m from the seat" % rig.get_bone_position(B.PELVIS).distance_to(seat))
	var st := rig.get_trick_state()
	_check(st.feet_on_pegs == 2 and st.hands_on_bars == 2, "after the re-seat the rider does not report holding on")

	bike.ride(0, 10.0)
	_tick(bike, rig, 1.0)
	clock.t += 1.3 + (blend_ticks + 2) * DT
	ride.call(60.0 - clock.t)
	_check(stats.nan == 0, "%d ticks with a non-finite pose" % stats.nan)
	_check(stats.far < 1.6, "a joint was %.2f m from the seat while riding" % stats.far)
	_check(clock.t >= 59.9, "only %.1f s simulated" % clock.t)
	_check(signals.bailed == 1, "bailed %d times in total (expected the one crash)" % signals.bailed)
	print("  60 s ride: %d rig ticks, %.1f us per tick riding (this machine, under whatever else it is running), ragdoll %d ticks (max %.1f m/s, %.1f m), re-seat blend %d ticks, farthest joint %.2f m from the seat" % [
		stats.ticks, riding_us, rag_ticks, rag_fast, rag_far, blend_ticks, stats.far])
	_check(riding_us < 250.0, "rig tick costs %.0f us" % riding_us)
	bike.free()
	floor_body.free()

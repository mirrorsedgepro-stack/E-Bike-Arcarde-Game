extends Node
## Headless integration test of the rider rig on the REAL bike (native
## extension + Jolt) in the testbed:
##   1. rides off the kicker, taps a one-footer in the air -> trick_completed,
##      clean landing, no bail;
##   2. rides off it again holding a superman into the landing -> bailed
##      (&"landed_mid_trick"), ragdoll under Jolt for a few seconds (settles,
##      stays above the ground, finite, bounded speed), reset + recover();
##   3. loops the bike out on the flat -> the bike's own `crashed` -> ragdoll,
##      then reset_bike() -> automatic recover.
##
##   godot --headless --path game --fixed-fps 120 res://tests/rider_ride_test.tscn [-- --trace]
##
## Exit code 0 = pass, 1 = fail.

const KICKER_X := -70.0
const RUNUP_Z := -22.0
const AIR_PITCH_TARGET := deg_to_rad(-4.0)   # roughly the landing slope
var _approach_throttle := 0.75
const PHASE_TIMEOUT := 14.0

enum Phase { SETTLE, JUMP_CLEAN, AFTER_CLEAN, JUMP_BAIL, RAGDOLL_BAIL, RESEAT, LOOP_OUT, RAGDOLL_CRASH, RECOVER, DONE }

var _testbed: Testbed
var _bike: EBikeBody3D
var _rig: RiderRig
var _phase := Phase.SETTLE
var _time := 0.0
var _phase_start := 0.0
var _failures: PackedStringArray = []
var _trace := false

var _started: Array = []
var _completed: Array = []
var _bails: Array = []
var _sketchy: Array = []
var _ragdoll_started := 0
var _ragdoll_settled := 0
var _bike_crashes := 0

var _was_airborne := false
var _air_time_max := 0.0
var _landed_at := -1.0
var _trick_sent := false
var _max_feet_off := 0.0
var _rag_max_speed := 0.0
var _rag_min_y := INF
var _rag_finite := true
var _rag_settle_time := -1.0
var _rag_travel := 0.0
var _rag_start := Vector3.ZERO
var _pose_checks := 0
var _worst_hand := 0.0
var _worst_foot := 0.0
var _tick_usec := 0.0
var _tick_count := 0
var _has_core_props := false
var _summary: PackedStringArray = []


func _ready() -> void:
	_trace = OS.get_cmdline_user_args().has("--trace")
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--throttle="):
			_approach_throttle = arg.trim_prefix("--throttle=").to_float()
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	# The testbed spawns the garage's starter bike; this ride was tuned on the
	# light e-moto.
	_bike.preset = EBikeBody3D.PRESET_LIGHT_EMOTO_6KW
	_bike.rebuild()
	# Use the rig the testbed already has, or attach one the documented way.
	_rig = get_tree().get_first_node_in_group(&"player_rider") as RiderRig
	if _rig == null:
		_rig = RiderRig.new()
		_rig.name = "RiderRig"
		_bike.add_child(_rig)
	_check(get_tree().get_first_node_in_group(&"player_rider") == _rig, "rig not in group 'player_rider'")
	_check(_rig.get_bike() == _bike, "rig did not bind to the player bike")
	_has_core_props = &"feet_off" in _bike
	_rig.trick_started.connect(func(id: StringName) -> void:
		_started.append(id)
		_log("trick_started %s" % id))
	_rig.trick_completed.connect(func(id: StringName, hold: float, ext: float) -> void:
		_completed.append([id, hold, ext])
		_log("trick_completed %s hold %.2f ext %.2f" % [id, hold, ext]))
	_rig.bailed.connect(func(reason: StringName) -> void:
		_bails.append(reason)
		_log("bailed %s" % reason))
	_rig.sketchy_landing.connect(func(id: StringName, ext: float) -> void:
		_sketchy.append([id, ext]))
	_rig.ragdoll_started.connect(func() -> void:
		_ragdoll_started += 1
		_log("ragdoll_started"))
	_rig.ragdoll_settled.connect(func() -> void:
		_ragdoll_settled += 1
		_log("ragdoll_settled"))
	_bike.crashed.connect(func(reason: int) -> void:
		_bike_crashes += 1
		_log("bike crashed reason=%d" % reason))


func _physics_process(delta: float) -> void:
	if _phase == Phase.DONE:
		return
	_time += delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	var airborne: bool = t.airborne
	var in_phase := _time - _phase_start
	if not xf.origin.is_finite():
		_fail("bike state is not finite")
		_finish()
		return
	if in_phase > PHASE_TIMEOUT:
		_fail("phase %s timed out" % Phase.keys()[_phase])
		_finish()
		return
	if _has_core_props:
		_max_feet_off = maxf(_max_feet_off, _bike.feet_off)

	match _phase:
		Phase.SETTLE:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if in_phase > 0.6:
				_check_riding_pose("at rest")
				_goto_runup()
				_enter(Phase.JUMP_CLEAN)

		Phase.JUMP_CLEAN:
			_drive_at_kicker(xf)
			if in_phase > 1.0 and not airborne and int(in_phase * 120.0) % 30 == 0:
				_check_riding_pose("on the run-up")
			if airborne:
				_air_time_max = maxf(_air_time_max, t.air_time)
				if not _trick_sent and t.air_time > 0.05:
					# A tap: the shortest clean one-footer.
					_rig.request_trick(&"one_footer")
					_trick_sent = true
				elif _trick_sent and _rig.get_trick_state().phase == 1:
					_rig.release_trick()
			if _was_airborne and not airborne and _air_time_max > 0.3:
				_landed_at = _time
				_enter(Phase.AFTER_CLEAN)

		Phase.AFTER_CLEAN:
			_bike.set_input(clampf(-(xf.origin.x - KICKER_X) * 0.08 - _heading(xf) * 0.9, -0.3, 0.3), 0.0, 0.25, 0.1)
			if in_phase > 1.5:
				_summary.append("clean jump       : air time %.2f s, started %s, completed %s, bails %s, bike crashed %s" % [
					_air_time_max, _started, _completed, _bails, t.crashed])
				_check(_air_time_max > 0.6, "kicker air time only %.2f s" % _air_time_max)
				_check(_started == [&"one_footer"], "clean jump: trick_started %s" % [_started])
				_check(_completed.size() == 1 and _completed[0][0] == &"one_footer", "clean jump: trick_completed %s" % [_completed])
				if _completed.size() == 1:
					_check(_completed[0][1] >= 0.1 and is_equal_approx(_completed[0][2], 1.0), "clean jump: hold %.2f s, extension %.2f" % [_completed[0][1], _completed[0][2]])
				_check(_bails.is_empty(), "clean jump bailed: %s" % [_bails])
				_check(not _rig.is_ragdolled(), "rider ragdolled after a clean trick")
				_check(not t.crashed, "bike crashed after a clean one-footer (reason %d)" % t.crash_reason)
				var state := _rig.get_trick_state()
				_check(state.phase == 0 and state.feet_on_pegs == 2 and state.hands_on_bars == 2, "state after the clean jump: %s" % state)
				_check_riding_pose("after the clean landing")
				_started.clear()
				_completed.clear()
				_trick_sent = false
				_air_time_max = 0.0
				_bike.clear_crash()
				_goto_runup()
				_enter(Phase.JUMP_BAIL)

		Phase.JUMP_BAIL:
			_drive_at_kicker(xf)
			if airborne and not _trick_sent and t.air_time > 0.05:
				_rig.request_trick(&"superman")      # ... and never let go
				_trick_sent = true
			if _rig.is_ragdolled():
				_check(_bails == [&"landed_mid_trick"], "held superman into the landing: bailed %s" % [_bails])
				_check(_started == [&"superman"] and _completed.is_empty(), "bail jump: started %s completed %s" % [_started, _completed])
				_begin_ragdoll_watch()
				_enter(Phase.RAGDOLL_BAIL)
			elif _trick_sent and not airborne and _was_airborne:
				_landed_at = _time
			elif _trick_sent and _landed_at > _phase_start and _time - _landed_at > 0.05:
				# (the rig ticks after this node, so give it a few ticks)
				_fail("landed with a superman held and the rider did not bail (state %s)" % _rig.get_trick_state())
				_finish()
				return

		Phase.RAGDOLL_BAIL:
			_bike.set_input(0.0, 0.0, 0.3, 0.3)
			_watch_ragdoll(in_phase)
			if in_phase > 5.0 or (_rig.get_ragdoll() != null and _rig.get_ragdoll().is_frozen()) or not _rig.is_ragdolled():
				_check_ragdoll("trick bail")
				_summary.append("trick bail       : ragdoll max %.1f m/s, lowest body %.2f m, settled after %.2f s, travelled %.1f m, bike crashed %s (feet_off seen by core: %s)" % [
					_rag_max_speed, _rag_min_y, _rag_settle_time, _rag_travel, t.crashed,
					("%.2f" % _max_feet_off) if _has_core_props else "n/a (core has no feet_off yet)"])
				# What the lead's reset hook does: reset the bike, then recover().
				_testbed.reset_bike(_flat_spot())
				_rig.recover()
				_enter(Phase.RESEAT)

		Phase.RESEAT:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if in_phase > 0.8:
				_check(not _rig.is_ragdolled() and _rig.get_ragdoll() == null, "recover() left a ragdoll")
				_check(not _rig.get_skeleton().top_level, "skeleton still detached after recover()")
				var state := _rig.get_trick_state()
				_check(state.feet_on_pegs == 2 and state.hands_on_bars == 2 and state.phase == 0, "state after recover(): %s" % state)
				_check(_count_bodies(_rig) == 0, "%d ragdoll bodies leaked" % _count_bodies(_rig))
				_check_riding_pose("after recover()")
				_bails.clear()
				_ragdoll_started = 0
				_ragdoll_settled = 0
				_bike.power_map = EBikeBody3D.POWER_MAP_FULL
				_enter(Phase.LOOP_OUT)

		Phase.LOOP_OUT:
			# Full throttle, weight all the way back: flips the bike over backwards.
			_bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0, 0.0)
			if _rig.is_ragdolled():
				_check(t.crashed and _bike_crashes >= 1, "ragdoll without a bike crash in the loop-out phase")
				_check(_bails == [&"crash"], "bike crash: bailed %s" % [_bails])
				_begin_ragdoll_watch()
				_enter(Phase.RAGDOLL_CRASH)
			elif t.crashed and in_phase > 0.1:
				_fail("bike crashed (reason %d) and the rider stayed on" % t.crash_reason)
				_finish()
				return

		Phase.RAGDOLL_CRASH:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			_watch_ragdoll(in_phase)
			if in_phase > 5.0 or (_rig.get_ragdoll() != null and _rig.get_ragdoll().is_frozen()):
				_check_ragdoll("bike crash")
				_summary.append("bike crash       : reason %d, ragdoll max %.1f m/s, lowest body %.2f m, settled after %.2f s, travelled %.1f m" % [
					t.crash_reason, _rag_max_speed, _rag_min_y, _rag_settle_time, _rag_travel])
				# Only the bike is reset here: the rig must notice on its own.
				_testbed.reset_bike(_flat_spot())
				_enter(Phase.RECOVER)

		Phase.RECOVER:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if in_phase > 0.8:
				_check(not t.crashed, "bike still crashed after reset_bike()")
				_check(not _rig.is_ragdolled(), "rider did not recover on its own after reset_bike()")
				_check(_count_bodies(_rig) == 0, "%d ragdoll bodies leaked after the automatic recover" % _count_bodies(_rig))
				_check_riding_pose("after the automatic recover")
				_finish()
				return

	_was_airborne = airborne
	if _trace and int(_time * 120.0) % 30 == 0:
		_log("z %.1f y %.2f v %.1f km/h air %s trick %s" % [xf.origin.z, xf.origin.y, _bike.get_speed_kmh(), airborne, _rig.get_trick_state()])


# ---------------------------------------------------------------- helpers --

func _goto_runup() -> void:
	var com_height: float = _bike.get_spec().geo.com_height
	_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(KICKER_X, com_height + 0.03, RUNUP_Z)))
	_bike.power_map = EBikeBody3D.POWER_MAP_RACE
	_was_airborne = false


func _flat_spot() -> Transform3D:
	var com_height: float = _bike.get_spec().geo.com_height
	return Transform3D(Basis.IDENTITY, Vector3(-20.0, com_height + 0.03, 0.0))


func _drive_at_kicker(xf: Transform3D) -> void:
	var steer := clampf(-(xf.origin.x - KICKER_X) * 0.08 - _heading(xf) * 0.9, -0.35, 0.35)
	var t := _bike.get_telemetry()
	if t.airborne:
		# Hands-off the bike noses over off this lip, so fly it like a rider:
		# weight and throttle (rear-wheel reaction) hold the nose up.
		var error: float = AIR_PITCH_TARGET - float(t.pitch_angle)
		_bike.set_input(0.0, clampf(error * 6.0, 0.0, 1.0), 0.0, 0.0, 0.0, clampf(error * 5.0, -1.0, 1.0), 0.0)
		if _trace and int(_time * 120.0) % 12 == 0:
			print("   air: pitch %+.1f deg  y %.2f z %.1f" % [rad_to_deg(t.pitch_angle), xf.origin.y, xf.origin.z])
	else:
		_bike.set_input(steer, _approach_throttle, 0.0, 0.0)


func _heading(xf: Transform3D) -> float:
	var f := -xf.basis.z
	return atan2(f.x, -f.z)


## Hands on the grips and feet on the pegs, measured on the real skeleton.
func _check_riding_pose(when: String) -> void:
	if _rig.is_ragdolled():
		_fail("%s: rider is ragdolled" % when)
		return
	var skel := _rig.get_skeleton()
	var mounts := _rig.get_mounts()
	var worst_hand := 0.0
	for right: bool in [false, true]:
		var pose := skel.get_bone_global_pose(skel.find_bone(&"hand_r" if right else &"hand_l"))
		var palm := pose.origin + pose.basis * Vector3.DOWN * 0.081
		worst_hand = maxf(worst_hand, palm.distance_to(_rig.get_grip_position(right)))
	var state := _rig.get_trick_state()
	_worst_hand = maxf(_worst_hand, worst_hand)
	_check(worst_hand < 0.015, "%s: a hand is %.3f m off its grip" % [when, worst_hand])
	if state.leg_out == 0.0 and _rig.get_leg_out_controller().dab == 0.0:
		var ankle := Vector3(0.0, 0.085, 0.07)
		var foot := maxf(
				skel.get_bone_global_pose(skel.find_bone(&"foot_l")).origin.distance_to(mounts.peg_left + ankle),
				skel.get_bone_global_pose(skel.find_bone(&"foot_r")).origin.distance_to(mounts.peg_right + ankle))
		_worst_foot = maxf(_worst_foot, foot)
		_check(foot < 0.01, "%s: a foot is %.3f m off its peg" % [when, foot])
	for i in skel.get_bone_count():
		if not skel.get_bone_global_pose(i).origin.is_finite():
			_fail("%s: bone %s is not finite" % [when, skel.get_bone_name(i)])
			break
	_pose_checks += 1


func _begin_ragdoll_watch() -> void:
	_rag_max_speed = 0.0
	_rag_min_y = INF
	_rag_finite = true
	_rag_settle_time = -1.0
	_rag_travel = 0.0
	var ragdoll := _rig.get_ragdoll()
	_rag_start = ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position
	_check(ragdoll.get_body_count() <= 11, "ragdoll has %d bodies" % ragdoll.get_body_count())
	_check(absf(ragdoll.get_total_mass() - float(_bike.get_spec().rider.mass)) < 0.1, "ragdoll mass %.1f kg" % ragdoll.get_total_mass())
	# It must leave with the bike's motion, not from rest.
	var v: Vector3 = ragdoll.bodies[RiderRagdoll.Seg.PELVIS].linear_velocity
	_check(v.distance_to(_bike.linear_velocity) < 6.0, "ragdoll pelvis velocity %s vs bike %s" % [v, _bike.linear_velocity])
	_log("ragdoll spawned at %s, v %s (bike v %s)" % [_rag_start, v, _bike.linear_velocity])


func _watch_ragdoll(in_phase: float) -> void:
	var ragdoll := _rig.get_ragdoll()
	if ragdoll == null:
		return
	_rag_max_speed = maxf(_rag_max_speed, ragdoll.get_max_speed())
	for body in ragdoll.bodies:
		if not (body.global_position.is_finite() and body.linear_velocity.is_finite()):
			_rag_finite = false
		_rag_min_y = minf(_rag_min_y, body.global_position.y)
	_rag_travel = ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position.distance_to(_rag_start)
	if _rag_settle_time < 0.0 and ragdoll.is_settled():
		_rag_settle_time = in_phase
	var skel := _rig.get_skeleton()
	if not skel.get_bone_global_pose(0).origin.is_finite():
		_rag_finite = false


func _check_ragdoll(what: String) -> void:
	_check(_ragdoll_started == 1, "%s: ragdoll_started fired %d times" % [what, _ragdoll_started])
	_check(_rag_finite, "%s: ragdoll state went non-finite" % what)
	_check(_rag_max_speed < 40.0, "%s: ragdoll exploded (%.1f m/s)" % [what, _rag_max_speed])
	_check(_rag_min_y > -0.02, "%s: a ragdoll body fell through the ground (y %.3f)" % [what, _rag_min_y])
	_check(_rag_settle_time > 0.0 and _ragdoll_settled == 1, "%s: ragdoll did not settle within 5 s" % what)


func _count_bodies(node: Node) -> int:
	var n := 0
	for child in node.get_children():
		if child.is_queued_for_deletion():
			continue
		if child is RigidBody3D:
			n += 1
		n += _count_bodies(child)
	return n


func _enter(phase: Phase) -> void:
	_phase = phase
	_phase_start = _time
	_log("phase -> %s" % Phase.keys()[phase])


func _log(what: String) -> void:
	if _trace:
		var p := _bike.global_position
		print("[%6.2f s] %s  (pos %.1f %.2f %.1f, %.1f km/h)" % [_time, what, p.x, p.y, p.z, _bike.get_speed_kmh()])


func _finish() -> void:
	_phase = Phase.DONE
	print("---- rider ride test: %.1f s simulated ----" % _time)
	for line in _summary:
		print(line)
	print("riding pose      : %d checks, worst hand-grip error %.4f m, worst foot-peg error %.4f m" % [_pose_checks, _worst_hand, _worst_foot])
	if _failures.is_empty():
		print("RIDER RIDE: PASS")
	else:
		for f in _failures:
			print("FAIL: ", f)
		print("RIDER RIDE: FAIL (%d)" % _failures.size())
	get_tree().quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_fail(what)


func _fail(what: String) -> void:
	if not _failures.has(what):
		_failures.append(what)

extends SceneTree
## Headless logic test for res://rider and the trick layer of res://input.
##
##   godot --headless --path game --import        # once, builds the class cache
##   godot --headless --path game -s res://tests/rider_logic_test.gd
##
## Uses fake bikes (scripted telemetry), so it does not need the native
## extension - except the RiderInput case, which is skipped without it.
## The ragdoll cases run real Jolt bodies for a few seconds.
## Exit code 0 = all cases passed, 1 = at least one failed.

const DT := 1.0 / 120.0
const GRAVEL := 5
const HARDPACK := 4
const DRY_ASPHALT := 0

var _failures := 0
var _checks := 0
var _case := ""


## Stand-in for EBikeBody3D with the Phase 2 rider properties.
class FakeBike:
	extends Node3D
	signal crashed(reason: int)
	var linear_velocity := Vector3.ZERO
	var angular_velocity := Vector3.ZERO
	var feet_off := 0.0
	var hands_off := 0.0
	var leg_out := 0.0
	var steer := 0.0
	var telemetry: Dictionary = {}

	func _init() -> void:
		add_to_group(&"player_bike")
		ride(0, 0.0)

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_steer_angle() -> float:
		return steer

	func get_steer_axis() -> Vector3:
		return Vector3(0.0, sin(deg_to_rad(64.0)), cos(deg_to_rad(64.0)))

	func get_wheel_rest_position(wheel: int) -> Vector3:
		return Vector3(0.0, -0.28, -0.68 if wheel == 0 else 0.58)

	func get_wheel_transform(wheel: int) -> Transform3D:
		return Transform3D(Basis.IDENTITY, get_wheel_rest_position(wheel))

	func get_wheel_radius(_wheel: int) -> float:
		return 0.34

	func get_spec() -> Dictionary:
		return { "name": "fake", "rider": { "mass": 78.0 }, "geo": { "wheelbase": 1.26, "com_height": 0.62 } }

	## Upright on `surface` at `speed` m/s.
	func ride(surface: int, speed: float) -> void:
		linear_velocity = Vector3(0.0, 0.0, -speed)
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"steer_angle": 0.0, "drift_angle": 0.0, "yaw_rate": 0.0, "accel_long": 0.0,
			"airborne": false, "air_time": 0.0, "landing_impact": 0.0,
			"rider_offset": Vector3.ZERO, "crashed": false, "crash_reason": 0,
			"front_grounded": true, "rear_grounded": true,
			"front_surface": surface, "rear_surface": surface,
			"front_susp_velocity": 0.0, "rear_susp_velocity": 0.0,
			"rear_contact_point": Vector3(0.0, 0.0, 0.58), "rear_contact_normal": Vector3.UP,
		}

	func fly(air_time: float) -> void:
		telemetry["airborne"] = true
		telemetry["air_time"] = air_time
		telemetry["front_grounded"] = false
		telemetry["rear_grounded"] = false

	func land() -> void:
		telemetry["airborne"] = false
		telemetry["air_time"] = 0.0
		telemetry["front_grounded"] = true
		telemetry["rear_grounded"] = true


## The bike as it is before the core stream lands: no feet_off / hands_off /
## leg_out, no steering or wheel queries, no crashed signal.
class BareBike:
	extends Node3D
	var telemetry: Dictionary = { "airborne": true, "air_time": 1.0, "crashed": false }

	func get_telemetry() -> Dictionary:
		return telemetry


class FakeRider:
	extends Node
	var requests: Array = []
	var releases := 0
	var leg := 0.0
	var airborne := true

	func _init() -> void:
		add_to_group(&"player_rider")

	func request_trick(id: StringName, mirror := false) -> bool:
		requests.append([id, mirror])
		return true

	func release_trick() -> void:
		releases += 1

	func set_manual_leg_out(side: float) -> void:
		leg = side

	func is_airborne() -> bool:
		return airborne


class SignalLog:
	extends RefCounted
	var started: Array = []
	var completed: Array = []
	var bails: Array = []
	var sketchy: Array = []
	var ragdoll_started := 0
	var ragdoll_settled := 0

	func on_started(id: StringName) -> void:
		started.append(id)

	func on_completed(id: StringName, hold: float, extension: float) -> void:
		completed.append([id, hold, extension])

	func on_bailed(reason: StringName) -> void:
		bails.append(reason)

	func on_sketchy(id: StringName, extension: float) -> void:
		sketchy.append([id, extension])

	func on_ragdoll_started() -> void:
		ragdoll_started += 1

	func on_ragdoll_settled() -> void:
		ragdoll_settled += 1


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	await process_frame
	_test_ik()
	_test_library()
	_test_controller_timing()
	_test_controller_limbs()
	_test_controller_landing()
	_test_leg_out_controller()
	_test_rig_contract_and_grips()
	_test_rig_trick_and_landing()
	_test_rig_leg_out()
	_test_rig_bare_bike()
	_test_input()
	await _test_ragdoll()
	_test_performance()

	print("rider logic test: %d checks, %d failed" % [_checks, _failures])
	print("RIDER LOGIC: PASS" if _failures == 0 else "RIDER LOGIC: FAIL")
	quit(1 if _failures > 0 else 0)


# ------------------------------------------------------------------ cases --

func _test_ik() -> void:
	_case = "two-bone IK"
	var ik := TwoBoneIK.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261223
	var worst_reach := 0.0
	var worst_len := 0.0
	var pole_wrong := 0
	var not_finite := 0
	var reachable := 0
	for i in 4000:
		var la := rng.randf_range(0.2, 0.5)
		var lb := rng.randf_range(0.2, 0.5)
		var root := Vector3(rng.randf_range(-2, 2), rng.randf_range(-2, 2), rng.randf_range(-2, 2))
		var dir := Vector3(rng.randfn(), rng.randfn(), rng.randfn()).normalized()
		var dist := rng.randf_range(absf(la - lb) + 0.002, la + lb)
		var target := root + dir * dist
		var pole := Vector3(rng.randfn(), rng.randfn(), rng.randfn())
		ik.solve(root, target, pole, la, lb)
		if not (ik.mid.is_finite() and ik.end.is_finite() and ik.bend.is_finite()):
			not_finite += 1
			continue
		reachable += 1
		worst_reach = maxf(worst_reach, ik.end.distance_to(target))
		worst_len = maxf(worst_len, absf(ik.mid.distance_to(root) - la))
		worst_len = maxf(worst_len, absf(ik.end.distance_to(ik.mid) - lb))
		# The middle joint must be on the pole's side of the root->target line.
		var pole_perp := pole - dir * pole.dot(dir)
		var off := ik.mid - root
		off -= dir * off.dot(dir)
		if pole_perp.length() > 0.05 and off.length() > 0.002 and off.dot(pole_perp) <= 0.0:
			pole_wrong += 1
		if not ik.reached:
			pole_wrong += 1
	_check(not_finite == 0, "%d of 4000 reachable solves were not finite" % not_finite)
	_check(worst_reach < 0.001, "end effector misses reachable targets by %.5f m" % worst_reach)
	_check(worst_len < 1e-4, "bone lengths drift by %.6f m" % worst_len)
	_check(pole_wrong == 0, "%d solves bent away from the pole / reported unreached" % pole_wrong)
	print("  ik: %d reachable solves, worst miss %.7f m, worst bone-length error %.7f m" % [reachable, worst_reach, worst_len])

	# Out of reach: clamps on the line, stays finite, says so.
	ik.solve(Vector3.ZERO, Vector3(0, 0, -3.0), Vector3.UP, 0.4, 0.4)
	_check(not ik.reached, "target 3 m away reported as reached")
	_check(ik.end.is_equal_approx(Vector3(0, 0, -0.8)), "out-of-reach end is %s, expected (0,0,-0.8)" % ik.end)
	_check(ik.mid.is_finite() and absf(ik.mid.distance_to(Vector3.ZERO) - 0.4) < 1e-4, "out-of-reach mid joint is off")
	_check(ik.extension > 0.999, "extension %.3f for a straight limb" % ik.extension)
	# max_stretch keeps a bend.
	ik.solve(Vector3.ZERO, Vector3(0, 0, -3.0), Vector3.UP, 0.4, 0.4, 0.95)
	_check(absf(ik.end.length() - 0.76) < 1e-4 and ik.mid.y > 0.05, "max_stretch 0.95 did not keep the elbow bent (mid %s)" % ik.mid)
	# Too close (shorter than |la - lb|).
	ik.solve(Vector3.ZERO, Vector3(0, 0, -0.01), Vector3.UP, 0.5, 0.2)
	_check(not ik.reached and ik.mid.is_finite() and ik.end.is_finite(), "too-close target not clamped cleanly")
	_check(absf(ik.end.distance_to(ik.mid) - 0.2) < 1e-3, "too-close clamp broke the lower bone length")
	# Degenerate inputs must never produce NaN.
	var nan := Vector3(NAN, 0, 0)
	var cases := [
		[Vector3.ZERO, Vector3.ZERO, Vector3.UP],                 # target on the root
		[Vector3.ZERO, Vector3(0, -0.5, 0), Vector3.UP],          # pole parallel to the limb
		[Vector3.ZERO, Vector3(0, -0.5, 0), Vector3.ZERO],        # no pole
		[Vector3.ZERO, Vector3.ZERO, Vector3.ZERO],               # nothing at all
		[Vector3.ZERO, Vector3(0.5, 0, 0), Vector3.RIGHT],        # pole parallel, along the fallback axis
		[Vector3.ZERO, Vector3(0, -0.5, 0), nan],                 # garbage pole
	]
	for c: Array in cases:
		ik.solve(c[0], c[1], c[2], 0.4, 0.4)
		_check(ik.mid.is_finite() and ik.end.is_finite() and ik.bend.is_finite(),
				"NaN for root %s target %s pole %s" % c)
		_check(absf(ik.mid.length() - 0.4) < 1e-3, "degenerate case broke the upper bone length (%s)" % [c])
	# Determinism: same input, same bits.
	ik.solve(Vector3(0.1, 0.2, 0.3), Vector3(0.4, -0.1, 0.2), Vector3(0, 0, -1), 0.3, 0.27)
	var first := ik.mid
	ik.solve(Vector3(0.1, 0.2, 0.3), Vector3(0.4, -0.1, 0.2), Vector3(0, 0, -1), 0.3, 0.27)
	_check(ik.mid == first, "solver is not deterministic")


func _test_library() -> void:
	_case = "trick library"
	var lib := TrickLibrary.new()
	var expected := {
		&"one_footer": [1, 0], &"no_footer": [2, 0], &"can_can": [1, 0], &"nac_nac": [1, 0],
		&"heel_clicker": [2, 0], &"superman": [2, 0], &"seat_grab": [2, 1],
	}
	_check(lib.get_ids().size() == 7, "library has %d tricks, expected 7" % lib.get_ids().size())
	var last_difficulty := 0
	for id: StringName in TrickLibrary.IDS:
		var def := lib.get_trick(id)
		_check(def != null, "trick %s missing" % id)
		if def == null:
			continue
		_check(def.feet_off_count() == expected[id][0], "%s takes %d feet off, expected %d" % [id, def.feet_off_count(), expected[id][0]])
		_check(def.hands_off_count() == expected[id][1], "%s takes %d hands off, expected %d" % [id, def.hands_off_count(), expected[id][1]])
		_check(def.extend_time > 0.05 and def.return_time > 0.05 and def.min_hold > 0.0, "%s has a zero timing" % id)
		_check(def.return_time >= def.extend_time, "%s returns faster than it extends" % id)
		_check(def.difficulty >= last_difficulty and def.difficulty >= 1 and def.difficulty <= 5, "%s difficulty %d out of order" % [id, def.difficulty])
		last_difficulty = def.difficulty
		for limb in 4:
			if def.limb_off[limb] != 0:
				_check(def.limb_offset[limb].length() > 0.05, "%s limb %d is off but has no target" % [id, limb])
	_check(lib.get_trick(&"backflip") == null, "unknown trick id returned a definition")
	var one := lib.get_trick(&"one_footer")
	var mirrored := lib.get_trick(&"one_footer", true)
	_check(one.limb_off[TrickDef.Limb.FOOT_R] == 1 and one.limb_off[TrickDef.Limb.FOOT_L] == 0, "one_footer should lift the right foot")
	_check(mirrored.limb_off[TrickDef.Limb.FOOT_L] == 1 and mirrored.limb_off[TrickDef.Limb.FOOT_R] == 0, "mirrored one_footer should lift the left foot")
	_check(is_equal_approx(mirrored.limb_offset[TrickDef.Limb.FOOT_L].x, -one.limb_offset[TrickDef.Limb.FOOT_R].x), "mirrored offset x not negated")
	_check(lib.get_trick(&"one_footer", true) == mirrored, "mirrored variant is not cached")
	_check(lib.get_trick(&"nac_nac", true).torso_yaw == -lib.get_trick(&"nac_nac").torso_yaw, "mirrored yaw not negated")


func _test_controller_timing() -> void:
	_case = "trick timing"
	var tc := TrickController.new()
	var sig := SignalLog.new()
	_connect_controller(tc, sig)
	var def := tc.library.get_trick(&"superman")

	# Contract dictionary.
	var state := tc.get_state()
	for key: String in ["trick", "phase", "extension", "hold_time", "feet_on_pegs", "hands_on_bars", "leg_out"]:
		_check(state.has(key), "state key '%s' missing" % key)
	_check(state.size() == 7, "state has %d keys, contract lists 7" % state.size())
	_check(state.trick is StringName and state.trick == &"" and state.phase == 0, "idle state wrong: %s" % state)
	_check(state.feet_on_pegs == 2 and state.hands_on_bars == 2, "idle limbs not on the bike")
	_check(state.has(&"hold_time") and state[&"extension"] is float, "StringName key lookup failed")

	_check(not tc.request(&"backflip"), "unknown trick accepted")
	# On the ground: stays pending.
	_check(tc.request(&"superman"), "superman rejected")
	_step(tc, 0.5, false, 0.0)
	_check(tc.phase == TrickController.Phase.IDLE and sig.started.is_empty(), "trick started on the ground")
	# Just left the ground: still pending until min_air_time.
	tc.update(DT, true, 0.05)
	_check(tc.phase == TrickController.Phase.IDLE, "trick started %.2f s after take-off" % 0.05)
	tc.update(DT, true, 0.2)
	_check(tc.phase == TrickController.Phase.EXTENDING and sig.started == [&"superman"], "pending trick did not start in the air")
	_check(tc.get_state().trick == &"superman" and tc.get_state().phase == 1, "state does not show the running trick")

	# Extending takes extend_time.
	var t_extend := _run_until_phase(tc, TrickController.Phase.HELD, 2.0)
	_check(absf(t_extend - def.extend_time) <= DT * 2.0, "extend took %.3f s, expected %.3f" % [t_extend, def.extend_time])
	_check(is_equal_approx(tc.extension, 1.0), "extension %.3f at hold" % tc.extension)
	_step(tc, 0.6, true, 1.0)
	_check(tc.phase == TrickController.Phase.HELD and absf(tc.hold_time - 0.6) < DT * 2.0, "hold time %.3f after 0.6 s held" % tc.hold_time)
	_check(tc.get_state().hold_time == tc.hold_time and tc.get_state().phase == 2, "state hold/phase wrong")

	# Release: the return takes return_time.
	tc.release()
	tc.update(DT, true, 1.0)
	_check(tc.phase == TrickController.Phase.RETURNING, "release did not start the return")
	_check(sig.completed.is_empty(), "completed before the limbs were back")
	var t_return := _run_until_phase(tc, TrickController.Phase.IDLE, 2.0) + DT
	_check(absf(t_return - def.return_time) <= DT * 2.0, "return took %.3f s, expected %.3f" % [t_return, def.return_time])
	_check(sig.completed.size() == 1, "trick_completed fired %d times" % sig.completed.size())
	if sig.completed.size() == 1:
		_check(sig.completed[0][0] == &"superman", "completed the wrong trick")
		_check(absf(sig.completed[0][1] - 0.6) < 0.03, "completed hold_time %.3f, expected ~0.6" % sig.completed[0][1])
		_check(is_equal_approx(sig.completed[0][2], 1.0), "completed extension %.3f" % sig.completed[0][2])
	_check(tc.get_state().trick == &"" and tc.get_state().extension == 0.0, "state not idle after completion")
	_check(sig.bails.is_empty(), "bailed without landing")
	print("  superman: extend %.3f s, return %.3f s (data: %.2f / %.2f)" % [t_extend, t_return, def.extend_time, def.return_time])

	# Tap (commit_on_tap): full extension, min_hold, return.
	sig.completed.clear()
	var one := tc.library.get_trick(&"one_footer")
	tc.request(&"one_footer")
	tc.update(DT, true, 1.0)
	tc.release()
	var total := DT
	while tc.is_active() and total < 3.0:
		tc.update(DT, true, 1.0)
		total += DT
	var expected_total := one.extend_time + one.min_hold + one.return_time
	_check(absf(total - expected_total) < DT * 4.0, "tap took %.3f s, expected %.3f" % [total, expected_total])
	_check(sig.completed.size() == 1 and sig.completed[0][1] >= one.min_hold - DT, "tap did not hold for min_hold")

	# commit_on_tap off: release during the extension turns straight around.
	sig.completed.clear()
	tc.commit_on_tap = false
	tc.request(&"superman")
	_step(tc, 0.1, true, 1.0)
	tc.release()
	tc.update(DT, true, 1.0)
	_check(tc.phase == TrickController.Phase.RETURNING and tc.extension < 0.4, "early release did not abort the extension")
	_run_until_phase(tc, TrickController.Phase.IDLE, 2.0)
	_check(sig.completed.size() == 1 and sig.completed[0][1] == 0.0 and sig.completed[0][2] < 0.4,
			"aborted trick should report hold 0 and its peak extension: %s" % [sig.completed])
	tc.commit_on_tap = true

	# A second request while one runs waits its turn.
	sig.started.clear()
	tc.request(&"no_footer")
	tc.update(DT, true, 1.0)
	tc.request(&"can_can")
	_step(tc, 0.05, true, 1.0)
	_check(tc.get_trick_id() == &"no_footer", "second request replaced the running trick")
	var guard := 0.0
	while sig.started.size() < 2 and guard < 3.0:
		tc.update(DT, true, 1.0)
		guard += DT
	_check(sig.started == [&"no_footer", &"can_can"], "queued trick did not start after the first: %s" % [sig.started])
	tc.reset()
	_check(not tc.is_active() and tc.feet_off() == 0.0, "reset() left the controller active")


func _test_controller_limbs() -> void:
	_case = "limbs per trick"
	var expected := {
		&"one_footer": [1, 2], &"no_footer": [0, 2], &"can_can": [1, 2], &"nac_nac": [1, 2],
		&"heel_clicker": [0, 2], &"superman": [0, 2], &"seat_grab": [0, 1],
	}
	for id: StringName in TrickLibrary.IDS:
		var tc := TrickController.new()
		tc.request(id)
		tc.update(DT, true, 1.0)
		_check(tc.feet_on_pegs() == 2 and tc.hands_on_bars() == 2, "%s: limbs off on the first tick" % id)
		_run_until_phase(tc, TrickController.Phase.HELD, 2.0)
		var state := tc.get_state()
		_check(state.feet_on_pegs == expected[id][0], "%s: feet_on_pegs %d, expected %d" % [id, state.feet_on_pegs, expected[id][0]])
		_check(state.hands_on_bars == expected[id][1], "%s: hands_on_bars %d, expected %d" % [id, state.hands_on_bars, expected[id][1]])
		_check(is_equal_approx(tc.feet_off(), (2 - expected[id][0]) * 0.5), "%s: feet_off %.2f" % [id, tc.feet_off()])
		_check(is_equal_approx(tc.hands_off(), (2 - expected[id][1]) * 0.5), "%s: hands_off %.2f" % [id, tc.hands_off()])
		tc.release()
		_run_until_phase(tc, TrickController.Phase.IDLE, 3.0)
		_check(tc.feet_on_pegs() == 2 and tc.hands_on_bars() == 2 and tc.feet_off() == 0.0, "%s: limbs not back after the return" % id)


func _test_controller_landing() -> void:
	_case = "landing"
	# Landing at full extension: bail.
	var tc := TrickController.new()
	var sig := SignalLog.new()
	_connect_controller(tc, sig)
	tc.request(&"no_footer")
	tc.update(DT, true, 1.0)
	_run_until_phase(tc, TrickController.Phase.HELD, 2.0)
	_check(tc.touchdown(), "touchdown at full extension was not a bail")
	_check(sig.bails == [&"landed_mid_trick"], "bailed signal: %s" % [sig.bails])
	_check(not tc.is_active() and sig.completed.is_empty(), "bail left the trick running / completed it")

	# Landing while still returning above the threshold: bail too.
	tc = TrickController.new()
	sig = SignalLog.new()
	_connect_controller(tc, sig)
	tc.request(&"superman")
	tc.update(DT, true, 1.0)
	_run_until_phase(tc, TrickController.Phase.HELD, 2.0)
	tc.release()
	_step(tc, 0.3, true, 1.0)    # min hold 0.2 + part of the 0.5 s return
	_check(tc.phase == TrickController.Phase.RETURNING and tc.extension > tc.bail_extension, "setup: expected a half-returned superman (ext %.2f)" % tc.extension)
	_check(tc.touchdown() and sig.bails.size() == 1, "landing with the legs half back was not a bail")

	# Landing almost back: sketchy, no bail, completes quickly.
	tc = TrickController.new()
	sig = SignalLog.new()
	_connect_controller(tc, sig)
	tc.request(&"superman")
	tc.update(DT, true, 1.0)
	_run_until_phase(tc, TrickController.Phase.HELD, 2.0)
	tc.release()
	var guard := 0.0
	while tc.extension > 0.2 and guard < 3.0:
		tc.update(DT, true, 1.0)
		guard += DT
	_check(not tc.touchdown(), "landing at extension %.2f bailed" % tc.extension)
	_check(sig.bails.is_empty() and sig.sketchy.size() == 1, "expected one sketchy_landing and no bail")
	_step(tc, 0.1, false, 0.0)
	_check(not tc.is_active() and sig.completed.size() == 1, "sketchy landing did not finish the trick")

	# Completed before landing: clean.
	tc = TrickController.new()
	sig = SignalLog.new()
	_connect_controller(tc, sig)
	tc.request(&"can_can")
	tc.update(DT, true, 1.0)
	_run_until_phase(tc, TrickController.Phase.HELD, 2.0)
	_step(tc, 0.25, true, 1.0)
	tc.release()
	_run_until_phase(tc, TrickController.Phase.IDLE, 3.0)
	_check(not tc.touchdown(), "touchdown after a finished trick bailed")
	_check(sig.bails.is_empty() and sig.sketchy.is_empty(), "clean landing produced bail/sketchy signals")
	_check(sig.completed.size() == 1 and absf(sig.completed[0][1] - 0.25) < 0.03, "clean trick hold time: %s" % [sig.completed])

	# Still holding the button when the wheels touch down at full extension.
	tc = TrickController.new()
	sig = SignalLog.new()
	_connect_controller(tc, sig)
	tc.request(&"one_footer")
	tc.update(DT, true, 1.0)
	_run_until_phase(tc, TrickController.Phase.HELD, 2.0)
	tc.touchdown()
	_step(tc, 0.5, false, 0.0)
	_check(sig.bails.size() == 1 and sig.started.size() == 1, "held input restarted the trick on the ground after a bail")


func _test_leg_out_controller() -> void:
	_case = "leg-out rule"
	var bike := FakeBike.new()
	var leg := LegOutController.new()

	# Right-hand slide on gravel.
	bike.ride(GRAVEL, 11.0)
	bike.telemetry["lean_angle"] = deg_to_rad(32.0)
	bike.telemetry["drift_angle"] = deg_to_rad(9.0)
	bike.telemetry["steer_angle"] = deg_to_rad(-4.0)   # opposite lock
	_step_leg(leg, bike, 0.5)
	_check(leg.value > 0.95, "right-hand gravel slide: leg_out %.2f, expected +1" % leg.value)
	# Picking the bike up releases it.
	bike.telemetry["lean_angle"] = deg_to_rad(5.0)
	bike.telemetry["drift_angle"] = 0.0
	_step_leg(leg, bike, 0.6)
	_check(leg.value == 0.0, "leg still out (%.2f) with the bike upright" % leg.value)
	# Left-hand.
	bike.telemetry["lean_angle"] = deg_to_rad(-30.0)
	bike.telemetry["drift_angle"] = deg_to_rad(-8.0)
	_step_leg(leg, bike, 0.5)
	_check(leg.value < -0.95, "left-hand gravel slide: leg_out %.2f, expected -1" % leg.value)
	# Hysteresis: easing off a little keeps it out.
	bike.telemetry["lean_angle"] = deg_to_rad(-13.0)
	bike.telemetry["drift_angle"] = 0.0
	_step_leg(leg, bike, 0.3)
	_check(leg.value < -0.95, "leg came in at 13 deg (should hold to ~10)")

	# Hardpack flat-track turn without measurable drift: lean + steer.
	leg.reset()
	bike.ride(HARDPACK, 9.0)
	bike.telemetry["lean_angle"] = deg_to_rad(27.0)
	bike.telemetry["steer_angle"] = deg_to_rad(6.0)
	_step_leg(leg, bike, 0.5)
	_check(leg.value > 0.95, "hardpack flat-track turn: leg_out %.2f" % leg.value)

	# Dry asphalt: upright, and leaned without sliding -> never.
	leg.reset()
	bike.ride(DRY_ASPHALT, 14.0)
	_step_leg(leg, bike, 0.5)
	_check(leg.value == 0.0, "upright on dry asphalt: leg_out %.2f" % leg.value)
	bike.telemetry["lean_angle"] = deg_to_rad(40.0)
	bike.telemetry["steer_angle"] = deg_to_rad(3.0)
	bike.telemetry["drift_angle"] = deg_to_rad(2.0)
	_step_leg(leg, bike, 0.5)
	_check(leg.value == 0.0, "gripping asphalt corner at 40 deg: leg_out %.2f" % leg.value)
	bike.telemetry["drift_angle"] = deg_to_rad(18.0)
	_step_leg(leg, bike, 0.5)
	_check(leg.value > 0.95, "asphalt slide (18 deg drift): leg_out %.2f" % leg.value)

	# Never in the air, never during a trick, too slow / too fast.
	leg.reset()
	bike.ride(GRAVEL, 11.0)
	bike.telemetry["lean_angle"] = deg_to_rad(32.0)
	bike.telemetry["drift_angle"] = deg_to_rad(9.0)
	bike.fly(0.5)
	_step_leg(leg, bike, 0.5)
	_check(leg.value == 0.0, "leg out in the air")
	bike.land()
	for i in 60:
		leg.update(DT, bike.telemetry, true)
	_check(leg.value == 0.0, "leg out while a trick is running")
	bike.telemetry["forward_speed"] = 40.0
	_step_leg(leg, bike, 0.5)
	_check(leg.value == 0.0, "leg out at 144 km/h")

	# Manual override, any surface, ground only.
	leg.reset()
	bike.ride(DRY_ASPHALT, 8.0)
	leg.manual = -1.0
	_step_leg(leg, bike, 0.5)
	_check(leg.value < -0.95, "manual left leg-out: %.2f" % leg.value)
	leg.manual = 1.0
	_step_leg(leg, bike, 1.0)
	_check(leg.value > 0.95, "manual switch to the right leg: %.2f" % leg.value)
	leg.manual = 0.0
	_step_leg(leg, bike, 0.6)
	_check(leg.value == 0.0, "manual release")

	# Foot down at a standstill (visual only).
	leg.reset()
	bike.ride(DRY_ASPHALT, 0.0)
	_step_leg(leg, bike, 0.5)
	_check(absf(leg.dab) > 0.95 and leg.value == 0.0, "no foot down at a standstill (dab %.2f, leg_out %.2f)" % [leg.dab, leg.value])
	bike.ride(DRY_ASPHALT, 6.0)
	_step_leg(leg, bike, 0.6)
	_check(leg.dab == 0.0, "foot still down at 6 m/s")
	bike.free()


func _test_rig_contract_and_grips() -> void:
	_case = "rig: contract + grips"
	var bike := FakeBike.new()
	root.add_child(bike)
	bike.ride(DRY_ASPHALT, 10.0)
	var rig := RiderRig.new()
	rig.foot_down_when_stopped = false
	bike.add_child(rig)
	rig.set_physics_process(false)

	_check(rig.is_in_group(&"player_rider"), "rig is not in group 'player_rider'")
	_check(get_first_node_in_group(&"player_rider") == rig, "group lookup does not return the rig")
	_check(rig.get_bike() == bike, "rig did not bind to its parent bike")
	for method: String in ["get_trick_state", "request_trick", "release_trick", "set_manual_leg_out", "recover", "is_airborne"]:
		_check(rig.has_method(method), "rig has no method %s" % method)
	for sig_name: String in ["trick_started", "trick_completed", "bailed", "ragdoll_started", "ragdoll_settled"]:
		_check(rig.has_signal(sig_name), "rig has no signal %s" % sig_name)
	var state := rig.get_trick_state()
	for key: String in ["trick", "phase", "extension", "hold_time", "feet_on_pegs", "hands_on_bars", "leg_out"]:
		_check(state.has(key), "get_trick_state() lacks '%s'" % key)
	_check(state.phase is int and state.extension is float and state.feet_on_pegs is int and state.leg_out is float, "contract value types wrong")

	# Skeleton: the documented bones exist, in a real Skeleton3D.
	var skel := rig.get_skeleton()
	_check(skel != null and skel.get_bone_count() == RiderRig.B.COUNT, "placeholder skeleton bone count")
	for bone_name: StringName in RiderRig.BONE_NAMES:
		_check(skel.find_bone(bone_name) >= 0, "bone '%s' missing" % bone_name)
	var mesh := rig.get_mesh_instance()
	_check(mesh != null and mesh.mesh != null and mesh.skin != null, "placeholder mesh is not skinned")
	if mesh != null and mesh.mesh != null:
		_check(mesh.mesh.get_surface_count() == 1, "placeholder mesh should be a single surface")
	# Proportions: standing rest pose is ~1.78 m.
	var head_rest := skel.get_bone_global_rest(skel.find_bone(&"head")).origin
	_check(absf(head_rest.y + RiderRig.HEAD_LEN - 1.78) < 0.02, "rest pose height %.3f, expected 1.78" % (head_rest.y + RiderRig.HEAD_LEN))

	# Hands follow the bars through the steering range; feet stay on the pegs.
	var mounts := rig.get_mounts()
	var hand_l := skel.find_bone(&"hand_l")
	var hand_r := skel.find_bone(&"hand_r")
	var foot_l := skel.find_bone(&"foot_l")
	var foot_r := skel.find_bone(&"foot_r")
	var worst_hand := 0.0
	var worst_foot := 0.0
	var worst_chain := 0.0
	var grip_travel := 0.0
	var rest_grip := rig.get_grip_position(true)
	for step in 21:
		var steer := deg_to_rad(lerpf(-40.0, 40.0, step / 20.0))
		bike.steer = steer
		bike.telemetry["steer_angle"] = steer
		bike.telemetry["lean_angle"] = steer * 0.6
		for i in 30:
			rig._physics_process(DT)
		# Expected grip: rotate the rest grip about the steering axis.
		var rot := Basis(mounts.steer_axis, -steer)
		var want_r := mounts.steer_pivot + rot * (mounts.grip_right - mounts.steer_pivot)
		var want_l := mounts.steer_pivot + rot * (mounts.grip_left - mounts.steer_pivot)
		_check(rig.get_grip_position(true).distance_to(want_r) < 1e-4, "grip target does not rotate about the steer axis")
		grip_travel = maxf(grip_travel, want_r.distance_to(rest_grip))
		# Palm centre vs grip, through the real skeleton pose.
		var pose_r := skel.get_bone_global_pose(hand_r)
		var pose_l := skel.get_bone_global_pose(hand_l)
		var palm := 0.09 * 0.9
		worst_hand = maxf(worst_hand, (pose_r.origin + pose_r.basis * Vector3.DOWN * palm).distance_to(want_r))
		worst_hand = maxf(worst_hand, (pose_l.origin + pose_l.basis * Vector3.DOWN * palm).distance_to(want_l))
		# The skeleton's forward kinematics must agree with the solver's joints.
		worst_chain = maxf(worst_chain, pose_r.origin.distance_to(rig.get_bone_position(RiderRig.B.HAND_R)))
		worst_chain = maxf(worst_chain, skel.get_bone_global_pose(foot_l).origin.distance_to(rig.get_bone_position(RiderRig.B.FOOT_L)))
		worst_chain = maxf(worst_chain, skel.get_bone_global_pose(skel.find_bone(&"head")).origin.distance_to(rig.get_bone_position(RiderRig.B.HEAD)))
		var ankle := Vector3(0.0, 0.085, 0.07)
		worst_foot = maxf(worst_foot, skel.get_bone_global_pose(foot_l).origin.distance_to(mounts.peg_left + ankle))
		worst_foot = maxf(worst_foot, skel.get_bone_global_pose(foot_r).origin.distance_to(mounts.peg_right + ankle))
		_check(_pose_finite(skel), "non-finite bone pose at steer %.0f deg" % rad_to_deg(steer))
	_check(grip_travel > 0.15, "grips barely move with the bars (%.3f m)" % grip_travel)
	_check(worst_hand < 0.012, "hands are up to %.4f m off the grips" % worst_hand)
	_check(worst_foot < 0.003, "feet are up to %.4f m off the pegs" % worst_foot)
	_check(worst_chain < 0.002, "skeleton FK disagrees with the IK joints by %.4f m" % worst_chain)
	print("  grips swing %.3f m over +-40 deg; worst hand error %.4f m, foot %.4f m, FK %.5f m" % [grip_travel, worst_hand, worst_foot, worst_chain])

	# Body follows the rider's CoM shift and looks into the turn.
	bike.steer = 0.0
	bike.telemetry["steer_angle"] = 0.0
	bike.telemetry["lean_angle"] = 0.0
	for i in 120:
		rig._physics_process(DT)
	var pelvis_mid := rig.get_bone_position(RiderRig.B.PELVIS)
	bike.telemetry["rider_offset"] = Vector3(0.0, 0.0, 0.25)      # rider moves back
	for i in 120:
		rig._physics_process(DT)
	_check(rig.get_bone_position(RiderRig.B.PELVIS).z > pelvis_mid.z + 0.15, "pelvis did not move back with rider_offset")
	bike.telemetry["rider_offset"] = Vector3(0.12, 0.0, 0.0)
	for i in 120:
		rig._physics_process(DT)
	_check(rig.get_bone_position(RiderRig.B.PELVIS).x > pelvis_mid.x + 0.08, "pelvis did not move right with rider_offset")
	bike.telemetry["rider_offset"] = Vector3.ZERO
	bike.telemetry["lean_angle"] = deg_to_rad(35.0)
	for i in 120:
		rig._physics_process(DT)
	var head := skel.get_bone_global_pose(skel.find_bone(&"head")).basis
	_check((-head.z).x > 0.1, "head does not look into a right-hand turn (forward %s)" % (-head.z))
	# Head stays more level than the bike: its up vector, rotated by the bike's lean.
	var world_up := Basis(Vector3.BACK, -deg_to_rad(35.0)) * head.y
	_check(absf(world_up.x) < sin(deg_to_rad(20.0)), "head rolls %.0f deg with a 35 deg lean" % rad_to_deg(asin(clampf(world_up.x, -1.0, 1.0))))
	# Whoops: a vertical kick moves the pelvis on its spring, then it comes back.
	bike.telemetry["lean_angle"] = 0.0
	bike.telemetry["front_susp_velocity"] = 1.5
	bike.telemetry["rear_susp_velocity"] = 1.5
	for i in 240:
		rig._physics_process(DT)
	var settled_y := rig.get_bone_position(RiderRig.B.PELVIS).y
	var lowest := settled_y
	for i in 60:
		if i < 12:      # the bike is kicked upward at 25 m/s^2 for 0.1 s
			bike.linear_velocity += Vector3.UP * 25.0 * DT
		rig._physics_process(DT)
		lowest = minf(lowest, rig.get_bone_position(RiderRig.B.PELVIS).y)
	_check(lowest < settled_y - 0.03, "pelvis did not sink on its legs after a 2.5 m/s kick (%.3f m)" % (settled_y - lowest))
	print("  whoop kick (25 m/s^2 for 0.1 s): pelvis sinks %.3f m on its legs" % (settled_y - lowest))
	for i in 360:
		rig._physics_process(DT)
	_check(absf(rig.get_bone_position(RiderRig.B.PELVIS).y - settled_y) < 0.01, "pelvis spring did not settle")
	bike.free()


func _test_rig_trick_and_landing() -> void:
	_case = "rig: tricks"
	var bike := FakeBike.new()
	root.add_child(bike)
	bike.ride(HARDPACK, 12.0)
	var rig := RiderRig.new()
	rig.ragdoll_enabled = false     # the ragdoll has its own case
	rig.foot_down_when_stopped = false
	bike.add_child(rig)
	rig.set_physics_process(false)
	var sig := SignalLog.new()
	_connect_rig(rig, sig)
	var skel := rig.get_skeleton()
	var mounts := rig.get_mounts()
	var foot_r := skel.find_bone(&"foot_r")
	var foot_l := skel.find_bone(&"foot_l")
	var hand_r := skel.find_bone(&"hand_r")

	# On the ground nothing starts and nothing is written.
	_check(rig.request_trick(&"superman"), "request_trick rejected superman")
	_check(not rig.request_trick(&"backflip"), "request_trick accepted an unknown id")
	rig.request_trick(&"superman")
	_tick(rig, 0.3)
	_check(rig.get_trick_state().phase == 0 and bike.feet_off == 0.0, "trick started on the ground")
	_check(not rig.is_airborne(), "is_airborne() true on the ground")

	# Take off: starts, extends, the bike is told.
	bike.fly(0.3)
	_tick(rig, 0.1)
	_check(rig.is_airborne(), "is_airborne() false in the air")
	_check(sig.started == [&"superman"], "trick_started: %s" % [sig.started])
	_check(bike.feet_off > 0.0 and bike.feet_off < 1.0, "feet_off %.2f while extending" % bike.feet_off)
	_tick(rig, 0.6)
	var state := rig.get_trick_state()
	_check(state.trick == &"superman" and state.phase == 2 and state.feet_on_pegs == 0 and state.hands_on_bars == 2, "superman held state: %s" % state)
	_check(is_equal_approx(bike.feet_off, 1.0) and bike.hands_off == 0.0, "bike told feet_off %.2f hands_off %.2f" % [bike.feet_off, bike.hands_off])
	# Pose: both feet well behind the pegs, hands still on the grips.
	var fr := skel.get_bone_global_pose(foot_r).origin
	var fl := skel.get_bone_global_pose(foot_l).origin
	_check(fr.z > mounts.peg_right.z + 0.5 and fl.z > mounts.peg_left.z + 0.5, "superman feet are not behind the bike (%s)" % fr)
	_check(fr.y > mounts.seat.y, "superman feet below the seat (%.2f)" % fr.y)
	var palm := skel.get_bone_global_pose(hand_r)
	_check((palm.origin + palm.basis * Vector3.DOWN * 0.081).distance_to(rig.get_grip_position(true)) < 0.012, "superman: right hand left the grip")
	_check(_pose_finite(skel), "non-finite pose in superman")

	# Land with it held: bail, feet_off stays written.
	bike.land()
	_tick(rig, DT)
	_check(sig.bails == [&"landed_mid_trick"], "landing mid-trick: bailed %s" % [sig.bails])
	_check(sig.completed.is_empty(), "bailed trick was also completed")

	# Clean one: seat grab (right hand to the tail), released in time.
	sig = SignalLog.new()
	_connect_rig(rig, sig)
	rig.release_trick()
	bike.ride(HARDPACK, 12.0)
	_tick(rig, 0.2)
	bike.fly(0.3)
	rig.request_trick(&"seat_grab")
	_tick(rig, 1.0)
	state = rig.get_trick_state()
	_check(state.trick == &"seat_grab" and state.hands_on_bars == 1 and state.feet_on_pegs == 0, "seat grab state: %s" % state)
	_check(is_equal_approx(bike.hands_off, 0.5) and is_equal_approx(bike.feet_off, 1.0), "seat grab: bike told hands_off %.2f feet_off %.2f" % [bike.hands_off, bike.feet_off])
	var grab := skel.get_bone_global_pose(hand_r).origin
	_check(grab.distance_to(mounts.tail_grab) < 0.12, "seat grab: right hand is %.2f m from the tail grab" % grab.distance_to(mounts.tail_grab))
	var left_palm := skel.get_bone_global_pose(skel.find_bone(&"hand_l"))
	_check((left_palm.origin + left_palm.basis * Vector3.DOWN * 0.081).distance_to(rig.get_grip_position(false)) < 0.012, "seat grab: left hand left the bar")
	rig.release_trick()
	_tick(rig, 0.7)
	_check(sig.completed.size() == 1 and sig.completed[0][0] == &"seat_grab", "seat grab did not complete: %s" % [sig.completed])
	if sig.completed.size() == 1:
		_check(sig.completed[0][1] > 0.4 and sig.completed[0][1] < 0.6, "seat grab hold time %.2f" % sig.completed[0][1])
	_check(bike.feet_off == 0.0 and bike.hands_off == 0.0, "limbs back but bike still told feet_off %.2f" % bike.feet_off)
	bike.land()
	_tick(rig, 0.2)
	_check(sig.bails.is_empty(), "clean landing bailed")
	_check(skel.get_bone_global_pose(foot_r).origin.distance_to(mounts.peg_right + Vector3(0.0, 0.085, 0.07)) < 0.003, "right foot not back on the peg")

	# Every trick reaches a finite pose that differs from riding; mirrored too.
	for id: StringName in TrickLibrary.IDS:
		for mirror: bool in [false, true]:
			bike.ride(HARDPACK, 12.0)
			_tick(rig, 0.3)
			var ride_foot_r := skel.get_bone_global_pose(foot_r).origin
			var ride_foot_l := skel.get_bone_global_pose(foot_l).origin
			bike.fly(0.5)
			rig.request_trick(id, mirror)
			_tick(rig, 0.8)
			_check(rig.get_trick_state().trick == id and rig.get_trick_state().phase == 2, "%s did not reach the held phase" % id)
			_check(_pose_finite(skel), "%s%s: non-finite pose" % [id, " (mirrored)" if mirror else ""])
			var moved := maxf(skel.get_bone_global_pose(foot_r).origin.distance_to(ride_foot_r),
					skel.get_bone_global_pose(foot_l).origin.distance_to(ride_foot_l))
			_check(moved > 0.25, "%s: feet moved only %.2f m" % [id, moved])
			if id == &"one_footer":
				var off_bone := foot_l if mirror else foot_r
				var on_bone := foot_r if mirror else foot_l
				var on_peg := (mounts.peg_right if mirror else mounts.peg_left) + Vector3(0.0, 0.085, 0.07)
				_check(skel.get_bone_global_pose(on_bone).origin.distance_to(on_peg) < 0.003, "one_footer: the other foot left its peg")
				var out_x := skel.get_bone_global_pose(off_bone).origin.x
				_check((out_x < -0.45) if mirror else (out_x > 0.45), "one_footer%s: foot x %.2f" % [" mirrored" if mirror else "", out_x])
			rig.release_trick()
			_tick(rig, 1.0)
			_check(rig.get_trick_state().phase == 0, "%s did not return" % id)
	bike.free()


func _test_rig_leg_out() -> void:
	_case = "rig: leg-out"
	var bike := FakeBike.new()
	root.add_child(bike)
	var rig := RiderRig.new()
	rig.foot_down_when_stopped = false
	rig.ragdoll_enabled = false
	bike.add_child(rig)
	rig.set_physics_process(false)
	var skel := rig.get_skeleton()
	var mounts := rig.get_mounts()
	var foot_r := skel.find_bone(&"foot_r")
	var foot_l := skel.find_bone(&"foot_l")
	var ankle := Vector3(0.0, 0.085, 0.07)

	# Right-hand dirt slide: bike leaned 35 deg right on gravel, drifting.
	var lean := deg_to_rad(35.0)
	bike.ride(GRAVEL, 10.0)
	bike.global_transform = Transform3D(Basis(Vector3.BACK, -lean), Vector3(0.0, 0.62 * cos(lean), 0.0))
	bike.telemetry["lean_angle"] = lean
	bike.telemetry["drift_angle"] = deg_to_rad(10.0)
	bike.telemetry["steer_angle"] = deg_to_rad(-5.0)
	bike.telemetry["rear_contact_point"] = Vector3(0.0, 0.0, 0.58)
	_tick(rig, 0.6)
	_check(bike.leg_out > 0.95, "right-hand dirt slide: bike.leg_out %.2f" % bike.leg_out)
	_check(rig.get_trick_state().leg_out > 0.95 and rig.get_trick_state().feet_on_pegs == 2, "state: %s" % rig.get_trick_state())
	_check(bike.feet_off == 0.0, "leg-out must not count as feet_off (%.2f)" % bike.feet_off)
	var fr := skel.get_bone_global_pose(foot_r).origin
	var fl := skel.get_bone_global_pose(foot_l).origin
	_check(fr.z < mounts.peg_right.z - 0.25 and fr.x > mounts.peg_right.x + 0.1, "inside foot is not forward and out: %s" % fr)
	_check(fl.distance_to(mounts.peg_left + ankle) < 0.003, "outside foot left its peg")
	# Skimming: the ankle is a little above the ground plane (world y = 0).
	var ankle_world := (bike.global_transform * fr).y
	_check(ankle_world > 0.03 and ankle_world < 0.30, "inside ankle is %.3f m above the ground" % ankle_world)
	_check(_pose_finite(skel), "non-finite pose with the leg out")
	print("  leg-out: inside ankle %.3f m above the ground, foot %.2f m ahead of the peg" % [ankle_world, mounts.peg_right.z - fr.z])

	# Dry asphalt, upright: both feet on the pegs, nothing written.
	bike.ride(DRY_ASPHALT, 14.0)
	bike.global_transform = Transform3D(Basis.IDENTITY, Vector3(0.0, 0.62, 0.0))
	_tick(rig, 0.8)
	_check(bike.leg_out == 0.0, "upright on dry asphalt: bike.leg_out %.2f" % bike.leg_out)
	_check(skel.get_bone_global_pose(foot_r).origin.distance_to(mounts.peg_right + ankle) < 0.003, "right foot not back on the peg")

	# Manual, left.
	rig.set_manual_leg_out(-1.0)
	_tick(rig, 0.6)
	_check(bike.leg_out < -0.95 and rig.get_leg_out() < -0.95, "manual left leg-out: %.2f" % bike.leg_out)
	_check(skel.get_bone_global_pose(foot_l).origin.x < mounts.peg_left.x - 0.1, "manual left: foot did not move out")
	rig.set_manual_leg_out(0.0)
	_tick(rig, 0.6)
	_check(bike.leg_out == 0.0, "manual release")
	bike.free()


func _test_rig_bare_bike() -> void:
	_case = "rig: bike without rider properties"
	var bike := BareBike.new()
	root.add_child(bike)
	var rig := RiderRig.new()
	bike.add_child(rig)
	rig.set_physics_process(false)
	var sig := SignalLog.new()
	_connect_rig(rig, sig)
	rig.request_trick(&"no_footer")
	_tick(rig, 0.6)
	_check(rig.get_trick_state().phase == 2, "trick did not run on a bare bike")
	_check(not (&"feet_off" in bike), "test setup: bare bike has feet_off")
	_check(_pose_finite(rig.get_skeleton()), "non-finite pose on a bare bike")
	bike.telemetry["airborne"] = false
	_tick(rig, DT)
	_check(sig.bails == [&"landed_mid_trick"] and rig.is_ragdolled(), "bail on a bare bike")
	rig.recover()
	_check(not rig.is_ragdolled(), "recover on a bare bike")
	bike.free()


func _test_input() -> void:
	_case = "trick input"
	if not ClassDB.class_exists(&"EBikeBody3D"):
		print("  SKIPPED: native extension not loaded")
		return
	for action: String in ["stunt_modifier", "trick_one_footer", "trick_no_footer", "trick_can_can", "trick_nac_nac",
			"trick_superman", "trick_seat_grab", "trick_heel_clicker", "leg_out_left", "leg_out_right"]:
		_check(InputMap.has_action(action), "InputMap has no action '%s'" % action)
		if InputMap.has_action(action):
			var pad := false
			var key := false
			for ev in InputMap.action_get_events(action):
				pad = pad or ev is InputEventJoypadButton or ev is InputEventJoypadMotion
				key = key or ev is InputEventKey
			_check(pad and key, "action '%s' needs a controller and a keyboard binding" % action)
	if not InputMap.has_action(&"trick_superman"):
		return

	var bike: Node = ClassDB.instantiate(&"EBikeBody3D")
	var rider := FakeRider.new()
	root.add_child(rider)
	var input := RiderInput.new()
	root.add_child(input)
	input.set_physics_process(false)
	input.set("_bike", bike)

	# Without the modifier nothing is requested and the right stick is body weight.
	Input.action_press(&"body_fore", 1.0)
	Input.action_press(&"trick_superman", 1.0)
	input._physics_process(DT)
	_check(rider.requests.is_empty(), "trick requested without the modifier")
	_check(bike.body_fore > 0.5, "right stick did not drive body weight (%.2f)" % bike.body_fore)
	Input.action_release(&"trick_superman")
	input._physics_process(DT)

	# Modifier held: body weight is cut, a press requests the trick.
	Input.action_press(&"stunt_modifier")
	input._physics_process(DT)
	_check(input.stunt_modifier, "stunt_modifier not sampled")
	_check(bike.body_fore == 0.0, "right stick still drives body weight with the modifier (%.2f)" % bike.body_fore)
	_check(rider.requests.is_empty(), "a held stick started a trick when the modifier went down")
	Input.action_press(&"trick_superman", 1.0)
	input._physics_process(DT)
	_check(rider.requests == [[&"superman", false]], "modifier + stick up: %s" % [rider.requests])
	_check(input.get_requested_trick() == &"superman", "get_requested_trick() %s" % input.get_requested_trick())
	input._physics_process(DT)
	_check(rider.requests.size() == 1, "held trick was requested again")
	Input.action_release(&"trick_superman")
	input._physics_process(DT)
	_check(rider.releases == 1 and input.get_requested_trick() == &"", "release_trick not called on release")

	# Face buttons; crouch is cut while the modifier is held.
	var buttons := { &"trick_one_footer": &"one_footer", &"trick_no_footer": &"no_footer",
			&"trick_can_can": &"can_can", &"trick_nac_nac": &"nac_nac", &"trick_seat_grab": &"seat_grab" }
	for action: StringName in buttons:
		rider.requests.clear()
		Input.action_press(action, 1.0)
		Input.action_press(&"crouch", 1.0)
		input._physics_process(DT)
		_check(rider.requests.size() == 1 and rider.requests[0][0] == buttons[action], "%s -> %s" % [action, rider.requests])
		_check(bike.crouch == 0.0, "crouch reached the bike with the modifier held")
		Input.action_release(action)
		Input.action_release(&"crouch")
		input._physics_process(DT)
	# Steering left picks the mirrored variant.
	rider.requests.clear()
	Input.action_press(&"steer_left", 1.0)
	for i in 60:
		input._physics_process(DT)
	Input.action_press(&"trick_one_footer", 1.0)
	input._physics_process(DT)
	_check(rider.requests == [[&"one_footer", true]], "steer left + one_footer: %s" % [rider.requests])
	Input.action_release(&"trick_one_footer")
	Input.action_release(&"steer_left")
	input._physics_process(DT)

	# Stick sideways: heel clicker in the air, leg-out on the ground.
	rider.requests.clear()
	rider.airborne = true
	Input.action_press(&"trick_heel_clicker", 1.0)
	Input.action_press(&"leg_out_right", 1.0)
	input._physics_process(DT)
	_check(rider.requests == [[&"heel_clicker", false]] and rider.leg == 0.0, "air: stick right -> %s, leg %.0f" % [rider.requests, rider.leg])
	Input.action_release(&"trick_heel_clicker")
	Input.action_release(&"leg_out_right")
	input._physics_process(DT)
	rider.requests.clear()
	rider.airborne = false
	Input.action_press(&"trick_heel_clicker", 1.0)
	Input.action_press(&"leg_out_right", 1.0)
	input._physics_process(DT)
	_check(rider.requests.is_empty() and rider.leg == 1.0, "ground: stick right -> %s, leg %.0f" % [rider.requests, rider.leg])
	Input.action_release(&"leg_out_right")
	Input.action_press(&"leg_out_left", 1.0)
	input._physics_process(DT)
	_check(rider.leg == -1.0, "ground: stick left -> leg %.0f" % rider.leg)
	Input.action_release(&"trick_heel_clicker")
	Input.action_release(&"leg_out_left")
	input._physics_process(DT)
	_check(rider.leg == 0.0, "leg-out not released")

	# Letting go of the modifier releases a held trick.
	var releases := rider.releases
	Input.action_press(&"trick_can_can", 1.0)
	input._physics_process(DT)
	Input.action_release(&"stunt_modifier")
	input._physics_process(DT)
	_check(rider.releases == releases + 1, "releasing the modifier did not release the trick")
	Input.action_release(&"trick_can_can")
	Input.action_release(&"body_fore")
	input._physics_process(DT)

	# No rider in the scene: the input must simply carry on.
	rider.free()
	Input.action_press(&"stunt_modifier")
	Input.action_press(&"trick_superman", 1.0)
	for i in 40:
		input._physics_process(DT)
	Input.action_release(&"trick_superman")
	Input.action_release(&"stunt_modifier")
	input._physics_process(DT)
	_check(true, "")
	input.free()
	bike.free()


func _test_ragdoll() -> void:
	_case = "ragdoll"
	# A floor on the world layer.
	var floor_body := StaticBody3D.new()
	var floor_shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(200.0, 1.0, 200.0)
	floor_shape.shape = box
	floor_body.add_child(floor_shape)
	floor_body.position = Vector3(0.0, -0.5, 0.0)
	floor_body.collision_layer = 1
	root.add_child(floor_body)

	var bike := FakeBike.new()
	root.add_child(bike)
	bike.global_transform = Transform3D(Basis.IDENTITY, Vector3(0.0, 0.62, 0.0))
	bike.ride(DRY_ASPHALT, 9.0)
	bike.linear_velocity = Vector3(1.0, 0.5, -9.0)
	var rig := RiderRig.new()
	rig.bail_pop_velocity = Vector3.ZERO
	bike.add_child(rig)
	var sig := SignalLog.new()
	_connect_rig(rig, sig)
	for i in 5:
		await physics_frame
	var nodes_before := _count_nodes(rig)

	# The bike reports a crash.
	bike.telemetry["crashed"] = true
	bike.crashed.emit(1)
	_check(rig.is_ragdolled(), "crashed signal did not start the ragdoll")
	_check(sig.bails == [&"crash"] and sig.ragdoll_started == 1, "bail signals: %s, ragdoll_started %d" % [sig.bails, sig.ragdoll_started])
	var ragdoll := rig.get_ragdoll()
	if ragdoll == null:
		return
	_check(ragdoll.get_body_count() == 11 and ragdoll.get_body_count() <= 11, "ragdoll has %d bodies" % ragdoll.get_body_count())
	_check(ragdoll.joints.size() == 10, "ragdoll has %d joints" % ragdoll.joints.size())
	_check(absf(ragdoll.get_total_mass() - 78.0) < 0.01, "ragdoll mass %.2f kg, expected 78" % ragdoll.get_total_mass())
	var mean_v := Vector3.ZERO
	var worst_dv := 0.0
	for body in ragdoll.bodies:
		mean_v += body.linear_velocity / 11.0
		worst_dv = maxf(worst_dv, body.linear_velocity.distance_to(bike.linear_velocity))
		_check(body.collision_layer == 4 and body.collision_mask == 1, "%s is on layer %d mask %d" % [body.name, body.collision_layer, body.collision_mask])
		_check(body.collision_layer & 2 == 0 and body.collision_mask & 2 == 0, "%s can touch the bike layer" % body.name)
	_check(mean_v.distance_to(bike.linear_velocity) < 0.2, "ragdoll mean velocity %s, bike %s" % [mean_v, bike.linear_velocity])
	_check(worst_dv < 1.0, "a body starts %.2f m/s off the bike's velocity" % worst_dv)
	# Starts where the rider was: pelvis body near the seat.
	var pelvis_start := ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position
	_check(pelvis_start.distance_to(bike.global_transform * rig.get_mounts().seat) < 0.5, "ragdoll pelvis spawned at %s" % pelvis_start)
	var state := rig.get_trick_state()
	_check(state.feet_on_pegs == 0 and state.hands_on_bars == 0, "ragdolled rider still reports limbs on the bike")
	_check(not rig.request_trick(&"superman"), "trick accepted while ragdolled")
	_check(is_equal_approx(bike.feet_off, 1.0) and is_equal_approx(bike.hands_off, 1.0), "bike not told the rider is off")
	_check(rig.get_skeleton().top_level, "skeleton should be world-space while ragdolled")

	# Let it tumble for up to 6 s.
	var max_speed := 0.0
	var min_y := INF
	var finite := true
	var worst_joint := 0.0
	var ticks := 0
	var settle_tick := -1
	while ticks < 720:
		await physics_frame
		ticks += 1
		max_speed = maxf(max_speed, ragdoll.get_max_speed())
		for body in ragdoll.bodies:
			finite = finite and body.global_position.is_finite() and body.linear_velocity.is_finite()
			min_y = minf(min_y, body.global_position.y)
		# Joints hold: chest stays attached to the pelvis.
		var gap := ragdoll.bodies[RiderRagdoll.Seg.CHEST].global_position.distance_to(ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position)
		worst_joint = maxf(worst_joint, gap)
		if settle_tick < 0 and ragdoll.is_settled():
			settle_tick = ticks
		if ragdoll.is_frozen():
			break
	_check(finite, "ragdoll produced non-finite state")
	_check(max_speed < 25.0, "ragdoll exploded: %.1f m/s" % max_speed)
	_check(min_y > 0.0, "a body centre went below the floor (y %.3f)" % min_y)
	_check(worst_joint < 0.6, "pelvis-chest joint stretched to %.2f m" % worst_joint)
	_check(settle_tick > 0 and sig.ragdoll_settled == 1, "ragdoll did not settle in %d ticks (signal %d)" % [ticks, sig.ragdoll_settled])
	_check(ragdoll.is_frozen(), "ragdoll bodies were not put to rest after settling")
	_check(_pose_finite(rig.get_skeleton()), "non-finite skeleton pose from the ragdoll")
	var travelled := ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position.distance_to(pelvis_start)
	_check(travelled > 1.0, "ragdoll only travelled %.2f m at 9 m/s" % travelled)
	print("  ragdoll: 11 bodies, %.1f kg, max %.1f m/s, lowest centre %.3f m, settled after %.2f s, slid %.1f m" % [
		ragdoll.get_total_mass(), max_speed, min_y, settle_tick * DT, travelled])

	# Bike reset: crashed goes false -> automatic recover, nothing leaks.
	bike.telemetry["crashed"] = false
	await physics_frame
	await physics_frame
	await process_frame
	_check(not rig.is_ragdolled() and rig.get_ragdoll() == null, "rider did not recover when the bike stopped reporting crashed")
	_check(not rig.get_skeleton().top_level, "skeleton still world-space after recover")
	_check(_count_nodes(rig) == nodes_before, "recover leaked nodes: %d before, %d after" % [nodes_before, _count_nodes(rig)])
	_check(not is_instance_valid(ragdoll) or ragdoll.is_queued_for_deletion(), "ragdoll node still alive")
	var st := rig.get_trick_state()
	_check(st.feet_on_pegs == 2 and st.hands_on_bars == 2, "recovered rider not on the bike")
	_check(bike.feet_off == 0.0 and bike.hands_off == 0.0, "bike still told the rider is off after recover (%.1f)" % bike.feet_off)

	# Explicit bail() + recover(), twice, and a bail from a held trick.
	for round in 2:
		rig.bail(&"crash")
		_check(rig.is_ragdolled(), "bail() did not start a ragdoll")
		for i in 30:
			await physics_frame
		rig.recover()
		await process_frame
		_check(_count_nodes(rig) == nodes_before, "bail/recover round %d leaked nodes" % round)
	sig = SignalLog.new()
	_connect_rig(rig, sig)
	bike.fly(0.5)
	rig.request_trick(&"no_footer")
	for i in 60:
		await physics_frame
	bike.land()
	await physics_frame
	await physics_frame
	_check(sig.bails == [&"landed_mid_trick"] and rig.is_ragdolled(), "landing mid-trick did not ragdoll (%s)" % [sig.bails])
	# No bike crash was reported: the rider is re-seated after the ragdoll settles.
	var waited := 0
	while rig.is_ragdolled() and waited < 1200:
		await physics_frame
		waited += 1
	_check(not rig.is_ragdolled(), "rider not re-seated %d ticks after a trick bail" % waited)
	await process_frame
	_check(_count_nodes(rig) == nodes_before, "trick bail leaked nodes")

	# Trick bail that the bike then registers as a crash of its own: one bail,
	# and recover() while telemetry still says `crashed` must not re-bail.
	sig = SignalLog.new()
	_connect_rig(rig, sig)
	bike.fly(0.5)
	rig.request_trick(&"superman")
	for i in 80:
		await physics_frame
	bike.land()
	await physics_frame
	await physics_frame
	bike.telemetry["crashed"] = true
	bike.crashed.emit(6)
	for i in 10:
		await physics_frame
	_check(sig.bails == [&"landed_mid_trick"] and sig.ragdoll_started == 1, "trick bail + bike crash gave bails %s, %d ragdolls" % [sig.bails, sig.ragdoll_started])
	rig.recover()
	for i in 5:
		await physics_frame            # telemetry still stale: crashed
	_check(not rig.is_ragdolled() and sig.bails.size() == 1, "recover() with a stale crashed flag bailed again (%s)" % [sig.bails])
	bike.telemetry["crashed"] = false
	for i in 3:
		await physics_frame
	bike.telemetry["crashed"] = true   # a new crash is a new bail
	for i in 3:
		await physics_frame
	_check(rig.is_ragdolled() and sig.bails == [&"landed_mid_trick", &"crash"], "a second crash did not bail (%s)" % [sig.bails])
	bike.telemetry["crashed"] = false
	for i in 3:
		await physics_frame
	await process_frame
	_check(not rig.is_ragdolled() and _count_nodes(rig) == nodes_before, "second crash did not recover cleanly")
	bike.queue_free()
	floor_body.queue_free()
	await process_frame


func _test_performance() -> void:
	_case = "performance"
	var bike := FakeBike.new()
	root.add_child(bike)
	bike.ride(HARDPACK, 12.0)
	bike.telemetry["lean_angle"] = 0.3
	var rig := RiderRig.new()
	bike.add_child(rig)
	rig.set_physics_process(false)
	for i in 200:
		rig._physics_process(DT)
	var start := Time.get_ticks_usec()
	const N := 3000
	for i in N:
		rig._physics_process(DT)
	var per_tick := float(Time.get_ticks_usec() - start) / N
	bike.fly(0.5)
	rig.request_trick(&"seat_grab")
	start = Time.get_ticks_usec()
	for i in N:
		rig._physics_process(DT)
	var per_tick_trick := float(Time.get_ticks_usec() - start) / N
	print("  rig tick: %.1f us riding, %.1f us in a trick (120 Hz -> %.2f %% of a 60 FPS frame)" % [
		per_tick, per_tick_trick, per_tick * 2.0 / 16667.0 * 100.0])
	_check(per_tick < 400.0, "rig tick costs %.0f us" % per_tick)
	bike.queue_free()


# ---------------------------------------------------------------- helpers --

func _connect_controller(tc: TrickController, sig: SignalLog) -> void:
	tc.trick_started.connect(sig.on_started)
	tc.trick_completed.connect(sig.on_completed)
	tc.bailed.connect(sig.on_bailed)
	tc.sketchy_landing.connect(sig.on_sketchy)


func _connect_rig(rig: RiderRig, sig: SignalLog) -> void:
	for connection in rig.trick_started.get_connections() + rig.trick_completed.get_connections() \
			+ rig.bailed.get_connections() + rig.sketchy_landing.get_connections() \
			+ rig.ragdoll_started.get_connections() + rig.ragdoll_settled.get_connections():
		(connection.signal as Signal).disconnect(connection.callable)
	rig.trick_started.connect(sig.on_started)
	rig.trick_completed.connect(sig.on_completed)
	rig.bailed.connect(sig.on_bailed)
	rig.sketchy_landing.connect(sig.on_sketchy)
	rig.ragdoll_started.connect(sig.on_ragdoll_started)
	rig.ragdoll_settled.connect(sig.on_ragdoll_settled)


func _step(tc: TrickController, seconds: float, airborne: bool, air_time: float) -> void:
	for i in roundi(seconds / DT):
		tc.update(DT, airborne, air_time)


## Runs until `phase`; returns the seconds it took.
func _run_until_phase(tc: TrickController, phase: int, limit: float) -> float:
	var t := 0.0
	while tc.phase != phase and t < limit:
		tc.update(DT, true, 1.0)
		t += DT
	return t


func _step_leg(leg: LegOutController, bike: FakeBike, seconds: float) -> void:
	for i in roundi(seconds / DT):
		leg.update(DT, bike.telemetry, false)


func _tick(rig: RiderRig, seconds: float) -> void:
	for i in maxi(roundi(seconds / DT), 1):
		rig._physics_process(DT)


func _pose_finite(skel: Skeleton3D) -> bool:
	for i in skel.get_bone_count():
		var pose := skel.get_bone_global_pose(i)
		if not (pose.origin.is_finite() and pose.basis.x.is_finite() and pose.basis.y.is_finite() and pose.basis.z.is_finite()):
			return false
	return true


func _count_nodes(node: Node) -> int:
	var n := 1
	for child in node.get_children():
		if not child.is_queued_for_deletion():
			n += _count_nodes(child)
	return n


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if not ok:
		_failures += 1
		print("FAIL [%s] %s" % [_case, what])

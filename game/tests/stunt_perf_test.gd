extends SceneTree
## Cost of the stunt system per physics tick: StuntScorer._physics_process
## (detector + scoring engine + combo bookkeeping) driven with synthetic
## telemetry, so the bike's own get_telemetry() is not in the number.
##
##   godot --headless --path game -s res://tests/stunt_perf_test.gd
##
## Prints microseconds per tick for several states. Exit code 1 when the
## average exceeds BUDGET_USEC.

const TEST_SAVE := "user://test_stunt_perf.json"
const BUDGET_USEC := 15.0
const DT := 1.0 / 120.0
const TICKS := 60_000


class PerfBike:
	extends Node3D
	var linear_velocity := Vector3(0.0, 0.0, -12.0)
	var throttle := 0.5
	var rear_brake := 0.0
	var front_brake := 0.0
	var telemetry := {
		"speed": 12.0, "forward_speed": 12.0, "lean_angle": 0.0, "pitch_angle": 0.0,
		"yaw_rate": 0.0, "drift_angle": 0.0, "accel_long": 0.0, "airborne": false,
		"air_time": 0.0, "landing_impact": 0.0, "tail_contact": false,
		"tail_scrape_speed": 0.0, "crashed": false, "crash_reason": 0,
		"front_grounded": true, "rear_grounded": true, "front_bottomed": false,
		"rear_bottomed": false, "front_slip_ratio": 0.0, "rear_slip_ratio": 0.0,
		"rear_surface": 0, "front_surface": 0,
		"front_contact_normal": Vector3.UP, "rear_contact_normal": Vector3.UP,
	}
	var grind_state := {"grinding": false}

	func _init() -> void:
		add_to_group(&"player_bike")

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_grind_state() -> Dictionary:
		return grind_state


class PerfRider:
	extends Node
	var state := {"trick": &"", "phase": 0, "extension": 0.0, "hold_time": 0.0,
		"feet_on_pegs": 2, "hands_on_bars": 2, "leg_out": 0.0}

	func _init() -> void:
		add_to_group(&"player_rider")

	func get_trick_state() -> Dictionary:
		return state


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	var save := root.get_node(^"SaveGame")
	save.use_path(TEST_SAVE)
	RiderProgression.reset_instance()
	var bike := PerfBike.new()
	root.add_child(bike)
	root.add_child(PerfRider.new())
	var scorer := StuntScorer.new()
	scorer.autosave_on_bank = false
	root.add_child(scorer)
	scorer.set_physics_process(false)
	var hud := StuntHud.new()
	root.add_child(hud)
	hud.set_scorer(scorer)
	hud.set_process(false)
	var t := bike.telemetry
	var results: Array = []

	# 1. Plain riding: nothing going on (the common case).
	results.append(["riding, no stunt", _run(scorer, bike, TICKS, Callable())])
	# 2. A wheelie held the whole time, combo open.
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(50.0)
	results.append(["wheelie held", _run(scorer, bike, TICKS, Callable())])
	t.front_grounded = true
	t.pitch_angle = 0.0
	# 3. 12 o'clock scrape + rear brake.
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(80.0)
	t.tail_contact = true
	t.tail_scrape_speed = 12.0
	bike.rear_brake = 0.2
	results.append(["12 o'clock scrape", _run(scorer, bike, TICKS, Callable())])
	t.front_grounded = true
	t.pitch_angle = 0.0
	t.tail_contact = false
	bike.rear_brake = 0.0
	# 4. Grinding.
	bike.grind_state = {"grinding": true, "rail_id": &"r", "spot_id": &"s", "material": &"stainless", "kind": &"flat",
		"stance": &"fifty_fifty", "distance_m": 1.0, "speed": 8.0, "roll_error_deg": 2.0, "segments_crossed": 0,
		"transferred": false, "time": 1.0}
	t.front_grounded = false
	t.rear_grounded = false
	results.append(["grinding", _run(scorer, bike, TICKS, Callable())])
	bike.grind_state = {"grinding": false}
	t.front_grounded = true
	t.rear_grounded = true
	# 5. A busy session: jump with a rotating bike every 2.5 s (take-off,
	#    flight, landing verdict, scoring, banks).
	var phase := [0]
	var busy := func() -> void:
		phase[0] = (phase[0] + 1) % 300
		var air: bool = phase[0] < 140
		t.front_grounded = not air
		t.rear_grounded = not air
		t.airborne = air
		t.air_time = phase[0] * DT if air else 0.0
		t.landing_impact = 4.0 if phase[0] == 140 else 0.0
		bike.transform.basis = Basis(Vector3.UP, TAU * phase[0] / 140.0) if air else Basis.IDENTITY
		bike.linear_velocity.y = (0.58 - phase[0] * DT) * 9.81 if air else 0.0
	results.append(["jump + 360 every 2.5 s", _run(scorer, bike, TICKS, busy)])
	# The HUD's own per-frame cost (60 Hz, not part of the physics tick).
	var h0 := Time.get_ticks_usec()
	for i in 6000:
		hud._process(1.0 / 60.0)
	var hud_usec := float(Time.get_ticks_usec() - h0) / 6000.0

	var worst := 0.0
	print("---- stunt system cost per physics tick (%d ticks each) ----" % TICKS)
	for r: Array in results:
		print("  %-26s %6.2f us" % r)
		worst = maxf(worst, r[1])
	print("  %-26s %6.2f us per frame" % ["StuntHud._process", hud_usec])
	print("STUNT PERF: %s (worst %.2f us / tick, budget %.0f us)" % ["PASS" if worst <= BUDGET_USEC else "FAIL", worst, BUDGET_USEC])
	RiderProgression.reset_instance()
	save.use_path(TEST_SAVE, true)
	quit(0 if worst <= BUDGET_USEC else 1)


func _run(scorer: StuntScorer, bike: PerfBike, ticks: int, each: Callable) -> float:
	# Warm up, then time only the scorer's tick.
	for i in 600:
		bike.position += bike.linear_velocity * DT
		scorer._physics_process(DT)
	var total := 0
	for i in ticks:
		if each.is_valid():
			each.call()
		bike.position += bike.linear_velocity * DT
		var t0 := Time.get_ticks_usec()
		scorer._physics_process(DT)
		total += Time.get_ticks_usec() - t0
	return float(total) / ticks

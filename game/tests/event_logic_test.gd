extends SceneTree
## Headless test of the event framework's rules, no physics:
##   course      gates from a route and from a venue layout, the crossing test
##   run         countdown, gates in order, splits and deltas, time limit,
##               stunt session, grind challenge (both metrics), delivery
##               penalties, early finish, abandon
##   records     bests per handling mode in the SaveGame section "events",
##               medal payouts through Wallet / RiderProgression, repeats,
##               save round trip
##   catalog     the shipped events: at least 4 on Tokyo and 6 on Oran Park,
##               every type on both maps, medal targets in order and backed by
##               a measured reference, menu rows
##
##   godot --headless --path game -s res://tests/event_logic_test.gd
##
## Exit code 0 = pass. Uses a scratch save (user://test_events.json).

const SAVE_PATH := "user://test_events.json"
const DT := 1.0 / 120.0

var _failures := 0
var _checks := 0
var _save: Node
var _wallet: Node


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_save = root.get_node_or_null(^"/root/SaveGame")
	_wallet = root.get_node_or_null(^"/root/Wallet")
	if _save == null or _wallet == null:
		print("EVENT LOGIC TEST: FAIL - SaveGame / Wallet autoloads missing")
		quit(1)
		return
	for c: String in ["course_route", "course_layout", "run_time_trial", "run_time_limit", "run_stunt_session",
			"run_grind", "run_delivery", "run_abandon", "records_pay", "records_modes", "records_save",
			"def_validate", "catalog_shipped", "catalog_menu"]:
		var before := _failures
		_save.use_path(SAVE_PATH)     # FIRST: nothing below may touch the real save
		RiderProgression.reset_instance()
		call("_case_" + c)
		print("%s  %s" % ["PASS" if _failures == before else "FAIL", c])
	RiderProgression.reset_instance()
	_save.save_file()
	for path: String in [SAVE_PATH, SAVE_PATH + ".tmp", SAVE_PATH + ".bak"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	print("EVENT LOGIC TEST: %s (%d checks, %d failures)" % ["PASS" if _failures == 0 else "FAIL", _checks, _failures])
	quit(0 if _failures == 0 else 1)


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if not ok:
		_failures += 1
		print("    FAIL: ", what)


func _near(a: float, b: float, eps: float = 1e-3) -> bool:
	return absf(a - b) <= eps


# ----------------------------------------------------------------- fixtures ---

func _trial() -> EventDef:
	var d := EventDef.new()
	d.id = &"t_trial"
	d.title = "Test sprint"
	d.map_id = &"test"
	d.type = EventDef.Type.TIME_TRIAL
	d.route = PackedVector3Array([Vector3(0, 0, 0), Vector3(0, 0, -100), Vector3(100, 0, -100)])
	d.checkpoint_spacing = 50.0
	d.gate_width = 12.0
	d.medals = PackedFloat32Array([20.5, 25.0, 30.0])
	d.medals_by_tier = {3: PackedFloat32Array([15.0, 18.0, 22.0])}
	d.cash = PackedInt32Array([600, 250, 100])
	d.xp = PackedInt32Array([900, 400, 150])
	d.discipline = &"street_balance"
	return d


func _session() -> EventDef:
	var d := EventDef.new()
	d.id = &"t_session"
	d.title = "Test session"
	d.map_id = &"test"
	d.type = EventDef.Type.STUNT_SESSION
	d.duration_s = 10.0
	d.medals = PackedFloat32Array([3000.0, 2000.0, 1000.0])
	return d


func _grind(metric: StringName) -> EventDef:
	var d := EventDef.new()
	d.id = &"t_grind"
	d.title = "Test grind"
	d.map_id = &"test"
	d.type = EventDef.Type.GRIND
	d.spot_id = &"spot_a"
	d.grind_metric = metric
	d.duration_s = 20.0
	d.medals = PackedFloat32Array([25.0, 15.0, 8.0]) if metric == EventDef.GRIND_DISTANCE else PackedFloat32Array([900.0, 500.0, 200.0])
	return d


func _delivery() -> EventDef:
	var d := EventDef.new()
	d.id = &"t_delivery"
	d.title = "Test delivery"
	d.map_id = &"test"
	d.type = EventDef.Type.DELIVERY
	d.route = PackedVector3Array([Vector3(0, 0, 0), Vector3(0, 0, -200)])
	d.finish_radius = 6.0
	d.heat_penalty_per_star_s = 0.5
	d.crash_penalty_s = 5.0
	d.medals = PackedFloat32Array([25.0, 32.0, 45.0])
	return d


## Rides a straight line a -> b at `speed`, ticking the run. Returns seconds.
func _ride(run: EventRun, a: Vector3, b: Vector3, speed: float) -> float:
	var dist := a.distance_to(b)
	var dir := (b - a) / dist
	var pos := a
	var done := 0.0
	var t := 0.0
	while done < dist and run.is_active():
		var step := minf(speed * DT, dist - done)
		var nxt := pos + dir * step
		run.tick(DT, pos, nxt)
		pos = nxt
		done += step
		t += DT
	return t


func _count_down(run: EventRun, at: Vector3) -> Array:
	var seen: Array = []
	var on_tick := func(n: int) -> void: seen.append(n)
	run.countdown_tick.connect(on_tick)
	var guard := 0
	while run.state == EventRun.State.COUNTDOWN and guard < 2000:
		run.tick(DT, at, at)
		guard += 1
	run.countdown_tick.disconnect(on_tick)
	return seen


# ------------------------------------------------------------------- course ---

func _case_course_route() -> void:
	var d := _trial()
	var c := EventCourse.from_route(d.route, 50.0, 12.0)
	_check(c.size() == 4, "200 m route at 50 m spacing: gates at 50, 100, 150, 200 (got %d)" % c.size())
	_check(_near(c.length, 200.0), "course length %.1f" % c.length)
	_check(c.gate_pos[0].is_equal_approx(Vector3(0, 0, -50)), "first gate %s" % c.gate_pos[0])
	_check(c.gate_fwd[0].is_equal_approx(Vector3(0, 0, -1)), "first gate faces -z: %s" % c.gate_fwd[0])
	_check(c.gate_pos[3].is_equal_approx(Vector3(100, 0, -100)) and c.gate_fwd[3].is_equal_approx(Vector3(1, 0, 0)), "finish at the end facing +x")
	# crossing: forward, inside the width
	var f := c.crossing(0, Vector3(1, 0.6, -49), Vector3(1, 0.6, -51))
	_check(_near(f, 0.5), "crossing fraction %.3f" % f)
	_check(c.crossing(0, Vector3(1, 0.6, -51), Vector3(1, 0.6, -49)) < 0.0, "backwards is not a crossing")
	_check(c.crossing(0, Vector3(7, 0.6, -49), Vector3(7, 0.6, -51)) < 0.0, "outside the gate width")
	_check(c.crossing(0, Vector3(1, 30.0, -49), Vector3(1, 30.0, -51)) < 0.0, "far above the gate (a bridge over it)")
	_check(c.crossing(0, Vector3(1, 0.6, -40), Vector3(1, 0.6, -45)) < 0.0, "not reached yet")
	# spacing 0: only the finish
	_check(EventCourse.from_route(d.route, 0.0, 12.0).size() == 1, "no spacing = finish only")
	# laps on a closed route
	var loop := PackedVector3Array([Vector3(0, 0, 0), Vector3(0, 0, -60), Vector3(60, 0, -60), Vector3(60, 0, 0), Vector3(0, 0, 0)])
	var lc := EventCourse.from_route(loop, 60.0, 12.0, 3)
	_check(lc.size() == 12 and lc.laps == 3 and _near(lc.length, 720.0), "3 laps of a 240 m loop: %d gates, %.0f m" % [lc.size(), lc.length])
	_check(lc.gate_lap[3] == 1 and lc.gate_lap[4] == 2 and lc.gate_lap[11] == 3, "gate laps")
	_check(EventCourse.from_route(PackedVector3Array([Vector3.ZERO]), 50.0, 12.0).is_empty(), "one point is no course")


func _case_course_layout() -> void:
	var layout := VenueInfo.Layout.new()
	layout.length = 300.0
	for k in 3:
		var g := VenueInfo.Gate.new()
		g.s = 100.0 * k
		g.width = 8.0
		# a triangle-ish loop: gates along -z, then +x, then back
		g.transform = Transform3D(Basis.looking_at([Vector3(0, 0, -1), Vector3(1, 0, 0), Vector3(-1, 0, 1).normalized()][k], Vector3.UP),
				[Vector3(0, 0, -5), Vector3(50, 0, -100), Vector3(60, 0, -40)][k])
		layout.gates.append(g)
	var c := EventCourse.from_layout(layout, 2)
	_check(c.size() == 6, "2 laps x 3 gates = 6 (the first pass over the line is not a gate): %d" % c.size())
	_check(c.gate_pos[0].is_equal_approx(Vector3(50, 0, -100)), "first gate is sector gate 2")
	_check(c.gate_pos[2].is_equal_approx(Vector3(0, 0, -5)) and c.gate_pos[5].is_equal_approx(Vector3(0, 0, -5)), "every lap ends on the start line")
	_check(_near(c.gate_s[2], 300.0) and _near(c.gate_s[5], 600.0) and _near(c.length, 600.0), "stations %s" % [c.gate_s])
	_check(c.gate_fwd[0].is_equal_approx(Vector3(1, 0, 0)), "gate direction = -Z of the gate transform")
	_check(EventCourse.from_layout(null).is_empty(), "no layout, no course")


# ---------------------------------------------------------------------- run ---

func _case_run_time_trial() -> void:
	var d := _trial()
	var course := EventCourse.from_route(d.route, d.checkpoint_spacing, d.gate_width)
	var run := EventRun.new()
	var cps: Array = []
	var results: Array = []
	run.checkpoint.connect(func(i: int, n: int, t: float, delta: float) -> void: cps.append([i, n, t, delta]))
	run.finished.connect(func(r: Dictionary) -> void: results.append(r))
	run.begin(d, course, 2)
	_check(run.state == EventRun.State.COUNTDOWN and _near(run.countdown_left, 3.0), "starts in the countdown")
	var seen := _count_down(run, Vector3.ZERO)
	_check(seen == [3, 2, 1, 0], "countdown 3 2 1 GO: %s" % [seen])
	_check(run.state == EventRun.State.RUNNING and run.clock == 0.0, "clock starts at GO")
	# 10 m/s: 100 m down -z, then 100 m along +x  -> 20 s
	_ride(run, Vector3(0, 0.6, 0), Vector3(0, 0.6, -100.5), 10.0)
	_check(cps.size() == 2 and run.next_gate == 2, "two gates after 100 m: %d" % cps.size())
	_check(_near(cps[0][2], 5.0, 0.01) and _near(cps[1][2], 10.0, 0.01), "splits 5 s / 10 s: %.3f %.3f" % [cps[0][2], cps[1][2]])
	_check(is_nan(cps[0][3]), "no delta without a best run")
	_ride(run, Vector3(0, 0.6, -100.5), Vector3(0, 0.6, -100), 10.0)
	_ride(run, Vector3(0, 0.6, -100), Vector3(101, 0.6, -100), 10.0)
	_check(run.state == EventRun.State.FINISHED and results.size() == 1, "finished at the last gate")
	var r: Dictionary = results[0]
	_check(_near(r.value, 20.1, 0.02) and _near(r.time, r.value), "20.1 s (sub-tick, 1 m of overshoot and back): %.4f" % r.value)
	_check(r.medal == EventDef.Medal.GOLD, "20.0 s against 20.5 / 25 / 30 is gold: %d" % r.medal)
	_check((r.splits as PackedFloat32Array).size() == 4, "four splits")
	# second run, slower, with the first as the best: deltas are positive
	var run2 := EventRun.new()
	var deltas: Array = []
	run2.checkpoint.connect(func(_i: int, _n: int, _t: float, delta: float) -> void: deltas.append(delta))
	run2.begin(d, course, 2, r.splits)
	_count_down(run2, Vector3.ZERO)
	_ride(run2, Vector3(0, 0.6, 0), Vector3(0, 0.6, -100.5), 8.0)
	_check(deltas.size() == 2 and _near(deltas[0], 1.25, 0.02) and _near(deltas[1], 2.5, 0.02), "split deltas +1.25 / +2.50: %s" % [deltas])
	# a gate crossed out of order does not count
	var run3 := EventRun.new()
	run3.begin(d, course, 2)
	_count_down(run3, Vector3.ZERO)
	_ride(run3, Vector3(50, 0.6, -100), Vector3(101, 0.6, -100), 10.0)
	_check(run3.next_gate == 0 and run3.is_running(), "the finish before the first gate is ignored")
	# tier targets: 20 s on tier 3 (15 / 18 / 22) is bronze
	_check(d.medal_for(20.0, 3) == EventDef.Medal.BRONZE and d.medal_for(20.0, 2) == EventDef.Medal.GOLD, "per-tier targets")
	_check(d.medal_for(31.0, 2) == EventDef.Medal.NONE, "slower than bronze: no medal")


func _case_run_time_limit() -> void:
	var d := _trial()
	d.countdown_s = 0.0
	var run := EventRun.new()
	var why: Array = []
	run.failed.connect(func(reason: StringName) -> void: why.append(reason))
	run.begin(d, EventCourse.from_route(d.route, d.checkpoint_spacing, d.gate_width), 2)
	_check(run.is_running(), "no countdown: running at once")
	_check(_near(d.time_limit(2), 90.0), "time limit = 3 x bronze: %.1f" % d.time_limit(2))
	_check(_near(run.time_left(), 90.0, 0.01), "time left")
	for i in int(90.5 / DT):
		run.tick(DT, Vector3.ZERO, Vector3.ZERO)
	_check(run.state == EventRun.State.FAILED and why == [&"time_limit"], "out of time: %s" % [why])
	d.time_limit_s = 12.0
	_check(_near(d.time_limit(2), 12.0), "explicit time limit")


func _case_run_stunt_session() -> void:
	var d := _session()
	d.countdown_s = 1.0
	var run := EventRun.new()
	var results: Array = []
	run.finished.connect(func(r: Dictionary) -> void: results.append(r))
	run.begin(d, null, 2)
	run.add_score(500.0)
	_check(run.score == 0.0, "nothing counts during the countdown")
	_count_down(run, Vector3.ZERO)
	run.add_score(1200.0)
	run.add_score(900.0)
	_check(run.score == 2100.0 and run.combos == 2, "two banked combos")
	for i in int(5.0 / DT):
		run.tick(DT, Vector3.ZERO, Vector3.ZERO)
	_check(_near(run.time_left(), 5.0, 0.02), "5 s left: %.2f" % run.time_left())
	for i in int(5.2 / DT):
		run.tick(DT, Vector3.ZERO, Vector3.ZERO)
	_check(run.state == EventRun.State.FINISHED and results.size() == 1, "the session ends at the bell")
	_check(_near(results[0].value, 2100.0) and results[0].medal == EventDef.Medal.SILVER, "2100 XP is silver: %s" % [results[0].medal])
	run.add_score(5000.0)
	_check(run.score == 2100.0, "nothing counts after the bell")
	# area: leaving for more than the grace ends it with the score
	d.area_radius = 30.0
	var run2 := EventRun.new()
	run2.begin(d, null, 2, PackedFloat32Array(), Vector3.ZERO)
	_count_down(run2, Vector3.ZERO)
	run2.add_score(1500.0)
	for i in int(3.0 / DT):
		run2.tick(DT, Vector3(50, 0, 0), Vector3(50, 0, 0))
	_check(run2.is_running(), "3 s outside the area is within the grace")
	for i in int(2.2 / DT):
		run2.tick(DT, Vector3(50, 0, 0), Vector3(50, 0, 0))
	_check(run2.state == EventRun.State.FINISHED and _near(run2.result.value, 1500.0), "5 s outside ends the session with the score")
	# early finish
	var run3 := EventRun.new()
	d.area_radius = 0.0
	run3.begin(d, null, 2)
	_count_down(run3, Vector3.ZERO)
	run3.add_score(3100.0)
	run3.finish_now()
	_check(run3.state == EventRun.State.FINISHED and run3.result.medal == EventDef.Medal.GOLD, "finish_now keeps the score")


func _case_run_grind() -> void:
	var d := _grind(EventDef.GRIND_DISTANCE)
	d.countdown_s = 0.0
	var run := EventRun.new()
	run.begin(d, null, 2)
	run.note_grind(&"spot_b", 40.0)
	_check(run.score == 0.0, "another spot does not count")
	run.note_grind(&"spot_a", 9.5)
	run.note_grind(&"spot_a", 17.25)
	run.note_grind(&"spot_a", 12.0)
	run.note_grind_combo(&"spot_a", 5000.0)
	_check(_near(run.score, 17.25) and run.grinds == 3, "the longest single grind counts: %.2f" % run.score)
	run.finish_now()
	_check(run.result.medal == EventDef.Medal.SILVER, "17.25 m against 25 / 15 / 8 is silver")
	_check(d.format_value(17.25) == "17.2 m" or d.format_value(17.25) == "17.3 m", "metres: %s" % d.format_value(17.25))
	var c := _grind(EventDef.GRIND_COMBO)
	c.countdown_s = 0.0
	var run2 := EventRun.new()
	run2.begin(c, null, 2)
	run2.note_grind(&"spot_a", 30.0)
	_check(run2.score == 0.0, "combo metric ignores the distance")
	run2.note_grind_combo(&"spot_a", 640.0)
	run2.note_grind_combo(&"spot_a", 410.0)
	run2.note_grind_combo(&"spot_b", 9000.0)
	_check(_near(run2.score, 640.0), "best combo XP on the spot: %.0f" % run2.score)
	for i in int(20.5 / DT):
		run2.tick(DT, Vector3.ZERO, Vector3.ZERO)
	_check(run2.state == EventRun.State.FINISHED and run2.result.medal == EventDef.Medal.SILVER, "ends at the bell with silver")
	_check(c.format_value(640.0) == "640 XP", "XP text")


func _case_run_delivery() -> void:
	var d := _delivery()
	d.countdown_s = 0.0
	var run := EventRun.new()
	run.begin(d, null, 2)
	_check(run.finish_pos.is_equal_approx(Vector3(0, 0, -200)), "the drop-off is the end of the route")
	# 10 m/s for 100 m, 4 s of it at 2 stars, one crash
	var pos := Vector3(0, 0.6, 0)
	for i in int(10.0 / DT):
		var nxt := pos + Vector3(0, 0, -10.0 * DT)
		run.tick(DT, pos, nxt)
		if i < int(4.0 / DT):
			run.note_heat(2, DT)
		pos = nxt
	run.note_heat(0, 1.0)
	run.note_crash()
	_check(_near(run.heat_s, 4.0, 0.02) and run.peak_heat == 2, "heat time %.2f peak %d" % [run.heat_s, run.peak_heat])
	_check(_near(run.penalty_s, 0.5 * 2.0 * 4.0 + 5.0, 0.03), "penalty = 4 s x 2 stars x 0.5 + 5 s crash: %.2f" % run.penalty_s)
	_check(run.is_running(), "still under way at 100 m")
	_ride(run, pos, Vector3(0, 0.6, -200), 10.0)
	_check(run.state == EventRun.State.FINISHED, "arrived")
	# the ring is 6 m: arrival at 194 m -> 19.4 s + 9 s
	_check(_near(run.result.time, 19.4, 0.05) and _near(run.result.value, 28.4, 0.08), "time %.2f + penalties = %.2f" % [run.result.time, run.result.value])
	_check(run.result.medal == EventDef.Medal.SILVER, "28.4 s against 25 / 32 / 45: silver, a clean 19.4 s would have been gold")
	_check(d.medal_for(19.4) == EventDef.Medal.GOLD, "clean run is gold")


func _case_run_abandon() -> void:
	var d := _trial()
	var run := EventRun.new()
	var why: Array = []
	var results: Array = []
	run.failed.connect(func(reason: StringName) -> void: why.append(reason))
	run.finished.connect(func(r: Dictionary) -> void: results.append(r))
	run.begin(d, EventCourse.from_route(d.route, d.checkpoint_spacing, d.gate_width), 2)
	run.fail(&"abandoned")
	_check(run.state == EventRun.State.FAILED and why == [&"abandoned"], "abandon during the countdown")
	run.fail(&"again")
	run.tick(DT, Vector3.ZERO, Vector3(0, 0, -300))
	_check(why.size() == 1 and results.is_empty() and run.result.is_empty(), "a failed run stays failed and has no result")
	run.begin(d, EventCourse.from_route(d.route, d.checkpoint_spacing, d.gate_width), 2)
	_check(run.state == EventRun.State.COUNTDOWN and run.next_gate == 0, "the same object can run again")


# ------------------------------------------------------------------ records ---

func _result(d: EventDef, value: float, tier: int = 2) -> Dictionary:
	return {"id": String(d.id), "type": d.type, "value": value, "time": value, "tier": tier,
		"medal": d.medal_for(value, tier), "splits": PackedFloat32Array([value * 0.5, value])}


func _case_records_pay() -> void:
	var d := _trial()
	var prog := RiderProgression.instance()
	var cash0: int = _wallet.cash
	var xp0 := prog.xp_total
	_check(EventRecords.record(d.id, 0).is_empty() and EventRecords.best(d.id, 0) == 0.0, "no record yet")
	EventRecords.note_start(d.id, 0)
	# bronze first
	var r := EventRecords.commit(d, _result(d, 28.0), 0)
	_check(r.new_best and r.new_medal and r.cash == 100 and r.xp == 150, "first bronze pays 100 / 150: %d / %d" % [r.cash, r.xp])
	_check(_wallet.cash == cash0 + 100 and prog.xp_total == xp0 + 150, "paid into the wallet and the rider's XP")
	_check(int(prog.mastery_xp.get(&"street_balance", 0)) >= 150, "XP counts for the event's discipline")
	# gold next: the difference to bronze
	r = EventRecords.commit(d, _result(d, 19.0), 0)
	_check(r.new_best and r.new_medal and r.cash == 500 and r.xp == 750 and _near(r.best_before, 28.0), "gold after bronze pays the difference: %d / %d" % [r.cash, r.xp])
	# a slower gold: repeat share, no new best
	r = EventRecords.commit(d, _result(d, 19.5), 0)
	_check(not r.new_best and not r.new_medal and r.cash == 60 and r.xp == 90, "repeat gold pays 10 %%: %d / %d" % [r.cash, r.xp])
	# a silver after gold: repeat share of silver
	r = EventRecords.commit(d, _result(d, 23.0), 0)
	_check(r.cash == 25 and r.xp == 40, "repeat silver pays 10 %% of silver: %d / %d" % [r.cash, r.xp])
	# no medal: nothing
	r = EventRecords.commit(d, _result(d, 40.0), 0)
	_check(r.cash == 0 and r.xp == 0 and r.medal == 0, "no medal, no pay")
	_check(_wallet.cash == cash0 + 100 + 500 + 60 + 25, "wallet total: %d" % (_wallet.cash - cash0))
	var rec := EventRecords.record(d.id, 0)
	_check(_near(rec.best, 19.0) and rec.medal == 3 and rec.runs == 1 and rec.finishes == 5, "record %s" % [rec])
	_check(EventRecords.best_splits(d.id, 0) == PackedFloat32Array([9.5, 19.0]), "splits of the best run are kept")
	# a tier 3 run is judged against tier 3 targets and kept per tier
	r = EventRecords.commit(d, _result(d, 17.0, 3), 0)
	_check(r.medal == EventDef.Medal.SILVER and r.new_best, "17 s on tier 3 is silver but a new overall best")
	rec = EventRecords.record(d.id, 0)
	_check(_near(rec.tiers.t2.best, 19.0) and rec.tiers.t2.medal == 3 and _near(rec.tiers.t3.best, 17.0) and rec.tiers.t3.medal == 2, "per-tier bests: %s" % [rec.tiers])
	# score event: higher is better
	var s := _session()
	r = EventRecords.commit(s, {"value": 1500.0, "medal": s.medal_for(1500.0), "tier": 2}, 0)
	_check(r.new_best and r.medal == 1, "first session score")
	r = EventRecords.commit(s, {"value": 900.0, "medal": s.medal_for(900.0), "tier": 2}, 0)
	_check(not r.new_best and _near(EventRecords.best(s.id, 0), 1500.0), "a lower score is no best")
	# pay = false files without paying
	var cash1: int = _wallet.cash
	r = EventRecords.commit(s, {"value": 3500.0, "medal": s.medal_for(3500.0), "tier": 2}, 0, false)
	_check(r.new_best and r.cash > 0 and _wallet.cash == cash1, "pay = false: filed, not paid")


func _case_records_modes() -> void:
	var d := _trial()
	_check(EventRecords.key(d.id, HandlingMode.REALISTIC) == "t_trial" and EventRecords.key(d.id, HandlingMode.ARCADE) == "t_trial/arcade", "record keys")
	EventRecords.commit(d, _result(d, 24.0), HandlingMode.REALISTIC, false)
	EventRecords.commit(d, _result(d, 19.0), HandlingMode.ARCADE, false)
	_check(_near(EventRecords.best(d.id, HandlingMode.REALISTIC), 24.0) and _near(EventRecords.best(d.id, HandlingMode.ARCADE), 19.0), "one best per handling mode")
	_check(EventRecords.medal(d.id, HandlingMode.REALISTIC) == 2 and EventRecords.medal(d.id, HandlingMode.ARCADE) == 3, "one medal per handling mode")
	# the current mode comes from the save when no scene is running
	_save.get_section(HandlingMode.SAVE_SECTION)[HandlingMode.SAVE_KEY] = "arcade"
	_check(EventRecords.current_mode() == HandlingMode.ARCADE and _near(EventRecords.best(d.id), 19.0), "current mode from the save")
	_save.get_section(HandlingMode.SAVE_SECTION)[HandlingMode.SAVE_KEY] = "realistic"
	_check(EventRecords.current_mode() == HandlingMode.REALISTIC, "back to realistic")


func _case_records_save() -> void:
	var d := _trial()
	EventRecords.note_start(d.id, 0)
	EventRecords.commit(d, _result(d, 21.5), 0, false)
	_check(FileAccess.file_exists(SAVE_PATH), "commit writes the save")
	_save.use_path(SAVE_PATH, false)        # read it back from disk
	var rec := EventRecords.record(d.id, 0)
	_check(_near(float(rec.get("best", 0.0)), 21.5) and int(rec.get("medal", 0)) == 2 and int(rec.get("runs", 0)) == 1, "record survives a reload: %s" % [rec])
	_check(EventRecords.best_splits(d.id, 0).size() == 2, "splits survive a reload (JSON array)")
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(SAVE_PATH))
	_check(parsed is Dictionary and (parsed as Dictionary).has(EventRecords.SECTION), "section 'events' in the slot file")
	# a new best after the reload still compares as a number
	var r := EventRecords.commit(d, _result(d, 20.0), 0, false)
	_check(r.new_best and _near(r.best_before, 21.5), "improves on the reloaded best")


# ------------------------------------------------------------------- catalog ---

func _case_def_validate() -> void:
	var d := _trial()
	_check(d.validate() == "", "a good def: '%s'" % d.validate())
	# a tier without its own row: the nearest weaker tier's, then `medals`
	d.medals_by_tier = {2: PackedFloat32Array([20.0, 25.0, 30.0]), 3: PackedFloat32Array([15.0, 18.0, 22.0])}
	_check(d.medal_targets(4)[0] == 15.0 and d.medal_targets(3)[0] == 15.0 and d.medal_targets(2)[0] == 20.0, "tier 4 without a row is judged on tier 3's")
	_check(d.medal_targets(1) == d.medals and d.medal_targets(0) == d.medals, "tier 1 without a weaker row and tier 0 use `medals`")
	d = _trial()
	d.medals = PackedFloat32Array([30.0, 25.0, 20.0])
	_check(d.validate() != "", "timed targets must ascend")
	d = _session()
	d.medals = PackedFloat32Array([1000.0, 2000.0, 3000.0])
	_check(d.validate() != "", "score targets must descend")
	d = _trial()
	d.route = PackedVector3Array()
	_check(d.validate() != "", "a time trial needs a course")
	d.venue_id = &"pump_track"
	_check(d.validate() == "", "a venue is a course")
	d = _grind(EventDef.GRIND_DISTANCE)
	d.spot_id = &""
	_check(d.validate() != "", "a grind challenge needs a spot")
	d = _trial()
	d.id = &""
	_check(d.validate() != "", "id is required")
	_check(EventDef.format_time(83.456) == "1:23.46", "time text %s" % EventDef.format_time(83.456))
	_check(_trial().format_value(0.0) == "--", "no value")


func _case_catalog_shipped() -> void:
	EventCatalog.reload()
	_check(EventCatalog.problems.is_empty(), "every shipped event loads and validates: %s" % [EventCatalog.problems])
	var tokyo := EventCatalog.for_map(&"tokyo")
	var oran := EventCatalog.for_map(&"oran_park")
	_check(tokyo.size() >= 4, "at least 4 events on Tokyo: %d" % tokyo.size())
	_check(oran.size() >= 6, "at least 6 events on Oran Park: %d" % oran.size())
	for map: Array in [[&"tokyo", tokyo], [&"oran_park", oran]]:
		var types := {}
		for d: EventDef in map[1]:
			types[d.type] = true
		_check(types.size() == 4, "%s has every event type: %s" % [map[0], types.keys()])
	var ids := {}
	for d in EventCatalog.all():
		_check(not ids.has(d.id), "duplicate id %s" % d.id)
		ids[d.id] = true
		_check(d.validate() == "", "%s: %s" % [d.id, d.validate()])
		_check(String(d.id).begins_with(String(d.map_id)) or String(d.id).begins_with("oran_"), "%s: id starts with its map" % d.id)
		_check(not d.reference.is_empty(), "%s: medal targets are backed by a measured reference" % d.id)
		_check(d.description.length() > 10, "%s has a description" % d.id)
		if d.is_timed():
			_check(not d.medals_by_tier.is_empty(), "%s: timed events have per-tier targets" % d.id)
			for tier in [1, 2, 3, 4]:
				var t := d.medal_targets(tier)
				_check(t.size() == 3 and t[0] < t[1] and t[1] < t[2], "%s tier %d targets %s" % [d.id, tier, t])
			_check(d.time_limit(2) > d.medal_targets(2)[2], "%s: the time limit is beyond bronze" % d.id)
		if d.type == EventDef.Type.TIME_TRIAL and d.venue_id == &"":
			var c := EventCourse.from_route(d.route, d.checkpoint_spacing, d.gate_width, d.laps)
			_check(c.size() >= 2, "%s: at least one checkpoint and a finish (%d gates)" % [d.id, c.size()])
			_check(d.start_position.distance_to(d.route[0]) < 12.0, "%s: starts at the head of its route" % d.id)
		if d.type == EventDef.Type.DELIVERY:
			_check(d.route.size() >= 2 and d.start_position.distance_to(d.route[d.route.size() - 1]) > 150.0, "%s: the drop-off is somewhere else" % d.id)
		if d.venue_id != &"":
			_check(Venues.create(d.venue_id) != null, "%s: venue %s exists" % [d.id, d.venue_id])
		if d.type == EventDef.Type.GRIND:
			_check(NetMessages.spot_id_ok(String(d.spot_id)), "%s: spot id %s" % [d.id, d.spot_id])
	_check(EventCatalog.get_def(&"no_such_event") == null and not EventCatalog.has_event(&"no_such_event"), "unknown id")
	_check(EventCatalog.map_ids().has(&"tokyo") and EventCatalog.map_ids().has(&"oran_park"), "map ids %s" % [EventCatalog.map_ids()])


func _case_catalog_menu() -> void:
	EventCatalog.reload()
	var rows := EventCatalog.menu_rows(&"oran_park", HandlingMode.REALISTIC)
	_check(rows.size() == EventCatalog.for_map(&"oran_park").size(), "one row per event")
	var prev := -1000000
	for row in rows:
		_check(int(row.order) >= prev, "rows in menu order")
		prev = int(row.order)
		for key: String in ["id", "title", "description", "map_id", "type", "type_title", "min_level", "locked", "best", "best_text",
				"medal", "medal_name", "runs", "finishes", "targets", "target_texts", "cash", "xp", "lower_is_better", "marker"]:
			_check(row.has(key), "row has %s" % key)
		_check(row.best == 0.0 and row.best_text == "--" and row.medal == 0, "fresh save: no bests")
		_check((row.target_texts as PackedStringArray).size() == 3, "three target texts")
	var first := EventCatalog.get_def(rows[0].id)
	var gold := first.medal_targets(2)[0]
	EventRecords.commit(first, {"value": gold, "medal": first.medal_for(gold, 2), "tier": 2}, HandlingMode.REALISTIC, false)
	rows = EventCatalog.menu_rows(&"oran_park", HandlingMode.REALISTIC)
	_check(rows[0].medal == 3 and rows[0].medal_name == "GOLD" and rows[0].best_text == first.format_value(gold), "the row shows the new best: %s %s" % [rows[0].best_text, rows[0].medal_name])
	_check(EventCatalog.menu_rows(&"oran_park", HandlingMode.ARCADE)[0].medal == 0, "the Arcade board is separate")
	var sum := EventCatalog.summary(&"oran_park", HandlingMode.REALISTIC)
	_check(sum.events == rows.size() and sum.gold == 1 and sum.finished == 1, "summary %s" % [sum])
	_check(EventCatalog.record(first.id, HandlingMode.REALISTIC).get("best", 0.0) == gold, "record() copy")
	# level lock
	var locked := 0
	for row in EventCatalog.menu_rows(&"", HandlingMode.REALISTIC, 0, 1):
		if row.locked:
			locked += 1
			_check(int(row.min_level) > 1, "locked rows need a higher level")
	for row in EventCatalog.menu_rows(&"", HandlingMode.REALISTIC, 0, 99):
		_check(not row.locked, "nothing is locked at level 99")
	# run-time registration
	var extra := _trial()
	extra.id = &"test_extra"
	_check(EventCatalog.register(extra) and EventCatalog.get_def(&"test_extra") == extra, "register() adds an event")
	extra.medals = PackedFloat32Array()
	extra.medals_by_tier = {}
	_check(not EventCatalog.register(extra), "register() refuses a broken event")
	EventCatalog.reload()
	_check(not EventCatalog.has_event(&"test_extra"), "reload() forgets run-time events")

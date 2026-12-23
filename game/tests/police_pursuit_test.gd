extends SceneTree
## Police agents on the procedural grid city: dispatch ladder, pursuit
## driving, laneway "stuck" behaviour, box-in bust, roadblocks, trail bikes,
## helicopter, shared pursuits, ambient patrols, no-teleport / no-overlap
## statistics and determinism.
##   godot --headless --path game -s res://tests/police_pursuit_test.gd

const K := PoliceUnit.Kind
const S := HeatSystem.Status
const O := PoliceUnit.Order
const R := PoliceUnit.Role

var t := NetTestUtil.new()
var sims: Array[PoliceSim] = []
var worst_step := 0.0
var worst_approach := 1e9
var worst_any := 1e9
var car_off_lane := 0


# Test aid: an observer that always sees every rider (keeps a pursuit alive
# where the scenario is about something else). Not part of any group.
class Spotter:
	extends PoliceHelicopter

	func sense(_r: HeatSystem.PlayerRec, _hs: HeatSystem) -> bool:
		return true

	func _tick(_dt: float, _world: NpcWorld) -> void:
		pass


func _spotter(s: PoliceSim) -> PoliceUnit:
	var sp := Spotter.new()
	sp.configure(K.HELI, s.director)
	sp.pos = Vector3(0, 500, 0)
	sp.gy = 500.0
	sp.on_duty = true
	sp.mode = PoliceHelicopter.Mode.TRACK
	s.director.units.append(sp)
	return sp


func _sim(p_seed: int = 1, blocks: int = 6, ambient: int = 0) -> PoliceSim:
	var s := PoliceSim.new(p_seed, blocks, ambient)
	if OS.get_cmdline_user_args().has("trace"):
		s.trace_below = 2.3
	sims.append(s)
	return s


# The laneway dodger loop of the 6-block city: east through the laneway of
# block (1,2), up street 2, east through the laneway of block (2,1), down the
# arterial, back west along street z = -120 and down street 1.
func _dodger_loop() -> PackedVector3Array:
	return PackedVector3Array([Vector3(-232, 0, -60), Vector3(-126, 0, -60), Vector3(-121.65, 0, -60),
			Vector3(-121.65, 0, -180), Vector3(-113, 0, -180), Vector3(-10, 0, -180), Vector3(1.65, 0, -180),
			Vector3(1.65, 0, -118.35), Vector3(-238.35, 0, -118.35), Vector3(-238.35, 0, -60)])


# Square loop on the arterial ring of a 12-block city (streets 3 and 9).
func _ring(s: PoliceSim) -> PackedVector3Array:
	var a := s.grid.line_x(3)
	var b := s.grid.line_x(9)
	var o := PoliceSim.LANE
	# clockwise seen from above with +z south: east along the north side...
	return PackedVector3Array([Vector3(a + o, 0, a - o), Vector3(b + o, 0, a - o), Vector3(b + o, 0, b + o), Vector3(a - o, 0, b + o)])


func _count(s: PoliceSim, kind: int, group_only: bool = true) -> int:
	var n := 0
	for u: PoliceUnit in s.director.units:
		if u.kind == kind and (u.group_id != 0 or not group_only):
			n += 1
	return n


# Every tick: cars must stay on car lanes (carrot lane) - they never enter a
# laneway, steps or a trail.
func _watch_cars(s: PoliceSim) -> void:
	for u: PoliceUnit in s.director.units:
		if (u.kind == K.PATROL or u.kind == K.HWP) and u.edge >= 0 and not s.graph.is_car_lane(u.edge):
			car_off_lane += 1


func _run(s: PoliceSim, seconds: float, until: Callable = Callable()) -> float:
	var t0 := s.time_s
	for i: int in int(seconds / PoliceSim.DT):
		s.step()
		_watch_cars(s)
		if until.is_valid() and until.call():
			break
	return s.time_s - t0


func _collect(s: PoliceSim) -> void:
	if OS.get_cmdline_user_args().has("v"):
		print("    [stats] step %.3f  approach %.2f (kind %d) police %.2f [%s]  t=%.0f  events=%s" % [s.max_step_ratio, s.min_approach, s.min_approach_kind, s.min_police_approach, s.min_police_info, s.time_s, s.events.slice(-6)])
	worst_step = maxf(worst_step, s.max_step_ratio)
	worst_approach = minf(worst_approach, s.min_police_approach)
	worst_any = minf(worst_any, s.min_approach)


func _initialize() -> void:
	var s: PoliceSim
	var r: PoliceSim.Rider

	t.begin("ambient patrols at heat 0: spawned out of sight, lawful, lights off")
	s = _sim(3, 6, 2)
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(3, -100.0, true), s.on_vertical(3, 100.0, true)]), 0.0, false)
	var spawn_ok := true
	var max_over := -99.0
	var over_ticks := 0
	var unit_ticks := 0
	var moved := 0.0
	var first_seen: Dictionary = {}
	for i: int in int(40.0 / PoliceSim.DT):
		s.step()
		for u: PoliceUnit in s.director.units:
			if not first_seen.has(u):
				first_seen[u] = u.pos
				var d := u.dist_to(r.pos)
				if d < s.tuning.ambient_min_dist_m * 0.9 or d > s.tuning.ambient_max_dist_m + 1.0:
					spawn_ok = false
				if s.ctx.line_of_sight(r.pos + Vector3.UP, u.pos + Vector3.UP) and d < 150.0:
					spawn_ok = false
			# the carrot lane is 5 m ahead of the body: a slower street shows up
			# there first and the car then brakes into it
			var over := u.v - s.graph.edge_speed_limit(u.edge)
			max_over = maxf(max_over, over)
			unit_ticks += 1
			if over > 0.3:
				over_ticks += 1
			if u.flags & (NetProtocol.NF_SIREN | NetProtocol.NF_LIGHTS):
				spawn_ok = false
	for u: PoliceUnit in s.director.units:
		moved += u.pos.distance_to(first_seen[u])
	t.eq(_count(s, K.PATROL, false), 2, "two patrol cars")
	t.check(spawn_ok, "spawn ring / sight / flags")
	t.check(max_over <= 6.0 and over_ticks < unit_ticks * 0.03, "at or under the lane limit (max +%.1f m/s, %d of %d ticks braking into a slower street)" % [max_over, over_ticks, unit_ticks])
	t.check(moved > 100.0, "they cruise (%.0f m)" % moved)
	t.eq(s.heat.get_heat(1), 0, "a parked rider is not wanted")
	t.note("2 cars, %.0f m driven in 40 s, %d of %d ticks above the limit while braking into a slower street" % [moved, over_ticks, unit_ticks])
	_collect(s)

	t.begin("ambient patrols hold the stop line on red")
	s = _sim(5, 6, 0)
	s.add_rider(1, PackedVector3Array([Vector3(300, 0, 300), Vector3(300, 0, 310)]), 0.0, false)
	var pu := s.unit_at(K.PATROL, s.on_vertical(3, -100.0, true), Vector3(0, 0, 1))
	var ran_red := 0
	var waited := 0.0
	for i: int in int(120.0 / PoliceSim.DT):
		var e0 := pu.edge
		s.step()
		if pu.v < 0.2:
			waited += PoliceSim.DT
		# body crossed from an approach lane into a connector: check the light then
		if pu.edge != e0 and (s.graph.edge_flags(e0) & RoadGraph.EF_SIGNAL) != 0:
			var c := s.graph.edge_signal(e0)
			if c >= 0 and s.ctx.signal_state(c, e0) == WorldContext.SIG_RED and pu.v > 1.0:
				var stop_line := s.graph.sample(e0, s.graph.edge_length(e0))
				if pu.pos.distance_to(stop_line) < 1.0:
					ran_red += 1
	t.eq(ran_red, 0, "red lights run")
	t.check(waited > 3.0, "waited at a signal (%.1f s)" % waited)
	_collect(s)

	t.begin("escalation ladder: units by heat (types and counts)")
	s = _sim(7, 12, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.heli_fuel_s = 1e9
	s.tuning.box_max_target_speed = 0.0     # no box-in: a long running pursuit
	r = s.add_rider(1, _ring(s), 9.0, true)
	r.can_swerve = true
	_spotter(s)
	_run(s, 1.0)
	var ladder := ""
	for h: int in range(1, 6):
		s.pursuit.set_heat(1, h)
		_run(s, 26.0)
		var c := s.director.coordinator_of(s.pursuit.get_group_id(1))
		t.check(c != null, "coordinator at heat %d" % h)
		if c == null:
			break
		var got := [c.count_kind(K.PATROL), c.count_kind(K.HWP), c.count_kind(K.BIKE), c.count_kind(K.HELI)]
		ladder += " h%d=%s" % [h, got]
		var tu := s.tuning
		t.check(got[0] >= tu.units_patrol[h] and got[0] <= 2, "patrol at heat %d: %d" % [h, got[0]])
		t.eq(got[1], tu.units_hwp[h], "HWP at heat %d" % h)
		t.eq(got[2], tu.units_bike[h], "trail bikes at heat %d" % h)
		t.eq(got[3], tu.units_heli[h], "helicopter at heat %d" % h)
		t.eq(s.pursuit.get_group(s.pursuit.get_group_id(1)).units.size() >= got[0] + got[1] + got[2] + got[3], true, "PursuitState has the unit ids")
	t.check(s.has_event("dispatch g1 t%d" % NetProtocol.NPC_POLICE_CAR), "unit_dispatched events (car)")
	t.check(s.has_event("dispatch g1 t%d" % NetProtocol.NPC_POLICE_HELI), "unit_dispatched events (heli)")
	t.note(ladder.strip_edges())
	_collect(s)

	t.begin("heat 1: the witnessing patrol gives chase with lights and siren, paces behind")
	s = _sim(11, 12, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	var witness := s.unit_at(K.PATROL, s.on_vertical(6, -560.0, true), Vector3(0, 0, 1))
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(6, -650.0, true) + Vector3(3.3, 0, 0), s.on_vertical(6, 700.0, true) + Vector3(3.3, 0, 0)]), 15.0, false)
	r.state["wheelie"] = true
	_run(s, 20.0, func() -> bool: return s.heat.get_heat(1) > 0)
	r.state["wheelie"] = false
	t.eq(s.heat.get_heat(1), 1, "heat 1")
	_run(s, 1.0)
	t.eq(witness.group_id, s.pursuit.get_group_id(1), "the witness itself was commandeered")
	t.eq(witness.order, O.CHASE, "order CHASE")
	t.check((witness.flags & NetProtocol.NF_SIREN) != 0 and (witness.flags & NetProtocol.NF_LIGHTS) != 0, "lights + siren flags")
	_run(s, 25.0)
	var gap := witness.dist_to(r.pos)
	t.check(witness.in_formation, "in formation behind the rider")
	t.check(gap > 4.5 and gap < 12.0, "pacing gap %.1f m" % gap)
	t.near(witness.v, r.speed, 1.0, "speed matched")
	t.eq(_count(s, K.PATROL), 1, "one unit at heat 1")
	t.note("gap %.1f m at %.0f m/s" % [gap, r.speed])
	_collect(s)

	t.begin("laneway: cars stop at the mouth (stuck), cover the far end, never enter, re-acquire")
	s = _sim(13, 6, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.offences[&"speeding"] = [0.0, 0, 6.0]
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.cover_evade_mult = 1.0
	# down street 2, then east through the laneway of block (2,1) at walking
	# pace, out onto the arterial and away south
	r = s.add_rider(1, PackedVector3Array([Vector3(-121.65, 0, -20), Vector3(-121.65, 0, -180), Vector3(-113, 0, -180),
			Vector3(-10, 0, -180), Vector3(1.65, 0, -180), Vector3(1.65, 0, 300)]), 11.0, false)
	r.corner_speed = 6.0
	r.can_swerve = true
	s.unit_at(K.PATROL, Vector3(-121.65, 0, 40.0), Vector3(0, 0, -1))
	s.unit_at(K.PATROL, Vector3(-121.65, 0, 70.0), Vector3(0, 0, -1))
	_run(s, 1.0)
	s.pursuit.set_heat(1, 2)
	var in_laneway := 0
	var stuck_pos := Vector3.ZERO
	var min_mouth := 1e9
	var exit_cover := 1e9
	var exit_err := 1e9
	var covered_before_exit := false
	var reacquired_after := false
	var left_laneway := false
	car_off_lane = 0
	for i: int in int(90.0 / PoliceSim.DT):
		s.step()
		_watch_cars(s)
		var rec := s.heat.get_rec(1)
		if rec.off_network:
			r.top_speed = 4.0
		elif r.top_speed < 11.0:
			r.top_speed = 11.0
			left_laneway = true
		for u: PoliceUnit in s.director.units:
			if absf(u.pos.z + 180.0) < 3.0 and u.pos.x > -108.0 and u.pos.x < -16.0:
				in_laneway += 1
			if u.stuck and stuck_pos == Vector3.ZERO:
				stuck_pos = u.pos
			if u.role == R.FLANKER and u.arrived and rec.known_exit_edge >= 0 and not left_laneway:
				exit_cover = minf(exit_cover, u.dist_to(Vector3(-5.0, 0, -180.0)))
				exit_err = minf(exit_err, s.graph.sample(rec.known_exit_edge, rec.known_exit_s).distance_to(Vector3(0.0, 0, -180.0)))
				covered_before_exit = true
		if left_laneway and rec.seen and s.time_s > 5.0:
			reacquired_after = true
		if left_laneway and r.pos.z > -100.0:
			break
	t.check(s.has_event("stuck g1"), "unit_stuck event (radioed)")
	t.eq(in_laneway, 0, "car ticks inside the laneway")
	if stuck_pos != Vector3.ZERO:
		min_mouth = Vector2(stuck_pos.x + 120.0, stuck_pos.z + 180.0).length()
	t.check(min_mouth < 12.0, "the stuck car stands at the mouth (%.1f m)" % min_mouth)
	t.check(exit_err < 9.0, "far end predicted (%.1f m off)" % exit_err)
	t.check(covered_before_exit and exit_cover < 14.0, "a car waits at the far end before the rider gets there (%.1f m)" % exit_cover)
	t.check(left_laneway and reacquired_after, "re-acquired at the far end")
	t.eq(car_off_lane, 0, "cars on non-car lanes")
	t.note("stuck %.1f m from the mouth, far end covered to %.1f m, re-acquired on exit" % [min_mouth, exit_cover])
	_collect(s)

	t.begin("a rider who keeps breaking sight in laneways escapes with the right bonus")
	s = _sim(17, 6, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.offences[&"speeding"] = [0.0, 0, 6.0]
	r = s.add_rider(1, _dodger_loop(), 11.0, true)
	r.corner_speed = 6.0
	r.can_swerve = true
	s.unit_at(K.PATROL, Vector3(-238.35, 0, -110.0), Vector3(0, 0, 1))
	s.unit_at(K.PATROL, Vector3(-238.35, 0, -150.0), Vector3(0, 0, 1))
	car_off_lane = 0
	_run(s, 1.0)
	var t_start := s.time_s
	s.pursuit.set_heat(1, 2)
	_run(s, 400.0, func() -> bool: return s.heat.get_heat(1) == 0)
	t.check(s.has_event("escaped 1"), "escaped: %s" % [s.events.slice(-4)])
	if s.has_event("escaped 1"):
		var cash := int(s.events[-1].get_slice("$", 1))
		var want := s.tuning.escape_bonus(2, s.time_s - t_start)
		t.check(absi(cash - want) <= 4, "bonus %d, want %d" % [cash, want])
		t.check(s.count_events("lost 1") >= 2, "sight was broken repeatedly")
		t.check(s.has_event("stuck g1"), "cars were held at a laneway mouth")
		t.eq(car_off_lane, 0, "cars on non-car lanes")
		t.note("escaped after %.0f s with $%d" % [s.time_s - t_start, cash])
	_collect(s)

	t.begin("arterial at moderate speed: boxed in and busted at heat 2 within 90 s")
	s = _sim(19, 12, 0)
	s.static_unit(K.PATROL, s.on_vertical(6, -600.0, false), Vector3(0, 0, -1))
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(6, -650.0, true), s.on_vertical(6, 700.0, true)]), 13.0, false)
	_run(s, 2.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"prop"})
	var t_box := s.time_s
	var peak := 0
	var boxins := 0
	for i: int in int(90.0 / PoliceSim.DT):
		s.step()
		_watch_cars(s)
		peak = maxi(peak, s.heat.get_heat(1))
		var c := s.director.coordinator_of(s.pursuit.get_group_id(1))
		if c != null:
			boxins = maxi(boxins, c.stat_boxins)
		if s.has_event("busted"):
			break
	t.check(s.has_event("busted 1"), "busted: %s" % [s.events.slice(-4)])
	t.check(peak >= 2 and peak <= 3, "at heat 2-3 (peak %d)" % peak)
	t.check(s.min_police_approach >= 2.0, "min approach %.2f m" % s.min_police_approach)
	t.check(r.blocked_s > 0.5, "the rider was physically held up (%.1f s)" % r.blocked_s)
	t.note("busted after %.0f s at heat %d, %d box-in(s), fine %s, closest unit %.1f m" % [s.time_s - t_box, peak, boxins,
			s.events[-1].get_slice("$", 1), s.min_approach])
	_collect(s)

	t.begin("roadblock ahead on the predicted arterial route, gap for bikes, removed when bypassed")
	s = _sim(23, 12, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.units_hwp = PackedInt32Array([0, 0, 0, 1, 1, 1])
	s.tuning.units_patrol = PackedInt32Array([0, 1, 1, 1, 1, 1])
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(6, -700.0, true), s.on_vertical(6, 700.0, true)]), 15.0, false)
	r.can_swerve = true
	for z: float in [-640.0, -520.0, -400.0, -280.0]:
		s.static_unit(K.PATROL, s.on_vertical(6, z, false), Vector3(0, 0, -1))
	_run(s, 1.0)
	s.pursuit.set_heat(1, 3)
	var placed_at := Vector3.ZERO
	var rider_at := Vector3.ZERO
	var block_cars: Array[PoliceUnit] = []
	for i: int in int(30.0 / PoliceSim.DT):
		s.step()
		var cb := s.director.coordinator_of(s.pursuit.get_group_id(1))
		if cb != null and not cb.blocks.is_empty():
			placed_at = cb.blocks[0].pos
			rider_at = r.pos
			break
	t.check(placed_at != Vector3.ZERO, "roadblock_placed")
	if placed_at != Vector3.ZERO:
		var ahead := placed_at.z - rider_at.z
		t.check(ahead >= s.tuning.roadblock_min_ahead_m - 4.0 and ahead <= s.tuning.roadblock_max_ahead_m + 1.0, "%.0f m ahead" % ahead)
		t.check(absf(placed_at.x) < 8.0, "on the rider's arterial (x %.1f)" % placed_at.x)
		for u: PoliceUnit in s.director.units:
			if u.kind == K.ROADBLOCK:
				block_cars.append(u)
		t.check(block_cars.size() >= 2 and block_cars.size() <= s.tuning.roadblock_max_cars, "%d cars" % block_cars.size())
		for u: PoliceUnit in block_cars:
			t.eq(u.type, NetProtocol.NPC_ROADBLOCK, "NPC_ROADBLOCK type")
			t.check((u.flags & NetProtocol.NF_LIGHTS) != 0, "lights on")
		# the opening: largest space between neighbouring cars across the road
		var xs: Array[float] = []
		for u: PoliceUnit in block_cars:
			xs.append(u.pos.x)
		xs.sort()
		var ang := deg_to_rad(s.tuning.roadblock_angle_deg)
		var span := 4.8 * cos(ang) + 1.85 * sin(ang)
		var widest := 0.0
		var closed := 0.0
		for i: int in range(1, xs.size()):
			var open := xs[i] - xs[i - 1] - span
			widest = maxf(widest, open)
			if open < widest:
				closed = maxf(closed, open)
		t.near(widest, s.tuning.roadblock_gap_m, 0.05, "gap width")
		t.check(widest > 0.9 and widest < 1.85, "a bike fits, a car does not")
		var covered := xs[-1] - xs[0] + span
		t.check(covered >= 4 * 3.3 - 0.5, "covers the carriageway (%.1f m)" % covered)
		var units_before := s.director.units.size()
		_run(s, 80.0, func() -> bool: return s.has_event("roadblock_removed g1 true"))
		t.check(s.has_event("roadblock_removed g1 true"), "removed after the rider passed: %s" % [s.events.slice(-3)])
		t.check(r.pos.z > placed_at.z + s.tuning.roadblock_bypass_m - 1.0, "rider is past it (%.0f m)" % (r.pos.z - placed_at.z))
		var left := 0
		for u: PoliceUnit in block_cars:
			if s.director.units.has(u) and u.on_duty and u.pos.distance_to(placed_at) < 20.0 and u.spawn_tick < s.heat.tick_count - 400:
				left += 1
		t.eq(left, 0, "roadblock cars despawned")
		t.check(units_before > 0, "units existed")
		t.note("%.0f m ahead, %d cars, %.2f m gap, %.1f m covered" % [ahead, block_cars.size(), widest, covered])
	_collect(s)

	t.begin("trail bikes follow through laneways and down the park steps; cars cannot")
	s = _sim(29, 6, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.offences[&"speeding"] = [0.0, 0, 6.0]
	s.tuning.units_heli = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.box_max_target_speed = 0.0
	# laneway of block (2,1), down the arterial, then the park: footpath,
	# steps, sunken centre, trail out to the far corner, streets back
	var bike_loop := PackedVector3Array([Vector3(-113, 0, -180), Vector3(-10, 0, -180), Vector3(1.65, 0, -180),
			Vector3(1.65, 0, -6.0), Vector3(60, 0, -3.0), Vector3(60, 0, 12), Vector3(60, -3, 18), Vector3(60, -3, 60),
			Vector3(87, -1.8, 87), Vector3(112, 0, 112), Vector3(118.35, 0, 121.65), Vector3(-118.35, 0, 121.65),
			Vector3(-121.65, 0, -180)])
	r = s.add_rider(1, bike_loop, 10.0, true)
	r.corner_speed = 5.0
	r.can_swerve = true
	var keep_alive := _spotter(s)
	_run(s, 1.0)
	s.pursuit.set_heat(1, 4)
	var bike_laneway := 0
	var bike_park := 0
	var bike_low := 0.0
	var car_laneway := 0
	var car_park := 0
	var bike_seen_in_cover := 0
	car_off_lane = 0
	for i: int in int(200.0 / PoliceSim.DT):
		s.step()
		_watch_cars(s)
		# the observer only bridges the 20 s until the bikes are on scene
		if s.time_s > 22.0:
			keep_alive.on_duty = false
		var rec := s.heat.get_rec(1)
		for u: PoliceUnit in s.director.units:
			var lane := absf(u.pos.z + 180.0) < 3.0 and u.pos.x > -106.0 and u.pos.x < -18.0
			var park := u.pos.x > 14.0 and u.pos.x < 106.0 and u.pos.z > 14.0 and u.pos.z < 106.0
			if u.kind == K.BIKE:
				if lane:
					bike_laneway += 1
				if park:
					bike_park += 1
					bike_low = minf(bike_low, u.pos.y)
				if rec != null and rec.off_network and u.sees(1):
					bike_seen_in_cover += 1
			elif u.kind == K.PATROL or u.kind == K.HWP:
				if lane:
					car_laneway += 1
				if park:
					car_park += 1
	t.eq(_count(s, K.BIKE, false) >= 2, true, "two trail bikes dispatched")
	t.check(bike_laneway > 30, "bike ticks inside the laneway: %d" % bike_laneway)
	t.check(bike_park > 30, "bike ticks inside the park: %d" % bike_park)
	t.check(bike_low < -2.0, "bike went down the steps (y %.1f)" % bike_low)
	t.eq(car_laneway + car_park, 0, "car ticks in the laneway / park")
	t.eq(car_off_lane, 0, "cars on non-car lanes")
	t.check(bike_seen_in_cover > 60, "bikes keep sight where cars cannot go: %d ticks" % bike_seen_in_cover)
	t.check(s.min_police_approach >= 2.0, "no unit closes to under 2 m (%.2f m: %s)" % [s.min_police_approach, s.min_police_info])
	t.note("bike ticks: laneway %d, park %d (lowest y %.1f), sight in cover %d, closest %.1f m" % [bike_laneway, bike_park, bike_low,
			bike_seen_in_cover, s.min_police_approach])
	_collect(s)

	t.begin("helicopter: tracks in the open (spotlight), loses a covered rider, leaves on fuel")
	s = _sim(31, 6, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.offences[&"speeding"] = [0.0, 0, 6.0]
	s.tuning.units_patrol = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.units_hwp = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.units_bike = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.roadblocks = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.heli_fuel_s = 70.0
	# a tunnel: the lanes of the arterial x = 0 between z = 130 and z = 230
	var tunnel := 0
	for e: int in s.graph.edge_count():
		var mid := s.graph.sample(e, s.graph.edge_length(e) * 0.5)
		if s.graph.is_car_lane(e) and absf(mid.x) < 8.0 and mid.z > 130.0 and mid.z < 230.0:
			s.graph.set_edge_flags(e, s.graph.edge_flags(e) | RoadGraph.EF_TUNNEL)
			tunnel += 1
	t.check(tunnel >= 4, "tunnel lanes flagged: %d" % tunnel)
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(3, -300.0, true), s.on_vertical(3, 180.0, true)]), 9.0, false)
	_run(s, 1.0)
	s.pursuit.set_heat(1, 4)
	var heli: PoliceHelicopter = null
	var spot := 0
	var seen_open := 0
	var near_ticks := 0
	var on_station := false
	var orbit_sum := 0.0
	var orbit_n := 0
	var open_ticks := 0
	var alt_min := 1e9
	var alt_max := 0.0
	var orbit_min := 1e9
	var orbit_max := 0.0
	for i: int in int(60.0 / PoliceSim.DT):
		s.step()
		for u: PoliceUnit in s.director.units:
			if u.kind == K.HELI:
				heli = u
		if heli != null and heli.mode == PoliceHelicopter.Mode.TRACK:
			open_ticks += 1
			if s.heat.get_rec(1).seen:
				seen_open += 1
			if heli.dist_to(r.pos) < 150.0:
				near_ticks += 1
				if heli.flags & NetProtocol.NF_SPOTLIGHT:
					spot += 1
			if heli.dist_to(r.pos) < 60.0:
				on_station = true
			if on_station:
				alt_min = minf(alt_min, heli.pos.y - r.pos.y)
				alt_max = maxf(alt_max, heli.pos.y - r.pos.y)
				orbit_min = minf(orbit_min, heli.dist_to(r.pos))
				orbit_max = maxf(orbit_max, heli.dist_to(r.pos))
				orbit_sum += heli.dist_to(r.pos)
				orbit_n += 1
		if r.pos.z > 120.0:
			break
	t.check(heli != null, "helicopter dispatched")
	if heli != null:
		t.eq(heli.type, NetProtocol.NPC_POLICE_HELI, "type")
		t.check(open_ticks > 300, "tracking ticks %d" % open_ticks)
		t.check(seen_open >= open_ticks - 12, "rider seen through open sky with no ground unit (%d / %d)" % [seen_open, open_ticks])
		t.check(near_ticks > 200 and spot >= near_ticks - 12, "NF_SPOTLIGHT while tracking within range (%d / %d)" % [spot, near_ticks])
		t.check(alt_min > 50.0 and alt_max < 75.0, "altitude %.0f-%.0f m" % [alt_min, alt_max])
		var orbit_avg := orbit_sum / maxf(orbit_n, 1.0)
		t.check(on_station and orbit_max < 90.0 and orbit_avg > 25.0 and orbit_avg < 65.0, "orbit radius %.0f-%.0f m, mean %.0f" % [orbit_min, orbit_max, orbit_avg])
		t.eq(s.heat.get_status(1), S.SEEN, "status SEEN before the tunnel")
		# into the tunnel and park there
		_run(s, 30.0, func() -> bool: return r.done)
		t.check(s.heat.get_rec(1).covered, "rider is covered")
		_run(s, 0.5)
		t.check(not s.heat.get_rec(1).seen, "not seen in the tunnel")
		_run(s, s.tuning.heli_cover_lose_s + 1.0)
		t.eq(heli.mode, PoliceHelicopter.Mode.SEARCH, "heli lost the track")
		t.check((heli.flags & NetProtocol.NF_SPOTLIGHT) == 0, "spotlight off")
		t.check(s.heat.get_status(1) != S.SEEN, "status SEARCHING / COOLDOWN")
		_run(s, 120.0, func() -> bool: return heli.mode == PoliceHelicopter.Mode.LEAVE or s.heat.get_heat(1) == 0)
		t.check(heli.mode == PoliceHelicopter.Mode.LEAVE, "leaves (fuel / stand-down)")
		_run(s, 60.0, func() -> bool: return not s.director.units.has(heli))
		t.check(not s.director.units.has(heli), "despawned after flying off")
		t.note("orbit %.0f-%.0f m at %.0f-%.0f m altitude, spotlight %d / %d ticks" % [orbit_min, orbit_max, alt_min, alt_max, spot, open_ticks])
	_collect(s)

	t.begin("helicopter fuel: leaves a rider it still sees after its time on station")
	s = _sim(37, 6, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.units_patrol = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.units_hwp = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.units_bike = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.roadblocks = PackedInt32Array([0, 0, 0, 0, 0, 0])
	s.tuning.heli_fuel_s = 25.0
	s.tuning.heli_rearm_s = 1e9
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(3, -300.0, true), s.on_vertical(3, 300.0, true)]), 6.0, false)
	_run(s, 1.0)
	s.pursuit.set_heat(1, 4)
	heli = null
	var station := 0.0
	for i: int in int(90.0 / PoliceSim.DT):
		s.step()
		for u: PoliceUnit in s.director.units:
			if u.kind == K.HELI:
				heli = u
		if heli != null and heli.mode == PoliceHelicopter.Mode.TRACK:
			station += PoliceSim.DT
		if heli != null and heli.mode == PoliceHelicopter.Mode.LEAVE:
			break
	t.check(heli != null and heli.mode == PoliceHelicopter.Mode.LEAVE, "left")
	t.near(station, 25.0, 1.5, "time on station")
	_run(s, 3.0)
	t.eq(_count(s, K.HELI), 0, "released from the group; no replacement before re-arm")
	_collect(s)

	t.begin("shared pursuit: one group, units go for the rider they see, individual escape")
	s = _sim(41, 6, 0)
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.offences[&"speeding"] = [0.0, 0, 6.0]
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	# rider 1 laps the block streets in the open; rider 2 rides with it, then
	# ducks into the laneway of block (2,1) and parks there
	var open_loop := PackedVector3Array([Vector3(-121.65, 0, -121.65), Vector3(-121.65, 0, -238.35), Vector3(-1.65, 0, -238.35), Vector3(-1.65, 0, -121.65)])
	r = s.add_rider(1, open_loop, 9.0, true)
	r.can_swerve = true
	var r2 := s.add_rider(2, PackedVector3Array([Vector3(-118.4, 0, -100.0), Vector3(-118.4, 0, -180.0), Vector3(-60, 0, -180)]), 9.0, false)
	r2.can_swerve = true
	s.unit_at(K.PATROL, Vector3(-121.65, 0, -60.0), Vector3(0, 0, -1))
	s.unit_at(K.PATROL, Vector3(-118.4, 0, -40.0), Vector3(0, 0, -1))
	_run(s, 0.5)
	s.pursuit.set_heat(1, 2)
	s.pursuit.set_heat(2, 2)
	_run(s, 0.2)
	t.eq(s.pursuit.get_group_id(1), s.pursuit.get_group_id(2), "merged into one group")
	t.eq(s.pursuit.group_count(), 1, "one group")
	t.eq(s.director.coordinators.size(), 1, "one coordinator")
	var on1 := 0
	var on2 := 0
	var samples := 0
	var sees1: Dictionary = {}
	var sees_only_1 := 0
	var mistargeted := 0
	for i: int in int(150.0 / PoliceSim.DT):
		s.step()
		if s.ticks % 30 == 0 and s.heat.get_status(2) != S.SEEN:
			for u: PoliceUnit in s.director.units:
				if u.group_id != 0 and u.kind != K.ROADBLOCK:
					samples += 1
					if u.target_id == 1:
						on1 += 1
					elif u.target_id == 2:
						on2 += 1
		if s.ticks % 10 == 0 and s.heat.get_status(2) != S.SEEN:
			for u: PoliceUnit in s.director.units:
				if u.group_id == 0 or u.kind == K.ROADBLOCK:
					continue
				# sees only the rider in the open, for over a second
				if u.sees(1) and not u.sees(2):
					sees1[u] = int(sees1.get(u, 0)) + 1
					if int(sees1[u]) >= 4:
						sees_only_1 += 1
						if u.target_id != 1:
							mistargeted += 1
				else:
					sees1[u] = 0
		if s.heat.get_heat(2) == 0:
			break
	t.check(s.has_event("escaped 2"), "the hidden rider escaped individually: %s" % [s.events.slice(-4)])
	t.check(s.heat.get_heat(1) > 0, "the visible rider is still wanted")
	t.eq(s.pursuit.group_count(), 1, "group still open")
	t.check(on1 > 0 and on1 + on2 == samples, "every unit is after a member of the group; the visible rider has units on them (%d + %d of %d)" % [on1, on2, samples])
	t.check(mistargeted == 0, "a unit that sees only the rider in the open goes for that rider (%d samples, %d not)" % [sees_only_1, mistargeted])
	# distraction: rider 2 comes back and offends in front of a unit that is
	# after rider 1 (the spot 16 m ahead of it must be clear of other units)
	if s.heat.get_heat(1) == 0:
		s.pursuit.set_heat(1, 2)
	var chaser: PoliceUnit = null
	var ahead_spot := Vector3.ZERO
	for i: int in int(60.0 / PoliceSim.DT):
		s.step()
		for u: PoliceUnit in s.director.units:
			if u.group_id == 0 or u.target_id != 1 or (u.kind != K.PATROL and u.kind != K.HWP) or u.v < 3.0:
				continue
			var p := u.pos + u.heading * 16.0
			var clear := p.distance_to(r.pos) > 12.0 and s.ctx.line_of_sight(u.pos + Vector3.UP, p + Vector3.UP)
			for o: PoliceUnit in s.director.units:
				if o != u and o.dist_to(p) < 12.0:
					clear = false
			if clear:
				chaser = u
				ahead_spot = p
		if chaser != null:
			break
	if chaser == null or OS.get_cmdline_user_args().has("v"):
		for u: PoliceUnit in s.director.units:
			print("    unit k%d g%d target %d order %d role %d sees1=%s at (%.0f,%.0f)" % [u.kind, u.group_id, u.target_id, u.order, u.role, u.sees(1), u.pos.x, u.pos.z])
		print("    rider1 status %d heat %d at (%.0f,%.0f) events %s" % [s.heat.get_status(1), s.heat.get_heat(1), r.pos.x, r.pos.z, s.events])
	t.check(chaser != null, "a car is after rider 1")
	if chaser != null:
		r2.set_path(PackedVector3Array([ahead_spot, chaser.pos + chaser.heading * 300.0]), false)
		r2.dodge = 0.0
		r2.speed = maxf(9.0, chaser.v)
		r2.top_speed = maxf(9.0, chaser.v)
		r2.state["wheelie"] = true
		_run(s, 4.0, func() -> bool: return s.heat.get_heat(2) > 0)
		t.check(s.heat.get_heat(2) > 0, "rider 2 wanted again")
		t.eq(s.pursuit.get_group_id(2), s.pursuit.get_group_id(1), "joined the same group (within merge radius)")
		_run(s, 1.2)
		var took := 0
		for u: PoliceUnit in s.director.units:
			if u.group_id != 0 and u.target_id == 2:
				took += 1
		t.check(took >= 1, "a unit switched to the rider who offended in front of it (%d)" % took)
		t.note("unit samples while rider 2 hid: %d on the visible rider, %d searching; %d unit(s) distracted" % [on1, on2, took])
	_collect(s)

	t.begin("stationary rider: units brake to a crawl, nobody drives into them, also after the bust")
	# A rider who rides 260 m, stops (on the lane, beside it, on the centre
	# line, in a junction) and waits for the bust and 15 s beyond it, while a
	# pursuit of every size arrives at full speed.
	var st_cases := 0
	var st_busts := 0
	var st_contact := 0                 # ticks with the rider inside a moving unit's outline (+ 0.45 m)
	var st_contact_v := 0.0
	var st_near_pursuit := 0.0          # speed of pursuing units within 7 m of a rider stopped for 2 s or more, rider not behind them
	var st_near_any := 0.0
	var st_near_early := 0.0            # the same in the first 2 s after a hard stop (16 -> 0 m/s at 7 m/s^2): brake limited
	var st_prev: Dictionary = {}
	for st_heat: int in [2, 3, 5]:
		for st_off: float in [0.0, 1.0, 3.0, -1.65, -3.5]:
			for st_junction: bool in [false, true]:
				s = _sim(7, 6, 0)
				_spotter(s)
				var sp0 := s.on_vertical(3, s.grid.line_z(3) if st_junction else 60.0, true) + Vector3(st_off, 0, 0)
				r = s.add_rider(1, PackedVector3Array([sp0 + Vector3(0, 0, -260), sp0, sp0 + Vector3(0, 0, 200)]), 16.0, false)
				s.pursuit.set_heat(1, st_heat)
				var st_bust_t := -1.0
				var st_still := 0.0             # how long the rider has been below 1 m/s
				for i: int in int(75.0 / PoliceSim.DT):
					st_prev.clear()
					for u: PoliceUnit in s.director.units:
						st_prev[u] = u.pos
					s.step()
					if r.seg >= 1 or r.done:
						r.stopped = true
					if st_bust_t < 0.0 and s.has_event("busted"):
						st_bust_t = s.time_s
					st_still = st_still + PoliceSim.DT if r.speed < 1.0 else 0.0
					if r.speed < 3.0:
						for u: PoliceUnit in s.director.units:
							if u.kind == K.HELI or u.kind == K.ROADBLOCK or not st_prev.has(u) or not u.on_duty:
								continue
							var sdx := r.pos.x - u.pos.x
							var sdz := r.pos.z - u.pos.z
							var sv := ((u.pos - (st_prev[u] as Vector3)) / PoliceSim.DT).length()
							var slon := sdx * u.heading.x + sdz * u.heading.z
							var slat := sdz * u.heading.x - sdx * u.heading.z
							if sv > 0.5 and absf(slon) < u.length * 0.5 + 0.45 and absf(slat) < u.width * 0.5 + 0.45:
								st_contact += 1
								st_contact_v = maxf(st_contact_v, sv)
							if st_still > 0.0 and st_still <= 2.0 and u.group_id != 0 and sdx * sdx + sdz * sdz < 49.0 and slon > 0.0:
								st_near_early = maxf(st_near_early, sv)
							if st_still > 2.0 and sdx * sdx + sdz * sdz < 49.0 and slon > -(u.length * 0.5 + 1.0):
								st_near_any = maxf(st_near_any, sv)
								if u.group_id != 0:
									st_near_pursuit = maxf(st_near_pursuit, sv)
					if st_bust_t > 0.0 and s.time_s > st_bust_t + 15.0:
						break
				st_cases += 1
				if st_bust_t > 0.0:
					st_busts += 1
				s.free_refs()
				sims.erase(s)
	t.eq(st_contact, 0, "ticks in contact with a moving unit (fastest %.1f m/s)" % st_contact_v)
	t.check(st_near_pursuit <= 4.0, "pursuing unit at %.1f m/s within 7 m of the stopped rider" % st_near_pursuit)
	t.check(st_near_any <= 7.5, "unit at %.1f m/s within 7 m of the stopped rider" % st_near_any)
	t.check(st_near_early <= 8.0, "pursuing unit still at %.1f m/s within 7 m in the 2 s after the rider's hard stop" % st_near_early)
	t.eq(st_busts, st_cases, "busted in every case")
	t.note("%d cases: no contact; within 7 m of the stopped rider pursuing units do at most %.1f m/s (%.1f m/s while still braking in the 2 s after the rider's own hard stop), released ones driving by %.1f m/s" % [
			st_cases, st_near_pursuit, st_near_early, st_near_any])

	t.begin("stationary rider: the units box in on different sides and stay clear of each other")
	for bx_heat: int in [2, 3, 5]:
		s = _sim(11, 6, 0)
		_spotter(s)
		s.tuning.bust_time_s = 1e9      # watch the formation settle instead of ending at the bust
		s.tuning.box_time_s = 1e9
		s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
		var bp := s.on_vertical(3, 60.0, true)
		r = s.add_rider(1, PackedVector3Array([bp + Vector3(0, 0, -200), bp, bp + Vector3(0, 0, 200)]), 14.0, false)
		s.pursuit.set_heat(1, bx_heat)
		for i: int in int(75.0 / PoliceSim.DT):
			s.step()
			_watch_cars(s)
			if r.seg >= 1:
				r.stopped = true
		var sides := {}
		var boxed: Array[PoliceUnit] = []
		for u: PoliceUnit in s.director.units:
			if u.kind == K.HELI or u.kind == K.ROADBLOCK or u.group_id == 0:
				continue
			var blon := u.pos.z - r.pos.z        # the rider faces +z
			var blat := -(u.pos.x - r.pos.x)     # + = the rider's right
			if u.v > 0.3 or u.dist_to(r.pos) > 9.0:
				continue
			boxed.append(u)
			if u.kind != K.BIKE:
				sides["rear" if blon < -3.0 else ("front" if blon > 3.0 else ("right" if blat > 0.0 else "left"))] = true
		t.check(boxed.size() >= 2 and sides.size() >= 2, "heat %d: %d units stopped around the rider, car sides %s" % [bx_heat, boxed.size(), sides.keys()])
		t.check(sides.has("rear") or sides.has("front"), "heat %d: nobody closes the lane (%s)" % [bx_heat, sides.keys()])
		var overlap := 0
		for i: int in boxed.size():
			for j: int in range(i + 1, boxed.size()):
				if boxed[i].dist_to(boxed[j].pos) < 1.9:
					overlap += 1
		t.eq(overlap, 0, "heat %d: units parked inside each other" % bx_heat)
		t.check(s.min_approach >= 2.0, "heat %d: closest unit centre %.2f m" % [bx_heat, s.min_approach])
		t.note("heat %d: %d units stopped within 9 m, cars on %s" % [bx_heat, boxed.size(), sides.keys()])
		_collect(s)

	t.begin("units never teleport and never close on the rider deliberately")
	t.check(worst_step <= 1.06, "max per-tick displacement %.3f x class speed" % worst_step)
	t.check(worst_approach >= 2.0, "min centre distance while a unit moves toward a rider %.2f m" % worst_approach)
	t.note("max step %.3f x (max_speed * dt); min approach %.2f m while a unit closes in (%.2f m incl. scripted riders turning into cars)" % [worst_step, worst_approach, worst_any])

	t.begin("determinism: same seed and inputs -> same event log; other seed differs")
	var hashes: Array[int] = []
	var lens: Array[int] = []
	for sd: int in [101, 101, 202]:
		s = _sim(sd, 6, 2)
		r = s.add_rider(1, _dodger_loop(), 11.0, true)
		r.corner_speed = 6.0
		r.can_swerve = true
		_run(s, 1.0)
		s.pursuit.set_heat(1, 3)
		_run(s, 90.0)
		var h := s.heat.log_hash()
		for u: PoliceUnit in s.director.units:
			h = hash([h, u.id, snappedf(u.pos.x, 0.001), snappedf(u.pos.z, 0.001), u.order, u.role])
		hashes.append(h)
		lens.append(s.heat.event_log.size())
	t.eq(hashes[0], hashes[1], "same seed")
	t.check(hashes[0] != hashes[2], "different seed")
	t.check(lens[0] > 10, "log has content (%d lines)" % lens[0])
	t.note("%d log lines, hash %d" % [lens[0], hashes[0]])

	for x: PoliceSim in sims:
		x.free_refs()
	t.finish(self, "police_pursuit_test")

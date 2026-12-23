extends SceneTree
## Cost of the police layer against the ARCHITECTURE budget for
## "police / heat / line of sight": 0.3 ms of main-thread time per frame and
## at most 40 ray tests per second.
##   godot --headless --path game -s res://tests/police_perf_test.gd
##
## Timings are wall clock on whatever machine runs this; the pass limits are
## generous (the numbers are printed for the report).

const K := PoliceUnit.Kind
const BUDGET_MS := 0.3
const RAY_BUDGET := 40.0

var t := NetTestUtil.new()


func _ring(s: PoliceSim, o: float) -> PackedVector3Array:
	var a := s.grid.line_x(3)
	var b := s.grid.line_x(9)
	return PackedVector3Array([Vector3(a + o, 0, a - o), Vector3(b + o, 0, a - o), Vector3(b + o, 0, b + o), Vector3(a - o, 0, b + o)])


func _measure(heat_level: int, riders: int, ambient: int, seconds: float, label: String) -> Dictionary:
	var s := PoliceSim.new(77, 12, ambient)
	s.heat.log_enabled = false
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.heli_fuel_s = 1e9
	for i: int in riders:
		var r := s.add_rider(i + 1, _ring(s, PoliceSim.LANE + 3.3 * i), 12.0 + i, true)
		r.can_swerve = true
		r.seg_s = 60.0 * i
	# a patrol car right behind the first rider: the pursuit starts witnessed
	s.unit_at(K.PATROL, s.riders[0].pos + Vector3(-30, 0, 0), Vector3(1, 0, 0))
	s.run(2.0)
	if heat_level > 0:
		for i: int in riders:
			s.pursuit.set_heat(i + 1, heat_level)
		# let the units arrive
		s.run(40.0)
	else:
		s.run(10.0)
	var d := s.director
	d.usec_heat = 0
	d.usec_coord = 0
	d.usec_units = 0
	d.usec_paths = 0
	d.stat_paths = 0
	s.heat.los_tests = 0
	var ticks0 := s.ticks
	var unit_ticks := 0
	var worst := 0
	var t_all := 0
	var samples := PackedInt32Array()
	for i: int in int(seconds / PoliceSim.DT):
		# riders (test harness) are not part of the police cost
		for r: PoliceSim.Rider in s.riders:
			r.step(PoliceSim.DT, d.units)
			s.ctx.set_player(r.id, r.pos, r.vel, r.state)
		s.time_s += PoliceSim.DT
		s.ticks += 1
		s.ctx.world_time_s = s.time_s
		var t0 := Time.get_ticks_usec()
		d.tick(PoliceSim.DT, int(s.time_s * 1000.0))
		var dt_us := Time.get_ticks_usec() - t0
		t_all += dt_us
		samples.append(dt_us)
		worst = maxi(worst, dt_us)
		for u: PoliceUnit in d.units:
			if u.on_duty:
				unit_ticks += 1
	var n := s.ticks - ticks0
	samples.sort()
	var res := {
		"label": label,
		"median_us": float(samples[samples.size() / 2]),
		"p99_us": float(samples[int(samples.size() * 0.99)]),
		"units": float(unit_ticks) / n,
		"total_us": float(t_all) / n,
		"heat_us": float(d.usec_heat) / n,
		"coord_us": float(d.usec_coord) / n,
		"units_us": float(d.usec_units) / n,
		"per_unit_us": float(d.usec_units) / maxf(unit_ticks, 1.0),
		"worst_us": worst,
		"los_per_s": s.heat.los_tests / seconds,
		"paths_per_s": d.stat_paths / seconds,
		"paths_us": float(d.usec_paths) / n,
		"heat": s.heat.get_heat(1),
	}
	print("  %-34s units %4.1f | tick mean %6.1f median %5.0f p99 %5.0f us (heat %5.1f, coordinators %5.1f, units %5.1f = %4.1f us/unit) worst %5d us | LOS %5.1f/s | paths %4.2f/s = %5.1f us/tick | heat now %d" % [
			label, res.units, res.total_us, res.median_us, res.p99_us, res.heat_us, res.coord_us, res.units_us, res.per_unit_us, worst, res.los_per_s, res.paths_per_s, res.paths_us, res.heat])
	s.free_refs()
	return res


func _initialize() -> void:
	print("police cost per 30 Hz NPC tick (budget %.0f us main thread, %.0f ray tests/s):" % [BUDGET_MS * 1000.0, RAY_BUDGET])
	var idle := _measure(0, 1, 2, 30.0, "heat 0, 1 rider, 2 ambient patrols")
	var h2 := _measure(2, 1, 0, 30.0, "heat 2, 1 rider")
	var h3 := _measure(3, 1, 0, 30.0, "heat 3, 1 rider")
	var h5 := _measure(5, 1, 0, 30.0, "heat 5, 1 rider")
	var h5x4 := _measure(5, 4, 0, 30.0, "heat 5, 4 riders in one group")

	t.begin("average tick cost within the 0.3 ms budget")
	for r: Dictionary in [idle, h2, h3, h5, h5x4]:
		t.check(float(r.total_us) < BUDGET_MS * 1000.0, "%s: mean %.0f us (median %.0f)" % [r.label, r.total_us, r.median_us])
	t.note("heat 5: mean %.0f us, median %.0f us per tick = %.0f %% of the budget; p99 %.0f us" % [h5.total_us, h5.median_us,
			100.0 * float(h5.total_us) / (BUDGET_MS * 1000.0), h5.p99_us])

	t.begin("per-unit tick cost")
	t.check(float(h5.per_unit_us) < 25.0, "%.1f us per unit per tick" % h5.per_unit_us)
	t.note("%.1f us/unit at heat 5 (%.1f units), coordinator %.1f us/tick, heat system %.1f us/tick" % [h5.per_unit_us, h5.units, h5.coord_us, h5.heat_us])

	t.begin("line-of-sight tests within 40 per second")
	for r: Dictionary in [idle, h2, h3, h5, h5x4]:
		t.check(float(r.los_per_s) <= RAY_BUDGET + 0.5, "%s: %.1f/s" % [r.label, r.los_per_s])
	t.note("heat 5: %.1f/s, 4 riders: %.1f/s" % [h5.los_per_s, h5x4.los_per_s])

	t.begin("steady state allocates nothing per tick (object count stable)")
	var s := PoliceSim.new(78, 12, 0)
	s.heat.log_enabled = false
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.box_max_target_speed = 0.0
	s.tuning.roadblocks = PackedInt32Array([0, 0, 0, 0, 0, 0])
	var rr := s.add_rider(1, PackedVector3Array([s.on_vertical(6, -700.0, true), s.on_vertical(6, 700.0, true)]), 12.0, false)
	s.unit_at(K.PATROL, s.on_vertical(6, -700.0, true) + Vector3(0, 0, -40), Vector3(0, 0, 1))
	s.run(1.0)
	s.pursuit.set_heat(1, 2)
	s.run(25.0)
	var obj0 := Performance.get_monitor(Performance.OBJECT_COUNT)
	var mem0 := OS.get_static_memory_usage()
	s.run(20.0)
	var obj1 := Performance.get_monitor(Performance.OBJECT_COUNT)
	var mem1 := OS.get_static_memory_usage()
	t.check(rr.pos.z < 650.0, "still riding")
	t.check(absf(obj1 - obj0) <= 2.0, "object count %d -> %d" % [obj0, obj1])
	t.check(absi(mem1 - mem0) < 64 * 1024, "static memory %d -> %d bytes" % [mem0, mem1])
	t.note("600 ticks of a heat 2 chase: objects %+d, memory %+d bytes" % [int(obj1 - obj0), mem1 - mem0])
	s.free_refs()

	t.finish(self, "police_perf_test")

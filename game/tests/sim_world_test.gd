extends SceneTree
## WorldSim, headless (no scene, no physics): the living world on the
## procedural grid city and - when the map files are installed - on Tokyo.
##
##   godot --headless --path game -s res://tests/sim_world_test.gd
##
## Checks: directors registered with the map's slot split, NPCs of every kind
## awake around a scripted rider, police react to a wheelie, sim tick cost
## against the budget, determinism, bundle round trip, Tokyo lane handedness.
## Tokyo cases are SKIPPED (not failed) without the map's road hints.

const DT := 1.0 / 30.0
## Budget of one 30 Hz tick for a map's full configuration, one rider.
const BUDGET_MEAN_US := 1000.0
## Hard failure line (the test machine may be busy with other work).
const FAIL_MEAN_US := 2000.0
const P := preload("res://net/net_protocol.gd")

var t := NetTestUtil.new()


# A rider on a fixed route: along x through the middle of the map and back.
func _ride(sim: WorldSim, seconds: float, origin: Vector3, span: float, speed: float, state: Dictionary, t0_ticks: int = 0) -> void:
	var n := int(seconds / DT)
	for i: int in n:
		var k := t0_ticks + i
		var phase := fposmod(k * DT * speed, span * 2.0)
		var x := phase if phase < span else span * 2.0 - phase
		var dir := 1.0 if phase < span else -1.0
		sim.set_player(1, origin + Vector3(x, 0.0, 0.0), Vector3(speed * dir, 0.0, 0.0), state)
		sim.tick(DT, (k + 1) * 33)


func _slot_report(sim: WorldSim) -> String:
	var cfg := sim.config
	var traffic := cfg.cars + cfg.vans + cfg.buses
	for a: NpcAgent in sim.world.awake:
		var slot := (a.id - P.ID_NPC_FIRST) % P.NPC_SLOTS_PER_CHUNK
		var ty := a.type
		if ty <= P.NPC_BUS and slot >= traffic:
			return "traffic agent %d in slot %d (traffic owns 0..%d)" % [a.id, slot, traffic - 1]
		if ty == P.NPC_PEDESTRIAN and (slot < traffic or slot >= traffic + cfg.pedestrians):
			return "pedestrian %d in slot %d (pedestrians own %d..%d)" % [a.id, slot, traffic, traffic + cfg.pedestrians - 1]
		if ty >= P.NPC_POLICE_CAR and slot < cfg.chunk_slots():
			return "police unit %d in chunk slot %d (roaming starts at %d)" % [a.id, slot, cfg.chunk_slots()]
	return ""


func _near_count(sim: WorldSim, pos: Vector3, radius: float, vehicles: bool) -> int:
	var n := 0
	for a: NpcAgent in sim.world.awake:
		if NpcWorld.is_idle_slot(a.type, a.state):
			continue
		if (a.type <= P.NPC_BUS) != vehicles and (a.type == P.NPC_PEDESTRIAN) == vehicles:
			continue
		if vehicles and a.type > P.NPC_BUS:
			continue
		if not vehicles and a.type != P.NPC_PEDESTRIAN:
			continue
		if Vector2(a.gx - pos.x, a.gz - pos.z).length() <= radius:
			n += 1
	return n


func _common(sim: WorldSim, data: SimMapData, origin: Vector3, span: float, label: String) -> void:
	var cfg := sim.config
	t.eq(sim.world.per_chunk_cap, cfg.chunk_slots(), "%s: chunk slots = traffic + pedestrians" % label)
	t.eq(sim.police.roam_slot_first, cfg.chunk_slots(), "%s: police roam above the chunk slots" % label)
	t.check(cfg.total_slots() <= P.NPC_SLOTS_PER_CHUNK, "%s: split fits 32 ids per chunk (%d)" % [label, cfg.total_slots()])
	t.check(sim.world.ctx == sim.ctx, "%s: NpcWorld shares the WorldContext" % label)
	var state := {}
	_ride(sim, 40.0, origin, span, 9.0, state)
	var counts := PackedInt32Array()
	sim.counts_into(counts)
	t.check(counts[P.NPC_CAR] >= 8, "%s: cars driving (%d)" % [label, counts[P.NPC_CAR]])
	t.check(counts[P.NPC_VAN] + counts[P.NPC_BUS] >= 1, "%s: vans / buses driving (%d + %d)" % [label, counts[P.NPC_VAN], counts[P.NPC_BUS]])
	t.check(counts[P.NPC_PEDESTRIAN] >= 8, "%s: pedestrians out (%d)" % [label, counts[P.NPC_PEDESTRIAN]])
	t.check(counts[P.NPC_POLICE_CAR] >= 1, "%s: a patrol car is on the road (%d)" % [label, counts[P.NPC_POLICE_CAR]])
	t.eq(_slot_report(sim), "", "%s: every agent sits in its type's slot range" % label)
	var here := sim.ctx.player_position(1)
	var cars_near := _near_count(sim, here, 250.0, true)
	var peds_near := _near_count(sim, here, 250.0, false)
	t.check(cars_near >= 3, "%s: vehicles within 250 m of the rider (%d)" % [label, cars_near])
	t.check(peds_near >= 2, "%s: pedestrians within 250 m of the rider (%d)" % [label, peds_near])
	# vehicles are on road lanes of the graph
	var off := 0
	var total := 0
	for a: NpcAgent in sim.world.awake:
		if a.type > P.NPC_BUS or NpcWorld.is_idle_slot(a.type, a.state):
			continue
		total += 1
		if not data.graph.nearest_edge_fast(Vector3(a.gx, a.gy, a.gz), RoadGraph.MASK_ROAD | RoadGraph.MASK_LANEWAY, 6.0, true) or data.graph.near_dist > 2.5:
			off += 1
	t.eq(off, 0, "%s: all %d vehicles are within 2.5 m of a lane centre line" % [label, total])
	# tick cost over the last 256 ticks of a further ride
	_ride(sim, 12.0, origin, span, 9.0, state, int(40.0 / DT))
	var ts := sim.tick_stats()
	var mean := float(ts.mean_us)
	t.note("%s: tick mean %.0f us, p99 %d us, max %d us over %d ticks (budget: mean <= %.0f us); awake %d, counts %s" % [
			label, mean, int(ts.p99_us), int(ts.max_us), int(ts.samples), BUDGET_MEAN_US, sim.world.awake_count(), counts])
	if mean > BUDGET_MEAN_US:
		t.note("%s: OVER BUDGET by %.0f %% (fails above %.0f us)" % [label, (mean / BUDGET_MEAN_US - 1.0) * 100.0, FAIL_MEAN_US])
	t.check(mean <= FAIL_MEAN_US, "%s: tick mean %.0f us under the failure line %.0f us" % [label, mean, FAIL_MEAN_US])


func _hash_after(data: SimMapData, world_seed: int, origin: Vector3, span: float) -> int:
	var sim := WorldSim.new()
	sim.setup(data, world_seed)
	_ride(sim, 20.0, origin, span, 11.0, {})
	return sim.state_hash()


func _initialize() -> void:
	# ------------------------------------------------------------ grid ----
	t.begin("grid city: directors, slot split, population, tick cost")
	var grid := SimMapData.grid()
	grid.config = SimConfig.busy_city()
	var sim := WorldSim.new()
	t.check(sim.setup(grid, 11), "WorldSim.setup on the grid city")
	t.check(sim.owns_world and sim.traffic != null and sim.peds != null and sim.police != null and sim.heat != null, "traffic, pedestrians, police and heat exist")
	var b0 := grid.graph.bounds_min
	var b1 := grid.graph.bounds_max
	var mid := (b0 + b1) * 0.5
	# ride along the lane nearest the middle of the map
	grid.graph.nearest_edge_fast(mid, RoadGraph.MASK_ROAD, 400.0, true)
	var lane_p := grid.graph.sample(grid.graph.near_edge, grid.graph.near_s)
	var origin := Vector3(mid.x - 150.0, lane_p.y, lane_p.z)
	_common(sim, grid, origin, 300.0, "grid")

	t.begin("grid city: a wheelie in front of a patrol car is noticed, events reach the heat system")
	var unit: PoliceUnit = null
	for u: PoliceUnit in sim.police.units:
		if u.type == P.NPC_POLICE_CAR:
			unit = u
			break
	if t.check(unit != null, "a patrol unit to perform for"):
		var st := {&"wheelie": true, &"speed": 9.0}
		var started := [false]           # lambdas capture locals by value
		sim.heat.pursuit_started.connect(func(_pid: int, _gid: int) -> void: started[0] = true)
		var k0 := sim.tick_count
		for i: int in int(12.0 / DT):
			# stay 14 m ahead of the unit, in its lane, showing off
			var fwd := Vector3(-sin(unit.yaw), 0.0, -cos(unit.yaw))
			var p := unit.pos + fwd * 14.0
			sim.set_player(1, p, fwd * maxf(unit.speed, 4.0), st)
			sim.tick(DT, (k0 + i + 1) * 33 + 100000)
			if sim.heat.get_heat(1) > 0:
				break
		t.check(sim.heat.get_heat(1) >= 1, "heat raised by the wheelie (heat %d)" % sim.heat.get_heat(1))
		t.check(started[0], "pursuit_started emitted")
		var v := sim.heat.get_view(1)
		t.eq(int(v.get(&"status", 0)), HeatSystem.Status.SEEN, "status SEEN while in view")
		# a collision with a police car reported by the host goes up a level
		var before := sim.heat.get_heat(1)
		sim.report_event(&"collision", 1, sim.ctx.player_position(1), {&"with": &"police", &"impact": 8.0})
		sim.tick(DT, sim.now_ms + 33)
		t.check(sim.heat.get_heat(1) >= before, "police collision event accepted (heat %d -> %d)" % [before, sim.heat.get_heat(1)])
		t.check(sim.police.units.size() >= 1, "units on the job: %d" % sim.police.units.size())

	t.begin("determinism: same seed and inputs = same world; another seed = another world")
	var d1 := SimMapData.grid()
	var d2 := SimMapData.grid()
	var h1 := _hash_after(d1, 5, origin, 300.0)
	var h2 := _hash_after(d2, 5, origin, 300.0)
	var h3 := _hash_after(SimMapData.grid(), 6, origin, 300.0)
	t.eq(h1, h2, "two runs with seed 5 agree after 600 ticks")
	t.check(h1 != h3, "seed 6 differs")

	t.begin("sim bundle (what the dedicated server loads): save, load, same graph and data")
	var dir := "user://test_sim_bundle"
	DirAccess.make_dir_recursive_absolute(dir)
	var g := SimMapData.grid()
	g.map_id = &"bundle_test"
	g.config = SimConfig.busy_city()
	t.eq(g.save_bundle(dir), OK, "save_bundle")
	var back := SimMapData.load_bundle(dir.path_join("bundle_test.simmap.json"))
	if t.check(back != null, "load_bundle"):
		t.eq(back.graph.edge_count(), g.graph.edge_count(), "lanes")
		t.eq(back.graph.signal_count(), g.graph.signal_count(), "signal controllers")
		t.eq(back.occluder_rects.size(), g.occluder_rects.size(), "occluders")
		t.eq(back.safehouses.size(), g.safehouses.size(), "safehouses")
		t.eq(back.config.to_dict(), g.config.to_dict(), "slot split and tuning")
		var srv := SimMapData.for_server("bundle_test", dir.path_join("bundle_test.simmap.json"))
		t.check(srv != null and srv.graph.edge_count() == g.graph.edge_count(), "for_server() with an explicit bundle path")
	t.check(SimMapData.for_server("no_such_map") == null, "unknown map without a bundle = null (server falls back to demo cars)")
	for f: String in ["bundle_test.simmap.json", "bundle_test.rgc"]:
		DirAccess.remove_absolute(dir.path_join(f))

	# ----------------------------------------------------------- Tokyo ----
	var def := MapRegistry.get_map(&"tokyo")
	if def == null or def.road_hints_path.is_empty() or not FileAccess.file_exists(def.road_hints_path):
		print("SKIP  Tokyo cases: %s is not installed (scripts/models/process_user_models.sh tokyo)" % (def.road_hints_path if def != null else "tokyo"))
	else:
		t.begin("Tokyo: graph from the installed road hints, slot split 18 / 10 / 4, population, tick cost")
		var t0 := Time.get_ticks_msec()
		var tokyo := SimMapData.for_map(def)
		if t.check(tokyo != null and tokyo.graph != null, "SimMapData.for_map(tokyo)"):
			t.note("loaded in %d ms from %s: %d lanes, %d signal controllers, %d occluders, %d safehouses" % [Time.get_ticks_msec() - t0,
					tokyo.source, tokyo.graph.edge_count(), tokyo.graph.signal_count(), tokyo.occluder_rects.size(), tokyo.safehouses.size()])
			var cfg := tokyo.config
			t.eq([cfg.cars + cfg.vans + cfg.buses, cfg.pedestrians, cfg.police], [18, 10, 4], "slot split traffic / pedestrians / police")
			t.check(tokyo.safehouses.size() >= 2 and tokyo.safehouses.size() <= 3, "2-3 safehouses (%d)" % tokyo.safehouses.size())
			t.check(tokyo.occluder_rects.size() > 200, "building footprints for line of sight (%d)" % tokyo.occluder_rects.size())
			t.check(tokyo.graph.signal_count() > 10, "signalised junctions (%d)" % tokyo.graph.signal_count())
			var ts := WorldSim.new()
			t.check(ts.setup(tokyo, 3), "WorldSim.setup on Tokyo")
			# the boulevard through the station crossing, heading +x
			_common(ts, tokyo, Vector3(-120.0, 0.0, -14.4), 280.0, "tokyo")
			# no vehicle inside a building footprint
			var inside := 0
			for a: NpcAgent in ts.world.awake:
				if a.type > P.NPC_BUS or NpcWorld.is_idle_slot(a.type, a.state):
					continue
				for r: Rect2 in tokyo.occluder_rects:
					if r.grow(-0.5).has_point(Vector2(a.gx, a.gz)):
						inside += 1
						break
			t.eq(inside, 0, "no vehicle inside a building footprint")

			t.begin("Tokyo: traffic keeps left")
			var gr := tokyo.graph
			var left := 0
			var right := 0
			for e: int in gr.edge_count():
				if gr.edge_kind(e) != RoadGraph.KIND_ROAD:
					continue
				var o := gr.edge_opposite(e)
				if o < 0:
					continue
				var s := gr.edge_length(e) * 0.5
				var p := gr.sample(e, s)
				var d := gr.sample_dir(e, s)
				var q := gr.sample(o, gr.edge_length(o) * 0.5)
				# driver's right-hand side of lane e
				var rightv := Vector3(-d.z, 0.0, d.x)
				if (q - p).dot(rightv) > 0.0:
					left += 1          # oncoming traffic on my right = I keep left
				else:
					right += 1
			t.check(left > 50 and right == 0, "oncoming lane is on the driver's right on %d lanes, on the left on %d" % [left, right])
			# and the cars themselves drive along their lanes, not against them
			var wrong := 0
			var moving := 0
			for a: NpcAgent in ts.world.awake:
				if a.type > P.NPC_BUS or NpcWorld.is_idle_slot(a.type, a.state) or a.speed < 2.0:
					continue
				if gr.nearest_edge_fast(Vector3(a.gx, a.gy, a.gz), RoadGraph.MASK_ROAD, 4.0, true):
					moving += 1
					var d := gr.sample_dir(gr.near_edge, gr.near_s)
					if d.dot(Vector3(-sin(a.yaw), 0.0, -cos(a.yaw))) < 0.0:
						wrong += 1
			t.check(moving >= 5 and wrong <= moving / 10, "moving vehicles face along their lane (%d of %d against)" % [wrong, moving])

			t.begin("Tokyo: determinism")
			t.eq(_hash_after(tokyo, 9, Vector3(-120.0, 0.0, -14.4), 280.0), _hash_after(SimMapData.for_map(def), 9, Vector3(-120.0, 0.0, -14.4), 280.0), "two runs with seed 9 agree")

	t.finish(self, "sim_world_test")

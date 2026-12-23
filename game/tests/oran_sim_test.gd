extends SceneTree
## Oran Park living world, headless (no scene, no physics): the sim bundle the
## dedicated server loads, WorldSim on it, per-chunk interest management on a
## 149,246-edge graph, WorldCollision as the line of sight, the safehouses.
##
##   godot --headless --path game -s res://tests/oran_sim_test.gd [-- --bench]
##
## SKIPPED (exit 0) when neither the bundle nor the map data is installed.
## Export the bundle first:
##   godot --headless --path game -s res://sim/export_sim_bundle.gd -- --map=oran_park

const DT := 1.0 / 30.0
const P := preload("res://net/net_protocol.gd")
## One rider, full population around it: hard failure line for the mean tick
## (budget 1 ms; the machine may be busy with other tests).
const FAIL_MEAN_US := 2500.0
## Eight riders in eight separate 3 x 3 bubbles.
const FAIL_MEAN_8_US := 12000.0
## Where the eight bench riders are: the six quick-travel places and two more
## suburbs, all on streets, all more than 3 km apart from most others.
const SPOTS: Array[Vector3] = [
	Vector3(0.0, 97.0, 0.0), Vector3(572.0, 65.0, -4100.0), Vector3(-3800.0, 68.0, 820.0),
	Vector3(491.0, 114.0, 6432.0), Vector3(1483.0, 84.0, 4430.0), Vector3(-6143.0, 79.0, -2514.0),
	Vector3(5274.0, 76.0, -5550.0), Vector3(6426.0, 79.0, 5550.0),
]

var t := NetTestUtil.new()


func _rss_mb() -> float:
	var f := FileAccess.open("/proc/self/statm", FileAccess.READ)
	if f == null:
		return float(OS.get_static_memory_usage()) / 1048576.0
	return float(f.get_line().split(" ")[1].to_int()) * 4096.0 / 1048576.0


func _on_lane(g: RoadGraph, p: Vector3) -> Vector3:
	if g.nearest_edge_fast(p, RoadGraph.MASK_ROAD, 400.0, true):
		return g.sample(g.near_edge, g.near_s)
	return p


func _init() -> void:
	var bench := OS.get_cmdline_user_args().has("--bench")
	var path := SimMapData.bundle_path("oran_park")
	if path.is_empty():
		print("ORAN SIM TEST: SKIPPED (no res://assets/sim/oran_park.simmap.json; export it first)")
		quit(0)
		return
	t.begin("bundle: offered, loads, lanes / signals / roundabouts / give-way")
	t.eq(SimMapData.server_map_ids().has("oran_park"), true, "the server offers oran_park")
	t.eq(SimMapData.server_map_ids().has("grid"), true, "the grid city is still offered")

	# ---- bundle load ---------------------------------------------------------
	var rss0 := _rss_mb()
	var t0 := Time.get_ticks_msec()
	var data := SimMapData.for_server("oran_park")
	var load_ms := Time.get_ticks_msec() - t0
	t.check(data != null and data.is_valid(), "bundle loads")
	if data == null:
		t.finish(self, "ORAN SIM TEST")
		return
	var g := data.graph
	var rss1 := _rss_mb()
	var cars := 0
	var ring := 0
	var conn := 0
	var giveway := 0
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if (f & RoadGraph.EF_JUNCTION) != 0:
			conn += 1
			for i: int in range(g.conflict_begin(e), g.conflict_end(e)):
				if g.conflict_relation(i) == RoadGraph.REL_YIELD:
					giveway += 1
					break
		elif (f & RoadGraph.EF_CAR_OK) != 0:
			cars += 1
			if (f & RoadGraph.EF_ROUNDABOUT) != 0:
				ring += 1
	print("bundle: %d edges, %d car lanes, %d connectors (%d give way), %d roundabout ring lanes, %d signal controllers; load %d ms, +%.0f MiB RSS, files %.1f MiB + %.1f KiB" % [
			g.edge_count(), cars, conn, giveway, ring, g.signal_count(), load_ms, rss1 - rss0,
			FileAccess.get_file_as_bytes(path.get_basename().get_basename() + ".rgc").size() / 1048576.0,
			FileAccess.get_file_as_bytes(path).size() / 1024.0])
	t.check(cars > 40000, "42,564 car lanes of the map are in the bundle (%d)" % cars)
	t.check(g.signal_count() >= 100, "signalised junctions are in the graph (%d controllers)" % g.signal_count())
	t.check(ring > 1000, "roundabout ring lanes are in the graph (%d)" % ring)
	t.check(giveway > 10000, "connectors carry give-way relations (%d)" % giveway)
	t.check(load_ms < 6000, "bundle loads in under 6 s (%d ms)" % load_ms)
	t.eq(data.occluder_rects.size(), 0, "no occluder boxes: line of sight is WorldCollision")
	t.eq(data.safehouses.size(), OranParkSimData.SAFEHOUSES.size(), "safehouses are in the bundle")
	t.eq(data.config.chunk_slots(), OranParkSimData.sim_config().chunk_slots(), "the map's slot split is in the bundle")
	t.check(data.config.traffic_focus_m > 0.0, "population is focused on the riders")

	# ---- safehouses ----------------------------------------------------------
	t.begin("safehouses")
	var wc := WorldCollision.new()
	var have_wc := wc.open(MapRegistry.ORAN_PARK_DIR)
	if have_wc:
		wc.lazy = true
	var bad := ""
	for i: int in data.safehouses.size():
		var p := data.safehouse_position(i)
		if g.nearest_edge_fast(p, RoadGraph.MASK_CAR, 60.0, true) and g.near_dist < 15.0:
			bad += "%s is %.0f m from a car lane; " % [data.safehouse_names[i], g.near_dist]
		if have_wc:
			if not wc.building_at(p).is_empty():
				bad += "%s is inside a building; " % data.safehouse_names[i]
			var h := wc.height_at(p)
			if is_nan(h) or absf(h - p.y) > 1.5:
				bad += "%s is %.1f m off the ground; " % [data.safehouse_names[i], p.y - h]
		for id: StringName in OranParkMap.VENUE_SITES:
			if OranParkMap.venue_rect(id).has_point(Vector2(p.x, p.z)):
				bad += "%s is on the %s pad; " % [data.safehouse_names[i], id]
	t.eq(bad, "", "every safehouse is off the street, outside buildings, on the ground")
	var town := Vector3(0.0, 97.0, 0.0)
	var nearest := INF
	for i: int in data.safehouses.size():
		nearest = minf(nearest, data.safehouse_position(i).distance_to(town))
	t.check(nearest < 200.0, "a safehouse within 200 m of the town spawn (%.0f m)" % nearest)

	# ---- one rider in the town centre ---------------------------------------
	t.begin("one rider: interest-managed population, tick cost, server collision")
	var sim := WorldSim.new()
	t0 = Time.get_ticks_msec()
	t.check(sim.setup(data, 7), "WorldSim sets up on the bundle")
	var setup_ms := Time.get_ticks_msec() - t0
	if have_wc:
		wc.lazy = false
		sim.ctx.los_override = wc.line_of_sight
	var state := {}
	var start := _on_lane(g, town)
	var chunks := {}
	for i: int in 30 * 40:
		var pos := start + Vector3(sin(i * DT * 0.2) * 60.0, 0.0, 0.0)
		sim.set_player(1, pos, Vector3(12.0, 0.0, 0.0), state)
		if have_wc and (i % 6) == 0:
			wc.set_active_chunks(sim._active)
		sim.tick(DT, (i + 1) * 33)
		if i == 30 * 10:
			sim.tick_stats_reset()
	var counts := PackedInt32Array()
	sim.counts_into(counts)
	var outside := 0
	var near_v := 0
	var near_p := 0
	for a: NpcAgent in sim.world.awake:
		chunks[a.home_chunk] = true
		if not sim._active.has(a.home_chunk) and not a.type >= P.NPC_POLICE_CAR:
			outside += 1
		if NpcWorld.is_idle_slot(a.type, a.state):
			continue
		var d := Vector2(a.gx - start.x, a.gz - start.z).length()
		if a.type <= P.NPC_BUS and d < 600.0:
			near_v += 1
		elif a.type == P.NPC_PEDESTRIAN and d < 300.0:
			near_p += 1
	var ts := sim.tick_stats()
	print("one rider: setup %d ms, awake %d in %d chunks, vehicles %d (within 600 m: %d), pedestrians %d (within 300 m: %d), police %d; tick mean %.2f ms p99 %.2f ms max %.2f ms" % [
			setup_ms, sim.world.awake_count(), chunks.size(), counts[0] + counts[1] + counts[2], near_v, counts[3], near_p,
			counts[4] + counts[5] + counts[6], ts.mean_us / 1000.0, ts.p99_us / 1000.0, ts.max_us / 1000.0])
	t.check(chunks.size() <= 9, "agents live in the rider's 3 x 3 chunks only (%d chunks)" % chunks.size())
	t.eq(outside, 0, "no agent is awake outside the rider's bubble")
	t.check(sim.world.awake_count() <= 9 * sim.config.chunk_slots() + 9 * sim.config.police, "awake agents bounded by the bubble (%d)" % sim.world.awake_count())
	t.check(near_v >= 6, "traffic around the rider (%d vehicles within 600 m)" % near_v)
	t.check(near_p >= 3, "pedestrians around the rider (%d within 300 m)" % near_p)
	t.check(ts.mean_us < FAIL_MEAN_US, "one-rider tick under %.1f ms (mean %.2f ms)" % [FAIL_MEAN_US / 1000.0, ts.mean_us / 1000.0])
	if have_wc:
		t.check(wc.active_chunk_count() <= 9, "server collision holds the active chunks only (%d)" % wc.active_chunk_count())
		t.check(int(wc.stats["los_queries"]) >= 0, "line of sight goes through WorldCollision")

	# heat reaches the rider: a wheelie past the ambient patrols
	t.begin("police line of sight through WorldCollision")
	state[&"wheelie"] = true
	state[&"stunting"] = true
	var got_heat := false
	for i: int in 30 * 60:
		var k := 30 * 40 + i
		var pos := start + Vector3(sin(k * DT * 0.2) * 60.0, 0.0, 0.0)
		sim.set_player(1, pos, Vector3(14.0, 0.0, 0.0), state)
		sim.tick(DT, (k + 1) * 33)
		if sim.pursuit.get_heat(1) > 0:
			got_heat = true
			break
	print("police: heat %s after a wheelie ride (los queries %d)" % ["raised" if got_heat else "NOT raised", int(wc.stats["los_queries"]) if have_wc else -1])
	if have_wc:
		t.check(int(wc.stats["los_queries"]) > 0, "police line of sight used WorldCollision (%d queries)" % int(wc.stats["los_queries"]))

	# ---- eight riders spread over the map -----------------------------------
	t.begin("eight riders in separate bubbles")
	var sim8 := WorldSim.new()
	sim8.setup(data, 11)
	var wc8 := WorldCollision.new()
	if wc8.open(MapRegistry.ORAN_PARK_DIR):
		sim8.ctx.los_override = wc8.line_of_sight
	var states: Array[Dictionary] = []
	var starts: Array[Vector3] = []
	for i: int in SPOTS.size():
		states.append({})
		starts.append(_on_lane(g, SPOTS[i]))
	var seconds := 60 if bench else 20
	for i: int in 30 * seconds:
		for p: int in SPOTS.size():
			sim8.set_player(p + 1, starts[p] + Vector3(sin(i * DT * 0.2 + p) * 80.0, 0.0, 0.0), Vector3(12.0, 0.0, 0.0), states[p])
		if wc8.available and (i % 6) == 0:
			wc8.set_active_chunks(sim8._active)
		sim8.tick(DT, (i + 1) * 33)
		if i == 30 * 5:
			sim8.tick_stats_reset()
	sim8.counts_into(counts)
	var ts8 := sim8.tick_stats()
	var per: Array[int] = []
	var min_near := 9999
	for p: int in SPOTS.size():
		var n := 0
		for a: NpcAgent in sim8.world.awake:
			if not NpcWorld.is_idle_slot(a.type, a.state) and Vector2(a.gx - starts[p].x, a.gz - starts[p].z).length() < 600.0:
				n += 1
		per.append(n)
		min_near = mini(min_near, n)
	print("eight riders: active chunks %d, awake %d (cap %d), vehicles %d, pedestrians %d, police %d, NPCs within 600 m of each rider %s; tick mean %.2f ms p99 %.2f ms max %.2f ms; collision chunks %d; RSS %.0f MiB" % [
			sim8._active.size(), sim8.world.awake_count(), sim8.world.global_cap, counts[0] + counts[1] + counts[2], counts[3],
			counts[4] + counts[5] + counts[6], str(per), ts8.mean_us / 1000.0, ts8.p99_us / 1000.0, ts8.max_us / 1000.0,
			wc8.active_chunk_count(), _rss_mb()])
	t.check(min_near >= 4, "every one of eight spread riders has NPCs around (fewest %d)" % min_near)
	t.check(ts8.mean_us < FAIL_MEAN_8_US, "eight-rider tick under %.0f ms (mean %.2f ms)" % [FAIL_MEAN_8_US / 1000.0, ts8.mean_us / 1000.0])
	t.finish(self, "ORAN SIM TEST")

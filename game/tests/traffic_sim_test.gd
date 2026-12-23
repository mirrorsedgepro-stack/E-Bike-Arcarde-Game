extends SceneTree
## Ambient traffic behaviour and performance:
##   godot --headless --path game -s tests/traffic_sim_test.gd
## Prints PASS / FAIL / SKIP per case; exit code 1 if any case failed.
## Takes about two minutes (ten simulated minutes of 200 vehicles and more).

const TOKYO_HINTS := "res://assets/models/maps/tokyo/tokyo_road_hints.json"
const ORAN_DIR := "res://../assets_cache/oran_park/map_data/chunks"

var _fail := 0
var _pass := 0
var _skip := 0


func check(name: String, ok: bool, detail: String = "") -> void:
	if ok:
		_pass += 1
		print("PASS  %s%s" % [name, ("  (" + detail + ")") if detail != "" else ""])
	else:
		_fail += 1
		print("FAIL  %s  %s" % [name, detail])


func skip(name: String, why: String) -> void:
	_skip += 1
	print("SKIP  %s  (%s)" % [name, why])


func _init() -> void:
	# options after "--":  --quick (shorter runs)   --case=<name> (one case:
	# city determinism lane give_way roundabout siren player pedestrians
	# hibernate dead_ends tokyo oran performance)
	var quick := OS.get_cmdline_user_args().has("--quick")
	var only := ""
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--case="):
			only = arg.trim_prefix("--case=")
	var cases := {
		"city": func() -> void: _test_city(600.0 if not quick else 180.0),
		"determinism": _test_determinism, "lane": _test_lane_keeping, "give_way": _test_give_way,
		"roundabout": _test_roundabout, "siren": _test_siren, "player": _test_player_obstacle,
		"pedestrians": _test_pedestrians, "hibernate": _test_hibernate, "dead_ends": _test_dead_ends,
		"tokyo": func() -> void: _test_tokyo(300.0 if not quick else 120.0),
		"oran": _test_oran_park, "performance": _test_performance,
	}
	for name: String in cases:
		if only == "" or only == name:
			(cases[name] as Callable).call()
	print("\n%d passed, %d failed, %d skipped" % [_pass, _fail, _skip])
	quit(1 if _fail > 0 else 0)


# Longest time any vehicle has currently been standing still.
func _longest_wait(h: TrafficSimHarness) -> float:
	var w := 0.0
	for c: TrafficCarAgent in h.cars:
		if not c.dormant:
			w = maxf(w, c.wait_s)
	return w


# Runs minute by minute; returns per-minute junction entries and the minimum
# share of moving vehicles (gridlock detector).
func _run_minutes(h: TrafficSimHarness, seconds: float) -> Dictionary:
	var per_min: Array[int] = []
	var min_moving := 1.0
	var max_wait := 0.0
	var last := h.shared.stat_junction_entries
	var t := 0.0
	while t < seconds - 0.01:
		var chunk := minf(60.0, seconds - t)
		h.run(chunk)
		t += chunk
		per_min.append(h.shared.stat_junction_entries - last)
		last = h.shared.stat_junction_entries
		min_moving = minf(min_moving, float(h.moving_count()) / maxf(h.cars.size(), 1.0))
		max_wait = maxf(max_wait, _longest_wait(h))
	var min_flow := 1 << 30
	for n: int in per_min:
		min_flow = mini(min_flow, n)
	return {"per_min": per_min, "min_moving": min_moving, "max_wait": max_wait, "min_flow": min_flow}


# ------------------------------------------------------------ 200 cars -------

func _test_city(seconds: float) -> void:
	var g := RoadGraphGrid.new().build()
	var h := TrafficSimHarness.new(g)
	var n := h.populate(200, 1234)
	var t0 := Time.get_ticks_msec()
	var r := _run_minutes(h, seconds)
	var wall := Time.get_ticks_msec() - t0
	var sh := h.shared
	print("      grid city: %d vehicles, %.0f simulated s in %.1f s wall; junction entries %d (per minute %s), lane changes %d, horns %d, claims %d" % [
			n, seconds, wall / 1000.0, sh.stat_junction_entries, str(r.per_min), sh.stat_lane_changes, sh.stat_horns, sh.stat_claims])
	check("200 vehicles spawn on the grid city", n == 200, "%d" % n)
	check("no overlapping vehicles in %d simulated minutes" % int(seconds / 60.0), h.overlap_ticks == 0, "%d overlapping pair-samples, %d distinct pairs" % [h.overlap_ticks, h.overlap_pairs.size()])
	check("no red-light entries", sh.stat_red_entries == 0, "%d of %d junction entries" % [sh.stat_red_entries, sh.stat_junction_entries])
	check("no gridlock: traffic keeps flowing every minute", r.min_flow > 150 and r.min_moving > 0.3, "min %d junction entries / minute, min %.0f %% of vehicles moving" % [r.min_flow, r.min_moving * 100.0])
	check("no deadlock: nobody waits forever, the stuck-vehicle valve never fires", sh.stat_stuck_respawns == 0 and r.max_wait < 150.0, "longest standstill %.0f s, stuck respawns %d" % [r.max_wait, sh.stat_stuck_respawns])
	check("speeds stay within the limit (+5 km/h transient where the limit drops)", h.max_speed_excess < 1.4, "max excess %.2f m/s" % h.max_speed_excess)
	check("no vehicle left the road network", _all_valid(h) == 0, "%d invalid" % _all_valid(h))
	var kinds_bad := 0
	for c: TrafficCarAgent in h.cars:
		if g.edge_kind(c.edge) == RoadGraph.KIND_LANEWAY or not (g.edge_flags(c.edge) & RoadGraph.EF_CAR_OK):
			kinds_bad += 1
	check("cars stay out of laneways and footpaths", kinds_bad == 0)


func _all_valid(h: TrafficSimHarness) -> int:
	var bad := 0
	var g := h.graph
	for c: TrafficCarAgent in h.cars:
		if c.dormant:
			continue
		if c.edge < 0 or c.edge >= g.edge_count() or c.s < -0.01 or c.s > g.edge_length(c.edge) + 0.5 or not c.is_registered() or is_nan(c.gx) or is_nan(c.gz):
			bad += 1
	return bad


func _test_determinism() -> void:
	var hashes: Array[int] = []
	for seed_value: int in [77, 77, 78]:
		var g := RoadGraphGrid.new().build()
		var h := TrafficSimHarness.new(g)
		h.populate(120, seed_value)
		h.run(90.0, 0)
		hashes.append(h.state_hash())
	check("determinism: same seed -> identical state hash after 90 s; another seed differs", hashes[0] == hashes[1] and hashes[0] != hashes[2], "%d / %d / %d" % hashes)


func _test_lane_keeping() -> void:
	var g := RoadGraphGrid.new().build()
	var h := TrafficSimHarness.new(g)
	h.populate(80, 5)
	for c: TrafficCarAgent in h.cars:
		c.set_lod(0, true)
	var worst_centre := 0.0
	var worst_yaw := 0.0
	for i: int in 30 * 120:
		h.step()
		if i % 3 == 0:
			h.sample_metrics()
			for c: TrafficCarAgent in h.cars:
				if c.state == TrafficCarAgent.ST_LANE_CHANGE or c.state == TrafficCarAgent.ST_YIELD or (g.edge_flags(c.edge) & RoadGraph.EF_JUNCTION):
					continue
				if c.s < c.p_len + 6.0 or g.edge_point_count(c.edge) > 2 or absf(c.lat) > 0.05:
					continue
				# straight lane, whole body on it: the body centre must sit on the centre-line
				var off := absf(g.project_on_edge(c.edge, Vector3(c.gx, c.gy, c.gz)))
				worst_centre = maxf(worst_centre, off)
				var d := g.sample_dir(c.edge, c.s)
				worst_yaw = maxf(worst_yaw, absf(angle_difference(c.yaw, atan2(-d.x, -d.z))))
	check("lane keeping: body stays on the lane centre-line, heading follows the lane", worst_centre < 0.35 and worst_yaw < 0.2,
			"worst centre offset %.2f m, heading error %.2f rad" % [worst_centre, worst_yaw])
	check("full LOD: no overlaps, no red entries in 2 minutes", h.overlap_ticks == 0 and h.shared.stat_red_entries == 0, "%d overlaps" % h.overlap_ticks)


# ------------------------------------------------------------- give way ------

func _hints(roads: Array, extra: Dictionary = {}) -> RoadGraph:
	var doc := {"format": "ebike-road-hints", "version": 1, "roads": roads}
	doc.merge(extra)
	return RoadGraphHints.new().build(doc)


func _test_give_way() -> void:
	# priority road with a side street joining as a T: the stem gives way
	var g := _hints([
		{"points": [[-350, 0], [0, 0], [350, 0]], "lanes_fwd": 1, "lanes_back": 1, "speed_kmh": 50, "arterial": true, "sidewalks": "none"},
		{"points": [[0, 0], [0, 160]], "lanes_fwd": 1, "lanes_back": 1, "speed_kmh": 40, "sidewalks": "none"},
	])
	var h := TrafficSimHarness.new(g)
	var main_lanes := PackedInt32Array()
	var stem_in := -1
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if not (f & RoadGraph.EF_CAR_OK) or (f & RoadGraph.EF_JUNCTION):
			continue
		if f & RoadGraph.EF_ARTERIAL:
			main_lanes.append(e)
		elif g.sample_dir(e, 1.0).z < -0.9:
			stem_in = e
	check("give way: the stem approach is flagged EF_GIVE_WAY, the priority road is not", stem_in >= 0 and (g.edge_flags(stem_in) & RoadGraph.EF_GIVE_WAY) != 0
			and (g.edge_flags(main_lanes[0]) & RoadGraph.EF_GIVE_WAY) == 0)
	for e: int in main_lanes:
		var s := 30.0
		while s < g.edge_length(e) - 20.0:
			h.add_car(TrafficCarAgent.VARIANT_CAR, e, s, 10.0)
			s += 55.0
	var stem_cars: Array[TrafficCarAgent] = []
	for k: int in 3:
		stem_cars.append(h.add_car(TrafficCarAgent.VARIANT_CAR, stem_in, 60.0 + k * 25.0, 5.0))
	# record: priority vehicles going straight through must never be forced to brake hard
	var hard_brakes := 0
	var stem_entries := 0
	var stem_waited := 0.0
	var prev_v: Dictionary = {}
	var was_on_stem: Dictionary = {}
	for i: int in 30 * 240:
		h.step()
		if i % 3 == 0:
			h.sample_metrics()
		for c: TrafficCarAgent in h.cars:
			var f := g.edge_flags(c.edge)
			var on_main_straight := (f & RoadGraph.EF_JUNCTION) != 0 and g.edge_turn(c.edge) == RoadGraph.TURN_STRAIGHT
			if on_main_straight and prev_v.has(c.id):
				if (float(prev_v[c.id]) - c.v) / h.dt > 4.5:
					hard_brakes += 1
			prev_v[c.id] = c.v
			if c.edge == stem_in:
				was_on_stem[c.id] = true
				if c.v < 0.2 and g.edge_length(stem_in) - c.s < 6.0:
					stem_waited += h.dt
			elif was_on_stem.get(c.id, false) and (f & RoadGraph.EF_JUNCTION):
				was_on_stem[c.id] = false
				stem_entries += 1
	check("give way: side-street cars wait for gaps and still get through", stem_entries >= 5 and stem_waited > 2.0, "%d entries from the stem, %.0f s spent waiting at the line" % [stem_entries, stem_waited])
	check("give way: priority traffic is never cut off (no hard braking on the through movement, no overlaps)", hard_brakes == 0 and h.overlap_ticks == 0,
			"%d hard-brake ticks, %d overlaps, %d yield waits" % [hard_brakes, h.overlap_ticks, h.shared.stat_yield_waits])


# ------------------------------------------------------------ roundabout -----

func _roundabout_graph(ring_lanes: int, arm_lanes: int) -> RoadGraph:
	var radius := 11.0 if ring_lanes == 1 else 16.0
	var ring: Array = []
	var n := 12
	for i: int in n + 1:
		var a := TAU * (i % n) / n          # east -> south -> west: clockwise from above
		ring.append([snappedf(radius * cos(a), 0.001), snappedf(radius * sin(a), 0.001)])
	var roads: Array = [{"points": ring, "roundabout": true, "oneway": true, "lanes_fwd": ring_lanes, "lane_width": 3.6, "speed_kmh": 30, "sidewalks": "none"}]
	for k: int in 4:
		var p: Array = ring[k * 3]
		var dir := Vector2(float(p[0]), float(p[1])).normalized()
		roads.append({"points": [p, [dir.x * 220.0, dir.y * 220.0]], "lanes_fwd": arm_lanes, "lanes_back": arm_lanes, "speed_kmh": 50, "sidewalks": "none"})
	return _hints(roads, {"auto_intersect": false})


func _test_roundabout() -> void:
	for ring_lanes: int in [1, 2]:
		var g := _roundabout_graph(ring_lanes, ring_lanes)
		var h := TrafficSimHarness.new(g)
		var radius := 11.0 if ring_lanes == 1 else 16.0
		# open system: approaches are kept full (saturated), vehicles that reach
		# the far end of an exit road are fed back into the tail of an approach
		var inbound := PackedInt32Array()
		var outbound := PackedInt32Array()
		for e: int in g.edge_count():
			var f := g.edge_flags(e)
			if (f & RoadGraph.EF_CAR_OK) and not (f & (RoadGraph.EF_JUNCTION | RoadGraph.EF_ROUNDABOUT)):
				var end := g.sample(e, g.edge_length(e))
				if Vector2(end.x, end.z).length() < radius + 20.0:
					inbound.append(e)
				else:
					outbound.append(e)
		var placed := 0
		for e: int in inbound:
			var s := 14.0
			while s < g.edge_length(e) - 4.0:
				if h.add_car(TrafficCarAgent.VARIANT_BUS if (placed % 17) == 16 else TrafficCarAgent.VARIANT_CAR, e, s, 3.0) != null:
					placed += 1
				s += 9.0
		var ring_stop: Dictionary = {}
		var worst_ring_stop := 0.0
		var exits_indicated := 0
		var exits := 0
		var prev_edge: Dictionary = {}
		var per_min: Array[int] = []
		var last := 0
		var parked: Array[TrafficCarAgent] = []
		var rr := 0
		var queue_min := 1 << 30
		for i: int in 30 * 300:
			h.step()
			if i % 3 == 0:
				h.sample_metrics()
			for c: TrafficCarAgent in h.cars:
				if parked.has(c):
					continue
				var f := g.edge_flags(c.edge)
				var on_ring := (f & RoadGraph.EF_ROUNDABOUT) != 0
				if on_ring and c.v < 0.1:
					ring_stop[c.id] = float(ring_stop.get(c.id, 0.0)) + h.dt
					worst_ring_stop = maxf(worst_ring_stop, ring_stop[c.id])
				else:
					ring_stop[c.id] = 0.0
				var pe: int = prev_edge.get(c.id, -1)
				if pe != c.edge:
					# leaving the ring: the exit connector is a left turn and must be indicated
					if pe >= 0 and (g.edge_flags(pe) & RoadGraph.EF_ROUNDABOUT) and not (g.edge_flags(pe) & RoadGraph.EF_JUNCTION) and (f & RoadGraph.EF_JUNCTION) and not _leads_to_ring(g, c.edge):
						exits += 1
						if c.flags & NetProtocol.NF_INDICATOR_L:
							exits_indicated += 1
					prev_edge[c.id] = c.edge
				if outbound.has(c.edge) and c.s > 120.0:
					c._hibernate()
					h.world.awake.erase(c)
					parked.append(c)
			# feed the approaches
			var k := parked.size() - 1
			while k >= 0:
				var c := parked[k]
				var e := inbound[rr % inbound.size()]
				rr += 1
				if c.spawn_at(e, c.p_len + 2.0, 6.0):
					h.world.awake.append(c)
					parked.remove_at(k)
					prev_edge[c.id] = e
				k -= 1
			if (i + 1) % 1800 == 0:
				per_min.append(h.shared.stat_junction_entries - last)
				last = h.shared.stat_junction_entries
				# queue length on the shortest approach: stays saturated
				for e: int in inbound:
					var q := 0
					for c: TrafficCarAgent in h.cars:
						if c.edge == e and not parked.has(c):
							q += 1
					queue_min = mini(queue_min, q)
		var min_flow := 1 << 30
		for m: int in per_min:
			min_flow = mini(min_flow, m)
		var label := "%d-lane roundabout" % ring_lanes
		check("%s, saturated approaches (%d vehicles): no deadlock, steady throughput for 5 minutes" % [label, placed], min_flow >= 12 and h.shared.stat_stuck_respawns == 0 and queue_min >= 4,
				"junction entries per minute %s, shortest approach queue %d vehicles, longest standstill now %.0f s, stuck respawns %d" % [str(per_min), queue_min, _longest_wait(h), h.shared.stat_stuck_respawns])
		if OS.get_cmdline_user_args().has("--debug"):
			for c: TrafficCarAgent in h.cars:
				if c.wait_s > 20.0 and not parked.has(c):
					print("      waiting id %d len %.1f e%d %s s=%.1f/%.1f wait %.0f reason %d fail %d plan %s res %s" % [c.id, c.p_len, c.edge, "J" if g.edge_flags(c.edge) & RoadGraph.EF_JUNCTION else "L", c.s, g.edge_length(c.edge), c.wait_s, c.stop_reason, c.fail_code, str(c._plan.slice(0, mini(c._plan_n, 6))), str(c._res.slice(0, c._res_n))])
			for j: int in h.shared.junc_claim.size():
				if h.shared.junc_claim[j] >= 0 or h.shared.junc_res[j] > 0 or h.shared.junc_long[j] > 0:
					print("      junction %d claim %d (t %.1f, now %.1f) res %d long %d" % [j, h.shared.junc_claim[j], h.shared.junc_claim_t[j], h.time, h.shared.junc_res[j], h.shared.junc_long[j]])
			for e: int in g.edge_count():
				if h.shared.edge_res[e] != 0 or h.shared.edge_inbound[e] > 0.01:
					print("      edge %d res %d inbound %.1f len %.1f" % [e, h.shared.edge_res[e], h.shared.edge_inbound[e], g.edge_length(e)])
		check("%s: entering traffic gives way to the ring (no overlaps), nobody stops on the ring" % label, h.overlap_ticks == 0 and worst_ring_stop < 8.0,
				"%d overlaps, longest stop on the ring %.1f s" % [h.overlap_ticks, worst_ring_stop])
		check("%s: exits are indicated" % label, exits > 60 and exits_indicated >= int(exits * 0.95), "%d of %d exits with the left indicator" % [exits_indicated, exits])


func _leads_to_ring(g: RoadGraph, conn: int) -> bool:
	for o: int in g.out_edges(g.edge_to(conn)):
		if g.edge_flags(o) & RoadGraph.EF_ROUNDABOUT:
			return true
	return false


# ----------------------------------------------------------------- siren -----

func _corridor() -> RoadGraph:
	return _hints([{"points": [[-600, 0], [-200, 0], [200, 0], [600, 0]], "lanes_fwd": 1, "lanes_back": 1, "speed_kmh": 50, "sidewalks": "none"}])


func _lane_heading(g: RoadGraph, dir_x: float) -> int:
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if (f & RoadGraph.EF_CAR_OK) and not (f & RoadGraph.EF_JUNCTION) and g.sample_dir(e, 1.0).x * dir_x > 0.9 and g.edge_length(e) > 100.0:
			return e
	return -1


func _siren_run(siren: bool) -> Dictionary:
	var g := _corridor()
	var h := TrafficSimHarness.new(g)
	var lane := _lane_heading(g, 1.0)
	var oncoming := _lane_heading(g, -1.0)
	var len := g.edge_length(lane)
	# a slow platoon ahead and some oncoming traffic
	for k: int in 12:
		var c := h.add_car(TrafficCarAgent.VARIANT_VAN if (k % 4) == 0 else TrafficCarAgent.VARIANT_CAR, lane, 120.0 + k * 22.0, 6.0)
		c.p_vfactor = 0.4
	for k: int in 5:
		h.add_car(TrafficCarAgent.VARIANT_CAR, oncoming, 150.0 + k * 170.0, 10.0)
	var ev := h.add_car(TrafficCarAgent.VARIANT_EMERGENCY, lane, 40.0, 8.0)
	ev.siren_on = siren
	ev.spawn_at(lane, 40.0, 8.0)       # re-register with the siren state
	var yielded := 0
	var siren_flag := false
	var t := 0.0
	var finish := -1.0
	var yield_seen: Dictionary = {}
	while t < 240.0 and finish < 0.0:
		h.step()
		t += h.dt
		if int(t * 30.0) % 3 == 0:
			h.sample_metrics()
		if ev.flags & NetProtocol.NF_SIREN:
			siren_flag = true
		for c: TrafficCarAgent in h.cars:
			if c != ev and c.state == TrafficCarAgent.ST_YIELD and not yield_seen.has(c.id):
				yield_seen[c.id] = true
				yielded += 1
		if ev.edge == lane and ev.s > len - 60.0:
			finish = t
		elif ev.edge != lane and ev.odometer > len - 100.0:
			finish = t
	return {"time": finish, "yielded": yielded, "flag": siren_flag, "overlaps": h.overlap_ticks, "odometer": ev.odometer}


func _test_siren() -> void:
	var with := _siren_run(true)
	var without := _siren_run(false)
	check("siren: vehicles ahead pull over and the emergency vehicle sets NF_SIREN", with.yielded >= 8 and with.flag and not without.flag and without.yielded == 0,
			"%d vehicles yielded" % with.yielded)
	check("siren: emergency vehicle gets through clearly faster than without the siren", with.time > 0.0 and (without.time < 0.0 or with.time < without.time * 0.7),
			"%.1f s with siren, %s without (1.1 km behind a 20 km/h platoon)" % [with.time, ("%.1f s" % without.time) if without.time > 0.0 else "not within 240 s"])
	check("siren: no collisions while passing", with.overlaps == 0 and without.overlaps == 0, "%d / %d" % [with.overlaps, without.overlaps])


# ---------------------------------------------------------------- player -----

func _test_player_obstacle() -> void:
	var g := _corridor()
	var h := TrafficSimHarness.new(g)
	var lane := _lane_heading(g, 1.0)
	var car := h.add_car(TrafficCarAgent.VARIANT_CAR, lane, 60.0, 12.0)
	var follower := h.add_car(TrafficCarAgent.VARIANT_BUS, lane, 30.0, 12.0)
	var ppos := g.sample(lane, 330.0)
	h.ctx.set_player(1, ppos, Vector3.ZERO)
	var min_clear := INF
	var braked := false
	var horn := false
	var stopped_t := 0.0
	for i: int in 30 * 40:
		h.step()
		h.sample_metrics()
		var front := g.sample(car.edge, car.s)
		if car.edge == lane and car.s <= 330.0 + 0.6:
			min_clear = minf(min_clear, 330.0 - car.s)
		if car.flags & NetProtocol.NF_BRAKE:
			braked = true
		if car.flags & NetProtocol.NF_HORN:
			horn = true
		if car.v < 0.05 and front.distance_to(ppos) < 12.0:
			stopped_t += h.dt
	var lod0 := car.lod == 0 and follower.lod == 0
	check("player standing in the lane: the car brakes and stops short (brake light on), the bus behind stops too",
			min_clear > 0.8 and min_clear < 9.0 and braked and stopped_t > 5.0 and car.s < 330.0 and follower.s < car.s - car.p_len and h.overlap_ticks == 0,
			"stopped %.1f m before the rider for %.0f s, horn %s" % [min_clear, stopped_t, str(horn)])
	check("vehicles near a player run at full LOD", lod0)
	# a rider appears 17 m ahead of a car doing 47 km/h: horn and emergency braking
	var h3 := TrafficSimHarness.new(_corridor())
	var lane3 := _lane_heading(h3.graph, 1.0)
	var car3 := h3.add_car(TrafficCarAgent.VARIANT_CAR, lane3, 100.0, 13.0)
	h3.run(1.0, 0)
	var rider := h3.graph.sample(lane3, car3.s + 17.0)
	h3.ctx.set_player(3, rider, Vector3.ZERO)
	var horn3 := false
	var peak_decel := 0.0
	var pv := car3.v
	for i: int in 30 * 6:
		h3.step()
		if car3.flags & NetProtocol.NF_HORN:
			horn3 = true
		peak_decel = maxf(peak_decel, (pv - car3.v) / h3.dt)
		pv = car3.v
	var gap3 := h3.graph.sample(car3.edge, car3.s).distance_to(rider)
	check("rider appears close ahead: horn (NF_HORN), emergency braking, no contact", horn3 and peak_decel > 5.0 and car3.v < 0.1 and car3.s < 100.0 + 13.0 + 17.0 + 13.0 and gap3 > 0.3,
			"peak deceleration %.1f m/s^2, stopped %.1f m from the rider" % [peak_decel, gap3])
	h.ctx.remove_player(1)
	h.run(20.0)
	check("player gone: the car drives on", car.edge != lane or car.s > 380.0, "s = %.0f, v = %.1f" % [car.s, car.v])
	# a rider crossing fast in front: brake, no contact
	var h2 := TrafficSimHarness.new(_corridor())
	var g2 := h2.graph
	var lane2 := _lane_heading(g2, 1.0)
	var car2 := h2.add_car(TrafficCarAgent.VARIANT_CAR, lane2, 100.0, 13.0)
	var hit := false
	var t := 0.0
	# the rider crosses the road 55 m ahead at 4 m/s, starting 10 m to the side
	var cross_at := g2.sample(lane2, 100.0 + 13.0 * 2.5 + 22.0)
	for i: int in 30 * 12:
		t += h2.dt
		var rp := cross_at + Vector3(0, 0, 10.0 - 4.0 * t)
		h2.ctx.set_player(2, rp, Vector3(0, 0, -4.0))
		h2.step()
		var c := Vector3(car2.gx, 0, car2.gz)
		var d := g2.sample_dir(car2.edge, car2.s)
		var rel := rp - c
		if absf(rel.dot(d)) < car2.p_len * 0.5 + 0.3 and absf(rel.dot(Vector3(d.z, 0, -d.x))) < car2.p_width * 0.5 + 0.3:
			hit = true
	check("rider crossing in front of a moving car is not hit", not hit, "car ended at v = %.1f m/s" % car2.v)


# ----------------------------------------------------------- pedestrians -----

class Ped extends NpcAgent:
	pass


func _ped_run(ped_state: int, lateral: float, walk_in: bool = false) -> Dictionary:
	var g := _corridor()
	var h := TrafficSimHarness.new(g)
	var lane := _lane_heading(g, 1.0)
	var car := h.add_car(TrafficCarAgent.VARIANT_CAR, lane, 60.0, 12.0)
	car.set_lod(0, true)
	var d := g.sample_dir(lane, 300.0)
	var ped := Ped.new()
	ped.type = NetProtocol.NPC_PEDESTRIAN
	var pos := g.sample(lane, 300.0) + Vector3(d.z, 0, -d.x) * lateral
	ped.gx = pos.x
	ped.gy = pos.y
	ped.gz = pos.z
	ped.state = ped_state | 0x30          # upper nibble is the pedestrian's own business
	if walk_in:
		# walking towards the lane at 1.4 m/s (the car must predict the entry)
		ped.speed = 1.4
		ped.yaw = atan2(d.z, -d.x) if lateral > 0.0 else atan2(-d.z, d.x)
	h.add_agent(ped)
	var min_gap := INF
	var stopped := 0.0
	for i: int in 30 * 35:
		h.step()
		if car.edge == lane and car.s <= 300.5:
			min_gap = minf(min_gap, 300.0 - car.s)
		if car.v < 0.05 and car.edge == lane and absf(300.0 - car.s) < 12.0:
			stopped += h.dt
	return {"passed": car.edge != lane or car.s > 320.0, "min_gap": min_gap, "stopped": stopped}


func _test_pedestrians() -> void:
	var crossing := _ped_run(3, 0.0)
	check("pedestrian crossing (state nibble 3) in the lane: the car stops and waits", not crossing.passed and crossing.stopped > 5.0 and crossing.min_gap > 0.8,
			"stopped %.1f m short for %.0f s" % [crossing.min_gap, crossing.stopped])
	var about := _ped_run(3, 3.4, true)
	check("pedestrian in CROSS state about to step into the lane (at the kerb): the car yields", not about.passed and about.stopped > 5.0, "stopped for %.0f s" % about.stopped)
	var absent := _ped_run(15, 0.0)
	check("ABSENT pedestrian slot (state nibble 15) is ignored entirely", absent.passed and absent.stopped == 0.0)
	var knocked := _ped_run(12, 0.0)
	check("KNOCKED pedestrian (state nibble 12) lying in the lane is an obstacle", not knocked.passed and knocked.stopped > 5.0 and knocked.min_gap > 0.5, "stopped %.1f m short" % knocked.min_gap)
	var walking := _ped_run(0, 4.6)
	check("pedestrian walking on the footpath does not stop traffic", walking.passed and walking.stopped == 0.0)
	# unsignalised crossing at a junction mouth of the grid city: the pedestrian
	# stands on the crossing just behind the stop line, in the path of a car
	# going straight on
	var grid := RoadGraphGrid.new()
	var g := grid.build()
	var h := TrafficSimHarness.new(g)
	var found := false
	for ce: int in g.edge_count():
		if g.edge_kind(ce) != RoadGraph.KIND_CROSSING or (g.edge_flags(ce) & RoadGraph.EF_SIGNAL):
			continue
		var conn := -1
		var mid := Vector3.ZERO
		for frac: float in [0.2, 0.35, 0.65, 0.8]:
			mid = g.sample(ce, g.edge_length(ce) * frac)
			if g.nearest_edge_fast(mid, RoadGraph.MASK_CAR, 0.5, true) and (g.edge_flags(g.near_edge) & RoadGraph.EF_JUNCTION) \
					and g.edge_turn(g.near_edge) == RoadGraph.TURN_STRAIGHT and g.near_s < 5.0 and not (g.edge_flags(g.near_edge) & RoadGraph.EF_ROUNDABOUT):
				conn = g.near_edge
				break
		if conn < 0:
			continue
		var lane := g.in_edges(g.edge_from(conn))[0]
		var out := g.out_edges(g.edge_to(conn))[0]
		var len := g.edge_length(lane)
		if len < 70.0 or (g.edge_flags(lane) & (RoadGraph.EF_GIVE_WAY | RoadGraph.EF_SIGNAL)):
			continue                      # a priority approach: it would not stop for anything else
		var car := h.add_car(TrafficCarAgent.VARIANT_CAR, lane, len - 50.0, 9.0)
		if car == null:
			continue
		car.set_goal(out)
		var ped := Ped.new()
		ped.type = NetProtocol.NPC_PEDESTRIAN
		ped.gx = mid.x
		ped.gy = mid.y
		ped.gz = mid.z
		ped.state = 3
		h.add_agent(ped)
		var stopped := 0.0
		var gap := INF
		for i: int in 30 * 20:
			h.step()
			gap = minf(gap, g.sample(car.edge, car.s).distance_to(mid))
			if car.v < 0.05:
				stopped += h.dt
		check("car on a priority road stops for a pedestrian on the crossing at a junction mouth", stopped > 8.0 and gap > 0.8 and gap < 12.0 and (car.edge == lane or car.edge == conn),
				"%.1f m short, waited %.0f s" % [gap, stopped])
		ped.state = 15
		h.run(15.0, 0)
		check("crossing clear again: the car continues", car.edge != lane and car.edge != conn, "now on e%d" % car.edge)
		found = true
		break
	if not found:
		check("grid city has an unsignalised crossing over a priority approach", false)


# -------------------------------------------------------------- lifecycle ----

func _test_hibernate() -> void:
	var g := RoadGraphGrid.new().build()
	var h := TrafficSimHarness.new(g)
	h.populate(150, 31)
	h.run(30.0, 0)
	var before := h.shared.car_count
	for c: TrafficCarAgent in h.cars:
		c._hibernate()
	var left := h.shared.car_count
	var reserved := 0
	for e: int in g.edge_count():
		if h.shared.edge_res[e] != 0 or h.shared.edge_first[e] >= 0:
			reserved += 1
	check("hibernate: vehicles leave the lane registry and drop every reservation", before == 150 and left == 0 and reserved == 0, "%d registered before, %d after, %d lanes still occupied" % [before, left, reserved])
	var moved := 0
	var old_pos: Array[Vector3] = []
	for c: TrafficCarAgent in h.cars:
		old_pos.append(Vector3(c.gx, c.gy, c.gz))
	for c: TrafficCarAgent in h.cars:
		c._wake(45.0)
	var bad := 0
	for i: int in h.cars.size():
		var c := h.cars[i]
		if c.dormant:
			continue
		var f := g.edge_flags(c.edge)
		if c.edge < 0 or not (f & RoadGraph.EF_CAR_OK) or (f & RoadGraph.EF_JUNCTION) or not c.is_registered() or c.s < c.p_len or c.s > g.edge_length(c.edge):
			bad += 1
		if old_pos[i].distance_to(Vector3(c.gx, c.gy, c.gz)) > 30.0:
			moved += 1
	h.overlap_ticks = 0
	h.sample_metrics(0.0)
	check("wake after 45 s: every vehicle is on a valid lane, fast-forwarded, none overlapping", bad == 0 and h.overlap_ticks == 0 and moved > 100,
			"%d invalid, %d overlaps, %d of %d moved on" % [bad, h.overlap_ticks, moved, h.cars.size()])
	h.run(60.0)
	check("traffic runs on normally after the wake", h.overlap_ticks == 0 and h.shared.stat_red_entries == 0 and h.moving_count() > 60 and _all_valid(h) == 0,
			"%d moving, %d overlaps" % [h.moving_count(), h.overlap_ticks])
	# LOD levels drive the same vehicles
	for level: int in [1, 2]:
		var h2 := TrafficSimHarness.new(g)
		h2.populate(120, 9)
		for c: TrafficCarAgent in h2.cars:
			c.set_lod(level, true)
		h2.run(120.0)
		check("LOD %d: no overlaps, no red entries, traffic flows" % level, h2.overlap_ticks == 0 and h2.shared.stat_red_entries == 0 and h2.moving_count() > 50,
				"%d overlaps, %d moving" % [h2.overlap_ticks, h2.moving_count()])


func _test_dead_ends() -> void:
	# a cul-de-sac estate: one through road, four dead-end courts
	var roads: Array = [{"points": [[-300, 0], [300, 0]], "lanes_fwd": 1, "lanes_back": 1, "speed_kmh": 50, "sidewalks": "none"}]
	for k: int in 4:
		var x := -180.0 + k * 120.0
		roads.append({"points": [[x, 0], [x, 90.0 if (k & 1) else -90.0]], "lanes_fwd": 1, "lanes_back": 1, "speed_kmh": 30, "sidewalks": "none"})
	var g := _hints(roads)
	var st := RoadGraphStats.analyse(g)
	var h := TrafficSimHarness.new(g)
	var n := h.populate(24, 3, 0.0, 0.0)
	var r := _run_minutes(h, 300.0)
	check("culs-de-sac: vehicles U-turn at dead ends and keep circulating (nobody stranded or respawned)",
			st.uturn_dead_ends == 6 and st.sinks == 0 and h.shared.stat_stuck_respawns == 0 and h.shared.stat_respawns == 0 and r.min_flow > 10 and h.overlap_ticks == 0,
			"%d vehicles, %d U-turn connectors, entries per minute %s, overlaps %d" % [n, st.uturn_dead_ends, str(r.per_min), h.overlap_ticks])


# ------------------------------------------------------------- real maps -----

func _test_tokyo(seconds: float) -> void:
	if not FileAccess.file_exists(TOKYO_HINTS):
		skip("Tokyo traffic", "%s is not installed (git-ignored asset)" % TOKYO_HINTS)
		return
	var g := RoadGraphHints.load_file(TOKYO_HINTS)
	var h := TrafficSimHarness.new(g)
	var n := h.populate(200, 7)
	var t0 := Time.get_ticks_msec()
	var r := _run_minutes(h, seconds)
	var sh := h.shared
	print("      Tokyo: %d vehicles, %.0f simulated s in %.1f s wall; junction entries per minute %s, lane changes %d" % [n, seconds, (Time.get_ticks_msec() - t0) / 1000.0, str(r.per_min), sh.stat_lane_changes])
	check("Tokyo: 200 vehicles run without overlap, red-light entry or deadlock", n == 200 and h.overlap_ticks == 0 and sh.stat_red_entries == 0 and sh.stat_stuck_respawns == 0 and r.min_flow > 150 and r.min_moving > 0.4 and r.max_wait < 150.0,
			"overlaps %d, red %d, stuck %d, min %d entries / minute, min %.0f %% moving, longest standstill %.0f s" % [h.overlap_ticks, sh.stat_red_entries, sh.stat_stuck_respawns, r.min_flow, r.min_moving * 100.0, r.max_wait])


func _test_oran_park() -> void:
	var dir := ProjectSettings.globalize_path(ORAN_DIR)
	if not DirAccess.dir_exists_absolute(dir):
		skip("Oran Park traffic", "%s not present" % dir)
		return
	var cache := "user://traffic_test_oran_park.rgc"
	var t0 := Time.get_ticks_msec()
	var g := TrafficDirector.load_or_build(cache, func() -> RoadGraph: return RoadGraphOsm.load_dir(dir))
	var load_ms := Time.get_ticks_msec() - t0
	if g == null:
		skip("Oran Park traffic", "no chunk files in %s" % dir)
		return
	var h := TrafficSimHarness.new(g)
	# only the town centre: lanes within 1.2 km of the origin
	var lanes := PackedInt32Array()
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if (f & RoadGraph.EF_CAR_OK) and (f & RoadGraph.EF_MAIN_NET) and not (f & (RoadGraph.EF_JUNCTION | RoadGraph.EF_ROUNDABOUT)) and g.edge_length(e) > 30.0 and g.edge_kind(e) == RoadGraph.KIND_ROAD:
			var p := g.sample(e, 10.0)
			if absf(p.x) < 1200.0 and absf(p.z) < 1200.0:
				lanes.append(e)
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	var n := 0
	var tries := 0
	while n < 200 and tries < 6000 and not lanes.is_empty():
		tries += 1
		var e := lanes[rng.randi() % lanes.size()]
		var variant := TrafficCarAgent.VARIANT_BUS if rng.randf() < 0.04 else TrafficCarAgent.VARIANT_CAR
		if h.add_car(variant, e, rng.randf_range(12.0, g.edge_length(e) - 6.0), 4.0) != null:
			n += 1
	t0 = Time.get_ticks_msec()
	var r := _run_minutes(h, 300.0)
	var sh := h.shared
	print("      Oran Park town centre: graph ready in %d ms, %d vehicles, 300 simulated s in %.1f s wall; entries per minute %s, dead-end respawns %d, stuck respawns %d" % [
			load_ms, n, (Time.get_ticks_msec() - t0) / 1000.0, str(r.per_min), sh.stat_respawns, sh.stat_stuck_respawns])
	check("Oran Park (real suburb, roundabouts, culs-de-sac): 200 vehicles keep flowing, no red-light entries", n == 200 and sh.stat_red_entries == 0 and r.min_flow > 60 and r.min_moving > 0.4,
			"min %d entries / minute, min %.0f %% moving, longest standstill %.0f s" % [r.min_flow, r.min_moving * 100.0, r.max_wait])
	check("Oran Park: vehicle overlaps are rare on real geometry", h.overlap_pairs.size() <= 3, "%d overlapping pair-samples, %d distinct pairs" % [h.overlap_ticks, h.overlap_pairs.size()])
	DirAccess.remove_absolute(ProjectSettings.globalize_path(cache))


# ------------------------------------------------------------ performance ----

func _test_performance() -> void:
	var g := RoadGraphGrid.new().build()
	var results: Array[float] = []
	for level: int in 3:
		var h := TrafficSimHarness.new(g)
		var n := h.populate(200, 1234)
		for c: TrafficCarAgent in h.cars:
			c.set_lod(level, true)
		h.run(20.0, 0)                       # warm up, queues form
		var ticks := 30 * 30
		var t0 := Time.get_ticks_usec()
		for i: int in ticks:
			h.step()
		var us := float(Time.get_ticks_usec() - t0) / (ticks * n)
		results.append(us)
	var budget := 500.0
	print("      performance, 200 vehicles on the grid city, 30 Hz, this machine (%s):" % OS.get_processor_name())
	for level: int in 3:
		print("        LOD %d: %.2f us per agent per tick -> %d vehicles in a 0.5 ms tick budget" % [level, results[level], int(budget / results[level])])
	print("        Raspberry Pi 5 ESTIMATE (GDScript single-thread roughly 2.5-3x slower than this CPU; not measured): LOD 0 ~%.0f us, LOD 2 ~%.0f us per agent per tick -> ~%d / ~%d vehicles per 0.5 ms" % [
			results[0] * 2.8, results[2] * 2.8, int(budget / (results[0] * 2.8)), int(budget / (results[2] * 2.8))])
	check("performance: reduced LOD is cheaper than full LOD", results[2] < results[0] and results[1] < results[0], "%.2f / %.2f / %.2f us" % [results[0], results[1], results[2]])
	check("performance: 200 vehicles at mixed LOD fit the NPC tick (LOD 2 under 15 us per agent-tick)", results[2] < 15.0, "%.2f us" % results[2])

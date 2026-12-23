extends SceneTree
## Road graph, loaders and world context:
##   godot --headless --path game -s tests/traffic_graph_test.gd
## Prints PASS / FAIL / SKIP per case; exit code 1 if any case failed.

const SAMPLE_DIR := "res://../assets_cache/out/map_data/chunks"
const TOKYO_HINTS := "res://assets/models/maps/tokyo/tokyo_road_hints.json"
const ORAN_DIR := "res://../assets_cache/oran_park"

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
	var grid := RoadGraphGrid.new()
	var t0 := Time.get_ticks_usec()
	var g := grid.build()
	var build_ms := (Time.get_ticks_usec() - t0) / 1000.0
	_test_structure(g, grid, build_ms)
	_test_left_hand(g, "grid")
	_test_sampling(g)
	_test_nearest(g)
	_test_chunk_index(g)
	_test_two_graphs()
	_test_astar(g)
	_test_cache(g, "grid")
	_test_roundabouts(g, grid)
	_test_signals(g)
	_test_context(g, grid)
	_test_hints_schema()
	_test_tokyo()
	_test_osm_synthetic()
	_test_osm_sample()
	_test_collision_tool()
	print("\n%d passed, %d failed, %d skipped" % [_pass, _fail, _skip])
	quit(1 if _fail > 0 else 0)


# ------------------------------------------------------------- structure -----

func _test_structure(g: RoadGraph, grid: RoadGraphGrid, build_ms: float) -> void:
	var st := RoadGraphStats.analyse(g)
	var kinds: Array = st.by_kind
	var all_kinds := true
	for k: int in 6:
		if kinds[k] == 0:
			all_kinds = false
	check("grid city has every edge kind", all_kinds, "road/laneway/footpath/steps/trail/crossing = %s, built in %.0f ms" % [str(kinds), build_ms])
	check("grid city is one strongly connected car network", st.scc_count == 1 and is_equal_approx(st.largest_scc_share, 1.0) and st.sinks == 0,
			"%d car lanes, %d connectors, %.1f lane-km, avg lane %.0f m" % [st.car_lanes, st.connectors, st.car_lane_km, st.avg_car_lane_m])
	var bad := 0
	var laneway_cars := 0
	var multi := 0
	var oneway := 0
	var arterial := 0
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		var k := g.edge_kind(e)
		if g.edge_length(e) <= 0.0 or g.edge_width(e) <= 0.0 or g.edge_speed_limit(e) <= 0.0:
			bad += 1
		if k >= RoadGraph.KIND_FOOTPATH and (f & RoadGraph.EF_CAR_OK):
			bad += 1
		if k == RoadGraph.KIND_LANEWAY and (f & RoadGraph.EF_CAR_OK):
			laneway_cars += 1
		if (f & RoadGraph.EF_CAR_OK) and not (f & RoadGraph.EF_JUNCTION):
			if g.edge_left_neighbour(e) >= 0 or g.edge_right_neighbour(e) >= 0:
				multi += 1
			if f & RoadGraph.EF_ONEWAY:
				oneway += 1
			if f & RoadGraph.EF_ARTERIAL:
				arterial += 1
		# neighbours are mutual
		var l := g.edge_left_neighbour(e)
		if l >= 0 and g.edge_right_neighbour(l) != e:
			bad += 1
		var o := g.edge_opposite(e)
		if o >= 0 and g.edge_opposite(o) != e:
			bad += 1
	check("edge attributes are valid and neighbour links mutual", bad == 0, "%d bad" % bad)
	check("laneways are too narrow for cars", laneway_cars == 0 and kinds[RoadGraph.KIND_LANEWAY] > 0)
	check("multi-lane arterials and one-way streets exist", multi > 0 and oneway > 0 and arterial > 0, "multi %d, one-way %d, arterial %d" % [multi, oneway, arterial])
	check("signalised and unsignalised junctions exist", g.signal_count() > 0 and int(grid.builder.stats.junctions) > g.signal_count(),
			"%d junctions, %d signalised" % [grid.builder.stats.junctions, g.signal_count()])
	# connectors: start where the in-lane ends
	var broken := 0
	for e: int in g.edge_count():
		if not (g.edge_flags(e) & RoadGraph.EF_JUNCTION):
			continue
		if g.in_edges(g.edge_from(e)).is_empty() or g.out_edges(g.edge_to(e)).is_empty():
			broken += 1
		if g.edge_turn(e) == RoadGraph.TURN_NONE:
			broken += 1
	check("junction connectors join an in-lane to an out-lane and carry a turn", broken == 0, "%d broken" % broken)


func _test_left_hand(g: RoadGraph, label: String) -> void:
	var wrong := 0
	var n := 0
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if not (f & RoadGraph.EF_CAR_OK) or (f & RoadGraph.EF_JUNCTION):
			continue
		var o := g.edge_opposite(e)
		if o >= 0:
			n += 1
			# the oncoming lane must be on the RIGHT of travel
			if g.project_on_edge(e, g.sample(o, g.edge_length(o) * 0.5)) >= 0.0:
				wrong += 1
		var l := g.edge_left_neighbour(e)
		if l >= 0:
			n += 1
			if g.project_on_edge(e, g.sample(l, g.edge_length(l) * 0.5)) <= 0.0:
				wrong += 1
	# sharp-cornered stubs of real data project ambiguously: allow 0.1 %
	check("%s: lanes keep LEFT (oncoming lane on the right, left neighbour on the left)" % label, n > 0 and wrong <= n / 1000, "%d relations, %d wrong" % [n, wrong])


func _test_sampling(g: RoadGraph) -> void:
	var worst_end := 0.0
	var worst_len := 0.0
	var worst_dir := 0.0
	for e: int in g.edge_count():
		var len := g.edge_length(e)
		worst_end = maxf(worst_end, g.sample(e, 0.0).distance_to(g.node_position(g.edge_from(e))))
		worst_end = maxf(worst_end, g.sample(e, len).distance_to(g.node_position(g.edge_to(e))))
		var acc := 0.0
		for i: int in range(1, g.edge_point_count(e)):
			acc += g.edge_point(e, i).distance_to(g.edge_point(e, i - 1))
		worst_len = maxf(worst_len, absf(acc - len))
		if len > 2.0:
			var a := g.sample(e, len * 0.5 - 0.25)
			var b := g.sample(e, len * 0.5 + 0.25)
			var d := g.sample_dir(e, len * 0.5)
			worst_dir = maxf(worst_dir, 1.0 - d.dot((b - a).normalized()))
	check("sample() hits the end nodes, lengths are cumulative polyline lengths", worst_end < 0.01 and worst_len < 0.01, "end %.4f m, length %.4f m" % [worst_end, worst_len])
	check("sample_dir() is the travel direction", worst_dir < 0.05, "worst 1-cos %.4f" % worst_dir)
	check("sample() clamps out-of-range s", g.sample(0, -5.0).is_equal_approx(g.sample(0, 0.0)) and g.sample(0, 1e9).is_equal_approx(g.sample(0, g.edge_length(0))))


func _test_nearest(g: RoadGraph) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = 99
	var worst := 0.0
	var misses := 0
	var n := 400
	for i: int in n:
		var p := Vector3(rng.randf_range(g.bounds_min.x, g.bounds_max.x), 0.0, rng.randf_range(g.bounds_min.z, g.bounds_max.z))
		var mask := RoadGraph.MASK_ALL if (i & 1) else RoadGraph.MASK_CAR
		# brute force
		var best := 35.0
		var best_e := -1
		for e: int in g.edge_count():
			if not ((mask >> g.edge_kind(e)) & 1):
				continue
			g.project_on_edge(e, p)
			if g.near_dist < best:
				best = g.near_dist
				best_e = e
		var found := g.nearest_edge_fast(p, mask, 35.0, true)
		if found != (best_e >= 0):
			misses += 1
		elif found:
			worst = maxf(worst, absf(g.near_dist - best))
			var q := g.sample(g.near_edge, g.near_s)
			if Vector2(q.x - p.x, q.z - p.z).length() > g.near_dist + 0.01:
				misses += 1
	check("nearest_edge matches brute force", misses == 0 and worst < 0.001, "%d points, %d mismatches, worst distance error %.5f m" % [n, misses, worst])
	var d := g.nearest_edge(g.sample(5, 1.0) + Vector3(0, 0, 0.5), RoadGraph.MASK_ALL, 20.0)
	check("nearest_edge() returns { edge, s, dist }", d.has("edge") and d.has("s") and d.has("dist") and float(d.dist) <= 0.51)
	check("nearest_edge() far from everything returns {}", g.nearest_edge(Vector3(7000, 0, 7000), RoadGraph.MASK_ALL, 50.0).is_empty())
	var t0 := Time.get_ticks_usec()
	var q := 20000
	for i: int in q:
		g.nearest_edge_fast(Vector3(rng.randf_range(g.bounds_min.x, g.bounds_max.x), 0.0, rng.randf_range(g.bounds_min.z, g.bounds_max.z)), RoadGraph.MASK_CAR, 30.0)
	print("      nearest_edge_fast: %.2f us/query" % (float(Time.get_ticks_usec() - t0) / q))


func _test_chunk_index(g: RoadGraph) -> void:
	var missing := 0
	var total := 0
	for e: int in g.edge_count():
		var len := g.edge_length(e)
		var s := 0.0
		while s <= len:
			var p := g.sample(e, s)
			var c := RoadGraph.chunk_of(p.x, p.z)
			if not g.edges_in_chunk(c, RoadGraph.MASK_ALL).has(e):
				missing += 1
			s += 25.0
		total += 1
	var cars_only := true
	for c: int in 256:
		for e: int in g.edges_in_chunk(c, RoadGraph.MASK_CAR):
			if g.edge_kind(e) > RoadGraph.KIND_LANEWAY:
				cars_only = false
	check("per-chunk index lists every edge in every chunk it crosses", missing == 0, "%d edges, %d missing" % [total, missing])
	check("edges_in_chunk honours the kind mask", cars_only)
	check("chunk_of follows the network convention (east +X, south +Z, index = cz*16+cx)",
			RoadGraph.chunk_of(-8000 + 1, -8000 + 1) == 0 and RoadGraph.chunk_of(7999, -7999) == 15 and RoadGraph.chunk_of(-7999, 7999) == 240 and RoadGraph.chunk_of(10, 10) == 8 * 16 + 8)


# Regression for the shared-empty-array bug: several graphs in one process, a
# long lane must be found from every index cell it crosses.
func _line_graph(a: Vector3, b: Vector3) -> RoadGraph:
	var g := RoadGraph.new()
	var n0 := g.add_node(a)
	var n1 := g.add_node(b)
	g.add_edge(n0, n1, PackedVector3Array([a, b]), RoadGraph.KIND_ROAD, 13.9, 3.2, 0, RoadGraph.EF_CAR_OK)
	g.finalize()
	return g


func _line_misses(g: RoadGraph, a: Vector3, b: Vector3) -> int:
	var misses := 0
	var len := a.distance_to(b)
	var d := (b - a) / len
	var side := Vector3(d.z, 0, -d.x)
	var s := 0.5
	while s < len:
		for off: float in [-3.0, 3.0]:
			var p := a + d * s + side * off
			if not g.nearest_edge_fast(p, RoadGraph.MASK_ALL, 6.0) or g.near_edge != 0 or absf(g.near_dist - 3.0) > 0.01 or absf(g.near_s - s) > 0.01:
				misses += 1
		s += 2.5
	return misses


func _test_two_graphs() -> void:
	var a0 := Vector3(-70, 0, 13)
	var a1 := Vector3(30, 0, 13)                 # 100 m along X: 4 cells of 40 m
	var b0 := Vector3(-215, 0, -330)
	var b1 := Vector3(260, 0, 190)               # long diagonal
	var ga := _line_graph(a0, a1)
	var miss_a := _line_misses(ga, a0, a1)
	var gb := _line_graph(b0, b1)
	var gc := RoadGraphGrid.new().build()
	var miss_b := _line_misses(gb, b0, b1)
	var miss_a2 := _line_misses(ga, a0, a1)      # A again, after B and C were built
	var gd := _line_graph(a0, a1)
	var miss_d := _line_misses(gd, a0, a1)
	check("spatial index: a 100 m lane is found from every cell it crosses (first graph)", miss_a == 0, "%d misses" % miss_a)
	check("spatial index: second and third graph in the same process are intact", miss_b == 0 and miss_a2 == 0 and miss_d == 0 and gc.edge_count() > 0,
			"diagonal %d, first again %d, fourth %d misses" % [miss_b, miss_a2, miss_d])
	check("spatial index: an empty area of one graph does not see another graph's edges",
			not ga.nearest_edge_fast(Vector3(240, 0, 170), RoadGraph.MASK_ALL, 30.0) and not gb.nearest_edge_fast(Vector3(-200, 0, 300), RoadGraph.MASK_ALL, 30.0))


# ------------------------------------------------------------------ A* -------

func _path_ok(g: RoadGraph, path: PackedInt32Array, mask: int) -> bool:
	for i: int in path.size():
		if not ((mask >> g.edge_kind(path[i])) & 1):
			return false
		if i > 0:
			var a := path[i - 1]
			var b := path[i]
			var linked := g.edge_to(a) == g.edge_from(b) or g.edge_left_neighbour(a) == b or g.edge_right_neighbour(a) == b
			if not linked:
				return false
	return true


func _test_astar(g: RoadGraph) -> void:
	var lanes := PackedInt32Array()
	var foot := PackedInt32Array()
	var laneway := -1
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if (f & RoadGraph.EF_CAR_OK) and not (f & RoadGraph.EF_JUNCTION):
			lanes.append(e)
		elif g.edge_kind(e) == RoadGraph.KIND_FOOTPATH:
			foot.append(e)
		elif g.edge_kind(e) == RoadGraph.KIND_LANEWAY and laneway < 0:
			laneway = e
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var ok := 0
	var n := 60
	var t0 := Time.get_ticks_usec()
	var total_len := 0
	for i: int in n:
		var a := lanes[rng.randi() % lanes.size()]
		var b := lanes[rng.randi() % lanes.size()]
		var path := g.find_path(a, b, RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK)
		total_len += path.size()
		if not path.is_empty() and path[0] == a and path[path.size() - 1] == b and _path_ok(g, path, RoadGraph.MASK_CAR):
			var car_only := true
			for e: int in path:
				if not (g.edge_flags(e) & RoadGraph.EF_CAR_OK):
					car_only = false
			if car_only:
				ok += 1
	var us := float(Time.get_ticks_usec() - t0) / n
	check("A* finds contiguous car routes between random lanes", ok == n, "%d / %d, %.0f us per query, avg %d edges" % [ok, n, us, total_len / n])
	# optimality on a tiny hand graph: two routes, the shorter (in time) wins
	var h := RoadGraph.new()
	var p0 := h.add_node(Vector3(0, 0, 0))
	var p1 := h.add_node(Vector3(100, 0, 0))
	var p2 := h.add_node(Vector3(50, 0, 80))
	var p3 := h.add_node(Vector3(-50, 0, 0))
	var p4 := h.add_node(Vector3(150, 0, 0))
	var fl := RoadGraph.EF_CAR_OK
	var e_in := h.add_edge(p3, p0, PackedVector3Array([Vector3(-50, 0, 0), Vector3(0, 0, 0)]), RoadGraph.KIND_ROAD, 10.0, 3.0, 0, fl)
	var e_direct := h.add_edge(p0, p1, PackedVector3Array([Vector3(0, 0, 0), Vector3(100, 0, 0)]), RoadGraph.KIND_ROAD, 5.0, 3.0, 0, fl)
	var e_d1 := h.add_edge(p0, p2, PackedVector3Array([Vector3(0, 0, 0), Vector3(50, 0, 80)]), RoadGraph.KIND_ROAD, 30.0, 3.0, 0, fl)
	var e_d2 := h.add_edge(p2, p1, PackedVector3Array([Vector3(50, 0, 80), Vector3(100, 0, 0)]), RoadGraph.KIND_ROAD, 30.0, 3.0, 0, fl)
	var p5 := h.add_node(Vector3(50, 0, -20))
	var e_s1 := h.add_edge(p0, p5, PackedVector3Array([Vector3(0, 0, 0), Vector3(50, 0, -20)]), RoadGraph.KIND_FOOTPATH, 1.4, 2.0, 3, RoadGraph.EF_PED_OK)
	var e_s2 := h.add_edge(p5, p1, PackedVector3Array([Vector3(50, 0, -20), Vector3(100, 0, 0)]), RoadGraph.KIND_FOOTPATH, 1.4, 2.0, 3, RoadGraph.EF_PED_OK)
	var e_out := h.add_edge(p1, p4, PackedVector3Array([Vector3(100, 0, 0), Vector3(150, 0, 0)]), RoadGraph.KIND_ROAD, 10.0, 3.0, 0, fl)
	var e_foot := h.add_edge(p4, p3, PackedVector3Array([Vector3(150, 0, 0), Vector3(-50, 0, 0)]), RoadGraph.KIND_FOOTPATH, 1.4, 2.0, 3, RoadGraph.EF_PED_OK)
	h.finalize()
	var best := h.find_path(e_in, e_out, RoadGraph.MASK_CAR)
	check("A* returns the SHORTEST route (direct road beats the long detour)", best == PackedInt32Array([e_in, e_direct, e_out]) and e_d1 >= 0 and e_d2 >= 0 and e_s1 >= 0 and e_s2 >= 0, str(best))
	check("A* respects direction and kind masks (no route back against one-way lanes)", h.find_path(e_out, e_in, RoadGraph.MASK_CAR).is_empty()
			and h.find_path(e_out, e_in, RoadGraph.MASK_ALL) == PackedInt32Array([e_out, e_foot, e_in]))
	# pedestrians
	var pa := foot[0]
	var pb := foot[foot.size() / 2]
	var ped := g.find_path(pa, pb, RoadGraph.MASK_PED)
	check("A* with the pedestrian mask walks footpaths and crossings only", not ped.is_empty() and _path_ok(g, ped, RoadGraph.MASK_PED), "%d edges" % ped.size())
	if laneway >= 0:
		var to_lw := g.find_path(lanes[0], laneway, RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK)
		check("cars cannot be routed into a laneway", to_lw.is_empty())


# --------------------------------------------------------------- cache -------

func _test_cache(g: RoadGraph, label: String) -> float:
	var path := "user://traffic_test_%s.rgc" % label
	var t0 := Time.get_ticks_usec()
	var err := g.save_cache(path)
	var save_ms := (Time.get_ticks_usec() - t0) / 1000.0
	t0 = Time.get_ticks_usec()
	var g2 := RoadGraph.load_cache(path)
	var load_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var size := FileAccess.get_file_as_bytes(path).size()
	var same := err == OK and g2 != null and g2.content_hash() == g.content_hash() and g2.edge_count() == g.edge_count() and g2.signal_count() == g.signal_count()
	if same:
		var rng := RandomNumberGenerator.new()
		rng.seed = 3
		for i: int in 100:
			var p := Vector3(rng.randf_range(g.bounds_min.x, g.bounds_max.x), 0.0, rng.randf_range(g.bounds_min.z, g.bounds_max.z))
			var fa := g.nearest_edge_fast(p, RoadGraph.MASK_ALL, 40.0)
			var fb := g2.nearest_edge_fast(p, RoadGraph.MASK_ALL, 40.0)
			if fa != fb or (fa and (g.near_edge != g2.near_edge or absf(g.near_s - g2.near_s) > 0.001)):
				same = false
		var e := g.edge_count() / 2
		same = same and g2.conflict_end(e) - g2.conflict_begin(e) == g.conflict_end(e) - g.conflict_begin(e) and g2.edge_turn(e) == g.edge_turn(e)
	check("%s: binary cache round-trips (hash, queries, conflicts)" % label, same, "%d edges, %.1f KiB, save %.1f ms, load %.1f ms" % [g.edge_count(), size / 1024.0, save_ms, load_ms])
	if label == "grid":
		var f := FileAccess.open("user://traffic_test_bad.rgc", FileAccess.WRITE)
		f.store_string("not a graph")
		f.close()
		check("load_cache rejects foreign files and missing files", RoadGraph.load_cache("user://traffic_test_bad.rgc") == null and RoadGraph.load_cache("user://does_not_exist.rgc") == null)
		DirAccess.remove_absolute(ProjectSettings.globalize_path("user://traffic_test_bad.rgc"))
		var built := [0]
		var lb := TrafficDirector.load_or_build("user://traffic_test_lob.rgc", func() -> RoadGraph:
			built[0] += 1
			return RoadGraphGrid.new().build())
		var lb2 := TrafficDirector.load_or_build("user://traffic_test_lob.rgc", func() -> RoadGraph:
			built[0] += 1
			return RoadGraphGrid.new().build())
		check("TrafficDirector.load_or_build builds once, then loads the cache", built[0] == 1 and lb.content_hash() == lb2.content_hash())
		DirAccess.remove_absolute(ProjectSettings.globalize_path("user://traffic_test_lob.rgc"))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	return load_ms


# ----------------------------------------------------------- roundabouts -----

func _test_roundabouts(g: RoadGraph, grid: RoadGraphGrid) -> void:
	check("grid city has a single-lane and a two-lane roundabout", grid.roundabout_at.size() >= 2)
	var ring_lanes := 0
	var wrong_way := 0
	var two_lane := 0
	var signalised := 0
	for key: Vector2i in grid.roundabout_at:
		var c := Vector3(grid.line_x(key.x), 0, grid.line_z(key.y))
		var radius: float = grid.roundabout_at[key].radius
		for e: int in g.edge_count():
			var f := g.edge_flags(e)
			if not (f & RoadGraph.EF_ROUNDABOUT) or (f & RoadGraph.EF_JUNCTION):
				continue
			var p := g.sample(e, g.edge_length(e) * 0.5)
			if Vector2(p.x - c.x, p.z - c.z).length() > radius + 6.0:
				continue
			ring_lanes += 1
			var d := g.sample_dir(e, g.edge_length(e) * 0.5)
			# clockwise seen from above (x east, z south)
			if (p.x - c.x) * d.z - (p.z - c.z) * d.x <= 0.0:
				wrong_way += 1
			if g.edge_left_neighbour(e) >= 0 or g.edge_right_neighbour(e) >= 0:
				two_lane += 1
			if f & RoadGraph.EF_SIGNAL:
				signalised += 1
	check("roundabout rings run CLOCKWISE (left-hand traffic) and are unsignalised", ring_lanes > 0 and wrong_way == 0 and signalised == 0, "%d ring lanes, %d two-lane" % [ring_lanes, two_lane])
	check("the two-lane roundabout has neighbouring ring lanes", two_lane > 0)
	# entries give way to the ring, ring connectors have priority over entries
	var entries := 0
	var entries_yield := 0
	var ring_conn := 0
	var ring_conn_yield := 0
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if not (f & RoadGraph.EF_JUNCTION) or not (f & RoadGraph.EF_CAR_OK):
			continue
		var ins := g.in_edges(g.edge_from(e))
		var outs := g.out_edges(g.edge_to(e))
		if ins.is_empty() or outs.is_empty():
			continue
		var from_ring := false
		for i: int in ins:
			if (g.edge_flags(i) & RoadGraph.EF_ROUNDABOUT) and not (g.edge_flags(i) & RoadGraph.EF_JUNCTION):
				from_ring = true
		var to_ring := false
		for o: int in outs:
			if (g.edge_flags(o) & RoadGraph.EF_ROUNDABOUT) and not (g.edge_flags(o) & RoadGraph.EF_JUNCTION):
				to_ring = true
		if to_ring and not from_ring:
			entries += 1
			var lane_flag := false
			for i: int in ins:
				if g.edge_flags(i) & RoadGraph.EF_GIVE_WAY:
					lane_flag = true
			if lane_flag:
				entries_yield += 1
			var yields_to_ring := false
			for ci: int in range(g.conflict_begin(e), g.conflict_end(e)):
				if g.conflict_relation(ci) == RoadGraph.REL_YIELD:
					yields_to_ring = true
			if not yields_to_ring:
				entries_yield -= 1000
		elif from_ring and to_ring:
			ring_conn += 1
			if f & RoadGraph.EF_GIVE_WAY:
				ring_conn_yield += 1
	check("every roundabout entry gives way to circulating traffic", entries > 0 and entries_yield == entries and ring_conn > 0 and ring_conn_yield == 0,
			"%d entries, %d ring connectors" % [entries, ring_conn])


# --------------------------------------------------------------- signals -----

func _test_signals(g: RoadGraph) -> void:
	var ctx := WorldContext.new(g)
	var approaches: Dictionary = {}       # controller -> Array of approach lanes
	var crossings := PackedInt32Array()
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if not (f & RoadGraph.EF_SIGNAL):
			continue
		if g.edge_kind(e) == RoadGraph.KIND_CROSSING:
			crossings.append(e)
		elif (f & RoadGraph.EF_CAR_OK) and not (f & RoadGraph.EF_JUNCTION) and g.edge_signal(e) >= 0:
			if not approaches.has(g.edge_signal(e)):
				approaches[g.edge_signal(e)] = []
			(approaches[g.edge_signal(e)] as Array).append(e)
	check("signal controllers have approach lanes and signalised crossings", approaches.size() == g.signal_count() and not crossings.is_empty(),
			"%d controllers, %d crossing edges" % [approaches.size(), crossings.size()])
	var conflicts_green := 0
	var incomplete := 0
	var bad_order := 0
	var walk_conflict := 0
	for c: int in approaches:
		var lanes: Array = approaches[c]
		var cycle := ctx.signals.cycle_length(c)
		var seen: Dictionary = {}
		var prev: Dictionary = {}
		var t := 0.0
		while t < cycle * 2.0:
			ctx.world_time_s = t
			var open_groups: Dictionary = {}
			for e: int in lanes:
				var st := ctx.signal_state(c, e)
				seen[e * 4 + st] = true
				if st != WorldContext.SIG_RED:
					open_groups[g.signal_group_of(e)] = true
				# green -> amber -> red only
				if prev.has(e):
					var p: int = prev[e]
					if p != st and not ((p == WorldContext.SIG_GREEN and st == WorldContext.SIG_AMBER) or (p == WorldContext.SIG_AMBER and st == WorldContext.SIG_RED) or (p == WorldContext.SIG_RED and st == WorldContext.SIG_GREEN)):
						bad_order += 1
				prev[e] = st
			if open_groups.size() > 1:
				conflicts_green += 1
			t += 0.25
		for e: int in lanes:
			for st: int in 3:
				if not seen.has(e * 4 + st):
					incomplete += 1
	check("signals cycle green -> amber -> red; conflicting groups are never open together", conflicts_green == 0 and incomplete == 0 and bad_order == 0,
			"conflicts %d, missing phases %d, bad transitions %d" % [conflicts_green, incomplete, bad_order])
	# pedestrian phases: walk only while the lanes the crossing spans are red
	var walk_seen := 0
	for ce: int in crossings:
		var mid := g.sample(ce, g.edge_length(ce) * 0.5)
		var t := 0.0
		var had_walk := false
		var had_stop := false
		while t < 120.0:
			ctx.world_time_s = t
			var cs := ctx.crossing_state(ce)
			if cs == WorldContext.SIG_GREEN:
				had_walk = true
				# every approach lane ending within 12 m of this crossing must be red
				for c: int in approaches:
					for e: int in (approaches[c] as Array):
						var end := g.sample(e, g.edge_length(e))
						if end.distance_to(mid) < 9.0 and absf(g.project_on_edge(ce, end)) < 6.0 and ctx.signal_state(c, e) != WorldContext.SIG_RED:
							walk_conflict += 1
			else:
				had_stop = true
			t += 0.5
		if had_walk and had_stop:
			walk_seen += 1
	check("crossing_state gives every signalised crossing a walk phase, never against a green approach", walk_seen == crossings.size() and walk_conflict == 0,
			"%d / %d crossings, %d conflicts" % [walk_seen, crossings.size(), walk_conflict])
	ctx.world_time_s = 1234.5
	var a := ctx.signal_state(0, (approaches[0] as Array)[0])
	var ctx2 := WorldContext.new(g)
	ctx2.world_time_s = 1234.5
	check("signal state is a pure function of world time", a == ctx2.signal_state(0, (approaches[0] as Array)[0]))
	var unsig := -1
	for e: int in g.edge_count():
		if g.edge_kind(e) == RoadGraph.KIND_CROSSING and not (g.edge_flags(e) & RoadGraph.EF_SIGNAL):
			unsig = e
			break
	check("unsignalised crossings (zebras) always report walk", unsig >= 0 and ctx.crossing_state(unsig) == WorldContext.SIG_GREEN)


# --------------------------------------------------------------- context -----

class Dummy extends NpcAgent:
	pass


func _test_context(g: RoadGraph, grid: RoadGraphGrid) -> void:
	var ctx := WorldContext.new(g)
	ctx.set_player(7, Vector3(10, 0, 20), Vector3(3, 0, 0), {"wanted": 2})
	ctx.set_player(9, Vector3(-300, 0, 20), Vector3.ZERO)
	check("players: ids, position, velocity, state", ctx.player_ids() == PackedInt32Array([7, 9]) and ctx.player_position(7) == Vector3(10, 0, 20)
			and ctx.player_velocity(7) == Vector3(3, 0, 0) and int(ctx.player_state(7).wanted) == 2 and ctx.player_count() == 2)
	check("nearest_player_distance", absf(ctx.nearest_player_distance(Vector3(10, 0, 30)) - 10.0) < 0.001)
	ctx.remove_player(7)
	check("remove_player", ctx.player_ids() == PackedInt32Array([9]))
	var agents: Array = []
	for i: int in 50:
		var a := Dummy.new()
		a.id = 300 + i
		a.type = NetProtocol.NPC_CAR if (i & 1) else NetProtocol.NPC_PEDESTRIAN
		a.gx = i * 10.0
		a.gz = 0.0
		agents.append(a)
	ctx.sync_agents(agents)
	var near := ctx.agents_near(Vector3(100, 0, 0), 25.0, 1 << NetProtocol.NPC_CAR)
	var near_all: Array = []
	var n_all := ctx.agents_near_into(near_all, Vector3(100, 0, 0), 25.0, 0xFFFF)
	check("agents_near filters by radius and type mask", near.size() == 2 and n_all == 5, "cars %d, all %d" % [near.size(), n_all])
	grid.add_occluders(ctx, 20.0)
	var r: Rect2 = grid.building_rects[0]
	var c := r.get_center()
	var a3 := Vector3(r.position.x - 5.0, 1.5, c.y)
	var b3 := Vector3(r.end.x + 5.0, 1.5, c.y)
	check("line_of_sight is blocked by a building and clear along the street",
			not ctx.line_of_sight(a3, b3) and ctx.line_of_sight(a3, Vector3(a3.x, 1.5, r.end.y + 5.0)) and ctx.line_of_sight(a3 + Vector3(0, 40, 0), b3 + Vector3(0, 40, 0)))
	var got: Array = []
	ctx.event_reported.connect(func(kind: StringName, pos: Vector3, data: Dictionary) -> void: got.append([kind, pos, data]))
	ctx.report_event(&"collision", Vector3(1, 2, 3), {"who": 5})
	check("report_event emits event_reported", got.size() == 1 and got[0][0] == &"collision")
	check("height_at returns the lane height", absf(g.height_at(g.sample(3, 2.0) + Vector3(0.5, 9.0, 0.5)) - g.sample(3, 2.0).y) < 0.05)


# ----------------------------------------------------------------- hints -----

func _test_hints_schema() -> void:
	var doc := {
		"format": "ebike-road-hints", "version": 1, "scale": 2.0, "origin": [100, 0, 50], "scale_widths": true,
		"defaults": {"lane_width": 1.6, "speed_kmh": 40},
		"roads": [
			{"points": [[-60, 0], [0, 0], [60, 0]], "lanes_fwd": 2, "lanes_back": 2, "arterial": true, "speed_kmh": 50},
			{"points": [[0, -50], [0, 50]], "lanes_fwd": 1, "lanes_back": 1},
			{"points": [[30, 0.2], [30, 40]], "oneway": true, "sidewalks": "left"},
			{"points": [[-30, 3], [-30, 30]], "kind": "footpath", "width": 1.5},
			{"points": [[1, 2]], "kind": "road"},
			{"points": [[0, 0], [5, 5]], "kind": "canal"},
		],
		"signals": [[0, 0]],
	}
	var h := RoadGraphHints.new()
	var g := h.build(doc)
	var st := RoadGraphStats.analyse(g)
	var arterial_ok := false
	var widths_ok := true
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if (f & RoadGraph.EF_CAR_OK) and not (f & RoadGraph.EF_JUNCTION):
			if absf(g.edge_width(e) - 3.2) > 0.01:
				widths_ok = false
			if (f & RoadGraph.EF_ARTERIAL) and absf(g.edge_speed_limit(e) - 50.0 / 3.6) < 0.01:
				arterial_ok = true
	check("hints: schema v1 builds lanes, junctions, a signal; scale / origin / scale_widths apply", st.car_lanes >= 10 and g.signal_count() == 1 and widths_ok and arterial_ok
			and absf(g.bounds_min.x - (100.0 - 120.0)) < 12.0 and absf(g.bounds_max.x - (100.0 + 120.0)) < 12.0,
			"%d car lanes, %d signals, bounds x %.0f..%.0f" % [st.car_lanes, g.signal_count(), g.bounds_min.x, g.bounds_max.x])
	check("hints: bad roads are reported, not fatal", h.errors.size() == 2, str(h.errors))
	_test_left_hand(g, "hints")
	check("hints: auto_intersect joins a T-junction drawn without a shared vertex", st.sinks == 0 or st.largest_scc_share > 0.9, "largest SCC %.2f" % st.largest_scc_share)


func _test_tokyo() -> void:
	if not FileAccess.file_exists(TOKYO_HINTS):
		skip("Tokyo road hints", "%s is not installed (git-ignored asset)" % TOKYO_HINTS)
		return
	var t0 := Time.get_ticks_usec()
	var g := RoadGraphHints.load_file(TOKYO_HINTS)
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	check("Tokyo: tokyo_road_hints.json loads", g != null)
	if g == null:
		return
	var st := RoadGraphStats.analyse(g)
	print("      Tokyo graph: %d nodes, %d edges, %d car lanes (%.1f lane-km, avg %.0f m), %d connectors, %d junctions, %d signalised, %d footpath + %d crossing edges, built in %.0f ms" % [
			st.nodes, st.edges, st.car_lanes, st.car_lane_km, st.avg_car_lane_m, st.connectors, int(g.meta.stats.junctions), st.signals, st.by_kind[RoadGraph.KIND_FOOTPATH], st.by_kind[RoadGraph.KIND_CROSSING], ms])
	check("Tokyo: one strongly connected car network without dead ends", st.scc_count == 1 and st.sinks == 0 and st.car_lanes > 400,
			"largest SCC %.0f %% of %d lanes, %d sinks" % [st.largest_scc_share * 100.0, st.car_lanes, st.sinks])
	check("Tokyo: grid intersections are signalised, footpaths and crossings exist", st.signals >= 50 and st.by_kind[RoadGraph.KIND_FOOTPATH] > 100 and st.by_kind[RoadGraph.KIND_CROSSING] > 100)
	_test_left_hand(g, "Tokyo")
	_test_cache(g, "tokyo")


# ------------------------------------------------------------------- OSM -----

func _osm_road(id: int, cls: String, pts: Array, nodes: Array, extra: Dictionary = {}) -> Dictionary:
	var d := {"id": id, "piece": 0, "class": cls, "points": pts, "nodes": nodes, "width_m": 6.4,
			"lanes": {"forward": 1, "backward": 1, "lane_width_m": 3.2}, "maxspeed_kmh": 50, "surface": 0, "car_passable": true}
	d.merge(extra, true)
	return d


func _test_osm_synthetic() -> void:
	# Two chunks: a residential street crossing the border (cut point without a
	# node id), a roundabout drawn as a closed one-way ring with three arms, a
	# cul-de-sac, a school-zone limit, a footway, and dirty records.
	var ring: Array = []
	var ring_ids: Array = []
	var n := 12
	for i: int in n + 1:
		# OSM draws LHT roundabouts clockwise: east -> south -> west -> north
		var a := TAU * (i % n) / n
		ring.append([100.0 + 12.0 * cos(a), 0.0, 12.0 * sin(a)])
		ring_ids.append(1000 + (i % n))
	var chunk_a := {
		"roads": [
			_osm_road(1, "residential", [[-200, 0, 0], [-150, 0, 0], [-100, 0, 0], [0, 0, 0]], [1, 61, 2, 0]),
			_osm_road(2, "residential", [[-100, 0, 0], [-100, 0, -80]], [2, 3], {"maxspeed_kmh": 40}),          # cul-de-sac, school zone
			_osm_road(3, "residential", [[-200, 0, 0], [-200, 0, 0]], [1, 1]),                                # zero length
			{"id": 4, "class": "residential"},                                                               # no geometry
			_osm_road(1, "residential", [[-200, 0, 0], [-100, 0, 0], [0, 0, 0]], [1, 2, 0]),                    # duplicate
		],
		"paths": [{"id": 50, "piece": 0, "class": "footway", "points": [[-150, 0, 20], [-150, 0, 0], [-150, 0, -20]], "nodes": [60, 61, 62], "width_m": 2.0, "surface": 3}],
		"intersections": [], "points": [],
	}
	var chunk_b := {
		"roads": [
			_osm_road(1, "residential", [[0, 0, 0], [88, 0, 0]], [0, 1006], {"piece": 1}),
			_osm_road(10, "tertiary", ring, ring_ids, {"roundabout": true, "oneway": true, "lanes": {"forward": 1, "backward": 0, "lane_width_m": 3.6}}),
			_osm_road(11, "tertiary", [[112, 0, 0], [200, 0, 0]], [1000, 5], {"maxspeed_kmh": 60}),
			_osm_road(12, "tertiary", [[100, 0, 12], [100, 0, 100]], [1003, 6], {"maxspeed_kmh": 60, "lanes": {"forward": "x"}}),
		],
		"paths": [], "intersections": [{"id": 5, "signals": false}], "points": [],
	}
	var o := RoadGraphOsm.new()
	o.add_chunk(chunk_a)
	o.add_chunk(chunk_b)
	var g := o.build()
	var st := RoadGraphStats.analyse(g)
	check("OSM (synthetic): dirty records are tolerated", g != null and int(o.stats.duplicates) == 1 and int(o.stats.skipped) >= 1 and st.car_lanes > 0, str(o.stats))
	# stitched across the border: a route from the far west to the far east exists
	var west := -1
	var east := -1
	var school := false
	var ring_cw := 0
	var ring_n := 0
	for e: int in g.edge_count():
		var f := g.edge_flags(e)
		if not (f & RoadGraph.EF_CAR_OK) or (f & RoadGraph.EF_JUNCTION):
			continue
		var p := g.sample(e, g.edge_length(e) * 0.5)
		var d := g.sample_dir(e, g.edge_length(e) * 0.5)
		if p.x < -120.0 and d.x > 0.9:
			west = e
		if p.x > 150.0 and d.x > 0.9:
			east = e
		if absf(g.edge_speed_limit(e) - 40.0 / 3.6) < 0.01:
			school = true
		if f & RoadGraph.EF_ROUNDABOUT:
			ring_n += 1
			if (p.x - 100.0) * d.z - p.z * d.x > 0.0:
				ring_cw += 1
	var route := g.find_path(west, east, RoadGraph.MASK_CAR) if west >= 0 and east >= 0 else PackedInt32Array()
	var through_ring := false
	for e: int in route:
		if g.edge_flags(e) & RoadGraph.EF_ROUNDABOUT:
			through_ring = true
	check("OSM (synthetic): chunk borders stitch; the route crosses the border and the roundabout", not route.is_empty() and through_ring, "%d edges" % route.size())
	check("OSM (synthetic): roundabout ring is one-way clockwise, tagged EF_ROUNDABOUT", ring_n >= 3 and ring_cw == ring_n, "%d ring lanes" % ring_n)
	check("OSM (synthetic): tagged speed limits are kept (40 km/h zone)", school)
	check("OSM (synthetic): culs-de-sac get U-turn connectors, no car is stranded", st.uturn_dead_ends >= 1 and st.sinks == 0 and is_equal_approx(st.largest_scc_share, 1.0),
			"%d U-turns, %d sinks, largest SCC %.2f" % [st.uturn_dead_ends, st.sinks, st.largest_scc_share])
	check("OSM (synthetic): a footway crossing a road becomes a crossing edge", st.by_kind[RoadGraph.KIND_CROSSING] > 0 and st.by_kind[RoadGraph.KIND_FOOTPATH] > 0)
	_test_left_hand(g, "OSM synthetic")


func _test_osm_sample() -> void:
	var dir := ProjectSettings.globalize_path(SAMPLE_DIR)
	if not DirAccess.dir_exists_absolute(dir) or DirAccess.get_files_at(dir).is_empty():
		skip("OSM sample (Sydney CBD chunks)", "%s not present" % dir)
	else:
		_osm_report("Sydney CBD sample", dir)
	var oran := ProjectSettings.globalize_path(ORAN_DIR)
	var found := ""
	for cand: String in [oran.path_join("chunks"), oran.path_join("map_data/chunks"), oran]:
		if DirAccess.dir_exists_absolute(cand):
			for f: String in DirAccess.get_files_at(cand):
				if f.begins_with("chunk_") and f.ends_with(".json"):
					found = cand
					break
		if found != "":
			break
	if found == "":
		skip("OSM Oran Park", "no chunk_*.json under %s yet" % oran)
	else:
		_osm_report("Oran Park", found)


func _osm_report(label: String, dir: String) -> void:
	var mem0 := OS.get_static_memory_usage()
	var t0 := Time.get_ticks_usec()
	var o := RoadGraphOsm.new()
	var files := DirAccess.get_files_at(dir)
	for f: String in files:
		if f.begins_with("chunk_") and f.ends_with(".json"):
			o.add_chunk_file(dir.path_join(f))
	var t1 := Time.get_ticks_usec()
	var g := o.build()
	var t2 := Time.get_ticks_usec()
	var mem1 := OS.get_static_memory_usage()
	var st := RoadGraphStats.analyse(g)
	print("      %s: %d chunks, %d roads, %d paths -> %d nodes, %d edges; %d car lanes (%.1f lane-km, avg %.1f m, %d shorter than 8 m), %d connectors, %d signalised junctions of %d, %d roundabout lanes" % [
			label, o.stats.chunks, o.stats.roads, o.stats.paths, st.nodes, st.edges, st.car_lanes, st.car_lane_km, st.avg_car_lane_m, st.short_car_lanes, st.connectors, st.signals, int(o.builder.stats.junctions), st.roundabout_lanes])
	print("      %s: largest SCC %.1f %% of car lanes (%.1f %% by length), %d SCCs, %d sink lanes, %d source lanes, %d dead-end U-turns; JSON parse %.0f ms, build %.0f ms, +%.1f MiB static memory (graph + builder)" % [
			label, st.largest_scc_share * 100.0, st.largest_scc_share_len * 100.0, st.scc_count, st.sinks, st.sources, st.uturn_dead_ends, (t1 - t0) / 1000.0, (t2 - t1) / 1000.0, (mem1 - mem0) / 1048576.0])
	check("%s: loads into a usable lane graph" % label, st.car_lanes > 100 and st.largest_scc_share > 0.6 and st.by_kind[RoadGraph.KIND_FOOTPATH] + st.by_kind[RoadGraph.KIND_TRAIL] > 0,
			"largest SCC %.0f %%" % (st.largest_scc_share * 100.0))
	_test_left_hand(g, label)
	var load_ms := _test_cache(g, label.to_snake_case().replace(" ", "_"))
	print("      %s: cache load %.0f ms vs JSON parse + build %.0f ms" % [label, load_ms, (t2 - t0) / 1000.0])
	# every car lane must be usable by the agent: nearest_edge works at its middle
	var bad := 0
	for e: int in g.edge_count():
		if (g.edge_flags(e) & RoadGraph.EF_CAR_OK) and g.edge_length(e) > 1.0:
			var p := g.sample(e, g.edge_length(e) * 0.5)
			if not g.nearest_edge_fast(p, RoadGraph.MASK_CAR, 5.0) or g.near_dist > 0.05:
				bad += 1
	check("%s: every car lane is found by the spatial index" % label, bad == 0, "%d not found" % bad)


# ------------------------------------------------------- collision tracer ----

func _quad(t: PackedVector3Array, x0: float, z0: float, x1: float, z1: float) -> void:
	for p: Vector3 in [Vector3(x0, 0, z0), Vector3(x1, 0, z1), Vector3(x1, 0, z0), Vector3(x0, 0, z0), Vector3(x0, 0, z1), Vector3(x1, 0, z1)]:
		t.append(p)


func _test_collision_tool() -> void:
	# a 14 m wide avenue along X crossed by a 7 m street along Z, plus a 3 m alley
	var tris := PackedVector3Array()
	_quad(tris, -80, -7, 80, 7)
	_quad(tris, 16.5, -60, 23.5, 60)
	_quad(tris, -51.5, 7, -48.5, 50)
	var tool := RoadGraphFromCollision.new()
	tool.cell = 0.5
	var t0 := Time.get_ticks_usec()
	var hints := tool.trace(tris)
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	var roads: Array = hints.roads
	var avenue := 0
	var street := 0
	var alley := 0
	var worst_centre := 0.0
	var avenue_len := 0.0
	for r: Dictionary in roads:
		var pts: Array = r.points
		var w: float = r.width_measured
		var length := 0.0
		for i: int in range(1, pts.size()):
			length += Vector2(pts[i][0] - pts[i - 1][0], pts[i][2] - pts[i - 1][2]).length()
		if absf(w - 14.0) < 1.5:
			avenue += 1
			avenue_len += length
			if int(r.get("lanes_fwd", 0)) + int(r.get("lanes_back", 0)) != 4:
				avenue += 100
			for p: Array in pts:
				if absf(float(p[0])) < 70.0 and absf(float(p[0]) - 20.0) > 12.0 and absf(float(p[0]) + 50.0) > 6.0:
					worst_centre = maxf(worst_centre, absf(float(p[2])))
		elif absf(w - 7.0) < 1.5:
			street += 1
			if int(r.get("lanes_fwd", 0)) + int(r.get("lanes_back", 0)) != 2:
				street += 100
			for p: Array in pts:
				if absf(float(p[2])) > 14.0 and absf(float(p[2])) < 50.0:
					worst_centre = maxf(worst_centre, absf(float(p[0]) - 20.0))
		elif w < 5.0 and str(r.get("kind", "")) == "laneway":
			alley += 1
	check("collision tracer: synthetic mesh -> avenue (4 lanes), street (2 lanes) and a non-car alley", avenue >= 1 and avenue < 100 and street >= 2 and street < 100 and alley == 1,
			"%d polylines in %.0f ms: avenue pieces %d (%.0f m), street pieces %d, alleys %d" % [roads.size(), ms, avenue, avenue_len, street, alley])
	check("collision tracer: centre-lines within one cell away from junction mouths", worst_centre <= tool.cell + 0.01, "worst %.2f m" % worst_centre)
	var g := RoadGraphHints.new().build(hints)
	var st := RoadGraphStats.analyse(g)
	check("collision tracer: output feeds RoadGraphHints and gives a connected car network", st.car_lanes >= 6 and st.largest_scc_share > 0.99 and st.sinks == 0,
			"%d car lanes, %d connectors, largest SCC %.2f" % [st.car_lanes, st.connectors, st.largest_scc_share])
	_test_left_hand(g, "traced")

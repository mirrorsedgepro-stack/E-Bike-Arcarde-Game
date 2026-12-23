extends Node
## Soak runs: the real game stack (main menu, loading screen, map launcher,
## MapGameplay, LivingWorld) kept busy for a long time while memory, node
## counts and frame times are sampled. Started by tests/soak_test.gd (a
## main-loop script cannot name the autoloads), driven by tests/soak_test.sh.
##
##   --soak=ride   --soak-map=<id> --soak-seconds=N     ride the streets for N seconds of wall time
##   --soak=switch --soak-maps=a,b --soak-loops=N       map a -> map b -> a ... N switches (MapSwitch)
##   --soak=menu   --soak-map=<id> --soak-loops=N       main menu -> ride -> main menu, N times
##   --soak-out=/abs/file.json   --soak-sample=S (seconds between samples, default 10)
##   --soak-dwell=S (seconds ridden per loop in switch / menu mode, default 12)
##
## The rider is scripted through bike.set_input() (this is a soak, not an input
## test: tests/e2e_play.sh covers input): it follows the lane graph where the
## map has one and rides circles where it has not, resets itself when it is
## down or stuck, and pulls a wheelie now and then.
##
## One line per sample: "SOAK t=... rss=... nodes=... orphans=...", a JSON
## file with every sample, and the verdict "SOAK TEST: PASS|FAIL (...)".
## Limits (generous; the report carries the numbers): see _verdict().

const P := preload("res://net/net_protocol.gd")

var mode := "ride"
var map_id := "testbed"
var maps := PackedStringArray()
var seconds := 60.0
var loops := 3
var out_path := ""
var sample_every := 10.0
var dwell := 12.0

var _samples: Array = []
var _loop_samples: Array = []
var _frame_ms := PackedFloat32Array()
var _last_usec := 0
var _t0 := 0
var _next_sample := 0.0
var _session: Node                 # MapSession, or the Testbed scene (same members used here)
var _was_down := false
var _bad := {}                       # lanes that led to a dead end: avoided from then on
var _dead_ends := 0
var _bike: EBikeBody3D
var _graph: RoadGraph
var _living: Node
var _edge := -1
var _junctions := 0
var _stuck_t := 0.0
var _down_t := 0.0
var _resets := 0
var _crashes := 0
var _dist := 0.0
var _last_pos := Vector3.ZERO
var _failures: PackedStringArray = []
var _loads := PackedFloat32Array()
var _done := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--soak="):
			mode = arg.get_slice("=", 1)
		elif arg.begins_with("--soak-map="):
			map_id = arg.get_slice("=", 1)
		elif arg.begins_with("--soak-maps="):
			maps = arg.get_slice("=", 1).split(",", false)
		elif arg.begins_with("--soak-seconds="):
			seconds = float(arg.get_slice("=", 1))
		elif arg.begins_with("--soak-loops="):
			loops = int(arg.get_slice("=", 1))
		elif arg.begins_with("--soak-out="):
			out_path = arg.get_slice("=", 1)
		elif arg.begins_with("--soak-sample="):
			sample_every = float(arg.get_slice("=", 1))
		elif arg.begins_with("--soak-dwell="):
			dwell = float(arg.get_slice("=", 1))
	if maps.is_empty():
		maps = PackedStringArray([map_id])
	_t0 = Time.get_ticks_msec()
	_last_usec = Time.get_ticks_usec()
	_run.call_deferred()


func _now() -> float:
	return (Time.get_ticks_msec() - _t0) / 1000.0


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	_frame_ms.append((now - _last_usec) / 1000.0)
	_last_usec = now


static func rss_mib() -> float:
	# /proc files report length 0: read a fixed block.
	var f := FileAccess.open("/proc/self/statm", FileAccess.READ)
	if f == null:
		return OS.get_static_memory_usage() / 1048576.0
	var parts := f.get_buffer(256).get_string_from_ascii().split(" ", false)
	return float(parts[1]) * 4096.0 / 1048576.0 if parts.size() > 1 else 0.0


func _sample(label: String) -> Dictionary:
	var ft := _frame_ms.duplicate()
	_frame_ms.clear()
	ft.sort()
	var n := ft.size()
	var sum := 0.0
	for v: float in ft:
		sum += v
	var s := {
		"t": snappedf(_now(), 0.1), "label": label,
		"rss_mib": snappedf(rss_mib(), 0.1),
		"static_mib": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1),
		"video_mib": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1),
		"texture_mib": snappedf(Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED) / 1048576.0, 0.1),
		"buffer_mib": snappedf(Performance.get_monitor(Performance.RENDER_BUFFER_MEM_USED) / 1048576.0, 0.1),
		"objects": int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		"resources": int(Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT)),
		"nodes": int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)),
		"orphans": int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT)),
		"physics_active": int(Performance.get_monitor(Performance.PHYSICS_3D_ACTIVE_OBJECTS)),
		"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		"frames": n,
		"frame_ms_avg": snappedf(sum / n, 0.01) if n > 0 else 0.0,
		"frame_ms_p50": snappedf(ft[n / 2], 0.01) if n > 0 else 0.0,
		"frame_ms_p99": snappedf(ft[mini(n - 1, int(n * 0.99))], 0.01) if n > 0 else 0.0,
		"frame_ms_max": snappedf(ft[n - 1], 0.01) if n > 0 else 0.0,
		"dist_m": snappedf(_dist, 1.0), "resets": _resets, "crashes": _crashes,
	}
	print("SOAK t=%7.1f %-12s rss=%7.1f static=%7.1f video=%7.1f objects=%6d nodes=%6d orphans=%4d frame avg=%.2f p99=%.2f max=%.1f ms dist=%.0f resets=%d" % [s.t, label,
			s.rss_mib, s.static_mib, s.video_mib, s.objects, s.nodes, s.orphans, s.frame_ms_avg, s.frame_ms_p99, s.frame_ms_max, _dist, _resets])
	return s


# ------------------------------------------------------------------ world ---

func _find_session() -> bool:
	if _session != null and is_instance_valid(_session):
		return true
	_session = null
	for n: Node in get_tree().get_nodes_in_group(&"map_session"):
		if n.get(&"bike") != null and n.has_method(&"reset_bike"):
			_session = n
	if _session == null:
		return false
	_bike = _session.get(&"bike")
	var gameplay := _session.get_node_or_null(^"Gameplay")
	_living = gameplay.get(&"living") if gameplay != null else null
	_graph = null
	if _living != null and _living.get(&"data") != null:
		_graph = _living.get(&"data").graph
	_edge = -1
	_last_pos = _bike.global_position
	var rider: Variant = _session.get(&"rider_input")
	if rider != null:
		rider.enabled = false
	return true


func _wait_session(id: String, limit := 180.0) -> bool:
	var w0 := Time.get_ticks_msec()
	var old := _session.get_instance_id() if _session != null and is_instance_valid(_session) else 0
	_session = null
	while (Time.get_ticks_msec() - w0) / 1000.0 < limit:
		await get_tree().process_frame
		if _find_session() and _session.get_instance_id() != old and get_tree().root.get_node_or_null(^"LoadingScreen") == null \
				and _session_map() == id:
			_loads.append((Time.get_ticks_msec() - w0) / 1000.0)
			return true
		_session = null
	_failures.append("map %s did not come up within %.0f s" % [id, limit])
	return false


func _session_map() -> String:
	var def: Variant = _session.get(&"map_def")
	return String(def.id) if def != null else "testbed"


func _wait_menu(limit := 60.0) -> bool:
	var w0 := Time.get_ticks_msec()
	while (Time.get_ticks_msec() - w0) / 1000.0 < limit:
		await get_tree().process_frame
		var scene := get_tree().current_scene
		if scene is MainMenu and (scene as MainMenu).home != null and (scene as MainMenu).home.is_open():
			return true
	_failures.append("the main menu did not come up within %.0f s" % limit)
	return false


# ------------------------------------------------------------------- rider ---

func _is_connector(e: int) -> bool:
	return _graph.edge_turn(e) != RoadGraph.TURN_NONE


func _put_back() -> void:
	_resets += 1
	_stuck_t = 0.0
	_down_t = 0.0
	if _graph != null and _graph.nearest_edge_fast(_bike.global_position, RoadGraph.MASK_ROAD, 60.0, true):
		var e := _graph.near_edge
		_graph.project_on_edge(e, _bike.global_position)
		var s := minf(_graph.near_s + 6.0, _graph.edge_length(e) - 1.0)
		var ground := _graph.sample(e, s)
		ground.y = _session.call(&"ground_height", ground + Vector3.UP * 2.0, ground.y)
		_edge = e
		_session.call(&"reset_bike", _session.call(&"_spawn_on_ground", Transform3D(Basis.looking_at(_graph.sample_dir(e, s), Vector3.UP), ground)))
	else:
		_session.call(&"reset_bike", _session.get(&"spawn_transform"))


func _ride_step(delta: float) -> void:
	if not _find_session():
		return
	var t: Dictionary = _bike.get_telemetry()
	var pos := _bike.global_position
	var step := pos.distance_to(_last_pos)
	if step < 3.0:
		_dist += step
	_last_pos = pos
	var speed: float = t.speed
	var down := bool(t.crashed) or absf(float(t.lean_angle)) > 1.2
	if down and not _was_down:
		_crashes += 1
	_was_down = down
	if down:
		_down_t += delta
		_bike.set_input(0.0, 0.0, 0.0, 0.0)
		if _down_t > 2.0:
			_put_back()
		return
	_down_t = 0.0
	var steer := 0.0
	var want := 9.0
	if _graph == null:
		# No lanes (testbed, venues): a wide circle around the spawn.
		var c: Vector3 = (_session.get(&"spawn_transform") as Transform3D).origin
		var to := pos - c
		to.y = 0.0
		var r := to.length()
		var tangent := Vector3(-to.z, 0.0, to.x).normalized() if r > 1.0 else Vector3.FORWARD
		var aim := c + (to.normalized() * 26.0 if r > 1.0 else Vector3(26, 0, 0)) + tangent * 10.0
		steer = _steer_to(aim)
		want = 8.0
	else:
		if _edge < 0:
			if not _graph.nearest_edge_fast(pos, RoadGraph.MASK_ROAD, 60.0, true):
				_bike.set_input(0.0, 0.0, 0.5, 0.5)
				_stuck_t += delta
				if _stuck_t > 4.0:
					_put_back()
				return
			_edge = _graph.near_edge
		_graph.project_on_edge(_edge, pos)
		var s := _graph.near_s
		var length := _graph.edge_length(_edge)
		if s >= length - 0.8:
			var nxt := _next_edge(_edge)
			if nxt < 0:
				# Dead end: remember the lane, start again from the spawn and take another way.
				_bad[_edge] = true
				_dead_ends += 1
				_resets += 1
				_edge = -1
				_session.call(&"reset_bike", _session.get(&"spawn_transform"))
				return
			if _is_connector(nxt) and not _is_connector(_edge):
				_junctions += 1
			_edge = nxt
			s = 0.0
			length = _graph.edge_length(_edge)
		var on := _graph.sample(_edge, s)
		if Vector2(on.x - pos.x, on.z - pos.z).length() > 14.0:
			_edge = -1
			return
		var look := clampf(speed * 0.7, 3.5, 10.0)
		var aim_e := _edge
		var aim_s := s + look
		if aim_s > length:
			var n2 := _next_edge(_edge)
			if n2 >= 0:
				aim_s = minf(aim_s - length, _graph.edge_length(n2))
				aim_e = n2
			else:
				aim_s = length
		steer = _steer_to(_graph.sample(aim_e, aim_s))
		if _is_connector(_edge) or _is_connector(aim_e):
			want = 6.0
		want *= clampf(1.0 - absf(steer) * 0.6, 0.45, 1.0)
		var gap := _obstacle_ahead(pos)
		if gap < 16.0:
			want = minf(want, maxf(0.0, (gap - 4.0) * 0.8))
	var throttle := clampf((want - speed) * 0.4 + 0.08, 0.0, 0.8) if want > 0.3 else 0.0
	var brake := clampf((speed - want - 0.5) * 0.25, 0.0, 0.5)
	# A wheelie pull every 40 s keeps the stunt, rider and scoring code busy.
	var body := -1.0 if fposmod(_now(), 40.0) < 1.6 and absf(steer) < 0.2 else 0.0
	_bike.set_input(steer, 1.0 if body < 0.0 else throttle, brake, brake, 0.0, body, 0.0)
	if speed < 0.6:
		_stuck_t += delta
		if _stuck_t > 20.0:
			_put_back()
	else:
		_stuck_t = 0.0


func _steer_to(aim: Vector3) -> float:
	var fwd := -_bike.global_transform.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var to := aim - _bike.global_position
	to.y = 0.0
	var d := to.normalized()
	var right := Vector3(-d.z, 0.0, d.x)
	return clampf(-atan2(fwd.dot(right), fwd.dot(d)) * 1.1, -0.5, 0.5)


func _next_edge(e: int) -> int:
	var outs := _graph.out_edges(_graph.edge_to(e))
	var dir := _graph.sample_dir(e, _graph.edge_length(e))
	var best := -1
	var best_dot := -2.0
	for o: int in outs:
		if _graph.edge_kind(o) != RoadGraph.KIND_ROAD or _bad.has(o):
			continue
		var d := _graph.sample_dir(o, _graph.edge_length(o)).dot(dir)
		if (_junctions % 4) == 3 and outs.size() > 1:
			d = -absf(d)
		if d > best_dot:
			best_dot = d
			best = o
	if best < 0 and not outs.is_empty():
		_bad[e] = true          # every way on from here ends: do not come this way again
	return best


func _obstacle_ahead(pos: Vector3) -> float:
	var best := 99.0
	var presenter: Variant = _living.get(&"presenter") if _living != null else null
	if presenter == null or presenter.get(&"view") == null:
		return best
	var fwd := -_bike.global_transform.basis.z
	var npcs: Dictionary = presenter.view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or p.npc_type == P.NPC_POLICE_HELI:
			continue
		var rel := p.position - pos
		var along := rel.dot(fwd)
		if along < 0.5 or along > 18.0:
			continue
		if absf(rel.x * fwd.z - rel.z * fwd.x) < 1.9:
			best = minf(best, along - 2.6)
	return best


## Rides for `duration` seconds of wall time, sampling every `sample_every`.
func _ride_for(duration: float, label: String, keep: Array) -> void:
	var end := _now() + duration
	if _next_sample < _now():
		_next_sample = _now() + sample_every
	while _now() < end:
		await get_tree().physics_frame
		_ride_step(1.0 / Engine.physics_ticks_per_second)
		if _now() >= _next_sample:
			_next_sample += sample_every
			keep.append(_sample(label))


# --------------------------------------------------------------------- run ---

func _run() -> void:
	print("SOAK start: mode %s, maps %s, %.0f s / %d loops, display %s" % [mode, maps, seconds, loops, DisplayServer.get_name()])
	Shell.boot_handled = true
	for id: String in maps:
		if not MapSwitch.is_installed(StringName(id)):
			print("SKIP: map '%s' is not installed on this machine" % id)
			print("SOAK TEST: SKIPPED")
			get_tree().quit(0)
			return
	match mode:
		"ride":
			if Shell.launch_map(get_tree(), StringName(maps[0])) and await _wait_session(maps[0]):
				_samples.append(_sample("loaded"))
				await _ride_for(seconds, "ride", _samples)
		"switch":
			if Shell.launch_map(get_tree(), StringName(maps[0])) and await _wait_session(maps[0]):
				await _ride_for(dwell, "warm", _samples)
				_loop_samples.append(_sample("loop 0"))
				for i: int in loops:
					var id := maps[(i + 1) % maps.size()]
					if not MapSwitch.switch_to(get_tree(), StringName(id)) or not await _wait_session(id):
						_failures.append("switch %d to %s failed" % [i + 1, id])
						break
					await _ride_for(dwell, "ride " + id, _samples)
					_loop_samples.append(_sample("loop %d" % (i + 1)))
		"menu":
			get_tree().change_scene_to_file(Shell.MAIN_MENU_SCENE)
			if await _wait_menu():
				for f: int in 60:
					await get_tree().process_frame
				_loop_samples.append(_sample("menu 0"))
				for i: int in loops:
					if not Shell.launch_map(get_tree(), StringName(maps[i % maps.size()])) or not await _wait_session(maps[i % maps.size()]):
						_failures.append("launch %d failed" % (i + 1))
						break
					await _ride_for(dwell, "ride", _samples)
					Shell.return_to_menu(get_tree())
					if not await _wait_menu():
						break
					for f: int in 90:
						await get_tree().process_frame
					_loop_samples.append(_sample("menu %d" % (i + 1)))
		_:
			_failures.append("unknown mode " + mode)
	_verdict()


static func _median_slope(samples: Array, key: String) -> float:
	var slopes: Array = []
	for i: int in samples.size():
		for j: int in range(i + 1, samples.size()):
			slopes.append((float(samples[j][key]) - float(samples[i][key])) / float(j - i))
	return _median(slopes)


static func _median(values: Array) -> float:
	if values.is_empty():
		return 0.0
	var v := values.duplicate()
	v.sort()
	return float(v[v.size() / 2])


func _verdict() -> void:
	var report := {"mode": mode, "maps": Array(maps), "seconds": snappedf(_now(), 0.1), "display": DisplayServer.get_name(),
			"samples": _samples, "loop_samples": _loop_samples, "resets": _resets, "crashes": _crashes, "dead_ends": _dead_ends, "distance_m": snappedf(_dist, 1.0),
			"load_s": Array(_loads)}
	var notes := PackedStringArray()
	# Leaks show as growth after the warm-up: compare the second fifth with the last fifth.
	var series: Array = _loop_samples if mode != "ride" else _samples
	if mode != "ride" and _loop_samples.size() >= 4:
		# Loops: compare like with like - the samples taken on the same map as the last one,
		# leaving out the first (caches fill once).
		var same: Array = []
		var step := maxi(1, maps.size()) if mode == "switch" else 1
		var distinct := {}
		for m: String in maps:
			distinct[m] = true
		if distinct.size() == 1:
			step = 1                      # the same map every time: every sample compares
		var i := _loop_samples.size() - 1
		while i >= 1:
			same.push_front(_loop_samples[i])
			i -= step
		if same.size() >= 3:
			var first: Dictionary = same[0]
			var last: Dictionary = same[same.size() - 1]
			var cycles := float(same.size() - 1)
			var per := {}
			for key: String in ["rss_mib", "static_mib", "video_mib", "objects", "resources", "nodes", "orphans"]:
				per[key] = snappedf((float(last[key]) - float(first[key])) / cycles, 0.01)
			# Node and object counts of a living map move by +/- 100 with the NPCs in sight at
			# the moment of the sample (10,377 - 10,577 nodes over seven loads of Oran Park, no
			# trend): first-to-last of two or three samples is noise. Their growth is the
			# median slope over all pairs of samples (Theil-Sen) instead.
			for key: String in ["objects", "nodes", "orphans"]:
				per[key] = snappedf(_median_slope(same, key), 0.01)
			report["per_cycle"] = per
			report["cycles_compared"] = int(cycles)
			notes.append("per %s (same map, %d compared): rss %+.1f MiB, static %+.1f MiB, video %+.1f MiB, objects %+.0f, nodes %+.0f, orphans %+.0f; load %.1f s first, %.1f s last" % [
					"round trip" if step > 1 else "loop", int(cycles), float(per.rss_mib), float(per.static_mib), float(per.video_mib), float(per.objects), float(per.nodes), float(per.orphans),
					float(_loads[0]) if not _loads.is_empty() else 0.0, float(_loads[_loads.size() - 1]) if not _loads.is_empty() else 0.0])
			# RSS is judged on the heaviest map of a switch run. The allocator keeps freed
			# memory (glibc arenas do not shrink below their high-water mark), so after a
			# big map the RSS of a small one creeps up to the big one's level without
			# anything being held: Tokyo after Oran Park read +27 MiB per round trip while
			# engine memory was flat and Oran Park's own samples grew by 8. Engine memory
			# (exact) is compared on the last map as before and is checked first.
			var rss_per := float(per.rss_mib)
			if step > 1:
				var heavy_mean := -1.0
				for off: int in step:
					var part: Array = []
					var k := _loop_samples.size() - 1 - off
					while k >= 1:
						part.push_front(_loop_samples[k])
						k -= step
					if part.size() < 3:
						continue
					var mean := 0.0
					for smp: Dictionary in part:
						mean += float(smp.rss_mib) / part.size()
					if mean > heavy_mean:
						heavy_mean = mean
						rss_per = (float(part[part.size() - 1].rss_mib) - float(part[0].rss_mib)) / float(part.size() - 1)
				report["rss_mib_per_cycle_heaviest_map"] = snappedf(rss_per, 0.01)
				notes.append("rss on the heaviest map %+.1f MiB per round trip" % rss_per)
			if float(per.static_mib) > 8.0:
				_failures.append("engine memory grows %.1f MiB per %s (RSS %+.1f MiB)" % [float(per.static_mib), "map round trip" if step > 1 else "loop", float(per.rss_mib)])
			elif rss_per > 25.0:
				_failures.append("RSS grows %.1f MiB per loop" % rss_per)
			if float(per.nodes) > 20.0:
				_failures.append("node count grows %.0f per loop" % float(per.nodes))
			if float(per.orphans) > 5.0:
				_failures.append("orphan nodes grow %.0f per loop" % float(per.orphans))
			if float(per.objects) > 50.0:
				notes.append("objects grow %.0f per loop" % float(per.objects))
	elif series.size() >= 5:
		var n := series.size()
		var early: Array = series.slice(maxi(1, n / 5), maxi(2, 2 * n / 5))
		var late: Array = series.slice(n - maxi(1, n / 5))
		var drift := {}
		for key: String in ["rss_mib", "static_mib", "video_mib", "objects", "resources", "nodes", "orphans", "frame_ms_avg", "frame_ms_p99"]:
			var a := _median(early.map(func(s: Dictionary) -> float: return float(s[key])))
			var b := _median(late.map(func(s: Dictionary) -> float: return float(s[key])))
			drift[key] = {"early": snappedf(a, 0.01), "late": snappedf(b, 0.01), "delta": snappedf(b - a, 0.01)}
		report["drift"] = drift
		var minutes := maxf((float(series[n - 1].t) - float(series[maxi(1, n / 5)].t)) / 60.0, 0.1)
		report["rss_mib_per_min"] = snappedf(float(drift.rss_mib.delta) / minutes, 0.01)
		notes.append("rss %+.1f MiB (%.2f MiB/min), static %+.1f MiB, video %+.1f MiB, nodes %+d, orphans %+d, objects %+d, frame avg %.2f -> %.2f ms" % [
				float(drift.rss_mib.delta), float(report.rss_mib_per_min), float(drift.static_mib.delta), float(drift.video_mib.delta),
				int(drift.nodes.delta), int(drift.orphans.delta), int(drift.objects.delta), float(drift.frame_ms_avg.early), float(drift.frame_ms_avg.late)])
		# Limits. A ride streams the world in and out, so memory may move; steady growth is the failure.
		if mode == "ride":
			if float(report.rss_mib_per_min) > 6.0 and float(drift.rss_mib.delta) > 120.0:
				_failures.append("RSS grows %.1f MiB/min (%+.0f MiB)" % [float(report.rss_mib_per_min), float(drift.rss_mib.delta)])
			if float(drift.nodes.delta) > 4000.0:
				_failures.append("node count grew by %d" % int(drift.nodes.delta))
		if float(drift.orphans.delta) > 200.0:
			_failures.append("orphan nodes grew by %d" % int(drift.orphans.delta))
		if float(drift.frame_ms_avg.early) > 0.0 and float(drift.frame_ms_avg.late) > float(drift.frame_ms_avg.early) * 1.5 + 1.0:
			_failures.append("frame time drifts up: %.2f -> %.2f ms" % [float(drift.frame_ms_avg.early), float(drift.frame_ms_avg.late)])
	elif _failures.is_empty() and mode != "ride":
		_failures.append("too few samples (%d)" % series.size())
	if mode == "ride" and _dist < seconds * 2.0:
		_failures.append("the rider covered only %.0f m in %.0f s (%d resets): not a real ride" % [_dist, seconds, _resets])
	report["failures"] = Array(_failures)
	report["notes"] = Array(notes)
	if not out_path.is_empty():
		DirAccess.make_dir_recursive_absolute(out_path.get_base_dir())
		var f := FileAccess.open(out_path, FileAccess.WRITE)
		if f != null:
			f.store_string(JSON.stringify(report, " "))
			f.close()
	for line: String in _failures:
		print("FAIL: " + line)
	print("SOAK TEST: %s (%s, %s, %.0f s, %d samples, %.0f m, %d resets, %d crashes; %s)" % ["PASS" if _failures.is_empty() else "FAIL", mode, ",".join(maps), _now(),
			_samples.size() + _loop_samples.size(), _dist, _resets, _crashes, "; ".join(notes)])
	_done = true
	get_tree().quit(0 if _failures.is_empty() else 1)

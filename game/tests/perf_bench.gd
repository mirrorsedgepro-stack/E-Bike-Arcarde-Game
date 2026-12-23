extends Node
## Repeatable frame-time benchmark (docs/PERFORMANCE.md). One scenario per
## process; scripts/perf_bench.sh runs all of them three times in a private
## virtual compositor and writes build/perf/latest.json.
##
##   godot --path game --resolution 1920x1080 --disable-vsync res://tests/perf_bench.tscn -- \
##         --scenario=tokyo_dusk_pursuit [--seconds=20] [--warm=8] [--out=FILE.json]
##         [--quality=low|minipc|balanced|high] [--scale=0.77] [--sim-thread=on|off]
##         [--max-p99=MS] [--max-avg=MS] [--max-sim-main=MS]        thresholds: exit 1 when exceeded
##         [--legacy]    A/B: the paths from before the performance pass that are still in the
##                       code - masked terrain cells, combined building GLBs for streamed chunks;
##                       add --sim-thread=off for the inline sim tick (perf_bench.sh --legacy does)
##         [--probe]     instead of sampling: switch the processing of every script off in turn
##                       (0.6 s each) and print what the physics tick and the frame gain - the
##                       "top offenders" list. Best headless (no GPU noise) on a quiet machine.
##
## Scenarios (the full game stack: MapSession + MapGameplay + LivingWorld, HUD on):
##   tokyo_day           living Tokyo at midday, a 40 km/h ride along the lanes (offences off)
##   tokyo_dusk_pursuit  the same ride at dusk with a 3-star pursuit kept alive
##   oran_town           Oran Park town centre (rails loaded), a 40 km/h ride
##   oran_flight         Oran Park, a 110 km/h flight over four chunk borders
##
## The "ride" is on rails: the bike body is frozen and moved along a lane path
## computed once from the road graph (same path every run), a fixed camera
## rig follows it. That keeps runs comparable; the bike's own physics step is
## therefore not part of the numbers (it is 0.1 - 0.2 ms).
##
## Works headless too (`godot --headless ...`): no rendering, the "frame" is
## one main-loop iteration (scripts, physics, streaming, sim hand-off). That
## is the CPU-only variant for CI; use generous thresholds.
##
## Prints one `PERF {json}` line and SKIP + exit 0 when the map is not installed.

const P := preload("res://net/net_protocol.gd")
const RIDE_SPEED := 40.0 / 3.6
const FLY_SPEED := 110.0 / 3.6
const FLY_FROM := Vector3(-150.0, 0.0, 420.0)
const FLY_TO := Vector3(2100.0, 0.0, 1588.0)       # 2.54 km: borders at x = 0, 1000, 2000 and z = 1000


class Probe extends Node3D:
	var linear_velocity := Vector3.ZERO


# Two of these bracket every other node's callbacks (lowest and highest
# priority): last - first = what all scripts and node callbacks of the tree
# cost in one frame's _process / one physics tick's _physics_process. The
# servers (Jolt step, rendering) are outside the bracket.
class Marker extends Node:
	var last := false
	var bench: Node

	func _init(p_bench: Node, p_last: bool) -> void:
		bench = p_bench
		last = p_last
		process_priority = 1000000 if p_last else -1000000
		process_physics_priority = process_priority

	func _process(_delta: float) -> void:
		bench.call(&"_mark", last, false)

	func _physics_process(_delta: float) -> void:
		bench.call(&"_mark", last, true)


var scenario := "tokyo_day"
var seconds := 20.0
var warm_s := 8.0
var out_path := ""
var limits := {}

var _session: MapSession
var _gameplay: MapGameplay
var _living: LivingWorld
var _cam: Camera3D
var _probe: Probe
var _headless := false

var _path := PackedVector3Array()
var _path_s := PackedFloat32Array()
var _ride_s := 0.0
var _ride_height := 0.0
var _riding := false
var _fly_s := -1.0
var _fly_dir := Vector3.ZERO
var _fly_len := 0.0

var _stage := 0                 ## 0 load, 1 warm, 2 arrive (pursuit), 3 sample, 4 done, 5 probe
var _t := 0.0
var _last_usec := 0
var _frames := PackedFloat32Array()
var _sim_main := PackedFloat32Array()
var _warm_frames := PackedFloat32Array()
var _start_frames := PackedFloat32Array()
var _hitches: Array[Dictionary] = []
var _gap_t := 0
var _gap_from_physics := false
var _gap_phys_ms := 0.0             ## longest physics-server step since the last sample
var _gap_render_ms := 0.0           ## last render + swap
var _last_proc_ms := 0.0            ## node callbacks of the last _process
var _last_phys_ms := 0.0            ## node callbacks of the physics ticks since the last sample
var _draw_sum := 0.0
var _draw_max := 0.0
var _prim_sum := 0.0
var _obj_sum := 0.0
var _gpu_sum := 0.0
var _vram_max := 0.0
var _heat_sum := 0.0
var _units_max := 0
var _heat_t := 0.0
var _borders := 0
var _chunk := Vector2i(-99, -99)
var _no_ground := 0
var _load_ms := 0
var _load0 := ""
var _probe_mode := false
var _legacy := false
var _shot := ""                     ## save the last frame as PNG (a look at what was measured)
var _npc_off := false               ## diagnostics: the sim runs, nothing of it is drawn
var _mark_t := [0, 0]               ## start of the current _process / _physics_process bracket, usec
var _mark_sum := [0.0, 0.0]         ## since the last _take_marks(): ms
var _mark_n := [0, 0]
var _proc_scripts := PackedFloat32Array()
var _phys_scripts := PackedFloat32Array()


func _ready() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--scenario="):
			scenario = arg.trim_prefix("--scenario=")
		elif arg.begins_with("--seconds="):
			seconds = arg.trim_prefix("--seconds=").to_float()
		elif arg.begins_with("--warm="):
			warm_s = arg.trim_prefix("--warm=").to_float()
		elif arg.begins_with("--out="):
			out_path = arg.trim_prefix("--out=")
		elif arg == "--legacy":
			_legacy = true
		elif arg.begins_with("--shot="):
			_shot = arg.trim_prefix("--shot=")
		elif arg == "--npc-off":
			_npc_off = true
		elif arg == "--probe":
			_probe_mode = true
		elif arg.begins_with("--max-"):
			var kv := arg.trim_prefix("--max-").split("=")
			if kv.size() == 2:
				limits[kv[0]] = kv[1].to_float()
	_headless = DisplayServer.get_name() == "headless"
	# Not inside _ready(): while the root is "busy setting up children" a deferred add_child to it
	# fails, and the blocking chunk load below flushes the deferred calls (the ragdoll prewarm of
	# the rider is one: it was lost and the load printed an engine error).
	_start.call_deferred()


func _start() -> void:
	_load0 = _loadavg()
	if not _headless:
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	get_node(^"/root/SaveGame").use_path("user://test_perf_bench.json")
	var map_id := &"tokyo" if scenario.begins_with("tokyo") else &"oran_park"
	var def := MapRegistry.get_map(map_id)
	if def == null or not def.playable:
		print("SKIP  perf_bench %s: map '%s' is not installed" % [scenario, map_id])
		get_tree().quit(0)
		return
	if _legacy:
		TerrainCells.native_provider = false       # masked terrain cells
	var t0 := Time.get_ticks_msec()
	def.sim["seed"] = 4242
	_session = def.instantiate() as MapSession
	_session.map_def = def
	if scenario == "tokyo_dusk_pursuit":
		_session.set(&"environment_preset", "dusk")
	_session.add_to_group(&"map_session")
	add_child(_session)
	if _legacy and _session.get(&"streamer") is ChunkStreamer:
		(_session.get(&"streamer") as ChunkStreamer).use_lod_split = false     # chunks streamed from now on
	_gameplay = MapGameplay.new()
	_gameplay.name = "Gameplay"
	_session.add_child(_gameplay)
	_living = _gameplay.living
	if scenario != "tokyo_dusk_pursuit" and _living != null:
		# The rail ride ignores lights and limits; without this the first heat and a
		# bust land in the sample (HUD first-use hitches, a reset). `in_venue` =
		# no offences are counted, the world itself is unchanged.
		_living.set(&"_grace_t", 1.0e9)
	_session.rider_input.enabled = false
	if _npc_off and _living != null and _living.presenter != null:
		_living.presenter.visible = false
	if _session.chase_camera != null:
		_session.chase_camera.set_process(false)
		_session.chase_camera.set_physics_process(false)
	_cam = Camera3D.new()
	_cam.far = 6000.0 if map_id == &"oran_park" else 1600.0
	_cam.fov = 70.0
	_cam.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	add_child(_cam)
	_cam.make_current()
	if map_id == &"oran_park" and _session.has_method(&"teleport_to"):
		_session.call(&"teleport_to", &"town")
	_load_ms = Time.get_ticks_msec() - t0
	if not _headless:
		RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	_setup_motion()
	if _headless:
		# Headless Godot sleeps 6.9 ms per frame (low_processor_usage_mode_sleep_usec,
		# used whenever no window can draw): frame times would all read 6.9 ms.
		OS.low_processor_usage_mode_sleep_usec = 0
	get_tree().root.add_child.call_deferred(Marker.new(self, false))
	get_tree().root.add_child.call_deferred(Marker.new(self, true))
	_last_usec = Time.get_ticks_usec()


func _mark(last: bool, physics: bool) -> void:
	var i := 1 if physics else 0
	var now := Time.get_ticks_usec()
	if not last:
		_mark_t[i] = now
		# What ran since the previous bracket closed is engine time: after a physics
		# bracket the physics server step (+ deferred calls), after a process bracket
		# rendering, buffer swap and the frame's deferred calls.
		if _gap_from_physics:
			_gap_phys_ms = maxf(_gap_phys_ms, (now - _gap_t) / 1000.0)
		elif _gap_t > 0:
			_gap_render_ms = (now - _gap_t) / 1000.0
		return
	_gap_t = now
	_gap_from_physics = physics
	var ms := (now - int(_mark_t[i])) / 1000.0
	_mark_sum[i] += ms
	_mark_n[i] += 1
	if physics:
		_last_phys_ms += ms
	else:
		_last_proc_ms = ms
	if _stage == 3:
		if physics:
			_phys_scripts.append(ms)
		else:
			_proc_scripts.append(ms)


# ----------------------------------------------------------------- motion ---

func _setup_motion() -> void:
	var bike := _session.bike
	if scenario == "oran_flight":
		bike.freeze = true
		_session.set_physics_process(false)        # no fall rescue for the parked bike
		_probe = Probe.new()
		add_child(_probe)
		_fly_dir = (FLY_TO - FLY_FROM).normalized()
		_fly_len = FLY_FROM.distance_to(FLY_TO)
		_probe.linear_velocity = _fly_dir * FLY_SPEED
		_place_probe(0.0)
		var streamer: ChunkStreamer = _session.get(&"streamer")
		streamer.target = _probe
		streamer.load_around_blocking(_probe.global_position)
		return
	var graph: RoadGraph = _living.data.graph if _living != null and _living.data != null else null
	if graph == null:
		return
	if _living.host != null:
		_living.host.sync()                        # the sim thread is idle until the next physics frame
	var start := bike.global_position
	if not graph.nearest_edge_fast(start, RoadGraph.MASK_ROAD, 400.0, true):
		return
	_build_path(graph, graph.near_edge, graph.near_s, RIDE_SPEED * (warm_s + seconds + 40.0))
	if _path.size() < 2:
		return
	_ride_height = start.y - _session.ground_height(start, start.y)
	bike.freeze = true
	_riding = true
	_place_bike(0.0)


# Lane polyline from (edge, s): straight on at junctions, a left turn at every
# third one (stays inside small maps), never the same choice by chance.
func _build_path(graph: RoadGraph, edge: int, s0: float, want_len: float) -> void:
	var total := 0.0
	var e := edge
	var s := s0
	var junctions := 0
	var guard := 0
	while total < want_len and guard < 4000:
		guard += 1
		var len := graph.edge_length(e)
		var step := 4.0
		while s < len:
			_push_point(graph.sample(e, s))
			s += step
		total += len - s0 if guard == 1 else len
		var outs := graph.out_edges(graph.edge_to(e))
		var pick := -1
		var want_turn := RoadGraph.TURN_LEFT if (junctions % 3) == 2 else RoadGraph.TURN_STRAIGHT
		for pass_i: int in 3:
			for o: int in outs:
				if (graph.edge_flags(o) & RoadGraph.EF_CAR_OK) == 0:
					continue
				var turn := graph.edge_turn(o)
				if pass_i == 0 and turn != want_turn and turn != RoadGraph.TURN_NONE:
					continue
				if pass_i == 1 and turn == RoadGraph.TURN_UTURN:
					continue
				pick = o
				break
			if pick >= 0:
				break
		if pick < 0:
			break
		if graph.edge_turn(pick) != RoadGraph.TURN_NONE:
			junctions += 1
		e = pick
		s = 0.0


func _push_point(p: Vector3) -> void:
	if not _path.is_empty():
		var d := _path[_path.size() - 1].distance_to(p)
		if d < 0.5:
			return
		_path_s.append(_path_s[_path_s.size() - 1] + d)
	else:
		_path_s.append(0.0)
	_path.append(p)


func _path_at(s: float) -> Transform3D:
	var total := _path_s[_path_s.size() - 1]
	s = fposmod(s, total - 8.0)
	var i := _path_s.bsearch(s) - 1
	i = clampi(i, 0, _path.size() - 2)
	var a := _path[i]
	var b := _path[i + 1]
	var f := clampf((s - _path_s[i]) / maxf(_path_s[i + 1] - _path_s[i], 0.001), 0.0, 1.0)
	var pos := a.lerp(b, f)
	var j := mini(i + 2, _path.size() - 1)
	var dir := (_path[j] - a)
	dir.y = 0.0
	dir = dir.normalized() if dir.length_squared() > 0.0001 else Vector3.FORWARD
	return Transform3D(Basis.looking_at(dir, Vector3.UP), pos)


func _place_bike(s: float) -> void:
	var xf := _path_at(s)
	xf.origin.y += _ride_height
	var bike := _session.bike
	bike.global_transform = xf
	bike.linear_velocity = -xf.basis.z * RIDE_SPEED      # what the streamer's look-ahead and the sim read
	var back := xf.basis.z
	_cam.global_position = xf.origin + back * 6.5 + Vector3(0.0, 2.6, 0.0)
	_cam.look_at(xf.origin - back * 12.0 + Vector3(0.0, 1.0, 0.0), Vector3.UP)


func _place_probe(s: float) -> void:
	var p := FLY_FROM + _fly_dir * s
	var data: WorldData = _session.get(&"data")
	var y := data.ground_height(p.x, p.z) + 3.0
	_probe.global_position = Vector3(p.x, y, p.z)
	_cam.global_position = _probe.global_position
	_cam.look_at(_probe.global_position + _fly_dir * 50.0 + Vector3(0.0, -2.0, 0.0), Vector3.UP)


func _physics_process(delta: float) -> void:
	if _riding and _stage >= 1 and _stage <= 3:
		_ride_s += RIDE_SPEED * delta
		_place_bike(_ride_s)


# ------------------------------------------------------------------ frames ---

func _process(delta: float) -> void:
	if _session == null or _stage >= 4:
		return
	var now := Time.get_ticks_usec()
	var frame_ms := (now - _last_usec) / 1000.0
	_last_usec = now
	_t += delta
	match _stage:
		0:
			# Loading: the first frames carry shader compiles and the spawn block.
			_start_frames.append(frame_ms)
			if _t >= 1.0 and _settled():
				_stage = 1
				_t = 0.0
		1:
			_warm_frames.append(frame_ms)
			if _t >= warm_s:
				_t = 0.0
				if scenario == "tokyo_dusk_pursuit":
					_offend(3)
					_stage = 2
				else:
					_begin_sample()
		2:
			_keep_heat(delta)
			if _t >= 12.0:                     # units need a few seconds to arrive
				_t = 0.0
				_begin_sample()
		3:
			_sample(frame_ms, delta)


func _settled() -> bool:
	var streamer: Variant = _session.get(&"streamer")
	if streamer is ChunkStreamer:
		return (streamer as ChunkStreamer).pending_work() == 0
	return true


func _begin_sample() -> void:
	if _probe_mode:
		_stage = 5
		_run_probe()
		return
	_stage = 3
	_frames.clear()
	if _session.get(&"streamer") is ChunkStreamer:
		(_session.get(&"streamer") as ChunkStreamer).op_trace = []
	if _living != null and _living.host != null:
		_living.host.worst_collect = {}            # not the first publish after loading
	if scenario == "oran_flight":
		_fly_s = 0.0
		var streamer: ChunkStreamer = _session.get(&"streamer")
		streamer.slice_history.clear()
		streamer.stats["max_slice_ms"] = 0.0
		_chunk = WorldData.chunk_of(FLY_FROM.x, FLY_FROM.z)


func _sample(frame_ms: float, delta: float) -> void:
	_frames.append(frame_ms)
	if frame_ms > 16.7 and _hitches.size() < 12:
		# Which part of the frame: node callbacks of the previous frame's bracket, or the servers.
		var at := _session.bike.global_position if _probe == null else _probe.global_position
		var ops := []
		var streamer: Variant = _session.get(&"streamer")
		if streamer is ChunkStreamer and (streamer as ChunkStreamer).op_trace != null:
			var now_f := Engine.get_frames_drawn()
			for e: Array in ((streamer as ChunkStreamer).op_trace as Array):
				if now_f - int(e[0]) <= 4:
					ops.append("f-%d op%d %s %.2fms" % [now_f - int(e[0]), e[1], e[2], e[3]])
		_hitches.append({"t": snappedf(_t, 0.01), "ms": snappedf(frame_ms, 0.1), "streamer_ops": ops,
				"scripts_process_ms": snappedf(_last_proc_ms, 0.01), "scripts_physics_ms": snappedf(_last_phys_ms, 0.01),
				"physics_server_ms": snappedf(_gap_phys_ms, 0.01), "render_ms": snappedf(_gap_render_ms, 0.01),
				"pos": [roundi(at.x), roundi(at.z)]})
	_last_phys_ms = 0.0
	_gap_phys_ms = 0.0
	if _living != null and _living.host != null and _living.host.is_running():
		_sim_main.append(_living.host.main_usec / 1000.0)
	if not _headless:
		var dc := float(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME))
		_draw_sum += dc
		_draw_max = maxf(_draw_max, dc)
		_prim_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
		_obj_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_OBJECTS_IN_FRAME)
		_gpu_sum += RenderingServer.viewport_get_measured_render_time_gpu(get_viewport().get_viewport_rid())
		_vram_max = maxf(_vram_max, float(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED)))
	if scenario == "tokyo_dusk_pursuit":
		_keep_heat(delta)
		var v := _living.pursuit.get_pursuit_view()
		_heat_sum += float(v.get(&"heat", 0))
		_units_max = maxi(_units_max, int(v.get(&"units", 0)))
	if scenario == "oran_flight":
		_fly_s += FLY_SPEED * frame_ms / 1000.0
		_place_probe(minf(_fly_s, _fly_len))
		var c := WorldData.chunk_of(_probe.global_position.x, _probe.global_position.z)
		if c != _chunk:
			_chunk = c
			_borders += 1
		var streamer: ChunkStreamer = _session.get(&"streamer")
		if not streamer.is_ground_ready(_probe.global_position):
			_no_ground += 1
		if _fly_s >= _fly_len:
			_finish()
	elif _t >= seconds:
		_finish()


func _offend(times: int) -> void:
	var host := _living.host
	if host == null or not host.is_running():
		return
	var s := host.sim
	host.post(func() -> void:
		for i: int in times:
			s.heat.report_offence(LivingWorld.LOCAL_PLAYER, &"collision_police"))


# A bust or an escape ends the pursuit: start it again, the sample is "in a 3-star pursuit".
func _keep_heat(delta: float) -> void:
	_heat_t -= delta
	if _heat_t > 0.0:
		return
	_heat_t = 1.0
	var heat := int(_living.pursuit.get_pursuit_view().get(&"heat", 0))
	if heat < 3:
		_offend(3 - heat)


# ------------------------------------------------------------------- probe ---

# Mean script time of a physics tick (x) and of a frame's _process (y) over `secs`, in ms.
func _measure(secs: float) -> Vector2:
	_mark_sum = [0.0, 0.0]
	_mark_n = [0, 0]
	await get_tree().create_timer(secs).timeout
	return Vector2(float(_mark_sum[1]) / maxi(int(_mark_n[1]), 1), float(_mark_sum[0]) / maxi(int(_mark_n[0]), 1))


func _run_probe() -> void:
	var groups := {}                  # script path / class -> Array[Node]
	var stack: Array[Node] = [get_tree().root]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		stack.append_array(n.get_children(true))
		if n == self or n is Marker or not (n.is_processing() or n.is_physics_processing()):
			continue
		var scr := n.get_script() as Script
		var key := scr.resource_path.trim_prefix("res://") if scr != null and not scr.resource_path.is_empty() else "<%s>" % n.get_class()
		if not groups.has(key):
			groups[key] = []
		(groups[key] as Array).append(n)
	var base := await _measure(2.0)
	var rows := []
	for key: String in groups:
		var nodes: Array = groups[key]
		var flags := []
		for n: Node in nodes:
			flags.append([n.is_processing(), n.is_physics_processing()])
			n.set_process(false)
			n.set_physics_process(false)
		var m := await _measure(0.6)
		for i: int in nodes.size():
			var n: Node = nodes[i]
			if is_instance_valid(n):
				n.set_process(flags[i][0])
				n.set_physics_process(flags[i][1])
		var on := await _measure(0.6)              # paired: the machine's load drifts
		rows.append([(on.x - m.x) * 2.0 + on.y - m.y, on.x - m.x, key, nodes.size(), on.y - m.y])
	var again := await _measure(2.0)
	rows.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0])
	print("PROBE %s: node callbacks cost %.3f ms per physics tick (120 Hz) and %.3f ms per frame (after the pass: %.3f / %.3f)." % [
			scenario, base.x, base.y, again.x, again.y])
	print("  per frame at 60 fps that is %.2f ms. Gain when one script's processing is switched off:" % (base.x * 2.0 + base.y))
	print("  %10s %10s %10s  %5s  %s" % ["ms/frame60", "phys tick", "process", "nodes", "script"])
	for row: Array in rows.slice(0, 30):
		print("  %10.3f %10.3f %10.3f  %5d  %s" % [row[0], row[1], row[4], row[3], row[2]])
	print("  physics: %d active bodies, %d pairs, %d islands; %d nodes, %d objects" % [
			int(Performance.get_monitor(Performance.PHYSICS_3D_ACTIVE_OBJECTS)), int(Performance.get_monitor(Performance.PHYSICS_3D_COLLISION_PAIRS)),
			int(Performance.get_monitor(Performance.PHYSICS_3D_ISLAND_COUNT)), int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT)),
			int(Performance.get_monitor(Performance.OBJECT_COUNT))])
	get_tree().quit(0)


# ------------------------------------------------------------------ report ---

static func _pct(sorted: PackedFloat32Array, p: float) -> float:
	if sorted.is_empty():
		return 0.0
	return sorted[mini(sorted.size() - 1, int(sorted.size() * p))]


static func _stats(values: PackedFloat32Array, limit_a := 14.0, limit_b := 16.7, key_a := "over_14ms", key_b := "over_16_7ms") -> Dictionary:
	var f := values.duplicate()
	f.sort()
	var sum := 0.0
	var over_a := 0
	var over_b := 0
	for v: float in f:
		sum += v
		if v > limit_a:
			over_a += 1
		if v > limit_b:
			over_b += 1
	var n := maxi(f.size(), 1)
	return {"n": f.size(), "avg": snappedf(sum / n, 0.001), "p50": snappedf(_pct(f, 0.5), 0.001), "p95": snappedf(_pct(f, 0.95), 0.001),
			"p99": snappedf(_pct(f, 0.99), 0.001), "max": snappedf(f[f.size() - 1] if not f.is_empty() else 0.0, 0.001),
			key_a: over_a, key_b: over_b}


static func _loadavg() -> String:
	var f := FileAccess.open("/proc/loadavg", FileAccess.READ)
	return f.get_line() if f != null else ""


func _finish() -> void:
	_stage = 4
	if not _shot.is_empty() and not _headless:
		DirAccess.make_dir_recursive_absolute(_shot.get_base_dir())
		get_viewport().get_texture().get_image().save_png(_shot)
	var n := maxi(_frames.size(), 1)
	var size := get_viewport().get_visible_rect().size
	var q := get_node_or_null(^"/root/Quality")
	var out := {
		"scenario": scenario, "headless": _headless, "legacy": _legacy,
		"frame_ms": _stats(_frames),
		"warmup_frame_ms": _stats(_warm_frames, 16.7, 33.3, "over_16_7ms", "over_33ms"),
		# From the first frame until the streamer is idle (at least 1 s): pipeline compiles, first uploads.
		"startup_frame_ms": _stats(_start_frames, 33.3, 100.0, "over_33ms", "over_100ms"),
		# All node callbacks (scripts) of one frame / of one 120 Hz physics tick; servers excluded.
		"scripts_process_ms": _stats(_proc_scripts, 2.0, 4.0, "over_2ms", "over_4ms"),
		"scripts_physics_tick_ms": _stats(_phys_scripts, 2.0, 4.0, "over_2ms", "over_4ms"),
		"load_ms": _load_ms,
		"static_mem_mib": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1),
		"conditions": {
			"resolution": "%dx%d" % [int(size.x), int(size.y)], "scale_3d": get_viewport().scaling_3d_scale,
			"quality": int(q.get(&"current")) if q != null else -1,
			"renderer": RenderingServer.get_video_adapter_name(), "godot": Engine.get_version_info().get("string", ""),
			"loadavg_start": _load0, "loadavg_end": _loadavg(), "cpus": OS.get_processor_count(),
			"sample_s": snappedf(_t, 0.01),
		},
	}
	if not _headless:
		out["draw_calls"] = {"avg": snappedf(_draw_sum / n, 1.0), "max": _draw_max}
		out["primitives_k_avg"] = snappedf(_prim_sum / n / 1000.0, 1.0)
		out["objects_avg"] = snappedf(_obj_sum / n, 1.0)
		out["gpu_ms_avg"] = snappedf(_gpu_sum / n, 0.001)
		out["vram_mib"] = snappedf(_vram_max / 1048576.0, 0.1)
	if _living != null and _living.host != null and _living.host.is_running():
		var host := _living.host
		var ts := host.stats
		out["sim"] = {
			"threaded": host.threaded, "tick_mean_ms": snappedf(float(ts.get("mean_us", 0.0)) / 1000.0, 0.001),
			"tick_p99_ms": snappedf(float(ts.get("p99_us", 0)) / 1000.0, 0.001), "tick_max_ms": snappedf(float(ts.get("max_us", 0)) / 1000.0, 0.001),
			"main_thread_ms": _stats(_sim_main, 1.0, 2.0, "over_1ms", "over_2ms"), "late_ticks": host.late_ticks, "awake": host.awake_count,
			"worst_collect_usec": host.worst_collect,
			"vehicles_drawn": _living.presenter.visible_vehicles, "peds_drawn": _living.presenter.crowd.drawn,
		}
	if scenario == "tokyo_dusk_pursuit":
		out["pursuit"] = {"heat_avg": snappedf(_heat_sum / n, 0.01), "units_max": _units_max}
	var streamer: Variant = _session.get(&"streamer")
	if streamer is ChunkStreamer:
		var st: Dictionary = (streamer as ChunkStreamer).stats_report()
		out["streamer"] = {"slice_p50_ms": st.get("slice_p50_ms", 0.0), "slice_p99_ms": st.get("slice_p99_ms", 0.0), "max_slice_ms": st.get("max_slice_ms", 0.0),
				"max_manage_ms": st.get("max_manage_ms", 0.0), "max_free_ms": st.get("max_free_ms", 0.0),
				"max_op_ms": st.get("max_op_ms", 0.0), "max_op_kind": st.get("max_op_kind", -1),
				"job_ms_max": st.get("job_ms_max", 0.0), "jobs_done": st.get("jobs_done", 0), "bodies": st.get("bodies", 0),
				"borders": _borders, "frames_without_ground": _no_ground}
		# Display changes of the anchor changes (ChunkStreamer._evict): how many, and the most in one frame.
		var per_frame := {}
		var changes := 0
		if (streamer as ChunkStreamer).op_trace != null:
			for e: Array in ((streamer as ChunkStreamer).op_trace as Array):
				if int(e[1]) >= ChunkStreamer.EV_SHOW_FULL:
					changes += 1
					per_frame[e[0]] = int(per_frame.get(e[0], 0)) + 1
		var most := 0
		for k: Variant in per_frame:
			most = maxi(most, int(per_frame[k]))
		out["streamer"]["display_changes"] = changes
		out["streamer"]["display_changes_max_per_frame"] = most
		out["streamer"]["anchor_changes"] = st.get("anchor_changes", 0)
		for loader_name: String in ["ChunkDressingLoader", "ChunkRailLoader"]:
			var loader := _session.world.get_node_or_null(loader_name)
			if loader != null:
				out["streamer"][loader_name.to_snake_case() + "_max_frame_ms"] = snappedf(float((loader.get(&"stats") as Dictionary).get("max_frame_ms", 0.0)), 0.001)
	var failed := PackedStringArray()
	var fm: Dictionary = out["frame_ms"]
	if limits.has("p99") and float(fm["p99"]) > float(limits["p99"]):
		failed.append("frame p99 %.2f ms > %.2f" % [fm["p99"], limits["p99"]])
	if limits.has("avg") and float(fm["avg"]) > float(limits["avg"]):
		failed.append("frame avg %.2f ms > %.2f" % [fm["avg"], limits["avg"]])
	if limits.has("sim-main") and out.has("sim"):
		var sm: Dictionary = out["sim"]["main_thread_ms"]
		if float(sm["p99"]) > float(limits["sim-main"]):
			failed.append("sim main-thread p99 %.2f ms > %.2f" % [sm["p99"], limits["sim-main"]])
	out["hitches"] = _hitches          # the first frames over 16.7 ms of the sample
	out["failed"] = failed
	print("PERF " + JSON.stringify(out))
	if not out_path.is_empty():
		DirAccess.make_dir_recursive_absolute(out_path.get_base_dir())
		var f := FileAccess.open(out_path, FileAccess.WRITE)
		if f != null:
			f.store_string(JSON.stringify(out, "  "))
			f.close()
	for line: String in failed:
		print("FAIL  perf_bench %s: %s" % [scenario, line])
	get_tree().quit(1 if not failed.is_empty() else 0)

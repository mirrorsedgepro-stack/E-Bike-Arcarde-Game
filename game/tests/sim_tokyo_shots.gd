extends Node
## Rendered look + frame-time check of the living Tokyo map (needs a display;
## scripts and CI use the headless sim_tokyo_play_test instead).
##
##   godot --path game --resolution 1920x1080 --disable-vsync res://tests/sim_tokyo_shots.tscn -- \
##         --out=/tmp/shots [--env=dusk] [--no-sim] [--pursuit]
##
## Timeline: 8 s warm-up, 12 s frame-time sample from the chase camera at the
## station crossing (avg / p95 / p99 frame time, draw calls, primitives), then
## screenshots from free cameras: street with traffic, a signalised junction,
## pedestrians, and - with --pursuit - police with their lights on and the
## heat HUD. Writes PNGs and prints one PERF line. `--no-sim` gives the empty
## map for comparison.

const P := preload("res://net/net_protocol.gd")
const WARM_S := 8.0
const SAMPLE_S := 12.0

var _session: MapSession
var _gameplay: MapGameplay
var _living: LivingWorld
var _out := "user://shots"
var _tag := "day"
var _pursuit := false
var _t := 0.0
var _frames := PackedFloat32Array()
var _last_usec := 0
var _draw_sum := 0.0
var _prim_sum := 0.0
var _obj_sum := 0.0
var _samples := 0
var _stage := 0
var _cam: Camera3D
var _shot_wait := 0
var _queue: Array = []          ## [name, Callable placing the camera -> bool]
var _busy := false


func _ready() -> void:
	var env := ""
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.substr(6)
		elif arg.begins_with("--env="):
			env = arg.substr(6)
			_tag = env
		elif arg == "--pursuit":
			_pursuit = true
	if OS.get_cmdline_user_args().has("--no-sim"):
		_tag += "_empty"
	DirAccess.make_dir_recursive_absolute(_out)
	get_node(^"/root/SaveGame").use_path("user://test_sim_shots.json")
	var def := MapRegistry.get_map(&"tokyo")
	if def == null or not def.playable:
		print("SKIP  sim_tokyo_shots: Tokyo is not installed")
		get_tree().quit(0)
		return
	def.sim["seed"] = 4242
	_session = def.instantiate() as MapSession
	_session.map_def = def
	if not env.is_empty():
		_session.set(&"environment_preset", env)
	add_child(_session)
	_gameplay = MapGameplay.new()
	_gameplay.name = "Gameplay"
	_session.add_child(_gameplay)
	_session.rider_input.enabled = false
	_session.chase_camera.set_process(false)       # parked: see the camera note in docs/INTEGRATION.md
	_living = _gameplay.living
	_cam = Camera3D.new()
	_cam.far = 1600.0
	_cam.fov = 62.0
	add_child(_cam)
	_last_usec = Time.get_ticks_usec()


func _process(delta: float) -> void:
	if _session == null:
		return
	_t += delta
	var now := Time.get_ticks_usec()
	var frame_ms := (now - _last_usec) / 1000.0
	_last_usec = now
	match _stage:
		0:
			if _t >= WARM_S:
				_stage = 1
				_t = 0.0
		1:
			_frames.append(frame_ms)
			_draw_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
			_prim_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
			_obj_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_OBJECTS_IN_FRAME)
			_samples += 1
			if _t >= SAMPLE_S:
				_report()
				_plan_shots()
				_stage = 2
		2:
			_run_shots()
		4:
			# second sample with a pursuit running (units, lightbars, sirens)
			_frames.append(frame_ms)
			_draw_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
			_prim_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
			_obj_sum += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_OBJECTS_IN_FRAME)
			_samples += 1
			if _t >= 10.0:
				_stage = 3
				_tag += "_pursuit"
				_report()
				var c := _living.presenter.counts
				print("PURSUIT heat %d, known patrol cars %d, pursuit cars %d, bikes %d, helicopters %d" % [int(_living.pursuit.get_pursuit_view().get("heat", 0)), c[P.NPC_POLICE_CAR], c[P.NPC_POLICE_HWP], c[P.NPC_POLICE_BIKE], c[P.NPC_POLICE_HELI]])
				get_tree().quit(0)
				_stage = 3


func _report() -> void:
	var f := _frames.duplicate()
	f.sort()
	var sum := 0.0
	for v: float in f:
		sum += v
	var n := f.size()
	var size := get_viewport().get_visible_rect().size
	var extra := ""
	if _living != null:
		var ts := _living.sim().tick_stats()
		extra = "  sim tick mean %.2f ms p99 %.2f ms  visuals %d  peds drawn %d  awake %d" % [float(ts.mean_us) / 1000.0, float(ts.p99_us) / 1000.0,
				_living.presenter.visible_vehicles, _living.presenter.crowd.drawn, _living.sim().world.awake_count()]
	print("PERF %s %dx%d: %d frames, avg %.2f ms (%.0f fps), p95 %.2f ms, p99 %.2f ms, max %.2f ms; draw calls %.0f, objects %.0f, primitives %.0fk%s" % [
			_tag, int(size.x), int(size.y), n, sum / n, 1000.0 * n / sum, f[int(n * 0.95)], f[int(n * 0.99)], f[n - 1],
			_draw_sum / _samples, _obj_sum / _samples, _prim_sum / _samples / 1000.0, extra])


func _plan_shots() -> void:
	_queue.append(["chase", func() -> bool:
		_session.chase_camera.current = true
		return true])
	if _living == null:
		return
	_queue.append(["street", _place_street])
	_queue.append(["junction", _place_junction])
	_queue.append(["pedestrians", _place_peds])
	if _pursuit:
		_queue.append(["pursuit_start", func() -> bool:
			var s := _living.sim()
			s.heat.report_offence(LivingWorld.LOCAL_PLAYER, &"collision_police")
			s.heat.report_offence(LivingWorld.LOCAL_PLAYER, &"collision_police")
			_session.chase_camera.current = true
			return true])
		_queue.append(["pursuit_lights", _place_police])
		_queue.append(["pursuit_hud", func() -> bool:
			_session.chase_camera.current = true
			return true])
	_queue.append(["overlay", func() -> bool:
		_session.chase_camera.current = true
		_living.overlay.visible = true
		_living.overlay.text = _living.debug_text()
		return true])


func _run_shots() -> void:
	if _busy:
		_shot_wait -= 1
		if _shot_wait <= 0:
			var item: Array = _queue.pop_front()
			var img := get_viewport().get_texture().get_image()
			var path := _out.path_join("tokyo_%s_%s.png" % [_tag, item[0]])
			img.save_png(path)
			print("SHOT %s" % path)
			_busy = false
		return
	if _queue.is_empty():
		if _pursuit and _living != null:
			_living.overlay.visible = false
			_living.sim().heat.report_offence(LivingWorld.LOCAL_PLAYER, &"collision_police")
			_living.sim().tick_stats_reset()
			_frames.clear()
			_draw_sum = 0.0
			_prim_sum = 0.0
			_obj_sum = 0.0
			_samples = 0
			_t = 0.0
			_stage = 4
			return
		get_tree().quit(0)
		_stage = 3
		return
	var item: Array = _queue[0]
	if (item[1] as Callable).call():
		_busy = true
		# police need a few seconds to arrive with their lights on
		_shot_wait = 420 if String(item[0]) == "pursuit_start" else 40
	else:
		_t += 0.0
		_retry += 1
		if _retry > 600:
			print("SHOT %s: nothing to look at, skipped" % item[0])
			_queue.pop_front()
			_retry = 0

var _retry := 0


func _look(from: Vector3, at: Vector3) -> void:
	_cam.global_position = from
	_cam.look_at(at, Vector3.UP)
	_cam.current = true


func _nearest(pred: Callable, max_d: float) -> NpcProxy:
	var here := _session.bike.global_position
	var best: NpcProxy = null
	var best_d := max_d
	var npcs := _living.presenter.view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or not pred.call(p):
			continue
		var d := p.position.distance_to(here)
		if d < best_d:
			best_d = d
			best = p
	return best


# A moving car seen from the kerb ahead of it, the street behind it in view.
func _place_street() -> bool:
	var p := _nearest(func(q: NpcProxy) -> bool: return q.npc_type <= P.NPC_BUS and absf(q.speed) > 3.0, 220.0)
	if p == null:
		return false
	var fwd := -p.global_transform.basis.z
	var left := Vector3(fwd.z, 0.0, -fwd.x)
	_look(p.position + fwd * 13.0 + left * 3.2 + Vector3(0.0, 1.7, 0.0), p.position + Vector3(0.0, 0.9, 0.0) - fwd * 6.0)
	return true


func _place_junction() -> bool:
	var heads := _living.heads
	var here := _session.bike.global_position
	var best := -1
	var best_d := 1e9
	for i: int in heads.head_count:
		var d := heads.head_position(i).distance_to(here)
		if d < best_d:
			best_d = d
			best = i
	if best < 0:
		return false
	var hp := heads.head_position(best)
	var face: Vector3 = heads._face[best]
	var side := Vector3(face.z, 0.0, -face.x)
	_look(hp + face * 16.0 - side * 4.0 + Vector3(0.0, -1.4, 0.0), hp - face * 10.0 + Vector3(0.0, -1.5, 0.0))
	return true


func _place_peds() -> bool:
	var p := _nearest(func(q: NpcProxy) -> bool: return q.npc_type == P.NPC_PEDESTRIAN and (q.state & 0x0F) != 15, 100.0)
	if p == null:
		return false
	var fwd := -p.global_transform.basis.z
	_look(p.position + fwd * 5.0 + Vector3(1.5, 1.6, 0.0), p.position + Vector3(0.0, 1.0, 0.0))
	return true


func _place_police() -> bool:
	var p := _nearest(func(q: NpcProxy) -> bool: return q.npc_type >= P.NPC_POLICE_CAR and q.npc_type <= P.NPC_POLICE_BIKE and (q.flags & P.NF_LIGHTS) != 0, 400.0)
	if p == null:
		return false
	var fwd := -p.global_transform.basis.z
	var left := Vector3(fwd.z, 0.0, -fwd.x)
	_look(p.position + fwd * 9.0 + left * 2.6 + Vector3(0.0, 1.5, 0.0), p.position + Vector3(0.0, 1.0, 0.0))
	return true

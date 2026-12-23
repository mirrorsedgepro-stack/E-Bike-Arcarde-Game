extends Node3D
## Rendered check of the Oran Park map (needs a display or a private virtual
## compositor, see docs/WORLD_STREAMING.md section 9): frame times, draw
## calls, primitives and video memory at a list of places, screenshots from
## the chase camera, from street level and from above, and a 110 km/h flight
## across chunk borders that records the frame spikes.
##
##   godot --path game --resolution 1920x1080 res://tests/world_render_check.tscn -- \
##       --out=/tmp/shots [--places=town,residential,industrial,pump,race,mx] [--seconds=6]
##       [--fly=110] [--terrain=builtin|terrain3d] [--skyline=2|3] [--quality=0|1|2] [--tag=name]
##
## Prints one "RENDER ..." line per place and one "FLY ..." line; exit code 0.

class Probe:
	extends Node3D
	var linear_velocity := Vector3.ZERO

var out_dir := ""
var place_list := PackedStringArray(["town", "residential", "industrial", "pump", "race", "mx"])
var seconds := 6.0
var fly_kmh := 110.0
var tag := ""
var session: OranParkMap
var cam: Camera3D
var _frames := PackedFloat32Array()
var _recording := false
var _last_usec := 0
var _draws := PackedFloat32Array()
var _prims := PackedFloat32Array()
var _objects := PackedFloat32Array()
var _slice_at_frame := PackedFloat32Array()


func _ready() -> void:
	var quality := -1
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			out_dir = arg.trim_prefix("--out=")
		elif arg.begins_with("--places="):
			place_list = arg.trim_prefix("--places=").split(",", false)
		elif arg.begins_with("--seconds="):
			seconds = arg.trim_prefix("--seconds=").to_float()
		elif arg.begins_with("--fly="):
			fly_kmh = arg.trim_prefix("--fly=").to_float()
		elif arg.begins_with("--quality="):
			quality = arg.trim_prefix("--quality=").to_int()
		elif arg.begins_with("--tag="):
			tag = arg.trim_prefix("--tag=")
	if not out_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(out_dir)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	var def := MapRegistry.get_map(&"oran_park")
	if def == null or not def.playable:
		print("SKIP  world_render_check: the Oran Park map data is not installed")
		get_tree().quit(0)
		return
	var q := get_node_or_null(^"/root/Quality")
	if quality >= 0 and q != null:
		q.call(&"apply", quality)
	var t0 := Time.get_ticks_msec()
	session = def.instantiate() as OranParkMap
	session.map_def = def
	if quality >= 0:
		session.quality_override = quality
	add_child(session)
	print("RENDER setup: map up in %d ms, %s, window %s, quality %s, renderer %s" % [Time.get_ticks_msec() - t0, session.build_stats,
			DisplayServer.window_get_size(), quality, RenderingServer.get_video_adapter_name()])
	session.rider_input.enabled = false
	cam = Camera3D.new()
	cam.far = session.chase_camera.far if session.chase_camera != null else 6000.0
	cam.fov = 70.0
	cam.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	add_child(cam)
	_last_usec = Time.get_ticks_usec()
	_run.call_deferred()


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	if _recording:
		_frames.append((now - _last_usec) / 1000.0)
		_draws.append(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
		_prims.append(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
		_objects.append(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	_last_usec = now


func _wait(s: float) -> void:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < s * 1000.0:
		await get_tree().process_frame


func _settle(max_s := 40.0) -> float:
	var t0 := Time.get_ticks_msec()
	for i in 3:                                  # let the streamer start the skyline jobs
		await get_tree().process_frame
	while Time.get_ticks_msec() - t0 < max_s * 1000.0 and session.streamer.pending_work() > 0:
		await get_tree().process_frame
	return (Time.get_ticks_msec() - t0) / 1000.0


func _shot(name: String) -> void:
	if out_dir.is_empty():
		return
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := out_dir.path_join("%s%s.png" % [(tag + "_") if not tag.is_empty() else "", name])
	img.save_png(path)


static func _pct(sorted: PackedFloat32Array, p: float) -> float:
	return sorted[mini(sorted.size() - 1, int(sorted.size() * p))] if sorted.size() > 0 else 0.0


static func _mean(a: PackedFloat32Array) -> float:
	var acc := 0.0
	for v in a:
		acc += v
	return acc / maxf(a.size(), 1.0)


func _start() -> void:
	_frames.clear()
	_draws.clear()
	_prims.clear()
	_objects.clear()
	_last_usec = Time.get_ticks_usec()            # do not count what happened before (a screenshot being saved)
	_recording = true


func _stop(label: String, extra := "") -> void:
	_recording = false
	var f := _frames.duplicate()
	f.sort()
	var d := _draws.duplicate()
	d.sort()
	var p := _prims.duplicate()
	p.sort()
	var over := 0
	for v in _frames:
		if v > 16.7:
			over += 1
	print("%s: %d frames, avg %.2f ms (%.0f fps), p50 %.2f, p95 %.2f, p99 %.2f, max %.2f ms, frames over 16.7 ms: %d | draw calls avg %.0f max %.0f | primitives avg %.0fk max %.0fk | objects avg %.0f | video mem %.0f MiB (textures %.0f, buffers %.0f) | static mem %.0f MiB%s" % [
			label, f.size(), _mean(f), 1000.0 / maxf(_mean(f), 0.001), _pct(f, 0.5), _pct(f, 0.95), _pct(f, 0.99), f[f.size() - 1] if f.size() > 0 else 0.0, over,
			_mean(d), d[d.size() - 1] if d.size() > 0 else 0.0, _mean(p) / 1000.0, (p[p.size() - 1] if p.size() > 0 else 0.0) / 1000.0, _mean(_objects),
			Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, Performance.get_monitor(Performance.RENDER_TEXTURE_MEM_USED) / 1048576.0,
			Performance.get_monitor(Performance.RENDER_BUFFER_MEM_USED) / 1048576.0, OS.get_static_memory_usage() / 1048576.0, extra])


func _run() -> void:
	await _wait(1.0)
	_print_job_stages("spawn")
	for place in place_list:
		var key := StringName(place)
		if not session.places.has(key):
			print("RENDER %s: no such place" % place)
			continue
		var t0 := Time.get_ticks_msec()
		session.teleport_to(key)
		var block_ms := Time.get_ticks_msec() - t0
		var fill_s: float = await _settle()
		await _wait(1.5)
		# 1. what the player sees
		if session.chase_camera != null:
			session.chase_camera.make_current()
		await _wait(0.5)
		await _shot("%s_chase" % place)
		_start()
		await _wait(2.0)
		_stop("RENDER %s chase camera, bike at rest" % place)
		# 2. street level, a full turn on the spot
		var ground: Transform3D = session.places[key]
		var eye := session.bike.global_position + Vector3(0.0, 2.3, 0.0)      # just above the rider's helmet
		cam.make_current()
		cam.global_position = eye
		var yaw0 := ground.basis.get_euler().y
		cam.rotation = Vector3(0.0, yaw0, 0.0)
		await _wait(0.4)
		_start()
		var t_pan := Time.get_ticks_msec()
		var shot_done := false
		while true:
			var u := (Time.get_ticks_msec() - t_pan) / 1000.0 / seconds
			if u >= 1.0:
				break
			cam.rotation = Vector3(0.0, yaw0 + u * TAU, 0.0)
			await get_tree().process_frame
			if not shot_done and u > 0.02:
				shot_done = true
				_recording = false
				await _shot("%s_street" % place)
				_recording = true
				_last_usec = Time.get_ticks_usec()
		_stop("RENDER %s street level 360" % place, " | teleport %d ms, skyline filled after %.1f s | %s" % [block_ms, fill_s, session.streamer.stats_report().get("terrain", "")])
		# 3. from above
		var back := ground.basis.z
		back.y = 0.0
		back = back.normalized() if back.length_squared() > 0.01 else Vector3.BACK
		for shot: Array in [["above", 140.0, 220.0], ["high", 700.0, 900.0]]:
			cam.global_position = eye + Vector3(0.0, float(shot[1]), 0.0) + back * float(shot[2])
			cam.look_at(eye, Vector3.UP)
			await _wait(0.6)
			_start()
			await _wait(1.0)
			_stop("RENDER %s %s (%d m up)" % [place, shot[0], int(shot[1])])
			await _shot("%s_%s" % [place, shot[0]])
		if session.chase_camera != null:
			session.chase_camera.make_current()
	if fly_kmh > 0.0:
		await _fly()
	var st: Dictionary = session.streamer.stats_report()
	print("RENDER streamer: %s" % [st])
	print("RENDER terrain: %s" % [session.streamer.terrain.stats])
	_print_job_stages("end")
	get_tree().quit(0)


## Flies 3 m above the ground in a straight line across chunk borders with the
## streamer following the camera (the bike is parked and frozen).
func _fly() -> void:
	session.teleport_to(&"town")
	await _settle()
	await _wait(1.0)
	session.set_physics_process(false)
	session.bike.freeze = true
	var probe := Probe.new()
	add_child(probe)
	var from := Vector3(-150.0, 0.0, 420.0)
	var to := Vector3(2700.0, 0.0, 1900.0)            # diagonal: crosses borders in x and in z
	var dir := (to - from).normalized()
	var speed := fly_kmh / 3.6
	probe.linear_velocity = dir * speed
	probe.global_position = from + Vector3(0.0, session.data.ground_height(from.x, from.z) + 3.0, 0.0)
	session.streamer.target = probe
	session.streamer.load_around_blocking(probe.global_position)
	cam.make_current()
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	await _settle()
	await _wait(1.0)
	var st0: Dictionary = session.streamer.stats_report()
	session.streamer.slice_history.clear()
	session.streamer.stats["max_slice_ms"] = 0.0
	var dist := from.distance_to(to)
	var done := 0.0
	var last := Time.get_ticks_usec()
	var borders := 0
	var chunk := WorldData.chunk_of(from.x, from.z)
	var not_ready := 0
	var frames := 0
	var worst: Array = []                 # [ms, description], the ten slowest frames
	var over6 := 0
	var shot_at := dist * 0.5
	var phys_frames := Engine.get_physics_frames()
	_start()
	while done < dist:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := (now - last) / 1.0e6
		last = now
		done += speed * dt
		var p := from + dir * done
		var y := session.data.ground_height(p.x, p.z)
		probe.global_position = Vector3(p.x, y + 3.0, p.z)
		cam.global_position = probe.global_position
		cam.look_at(probe.global_position + dir * 50.0 + Vector3(0.0, -2.0, 0.0), Vector3.UP)
		frames += 1
		var phys_now := Engine.get_physics_frames()
		var c := WorldData.chunk_of(p.x, p.z)
		if c != chunk:
			borders += 1
			chunk = c
		if not session.streamer.is_ground_ready(probe.global_position):
			not_ready += 1
		if dt * 1000.0 > 6.0:
			over6 += 1
		if dt * 1000.0 > 6.0 and (worst.size() < 10 or dt * 1000.0 > float(worst[worst.size() - 1][0])):
			var lf := session.streamer.last_frame_ms
			worst.append([dt * 1000.0, "%.1f ms at %.0f m (streamer manage %.1f + insert %.1f + free %.1f, viewport cpu %.1f gpu %.1f, process %.1f, physics %.1f x %d, jobs running %d, done %d)" % [dt * 1000.0, done, lf.x, lf.y, lf.z,
					RenderingServer.viewport_get_measured_render_time_cpu(get_viewport().get_viewport_rid()) + RenderingServer.get_frame_setup_time_cpu(),
					RenderingServer.viewport_get_measured_render_time_gpu(get_viewport().get_viewport_rid()),
					Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0, Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0,
					Engine.get_physics_frames() - phys_frames, session.streamer._jobs.size(), int(session.streamer.stats["jobs_done"])]])
			worst.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0])
			if worst.size() > 10:
				worst.resize(10)
		phys_frames = phys_now
		if done > shot_at and shot_at > 0.0:
			shot_at = -1.0
			_recording = false
			await _shot("fly_%d" % int(fly_kmh))
			_recording = true
			last = Time.get_ticks_usec()
			_last_usec = last
	var st: Dictionary = session.streamer.stats_report()
	_stop("FLY %.0f km/h over %.0f m, %d chunk borders" % [fly_kmh, dist, borders],
			" | streamer slices p50 %.2f p99 %.2f max %.2f ms | frames without ground under the camera: %d of %d | chunks unloaded %d | frames over 6 ms: %d; the slowest: %s" % [
			st.get("slice_p50_ms", 0.0), st.get("slice_p99_ms", 0.0), st.get("max_slice_ms", 0.0), not_ready, frames,
			int(st.get("chunks_unloaded", 0)) - int(st0.get("chunks_unloaded", 0)), over6, worst.map(func(w: Array) -> String: return w[1])])


## Where the worker threads spent their time (sum over the loaded chunks).
func _print_job_stages(label: String) -> void:
	var sums := {}
	var jobs := 0
	for coord: Vector2i in session.streamer.loaded_chunks():
		var c := session.streamer.get_chunk(coord)
		if c == null:
			continue
		jobs += 1
		for key: String in c.stats:
			if key.begins_with("ms ") or key == "job_ms":
				sums[key] = snappedf(float(sums.get(key, 0.0)) + float(c.stats[key]), 0.1)
	print("RENDER worker time (%s), ms summed over %d loaded chunks: %s" % [label, jobs, sums])

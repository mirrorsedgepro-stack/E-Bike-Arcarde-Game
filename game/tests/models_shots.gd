extends SceneTree
## Screenshots + a frame-time sample of a map (needs a display: real session
## or a virtual compositor, see scripts/models/shots.sh).
##
##   godot --path game --resolution 1920x1080 -s res://tests/models_shots.gd -- \
##       --map=tokyo --out=/abs/dir [--seconds=10] [--env=day] [--bike=<model id>]
##
## Writes <out>/<map>_<view>.png for a few fixed views, then rides straight
## from the spawn at half throttle with vsync off and prints
##   SHOTS PERF map=... frames=... avg_ms=... p95_ms=... max_ms=... draw_calls=... primitives=...

var _out := "user://shots"
var _map_id := &"tokyo"
var _seconds := 10.0
var _env := ""
var _bike_model := ""
var _tag := ""


func _initialize() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--map="):
			_map_id = StringName(arg.substr(6))
		elif arg.begins_with("--out="):
			_out = arg.substr(6)
		elif arg.begins_with("--seconds="):
			_seconds = arg.substr(10).to_float()
		elif arg.begins_with("--env="):
			_env = arg.substr(6)
		elif arg.begins_with("--bike="):
			_bike_model = arg.substr(7)
	_run()


func _clear_ranges(node: Node) -> void:
	if node is GeometryInstance3D:
		(node as GeometryInstance3D).visibility_range_end = 0.0
	for child in node.get_children():
		_clear_ranges(child)


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(_out)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	var def := MapRegistry.get_map(_map_id)
	var map := def.instantiate()
	if map is MapSession and not _env.is_empty():
		map.set(&"environment_preset", _env)
	root.add_child(map)
	for i in 30:
		await process_frame
	var bike: EBikeBody3D = map.get(&"bike")
	var input: Node = map.get(&"rider_input")
	if input != null:
		input.set(&"enabled", false)
	if not _bike_model.is_empty() and bike != null and ResourceLoader.exists("res://vehicles/model_bike_visual.gd"):
		var visual: Node = load("res://vehicles/model_bike_visual.gd").new()
		visual.set(&"model_id", _bike_model)
		visual.set(&"override_spec", true)
		bike.add_child(visual)
		_tag = "_" + _bike_model
		if map.has_method(&"reset_bike"):
			map.call(&"reset_bike", map.get(&"spawn_transform"))
		for i in 30:
			await physics_frame
		for i in 10:
			await process_frame
	if map is TokyoMap:
		print("SHOTS BUILD ", (map as TokyoMap).build_stats)

	# Fixed views (free camera).
	var cam := Camera3D.new()
	cam.far = 2500.0
	cam.fov = 70.0
	root.add_child(cam)
	# Parked traffic cars beside the spawn (placeholder boxes when the models are not installed).
	if ResourceLoader.exists("res://vehicles/traffic_car_visual.gd") and bike != null:
		var car_script: GDScript = load("res://vehicles/traffic_car_visual.gd")
		var b := bike.global_transform.basis
		var paints := [Color(0, 0, 0, 0), Color(0.62, 0.08, 0.07), Color(0.85, 0.86, 0.87)]
		var k := 0
		for car_id: String in ["sedan_n", "suv_fe", "ute_cruz"]:
			var car: Node3D = car_script.new()
			car.set(&"model_id", car_id)
			car.set(&"paint", paints[k])
			map.add_child(car)
			var at := bike.global_position - b.z * (9.0 + 7.5 * k) + b.x * 3.4
			car.global_transform = Transform3D(b.orthonormalized(), Vector3(at.x, 0.0, at.z))
			car.call(&"set_lights", k == 1, k == 1, 0)
			car.call(&"set_wheel_state", 0.0, 0.35 if k == 0 else 0.0)
			k += 1
	var origin := bike.global_position if bike != null else Vector3.ZERO
	var fwd := -bike.global_transform.basis.z if bike != null else Vector3.FORWARD
	var right := fwd.cross(Vector3.UP).normalized()
	var views := {
		"chase": [origin - fwd * 5.5 + Vector3.UP * 1.8 + right * 0.8, origin + fwd * 4.0 + Vector3.UP * 0.6],
		"side": [origin + right * 3.2 + Vector3.UP * 0.4, origin + Vector3.UP * 0.1],
		"bike": [origin - right * 1.9 + fwd * 1.5 + Vector3.UP * 0.5, origin - Vector3.UP * 0.15],
		"cars": [origin + fwd * 3.0 - right * 3.5 + Vector3.UP * 1.9, origin + fwd * 17.0 + right * 3.4 - Vector3.UP * 0.2],
		"street": [origin + Vector3.UP * 1.2 - fwd * 12.0, origin + fwd * 60.0 + Vector3.UP * 4.0],
		"high": [origin + Vector3.UP * 60.0 - fwd * 80.0, origin + fwd * 40.0],
	}
	for key: String in views:
		cam.global_position = views[key][0]
		cam.look_at(views[key][1], Vector3.UP)
		cam.make_current()
		for i in 6:
			await process_frame
		await RenderingServer.frame_post_draw
		var img := root.get_texture().get_image()
		img.save_png("%s/%s%s_%s.png" % [_out, _map_id, _tag, key])
		print("SHOTS VIEW %s draw_calls=%d primitives=%d" % [key,
				RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME),
				RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)])
	cam.queue_free()
	var chase: Camera3D = map.get(&"chase_camera")
	if chase != null:
		chase.make_current()

	# Ride and measure.
	var times: PackedFloat32Array = []
	var draws := 0
	var prims := 0
	var t_end := Time.get_ticks_usec() + int(_seconds * 1e6)
	var last := Time.get_ticks_usec()
	var shot_done := false
	var start := Time.get_ticks_usec()
	while Time.get_ticks_usec() < t_end:
		if bike != null:
			bike.set_throttle(0.5)
		await process_frame
		var now := Time.get_ticks_usec()
		times.append((now - last) / 1000.0)
		last = now
		draws = maxi(draws, RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME))
		prims = maxi(prims, RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME))
		if not shot_done and now - start > 4.0e6:
			shot_done = true
			await RenderingServer.frame_post_draw
			root.get_texture().get_image().save_png("%s/%s%s_riding.png" % [_out, _map_id, _tag])
			last = Time.get_ticks_usec()
	# Overview last: fog off and every building at full detail.
	_clear_ranges(map)
	for node in map.find_children("*", "WorldEnvironment", true, false):
		(node as WorldEnvironment).environment.fog_enabled = false
	var top := Camera3D.new()
	top.far = 4000.0
	top.fov = 60.0
	root.add_child(top)
	var centre := Vector3.ZERO
	var overviews := {
		"overview": [centre + Vector3(-520.0, 520.0, 640.0), centre],
		"extension_street": [Vector3(360.0, 14.0, -153.9 - 6.0), Vector3(700.0, 6.0, -153.9)],
		"extension_low": [Vector3(-240.0, 2.2, 142.0 + 3.0), Vector3(-500.0, 5.0, 142.0)],
		"seam": [Vector3(190.0, 9.0, -6.0), Vector3(260.0, 0.0, -6.0)],
	}
	for key: String in overviews:
		top.global_position = overviews[key][0]
		top.look_at(overviews[key][1], Vector3.UP)
		top.make_current()
		for i in 8:
			await process_frame
		await RenderingServer.frame_post_draw
		root.get_texture().get_image().save_png("%s/%s_%s.png" % [_out, _map_id, key])
		print("SHOTS VIEW %s (no fog, no ranges) draw_calls=%d primitives=%d" % [key,
				RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME),
				RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)])
	times.sort()
	var sum := 0.0
	for t in times:
		sum += t
	var n := maxi(times.size(), 1)
	print("SHOTS PERF map=%s res=%s frames=%d avg_ms=%.2f median_ms=%.2f p95_ms=%.2f max_ms=%.2f fps_avg=%.1f max_draw_calls=%d max_primitives=%d speed_kmh=%.1f pos=%s" % [
			_map_id, root.size, n, sum / n, times[n / 2], times[int(n * 0.95)], times[n - 1], 1000.0 * n / maxf(sum, 0.001),
			draws, prims, bike.get_speed_kmh() if bike != null else 0.0, bike.global_position if bike != null else Vector3.ZERO])
	quit(0)

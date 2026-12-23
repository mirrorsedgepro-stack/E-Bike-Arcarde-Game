extends Node
## Venue render check (needs a display or a virtual compositor): an overview
## shot from above, then the scripted rider laps while chase-camera shots are
## saved and the frame time is measured with vsync off.
##
##   godot --path game --resolution 1920x1080 res://tests/venue_shots.tscn -- --venue=mx_track --out=/tmp/shots [--tier=3] [--seconds=40] [--layout=main]

var _scene: VenueScene
var _ai: VenueAiRider
var _args := {}
var _out := ""
var _venue := &"pump_track"
var _seconds := 30.0
var _elapsed := 0.0
var _frames := 0
var _frame_ms: PackedFloat32Array = []
var _last_usec := 0
var _overview: Camera3D
var _shot_times: Array[float] = []
var _shots := 0
var _phase := 0


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.trim_prefix("--").split("=")
		_args[kv[0]] = kv[1] if kv.size() > 1 else "1"
	_out = _args.get("out", "user://venue_shots")
	_venue = StringName(_args.get("venue", "pump_track"))
	_seconds = float(_args.get("seconds", "30"))
	DirAccess.make_dir_recursive_absolute(_out)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	_scene = VenueScene.new()
	_scene.venue_id = _venue
	_scene.layout_id = StringName(_args.get("layout", ""))
	add_child(_scene)
	var tier := int(_args.get("tier", "2" if _venue == &"pump_track" else "3"))
	_scene.rider_input.enabled = false
	_scene.bike.preset = (tier - 1) as EBikeBody3D.Preset
	_scene.bike.rebuild()
	_scene.bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_scene.timer.tier_override = tier
	_scene.set_layout(_scene.layout_id)
	_ai = VenueAiRider.new()
	_scene.add_child(_ai)
	_ai.setup(_scene.bike, _scene.info.layout(_scene.layout_id), tier)
	# overview camera: above one corner of the bounds, looking at the middle
	var b := _scene.info.bounds
	var centre := b.get_center()
	var span := maxf(b.size.x, b.size.z)
	_overview = Camera3D.new()
	_overview.far = 4000.0
	_overview.fov = 55.0
	add_child(_overview)
	_overview.look_at_from_position(centre + Vector3(-0.38 * span, 0.50 * span + 10.0, 0.62 * span), centre + Vector3(0.0, 0.0, 0.05 * span), Vector3.UP)
	_overview.current = true
	for f: float in [0.22, 0.45, 0.7, 0.93]:
		_shot_times.append(_seconds * f)
	_last_usec = Time.get_ticks_usec()


func _save(shot_name: String) -> void:
	var img := get_viewport().get_texture().get_image()
	var path := "%s/%s_%s.png" % [_out, _venue, shot_name]
	img.save_png(path)
	print("shot %s (%dx%d)" % [path, img.get_width(), img.get_height()])


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	var ms := (now - _last_usec) * 0.001
	_last_usec = now
	_frames += 1
	if _phase == 0:
		if _frames == 2:
			_set_fog(false)      # the overview is a map, not a view
		if _frames == 12:
			_save("overview")
		elif _frames > 12:
			_set_fog(true)
			_scene.chase_camera.current = true
			_phase = 1
		return
	_elapsed += _delta
	if _elapsed > 2.0:
		_frame_ms.append(ms)
	if _shots < _shot_times.size() and _elapsed >= _shot_times[_shots]:
		_shots += 1
		_save("ride%d" % _shots)
	if _elapsed >= _seconds:
		_finish()


func _finish() -> void:
	set_process(false)
	var sorted := Array(_frame_ms)
	sorted.sort()
	var sum := 0.0
	for v: float in sorted:
		sum += v
	var n := maxi(sorted.size(), 1)
	var size := get_viewport().get_visible_rect().size
	print("frame time %s at %dx%d over %d frames: mean %.2f ms (%.0f fps), median %.2f, p95 %.2f, p99 %.2f, max %.2f | draw calls %d, primitives %d | rider at s=%.0f, crashes %d" % [
			_venue, int(size.x), int(size.y), sorted.size(), sum / n, 1000.0 * n / maxf(sum, 0.001), sorted[n / 2], sorted[int(n * 0.95)], sorted[int(n * 0.99)], sorted[n - 1],
			int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)), int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)),
			_ai.s, int(_scene.bike.get_telemetry().get("crash_count", 0))])
	get_tree().quit()


func _set_fog(on: bool) -> void:
	for node: Node in _scene.world.find_children("*", "WorldEnvironment", true, false):
		(node as WorldEnvironment).environment.fog_enabled = on

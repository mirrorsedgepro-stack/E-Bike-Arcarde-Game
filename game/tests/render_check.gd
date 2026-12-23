extends Node
## Render smoke test + rough frame-time probe (needs a display or a virtual
## compositor; see scripts/render_check.sh). Rides the surface lane on
## scripted throttle, saves screenshots, prints frame statistics, quits.
##
##   godot --path game res://tests/render_check.tscn -- --out=/tmp/shots --seconds=8

var _testbed: Testbed
var _bike: EBikeBody3D
var _out_dir := ""
var _seconds := 8.0
var _elapsed := 0.0
var _frame_ms: PackedFloat32Array = []
var _shots_taken := 0
var _last_usec := 0


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out_dir = arg.trim_prefix("--out=")
		elif arg.begins_with("--seconds="):
			_seconds = arg.trim_prefix("--seconds=").to_float()
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	Input.parse_input_event(_action(&"debug_overlay"))   # exercise the F3 overlay too
	_last_usec = Time.get_ticks_usec()


func _action(action: StringName) -> InputEventAction:
	var ev := InputEventAction.new()
	ev.action = action
	ev.pressed = true
	return ev


func _physics_process(_delta: float) -> void:
	var steer := clampf(-_bike.global_position.x * 0.08, -0.3, 0.3)
	_bike.set_input(steer, 0.8 if _elapsed > 0.8 else 0.0, 0.0, 0.0)


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	var ms := (now - _last_usec) / 1000.0
	_last_usec = now
	_elapsed += ms / 1000.0
	if _elapsed > 1.5:   # skip shader/pipeline warm-up
		_frame_ms.append(ms)
	var shot_times: Array[float] = [0.6, _seconds * 0.5, _seconds - 0.2]
	if _shots_taken < shot_times.size() and _elapsed >= shot_times[_shots_taken]:
		_save_shot(_shots_taken)
		_shots_taken += 1
	if _elapsed >= _seconds:
		_report()
		get_tree().quit(0)


func _save_shot(index: int) -> void:
	if _out_dir == "":
		return
	var img := get_viewport().get_texture().get_image()
	var path := _out_dir.path_join("testbed_%d.png" % index)
	var err := img.save_png(path)
	print("screenshot %s (%dx%d) err=%d" % [path, img.get_width(), img.get_height(), err])


func _report() -> void:
	if _frame_ms.is_empty():
		print("RENDER CHECK: no frames measured")
		return
	var sorted := _frame_ms.duplicate()
	sorted.sort()
	var sum := 0.0
	for ms in sorted:
		sum += ms
	var avg := sum / sorted.size()
	var vp := get_viewport()
	print("renderer          : %s on %s (%s)" % [
		RenderingServer.get_current_rendering_method(), RenderingServer.get_video_adapter_name(), DisplayServer.get_name()])
	print("window / 3D scale : %s, scaling_3d_scale %.2f, mode %d" % [
		DisplayServer.window_get_size(), vp.scaling_3d_scale, vp.scaling_3d_mode])
	print("frames            : %d, avg %.2f ms (%.0f FPS), median %.2f ms, p99 %.2f ms, worst %.2f ms  [vsync off]" % [
		sorted.size(), avg, 1000.0 / avg, sorted[sorted.size() / 2],
		sorted[int(sorted.size() * 0.99)], sorted[sorted.size() - 1]])
	print("draw calls / prims: %d / %d, video mem %.0f MB" % [
		Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME),
		Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME),
		Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0])
	print("bike              : %.1f km/h, sim %.0f us avg" % [_bike.get_speed_kmh(), _bike.get_sim_time_avg_usec()])
	print("RENDER CHECK: DONE")

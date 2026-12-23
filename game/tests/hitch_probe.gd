extends Node
## First-use frame hitches of the rider / VFX stack, measured in the real
## testbed (rendered; needs a display or `kwin_wayland --virtual`):
##
##   godot --path game --resolution 1920x1080 --disable-vsync res://tests/hitch_probe.tscn -- \
##         [--bails=3] [--no-prewarm] [--max-ms=16.7]
##
## Rides straight, throws the rider (RiderRig.bail), waits, resets, and does
## it again. Per bail it prints the worst frame of the following second,
## split like perf_bench's hitch list: node callbacks (process / physics),
## physics server, the rest (rendering). The FIRST bail is the one that used
## to cost 21 - 29 ms; later ones show the steady cost.
## Prints `HITCH_PROBE: PASS` when no frame after any bail exceeds --max-ms.

class Marker extends Node:
	var last := false
	var probe: Node

	func _init(p_probe: Node, p_last: bool) -> void:
		probe = p_probe
		last = p_last
		process_priority = 1000000 if p_last else -1000000
		process_physics_priority = process_priority

	func _process(_delta: float) -> void:
		probe.call(&"_mark", last, false)

	func _physics_process(_delta: float) -> void:
		probe.call(&"_mark", last, true)


var _bails := 3
var _max_ms := 16.7
var _host: Node
var _t0 := 0
var _proc_ms := 0.0
var _phys_ms := 0.0
var _phys_gap_ms := 0.0
var _phys_end := 0
var _last_frame := 0
var _window: Array = []          # [frame_ms, proc, phys scripts, phys server]
var _recording := false


func _ready() -> void:
	if DisplayServer.get_name() != "headless":
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--bails="):
			_bails = arg.trim_prefix("--bails=").to_int()
		elif arg.begins_with("--max-ms="):
			_max_ms = arg.trim_prefix("--max-ms=").to_float()
		elif arg == "--no-prewarm":
			RiderRagdoll.prewarm_enabled = false
			VfxDirector.prewarm_enabled = false
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.use_path("user://test_hitch_probe.json")
	add_child(Marker.new(self, false))
	_host = (load("res://testbed/testbed.tscn") as PackedScene).instantiate()
	add_child(_host)
	add_child(Marker.new(self, true))
	_host.rider_input.enabled = false
	_last_frame = Time.get_ticks_usec()
	_run.call_deferred()


func _mark(last: bool, physics: bool) -> void:
	var now := Time.get_ticks_usec()
	if not last:
		if physics and _phys_end != 0:
			pass
		_t0 = now
	elif physics:
		_phys_ms += (now - _t0) / 1000.0
		_phys_end = now
	else:
		_proc_ms = (now - _t0) / 1000.0


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	var frame_ms := (now - _last_frame) / 1000.0
	_last_frame = now
	if _recording:
		_window.append([frame_ms, _proc_ms, _phys_ms])
	_phys_ms = 0.0


func _wait(seconds: float) -> void:
	var until := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < until:
		await get_tree().process_frame


func _run() -> void:
	await _wait(4.0)
	var bike: Node3D = _host.bike
	var rider: RiderRig = _host.rider
	var home := bike.global_transform
	var worst_all := 0.0
	for i in _bails:
		bike.set(&"throttle", 0.7)
		await _wait(2.5)
		_window.clear()
		_recording = true
		await get_tree().process_frame
		rider.bail(&"test")
		await _wait(1.0)
		_recording = false
		var worst: Array = [0.0, 0.0, 0.0]
		var over := 0
		for f: Array in _window:
			if f[0] > worst[0]:
				worst = f
			if f[0] > _max_ms:
				over += 1
		worst_all = maxf(worst_all, worst[0])
		print("HITCH bail %d: worst frame %.1f ms (scripts process %.2f, scripts physics %.2f, servers %.1f), %d of %d frames over %.1f ms" % [
				i + 1, worst[0], worst[1], worst[2], worst[0] - worst[1] - worst[2], over, _window.size(), _max_ms])
		bike.set(&"throttle", 0.0)
		await _wait(1.0)
		await _host.reset_bike(home)
		await _wait(1.0)
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		for path: String in ["user://test_hitch_probe.json", "user://test_hitch_probe.json.tmp"]:
			if FileAccess.file_exists(path):
				DirAccess.remove_absolute(path)
	print("HITCH_PROBE: %s (worst %.1f ms)" % ["PASS" if worst_all <= _max_ms else "FAIL", worst_all])
	get_tree().quit(0 if worst_all <= _max_ms else 1)

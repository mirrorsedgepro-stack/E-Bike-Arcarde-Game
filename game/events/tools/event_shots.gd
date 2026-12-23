extends Node
## Rendered screenshots of the events on a map, with the game's own chase
## camera and HUD (needs a display; run it in a private virtual compositor the
## way scripts/perf_bench.sh does):
##
##   godot --path game --display-driver wayland res://events/tools/event_shots.tscn -- --map=tokyo --out=<dir> [--only=<id prefix>] [--no-sim]
##
## Per event: <id>_ring (the bike 12 m before the start ring, prompt up),
## <id>_count (countdown), <id>_run (a few seconds in, gates / beacon and the
## HUD panel), and for the first event <id>_result (the result card).

var _out := "user://event_shots"
var _map: StringName = &"testbed"
var _only := ""
var _shots := 0


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			_out = a.trim_prefix("--out=")
		elif a.begins_with("--map="):
			_map = StringName(a.trim_prefix("--map="))
		elif a.begins_with("--only="):
			_only = a.trim_prefix("--only=")
	DirAccess.make_dir_recursive_absolute(_out)
	get_node(^"/root/SaveGame").use_path("user://event_shots.json")
	_run.call_deferred()


func _shot(shot_name: String) -> void:
	for i in 3:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := "%s/%s.png" % [_out, shot_name]
	img.save_png(path)
	_shots += 1
	print("shot ", path)


func _wait(seconds: float) -> void:
	var ticks := int(seconds * 120.0)
	for i in ticks:
		await get_tree().physics_frame


func _run() -> void:
	await get_tree().physics_frame
	var rig := EventRig.open(self, _map)
	if not rig.ok:
		print("SKIP  event_shots: %s: %s" % [_map, rig.why])
		get_tree().quit(0)
		return
	var cam := rig.host.get(&"chase_camera") as Node
	if cam != null:
		cam.set_process(true)
	var director := rig.director
	director.locks_enabled = false
	await _wait(1.0)
	var first := true
	for def in director.events():
		if not _only.is_empty() and not String(def.id).begins_with(_only):
			continue
		# 12 m before the ring, looking at it
		director.auto_start = false
		var ring := director.marker_position(def.id)
		var ground := director.start_ground(def)
		# along the street, behind the ring (the far side of a footpath ring is a building)
		var from := ring + ground.basis.z * 12.0
		from.y = ring.y
		var look := Basis.looking_at((ring - from).normalized(), Vector3.UP)
		rig.bike.reset_bike(Transform3D(look, from + Vector3.UP * 0.75))
		await _wait(4.0)
		ring = director.marker_position(def.id)      # snapped to the ground by now
		print("%s: ring at %s, bike at %s" % [def.id, ring.snapped(Vector3.ONE * 0.01), rig.bike.global_position.snapped(Vector3.ONE * 0.01)])
		await _shot("%s_ring" % def.id)
		director.auto_start = true
		rig.pilot.play(director, def.id, 2)
		await _wait(1.6)
		await _shot("%s_count" % def.id)
		await _wait(float(def.countdown_s) - 1.6 + (7.0 if def.type != EventDef.Type.GRIND else 2.0))
		await _shot("%s_run" % def.id)
		if first and def.is_timed():
			var guard := 0
			while not rig.pilot.done and guard < 120 * 240:
				await get_tree().physics_frame
				guard += 1
			await _wait(0.6)
			await _shot("%s_result" % def.id)
		else:
			director.abandon()
			await _wait(0.5)
			if first:
				await _shot("%s_abandoned" % def.id)
		first = false
		rig.pilot._stop()
		await _wait(1.0)
	print("EVENT SHOTS: %d images in %s" % [_shots, _out])
	get_tree().quit(0)

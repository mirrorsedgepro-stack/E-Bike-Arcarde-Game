extends Node
## Rendered screenshots of the jumps (needs a display: tests/jump_shots.sh
## runs it in a private virtual compositor).
##
##   godot --path game res://tests/jump_shots.tscn -- --what=testbed --out=<dir>
##   godot --path game res://tests/jump_shots.tscn -- --what=mx_track --out=<dir>
##   godot --path game res://tests/jump_shots.tscn -- --what=pump_track --out=<dir>
##
## testbed: jump_small / jump_medium / jump_large / jump_flip_ramp /
## jump_foam_pit (+ _side views, the whole line and the lips close up).
## Venues: venue_mx_jumps (+ the three tabletops), venue_pump_jump_box.

var _cam: Camera3D
var _out := "user://jump_shots"
var _what := "testbed"
var _shots := 0


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			_out = a.trim_prefix("--out=")
		elif a.begins_with("--what="):
			_what = a.trim_prefix("--what=")
	DirAccess.make_dir_recursive_absolute(_out)
	_run.call_deferred()


func _shot(shot_name: String) -> void:
	for i in 4:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := "%s/%s.png" % [_out, shot_name]
	img.save_png(path)
	_shots += 1
	print("shot ", path)


func _look(from: Vector3, at: Vector3, fov := 55.0) -> void:
	_cam.fov = fov
	_cam.global_transform = Transform3D(Basis.IDENTITY, from).looking_at(at, Vector3.UP)
	_cam.make_current()
	_cam.reset_physics_interpolation()


func _run() -> void:
	_cam = Camera3D.new()
	_cam.far = 3000.0
	add_child(_cam)
	if _what == "testbed":
		await _testbed()
	else:
		await _venue(StringName(_what))
	print("JUMP SHOTS: %d images" % _shots)
	get_tree().quit(0)


func _testbed() -> void:
	var testbed := (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(testbed)
	testbed.rider_input.enabled = false
	var hud := testbed.get_node_or_null(^"HUD") as CanvasLayer
	if hud != null:
		hud.visible = false
	for i in 20:
		await get_tree().process_frame
	var names := {"small": "jump_small", "medium": "jump_medium", "large": "jump_large", "flip": "jump_flip_ramp", "foam": "jump_foam_pit"}
	for key: String in Testbed.JUMP_ORDER:
		var j: Dictionary = Testbed.JUMPS[key]
		var foot: Vector3 = j.foot
		var end: Vector3 = j.end if key != "foam" else (j.pit as AABB).get_center() + Vector3(0, 0, -8.0)
		var mid := (foot + end) * 0.5
		var span := foot.distance_to(end)
		var top: float = maxf(float(j.lip_height), float(j.landing_height))
		# three-quarter view from the run-up side, the bike parked on the run-up for scale
		testbed.bike.reset_bike(Transform3D(Basis.IDENTITY, foot + Vector3(0.0, float(testbed.bike.get_spec().geo.com_height) + 0.03, 6.0)))
		for i in 30:
			await get_tree().physics_frame
		_look(Vector3(foot.x + span * 0.55 + 6.0, top + span * 0.22 + 2.0, foot.z + span * 0.35 + 8.0), mid + Vector3(0.0, top * 0.35, 0.0), 55.0)
		await _shot(names[key])
		# side elevation
		if key in ["flip", "foam"]:      # the next lane's jump is in the way of a long shot
			_look(Vector3(mid.x + 11.5, top * 0.6 + 1.0, mid.z + 2.0), mid + Vector3(0.0, top * 0.45, 0.0), 82.0)
		else:
			_look(Vector3(mid.x + span * 0.75 + 14.0, top * 0.6 + 1.0, mid.z), mid + Vector3(0.0, top * 0.4, 0.0), 50.0)
		await _shot(names[key] + "_side")
		# from behind the landing, looking back up at the lip
		_look(Vector3(end.x - 4.0, top * 0.5 + 2.5, end.z - 9.0), (j.lip as Vector3) + Vector3(0.0, -0.5, 0.0), 60.0)
		await _shot(names[key] + "_back")
	# the lip of the flip ramp close up (joints, normals), then the whole line
	var lip: Vector3 = Testbed.JUMPS["flip"].lip
	_look(lip + Vector3(5.0, 1.2, 3.5), lip + Vector3(0.0, -0.8, -0.5), 55.0)
	await _shot("jump_flip_ramp_lip")
	var k: Vector3 = Testbed.JUMPS["large"].knuckle
	_look(k + Vector3(9.0, 3.0, 6.0), k + Vector3(0.0, -1.0, -2.0), 60.0)
	await _shot("jump_large_knuckle")
	_look(Vector3(-150.0, 38.0, 70.0), Vector3(-226.0, 0.0, -30.0), 50.0)
	await _shot("jump_line_overview")
	_look(Vector3(-224.0, 2.2, 66.0), Vector3(-224.0, 3.0, -30.0), 70.0)
	await _shot("jump_line_from_start")


func _venue(id: StringName) -> void:
	var scene := VenueScene.new()
	scene.venue_id = id
	add_child(scene)
	scene.rider_input.enabled = false
	for node: Node in scene.find_children("*", "CanvasLayer", true, false):
		(node as CanvasLayer).visible = false
	for i in 20:
		await get_tree().process_frame
	var feats := {}
	for f: Dictionary in scene.info.features:
		feats[f.name] = f
	if id == &"mx_track":
		var l := scene.info.layout()
		for fname: String in ["Tabletop S", "Tabletop M (scrub)", "Tabletop L"]:
			var f: Dictionary = feats[fname]
			var i0 := int(float(f.s_lip) / l.line_step) % l.line.size()
			var i1 := int(float(f.s_land_end) / l.line_step) % l.line.size()
			var a := l.line[i0]
			var b := l.line[i1]
			var along := (b - a).normalized()
			var side := Vector3(-along.z, 0.0, along.x)
			var mid := (a + b) * 0.5
			var span := a.distance_to(b) + 12.0
			_look(mid - along * span * 0.9 + side * span * 0.55 + Vector3.UP * (span * 0.3 + 2.0), mid + Vector3.UP * 0.5, 55.0)
			var shot_name := "venue_mx_tabletop_%s" % fname.substr(9, 1).to_lower()
			await _shot(shot_name)
			_look(mid + side * (span * 0.8 + 6.0) + Vector3.UP * 2.5, mid + Vector3.UP * 1.0, 50.0)
			await _shot(shot_name + "_side")
			if fname == "Tabletop L":
				_look(mid - along * span * 1.3 - side * 9.0 + Vector3.UP * 7.0, mid + along * 6.0, 60.0)
				await _shot("venue_mx_jumps")
	elif id == &"pump_track":
		var f: Dictionary = feats["Jump box"]
		var lip: Vector3 = f.position
		var heading: Vector3 = f.heading
		var side := Vector3(-heading.z, 0.0, heading.x)
		_look(lip - heading * 9.0 - side * 6.5 + Vector3.UP * 3.2, lip + heading * 3.0, 60.0)
		await _shot("venue_pump_jump_box")
		_look(lip + heading * 3.0 - side * 12.0 + Vector3.UP * 1.6, lip + heading * 3.0 + Vector3.UP * 0.3, 50.0)
		await _shot("venue_pump_jump_box_side")
		_look(lip + heading * 3.0 + Vector3.UP * 34.0 + side * 22.0, lip + heading * 3.0 + side * 3.0, 60.0)
		await _shot("venue_pump_overview")

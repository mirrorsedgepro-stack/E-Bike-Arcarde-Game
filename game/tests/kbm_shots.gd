extends Node
## Rendered screenshots of the keyboard + mouse work, on the testbed:
## HUD prompts per device, the six cameras, the drone camera, the pause and
## controls menus, the remap screen, and the Spot Builder. Run through
## tests/kbm_shots.sh (private virtual compositor). Also logs the mouse mode
## Godot holds at each stage ("MOUSE <stage> <mode>").
##
##   godot --path game res://tests/kbm_shots.tscn -- --out=<dir> --no-spots --input-defaults

var _out := "user://kbm_shots"
var _testbed: Testbed
var _rc: RideControls
var _mgr: Node


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.substr(6)
	DirAccess.make_dir_recursive_absolute(_out)
	_mgr = InputHub.manager()
	_mgr.bindings_path = "user://kbm_shots_bindings.json"
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_testbed.handling.use_save = false
	_rc = _testbed.get_node(^"RideControls") as RideControls
	_rc.builder.use_save = false
	_rc.ride_prompt_time = 9999.0
	_sequence.call_deferred()


func _wait(frames: int) -> void:
	for i in frames:
		await get_tree().process_frame


func _mouse(stage: String) -> void:
	var names := {Input.MOUSE_MODE_VISIBLE: "VISIBLE", Input.MOUSE_MODE_CAPTURED: "CAPTURED"}
	print("MOUSE %-22s os=%s  stack=%s" % [stage, names.get(Input.mouse_mode, str(Input.mouse_mode)),
			"CAPTURED" if _mgr.mouse.mode == MouseCapture.CAPTURED else "VISIBLE"])


func _shot(file: String) -> void:
	# The viewport read-back can trail the scene by a few frames on a slow start.
	await _wait(8)
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	img.save_png("%s/%s.png" % [_out, file])
	print("SHOT ", file)


func _key(code: Key) -> void:
	for pressed in [true, false]:
		var ev := InputEventKey.new()
		ev.physical_keycode = code
		ev.keycode = code
		ev.pressed = pressed
		Input.parse_input_event(ev)
		await _wait(2)


func _sequence() -> void:
	var bike := _testbed.bike
	var cam := _testbed.chase_camera
	await _wait(150)
	_rc._show_prompts()
	_mouse("riding")

	# HUD prompts per device.
	_mgr.set_device(_mgr.KBM)
	await _shot("01_hud_prompts_kbm")
	_mgr.set_device(_mgr.PAD_LETTERS)
	await _shot("02_hud_prompts_pad_letters")
	_mgr.set_device(_mgr.PAD_SHAPES)
	await _shot("03_hud_prompts_pad_shapes")
	_mgr.set_device(_mgr.KBM)

	# Roll a little so the views are not a parked bike; lean back for the wheelie view.
	_testbed.rider_input.enabled = false
	for i in ChaseCamera.MODE_COUNT:
		await _key(KEY_C) if i > 0 else null
		for f in 50:
			bike.set_input(0.25 if f % 50 < 25 else -0.1, 0.32, 0.0, 0.0, 0.0, 0.0, 0.0)
			await get_tree().physics_frame
		await _shot("1%d_camera_%s" % [i, cam.mode_name().to_lower().replace(" ", "_")])
	await _key(KEY_C)
	print("camera after six presses: ", cam.mode_name())
	bike.set_input(0.0, 0.0, 0.0, 1.0)
	# Free-look on the chase view.
	cam.add_orbit(1.1, 0.25)
	await _shot("16_camera_free_look")
	await _wait(80)
	_testbed.rider_input.enabled = true

	# Drone / photo camera (pauses the tree offline).
	await _key(KEY_P)
	_mouse("drone")
	print("drone: tree paused = ", get_tree().paused, ", camera drone = ", cam.is_drone())
	# Fly round to the front-right of the bike and look back at it.
	var bf := -bike.global_transform.basis.z
	var eye := bike.global_position + bf * 3.2 + bf.cross(Vector3.UP) * 2.2 + Vector3.UP * 0.5
	var to_bike := (bike.global_position + Vector3.UP * 0.25 - eye).normalized()
	cam.set(&"_drone_pos", eye)
	cam.set(&"_drone_yaw", atan2(-to_bike.x, -to_bike.z))
	cam.set(&"_drone_pitch", asin(to_bike.y))
	for i in 6:
		cam.add_drone_fov(-1.0)
	await _shot("20_drone_cam")
	await _key(KEY_P)
	_mouse("riding again")
	print("after drone: tree paused = ", get_tree().paused)

	# Pause menu, controls, remap.
	await _key(KEY_ESCAPE)
	_mouse("pause menu")
	print("pause: tree paused = ", get_tree().paused, ", menu open = ", _rc.pause_menu.is_open())
	await _shot("30_pause_menu")
	_rc.pause_menu.controls_requested.emit()
	_mouse("controls menu")
	await _shot("31_controls_settings")
	_rc.controls_menu.show_page(ControlsMenu.PAGE_REMAP)
	await _shot("32_controls_remap")
	_rc.controls_menu.begin_capture(&"camera_cycle", 0)
	_rc.controls_menu.offer("key:R")
	await _shot("33_controls_remap_conflict")
	await _key(KEY_ESCAPE)          # cancels the pending replace
	await _key(KEY_ESCAPE)          # closes Controls
	_mouse("back in pause")
	await _key(KEY_ESCAPE)          # resumes
	await _wait(3)
	_mouse("resumed")
	print("resumed: tree paused = ", get_tree().paused, ", mode = ", _rc.mode)

	# Spot Builder.
	await _key(KEY_B)
	_mouse("builder")
	print("builder open = ", _rc.builder.is_open())
	var b := _rc.builder
	var base := bike.global_position
	base.y = 0.0
	var fwd := -bike.global_transform.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var right := fwd.cross(Vector3.UP)
	b.yaw_deg = rad_to_deg(atan2(-fwd.x, -fwd.z))
	var layout := [[&"kicker_m", 9.0, 0.0], [&"landing", 19.0, 0.0], [&"rail_flat", 8.0, -4.0], [&"rail_down", 15.0, -4.0],
			[&"rail_kinked", 23.0, -4.5], [&"box_ledge", 9.0, 4.0], [&"kicker_s", 16.0, 4.5], [&"quarter_pipe", 30.0, 0.0], [&"kicker_l", 23.0, 5.5]]
	for item: Array in layout:
		b.place(item[0], b.piece_transform(base + fwd * float(item[1]) + right * float(item[2]), Vector3.UP))
	print("builder pieces placed: ", b.piece_count())
	# Look over the spot; the ghost goes where the pointer (here: the centre) aims.
	cam.drone_move(Vector3.ZERO, 0.0, 0.0)
	cam.global_position = base - fwd * 6.0 + Vector3.UP * 5.5
	cam.enter_drone()
	cam.set(&"_drone_pos", base - fwd * 7.0 + Vector3.UP * 6.0 + right * 1.5)
	cam.set(&"_drone_yaw", atan2(-fwd.x, -fwd.z))
	cam.set(&"_drone_pitch", -0.42)
	b.select(SpotCatalog.ids().find(&"kicker_m"))
	b.rotate_steps(2)
	var centre := InputEventMouseMotion.new()
	centre.position = get_viewport().get_visible_rect().size * Vector2(0.56, 0.60)
	centre.global_position = centre.position
	Input.parse_input_event(centre)
	await _shot("40_builder_ghost_valid")
	print("builder aim: hit=", b.aim.hit, " valid=", b.aim.valid, " reason='", b.aim.reason, "'")
	# Aim at the bike: refused.
	cam.set(&"_drone_pitch", -0.75)
	cam.set(&"_drone_pos", bike.global_position - fwd * 4.5 + Vector3.UP * 4.6)
	centre.position = get_viewport().get_visible_rect().size * 0.5
	centre.global_position = centre.position
	Input.parse_input_event(centre)
	await _shot("41_builder_ghost_invalid")
	print("builder aim at the bike: valid=", b.aim.valid, " reason='", b.aim.reason, "'")
	_mgr.set_device(_mgr.PAD_LETTERS)
	cam.set(&"_drone_pitch", -0.42)
	cam.set(&"_drone_pos", base - fwd * 7.0 + Vector3.UP * 6.0 + right * 1.5)
	await _shot("42_builder_pad_glyphs")
	_mgr.set_device(_mgr.KBM)
	await _key(KEY_B)
	_mouse("builder closed")
	# The placed pieces from the saddle.
	cam.set_mode(ChaseCamera.Mode.FAR)
	await _wait(30)
	await _shot("43_builder_placed_pieces")
	DirAccess.remove_absolute(ProjectSettings.globalize_path("user://kbm_shots_bindings.json"))
	print("KBM SHOTS: DONE")
	get_tree().quit(0)

extends Node
## Rendered screenshots of the air stunts mid-flight, flown by AirStuntPilot
## on the testbed jump line (needs a display: tests/air_stunt_shots.sh).
##
##   godot --path game res://tests/air_stunt_shots.tscn -- --out=<dir>
##
## air_whip (Realistic), air_scrub (Arcade), air_backflip, air_frontflip
## (Realistic), air_spin360 (Arcade): each taken at the moment named in SHOTS,
## with the scene paused, from the side and from behind.

const SHOTS := [
	["whip", false, "roll", 52.0],
	["scrub", true, "roll", 52.0],
	["backflip", false, "flip", 170.0],
	["frontflip", false, "flip", 170.0],
	["spin360", true, "spin", 150.0],
]

var _cam: Camera3D
var _out := "user://air_stunt_shots"
var _testbed: Testbed
var _bike: EBikeBody3D
var _pilot := AirStuntPilot.new()
var _index := -1
var _taken := false
var _busy := false
var _shots := 0
var _problems := 0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			_out = a.trim_prefix("--out=")
	DirAccess.make_dir_recursive_absolute(_out)
	var save := get_node(^"/root/SaveGame")
	save.use_path("user://test_air_stunt_shots.json")
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	_bike.preset = EBikeBody3D.PRESET_APEX_60KW
	if _bike.has_method(&"rebuild"):
		_bike.call(&"rebuild")
	_cam = Camera3D.new()
	_cam.far = 3000.0
	add_child(_cam)
	_next()


func _next() -> void:
	_index += 1
	if _index >= SHOTS.size():
		print("AIR STUNT SHOTS: %d images, %d problems" % [_shots, _problems])
		get_tree().quit(0 if _problems == 0 else 1)
		return
	var s: Array = SHOTS[_index]
	var arcade: bool = s[1]
	var control := get_tree().get_first_node_in_group(&"handling_control")
	if control != null and control.has_method(&"set_mode"):
		control.set(&"use_save", false)
		control.call(&"set_mode", HandlingMode.ARCADE if arcade else HandlingMode.REALISTIC, false)
	HandlingMode.apply_to_bike(_bike, HandlingMode.ARCADE if arcade else HandlingMode.REALISTIC)
	if _testbed.rider != null and _testbed.rider.is_ragdolled():
		_testbed.rider.recover()
	_taken = false
	_pilot.start(s[0], _bike, arcade, Testbed.JUMPS)


func _physics_process(delta: float) -> void:
	if _busy or _index < 0 or _index >= SHOTS.size() or get_tree().paused:
		return
	var s: Array = SHOTS[_index]
	var done := _pilot.tick(delta)
	# Follow camera for the run (the stills re-aim it).
	var p := _bike.global_position
	_cam.global_transform = Transform3D(Basis.IDENTITY, p + Vector3(7.0, 2.0, 5.0)).looking_at(p, Vector3.UP)
	_cam.make_current()
	if not _taken and _pilot._air > 0.05:
		var value := 0.0
		match String(s[2]):
			"roll":
				value = absf(rad_to_deg(float(_bike.get_telemetry().lean_angle)))
			"flip":
				value = absf(rad_to_deg(_pilot._flip))
			"spin":
				value = absf(rad_to_deg(_pilot._spin))
		if value >= float(s[3]):
			_taken = true
			_capture(String(s[0]), value)
			return
	if done:
		if not _taken:
			_problems += 1
			print("problem: %s never reached its shot condition (%s)" % [s[0], _pilot.result])
		else:
			print("%s: %s" % [s[0], _pilot.result])
		_next()


func _capture(stunt: String, value: float) -> void:
	_busy = true
	get_tree().paused = true
	var p := _bike.global_position
	for view: Array in [["", Vector3(6.0, 0.6, -1.5), 42.0], ["_back", Vector3(0.8, 1.2, 6.5), 42.0], ["_wide", Vector3(16.0, 2.0, 6.0), 50.0]]:
		_cam.fov = view[2]
		_cam.global_transform = Transform3D(Basis.IDENTITY, p + (view[1] as Vector3)).looking_at(p + Vector3(0.0, 0.3, 0.0), Vector3.UP)
		_cam.make_current()
		_cam.reset_physics_interpolation()
		for i in 4:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var path := "%s/air_%s%s.png" % [_out, stunt, view[0]]
		get_viewport().get_texture().get_image().save_png(path)
		_shots += 1
		print("shot %s (%s %.0f deg, air %.2f s, y %.1f m)" % [path, SHOTS[_index][2], value, _pilot._air, p.y])
	get_tree().paused = false
	_busy = false

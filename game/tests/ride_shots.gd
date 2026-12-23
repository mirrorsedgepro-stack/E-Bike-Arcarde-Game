extends Node
## Rendered look at the real game (map + gameplay stack) with a chosen roster
## bike: the rider on the bike from the chase camera and close up, through a
## short scripted ride. Needs a display (or `kwin_wayland --virtual`, see
## game/tests/ride_shots.sh).
##
##   godot --path game --resolution 1600x900 res://tests/ride_shots.tscn -- \
##         --out=DIR [--map=testbed|tokyo|oran_park] [--bike=id[,id...]] [--env=dusk] [--warm=3]
##         [--steps=idle,cruise,steer,lean,wheelie,crouch,brake,crash,strip0..strip9] [--minimap]
##
## stripN (testbed only): the bike is put on surface strip N (0 dry asphalt ..
## 9 wood), spins up from rest, rides, then locks the rear brake: two sheets,
## <..>_stripN_spin and <..>_stripN_slide, and a `RIDE_SHOTS vfx` line with the
## effect intensities, tyre marks, particles alive and the dirt on the bike.
##
## Per bike and step it writes <map>_<bike>_<step>.png: chase camera | right
## side close-up | front three-quarter close-up. Prints `RIDE_SHOTS rider=...`
## lines saying what draws the rider (a visible placeholder capsule is an error).

const CELL := Vector2i(800, 500)

var _out := "user://ride_shots"
var _map := &"testbed"
var _env := ""
var _bikes: PackedStringArray = []
var _steps: PackedStringArray = ["idle", "cruise", "steer", "lean", "wheelie", "crouch"]
var _warm := 3.0
var _session: Node            # MapSession or Testbed: bike, chase_camera, rider_input, reset_bike(xf)
var _garage: Garage
var _vfx: VfxDirector
var _cam: Camera3D
var _errors := 0
var _home := Transform3D.IDENTITY


func _ready() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
		elif arg.begins_with("--map="):
			_map = StringName(arg.trim_prefix("--map="))
		elif arg.begins_with("--env="):
			_env = arg.trim_prefix("--env=")
		elif arg.begins_with("--bike="):
			_bikes = arg.trim_prefix("--bike=").split(",")
		elif arg.begins_with("--steps="):
			_steps = arg.trim_prefix("--steps=").split(",")
		elif arg.begins_with("--warm="):
			_warm = arg.trim_prefix("--warm=").to_float()
	DirAccess.make_dir_recursive_absolute(_out)
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.use_path("user://test_ride_shots.json")     # never the real save
	var def := MapRegistry.get_map(_map)
	if def == null or not def.playable:
		print("SKIP  ride_shots: map '%s' is not installed" % _map)
		get_tree().quit(0)
		return
	Garage.default_level_gates = false
	_session = def.instantiate()
	if _session is MapSession:
		(_session as MapSession).map_def = def
		if not _env.is_empty():
			_session.set(&"environment_preset", _env)
		add_child(_session)
		var gameplay := MapGameplay.new()
		gameplay.name = "Gameplay"
		_session.add_child(gameplay)
		_garage = gameplay.garage
	else:
		add_child(_session)          # the testbed brings its own gameplay stack
		_garage = _session.get(&"garage")
	_vfx = _session.get(&"vfx")
	_session.rider_input.enabled = false
	if OS.get_cmdline_user_args().has("--minimap"):      # the ride HUD's map, as ShellRide adds it
		var map := RideMap.new()
		add_child(map)
		print("RIDE_SHOTS minimap setup=%s" % map.setup(_session, null))
	_cam = Camera3D.new()
	_cam.fov = 40.0
	_cam.far = 2000.0
	add_child(_cam)
	_run.call_deferred()


func _wait(seconds: float) -> void:
	var until := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < until:
		await get_tree().process_frame


func _run() -> void:
	await _wait(_warm)
	_home = _session.bike.global_transform
	if _bikes.is_empty():
		_bikes = [String(_garage.get_active_bike_id())]
	for id in _bikes:
		var bike: Node3D = _session.bike
		_garage._bikes[StringName(id)] = {"parts": [] as Array[StringName], "loadout": {}}
		_garage.apply_to_bike(bike, StringName(id))
		# Straight after the bike changed: is anything but the RiderRig drawing a rider?
		await get_tree().process_frame
		await get_tree().process_frame
		_report(id, "after bike change (2 frames)")
		await _session.reset_bike(_home)
		await _wait(1.0)
		for step in _steps:
			await _step(id, step)
			_report(id, step)
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		for path: String in ["user://test_ride_shots.json", "user://test_ride_shots.json.tmp"]:
			if FileAccess.file_exists(path):
				DirAccess.remove_absolute(path)
	print("RIDE_SHOTS: %s" % ("PASS" if _errors == 0 else "FAIL (%d)" % _errors))
	get_tree().quit(0 if _errors == 0 else 1)


func _inputs(throttle: float, steer: float, fore: float, crouch: float, front_brake := 0.0, lat := 0.0) -> void:
	var bike: Node3D = _session.bike
	bike.set(&"throttle", throttle)
	bike.set(&"steer", steer)
	bike.set(&"body_fore", fore)
	bike.set(&"body_lat", lat)
	bike.set(&"crouch", crouch)
	bike.set(&"front_brake", front_brake)


func _step(id: String, step: String) -> void:
	if step.begins_with("strip"):
		await _strip(id, step.trim_prefix("strip").to_int())
		return
	match step:
		"idle":
			_inputs(0, 0, 0, 0)
			await _wait(1.0)
		"cruise":
			_inputs(0.45, 0, 0, 0)
			await _wait(2.5)
		"steer":
			_inputs(0.0, 0.0, 0, 0, 0.5)
			await _wait(2.0)
			_inputs(0.12, 1.0, 0, 0)
			await _wait(0.9)
		"lean":
			_inputs(0.5, 0, 0, 0)
			await _wait(2.0)
			_inputs(0.4, 0.55, 0, 0, 0.0, 0.6)
			await _wait(1.1)
		"wheelie":
			_inputs(0.3, 0, 0, 0)
			await _wait(1.5)
			_inputs(1.0, 0, -1.0, 0)
			await _wait(0.75)
		"crouch":
			_inputs(0.4, 0, 0, 0)
			await _wait(1.5)
			_inputs(0.3, 0, 0, 1.0)
			await _wait(0.6)
		"brake":
			_inputs(0.9, 0, 0, 0)
			await _wait(2.5)
			_inputs(0.0, 0, 0, 0, 1.0)
			await _wait(0.35)
		"crash":
			_inputs(1.0, 0, 0, 0)
			await _wait(2.5)
			_inputs(1.0, 1.0, 0, 0)
			await _wait(1.2)
	await _sheet("%s_%s_%s" % [_map, id, step])
	_inputs(0, 0, 0, 0)
	if step in ["wheelie", "crash", "lean", "steer"]:
		await _wait(0.3)
		await _session.reset_bike(_home)
		await _wait(0.8)


func _vfx_line(id: String, what: String) -> void:
	if _vfx == null:
		return
	var st: Dictionary = _vfx.get_stats()
	var shown := ""
	for fx: StringName in [&"burnout", &"roost", &"gravel", &"sand", &"wet_spray", &"sparks"]:
		if _vfx.get_intensity(fx) > 0.0:
			shown += " %s=%.2f" % [fx, _vfx.get_intensity(fx)]
	print("RIDE_SHOTS vfx bike=%s %s:%s | marks %d | particles %d of %d | mud %.2f dust %.2f wet %.2f | dirt meshes %d" % [id, what,
			shown if shown != "" else " -", int(st.get("decals", 0)), int(st.get("total", 0)), int(_vfx.particle_cap),
			_vfx.dirt.mud, _vfx.dirt.dust, _vfx.dirt.wetness, (_vfx.dirt.get(&"_meshes") as Array).size()])


func _strip(id: String, n: int) -> void:
	var xf := _home
	xf.origin = Vector3(30.0 + 24.0 * (n + 0.5), _home.origin.y, -12.0)
	xf.basis = Basis.IDENTITY          # heading -Z, down the strip
	await _session.reset_bike(xf)
	await _wait(0.6)
	var bike: Node3D = _session.bike
	_inputs(1.0, 0, 0.3, 0)
	await _wait(0.9)
	_vfx_line(id, "strip%d spin-up" % n)
	await _sheet("%s_%s_strip%d_spin" % [_map, id, n])
	await _wait(2.2)
	_inputs(0.0, 0.25, 0, 0)
	bike.set(&"rear_brake", 1.0)
	await _wait(0.45)
	_vfx_line(id, "strip%d rear brake slide at %.0f km/h" % [n, float(bike.get(&"linear_velocity").length()) * 3.6])
	await _sheet("%s_%s_strip%d_slide" % [_map, id, n])
	bike.set(&"rear_brake", 0.0)
	_inputs(0, 0, 0, 0)
	await _wait(0.3)
	await _session.reset_bike(_home)
	await _wait(0.5)


# What draws a rider on the bike right now.
func _report(id: String, at: String) -> void:
	var bike: Node3D = _session.bike
	var rig_ok := false
	var capsule := false
	for child in bike.get_children():
		if child is RiderRig and (child as RiderRig).visible:
			rig_ok = true
		var placeholder := child.get_node_or_null(^"Rider") as Node3D
		if placeholder != null and not child.is_queued_for_deletion() and placeholder.is_visible_in_tree():
			for m in placeholder.get_children():
				if m is MeshInstance3D and (m as MeshInstance3D).is_visible_in_tree():
					capsule = true
	var v := BikeVisuals.current(bike)
	if capsule or not rig_ok:
		_errors += 1
	print("RIDE_SHOTS rider=%s capsule=%s bike=%s visual=%s at=%s" % ["rig" if rig_ok else "NONE", capsule, id,
			v.get_script().get_global_name() if v != null else "placeholder", at])


func _sheet(label: String) -> void:
	var bike: Node3D = _session.bike
	var tree := get_tree()
	tree.paused = true          # one instant from three cameras
	var xf := bike.global_transform
	var flat := Basis.looking_at(-(xf.basis.z * Vector3(1, 0, 1)).normalized(), Vector3.UP) if absf(xf.basis.z.y) < 0.95 else Basis.IDENTITY
	var views: Array = [null, Vector3(3.3, 0.5, -0.1), Vector3(-1.9, 0.9, -2.4)]
	var sheet := Image.create(CELL.x * views.size(), CELL.y, false, Image.FORMAT_RGB8)
	for v in views.size():
		if views[v] == null:
			_session.chase_camera.make_current()
		else:
			var target := xf.origin + Vector3(0.0, 0.25, 0.0)
			_cam.global_position = target + flat * (views[v] as Vector3)
			_cam.look_at(target, Vector3.UP)
			_cam.make_current()
		for i in 3:
			await tree.process_frame
		await RenderingServer.frame_post_draw
		var img := get_viewport().get_texture().get_image()
		img.resize(CELL.x, CELL.y, Image.INTERPOLATE_LANCZOS)
		img.convert(Image.FORMAT_RGB8)
		sheet.blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i(v * CELL.x, 0))
	_session.chase_camera.make_current()
	tree.paused = false
	var path := _out.path_join("%s.png" % label)
	print("saved %s err=%d" % [path, sheet.save_png(path)])

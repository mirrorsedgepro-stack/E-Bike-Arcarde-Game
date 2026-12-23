extends Node3D
## Rendered check of every roster bike with the rider mounted (needs a display
## or a virtual compositor - game/tests/bike_visual_shots.sh). One PNG per
## bike: right side | front three-quarter | rear three-quarter.
##
##   godot --path game --resolution 1600x900 res://tests/bike_visual_shots.tscn -- \
##         --out=../build/asset_shots/bikes [--only=id,id] [--kit=0..5]
##
## Extra sheets: <starter>_parts (scrape bar + stunt pegs + a wrap), one per
## wrap pattern, a steered / compressed pose, and close-ups of hands and feet.

const DT := 1.0 / 120.0
const CELL := Vector2i(960, 600)


## Scripted telemetry in front of the real bike's geometry (the bike is frozen).
class PoseBike:
	extends Node3D
	var real: Node
	var linear_velocity := Vector3.ZERO
	var angular_velocity := Vector3.ZERO
	var feet_off := 0.0
	var hands_off := 0.0
	var leg_out := 0.0
	var steer_angle := 0.0
	var steer := 0.0
	var throttle := 0.0
	var front_brake := 0.0
	var rear_brake := 0.0
	var body_lat := 0.0
	var body_fore := 0.0
	var crouch := 0.0
	var telemetry: Dictionary = {}

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_steer_angle() -> float:
		return steer_angle

	func get_steer_axis() -> Vector3:
		return real.get_steer_axis()

	func get_wheel_rest_position(wheel: int) -> Vector3:
		return real.get_wheel_rest_position(wheel)

	func get_wheel_transform(wheel: int) -> Transform3D:
		return real.get_wheel_transform(wheel)

	func get_wheel_radius(wheel: int) -> float:
		return real.get_wheel_radius(wheel)

	func get_spec() -> Dictionary:
		return real.get_spec()

	func pose(speed: float) -> void:
		linear_velocity = global_basis * Vector3(0.0, 0.0, -speed)
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"steer_angle": 0.0, "drift_angle": 0.0, "accel_long": 0.0,
			"airborne": false, "air_time": 0.0, "rider_offset": Vector3.ZERO, "crashed": false,
			"front_grounded": true, "rear_grounded": true, "front_surface": 0, "rear_surface": 0,
			"front_susp_velocity": 0.0, "rear_susp_velocity": 0.0,
		}


var _out := "user://bike_shots"
var _only: PackedStringArray = []
var _kit := 0
var _bike: Node3D
var _proxy: PoseBike
var _rig: RiderRig
var _camera: Camera3D
var _garage: Garage
var _com := 0.7
var _norider := false
var _markers: Array[Node3D] = []
var _extra_views: Array[PackedFloat64Array] = []


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
		elif arg.begins_with("--only="):
			_only = arg.trim_prefix("--only=").split(",")
		elif arg == "--norider":
			_norider = true
		elif arg.begins_with("--view="):
			# Extra sheet per bike: --view=x,y,z,target_h[,tx,tz] (camera offset from the target; repeatable).
			var f := arg.trim_prefix("--view=").split_floats(",")
			if f.size() >= 4:
				_extra_views.append(f)
		elif arg.begins_with("--kit="):
			_kit = arg.trim_prefix("--kit=").to_int()
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.use_path("user://test_bike_shots.json")     # never the real save
	_build_world()
	Garage.default_level_gates = false
	_garage = Garage.new()
	add_child(_garage)
	_bike = (load("res://bike/player_bike.tscn") as PackedScene).instantiate()
	add_child(_bike)
	_proxy = PoseBike.new()
	_proxy.real = _bike
	add_child(_proxy)
	_rig = RiderRig.new()
	_rig.kit_preset = _kit
	_rig.bike_path = NodePath("../../" + str(_proxy.name))
	_rig.foot_down_when_stopped = false
	_rig.auto_leg_out = false
	_bike.add_child(_rig)
	_rig.bind_bike(_proxy)
	_rig.set_physics_process(false)
	_run.call_deferred()


func _build_world() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-48.0, 140.0, 0.0)
	sun.shadow_enabled = true
	add_child(sun)
	var fill := DirectionalLight3D.new()
	fill.rotation_degrees = Vector3(-25.0, -60.0, 0.0)
	fill.light_energy = 0.45
	add_child(fill)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.62, 0.70, 0.80)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.75, 0.78, 0.85)
	env.ambient_light_energy = 0.75
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	add_child(world_env)
	var ground := StaticBody3D.new()
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(400.0, 1.0, 400.0)
	shape.shape = box
	ground.add_child(shape)
	var mesh := MeshInstance3D.new()
	var box_mesh := BoxMesh.new()
	box_mesh.size = box.size
	mesh.mesh = box_mesh
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.42, 0.42, 0.44)
	mesh.material_override = mat
	ground.add_child(mesh)
	ground.position.y = -0.5
	add_child(ground)
	_camera = Camera3D.new()
	_camera.fov = 34.0
	add_child(_camera)
	_camera.make_current()


func _run() -> void:
	for i in 10:
		await get_tree().physics_frame
	var ids: Array[StringName] = _garage.catalog.bike_order.duplicate()
	for id in ids:
		if not _only.is_empty() and not _only.has(String(id)):
			continue
		await _setup(id, {})
		await _sheet(String(id), [Vector3(3.9, 0.35, -0.05), Vector3(-2.5, 0.85, -2.8), Vector3(-2.2, 1.0, 3.0)], 0.75)
		await _closeups(String(id) + "_hands_feet")
		if not _extra_views.is_empty():
			var offs: Array = []
			var tgts: Array = []
			for f in _extra_views:
				offs.append(Vector3(f[0], f[1], f[2]))
				tgts.append(_bike.global_position * Vector3(1, 0, 1) + Vector3(f[4] if f.size() > 5 else 0.0, f[3], f[5] if f.size() > 5 else 0.0))
			await _sheet(String(id) + "_views", offs, 0.0, 1.0, tgts)
		var v := BikeVisuals.current(_bike)
		print("BIKE %s visual=%s tris=%d surfaces=%d" % [id, v.get_class() if v == null else v.get_script().get_global_name(),
				v.call(&"get_triangle_count") if v != null else 0,
				v.call(&"get_surface_count") if v != null and v.has_method(&"get_surface_count") else -1])
	if _only.is_empty() or _only.has("extras"):
		# Scrape bar + stunt pegs + a wrap on three tiers.
		for combo: Array in [[&"quokka_lx6", &"wrap_redback"], [&"yakka_1000", &"wrap_wattle"], [&"thylacine_mx60", &"wrap_works_stripe"], [&"esplanade_8", &"wrap_outback_camo"]]:
			await _setup(combo[0], {&"pegs": &"pegs_waxed", &"scrape_bar": &"scrape_bar_ti", &"wrap": combo[1], &"bars": &"bars_stunt"})
			await _sheet("%s_scrape_pegs_wrap" % combo[0], [Vector3(3.9, 0.35, -0.05), Vector3(-2.5, 0.85, -2.8), Vector3(-1.7, 0.7, 2.4)], 0.75)
		for wrap: StringName in [&"wrap_harbour_blue", &"wrap_galah", &"wrap_southern_cross", &"wrap_circuit_club"]:
			var on: StringName = &"thylacine_mx60" if wrap == &"wrap_circuit_club" else &"southerly_20"
			await _setup(on, {&"wrap": wrap})
			await _sheet("wrap_%s" % String(wrap).trim_prefix("wrap_"), [Vector3(3.9, 0.35, -0.05), Vector3(-2.5, 0.85, -2.8)], 0.75)
		# Steering + suspension: turned bars, compressed fork (the proxy steers the rider's hands too).
		await _setup(&"southerly_20", {})
		_proxy.steer_angle = 0.45
		var visual := BikeVisuals.current(_bike) as ProceduralBikeVisual
		if visual != null:
			visual.set_process(false)
			var front: Transform3D = _bike.get_wheel_transform(0)
			var rear: Transform3D = _bike.get_wheel_transform(1)
			var axis: Vector3 = _bike.get_steer_axis()
			front.origin += axis * 0.12
			rear.origin += Vector3(0.0, 0.10, 0.0)
			visual.apply_pose(front, rear, 0.45)
		for i in 60:
			_rig._physics_process(DT)
		await _sheet("pose_steer_compress", [Vector3(3.9, 0.35, -0.05), Vector3(-2.5, 0.85, -2.8), Vector3(-0.2, 2.4, -2.2)], 0.75)
		if visual != null:
			visual.set_process(true)
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		_garage.queue_free()
		save.call(&"save_file")      # nothing dirty left for the autoload to flush at exit
		for path: String in ["user://test_bike_shots.json", "user://test_bike_shots.json.tmp"]:
			if FileAccess.file_exists(path):
				DirAccess.remove_absolute(path)
	get_tree().quit(0)


# Makes the bike `id` with `loadout` fitted (no ownership needed), on the ground, rider seated.
func _setup(id: StringName, loadout: Dictionary) -> void:
	_garage._bikes[id] = {"parts": [] as Array[StringName], "loadout": loadout}
	_bike.set(&"freeze", false)
	_garage.apply_to_bike(_bike, id)
	_com = _bike.get_spec().geo.com_height
	_bike.call(&"reset_bike", Transform3D(Basis.IDENTITY, Vector3(0.0, _com + 0.02, 0.0)))
	for i in 40:
		await get_tree().physics_frame
	_bike.set(&"freeze", true)
	# Stand it straight, wheels on the ground.
	var lift := 0.0
	for w in 2:
		var axle: Vector3 = _bike.get_wheel_transform(w).origin
		lift += (float(_bike.get_wheel_radius(w)) - axle.y) * 0.5
	_bike.global_transform = Transform3D(Basis.IDENTITY, Vector3(0.0, lift, 0.0))
	_proxy.global_transform = _bike.global_transform
	_proxy.steer_angle = 0.0
	_proxy.pose(8.0)
	for i in 4:
		await get_tree().process_frame
	_rig.rebuild_mounts()
	_rig.recover()
	for i in 240:
		_rig._physics_process(DT)
	if _norider:
		# Bare bike with a ball on every mount and a 10 cm ruler at the rear axle (tuning aid).
		_rig.visible = false
		for old in _markers:
			old.queue_free()
		_markers.clear()
		var m := _rig.get_mounts()
		for p: Vector3 in [m.grip_left, m.grip_right, m.peg_left, m.peg_right, m.seat, m.tail_grab]:
			_marker(_bike.global_transform * p, 0.03, Color(1, 0.1, 0.8))
		for k in 13:
			_marker(Vector3(0.0, 0.1 * k, _bike.global_position.z + float(_bike.get_wheel_rest_position(1).z) + 0.75), 0.012 if k % 5 != 0 else 0.03, Color(1, 1, 0))
	for node in _bike.get_children():
		var placeholder := node.get_node_or_null(^"Rider") as Node3D
		if placeholder != null:
			placeholder.visible = false


# Right hand on its grip (from the front right), right foot, left foot.
func _closeups(label: String) -> void:
	var m := _rig.get_mounts()
	var xf := _bike.global_transform
	await _sheet(label, [Vector3(0.75, 0.45, -1.05), Vector3(1.35, 0.12, 0.1), Vector3(-1.35, 0.12, 0.1)], 0.0, 1.0,
			[xf * m.grip_right + Vector3(-0.15, 0, 0), xf * m.peg_right + Vector3(0, 0.12, 0), xf * m.peg_left + Vector3(0, 0.12, 0)])


func _marker(at: Vector3, radius: float, color: Color) -> void:
	var ball := MeshInstance3D.new()
	var sphere := SphereMesh.new()
	sphere.radius = radius
	sphere.height = radius * 2.0
	ball.mesh = sphere
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.no_depth_test = true
	ball.material_override = mat
	add_child(ball)
	ball.global_position = at
	_markers.append(ball)


func _sheet(label: String, views: Array, target_h: float, zoom := 1.0, targets: Array = []) -> void:
	var target := _bike.global_position + Vector3(0.0, target_h - _bike.global_position.y, 0.0)
	var sheet := Image.create(CELL.x * views.size(), CELL.y, false, Image.FORMAT_RGB8)
	for v in views.size():
		if v < targets.size():
			target = targets[v]
		_camera.global_position = target + (views[v] as Vector3) * zoom
		_camera.look_at(target, Vector3.UP)
		for i in 3:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var img := get_viewport().get_texture().get_image()
		img.resize(CELL.x, CELL.y, Image.INTERPOLATE_LANCZOS)
		img.convert(Image.FORMAT_RGB8)
		sheet.blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i(v * CELL.x, 0))
	DirAccess.make_dir_recursive_absolute(_out)
	var path := _out.path_join("%s.png" % label)
	print("saved %s err=%d" % [path, sheet.save_png(path)])

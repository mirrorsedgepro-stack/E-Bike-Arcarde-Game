extends Node3D
## Visual check of the rider rig (needs a display or a virtual compositor):
## poses the rider on a frozen PlayerBike with scripted telemetry and saves
## contact sheets (side view + three-quarter view) of the riding postures,
## the seven tricks, leg-out and a ragdoll.
##
##   godot --path game res://tests/rider_pose_shots.tscn -- --out=/tmp/shots [--preset=1]

const DT := 1.0 / 120.0
const CELL := Vector2i(640, 360)
const COLUMNS := 4


## Scripted telemetry in front of the real bike's geometry.
class PoseBike:
	extends Node3D
	var real: Node
	var linear_velocity := Vector3.ZERO
	var angular_velocity := Vector3.ZERO
	var feet_off := 0.0
	var hands_off := 0.0
	var leg_out := 0.0
	var steer := 0.0
	var telemetry: Dictionary = {}

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_steer_angle() -> float:
		return steer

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

	func pose(surface: int, speed: float) -> void:
		steer = 0.0
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"steer_angle": 0.0, "drift_angle": 0.0, "accel_long": 0.0,
			"airborne": false, "air_time": 0.0, "rider_offset": Vector3.ZERO, "crashed": false,
			"front_grounded": true, "rear_grounded": true, "front_surface": surface, "rear_surface": surface,
			"front_susp_velocity": 0.0, "rear_susp_velocity": 0.0,
		}


var _out := ""
var _bike: Node3D
var _proxy: PoseBike
var _rig: RiderRig
var _camera: Camera3D
var _com_height := 0.62
var _sheets: Array[Image] = []
var _cell := 0
var _labels: PackedStringArray = []


func _ready() -> void:
	var preset := 1
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
		elif arg.begins_with("--preset="):
			preset = arg.trim_prefix("--preset=").to_int()
	_build_world()
	_bike = (load("res://bike/player_bike.tscn") as PackedScene).instantiate()
	_bike.set(&"preset", preset)
	add_child(_bike)
	_bike.global_position = Vector3(0.0, _bike.get_spec().geo.com_height + 0.03, 0.0)
	_com_height = _bike.get_spec().geo.com_height
	_proxy = PoseBike.new()
	_proxy.real = _bike
	add_child(_proxy)
	_rig = RiderRig.new()
	_rig.bike_path = NodePath("../../" + str(_proxy.name))
	_rig.bail_pop_velocity = Vector3(0.0, 2.0, 0.0)
	_bike.add_child(_rig)
	_rig.bind_bike(_proxy)
	_rig.set_physics_process(false)
	_run.call_deferred()


func _build_world() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 35.0, 0.0)
	sun.shadow_enabled = true
	add_child(sun)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.62, 0.70, 0.80)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.75, 0.78, 0.85)
	env.ambient_light_energy = 0.7
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	add_child(world_env)
	var ground := StaticBody3D.new()
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(80.0, 1.0, 80.0)
	shape.shape = box
	ground.add_child(shape)
	var mesh := MeshInstance3D.new()
	var box_mesh := BoxMesh.new()
	box_mesh.size = box.size
	mesh.mesh = box_mesh
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.45, 0.40, 0.34)
	mesh.material_override = mat
	ground.add_child(mesh)
	ground.position.y = -0.5
	add_child(ground)
	_camera = Camera3D.new()
	_camera.fov = 42.0
	add_child(_camera)
	_camera.make_current()


## Bike on its wheels, leaned `lean` rad about the contact line, pitched `pitch`.
func _place(lean: float, pitch: float, height := 0.0) -> void:
	var basis := Basis(Vector3.BACK, -lean) * Basis(Vector3.RIGHT, pitch)
	_bike.global_transform = Transform3D(basis, Vector3(sin(lean) * _com_height, cos(lean) * _com_height + height, 0.0))
	_proxy.global_transform = _bike.global_transform
	_proxy.telemetry["rear_contact_point"] = Vector3(0.0, 0.0, _bike.get_wheel_rest_position(1).z)
	_proxy.telemetry["rear_contact_normal"] = Vector3.UP


func _settle(seconds: float) -> void:
	for i in roundi(seconds / DT):
		_rig._physics_process(DT)


func _run() -> void:
	# Let the real bike settle on its suspension once, then freeze it so it
	# can be posed (its wheel transforms keep their last simulated values).
	for i in 90:
		await get_tree().physics_frame
	_bike.set(&"freeze", true)
	_place(0.0, 0.0)
	for i in 4:
		await get_tree().process_frame
	# Hide the bike's own placeholder rider.
	for node in _bike.get_children():
		var placeholder := node.get_node_or_null(^"Rider") as Node3D
		if placeholder != null:
			placeholder.visible = false

	_proxy.pose(0, 12.0)
	_place(0.0, 0.0)
	_settle(1.0)
	await _shot("seated, asphalt")

	_proxy.pose(4, 12.0)
	_proxy.telemetry["front_susp_velocity"] = 1.2
	_proxy.telemetry["rear_susp_velocity"] = 1.2
	_settle(1.5)
	await _shot("standing, rough dirt")

	_proxy.pose(4, 12.0)
	_proxy.telemetry["rider_offset"] = Vector3(0.0, 0.0, 0.28)
	_proxy.telemetry["pitch_angle"] = 0.7
	_place(0.0, 0.7, 0.35)
	_settle(1.0)
	await _shot("wheelie, weight back")

	_proxy.pose(0, 16.0)
	_proxy.telemetry["lean_angle"] = deg_to_rad(38.0)
	_proxy.steer = deg_to_rad(4.0)
	_place(deg_to_rad(38.0), 0.0)
	_settle(1.0)
	await _shot("asphalt corner 38 deg")

	_proxy.pose(5, 10.0)
	_proxy.telemetry["lean_angle"] = deg_to_rad(36.0)
	_proxy.telemetry["drift_angle"] = deg_to_rad(10.0)
	_proxy.steer = deg_to_rad(-8.0)
	_place(deg_to_rad(36.0), 0.0)
	_settle(1.2)
	await _shot("leg-out, gravel slide")

	for id: StringName in TrickLibrary.IDS:
		_rig.recover()
		_proxy.pose(4, 12.0)
		_proxy.telemetry["airborne"] = true
		_proxy.telemetry["air_time"] = 0.6
		_proxy.telemetry["front_grounded"] = false
		_proxy.telemetry["rear_grounded"] = false
		_place(0.0, 0.0, 0.8)
		_settle(0.4)
		_rig.request_trick(id)
		_settle(1.0)
		await _shot(String(id))
		_rig.release_trick()
		_settle(1.0)

	# Half-way through a can-can (the arc over the seat) and a mirrored nac-nac.
	_rig.request_trick(&"can_can")
	_settle(0.20)
	await _shot("can_can, 55 % out")
	_rig.release_trick()
	_settle(1.2)
	_rig.request_trick(&"nac_nac", true)
	_settle(1.0)
	await _shot("nac_nac mirrored")
	_rig.release_trick()
	_settle(1.2)

	# Foot down at a standstill.
	_proxy.pose(0, 0.0)
	_proxy.telemetry["lean_angle"] = deg_to_rad(-6.0)
	_place(deg_to_rad(-6.0), 0.0)
	_settle(1.5)
	await _shot("stopped, foot down")

	# Ragdoll, 0.5 s after a 6 m/s bail (real physics).
	_proxy.pose(0, 6.0)
	_proxy.linear_velocity = Vector3(0.0, 0.0, -6.0)
	_place(0.0, 0.0)
	_settle(0.5)
	_rig.set_physics_process(true)
	_proxy.telemetry["crashed"] = true
	for i in 3:
		await get_tree().physics_frame
	var ragdoll := _rig.get_ragdoll()
	for i in 240:
		await get_tree().physics_frame
	if ragdoll != null:
		var p := ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position
		await _shot("ragdoll after 2 s", p + Vector3(0.0, 0.3, 0.0), true)
	_finish()


func _shot(label: String, target := Vector3.INF, single := false) -> void:
	if target == Vector3.INF:
		target = _bike.global_position + Vector3(0.0, 0.35, 0.0)
	var views: Array[Vector3] = [Vector3(3.3, 0.35, 0.1), Vector3(-2.1, 0.9, -2.5)]
	if single:
		views = [Vector3(2.4, 1.3, 1.8), Vector3(-2.2, 1.8, -1.8)]
	for v in views.size():
		_camera.global_position = target + views[v]
		_camera.look_at(target, Vector3.UP)
		for i in 3:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var img := get_viewport().get_texture().get_image()
		img.resize(CELL.x, CELL.y, Image.INTERPOLATE_LANCZOS)
		img.convert(Image.FORMAT_RGB8)
		while _sheets.size() <= v:
			_sheets.append(null)
		if _cell == 0 or _sheets[v] == null:
			_sheets[v] = Image.create(CELL.x * COLUMNS, CELL.y * 4, false, Image.FORMAT_RGB8)
		_sheets[v].blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i((_cell % COLUMNS) * CELL.x, (_cell / COLUMNS) * CELL.y))
	_labels.append("%d: %s" % [_cell, label])
	_cell += 1


func _finish() -> void:
	print("cells (row-major, %d columns): %s" % [COLUMNS, ", ".join(_labels)])
	if _out != "":
		DirAccess.make_dir_recursive_absolute(_out)
		var names := ["rider_side.png", "rider_quarter.png"]
		for v in _sheets.size():
			var err := _sheets[v].save_png(_out.path_join(names[v]))
			print("saved %s err=%d" % [_out.path_join(names[v]), err])
	get_tree().quit(0)

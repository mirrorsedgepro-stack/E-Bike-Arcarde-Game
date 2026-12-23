extends Node3D
## Rendered check of the wheelie stances and the grind stances (needs a
## display or a virtual compositor: game/tests/feel_stance_shots.sh).
## The rider is posed on a frozen PlayerBike with scripted telemetry (the
## method of rider_pose_shots.gd); one PNG per stance, three views side by side:
##
##   stance_<id>.png   foot_drag, knee_knock, knee_to_knee_hop, side_saddle, seat_stander
##   grind_<stance>.png   fifty_fifty, feeble, smith
##
##   godot --path game res://tests/feel_stance_shots.tscn -- --out=../build/feel_shots [--preset=1] [--pitch=40] [--mirror]

const DT := 1.0 / 120.0
const CELL := Vector2i(640, 540)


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
	var grind := {"grinding": false, "stance": &"fifty_fifty", "roll_error_deg": 0.0}
	var stance_offset := Vector3.ZERO

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_grind_state() -> Dictionary:
		return grind

	func set_stance_offset(offset: Vector3) -> void:
		stance_offset = offset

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

	func pose(speed: float) -> void:
		steer = 0.0
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"steer_angle": 0.0, "drift_angle": 0.0, "accel_long": 0.0,
			"airborne": false, "air_time": 0.0, "rider_offset": Vector3.ZERO, "crashed": false,
			"front_grounded": true, "rear_grounded": true, "front_surface": 0, "rear_surface": 0,
			"front_susp_velocity": 0.0, "rear_susp_velocity": 0.0,
		}


var _out := ""
var _bike: Node3D
var _proxy: PoseBike
var _rig: RiderRig
var _camera: Camera3D
var _rail: MeshInstance3D
var _pitch := 40.0
var _mirror := false
var _problems := 0


func _ready() -> void:
	var preset := 1
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
		elif arg.begins_with("--preset="):
			preset = arg.trim_prefix("--preset=").to_int()
		elif arg.begins_with("--pitch="):
			_pitch = arg.trim_prefix("--pitch=").to_float()
		elif arg == "--mirror":
			_mirror = true
	_build_world()
	_bike = (load("res://bike/player_bike.tscn") as PackedScene).instantiate()
	_bike.set(&"preset", preset)
	add_child(_bike)
	_bike.global_position = Vector3(0.0, _bike.get_spec().geo.com_height + 0.03, 0.0)
	_proxy = PoseBike.new()
	_proxy.real = _bike
	add_child(_proxy)
	# The bike's own rig (if the scene has one) would fight the posed one.
	for node in _bike.get_children():
		if node is RiderRig:
			node.queue_free()
	_rig = RiderRig.new()
	_rig.name = "ShotRig"
	_rig.bike_path = NodePath("../../" + str(_proxy.name))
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
	_rail = MeshInstance3D.new()
	var rail_mesh := BoxMesh.new()
	rail_mesh.size = Vector3(0.06, 0.06, 9.0)
	_rail.mesh = rail_mesh
	var rail_mat := StandardMaterial3D.new()
	rail_mat.albedo_color = Color(0.75, 0.77, 0.80)
	rail_mat.metallic = 0.8
	rail_mat.roughness = 0.3
	_rail.material_override = rail_mat
	_rail.visible = false
	add_child(_rail)
	_camera = Camera3D.new()
	_camera.fov = 40.0
	add_child(_camera)
	_camera.make_current()


## Wheelie: pitched `pitch` rad nose up, the rear tyre on the ground.
func _place_wheelie(pitch: float) -> void:
	var basis := Basis(Vector3.RIGHT, pitch)
	var rear: Vector3 = _bike.get_wheel_rest_position(1)
	var radius: float = _bike.get_wheel_radius(1)
	var origin := Vector3(0.0, radius, 0.0) - basis * rear
	origin.z = 0.0
	_bike.global_transform = Transform3D(basis, origin)
	_proxy.global_transform = _bike.global_transform
	var axle := _bike.global_transform * rear
	_proxy.telemetry["rear_contact_point"] = Vector3(axle.x, 0.0, axle.z)
	_proxy.telemetry["rear_contact_normal"] = Vector3.UP
	_proxy.telemetry["pitch_angle"] = pitch
	_proxy.telemetry["front_grounded"] = false
	_proxy.telemetry["rider_offset"] = Vector3(0.0, 0.0, 0.16)


## On a rail: rolled `roll` rad (+ = leaning right), pegs at rail height.
func _place_grind(roll: float, side: float) -> void:
	var basis := Basis(Vector3.BACK, -roll)
	var rear: Vector3 = _bike.get_wheel_rest_position(1)
	var peg := Vector3(-0.09 * side, rear.y - 0.03, 0.0)
	var rail_top := Vector3(0.0, 0.95, 0.0)
	_bike.global_transform = Transform3D(basis, rail_top - basis * peg)
	_proxy.global_transform = _bike.global_transform
	_rail.visible = true
	_rail.global_position = rail_top - Vector3(0.0, 0.03, 0.0)
	_proxy.telemetry["airborne"] = true
	_proxy.telemetry["air_time"] = 1.0
	_proxy.telemetry["front_grounded"] = false
	_proxy.telemetry["rear_grounded"] = false
	_proxy.telemetry["lean_angle"] = roll


func _settle(seconds: float) -> void:
	for i in roundi(seconds / DT):
		_rig._physics_process(DT)


func _run() -> void:
	for i in 90:
		await get_tree().physics_frame
	_bike.set(&"freeze", true)
	for i in 4:
		await get_tree().process_frame
	for node in _bike.get_children():
		var placeholder := node.get_node_or_null(^"Rider") as Node3D
		if placeholder != null:
			placeholder.visible = false

	var pitch := deg_to_rad(_pitch)
	for id: StringName in StanceLibrary.WHEELIE_IDS:
		_rig.recover()
		_proxy.pose(9.0)
		_place_wheelie(pitch)
		_settle(1.0)
		var taken := _rig.request_stance(id, _mirror)
		_settle(1.2)
		var st := _rig.get_stance_state()
		var limbs := _rig.get_limb_state()
		print("stance %s: taken=%s phase=%d feet_on=%d hands_on=%d bike feet_off=%.2f offset=%s" % [
			id, taken, st.phase, limbs.feet_on, limbs.hands_on, _proxy.feet_off, _proxy.stance_offset])
		if not taken or int(st.phase) != StanceController.Phase.HELD:
			_problems += 1
			print("problem: %s was not held" % id)
		await _shot("stance_%s" % id)
		_rig.release_stance()
		_settle(1.0)

	for item: Array in [[&"fifty_fifty", 4.0], [&"feeble", 17.0], [&"smith", -17.0]]:
		var id: StringName = item[0]
		var roll := deg_to_rad(float(item[1])) * (-1.0 if _mirror else 1.0)
		_rig.recover()
		_proxy.pose(7.0)
		_proxy.grind = {"grinding": true, "stance": id, "roll_error_deg": rad_to_deg(roll)}
		# The bike hangs to the right of the rail (side = +1): leaning right is
		# away from the rail (feeble), leaning left is over it (smith).
		_place_grind(roll, -1.0 if _mirror else 1.0)
		_settle(1.2)
		var g := _rig.get_grind_pose_state()
		print("grind %s: weight=%.2f side=%.1f shown=%s" % [id, g.weight, g.side, g.stance])
		if g.stance != id or float(g.weight) < 0.99:
			_problems += 1
			print("problem: grind stance %s not shown" % id)
		await _shot("grind_%s" % id)
	print("FEEL STANCE SHOTS: %s (%d problems)" % ["OK" if _problems == 0 else "PROBLEMS", _problems])
	get_tree().quit(0 if _problems == 0 else 1)


func _shot(file: String) -> void:
	var target := _bike.global_position + Vector3(0.0, 0.30, 0.0)
	var views: Array[Vector3] = [Vector3(3.6, 0.5, 0.2), Vector3(-2.3, 1.0, -2.7), Vector3(1.9, 1.3, 3.0)]
	var sheet := Image.create(CELL.x * views.size(), CELL.y, false, Image.FORMAT_RGB8)
	for v in views.size():
		_camera.global_position = target + views[v]
		_camera.look_at(target, Vector3.UP)
		for i in 3:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var img := get_viewport().get_texture().get_image()
		# Centre crop to the cell's aspect, then scale.
		var want_w := int(img.get_height() * float(CELL.x) / float(CELL.y))
		if want_w < img.get_width():
			img = img.get_region(Rect2i((img.get_width() - want_w) / 2, 0, want_w, img.get_height()))
		img.resize(CELL.x, CELL.y, Image.INTERPOLATE_LANCZOS)
		img.convert(Image.FORMAT_RGB8)
		sheet.blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i(v * CELL.x, 0))
	if _out != "":
		DirAccess.make_dir_recursive_absolute(_out)
		var path := _out.path_join(file + ".png")
		var err := sheet.save_png(path)
		print("saved %s err=%d" % [path, err])
		if err != OK:
			_problems += 1

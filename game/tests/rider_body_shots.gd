extends Node3D
## Rendered check of the rider's body (needs a display or a virtual
## compositor): the full-body mesh and its physical layer on a frozen
## PlayerBike with scripted motion and controls. One PNG per pose, three views
## side by side (right side | rear chase | front three-quarter).
##
##   godot --path game --resolution 1600x900 res://tests/rider_body_shots.tscn -- \
##         --out=../build/rider_shots [--preset=0..3] [--tag=name] [--kit=0..5]
##
## Poses: seated, hard braking, hard acceleration, wheelie, full lean in a
## corner, standing airborne, landing, mid-trick (superman, can-can), stopped
## with a foot down, ragdoll, re-seat blend, and a remote player's rider
## (RemoteBikeProxy fed with snapshots) near and at LOD distance.

const DT := 1.0 / 120.0
const CELL := Vector2i(800, 450)
const P := preload("res://net/net_protocol.gd")


## Scripted telemetry, motion and controls in front of the real bike's geometry.
class PoseBike:
	extends Node3D
	var real: Node
	var linear_velocity := Vector3.ZERO
	var angular_velocity := Vector3.ZERO
	var feet_off := 0.0
	var hands_off := 0.0
	var leg_out := 0.0
	var steer_angle := 0.0
	# The controls, named as on EBikeBody3D.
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

	func pose(surface: int, speed: float) -> void:
		steer_angle = 0.0
		steer = 0.0; throttle = 0.0; front_brake = 0.0; rear_brake = 0.0
		body_lat = 0.0; body_fore = 0.0; crouch = 0.0
		linear_velocity = global_basis * Vector3(0.0, 0.0, -speed)
		angular_velocity = Vector3.ZERO
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"steer_angle": 0.0, "drift_angle": 0.0, "accel_long": 0.0,
			"airborne": false, "air_time": 0.0, "rider_offset": Vector3.ZERO, "crashed": false,
			"front_grounded": true, "rear_grounded": true, "front_surface": surface, "rear_surface": surface,
			"front_susp_velocity": 0.0, "rear_susp_velocity": 0.0,
		}


var _origin := Vector3.ZERO
var _out := "user://rider_shots"
var _tag := "bike"
var _bike: Node3D
var _proxy: PoseBike
var _rig: RiderRig
var _camera: Camera3D
var _com_height := 0.62
var _notes: PackedStringArray = []


func _ready() -> void:
	var preset := 0
	var kit := 0
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
		elif arg.begins_with("--preset="):
			preset = arg.trim_prefix("--preset=").to_int()
		elif arg.begins_with("--tag="):
			_tag = arg.trim_prefix("--tag=")
		elif arg.begins_with("--kit="):
			kit = arg.trim_prefix("--kit=").to_int()
		elif arg.begins_with("--origin="):
			# Away from the world origin (a ragdoll is posed in world space).
			var parts := arg.trim_prefix("--origin=").split_floats(",")
			_origin = Vector3(parts[0], 0.0, parts[1] if parts.size() > 1 else 0.0)
	_build_world()
	_bike = (load("res://bike/player_bike.tscn") as PackedScene).instantiate()
	_bike.set(&"preset", preset)
	add_child(_bike)
	_com_height = _bike.get_spec().geo.com_height
	_bike.global_position = _origin + Vector3(0.0, _com_height + 0.03, 0.0)
	_proxy = PoseBike.new()
	_proxy.real = _bike
	add_child(_proxy)
	_rig = RiderRig.new()
	_rig.kit_preset = kit
	_rig.bike_path = NodePath("../../" + str(_proxy.name))
	_rig.bail_pop_velocity = Vector3(0.0, 2.0, 0.0)
	_bike.add_child(_rig)
	_rig.bind_bike(_proxy)
	_rig.set_physics_process(false)
	_run.call_deferred()


func _build_world() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-48.0, 140.0, 0.0)
	sun.shadow_enabled = true
	add_child(sun)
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
	_camera.fov = 40.0
	add_child(_camera)
	_camera.make_current()


## Bike on its wheels, leaned `lean` rad about the contact line, pitched `pitch`
## about the rear contact patch.
func _place(lean: float, pitch: float, height := 0.0) -> void:
	var basis := Basis(Vector3.BACK, -lean) * Basis(Vector3.RIGHT, pitch)
	var rear_z: float = _bike.get_wheel_rest_position(1).z
	var lift := sin(pitch) * rear_z
	_bike.global_transform = Transform3D(basis, _origin + Vector3(sin(lean) * _com_height, cos(lean) * _com_height + height + lift + 0.03, 0.0))
	_proxy.global_transform = _bike.global_transform
	_proxy.telemetry["rear_contact_point"] = _origin + Vector3(0.0, 0.0, rear_z)
	_proxy.telemetry["rear_contact_normal"] = Vector3.UP
	_proxy.telemetry["lean_angle"] = lean
	_proxy.telemetry["pitch_angle"] = pitch


## Runs the rig for `seconds`; `accel` (bike axes, m/s^2) is what the bike does
## each tick (its velocity really changes, so the rig measures it).
func _run_for(seconds: float, accel := Vector3.ZERO, gravity_fall := false) -> void:
	for i in roundi(seconds / DT):
		var a := _proxy.global_basis * accel
		if gravity_fall:
			a += Vector3.DOWN * 9.81
		_proxy.linear_velocity += a * DT
		_rig._physics_process(DT)


func _run() -> void:
	for i in 90:
		await get_tree().physics_frame
	_bike.set(&"freeze", true)
	_place(0.0, 0.0)
	for i in 4:
		await get_tree().process_frame
	# The rig is bound to the scripted proxy, so hide the real bike's own
	# placeholder rider by hand (the rig does it for the bike it is bound to).
	for node in _bike.get_children():
		var placeholder := node.get_node_or_null(^"Rider") as Node3D
		if placeholder != null:
			placeholder.visible = false
	var mi := _rig.get_mesh_instance()
	var far := _rig.get_mesh_instance(true)
	if OS.get_cmdline_user_args().has("--nofar"):
		far.visible = false
	if OS.get_cmdline_user_args().has("--quick"):
		_proxy.pose(0, 22.0)
		_place(0.0, -0.05)
		_run_for(0.6)
		_proxy.front_brake = 1.0
		_run_for(0.45, Vector3(0.0, 0.0, 9.0))
		await _shot("q_braking")
		get_tree().quit(0)
		return
	print("MESH lod0 %d triangles, lod1 %d triangles, surfaces %d, bones %d" % [
		RiderMeshBuilder.triangle_count(mi.mesh), RiderMeshBuilder.triangle_count(far.mesh),
		mi.mesh.get_surface_count(), _rig.get_skeleton().get_bone_count()])

	# 1. Seated, steady 12 m/s on tarmac.
	_proxy.pose(0, 12.0)
	_place(0.0, 0.0)
	_run_for(1.5)
	await _shot("01_seated")
	await _closeup("01b_closeup_hands_feet")

	# 2. Hard braking: 9 m/s^2, both levers.
	_proxy.pose(0, 22.0)
	_place(0.0, -0.05)
	_run_for(0.6)
	_proxy.front_brake = 1.0
	_proxy.rear_brake = 0.6
	_proxy.telemetry["accel_long"] = -9.0
	_run_for(0.45, Vector3(0.0, 0.0, 9.0))
	_note("braking: frame accel %s, torso pitch %.2f rad, dyn pitch %.3f, pelvis dz %.3f" % [
		_rig.get_frame_acceleration(), _rig.get_torso_pitch(), _rig.get_dynamics().torso_pitch, _rig.get_dynamics().pelvis.z])
	await _shot("02_braking")
	await _closeup("02b_closeup_brake_fingers")

	# 3. Hard acceleration: 7 m/s^2, full throttle.
	_proxy.pose(0, 6.0)
	_place(0.0, 0.03)
	_run_for(0.6)
	_proxy.throttle = 1.0
	_proxy.telemetry["accel_long"] = 7.0
	_run_for(0.5, Vector3(0.0, 0.0, -7.0))
	_note("throttle: frame accel %s, torso pitch %.2f rad, dyn pitch %.3f, pelvis dz %.3f" % [
		_rig.get_frame_acceleration(), _rig.get_torso_pitch(), _rig.get_dynamics().torso_pitch, _rig.get_dynamics().pelvis.z])
	await _shot("03_accel")
	await _closeup("03b_closeup_throttle_wrist")

	# 4. Wheelie: weight back, 35 degrees.
	_proxy.pose(0, 9.0)
	_place(0.0, 0.0)
	_run_for(0.4)
	_proxy.throttle = 0.8
	_proxy.body_fore = -1.0
	_proxy.telemetry["rider_offset"] = Vector3(0.0, 0.0, 0.26)
	_proxy.telemetry["front_grounded"] = false
	_place(0.0, deg_to_rad(35.0))
	_proxy.linear_velocity = Vector3(0.0, 0.0, -9.0)
	_run_for(1.0, Vector3.ZERO)
	await _shot("04_wheelie")

	# 5. Full lean in a corner: 42 degrees at 22 m/s, hanging off.
	_proxy.pose(0, 22.0)
	_place(0.0, 0.0)
	_run_for(0.3)
	var lean := deg_to_rad(42.0)
	_place(lean, 0.0)
	_proxy.linear_velocity = Vector3(0.0, 0.0, -22.0)
	_proxy.body_lat = 1.0
	_proxy.steer = 0.4
	_proxy.steer_angle = deg_to_rad(2.5)
	_proxy.telemetry["rider_offset"] = Vector3(0.13, 0.0, 0.0)
	_proxy.telemetry["speed"] = 22.0
	# Coordinated turn: centripetal g tan(lean), horizontal, toward the inside.
	for i in roundi(1.5 / DT):
		_proxy.linear_velocity += Vector3.RIGHT * (9.81 * tan(lean) * DT)
		_rig._physics_process(DT)
	_note("corner: frame accel %s (pressed down, not sideways), torso roll %.2f rad" % [_rig.get_frame_acceleration(), _rig.get_torso_roll()])
	await _shot("05_corner")

	# 6. Standing in the air (free fall: unweighted).
	_proxy.pose(4, 14.0)
	_place(0.0, 0.08, 1.2)
	_proxy.telemetry["airborne"] = true
	_proxy.telemetry["air_time"] = 0.5
	_proxy.telemetry["front_grounded"] = false
	_proxy.telemetry["rear_grounded"] = false
	_run_for(0.7, Vector3.ZERO, true)
	_note("airborne: frame accel %s, pelvis dy %.3f, stance %.2f" % [_rig.get_frame_acceleration(), _rig.get_dynamics().pelvis.y, _rig.get_stance()])
	await _shot("06_airborne")

	# 7. Landing: 45 m/s^2 for 0.1 s.
	_proxy.telemetry["airborne"] = false
	_proxy.telemetry["front_grounded"] = true
	_proxy.telemetry["rear_grounded"] = true
	_place(0.0, 0.0)
	_proxy.telemetry["front_susp_velocity"] = 1.5
	_proxy.telemetry["rear_susp_velocity"] = 1.5
	_run_for(0.10, Vector3(0.0, 45.0, 0.0))
	_run_for(0.06)
	_note("landing: pelvis dy %.3f" % _rig.get_dynamics().pelvis.y)
	await _shot("07_landing")

	# 8. Tricks.
	for id: StringName in [&"superman", &"can_can", &"no_footer"]:
		_rig.recover()
		_proxy.pose(4, 12.0)
		_proxy.telemetry["airborne"] = true
		_proxy.telemetry["air_time"] = 0.6
		_proxy.telemetry["front_grounded"] = false
		_proxy.telemetry["rear_grounded"] = false
		_place(0.0, 0.0, 1.2)
		_run_for(0.4, Vector3.ZERO, true)
		_rig.request_trick(id)
		_run_for(0.8, Vector3.ZERO, true)
		await _shot("08_trick_" + String(id))
		_rig.release_trick()
		_run_for(1.0, Vector3.ZERO, true)

	# 9. Stopped, a foot down.
	_rig.recover()
	_proxy.pose(0, 0.0)
	_place(deg_to_rad(-6.0), 0.0)
	_run_for(1.5)
	await _shot("09_foot_down")

	# 10. Standing on rough dirt.
	_proxy.pose(5, 11.0)
	_place(0.0, 0.0)
	_proxy.telemetry["front_susp_velocity"] = 1.2
	_proxy.telemetry["rear_susp_velocity"] = 1.2
	_run_for(1.5)
	await _shot("10_standing_dirt")

	# 11. Ragdoll, 0.8 s after a 6 m/s bail (real physics), then the re-seat blend.
	_proxy.pose(0, 6.0)
	_place(0.0, 0.0)
	_run_for(0.5)
	_proxy.linear_velocity = Vector3(0.0, 0.0, -1.2)
	_rig.set_physics_process(true)
	_proxy.telemetry["crashed"] = true
	for i in 3:
		await get_tree().physics_frame
	var ragdoll := _rig.get_ragdoll()
	for i in 200:
		await get_tree().physics_frame
	if ragdoll != null:
		var p := ragdoll.bodies[RiderRagdoll.Seg.PELVIS].global_position
		await _shot("11_ragdoll", p + Vector3(0.0, 0.2, 0.0), 1.2)
		_note("ragdoll: pelvis %.2f m from the bike" % p.distance_to(_bike.global_position))
	_proxy.telemetry["crashed"] = false
	var blend_ticks := 0
	for i in 60:
		await get_tree().physics_frame
		if _rig.is_reseating():
			blend_ticks += 1
			if blend_ticks == 26:
				await _shot("12_reseat_blend")
	_note("re-seat blend ran for %d ticks" % blend_ticks)
	for i in 60:
		await get_tree().physics_frame
	await _shot("13_reseated")
	_rig.set_physics_process(false)
	await _remote_shots()
	for line in _notes:
		print(line)
	get_tree().quit(0)


# A remote player: RemoteBikeProxy fed with 20 Hz snapshots of a bike riding a
# 30 m circle, the rider attached the way NetWorldView does it.
func _remote_shots() -> void:
	_bike.visible = false
	var remote := RemoteBikeProxy.new()
	remote.entity_id = 3
	add_child(remote)
	remote.set_spec(_bike.get_spec())
	var rig := RiderRig.new()
	rig.name = "RiderRig"
	remote.add_child(rig)
	rig.remove_from_group(&"player_rider")
	rig.bind_bike(remote)
	remote.visual.set_rider_placeholder_visible(false)
	var snap := NetBikeSnapshot.new()
	var radius := 30.0
	var speed := 14.0
	var lean := atan(speed * speed / (radius * 9.81))
	var now_ms := 100000.0
	var sent_ms := 0.0
	var angle := 0.0
	var shots := {150: "14_remote_near", 330: "15_remote_far_lod1"}
	for frame in 340:
		await get_tree().physics_frame
		now_ms += DT * 1000.0
		angle += speed / radius * DT
		if now_ms - sent_ms >= 50.0:
			sent_ms = now_ms
			var heading := Basis(Vector3.UP, -angle)
			var pos := Vector3(-cos(angle) * radius, _com_height * cos(lean), -sin(angle) * radius) + Vector3(radius, 0.0, 30.0)
			pos += heading * Vector3(sin(lean) * _com_height, 0.0, 0.0)
			var basis := heading * Basis(Vector3.BACK, -lean)
			snap.seq += 1
			snap.time_ms = int(now_ms)
			snap.set_position(pos)
			snap.rot = basis.get_rotation_quaternion()
			snap.lin_vel = heading * Vector3(0.0, 0.0, -speed)
			snap.ang_vel = Vector3(0.0, -speed / radius, 0.0)
			snap.steer = 0.04
			snap.fork = 0.35
			snap.shock = 0.38
			snap.spin_front = speed / 0.34
			snap.spin_rear = speed / 0.34
			snap.throttle = 0.4
			snap.flags = P.BF_FRONT_GROUNDED | P.BF_REAR_GROUNDED
			snap.rider_offset = Vector3(0.08, 0.0, 0.0)
			remote.push_snapshot(snap, now_ms, Vector3.ZERO)
		remote.advance(now_ms, DT)
		if shots.has(frame):
			var target := remote.global_position + Vector3(0.0, 0.45, 0.0)
			var far := frame > 200
			if far:
				# Park the camera at LOD distance for a moment first, so the rig's
				# housekeeping has seen it.
				_camera.global_position = target + remote.global_basis * Vector3(26.0, 4.0, -8.0)
				_camera.look_at(target, Vector3.UP)
			# The feed stops while the pictures are taken: freeze the rig too.
			rig.set_physics_process(false)
			var accel := rig.get_frame_acceleration()
			await _shot(shots[frame], target, 1.0, remote, 12.0 if far else 1.0)
			rig.set_physics_process(true)
			if not far:
				_note("remote: is_remote %s, kit %d, frame accel %s, torso roll %.2f" % [rig.is_remote(), rig.kit_preset, accel, rig.get_torso_roll()])
				_camera.global_position = remote.global_position + Vector3(60.0, 6.0, 0.0)
			else:
				_note("remote far: mesh lod1 visible range from %.0f m" % rig.get_mesh_instance(true).visibility_range_begin)


## Right hand on the grip | left hand | boots on the pegs.
func _closeup(label: String) -> void:
	var xf := _bike.global_transform
	var grip_r := xf * _rig.get_grip_position(true)
	var grip_l := xf * _rig.get_grip_position(false)
	var foot := xf * _rig.get_bone_position(RiderRig.B.FOOT_R)
	var views: Array = [
		[grip_r, Vector3(0.55, 0.30, -0.15)],
		[grip_l, Vector3(-0.35, 0.35, 0.45)],
		[foot + Vector3(0.0, 0.12, 0.0), Vector3(0.95, 0.15, -0.25)],
	]
	var sheet := Image.create(CELL.x * views.size(), CELL.y, false, Image.FORMAT_RGB8)
	for v in views.size():
		_camera.fov = 40.0
		_camera.global_position = views[v][0] + xf.basis * views[v][1]
		_camera.look_at(views[v][0], Vector3.UP)
		for i in 3:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var img := get_viewport().get_texture().get_image()
		img.resize(CELL.x, CELL.y, Image.INTERPOLATE_LANCZOS)
		img.convert(Image.FORMAT_RGB8)
		sheet.blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i(v * CELL.x, 0))
	DirAccess.make_dir_recursive_absolute(_out)
	var path := _out.path_join("%s_%s.png" % [_tag, label])
	print("saved %s err=%d" % [path, sheet.save_png(path)])


func _note(line: String) -> void:
	_notes.append("NOTE %s: %s" % [_tag, line])


func _shot(label: String, target := Vector3.INF, zoom := 1.0, frame_of: Node3D = null, distance_scale := 1.0) -> void:
	if frame_of == null:
		frame_of = _bike
	if target == Vector3.INF:
		target = _bike.global_position + Vector3(0.0, 0.45, 0.0)
	var yaw := Basis(Vector3.UP, frame_of.global_basis.get_euler().y)
	var views: Array[Vector3] = [Vector3(2.5, 0.55, -0.1), Vector3(0.6, 1.25, 2.7), Vector3(-1.7, 0.75, -2.0)]
	var sheet := Image.create(CELL.x * views.size(), CELL.y, false, Image.FORMAT_RGB8)
	for v in views.size():
		_camera.global_position = target + yaw * (views[v] * zoom * distance_scale)
		_camera.look_at(target, Vector3.UP)
		_camera.fov = 40.0 / (distance_scale if distance_scale > 1.0 else 1.0) * (1.6 if distance_scale > 1.0 else 1.0)
		for i in 3:
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		var img := get_viewport().get_texture().get_image()
		img.resize(CELL.x, CELL.y, Image.INTERPOLATE_LANCZOS)
		img.convert(Image.FORMAT_RGB8)
		sheet.blit_rect(img, Rect2i(Vector2i.ZERO, CELL), Vector2i(v * CELL.x, 0))
	DirAccess.make_dir_recursive_absolute(_out)
	var path := _out.path_join("%s_%s.png" % [_tag, label])
	var err := sheet.save_png(path)
	print("saved %s err=%d" % [path, err])

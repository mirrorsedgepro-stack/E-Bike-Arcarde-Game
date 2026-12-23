extends Node
## Render smoke test of the rider in the real testbed (needs a display or a
## virtual compositor): rides off the kicker holding a superman into the
## landing and saves screenshots of the run-up, the trick, the bail and the
## settled ragdoll.
##
##   godot --path game res://tests/rider_render_check.tscn -- --out=/tmp/shots

const KICKER_X := -70.0

var _testbed: Testbed
var _bike: EBikeBody3D
var _rig: RiderRig
var _out := ""
var _time := 0.0
var _air := 0.0
var _bail_time := -1.0
var _pending: Array[String] = []
var _taken := {}
var _frames := 0
var _frame_usec := 0
var _camera: Camera3D


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	_rig = get_tree().get_first_node_in_group(&"player_rider") as RiderRig
	if _rig == null:
		_rig = RiderRig.new()
		_bike.add_child(_rig)
	_rig.bailed.connect(func(_reason: StringName) -> void: _bail_time = _time)
	var com_height: float = _bike.get_spec().geo.com_height
	_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(KICKER_X, com_height + 0.03, -30.0)))
	# A closer camera than the chase cam, off to the side.
	_camera = Camera3D.new()
	_camera.fov = 50.0
	add_child(_camera)
	_camera.make_current()


func _physics_process(delta: float) -> void:
	_time += delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	var f := -xf.basis.z
	var steer := clampf(-(xf.origin.x - KICKER_X) * 0.08 - atan2(f.x, -f.z) * 0.9, -0.35, 0.35)
	if _rig.is_ragdolled():
		_bike.set_input(0.0, 0.0, 0.4, 0.4)
	elif t.airborne:
		_air += delta
		var error: float = deg_to_rad(-4.0) - float(t.pitch_angle)
		_bike.set_input(0.0, clampf(error * 6.0, 0.0, 1.0), 0.0, 0.0, 0.0, clampf(error * 5.0, -1.0, 1.0), 0.0)
		if _air > 0.06 and _rig.get_trick_state().phase == 0:
			_rig.request_trick(&"superman")
	else:
		_bike.set_input(steer, 0.75, 0.0, 0.0)

	if _time > 2.0:
		_want("0_runup")
	if _air > 0.75:
		_want("1_superman")
	if _bail_time > 0.0 and _time - _bail_time > 0.25:
		_want("2_bail")
	if _bail_time > 0.0 and _time - _bail_time > 0.8:
		_want("3_tumble")
	if _bail_time > 0.0 and _time - _bail_time > 3.5:
		_want("4_settled")
		if _pending.is_empty():
			print("render frames %d, avg %.2f ms" % [_frames, _frame_usec / 1000.0 / maxi(_frames, 1)])
			get_tree().quit(0)


func _want(shot: String) -> void:
	if not _taken.has(shot):
		_taken[shot] = true
		_pending.append(shot)


func _process(delta: float) -> void:
	_frames += 1
	_frame_usec += int(delta * 1e6)
	var target := _bike.global_position
	if _rig.is_ragdolled() and _rig.get_ragdoll() != null:
		target = _rig.get_ragdoll().bodies[RiderRagdoll.Seg.PELVIS].global_position
	_camera.global_position = target + Vector3(3.2, 1.2, 1.6)
	_camera.look_at(target + Vector3(0.0, 0.3, 0.0), Vector3.UP)
	if not _pending.is_empty():
		_save.call_deferred(_pending.pop_front())


func _save(shot: String) -> void:
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	img.resize(960, 540, Image.INTERPOLATE_LANCZOS)
	if _out != "":
		DirAccess.make_dir_recursive_absolute(_out)
		var path := _out.path_join("rider_testbed_%s.png" % shot)
		print("screenshot %s err=%d" % [path, img.save_png(path)])

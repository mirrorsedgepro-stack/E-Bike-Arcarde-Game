extends SceneTree
## PedCrowdRenderer test.
##
## Headless (resource / shader / instance bookkeeping, no pixels):
##   godot --headless --path game -s res://tests/ped_visual_test.gd
## With a display (virtual compositor is fine) it also renders ~200 figures,
## measures the frame time and saves screenshots:
##   godot --path game -s res://tests/ped_visual_test.gd -- --out=/tmp/shots [--seconds=8] [--count=200]

const S := preload("res://ai/pedestrians/ped_state.gd")

var t := NetTestUtil.new()
var crowd: PedCrowdRenderer
var out_dir := ""
var seconds := 8.0
var count := 200
var headless := true

# simulated proxies
var p_id := PackedInt32Array()
var p_pos := PackedVector3Array()
var p_yaw := PackedFloat32Array()
var p_speed := PackedFloat32Array()
var p_state := PackedInt32Array()
var _elapsed := 0.0
var _frames := 0
var _frame_ms := PackedFloat32Array()
var _cpu_us := PackedFloat32Array()
var _last_usec := 0
var _shots := 0
var _cam: Camera3D
var _phase := 0


func _initialize() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			out_dir = arg.trim_prefix("--out=")
		elif arg.begins_with("--seconds="):
			seconds = arg.trim_prefix("--seconds=").to_float()
		elif arg.begins_with("--count="):
			count = arg.trim_prefix("--count=").to_int()
	headless = DisplayServer.get_name() == "headless"
	crowd = PedCrowdRenderer.new()
	crowd.auto_camera = false
	root.add_child(crowd)
	_logic_cases()
	if headless:
		t.finish(self, "ped_visual_test (headless)")
		return
	_build_scene()
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	_last_usec = Time.get_ticks_usec()


func _logic_cases() -> void:
	t.begin("mesh + shader + skins build")
	var mesh := PedFigureMesh.build()
	var arrays := mesh.surface_get_arrays(0)
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var uv: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
	var uv2: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV2]
	var tris := verts.size() / 3
	if arrays[Mesh.ARRAY_INDEX] != null and (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size() > 0:
		tris = (arrays[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
	t.check(tris > 100 and tris <= 200, "%d triangles" % tris)
	var parts := {}
	var classes := {}
	var lo := Vector3(INF, INF, INF)
	var hi := -lo
	for i: int in verts.size():
		parts[int(uv[i].x * 16.0)] = true
		classes[int(uv2[i].x * 8.0)] = true
		lo = lo.min(verts[i])
		hi = hi.max(verts[i])
	t.eq(parts.size(), 10, "body parts")
	t.eq(classes.size(), 5, "material classes")
	t.near(lo.y, 0.0, 0.01, "feet on the ground")
	t.near(hi.y, PedFigureMesh.HEIGHT, 0.03, "height")
	crowd.begin_frame(0.0)               # builds the default skins on first use
	crowd.end_frame()
	t.eq(crowd.skins.size(), 3, "default skins")
	var code := PedCrowdRenderer.SHADER.code
	t.check(code.contains("INSTANCE_CUSTOM") and code.contains("u_time"), "shader does not read the instance data")
	for sk: PedSkin in crowd.skins:
		t.check(sk.material is ShaderMaterial and (sk.material as ShaderMaterial).shader == PedCrowdRenderer.SHADER, "skin material")
	t.note("%d triangles, %d vertices, 10 parts, 5 colour classes, 3 skins" % [tris, verts.size()])

	t.begin("instances: slots, culling, cap, release")
	crowd.max_distance = 100.0
	crowd.camera_position = Vector3.ZERO
	crowd.begin_frame(0.016)
	for i: int in 50:
		crowd.push(300 + i, Vector3(i * 1.0, 0.0, -5.0), 0.3, 1.4, S.encode(S.WALK, i % 8, false))
	crowd.push(999, Vector3(500.0, 0.0, 0.0), 0.0, 1.0, S.encode(S.WALK, 0, false))      # too far
	crowd.push(998, Vector3(1.0, 0.0, 0.0), 0.0, 0.0, S.encode(S.ABSENT, 0, false))      # absent
	crowd.end_frame()
	t.eq(crowd.drawn, 50, "drawn")
	var total := 0
	for mm: MultiMesh in crowd._mm:
		total += mm.visible_instance_count
		t.eq(mm.instance_count, crowd.max_visible, "instance buffer size")
	t.eq(total, 50, "visible instances over the batches")
	var calls_moving := 0
	crowd.begin_frame(0.016)
	for i: int in 50:
		crowd.push(300 + i, Vector3(i * 1.0, 0.0, -5.0 - 0.02), 0.3, 1.4, S.encode(S.WALK, i % 8, false))
	crowd.end_frame()
	calls_moving = crowd.rs_calls
	crowd.begin_frame(0.016)
	for i: int in 50:
		crowd.push(300 + i, Vector3(i * 1.0, 0.0, -5.02), 0.3, 0.0, S.encode(S.SPECTATE, i % 8, false))
	crowd.end_frame()
	crowd.begin_frame(0.016)
	for i: int in 50:
		crowd.push(300 + i, Vector3(i * 1.0, 0.0, -5.02), 0.3, 0.0, S.encode(S.SPECTATE, i % 8, false))
	crowd.end_frame()
	# (the frame above still eases out of the walk; one more is fully static)
	for k: int in 20:
		crowd.begin_frame(0.016)
		for i: int in 50:
			crowd.push(300 + i, Vector3(i * 1.0, 0.0, -5.02), 0.3, 0.0, S.encode(S.SPECTATE, i % 8, false))
		crowd.end_frame()
	t.eq(calls_moving, 50, "MultiMesh updates for 50 steady walkers (transform only)")
	t.eq(crowd.rs_calls, 0, "MultiMesh updates for 50 standing spectators")
	# walk phase advanced, custom data carries the pose
	var h: int = crowd._handles[300]
	t.eq(crowd._h_pose[h], PedCrowdRenderer.P_CLAP, "pose of a calm spectator")
	if not headless:
		var cd := crowd._mm[crowd._h_skin[h]].get_instance_custom_data(crowd._h_slot[h])
		t.eq(int(cd.b), PedCrowdRenderer.P_CLAP, "pose id in the instance custom data")
	# half of them leave: slots are hidden and reused
	crowd.begin_frame(0.016)
	for i: int in 25:
		crowd.push(300 + i, Vector3(i * 1.0, 0.0, -5.02), 0.3, 0.0, S.encode(S.SPECTATE, i % 8, false))
	crowd.end_frame()
	t.eq(crowd.drawn, 25, "drawn after 25 left")
	t.eq(crowd._handles.size(), 25, "handles after 25 left")
	crowd.begin_frame(0.016)
	for i: int in 50:
		crowd.push(600 + i, Vector3(i * 1.0, 0.0, 5.0), 0.0, 0.0, S.encode(S.IDLE, i % 8, true))
	crowd.end_frame()
	total = 0
	for mm: MultiMesh in crowd._mm:
		total += mm.visible_instance_count
	t.eq(total, 75, "25 freed slots reused by the 50 newcomers (50 + 25 high-water)")
	crowd.begin_frame(0.016)
	for i: int in 75:
		crowd.push(600 + i, Vector3(i * 1.0, 0.0, 5.0), 0.0, 0.0, S.encode(S.IDLE, i % 8, true))
	crowd.end_frame()
	total = 0
	for mm: MultiMesh in crowd._mm:
		total += mm.visible_instance_count
	t.check(total <= 80, "slots not reused: %d visible for 75 figures" % total)
	# the cap: 600 in range, 256 slots -> radius shrinks until everything in it fits
	for k: int in 60:
		crowd.begin_frame(0.016)
		for i: int in 600:
			crowd.push(2000 + i, Vector3((i % 30) * 3.0 - 45.0, 0.0, -(i / 30) * 4.0), 0.0, 0.0, S.encode(S.IDLE, i % 8, false))
		crowd.end_frame()
	t.check(crowd.drawn <= crowd.max_visible, "drew %d with a cap of %d" % [crowd.drawn, crowd.max_visible])
	t.check(crowd.drawn > crowd.max_visible * 0.6, "cap wastes capacity: %d drawn" % crowd.drawn)
	t.check(crowd.in_range <= crowd.max_visible, "radius did not settle (%d in range)" % crowd.in_range)
	t.note("50 walkers = %d MultiMesh updates/frame, 50 standing = 0; cap %d -> %d drawn, radius %.0f m" % [
			calls_moving, crowd.max_visible, crowd.drawn, crowd._radius])

	t.begin("static spectator crowd + deterministic looks")
	crowd.clear()
	crowd.max_distance = 120.0
	crowd._radius = 120.0
	var zone := SpectatorZone.rect(Vector3(0.0, 0.0, -20.0), Vector2(20.0, 4.0), PI, 40)
	var handle := crowd.add_static_crowd(zone, 40, 3)
	crowd.begin_frame(0.016)
	crowd.end_frame()
	t.eq(crowd.drawn, 40, "static figures drawn")
	crowd.cheer(Vector3(0.0, 0.0, -10.0), 1.0)
	crowd.begin_frame(0.016)
	crowd.end_frame()
	var cheering := 0
	for id: int in crowd._handles:
		var hh: int = crowd._handles[id]
		if crowd._h_pose[hh] == PedCrowdRenderer.P_CHEER:
			cheering += 1
	t.eq(cheering, 40, "cheering right after cheer()")
	for k: int in 1200:
		crowd.begin_frame(0.016)
		crowd.end_frame()
	cheering = 0
	for id: int in crowd._handles:
		if crowd._h_pose[crowd._handles[id]] == PedCrowdRenderer.P_CHEER:
			cheering += 1
	t.eq(cheering, 0, "cheering 19 s later")
	var a := crowd.appearance_of(4711, S.encode(S.WALK, 3, false))
	var b := crowd.appearance_of(4711, S.encode(S.CROSS, 3, true))
	var c := crowd.appearance_of(4712, S.encode(S.WALK, 3, false))
	t.check(a == b, "look changes with the behaviour state")
	t.check(a != c, "two ids share one look")
	crowd._statics.clear()
	crowd.clear()
	t.note("40 static spectators, cheer() -> 40 cheering -> 0 after decay; look is a pure function of (id, variant) (handle %d)" % handle)


# ------------------------------------------------------------- rendering -----

func _build_scene() -> void:
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.55, 0.68, 0.82)
	e.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	e.ambient_light_color = Color(0.75, 0.8, 0.9)
	e.ambient_light_energy = 0.7
	env.environment = e
	root.add_child(env)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 35.0, 0.0)
	sun.shadow_enabled = false
	root.add_child(sun)
	var ground := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(200.0, 200.0)
	ground.mesh = plane
	var gm := StandardMaterial3D.new()
	gm.albedo_color = Color(0.42, 0.42, 0.44)
	ground.material_override = gm
	root.add_child(ground)
	_cam = Camera3D.new()
	_cam.fov = 55.0
	root.add_child(_cam)
	_cam.current = true
	_set_cam(0)
	var rng := RandomNumberGenerator.new()
	rng.seed = 11
	# Front row: one figure per behaviour state / ALT, 1.6 m apart, facing the camera.
	var row := [
		[S.IDLE, false], [S.IDLE, true], [S.WALK, false], [S.WALK, true], [S.WAIT_CROSS, false],
		[S.REACT_LOOK, true], [S.REACT_CHEER, false], [S.REACT_CHEER, true], [S.REACT_FILM, false],
		[S.DODGE, false], [S.DODGE, true], [S.STUMBLE, false], [S.ANGRY, false], [S.KNOCKED, false],
		[S.GETUP, false], [S.SIT, false], [S.SIT, true], [S.SPECTATE, false], [S.SPECTATE, true], [S.FLEE, true],
	]
	for i: int in row.size():
		p_id.append(300 + i)
		p_pos.append(Vector3((i - row.size() * 0.5 + 0.5) * 1.6, 0.0, 0.0))
		p_yaw.append(PI)                              # facing +Z, towards the camera
		var st: int = row[i][0]
		p_speed.append(1.4 if st == S.WALK and not row[i][1] else (3.4 if st == S.WALK or st == S.FLEE else 0.0))
		p_state.append(S.encode(st, i % 8, row[i][1]))
	# A grandstand block of cheering / calm spectators behind.
	var n_stand := int((count - row.size()) * 0.45)
	for i: int in n_stand:
		p_id.append(1000 + i)
		p_pos.append(Vector3((i % 15) * 0.9 - 6.3 + rng.randf_range(-0.1, 0.1), 0.0, -16.0 - (i / 15) * 1.0))
		p_yaw.append(PI + rng.randf_range(-0.2, 0.2))
		p_speed.append(0.0)
		p_state.append(S.encode(S.SPECTATE, rng.randi() % 8, i % 3 != 0))
	# Walkers on two footpaths either side, both directions.
	while p_id.size() < count:
		var i := p_id.size()
		var lane := i % 4
		p_id.append(3000 + i)
		p_pos.append(Vector3(rng.randf_range(-28.0, 28.0), 0.0, -9.0 - lane * 1.0))
		p_yaw.append(-PI * 0.5 if (lane % 2) == 0 else PI * 0.5)     # +X or -X
		p_speed.append(rng.randf_range(1.1, 1.7))
		p_state.append(S.encode(S.WALK, rng.randi() % 8, false))


const SHOTS := 6

func _set_cam(i: int) -> void:
	if i < 4:
		# close-ups of the pose row, five figures at a time, from slightly above
		var x := (i * 5 + 2 - 9.5) * 1.6
		_cam.look_at_from_position(Vector3(x + 1.2, 2.3, 5.2), Vector3(x, 0.85, 0.0))
	elif i == 4:
		_cam.look_at_from_position(Vector3(-13.0, 8.0, 12.0), Vector3(0.0, 0.8, -9.0))
	else:
		_cam.look_at_from_position(Vector3(-16.0, 1.7, -7.0), Vector3(6.0, 1.0, -12.0))
	crowd.camera_position = _cam.position


func _process(delta: float) -> bool:
	if headless:
		return true
	var now := Time.get_ticks_usec()
	var ms := (now - _last_usec) / 1000.0
	_last_usec = now
	_elapsed += ms / 1000.0
	_frames += 1
	# move the walkers, loop them inside +-28 m
	for i: int in p_id.size():
		if p_speed[i] > 0.0 and S.state_of(p_state[i]) == S.WALK and p_id[i] >= 3000:
			var dirx := 1.0 if p_yaw[i] < 0.0 else -1.0
			var p := p_pos[i]
			p.x += dirx * p_speed[i] * delta
			if p.x > 28.0:
				p.x -= 56.0
			elif p.x < -28.0:
				p.x += 56.0
			p_pos[i] = p
	var t0 := Time.get_ticks_usec()
	crowd.begin_frame(delta)
	for i: int in p_id.size():
		crowd.push(p_id[i], p_pos[i], p_yaw[i], p_speed[i], p_state[i])
	crowd.end_frame()
	var cpu := float(Time.get_ticks_usec() - t0)
	if _elapsed > 1.5:
		_frame_ms.append(ms)
		_cpu_us.append(cpu)
	var per := (seconds - 1.0) / SHOTS
	if _shots < SHOTS and _elapsed > 0.8 + _shots * per + per * 0.7:
		_shot(_shots)
		_shots += 1
		if _shots < SHOTS:
			_set_cam(_shots)
	if _elapsed >= seconds:
		_report()
		return true
	return false


func _shot(i: int) -> void:
	if out_dir.is_empty():
		return
	DirAccess.make_dir_recursive_absolute(out_dir)
	var img := root.get_texture().get_image()
	var path := out_dir.path_join("ped_crowd_%d.png" % i)
	img.save_png(path)
	print("screenshot ", path, " ", img.get_width(), "x", img.get_height())


func _report() -> void:
	t.begin("renders %d placeholder pedestrians" % p_id.size())
	_frame_ms.sort()
	_cpu_us.sort()
	var n := _frame_ms.size()
	t.check(n > 30, "only %d frames" % n)
	t.eq(crowd.drawn, mini(p_id.size(), crowd.max_visible), "figures drawn")
	if n > 0:
		var mean := 0.0
		for v: float in _frame_ms:
			mean += v
		mean /= n
		var prim := Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)
		var draws := Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)
		t.note("%d figures, %s, %s: frame mean %.2f ms  p50 %.2f  p95 %.2f  p99 %.2f (vsync off, %d frames); renderer CPU p50 %.0f us  p95 %.0f us per frame, %d MultiMesh updates; %d primitives, %d draw calls" % [
				p_id.size(), RenderingServer.get_video_adapter_name(), str(root.size), mean, _frame_ms[n / 2],
				_frame_ms[int(n * 0.95)], _frame_ms[int(n * 0.99)], n, _cpu_us[n / 2], _cpu_us[int(n * 0.95)],
				crowd.rs_calls, int(prim), int(draws)])
	t.finish(self, "ped_visual_test (rendered)")

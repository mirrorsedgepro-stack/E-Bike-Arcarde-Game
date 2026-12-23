extends SceneTree
## Rendered look of the procedural NPCs (needs a display / GPU; see
## npc_asset_shots.sh for the off-screen compositor):
##
##   godot --path game --resolution 1920x1080 -s res://tests/npc_asset_shots.gd -- --out=/abs/dir
##
## Writes PNGs: every pedestrian build x outfit from the front, side and back,
## the walk and run cycles frame by frame, a 60-pedestrian street (and its
## draw calls with the smooth and with the old box skins), the procedural car
## styles in several paints, and a street of traffic with the user's car
## models (when installed) and with the procedural fallback.

const S := preload("res://ai/pedestrians/ped_state.gd")

var _out := "user://npc_shots"
var _stage: Node3D
var _cam: Camera3D
var _sun: DirectionalLight3D


func _initialize() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
	DirAccess.make_dir_recursive_absolute(_out)
	if DisplayServer.get_name() == "headless":
		print("SKIP: npc_asset_shots needs a display")
		quit(0)
		return
	_run()


func _run() -> void:
	var env := WorldEnvironment.new()
	var e := Environment.new()
	e.background_mode = Environment.BG_COLOR
	e.background_color = Color(0.60, 0.72, 0.86)
	e.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	e.ambient_light_color = Color(0.78, 0.83, 0.92)
	e.ambient_light_energy = 0.55
	e.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.environment = e
	root.add_child(env)
	_sun = DirectionalLight3D.new()
	_sun.rotation_degrees = Vector3(-48.0, 38.0, 0.0)
	_sun.shadow_enabled = true
	_sun.directional_shadow_max_distance = 80.0
	root.add_child(_sun)
	_cam = Camera3D.new()
	root.add_child(_cam)
	_cam.current = true
	await process_frame

	await _ped_lineup()
	await _ped_cycles()
	await _ped_street()
	await _cars_proc()
	await _traffic_street(false)
	await _traffic_street(true)
	TrafficCarMesh.clear_cache()
	print("NPC ASSET SHOTS: done, images in ", _out)
	quit(0)


# ------------------------------------------------------------ helpers -------

func _begin() -> void:
	if _stage != null:
		_stage.queue_free()
	_stage = Node3D.new()
	root.add_child(_stage)


func _ground(size: float, colour: Color) -> void:
	var g := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(size, size)
	g.mesh = plane
	var m := StandardMaterial3D.new()
	m.albedo_color = colour
	m.roughness = 0.95
	g.material_override = m
	_stage.add_child(g)


func _box(size: Vector3, pos: Vector3, colour: Color) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mi.mesh = mesh
	var m := StandardMaterial3D.new()
	m.albedo_color = colour
	m.roughness = 0.9
	mi.material_override = m
	mi.position = pos
	_stage.add_child(mi)
	return mi


func _shot(file: String, from: Vector3, to: Vector3, fov: float) -> void:
	_cam.fov = fov
	_cam.look_at_from_position(from, to)
	for i: int in 6:
		await process_frame
	await RenderingServer.frame_post_draw
	var img := root.get_texture().get_image()
	var path := _out.path_join(file)
	img.save_png(path)
	print("screenshot ", path, " ", img.get_width(), "x", img.get_height())


# Seed whose look index has these bits (see ped_crowd.gdshader).
func _seed(outfit: int, hat: bool, long_hair: bool, orange: bool, salt: int) -> float:
	var look := PedFigureMesh.OUTFIT_TABLE.find(outfit) | ((3 if hat else 0) << 4) | ((1 if long_hair else 0) << 6) \
			| ((1 if orange else 0) << 7) | ((salt & 3) << 8)
	return (float(look) + 0.5) / 1024.0


# Figures drawn straight from MultiMeshes (no renderer): specs are
# [skin, seed, shirt colour, position, yaw, phase, rate, pose, scale].
func _figures(specs: Array) -> void:
	var skins := PedCrowdRenderer.default_skins()
	for s: int in skins.size():
		var mine: Array = specs.filter(func(spec: Array) -> bool: return int(spec[0]) == s)
		if mine.is_empty():
			continue
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.use_custom_data = true
		mm.mesh = skins[s].mesh
		mm.instance_count = mine.size()
		for i: int in mine.size():
			var spec: Array = mine[i]
			var shirt: Color = spec[2]
			mm.set_instance_transform(i, Transform3D(Basis(Vector3.UP, float(spec[4])).scaled(Vector3.ONE * float(spec[8])), spec[3]))
			mm.set_instance_color(i, Color(shirt.r, shirt.g, shirt.b, float(spec[1])))
			mm.set_instance_custom_data(i, Color(float(spec[5]), float(spec[6]), float(spec[7]) + float(spec[7]) / 32.0, -10.0))
		var node := MultiMeshInstance3D.new()
		node.multimesh = mm
		node.material_override = skins[s].material
		(skins[s].material as ShaderMaterial).set_shader_parameter(&"u_time", 0.0)
		node.custom_aabb = AABB(Vector3(-100, -10, -100), Vector3(200, 20, 200))
		_stage.add_child(node)


# ---------------------------------------------------------- pedestrians -----

func _ped_lineup() -> void:
	var O := PedFigureMesh
	var shirts := PedCrowdRenderer.SHIRTS
	# [skin, outfit, hat, long hair, orange]
	var who := [
		[0, O.OUTFIT_TEE_TROUSERS, false, false, false], [0, O.OUTFIT_TEE_SHORTS, true, false, false],
		[0, O.OUTFIT_HOODIE, false, false, false], [0, O.OUTFIT_HIVIS, true, false, false],
		[1, O.OUTFIT_DRESS, false, true, false], [1, O.OUTFIT_SKIRT, false, true, false],
		[1, O.OUTFIT_TEE_TROUSERS, true, true, false], [1, O.OUTFIT_HOODIE, false, false, false],
		[1, O.OUTFIT_HIVIS, true, false, true],
		[2, O.OUTFIT_HOODIE, false, false, false], [2, O.OUTFIT_TEE_SHORTS, false, false, false],
		[2, O.OUTFIT_TEE_TROUSERS, true, false, false], [2, O.OUTFIT_HIVIS, true, false, true],
	]
	for view: Array in [["front", PI], ["side", PI * 0.5], ["back", 0.0], ["three_quarter", PI * 0.8]]:
		_begin()
		_ground(60.0, Color(0.46, 0.46, 0.47))
		var specs: Array = []
		for i: int in who.size():
			var w: Array = who[i]
			var x := (i - (who.size() - 1) * 0.5) * 0.85
			specs.append([w[0], _seed(w[1], w[2], w[3], w[4], i), shirts[(i * 5 + 1) % shirts.size()], Vector3(x, 0.0, 0.0),
					float(view[1]), 0.0, 0.0, 0.0, 1.0])
		_figures(specs)
		# height references: 1.60 m and 1.85 m posts at the ends
		_box(Vector3(0.04, 1.60, 0.04), Vector3(-6.0, 0.80, 0.0), Color(0.9, 0.2, 0.2))
		_box(Vector3(0.04, 1.85, 0.04), Vector3(6.0, 0.925, 0.0), Color(0.2, 0.2, 0.9))
		await _shot("ped_lineup_%s.png" % view[0], Vector3(0.0, 1.25, 9.6), Vector3(0.0, 0.9, 0.0), 37.0)
	# close-up: three builds
	_begin()
	_ground(60.0, Color(0.46, 0.46, 0.47))
	_figures([
		[0, _seed(O.OUTFIT_TEE_SHORTS, true, false, false, 1), shirts[1], Vector3(-1.3, 0.0, 0.0), PI * 0.85, 0.0, 0.0, 0.0, 1.0],
		[1, _seed(O.OUTFIT_DRESS, false, true, false, 2), shirts[0], Vector3(-0.45, 0.0, 0.0), PI * 0.85, 0.0, 0.0, 0.0, 1.0],
		[2, _seed(O.OUTFIT_HIVIS, true, false, false, 3), shirts[3], Vector3(0.45, 0.0, 0.0), PI * 0.85, 0.0, 0.0, 0.0, 1.0],
		[1, _seed(O.OUTFIT_SKIRT, false, true, false, 0), shirts[2], Vector3(1.3, 0.0, 0.0), PI * 1.25, 0.0, 0.0, 0.0, 1.0],
	])
	await _shot("ped_closeup.png", Vector3(0.0, 1.35, 3.6), Vector3(0.0, 0.92, 0.0), 40.0)


func _ped_cycles() -> void:
	var O := PedFigureMesh
	var shirts := PedCrowdRenderer.SHIRTS
	for mode: Array in [["walk", 6.1], ["run", 14.5]]:
		_begin()
		_ground(200.0, Color(0.50, 0.50, 0.51))
		var specs: Array = []
		for i: int in 8:
			var x := (i - 3.5) * 1.15
			var phase := TAU * i / 8.0
			# top row: side view walking towards +X... (yaw -PI/2 faces +X)
			specs.append([0, _seed(O.OUTFIT_TEE_SHORTS, false, false, false, 1), shirts[1], Vector3(x, 0.0, 0.0), -PI * 0.5, phase, mode[1], 0.0, 1.0])
			specs.append([1, _seed(O.OUTFIT_SKIRT, false, true, false, 2), shirts[0], Vector3(x, 0.0, -30.0), -PI * 0.5, phase, mode[1], 0.0, 1.0])
			specs.append([2, _seed(O.OUTFIT_HOODIE, true, false, false, 3), shirts[5], Vector3(x, 0.0, -60.0), PI, phase, mode[1], 0.0, 1.0])
		_figures(specs)
		# side-on, eye at hip height: eight phases of one cycle, left to right
		await _shot("ped_%s_cycle.png" % mode[0], Vector3(0.0, 0.9, 7.6), Vector3(0.0, 0.9, 0.0), 40.0)
		await _shot("ped_%s_cycle_skirt.png" % mode[0], Vector3(0.0, 0.9, -22.4), Vector3(0.0, 0.9, -30.0), 40.0)
		await _shot("ped_%s_cycle_front.png" % mode[0], Vector3(0.0, 0.9, -52.4), Vector3(0.0, 0.9, -60.0), 40.0)


func _street(length: float) -> void:
	_ground(300.0, Color(0.19, 0.19, 0.20))                                                  # road
	for side: float in [-1.0, 1.0]:
		_box(Vector3(4.0, 0.14, length), Vector3(side * 7.0, 0.07, 0.0), Color(0.62, 0.61, 0.58))   # footpath
		_box(Vector3(0.14, 0.012, length), Vector3(side * 4.6, 0.006, 0.0), Color(0.85, 0.85, 0.8))  # edge line
		for k: int in 7:
			var h := 9.0 + float((k * 7 + int(side + 1.0) * 3) % 5) * 3.5
			var z := (k - 3.0) * (length / 7.0)
			_box(Vector3(9.0, h, length / 7.0 - 1.5), Vector3(side * 13.6, h * 0.5, z),
					Color(0.52, 0.50, 0.47).lerp(Color(0.62, 0.42, 0.34), float((k + int(side)) % 3) * 0.35))
	for k: int in int(length / 6.0):
		_box(Vector3(0.14, 0.012, 2.4), Vector3(0.0, 0.006, (k - length / 12.0) * 6.0), Color(0.85, 0.85, 0.8))


func _ped_street() -> void:
	var results: PackedStringArray = []
	for mode: String in ["none", "box", "smooth"]:
		_begin()
		_street(90.0)
		var crowd: PedCrowdRenderer = null
		var ids := PackedInt32Array()
		var pos := PackedVector3Array()
		var yaw := PackedFloat32Array()
		var speed := PackedFloat32Array()
		var state := PackedInt32Array()
		if mode != "none":
			crowd = PedCrowdRenderer.new()
			crowd.auto_camera = false
			_stage.add_child(crowd)
			if mode == "box":
				crowd.set_skins(PedCrowdRenderer.box_skins())
			var rng := RandomNumberGenerator.new()
			rng.seed = 77
			for i: int in 60:
				ids.append(5000 + i * 37)
				var side := -1.0 if (i % 2) == 0 else 1.0
				var standing := (i % 6) == 5
				pos.append(Vector3(side * rng.randf_range(5.4, 8.6), 0.14, rng.randf_range(-22.0, 9.0)))
				var down := rng.randf() < 0.5
				yaw.append(rng.randf_range(-PI, PI) if standing else (0.0 if down else PI))
				speed.append(0.0 if standing else rng.randf_range(1.15, 1.65))
				state.append(S.encode(S.IDLE if standing else S.WALK, rng.randi() % 8, standing and (i % 12) == 5))
		var cam_from := Vector3(3.9, 1.75, 12.5)
		var cam_to := Vector3(6.6, 1.0, -6.0)
		_cam.fov = 58.0
		_cam.look_at_from_position(cam_from, cam_to)
		var draws := 0.0
		var prims := 0.0
		var frames := 0
		for f: int in 90:
			if crowd != null:
				crowd.camera_position = cam_from
				crowd.begin_frame(1.0 / 60.0)
				for i: int in ids.size():
					if speed[i] > 0.0:
						pos[i] += Vector3(0.0, 0.0, (-1.0 if yaw[i] == 0.0 else 1.0) * speed[i] / 60.0)
					crowd.push(ids[i], pos[i], yaw[i], speed[i], state[i])
				crowd.end_frame()
			await process_frame
			if f >= 60:
				draws += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
				prims += RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
				frames += 1
		results.append("%s: %.0f draw calls, %.0f primitives%s" % [mode, draws / frames, prims / frames,
				(" (%d drawn)" % crowd.drawn) if crowd != null else ""])
		if mode != "none":
			await _shot("ped_street_%s.png" % mode, cam_from, cam_to, 58.0)
			if mode == "smooth":
				await _shot("ped_street_smooth_near.png", Vector3(5.2, 1.6, 1.5), Vector3(7.0, 1.0, -5.0), 50.0)
	print("DRAW CALLS, street scene, 60 pedestrians in view (whole frame incl. shadow passes): ", "; ".join(results))


# ------------------------------------------------------------------ cars ----

func _cars_proc() -> void:
	var paints := [TrafficModels.PAINTS[3], TrafficModels.PAINTS[0], TrafficModels.PAINTS[4], TrafficModels.PAINTS[1], TrafficModels.PAINTS[7]]
	for view: String in ["front", "rear", "side"]:
		_begin()
		_ground(120.0, Color(0.30, 0.30, 0.31))
		for style: int in TrafficCarMesh.STYLE_COUNT:
			var info := TrafficCarMesh.default_info(style)
			for row: int in 3:
				var holder := Node3D.new()
				holder.position = Vector3((style - 2.0) * 3.3, 0.0, -row * 7.0)
				if view == "side":
					holder.position = Vector3((row - 1.0) * 6.2, 0.0, -style * 3.4)
					holder.rotation.y = PI * 0.5
				_stage.add_child(holder)
				var built := TrafficCarMesh.build_into(holder, info, paints[(style + row * 2) % paints.size()], style)
				TrafficCarMesh.set_lights(built.body, view == "rear" or row == 1, view == "rear" and row != 1)
				# front wheels steered a little on the first row: the wheel nodes work like the model's
				if row == 0:
					for i: int in 2:
						(built.wheels[i] as Node3D).basis = (built.wheel_rest[i] as Basis) * Basis(Vector3.UP, 0.35)
		match view:
			"front":
				await _shot("cars_proc_front.png", Vector3(-7.5, 4.2, -22.0), Vector3(0.0, 0.5, -7.0), 45.0)
				await _shot("cars_proc_front_close.png", Vector3(-4.6, 1.7, -5.6), Vector3(-1.2, 0.7, 0.0), 50.0)
			"rear":
				await _shot("cars_proc_rear.png", Vector3(7.5, 4.2, 9.5), Vector3(0.0, 0.5, -6.0), 45.0)
				await _shot("cars_proc_rear_close.png", Vector3(4.4, 1.6, 5.4), Vector3(1.4, 0.7, 0.0), 50.0)
			"side":
				await _shot("cars_proc_side.png", Vector3(0.0, 2.6, 13.0), Vector3(0.0, 0.6, -6.8), 50.0)


# A street of traffic built from TrafficCarVisual (what NpcVisual uses): with
# the user's models when installed, or with the procedural fallback.
func _traffic_street(fallback: bool) -> void:
	TrafficModels.set_assets_disabled(fallback)
	if not fallback and TrafficModels.installed_ids().is_empty():
		print("SKIP: user car models not installed: no traffic_street_models.png")
		return
	_begin()
	_street(110.0)
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	var loaded := 0
	var total := 0
	for lane: int in 4:
		var x := [-3.2, -1.1, 1.1, 3.2][lane] as float
		var z := -46.0 + rng.randf_range(0.0, 4.0)
		while z < 6.0:
			var id := 100 + total * 13
			var model := NpcVisual.model_for(id)
			var paint: Color = TrafficModels.PAINTS[NpcVisual.id_hash(id, 2) % TrafficModels.PAINTS.size()]
			var holder := Node3D.new()
			holder.position = Vector3(x, 0.0, z)
			holder.rotation.y = 0.0 if lane < 2 else PI
			_stage.add_child(holder)
			if fallback:
				# what TrafficCarVisual draws once TrafficCarMesh is wired into its placeholder
				var built := TrafficCarMesh.build_into(holder, TrafficModels.get_model(model), paint)
				TrafficCarMesh.set_lights(built.body, false, lane == 1 and z > -15.0)
			else:
				var car := TrafficCarVisual.new()
				car.model_id = model
				car.paint = paint
				holder.add_child(car)
				if car.is_model_loaded():
					loaded += 1
			total += 1
			z += rng.randf_range(7.5, 13.0)
	if not fallback:
		print("TRAFFIC STREET: %d of %d TrafficCarVisual nodes use the installed user model" % [loaded, total])
	var tag := "fallback" if fallback else "models"
	await _shot("traffic_street_%s.png" % tag, Vector3(-5.6, 2.3, 11.0), Vector3(0.0, 0.7, -12.0), 55.0)
	await _shot("traffic_street_%s_high.png" % tag, Vector3(8.5, 9.0, 8.0), Vector3(0.0, 0.3, -16.0), 50.0)
	TrafficModels.set_assets_disabled(false)

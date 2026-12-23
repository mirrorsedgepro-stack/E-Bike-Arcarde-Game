extends Node3D
## Rendered screenshots and the frame-cost measurement of the world dressing
## (trees, lights, signs, fences; game/world/chunk_dressing_loader.gd). Needs a
## display: game/tests/dressing_shots.sh runs it in a private virtual compositor.
##
##   godot --path game res://tests/dressing_shots.tscn -- --out=<dir> [--mode=shots|bench|lawn]
##       [--tag=name] [--no-dressing] [--dressing=low|medium|high|ultra] [--frames=600] [--no-lawn-fix]
##
## shots: an Oran Park residential street, the town centre, a park, a tree row,
##        a fence, each tree species beside its impostor card.
## bench: fixed camera path in the town centre (a 360 degree turn at street
##        level, then a straight run along the street), vsync off, `--frames`
##        frames each; prints "DRESSING BENCH ..." lines with avg / p95 frame
##        time, draw calls and primitives. Run it with and without --no-dressing.
## lawn:  the pump-track lawn against the terrain.

var out_dir := ""
var mode := "shots"
var tag := ""
var frames := 600
var session: OranParkMap
var cam: Camera3D
var loader: ChunkDressingLoader
var _shots := 0


func _ready() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			out_dir = arg.trim_prefix("--out=")
		elif arg.begins_with("--mode="):
			mode = arg.trim_prefix("--mode=")
		elif arg.begins_with("--tag="):
			tag = arg.trim_prefix("--tag=")
		elif arg.begins_with("--frames="):
			frames = arg.trim_prefix("--frames=").to_int()
		elif arg == "--no-lawn-fix":
			ChunkDressingLawn.enabled = false
	if not out_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(out_dir)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	var def := MapRegistry.get_map(&"oran_park")
	if def == null or not def.playable:
		print("SKIP  dressing_shots: the Oran Park map data is not installed")
		get_tree().quit(0)
		return
	session = def.instantiate() as OranParkMap
	session.map_def = def
	add_child(session)
	session.rider_input.enabled = false
	loader = session.find_child("ChunkDressingLoader", true, false) as ChunkDressingLoader
	cam = Camera3D.new()
	cam.far = 6000.0
	cam.fov = 70.0
	cam.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	add_child(cam)
	_run.call_deferred()


func _wait(s: float) -> void:
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < s * 1000.0:
		await get_tree().process_frame


func _settle() -> void:
	for i in 3:
		await get_tree().process_frame
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < 40000 and (session.streamer.pending_work() > 0 or (loader != null and loader.pending_work() > 0)):
		await get_tree().process_frame
	await _wait(0.6)


func _shot(shot_name: String) -> void:
	for i in 4:
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := out_dir.path_join("%s%s.png" % [(tag + "_") if not tag.is_empty() else "", shot_name])
	img.save_png(path)
	_shots += 1
	print("shot ", path)


func _ground(x: float, z: float) -> Vector3:
	return Vector3(x, session.streamer.height_at(x, z), z)


## Puts the bike (the streamer's focus) at x, z and waits for the chunks and their dressing.
func _goto(x: float, z: float, heading := Vector3.FORWARD) -> void:
	session.teleport_ground(Transform3D(Basis.looking_at(heading, Vector3.UP), _ground(x, z)))
	await _settle()


func _look(from: Vector3, at: Vector3, fov := 65.0) -> void:
	cam.fov = fov
	cam.global_transform = Transform3D(Basis.IDENTITY, from).looking_at(at, Vector3.UP)
	cam.make_current()


func _run() -> void:
	await _wait(1.0)
	match mode:
		"bench":
			await _bench()
		"lawn":
			await _lawn()
		"probe":
			await _probe()
		_:
			await _scenes()
	print("DRESSING SHOTS: %d images, mode %s" % [_shots, mode])
	get_tree().quit(0)


func _place_views(key: StringName, label: String) -> void:
	if not session.places.has(key):
		return
	session.teleport_to(key)
	await _settle()
	var g: Transform3D = session.places[key]
	var fwd := -g.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var side := fwd.cross(Vector3.UP)
	var p := session.bike.global_position
	_look(p - fwd * 4.0 + side * 1.2 + Vector3(0, 1.8, 0), p + fwd * 40.0 + Vector3(0, 2.0, 0), 70.0)
	await _shot(label + "_street")
	_look(p + fwd * 4.0 - side * 1.2 + Vector3(0, 1.8, 0), p - fwd * 40.0 + Vector3(0, 2.0, 0), 70.0)
	await _shot(label + "_street_back")
	_look(p - fwd * 60.0 + Vector3(0, 38.0, 0), p + fwd * 60.0, 65.0)
	await _shot(label + "_above")
	_look(p + side * 90.0 + Vector3(0, 120.0, 0), p - side * 150.0 + fwd * 40.0, 60.0)
	await _shot(label + "_high")


func _scenes() -> void:
	if loader != null:
		print("DRESSING quality %s density %.2f, meshes built in %.0f ms" % [ChunkDressingLoader.quality, ChunkDressingLoader.density, ChunkDressingMeshes.build_ms])
	await _place_views(&"residential", "residential")
	await _place_views(&"town", "town")
	# A park north of the town centre, a wood, a mapped tree row, a fence.
	await _goto(97.0, -406.0)
	var c := _ground(97.0, -406.0)
	_look(c + Vector3(-70.0, 9.0, 60.0), c + Vector3(10.0, 3.0, 0.0), 65.0)
	await _shot("park")
	_look(c + Vector3(-30.0, 1.9, 25.0), c + Vector3(20.0, 3.0, -10.0), 70.0)
	await _shot("park_ground")
	await _goto(-383.0, 1938.0)
	c = _ground(-383.0, 1938.0)
	_look(c + Vector3(-260.0, 45.0, 200.0), c + Vector3(0.0, 6.0, 0.0), 60.0)
	await _shot("wood_edge")
	await _goto(-1527.0, 674.0)
	c = _ground(-1527.0, 674.0)
	_look(c + Vector3(-50.0, 10.0, 70.0), c + Vector3(0.0, 4.0, 0.0), 60.0)
	await _shot("tree_row")
	await _goto(-450.9, 362.4)
	c = _ground(-450.9, 362.4)
	_look(c + Vector3(-18.0, 4.0, 22.0), c + Vector3(6.0, 1.0, 0.0), 65.0)
	await _shot("fence")
	await _species()


## Each species as a mesh (near) and as its impostor card (far), side by side on open ground.
func _species() -> void:
	session.teleport_to(&"town")
	await _settle()
	var g: Transform3D = session.places[&"town"]
	var fwd := -g.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var right := fwd.cross(Vector3.UP)
	var o := session.bike.global_position + right * 80.0 + fwd * 60.0      # the open field east of the spawn street
	var base := _ground(o.x, o.z)
	var lod := float(ChunkDressingLoader.PRESETS[ChunkDressingLoader.quality][1])
	if loader != null:
		loader.visible = false
	var holder := Node3D.new()
	add_child(holder)
	# Camera at `eye`; the mesh stands lod - 6 m away and the card lod + 6 m away, 9 degrees apart.
	var eye := base - fwd * lod
	for k in ChunkDressingMeshes.TREE_KINDS:
		for tier in 2:
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.use_colors = true
			mm.mesh = ChunkDressingMeshes.mesh(k) if tier == 0 else ChunkDressingMeshes.impostor_mesh()
			mm.instance_count = 1
			mm.custom_aabb = AABB(Vector3(-12, -1, -12), Vector3(24, 22, 24))
			mm.set_instance_transform(0, Transform3D(Basis(Vector3.UP, 0.6), Vector3.ZERO))
			mm.set_instance_color(0, Color(1, 1, 1, 1.0 if tier == 0 else k / 2.0))
			var mmi := MultiMeshInstance3D.new()
			mmi.multimesh = mm
			var dir := fwd.rotated(Vector3.UP, 0.08 if tier == 0 else -0.08)
			var p := eye + dir * (lod - 6.0 if tier == 0 else lod + 6.0)
			p.y = session.streamer.height_at(p.x, p.z) - 0.05
			mmi.position = p
			mmi.set_meta(&"k", k)
			mmi.visible = false
			holder.add_child(mmi)
	for k in ChunkDressingMeshes.TREE_KINDS:
		for node in holder.get_children():
			(node as Node3D).visible = int(node.get_meta(&"k")) == k
		var h := ChunkDressingMeshes.tree_size(k).y
		_look(eye + Vector3(0, 1.7, 0), base + Vector3(0.0, h * 0.5, 0.0), 14.0)
		await _shot("species_%s_mesh_left_impostor_right" % ChunkDressingMeshes.KIND_NAMES[k])
		# Walk 20 m closer and 20 m back: both become meshes, then both cards (the swap in place).
		_look(eye + fwd * 20.0 + Vector3(0, 1.7, 0), base + Vector3(0.0, h * 0.5, 0.0), 17.0)
		await _shot("species_%s_both_mesh" % ChunkDressingMeshes.KIND_NAMES[k])
		_look(eye - fwd * 20.0 + Vector3(0, 1.7, 0), base + Vector3(0.0, h * 0.5, 0.0), 11.5)
		await _shot("species_%s_both_impostor" % ChunkDressingMeshes.KIND_NAMES[k])
		# Close up of the mesh.
		var m := eye + fwd.rotated(Vector3.UP, 0.08) * (lod - 6.0)
		_look(m - fwd * (h * 1.5) + right * (h * 0.5) + Vector3(0, 1.7, 0), m + Vector3(0.0, h * 0.5, 0.0), 50.0)
		await _shot("species_%s_close" % ChunkDressingMeshes.KIND_NAMES[k])
	holder.queue_free()
	# The atlases themselves.
	var tex: Array = ChunkDressingMeshes.impostor_textures()
	(tex[0] as Texture2D).get_image().save_png(out_dir.path_join("impostor_atlas_albedo.png"))
	(tex[1] as Texture2D).get_image().save_png(out_dir.path_join("impostor_atlas_normal.png"))
	ChunkDressingMeshes.sign_texture().get_image().save_png(out_dir.path_join("sign_atlas.png"))
	if loader != null:
		loader.visible = true


func _lawn() -> void:
	session.teleport_to(&"pump")
	await _settle()
	var c := _ground(48.0, 152.0)
	_look(c + Vector3(-75.0, 30.0, 55.0), c + Vector3(-20.0, 0.0, 0.0), 60.0)
	await _shot("lawn_edge_above")
	_look(c + Vector3(-58.0, 2.2, 6.0), c + Vector3(-20.0, 0.5, 0.0), 70.0)
	await _shot("lawn_edge_ground")
	_look(c + Vector3(0.0, 140.0, 1.0), c, 60.0)
	await _shot("lawn_top")


# -------------------------------------------------------------------- bench ---

var _rec := false
var _last := 0
var _ft := PackedFloat32Array()
var _dc := PackedFloat32Array()
var _pr := PackedFloat32Array()
var _ob := PackedFloat32Array()


func _process(_delta: float) -> void:
	var now := Time.get_ticks_usec()
	if _rec:
		_ft.append((now - _last) / 1000.0)
		_dc.append(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
		_pr.append(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
		_ob.append(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	_last = now


static func _mean(a: PackedFloat32Array) -> float:
	var acc := 0.0
	for v in a:
		acc += v
	return acc / maxf(a.size(), 1.0)


func _report(label: String) -> void:
	_rec = false
	var f := _ft.duplicate()
	f.sort()
	var n := f.size()
	print("DRESSING BENCH %s %s: frames %d avg_ms %.3f p50_ms %.3f p95_ms %.3f max_ms %.2f draw_calls %.0f primitives %.0f objects %.0f" % [
		tag, label, n, _mean(f), f[n / 2], f[mini(n - 1, int(n * 0.95))], f[n - 1], _mean(_dc), _mean(_pr), _mean(_ob)])
	_ft.clear(); _dc.clear(); _pr.clear(); _ob.clear()


func _bench() -> void:
	session.teleport_to(&"town")
	await _settle()
	await _wait(2.0)
	var g: Transform3D = session.places[&"town"]
	var p := session.bike.global_position + Vector3(0.0, 1.7, 0.0)
	var yaw0 := g.basis.get_euler().y
	if loader != null:
		var c := WorldData.chunk_of(p.x, p.z)
		print("DRESSING BENCH %s setup: enabled %s quality %s density %.2f, loader %s, town chunk %s stored %s shown %s" % [
			tag, ChunkDressingLoader.enabled, ChunkDressingLoader.quality, ChunkDressingLoader.density, loader.stats,
			c, loader.stored_counts(c), loader.visible_counts(c)])
	cam.make_current()
	cam.global_position = p
	cam.rotation = Vector3(0.0, yaw0, 0.0)
	await _wait(1.0)
	# Warm-up turn (shader pipelines), then the measured turn: one step per frame, so every run draws the same frames.
	for pass_i in 2:
		if pass_i == 1:
			_last = Time.get_ticks_usec()
			_rec = true
		print("DRESSING BENCH %s pending before pass %d: %d" % [tag, pass_i, loader.pending_work() if loader != null else -1])
		for i in (frames if pass_i == 1 else 120):
			cam.rotation = Vector3(0.0, yaw0 + TAU * i / float(frames if pass_i == 1 else 120), 0.0)
			await get_tree().process_frame
	_report("turn360")
	# A straight run of 150 m along the street at eye height.
	var fwd := -g.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	cam.rotation = Vector3(0.0, yaw0, 0.0)
	await _wait(0.3)
	_last = Time.get_ticks_usec()
	_rec = true
	for i in frames:
		var q := p + fwd * (150.0 * i / float(frames))
		q.y = session.streamer.height_at(q.x, q.z) + 1.7
		cam.global_position = q
		await get_tree().process_frame
	_report("run150m")
	cam.global_position = p
	if not out_dir.is_empty():
		await _shot("bench_view")


## Diagnostic (--mode=probe): what one node entering the tree costs here, by kind of node. Found that a
## MultiMeshInstance3D with physics interpolation (the project default) costs milliseconds; the loader turns it off.
func _probe() -> void:
	session.teleport_to(&"town")
	await _settle()
	var host := Node3D.new()
	session.add_child(host)
	var mesh := ChunkDressingMeshes.mesh(0)
	for variant in ["node3d", "mesh_instance", "mmi_plain", "mmi_interp_off", "mmi_plain", "mmi_interp_off"]:
		var total := 0
		var n := 60
		for i in n:
			var node: Node3D = null
			var mm := MultiMesh.new()
			mm.transform_format = MultiMesh.TRANSFORM_3D
			mm.use_colors = true
			mm.mesh = mesh
			mm.instance_count = 4
			mm.custom_aabb = AABB(Vector3(-20, 0, -20), Vector3(40, 30, 40))
			match variant:
				"node3d":
					node = Node3D.new()
				"mesh_instance":
					var mi := MeshInstance3D.new()
					mi.mesh = mesh
					node = mi
				_:
					var mmi := MultiMeshInstance3D.new()
					mmi.multimesh = mm
					if variant == "mmi_range":
						mmi.visibility_range_end = 200.0
						mmi.visibility_range_end_margin = 10.0
					if variant == "mmi_noshadow":
						mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					if variant == "mmi_interp_off":
						mmi.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
					if variant == "mmi_hidden":
						mmi.visible = false
					node = mmi
			if node != null:
				node.position = Vector3(i * 3.0, 60.0, 0.0)
				var t0 := Time.get_ticks_usec()
				host.add_child(node)
				total += Time.get_ticks_usec() - t0
			if i % 4 == 3:
				await get_tree().process_frame
		print("DRESSING PROBE %s: %.3f ms per node" % [variant, total / 1000.0 / n])
		await _wait(0.3)

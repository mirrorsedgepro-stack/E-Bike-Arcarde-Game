extends SceneTree
## Loads a block of Oran Park chunks with OranParkChunkLoader, checks them and
## (with a display) renders screenshots and measures the frame time.
##
##   godot --headless --path <project> -s res://tools_examples/oran_park_verify.gd -- --chunks=7,7,9,9
##   godot --path <project> --resolution 1920x1080 -s res://tools_examples/oran_park_verify.gd -- \
##       --chunks=7,7,9,9 --shots=/abs/dir --frames=240
##
## Setup: copy tools/examples/*.gd to <project>/tools_examples/ (the preload below expects that path),
## install the map with tools/install_oran_park.sh --dest <project>/assets and run godot --headless --import.
##
## Views: --view=aerial|street|both (default both), --at=x,z (game metres, default: centre of the block).
## Exit code 1 when a file is missing, a material slot has no shared material or a mesh is empty.

const Loader := preload("res://tools_examples/oran_park_chunk_loader.gd")

var _args := {}


func _arg(key: String, fallback: String) -> String:
	return _args.get(key, fallback)


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--") and a.contains("="):
			_args[a.substr(2, a.find("=") - 2)] = a.substr(a.find("=") + 1)
	_run.call_deferred()


func _run() -> void:
	quit(await _main())


func _main() -> int:
	var c := _arg("chunks", "7,7,9,9").split(",")
	var x0 := int(c[0]); var z0 := int(c[1])
	var x1 := int(c[2]) if c.size() > 2 else x0
	var z1 := int(c[3]) if c.size() > 3 else z0
	var headless := DisplayServer.get_name() == "headless"
	var world := Node3D.new()
	world.name = "oran_park"
	root.add_child(world)
	var t0 := Time.get_ticks_msec()
	var loaders := {}
	var totals := {}
	var surfaces := 0
	var bad := 0
	for cz in range(z0, z1 + 1):
		for cx in range(x0, x1 + 1):
			var l: Node3D = Loader.new()
			world.add_child(l)
			var st: Dictionary = l.load_chunk(cx, cz)
			loaders[Vector2i(cx, cz)] = l
			surfaces += int(st["surfaces"])
			for k: String in st["tris"]:
				totals[k] = int(totals.get(k, 0)) + int(st["tris"][k])
			if not (st["missing_materials"] as Array).is_empty():
				push_error("chunk %d,%d: no shared material for %s" % [cx, cz, str(st["missing_materials"])])
				bad += 1
			if not st["tris"].has("terrain_preview") or not st["tris"].has("roads"):
				push_error("chunk %d,%d: terrain or roads missing" % [cx, cz])
				bad += 1
			print("chunk %02d_%02d  %s" % [cx, cz, JSON.stringify(st["tris"])])
	var n := (x1 - x0 + 1) * (z1 - z0 + 1)
	print("loaded %d chunk(s) in %d ms; mesh surfaces (= worst-case draw calls before culling / LOD): %d" % [n, Time.get_ticks_msec() - t0, surfaces])
	print("triangles in memory: %s" % JSON.stringify(totals))

	# Physics sanity: a ray straight down in the middle of the block must hit terrain or a road.
	var at := Vector2((x0 + x1 + 1) * 500.0 - 8000.0, (z0 + z1 + 1) * 500.0 - 8000.0)
	if _args.has("at"):
		var p := _arg("at", "0,0").split(",")
		at = Vector2(float(p[0]), float(p[1]))
	await physics_frame
	await physics_frame
	var space := world.get_world_3d().direct_space_state
	var q := PhysicsRayQueryParameters3D.create(Vector3(at.x, 600.0, at.y), Vector3(at.x, -100.0, at.y))
	var hit := space.intersect_ray(q)
	if hit.is_empty():
		push_error("ray at %s hit nothing" % str(at))
		bad += 1
	else:
		var col: Object = hit["collider"]
		print("ray down at (%.1f, %.1f): y = %.2f on %s, surface meta = %s" % [at.x, at.y, hit["position"].y, col.name,
				str(col.get_meta("surface", col.get_meta("surface_source", col.get_meta("kind", "?"))))])
	var ground_y: float = hit["position"].y if not hit.is_empty() else 80.0
	# Street views stand on the nearest road surface (the centre may be a roof or a paddock).
	var street := Vector3(at.x, ground_y, at.y)
	var found := false
	for ring in range(0, 40):
		for k in range(0, maxi(1, ring * 6)):
			var ang := TAU * k / maxf(1.0, ring * 6.0)
			var p := Vector2(at.x + cos(ang) * ring * 8.0, at.y + sin(ang) * ring * 8.0)
			var h := space.intersect_ray(PhysicsRayQueryParameters3D.create(Vector3(p.x, 600.0, p.y), Vector3(p.x, -100.0, p.y)))
			if not h.is_empty() and String(h["collider"].name).begins_with("roads_surface_0"):
				street = h["position"]
				found = true
				break
		if found:
			break
	print("street view point: %s (on a road: %s)" % [str(street), str(found)])
	if headless:
		print("headless: no rendering. result: %s" % ("FAILED" if bad > 0 else "ok"))
		return 1 if bad > 0 else 0

	# ---- rendering ---------------------------------------------------------
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-48.0, -35.0, 0.0)
	sun.light_energy = 1.25
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 350.0
	world.add_child(sun)
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	var sky := Sky.new()
	sky.sky_material = ProceduralSkyMaterial.new()
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.fog_enabled = true
	env.fog_density = 0.00025
	env.fog_aerial_perspective = 0.6
	var we := WorldEnvironment.new()
	we.environment = env
	world.add_child(we)
	var cam := Camera3D.new()
	cam.far = 6000.0
	cam.fov = 65.0
	world.add_child(cam)
	cam.make_current()
	var rid := root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(rid, true)
	var shots := _arg("shots", "")
	var frames := int(_arg("frames", "180"))
	var views := []
	var which := _arg("view", "both")
	if which in ["aerial", "both"]:
		views.append(["aerial", Vector3(at.x - 190.0, ground_y + 150.0, at.y + 210.0), Vector3(at.x, ground_y, at.y)])
		views.append(["aerial_high", Vector3(at.x - 500.0, ground_y + 520.0, at.y + 650.0), Vector3(at.x, ground_y, at.y)])
	if which in ["street", "both"]:
		for d: Array in [["street_n", Vector3(0, 0, -1)], ["street_e", Vector3(1, 0, 0)], ["street_s", Vector3(0, 0, 1)], ["street_w", Vector3(-1, 0, 0)]]:
			views.append([d[0], street + Vector3(0, 1.6, 0), street + Vector3(0, 1.8, 0) + d[1] * 60.0])
	for v: Array in views:
		cam.look_at_from_position(v[1], v[2], Vector3.UP)
		for i in 30:
			await process_frame
		var t_start := Time.get_ticks_usec()
		var gpu := 0.0
		var cpu := 0.0
		for i in frames:
			await process_frame
			gpu += RenderingServer.viewport_get_measured_render_time_gpu(rid)
			cpu += RenderingServer.viewport_get_measured_render_time_cpu(rid)
		var ms := (Time.get_ticks_usec() - t_start) / 1000.0 / frames
		var prim := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)
		var draws := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)
		var objs := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_OBJECTS_IN_FRAME)
		var vram := RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED) / 1048576.0
		print("view %-11s frame %.2f ms (%.0f FPS uncapped), gpu %.2f ms, render cpu %.2f ms, %d draw calls, %d objects, %d primitives, video mem %.0f MiB, %s" % [
				v[0], ms, 1000.0 / ms, gpu / frames, cpu / frames, draws, objs, prim, vram, str(root.size)])
		if shots != "":
			await RenderingServer.frame_post_draw
			var img := root.get_texture().get_image()
			DirAccess.make_dir_recursive_absolute(shots)
			var path := shots.path_join("%s_%s.png" % [_arg("tag", "oran_park"), v[0]])
			img.save_png(path)
			print("  saved %s" % path)
	print("static memory %.0f MiB" % (OS.get_static_memory_usage() / 1048576.0))
	return 1 if bad > 0 else 0

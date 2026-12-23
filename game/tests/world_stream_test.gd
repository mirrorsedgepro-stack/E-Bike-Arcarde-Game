extends Node3D
## Headless test of the chunk streamer on the installed Oran Park data
## (docs/WORLD_STREAMING.md). A scripted point "player" crosses chunk borders
## (straight, back and forth on a border, diagonal, 150 km/h run, long loops):
##   * the right chunks are loaded / unloaded, with hysteresis
##   * a ray under the player hits ground at EVERY physics tick
##   * terrain colliders and the renderer's height texture agree with the tiles
##   * road colliders carry the asphalt surface, buildings have collision
##   * the terrain colliders report the raster surface (error share printed)
##   * a chunk without a height tile gets flat fallback ground
##   * object count and memory come back after repeated loops (no leak)
##
##   godot --headless --path game --fixed-fps 120 res://tests/world_stream_test.tscn
##
## Exit code 0 = pass (or skipped: map data not installed), 1 = fail.

const KMH := 1.0 / 3.6

var data: WorldData
var streamer: ChunkStreamer
var player: Probe
var failures: PackedStringArray = []
var checks := 0
var misses := 0
var ticks := 0
var waits := 0
var _space: PhysicsDirectSpaceState3D


class Probe:
	extends Node3D
	var linear_velocity := Vector3.ZERO


func check(ok: bool, what: String) -> void:
	checks += 1
	print("%s  %s" % ["PASS" if ok else "FAIL", what])
	if not ok:
		failures.append(what)


func _ready() -> void:
	_run.call_deferred()


func _ray(x: float, z: float, exclude: Array[RID] = []) -> Dictionary:
	var q := PhysicsRayQueryParameters3D.create(Vector3(x, 600.0, z), Vector3(x, -100.0, z), 1)
	q.exclude = exclude
	return _space.intersect_ray(q)


## First hit of the given kind under x / z (skips other colliders).
func _ray_kind(x: float, z: float, kind: StringName) -> Dictionary:
	var exclude: Array[RID] = []
	for i in 6:
		var hit := _ray(x, z, exclude)
		if hit.is_empty():
			return hit
		if (hit.collider as Object).get_meta(&"kind", &"") == kind:
			return hit
		exclude.append(hit.rid)
	return {}


## Moves the player in a straight line; checks the ground under it every tick.
## `paced`: one physics tick per 1 / 120 s of WALL time, so the worker threads
## get exactly the time they have in the game; a missing ground is a failure.
## Unpaced legs run as fast as the machine allows (simulated time is then
## several times faster than the workers), so they wait for the streamer
## instead of counting a miss.
func _travel(to: Vector2, speed: float, paced := false) -> void:
	var from := Vector2(player.position.x, player.position.z)
	var dist := from.distance_to(to)
	var dir := (to - from) / maxf(dist, 0.001)
	var done := 0.0
	var dt := 1.0 / Engine.physics_ticks_per_second
	player.linear_velocity = Vector3(dir.x, 0.0, dir.y) * speed
	var wall0 := Time.get_ticks_usec()
	var n := 0
	while done < dist:
		done = minf(dist, done + speed * dt)
		var p := from + dir * done
		var hit := _ray(p.x, p.y)
		if hit.is_empty() and not paced:
			waits += 1
			await _settle()
			hit = _ray(p.x, p.y)
		ticks += 1
		if hit.is_empty():
			misses += 1
			if misses <= 5:
				var cc := WorldData.chunk_of(p.x, p.y)
				var wc := streamer.get_chunk(cc)
				print("    no ground under the player at (%.1f, %.1f), chunk %s level %d wanted %d, anchor %s, jobs %d, chunk ops %d, bodies %d, pending %d" % [
						p.x, p.y, cc, streamer.level_of(cc), streamer.wanted_level(cc), streamer.anchor, streamer._jobs.size(),
						wc.ops.size() if wc != null else -1, wc.body_count() if wc != null else -1, streamer.pending_work()])
		else:
			player.position = Vector3(p.x, hit.position.y + 1.0, p.y)
		await get_tree().physics_frame
		n += 1
		if paced:
			var ahead := wall0 + int(n * dt * 1.0e6) - Time.get_ticks_usec()
			if ahead > 0:
				OS.delay_usec(ahead)
	player.linear_velocity = Vector3.ZERO


## Waits (wall clock, at most `max_s`) until the streamer has nothing left to do.
func _settle(max_s := 30.0) -> int:
	var n := 0
	var t0 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t0 < max_s * 1000.0 and (streamer.pending_work() > 0 or not streamer._garbage.is_empty()):
		await get_tree().process_frame
		n += 1
	for i in 4:
		await get_tree().process_frame
	return n


func _ring_full(centre: Vector2i) -> bool:
	for dz in range(-1, 2):
		for dx in range(-1, 2):
			var c := centre + Vector2i(dx, dz)
			if WorldData.in_grid(c.x, c.y) and streamer.level_of(c) != ChunkStreamer.FULL:
				return false
	return true


func _run() -> void:
	data = WorldData.new()
	if not data.open() or not FileAccess.file_exists(data.path_of("chunks/roads/chunk_08_08_roads.glb")):
		print("SKIP  world_stream_test: Oran Park map data is not installed (tools/install_oran_park.sh)")
		get_tree().quit(0)
		return
	_space = get_world_3d().direct_space_state
	streamer = ChunkStreamer.new()
	streamer.data = data
	streamer.skyline_radius = 2
	add_child(streamer)
	player = Probe.new()
	add_child(player)
	var start := Vector2(300.0, 400.0)
	player.position = Vector3(start.x, 100.0, start.y)

	# ---- 1. blocking spawn load ------------------------------------------
	var progress := [0, 0]
	var ms := streamer.load_around_blocking(player.position, func(done: int, total: int) -> void:
		progress[0] = done
		progress[1] = total)
	streamer.target = player
	await get_tree().physics_frame
	await get_tree().physics_frame
	print("spawn block: %.0f ms, %s" % [ms, streamer.stats_report()])
	check(_ring_full(Vector2i(8, 8)), "blocking load: 3 x 3 around (8, 8) is FULL")
	check(progress[1] > 100 and progress[0] == progress[1], "blocking load reports progress (%d / %d ops)" % [progress[0], progress[1]])
	check(streamer.terrain.backend_name() == "builtin", "default terrain backend is the built-in one")
	await _settle()
	var far_ok := true
	for dz in range(-2, 3):
		for dx in range(-2, 3):
			if streamer.level_of(Vector2i(8 + dx, 8 + dz)) < ChunkStreamer.FAR:
				far_ok = false
	check(far_ok, "skyline ring 5 x 5 loaded at FAR or better")
	check(streamer.level_of(Vector2i(8, 5)) == ChunkStreamer.NONE, "nothing loaded beyond the skyline ring")

	# ---- 2. terrain heights agree with the tiles ---------------------------
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var worst := 0.0
	var worst_q := 0.0
	var tested := 0
	var raw := data.load_raw(8, 8)
	for i in 400:
		var ix := rng.randi_range(1, 510)
		var iz := rng.randi_range(1, 510)
		var x := ix * WorldData.SPACING
		var z := iz * WorldData.SPACING
		var hit := _ray_kind(x + 0.01, z + 0.01, &"terrain")
		if hit.is_empty():
			continue
		tested += 1
		worst = maxf(worst, absf(hit.position.y - raw[iz * 512 + ix]))
		worst_q = maxf(worst_q, absf(streamer.height_at(x, z) - raw[iz * 512 + ix]))
	check(tested > 350 and worst < 0.03, "terrain colliders match the EXR tile at %d nodes (worst %.4f m)" % [tested, worst])
	check(worst_q < 0.001, "ChunkStreamer.height_at() matches the tile (worst %.5f m)" % worst_q)
	var chunk := streamer.get_chunk(Vector2i(8, 8))
	var mat := chunk.terrain_prep.get("material") as ShaderMaterial
	var himg: Image = (mat.get_shader_parameter(&"height_tex") as Texture2D).get_image() if mat != null else null
	var tex_worst := 1.0e9
	if himg != null and himg.get_width() == 513:
		tex_worst = 0.0
		for i in 200:
			var ix := rng.randi_range(0, 511)
			var iz := rng.randi_range(0, 511)
			tex_worst = maxf(tex_worst, absf(himg.get_pixel(ix, iz).r - raw[iz * 512 + ix]))
		var east := data.load_raw(9, 8)
		tex_worst = maxf(tex_worst, absf(himg.get_pixel(512, 100).r - east[100 * 512]))
	check(tex_worst < 0.0001, "built-in renderer's height texture = tile heights incl. the stitched border (worst %.6f m)" % tex_worst)
	if ClassDB.class_exists(&"Terrain3D"):
		var t3 := WorldTerrain3D.new()
		add_child(t3)
		var ok3 := t3.setup(data)
		var d3 := 1.0e9
		if ok3:
			var fake := WorldChunk.new()
			fake.coord = Vector2i(8, 8)
			t3.insert_far(fake, t3.prepare(8, 8, chunk.heights, data.load_surface(8, 8), data.tile_range(8, 8), true, {}))
			d3 = 0.0
			for i in 200:
				var ix := rng.randi_range(1, 510)
				var iz := rng.randi_range(1, 510)
				d3 = maxf(d3, absf(t3.height_at(ix * WorldData.SPACING, iz * WorldData.SPACING) - raw[iz * 512 + ix]))
			fake.free()
		check(ok3 and d3 < 0.001, "Terrain3D backend returns the tile heights (worst %.5f m)" % d3)
		t3.queue_free()
	else:
		print("NOTE  Terrain3D add-on not installed: backend comparison skipped")

	# ---- 3. surfaces ---------------------------------------------------------
	var graph := WorldRoadGraph.new()
	var road_ok := 0
	var road_n := 0
	if graph.load_bin(data.path_of("road_graph.bin")):
		for e in graph.edge_count:
			if road_n >= 400:
				break
			if not graph.is_car(e) or (graph.edge_flags[e] & (WorldRoadGraph.FLAG_BRIDGE | WorldRoadGraph.FLAG_TUNNEL)) != 0:
				continue
			var p := graph.lane_transform(e, 0.5).origin
			if WorldData.chunk_of(p.x, p.z) != Vector2i(8, 8):
				continue
			road_n += 1
			var hit := _ray(p.x, p.z)
			if not hit.is_empty() and (hit.collider as Object).get_meta(&"kind", &"") == &"road" \
					and int((hit.collider as Object).get_meta(&"surface", -1)) == 0 and absf(hit.position.y - p.y) < 0.3:
				road_ok += 1
	check(road_n >= 50 and road_ok >= road_n * 0.97, "road colliders: asphalt at the lane graph height on %d of %d lane midpoints" % [road_ok, road_n])
	var wrong := 0
	var total := 0
	var wrong_open := 0
	var total_open := 0
	var by_surface := {}
	for i in 6000:
		var x := rng.randf_range(-990.0, 1990.0)
		var z := rng.randf_range(-990.0, 1990.0)
		var top := _ray(x, z)
		var hit := _ray_kind(x, z, &"terrain")
		if hit.is_empty():
			continue
		total += 1
		var got := TerrainCells.surface_of_hit(hit.collider as Object, hit.position)
		var want := WorldSurface.surface_at(Vector3(x, 0.0, z))
		by_surface[want] = by_surface.get(want, 0) + 1
		var open: bool = (top.collider as Object).get_meta(&"kind", &"") == &"terrain"
		if open:
			total_open += 1
		if got != want:
			wrong += 1
			if open:
				wrong_open += 1
	var share := float(wrong) / maxf(total, 1)
	var share_open := float(wrong_open) / maxf(total_open, 1)
	print("    terrain surface vs raster on 9 km2 of town: %d of %d random points differ (%.2f %%); on terrain not covered by a road / building mesh: %d of %d (%.2f %%); raster mix %s" % [
			wrong, total, share * 100.0, wrong_open, total_open, share_open * 100.0, by_surface])
	check(total > 5700 and share_open < 0.01, "terrain colliders report the raster surface (error share on open terrain %.2f %% < 1 %%)" % (share_open * 100.0))
	var bld: Variant = JSON.parse_string(FileAccess.get_file_as_string(data.path_of("chunks/collision/chunk_08_08_bld.json")))
	var b_ok := 0
	var b_n := 0
	if typeof(bld) == TYPE_DICTIONARY:
		for b: Dictionary in bld["buildings"]:
			if b_n >= 60:
				break
			var fp: Array = b["fp"]
			if fp.size() != 4:
				continue                    # convex quads only: their centroid is inside
			var c := Vector2.ZERO
			for p: Array in fp:
				c += Vector2(p[0], p[1])
			c /= 4.0
			b_n += 1
			var hit := _ray(c.x, c.y)
			if not hit.is_empty() and (hit.collider as Object).get_meta(&"kind", &"") == &"building" and absf(hit.position.y - float(b["ycol"])) < 0.2:
				b_ok += 1
	check(b_n >= 20 and b_ok >= b_n * 0.95, "building collision: roof prism hit at ycol on %d of %d footprints" % [b_ok, b_n])
	check(streamer.road_polylines(Vector2i(8, 8)).size() > 50, "minimap hook returns the chunk's road polylines")

	# ---- 4. straight border crossing at 100 km/h ----------------------------
	var jobs0: int = streamer.stats["jobs_started"]
	await _travel(Vector2(1060.0, 400.0), 100.0 * KMH)
	check(streamer.anchor == Vector2i(8, 8), "anchor stays (8, 8) at 60 m past the border (hysteresis 80 m)")
	check(streamer.level_of(Vector2i(10, 8)) >= ChunkStreamer.FAR and streamer.wanted_level(Vector2i(10, 8)) == ChunkStreamer.FULL,
			"predictive loading wants the next column before the anchor moves")
	await _travel(Vector2(1400.0, 400.0), 100.0 * KMH)
	check(streamer.anchor == Vector2i(9, 8), "anchor moved to (9, 8)")
	await _settle()
	check(_ring_full(Vector2i(9, 8)), "3 x 3 around (9, 8) is FULL")
	check(streamer.level_of(Vector2i(7, 8)) == ChunkStreamer.FULL and streamer.get_chunk(Vector2i(7, 8)).shown == ChunkStreamer.FAR,
			"the column left behind is kept by the LRU, drawn as skyline")

	# ---- 5. hysteresis: back and forth over a border ------------------------
	await _travel(Vector2(1040.0, 400.0), 60.0 * KMH)
	await _settle()
	var changes0: int = streamer.stats["anchor_changes"]
	jobs0 = streamer.stats["jobs_started"]
	var unloaded0: int = streamer.stats["chunks_unloaded"]
	for i in 5:
		await _travel(Vector2(960.0, 400.0), 60.0 * KMH)
		await _travel(Vector2(1040.0, 400.0), 60.0 * KMH)
	check(streamer.stats["anchor_changes"] == changes0, "no anchor change while weaving +/- 40 m over the border")
	check(streamer.stats["jobs_started"] == jobs0 and streamer.stats["chunks_unloaded"] == unloaded0,
			"no chunk loaded or unloaded while weaving (no thrash)")

	# ---- 6. diagonal crossing -------------------------------------------------
	await _travel(Vector2(1700.0, 300.0), 100.0 * KMH)
	await _travel(Vector2(2300.0, -300.0), 100.0 * KMH)
	check(streamer.anchor == Vector2i(10, 7), "diagonal: anchor is (10, 7)")
	await _settle()
	check(_ring_full(Vector2i(10, 7)), "diagonal: 3 x 3 around (10, 7) is FULL")

	# ---- 7. fast run: 150 km/h over 4 borders -------------------------------
	var hist0 := streamer.slice_history.size()
	var misses0 := misses
	var wall := Time.get_ticks_msec()
	await _travel(Vector2(-1700.0, -450.0), 150.0 * KMH, true)
	print("    150 km/h run: 4.0 km in %.1f s of wall time (real time = 96 s)" % ((Time.get_ticks_msec() - wall) / 1000.0))
	check(misses == misses0, "150 km/h run in real time over 4 borders: ground under the player at every tick")
	check(streamer.anchor == Vector2i(6, 7), "150 km/h run: anchor is (6, 7)")
	await _settle()
	check(_ring_full(Vector2i(6, 7)), "150 km/h run: 3 x 3 around (6, 7) is FULL")
	check(streamer.level_of(Vector2i(10, 7)) != ChunkStreamer.FULL or streamer._lru.has(Vector2i(10, 7)),
			"chunks left 4 km behind are unloaded or in the LRU")
	check(streamer.level_of(Vector2i(11, 7)) == ChunkStreamer.NONE, "chunks outside every ring are gone")
	var loaded := streamer.loaded_chunks().size()
	check(loaded <= 25 + streamer.lru_size, "loaded chunk count is bounded (%d <= %d)" % [loaded, 25 + streamer.lru_size])
	var rep := streamer.stats_report()
	print("    streaming slices so far: %d, p50 %.2f ms, p95 %.2f ms, p99 %.2f ms, max %.2f ms; largest single op %.2f ms (kind %d); worker job avg %.0f ms, max %.0f ms" % [
			rep["slices"], rep.get("slice_p50_ms", 0.0), rep.get("slice_p95_ms", 0.0), rep.get("slice_p99_ms", 0.0), rep["max_slice_ms"],
			rep["max_op_ms"], rep["max_op_kind"], rep["job_ms_total"] / maxf(rep["jobs_done"], 1), rep["job_ms_max"]])
	check(float(rep.get("slice_p99_ms", 0.0)) <= 4.0, "main-thread streaming slice p99 <= 4 ms (%.2f ms, budget %.1f ms)" % [rep.get("slice_p99_ms", 0.0), streamer.budget_ms])
	check(streamer.slice_history.size() > hist0, "streaming happened during the run")

	# ---- 8. missing tile -> flat fallback ------------------------------------
	data.mark_missing(3, 7)
	await _travel(Vector2(-3300.0, -450.0), 200.0 * KMH)
	await _settle()
	var fb := streamer.get_chunk(Vector2i(3, 7))
	check(fb != null and fb.flat_fallback and fb.content == ChunkStreamer.FULL, "chunk without a height tile loads on flat fallback ground")
	await _travel(Vector2(-4500.0, -450.0), 100.0 * KMH)
	check(not _ray_kind(-4500.0, -450.0, &"terrain").is_empty(), "the fallback ground is solid")

	# ---- 9. loops: no leak ------------------------------------------------------
	var corners: Array[Vector2] = [Vector2(-3500.0, -1500.0), Vector2(-1500.0, -1500.0), Vector2(-1500.0, 500.0), Vector2(-3500.0, 500.0)]
	var counts: Array = []
	for lap in 3:
		for c in corners:
			await _travel(c, 300.0 * KMH)
		await _settle()
		streamer.trim()
		await _settle()
		counts.append([Performance.get_monitor(Performance.OBJECT_COUNT), Performance.get_monitor(Performance.OBJECT_NODE_COUNT),
				Performance.get_monitor(Performance.OBJECT_RESOURCE_COUNT), OS.get_static_memory_usage() / 1048576.0,
				streamer.loaded_chunks().size()])
		print("    lap %d: objects %d, nodes %d, resources %d, static memory %.0f MiB, chunks %d" % [lap + 1, counts[lap][0], counts[lap][1], counts[lap][2], counts[lap][3], counts[lap][4]])
	var grow := (float(counts[2][0]) - float(counts[1][0])) / maxf(float(counts[1][0]), 1.0)
	var mem_grow: float = counts[2][3] - counts[1][3]
	check(absf(grow) < 0.02, "object count is stable over repeated loops (%+.2f %% between lap 2 and 3)" % (grow * 100.0))
	check(mem_grow < 24.0, "static memory is stable over repeated loops (%+.1f MiB between lap 2 and 3)" % mem_grow)
	check(misses == 0, "ground under the player at every one of %d ticks (%d misses; unpaced legs waited for the streamer %d times)" % [ticks, misses, waits])
	rep = streamer.stats_report()
	print("final: %s" % rep)
	print("%s  world_stream_test: %d checks, %d failed" % ["PASS" if failures.is_empty() else "FAIL", checks, failures.size()])
	for f in failures:
		print("  failed: " + f)
	get_tree().quit(0 if failures.is_empty() else 1)

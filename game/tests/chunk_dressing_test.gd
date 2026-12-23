extends Node3D
## World dressing loader, headless (game/world/chunk_dressing_loader.gd):
##
##   godot --headless --path game res://tests/chunk_dressing_test.tscn
##
##  1. no sidecar: the loader follows the chunk signals and builds nothing
##  2. a synthetic sidecar (written here, in the pipeline's binary format):
##     nodes appear on chunk_loaded(FULL) only, instances decode to the right
##     transforms, one MultiMesh per kind per cell with shared meshes
##  3. density / quality knob thins deterministically; fences and signs stay
##  4. unload frees every node, also when the chunk leaves before its worker
##     is done; a damaged file is ignored
##  5. the shared meshes: triangle counts, impostor atlas
##  6. the installed Oran Park sidecar, when present (else SKIP)
##
## Exit code 0 = pass. Prints "CHUNK DRESSING: PASS".

class FakeStreamer:
	extends Node
	signal chunk_loaded(coord: Vector2i, level: int)
	signal chunk_unloaded(coord: Vector2i)

const TMP := "user://chunk_dressing_test"

var _failures: PackedStringArray = []


func _ready() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)
		print("  FAIL: ", what)


func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


func _wait_loader(loader: ChunkDressingLoader) -> void:
	var t0 := Time.get_ticks_msec()
	while loader.pending_work() > 0 and Time.get_ticks_msec() - t0 < 20000:
		await get_tree().process_frame
	await _frames(3)


## One record of layout 0 / layout 1 as the pipeline writes it.
static func _point(x: float, z: float, y_cm: int, yaw: int, scale: int, v: int, prio: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(10)
	b.encode_u16(0, int(round(x / 1000.0 * 65535.0)))
	b.encode_u16(2, int(round(z / 1000.0 * 65535.0)))
	b.encode_u16(4, y_cm)
	b.encode_u8(6, yaw)
	b.encode_u8(7, scale)
	b.encode_u8(8, v)
	b.encode_u8(9, prio)
	return b


static func _span(x: float, z: float, y_cm: int, yaw: int, length: int, pitch: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(10)
	b.encode_u16(0, int(round(x / 1000.0 * 65535.0)))
	b.encode_u16(2, int(round(z / 1000.0 * 65535.0)))
	b.encode_u16(4, y_cm)
	b.encode_u16(6, yaw)
	b.encode_u8(8, length)
	b.encode_s8(9, pitch)
	return b


## kinds: Array of [kind id, layout, Array of records]
static func _file(y_base: float, kinds: Array) -> PackedByteArray:
	var total := 0
	for k: Array in kinds:
		total += (k[2] as Array).size()
	var b := PackedByteArray()
	b.resize(16 + kinds.size() * 8)
	b.encode_u32(0, ChunkDressingLoader.MAGIC)
	b.encode_u16(4, ChunkDressingLoader.FORMAT_VERSION)
	b.encode_u16(6, kinds.size())
	b.encode_float(8, y_base)
	b.encode_u32(12, total)
	for i in kinds.size():
		b.encode_u8(16 + i * 8, int(kinds[i][0]))
		b.encode_u8(16 + i * 8 + 1, int(kinds[i][1]))
		b.encode_u32(16 + i * 8 + 4, (kinds[i][2] as Array).size())
	for k: Array in kinds:
		for rec: PackedByteArray in k[2]:
			b.append_array(rec)
	return b


func _write_synthetic(coord: Vector2i) -> Dictionary:
	DirAccess.make_dir_recursive_absolute(TMP + "/chunks/dressing")
	var kinds: Array = []
	var expect := {"prio": {}}
	# Trees: 64 per species on a grid, priorities 0, 4, 8 ... 252 (sorted, as the pipeline stores them).
	for kind in 3:
		var recs: Array = []
		var prios := PackedByteArray()
		for i in 64:
			var x := 30.0 + (i % 8) * 125.0 + kind * 7.0
			var z := 40.0 + (i / 8) * 125.0
			recs.append(_point(x, z, 250 + i, (i * 16) % 256, 96, i * 3, i * 4))
			prios.append(i * 4)
		kinds.append([kind, 0, recs])
		expect["prio"][kind] = prios
	var lights: Array = []
	for i in 20:
		lights.append(_point(500.0, 20.0 + i * 45.0, 300, 64, 96, 0, mini(i * 6, 127)))
	kinds.append([3, 0, lights])
	var signs: Array = []
	for i in 5:
		signs.append(_point(510.0, 100.0 + i * 150.0, 300, 0, 96, i, 0))
	kinds.append([4, 0, signs])
	var panels: Array = []
	for i in 30:
		panels.append(_span(200.0 + i * 2.4, 700.0, 280, 0, 192, 0))
	kinds.append([5, 1, panels])
	var wire: Array = []
	for i in 12:
		wire.append(_span(300.0, 800.0 + i * 2.0, 280, 16384, 160, 20))
	kinds.append([6, 1, wire])
	var f := FileAccess.open(ChunkDressingLoader.chunk_path(TMP, coord.x, coord.y), FileAccess.WRITE)
	f.store_buffer(_file(50.0, kinds))
	f.close()
	expect["counts"] = PackedInt32Array([64, 64, 64, 20, 5, 30, 12])
	return expect


func _nodes_of(loader: ChunkDressingLoader) -> Array:
	return loader.find_children("*", "MultiMeshInstance3D", true, false)


func _run() -> void:
	await _frames(2)
	DirAccess.make_dir_recursive_absolute(TMP)
	var coord := Vector2i(5, 6)
	ChunkDressingLoader.enabled = true
	ChunkDressingLoader.set_quality("ultra")
	var world := Node3D.new()
	add_child(world)
	var streamer := FakeStreamer.new()
	world.add_child(streamer)

	# 1. no sidecar at all
	var empty_dir := TMP + "/nothing_here"
	var loader := ChunkDressingLoader.install(world, streamer, empty_dir)
	streamer.chunk_loaded.emit(coord, WorldChunk.FULL)
	streamer.chunk_loaded.emit(Vector2i(0, 0), WorldChunk.FULL)
	await _frames(5)
	_check(loader.get_child_count() == 0, "no sidecar: the loader must stay empty (has %d children)" % loader.get_child_count())
	_check(loader.pending_work() == 0 and loader.is_loaded(coord), "no sidecar: the chunk counts as done at once")
	_check(int(loader.stats["missing"]) == 2, "no sidecar: both chunks reported missing")
	_check(not loader.is_processing(), "no sidecar: the loader must not process")
	streamer.chunk_unloaded.emit(coord)
	streamer.chunk_unloaded.emit(Vector2i(0, 0))
	_check(loader.loaded_count() == 0, "no sidecar: unload forgets the chunks")
	loader.queue_free()
	await _frames(2)
	print("  1. no sidecar: nothing built")

	# 2. synthetic sidecar
	var expect := _write_synthetic(coord)
	var counts: PackedInt32Array = expect["counts"]
	var node_count0 := int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT))
	loader = ChunkDressingLoader.install(world, streamer, TMP)
	streamer.chunk_loaded.emit(coord, WorldChunk.FAR)
	await _frames(3)
	_check(loader.loaded_count() == 0, "a FAR chunk must not load dressing")
	streamer.chunk_loaded.emit(coord, WorldChunk.FULL)
	streamer.chunk_loaded.emit(coord, WorldChunk.FULL)          # the streamer may say it twice
	await _wait_loader(loader)
	_check(loader.is_loaded(coord), "the chunk did not finish loading")
	_check(loader.get_child_count() == 1, "one root node per chunk (has %d)" % loader.get_child_count())
	_check(loader.stored_counts(coord) == counts, "stored counts %s, expected %s" % [loader.stored_counts(coord), counts])
	_check(loader.visible_counts(coord) == counts, "at density 1 everything shows: %s" % [loader.visible_counts(coord)])
	_check(int(loader.stats["instances"]) == 259, "259 instances expected, loader says %d" % int(loader.stats["instances"]))
	var nodes := _nodes_of(loader)
	var per := {}                              # [tier, kind] -> [node count, instances]
	var meshes := {}
	var bodies := loader.find_children("*", "CollisionObject3D", true, false).size()
	for n in nodes:
		var mmi := n as MultiMeshInstance3D
		var key := Vector2i(int(mmi.get_meta(&"tier")), int(mmi.get_meta(&"kind")))
		var row: Array = per.get(key, [0, 0])
		row[0] += 1
		row[1] += mmi.multimesh.instance_count
		per[key] = row
		if not meshes.has(key):
			meshes[key] = mmi.multimesh.mesh
		_check(meshes[key] == mmi.multimesh.mesh, "kind %s: the mesh must be shared" % key)
		_check(mmi.visibility_range_end > 0.0, "every node needs a visibility range end")
	_check(bodies == 0, "no physics bodies (found %d)" % bodies)
	# Trees: one mesh MultiMesh per species per 125 m cell (64 trees on a 125 m grid = 64 cells), all species
	# together in the 16 impostor cells; props per 125 m cell.
	for kind in 3:
		_check(per.get(Vector2i(0, kind), [0, 0]) == [64, 64], "species %d mesh tier: %s" % [kind, per.get(Vector2i(0, kind))])
	_check(per.get(Vector2i(1, 3), [0, 0]) == [16, 192], "impostor tier: %s" % [per.get(Vector2i(1, 3))])
	_check(per.get(Vector2i(2, 3), [0, 0])[1] == 20 and per.get(Vector2i(2, 4), [0, 0])[1] == 5, "lights / signs: %s" % per)
	_check(per.get(Vector2i(2, 5), [0, 0])[1] == 30 and per.get(Vector2i(2, 6), [0, 0])[1] == 12, "fences: %s" % per)
	_check(meshes[Vector2i(1, 3)] == ChunkDressingMeshes.impostor_mesh(), "the impostor tier uses the impostor mesh")
	# The decoded transforms (the headless renderer keeps no MultiMesh buffer, so parse() is read directly).
	# Species 0, i = 9 -> x 155, z 165, y 50 + 2.59, yaw 9 * 16 / 256 turn, scale 0.4 + 96 / 255 * 1.6.
	var parsed := ChunkDressingLoader.parse(FileAccess.get_file_as_bytes(ChunkDressingLoader.chunk_path(TMP, coord.x, coord.y)))
	_check(int(parsed.get("total", 0)) == 259, "parse(): 259 instances")
	var found := 0
	for item: Dictionary in parsed["items"]:
		var buf: PackedFloat32Array = item["buf"]
		var prio: PackedByteArray = item["prio"]
		_check(buf.size() == prio.size() * 16, "16 floats per instance")
		for i in range(1, prio.size()):
			_check(prio[i] >= prio[i - 1], "priorities must be sorted inside a MultiMesh (tier %d kind %d)" % [item["tier"], item["kind"]])
		for i in prio.size():
			var o := i * 16
			var bx := Vector3(buf[o], buf[o + 4], buf[o + 8])
			var by := Vector3(buf[o + 1], buf[o + 5], buf[o + 9])
			var pos := Vector3(buf[o + 3], buf[o + 7], buf[o + 11])
			_check(pos.x >= (item["lo"] as Vector3).x and pos.x <= (item["hi"] as Vector3).x and pos.y >= (item["lo"] as Vector3).y, "instance outside its box")
			if int(item["tier"]) == 0 and int(item["kind"]) == 0 and pos.distance_to(Vector3(155.0, 52.59, 165.0)) < 0.03:
				found += 1
				var s := 0.4 + 96.0 / 255.0 * 1.6
				_check(absf(by.length() - s) < 0.001, "scale of the known tree: %.4f, expected %.4f" % [by.length(), s])
				_check(bx.normalized().distance_to(Basis(Vector3.UP, TAU * 144.0 / 256.0).x) < 0.001, "yaw of the known tree")
			elif int(item["kind"]) == 5 and i == 0:
				# local +X along the run, scaled to the panel length (192 * 0.0125 = 2.4 m)
				_check(absf(bx.length() - 2.4) < 0.001 and bx.normalized().distance_to(Vector3.RIGHT) < 0.001, "fence panel basis %s" % bx)
			elif int(item["kind"]) == 6 and i == 0:
				_check(bx.normalized().distance_to(Vector3(0.0, sin(deg_to_rad(10.0)), -cos(deg_to_rad(10.0)))) < 0.001, "wire panel direction %s (yaw 90, pitch 10)" % bx.normalized())
				_check(absf(bx.length() - 2.0) < 0.001, "wire panel length %.3f" % bx.length())
			elif int(item["kind"]) == 4:
				_check(absf(buf[o + 12] * 8.0 - round(buf[o + 12] * 8.0)) < 0.001, "sign face index in the instance colour")
	_check(found == 1, "the tree at (155, 52.59, 165) was found %d times" % found)
	print("  2. synthetic sidecar: %d nodes, %d instances, main thread %.2f ms, worker %.2f ms" % [nodes.size(), int(loader.stats["instances"]),
		float(loader.chunk_report[coord]["main_ms"]), float(loader.chunk_report[coord]["worker_ms"])])

	# 3. density knob
	var prio_sets: Dictionary = expect["prio"]
	for d: float in [1.0, 0.6, 0.35, 0.0]:
		ChunkDressingLoader.set_density(d)
		var shown := loader.visible_counts(coord)
		var limit := int(floor(d * 255.0))
		for kind in 3:
			var want := 0
			for p in (prio_sets[kind] as PackedByteArray):
				if p <= limit:
					want += 1
			_check(shown[kind] == want, "density %.2f species %d: %d shown, expected %d" % [d, kind, shown[kind], want])
		_check(shown[4] == 5 and shown[5] == 30 and shown[6] == 12, "density %.2f must keep signs and fences: %s" % [d, shown])
		# impostor cards thin exactly like the meshes
		var cards := 0
		var trees := 0
		for n in _nodes_of(loader):
			var mmi := n as MultiMeshInstance3D
			if int(mmi.get_meta(&"tier")) == 1:
				cards += mmi.multimesh.visible_instance_count
			elif int(mmi.get_meta(&"tier")) == 0:
				trees += mmi.multimesh.visible_instance_count
		_check(cards == trees, "density %.2f: %d cards for %d trees" % [d, cards, trees])
	var a := loader.visible_counts(coord)
	ChunkDressingLoader.set_density(0.6)
	var b1 := loader.visible_counts(coord)
	ChunkDressingLoader.set_density(1.0)
	ChunkDressingLoader.set_density(0.6)
	_check(loader.visible_counts(coord) == b1 and a != b1, "thinning must be deterministic")
	_check(b1[3] == 20, "lights (priority <= 127) all stay at density 0.6: %d" % b1[3])
	for q in ChunkDressingLoader.QUALITY_NAMES:
		_check(ChunkDressingLoader.set_quality(q), "set_quality(%s)" % q)
		_check(is_equal_approx(ChunkDressingLoader.density, float(ChunkDressingLoader.PRESETS[q][0])), "preset %s density" % q)
	_check(not ChunkDressingLoader.set_quality("nonsense"), "an unknown preset is refused")
	var low_first: Array = []
	for q: String in ["low", "ultra"]:
		ChunkDressingLoader.set_quality(q)
		var s := 0
		for v in loader.visible_counts(coord):
			s += v
		low_first.append(s)
	_check(low_first[0] < low_first[1], "low shows fewer instances than ultra: %s" % [low_first])
	print("  3. density knob: low %d, ultra %d instances shown" % [low_first[0], low_first[1]])

	# 4. unload / leaks / damaged file
	streamer.chunk_unloaded.emit(coord)
	# The loader frees an unloaded chunk node by node under free_budget_ms per frame.
	for _i: int in 240:
		await _frames(1)
		if loader.get_child_count() == 0:
			break
	_check(loader.get_child_count() == 0 and loader.loaded_count() == 0, "unload must free the chunk root")
	_check(int(loader.stats["nodes"]) == 0 and int(loader.stats["instances"]) == 0, "node / instance counters back to 0: %s" % loader.stats)
	for i in 6:                                   # leave before the worker is done, again and again
		streamer.chunk_loaded.emit(coord, WorldChunk.FULL)
		if i % 2 == 0:
			await get_tree().process_frame
		streamer.chunk_unloaded.emit(coord)
	await _frames(30)
	_check(loader.get_child_count() == 0 and not loader.is_processing(), "load / unload races must leave nothing behind")
	var bad := Vector2i(7, 7)
	var f := FileAccess.open(ChunkDressingLoader.chunk_path(TMP, bad.x, bad.y), FileAccess.WRITE)
	f.store_buffer(PackedByteArray([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]))
	f.close()
	streamer.chunk_loaded.emit(bad, WorldChunk.FULL)
	await _wait_loader(loader)
	_check(loader.is_loaded(bad) and loader.get_child_count() == 0, "a damaged file loads as nothing")
	streamer.chunk_unloaded.emit(bad)
	loader.queue_free()
	await _frames(4)
	var node_count1 := int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT))
	_check(node_count1 == node_count0, "leaked nodes: %d before, %d after" % [node_count0, node_count1])
	print("  4. unload: no nodes left (%d -> %d)" % [node_count0, node_count1])

	# 5. shared meshes
	var names := ChunkDressingMeshes.KIND_NAMES
	var line := ""
	for k in names.size():
		var tris := ChunkDressingMeshes.triangles(k)
		line += "%s %d, " % [names[k], tris]
		_check(tris > 0 and tris <= 600, "%s: %d triangles (budget 600)" % [names[k], tris])
		_check(ChunkDressingMeshes.mesh(k).get_aabb().size.y > 1.0, "%s mesh has no height" % names[k])
	var tex: Array = ChunkDressingMeshes.impostor_textures()
	var img := (tex[0] as Texture2D).get_image()
	_check(img.get_width() == ChunkDressingMeshes.TILE * ChunkDressingMeshes.VIEWS and img.get_height() == ChunkDressingMeshes.TILE * 3, "impostor atlas size")
	for k in 3:
		for view in ChunkDressingMeshes.VIEWS:
			var solid := 0
			for y in ChunkDressingMeshes.TILE:
				for x in ChunkDressingMeshes.TILE:
					if img.get_pixel(view * ChunkDressingMeshes.TILE + x, k * ChunkDressingMeshes.TILE + y).a > 0.5:
						solid += 1
			var cover := float(solid) / (ChunkDressingMeshes.TILE * ChunkDressingMeshes.TILE)
			_check(cover > 0.12 and cover < 0.9, "impostor tile %s view %d covers %.2f of its tile" % [names[k], view, cover])
	print("  5. meshes: triangles %simpostor 2; built in %.0f ms (impostor atlas %s)" % [line, ChunkDressingMeshes.build_ms,
		"from user://cache" if ChunkDressingMeshes.impostor_from_cache else "rasterised"])

	# 6. the installed sidecar
	var real := "res://assets/map_data"
	var index_path := real + "/" + ChunkDressingLoader.DRESSING_DIR + "/index.json"
	if FileAccess.file_exists(index_path):
		var index: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(index_path))
		ChunkDressingLoader.set_quality("medium")
		loader = ChunkDressingLoader.new()
		loader.map_dir = real
		world.add_child(loader)
		var total := 0
		var want_total := 0
		var worst := 0.0
		for c: Vector2i in [Vector2i(8, 8), Vector2i(7, 8), Vector2i(10, 11), Vector2i(0, 0)]:
			loader.load_chunk(c)
			loader.finish_blocking()
			var entry: Dictionary = index["chunks"].get("%02d_%02d" % [c.x, c.y], {})
			var have := int(loader.chunk_report[c]["count"])
			_check(have == int(entry.get("count", 0)), "chunk %s: %d instances loaded, index says %d" % [c, have, int(entry.get("count", 0))])
			total += have
			want_total += int(entry.get("count", 0))
			worst = maxf(worst, float(loader.chunk_report[c]["main_ms"]))
			print("     chunk %s: %d instances in %d nodes, main thread %.2f ms, worker %.1f ms" % [c, have, int(loader.chunk_report[c]["nodes"]),
				float(loader.chunk_report[c]["main_ms"]), float(loader.chunk_report[c]["worker_ms"])])
		_check(total == want_total and total > 0, "installed sidecar: %d instances" % total)
		loader.queue_free()
		await _frames(3)
		print("  6. installed sidecar: %d instances in 4 chunks, worst chunk %.2f ms on the main thread" % [total, worst])
	else:
		print("  SKIP: the Oran Park dressing sidecar is not installed (tools/extract_oran_park_dressing.py)")

	DirAccess.remove_absolute(ChunkDressingLoader.chunk_path(TMP, coord.x, coord.y))
	DirAccess.remove_absolute(ChunkDressingLoader.chunk_path(TMP, bad.x, bad.y))
	if _failures.is_empty():
		print("CHUNK DRESSING: PASS")
		get_tree().quit(0)
	else:
		print("CHUNK DRESSING: FAIL (%d)" % _failures.size())
		for msg in _failures:
			print("  - ", msg)
		get_tree().quit(1)

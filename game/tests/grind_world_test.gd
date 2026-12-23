extends Node3D
## Rails in the world, headless:
##
##   godot --headless --path game --fixed-fps 120 res://tests/grind_world_test.tscn [-- --rides=40] [-- --no-oran]
##
##  1. ChunkRailLoader: rail data / meshes / bodies appear with a chunk and are
##     gone after it unloads; main-thread time per chunk is measured over
##     every chunk that has rails.
##  2. Every rail of every hero zone is ridden by the REAL bike.
##  3. A sample of the baked OSM rails (with their collision) is ridden too.
##  4. StaticRails / GrindKit: the non-streamed maps get their zones.
##
## Exit code 0 = pass. Prints "GRIND WORLD: PASS". Without the Oran Park rail
## data (assets/map_data/chunks/rails) parts 1 and 3 are skipped with a note.

const BIKE_SCENE := "res://bike/player_bike.tscn"
const MAP_DIR := "res://assets/map_data"

var _bike: EBikeBody3D
var _ctl: GrindController
var _failures: PackedStringArray = []
var _report: PackedStringArray = []
var _started: Array = []
var _ended: Array = []
var _rides := 40
var _oran := true


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--rides="):
			_rides = int(a.trim_prefix("--rides="))
		elif a == "--no-oran":
			_oran = false
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)
		print("  FAIL: ", what)


func _ticks(n: int) -> void:
	for i in n:
		await get_tree().physics_frame


func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


func _run() -> void:
	await _ticks(3)
	var index_path := MAP_DIR + "/chunks/rails/index.json"
	var have := _oran and FileAccess.file_exists(index_path)
	if have:
		await _part_loader()
	else:
		_report.append("loader: SKIPPED (no %s)" % index_path)
	_spawn_bike()
	await _part_hero()
	if have:
		await _part_osm_rides()
	await _part_static()
	print("--- report")
	for line in _report:
		print(line)
	if _failures.is_empty():
		print("GRIND WORLD: PASS")
	else:
		print("GRIND WORLD: FAIL (%d)" % _failures.size())
		for f in _failures:
			print("  - ", f)
	get_tree().quit(0 if _failures.is_empty() else 1)


# ------------------------------------------------------------------ loader ---

func _part_loader() -> void:
	print("== loader")
	var cat := RailCatalog.for_map("oran_park", MAP_DIR)
	var coords: Array[Vector2i] = []
	var busiest := Vector2i(-1, -1)
	var most := 0
	for key: String in cat.chunk_stats:
		var n := int((cat.chunk_stats[key] as Dictionary).get("rails", 0))
		if n <= 0:
			continue
		var parts := key.split("_")
		var c := Vector2i(int(parts[0]), int(parts[1]))
		coords.append(c)
		if n > most:
			most = n
			busiest = c
	_check(not coords.is_empty(), "index.json lists no chunk with rails")
	var base := GrindRailIndex.rail_count()
	var loader := ChunkRailLoader.new()
	loader.map_dir = MAP_DIR
	add_child(loader)

	# 3 x 3 bubble around the busiest chunk, through the normal per-frame path.
	var bubble: Array[Vector2i] = []
	for dz in [-1, 0, 1]:
		for dx in [-1, 0, 1]:
			var c := busiest + Vector2i(dx, dz)
			if WorldData.in_grid(c.x, c.y):
				bubble.append(c)
				loader.load_chunk(c)
	var guard := 0
	while loader.pending_work() > 0 and guard < 3000:
		await get_tree().process_frame
		guard += 1
	_check(loader.pending_work() == 0, "3x3 bubble did not finish loading")
	var expect := 0
	var hero := 0
	for c in bubble:
		for rec: Dictionary in cat.load_chunk(c.x, c.y):
			if String(rec["rail_id"]).begins_with("hero_"):
				hero += 1
			else:
				expect += 1
		cat.drop_chunk(c.x, c.y)
	_check(GrindRailIndex.rail_count() - base == expect, "bubble registered %d rails, JSON has %d" % [GrindRailIndex.rail_count() - base, expect])
	var meshes := loader.find_children("*", "MeshInstance3D", true, false).size()
	var bodies := loader.find_children("*", "StaticBody3D", true, false).size()
	_check(meshes > 0, "no rail mesh in the bubble")
	_check(bodies > 0, "no rail collision body in the bubble")
	var rep: Dictionary = loader.chunk_report.get(busiest, {})
	_report.append("loader 3x3 around %s: %d rails (%d hero skipped), %d mesh instances, %d bodies, %d frames; busiest chunk %s" % [
			busiest, expect, hero, meshes, bodies, guard, rep])
	_report.append("loader per-frame cost while streaming: max %.3f ms (budget %.1f ms)" % [loader.stats["max_frame_ms"], loader.budget_ms])
	for c in bubble:
		loader.unload_chunk(c)
	await _frames(3)
	_check(GrindRailIndex.rail_count() == base, "rails left in the index after unload: %d" % (GrindRailIndex.rail_count() - base))
	_check(loader.find_children("*", "MeshInstance3D", true, false).is_empty(), "rail meshes left after unload")
	_check(loader.find_children("*", "StaticBody3D", true, false).is_empty(), "rail bodies left after unload")
	_check(loader.get_child_count() == 0, "loader still has %d children after unload" % loader.get_child_count())

	# Every chunk with rails, one at a time: main-thread cost per chunk.
	var worst := 0.0
	var worst_at := Vector2i.ZERO
	var sum := 0.0
	var worst_rails_only := 0.0
	var max_tris := 0
	var max_surf := 0
	var worker_max := 0.0
	for c in coords:
		loader.load_chunk(c)
		loader.finish_blocking()
		var r: Dictionary = loader.chunk_report.get(c, {})
		var ms := float(r.get("main_ms", 0.0))
		sum += ms
		if ms > worst:
			worst = ms
			worst_at = c
		worst_rails_only = maxf(worst_rails_only, float(r.get("rails_ms", 0.0)))
		max_tris = maxi(max_tris, int(r.get("tris", 0)))
		max_surf = maxi(max_surf, int(r.get("surfaces", 0)))
		worker_max = maxf(worker_max, float(r.get("worker_ms", 0.0)))
		loader.unload_chunk(c)
	await _frames(2)
	_report.append("loader, all %d chunks with rails: main thread per chunk mean %.3f ms, max %.3f ms (chunk %s); spline registration alone max %.3f ms; worker max %.1f ms; max %d tris, max %d surfaces (= draw calls) per chunk" % [
			coords.size(), sum / maxf(coords.size(), 1.0), worst, worst_at, worst_rails_only, worker_max, max_tris, max_surf])
	_check(worst_rails_only < 1.0, "Path/trigger data of one chunk took %.3f ms on the main thread (limit 1 ms)" % worst_rails_only)
	_check(max_surf <= 3, "a chunk's rail mesh has %d surfaces (limit 3)" % max_surf)
	_check(GrindRailIndex.rail_count() == base, "rails left after the sweep")

	# Node mode: one GrindRail3D (+ GrindTrigger) per rail, freed with the chunk.
	loader.as_nodes = true
	loader.node_triggers = true
	loader.build_visuals = false
	loader.build_collision = false
	loader.load_chunk(busiest)
	loader.finish_blocking()
	await _frames(2)
	var paths := loader.find_children("*", "Path3D", true, false).size()
	var areas := loader.find_children("*", "Area3D", true, false).size()
	var r2: Dictionary = loader.chunk_report.get(busiest, {})
	_check(paths == int(r2.get("rails", -1)) and paths > 0, "node mode built %d Path3D for %s rails" % [paths, r2.get("rails")])
	_check(areas == paths, "node mode built %d GrindTrigger areas for %d rails" % [areas, paths])
	_check(get_tree().get_nodes_in_group(&"grind_rail").size() >= paths, "Path3D rails are not in group grind_rail")
	_report.append("loader node mode (Path3D + GrindTrigger Area3D), chunk %s: %d rails, main thread %.3f ms total (spread over frames by the budget)" % [busiest, paths, float(r2.get("main_ms", 0.0))])
	loader.unload_chunk(busiest)
	await _frames(3)
	_check(loader.find_children("*", "Path3D", true, false).is_empty(), "Path3D nodes left after unload")
	_check(GrindRailIndex.rail_count() == base, "rails left after node-mode unload")
	loader.queue_free()
	await _frames(2)


# ------------------------------------------------------------------- rides ---

func _spawn_bike() -> void:
	var ground := StaticBody3D.new()
	ground.name = "Ground"
	ground.collision_layer = 1
	ground.set_meta(&"surface", 0)
	var box := BoxShape3D.new()
	box.size = Vector3(40000.0, 2.0, 40000.0)
	var cs := CollisionShape3D.new()
	cs.shape = box
	cs.position = Vector3(0.0, -1.0, 0.0)
	ground.add_child(cs)
	add_child(ground)
	_bike = (load(BIKE_SCENE) as PackedScene).instantiate() as EBikeBody3D
	_bike.name = "Bike"
	add_child(_bike)
	_ctl = GrindController.new()
	_ctl.name = "GrindController"
	_ctl.mode_override = 1
	_bike.add_child(_ctl)
	_ctl.grind_started.connect(func(st: Dictionary) -> void: _started.append(st))
	_ctl.grind_ended.connect(func(st: Dictionary, reason: StringName) -> void: _ended.append([st, reason]))


## Drops the bike onto the start of `pts` moving along it; returns [started, reason, distance, rail_id].
func _ride(pts: PackedVector3Array, speed: float) -> Array:
	var total := RailCatalog.polyline_length(pts)
	var s0 := minf(0.6, total * 0.1)
	var at := RailCatalog.point_at(pts, s0)
	var dir := (RailCatalog.point_at(pts, s0 + 0.5) - at).normalized()
	var fwd := dir
	var up0 := (Vector3.UP - fwd * fwd.y).normalized()
	var right0 := fwd.cross(up0)
	var basis := Basis(right0, up0, -fwd)
	var guard := at + Vector3(0.0, 0.2, 0.0) + right0 * _ctl.peg_offset
	_started.clear()
	_ended.clear()
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_ctl.enabled = false
	_bike.reset_bike(Transform3D(basis, guard - basis * _ctl.peg_local()))
	await _ticks(2)
	_bike.linear_velocity = dir * speed + Vector3(0.0, -0.8, 0.0)
	_bike.angular_velocity = Vector3.ZERO
	_ctl.enabled = true
	_ctl._cooldown_until = 0.0
	_ctl._last_rail = null
	_ctl._touched_ground = true
	var left := int((total / maxf(speed * 0.4, 1.0) + 3.0) * 120.0)
	while left > 0 and _ended.is_empty():
		await get_tree().physics_frame
		left -= 1
		if _started.is_empty() and left % 120 == 0 and _bike.global_position.y < at.y - 2.0:
			break
	if _started.is_empty():
		return [false, &"", 0.0, &""]
	if _ended.is_empty():
		return [true, &"timeout", float(_ctl.get_grind_state().get("distance_m", 0.0)), _started[0]["rail_id"]]
	return [true, _ended[0][1], float(_ended[0][0]["distance_m"]), _started[0]["rail_id"]]


func _part_hero() -> void:
	print("== hero zones")
	var x := 2000.0
	for zone: StringName in HeroSpot.SIZES:
		var spot := HeroSpot.new()
		spot.zone_id = zone
		spot.position = Vector3(x, 0.02, 2000.0)
		add_child(spot)
		x += 200.0
		await _ticks(3)
		_check(spot.rails.size() >= 2, "%s has %d rails" % [zone, spot.rails.size()])
		var ok := 0
		var notes: PackedStringArray = []
		var ids := {}
		for rail in spot.rails:
			_check(not ids.has(rail.rail_id), "duplicate rail id %s" % rail.rail_id)
			ids[rail.rail_id] = true
			_check(String(rail.rail_id).begins_with("hero_"), "hero rail id %s lacks the hero_ prefix" % rail.rail_id)
			_check(GrindMaterials.is_material(rail.material_type), "%s: bad material" % rail.rail_id)
			var pts := GrindRailData.world_points(rail)
			var total := RailCatalog.polyline_length(pts)
			var res: Array = await _ride(pts, 9.0)
			var need := minf(total * 0.6, total - 1.5)
			# A stall is the material's friction doing its job on a long rail, not a defect.
			var good: bool = res[0] and res[3] == rail.rail_id and res[1] != &"reset" and res[1] != &"timeout" \
					and (float(res[2]) >= need or (res[1] == &"stall" and float(res[2]) > 12.0))
			if good:
				ok += 1
			else:
				notes.append("%s len %.1f -> started=%s on=%s reason=%s d=%.1f" % [rail.rail_id, total, res[0], res[3], res[1], res[2]])
			_check(good, "hero rail not rideable: %s len %.1f started=%s on=%s reason=%s d=%.1f" % [rail.rail_id, total, res[0], res[3], res[1], res[2]])
		_report.append("hero %s: %d rails, %d ridden end to end (Arcade, 9 m/s); %d tris, 4 surfaces, built in %.1f ms; spots %s" % [
				zone, spot.rails.size(), ok, int(spot.stats.get("tris", 0)), float(spot.stats.get("build_ms", 0.0)), spot.spot_ids().size()])
		var before := GrindRailIndex.rail_count()
		var n := spot.rails.size()
		spot.queue_free()
		await _frames(2)
		_check(GrindRailIndex.rail_count() == before - n, "%s: rails left in the index after the zone was freed" % zone)


func _part_osm_rides() -> void:
	print("== baked rails")
	var cat := RailCatalog.for_map("oran_park", MAP_DIR)
	var loader := ChunkRailLoader.new()
	loader.map_dir = MAP_DIR
	loader.build_visuals = false
	add_child(loader)
	# A deterministic sample over the chunks, a few rails of every kind.
	var keys: Array = cat.chunk_stats.keys()
	keys.sort()
	var by_kind := {}
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261223
	var picked: Array = []
	for key: String in keys:
		if int((cat.chunk_stats[key] as Dictionary).get("rails", 0)) <= 0:
			continue
		var parts := key.split("_")
		var c := Vector2i(int(parts[0]), int(parts[1]))
		var recs := cat.load_chunk(c.x, c.y)
		cat.drop_chunk(c.x, c.y)
		for rec: Dictionary in recs:
			if String(rec["rail_id"]).begins_with("hero_"):
				continue
			var kind: StringName = rec["kind"]
			if int(by_kind.get(kind, 0)) >= maxi(_rides / 6, 2) or rng.randf() > 0.08:
				continue
			by_kind[kind] = int(by_kind.get(kind, 0)) + 1
			picked.append([c, rec])
	var ok := 0
	var fails: PackedStringArray = []
	var loaded := Vector2i(-1, -1)
	# The test ground sits at y = 0; the rails are at their real heights, so the bike only meets the rail solids.
	for row: Array in picked:
		var c: Vector2i = row[0]
		var rec: Dictionary = row[1]
		if c != loaded:
			if loaded.x >= 0:
				loader.unload_chunk(loaded)
			loader.load_chunk(c)
			loader.finish_blocking()
			loaded = c
			await _ticks(2)
		var pts: PackedVector3Array = rec["points"]
		var total := RailCatalog.polyline_length(pts)
		var res: Array = await _ride(pts, 8.0)
		var need := minf(total * 0.5, total - 1.5)
		var good: bool = res[0] and res[1] != &"reset" and res[1] != &"timeout" and (float(res[2]) >= need or res[3] != rec["rail_id"] or (res[1] == &"stall" and float(res[2]) > 12.0))
		if good:
			ok += 1
		else:
			fails.append("%s (%s, %.1f m, chunk %s): started=%s on=%s reason=%s d=%.1f" % [rec["rail_id"], rec["kind"], total, c, res[0], res[3], res[1], res[2]])
	if loaded.x >= 0:
		loader.unload_chunk(loaded)
	loader.queue_free()
	await _frames(2)
	_report.append("baked rails ridden with their collision in place: %d of %d (per kind %s)" % [ok, picked.size(), by_kind])
	for f in fails:
		_report.append("   not ridden: " + f)
	_check(picked.size() > 0, "no baked rail sampled")
	_check(ok >= int(ceil(picked.size() * 0.9)), "only %d of %d sampled baked rails could be ridden" % [ok, picked.size()])


func _part_static() -> void:
	print("== static maps")
	for map_id in StaticRails.map_ids():
		var recs := StaticRails.records_for(map_id)
		_check(recs.size() >= 2, "%s has %d built-in rails" % [map_id, recs.size()])
		var cat := RailCatalog.for_map(map_id)
		_check(cat.spot_ids().size() >= 2, "%s catalog has %d spots" % [map_id, cat.spot_ids().size()])
		_report.append("static %s: %d rails, %d named spots" % [map_id, recs.size(), cat.spot_ids().size()])
	var world := Node3D.new()
	add_child(world)
	var before := GrindRailIndex.rail_count()
	var spots := GrindKit.add_static_rails(world, "pump_track")
	await _ticks(2)
	_check(spots.size() == 1 and GrindRailIndex.rail_count() - before == StaticRails.records_for("pump_track").size(),
			"GrindKit.add_static_rails registered %d rails" % (GrindRailIndex.rail_count() - before))
	# The scene rails and the server-side records agree.
	if spots.size() == 1:
		var a := spots[0].records()
		var b := StaticRails.records_for("pump_track")
		var same := a.size() == b.size()
		for i in mini(a.size(), b.size()):
			var pa: PackedVector3Array = a[i]["points"]
			var pb: PackedVector3Array = b[i]["points"]
			same = same and a[i]["rail_id"] == b[i]["rail_id"] and pa.size() == pb.size() and pa[0].distance_to(pb[0]) < 0.01
		_check(same, "scene rails and StaticRails records differ")
	var kit := GrindKit.attach(_bike, "pump_track", world)
	_check(kit == _ctl, "GrindKit.attach made a second controller")
	world.queue_free()
	await _frames(2)
	_check(GrindRailIndex.rail_count() == before, "static rails left in the index")

class_name ChunkStreamer
extends Node3D
## Streams the Oran Park map around a target (docs/WORLD_STREAMING.md).
##
##   var data := WorldData.new()
##   data.open()
##   var streamer := ChunkStreamer.new()
##   streamer.data = data
##   world.add_child(streamer)
##   streamer.load_around_blocking(spawn_position)      # with progress signal
##   streamer.target = bike
##
## Rings around the ANCHOR chunk (the target's chunk, with hysteresis):
##   FULL  (2 * detail_radius + 1)^2   terrain patches + collision cells, road
##         meshes with one static body per surface, LOD0 / LOD1 buildings,
##         building collision
##   FAR   out to skyline_radius       coarse terrain + LOD2 silhouettes
## plus the FULL block around the point the target reaches in `lookahead_s`
## (predictive loading) and up to `lru_size` chunks that just left the ring.
##
## Threading: one WorkerThreadPool task per chunk reads and decodes files and
## prepares everything that may live off the scene tree (meshes, materials,
## textures, face lists). The main thread only runs small "ops" (add one
## subtree, build one collision piece) and stops when `budget_ms` of the frame
## is used; every physics shape is cut so that one op stays well under the
## budget (Jolt builds shapes when the body enters the tree: 0.6 ms per 1,000
## triangles, 0.2 ms per 65 x 65 height cell).

signal chunk_loaded(coord: Vector2i, level: int)
signal chunk_unloaded(coord: Vector2i)
## During load_around_blocking(): main-thread ops done / known so far.
signal load_progress(done: int, total: int)

const NONE := WorldChunk.NONE
const FAR := WorldChunk.FAR
const FULL := WorldChunk.FULL

const OP_TERRAIN_FAR := 0
const OP_NODE_FAR := 1
const OP_TERRAIN_DETAIL := 2
const OP_NODE_DETAIL := 3
const OP_CELL := 4
const OP_TRIMESH := 5
const OP_FINISH := 6
## op_trace kinds of the display changes of _evict() (not ops of a job).
const EV_SHOW_FULL := 10
const EV_SHOW_FAR := 11
const EV_REMOVE := 12
const EV_STRIP := 13
const EV_REDRAW := 14

const LAYER_WORLD := 1
const BUILDING_SURFACE := 3          ## roofs and walls: smooth concrete (PumpTarmac)

## Chunks of full detail around the anchor: 1 = 3 x 3.
@export_range(0, 2) var detail_radius := 1
## Chunks of skyline around the anchor: 2 = 5 x 5, 3 = 7 x 7, <= detail_radius = off.
@export_range(0, 5) var skyline_radius := 3
## The anchor moves only when the target is this far past its chunk's border.
@export var hysteresis_m := 80.0
## Predictive loading: seconds of travel looked ahead (0 = off).
@export var lookahead_s := 8.0
## Main-thread time per frame for insertion ops (ms).
@export var budget_ms := 2.0
## Main-thread time per frame for freeing unloaded chunks (ms).
@export var free_budget_ms := 0.6
## One GPU upload step (a chunk's buildings, its roads or its terrain textures) per drawn frame.
@export var gate_uploads := true
## Display changes per frame when the anchor moves (a chunk switched to FULL or FAR, hidden,
## removed or stripped): each one touches every mesh instance of the chunk in the renderer, and
## the eleven to sixteen of one anchor change in ONE frame were a 20 - 30 ms frame 80 m past a
## chunk border (docs/PERFORMANCE.md). Nearest FULL chunk first. Blocking loads are not limited.
@export var changes_per_frame := 1
## New worker jobs started per frame (a job start creates the chunk node and probes files).
@export var job_starts_per_frame := 1
## Full chunks kept after they leave the ring.
@export var lru_size := 6
## Worker tasks running at once while riding (the blocking load uses more).
@export var max_parallel_jobs := 3
## LOD0 buildings (walls with openings, eaves) up to this distance, LOD1 beyond.
@export var lod0_end := 300.0
@export var lod_margin := 30.0
## Largest collision mesh piece (triangles): 0.6 ms per 1,000 on the main thread.
@export var max_piece_tris := 1500
@export var build_collision := true
## False = collision only (no meshes, no terrain rendering).
@export var build_visuals := true
## Terrain backend: "auto" / "builtin" / "terrain3d".
@export var terrain_backend := "auto"
## Building shadows (LOD0 only).
@export var building_shadows := true
## Use chunks/visual_lod/chunk_XX_YY_lod{0,1,2}.glb when a chunk has them (else the combined file).
@export var use_lod_split := true
## Diagnostics (tests/perf_bench.gd): set to an Array and every visual op is
## appended as [frame drawn, op kind, chunk coord, ms]. Null = off.
var op_trace: Variant = null

var data: WorldData
var terrain: WorldTerrain
## Followed node (bike or camera). Without one call set_focus().
var target: Node3D
var anchor := Vector2i(-1000, -1000)
## Counters and timings (see stats_report()).
var stats := {
	"jobs_started": 0, "jobs_done": 0, "ops_run": 0, "max_op_ms": 0.0, "max_op_kind": -1,
	"max_slice_ms": 0.0, "chunks_unloaded": 0, "job_ms_total": 0.0, "job_ms_max": 0.0,
	"anchor_changes": 0, "pieces": 0, "cells": 0,
}
## Main-thread time of the last frame in ms: x = bookkeeping (wanted set,
## eviction, job start / collection), y = inserts, z = frees.
var last_frame_ms := Vector3.ZERO
## Last 4,096 non-idle main-thread slices (ms), for percentiles.
var slice_history := PackedFloat32Array()

static var _live := 0                # streamers in the tree (the shared materials go with the last one)

var _chunks := {}                    # Vector2i -> WorldChunk
var _jobs := {}                      # Vector2i -> job Dictionary
var _gpu_gate := Mutex.new()
var _frame_serial := 0
var _preloaded := {}                 # scene path -> PackedScene, only during load_around_blocking()
var _split_known := {}               # chunk stem -> bool (per-LOD visual files exist)
var _want := {}                      # Vector2i -> level
var _lru: Array[Vector2i] = []
var _garbage: Array[Node] = []
var _focus := Vector3.ZERO
var _focus_vel := Vector3.ZERO
var _has_focus := false
var _blocking := false
var _polylines := {}                 # Vector2i -> Array (minimap cache)
var _polyline_order: Array[Vector2i] = []
var _fallback_y := 0.0
var _want_dirty := true
var _ops_total := 0
var _ops_done := 0
var _last_ahead := Vector2i(-1000, -1000)


func _ready() -> void:
	if data == null:
		data = WorldData.new()
		data.open()
	WorldSurface.bind(data)
	WorldMaterials.preload_all(data.material_dir)
	_read_ladder(-1)
	if terrain == null:
		terrain = WorldTerrain.create(_backend_choice())
		if not terrain.setup(data):
			terrain = WorldTerrainBuiltin.new()
			terrain.setup(data)
		terrain.name = "Terrain"
		add_child(terrain)


func _backend_choice() -> String:
	var kind := terrain_backend
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--terrain="):
			kind = arg.trim_prefix("--terrain=")
	# "auto" = the built-in terrain: see docs/WORLD_STREAMING.md section 5 for the measurements.
	return kind


func _enter_tree() -> void:
	_live += 1
	if data != null:
		WorldMaterials.preload_all(data.material_dir)      # again after a release (re-entered the tree)


func _exit_tree() -> void:
	# Nodes a worker built that were never added to a chunk (the job was still
	# running, or its ops were still queued) have no parent: free them here, or
	# they are leaked when the scene is replaced in the middle of a load.
	for coord: Vector2i in _jobs:
		WorkerThreadPool.wait_for_task_completion(int(_jobs[coord]["task"]))
		_discard_result(_jobs[coord]["result"])
	_jobs.clear()
	for c: WorldChunk in _chunks.values():
		if not c.ops.is_empty():
			_discard_result({"ops": c.ops})
			c.ops = []
	_preloaded.clear()
	_polylines.clear()
	_polyline_order.clear()
	# Map unload: the shared material set (310 MiB of textures in video memory) and the surface
	# rasters (WorldSurface keeps the WorldData and up to 64 MiB of rasters) go with the last streamer.
	_live -= 1
	if _live <= 0:
		_live = 0
		WorldMaterials.release()
	if WorldSurface.data == data:
		WorldSurface.bind(null)


# ------------------------------------------------------------------ public ---

func set_focus(pos: Vector3, velocity := Vector3.ZERO) -> void:
	_focus = pos
	_focus_vel = velocity
	_has_focus = true


func get_chunk(coord: Vector2i) -> WorldChunk:
	return _chunks.get(coord)


func loaded_chunks() -> Array:
	return _chunks.keys()


## Level a chunk is currently loaded at (NONE / FAR / FULL).
func level_of(coord: Vector2i) -> int:
	var c: WorldChunk = _chunks.get(coord)
	return c.content if c != null else NONE


func wanted_level(coord: Vector2i) -> int:
	return _want.get(coord, NONE)


## True when the chunk under `pos` has all of its collision in the tree.
func is_ground_ready(pos: Vector3) -> bool:
	var c: WorldChunk = _chunks.get(WorldData.chunk_of(pos.x, pos.z))
	return c != null and c.content == FULL


## Terrain height at a global x / z from the loaded full-detail chunks
## (bilinear over the 1.95 m grid, pads included), or NAN.
func height_at(x: float, z: float) -> float:
	var coord := WorldData.chunk_of(x, z)
	var c: WorldChunk = _chunks.get(coord)
	if c == null or c.heights.is_empty():
		return NAN
	return WorldData.sample(c.heights, x - c.position.x, z - c.position.z)


func pending_work() -> int:
	var n := _jobs.size()
	for coord: Vector2i in _chunks:
		n += (_chunks[coord] as WorldChunk).ops.size()
	return n


## Loads the FULL ring around `pos` before returning (spawn, teleport). Emits
## load_progress; `on_progress(done, total)` is called too (draw a loading
## screen from it, e.g. with RenderingServer.force_draw()).
func load_around_blocking(pos: Vector3, on_progress := Callable()) -> float:
	var t0 := Time.get_ticks_msec()
	set_focus(pos)
	anchor = Vector2i(-1000, -1000)
	_fallback_y = _guess_ground(pos)
	_blocking = true
	_ops_total = 0
	_ops_done = 0
	_update_want()
	var needed: Array[Vector2i] = []
	var centre := _clamp_coord(WorldData.chunk_of(pos.x, pos.z))
	for dz in range(-detail_radius, detail_radius + 1):
		for dx in range(-detail_radius, detail_radius + 1):
			var c := centre + Vector2i(dx, dz)
			if WorldData.in_grid(c.x, c.y):
				needed.append(c)
	# A ResourceLoader.load() on a worker thread only finishes when the main
	# loop runs (it defers work to the main thread's message queue), and this
	# loop does not return to it. So the scenes of the block are loaded here
	# with the engine's own threaded loader (load_threaded_get on the main
	# thread waits for it properly) and handed to the jobs.
	if build_visuals:
		var paths := PackedStringArray()
		for c in needed:
			if level_of(c) == FULL:
				continue
			var stem := WorldData.stem(c.x, c.y)
			var rels: Array[String] = ["chunks/roads/%s_roads.glb" % stem]
			if _has_lod_split(stem):
				rels.append("chunks/visual_lod/%s_lod0.glb" % stem)
				rels.append("chunks/visual_lod/%s_lod1.glb" % stem)
				if level_of(c) < FAR:
					rels.append("chunks/visual_lod/%s_lod2.glb" % stem)
			else:
				rels.append("chunks/visual/%s.glb" % stem)
			for rel: String in rels:
				var path := data.path_of(rel)
				if ResourceLoader.exists(path, "PackedScene") and ResourceLoader.load_threaded_request(path, "PackedScene", true) == OK:
					paths.append(path)
		for i in paths.size():
			_preloaded[paths[i]] = ResourceLoader.load_threaded_get(paths[i])
			if on_progress.is_valid():
				on_progress.call(i + 1, paths.size() * 3)
	var warn_ms := 20000
	while true:
		_evict()
		_start_jobs(needed.size())
		_collect_jobs()
		_run_ops(1.0e9)
		var ready := 0
		for c in needed:
			if level_of(c) == FULL:
				ready += 1
		load_progress.emit(_ops_done, maxi(_ops_total, 1))
		if on_progress.is_valid():
			on_progress.call(_ops_done, maxi(_ops_total, 1))
		if ready == needed.size():
			break
		if _jobs.is_empty() and pending_work() == 0:
			break                         # nothing left to wait for (missing data handled by fallbacks)
		# Worker threads queue their mesh / texture uploads on the RenderingServer: keep it draining.
		RenderingServer.force_sync()
		OS.delay_msec(1)
		if Time.get_ticks_msec() - t0 > warn_ms:
			warn_ms += 20000
			var where := PackedStringArray()
			for job: Dictionary in _jobs.values():
				where.append("%s: %s" % [job["coord"], job.get("stage", "?")])
			push_warning("ChunkStreamer.load_around_blocking: %d s, still waiting for %s" % [(Time.get_ticks_msec() - t0) / 1000, ", ".join(where)])
	_blocking = false
	_preloaded.clear()
	stats["last_blocking_ms"] = Time.get_ticks_msec() - t0
	return float(Time.get_ticks_msec() - t0)


## Drops the LRU chunks and frees everything that is waiting to be freed,
## now (after a teleport, before a memory measurement). Not budgeted.
func trim() -> void:
	var keep := lru_size
	lru_size = 0
	_evict()
	lru_size = keep
	_free_garbage(1.0e12)


## Minimap hook: road and path centre lines of a chunk from its JSON,
## [{class, width, kind ("road" / "path"), points: PackedVector3Array (global)}].
## Parsed on first use (2-3 ms for a dense chunk) and cached.
func road_polylines(coord: Vector2i) -> Array:
	if _polylines.has(coord):
		return _polylines[coord]
	var out: Array = []
	var path := data.path_of("chunks/%s.json" % WorldData.stem(coord.x, coord.y))
	if WorldData.in_grid(coord.x, coord.y) and FileAccess.file_exists(path):
		var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if typeof(doc) == TYPE_DICTIONARY:
			for key: String in ["roads", "paths"]:
				for r: Dictionary in doc.get(key, []):
					var pts := PackedVector3Array()
					for p: Array in r.get("points", []):
						pts.append(Vector3(p[0], p[1], p[2]))
					out.append({"class": r.get("class", ""), "width": float(r.get("width_m", 3.0)),
						"kind": "road" if key == "roads" else "path", "name": r.get("name"), "points": pts})
	_polylines[coord] = out
	_polyline_order.append(coord)
	while _polyline_order.size() > 64:
		_polylines.erase(_polyline_order.pop_front())
	return out


## Quality hook: 0 = mini PC, 1 = balanced, 2 = high (see OranParkMap.apply_quality).
func apply_quality(skyline: int, building_lod0_end: float, terrain_detail: float) -> void:
	skyline_radius = skyline
	lod0_end = building_lod0_end
	if terrain != null:
		terrain.set_detail_scale(terrain_detail)
	_want_dirty = true
	_read_ladder(-1)
	_restyle_loaded()


# Building shadows and the texture limit of the Quality ladder (settings/quality.gd).
func _read_ladder(preset: int) -> void:
	var quality := get_node_or_null(^"/root/Quality")
	if quality == null or not quality.has_method(&"settings"):
		return
	var row: Dictionary = quality.call(&"settings", preset)
	building_shadows = bool(row.get("building_shadows", building_shadows))
	if DisplayServer.get_name() != "headless":
		WorldMaterials.set_texture_limit(int(row.get("texture_limit", 0)))


# LOD distances and shadow casting of the building meshes that are already in
# the tree (new chunks read the exports in their job). Main thread.
func _restyle_loaded() -> void:
	for coord: Vector2i in _chunks:
		var c: WorldChunk = _chunks[coord]
		if c.detail_root == null or not is_instance_valid(c.detail_root):
			continue
		for holder: Node in c.detail_root.get_children():
			var nm := String(holder.name)
			if not nm.begins_with("buildings"):
				continue
			var whole_lod1 := nm == "buildings_lod1"
			for node: Node in holder.find_children("*", "MeshInstance3D", true, false):
				var mi := node as MeshInstance3D
				if not whole_lod1 and (nm == "buildings" and not String(mi.name).begins_with("lod1")):
					mi.visibility_range_end = lod0_end
					mi.cast_shadow = (GeometryInstance3D.SHADOW_CASTING_SETTING_ON if building_shadows
							else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
				else:
					mi.visibility_range_begin = lod0_end


## p50 / p95 / p99 / max of the main-thread slices and the counters.
func stats_report() -> Dictionary:
	var out := stats.duplicate()
	var h := slice_history.duplicate()
	h.sort()
	if h.size() > 0:
		out["slice_p50_ms"] = h[h.size() / 2]
		out["slice_p95_ms"] = h[mini(h.size() - 1, int(h.size() * 0.95))]
		out["slice_p99_ms"] = h[mini(h.size() - 1, int(h.size() * 0.99))]
	out["slices"] = h.size()
	var full := 0
	var far := 0
	var bodies := 0
	for coord: Vector2i in _chunks:
		var c: WorldChunk = _chunks[coord]
		if c.content == FULL:
			full += 1
		elif c.content == FAR:
			far += 1
		bodies += c.body_count()
	out["chunks_full"] = full
	out["chunks_far"] = far
	out["bodies"] = bodies
	out["lru"] = _lru.size()
	out["terrain"] = terrain.backend_name() if terrain != null else ""
	return out


# -------------------------------------------------------------- main loop ---

func _process(_delta: float) -> void:
	_frame_serial += 1
	if target != null and is_instance_valid(target):
		_focus = target.global_position
		var v: Variant = target.get(&"linear_velocity")
		_focus_vel = v if typeof(v) == TYPE_VECTOR3 else Vector3.ZERO
		_has_focus = true
	if not _has_focus or data == null or not data.available:
		return
	_fallback_y = _focus.y - 1.0
	var t0 := Time.get_ticks_usec()
	_update_want()
	_evict(changes_per_frame)
	_start_jobs(max_parallel_jobs, job_starts_per_frame)
	_collect_jobs()
	var t1 := Time.get_ticks_usec()
	var ran := _run_ops(budget_ms * 1000.0)
	var t2 := Time.get_ticks_usec()
	ran += _free_garbage(free_budget_ms * 1000.0)
	var t3 := Time.get_ticks_usec()
	last_frame_ms = Vector3((t1 - t0) / 1000.0, (t2 - t1) / 1000.0, (t3 - t2) / 1000.0)
	stats["max_manage_ms"] = maxf(stats.get("max_manage_ms", 0.0), (t1 - t0) / 1000.0)
	stats["max_free_ms"] = maxf(stats.get("max_free_ms", 0.0), (t3 - t2) / 1000.0)
	if ran > 0:
		var ms := (t3 - t0) / 1000.0
		stats["max_slice_ms"] = maxf(stats["max_slice_ms"], ms)
		if slice_history.size() >= 4096:
			slice_history = slice_history.slice(2048)
		slice_history.append(ms)


func _clamp_coord(c: Vector2i) -> Vector2i:
	return Vector2i(clampi(c.x, 0, WorldData.GRID - 1), clampi(c.y, 0, WorldData.GRID - 1))


func _update_want() -> void:
	var here := _clamp_coord(WorldData.chunk_of(_focus.x, _focus.z))
	var moved := false
	if anchor.x < 0:
		anchor = here
		moved = true
	elif here != anchor:
		# Leave the anchor only when clearly past its border.
		var o := WorldData.chunk_origin(anchor.x, anchor.y)
		var dx := maxf(maxf(o.x - _focus.x, _focus.x - (o.x + WorldData.CHUNK)), 0.0)
		var dz := maxf(maxf(o.z - _focus.z, _focus.z - (o.z + WorldData.CHUNK)), 0.0)
		if maxf(dx, dz) > hysteresis_m:
			anchor = here
			moved = true
			stats["anchor_changes"] += 1
	var ahead := anchor
	if lookahead_s > 0.0:
		var p := _focus + _focus_vel * lookahead_s
		ahead = _clamp_coord(WorldData.chunk_of(p.x, p.z))
		# Ignore a prediction that is not clearly inside the next chunk (no flip-flop on the border).
		var ao := WorldData.chunk_origin(ahead.x, ahead.y)
		var inside := minf(minf(p.x - ao.x, ao.x + WorldData.CHUNK - p.x), minf(p.z - ao.z, ao.z + WorldData.CHUNK - p.z))
		if ahead != anchor and inside < 15.0 and ahead != _last_ahead:
			ahead = anchor
	if not moved and not _want_dirty and ahead == _last_ahead:
		return
	_last_ahead = ahead
	_want_dirty = false
	_want.clear()
	var sky := skyline_radius if skyline_radius > detail_radius else 0
	for dz in range(-sky, sky + 1):
		for dx in range(-sky, sky + 1):
			var c := anchor + Vector2i(dx, dz)
			if WorldData.in_grid(c.x, c.y):
				_want[c] = FAR
	for centre: Vector2i in [anchor, ahead]:
		for dz in range(-detail_radius, detail_radius + 1):
			for dx in range(-detail_radius, detail_radius + 1):
				var c := centre + Vector2i(dx, dz)
				if WorldData.in_grid(c.x, c.y):
					_want[c] = FULL


func _dist2(coord: Vector2i) -> float:
	var o := WorldData.chunk_origin(coord.x, coord.y)
	var dx := o.x + 500.0 - _focus.x
	var dz := o.z + 500.0 - _focus.z
	return dx * dx + dz * dz


# ------------------------------------------------------------------- jobs ---

func _start_jobs(limit: int, max_new := 1 << 30) -> void:
	if _jobs.size() >= limit:
		return
	var todo: Array = []
	for coord: Vector2i in _want:
		if _jobs.has(coord):
			continue
		var c: WorldChunk = _chunks.get(coord)
		var have := c.content if c != null else NONE
		if c != null and not c.ops.is_empty():
			continue                      # still inserting the previous job
		var want: int = _want[coord]
		if have < want:
			# FULL before FAR, then nearest first.
			todo.append([_dist2(coord) + (0.0 if want == FULL else 1.0e9), coord])
	if todo.is_empty():
		return
	todo.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
	for item: Array in todo:
		if _jobs.size() >= limit or max_new <= 0:
			break
		max_new -= 1
		_start_job(item[1], _want[item[1]])


func _start_job(coord: Vector2i, level: int) -> void:
	var c: WorldChunk = _chunks.get(coord)
	if c == null:
		c = WorldChunk.new()
		c.coord = coord
		c.name = WorldData.stem(coord.x, coord.y)
		c.position = WorldData.chunk_origin(coord.x, coord.y)
		_chunks[coord] = c
		add_child(c)
	c.loading = level
	var job := {
		"coord": coord, "level": level, "have": c.content, "existing_prep": c.terrain_prep,
		"fallback_y": _fallback_y, "focus": _focus, "result": {},
		"split": _has_lod_split(String(c.name)),
	}
	job["task"] = WorkerThreadPool.add_task(_job_thread.bind(job), false, "chunk %s" % c.name)
	_jobs[coord] = job
	stats["jobs_started"] += 1


func _collect_jobs() -> void:
	for coord: Vector2i in _jobs.keys():
		var job: Dictionary = _jobs[coord]
		if not WorkerThreadPool.is_task_completed(int(job["task"])):
			continue
		WorkerThreadPool.wait_for_task_completion(int(job["task"]))
		_jobs.erase(coord)
		stats["jobs_done"] += 1
		var res: Dictionary = job["result"]
		stats["job_ms_total"] += float(res.get("job_ms", 0.0))
		stats["job_ms_max"] = maxf(stats["job_ms_max"], float(res.get("job_ms", 0.0)))
		var c: WorldChunk = _chunks.get(coord)
		if c == null:
			_discard_result(res)
			continue
		c.ops = res.get("ops", [])
		c.flat_fallback = bool(res.get("flat", false))
		if res.has("heights"):
			c.heights = res["heights"]
		c.stats.merge(res.get("stats", {}), true)
		_ops_total += c.ops.size()


func _discard_result(res: Dictionary) -> void:
	for op: Array in res.get("ops", []):
		if (op[0] == OP_NODE_FAR or op[0] == OP_NODE_DETAIL) and op[1] is Node and is_instance_valid(op[1]) \
				and (op[1] as Node).get_parent() == null:
			(op[1] as Node).free()
		elif (op[0] == OP_TERRAIN_FAR or op[0] == OP_TERRAIN_DETAIL) and op[1] is Dictionary:
			# The terrain backend's prepared nodes ("far_node", "detail_node").
			for v: Variant in (op[1] as Dictionary).values():
				if v is Node and is_instance_valid(v) and (v as Node).get_parent() == null:
					(v as Node).free()


## WORKER THREAD. Reads the chunk's files and turns them into main-thread ops.
func _job_thread(job: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var coord: Vector2i = job["coord"]
	var cx := coord.x
	var cz := coord.y
	var level: int = job["level"]
	var have: int = job["have"]
	var res: Dictionary = job["result"]
	var ops: Array = []
	var st := {}
	var name_stem := WorldData.stem(cx, cz)
	var detail := level == FULL
	var need_far := have < FAR

	_stage(job, st, "heights")
	var heights := data.load_heights(cx, cz)
	var flat := heights.is_empty()
	if flat:
		heights.resize(WorldData.NODES * WorldData.NODES)
		heights.fill(float(job["fallback_y"]))
	var surf := data.load_surface(cx, cz)
	var pads := data.pads_in_chunk(cx, cz)
	var clear_rects: Array[Rect2] = []
	var o := WorldData.chunk_origin(cx, cz)
	var height_range := data.tile_range(cx, cz) if not flat else Vector2(float(job["fallback_y"]), float(job["fallback_y"]))
	for pad in pads:
		var r := pad.clear_rect()
		clear_rects.append(Rect2(r.position - Vector2(o.x, o.z), r.size))
		height_range.x = minf(height_range.x, pad.y - pad.sink)
		height_range.y = maxf(height_range.y, pad.y)
	res["flat"] = flat

	# --- terrain rendering -------------------------------------------------
	var prep := {}
	if build_visuals:
		_stage(job, st, "terrain prepare")
		var g0 := _gpu_begin()
		prep = terrain.prepare(cx, cz, heights, surf, height_range, detail, job["existing_prep"])
		_gpu_end(g0)
		if need_far:
			ops.append([OP_TERRAIN_FAR, prep, terrain.insert_cost_ms()])
		if detail:
			ops.append([OP_TERRAIN_DETAIL, prep, terrain.insert_cost_ms()])

	# --- buildings ----------------------------------------------------------
	if build_visuals and (need_far or detail) and job["split"]:
		_buildings_split(job, st, ops, name_stem, need_far, detail, clear_rects)
	elif build_visuals and (need_far or detail):
		_stage(job, st, "load buildings scene")
		var g1 := _gpu_begin()
		var root := _load_scene("chunks/visual/%s.glb" % name_stem)
		_gpu_end(g1)
		if root != null:
			_stage(job, st, "buildings materials")
			var lod2: Node = null
			var tris0 := 0
			var tris1 := 0
			for node in root.find_children("*", "MeshInstance3D", true, false):
				var mi := node as MeshInstance3D
				var nm := String(mi.name)
				if nm.begins_with("lod2"):
					lod2 = mi
					continue
				if not detail:
					continue
				_share_materials(mi, clear_rects)
				if nm.begins_with("lod0"):
					mi.visibility_range_end = lod0_end
					mi.visibility_range_end_margin = lod_margin
					if not building_shadows:
						mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					tris0 += _tri_count(mi.mesh)
				else:
					mi.visibility_range_begin = lod0_end
					mi.visibility_range_begin_margin = lod_margin
					mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					tris1 += _tri_count(mi.mesh)
			if lod2 != null:
				lod2.owner = null
				lod2.get_parent().remove_child(lod2)
				if need_far:
					var mi2 := lod2 as MeshInstance3D
					_share_materials(mi2, clear_rects)
					mi2.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					mi2.name = "buildings_lod2"
					st["tris_lod2"] = _tri_count(mi2.mesh)
					ops.append([OP_NODE_FAR, mi2, 0.2])
				else:
					lod2.free()
			if detail:
				root.name = "buildings"
				st["tris_lod0"] = tris0
				st["tris_lod1"] = tris1
				ops.append([OP_NODE_DETAIL, root, 0.6])
			else:
				root.free()

	# --- roads --------------------------------------------------------------
	var coll: Array = []
	if detail:
		var road_file := "chunks/roads/%s_roads.glb" % name_stem
		# The road meshes span the chunk, so their bounding box always reaches the
		# pads: look at the file's vertices (read for the collision anyway) to see
		# whether a pad really cuts into the roads before paying for the read-back.
		var road_prims: Array = []
		var road_prims_read := false
		var road_rects := clear_rects
		if not clear_rects.is_empty() and (build_visuals or build_collision):
			_stage(job, st, "collision geometry")
			road_prims = GlbGeometry.read(data.path_of(road_file))
			road_prims_read = true
			if not _prims_in_rects(road_prims, clear_rects):
				road_rects = [] as Array[Rect2]
		if build_visuals:
			_stage(job, st, "load roads scene")
			var g2 := _gpu_begin()
			var roads := _load_scene(road_file)
			_gpu_end(g2)
			if roads != null:
				var road_tris := 0
				for node in roads.find_children("*", "MeshInstance3D", true, false):
					var mi := node as MeshInstance3D
					_share_materials(mi, road_rects)
					mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					road_tris += _tri_count(mi.mesh)
				st["tris_roads"] = road_tris
				roads.name = "roads"
				ops.append([OP_NODE_DETAIL, roads, 0.3])
		if build_collision:
			_stage(job, st, "collision geometry")
			# Collision comes from the .glb bytes, never from the GPU meshes (GlbGeometry).
			if not road_prims_read:
				road_prims = GlbGeometry.read(data.path_of(road_file))
			for prim: Dictionary in road_prims:
				var sid: int = prim["surface"]
				if sid < 0:
					sid = WorldMaterials.surface_of(prim["material"])
				if sid >= 0:
					_split_faces(prim["verts"], prim["indices"], sid, &"road", clear_rects, coll)
			# --- building collision ------------------------------------------
			for prim: Dictionary in GlbGeometry.read(data.path_of("chunks/collision/%s_col.glb" % name_stem)):
				_split_faces(prim["verts"], prim["indices"], BUILDING_SURFACE, &"building", clear_rects, coll)
			# --- terrain collision -------------------------------------------
			_stage(job, st, "terrain cells")
			var cells := TerrainCells.build(heights, surf)
			var f: Vector3 = job["focus"]
			var fl := Vector2(f.x - o.x, f.z - o.z)
			for cell: Dictionary in cells:
				ops.append([OP_CELL, cell, 0.28, Vector2(cell["x"], cell["z"]).distance_squared_to(fl)])
			st["cells"] = cells.size()
			for piece: Array in coll:
				var faces: PackedVector3Array = piece[0]
				ops.append([OP_TRIMESH, piece, 0.1 + faces.size() / 3.0 * 0.0007, Vector2(faces[0].x, faces[0].z).distance_squared_to(fl)])
			st["pieces"] = coll.size()
		res["heights"] = heights
	# Visuals first (cheap), then collision nearest to the target first.
	ops.sort_custom(func(a: Array, b: Array) -> bool:
		var ka: float = a[3] if a.size() > 3 else -1.0
		var kb: float = b[3] if b.size() > 3 else -1.0
		return ka < kb)
	_stage(job, st, "done")
	ops.append([OP_FINISH, level, 0.05])
	st["job_ms"] = (Time.get_ticks_usec() - t0) / 1000.0
	res["job_ms"] = st["job_ms"]
	res["stats"] = st
	res["ops"] = ops


## WORKER THREAD. Buildings from the per-LOD files (chunks/visual_lod, written
## by tools/split_oran_park_lods.py): a FAR chunk loads the lod2 silhouette
## alone (the combined file made the renderer create and upload every LOD0 /
## LOD1 mesh of the chunk just to throw them away), and a FULL chunk gets
## LOD0 and LOD1 as two scenes = two gated upload steps instead of one.
func _buildings_split(job: Dictionary, st: Dictionary, ops: Array, name_stem: String, need_far: bool, detail: bool,
		clear_rects: Array[Rect2]) -> void:
	var base := "chunks/visual_lod/%s_" % name_stem
	if need_far:
		_stage(job, st, "load buildings scene")
		var g := _gpu_begin()
		var far_root := _load_scene(base + "lod2.glb")
		_gpu_end(g)
		if far_root != null:
			_stage(job, st, "buildings materials")
			for node in far_root.find_children("*", "MeshInstance3D", true, false):
				var mi2 := node as MeshInstance3D
				mi2.owner = null
				mi2.get_parent().remove_child(mi2)
				_share_materials(mi2, clear_rects)
				mi2.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				mi2.name = "buildings_lod2"
				st["tris_lod2"] = _tri_count(mi2.mesh)
				ops.append([OP_NODE_FAR, mi2, 0.2])
				break
			far_root.free()
	if not detail:
		return
	for lod: int in 2:
		_stage(job, st, "load buildings scene")
		var g := _gpu_begin()
		var root := _load_scene("%slod%d.glb" % [base, lod])
		_gpu_end(g)
		if root == null:
			continue
		_stage(job, st, "buildings materials")
		var tris := 0
		for node in root.find_children("*", "MeshInstance3D", true, false):
			var mi := node as MeshInstance3D
			_share_materials(mi, clear_rects)
			if lod == 0:
				mi.visibility_range_end = lod0_end
				mi.visibility_range_end_margin = lod_margin
				if not building_shadows:
					mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			else:
				mi.visibility_range_begin = lod0_end
				mi.visibility_range_begin_margin = lod_margin
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			tris += _tri_count(mi.mesh)
		st["tris_lod%d" % lod] = tris
		root.name = "buildings" if lod == 0 else "buildings_lod1"
		ops.append([OP_NODE_DETAIL, root, 0.45 if lod == 0 else 0.25])


## Main thread. True when the chunk has per-LOD visual files and they may be used.
func _has_lod_split(stem: String) -> bool:
	if not use_lod_split:
		return false
	var known: Variant = _split_known.get(stem)
	if known == null:
		known = false
		for lod: int in 3:
			var path := data.path_of("chunks/visual_lod/%s_lod%d.glb" % [stem, lod])
			if ResourceLoader.exists(path, "PackedScene") or FileAccess.file_exists(path):
				known = true
				break
		_split_known[stem] = known
	return known


## WORKER THREAD. The steps that create GPU resources (meshes, textures) take
## turns, and each one waits until the main thread has drawn a frame before the
## next may start: the RenderingServer executes everything the workers queued
## in the frame that follows, and three chunks' worth of vertex buffers in one
## frame is a 15 - 20 ms hitch on the 680M. Not during a blocking load.
func _gpu_begin() -> bool:
	if _blocking or not gate_uploads:
		return false
	_gpu_gate.lock()
	return true


func _gpu_end(locked: bool) -> void:
	if not locked:
		return
	var serial := _frame_serial
	var guard := 0
	while _frame_serial < serial + 2 and not _blocking and guard < 400:
		OS.delay_usec(1000)
		guard += 1
	_gpu_gate.unlock()


## Worker: names the step a job is in (reported when a blocking load takes
## long) and books the time of the step before it in the job's statistics.
static func _stage(job: Dictionary, st: Dictionary, stage: String) -> void:
	var now := Time.get_ticks_usec()
	if job.has("stage"):
		var key := "ms " + String(job["stage"])
		st[key] = float(st.get(key, 0.0)) + (now - int(job["stage_t"])) / 1000.0
	job["stage"] = stage
	job["stage_t"] = now


## Imported scene when Godot imported the .glb, otherwise parsed at runtime
## with GLTFDocument (map data in a .gdignore'd or external directory).
func _load_scene(rel: String) -> Node:
	var path := data.path_of(rel)
	if _preloaded.has(path):
		var ready := _preloaded[path] as PackedScene
		return ready.instantiate() if ready != null else null
	if ResourceLoader.exists(path, "PackedScene"):
		var packed := ResourceLoader.load(path, "PackedScene") as PackedScene
		return packed.instantiate() if packed != null else null
	if not FileAccess.file_exists(path):
		return null
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	if doc.append_from_buffer(FileAccess.get_file_as_bytes(path), path.get_base_dir(), state) != OK:
		return null
	return doc.generate_scene(state)


static func _tri_count(mesh: Mesh) -> int:
	var n := 0
	for s in mesh.get_surface_count():
		n += (mesh as ArrayMesh).surface_get_array_index_len(s) / 3
	return n


## Replaces every surface material by the shared one of the same name, and
## removes triangles inside venue pads (rare: only chunks a pad touches).
func _share_materials(mi: MeshInstance3D, clear_rects: Array[Rect2]) -> void:
	var mesh := mi.mesh
	if mesh == null:
		return
	# _strip_mesh() reads the vertex data back from the rendering server: 1 - 4 ms
	# per surface, and it was 1.1 - 1.4 s of the 1.6 - 2.0 s of worker time of the
	# 25 spawn chunks (every surface of every chunk a pad touches) to remove, most
	# of the time, nothing. The mesh's cached bounding box says whether a pad can
	# reach it at all.
	if not clear_rects.is_empty() and _aabb_in_rects(mesh.get_aabb(), clear_rects):
		mesh = _strip_mesh(mesh, clear_rects)
		mi.mesh = mesh
	for s in mesh.get_surface_count():
		var src := mesh.surface_get_material(s)
		if src == null:
			continue
		var slot := src.resource_name
		var shared := WorldMaterials.get_slot(slot)
		if shared != null and shared != src:
			mesh.surface_set_material(s, shared)


# Could a triangle of a mesh with this bounding box start inside a pad? (The
# box is cached on the mesh: no vertex data is read.)
static func _aabb_in_rects(box: AABB, rects: Array[Rect2]) -> bool:
	var flat := Rect2(box.position.x, box.position.z, box.size.x, box.size.z)
	for r in rects:
		if r.intersects(flat, true):
			return true
	return false


# Does any vertex of these GlbGeometry primitives lie inside a pad? (CPU data
# from the file: decides whether the chunk-wide road meshes need stripping.)
static func _prims_in_rects(prims: Array, rects: Array[Rect2]) -> bool:
	for prim: Dictionary in prims:
		var verts: PackedVector3Array = prim["verts"]
		for v: Vector3 in verts:
			for r in rects:
				if v.x >= r.position.x and v.z >= r.position.y and v.x <= r.end.x and v.z <= r.end.y:
					return true
	return false


static func _in_rects(x: float, z: float, rects: Array[Rect2]) -> bool:
	for r in rects:
		if x >= r.position.x and z >= r.position.y and x <= r.end.x and z <= r.end.y:
			return true
	return false


static func _strip_mesh(mesh: Mesh, rects: Array[Rect2]) -> Mesh:
	var out := ArrayMesh.new()
	var removed := 0
	for s in mesh.get_surface_count():
		var arr := mesh.surface_get_arrays(s)
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var idx: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
		var keep := PackedInt32Array()
		for t in range(0, idx.size(), 3):
			var a := verts[idx[t]]
			if _in_rects(a.x, a.z, rects):
				removed += 1
				continue
			keep.append(idx[t])
			keep.append(idx[t + 1])
			keep.append(idx[t + 2])
		if keep.is_empty():
			continue
		arr[Mesh.ARRAY_INDEX] = keep
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		out.surface_set_material(out.get_surface_count() - 1, mesh.surface_get_material(s))
	return out if removed > 0 else mesh


## Cuts an indexed triangle list into spatially compact pieces of at most
## max_piece_tris triangles (8 x 8 grid of 125 m, then by count):
## appends [faces, surface, kind] to `out`.
func _split_faces(verts: PackedVector3Array, indices: PackedInt32Array, surface: int, kind: StringName,
		clear_rects: Array[Rect2], out: Array) -> void:
	if indices.is_empty():
		return
	var buckets: Array[PackedVector3Array] = []
	buckets.resize(64)
	var inv := 8.0 / WorldData.CHUNK
	var check := not clear_rects.is_empty()
	for t in range(0, indices.size(), 3):
		var a := verts[indices[t]]
		if check and _in_rects(a.x, a.z, clear_rects):
			continue
		var k := clampi(int(a.x * inv), 0, 7) + clampi(int(a.z * inv), 0, 7) * 8
		# glTF winds counter-clockwise, Godot clockwise: swap two corners.
		buckets[k].append(a)
		buckets[k].append(verts[indices[t + 2]])
		buckets[k].append(verts[indices[t + 1]])
	var max_verts := max_piece_tris * 3
	for b in buckets:
		var n := b.size()
		if n == 0:
			continue
		if n <= max_verts:
			out.append([b, surface, kind])
		else:
			for start in range(0, n, max_verts):
				out.append([b.slice(start, mini(start + max_verts, n)), surface, kind])


# -------------------------------------------------------------------- ops ---

func _run_ops(budget_us: float) -> int:
	var t0 := Time.get_ticks_usec()
	var ran := 0
	var order: Array = []
	for coord: Vector2i in _chunks:
		var c: WorldChunk = _chunks[coord]
		if not c.ops.is_empty():
			order.append([_dist2(coord) + (0.0 if c.loading == FULL else 1.0e9), c])
	if order.is_empty():
		return 0
	order.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
	for item: Array in order:
		var c: WorldChunk = item[1]
		while not c.ops.is_empty():
			var op: Array = c.ops[0]
			var used := float(Time.get_ticks_usec() - t0)
			if ran > 0 and used + float(op[2]) * 1000.0 > budget_us:
				return ran
			c.ops.remove_at(0)
			var t1 := Time.get_ticks_usec()
			_run_op(c, op)
			var ms := (Time.get_ticks_usec() - t1) / 1000.0
			if op_trace != null and (op[0] != OP_CELL and op[0] != OP_TRIMESH):
				op_trace.append([Engine.get_frames_drawn(), op[0], c.coord, ms])
			if ms > stats["max_op_ms"] and not _blocking:
				stats["max_op_ms"] = ms
				stats["max_op_kind"] = op[0]
			ran += 1
			_ops_done += 1
			stats["ops_run"] += 1
	return ran


func _run_op(c: WorldChunk, op: Array) -> void:
	match op[0]:
		OP_TERRAIN_FAR:
			terrain.insert_far(c, op[1])
		OP_TERRAIN_DETAIL:
			terrain.insert_detail(c, op[1])
		OP_NODE_FAR:
			c.far_root.add_child(op[1])
		OP_NODE_DETAIL:
			c.detail_root.add_child(op[1])
		OP_CELL:
			c.collision_root.add_child(TerrainCells.make_body(op[1], LAYER_WORLD))
			stats["cells"] += 1
		OP_TRIMESH:
			var piece: Array = op[1]
			var shape := ConcavePolygonShape3D.new()
			shape.set_faces(piece[0])
			var body := StaticBody3D.new()
			body.collision_layer = LAYER_WORLD
			body.collision_mask = 0
			body.set_meta(&"surface", int(piece[1]))
			body.set_meta(&"kind", piece[2])
			var cs := CollisionShape3D.new()
			cs.shape = shape
			body.add_child(cs)
			c.collision_root.add_child(body)
			stats["pieces"] += 1
		OP_FINISH:
			var level: int = op[1]
			if c.content < FAR:
				c.content = FAR
			if level == FULL:
				c.content = FULL
			c.loading = NONE
			_lru.erase(c.coord)
			c.show_level(FULL if (c.content == FULL and _want.get(c.coord, NONE) == FULL) else FAR)
			c.set_drawn(_want.has(c.coord))
			chunk_loaded.emit(c.coord, c.content)


# ----------------------------------------------------------------- unload ---

## Brings what is displayed in line with the wanted set: at most `max_changes`
## display changes per call (see changes_per_frame), the rest in later frames.
## Order: chunks the player is about to see in full (nearest first), skyline
## chunks to show again, chunks that fall back to their skyline level, chunks
## to remove, then the LRU overflow.
func _evict(max_changes := 1 << 30) -> void:
	var show_full: Array = []
	var redraw: Array[WorldChunk] = []
	var show_far: Array[WorldChunk] = []
	var remove: Array[WorldChunk] = []
	for coord: Vector2i in _chunks:
		var c: WorldChunk = _chunks[coord]
		if _jobs.has(coord) or not c.ops.is_empty() or c.content == NONE:
			continue
		var want: int = _want.get(coord, NONE)
		if c.content == FULL:
			if want == FULL:
				if c.shown != FULL or not c.drawn:
					show_full.append([_dist2(coord), c])
				continue
			# Left the full ring: keep it for a while (LRU), drawn as skyline or hidden.
			if not _lru.has(coord):
				_lru.append(coord)
			if c.drawn != (want != NONE) or c.shown != FAR:
				show_far.append(c)
		elif want == NONE:
			remove.append(c)
		elif not c.drawn:
			redraw.append(c)
	var left := max_changes
	if not show_full.is_empty():
		show_full.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
		for item: Array in show_full:
			if left <= 0:
				return
			left -= 1
			var c: WorldChunk = item[1]
			var t := Time.get_ticks_usec()
			_lru.erase(c.coord)
			c.set_drawn(true)
			c.show_level(FULL)
			_trace(EV_SHOW_FULL, c.coord, t)
	for c: WorldChunk in redraw:
		if left <= 0:
			return
		left -= 1
		var t := Time.get_ticks_usec()
		c.set_drawn(true)
		_trace(EV_REDRAW, c.coord, t)
	for c: WorldChunk in show_far:
		if left <= 0:
			return
		left -= 1
		var t := Time.get_ticks_usec()
		c.set_drawn(_want.get(c.coord, NONE) != NONE)
		if c.shown != FAR:
			c.show_level(FAR)
		_trace(EV_SHOW_FAR, c.coord, t)
	for c: WorldChunk in remove:
		if left <= 0:
			return
		left -= 1
		var t := Time.get_ticks_usec()
		_remove_chunk(c)
		_trace(EV_REMOVE, c.coord, t)
	while _lru.size() > lru_size:
		if left <= 0:
			return
		var old: Vector2i = _lru.pop_front()
		var c: WorldChunk = _chunks.get(old)
		if c == null:
			continue
		left -= 1
		var t := Time.get_ticks_usec()
		if _want.get(old, NONE) == NONE:
			_remove_chunk(c)
		else:
			_strip_detail(c)
		_trace(EV_STRIP, old, t)


func _trace(kind: int, coord: Vector2i, t0_usec: int) -> void:
	if op_trace != null:
		op_trace.append([Engine.get_frames_drawn(), kind, coord, (Time.get_ticks_usec() - t0_usec) / 1000.0])


## FULL -> FAR: drop the detail meshes and every collider (freed over frames).
func _strip_detail(c: WorldChunk) -> void:
	terrain.remove_detail(c)
	for root: Node3D in [c.detail_root, c.collision_root]:
		var fresh := Node3D.new()
		c.add_child(fresh)
		root.name = "Old" + root.name
		fresh.name = "Detail" if root == c.detail_root else "Collision"
		if root == c.detail_root:
			root.visible = false
		_garbage.append(root)
		if root == c.detail_root:
			fresh.visible = false
			c.detail_root = fresh
		else:
			c.collision_root = fresh
	c.heights = PackedFloat32Array()
	c.content = FAR
	c.show_level(FAR)


func _remove_chunk(c: WorldChunk) -> void:
	terrain.remove_chunk(c)
	_lru.erase(c.coord)
	_chunks.erase(c.coord)
	c.set_drawn(false)
	c.name = "Dead_" + c.name
	_garbage.append(c)
	stats["chunks_unloaded"] += 1
	chunk_unloaded.emit(c.coord)


## Frees unloaded chunk parts a few nodes at a time. The parts stay in the
## tree (hidden) until then: taking 300 static bodies out of the physics space
## in one call would be a multi-millisecond hitch.
func _free_garbage(budget_us: float) -> int:
	if _garbage.is_empty():
		return 0
	var t0 := Time.get_ticks_usec()
	var n := 0
	while not _garbage.is_empty() and (n == 0 or float(Time.get_ticks_usec() - t0) < budget_us):
		var node: Node = _garbage[_garbage.size() - 1]
		# One leaf at a time, deepest last child first: freeing a whole chunk or a
		# building subtree in one call costs several milliseconds with a real renderer.
		var victim := node
		while victim.get_child_count() > 0:
			victim = victim.get_child(victim.get_child_count() - 1)
		if victim == node:
			_garbage.pop_back()
		var f0 := Time.get_ticks_usec()
		var what := "%s %s" % [victim.get_class(), victim.name]
		victim.free()
		var fms := (Time.get_ticks_usec() - f0) / 1000.0
		if fms > float(stats.get("max_free_one_ms", 0.0)):
			stats["max_free_one_ms"] = fms
			stats["max_free_what"] = what
		n += 1
	return n


func _guess_ground(pos: Vector3) -> float:
	var h := data.natural_height(pos.x, pos.z) if data != null and data.available else NAN
	return h if not is_nan(h) else pos.y

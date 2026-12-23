class_name ChunkDressingLoader
extends Node3D
## Streams the world dressing of the Oran Park chunks: trees, street lights,
## signs and fences placed by tools/extract_oran_park_dressing.py.
##
##   ChunkDressingLoader.install(world, streamer, map_dir)     # follows chunk_loaded / chunk_unloaded
##   ChunkDressingLoader.set_quality("high")                   # low | medium | high | ultra
##   ChunkDressingLoader.set_density(0.4)                      # 0 .. 1, thins deterministically
##
## Per FULL chunk a worker thread reads chunks/dressing/chunk_XX_YY_dressing.bin
## (10 bytes per instance, format in scripts/assets/oranpark_dressing.py) and
## packs MultiMesh buffers; the main thread adds the MultiMeshInstance3D nodes
## within `budget_ms` per frame and frees them when the chunk unloads. A chunk
## without a file gets nothing: a fresh clone runs without the sidecar.
##
## Level of detail. A chunk is cut into cells; one MultiMesh per kind per cell,
## every mesh and material shared by all chunks (ChunkDressingMeshes):
##   trees, mesh     125 m cells, node drawn to mesh_distance + cell radius;
##                   the shader draws an instance only inside mesh_distance
##   trees, impostor 250 m cells, all species in ONE MultiMesh of camera-facing cards;
##                   the shader draws an instance from mesh_distance to
##                   far_distance, so mesh and card swap per tree, exactly
##   lights, signs, fences   125 m cells with a visibility range each
## Nothing runs per frame once the pending chunks are in; no physics bodies.
##
## Density: instances are stored in priority order, so `density` only sets
## MultiMesh.visible_instance_count (mapped trees and signs always stay).

signal dressing_loaded(coord: Vector2i, count: int)
signal dressing_unloaded(coord: Vector2i)

const DRESSING_DIR := "chunks/dressing"
const MAGIC := 0x52444245                 ## "EBDR" little-endian
const FORMAT_VERSION := 1
const RECORD_BYTES := 10
const MESH_CELLS := 8                     ## 125 m
const FAR_CELLS := 4                      ## 250 m
const PROP_CELLS := 8
## name -> [density, mesh distance, far distance, light range, sign range, fence range, tree shadows]
const PRESETS := {
	"low": [0.35, 60.0, 420.0, 220.0, 100.0, 140.0, false],
	"medium": [0.6, 90.0, 650.0, 320.0, 140.0, 220.0, true],
	"high": [0.85, 120.0, 850.0, 420.0, 180.0, 300.0, true],
	"ultra": [1.0, 160.0, 1000.0, 520.0, 220.0, 380.0, true],
}
const QUALITY_NAMES: PackedStringArray = ["low", "medium", "high", "ultra"]
## The Quality autoload's presets (MINI_PC, BALANCED, HIGH, MINI_PC_LOW = 3) map to these.
const QUALITY_BY_PRESET: PackedStringArray = ["medium", "high", "ultra", "low"]

## 0 .. 1: share of the thinnable instances that are shown. Set with set_density() / set_quality().
static var density := 0.6
static var quality := "medium"
## False: install() returns a loader that loads nothing (A/B measurements, `--no-dressing`).
static var enabled := true
static var _loaders: Array[ChunkDressingLoader] = []
static var _cmdline_read := false

@export var map_dir := "res://assets/map_data"
## Main-thread time per frame for adding the MultiMesh nodes of loaded chunks.
@export var budget_ms := 0.5

## Numbers for tests and the report.
var stats := {
	"chunks_loaded": 0, "chunks_unloaded": 0, "missing": 0, "instances": 0, "nodes": 0, "max_chunk_main_ms": 0.0,
	"sum_chunk_main_ms": 0.0, "max_worker_ms": 0.0, "max_frame_ms": 0.0, "max_chunk_instances": 0,
}
## coord -> {count, kinds: PackedInt32Array, nodes, main_ms, worker_ms} of the last load.
var chunk_report := {}

var _chunks := {}                  # Vector2i -> entry Dictionary
var _pending: Array[Vector2i] = []
var _orphans: Array = []
## Roots of unloaded chunks, freed a few nodes per frame (see _free_garbage()).
var _garbage: Array[Node] = []
## Main-thread time per frame for freeing the nodes of unloaded chunks.
@export var free_budget_ms := 0.3


## Creates the loader under `parent` and attaches it to `streamer`.
static func install(parent: Node, streamer: Node, p_map_dir: String) -> ChunkDressingLoader:
	_read_cmdline(parent)
	var loader := ChunkDressingLoader.new()
	loader.name = "ChunkDressingLoader"
	loader.map_dir = p_map_dir
	parent.add_child(loader)
	if streamer != null:
		loader.attach(streamer)
	return loader


## Quality preset by name (low, medium, high, ultra): density, draw distances, tree shadows.
static func set_quality(preset: String) -> bool:
	if not PRESETS.has(preset):
		return false
	_cmdline_read = true                         # an explicit choice is not replaced by the start-up default
	quality = preset
	density = float(PRESETS[preset][0])
	_apply_all()
	return true


## The preset that goes with the Quality autoload's preset index (0 MINI_PC, 1 BALANCED, 2 HIGH).
static func set_quality_index(preset: int) -> void:
	set_quality(QUALITY_BY_PRESET[clampi(preset, 0, QUALITY_BY_PRESET.size() - 1)])


## Density alone, 0 .. 1, without touching the draw distances.
static func set_density(value: float) -> void:
	_cmdline_read = true
	density = clampf(value, 0.0, 1.0)
	_apply_all()


static func _apply_all() -> void:
	_apply_materials()
	for loader in _loaders:
		if is_instance_valid(loader):
			loader._apply_quality()


static func _apply_materials() -> void:
	var row: Array = PRESETS[quality]
	var tree := ChunkDressingMeshes.tree_material()
	tree.set_shader_parameter(&"lod_distance", float(row[1]))
	var card := ChunkDressingMeshes.impostor_material()
	card.set_shader_parameter(&"lod_distance", float(row[1]))
	card.set_shader_parameter(&"far_distance", float(row[2]))


static func _read_cmdline(context: Node) -> void:
	if _cmdline_read:
		return
	_cmdline_read = true
	var picked := ""
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--dressing="):
			picked = arg.trim_prefix("--dressing=").to_lower()
		elif arg == "--no-dressing":
			enabled = false
	if picked == "off":
		enabled = false
	elif PRESETS.has(picked):
		quality = picked
		density = float(PRESETS[picked][0])
	elif context != null and context.is_inside_tree():
		var q := context.get_node_or_null(^"/root/Quality")
		if q != null:
			var preset := int(q.get(&"current"))
			quality = QUALITY_BY_PRESET[clampi(preset, 0, QUALITY_BY_PRESET.size() - 1)]
			density = float(PRESETS[quality][0])


static func chunk_path(p_map_dir: String, cx: int, cz: int) -> String:
	return "%s/%s/chunk_%02d_%02d_dressing.bin" % [p_map_dir, DRESSING_DIR, cx, cz]


func _enter_tree() -> void:
	_loaders.append(self)
	set_process(false)


func _exit_tree() -> void:
	_loaders.erase(self)
	# Workers that are still parsing own their entry and touch nothing of this node (_job is static), so
	# nothing is waited for here: waiting on the pool while the tree is torn down can block the exit.
	for coord: Vector2i in _chunks.keys():
		unload_chunk(coord)
	_orphans.clear()
	_garbage.clear()                     # children of this node: freed with it


func attach(streamer: Node) -> void:
	streamer.connect(&"chunk_loaded", _on_chunk_loaded)
	streamer.connect(&"chunk_unloaded", _on_chunk_unloaded)
	if streamer.has_method(&"loaded_chunks"):
		for coord: Variant in streamer.call(&"loaded_chunks"):
			if coord is Vector2i and int(streamer.call(&"level_of", coord)) == WorldChunk.FULL:
				load_chunk(coord)


func _on_chunk_loaded(coord: Vector2i, level: int) -> void:
	if level == WorldChunk.FULL:
		load_chunk(coord)


func _on_chunk_unloaded(coord: Vector2i) -> void:
	unload_chunk(coord)


func is_loaded(coord: Vector2i) -> bool:
	return _chunks.has(coord) and bool(_chunks[coord]["done"])


func loaded_count() -> int:
	return _chunks.size()


func pending_work() -> int:
	var n := 0
	for coord: Vector2i in _chunks:
		if not bool(_chunks[coord]["done"]):
			n += 1
	return n


## Instances of a loaded chunk that the current density shows, per kind (index = kind id).
func visible_counts(coord: Vector2i) -> PackedInt32Array:
	var out := PackedInt32Array()
	out.resize(ChunkDressingMeshes.KIND_NAMES.size())
	if not _chunks.has(coord):
		return out
	var root: Node3D = _chunks[coord]["root"]
	if root == null:
		return out
	for node in root.get_children():
		var mmi := node as MultiMeshInstance3D
		if mmi == null or not mmi.has_meta(&"kind_counts"):
			continue
		var shown := mmi.multimesh.visible_instance_count
		if shown < 0:
			shown = mmi.multimesh.instance_count
		if int(mmi.get_meta(&"tier")) == 1:
			continue                              # impostor cards repeat the trees of the mesh tier
		out[int(mmi.get_meta(&"kind"))] += shown
	return out


## Instances stored for a loaded chunk, per kind.
func stored_counts(coord: Vector2i) -> PackedInt32Array:
	if chunk_report.has(coord):
		return chunk_report[coord]["kinds"]
	return PackedInt32Array()


func load_chunk(coord: Vector2i) -> void:
	if not enabled or _chunks.has(coord) or not WorldData.in_grid(coord.x, coord.y):
		return
	var entry := {"coord": coord, "done": false, "cancelled": false, "root": null, "ops": [], "main_us": 0,
		"result": {}, "task": -1, "count": 0}
	_chunks[coord] = entry
	if not FileAccess.file_exists(chunk_path(map_dir, coord.x, coord.y)):
		# No sidecar for this chunk: nothing to build, no worker, no node.
		entry["done"] = true
		stats["missing"] += 1
		stats["chunks_loaded"] += 1
		chunk_report[coord] = {"count": 0, "kinds": PackedInt32Array(), "nodes": 0, "main_ms": 0.0, "worker_ms": 0.0}
		dressing_loaded.emit(coord, 0)
		return
	ChunkDressingMeshes.ensure()             # shared meshes and materials: main thread, once
	_apply_materials()
	entry["path"] = chunk_path(map_dir, coord.x, coord.y)
	entry["task"] = WorkerThreadPool.add_task(_job.bind(entry), false, "dressing %d,%d" % [coord.x, coord.y])
	_pending.append(coord)
	set_process(true)


func unload_chunk(coord: Vector2i) -> void:
	if not _chunks.has(coord):
		return
	var entry: Dictionary = _chunks[coord]
	_chunks.erase(coord)
	entry["cancelled"] = true
	var root: Node3D = entry["root"]
	if root != null and is_instance_valid(root):
		stats["nodes"] -= root.get_child_count()
		# Not queue_free(): a chunk is 100 - 250 MultiMesh nodes, and when the streamer's anchor moves
		# three to five chunks unload in the same frame. They are 2 km away and outside every
		# visibility range; _process frees them a few per frame.
		_garbage.append(root)
		set_process(true)
	stats["instances"] -= int(entry["count"])
	if int(entry["task"]) >= 0:
		_orphans.append(entry)               # let the worker finish; _process drops the result
		set_process(true)
	_pending.erase(coord)
	stats["chunks_unloaded"] += 1
	dressing_unloaded.emit(coord)


## Blocks until every requested chunk is in (tests, tools).
func finish_blocking() -> void:
	for coord: Vector2i in _pending.duplicate():
		var e: Dictionary = _chunks[coord]
		if int(e["task"]) >= 0:
			WorkerThreadPool.wait_for_task_completion(int(e["task"]))
			e["task"] = -1
			_collect(e)
	_run(1.0e12)
	_free_garbage(1.0e12)


# ------------------------------------------------------------------ worker ---

## Parses a chunk file. -> {"kinds": PackedInt32Array, "items": [{tier, kind, cell box, buffer, prio}]} or {}.
static func parse(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < 16 or bytes.decode_u32(0) != MAGIC or bytes.decode_u16(4) != FORMAT_VERSION:
		return {}
	var n_kinds := bytes.decode_u16(6)
	var y_base := bytes.decode_float(8)
	var total := bytes.decode_u32(12)
	var at := 16 + n_kinds * 8
	if bytes.size() != at + total * RECORD_BYTES:
		return {}
	var kind_total := ChunkDressingMeshes.KIND_NAMES.size()
	var counts := PackedInt32Array()
	counts.resize(kind_total)
	var buckets := {}                 # [tier, kind, cell] -> {"buf", "prio", "lo", "hi"}
	var chunk := WorldData.CHUNK
	var to_m := chunk / 65535.0
	for k in n_kinds:
		var kind := bytes.decode_u8(16 + k * 8)
		var layout := bytes.decode_u8(16 + k * 8 + 1)
		var count := bytes.decode_u32(16 + k * 8 + 4)
		if kind >= kind_total:
			at += count * RECORD_BYTES
			continue
		counts[kind] = count
		var is_tree := kind < ChunkDressingMeshes.TREE_KINDS
		var tree_size := ChunkDressingMeshes.tree_size(kind) if is_tree else Vector2.ZERO
		for i in count:
			var o := at + i * RECORD_BYTES
			var x := bytes.decode_u16(o) * to_m
			var z := bytes.decode_u16(o + 2) * to_m
			var y := y_base + bytes.decode_u16(o + 4) * 0.01
			var basis: Basis
			var col := Color.WHITE
			var prio := 0
			var reach := 1.5
			var top := 3.0
			if layout == 0:
				var yaw := bytes.decode_u8(o + 6) * (TAU / 256.0)
				var s := 0.4 + bytes.decode_u8(o + 7) / 255.0 * 1.6
				var v := bytes.decode_u8(o + 8)
				prio = bytes.decode_u8(o + 9)
				basis = Basis(Vector3.UP, yaw)
				if is_tree:
					# Two more hashes of the variation byte: girth against height, and the tint.
					var h1 := float((v * 37 + 11) % 256) / 255.0
					var h2 := float((v * 101 + 53) % 256) / 255.0
					var wide := s * (0.9 + 0.22 * h1)
					basis = basis.scaled(Vector3(wide, s, wide))
					var light := 0.84 + 0.3 * (v / 255.0)
					col = Color(light * (0.96 + 0.1 * h2), light, light * (0.92 + 0.14 * h1), 1.0)
					reach = tree_size.x * 0.5 * wide
					top = tree_size.y * s
				elif kind == ChunkDressingMeshes.KIND_SIGN:
					col = Color(v / 8.0, 0.0, 0.0, 1.0)
				else:
					basis = basis.scaled(Vector3(s, s, s))
					reach = 2.6 * s
					top = 9.6 * s
			else:
				var yaw := bytes.decode_u16(o + 6) * (TAU / 65536.0)
				var length := bytes.decode_u8(o + 8) * 0.0125
				var pitch := deg_to_rad(bytes.decode_s8(o + 9) * 0.5)
				basis = Basis(Vector3.UP, yaw) * Basis(Vector3.BACK, pitch)
				basis.x *= length
				reach = length * 0.5 + 0.1
				top = ChunkDressingMeshes.FENCE_HEIGHT + 0.5
			var origin := Vector3(x, y, z)
			if is_tree:
				_push(buckets, 0, kind, MESH_CELLS, origin, basis, col, prio, reach, top)
				col.a = kind / 2.0
				_push(buckets, 1, ChunkDressingMeshes.TREE_KINDS, FAR_CELLS, origin, basis, col, prio, reach, top)
			else:
				_push(buckets, 2, kind, PROP_CELLS, origin, basis, col, prio, reach, top)
		at += count * RECORD_BYTES
	var items: Array = []
	for key: Vector3i in buckets:
		var b: Bucket = buckets[key]
		if key.x == 1:
			b.sort_by_priority()                     # the species arrive one after the other
		items.append({"tier": key.x, "kind": key.y, "buf": b.buf, "prio": b.prio, "lo": b.lo, "hi": b.hi})
	return {"kinds": counts, "items": items, "total": total}


## One MultiMesh in the making (worker thread).
class Bucket:
	extends RefCounted
	var buf := PackedFloat32Array()
	var prio := PackedByteArray()
	var lo := Vector3.ZERO
	var hi := Vector3.ZERO

	## Stable counting sort of the instances by priority (the density knob shows a prefix).
	func sort_by_priority() -> void:
		var n := prio.size()
		var start := PackedInt32Array()
		start.resize(257)
		for p in prio:
			start[p + 1] += 1
		for i in 256:
			start[i + 1] += start[i]
		var out := PackedFloat32Array()
		out.resize(buf.size())
		var out_prio := PackedByteArray()
		out_prio.resize(n)
		for i in n:
			var p := prio[i]
			var at := start[p]
			start[p] = at + 1
			out_prio[at] = p
			for k in 16:
				out[at * 16 + k] = buf[i * 16 + k]
		buf = out
		prio = out_prio


static func _push(buckets: Dictionary, tier: int, kind: int, cells: int, origin: Vector3, basis: Basis, col: Color,
		prio: int, reach: float, top: float) -> void:
	var size := WorldData.CHUNK / cells
	var cx := clampi(int(origin.x / size), 0, cells - 1)
	var cz := clampi(int(origin.z / size), 0, cells - 1)
	var key := Vector3i(tier, kind, cz * cells + cx)
	var lo := origin - Vector3(reach, 0.6, reach)
	var hi := origin + Vector3(reach, top, reach)
	var b: Bucket = buckets.get(key)
	if b == null:
		b = Bucket.new()
		b.lo = lo
		b.hi = hi
		buckets[key] = b
	var x := basis.x
	var y := basis.y
	var z := basis.z
	var at := b.buf.size()
	b.buf.resize(at + 16)
	b.buf[at] = x.x; b.buf[at + 1] = y.x; b.buf[at + 2] = z.x; b.buf[at + 3] = origin.x
	b.buf[at + 4] = x.y; b.buf[at + 5] = y.y; b.buf[at + 6] = z.y; b.buf[at + 7] = origin.y
	b.buf[at + 8] = x.z; b.buf[at + 9] = y.z; b.buf[at + 10] = z.z; b.buf[at + 11] = origin.z
	b.buf[at + 12] = col.r; b.buf[at + 13] = col.g; b.buf[at + 14] = col.b; b.buf[at + 15] = col.a
	b.prio.append(prio)
	b.lo = b.lo.min(lo)
	b.hi = b.hi.max(hi)


static func _job(entry: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var res := {}
	if not bool(entry["cancelled"]):
		res = parse(FileAccess.get_file_as_bytes(String(entry["path"])))
	res["worker_us"] = Time.get_ticks_usec() - t0
	entry["result"] = res


# ------------------------------------------------------------- main thread ---

func _process(_delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	for i in range(_orphans.size() - 1, -1, -1):
		var o: Dictionary = _orphans[i]
		if WorkerThreadPool.is_task_completed(int(o["task"])):
			WorkerThreadPool.wait_for_task_completion(int(o["task"]))
			_orphans.remove_at(i)
	for coord: Vector2i in _pending:
		var e: Dictionary = _chunks[coord]
		if int(e["task"]) >= 0 and WorkerThreadPool.is_task_completed(int(e["task"])):
			WorkerThreadPool.wait_for_task_completion(int(e["task"]))
			e["task"] = -1
			_collect(e)
	_run(budget_ms * 1000.0)
	_free_garbage(free_budget_ms * 1000.0)
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	if ms > stats["max_frame_ms"]:
		stats["max_frame_ms"] = ms
	if _pending.is_empty() and _orphans.is_empty() and _garbage.is_empty():
		set_process(false)


## Frees the nodes of unloaded chunks one at a time within the budget (at least one per call).
func _free_garbage(budget_us: float) -> void:
	var t0 := Time.get_ticks_usec()
	var n := 0
	while not _garbage.is_empty() and (n == 0 or float(Time.get_ticks_usec() - t0) < budget_us):
		var root: Node = _garbage[_garbage.size() - 1]
		if not is_instance_valid(root):
			_garbage.pop_back()
			continue
		var k := root.get_child_count()
		if k == 0:
			_garbage.pop_back()
			root.free()
		else:
			root.get_child(k - 1).free()
		n += 1


func _collect(e: Dictionary) -> void:
	var res: Dictionary = e["result"]
	var ops: Array = e["ops"]
	ops.append({})                                   # the finish marker: popped last
	for item: Dictionary in res.get("items", []):
		ops.append(item)


func _run(budget_us: float) -> void:
	var t0 := Time.get_ticks_usec()
	var ran := 0
	var at := 0
	while at < _pending.size():
		var e: Dictionary = _chunks[_pending[at]]
		var ops: Array = e["ops"]
		if int(e["task"]) >= 0 or ops.is_empty():
			at += 1                                  # still on the worker: look at the next chunk
			continue
		if ran > 0 and float(Time.get_ticks_usec() - t0) > budget_us:
			return
		var op: Dictionary = ops.pop_back()
		var t1 := Time.get_ticks_usec()
		if op.is_empty():
			_finish(e)
			_pending.remove_at(at)
		else:
			_add_item(e, op)
		e["main_us"] = int(e["main_us"]) + Time.get_ticks_usec() - t1
		ran += 1


func _root_of(e: Dictionary) -> Node3D:
	var root: Node3D = e["root"]
	if root == null:
		var coord: Vector2i = e["coord"]
		root = Node3D.new()
		root.name = "Dressing_%02d_%02d" % [coord.x, coord.y]
		root.position = WorldData.chunk_origin(coord.x, coord.y)
		add_child(root)
		e["root"] = root
	return root


func _add_item(e: Dictionary, item: Dictionary) -> void:
	var tier := int(item["tier"])
	var kind := int(item["kind"])
	var prio: PackedByteArray = item["prio"]
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = ChunkDressingMeshes.impostor_mesh() if tier == 1 else ChunkDressingMeshes.mesh(kind)
	mm.instance_count = prio.size()
	mm.buffer = item["buf"]
	var lo: Vector3 = item["lo"]
	var hi: Vector3 = item["hi"]
	mm.custom_aabb = AABB(lo, hi - lo)
	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	# Nothing here moves. With the project's physics interpolation left on, a MultiMeshInstance3D costs 1.5 - 5 ms
	# of main thread as it enters the tree (measured, game/tests/dressing_shots.gd --mode=probe) and work per frame.
	mmi.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	mmi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	mmi.set_meta(&"tier", tier)
	mmi.set_meta(&"kind", kind)
	mmi.set_meta(&"prio", prio)
	mmi.set_meta(&"kind_counts", true)
	mmi.set_meta(&"radius", (hi - lo).length() * 0.5)
	_tune(mmi)
	_root_of(e).add_child(mmi)
	stats["nodes"] += 1


## Draw distance, shadows and visible count of one MultiMesh node for the current quality.
func _tune(mmi: MultiMeshInstance3D) -> void:
	var row: Array = PRESETS[quality]
	var tier := int(mmi.get_meta(&"tier"))
	var kind := int(mmi.get_meta(&"kind"))
	var radius := float(mmi.get_meta(&"radius"))
	var reach := 0.0
	var shadows := false
	var thin := density
	match tier:
		0:
			reach = float(row[1])
			shadows = bool(row[6])
		1:
			reach = float(row[2])
		_:
			if kind == ChunkDressingMeshes.KIND_LIGHT:
				reach = float(row[3])
				shadows = bool(row[6])
			elif kind == ChunkDressingMeshes.KIND_SIGN:
				reach = float(row[4])
			else:
				reach = float(row[5])
				thin = 1.0                           # a fence with holes is no fence
	mmi.visibility_range_end = reach + radius
	mmi.visibility_range_end_margin = 10.0
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if shadows else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	var prio: PackedByteArray = mmi.get_meta(&"prio")
	mmi.multimesh.visible_instance_count = shown_count(prio, thin)
	mmi.visible = mmi.multimesh.visible_instance_count > 0


## How many of the priority-sorted instances a density shows: those with prio <= density * 255.
static func shown_count(prio: PackedByteArray, p_density: float) -> int:
	var limit := int(floor(clampf(p_density, 0.0, 1.0) * 255.0))
	var lo := 0
	var hi := prio.size()
	while lo < hi:
		var mid := (lo + hi) / 2
		if prio[mid] <= limit:
			lo = mid + 1
		else:
			hi = mid
	return lo


func _apply_quality() -> void:
	for coord: Vector2i in _chunks:
		var root: Node3D = _chunks[coord]["root"]
		if root == null:
			continue
		for node in root.get_children():
			if node is MultiMeshInstance3D:
				_tune(node)


func _finish(e: Dictionary) -> void:
	e["done"] = true
	var res: Dictionary = e["result"]
	var coord: Vector2i = e["coord"]
	var count := int(res.get("total", 0))
	var main_ms := int(e["main_us"]) / 1000.0
	var worker_ms := int(res.get("worker_us", 0)) / 1000.0
	var root: Node3D = e["root"]
	e["count"] = count
	stats["chunks_loaded"] += 1
	stats["instances"] += count
	stats["max_chunk_instances"] = maxi(stats["max_chunk_instances"], count)
	stats["sum_chunk_main_ms"] += main_ms
	stats["max_chunk_main_ms"] = maxf(stats["max_chunk_main_ms"], main_ms)
	stats["max_worker_ms"] = maxf(stats["max_worker_ms"], worker_ms)
	chunk_report[coord] = {"count": count, "kinds": res.get("kinds", PackedInt32Array()),
		"nodes": root.get_child_count() if root != null else 0, "main_ms": main_ms, "worker_ms": worker_ms}
	e["result"] = {}
	dressing_loaded.emit(coord, count)

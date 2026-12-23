class_name ChunkRailLoader
extends Node3D
## Streams the grindable rails of the Oran Park chunks (docs/GRIND_RAILS.md).
##
##   var rails := ChunkRailLoader.new()
##   rails.map_dir = world_data.map_dir
##   world.add_child(rails)
##   rails.attach(streamer)          # follows chunk_loaded / chunk_unloaded
##
## Per FULL chunk it reads, on a worker thread,
##   chunks/rails/chunk_XX_YY_rails.json      the splines  -> GrindRailData in GrindRailIndex
##   chunks/rails/chunk_XX_YY_rails.glb       baked visuals (one mesh, <= 3 shared materials)
##   chunks/rails/col/chunk_XX_YY_rails_col.glb   solids (ledges, stairs, guardrail slabs)
## and inserts the results on the main thread in small steps (`budget_ms` per
## frame). Rails are DATA by default: the grind lock test is analytic, so no
## Path3D / Area3D is needed and a chunk with 150 rails costs well under a
## millisecond to register. `as_nodes = true` builds a GrindRail3D (Path3D,
## optionally with a GrindTrigger Area3D) per rail instead, for tools that
## want nodes; that costs a few microseconds per rail more, spread over frames.
##
## Works without the streamer too: load_chunk(coord) / unload_chunk(coord).

signal rails_loaded(coord: Vector2i, count: int)
signal rails_unloaded(coord: Vector2i)

const LAYER_WORLD := 1
const SURFACE_CONCRETE := 3
const HERO_PREFIX := "hero_"

@export var map_dir := "res://assets/map_data"
## Main-thread time per frame for inserting rail data, meshes and bodies.
@export var budget_ms := 0.6
@export var build_visuals := true
@export var build_collision := true
## Build a GrindRail3D node per rail instead of registering plain data.
@export var as_nodes := false
@export var node_triggers := false
## Hero-zone rails are in the JSON for the server; on the client the hero
## prefab owns them, so they are skipped here.
@export var skip_hero := true
@export var max_piece_tris := 1500
## Draw distance of a chunk's rail mesh from the chunk centre (0 = no limit).
@export var visual_range := 0.0

## Numbers for tests and the report.
var stats := {
	"chunks_loaded": 0, "chunks_unloaded": 0, "rails": 0, "max_chunk_main_ms": 0.0, "sum_chunk_main_ms": 0.0,
	"max_frame_ms": 0.0, "max_worker_ms": 0.0, "sum_worker_ms": 0.0, "tris": 0, "col_tris": 0, "surfaces": 0,
	"missing": 0, "max_rails_chunk": 0,
}
## coord -> per-chunk numbers of the last load: {rails, main_ms, worker_ms, tris, col_tris, surfaces}
var chunk_report := {}

var _streamer: Node
var _chunks := {}                  # Vector2i -> entry Dictionary
var _pending: Array[Vector2i] = []


## Creates the loader under `parent` and attaches it to `streamer`.
static func install(parent: Node, streamer: Node, p_map_dir: String) -> ChunkRailLoader:
	var loader := ChunkRailLoader.new()
	loader.name = "ChunkRailLoader"
	loader.map_dir = p_map_dir
	parent.add_child(loader)
	loader.attach(streamer)
	return loader


func attach(streamer: Node) -> void:
	_streamer = streamer
	streamer.connect(&"chunk_loaded", _on_chunk_loaded)
	streamer.connect(&"chunk_unloaded", _on_chunk_unloaded)
	if streamer.has_method(&"loaded_chunks"):
		for coord: Variant in streamer.call(&"loaded_chunks"):
			if coord is Vector2i and int(streamer.call(&"level_of", coord)) == WorldChunk.FULL:
				load_chunk(coord)


func _exit_tree() -> void:
	for coord: Vector2i in _chunks.keys():
		unload_chunk(coord)
	# _process will not run again: finish the workers of the chunks that were
	# still loading and free the scenes they built (they have no parent, so
	# nothing else frees them; a scene change in the middle of a map load left
	# them behind as leaked nodes, meshes and RIDs at exit).
	for o: Dictionary in _orphans:
		WorkerThreadPool.wait_for_task_completion(int(o["task"]))
		var scene: Variant = (o["result"] as Dictionary).get("scene")
		if scene is Node and is_instance_valid(scene):
			(scene as Node).free()
	_orphans.clear()
	_garbage.clear()                     # children of this node: freed with it


# The visual scene of a chunk whose worker has finished but whose "add the
# scene" op has not run yet belongs to nobody: free it when the chunk goes.
func _free_unattached(entry: Dictionary) -> void:
	for op: Array in entry["ops"]:
		if op[0] == 1 and op[1] is Node and is_instance_valid(op[1]) and (op[1] as Node).get_parent() == null:
			(op[1] as Node).free()
	(entry["ops"] as Array).clear()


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


## Rail data of a loaded chunk (empty while it is still loading).
func rails_in_chunk(coord: Vector2i) -> Array:
	return _chunks[coord]["rails"] if _chunks.has(coord) else []


func load_chunk(coord: Vector2i) -> void:
	if _chunks.has(coord) or not WorldData.in_grid(coord.x, coord.y):
		return
	var entry := {
		"coord": coord, "done": false, "cancelled": false, "rails": [], "root": null, "ops": [], "main_us": 0,
		"result": {}, "task": -1, "nodes": [],
	}
	_chunks[coord] = entry
	GrindLook.material(0)              # create the shared materials here, never first on a worker
	entry["task"] = WorkerThreadPool.add_task(_job.bind(entry), false, "rails %d,%d" % [coord.x, coord.y])
	_pending.append(coord)
	set_process(true)


func unload_chunk(coord: Vector2i) -> void:
	if not _chunks.has(coord):
		return
	var entry: Dictionary = _chunks[coord]
	_chunks.erase(coord)
	entry["cancelled"] = true
	_free_unattached(entry)
	for d: GrindRailData in entry["rails"]:
		GrindRailIndex.remove(d)
	stats["rails"] -= (entry["rails"] as Array).size()
	var root: Node3D = entry["root"]
	if root != null and is_instance_valid(root):
		# Freed leaf by leaf in _process (see _free_garbage): the rail meshes and bodies of the three
		# to five chunks that unload with one anchor change were freed in one frame.
		# Node mode (tools): the Path3D rails are the registration itself, so they go at once.
		if as_nodes:
			root.queue_free()
		else:
			_garbage.append(root)
			set_process(true)
	if int(entry["task"]) >= 0 and not bool(entry["done"]):
		# Let the worker finish; _process drops the result.
		_orphans.append(entry)
	_pending.erase(coord)
	stats["chunks_unloaded"] += 1
	rails_unloaded.emit(coord)


var _orphans: Array = []
## Roots of unloaded chunks, freed a few nodes per frame.
var _garbage: Array[Node] = []
## Main-thread time per frame for freeing the nodes of unloaded chunks.
var free_budget_ms := 0.3


## Frees unloaded rail nodes one leaf at a time within the budget (at least one per call).
func _free_garbage(budget_us: float) -> void:
	var t0 := Time.get_ticks_usec()
	var n := 0
	while not _garbage.is_empty() and (n == 0 or float(Time.get_ticks_usec() - t0) < budget_us):
		var root: Node = _garbage[_garbage.size() - 1]
		if not is_instance_valid(root):
			_garbage.pop_back()
			continue
		var victim := root
		while victim.get_child_count() > 0:
			victim = victim.get_child(victim.get_child_count() - 1)
		if victim == root:
			_garbage.pop_back()
		victim.free()
		n += 1


## Blocks until every requested chunk is in (tests, tools).
func finish_blocking() -> void:
	while pending_work() > 0:
		for coord: Vector2i in _chunks:
			var e: Dictionary = _chunks[coord]
			if not bool(e["done"]) and int(e["task"]) >= 0:
				WorkerThreadPool.wait_for_task_completion(int(e["task"]))
				e["task"] = -1
				_collect(e)
		_run(1.0e9)
	_free_garbage(1.0e12)


# ------------------------------------------------------------------ worker ---

func _job(entry: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var coord: Vector2i = entry["coord"]
	var res := {"rails": [], "found": false, "scene": null, "pieces": [], "tris": 0, "col_tris": 0, "surfaces": 0}
	var json_path := RailCatalog.chunk_json_path(map_dir, coord.x, coord.y)
	if FileAccess.file_exists(json_path):
		res["found"] = true
		var out: Array = []
		for rec: Dictionary in RailCatalog.parse_chunk_text(FileAccess.get_file_as_string(json_path)):
			if skip_hero and String(rec["rail_id"]).begins_with(HERO_PREFIX):
				continue
			if as_nodes:
				out.append(rec)
			else:
				var d := GrindRailData.from_record(rec)
				if d.is_valid():
					d.planned = GrindRailIndex.plan_cells(d)
					out.append(d)
		res["rails"] = out
	if build_visuals and not bool(entry["cancelled"]):
		var glb := RailCatalog.chunk_glb_path(map_dir, coord.x, coord.y)
		var scene := _load_scene(glb)
		if scene != null:
			for mi: MeshInstance3D in _mesh_instances(scene):
				var mesh := mi.mesh
				if mesh == null:
					continue
				for s in mesh.get_surface_count():
					var src := mesh.surface_get_material(s)
					var shared := GrindLook.material_for_slot(src.resource_name) if src != null else null
					if shared != null and shared != src:
						mesh.surface_set_material(s, shared)
					res["surfaces"] += 1
					res["tris"] += (mesh as ArrayMesh).surface_get_array_index_len(s) / 3 if mesh is ArrayMesh else 0
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
				if visual_range > 0.0:
					mi.visibility_range_end = visual_range
					mi.visibility_range_end_margin = 20.0
			res["scene"] = scene
	if build_collision and not bool(entry["cancelled"]):
		var col := RailCatalog.chunk_col_path(map_dir, coord.x, coord.y)
		for prim: Dictionary in GlbGeometry.read(col):
			var verts: PackedVector3Array = prim["verts"]
			var idx: PackedInt32Array = prim["indices"]
			var tri_total := idx.size() / 3
			res["col_tris"] += tri_total
			var at := 0
			while at < tri_total:
				var count := mini(max_piece_tris, tri_total - at)
				var faces := PackedVector3Array()
				faces.resize(count * 3)
				for k in count:
					var b := (at + k) * 3
					# glTF winds counter-clockwise: swap two corners for Godot.
					faces[k * 3] = verts[idx[b]]
					faces[k * 3 + 1] = verts[idx[b + 2]]
					faces[k * 3 + 2] = verts[idx[b + 1]]
				(res["pieces"] as Array).append(faces)
				at += count
	res["worker_us"] = Time.get_ticks_usec() - t0
	entry["result"] = res


func _load_scene(path: String) -> Node:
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


static func _mesh_instances(root: Node) -> Array:
	var out: Array = []
	if root is MeshInstance3D:
		out.append(root)
	out.append_array(root.find_children("*", "MeshInstance3D", true, false))
	return out


# ------------------------------------------------------------- main thread ---

func _process(_delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	for i in range(_orphans.size() - 1, -1, -1):
		var o: Dictionary = _orphans[i]
		if WorkerThreadPool.is_task_completed(int(o["task"])):
			WorkerThreadPool.wait_for_task_completion(int(o["task"]))
			var scene: Variant = (o["result"] as Dictionary).get("scene")
			if scene is Node:
				(scene as Node).queue_free()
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


func _collect(e: Dictionary) -> void:
	var t0 := Time.get_ticks_usec()
	var res: Dictionary = e["result"]
	var ops: Array = e["ops"]
	if not bool(res.get("found", false)):
		stats["missing"] += 1
	var rails: Array = res["rails"]
	# Registration in slices of 64 rails so one op stays far below the budget.
	var at := 0
	while at < rails.size():
		ops.append([0, rails.slice(at, at + 32)])
		at += 32
	if res["scene"] != null:
		ops.append([1, res["scene"]])
	for faces: PackedVector3Array in res["pieces"]:
		ops.append([2, faces])
	ops.append([3, null])
	e["main_us"] = int(e["main_us"]) + Time.get_ticks_usec() - t0


func _root_of(e: Dictionary) -> Node3D:
	var root: Node3D = e["root"]
	if root == null:
		var coord: Vector2i = e["coord"]
		root = Node3D.new()
		root.name = "Rails_%02d_%02d" % [coord.x, coord.y]
		root.position = WorldData.chunk_origin(coord.x, coord.y)
		add_child(root)
		e["root"] = root
	return root


func _run(budget_us: float) -> void:
	var t0 := Time.get_ticks_usec()
	var ran := 0
	while not _pending.is_empty():
		var coord := _pending[0]
		var e: Dictionary = _chunks[coord]
		var ops: Array = e["ops"]
		if int(e["task"]) >= 0 or ops.is_empty():
			# Still on the worker: look at the next chunk, keep the order.
			var moved := false
			for k in range(1, _pending.size()):
				var other: Dictionary = _chunks[_pending[k]]
				if int(other["task"]) < 0 and not (other["ops"] as Array).is_empty():
					_pending.remove_at(k)
					_pending.insert(0, other["coord"])
					moved = true
					break
			if not moved:
				return
			continue
		if ran > 0 and float(Time.get_ticks_usec() - t0) > budget_us:
			return
		var op: Array = ops.pop_front()
		var t1 := Time.get_ticks_usec()
		_run_op(e, op)
		var took := Time.get_ticks_usec() - t1
		e["main_us"] = int(e["main_us"]) + took
		if op[0] == 0:
			e["rails_us"] = int(e.get("rails_us", 0)) + took
		ran += 1
		if op[0] == 3:
			_pending.remove_at(0)


func _run_op(e: Dictionary, op: Array) -> void:
	match op[0]:
		0:
			var list: Array = e["rails"]
			if as_nodes:
				var root := _root_of(e)
				for rec: Dictionary in op[1]:
					var rail := GrindRail3D.from_record(rec)
					rail.with_trigger = node_triggers
					rail.top_level = true              # points are global
					root.add_child(rail)
					var d := rail.get_data()
					if d != null:
						list.append(d)
			else:
				for d: GrindRailData in op[1]:
					GrindRailIndex.add(d)
					list.append(d)
		1:
			_root_of(e).add_child(op[1])
		2:
			var shape := ConcavePolygonShape3D.new()
			shape.backface_collision = true
			shape.set_faces(op[1])
			var body := StaticBody3D.new()
			body.collision_layer = LAYER_WORLD
			body.collision_mask = 0
			body.set_meta(&"surface", SURFACE_CONCRETE)
			body.set_meta(&"kind", &"rail")
			body.add_to_group(&"grind_solid")
			var cs := CollisionShape3D.new()
			cs.shape = shape
			body.add_child(cs)
			_root_of(e).add_child(body)
		3:
			e["done"] = true
			var res: Dictionary = e["result"]
			var coord: Vector2i = e["coord"]
			var count := (e["rails"] as Array).size()
			var main_ms := int(e["main_us"]) / 1000.0
			var worker_ms := int(res.get("worker_us", 0)) / 1000.0
			stats["chunks_loaded"] += 1
			stats["rails"] += count
			stats["max_rails_chunk"] = maxi(stats["max_rails_chunk"], count)
			stats["sum_chunk_main_ms"] += main_ms
			stats["max_chunk_main_ms"] = maxf(stats["max_chunk_main_ms"], main_ms)
			stats["sum_worker_ms"] += worker_ms
			stats["max_worker_ms"] = maxf(stats["max_worker_ms"], worker_ms)
			stats["tris"] += int(res["tris"])
			stats["col_tris"] += int(res["col_tris"])
			stats["surfaces"] += int(res["surfaces"])
			chunk_report[coord] = {"rails": count, "main_ms": main_ms, "worker_ms": worker_ms, "tris": res["tris"],
				"col_tris": res["col_tris"], "surfaces": res["surfaces"], "rails_ms": int(e.get("rails_us", 0)) / 1000.0}
			e["result"] = {}
			rails_loaded.emit(coord, count)

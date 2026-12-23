class_name GrindRailIndex
extends RefCounted
## Where the rails are: a 2D hash grid over every registered GrindRailData, so
## the controller's per-tick "is there a rail under my pegs" costs a dictionary
## lookup and a few segment tests however many rails the world holds.
##
## Three sources feed it:
##   * ChunkRailLoader: the rails of the streamed chunks (data only, no nodes),
##   * GrindRail3D nodes (they register themselves),
##   * any other Path3D in group "grind_rail" (Spot Builder): picked up by
##     sync_group(), which the controller calls twice a second.
## Main thread only.

const GROUP := &"grind_rail"
const CELL := 16.0
const MARGIN := 1.0

static var _cells := {}            # Vector2i -> Array[GrindRailData]
static var _by_node := {}          # instance id -> GrindRailData
static var _node_sig := {}         # instance id -> change signature
static var _count := 0
static var _stamp := 0
static var revision := 0


static func rail_count() -> int:
	return _count


static func add(d: GrindRailData) -> void:
	if d == null or not d.is_valid() or not d.cells.is_empty():
		return
	var plan := d.planned if not d.planned.is_empty() else plan_cells(d)
	for c in plan:
		_insert(d, c)
	d.planned = []
	_count += 1
	revision += 1


## The grid cells a rail belongs to. Pure: a worker thread may call it and
## store the result in `d.planned`, so add() on the main thread only inserts.
static func plan_cells(d: GrindRailData) -> Array[Vector2i]:
	var out: Array[Vector2i] = []
	var a := d.aabb
	var x0 := int(floor((a.position.x - MARGIN) / CELL))
	var x1 := int(floor((a.end.x + MARGIN) / CELL))
	var z0 := int(floor((a.position.z - MARGIN) / CELL))
	var z1 := int(floor((a.end.z + MARGIN) / CELL))
	if (x1 - x0 + 1) * (z1 - z0 + 1) <= 4:
		for z in range(z0, z1 + 1):
			for x in range(x0, x1 + 1):
				out.append(Vector2i(x, z))
		return out
	# Long rail: only the cells its segments really pass through.
	var seen := {}
	var pts := d.points
	for i in range(pts.size() - 1):
		var p := pts[i]
		var q := pts[i + 1]
		var steps := maxi(int(ceil(p.distance_to(q) / (CELL * 0.5))), 1)
		for k in steps + 1:
			var w := p.lerp(q, float(k) / steps)
			for oz: float in [-MARGIN, MARGIN]:
				for ox: float in [-MARGIN, MARGIN]:
					var c := Vector2i(int(floor((w.x + ox) / CELL)), int(floor((w.z + oz) / CELL)))
					if not seen.has(c):
						seen[c] = true
						out.append(c)
	return out


static func _insert(d: GrindRailData, c: Vector2i) -> void:
	var list: Variant = _cells.get(c)
	if list == null:
		_cells[c] = [d]
	else:
		(list as Array).append(d)
	d.cells.append(c)


static func remove(d: GrindRailData) -> void:
	if d == null or d.cells.is_empty():
		return
	for c in d.cells:
		var list: Variant = _cells.get(c)
		if list != null:
			(list as Array).erase(d)
			if (list as Array).is_empty():
				_cells.erase(c)
	d.cells.clear()
	_count -= 1
	revision += 1


static func add_node(path: Path3D) -> GrindRailData:
	var id := path.get_instance_id()
	if _by_node.has(id):
		remove(_by_node[id])
	var d := GrindRailData.from_path(path)
	_by_node[id] = d
	_node_sig[id] = _signature(path)
	add(d)
	return d


static func remove_node(path: Node) -> void:
	var id := path.get_instance_id()
	if _by_node.has(id):
		remove(_by_node[id])
		_by_node.erase(id)
		_node_sig.erase(id)


static func data_of(path: Node) -> GrindRailData:
	return _by_node.get(path.get_instance_id())


static func _signature(path: Path3D) -> int:
	var c := path.curve
	var xf := path.global_transform if path.is_inside_tree() else path.transform
	return hash([xf, c.point_count if c != null else 0,
			c.get_point_position(c.point_count - 1) if c != null and c.point_count > 0 else Vector3.ZERO])


## Registers new / moved Path3D nodes of group "grind_rail" and drops freed ones.
static func sync_group(tree: SceneTree) -> void:
	var alive := {}
	for n: Node in tree.get_nodes_in_group(GROUP):
		var path := n as Path3D
		if path == null:
			continue
		var id := path.get_instance_id()
		alive[id] = true
		if not _by_node.has(id) or _node_sig[id] != _signature(path):
			add_node(path)
	if alive.size() != _by_node.size():
		for id: int in _by_node.keys():
			if not alive.has(id):
				remove(_by_node[id])
				_by_node.erase(id)
				_node_sig.erase(id)


## Rails whose cell holds `p` (each once). `out` is cleared and reused.
static func query(p: Vector3, out: Array) -> void:
	out.clear()
	var list: Variant = _cells.get(Vector2i(int(floor(p.x / CELL)), int(floor(p.z / CELL))))
	if list != null:
		out.append_array(list)


## Rails within `radius` of `p` in plan (for highlights, HUD, tests).
static func query_radius(p: Vector3, radius: float) -> Array:
	_stamp += 1
	var out: Array = []
	var x0 := int(floor((p.x - radius) / CELL))
	var x1 := int(floor((p.x + radius) / CELL))
	var z0 := int(floor((p.z - radius) / CELL))
	var z1 := int(floor((p.z + radius) / CELL))
	for z in range(z0, z1 + 1):
		for x in range(x0, x1 + 1):
			var list: Variant = _cells.get(Vector2i(x, z))
			if list == null:
				continue
			for d: GrindRailData in list:
				if d.stamp != _stamp:
					d.stamp = _stamp
					out.append(d)
	return out


## Tests: forget everything.
static func clear() -> void:
	for c: Vector2i in _cells:
		for d: GrindRailData in _cells[c]:
			d.cells.clear()
	_cells.clear()
	_by_node.clear()
	_node_sig.clear()
	_count = 0
	revision += 1

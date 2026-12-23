extends RefCounted
## Shared harness of the ped_* tests: small hand-built RoadGraphs (real
## RoadGraph / WorldContext classes) and a manual tick loop around PedAgents
## so scenarios can place agents exactly. No class_name on purpose.

const CHUNK := 136                       ## chunk whose corner is global (0, 0)
const PED_FLAGS := RoadGraph.EF_PED_OK

var graph: RoadGraph
var ctx: WorldContext
var dir: PedDirector
var world: NpcWorld
var agents: Array[NpcAgent] = []
var time := 0.0
var _next_slot := 0
var _rng := RandomNumberGenerator.new()
static var _index_state := -1


func setup(g: RoadGraph) -> void:
	graph = g
	g.finalize()
	ctx = WorldContext.new(g)
	dir = PedDirector.new()
	dir.set_context(ctx)
	if not graph_index_ok():
		dir.has_height = false       # see the warning printed by the tests
	world = NpcWorld.new()


## A pedestrian spawned by hand (absent until placed with enter_path / enter_zone).
func add_ped(seed_value: int, chunk: int = CHUNK) -> PedAgent:
	var a := dir.make_agent() as PedAgent
	a.home_chunk = chunk
	a.slot = _next_slot
	a.id = 256 + chunk * 32 + _next_slot if _next_slot < 32 else 9000 + _next_slot
	_next_slot += 1
	a.alive = true
	a.awake = true
	var density := dir.density_scale
	dir.density_scale = 0.0              # keep _spawn from placing it
	_rng.seed = hash([seed_value, a.id])
	a._spawn(world, _rng)
	dir.density_scale = density
	if a.zone != null:
		a.enter_absent(-1.0)
	a.st_t = -1.0
	agents.append(a)
	return a


func add_vehicle(pos: Vector3, yaw: float, speed: float, type: int = NetProtocol.NPC_CAR) -> NpcAgent:
	var a := NpcAgent.new()
	a.type = type
	a.id = 20000 + agents.size()
	a.gx = pos.x
	a.gy = pos.y
	a.gz = pos.z
	a.yaw = yaw
	a.speed = speed
	a.alive = true
	a.awake = true
	agents.append(a)
	return a


func step(dt: float) -> void:
	world.tick_count += 1
	time += dt
	ctx.world_time_s = time
	ctx.sync_agents(agents)
	for a: NpcAgent in agents:
		a._tick(dt, world)


## Footpath-like pair of opposite directed edges between two nodes.
static func link(g: RoadGraph, a: int, b: int, width: float = 3.0, kind: int = RoadGraph.KIND_FOOTPATH, flags: int = PED_FLAGS) -> int:
	var pa := g.node_position(a)
	var pb := g.node_position(b)
	var e := g.add_edge(a, b, PackedVector3Array([pa, pb]), kind, 1.5, width, 0, flags)
	var o := g.add_edge(b, a, PackedVector3Array([pb, pa]), kind, 1.5, width, 0, flags)
	g.set_opposite(e, o)
	return e


## Straight footpath along +X from `origin`.
static func strip(length: float, width: float = 3.0, origin: Vector3 = Vector3(100.0, 0.0, 500.0)) -> RoadGraph:
	var g := RoadGraph.new()
	var a := g.add_node(origin)
	var b := g.add_node(origin + Vector3(length, 0.0, 0.0))
	link(g, a, b, width)
	return g


## footpath (40 m) - crossing (12 m) - footpath (40 m) in a line along +X.
## Returns [graph, crossing_edge, crossing_twin].
static func crossing_line(signalled: bool, origin: Vector3 = Vector3(300.0, 0.0, 500.0)) -> Array:
	var g := RoadGraph.new()
	var n0 := g.add_node(origin)
	var n1 := g.add_node(origin + Vector3(40.0, 0.0, 0.0))
	var n2 := g.add_node(origin + Vector3(52.0, 0.0, 0.0))
	var n3 := g.add_node(origin + Vector3(92.0, 0.0, 0.0))
	link(g, n0, n1)
	var c := link(g, n1, n2, 3.0, RoadGraph.KIND_CROSSING)
	link(g, n2, n3)
	if signalled:
		g.add_signal(n1, PackedInt32Array(), PackedByteArray(), 2,
				PackedInt32Array([c, c + 1]), PackedByteArray([0, 0]))
	return [g, c, c + 1]


## `nx` x `nz` city blocks of `block` metres separated by `road` metres:
## a footpath ring round each block, crossings between neighbouring corners.
static func city(nx: int, nz: int, block: float = 60.0, road: float = 10.0, origin: Vector3 = Vector3(150.0, 0.0, 150.0), signalled: bool = false) -> RoadGraph:
	var g := RoadGraph.new()
	var corner := {}       # Vector3i(bx, bz, k) -> node
	for bz: int in nz:
		for bx: int in nx:
			var o := origin + Vector3(bx * (block + road), 0.0, bz * (block + road))
			var ids: Array[int] = []
			for k: int in 4:
				var p := o + Vector3(block if (k == 1 or k == 2) else 0.0, 0.0, block if k >= 2 else 0.0)
				ids.append(g.add_node(p))
				corner[Vector3i(bx, bz, k)] = ids[k]
			for k: int in 4:
				link(g, ids[k], ids[(k + 1) % 4])
	var cross := PackedInt32Array()
	for bz: int in nz:
		for bx: int in nx:
			if bx + 1 < nx:
				for pair: Array in [[1, 0], [2, 3]]:
					var c := link(g, corner[Vector3i(bx, bz, pair[0])], corner[Vector3i(bx + 1, bz, pair[1])], 3.0, RoadGraph.KIND_CROSSING)
					cross.append(c)
					cross.append(c + 1)
			if bz + 1 < nz:
				for pair: Array in [[3, 0], [2, 1]]:
					var c2 := link(g, corner[Vector3i(bx, bz, pair[0])], corner[Vector3i(bx, bz + 1, pair[1])], 3.0, RoadGraph.KIND_CROSSING)
					cross.append(c2)
					cross.append(c2 + 1)
	if signalled and not cross.is_empty():
		var groups := PackedByteArray()
		for i: int in cross.size():
			groups.append((i >> 1) & 1)
		g.add_signal(0, PackedInt32Array(), PackedByteArray(), 2, cross, groups)
	return g


## Flat distance from `a` to the nearest pedestrian edge. Brute force over the
## edge polylines on purpose: independent of the graph's spatial index.
func path_error(a: NpcAgent) -> float:
	var best := 1.0e9
	var p := Vector2(a.gx, a.gz)
	for e: int in graph.edge_count():
		if not dir.is_ped_edge(e):
			continue
		for i: int in graph.edge_point_count(e) - 1:
			var p0 := graph.edge_point(e, i)
			var p1 := graph.edge_point(e, i + 1)
			var q := Geometry2D.get_closest_point_to_segment(p, Vector2(p0.x, p0.z), Vector2(p1.x, p1.z))
			best = minf(best, q.distance_squared_to(p))
	return sqrt(best)


## False while RoadGraph's cell index is unreliable (nearest_edge / height_at
## miss edges in the middle of long lanes or index other graphs' edges).
static func graph_index_ok() -> bool:
	if _index_state < 0:
		# A 100 m lane must be listed in every 40 m cell it passes through
		# (looked at directly: querying a broken index raises script errors).
		var g := strip(100.0)
		g.finalize()
		var cells: Dictionary = g.get(&"_cells")
		_index_state = 1 if cells.size() >= 3 else 0
		for key: Variant in cells:
			for e: int in cells[key]:
				if e >= g.edge_count():
					_index_state = 0
	return _index_state == 1

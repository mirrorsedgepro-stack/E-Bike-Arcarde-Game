class_name TrafficSimHarness
extends RefCounted
## Drives traffic agents without a server: tests, benchmarks and the debug
## scene. Agents are added by hand to a real NpcWorld (so `world.awake` and
## `world.tick_count` behave as on the host) and ticked directly.

var graph: RoadGraph
var ctx: WorldContext
var director: TrafficDirector
var shared: TrafficShared
var world := NpcWorld.new()
var cars: Array[TrafficCarAgent] = []
var time := 0.0
var dt := 1.0 / 30.0
var _next_slot := 0
var _rng := RandomNumberGenerator.new()

# metrics
var overlap_ticks := 0            ## pair-samples with overlapping boxes
var overlap_pairs: Dictionary = {}
var max_lane_error := 0.0
var max_speed_excess := 0.0       ## m/s above (limit x own speed factor)
var _buf: Array = []


func _init(p_graph: RoadGraph) -> void:
	graph = p_graph
	ctx = WorldContext.new(graph)
	director = TrafficDirector.new(graph, ctx)
	shared = director.shared


func add_agent(a: NpcAgent, chunk: int = -1) -> void:
	if chunk < 0:
		chunk = RoadGraph.chunk_of(a.gx, a.gz)
	a.home_chunk = chunk
	a.slot = _next_slot
	a.id = NetProtocol.ID_NPC_FIRST + _next_slot
	_next_slot += 1
	a.alive = true
	a.awake = true
	world.agents[a.id] = a
	world.awake.append(a)


## Adds a vehicle on lane `e` at `s`; returns null if the spot is taken.
func add_car(variant: int, e: int, s: float, speed: float = 0.0) -> TrafficCarAgent:
	var a := TrafficCarAgent.make(shared, variant)
	a.type = [NetProtocol.NPC_CAR, NetProtocol.NPC_VAN, NetProtocol.NPC_BUS, NetProtocol.NPC_VAN][variant]
	add_agent(a, 0)
	a._rs = (hash([a.id, 77]) | 1)
	if not a.spawn_at(e, s, speed):
		world.agents.erase(a.id)
		world.awake.erase(a)
		_next_slot -= 1
		return null
	a.home_chunk = RoadGraph.chunk_of(a.gx, a.gz)
	var ox := RoadGraph.WORLD_MIN + (a.home_chunk & 15) * RoadGraph.CHUNK_SIZE + 500.0
	var oz := RoadGraph.WORLD_MIN + (a.home_chunk >> 4) * RoadGraph.CHUNK_SIZE + 500.0
	a._home = Vector3(ox, 0.0, oz)
	cars.append(a)
	return a


## Scatters `n` vehicles over every car lane (deterministic for a seed).
func populate(n: int, seed_value: int, van_share: float = 0.12, bus_share: float = 0.05) -> int:
	_rng.seed = seed_value
	var lanes := PackedInt32Array()
	for e: int in graph.edge_count():
		var f := graph.edge_flags(e)
		if (f & RoadGraph.EF_CAR_OK) and not (f & (RoadGraph.EF_JUNCTION | RoadGraph.EF_ROUNDABOUT)) and graph.edge_length(e) > 30.0 \
				and graph.edge_kind(e) == RoadGraph.KIND_ROAD:
			lanes.append(e)
	var made := 0
	var tries := 0
	while made < n and tries < n * 30 and not lanes.is_empty():
		tries += 1
		var e := lanes[_rng.randi() % lanes.size()]
		var r := _rng.randf()
		var variant := TrafficCarAgent.VARIANT_BUS if r < bus_share else (TrafficCarAgent.VARIANT_VAN if r < bus_share + van_share else TrafficCarAgent.VARIANT_CAR)
		var s := _rng.randf_range(14.0, graph.edge_length(e) - 8.0)
		var a := add_car(variant, e, s, 4.0)
		if a != null:
			a.p_vfactor *= _rng.randf_range(0.9, 1.08)
			made += 1
	return made


func step() -> void:
	world.tick_count += 1
	ctx.world_time_s = time
	for a: NpcAgent in world.awake:
		a._tick(dt, world)
	time += dt


func run(seconds: float, sample_every: int = 3) -> void:
	var n := int(round(seconds / dt))
	for i: int in n:
		step()
		if sample_every > 0 and (i % sample_every) == 0:
			sample_metrics()


## Counts overlapping vehicle boxes (shrunk by `tol`) and tracks lane error
## and speeding. Uses the context's spatial hash.
func sample_metrics(tol: float = 0.15) -> void:
	ctx.sync_agents(world.awake)
	for a: TrafficCarAgent in cars:
		if a.dormant or a.edge < 0:
			continue
		if a.lane_error > max_lane_error and a.lod == 0:
			max_lane_error = a.lane_error
		if not a.emergency:
			var lim := graph.edge_speed_limit(a.edge) * a.p_vfactor
			if a.v - lim > max_speed_excess:
				max_speed_excess = a.v - lim
		_buf.clear()
		ctx.agent_hash.query(a.gx, a.gz, 14.0, 0x7, _buf)
		for o: Variant in _buf:
			var b := o as TrafficCarAgent
			if b == null or b.id <= a.id or b.dormant:
				continue
			if boxes_overlap(a, b, tol):
				overlap_ticks += 1
				overlap_pairs[a.id * 100000 + b.id] = time


static func boxes_overlap(a: TrafficCarAgent, b: TrafficCarAgent, tol: float) -> bool:
	var dx := b.gx - a.gx
	var dz := b.gz - a.gz
	var ha := Vector2(a.p_len * 0.5 - tol, a.p_width * 0.5 - tol)
	var hb := Vector2(b.p_len * 0.5 - tol, b.p_width * 0.5 - tol)
	if dx * dx + dz * dz > (ha.x + hb.x + 1.0) * (ha.x + hb.x + 1.0):
		return false
	var fa := Vector2(-sin(a.yaw), -cos(a.yaw))
	var fb := Vector2(-sin(b.yaw), -cos(b.yaw))
	var ra := Vector2(fa.y, -fa.x)
	var rb := Vector2(fb.y, -fb.x)
	var d := Vector2(dx, dz)
	for axis: Vector2 in [fa, ra, fb, rb]:
		var pa := ha.x * absf(fa.dot(axis)) + ha.y * absf(ra.dot(axis))
		var pb := hb.x * absf(fb.dot(axis)) + hb.y * absf(rb.dot(axis))
		if absf(d.dot(axis)) > pa + pb:
			return false
	return true


func moving_count(min_speed: float = 0.5) -> int:
	var n := 0
	for a: TrafficCarAgent in cars:
		if not a.dormant and a.v > min_speed:
			n += 1
	return n


func state_hash() -> int:
	var h := 0
	for a: TrafficCarAgent in cars:
		h = hash([h, a.state_hash()])
	return h


## Top-down PNG of the whole scene (debugging aid).
func snapshot(path: String, rect: Rect2, px_per_m: float) -> void:
	var img := TrafficDebugImage.new()
	img.begin(rect, px_per_m)
	img.draw_graph(graph, false)
	for a: TrafficCarAgent in cars:
		if a.dormant:
			continue
		var c := Color(0.2, 1.0, 0.3)
		if a.emergency:
			c = Color(1, 0.2, 1)
		elif a.v < 0.2:
			c = Color(1, 0.25, 0.2)
		elif a.state == TrafficCarAgent.ST_YIELD:
			c = Color(1, 0.8, 0.1)
		img.box(Vector3(a.gx, a.gy, a.gz), a.yaw, a.p_len, a.p_width, c)
	for i: int in ctx.player_count():
		img.dot(ctx.player_position_at(i), Color(0.2, 0.8, 1.0), 3)
	img.save(path)

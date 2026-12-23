class_name TrafficDirector
extends RefCounted
## Owns the traffic side of a world: graph + context + shared registry, and
## registers the vehicle types with an NpcWorld.
##
##   var graph := RoadGraph.load_cache(path)            # or a builder
##   var ctx := WorldContext.new(graph)
##   var traffic := TrafficDirector.new(graph, ctx)
##   traffic.register(npc_world)                        # before set_active_chunks()
##   # every NPC tick, before npc_world.tick():
##   traffic.pre_tick(now_ms)                           # world clock -> signals
##
## Slot budget: the protocol gives 32 NPC ids per chunk for ALL types and
## NpcWorld fills them type by type in registration order, so the traffic
## counts below must leave room for pedestrians and police (docs/TRAFFIC.md).

var graph: RoadGraph
var ctx: WorldContext
var shared: TrafficShared
var tuning: TrafficTuning:
	get:
		return shared.tuning

## Slots per active chunk by type. Whether a slot actually drives depends on
## the time-of-day density and on the chunk having car lanes at all.
var cars_per_chunk := 9
var vans_per_chunk := 2
var buses_per_chunk := 1


func _init(p_graph: RoadGraph, p_ctx: WorldContext = null) -> void:
	graph = p_graph
	ctx = p_ctx if p_ctx != null else WorldContext.new(p_graph)
	if ctx.graph != p_graph:
		ctx.graph = p_graph
	shared = TrafficShared.new(graph, ctx)


## Registers car / van / bus factories. Call once, before the world fills chunks.
func register(world: NpcWorld) -> void:
	var sh := shared
	if cars_per_chunk > 0:
		world.register_type(NetProtocol.NPC_CAR, func() -> NpcAgent: return TrafficCarAgent.make(sh, TrafficCarAgent.VARIANT_CAR), cars_per_chunk)
	if vans_per_chunk > 0:
		world.register_type(NetProtocol.NPC_VAN, func() -> NpcAgent: return TrafficCarAgent.make(sh, TrafficCarAgent.VARIANT_VAN), vans_per_chunk)
	if buses_per_chunk > 0:
		world.register_type(NetProtocol.NPC_BUS, func() -> NpcAgent: return TrafficCarAgent.make(sh, TrafficCarAgent.VARIANT_BUS), buses_per_chunk)


func slots_per_chunk() -> int:
	return cars_per_chunk + vans_per_chunk + buses_per_chunk


## Call before NpcWorld.tick(): feeds the shared world clock to the signals.
func pre_tick(now_ms: int) -> void:
	ctx.world_time_s = now_ms * 0.001


## Number of chunks that contain any car lane (for capacity planning).
func chunks_with_roads() -> int:
	var n := 0
	for c: int in 256:
		if not shared.spawn_table(c).is_empty():
			n += 1
	return n


func stats() -> Dictionary:
	return {
		"cars_registered": shared.car_count,
		"junction_entries": shared.stat_junction_entries,
		"red_entries": shared.stat_red_entries,
		"respawns": shared.stat_respawns,
		"stuck_respawns": shared.stat_stuck_respawns,
		"lane_changes": shared.stat_lane_changes,
		"horns": shared.stat_horns,
		"yield_waits": shared.stat_yield_waits,
	}


## Loads `cache_path` if present and current, else calls `build` (a Callable
## returning a RoadGraph) and writes the cache. Servers should always go
## through this: parsing JSON for a 16 x 16 km map takes far longer.
static func load_or_build(cache_path: String, build: Callable) -> RoadGraph:
	if FileAccess.file_exists(cache_path):
		var g := RoadGraph.load_cache(cache_path)
		if g != null:
			return g
	var built: RoadGraph = build.call()
	if built != null:
		built.save_cache(cache_path)
	return built

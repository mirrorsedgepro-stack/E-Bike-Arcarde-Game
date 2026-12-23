extends SceneTree
## Pedestrians inside a real NpcWorld on the traffic stream's procedural grid
## city (RoadGraphGrid), sharing chunk slots with another agent type:
##   godot --headless --path game -s res://tests/ped_host_test.gd

const S := preload("res://ai/pedestrians/ped_state.gd")
const DT := 1.0 / 30.0
const HOME := 136                      ## chunk with its corner at global (0, 0)

var t := NetTestUtil.new()
var graph: RoadGraph
var ctx: WorldContext
var dir: PedDirector
var world: NpcWorld
var now_ms := 0


func _init() -> void:
	var grid := RoadGraphGrid.new()
	grid.origin = Vector3(500.0, 0.0, 500.0)
	graph = grid.build()
	ctx = WorldContext.new(graph)
	for r: Rect2 in grid.building_rects:
		ctx.add_occluder(r, 20.0)
	dir = PedDirector.new()
	dir.set_context(ctx)
	world = NpcWorld.new()
	world.world_seed = 7
	world.per_chunk_cap = 32
	world.interest = InterestManager.new()
	# Slot order = registration order: traffic first, then pedestrians.
	world.register_type(NetProtocol.NPC_CAR, func() -> NpcAgent: return NpcDemoCar.new(), 6)
	dir.add_spectator_zone(SpectatorZone.rect(Vector3(505.0, 0.0, 420.0), Vector2(14.0, 3.0), 0.0, 5))
	dir.register(world)                # 14 per chunk
	_spawn_and_slots()
	_walk_the_city()
	_ride_the_footpath()
	_hibernate_cycle()
	_cost()
	t.finish(self, "ped_host_test")


func _tick(player_pos: Vector3, player_vel: Vector3, state: Dictionary = {}) -> void:
	now_ms += 33
	ctx.world_time_s = now_ms * 0.001
	ctx.set_player(1, player_pos, player_vel, state)
	ctx.sync_agents(world.awake)
	world.tick(DT, now_ms)


func _peds() -> Array[PedAgent]:
	var out: Array[PedAgent] = []
	for a: NpcAgent in world.awake:
		if a is PedAgent:
			out.append(a)
	return out


func _path_error(a: NpcAgent) -> float:
	var best := 1.0e9
	var p := Vector2(a.gx, a.gz)
	for e: int in graph.edges_in_chunk(HOME, dir.ped_mask):
		if not dir.is_ped_edge(e):
			continue
		for i: int in graph.edge_point_count(e) - 1:
			var p0 := graph.edge_point(e, i)
			var p1 := graph.edge_point(e, i + 1)
			best = minf(best, Geometry2D.get_closest_point_to_segment(p, Vector2(p0.x, p0.z), Vector2(p1.x, p1.z)).distance_squared_to(p))
	return sqrt(best)


func _spawn_and_slots() -> void:
	t.begin("registers with NpcWorld: slots, ids, record")
	var chunks := PackedInt32Array([HOME, HOME + 1, HOME - 1, HOME + 16, HOME - 16])
	world.set_active_chunks(chunks)
	var peds := _peds()
	t.eq(peds.size(), 14 * chunks.size(), "pedestrians awake")
	var home := 0
	var walking := 0
	var spectators := 0
	var absent_elsewhere := 0
	var back := NetNpcState.new()
	for a: PedAgent in peds:
		t.check(a.slot >= 6 and a.slot < 20, "slot %d outside the pedestrian range 6..19" % a.slot)
		t.eq(a.id, NpcWorld.npc_id(a.home_chunk, a.slot), "id")
		NetCodec.read_npc_record(a.record, 0, back)
		t.eq(back.type, NetProtocol.NPC_PEDESTRIAN, "record type")
		t.eq(back.state, a.state, "record state")
		t.eq(S.variant_of(back.state), a.variant, "variant in the record")
		if a.home_chunk == HOME:
			home += 1
			if a.mode == PedAgent.MODE_PATH:
				walking += 1
				t.check(dir.is_ped_edge(a.edge), "spawned on a non-pedestrian edge")
				t.check(graph.edge_kind(a.edge) != RoadGraph.KIND_CROSSING, "spawned on a crossing")
				t.check(_path_error(a) < 1.3, "spawned %.2f m off a footpath" % _path_error(a))
				t.check(absf(back.global_x() - a.gx) < 0.02 and absf(back.global_z() - a.gz) < 0.02, "record position")
			elif a.mode == PedAgent.MODE_STAND:
				spectators += 1
		elif S.state_of(a.state) == S.ABSENT:
			absent_elsewhere += 1
	t.eq(home, 14, "pedestrians in the city chunk")
	t.eq(spectators, 5, "spectators (zone capacity 5)")
	t.eq(walking, 9, "street walkers at noon")
	t.eq(absent_elsewhere, 14 * (chunks.size() - 1), "chunks without footpaths park their agents as ABSENT")
	t.note("70 pedestrians in 5 chunks: city chunk 9 walking + 5 spectators, 56 absent in empty chunks; slots 6..19")


func _walk_the_city() -> void:
	t.begin("5 minutes in the grid city: stays on the network, uses crossings")
	var hist := PackedInt32Array()
	hist.resize(S.COUNT)
	var worst := 0.0
	var errs := PackedFloat32Array()
	var bad_entry := 0
	var entries := 0
	var on_cross := {}
	# The player stands in the middle of the city: near walkers run at full LOD,
	# the outskirts at reduced / far.
	for k: int in 30 * 300:
		_tick(Vector3(500.0, 0.0, 500.0), Vector3.ZERO)
		for a: PedAgent in _peds():
			if a.home_chunk != HOME:
				continue
			if a.mode == PedAgent.MODE_PATH:
				var crossing := graph.edge_kind(a.edge) == RoadGraph.KIND_CROSSING
				if crossing and not on_cross.has(a.id):
					entries += 1
					# far LOD may cross without waiting; signalled ones must not at LOD < 2
					if a.lod < 2 and dir.edge_signalled(a.edge) and ctx.crossing_state(a.edge) != WorldContext.SIG_GREEN:
						bad_entry += 1
				if crossing:
					on_cross[a.id] = true
				else:
					on_cross.erase(a.id)
			if k % 15 == 0:
				hist[a.st] += 1
				if a.mode == PedAgent.MODE_PATH:
					var e := _path_error(a)
					errs.append(e)
					worst = maxf(worst, e)
	errs.sort()
	var names := ""
	for i: int in S.COUNT:
		if hist[i] > 0:
			names += "%s %d  " % [S.NAMES[i], hist[i]]
	t.check(worst < 3.0, "worst distance from a pedestrian edge %.2f m" % worst)
	t.check(errs[int(errs.size() * 0.99)] < 1.6, "p99 path error %.2f m" % errs[int(errs.size() * 0.99)])
	t.check(hist[S.WALK] > 0 and hist[S.IDLE] > 0, "no walking / idling seen")
	t.check(entries > 0, "nobody crossed a street in 5 minutes")
	t.eq(bad_entry, 0, "entered a signalled crossing against the signal")
	t.note("path error p50 %.2f p99 %.2f max %.2f m; %d crossing entries; state samples: %s" % [
			errs[errs.size() / 2], errs[int(errs.size() * 0.99)], worst, entries, names])


func _ride_the_footpath() -> void:
	t.begin("a rider on the footpaths for 3 minutes: dodges, few knock-downs")
	var dodges0 := dir.stat_dodges
	var knocked0 := dir.stat_knocked
	var events := [0]
	ctx.event_reported.connect(func(kind: StringName, _pos: Vector3, data: Dictionary) -> void:
		if kind == &"collision" and data.get("kind") == &"pedestrian":
			events[0] += 1)
	# Ride straight at whichever walker is nearest, along its footpath edge, at 9 m/s,
	# without steering round anybody.
	var pos := Vector3(500.0, 0.0, 500.0)
	var vel := Vector3.ZERO
	var e := -1
	var s := 0.0
	var passes := 0
	var rng := RandomNumberGenerator.new()
	rng.seed = 5
	for k: int in 30 * 180:
		if e < 0 or s >= graph.edge_length(e):
			# next: the footpath edge of a random walker, ridden head-on from its far end
			var walkers: Array[PedAgent] = []
			for a: PedAgent in _peds():
				if a.mode == PedAgent.MODE_PATH and a.home_chunk == HOME and graph.edge_kind(a.edge) == RoadGraph.KIND_FOOTPATH:
					walkers.append(a)
			if walkers.is_empty():
				break
			var w := walkers[rng.randi() % walkers.size()]
			e = graph.edge_opposite(w.edge) if w.travel > 0 else w.edge
			if e < 0:
				e = w.edge
			s = 0.0
			passes += 1
		s += 9.0 * DT
		pos = graph.sample(e, s)
		vel = graph.sample_dir(e, s) * 9.0
		_tick(pos, vel, {"speed": 9.0, "on_footpath": true})
	var dodges := dir.stat_dodges - dodges0
	var knocked := dir.stat_knocked - knocked0
	t.check(dodges >= 5, "only %d dodges on %d footpath runs" % [dodges, passes])
	t.check(knocked * 10 <= dodges, "%d knocked vs %d dodges" % [knocked, dodges])
	t.eq(events[0], knocked, "collision events == knock-downs")
	t.note("%d footpath runs at 9 m/s along the walkers' own centre lines: %d dodges, %d knocked, %d collision events" % [passes, dodges, knocked, events[0]])


func _hibernate_cycle() -> void:
	t.begin("chunk hibernates and wakes with valid pedestrians")
	var before := world.stats_hibernated
	world.set_active_chunks(PackedInt32Array())
	for k: int in 30 * 6:
		_tick(Vector3(-7000.0, 0.0, -7000.0), Vector3.ZERO)
	t.eq(world.awake_count(), 0, "awake after leaving")
	t.check(world.stats_hibernated > before, "nothing hibernated")
	for k: int in 30 * 15:
		_tick(Vector3(-7000.0, 0.0, -7000.0), Vector3.ZERO)
	world.set_active_chunks(PackedInt32Array([HOME]))
	var peds := _peds()
	t.eq(peds.size(), 14, "pedestrians woken")
	var worst := 0.0
	for a: PedAgent in peds:
		if a.mode == PedAgent.MODE_PATH:
			worst = maxf(worst, _path_error(a))
			t.check(dir.is_ped_edge(a.edge), "woke on a non-pedestrian edge")
		t.check((a.flags & NetProtocol.NF_TELEPORT) != 0, "NF_TELEPORT missing after wake")
	t.check(worst < 2.0, "%.2f m off the footpath after wake" % worst)
	# Long absence: despawned, respawned identically placed population size.
	world.set_active_chunks(PackedInt32Array())
	for k: int in 30 * 40:
		_tick(Vector3(-7000.0, 0.0, -7000.0), Vector3.ZERO)
	t.eq(world.agents.size(), 0, "agents alive after the despawn timeout")
	var zone := dir.zones[0]
	t.eq(zone.occupied(), 0, "spectator spots released on despawn")
	world.set_active_chunks(PackedInt32Array([HOME]))
	t.eq(_peds().size(), 14, "pedestrians respawned")
	t.eq(zone.occupied(), 5, "spectator spots re-claimed")
	t.note("hibernate -> wake (worst %.2f m off path) -> despawn -> respawn; zone spots released and re-claimed" % worst)


func _cost() -> void:
	t.begin("tick cost in the host with automatic LOD")
	# Pedestrians only, 30 per chunk in the city chunk, one rider circling a block.
	var w2 := NpcWorld.new()
	w2.world_seed = 3
	w2.per_chunk_cap = 32
	var d2 := PedDirector.new()
	d2.set_context(ctx)
	d2.register(w2, 30)
	w2.set_active_chunks(PackedInt32Array([HOME]))
	var centre := Vector3(500.0, 0.0, 500.0)
	var spent := 0
	var ticks := 30 * 60
	var lods := PackedInt32Array([0, 0, 0])
	for k: int in ticks:
		var ang := k * DT * 0.12
		var pos := centre + Vector3(cos(ang), 0.0, sin(ang)) * 180.0
		var vel := Vector3(-sin(ang), 0.0, cos(ang)) * 21.6
		ctx.set_player(1, pos, vel, {"speed": 21.6})
		ctx.world_time_s += DT
		ctx.sync_agents(w2.awake)
		var t0 := Time.get_ticks_usec()
		w2.tick(DT, k * 33)
		spent += Time.get_ticks_usec() - t0
		if k % 30 == 0:
			for a: NpcAgent in w2.awake:
				lods[(a as PedAgent).lod] += 1
	var per_tick := float(spent) / ticks
	# Baseline: the same NpcWorld with 30 agents that do nothing (host overhead + encode).
	var w3 := NpcWorld.new()
	w3.per_chunk_cap = 32
	w3.register_type(NetProtocol.NPC_PEDESTRIAN, func() -> NpcAgent: return NpcAgent.new(), 30)
	w3.set_active_chunks(PackedInt32Array([HOME]))
	var base := 0
	for k: int in ticks:
		var t1 := Time.get_ticks_usec()
		w3.tick(DT, k * 33)
		base += Time.get_ticks_usec() - t1
	var base_tick := float(base) / ticks
	var total := float(lods[0] + lods[1] + lods[2])
	t.check(per_tick < 300.0, "%.0f us per tick for 30 pedestrians" % per_tick)
	t.note("30 pedestrians, one rider lapping at 78 km/h: NpcWorld.tick %.0f us/tick, of which %.0f us is the host with 30 do-nothing agents -> pedestrians %.1f us/agent/tick; LOD mix full %.0f %% / reduced %.0f %% / far %.0f %%" % [
			per_tick, base_tick, (per_tick - base_tick) / 30.0, 100.0 * lods[0] / total, 100.0 * lods[1] / total, 100.0 * lods[2] / total])

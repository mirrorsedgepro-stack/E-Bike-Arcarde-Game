extends SceneTree
## Traffic inside the real NPC host (NpcWorld + TrafficDirector):
##   godot --headless --path game -s tests/traffic_host_test.gd
## Prints PASS / FAIL per case; exit code 1 if any case failed.

var _fail := 0
var _pass := 0


func check(name: String, ok: bool, detail: String = "") -> void:
	if ok:
		_pass += 1
		print("PASS  %s%s" % [name, ("  (" + detail + ")") if detail != "" else ""])
	else:
		_fail += 1
		print("FAIL  %s  %s" % [name, detail])


class Host:
	var graph: RoadGraph
	var ctx: WorldContext
	var traffic: TrafficDirector
	var world: NpcWorld
	var now_ms := 0

	func _init(g: RoadGraph, world_seed: int = 1, hour: float = 8.0) -> void:
		graph = g
		ctx = WorldContext.new(g)
		ctx.time_of_day = hour
		traffic = TrafficDirector.new(g, ctx)
		world = NpcWorld.new()
		world.world_seed = world_seed
		world.per_chunk_cap = NetProtocol.NPC_SLOTS_PER_CHUNK
		traffic.register(world)

	func run(seconds: float) -> void:
		var n := int(round(seconds * 30.0))
		for i: int in n:
			now_ms += 33
			traffic.pre_tick(now_ms)
			world.tick(1.0 / 30.0, now_ms)


func _road_chunks(h: Host) -> PackedInt32Array:
	var out := PackedInt32Array()
	for c: int in 256:
		if not h.traffic.shared.spawn_table(c).is_empty():
			out.append(c)
	return out


func _active_count(h: Host) -> int:
	var n := 0
	for a: NpcAgent in h.world.awake:
		if not (a as TrafficCarAgent).dormant:
			n += 1
	return n


func _init() -> void:
	var g := RoadGraphGrid.new().build()
	var h := Host.new(g)
	var roads := _road_chunks(h)
	check("the grid city spans several chunks with car lanes", roads.size() >= 2 and roads.size() == h.traffic.chunks_with_roads(), str(roads))
	check("slot budget: 12 traffic slots per chunk (9 cars + 2 vans + 1 bus)", h.traffic.slots_per_chunk() == 12)

	# an empty chunk far away plus the road chunks
	var empty_chunk := 0
	var active := roads.duplicate()
	active.append(empty_chunk)
	h.world.set_active_chunks(active)
	var per_slot_ok := true
	var by_type := {NetProtocol.NPC_CAR: 0, NetProtocol.NPC_VAN: 0, NetProtocol.NPC_BUS: 0}
	var wrong_class := 0
	for a: NpcAgent in h.world.awake:
		by_type[a.type] = int(by_type.get(a.type, 0)) + 1
		if a.id != NetProtocol.ID_NPC_FIRST + a.home_chunk * NetProtocol.NPC_SLOTS_PER_CHUNK + a.slot or a.slot >= 12:
			per_slot_ok = false
		var want_type := NetProtocol.NPC_CAR if a.slot < 9 else (NetProtocol.NPC_VAN if a.slot < 11 else NetProtocol.NPC_BUS)
		if a.type != want_type or not (a is TrafficCarAgent):
			wrong_class += 1
	var n_chunks := active.size()
	check("NpcWorld spawns 12 agents per active chunk through the registered factories", h.world.awake.size() == 12 * n_chunks and per_slot_ok and wrong_class == 0
			and by_type[NetProtocol.NPC_CAR] == 9 * n_chunks and by_type[NetProtocol.NPC_VAN] == 2 * n_chunks and by_type[NetProtocol.NPC_BUS] == n_chunks,
			"%d awake in %d chunks: %s" % [h.world.awake.size(), n_chunks, str(by_type)])

	# chunk without roads: every slot dormant and parked out of sight
	var dormant_ok := true
	var empty_n := 0
	for a: NpcAgent in h.world.awake:
		if a.home_chunk == empty_chunk:
			empty_n += 1
			var c := a as TrafficCarAgent
			if not c.dormant or a.state != TrafficCarAgent.ST_DORMANT or a.gy > -900.0 or c.is_registered():
				dormant_ok = false
	check("chunk without car lanes: slots stay dormant (state 255, parked at y = -1000)", empty_n == 12 and dormant_ok)

	# every driving agent sits on a car lane of its own chunk
	var off_lane := 0
	var off_chunk := 0
	var driving := 0
	for a: NpcAgent in h.world.awake:
		var c := a as TrafficCarAgent
		if c.dormant:
			continue
		driving += 1
		if not g.nearest_edge_fast(Vector3(a.gx, a.gy, a.gz), RoadGraph.MASK_CAR, 3.0, true):
			off_lane += 1
		if RoadGraph.chunk_of(a.gx, a.gz) != a.home_chunk:
			off_chunk += 1
	check("spawned vehicles stand on car lanes inside their home chunk", driving > 0 and off_lane == 0 and off_chunk == 0, "%d driving (rush-hour density), %d off lane, %d outside chunk" % [driving, off_lane, off_chunk])

	# deterministic spawning from the (seed, chunk, slot) rng
	var h2 := Host.new(g)
	h2.world.set_active_chunks(active)
	var h3 := Host.new(g, 2)
	h3.world.set_active_chunks(active)
	var same := 0
	var differ := 0
	for id: int in h.world.agents:
		var a: NpcAgent = h.world.agents[id]
		var b: NpcAgent = h2.world.agents[id]
		var c: NpcAgent = h3.world.agents[id]
		if a.gx == b.gx and a.gz == b.gz and a.yaw == b.yaw and (a as TrafficCarAgent).edge == (b as TrafficCarAgent).edge:
			same += 1
		if a.gx != c.gx or a.gz != c.gz:
			differ += 1
	check("spawning is deterministic for (world_seed, chunk, slot); another seed gives another population", same == h.world.agents.size() and differ > driving / 2,
			"%d identical, %d differ with seed 2" % [same, differ])

	# tick 60 s
	var start: Dictionary = {}
	for a: NpcAgent in h.world.awake:
		start[a.id] = Vector3(a.gx, a.gy, a.gz)
	var t0 := Time.get_ticks_usec()
	h.run(60.0)
	h2.run(60.0)
	var us_per_tick := float(Time.get_ticks_usec() - t0) / (2.0 * 1800.0)
	var moved := 0
	for a: NpcAgent in h.world.awake:
		if not (a as TrafficCarAgent).dormant and (start[a.id] as Vector3).distance_to(Vector3(a.gx, a.gy, a.gz)) > 20.0:
			moved += 1
	var st := h.traffic.stats()
	check("60 s of world ticks: vehicles drive, no red-light entries", moved > driving / 2 and int(st.red_entries) == 0 and int(st.junction_entries) > 20,
			"%d of %d moved > 20 m, %d junction entries, %.0f us per world tick (%d agents awake, no player near: LOD 2)" % [moved, driving, st.junction_entries, us_per_tick, h.world.awake.size()])
	var identical := true
	for id: int in h.world.agents:
		var a: NpcAgent = h.world.agents[id]
		var b: NpcAgent = h2.world.agents[id]
		if a.record != b.record:
			identical = false
	check("two hosts with the same seed stay bit-identical after 60 s (records equal)", identical)

	# records: type / flags / position decode correctly
	var s := NetNpcState.new()
	var bad_rec := 0
	var flag_union := 0
	var allowed := NetProtocol.NF_LIGHTS | NetProtocol.NF_BRAKE | NetProtocol.NF_INDICATOR_L | NetProtocol.NF_INDICATOR_R | NetProtocol.NF_HORN | NetProtocol.NF_TELEPORT
	for a: NpcAgent in h.world.awake:
		if a.record.size() != NetProtocol.NPC_RECORD_SIZE:
			bad_rec += 1
			continue
		NetCodec.read_npc_record(a.record, 0, s)
		var gx := NetProtocol.WORLD_MIN + (s.chunk & 15) * NetProtocol.CHUNK_SIZE + s.local.x
		var gz := NetProtocol.WORLD_MIN + (s.chunk >> 4) * NetProtocol.CHUNK_SIZE + s.local.z
		if s.id != a.id or s.type != a.type or s.flags != a.flags or s.state != a.state or absf(gx - a.gx) > 0.05 or absf(gz - a.gz) > 0.05 or absf(s.speed - a.speed) > 0.05:
			bad_rec += 1
		if s.flags & ~allowed:
			bad_rec += 1
		if absf(angle_difference(s.yaw, a.yaw)) > 0.01:
			bad_rec += 1
		flag_union |= s.flags
	check("NPC records encode id, type, flags, state, position, yaw and speed", bad_rec == 0, "%d bad of %d" % [bad_rec, h.world.awake.size()])
	# flags over a minute: brake lights and indicators appear
	var seen_flags := flag_union
	var seen_state := 0
	for i: int in 30 * 30:
		h.run(1.0 / 30.0)
		for a: NpcAgent in h.world.awake:
			seen_flags |= a.flags
			if a.state < 8:
				seen_state |= 1 << a.state
	check("flags over time: brake lights and both indicators are used; states DRIVE and WAIT occur",
			(seen_flags & NetProtocol.NF_BRAKE) != 0 and (seen_flags & NetProtocol.NF_INDICATOR_L) != 0 and (seen_flags & NetProtocol.NF_INDICATOR_R) != 0 and (seen_state & 3) == 3,
			"flag bits seen 0x%02x" % seen_flags)

	# awake only in active chunks; hibernate and wake
	var chunk_a := roads[0]
	var keep := PackedInt32Array()
	for c: int in roads:
		if c != chunk_a:
			keep.append(c)
	var registered_before := h.traffic.shared.car_count
	var in_a := 0
	for a: NpcAgent in h.world.awake:
		if a.home_chunk == chunk_a and not (a as TrafficCarAgent).dormant:
			in_a += 1
	h.world.set_active_chunks(keep)
	h.run(h.world.deactivate_linger_s + 1.0)
	var awake_in_a := 0
	var outside := 0
	for a: NpcAgent in h.world.awake:
		if a.home_chunk == chunk_a:
			awake_in_a += 1
		if not keep.has(a.home_chunk):
			outside += 1
	var hib_registered := 0
	for id: int in h.world.agents:
		var a: NpcAgent = h.world.agents[id]
		if not a.awake and (a as TrafficCarAgent).is_registered():
			hib_registered += 1
	check("agents are awake only in active chunks; hibernated vehicles leave the lane registry", awake_in_a == 0 and outside == 0 and hib_registered == 0
			and h.traffic.shared.car_count == registered_before - in_a and h.world.hibernated_count() == 12 * 2,
			"%d hibernated, registry %d -> %d" % [h.world.hibernated_count(), registered_before, h.traffic.shared.car_count])
	h.run(12.0)
	h.world.set_active_chunks(active)
	var woke_bad := 0
	var woke := 0
	for a: NpcAgent in h.world.awake:
		if a.home_chunk != chunk_a:
			continue
		var c := a as TrafficCarAgent
		if c.dormant:
			continue
		woke += 1
		var f := g.edge_flags(c.edge) if c.edge >= 0 else 0
		if c.edge < 0 or not (f & RoadGraph.EF_CAR_OK) or (f & RoadGraph.EF_JUNCTION) or not c.is_registered():
			woke_bad += 1
	check("re-activated chunk: vehicles wake on valid lanes (fast-forwarded), registry restored", woke == in_a and woke_bad == 0 and h.traffic.shared.car_count == registered_before,
			"%d woke, %d invalid" % [woke, woke_bad])
	h.run(20.0)
	check("after the wake: still no red-light entries, nobody respawned as stuck", int(h.traffic.stats().red_entries) == 0 and int(h.traffic.stats().stuck_respawns) == 0)

	# despawn returns agents to the pool, registry empty
	h.world.set_active_chunks(PackedInt32Array())
	h.run(h.world.deactivate_linger_s + h.world.hibernate_keep_s + 2.0)
	check("all chunks released: agents despawned, lane registry empty", h.world.agents.is_empty() and h.traffic.shared.car_count == 0, "%d agents, %d registered" % [h.world.agents.size(), h.traffic.shared.car_count])

	# time of day changes the number of driving vehicles
	var counts: Array[int] = []
	for hour: float in [3.0, 13.0, 8.0]:
		var hh := Host.new(g, 1, hour)
		hh.world.set_active_chunks(roads)
		counts.append(_active_count(hh))
	check("density follows the time of day (night < midday < rush hour)", counts[0] < counts[1] and counts[1] < counts[2], "03:00 %d, 13:00 %d, 08:00 %d of %d slots" % [counts[0], counts[1], counts[2], 12 * roads.size()])

	# LOD from player distance
	var hl := Host.new(g)
	hl.world.set_active_chunks(roads)
	var probe: TrafficCarAgent = null
	for a: NpcAgent in hl.world.awake:
		if not (a as TrafficCarAgent).dormant:
			probe = a as TrafficCarAgent
			break
	hl.ctx.set_player(1, Vector3(probe.gx, probe.gy, probe.gz), Vector3.ZERO)
	hl.run(3.0)
	var near_ok := true
	var far_ok := true
	var near_n := 0
	var far_n := 0
	var tn := hl.traffic.tuning
	for a: NpcAgent in hl.world.awake:
		var c := a as TrafficCarAgent
		if c.dormant:
			continue
		var d := hl.ctx.nearest_player_distance(Vector3(a.gx, a.gy, a.gz))
		if d < tn.lod1_dist - 30.0:
			near_n += 1
			if c.lod != 0:
				near_ok = false
		elif d > tn.lod2_dist + 30.0:
			far_n += 1
			if c.lod != 2:
				far_ok = false
	check("LOD follows the distance to the nearest player (0 near, 2 far)", near_ok and far_ok and near_n > 0 and far_n > 0, "%d near at LOD 0, %d far at LOD 2" % [near_n, far_n])

	# global cap is respected and the per-chunk cap leaves the other types their slots
	var hc := Host.new(g)
	hc.world.global_cap = 20
	hc.world.set_active_chunks(roads)
	check("NpcWorld.global_cap limits awake traffic", hc.world.awake.size() == 20)

	print("\n%d passed, %d failed" % [_pass, _fail])
	quit(1 if _fail > 0 else 0)

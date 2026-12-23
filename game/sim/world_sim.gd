class_name WorldSim
extends RefCounted
## The living world, headless: ONE place that builds
##
##   SimMapData (graph, occluders, safehouses, SimConfig)
##     -> WorldContext
##     -> TrafficDirector + PedDirector + PoliceDirector (+ HeatSystem)
##     -> NpcWorld (slots: traffic, pedestrians; police roam in the rest)
##
## and advances it at the NPC rate. The same object runs
##   * inside a single-player map (WorldSimHost owns it: `setup(data)` creates
##     its own NpcWorld / PursuitState, `tick()` does everything), and
##   * inside the dedicated server (ServerCore passes its NpcWorld and
##     PursuitState; it calls `pre_tick()` right before `npc_world.tick()`).
##
## No scene tree, no rendering, no physics server: plain data in, 19-byte NPC
## records out (NpcWorld.awake).
##
## Per NPC tick the host does:
##   sim.set_player(id, pos, vel, state)      for every rider (state: see below)
##   sim.tick(dt, now_ms)                     or pre_tick() + npc_world.tick()
## and forwards gameplay events with report_event().
##
## Player state keys (all optional): speed, wheelie, airborne, stunting,
## crashed, bike_tier, unregistered, covered, in_venue. `on_footpath` is
## filled in here from the graph (nearest lane kind) unless the host sets
## `footpath_from_graph = false`.

const NPC_HZ := 30
const VEHICLE_MASK := ((1 << NetProtocol.NPC_TYPE_COUNT) - 1) & ~(1 << NetProtocol.NPC_PEDESTRIAN) \
		& ~(1 << NetProtocol.NPC_POLICE_HELI)
const STAT_WINDOW := 256
## Ticks between two player-centred population moves (5 per second).
const FOCUS_PERIOD := 6
## Ambient A* searches (traffic destinations, pedestrian strolls) per tick for
## the whole population: two in one tick were the 10 ms spikes of the
## eight-rider server (docs/NETWORK.md 12e). Police plan on their own budget.
const PATH_SEARCHES_PER_TICK := 1
## Farthest an agent of a rider's own 3 x 3 chunks can be from that rider.
const FOCUS_REACH_M := NetProtocol.CHUNK_SIZE * 3.0

var data: SimMapData
var config: SimConfig
var graph: RoadGraph
var ctx: WorldContext
var traffic: TrafficDirector
var peds: PedDirector
var police: PoliceDirector
var heat: HeatSystem
var pursuit: PursuitState
var world: NpcWorld
## True when this sim created `world` (single-player host): tick() then also
## manages the active chunks from the players' positions.
var owns_world := false
var world_seed := 1

## Hours 0..24 and road wetness 0..1, copied into the context every tick.
var time_of_day := 12.0
var wetness := 0.0
var footpath_from_graph := true

var now_ms := 0
var tick_count := 0
## Cost of the last tick (directors + NpcWorld when owned), microseconds.
var tick_usec := 0

var _player_ids := PackedInt32Array()
var _player_state: Dictionary = {}      ## id -> Dictionary handed to the context
var _active := PackedInt32Array()
var _active_key := -1
var _chunk_timer := 0.0
var _stat := PackedInt32Array()
var _stat_n := 0
var _near_buf: Array = []
var _contact: Dictionary = {}           ## pid * 65536 + npc id -> [last clearance, cooldown until (s), min clearance]
var _event := {}
var _focus_cursor := 0
var _chunk_lanes: Dictionary = {}       ## chunk -> bool (has graph edges)
var _focus_rng := RandomNumberGenerator.new()
## NPCs moved towards the riders so far (statistics).
var stat_focus_moves := 0
var _time_s := 0.0


## Builds everything. With `p_world` / `p_pursuit` (dedicated server) the sim
## plugs into them; without, it creates its own. Returns false when the data
## has no usable graph (the caller keeps its fallback population).
func setup(p_data: SimMapData, p_seed: int = 1, p_world: NpcWorld = null, p_pursuit: PursuitState = null) -> bool:
	if p_data == null or not p_data.is_valid():
		return false
	data = p_data
	config = p_data.config
	config.normalise()
	graph = p_data.graph
	world_seed = p_seed
	owns_world = p_world == null
	world = p_world if p_world != null else NpcWorld.new()
	pursuit = p_pursuit if p_pursuit != null else PursuitState.new()
	if owns_world:
		world.world_seed = p_seed
		world.pursuit = pursuit
	world.global_cap = maxi(world.global_cap, config.global_cap)

	ctx = WorldContext.new(graph)
	ctx.time_of_day = time_of_day
	p_data.apply_occluders(ctx)
	world.ctx = ctx

	# Registration order = slot ranges: traffic, pedestrians, then police.
	traffic = TrafficDirector.new(graph, ctx)
	traffic.cars_per_chunk = config.cars
	traffic.vans_per_chunk = config.vans
	traffic.buses_per_chunk = config.buses
	traffic.shared.auto_sync_ctx = false         # done once per tick in pre_tick()
	if config.traffic_density >= 0.0:
		traffic.tuning.density = config.traffic_density
	if config.traffic_midday_density >= 0.0:
		traffic.tuning.midday_density = config.traffic_midday_density
	if config.traffic_night_density >= 0.0:
		traffic.tuning.night_density = config.traffic_night_density
	if config.traffic_focus_m > 0.0:
		# Focused traffic sits closer to the riders: tighten the LOD rings so
		# the cars waiting in the ring (out of sight) stay on the cheap tier.
		traffic.tuning.lod1_dist = minf(traffic.tuning.lod1_dist, 110.0)
		traffic.tuning.lod2_dist = minf(traffic.tuning.lod2_dist, config.traffic_focus_m * 0.62)
	world.per_chunk_cap = NetProtocol.NPC_SLOTS_PER_CHUNK
	traffic.register(world)

	peds = PedDirector.new()
	peds.set_context(ctx)
	peds.density_scale = config.ped_density
	if config.pedestrians > 0:
		peds.register(world, config.pedestrians)

	var tuning := PoliceTuning.new()
	tuning.difficulty = config.police_difficulty
	if config.police_ambient >= 0:
		tuning.ambient_per_player = config.police_ambient
	police = PoliceDirector.new()
	police.roam_slot_first = config.chunk_slots()
	police.setup(ctx, pursuit, p_seed, tuning)
	police.attach_world(world)                   # caps per_chunk_cap at the first roaming slot
	heat = police.heat
	heat.drive_pursuit_update = owns_world       # the server calls PursuitState.update itself
	for i: int in p_data.safehouses.size():
		police.add_safehouse(p_data.safehouse_position(i), p_data.safehouses[i].w)
	# Pedestrians report knock-downs in their own dialect; translate for heat.
	ctx.event_reported.connect(_on_ctx_event)
	_focus_rng.seed = hash([p_seed, 0x5F0C])
	_stat.resize(STAT_WINDOW)
	return true


## Takes the sim apart for good (WorldSimHost.stop(), i.e. map unload). The
## parts reference each other in rings - every agent holds its director or the
## traffic tables, which hold the agents; directors, units, coordinators, the
## heat system and the NpcWorld hold each other - and RefCounted rings are
## never freed: without this every map load kept its whole lane graph and
## population (57 MiB per Oran Park load, docs/KNOWN_ISSUES.md W4). Not to be
## called while a tick may be running; the sim is unusable afterwards.
func dispose() -> void:
	if ctx != null and ctx.event_reported.is_connected(_on_ctx_event):
		ctx.event_reported.disconnect(_on_ctx_event)
	var seen: Array = []
	if world != null:
		seen.append_array(world.agents.values())
		seen.append_array(world.awake)
		for pool: Variant in world._pool.values():
			if pool is Array:
				seen.append_array(pool)
	if traffic != null and traffic.shared != null:
		var sh := traffic.shared
		seen.append_array(sh.car_agent)
		sh.car_agent.clear()
		sh.scratch.clear()
		sh.ctx = null
	if police != null:
		seen.append_array(police.units)
		for pool: Variant in police._pool.values():
			if pool is Array:
				seen.append_array(pool)
		for c: PursuitCoordinator in police._coord_list:
			_unlink(c)
		for c: Variant in police.coordinators.values():
			_unlink(c)
		police.coordinators.clear()
		police._coord_list.clear()
		police._pool.clear()
		police.units.clear()          # the same array as heat.units
		_unlink(police)
	if heat != null:
		heat.units = []
		_unlink(heat)
	if peds != null:
		if peds.events_connected and peds.ctx != null and peds.ctx.is_connected(&"event_reported", peds.on_world_event):
			peds.ctx.disconnect(&"event_reported", peds.on_world_event)
			peds.events_connected = false
		peds.density_func = Callable()
		peds.busy_func = Callable()
		peds._near_buf.clear()
		_unlink(peds)
	for a: Variant in seen:
		_unlink(a)
	if world != null and owns_world:
		world.agents.clear()
		world.awake.clear()
		world._pool.clear()
		world._types.clear()          # the factories capture the traffic tables
		world.ctx = null
		world.pursuit = null
	if ctx != null:
		ctx.los_override = Callable()
		ctx.agent_hash = SpatialHash.new(32.0)
		ctx.events.clear()
		ctx._pstate.clear()
	_near_buf.clear()
	_player_state.clear()
	traffic = null
	peds = null
	police = null
	heat = null
	if owns_world:
		world = null
		pursuit = null
	ctx = null
	graph = null
	data = null


# Clears the references one sim part holds to the others (whatever it has).
const _LINKS: Array[StringName] = [&"shared", &"director", &"heat", &"ctx", &"world", &"pursuit", &"coordinator", &"group", &"target_unit"]

static func _unlink(o: Variant) -> void:
	if o == null or not (o is Object) or not is_instance_valid(o):
		return
	var obj := o as Object
	for key: StringName in [&"units", &"blocks", &"_cars"]:
		var list: Variant = obj.get(key)
		if list is Array:
			for b: Variant in list:
				if b is PursuitCoordinator.Block:
					(b as PursuitCoordinator.Block).cars.clear()
			(list as Array).clear()
	for key: StringName in _LINKS:
		if obj.get(key) is Object:
			obj.set(key, null)


# ---------------------------------------------------------------- players ---

## Adds or updates a rider. `state` is kept by reference (reuse one Dictionary
## per player: no per-tick allocation) and gets `on_footpath` written into it.
func set_player(id: int, pos: Vector3, vel: Vector3, state: Dictionary) -> void:
	if not _player_state.has(id):
		_player_ids.append(id)
	_player_state[id] = state
	if not state.has(&"speed"):
		state[&"speed"] = vel.length()
	ctx.set_player(id, pos, vel, state)


func remove_player(id: int) -> void:
	var i := _player_ids.find(id)
	if i >= 0:
		_player_ids.remove_at(i)
	_player_state.erase(id)
	ctx.remove_player(id)
	if owns_world:
		pursuit.remove_player(id)


func player_count() -> int:
	return _player_ids.size()


## Gameplay event from the host, in one dialect for every consumer:
##   stunt      { points }                    scorer / MSG_COMBO_BANKED
##   collision  { with: &"traffic" | &"pedestrian" | &"police" | &"prop", impact: m/s, npc_id }
##   crash      { intensity 0..1 }            the rider is down
##   near_miss  { speed, distance }
##   red_light  {}                            (HeatSystem also detects it from the lane signals)
## `player` / `player_id` are added here (police and pedestrians read one each).
func report_event(kind: StringName, player_id: int, pos: Vector3, p_data: Dictionary = {}) -> void:
	p_data[&"player"] = player_id
	p_data["player_id"] = player_id
	if kind == &"collision":
		if not p_data.has("speed"):
			p_data["speed"] = p_data.get(&"impact", 0.0)
		p_data[&"_host"] = true
	ctx.report_event(kind, pos, p_data)


func _on_ctx_event(kind: StringName, pos: Vector3, p_data: Dictionary) -> void:
	# PedAgent: { kind = &"pedestrian", npc_id, player_id, other_id, speed }.
	if kind != &"collision" or p_data.has(&"_host") or p_data.has(&"with"):
		return
	var pid := int(p_data.get("player_id", 0))
	if pid == 0 or heat == null:
		return
	_event.clear()
	_event[&"player"] = pid
	_event[&"with"] = &"pedestrian"
	_event[&"impact"] = float(p_data.get("speed", 0.0))
	heat.on_event(&"collision", pos, _event)


# ------------------------------------------------------------------- tick ---

## Everything that must happen before NpcWorld.tick(): clocks, player
## localisation, contact detection, police / heat. The dedicated server calls
## this; single-player hosts call tick().
func pre_tick(dt: float, p_now_ms: int) -> void:
	now_ms = p_now_ms
	tick_count += 1
	_time_s += dt
	traffic.pre_tick(p_now_ms)
	ctx.path_searches_left = PATH_SEARCHES_PER_TICK
	ctx.time_of_day = time_of_day
	ctx.wetness = wetness
	ctx.sync_agents(world.awake)
	if footpath_from_graph:
		_locate_players()
	if config.detect_contacts:
		_detect_contacts()
	if (tick_count % FOCUS_PERIOD) == 0 and (config.traffic_focus_m > 0.0 or config.ped_focus_m > 0.0):
		_focus_population()
	police.tick(dt, p_now_ms)


## Stand-alone step: active chunks from the players, directors, NpcWorld.
func tick(dt: float, p_now_ms: int) -> void:
	var t0 := Time.get_ticks_usec()
	if owns_world:
		_chunk_timer -= dt
		if _chunk_timer <= 0.0:
			_chunk_timer = 0.2
			_update_active_chunks()
	pre_tick(dt, p_now_ms)
	if owns_world:
		world.tick(dt, p_now_ms)
	tick_usec = Time.get_ticks_usec() - t0
	_stat[_stat_n % STAT_WINDOW] = tick_usec
	_stat_n += 1


## Union of the riders' 3 x 3 chunk bubbles, their own chunks first.
func _update_active_chunks() -> void:
	var key := 0
	var n := ctx.player_count()
	for i: int in n:
		var p := ctx.player_position_at(i)
		key = key * 257 + NetProtocol.chunk_index_of(p.x, p.z) + 1
	if key == _active_key:
		return
	_active_key = key
	_active.clear()
	for i: int in n:
		var p := ctx.player_position_at(i)
		var c := NetProtocol.chunk_index_of(p.x, p.z)
		if not _active.has(c):
			_active.append(c)
	var own := _active.size()
	for k: int in own:
		var cx := _active[k] % NetProtocol.GRID
		var cz := _active[k] / NetProtocol.GRID
		for dz: int in range(-1, 2):
			for dx: int in range(-1, 2):
				var x := cx + dx
				var z := cz + dz
				if x < 0 or z < 0 or x >= NetProtocol.GRID or z >= NetProtocol.GRID:
					continue
				var c := z * NetProtocol.GRID + x
				if not _active.has(c) and _chunk_has_lanes(c):
					_active.append(c)
	world.set_active_chunks(_active)


# Chunks without a single lane (most of the bubble on a small map) are never
# activated: their slots would all be dormant and only cost bookkeeping.
func _chunk_has_lanes(c: int) -> bool:
	var known: Variant = _chunk_lanes.get(c)
	if known == null:
		known = not graph.edges_in_chunk(c, RoadGraph.MASK_ALL).is_empty()
		_chunk_lanes[c] = known
	return known


# `on_footpath` from the graph, one rider per tick (round robin).
func _locate_players() -> void:
	var n := _player_ids.size()
	if n == 0:
		return
	var id := _player_ids[tick_count % n]
	var st: Dictionary = _player_state[id]
	var p := ctx.player_position(id)
	var on := false
	if graph.nearest_edge_fast(p, RoadGraph.MASK_ALL, 8.0, true):
		on = graph.edge_kind(graph.near_edge) == RoadGraph.KIND_FOOTPATH \
				and graph.near_dist <= graph.edge_width(graph.near_edge) * 0.5 + 0.3
	st[&"on_footpath"] = on


# Player-centred population (SimConfig.traffic_focus_m / ped_focus_m): one
# vehicle and one pedestrian per call that are far from every rider move to a
# lane / footpath in the ring just outside drawing range of one of them. Both
# ends of the move are out of sight; ids and slots do not change.
func _focus_population() -> void:
	var np := ctx.player_count()
	var awake := world.awake
	var n := awake.size()
	if np == 0 or n == 0:
		return
	var want_car := config.traffic_focus_m > 0.0
	var want_ped := config.ped_focus_m > 0.0
	var far_car := config.traffic_focus_m + 50.0
	var far_ped := config.ped_focus_m + 30.0
	var scanned := 0
	while scanned < 48 and (want_car or want_ped):
		scanned += 1
		_focus_cursor = (_focus_cursor + 1) % n
		var a: NpcAgent = awake[_focus_cursor]
		var ty := a.type
		var is_ped := ty == NetProtocol.NPC_PEDESTRIAN
		if (is_ped and not want_ped) or (not is_ped and (not want_car or ty > NetProtocol.NPC_BUS)):
			continue
		if a.owner != 0 or NpcWorld.is_idle_slot(ty, a.state):
			continue
		var far := far_ped if is_ped else far_car
		var pd2 := _nearest_player_d2(a.gx, a.gz)
		# Beyond any rider's 3 x 3 chunks: a lingering chunk of a rider who left
		# or rode away. Its agents hibernate with it; they are nobody's to take.
		if pd2 < far * far or pd2 > FOCUS_REACH_M * FOCUS_REACH_M:
			continue
		if is_ped:
			want_ped = false
			var pa := a as PedAgent
			if pa != null and pa.mode == PedAgent.MODE_PATH and (pa.st == PedState.WALK or pa.st == PedState.IDLE):
				if _focus_spot(config.ped_focus_m, RoadGraph.MASK_FOOTPATH, -1, _nearest_player_index(a.gx, a.gz)):
					pa.enter_path(graph.near_edge, graph.near_s, 1 if _focus_rng.randf() < 0.5 else -1)
					stat_focus_moves += 1
		else:
			want_car = false
			var ca := a as TrafficCarAgent
			if ca != null and not ca.emergency and _focus_spot(config.traffic_focus_m, RoadGraph.MASK_ROAD, a.home_chunk, _nearest_player_index(a.gx, a.gz)):
				if ca.relocate_to(graph.near_edge, graph.near_s):
					stat_focus_moves += 1


func _nearest_player_d2(x: float, z: float) -> float:
	var best := INF
	for i: int in ctx.player_count():
		var p := ctx.player_position_at(i)
		var d2 := (p.x - x) * (p.x - x) + (p.z - z) * (p.z - z)
		if d2 < best:
			best = d2
	return best


# The rider an agent belongs to: riders kilometres apart (a streamed map) each
# keep the population of their own chunks instead of taking each other's.
func _nearest_player_index(x: float, z: float) -> int:
	var best := INF
	var out := 0
	for i: int in ctx.player_count():
		var p := ctx.player_position_at(i)
		var d2 := (p.x - x) * (p.x - x) + (p.z - z) * (p.z - z)
		if d2 < best:
			best = d2
			out = i
	return out


# A lane point between 2/3 * radius and radius from one rider (`around`: its
# index, -1 = any) and no closer than that to any other; leaves it in
# graph.near_edge / near_s. Cars stay within tether range of their home chunk
# (`home` >= 0) and off connectors.
func _focus_spot(radius: float, mask: int, home: int, around: int = -1) -> bool:
	var np := ctx.player_count()
	var p := ctx.player_position_at(around if around >= 0 and around < np else _focus_rng.randi() % np)
	var ang := _focus_rng.randf() * TAU
	var r := radius * lerpf(0.67, 1.0, _focus_rng.randf())
	var at := Vector3(p.x + cos(ang) * r, p.y, p.z + sin(ang) * r)
	if not graph.nearest_edge_fast(at, mask, 40.0, true):
		return false
	var e := graph.near_edge
	var s := graph.near_s
	var q := graph.sample(e, s)
	var inner := radius * 0.62
	if _nearest_player_d2(q.x, q.z) < inner * inner:
		return false
	if home >= 0:
		if graph.edge_turn(e) != RoadGraph.TURN_NONE or not graph.is_car_lane(e):
			return false
		var hx := NetProtocol.WORLD_MIN + ((home % NetProtocol.GRID) + 0.5) * NetProtocol.CHUNK_SIZE
		var hz := NetProtocol.WORLD_MIN + ((home / NetProtocol.GRID) + 0.5) * NetProtocol.CHUNK_SIZE
		var tether := traffic.tuning.tether_m - 60.0
		if (q.x - hx) * (q.x - hx) + (q.z - hz) * (q.z - hz) > tether * tether:
			return false
	graph.near_edge = e
	graph.near_s = s
	return true


# Sim-side rider / vehicle contact and near-miss detection (dedicated server).
func _detect_contacts() -> void:
	var buf := _near_buf
	for i: int in ctx.player_count():
		var pid := ctx.player_ids()[i]
		var pos := ctx.player_position_at(i)
		var vel := ctx.player_velocity_at(i)
		var speed := vel.length()
		if speed < 0.5:
			continue
		var fwd := vel / speed
		buf.clear()
		var n := ctx.agents_near_into(buf, pos, 9.0, VEHICLE_MASK)
		for k: int in n:
			var a: NpcAgent = buf[k]
			if absf(a.gy - pos.y) > NpcContact.MAX_DY or NpcWorld.is_idle_slot(a.type, a.state):
				continue
			var c := NpcContact.bike_clearance(pos, fwd, a.gx, a.gz, a.yaw, a.type)
			if c > 3.0:
				continue
			var key := pid * 65536 + a.id
			var rec: Array = _contact.get(key, [])
			if rec.is_empty():
				rec = [c, 0.0, c]
				_contact[key] = rec
			var avx := -sin(a.yaw) * a.speed
			var avz := -cos(a.yaw) * a.speed
			var rel := Vector2(vel.x - avx, vel.z - avz).length()
			if _time_s >= float(rec[1]):
				if c <= 0.0:
					rec[1] = _time_s + 1.5
					_event.clear()
					_event[&"with"] = NpcContact.event_class(a.type)
					_event[&"impact"] = rel
					_event["npc_id"] = a.id
					report_event(&"collision", pid, pos, _event.duplicate())
				elif c > float(rec[0]) + 0.02 and float(rec[2]) < 1.5 and speed >= 8.0 and rel >= 4.0:
					# Closest approach is over: a pass inside 1.5 m at speed.
					rec[1] = _time_s + 4.0
					_event.clear()
					_event["speed"] = speed
					_event["distance"] = float(rec[2])
					report_event(&"near_miss", pid, pos, _event.duplicate())
					rec[2] = 99.0
			rec[2] = minf(float(rec[2]), c) if c < float(rec[0]) + 0.02 else float(rec[2])
			rec[0] = c
	if tick_count % 300 == 0 and _contact.size() > 64:
		_contact.clear()


# ------------------------------------------------------------- inspection ---

## Awake agents that are actually out in the world, by NPC type (index =
## NetProtocol.NPC_*; dormant traffic slots and ABSENT pedestrians excluded).
func counts_into(out: PackedInt32Array) -> void:
	out.resize(NetProtocol.NPC_TYPE_COUNT)
	out.fill(0)
	for a: NpcAgent in world.awake:
		if a.type < NetProtocol.NPC_TYPE_COUNT and not NpcWorld.is_idle_slot(a.type, a.state):
			out[a.type] += 1


## { mean_us, p99_us, max_us, samples } over the last STAT_WINDOW ticks.
func tick_stats() -> Dictionary:
	var n := mini(_stat_n, STAT_WINDOW)
	if n == 0:
		return {"mean_us": 0.0, "p99_us": 0, "max_us": 0, "samples": 0}
	var s := _stat.slice(0, n)
	s.sort()
	var sum := 0
	for v: int in s:
		sum += v
	return {"mean_us": float(sum) / n, "p99_us": s[mini(n - 1, int(n * 0.99))], "max_us": s[n - 1], "samples": n}


func tick_stats_reset() -> void:
	_stat_n = 0


## Deterministic digest of every awake agent's record (tests).
func state_hash() -> int:
	var h := 0
	var ids: Array = []
	for a: NpcAgent in world.awake:
		ids.append(a.id)
	ids.sort()
	for id: int in ids:
		h = hash([h, id, world.agents[id].record])
	return h

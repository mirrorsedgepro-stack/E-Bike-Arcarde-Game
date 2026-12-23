class_name NpcWorld
extends RefCounted
## Host for headless NPC agents (the AI itself is Phase 3: see NpcAgent).
##
## * Agents exist only in ACTIVE chunks (the union of the players' 3x3
##   bubbles, handed in by set_active_chunks()). When a chunk drops out it
##   lingers for `deactivate_linger_s`, then its agents HIBERNATE (no ticks,
##   not replicated, state kept); after `hibernate_keep_s` they are despawned
##   back into a per-type pool.
## * Budgets: `per_chunk_cap` agents per chunk, `global_cap` awake agents in
##   total; chunks are filled in the priority order of set_active_chunks()
##   (players' own chunks first).
## * Ids are deterministic: 256 + chunk_index * 32 + slot, and each agent is
##   spawned from an RNG seeded by (world_seed, chunk, slot), so the server
##   and an out-of-process agent worker derive the same population.
## * The same class runs in three roles:
##     server, in-process   - register types, tick(), replicate `awake`
##     agent worker process - same, driven by MSG_AGENT_CHUNKS, uploads batches
##     server, agent mode   - no types; ingest_record() fills it with puppets

enum ChunkState { NONE, ACTIVE, LINGER, HIBERNATED }

var world_seed := 1
var per_chunk_cap := 14:
	set(v):
		per_chunk_cap = clampi(v, 0, NetProtocol.NPC_SLOTS_PER_CHUNK)
var global_cap := 240
var deactivate_linger_s := 3.0
var hibernate_keep_s := 30.0
var keyframe_ticks := 30           ## unchanged agents are re-sent every this many ticks
var puppet_timeout_ms := 4000

## Optional: awake agents are mirrored into this spatial hash.
var interest: InterestManager
## Context for agent AI (set by the host each tick; read-only for agents).
var players: Array = []            ## of objects/dicts with id, gx, gy, gz, speed
var pursuit: PursuitState
var world_state: WorldState
## Shared WorldContext of the AI directors (set by WorldSim; null with the demo population).
var ctx: RefCounted
var now_ms := 0

var tick_count := 0
var agents: Dictionary = {}        ## id -> NpcAgent (alive: awake or hibernated)
var awake: Array[NpcAgent] = []
var stats_spawned := 0
var stats_despawned := 0
var stats_hibernated := 0
var stats_woken := 0
## Ids that stopped being replicated since the host last cleared this.
var gone_ids := PackedInt32Array()

var _types: Array[Dictionary] = []     ## { type, factory: Callable, count }
var _pool: Dictionary = {}             ## type -> Array[NpcAgent]
var _chunk_state := PackedByteArray()
var _chunk_timer := PackedFloat32Array()
var _desired := PackedInt32Array()
var _desired_set: Dictionary = {}
var _refill_timer := 0.0
var _rng := RandomNumberGenerator.new()


func _init() -> void:
	_chunk_state.resize(256)
	_chunk_timer.resize(256)


## Registers an agent type: `count` of them are spawned per active chunk
## (subject to the caps). `factory` returns a fresh NpcAgent subclass.
func register_type(type: int, factory: Callable, count: int) -> void:
	_types.append({"type": type, "factory": factory, "count": count})


func awake_count() -> int:
	return awake.size()


func hibernated_count() -> int:
	return agents.size() - awake.size()


func chunk_state(chunk: int) -> ChunkState:
	return _chunk_state[chunk] as ChunkState


func get_agent(id: int) -> NpcAgent:
	return agents.get(id)


static func npc_id(chunk: int, slot: int) -> int:
	return NetProtocol.ID_NPC_FIRST + chunk * NetProtocol.NPC_SLOTS_PER_CHUNK + slot


# ----------------------------------------------------------- activation -----

## `chunks` in priority order (InterestManager.active_chunks()).
func set_active_chunks(chunks: PackedInt32Array) -> void:
	_desired = chunks.duplicate()
	_desired_set.clear()
	for c: int in chunks:
		_desired_set[c] = true
	for c: int in 256:
		if _chunk_state[c] == ChunkState.ACTIVE and not _desired_set.has(c):
			_chunk_state[c] = ChunkState.LINGER
			_chunk_timer[c] = deactivate_linger_s
	_fill()


func _fill() -> void:
	for c: int in _desired:
		var st := _chunk_state[c]
		if st == ChunkState.LINGER:
			_chunk_state[c] = ChunkState.ACTIVE
		elif st == ChunkState.HIBERNATED or st == ChunkState.NONE:
			_chunk_state[c] = ChunkState.ACTIVE
		_populate(c)


# Wakes or spawns the agents of an active chunk, within the caps.
func _populate(chunk: int) -> void:
	if _types.is_empty():
		return
	var slot := 0
	for t: Dictionary in _types:
		for k: int in int(t.count):
			if slot >= per_chunk_cap:
				return
			var id := npc_id(chunk, slot)
			var a: NpcAgent = agents.get(id)
			if a == null:
				if awake.size() >= global_cap:
					return
				a = _take(t)
				a.id = id
				a.type = t.type
				a.home_chunk = chunk
				a.slot = slot
				a.owner = 0
				a.alive = true
				a.flags = 0
				a.state = 0
				_rng.seed = hash([world_seed, chunk, slot])
				a._spawn(self, _rng)
				agents[id] = a
				stats_spawned += 1
				_set_awake(a, true)
			elif not a.awake:
				if awake.size() >= global_cap:
					return
				a.hibernated_s = _sleep_clock - a.sleep_from
				a._wake(a.hibernated_s)
				stats_woken += 1
				_set_awake(a, true)
			slot += 1


var _sleep_clock := 0.0


func _take(t: Dictionary) -> NpcAgent:
	var pool: Array = _pool.get(t.type, [])
	if not pool.is_empty():
		return pool.pop_back()
	return (t.factory as Callable).call()


func _set_awake(a: NpcAgent, on: bool) -> void:
	if a.awake == on:
		return
	a.awake = on
	if on:
		a.hibernated_s = 0.0
		awake.append(a)
		a.encode()
		a.changed_tick = tick_count + 1
		a.sample_ms = now_ms
		if interest != null:
			interest.set_entity(a.id, a.gx, a.gz)
	else:
		a.sleep_from = _sleep_clock
		awake.erase(a)
		gone_ids.append(a.id)
		if interest != null:
			interest.remove_entity(a.id)


func _hibernate_chunk(chunk: int) -> void:
	for slot: int in NetProtocol.NPC_SLOTS_PER_CHUNK:
		var a: NpcAgent = agents.get(npc_id(chunk, slot))
		if a != null and a.awake and a.owner == 0 and not a.roaming:
			a._hibernate()
			_set_awake(a, false)
			stats_hibernated += 1


func _despawn_chunk(chunk: int) -> void:
	for slot: int in NetProtocol.NPC_SLOTS_PER_CHUNK:
		var id := npc_id(chunk, slot)
		var a: NpcAgent = agents.get(id)
		if a != null and a.owner == 0 and not a.roaming:
			_despawn(a)


# ------------------------------------------------------- roaming agents -----

## Adds an agent that is not owned by its home chunk (police units cross
## chunk borders): it is ticked and replicated like any awake agent but never
## hibernated, despawned or pooled with the chunk. `a.id` must be a free id
## in a slot at or above `per_chunk_cap`. Remove it with remove_roaming().
func add_roaming(a: NpcAgent) -> void:
	a.roaming = true
	agents[a.id] = a
	a.awake = true
	a.hibernated_s = 0.0
	awake.append(a)
	a.encode()
	a.changed_tick = tick_count + 1
	a.sample_ms = now_ms
	if interest != null:
		interest.set_entity(a.id, a.gx, a.gz)


func remove_roaming(a: NpcAgent) -> void:
	if agents.get(a.id) != a:
		return
	agents.erase(a.id)
	if a.awake:
		awake.erase(a)
		gone_ids.append(a.id)
		if interest != null:
			interest.remove_entity(a.id)
	a.awake = false
	a.roaming = false


func _despawn(a: NpcAgent) -> void:
	if a.awake:
		_set_awake(a, false)
	a._despawn()
	a.alive = false
	agents.erase(a.id)
	stats_despawned += 1
	if a.owner == 0:
		if not _pool.has(a.type):
			_pool[a.type] = []
		(_pool[a.type] as Array).append(a)


# ------------------------------------------------------------------ tick ----

## Advances chunk timers and every awake local agent. Call at the NPC rate.
## `part` spreads one NPC tick over two host ticks (the dedicated server at
## tick_hz >= 2 x npc_hz): 0 = the bookkeeping and the agents with an even
## id, 1 = the agents with an odd id (same `tick_count`, same `dt`: every
## agent still steps once per NPC tick, the odd half one host tick later).
## -1 (default) = everything in one call.
func tick(dt: float, p_now_ms: int, part: int = -1) -> void:
	now_ms = p_now_ms
	if part == 1:
		_tick_agents(dt, p_now_ms, 1)
		_drop_stale_puppets(p_now_ms)
		return
	tick_count += 1
	for c: int in 256:
		var st := _chunk_state[c]
		if st == ChunkState.LINGER:
			_chunk_timer[c] -= dt
			if _chunk_timer[c] <= 0.0:
				_hibernate_chunk(c)
				_chunk_state[c] = ChunkState.HIBERNATED
				_chunk_timer[c] = hibernate_keep_s
		elif st == ChunkState.HIBERNATED:
			_chunk_timer[c] -= dt
			if _chunk_timer[c] <= 0.0:
				_despawn_chunk(c)
				_chunk_state[c] = ChunkState.NONE
	# Chunks left short by the global cap are topped up once capacity frees.
	_refill_timer -= dt
	if _refill_timer <= 0.0:
		_refill_timer = 1.0
		if not _types.is_empty() and awake.size() < global_cap:
			_fill()
	# Sleep time is the difference of this clock (NpcAgent.sleep_from), not a
	# per-tick walk over every hibernated agent (0.3 ms with eight bubbles).
	_sleep_clock += dt
	_tick_agents(dt, p_now_ms, part)
	if part < 0:
		_drop_stale_puppets(p_now_ms)


func _tick_agents(dt: float, p_now_ms: int, part: int) -> void:
	var t := tick_count
	for a: NpcAgent in awake:
		if a.owner != 0 or (part >= 0 and (a.id & 1) != part):
			continue
		# Idle slots (dormant traffic, ABSENT pedestrians) only run timers:
		# every 8th tick with the summed dt is enough (staggered by id).
		var ty := a.type
		if (ty <= NetProtocol.NPC_BUS and a.state == 255) or (ty == NetProtocol.NPC_PEDESTRIAN and (a.state & 0x0F) == 15):
			if ((t + a.id) & 7) != 0:
				continue
			a._tick(dt * 8.0, self)
		else:
			a._tick(dt, self)
		if a.encode():
			a.changed_tick = t
			a.sample_ms = p_now_ms
			if interest != null:
				interest.set_entity(a.id, a.gx, a.gz)


# Puppet housekeeping (server in agent mode): drop silent puppets.
func _drop_stale_puppets(p_now_ms: int) -> void:
	if not _types.is_empty():
		return
	var stale: Array[NpcAgent] = []
	for a: NpcAgent in awake:
		if a.owner != 0 and NetCodec.time_diff(p_now_ms, a.sample_ms) > puppet_timeout_ms:
			stale.append(a)
	for a: NpcAgent in stale:
		_despawn(a)


## True when `a` must be included in a batch built at the current tick.
## Idle slots (dormant traffic, ABSENT pedestrians) send their change once and
## no keyframes: clients do not draw them (docs/TRAFFIC.md, docs/PEDESTRIANS.md).
func due(a: NpcAgent) -> bool:
	if a.changed_tick >= tick_count:
		return true
	if is_idle_slot(a.record[2] & NetProtocol.NPC_TYPE_MASK, a.record[18]):
		return false
	return ((tick_count + a.id) % keyframe_ticks) == 0


## Dormant traffic slot (state 255) or pedestrian that is "indoors" (state
## nibble 15): alive on the host, never drawn by a client.
static func is_idle_slot(type: int, state: int) -> bool:
	if type <= NetProtocol.NPC_BUS:
		return state == 255
	return type == NetProtocol.NPC_PEDESTRIAN and (state & 0x0F) == 15


# ------------------------------------------------- puppets (agent mode) -----

## Server side of the loopback-agent path: stores one record received from an
## agent client. Returns false when the id is out of range or owned by
## someone else.
func ingest_record(buf: PackedByteArray, off: int, p_owner: int, time_ms: int) -> bool:
	var id := buf.decode_u16(off)
	if not NetProtocol.is_npc_id(id):
		return false
	var a: NpcAgent = agents.get(id)
	if a == null:
		if agents.size() >= global_cap * 2:
			return false
		a = NpcAgent.new()
		a.id = id
		a.owner = p_owner
		a.alive = true
		a.home_chunk = (id - NetProtocol.ID_NPC_FIRST) >> 5
		agents[id] = a
		stats_spawned += 1
	elif a.owner != p_owner:
		return false
	var changed := false
	for i: int in NetProtocol.NPC_RECORD_SIZE:
		var v := buf.decode_u8(off + i)
		if a.record[i] != v:
			a.record[i] = v
			changed = true
	a.sample_ms = time_ms
	a.type = buf.decode_u8(off + 2) & NetProtocol.NPC_TYPE_MASK
	a.gx = NetCodec.npc_record_gx(buf, off)
	a.gz = NetCodec.npc_record_gz(buf, off)
	if not a.awake:
		a.awake = true
		awake.append(a)
		changed = true
	if changed:
		a.changed_tick = tick_count + 1
		if interest != null:
			interest.set_entity(id, a.gx, a.gz)
	return true


func remove_puppet(id: int, p_owner: int) -> void:
	var a: NpcAgent = agents.get(id)
	if a != null and a.owner == p_owner and p_owner != 0:
		_despawn(a)


func remove_owner(p_owner: int) -> void:
	var mine: Array[NpcAgent] = []
	for a: NpcAgent in agents.values():
		if a.owner == p_owner:
			mine.append(a)
	for a: NpcAgent in mine:
		_despawn(a)

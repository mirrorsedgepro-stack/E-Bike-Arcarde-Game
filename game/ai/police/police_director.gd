class_name PoliceDirector
extends RefCounted
## Owner of everything police on a world host: the HeatSystem, one
## PursuitCoordinator per pursuit group and the pool of police agents
## (ambient patrols, pursuit units, roadblock cars).
##
##   var police := PoliceDirector.new()
##   police.setup(ctx, pursuit_state, world_seed)
##   police.attach_world(npc_world)          # optional: replicate through NpcWorld
##   police.add_safehouse(pos, radius)
##   each NPC tick:  police.tick(dt, now_ms)   # BEFORE npc_world.tick()
##
## Police units ROAM across chunks, which the per-chunk slot model of NpcWorld
## does not cover, so they are not registered with register_type(). Instead
## the director inserts them as roaming agents: ids come from the reserved
## slots ROAM_SLOT_FIRST..31 of the chunk a unit spawns in; when that home
## chunk drops out of every player's bubble the unit is re-homed (new id in
## its current chunk, NF_TELEPORT for one record) or, if it is itself outside
## every bubble, despawned. See docs/POLICE.md "NpcWorld integration" for the
## small NpcWorld patch that would make the re-homing unnecessary.

const ROAM_SLOT_FIRST := 24
const SPAWN_TRIES := 14

var tuning: PoliceTuning
var heat: HeatSystem
var ctx: WorldContext
var graph: RoadGraph
var pursuit: PursuitState
var world: NpcWorld
var units: Array = []                  ## PoliceUnit, shared with HeatSystem
var coordinators: Dictionary = {}      ## group id -> PursuitCoordinator
var world_seed := 1
## First slot of every chunk the roaming units take their ids from (the slots
## below belong to chunk-seeded agents). Set before attach_world(); the
## default is ROAM_SLOT_FIRST, a map with its own slot split passes its own.
var roam_slot_first := ROAM_SLOT_FIRST

# statistics
var stat_paths := 0
var stat_spawned := 0
var stat_despawned := 0
var stat_rehomed := 0
var usec_heat := 0
var usec_coord := 0
var usec_units := 0
var usec_paths := 0                 ## part of usec_units (or of NpcWorld's tick) spent in find_path
var path_tick := -1                 ## HeatSystem tick of the last path search (one per tick)

var _coord_list: Array[PursuitCoordinator] = []
var _pool: Dictionary = {}             ## kind -> Array[PoliceUnit]
var _used_ids: Dictionary = {}
var _spawn_seq := 0
var _rng := RandomNumberGenerator.new()
var _maint_t := 0.0
var _siren_data := {"id": 0, "speed": 0.0}
var _can_report := false
var _sp_edge := -1
var _sp_s := 0.0


func setup(p_ctx: WorldContext, p_pursuit: PursuitState, p_seed: int = 1, p_tuning: PoliceTuning = null) -> void:
	ctx = p_ctx
	graph = ctx.graph
	pursuit = p_pursuit
	world_seed = p_seed
	tuning = p_tuning if p_tuning != null else PoliceTuning.new()
	heat = HeatSystem.new()
	heat.setup(ctx, pursuit, tuning, p_seed)
	heat.units = units
	_can_report = true
	pursuit.group_changed.connect(_on_group_changed)
	pursuit.group_closed.connect(_on_group_closed)


## Replicate the units through `w` (they are ticked by NpcWorld.tick()).
func attach_world(w: NpcWorld) -> void:
	world = w
	if w != null:
		w.per_chunk_cap = mini(w.per_chunk_cap, roam_slot_first)
		for u: PoliceUnit in units:
			_host_add(u)


func add_safehouse(pos: Vector3, radius: float) -> void:
	heat.add_safehouse(pos, radius)


func get_unit(id: int) -> PoliceUnit:
	for u: PoliceUnit in units:
		if u.id == id:
			return u
	return null


func coordinator_of(group_id: int) -> PursuitCoordinator:
	return coordinators.get(group_id)


func count_kind(kind: int) -> int:
	var n := 0
	for u: PoliceUnit in units:
		if u.kind == kind:
			n += 1
	return n


# -------------------------------------------------------------------- tick ---

func tick(dt: float, now_ms: int) -> void:
	var t0 := Time.get_ticks_usec()
	heat.tick(dt, now_ms)
	var t1 := Time.get_ticks_usec()
	for c: PursuitCoordinator in _coord_list:
		c.tick(dt)
	_maint_t -= dt
	if _maint_t <= 0.0:
		_maint_t = 1.0
		_maintain()
	var t2 := Time.get_ticks_usec()
	if world == null:
		for u: PoliceUnit in units:
			u._tick(dt, null)
	usec_heat += t1 - t0
	usec_coord += t2 - t1
	usec_units += Time.get_ticks_usec() - t2


func siren_ping(u: PoliceUnit) -> void:
	if _can_report:
		_siren_data["id"] = u.id
		_siren_data["speed"] = u.v
		ctx.report_event(&"siren", u.pos, _siren_data)


# ----------------------------------------------------------------- groups ----

func _on_group_changed(gid: int) -> void:
	if coordinators.has(gid) or pursuit.get_group(gid) == null:
		return
	var c := PursuitCoordinator.new()
	c.setup(gid, self)
	coordinators[gid] = c
	_coord_list.append(c)


func _on_group_closed(gid: int) -> void:
	var c: PursuitCoordinator = coordinators.get(gid)
	if c == null:
		return
	coordinators.erase(gid)
	_coord_list.erase(c)
	# A merge moved the unit ids into the surviving group: follow them.
	for u: PoliceUnit in c.units:
		var moved := false
		for g: PursuitState.Group in pursuit.get_groups():
			if g.units.has(u.id):
				_on_group_changed(g.id)
				(coordinators[g.id] as PursuitCoordinator).adopt(u)
				moved = true
				break
		if not moved:
			heat.notify_release(gid, u)
			release(u)
	c.close()


# ---------------------------------------------------------------- dispatch ---

## A unit of `kind` for a pursuit around `focus`: commandeers a free one that
## is close enough, otherwise spawns one out of sight. Null when at the cap.
func dispatch(kind: int, focus: Vector3) -> PoliceUnit:
	var best: PoliceUnit = null
	var best_d := 600.0
	for u: PoliceUnit in units:
		if u.kind != kind or u.group_id != 0 or not u.on_duty:
			continue
		if u.order != PoliceUnit.Order.PATROL and u.order != PoliceUnit.Order.RETURN:
			continue
		if kind == PoliceUnit.Kind.HELI:
			continue
		var d := u.dist_to(focus)
		if d < best_d:
			best_d = d
			best = u
	if best != null:
		best.reset_orders()
		return best
	if units.size() >= tuning.max_units:
		return null
	if kind == PoliceUnit.Kind.HELI:
		_seed_spawn()
		var ang := _rng.randf() * TAU
		var alt := tuning.by_heat_f(tuning.heli_altitude_m, 4)
		var hp := Vector3(focus.x + cos(ang) * tuning.heli_spawn_dist_m, focus.y + alt,
				focus.z + sin(ang) * tuning.heli_spawn_dist_m)
		if not can_host(hp):
			return null
		var h := _make(kind) as PoliceHelicopter
		h.reset_orders()
		h.start(hp, focus, tuning.heli_fuel_s)
		_activate(h)
		return h
	if not _pick_spawn(focus, tuning.spawn_min_dist_m, tuning.spawn_max_dist_m):
		return null
	if not can_host(graph.sample(_sp_edge, _sp_s)):
		return null
	return spawn_unit(kind, _sp_edge, _sp_s, true)


## With an NpcWorld attached, units only exist in ACTIVE chunks (the world
## would not tick, replicate or hibernate them anywhere else).
func can_host(p: Vector3) -> bool:
	return world == null or world.chunk_state(NetProtocol.chunk_index_of(p.x, p.z)) == NpcWorld.ChunkState.ACTIVE


## Low level: a unit of `kind` on lane `e` at `at` (tests, scripted scenes).
func spawn_unit(kind: int, e: int, at: float, rolling: bool = false) -> PoliceUnit:
	var u := _make(kind)
	u.reset_orders()
	u.place(e, at)
	if rolling:
		u.v = minf(graph.edge_speed_limit(e), u.max_speed)
	_activate(u)
	return u


func spawn_roadblock_car(p: Vector3, dir: Vector3) -> PoliceUnit:
	if units.size() >= tuning.max_units + tuning.roadblock_max_cars or not can_host(p):
		return null
	var u := _make(PoliceUnit.Kind.ROADBLOCK)
	u.reset_orders()
	u.order = PoliceUnit.Order.STATIC
	u.lights = true
	u.place_free(p, dir)
	_activate(u)
	return u


## Hands a unit back after a pursuit: it drives off lawfully and is despawned
## once far away and out of sight, or becomes an ambient patrol.
func release(u: PoliceUnit) -> void:
	if u.kind == PoliceUnit.Kind.ROADBLOCK:
		despawn(u)
		return
	u.order_return()


func despawn(u: PoliceUnit) -> void:
	if not units.has(u):
		return
	units.erase(u)
	_host_remove(u)
	u.on_duty = false
	u.seen_tick.clear()
	stat_despawned += 1
	if not _pool.has(u.kind):
		_pool[u.kind] = []
	(_pool[u.kind] as Array).append(u)


func _make(kind: int) -> PoliceUnit:
	var pool: Array = _pool.get(kind, [])
	var u: PoliceUnit
	if not pool.is_empty():
		u = pool.pop_back()
	else:
		match kind:
			PoliceUnit.Kind.PATROL: u = PolicePatrolCar.new()
			PoliceUnit.Kind.HWP: u = PoliceInterceptor.new()
			PoliceUnit.Kind.BIKE: u = PoliceTrailBike.new()
			PoliceUnit.Kind.HELI: u = PoliceHelicopter.new()
			_: u = PoliceRoadblock.new()
		u.configure(kind, self)
	_spawn_seq += 1
	u.rng.seed = hash([world_seed, 0x554E4954, _spawn_seq])
	u.flags = 0
	u.pitch = 0.0
	u.roll = 0.0
	u.steer = 0.0
	return u


func _activate(u: PoliceUnit) -> void:
	u.on_duty = true
	u.released_s = 0.0
	u.spawn_tick = heat.tick_count
	u._wait_t = 0.0
	u._write()
	units.append(u)
	_host_add(u)
	stat_spawned += 1


func _seed_spawn() -> void:
	_spawn_seq += 1
	_rng.seed = hash([world_seed, 0x5350574E, _spawn_seq])


# A car lane `rmin`..`rmax` from `center`, away from every player and, when
# possible, out of their sight. Deterministic (seeded by the spawn counter).
# Candidates are drawn from the chunk lane lists, so no spatial query is
# needed. Result in _sp_edge / _sp_s.
func _pick_spawn(center: Vector3, rmin: float, rmax: float) -> bool:
	_seed_spawn()
	var g := graph
	var eye := Vector3(0.0, tuning.eye_height_m, 0.0)
	var fallback := -1
	var fallback_s := 0.0
	var fallback_d := 0.0
	var recs := heat.players()
	var mid := (rmin + rmax) * 0.5
	for attempt: int in SPAWN_TRIES:
		# Lane list of the chunk under a random point of the ring.
		var ang := _rng.randf() * TAU
		var list := g.edges_in_chunk(RoadGraph.chunk_of(center.x + cos(ang) * mid, center.z + sin(ang) * mid), RoadGraph.MASK_ALL)
		var n := list.size()
		if n == 0:
			continue
		for pick: int in 48:
			var e := list[_rng.randi() % n]
			var fl := g.edge_flags(e)
			if g.edge_kind(e) != RoadGraph.KIND_ROAD or (fl & RoadGraph.EF_CAR_OK) == 0 \
					or (fl & (RoadGraph.EF_JUNCTION | RoadGraph.EF_TUNNEL | RoadGraph.EF_DEAD_END)) != 0:
				continue
			var at := _rng.randf() * g.edge_length(e)
			var sp := g.sample(e, at)
			var dc := Vector2(sp.x - center.x, sp.z - center.z).length()
			if dc < rmin or dc > rmax:
				continue
			var nearest := 1e9
			var visible := false
			for r: HeatSystem.PlayerRec in recs:
				var d := Vector2(sp.x - r.pos.x, sp.z - r.pos.z).length()
				nearest = minf(nearest, d)
				if d < 300.0 and ctx.line_of_sight(r.pos + eye, sp + eye):
					visible = true
			if nearest < rmin * 0.9:
				continue
			var crowded := false
			for u: PoliceUnit in units:
				if u.dist_to(sp) < 25.0:
					crowded = true
					break
			if crowded:
				continue
			if not visible:
				_sp_edge = e
				_sp_s = at
				return true
			if nearest > fallback_d:
				fallback_d = nearest
				fallback = e
				fallback_s = at
	if fallback >= 0:
		_sp_edge = fallback
		_sp_s = fallback_s
		return true
	return false


# -------------------------------------------------------------- maintenance ---

func _maintain() -> void:
	var t := tuning
	var recs := heat.players()
	var eye := Vector3(0.0, t.eye_height_m, 0.0)
	# Released units leave; stranded or far-away ambient patrols are recycled.
	for i: int in range(units.size() - 1, -1, -1):
		var u: PoliceUnit = units[i]
		if u.group_id != 0 or u.kind == PoliceUnit.Kind.ROADBLOCK:
			continue
		if u.kind == PoliceUnit.Kind.HELI:
			if (u as PoliceHelicopter).gone or u.released_s > t.release_timeout_s:
				despawn(u)
			elif (u as PoliceHelicopter).mode != PoliceHelicopter.Mode.LEAVE:
				u.order = PoliceUnit.Order.RETURN
			continue
		var nearest := 1e9
		var visible := false
		for r: HeatSystem.PlayerRec in recs:
			var d := u.dist_to(r.pos)
			nearest = minf(nearest, d)
			if d < 250.0 and ctx.line_of_sight(r.pos + eye, u.pos + eye):
				visible = true
		if u.order == PoliceUnit.Order.RETURN:
			if u.kind == PoliceUnit.Kind.PATROL and nearest < t.ambient_despawn_dist_m \
					and _ambient_near_count() < t.ambient_per_player * maxi(recs.size(), 1):
				u.order_patrol()
			elif (nearest > t.release_despawn_dist_m and not visible) or u.released_s > t.release_timeout_s * 2.0 \
					or (u.released_s > t.release_timeout_s and not visible):
				despawn(u)
		elif nearest > t.ambient_despawn_dist_m or (u._wait_t > 6.0 and not visible):
			despawn(u)
	# Ambient patrols around each player.
	for r: HeatSystem.PlayerRec in recs:
		if units.size() >= t.max_units - 2:
			break
		var have := 0
		for u: PoliceUnit in units:
			if u.kind == PoliceUnit.Kind.PATROL and u.group_id == 0 and u.order == PoliceUnit.Order.PATROL \
					and u.dist_to(r.pos) < t.ambient_despawn_dist_m:
				have += 1
		if have < t.ambient_per_player and _pick_spawn(r.pos, t.ambient_min_dist_m, t.ambient_max_dist_m):
			var u2 := spawn_unit(PoliceUnit.Kind.PATROL, _sp_edge, _sp_s, true)
			u2.order_patrol()
	if world != null:
		_check_homes()


func _ambient_near_count() -> int:
	var n := 0
	for u: PoliceUnit in units:
		if u.kind == PoliceUnit.Kind.PATROL and u.group_id == 0 and u.order == PoliceUnit.Order.PATROL:
			n += 1
	return n


# ------------------------------------------------------ NpcWorld integration ---

func _alloc_id(chunk: int) -> int:
	var cx := chunk % NetProtocol.GRID
	var cz := chunk / NetProtocol.GRID
	for ring: int in 3:
		for dz: int in range(-ring, ring + 1):
			for dx: int in range(-ring, ring + 1):
				if maxi(absi(dx), absi(dz)) != ring:
					continue
				var x := cx + dx
				var z := cz + dz
				if x < 0 or z < 0 or x >= NetProtocol.GRID or z >= NetProtocol.GRID:
					continue
				var c := z * NetProtocol.GRID + x
				if world != null and ring > 0 and world.chunk_state(c) != NpcWorld.ChunkState.ACTIVE:
					continue
				for slot: int in range(roam_slot_first, NetProtocol.NPC_SLOTS_PER_CHUNK):
					var id := NpcWorld.npc_id(c, slot)
					if not _used_ids.has(id) and (world == null or not world.agents.has(id)):
						return id
	return 0


func _host_add(u: PoliceUnit) -> void:
	var id := _alloc_id(NetProtocol.chunk_index_of(u.gx, u.gz))
	if id == 0:
		id = NetProtocol.ID_NPC_LAST - _used_ids.size()   # last resort; never seen in practice
	_used_ids[id] = true
	u.id = id
	u.home_chunk = (id - NetProtocol.ID_NPC_FIRST) / NetProtocol.NPC_SLOTS_PER_CHUNK
	u.slot = (id - NetProtocol.ID_NPC_FIRST) % NetProtocol.NPC_SLOTS_PER_CHUNK
	u.owner = 0
	u.alive = true
	if world == null:
		u.awake = true
		return
	if world.has_method(&"add_roaming"):
		world.call(&"add_roaming", u)
		return
	# Fallback on the public fields of NpcWorld (no roaming API yet).
	world.agents[id] = u
	u.awake = true
	u.hibernated_s = 0.0
	world.awake.append(u)
	u.encode()
	u.changed_tick = world.tick_count + 1
	u.sample_ms = world.now_ms
	if world.interest != null:
		world.interest.set_entity(id, u.gx, u.gz)


func _host_remove(u: PoliceUnit) -> void:
	_used_ids.erase(u.id)
	if world != null:
		if world.has_method(&"remove_roaming"):
			world.call(&"remove_roaming", u)
		elif world.agents.get(u.id) == u:
			world.agents.erase(u.id)
			if u.awake:
				world.awake.erase(u)
				world.gone_ids.append(u.id)
				if world.interest != null:
					world.interest.remove_entity(u.id)
	u.awake = false
	u.alive = false


# Home chunk left every bubble: re-home the unit, or let it go.
func _check_homes() -> void:
	if world.has_method(&"add_roaming"):
		# Roaming API: ids never change. Only the old rule remains: a unit
		# that is itself outside every player's bubble is given up.
		for i: int in range(units.size() - 1, -1, -1):
			var ru: PoliceUnit = units[i]
			if world.chunk_state(NetProtocol.chunk_index_of(ru.gx, ru.gz)) < NpcWorld.ChunkState.HIBERNATED \
					and world.chunk_state(NetProtocol.chunk_index_of(ru.gx, ru.gz)) != NpcWorld.ChunkState.NONE:
				continue
			var rc: PursuitCoordinator = coordinators.get(ru.group_id)
			if rc != null:
				rc.units.erase(ru)
				pursuit.release_unit(ru.group_id, ru.id)
			ru.on_duty = true
			despawn(ru)
		return
	for i: int in range(units.size() - 1, -1, -1):
		var u: PoliceUnit = units[i]
		var lost: bool = not u.awake or world.agents.get(u.id) != u
		if not lost and world.chunk_state(u.home_chunk) == NpcWorld.ChunkState.ACTIVE:
			continue
		var cur := NetProtocol.chunk_index_of(u.gx, u.gz)
		if world.chunk_state(cur) != NpcWorld.ChunkState.ACTIVE:
			if not lost and world.chunk_state(u.home_chunk) == NpcWorld.ChunkState.LINGER:
				continue       # may still drive into an active chunk before it hibernates
			var c: PursuitCoordinator = coordinators.get(u.group_id)
			if c != null:
				c.units.erase(u)
				pursuit.release_unit(u.group_id, u.id)
			u.on_duty = true
			despawn(u)
			continue
		var old := u.id
		var gid := u.group_id
		_host_remove(u)
		u.on_duty = true
		_host_add(u)
		u.teleport_ticks = 3
		stat_rehomed += 1
		if gid != 0:
			pursuit.release_unit(gid, old)
			pursuit.assign_unit(gid, u.id)

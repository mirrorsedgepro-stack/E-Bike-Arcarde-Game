class_name PedDirector
extends RefCounted
## Owns everything pedestrians share: the world context, tuning, spectator and
## loiter zones, the per-tick player snapshot and the crowd-event ring.
## One director per NpcWorld (server / in-process host / agent worker).
##
##   var peds := PedDirector.new()
##   peds.set_context(ctx)                    # WorldContext (docs/PHASE3_CONTRACTS.md)
##   peds.add_spectator_zone(SpectatorZone.facing_point(poly, track_pt, 12))
##   peds.register(npc_world)                 # after traffic, before police (slot order)
##   ...
##   peds.crowd_reaction(pos, 0.8)            # a stunt happened here
##
## The context and graph are duck-typed (plain RefCounted) on purpose: this
## file must parse and run before / without the traffic stream's classes, and
## optional context methods (crossing_state, line_of_sight ...) are probed once.

const EV_STUNT := 0      ## look / cheer / film
const EV_CRASH := 1      ## flee when strong, look when weak
const EV_SIREN := 2      ## look, do not start crossing
const EVENT_RING := 16
const MAX_PLAYERS := 32

# --- configuration -----------------------------------------------------------
var ctx: RefCounted
var graph: RefCounted
var params := PedParams.street()
## Pedestrian slots per chunk (see docs/PEDESTRIANS.md "Slot budget").
var peds_per_chunk := 14
## At most this share of a chunk's pedestrian slots goes to zones when the
## chunk also has footpaths.
var zone_share := 0.6
var density_scale := 1.0
## Optional `func(chunk: int) -> float` land-use density 0..1 (CBD 1, bush 0).
var density_func := Callable()
## Optional `func(edge: int) -> float` busy-ness weight of a footpath edge.
var busy_func := Callable()
var zone_seed := 1

# --- resolved once from the graph / context ----------------------------------
var kind_footpath := 2
var kind_crossing := 5
var kind_steps := 3
var kinds_are_flags := false
var ped_mask := 0                ## kind mask for nearest_edge / edges_in_chunk / find_path
var ef_ped_ok := 0
var ef_arterial := 0
var ef_signal := 0                ## 0 = the graph has no such flag: fall back to signal_at()
var sig_walk := 0                ## value of SIG_GREEN
var sig_clear := 1               ## value of SIG_AMBER: finish crossing, do not start
var has_crossing_state := false
var has_signal_state := false
var has_agents_near := false
var has_report := false
var has_los := false
var has_height := false
var has_near_into := false
var events_connected := false    ## ctx.event_reported feeds on_world_event()
var _near_buf: Array = []
var scan_mask := (1 << NetProtocol.NPC_TYPE_COUNT) - 1
var vehicle_mask := ((1 << NetProtocol.NPC_TYPE_COUNT) - 1) & ~(1 << NetProtocol.NPC_PEDESTRIAN)

# --- per-tick player snapshot (read by agents; no allocation per tick) -------
var p_count := 0
var p_id := PackedInt32Array()
var p_x := PackedFloat64Array()
var p_y := PackedFloat64Array()
var p_z := PackedFloat64Array()
var p_vx := PackedFloat32Array()
var p_vz := PackedFloat32Array()
var p_stunt := PackedByteArray()     ## 1 = wheelie or airborne right now
var p_footpath := PackedByteArray()

# --- crowd events ------------------------------------------------------------
var ev_seq := 0                      ## number of events ever pushed
var ev_kind := PackedByteArray()
var ev_x := PackedFloat64Array()
var ev_y := PackedFloat64Array()
var ev_z := PackedFloat64Array()
var ev_intensity := PackedFloat32Array()
var ev_pid := PackedInt32Array()

# --- zones -------------------------------------------------------------------
var zones: Array[PedZone] = []
var _zones_by_chunk: Dictionary = {}     ## chunk -> Array[PedZone]

# --- stats -------------------------------------------------------------------
var stat_dodges := 0
var stat_knocked := 0
var stat_reactions := 0
var stat_flees := 0
var time_s := 0.0

var _sync_tick := -1
var _state_div := 0
var _chunk_edges: Dictionary = {}        ## chunk -> PackedInt32Array
var _chunk_cum: Dictionary = {}          ## chunk -> PackedFloat32Array (cumulative weights)


func _init() -> void:
	p_id.resize(MAX_PLAYERS)
	p_x.resize(MAX_PLAYERS)
	p_y.resize(MAX_PLAYERS)
	p_z.resize(MAX_PLAYERS)
	p_vx.resize(MAX_PLAYERS)
	p_vz.resize(MAX_PLAYERS)
	p_stunt.resize(MAX_PLAYERS)
	p_footpath.resize(MAX_PLAYERS)
	ev_kind.resize(EVENT_RING)
	ev_x.resize(EVENT_RING)
	ev_y.resize(EVENT_RING)
	ev_z.resize(EVENT_RING)
	ev_intensity.resize(EVENT_RING)
	ev_pid.resize(EVENT_RING)


# ------------------------------------------------------------------ setup ----

## `context` is a WorldContext (or anything with the same methods).
func set_context(context: RefCounted) -> void:
	if ctx != null and events_connected:
		ctx.disconnect(&"event_reported", on_world_event)
	events_connected = false
	ctx = context
	_chunk_edges.clear()
	_chunk_cum.clear()
	graph = null
	if ctx == null:
		return
	var g: Variant = ctx.get(&"graph")
	if g is RefCounted:
		graph = g
	has_crossing_state = ctx.has_method(&"crossing_state")
	has_signal_state = ctx.has_method(&"signal_state")
	has_agents_near = ctx.has_method(&"agents_near")
	has_report = ctx.has_method(&"report_event")
	has_los = ctx.has_method(&"line_of_sight")
	has_near_into = ctx.has_method(&"agents_near_into")
	sig_walk = int(_constant(ctx, "SIG_GREEN", _constant(graph, "SIG_GREEN", 0)))
	sig_clear = int(_constant(ctx, "SIG_AMBER", _constant(graph, "SIG_AMBER", 1)))
	if ctx.has_signal(&"event_reported"):
		ctx.connect(&"event_reported", on_world_event)
		events_connected = true
	_resolve_graph()


## Use a graph without a context (tests, tools).
func set_graph(g: RefCounted) -> void:
	graph = g
	_chunk_edges.clear()
	_chunk_cum.clear()
	_resolve_graph()


func _resolve_graph() -> void:
	if graph == null:
		return
	var names := ["KIND_ROAD", "KIND_LANEWAY", "KIND_FOOTPATH", "KIND_STEPS", "KIND_TRAIL", "KIND_CROSSING"]
	var flags_like := true
	for i: int in names.size():
		var v := int(_constant(graph, names[i], i))
		if v <= 0 or (v & (v - 1)) != 0:
			flags_like = false
	kinds_are_flags = flags_like
	kind_footpath = int(_constant(graph, "KIND_FOOTPATH", 2))
	kind_steps = int(_constant(graph, "KIND_STEPS", 3))
	kind_crossing = int(_constant(graph, "KIND_CROSSING", 5))
	ped_mask = kind_mask_of(kind_footpath) | kind_mask_of(kind_steps) | kind_mask_of(kind_crossing)
	ef_ped_ok = int(_constant(graph, "EF_PED_OK", 0))
	ef_arterial = int(_constant(graph, "EF_ARTERIAL", 0))
	ef_signal = int(_constant(graph, "EF_SIGNAL", 0))
	has_height = graph.has_method(&"height_at")


func kind_mask_of(kind: int) -> int:
	return kind if kinds_are_flags else (1 << kind)


# Script constant lookup that also walks base scripts and named enums.
static func _constant(obj: Object, name: String, fallback: Variant) -> Variant:
	if obj == null:
		return fallback
	var sc: Script = obj.get_script()
	while sc != null:
		var map := sc.get_script_constant_map()
		if map.has(name):
			return map[name]
		for k: Variant in map:
			var v: Variant = map[k]
			if typeof(v) == TYPE_DICTIONARY and (v as Dictionary).has(name):
				return (v as Dictionary)[name]
		sc = sc.get_base_script()
	return fallback


## Registers `count` pedestrians per active chunk (default `peds_per_chunk`).
## Registration order decides the slot ranges: see docs/PEDESTRIANS.md.
func register(world: NpcWorld, count: int = -1) -> void:
	if count >= 0:
		peds_per_chunk = count
	world.register_type(NetProtocol.NPC_PEDESTRIAN, make_agent, peds_per_chunk)


func make_agent() -> NpcAgent:
	var a := PedAgent.new()
	a.director = self
	return a


# ------------------------------------------------------------------ zones ----

## Track-side spectators. Returns the zone index.
func add_spectator_zone(zone: SpectatorZone) -> int:
	return _add_zone(zone)


## Beach / park loitering: `zone.params` picks the variant (PedParams.beach()).
func add_loiter_zone(zone: PedZone) -> int:
	if zone.params == null:
		zone.params = PedParams.park()
	return _add_zone(zone)


func _add_zone(zone: PedZone) -> int:
	if zone.params == null:
		zone.params = params
	zone.bake(zone_seed)
	zones.append(zone)
	if not _zones_by_chunk.has(zone.chunk):
		_zones_by_chunk[zone.chunk] = []
	(_zones_by_chunk[zone.chunk] as Array).append(zone)
	return zones.size() - 1


func remove_zone(zone: PedZone) -> void:
	zones.erase(zone)
	if _zones_by_chunk.has(zone.chunk):
		(_zones_by_chunk[zone.chunk] as Array).erase(zone)


# ----------------------------------------------------------------- events ----

## A stunt (or anything worth watching) happened at `pos` (global metres).
## `intensity` 0..1 scales the radius, the share of the crowd that reacts and
## how long. `player_id` lets the crowd track the rider instead of the spot.
func crowd_reaction(pos: Vector3, intensity: float, player_id: int = 0) -> void:
	_push_event(EV_STUNT, pos, clampf(intensity, 0.05, 1.0), player_id)


## Generic entry for WorldContext events (`report_event` kinds).
func on_world_event(kind: StringName, pos: Vector3, data: Dictionary = {}) -> void:
	match kind:
		&"stunt":
			var inten := float(data.get("intensity", intensity_from_points(float(data.get("points", 150.0)))))
			crowd_reaction(pos, inten, int(data.get("player_id", 0)))
		&"crash":
			_push_event(EV_CRASH, pos, clampf(float(data.get("intensity", 1.0)), 0.05, 1.0), int(data.get("player_id", 0)))
		&"collision":
			# Our own "pedestrian knocked over" reports only make bystanders look.
			var k: Variant = data.get("kind", &"")
			var weak := k is StringName and (k as StringName) == &"pedestrian" or k is String and (k as String) == "pedestrian"
			var sp := float(data.get("speed", 10.0))
			_push_event(EV_CRASH, pos, 0.3 if weak else clampf(sp / 12.0, 0.4, 1.0), int(data.get("player_id", 0)))
		&"siren":
			_push_event(EV_SIREN, pos, 0.6, 0)


static func intensity_from_points(points: float) -> float:
	return clampf(points / 400.0, 0.15, 1.0)


## Wires a StuntScorer (game/stunts) to the crowd. `where` returns the bike's
## GLOBAL position (Vector3); single-player hosts only - on a dedicated server
## feed `crowd_reaction` from the stunt events the server sees instead.
func connect_scorer(scorer: Object, where: Callable, player_id: int = 0) -> void:
	scorer.connect(&"stunt_scored", func(_id: Variant, points: Variant, _detail: Variant) -> void:
		crowd_reaction(where.call(), intensity_from_points(float(points)), player_id))
	scorer.connect(&"combo_banked", func(_cash: Variant, score: Variant, _mult: Variant) -> void:
		crowd_reaction(where.call(), clampf(float(score) / 1500.0, 0.4, 1.0), player_id))
	scorer.connect(&"combo_lost", func(_score: Variant, reason: Variant) -> void:
		if str(reason) == "crash":
			on_world_event(&"crash", where.call(), {"intensity": 0.5, "player_id": player_id}))


func _push_event(kind: int, pos: Vector3, intensity: float, pid: int) -> void:
	var i := ev_seq % EVENT_RING
	ev_kind[i] = kind
	ev_x[i] = pos.x
	ev_y[i] = pos.y
	ev_z[i] = pos.z
	ev_intensity[i] = intensity
	ev_pid[i] = pid
	ev_seq += 1
	if kind == EV_STUNT:
		for z: PedZone in zones:
			var r := z.radius + 45.0 * intensity
			var dx := pos.x - z.centre.x
			var dz := pos.z - z.centre.y
			if dx * dx + dz * dz < r * r:
				z.excitement = maxf(z.excitement, intensity)


# ------------------------------------------------------------ per tick -------

## Called by every agent at the top of its tick; does the work once per tick.
func sync(world: NpcWorld, dt: float) -> void:
	if world.tick_count == _sync_tick:
		return
	# Agents on a reduced LOD skip ticks, so more than one may have passed.
	if _sync_tick >= 0 and world.tick_count > _sync_tick:
		dt *= world.tick_count - _sync_tick
	_sync_tick = world.tick_count
	time_s += dt
	if ctx == null:
		ensure_context(world)
		if ctx == null:
			p_count = 0
			return
	var ids: PackedInt32Array = ctx.player_ids()
	var n := mini(ids.size(), MAX_PLAYERS)
	_state_div = (_state_div + 1) & 3
	var read_state := _state_div == 0 or n != p_count
	for i: int in n:
		var pid := ids[i]
		var pos: Vector3 = ctx.player_position(pid)
		var vel: Vector3 = ctx.player_velocity(pid)
		if p_id[i] != pid:
			read_state = true
		p_id[i] = pid
		p_x[i] = pos.x
		p_y[i] = pos.y
		p_z[i] = pos.z
		p_vx[i] = vel.x
		p_vz[i] = vel.z
		if read_state:
			var ps: Dictionary = ctx.player_state(pid)
			p_stunt[i] = 1 if (_truthy(ps.get("wheelie")) or _truthy(ps.get("airborne"))) else 0
			p_footpath[i] = 1 if _truthy(ps.get("on_footpath")) else 0
	p_count = n
	if not zones.is_empty():
		var k := exp(-dt / 4.0)
		for z: PedZone in zones:
			z.excitement *= k
			for i: int in n:
				var sp2 := p_vx[i] * p_vx[i] + p_vz[i] * p_vz[i]
				if sp2 < 64.0 and p_stunt[i] == 0:
					continue
				var dx := p_x[i] - z.centre.x
				var dz := p_z[i] - z.centre.y
				var r := z.radius + 30.0
				if dx * dx + dz * dz < r * r:
					var e := clampf(sqrt(sp2) / 28.0, 0.0, 0.7)
					if p_stunt[i] != 0:
						e = maxf(e, 0.75)
					z.excitement = maxf(z.excitement, e)


## Adopts `world.ctx` once the lead has added that property to NpcWorld.
func ensure_context(world: NpcWorld) -> void:
	if ctx != null:
		return
	var c: Variant = world.get(&"ctx")
	if c is RefCounted:
		var g := graph
		set_context(c)
		if graph == null:
			graph = g


static func _truthy(v: Variant) -> bool:
	match typeof(v):
		TYPE_BOOL:
			return v
		TYPE_INT, TYPE_FLOAT:
			return float(v) > 0.0
	return false


## Index into the player snapshot for a player id, or -1.
func player_index(pid: int) -> int:
	for i: int in p_count:
		if p_id[i] == pid:
			return i
	return -1


# --------------------------------------------------------------- density -----

## Share of the day-time street population that is out at `hour` (0..24).
static func time_density(hour: float) -> float:
	var h := fposmod(hour, 24.0)
	if h < 4.0:
		return lerpf(0.2, 0.1, h / 4.0)
	if h < 7.0:
		return lerpf(0.1, 0.6, (h - 4.0) / 3.0)
	if h < 9.0:
		return lerpf(0.6, 1.0, (h - 7.0) / 2.0)
	if h < 18.0:
		return 1.0
	if h < 21.0:
		return lerpf(1.0, 0.6, (h - 18.0) / 3.0)
	return lerpf(0.6, 0.2, (h - 21.0) / 3.0)


## Probability that a street slot of `chunk` is populated right now.
func density(chunk: int) -> float:
	var hour := 12.0
	if ctx != null:
		var t: Variant = ctx.get(&"time_of_day")
		if typeof(t) == TYPE_FLOAT or typeof(t) == TYPE_INT:
			hour = float(t)
	var d := time_density(hour) * density_scale
	if density_func.is_valid():
		d *= float(density_func.call(chunk))
	return clampf(d, 0.0, 1.0)


## Agents near `pos` (type mask: 1 << NetProtocol.NPC_*). The returned array is
## shared scratch when the context offers agents_near_into(): use it at once.
func query_near(pos: Vector3, radius: float, type_mask: int) -> Array:
	if has_near_into:
		_near_buf.clear()
		ctx.agents_near_into(_near_buf, pos, radius, type_mask)
		return _near_buf
	return ctx.agents_near(pos, radius, type_mask)


## Is crossing edge `e` controlled by a pedestrian signal?
func edge_signalled(e: int) -> bool:
	if ef_signal != 0:
		return (int(graph.edge_flags(e)) & ef_signal) != 0
	return int(graph.signal_at(graph.edge_from(e))) >= 0 or int(graph.signal_at(graph.edge_to(e))) >= 0


func is_ped_edge(e: int) -> bool:
	var k: int = graph.edge_kind(e)
	if k != kind_footpath and k != kind_crossing and k != kind_steps:
		return false
	return ef_ped_ok == 0 or (int(graph.edge_flags(e)) & ef_ped_ok) != 0


## Busy-ness weight of a footpath edge (spawn density and wander bias).
func edge_busy(e: int) -> float:
	if busy_func.is_valid():
		return float(busy_func.call(e))
	var w := clampf(float(graph.edge_width(e)) / 2.5, 0.6, 2.0)
	if ef_arterial != 0 and (int(graph.edge_flags(e)) & ef_arterial) != 0:
		w *= 1.5
	return w


func _edges_of(chunk: int) -> PackedInt32Array:
	if _chunk_edges.has(chunk):
		return _chunk_edges[chunk]
	var out := PackedInt32Array()
	var cum := PackedFloat32Array()
	if graph != null:
		var all: PackedInt32Array = graph.edges_in_chunk(chunk, kind_mask_of(kind_footpath) | kind_mask_of(kind_steps))
		var total := 0.0
		for e: int in all:
			if not is_ped_edge(e):
				continue
			var w := float(graph.edge_length(e)) * edge_busy(e)
			if int(graph.edge_kind(e)) == kind_steps:
				w *= 0.3
			if w <= 0.0:
				continue
			total += w
			out.append(e)
			cum.append(total)
	_chunk_edges[chunk] = out
	_chunk_cum[chunk] = cum
	return out


## Forget cached per-chunk edge lists (call after the graph was patched).
func graph_changed() -> void:
	_chunk_edges.clear()
	_chunk_cum.clear()


# -------------------------------------------------------------- placement ----

## Decides what a freshly spawned agent is: zone member, street walker or
## absent. Uses only the agent's own deterministic rng.
func place(a: PedAgent) -> void:
	var edges := _edges_of(a.home_chunk)
	var zs: Array = _zones_by_chunk.get(a.home_chunk, [])
	if not zs.is_empty():
		var in_zones := 0
		for z: PedZone in zs:
			in_zones += z.occupied()
		var limit := peds_per_chunk if edges.is_empty() else ceili(peds_per_chunk * zone_share)
		if in_zones < limit:
			for z: PedZone in zs:
				var spot := z.claim(a.id)
				if spot >= 0:
					a.enter_zone(z, spot)
					return
	if edges.is_empty() or a.rand() >= density(a.home_chunk):
		# No footpaths here (or no graph yet): look again now and then.
		a.enter_absent(a.rand_range(20.0, 80.0))
		return
	place_on_path(a)


## Puts `a` on a random footpath edge of its home chunk (weighted by length
## and busy-ness). False when the chunk has none.
func place_on_path(a: PedAgent) -> bool:
	var edges := _edges_of(a.home_chunk)
	if edges.is_empty():
		return false
	var cum: PackedFloat32Array = _chunk_cum[a.home_chunk]
	var r := a.rand() * cum[cum.size() - 1]
	var lo := 0
	var hi := cum.size() - 1
	while lo < hi:
		var mid := (lo + hi) >> 1
		if cum[mid] < r:
			lo = mid + 1
		else:
			hi = mid
	var e := edges[lo]
	a.enter_path(e, a.rand() * float(graph.edge_length(e)), 1 if a.rand() < 0.5 else -1)
	return true

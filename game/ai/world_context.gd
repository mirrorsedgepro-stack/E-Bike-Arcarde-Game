class_name WorldContext
extends RefCounted
## Read-mostly view of the world for headless agents (traffic, pedestrians,
## police). The host fills it each tick; agents only query it. No scene tree,
## no physics. See docs/PHASE3_CONTRACTS.md and docs/TRAFFIC.md.
##
## Host duties per NPC tick:
##   ctx.world_time_s = <shared world clock, seconds>   (drives the signals)
##   ctx.set_player(id, pos, vel, state)  for every player (remove_player on leave)
##   ctx.sync_agents(npc_world.awake)     (rebuilds the spatial hash)

signal event_reported(kind: StringName, pos: Vector3, data: Dictionary)

const SIG_GREEN := 0
const SIG_AMBER := 1
const SIG_RED := 2

var graph: RoadGraph:
	set(g):
		graph = g
		signals = SignalControllerSet.new(g) if g != null else null
var time_of_day := 12.0      ## hours
var wetness := 0.0           ## 0..1

# --- additions ---------------------------------------------------------------
var world_time_s := 0.0      ## shared world clock in seconds (signals are a pure function of it)
var signals: SignalControllerSet
var agent_hash := SpatialHash.new(32.0)
## Ambient path searches (a car picking a destination, a pedestrian planning a
## stroll) still allowed in the current sim tick. One bounded search costs up
## to ~3 ms, so WorldSim.pre_tick() refills this with a small number and an
## agent that finds it empty simply plans on a later tick. Hosts that never
## refill it (harnesses, unit tests) are not limited.
var path_searches_left := 1 << 30
## Optional host override: func(a: Vector3, b: Vector3) -> bool
var los_override := Callable()
## Recent events (ring, newest last) for consumers that poll instead of
## connecting to event_reported: each { kind, pos, data, time }.
var events: Array[Dictionary] = []
var max_events := 64

var _pid := PackedInt32Array()
var _ppos := PackedVector3Array()
var _pvel := PackedVector3Array()
var _pstate: Array[Dictionary] = []
# line-of-sight occluders: axis-aligned boxes in x/z with a top height
var _occ_rect: Array[Rect2] = []
var _occ_top := PackedFloat32Array()
var _occ_cells: Dictionary = {}       ## cell key -> PackedInt32Array
const _OCC_CELL := 100.0
const _EMPTY_STATE: Dictionary = {}


func _init(p_graph: RoadGraph = null) -> void:
	if p_graph != null:
		graph = p_graph


# ------------------------------------------------------------- players ------

func player_ids() -> PackedInt32Array:
	return _pid


func player_position(id: int) -> Vector3:
	var i := _pid.find(id)
	return _ppos[i] if i >= 0 else Vector3.ZERO


func player_velocity(id: int) -> Vector3:
	var i := _pid.find(id)
	return _pvel[i] if i >= 0 else Vector3.ZERO


## speed, wheelie, airborne, on_footpath, bike_tier, heat, crashed ... (filled by the host)
func player_state(id: int) -> Dictionary:
	var i := _pid.find(id)
	return _pstate[i] if i >= 0 else _EMPTY_STATE


## Index-based access for hot loops (no lookups, no allocation).
func player_count() -> int:
	return _pid.size()


func player_position_at(i: int) -> Vector3:
	return _ppos[i]


func player_velocity_at(i: int) -> Vector3:
	return _pvel[i]


func player_state_at(i: int) -> Dictionary:
	return _pstate[i]


## Host: add or update a player.
func set_player(id: int, pos: Vector3, vel: Vector3, state: Dictionary = _EMPTY_STATE) -> void:
	var i := _pid.find(id)
	if i < 0:
		_pid.append(id)
		_ppos.append(pos)
		_pvel.append(vel)
		_pstate.append(state)
	else:
		_ppos[i] = pos
		_pvel[i] = vel
		if not state.is_empty() or _pstate[i].is_empty():
			_pstate[i] = state


func remove_player(id: int) -> void:
	var i := _pid.find(id)
	if i >= 0:
		_pid.remove_at(i)
		_ppos.remove_at(i)
		_pvel.remove_at(i)
		_pstate.remove_at(i)


func clear_players() -> void:
	_pid.clear()
	_ppos.clear()
	_pvel.clear()
	_pstate.clear()


## Distance (x/z) from `pos` to the nearest player, INF without players.
func nearest_player_distance(pos: Vector3) -> float:
	var best := INF
	for i: int in _ppos.size():
		var dx := _ppos[i].x - pos.x
		var dz := _ppos[i].z - pos.z
		var d := dx * dx + dz * dz
		if d < best:
			best = d
	return sqrt(best)


# -------------------------------------------------------------- agents ------

## Host: rebuild the spatial hash from the awake agents (NpcWorld.awake).
func sync_agents(agents: Array) -> void:
	agent_hash.rebuild(agents)


## NpcAgent refs within `radius` of `pos` whose type bit (1 << NetProtocol.NPC_*)
## is set in `type_mask` (-1 = all). Allocates the result; hot paths use
## agents_near_into().
func agents_near(pos: Vector3, radius: float, type_mask: int) -> Array:
	var out: Array = []
	agent_hash.query(pos.x, pos.z, radius, type_mask, out)
	return out


## Same, appending to a caller-owned array; returns the number appended.
func agents_near_into(out: Array, pos: Vector3, radius: float, type_mask: int) -> int:
	return agent_hash.query(pos.x, pos.z, radius, type_mask, out)


# ------------------------------------------------------------- signals ------

## Vehicle aspect for `approach_edge` (the lane ending at the stop line).
func signal_state(controller: int, approach_edge: int) -> int:
	if signals == null:
		return SIG_GREEN
	return signals.state(controller, approach_edge, world_time_s)


## Seconds until the aspect shown to `approach_edge` changes (INF if uncontrolled).
func signal_time_left(controller: int, approach_edge: int) -> float:
	if signals == null or controller < 0:
		return INF
	var g := graph.signal_group_of(approach_edge)
	if g < 0 or g == SignalControllerSet.GROUP_UNSIGNALISED:
		return INF
	return signals.time_to_change(controller, g, world_time_s)


## Pedestrian aspect of a KIND_CROSSING edge: SIG_GREEN walk, SIG_AMBER
## finish but do not start, SIG_RED wait. Unsignalised crossings: SIG_GREEN.
func crossing_state(crossing_edge: int) -> int:
	if signals == null:
		return SIG_GREEN
	return signals.crossing_state(crossing_edge, world_time_s)


# ------------------------------------------------------- line of sight ------

## Host: register a building footprint (axis-aligned x/z rect, roof height y).
func add_occluder(rect: Rect2, top_y: float) -> void:
	var idx := _occ_rect.size()
	_occ_rect.append(rect)
	_occ_top.append(top_y)
	var x0 := int(floor(rect.position.x / _OCC_CELL))
	var x1 := int(floor(rect.end.x / _OCC_CELL))
	var z0 := int(floor(rect.position.y / _OCC_CELL))
	var z1 := int(floor(rect.end.y / _OCC_CELL))
	for cz: int in range(z0, z1 + 1):
		for cx: int in range(x0, x1 + 1):
			var key := (cz + 32768) * 65536 + cx + 32768
			var l: PackedInt32Array = _occ_cells.get(key, PackedInt32Array())
			l.append(idx)
			_occ_cells[key] = l


func clear_occluders() -> void:
	_occ_rect.clear()
	_occ_top.clear()
	_occ_cells.clear()


## True when nothing blocks the segment a-b. Default: registered building
## footprints (2.5D boxes), no physics. The host may install los_override.
func line_of_sight(a: Vector3, b: Vector3) -> bool:
	if los_override.is_valid():
		return los_override.call(a, b)
	if _occ_rect.is_empty():
		return true
	var a2 := Vector2(a.x, a.z)
	var b2 := Vector2(b.x, b.z)
	var len := a2.distance_to(b2)
	var steps := maxi(1, int(ceil(len / (_OCC_CELL * 0.5))))
	var last_key := -1
	for k: int in steps + 1:
		var p := a2.lerp(b2, float(k) / steps)
		var key := (int(floor(p.y / _OCC_CELL)) + 32768) * 65536 + int(floor(p.x / _OCC_CELL)) + 32768
		if key == last_key:
			continue
		last_key = key
		var l: PackedInt32Array = _occ_cells.get(key, PackedInt32Array())
		for idx: int in l:
			if _segment_hits_box(a, b, _occ_rect[idx], _occ_top[idx]):
				return false
	return true


static func _segment_hits_box(a: Vector3, b: Vector3, r: Rect2, top: float) -> bool:
	# slab test in x/z, then compare the ray height inside the slab with the roof
	var t0 := 0.0
	var t1 := 1.0
	var dx := b.x - a.x
	var dz := b.z - a.z
	if absf(dx) < 0.000001:
		if a.x < r.position.x or a.x > r.end.x:
			return false
	else:
		var ta := (r.position.x - a.x) / dx
		var tb := (r.end.x - a.x) / dx
		t0 = maxf(t0, minf(ta, tb))
		t1 = minf(t1, maxf(ta, tb))
	if absf(dz) < 0.000001:
		if a.z < r.position.y or a.z > r.end.y:
			return false
	else:
		var tc := (r.position.y - a.z) / dz
		var td := (r.end.y - a.z) / dz
		t0 = maxf(t0, minf(tc, td))
		t1 = minf(t1, maxf(tc, td))
	if t0 > t1:
		return false
	var y0 := lerpf(a.y, b.y, t0)
	var y1 := lerpf(a.y, b.y, t1)
	return minf(y0, y1) < top


# -------------------------------------------------------------- events ------

## e.g. &"stunt", &"collision", &"siren", &"horn", &"near_miss".
func report_event(kind: StringName, pos: Vector3, data: Dictionary) -> void:
	events.append({"kind": kind, "pos": pos, "data": data, "time": world_time_s})
	if events.size() > max_events:
		events.pop_front()
	event_reported.emit(kind, pos, data)

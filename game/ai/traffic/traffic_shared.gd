class_name TrafficShared
extends RefCounted
## State shared by every traffic agent of one process: the lane occupancy
## registry (who is on which lane, in order), junction reservations, siren
## sources and tuning. Struct-of-arrays, indexed by a small car handle, so an
## agent reads its neighbours without touching other objects.
##
## Lane lists are intrusive doubly linked lists sorted by arc length:
## edge_first[e] is the REAR-most car, car_next[c] the car AHEAD of c.

const CF_YIELDING := 1     ## pulled over for a siren
const CF_SIREN := 2        ## emergency vehicle running its siren
const CF_COMMITTED := 4    ## holds a junction reservation

var graph: RoadGraph
var ctx: WorldContext
var tuning := TrafficTuning.new()

# --- per car handle -----------------------------------------------------------
var car_edge := PackedInt32Array()
var car_s := PackedFloat32Array()        ## arc length of the FRONT bumper on car_edge
var car_v := PackedFloat32Array()
var car_len := PackedFloat32Array()
var car_lat := PackedFloat32Array()      ## lateral offset from the lane centre, + = left
var car_next := PackedInt32Array()
var car_prev := PackedInt32Array()
var car_conn := PackedInt32Array()       ## next connector on the car's route, or -1
var car_wait := PackedFloat32Array()     ## seconds standing still
var car_flags := PackedByteArray()
var car_agent: Array = []                ## NpcAgent per handle (null when free)
var _free := PackedInt32Array()
var car_count := 0

# --- per edge -----------------------------------------------------------------
var edge_first := PackedInt32Array()
var edge_last := PackedInt32Array()
var edge_res := PackedInt32Array()       ## reservations held on a connector
var edge_shadow := PackedInt32Array()    ## car still partly in this lane while changing out of it
var edge_inbound := PackedFloat32Array() ## metres of cars with a reservation heading into this lane
var edge_vmax := PackedFloat32Array()    ## speed limit capped by the lane's tightest curve
var edge_in_lane := PackedInt32Array()   ## connector -> the lane feeding it (or -1)
var edge_out_lane := PackedInt32Array()  ## connector -> the lane it leads into (or -1)

# --- per junction --------------------------------------------------------------
var junc_res := PackedInt32Array()       ## reservations held inside the junction
var junc_long := PackedInt32Array()      ## ... of which by long vehicles (buses)
var junc_claim := PackedInt32Array()     ## handle of a long vehicle waiting for the junction to drain, or -1
var junc_claim_t := PackedFloat32Array() ## world time the claim was last refreshed (stale after 1 s)
var junc_claim_since := PackedFloat32Array()

# --- sirens (refreshed once per world tick) -----------------------------------
var siren_count := 0
var siren_pos := PackedVector3Array()
var siren_dir := PackedVector3Array()
var siren_speed := PackedFloat32Array()
var siren_id := PackedInt32Array()

# --- spawn tables -------------------------------------------------------------
var _spawn_edges: Dictionary = {}        ## chunk -> PackedInt32Array
var _spawn_cum: Dictionary = {}          ## chunk -> PackedFloat32Array (cumulative weights)

# --- statistics (tests / diagnostics) -----------------------------------------
var stat_red_entries := 0                ## non-emergency cars that crossed a stop line on red
var stat_respawns := 0                   ## cars that ran off a dead end and were re-placed
var stat_stuck_respawns := 0             ## cars re-placed by the stuck-vehicle safety valve
var stat_junction_entries := 0
var stat_lane_changes := 0
var stat_horns := 0
var stat_claims := 0                     ## junction claims by starved / long vehicles
var stat_yield_waits := 0                ## give-way decisions that made a car wait
var main_net := false                   ## graph has EF_MAIN_NET marks
var auto_sync_ctx := true
var debug_log: Variant = null            ## set to an Array to collect diagnostics

var _sync_tick := -1
var scratch: Array = []                  ## shared query buffer (agents_near_into)
# results of neighbours_at()
var q_lead := -1
var q_follow := -1


func _init(p_graph: RoadGraph, p_ctx: WorldContext) -> void:
	graph = p_graph
	ctx = p_ctx
	main_net = graph.meta.get("main_net", false)
	var ne := graph.edge_count()
	edge_first.resize(ne)
	edge_first.fill(-1)
	edge_last.resize(ne)
	edge_last.fill(-1)
	edge_res.resize(ne)
	edge_shadow.resize(ne)
	edge_shadow.fill(-1)
	edge_inbound.resize(ne)
	edge_vmax.resize(ne)
	edge_in_lane.resize(ne)
	edge_out_lane.resize(ne)
	var nj := 0
	for e: int in ne:
		nj = maxi(nj, graph.edge_junction(e) + 1)
	junc_res.resize(nj)
	junc_long.resize(nj)
	junc_claim.resize(nj)
	junc_claim.fill(-1)
	junc_claim_t.resize(nj)
	junc_claim_since.resize(nj)
	for e: int in ne:
		edge_vmax[e] = _curve_speed(e)
		edge_in_lane[e] = -1
		edge_out_lane[e] = -1
		if graph.edge_flags(e) & RoadGraph.EF_JUNCTION:
			for i: int in graph.in_edges(graph.edge_from(e)):
				if not (graph.edge_flags(i) & RoadGraph.EF_JUNCTION):
					edge_in_lane[e] = i
					break
			for o: int in graph.out_edges(graph.edge_to(e)):
				if not (graph.edge_flags(o) & RoadGraph.EF_JUNCTION):
					edge_out_lane[e] = o
					break


func _curve_speed(e: int) -> float:
	var limit := graph.edge_speed_limit(e)
	var n := graph.edge_point_count(e)
	if n < 3:
		return limit
	var min_r := INF
	for i: int in range(1, n - 1):
		var a := graph.edge_point(e, i - 1)
		var b := graph.edge_point(e, i)
		var c := graph.edge_point(e, i + 1)
		var d0 := Vector2(b.x - a.x, b.z - a.z)
		var d1 := Vector2(c.x - b.x, c.z - b.z)
		var l0 := d0.length()
		var l1 := d1.length()
		if l0 < 0.01 or l1 < 0.01:
			continue
		var ang := absf(d0.angle_to(d1))
		if ang < 0.02:
			continue
		var r := (l0 + l1) * 0.5 / ang
		if r < min_r:
			min_r = r
	if min_r == INF:
		return limit
	var is_conn := (graph.edge_flags(e) & RoadGraph.EF_JUNCTION) != 0
	var v := sqrt(tuning.lateral_accel * maxf(min_r, 2.0))
	return clampf(v, 3.0 if is_conn else 4.0, limit)


# ------------------------------------------------------------ car handles ----

func alloc(agent: NpcAgent, length: float) -> int:
	var c := -1
	if _free.is_empty():
		c = car_edge.size()
		car_edge.append(-1)
		car_s.append(0.0)
		car_v.append(0.0)
		car_len.append(length)
		car_lat.append(0.0)
		car_next.append(-1)
		car_prev.append(-1)
		car_conn.append(-1)
		car_wait.append(0.0)
		car_flags.append(0)
		car_agent.append(agent)
	else:
		c = _free[_free.size() - 1]
		_free.resize(_free.size() - 1)
		car_edge[c] = -1
		car_s[c] = 0.0
		car_v[c] = 0.0
		car_len[c] = length
		car_lat[c] = 0.0
		car_next[c] = -1
		car_prev[c] = -1
		car_conn[c] = -1
		car_wait[c] = 0.0
		car_flags[c] = 0
		car_agent[c] = agent
	car_count += 1
	return c


func release(c: int) -> void:
	if car_edge[c] >= 0:
		remove(c)
	car_agent[c] = null
	_free.append(c)
	car_count -= 1


## Inserts car `c` into lane `e` at arc length `s`, keeping the list sorted.
func place(c: int, e: int, s: float) -> void:
	car_edge[c] = e
	car_s[c] = s
	var behind := -1
	var ahead := edge_first[e]
	while ahead >= 0 and car_s[ahead] < s:
		behind = ahead
		ahead = car_next[ahead]
	car_prev[c] = behind
	car_next[c] = ahead
	if behind >= 0:
		car_next[behind] = c
	else:
		edge_first[e] = c
	if ahead >= 0:
		car_prev[ahead] = c
	else:
		edge_last[e] = c


## Fast path: the car enters lane `e` at its start, behind everything on it.
func enter(c: int, e: int, s: float) -> void:
	var first := edge_first[e]
	if first >= 0 and car_s[first] < s:
		place(c, e, s)
		return
	car_edge[c] = e
	car_s[c] = s
	car_prev[c] = -1
	car_next[c] = first
	if first >= 0:
		car_prev[first] = c
	else:
		edge_last[e] = c
	edge_first[e] = c


func remove(c: int) -> void:
	var e := car_edge[c]
	if e < 0:
		return
	var p := car_prev[c]
	var n := car_next[c]
	if p >= 0:
		car_next[p] = n
	else:
		edge_first[e] = n
	if n >= 0:
		car_prev[n] = p
	else:
		edge_last[e] = p
	car_prev[c] = -1
	car_next[c] = -1
	car_edge[c] = -1


## Re-sorts `c` after it overtook the car ahead inside the same lane.
func reorder(c: int) -> void:
	var e := car_edge[c]
	var s := car_s[c]
	remove(c)
	place(c, e, s)


## True when [s - length - margin, s + margin] on lane `e` is free of cars
## and away from the lane ends.
func span_free(e: int, s: float, length: float, margin: float) -> bool:
	var lo := s - length - margin
	var hi := s + margin
	if hi > graph.edge_length(e) - 1.0 or lo < 1.0:
		return false
	var c := edge_first[e]
	while c >= 0:
		var cs := car_s[c]
		if cs - car_len[c] > hi:
			break
		if cs >= lo:
			return false
		c = car_next[c]
	var sh := edge_shadow[e]
	if sh >= 0:
		var ss := car_s[sh]
		if ss - car_len[sh] <= hi and ss >= lo:
			return false
	return true


## Sets q_lead (first car with car_s >= s) and q_follow (last car behind) on lane `e`.
func neighbours_at(e: int, s: float) -> void:
	q_follow = -1
	q_lead = edge_first[e]
	while q_lead >= 0 and car_s[q_lead] < s:
		q_follow = q_lead
		q_lead = car_next[q_lead]


# ------------------------------------------------------------------ sync -----

## Once per world tick: refresh the siren list (and the agent hash).
func sync(world: NpcWorld) -> void:
	if world.tick_count == _sync_tick:
		return
	_sync_tick = world.tick_count
	if auto_sync_ctx and ctx != null:
		ctx.sync_agents(world.awake)
	siren_count = 0
	for a: NpcAgent in world.awake:
		if a.flags & NetProtocol.NF_SIREN:
			add_siren(a.id, Vector3(a.gx, a.gy, a.gz), a.yaw, a.speed)


func add_siren(id: int, pos: Vector3, yaw: float, speed: float) -> void:
	var i := siren_count
	if i >= siren_pos.size():
		siren_pos.append(pos)
		siren_dir.append(Vector3.ZERO)
		siren_speed.append(0.0)
		siren_id.append(0)
	siren_pos[i] = pos
	siren_dir[i] = Vector3(-sin(yaw), 0.0, -cos(yaw))
	siren_speed[i] = speed
	siren_id[i] = id
	siren_count = i + 1


# ----------------------------------------------------------------- spawn -----

## Car lanes of `chunk` suitable for spawning (cached); spawn_cum() gives the
## matching cumulative weights (length x road class).
func spawn_table(chunk: int) -> PackedInt32Array:
	if _spawn_edges.has(chunk):
		return _spawn_edges[chunk]
	var out := PackedInt32Array()
	var cum := PackedFloat32Array()
	var acc := 0.0
	var main_only: bool = graph.meta.get("main_net", false)
	for e: int in graph.edges_in_chunk(chunk, RoadGraph.MASK_CAR):
		var f := graph.edge_flags(e)
		if not (f & RoadGraph.EF_CAR_OK) or (f & (RoadGraph.EF_JUNCTION | RoadGraph.EF_ROUNDABOUT)):
			continue
		var l := graph.edge_length(e)
		if l < 20.0:
			continue
		# an edge is listed in every chunk it touches: spawn it from the chunk of its midpoint
		var mid := graph.sample(e, l * 0.5)
		if RoadGraph.chunk_of(mid.x, mid.z) != chunk:
			continue
		var w := class_weight(e)
		if w <= 0.0:
			continue
		if main_only and not (f & RoadGraph.EF_MAIN_NET):
			continue
		acc += l * w
		out.append(e)
		cum.append(acc)
	_spawn_edges[chunk] = out
	_spawn_cum[chunk] = cum
	return out


func spawn_cum(chunk: int) -> PackedFloat32Array:
	if not _spawn_cum.has(chunk):
		spawn_table(chunk)
	return _spawn_cum[chunk]


## Relative attractiveness of a lane for spawning and for random turns.
func class_weight(e: int) -> float:
	if graph.edge_kind(e) == RoadGraph.KIND_LANEWAY:
		return tuning.weight_laneway
	if graph.edge_flags(e) & RoadGraph.EF_ARTERIAL:
		return tuning.weight_arterial
	return tuning.weight_street


## Total car-lane length (m) in a chunk's spawn table.
func chunk_lane_length(chunk: int) -> float:
	var l := 0.0
	for e: int in spawn_table(chunk):
		l += graph.edge_length(e)
	return l

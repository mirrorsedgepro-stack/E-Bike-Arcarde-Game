class_name RoadGraph
extends RefCounted
## Lane-level road graph shared by traffic, pedestrians and police (headless:
## no nodes, no physics). See docs/PHASE3_CONTRACTS.md and docs/TRAFFIC.md.
##
## * Nodes are lane ends / path junctions. Edges are DIRECTED: one per lane
##   per direction for roads (left-hand traffic: lanes lie LEFT of the road
##   centre line in their direction of travel), plus short connector edges
##   (EF_JUNCTION) through intersections. Footpaths, steps, trails and
##   crossings are stored as a pair of opposite directed edges.
## * Storage is struct-of-arrays in packed arrays; every lane has a polyline
##   (PackedVector3Array slice) with cumulative arc lengths. sample(),
##   sample_dir(), nearest_edge() and the accessors do not allocate
##   (nearest_edge fills and returns one reused Dictionary - copy it if you
##   keep it; use nearest_edge_fast() for a pure scalar result).
## * Build with add_node()/add_edge()... then finalize(); or load a cache
##   written by save_cache().

# --- edge kinds (edge_kind) -------------------------------------------------
const KIND_ROAD := 0        ## car carriageway lane (and junction connectors)
const KIND_LANEWAY := 1     ## narrow service lane / alley; cars only if EF_CAR_OK
const KIND_FOOTPATH := 2
const KIND_STEPS := 3
const KIND_TRAIL := 4       ## unsealed park / bush trail
const KIND_CROSSING := 5    ## pedestrian crossing over a carriageway
const KIND_COUNT := 6

# --- kind masks (nearest_edge, edges_in_chunk, find_path) -------------------
const MASK_ROAD := 1 << KIND_ROAD
const MASK_LANEWAY := 1 << KIND_LANEWAY
const MASK_FOOTPATH := 1 << KIND_FOOTPATH
const MASK_STEPS := 1 << KIND_STEPS
const MASK_TRAIL := 1 << KIND_TRAIL
const MASK_CROSSING := 1 << KIND_CROSSING
const MASK_ALL := (1 << KIND_COUNT) - 1
const MASK_CAR := MASK_ROAD | MASK_LANEWAY          ## still check EF_CAR_OK per edge
const MASK_PED := MASK_FOOTPATH | MASK_STEPS | MASK_TRAIL | MASK_CROSSING | MASK_LANEWAY
const MASK_BIKE := MASK_ALL

# --- edge flags (edge_flags) ------------------------------------------------
const EF_ONEWAY := 1 << 0     ## lane belongs to a one-way carriageway
const EF_ARTERIAL := 1 << 1   ## trunk / primary / secondary class
const EF_BRIDGE := 1 << 2
const EF_TUNNEL := 1 << 3
const EF_CAR_OK := 1 << 4     ## wide enough and legal for cars
const EF_PED_OK := 1 << 5
const EF_BIKE_ONLY := 1 << 6  ## cycleway: no cars, no pedestrians
# additions (traffic stream)
const EF_JUNCTION := 1 << 7   ## connector lane inside an intersection
const EF_SIGNAL := 1 << 8     ## lane ends at a signalised stop line / crossing is signalised
const EF_GIVE_WAY := 1 << 9   ## lane ends at a give-way / stop line (minor approach)
const EF_DEAD_END := 1 << 10  ## connector is a U-turn at a dead end
const EF_ROUNDABOUT := 1 << 11
const EF_MAIN_NET := 1 << 12  ## car lane in the largest strongly connected component (no dead-end trap)

# --- connector turn types (edge_turn) ---------------------------------------
const TURN_NONE := 0
const TURN_STRAIGHT := 1
const TURN_LEFT := 2
const TURN_RIGHT := 3
const TURN_UTURN := 4

# --- conflict relations (conflict_relation entries) -------------------------
const REL_YIELD := 0          ## this connector gives way to the other
const REL_PRIORITY := 1       ## this connector has priority over the other
const REL_EQUAL := 2          ## first come first served

const CHUNK_SIZE := 1000.0
const WORLD_MIN := -8000.0
const GRID := 16
const CELL := 40.0            ## spatial index cell for nearest_edge (m)
const CACHE_MAGIC := 0x47524245   # "EBRG"
const CACHE_VERSION := 4

# --- nodes ------------------------------------------------------------------
var _node_pos := PackedVector3Array()
var _node_signal := PackedInt32Array()       ## controller id or -1
var _out: Array[PackedInt32Array] = []
var _in: Array[PackedInt32Array] = []

# --- edges ------------------------------------------------------------------
var _e_from := PackedInt32Array()
var _e_to := PackedInt32Array()
var _e_len := PackedFloat32Array()
var _e_kind := PackedByteArray()
var _e_speed := PackedFloat32Array()
var _e_width := PackedFloat32Array()
var _e_surface := PackedByteArray()
var _e_flags := PackedInt32Array()
var _e_left := PackedInt32Array()
var _e_right := PackedInt32Array()
var _e_opp := PackedInt32Array()
var _e_turn := PackedByteArray()
var _e_road := PackedInt32Array()            ## road-segment id (lanes of one carriageway share it) or -1
var _e_junction := PackedInt32Array()        ## junction id for connectors / lanes ending at one, or -1
var _e_pt0 := PackedInt32Array()             ## first index into _pts
var _e_ptn := PackedInt32Array()             ## number of points
var _pts := PackedVector3Array()
var _cum := PackedFloat32Array()             ## cumulative length per point (0 at the lane start)

# --- connector conflicts (CSR per edge) --------------------------------------
var _conf_start := PackedInt32Array()        ## size edge_count + 1 after finalize
var _conf_edge := PackedInt32Array()
var _conf_rel := PackedByteArray()
var _conf_tmp: Dictionary = {}               ## build time: edge -> [other, rel, ...]

# --- signal plans (see SignalControllerSet) ----------------------------------
## Per controller: group of each approach lane; filled by the builders.
var signal_approach_edges: Array[PackedInt32Array] = []   ## controller -> approach lane edges
var signal_approach_group: Array[PackedByteArray] = []    ## controller -> phase group of each
var signal_group_count := PackedByteArray()               ## controller -> number of groups
var signal_crossing_edges: Array[PackedInt32Array] = []   ## controller -> crossing edges
var signal_crossing_group: Array[PackedByteArray] = []    ## controller -> group during which the crossing WALKS
var signal_node := PackedInt32Array()                     ## controller -> a representative node (centre)
var _e_signal := PackedInt32Array()                       ## edge -> controller (approach lanes + crossings) or -1

# --- indices (finalize) -------------------------------------------------------
var _chunk_edges: Array[PackedInt32Array] = []            ## 256 lists
var _cells: Dictionary = {}                               ## cell key -> PackedInt32Array of edges
var _finalized := false
var _near_result: Dictionary = {}
var near_edge := -1          ## scalar results of nearest_edge_fast()
var near_s := 0.0
var near_dist := 0.0
var bounds_min := Vector3.ZERO
var bounds_max := Vector3.ZERO
var meta: Dictionary = {}    ## free-form: source, counts, origin ...

# A* scratch
var _as_g := PackedFloat32Array()
var _as_from := PackedInt32Array()
var _as_stamp := PackedInt32Array()
var _as_run := 0
var _heap_e := PackedInt32Array()
var _heap_f := PackedFloat32Array()


# ============================================================ contract API ===

func node_count() -> int:
	return _node_pos.size()


func node_position(n: int) -> Vector3:
	return _node_pos[n]


func edge_count() -> int:
	return _e_from.size()


func edge_from(e: int) -> int:
	return _e_from[e]


func edge_to(e: int) -> int:
	return _e_to[e]


func edge_length(e: int) -> float:
	return _e_len[e]


func edge_kind(e: int) -> int:
	return _e_kind[e]


func edge_speed_limit(e: int) -> float:
	return _e_speed[e]


func edge_width(e: int) -> float:
	return _e_width[e]


func edge_surface(e: int) -> int:
	return _e_surface[e]


func edge_flags(e: int) -> int:
	return _e_flags[e]


func edge_left_neighbour(e: int) -> int:
	return _e_left[e]


func edge_right_neighbour(e: int) -> int:
	return _e_right[e]


func edge_opposite(e: int) -> int:
	return _e_opp[e]


func out_edges(n: int) -> PackedInt32Array:
	return _out[n]


func in_edges(n: int) -> PackedInt32Array:
	return _in[n]


## Position at arc length `s` (clamped to the lane).
func sample(e: int, s: float) -> Vector3:
	var p0 := _e_pt0[e]
	var n := _e_ptn[e]
	if s <= 0.0:
		return _pts[p0]
	if s >= _e_len[e]:
		return _pts[p0 + n - 1]
	var i := p0 + 1
	var last := p0 + n - 1
	if n > 8:
		var lo := p0 + 1
		var hi := last
		while lo < hi:
			var mid := (lo + hi) >> 1
			if _cum[mid] < s:
				lo = mid + 1
			else:
				hi = mid
		i = lo
	else:
		while i < last and _cum[i] < s:
			i += 1
	var c0 := _cum[i - 1]
	var seg := _cum[i] - c0
	if seg <= 0.000001:
		return _pts[i]
	return _pts[i - 1].lerp(_pts[i], (s - c0) / seg)


## Unit tangent at arc length `s`.
func sample_dir(e: int, s: float) -> Vector3:
	var p0 := _e_pt0[e]
	var n := _e_ptn[e]
	var last := p0 + n - 1
	var i := p0 + 1
	if s >= _e_len[e]:
		i = last
	elif s > 0.0:
		if n > 8:
			var lo := p0 + 1
			var hi := last
			while lo < hi:
				var mid := (lo + hi) >> 1
				if _cum[mid] < s:
					lo = mid + 1
				else:
					hi = mid
			i = lo
		else:
			while i < last and _cum[i] < s:
				i += 1
	var d := _pts[i] - _pts[i - 1]
	var l := d.length()
	if l < 0.000001:
		return Vector3(0.0, 0.0, -1.0)
	return d / l


## {edge, s, dist} of the closest lane whose kind is in `kind_mask`, or {} if
## none within `max_dist`. The returned Dictionary is REUSED by the next call.
func nearest_edge(pos: Vector3, kind_mask: int, max_dist: float) -> Dictionary:
	if not nearest_edge_fast(pos, kind_mask, max_dist):
		return {}
	_near_result["edge"] = near_edge
	_near_result["s"] = near_s
	_near_result["dist"] = near_dist
	return _near_result


func edges_in_chunk(chunk: int, kind_mask: int) -> PackedInt32Array:
	if chunk < 0 or chunk >= _chunk_edges.size():
		return PackedInt32Array()
	var all := _chunk_edges[chunk]
	if kind_mask == MASK_ALL:
		return all
	var out := PackedInt32Array()
	for e: int in all:
		if (kind_mask >> _e_kind[e]) & 1:
			out.append(e)
	return out


## Edges expanded by the last find_path() (cost is about 2.5 us each in GDScript).
var last_expansions := 0


## A* over lanes. Returns the edge sequence from `from_edge` to `to_edge`
## (both included) or an empty array. Consecutive entries are either joined
## end-to-start at a node, or (when `lane_changes`) are left/right neighbours:
## that step is a lane change. `require_flags` (e.g. EF_CAR_OK) must be set on
## every edge used. `max_expansions` bounds the search (an unreachable goal
## otherwise explores its whole component: 43,000 footpath edges and ~100 ms
## on Oran Park); a search that runs out returns an empty array.
func find_path(from_edge: int, to_edge: int, kind_mask: int, lane_changes: bool = true, require_flags: int = 0,
		max_expansions: int = 200000) -> PackedInt32Array:
	var out := PackedInt32Array()
	last_expansions = 0
	var ne := _e_from.size()
	if from_edge < 0 or to_edge < 0 or from_edge >= ne or to_edge >= ne:
		return out
	if from_edge == to_edge:
		out.append(from_edge)
		return out
	if _as_g.size() != ne:
		_as_g.resize(ne)
		_as_from.resize(ne)
		_as_stamp.resize(ne)
		_as_stamp.fill(0)
		_as_run = 0
	_as_run += 1
	var run := _as_run
	_heap_e.clear()
	_heap_f.clear()
	var goal := _node_pos[_e_from[to_edge]]
	_as_g[from_edge] = 0.0
	_as_from[from_edge] = -1
	_as_stamp[from_edge] = run
	_heap_push(from_edge, 0.0)
	var found := false
	var guard := 0
	while not _heap_e.is_empty():
		var f := _heap_f[0]
		var e := _heap_pop()
		if e == to_edge:
			found = true
			break
		var g := _as_g[e]
		var endp := _node_pos[_e_to[e]]
		# stale heap entry?
		if f > g + _e_len[e] + _h(endp, goal) + 0.01 and e != from_edge:
			continue
		guard += 1
		if guard > max_expansions:
			break
		var g2 := g + _e_len[e]
		for o: int in _out[_e_to[e]]:
			if not ((kind_mask >> _e_kind[o]) & 1):
				continue
			if (_e_flags[o] & require_flags) != require_flags:
				continue
			if _as_stamp[o] != run or g2 < _as_g[o]:
				_as_stamp[o] = run
				_as_g[o] = g2
				_as_from[o] = e
				_heap_push(o, g2 + _e_len[o] + _h(_node_pos[_e_to[o]], goal))
		if lane_changes:
			for k: int in 2:
				var nb := _e_left[e] if k == 0 else _e_right[e]
				if nb < 0:
					continue
				if not ((kind_mask >> _e_kind[nb]) & 1):
					continue
				if (_e_flags[nb] & require_flags) != require_flags:
					continue
				var gl := g + 4.0      # small lane-change penalty
				if _as_stamp[nb] != run or gl < _as_g[nb]:
					_as_stamp[nb] = run
					_as_g[nb] = gl
					_as_from[nb] = e
					_heap_push(nb, gl + _e_len[nb] + _h(_node_pos[_e_to[nb]], goal))
	last_expansions = guard
	if not found:
		return out
	var e2 := to_edge
	while e2 >= 0:
		out.append(e2)
		e2 = _as_from[e2]
	out.reverse()
	return out


func signal_at(n: int) -> int:
	return _node_signal[n]


## Ground height for agents: y of the nearest lane within 30 m, else pos.y.
func height_at(pos: Vector3) -> float:
	if nearest_edge_fast(pos, MASK_ALL, 30.0, true):
		return sample(near_edge, near_s).y
	return pos.y


# ====================================================== additions (traffic) ==

## Allocation-free nearest lane: returns true and sets near_edge / near_s /
## near_dist. With `flat` the distance ignores height.
func nearest_edge_fast(pos: Vector3, kind_mask: int, max_dist: float, flat: bool = false) -> bool:
	near_edge = -1
	near_dist = max_dist
	near_s = 0.0
	var best2 := max_dist * max_dist
	var cx0 := int(floor((pos.x - max_dist) / CELL))
	var cx1 := int(floor((pos.x + max_dist) / CELL))
	var cz0 := int(floor((pos.z - max_dist) / CELL))
	var cz1 := int(floor((pos.z + max_dist) / CELL))
	for cz: int in range(cz0, cz1 + 1):
		for cx: int in range(cx0, cx1 + 1):
			var list: PackedInt32Array = _cells.get((cz + 32768) * 65536 + cx + 32768, _EMPTY)
			for e: int in list:
				if e == near_edge or not ((kind_mask >> _e_kind[e]) & 1):
					continue
				var p0 := _e_pt0[e]
				var last := p0 + _e_ptn[e] - 1
				for i: int in range(p0, last):
					var a := _pts[i]
					var ab := _pts[i + 1] - a
					var ap := pos - a
					if flat:
						ab.y = 0.0
						ap.y = 0.0
					var den := ab.length_squared()
					var t := 0.0
					if den > 0.0000001:
						t = clampf(ap.dot(ab) / den, 0.0, 1.0)
					var d2 := (ap - ab * t).length_squared()
					if d2 < best2:
						best2 = d2
						near_edge = e
						near_s = _cum[i] + (_cum[i + 1] - _cum[i]) * t
	if near_edge < 0:
		return false
	near_dist = sqrt(best2)
	return true


## Projects `pos` onto lane `e` only. Sets near_s / near_dist (flat distance);
## returns the SIGNED lateral offset (positive = left of travel).
func project_on_edge(e: int, pos: Vector3) -> float:
	var p0 := _e_pt0[e]
	var last := p0 + _e_ptn[e] - 1
	var best2 := INF
	var lat := 0.0
	for i: int in range(p0, last):
		var a := _pts[i]
		var abx := _pts[i + 1].x - a.x
		var abz := _pts[i + 1].z - a.z
		var apx := pos.x - a.x
		var apz := pos.z - a.z
		var den := abx * abx + abz * abz
		var t := 0.0
		if den > 0.0000001:
			t = clampf((apx * abx + apz * abz) / den, 0.0, 1.0)
		var dx := apx - abx * t
		var dz := apz - abz * t
		var d2 := dx * dx + dz * dz
		if d2 < best2:
			best2 = d2
			near_s = _cum[i] + (_cum[i + 1] - _cum[i]) * t
			# left of travel = (d.z, -d.x); sign of the offset along it
			lat = signf(apx * abz - apz * abx)
	near_dist = sqrt(best2)
	return lat * near_dist


func edge_turn(e: int) -> int:
	return _e_turn[e]


func edge_road(e: int) -> int:
	return _e_road[e]


func edge_junction(e: int) -> int:
	return _e_junction[e]


## Signal controller governing the END of approach lane `e` (or a crossing), or -1.
func edge_signal(e: int) -> int:
	return _e_signal[e]


func edge_point_count(e: int) -> int:
	return _e_ptn[e]


func edge_point(e: int, i: int) -> Vector3:
	return _pts[_e_pt0[e] + i]


func edge_points(e: int) -> PackedVector3Array:
	return _pts.slice(_e_pt0[e], _e_pt0[e] + _e_ptn[e])


func is_car_lane(e: int) -> bool:
	return (_e_flags[e] & EF_CAR_OK) != 0


## Conflicting connectors of connector `e`: indices [conflict_begin, conflict_end)
## into conflict_edge() / conflict_relation().
func conflict_begin(e: int) -> int:
	return _conf_start[e]


func conflict_end(e: int) -> int:
	return _conf_start[e + 1]


func conflict_edge(i: int) -> int:
	return _conf_edge[i]


func conflict_relation(i: int) -> int:
	return _conf_rel[i]


static func chunk_of(x: float, z: float) -> int:
	var cx := clampi(int(floor((x - WORLD_MIN) / CHUNK_SIZE)), 0, GRID - 1)
	var cz := clampi(int(floor((z - WORLD_MIN) / CHUNK_SIZE)), 0, GRID - 1)
	return cz * GRID + cx


# =============================================================== building ====

func add_node(pos: Vector3) -> int:
	_node_pos.append(pos)
	_node_signal.append(-1)
	_finalized = false
	return _node_pos.size() - 1


func set_node_signal(n: int, controller: int) -> void:
	_node_signal[n] = controller


## Adds a directed lane. `points` must have >= 2 points; the first/last should
## coincide with the nodes. Returns the edge id.
func add_edge(from: int, to: int, points: PackedVector3Array, kind: int, speed: float, width: float, surface: int, flags: int) -> int:
	var e := _e_from.size()
	_e_from.append(from)
	_e_to.append(to)
	_e_kind.append(kind)
	_e_speed.append(speed)
	_e_width.append(width)
	_e_surface.append(surface)
	_e_flags.append(flags)
	_e_left.append(-1)
	_e_right.append(-1)
	_e_opp.append(-1)
	_e_turn.append(TURN_NONE)
	_e_road.append(-1)
	_e_junction.append(-1)
	_e_signal.append(-1)
	_e_pt0.append(_pts.size())
	var acc := 0.0
	var n := 0
	var prev := Vector3.ZERO
	for i: int in points.size():
		var p := points[i]
		if i > 0:
			var d := p.distance_to(prev)
			if d < 0.001 and i < points.size() - 1:
				continue
			acc += d
		_pts.append(p)
		_cum.append(acc)
		prev = p
		n += 1
	if n < 2:
		_pts.append(prev + Vector3(0.001, 0.0, 0.0))
		acc += 0.001
		_cum.append(acc)
		n += 1
	_e_ptn.append(n)
	_e_len.append(acc)
	_finalized = false
	return e


func set_neighbours(e: int, left: int, right: int) -> void:
	_e_left[e] = left
	_e_right[e] = right


func set_opposite(a: int, b: int) -> void:
	_e_opp[a] = b
	if b >= 0:
		_e_opp[b] = a


func set_edge_turn(e: int, turn: int) -> void:
	_e_turn[e] = turn


func set_edge_road(e: int, road: int) -> void:
	_e_road[e] = road


func set_edge_junction(e: int, j: int) -> void:
	_e_junction[e] = j


func set_edge_flags(e: int, flags: int) -> void:
	_e_flags[e] = flags


func set_edge_signal(e: int, controller: int) -> void:
	_e_signal[e] = controller


## Declares that connector `a` conflicts with `b`; `rel` is a's relation
## (REL_YIELD: a gives way). The mirrored entry is added automatically.
func add_conflict(a: int, b: int, rel: int) -> void:
	if not _conf_tmp.has(a):
		_conf_tmp[a] = PackedInt32Array()
	if not _conf_tmp.has(b):
		_conf_tmp[b] = PackedInt32Array()
	var la: PackedInt32Array = _conf_tmp[a]
	la.append(b)
	la.append(rel)
	_conf_tmp[a] = la
	var lb: PackedInt32Array = _conf_tmp[b]
	lb.append(a)
	lb.append(REL_EQUAL if rel == REL_EQUAL else (REL_PRIORITY if rel == REL_YIELD else REL_YIELD))
	_conf_tmp[b] = lb


## Adds a signal controller; returns its id. `approach_edges[i]` belongs to
## phase group `approach_groups[i]`; crossings walk during `crossing_groups[i]`
## (255 = unsignalised).
func add_signal(node: int, approach_edges: PackedInt32Array, approach_groups: PackedByteArray, groups: int, crossing_edges: PackedInt32Array = PackedInt32Array(), crossing_groups: PackedByteArray = PackedByteArray()) -> int:
	var id := signal_node.size()
	signal_node.append(node)
	signal_approach_edges.append(approach_edges)
	signal_approach_group.append(approach_groups)
	signal_group_count.append(groups)
	signal_crossing_edges.append(crossing_edges)
	signal_crossing_group.append(crossing_groups)
	for e: int in approach_edges:
		_e_signal[e] = id
		_e_flags[e] |= EF_SIGNAL
		_node_signal[_e_to[e]] = id
	for e: int in crossing_edges:
		_e_signal[e] = id
		_e_flags[e] |= EF_SIGNAL
	if node >= 0:
		_node_signal[node] = id
	return id


func signal_count() -> int:
	return signal_node.size()


## Phase group of approach lane / crossing `e` at its controller, or -1.
func signal_group_of(e: int) -> int:
	var c := _e_signal[e]
	if c < 0:
		return -1
	var i := signal_approach_edges[c].find(e)
	if i >= 0:
		return signal_approach_group[c][i]
	i = signal_crossing_edges[c].find(e)
	if i >= 0:
		return signal_crossing_group[c][i]
	return -1


## Builds adjacency, the chunk index, the spatial index and the conflict CSR.
func finalize() -> void:
	var nn := _node_pos.size()
	var ne := _e_from.size()
	_out.clear()
	_in.clear()
	_out.resize(nn)
	_in.resize(nn)
	for n: int in nn:
		_out[n] = PackedInt32Array()
		_in[n] = PackedInt32Array()
	for e: int in ne:
		_out[_e_from[e]].append(e)
		_in[_e_to[e]].append(e)
	# conflicts
	if not _conf_tmp.is_empty() or _conf_start.size() != ne + 1:
		_conf_start.resize(ne + 1)
		_conf_edge.clear()
		_conf_rel.clear()
		for e: int in ne:
			_conf_start[e] = _conf_edge.size()
			if _conf_tmp.has(e):
				var l: PackedInt32Array = _conf_tmp[e]
				for i: int in range(0, l.size(), 2):
					_conf_edge.append(l[i])
					_conf_rel.append(l[i + 1])
		_conf_start[ne] = _conf_edge.size()
		_conf_tmp.clear()
	_build_indices()
	_finalized = true


func _build_indices() -> void:
	var ne := _e_from.size()
	_chunk_edges.clear()
	_chunk_edges.resize(GRID * GRID)
	for c: int in GRID * GRID:
		_chunk_edges[c] = PackedInt32Array()
	_cells.clear()
	var mn := Vector3(INF, INF, INF)
	var mx := Vector3(-INF, -INF, -INF)
	for e: int in ne:
		var p0 := _e_pt0[e]
		var n := _e_ptn[e]
		var last_chunk := -1
		var last_key := -1
		for i: int in range(p0, p0 + n - 1):
			var a := _pts[i]
			var b := _pts[i + 1]
			mn = mn.min(a).min(b)
			mx = mx.max(a).max(b)
			# exact grid traversal (every cell the segment touches, in order)
			var cx := int(floor(a.x / CELL))
			var cz := int(floor(a.z / CELL))
			var ex := int(floor(b.x / CELL))
			var ez := int(floor(b.z / CELL))
			var dx := b.x - a.x
			var dz := b.z - a.z
			var sx := 1 if dx > 0.0 else -1
			var sz := 1 if dz > 0.0 else -1
			var t_max_x := INF
			var t_max_z := INF
			var t_dx := INF
			var t_dz := INF
			if absf(dx) > 0.000001:
				t_max_x = ((cx + (1 if sx > 0 else 0)) * CELL - a.x) / dx
				t_dx = CELL / absf(dx)
			if absf(dz) > 0.000001:
				t_max_z = ((cz + (1 if sz > 0 else 0)) * CELL - a.z) / dz
				t_dz = CELL / absf(dz)
			var guard := absi(ex - cx) + absi(ez - cz) + 2
			while guard > 0:
				guard -= 1
				var key := (cz + 32768) * 65536 + cx + 32768
				if key != last_key:
					last_key = key
					if _cells.has(key):
						var l: PackedInt32Array = _cells[key]
						if l[l.size() - 1] != e and not l.has(e):
							l.append(e)
							_cells[key] = l
					else:
						# a fresh array per cell (never the shared empty constant)
						_cells[key] = PackedInt32Array([e])
					var ch := chunk_of((cx + 0.5) * CELL, (cz + 0.5) * CELL)
					if ch != last_chunk:
						last_chunk = ch
						var cl := _chunk_edges[ch]
						if not cl.has(e):
							cl.append(e)
							_chunk_edges[ch] = cl
				if cx == ex and cz == ez:
					break
				if t_max_x < t_max_z:
					t_max_x += t_dx
					cx += sx
				else:
					t_max_z += t_dz
					cz += sz
	if ne == 0:
		mn = Vector3.ZERO
		mx = Vector3.ZERO
	bounds_min = mn
	bounds_max = mx


# ================================================================== cache ====

## Writes the finalized graph as one binary file. Returns OK or an error.
func save_cache(path: String) -> Error:
	if not _finalized:
		finalize()
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_32(CACHE_MAGIC)
	f.store_32(CACHE_VERSION)
	f.store_var(meta)
	var arrays: Array = [
		_node_pos.to_byte_array(), _node_signal.to_byte_array(),
		_e_from.to_byte_array(), _e_to.to_byte_array(), _e_len.to_byte_array(), _e_kind,
		_e_speed.to_byte_array(), _e_width.to_byte_array(), _e_surface, _e_flags.to_byte_array(),
		_e_left.to_byte_array(), _e_right.to_byte_array(), _e_opp.to_byte_array(), _e_turn,
		_e_road.to_byte_array(), _e_junction.to_byte_array(), _e_pt0.to_byte_array(), _e_ptn.to_byte_array(),
		_pts.to_byte_array(), _cum.to_byte_array(),
		_conf_start.to_byte_array(), _conf_edge.to_byte_array(), _conf_rel,
		_e_signal.to_byte_array(), signal_node.to_byte_array(), signal_group_count,
	]
	f.store_32(arrays.size())
	for a: PackedByteArray in arrays:
		f.store_64(a.size())
		f.store_buffer(a)
	var ns := signal_node.size()
	f.store_32(ns)
	for c: int in ns:
		for a: PackedByteArray in [signal_approach_edges[c].to_byte_array(), signal_approach_group[c],
				signal_crossing_edges[c].to_byte_array(), signal_crossing_group[c]]:
			f.store_32(a.size())
			f.store_buffer(a)
	f.close()
	return OK


## Loads a cache written by save_cache(). Returns null on any mismatch.
static func load_cache(path: String) -> RoadGraph:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return null
	if f.get_32() != CACHE_MAGIC or f.get_32() != CACHE_VERSION:
		return null
	var g := RoadGraph.new()
	var m: Variant = f.get_var()
	if m is Dictionary:
		g.meta = m
	var count := f.get_32()
	if count != 26:
		return null
	var a: Array[PackedByteArray] = []
	for i: int in count:
		var sz := f.get_64()
		a.append(f.get_buffer(sz))
	g._node_pos = a[0].to_vector3_array()
	g._node_signal = a[1].to_int32_array()
	g._e_from = a[2].to_int32_array()
	g._e_to = a[3].to_int32_array()
	g._e_len = a[4].to_float32_array()
	g._e_kind = a[5]
	g._e_speed = a[6].to_float32_array()
	g._e_width = a[7].to_float32_array()
	g._e_surface = a[8]
	g._e_flags = a[9].to_int32_array()
	g._e_left = a[10].to_int32_array()
	g._e_right = a[11].to_int32_array()
	g._e_opp = a[12].to_int32_array()
	g._e_turn = a[13]
	g._e_road = a[14].to_int32_array()
	g._e_junction = a[15].to_int32_array()
	g._e_pt0 = a[16].to_int32_array()
	g._e_ptn = a[17].to_int32_array()
	g._pts = a[18].to_vector3_array()
	g._cum = a[19].to_float32_array()
	g._conf_start = a[20].to_int32_array()
	g._conf_edge = a[21].to_int32_array()
	g._conf_rel = a[22]
	g._e_signal = a[23].to_int32_array()
	g.signal_node = a[24].to_int32_array()
	g.signal_group_count = a[25]
	var ns := f.get_32()
	for c: int in ns:
		g.signal_approach_edges.append(f.get_buffer(f.get_32()).to_int32_array())
		g.signal_approach_group.append(f.get_buffer(f.get_32()))
		g.signal_crossing_edges.append(f.get_buffer(f.get_32()).to_int32_array())
		g.signal_crossing_group.append(f.get_buffer(f.get_32()))
	f.close()
	g.finalize()
	return g


## Order-independent content hash (tests: cache round trip, determinism).
func content_hash() -> int:
	var h := hash(_node_pos.to_byte_array())
	for a: PackedByteArray in [_e_from.to_byte_array(), _e_to.to_byte_array(), _e_len.to_byte_array(), _e_kind,
			_e_flags.to_byte_array(), _e_left.to_byte_array(), _e_right.to_byte_array(), _e_opp.to_byte_array(),
			_pts.to_byte_array(), _conf_edge.to_byte_array(), _conf_rel, _e_signal.to_byte_array(), _e_turn]:
		h = hash([h, hash(a)])
	return h


# ---------------------------------------------------------------- private ----

const _EMPTY: PackedInt32Array = []


static func _h(a: Vector3, b: Vector3) -> float:
	return a.distance_to(b)


func _heap_push(e: int, f: float) -> void:
	var i := _heap_e.size()
	_heap_e.append(e)
	_heap_f.append(f)
	while i > 0:
		var p := (i - 1) >> 1
		if _heap_f[p] <= f:
			break
		_heap_e[i] = _heap_e[p]
		_heap_f[i] = _heap_f[p]
		i = p
	_heap_e[i] = e
	_heap_f[i] = f


func _heap_pop() -> int:
	var top := _heap_e[0]
	var n := _heap_e.size() - 1
	var e := _heap_e[n]
	var f := _heap_f[n]
	_heap_e.resize(n)
	_heap_f.resize(n)
	if n > 0:
		var i := 0
		while true:
			var c := i * 2 + 1
			if c >= n:
				break
			if c + 1 < n and _heap_f[c + 1] < _heap_f[c]:
				c += 1
			if _heap_f[c] >= f:
				break
			_heap_e[i] = _heap_e[c]
			_heap_f[i] = _heap_f[c]
			i = c
		_heap_e[i] = e
		_heap_f[i] = f
	return top

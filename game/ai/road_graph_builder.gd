class_name RoadGraphBuilder
extends RefCounted
## Turns road CENTRE-LINES ("ways") into a lane-level RoadGraph for left-hand
## traffic. Shared by the grid-city, OSM-chunk, hints and collision loaders.
##
##   var b := RoadGraphBuilder.new()
##   b.add_way(points, {lanes_fwd = 2, lanes_back = 2, speed = 13.9, ...})
##   b.mark_signal(pos)
##   var graph := b.build()
##
## What build() does:
##  * ways are split where they share a vertex (same id, or same position to
##    0.1 m); zero-length pieces are dropped; clusters of junction vertices
##    closer than `merge_junction_dist` (dual carriageways) become ONE junction
##  * every car segment gets one directed lane edge per lane, offset to the
##    LEFT of its direction of travel, trimmed back from the junction
##  * junctions get Bezier turn connectors (EF_JUNCTION) with lane rules:
##    left turn from the kerb (left) lane, right turn from the centre lane,
##    straight from every lane; dead ends of two-way roads get a U-turn
##  * connector conflicts + give-way relations, signal phase groups
##  * optional generated footpaths on both sides, corner nodes and crossings
##  * path ways (footpath / steps / trail / crossing / narrow laneway) become
##    bidirectional edge pairs

const SIDE_LEFT := 1
const SIDE_RIGHT := 2

var graph := RoadGraph.new()
var footpath_width := 2.4
var footpath_gap := 0.4            ## kerb to footpath edge
var merge_junction_dist := 14.0
var crossing_margin := 3.5         ## extra stop-line setback where crossings are generated
var max_setback := 22.0
var bend_radius := 5.0             ## inner-lane turning radius added at two-arm bends
var crossings_from_paths := true  ## paths ending on a bare road vertex get a KIND_CROSSING piece
var signal_reach := 40.0           ## a signal vertex this close to a junction along the road controls it
var mark_main_network := true     ## flag the largest strongly connected car network (EF_MAIN_NET)
var conflict_dist := 3.0           ## connector centre lines closer than this conflict
var min_lane_piece := 0.3          ## metres; shorter pieces are collapsed
var stats: Dictionary = {}

var _ways: Array[Dictionary] = []
var _vpos: Dictionary = {}         ## key -> Vector3
var _vuse: Dictionary = {}         ## key -> use count
var _signal: Dictionary = {}       ## key -> true
var _parent: Dictionary = {}       ## union-find over keys
var _segs: Array[Dictionary] = []
var _nodes: Dictionary = {}        ## root key -> { arms: Array[Dictionary], pos, kind, ... }
var _join_nodes: Dictionary = {}   ## [root key, flow, lane] -> graph node
var _corner_nodes: Dictionary = {} ## root key -> Array of { node, pos, a, b }
var _path_nodes: Dictionary = {}   ## root key -> graph node
var _junction_count := 0


static func pos_key(p: Vector3) -> int:
	var qx := int(round(p.x * 10.0)) + (1 << 20)
	var qz := int(round(p.z * 10.0)) + (1 << 20)
	return (1 << 62) | (qx << 21) | qz


## Adds a centre-line. attrs (all optional):
##   median (m of unused width between the two directions; lanes hug the kerbs),
##   kind (RoadGraph.KIND_*, default ROAD), lanes_fwd, lanes_back, lane_width,
##   speed (m/s), surface, flags (EF_ARTERIAL / EF_BRIDGE / EF_TUNNEL /
##   EF_ROUNDABOUT), rank (priority class, higher wins), car (bool),
##   sidewalks (SIDE_LEFT | SIDE_RIGHT), width (paths: metres), bike_only.
## `ids`: optional stable vertex ids (0 = use the position).
func add_way(points: PackedVector3Array, attrs: Dictionary, ids: PackedInt64Array = PackedInt64Array()) -> void:
	if points.size() < 2:
		return
	var keys := PackedInt64Array()
	var pts := PackedVector3Array()
	for i: int in points.size():
		var k: int = ids[i] if i < ids.size() and ids[i] != 0 else pos_key(points[i])
		if not keys.is_empty() and keys[keys.size() - 1] == k:
			continue
		keys.append(k)
		pts.append(points[i])
		if not _vpos.has(k):
			_vpos[k] = points[i]
	if pts.size() < 2:
		return
	var kind: int = attrs.get("kind", RoadGraph.KIND_ROAD)
	var car: bool = attrs.get("car", kind == RoadGraph.KIND_ROAD)
	var w := {
		"pts": pts, "keys": keys, "kind": kind, "car": car,
		"nf": maxi(int(attrs.get("lanes_fwd", 1)), 0), "nb": maxi(int(attrs.get("lanes_back", 1 if car else 0)), 0),
		"lw": float(attrs.get("lane_width", 3.2)), "speed": float(attrs.get("speed", 13.9)),
		"surface": int(attrs.get("surface", 0)), "flags": int(attrs.get("flags", 0)),
		"rank": int(attrs.get("rank", 2)), "sidewalks": int(attrs.get("sidewalks", 0)),
		"width": float(attrs.get("width", 2.0)), "bike_only": bool(attrs.get("bike_only", false)),
		"median": maxf(float(attrs.get("median", 0.0)), 0.0),
	}
	if car and w.nf + w.nb == 0:
		w.nf = 1
	_ways.append(w)


func way_count() -> int:
	return _ways.size()


## Marks the vertex at `pos` (or with stable id `id`) as signal controlled.
func mark_signal(pos: Vector3, id: int = 0) -> void:
	_signal[id if id != 0 else pos_key(pos)] = true


## Marks the way vertex nearest to `pos` (within `tol` metres) as signal
## controlled. Returns false if there is none. Call after auto_intersect().
func mark_signal_near(pos: Vector3, tol: float = 6.0) -> bool:
	var best := tol
	var best_key := 0
	var found := false
	for w: Dictionary in _ways:
		if not w.car:
			continue
		var pts: PackedVector3Array = w.pts
		var keys: PackedInt64Array = w.keys
		for i: int in pts.size():
			var d := Vector2(pts[i].x - pos.x, pts[i].z - pos.z).length()
			if d <= best:
				best = d
				best_key = keys[i]
				found = true
	if found:
		_signal[best_key] = true
	return found


## Inserts shared vertices where ways cross or touch without one (hand-authored
## hints, skeleton output). `tol`: an endpoint this close to another way's
## segment is snapped onto it. O(n^2) over segments: small inputs only.
func auto_intersect(tol: float = 1.0) -> void:
	var n := _ways.size()
	var inserts: Array = []      # per way: Array of [param (segment index + t), Vector3]
	var replace: Array = []      # per way: { vertex index: Vector3 }
	inserts.resize(n)
	replace.resize(n)
	for i: int in n:
		inserts[i] = []
		replace[i] = {}
	for a: int in n:
		var pa: PackedVector3Array = _ways[a].pts
		for b: int in range(a + 1, n):
			var pb: PackedVector3Array = _ways[b].pts
			for i: int in pa.size() - 1:
				var a0 := Vector2(pa[i].x, pa[i].z)
				var a1 := Vector2(pa[i + 1].x, pa[i + 1].z)
				for j: int in pb.size() - 1:
					var b0 := Vector2(pb[j].x, pb[j].z)
					var b1 := Vector2(pb[j + 1].x, pb[j + 1].z)
					var hit: Variant = Geometry2D.segment_intersects_segment(a0, a1, b0, b1)
					if hit != null:
						var h: Vector2 = hit
						var ta := a0.distance_to(h) / maxf(a0.distance_to(a1), 0.0001)
						var tb := b0.distance_to(h) / maxf(b0.distance_to(b1), 0.0001)
						var p3 := Vector3(h.x, lerpf(pa[i].y, pa[i + 1].y, ta), h.y)
						(inserts[a] as Array).append([i + ta, p3])
						(inserts[b] as Array).append([j + tb, p3])
						continue
					# a way END close to the other way's segment: snap it on
					if i == 0:
						_snap_end(a, 0, a0, pa[0].y, b, j, b0, b1, tol, inserts, replace)
					if i == pa.size() - 2:
						_snap_end(a, pa.size() - 1, a1, pa[i + 1].y, b, j, b0, b1, tol, inserts, replace)
					if j == 0:
						_snap_end(b, 0, b0, pb[0].y, a, i, a0, a1, tol, inserts, replace)
					if j == pb.size() - 2:
						_snap_end(b, pb.size() - 1, b1, pb[j + 1].y, a, i, a0, a1, tol, inserts, replace)
	for wi: int in n:
		var ins: Array = inserts[wi]
		var rep: Dictionary = replace[wi]
		if ins.is_empty() and rep.is_empty():
			continue
		var w := _ways[wi]
		var src: PackedVector3Array = w.pts
		var all: Array = []
		for i: int in src.size():
			all.append([float(i), rep.get(i, src[i])])
		all.append_array(ins)
		all.sort_custom(func(x: Array, y: Array) -> bool: return x[0] < y[0])
		var keys := PackedInt64Array()
		var pts := PackedVector3Array()
		for q: Array in all:
			var p: Vector3 = q[1]
			var key := pos_key(p)
			if not keys.is_empty() and keys[keys.size() - 1] == key:
				continue
			keys.append(key)
			pts.append(p)
			if not _vpos.has(key):
				_vpos[key] = p
		w.pts = pts
		w.keys = keys


func _snap_end(w: int, vi: int, p: Vector2, y: float, other: int, seg: int, s0: Vector2, s1: Vector2, tol: float, inserts: Array, replace: Array) -> void:
	var c := Geometry2D.get_closest_point_to_segment(p, s0, s1)
	if c.distance_to(p) > tol:
		return
	var t := s0.distance_to(c) / maxf(s0.distance_to(s1), 0.0001)
	var p3 := Vector3(c.x, y, c.y)
	(replace[w] as Dictionary)[vi] = p3
	(inserts[other] as Array).append([seg + t, p3])


# ================================================================== build ====

func build() -> RoadGraph:
	_split_ways()
	_collect_car_nodes()
	_merge_clusters()
	_propagate_signals()
	_classify_nodes()
	_make_lanes()
	_make_connectors()
	_make_sidewalks()
	_make_paths()
	graph.finalize()
	if mark_main_network:
		var st := RoadGraphStats.analyse(graph, true)
		stats["largest_scc_share"] = st.largest_scc_share
		stats["sinks"] = st.sinks
	stats["ways"] = _ways.size()
	stats["segments"] = _segs.size()
	stats["nodes"] = graph.node_count()
	stats["edges"] = graph.edge_count()
	stats["junctions"] = _junction_count
	stats["signals"] = graph.signal_count()
	graph.meta["stats"] = stats
	return graph


func _find(k: int) -> int:
	var r := k
	while _parent.has(r):
		r = _parent[r]
	while _parent.has(k):
		var nx: int = _parent[k]
		_parent[k] = r
		k = nx
	return r


func _union(a: int, b: int) -> void:
	var ra := _find(a)
	var rb := _find(b)
	if ra != rb:
		_parent[rb] = ra
		if _signal.has(rb):
			_signal[ra] = true


func _split_ways() -> void:
	_vuse.clear()
	for w: Dictionary in _ways:
		var keys: PackedInt64Array = w.keys
		for i: int in keys.size():
			var k := keys[i]
			var add := 2 if (i == 0 or i == keys.size() - 1) else 1
			_vuse[k] = int(_vuse.get(k, 0)) + add
	var dropped := 0
	for w: Dictionary in _ways:
		var keys: PackedInt64Array = w.keys
		var pts: PackedVector3Array = w.pts
		var start := 0
		for i: int in range(1, keys.size()):
			var is_break := i == keys.size() - 1 or int(_vuse[keys[i]]) >= 2
			if not is_break:
				continue
			var sp := pts.slice(start, i + 1)
			var length := _poly_len(sp)
			if length < min_lane_piece:
				_union(keys[start], keys[i])
				dropped += 1
			else:
				_segs.append({"way": w, "pts": sp, "keys": keys.slice(start, i + 1), "ka": keys[start], "kb": keys[i], "len": length, "car": w.car,
						"sb0": 0.0, "sb1": 0.0, "lf": PackedInt32Array(), "lb": PackedInt32Array(), "dead": false})
			start = i
	stats["zero_length_dropped"] = dropped


func _collect_car_nodes() -> void:
	_nodes.clear()
	for si: int in _segs.size():
		var s := _segs[si]
		if not s.car or s.dead:
			continue
		for end: int in 2:
			var k := _find(s.ka if end == 0 else s.kb)
			if not _nodes.has(k):
				_nodes[k] = {"arms": [], "pos": _vpos[k], "kind": 0, "members": 1}
			(_nodes[k].arms as Array).append({"seg": si, "end": end})


# Dual carriageways meet in clusters of junction vertices a few metres apart:
# collapse the short links so the cluster becomes one junction.
func _merge_clusters() -> void:
	var merged := 0
	for si: int in _segs.size():
		var s := _segs[si]
		if not s.car or s.len >= merge_junction_dist:
			continue
		if int(s.way.flags) & RoadGraph.EF_ROUNDABOUT:
			continue      # a small ring must stay a ring
		var ka := _find(s.ka)
		var kb := _find(s.kb)
		if ka == kb:
			s.dead = true
			continue
		if (_nodes[ka].arms as Array).size() >= 3 and (_nodes[kb].arms as Array).size() >= 3:
			# keep the cluster compact
			var pa: Vector3 = _nodes[ka].pos
			var pb: Vector3 = _nodes[kb].pos
			if pa.distance_to(pb) > merge_junction_dist * 1.5:
				continue
			s.dead = true
			var na: Dictionary = _nodes[ka]
			var nb: Dictionary = _nodes[kb]
			var ma: int = na.members
			var mb: int = nb.members
			_union(ka, kb)
			var arms: Array = na.arms
			arms.append_array(nb.arms)
			na.pos = (pa * ma + pb * mb) / float(ma + mb)
			na.members = ma + mb
			_nodes.erase(kb)
			merged += 1
	# drop arms of collapsed segments
	for k: int in _nodes:
		var arms: Array = _nodes[k].arms
		var keep: Array = []
		for a: Dictionary in arms:
			if not _segs[a.seg].dead:
				keep.append(a)
		_nodes[k].arms = keep
	stats["cluster_links_merged"] = merged


# OSM tags signals on the stop-line vertices of the approaches as often as on
# the junction itself: move such marks to the junction they belong to.
func _propagate_signals() -> void:
	var moved := 0
	for s: Dictionary in _segs:
		if not s.car or s.dead:
			continue
		var keys: PackedInt64Array = s.keys
		var pts: PackedVector3Array = s.pts
		var n := keys.size()
		var acc := 0.0
		for i: int in n:
			if i > 0:
				acc += pts[i].distance_to(pts[i - 1])
			if not _signal.has(keys[i]):
				continue
			var root := _find(keys[i])
			if _nodes.has(root) and (_nodes[root].arms as Array).size() >= 3:
				_signal[root] = true
				continue
			# nearest real junction along this segment
			var ka := _find(s.ka)
			var kb := _find(s.kb)
			var da := acc
			var db := float(s.len) - acc
			var best := -1
			if _nodes.has(ka) and (_nodes[ka].arms as Array).size() >= 3 and da <= signal_reach:
				best = ka
			if _nodes.has(kb) and (_nodes[kb].arms as Array).size() >= 3 and db <= signal_reach and (best < 0 or db < da):
				best = kb
			if best >= 0 and not _signal.has(best):
				_signal[best] = true
				moved += 1
	stats["signals_moved_to_junction"] = moved


static func _poly_len(p: PackedVector3Array) -> float:
	var l := 0.0
	for i: int in range(1, p.size()):
		l += p[i].distance_to(p[i - 1])
	return l


# Lanes of segment `s` that travel TOWARDS its end `end` / AWAY from it.
static func _n_in(s: Dictionary, end: int) -> int:
	return int(s.way.nf) if end == 1 else int(s.way.nb)


static func _n_out(s: Dictionary, end: int) -> int:
	return int(s.way.nb) if end == 1 else int(s.way.nf)


static func _carriageway(w: Dictionary) -> float:
	return float(w.lw) * (int(w.nf) + int(w.nb)) + float(w.get("median", 0.0))


# Unit flat direction pointing from the end vertex into the segment.
func _arm_dir(s: Dictionary, end: int) -> Vector3:
	var pts: PackedVector3Array = s.pts
	var n := pts.size()
	var origin := pts[0] if end == 0 else pts[n - 1]
	var want := minf(8.0, float(s.len) * 0.5)
	var acc := 0.0
	var p := origin
	for i: int in range(1, n):
		var q := pts[i] if end == 0 else pts[n - 1 - i]
		acc += q.distance_to(p)
		p = q
		if acc >= want:
			break
	var d := p - origin
	d.y = 0.0
	if d.length() < 0.001:
		return Vector3(1, 0, 0)
	return d.normalized()


func _classify_nodes() -> void:
	for k: int in _nodes:
		var nd: Dictionary = _nodes[k]
		var arms: Array = nd.arms
		var has_walk := false
		for a: Dictionary in arms:
			var s := _segs[a.seg]
			a["dir"] = _arm_dir(s, a.end)
			a["width"] = _carriageway(s.way)
			a["rank"] = int(s.way.rank) + (10 if (int(s.way.flags) & RoadGraph.EF_ROUNDABOUT) != 0 else 0)
			a["n_in"] = _n_in(s, a.end)
			a["n_out"] = _n_out(s, a.end)
			a["ang"] = atan2((a.dir as Vector3).z, (a.dir as Vector3).x)
			if int(s.way.sidewalks) != 0:
				has_walk = true
		arms.sort_custom(func(x: Dictionary, y: Dictionary) -> bool: return x.ang < y.ang)
		nd["walk"] = has_walk
		var deg := arms.size()
		# 0 dead end, 1 join, 2 junction
		if deg == 1:
			nd.kind = 0
			var s1 := _segs[arms[0].seg]
			var sb := 0.0
			if arms[0].n_in > 0 and arms[0].n_out > 0:
				sb = minf(6.0, float(s1.len) * 0.3)
			_set_sb(arms[0], sb)
			continue
		if deg == 2 and not _signal.has(k) and arms[0].seg != arms[1].seg:
			var a0: Dictionary = arms[0]
			var a1: Dictionary = arms[1]
			var turn := (a0.dir as Vector3).dot(a1.dir)
			# near-straight continuation with the same lanes: lanes simply join.
			# Real bends become a two-arm junction so they get rounded connectors.
			if a0.n_in == a1.n_out and a0.n_out == a1.n_in and turn < -0.9:
				nd.kind = 1
				_set_sb(a0, 0.0)
				_set_sb(a1, 0.0)
				continue
		nd.kind = 2
		for a: Dictionary in arms:
			var sb := 1.0
			var ua: Vector3 = a.dir
			for b: Dictionary in arms:
				if b == a:
					continue
				var ub: Vector3 = b.dir
				var c := clampf(ua.dot(ub), -1.0, 1.0)
				var th := acos(c)
				var need := 1.0
				if th > deg_to_rad(160.0):
					need = 1.0
				else:
					var sn := maxf(sin(th), 0.3)
					need = (float(b.width) * 0.5 + float(a.width) * 0.5 * maxf(c, 0.0)) / sn
				sb = maxf(sb, need)
			# arms of merged clusters start away from the cluster centre
			var s := _segs[a.seg]
			var endp: Vector3 = (s.pts as PackedVector3Array)[0] if a.end == 0 else (s.pts as PackedVector3Array)[(s.pts as PackedVector3Array).size() - 1]
			var off := (endp - (nd.pos as Vector3))
			off.y = 0.0
			sb = maxf(1.0, sb - maxf(0.0, off.dot(ua)))
			sb = minf(sb, max_setback)
			var ring: bool = (int(s.way.flags) & RoadGraph.EF_ROUNDABOUT) != 0
			if ring:
				# keep as much of the ring as possible between its entries
				sb = minf(sb, maxf(2.0, float(s.way.lw) * 0.8))
			elif deg >= 3:
				sb += crossing_margin if has_walk else 1.0
			else:
				sb += bend_radius      # two-arm bend: room for a drivable inner radius
			_set_sb(a, sb)


func _set_sb(arm: Dictionary, sb: float) -> void:
	var s := _segs[arm.seg]
	sb = minf(sb, float(s.len) * 0.45)
	arm["sb"] = sb
	if arm.end == 0:
		s.sb0 = sb
	else:
		s.sb1 = sb


# Sub-polyline of `pts` between arc lengths a and b.
static func _trim(pts: PackedVector3Array, a: float, b: float) -> PackedVector3Array:
	var out := PackedVector3Array()
	var acc := 0.0
	for i: int in range(1, pts.size()):
		var p0 := pts[i - 1]
		var p1 := pts[i]
		var l := p0.distance_to(p1)
		var s0 := acc
		var s1 := acc + l
		if l > 0.00001 and s1 >= a and s0 <= b:
			if out.is_empty():
				out.append(p0.lerp(p1, clampf((a - s0) / l, 0.0, 1.0)))
			if s1 <= b:
				out.append(p1)
			else:
				out.append(p0.lerp(p1, clampf((b - s0) / l, 0.0, 1.0)))
				break
		acc = s1
	if out.size() < 2:
		out.clear()
		out.append(pts[0])
		out.append(pts[pts.size() - 1])
	return out


## Offsets a polyline sideways: positive = LEFT of its direction (x/z plane).
static func offset_polyline(pts: PackedVector3Array, off: float) -> PackedVector3Array:
	var out := PackedVector3Array()
	var n := pts.size()
	out.resize(n)
	for i: int in n:
		var d0 := (pts[i] - pts[maxi(i - 1, 0)])
		var d1 := (pts[mini(i + 1, n - 1)] - pts[i])
		d0.y = 0.0
		d1.y = 0.0
		if d0.length_squared() < 0.000001:
			d0 = d1
		if d1.length_squared() < 0.000001:
			d1 = d0
		d0 = d0.normalized()
		d1 = d1.normalized()
		var t := (d0 + d1)
		if t.length_squared() < 0.0001:
			t = d0
		t = t.normalized()
		var nrm := Vector3(t.z, 0.0, -t.x)
		var n0 := Vector3(d0.z, 0.0, -d0.x)
		var scale := 1.0 / maxf(nrm.dot(n0), 0.5)
		out[i] = pts[i] + nrm * (off * scale)
	return out


static func _left(d: Vector3) -> Vector3:
	return Vector3(d.z, 0.0, -d.x)


func _lane_flags(w: Dictionary) -> int:
	var f := int(w.flags) & (RoadGraph.EF_ARTERIAL | RoadGraph.EF_BRIDGE | RoadGraph.EF_TUNNEL | RoadGraph.EF_ROUNDABOUT)
	f |= RoadGraph.EF_CAR_OK
	if int(w.nb) == 0 or int(w.nf) == 0:
		f |= RoadGraph.EF_ONEWAY
	return f


func _make_lanes() -> void:
	for si: int in _segs.size():
		var s := _segs[si]
		if not s.car or s.dead:
			continue
		var w: Dictionary = s.way
		var cw := _carriageway(w)
		var lw: float = w.lw
		var centre := _trim(s.pts, s.sb0, float(s.len) - float(s.sb1))
		var ka := _find(s.ka)
		var kb := _find(s.kb)
		var flags := _lane_flags(w)
		var lf := PackedInt32Array()
		var lb := PackedInt32Array()
		for dir: int in 2:
			var count: int = w.nf if dir == 0 else w.nb
			for i: int in count:
				var off := cw * 0.5 - lw * (i + 0.5)
				var pts := offset_polyline(centre, off if dir == 0 else -off)
				if dir == 1:
					pts.reverse()
				var k_from := ka if dir == 0 else kb
				var k_to := kb if dir == 0 else ka
				var end_from := 0 if dir == 0 else 1
				var n_from := _lane_node(k_from, si, end_from, false, i, pts[0], off)
				var n_to := _lane_node(k_to, si, 1 - end_from, true, i, pts[pts.size() - 1], off)
				pts[0] = graph.node_position(n_from)
				pts[pts.size() - 1] = graph.node_position(n_to)
				var e := graph.add_edge(n_from, n_to, pts, w.kind, w.speed, lw, w.surface, flags)
				graph.set_edge_road(e, si)
				if dir == 0:
					lf.append(e)
				else:
					lb.append(e)
		for list: PackedInt32Array in [lf, lb]:
			for i: int in list.size():
				graph.set_neighbours(list[i], list[i - 1] if i > 0 else -1, list[i + 1] if i + 1 < list.size() else -1)
		# opposite: pair lanes counted from the centre line
		var nf := lf.size()
		var nb := lb.size()
		if nf > 0 and nb > 0:
			for i: int in nf:
				var from_centre := nf - 1 - i
				graph._e_opp[lf[i]] = lb[maxi(nb - 1 - from_centre, 0)]
			for i: int in nb:
				var from_centre := nb - 1 - i
				graph._e_opp[lb[i]] = lf[maxi(nf - 1 - from_centre, 0)]
		s.lf = lf
		s.lb = lb


# Graph node for a lane end. Join vertices share nodes between the two
# segments; their position is mitred between the two directions. `off` is the
# lane's offset to the LEFT of its direction of travel.
func _lane_node(key: int, seg: int, end: int, incoming: bool, lane: int, pos: Vector3, off: float) -> int:
	var nd: Dictionary = _nodes[key]
	if int(nd.kind) != 1:
		return graph.add_node(pos)
	var arms: Array = nd.arms
	var first: bool = arms[0].seg == seg and arms[0].end == end
	# flow 0: arms[0] -> arms[1]
	var flow := 0 if (first == incoming) else 1
	var jk := [key, flow, lane]
	if _join_nodes.has(jk):
		return _join_nodes[jk]
	var d_in: Vector3 = -(arms[0].dir as Vector3) if flow == 0 else -(arms[1].dir as Vector3)
	var d_out: Vector3 = (arms[1].dir as Vector3) if flow == 0 else (arms[0].dir as Vector3)
	var t := d_in + d_out
	if t.length_squared() < 0.0001:
		t = d_in
	t = t.normalized()
	var nrm := _left(t)
	var scale := 1.0 / maxf(nrm.dot(_left(d_in)), 0.5)
	var base: Vector3 = _vpos[key] if _vpos.has(key) else (nd.pos as Vector3)
	var p := base + nrm * (off * scale)
	p.y = pos.y
	var n := graph.add_node(p)
	_join_nodes[jk] = n
	return n


# ------------------------------------------------------------- connectors ----

func _make_connectors() -> void:
	for k: int in _nodes:
		var nd: Dictionary = _nodes[k]
		if int(nd.kind) == 1:
			continue
		var arms: Array = nd.arms
		if int(nd.kind) == 0:
			_dead_end(nd, arms[0])
			continue
		var jid := _junction_count
		_junction_count += 1
		nd["jid"] = jid
		var conns: Array[Dictionary] = []     # { e, a (arm idx), b, turn }
		var max_rank := -1
		var min_rank := 999
		for a: Dictionary in arms:
			max_rank = maxi(max_rank, a.rank)
			min_rank = mini(min_rank, a.rank)
		var signalised := _signal.has(k) and arms.size() >= 3
		# T-junction rule for equal ranks: the stem gives way
		var stem := -1
		if arms.size() == 3 and max_rank == min_rank:
			for i: int in 3:
				var u0: Vector3 = arms[(i + 1) % 3].dir
				var u1: Vector3 = arms[(i + 2) % 3].dir
				if u0.dot(u1) < -0.85:
					stem = i
		for ai: int in arms.size():
			var a: Dictionary = arms[ai]
			a["level"] = 2 if int(a.rank) == max_rank else 1
			if ai == stem:
				a["level"] = 1
			elif stem >= 0:
				a["level"] = 2
			if int(a.n_in) == 0:
				continue
			_connect_arm(nd, ai, conns, jid)
		_conflicts(arms, conns, signalised)
		if signalised:
			_signalise(nd, arms)
		else:
			for a: Dictionary in arms:
				if int(a.level) == 1 and (max_rank != min_rank or stem >= 0):
					for e: int in _in_lanes(a):
						graph.set_edge_flags(e, graph.edge_flags(e) | RoadGraph.EF_GIVE_WAY)
		for a: Dictionary in arms:
			for e: int in _in_lanes(a):
				graph.set_edge_junction(e, jid)


func _is_ring(arm: Dictionary) -> bool:
	return (int(_segs[arm.seg].way.flags) & RoadGraph.EF_ROUNDABOUT) != 0


func _in_lanes(arm: Dictionary) -> PackedInt32Array:
	var s := _segs[arm.seg]
	return s.lf if arm.end == 1 else s.lb


func _out_lanes(arm: Dictionary) -> PackedInt32Array:
	var s := _segs[arm.seg]
	return s.lb if arm.end == 1 else s.lf


func _dead_end(_nd: Dictionary, arm: Dictionary) -> void:
	var ins := _in_lanes(arm)
	var outs := _out_lanes(arm)
	if ins.is_empty() or outs.is_empty():
		return
	var e_in := ins[ins.size() - 1]
	var e_out := outs[outs.size() - 1]
	var c := _bezier(e_in, e_out, true)
	var e := graph.add_edge(graph.edge_to(e_in), graph.edge_from(e_out), c, graph.edge_kind(e_in),
			minf(graph.edge_speed_limit(e_in), 4.0), graph.edge_width(e_in), graph.edge_surface(e_in),
			(graph.edge_flags(e_in) & ~RoadGraph.EF_ONEWAY) | RoadGraph.EF_JUNCTION | RoadGraph.EF_DEAD_END)
	graph.set_edge_turn(e, RoadGraph.TURN_UTURN)
	# the other lanes merge into the turning lane's connector start: give them a way out too
	for i: int in ins.size() - 1:
		var c2 := _bezier(ins[i], e_out, true)
		var e2 := graph.add_edge(graph.edge_to(ins[i]), graph.edge_from(e_out), c2, graph.edge_kind(e_in),
				minf(graph.edge_speed_limit(e_in), 4.0), graph.edge_width(e_in), graph.edge_surface(e_in),
				(graph.edge_flags(e_in) & ~RoadGraph.EF_ONEWAY) | RoadGraph.EF_JUNCTION | RoadGraph.EF_DEAD_END)
		graph.set_edge_turn(e2, RoadGraph.TURN_UTURN)
		graph.add_conflict(e2, e, RoadGraph.REL_EQUAL)


func _bezier(e_in: int, e_out: int, uturn: bool = false) -> PackedVector3Array:
	var p0 := graph.node_position(graph.edge_to(e_in))
	var p3 := graph.node_position(graph.edge_from(e_out))
	var d0 := graph.sample_dir(e_in, graph.edge_length(e_in))
	var d3 := graph.sample_dir(e_out, 0.0)
	var dist := p0.distance_to(p3)
	var out := PackedVector3Array()
	var straight := d0.dot(d3) > 0.985 and (p3 - p0).normalized().dot(d0) > 0.985
	if straight or dist < 0.5:
		out.append(p0)
		out.append(p3)
		return out
	var h := dist * 0.42
	if uturn:
		h = maxf(dist * 1.2, 4.0)
	else:
		# tangent handles reaching towards the intersection of the two lane axes
		var h0 := _ray_hit(p0, d0, p3, d3)
		var h1 := _ray_hit(p3, -d3, p0, -d0)
		if h0 > 0.0 and h1 > 0.0:
			var c1x := p0 + d0 * minf(h0, dist) * 0.62
			var c2x := p3 - d3 * minf(h1, dist) * 0.62
			return _bez_pts(p0, c1x, c2x, p3, 9)
	return _bez_pts(p0, p0 + d0 * h, p3 - d3 * h, p3, 9)


# distance along ray (p, d) to its crossing with line (q, e) in x/z; <= 0 if none
static func _ray_hit(p: Vector3, d: Vector3, q: Vector3, e: Vector3) -> float:
	var den := d.x * e.z - d.z * e.x
	if absf(den) < 0.05:
		return -1.0
	return ((q.x - p.x) * e.z - (q.z - p.z) * e.x) / den


static func _bez_pts(p0: Vector3, c1: Vector3, c2: Vector3, p3: Vector3, n: int) -> PackedVector3Array:
	var out := PackedVector3Array()
	for i: int in n:
		var t := float(i) / (n - 1)
		var u := 1.0 - t
		out.append(p0 * (u * u * u) + c1 * (3.0 * u * u * t) + c2 * (3.0 * u * t * t) + p3 * (t * t * t))
	return out


# Signed turn angle from travelling along d_in to d_out: > 0 = left.
static func _turn_angle(d_in: Vector3, d_out: Vector3) -> float:
	var c := clampf(d_in.dot(d_out), -1.0, 1.0)
	var l := _left(d_in).dot(d_out)
	return acos(c) * (1.0 if l >= 0.0 else -1.0)


static func _turn_of(ang: float) -> int:
	var a := absf(ang)
	if a < deg_to_rad(35.0):
		return RoadGraph.TURN_STRAIGHT
	if a > deg_to_rad(155.0):
		return RoadGraph.TURN_UTURN
	return RoadGraph.TURN_LEFT if ang > 0.0 else RoadGraph.TURN_RIGHT


func _connect_arm(nd: Dictionary, ai: int, conns: Array[Dictionary], jid: int) -> void:
	var arms: Array = nd.arms
	var a: Dictionary = arms[ai]
	var ins := _in_lanes(a)
	var n_in := ins.size()
	var d_in: Vector3 = -(a.dir as Vector3)
	var a_ring := _is_ring(a)
	# targets sorted from the most-left to the most-right
	var targets: Array[Dictionary] = []
	var uturns: Array[Dictionary] = []
	for bi: int in arms.size():
		var b: Dictionary = arms[bi]
		if int(b.n_out) == 0:
			continue
		if bi == ai:
			continue
		var ang := _turn_angle(d_in, b.dir)
		var t := {"b": bi, "ang": ang, "turn": _turn_of(ang)}
		if a_ring:
			# staying on the ring is "straight"; anything else leaves it to the left
			t.turn = RoadGraph.TURN_STRAIGHT if _is_ring(b) else RoadGraph.TURN_LEFT
		elif _is_ring(b):
			t.turn = RoadGraph.TURN_LEFT
		if int(t.turn) == RoadGraph.TURN_UTURN:
			uturns.append(t)
		else:
			targets.append(t)
	if targets.is_empty():
		targets = uturns
	if targets.is_empty():
		# nothing but the way back: U-turn onto the own carriageway
		if int(a.n_out) > 0:
			targets.append({"b": ai, "ang": PI, "turn": RoadGraph.TURN_UTURN})
		else:
			return
	targets.sort_custom(func(x: Dictionary, y: Dictionary) -> bool: return x.ang > y.ang)
	var has_right := false
	var has_left := false
	for t: Dictionary in targets:
		if int(t.turn) == RoadGraph.TURN_RIGHT:
			has_right = true
		elif int(t.turn) == RoadGraph.TURN_LEFT:
			has_left = true
	var used := PackedByteArray()
	used.resize(n_in)
	var pairs: Array = []      # [in lane idx, target, out lane idx]
	for t: Dictionary in targets:
		var outs := _out_lanes(arms[t.b])
		var n_out := outs.size()
		match int(t.turn):
			RoadGraph.TURN_STRAIGHT:
				for i: int in n_in:
					# more lanes in than out: the centre lane becomes a right-turn-only lane
					if n_in > n_out and i == n_in - 1 and has_right:
						continue
					pairs.append([i, t, mini(i, n_out - 1)])
					used[i] = 1
			RoadGraph.TURN_LEFT:
				if a_ring or _is_ring(arms[t.b]):
					# every ring lane may exit, every approach lane may enter
					for i: int in n_in:
						pairs.append([i, t, mini(i, n_out - 1)])
						used[i] = 1
				else:
					pairs.append([0, t, 0])
					used[0] = 1
			_:
				pairs.append([n_in - 1, t, n_out - 1])
				used[n_in - 1] = 1
	# every lane needs a way out
	for i: int in n_in:
		if used[i] != 0:
			continue
		var best: Dictionary = targets[0]
		var best_cost := INF
		for t: Dictionary in targets:
			# prefer the straightest
			var cost := absf(t.ang)
			if cost < best_cost:
				best_cost = cost
				best = t
		var n_out := _out_lanes(arms[best.b]).size()
		pairs.append([i, best, clampi(i, 0, n_out - 1)])
	for p: Array in pairs:
		var t: Dictionary = p[1]
		var e_in := ins[p[0]]
		var e_out := _out_lanes(arms[t.b])[p[2]]
		var turn: int = t.turn
		var pts := _bezier(e_in, e_out, turn == RoadGraph.TURN_UTURN)
		var flags := (graph.edge_flags(e_in) | RoadGraph.EF_JUNCTION) & ~(RoadGraph.EF_ONEWAY | RoadGraph.EF_BRIDGE | RoadGraph.EF_TUNNEL)
		var e := graph.add_edge(graph.edge_to(e_in), graph.edge_from(e_out), pts, graph.edge_kind(e_in),
				minf(graph.edge_speed_limit(e_in), graph.edge_speed_limit(e_out)),
				minf(graph.edge_width(e_in), graph.edge_width(e_out)), graph.edge_surface(e_in), flags)
		graph.set_edge_turn(e, turn)
		graph.set_edge_junction(e, jid)
		conns.append({"e": e, "a": ai, "b": t.b, "turn": turn, "in": e_in, "out": e_out})


# Two connectors conflict when their centre lines come closer than a car
# width anywhere (crossing or merging), unless they leave the same lane.
func _conflicts(arms: Array, conns: Array[Dictionary], signalised: bool) -> void:
	var n := conns.size()
	for i: int in n:
		var ci := conns[i]
		for j: int in range(i + 1, n):
			var cj := conns[j]
			if ci.in == cj.in:
				continue
			var same_out: bool = ci.out == cj.out
			if not same_out and not _paths_touch(ci.e, cj.e, conflict_dist):
				continue
			var rel := _relation(arms, ci, cj, signalised)
			graph.add_conflict(ci.e, cj.e, rel)


func _paths_touch(a: int, b: int, dist: float) -> bool:
	var na := graph.edge_point_count(a)
	var nb := graph.edge_point_count(b)
	var d2 := dist * dist
	for i: int in na - 1:
		var a0 := graph.edge_point(a, i)
		var a1 := graph.edge_point(a, i + 1)
		for j: int in nb - 1:
			var b0 := graph.edge_point(b, j)
			var b1 := graph.edge_point(b, j + 1)
			var pr := Geometry3D.get_closest_points_between_segments(a0, a1, b0, b1)
			if pr[0].distance_squared_to(pr[1]) < d2:
				return true
	return false


# Relation of connector ci towards cj.
func _relation(arms: Array, ci: Dictionary, cj: Dictionary, signalised: bool) -> int:
	var ai: Dictionary = arms[ci.a]
	var aj: Dictionary = arms[cj.a]
	if ci.a == cj.a:
		return RoadGraph.REL_EQUAL
	if not signalised and int(ai.level) != int(aj.level):
		return RoadGraph.REL_PRIORITY if int(ai.level) > int(aj.level) else RoadGraph.REL_YIELD
	var di: Vector3 = -(ai.dir as Vector3)
	var dj: Vector3 = -(aj.dir as Vector3)
	var opposing := di.dot(dj) < -0.7
	var ti: int = ci.turn
	var tj: int = cj.turn
	if opposing:
		# turning right (across the oncoming stream) gives way to straight / left
		var wi := ti == RoadGraph.TURN_RIGHT or ti == RoadGraph.TURN_UTURN
		var wj := tj == RoadGraph.TURN_RIGHT or tj == RoadGraph.TURN_UTURN
		if wi and not wj:
			return RoadGraph.REL_YIELD
		if wj and not wi:
			return RoadGraph.REL_PRIORITY
		return RoadGraph.REL_EQUAL
	if signalised:
		return RoadGraph.REL_EQUAL
	# give way to the right: j approaches from i's right when it travels towards i's left
	var side := _left(di).dot(dj)
	if side > 0.3:
		return RoadGraph.REL_YIELD
	if side < -0.3:
		return RoadGraph.REL_PRIORITY
	return RoadGraph.REL_EQUAL


func _signalise(nd: Dictionary, arms: Array) -> void:
	# phase groups by approach axis, starting from the widest / highest ranked arm
	var order: Array = []
	for i: int in arms.size():
		if int(arms[i].n_in) > 0:
			order.append(i)
	if order.is_empty():
		return
	order.sort_custom(func(x: int, y: int) -> bool:
		var ax: Dictionary = arms[x]
		var ay: Dictionary = arms[y]
		if ax.rank != ay.rank:
			return ax.rank > ay.rank
		if ax.width != ay.width:
			return ax.width > ay.width
		return x < y)
	var axes: Array[Vector3] = []
	for i: int in arms.size():
		arms[i]["group"] = -1
	for i: int in order:
		var d: Vector3 = arms[i].dir
		var g := -1
		for gi: int in axes.size():
			if absf(axes[gi].dot(d)) > 0.7:
				g = gi
				break
		if g < 0:
			if axes.size() < 4:
				axes.append(d)
				g = axes.size() - 1
			else:
				g = axes.size() - 1
		arms[i].group = g
	var groups := axes.size()
	var app := PackedInt32Array()
	var grp := PackedByteArray()
	for i: int in order:
		for e: int in _in_lanes(arms[i]):
			app.append(e)
			grp.append(arms[i].group)
	# arms without incoming lanes take the group of the arm most collinear with them
	for i: int in arms.size():
		if int(arms[i].group) < 0:
			var best := 0
			var bd := -1.0
			for gi: int in axes.size():
				var dd := absf(axes[gi].dot(arms[i].dir))
				if dd > bd:
					bd = dd
					best = gi
			arms[i].group = best
	var centre := graph.add_node(nd.pos)
	nd["signal"] = graph.add_signal(centre, app, grp, groups)
	nd["groups"] = groups


# -------------------------------------------------------------- sidewalks ----

func _make_sidewalks() -> void:
	var any := false
	for s: Dictionary in _segs:
		if s.car and not s.dead and int(s.way.sidewalks) != 0:
			any = true
			break
	if not any:
		return
	# corner nodes: one between each pair of angularly adjacent arms
	for k: int in _nodes:
		var nd: Dictionary = _nodes[k]
		var arms: Array = nd.arms
		var n := arms.size()
		var corners: Array = []
		corners.resize(n)        # corner i sits between arm i and arm (i + 1) % n (increasing angle)
		for i: int in n:
			var a: Dictionary = arms[i]
			var b: Dictionary = arms[(i + 1) % n]
			# increasing atan2(z, x) angle turns from +x towards +z: that is the
			# RIGHT-hand side of arm a's outward direction and the LEFT of b's.
			var wa := _side_has(a, false)
			var wb := _side_has(b, true)
			if not wa and not wb:
				corners[i] = null
				continue
			var oa := float(a.width) * 0.5 + footpath_gap + footpath_width * 0.5
			var ob := float(b.width) * 0.5 + footpath_gap + footpath_width * 0.5
			var ua: Vector3 = a.dir
			var ub: Vector3 = b.dir
			var base: Vector3 = nd.pos
			var pa := base - _left(ua) * oa
			var pb := base + _left(ub) * ob
			var pos := (pa + pb) * 0.5
			if n == 1:
				pos = base - ua * (footpath_gap + footpath_width * 0.5)
			else:
				var den := ua.x * ub.z - ua.z * ub.x
				if absf(den) > 0.2:
					var t := ((pb.x - pa.x) * ub.z - (pb.z - pa.z) * ub.x) / den
					pos = pa + ua * clampf(t, -30.0, 30.0)
			pos.y = base.y
			corners[i] = {"node": graph.add_node(pos), "pos": pos}
		nd["corners"] = corners
	# footpaths along the segments
	for si: int in _segs.size():
		var s := _segs[si]
		if not s.car or s.dead or int(s.way.sidewalks) == 0:
			continue
		var w: Dictionary = s.way
		var off := _carriageway(w) * 0.5 + footpath_gap + footpath_width * 0.5
		var centre := _trim(s.pts, s.sb0, float(s.len) - float(s.sb1))
		for side: int in 2:
			if (int(w.sidewalks) & (SIDE_LEFT if side == 0 else SIDE_RIGHT)) == 0:
				continue
			var pts := offset_polyline(centre, off if side == 0 else -off)
			var c0 := _corner_for(si, 0, side == 0)
			var c1 := _corner_for(si, 1, side == 0)
			if c0.is_empty() or c1.is_empty():
				continue
			var full := PackedVector3Array()
			full.append(c0.pos)
			full.append_array(pts)
			full.append(c1.pos)
			_path_pair(c0.node, c1.node, full, RoadGraph.KIND_FOOTPATH, footpath_width, 3, 0, si)
	# crossings over every arm of a real junction
	for k: int in _nodes:
		var nd: Dictionary = _nodes[k]
		if int(nd.kind) != 2 or not nd.has("corners"):
			continue
		var arms: Array = nd.arms
		var n := arms.size()
		if n < 3:
			continue
		var corners: Array = nd.corners
		var cross := PackedInt32Array()
		var cgrp := PackedByteArray()
		for i: int in n:
			var c_right: Variant = corners[i]
			var c_left: Variant = corners[(i - 1 + n) % n]
			if c_right == null or c_left == null:
				continue
			var pts := PackedVector3Array()
			pts.append(c_left.pos)
			pts.append(c_right.pos)
			var es := _path_pair(c_left.node, c_right.node, pts, RoadGraph.KIND_CROSSING, 3.0, 2, 0, arms[i].seg)
			if nd.has("signal"):
				var groups: int = nd.groups
				for e: int in es:
					cross.append(e)
					cgrp.append((int(arms[i].group) + 1) % groups if groups > 1 else SignalControllerSet.GROUP_UNSIGNALISED)
		if nd.has("signal") and not cross.is_empty():
			var c: int = nd.signal
			graph.signal_crossing_edges[c] = cross
			graph.signal_crossing_group[c] = cgrp
			for e: int in cross:
				graph.set_edge_signal(e, c)
				graph.set_edge_flags(e, graph.edge_flags(e) | RoadGraph.EF_SIGNAL)


# Does arm (outward direction) have a footpath on its left / right?
func _side_has(arm: Dictionary, left_of_outward: bool) -> bool:
	var s := _segs[arm.seg]
	var sw := int(s.way.sidewalks)
	# outward direction equals the way direction at end 0, opposite at end 1
	var way_left := left_of_outward if arm.end == 0 else not left_of_outward
	return (sw & (SIDE_LEFT if way_left else SIDE_RIGHT)) != 0


# Corner record at `end` of segment `si` on the way's left / right side.
func _corner_for(si: int, end: int, way_left: bool) -> Dictionary:
	var s := _segs[si]
	var k := _find(s.ka if end == 0 else s.kb)
	var nd: Dictionary = _nodes[k]
	if not nd.has("corners"):
		return {}
	var arms: Array = nd.arms
	var n := arms.size()
	for i: int in n:
		if arms[i].seg == si and arms[i].end == end:
			var left_of_outward := way_left if end == 0 else not way_left
			# left of outward = corner before this arm (i - 1), right = corner i
			var c: Variant = (nd.corners as Array)[(i - 1 + n) % n] if left_of_outward else (nd.corners as Array)[i]
			return c if c != null else {}
	return {}


# Adds a bidirectional pair of pedestrian edges. Returns both edge ids.
func _path_pair(n0: int, n1: int, pts: PackedVector3Array, kind: int, width: float, surface: int, extra_flags: int, road: int = -1) -> PackedInt32Array:
	var flags := RoadGraph.EF_PED_OK | extra_flags
	var speed := 1.5 if kind != RoadGraph.KIND_STEPS else 0.8
	var a := graph.add_edge(n0, n1, pts, kind, speed, width, surface, flags)
	var rev := pts.duplicate()
	rev.reverse()
	var b := graph.add_edge(n1, n0, rev, kind, speed, width, surface, flags)
	graph.set_opposite(a, b)
	graph.set_edge_road(a, road)
	graph.set_edge_road(b, road)
	return PackedInt32Array([a, b])


# ------------------------------------------------------------------ paths ----

func _make_paths() -> void:
	for si: int in _segs.size():
		var s := _segs[si]
		if s.car or s.dead:
			continue
		var w: Dictionary = s.way
		var ka := _find(s.ka)
		var kb := _find(s.kb)
		if ka == kb and float(s.len) < 1.0:
			continue
		var pts: PackedVector3Array = s.pts
		var n0 := _path_node(ka, pts[1])
		var n1 := _path_node(kb, pts[pts.size() - 2])
		var full := pts.duplicate()
		full[0] = graph.node_position(n0)
		full[full.size() - 1] = graph.node_position(n1)
		var flags := 0
		if w.bike_only:
			flags = RoadGraph.EF_BIKE_ONLY
		flags |= int(w.flags) & (RoadGraph.EF_BRIDGE | RoadGraph.EF_TUNNEL)
		# a mapped path that runs onto a carriageway vertex crosses the road
		# there: the part over the carriageway becomes a KIND_CROSSING edge
		var cut0 := _road_half_width(ka) if crossings_from_paths and int(w.kind) != RoadGraph.KIND_CROSSING else 0.0
		var cut1 := _road_half_width(kb) if crossings_from_paths and int(w.kind) != RoadGraph.KIND_CROSSING else 0.0
		var total := _poly_len(full)
		if cut0 + cut1 > total - 1.0:
			if cut0 > 0.0 or cut1 > 0.0:
				_path_pair(n0, n1, full, RoadGraph.KIND_CROSSING, maxf(w.width, 2.5), 2, flags, si)
				stats["path_crossings"] = int(stats.get("path_crossings", 0)) + 1
				continue
		var a_node := n0
		var b_node := n1
		if cut0 > 0.0:
			var head := _trim(full, 0.0, cut0)
			var mid := graph.add_node(head[head.size() - 1])
			_path_pair(n0, mid, head, RoadGraph.KIND_CROSSING, maxf(w.width, 2.5), 2, flags, si)
			a_node = mid
			stats["path_crossings"] = int(stats.get("path_crossings", 0)) + 1
		if cut1 > 0.0:
			var tail := _trim(full, total - cut1, total)
			var mid1 := graph.add_node(tail[0])
			_path_pair(mid1, n1, tail, RoadGraph.KIND_CROSSING, maxf(w.width, 2.5), 2, flags, si)
			b_node = mid1
			stats["path_crossings"] = int(stats.get("path_crossings", 0)) + 1
		if cut0 > 0.0 or cut1 > 0.0:
			full = _trim(full, cut0, total - cut1)
		var es := _path_pair(a_node, b_node, full, w.kind, w.width, w.surface, flags, si)
		if w.bike_only:
			for e: int in es:
				graph.set_edge_flags(e, graph.edge_flags(e) & ~RoadGraph.EF_PED_OK)


# Half carriageway width (+ margin) at a road vertex that has no generated
# footpath corners, else 0.
func _road_half_width(key: int) -> float:
	if not _nodes.has(key):
		return 0.0
	var nd: Dictionary = _nodes[key]
	if nd.has("corners"):
		return 0.0
	var w := 0.0
	for a: Dictionary in nd.arms:
		w = maxf(w, float(a.get("width", 0.0)))
	return w * 0.5 + 0.8 if w > 0.0 else 0.0


# Path vertices that coincide with a road vertex attach to the generated
# footpath corner on the side the path arrives from, if any.
func _path_node(key: int, toward: Vector3) -> int:
	if _nodes.has(key) and (_nodes[key] as Dictionary).has("corners"):
		var best := INF
		var n := -1
		var idx := -1
		var corners: Array = _nodes[key].corners
		for i: int in corners.size():
			var c: Variant = corners[i]
			if c == null:
				continue
			var d := (c.pos as Vector3).distance_to(toward)
			if d < best:
				best = d
				n = c.node
				idx = i
		if n >= 0:
			_zebra(key, corners)
			return n
	if _path_nodes.has(key):
		return _path_nodes[key]
	var nn := graph.add_node(_vpos[key])
	_path_nodes[key] = nn
	return nn


# A path meeting a mid-block road vertex: link the two kerbs with an
# unsignalised crossing (once per vertex).
func _zebra(key: int, corners: Array) -> void:
	var nd: Dictionary = _nodes[key]
	if int(nd.kind) != 1 or nd.has("zebra") or corners.size() != 2:
		return
	if corners[0] == null or corners[1] == null:
		return
	nd["zebra"] = true
	var pts := PackedVector3Array([corners[0].pos, corners[1].pos])
	_path_pair(corners[0].node, corners[1].node, pts, RoadGraph.KIND_CROSSING, 3.0, 2, 0, (nd.arms as Array)[0].seg)
	stats["zebras"] = int(stats.get("zebras", 0)) + 1

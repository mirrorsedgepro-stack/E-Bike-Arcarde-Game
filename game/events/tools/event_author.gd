extends SceneTree
## Writes the shipped event definitions (res://data/events/*.tres) from the
## design table below. Street routes are searched on the map's own lane graph
## (the traffic graph: RoadGraph.find_path through the listed waypoints), so
## they follow real lanes in the legal direction; without the map data those
## events are left as they are on disk.
##
##   godot --headless --path game -s res://events/tools/event_author.gd            # write / update
##   godot --headless --path game -s res://events/tools/event_author.gd -- --dry   # print only
##   ... -- --only=tokyo_                                                          # ids with this prefix
##
## Medal targets and the `reference` block are NOT set here: an existing file
## keeps them, a new file gets placeholders. events/tools/event_measure.gd
## rides every event with the scripted rider and writes the real ones.

const OUT_DIR := "res://data/events"
const T := EventDef.Type

var _graphs := {}
var _dry := false
var _only := ""


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a == "--dry":
			_dry = true
		elif a.begins_with("--only="):
			_only = a.trim_prefix("--only=")
	_run.call_deferred()


func _run() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(OUT_DIR))
	var written := 0
	for row: Dictionary in _table():
		if not _only.is_empty() and not String(row.id).begins_with(_only):
			continue
		var def := _make(row)
		if def == null:
			print("SKIP  %s (map data for '%s' is not installed)" % [row.id, row.map])
			continue
		var why := def.validate()
		var length := EventCourse.route_length(def.route)
		print("%s  %-22s %-14s route %4d pts %7.1f m  marker %s  start %s yaw %.0f%s" % ["ok  " if why.is_empty() else "BAD ", def.id, def.type_id(),
				def.route.size(), length, def.marker_position.snapped(Vector3.ONE * 0.1), def.start_position.snapped(Vector3.ONE * 0.1),
				def.start_yaw_deg, "" if why.is_empty() else "  <- " + why])
		if not _dry and why.is_empty():
			var err := ResourceSaver.save(def, OUT_DIR.path_join(String(def.id) + ".tres"))
			if err != OK:
				print("  could not save: ", err)
			else:
				written += 1
	print("event_author: %d files written" % written)
	quit(0)


# ============================================================ design table ==
# Street events: `via` = waypoints the route passes (snapped to the nearest
# car lane heading the right way). `marker_side` = metres from the start to
# the left of the start heading (the kerb side; both maps drive on the left).

func _table() -> Array:
	return [
		# ---------------------------------------------------------- testbed ---
		{"id": &"testbed_strip_sprint", "map": &"testbed", "type": T.TIME_TRIAL, "order": 10,
			"title": "Strip Sprint", "description": "Flat out down the wheelie strip: 280 m, four gates.",
			"line": [Vector3(-20, 0, 10), Vector3(-20, 0, -270)], "marker": Vector3(-14, 0, 16),
			"spacing": 70.0, "gate_width": 8.0, "cash": [200, 90, 40], "xp": [300, 140, 60], "discipline": &"street_balance"},
		{"id": &"testbed_foam_session", "map": &"testbed", "type": T.STUNT_SESSION, "order": 20,
			"title": "Foam Pit Session", "description": "60 seconds on the foam ramp. Flights caught by the pit count at the sketchy-landing rate.",
			"start": Vector3(-258, 0, 50), "yaw": 0.0, "marker": Vector3(-250, 0, 56), "duration": 60.0,
			"cash": [300, 120, 50], "xp": [500, 220, 90], "discipline": &"mx_air", "pilot": "foam"},
		{"id": &"testbed_plaza_grind", "map": &"testbed", "type": T.GRIND, "order": 30,
			"title": "Long Bar", "description": "Longest single grind on the plaza's 32 m bar in 60 seconds.",
			"start": Vector3(60, 0, 50), "yaw": -90.0, "marker": Vector3(56, 0, 44), "duration": 60.0,
			"spot": &"pump_plaza_longbar_01", "cash": [250, 100, 40], "xp": [400, 180, 70], "discipline": &"rail_spot"},
		{"id": &"testbed_courier", "map": &"testbed", "type": T.DELIVERY, "order": 40,
			"title": "Test Parcel", "description": "Carry the parcel 280 m to the far end. Crashes cost time.",
			"line": [Vector3(12, 0, 24), Vector3(12, 0, -260)], "marker": Vector3(12, 0, 30),
			"cash": [200, 90, 40], "xp": [300, 140, 60], "discipline": &"street_balance"},

		# ------------------------------------------------------------ tokyo ---
		{"id": &"tokyo_cross_town", "map": &"tokyo", "type": T.TIME_TRIAL, "order": 10,
			"title": "Cross-Town Sprint", "description": "From the east side to the west side of the grid through seven junctions. Traffic does not stop for you.",
			"via": [Vector3(470, 0, 153.3), Vector3(100, 0, 153.3), Vector3(-138.1, 0, 60), Vector3(-250, 0, -4.3), Vector3(-370.5, 0, -120), Vector3(-440, 0, -300)],
			"spacing": 160.0, "cash": [900, 380, 150], "xp": [1300, 560, 220], "discipline": &"street_balance"},
		{"id": &"tokyo_station_loop", "map": &"tokyo", "type": T.TIME_TRIAL, "order": 20,
			"title": "Station Loop", "description": "Two laps of the block south-east of the station crossing: four left turns a lap.", "laps": 2, "loop": true,
			"via": [Vector3(60, 0, 153.3), Vector3(4.8, 0, 215), Vector3(110, 0, 278.6), Vector3(215, 0, 215)],
			"spacing": 130.0, "cash": [1100, 450, 180], "xp": [1500, 650, 250], "discipline": &"street_balance"},
		{"id": &"tokyo_street_session", "map": &"tokyo", "type": T.STUNT_SESSION, "order": 30,
			"title": "Main Street Session", "description": "60 seconds, any stunts, anywhere. Only banked combos count - and patrol cars are watching.",
			"lane": Vector3(-480, 0, 130.7), "toward": Vector3(500, 0, 130.7), "duration": 60.0,
			"cash": [800, 340, 130], "xp": [1200, 520, 200], "discipline": &"street_balance", "pilot": "wheelies"},
		{"id": &"tokyo_kerb_grind", "map": &"tokyo", "type": T.GRIND, "order": 40,
			"title": "Kerbside Bar", "description": "Longest single grind on the footpath flat bar in 60 seconds.",
			# the bar runs north from z = -170.8 at x = -16.8: the start is in line with it at the kerb, the ring on the footpath
			"start": Vector3(-16.8, 0.0, -164.0), "yaw": 0.0, "marker": Vector3(-20.5, 0.17, -168.7), "marker_radius": 1.3, "duration": 60.0,
			"spot": &"street_flatbar_01", "cash": [500, 210, 80], "xp": [800, 350, 140], "discipline": &"rail_spot"},
		{"id": &"tokyo_ledge_combo", "map": &"tokyo", "type": T.GRIND, "order": 45,
			"title": "Ledge Line", "description": "Best combo with a grind on the footpath ledge in it, in 60 seconds. Link tricks into and out of the grind.",
			"start": Vector3(-13.45, 0.0, -164.0), "yaw": 0.0, "marker": Vector3(-24.5, 0.17, -168.7), "marker_radius": 1.3, "duration": 60.0,
			"spot": &"street_ledge_01", "metric": &"combo", "cash": [600, 250, 100], "xp": [900, 400, 150], "discipline": &"rail_spot"},
		{"id": &"tokyo_courier", "map": &"tokyo", "type": T.DELIVERY, "order": 50,
			"title": "Rush Parcel", "description": "A parcel from the north-east corner to the south-west one. Any route. Every second with heat and every crash adds time.",
			"via": [Vector3(400, 0, -438.3), Vector3(-400, 0, 449.1)],
			"cash": [1000, 420, 160], "xp": [1400, 600, 230], "discipline": &"street_balance"},

		# -------------------------------------------------------- oran park ---
		{"id": &"oran_pump_laps", "map": &"oran_park", "type": T.TIME_TRIAL, "order": 10,
			"title": "Pump Track: Three Laps", "description": "Three laps of the pump track loop from a standing start.",
			"venue": &"pump_track", "layout": &"main", "laps": 3, "marker_from_spawn": Vector3(-9.0, 0.0, 2.0),
			"cash": [500, 210, 80], "xp": [800, 350, 140], "discipline": &"mx_air"},
		{"id": &"oran_circuit_lap", "map": &"oran_park", "type": T.TIME_TRIAL, "order": 20,
			"title": "Ironbark Hot Lap", "description": "One lap of the full circuit from the grid.",
			"venue": &"race_circuit", "layout": &"main", "laps": 1, "marker_from_spawn": Vector3(9.0, 0.0, 6.0),
			"cash": [1800, 750, 300], "xp": [2200, 950, 380], "discipline": &"street_balance"},
		{"id": &"oran_mx_lap", "map": &"oran_park", "type": T.TIME_TRIAL, "order": 30,
			"title": "Red Gum Moto", "description": "One lap of the MX track from the start gate.",
			"venue": &"mx_track", "layout": &"main", "laps": 1, "marker_from_spawn": Vector3(7.0, 0.0, 6.0),
			"cash": [1600, 680, 270], "xp": [2000, 860, 340], "discipline": &"mx_air"},
		{"id": &"oran_mx_session", "map": &"oran_park", "type": T.STUNT_SESSION, "order": 40,
			"title": "Red Gum Air Time", "description": "90 seconds on the MX track. Jumps, whips, scrubs: only banked combos count.",
			"venue": &"mx_track", "layout": &"main", "marker_from_spawn": Vector3(-7.0, 0.0, 6.0), "duration": 90.0,
			"cash": [1400, 600, 230], "xp": [1800, 780, 300], "discipline": &"mx_air", "pilot": "venue", "min_level": 3},
		{"id": &"oran_town_sprint", "map": &"oran_park", "type": T.TIME_TRIAL, "order": 50,
			"title": "Town Centre Sprint", "description": "From the town centre out to the edge of the estates, through the roundabouts.",
			"via": [Vector3(0, 0, 0), Vector3(520, 0, 900)],
			"spacing": 220.0, "cash": [1000, 420, 160], "xp": [1400, 600, 230], "discipline": &"street_balance"},
		{"id": &"oran_plaza_grind", "map": &"oran_park", "type": T.GRIND, "order": 60,
			"title": "Plaza Long Bar", "description": "Longest single grind on the 32 m bar of the pump plaza in 75 seconds.",
			"start": Vector3(30.5, 100.3, 108.5), "yaw": -90.0, "marker": Vector3(29.0, 100.3, 99.0), "marker_radius": 2.0, "duration": 75.0,
			"spot": &"pump_plaza_longbar_01", "cash": [600, 250, 100], "xp": [900, 400, 150], "discipline": &"rail_spot"},
		{"id": &"oran_courier", "map": &"oran_park", "type": T.DELIVERY, "order": 70,
			"title": "Northside Parcel", "description": "A parcel from the town centre to the estates in the north-west, 2.5 km by road. Any route. Every second with heat and every crash adds time.",
			"via": [Vector3(0, 0, 60), Vector3(-1000, 0, -1200)],
			"cash": [2200, 920, 360], "xp": [2600, 1100, 440], "discipline": &"street_balance", "min_level": 2},
	]


# ================================================================== builder ==

func _make(row: Dictionary) -> EventDef:
	var path := OUT_DIR.path_join(String(row.id) + ".tres")
	var def := EventDef.new()
	var old: EventDef = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as EventDef if FileAccess.file_exists(path) else null
	def.id = row.id
	def.title = row.title
	def.description = row.description
	def.map_id = row.map
	def.type = row.type
	def.order = int(row.get("order", 0))
	def.min_level = int(row.get("min_level", 1))
	def.laps = int(row.get("laps", 1))
	def.checkpoint_spacing = float(row.get("spacing", 150.0))
	def.gate_width = float(row.get("gate_width", 16.0))
	def.duration_s = float(row.get("duration", 60.0))
	def.spot_id = row.get("spot", &"")
	def.grind_metric = row.get("metric", EventDef.GRIND_DISTANCE)
	def.venue_id = row.get("venue", &"")
	def.layout_id = row.get("layout", &"")
	def.marker_from_spawn = row.get("marker_from_spawn", Vector3.ZERO)
	def.marker_radius = float(row.get("marker_radius", 2.5 if row.has("via") or row.has("lane") else 3.0))
	def.discipline = row.get("discipline", &"")
	def.cash = PackedInt32Array(row.get("cash", [600, 250, 100]))
	def.xp = PackedInt32Array(row.get("xp", [900, 400, 150]))
	if row.has("line"):
		var line: Array = row.line
		def.route = PackedVector3Array(line)
		_start_from_route(def)
		def.marker_position = row.get("marker", def.start_position)
	elif row.has("via"):
		var graph := _graph(row.map)
		if graph == null:
			return old
		def.route = _route(graph, row.via, bool(row.get("loop", false)))
		if def.route.size() < 2:
			print("  no route for %s" % row.id)
			return old
		_start_from_route(def)
		def.marker_position = _kerb_marker(graph, def)
	elif row.has("lane"):
		var graph := _graph(row.map)
		if graph == null:
			return old
		var e := _pick_edge(graph, row.lane, row.toward)
		if e < 0:
			return old
		var s := _closest_s(graph, e, row.lane)
		var p := _edge_point(graph, e, s)
		var q := _edge_point(graph, e, s + 2.0)
		def.start_position = p
		def.start_yaw_deg = _yaw(q - p)
		def.route = PackedVector3Array()
		def.marker_position = _kerb_marker(graph, def)
	else:
		def.start_position = row.get("start", Vector3.ZERO)
		def.start_yaw_deg = float(row.get("yaw", 0.0))
		def.marker_position = row.get("marker", def.start_position)
	# measured values survive a re-author
	if old != null and not old.reference.is_empty():
		def.medals = old.medals
		def.medals_by_tier = old.medals_by_tier
		def.reference = old.reference
	else:
		def.medals = PackedFloat32Array([60.0, 75.0, 90.0]) if def.is_timed() else PackedFloat32Array([3000.0, 2000.0, 1000.0])
		def.reference = {}
	if row.has("pilot"):
		def.reference["pilot"] = row.pilot
	return def


func _start_from_route(def: EventDef) -> void:
	def.start_position = def.route[0]
	var ahead := def.route[1]
	var cum := 0.0
	for i in range(1, def.route.size()):
		cum += def.route[i - 1].distance_to(def.route[i])
		ahead = def.route[i]
		if cum >= 4.0:
			break
	def.start_yaw_deg = _yaw(ahead - def.route[0])


## Yaw (degrees about +Y) of a transform whose -Z looks along `dir`.
static func _yaw(dir: Vector3) -> float:
	return snappedf(rad_to_deg(atan2(-dir.x, -dir.z)), 0.01)


func _graph(map_id: StringName) -> RoadGraph:
	if _graphs.has(map_id):
		return _graphs[map_id]
	var def := MapRegistry.get_map(map_id)
	var graph: RoadGraph = null
	if def != null and SimMapData.has_source(def):
		var data := SimMapData.for_map(def)
		graph = data.graph if data != null else null
	_graphs[map_id] = graph
	return graph


# ================================================================== routing ==

static func _edge_points(g: RoadGraph, e: int) -> PackedVector3Array:
	return g._pts.slice(g._e_pt0[e], g._e_pt0[e] + g._e_ptn[e])


static func _edge_point(g: RoadGraph, e: int, s: float) -> Vector3:
	var pts := _edge_points(g, e)
	var cum := PackedFloat32Array()
	cum.resize(pts.size())
	for i in range(1, pts.size()):
		cum[i] = cum[i - 1] + pts[i - 1].distance_to(pts[i])
	return EventCourse.point_at(pts, cum, clampf(s, 0.0, cum[pts.size() - 1]))


static func _closest_s(g: RoadGraph, e: int, pos: Vector3) -> float:
	var pts := _edge_points(g, e)
	var best := 0.0
	var best_d := INF
	var cum := 0.0
	for i in range(1, pts.size()):
		var a := pts[i - 1]
		var b := pts[i]
		var ab := b - a
		var l := ab.length()
		if l < 1e-4:
			continue
		var t := clampf((Vector3(pos.x, a.y, pos.z) - a).dot(ab) / (l * l), 0.0, 1.0)
		var p := a + ab * t
		var d := Vector2(p.x - pos.x, p.z - pos.z).length()
		if d < best_d:
			best_d = d
			best = cum + l * t
		cum += l
	return best


## The mid-block car lane near `pos` that heads most towards `toward`.
static func _pick_edge(g: RoadGraph, pos: Vector3, toward: Vector3, radius: float = 90.0) -> int:
	var want := Vector2(toward.x - pos.x, toward.z - pos.z).normalized()
	var best := -1
	var best_score := -INF
	var skip := RoadGraph.EF_JUNCTION | RoadGraph.EF_DEAD_END | RoadGraph.EF_ROUNDABOUT | RoadGraph.EF_BRIDGE | RoadGraph.EF_TUNNEL
	for e in g._e_from.size():
		if g._e_kind[e] != RoadGraph.KIND_ROAD or (g._e_flags[e] & skip) != 0 or (g._e_flags[e] & RoadGraph.EF_CAR_OK) == 0:
			continue
		if (g._e_flags[e] & RoadGraph.EF_MAIN_NET) == 0 or g._e_len[e] < 30.0:
			continue
		var a := g._pts[g._e_pt0[e]]
		var b := g._pts[g._e_pt0[e] + g._e_ptn[e] - 1]
		if minf(Vector2(a.x - pos.x, a.z - pos.z).length(), Vector2(b.x - pos.x, b.z - pos.z).length()) > radius + g._e_len[e]:
			continue
		var s := _closest_s(g, e, pos)
		var p := _edge_point(g, e, s)
		var dist := Vector2(p.x - pos.x, p.z - pos.z).length()
		if dist > radius:
			continue
		var dir := Vector2(b.x - a.x, b.z - a.z).normalized()
		var score := dir.dot(want) * 40.0 - dist
		if score > best_score:
			best_score = score
			best = e
	return best


## Lane polyline through the waypoints (the first is the start, the last the
## finish; `loop` closes it back to the start).
func _route(g: RoadGraph, via: Array, loop: bool) -> PackedVector3Array:
	var stops: Array = via.duplicate()
	var edges: Array[int] = []
	var at: Array[float] = []
	for i in stops.size():
		var toward: Vector3 = stops[(i + 1) % stops.size()] if (loop or i + 1 < stops.size()) else stops[i] + (stops[i] - stops[i - 1])
		var e := _pick_edge(g, stops[i], toward)
		if e < 0:
			print("  no car lane near waypoint %s" % [stops[i]])
			return PackedVector3Array()
		edges.append(e)
		at.append(_closest_s(g, e, stops[i]))
	if loop:
		edges.append(edges[0])
		at.append(at[0])
	var out := PackedVector3Array()
	for i in range(1, edges.size()):
		var seq := g.find_path(edges[i - 1], edges[i], RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK)
		if seq.is_empty() or (edges[i - 1] == edges[i] and at[i] <= at[i - 1]):
			# same lane, target behind us (a loop closing on its first lane): go round
			var nxt := -1
			for o: int in g._out[g._e_to[edges[i - 1]]]:
				if (g._e_flags[o] & RoadGraph.EF_CAR_OK) != 0 and g._e_kind[o] == RoadGraph.KIND_ROAD:
					var tail := g.find_path(o, edges[i], RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK)
					if not tail.is_empty() and (nxt < 0 or tail.size() < seq.size() or seq.is_empty()):
						nxt = o
						seq = PackedInt32Array([edges[i - 1]])
						seq.append_array(tail)
			if seq.is_empty():
				print("  no path between waypoints %d and %d" % [i - 1, i])
				return PackedVector3Array()
		at[i] = _append_path(g, out, seq, at[i - 1], at[i])
	for i in range(2, out.size()):
		if (out[i - 1] - out[i - 2]).dot(out[i] - out[i - 1]) < 0.0:
			print("  WARNING: the route doubles back at %s" % [out[i - 1]])
	return _simplify(out, 0.2)


## Appends the lane points of an edge sequence from `s0` on the first edge to
## `s1` on the last. A lane change (two neighbour lanes in a row) becomes a
## 24 m diagonal in the middle of the pair.
static func _append_path(g: RoadGraph, out: PackedVector3Array, seq: PackedInt32Array, s0: float, s1: float) -> float:
	var from_s := s0
	var k := 0
	while k < seq.size():
		var e := seq[k]
		var to_s: float = g._e_len[e]
		var last := k == seq.size() - 1
		if last:
			to_s = s1
		var change := not last and g._e_from[seq[k + 1]] != g._e_to[e]
		var next_from := 0.0
		if change:
			# neighbours run side by side: leave this lane around its middle
			var half := 12.0
			var mid := clampf(maxf(from_s + half + 2.0, g._e_len[e] * 0.5), 0.0, g._e_len[e])
			to_s = maxf(mid - half, from_s)
			next_from = minf(mid + half, g._e_len[seq[k + 1]])
		if last and to_s <= from_s:
			# a lane change brought us in past the waypoint: carry on from here, never back
			_push(out, _edge_point(g, e, from_s))
			return from_s
		var step := 2.0
		var s := from_s
		while s < to_s - 0.01:
			_push(out, _edge_point(g, e, s))
			s += step
		_push(out, _edge_point(g, e, to_s))
		from_s = next_from
		k += 1
	return s1


static func _push(out: PackedVector3Array, p: Vector3) -> void:
	if out.is_empty() or out[out.size() - 1].distance_to(p) > 0.3:
		out.append(p)


## Ramer-Douglas-Peucker in plan, heights kept.
static func _simplify(pts: PackedVector3Array, eps: float) -> PackedVector3Array:
	if pts.size() < 3:
		return pts
	var keep := PackedByteArray()
	keep.resize(pts.size())
	keep[0] = 1
	keep[pts.size() - 1] = 1
	var stack: Array = [[0, pts.size() - 1]]
	while not stack.is_empty():
		var seg: Array = stack.pop_back()
		var a := pts[seg[0]]
		var b := pts[seg[1]]
		var ab := b - a
		var l2 := ab.length_squared()
		var worst := -1
		var worst_d := eps
		for i in range(seg[0] + 1, seg[1]):
			var p := pts[i]
			var t := clampf((p - a).dot(ab) / l2, 0.0, 1.0) if l2 > 1e-8 else 0.0
			var d := p.distance_to(a + ab * t)
			if d > worst_d:
				worst_d = d
				worst = i
		if worst >= 0:
			keep[worst] = 1
			stack.append([seg[0], worst])
			stack.append([worst, seg[1]])
	var out := PackedVector3Array()
	for i in pts.size():
		if keep[i] == 1:
			out.append(pts[i].snapped(Vector3.ONE * 0.01))
	return out


## A spot for the start ring beside the road, on the kerb side (left of the
## start heading), far enough from every car lane that traffic following its
## lane never rolls through it.
func _kerb_marker(g: RoadGraph, def: EventDef) -> Vector3:
	var yaw := deg_to_rad(def.start_yaw_deg)
	var fwd := Vector3(-sin(yaw), 0.0, -cos(yaw))
	var left := Vector3(fwd.z, 0.0, -fwd.x)
	var need := def.marker_radius + 1.5
	# first choice: the footpath next to the start
	for off: float in [5.0, 8.0, 12.0, 16.0]:
		var probe: Vector3 = def.start_position + left * off
		var path := g.nearest_edge(probe, RoadGraph.MASK_FOOTPATH, 7.0)
		if path.is_empty():
			continue
		var p := _edge_point(g, int(path.edge), float(path.s))
		var car := g.nearest_edge(p, RoadGraph.MASK_CAR, 30.0)
		if car.is_empty() or float(car.dist) >= need:
			return p.snapped(Vector3.ONE * 0.01)
	for side: float in [1.0, -1.0]:
		for k in range(4, 26):
			var p: Vector3 = def.start_position + left * side * float(k) - fwd * 3.0
			var near := g.nearest_edge(p, RoadGraph.MASK_CAR, 30.0)
			if near.is_empty() or float(near.dist) >= need:
				return p.snapped(Vector3.ONE * 0.01)
	return def.start_position

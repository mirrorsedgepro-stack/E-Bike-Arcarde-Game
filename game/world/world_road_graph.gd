class_name WorldRoadGraph
extends RefCounted
## Reader of map_data/road_graph.bin (the string-free lane graph, format in
## docs/ORAN_PARK.md section 5.1). One entry per LANE, left-hand traffic.
## The streamer side uses it for the spawn point, quick-travel points and the
## ride tests; the traffic AI has its own graph classes.
##
##   var g := WorldRoadGraph.new()
##   if g.load_bin("res://assets/map_data/road_graph.bin"):
##       var e := g.nearest_edge(Vector3.ZERO, WorldRoadGraph.FLAG_CAR_OK)
##       var line := g.edge_points(e)

const FLAG_ONEWAY := 1 << 0
const FLAG_ARTERIAL := 1 << 1
const FLAG_BRIDGE := 1 << 2
const FLAG_TUNNEL := 1 << 3
const FLAG_CAR_OK := 1 << 4
const FLAG_JUNCTION := 1 << 7
const FLAG_DEAD_END := 1 << 10
const FLAG_ROUNDABOUT := 1 << 11
const FLAG_LINK := 1 << 12
const KIND_ROAD := 0

var node_count := 0
var edge_count := 0
var node_pos := PackedFloat32Array()
var edge_from := PackedInt32Array()
var edge_to := PackedInt32Array()
var edge_flags := PackedInt32Array()
var edge_left := PackedInt32Array()
var edge_right := PackedInt32Array()
var edge_opposite := PackedInt32Array()
var edge_length := PackedFloat32Array()
var edge_width := PackedFloat32Array()
var edge_speed := PackedFloat32Array()
var edge_poly_offset := PackedInt32Array()
var edge_info := PackedByteArray()        ## 4 per edge: kind, surface, lane, lanes_in_dir
var edge_roundabout := PackedByteArray()  ## u16 per edge
var poly := PackedFloat32Array()
var conn := PackedInt32Array()            ## 3 per connection: from_edge, to_edge, turn | flags << 8
var roundabouts := PackedFloat32Array()   ## 5 per roundabout: cx, cy, cz, radius, lanes
var roundabout_count := 0

var _out_offset := PackedInt32Array()     # edge -> first index into _out
var _out := PackedInt32Array()            # connection indices sorted by from_edge
var _grid := {}                           # 100 m cell -> PackedInt32Array of edges (built on demand)


func load_bin(path: String) -> bool:
	if not FileAccess.file_exists(path):
		return false
	var b := FileAccess.get_file_as_bytes(path)
	if b.size() < 28 or b.slice(0, 4).get_string_from_ascii() != "OPRG" or b.decode_u32(4) != 1:
		return false
	node_count = b.decode_u32(8)
	edge_count = b.decode_u32(12)
	var n_conn := b.decode_u32(16)
	var n_poly := b.decode_u32(20)
	roundabout_count = b.decode_u32(24)
	var o := 28
	node_pos = b.slice(o, o + node_count * 12).to_float32_array()
	o += node_count * 12
	o += _pad4(node_count)                   # control u8
	o += _pad4(node_count * 2)               # roundabout u16
	var e4 := edge_count * 4
	edge_from = b.slice(o, o + e4).to_int32_array(); o += e4
	edge_to = b.slice(o, o + e4).to_int32_array(); o += e4
	edge_flags = b.slice(o, o + e4).to_int32_array(); o += e4
	edge_left = b.slice(o, o + e4).to_int32_array(); o += e4
	edge_right = b.slice(o, o + e4).to_int32_array(); o += e4
	edge_opposite = b.slice(o, o + e4).to_int32_array(); o += e4
	edge_length = b.slice(o, o + e4).to_float32_array(); o += e4
	edge_width = b.slice(o, o + e4).to_float32_array(); o += e4
	edge_speed = b.slice(o, o + e4).to_float32_array(); o += e4
	edge_poly_offset = b.slice(o, o + e4 + 4).to_int32_array(); o += e4 + 4
	edge_info = b.slice(o, o + e4); o += e4
	edge_roundabout = b.slice(o, o + edge_count * 2); o += _pad4(edge_count * 2)
	poly = b.slice(o, o + n_poly * 12).to_float32_array(); o += n_poly * 12
	conn = b.slice(o, o + n_conn * 12).to_int32_array(); o += n_conn * 12
	roundabouts = b.slice(o, o + roundabout_count * 20).to_float32_array(); o += roundabout_count * 20
	if o != b.size() or edge_poly_offset[edge_count] != n_poly:
		push_warning("WorldRoadGraph: %s has an unexpected layout (%d of %d bytes read)" % [path, o, b.size()])
		return false
	_index_connections(n_conn)
	return true


static func _pad4(n: int) -> int:
	return (n + 3) & ~3


func _index_connections(n_conn: int) -> void:
	_out_offset.resize(edge_count + 1)
	_out_offset.fill(0)
	for c in n_conn:
		_out_offset[conn[c * 3] + 1] += 1
	for e in edge_count:
		_out_offset[e + 1] += _out_offset[e]
	var cursor := _out_offset.duplicate()
	_out.resize(n_conn)
	for c in n_conn:
		var from := conn[c * 3]
		_out[cursor[from]] = c
		cursor[from] += 1


func is_car(e: int) -> bool:
	return (edge_flags[e] & FLAG_CAR_OK) != 0 and edge_info[e * 4] == KIND_ROAD


func in_roundabout(e: int) -> bool:
	return (edge_flags[e] & FLAG_ROUNDABOUT) != 0


## Index of the roundabout lane `e` belongs to (for roundabout_centre() /
## roundabout_radius()), or -1. The file stores ids from 1, 0 = none.
func roundabout_of(e: int) -> int:
	return int(edge_roundabout.decode_u16(e * 2)) - 1


## Lane centre line (global metres, heights of the ground truth grid).
func edge_points(e: int) -> PackedVector3Array:
	var out := PackedVector3Array()
	for k in range(edge_poly_offset[e], edge_poly_offset[e + 1]):
		out.append(Vector3(poly[k * 3], poly[k * 3 + 1], poly[k * 3 + 2]))
	return out


func edge_start(e: int) -> Vector3:
	var k := edge_poly_offset[e] * 3
	return Vector3(poly[k], poly[k + 1], poly[k + 2])


func edge_end(e: int) -> Vector3:
	var k := (edge_poly_offset[e + 1] - 1) * 3
	return Vector3(poly[k], poly[k + 1], poly[k + 2])


## Lane edges reachable from the end of `e`: [[to_edge, turn], ...]
## (turn: 0 none, 1 straight, 2 left, 3 right, 4 u-turn).
func next_edges(e: int) -> Array:
	var out: Array = []
	for k in range(_out_offset[e], _out_offset[e + 1]):
		var c := _out[k]
		out.append([conn[c * 3 + 1], conn[c * 3 + 2] & 0xFF])
	return out


func roundabout_centre(i: int) -> Vector3:
	return Vector3(roundabouts[i * 5], roundabouts[i * 5 + 1], roundabouts[i * 5 + 2])


func roundabout_radius(i: int) -> float:
	return roundabouts[i * 5 + 3]


func _ensure_grid() -> void:
	if not _grid.is_empty():
		return
	for e in edge_count:
		var last := -1
		for k in range(edge_poly_offset[e], edge_poly_offset[e + 1]):
			var key := int(floor(poly[k * 3] / 100.0)) + 4096 + (int(floor(poly[k * 3 + 2] / 100.0)) + 4096) * 8192
			if key == last:
				continue
			last = key
			var cell: PackedInt32Array = _grid.get(key, PackedInt32Array())
			cell.append(e)
			_grid[key] = cell


## Nearest lane edge whose flags contain `need_flags` (0 = any) within
## `radius` metres (x / z distance to the polyline points), or -1.
func nearest_edge(pos: Vector3, need_flags := 0, radius := 300.0, road_only := true) -> int:
	_ensure_grid()
	var best := -1
	var best_d := radius * radius
	var r := int(ceil(radius / 100.0))
	var gx := int(floor(pos.x / 100.0))
	var gz := int(floor(pos.z / 100.0))
	for dz in range(-r, r + 1):
		for dx in range(-r, r + 1):
			var key := gx + dx + 4096 + (gz + dz + 4096) * 8192
			if not _grid.has(key):
				continue
			for e: int in _grid[key]:
				if (edge_flags[e] & need_flags) != need_flags:
					continue
				if road_only and edge_info[e * 4] != KIND_ROAD:
					continue
				for k in range(edge_poly_offset[e], edge_poly_offset[e + 1]):
					var ddx := poly[k * 3] - pos.x
					var ddz := poly[k * 3 + 2] - pos.z
					var d := ddx * ddx + ddz * ddz
					if d < best_d:
						best_d = d
						best = e
	return best


## Ground transform on lane `e`, `t` (0..1) along it: origin on the lane
## centre line, -Z along the lane (the direction traffic drives).
func lane_transform(e: int, t := 0.5) -> Transform3D:
	var pts := edge_points(e)
	if pts.size() < 2:
		return Transform3D(Basis.IDENTITY, pts[0] if pts.size() == 1 else Vector3.ZERO)
	var total := 0.0
	for i in pts.size() - 1:
		total += pts[i].distance_to(pts[i + 1])
	var want := total * clampf(t, 0.0, 1.0)
	var acc := 0.0
	for i in pts.size() - 1:
		var seg := pts[i].distance_to(pts[i + 1])
		if acc + seg >= want or i == pts.size() - 2:
			var p := pts[i].lerp(pts[i + 1], clampf((want - acc) / maxf(seg, 0.001), 0.0, 1.0))
			var dir := pts[i + 1] - pts[i]
			dir.y = 0.0
			if dir.length_squared() < 0.0001:
				dir = Vector3.FORWARD
			return Transform3D(Basis.looking_at(dir.normalized(), Vector3.UP), p)
		acc += seg
	return Transform3D(Basis.IDENTITY, pts[0])

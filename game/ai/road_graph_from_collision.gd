class_name RoadGraphFromCollision
extends RefCounted
## Fallback for maps that only have "road surface" geometry: derives
## approximate road centre-lines from a mesh's x/z footprint.
##
##   var tool := RoadGraphFromCollision.new()
##   tool.cell = 0.5
##   var hints := tool.trace_mesh(road_mesh, mesh_xform)   # "ebike-road-hints" Dictionary
##   var graph := RoadGraphHints.new().build(hints)
##
## Method: rasterise the upward-facing triangles into a grid, compute a
## distance transform (distance to the nearest non-road cell = half width),
## thin the mask to a one-cell skeleton (Zhang-Suen), prune short spurs,
## trace the skeleton into polylines between junction / end cells, simplify
## them, and turn each polyline's median width into lane counts.
##
## Quality (see docs/TRAFFIC.md): centre-lines are good to about one cell on
## straight roads; junction centres drift by up to a road width; wide open
## areas (plazas, car parks) skeletonise into arbitrary branches; direction
## of one-way streets and turn restrictions cannot be recovered. Treat the
## result as a draft to be corrected by hand in the hints JSON.

var cell := 0.5                 ## grid resolution, m
var lane_width := 3.2           ## used to turn widths into lane counts
var min_road_width := 2.4       ## narrower strips are dropped
var min_car_width := 5.0        ## narrower than this: laneway (no cars)
var kerb_allowance := 0.6       ## subtracted from the measured width before counting lanes
var prune_factor := 1.2         ## spurs shorter than factor x local width are removed
var simplify_eps := 0.0         ## polyline simplification tolerance (0 = cell x 0.9)
var speed_kmh := 40.0
var max_slope_cos := 0.6        ## triangles steeper than this are ignored
var max_cells := 4000000
var cover_tolerance := 0.05     ## a cover surface this far below the road still hides it

## Filled by trace(): diagnostics.
var grid_w := 0
var grid_h := 0
var origin := Vector2.ZERO
var mask := PackedByteArray()
var dist := PackedFloat32Array()
var skeleton := PackedByteArray()
var height := PackedFloat32Array()
var stats: Dictionary = {}


## Mesh variant: every surface's triangles, transformed by `xform`.
## `cover`: meshes of OTHER ground surfaces (footpaths, grass, platforms).
## Where one of them lies on top of the road mesh the cell is not road -
## needed when the road surface is one big slab under the whole map.
func trace_mesh(mesh: Mesh, xform: Transform3D = Transform3D.IDENTITY, cover: Array[Mesh] = []) -> Dictionary:
	var cover_tris := PackedVector3Array()
	for m: Mesh in cover:
		cover_tris.append_array(mesh_triangles(m, xform))
	return trace(mesh_triangles(mesh, xform), cover_tris)


static func mesh_triangles(mesh: Mesh, xform: Transform3D = Transform3D.IDENTITY) -> PackedVector3Array:
	var tris := PackedVector3Array()
	for si: int in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(si)
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var idx: Variant = arrays[Mesh.ARRAY_INDEX]
		if idx != null and (idx as PackedInt32Array).size() > 0:
			for i: int in (idx as PackedInt32Array):
				tris.append(xform * verts[i])
		else:
			for v: Vector3 in verts:
				tris.append(xform * v)
	return tris


## `tris`: triangle soup (3 vertices per triangle) of the road surface.
## Returns an "ebike-road-hints" Dictionary (see docs/TRAFFIC.md).
func trace(tris: PackedVector3Array, cover_tris: PackedVector3Array = PackedVector3Array()) -> Dictionary:
	_rasterise(tris, false)
	if not cover_tris.is_empty():
		_rasterise(cover_tris, true)
	_distance_transform()
	_thin()
	var lines := _trace_skeleton()
	var roads: Array = []
	var dropped := 0
	for line: Dictionary in lines:
		var pts: PackedVector3Array = line.pts
		var width: float = line.width
		if width < min_road_width or pts.size() < 2:
			dropped += 1
			continue
		var usable := maxf(width - kerb_allowance, 0.0)
		var road := {"points": [], "width_measured": snappedf(width, 0.01)}
		for p: Vector3 in pts:
			(road.points as Array).append([snappedf(p.x, 0.01), snappedf(p.y, 0.01), snappedf(p.z, 0.01)])
		if width < min_car_width:
			road["kind"] = "laneway"
			road["car"] = false
			road["width"] = snappedf(width, 0.1)
			road["sidewalks"] = "none"
		else:
			var total := clampi(int(floor(usable / lane_width + 0.25)), 2, 8)
			road["kind"] = "road"
			road["lanes_fwd"] = (total + 1) / 2
			road["lanes_back"] = total / 2
			road["lane_width"] = snappedf(clampf(usable / total, 2.6, 3.6), 0.01)
			road["speed_kmh"] = speed_kmh
			road["arterial"] = total >= 4
			road["sidewalks"] = "none"
		roads.append(road)
	stats["polylines"] = lines.size()
	stats["roads"] = roads.size()
	stats["dropped_narrow"] = dropped
	return {
		"format": "ebike-road-hints", "version": 1, "name": "traced from collision",
		"auto_intersect": false, "roads": roads, "signals": [],
		"generator": {"tool": "RoadGraphFromCollision", "cell": cell, "stats": stats},
	}


# ---------------------------------------------------------------- raster -----

func _rasterise(tris: PackedVector3Array, as_cover: bool) -> void:
	if as_cover:
		_raster_tris(tris, true)
		var left := 0
		for i: int in mask.size():
			left += mask[i]
		stats["road_cells"] = left
		stats["road_area_m2"] = left * cell * cell
		return
	var mn := Vector2(INF, INF)
	var mx := Vector2(-INF, -INF)
	for v: Vector3 in tris:
		mn = mn.min(Vector2(v.x, v.z))
		mx = mx.max(Vector2(v.x, v.z))
	if tris.is_empty():
		mn = Vector2.ZERO
		mx = Vector2.ONE
	# keep the grid within budget
	var w := int(ceil((mx.x - mn.x) / cell)) + 4
	var h := int(ceil((mx.y - mn.y) / cell)) + 4
	while w * h > max_cells:
		cell *= 1.5
		w = int(ceil((mx.x - mn.x) / cell)) + 4
		h = int(ceil((mx.y - mn.y) / cell)) + 4
	grid_w = w
	grid_h = h
	origin = mn - Vector2(cell * 2.0, cell * 2.0)
	mask = PackedByteArray()
	mask.resize(w * h)
	height = PackedFloat32Array()
	height.resize(w * h)
	var filled := _raster_tris(tris, false)
	stats["grid"] = [w, h]
	stats["cell"] = cell
	stats["road_cells"] = filled
	stats["road_area_m2"] = filled * cell * cell


func _raster_tris(tris: PackedVector3Array, as_cover: bool) -> int:
	var w := grid_w
	var h := grid_h
	var filled := 0
	for t: int in range(0, tris.size() - 2, 3):
		var a := tris[t]
		var b := tris[t + 1]
		var c := tris[t + 2]
		var n := (b - a).cross(c - a)
		var nl := n.length()
		if nl < 0.0000001 or absf(n.y) / nl < max_slope_cos:
			continue
		var x0 := clampi(int(floor((minf(a.x, minf(b.x, c.x)) - origin.x) / cell)), 0, w - 1)
		var x1 := clampi(int(floor((maxf(a.x, maxf(b.x, c.x)) - origin.x) / cell)), 0, w - 1)
		var z0 := clampi(int(floor((minf(a.z, minf(b.z, c.z)) - origin.y) / cell)), 0, h - 1)
		var z1 := clampi(int(floor((maxf(a.z, maxf(b.z, c.z)) - origin.y) / cell)), 0, h - 1)
		var d00 := (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
		if absf(d00) < 0.0000001:
			continue
		for z: int in range(z0, z1 + 1):
			var pz := origin.y + (z + 0.5) * cell
			for x: int in range(x0, x1 + 1):
				var px := origin.x + (x + 0.5) * cell
				var l0 := ((b.z - c.z) * (px - c.x) + (c.x - b.x) * (pz - c.z)) / d00
				var l1 := ((c.z - a.z) * (px - c.x) + (a.x - c.x) * (pz - c.z)) / d00
				var l2 := 1.0 - l0 - l1
				if l0 >= -0.001 and l1 >= -0.001 and l2 >= -0.001:
					var i := z * w + x
					var y := a.y * l0 + b.y * l1 + c.y * l2
					if as_cover:
						if mask[i] and y >= height[i] - cover_tolerance:
							mask[i] = 0
					else:
						if mask[i] == 0:
							filled += 1
						mask[i] = 1
						height[i] = y
	return filled


# Two-pass chamfer (3-4) distance to the nearest empty cell, in metres.
func _distance_transform() -> void:
	var w := grid_w
	var h := grid_h
	dist = PackedFloat32Array()
	dist.resize(w * h)
	var big := 1000000.0
	for i: int in w * h:
		dist[i] = big if mask[i] else 0.0
	var a := 1.0
	var b := 1.41421356
	for z: int in range(1, h - 1):
		for x: int in range(1, w - 1):
			var i := z * w + x
			if dist[i] == 0.0:
				continue
			var d := dist[i]
			d = minf(d, dist[i - 1] + a)
			d = minf(d, dist[i - w] + a)
			d = minf(d, dist[i - w - 1] + b)
			d = minf(d, dist[i - w + 1] + b)
			dist[i] = d
	for z: int in range(h - 2, 0, -1):
		for x: int in range(w - 2, 0, -1):
			var i := z * w + x
			if dist[i] == 0.0:
				continue
			var d := dist[i]
			d = minf(d, dist[i + 1] + a)
			d = minf(d, dist[i + w] + a)
			d = minf(d, dist[i + w + 1] + b)
			d = minf(d, dist[i + w - 1] + b)
			dist[i] = d
	for i: int in w * h:
		dist[i] = (dist[i] - 0.5) * cell if dist[i] > 0.0 else 0.0


# Zhang-Suen thinning.
func _thin() -> void:
	var w := grid_w
	var h := grid_h
	skeleton = mask.duplicate()
	# cells on the grid border cannot be skeleton
	var changed := true
	var passes := 0
	var kill := PackedInt32Array()
	var active := PackedInt32Array()
	for z: int in range(1, h - 1):
		for x: int in range(1, w - 1):
			if skeleton[z * w + x]:
				active.append(z * w + x)
	while changed and passes < 2000:
		changed = false
		passes += 1
		for step: int in 2:
			kill.clear()
			for i: int in active:
				if skeleton[i] == 0:
					continue
				var p2 := skeleton[i - w]
				var p3 := skeleton[i - w + 1]
				var p4 := skeleton[i + 1]
				var p5 := skeleton[i + w + 1]
				var p6 := skeleton[i + w]
				var p7 := skeleton[i + w - 1]
				var p8 := skeleton[i - 1]
				var p9 := skeleton[i - w - 1]
				var bn := p2 + p3 + p4 + p5 + p6 + p7 + p8 + p9
				if bn < 2 or bn > 6:
					continue
				var an := 0
				if p2 == 0 and p3 == 1: an += 1
				if p3 == 0 and p4 == 1: an += 1
				if p4 == 0 and p5 == 1: an += 1
				if p5 == 0 and p6 == 1: an += 1
				if p6 == 0 and p7 == 1: an += 1
				if p7 == 0 and p8 == 1: an += 1
				if p8 == 0 and p9 == 1: an += 1
				if p9 == 0 and p2 == 1: an += 1
				if an != 1:
					continue
				if step == 0:
					if p2 * p4 * p6 != 0 or p4 * p6 * p8 != 0:
						continue
				else:
					if p2 * p4 * p8 != 0 or p2 * p6 * p8 != 0:
						continue
				kill.append(i)
			if not kill.is_empty():
				changed = true
				for i: int in kill:
					skeleton[i] = 0
		# compact the active list now and then
		if (passes & 3) == 0:
			var keep := PackedInt32Array()
			for i: int in active:
				if skeleton[i]:
					keep.append(i)
			active = keep
	stats["thin_passes"] = passes


func _nb_count(i: int) -> int:
	var w := grid_w
	return skeleton[i - w] + skeleton[i - w + 1] + skeleton[i + 1] + skeleton[i + w + 1] \
			+ skeleton[i + w] + skeleton[i + w - 1] + skeleton[i - 1] + skeleton[i - w - 1]


func _cell_pos(i: int) -> Vector3:
	var x := i % grid_w
	var z := i / grid_w
	return Vector3(origin.x + (x + 0.5) * cell, height[i], origin.y + (z + 0.5) * cell)


# Skeleton cells -> polylines between junction clusters and end points.
func _trace_skeleton() -> Array[Dictionary]:
	var w := grid_w
	var h := grid_h
	var offs: Array[int] = [-w, -w + 1, 1, w + 1, w, w - 1, -1, -w - 1]
	# 1. node cells: ends (1 neighbour) and junctions (3+), junction cells clustered
	var node_of: Dictionary = {}       # cell -> node id
	var node_pos: Array[Vector3] = []
	var node_r: Array[float] = []
	var cells := PackedInt32Array()
	for z: int in range(1, h - 1):
		for x: int in range(1, w - 1):
			var i := z * w + x
			if skeleton[i]:
				cells.append(i)
	for i: int in cells:
		if node_of.has(i):
			continue
		var c := _nb_count(i)
		if c >= 3:
			# flood the connected junction cells
			var id := node_pos.size()
			var stack := PackedInt32Array([i])
			node_of[i] = id
			var sum := Vector3.ZERO
			var n := 0
			var r := 0.0
			while not stack.is_empty():
				var q := stack[stack.size() - 1]
				stack.resize(stack.size() - 1)
				sum += _cell_pos(q)
				r = maxf(r, dist[q])
				n += 1
				for o: int in offs:
					var m := q + o
					if skeleton[m] and not node_of.has(m) and _nb_count(m) >= 3:
						node_of[m] = id
						stack.append(m)
			node_pos.append(sum / n)
			node_r.append(r)
		elif c == 1 or c == 0:
			node_of[i] = node_pos.size()
			node_pos.append(_cell_pos(i))
			node_r.append(dist[i])
	# 2. walk chains from every node cell
	var visited: Dictionary = {}
	var raw: Array[Dictionary] = []
	for start: int in node_of.keys():
		for o: int in offs:
			var cur: int = start + o
			if not skeleton[cur] or (node_of.has(cur) and node_of[cur] == node_of[start]):
				continue
			if visited.has(cur) and not node_of.has(cur):
				continue
			if node_of.has(cur):
				# two different nodes touching: a zero-length link
				if node_of[start] < node_of[cur]:
					raw.append({"a": node_of[start], "b": node_of[cur], "cells": PackedInt32Array()})
				continue
			var chain := PackedInt32Array()
			var prev: int = start
			var end_node := -1
			var guard := 0
			while guard < 1000000:
				guard += 1
				chain.append(cur)
				visited[cur] = true
				var nxt := -1
				var hit := -1
				for o2: int in offs:
					var m: int = cur + o2
					if m == prev or not skeleton[m]:
						continue
					if node_of.has(m):
						if node_of[m] != node_of[start] or chain.size() > 2:
							hit = m
					elif not visited.has(m):
						if nxt < 0:
							nxt = m
				if hit >= 0:
					end_node = node_of[hit]
					break
				if nxt < 0:
					break
				prev = cur
				cur = nxt
			if end_node < 0:
				# ran into an already-walked chain: make its tip a node
				end_node = node_pos.size()
				node_pos.append(_cell_pos(chain[chain.size() - 1]))
				node_r.append(dist[chain[chain.size() - 1]])
			raw.append({"a": node_of[start], "b": end_node, "cells": chain})
	# closed loops without any node (a ring road)
	for i: int in cells:
		if visited.has(i) or node_of.has(i):
			continue
		var chain := PackedInt32Array()
		var cur := i
		var guard := 0
		while cur >= 0 and guard < 1000000:
			guard += 1
			chain.append(cur)
			visited[cur] = true
			var nxt := -1
			for o: int in offs:
				var m := cur + o
				if skeleton[m] and not visited.has(m) and not node_of.has(m):
					nxt = m
					break
			cur = nxt
		if chain.size() > 8:
			var id := node_pos.size()
			node_pos.append(_cell_pos(chain[0]))
			node_r.append(dist[chain[0]])
			raw.append({"a": id, "b": id, "cells": chain})
	# 3. prune spurs: chains ending in a free end that are shorter than the road is wide
	var degree := PackedInt32Array()
	degree.resize(node_pos.size())
	for r: Dictionary in raw:
		degree[r.a] += 1
		degree[r.b] += 1
	var out: Array[Dictionary] = []
	var pruned := 0
	for r: Dictionary in raw:
		var chain: PackedInt32Array = r.cells
		var pts := PackedVector3Array()
		pts.append(node_pos[r.a])
		var widths: Array[float] = []
		for c: int in chain:
			pts.append(_cell_pos(c))
			widths.append(dist[c] * 2.0)
		pts.append(node_pos[r.b])
		var length := 0.0
		for k: int in range(1, pts.size()):
			length += pts[k].distance_to(pts[k - 1])
		var free_end := degree[r.a] == 1 or degree[r.b] == 1
		var local_w := maxf(node_r[r.a], node_r[r.b]) * 2.0
		if free_end and (degree[r.a] > 1 or degree[r.b] > 1) and length < local_w * prune_factor:
			pruned += 1
			continue
		if widths.is_empty():
			widths.append(local_w)
		# the width away from the junction mouths: median of the middle half
		widths.sort()
		var width: float = widths[widths.size() / 2]
		var eps := simplify_eps if simplify_eps > 0.0 else cell * 0.9
		out.append({"pts": _simplify(pts, eps), "width": width, "len": length})
	stats["nodes"] = node_pos.size()
	stats["pruned_spurs"] = pruned
	return _merge_through(out)


# After pruning, former junctions with two remaining branches are just bends:
# join the two polylines into one.
func _merge_through(lines: Array[Dictionary]) -> Array[Dictionary]:
	var changed := true
	while changed:
		changed = false
		var ends: Dictionary = {}      # position key -> Array of [line index, at_end]
		for i: int in lines.size():
			var pts: PackedVector3Array = lines[i].pts
			for at_end: int in 2:
				var k := RoadGraphBuilder.pos_key(pts[pts.size() - 1] if at_end else pts[0])
				if not ends.has(k):
					ends[k] = []
				(ends[k] as Array).append([i, at_end])
		for k: int in ends:
			var l: Array = ends[k]
			if l.size() != 2 or l[0][0] == l[1][0]:
				continue
			var ia: int = l[0][0]
			var ib: int = l[1][0]
			var wa: float = lines[ia].width
			var wb: float = lines[ib].width
			if absf(wa - wb) > maxf(wa, wb) * 0.35:
				continue      # a real change of road width: keep them apart
			var pa: PackedVector3Array = (lines[ia].pts as PackedVector3Array).duplicate()
			var pb: PackedVector3Array = (lines[ib].pts as PackedVector3Array).duplicate()
			if l[0][1] == 0:
				pa.reverse()
			if l[1][1] == 1:
				pb.reverse()
			pb.remove_at(0)
			pa.append_array(pb)
			var la: float = lines[ia].len
			var lb: float = lines[ib].len
			var eps := simplify_eps if simplify_eps > 0.0 else cell * 0.9
			var merged := {"pts": _simplify(pa, eps), "width": (wa * la + wb * lb) / maxf(la + lb, 0.001), "len": la + lb}
			var keep: Array[Dictionary] = []
			for i: int in lines.size():
				if i != ia and i != ib:
					keep.append(lines[i])
			keep.append(merged)
			lines = keep
			changed = true
			break
	return lines


# Ramer-Douglas-Peucker in x/z.
static func _simplify(pts: PackedVector3Array, eps: float) -> PackedVector3Array:
	var n := pts.size()
	if n < 3:
		return pts
	var keep := PackedByteArray()
	keep.resize(n)
	keep[0] = 1
	keep[n - 1] = 1
	var stack: Array[Vector2i] = [Vector2i(0, n - 1)]
	while not stack.is_empty():
		var seg: Vector2i = stack.pop_back()
		var a := Vector2(pts[seg.x].x, pts[seg.x].z)
		var b := Vector2(pts[seg.y].x, pts[seg.y].z)
		var best := -1.0
		var bi := -1
		for i: int in range(seg.x + 1, seg.y):
			var p := Vector2(pts[i].x, pts[i].z)
			var d := p.distance_to(Geometry2D.get_closest_point_to_segment(p, a, b))
			if d > best:
				best = d
				bi = i
		if bi >= 0 and best > eps:
			keep[bi] = 1
			stack.append(Vector2i(seg.x, bi))
			stack.append(Vector2i(bi, seg.y))
	var out := PackedVector3Array()
	for i: int in n:
		if keep[i]:
			out.append(pts[i])
	return out


## Diagnostic picture: road mask (grey), skeleton (white), traced roads (colours).
func debug_image(hints: Dictionary, px_per_cell: int = 2) -> Image:
	var img := Image.create(grid_w * px_per_cell, grid_h * px_per_cell, false, Image.FORMAT_RGB8)
	img.fill(Color(0.05, 0.05, 0.07))
	for z: int in grid_h:
		for x: int in grid_w:
			var i := z * grid_w + x
			if mask[i]:
				var c := Color(0.3, 0.3, 0.33) if not skeleton[i] else Color(1, 1, 1)
				for dy: int in px_per_cell:
					for dx: int in px_per_cell:
						img.set_pixel(x * px_per_cell + dx, z * px_per_cell + dy, c)
	var k := 0
	for r: Variant in hints.get("roads", []):
		var col := Color.from_hsv(fmod(k * 0.173, 1.0), 0.9, 1.0)
		k += 1
		var pts: Array = r.points
		for i: int in pts.size() - 1:
			var a := Vector2((float(pts[i][0]) - origin.x) / cell, (float(pts[i][2]) - origin.y) / cell) * px_per_cell
			var b := Vector2((float(pts[i + 1][0]) - origin.x) / cell, (float(pts[i + 1][2]) - origin.y) / cell) * px_per_cell
			var n := int(a.distance_to(b)) + 1
			for s: int in n + 1:
				var p := a.lerp(b, float(s) / n)
				if p.x >= 0 and p.y >= 0 and p.x < img.get_width() and p.y < img.get_height():
					img.set_pixel(int(p.x), int(p.y), col)
	return img

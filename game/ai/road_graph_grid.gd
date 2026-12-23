class_name RoadGraphGrid
extends RefCounted
## Procedural grid city for tests and the traffic debug scene.
##
##   var grid := RoadGraphGrid.new()
##   grid.blocks_x = 6 ...
##   var graph := grid.build()
##
## Streets are numbered 0..blocks along each axis. Every `arterial_every`-th
## street is a two-way arterial (lanes_arterial per direction, signals where
## two arterials cross); of the others, odd ones are two-way local streets
## (one lane each way) and even ones are one-way streets with two lanes whose
## direction alternates. Footpaths run on both sides of every street with
## crossings at every intersection. Some blocks are cut by a laneway too
## narrow for cars; one block is a sunken park with a hardpack trail and a
## staircase down from the street.

var blocks_x := 6
var blocks_z := 6
var block_size := 120.0
var origin := Vector3.ZERO          ## centre of the city (global metres)
var arterial_every := 3
var lanes_arterial := 2
var speed_arterial := 16.7          ## 60 km/h
var speed_local := 11.1             ## 40 km/h
var lane_width := 3.3
var laneways := true
var park := true
var sidewalks := true
var signals := true
var park_depth := 3.0
## Roundabouts: a single-lane one where two local streets cross and a
## two-lane one on an arterial. Radius is the ring centre-line.
var roundabouts := true
var roundabout_radius := 11.0
var roundabout_radius_2 := 16.0

## Filled by build(): building footprints for line-of-sight tests.
var building_rects: Array[Rect2] = []
var signal_positions: Array[Vector3] = []
var park_block := Vector2i(-1, -1)
var laneway_blocks: Array[Vector2i] = []
var roundabout_at: Dictionary = {}      ## Vector2i(street x, street z) -> { radius, lanes }
var builder: RoadGraphBuilder

const KIND_ARTERIAL := 0
const KIND_LOCAL := 1
const KIND_ONEWAY := 2


func street_kind(i: int) -> int:
	if arterial_every > 0 and i % arterial_every == 0:
		return KIND_ARTERIAL
	return KIND_LOCAL if (i % 2) == 1 else KIND_ONEWAY


func line_x(i: int) -> float:
	return origin.x + (i - blocks_x * 0.5) * block_size


func line_z(j: int) -> float:
	return origin.z + (j - blocks_z * 0.5) * block_size


func build() -> RoadGraph:
	var b := RoadGraphBuilder.new()
	builder = b
	var y := origin.y
	park_block = Vector2i(blocks_x / 2, blocks_z / 2) if park and blocks_x > 1 and blocks_z > 1 else Vector2i(-1, -1)
	laneway_blocks.clear()
	if laneways:
		for bx: int in blocks_x:
			for bz: int in blocks_z:
				if Vector2i(bx, bz) != park_block and ((bx * 7 + bz * 3) % 4) == 1:
					laneway_blocks.append(Vector2i(bx, bz))
	# extra mid-block vertices on the streets where laneways / steps attach
	var mid_v: Dictionary = {}     # street x index -> Array of z
	var mid_h: Dictionary = {}     # street z index -> Array of x
	for lb: Vector2i in laneway_blocks:
		var zc := (line_z(lb.y) + line_z(lb.y + 1)) * 0.5
		for i: int in [lb.x, lb.x + 1]:
			if not mid_v.has(i):
				mid_v[i] = []
			(mid_v[i] as Array).append(zc)
	if park_block.x >= 0:
		var xc := (line_x(park_block.x) + line_x(park_block.x + 1)) * 0.5
		mid_h[park_block.y] = [xc]
	roundabout_at.clear()
	if roundabouts:
		_pick_roundabouts()
	# vertical streets (along z), drawn north -> south (+z); a roundabout cuts the street
	for i: int in blocks_x + 1:
		var zs: Array = []
		var cuts: Dictionary = {}
		for j: int in blocks_z + 1:
			var rb: Variant = roundabout_at.get(Vector2i(i, j))
			if rb != null:
				zs.append(line_z(j) - float(rb.radius))
				zs.append(line_z(j) + float(rb.radius))
				cuts[line_z(j) - float(rb.radius)] = true
			else:
				zs.append(line_z(j))
		zs.append_array(mid_v.get(i, []))
		zs.sort()
		var pts := PackedVector3Array()
		for z: float in zs:
			pts.append(Vector3(line_x(i), y, z))
			if cuts.has(z):
				_add_street(b, pts, street_kind(i), i)
				pts = PackedVector3Array()
		_add_street(b, pts, street_kind(i), i)
	# horizontal streets (along x), drawn west -> east (+x)
	for j: int in blocks_z + 1:
		var xs: Array = []
		var cuts: Dictionary = {}
		for i: int in blocks_x + 1:
			var rb: Variant = roundabout_at.get(Vector2i(i, j))
			if rb != null:
				xs.append(line_x(i) - float(rb.radius))
				xs.append(line_x(i) + float(rb.radius))
				cuts[line_x(i) - float(rb.radius)] = true
			else:
				xs.append(line_x(i))
		xs.append_array(mid_h.get(j, []))
		xs.sort()
		var pts := PackedVector3Array()
		for x: float in xs:
			pts.append(Vector3(x, y, line_z(j)))
			if cuts.has(x):
				_add_street(b, pts, street_kind(j), j)
				pts = PackedVector3Array()
		_add_street(b, pts, street_kind(j), j)
	# the rings: clockwise seen from above (east -> south -> west -> north)
	for key: Vector2i in roundabout_at:
		var rb: Dictionary = roundabout_at[key]
		var c := Vector3(line_x(key.x), y, line_z(key.y))
		var r: float = rb.radius
		var ring := PackedVector3Array()
		for k: int in 17:
			var q := k % 16
			var p := c + Vector3(cos(q * TAU / 16.0), 0.0, sin(q * TAU / 16.0)) * r
			match q:
				0: p = c + Vector3(r, 0, 0)
				4: p = c + Vector3(0, 0, r)
				8: p = c + Vector3(-r, 0, 0)
				12: p = c + Vector3(0, 0, -r)
			ring.append(p)
		b.add_way(ring, {"lanes_fwd": int(rb.lanes), "lanes_back": 0, "lane_width": lane_width + 0.3, "speed": 8.3,
				"flags": RoadGraph.EF_ROUNDABOUT, "rank": 2, "sidewalks": RoadGraphBuilder.SIDE_LEFT if sidewalks else 0})
	# signals where two arterials cross
	signal_positions.clear()
	if signals:
		for i: int in blocks_x + 1:
			for j: int in blocks_z + 1:
				if street_kind(i) == KIND_ARTERIAL and street_kind(j) == KIND_ARTERIAL:
					# skip the outer corners (two-arm bends)
					var edge_i := i == 0 or i == blocks_x
					var edge_j := j == 0 or j == blocks_z
					if edge_i and edge_j:
						continue
					var p := Vector3(line_x(i), y, line_z(j))
					b.mark_signal(p)
					signal_positions.append(p)
	# laneways: a 2.2 m alley through the block, west to east
	for lb: Vector2i in laneway_blocks:
		var zc := (line_z(lb.y) + line_z(lb.y + 1)) * 0.5
		b.add_way(PackedVector3Array([Vector3(line_x(lb.x), y, zc), Vector3(line_x(lb.x + 1), y, zc)]),
				{"kind": RoadGraph.KIND_LANEWAY, "car": false, "width": 2.2, "speed": 4.0, "surface": 0})
	# park: trail corner to corner through a sunken centre, steps from the north street
	if park_block.x >= 0:
		var x0 := line_x(park_block.x)
		var x1 := line_x(park_block.x + 1)
		var z0 := line_z(park_block.y)
		var z1 := line_z(park_block.y + 1)
		var c := Vector3((x0 + x1) * 0.5, y - park_depth, (z0 + z1) * 0.5)
		var trail := PackedVector3Array([Vector3(x0, y, z0), Vector3(lerpf(x0, c.x, 0.5), y - park_depth * 0.6, lerpf(z0, c.z, 0.5)),
				c, Vector3(lerpf(c.x, x1, 0.5), y - park_depth * 0.6, lerpf(c.z, z1, 0.5)), Vector3(x1, y, z1)])
		b.add_way(trail, {"kind": RoadGraph.KIND_TRAIL, "car": false, "width": 2.0, "surface": 4})
		var top := Vector3(c.x, y, z0)
		var steps := PackedVector3Array([top, Vector3(c.x, y, z0 + 12.0), Vector3(c.x, y - park_depth, z0 + 12.0 + park_depth * 2.0), c])
		b.add_way(PackedVector3Array([steps[0], steps[1]]), {"kind": RoadGraph.KIND_FOOTPATH, "car": false, "width": 2.0, "surface": 3})
		b.add_way(PackedVector3Array([steps[1], steps[2]]), {"kind": RoadGraph.KIND_STEPS, "car": false, "width": 2.0, "surface": 3})
		b.add_way(PackedVector3Array([steps[2], steps[3]]), {"kind": RoadGraph.KIND_FOOTPATH, "car": false, "width": 2.0, "surface": 3})
	# building footprints
	building_rects.clear()
	var margin := lanes_arterial * lane_width + 4.0
	for bx: int in blocks_x:
		for bz: int in blocks_z:
			if Vector2i(bx, bz) == park_block:
				continue
			var r := Rect2(line_x(bx) + margin, line_z(bz) + margin, block_size - margin * 2.0, block_size - margin * 2.0)
			if laneway_blocks.has(Vector2i(bx, bz)):
				var half := (r.size.y - 3.0) * 0.5
				building_rects.append(Rect2(r.position, Vector2(r.size.x, half)))
				building_rects.append(Rect2(r.position + Vector2(0, half + 3.0), Vector2(r.size.x, half)))
			else:
				building_rects.append(r)
	var g := b.build()
	g.meta["source"] = "grid"
	return g


func _pick_roundabouts() -> void:
	# single lane: the first crossing of two local streets
	var done1 := false
	var done2 := false
	for i: int in range(1, blocks_x):
		for j: int in range(1, blocks_z):
			var ki := street_kind(i)
			var kj := street_kind(j)
			if not done1 and ki == KIND_LOCAL and kj == KIND_LOCAL:
				roundabout_at[Vector2i(i, j)] = {"radius": roundabout_radius, "lanes": 1}
				done1 = true
			elif not done2 and ((ki == KIND_ARTERIAL and kj == KIND_LOCAL) or (ki == KIND_LOCAL and kj == KIND_ARTERIAL)) \
					and not roundabout_at.has(Vector2i(i, j)):
				roundabout_at[Vector2i(i, j)] = {"radius": roundabout_radius_2, "lanes": 2}
				done2 = true


func _add_street(b: RoadGraphBuilder, pts: PackedVector3Array, kind: int, index: int) -> void:
	if pts.size() < 2:
		return
	var sw := (RoadGraphBuilder.SIDE_LEFT | RoadGraphBuilder.SIDE_RIGHT) if sidewalks else 0
	match kind:
		KIND_ARTERIAL:
			b.add_way(pts, {"lanes_fwd": lanes_arterial, "lanes_back": lanes_arterial, "lane_width": lane_width,
					"speed": speed_arterial, "flags": RoadGraph.EF_ARTERIAL, "rank": 4, "sidewalks": sw})
		KIND_LOCAL:
			b.add_way(pts, {"lanes_fwd": 1, "lanes_back": 1, "lane_width": lane_width - 0.1,
					"speed": speed_local, "rank": 2, "sidewalks": sw})
		_:
			var p := pts
			if (index / 2) % 2 == 1:
				p = pts.duplicate()
				p.reverse()
			b.add_way(p, {"lanes_fwd": 2, "lanes_back": 0, "lane_width": lane_width - 0.1,
					"speed": speed_local, "rank": 2, "sidewalks": sw})


## Registers the building footprints as line-of-sight occluders.
func add_occluders(ctx: WorldContext, height: float = 20.0) -> void:
	for r: Rect2 in building_rects:
		ctx.add_occluder(r, origin.y + height)

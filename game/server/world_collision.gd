class_name WorldCollision
extends RefCounted
## Headless world geometry for the dedicated server and the AI: heights,
## surfaces and line of sight from the map's server subset, pure math (no
## PhysicsServer, no rendering, no scene tree).
##
##   var wc := WorldCollision.new()
##   if wc.open("res://assets/map_data"):
##       wc.set_active_chunks(interest.active_chunks())      # every time the list changes
##       var y := wc.height_at(pos)
##       var s := wc.surface_at(pos)                         # ebike::Surface 0..9
##       var clear := wc.line_of_sight(eye_a, eye_b)
##       ctx.los_override = wc.line_of_sight                 # WorldContext hook (game/ai)
##
## Per active chunk (docs/ORAN_PARK.md section 4.2 / 5.4):
##   server/heightfields/chunk_XX_YY.h16   65 x 65 uint16, 15.625 m, shared borders, ground truth
##   server/heightfields/chunk_XX_YY.s8    65 x 65 surface ids (255 = water)
##   chunks/collision/chunk_XX_YY_bld.json building footprints with floor / roof heights
##
## Buildings are prisms: footprint polygon from y0 - 2 m (the skirt) to `ycol`
## (mid roof height, the same top as the collision .glb). They are indexed in
## a 16 x 16 grid of 62.5 m cells per chunk; a line-of-sight query walks the
## cells its segment crosses and samples the height field every 7.8 m.
## Queries outside the active chunks see no buildings and no terrain
## (height_at = NAN, line_of_sight = true), unless `lazy` is set.

const GRID := 16
const CHUNK := 1000.0
const HALF := 8000.0
const NODES := 65
const SPACING := CHUNK / (NODES - 1)        ## 15.625 m
const CELLS := 16
const CELL := CHUNK / CELLS                 ## 62.5 m
const WATER_RAW := 255
const WATER_SURFACE := 6
const SKIRT := 2.0
const TERRAIN_STEP := SPACING * 0.5

class Chunk:
	extends RefCounted
	var id := 0
	var ox := 0.0
	var oz := 0.0
	var heights := PackedFloat32Array()      # 65 x 65 metres
	var surfaces := PackedByteArray()        # 65 x 65
	var has_heights := false
	# Buildings, structure of arrays.
	var count := 0
	var aabb := PackedFloat32Array()         # 4 per building: x0, z0, x1, z1
	var y0 := PackedFloat32Array()           # prism bottom (floor - skirt)
	var y1 := PackedFloat32Array()           # prism top (ycol)
	var fp_offset := PackedInt32Array()      # count + 1 entries into fp
	var fp := PackedFloat32Array()           # x, z pairs
	var cells: Array[PackedInt32Array] = []  # CELLS * CELLS lists of building indices
	var max_top := -1.0e9
	var bytes := 0
	var spill_keys := PackedInt32Array()     # global cells outside the chunk that list its buildings
	var pads: Array = []                     # the pads that reach into this chunk


var map_dir := "res://assets/map_data"
var available := false
## Load a chunk on first query instead of answering "nothing there".
var lazy := false
var height_lo := -32.0
var height_hi := 480.0
## Terrain pads (objects with affects_chunk(cx, cz) and height(x, z, natural):
## ServerVenuePads.Pad, WorldPad). The server must apply the same pads as the
## clients' map: open() installs the venue pads of the map the data belongs to
## (ServerVenuePads); set_pads() replaces them. A pad is evaluated per query
## on top of the bilinear field, so a 40 m platform is exact on a 15.6 m grid.
var pads: Array = []
## Map id from server/heightfields/index.json ("" = not stated).
var map_id := ""
var stats := {"chunks_loaded": 0, "chunks_unloaded": 0, "load_ms_total": 0.0, "los_queries": 0, "buildings": 0}

var _chunks := {}                            # chunk id -> Chunk
## Buildings that reach over their chunk's border, by global 62.5 m cell:
## key -> PackedInt32Array of (chunk id << 16 | building index).
var _spill := {}


func open(p_map_dir := "") -> bool:
	if not p_map_dir.is_empty():
		map_dir = p_map_dir
	available = false
	var path := map_dir.path_join("server/heightfields/index.json")
	if not FileAccess.file_exists(path):
		return false
	var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(doc) != TYPE_DICTIONARY or int(doc.get("samples_per_side", 0)) != NODES:
		return false
	height_lo = float(doc.get("height_min_m", -32.0))
	height_hi = float(doc.get("height_max_m", 480.0))
	map_id = str(doc.get("map", ""))
	available = true
	set_pads(ServerVenuePads.for_map(map_id, map_dir))
	return true


## Replaces the pads (also for the chunks that are already loaded).
func set_pads(p_pads: Array) -> void:
	pads = p_pads
	for c: Chunk in _chunks.values():
		_assign_pads(c)


func _assign_pads(c: Chunk) -> void:
	c.pads = []
	for pad: Object in pads:
		if pad.call(&"affects_chunk", c.id % GRID, c.id / GRID):
			c.pads.append(pad)


static func chunk_id_at(x: float, z: float) -> int:
	var cx := int(floor((x + HALF) / CHUNK))
	var cz := int(floor((z + HALF) / CHUNK))
	if cx < 0 or cz < 0 or cx >= GRID or cz >= GRID:
		return -1
	return cz * GRID + cx


# ----------------------------------------------------------- active chunks ---

## Loads the chunks that became active and drops the ones that are not in the
## list any more. `ids`: chunk ids (cz * 16 + cx), e.g. InterestManager.active_chunks().
func set_active_chunks(ids: PackedInt32Array) -> void:
	var keep := {}
	for id in ids:
		keep[id] = true
		if not _chunks.has(id):
			_load(id)
	for id: int in _chunks.keys():
		if not keep.has(id):
			var gone: Chunk = _chunks[id]
			stats["buildings"] -= gone.count
			for key in gone.spill_keys:
				var kept := PackedInt32Array()
				for ref: int in _spill.get(key, PackedInt32Array()):
					if (ref >> 16) != id:
						kept.append(ref)
				if kept.is_empty():
					_spill.erase(key)
				else:
					_spill[key] = kept
			_chunks.erase(id)
			stats["chunks_unloaded"] += 1


func active_chunk_count() -> int:
	return _chunks.size()


func is_loaded(id: int) -> bool:
	return _chunks.has(id)


## Approximate bytes held for one loaded chunk.
func chunk_bytes(id: int) -> int:
	var c: Chunk = _chunks.get(id)
	return c.bytes if c != null else 0


func _load(id: int) -> Chunk:
	var t0 := Time.get_ticks_usec()
	var cx := id % GRID
	var cz := id / GRID
	var c := Chunk.new()
	c.id = id
	c.ox = cx * CHUNK - HALF
	c.oz = cz * CHUNK - HALF
	var stem := "chunk_%02d_%02d" % [cx, cz]
	var hb := FileAccess.get_file_as_bytes(map_dir.path_join("server/heightfields/%s.h16" % stem)) \
			if FileAccess.file_exists(map_dir.path_join("server/heightfields/%s.h16" % stem)) else PackedByteArray()
	if hb.size() == NODES * NODES * 2:
		var k := (height_hi - height_lo) / 65535.0
		c.heights.resize(NODES * NODES)
		for i in NODES * NODES:
			c.heights[i] = height_lo + float(hb.decode_u16(i * 2)) * k
		c.has_heights = true
		_assign_pads(c)
	var sb_path := map_dir.path_join("server/heightfields/%s.s8" % stem)
	if FileAccess.file_exists(sb_path):
		var sb := FileAccess.get_file_as_bytes(sb_path)
		if sb.size() == NODES * NODES:
			c.surfaces = sb
	c.cells.resize(CELLS * CELLS)
	var bpath := map_dir.path_join("chunks/collision/%s_bld.json" % stem)
	if FileAccess.file_exists(bpath):
		var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(bpath))
		if typeof(doc) == TYPE_DICTIONARY:
			c.fp_offset.append(0)
			for b: Dictionary in doc.get("buildings", []):
				var a: Array = b["aabb"]
				var pts: Array = b["fp"]
				if pts.size() < 3:
					continue
				var i := c.count
				c.count += 1
				c.aabb.append_array(PackedFloat32Array([a[0], a[1], a[2], a[3]]))
				c.y0.append(float(b["y0"]) - SKIRT)
				var top := float(b.get("ycol", b.get("y1", 0.0)))
				c.y1.append(top)
				c.max_top = maxf(c.max_top, top)
				for p: Array in pts:
					c.fp.append(p[0])
					c.fp.append(p[1])
				c.fp_offset.append(c.fp.size() / 2)
				var i0 := int(floor((float(a[0]) - c.ox) / CELL))
				var i1 := int(floor((float(a[2]) - c.ox) / CELL))
				var j0 := int(floor((float(a[1]) - c.oz) / CELL))
				var j1 := int(floor((float(a[3]) - c.oz) / CELL))
				for cj in range(j0, j1 + 1):
					for ci in range(i0, i1 + 1):
						if ci >= 0 and cj >= 0 and ci < CELLS and cj < CELLS:
							c.cells[cj * CELLS + ci].append(i)
						else:
							# The footprint reaches into a neighbouring chunk: list it under the global cell.
							var key := (cz * CELLS + cj + 64) * 4096 + cx * CELLS + ci + 64
							var l: PackedInt32Array = _spill.get(key, PackedInt32Array())
							l.append(id << 16 | i)
							_spill[key] = l
							c.spill_keys.append(key)
	var cell_ints := 0
	for l in c.cells:
		cell_ints += l.size()
	c.bytes = c.heights.size() * 4 + c.surfaces.size() + c.aabb.size() * 4 + c.y0.size() * 8 + c.fp.size() * 4 \
			+ c.fp_offset.size() * 4 + cell_ints * 4 + CELLS * CELLS * 16
	_chunks[id] = c
	stats["chunks_loaded"] += 1
	stats["buildings"] += c.count
	stats["load_ms_total"] += (Time.get_ticks_usec() - t0) / 1000.0
	return c


func _chunk_at(x: float, z: float) -> Chunk:
	var id := chunk_id_at(x, z)
	if id < 0:
		return null
	var c: Chunk = _chunks.get(id)
	if c == null and lazy:
		c = _load(id)
	return c


# ------------------------------------------------------------------ queries ---

## Ground height (ground truth grid: roads graded, building pads levelled,
## venue pads applied: inside a venue this is the venue floor) at
## a global position, bilinear over the 15.6 m field. NAN outside the active chunks.
func height_at(pos: Vector3) -> float:
	var c := _chunk_at(pos.x, pos.z)
	if c == null or not c.has_heights:
		return NAN
	return _height_in(c, pos.x, pos.z)


static func _height_in(c: Chunk, x: float, z: float) -> float:
	var fx := clampf((x - c.ox) / SPACING, 0.0, NODES - 1.0001)
	var fz := clampf((z - c.oz) / SPACING, 0.0, NODES - 1.0001)
	var ix := int(fx)
	var iz := int(fz)
	var tx := fx - ix
	var tz := fz - iz
	var i := iz * NODES + ix
	var h := c.heights
	var y := lerpf(lerpf(h[i], h[i + 1], tx), lerpf(h[i + NODES], h[i + NODES + 1], tx), tz)
	for pad: Object in c.pads:
		y = pad.call(&"height", x, z, y)
	return y


## ebike::Surface id (0..9) of the ground at a global position (nearest node of
## the 15.6 m field; water reads as Mud). Grass outside the active chunks.
func surface_at(pos: Vector3) -> int:
	var raw := surface_raw_at(pos)
	if raw == WATER_RAW:
		return WATER_SURFACE
	return raw if raw <= 9 else 8


func surface_raw_at(pos: Vector3) -> int:
	var c := _chunk_at(pos.x, pos.z)
	if c == null or c.surfaces.is_empty():
		return 8
	var ix := clampi(int(round((pos.x - c.ox) / SPACING)), 0, NODES - 1)
	var iz := clampi(int(round((pos.z - c.oz) / SPACING)), 0, NODES - 1)
	return c.surfaces[iz * NODES + ix]


## True when nothing blocks the segment a-b: no building prism and no terrain.
## Signature of WorldContext.los_override.
func line_of_sight(a: Vector3, b: Vector3, with_terrain := true) -> bool:
	stats["los_queries"] += 1
	var dx := b.x - a.x
	var dz := b.z - a.z
	var len2 := sqrt(dx * dx + dz * dz)
	# --- terrain: sample the height field along the segment --------------------
	var steps := int(len2 / TERRAIN_STEP) if with_terrain else 0
	if steps > 0:
		var inv := 1.0 / (steps + 1)
		for k in range(1, steps + 1):
			var t := k * inv
			var x := a.x + dx * t
			var z := a.z + dz * t
			var c := _chunk_at(x, z)
			if c != null and c.has_heights and a.y + (b.y - a.y) * t < _height_in(c, x, z):
				return false
	# --- buildings: walk the 62.5 m cells the segment crosses -------------------
	var gx := int(floor((a.x + HALF) / CELL))
	var gz := int(floor((a.z + HALF) / CELL))
	var gx1 := int(floor((b.x + HALF) / CELL))
	var gz1 := int(floor((b.z + HALF) / CELL))
	var step_x := 1 if dx > 0.0 else -1
	var step_z := 1 if dz > 0.0 else -1
	var t_max_x := 1.0e30
	var t_max_z := 1.0e30
	var t_dx := 1.0e30
	var t_dz := 1.0e30
	if absf(dx) > 1.0e-9:
		var edge := (gx + (1 if dx > 0.0 else 0)) * CELL - HALF
		t_max_x = (edge - a.x) / dx
		t_dx = CELL / absf(dx)
	if absf(dz) > 1.0e-9:
		var edge := (gz + (1 if dz > 0.0 else 0)) * CELL - HALF
		t_max_z = (edge - a.z) / dz
		t_dz = CELL / absf(dz)
	var y_low := minf(a.y, b.y)
	var guard := 0
	while guard < 1024:
		guard += 1
		var ccx := gx >> 4
		var ccz := gz >> 4
		if ccx >= 0 and ccz >= 0 and ccx < GRID and ccz < GRID:
			var c: Chunk = _chunks.get(ccz * GRID + ccx)
			if c == null and lazy:
				c = _load(ccz * GRID + ccx)
			if c != null and c.count > 0 and y_low <= c.max_top:
				for i: int in c.cells[(gz & 15) * CELLS + (gx & 15)]:
					if _segment_hits_building(c, i, a, b, dx, dz):
						return false
		if not _spill.is_empty():
			var key := (gz + 64) * 4096 + gx + 64
			if _spill.has(key):
				for ref: int in _spill[key]:
					var oc: Chunk = _chunks.get(ref >> 16)
					if oc != null and _segment_hits_building(oc, ref & 0xFFFF, a, b, dx, dz):
						return false
		if gx == gx1 and gz == gz1:
			break
		if t_max_x < t_max_z:
			if t_max_x > 1.0:
				break
			gx += step_x
			t_max_x += t_dx
		else:
			if t_max_z > 1.0:
				break
			gz += step_z
			t_max_z += t_dz
	return true


static func _segment_hits_building(c: Chunk, i: int, a: Vector3, b: Vector3, dx: float, dz: float) -> bool:
	# Slab test against the footprint's bounding box in x / z.
	var t0 := 0.0
	var t1 := 1.0
	var k := i * 4
	if absf(dx) < 1.0e-9:
		if a.x < c.aabb[k] or a.x > c.aabb[k + 2]:
			return false
	else:
		var ta := (c.aabb[k] - a.x) / dx
		var tb := (c.aabb[k + 2] - a.x) / dx
		t0 = maxf(t0, minf(ta, tb))
		t1 = minf(t1, maxf(ta, tb))
		if t0 > t1:
			return false
	if absf(dz) < 1.0e-9:
		if a.z < c.aabb[k + 1] or a.z > c.aabb[k + 3]:
			return false
	else:
		var ta := (c.aabb[k + 1] - a.z) / dz
		var tb := (c.aabb[k + 3] - a.z) / dz
		t0 = maxf(t0, minf(ta, tb))
		t1 = minf(t1, maxf(ta, tb))
		if t0 > t1:
			return false
	var top := c.y1[i]
	var bottom := c.y0[i]
	var dy := b.y - a.y
	var ya := a.y + dy * t0
	var yb := a.y + dy * t1
	if minf(ya, yb) > top or maxf(ya, yb) < bottom:
		return false
	# Exact: the parts of the segment inside the footprint polygon.
	var p0 := c.fp_offset[i]
	var p1 := c.fp_offset[i + 1]
	var n := p1 - p0
	var ts := PackedFloat32Array()
	var j := p1 - 1
	var inside_a := false
	for m in range(p0, p1):
		var ex := c.fp[m * 2]
		var ez := c.fp[m * 2 + 1]
		var fx := c.fp[j * 2]
		var fz := c.fp[j * 2 + 1]
		# Point-in-polygon for `a` (ray along +x).
		if (ez > a.z) != (fz > a.z) and a.x < (fx - ex) * (a.z - ez) / (fz - ez) + ex:
			inside_a = not inside_a
		# Segment a-b against the edge e-f.
		var ux := fx - ex
		var uz := fz - ez
		var den := dx * uz - dz * ux
		if absf(den) > 1.0e-12:
			var t := ((ex - a.x) * uz - (ez - a.z) * ux) / den
			var s := ((ex - a.x) * dz - (ez - a.z) * dx) / den
			if t >= 0.0 and t <= 1.0 and s >= 0.0 and s <= 1.0:
				ts.append(t)
		j = m
	if n < 3:
		return false
	if ts.is_empty():
		# No crossing: entirely inside or entirely outside.
		return inside_a and minf(a.y, b.y) <= top and maxf(a.y, b.y) >= bottom
	ts.sort()
	var prev := 0.0
	var inside := inside_a
	for t in ts:
		if inside:
			var y_in0 := a.y + dy * prev
			var y_in1 := a.y + dy * t
			if minf(y_in0, y_in1) <= top and maxf(y_in0, y_in1) >= bottom:
				return true
		inside = not inside
		prev = t
	if inside:
		var y_in0 := a.y + dy * prev
		if minf(y_in0, b.y) <= top and maxf(y_in0, b.y) >= bottom:
			return true
	return false


## Building prism under / around a point: {y0, y1} of the first footprint that
## contains the x / z position, or {} (spawn validation, "is this spot free").
func building_at(pos: Vector3) -> Dictionary:
	var c := _chunk_at(pos.x, pos.z)
	if c == null or c.count == 0:
		return {}
	var ci := clampi(int((pos.x - c.ox) / CELL), 0, CELLS - 1)
	var cj := clampi(int((pos.z - c.oz) / CELL), 0, CELLS - 1)
	for i: int in c.cells[cj * CELLS + ci]:
		var k := i * 4
		if pos.x < c.aabb[k] or pos.x > c.aabb[k + 2] or pos.z < c.aabb[k + 1] or pos.z > c.aabb[k + 3]:
			continue
		var inside := false
		var j := c.fp_offset[i + 1] - 1
		for m in range(c.fp_offset[i], c.fp_offset[i + 1]):
			var ex := c.fp[m * 2]
			var ez := c.fp[m * 2 + 1]
			var fx := c.fp[j * 2]
			var fz := c.fp[j * 2 + 1]
			if (ez > pos.z) != (fz > pos.z) and pos.x < (fx - ex) * (pos.z - ez) / (fz - ez) + ex:
				inside = not inside
			j = m
		if inside:
			return {"y0": c.y0[i] + SKIRT, "y1": c.y1[i], "index": i, "chunk": c.id}
	return {}

class_name TerrainCells
extends RefCounted
## Terrain collision of one chunk as small height-field cells, split by
## surface so that every collider carries ONE `surface` meta (the only scheme
## the bike's ground rays understand, native/gdextension/ground_query.h).
##
## A chunk is cut into 8 x 8 cells of 64 x 64 quads (125 m, 65 x 65 samples).
## A cell whose quads all have the same surface becomes one HeightMapShape3D.
## A mixed cell becomes one HeightMapShape3D per surface present, each with
## NaN (= hole) at every sample that does not touch a quad of that surface.
## Jolt drops every triangle that has a hole vertex, so each body covers
## exactly its own quads plus the triangles of neighbouring quads whose three
## corners happen to belong to it: bodies overlap by at most one quad along a
## surface boundary. The overlap is resolved by priority (PRIORITY_DROP): the
## boundary vertices of the less specific surface sit a few millimetres lower.
## Measured error: docs/WORLD_STREAMING.md section 6.
##
## Small cells also keep every physics insertion below 0.3 ms on the main
## thread (a 513 x 513 height field costs 11 ms to build in Jolt).

const CELL_QUADS := 64
const CELLS := 8
const CELL_NODES := CELL_QUADS + 1
const CELL_SIZE := CELL_QUADS * WorldData.SPACING      ## 125 m
## Metres a surface's boundary vertices are lowered, by ebike::Surface id: grass yields to everything,
## sealed surfaces (normally under a road mesh anyway) to the loose ones, mud / water bed wins.
const PRIORITY_DROP: PackedFloat32Array = [0.006, 0.006, 0.005, 0.005, 0.003, 0.002, 0.0, 0.001, 0.007, 0.004]


## Set to true ONLY once native/gdextension/ground_query.cpp reads the collider
## meta `surface_provider` (patch in docs/WORLD_STREAMING.md section 6.3):
## mixed cells then become one plain height field whose surface is looked up
## per hit, instead of one masked height field per surface. With the flag on
## and an unpatched library every mixed cell reports its first sample's surface.
static var native_provider := false


## Worker-thread part. `heights`: 513 x 513, `surf`: 512 x 512 raster or empty
## (= all grass). Returns [{x, z (cell centre, chunk-local), surface, data}].
static func build(heights: PackedFloat32Array, surf: PackedByteArray) -> Array:
	var out: Array = []
	var n := WorldData.NODES
	var px := WorldData.TILE_PX
	var have_surf := surf.size() == px * px
	for cj in CELLS:
		for ci in CELLS:
			var cell_h := PackedFloat32Array()
			var i0 := ci * CELL_QUADS
			var j0 := cj * CELL_QUADS
			for j in CELL_NODES:
				var a := (j0 + j) * n + i0
				cell_h.append_array(heights.slice(a, a + CELL_NODES))
			var cx := (ci + 0.5) * CELL_SIZE
			var cz := (cj + 0.5) * CELL_SIZE
			if not have_surf:
				out.append({"x": cx, "z": cz, "surface": WorldData.SURFACE_GRASS, "data": cell_h})
				continue
			var cell_s := PackedByteArray()
			for j in CELL_QUADS:
				var a := (j0 + j) * px + i0
				cell_s.append_array(surf.slice(a, a + CELL_QUADS))
			var first := cell_s[0]
			if native_provider:
				# One unmasked body; the bike asks WorldSurface at the hit position.
				out.append({"x": cx, "z": cz, "surface": WorldData.surface_from_raw(first), "data": cell_h,
						"provider": cell_s.count(first) != cell_s.size()})
				continue
			if cell_s.count(first) == cell_s.size():
				out.append({"x": cx, "z": cz, "surface": WorldData.surface_from_raw(first), "data": cell_h})
				continue
			# Mixed cell: one masked copy per ebike::Surface present.
			var by_surface := {}
			var nan_fill := PackedFloat32Array()
			nan_fill.resize(CELL_NODES * CELL_NODES)
			nan_fill.fill(NAN)
			var v_first := PackedByteArray()
			v_first.resize(CELL_NODES * CELL_NODES)
			v_first.fill(254)
			var v_mixed := PackedByteArray()
			v_mixed.resize(CELL_NODES * CELL_NODES)
			var q := 0
			for j in CELL_QUADS:
				var row := j * CELL_NODES
				for i in CELL_QUADS:
					var sid := cell_s[q]
					q += 1
					if sid > 9:
						sid = WorldData.WATER_SURFACE if sid == WorldData.WATER_RAW else WorldData.SURFACE_GRASS
					var d: PackedFloat32Array
					if by_surface.has(sid):
						d = by_surface[sid]
					else:
						d = nan_fill.duplicate()
					for k: int in [row + i, row + i + 1, row + i + CELL_NODES, row + i + CELL_NODES + 1]:
						d[k] = cell_h[k]
						if v_first[k] == 254:
							v_first[k] = sid
						elif v_first[k] != sid:
							v_mixed[k] = 1
					by_surface[sid] = d
			# Where two bodies overlap (see the header) the one that is higher wins the ray. Vertices on a
			# surface boundary are lowered by 1 mm per priority rank, so the overlap always resolves to the
			# more specific surface (a 2 m dirt track in a paddock reports dirt, not grass).
			var boundary := PackedInt32Array()
			for k in v_mixed.size():
				if v_mixed[k] == 1:
					boundary.append(k)
			for sid: int in by_surface:
				var d: PackedFloat32Array = by_surface[sid]
				var drop := PRIORITY_DROP[sid]
				if drop > 0.0:
					for k in boundary:
						d[k] -= drop          # NaN stays NaN
				out.append({"x": cx, "z": cz, "surface": sid, "data": d})
	return out


## One flat cell set for a chunk without a height tile (fallback ground).
static func build_flat(y: float) -> Array:
	var d := PackedFloat32Array()
	d.resize(4)
	d.fill(y)
	return [{"x": WorldData.CHUNK * 0.5, "z": WorldData.CHUNK * 0.5, "surface": WorldData.SURFACE_GRASS, "data": d, "flat": true}]


## Main-thread part: the collider of one cell.
static func make_body(cell: Dictionary, layer: int) -> StaticBody3D:
	var shape := HeightMapShape3D.new()
	var flat: bool = cell.get("flat", false)
	var nodes := 2 if flat else CELL_NODES
	shape.map_width = nodes
	shape.map_depth = nodes
	shape.map_data = cell["data"]
	var body := StaticBody3D.new()
	body.collision_layer = layer
	body.collision_mask = 0
	body.set_meta(&"surface", int(cell["surface"]))
	body.set_meta(&"kind", &"terrain")
	if cell.get("provider", false):
		body.set_meta(&"surface_provider", Callable(WorldSurface, &"surface_at"))
	var cs := CollisionShape3D.new()
	cs.shape = shape
	var s := WorldData.CHUNK if flat else WorldData.SPACING
	cs.scale = Vector3(s, 1.0, s)
	body.position = Vector3(float(cell["x"]), 0.0, float(cell["z"]))
	body.add_child(cs)
	return body

class_name ChunkDressingLawn
extends RefCounted
## Blends the lawns of the venues that are embedded in the Oran Park map into
## the dry terrain around them.
##
## A venue brings its own ground mesh (TrackBuilder.build_ground: nodes named
## "Ground_<x>_<z>", vertex-coloured, a saturated lawn green) that ends in a
## straight line at the venue's rectangle, against terrain that is tan and
## olive. soften() recolours the vertices of those meshes after the venues are
## built: within `fade_m` of the rectangle's edge the green runs out into the
## terrain's dry colour (with a little noise so the line is not straight), and
## the whole lawn is pulled `interior` of the way there. Only vertex colours
## change: no terrain, shader or venue code is involved, and the stand-alone
## venue scenes keep their own look.

## Vertex colour (sRGB, before the venue's ground texture) that renders like the dry grass of the terrain.
const DRY := Color(0.45, 0.445, 0.27)
## The lawn green of TrackBuilder's palette that the brightness of a vertex is measured against.
const LAWN_LUMA := 0.37

static var enabled := true


## Recolours every venue ground mesh under `world`. -> number of meshes changed.
static func soften(world: Node, fade_m := 14.0, interior := 0.3) -> int:
	if not enabled or world == null:
		return 0
	var by_parent := {}
	for node in world.find_children("Ground_*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if mi.mesh is ArrayMesh and not mi.has_meta(&"lawn_softened"):
			if not by_parent.has(mi.get_parent()):
				by_parent[mi.get_parent()] = []
			(by_parent[mi.get_parent()] as Array).append(mi)
	var changed := 0
	var noise := FastNoiseLite.new()
	noise.seed = 77
	noise.frequency = 0.06
	for parent: Node in by_parent:
		var list: Array = by_parent[parent]
		var box := AABB()
		var first := true
		for mi: MeshInstance3D in list:
			var b := mi.transform * mi.mesh.get_aabb()
			box = b if first else box.merge(b)
			first = false
		for mi: MeshInstance3D in list:
			if _recolour(mi, box, fade_m, interior, noise):
				changed += 1
	return changed


static func _luma(c: Color) -> float:
	return c.r * 0.3 + c.g * 0.55 + c.b * 0.15


static func _recolour(mi: MeshInstance3D, box: AABB, fade_m: float, interior: float, noise: FastNoiseLite) -> bool:
	var src := mi.mesh as ArrayMesh
	var out := ArrayMesh.new()
	var touched := false
	for s in src.get_surface_count():
		var arr := src.surface_get_arrays(s)
		var mat := src.surface_get_material(s)
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var base := mat as BaseMaterial3D
		if arr[Mesh.ARRAY_COLOR] != null and base != null and base.vertex_color_use_as_albedo:
			var cols: PackedColorArray = arr[Mesh.ARRAY_COLOR]
			for i in verts.size():
				var p := mi.transform * verts[i]
				var edge := minf(minf(p.x - box.position.x, box.end.x - p.x), minf(p.z - box.position.z, box.end.z - p.z))
				edge += noise.get_noise_2d(p.x, p.z) * fade_m * 0.3
				var t := maxf(interior, 1.0 - smoothstep(0.0, fade_m, edge))
				var c := cols[i]
				var k := clampf(_luma(c) / LAWN_LUMA, 0.7, 1.3)          # keep the lawn's own light and dark patches
				cols[i] = Color(lerpf(c.r, DRY.r * k, t), lerpf(c.g, DRY.g * k, t), lerpf(c.b, DRY.b * k, t), c.a)
			arr[Mesh.ARRAY_COLOR] = cols
			touched = true
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		out.surface_set_material(s, mat)
	if touched:
		mi.mesh = out
		mi.set_meta(&"lawn_softened", true)
	return touched

class_name ChunkDressingMeshes
extends RefCounted
## Meshes, textures and materials of the world dressing (ChunkDressingLoader):
## everything is built in code, once, and shared by every chunk.
##
##   kinds 0 - 2  trees: tall open-crowned gum, broad street tree, small paperbark
##   kind 3       street light (arm along +X)
##   kind 4       road sign (plate faces +Z; the face comes from a drawn atlas)
##   kind 5, 6    fence panels 1 m long along X (the instance scales X): steel sheet, wire mesh
##
## The tree impostor atlas is rasterised here from the tree meshes themselves
## (albedo + normal, four views around each species), so a card has the
## colours and the shading of the mesh it replaces; it is kept in
## user://cache between runs. No asset files, no downloads.

const KIND_NAMES: PackedStringArray = ["gum", "street_tree", "paperbark", "light", "sign", "fence_panel", "fence_wire"]
const TREE_KINDS := 3
const KIND_LIGHT := 3
const KIND_SIGN := 4
const KIND_FENCE_PANEL := 5
const KIND_FENCE_WIRE := 6
const TILE := 128                    ## impostor atlas: VIEWS views (columns) x 3 species (rows) of TILE x TILE pixels
const VIEWS := 4                     ## seen from +Z, +X, -Z, -X
const TILE_PAD := 5
const SIGN_TILE := 128
const FENCE_HEIGHT := 1.8

static var _meshes: Array[Mesh] = []
static var _impostor: Mesh
static var _tree_material: ShaderMaterial
static var _impostor_material: ShaderMaterial
static var _prop_material: StandardMaterial3D
static var _sign_material: ShaderMaterial
static var _wire_material: StandardMaterial3D
static var _sizes: Array[Vector2] = []       # per tree species: crown width, height (m)
static var _tris := PackedInt32Array()
static var build_ms := 0.0
static var impostor_from_cache := false


## Builds everything (main thread, about 0.1 s the first time; later calls return at once).
static func ensure() -> void:
	if not _meshes.is_empty():
		return
	var t0 := Time.get_ticks_usec()
	_prop_material = StandardMaterial3D.new()
	_prop_material.resource_name = "dressing_prop"
	_prop_material.vertex_color_use_as_albedo = true
	_prop_material.vertex_color_is_srgb = true
	_prop_material.roughness = 0.62
	_prop_material.metallic_specular = 0.35
	_tree_material = ShaderMaterial.new()
	_tree_material.resource_name = "dressing_tree"
	_tree_material.shader = load("res://world/chunk_dressing_tree.gdshader")
	var builders: Array[Callable] = [_gum, _street_tree, _paperbark]
	var tree_data: Array = []
	for k in TREE_KINDS:
		var b := Builder.new()
		builders[k].call(b)
		tree_data.append(b)
		var mesh := b.commit(_tree_material)
		_meshes.append(mesh)
		_tris.append(b.tri_count())
		var box := mesh.get_aabb()
		var reach := maxf(maxf(absf(box.position.x), absf(box.end.x)), maxf(absf(box.position.z), absf(box.end.z)))
		_sizes.append(Vector2(reach * 2.0, box.end.y))
	for make: Callable in [_light, _sign, _fence_panel, _fence_wire]:
		var b := Builder.new()
		make.call(b)
		_tris.append(b.tri_count())
		_meshes.append(b.mesh)
	_build_impostor(tree_data)
	build_ms = (Time.get_ticks_usec() - t0) / 1000.0


static func mesh(kind: int) -> Mesh:
	ensure()
	return _meshes[kind]


static func impostor_mesh() -> Mesh:
	ensure()
	return _impostor


static func tree_material() -> ShaderMaterial:
	ensure()
	return _tree_material


static func impostor_material() -> ShaderMaterial:
	ensure()
	return _impostor_material


## Crown width and height (m) of a tree species at scale 1.
static func tree_size(kind: int) -> Vector2:
	ensure()
	return _sizes[kind]


## Triangles of the mesh of a kind (impostor: 2).
static func triangles(kind: int) -> int:
	ensure()
	return _tris[kind]


static func impostor_textures() -> Array:
	ensure()
	return [_impostor_material.get_shader_parameter(&"albedo_tex"), _impostor_material.get_shader_parameter(&"normal_tex")]


static func sign_texture() -> Texture2D:
	ensure()
	return _sign_material.get_shader_parameter(&"face_tex")


# ------------------------------------------------------------------ builder ---

class Builder:
	extends RefCounted
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var uvs := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var indices := PackedInt32Array()
	var mesh: ArrayMesh
	var rng := RandomNumberGenerator.new()
	var extra_tris := 0

	func tri_count() -> int:
		return indices.size() / 3 + extra_tris

	func add(p: Vector3, n: Vector3, c: Color, uv := Vector2.ZERO, uv2 := Vector2.ZERO) -> int:
		verts.append(p)
		normals.append(n)
		colors.append(c)
		uvs.append(uv)
		uv2s.append(uv2)
		return verts.size() - 1

	## Triangle wound so that its front (clockwise in Godot) is on the side of the vertex normals.
	func tri(a: int, b: int, c: int) -> void:
		var face := (verts[b] - verts[a]).cross(verts[c] - verts[a])
		if face.dot(normals[a] + normals[b] + normals[c]) > 0.0:
			indices.append(a); indices.append(c); indices.append(b)
		else:
			indices.append(a); indices.append(b); indices.append(c)

	func quad(a: int, b: int, c: int, d: int) -> void:
		tri(a, b, c)
		tri(a, c, d)

	func _ring(center: Vector3, axis: Vector3, radius: float, sides: int, col: Color) -> int:
		var u := axis.cross(Vector3.RIGHT if absf(axis.x) < 0.8 else Vector3.BACK).normalized()
		var v := axis.cross(u).normalized()
		var first := verts.size()
		for i in sides:
			var a := TAU * i / sides
			var dir := u * cos(a) + v * sin(a)
			add(center + dir * radius, dir, col)
		return first

	## Tapered tube through `path` (radii and colours per point); the last ring is closed with a cap.
	func tube(path: PackedVector3Array, radii: PackedFloat32Array, sides: int, cols: PackedColorArray, cap := true) -> void:
		var prev := -1
		for i in path.size():
			var axis := (path[mini(i + 1, path.size() - 1)] - path[maxi(i - 1, 0)]).normalized()
			var ring := _ring(path[i], axis, radii[i], sides, cols[mini(i, cols.size() - 1)])
			if prev >= 0:
				for s in sides:
					var s1 := (s + 1) % sides
					quad(prev + s, prev + s1, ring + s1, ring + s)
			prev = ring
		if cap:
			var last := path.size() - 1
			var axis := (path[last] - path[last - 1]).normalized()
			var tip := add(path[last] + axis * radii[last] * 0.5, axis, cols[mini(last, cols.size() - 1)])
			for s in sides:
				tri(prev + s, prev + (s + 1) % sides, tip)

	## A lump of foliage: a low-poly ellipsoid with a ragged surface, lighter on top, flattened underneath.
	func blob(c: Vector3, r: Vector3, rings: int, segs: int, top: Color, bottom: Color, rough := 0.22, sway := 1.0, under := 0.8) -> void:
		var first := verts.size()
		var spin := rng.randf() * TAU
		for j in rings + 1:
			var lat := PI * j / rings
			var count := 1 if j == 0 or j == rings else segs
			for i in count:
				var lon := spin + TAU * (i + 0.5 * (j % 2)) / segs
				var dir := Vector3(sin(lat) * cos(lon), cos(lat), sin(lat) * sin(lon))
				var d := 1.0 + rough * (rng.randf() * 2.0 - 1.0)
				var p := dir * r * d
				if p.y < 0.0:
					p.y *= under
				var n := (Vector3(dir.x / r.x, dir.y / r.y, dir.z / r.z).normalized() + Vector3(0.0, 0.35, 0.0)).normalized()
				var t := smoothstep(-0.7, 0.8, dir.y + (rng.randf() - 0.5) * 0.5)
				var col := bottom.lerp(top, t)
				var k := 1.0 + (rng.randf() - 0.5) * 0.16
				add(c + p, n, Color(col.r * k, col.g * k, col.b * k, sway))
		# top cap, bands, bottom cap
		for i in segs:
			tri(first, first + 1 + i, first + 1 + (i + 1) % segs)
		for j in range(1, rings - 1):
			var a := first + 1 + (j - 1) * segs
			var b := a + segs
			for i in segs:
				var i1 := (i + 1) % segs
				if j % 2 == 1:
					tri(a + i, b + i, a + i1)
					tri(a + i1, b + i, b + i1)
				else:
					tri(a + i, b + i, b + i1)
					tri(a + i, b + i1, a + i1)
		var last := verts.size() - 1
		var ring := first + 1 + (rings - 2) * segs
		for i in segs:
			tri(last, ring + (i + 1) % segs, ring + i)

	## Axis-aligned box (min corner a, max corner b) with face normals.
	func box(a: Vector3, b: Vector3, col: Color, top_col := Color(-1, 0, 0)) -> void:
		var tc := top_col if top_col.r >= 0.0 else col
		var faces := [
			[Vector3.RIGHT, [Vector3(b.x, a.y, a.z), Vector3(b.x, a.y, b.z), Vector3(b.x, b.y, b.z), Vector3(b.x, b.y, a.z)]],
			[Vector3.LEFT, [Vector3(a.x, a.y, a.z), Vector3(a.x, a.y, b.z), Vector3(a.x, b.y, b.z), Vector3(a.x, b.y, a.z)]],
			[Vector3.BACK, [Vector3(a.x, a.y, b.z), Vector3(b.x, a.y, b.z), Vector3(b.x, b.y, b.z), Vector3(a.x, b.y, b.z)]],
			[Vector3.FORWARD, [Vector3(a.x, a.y, a.z), Vector3(b.x, a.y, a.z), Vector3(b.x, b.y, a.z), Vector3(a.x, b.y, a.z)]],
			[Vector3.UP, [Vector3(a.x, b.y, a.z), Vector3(b.x, b.y, a.z), Vector3(b.x, b.y, b.z), Vector3(a.x, b.y, b.z)]],
			[Vector3.DOWN, [Vector3(a.x, a.y, a.z), Vector3(b.x, a.y, a.z), Vector3(b.x, a.y, b.z), Vector3(a.x, a.y, b.z)]],
		]
		for f: Array in faces:
			var n: Vector3 = f[0]
			var q: Array = f[1]
			var i0 := verts.size()
			for p: Vector3 in q:
				add(p, n, tc if p.y >= b.y - 0.001 and top_col.r >= 0.0 else col)
			quad(i0, i0 + 1, i0 + 2, i0 + 3)

	func arrays() -> Array:
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = verts
		arr[Mesh.ARRAY_NORMAL] = normals
		arr[Mesh.ARRAY_COLOR] = colors
		arr[Mesh.ARRAY_TEX_UV] = uvs
		arr[Mesh.ARRAY_TEX_UV2] = uv2s
		arr[Mesh.ARRAY_INDEX] = indices
		return arr

	func commit(material: Material, into: ArrayMesh = null) -> ArrayMesh:
		mesh = into if into != null else ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays())
		mesh.surface_set_material(mesh.get_surface_count() - 1, material)
		return mesh


static func _c(r: float, g: float, b: float, a := 0.0) -> Color:
	return Color(r, g, b, a)


static func _limb(b: Builder, from: Vector3, to: Vector3, r0: float, r1: float, sides: int, col0: Color, col1: Color, bend := 0.12) -> void:
	var mid := from.lerp(to, 0.5) + Vector3(0.0, from.distance_to(to) * bend, 0.0)
	b.tube([from, mid, to], [r0, (r0 + r1) * 0.5, r1], sides, [col0, col0.lerp(col1, 0.5), col1])


# -------------------------------------------------------------------- trees ---

## Tall open-crowned eucalypt: pale smooth trunk, a few long limbs, loose clumps of grey-green leaves.
static func _gum(b: Builder) -> void:
	b.rng.seed = 4101
	var bark0 := _c(0.50, 0.46, 0.40)
	var bark1 := _c(0.69, 0.66, 0.60)
	var top := _c(0.37, 0.43, 0.27)
	var low := _c(0.23, 0.28, 0.18)
	b.tube([Vector3(0, -0.5, 0), Vector3(0.05, 1.2, 0.0), Vector3(0.28, 4.2, 0.1), Vector3(0.1, 7.4, -0.2)],
		[0.42, 0.33, 0.27, 0.2], 6, [bark0, bark0.lerp(bark1, 0.6), bark1, bark1], false)
	var fork := Vector3(0.1, 7.4, -0.2)
	var ends: Array[Vector3] = [Vector3(2.9, 10.6, 0.7), Vector3(-2.5, 11.2, 1.4), Vector3(0.6, 12.0, -2.6), Vector3(-1.5, 10.0, -2.2)]
	for e in ends:
		_limb(b, fork, e, 0.17, 0.06, 4, bark1, bark1)
	_limb(b, Vector3(0.26, 4.4, 0.1), Vector3(-3.0, 7.9, 0.9), 0.13, 0.05, 4, bark1, bark1, 0.05)
	# Each limb carries a main clump and a smaller one hanging beside it.
	b.blob(Vector3(3.1, 11.6, 0.8), Vector3(2.3, 1.9, 2.2), 4, 8, top, low, 0.24)
	b.blob(Vector3(4.2, 10.3, -0.6), Vector3(1.4, 1.2, 1.4), 3, 6, top, low, 0.3)
	b.blob(Vector3(-2.7, 12.3, 1.5), Vector3(2.3, 2.0, 2.4), 4, 8, top, low, 0.24)
	b.blob(Vector3(-3.9, 10.9, 2.6), Vector3(1.4, 1.2, 1.4), 3, 6, top, low, 0.3)
	b.blob(Vector3(0.7, 13.2, -2.8), Vector3(2.4, 1.9, 2.3), 4, 8, top, low, 0.24)
	b.blob(Vector3(-1.7, 10.7, -2.5), Vector3(1.9, 1.6, 1.9), 4, 7, top, low, 0.26)
	b.blob(Vector3(-3.3, 8.5, 1.0), Vector3(1.7, 1.4, 1.7), 3, 6, top, low, 0.3)
	b.blob(Vector3(0.2, 14.2, 0.0), Vector3(2.1, 1.7, 2.1), 4, 8, top, low, 0.24)
	b.blob(Vector3(1.5, 9.9, 2.5), Vector3(1.5, 1.3, 1.5), 3, 6, top, low, 0.3)


## Dense spreading street tree: short dark trunk, one rounded mass of deep green.
static func _street_tree(b: Builder) -> void:
	b.rng.seed = 4202
	var bark0 := _c(0.25, 0.22, 0.19)
	var bark1 := _c(0.33, 0.29, 0.25)
	var top := _c(0.31, 0.40, 0.20)
	var low := _c(0.18, 0.25, 0.13)
	b.tube([Vector3(0, -0.5, 0), Vector3(0.0, 1.0, 0.0), Vector3(0.05, 2.9, 0.0)], [0.34, 0.25, 0.22], 6, [bark0, bark0, bark1], false)
	var fork := Vector3(0.05, 2.9, 0.0)
	var limb_ends: Array[Vector3] = [Vector3(1.7, 4.6, 0.5), Vector3(-1.3, 4.7, 1.2), Vector3(-0.4, 4.9, -1.6)]
	for e in limb_ends:
		_limb(b, fork, e, 0.15, 0.07, 4, bark1, bark1, 0.03)
	b.blob(Vector3(0.0, 6.0, 0.0), Vector3(3.3, 2.7, 3.3), 5, 9, top, low, 0.14, 0.7, 0.7)
	for i in 5:
		var a := TAU * i / 5.0 + 0.4
		var h := 4.9 + 1.4 * b.rng.randf()
		b.blob(Vector3(cos(a) * 2.5, h, sin(a) * 2.5), Vector3(2.2, 1.8, 2.2), 4, 7, top, low, 0.22, 1.0, 0.7)
	b.blob(Vector3(0.3, 7.9, 0.2), Vector3(2.3, 1.6, 2.3), 4, 7, top, low, 0.2)


## Small paperbark / bottlebrush: pale twin stems, a narrow upright crown of dull green.
static func _paperbark(b: Builder) -> void:
	b.rng.seed = 4303
	var bark0 := _c(0.56, 0.53, 0.47)
	var bark1 := _c(0.70, 0.67, 0.61)
	var top := _c(0.40, 0.45, 0.30)
	var low := _c(0.26, 0.31, 0.21)
	b.tube([Vector3(0.05, -0.5, 0), Vector3(0.12, 0.8, 0.02), Vector3(0.4, 2.3, 0.1), Vector3(0.5, 4.3, 0.2)],
		[0.2, 0.15, 0.12, 0.07], 5, [bark0, bark0, bark1, bark1])
	b.tube([Vector3(-0.05, -0.5, 0), Vector3(-0.15, 0.7, -0.05), Vector3(-0.45, 1.9, -0.15), Vector3(-0.75, 3.7, -0.3)],
		[0.17, 0.13, 0.1, 0.06], 5, [bark0, bark0, bark1, bark1])
	b.blob(Vector3(0.35, 3.5, 0.05), Vector3(1.55, 1.4, 1.5), 4, 7, top, low, 0.24)
	b.blob(Vector3(-0.55, 4.4, -0.25), Vector3(1.45, 1.35, 1.45), 4, 7, top, low, 0.24)
	b.blob(Vector3(0.25, 5.4, 0.1), Vector3(1.25, 1.3, 1.25), 4, 7, top, low, 0.24)
	b.blob(Vector3(0.0, 6.3, 0.0), Vector3(0.85, 0.9, 0.85), 3, 6, top, low, 0.26)
	b.blob(Vector3(1.15, 2.7, 0.6), Vector3(0.85, 0.8, 0.85), 3, 6, top, low, 0.26)
	b.blob(Vector3(-1.25, 3.0, -0.55), Vector3(0.9, 0.85, 0.9), 3, 6, top, low, 0.26)


# -------------------------------------------------------------------- props ---

## Street light, 9.4 m at scale 1: tapered pole, an outreach arm along +X, a flat lamp head.
static func _light(b: Builder) -> void:
	var steel := _c(0.50, 0.52, 0.53, 1.0)
	var dark := _c(0.30, 0.31, 0.32, 1.0)
	b.tube([Vector3(0, -0.4, 0), Vector3(0, 0.9, 0), Vector3(0, 8.6, 0), Vector3(0.25, 9.2, 0), Vector3(1.9, 9.4, 0)],
		[0.11, 0.085, 0.055, 0.05, 0.04], 6, [dark, steel, steel, steel, steel], false)
	b.box(Vector3(1.7, 9.33, -0.17), Vector3(2.5, 9.47, 0.17), dark)
	var i0 := b.verts.size()                                   # the lens under the head
	for p: Vector3 in [Vector3(1.8, 9.325, -0.12), Vector3(2.42, 9.325, -0.12), Vector3(2.42, 9.325, 0.12), Vector3(1.8, 9.325, 0.12)]:
		b.add(p, Vector3.DOWN, _c(0.93, 0.92, 0.84, 1.0))
	b.quad(i0, i0 + 1, i0 + 2, i0 + 3)
	b.commit(_prop_material)


## Sign: a 2.1 m post and a 0.75 m plate facing +Z; the shader picks the face from the instance colour.
static func _sign(b: Builder) -> void:
	_sign_material = ShaderMaterial.new()
	_sign_material.resource_name = "dressing_sign"
	_sign_material.shader = load("res://world/chunk_dressing_sign.gdshader")
	_sign_material.set_shader_parameter(&"face_tex", _sign_atlas())
	var grey := _c(0.42, 0.43, 0.44, 1.0)
	b.tube([Vector3(0, -0.3, 0), Vector3(0, 2.2, 0)], [0.03, 0.03], 5, [grey, grey], false)
	var h := 0.375
	var i0 := b.verts.size()
	var uv := [Vector2(0, 1), Vector2(1, 1), Vector2(1, 0), Vector2(0, 0)]
	var k := 0
	for p: Vector3 in [Vector3(-h, 2.0, 0.035), Vector3(h, 2.0, 0.035), Vector3(h, 2.75, 0.035), Vector3(-h, 2.75, 0.035)]:
		b.add(p, Vector3.BACK, Color.WHITE, uv[k], Vector2(1, 0))
		k += 1
	b.quad(i0, i0 + 1, i0 + 2, i0 + 3)
	b.commit(_sign_material)


## Steel-sheet fence panel: 1 m long (scaled by the instance), 1.8 m high, with a post at its start.
static func _fence_panel(b: Builder) -> void:
	var sheet := _c(0.56, 0.55, 0.50, 1.0)
	var cap := _c(0.47, 0.46, 0.42, 1.0)
	b.box(Vector3(-0.5, -0.3, -0.012), Vector3(0.5, FENCE_HEIGHT - 0.04, 0.012), sheet)
	b.box(Vector3(-0.5, FENCE_HEIGHT - 0.04, -0.025), Vector3(0.5, FENCE_HEIGHT, 0.025), cap)
	b.box(Vector3(-0.5, -0.3, -0.03), Vector3(-0.47, FENCE_HEIGHT + 0.01, 0.03), cap)
	b.commit(_prop_material)


## Wire fence: post, top and bottom rail (opaque) and a see-through mesh quad with a drawn diamond pattern.
static func _fence_wire(b: Builder) -> void:
	var steel := _c(0.50, 0.52, 0.52, 1.0)
	b.box(Vector3(-0.5, -0.3, -0.025), Vector3(-0.48, FENCE_HEIGHT + 0.02, 0.025), steel)
	b.box(Vector3(-0.5, FENCE_HEIGHT - 0.045, -0.02), Vector3(0.5, FENCE_HEIGHT, 0.02), steel)
	b.box(Vector3(-0.5, 0.05, -0.012), Vector3(0.5, 0.075, 0.012), steel)
	var mesh := b.commit(_prop_material)
	_wire_material = StandardMaterial3D.new()
	_wire_material.resource_name = "dressing_wire"
	_wire_material.albedo_texture = _wire_texture()
	_wire_material.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_wire_material.cull_mode = BaseMaterial3D.CULL_DISABLED
	_wire_material.roughness = 0.7
	_wire_material.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	var w := Builder.new()
	var uv := [Vector2(0, 6), Vector2(4, 6), Vector2(4, 0), Vector2(0, 0)]
	var k := 0
	for p: Vector3 in [Vector3(-0.5, 0.075, 0), Vector3(0.5, 0.075, 0), Vector3(0.5, FENCE_HEIGHT - 0.045, 0), Vector3(-0.5, FENCE_HEIGHT - 0.045, 0)]:
		w.add(p, Vector3.BACK, Color.WHITE, uv[k])
		k += 1
	w.quad(0, 1, 2, 3)
	w.commit(_wire_material, mesh)
	b.extra_tris = 2


static func _wire_texture() -> Texture2D:
	const N := 32
	var img := Image.create_empty(N, N, true, Image.FORMAT_RGBA8)
	for y in N:
		for x in N:
			var d := mini((x + y) % 16, (x - y + N) % 16)
			var line := d <= 1 or d >= 15
			img.set_pixel(x, y, Color(0.62, 0.64, 0.64, 0.92 if line else 0.06))
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


# ---------------------------------------------------------------- sign atlas ---

const FONT := {
	"0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
	"1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
	"4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
	"5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
	"6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
	"7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
	"8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
	"S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
	"T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
	"O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
	"P": ["11110", "10001", "10001", "11110", "10000", "10000", "10000"],
}


static func _text(img: Image, ox: int, oy: int, text: String, px: int, col: Color, origin: Vector2i) -> void:
	var x := ox
	for ch in text:
		var rows: Array = FONT[ch]
		for r in 7:
			var row: String = rows[r]
			for c in 5:
				if row[c] == "1":
					img.fill_rect(Rect2i(origin.x + x + c * px, origin.y + oy + r * px, px, px), col)
		x += 6 * px


## 4 x 2 faces of SIGN_TILE pixels: stop, give way, then 40 50 60 70 80 100. Generic shapes, no authority's artwork.
static func _sign_atlas() -> Texture2D:
	var n := SIGN_TILE
	var img := Image.create_empty(n * 4, n * 2, true, Image.FORMAT_RGBA8)
	img.fill(Color(1, 1, 1, 0))
	var red := Color(0.70, 0.09, 0.08)
	var white := Color(0.93, 0.93, 0.90)
	var black := Color(0.06, 0.06, 0.06)
	var faces := ["stop", "give_way", "40", "50", "60", "70", "80", "100"]
	for f in faces.size():
		var origin := Vector2i((f % 4) * n, (f / 4) * n)
		var c := (n - 1) * 0.5
		for y in n:
			for x in n:
				var dx := absf(x - c) / c
				var dy := absf(y - c) / c
				var col := Color(1, 1, 1, 0)
				match faces[f]:
					"stop":
						var oct := maxf(maxf(dx, dy), (dx + dy) * 0.7071)
						if oct <= 0.97:
							col = white if oct > 0.88 else red
					"give_way":
						# Triangle pointing down: full width at the top.
						var t := float(y) / (n - 1)
						var half := 1.0 - t * 1.08
						if t >= 0.03 and dx <= half:
							var inner: bool = t >= 0.2 and dx <= half - 0.24
							col = white if inner else red
					_:
						if dx <= 0.8 and dy <= 0.98:
							var edge := dx > 0.74 or dy > 0.92
							var r := Vector2(x - c, y - c * 1.0).length() / c
							col = black if edge else (red if r > 0.52 and r <= 0.70 else white)
				if col.a > 0.0:
					img.set_pixel(origin.x + x, origin.y + y, col)
		match faces[f]:
			"stop":
				_text(img, 20, 47, "STOP", 4, white, origin)
			"give_way":
				pass
			_:
				var s: String = faces[f]
				var px := 4 if s.length() == 2 else 3
				var width := s.length() * 6 * px - px
				_text(img, (n - width) / 2, (n - 7 * px) / 2, s, px, black, origin)
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


# ----------------------------------------------------------------- impostor ---

static func _build_impostor(tree_data: Array) -> void:
	var w := TILE * VIEWS
	var h := TILE * TREE_KINDS
	# The atlas only changes with the meshes: keep it in user:// under a name made from their vertices.
	var key := 17
	for k in TREE_KINDS:
		var b: Builder = tree_data[k]
		key = hash([key, b.verts, b.colors, b.indices, TILE, TILE_PAD, VIEWS])
	var stem := "user://cache/dressing_impostor_%08x" % (key & 0xffffffff)
	var img: Image = null
	var nimg: Image = null
	if FileAccess.file_exists(stem + "_a.png") and FileAccess.file_exists(stem + "_n.png"):
		img = Image.load_from_file(stem + "_a.png")
		nimg = Image.load_from_file(stem + "_n.png")
		if img == null or nimg == null or img.get_width() != w or img.get_height() != h or nimg.get_width() != w:
			img = null
	impostor_from_cache = img != null
	if img == null:
		var albedo := PackedByteArray()
		albedo.resize(w * h * 4)
		var normal := PackedByteArray()
		normal.resize(w * h * 3)
		normal.fill(128)
		for k in TREE_KINDS:
			var b: Builder = tree_data[k]
			# Empty texels carry the mean leaf colour so the mip levels do not darken the edge of the crown.
			var mean := Color(0, 0, 0)
			var count := 0
			for c in b.colors:
				if c.a > 0.5:
					mean += c
					count += 1
			mean /= maxf(count, 1.0)
			for y in TILE:
				for x in w:
					var o := ((k * TILE + y) * w + x) * 4
					albedo[o] = int(mean.r * 255.0)
					albedo[o + 1] = int(mean.g * 255.0)
					albedo[o + 2] = int(mean.b * 255.0)
					albedo[o + 3] = 0
			for view in VIEWS:
				_raster(b, _sizes[k], view, view * TILE, k * TILE, w, albedo, normal)
		img = Image.create_from_data(w, h, false, Image.FORMAT_RGBA8, albedo)
		nimg = Image.create_from_data(w, h, false, Image.FORMAT_RGB8, normal)
		DirAccess.make_dir_recursive_absolute("user://cache")
		img.save_png(stem + "_a.png")
		nimg.save_png(stem + "_n.png")
	img.convert(Image.FORMAT_RGBA8)
	nimg.convert(Image.FORMAT_RGB8)
	img.generate_mipmaps()
	nimg.generate_mipmaps()
	_impostor_material = ShaderMaterial.new()
	_impostor_material.resource_name = "dressing_impostor"
	_impostor_material.shader = load("res://world/chunk_dressing_impostor.gdshader")
	_impostor_material.set_shader_parameter(&"albedo_tex", ImageTexture.create_from_image(img))
	_impostor_material.set_shader_parameter(&"normal_tex", ImageTexture.create_from_image(nimg))
	_impostor_material.set_shader_parameter(&"species_size", PackedVector2Array(_sizes))
	# One unit card; the shader turns it to the camera and sizes it per species. UV2 = corner (x -0.5 .. 0.5, y 0 .. 1).
	var b := Builder.new()
	var pad := float(TILE_PAD) / TILE
	for corner: Vector2 in [Vector2(-0.5, 0.0), Vector2(0.5, 0.0), Vector2(0.5, 1.0), Vector2(-0.5, 1.0)]:
		var uv := Vector2(pad + (corner.x + 0.5) * (1.0 - 2.0 * pad), pad + (1.0 - corner.y) * (1.0 - 2.0 * pad))
		b.add(Vector3(corner.x, corner.y, 0.0), Vector3.BACK, Color.WHITE, uv, corner)
	b.quad(0, 1, 2, 3)
	_impostor = b.commit(_impostor_material)
	var reach := 0.0
	var top := 0.0
	for s in _sizes:
		reach = maxf(reach, s.x * 0.5)
		top = maxf(top, s.y)
	_impostor.custom_aabb = AABB(Vector3(-reach, 0.0, -reach), Vector3(reach * 2.0, top, reach * 2.0))


## Software rasteriser: the triangles of `b` seen from the horizontal direction view * 90 degrees (0 = from +Z,
## 1 = from +X, ...) into one atlas tile. Normals are stored in the frame of that view (x right, y up, z to the viewer).
static func _raster(b: Builder, size: Vector2, view: int, ox: int, oy: int, stride: int, albedo: PackedByteArray,
		normal: PackedByteArray) -> void:
	var inner := float(TILE - 2 * TILE_PAD)
	var ang := view * PI * 0.5
	var zo := Vector3(sin(ang), 0.0, cos(ang))
	var xo := Vector3(cos(ang), 0.0, -sin(ang))
	var depth := PackedFloat32Array()
	depth.resize(TILE * TILE)
	depth.fill(-1.0e9)
	var n := b.verts.size()
	var sx := PackedFloat32Array()
	var sy := PackedFloat32Array()
	var sz := PackedFloat32Array()
	sx.resize(n); sy.resize(n); sz.resize(n)
	for i in n:
		var v := b.verts[i]
		sx[i] = TILE_PAD + (v.dot(xo) / size.x + 0.5) * inner
		sy[i] = TILE_PAD + (1.0 - v.y / size.y) * inner
		sz[i] = v.dot(zo)
	var idx := b.indices
	for t in range(0, idx.size(), 3):
		var i0 := idx[t]
		var i1 := idx[t + 1]
		var i2 := idx[t + 2]
		var x0 := sx[i0]; var y0 := sy[i0]
		var x1 := sx[i1]; var y1 := sy[i1]
		var x2 := sx[i2]; var y2 := sy[i2]
		var area := (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0)
		if absf(area) < 1.0e-6:
			continue
		var inv := 1.0 / area
		var px0 := maxi(int(floor(minf(x0, minf(x1, x2)))), 0)
		var px1 := mini(int(ceil(maxf(x0, maxf(x1, x2)))), TILE - 1)
		var py0 := maxi(int(floor(minf(y0, minf(y1, y2)))), 0)
		var py1 := mini(int(ceil(maxf(y0, maxf(y1, y2)))), TILE - 1)
		var c0 := b.colors[i0]; var c1 := b.colors[i1]; var c2 := b.colors[i2]
		var n0 := b.normals[i0]; var n1 := b.normals[i1]; var n2 := b.normals[i2]
		for py in range(py0, py1 + 1):
			var fy := py + 0.5
			for px in range(px0, px1 + 1):
				var fx := px + 0.5
				var w0 := ((x1 - fx) * (y2 - fy) - (x2 - fx) * (y1 - fy)) * inv
				var w1 := ((x2 - fx) * (y0 - fy) - (x0 - fx) * (y2 - fy)) * inv
				var w2 := 1.0 - w0 - w1
				if w0 < -0.02 or w1 < -0.02 or w2 < -0.02:
					continue
				var z := sz[i0] * w0 + sz[i1] * w1 + sz[i2] * w2
				var d := py * TILE + px
				if z <= depth[d]:
					continue
				depth[d] = z
				var o := ((oy + py) * stride + ox + px) * 4
				albedo[o] = clampi(int((c0.r * w0 + c1.r * w1 + c2.r * w2) * 255.0), 0, 255)
				albedo[o + 1] = clampi(int((c0.g * w0 + c1.g * w1 + c2.g * w2) * 255.0), 0, 255)
				albedo[o + 2] = clampi(int((c0.b * w0 + c1.b * w1 + c2.b * w2) * 255.0), 0, 255)
				albedo[o + 3] = 255
				var nn := (n0 * w0 + n1 * w1 + n2 * w2).normalized()
				var q := ((oy + py) * stride + ox + px) * 3
				# Only the half facing the viewer is visible: fold the rest forward.
				normal[q] = int((nn.dot(xo) * 0.5 + 0.5) * 255.0)
				normal[q + 1] = int((nn.y * 0.5 + 0.5) * 255.0)
				normal[q + 2] = int((absf(nn.dot(zo)) * 0.5 + 0.5) * 255.0)

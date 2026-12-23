class_name WorldTerrainBuiltin
extends WorldTerrain
## Chunked height-map terrain that needs no add-on.
##
## Geometry is four shared flat grid meshes; the vertex shader lifts them with
## the chunk's own 513 x 513 float height texture (terrain_builtin.gdshader),
## so streaming a chunk in costs two texture uploads and no mesh building.
##
##   detail   16 patches of 250 m per chunk, each with three LODs switched by
##            the engine's visibility ranges:
##              LOD0 128 x 128 quads (1.95 m, the collision grid)  0 .. lod0_end
##              LOD1  32 x  32 quads (7.8 m)                lod0_end .. lod1_end
##              LOD2   8 x   8 quads (31 m)                 lod1_end .. inf
##   far      one 32 x 32 quad mesh for the whole chunk (31 m), skyline ring
##
## Every mesh has a skirt (a strip hanging down from its border) instead of
## stitching, and coarse LODs are lowered a little so they cannot poke through
## the road meshes, which follow the full-resolution grid.

const SHADER := preload("res://world/terrain_builtin.gdshader")
const TEXTURE_DIR := "res://assets/textures/oran_park"
const PATCHES := 4
const PATCH_SIZE := WorldData.CHUNK / PATCHES

## Patch LOD switch distances (metres from the patch centre).
@export var lod0_end := 190.0
@export var lod1_end := 620.0
@export var lod_margin := 20.0

var _mesh_lod := [null, null, null]
var _mesh_far: ArrayMesh
var _textures := {}
var _averages := {}
var _macro: Texture2D
var _white: Texture2D


func backend_name() -> String:
	return "builtin"


func setup(p_data: WorldData) -> bool:
	data = p_data
	var t0 := Time.get_ticks_usec()
	_mesh_lod[0] = _grid_mesh(128, 3.0, 0.0)
	_mesh_lod[1] = _grid_mesh(32, 6.0, 0.12)
	_mesh_lod[2] = _grid_mesh(8, 14.0, 0.5)
	_mesh_far = _grid_mesh(32, 24.0, 0.8)
	for key: String in ["grass", "dirt", "gravel"]:
		var set_name: String = {"grass": "op_grass_paddock", "dirt": "op_clay_red", "gravel": "op_gravel_trail"}[key]
		var path := TEXTURE_DIR.path_join("%s/%s_albedo.png" % [set_name, set_name])
		var tex: Texture2D = load(path) as Texture2D if ResourceLoader.exists(path) else null
		var fallback: Color = {"grass": Color(0.30, 0.36, 0.17), "dirt": Color(0.45, 0.33, 0.24), "gravel": Color(0.50, 0.48, 0.44)}[key]
		if tex == null:
			tex = _solid(fallback)
			_averages[key] = fallback
		else:
			_averages[key] = _average(tex, fallback)
			tex = WorldMaterials.limited(tex)          # quality ladder: 1k textures on MINI_PC_LOW
		_textures[key] = tex
	_macro = _macro_texture()
	stats["setup_ms"] = (Time.get_ticks_usec() - t0) / 1000.0
	return true


func insert_cost_ms() -> float:
	return 0.6


func prepare(cx: int, cz: int, heights: PackedFloat32Array, surf: PackedByteArray, height_range: Vector2,
		detail: bool, existing: Dictionary) -> Dictionary:
	var prep := existing.duplicate()
	if not prep.has("material"):
		var n := WorldData.NODES
		var himg := Image.create_from_data(n, n, false, Image.FORMAT_RF, heights.to_byte_array())
		var htex := ImageTexture.create_from_image(himg)
		var stex: Texture2D
		if surf.size() == WorldData.TILE_PX * WorldData.TILE_PX:
			stex = ImageTexture.create_from_image(Image.create_from_data(WorldData.TILE_PX, WorldData.TILE_PX, false, Image.FORMAT_R8, surf))
		else:
			var one := PackedByteArray([WorldData.SURFACE_GRASS])
			stex = ImageTexture.create_from_image(Image.create_from_data(1, 1, false, Image.FORMAT_R8, one))
		var o := WorldData.chunk_origin(cx, cz)
		var mat := ShaderMaterial.new()
		mat.shader = SHADER
		mat.set_shader_parameter(&"height_tex", htex)
		mat.set_shader_parameter(&"surface_tex", stex)
		mat.set_shader_parameter(&"chunk_origin", Vector2(o.x, o.z))
		mat.set_shader_parameter(&"grass_tex", _textures["grass"])
		mat.set_shader_parameter(&"dirt_tex", _textures["dirt"])
		mat.set_shader_parameter(&"gravel_tex", _textures["gravel"])
		mat.set_shader_parameter(&"macro_tex", _macro)
		mat.set_shader_parameter(&"grass_far", _averages["grass"])
		mat.set_shader_parameter(&"dirt_far", _averages["dirt"])
		mat.set_shader_parameter(&"gravel_far", _averages["gravel"])
		prep = {"material": mat, "range": height_range, "height_tex": htex, "surface_tex": stex}
		prep["far_node"] = _far_node(prep)
	if detail:
		prep["detail_node"] = _detail_node(prep)
	return prep


func _far_node(prep: Dictionary) -> MeshInstance3D:
	var r: Vector2 = prep["range"]
	var mi := MeshInstance3D.new()
	mi.name = "terrain_far"
	mi.mesh = _mesh_far
	mi.material_override = prep["material"]
	mi.scale = Vector3(WorldData.CHUNK, 1.0, WorldData.CHUNK)
	mi.custom_aabb = AABB(Vector3(0.0, r.x - 30.0, 0.0), Vector3(1.0, r.y - r.x + 34.0, 1.0))
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	return mi


func insert_far(chunk: WorldChunk, prep: Dictionary) -> void:
	chunk.terrain_prep = {"material": prep["material"], "range": prep["range"]}
	if prep.has("far_node"):
		chunk.far_root.add_child(prep["far_node"])


func insert_detail(chunk: WorldChunk, prep: Dictionary) -> void:
	if prep.has("detail_node"):
		chunk.detail_root.add_child(prep["detail_node"])


func _detail_node(p: Dictionary) -> Node3D:
	var r: Vector2 = p["range"]
	var root := Node3D.new()
	root.name = "terrain"
	for pj in PATCHES:
		for pi in PATCHES:
			for lod in 3:
				var mi := MeshInstance3D.new()
				mi.mesh = _mesh_lod[lod]
				mi.material_override = p["material"]
				mi.position = Vector3(pi * PATCH_SIZE, 0.0, pj * PATCH_SIZE)
				mi.scale = Vector3(PATCH_SIZE, 1.0, PATCH_SIZE)
				mi.custom_aabb = AABB(Vector3(0.0, r.x - 16.0, 0.0), Vector3(1.0, r.y - r.x + 20.0, 1.0))
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				if lod == 0:
					mi.visibility_range_end = lod0_end
					mi.visibility_range_end_margin = lod_margin
				elif lod == 1:
					mi.visibility_range_begin = lod0_end
					mi.visibility_range_begin_margin = lod_margin
					mi.visibility_range_end = lod1_end
					mi.visibility_range_end_margin = lod_margin
				else:
					mi.visibility_range_begin = lod1_end
					mi.visibility_range_begin_margin = lod_margin
				root.add_child(mi)
	return root


func remove_detail(chunk: WorldChunk) -> void:
	var node := chunk.detail_root.get_node_or_null(^"terrain")
	if node != null:
		node.queue_free()


func set_detail_scale(scale: float) -> void:
	lod0_end = 190.0 * scale
	lod1_end = 620.0 * scale


# ------------------------------------------------------------------ meshes ---

## Flat (n x n)-quad grid over [0, 1]^2 with a double-sided skirt.
## COLOR.r = skirt depth / 32 m, COLOR.g = downward bias / 4 m.
static func _grid_mesh(n: int, skirt_m: float, bias_m: float) -> ArrayMesh:
	var m := n + 1
	var verts := PackedVector3Array()
	var cols := PackedColorArray()
	var idx := PackedInt32Array()
	var top := Color(0.0, bias_m / 4.0, 0.0)
	var low := Color(skirt_m / 32.0, bias_m / 4.0, 0.0)
	for j in m:
		for i in m:
			verts.append(Vector3(float(i) / n, 0.0, float(j) / n))
			cols.append(top)
	for j in n:
		for i in n:
			var a := j * m + i
			idx.append_array(PackedInt32Array([a, a + 1, a + m, a + 1, a + m + 1, a + m]))
	# Border loop: north, east, south, west.
	var border := PackedInt32Array()
	for i in n:
		border.append(i)
	for j in n:
		border.append(j * m + n)
	for i in n:
		border.append(n * m + n - i)
	for j in n:
		border.append((n - j) * m)
	var base := verts.size()
	for k in border.size():
		verts.append(verts[border[k]])
		cols.append(low)
	for k in border.size():
		var a := border[k]
		var b := border[(k + 1) % border.size()]
		var a2 := base + k
		var b2 := base + (k + 1) % border.size()
		idx.append_array(PackedInt32Array([a, a2, b, b, a2, b2, a, b, a2, b, b2, a2]))
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_COLOR] = cols
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


static func _solid(c: Color) -> Texture2D:
	var img := Image.create(4, 4, false, Image.FORMAT_RGB8)
	img.fill(c)
	return ImageTexture.create_from_image(img)


static func _average(tex: Texture2D, fallback: Color) -> Color:
	var img := tex.get_image()
	if img == null or img.is_empty():
		return fallback
	if img.is_compressed() and img.decompress() != OK:
		return fallback
	img.clear_mipmaps()
	img.resize(8, 8, Image.INTERPOLATE_BILINEAR)
	var sum := Color(0, 0, 0)
	for y in 8:
		for x in 8:
			sum += img.get_pixel(x, y)
	return Color(sum.r / 64.0, sum.g / 64.0, sum.b / 64.0)


## 128 x 128 tiling value noise (R8) for the large-scale tint.
static func _macro_texture() -> Texture2D:
	var size := 128
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261223
	var coarse := PackedFloat32Array()
	var cells := 16
	coarse.resize(cells * cells)
	for i in cells * cells:
		coarse[i] = rng.randf()
	var bytes := PackedByteArray()
	bytes.resize(size * size)
	for y in size:
		var fy := float(y) / size * cells
		var y0 := int(fy) % cells
		var y1 := (y0 + 1) % cells
		var ty := smoothstep(0.0, 1.0, fy - int(fy))
		for x in size:
			var fx := float(x) / size * cells
			var x0 := int(fx) % cells
			var x1 := (x0 + 1) % cells
			var tx := smoothstep(0.0, 1.0, fx - int(fx))
			var v := lerpf(lerpf(coarse[y0 * cells + x0], coarse[y0 * cells + x1], tx),
					lerpf(coarse[y1 * cells + x0], coarse[y1 * cells + x1], tx), ty)
			bytes[y * size + x] = int(clampf(v, 0.0, 1.0) * 255.0)
	var img := Image.create_from_data(size, size, false, Image.FORMAT_R8, bytes)
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)

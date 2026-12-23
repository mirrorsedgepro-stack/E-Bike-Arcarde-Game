class_name OranParkChunkLoader
extends Node3D
## Reference loader for ONE Oran Park chunk (docs/ORAN_PARK.md). Verification
## and hand-off example only: the streaming runtime will replace it.
##
##   var c := OranParkChunkLoader.new()
##   add_child(c)
##   var stats := c.load_chunk(8, 8)
##
## What it shows:
##  * chunk root at (cx * 1000 - 8000, 0, cz * 1000 - 8000); every mesh in the
##    chunk files is relative to that corner, heights are absolute metres
##  * terrain from heightmaps/chunk_XX_YY.r16 as a HeightMapShape3D (513 x 513,
##    border row / column taken from the neighbours) + a plain preview mesh,
##    coloured from surface/s_XX_YY.png (Terrain3D replaces this in the game:
##    scripts/assets/examples/import_terrain3d.gd reads the same tiles.json)
##  * buildings: chunks/visual/chunk_XX_YY.glb, nodes lod0_cIJ / lod1_cIJ / lod2,
##    materials swapped BY NAME for the shared ones in textures/oran_park/materials
##  * building collision: chunks/collision/chunk_XX_YY_col.glb -> one trimesh
##  * roads: chunks/roads/chunk_XX_YY_roads.glb, one collider per ebike::Surface
##    (taken from the shared material's "surface" metadata), meta "surface" set

const GRID := 16
const CHUNK := 1000.0
const HALF := 8000.0
const SURFACE_COLORS := [
	Color(0.20, 0.20, 0.21), Color(0.15, 0.15, 0.17), Color(0.85, 0.85, 0.82), Color(0.62, 0.62, 0.60),
	Color(0.52, 0.34, 0.24), Color(0.55, 0.52, 0.47), Color(0.35, 0.27, 0.20), Color(0.80, 0.74, 0.58),
	Color(0.42, 0.47, 0.26), Color(0.50, 0.38, 0.26)]

@export var map_dir := "res://assets/map_data"
@export var material_dir := "res://assets/textures/oran_park/materials"
@export var lod0_end := 300.0
@export var lod1_end := 1500.0
@export var lod_margin := 30.0
@export var build_collision := true
@export var terrain_preview_step := 2      ## preview mesh uses every n-th height sample

var chunk := Vector2i.ZERO
var stats := {}
var heights := PackedFloat32Array()        ## 513 x 513, row 0 = north
var tiles_meta: Dictionary = {}

static var _materials := {}


static func stem(cx: int, cz: int) -> String:
	return "chunk_%02d_%02d" % [cx, cz]


static func chunk_origin(cx: int, cz: int) -> Vector3:
	return Vector3(cx * CHUNK - HALF, 0.0, cz * CHUNK - HALF)


func shared_material(slot: String) -> Material:
	if not _materials.has(slot):
		var path := material_dir.path_join(slot + ".tres")
		_materials[slot] = load(path) if ResourceLoader.exists(path) else null
	return _materials[slot]


func load_chunk(cx: int, cz: int, parts := ["terrain", "buildings", "collision", "roads"]) -> Dictionary:
	chunk = Vector2i(cx, cz)
	name = stem(cx, cz)
	position = chunk_origin(cx, cz)
	stats = {"chunk": [cx, cz], "tris": {}, "surfaces": 0, "missing_materials": []}
	if "terrain" in parts:
		_load_terrain()
	if "buildings" in parts:
		_load_buildings()
	if "collision" in parts and build_collision:
		_load_building_collision()
	if "roads" in parts:
		_load_roads()
	return stats


# ---------------------------------------------------------------- terrain --
func _read_r16(cx: int, cz: int, meta: Dictionary) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	if cx < 0 or cz < 0 or cx >= GRID or cz >= GRID:
		return out
	var path := map_dir.path_join("heightmaps/%s.r16" % stem(cx, cz))
	var bytes := FileAccess.get_file_as_bytes(path)
	var px: int = int(meta["tile_px"])
	if bytes.size() != px * px * 2:
		return out
	var lo := float(meta["height_min_m"])
	var k := (float(meta["height_max_m"]) - lo) / 65535.0
	out.resize(px * px)
	for i in px * px:
		out[i] = lo + float(bytes.decode_u16(i * 2)) * k
	return out


func height_local(x: float, z: float) -> float:
	## Bilinear terrain height at chunk-local x / z (0..1000).
	if heights.is_empty():
		return 0.0
	var n := 513
	var s := CHUNK / 512.0
	var fx := clampf(x / s, 0.0, 511.999)
	var fz := clampf(z / s, 0.0, 511.999)
	var ix := int(fx)
	var iz := int(fz)
	var tx := fx - ix
	var tz := fz - iz
	return lerpf(lerpf(heights[iz * n + ix], heights[iz * n + ix + 1], tx),
			lerpf(heights[(iz + 1) * n + ix], heights[(iz + 1) * n + ix + 1], tx), tz)


func _load_terrain() -> void:
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(map_dir.path_join("heightmaps/tiles.json")))
	if typeof(parsed) != TYPE_DICTIONARY:
		push_error("OranParkChunkLoader: cannot read heightmaps/tiles.json")
		return
	tiles_meta = parsed
	var px: int = int(tiles_meta["tile_px"])
	var own := _read_r16(chunk.x, chunk.y, tiles_meta)
	if own.is_empty():
		push_error("OranParkChunkLoader: missing height tile for %s" % name)
		return
	# 513 x 513 with the far row / column from the neighbours (regions do not store shared borders).
	var east := _read_r16(chunk.x + 1, chunk.y, tiles_meta)
	var south := _read_r16(chunk.x, chunk.y + 1, tiles_meta)
	var se := _read_r16(chunk.x + 1, chunk.y + 1, tiles_meta)
	var n := px + 1
	heights.resize(n * n)
	for j in n:
		for i in n:
			var v: float
			if i < px and j < px:
				v = own[j * px + i]
			elif i == px and j < px:
				v = east[j * px] if not east.is_empty() else own[j * px + px - 1]
			elif j == px and i < px:
				v = south[i] if not south.is_empty() else own[(px - 1) * px + i]
			else:
				v = se[0] if not se.is_empty() else own[px * px - 1]
			heights[j * n + i] = v
	var spacing := CHUNK / float(px)
	if build_collision:
		var shape := HeightMapShape3D.new()
		shape.map_width = n
		shape.map_depth = n
		shape.map_data = heights
		var body := StaticBody3D.new()
		body.name = "terrain_body"
		body.set_meta("surface_source", "control_map")   # per-hit surface comes from surface/s_XX_YY.png
		var cs := CollisionShape3D.new()
		cs.shape = shape
		cs.scale = Vector3(spacing, 1.0, spacing)
		cs.position = Vector3(CHUNK * 0.5, 0.0, CHUNK * 0.5)
		body.add_child(cs)
		add_child(body)
	# Preview mesh, vertex-coloured by surface id.
	var surf_img: Image = null
	var spath := map_dir.path_join("surface/s_%02d_%02d.png" % [chunk.x, chunk.y])
	if FileAccess.file_exists(spath):
		surf_img = Image.load_from_file(ProjectSettings.globalize_path(spath))
		if surf_img != null:
			surf_img.convert(Image.FORMAT_L8)
	var step := maxi(1, terrain_preview_step)
	var m := px / step + 1
	var verts := PackedVector3Array()
	var cols := PackedColorArray()
	var norms := PackedVector3Array()
	verts.resize(m * m)
	cols.resize(m * m)
	norms.resize(m * m)
	for j in m:
		for i in m:
			var gi := mini(i * step, px)
			var gj := mini(j * step, px)
			var h := heights[gj * n + gi]
			verts[j * m + i] = Vector3(gi * spacing, h, gj * spacing)
			var hx := heights[gj * n + mini(gi + 1, px)] - heights[gj * n + maxi(gi - 1, 0)]
			var hz := heights[mini(gj + 1, px) * n + gi] - heights[maxi(gj - 1, 0) * n + gi]
			norms[j * m + i] = Vector3(-hx, 2.0 * spacing, -hz).normalized()
			var c := SURFACE_COLORS[8]
			if surf_img != null:
				var sid := int(round(surf_img.get_pixel(mini(gi, px - 1), mini(gj, px - 1)).r * 255.0))
				c = SURFACE_COLORS[sid] if sid < SURFACE_COLORS.size() else Color(0.16, 0.30, 0.42)
			cols[j * m + i] = c
	var idx := PackedInt32Array()
	idx.resize((m - 1) * (m - 1) * 6)
	var k := 0
	for j in m - 1:
		for i in m - 1:
			var a := j * m + i
			idx[k] = a; idx[k + 1] = a + 1; idx[k + 2] = a + m
			idx[k + 3] = a + 1; idx[k + 4] = a + m + 1; idx[k + 5] = a + m
			k += 6
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = norms
	arrays[Mesh.ARRAY_COLOR] = cols
	arrays[Mesh.ARRAY_INDEX] = idx
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.vertex_color_is_srgb = true
	mat.roughness = 1.0
	mesh.surface_set_material(0, mat)
	var mi := MeshInstance3D.new()
	mi.name = "terrain_preview"
	mi.mesh = mesh
	add_child(mi)
	stats["tris"]["terrain_preview"] = idx.size() / 3
	stats["terrain_min"] = tiles_meta.get("height_min_m")


# -------------------------------------------------------------- buildings --
func _instance_glb(rel: String) -> Node3D:
	var path := map_dir.path_join(rel)
	if not ResourceLoader.exists(path):
		return null
	var scene: PackedScene = load(path)
	if scene == null:
		push_error("OranParkChunkLoader: cannot load %s" % path)
		return null
	return scene.instantiate() as Node3D


func _swap_materials(root: Node) -> Dictionary:
	var tris := {}
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		var count := 0
		for s in mi.mesh.get_surface_count():
			var src := mi.mesh.surface_get_material(s)
			var slot: String = src.resource_name if src != null else ""
			var shared := shared_material(slot)
			if shared != null:
				mi.set_surface_override_material(s, shared)
			elif slot != "" and not (slot in stats["missing_materials"]):
				stats["missing_materials"].append(slot)
			var arr := mi.mesh.surface_get_arrays(s)
			count += (arr[Mesh.ARRAY_INDEX] as PackedInt32Array).size() / 3
			stats["surfaces"] += 1
		tris[String(mi.name)] = count
	return tris


func _load_buildings() -> void:
	var root := _instance_glb("chunks/visual/%s.glb" % name)
	if root == null:
		return
	root.name = "buildings"
	add_child(root)
	var tris := _swap_materials(root)
	var t0 := 0
	var t1 := 0
	var t2 := 0
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		var nm := String(mi.name)
		if nm.begins_with("lod0"):
			mi.visibility_range_end = lod0_end
			mi.visibility_range_end_margin = lod_margin
			t0 += tris[nm]
		elif nm.begins_with("lod1"):
			mi.visibility_range_begin = lod0_end
			mi.visibility_range_begin_margin = lod_margin
			mi.visibility_range_end = lod1_end
			mi.visibility_range_end_margin = lod_margin
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			t1 += tris[nm]
		elif nm.begins_with("lod2"):
			mi.visibility_range_begin = lod1_end
			mi.visibility_range_begin_margin = lod_margin
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			t2 += tris[nm]
	stats["tris"]["buildings_lod0"] = t0
	stats["tris"]["buildings_lod1"] = t1
	stats["tris"]["buildings_lod2"] = t2


func _load_building_collision() -> void:
	var root := _instance_glb("chunks/collision/%s_col.glb" % name)
	if root == null:
		return
	var n := 0
	var body := StaticBody3D.new()
	body.name = "buildings_body"
	body.set_meta("kind", "building")
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		var shape := mi.mesh.create_trimesh_shape()
		var cs := CollisionShape3D.new()
		cs.shape = shape
		body.add_child(cs)
		n += (shape as ConcavePolygonShape3D).get_faces().size() / 3
	root.free()
	add_child(body)
	stats["tris"]["buildings_collision"] = n


# ------------------------------------------------------------------ roads --
func _load_roads() -> void:
	var root := _instance_glb("chunks/roads/%s_roads.glb" % name)
	if root == null:
		return
	root.name = "roads"
	add_child(root)
	var tris := _swap_materials(root)
	var total := 0
	for k in tris:
		total += tris[k]
	stats["tris"]["roads"] = total
	if not build_collision:
		return
	# One static body per ebike::Surface: the bike's ground rays read ONE "surface" meta per collider.
	var faces_by_surface := {}
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		for s in mi.mesh.get_surface_count():
			var src := mi.mesh.surface_get_material(s)
			var shared := shared_material(src.resource_name if src != null else "")
			if shared == null or not shared.has_meta("surface"):
				continue          # markings: no collision
			var sid: int = shared.get_meta("surface")
			var arr := mi.mesh.surface_get_arrays(s)
			var v: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
			var idx: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
			if not faces_by_surface.has(sid):
				faces_by_surface[sid] = PackedVector3Array()
			var f: PackedVector3Array = faces_by_surface[sid]
			var base := f.size()
			f.resize(base + idx.size())
			for i in idx.size():
				f[base + i] = v[idx[i]]
			faces_by_surface[sid] = f
	var col_tris := 0
	for sid: int in faces_by_surface:
		var shape := ConcavePolygonShape3D.new()
		shape.set_faces(faces_by_surface[sid])
		var body := StaticBody3D.new()
		body.name = "roads_surface_%d" % sid
		body.set_meta("surface", sid)
		var cs := CollisionShape3D.new()
		cs.shape = shape
		body.add_child(cs)
		add_child(body)
		col_tris += faces_by_surface[sid].size() / 3
	stats["tris"]["roads_collision"] = col_tris

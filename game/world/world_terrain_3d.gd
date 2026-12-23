class_name WorldTerrain3D
extends WorldTerrain
## Terrain3D backend (add-on in res://addons/terrain_3d, v1.1.0 verified on
## Godot 4.8). Used only when the add-on is installed AND asked for
## (`--terrain=terrain3d` or ChunkStreamer.terrain_backend); the default is the
## built-in terrain, see docs/WORLD_STREAMING.md section 5 for the numbers.
##
## One Terrain3D node for the whole map, regions of 512 samples at 1.953125 m:
## chunk (cx, cz) = region (cx - 8, cz - 8). The streamer adds a region when a
## chunk enters the skyline ring (import_images of the same height array the
## colliders are built from, pads included) and removes it when the chunk is
## unloaded. The control map is painted from the surface raster with texture
## id = ebike::Surface id. Terrain3D's own collision is OFF: the streamer's
## per-surface height cells are the colliders for every backend.
##
## Every Terrain3D class is reached through ClassDB / call() so this file
## parses without the add-on.

const TEXTURE_DIR := "res://assets/textures/oran_park"
## ebike::Surface id -> [texture set, tint].
const SURFACE_TEXTURES := [
	["op_asphalt_fresh", Color(1, 1, 1)], ["op_asphalt_fresh", Color(0.8, 0.8, 0.85)], ["op_kerb_concrete", Color(0.9, 0.9, 0.95)],
	["op_kerb_concrete", Color(1, 1, 1)], ["op_clay_red", Color(1, 1, 1)], ["op_gravel_trail", Color(1, 1, 1)],
	["op_clay_red", Color(0.55, 0.5, 0.45)], ["op_gravel_trail", Color(1.3, 1.2, 1.0)], ["op_grass_paddock", Color(1, 1, 1)],
	["op_clay_red", Color(0.9, 0.75, 0.6)],
]

## iGPU settings: fewer clipmap levels and a smaller ring than the add-on's defaults (7 / 48).
@export var mesh_lods := 6
@export var mesh_size := 32

var node: Node3D
var tdata: Object
var _ctrl := PackedFloat32Array()        # surface id -> control map value (float bits)
var _util: Object
var _layers := {}

const LAYER_PX := 512


func backend_name() -> String:
	return "terrain3d"


func insert_cost_ms() -> float:
	return float(stats.get("import_ms_avg", 6.0))


func setup(p_data: WorldData) -> bool:
	data = p_data
	if not ClassDB.class_exists(&"Terrain3D"):
		return false
	var t0 := Time.get_ticks_usec()
	node = ClassDB.instantiate(&"Terrain3D")
	node.name = "Terrain3D"
	add_child(node)
	# Configured in the tree: Terrain3D 1.1.0 crashes (SIGSEGV) when some of
	# these are set on a node that was never initialised.
	node.call(&"change_region_size", WorldData.TILE_PX)
	node.set(&"vertex_spacing", WorldData.SPACING)
	node.set(&"collision_mode", 0)                 # Terrain3DCollision.DISABLED
	node.set(&"mesh_lods", mesh_lods)
	node.set(&"mesh_size", mesh_size)
	node.set(&"cast_shadows", GeometryInstance3D.SHADOW_CASTING_SETTING_OFF)
	node.set(&"free_editor_textures", false)
	var assets: Object = node.get(&"assets")
	if assets == null:
		assets = ClassDB.instantiate(&"Terrain3DAssets")
		node.set(&"assets", assets)
	tdata = node.get(&"data")
	if tdata == null:
		node.queue_free()
		node = null
		return false
	var loaded := 0
	for id in SURFACE_TEXTURES.size():
		var row: Array = SURFACE_TEXTURES[id]
		var asset: Object = ClassDB.instantiate(&"Terrain3DTextureAsset")
		asset.set(&"name", "surface_%d" % id)
		asset.set(&"id", id)
		asset.set(&"albedo_color", row[1])
		asset.set(&"uv_scale", 0.2)
		asset.set(&"roughness", 0.2)
		var albedo := _layer_texture(TEXTURE_DIR.path_join("%s/%s_albedo.png" % [row[0], row[0]]))
		if albedo != null:
			asset.set(&"albedo_texture", albedo)
			loaded += 1
		var normal := _layer_texture(TEXTURE_DIR.path_join("%s/%s_normal.png" % [row[0], row[0]]))
		if normal != null:
			asset.set(&"normal_texture", normal)
		assets.call(&"set_texture_asset", id, asset)
	_util = ClassDB.instantiate(&"Terrain3DUtil")
	_ctrl.resize(256)
	for id in 256:
		var tex := id if id <= 9 else (WorldData.WATER_SURFACE if id == WorldData.WATER_RAW else WorldData.SURFACE_GRASS)
		_ctrl[id] = float(_util.call(&"as_float", _util.call(&"enc_base", tex)))
	stats["setup_ms"] = (Time.get_ticks_usec() - t0) / 1000.0
	stats["textures"] = loaded
	stats["imports"] = 0
	return true


## Terrain3D packs its layers into texture arrays: every layer must have the
## same size, format and mipmaps, whatever the import settings of the source
## were. Decompressed, RGBA8, LAYER_PX square, with mipmaps; cached per path.
func _layer_texture(path: String) -> Texture2D:
	if _layers.has(path):
		return _layers[path]
	var out: Texture2D = null
	if ResourceLoader.exists(path):
		var src := load(path) as Texture2D
		var img := src.get_image() if src != null else null
		if img != null:
			if img.is_compressed():
				img.decompress()
			img.convert(Image.FORMAT_RGBA8)
			img.resize(LAYER_PX, LAYER_PX, Image.INTERPOLATE_LANCZOS)
			img.generate_mipmaps()
			out = ImageTexture.create_from_image(img)
	_layers[path] = out
	return out


func set_view_target(target: Node3D) -> void:
	if node != null and target is Camera3D:
		node.call(&"set_camera", target)
	elif node != null and target != null:
		node.call(&"set_clipmap_target", target)


func prepare(_cx: int, _cz: int, heights: PackedFloat32Array, surf: PackedByteArray, _height_range: Vector2,
		_detail: bool, existing: Dictionary) -> Dictionary:
	if existing.get("t3d_region", false):
		return existing                           # the region is already in
	var px := WorldData.TILE_PX
	var own := PackedFloat32Array()
	for j in px:
		own.append_array(heights.slice(j * WorldData.NODES, j * WorldData.NODES + px))
	var himg := Image.create_from_data(px, px, false, Image.FORMAT_RF, own.to_byte_array())
	var ctrl := PackedFloat32Array()
	ctrl.resize(px * px)
	if surf.size() == px * px:
		for i in px * px:
			ctrl[i] = _ctrl[surf[i]]
	else:
		ctrl.fill(_ctrl[WorldData.SURFACE_GRASS])
	var cimg := Image.create_from_data(px, px, false, Image.FORMAT_RF, ctrl.to_byte_array())
	return {"height": himg, "control": cimg}


func insert_far(chunk: WorldChunk, prep: Dictionary) -> void:
	if prep.get("t3d_region", false) or tdata == null or not prep.has("height"):
		return
	var t0 := Time.get_ticks_usec()
	var o := WorldData.chunk_origin(chunk.coord.x, chunk.coord.y)
	tdata.call(&"import_images", [prep["height"], prep["control"], null], o, 0.0, 1.0)
	chunk.terrain_prep = {"t3d_region": true}
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	stats["imports"] += 1
	stats["import_ms_total"] = float(stats.get("import_ms_total", 0.0)) + ms
	stats["import_ms_max"] = maxf(float(stats.get("import_ms_max", 0.0)), ms)
	stats["import_ms_avg"] = float(stats["import_ms_total"]) / float(stats["imports"])


func remove_chunk(chunk: WorldChunk) -> void:
	if tdata == null or not chunk.terrain_prep.get("t3d_region", false):
		return
	var t0 := Time.get_ticks_usec()
	var loc := Vector2i(chunk.coord.x - 8, chunk.coord.y - 8)
	chunk.terrain_prep = {}
	if not bool(tdata.call(&"has_region", loc)):
		return
	tdata.call(&"remove_regionl", loc, true)
	stats["remove_ms_max"] = maxf(float(stats.get("remove_ms_max", 0.0)), (Time.get_ticks_usec() - t0) / 1000.0)


## Height the add-on reports at a global x / z (NAN outside its regions).
func height_at(x: float, z: float) -> float:
	return float(tdata.call(&"get_height", Vector3(x, 0.0, z))) if tdata != null else NAN


func region_count() -> int:
	return int(tdata.call(&"get_region_count")) if tdata != null else 0

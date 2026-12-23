extends SceneTree
## Imports the height tiles written by build_map_data.py --r16 into Terrain3D
## regions, and paints the control map from the per-chunk surface rasters.
##
## Needs the Terrain3D addon (verified with v1.1.0 on Godot 4.8) in
## res://addons/terrain_3d. Run from the Godot project directory:
##
##   godot --headless --path game -s res://tools/import_terrain3d.gd -- \
##       --map-data=/abs/path/to/assets/map_data --out=res://world/terrain_data
##
## One 1 km chunk becomes exactly one Terrain3D region: region_size 512 with
## vertex_spacing 1000 / 512 = 1.953125 m. Terrain3D addresses regions from
## (-16, -16) to (15, 15), so the 16 x 16 world sits at region (-8, -8)..(7, 7)
## and chunk (cx, cz) is region (cx - 8, cz - 8).
##
## Classes are reached through ClassDB / call() so that this file still parses
## when the addon is not installed.

const WATER_TEXTURE_ID := 7  # ebike::Surface::Sand: the harbour floor

func _arg(name: String, fallback: String) -> String:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--%s=" % name):
			return a.substr(name.length() + 3)
	return fallback

func _initialize() -> void:
	_start.call_deferred()

func _start() -> void:
	quit(await _run())

func _run() -> int:
	if not ClassDB.class_exists("Terrain3D"):
		push_error("Terrain3D addon not found in res://addons/terrain_3d")
		return 2
	var map_dir := _arg("map-data", "res://assets/map_data")
	var out_dir := _arg("out", "res://terrain_data")
	var tiles_path := map_dir.path_join("heightmaps/tiles.json")
	var meta: Variant = JSON.parse_string(FileAccess.get_file_as_string(tiles_path))
	if typeof(meta) != TYPE_DICTIONARY:
		push_error("cannot read %s" % tiles_path)
		return 2
	var px: int = int(meta["tile_px"])
	var spacing: float = float(meta["metres_per_pixel"])
	var h_range := Vector2(float(meta["height_min_m"]), float(meta["height_max_m"]))

	var terrain: Node3D = ClassDB.instantiate("Terrain3D")
	terrain.name = "Terrain3D"
	root.add_child(terrain)
	terrain.call("change_region_size", px)       # 512: one region per 1 km chunk
	terrain.set("vertex_spacing", spacing)       # 1.953125 m
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(out_dir))
	terrain.set("data_directory", out_dir)
	# Terrain3D builds its data object when the node becomes ready.
	await process_frame
	var data: Object = terrain.get("data")
	if data == null:
		push_error("Terrain3D did not initialise (no data object)")
		return 2
	var util: Object = ClassDB.instantiate("Terrain3DUtil")

	var imported := 0
	for tile: Dictionary in meta["tiles"]:
		if not tile.has("r16"):
			push_error("tile %s has no .r16 (re-run build_map_data.py with --r16)" % str(tile["chunk"]))
			return 2
		var r16_path := map_dir.path_join("heightmaps").path_join(tile["r16"])
		# r16 values are normalised; load_image() expands them to real metres.
		var height: Image = util.call("load_image", r16_path, ResourceLoader.CACHE_MODE_IGNORE, h_range, Vector2i(px, px))
		if height == null or height.is_empty():
			push_error("cannot load %s" % r16_path)
			return 2
		var control: Image = _control_from_surface(map_dir, tile, px, util)
		var origin := Vector3(float(tile["world_origin"][0]), 0.0, float(tile["world_origin"][1]))
		# Array index = Terrain3DRegion.MapType: 0 height, 1 control, 2 colour.
		data.call("import_images", [height, control, null], origin, 0.0, 1.0)
		imported += 1
		print("imported chunk %s at %s  (%.1f .. %.1f m)" % [str(tile["chunk"]), str(origin), tile["min_m"], tile["max_m"]])

	data.call("calc_height_range", true)
	data.call("save_directory", out_dir)
	print("regions: %d, height range: %s, saved to %s" % [imported, str(data.call("get_height_range")), out_dir])

	# Self-check: read back one height and one control value per tile.
	var bad := 0
	for tile: Dictionary in meta["tiles"]:
		var p := Vector3(float(tile["world_origin"][0]) + 500.0, 0.0, float(tile["world_origin"][1]) + 500.0)
		var h: float = data.call("get_height", p)
		var tex: int = data.call("get_control_base_id", p)
		var ok: bool = not is_nan(h) and h >= float(tile["min_m"]) - 0.05 and h <= float(tile["max_m"]) + 0.05
		print("  check chunk %s centre: height %.2f m, base texture id %d (%s)" % [str(tile["chunk"]), h, tex, "ok" if ok else "OUT OF RANGE"])
		if not ok:
			bad += 1
	terrain.queue_free()
	if not (util is RefCounted):
		util.free()
	return 1 if bad > 0 else 0

## Surface raster (ebike::Surface id per cell) -> Terrain3D control map.
## The base texture id is the surface id, so the texture list in Terrain3DAssets
## must be ordered like the enum: 0 DryAsphalt .. 9 Wood.
func _control_from_surface(map_dir: String, tile: Dictionary, px: int, util: Object) -> Image:
	var name := "s_%02d_%02d.png" % [int(tile["chunk"][0]), int(tile["chunk"][1])]
	var path := map_dir.path_join("surface").path_join(name)
	if not FileAccess.file_exists(path):
		return null
	var src := Image.load_from_file(path)
	if src == null:
		return null
	src.convert(Image.FORMAT_L8)
	src.resize(px, px, Image.INTERPOLATE_NEAREST)
	var bytes := src.get_data()
	# Encode each of the 11 possible ids once, then fill.
	var encoded := {}
	var out := PackedFloat32Array()
	out.resize(px * px)
	for i in px * px:
		var id: int = bytes[i]
		if id > 31:
			id = WATER_TEXTURE_ID
		if not encoded.has(id):
			encoded[id] = util.call("as_float", util.call("enc_base", id))
		out[i] = encoded[id]
	return Image.create_from_data(px, px, false, Image.FORMAT_RF, out.to_byte_array())

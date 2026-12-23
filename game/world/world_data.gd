class_name WorldData
extends RefCounted
## Read access to the Oran Park map data (docs/ORAN_PARK.md): coordinates,
## chunk file names, height tiles, surface rasters, terrain pads.
##
##   var data := WorldData.new()
##   if data.open():                           # res://assets/map_data by default
##       var h := data.load_heights(8, 8)      # 513 x 513 metres, row 0 = north
##
## Everything that reads files is safe to call from WorkerThreadPool tasks: the
## two small caches are guarded by a mutex and the returned arrays are copies
## by value (packed arrays are copy-on-write).
##
## Height tiles do not repeat their east / south border (the next chunk owns
## it), so load_heights() stitches the 513th row and column from the three
## neighbours. Venue pads (WorldPad) are applied on top, as a function of the
## global position and the natural height only, so two chunks always agree on
## their shared border.

const GRID := 16
const CHUNK := 1000.0
const HALF := 8000.0
const TILE_PX := 512
const NODES := 513
const SPACING := CHUNK / TILE_PX            ## 1.953125 m
const WATER_RAW := 255                      ## surface raster value of water
const WATER_SURFACE := 6                    ## what wheels get on a pond bed: Mud
const SURFACE_GRASS := 8
const DEFAULT_MAP_DIR := "res://assets/map_data"
const DEFAULT_MATERIAL_DIR := "res://assets/textures/oran_park/materials"

var map_dir := DEFAULT_MAP_DIR
var material_dir := DEFAULT_MATERIAL_DIR
## True after open() found heightmaps/tiles.json.
var available := false
var tiles_meta := {}
var low_res_fallback := true
var height_lo := -32.0
var height_hi := 480.0
## Terrain modifications applied by load_heights() (venue pads).
var pads: Array[WorldPad] = []
## Raw tiles kept for stitching borders (each 1 MiB).
var raw_cache_size := 24
var surface_cache_size := 64

var _tile_range := {}                       # chunk id -> Vector2(min_m, max_m)
var _mutex := Mutex.new()
var _raw := {}                              # chunk id -> PackedFloat32Array 512 x 512
var _raw_order: Array[int] = []
var _surf := {}                             # chunk id -> PackedByteArray 512 x 512
var _surf_order: Array[int] = []
var _missing := {}                          # chunk id -> true (no height tile on disk)


# ------------------------------------------------------------ coordinates ---

static func stem(cx: int, cz: int) -> String:
	return "chunk_%02d_%02d" % [cx, cz]


static func chunk_id(cx: int, cz: int) -> int:
	return cz * GRID + cx


static func in_grid(cx: int, cz: int) -> bool:
	return cx >= 0 and cz >= 0 and cx < GRID and cz < GRID


## North-west corner of a chunk in global metres (y = 0).
static func chunk_origin(cx: int, cz: int) -> Vector3:
	return Vector3(cx * CHUNK - HALF, 0.0, cz * CHUNK - HALF)


## Chunk containing a global x / z (not clamped: may be outside the grid).
static func chunk_of(x: float, z: float) -> Vector2i:
	return Vector2i(int(floor((x + HALF) / CHUNK)), int(floor((z + HALF) / CHUNK)))


# ------------------------------------------------------------------- open ---

func open(p_map_dir := "") -> bool:
	if not p_map_dir.is_empty():
		map_dir = p_map_dir
	available = false
	var path := map_dir.path_join("heightmaps/tiles.json")
	if not FileAccess.file_exists(path):
		return false
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(parsed) != TYPE_DICTIONARY:
		return false
	tiles_meta = parsed
	height_lo = float(tiles_meta.get("height_min_m", -32.0))
	height_hi = float(tiles_meta.get("height_max_m", 480.0))
	low_res_fallback = bool(tiles_meta.get("low_res_fallback", true))
	for tile: Dictionary in tiles_meta.get("tiles", []):
		var c: Array = tile["chunk"]
		_tile_range[chunk_id(int(c[0]), int(c[1]))] = Vector2(float(tile.get("min_m", 0.0)), float(tile.get("max_m", 0.0)))
	available = true
	return true


func path_of(rel: String) -> String:
	return map_dir.path_join(rel)


func has_tile(cx: int, cz: int) -> bool:
	return in_grid(cx, cz) and _tile_range.has(chunk_id(cx, cz))


## Vector2(min, max) height of the tile in metres (before pads).
func tile_range(cx: int, cz: int) -> Vector2:
	return _tile_range.get(chunk_id(cx, cz), Vector2(0.0, 0.0))


# ---------------------------------------------------------------- heights ---

## The chunk's own 512 x 512 samples (metres), or an empty array.
func load_raw(cx: int, cz: int) -> PackedFloat32Array:
	if not in_grid(cx, cz):
		return PackedFloat32Array()
	var id := chunk_id(cx, cz)
	_mutex.lock()
	if _raw.has(id):
		var hit: PackedFloat32Array = _raw[id]
		_raw_order.erase(id)
		_raw_order.append(id)
		_mutex.unlock()
		return hit
	var known_missing := _missing.has(id)
	_mutex.unlock()
	if known_missing:
		return PackedFloat32Array()
	var out := _read_exr(cx, cz)
	if out.is_empty():
		out = _read_r16(cx, cz)
	_mutex.lock()
	if out.is_empty():
		_missing[id] = true
	else:
		_raw[id] = out
		_raw_order.append(id)
		while _raw_order.size() > raw_cache_size:
			_raw.erase(_raw_order.pop_front())
	_mutex.unlock()
	return out


func _read_exr(cx: int, cz: int) -> PackedFloat32Array:
	var path := path_of("heightmaps/%s.exr" % stem(cx, cz))
	if not FileAccess.file_exists(path):
		return PackedFloat32Array()
	var img := Image.new()
	if img.load_exr_from_buffer(FileAccess.get_file_as_bytes(path)) != OK:
		return PackedFloat32Array()
	if img.get_width() != TILE_PX or img.get_height() != TILE_PX:
		return PackedFloat32Array()
	if img.get_format() != Image.FORMAT_RF:
		img.convert(Image.FORMAT_RF)
	return img.get_data().to_float32_array()


func _read_r16(cx: int, cz: int) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	var path := path_of("heightmaps/%s.r16" % stem(cx, cz))
	if not FileAccess.file_exists(path):
		return out
	var bytes := FileAccess.get_file_as_bytes(path)
	if bytes.size() != TILE_PX * TILE_PX * 2:
		return out
	var k := (height_hi - height_lo) / 65535.0
	out.resize(TILE_PX * TILE_PX)
	for i in TILE_PX * TILE_PX:
		out[i] = height_lo + float(bytes.decode_u16(i * 2)) * k
	return out


## 513 x 513 heights of a chunk in metres (row 0 = north edge, column 0 = west
## edge, the last row / column are the neighbours' first), pads applied.
## Empty when the chunk has no height tile.
func load_heights(cx: int, cz: int, apply_pads := true) -> PackedFloat32Array:
	var own := load_raw(cx, cz)
	if own.is_empty():
		return own
	var east := load_raw(cx + 1, cz)
	var south := load_raw(cx, cz + 1)
	var se := load_raw(cx + 1, cz + 1)
	var px := TILE_PX
	var out := PackedFloat32Array()
	for j in px:
		out.append_array(own.slice(j * px, (j + 1) * px))
		out.append(east[j * px] if not east.is_empty() else own[j * px + px - 1])
	if south.is_empty():
		out.append_array(own.slice((px - 1) * px, px * px))
	else:
		out.append_array(south.slice(0, px))
	if not se.is_empty():
		out.append(se[0])
	elif not south.is_empty():
		out.append(south[px - 1])
	elif not east.is_empty():
		out.append(east[(px - 1) * px])
	else:
		out.append(own[px * px - 1])
	if apply_pads:
		for pad in pads:
			if pad.affects_chunk(cx, cz):
				pad.apply(out, cx, cz)
	return out


## Bilinear height from a 513 x 513 array at chunk-local metres.
static func sample(heights: PackedFloat32Array, lx: float, lz: float) -> float:
	var fx := clampf(lx / SPACING, 0.0, TILE_PX - 0.0001)
	var fz := clampf(lz / SPACING, 0.0, TILE_PX - 0.0001)
	var ix := int(fx)
	var iz := int(fz)
	var tx := fx - ix
	var tz := fz - iz
	var i := iz * NODES + ix
	return lerpf(lerpf(heights[i], heights[i + 1], tx), lerpf(heights[i + NODES], heights[i + NODES + 1], tx), tz)


## Height of the natural terrain (no pads) at a global position, read from the
## tile on disk (bilinear inside the tile). For load-time decisions (venue
## pads, spawn search, access roads), not for per-frame use:
## ChunkStreamer.height_at() answers from the loaded chunks.
func natural_height(x: float, z: float) -> float:
	var c := chunk_of(x, z)
	var raw := load_raw(c.x, c.y)
	if raw.is_empty():
		return NAN
	var o := chunk_origin(c.x, c.y)
	var fx := clampf((x - o.x) / SPACING, 0.0, TILE_PX - 1.0)
	var fz := clampf((z - o.z) / SPACING, 0.0, TILE_PX - 1.0)
	var ix := mini(int(fx), TILE_PX - 2)
	var iz := mini(int(fz), TILE_PX - 2)
	var tx := fx - ix
	var tz := fz - iz
	var i := iz * TILE_PX + ix
	return lerpf(lerpf(raw[i], raw[i + 1], tx), lerpf(raw[i + TILE_PX], raw[i + TILE_PX + 1], tx), tz)


## natural_height() with the pads applied: the ground the streamer will build.
func ground_height(x: float, z: float) -> float:
	var h := natural_height(x, z)
	if is_nan(h):
		return h
	for pad in pads:
		h = pad.height(x, z, h)
	return h


# --------------------------------------------------------------- surfaces ---

## 512 x 512 raster of ebike::Surface ids (255 = water), or empty.
func load_surface(cx: int, cz: int) -> PackedByteArray:
	if not in_grid(cx, cz):
		return PackedByteArray()
	var id := chunk_id(cx, cz)
	_mutex.lock()
	if _surf.has(id):
		var hit: PackedByteArray = _surf[id]
		_mutex.unlock()
		return hit
	_mutex.unlock()
	var out := PackedByteArray()
	var path := path_of("surface/s_%02d_%02d.png" % [cx, cz])
	if FileAccess.file_exists(path):
		var img := Image.new()
		if img.load_png_from_buffer(FileAccess.get_file_as_bytes(path)) == OK:
			if img.get_format() != Image.FORMAT_L8:
				img.convert(Image.FORMAT_L8)
			if img.get_width() != TILE_PX or img.get_height() != TILE_PX:
				img.resize(TILE_PX, TILE_PX, Image.INTERPOLATE_NEAREST)
			out = img.get_data()
	_mutex.lock()
	_surf[id] = out                      # an empty array is cached too: "no raster"
	_surf_order.append(id)
	while _surf_order.size() > surface_cache_size:
		_surf.erase(_surf_order.pop_front())
	_mutex.unlock()
	return out


## Raw raster value at a global position (255 = water, 8 when there is no data).
func surface_raw_at(x: float, z: float) -> int:
	var cx := int(floor((x + HALF) / CHUNK))
	var cz := int(floor((z + HALF) / CHUNK))
	var r := load_surface(cx, cz)
	if r.is_empty():
		return SURFACE_GRASS
	var ix := clampi(int((x + HALF - cx * CHUNK) / SPACING), 0, TILE_PX - 1)
	var iz := clampi(int((z + HALF - cz * CHUNK) / SPACING), 0, TILE_PX - 1)
	return r[iz * TILE_PX + ix]


## Raster value -> ebike::Surface (0..9).
static func surface_from_raw(v: int) -> int:
	if v == WATER_RAW:
		return WATER_SURFACE
	return v if v <= 9 else SURFACE_GRASS


## Test hook: treat a chunk's height tile as absent (flat fallback ground).
func mark_missing(cx: int, cz: int) -> void:
	_mutex.lock()
	_missing[chunk_id(cx, cz)] = true
	_raw.erase(chunk_id(cx, cz))
	_mutex.unlock()


# ------------------------------------------------------------------- pads ---

func add_pad(pad: WorldPad) -> void:
	pads.append(pad)


func pads_in_chunk(cx: int, cz: int) -> Array[WorldPad]:
	var out: Array[WorldPad] = []
	for pad in pads:
		if pad.affects_chunk(cx, cz):
			out.append(pad)
	return out


func chunk_file(rel: String) -> String:
	return path_of(rel)

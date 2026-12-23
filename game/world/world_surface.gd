class_name WorldSurface
extends RefCounted
## Per-position ground surface of the open world.
##
##   var s := WorldSurface.surface_at(wheel_hit_position)     # ebike::Surface 0..9
##
## Reads the per-chunk surface raster (surface/s_XX_YY.png, 512 x 512, one
## ebike::Surface id per 1.95 m cell). O(1): a dictionary lookup of the chunk's
## byte array (decoded once, kept) and one index. Main thread only.
##
## Roads, kerbs and footpaths are separate colliders that carry their own
## `surface` meta; this lookup is for hits on the TERRAIN. Today the terrain
## collision is split into per-surface height-field bodies (TerrainCells), so
## the bike's ground rays already receive the right id without calling this.
## The lookup exists for everything else (VFX, audio, AI, the proposed native
## `surface_provider` hook, docs/WORLD_STREAMING.md section 6).

static var data: WorldData
static var _rasters := {}             # chunk id -> PackedByteArray
static var lookups := 0


static func bind(world_data: WorldData) -> void:
	data = world_data
	_rasters.clear()


static func is_bound() -> bool:
	return data != null and data.available


## Raster value at a global position: 0..9, or 255 for water. 8 (grass) when
## the map is not installed or the position is outside it.
static func raw_at(global_pos: Vector3) -> int:
	if data == null:
		return WorldData.SURFACE_GRASS
	var cx := int(floor((global_pos.x + WorldData.HALF) / WorldData.CHUNK))
	var cz := int(floor((global_pos.z + WorldData.HALF) / WorldData.CHUNK))
	if cx < 0 or cz < 0 or cx >= WorldData.GRID or cz >= WorldData.GRID:
		return WorldData.SURFACE_GRASS
	var id := cz * WorldData.GRID + cx
	var r: PackedByteArray
	if _rasters.has(id):
		r = _rasters[id]
	else:
		r = data.load_surface(cx, cz)
		_rasters[id] = r
	if r.is_empty():
		return WorldData.SURFACE_GRASS
	var ix := clampi(int((global_pos.x + WorldData.HALF - cx * WorldData.CHUNK) / WorldData.SPACING), 0, WorldData.TILE_PX - 1)
	var iz := clampi(int((global_pos.z + WorldData.HALF - cz * WorldData.CHUNK) / WorldData.SPACING), 0, WorldData.TILE_PX - 1)
	return r[iz * WorldData.TILE_PX + ix]


## ebike::Surface id (EBikeBody3D.SURFACE_*) of the terrain at a global position.
static func surface_at(global_pos: Vector3) -> int:
	lookups += 1
	return WorldData.surface_from_raw(raw_at(global_pos))


static func is_water(global_pos: Vector3) -> bool:
	return raw_at(global_pos) == WorldData.WATER_RAW


## Drops rasters of chunks that are not in `keep` (chunk ids). Each raster is
## 256 KiB; the whole map is 64 MiB, so callers may also never call this.
static func trim(keep: Dictionary) -> void:
	for id: int in _rasters.keys():
		if not keep.has(id):
			_rasters.erase(id)

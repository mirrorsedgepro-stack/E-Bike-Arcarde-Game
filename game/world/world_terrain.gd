class_name WorldTerrain
extends Node3D
## Terrain renderer interface of the chunk streamer. Two backends:
##
##   WorldTerrainBuiltin   chunked height-map meshes + splat shader, no add-on
##   WorldTerrain3D        the Terrain3D add-on (res://addons/terrain_3d)
##
## Both draw the SAME 513 x 513 height arrays the streamer hands them (venue
## pads already applied). Terrain COLLISION is not a backend concern: the
## streamer builds it from the same arrays (TerrainCells) for every backend,
## which is what guarantees identical ground heights and the per-surface
## colliders.
##
## Calls: prepare() on a worker thread, everything else on the main thread.

var data: WorldData
## Seconds / counts for the report.
var stats := {}


func backend_name() -> String:
	return "none"


## False when the backend cannot run (add-on missing): the caller falls back.
func setup(p_data: WorldData) -> bool:
	data = p_data
	return true


## Worker thread: build whatever can be built off the main thread. `range` is
## Vector2(min, max) of the heights, `detail` asks for the full-detail part
## too, `existing` is the chunk's earlier payload when a skyline chunk is
## upgraded (reuse its textures / material).
func prepare(_cx: int, _cz: int, _heights: PackedFloat32Array, _surf: PackedByteArray, _range: Vector2,
		_detail: bool, _existing: Dictionary) -> Dictionary:
	return {}


## Main thread: show the chunk's coarse terrain (skyline ring). ~0.3 ms.
func insert_far(_chunk: WorldChunk, _prep: Dictionary) -> void:
	pass


## Main thread: show the chunk's full-detail terrain.
func insert_detail(_chunk: WorldChunk, _prep: Dictionary) -> void:
	pass


## Main thread: the chunk's detail terrain was dropped (far part stays).
func remove_detail(_chunk: WorldChunk) -> void:
	pass


## Main thread: the chunk is gone.
func remove_chunk(_chunk: WorldChunk) -> void:
	pass


## Estimated main-thread cost of insert_far / insert_detail in milliseconds.
func insert_cost_ms() -> float:
	return 0.5


## The node the terrain is centred on (camera or bike). Optional.
func set_view_target(_node: Node3D) -> void:
	pass


## Lowest-detail distance knobs, called by Quality hooks. Optional.
func set_detail_scale(_scale: float) -> void:
	pass


static func create(kind: String) -> WorldTerrain:
	if (kind == "terrain3d" or kind == "auto_t3d") and ClassDB.class_exists(&"Terrain3D"):
		return WorldTerrain3D.new()
	if kind == "terrain3d":
		push_warning("WorldTerrain: Terrain3D add-on not installed (addons/terrain_3d), using the built-in terrain")
	return WorldTerrainBuiltin.new()

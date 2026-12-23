class_name WorldChunk
extends Node3D
## One streamed 1 km chunk (child of ChunkStreamer, positioned at the chunk's
## north-west corner; everything below is chunk-local).
##
##   Far        skyline level: coarse terrain + LOD2 building silhouettes
##   Detail     full level: terrain patches, roads, LOD0 / LOD1 buildings
##   Collision  terrain cells, road pieces (one body per surface), buildings

const NONE := 0
const FAR := 1
const FULL := 2

var coord := Vector2i.ZERO
## What is inserted (FAR or FULL) and what is displayed.
var content := NONE
var shown := NONE
var drawn := true
var far_root: Node3D
var detail_root: Node3D
var collision_root: Node3D
## 513 x 513 heights (FULL only), for ChunkStreamer.height_at().
var heights := PackedFloat32Array()
## True when the chunk has no height tile and stands on the flat fallback.
var flat_fallback := false
## Main-thread work still to do for the running job.
var ops: Array = []
var loading := NONE
var stats := {}
## Backend payload (materials, textures) kept alive with the chunk.
var terrain_prep := {}


func _init() -> void:
	far_root = Node3D.new()
	far_root.name = "Far"
	add_child(far_root)
	detail_root = Node3D.new()
	detail_root.name = "Detail"
	detail_root.visible = false
	add_child(detail_root)
	collision_root = Node3D.new()
	collision_root.name = "Collision"
	add_child(collision_root)


func show_level(level: int) -> void:
	shown = level
	_apply()


## Hides / shows the chunk's visuals. Not Node3D.visible on the chunk: that
## walks the 1,500 collision bodies below it too (about a millisecond).
func set_drawn(on: bool) -> void:
	if drawn != on:
		drawn = on
		_apply()


func _apply() -> void:
	var d := drawn and shown == FULL
	var f := drawn and shown == FAR
	if is_instance_valid(detail_root) and detail_root.visible != d:
		detail_root.visible = d
	if is_instance_valid(far_root) and far_root.visible != f:
		far_root.visible = f


func body_count() -> int:
	return collision_root.get_child_count()

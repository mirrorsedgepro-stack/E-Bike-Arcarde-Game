class_name VfxSkidMarks
extends Node3D
## Pooled skid marks: a fixed ring buffer of MAX_MARKS ground quads.
##
## Why one MultiMesh instead of 256 Decal nodes: on the Radeon 680M every Decal
## is a clustered-forward element. 256 of them means 256 entries to bin into
## the cluster buffer each frame plus a per-pixel decal loop on every lit
## surface they overlap (a long drift stacks dozens on the same tiles), and
## Forward Mobile caps decals per mesh anyway. A MultiMesh of quads is ONE draw
## call, the ring buffer is one instance-transform write per new mark, and the
## age fade runs in the vertex shader from a single `now` uniform, so old marks
## cost no script time at all. The trade-off is that quads only conform to the
## ground under their own footprint (short segments + contact normal), which is
## fine for roads and pump tracks.
##
## Interface kept deliberately tiny (add_segment / clear / get_count /
## set_time) so a Decal-backed pool can replace this class later without
## touching VfxFxBurnout.

const MAX_MARKS := 256
const _SHADER := preload("res://vfx/shaders/skid_mark.gdshader")
const _LIFT := 0.015   ## metres above the ground to dodge z-fighting

## Seconds until a mark has completely faded.
@export var fade_time := 45.0:
	set(v):
		fade_time = maxf(v, 1.0)
		if _material != null:
			_material.set_shader_parameter(&"fade_time", fade_time)

var _mm: MultiMesh
var _mmi: MultiMeshInstance3D
var _material: ShaderMaterial
var _head := 0
var _count := 0
var _time := 0.0
var _positions := PackedVector3Array()
var _bounds := AABB()


func _init() -> void:
	_material = ShaderMaterial.new()
	_material.shader = _SHADER
	_material.set_shader_parameter(&"fade_time", fade_time)
	_material.render_priority = -1
	var quad := PlaneMesh.new()        # lies in XZ, +Y normal, UV.x across, UV.y along
	quad.size = Vector2.ONE
	quad.material = _material
	_mm = MultiMesh.new()
	_mm.transform_format = MultiMesh.TRANSFORM_3D
	_mm.use_colors = true
	_mm.use_custom_data = true
	_mm.mesh = quad
	_mm.instance_count = MAX_MARKS
	_mm.visible_instance_count = 0
	_positions.resize(MAX_MARKS)
	_mmi = MultiMeshInstance3D.new()
	_mmi.name = "SkidMarkQuads"
	_mmi.top_level = true              # marks live in world space
	_mmi.multimesh = _mm
	_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_mmi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	_mmi.visible = false
	add_child(_mmi)


## Lays one mark from `from` to `to` (world space) on a surface with `normal`.
## Overwrites the oldest mark once MAX_MARKS exist.
func add_segment(from: Vector3, to: Vector3, normal: Vector3, width: float, alpha: float, color: Color = VfxSurface.RUBBER) -> void:
	var along := to - from
	var length := along.length()
	if length < 0.01:
		return
	along /= length
	var side := along.cross(normal)
	if side.length_squared() < 0.0001:
		return
	side = side.normalized()
	var mid := (from + to) * 0.5 + normal * _LIFT
	# Slight overlap so consecutive segments read as one continuous line.
	var xf := Transform3D(Basis(side * width, normal, along * (length * 1.08)), mid)
	_mm.set_instance_transform(_head, xf)
	_mm.set_instance_color(_head, Color(color.r, color.g, color.b, clampf(alpha, 0.0, 1.0)))
	_mm.set_instance_custom_data(_head, Color(_time, 0.0, 0.0, 0.0))
	_positions[_head] = mid
	_head = (_head + 1) % MAX_MARKS
	if _count < MAX_MARKS:
		_count += 1
		_mm.visible_instance_count = _count
	if _count == 1:
		_bounds = AABB(mid, Vector3.ZERO)
		_mmi.visible = true
	elif _head == 0:
		_rebuild_bounds()              # once per 256 marks: drop overwritten area
	else:
		_bounds = _bounds.expand(mid)
	# World-space AABB (the node sits at the origin) padded by one segment.
	_mmi.custom_aabb = _bounds.grow(2.0)


func clear() -> void:
	_head = 0
	_count = 0
	_mm.visible_instance_count = 0
	_mmi.visible = false


func get_count() -> int:
	return _count


## Advances the fade clock. Call once per frame while marks exist.
func set_time(seconds: float) -> void:
	_time = seconds
	if _count > 0:
		_material.set_shader_parameter(&"now", seconds)


func _rebuild_bounds() -> void:
	_bounds = AABB(_positions[0], Vector3.ZERO)
	for i: int in range(1, _count):
		_bounds = _bounds.expand(_positions[i])

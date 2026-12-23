class_name ProceduralBikeVisual
extends Node3D
## Procedural bike on an EBikeBody3D: one skinned mesh from ProceduralBikeMesh
## (one surface, one material = one draw call) posed every frame from the
## body's wheel transforms and steer angle - wheels spin, the fork steers and
## telescopes, the swingarm follows the rear axle.
##
## BikeVisuals.refresh(bike) creates and configures it (style from the roster,
## paint / wrap from the garage cosmetics, scrape bar and stunt pegs from the
## garage flags). It hides PlayerBike's placeholder boxes (not its Rider) and
## hands its grips / pegs / seat to the RiderRig on the same bike.

const NODE_NAME := "ProcBike"

## ProceduralBikeMesh.STYLES entry.
var style := "light"
## Per-style variation (battery type on the MTBs, trim on the e-motos).
var variant := 0
var paint := Color(0.92, 0.38, 0.08)
var accent := Color(0.12, 0.12, 0.13)
## ProceduralBikeMesh.PATTERNS entry (the wrap's `pattern`).
var pattern := "factory"
var scrape_bar := false
var stunt_pegs := false
## Fitted bars part id ("" = stock).
var bars := ""
var hide_placeholder := true

var _bike: Node3D
var _skel: Skeleton3D
var _body: MeshInstance3D
var _material: ShaderMaterial
var _built: Dictionary = {}
var _key := ""
var _mount_timer := 0.0
var _front_rest := Vector3.ZERO
var _rear_rest := Vector3.ZERO
var _steer_point := Vector3.ZERO
var _steer_axis := Vector3.UP
var _pivot := Vector3.ZERO
var _rest_angle := 0.0


func _init() -> void:
	name = NODE_NAME


func _ready() -> void:
	_bike = get_parent() as Node3D
	if _built.is_empty():
		rebuild()


func is_built() -> bool:
	return not _built.is_empty()


## (Re)builds the mesh from the bike's current spec and this node's settings.
## Cheap when nothing changed.
func rebuild() -> void:
	if _bike == null:
		_bike = get_parent() as Node3D
	if _bike == null or not _bike.has_method(&"get_spec"):
		return
	var params := ProceduralBikeMesh.params_from_bike(_bike, style, {
		"variant": variant, "scrape_bar": scrape_bar, "stunt_pegs": stunt_pegs, "bars": bars})
	var key := var_to_str(params)
	if key != _key:
		_key = key
		_built = ProceduralBikeMesh.build(params)
		_front_rest = _built.front_axle
		_rear_rest = _built.rear_axle
		_steer_point = _built.steer_point
		_steer_axis = _built.steer_axis
		_pivot = _built.swing_pivot
		var rest := _rear_rest - _pivot
		_rest_angle = atan2(rest.y, rest.z)
		_ensure_nodes()
		_body.mesh = _built.mesh
	ProceduralBikeMesh.set_livery(_material, paint, accent, pattern)
	_mount_timer = 0.0
	BikeVisuals.push_mounts(_bike, get_rider_mounts())
	if hide_placeholder:
		BikeVisuals.set_placeholder_visible(_bike, false)
	_pose_from_bike()


func get_rider_mounts() -> RiderMounts:
	return _built.get("mounts") as RiderMounts


func get_mesh() -> ArrayMesh:
	return _built.get("mesh") as ArrayMesh


func get_triangle_count() -> int:
	return int(_built.get("triangles", 0))


func get_surface_count() -> int:
	var mesh := get_mesh()
	return mesh.get_surface_count() if mesh != null else 0


## Meshes whose material takes the dirt instance parameters (VfxDirector
## registers them with its VfxDirtAccumulator).
func get_dirt_meshes() -> Array[GeometryInstance3D]:
	var out: Array[GeometryInstance3D] = []
	if _body != null:
		out.append(_body)
	return out


func get_skeleton() -> Skeleton3D:
	return _skel


## Where the drawn axle of `wheel` (0 front, 1 rear) is now, bike local frame.
func get_wheel_axle_local(wheel: int) -> Vector3:
	if _skel == null:
		return Vector3.ZERO
	var bone := ProceduralBikeMesh.Bone.FRONT_WHEEL if wheel == 0 else ProceduralBikeMesh.Bone.REAR_WHEEL
	return _skel.get_bone_global_pose(bone) * (_front_rest if wheel == 0 else _rear_rest)


## Poses the bones. Transforms are in the bike's local frame, as returned by
## EBikeBody3D.get_wheel_transform(); `steer` is get_steer_angle().
func apply_pose(front: Transform3D, rear: Transform3D, steer: float) -> void:
	if _skel == null:
		return
	var turn := Basis(_steer_axis, -steer)
	var b := ProceduralBikeMesh.Bone
	_skel.set_bone_pose(b.FRONT_WHEEL, front * Transform3D(Basis.IDENTITY, -_front_rest))
	_skel.set_bone_pose(b.REAR_WHEEL, rear * Transform3D(Basis.IDENTITY, -_rear_rest))
	_skel.set_bone_pose(b.STEER, Transform3D(turn, _steer_point - turn * _steer_point))
	_skel.set_bone_pose(b.FORK_LOWER, Transform3D(turn, front.origin - turn * _front_rest))
	var now := rear.origin - _pivot
	var swing := Basis(Vector3.RIGHT, -(atan2(now.y, now.z) - _rest_angle))
	_skel.set_bone_pose(b.SWINGARM, Transform3D(swing, _pivot - swing * _pivot))


func _process(delta: float) -> void:
	if _built.is_empty() or _bike == null:
		return
	_pose_from_bike()
	_mount_timer -= delta
	if _mount_timer <= 0.0:
		# A RiderRig added after us, or PlayerBike.rebuild() made new boxes.
		_mount_timer = 0.25
		BikeVisuals.push_mounts(_bike, get_rider_mounts())
		if hide_placeholder:
			BikeVisuals.set_placeholder_visible(_bike, false)


func _pose_from_bike() -> void:
	if _bike != null and _bike.has_method(&"get_wheel_transform"):
		apply_pose(_bike.call(&"get_wheel_transform", 0), _bike.call(&"get_wheel_transform", 1), _bike.call(&"get_steer_angle"))


func _ensure_nodes() -> void:
	if _skel != null:
		return
	_skel = Skeleton3D.new()
	_skel.name = "Skeleton3D"
	for i in ProceduralBikeMesh.Bone.COUNT:
		_skel.add_bone(ProceduralBikeMesh.Bone.keys()[i])
		_skel.set_bone_rest(i, Transform3D.IDENTITY)
	add_child(_skel)
	_body = MeshInstance3D.new()
	_body.name = "Body"
	_body.skin = _skel.create_skin_from_rest_transforms()
	_material = ProceduralBikeMesh.make_material(paint, accent, pattern)
	_body.material_override = _material
	_skel.add_child(_body)
	_body.skeleton = _body.get_path_to(_skel)


func _exit_tree() -> void:
	if _bike != null and is_instance_valid(_bike):
		BikeVisuals.release_mounts(_bike, get_rider_mounts())
		if hide_placeholder:
			BikeVisuals.set_placeholder_visible(_bike, true)

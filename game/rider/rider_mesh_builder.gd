class_name RiderMeshBuilder
extends RefCounted
## Builds the placeholder rider as ONE rigid-skinned ArrayMesh (one surface,
## one draw call): boxes / capsules / spheres, each bound to a single bone of
## RiderRig's skeleton, coloured per vertex. MX kit silhouette: helmet with
## peak and chin bar, boots, gloves.
##
## Everything is authored in the rest pose (RiderRig.REST_POS, metres for a
## 1.78 m rider) and multiplied by `scale`.

var _verts := PackedVector3Array()
var _normals := PackedVector3Array()
var _colors := PackedColorArray()
var _bones := PackedInt32Array()
var _weights := PackedFloat32Array()
var _indices := PackedInt32Array()
var _scale := 1.0


func build(scale: float, jersey: Color, pants: Color, boots: Color, helmet: Color) -> ArrayMesh:
	_scale = scale
	var b := RiderRig.B
	var r := RiderRig.REST_POS
	var dark := Color(0.03, 0.03, 0.035)
	var trim := jersey.lightened(0.45)
	var glove := boots.lightened(0.08)

	# Torso.
	_box(b.PELVIS, Vector3(0.0, 0.955, 0.0), Vector3(0.31, 0.19, 0.21), pants)
	_box(b.SPINE, Vector3(0.0, 1.125, 0.0), Vector3(0.28, 0.19, 0.19), jersey)
	_box(b.CHEST, Vector3(0.0, 1.335, 0.0), Vector3(0.36, 0.27, 0.22), jersey)
	_box(b.CHEST, Vector3(0.0, 1.34, -0.115), Vector3(0.26, 0.20, 0.02), trim)     # chest plate
	_box(b.CHEST, Vector3(0.0, 1.36, 0.115), Vector3(0.20, 0.14, 0.02), trim)      # back number
	_sphere(b.CHEST, r[b.UPPER_ARM_L], Vector3(0.075, 0.07, 0.075), jersey)
	_sphere(b.CHEST, r[b.UPPER_ARM_R], Vector3(0.075, 0.07, 0.075), jersey)
	_capsule(b.NECK, r[b.NECK] - Vector3(0.0, 0.02, 0.0), r[b.HEAD] + Vector3(0.0, 0.03, 0.0), 0.05, dark)

	# Helmet: shell, chin bar, peak, goggles.
	_sphere(b.HEAD, Vector3(0.0, 1.665, -0.005), Vector3(0.125, 0.135, 0.15), helmet)
	_box(b.HEAD, Vector3(0.0, 1.595, -0.135), Vector3(0.13, 0.075, 0.11), helmet)
	_box(b.HEAD, Vector3(0.0, 1.755, -0.17), Vector3(0.17, 0.016, 0.16), helmet.darkened(0.15))
	_box(b.HEAD, Vector3(0.0, 1.675, -0.132), Vector3(0.17, 0.065, 0.05), dark)

	for side: int in 2:
		var o := 0 if side == 0 else 3      # left bones, then right
		var sx := -1.0 if side == 0 else 1.0
		var shoulder := r[b.UPPER_ARM_L + o]
		var elbow := r[b.LOWER_ARM_L + o]
		var wrist := r[b.HAND_L + o]
		_capsule(b.UPPER_ARM_L + o, shoulder, elbow, 0.052, jersey)
		_capsule(b.LOWER_ARM_L + o, elbow, wrist, 0.043, jersey)
		_sphere(b.LOWER_ARM_L + o, elbow, Vector3(0.055, 0.055, 0.055), trim)     # elbow guard
		_box(b.HAND_L + o, wrist + Vector3(0.0, -0.05, 0.0), Vector3(0.04, 0.11, 0.085), glove)

		var hip := r[b.UPPER_LEG_L + o]
		var knee := r[b.LOWER_LEG_L + o]
		var ankle := r[b.FOOT_L + o]
		_capsule(b.UPPER_LEG_L + o, hip, knee, 0.078, pants)
		_capsule(b.LOWER_LEG_L + o, knee, ankle, 0.056, pants)
		_sphere(b.LOWER_LEG_L + o, knee + Vector3(0.0, -0.01, -0.03), Vector3(0.065, 0.075, 0.06), trim)   # knee guard
		_box(b.LOWER_LEG_L + o, Vector3(ankle.x, 0.235, 0.0), Vector3(0.115, 0.29, 0.135), boots)         # boot shaft
		_box(b.FOOT_L + o, Vector3(ankle.x + sx * 0.0, 0.045, -0.055), Vector3(0.105, 0.09, 0.29), boots)  # boot foot

	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _verts
	arrays[Mesh.ARRAY_NORMAL] = _normals
	arrays[Mesh.ARRAY_COLOR] = _colors
	arrays[Mesh.ARRAY_BONES] = _bones
	arrays[Mesh.ARRAY_WEIGHTS] = _weights
	arrays[Mesh.ARRAY_INDEX] = _indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func get_vertex_count() -> int:
	return _verts.size()


func _box(bone: int, center: Vector3, size: Vector3, color: Color) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size * _scale
	_append(mesh, Transform3D(Basis.IDENTITY, center * _scale), bone, color)


func _sphere(bone: int, center: Vector3, radii: Vector3, color: Color) -> void:
	var mesh := SphereMesh.new()
	mesh.radius = 1.0
	mesh.height = 2.0
	mesh.radial_segments = 12
	mesh.rings = 6
	_append(mesh, Transform3D(Basis.from_scale(radii * _scale), center * _scale), bone, color)


func _capsule(bone: int, a: Vector3, b: Vector3, radius: float, color: Color) -> void:
	var axis := b - a
	var mesh := CapsuleMesh.new()
	mesh.radius = radius * _scale
	mesh.height = (axis.length() + radius * 2.0) * _scale
	mesh.radial_segments = 8
	mesh.rings = 2
	var y := axis.normalized()
	var x := y.cross(Vector3.BACK)
	if x.length_squared() < 1e-4:
		x = y.cross(Vector3.RIGHT)
	x = x.normalized()
	_append(mesh, Transform3D(Basis(x, y, x.cross(y)), (a + b) * 0.5 * _scale), bone, color)


func _append(mesh: PrimitiveMesh, xf: Transform3D, bone: int, color: Color) -> void:
	var arrays := mesh.get_mesh_arrays()
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var indices: PackedInt32Array = arrays[Mesh.ARRAY_INDEX]
	var base := _verts.size()
	# Normals transform with the inverse transpose (non-uniform sphere scale).
	var normal_xf := xf.basis.inverse().transposed()
	for i in verts.size():
		_verts.append(xf * verts[i])
		_normals.append((normal_xf * normals[i]).normalized())
		_colors.append(color)
		_bones.append(bone)
		_bones.append(0)
		_bones.append(0)
		_bones.append(0)
		_weights.append(1.0)
		_weights.append(0.0)
		_weights.append(0.0)
		_weights.append(0.0)
	for index in indices:
		_indices.append(base + index)

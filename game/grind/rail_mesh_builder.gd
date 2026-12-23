class_name RailMeshBuilder
extends RefCounted
## Builds rail geometry in code for the three shared materials: sweeps a 2D
## profile along a polyline (tubes, flat bars, W-beams, ledges, barriers) and
## adds boxes (posts, kickers, planters). Vertex colour R = grind-wear mask
## (see rail_surface.gdshader). Collision boxes / faces are collected beside
## the visuals. Used by the hero spots, the static rails and GrindRail3D;
## the streamed world gets the same look from the pipeline's baked .glb.

const S := 0   # stainless
const P := 1   # painted steel
const C := 2   # waxed concrete

var _v: Array[PackedVector3Array] = [PackedVector3Array(), PackedVector3Array(), PackedVector3Array()]
var _n: Array[PackedVector3Array] = [PackedVector3Array(), PackedVector3Array(), PackedVector3Array()]
var _c: Array[PackedColorArray] = [PackedColorArray(), PackedColorArray(), PackedColorArray()]
var _i: Array[PackedInt32Array] = [PackedInt32Array(), PackedInt32Array(), PackedInt32Array()]
## Triangle soup for one ConcavePolygonShape3D (solids only).
var collision_faces := PackedVector3Array()


static func circle_profile(radius: float, sides := 8) -> PackedVector2Array:
	var out := PackedVector2Array()
	for k in sides:
		var a := TAU * k / sides
		out.append(Vector2(sin(a) * radius, cos(a) * radius - radius))   # top of the tube at y = 0
	return out


## Wear weights for circle_profile(): 1 on the top ~40 degrees.
static func circle_wear(sides := 8) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	for k in sides:
		out.append(clampf((cos(TAU * k / sides) - 0.6) / 0.25, 0.0, 1.0))
	return out


## Sweeps a closed profile (x = to the right of the travel direction, y = up,
## both relative to the polyline) along `points`. Flat-shaded sides, capped.
func sweep(mat: int, points: PackedVector3Array, profile: PackedVector2Array, wear: PackedFloat32Array,
		solid := false) -> void:
	var n := points.size()
	var m := profile.size()
	if n < 2 or m < 3:
		return
	# Frames with mitred corners.
	var rights := PackedVector3Array()
	var ups := PackedVector3Array()
	for i in n:
		var t_in := (points[i] - points[i - 1]).normalized() if i > 0 else (points[1] - points[0]).normalized()
		var t_out := (points[i + 1] - points[i]).normalized() if i < n - 1 else t_in
		var t := (t_in + t_out).normalized()
		if t.length_squared() < 0.5:
			t = t_out
		var right := t.cross(Vector3.UP)
		if right.length_squared() < 0.0001:
			right = Vector3.RIGHT
		right = right.normalized()
		var up := right.cross(t).normalized()
		var miter := 1.0 / maxf(t.dot(t_out), 0.5)
		rights.append(right * miter)
		ups.append(up * miter)
	var cen := Vector2.ZERO
	for q in profile:
		cen += q / m
	var verts := _v[mat]
	var norms := _n[mat]
	var cols := _c[mat]
	var idx := _i[mat]
	for i in n - 1:
		var ctr := (points[i] + points[i + 1]) * 0.5 + rights[i] * cen.x + ups[i] * cen.y
		for k in m:
			var k2 := (k + 1) % m
			var a := points[i] + rights[i] * profile[k].x + ups[i] * profile[k].y
			var b := points[i] + rights[i] * profile[k2].x + ups[i] * profile[k2].y
			var c := points[i + 1] + rights[i + 1] * profile[k2].x + ups[i + 1] * profile[k2].y
			var d := points[i + 1] + rights[i + 1] * profile[k].x + ups[i + 1] * profile[k].y
			var nn := (b - a).cross(d - a).normalized()
			if nn.dot((a + b + c + d) * 0.25 - ctr) < 0.0:
				nn = -nn
			var base := verts.size()
			verts.append_array([a, b, c, d])
			norms.append_array([nn, nn, nn, nn])
			var wa := Color(wear[k], 1.0, 0.0)
			var wb := Color(wear[k2], 1.0, 0.0)
			cols.append_array([wa, wb, wb, wa])
			idx.append_array([base, base + 1, base + 2, base, base + 2, base + 3])
			if solid:
				collision_faces.append_array([a, b, c, a, c, d])
	# End caps (fans).
	for e in 2:
		var i := 0 if e == 0 else n - 1
		var dir := (points[1] - points[0]).normalized() if e == 0 else (points[n - 1] - points[n - 2]).normalized()
		var nn := -dir if e == 0 else dir
		var base := verts.size()
		for k in m:
			verts.append(points[i] + rights[i] * profile[k].x + ups[i] * profile[k].y)
			norms.append(nn)
			cols.append(Color(0.0, 1.0, 0.0))
		for k in range(1, m - 1):
			if e == 0:
				idx.append_array([base, base + k + 1, base + k])
			else:
				idx.append_array([base, base + k, base + k + 1])
			if solid:
				collision_faces.append_array([verts[base], verts[base + k], verts[base + k + 1]])
	_v[mat] = verts
	_n[mat] = norms
	_c[mat] = cols
	_i[mat] = idx


func tube(mat: int, points: PackedVector3Array, radius := 0.03, worn := true) -> void:
	var wear := circle_wear(8)
	if not worn:
		wear.fill(0.0)
	sweep(mat, points, circle_profile(radius, 8), wear)


## Vertical post from `foot` up to `top_y`.
func post(mat: int, foot: Vector3, top_y: float, radius := 0.025) -> void:
	if top_y - foot.y < 0.02:
		return
	box(mat, Transform3D(Basis.IDENTITY, Vector3(foot.x, (foot.y + top_y) * 0.5, foot.z)),
			Vector3(radius * 2.0, top_y - foot.y, radius * 2.0))


## A box; `wear_top_edges` marks 8 cm strips along the long top edges (ledges).
func box(mat: int, xf: Transform3D, size: Vector3, solid := false, wear_top := 0.0) -> void:
	var h := size * 0.5
	var faces := [
		[Vector3(0, 1, 0), Vector3(1, 0, 0), Vector3(0, 0, 1)], [Vector3(0, -1, 0), Vector3(1, 0, 0), Vector3(0, 0, -1)],
		[Vector3(1, 0, 0), Vector3(0, 0, -1), Vector3(0, 1, 0)], [Vector3(-1, 0, 0), Vector3(0, 0, 1), Vector3(0, 1, 0)],
		[Vector3(0, 0, 1), Vector3(1, 0, 0), Vector3(0, 1, 0)], [Vector3(0, 0, -1), Vector3(-1, 0, 0), Vector3(0, 1, 0)],
	]
	var verts := _v[mat]
	var norms := _n[mat]
	var cols := _c[mat]
	var idx := _i[mat]
	for f: Array in faces:
		var nrm: Vector3 = f[0]
		var u: Vector3 = f[1]
		var w: Vector3 = f[2]
		var base := verts.size()
		var corners := [-u - w, u - w, u + w, -u + w]
		for cn: Vector3 in corners:
			var local := (nrm + cn) * h
			verts.append(xf * local)
			norms.append(xf.basis * nrm)
			cols.append(Color(wear_top if nrm.y > 0.5 else 0.0, 1.0, 0.0))
		# Counter-clockwise seen from outside is (0, 2, 1) for these corner orders; check with the normal.
		var a := verts[base]
		var b := verts[base + 1]
		var c := verts[base + 2]
		if (b - a).cross(c - a).dot(xf.basis * nrm) < 0.0:
			idx.append_array([base, base + 1, base + 2, base, base + 2, base + 3])
		else:
			idx.append_array([base, base + 2, base + 1, base, base + 3, base + 2])
		if solid:
			collision_faces.append_array([a, b, c, a, c, verts[base + 3]])
	_v[mat] = verts
	_n[mat] = norms
	_c[mat] = cols
	_i[mat] = idx


## A waxed ledge whose grind edge is `edge` (solid to the LEFT of the point
## order, see the rail JSON convention): `width` wide, from `drop` below the
## edge up to it, with the wax strip on the edge.
func ledge(edge: PackedVector3Array, width: float, drop: float, mat := C) -> void:
	var profile := PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.0, -drop), Vector2(-width, -drop), Vector2(-width, 0.0),
			Vector2(-0.09, 0.0)])
	sweep(mat, edge, profile, PackedFloat32Array([1.0, 0.0, 0.0, 0.0, 0.0]), true)
	# The 6 cm bevel face below the edge also carries wax.
	sweep(mat, edge, PackedVector2Array([Vector2(0.002, 0.0), Vector2(0.002, -0.06), Vector2(0.0, -0.06)]),
			PackedFloat32Array([1.0, 0.3, 0.0]))


## Painted W-beam: top edge on the polyline, 0.31 m tall, posts every `post_step`.
func w_beam(points: PackedVector3Array, ground_drop: float, post_step := 2.0, mat := P) -> void:
	var profile := PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.04, -0.02), Vector2(0.08, -0.08), Vector2(0.03, -0.155),
			Vector2(0.08, -0.23), Vector2(0.04, -0.29), Vector2(0.0, -0.31), Vector2(-0.012, -0.155)])
	sweep(mat, points, profile, PackedFloat32Array([1.0, 0.9, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]))
	posts_along(mat, points, ground_drop, post_step, 0.035, Vector3(-0.05, 0.0, 0.0))
	# Thin solid slab so the guardrail stops the bike.
	var a := points
	for i in a.size() - 1:
		var p := a[i]
		var q := a[i + 1]
		var r := (q - p).cross(Vector3.UP).normalized() * 0.04
		var d := Vector3(0.0, ground_drop, 0.0)
		collision_faces.append_array([p - r, q - r, q - r - d, p - r, q - r - d, p - r - d,
				q + r, p + r, p + r - d, q + r, p + r - d, q + r - d])


## Posts from the polyline down by `drop`, every `step` metres (and at both ends).
func posts_along(mat: int, points: PackedVector3Array, drop: float, step: float, radius := 0.025,
		offset := Vector3.ZERO) -> void:
	var total := RailCatalog.polyline_length(points)
	var count := maxi(int(round(total / step)), 1)
	for k in count + 1:
		var p := RailCatalog.point_at(points, total * k / count)
		var q := p + offset
		post(mat, Vector3(q.x, q.y - drop, q.z), q.y - 0.02, radius)


func is_empty() -> bool:
	return _v[0].is_empty() and _v[1].is_empty() and _v[2].is_empty()


func triangle_count() -> int:
	return (_i[0].size() + _i[1].size() + _i[2].size()) / 3


## One ArrayMesh, at most three surfaces, each with its shared material.
func commit() -> ArrayMesh:
	var mesh := ArrayMesh.new()
	for mat in 3:
		if _v[mat].is_empty():
			continue
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = _v[mat]
		arrays[Mesh.ARRAY_NORMAL] = _n[mat]
		arrays[Mesh.ARRAY_COLOR] = _c[mat]
		arrays[Mesh.ARRAY_INDEX] = _i[mat]
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		mesh.surface_set_material(mesh.get_surface_count() - 1, GrindLook.material(mat))
	return mesh


## MeshInstance3D (when there is geometry) + StaticBody3D in group
## "grind_solid" (when there are collision faces) under `parent`.
func attach(parent: Node3D, node_name := "RailMesh", surface := 3) -> StaticBody3D:
	if not is_empty():
		var mi := MeshInstance3D.new()
		mi.name = node_name
		mi.mesh = commit()
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		parent.add_child(mi)
	if collision_faces.is_empty():
		return null
	var body := StaticBody3D.new()
	body.name = node_name + "Solid"
	body.collision_layer = 1
	body.collision_mask = 0
	body.set_meta(&"surface", surface)
	body.add_to_group(&"grind_solid")
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = true
	shape.set_faces(collision_faces)
	var cs := CollisionShape3D.new()
	cs.shape = shape
	body.add_child(cs)
	parent.add_child(body)
	return body

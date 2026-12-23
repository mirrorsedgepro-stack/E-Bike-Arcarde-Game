class_name SpotCatalog
extends RefCounted
## The Spot Builder's pieces: procedural meshes with matching collision.
##
##   SpotCatalog.ids()                    # order of the catalogue
##   SpotCatalog.info(&"kicker_m")        # {id, title, kind, size (w, h, l), ...}
##   SpotCatalog.build(&"kicker_m")       # Node3D ready to add to the world
##   SpotCatalog.build(&"kicker_m", true) # ghost: meshes only, no collision, no rail
##
## A piece's origin is on the ground at the centre of its footprint and it is
## ridden toward local -Z (the bike's forward). Solids are one StaticBody3D on
## the world layer with the `surface` meta the bike's ground rays read
## (EBikeBody3D.SURFACE_*) and a ConcavePolygonShape3D made from the very
## triangles that are drawn.
##
## Rails (flat, down, kinked, and the two top edges of the ledge) carry a
## grind path. The rail node is created by make_rail():
##   1. res://grind/grind_rail.gd if it exists (the grind system's GrindRail),
##   2. else res://stunts/grind_rail.gd (the scorer's GrindRail, so grinds are
##      detected today),
##   3. else a plain Path3D.
## In every case it is in group "grind_rail" and gets rail_id, spot_id,
## material_type, kind and difficulty_tier - as properties where the class
## has them, as node metadata where it does not - plus the Curve3D. The rail's
## tube, posts and static collision are built here.

const LAYER_WORLD := 1
const RAIL_GROUP := &"grind_rail"
const RAIL_SCRIPTS: PackedStringArray = ["res://grind/grind_rail.gd", "res://stunts/grind_rail.gd"]
const SURFACE_FALLBACK := 0

const PIECES: Array[Dictionary] = [
	{"id": &"kicker_s", "title": "Kicker S", "kind": "kicker", "size": Vector3(1.6, 0.55, 2.0), "surface": "WOOD"},
	{"id": &"kicker_m", "title": "Kicker M", "kind": "kicker", "size": Vector3(2.0, 1.1, 3.4), "surface": "WOOD"},
	{"id": &"kicker_l", "title": "Kicker L", "kind": "kicker", "size": Vector3(2.6, 1.8, 5.0), "surface": "WOOD"},
	{"id": &"quarter_pipe", "title": "Quarter-pipe", "kind": "quarter", "size": Vector3(3.6, 2.0, 3.6), "surface": "WOOD"},
	{"id": &"landing", "title": "Landing ramp", "kind": "landing", "size": Vector3(3.2, 1.3, 6.5), "surface": "WOOD"},
	{"id": &"box_ledge", "title": "Box / ledge", "kind": "ledge", "size": Vector3(1.0, 0.45, 4.5), "surface": "DRY_ASPHALT",
			"rail_kind": &"ledge", "material_type": &"waxed_concrete", "tier": 1},
	{"id": &"rail_flat", "title": "Flat rail", "kind": "rail", "size": Vector3(0.4, 0.5, 5.0), "surface": "PAINT_METAL",
			"rail_kind": &"flat", "material_type": &"stainless", "tier": 1,
			"points": [Vector3(0, 0.5, 2.5), Vector3(0, 0.5, -2.5)]},
	{"id": &"rail_down", "title": "Down rail", "kind": "rail", "size": Vector3(0.4, 1.15, 5.0), "surface": "PAINT_METAL",
			"rail_kind": &"down", "material_type": &"painted_steel", "tier": 2,
			"points": [Vector3(0, 1.15, 2.5), Vector3(0, 0.35, -2.5)]},
	{"id": &"rail_kinked", "title": "Kinked rail", "kind": "rail", "size": Vector3(0.4, 1.0, 6.0), "surface": "PAINT_METAL",
			"rail_kind": &"kinked", "material_type": &"painted_steel", "tier": 3,
			"points": [Vector3(0, 1.0, 3.0), Vector3(0, 1.0, 1.0), Vector3(0, 0.4, -1.5), Vector3(0, 0.4, -3.0)]},
]

const COL_WOOD := Color(0.62, 0.47, 0.30)
const COL_CONCRETE := Color(0.60, 0.61, 0.62)
const COL_STEEL := Color(0.78, 0.80, 0.84)
const COL_PAINTED := Color(0.85, 0.72, 0.12)


static func ids() -> Array[StringName]:
	var list: Array[StringName] = []
	for p: Dictionary in PIECES:
		list.append(p.id)
	return list


static func info(id: StringName) -> Dictionary:
	for p: Dictionary in PIECES:
		if p.id == id:
			return p
	return {}


static func has_piece(id: StringName) -> bool:
	return not info(id).is_empty()


## Radius (m) of the footprint circle, for spacing checks.
static func footprint_radius(id: StringName) -> float:
	var size: Vector3 = info(id).get("size", Vector3.ONE)
	return 0.5 * Vector2(size.x, size.z).length()


static func surface_id(surface_name: String) -> int:
	if ClassDB.class_exists(&"EBikeBody3D"):
		var key := "SURFACE_" + surface_name
		if ClassDB.class_has_integer_constant(&"EBikeBody3D", key):
			return ClassDB.class_get_integer_constant(&"EBikeBody3D", key)
	return SURFACE_FALLBACK


static func build(id: StringName, ghost := false, spot_id: StringName = &"", serial := 0) -> Node3D:
	var p := info(id)
	if p.is_empty():
		return null
	var root := Node3D.new()
	root.name = "Spot_%s_%d" % [id, serial]
	root.set_meta(&"spot_piece", id)
	var size: Vector3 = p.size
	var kind := str(p.kind)
	var body: StaticBody3D = null
	if not ghost:
		body = StaticBody3D.new()
		body.name = "Body"
		body.collision_layer = LAYER_WORLD
		body.collision_mask = 0
		body.set_meta(&"surface", surface_id(str(p.surface)))
		body.set_meta(&"spot_piece", id)
		root.add_child(body)
	var mesh_parent: Node3D = body if body != null else root

	if kind == "rail":
		var pts := PackedVector3Array(p.points as Array)
		var painted: bool = p.material_type == &"painted_steel"
		_build_rail_geometry(mesh_parent, body, pts, COL_PAINTED if painted else COL_STEEL)
		if not ghost:
			root.add_child(make_rail(p, pts, spot_id, "%s_%d" % [id, serial]))
		return root

	var faces := PackedVector3Array()
	var normals := PackedVector3Array()
	extrude(profile(kind, size), size.x, faces, normals)
	var mi := MeshInstance3D.new()
	mi.name = "Mesh"
	mi.mesh = _mesh_from(faces, normals)
	mi.material_override = _material(COL_CONCRETE if kind == "ledge" else COL_WOOD, 0.85)
	mesh_parent.add_child(mi)
	if body != null:
		var shape := ConcavePolygonShape3D.new()
		shape.backface_collision = true
		shape.set_faces(faces)
		var col := CollisionShape3D.new()
		col.shape = shape
		body.add_child(col)
	if kind == "ledge":
		# Steel coping on both long edges; each is a grindable edge.
		for side: float in [-1.0, 1.0]:
			var x := side * (size.x * 0.5 - 0.02)
			var edge := PackedVector3Array([Vector3(x, size.y, size.z * 0.5), Vector3(x, size.y, -size.z * 0.5)])
			_segment_box(mesh_parent, null, edge[0], edge[1], 0.05, COL_STEEL)
			if not ghost:
				root.add_child(make_rail(p, edge, spot_id, "%s_%d_%s" % [id, serial, "l" if side < 0.0 else "r"]))
	return root


## The grind path node for a rail / ledge edge (see the class comment).
static func make_rail(p: Dictionary, pts: PackedVector3Array, spot_id: StringName, rail_id: String) -> Path3D:
	var node: Path3D = null
	for path in RAIL_SCRIPTS:
		if ResourceLoader.exists(path):
			var script := load(path) as Script
			if script != null and script.can_instantiate():
				var made: Variant = script.new()
				if made is Path3D:
					node = made
					node.set_meta(&"rail_class", path)
					break
				elif made is Node:
					(made as Node).free()
	if node == null:
		node = Path3D.new()
		node.set_meta(&"rail_class", "Path3D")
	node.name = "GrindRail_" + rail_id
	if &"build_visual" in node:
		node.set(&"build_visual", false)       # the tube and posts are built here
	var curve := Curve3D.new()
	for pt in pts:
		curve.add_point(pt)
	node.curve = curve
	node.add_to_group(RAIL_GROUP)
	var props := {
		&"rail_id": StringName(rail_id), &"spot_id": spot_id,
		&"material_type": p.get("material_type", &"stainless"),
		&"kind": p.get("rail_kind", &"flat"), &"difficulty_tier": int(p.get("tier", 1)),
	}
	for key: StringName in props:
		if key in node:
			node.set(key, props[key])
		else:
			node.set_meta(key, props[key])
	return node


## Side profile of a solid as (s, y) points, counter-clockwise, s = distance
## along the riding direction from the entry edge.
static func profile(kind: String, size: Vector3) -> PackedVector2Array:
	var length := size.z
	var h := size.y
	var pts := PackedVector2Array()
	match kind:
		"kicker":
			# Circular transition from flat to the lip; vertical back.
			var radius := (length * length + h * h) / (2.0 * h)
			pts.append(Vector2(0.0, 0.0))
			pts.append(Vector2(length, 0.0))
			for i in range(10, 0, -1):
				var s := length * float(i) / 10.0
				pts.append(Vector2(s, radius - sqrt(maxf(radius * radius - s * s, 0.0))))
		"quarter":
			# Transition to near-vertical, then a deck.
			var deck := 0.9
			var run := length - deck
			var radius := maxf(h, run)
			pts.append(Vector2(0.0, 0.0))
			pts.append(Vector2(length, 0.0))
			pts.append(Vector2(length, h))
			pts.append(Vector2(run, h))
			for i in range(11, 0, -1):
				var a := (PI * 0.5) * float(i) / 12.0
				pts.append(Vector2(run - radius * (1.0 - sin(a)) * (run / radius), radius * (1.0 - cos(a)) * (h / radius)))
		"landing":
			# Short up-face, a deck, then the long down slope.
			pts.append(Vector2(0.0, 0.0))
			pts.append(Vector2(length, 0.0))
			pts.append(Vector2(2.0, h))
			pts.append(Vector2(0.6, h))
		_:
			pts.append(Vector2(0.0, 0.0))
			pts.append(Vector2(length, 0.0))
			pts.append(Vector2(length, h))
			pts.append(Vector2(0.0, h))
	return pts


## Extrudes a counter-clockwise (s, y) profile `width` wide into triangles
## (clockwise front faces) with flat normals. The piece is centred: s runs
## from +length/2 (entry) to -length/2 along local Z.
static func extrude(prof: PackedVector2Array, width: float, faces: PackedVector3Array, normals: PackedVector3Array) -> void:
	var length := 0.0
	for p in prof:
		length = maxf(length, p.x)
	var hw := width * 0.5
	var n := prof.size()
	for i in n:
		var a := prof[i]
		var b := prof[(i + 1) % n]
		if a.is_equal_approx(b):
			continue
		var d := b - a
		# Outward normal of a CCW polygon edge in (s, y); s maps to -z.
		var out := Vector3(0.0, -d.x, -d.y).normalized()
		var a0 := Vector3(-hw, a.y, length * 0.5 - a.x)
		var a1 := Vector3(hw, a.y, length * 0.5 - a.x)
		var b0 := Vector3(-hw, b.y, length * 0.5 - b.x)
		var b1 := Vector3(hw, b.y, length * 0.5 - b.x)
		_tri(faces, normals, a0, b0, b1, out)
		_tri(faces, normals, a0, b1, a1, out)
	var tris := Geometry2D.triangulate_polygon(prof)
	for side: float in [-1.0, 1.0]:
		var out := Vector3(side, 0.0, 0.0)
		var i := 0
		while i + 2 < tris.size():
			var v := []
			for k in 3:
				var p := prof[tris[i + k]]
				v.append(Vector3(side * hw, p.y, length * 0.5 - p.x))
			_tri(faces, normals, v[0], v[1], v[2], out)
			i += 3


# Appends the triangle wound clockwise as seen from `out` (Godot's front face).
static func _tri(faces: PackedVector3Array, normals: PackedVector3Array, a: Vector3, b: Vector3, c: Vector3, out: Vector3) -> void:
	if (c - a).cross(b - a).dot(out) < 0.0:
		var t := b
		b = c
		c = t
	faces.append(a)
	faces.append(b)
	faces.append(c)
	for k in 3:
		normals.append(out)


static func _mesh_from(faces: PackedVector3Array, normals: PackedVector3Array) -> ArrayMesh:
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = faces
	arrays[Mesh.ARRAY_NORMAL] = normals
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


static func _build_rail_geometry(parent: Node3D, body: StaticBody3D, pts: PackedVector3Array, colour: Color) -> void:
	for i in pts.size() - 1:
		_segment_box(parent, body, pts[i], pts[i + 1], 0.07, colour)
	# Posts: both ends and every kink.
	for i in pts.size():
		var at := pts[i]
		if i == 0:
			at = pts[0].move_toward(pts[1], 0.15)
		elif i == pts.size() - 1:
			at = pts[i].move_toward(pts[i - 1], 0.15)
		_segment_box(parent, body, Vector3(at.x, 0.0, at.z), Vector3(at.x, at.y - 0.02, at.z), 0.05, colour.darkened(0.25))
		_segment_box(parent, null, Vector3(at.x - 0.18, 0.01, at.z), Vector3(at.x + 0.18, 0.01, at.z), 0.05, colour.darkened(0.4))


# A square bar from `a` to `b`; with `body` also a BoxShape3D.
static func _segment_box(parent: Node3D, body: StaticBody3D, a: Vector3, b: Vector3, thickness: float, colour: Color) -> void:
	var d := b - a
	var length := d.length()
	if length < 0.001:
		return
	var up := Vector3.UP if absf(d.normalized().dot(Vector3.UP)) < 0.95 else Vector3.RIGHT
	var xf := Transform3D(Basis.looking_at(d / length, up), (a + b) * 0.5)
	var mesh := BoxMesh.new()
	mesh.size = Vector3(thickness, thickness, length)
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.transform = xf
	mi.material_override = _material(colour, 0.35, 0.7)
	parent.add_child(mi)
	if body != null:
		var shape := BoxShape3D.new()
		shape.size = mesh.size
		var col := CollisionShape3D.new()
		col.shape = shape
		col.transform = xf
		body.add_child(col)


static func _material(colour: Color, roughness: float, metallic := 0.0) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = colour
	mat.roughness = roughness
	mat.metallic = metallic
	return mat


## Replaces every material under `node` with a see-through tint (the ghost).
static func tint(node: Node, colour: Color) -> void:
	for child in node.find_children("*", "MeshInstance3D", true, false):
		var mat := StandardMaterial3D.new()
		mat.albedo_color = colour
		mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		mat.cull_mode = BaseMaterial3D.CULL_DISABLED
		(child as MeshInstance3D).material_override = mat
		(child as MeshInstance3D).cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

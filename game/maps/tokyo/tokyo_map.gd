class_name TokyoMap
extends MapSession
## The user's Tokyo scene as a playable map, assembled at load from the files
## scripts/models/install_user_models.sh puts in res://assets/models/maps/tokyo/.
##
## extended = true   original scene in the middle of a ~1.1 x 1.2 km street grid:
##                   every building is ONE mesh resource placed many times
##                   (tokyo_parts.glb + tokyo_layout.json), roads continue with
##                   repeated slices of the original markings
## extended = false  the original 175 x 135 m scene only (tokyo_visual.glb,
##                   merged by material into 10 chunks)
##
## All data is in the scene's own units; `world_scale` (default from the data,
## 2.0: the source roads have 1.5 m lanes) is applied to visuals and collision.
##
## Collision, one StaticBody3D per surface type (meta `surface`):
##   Ground_s<id>   triangle meshes of every rideable face of the original scene
##   ExtGround_s<id> road markings of the extension roads
##   Asphalt        one box under everything (DryAsphalt)
##   Footpaths      one box per new block (PumpTarmac = smooth paving)
##   Solids         boxes: buildings, piers, poles, railings, tree trunks
##   Bounds         invisible walls around the playable area
##
## Missing files -> a flat asphalt pad and an on-screen note; never a crash.

const ASSET_DIR := "res://assets/models/maps/tokyo"
const SURFACE_ASPHALT := 0
const SURFACE_PAVING := 3

@export var extended := true
## 0 = take it from the data (recommended_world_scale / layout world_scale).
@export var world_scale := 0.0
@export var environment_preset := "day"
## Full-detail buildings are drawn up to this distance (world metres); beyond
## it only the flat-colour box stand-ins remain.
@export var building_range := 380.0
@export var tree_range := 260.0
@export var marking_range := 420.0
@export var spawn_index := 0

## Parsed tokyo_map.json / tokyo_layout.json (empty when not installed).
var map_data := {}
var layout := {}
## Numbers for tests and the performance report.
var build_stats := {}

var _scale := 2.0
var _visual: Node3D
var _meshes := {}            # node name -> Mesh (from tokyo_parts.glb)


func _build_world() -> void:
	var t0 := Time.get_ticks_msec()
	map_data = _read_json(ASSET_DIR + "/tokyo_map.json")
	var have_centre := not map_data.is_empty() and ResourceLoader.exists(ASSET_DIR + "/tokyo_collision.glb")
	var have_ext := have_centre and ResourceLoader.exists(ASSET_DIR + "/tokyo_parts.glb") \
			and ResourceLoader.exists(ASSET_DIR + "/tokyo_ext_collision.glb")
	if have_ext:
		layout = _read_json(ASSET_DIR + "/tokyo_layout.json")
		have_ext = not layout.is_empty() and not _read_json(ASSET_DIR + "/tokyo_parts.json").is_empty()
	var mode := "fallback"
	if extended and have_ext:
		mode = "extended"
	elif have_centre and ResourceLoader.exists(ASSET_DIR + "/tokyo_visual.glb"):
		mode = "centre"
	elif have_ext:
		mode = "extended"
	_scale = world_scale
	if _scale <= 0.0:
		_scale = float(layout.get("world_scale", map_data.get("recommended_world_scale", 2.0)))
	build_stats = {"mode": mode, "world_scale": _scale}

	if mode == "fallback":
		asset_note = "Tokyo assets are not installed (scripts/models/process_user_models.sh tokyo, then install_user_models.sh). Showing an empty pad."
		build_environment(environment_preset)
		_build_fallback()
		return
	if extended and mode != "extended":
		asset_note = "Extended Tokyo files are missing; showing the original scene only."

	var far := building_range if mode == "extended" else 400.0
	build_environment(environment_preset, 1.15 / maxf(far, 100.0), 120.0)
	_visual = Node3D.new()
	_visual.name = "Visual"
	_visual.scale = Vector3.ONE * _scale
	world.add_child(_visual)

	if mode == "extended":
		_build_extended_visual()
	else:
		var scene := (load(ASSET_DIR + "/tokyo_visual.glb") as PackedScene).instantiate()
		scene.name = "Centre"
		_visual.add_child(scene)
	_build_collision(mode == "extended")
	build_stats["build_ms"] = Time.get_ticks_msec() - t0


func _pick_spawn() -> Transform3D:
	var spawns: Array = layout.get("spawns", map_data.get("spawns", []))
	if spawns.is_empty():
		return Transform3D(Basis.IDENTITY, Vector3.ZERO)
	var s: Dictionary = spawns[clampi(spawn_index, 0, spawns.size() - 1)]
	var p: Array = s.position
	var h: Array = s.heading
	var pos := Vector3(p[0], p[1], p[2]) * _scale
	var heading := Vector3(h[0], 0.0, h[2]).normalized()
	return Transform3D(Basis.looking_at(heading, Vector3.UP), pos)


## Spawn transforms on the ground (world metres), in data order.
func get_spawn_points() -> Array[Transform3D]:
	var out: Array[Transform3D] = []
	for s: Dictionary in layout.get("spawns", map_data.get("spawns", [])):
		var p: Array = s.position
		var h: Array = s.heading
		out.append(Transform3D(Basis.looking_at(Vector3(h[0], 0.0, h[2]).normalized(), Vector3.UP),
				Vector3(p[0], p[1], p[2]) * _scale))
	return out


## Playable rectangle in world metres: Rect2(x, z, width, depth).
func get_playable_rect() -> Rect2:
	var lo: Array = layout.get("world_min", [])
	var hi: Array = layout.get("world_max", [])
	if lo.is_empty() or build_stats.get("mode", "") != "extended":
		var bmin: Array = map_data.get("bounds_min", [-100.0, 0.0, -100.0])
		var bmax: Array = map_data.get("bounds_max", [100.0, 0.0, 100.0])
		lo = [bmin[0], bmin[2]]
		hi = [bmax[0], bmax[2]]
	return Rect2(lo[0] * _scale, lo[1] * _scale, (hi[0] - lo[0]) * _scale, (hi[1] - lo[1]) * _scale)


# ----------------------------------------------------------------- visual ---

func _build_extended_visual() -> void:
	var parts_doc := _read_json(ASSET_DIR + "/tokyo_parts.json")
	var lib := (load(ASSET_DIR + "/tokyo_parts.glb") as PackedScene).instantiate()
	_collect_meshes(lib)
	lib.free()
	var kerb: float = layout.get("kerb_height", 0.085)
	var range_end := building_range
	var instances := 0
	var tris := 0

	# Original scene, in place.
	var centre := Node3D.new()
	centre.name = "Centre"
	_visual.add_child(centre)
	for key: String in parts_doc.get("centre", {}):
		_add_mesh(centre, key, Transform3D.IDENTITY, 0.0)
	var by_id := {}
	for b: Dictionary in parts_doc.get("buildings", []):
		by_id[int(b.id)] = b
	for c: Dictionary in layout.get("centre_buildings", []):
		_add_mesh(centre, c.node, Transform3D(Basis.IDENTITY, Vector3(c.x, c.y, c.z)), range_end)
		instances += 1

	# New blocks.
	var ext := Node3D.new()
	ext.name = "Extension"
	_visual.add_child(ext)
	var far_xf: Array[Transform3D] = []
	var far_col: Array[Color] = []
	for inst: Dictionary in layout.get("buildings", []):
		var basis := Basis(Vector3.UP, deg_to_rad(float(inst.yaw)))
		var origin := Vector3(inst.x, kerb, inst.z)
		_add_mesh(ext, inst.node, Transform3D(basis, origin), range_end)
		instances += 1
		var b: Dictionary = by_id.get(int(inst.building), {})
		if not b.is_empty():
			tris += int(b.tris)
			var size: Array = b.size
			var h: float = b.height
			# Stand-in box, slightly inside the facade so it only shows when
			# the real mesh is beyond its visibility range.
			var sx := maxf(float(size[0]) - 0.7, 0.5)
			var sz := maxf(float(size[1]) - 0.7, 0.5)
			var sy := maxf(h - 0.4, 0.5)
			far_xf.append(Transform3D(basis * Basis.from_scale(Vector3(sx, sy, sz)), origin + Vector3(0.0, sy * 0.5, 0.0)))
			var rgb: Array = b.get("mean_rgb", [0.2, 0.22, 0.25])
			far_col.append(Color(rgb[0], rgb[1], rgb[2]))
	if not far_xf.is_empty():
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.mesh = BoxMesh.new()
		mm.instance_count = far_xf.size()
		for i in far_xf.size():
			mm.set_instance_transform(i, far_xf[i])
			mm.set_instance_color(i, far_col[i])
		var mat := StandardMaterial3D.new()
		mat.vertex_color_use_as_albedo = true
		mat.roughness = 0.6
		mat.metallic = 0.2
		var mmi := MultiMeshInstance3D.new()
		mmi.name = "FarBuildings"
		mmi.multimesh = mm
		mmi.material_override = mat
		mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		ext.add_child(mmi)

	# Trees and road-marking modules: MultiMeshes binned so they cull.
	var tree_bins := {}
	for t: Dictionary in layout.get("trees", []):
		var key := "%s|%d" % [t.node, int(t.block)]
		if not tree_bins.has(key):
			tree_bins[key] = []
		tree_bins[key].append(Transform3D(Basis(Vector3.UP, deg_to_rad(float(t.yaw))), Vector3(t.x, kerb, t.z)))
	_add_multimeshes(ext, tree_bins, tree_range, true)
	var mod_bins := {}
	const BIN := 150.0
	for p: Dictionary in layout.get("module_placements", []):
		var key := "%s|%d_%d" % [p.node, floori(float(p.x) / BIN), floori(float(p.z) / BIN)]
		if not mod_bins.has(key):
			mod_bins[key] = []
		mod_bins[key].append(Transform3D(Basis.from_scale(Vector3(p.sx, 1.0, p.sz)), Vector3(p.x, 0.0, p.z)))
	_add_multimeshes(ext, mod_bins, marking_range, false)

	# Footpath slabs (one mesh per paving material) and the asphalt around the centre tile.
	var materials: Dictionary = parts_doc.get("materials", {})
	var slabs := {}
	for b: Dictionary in layout.get("blocks", []):
		var m: String = b.material
		if not slabs.has(m):
			slabs[m] = SurfaceTool.new()
			(slabs[m] as SurfaceTool).begin(Mesh.PRIMITIVE_TRIANGLES)
		var r: Array = b.rect
		_slab(slabs[m], r[0], r[1], r[2], r[3], kerb, float((materials.get(m, {}) as Dictionary).get("uv_per_m", 0.3)))
	for m: String in slabs:
		_commit(ext, slabs[m], "Slabs_" + m.replace(" ", ""), _carrier_material(materials, m))
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var density := float((materials.get("Asphalt", {}) as Dictionary).get("uv_per_m", 0.13))
	for r: Array in layout.get("asphalt_rects", []):
		_quad_up(st, r[0], r[1], r[2], r[3], 0.0, density)
	_commit(ext, st, "Asphalt", _carrier_material(materials, "Asphalt"))

	build_stats["building_instances"] = instances
	build_stats["unique_meshes"] = _meshes.size()
	build_stats["extension_building_tris"] = tris
	build_stats["multimeshes"] = tree_bins.size() + mod_bins.size() + 1
	_meshes.clear()


func _collect_meshes(node: Node) -> void:
	if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
		_meshes[String(node.name)] = (node as MeshInstance3D).mesh
	for child in node.get_children():
		_collect_meshes(child)


func _add_mesh(parent: Node3D, mesh_name: String, xf: Transform3D, range_end: float) -> MeshInstance3D:
	var mesh := _meshes.get(mesh_name) as Mesh
	if mesh == null:
		return null
	var mi := MeshInstance3D.new()
	mi.name = mesh_name
	mi.mesh = mesh
	mi.transform = xf
	if range_end > 0.0:
		mi.visibility_range_end = range_end
		mi.visibility_range_end_margin = 20.0
	parent.add_child(mi, true)
	return mi


func _add_multimeshes(parent: Node3D, bins: Dictionary, range_end: float, shadows: bool) -> void:
	for key: String in bins:
		var mesh := _meshes.get(key.get_slice("|", 0)) as Mesh
		if mesh == null:
			continue
		var list: Array = bins[key]
		# Centre the node on its instances so visibility range and culling
		# use a sensible origin.
		var mid := Vector3.ZERO
		for xf: Transform3D in list:
			mid += xf.origin
		mid /= list.size()
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = mesh
		mm.instance_count = list.size()
		for i in list.size():
			var xf: Transform3D = list[i]
			xf.origin -= mid
			mm.set_instance_transform(i, xf)
		var mmi := MultiMeshInstance3D.new()
		mmi.name = "MM_" + key.replace("|", "_")
		mmi.multimesh = mm
		mmi.position = mid
		mmi.visibility_range_end = range_end
		mmi.visibility_range_end_margin = 20.0
		if not shadows:
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		parent.add_child(mmi)


func _carrier_material(materials: Dictionary, mat_name: String) -> Material:
	var node: String = (materials.get(mat_name, {}) as Dictionary).get("node", "")
	var mesh := _meshes.get(node) as Mesh
	if mesh != null and mesh.get_surface_count() > 0:
		return mesh.surface_get_material(0)
	var fallback := StandardMaterial3D.new()
	fallback.albedo_color = Color(0.2, 0.2, 0.22) if mat_name == "Asphalt" else Color(0.55, 0.53, 0.5)
	fallback.roughness = 0.9
	return fallback


func _commit(parent: Node3D, st: SurfaceTool, node_name: String, mat: Material) -> void:
	st.generate_tangents()
	var mi := MeshInstance3D.new()
	mi.name = node_name
	mi.mesh = st.commit()
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	parent.add_child(mi)


func _quad_up(st: SurfaceTool, x0: float, z0: float, x1: float, z1: float, y: float, density: float) -> void:
	var pts: Array[Vector3] = [Vector3(x0, y, z0), Vector3(x1, y, z0), Vector3(x1, y, z1), Vector3(x0, y, z1)]
	for i: int in [0, 1, 2, 0, 2, 3]:
		st.set_normal(Vector3.UP)
		st.set_uv(Vector2(pts[i].x, pts[i].z) * density)
		st.add_vertex(pts[i])


func _slab(st: SurfaceTool, x0: float, z0: float, x1: float, z1: float, h: float, density: float) -> void:
	_quad_up(st, x0, z0, x1, z1, h, density)
	# Kerb faces (clockwise seen from outside).
	var ring: Array[Vector3] = [Vector3(x0, 0, z0), Vector3(x1, 0, z0), Vector3(x1, 0, z1), Vector3(x0, 0, z1)]
	var normals: Array[Vector3] = [Vector3(0, 0, -1), Vector3(1, 0, 0), Vector3(0, 0, 1), Vector3(-1, 0, 0)]
	for e in 4:
		var a := ring[e]
		var b := ring[(e + 1) % 4]
		var quad: Array[Vector3] = [a + Vector3.UP * h, b + Vector3.UP * h, b, a]
		for i: int in [0, 1, 2, 0, 2, 3]:
			st.set_normal(normals[e])
			st.set_uv(Vector2(quad[i].x + quad[i].z, quad[i].y) * density)
			st.add_vertex(quad[i])


# -------------------------------------------------------------- collision ---

func _build_collision(with_extension: bool) -> void:
	var s := _scale
	var shapes := 0
	var faces_total := 0
	faces_total += _trimesh_bodies(ASSET_DIR + "/tokyo_collision.glb", "Ground")
	if with_extension:
		faces_total += _trimesh_bodies(ASSET_DIR + "/tokyo_ext_collision.glb", "ExtGround")

	var rect := get_playable_rect()
	var centre := rect.get_center()
	var asphalt := new_static_body("Asphalt", SURFACE_ASPHALT)
	add_box_shape(asphalt, Vector3(centre.x, -5.0, centre.y), Vector3(rect.size.x + 40.0, 10.0, rect.size.y + 40.0))

	var solids := new_static_body("Solids", int(map_data.get("solid_surface", 0)))
	var boxes: Array = map_data.get("solid_boxes", [])
	if with_extension:
		boxes = boxes + (layout.get("solid_boxes", []) as Array)
	for b: Array in boxes:
		var h := float(b[4]) + 0.25
		add_box_shape(solids, Vector3(b[0] * s, (h * 0.5 - 0.25) * s, b[1] * s), Vector3(b[2] * s, h * s, b[3] * s))
		shapes += 1

	if with_extension:
		var kerb: float = layout.get("kerb_height", 0.085)
		var paths := new_static_body("Footpaths", SURFACE_PAVING)
		for b: Dictionary in layout.get("blocks", []):
			var r: Array = b.rect
			add_box_shape(paths, Vector3((r[0] + r[2]) * 0.5 * s, (kerb - 1.0) * 0.5 * s, (r[1] + r[3]) * 0.5 * s),
					Vector3((r[2] - r[0]) * s, (kerb + 1.0) * s, (r[3] - r[1]) * s))
			shapes += 1

	var bounds := new_static_body("Bounds", SURFACE_ASPHALT)
	const WALL_H := 60.0
	const WALL_T := 4.0
	add_box_shape(bounds, Vector3(rect.position.x - WALL_T * 0.5, WALL_H * 0.5, centre.y), Vector3(WALL_T, WALL_H, rect.size.y + 2.0 * WALL_T))
	add_box_shape(bounds, Vector3(rect.end.x + WALL_T * 0.5, WALL_H * 0.5, centre.y), Vector3(WALL_T, WALL_H, rect.size.y + 2.0 * WALL_T))
	add_box_shape(bounds, Vector3(centre.x, WALL_H * 0.5, rect.position.y - WALL_T * 0.5), Vector3(rect.size.x + 2.0 * WALL_T, WALL_H, WALL_T))
	add_box_shape(bounds, Vector3(centre.x, WALL_H * 0.5, rect.end.y + WALL_T * 0.5), Vector3(rect.size.x + 2.0 * WALL_T, WALL_H, WALL_T))
	build_stats["collision_boxes"] = shapes
	build_stats["collision_triangles"] = faces_total


## One StaticBody3D per mesh of a collision .glb; the surface id is read from
## the node name (`ground_s<id>_<name>`). Returns the triangle count.
func _trimesh_bodies(path: String, prefix: String) -> int:
	var packed := load(path) as PackedScene
	if packed == null:
		return 0
	var scene := packed.instantiate()
	var found: Array[MeshInstance3D] = []
	_find_mesh_instances(scene, found)
	var tris := 0
	for mi in found:
		var node_name := String(mi.name)
		var surface := SURFACE_ASPHALT
		var at := node_name.find("_s")
		if at >= 0:
			surface = node_name.substr(at + 2).to_int()
		var faces := mi.mesh.get_faces()
		var xf := mi.transform
		for i in faces.size():
			faces[i] = (xf * faces[i]) * _scale
		tris += faces.size() / 3
		var body := new_static_body("%s_s%d" % [prefix, surface], surface)
		add_trimesh_shape(body, faces)
	scene.free()
	return tris


func _find_mesh_instances(node: Node, out: Array[MeshInstance3D]) -> void:
	if node is MeshInstance3D and (node as MeshInstance3D).mesh != null:
		out.append(node)
	for child in node.get_children():
		_find_mesh_instances(child, out)


func _build_fallback() -> void:
	var body := new_static_body("Asphalt", SURFACE_ASPHALT)
	add_box_shape(body, Vector3(0.0, -0.5, 0.0), Vector3(600.0, 1.0, 600.0))
	var mesh := PlaneMesh.new()
	mesh.size = Vector2(600.0, 600.0)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.22, 0.22, 0.24)
	mat.roughness = 0.9
	var mi := MeshInstance3D.new()
	mi.name = "Pad"
	mi.mesh = mesh
	mi.material_override = mat
	world.add_child(mi)


static func _read_json(path: String) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed if parsed is Dictionary else {}

class_name VenueBuilder
extends RefCounted
## Base of the three venues. A venue is a self-contained builder:
##
##   var info := PumpTrack.new().build(parent, origin)
##
## adds one Node3D ("Venue_<id>") under `parent` at `origin` (parent space;
## keep it level: yaw + translation) holding the visuals and the colliders
## (meta `surface`), and returns the VenueInfo in the parent's space.

const SURFACE_NAMES: PackedStringArray = ["dry_asphalt", "wet_asphalt", "paint_metal", "pump_tarmac",
		"hardpack", "gravel", "mud", "sand", "grass", "wood"]
const TIER_NAMES: PackedStringArray = ["", "DIY hub 1 kW", "Light e-moto 6 kW", "E-moto 20 kW", "Apex 60 kW"]

var builder: TrackBuilder


func venue_id() -> StringName:
	return &"venue"


func venue_title() -> String:
	return "Venue"


func build(parent: Node3D, origin := Transform3D.IDENTITY) -> VenueInfo:
	var t0 := Time.get_ticks_usec()
	var root := Node3D.new()
	root.name = "Venue_%s" % venue_id()
	root.transform = origin
	parent.add_child(root)
	builder = TrackBuilder.new(root)
	var info := VenueInfo.new()
	info.id = venue_id()
	info.title = venue_title()
	info.root = root
	_build(info)
	builder.finish()
	info.marshal_posts = builder.marshal_posts
	info.spectator_zones = builder.spectator_zones
	var own_stats := info.stats
	info.stats = builder.stats.duplicate()
	info.stats.merge(own_stats, true)
	var total := 0
	for s in 10:
		total += builder.tris_by_surface[s]
	for s in 10:
		if builder.tris_by_surface[s] > 0:
			info.surface_summary[SURFACE_NAMES[s]] = float(builder.tris_by_surface[s]) / maxf(total, 1)
	info.stats["tris_by_surface"] = builder.tris_by_surface
	if info.layouts.has(info.default_layout):
		var l := info.layout()
		info.timing_gates = l.gates
		if info.spawn_points.is_empty():
			info.spawn_points.append(l.spawn)
	info.apply_transform(origin)
	info.build_ms = (Time.get_ticks_usec() - t0) / 1000.0
	info.stats["build_ms"] = info.build_ms
	return info


## Override: build everything in venue-local space through `builder`.
func _build(_info: VenueInfo) -> void:
	pass


# ------------------------------------------------------- layout helpers ---

## Layout whose line follows `rb` at lateral offset 0 (or `offset_fn(s) -> u`).
## `gate_s`: arc lengths of [start, sector 1 end, sector 2 end, ...].
func make_layout(layout_id: StringName, title: String, path: TrackPath, height_fn: Callable, half_width_fn: Callable,
		gate_s: PackedFloat32Array, gate_width: float, trap_s := -1.0, line_step := 1.0, spawn_back := 6.0) -> VenueInfo.Layout:
	var l := VenueInfo.Layout.new()
	l.id = layout_id
	l.title = title
	l.closed = path.closed
	l.length = path.length
	var count := int(round(path.length / line_step))
	l.line_step = path.length / count
	var points := count if path.closed else count + 1
	for i in points:
		var s := i * l.line_step
		var p := path.point(s)
		p.y = height_fn.call(s, 0.0)
		l.line.append(p)
		l.half_width.append(half_width_fn.call(s))
	for i in gate_s.size():
		l.gates.append(_gate(path, height_fn, gate_s[i], gate_width, &"start" if i == 0 else &"sector",
				"Start / finish" if i == 0 else "Sector %d" % i))
	if trap_s >= 0.0:
		l.speed_trap = _gate(path, height_fn, trap_s, gate_width, &"trap", "Speed trap")
	var s_spawn := gate_s[0] - spawn_back if gate_s.size() > 0 else 0.0
	l.spawn = spawn_at(path, height_fn, s_spawn, 0.0)
	return l


func _gate(path: TrackPath, height_fn: Callable, s: float, width: float, kind: StringName, gate_name: String) -> VenueInfo.Gate:
	var g := VenueInfo.Gate.new()
	g.transform = path.frame(s)
	g.transform.origin.y = height_fn.call(s, 0.0)
	g.width = width
	g.kind = kind
	g.name = gate_name
	g.s = path.wrap_s(s)
	return g


## Upright transform on the surface at (s, u), facing along the track. The
## origin is ON the surface: add the bike's com_height when spawning.
func spawn_at(path: TrackPath, height_fn: Callable, s: float, lateral: float) -> Transform3D:
	var xf := path.frame(s, lateral)
	xf.origin.y = height_fn.call(s, lateral)
	return xf


## Medal targets from a reference (scripted rider) lap per tier.
static func medals_from(reference: Dictionary, gold := 0.97, silver := 1.08, bronze := 1.25) -> Dictionary:
	var out := {}
	for tier: int in reference:
		var t: float = reference[tier]
		out[tier] = [snappedf(t * gold, 0.1), snappedf(t * silver, 0.1), snappedf(t * bronze, 0.1)]
	return out


## A free-standing JumpKit jump (not part of a ribbon): one StaticBody3D under
## the venue root, counted in the build stats. `xform`: venue-local, riding
## direction -Z, origin at the foot of the take-off on the ground.
func add_jump(jump_name: String, xform: Transform3D, jump_spec: Dictionary) -> StaticBody3D:
	var surface := int(JumpKit.spec(jump_spec).surface)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = builder.palette[surface]
	mat.roughness = 0.9
	var body := JumpKit.build(builder.root, jump_name, xform, jump_spec, mat)
	var tris := ((body.get_node(^"Collision") as CollisionShape3D).shape as ConcavePolygonShape3D).get_faces().size() / 3
	builder.stats.colliders += 1
	builder.stats.collision_tris += tris
	builder.stats.tris += tris
	builder.stats.meshes += 1
	builder.tris_by_surface[surface] += tris
	return body


## A flat rectangular slab of `surface` (run-up lane, apron): `xform` origin at
## the middle of its near edge, top face at the origin's height, running
## `length` m along -Z, `width` wide. One two-triangle collider.
func add_pad(pad_name: String, xform: Transform3D, length: float, width: float, surface: int) -> void:
	var hw := width * 0.5
	var a := xform * Vector3(-hw, 0.0, 0.0)
	var b := xform * Vector3(hw, 0.0, 0.0)
	var c := xform * Vector3(hw, 0.0, -length)
	var d := xform * Vector3(-hw, 0.0, -length)
	var faces := PackedVector3Array([a, d, c, a, c, b])      # clockwise seen from above = front
	var normals := PackedVector3Array()
	normals.resize(6)
	normals.fill(xform.basis.y)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = faces
	arrays[Mesh.ARRAY_NORMAL] = normals
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = builder.palette[surface]
	mat.roughness = 0.9
	mesh.surface_set_material(0, mat)
	var body := StaticBody3D.new()
	body.name = pad_name
	body.collision_layer = JumpKit.LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", surface)
	var mi := MeshInstance3D.new()
	mi.name = "Mesh"
	mi.mesh = mesh
	body.add_child(mi)
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = false
	shape.set_faces(faces)
	var cs := CollisionShape3D.new()
	cs.name = "Collision"
	cs.shape = shape
	body.add_child(cs)
	builder.root.add_child(body)
	builder.stats.colliders += 1
	builder.stats.collision_tris += 2
	builder.stats.tris += 2
	builder.stats.meshes += 1
	builder.tris_by_surface[surface] += 2


## Feature-table row of a free-standing jump built with add_jump().
static func jump_row(feature_name: String, xform: Transform3D, jump_spec: Dictionary, runup: float) -> Dictionary:
	var a := JumpKit.anchors(xform, jump_spec, runup)
	var pr := JumpKit.profile(jump_spec)
	var v: float = JumpKit.spec(jump_spec).design_speed
	var hit := JumpKit.predict(jump_spec, v)
	return {"name": feature_name, "kind": &"jump_box", "free_standing": true, "position": a.lip, "run_start": a.run_start, "landing": a.landing_mid,
			"heading": a.heading, "height": float(pr.lip_h), "length": float(pr.x_end), "lip_deg": float(pr.lip_angle_deg), "lip_h": float(pr.lip_h),
			"gap": float(pr.x_knuckle) - float(pr.x_lip), "land_deg": float(pr.landing_angle_deg), "v_design": v,
			"v_approach": sqrt(v * v + 2.0 * JumpKit.G * float(pr.lip_h)), "air_s": hit.air_time,
			"impact_angle_to_slope_deg": hit.impact_angle_to_slope_deg, "zone": hit.zone, "spec": JumpKit.spec(jump_spec)}


func feature_row(feature_name: String, prof: TrackProfile, s0: float, pos: Vector3, extra := {}) -> Dictionary:
	var row := {"name": feature_name, "kind": prof.kind, "s": s0, "length": prof.length, "position": pos,
			"height": prof.max_height(), "s_lip": s0 + float(prof.marks.get("lip", 0.0))}
	if prof.marks.has("clear"):
		row["s_clear"] = s0 + float(prof.marks.clear)
		row["s_land_end"] = s0 + float(prof.marks.get("land_end", float(prof.marks.clear) + 6.0))
	row.merge(prof.jump)
	row.merge(extra, true)
	return row

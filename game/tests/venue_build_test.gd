extends SceneTree
## Venue construction checks (headless, no physics ticks):
##   godot --headless --path game -s res://tests/venue_build_test.gd
##
## Every venue: collider count, `surface` meta on every collider, one-sided
## trimeshes, no degenerate triangles, triangle budgets, everything inside the
## reported bounds, gate order and orientation, spawn before the start line,
## the surfaces the design promises, deterministic build (two builds hash the
## same), embedding at a transform, and the build time.

## visual tris, collision tris, colliders, build ms (mini PC, debug build).
const BUDGET := {
	&"pump_track": [45000, 45000, 60, 1500.0],
	&"race_circuit": [150000, 120000, 120, 6000.0],
	&"mx_track": [130000, 120000, 80, 4000.0],
}
## Longest longitudinal collision segment allowed on the riding surface (m).
const STATION := {&"pump_track": 0.25, &"race_circuit": 1.0, &"mx_track": 0.5}
const NEEDS := {
	&"pump_track": [TrackBuilder.PUMP, TrackBuilder.HARDPACK, TrackBuilder.GRASS],
	&"race_circuit": [TrackBuilder.ASPHALT, TrackBuilder.PAINT, TrackBuilder.HARDPACK, TrackBuilder.GRAVEL, TrackBuilder.GRASS],
	&"mx_track": [TrackBuilder.HARDPACK, TrackBuilder.MUD, TrackBuilder.SAND, TrackBuilder.GRASS],
}
const LENGTH := {
	"pump_track/main": [120.0, 200.0], "pump_track/transfer": [40.0, 90.0],
	"race_circuit/main": [1600.0, 2400.0], "race_circuit/supermoto": [1200.0, 1719.0],
	"mx_track/main": [1000.0, 1400.0],
}

var t := NetTestUtil.new()


func _init() -> void:
	for id: StringName in Venues.IDS:
		_venue(id)
	_embedding()
	_jumps()
	_jump_kit()
	_maps()
	t.finish(self, "venue_build_test")


func _build(id: StringName, origin := Transform3D.IDENTITY) -> VenueInfo:
	var holder := Node3D.new()
	root.add_child(holder)
	var info := Venues.create(id).build(holder, origin)
	info.set_meta(&"holder", holder)
	return info


func _drop(info: VenueInfo) -> void:
	(info.get_meta(&"holder") as Node).free()


## [bodies, concave shapes, faces hash, collision tris, degenerate tris, two-sided shapes, bodies without meta, aabb]
func _scan(info: VenueInfo) -> Dictionary:
	var out := {"bodies": 0, "trimesh": 0, "hash": 0, "tris": 0, "degenerate": 0, "two_sided": 0, "no_meta": 0, "bad_layer": 0,
			"aabb": AABB(), "first": true, "longest_edge": 0.0}
	for node: Node in info.root.find_children("*", "StaticBody3D", true, false):
		var body := node as StaticBody3D
		out.bodies += 1
		if not body.has_meta(&"surface") or typeof(body.get_meta(&"surface")) != TYPE_INT or int(body.get_meta(&"surface")) < 0 or int(body.get_meta(&"surface")) > 9:
			out.no_meta += 1
		if body.collision_layer != 1:
			out.bad_layer += 1
		for child: Node in body.get_children():
			var cs := child as CollisionShape3D
			if cs == null or not (cs.shape is ConcavePolygonShape3D):
				continue
			var shape := cs.shape as ConcavePolygonShape3D
			out.trimesh += 1
			if shape.backface_collision:
				out.two_sided += 1
			var faces := shape.get_faces()
			out.hash = hash([out.hash, hash(faces)])
			var xf := info.root.transform * body.transform * cs.transform
			for i in range(0, faces.size(), 3):
				var a := faces[i]
				var b := faces[i + 1]
				var c := faces[i + 2]
				out.tris += 1
				if (b - a).cross(c - a).length() < 1e-7:
					out.degenerate += 1
				for p: Vector3 in [a, b, c]:
					var w := xf * p
					if out.first:
						out.aabb = AABB(w, Vector3.ZERO)
						out.first = false
					else:
						out.aabb = (out.aabb as AABB).expand(w)
	return out


func _venue(id: StringName) -> void:
	var info := _build(id)
	var scan := _scan(info)
	var st := info.stats
	print("%-13s build %.0f ms | visual tris %d | collision tris %d in %d trimesh colliders (+%d prop bodies) | %d meshes, %d prop instances | bounds %s" % [
			id, info.build_ms, st.tris, scan.tris, scan.trimesh, scan.bodies - scan.trimesh, st.meshes, st.prop_instances, info.bounds])
	var budget: Array = BUDGET[id]

	t.begin("%s: budgets" % id)
	t.check(int(st.tris) <= int(budget[0]), "visual tris %d > %d" % [st.tris, budget[0]])
	t.check(int(scan.tris) <= int(budget[1]), "collision tris %d > %d" % [scan.tris, budget[1]])
	t.check(int(scan.bodies) <= int(budget[2]) and int(scan.bodies) >= 3, "colliders %d (max %d)" % [scan.bodies, budget[2]])
	t.check(info.build_ms <= float(budget[3]), "build %.0f ms > %.0f" % [info.build_ms, budget[3]])
	t.eq(int(scan.tris), int(st.collision_tris), "collision tris reported")
	t.end()

	t.begin("%s: colliders" % id)
	t.eq(scan.no_meta, 0, "colliders without an int `surface` meta 0..9")
	t.eq(scan.bad_layer, 0, "colliders off the world layer")
	t.eq(scan.two_sided, 0, "trimeshes with backface collision")
	t.eq(scan.degenerate, 0, "degenerate collision triangles")
	t.check(float(info.stats.get("station_m", STATION[id])) <= float(STATION[id]) + 1e-6, "station %.2f m" % float(info.stats.get("station_m", 0.0)))
	t.end()

	t.begin("%s: bounds" % id)
	var grown := info.bounds.grow(0.5)
	var box: AABB = scan.aabb
	t.check(grown.encloses(box), "colliders %s outside bounds %s" % [box, info.bounds])
	t.check(info.bounds.size.x < 900.0 and info.bounds.size.z < 900.0, "bounds too big")
	for sp: Transform3D in info.spawn_points:
		t.check(grown.has_point(sp.origin), "spawn %s outside bounds" % sp.origin)
	for zone: PackedVector3Array in info.spectator_zones:
		for p: Vector3 in zone:
			t.check(grown.grow(2.0).has_point(p), "spectator zone point %s outside bounds" % p)
	for m: Transform3D in info.marshal_posts:
		t.check(grown.has_point(m.origin), "marshal post outside bounds")
	t.check(not info.spectator_zones.is_empty(), "no spectator zones")
	t.end()

	t.begin("%s: surfaces" % id)
	var by_surface: Array = st.tris_by_surface
	for sf: int in NEEDS[id]:
		t.check(int(by_surface[sf]) > 0, "no %s triangles" % VenueBuilder.SURFACE_NAMES[sf])
	t.end()

	for key: StringName in info.layouts:
		var l := info.layout(key)
		t.begin("%s/%s: layout" % [id, key])
		var range_m: Array = LENGTH["%s/%s" % [id, key]]
		t.check(l.length >= float(range_m[0]) and l.length <= float(range_m[1]), "length %.1f m outside %s" % [l.length, range_m])
		t.check(l.line.size() >= 8 and l.half_width.size() == l.line.size(), "line / half width sizes")
		var worst := 0.0
		for i in l.line.size() - 1:
			worst = maxf(worst, absf(Vector2(l.line[i + 1].x - l.line[i].x, l.line[i + 1].z - l.line[i].z).length() - l.line_step))
		t.check(worst < 0.25 * l.line_step + 0.05, "line spacing off by %.2f m" % worst)
		if l.closed:
			t.eq(l.gates.size(), 3, "gates")
			var prev := -1.0
			for gi in l.gates.size():
				var g := l.gates[gi]
				t.check(g.s > prev, "gate %d at s=%.1f not after %.1f" % [gi, g.s, prev])
				prev = g.s
				t.eq(g.kind, &"start" if gi == 0 else &"sector", "gate %d kind" % gi)
				var idx := int(round(g.s / l.line_step)) % l.line.size()
				var ahead := l.line[(idx + 2) % l.line.size()] - l.line[idx]
				ahead.y = 0.0
				var fwd := -g.transform.basis.z
				t.check(fwd.dot(ahead.normalized()) > 0.95, "gate %d does not face along the track" % gi)
				t.check(g.transform.origin.distance_to(l.line[idx]) < 1.5, "gate %d is %.2f m from the line" % [gi, g.transform.origin.distance_to(l.line[idx])])
				t.check(g.width >= 2.0 * l.half_width[idx], "gate %d narrower than the track" % gi)
			# sectors of sensible size
			for gi in 3:
				var seg := fposmod(l.gates[(gi + 1) % 3].s - l.gates[gi].s, l.length)
				t.check(seg > 0.12 * l.length, "sector %d is only %.0f m" % [gi + 1, seg])
			# the grid spot is behind the start line and faces it
			var to_gate := l.gates[0].transform.origin - l.spawn.origin
			to_gate.y = 0.0
			t.check(to_gate.length() > 0.5 and to_gate.length() < 40.0, "spawn %.1f m from the start line" % to_gate.length())
			t.check((-l.spawn.basis.z).dot(to_gate.normalized()) > 0.9, "spawn does not face the start line")
			for tier in [1, 2, 3, 4]:
				var m: Array = l.medal_times.get(tier, [])
				t.check(m.size() == 3 and float(m[0]) < float(m[1]) and float(m[1]) < float(m[2]), "medal times tier %d: %s" % [tier, m])
			t.check(l.purse[0] > l.purse[1] and l.purse[1] > l.purse[2], "purse order")
		t.end()
		print("    %-10s %7.1f m, gates at %s, medals t3 %s" % [key, l.length, l.gates.map(func(g: VenueInfo.Gate) -> float: return snappedf(g.s, 0.1)), l.medal_times.get(3, [])])

	t.begin("%s: deterministic build" % id)
	var again := _build(id)
	var scan2 := _scan(again)
	t.eq(scan2.hash, scan.hash, "collision geometry hash of a second build")
	t.eq(int(again.stats.tris), int(st.tris), "visual tris of a second build")
	_drop(again)
	t.end()
	_drop(info)


## A venue dropped into a bigger map: yawed 90 degrees, moved 1 km away.
func _embedding() -> void:
	t.begin("embedding at a transform")
	var xf := Transform3D(Basis(Vector3.UP, PI * 0.5), Vector3(1000.0, 12.0, -400.0))
	var base := _build(&"pump_track")
	var moved := _build(&"pump_track", xf)
	var a := base.layout()
	var b := moved.layout()
	t.check((xf * a.line[10]).distance_to(b.line[10]) < 1e-3, "line point not transformed")
	t.check((xf * a.gates[1].transform).origin.distance_to(b.gates[1].transform.origin) < 1e-3, "gate not transformed")
	t.check((xf * a.spawn).basis.z.distance_to(b.spawn.basis.z) < 1e-4, "spawn heading not transformed")
	t.check(moved.bounds.grow(0.5).has_point(b.spawn.origin), "spawn outside the moved bounds")
	t.check(moved.bounds.position.distance_to(base.bounds.position) > 900.0, "bounds did not move")
	var scan := _scan(moved)
	t.check(moved.bounds.grow(0.5).encloses(scan.aabb), "moved colliders %s outside moved bounds %s" % [scan.aabb, moved.bounds])
	_drop(base)
	_drop(moved)
	t.end()


## Venue jumps: the MX small / medium / large tabletops and the pump track's
## jump box exist, and at the speeds they are ridden at the predicted flight
## (JumpKit) comes down on the landing, close to the slope.
func _jumps() -> void:
	t.begin("mx_track: tabletop set, landings matched")
	var mx := _build(&"mx_track")
	var venue := MxTrack.new()          # only for its constants
	var kinds := {}
	for f: Dictionary in mx.features:
		kinds[f.kind] = int(kinds.get(f.kind, 0)) + 1
	t.check(int(kinds.get(&"tabletop", 0)) >= 3 and kinds.has(&"step_up") and kinds.has(&"double"), "feature kinds %s" % kinds)
	var air := []
	for fname: String in venue.JUMP_SPEEDS:
		var row := {}
		for f: Dictionary in mx.features:
			if f.name == fname:
				row = f
		if not t.check(not row.is_empty(), "%s missing" % fname):
			continue
		var prof := _mx_profile(fname)
		var pts := JumpKit.points_of_track_profile(prof)
		var lip := Vector2(float(prof.marks.lip), prof.height(float(prof.marks.lip)))
		for v: float in venue.JUMP_SPEEDS[fname]:
			var hit := JumpKit.predict_points(pts, lip, float(prof.jump.lip_deg), v)
			print("    %-20s %.1f m/s: air %.2f s, %.1f m, lands at %.1f (landing %.1f..%.1f), flight %.0f vs slope %.0f deg (%+.0f), vn %.1f m/s" % [
					fname, v, hit.air_time, hit.distance, hit.land_x, float(prof.marks.clear), float(prof.marks.land_end), hit.flight_angle_deg,
					hit.slope_deg, hit.impact_angle_to_slope_deg, hit.normal_speed])
			t.check(float(hit.land_x) >= float(prof.marks.clear) - 1.0 and float(hit.land_x) <= float(prof.marks.land_end) + 1.0,
					"%s at %.1f m/s lands at %.1f, landing is %.1f..%.1f" % [fname, v, hit.land_x, float(prof.marks.clear), float(prof.marks.land_end)])
			t.check(absf(float(hit.impact_angle_to_slope_deg)) <= 13.5, "%s at %.1f m/s: flight %.0f deg off the slope" % [fname, v, hit.impact_angle_to_slope_deg])
			if v == (venue.JUMP_SPEEDS[fname] as Array).back():
				air.append(float(hit.air_time))
	t.check(air.size() == 3 and air[0] < air[1] and air[1] < air[2], "S / M / L air times not increasing: %s" % [air])
	_drop(mx)
	t.end()

	t.begin("pump_track: jump box")
	var pump := _build(&"pump_track")
	var box := {}
	for f: Dictionary in pump.features:
		if f.name == "Jump box":
			box = f
	if t.check(not box.is_empty(), "no Jump box feature"):
		var body := pump.root.get_node_or_null(^"JumpBox") as StaticBody3D
		t.check(body != null and int(body.get_meta(&"surface", -1)) == TrackBuilder.PUMP, "JumpBox body / surface meta")
		var sp: Dictionary = box.spec
		for f: float in [0.95, 1.0, 1.05]:
			var hit := JumpKit.predict(sp, float(sp.design_speed) * f)
			t.check(hit.zone in [&"knuckle", &"landing", &"runout"], "jump box at %.1f m/s lands on the %s" % [float(sp.design_speed) * f, hit.zone])
		var d := JumpKit.predict(sp, float(sp.design_speed))
		t.check(d.zone == &"landing" and absf(float(d.impact_angle_to_slope_deg)) <= 11.0, "jump box design landing: %s, %+.0f deg" % [d.zone, d.impact_angle_to_slope_deg])
		print("    jump box: %s" % JumpKit.describe(sp))
		# clear of the loop: every point of it is outside the track's half width
		var l := pump.layout()
		var worst := INF
		var foot: Vector3 = (box.run_start as Vector3) + (box.heading as Vector3) * (box.run_start as Vector3).distance_to(box.position)
		for x: float in [-(box.run_start as Vector3).distance_to(foot), -7.0, 0.0, float(box.length) * 0.5, float(box.length)]:
			var p: Vector3 = (box.run_start as Vector3) + (box.heading as Vector3) * ((box.run_start as Vector3).distance_to(foot) + x)
			for i in l.line.size():
				worst = minf(worst, Vector2(p.x - l.line[i].x, p.z - l.line[i].z).length() - l.half_width[i])
		t.check(worst > 1.0, "jump box / its run-up only %.2f m from the loop" % worst)
		t.check(pump.bounds.grow(0.5).has_point(box.run_start) and pump.bounds.grow(0.5).has_point(box.landing), "jump box run-up / landing outside the bounds")
	_drop(pump)
	t.end()


func _mx_profile(fname: String) -> TrackProfile:
	match fname:
		"Tabletop S":
			return TrackProfile.tabletop(0.9, 18.0, 5.0, 12.0)
		"Tabletop M (scrub)":
			return TrackProfile.tabletop(1.4, 20.0, 9.0, 15.0)
	return JumpKit.track_profile(JumpKit.fit_landing(MxTrack.TABLETOP_L, 10.0, 0.5, 0.5), &"tabletop")


## JumpKit itself: profile continuity, a collider made of the drawn triangles,
## surface meta, and the testbed jump line's fitted landings.
func _jump_kit() -> void:
	t.begin("JumpKit: profile, build, predict")
	var spec := JumpKit.fit_landing({"lip_height": 2.0, "lip_angle_deg": 25.0, "radius": 7.0, "design_speed": 9.0, "width": 5.0, "landing_width": 7.0})
	var pr := JumpKit.profile(spec)
	var pts: PackedVector2Array = pr.points
	var ok := pts[0] == Vector2.ZERO and is_zero_approx(pts[pts.size() - 1].y)
	var steepest := 0.0
	for i in pts.size() - 1:
		ok = ok and pts[i + 1].x >= pts[i].x - 1e-6
		if pts[i + 1].x <= float(pr.x_lip) + 1e-4:
			steepest = maxf(steepest, rad_to_deg(atan2(pts[i + 1].y - pts[i].y, pts[i + 1].x - pts[i].x)))
	t.check(ok, "profile not monotonic in x / not closed on the ground")
	t.check(absf(steepest - 25.0) < 0.5, "take-off tops out at %.1f deg, wanted 25" % steepest)
	t.check(absf(rad_to_deg(atan2(pts[1].y, pts[1].x))) < 3.0, "take-off does not start tangent to the flat")
	t.check(absf(JumpKit.height_at(pts, float(pr.x_lip) - 1e-3) - 2.0) < 0.01, "lip height %.2f" % JumpKit.height_at(pts, float(pr.x_lip) - 1e-3))
	t.check(absf(JumpKit.slope_deg_at(pts, 0.5 * (float(pr.x_knuckle) + float(pr.x_slope_end)) + 0.3, 0.1) - float(pr.landing_angle_deg)) < 1.0, "landing slope angle")
	var holder := Node3D.new()
	root.add_child(holder)
	var body := JumpKit.build(holder, "J", Transform3D(Basis(Vector3.UP, 0.7), Vector3(10, 0, -5)), spec)
	t.check(body.collision_layer == 1 and int(body.get_meta(&"surface", -1)) == 4, "layer / surface meta")
	var shape := (body.get_node(^"Collision") as CollisionShape3D).shape as ConcavePolygonShape3D
	var mesh := (body.get_node(^"Mesh") as MeshInstance3D).mesh as ArrayMesh
	var faces := shape.get_faces()
	var verts: PackedVector3Array = mesh.surface_get_arrays(0)[Mesh.ARRAY_VERTEX]
	t.check(faces.size() == verts.size() and faces.size() > 60 and hash(faces) == hash(verts), "collider is not the drawn mesh (%d vs %d vertices)" % [faces.size(), verts.size()])
	t.check(not shape.backface_collision, "backface collision on")
	var degenerate := 0
	var down := 0
	for i in range(0, faces.size(), 3):
		var n := (faces[i + 2] - faces[i]).cross(faces[i + 1] - faces[i])
		if n.length() < 1e-7:
			degenerate += 1
		elif n.normalized().y < -0.01:
			down += 1
	t.check(degenerate == 0 and down == 0, "%d degenerate, %d downward-facing triangles" % [degenerate, down])
	holder.free()
	# the testbed jump line
	for key: String in ["small", "medium", "large", "flip"]:
		var j: Dictionary = JumpLine.table()[key]
		var hit := JumpKit.predict(j.spec, float(j.design_speed))
		t.check(hit.zone == &"landing", "testbed %s: design flight lands on the %s" % [key, hit.zone])
		t.check(absf(float(hit.impact_angle_to_slope_deg)) <= 12.5, "testbed %s: flight %+.1f deg off the slope" % [key, hit.impact_angle_to_slope_deg])
		t.check((j.run_start as Vector3).distance_to(j.foot) >= 40.0, "testbed %s: run-up %.0f m" % [key, (j.run_start as Vector3).distance_to(j.foot)])
	var a: Array = [JumpLine.table()["small"].air_time, JumpLine.table()["medium"].air_time, JumpLine.table()["large"].air_time, JumpLine.table()["flip"].air_time]
	t.check(absf(a[0] - 0.8) < 0.15 and absf(a[1] - 1.2) < 0.2 and a[2] >= 1.75 and a[2] <= 2.05 and a[3] >= 1.7, "design air times %s" % [a])
	t.end()


## The MapRegistry hook: every venue is a MapDef whose scene is a VenueScene.
func _maps() -> void:
	t.begin("map registry hook")
	Venues.register_maps()
	for id: StringName in Venues.IDS:
		var def := MapRegistry.get_map(id)
		if not t.check(def != null and def.playable and def.is_installed(), "%s not registered / not installed" % id):
			continue
		var node := def.instantiate()
		t.check(node is VenueScene and node is MapSession, "%s scene root is not a VenueScene" % id)
		if node is VenueScene:
			t.eq((node as VenueScene).venue_id, id, "venue_id of the instantiated scene")
		if node != null:
			node.free()
	t.end()

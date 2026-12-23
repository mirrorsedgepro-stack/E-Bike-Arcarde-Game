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

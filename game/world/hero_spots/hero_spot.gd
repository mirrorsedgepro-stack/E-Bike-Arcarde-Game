class_name HeroSpot
extends Node3D
## One curated grind zone, built in code from `zone_id` (no external assets).
## The six scenes next to this script are just this node with a zone id:
##
##   pump_plaza.tscn       zone 1  beginner: flat bars, A-frame, rainbow rails, roll-in ledges
##   town_podium.tscn      zone 2  technical street: double-kink stair rails, amphitheatre arcs, planters
##   industrial_dock.tscn  zone 3  high speed: 25 - 50 m dock rails, barrier runs, ramp rails
##   overpass_flow.tscn    zone 4  flow / transfer: sweeping guardrails, ramp handrails, culvert ledges
##   race_pits.tscn        zone 5  pit-lane barriers, spectator deck rails
##   mx_deck.tscn          zone 5  dirt kicker-to-rail gaps
##
## Local frame: origin = centre of the footprint on the ground, y up; the
## footprint is `size` (x, z). Everything stands on the zone's own slab (top
## at y = 0), so a zone works on any flat ground: in the Oran Park map
## HeroSpots.place_all() puts it on a graded pad, a test scene just adds it.
##
## Rails are GrindRail3D children (group "grind_rail"); named ones carry a
## `spot_id` for the "King of the Rail" records. Visuals are ONE mesh with the
## three shared rail materials plus one ground material.

const S := RailMeshBuilder.S
const P := RailMeshBuilder.P
const C := RailMeshBuilder.C
const SIZES := {
	&"pump_plaza": Vector2(44, 30), &"town_podium": Vector2(60, 40), &"industrial_dock": Vector2(90, 30),
	&"overpass_flow": Vector2(80, 24), &"race_pits": Vector2(70, 20), &"mx_deck": Vector2(60, 20),
	&"street_mini": Vector2(16, 7),
}
const ZONES := {
	&"pump_plaza": 1, &"town_podium": 2, &"industrial_dock": 3, &"overpass_flow": 4, &"race_pits": 5, &"mx_deck": 5,
	&"street_mini": 1,
}
const TITLES := {
	&"pump_plaza": "Pump Track Plaza", &"town_podium": "Town Centre Podium", &"industrial_dock": "Industrial Docks",
	&"overpass_flow": "Overpass Flow Line", &"race_pits": "Race Pit Lane", &"mx_deck": "MX Spectator Deck",
	&"street_mini": "Street Corner",
}
## Ground slab: [albedo, roughness, ebike::Surface id]
const GROUND := {
	&"pump_plaza": [Color(0.38, 0.38, 0.37), 0.85, 3], &"town_podium": [Color(0.42, 0.41, 0.39), 0.8, 3],
	&"industrial_dock": [Color(0.2, 0.2, 0.21), 0.9, 0], &"overpass_flow": [Color(0.34, 0.34, 0.33), 0.9, 3],
	&"race_pits": [Color(0.17, 0.17, 0.18), 0.9, 0], &"mx_deck": [Color(0.36, 0.27, 0.18), 1.0, 4],
	&"street_mini": [Color(0.4, 0.4, 0.39), 0.85, 3],
}

@export var zone_id: StringName = &"pump_plaza"
## Build in _ready(). Tools may turn it off and call build().
@export var auto_build := true
## Draw distance of the zone's meshes (0 = no limit).
@export var visual_range := 0.0
## Rails only, no meshes or bodies (records_at()).
var data_only := false

var size := Vector2(44, 30)
var rails: Array[GrindRail3D] = []
var stats := {}

var _b: RailMeshBuilder
var _built := false


func _ready() -> void:
	if auto_build:
		build()


func title() -> String:
	return TITLES.get(zone_id, String(zone_id))


## Footprint rectangle in the local frame.
func footprint() -> Rect2:
	return Rect2(-size * 0.5, size)


func build() -> void:
	if _built:
		return
	_built = true
	var t0 := Time.get_ticks_usec()
	size = SIZES.get(zone_id, Vector2(40, 20))
	_b = RailMeshBuilder.new()
	if not data_only:
		_slab()
	match zone_id:
		&"pump_plaza":
			_pump_plaza()
		&"town_podium":
			_town_podium()
		&"industrial_dock":
			_industrial_dock()
		&"overpass_flow":
			_overpass_flow()
		&"race_pits":
			_race_pits()
		&"mx_deck":
			_mx_deck()
		&"street_mini":
			_street_mini()
	if data_only:
		stats = {"rails": rails.size()}
		_b = null
		return
	var body := _b.attach(self, "HeroMesh", int(GROUND[zone_id][2]) if GROUND.has(zone_id) else 3)
	for r in rails:
		var d := r.get_data()
		if d != null:
			d.solid = body
	if visual_range > 0.0:
		for c in find_children("*", "GeometryInstance3D", true, false):
			(c as GeometryInstance3D).visibility_range_end = visual_range
	stats = {"rails": rails.size(), "tris": _b.triangle_count(), "build_ms": (Time.get_ticks_usec() - t0) / 1000.0,
		"surfaces": 3 + 1, "col_tris": _b.collision_faces.size() / 3}
	_b = null


## World-space rail records (RailCatalog.make_record) - what the server needs.
func records() -> Array:
	var out: Array = []
	for r in rails:
		out.append(r.to_record())
	return out


## Rail records of a zone placed at `xf`, without building any scene (server, tools).
static func records_at(zone: StringName, xf: Transform3D) -> Array:
	var spot := HeroSpot.new()
	spot.zone_id = zone
	spot.auto_build = false
	spot.data_only = true
	spot.build()
	var out: Array = []
	for r in spot.rails:
		var pts := r.get_points()
		for i in pts.size():
			pts[i] = xf * pts[i]
		out.append(RailCatalog.make_record(r.rail_id, r.material_type, r.kind, r.difficulty_tier, pts, r.spot_id))
	spot.free()
	return out


func spot_ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for r in rails:
		if r.spot_id != &"":
			out.append(r.spot_id)
	return out


# ----------------------------------------------------------------- helpers ---

func _slab() -> void:
	var g: Array = GROUND.get(zone_id, [Color(0.6, 0.6, 0.6), 0.9, 3])
	var mat := StandardMaterial3D.new()
	mat.albedo_color = g[0]
	mat.roughness = g[1]
	var mesh := BoxMesh.new()
	mesh.size = Vector3(size.x, 0.5, size.y)
	mesh.material = mat
	var mi := MeshInstance3D.new()
	mi.name = "Ground"
	mi.mesh = mesh
	mi.position = Vector3(0.0, -0.25, 0.0)
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)
	var body := StaticBody3D.new()
	body.name = "GroundBody"
	body.collision_layer = 1
	body.collision_mask = 0
	body.set_meta(&"surface", int(g[2]))
	var shape := BoxShape3D.new()
	shape.size = Vector3(size.x, 1.0, size.y)
	var cs := CollisionShape3D.new()
	cs.shape = shape
	cs.position = Vector3(0.0, -0.5, 0.0)
	body.add_child(cs)
	add_child(body)


func _add_rail(suffix: String, spot: StringName, mat: int, kind: StringName, tier: int, pts: PackedVector3Array) -> GrindRail3D:
	var id := StringName("hero_%s_%s" % [zone_id, suffix])
	var rail := GrindRail3D.from_points(pts, GrindMaterials.IDS[mat], kind, tier, id, spot)
	add_child(rail)
	rails.append(rail)
	return rail


## Tubular rail with legs down to `base` (a float, or a Callable(Vector3) -> float).
func _bar(suffix: String, spot: StringName, kind: StringName, tier: int, pts: PackedVector3Array, base: Variant = 0.0,
		leg_step := 2.0, mat := S) -> GrindRail3D:
	_b.tube(mat, pts, 0.03)
	var total := RailCatalog.polyline_length(pts)
	var count := maxi(int(round(total / leg_step)), 1)
	for k in count + 1:
		var p := RailCatalog.point_at(pts, total * k / count)
		var by: float = base.call(p) if base is Callable else float(base)
		_b.post(mat, Vector3(p.x, by, p.z), p.y - 0.04, 0.022)
	return _add_rail(suffix, spot, mat, kind, tier, pts)


## Waxed ledge: `edge` is the grind edge, the block is `width` wide to its left.
func _ledge(suffix: String, spot: StringName, tier: int, edge: PackedVector3Array, width: float, base_y := 0.0,
		kind: StringName = &"ledge") -> GrindRail3D:
	var drop := 0.0
	for p in edge:
		drop = maxf(drop, p.y - base_y)
	_b.ledge(edge, width, drop + 0.05, C)
	return _add_rail(suffix, spot, C, kind, tier, edge)


func _guard(suffix: String, spot: StringName, kind: StringName, tier: int, pts: PackedVector3Array, drop := 0.72) -> GrindRail3D:
	_b.w_beam(pts, drop, 2.0, P)
	return _add_rail(suffix, spot, P, kind, tier, pts)


func _block(center: Vector3, box_size: Vector3, mat := C) -> void:
	_b.box(mat, Transform3D(Basis.IDENTITY, center), box_size, true)


## Wedge that lifts a bike riding along `dir` (unit, horizontal): starts at
## `foot` (centre of the low edge), `length` long, `height` high, `width` wide.
func _kicker(foot: Vector3, dir: Vector3, length: float, height: float, width := 2.4, mat := C) -> void:
	var side := dir.cross(Vector3.UP).normalized()
	var a := PackedVector3Array([foot - side * width * 0.5, foot + side * width * 0.5])
	var right := (a[1] - a[0]).normalized().cross(Vector3.UP)
	var s := 1.0 if right.dot(dir) > 0.0 else -1.0
	_b.sweep(mat, a, PackedVector2Array([Vector2(0.0, 0.0), Vector2(s * length, height), Vector2(s * (length + 0.25), 0.0)]),
			PackedFloat32Array([0.0, 0.0, 0.0]), true)


## Straight ramp surface from `low` to `high` (centres of its ends), `width` wide, solid down to `base_y`.
func _ramp(low: Vector3, high: Vector3, width: float, base_y := 0.0) -> void:
	var dir := Vector3(high.x - low.x, 0.0, high.z - low.z)
	var length := dir.length()
	dir = dir.normalized()
	var side := dir.cross(Vector3.UP).normalized()
	var a := PackedVector3Array([Vector3(low.x, base_y, low.z) - side * width * 0.5, Vector3(low.x, base_y, low.z) + side * width * 0.5])
	var right := (a[1] - a[0]).normalized().cross(Vector3.UP)
	var s := 1.0 if right.dot(dir) > 0.0 else -1.0
	_b.sweep(C, a, PackedVector2Array([Vector2(0.0, low.y - base_y), Vector2(s * length, high.y - base_y), Vector2(s * length, 0.0),
			Vector2(0.0, 0.0)]), PackedFloat32Array([0.0, 0.0, 0.0, 0.0]), true)


## Stairs descending along `dir` from `top` (centre of the top nosing): visual
## steps, one smooth collision ramp along the nosing line. Returns the bottom centre.
func _stairs(top: Vector3, dir: Vector3, steps: int, rise: float, run: float, width: float) -> Vector3:
	var side := dir.cross(Vector3.UP).normalized()
	var basis := Basis(side, Vector3.UP, -dir)
	for i in steps:
		var h := top.y - rise * (i + 1)
		var c := top + dir * (run * (i + 0.5))
		_b.box(C, Transform3D(basis, Vector3(c.x, h * 0.5, c.z)), Vector3(width, maxf(h, 0.02), run))
	var bottom := top + dir * (run * steps) - Vector3(0.0, rise * steps, 0.0)
	var a := top - side * width * 0.5
	var b := top + side * width * 0.5
	var c2 := bottom + side * width * 0.5
	var d := bottom - side * width * 0.5
	_b.collision_faces.append_array([a, b, c2, a, c2, d])
	return bottom


static func _arc(center: Vector3, radius: float, a0_deg: float, a1_deg: float, y: float, step_m := 1.0) -> PackedVector3Array:
	var out := PackedVector3Array()
	var sweep := deg_to_rad(a1_deg - a0_deg)
	var n := maxi(int(ceil(absf(sweep) * radius / step_m)), 4)
	for i in n + 1:
		var a := deg_to_rad(a0_deg) + sweep * i / n
		out.append(Vector3(center.x + cos(a) * radius, y, center.z + sin(a) * radius))
	return out


# ------------------------------------------------------------------- zones ---

# Zone 1 - beginner. Everything is low, straight on, with a small kicker in
# front for riders in Realistic (Arcade snaps onto low bars from the ground).
func _pump_plaza() -> void:
	var px := Vector3(1, 0, 0)
	_kicker(Vector3(-21.0, 0, -9.1), px, 1.4, 0.22)
	_bar("flatbar_01", &"pump_plaza_flatbar_01", &"flat", 1, PackedVector3Array([Vector3(-18, 0.45, -9), Vector3(-12, 0.45, -9)]))
	_kicker(Vector3(-9.6, 0, -9.1), px, 1.4, 0.22)
	_bar("flatbar_02", &"pump_plaza_flatbar_02", &"flat", 1, PackedVector3Array([Vector3(-6.5, 0.45, -9), Vector3(1.5, 0.45, -9)]))
	_kicker(Vector3(4.2, 0, -9.1), px, 1.4, 0.22)
	_bar("aframe_01", &"pump_plaza_aframe_01", &"kinked", 2, PackedVector3Array([Vector3(7, 0.42, -9), Vector3(10.5, 0.75, -9),
			Vector3(14.5, 0.75, -9), Vector3(18, 0.42, -9)]))
	var r1 := PackedVector3Array()
	for i in 13:
		var u := i / 12.0
		r1.append(Vector3(lerpf(-18.0, -10.0, u), 0.4 + 0.3 * sin(PI * u), -3.0))
	_kicker(Vector3(-21.0, 0, -3.1), px, 1.4, 0.22)
	_bar("rainbow_01", &"pump_plaza_rainbow_01", &"curved", 2, r1, 0.0, 2.7)
	var r2 := PackedVector3Array()
	for i in 19:
		var u := i / 18.0
		r2.append(Vector3(lerpf(-4.0, 10.0, u), 0.42 + 0.55 * sin(PI * u), -3.0))
	_kicker(Vector3(-7.0, 0, -3.1), px, 1.4, 0.22)
	_bar("rainbow_02", &"pump_plaza_rainbow_02", &"curved", 2, r2, 0.0, 3.5)
	_kicker(Vector3(-21.0, 0, 5.15), px, 1.6, 0.25)
	_ledge("ledge_01", &"pump_plaza_ledge_01", 1, PackedVector3Array([Vector3(-18, 0.45, 5), Vector3(-9, 0.45, 5)]), 0.8)
	_kicker(Vector3(-5.5, 0, 5.15), px, 1.6, 0.25)
	_ledge("ledge_02", &"pump_plaza_ledge_02", 1, PackedVector3Array([Vector3(-2.5, 0.5, 5), Vector3(9, 0.5, 5)]), 0.8)
	_ledge("ledge_03", &"pump_plaza_ledge_03", 2, _arc(Vector3(14.0, 0, -1.0), 6.0, 90.0, 10.0, 0.45, 0.7), 0.6)
	_kicker(Vector3(19.5, 0, 10.9), -px, 1.4, 0.22)
	_kicker(Vector3(-19.5, 0, 10.9), px, 1.4, 0.22)
	_bar("longbar_01", &"pump_plaza_longbar_01", &"flat", 1, PackedVector3Array([Vector3(-16, 0.45, 11), Vector3(16, 0.45, 11)]), 0.0, 3.2)


# Zone 2 - technical street. A podium 1.6 m up, two flights of stairs with
# double-kinked down-rails and hubba ledges, an amphitheatre of curved rails
# and raised planters.
func _town_podium() -> void:
	const TOP := 1.6
	const RUN := 0.3
	const RISE := 0.16
	_block(Vector3(-20.0, TOP * 0.5, 0.0), Vector3(16.0, TOP, 16.0))
	_ramp(Vector3(-29.9, 0.0, -11.0), Vector3(-20.0, TOP, -11.0), 6.0)
	_block(Vector3(-16.0, TOP * 0.5, -11.0), Vector3(8.0, TOP, 6.0))
	var px := Vector3(1, 0, 0)
	var f1 := _stairs(Vector3(-12.0, TOP, 0.0), px, 5, RISE, RUN, 9.0)
	_block(Vector3(f1.x + 1.2, f1.y * 0.5, 0.0), Vector3(2.4, f1.y, 9.0))
	var f2 := _stairs(Vector3(f1.x + 2.4, f1.y, 0.0), px, 5, RISE, RUN, 9.0)
	var hand := 0.5
	var base := func(p: Vector3) -> float:
		if p.x <= -12.0:
			return TOP
		if p.x <= f1.x:
			return TOP - (p.x + 12.0) / RUN * RISE
		if p.x <= f1.x + 2.4:
			return f1.y
		return maxf(f1.y - (p.x - f1.x - 2.4) / RUN * RISE, 0.0)
	var n := 1
	for z: float in [-2.2, 2.2]:
		_kicker(Vector3(-16.2, TOP, z - 0.1), px, 1.3, 0.24)
		_bar("kink_%02d" % n, StringName("oran_podium_kink_%02d" % n), &"kinked", 4, PackedVector3Array([
				Vector3(-13.4, TOP + hand, z), Vector3(-12.0, TOP + hand, z), Vector3(f1.x, f1.y + hand, z),
				Vector3(f1.x + 2.4, f1.y + hand, z), Vector3(f2.x, hand, z), Vector3(f2.x + 1.2, hand, z)]), base, 1.2)
		n += 1
	_ledge("hubba_01", &"oran_podium_hubba_01", 3, PackedVector3Array([Vector3(f2.x, 0.45, 4.5), Vector3(f1.x + 2.4, f1.y + 0.45, 4.5),
			Vector3(f1.x, f1.y + 0.45, 4.5), Vector3(-12.0, TOP + 0.45, 4.5)]), 0.7, 0.0, &"kinked")
	_ledge("hubba_02", &"oran_podium_hubba_02", 3, PackedVector3Array([Vector3(-12.0, TOP + 0.45, -4.5), Vector3(f1.x, f1.y + 0.45, -4.5),
			Vector3(f1.x + 2.4, f1.y + 0.45, -4.5), Vector3(f2.x, 0.45, -4.5)]), 0.7, 0.0, &"kinked")
	var stage := Vector3(17.0, 0.0, 0.0)
	_ledge("amphi_wall_01", &"oran_podium_amphi_wall_01", 2, _arc(stage, 12.5, 250.0, 110.0, 0.45, 0.8), 0.9)
	_bar("amphi_01", &"oran_podium_amphi_01", &"curved", 3, _arc(stage, 9.0, 120.0, 240.0, 0.55, 0.8), 0.0, 2.4)
	_bar("amphi_02", &"oran_podium_amphi_02", &"curved", 3, _arc(stage, 5.5, 240.0, 120.0, 0.55, 0.6), 0.0, 2.0)
	_kicker(Vector3(13.8, 0, 9.6), Vector3(-0.5, 0, -0.866), 1.3, 0.24)
	var k := 1
	for z: float in [-15.5, 15.5]:
		_block(Vector3(0.0, 0.3, z), Vector3(14.0, 0.6, 1.4))
		_ledge("planter_%02d" % k, StringName("oran_podium_planter_%02d" % k), 2,
				PackedVector3Array([Vector3(-7.0, 0.6, z + 0.7), Vector3(7.0, 0.6, z + 0.7)]), 0.25, 0.0)
		_ledge("planter_%02d" % (k + 1), StringName("oran_podium_planter_%02d" % (k + 1)), 2,
				PackedVector3Array([Vector3(7.0, 0.6, z - 0.7), Vector3(-7.0, 0.6, z - 0.7)]), 0.25, 0.0)
		_kicker(Vector3(-10.5, 0, z + 0.85), px, 1.5, 0.3)
		_kicker(Vector3(10.5, 0, z - 0.85), -px, 1.5, 0.3)
		k += 2


# Zone 3 - high speed. A loading dock along the north side, three long steel
# rails, two concrete barrier runs and rails down the dock ramps.
func _industrial_dock() -> void:
	const DOCK := 1.1
	var px := Vector3(1, 0, 0)
	_block(Vector3(0.0, DOCK * 0.5, -12.0), Vector3(56.0, DOCK, 6.0))
	_ramp(Vector3(-43.0, 0.0, -12.0), Vector3(-28.0, DOCK, -12.0), 6.0)
	_ramp(Vector3(43.0, 0.0, -12.0), Vector3(28.0, DOCK, -12.0), 6.0)
	_bar("dock_edge_01", &"industrial_dock_edge_01", &"flat", 3, PackedVector3Array([Vector3(-26, DOCK + 0.5, -9.4), Vector3(26, DOCK + 0.5, -9.4)]), DOCK, 4.0)
	_kicker(Vector3(-27.6, DOCK, -9.5), px, 1.3, 0.24, 1.6)
	_bar("ramp_rail_01", &"industrial_ramp_rail_01", &"down", 3, PackedVector3Array([Vector3(29.5, DOCK + 0.39, -14.6), Vector3(42.5, 0.537, -14.6)]),
			func(p: Vector3) -> float: return clampf((43.0 - p.x) / 15.0 * DOCK, 0.0, DOCK), 2.6)
	_bar("ramp_rail_02", &"industrial_ramp_rail_02", &"down", 3, PackedVector3Array([Vector3(-29.5, DOCK + 0.39, -14.6), Vector3(-42.5, 0.537, -14.6)]),
			func(p: Vector3) -> float: return clampf((43.0 + p.x) / 15.0 * DOCK, 0.0, DOCK), 2.6)
	_kicker(Vector3(-42.5, 0, -4.1), px, 1.6, 0.3)
	_bar("dock_run_01", &"industrial_dock_run_01", &"flat", 2, PackedVector3Array([Vector3(-39, 0.55, -4), Vector3(-14, 0.55, -4)]), 0.0, 5.0)
	_kicker(Vector3(-9.5, 0, -4.1), px, 1.6, 0.3)
	_bar("dock_run_02", &"industrial_dock_run_02", &"flat", 3, PackedVector3Array([Vector3(-6, 0.55, -4), Vector3(29, 0.55, -4)]), 0.0, 5.0)
	_kicker(Vector3(-30.5, 0, 1.9), px, 1.6, 0.3)
	_kicker(Vector3(30.5, 0, 1.9), -px, 1.6, 0.3)
	_bar("dock_run_03", &"industrial_dock_run_03", &"flat", 4, PackedVector3Array([Vector3(-25, 0.55, 2), Vector3(25, 0.55, 2)]), 0.0, 5.0)
	for row: Array in [["barrier_run_01", -40.0, -8.0], ["barrier_run_02", 4.0, 40.0]]:
		var x0: float = row[1]
		var x1: float = row[2]
		_b.sweep(C, PackedVector3Array([Vector3(x0, 0.8, 9.0), Vector3(x1, 0.8, 9.0)]),
				PackedVector2Array([Vector2(0.0, 0.0), Vector2(0.06, -0.8), Vector2(-0.36, -0.8), Vector2(-0.3, 0.0)]),
				PackedFloat32Array([1.0, 0.0, 0.0, 0.2]), true)
		_kicker(Vector3(x0 - 4.0, 0, 9.15), px, 2.2, 0.5)
		_add_rail(row[0], StringName("industrial_" + String(row[0])), C, &"ledge", 3,
				PackedVector3Array([Vector3(x0, 0.8, 9.0), Vector3(x1, 0.8, 9.0)]))


# Zone 4 - flow and transfers. Two sweeping guardrails in an S, a pedestrian
# ramp with handrails, and a culvert channel with ledges either side.
func _overpass_flow() -> void:
	var px := Vector3(1, 0, 0)
	var s1 := PackedVector3Array()
	var s2 := PackedVector3Array()
	for i in 33:
		var u := i / 32.0
		s1.append(Vector3(lerpf(-37.0, -1.5, u), 0.72, -8.0 + 3.2 * sin(PI * u)))
		s2.append(Vector3(lerpf(1.5, 37.0, u), 0.72, -8.0 - 3.2 * sin(PI * u)))
	_kicker(Vector3(-40.5, 0, -8.25), px, 2.0, 0.45)
	_guard("guard_sweep_01", &"overpass_guard_sweep_01", &"curved", 3, s1)
	_guard("guard_sweep_02", &"overpass_guard_sweep_02", &"curved", 3, s2)
	_ramp(Vector3(-30.0, 0.0, 2.0), Vector3(-6.0, 1.4, 2.0), 3.0)
	_block(Vector3(-3.0, 0.7, 2.0), Vector3(6.0, 1.4, 3.0))
	_ramp(Vector3(12.0, 0.0, 2.0), Vector3(0.0, 1.4, 2.0), 3.0)
	var surf := func(p: Vector3) -> float:
		if p.x < -6.0:
			return clampf((p.x + 30.0) / 24.0 * 1.4, 0.0, 1.4)
		if p.x <= 0.0:
			return 1.4
		return clampf((12.0 - p.x) / 12.0 * 1.4, 0.0, 1.4)
	var n := 1
	for z: float in [0.6, 3.4]:
		_bar("ramp_rail_%02d" % n, StringName("overpass_ramp_rail_%02d" % n), &"kinked", 3, PackedVector3Array([
				Vector3(-29.0, 0.558, z), Vector3(-6.0, 1.9, z), Vector3(0.0, 1.9, z), Vector3(11.5, 0.558, z)]), surf, 3.0)
		n += 1
	_ledge("culvert_ledge_01", &"overpass_culvert_ledge_01", 2, PackedVector3Array([Vector3(16.0, 0.5, 8.0), Vector3(38.0, 0.5, 8.0)]), 0.6)
	_ledge("culvert_ledge_02", &"overpass_culvert_ledge_02", 2, PackedVector3Array([Vector3(38.0, 0.5, 5.4), Vector3(16.0, 0.5, 5.4)]), 0.6)
	_kicker(Vector3(12.8, 0, 8.15), px, 1.6, 0.26)
	_kicker(Vector3(41.2, 0, 5.25), -px, 1.6, 0.26)
	_ledge("culvert_ledge_03", &"overpass_culvert_ledge_03", 2, PackedVector3Array([Vector3(-38.0, 0.5, 9.0), Vector3(-14.0, 0.5, 9.0)]), 0.6)
	_kicker(Vector3(-41.2, 0, 9.15), px, 1.6, 0.26)


# Zone 5a - race circuit perimeter: pit-lane barriers and a spectator deck.
func _race_pits() -> void:
	var px := Vector3(1, 0, 0)
	_kicker(Vector3(-33.5, 0, -5.25), px, 2.0, 0.45)
	_guard("pit_barrier_01", &"race_pit_barrier_01", &"guardrail", 2, PackedVector3Array([Vector3(-30, 0.72, -5), Vector3(-2, 0.72, -5)]))
	_kicker(Vector3(1.0, 0, -5.25), px, 2.0, 0.45)
	_guard("pit_barrier_02", &"race_pit_barrier_02", &"guardrail", 3, PackedVector3Array([Vector3(4.5, 0.72, -5), Vector3(32, 0.72, -5)]))
	_block(Vector3(0.0, 0.5, 5.5), Vector3(30.0, 1.0, 5.0))
	_ramp(Vector3(-25.0, 0.0, 5.5), Vector3(-15.0, 1.0, 5.5), 5.0)
	_ramp(Vector3(25.0, 0.0, 5.5), Vector3(15.0, 1.0, 5.5), 5.0)
	_kicker(Vector3(-14.6, 1.0, 3.5), px, 1.3, 0.24, 1.6)
	_bar("deck_rail_01", &"race_deck_rail_01", &"flat", 3, PackedVector3Array([Vector3(-12, 1.5, 3.6), Vector3(14, 1.5, 3.6)]), 1.0, 3.0)
	_bar("deck_drop_01", &"race_deck_drop_01", &"down", 3, PackedVector3Array([Vector3(15.5, 1.45, 7.4), Vector3(24.5, 0.55, 7.4)]),
			func(p: Vector3) -> float: return clampf((25.0 - p.x) / 10.0, 0.0, 1.0), 2.2)


# Zone 5b - MX perimeter: dirt kickers that throw the bike onto rails.
func _mx_deck() -> void:
	var px := Vector3(1, 0, 0)
	_kicker(Vector3(-27.0, 0, -4.1), px, 3.2, 0.75, 3.0)
	_bar("kicker_gap_01", &"mx_kicker_gap_01", &"flat", 3, PackedVector3Array([Vector3(-20.5, 1.0, -4), Vector3(-8, 1.0, -4)]), 0.0, 3.0)
	_bar("transfer_01", &"mx_transfer_01", &"flat", 4, PackedVector3Array([Vector3(-5.5, 0.85, -4), Vector3(4, 0.85, -4)]), 0.0, 3.0, P)
	_bar("transfer_02", &"mx_transfer_02", &"down", 4, PackedVector3Array([Vector3(6.5, 0.8, -4), Vector3(18, 0.5, -4)]), 0.0, 3.0)
	_kicker(Vector3(-27.0, 0, 3.9), px, 3.6, 0.95, 3.0)
	_bar("kicker_gap_02", &"mx_kicker_gap_02", &"flat", 4, PackedVector3Array([Vector3(-19.5, 1.25, 4), Vector3(2, 1.25, 4)]), 0.0, 3.5, P)
	_block(Vector3(22.0, 0.4, 5.0), Vector3(12.0, 0.8, 6.0))
	_ramp(Vector3(10.0, 0.0, 5.0), Vector3(16.0, 0.8, 5.0), 6.0)
	_kicker(Vector3(16.4, 0.8, 2.6), px, 1.2, 0.22, 1.6)
	_bar("deck_rail_01", &"mx_deck_rail_01", &"flat", 2, PackedVector3Array([Vector3(18.5, 1.3, 2.7), Vector3(27.5, 1.3, 2.7)]), 0.8, 3.0)


# A street corner that fits a 16 x 7 m gap (Tokyo footpath): bar, ledge, low down-bar.
func _street_mini() -> void:
	var px := Vector3(1, 0, 0)
	_kicker(Vector3(-7.6, 0, -1.9), px, 1.2, 0.2, 1.6)
	_bar("flatbar_01", &"street_flatbar_01", &"flat", 1, PackedVector3Array([Vector3(-5, 0.45, -1.8), Vector3(5.5, 0.45, -1.8)]), 0.0, 2.6)
	_kicker(Vector3(-7.6, 0, 1.75), px, 1.2, 0.2, 1.6)
	_ledge("ledge_01", &"street_ledge_01", 1, PackedVector3Array([Vector3(-5, 0.45, 1.6), Vector3(5.5, 0.45, 1.6)]), 0.7)

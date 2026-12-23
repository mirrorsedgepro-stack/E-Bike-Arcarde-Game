class_name RaceCircuit
extends VenueBuilder
## Paved club circuit, anticlockwise, 1.72 km, 10 m wide: a 500 m main
## straight with the pit lane on the infield side, a fast first corner, a
## cambered uphill sweeper, a crest, a tight downhill infield and a slow last
## section. Original layout. A shorter supermoto layout leaves the tarmac
## after the sweeper for a hardpack infield link with a small tabletop.
##
## Local frame: start / finish at (0, 150) heading +x; about 790 m x 540 m.

const DS := 1.0
const HALF_W := 5.0
const EDGE_LINE := 0.18
const KERB_W := 1.1
const RUNOFF_W := 6.0
const TRAP_W := 12.0
const APRON_W := 15.0
const PIT_W := 6.0
const PIT_SEP := 5.0
const CELL := 5.0
const LINK_HALF := 3.5

const MAIN_PTS: Array[Vector2] = [Vector2(-300, 150), Vector2(300, 150), Vector2(300, 20), Vector2(210, -200), Vector2(40, -220),
		Vector2(10, -70), Vector2(-90, -90), Vector2(-140, 40), Vector2(-300, 20)]
const MAIN_RADII: Array[float] = [40, 50, 90, 45, 30, 24, 28, 22, 35]
## Banking per corner (deg, inside low). Corner 2 is the cambered sweeper.
const MAIN_BANK: Array[float] = [1.5, 2.0, 6.0, 2.0, 1.5, 1.5, 1.5, 1.0, 1.5]
## Gravel trap on the outside of these corners.
const MAIN_TRAP: Array[bool] = [true, true, false, true, true, false, true, false, true]
const LINK_PTS: Array[Vector2] = [Vector2(258, -83), Vector2(150, -55), Vector2(95, 15), Vector2(35, 5), Vector2(32, -48), Vector2(-25, -77)]
const LINK_RADII: Array[float] = [22, 25, 16, 16, 18, 45]

## Speed trap: on the main straight just before the braking point for turn 1.
const TRAP_S := 120.0
## Scripted-rider reference laps (s) per tier, from `venue_ride_test -- --refs`;
## medal targets are gold 0.97x, silver 1.08x, bronze 1.25x of these.
const REF_MAIN := {1: 143.2, 2: 103.5, 3: 89.1, 4: 84.0}
const REF_SM := {1: 148.9, 2: 111.7, 3: 98.5, 4: 93.6}

var main_path: TrackPath
var sm_path: TrackPath
var main_rb: TrackBuilder.Ribbon
var link_rb: TrackBuilder.Ribbon
var tabletop: TrackProfile
var tabletop_s := 0.0
var pit_s0 := 0.0
var pit_s1 := 0.0
var _yc := PackedFloat32Array()
var _camber := PackedFloat32Array()
var _rect := Rect2(-385, -300, 790, 540)


func venue_id() -> StringName:
	return &"race_circuit"


func venue_title() -> String:
	return "Ironbark Park Circuit"


## Gentle hills: a crest in the north-east, a rise in the west, a dip in the
## infield; flat along the main straight and at the edge of the venue.
func terrain(x: float, z: float) -> float:
	var h := 9.0 * exp(-((x - 160.0) * (x - 160.0) + (z + 160.0) * (z + 160.0)) / 24200.0)
	h += 4.0 * exp(-((x + 170.0) * (x + 170.0) + (z + 40.0) * (z + 40.0)) / 16200.0)
	h += 2.6 - 2.5 * exp(-((x - 110.0) * (x - 110.0) + (z - 10.0) * (z - 10.0)) / 9800.0)
	h *= 1.0 - smoothstep(70.0, 125.0, z)
	var edge := minf(minf(x - _rect.position.x, _rect.end.x - x), minf(z - _rect.position.y, _rect.end.y - z))
	return h * smoothstep(0.0, 60.0, edge)


func _build(info: VenueInfo) -> void:
	builder.chunk_rows = 120
	main_path = TrackPath.from_polygon(PackedVector2Array(MAIN_PTS), PackedFloat32Array(MAIN_RADII), true, DS, 7.0, Vector2(0, 150))
	main_path.set_elevation(terrain)
	_smooth_elevation(main_path, 6)
	_build_main()
	_build_link()
	builder.build_ground(_rect, CELL, terrain, TrackBuilder.GRASS, 0.45, 0.12)
	_dress()
	_fill_info(info)


static func _smooth_elevation(path: TrackPath, half: int) -> void:
	var src := PackedFloat32Array()
	src.resize(path.n)
	for i in path.n:
		src[i] = path.pos[i].y
	for i in path.n:
		var acc := 0.0
		for k in range(-half, half + 1):
			acc += src[path.wrap_i(i + k)]
		path.pos[i].y = acc / float(2 * half + 1)


func _build_main() -> void:
	var path := main_path
	var n := path.n
	var kerb_l := PackedFloat32Array()
	var kerb_r := PackedFloat32Array()
	var trap_l := PackedFloat32Array()
	var trap_r := PackedFloat32Array()
	for arr: PackedFloat32Array in [kerb_l, kerb_r, trap_l, trap_r, _camber, _yc]:
		arr.resize(n)
	pit_s0 = path.length - 215.0
	pit_s1 = 215.0
	for i in n:
		var s := i * path.ds
		_yc[i] = path.pos[i].y
		var cam := 0.0
		for k in MAIN_PTS.size():
			var right_turn := path.corner_turn[k] > 0.0
			var sgn := 1.0 if right_turn else -1.0
			cam += sgn * deg_to_rad(MAIN_BANK[k]) * path.window(s, path.corner_s0[k], path.corner_s1[k], 22.0)
			# apex kerb on the inside, exit kerb on the outside
			var apex := path.window(s, path.corner_s0[k] - 4.0, path.corner_s1[k] + 4.0, 3.0)
			var exit := path.window(s, path.corner_mid[k] + 2.0, path.corner_s1[k] + 22.0, 3.0)
			var entry := path.window(s, path.corner_s0[k] - 22.0, path.corner_s0[k] + 3.0, 3.0)
			var outside := maxf(exit, entry)
			if right_turn:
				kerb_r[i] = maxf(kerb_r[i], apex)
				kerb_l[i] = maxf(kerb_l[i], outside)
			else:
				kerb_l[i] = maxf(kerb_l[i], apex)
				kerb_r[i] = maxf(kerb_r[i], outside)
			if MAIN_TRAP[k]:
				var trap := path.window(s, path.corner_s0[k] - 35.0, path.corner_s1[k] + 12.0, 18.0)
				if right_turn:
					trap_l[i] = maxf(trap_l[i], trap)
				else:
					trap_r[i] = maxf(trap_r[i], trap)
		_camber[i] = cam
	var cols := 15
	var rb := TrackBuilder.Ribbon.new(path, cols, "RaceMain")
	rb.core_from = 1
	rb.core_to = cols - 2
	var red := Color(0.80, 0.10, 0.08)
	var white := Color(0.90, 0.90, 0.88)
	for i in n:
		var s := i * path.ds
		var y := _yc[i]
		var slope := -tan(_camber[i])         # dh/du
		var pit := path.window(s, pit_s0 + 55.0, pit_s1 - 55.0, 55.0)
		var kl := KERB_W * kerb_l[i]
		var kr := KERB_W * kerb_r[i]
		var e_l := -HALF_W
		var e_r := HALF_W
		var us := PackedFloat32Array()
		us.resize(cols)
		us[7] = 0.0
		us[6] = e_l
		us[5] = e_l - EDGE_LINE
		us[4] = us[5] - kl
		us[3] = us[4] - PIT_SEP * pit
		us[2] = us[3] - PIT_W * pit
		us[1] = us[2] - (RUNOFF_W + TRAP_W * trap_l[i])
		us[0] = us[1] - APRON_W
		us[8] = e_r
		us[9] = e_r + EDGE_LINE
		us[10] = us[9] + kr
		us[11] = us[10]
		us[12] = us[11] + RUNOFF_W + TRAP_W * trap_r[i]
		us[13] = us[12] + APRON_W
		# left side has one more column (pit lane): shift so both steps exist
		# columns: 0 apron | 1 runoff out | 2 runoff in (low) | 3 pit out | 4 pit in | 5 kerb out | 6 line out | 7 edge L | 8 centre
		#          9 edge R | 10 line out | 11 kerb out | 12 runoff in (low) | 13 runoff out | 14 apron
		var lat := PackedFloat32Array([us[0], us[1], us[2], us[2], us[3], us[4], us[5], us[6], 0.0, us[8], us[9], us[10], us[11], us[12], us[13]])
		for j in cols:
			var u := rb.clamped(i, lat[j])
			var h := y + slope * u
			if j == 2:
				h -= 0.03
			elif j == 12:
				h -= 0.03
			elif j == 1:
				h += -0.03 - 0.05 * absf(u - lat[2])
			elif j == 13:
				h += -0.03 - 0.05 * absf(u - lat[12])
			elif j == 0 or j == 14:
				var p := path.pos[i]
				var r := path.right[i]
				h = terrain(p.x + r.x * u, p.z + r.y * u) - 0.02
			rb.set_col(i, j, u, h)
		var stripe := red if (i / 2) % 2 == 0 else white
		rb.set_band(i, 0, TrackBuilder.GRASS)
		rb.set_band(i, 1, TrackBuilder.GRAVEL if trap_l[i] > 0.5 else TrackBuilder.GRASS)
		rb.set_band(i, 2, TrackBuilder.GRASS)
		rb.set_band(i, 3, TrackBuilder.ASPHALT, Color(0.25, 0.25, 0.27))
		rb.set_band(i, 4, TrackBuilder.ASPHALT if pit < 0.999 else TrackBuilder.GRASS)
		rb.set_band(i, 5, TrackBuilder.PAINT, stripe)
		rb.set_band(i, 6, TrackBuilder.PAINT, white)
		rb.set_band(i, 7, TrackBuilder.ASPHALT)
		rb.set_band(i, 8, TrackBuilder.ASPHALT)
		rb.set_band(i, 9, TrackBuilder.PAINT, white)
		rb.set_band(i, 10, TrackBuilder.PAINT, stripe)
		rb.set_band(i, 11, TrackBuilder.GRASS)
		rb.set_band(i, 12, TrackBuilder.GRAVEL if trap_r[i] > 0.5 else TrackBuilder.GRASS)
		rb.set_band(i, 13, TrackBuilder.GRASS)
	main_rb = rb
	builder.build_ribbon(rb)
	_trap_l = trap_l
	_trap_r = trap_r

var _trap_l := PackedFloat32Array()
var _trap_r := PackedFloat32Array()


## Height of the main road plane (extended sideways) at a point.
func _main_plane(x: float, z: float) -> Vector2:
	var q := main_path.nearest_xz(Vector2(x, z))
	var i := main_path.wrap_i(int(round(q.x)))
	return Vector2(_yc[i] - tan(_camber[i]) * q.y, absf(q.y))


## (height, lateral offset, surface id) of the main ribbon at a point; z = -1
## outside its footprint.
func _main_surface(x: float, z: float) -> Vector3:
	var q := main_path.nearest_xz(Vector2(x, z))
	var ext := main_rb.half_extent(main_path.wrap_i(int(round(q.x))))
	if q.y < ext.x or q.y > ext.y:
		return Vector3(0.0, q.y, -1.0)
	return Vector3(main_rb.height_at(q.x, q.y), q.y, float(main_rb.surface_at(q.x, q.y)))


func _build_link() -> void:
	# Supermoto layout = main corners 0..2, the dirt link, main corners 6..8.
	var pts := PackedVector2Array([MAIN_PTS[0], MAIN_PTS[1], MAIN_PTS[2]])
	var radii := PackedFloat32Array([MAIN_RADII[0], MAIN_RADII[1], MAIN_RADII[2]])
	for k in LINK_PTS.size():
		pts.append(LINK_PTS[k])
		radii.append(LINK_RADII[k])
	for k in [6, 7, 8]:
		pts.append(MAIN_PTS[k])
		radii.append(MAIN_RADII[k])
	sm_path = TrackPath.from_polygon(pts, radii, true, 0.5, 5.0, Vector2(0, 150))
	var path := sm_path
	var i_from := int((path.corner_s0[3] - 6.0) / path.ds)
	var i_to := int((path.corner_s1[8] + 6.0) / path.ds)
	# tabletop on the first dirt straight
	tabletop = TrackProfile.tabletop(0.8, 16.0, 4.0, 14.0, 7.0, 0.4, 3.0, 8.0)
	tabletop_s = path.corner_s1[3] + 38.0
	var cols := 9
	var rb := TrackBuilder.Ribbon.new(path, cols, "RaceLink", i_from, i_to - i_from + 1)
	rb.core_from = 1
	rb.core_to = cols - 2
	var lat := PackedFloat32Array([-LINK_HALF - 2.0 - 11.0, -LINK_HALF - 2.0, -LINK_HALF, -LINK_HALF * 0.5, 0.0, LINK_HALF * 0.5, LINK_HALF, LINK_HALF + 2.0, LINK_HALF + 2.0 + 11.0])
	for k in rb.rows:
		var st := rb.station(k)
		var s := st * path.ds
		var c := path.pos[st]
		var r := path.right[st]
		var plane := _main_plane(c.x, c.z)
		var w := smoothstep(HALF_W + 5.0, HALF_W + 26.0, plane.y)
		var y := lerpf(plane.x - 0.015, terrain(c.x, c.z), w) + tabletop.height(s - tabletop_s) * w
		for j in cols:
			var u := rb.clamped(k, lat[j])
			var x := c.x + r.x * u
			var z := c.z + r.y * u
			var h := y
			var dirt := j >= 2 and j <= 6
			if j == 1 or j == 7:
				h = y - 0.12
			elif j == 0 or j == 8:
				h = terrain(x, z) - 0.02
			# Layering against the main ribbon's real surface: under the
			# tarmac / kerbs, on top of its grass and gravel.
			var ms := _main_surface(x, z)
			if ms.z >= 0.0:
				if int(ms.z) == TrackBuilder.GRASS or int(ms.z) == TrackBuilder.GRAVEL:
					if dirt:
						h = maxf(h, ms.x + 0.02)
				else:
					h = minf(h, ms.x - (0.02 if dirt else 0.07))
			rb.set_col(k, j, u, h)
			if j == 4:
				path.pos[st].y = h
		for j in cols - 1:
			rb.set_band(k, j, TrackBuilder.HARDPACK if j >= 2 and j <= 5 else TrackBuilder.GRASS)
	link_rb = rb
	builder.build_ribbon(rb)


func _dress() -> void:
	var path := main_path
	var rb := main_rb
	var white := Color(0.92, 0.92, 0.9)
	# start / finish, grid, pit entry / exit lines
	builder.add_chequer(rb, 0.0, -HALF_W, HALF_W, 1.0, 0.5)
	for slot in 12:
		var s := -9.0 - slot * 8.0 + path.length
		var u := -2.4 if slot % 2 == 0 else 2.4
		builder.add_strip(rb, s, s + 0.15, u - 1.1, u + 1.1, white)
		builder.add_strip(rb, s - 1.6, s, u - 1.1, u - 0.95, white)
		builder.add_strip(rb, s - 1.6, s, u + 0.95, u + 1.1, white)
	builder.add_gantry(rb, 2.0, -HALF_W - 1.6, HALF_W + 1.6, Color(0.12, 0.12, 0.14), 6.0)
	# pit lane: wall, speed-limit lines, building
	var u_sep := -(HALF_W + EDGE_LINE + PIT_SEP * 0.5)
	var u_pit := -(HALF_W + EDGE_LINE + PIT_SEP + PIT_W * 0.5)
	var s_a := pit_s0 + 112.0
	var s_b := pit_s1 - 112.0 + path.length
	var count := int((s_b - s_a) / 2.5)
	for i in count:
		var s := s_a + (i + 0.5) * 2.5
		if absf(path.delta_s(s, 0.0)) < 6.0:
			continue
		var xf := path.frame(s, u_sep)
		xf.origin.y = rb.height_at(path.wrap_s(s) / path.ds, u_sep) + 0.45
		builder.add_box(xf, Vector3(0.5, 0.9, 2.5), Color(0.72, 0.72, 0.70) if i % 2 == 0 else Color(0.78, 0.2, 0.15), true)
	for s: float in [s_a, s_b]:
		builder.add_strip(rb, s, s + 0.3, u_pit - PIT_W * 0.5, u_pit + PIT_W * 0.5, Color(0.95, 0.8, 0.1))
	for bay in 10:
		var s := s_a + 30.0 + bay * 14.0
		builder.add_strip(rb, s, s + 0.12, u_pit - PIT_W * 0.5, u_pit - 0.3, white)
	var bxf := path.frame((s_a + s_b) * 0.5, u_pit - PIT_W * 0.5 - 7.5)
	bxf.origin.y = 2.4
	builder.add_box(bxf, Vector3(8.0, 5.0, 150.0), Color(0.62, 0.63, 0.66), true)
	builder.add_box(bxf * Transform3D(Basis.IDENTITY, Vector3(0, 2.8, 0)), Vector3(9.5, 0.5, 152.0), Color(0.25, 0.27, 0.32))
	# tyre walls behind the gravel traps, marshal posts, flags
	for k in MAIN_PTS.size():
		var right_turn := path.corner_turn[k] > 0.0
		var side := -1.0 if right_turn else 1.0
		var mid := path.corner_mid[k]
		var off := HALF_W + EDGE_LINE + KERB_W + RUNOFF_W + (TRAP_W if MAIN_TRAP[k] else 0.0) - 0.8
		if MAIN_TRAP[k]:
			builder.add_tyre_wall(rb, path.corner_s0[k] - 14.0, path.corner_s1[k] + 2.0, side * off)
		var mxf := path.frame(mid, side * (off + 3.0))
		mxf.origin.y = builder.ground_height(mxf.origin.x, mxf.origin.z)
		builder.add_marshal_post(mxf)
		builder.add_flag_pole(mxf.origin + Vector3(1.6, 0, 1.6), Color(0.95, 0.8, 0.1))
	# spectators along the outside of the main straight and the sweeper
	var u_spec := HALF_W + EDGE_LINE + RUNOFF_W + 3.0
	builder.add_fence(rb, path.length - 190.0, path.length + 190.0, u_spec - 1.0, 1.2, Color(0.8, 0.8, 0.82), 4.0)
	builder.add_spectator_strip(rb, path.length - 180.0, path.length + 180.0, u_spec, u_spec + 9.0)
	var s_sw := path.corner_mid[2]
	builder.add_fence(rb, s_sw - 50.0, s_sw + 60.0, u_spec - 1.0, 1.2, Color(0.8, 0.8, 0.82), 4.0)
	builder.add_spectator_strip(rb, s_sw - 45.0, s_sw + 55.0, u_spec, u_spec + 8.0)
	# dirt link: hay bales at its corners, a marshal post
	for k in [4, 5, 6, 7]:
		var side := -1.0 if sm_path.corner_turn[k] > 0.0 else 1.0
		builder.add_hay_bales(link_rb, sm_path.corner_s0[k], sm_path.corner_s1[k], side * (LINK_HALF + 1.2))
	var lxf := sm_path.frame(tabletop_s + 8.0, LINK_HALF + 5.0)
	lxf.origin.y = builder.ground_height(lxf.origin.x, lxf.origin.z)
	builder.add_marshal_post(lxf)
	builder.add_label("IRONBARK PARK", rb.surface_point(2.0, 0.0, 7.6), 160)


func _fill_info(info: VenueInfo) -> void:
	var path := main_path
	var hf := func(s: float, lateral: float) -> float: return main_rb.height_at(path.wrap_s(s) / path.ds, lateral)
	var hw := func(_s: float) -> float: return HALF_W + EDGE_LINE + KERB_W
	var s1 := (path.corner_s1[2] + path.corner_s0[3]) * 0.5
	var s2 := (path.corner_s1[6] + path.corner_s0[7]) * 0.5
	var l := make_layout(&"main", "Full circuit", path, hf, hw, PackedFloat32Array([0.0, s1, s2]), 2.0 * HALF_W + 4.0, TRAP_S, 1.0, 14.0)
	l.medal_times = medals_from(REF_MAIN)
	l.purse = PackedInt32Array([2500, 1000, 400])
	l.ai = {"lat_g": [0.42, 0.50, 0.56, 0.56], "brake_g": [0.25, 0.40, 0.50, 0.50], "top": [13.0, 22.0, 31.0, 38.0], "mu": 0.85, "zones": []}
	info.layouts[&"main"] = l
	# supermoto
	var sp := sm_path
	var shf := func(s: float, lateral: float) -> float:
		var sf := sp.wrap_s(s) / sp.ds
		var p := sp.point(s, lateral)
		var pl := _main_plane(p.x, p.z)
		if link_rb.row_of(sf) >= 0.0 and pl.y > HALF_W + EDGE_LINE + 0.2:
			return link_rb.height_at(sf, lateral)
		var q := path.nearest_xz(Vector2(p.x, p.z))
		return main_rb.height_at(q.x, q.y)
	var shw := func(s: float) -> float:
		return LINK_HALF + 0.5 if link_rb.row_of(sp.wrap_s(s) / sp.ds) >= 0.0 else HALF_W + EDGE_LINE + KERB_W
	var g1 := sp.corner_s1[3] + 12.0
	var g2 := sp.corner_s1[8] + 25.0
	var sl := make_layout(&"supermoto", "Supermoto", sp, shf, shw, PackedFloat32Array([0.0, g1, g2]), 2.0 * HALF_W + 4.0, TRAP_S, 1.0, 14.0)
	sl.gates[1].width = 2.0 * LINK_HALF + 3.0
	sl.medal_times = medals_from(REF_SM)
	sl.purse = PackedInt32Array([2000, 800, 300])
	var dirt0 := sp.corner_s0[3]
	var dirt1 := sp.corner_s1[8]
	var lip := tabletop_s + float(tabletop.marks.lip)
	sl.ai = {"lat_g": [0.42, 0.50, 0.56, 0.56], "brake_g": [0.25, 0.40, 0.50, 0.50], "top": [13.0, 22.0, 31.0, 38.0], "mu": 0.85,
			"zones": [{"s0": dirt0, "s1": dirt1, "g": 0.72}, {"s0": lip - 14.0, "s1": lip + 1.0, "v": [7.0, 10.5, 10.5, 10.5]}]}
	info.layouts[&"supermoto"] = sl
	info.default_layout = &"main"
	info.spawn_points = [l.spawn, spawn_at(path, hf, pit_s0 + 130.0, -(HALF_W + EDGE_LINE + PIT_SEP + PIT_W * 0.5)),
			spawn_at(sp, shf, dirt0 + 30.0, 0.0)]
	info.bounds = AABB(Vector3(_rect.position.x, -2.0, _rect.position.y), Vector3(_rect.size.x, 22.0, _rect.size.y))
	info.recommended_tiers = PackedInt32Array([2, 3, 4])
	# pit lane: speed limit zone + lane for the road graph
	var u_pit := -(HALF_W + EDGE_LINE + PIT_SEP + PIT_W * 0.5)
	var poly := PackedVector3Array()
	var lane := PackedVector3Array()
	var s_a := pit_s0 + 112.0
	var s_b := pit_s1 - 112.0 + path.length
	var steps := int((s_b - s_a) / 10.0)
	for i in steps + 1:
		poly.append(main_rb.surface_point(s_a + (s_b - s_a) * i / steps, u_pit + PIT_W * 0.5))
	for i in steps + 1:
		poly.append(main_rb.surface_point(s_b - (s_b - s_a) * i / steps, u_pit - PIT_W * 0.5))
	info.speed_zones.append({"name": "Pit lane", "limit": 60.0 / 3.6, "polygon": poly})
	var s := pit_s0
	while s <= pit_s1 + path.length:
		var pit := path.window(s, pit_s0 + 55.0, pit_s1 - 55.0, 55.0)
		lane.append(main_rb.surface_point(s, lerpf(-HALF_W * 0.5, u_pit, pit)))
		s += 5.0
	info.road_graph_patch = {
		"nodes": [l.line[0], lane[0], lane[lane.size() - 1]],
		"edges": [
			{"from": 0, "to": 0, "points": l.line, "width": 2.0 * HALF_W, "surface": 0, "speed_limit": 60.0, "kind": "track", "oneway": true},
			{"from": 1, "to": 2, "points": lane, "width": PIT_W, "surface": 0, "speed_limit": 60.0 / 3.6, "kind": "pit_lane", "oneway": true},
			{"from": 0, "to": 0, "points": sl.line, "width": 2.0 * LINK_HALF, "surface": 4, "speed_limit": 40.0, "kind": "track_supermoto", "oneway": true},
		]}
	info.features.append(feature_row("Supermoto tabletop", tabletop, tabletop_s, link_rb.surface_point(tabletop_s + tabletop.length * 0.5, 0.0)))
	info.stats["lap_length"] = path.length
	info.stats["supermoto_length"] = sp.length
	info.stats["station_m"] = DS
	info.stats["elevation_range"] = _elevation_range()


func _elevation_range() -> Vector2:
	var lo := INF
	var hi := -INF
	for v in _yc:
		lo = minf(lo, v)
		hi = maxf(hi, v)
	return Vector2(lo, hi)

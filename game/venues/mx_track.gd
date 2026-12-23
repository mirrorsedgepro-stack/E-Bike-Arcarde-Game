class_name MxTrack
extends VenueBuilder
## Motocross track: ~1.2 km of red clay (Hardpack) over a hillside, 7 m wide.
## Anticlockwise. Start straight + small tabletop, bermed first corner (180),
## whoops + a long low "scrub" tabletop, a rutted right-hand 180, the big
## double (roll-around lane on the right) and a step-down, a rutted left, an
## uphill step-up (ramp lane on the right), a sand section on the plateau, an
## off-camber right, the big tabletop, a downhill jump with a long landing
## and a triple that can be rolled.
##
## Local frame: start straight at z = +105 heading +x; about 355 m x 310 m.

const DS := 0.5
const HALF_W := 3.5
const SHOULDER := 1.5
const APRON := 9.0
const CELL := 3.0
const N_IN := 9                  # columns edge to edge
const N_WALL := 3
const RUT_HALF := 0.17
const RUT_DEPTH := 0.12

const PTS: Array[Vector2] = [Vector2(-125, 105), Vector2(96, 105), Vector2(96, 73), Vector2(-96, 73), Vector2(-96, 41),
		Vector2(130, 41), Vector2(130, -85), Vector2(50, -85), Vector2(-10, -115), Vector2(-125, -95)]
const RADII: Array[float] = [14, 16, 16, 16, 16, 14, 14, 18, 18, 14]
## Per corner: berm amount 0..1, camber deg (inside low; negative = off-camber), rut 0/1.
const BERM: Array[float] = [0.7, 1.0, 1.0, 1.0, 1.0, 0.6, 0.7, 0.0, 0.4, 0.8]
const CAMBER: Array[float] = [6, 10, 10, 10, 10, 5, 6, -6, 3, 7]
const RUT: Array[float] = [0, 0, 0, 1, 1, 1, 0, 0, 0, 1]

## Tabletop set: S (0.9 m lip @ 18 deg, 5 m table, ~0.7 s of air at 10 m/s),
## M (1.4 m @ 20 deg, 9 m table, ~1.0 s at 12.5 m/s) and L below (~1.25 s at
## 14.4 m/s). JUMP_SPEEDS = the take-off speeds (m/s along the face) the
## landings are matched to; venue_build_test checks the predicted landings.
const TABLETOP_L := {"lip_height": 2.6, "lip_angle_deg": 24.0, "radius": 14.0, "design_speed": 14.4, "knuckle_radius": 8.0,
		"table_drop": 0.1, "back_angle_deg": 40.0}
const JUMP_SPEEDS := {"Tabletop S": [9.6, 10.0], "Tabletop M (scrub)": [12.2, 12.8], "Tabletop L": [14.4]}

## Scripted-rider reference laps (s) per tier, from `venue_ride_test -- --refs`;
## medal targets are gold 0.97x, silver 1.08x, bronze 1.25x of these.
const REF_LAPS := {1: 202.4, 2: 152.5, 3: 140.1, 4: 124.5}

var path: TrackPath
var rb: TrackBuilder.Ribbon
## [s0, profile, u0, u1, bypass profile or null, name]
var features: Array = []
var sand_s0 := 0.0
var sand_s1 := 0.0
var _rect := Rect2(-176, -160, 356, 312)
var _wide := []                  # [s0, s1, extra right width]


func venue_id() -> StringName:
	return &"mx_track"


func venue_title() -> String:
	return "Red Gum MX"


## A hillside to the north (z < -5) with a plateau on top, gentle swells elsewhere.
func terrain(x: float, z: float) -> float:
	var h := 8.0 * (1.0 - smoothstep(-70.0, -5.0, z))
	# +0.6: the ground under the track is cut 0.45 m low and must stay above a
	# host map's flat ground at y = 0
	h += 0.6 + 0.9 * (1.0 + sin(x * 0.033 + 0.6) * sin(z * 0.041))
	var edge := minf(minf(x - _rect.position.x, _rect.end.x - x), minf(z - _rect.position.y, _rect.end.y - z))
	return h * smoothstep(0.0, 35.0, edge)


func _straight(k: int, d: float) -> float:
	return path.corner_s1[k] + d


func _add(feature_name: String, prof: TrackProfile, s0: float, u0 := -99.0, u1 := 99.0, bypass: TrackProfile = null) -> void:
	features.append([path.wrap_s(s0), prof, u0, u1, bypass, feature_name])
	if bypass != null:
		_wide.append([s0 - 6.0, s0 + prof.length + 6.0, 2.2])


func _build(info: VenueInfo) -> void:
	builder.palette[TrackBuilder.HARDPACK] = Color(0.60, 0.31, 0.19)
	builder.palette[TrackBuilder.MUD] = Color(0.30, 0.17, 0.11)
	builder.palette[TrackBuilder.GRASS] = Color(0.33, 0.44, 0.20)
	builder.chunk_rows = 160
	path = TrackPath.from_polygon(PackedVector2Array(PTS), PackedFloat32Array(RADII), true, DS, 2.5, Vector2(-85, 105))
	path.set_elevation(terrain)
	RaceCircuit._smooth_elevation(path, 5)

	# --- features (distances from the exit of a corner)
	_add("Tabletop S", TrackProfile.tabletop(0.9, 18.0, 5.0, 12.0), _straight(0, 105.0))
	_add("Whoops", TrackProfile.rollers(12, 3.4, 0.42, 1.0), _straight(2, 22.0))
	_add("Tabletop M (scrub)", TrackProfile.tabletop(1.4, 20.0, 9.0, 15.0), _straight(2, 86.0))
	var dbl := TrackProfile.double_jump(2.0, 26.0, 13.0, 1.8, 14.0)
	_add("Big double", dbl, _straight(4, 50.0), -99.0, 1.7, TrackProfile.rollers(2, dbl.length * 0.5, 0.55))
	_add("Step-down", TrackProfile.step_down(1.7, 8.0, 6.0, 0.7, 14.0), _straight(4, 108.0))
	var su := TrackProfile.step_up(1.3, 28.0, 4.5, 2.2, 9.0)
	var su_ramp := TrackProfile.from_points(PackedVector2Array([Vector2(0, 0), Vector2(0.6, 0), Vector2(float(su.marks.clear), 2.2),
			Vector2(float(su.marks.land_end), 2.2), Vector2(su.length - 1.1, 0), Vector2(su.length, 0)]), PackedFloat32Array([0, 8, 8, 12, 14, 0]))
	_add("Step-up", su, _straight(5, 18.0), -99.0, 1.7, su_ramp)
	# the big one: landing fitted to the tier 4 lap speed (JumpKit), 15 m table
	_add("Tabletop L", JumpKit.track_profile(JumpKit.fit_landing(TABLETOP_L, 10.0, 0.5, 0.5), &"tabletop"), _straight(8, 26.0))
	_add("Downhill kicker", TrackProfile.kicker(0.9, 14.0, 10.0, 30.0, 0.3), _straight(9, 6.0))
	_add("Triple", TrackProfile.triple(1.4, 22.0, 8.5, 14.0), _straight(9, 100.0))
	sand_s0 = _straight(6, 14.0)
	sand_s1 = _straight(6, 54.0)

	_build_ribbon()
	builder.build_ribbon(rb)
	builder.build_ground(_rect, CELL, terrain, TrackBuilder.GRASS, 0.45, 0.12)
	_dress()
	_fill_info(info)


func feature_height(s: float, u: float) -> float:
	var h := 0.0
	for f: Array in features:
		var d := path.delta_s(s, f[0])
		var prof: TrackProfile = f[1]
		if d <= 0.0 or d >= prof.length:
			continue
		var m := TrackBuilder.lane_mask(u, f[2], f[3], 0.8)
		h += prof.height(d) * m
		if f[4] != null and m < 1.0:
			h += (f[4] as TrackProfile).height(d) * (1.0 - m)
	return h


func _build_ribbon() -> void:
	var n := path.n
	var cols := N_IN + 2 * N_WALL + 4
	rb = TrackBuilder.Ribbon.new(path, cols, "MX")
	rb.core_from = 1
	rb.core_to = cols - 2
	var dark := builder.palette[TrackBuilder.HARDPACK].darkened(0.18)
	for i in n:
		var s := i * path.ds
		var y := path.pos[i].y
		var berm := 0.0
		var cam := 0.0
		var rut := 0.0
		var turn_sign := 0.0
		for k in PTS.size():
			var w := path.window(s, path.corner_s0[k], path.corner_s1[k], 7.0)
			if w <= 0.0:
				continue
			var sgn := 1.0 if path.corner_turn[k] > 0.0 else -1.0
			berm = maxf(berm, BERM[k] * w)
			cam += sgn * deg_to_rad(CAMBER[k]) * w
			rut = maxf(rut, RUT[k] * path.window(s, path.corner_s0[k] + 2.0, path.corner_s1[k] - 2.0, 4.0))
			if w > absf(turn_sign):
				turn_sign = sgn * w
		var inside := 1.0 if turn_sign >= 0.0 else -1.0       # side of the inside edge (+ = right)
		var wide := 0.0
		for z: Array in _wide:
			wide = maxf(wide, z[2] * path.window(s, z[0], z[1], 8.0))
		var e_l := -HALF_W
		var e_r := HALF_W + wide
		var slope := -tan(cam)
		# interior columns, with four of them gathered into the rut on the inside third
		var us := PackedFloat32Array()
		var dip := PackedFloat32Array()
		us.resize(N_IN)
		dip.resize(N_IN)
		for j in N_IN:
			us[j] = lerpf(e_l, e_r, float(j) / (N_IN - 1))
		var rut_first := -1
		if rut > 0.0:
			var uc := inside * (HALF_W - 1.5)
			rut_first = 4 if inside > 0.0 else 1
			var target := [uc - RUT_HALF - 0.14, uc - RUT_HALF, uc + RUT_HALF, uc + RUT_HALF + 0.14]
			for q in 4:
				us[rut_first + q] = lerpf(us[rut_first + q], target[q], rut)
			dip[rut_first + 1] = RUT_DEPTH * rut
			dip[rut_first + 2] = RUT_DEPTH * rut
		# berm wall beyond the outside edge
		var wall := TrackBuilder.bank_profile(N_WALL + 1, 2.7 * berm, absf(cam), deg_to_rad(42.0) * berm, 1.0)
		var wu: PackedFloat32Array = wall[0]
		var wh: PackedFloat32Array = wall[1]
		var lat := PackedFloat32Array()
		var hgt := PackedFloat32Array()
		lat.resize(cols)
		hgt.resize(cols)
		var base := N_WALL + 2
		for j in N_IN:
			lat[base + j] = us[j]
			hgt[base + j] = y + slope * us[j] + feature_height(s, us[j]) - dip[j]
		var h_l := hgt[base]
		var h_r := hgt[base + N_IN - 1]
		for q in range(1, N_WALL + 1):
			var out_l := wu[q] if inside > 0.0 else 0.0     # outside = left when the inside is right
			var out_r := wu[q] if inside < 0.0 else 0.0
			lat[base - q] = e_l - out_l
			hgt[base - q] = h_l + (wh[q] if inside > 0.0 else 0.0)
			lat[base + N_IN - 1 + q] = e_r + out_r
			hgt[base + N_IN - 1 + q] = h_r + (wh[q] if inside < 0.0 else 0.0)
		lat[1] = lat[2] - SHOULDER
		hgt[1] = minf(hgt[2], h_l + 0.4) - 0.3 - 0.5 * maxf(0.0, hgt[2] - h_l)
		lat[cols - 2] = lat[cols - 3] + SHOULDER
		hgt[cols - 2] = minf(hgt[cols - 3], h_r + 0.4) - 0.3 - 0.5 * maxf(0.0, hgt[cols - 3] - h_r)
		lat[0] = lat[1] - APRON
		lat[cols - 1] = lat[cols - 2] + APRON
		for j in cols:
			var u := rb.clamped(i, lat[j])
			if j == 0 or j == cols - 1:
				var p := path.pos[i]
				var r := path.right[i]
				hgt[j] = terrain(p.x + r.x * u, p.z + r.y * u) - 0.02
			rb.set_col(i, j, u, hgt[j])
		var sand := path.window(s, sand_s0, sand_s1, 0.0) > 0.0
		for j in cols - 1:
			var sf := TrackBuilder.HARDPACK
			var tint := Color(0, 0, 0, 0)
			if j == 0 or j == cols - 2:
				sf = TrackBuilder.GRASS
			elif j == 1 or j == cols - 3:
				tint = dark
			elif j >= base and j < base + N_IN - 1:
				if sand:
					sf = TrackBuilder.SAND
				var q := j - base
				if rut_first >= 0 and rut > 0.5 and q >= rut_first and q <= rut_first + 2:
					sf = TrackBuilder.MUD
			rb.set_band(i, j, sf, tint)


func _dress() -> void:
	var white := Color(0.92, 0.92, 0.9)
	var s_start := 2.0
	builder.add_strip(rb, s_start, s_start + 0.4, -HALF_W, HALF_W, white, TrackBuilder.HARDPACK, 0.01)
	builder.add_gantry(rb, s_start, -HALF_W - 2.2, HALF_W + 2.2, Color(0.75, 0.12, 0.08), 5.0)
	# start gate pads behind the line
	for slot in 8:
		var u := -3.0 + slot * 0.86
		builder.add_strip(rb, path.length - 16.0, path.length - 15.7, u - 0.3, u + 0.3, white, TrackBuilder.HARDPACK, 0.01)
	# hay bales on the outside of the corners, fences along the straights
	for k in PTS.size():
		var side := -1.0 if path.corner_turn[k] > 0.0 else 1.0
		var off := HALF_W + 2.7 * BERM[k] + SHOULDER + 0.6
		if BERM[k] < 0.5:
			builder.add_hay_bales(rb, path.corner_s0[k] - 3.0, path.corner_s1[k] + 3.0, side * off)
		var mxf := path.frame(path.corner_mid[k], side * (off + 4.0))
		mxf.origin.y = builder.ground_height(mxf.origin.x, mxf.origin.z)
		builder.add_marshal_post(mxf)
	for f: Array in features:
		var prof: TrackProfile = f[1]
		var s_mid: float = f[0] + float(prof.marks.get("lip", prof.length * 0.5))
		var p := rb.path.point(s_mid, -(HALF_W + SHOULDER + 1.5))
		p.y = builder.ground_height(p.x, p.z)
		builder.add_flag_pole(p, Color(0.95, 0.8, 0.1), 3.5)
		if prof.kind != &"rollers":
			var mxf := path.frame(s_mid + 6.0, -(HALF_W + SHOULDER + 5.0))
			mxf.origin.y = builder.ground_height(mxf.origin.x, mxf.origin.z)
			builder.add_marshal_post(mxf)
	# spectator areas: outside the start straight, by the big double, on the hill
	var fence := Color(0.8, 0.75, 0.6)
	builder.add_fence(rb, path.length - 30.0, path.length + 150.0, HALF_W + SHOULDER + 3.0, 1.1, fence)
	builder.add_spectator_strip(rb, path.length - 25.0, path.length + 145.0, HALF_W + SHOULDER + 4.0, HALF_W + SHOULDER + 12.0)
	var s_dbl: float = features[3][0]
	builder.add_fence(rb, s_dbl - 10.0, s_dbl + 50.0, HALF_W + SHOULDER + 6.5, 1.1, fence)
	builder.add_spectator_strip(rb, s_dbl - 8.0, s_dbl + 48.0, HALF_W + SHOULDER + 7.5, HALF_W + SHOULDER + 13.0)
	var s_tl: float = features[6][0]
	builder.add_fence(rb, s_tl - 10.0, s_tl + 45.0, HALF_W + SHOULDER + 3.0, 1.1, fence)
	builder.add_spectator_strip(rb, s_tl - 8.0, s_tl + 43.0, HALF_W + SHOULDER + 4.0, HALF_W + SHOULDER + 11.0)
	builder.add_label("RED GUM MX", rb.surface_point(s_start, 0.0, 6.4), 140)


func _fill_info(info: VenueInfo) -> void:
	var hf := func(s: float, lateral: float) -> float: return rb.height_at(path.wrap_s(s) / path.ds, lateral)
	var hw := func(s: float) -> float:
		var wide := 0.0
		for z: Array in _wide:
			wide = maxf(wide, z[2] * path.window(s, z[0], z[1], 8.0))
		return HALF_W + wide + 0.5
	var g1 := _straight(2, 70.0)
	var g2 := _straight(6, 4.0)
	var l := make_layout(&"main", "Full lap", path, hf, hw, PackedFloat32Array([2.0, g1, g2]), 2.0 * HALF_W + 6.0, -1.0, 0.5, 14.0)
	l.medal_times = medals_from(REF_LAPS)
	l.purse = PackedInt32Array([2200, 900, 350])
	var zones: Array = []
	for f: Array in features:
		var prof: TrackProfile = f[1]
		var s0: float = f[0]
		var lip := s0 + float(prof.marks.get("lip", 0.0))
		var name: String = f[5]
		var hint: Dictionary = AI_HINTS.get(name, {})
		if hint.has("v"):
			var past: Variant = hint.get("past", 1.0)
			if past is Array:
				for tr in 4:
					zones.append({"s0": lip - float(hint.get("run", 12.0)), "s1": lip + float(past[tr]), "v": hint["v"], "tiers": [tr + 1]})
			else:
				zones.append({"s0": lip - float(hint.get("run", 12.0)), "s1": lip + float(past), "v": hint["v"]})
		if hint.has("u"):
			zones.append({"s0": s0 - 4.0, "s1": s0 + prof.length + 2.0, "u": hint["u"], "ramp": 14.0})
		if hint.has("after"):
			zones.append({"s0": lip + 1.0, "s1": s0 + prof.length + 6.0, "v": hint["after"]})
	zones.append({"s0": sand_s0 - 6.0, "s1": sand_s1 + 2.0, "v": [5.0, 7.0, 8.0, 8.0]})
	zones.append({"s0": sand_s0 - 14.0, "s1": sand_s1 + 4.0, "g": 0.45})
	l.ai = {"lat_g": [0.36, 0.40, 0.42, 0.42], "brake_g": [0.22, 0.32, 0.36, 0.36], "top": [11.0, 17.0, 20.0, 21.0], "mu": 0.88, "zones": zones}
	info.layouts[&"main"] = l
	info.default_layout = &"main"
	info.spawn_points = [l.spawn, spawn_at(path, hf, _straight(4, 10.0), 0.0), spawn_at(path, hf, _straight(8, 2.0), 0.0)]
	info.bounds = AABB(Vector3(_rect.position.x, -2.0, _rect.position.y), Vector3(ceilf(_rect.size.x / CELL) * CELL, 24.0, ceilf(_rect.size.y / CELL) * CELL))
	info.recommended_tiers = PackedInt32Array([2, 3, 4])
	for f: Array in features:
		var prof: TrackProfile = f[1]
		info.features.append(feature_row(f[5], prof, f[0], rb.surface_point(f[0] + float(prof.marks.get("lip", 0.0)), 0.0),
				{"bypass": f[4] != null, "runup_m": _runup(f[0])}))
	info.road_graph_patch = {"nodes": [l.line[0]], "edges": [
			{"from": 0, "to": 0, "points": l.line, "width": 2.0 * HALF_W, "surface": 4, "speed_limit": 25.0, "kind": "track", "oneway": true}]}
	info.stats["lap_length"] = path.length
	info.stats["station_m"] = DS
	var lo := INF
	var hi := -INF
	for i in path.n:
		lo = minf(lo, path.pos[i].y)
		hi = maxf(hi, path.pos[i].y)
	info.stats["elevation_range"] = Vector2(lo, hi)


## Straight-line distance available before a feature (from the previous corner exit).
func _runup(s0: float) -> float:
	var best := INF
	for k in PTS.size():
		var d := path.delta_s(s0, path.corner_s1[k])
		if d >= 0.0 and d < best:
			best = d
	return best


## Scripted-rider hints per feature: take-off speed per tier (m/s), lateral
## line (m, + = right: the bypass lanes), speed cap after the lip.
const AI_HINTS := {
	"Tabletop S": {"v": [5.0, 9.9, 9.9, 9.9]},
	"Whoops": {"v": [4.5, 6.0, 7.0, 7.0], "run": 6.0, "past": 41.0},
	"Tabletop M (scrub)": {"v": [5.0, 6.0, 12.6, 12.6]},
	"Big double": {"v": [5.0, 6.0, 7.0, 13.4], "u": [4.2, 4.2, 4.2, -0.6], "run": 10.0, "past": [26.0, 26.0, 26.0, 1.0]},
	"Step-down": {"v": [4.5, 5.5, 6.0, 6.0], "run": 22.0, "past": 2.0},
	"Step-up": {"v": [6.0, 8.0, 8.0, 10.6], "u": [4.2, 4.2, 4.2, -0.8]},
	"Tabletop L": {"v": [5.0, 6.0, 6.5, 14.4]},
	"Downhill kicker": {"v": [5.0, 7.0, 8.0, 8.0], "after": [8.0, 10.0, 12.0, 12.0]},
	"Triple": {"v": [4.5, 5.0, 5.5, 5.5], "run": 10.0, "past": 22.0},
}

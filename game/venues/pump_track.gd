class_name PumpTrack
extends VenueBuilder
## Pump track: a clockwise loop of smooth PumpTarmac with roller straights, a
## rhythm section of doubles and two bermed 180s, plus an inner hardpack
## transfer line (S-bend, gap, bermed 180) that short-cuts the loop.
## About 76 m x 40 m with its lawn. Sized for tier 1-2 bikes.
##
##        A: rollers W          junction         rollers E
##   ,--------------------------.----.---------------------------.
##  (  berm 2                    \    `--. transfer (dirt)        )  berm 1
##  (                             )  gap  )  berm T               )
##   `--------------------------'----'---------------------------'
##        B: big rollers        junction       rhythm doubles
##
## Local frame: x along the straights, straight A at z = -11.5 heading +x.

const DS := 0.25
const HALF_W := 1.2
const BASE_H := 0.06
const NB := 16                    # surface columns across (flat + wall)
const WALL_ARC := 2.3             # m of extra surface arc on a full berm
const BERM_TOP_DEG := 66.0
const X_END := 30.0
const Z_ROW := 11.5
const R_BERM := 5.5

## Jump box beside straight B: a small tabletop (pump tarmac) with a fitted
## down-slope landing, ridden in the direction of the straight (-x).
const JUMP_BOX := {"lip_height": 0.7, "lip_angle_deg": 24.0, "radius": 5.0, "design_speed": 6.5, "knuckle_radius": 3.0, "width": 2.2,
		"table_drop": 0.1, "surface": TrackBuilder.PUMP}
const JUMP_BOX_X := -2.0          # foot of the take-off
const JUMP_BOX_Z := 15.1
const JUMP_BOX_Y := -GROUND_SINK + 0.02   # lane and box sit 2 cm proud of the lawn
const JUMP_BOX_RUNUP := 23.0     # paved run-up lane before the foot (the east berm's bank starts beyond it)
const GROUND_SINK := 0.1          # the lawn sits this far below y = 0 (the ribbons' datum)

## Tuning knobs (see docs/VENUES.md).
var roller_amp_a := 0.32
var roller_pitch_a_w := 4.6
var roller_pitch_a_e := 5.0
var roller_amp_b := 0.45
var roller_pitch_b := 5.0
var double_sep := 2.6
var double_pitch := 3.2
var double_amp := 0.45

var main_path: TrackPath
var transfer_path: TrackPath
var main_rb: TrackBuilder.Ribbon
var transfer_rb: TrackBuilder.Ribbon
var main_features: Array = []      # [s0, TrackProfile]
var transfer_features: Array = []
var roller_zones: Array = []       # [s0, s1] on the main loop (pump validation)


func venue_id() -> StringName:
	return &"pump_track"


func venue_title() -> String:
	return "Parkside Pump Track"


func _build(info: VenueInfo) -> void:
	builder.palette[TrackBuilder.HARDPACK] = Color(0.62, 0.47, 0.30)
	builder.chunk_rows = 64
	main_path = TrackPath.from_polygon(
			PackedVector2Array([Vector2(X_END, -Z_ROW), Vector2(X_END, Z_ROW), Vector2(-X_END, Z_ROW), Vector2(-X_END, -Z_ROW)]),
			PackedFloat32Array([R_BERM, R_BERM, R_BERM, R_BERM]), true, DS, 0.75, Vector2(-24.5, -Z_ROW))
	transfer_path = TrackPath.from_polygon(
			PackedVector2Array([Vector2(-5, -Z_ROW), Vector2(-1, -Z_ROW), Vector2(8, -5.5), Vector2(22, -5.5), Vector2(22, 5.5),
					Vector2(8, 5.5), Vector2(-1, Z_ROW), Vector2(-5, Z_ROW)]),
			PackedFloat32Array([0, 7, 7, R_BERM, R_BERM, 7, 7, 0]), false, DS, 0.75)

	# --- main loop features
	_stamp_main(TrackProfile.rollers(3, roller_pitch_a_w, roller_amp_a), -22.0, -Z_ROW, true)
	_stamp_main(TrackProfile.rollers(3, roller_pitch_a_e, roller_amp_a + 0.04), 5.0, -Z_ROW, true)
	var dbl := TrackProfile.pump_double(double_sep, double_pitch, double_amp)
	_stamp_main(dbl, 21.5, Z_ROW, false)
	_stamp_main(dbl, 21.5 - dbl.length - 1.6, Z_ROW, false)
	_stamp_main(TrackProfile.rollers(3, roller_pitch_b, roller_amp_b), -7.0, Z_ROW, true)
	main_rb = _ribbon(main_path, "PumpMain", main_features, TrackBuilder.PUMP, BASE_H, BERM_TOP_DEG, _main_berms())
	builder.build_ribbon(main_rb)

	# --- transfer line (hardpack): gap on the way in, roller on the way out
	var s_gap := transfer_path.corner_s1[2] + 0.3
	transfer_features.append([s_gap, TrackProfile.pump_double(2.2, 2.6, 0.42)])
	transfer_features.append([transfer_path.corner_s1[4] + 0.4, TrackProfile.rollers(1, 3.6, 0.4)])
	transfer_rb = _ribbon(transfer_path, "PumpTransfer", transfer_features, TrackBuilder.HARDPACK, BASE_H - 0.012, 52.0,
			[[transfer_path.corner_s0[3], transfer_path.corner_s1[4]]])
	builder.build_ribbon(transfer_rb)

	var rect := Rect2(-X_END - 8.0, -Z_ROW - 8.0, 2.0 * X_END + 16.0, 2.0 * Z_ROW + 16.0)
	builder.build_ground(rect, 4.0, func(_x: float, _z: float) -> float: return 0.0, TrackBuilder.GRASS, 0.0, GROUND_SINK)

	# --- dressing
	var s_start := 1.0
	builder.add_strip(main_rb, s_start, s_start + 0.3, -HALF_W, HALF_W, Color(0.95, 0.95, 0.92), TrackBuilder.PUMP, 0.006)
	builder.add_gantry(main_rb, s_start, -HALF_W - 4.0, HALF_W + 1.3, Color(0.10, 0.35, 0.65), 3.2)
	for x: float in [-32.0, 32.0]:
		for z: float in [-17.5, 17.5]:
			builder.add_flag_pole(Vector3(x, 0, z), Color(0.95, 0.75, 0.1), 4.0)
	var fence_col := Color(0.35, 0.28, 0.2)
	builder.add_fence(main_rb, main_path.corner_s1[3] + 1.0, main_path.corner_s0[0] - 1.0, -HALF_W - 4.5, 1.0, fence_col)
	builder.add_fence(main_rb, main_path.corner_s1[1] + 1.0, main_path.corner_s0[2] - 1.0, -HALF_W - 4.5, 1.0, fence_col)
	builder.add_spectator_zone(PackedVector3Array([Vector3(-20, 0, -18.2), Vector3(20, 0, -18.2), Vector3(20, 0, -22.0), Vector3(-20, 0, -22.0)]))
	builder.add_spectator_zone(PackedVector3Array([Vector3(-20, 0, 18.2), Vector3(20, 0, 18.2), Vector3(20, 0, 22.0), Vector3(-20, 0, 22.0)]))
	for i in 6:
		builder.add_box(Transform3D(Basis.IDENTITY, Vector3(-15.0 + i * 6.0, 0.15, -19.2)), Vector3(2.0, 0.5, 0.45), Color(0.45, 0.33, 0.2), true)
	builder.add_label("PUMP TRACK", Vector3(-23.5, 3.8, -Z_ROW), 72)
	# --- jump box on the lawn outside straight B (not on the timed loop): same heading as the straight
	var box_spec := JumpKit.fit_landing(JUMP_BOX, 10.0, 0.5, 0.5)
	var box_xf := Transform3D(Basis(Vector3.UP, PI * 0.5), Vector3(JUMP_BOX_X, JUMP_BOX_Y, JUMP_BOX_Z))
	add_jump("JumpBox", box_xf, box_spec)
	# paved run-up lane and run-out apron (grass is too slow to reach the box's speed in 14 m)
	var box_len: float = JumpKit.profile(box_spec).x_end
	add_pad("JumpBoxRunUp", box_xf.translated_local(Vector3(0.0, 0.0, JUMP_BOX_RUNUP + 1.5)), JUMP_BOX_RUNUP + 1.5, float(JUMP_BOX.width), TrackBuilder.PUMP)
	add_pad("JumpBoxRunOut", box_xf.translated_local(Vector3(0.0, 0.0, -box_len)), 7.0, float(JUMP_BOX.width), TrackBuilder.PUMP)
	builder.add_label("JUMP BOX", Vector3(JUMP_BOX_X + 1.0, 2.4, JUMP_BOX_Z + 1.9), 56)

	# --- info
	var hf := func(s: float, lateral: float) -> float: return main_rb.height_at(main_path.wrap_s(s) / DS, lateral)
	var hw := func(s: float) -> float: return HALF_W + 0.3 + 2.4 * _berm_amount(main_path, s, _main_berms())
	var gates := PackedFloat32Array([s_start, main_path.corner_s1[1] + 1.5, main_path.corner_s0[2] - 1.5])
	var l := make_layout(&"main", "Full loop", main_path, hf, hw, gates, 8.0, -1.0, 0.5, 0.8)
	l.purse = PackedInt32Array([300, 120, 50])
	l.medal_times = medals_from(REF_LAPS)
	l.ai = {"lat_g": [0.42, 0.42, 0.42, 0.42], "brake_g": [0.25, 0.3, 0.3, 0.3], "top": [5.6, 5.8, 5.8, 5.8], "zones": [], "mu": 0.9}
	info.layouts[&"main"] = l
	info.default_layout = &"main"
	var thf := func(s: float, lateral: float) -> float: return transfer_rb.height_at(transfer_path.wrap_s(s) / DS, lateral)
	var tl := make_layout(&"transfer", "Transfer line", transfer_path, thf, func(_s: float) -> float: return HALF_W + 2.0,
			PackedFloat32Array(), 5.0, -1.0, 0.5)
	tl.spawn = spawn_at(transfer_path, thf, 0.5, 0.0)
	tl.ai = l.ai
	info.layouts[&"transfer"] = tl
	info.spawn_points = [l.spawn, spawn_at(main_path, hf, main_path.corner_s1[1] + 1.0, 0.0)]
	info.bounds = AABB(Vector3(rect.position.x, -1.0, rect.position.y), Vector3(ceilf(rect.size.x / 4.0) * 4.0, 8.0, ceilf(rect.size.y / 4.0) * 4.0))
	info.recommended_tiers = PackedInt32Array([1, 2])
	for f: Array in main_features:
		var prof: TrackProfile = f[1]
		info.features.append(feature_row("Main %s" % prof.kind, prof, f[0], main_rb.surface_point(f[0] + prof.length * 0.5, 0.0), prof.marks))
	for f: Array in transfer_features:
		var prof: TrackProfile = f[1]
		info.features.append(feature_row("Transfer %s" % prof.kind, prof, f[0], transfer_rb.surface_point(f[0] + prof.length * 0.5, 0.0), prof.marks))
	info.features.append(jump_row("Jump box", box_xf, box_spec, JUMP_BOX_RUNUP))
	info.stats["lap_length"] = main_path.length
	info.stats["station_m"] = DS
	info.road_graph_patch = {"nodes": [], "edges": []}


## Initial medal targets (s). Derived from the scripted rider's laps
## (venue_ride_test): see docs/VENUES.md.
## Scripted-rider reference laps (s) per tier, from `venue_ride_test -- --refs`;
## medal targets are gold 0.97x, silver 1.08x, bronze 1.25x of these.
const REF_LAPS := {1: 32.67, 2: 29.67, 3: 29.23, 4: 28.93}


func _main_berms() -> Array:
	var out := []
	for k in 4:
		out.append([main_path.corner_s0[k], main_path.corner_s1[k]])
	return out


func _stamp_main(prof: TrackProfile, x: float, z: float, is_roller: bool) -> void:
	var s0 := main_path.nearest_xz(Vector2(x, z)).x * main_path.ds
	main_features.append([s0, prof])
	if is_roller:
		roller_zones.append([s0, s0 + prof.length])


## Height of the stamped features of the main loop at arc length s (above BASE_H).
func main_feature_height(s: float) -> float:
	return _features_h(main_path, main_features, s)


func main_feature_slope(s: float) -> float:
	return (_features_h(main_path, main_features, s + 0.1) - _features_h(main_path, main_features, s - 0.1)) / 0.2


static func _features_h(path: TrackPath, features: Array, s: float) -> float:
	var h := 0.0
	for f: Array in features:
		var d := path.delta_s(s, f[0])
		if d > 0.0:
			h += (f[1] as TrackProfile).height(d)
	return h


static func _berm_amount(path: TrackPath, s: float, berms: Array) -> float:
	var b := 0.0
	for z: Array in berms:
		b = maxf(b, path.window(s, z[0] + 0.5, z[1] - 0.5, 3.5))
	return b


## Columns, left to right: back skirt, wall-top step, NB surface columns,
## edge step, inner skirt - mirrored so the wall is on the outside of the turn.
func _ribbon(path: TrackPath, ribbon_name: String, features: Array, surface: int, base: float, top_deg: float, berms: Array) -> TrackBuilder.Ribbon:
	var cols := NB + 4
	var rb := TrackBuilder.Ribbon.new(path, cols, ribbon_name)
	rb.core_from = 1
	rb.core_to = cols - 2
	var rows := rb.rows - 1 if rb.loop else rb.rows
	var line_col := builder.palette[surface].lightened(0.35)
	for k in rows:
		var st := rb.station(k)
		var s := st * path.ds
		var b := _berm_amount(path, s, berms)
		var h0 := base + _features_h(path, features, s)
		var inside := 1.0 if path.curv[st] >= 0.0 else -1.0     # side of the inside edge
		if b <= 0.001:
			inside = 1.0
		var prof := TrackBuilder.bank_profile(NB, 2.0 * HALF_W + WALL_ARC * b, deg_to_rad(5.0) * b, deg_to_rad(top_deg) * b, 1.7)
		var us: PackedFloat32Array = prof[0]
		var hs: PackedFloat32Array = prof[1]
		var top_h := hs[NB - 1]
		var skirt_out := maxf(0.9, top_h * 0.7)
		# from the inside edge outwards: index 0 = inner skirt ... cols-1 = back skirt
		var lat := PackedFloat32Array()
		var hgt := PackedFloat32Array()
		lat.append(-0.9); hgt.append(-0.2)
		lat.append(0.0); hgt.append(h0 - 0.03)
		for j in NB:
			lat.append(us[j]); hgt.append(h0 + hs[j])
		lat.append(us[NB - 1]); hgt.append(h0 + top_h - 0.03)
		lat.append(us[NB - 1] + skirt_out); hgt.append(-0.2)
		for j in cols:
			# measured from the inside edge (at inside * HALF_W) towards the outside
			var lateral := inside * (HALF_W - lat[j])
			var col := j if inside < 0.0 else cols - 1 - j
			rb.set_col(k, col, lateral, hgt[j])
		for j in cols - 1:
			var from_inside := j if inside < 0.0 else cols - 2 - j
			var sf := surface
			var tint := Color(0, 0, 0, 0)
			if from_inside == 0 or from_inside == cols - 2:
				sf = TrackBuilder.GRASS
			elif from_inside == 1 or from_inside == cols - 3:
				sf = TrackBuilder.GRASS if from_inside == cols - 3 else surface
			elif from_inside == 2 or (from_inside == NB and b < 0.05):
				tint = line_col
			rb.set_band(k, j, sf, tint)
	return rb

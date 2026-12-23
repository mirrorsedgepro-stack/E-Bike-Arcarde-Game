class_name TrackProfile
extends RefCounted
## Longitudinal feature profile: height h(d) over a distance d along the
## track, baked from a filleted (d, h) polyline into a table. Stamped onto a
## ribbon by the venue (`height(s - s0)`), optionally only across part of the
## width (see TrackBuilder.lane_mask).
##
## `marks` names the key distances of jumps: lip (take-off edge), clear (the
## first point that has to be cleared: end of a table / top of a landing),
## land_end (end of the landing slope). `jump` holds the ballistic design
## numbers (see jump_window()).

const G := 9.81
const STEP := 0.05

var length := 0.0
var table := PackedFloat32Array()
var marks := {}
var jump := {}
var kind := &"profile"


func height(d: float) -> float:
	if d <= 0.0 or d >= length:
		return 0.0
	var f := d / STEP
	var i := int(f)
	if i >= table.size() - 1:
		return table[table.size() - 1]
	return lerpf(table[i], table[i + 1], f - i)


func slope(d: float) -> float:
	return (height(d + 0.15) - height(d - 0.15)) / 0.3


func max_height() -> float:
	var m := 0.0
	for v in table:
		m = maxf(m, v)
	return m


## Steepest facet angle (deg) at the given station spacing (for the report).
func max_slope_deg() -> float:
	var m := 0.0
	for i in table.size() - 1:
		m = maxf(m, absf(table[i + 1] - table[i]) / STEP)
	return rad_to_deg(atan(m))


## Filleted polyline -> profile. Points are (d, h) with d increasing.
static func from_points(pts: PackedVector2Array, radii: PackedFloat32Array) -> TrackProfile:
	var dense := TrackPath.rounded_polyline(pts, radii, false, 0.02)
	var p := TrackProfile.new()
	p.length = pts[pts.size() - 1].x
	var count := int(ceil(p.length / STEP)) + 1
	p.table.resize(count)
	var j := 0
	for i in count:
		var d := minf(i * STEP, p.length)
		while j < dense.size() - 2 and dense[j + 1].x < d:
			j += 1
		var a := dense[j]
		var b := dense[j + 1]
		var f := 0.0 if b.x - a.x < 1e-6 else clampf((d - a.x) / (b.x - a.x), 0.0, 1.0)
		p.table[i] = maxf(0.0, lerpf(a.y, b.y, f))
	p.table[0] = 0.0
	p.table[count - 1] = 0.0
	return p


## `count` raised-cosine rollers of `pitch` metres and `amp` peak height.
## `sharp` > 1 narrows the crests (whoops).
static func rollers(count: int, pitch: float, amp: float, sharp := 1.0) -> TrackProfile:
	var p := TrackProfile.new()
	p.kind = &"rollers"
	p.length = count * pitch
	var samples := int(ceil(p.length / STEP)) + 1
	p.table.resize(samples)
	for i in samples:
		var d := minf(i * STEP, p.length)
		p.table[i] = amp * pow(0.5 * (1.0 - cos(TAU * d / pitch)), sharp)
	p.marks = {"count": count, "pitch": pitch, "amp": amp}
	return p


## Pump-track double: two crests `sep` apart with a deeper trough between,
## inside one hump of length `sep + pitch`.
static func pump_double(sep: float, pitch: float, amp: float) -> TrackProfile:
	var p := TrackProfile.new()
	p.kind = &"pump_double"
	p.length = sep + pitch
	var samples := int(ceil(p.length / STEP)) + 1
	p.table.resize(samples)
	for i in samples:
		var d := minf(i * STEP, p.length)
		var h := 0.0
		for c: float in [pitch * 0.5, pitch * 0.5 + sep]:
			var x := (d - c) / pitch
			if absf(x) < 0.5:
				h = maxf(h, amp * 0.5 * (1.0 + cos(TAU * x)))
		p.table[i] = h
	p.marks = {"lip": pitch * 0.5, "clear": pitch * 0.5 + sep}
	return p


## Take-off ramp only: flat -> radius `r_in` -> straight face at `lip_deg` up
## to `lip_h`, then drops back to 0 down a `back_deg` slope.
static func kicker(lip_h: float, lip_deg: float, r_in := 8.0, back_deg := 40.0, r_lip := 0.0) -> TrackProfile:
	var face := lip_h / tan(deg_to_rad(lip_deg))
	var lead := r_in * tan(deg_to_rad(lip_deg) * 0.5)
	var back := lip_h / tan(deg_to_rad(back_deg))
	var p := from_points(PackedVector2Array([Vector2(0, 0), Vector2(lead, 0), Vector2(lead + face, lip_h), Vector2(lead + face + back, 0), Vector2(lead + face + back + 1.0, 0)]),
			PackedFloat32Array([0, r_in, r_lip, 2.0, 0]))
	p.kind = &"kicker"
	p.marks = {"lip": lead + face}
	return p


## Tabletop: face to the lip, a level table, a landing slope.
static func tabletop(lip_h: float, lip_deg: float, table_len: float, land_deg: float, r_in := 8.0, r_lip := 0.5, r_knuckle := 4.0, r_out := 10.0) -> TrackProfile:
	var th := deg_to_rad(lip_deg)
	var al := deg_to_rad(land_deg)
	var lead := r_in * tan(th * 0.5)
	var face := lip_h / tan(th)
	var land := lip_h / tan(al)
	var tail := r_out * tan(al * 0.5)
	var x_lip := lead + face
	var p := from_points(PackedVector2Array([Vector2(0, 0), Vector2(lead, 0), Vector2(x_lip, lip_h), Vector2(x_lip + table_len, lip_h),
			Vector2(x_lip + table_len + land, 0), Vector2(x_lip + table_len + land + tail, 0)]),
			PackedFloat32Array([0, r_in, r_lip, r_knuckle, r_out, 0]))
	p.kind = &"tabletop"
	p.marks = {"lip": x_lip, "clear": x_lip + table_len, "land_end": x_lip + table_len + land}
	p.jump = jump_window(lip_deg, lip_h, table_len, lip_h, land, 0.0)
	p.jump.merge({"lip_deg": lip_deg, "lip_h": lip_h, "gap": table_len, "land_deg": land_deg})
	return p


## Gap jump: face, a drop behind the lip, a gap at `floor_h`, a landing that
## tops out `gap` metres after the lip at `land_h`, then slopes down.
static func double_jump(lip_h: float, lip_deg: float, gap: float, land_h: float, land_deg: float, floor_h := 0.3, back_deg := 50.0, r_in := 9.0, r_knuckle := 3.5, r_out := 10.0) -> TrackProfile:
	var th := deg_to_rad(lip_deg)
	var al := deg_to_rad(land_deg)
	var bk := tan(deg_to_rad(back_deg))
	var lead := r_in * tan(th * 0.5)
	var face := lip_h / tan(th)
	var x_lip := lead + face
	var x_top := x_lip + gap
	var land := land_h / tan(al)
	var tail := r_out * tan(al * 0.5)
	var p := from_points(PackedVector2Array([Vector2(0, 0), Vector2(lead, 0), Vector2(x_lip, lip_h),
			Vector2(x_lip + (lip_h - floor_h) / bk, floor_h), Vector2(x_top - (land_h - floor_h) / bk, floor_h),
			Vector2(x_top, land_h), Vector2(x_top + land, 0), Vector2(x_top + land + tail, 0)]),
			PackedFloat32Array([0, r_in, 0.25, 1.5, 1.5, r_knuckle, r_out, 0]))
	p.kind = &"double"
	p.marks = {"lip": x_lip, "clear": x_top, "land_end": x_top + land}
	p.jump = jump_window(lip_deg, lip_h, gap, land_h, land, 0.0)
	p.jump.merge({"lip_deg": lip_deg, "lip_h": lip_h, "gap": gap, "land_deg": land_deg})
	return p


## Three humps `pitch` apart: a kicker, a rounded middle, a landing hump.
static func triple(h: float, lip_deg: float, pitch: float, land_deg: float, floor_h := 0.25, side_deg := 38.0) -> TrackProfile:
	var th := deg_to_rad(lip_deg)
	var al := deg_to_rad(land_deg)
	var sd := tan(deg_to_rad(side_deg))
	var lead := 8.0 * tan(th * 0.5)
	var x1 := lead + h / tan(th)
	var x2 := x1 + pitch
	var x3 := x2 + pitch
	var w := (h - floor_h) / sd
	var land := h / tan(al)
	var tail := 10.0 * tan(al * 0.5)
	var p := from_points(PackedVector2Array([Vector2(0, 0), Vector2(lead, 0), Vector2(x1, h),
			Vector2(x1 + w, floor_h), Vector2(x2 - w - 0.6, floor_h), Vector2(x2 - 0.6, h), Vector2(x2 + 0.6, h), Vector2(x2 + 0.6 + w, floor_h),
			Vector2(x3 - w, floor_h), Vector2(x3, h), Vector2(x3 + land, 0), Vector2(x3 + land + tail, 0)]),
			PackedFloat32Array([0, 8.0, 0.25, 1.5, 1.5, 1.2, 1.2, 1.5, 1.5, 3.5, 10.0, 0]))
	p.kind = &"triple"
	p.marks = {"lip": x1, "mid": x2, "clear": x3, "land_end": x3 + land}
	p.jump = jump_window(lip_deg, h, 2.0 * pitch, h, land, 0.0)
	p.jump.merge({"lip_deg": lip_deg, "lip_h": h, "gap": 2.0 * pitch, "land_deg": land_deg,
			"single": jump_window(lip_deg, h, pitch + 0.6, h, 1.0, h - 0.6)})
	return p


## Step-up: face to a lip, a gap, then a plateau `top_h` high (> lip_h) that
## runs for `plateau` metres and eases back down at `down_deg`.
static func step_up(lip_h: float, lip_deg: float, gap: float, top_h: float, plateau: float, down_deg := 9.0, floor_h := 0.3) -> TrackProfile:
	var th := deg_to_rad(lip_deg)
	var bk := tan(deg_to_rad(52.0))
	var lead := 8.0 * tan(th * 0.5)
	var x_lip := lead + lip_h / tan(th)
	var x_top := x_lip + gap
	var down := top_h / tan(deg_to_rad(down_deg))
	var tail := 14.0 * tan(deg_to_rad(down_deg) * 0.5)
	var p := from_points(PackedVector2Array([Vector2(0, 0), Vector2(lead, 0), Vector2(x_lip, lip_h),
			Vector2(x_lip + (lip_h - floor_h) / bk, floor_h), Vector2(x_top - (top_h - floor_h) / bk, floor_h),
			Vector2(x_top, top_h), Vector2(x_top + plateau, top_h), Vector2(x_top + plateau + down, 0), Vector2(x_top + plateau + down + tail, 0)]),
			PackedFloat32Array([0, 8.0, 0.25, 1.2, 1.2, 1.5, 12.0, 14.0, 0]))
	p.kind = &"step_up"
	p.marks = {"lip": x_lip, "clear": x_top, "land_end": x_top + plateau}
	p.jump = jump_window(lip_deg, lip_h, gap, top_h, plateau, top_h)
	p.jump.merge({"lip_deg": lip_deg, "lip_h": lip_h, "gap": gap, "land_deg": 0.0})
	return p


## Step-down: an easy ramp up to a level run-off edge, a drop of `drop`
## metres, then a landing slope at `land_deg` down to 0.
static func step_down(top_h: float, up_deg: float, plateau: float, drop: float, land_deg: float) -> TrackProfile:
	var up := top_h / tan(deg_to_rad(up_deg))
	var lead := 14.0 * tan(deg_to_rad(up_deg) * 0.5)
	var x_lip := lead + up + plateau
	var wall := drop / tan(deg_to_rad(48.0))
	var land := (top_h - drop) / tan(deg_to_rad(land_deg))
	var tail := 10.0 * tan(deg_to_rad(land_deg) * 0.5)
	var p := from_points(PackedVector2Array([Vector2(0, 0), Vector2(lead, 0), Vector2(lead + up, top_h), Vector2(x_lip, top_h),
			Vector2(x_lip + wall, top_h - drop), Vector2(x_lip + wall + land, 0), Vector2(x_lip + wall + land + tail, 0)]),
			PackedFloat32Array([0, 14.0, 10.0, 0.3, 0.8, 10.0, 0]))
	p.kind = &"step_down"
	p.marks = {"lip": x_lip, "clear": x_lip + wall, "land_end": x_lip + wall + land}
	p.jump = jump_window(0.0, top_h, wall, top_h - drop, land, 0.0)
	p.jump.merge({"lip_deg": 0.0, "lip_h": top_h, "gap": wall, "land_deg": land_deg})
	return p


## Speed needed to fly from a lip at `lip_deg` / `lip_h` through the point
## (x, y), y measured on the same datum as lip_h. INF when unreachable.
static func speed_through(lip_deg: float, lip_h: float, x: float, y: float) -> float:
	var th := deg_to_rad(lip_deg)
	var denom := 2.0 * cos(th) * cos(th) * (x * tan(th) - (y - lip_h))
	if denom <= 1e-6:
		return INF
	return sqrt(G * x * x / denom)


## Ballistic take-off speed window (point mass leaving the lip along the
## face): v_min clears `gap` at height `clear_h`; v_max still touches down
## on the landing, which is `land_len` long and ends at `land_end_h`.
## Also the flight time / apex height at v_min (scrub and air thresholds).
static func jump_window(lip_deg: float, lip_h: float, gap: float, clear_h: float, land_len: float, land_end_h: float) -> Dictionary:
	var v_min := speed_through(lip_deg, lip_h, gap, clear_h)
	var v_max := speed_through(lip_deg, lip_h, gap + land_len, land_end_h)
	var th := deg_to_rad(lip_deg)
	var out := {"v_min": v_min, "v_max": v_max}
	if v_min < INF:
		out["air_s"] = gap / maxf(v_min * cos(th), 0.1)
		out["apex_m"] = pow(v_min * sin(th), 2.0) / (2.0 * G)
	return out

class_name JumpKit
extends RefCounted
## Procedural jumps with landings matched to the flight.
##
## A jump is described by a `spec` Dictionary (see DEFAULTS), turned into a
## side profile (x = metres forward from the foot of the take-off, y = up) by
## `profile()`, checked with `predict()` (ballistic flight from the lip onto
## that profile) and built as one StaticBody3D by `build()`:
##
##   flat -> circular-arc transition (radius) -> straight face -> LIP
##        -> back face -> table / gap floor -> landing hill front -> deck
##        -> rounded knuckle -> down-slope (landing_angle_deg) -> run-out arc -> flat
##
## Frame of a built jump: origin at the foot of the take-off on the ground,
## riding direction -Z of `xform`, +X right; the body lies on y = 0.
##
## The collider is a ConcavePolygonShape3D made of exactly the drawn
## triangles; the body sits on the world layer (1) and carries meta
## `surface` (int, EBikeBody3D.SURFACE_* = TrackBuilder ids 0..9), which is
## what the bike's native ground rays read. Meta `jump` holds the profile
## summary (x_lip, lip_h, x_knuckle, x_land_end, ...).

const G := 9.81
const LAYER_WORLD := 1
const SURFACE_HARDPACK := 4
## Nose-down pivot at the lip: launch angle = lip angle - LAUNCH_DROP / speed^2 (deg, m/s).
const LAUNCH_DROP := 410.0
## The flight is the centre of mass's, and that is still rising along the face
## when the rear wheel leaves: the ballistic arc starts LAUNCH_LEAD m past the
## lip along the lip tangent (calibrated on measured air times; on a landing
## that nearly matches the flight path a few cm of height are 0.1 s of air).
const LAUNCH_LEAD := 0.35

const DEFAULTS := {
	"lip_height": 1.2,            # m, height of the take-off edge
	"lip_angle_deg": 25.0,        # face angle at the lip
	"radius": 6.0,                # take-off transition radius (tangent to the flat)
	"gap": 5.0,                   # m, lip -> landing knuckle (top of the down-slope), horizontal
	"table_height": -1.0,         # floor between lip and landing; < 0 = lip_height - table_drop (tabletop)
	"table_drop": 0.3,            # tabletop: how far the table sits below the lip
	"back_angle_deg": 65.0,       # slope of the lip's back face and of the landing hill's front
	"landing_height": -1.0,       # top of the landing; < 0 = from landing_length; 0 = no landing (kicker / foam pit)
	"landing_length": 6.0,        # horizontal length of the straight down-slope (used when landing_height < 0)
	"landing_angle_deg": 22.0,    # down-slope angle
	"deck_length": 1.0,           # flat on top of the landing hill before the knuckle (when it is higher than the table)
	"knuckle_radius": 2.5,        # convex rounding between deck / table and the down-slope
	"runout_radius": 10.0,        # concave arc from the down-slope back to the flat
	"width": 5.0,                 # take-off width (m)
	"landing_width": -1.0,        # < 0 = width
	"surface": SURFACE_HARDPACK,
	"design_speed": 10.0,         # m/s at the lip the landing is matched to
	"segment": 0.25,              # max length of a profile segment on curves (m)
}


## DEFAULTS overlaid with `overrides`.
static func spec(overrides := {}) -> Dictionary:
	var s := DEFAULTS.duplicate()
	s.merge(overrides, true)
	return s


# ---------------------------------------------------------------- profile ---

## Side profile of a jump. Returns:
##   points       PackedVector2Array (x forward, y up), x strictly non-decreasing, first and last on y = 0
##   x_lip, lip_h, lip_angle_deg, radius (effective), face_length (straight face before the lip)
##   table_h, x_table0, x_table1
##   x_knuckle (top of the down-slope), landing_h, landing_angle_deg, x_slope_end (end of the straight slope),
##   x_land_end (end of the run-out arc), x_end, has_landing
static func profile(jump_spec: Dictionary) -> Dictionary:
	var s := spec(jump_spec)
	var seg: float = maxf(0.05, s.segment)
	var th := deg_to_rad(float(s.lip_angle_deg))
	var lip_h: float = s.lip_height
	var radius: float = s.radius
	var arc_h := radius * (1.0 - cos(th))
	if arc_h > lip_h:
		radius = lip_h / (1.0 - cos(th))
		arc_h = lip_h
	var pts := PackedVector2Array()
	pts.append(Vector2.ZERO)
	var steps := maxi(2, int(ceil(radius * th / seg)))
	for i in range(1, steps + 1):
		var a := th * i / steps
		pts.append(Vector2(radius * sin(a), radius * (1.0 - cos(a))))
	var face_len := (lip_h - arc_h) / sin(th) if lip_h - arc_h > 1e-4 else 0.0
	var lip := Vector2(radius * sin(th) + face_len * cos(th), lip_h)
	if face_len > 0.0:
		pts.append(lip)
	else:
		pts[pts.size() - 1] = lip
	var out := {"x_lip": lip.x, "lip_h": lip_h, "lip_angle_deg": float(s.lip_angle_deg), "radius": radius, "face_length": face_len}

	var back := tan(deg_to_rad(clampf(float(s.back_angle_deg), 20.0, 89.0)))
	var al := deg_to_rad(float(s.landing_angle_deg))
	var r_out: float = s.runout_radius
	var land_h: float = s.landing_height
	if land_h < 0.0:
		land_h = float(s.landing_length) * tan(al) + r_out * (1.0 - cos(al))
	var has_landing := land_h > 0.01 and al > 0.001
	var table_h: float = s.table_height
	if table_h < 0.0:
		table_h = maxf(0.0, lip_h - float(s.table_drop))
	table_h = minf(table_h, lip_h)
	out["table_h"] = table_h
	out["has_landing"] = has_landing

	# back face of the lip
	var x := lip.x
	if lip_h - table_h > 1e-4:
		x += (lip_h - table_h) / back
		pts.append(Vector2(x, table_h))
	out["x_table0"] = x
	if not has_landing:
		if table_h > 1e-4:
			# a kicker with a table but no landing: run the table for `gap`, then drop
			x = maxf(x, lip.x + float(s.gap))
			pts.append(Vector2(x, table_h))
			x += table_h / back
			pts.append(Vector2(x, 0.0))
		out.merge({"x_table1": x, "x_knuckle": x, "landing_h": 0.0, "landing_angle_deg": 0.0, "x_slope_end": x, "x_land_end": x, "x_end": x})
		out["points"] = pts
		return out

	var x_k := lip.x + float(s.gap)            # knuckle: deck meets the down-slope
	var front := absf(land_h - table_h) / back   # horizontal run of the landing hill's front face
	var deck := float(s.deck_length) if absf(land_h - table_h) > 1e-4 else 0.0
	var x_front1 := x_k - deck                 # top of the front face
	var x_front0 := x_front1 - front           # foot of the front face (end of the table)
	if x_front0 < x:                           # gap too short for the faces: squeeze the deck, then push the knuckle
		var lack := x - x_front0
		var take := minf(lack, deck)
		deck -= take
		x_k += lack - take
		x_front1 = x_k - deck
		x_front0 = x_front1 - front
	out["x_table1"] = x_front0
	if front > 1e-4:
		if x_front0 - x > 1e-4:
			pts.append(Vector2(x_front0, table_h))
		pts.append(Vector2(x_front1, land_h))
	# down-slope geometry
	if r_out * (1.0 - cos(al)) > land_h:
		r_out = land_h / (1.0 - cos(al))
	var y_arc := r_out * (1.0 - cos(al))        # height at which the run-out arc starts
	var slope_len := (land_h - y_arc) / tan(al)  # horizontal
	var x_slope_end := x_k + slope_len
	# knuckle fillet (convex), limited by the flat before it and the slope after it
	var flat_before := x_k - (x_front1 if front > 1e-4 else x)
	var t_k := float(s.knuckle_radius) * tan(al * 0.5)
	t_k = maxf(0.0, minf(t_k, minf(flat_before, slope_len * 0.5)))
	var r_k := t_k / tan(al * 0.5)
	if r_k > 0.05:
		var ksteps := maxi(2, int(ceil(r_k * al / seg)))
		var c := Vector2(x_k - t_k, land_h - r_k)
		for i in range(0, ksteps + 1):
			var a := al * i / ksteps
			_push(pts, Vector2(c.x + r_k * sin(a), c.y + r_k * cos(a)))
	else:
		_push(pts, Vector2(x_k, land_h))
	_push(pts, Vector2(x_slope_end, y_arc))
	# run-out arc, centre above the end point
	var x_end := x_slope_end + r_out * sin(al)
	var rsteps := maxi(2, int(ceil(r_out * al / seg)))
	for i in range(1, rsteps + 1):
		var a := al * (1.0 - float(i) / rsteps)
		_push(pts, Vector2(x_end - r_out * sin(a), r_out * (1.0 - cos(a))))
	pts[pts.size() - 1] = Vector2(x_end, 0.0)
	out.merge({"x_knuckle": x_k, "landing_h": land_h, "landing_angle_deg": float(s.landing_angle_deg), "x_slope_end": x_slope_end,
			"x_land_end": x_end, "x_end": x_end, "runout_radius": r_out, "knuckle_radius": r_k})
	out["points"] = pts
	return out


static func _push(pts: PackedVector2Array, p: Vector2) -> void:
	if pts.is_empty() or pts[pts.size() - 1].distance_squared_to(p) > 1e-8:
		pts.append(p)


## Height of a profile polyline at x (0 outside it). Where the profile has a
## vertical step the upper value is returned.
static func height_at(points: PackedVector2Array, x: float) -> float:
	var n := points.size()
	if n < 2 or x <= points[0].x or x >= points[n - 1].x:
		return 0.0
	var lo := 0
	var hi := n - 1
	while hi - lo > 1:
		var mid := (lo + hi) >> 1
		if points[mid].x <= x:
			lo = mid
		else:
			hi = mid
	var a := points[lo]
	var b := points[hi]
	if b.x - a.x < 1e-6:
		return maxf(a.y, b.y)
	return lerpf(a.y, b.y, (x - a.x) / (b.x - a.x))


## Down-slope angle (deg, + = descending in the riding direction) at x.
static func slope_deg_at(points: PackedVector2Array, x: float, span := 0.3) -> float:
	return rad_to_deg(atan2(height_at(points, x - span) - height_at(points, x + span), 2.0 * span))


## The polyline of a TrackProfile (venue feature) as profile points.
static func points_of_track_profile(prof: TrackProfile, step := 0.1) -> PackedVector2Array:
	var pts := PackedVector2Array()
	var n := int(ceil(prof.length / step))
	for i in n + 1:
		var d := minf(i * step, prof.length)
		pts.append(Vector2(d, 0.0 if i == 0 or i == n else prof.height(d)))
	return pts


## A JumpKit jump as a TrackProfile, for venues that stamp features onto a
## ribbon (marks lip / clear / land_end, `jump` = speed window + design data).
static func track_profile(jump_spec: Dictionary, kind := &"jump", tail := 0.5) -> TrackProfile:
	var pr := profile(jump_spec)
	var pts: PackedVector2Array = pr.points
	var p := TrackProfile.new()
	p.kind = kind
	p.length = float(pr.x_end) + tail
	var count := int(ceil(p.length / TrackProfile.STEP)) + 1
	p.table.resize(count)
	for i in count:
		p.table[i] = height_at(pts, minf(i * TrackProfile.STEP, p.length))
	p.table[0] = 0.0
	p.table[count - 1] = 0.0
	p.marks = {"lip": float(pr.x_lip), "clear": float(pr.x_knuckle), "land_end": float(pr.x_slope_end)}
	var v: float = spec(jump_spec).design_speed
	var hit := predict(jump_spec, v)
	p.jump = {"lip_deg": float(pr.lip_angle_deg), "lip_h": float(pr.lip_h), "gap": float(pr.x_knuckle) - float(pr.x_lip),
			"land_deg": float(pr.landing_angle_deg), "v_design": v, "air_s": hit.air_time, "apex_m": hit.apex_height,
			"v_min": speed_to_reach(jump_spec, float(pr.x_knuckle)), "v_max": speed_to_reach(jump_spec, float(pr.x_slope_end))}
	return p


# ------------------------------------------------------------- prediction ---

## Angle (deg) the bike's centre of mass leaves at. The front wheel leaves
## the lip a wheelbase before the rear; in between the bike pivots nose-down
## about the rear contact (which is also what rotates it onto the landing),
## and that takes LAUNCH_DROP / speed^2 degrees off the lip angle. Measured in
## the sim with a neutral throttle on the take-off: -5 deg at 8.8 m/s, -3 at
## 11.7, -2 at 14.7. A hard throttle up the face cancels it (and wheelies the
## bike off the lip); engine braking doubles it.
static func launch_angle_deg(jump_spec: Dictionary, lip_speed: float) -> float:
	return float(spec(jump_spec).lip_angle_deg) - LAUNCH_DROP / maxf(lip_speed * lip_speed, 16.0)


## Ballistic flight of a point leaving the lip of `jump_spec` at `lip_speed`
## (m/s along the launch direction) and where it meets the jump:
##   air_time (s), distance (m, horizontal from the lip), land_x, land_y (profile frame),
##   apex_height (above the ground), launch_deg,
##   impact_speed (m/s), flight_angle_deg (descent angle below horizontal at touchdown),
##   slope_deg (down-slope angle of the ground there),
##   impact_angle_to_slope_deg (flight angle - slope angle; 0 = perfectly matched),
##   normal_speed (m/s into the surface), equivalent_drop_m (flat drop with the same normal speed),
##   zone (&"table", &"knuckle", &"landing", &"runout", &"flat"), on_landing (bool: on the straight down-slope),
##   slope_fraction (0 = knuckle .. 1 = end of the straight slope).
## `launch_deg`: override of the take-off angle (default launch_angle_deg(spec, lip_speed)).
static func predict(jump_spec: Dictionary, lip_speed: float, launch_deg := NAN) -> Dictionary:
	var pr := profile(jump_spec)
	if is_nan(launch_deg):
		launch_deg = launch_angle_deg(jump_spec, lip_speed)
	var face := deg_to_rad(float(pr.lip_angle_deg))
	var start := Vector2(float(pr.x_lip), float(pr.lip_h)) + Vector2(cos(face), sin(face)) * LAUNCH_LEAD
	var out := predict_points(pr.points, start, launch_deg, lip_speed)
	out["distance"] = float(out.land_x) - float(pr.x_lip)
	var x: float = out.land_x
	var zone := &"flat"
	if bool(pr.has_landing):
		var x_k: float = pr.x_knuckle
		var t_k: float = float(pr.get("knuckle_radius", 0.0)) * tan(deg_to_rad(float(pr.landing_angle_deg)) * 0.5)
		if x < x_k - t_k:
			zone = &"table"
		elif x < x_k + t_k:
			zone = &"knuckle"
		elif x <= float(pr.x_slope_end):
			zone = &"landing"
		elif x <= float(pr.x_land_end):
			zone = &"runout"
		out["slope_fraction"] = (x - x_k) / maxf(float(pr.x_slope_end) - x_k, 0.01)
	elif x < float(pr.x_end):
		zone = &"table"
	out["zone"] = zone
	out["on_landing"] = zone == &"landing"
	return out


## predict() on any profile polyline: `lip` is the take-off point (x, y).
static func predict_points(points: PackedVector2Array, lip: Vector2, launch_deg: float, lip_speed: float) -> Dictionary:
	var th := deg_to_rad(launch_deg)
	var vx := maxf(lip_speed * cos(th), 0.01)
	var vy := lip_speed * sin(th)
	var dt := 1.0 / 480.0
	var t := 0.0
	var t_hit := -1.0
	var t_max := 12.0
	while t < t_max:
		var t1 := t + dt
		var y1 := lip.y + vy * t1 - 0.5 * G * t1 * t1
		# the first 3 cm of flight are still "on the lip" (the back face starts there)
		if t1 * vx > 0.03 and y1 <= height_at(points, lip.x + vx * t1):
			var lo := t
			var hi := t1
			for _i in 24:
				var mid := 0.5 * (lo + hi)
				if lip.y + vy * mid - 0.5 * G * mid * mid <= height_at(points, lip.x + vx * mid) and mid * vx > 0.03:
					hi = mid
				else:
					lo = mid
			t_hit = hi
			break
		t = t1
	if t_hit < 0.0:
		t_hit = t_max
	var land_x := lip.x + vx * t_hit
	var land_y := lip.y + vy * t_hit - 0.5 * G * t_hit * t_hit
	var vy_hit := vy - G * t_hit
	var flight := rad_to_deg(atan2(-vy_hit, vx))
	var slope := slope_deg_at(points, land_x, 0.15)
	var speed := sqrt(vx * vx + vy_hit * vy_hit)
	var vn := speed * sin(deg_to_rad(flight - slope))
	return {"air_time": t_hit, "distance": land_x - lip.x, "land_x": land_x, "land_y": land_y,
			"apex_height": lip.y + (vy * vy / (2.0 * G) if vy > 0.0 else 0.0), "launch_deg": launch_deg,
			"impact_speed": speed, "flight_angle_deg": flight, "slope_deg": slope,
			"impact_angle_to_slope_deg": flight - slope, "normal_speed": vn, "equivalent_drop_m": vn * vn / (2.0 * G) if vn > 0.0 else 0.0}


## Lip speed (m/s) whose flight comes down at profile x `target_x` (bisection; INF when out of reach).
static func speed_to_reach(jump_spec: Dictionary, target_x: float) -> float:
	var lo := 1.0
	var hi := 60.0
	if float(predict(jump_spec, hi).land_x) < target_x:
		return INF
	for _i in 40:
		var mid := 0.5 * (lo + hi)
		if float(predict(jump_spec, mid).land_x) < target_x:
			lo = mid
		else:
			hi = mid
	return hi


## Fits the landing of `jump_spec` to its take-off. The lip and the
## landing_height (top of the landing hill; <= 0 = `table_drop` below the lip,
## a tabletop) are kept. Chosen:
##  - landing_angle_deg = the flight path angle where the design_speed flight
##    meets the slope, less `mismatch_deg` (a few degrees into the slope keep
##    the touchdown positive without a hard hit),
##  - gap, so that the design flight comes down `hit_fraction` of the way along
##    the straight part of the slope,
##  - runout_radius, so that the straight slope takes `straight_share` of the
##    hill's height and one long concave arc the rest: a rider who overshoots
##    meets a slope that flattens gradually instead of the flat.
## table_height becomes 0 (a gap) when the landing tops out above the lip.
## The result carries `fit`: {design: predict(design_speed), window: [{f, v, ...predict}]
## for 0.9 / 0.95 / 1.05 / 1.1 x design_speed, v_on_slope: [min, max] lip speeds
## that come down on the knuckle or the straight slope}.
##
## Geometry to keep in mind: flights 10 % apart in speed land ~20 % of the
## distance apart, and a slope close to the flight path only crosses from one
## to the other slowly (slope length ~ separation x sin(flight) / sin(mismatch)).
## A well matched landing therefore has a narrow speed window unless the hill
## is very tall; the long run-out arc is what catches the fast rider.
static func fit_landing(jump_spec: Dictionary, mismatch_deg := 8.0, straight_share := 0.4, hit_fraction := 0.4) -> Dictionary:
	var s := spec(jump_spec)
	var v: float = s.design_speed
	var launch := deg_to_rad(launch_angle_deg(s, v))
	var pr := profile(s)
	var face := deg_to_rad(float(pr.lip_angle_deg))
	var lip_x: float = pr.x_lip
	var lip := Vector2(lip_x, float(pr.lip_h)) + Vector2(cos(face), sin(face)) * LAUNCH_LEAD      # start of the flight
	if float(s.landing_height) <= 0.0:
		s.landing_height = maxf(float(pr.lip_h) - float(s.table_drop), 0.3)
	var vx := v * cos(launch)
	var vy := v * sin(launch)
	var apex := lip.y + vy * vy / (2.0 * G)
	var land_h: float = minf(float(s.landing_height), apex - 0.2)
	s.landing_height = land_h
	if land_h > float(pr.lip_h) - 0.05:
		s.table_height = 0.0
	var y_hit := land_h * (1.0 - straight_share * hit_fraction)
	var x_hit := _x_at_height(lip, launch, v, y_hit)
	var vy_hit := sqrt(maxf(vy * vy - 2.0 * G * (y_hit - lip.y), 0.0))
	var al := clampf(atan2(vy_hit, vx) - deg_to_rad(mismatch_deg), deg_to_rad(6.0), deg_to_rad(60.0))
	s.landing_angle_deg = rad_to_deg(al)
	s.gap = x_hit - (land_h - y_hit) / tan(al) - lip_x
	s.runout_radius = (1.0 - straight_share) * land_h / (1.0 - cos(al))
	var pr2 := profile(s)
	var window := []
	for f: float in [0.9, 0.95, 1.05, 1.1]:
		var w := predict(s, v * f)
		w["f"] = f
		w["v"] = v * f
		window.append(w)
	s["fit"] = {"design": predict(s, v), "window": window,
			"v_on_slope": [speed_to_reach(s, float(pr2.x_knuckle) - 0.3), speed_to_reach(s, float(pr2.x_slope_end))]}
	return s


static func _x_at_height(lip: Vector2, launch: float, speed: float, h: float) -> float:
	var vx := speed * cos(launch)
	var vy := speed * sin(launch)
	var disc := vy * vy - 2.0 * G * (h - lip.y)
	if disc < 0.0:
		return NAN
	return lip.x + vx * (vy + sqrt(disc)) / G


## One line for logs / signs.
static func describe(jump_spec: Dictionary, lip_speed := -1.0) -> String:
	var s := spec(jump_spec)
	var v := lip_speed if lip_speed > 0.0 else float(s.design_speed)
	var pr := profile(s)
	var hit := predict(s, v)
	return "lip %.2f m @ %.0f deg (R %.1f, face %.2f m), gap %.1f m, landing %.1f deg from %.2f m | %.1f m/s: air %.2f s, %.1f m, apex %.1f m, %s, flight %.0f deg vs slope %.0f deg (%+.1f), vn %.1f m/s" % [
			float(pr.lip_h), float(pr.lip_angle_deg), float(pr.radius), float(pr.face_length), float(pr.x_knuckle) - float(pr.x_lip),
			float(pr.landing_angle_deg), float(pr.landing_h), v, hit.air_time, hit.distance, hit.apex_height, hit.zone,
			hit.flight_angle_deg, hit.slope_deg, hit.impact_angle_to_slope_deg, hit.normal_speed]


# ------------------------------------------------------------------ build ---

## Builds the jump under `parent` at `xform` (parent space; riding direction
## -Z, origin at the foot of the take-off). Returns the StaticBody3D: world
## layer, meta `surface`, meta `jump` (profile summary without the points),
## a MeshInstance3D "Mesh" and a trimesh CollisionShape3D "Collision" made of
## the same triangles. `material` null = a plain material in the surface's colour.
static func build(parent: Node3D, jump_name: String, xform: Transform3D, jump_spec: Dictionary, material: Material = null,
		backface_collision := false) -> StaticBody3D:
	var s := spec(jump_spec)
	var pr := profile(s)
	var pts: PackedVector2Array = pr.points
	var w_take: float = float(s.width) * 0.5
	var w_land: float = (float(s.landing_width) if float(s.landing_width) > 0.0 else float(s.width)) * 0.5
	var x_split: float = pr.x_table0 if bool(pr.has_landing) else INF     # the landing's width starts behind the lip's back face

	var body := StaticBody3D.new()
	body.name = jump_name
	body.collision_layer = LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", int(s.surface))
	var summary := pr.duplicate()
	summary.erase("points")
	summary["design_speed"] = float(s.design_speed)
	body.set_meta(&"jump", summary)
	body.transform = xform
	parent.add_child(body)

	var n := pts.size()
	# segment normals (profile plane) and smoothed vertex normals; creases stay sharp
	var seg_n: Array[Vector2] = []
	for i in n - 1:
		var d := pts[i + 1] - pts[i]
		seg_n.append(Vector2(-d.y, d.x).normalized() if d.length_squared() > 1e-10 else Vector2.UP)
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var faces := PackedVector3Array()
	for i in n - 1:
		var a := pts[i]
		var b := pts[i + 1]
		if a.distance_squared_to(b) < 1e-10:
			continue
		var half := w_land if 0.5 * (a.x + b.x) > x_split else w_take
		var na := seg_n[i]
		var nb := seg_n[i]
		if i > 0 and seg_n[i - 1].dot(seg_n[i]) > 0.92:
			na = (seg_n[i - 1] + seg_n[i]).normalized()
		if i < n - 2 and seg_n[i + 1].dot(seg_n[i]) > 0.92:
			nb = (seg_n[i + 1] + seg_n[i]).normalized()
		var l0 := _p3(a, -half)
		var r0 := _p3(a, half)
		var l1 := _p3(b, -half)
		var r1 := _p3(b, half)
		var n0 := Vector3(0.0, na.y, -na.x)
		var n1 := Vector3(0.0, nb.y, -nb.x)
		var flat := Vector3(0.0, seg_n[i].y, -seg_n[i].x)
		_tri(verts, normals, faces, l0, r0, r1, n0, n0, n1, flat)
		_tri(verts, normals, faces, l0, r1, l1, n0, n1, n1, flat)
		# side skirts down to the ground
		if a.y > 1e-5 or b.y > 1e-5:
			for side: float in [-1.0, 1.0]:
				var out := Vector3(side, 0.0, 0.0)
				var t0 := _p3(a, side * half)
				var t1 := _p3(b, side * half)
				var g0 := Vector3(t0.x, 0.0, t0.z)
				var g1 := Vector3(t1.x, 0.0, t1.z)
				_tri(verts, normals, faces, t0, t1, g1, out, out, out, out)
				_tri(verts, normals, faces, t0, g1, g0, out, out, out, out)
	# where the width changes (behind the lip), close the step with a wall facing back up the run-up
	if bool(pr.has_landing) and absf(w_land - w_take) > 1e-3:
		var y := height_at(pts, x_split + 1e-4)
		if y > 1e-4:
			var w0 := minf(w_take, w_land)
			var w1 := maxf(w_take, w_land)
			var facing := Vector3(0.0, 0.0, 1.0 if w_land > w_take else -1.0)
			for side: float in [-1.0, 1.0]:
				var a3 := Vector3(side * w0, y, -x_split)
				var b3 := Vector3(side * w1, y, -x_split)
				var a0 := Vector3(a3.x, 0.0, a3.z)
				var b0 := Vector3(b3.x, 0.0, b3.z)
				_tri(verts, normals, faces, a3, b3, b0, facing, facing, facing, facing)
				_tri(verts, normals, faces, a3, b0, a0, facing, facing, facing, facing)

	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_NORMAL] = normals
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	var mi := MeshInstance3D.new()
	mi.name = "Mesh"
	mi.mesh = mesh
	mi.material_override = material if material != null else default_material(int(s.surface))
	body.add_child(mi)
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = backface_collision
	shape.set_faces(faces)
	var col := CollisionShape3D.new()
	col.name = "Collision"
	col.shape = shape
	body.add_child(col)
	return body


static func _p3(p: Vector2, lateral: float) -> Vector3:
	return Vector3(lateral, p.y, -p.x)


## One triangle, wound so its front (Godot: clockwise) faces `out`; skipped when degenerate.
static func _tri(verts: PackedVector3Array, normals: PackedVector3Array, faces: PackedVector3Array,
		a: Vector3, b: Vector3, c: Vector3, na: Vector3, nb: Vector3, nc: Vector3, out: Vector3) -> void:
	var n := (c - a).cross(b - a)
	if n.length_squared() < 1e-12:
		return
	if n.dot(out) < 0.0:
		var tp := b
		b = c
		c = tp
		var tn := nb
		nb = nc
		nc = tn
	verts.append(a); verts.append(b); verts.append(c)
	normals.append(na); normals.append(nb); normals.append(nc)
	faces.append(a); faces.append(b); faces.append(c)


static func default_material(surface: int) -> StandardMaterial3D:
	const COLORS: Array[Color] = [Color(0.24, 0.24, 0.26), Color(0.10, 0.12, 0.16), Color(0.74, 0.74, 0.70), Color(0.52, 0.53, 0.55),
			Color(0.60, 0.36, 0.22), Color(0.58, 0.56, 0.50), Color(0.27, 0.18, 0.11), Color(0.86, 0.76, 0.52), Color(0.26, 0.50, 0.20),
			Color(0.62, 0.44, 0.24)]
	var mat := StandardMaterial3D.new()
	mat.albedo_color = COLORS[clampi(surface, 0, 9)]
	mat.roughness = 0.9
	return mat


## World-space helpers for a jump built at `xform`: where to start a run-up
## `runup` m before the foot of the take-off, the lip, the knuckle, the end.
## All on the surface (y = ground / profile height); `heading` = unit riding direction.
static func anchors(xform: Transform3D, jump_spec: Dictionary, runup := 50.0) -> Dictionary:
	var pr := profile(jump_spec)
	var fwd := -xform.basis.z
	var at := func(x: float, y: float) -> Vector3: return xform * Vector3(0.0, y, -x)
	var x_mid := 0.5 * (float(pr.x_knuckle) + float(pr.x_slope_end))
	return {"run_start": at.call(-runup, 0.0), "foot": at.call(0.0, 0.0), "lip": at.call(float(pr.x_lip), float(pr.lip_h)),
			"knuckle": at.call(float(pr.x_knuckle), float(pr.landing_h)), "landing_mid": at.call(x_mid, height_at(pr.points, x_mid)),
			"end": at.call(float(pr.x_end), 0.0), "heading": fwd, "yaw": atan2(-fwd.x, -fwd.z)}

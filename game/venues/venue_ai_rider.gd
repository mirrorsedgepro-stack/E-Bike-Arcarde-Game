class_name VenueAiRider
extends Node
## Scripted rider for a venue layout. Steering: the line's curvature a little
## ahead (feed-forward) plus feedback on cross-track and heading error turned
## into a lean request (`steer` = lean request, the bike's balance assist does
## the countersteering), with a loop on the measured lean at speed. Speed: a
## profile from the curvature with a braking pass, per-zone caps (jump
## take-off speeds, roll-over sections) and lateral offsets (bypass lanes).
## In the air it holds the bike's pitch to the slope it is going to land on
## with throttle / rear brake / body weight, like a rider would.
##
## Used by the venue ride tests, to derive medal targets, and as a demo rider.
## It drives the bike through set_input() only.

const G := 9.81

var bike: EBikeBody3D
var layout: VenueInfo.Layout
var tier := 3
var enabled := true
## Optional hook called after the controls are computed and before they are
## sent: modifier.call(self, controls). Controls: steer, throttle,
## front_brake, rear_brake, body_lat, body_fore, crouch.
var modifier := Callable()
var speed_scale := 1.0
var max_throttle := 1.0
## Path-tracking loop: natural frequency (rad/s) and damping ratio of the
## cross-track error; must stay well below the bike's lean response.
var steer_omega := 1.4
var steer_damping := 0.9
var curvature_preview := 0.5
var max_steer := 1.0
var lean_gain := 2.4
var loose_gain := 0.25
var dirt_gain := 0.5
var max_lean := deg_to_rad(40.0)
var settle_time := 0.6

# state for tests / HUD
var index := -1                  # nearest line point
var s := 0.0                     # arc length on the line
var cross_track := 0.0           # m, + = right of the line
var max_cross_track := 0.0
var laps := 0
var distance := 0.0              # cumulative progress (m)
var target_speed := 0.0
var controls := {}
## One entry per flight longer than 0.2 s: {s0, v0, s1, air_s, dist, impact, pitch_err_deg}.
var jumps: Array[Dictionary] = []

var _pts := PackedVector3Array()
var _v := PackedFloat32Array()
var _slope := PackedFloat32Array()
var _curv := PackedFloat32Array()
var _h := 1.0
var _n := 0
var _mu := 0.9
var _prev_index := -1
var _air_target := 0.0
var _air_pitch := NAN            # pitch on the previous airborne tick (rate estimate)
const AIR_RATE_LEAD := 0.22      # s of pitch rate the air controller looks ahead
var _air := {}
var _air_d := 0.0
var _land_wait := 0


func setup(player_bike: EBikeBody3D, venue_layout: VenueInfo.Layout, bike_tier: int) -> void:
	bike = player_bike
	layout = venue_layout
	tier = clampi(bike_tier, 1, 4)
	_prepare()
	index = -1
	_prev_index = -1
	laps = 0
	distance = 0.0
	max_cross_track = 0.0
	jumps.clear()
	_air = {}


func _tiered(v: Variant, fallback: float) -> float:
	if v is Array or v is PackedFloat32Array:
		return float(v[tier - 1])
	if v is float or v is int:
		return float(v)
	return fallback


func _prepare() -> void:
	var line := layout.line
	_n = line.size()
	_h = layout.line_step
	var ai := layout.ai
	_mu = float(ai.get("mu", 0.9))
	var lat_g := _tiered(ai.get("lat_g"), 0.6)
	var brake_g := _tiered(ai.get("brake_g"), 0.5)
	var top := _tiered(ai.get("top"), 30.0) * speed_scale
	var zones: Array = ai.get("zones", [])
	# lateral offsets
	var off := PackedFloat32Array()
	off.resize(_n)
	for z: Dictionary in zones:
		if not z.has("u") or not _applies(z):
			continue
		var uz := _tiered(z["u"], 0.0)
		if uz == 0.0:
			continue
		var ramp := float(z.get("ramp", 8.0))
		for i in _n:
			var w := _window(i * _h, z["s0"], z["s1"], ramp)
			if w > 0.0:
				off[i] += uz * w
	_pts.resize(_n)
	for i in _n:
		var a := line[_wrap(i - 1)]
		var b := line[_wrap(i + 1)]
		var t := Vector2(b.x - a.x, b.z - a.z).normalized()
		_pts[i] = line[i] + Vector3(-t.y, 0.0, t.x) * off[i]
	# curvature (over +-k points) and slope
	_curv.resize(_n)
	_slope.resize(_n)
	var k := maxi(1, int(round(2.0 / _h)))
	for i in _n:
		var a := _pts[_wrap(i - k)]
		var b := _pts[i]
		var c := _pts[_wrap(i + k)]
		var d0 := Vector2(b.x - a.x, b.z - a.z)
		var d1 := Vector2(c.x - b.x, c.z - b.z)
		var seg := (d0.length() + d1.length()) * 0.5
		_curv[i] = d0.angle_to(d1) / maxf(seg, 0.01)
		var p := line[_wrap(i - 1)]
		var q := line[_wrap(i + 1)]
		_slope[i] = (q.y - p.y) / maxf(Vector2(q.x - p.x, q.z - p.z).length(), 0.01)
	_v.resize(_n)
	var grip := PackedFloat32Array()
	grip.resize(_n)
	grip.fill(1.0)
	for z: Dictionary in zones:
		if z.has("g") and _applies(z):
			for i in _n:
				if _window(i * _h, z["s0"], z["s1"], 0.0) > 0.0:
					grip[i] = _tiered(z["g"], 1.0)
	for i in _n:
		var c := maxf(absf(_curv[i]), 1e-4)
		_v[i] = minf(top, sqrt(lat_g * grip[i] * G / c))
	for z: Dictionary in zones:
		if not z.has("v") or not _applies(z):
			continue
		var vz := _tiered(z["v"], 0.0) * speed_scale
		if vz <= 0.0:
			continue
		for i in _n:
			if _window(i * _h, z["s0"], z["s1"], 0.0) > 0.0:
				_v[i] = minf(_v[i], vz)
	var passes := 2 if layout.closed else 1
	for pass_i in passes:
		for q in _n:
			var i := _n - 1 - q
			if not layout.closed and i == _n - 1:
				continue
			var nxt := _v[_wrap(i + 1)]
			_v[i] = minf(_v[i], sqrt(nxt * nxt + 2.0 * brake_g * G * _h))


## A zone may be limited to some tiers with "tiers": [3, 4].
func _applies(z: Dictionary) -> bool:
	return not z.has("tiers") or tier in (z["tiers"] as Array)


func _wrap(i: int) -> int:
	return posmod(i, _n) if layout.closed else clampi(i, 0, _n - 1)


func _window(sv: float, s0: float, s1: float, ramp: float) -> float:
	var length := layout.length
	var span := s1 - s0
	var d := sv - s0
	if layout.closed:
		span = fposmod(span, length)
		d = fposmod(d + ramp, length) - ramp
	if d < -ramp or d > span + ramp:
		return 0.0
	if d < 0.0:
		return smoothstep(-ramp, 0.0, d)
	if d > span:
		return 1.0 - smoothstep(span, span + ramp, d)
	return 1.0


func speed_at(sv: float) -> float:
	return _v[_wrap(int(sv / _h))]


func line_point(i: int) -> Vector3:
	return _pts[_wrap(i)]


func _locate(pos: Vector3) -> void:
	var best := -1
	var best_d := INF
	if index < 0:
		for i in _n:
			var d := Vector2(_pts[i].x - pos.x, _pts[i].z - pos.z).length_squared() + absf(_pts[i].y - pos.y) * 4.0
			if d < best_d:
				best_d = d
				best = i
	else:
		var span := maxi(6, int(25.0 / _h))
		for k in range(-span / 3, span + 1):
			var i := index + k
			if layout.closed:
				i = posmod(i, _n)
			elif i < 0 or i >= _n:
				continue
			var d := Vector2(_pts[i].x - pos.x, _pts[i].z - pos.z).length_squared()
			if d < best_d:
				best_d = d
				best = i
	index = best


func _physics_process(_delta: float) -> void:
	if not enabled or bike == null or layout == null or _n < 4:
		return
	var t := bike.get_telemetry()
	var xf := bike.global_transform
	var pos := xf.origin
	_locate(pos)
	if _prev_index >= 0:
		var step := index - _prev_index
		if layout.closed:
			if step < -_n / 2:
				step += _n
				laps += 1
			elif step > _n / 2:
				step -= _n
				laps -= 1
		distance += step * _h
	_prev_index = index
	s = index * _h
	var fwd := -xf.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized() if fwd.length_squared() > 1e-6 else Vector3.FORWARD
	var rgt := Vector3(-fwd.z, 0.0, fwd.x)
	var a := _pts[_wrap(index - 1)]
	var b := _pts[_wrap(index + 1)]
	var tng := Vector3(b.x - a.x, 0.0, b.z - a.z).normalized()
	var rel := pos - _pts[index]
	cross_track = rel.dot(Vector3(-tng.z, 0.0, tng.x))
	max_cross_track = maxf(max_cross_track, absf(cross_track))

	var v: float = maxf(float(t.forward_speed), 0.0)
	# Path curvature a little ahead (the lean takes time to build) + feedback
	# on the cross-track and heading errors.
	var ve := maxf(v, 3.0)
	# 0 at walking / pump-track pace (the bike's own lean response is quick
	# there), 1 from 50 km/h (where it takes about a second).
	var fast := clampf((v - 6.0) / 8.0, 0.0, 1.0)
	var preview := _wrap(index + int(round(v * lerpf(0.35, curvature_preview, fast) / _h)))
	# Heading error from the direction of travel, not the bike's nose: the
	# nose swings the wrong way first when the bike countersteers, and feeding
	# that back makes the lean loop hunt.
	var vel := bike.linear_velocity
	var dir := Vector2(fwd.x, fwd.z)
	if Vector2(vel.x, vel.z).length() > 2.0:
		dir = Vector2(vel.x, vel.z).normalized()
	var psi := dir.angle_to(Vector2(tng.x, tng.z))
	var om := clampf(steer_omega * 6.0 / ve, 0.5 * steer_omega, steer_omega)
	var kappa := _curv[preview] + 2.0 * steer_damping * om / ve * psi - om * om / (ve * ve) * cross_track
	# Wanted lean, then an inner loop on the measured lean: the bike's own
	# lean response is slow at speed (about 1 s at 60 km/h), the P term
	# over-drives the stick to get there sooner.
	var lean := clampf(atan(v * v * kappa / G), -max_lean, max_lean)
	var cap := minf(deg_to_rad(52.0), atan(v * v / (3.0 * G)))
	var lean_now: float = t.lean_angle
	# Loose surfaces respond late and slide: a stiff lean loop oscillates there.
	var lg := lean_gain * fast
	if int(t.get("front_surface", 0)) >= 5:
		lg *= loose_gain
	elif int(t.get("front_surface", 0)) == 4:
		# Packed dirt: the bike now answers the stick in half a second and
		# without the old creep, and at the full gain this loop swung the big
		# bike from lock to lock on the way into a jump face.
		lg *= dirt_gain
	var steer := clampf(lean / maxf(cap, 0.03) + lg * (lean - lean_now), -max_steer, max_steer)
	if v < 2.5:
		steer = clampf(lean / maxf(cap, 0.03), -max_steer, max_steer)

	# Be at corner speed `settle_time` early: the balance assist caps the lean
	# by the grip left over from braking / driving, so the bike must be off
	# the brakes before it is asked to turn.
	var i_speed := _wrap(index + int(round(v * 0.12 / _h)))
	target_speed = _v[i_speed]
	var span := int(round(v * settle_time / _h))
	for q in range(1, span + 1):
		target_speed = minf(target_speed, _v[_wrap(i_speed + q)])
	# deceleration the profile asks for here (feed-forward) + speed error
	var i_dec := _wrap(i_speed + span)
	var decel := maxf(0.0, (_v[i_dec] - _v[_wrap(i_dec + 1)]) * maxf(_v[i_dec], 1.0) / _h)
	if v < target_speed - 0.5:
		decel = 0.0
	var throttle := 0.0
	var front := 0.0
	var rear := 0.0
	var fore := 0.0
	var err := target_speed - v
	if err > -0.3 and decel < 0.5:
		throttle = clampf(err * 0.45 + 0.06, 0.0, max_throttle)
	var want_decel := decel + maxf(0.0, -err - 0.3) * 1.6
	if want_decel > 0.6 and err < 0.5:
		var bk := clampf(want_decel / (G * 0.95), 0.0, 0.8)
		front = bk * (1.0 - 0.8 * absf(steer))
		rear = bk * 0.35
	# traction / wheelie management
	throttle = minf(throttle, clampf(1.15 - 1.25 * absf(steer), 0.08, 1.0))
	var pitch: float = t.pitch_angle
	var ground_pitch := atan(_slope[index])
	var rel_pitch := pitch - ground_pitch
	if rel_pitch > deg_to_rad(4.0):
		throttle *= clampf(1.0 - (rel_pitch - deg_to_rad(4.0)) / deg_to_rad(12.0), 0.0, 1.0)
	if throttle > 0.4:
		fore = 0.7

	if bool(t.airborne):
		var land := _wrap(index + int(round(v * 0.35 / _h)))
		_air_target = clampf(atan(_slope[land]), deg_to_rad(-22.0), deg_to_rad(12.0)) - deg_to_rad(2.0)
		# PD on pitch: the rate term stops the brake / body english from
		# over-rotating the bike on short flights (air control is strong)
		var rate := 0.0 if is_nan(_air_pitch) else (pitch - _air_pitch) / maxf(_delta, 1e-4)
		_air_pitch = pitch
		var e := _air_target - pitch - rate * AIR_RATE_LEAD
		steer = 0.0
		throttle = clampf(e * 6.0, 0.0, 1.0)
		rear = clampf(-e * 5.0 - 0.15, 0.0, 1.0)
		front = 0.0
		fore = clampf(-e * 5.0, -1.0, 1.0)   # stick back pulls the nose up (core v3 body english)
	else:
		_air_pitch = NAN
	# flight log
	var flying: bool = bool(t.airborne)
	if flying and _air.is_empty():
		_air = {"s0": s, "v0": v, "t": 0.0}
		_air_d = distance
	elif flying:
		_air.t += _delta
	elif not _air.is_empty():
		if float(_air.t) > 0.2:
			jumps.append({"s0": _air.s0, "v0": _air.v0, "s1": s, "air_s": _air.t, "dist": distance - _air_d,
					"impact": float(t.get("landing_impact", 0.0)), "pitch_err_deg": rad_to_deg(pitch - atan(_slope[index]))})
		_air = {}
	controls = {"steer": steer, "throttle": throttle, "front_brake": front, "rear_brake": rear, "body_lat": 0.0, "body_fore": fore, "crouch": 0.0}
	if modifier.is_valid():
		modifier.call(self, controls)
	bike.set_input(controls.steer, controls.throttle, controls.front_brake, controls.rear_brake, controls.body_lat, controls.body_fore, controls.crouch)

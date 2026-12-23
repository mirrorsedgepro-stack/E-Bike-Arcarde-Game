class_name RiderBodyDynamics
extends RefCounted
## The rider's body as spring-damper masses riding on the bike.
##
## The bike is an accelerating, rotating frame. A mass held to it by a spring
## and a damper obeys, in that frame,
##     x'' + 2 z w x' + w^2 x = -a
## where `a` is what the frame does that free fall does not: the bike's
## specific force (dv/dt - g) minus the 1 g it has standing still, in bike
## axes. So the same equation gives every reaction with the right sign:
##   braking      a = +Z (back)   -> chest pitches forward, hips slide forward
##   throttle     a = -Z          -> chest back, hips back (arms extend)
##   compression  a = +Y          -> pelvis sinks into the legs
##   airborne     a = -g          -> pelvis rises (unweighted, legs extend)
##   coordinated corner: the specific force stays along the bike's up axis,
##                so the body is pressed down, not thrown sideways
##   slide / side hit: a = +-X    -> upper body sways
## plus the bike's angular acceleration (snap into a wheelie, flick into a
## turn): the torso lags it.
##
## Each mass is a second-order system integrated with the exact solution of
## the damped oscillator for a step (unconditionally stable, the same motion
## at 60, 120 or 240 Hz). The static deflection under `a` is a / w^2 times a
## gain: the gains below are "metres (or radians) per m/s^2".
##
## Outputs are offsets for RiderRig's posture; the hands and feet stay where
## the IK puts them. No scene access, no allocation in step().


## Exact-step damped spring. `x` is the displacement from a moving target.
class Spring:
	var x := 0.0
	var v := 0.0
	var _a11 := 1.0
	var _a12 := 0.0
	var _a21 := 0.0
	var _a22 := 1.0

	func configure(frequency_hz: float, damping: float, dt: float) -> void:
		var w := TAU * maxf(frequency_hz, 0.01)
		var z := clampf(damping, 0.02, 0.999)
		var wd := w * sqrt(1.0 - z * z)
		var e := exp(-z * w * dt)
		var c := cos(wd * dt)
		var s := sin(wd * dt)
		_a11 = e * (c + z * w / wd * s)
		_a12 = e * s / wd
		_a21 = -e * w * w / wd * s
		_a22 = e * (c - z * w / wd * s)

	## One step toward `target`; returns the new position.
	func step(target: float) -> float:
		var y := x - target
		var nv := _a21 * y + _a22 * v
		x = target + _a11 * y + _a12 * v
		v = nv
		return x

	func reset(value := 0.0) -> void:
		x = value
		v = 0.0


# ------------------------------------------------------------- tuning ------
# Natural frequency (Hz) / damping ratio of each mass.
var pelvis_stand_hz := 2.3       ## legs as suspension, standing on the pegs
var pelvis_stand_damping := 0.50
var pelvis_seat_hz := 5.0        ## sitting: seat foam + a little leg
var pelvis_seat_damping := 0.75
var pelvis_slide_hz := 2.6       ## hips fore/aft and sideways on the seat
var pelvis_slide_damping := 0.75
var torso_hz := 1.9              ## torso pitching / rolling about the hips
var torso_damping := 0.55
var head_hz := 2.8               ## head on the neck
var head_damping := 0.45

# Static deflection per m/s^2 of frame acceleration.
var pelvis_stand_gain := 0.0048  ## m  (1 g -> 4.7 cm of leg travel)
var pelvis_seat_gain := 0.0012   ## m
var pelvis_slide_gain_seat := 0.0030
var pelvis_slide_gain_stand := 0.0065
var pelvis_side_gain := 0.0030
var torso_pitch_gain := 0.024    ## rad (hard braking at 9 m/s^2 -> 12 deg)
var torso_roll_gain := 0.018
var head_pitch_gain := 0.012
var head_roll_gain := 0.012
# Reaction to the bike's angular acceleration (rad per rad/s^2).
var torso_pitch_inertia := 0.0040
var torso_roll_inertia := 0.0035
var head_inertia := 0.0030

# Travel limits (m, rad), for a 1.78 m rider.
var pelvis_down_stand := 0.20
var pelvis_up_stand := 0.09
var pelvis_down_seat := 0.022
var pelvis_up_seat := 0.06
var pelvis_slide_limit := 0.09
var torso_pitch_limit := 0.36
var torso_roll_limit := 0.30
var head_limit := 0.30
## Frame accelerations are clipped to this (m/s^2) before driving the masses.
var accel_limit := 45.0
var ang_accel_limit := 60.0

# ------------------------------------------------------------- outputs -----
## Pelvis displacement, bike frame (+X right, +Y up, -Z forward), metres.
var pelvis := Vector3.ZERO
## Torso rotation on top of the posture: + = chest forward / leaning right.
var torso_pitch := 0.0
var torso_roll := 0.0
## Head relative to the torso: + = nodding forward / tilting right.
var head_pitch := 0.0
var head_roll := 0.0
## Vertical speed of the pelvis mass (m/s, + = rising).
var pelvis_speed := 0.0

var _dt := -1.0
var _y_stand := Spring.new()
var _y_seat := Spring.new()
var _z := Spring.new()
var _x := Spring.new()
var _pitch := Spring.new()
var _roll := Spring.new()
var _head_p := Spring.new()
var _head_r := Spring.new()


## Call when a tuning value changed (the springs are re-derived on the next step).
func invalidate() -> void:
	_dt = -1.0


func reset() -> void:
	for s: Spring in [_y_stand, _y_seat, _z, _x, _pitch, _roll, _head_p, _head_r]:
		s.reset()
	pelvis = Vector3.ZERO
	torso_pitch = 0.0
	torso_roll = 0.0
	head_pitch = 0.0
	head_roll = 0.0
	pelvis_speed = 0.0


## accel: frame acceleration felt by the rider, bike axes, m/s^2 (see header).
## ang_accel: the bike's angular acceleration, bike axes, rad/s^2.
## stand: 0 seated .. 1 standing on the pegs. scale: rider size (1 = 1.78 m).
func step(dt: float, accel: Vector3, ang_accel: Vector3, stand: float, scale: float) -> void:
	if dt <= 0.0:
		return
	if not is_equal_approx(dt, _dt):
		_dt = dt
		_y_stand.configure(pelvis_stand_hz, pelvis_stand_damping, dt)
		_y_seat.configure(pelvis_seat_hz, pelvis_seat_damping, dt)
		_z.configure(pelvis_slide_hz, pelvis_slide_damping, dt)
		_x.configure(pelvis_slide_hz, pelvis_slide_damping, dt)
		_pitch.configure(torso_hz, torso_damping, dt)
		_roll.configure(torso_hz, torso_damping, dt)
		_head_p.configure(head_hz, head_damping, dt)
		_head_r.configure(head_hz, head_damping, dt)
	if not (accel.is_finite() and ang_accel.is_finite()):
		accel = Vector3.ZERO
		ang_accel = Vector3.ZERO
	var ax := clampf(accel.x, -accel_limit, accel_limit)
	var ay := clampf(accel.y, -accel_limit, accel_limit)
	var az := clampf(accel.z, -accel_limit, accel_limit)
	var wx := clampf(ang_accel.x, -ang_accel_limit, ang_accel_limit)
	var wz := clampf(ang_accel.z, -ang_accel_limit, ang_accel_limit)

	# Pelvis on the legs: two masses (seated / standing), blended by stance.
	var ys := _y_stand.step(-ay * pelvis_stand_gain * scale)
	var lo := -pelvis_down_stand * scale
	var hi := pelvis_up_stand * scale
	if ys < lo:
		_y_stand.x = lo
		_y_stand.v = maxf(_y_stand.v, 0.0)
		ys = lo
	elif ys > hi:
		_y_stand.x = hi
		_y_stand.v = minf(_y_stand.v, 0.0)
		ys = hi
	var yt := _y_seat.step(-ay * pelvis_seat_gain * scale)
	lo = -pelvis_down_seat * scale
	hi = pelvis_up_seat * scale
	if yt < lo:
		_y_seat.x = lo
		_y_seat.v = maxf(_y_seat.v, 0.0)
		yt = lo
	elif yt > hi:
		_y_seat.x = hi
		_y_seat.v = minf(_y_seat.v, 0.0)
		yt = hi
	pelvis.y = lerpf(yt, ys, stand)
	pelvis_speed = lerpf(_y_seat.v, _y_stand.v, stand)

	var slide := pelvis_slide_limit * scale
	pelvis.z = _limit(_z, _z.step(-az * lerpf(pelvis_slide_gain_seat, pelvis_slide_gain_stand, stand) * scale), slide)
	pelvis.x = _limit(_x, _x.step(-ax * pelvis_side_gain * scale), slide * 0.6)

	# Torso about the hips. Nose-up angular acceleration = +X; roll right = -Z.
	torso_pitch = _limit(_pitch, _pitch.step(az * torso_pitch_gain + wx * torso_pitch_inertia), torso_pitch_limit)
	torso_roll = _limit(_roll, _roll.step(-ax * torso_roll_gain + wz * torso_roll_inertia), torso_roll_limit)
	# Head on the neck: the same forces, softer and less damped, so it lags
	# the torso and nods after it.
	head_pitch = _limit(_head_p, _head_p.step(az * head_pitch_gain + wx * head_inertia), head_limit)
	head_roll = _limit(_head_r, _head_r.step(-ax * head_roll_gain + wz * head_inertia), head_limit)


static func _limit(s: Spring, value: float, limit: float) -> float:
	if value > limit:
		s.x = limit
		s.v = minf(s.v, 0.0)
		return limit
	if value < -limit:
		s.x = -limit
		s.v = maxf(s.v, 0.0)
		return -limit
	return value

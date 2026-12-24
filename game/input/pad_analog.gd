class_name PadAnalog
extends RefCounted
## Controller shaping: raw stick / trigger values -> the analog inputs the bike
## expects. Pure and node-free, like KBVirtualAnalog for the keyboard:
##
##   var p := PadAnalog.new()
##   var out := p.step(dt, {"steer": lx, "body": Vector2(rx, -ry), "throttle": rt, "front_brake": lt}, speed_mps)
##
## Per axis, in this order:
##   1. inner dead zone with rescale (no step at its edge: the output starts
##      from 0 there), outer dead zone (a worn stick that only reaches 0.95
##      still gives full lock). The steering axis is cut axially (it is one
##      axis: a thumb resting forward must not let X noise through); the body
##      stick is cut radially (any direction, no dead cross).
##   2. response curve. Steering: out = (1 - e) x + e x^3 ("expo" e): a finite
##      slope at the centre, so small corrections do something, and finer than
##      linear there. The expo grows with speed (`steer_speed_expo`): the same
##      thumb movement around the centre is a smaller correction at 100 km/h
##      than at 20; full stick is always full lock.
##   3. smoothing: a one-pole low pass whose cut-off rises with how fast the
##      stick is moving (the "1 euro" filter). A stick held still is filtered
##      at `smooth_min_hz` (tremor, 8-bit steps and the 60 Hz staircase of a
##      stick read once per rendered frame are levelled), a flick opens the
##      filter up so it is not delayed. The steering request also moves at
##      most `steer_max_rate` per second (0.2 per 120 Hz tick), whatever the
##      frame rate the stick is read at. tests/control_feel_test.gd pins the
##      delay this adds.
##
## `raw` (all optional): steer -1..1 (+ right), body Vector2 (+x right, +y
## forward), throttle / front_brake 0..1, body_cut (bool: the stunt layer or
## the camera owns the right stick - the weight goes to 0 at once, unsmoothed). Output (reused between calls):
## steer, throttle, front_brake, body_x, body_y.

const DEFAULTS := {
	"stick_deadzone": 0.10,          # user setting ("Stick dead zone")
	"stick_outer_deadzone": 0.04,
	"trigger_deadzone": 0.04,
	"trigger_outer_deadzone": 0.03,
	"steer_expo": 0.45,              # user setting ("Steering response curve"): 0 = linear, 1 = cubic
	"steer_sensitivity": 1.0,        # user setting: > 1 reaches full lock before the stick's end, < 1 never does
	"steer_speed_expo": 0.25,        # added to steer_expo at and above steer_speed_hi_mps
	"steer_speed_lo_mps": 8.0,
	"steer_speed_hi_mps": 30.0,
	"body_curve": 1.3,               # power curves (1 = linear)
	"throttle_curve": 1.25,
	"brake_curve": 1.4,
	"smooth_min_hz": 4.5,            # sticks: cut-off while the stick is still
	"smooth_beta": 1.6,              # Hz of cut-off per (unit of travel / s) of stick speed
	"smooth_speed_hz": 10.0,         # low pass on the stick-speed estimate
	"steer_max_rate": 24.0,          # 1/s: the largest step of the steering request is this / tick rate
	"trigger_smooth_min_hz": 8.0,
	"trigger_smooth_beta": 2.0,
}

## One smoothed axis (step 3 above).
class Axis:
	var x := 0.0
	var _raw := 0.0
	var _speed := 0.0

	func reset() -> void:
		x = 0.0
		_raw = 0.0
		_speed = 0.0

	## `max_rate` > 0 limits how fast the output moves (1/s).
	func step(value: float, dt: float, min_hz: float, beta: float, speed_hz: float, max_rate := 0.0) -> float:
		var rate := (value - _raw) / dt
		_raw = value
		_speed += (rate - _speed) * (1.0 - exp(-TAU * speed_hz * dt))
		var cutoff := min_hz + beta * absf(_speed)
		var next := x + (value - x) * (1.0 - exp(-TAU * cutoff * dt))
		if absf(value - next) < 0.0005:
			next = value
		x = move_toward(x, next, max_rate * dt) if max_rate > 0.0 else next
		return x


var tuning: Dictionary = DEFAULTS.duplicate(true)
var out := {"steer": 0.0, "throttle": 0.0, "front_brake": 0.0, "body_x": 0.0, "body_y": 0.0}

var _steer := Axis.new()
var _throttle := Axis.new()
var _front := Axis.new()
var _body_x := Axis.new()
var _body_y := Axis.new()


func reset() -> void:
	for a: Axis in [_steer, _throttle, _front, _body_x, _body_y]:
		a.reset()
	for key: String in out:
		out[key] = 0.0


## Continues from these values (the keyboard had the bike until now).
func seed(steer: float, throttle: float, front_brake: float, body: Vector2) -> void:
	_steer.x = steer
	_throttle.x = throttle
	_front.x = front_brake
	_body_x.x = body.x
	_body_y.x = body.y


## Dead zones with rescale: 0 up to `inner`, 1 from `1 - outer`, linear between. Sign kept.
static func dead_zone(value: float, inner: float, outer: float) -> float:
	var mag := absf(value)
	if mag <= inner:
		return 0.0
	return signf(value) * minf((mag - inner) / maxf(1.0 - outer - inner, 0.001), 1.0)


## The same on a 2-D stick (radial: the direction is kept).
static func dead_zone_radial(value: Vector2, inner: float, outer: float) -> Vector2:
	var mag := value.length()
	if mag <= inner:
		return Vector2.ZERO
	return value / mag * minf((mag - inner) / maxf(1.0 - outer - inner, 0.001), 1.0)


## Expo curve on a value already in -1..1: (1 - e) x + e x^3.
static func expo(value: float, e: float) -> float:
	return (1.0 - e) * value + e * value * value * value


## The steering expo in effect at `speed` (m/s).
func steer_expo_at(speed: float) -> float:
	var lo: float = tuning.steer_speed_lo_mps
	var k := smoothstep(lo, maxf(float(tuning.steer_speed_hi_mps), lo + 0.001), absf(speed))
	return clampf(float(tuning.steer_expo) + float(tuning.steer_speed_expo) * k, 0.0, 0.95)


## Stick position -> steering request, before smoothing (the static curve).
func steer_curve(stick: float, speed: float) -> float:
	var x := dead_zone(stick, tuning.stick_deadzone, tuning.stick_outer_deadzone)
	x = clampf(x * float(tuning.steer_sensitivity), -1.0, 1.0)
	return expo(x, steer_expo_at(speed))


func trigger_curve(value: float, curve: float) -> float:
	var x := dead_zone(maxf(value, 0.0), tuning.trigger_deadzone, tuning.trigger_outer_deadzone)
	return pow(x, curve)


func step(dt: float, raw: Dictionary, speed: float) -> Dictionary:
	if dt <= 0.0:
		return out
	var min_hz: float = tuning.smooth_min_hz
	var beta: float = tuning.smooth_beta
	var speed_hz: float = tuning.smooth_speed_hz
	out.steer = _steer.step(steer_curve(float(raw.get("steer", 0.0)), speed), dt, min_hz, beta, speed_hz, tuning.steer_max_rate)
	var body: Vector2 = raw.get("body", Vector2.ZERO)
	body = dead_zone_radial(body, tuning.stick_deadzone, tuning.stick_outer_deadzone)
	var mag := body.length()
	if mag > 0.0:
		body = body / mag * pow(mag, float(tuning.body_curve))
	if bool(raw.get("body_cut", false)):
		_body_x.reset()
		_body_y.reset()
	out.body_x = _body_x.step(body.x, dt, min_hz, beta, speed_hz)
	out.body_y = _body_y.step(body.y, dt, min_hz, beta, speed_hz)
	min_hz = tuning.trigger_smooth_min_hz
	beta = tuning.trigger_smooth_beta
	out.throttle = _throttle.step(trigger_curve(float(raw.get("throttle", 0.0)), tuning.throttle_curve), dt, min_hz, beta, speed_hz)
	out.front_brake = _front.step(trigger_curve(float(raw.get("front_brake", 0.0)), tuning.brake_curve), dt, min_hz, beta, speed_hz)
	return out

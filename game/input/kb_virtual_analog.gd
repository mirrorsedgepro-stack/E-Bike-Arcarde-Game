class_name KBVirtualAnalog
extends RefCounted
## Virtual analog layer: turns binary keys (and, in Pro Mouse-Balance mode,
## mouse deltas) into the analog inputs the bike expects. Pure and node-free:
##
##   var f := KBVirtualAnalog.new()
##   var out := f.step(dt, raw, speed_mps, HandlingMode.REALISTIC)
##   bike.set_input(out.steer, out.throttle, out.front_brake, out.rear_brake,
##           out.body_x, out.body_y, out.crouch)
##
## `raw` (all optional, missing = released / 0):
##   steer_left, steer_right, throttle, front_brake, rear_brake : bool
##   lean_back, lean_fwd, whip_left, whip_right, crouch         : bool
##   mouse_balance : bool   Pro Mouse-Balance mode is on
##   mouse_look    : bool   right-click held: the mouse is free-look, not weight
##   mouse_dx, mouse_dy : float  mouse motion this tick (px; +x right, +y down)
##
## Output (the dictionary is reused between calls - copy it to keep it):
##   steer -1..1, throttle 0..1, front_brake 0..1, rear_brake 0..1,
##   body_x -1..1 (+ right), body_y -1..1 (+ forward), crouch 0..1
##
## Every constant lives in `tuning` (a copy of DEFAULTS); the Controls menu
## writes steer_sensitivity / throttle_ramp_scale / mouse_balance_sens /
## mouse_balance_invert_y into it. Gamepads never pass through here.

const DEFAULTS := {
	# --- steering (A / D) -------------------------------------------------
	# Exponential approach: steer += (target - steer) * (1 - exp(-rate * dt)).
	"steer_rise_rate": 9.0,            # 1/s while a key is held
	"steer_return_rate": 14.0,         # 1/s back to centre when released
	"steer_reverse_rate": 18.0,        # 1/s while the opposite key is held
	"steer_sensitivity": 1.0,          # user setting, scales the rise rate
	# Authority (max |steer|) vs speed: 1 below `lo`, falling smoothly to
	# `steer_min_authority` at and above `hi`.
	"steer_authority_lo_mps": 6.0,     # pump-track pace: full lock
	"steer_authority_hi_mps": 32.0,
	"steer_min_authority": 0.38,
	# --- throttle (W) -----------------------------------------------------
	"throttle_ramp_s": [0.18, 0.08],   # 0 -> 1, per HandlingMode (Realistic, Arcade)
	"throttle_release_s": 0.06,
	# Feathering: W pressed again this soon after a release climbs back
	# `gain` times faster (a fresh press still takes the full ramp).
	"throttle_repress_window_s": 0.30,
	"throttle_repress_gain": 3.0,
	"throttle_ramp_scale": 1.0,        # user setting ("throttle ramp speed"): >1 = faster
	"throttle_ceiling_min": 0.30,
	"throttle_ceiling_step": 0.05,     # per mouse-wheel notch
	# --- rear brake (Space) -----------------------------------------------
	"rear_tap_window_s": 0.12,         # released sooner than this = a tap
	"rear_tap_level": 0.30,            # the gentle feathering pulse (25-35 %)
	"rear_tap_pulse_s": 0.14,          # a tap keeps the brake on this long in total
	"rear_tap_attack_s": 0.04,         # 0 -> tap level
	"rear_hold_ramp_s": 0.32,          # tap level -> 100 % once held past the window
	"rear_release_s": 0.07,
	# --- front brake (S) --------------------------------------------------
	"front_ramp_s": 0.22,              # 0 -> cap
	"front_release_s": 0.08,
	"front_abs_window_s": 0.55,        # anti-lock modulation fades out over this
	"front_abs_initial_cap": 0.72,     # bite limit right after the press
	"front_abs_depth": 0.16,           # modulation depth (fraction of the level)
	"front_abs_hz": 9.0,
	# --- rider weight -----------------------------------------------------
	"body_rate": 6.0,                  # 1/s, keys (linear slew)
	"crouch_rate": 6.0,
	"mouse_balance_sens": 1.0,         # user setting
	"mouse_balance_px_full": 220.0,    # px of travel centre -> full deflection
	"mouse_balance_invert_y": false,   # false: pull the mouse back = lean back
	"mouse_balance_return_rate": 0.35, # 1/s gentle recentre (0 = stays put)
}

var tuning: Dictionary = DEFAULTS.duplicate(true)
## Live throttle ceiling (mouse wheel), 0.30 .. 1.0. Scales the throttle output.
var throttle_ceiling := 1.0

var out := {
	"steer": 0.0, "throttle": 0.0, "front_brake": 0.0, "rear_brake": 0.0,
	"body_x": 0.0, "body_y": 0.0, "crouch": 0.0,
}

var _steer := 0.0
var _throttle := 0.0           # ramp position before the ceiling
var _throttle_idle := 10.0     # s since the throttle key was last down
var _throttle_fast := false    # this press is a feathering re-press
var _front := 0.0
var _front_t := 0.0            # s since the front brake key went down
var _front_down := false
var _front_gain := 1.0
var _rear := 0.0
var _rear_t := 0.0             # s since the rear brake key went down
var _rear_down := false
var _rear_pulse_left := 0.0    # s of tap pulse still to play after release
var _body := Vector2.ZERO
var _crouch := 0.0


func reset() -> void:
	_steer = 0.0
	_throttle = 0.0
	_throttle_idle = 10.0
	_throttle_fast = false
	_front = 0.0
	_front_t = 0.0
	_front_down = false
	_rear = 0.0
	_rear_t = 0.0
	_rear_down = false
	_rear_pulse_left = 0.0
	_body = Vector2.ZERO
	_crouch = 0.0
	for key: String in out:
		out[key] = 0.0


## Largest |steer| the keys can ask for at `speed` (m/s). Monotonic, 1 -> min.
func steer_authority(speed: float) -> float:
	var lo: float = tuning.steer_authority_lo_mps
	var hi: float = tuning.steer_authority_hi_mps
	var k := smoothstep(lo, maxf(hi, lo + 0.001), absf(speed))
	return lerpf(1.0, tuning.steer_min_authority, k)


## Mouse wheel: `notches` > 0 raises the ceiling. Returns the new ceiling.
func adjust_ceiling(notches: int) -> float:
	throttle_ceiling = clampf(throttle_ceiling + float(notches) * float(tuning.throttle_ceiling_step),
			tuning.throttle_ceiling_min, 1.0)
	return throttle_ceiling


func set_ceiling(value: float) -> void:
	throttle_ceiling = clampf(value, tuning.throttle_ceiling_min, 1.0)


func step(dt: float, raw: Dictionary, speed: float, mode: int) -> Dictionary:
	if dt <= 0.0:
		return out

	# ---- steering ----
	var dir := float(bool(raw.get("steer_right", false))) - float(bool(raw.get("steer_left", false)))
	var target := dir * steer_authority(speed)
	var rate: float
	if dir == 0.0:
		rate = tuning.steer_return_rate
	elif _steer * dir < -0.02:
		rate = tuning.steer_reverse_rate
	else:
		rate = float(tuning.steer_rise_rate) * float(tuning.steer_sensitivity)
	_steer += (target - _steer) * (1.0 - exp(-rate * dt))
	if absf(target - _steer) < 0.002:
		_steer = target

	# ---- throttle ----
	var ramps: Array = tuning.throttle_ramp_s
	var ramp_s := float(ramps[clampi(mode, 0, ramps.size() - 1)]) / maxf(float(tuning.throttle_ramp_scale), 0.05)
	if bool(raw.get("throttle", false)):
		if _throttle_idle > 0.0:
			_throttle_fast = _throttle_idle <= float(tuning.throttle_repress_window_s)
			_throttle_idle = 0.0
		if _throttle_fast:
			ramp_s /= maxf(float(tuning.throttle_repress_gain), 1.0)
		_throttle = minf(1.0, _throttle + dt / maxf(ramp_s, 0.001))
	else:
		_throttle_idle += dt
		_throttle = maxf(0.0, _throttle - dt / maxf(float(tuning.throttle_release_s), 0.001))

	# ---- rear brake: tap = gentle pulse, hold = ramp to lock ----
	var rear_key := bool(raw.get("rear_brake", false))
	var tap_level: float = tuning.rear_tap_level
	if rear_key and not _rear_down:
		_rear_t = 0.0
		_rear_pulse_left = 0.0
	elif not rear_key and _rear_down and _rear_t < float(tuning.rear_tap_window_s):
		_rear_pulse_left = maxf(0.0, float(tuning.rear_tap_pulse_s) - _rear_t)
	_rear_down = rear_key
	var rear_target := 0.0
	var rear_rate := 1.0 / maxf(float(tuning.rear_release_s), 0.001)
	if rear_key:
		_rear_t += dt
		if _rear_t <= float(tuning.rear_tap_window_s):
			rear_target = tap_level
			rear_rate = tap_level / maxf(float(tuning.rear_tap_attack_s), 0.001)
		else:
			rear_target = 1.0
			rear_rate = (1.0 - tap_level) / maxf(float(tuning.rear_hold_ramp_s), 0.001)
	elif _rear_pulse_left > 0.0:
		_rear_pulse_left -= dt
		rear_target = tap_level
		rear_rate = tap_level / maxf(float(tuning.rear_tap_attack_s), 0.001)
	_rear = move_toward(_rear, rear_target, rear_rate * dt)

	# ---- front brake: ramp under a cap that opens up, with a fading pulse ----
	var front_key := bool(raw.get("front_brake", false))
	if front_key and not _front_down:
		_front_t = 0.0
	_front_down = front_key
	var front_out := 0.0
	if front_key:
		_front_t += dt
		_front = minf(1.0, _front + dt / maxf(float(tuning.front_ramp_s), 0.001))
		var window: float = maxf(float(tuning.front_abs_window_s), 0.001)
		var open := smoothstep(0.35, 1.0, _front_t / window)        # 0 = fresh press
		var cap := lerpf(tuning.front_abs_initial_cap, 1.0, open)
		var wave := 0.5 - 0.5 * cos(TAU * float(tuning.front_abs_hz) * _front_t)
		_front_gain = cap * (1.0 - float(tuning.front_abs_depth) * wave * (1.0 - open))
		front_out = _front * _front_gain
	else:
		_front = maxf(0.0, _front - dt / maxf(float(tuning.front_release_s), 0.001))
		front_out = _front * _front_gain

	# ---- rider weight ----
	if bool(raw.get("mouse_balance", false)):
		if not bool(raw.get("mouse_look", false)):
			var gain := float(tuning.mouse_balance_sens) / maxf(float(tuning.mouse_balance_px_full), 1.0)
			var dy := float(raw.get("mouse_dy", 0.0)) * gain
			if bool(tuning.mouse_balance_invert_y):
				dy = -dy
			# Mouse pulled toward the player (+y) = weight back (body_y < 0).
			_body.x = clampf(_body.x + float(raw.get("mouse_dx", 0.0)) * gain, -1.0, 1.0)
			_body.y = clampf(_body.y - dy, -1.0, 1.0)
		var back := exp(-float(tuning.mouse_balance_return_rate) * dt)
		_body *= back
		# The keys still work on top (a held key wins over the mouse position).
		var key_body := Vector2(
				float(bool(raw.get("whip_right", false))) - float(bool(raw.get("whip_left", false))),
				float(bool(raw.get("lean_fwd", false))) - float(bool(raw.get("lean_back", false))))
		if key_body.x != 0.0:
			_body.x = move_toward(_body.x, key_body.x, float(tuning.body_rate) * dt)
		if key_body.y != 0.0:
			_body.y = move_toward(_body.y, key_body.y, float(tuning.body_rate) * dt)
	else:
		var want := Vector2(
				float(bool(raw.get("whip_right", false))) - float(bool(raw.get("whip_left", false))),
				float(bool(raw.get("lean_fwd", false))) - float(bool(raw.get("lean_back", false))))
		_body = _body.move_toward(want, float(tuning.body_rate) * dt)
	_crouch = move_toward(_crouch, float(bool(raw.get("crouch", false))), float(tuning.crouch_rate) * dt)

	out.steer = _steer
	out.throttle = _throttle * throttle_ceiling
	out.front_brake = clampf(front_out, 0.0, 1.0)
	out.rear_brake = _rear
	out.body_x = _body.x
	out.body_y = _body.y
	out.crouch = _crouch
	return out

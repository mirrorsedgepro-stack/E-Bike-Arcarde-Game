extends Node
## Control feel: the path from the player's hands to the bike's inputs, and the
## chase camera, measured for smoothness. Headless:
##
##   godot --headless --path game --fixed-fps 120 res://tests/control_feel_test.tscn
##
## PadAnalog (controller shaping): the static stick -> steering curve is
##   monotonic, symmetric, zero in the dead zone, continuous at its edge and
##   full at the outer dead zone; steering is finer around the centre at speed;
##   the smoothed request never steps more than steer_max_rate per tick, adds
##   only a few ms on a flick, attenuates stick noise, swallows a sprung stick's
##   snap-back and does not depend on the rate the stick is read at (60 / 120 /
##   144 Hz against the 120 Hz physics tick).
## KBVirtualAnalog (keyboard): bounded steering step on press, release and
##   key swap; the same curve at a 60 Hz and a 120 Hz step.
## RiderInput (the real pipeline on the testbed): a stick event reaches the
##   bike's steering input on the next physics tick and half its final value
##   within 50 ms.
## ChaseCamera: the distance it hangs back does not depend on the frame time
##   (30 / 60 / 144 fps and uneven frames), one long frame does not pop it,
##   the player settings (field of view, shake, smoothing) are applied.
## InputBindings / ControlsMenu: the new settings clamp, survive a save and
##   have a row.
##
## The "legacy" numbers printed next to the new ones are the shaping the pad
## had before (axial dead zone 0.12, x^1.6, no smoothing) and the lerp-follow
## camera, re-implemented here for the comparison.
## Prints "CONTROL FEEL TEST: PASS" or the failures.

const DT := 1.0 / 120.0
const TMP_BINDINGS := "user://control_feel_test_bindings.json"

var _failures := PackedStringArray()
var _testbed: Testbed
var _input: RiderInput
var _phase := 0
var _ticks := 0
var _first_tick := -1
var _half_tick := -1
var _event_tick := -1


func _check(ok: bool, text: String) -> void:
	if not ok:
		_failures.append(text)


func _ready() -> void:
	process_physics_priority = 1000
	var mgr := InputHub.manager()
	mgr.bindings_path = TMP_BINDINGS
	mgr.bindings.reset_to_defaults()
	mgr.bindings.reset_settings()
	_test_pad_curve()
	_test_pad_dynamics()
	_test_pad_frame_rate()
	_test_keyboard()
	_test_settings()
	_test_camera()
	# The real pipeline: testbed bike + RiderInput, a stick event, count the ticks.
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_testbed.handling.use_save = false
	_input = _testbed.rider_input
	_phase = 1


# ------------------------------------------------------------ pad: statics ---

static func _legacy(value: float) -> float:
	var mag := absf(value)
	if mag <= 0.12:
		return 0.0
	return signf(value) * pow(minf((mag - 0.12) / 0.88, 1.0), 1.6)


func _test_pad_curve() -> void:
	for dz: float in [0.02, 0.10, 0.30]:
		var p := PadAnalog.new()
		p.tuning["stick_deadzone"] = dz
		for speed: float in [0.0, 12.0, 20.0, 45.0]:
			var prev := -2.0
			var mono := true
			var sym := 0.0
			var jump := 0.0
			for i: int in range(-1000, 1001):
				var x := i / 1000.0
				var y := p.steer_curve(x, speed)
				mono = mono and y >= prev - 1e-9
				if prev > -2.0:
					jump = maxf(jump, y - prev)
				prev = y
				sym = maxf(sym, absf(y + p.steer_curve(-x, speed)))
				if absf(x) <= dz:
					_check(y == 0.0, "dead zone %.2f: stick %.3f gives %.4f" % [dz, x, y])
			_check(mono, "steer curve not monotonic (dead zone %.2f, %.0f m/s)" % [dz, speed])
			_check(sym < 1e-9, "steer curve not symmetric (%.6f)" % sym)
			# 0.001 of stick never moves the request by more than 0.004: no step at the dead zone's edge.
			_check(jump < 0.004, "steer curve steps by %.4f (dead zone %.2f, %.0f m/s)" % [jump, dz, speed])
			_check(is_equal_approx(p.steer_curve(1.0, speed), 1.0) and is_equal_approx(p.steer_curve(0.965, speed), 1.0),
					"no full lock at the outer dead zone (%.0f m/s)" % speed)
			_check(is_equal_approx(p.steer_curve(-1.0, speed), -1.0), "no full left lock")
	var p := PadAnalog.new()
	# Just past the dead zone the bike answers (the old curve had no slope there).
	var slope := (p.steer_curve(0.20, 5.0) - p.steer_curve(0.15, 5.0)) / 0.05
	var slope_old := (_legacy(0.20) - _legacy(0.15)) / 0.05
	print("pad curve: slope just past the dead zone %.2f (legacy %.2f); stick 0.25 -> %.3f (legacy %.3f), 0.5 -> %.3f (%.3f), 0.8 -> %.3f (%.3f)" % [
			slope, slope_old, p.steer_curve(0.25, 5.0), _legacy(0.25), p.steer_curve(0.5, 5.0), _legacy(0.5), p.steer_curve(0.8, 5.0), _legacy(0.8)])
	_check(slope > 0.4, "steering is dead just past the dead zone (slope %.2f)" % slope)
	# Speed-sensitive: finer around the centre at speed, same full lock.
	var slow := p.steer_curve(0.3, 5.0)
	var fast := p.steer_curve(0.3, 33.0)
	print("pad curve: stick 0.30 -> %.3f at 18 km/h, %.3f at 120 km/h" % [slow, fast])
	_check(fast < slow * 0.8 and fast > slow * 0.4, "speed-sensitive steering: %.3f slow, %.3f fast" % [slow, fast])
	var prev_s := 2.0
	for v: int in range(0, 60, 2):
		var y := p.steer_curve(0.3, float(v))
		_check(y <= prev_s + 1e-9, "steering at 0.3 stick is not monotonic in speed")
		prev_s = y
	# Sensitivity: above 1 full lock comes earlier, below 1 it never comes.
	p.tuning["steer_sensitivity"] = 1.5
	_check(is_equal_approx(p.steer_curve(0.70, 0.0), 1.0), "sensitivity 1.5: no full lock at 0.70")
	p.tuning["steer_sensitivity"] = 0.5
	_check(p.steer_curve(1.0, 0.0) < 0.6, "sensitivity 0.5 still reaches full lock")
	# Triggers: nothing in the dead zone, full before the end, monotonic.
	p = PadAnalog.new()
	var prev_t := -1.0
	for i: int in 1001:
		var y := p.trigger_curve(i / 1000.0, p.tuning.throttle_curve)
		_check(y >= prev_t - 1e-9, "trigger curve not monotonic")
		prev_t = y
	_check(p.trigger_curve(0.04, 1.25) == 0.0 and is_equal_approx(p.trigger_curve(0.97, 1.25), 1.0) and p.trigger_curve(-1.0, 1.25) == 0.0,
			"trigger dead zones")
	# Body stick: radial (no dead cross), full at the rim in any direction.
	for a: int in 16:
		var dir := Vector2.RIGHT.rotated(TAU * a / 16.0)
		_check(PadAnalog.dead_zone_radial(dir * 0.09, 0.1, 0.04) == Vector2.ZERO, "body stick: not zero inside the dead zone")
		_check(is_equal_approx(PadAnalog.dead_zone_radial(dir, 0.1, 0.04).length(), 1.0), "body stick: not full at the rim")
		_check(PadAnalog.dead_zone_radial(dir * 0.3, 0.1, 0.04).normalized().is_equal_approx(dir), "body stick: direction changed")


# ----------------------------------------------------------- pad: dynamics ---

static func _ease(x: float) -> float:
	return smoothstep(0.0, 1.0, x)


# The scripted thumbs (stick X against time).
static func _hand(kind: String, t: float, rng: RandomNumberGenerator) -> float:
	match kind:
		"flick":       # full lock in 60 ms, held, let go in 30 ms
			return _ease((t - 0.1) / 0.06) if t < 0.6 else 1.0 - _ease((t - 0.6) / 0.03)
		"small":       # a correction: 0.20 -> 0.35 in 50 ms
			return 0.20 + 0.15 * _ease((t - 0.3) / 0.05)
		"sweep":       # lock to lock and back, 1.25 s each way
			return sin(TAU * 0.4 * t)
		"centre":      # small corrections around the centre
			return 0.25 * sin(TAU * 0.8 * t)
		"noise":       # a held thumb: tremor and 8-bit steps
			return roundf((0.35 + 0.02 * rng.randf_range(-1.0, 1.0) + 0.015 * sin(TAU * 9.0 * t)) * 127.0) / 127.0
		"snapback":    # let go from 0.9: the sprung stick overshoots and rings
			if t < 0.4:
				return 0.9 * _ease((t - 0.1) / 0.08)
			var x := 0.9 * exp(-(t - 0.4) / 0.012) * cos(TAU * 28.0 * (t - 0.4))
			return x if absf(x) >= 0.004 else 0.0
	return 0.0


# Runs `kind` for `seconds`: the stick is read every 1 / read_hz s (the frame
# rate), the filter steps at 120 Hz. Returns [new, legacy, raw-through-the-new-curve].
func _run_pad(kind: String, seconds: float, read_hz := 120.0, speed := 11.0) -> Array:
	var p := PadAnalog.new()
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var a := PackedFloat64Array()
	var b := PackedFloat64Array()
	var c := PackedFloat64Array()
	var held := 0.0
	var next_read := 0.0
	for i: int in int(seconds * 120.0):
		var t := i * DT
		while next_read <= t + 1e-9:
			held = _hand(kind, next_read, rng)
			next_read += 1.0 / read_hz
		a.append(p.step(DT, {"steer": held}, speed).steer)
		b.append(_legacy(held))
		c.append(p.steer_curve(held, speed))
	return [a, b, c]


static func _max_step(s: PackedFloat64Array) -> float:
	var m := 0.0
	for i: int in range(1, s.size()):
		m = maxf(m, absf(s[i] - s[i - 1]))
	return m


# RMS of the second difference: how much the signal's rate changes from tick to tick.
static func _rough(s: PackedFloat64Array, from := 2) -> float:
	var sum := 0.0
	for i: int in range(maxi(from, 2), s.size()):
		sum += pow(s[i] - 2.0 * s[i - 1] + s[i - 2], 2.0)
	return sqrt(sum / maxf(s.size() - maxi(from, 2), 1.0))


# First time (s) `s` is at or past `level` (rising).
static func _t_cross(s: PackedFloat64Array, level: float, from_t := 0.0) -> float:
	for i: int in range(int(from_t * 120.0), s.size()):
		if s[i] >= level:
			if i == 0 or s[i] == s[i - 1]:
				return i * DT
			return (i - 1 + (level - s[i - 1]) / (s[i] - s[i - 1])) * DT
	return -1.0


func _test_pad_dynamics() -> void:
	var p := PadAnalog.new()
	var limit := float(p.tuning.steer_max_rate) * DT
	# Bounded step, whatever the hand does.
	for kind: String in ["flick", "small", "sweep", "centre", "noise", "snapback"]:
		for hz: float in [60.0, 120.0, 144.0]:
			var r := _run_pad(kind, 2.0, hz)
			_check(_max_step(r[0]) <= limit + 1e-6, "%s read at %d Hz: steering steps by %.3f per tick (limit %.3f)" % [kind, hz, _max_step(r[0]), limit])
	var flick := _run_pad("flick", 1.2)
	var flick60 := _run_pad("flick", 1.2, 60.0)
	print("pad flick: largest step per tick %.3f at 120 Hz, %.3f read at 60 Hz (legacy %.3f / %.3f)" % [
			_max_step(flick[0]), _max_step(flick60[0]), _max_step(flick[1]), _max_step(flick60[1])])
	# Latency: time the smoothed request is behind the unsmoothed curve at half way.
	var lag_flick := _t_cross(flick[0], 0.5) - _t_cross(flick[2], 0.5)
	var small := _run_pad("small", 1.0)
	var lo: float = small[2][int(0.25 * 120)]
	var hi: float = small[2][small[2].size() - 1]
	var lag_small := _t_cross(small[0], (lo + hi) * 0.5, 0.25) - _t_cross(small[2], (lo + hi) * 0.5, 0.25)
	# Release: time to come down through half from full lock.
	var rel := PackedFloat64Array()
	var rel_raw := PackedFloat64Array()
	for i: int in range(int(0.55 * 120), flick[0].size()):
		rel.append(1.0 - flick[0][i])
		rel_raw.append(1.0 - flick[2][i])
	var lag_release := _t_cross(rel, 0.5) - _t_cross(rel_raw, 0.5)
	print("pad smoothing delay: flick %.1f ms, release %.1f ms, small correction %.1f ms" % [lag_flick * 1000.0, lag_release * 1000.0, lag_small * 1000.0])
	_check(lag_flick >= 0.0 and lag_flick < 0.012, "flick delayed by %.1f ms" % (lag_flick * 1000.0))
	_check(lag_release >= 0.0 and lag_release < 0.02, "release delayed by %.1f ms" % (lag_release * 1000.0))
	_check(lag_small >= 0.0 and lag_small < 0.035, "small correction delayed by %.1f ms" % (lag_small * 1000.0))
	_check(absf(flick[0][int(0.5 * 120)] - 1.0) < 1e-6, "full stick does not settle at full lock")
	_check(flick[0][flick[0].size() - 1] == 0.0, "released stick does not settle at exactly 0")
	# No overshoot on the way up or down.
	var peak := 0.0
	var trough := 0.0
	for v: float in flick[0]:
		peak = maxf(peak, v)
		trough = minf(trough, v)
	_check(peak <= 1.0 + 1e-9 and trough >= -1e-9, "flick overshoots (%.3f .. %.3f)" % [trough, peak])
	# Noise: tremor and quantisation steps are levelled.
	var noise := _run_pad("noise", 4.0)
	var gain := _rough(noise[0], 120) / _rough(noise[2], 120)
	print("pad noise: tick-to-tick roughness %.5f, unsmoothed %.5f (x%.2f); legacy %.5f" % [_rough(noise[0], 120), _rough(noise[2], 120), gain, _rough(noise[1], 120)])
	_check(gain < 0.35, "stick noise only reduced to %.2f" % gain)
	# Snap-back: the ring of a released stick does not steer the other way.
	var snap := _run_pad("snapback", 1.2)
	var opp := 0.0
	var opp_raw := 0.0
	for i: int in snap[0].size():
		opp = minf(opp, snap[0][i])
		opp_raw = minf(opp_raw, snap[2][i])
	print("pad snap-back: opposite steer %.3f (unsmoothed %.3f, legacy %.3f)" % [absf(opp), absf(opp_raw), 0.031])
	_check(-opp < 0.02, "snap-back steers the other way by %.3f" % -opp)
	_check(snap[0][snap[0].size() - 1] == 0.0, "snap-back does not settle at 0")


func _test_pad_frame_rate() -> void:
	# The same hand, the stick read once per rendered frame at 60 / 144 Hz:
	# the request must be the one a 120 Hz read gives, without the staircase.
	for kind: String in ["sweep", "centre", "flick"]:
		var ref := _run_pad(kind, 2.0, 120.0)
		for hz: float in [60.0, 144.0]:
			var r := _run_pad(kind, 2.0, hz)
			var worst := 0.0
			for i: int in ref[0].size():
				worst = maxf(worst, absf(r[0][i] - ref[0][i]))
			# Reading late by up to a frame is the stick's own motion over that frame; nothing beyond it.
			var allowed := 0.03 if kind != "flick" else 0.30
			_check(worst < allowed, "%s read at %d Hz differs from 120 Hz by %.3f" % [kind, hz, worst])
			if kind == "sweep":
				var ratio := _rough(r[0]) / maxf(_rough(ref[0]), 1e-9)
				var ratio_old := _rough(r[1]) / maxf(_rough(ref[1]), 1e-9)
				print("pad sweep read at %d Hz: roughness x%.1f of the 120 Hz read (legacy x%.1f), largest step %.4f (legacy %.4f)" % [
						hz, ratio, ratio_old, _max_step(r[0]), _max_step(r[1])])
				_check(_rough(r[0]) < _rough(r[1]) * 0.5, "sweep read at %d Hz is still a staircase (%.5f, legacy %.5f)" % [hz, _rough(r[0]), _rough(r[1])])
	# A different physics tick gives the same request (the filter is written in time, not in ticks).
	var a := PadAnalog.new()
	var b := PadAnalog.new()
	var rng := RandomNumberGenerator.new()
	var worst_dt := 0.0
	for i: int in 240:
		var t := i * DT
		var ya: float = a.step(DT, {"steer": _hand("centre", t, rng)}, 11.0).steer
		if i % 2 == 1:
			var yb: float = b.step(DT * 2.0, {"steer": _hand("centre", t, rng)}, 11.0).steer
			worst_dt = maxf(worst_dt, absf(ya - yb))
	_check(worst_dt < 0.01, "60 Hz and 120 Hz filter steps differ by %.4f" % worst_dt)


# ---------------------------------------------------------------- keyboard ---

func _test_keyboard() -> void:
	var f := KBVirtualAnalog.new()
	var s := PackedFloat64Array()
	# D down 0.6 s, swap to A for 0.6 s, release.
	for i: int in 240:
		var t := i * DT
		s.append(f.step(DT, {"steer_right": t < 0.6, "steer_left": t >= 0.6 and t < 1.2}, 3.0, 0).steer)
	var worst := _max_step(s)
	print("keyboard steer: largest step per tick %.3f over press / swap / release (0.256 before the second stage)" % worst)
	_check(worst < 0.16, "keyboard steering steps by %.3f per tick" % worst)
	_check(absf(s[1] - s[0]) < 0.04, "keyboard steering starts with a step (%.3f)" % absf(s[1] - s[0]))
	var t50 := _t_cross(s, 0.5)
	_check(t50 > 0.0 and t50 < 0.13, "keyboard steering half way after %.3f s" % t50)
	_check(s[s.size() - 1] == 0.0, "keyboard steering does not return to 0")
	var lo := 0.0
	var hi := 0.0
	for v: float in s:
		lo = minf(lo, v)
		hi = maxf(hi, v)
	_check(hi <= 1.0 and lo >= -1.0, "keyboard steering overshoots")
	# The same curve from a 60 Hz step.
	var a := KBVirtualAnalog.new()
	var b := KBVirtualAnalog.new()
	var diff := 0.0
	for i: int in 120:
		var ya: float = a.step(DT, {"steer_right": true}, 3.0, 0).steer
		if i % 2 == 1:
			diff = maxf(diff, absf(ya - float(b.step(DT * 2.0, {"steer_right": true}, 3.0, 0).steer)))
	_check(diff < 0.03, "keyboard steering differs by %.3f between a 60 Hz and a 120 Hz step" % diff)


# ---------------------------------------------------------------- settings ---

func _test_settings() -> void:
	var b := InputBindings.new()
	for key: String in ["pad_deadzone", "pad_steer_sensitivity", "pad_steer_curve", "camera_smoothing", "camera_shake", "camera_fov"]:
		_check(b.settings.has(key), "setting %s missing" % key)
	b.set_setting("pad_deadzone", 0.9)
	b.set_setting("camera_fov", 500)
	b.set_setting("pad_steer_curve", -3.0)
	b.set_setting("camera_shake", "lots")
	_check(is_equal_approx(b.settings.pad_deadzone, 0.30) and is_equal_approx(b.settings.camera_fov, 90.0)
			and is_equal_approx(b.settings.pad_steer_curve, 0.0) and is_equal_approx(b.settings.camera_shake, 1.0),
			"settings not clamped: %s" % [b.settings])
	b.set_setting("pad_deadzone", 0.18)
	b.set_setting("camera_fov", 78.0)
	b.set_setting("camera_shake", 0.0)
	_check(b.save_file(TMP_BINDINGS), "bindings file not written")
	var c := InputBindings.new()
	c.load_file(TMP_BINDINGS)
	_check(is_equal_approx(c.settings.pad_deadzone, 0.18) and is_equal_approx(c.settings.camera_fov, 78.0) and is_equal_approx(c.settings.camera_shake, 0.0),
			"settings after reload: %s" % [c.settings])
	DirAccess.remove_absolute(ProjectSettings.globalize_path(TMP_BINDINGS))
	# A file from before these settings existed loads with their defaults.
	var old := InputBindings.new()
	_check(old.from_variant({"version": 1, "settings": {"steer_sensitivity": 1.4}, "bindings": {}}), "old file refused")
	_check(is_equal_approx(old.settings.pad_deadzone, 0.10) and is_equal_approx(old.settings.camera_fov, 66.0) and is_equal_approx(old.settings.steer_sensitivity, 1.4),
			"old file: %s" % [old.settings])
	var menu := ControlsMenu.new()
	add_child(menu)
	for key: String in ["pad_deadzone", "pad_steer_sensitivity", "pad_steer_curve", "steer_sensitivity", "camera_smoothing", "camera_shake", "camera_fov"]:
		_check(menu._sliders.has(key), "Controls menu has no row for %s" % key)
	menu.open()
	(menu._sliders["camera_fov"] as HSlider).value = 80.0
	(menu._sliders["pad_deadzone"] as HSlider).value = 0.15
	_check(is_equal_approx(float(InputHub.setting("camera_fov")), 80.0) and is_equal_approx(float(InputHub.setting("pad_deadzone")), 0.15),
			"the sliders do not write the settings")
	menu.close()
	menu.queue_free()
	InputHub.bindings().reset_settings()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(TMP_BINDINGS))


# ------------------------------------------------------------------ camera ---

# A target riding a straight line then a constant turn; returns [camera distance
# to the target, camera yaw] after `seconds`, stepping the camera with `frames`.
func _fly(cam: ChaseCamera, target: Node3D, speed: float, frame_times: Callable, seconds: float, legacy: bool) -> Vector2:
	var pos := Vector3(0.0, 0.6, 0.0)
	var yaw := 0.0
	target.global_transform = Transform3D(Basis.IDENTITY, pos)
	cam.snap()
	var old_pos := cam.global_position
	var t := 0.0
	var n := 0
	while t < seconds - 1e-6:
		var dt := minf(float(frame_times.call(n)), seconds - t)
		n += 1
		t += dt
		# Straight for 2 s, then a steady 0.35 rad/s turn (the path is exact at any frame time).
		yaw = 0.35 * maxf(t - 2.0, 0.0)
		var fwd := Vector3.FORWARD.rotated(Vector3.UP, yaw)
		pos = Vector3(0.0, 0.6, -speed * minf(t, 2.0)) + Vector3(cos(yaw) - 1.0, 0.0, -sin(yaw)) * (speed / 0.35)
		var xf := Transform3D(Basis(Vector3.UP, yaw), pos)
		cam.advance(dt, xf, fwd * speed)
		if legacy:
			# What the camera did before: lerp from where it was toward the same place.
			var desired := cam.global_position + cam._vel_smooth * (cam.smoothing / cam.position_stiffness)
			old_pos = old_pos.lerp(desired, 1.0 - exp(-cam.position_stiffness * dt))
	var at := old_pos if legacy else cam.global_position
	return Vector2(at.distance_to(pos), cam.global_transform.basis.get_euler(EULER_ORDER_YXZ).y)


func _test_camera() -> void:
	var target := RigidBody3D.new()
	target.freeze = true
	add_child(target)
	var cam := ChaseCamera.new()
	cam.target_path = target.get_path()
	cam.use_player_settings = false
	cam.shake_gain = 0.0
	add_child(cam)
	cam.set_process(false)
	cam.set_physics_process(false)
	var rng := RandomNumberGenerator.new()
	rng.seed = 3
	var paces := {
		"30 fps": func(_n: int) -> float: return 1.0 / 30.0,
		"60 fps": func(_n: int) -> float: return 1.0 / 60.0,
		"144 fps": func(_n: int) -> float: return 1.0 / 144.0,
		"uneven 8-25 ms": func(_n: int) -> float: return rng.randf_range(0.008, 0.025),
		"60 fps + one 80 ms frame": func(n: int) -> float: return 0.08 if n == 100 else 1.0 / 60.0,
	}
	for legacy: bool in [true, false]:
		var lo := INF
		var hi := -INF
		var yaw_lo := INF
		var yaw_hi := -INF
		var parts := PackedStringArray()
		for label: String in paces:
			for seconds: float in [1.9, 4.0]:
				var r := _fly(cam, target, 70.0 / 3.6, paces[label], seconds, legacy)
				if seconds < 2.0:
					lo = minf(lo, r.x)
					hi = maxf(hi, r.x)
					parts.append("%s %.3f m" % [label, r.x])
				else:
					yaw_lo = minf(yaw_lo, r.y)
					yaw_hi = maxf(yaw_hi, r.y)
		print("camera at 70 km/h (%s): distance to the bike  %s; spread %.1f mm" % [
				"legacy lerp" if legacy else "now", ", ".join(parts), (hi - lo) * 1000.0])
		if not legacy:
			_check(hi - lo < 0.005, "camera distance depends on the frame time (%.1f mm)" % ((hi - lo) * 1000.0))
			_check(rad_to_deg(yaw_hi - yaw_lo) < 0.5, "camera yaw in a turn depends on the frame time (%.2f deg)" % rad_to_deg(yaw_hi - yaw_lo))
	# One long frame: the camera is where an even run puts it one frame later (no pop).
	var even := func(_n: int) -> float: return 1.0 / 60.0
	var d_even := _fly(cam, target, 70.0 / 3.6, even, 1.5, false).x
	var hitch := func(n: int) -> float: return 0.08 if n == 80 else 1.0 / 60.0
	var d_hitch := _fly(cam, target, 70.0 / 3.6, hitch, 1.5, false).x
	_check(absf(d_even - d_hitch) < 0.002, "a long frame pops the camera by %.1f mm" % (absf(d_even - d_hitch) * 1000.0))
	# Smoothing 0: bolted to the bike at the view's own distance.
	cam.smoothing = 0.0
	var rigid := _fly(cam, target, 70.0 / 3.6, even, 1.5, false).x
	var rest := Vector2(cam.distance, cam.height).length()
	_check(absf(rigid - rest) < 0.01, "smoothing 0: camera %.3f m from the bike, want %.3f" % [rigid, rest])
	cam.smoothing = 1.0
	var soft := _fly(cam, target, 70.0 / 3.6, even, 1.5, false).x
	_check(soft > rigid + 1.5, "smoothing 1 does not hang back at speed (%.2f vs %.2f m)" % [soft, rigid])
	# Player settings reach the camera.
	cam.use_player_settings = true
	var bindings := InputHub.bindings()
	bindings.set_setting("camera_fov", 80.0)
	bindings.set_setting("camera_shake", 0.0)
	bindings.set_setting("camera_smoothing", 0.5)
	cam._sync_settings()
	_check(is_equal_approx(cam.base_fov, 80.0) and is_equal_approx(cam.max_fov, 104.0) and cam.shake_gain == 0.0 and is_equal_approx(cam.smoothing, 0.5),
			"camera settings not applied (fov %.1f..%.1f, shake %.2f, smoothing %.2f)" % [cam.base_fov, cam.max_fov, cam.shake_gain, cam.smoothing])
	bindings.reset_settings()
	cam.queue_free()
	target.queue_free()


# -------------------------------------------------- pipeline (physics ticks) ---

func _physics_process(_delta: float) -> void:
	if _phase == 0:
		return
	_ticks += 1
	match _phase:
		1:
			if _ticks == 30:
				# A pad button makes the controller the active device.
				var ev := InputEventJoypadButton.new()
				ev.device = 0
				ev.button_index = JOY_BUTTON_DPAD_LEFT
				ev.pressed = false
				Input.parse_input_event(ev)
			if _ticks == 60:
				_check(not _input.is_keyboard_active(), "the pad event did not select the controller path")
				_check(_input._steer == 0.0 and _input._throttle == 0.0, "inputs not at rest before the stick moves")
				_stick(JOY_AXIS_LEFT_X, 1.0)
				_stick(JOY_AXIS_TRIGGER_RIGHT, 1.0)
				_event_tick = _ticks
				_phase = 2
		2:
			if _first_tick < 0 and _input._steer > 0.0:
				_first_tick = _ticks
			if _half_tick < 0 and _input._steer >= 0.5:
				_half_tick = _ticks
			if _ticks > _event_tick + 40:
				var first_ms := (_first_tick - _event_tick) * DT * 1000.0
				var half_ms := (_half_tick - _event_tick) * DT * 1000.0
				print("pipeline: stick event -> first steering input %.1f ms, half lock %.1f ms, full %s; throttle %.2f" % [
						first_ms, half_ms, str(is_equal_approx(_input._steer, 1.0)), _input._throttle])
				_check(_first_tick >= 0 and _first_tick - _event_tick <= 1, "stick event took %d ticks to reach the bike's input" % (_first_tick - _event_tick))
				_check(_half_tick >= 0 and half_ms <= 50.0, "half lock %.1f ms after the stick event" % half_ms)
				_check(is_equal_approx(_input._steer, 1.0) and is_equal_approx(_input._throttle, 1.0), "full stick / trigger did not reach 1")
				_stick(JOY_AXIS_LEFT_X, 0.0)
				_stick(JOY_AXIS_TRIGGER_RIGHT, 0.0)
				_event_tick = _ticks
				_phase = 3
		3:
			if _ticks > _event_tick + 40:
				_check(_input._steer == 0.0 and _input._throttle == 0.0, "released stick / trigger: steer %.4f, throttle %.4f" % [_input._steer, _input._throttle])
				# Dead zone setting reaches the filter; a stick at 5 % only steers below it.
				InputHub.bindings().set_setting("pad_deadzone", 0.02)
				_stick(JOY_AXIS_LEFT_X, 0.05)
				_event_tick = _ticks
				_phase = 4
		4:
			if _ticks > _event_tick + 40:
				_check(is_equal_approx(float(_input.pad.tuning.stick_deadzone), 0.02), "dead zone setting did not reach the pad filter")
				_check(_input._steer > 0.005 and _input._steer < 0.05, "stick at 5 %% with a 2 %% dead zone: steer %.4f" % _input._steer)
				_stick(JOY_AXIS_LEFT_X, 0.0)
				InputHub.bindings().reset_settings()
				_finish()


func _stick(axis: JoyAxis, value: float) -> void:
	var ev := InputEventJoypadMotion.new()
	ev.device = 0
	ev.axis = axis
	ev.axis_value = value
	Input.parse_input_event(ev)


func _finish() -> void:
	_phase = 0
	DirAccess.remove_absolute(ProjectSettings.globalize_path(TMP_BINDINGS))
	if _failures.is_empty():
		print("CONTROL FEEL TEST: PASS")
	else:
		print("CONTROL FEEL TEST: FAIL (%d)" % _failures.size())
		for f: String in _failures:
			print("  - ", f)
	get_tree().quit(0 if _failures.is_empty() else 1)

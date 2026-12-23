extends Node3D
## Bunny hop, rail approach and keyboard riding with the REAL bike (PlayerBike
## + native sim + Jolt) on a flat plane, headless:
##
##   godot --headless --path game --fixed-fps 120 res://tests/rider_moves_test.tscn [-- --only=hop|rail|keys|stops] [-- --trace]
##
## hop    every tier, Realistic and Arcade, gamepad (the button is a step) and
##        keyboard (KBVirtualAnalog ramps the crouch): wheel clearance and air
##        time of a hop off the flat at 25 km/h.
## rail   the lock-on table: a ridden approach to a straight rail with a
##        bunny hop, over approach speed, angle to the rail, rail height and
##        how long before the rail the rider lets go of the crouch; Realistic
##        and Arcade, tier 1 (and one line for tiers 2..4).
## keys   plain riding on the keyboard in Realistic: a "player" who follows a
##        lane with taps of A / D (sees the bike 0.12 s late, changes a key at
##        most every 0.07 s) for 40 s per bike and speed, lane changes
##        included. Counts falls, and ends every ride with S + Space held
##        to a standstill (KEYS_MORE=1: more speeds, KEYS_S=<s>: ride length).
## stops  hard braking on the keyboard (KBVirtualAnalog's brake skill): S +
##        Space held to a standstill while leaned or steering, every tier and
##        both modes, by lean at the brake; straight-line stopping distances
##        (S + Space, S, Space, S with the weight forward, and an unfiltered
##        pad for comparison); the keys lane follower cut short by S + Space in
##        the middle of a lane change. STOPS_MORE=1: the wider lane-change
##        sweep. STOPS_TUNE='{"skill_enabled":false}' (any KBVirtualAnalog
##        tuning as JSON) and STOPS_SURFACE=<ebike::Surface> print the tables
##        for that setup without asserting; STOPS_HOW=coast rides the leaned
##        table's steering with no brakes at all (what the keys alone do).
##
## Exit code 0 = pass, 1 = fail. Prints "RIDER MOVES: PASS". The tables are
## the point; the checks pin what must not regress (see docs/KNOWN_ISSUES.md
## R1, R2, R5).

const BIKE_SCENE := "res://bike/player_bike.tscn"
const TICK := 1.0 / 120.0
const PRESETS: Array[int] = [EBikeBody3D.PRESET_DIY_HUB_1000W, EBikeBody3D.PRESET_LIGHT_EMOTO_6KW,
		EBikeBody3D.PRESET_EMOTO_20KW, EBikeBody3D.PRESET_APEX_60KW]
const MODE_NAMES: PackedStringArray = ["Realistic", "Arcade"]
## Wheel clearance (m) a well-timed pad hop must reach, per tier: [Realistic lo, hi, Arcade lo, hi].
const HOP_BANDS: Array = [[0.28, 0.60, 0.42, 0.90], [0.13, 0.38, 0.28, 0.65], [0.06, 0.22, 0.16, 0.45], [0.03, 0.14, 0.11, 0.36]]

var _bike: EBikeBody3D
var _ctl: GrindController
var _kb := KBVirtualAnalog.new()
var _failures: PackedStringArray = []
var _trace := false
var _only := ""
var _rails: Array[Node] = []
var _locks := 0
var _lock_state := {}
var _tier := -1
var _mode := -1


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a == "--trace":
			_trace = true
		elif a.begins_with("--only="):
			_only = a.trim_prefix("--only=")
	var ground := StaticBody3D.new()
	ground.name = "Ground"
	ground.collision_layer = 1
	# (the bike's ground query caches a collider's surface: it has to be set before the first ray)
	ground.set_meta(&"surface", int(OS.get_environment("STOPS_SURFACE")) if OS.has_environment("STOPS_SURFACE") else 0)
	var box := BoxShape3D.new()
	box.size = Vector3(8000.0, 2.0, 8000.0)
	var cs := CollisionShape3D.new()
	cs.shape = box
	cs.position = Vector3(0.0, -1.0, 0.0)
	ground.add_child(cs)
	add_child(ground)
	_bike = (load(BIKE_SCENE) as PackedScene).instantiate() as EBikeBody3D
	_bike.name = "Bike"
	add_child(_bike)
	_ctl = GrindController.new()
	_ctl.name = "GrindController"
	_bike.add_child(_ctl)
	_ctl.grind_started.connect(func(st: Dictionary) -> void:
		_locks += 1
		_lock_state = st.duplicate())
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)
		print("  FAIL: ", what)


func _ticks(n: int) -> void:
	for i in n:
		await get_tree().physics_frame


func _setup(tier: int, mode: int) -> void:
	if tier != _tier:
		_bike.preset = PRESETS[tier]
		_tier = tier
		_mode = -1
	if mode != _mode:
		HandlingMode.apply_to_bike(_bike, mode)
		_mode = mode
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_ctl.mode_override = mode


## Puts the bike on the ground at `pos` (ground point under the CoM), nose
## along `dir`, already rolling at `speed`.
func _place(pos: Vector3, dir: Vector3, speed: float) -> void:
	var fwd := Vector3(dir.x, 0.0, dir.z).normalized()
	var basis := Basis(fwd.cross(Vector3.UP), Vector3.UP, -fwd)
	var com: float = _bike.get_spec().geo.com_height
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_bike.reset_bike(Transform3D(basis, pos + Vector3.UP * (com + 0.01)))
	await _ticks(2)
	_bike.linear_velocity = fwd * speed
	_bike.angular_velocity = Vector3.ZERO


func _cruise(speed: float, target: float) -> float:
	return clampf(0.5 * (target - speed) + 0.08, 0.0, 1.0)


func _wheel_bottom(t: Dictionary, rest: float) -> float:
	return minf((t.front_center as Vector3).y, (t.rear_center as Vector3).y) - rest


# ---------------------------------------------------------------------- hop ---

## One hop: returns { clear, air, pitch_lo, pitch_hi, crashed }.
func _hop(tier: int, mode: int, kmh: float, hold: float, keyboard: bool) -> Dictionary:
	_setup(tier, mode)
	var v := kmh / 3.6
	await _place(Vector3.ZERO, Vector3.FORWARD, v)
	var t: Dictionary = _bike.get_telemetry()
	for i in 180:
		t = _bike.get_telemetry()
		_bike.set_input(0.0, _cruise(t.forward_speed, v), 0.0, 0.0, 0.0, 0.0, 0.0)
		await get_tree().physics_frame
	t = _bike.get_telemetry()
	var rest := minf((t.front_center as Vector3).y, (t.rear_center as Vector3).y)
	var r := {"clear": 0.0, "air": 0.0, "pitch_lo": 0.0, "pitch_hi": 0.0, "crashed": false}
	_kb.reset()
	for i in 360:
		t = _bike.get_telemetry()
		var held := i * TICK < hold
		var crouch := 1.0 if held else 0.0
		if keyboard:
			crouch = _kb.step(TICK, {"crouch": held}, t.forward_speed, mode).crouch
		_bike.set_input(0.0, _cruise(t.forward_speed, v), 0.0, 0.0, 0.0, 0.0, crouch)
		await get_tree().physics_frame
		t = _bike.get_telemetry()
		r.clear = maxf(r.clear, _wheel_bottom(t, rest))
		if t.airborne:
			r.air = maxf(r.air, t.air_time)
		r.pitch_lo = minf(r.pitch_lo, rad_to_deg(t.pitch_angle))
		r.pitch_hi = maxf(r.pitch_hi, rad_to_deg(t.pitch_angle))
		r.crashed = r.crashed or t.crashed
	return r


func _case_hop() -> void:
	print("bunny hop off the flat at 25 km/h: wheel clearance / air time (crouch held 0.40 s on the pad, 0.60 s on the keyboard)")
	for tier in 4:
		var line := "  tier %d " % (tier + 1)
		for mode in 2:
			var pad: Dictionary = await _hop(tier, mode, 25.0, 0.40, false)
			var key: Dictionary = await _hop(tier, mode, 25.0, 0.60, true)
			line += "  %s: pad %.2f m / %.2f s, keyboard %.2f m / %.2f s (pitch %+.0f..%+.0f deg)" % [MODE_NAMES[mode], pad.clear, pad.air,
					key.clear, key.air, minf(pad.pitch_lo, key.pitch_lo), maxf(pad.pitch_hi, key.pitch_hi)]
			var lo: float = HOP_BANDS[tier][mode * 2]
			var hi: float = HOP_BANDS[tier][mode * 2 + 1]
			_check(pad.clear > lo and pad.clear < hi, "tier %d %s pad hop %.2f m, want %.2f..%.2f" % [tier + 1, MODE_NAMES[mode], pad.clear, lo, hi])
			_check(key.clear > 0.6 * lo, "tier %d %s keyboard hop %.2f m, want more than %.2f" % [tier + 1, MODE_NAMES[mode], key.clear, 0.6 * lo])
			_check(not pad.crashed and not key.crashed, "tier %d %s: a hop off the flat crashed" % [tier + 1, MODE_NAMES[mode]])
			_check(minf(pad.pitch_lo, key.pitch_lo) > -18.0 and maxf(pad.pitch_hi, key.pitch_hi) < 25.0,
					"tier %d %s: hop pitch %+.0f..%+.0f deg" % [tier + 1, MODE_NAMES[mode], minf(pad.pitch_lo, key.pitch_lo), maxf(pad.pitch_hi, key.pitch_hi)])
		print(line)
	# standing still and fast
	for kmh: float in [0.0, 50.0]:
		var h: Dictionary = await _hop(0, 0, kmh, 0.40, false)
		print("  tier 1 Realistic at %.0f km/h: %.2f m / %.2f s%s" % [kmh, h.clear, h.air, " CRASHED" if h.crashed else ""])
		_check(not h.crashed and h.clear > 0.25, "tier 1 hop at %.0f km/h: %.2f m%s" % [kmh, h.clear, ", crashed" if h.crashed else ""])


# --------------------------------------------------------------------- rail ---

func _clear_rails() -> void:
	for r in _rails:
		r.free()
	_rails.clear()


## One ridden approach. The rail runs along -Z from z = -40; the bike's path
## crosses it (or, at 0 deg, runs `beside` m next to it) 2.5 m after its start,
## and the rider lets go of the crouch `lead` s before that point.
## Returns { locked, time, distance }.
func _approach(tier: int, mode: int, kmh: float, angle_deg: float, height: float, lead: float, beside: float, keyboard: bool) -> Dictionary:
	_setup(tier, mode)
	_clear_rails()
	var rail := GrindRail3D.from_points(PackedVector3Array([Vector3(0, height, -40), Vector3(0, height, -52)]), &"stainless", &"flat", 1, &"r")
	add_child(rail)
	_rails.append(rail)
	GrindRailIndex.sync_group(get_tree())
	var v := kmh / 3.6
	var a := deg_to_rad(angle_deg)
	var dir := Vector3(-sin(a), 0.0, -cos(a))                  # crossing from +X
	var cross := Vector3(beside if angle_deg < 1.0 else 0.0, 0.0, -42.5)
	var hold := 0.60 if keyboard else 0.40
	var run_time := 1.5 + hold + lead
	_ctl.enabled = false
	await _place(cross - dir * (v * run_time), dir, v)
	_ctl.enabled = true
	_ctl._cooldown_until = 0.0
	_ctl._last_rail = null
	_locks = 0
	_kb.reset()
	var t_release := run_time - lead
	var result := {"locked": false, "time": 0.0, "distance": 0.0}
	for i in int((run_time + 2.0) / TICK):
		var time := i * TICK
		var t: Dictionary = _bike.get_telemetry()
		var held := time >= t_release - hold and time < t_release
		var crouch := 1.0 if held else 0.0
		if keyboard:
			crouch = _kb.step(TICK, {"crouch": held}, t.forward_speed, mode).crouch
		# hold the line: a little steering on the heading error while the wheels are down
		var fwd := -_bike.global_transform.basis.z
		var err := Vector2(fwd.x, fwd.z).angle_to(Vector2(dir.x, dir.z))
		var steer := clampf(-err * 2.0, -0.3, 0.3) if not _ctl.is_grinding() else 0.0
		_bike.set_input(steer, _cruise(t.forward_speed, v), 0.0, 0.0, 0.0, 0.0, crouch)
		await get_tree().physics_frame
		if _locks > 0 and not result.locked:
			result.locked = true
		if _ctl.is_grinding():
			var st := _ctl.get_grind_state()
			result.time = float(st.time)
			result.distance = float(st.distance_m)
		elif result.locked:
			break
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	return result


func _case_rail() -> void:
	var speeds: Array[float] = [15.0, 22.0, 30.0]
	var angles: Array[float] = [0.0, 10.0, 20.0, 30.0, 40.0]
	var heights: Array[float] = [0.30, 0.45, 0.60]
	var leads: Array[float] = [0.15, 0.30, 0.45]
	print("rail lock-on, ridden approach with a bunny hop, tier 1, pad: locks out of %d (release 0.15 / 0.30 / 0.45 s before the rail; at 0 deg the bike runs 0.20 m beside it)" % leads.size())
	var total := [0, 0]
	var count := 0
	var good := [0, 0]            # the "competent approach": 15..30 km/h, up to 20 deg, rails up to 0.45 m
	var good_n := 0
	for height in heights:
		print("  rail %.2f m          %s" % [height, "   ".join(angles.map(func(x: float) -> String: return "%2.0f deg R/A" % x))])
		for kmh in speeds:
			var line := "    %2.0f km/h        " % kmh
			for angle in angles:
				var n := [0, 0]
				for mode in 2:
					for lead in leads:
						var r: Dictionary = await _approach(0, mode, kmh, angle, height, lead, 0.20, false)
						if r.locked:
							n[mode] += 1
							total[mode] += 1
							if angle <= 20.0 and height <= 0.45:
								good[mode] += 1
				count += leads.size()
				if angle <= 20.0 and height <= 0.45:
					good_n += leads.size()
				line += "   %d / %d    " % [n[0], n[1]]
			print(line)
	print("  all approaches: Realistic %d / %d (%.0f %%), Arcade %d / %d (%.0f %%)" % [total[0], count, 100.0 * total[0] / count,
			total[1], count, 100.0 * total[1] / count])
	print("  competent approaches (up to 20 deg, rails up to 0.45 m): Realistic %d / %d (%.0f %%), Arcade %d / %d (%.0f %%)" % [
			good[0], good_n, 100.0 * good[0] / good_n, good[1], good_n, 100.0 * good[1] / good_n])
	_check(good[0] >= int(0.6 * good_n), "Realistic: a competent approach should usually lock on (%d / %d)" % [good[0], good_n])
	_check(good[1] >= good[0], "Arcade should lock on at least as often as Realistic (%d vs %d)" % [good[1], good[0]])
	_check(total[1] > total[0], "Arcade should be the easier mode over the whole table (%d vs %d)" % [total[1], total[0]])
	# keyboard, and the other bikes, on the street rail of the report (0.45 m, 22 km/h, 10 deg)
	var line := "  0.45 m rail, 22 km/h, 10 deg, locks out of 3:"
	var kb := [0, 0]
	for mode in 2:
		for lead in leads:
			if (await _approach(0, mode, 22.0, 10.0, 0.45, lead, 0.20, true)).locked:
				kb[mode] += 1
	line += "  tier 1 keyboard R %d A %d;" % kb
	_check(kb[0] >= 2, "Realistic, keyboard: the street rail should lock on (%d / 3)" % kb[0])
	for tier in [1, 2, 3]:
		var n := [0, 0]
		for mode in 2:
			for lead in leads:
				if (await _approach(tier, mode, 22.0, 10.0, 0.45, lead, 0.20, false)).locked:
					n[mode] += 1
		line += "  tier %d pad R %d A %d;" % [tier + 1, n[0], n[1]]
	print(line)
	# no hop, no grind in Realistic
	var none: Dictionary = await _approach(0, 0, 22.0, 10.0, 0.45, -10.0, 0.20, false)
	_check(not none.locked, "Realistic: locked on without a hop")
	_clear_rails()


# --------------------------------------------------------------------- keys ---

## Lane following on the keyboard. Returns { falls, max_lean, max_off, taps }.
func _keys_ride(tier: int, mode: int, kmh: float, seconds: float, look: float) -> Dictionary:
	_setup(tier, mode)
	_bike.power_map = EBikeBody3D.POWER_MAP_STREET if tier > 0 else EBikeBody3D.POWER_MAP_FULL
	var v := kmh / 3.6
	await _place(Vector3.ZERO, Vector3.FORWARD, minf(v, 3.0))
	_kb.reset()
	var r := {"falls": 0, "max_lean": 0.0, "max_off": 0.0, "taps": 0}
	var seen: Array[Vector3] = []          # (lateral offset, heading error, lean) as the player sees it, 0.12 s late
	var key := 0                            # -1 A, +1 D, 0 none
	var key_t := 0.0
	var lane := 0.0
	var time := 0.0
	var was_crashed := false
	var hist: Array[String] = []
	while time < seconds:
		var t: Dictionary = _bike.get_telemetry()
		var xf := _bike.global_transform
		if t.crashed:
			if not was_crashed:
				r.falls += 1
				if _trace:
					print("      fall at %.1f s (reason %d):" % [time, int(t.crash_reason)])
					for h: String in hist:
						print("        ", h)
			was_crashed = true
			# get back on where the bike lies, like the reset key
			if absf(float(t.speed)) < 0.5:
				await _place(Vector3(lane, 0.0, xf.origin.z), Vector3.FORWARD, 3.0)
				_kb.reset()
				seen.clear()
				was_crashed = false
			else:
				_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
				await get_tree().physics_frame
			time += TICK
			continue
		lane = 3.0 if fmod(time, 16.0) > 8.0 else 0.0          # a lane change every 8 s
		var fwd := -xf.basis.z
		seen.append(Vector3(xf.origin.x - lane, atan2(fwd.x, -fwd.z), t.lean_angle))
		if seen.size() > 15:
			seen.pop_front()
		var s: Vector3 = seen[0]
		# where the player wants the nose: back to the lane over about 12 m, never more than 12 deg off
		var want_heading := clampf(-s.x / 12.0, -0.21, 0.21)
		# ... judged by where the nose will be in LOOK s at the rate it is turning
		var rate := (seen[1].y - s.y) / TICK if seen.size() > 1 else 0.0
		var e := want_heading - (s.y + rate * look)         # + = steer right
		var want := 0
		if absf(e) > 0.035:
			want = 1 if e > 0.0 else -1
		key_t += TICK
		if want != key and key_t >= 0.07:
			key = want
			key_t = 0.0
			if key != 0:
				r.taps += 1
		var raw := {"steer_left": key < 0, "steer_right": key > 0, "throttle": float(t.forward_speed) < v}
		var o := _kb.step(TICK, raw, t.forward_speed, mode, t)
		_bike.set_input(o.steer, o.throttle, o.front_brake, o.rear_brake, o.body_x, o.body_y, o.crouch)
		if _trace and Engine.get_physics_frames() % 12 == 0:
			hist.append("t %.1f key %+d steer %+.2f thr %.2f lean %+.0f v %.1f grip F %.2f R %.2f F%d R%d" % [time, key, o.steer, o.throttle,
					rad_to_deg(t.lean_angle), float(t.forward_speed) * 3.6, t.front_grip_usage, t.rear_grip_usage, int(t.front_grounded), int(t.rear_grounded)])
			if hist.size() > 30:
				hist.pop_front()
		await get_tree().physics_frame
		time += TICK
		if time > 3.0:
			r.max_lean = maxf(r.max_lean, absf(rad_to_deg(t.lean_angle)))
			if fmod(time, 8.0) > 5.0:
				r.max_off = maxf(r.max_off, absf(xf.origin.x - lane))
	# ... and to a stop on S + Space, from whatever the bike was doing
	for i in 300:
		var t: Dictionary = _bike.get_telemetry()
		var o := _kb.step(TICK, {"front_brake": true, "rear_brake": true}, t.forward_speed, mode, t)
		_bike.set_input(o.steer, o.throttle, o.front_brake, o.rear_brake, o.body_x, o.body_y, o.crouch)
		await get_tree().physics_frame
		if _bike.get_telemetry().crashed and not was_crashed:
			was_crashed = true
			_stop_falls += 1
			r["stop_fall"] = "fell braking to a stop: reason %d at %.0f km/h, lean %.0f deg" % [int(_bike.get_telemetry().crash_reason),
					float(t.forward_speed) * 3.6, rad_to_deg(t.lean_angle)]
			if _trace or OS.has_environment("KEYS_MORE"):
				print("      tier %d %s %.0f km/h: %s" % [tier + 1, MODE_NAMES[mode], kmh, r.stop_fall])
	_stop_rides += 1
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	return r


# S + Space held to a standstill at the end of a keys ride (and, in the stops
# case, in the middle of a lane change): how many of those put the bike down.
var _stop_falls := 0
var _stop_rides := 0


func _case_keys() -> void:
	print("keyboard, plain lane following for 40 s (a 3 m lane change every 8 s; the player sees the bike 0.12 s late, a key changes at most every 0.07 s)")
	# Two players: one who holds a key until the nose points where it should
	# in 0.4 s (long presses, big leans), one who looks 0.8 s ahead (taps).
	for look: float in [0.4, 0.8]:
		print("  player looking %.1f s ahead:" % look)
		for tier: int in [0, 1, 3]:
			for kmh: float in ([8.0, 12.0, 15.0, 20.0, 25.0, 45.0] if OS.has_environment("KEYS_MORE") else [15.0, 25.0, 45.0]):
				if _trace and (tier != 0 or kmh > 30.0 or look > 0.6):
					continue
				var line := "    tier %d at %2.0f km/h:" % [tier + 1, kmh]
				for mode in 2:
					var r: Dictionary = await _keys_ride(tier, mode, kmh, float(OS.get_environment("KEYS_S")) if OS.has_environment("KEYS_S") else 40.0, look)
					line += "  %s %d falls, lean up to %.0f deg, %.1f m off the lane 5 s after a change, %d key presses;" % [MODE_NAMES[mode], r.falls,
							r.max_lean, r.max_off, r.taps]
					_check(r.falls == 0, "tier %d %s at %.0f km/h on the keyboard (look %.1f s): %d falls in 40 s of lane following" % [tier + 1,
							MODE_NAMES[mode], kmh, look, r.falls])
					_check(r.max_lean < 58.0, "tier %d %s at %.0f km/h on the keyboard: lean %.0f deg" % [tier + 1, MODE_NAMES[mode], kmh, r.max_lean])
					if look > 0.6:
						_check(r.max_off < 8.0, "tier %d %s at %.0f km/h: the lane was not held (%.1f m off)" % [tier + 1, MODE_NAMES[mode], kmh, r.max_off])
				print(line)
	print("  S + Space held to a stop at the end of each ride: %d falls in %d stops" % [_stop_falls, _stop_rides])
	_check(_stop_falls * 36 <= _stop_rides, "S + Space at the end of a keyboard ride put the bike down %d times in %d stops (at most 1 in 36)" % [_stop_falls, _stop_rides])


# -------------------------------------------------------------------- stops ---

## One hard stop. The bike rolls at `kmh`, the rider holds D for `hold` s
## (leaning it in), then the brakes go on and stay on to a standstill.
## `how`: "keys" S + Space, "front" S, "rear" Space, "stoppie" S with the
## weight forward (all through KBVirtualAnalog); "pad" both levers stepped to
## 100 %, bars centred, no filter.
## `pattern` (keyboard): 0 = the steering key is let go at the brake, 1 = still
## held, 2 = the other key (the way back out of a lane change).
## Returns { fell, reason, lean0 (deg at the first brake tick), dist (m, brake
## on to standstill), time, rear_lock / front_lock (s locked), rear_air (s the
## rear wheel was off the ground with the front on it) }.
func _hard_stop(tier: int, mode: int, kmh: float, hold: float, pattern: int, how := "keys") -> Dictionary:
	_setup(tier, mode)
	_bike.power_map = EBikeBody3D.POWER_MAP_STREET if tier > 0 else EBikeBody3D.POWER_MAP_FULL
	var v := kmh / 3.6
	await _place(Vector3.ZERO, Vector3.FORWARD, v)
	_kb.reset()
	var t: Dictionary = _bike.get_telemetry()
	for i in int((1.5 + hold) / TICK):
		t = _bike.get_telemetry()
		var raw := {"steer_right": i * TICK >= 1.5, "throttle": float(t.forward_speed) < v, "lean_fwd": how == "stoppie" and i * TICK >= 1.0}
		var o := _kb.step(TICK, raw, t.forward_speed, mode, t)
		_bike.set_input(o.steer, o.throttle, o.front_brake, o.rear_brake, o.body_x, o.body_y, o.crouch)
		await get_tree().physics_frame
	t = _bike.get_telemetry()
	var r := {"fell": false, "reason": 0, "lean0": rad_to_deg(t.lean_angle), "dist": 0.0, "time": 0.0, "rear_lock": 0.0, "front_lock": 0.0,
			"rear_air": 0.0}
	var start := _bike.global_position
	var stopped := 0
	var hist: Array[String] = []
	for i in 960:
		t = _bike.get_telemetry()
		if how == "pad":
			_bike.set_input(0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0)
		else:
			var raw := {"front_brake": how != "rear" and how != "coast", "rear_brake": how == "keys" or how == "rear", "lean_fwd": how == "stoppie",
					"steer_right": pattern == 1, "steer_left": pattern == 2}
			var o := _kb.step(TICK, raw, t.forward_speed, mode, t)
			_bike.set_input(o.steer, o.throttle, o.front_brake, o.rear_brake, o.body_x, o.body_y, o.crouch)
			if _trace and i % 6 == 0:
				hist.append("t %.2f steer %+.2f F %.2f R %.2f lean %+.0f pitch %+.0f v %.1f grip F %.2f R %.2f load F %.0f R %.0f lock F%d R%d" % [
						i * TICK, o.steer, o.front_brake, o.rear_brake, rad_to_deg(t.lean_angle), rad_to_deg(t.pitch_angle),
						float(t.forward_speed) * 3.6, t.front_grip_usage, t.rear_grip_usage, t.front_load, t.rear_load,
						int(t.front_locked), int(t.rear_locked)])
		await get_tree().physics_frame
		t = _bike.get_telemetry()
		if t.rear_locked:
			r.rear_lock += TICK
		if t.front_locked:
			r.front_lock += TICK
		if t.front_grounded and not t.rear_grounded:
			r.rear_air += TICK
		if t.crashed:
			r.fell = true
			r.reason = int(t.crash_reason)
			break
		if absf(float(t.speed)) < 0.3:
			if stopped == 0:
				r.dist = Vector2(_bike.global_position.x - start.x, _bike.global_position.z - start.z).length()
				r.time = (i + 1) * TICK
			stopped += 1
			if stopped > 90:          # the feet-down moment after the stop counts too
				break
	if _trace and r.fell:
		print("      tier %d %s %.0f km/h, D held %.2f s, pattern %d, %s: fell (reason %d), lean at the brake %+.0f deg" % [tier + 1,
				MODE_NAMES[mode], kmh, hold, pattern, how, r.reason, r.lean0])
		for h: String in hist:
			print("        ", h)
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	return r


func _dist(r: Dictionary) -> String:
	return ("FELL (%d)" % r.reason) if r.fell else "%.2f m" % r.dist


## Longest S + Space stop from 40 km/h on the keyboard (m), per tier: 10 % over
## what the plain key ramps needed before the brake skill (13.24 m, 8.67 m);
## tiers 2 and 4 went over the bars then, their limit is 10 % over today's.
const STOP_40_MAX: Array[float] = [14.6, 9.75, 9.55, 9.95]


func _case_stops() -> void:
	var more := OS.has_environment("STOPS_MORE")
	if OS.has_environment("STOPS_TUNE"):
		var parsed: Variant = JSON.parse_string(OS.get_environment("STOPS_TUNE"))
		for k: String in parsed:
			_kb.tuning[k] = parsed[k]
	var asserted := not OS.has_environment("STOPS_TUNE") and not OS.has_environment("STOPS_SURFACE") and not OS.has_environment("STOPS_HOW")
	var tiers: Array[int] = [0, 1, 2, 3]
	var bins: Array[float] = [10.0, 20.0, 30.0, 999.0]
	print("panic stops on the keyboard (S + Space held to a standstill): falls / stops by lean at the moment the brakes go on (0-10 / 10-20 / 20-30 / 30+ deg)")
	print("  D held 0.2 .. 1.2 s first; at the brake the steering key is let go, kept, or swapped for A")
	var total := [0, 0]
	var total_n := [0, 0]
	var reasons := [0, 0, 0, 0, 0, 0, 0, 0]
	for tier in tiers:
		for mode in 2:
			var line := "    tier %d %-9s" % [tier + 1, MODE_NAMES[mode]]
			for kmh: float in [15.0, 25.0, 40.0, 60.0]:
				var falls := [0, 0, 0, 0]
				var n := [0, 0, 0, 0]
				for hold: float in [0.2, 0.35, 0.5, 0.8, 1.2]:
					for pattern in 3:
						var r: Dictionary = await _hard_stop(tier, mode, kmh, hold, pattern, OS.get_environment("STOPS_HOW") if OS.has_environment("STOPS_HOW") else "keys")
						var b := 0
						while absf(r.lean0) >= bins[b]:
							b += 1
						n[b] += 1
						total_n[mode] += 1
						if r.fell:
							falls[b] += 1
							total[mode] += 1
							reasons[clampi(r.reason, 0, 7)] += 1
				line += "  %2.0f km/h:" % kmh
				for b in 4:
					line += " %d/%d" % [falls[b], n[b]]
			print(line)
	print("  all: Realistic %d / %d, Arcade %d / %d (low side %d, high side %d, over the bars %d, other %d)" % [total[0], total_n[0], total[1], total_n[1],
			reasons[1], reasons[2], reasons[4], reasons[0] + reasons[3] + reasons[5] + reasons[6] + reasons[7]])
	if asserted:
		for mode in 2:
			_check(total[mode] * 36 <= total_n[mode], "%s: S + Space while leaned put the bike down %d times in %d stops (at most 1 in 36)" % [
					MODE_NAMES[mode], total[mode], total_n[mode]])

	print("straight-line stops (m; R / F = s with that wheel locked, up = s with the rear wheel in the air):")
	for kmh: float in [25.0, 40.0]:
		for tier in tiers:
			for mode in 2:
				var k: Dictionary = await _hard_stop(tier, mode, kmh, 0.0, 0)
				var f: Dictionary = await _hard_stop(tier, mode, kmh, 0.0, 0, "front")
				var sp: Dictionary = await _hard_stop(tier, mode, kmh, 0.0, 0, "rear")
				var st: Dictionary = await _hard_stop(tier, mode, kmh, 0.0, 0, "stoppie")
				var p: Dictionary = await _hard_stop(tier, mode, kmh, 0.0, 0, "pad")
				print("    %2.0f km/h tier %d %-9s  S + Space %s (R %.2f F %.2f up %.2f)   S %s   Space %s (R %.2f)   S + weight forward %s (up %.2f)   pad, both levers 100 %%: %s (R %.2f F %.2f up %.2f)" % [
						kmh, tier + 1, MODE_NAMES[mode], _dist(k), k.rear_lock, k.front_lock, k.rear_air, _dist(f), _dist(sp), sp.rear_lock,
						_dist(st), st.rear_air, _dist(p), p.rear_lock, p.front_lock, p.rear_air])
				if not asserted:
					continue
				var who := "tier %d %s from %.0f km/h" % [tier + 1, MODE_NAMES[mode], kmh]
				_check(not k.fell and not f.fell and not sp.fell, "%s: a straight stop on the keyboard fell (S + Space %s, S %s, Space %s)" % [who, _dist(k), _dist(f), _dist(sp)])
				if kmh > 30.0:
					_check(not k.fell and k.dist < STOP_40_MAX[tier], "%s: S + Space took %s, want less than %.2f m" % [who, _dist(k), STOP_40_MAX[tier]])
				_check(k.fell or f.fell or k.dist < f.dist, "%s: the rear brake did not shorten the stop (%s vs %s)" % [who, _dist(k), _dist(f)])
				# what must stay the rider's to do on purpose
				# (tier 1's rear brake is too weak to lock a loaded wheel, and its front to lift the rear)
				if tier > 0:
					_check(sp.rear_lock > 0.5, "%s: Space alone no longer locks the rear wheel (%.2f s)" % [who, sp.rear_lock])
					_check(st.rear_air > 0.3, "%s: S with the weight forward no longer lifts the rear wheel (%.2f s)" % [who, st.rear_air])
				if mode == 0:
					# the pad is not filtered: at the limit it is what it was (11.87 m with the rear locked on tier 1, the rear in the air on the others)
					if tier == 0:
						_check(not p.fell and p.rear_lock > 0.5 * p.time and (kmh < 30.0 or absf(p.dist - 11.87) < 0.25),
								"%s: pad stop %s with the rear locked for %.2f s" % [who, _dist(p), p.rear_lock])
					else:
						_check(p.fell or p.rear_air > 0.3, "%s: full pad levers no longer lift the rear wheel" % who)

	print("lane follower (the keys case) cut short by S + Space in the middle of a lane change: falls / stops")
	var all_falls := 0
	var all_n := 0
	for tier: int in (tiers if more else [0, 1, 3] as Array[int]):
		for mode in 2:
			var line := "    tier %d %-9s" % [tier + 1, MODE_NAMES[mode]]
			for kmh: float in ([15.0, 20.0, 25.0, 45.0] if more else [20.0, 25.0, 45.0]):
				var before := _stop_falls
				var n := 0
				for look: float in [0.4, 0.8]:
					for secs: float in ([8.4, 8.8, 9.2, 9.6, 10.0, 10.5, 11.0, 12.0] if more else [8.8, 9.6, 10.5]):
						await _keys_ride(tier, mode, kmh, secs, look)
						n += 1
				line += "  %2.0f km/h: %d/%d" % [kmh, _stop_falls - before, n]
				all_falls += _stop_falls - before
				all_n += n
			print(line)
	print("  all: %d / %d" % [all_falls, all_n])
	if asserted:
		_check(all_falls * 36 <= all_n, "S + Space in the middle of a lane change put the bike down %d times in %d stops (at most 1 in 36)" % [all_falls, all_n])


func _run() -> void:
	await _ticks(10)
	for c: String in ["hop", "rail", "keys", "stops"]:
		if _only == "" or _only == c:
			await call("_case_" + c)
	print("RIDER MOVES: %s%s" % ["PASS" if _failures.is_empty() else "FAIL", "" if _failures.is_empty() else " (%d)" % _failures.size()])
	get_tree().quit(0 if _failures.is_empty() else 1)

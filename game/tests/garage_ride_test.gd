extends Node
## Real-physics check of the garage data: rides the real testbed bike with
## garage-built specs and measures what the upgrades do.
##
##   godot --headless --path game --fixed-fps 120 res://tests/garage_ride_test.tscn
##   (add `-- --trace` for a 2 Hz state line per run)
##
## 1. Every roster bike, stock, Full power map, 10 s on flat asphalt without
##    crashing (stability of the spec overrides), twice:
##      held  - full throttle, rolled off only while the front wheel is
##              coming up (what any rider does). Must pass for EVERY bike.
##      pinned - throttle welded open, no wheelie control. Must pass for
##              tiers 1-3. The tier-4 apex is reported only (Full and Street
##              maps): the unmodified native Apex60kW preset out-torques its
##              wheelie limit and loops out by design; the roster adds no
##              overrides to it.
## 2. One tier-1 and one tier-3 bike: 0-40 km/h and top speed, stock vs. a
##    battery + controller upgrade - the upgrade must be measurably faster.
## 3. Gearing: shorter final drive = quicker launch + lower top speed, taller
##    = the opposite.
## 4. Only with `-- --sweep` (about a minute): every part that fits, alone on
##    every bike, plus the most expensive build per bike, 5 s each - no build
##    the shop can sell may crash on the flat.
## Exit code 0 = pass, 1 = fail. Uses a scratch save file.

const SAVE_PATH := "user://test_garage_ride.json"
const SETTLE := 0.75                    # s hands-off after each teleport
const RUNWAY_X := -20.0                 # the wheelie strip: plain flat asphalt
const RUNWAY_START_Z := 285.0
const RUNWAY_END_Z := -285.0
const STABILITY_SECONDS := 10.0
const SWEEP_SECONDS := 5.0
const WHEELIE_LOOKAHEAD := 0.12         # s
const WHEELIE_START_DEG := 4.0
const WHEELIE_SHUT_DEG := 12.0

enum Phase { TELEPORT, SETTLE, RIDE, DONE }

var _testbed: Testbed
var _bike: EBikeBody3D
var _garage: Garage
var _save: Node
var _wallet: Node
var _failures: PackedStringArray = []
var _trace := false

var _runs: Array[Dictionary] = []
var _run_index := -1
var _run: Dictionary = {}
var _phase := Phase.DONE
var _phase_time := 0.0
var _crash_count := 0
var _wall_start := 0


func _ready() -> void:
	_save = get_node(^"/root/SaveGame")
	_wallet = get_node(^"/root/Wallet")
	_save.use_path(SAVE_PATH)          # FIRST: never touch the real save
	_trace = OS.get_cmdline_user_args().has("--trace")

	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	_bike.crashed.connect(func(_reason: int) -> void: _crash_count += 1)

	Garage.default_level_gates = false   # cash / fit rules only; the level gates have their own test (progression_test.gd)
	_garage = Garage.new()
	_garage.name = "Garage"
	add_child(_garage)
	_check(_garage.catalog_errors.is_empty(), "catalog has errors")
	_wallet.deposit(10_000_000, "test")

	# 1. stability: every bike as it ships
	for id in _garage.catalog.bike_order:
		_add_run("held   " + String(id), id, [], STABILITY_SECONDS, &"stability")
	for id in _garage.catalog.bike_order:
		_add_run("pinned " + String(id), id, [], STABILITY_SECONDS, &"pinned")
	_add_run("pinned T4 Street map", &"thylacine_mx60", [], STABILITY_SECONDS, &"pinned_street")
	# 2. power upgrades
	_add_run("T1 stock", &"yakka_1000", [], 24.0, &"t1_stock")
	_add_run("T1 52 V + 45 A", &"yakka_1000", [&"ctrl_t1_45", &"batt_52v20"], 24.0, &"t1_power")
	_add_run("T3 stock", &"southerly_20", [], 19.0, &"t3_stock")
	_add_run("T3 84 V + 350 A", &"southerly_20", [&"ctrl_m_350", &"batt_84v50"], 19.0, &"t3_power")
	# 3. gearing on the tier-2 mid-drive
	_add_run("T2 stock gearing", &"quokka_lx6", [], 20.0, &"gear_stock")
	_add_run("T2 short (+5T)", &"quokka_lx6", [&"sprocket_short_2"], 20.0, &"gear_short")
	_add_run("T2 tall (-5T)", &"quokka_lx6", [&"sprocket_tall_2"], 20.0, &"gear_tall")
	if OS.get_cmdline_user_args().has("--sweep"):
		_add_sweep_runs()
	_wall_start = Time.get_ticks_msec()
	_next_run()


func _add_sweep_runs() -> void:
	var cat := _garage.catalog
	for id in cat.bike_order:
		for pid in cat.part_order:
			var part := cat.part(pid)
			if part.slot == &"wrap" or cat.static_refusal(id, pid) != "":
				continue
			if cat.loadout_problems(id, {part.slot: pid}).is_empty():
				_add_run("sweep %s + %s" % [id, pid], id, [pid], SWEEP_SECONDS, &"sweep")
		# the most expensive build: controller first (it gates the battery)
		var order: Array[StringName] = [&"controller"]
		for slot in cat.slots:
			if slot != &"controller" and slot != &"wrap":
				order.append(slot)
		var loadout := {}
		var fitted: Array = []
		for slot in order:
			var options := cat.parts_for(id, slot)
			options.reverse()
			for pid in options:
				var trial := loadout.duplicate()
				trial[slot] = pid
				if cat.static_refusal(id, pid) == "" and cat.loadout_problems(id, trial).is_empty():
					loadout = trial
					fitted.append(pid)
					break
		_add_run("sweep %s MAX BUILD" % id, id, fitted, STABILITY_SECONDS, &"sweep")


func _add_run(label: String, bike_id: StringName, parts: Array, seconds: float, key: StringName) -> void:
	_runs.append({"label": label, "bike": bike_id, "parts": parts, "seconds": seconds, "key": key})


# ------------------------------------------------------------ sequencing ----

func _next_run() -> void:
	_run_index += 1
	if _run_index >= _runs.size():
		_finish()
		return
	_run = _runs[_run_index]
	var id: StringName = _run.bike
	# Through the real shop path: buy the bike, strip it, buy + fit the parts.
	if not _garage.owns_bike(id):
		_check(_garage.buy_bike(id), "buy %s: %s" % [id, _garage.last_refusal])
	var order := _garage.catalog.slots.duplicate()
	order.reverse()
	for slot: StringName in order:
		_check(_garage.unequip_slot(id, slot), "strip %s %s: %s" % [id, slot, _garage.last_refusal])
	for pid: StringName in _run.parts:
		if not _garage.owns_part(id, pid):
			_check(_garage.buy_part(id, pid), "buy %s for %s: %s" % [pid, id, _garage.last_refusal])
		_check(_garage.equip_part(id, pid), "fit %s on %s: %s" % [pid, id, _garage.last_refusal])
	_check(_garage.set_active_bike(id), "activate %s" % id)
	_garage.apply_to_bike(_bike)
	_bike.power_map = EBikeBody3D.POWER_MAP_STREET if _run.key == &"pinned_street" else EBikeBody3D.POWER_MAP_FULL
	_bike.regen_level = 1
	var spec := _bike.get_spec()
	_run["spec_name"] = spec.name
	_run["est"] = _garage.get_stats(id)
	_run["start"] = Transform3D(Basis.IDENTITY, Vector3(RUNWAY_X, float(spec.geo.com_height) + 0.03, RUNWAY_START_Z))
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	_bike.reset_bike(_run.start)
	_run["max_speed"] = 0.0
	_run["t40"] = -1.0
	_run["t30"] = -1.0
	_run["min_up"] = 1.0
	_run["max_pitch"] = 0.0
	_run["max_lean"] = 0.0
	_run["distance"] = 0.0
	_run["crashed"] = false
	_run["crash_reason"] = 0
	_run["max_motor_temp"] = 0.0
	_run["max_power_kw"] = 0.0
	_run["speed_at_10s"] = 0.0
	_run["ride_time"] = 0.0
	_run["min_throttle"] = 1.0
	_run["last_pitch"] = 0.0
	_crash_count = 0
	_phase = Phase.TELEPORT
	_phase_time = 0.0


func _physics_process(delta: float) -> void:
	if _phase == Phase.DONE:
		return
	_phase_time += delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	match _phase:
		Phase.TELEPORT:
			# the teleport lands on the next tick; wait for it
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if _phase_time >= 0.05:
				_crash_count = 0
				_phase = Phase.SETTLE
				_phase_time = 0.0
		Phase.SETTLE:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if _phase_time >= SETTLE:
				_check(absf(xf.origin.x - RUNWAY_X) < 0.5 and absf(xf.origin.z - RUNWAY_START_Z) < 1.0,
						"%s: not on the start line after the reset (%s)" % [_run.label, xf.origin])
				_check(float(t.speed) < 0.5 and not t.crashed, "%s: not at rest after settling" % _run.label)
				_phase = Phase.RIDE
				_phase_time = 0.0
		Phase.RIDE:
			_ride(t, xf)


## Full throttle, a little steering to hold the lane, weight forward. Unless
## the run is "pinned", the throttle is rolled off while the front wheel is
## coming up (pitch + 0.12 s of pitch rate past 4 deg, shut by 12 deg).
func _ride(t: Dictionary, xf: Transform3D) -> void:
	var fwd := -xf.basis.z
	var heading_err := atan2(fwd.x, -fwd.z)
	var steer := clampf(-(xf.origin.x - RUNWAY_X) * 0.08 - heading_err * 0.9, -0.35, 0.35)
	var pitch: float = t.pitch_angle
	var pitch_rate: float = (pitch - float(_run.last_pitch)) * Engine.physics_ticks_per_second
	_run.last_pitch = pitch
	var throttle := 1.0
	if _run.key != &"pinned" and _run.key != &"pinned_street":
		var ahead := rad_to_deg(pitch + WHEELIE_LOOKAHEAD * pitch_rate)
		throttle = clampf(1.0 - (ahead - WHEELIE_START_DEG) / (WHEELIE_SHUT_DEG - WHEELIE_START_DEG), 0.0, 1.0)
	_run.min_throttle = minf(_run.min_throttle, throttle)
	_bike.set_input(steer, throttle, 0.0, 0.0, 0.0, 1.0, 0.0)

	var speed: float = t.speed
	_run.ride_time = _phase_time
	_run.max_speed = maxf(_run.max_speed, speed)
	_run.min_up = minf(_run.min_up, xf.basis.y.y)
	_run.max_pitch = maxf(_run.max_pitch, absf(float(t.pitch_angle)))
	_run.max_lean = maxf(_run.max_lean, absf(float(t.lean_angle)))
	_run.max_motor_temp = maxf(_run.max_motor_temp, float(t.motor_temp))
	_run.max_power_kw = maxf(_run.max_power_kw, float(t.power_kw))
	_run.distance = RUNWAY_START_Z - xf.origin.z
	if _run.t30 < 0.0 and speed * 3.6 >= 30.0:
		_run.t30 = _phase_time
	if _run.t40 < 0.0 and speed * 3.6 >= 40.0:
		_run.t40 = _phase_time
	if _phase_time <= 10.0:
		_run.speed_at_10s = speed
	if _trace and Engine.get_physics_frames() % 60 == 0:
		print("  [%5.2f s] %5.1f km/h  pitch %+5.1f  lean %+5.1f  x %+.2f  %.1f kW  motor %.0f C  slip %+.2f" % [
			_phase_time, speed * 3.6, rad_to_deg(t.pitch_angle), rad_to_deg(t.lean_angle), xf.origin.x - RUNWAY_X,
			t.power_kw, t.motor_temp, t.rear_slip_ratio])

	var broken := not (xf.origin.is_finite() and is_finite(speed))
	if broken:
		_fail("%s: non-finite state at %.2f s" % [_run.label, _phase_time])
	if t.crashed or _crash_count > 0:
		_run.crashed = true
		_run.crash_reason = int(t.crash_reason)
	if broken or _run.crashed or _phase_time >= float(_run.seconds) or xf.origin.z < RUNWAY_END_Z:
		_end_run()


func _end_run() -> void:
	var r := _run
	if r.key != &"sweep" or r.crashed or r.parts.size() > 1:
		print("%-22s %-16s  0-40 %5s s  top %5.1f km/h (est %5.1f)  %5.0f m in %4.1f s  pitch max %4.1f  lean max %4.1f  %5.1f kW  motor %3.0f C  thr min %.2f%s" % [
			r.label, r.spec_name, ("%.2f" % r.t40) if r.t40 >= 0.0 else "  -", r.max_speed * 3.6, r.est.top_speed_kmh,
			r.distance, r.ride_time, rad_to_deg(r.max_pitch), rad_to_deg(r.max_lean), r.max_power_kw, r.max_motor_temp, r.min_throttle,
			("  CRASHED (reason %d)" % r.crash_reason) if r.crashed else ""])
	# The apex on the Full map with a pinned throttle is allowed to loop out.
	var tier := int(_garage.catalog.bike(r.bike).tier)
	if (r.key == &"pinned" or r.key == &"pinned_street") and tier >= 4:
		r["pinned_note"] = ("loops out at %.1f s" % r.ride_time) if r.crashed else "rides it out"
		_next_run()
		return
	_check(not r.crashed, "%s crashed at %.1f s (reason %d) under full throttle on the flat" % [r.label, r.ride_time, r.crash_reason])
	_check(r.min_up > 0.7, "%s tipped over (min up.y %.2f)" % [r.label, r.min_up])
	_check(r.max_speed * 3.6 > (20.0 if r.key != &"sweep" else 8.0), "%s only reached %.1f km/h" % [r.label, r.max_speed * 3.6])
	_check(absf(_bike.global_position.x - RUNWAY_X) < 2.5, "%s wandered %.1f m off the lane" % [r.label, _bike.global_position.x - RUNWAY_X])
	if r.key == &"stability" or r.key == &"pinned" or r.key == &"pinned_street":
		_check(r.ride_time >= STABILITY_SECONDS - 0.05, "%s: stability run ended after %.1f s" % [r.label, r.ride_time])
	_next_run()


func _by_key(key: StringName) -> Dictionary:
	for r in _runs:
		if r.key == key:
			return r
	return {}


func _finish() -> void:
	_phase = Phase.DONE
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	print("")
	for r in _runs:
		if r.has("pinned_note"):
			print("%s: %s" % [r.label, r.pinned_note])
	# ---- power upgrades must be measurably faster ---------------------------
	for pair: Array in [[&"t1_stock", &"t1_power", "tier 1"], [&"t3_stock", &"t3_power", "tier 3"]]:
		var stock := _by_key(pair[0])
		var up := _by_key(pair[1])
		print("%s power upgrade: 0-40 km/h %.2f -> %.2f s, top speed %.1f -> %.1f km/h, peak %.1f -> %.1f kW" % [
			pair[2], stock.t40, up.t40, stock.max_speed * 3.6, up.max_speed * 3.6, stock.max_power_kw, up.max_power_kw])
		_check(stock.t40 > 0.0 and up.t40 > 0.0, "%s: a build never reached 40 km/h" % pair[2])
		_check(up.max_speed > stock.max_speed * 1.04, "%s: upgraded top speed %.1f is not > 4 %% over stock %.1f km/h" % [pair[2], up.max_speed * 3.6, stock.max_speed * 3.6])
		_check(up.max_power_kw > stock.max_power_kw * 1.15, "%s: upgraded build did not draw more power" % pair[2])
		_check(up.est.peak_power_kw > stock.est.peak_power_kw, "%s: stats do not show the upgrade" % pair[2])
	var t1s := _by_key(&"t1_stock")
	var t1u := _by_key(&"t1_power")
	_check(t1u.t40 < t1s.t40 * 0.9, "tier 1: upgraded 0-40 (%.2f s) is not 10 %% quicker than stock (%.2f s)" % [t1u.t40, t1s.t40])
	# Tier 3 is wheelie-limited off the line (more power cannot push harder
	# than the front wheel staying down allows), so judge it once rolling.
	var t3s := _by_key(&"t3_stock")
	var t3u := _by_key(&"t3_power")
	_check(t3u.t40 <= t3s.t40 + 0.15, "tier 3: upgraded 0-40 (%.2f s) slower than stock (%.2f s)" % [t3u.t40, t3s.t40])
	_check(t3u.speed_at_10s > t3s.speed_at_10s * 1.04, "tier 3: upgraded build not faster after 10 s (%.1f vs %.1f km/h)" % [t3u.speed_at_10s * 3.6, t3s.speed_at_10s * 3.6])

	# ---- gearing ------------------------------------------------------------
	var g0 := _by_key(&"gear_stock")
	var gs := _by_key(&"gear_short")
	var gt := _by_key(&"gear_tall")
	print("tier 2 gearing  short / stock / tall: 0-30 km/h %.2f / %.2f / %.2f s, top speed %.1f / %.1f / %.1f km/h" % [
		gs.t30, g0.t30, gt.t30, gs.max_speed * 3.6, g0.max_speed * 3.6, gt.max_speed * 3.6])
	_check(gs.max_speed < g0.max_speed * 0.97, "short gearing should lower top speed")
	_check(gt.max_speed > g0.max_speed * 1.03, "tall gearing should raise top speed")
	_check(gs.t30 < g0.t30 and g0.t30 < gt.t30, "launch should be short < stock < tall (%.2f / %.2f / %.2f s)" % [gs.t30, g0.t30, gt.t30])

	# ---- the shop's estimates should be in the same ballpark as the core ----
	for key: StringName in [&"t1_stock", &"t1_power", &"t3_stock", &"t3_power", &"gear_stock", &"gear_short", &"gear_tall"]:
		var r := _by_key(key)
		var ratio: float = r.max_speed * 3.6 / maxf(r.est.top_speed_kmh, 1.0)
		_check(ratio > 0.8 and ratio < 1.15, "%s: measured top speed %.1f vs estimated %.1f km/h" % [r.label, r.max_speed * 3.6, r.est.top_speed_kmh])

	print("%d runs, %.1f s wall" % [_runs.size(), (Time.get_ticks_msec() - _wall_start) / 1000.0])
	_garage.queue_free()
	_save.save_file()
	for path: String in [SAVE_PATH, SAVE_PATH + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	if _failures.is_empty():
		print("garage_ride_test: PASS")
		get_tree().quit(0)
	else:
		print("garage_ride_test: FAIL")
		for line in _failures:
			print("  - " + line)
		get_tree().quit(1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_fail(what)


func _fail(what: String) -> void:
	if not _failures.has(what):
		_failures.append(what)

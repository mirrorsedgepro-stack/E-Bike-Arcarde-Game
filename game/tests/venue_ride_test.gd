extends Node
## Real-physics venue test: a scripted rider (VenueAiRider, inputs only) laps
## every venue on the tiers it is built for, twice, and the two passes must
## give the same lap time to the microsecond.
##
##   godot --headless --path game --fixed-fps 120 res://tests/venue_ride_test.tscn
##   ... -- --only=mx_track        one venue
##   ... -- --refs                 all four tiers on every layout, no checks
##                                 (reference laps for the medal tables)
##   ... -- --once                 skip the determinism pass
##
## Exit code 0 = pass, 1 = fail. The save file is redirected to
## user://test_venues.json and removed afterwards.

const TEST_SAVE := "user://test_venues.json"
const G := 9.81

## venue, layout, tier, then expectations:
##   allowed / required  surface ids under the wheels
##   clear  feature names that must be jumped table-to-landing
##   roll   feature names that must be passed without a real flight
##   max_vert_g  limit on |d(vy)/dt| while grounded (paved only)
const CASES := [
	{"venue": &"pump_track", "layout": &"main", "tier": 1, "allowed": [3], "required": [3], "timeout": 80.0},
	{"venue": &"pump_track", "layout": &"main", "tier": 2, "allowed": [3], "required": [3], "timeout": 80.0},
	{"venue": &"pump_track", "layout": &"transfer", "tier": 2, "allowed": [3, 4], "required": [4], "timeout": 40.0},
	{"venue": &"race_circuit", "layout": &"main", "tier": 3, "allowed": [0, 2], "required": [0], "timeout": 200.0, "max_vert_g": 2.5},
	{"venue": &"race_circuit", "layout": &"main", "tier": 4, "allowed": [0, 2], "required": [0], "timeout": 200.0, "max_vert_g": 2.5},
	{"venue": &"race_circuit", "layout": &"supermoto", "tier": 3, "allowed": [0, 2, 4], "required": [0, 4], "timeout": 220.0,
			"clear": ["Supermoto tabletop"]},
	{"venue": &"mx_track", "layout": &"main", "tier": 3, "allowed": [4, 6, 7], "required": [4, 7], "timeout": 300.0,
			"clear": ["Tabletop S", "Tabletop M (scrub)"], "roll": ["Big double"]},
	{"venue": &"mx_track", "layout": &"main", "tier": 4, "allowed": [4, 6, 7], "required": [4, 7], "timeout": 300.0,
			"clear": ["Tabletop S", "Tabletop L", "Step-up"]},
]

var _args := {}
var _failures: PackedStringArray = []
var _save: Node
var _results := {}               # case key -> [pass 1 result, pass 2 result]
var _tick_ms := {}

# current run
var _scene: VenueScene
var _ai: VenueAiRider
var _case := {}
var _run := {}
var _time := 0.0
var _prev_vy := 0.0
var _mode := &"idle"             # idle, lap, pump, flat
var _done := false
var _pump := {}
var _tick_sum := 0.0
var _tick_n := 0
var _tick_prev := 0


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.trim_prefix("--").split("=")
		_args[kv[0]] = kv[1] if kv.size() > 1 else "1"
	_save = get_node(^"/root/SaveGame")
	_save.use_path(TEST_SAVE)
	_main.call_deferred()


func _main() -> void:
	var cases: Array = []
	if _args.has("refs"):
		for v: Array in [[&"pump_track", &"main"], [&"race_circuit", &"main"], [&"race_circuit", &"supermoto"], [&"mx_track", &"main"]]:
			for tier in [1, 2, 3, 4]:
				cases.append({"venue": v[0], "layout": v[1], "tier": tier, "timeout": 420.0, "ref": true})
	else:
		cases = CASES.duplicate()
	var only := StringName(_args.get("only", ""))
	var passes := 1 if _args.has("once") or _args.has("refs") else 2
	# every scene is created inside a physics tick, so each run starts in phase
	await get_tree().physics_frame
	for pass_i in passes:
		for c: Dictionary in cases:
			if only != &"" and c.venue != only:
				continue
			var r: Dictionary = await _ride(c)
			var key := "%s/%s/t%d" % [c.venue, c.layout, c.tier]
			if not _results.has(key):
				_results[key] = []
			_results[key].append(r)
			if pass_i == 0:
				_report(key, c, r)
				if not c.has("ref"):
					_check(key, c, r)
	if passes == 2:
		for key: String in _results:
			var pair: Array = _results[key]
			var a: Dictionary = pair[0]
			var b: Dictionary = pair[1]
			var same: bool = absf(float(a.lap) - float(b.lap)) < 1e-6 and absf(float(a.time) - float(b.time)) < 1e-6 and a.sectors == b.sectors
			print("determinism %-28s %s  (%.6f / %.6f)" % [key, "identical" if same else "DIFFERENT", a.lap if a.lap > 0.0 else a.time, b.lap if b.lap > 0.0 else b.time])
			if not same:
				_fail("%s: two runs differ (%.6f vs %.6f s)" % [key, a.lap, b.lap])
	if not _args.has("refs") and only == &"":
		await _persistence()
	if not _args.has("refs") and (only == &"" or only == &"pump_track"):
		await _pump_gain()
	if not _args.has("refs") and only == &"":
		await _flat_baseline()
		for key: String in _tick_ms:
			print("physics tick %-28s %.3f ms" % [key, _tick_ms[key]])
	for f: String in _failures:
		print("FAIL: " + f)
	print("VENUE RIDE: %s" % ("PASS" if _failures.is_empty() else "FAIL"))
	_save.use_path(TEST_SAVE, true)
	var abs_path := ProjectSettings.globalize_path(TEST_SAVE)
	if FileAccess.file_exists(abs_path):
		DirAccess.remove_absolute(abs_path)
	get_tree().quit(0 if _failures.is_empty() else 1)


func _fail(what: String) -> void:
	_failures.append(what)


func _make_scene(venue: StringName, layout: StringName, tier: int) -> void:
	_scene = VenueScene.new()
	_scene.venue_id = venue
	_scene.layout_id = layout
	add_child(_scene)
	_scene.rider_input.enabled = false
	_scene.bike.preset = (tier - 1) as EBikeBody3D.Preset
	_scene.bike.rebuild()
	_scene.bike.power_map = EBikeBody3D.POWER_MAP_FULL
	_scene.timer.tier_override = tier
	_scene.set_layout(layout)
	_ai = VenueAiRider.new()
	_ai.name = "Ai"
	_scene.add_child(_ai)
	_ai.setup(_scene.bike, _scene.info.layout(layout), tier)
	_ai.enabled = false


func _drop_scene() -> void:
	_mode = &"idle"
	_scene.queue_free()
	_scene = null
	_ai = null
	await get_tree().physics_frame
	await get_tree().physics_frame


func _ride(c: Dictionary) -> Dictionary:
	_case = c
	_make_scene(c.venue, c.layout, c.tier)
	var layout := _scene.info.layout(c.layout)
	_run = {"lap": 0.0, "time": 0.0, "sectors": [], "sector_order": [], "crashes": 0, "max_xt": 0.0, "min_clear": INF,
			"surfaces": {}, "max_vert": 0.0, "jumps": [], "medal": 0, "cash": 0, "trap": 0.0, "finished": false, "invalid": "",
			"length": layout.length, "max_impact": 0.0}
	_scene.bike.crashed.connect(func(reason: int) -> void:
		_run.crashes += 1
		_run["crash"] = "reason %d at s=%.1f" % [reason, _ai.s])
	_scene.timer.sector.connect(func(i: int, t: float, _d: float) -> void:
		_run.sectors.append(t)
		_run.sector_order.append(i))
	_scene.timer.lap_finished.connect(func(t: float, medal: int, cash: int) -> void:
		_run.lap = t
		_run.medal = medal
		_run.cash = cash
		_run.finished = true)
	_scene.timer.invalidated.connect(func(reason: StringName) -> void: _run.invalid = String(reason))
	_scene.timer.speed_trap.connect(func(kmh: float, _b: float) -> void: _run.trap = kmh)
	_time = 0.0
	_prev_vy = 0.0
	_tick_sum = 0.0
	_tick_n = 0
	_tick_prev = 0
	_done = false
	_mode = &"lap"
	while not _done:
		await get_tree().physics_frame
	_run.time = _time
	_run.jumps = _ai.jumps.duplicate(true)
	_run.max_xt = _ai.max_cross_track
	_run["features"] = _scene.info.features.duplicate(true)
	_run["half_width"] = Array(layout.half_width).max()
	if _tick_n > 0 and not _tick_ms.has(String(c.venue)):
		_tick_ms[String(c.venue)] = _tick_sum / _tick_n
	await _drop_scene()
	return _run


func _physics_process(delta: float) -> void:
	if _mode == &"idle" or _scene == null or _done:
		return
	_time += delta
	var bike := _scene.bike
	if _time < 0.6:
		bike.set_input(0, 0, 0, 0)
		bike.set_state_of_charge(0.9)
		return
	# headless + --fixed-fps runs one physics tick per frame flat out, so the
	# wall time between ticks is the cost of a tick (physics + scripts)
	var now := Time.get_ticks_usec()
	if _tick_prev > 0:
		_tick_sum += (now - _tick_prev) * 0.001
		_tick_n += 1
	_tick_prev = now
	var t := bike.get_telemetry()
	_ai.enabled = _run.get("crashes", 0) == 0
	if _mode == &"pump":
		_pump_tick(t)
		return
	var vy := bike.linear_velocity.y
	if not bool(t.airborne):
		if _time > 1.2:
			_run.max_vert = maxf(_run.max_vert, absf(vy - _prev_vy) / delta)
		for sf: int in [int(t.front_surface), int(t.rear_surface)]:
			if not _run.surfaces.has(sf):
				_run.surfaces[sf] = "s=%.1f xt=%+.2f" % [_ai.s, _ai.cross_track]
		if Engine.get_physics_frames() % 4 == 0:
			var from := bike.global_position
			var hit := bike.get_world_3d().direct_space_state.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + Vector3.DOWN * 4.0, 1))
			_run.min_clear = minf(_run.min_clear, from.y - float(hit.position.y) if not hit.is_empty() else -1.0)
	_prev_vy = vy
	_run.max_impact = maxf(_run.max_impact, float(t.get("landing_impact", 0.0)))
	if _args.has("trace") and Engine.get_physics_frames() % 120 == 0:
		print("  [%6.1f] s %.1f v %.1f xt %+.2f air %d" % [_time, _ai.s, float(t.forward_speed), _ai.cross_track, int(t.airborne)])
	# --fine=lo:hi  ten lines a second between two distances along the lap
	if _args.has("fine") and Engine.get_physics_frames() % 12 == 0:
		var span := String(_args.fine).split(":")
		if _ai.s >= float(span[0]) and _ai.s <= float(span[1]):
			var c: Dictionary = _ai.controls
			print("  [%7.2f] s %.1f v %.1f xt %+.2f lean %+.1f tgt %+.1f lim %.1f slip %+.1f sr %+.2f/%+.2f pitch %+.1f | steer %+.2f thr %.2f fb %.2f rb %.2f fore %+.1f air %d surf %d" % [
					_time, _ai.s, float(t.forward_speed), _ai.cross_track, rad_to_deg(float(t.lean_angle)), rad_to_deg(float(t.get("lean_target", 0.0))),
					rad_to_deg(float(t.get("lean_limit", 0.0))), rad_to_deg(float(t.get("slip_angle", 0.0))),
					float(t.get("front_slip_ratio", 0.0)), float(t.get("rear_slip_ratio", 0.0)), rad_to_deg(float(t.pitch_angle)),
					float(c.get("steer", 0.0)), float(c.get("throttle", 0.0)), float(c.get("front_brake", 0.0)), float(c.get("rear_brake", 0.0)),
					float(c.get("body_fore", 0.0)), int(t.airborne), int(t.rear_surface)])
	var open_done: bool = not _ai.layout.closed and _ai.distance >= _ai.layout.length - 12.0
	if _run.finished or open_done or _run.crashes > 0 or _time > float(_case.get("timeout", 200.0)):
		_done = true


func _report(key: String, c: Dictionary, r: Dictionary) -> void:
	var sectors := ""
	for st: float in r.sectors:
		sectors += " %.3f" % st
	print("%-28s lap %s  sectors[%s ]  trap %.1f km/h  crashes %d  max|xt| %.2f m  max vert acc %.1f m/s2  max landing impact %.1f  surfaces %s%s" % [
			key, ("%.3f" % r.lap) if r.finished else ("(open) %.1f s" % r.time), sectors, r.trap, r.crashes, r.max_xt, r.max_vert, r.max_impact,
			r.surfaces.keys(), ("  " + String(r.get("crash", ""))) if r.crashes > 0 else ""])
	if not c.has("ref") or _args.has("jumps"):
		for j: Dictionary in r.jumps:
			if float(j.air_s) >= 0.35:
				print("    flight: lip s %.1f at %.1f m/s -> %.1f m, %.2f s, impact %.1f, pitch error %+.0f deg" % [j.s0, j.v0, j.dist, j.air_s, j.impact, j.pitch_err_deg])


func _check(key: String, c: Dictionary, r: Dictionary) -> void:
	var layout_closed: bool = c.layout != &"transfer"
	if r.crashes > 0:
		_fail("%s: crashed (%s)" % [key, r.get("crash", "?")])
	if layout_closed:
		if not r.finished:
			_fail("%s: no lap within %.0f s" % [key, c.timeout])
		if not String(r.invalid).is_empty():
			_fail("%s: lap invalidated (%s)" % [key, r.invalid])
		if r.sector_order != [0, 1, 2]:
			_fail("%s: sectors out of order %s" % [key, r.sector_order])
		var sum := 0.0
		for st: float in r.sectors:
			sum += st
		if r.finished and absf(sum - float(r.lap)) > 1e-3:
			_fail("%s: sectors sum %.3f != lap %.3f" % [key, sum, r.lap])
	if r.max_xt > float(r.half_width):
		_fail("%s: left the track (|xt| %.2f > %.2f m)" % [key, r.max_xt, r.half_width])
	if r.min_clear < 0.2:
		_fail("%s: bike body only %.2f m above the ground (fell through?)" % [key, r.min_clear])
	for sf: int in r.surfaces:
		if not (sf in c.allowed):
			_fail("%s: wheels touched surface %d first at %s (allowed %s)" % [key, sf, r.surfaces[sf], c.allowed])
	for sf: int in c.required:
		if not r.surfaces.has(sf):
			_fail("%s: never rode on surface %d" % [key, sf])
	if c.has("max_vert_g") and r.max_vert > float(c.max_vert_g) * G:
		_fail("%s: vertical acceleration spike %.1f m/s2" % [key, r.max_vert])
	for fname: String in c.get("clear", []):
		var f := _feature(r, fname)
		if f.is_empty():
			_fail("%s: feature %s not found" % [key, fname])
			continue
		var ok := false
		for j: Dictionary in r.jumps:
			# took off on the lip, came down on the landing (not the table)
			if absf(float(j.s0) - float(f.s_lip)) < 2.5 and float(j.s1) >= float(f.s_clear) - 0.75 and float(j.s1) <= float(f.s_land_end) + 3.0:
				ok = true
				print("    cleared %s: %.1f m/s, flew %.1f m (needs %.1f), landing impact %.1f" % [fname, j.v0, j.dist, float(f.s_clear) - float(f.s_lip), j.impact])
		if not ok:
			_fail("%s: did not clear %s (lip s %.1f, landing %.1f..%.1f)" % [key, fname, f.s_lip, f.s_clear, f.s_land_end])
	for fname: String in c.get("roll", []):
		var f := _feature(r, fname)
		for j: Dictionary in r.jumps:
			if float(j.s0) > float(f.s) - 1.0 and float(j.s0) < float(f.s) + float(f.length) and float(j.air_s) > 0.45:
				_fail("%s: %s was meant to be rolled, flew %.2f s" % [key, fname, j.air_s])


func _feature(r: Dictionary, fname: String) -> Dictionary:
	for f: Dictionary in r.features:
		if f.name == fname:
			return f
	return {}


# ---------------------------------------------------------------- pump gain ---

## Zero throttle, regen off, from the first roller of the pump track: how far
## and how fast does the bike coast if the rider does nothing, and if he
## crouches on every up-slope and stands up on every down-slope?
func _pump_gain() -> void:
	var out := {}
	for mode: StringName in [&"passive", &"pump"]:
		_case = {"venue": &"pump_track", "layout": &"main", "tier": 2}
		_make_scene(&"pump_track", &"main", 2)
		_scene.bike.set_regen_level(0)
		_run = {"crashes": 0}
		_scene.bike.crashed.connect(func(_r: int) -> void: _run.crashes += 1)
		_pump = {"mode": mode, "d0": -1.0, "v0": 0.0, "v25": 0.0, "coast": 0.0}
		_time = 0.0
		_done = false
		_mode = &"pump"
		while not _done:
			await get_tree().physics_frame
		out[mode] = _pump.duplicate()
		await _drop_scene()
	var a: Dictionary = out[&"passive"]
	var b: Dictionary = out[&"pump"]
	print("pump gain (tier 2, zero throttle, regen off, entry %.2f m/s): passive %.2f m/s after 25 m, coasts %.1f m | pumping %.2f m/s after 25 m, coasts %.1f m  ->  %+.2f m/s, %+.1f m (%+.0f %%)" % [
			a.v0, a.v25, a.coast, b.v25, b.coast, float(b.v25) - float(a.v25), float(b.coast) - float(a.coast), 100.0 * (float(b.coast) / maxf(float(a.coast), 0.1) - 1.0)])
	if float(b.coast) < float(a.coast) or float(b.v25) < float(a.v25):
		_fail("pump track: pumping is slower than doing nothing (%.2f vs %.2f m/s after 25 m)" % [b.v25, a.v25])
	if float(a.coast) < 40.0:
		_fail("pump track: passive coast only %.1f m" % a.coast)


func _pump_tick(t: Dictionary) -> void:
	var pt := _scene.venue as PumpTrack
	var z0: float = pt.roller_zones[0][0]
	var v := float(t.forward_speed)
	if float(_pump.d0) < 0.0:
		if _ai.distance > 20.0 and _ai.s >= z0 - 3.0 and _ai.s < z0:
			_pump.d0 = _ai.distance
			_pump.v0 = v
			var mode: StringName = _pump.mode
			_ai.modifier = func(a: VenueAiRider, c: Dictionary) -> void:
				c.throttle = 0.0
				c.front_brake = 0.0
				c.rear_brake = 0.0
				c.body_fore = 0.0
				c.crouch = 1.0 if mode == &"pump" and pt.main_feature_slope(a.s) > 0.0 else 0.0
		elif _time > 120.0:
			_fail("pump gain: never reached the rollers")
			_done = true
		return
	var d: float = _ai.distance - float(_pump.d0)
	if d >= 25.0 and float(_pump.v25) == 0.0:
		_pump.v25 = v
	if v < 1.5 or _run.crashes > 0 or _time > 200.0:
		_pump.coast = d
		_done = true


# -------------------------------------------------------------- persistence ---

func _persistence() -> void:
	var times: Dictionary = _save.get_section(VenueTimer.SECTION)
	for key: String in ["pump_track/main/t2", "race_circuit/main/t3", "race_circuit/supermoto/t3", "mx_track/main/t4"]:
		if not _results.has(key):
			continue
		var rec: Dictionary = times.get(key, {})
		var laps: Array = _results[key]
		var best := INF
		for r: Dictionary in laps:
			best = minf(best, float(r.lap))
		if rec.is_empty() or absf(float(rec.get("best_lap", 0.0)) - best) > 1e-4 or int(rec.get("laps", 0)) != laps.size():
			_fail("save: record %s is %s, expected best %.3f in %d laps" % [key, rec, best, laps.size()])
		if (rec.get("best_sectors", []) as Array).size() != 3:
			_fail("save: %s has no 3 best sectors" % key)
	if not _save.save_file():
		_fail("save: could not write " + TEST_SAVE)
	_save.use_path(TEST_SAVE, false)
	_save.load_file()
	var again: Dictionary = _save.get_section(VenueTimer.SECTION)
	if again.size() < times.size() or again.is_empty():
		_fail("save: times section lost on reload (%d -> %d records)" % [times.size(), again.size()])
	else:
		print("save: %d time records survive a reload (%s)" % [again.size(), ", ".join(PackedStringArray(again.keys()))])
	var paid := 0
	for key: String in _results:
		paid += int(_results[key][0].cash)
	print("medal cash paid on the first pass: $%d" % paid)


# ------------------------------------------------------------ flat baseline ---

func _flat_baseline() -> void:
	var packed := load("res://testbed/testbed.tscn") as PackedScene
	if packed == null:
		return
	var testbed := packed.instantiate()
	add_child(testbed)
	var bike: EBikeBody3D = testbed.get(&"bike")
	if bike == null:
		testbed.queue_free()
		return
	var ri: Node = testbed.get(&"rider_input")
	if ri != null:
		ri.set(&"enabled", false)
	# a throttle-only ride on the flat lanes
	var sum := 0.0
	var n := 0
	var prev := 0
	for i in 2400:
		await get_tree().physics_frame
		bike.set_input(0.0, 0.5 if float(bike.get_telemetry().forward_speed) < 12.0 else 0.1, 0.0, 0.0)
		var now := Time.get_ticks_usec()
		if i > 120:
			sum += (now - prev) * 0.001
			n += 1
		prev = now
	_tick_ms["flat testbed"] = sum / maxi(n, 1)
	testbed.queue_free()
	await get_tree().physics_frame

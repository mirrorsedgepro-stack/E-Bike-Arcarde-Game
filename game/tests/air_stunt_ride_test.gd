extends Node
## Air stunts from real physics on the testbed jump line, with a scripted
## skilled rider (AirStuntPilot: only player inputs), N attempts each with a
## jittered entry speed and lane, in both handling modes.
##
##   godot --headless --path game --fixed-fps 120 res://tests/air_stunt_ride_test.tscn
##       [-- --n=5] [--only=backflip] [--mode=realistic|arcade] [--trace]
##       [--set=key:value,key:value] [--tier=4] [--report]
##
## A stunt counts when the stunt layer PAID it (detected, landed, not crashed).
## The table at the end is what game/stunts/README.md quotes. REQUIRED lists
## what must work at least once (stunt, mode); everything else is reported.
## Exit code 0 = pass.

const TEST_SAVE := "user://test_air_stunt_ride.json"
const STUNTS := {
	"backflip": [&"backflip"],
	"frontflip": [&"frontflip"],
	"whip": [&"whip"],
	"scrub": [&"scrub"],
	"spin360": [&"spin_360"],
}
const ORDER: PackedStringArray = ["whip", "scrub", "backflip", "frontflip", "spin360"]
## [stunt, mode] that must be paid at least once in the N attempts.
const REQUIRED := [
	["whip", "realistic"], ["backflip", "realistic"], ["frontflip", "realistic"],
	["whip", "arcade"], ["scrub", "arcade"], ["backflip", "arcade"], ["frontflip", "arcade"], ["spin360", "arcade"],
]
const JITTER_SPEED := 0.3        # m/s, +-
const JITTER_LANE := 0.2         # m, +-

var _testbed: Testbed
var _bike: EBikeBody3D
var _scorer: StuntScorer
var _save: Node
var _pilot := AirStuntPilot.new()
var _n := 5
var _only := ""
var _mode := ""
var _tier := 4
var _overrides := {}
var _queue: Array = []           # [stunt, mode, attempt]
var _index := -1
var _events: Array = []
var _paid: Array = []
var _grades: Array = []
var _fails: Array = []
var _rows := {}                  # "stunt/mode" -> Array of attempt dictionaries
var _done := false
var _flight := ""
var _flight_pending := false
var _time := 0.0
var _rng := RandomNumberGenerator.new()


func _ready() -> void:
	_save = get_node(^"/root/SaveGame")
	_save.use_path(TEST_SAVE)
	RiderProgression.reset_instance()
	for arg in OS.get_cmdline_user_args():
		if arg == "--trace":
			_pilot.trace = true
		elif arg.begins_with("--n="):
			_n = int(arg.trim_prefix("--n="))
		elif arg.begins_with("--only="):
			_only = arg.trim_prefix("--only=")
		elif arg.begins_with("--mode="):
			_mode = arg.trim_prefix("--mode=")
		elif arg.begins_with("--tier="):
			_tier = int(arg.trim_prefix("--tier="))
		elif arg.begins_with("--set="):
			for pair in arg.trim_prefix("--set=").split(",", false):
				var kv := pair.split(":")
				_overrides[kv[0]] = kv[1] if not kv[1].is_valid_float() else float(kv[1])
	_rng.seed = 20261
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	_scorer = _testbed.scorer
	_scorer.autosave_on_bank = false
	_scorer.bike_tier_override = _tier
	_scorer.detector.stunt_ended.connect(func(id: StringName, detail: Dictionary) -> void:
		_events.append([id, detail.duplicate()])
		if id == &"air" and float(detail.air_time) > 0.5:
			_flight_pending = true)
	_scorer.stunt_scored.connect(func(id: StringName, xp: int, _detail: Dictionary) -> void: _paid.append([id, xp]))
	_scorer.landing_judged.connect(func(_q: int, detail: Dictionary) -> void: _grades.append(String(detail.get("grade", &""))))
	_scorer.detector.stunt_failed.connect(func(id: StringName, why: StringName) -> void: _fails.append("%s:%s" % [id, why]))
	_bike.preset = EBikeBody3D.PRESET_APEX_60KW if _tier >= 4 else EBikeBody3D.PRESET_LIGHT_EMOTO_6KW
	if _bike.has_method(&"rebuild"):
		_bike.call(&"rebuild")
	for stunt in ORDER:
		if _only != "" and stunt != _only:
			continue
		for mode: String in ["realistic", "arcade"]:
			if _mode != "" and mode != _mode:
				continue
			for i in _n:
				_queue.append([stunt, mode, i])
	_next()


func _set_handling(mode: int) -> void:
	var control := get_tree().get_first_node_in_group(&"handling_control")
	if control != null and control.has_method(&"set_mode"):
		control.set(&"use_save", false)
		control.call(&"set_mode", mode, false)
	HandlingMode.apply_to_bike(_bike, mode)


func _next() -> void:
	_scorer.forfeit(&"test_reset")
	_scorer.engine.reset()
	_index += 1
	if _index >= _queue.size():
		_finish()
		return
	var q: Array = _queue[_index]
	var arcade: bool = q[1] == "arcade"
	_set_handling(HandlingMode.ARCADE if arcade else HandlingMode.REALISTIC)
	var rig := _testbed.rider
	if rig != null and rig.is_ragdolled():
		rig.recover()
	_events.clear()
	_flight = ""
	_flight_pending = false
	_paid.clear()
	_grades.clear()
	_fails.clear()
	# First attempt on the nominal line, the rest jittered; alternate the side.
	var jitter := Vector2.ZERO if int(q[2]) == 0 else Vector2(_rng.randf_range(-JITTER_SPEED, JITTER_SPEED), _rng.randf_range(-JITTER_LANE, JITTER_LANE))
	_pilot.start(q[0], _bike, arcade, Testbed.JUMPS, jitter, _overrides, 1.0 if int(q[2]) % 2 == 0 else -1.0)


func _physics_process(delta: float) -> void:
	if _done:
		return
	_time += delta
	if not _bike.global_transform.origin.is_finite():
		push_error("bike state is not finite")
		_finish()
		return
	if _flight_pending and not _scorer.detector.last_air.is_empty():
		_flight_pending = false
		var a: Dictionary = _scorer.detector.last_air
		_flight = "det: h %.2f/%.2f early %.0f max roll %.0f yaw %.0f end roll %.0f yaw %.0f apex %.2f exit %.2f slope %.0f" % [a.height, a.expected_height, a.early_roll, a.max_roll, a.max_yaw,
				a.end_roll, a.end_yaw, a.apex_ratio, a.exit_speed_ratio, a.slope_error]
	if _pilot.tick(delta):
		var q: Array = _queue[_index]
		var ids: Array = STUNTS[q[0]]
		var xp := 0
		for p: Array in _paid:
			if ids.has(p[0]):
				xp += int(p[1])
		var detected := false
		var detail := {}
		for e: Array in _events:
			if ids.has(e[0]):
				detected = true
				detail = e[1]
		var r := _pilot.result.duplicate()
		r["ok"] = detected and xp > 0 and not bool(r.crashed)
		r["detected"] = detected
		r["xp"] = xp
		r["grade"] = ", ".join(PackedStringArray(_grades))
		r["fails"] = ", ".join(PackedStringArray(_fails))
		r["jump"] = String(_pilot.P.jump)
		var d := _scorer.detector
		r["det"] = _flight
		var key := "%s/%s" % [q[0], q[1]]
		if not _rows.has(key):
			_rows[key] = []
		(_rows[key] as Array).append(r)
		print("  %-9s %-9s #%d %s  v %.1f air %.2f flip %+4.0f spin %+4.0f yaw %3.0f roll %3.0f (early %2.0f) apex %.2f/%.2f land p %+3.0f y %+3.0f l %+3.0f  %s xp %d  [%s]%s%s" % [
			q[0], q[1], q[2], "OK  " if r.ok else ("CRASH" if r.crashed else "no  "), r.entry_speed, r.air_time, r.flip_deg, r.spin_deg,
			r.yaw_max_deg, r.roll_max_deg, r.roll_early_deg, r.apex, r.apex_face, r.get("land_pitch_deg", 0.0), r.get("land_yaw_deg", 0.0),
			r.get("land_lean_deg", 0.0), r.grade, xp, r.fails + ((" crash reason %d at air %.2f" % [r.crash_reason, r.crash_air]) if r.has("crash_reason") else ""), (" " + str(detail)) if _pilot.trace else "", "  " + r.det])
		_next()


func _finish() -> void:
	_done = true
	var failures := PackedStringArray()
	print("---- air stunts, tier %d, %d attempt(s) each, %.0f s simulated ----" % [_tier, _n, _time])
	print("  stunt      mode       jump     paid   crashed  landings")
	for stunt in ORDER:
		for mode: String in ["realistic", "arcade"]:
			var key := "%s/%s" % [stunt, mode]
			if not _rows.has(key):
				continue
			var rows: Array = _rows[key]
			var ok := 0
			var crashed := 0
			var grades := PackedStringArray()
			for r: Dictionary in rows:
				ok += int(r.ok)
				crashed += int(r.crashed)
				grades.append(String(r.grade) if String(r.grade) != "" else "-")
			print("  %-10s %-10s %-8s %d/%d    %d/%d      %s" % [stunt, mode, rows[0].jump, ok, rows.size(), crashed, rows.size(), " | ".join(grades)])
			if ok == 0 and REQUIRED.has([stunt, mode]) and _overrides.is_empty():
				failures.append("%s in %s: never paid in %d attempts" % [stunt, mode, rows.size()])
	for f in failures:
		print("  FAIL: " + f)
	print("AIR STUNT RIDE: %s" % ("PASS" if failures.is_empty() else "FAIL"))
	RiderProgression.reset_instance()
	_save.use_path(TEST_SAVE, true)
	get_tree().quit(0 if failures.is_empty() else 1)

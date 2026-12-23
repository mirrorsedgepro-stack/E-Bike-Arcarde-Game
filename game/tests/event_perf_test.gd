extends Node
## Per-frame cost of the event system on the testbed while the scripted rider
## rides: EventDirector._physics_process (marker scan when idle; gates, clock,
## penalties, holds when an event runs) plus EventHud._process, both measured
## inside the functions themselves with Time.get_ticks_usec().
##
##   godot --headless --path game --fixed-fps 120 res://tests/event_perf_test.tscn
##   ... -- --map=oran_park      the same on another map (needs its data)
##
## Budget: BUDGET_USEC per frame with an event active (director + HUD), and
## IDLE_BUDGET_USEC with none. Prints `EVENT PERF TEST: PASS`; exit code 1
## over budget. Under a loaded machine rerun alone before believing a failure.

const SAVE_PATH := "user://test_event_perf.json"
const BUDGET_USEC := 50.0
const IDLE_BUDGET_USEC := 10.0

var _rig: EventRig
var _fail := false


func _ready() -> void:
	get_node(^"/root/SaveGame").use_path(SAVE_PATH)
	_run.call_deferred()


func _run() -> void:
	var map: StringName = &"testbed"
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--map="):
			map = StringName(a.substr(6))
	await get_tree().physics_frame
	_rig = EventRig.open(self, map)
	if not _rig.ok:
		print("SKIP  event_perf_test: %s: %s" % [map, _rig.why])
		print("EVENT PERF TEST: PASS (skipped)")
		get_tree().quit(0)
		return
	var director := _rig.director
	director.profile = true
	director.hud.profile = true
	director.locks_enabled = false
	for i in 120:
		await get_tree().physics_frame
	# idle: the bike rolls past the rings, nothing started
	director.auto_start = false
	_reset()
	for i in 1200:
		_rig.bike.set_input(0.0, 0.3, 0.0, 0.0)
		await get_tree().physics_frame
	_row("idle, %d rings" % director.events().size(), IDLE_BUDGET_USEC)
	director.auto_start = true
	var seen := {}
	for def in director.events():
		if seen.has(def.type):
			continue
		seen[def.type] = true
		_reset()
		var r: Dictionary = await _rig.ride(def.id, 2, 400.0)
		_row("%s (%s)%s" % [def.type_title(), def.id, "" if not r.is_empty() else " [failed: %s]" % _rig.pilot.failed_reason], BUDGET_USEC)
	var path := ProjectSettings.globalize_path(SAVE_PATH)
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	print("EVENT PERF TEST: %s" % ("FAIL" if _fail else "PASS"))
	get_tree().quit(1 if _fail else 0)


func _reset() -> void:
	_rig.director.stat_usec = 0
	_rig.director.stat_ticks = 0
	_rig.director.hud.stat_usec = 0
	_rig.director.hud.stat_frames = 0


func _row(what: String, budget: float) -> void:
	var d := _rig.director
	var ticks := maxi(d.stat_ticks, 1)
	var dir_us := float(d.stat_usec) / ticks
	# the HUD only processes while it shows something: its cost is spread over all frames
	var hud_us := float(d.hud.stat_usec) / ticks
	var total := dir_us + hud_us
	var ok := total <= budget
	_fail = _fail or not ok
	print("%s  %-46s director %5.2f us/tick  hud %5.2f us/frame  total %5.2f us (budget %.0f, %d ticks)" % [
			"PASS" if ok else "FAIL", what, dir_us, hud_us, total, budget, ticks])

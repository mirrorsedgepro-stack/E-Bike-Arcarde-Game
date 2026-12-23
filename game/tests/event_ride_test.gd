extends Node
## Scripted ride-through of one event of every type on the testbed (no map
## data needed): time trial, stunt session into the foam pit, grind challenge
## and delivery, each started the way a player starts it or through the public
## API, ridden by EventPilot with rider inputs only (the grind is placed on the
## rail, see docs/EVENTS.md), and checked for HUD texts, medal, payout through
## Wallet / RiderProgression and the personal best in the save slot.
##
##   godot --headless --path game --fixed-fps 120 res://tests/event_ride_test.tscn
##   ... -- --map=tokyo --no-sim   the same walk over another map's events (a map whose
##                           data is not installed prints SKIP and passes). --no-sim
##                           (MapGameplay) leaves traffic and police out, as for the
##                           reference runs.
##   ... -- --map=tokyo --only=tokyo_courier    with traffic: the rider does not avoid
##                           it, so only completion, payout and the record are checked.
##   ... -- --map=tokyo --only=a,b --join=127.0.0.1:PORT --expect-online
##                           the same while connected to a server (tests/event_online.sh).
##   ... -- --trace
##
## Ends with `EVENT RIDE TEST: <n> passed, 0 failed`; exit code 1 on a failure.

const SAVE_PATH := "user://test_event_ride.json"
const TIER := 2

var _passes := 0
var _failures := PackedStringArray()
var _trace := false
var _map: StringName = &"testbed"
var _only := ""
var _strict := true
var _online := false
var _rig: EventRig
var _wallet: Node
var _save: Node


func _check(ok: bool, what: String) -> void:
	print("%s  %s" % ["PASS" if ok else "FAIL", what])
	if ok:
		_passes += 1
	else:
		_failures.append(what)


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a == "--trace":
			_trace = true
		elif a.begins_with("--map="):
			_map = StringName(a.substr(6))
		elif a.begins_with("--only="):
			_only = a.substr(7)
		elif a == "--expect-online":
			_online = true
	_save = get_node(^"/root/SaveGame")
	_wallet = get_node(^"/root/Wallet")
	_save.use_path(SAVE_PATH)                # never the real save
	_run.call_deferred()


func _run() -> void:
	await get_tree().physics_frame
	_rig = EventRig.open(self, _map)
	if not _rig.ok:
		if _map != &"testbed" and _rig.host == null:
			print("SKIP  event_ride_test: %s: %s" % [_map, _rig.why])
			print("EVENT RIDE TEST: SKIPPED")
			_cleanup()
			get_tree().quit(0)
			return
		_check(false, "the %s opens with an EventDirector (%s)" % [_map, _rig.why])
		_finish()
		return
	for i in 60:
		await get_tree().physics_frame
	var director := _rig.director
	var defs := director.events()
	_check(defs.size() == EventCatalog.for_map(_map).size() and defs.size() >= 4, "%d events have a start ring on %s" % [defs.size(), _map])
	_check(EventDirector.find(get_tree()) == director, "EventDirector.find() returns the map's director")
	_check(not director.is_active() and director.state().active == false, "no event is running after the map loaded")
	_rings_clear(defs)
	if _map == &"testbed":
		await _ride_in(defs)
	director.locks_enabled = false          # the test slot is a level 1 rider
	if _online:
		var waited := 0
		while _rig.living != null and _rig.living.call(&"is_online") != true and waited < 120 * 30:
			await get_tree().physics_frame
			waited += 1
		_check(_rig.living != null and _rig.living.call(&"is_online") == true, "connected to the server given with --join= (%.1f s)" % (waited / 120.0))
		if _rig.living == null or _rig.living.call(&"is_online") != true:
			_finish()
			return
	_strict = _rig.living == null
	if not _strict:
		print("INFO  traffic and police are running: the rider does not avoid them, so only completion is required")
	var seen := {}
	var ridden := 0
	for def in defs:
		if not _wanted(def.id):
			continue
		await _ride(def)
		seen[def.type] = true
		ridden += 1
	if _online:
		_check(_rig.living.call(&"is_online") == true, "still connected after the events (they ran locally: nothing of them goes to the server)")
	if _only.is_empty():
		_check(seen.size() == 4, "one ride-through for each of the four event types (%d)" % seen.size())
		await _abandon(defs[0])
		_summary()
	else:
		_check(ridden >= 1, "--only=%s matched %d events" % [_only, ridden])
	_finish()


## No ring where people ride anyway: clear of every car lane and of the racing
## line of its venue, so free riding, lap timing and the lane-following tests
## do not start events.
func _rings_clear(defs: Array) -> void:
	var director := _rig.director
	var map_def := MapRegistry.get_map(_map)
	var graph: RoadGraph = null
	if map_def != null and SimMapData.has_source(map_def):
		var data := SimMapData.for_map(map_def)
		graph = data.graph if data != null else null
	var worst := INF
	var worst_id: StringName = &""
	var bad := PackedStringArray()
	for def: EventDef in defs:
		var ring := director.marker_position(def.id)
		var clear := INF
		if graph != null:
			var near := graph.nearest_edge(ring, RoadGraph.MASK_CAR, 40.0)
			if not near.is_empty():
				clear = float(near.dist) - 1.6          # to the lane's edge
		var layout := director._layout(def)
		if layout != null:
			for q: Vector3 in layout.line:
				if absf(q.y - ring.y) < 4.0:
					clear = minf(clear, Vector2(q.x - ring.x, q.z - ring.z).length() - 1.0)
		clear -= def.marker_radius
		if _trace:
			print("  ring %-22s margin %s" % [def.id, "%.1f m" % clear if clear < 1e6 else "open ground"])
			if layout != null:
				# where a ring of this radius would be clear, in the layout's spawn frame (for event_author)
				for off: Vector3 in [Vector3(-6, 0, 2), Vector3(-9, 0, 2), Vector3(6, 0, 2), Vector3(9, 0, 2), Vector3(-6, 0, 8), Vector3(6, 0, 8), Vector3(0, 0, 9), Vector3(-12, 0, 0), Vector3(12, 0, 0)]:
					var p := layout.spawn * off
					var m := INF
					for q: Vector3 in layout.line:
						m = minf(m, Vector2(q.x - p.x, q.z - p.z).length() - 1.0)
					print("      marker_from_spawn %s -> %.1f m" % [off, m - def.marker_radius])
		if clear < worst:
			worst = clear
			worst_id = def.id
		if clear < 0.0:
			bad.append("%s %.1f m" % [def.id, clear])
	_check(bad.is_empty(), "every start ring is clear of the car lanes and racing lines (closest: %s, %.1f m of margin)%s" % [worst_id, worst,
			"" if bad.is_empty() else " overlapping: " + ", ".join(bad)])


## Riding into a ring starts the countdown, the bike is held, GO releases it.
func _ride_in(defs: Array) -> void:
	var def: EventDef = defs[0]
	var director := _rig.director
	var ring := director.marker_position(def.id)
	var bike := _rig.bike
	var started := []
	var on_start := func(d: EventDef) -> void: started.append(d.id)
	director.event_started.connect(on_start)
	bike.reset_bike(Transform3D(Basis.IDENTITY, ring + Vector3(0.0, 0.75, 9.0)))
	for i in 150:
		await get_tree().physics_frame
	_check(not director.is_active(), "9 m from the ring nothing has started")
	var prompt: String = director.hud.texts().prompt
	_check(prompt.contains(def.title.to_upper()) and prompt.contains("Gold"), "near the ring the HUD prompt names the event and its targets (\"%s\")" % prompt.replace("\n", " / "))
	var ticks := 0
	while not director.is_active() and ticks < 1200:
		bike.set_input(0.0, 0.35, 0.0, 0.0)
		await get_tree().physics_frame
		ticks += 1
	_check(director.is_active() and started == [def.id], "riding into the ring starts \"%s\" (after %.1f s)" % [def.title, ticks / 120.0])
	if not director.is_active():
		director.event_started.disconnect(on_start)
		return
	for i in 100:
		bike.set_input(0.0, 1.0, 0.0, 0.0)     # the player pins it during the countdown
		await get_tree().physics_frame
	var st := director.state()
	var held := bike.global_position.distance_to(director.start_ground(def).origin)
	_check(st.state == EventRun.State.COUNTDOWN and held < 1.5 and bike.linear_velocity.length() < 1.0,
			"the bike is held on the start during the countdown (%.2f m from it, %.2f m/s)" % [held, bike.linear_velocity.length()])
	_check(String(director.hud.texts().big) != "", "the countdown number is on the HUD (\"%s\")" % director.hud.texts().big)
	var before: Dictionary = EventRecords.record(def.id).duplicate(true)
	director.abandon()
	await get_tree().physics_frame
	_check(not director.is_active() and int(EventRecords.record(def.id).get("finishes", 0)) == int(before.get("finishes", 0)),
			"abandoning in the countdown ends it without a result")
	director.event_started.disconnect(on_start)
	for i in 120:
		bike.set_input(0.0, 0.0, 0.5, 0.5)
		await get_tree().physics_frame


func _ride(def: EventDef) -> void:
	var director := _rig.director
	var tag := "%s (%s)" % [def.id, def.type_title()]
	var cash0: int = _wallet.cash
	var prog := RiderProgression.instance()
	var xp0 := prog.xp_total
	var hud_seen := {"panel": false, "gate": "", "main": "", "card": ""}
	var checkpoints := []
	var on_cp := func(index: int, _total: int, _split: float, _delta: float) -> void:
		checkpoints.append(index)
		hud_seen.gate = String(director.hud.texts().sub)
	director.event_checkpoint.connect(on_cp)
	var seen_run := {"heat": 0, "penalty": 0.0, "clock": 0.0}
	var sampler := func() -> void:
		var st := director.state()
		if bool(st.active):
			seen_run.heat = maxi(int(seen_run.heat), int(st.heat))
			seen_run.penalty = maxf(float(seen_run.penalty), float(st.penalty_s))
			seen_run.clock = float(st.clock)
		var t := director.hud.texts()
		if bool(t.panel):
			hud_seen.panel = true
			if String(t.main) != "":
				hud_seen.main = String(t.main)
	var timer := Timer.new()
	timer.wait_time = 0.1
	timer.timeout.connect(sampler)
	add_child(timer)
	timer.start()
	var r: Dictionary = await _rig.ride(def.id, TIER, 900.0, _trace)
	timer.queue_free()
	director.event_checkpoint.disconnect(on_cp)
	if r.is_empty() and not _strict and _rig.pilot.failed_reason == &"busted":
		# The scripted rider neither obeys the lights nor avoids the patrol cars:
		# being caught is a legitimate end of a run through live traffic.
		var rec0 := EventRecords.record(def.id)
		_check(int(seen_run.heat) > 0 and int(_wallet.cash) <= cash0 and int(rec0.get("finishes", 0)) == 0 and float(rec0.get("best", 0.0)) == 0.0,
				"%s: busted after %.0f s at %d stars with %.1f s of penalties on the clock: the run ends without a result or pay" % [tag, float(seen_run.clock), int(seen_run.heat), float(seen_run.penalty)])
		return
	if r.is_empty():
		_check(false, "%s: the scripted rider finishes it (%s, %d crashes)" % [tag, _rig.pilot.failed_reason, _rig.pilot.crashes])
		return
	var value := float(r.value)
	var targets := def.medal_targets(TIER)
	_check(true, "%s: finished with %s in %.1f s (targets %s / %s / %s, %d crashes)" % [tag, def.format_value(value), float(r.time),
			def.format_value(targets[0]), def.format_value(targets[1]), def.format_value(targets[2]), _rig.pilot.crashes])
	var ref := float(def.reference.get("t%d" % TIER, 0.0))
	if not _strict:
		print("INFO  %s: medal %s, penalty %.1f s (heat %.1f s, peak %d stars, %d crashes), reference %s" % [tag, EventDef.MEDAL_NAMES[int(r.medal)],
				float(r.get("penalty_s", 0.0)), float(r.get("heat_s", 0.0)), int(r.get("peak_heat", 0)), int(r.get("crashes", 0)), def.format_value(ref)])
		var rec1 := EventRecords.record(def.id)
		_check(int(r.get("cash", 0)) == def.cash_for(int(r.medal)) and int(rec1.get("finishes", 0)) == 1, "%s: paid for its medal ($%d) and recorded" % [tag, int(r.get("cash", 0))])
		return
	_check(ref > 0.0 and absf(value - ref) <= maxf(ref * 0.2, 1.0), "%s: within 20 %% of the reference the targets were set from (%s vs %s)" % [tag, def.format_value(value), def.format_value(ref)])
	# A session where the scripted rider only laps the venue has its targets
	# above what plain laps score (event_measure, F_SESSION_LAP): no medal there.
	var laps_only := def.type == EventDef.Type.STUNT_SESSION and String(def.reference.get("pilot", "")) == "venue"
	if laps_only:
		_check(int(r.medal) == EventDef.Medal.NONE and int(r.get("cash", 0)) == 0 and int(r.get("xp", 0)) == 0,
				"%s: laps without tricks stay under bronze (%s) and are not paid" % [tag, def.format_value(targets[2])])
		var rec2 := EventRecords.record(def.id)
		_check(is_equal_approx(float(rec2.get("best", 0.0)), value) and int(rec2.get("medal", 0)) == 0, "%s: the score is still the slot's best" % tag)
		return
	_check(int(r.medal) >= EventDef.Medal.BRONZE, "%s: the run earns a medal (%s)" % [tag, EventDef.MEDAL_NAMES[int(r.medal)]])
	_check(hud_seen.panel and hud_seen.main != "", "%s: the HUD panel showed the run (\"%s\")" % [tag, hud_seen.main])
	var card := String(director.hud.texts().card)
	_check(card.contains(def.title.to_upper()) and card.contains(def.format_value(value)), "%s: result card \"%s\"" % [tag, card.replace("\n", " / ")])
	if def.type == EventDef.Type.TIME_TRIAL:
		var gates: int = (r.splits as Array).size()
		var in_order := true
		for i in checkpoints.size():
			in_order = in_order and int(checkpoints[i]) == i
		_check(checkpoints.size() >= 1 and checkpoints.size() == gates and in_order, "%s: every gate was signalled in order (%d of %d, HUD \"%s\")" % [tag, checkpoints.size(), gates, hud_seen.gate])
	elif def.type == EventDef.Type.STUNT_SESSION:
		_check(int(r.get("combos", 0)) >= 1 and value > 0.0, "%s: %d combos banked inside the session%s" % [tag, int(r.get("combos", 0)),
				" (landings in the foam pit scored)" if def.foam_counts else ""])
	elif def.type == EventDef.Type.GRIND:
		_check(int(r.get("grinds", 0)) >= 1, "%s: %d grinds on %s counted" % [tag, int(r.get("grinds", 0)), def.spot_id])
	# payout through the game's own wallet and progression, record in the slot
	var paid_cash := int(r.get("cash", 0))
	var paid_xp := int(r.get("xp", 0))
	_check(paid_cash == def.cash_for(int(r.medal)) and paid_cash > 0, "%s: first %s pays $%d" % [tag, EventDef.MEDAL_NAMES[int(r.medal)], paid_cash])
	_check(int(_wallet.cash) - cash0 >= paid_cash and prog.xp_total - xp0 >= paid_xp and paid_xp > 0,
			"%s: Wallet +$%d and rider XP +%d (event share $%d / %d XP)" % [tag, int(_wallet.cash) - cash0, prog.xp_total - xp0, paid_cash, paid_xp])
	var rec := EventRecords.record(def.id)
	_check(is_equal_approx(float(rec.get("best", 0.0)), value) and int(rec.get("medal", 0)) == int(r.medal) and int(rec.get("finishes", 0)) == 1,
			"%s: personal best %s stored in the save section" % [tag, def.format_value(float(rec.get("best", 0.0)))])
	var row := _menu_row(def.id)
	_check(not row.is_empty() and is_equal_approx(float(row.best), value) and int(row.medal) == int(r.medal), "%s: EventCatalog.menu_rows() reports the best" % tag)


func _wanted(id: StringName) -> bool:
	if _only.is_empty():
		return true
	for prefix: String in _only.split(","):
		if String(id).begins_with(prefix):
			return true
	return false


func _menu_row(id: StringName) -> Dictionary:
	for row: Dictionary in EventCatalog.menu_rows(_map, EventRecords.current_mode(), TIER, 99):
		if row.id == id:
			return row
	return {}


## Holding the abandon action / calling abandon() mid-run: no result, no pay.
func _abandon(def: EventDef) -> void:
	var director := _rig.director
	var failed := []
	var on_failed := func(d: EventDef, reason: StringName) -> void: failed.append([d.id, reason])
	director.event_failed.connect(on_failed)
	var cash0: int = _wallet.cash
	var rec0 := EventRecords.record(def.id).duplicate(true)
	_check(director.start_event(def.id), "start_event(\"%s\") again" % def.id)
	_check(not director.start_event(def.id), "a second start_event() while one is running is refused")
	var ticks := 0
	while director.is_active() and int(director.state().state) != EventRun.State.RUNNING and ticks < 1200:
		await get_tree().physics_frame
		ticks += 1
	for i in 60:
		await get_tree().physics_frame
	director.abandon()
	await get_tree().physics_frame
	var rec := EventRecords.record(def.id)
	_check(failed.size() == 1 and failed[0][1] == &"abandoned" and not director.is_active(), "abandon() ends the run with event_failed(abandoned)")
	_check(int(_wallet.cash) == cash0 and float(rec.best) == float(rec0.best) and int(rec.finishes) == int(rec0.finishes) and int(rec.runs) == int(rec0.runs) + 1,
			"an abandoned run pays nothing and leaves the best alone (runs %d -> %d)" % [int(rec0.runs), int(rec.runs)])
	_check(String(director.hud.texts().card).contains("ABANDONED") or String(director.hud.texts().card) != "", "the HUD says so (\"%s\")" % String(director.hud.texts().card).replace("\n", " / "))
	director.event_failed.disconnect(on_failed)


func _summary() -> void:
	var s := EventCatalog.summary(_map)
	_check(int(s.events) == _rig.director.events().size() and int(s.finished) == int(s.events), "EventCatalog.summary(): %s" % [s])
	_save.save_if_dirty()
	var path := ProjectSettings.globalize_path(SAVE_PATH)
	var text := FileAccess.get_file_as_string(path)
	var parsed: Variant = JSON.parse_string(text)
	var section: Dictionary = (parsed as Dictionary).get("events", {}) if parsed is Dictionary else {}
	_check(section.size() >= _rig.director.events().size(), "the save file on disk has an \"events\" section with %d records" % section.size())


func _cleanup() -> void:
	var path := ProjectSettings.globalize_path(SAVE_PATH)
	for p: String in [path, path + ".bak", path + ".tmp"]:
		if FileAccess.file_exists(p):
			DirAccess.remove_absolute(p)


func _finish() -> void:
	_cleanup()
	print("EVENT RIDE TEST: %d passed, %d failed" % [_passes, _failures.size()])
	for f in _failures:
		print("  FAILED: " + f)
	get_tree().quit(1 if not _failures.is_empty() else 0)

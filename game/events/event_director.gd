class_name EventDirector
extends Node
## Runs the events of one map: puts the start rings in the world, starts an
## event when the rider rolls into a ring (or a menu calls start_event()),
## holds the bike through the countdown, feeds EventRun from the world (gates,
## banked combos, grinds, police heat, crashes), files the result with
## EventRecords and drives EventHud / EventWorld.
##
##   EventDirector.attach_to_session(session, gameplay)        # MapGameplay does this
##   EventDirector.attach(host, &"testbed", bike, {"scorer": scorer, ...})
##
## Everything is local to this client. Online the other riders simply see the
## bike riding; no event state goes over the wire and personal bests stay in
## the save slot (docs/EVENTS.md, "Online").
##
## Cost: idle, one distance check per event every MARKER_SCAN_TICKS physics
## ticks; running, one gate test per tick and a 10 Hz poll of heat / pot
## (tests/event_perf_test.gd measures both).

signal event_started(def: EventDef)
## 3, 2, 1, 0 (= GO).
signal event_countdown(number: int)
signal event_checkpoint(index: int, total: int, time: float, delta_best: float)
## `result`: EventRun.result + what EventRecords.commit() adds (cash, xp, new_best ...).
signal event_finished(def: EventDef, result: Dictionary)
signal event_failed(def: EventDef, reason: StringName)
## The line for the rider near a start ring ("" = none).
signal prompt_changed(text: String)

const GROUP := &"event_director"
const ABANDON_ACTION := &"event_abandon"
const ABANDON_HOLD_S := 0.6
const MARKER_SCAN_TICKS := 6
const PROMPT_RANGE := 30.0
const SNAP_RANGE := 160.0
## The bike may creep this far during the countdown before it is put back.
const HOLD_SLACK_M := 0.8
## A jump of the bike further than this in one tick is a teleport (reset to
## spawn, quick travel, bust): it ends a timed event.
const TELEPORT_M := 25.0
const FAR_START_M := 350.0
const AUX_PERIOD_S := 0.1

var map_id: StringName = &""
## The scene that owns the bike (MapSession, Testbed): reset_bike(xf) and,
## on streamed maps, teleport_ground(ground) are called on it when present.
var host: Node
var bike: Node3D
var scorer: Node
var rider_input: Node
## venue id -> VenueInfo as built in this map (invalid: no venue events).
var venue_provider := Callable()
## -> int, the rider's current heat level (invalid: no heat on this map).
var heat_provider := Callable()
## func() -> void: called before the director (or a tool) moves the bike by hand.
var teleport_notice := Callable()
var _teleport_watch: TeleportWatch
## Riding into a ring starts its event. Off: only start_event() does.
var auto_start := true
var enabled := true

var defs: Array[EventDef] = []
var run: EventRun
var active_def: EventDef
## The event that ran last (restart() uses it).
var last_def: EventDef
## The last finished run (as passed to event_finished); {} before one.
var last_result := {}
var world: EventWorld
var hud: EventHud
## False lifts the rider-level locks (tools and tests).
var locks_enabled := true
## Wall time spent in _physics_process (µs), for the perf test.
var stat_usec := 0
var stat_ticks := 0

var _world_parent: Node
var _hud_layer: Node
var _marker_pos := {}              ## event id -> Vector3
var _snapped := {}
var _course: EventCourse
var _armed := false
var _scan := 0
var _near: EventDef
var _near_locked := false
var _prev_pos := Vector3.ZERO
var _has_prev := false
var _hold_ground := Transform3D.IDENTITY
var _own_reset := 0
var _input_was := true
var _input_held := false
var _aux_t := 0.0
var _heat := 0
var _abandon_t := 0.0
var _grind: Node
var _pursuit: Node
## Accumulates stat_usec / stat_ticks (also switched on by the `--event-profile` user argument).
var profile := false


## Attaches a director to any riding scene. `opts`: scorer (StuntScorer),
## rider_input (RiderInput), world (Node3D the rings go under), hud_layer
## (CanvasLayer), venue_provider, heat_provider, pursuit (PursuitClient),
## teleport_notice.
## Returns the existing one when called twice.
static func attach(p_host: Node, p_map_id: StringName, p_bike: Node3D, opts: Dictionary = {}) -> EventDirector:
	if p_host == null or p_bike == null:
		return null
	var parent: Node = opts.get("parent", p_host)
	var existing := parent.get_node_or_null(^"EventDirector") as EventDirector
	if existing != null:
		return existing
	var d := EventDirector.new()
	d.name = "EventDirector"
	d.host = p_host
	d.map_id = p_map_id
	d.bike = p_bike
	d.scorer = opts.get("scorer")
	d.rider_input = opts.get("rider_input")
	d._world_parent = opts.get("world")
	d._hud_layer = opts.get("hud_layer")
	d.venue_provider = opts.get("venue_provider", Callable())
	d.heat_provider = opts.get("heat_provider", Callable())
	d._pursuit = opts.get("pursuit")
	d.teleport_notice = opts.get("teleport_notice", Callable())
	parent.add_child(d)
	return d


## The one call a map host makes. `gameplay` (MapGameplay, optional) supplies
## the scorer and the living world. Returns null on maps without events.
static func attach_to_session(session: MapSession, gameplay: Node = null) -> EventDirector:
	if session == null or session.bike == null or session.map_def == null:
		return null
	var id := session.map_def.id
	if EventCatalog.for_map(id).is_empty():
		return null
	var opts := {"rider_input": session.rider_input, "world": session.world, "parent": gameplay if gameplay != null else session}
	if gameplay != null:
		opts["scorer"] = gameplay.get(&"scorer")
		var living: Variant = gameplay.get(&"living")
		if living is Node:
			# Online, a deliberate jump of the bike is announced so the server's
			# sanity check does not count it (NetBikeSource.teleport_pending).
			opts["teleport_notice"] = func() -> void:
				if not is_instance_valid(living):
					return
				var client: Variant = (living as Node).get(&"client")
				var source: Variant = (client as Object).get(&"source") if client is Object and is_instance_valid(client) else null
				if source is Object and &"teleport_pending" in (source as Object):
					(source as Object).set(&"teleport_pending", true)
		if living is Node and (living as Node).get(&"pursuit") is Node:
			var pursuit: Node = (living as Node).get(&"pursuit")
			opts["pursuit"] = pursuit
			opts["heat_provider"] = func() -> int:
				return int(pursuit.call(&"get_pursuit_view").get(&"heat", 0)) if is_instance_valid(pursuit) else 0
	var venues: Variant = session.get(&"venues")
	if venues is Dictionary:
		opts["venue_provider"] = func(venue: StringName) -> VenueInfo:
			var v: Variant = (venues as Dictionary).get(venue)
			return (v as Dictionary).get("info") as VenueInfo if v is Dictionary else null
	elif session.get(&"info") is VenueInfo:
		opts["venue_provider"] = func(venue: StringName) -> VenueInfo:
			var info := session.get(&"info") as VenueInfo
			return info if info != null and info.id == venue else null
	return attach(session, id, session.bike, opts)


static func find(tree: SceneTree) -> EventDirector:
	return tree.get_first_node_in_group(GROUP) as EventDirector if tree != null else null


static func reason_text(reason: StringName) -> String:
	match reason:
		&"time_limit":
			return "Out of time"
		&"left_event":
			return "You left the event"
		&"busted":
			return "Busted"
		&"abandoned":
			return "Abandoned"
		&"restart":
			return "Restarting"
	return String(reason).replace("_", " ").capitalize()


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_PAUSABLE
	process_physics_priority = 60          # after the bike (and the venue timer) moved this tick
	add_to_group(GROUP)
	profile = profile or OS.get_cmdline_user_args().has("--event-profile")
	_register_action()
	world = EventWorld.new()
	(_world_parent if _world_parent != null else self).add_child(world)
	if _hud_layer == null:
		var layer := CanvasLayer.new()
		layer.name = "EventLayer"
		layer.layer = 2
		add_child(layer)
		_hud_layer = layer
	hud = EventHud.new()
	hud.name = "EventHud"
	_hud_layer.add_child(hud)
	hud.bind(self)
	if _pursuit != null and _pursuit.has_signal(&"busted"):
		_pursuit.connect(&"busted", func(_fine: int) -> void: abandon(&"busted"))
	if bike.has_signal(&"crashed"):
		bike.connect(&"crashed", func(_reason: int) -> void:
			if run != null:
				run.note_crash())
	refresh_events()


func _exit_tree() -> void:
	if run != null and run.is_active():
		run.fail(&"left_event")
	if is_instance_valid(world) and world.get_parent() != self:
		world.queue_free()
	if is_instance_valid(hud) and not is_ancestor_of(hud):
		hud.queue_free()


func _register_action() -> void:
	if InputMap.has_action(ABANDON_ACTION):
		return
	InputMap.add_action(ABANDON_ACTION)
	var key := InputEventKey.new()
	key.physical_keycode = KEY_BACKSPACE
	InputMap.action_add_event(ABANDON_ACTION, key)
	var pad := InputEventJoypadButton.new()
	pad.button_index = JOY_BUTTON_BACK
	InputMap.action_add_event(ABANDON_ACTION, pad)


# ================================================================== public ==

## Reads the catalog again and rebuilds the rings (after EventCatalog.register()).
func refresh_events() -> void:
	for d in defs:
		world.remove_marker(d.id)
	defs = []
	_marker_pos.clear()
	_snapped.clear()
	var level := RiderProgression.instance().level
	for d in EventCatalog.for_map(map_id):
		var p := _resolve_marker(d)
		if not p.is_finite():
			continue                     # its venue is not built on this map
		defs.append(d)
		_marker_pos[d.id] = p
		world.add_marker(d, p, level < d.min_level)
	_near = null
	_armed = false


## Events that can be started here (the map's events whose venue exists).
func events() -> Array[EventDef]:
	return defs


## World position of an event's start ring (Vector3.INF when unknown).
func marker_position(id: StringName) -> Vector3:
	return _marker_pos.get(id, Vector3.INF)


## Where the bike is put for the countdown: origin on the ground, -Z = forward.
func start_ground(def: EventDef) -> Transform3D:
	var layout := _layout(def)
	if layout != null:
		return layout.spawn
	var xf := Transform3D(Basis(Vector3.UP, deg_to_rad(def.start_yaw_deg)), def.start_position)
	xf.origin = _on_ground(xf.origin)
	return xf


func is_active() -> bool:
	return run != null and run.is_active()


func is_locked(def: EventDef) -> bool:
	return locks_enabled and RiderProgression.instance().level < def.min_level


## Starts an event now: the bike is moved to its start and the countdown runs.
## False when another event is running, the event is not on this map, its
## course cannot be built or the rider's level is too low.
func start_event(id: StringName) -> bool:
	if is_active() or bike == null:
		return false
	var def: EventDef = null
	for d in defs:
		if d.id == id:
			def = d
	if def == null or is_locked(def):
		return false
	var course := _build_course(def)
	if def.type == EventDef.Type.TIME_TRIAL and course.is_empty():
		return false
	_bind_sources()
	if scorer != null and scorer.has_method(&"bank_now"):
		scorer.call(&"bank_now")         # what was earned before the event is not part of it
		# A score event is a new session: every stunt starts fresh, so a score
		# does not depend on what was ridden on the way to the ring.
		var engine: Variant = scorer.get(&"engine")
		if not def.is_timed() and engine is Object and (engine as Object).has_method(&"reset"):
			(engine as Object).call(&"reset")
	var ground := start_ground(def)
	_hold_ground = ground
	_course = course
	active_def = def
	run = EventRun.new()
	run.countdown_tick.connect(_on_countdown)
	run.checkpoint.connect(_on_checkpoint)
	run.finished.connect(_on_finished)
	run.failed.connect(_on_failed)
	_hold_input(true)
	note_teleport()        # the hold's small corrections in the countdown are not teleports
	_place(ground)
	var mode := EventRecords.current_mode()
	EventRecords.note_start(def.id, mode)
	world.set_markers_visible(false)
	if def.type == EventDef.Type.TIME_TRIAL:
		world.show_gates(course, 0, def.type)
	elif def.type == EventDef.Type.DELIVERY and def.route.size() > 0:
		world.show_beacon(def.route[def.route.size() - 1], def.finish_radius)
	if def.type == EventDef.Type.STUNT_SESSION and def.foam_counts:
		_set_foam_scoring(true)
	_aux_t = 0.0
	_heat = 0
	_abandon_t = 0.0
	set_prompt("")
	run.begin(def, course, _tier(), EventRecords.best_splits(def.id, mode), ground.origin)
	event_started.emit(def)
	return true


## Back to the start of the running (or last) event.
func restart() -> bool:
	var def := active_def if active_def != null else last_def
	if def == null:
		return false
	if is_active():
		abandon(&"restart")
	return start_event(def.id)


## Ends the running event without a result.
func abandon(reason: StringName = &"abandoned") -> void:
	if is_active():
		run.fail(reason)


## Score events: stop now and keep the score. Timed events: same as abandon().
func finish_now() -> void:
	if not is_active():
		return
	if run.is_running() and run.is_score_event():
		_flush_scorer()
		run.finish_now()
	else:
		run.fail(&"abandoned")


## Where the rider has to go right now: next gate, drop-off, or the session's
## start. Vector3.INF with no event running.
func target_position() -> Vector3:
	if not is_active():
		return Vector3.INF
	if active_def.type == EventDef.Type.TIME_TRIAL and run.next_gate < _course.size():
		return _course.gate_pos[run.next_gate]
	return run.finish_pos


func target_distance() -> float:
	var t := target_position()
	if not t.is_finite() or bike == null:
		return 0.0
	var p := bike.global_position
	return Vector2(p.x - t.x, p.z - t.z).length()


func heat() -> int:
	return _heat


func abandon_hint() -> String:
	# The device in the player's hands, not "a pad is plugged in" (a keyboard
	# player with a controller on the desk was told to hold Back).
	if InputHub.is_kbm():
		return "hold Backspace"
	var mgr := InputHub.manager()
	var shapes: bool = int(mgr.get(&"device")) == 2
	var names: Dictionary = mgr.PAD_BUTTON_SHAPES if shapes else mgr.PAD_BUTTON_LETTERS
	return "hold %s" % str(names[JOY_BUTTON_BACK])


## Snapshot for a HUD or a map: {active, id, title, type, state, clock, value,
## gate, gates, lap, laps, time_left, score, pending, penalty_s, heat, target}.
func state() -> Dictionary:
	if run == null or active_def == null:
		return {"active": false}
	var gate := run.next_gate
	return {
		"active": run.is_active(), "id": active_def.id, "title": active_def.title, "type": active_def.type,
		"state": run.state, "clock": run.clock, "value": run.value(), "gate": gate, "gates": _course.size(),
		"lap": _course.gate_lap[gate] if gate < _course.size() else _course.laps, "laps": _course.laps,
		"time_left": run.time_left(), "score": run.score, "pending": run.pending, "penalty_s": run.penalty_s,
		"heat": _heat, "target": target_position(),
	}


func set_prompt(text: String) -> void:
	prompt_changed.emit(text)


# ================================================================= per tick ==

func _physics_process(dt: float) -> void:
	if bike == null or not is_instance_valid(bike):
		return
	var t0 := Time.get_ticks_usec() if profile else 0
	var pos := bike.global_position
	if not _has_prev:
		_prev_pos = pos
		_has_prev = true
	if run != null and run.is_active():
		_tick_run(dt, pos)
	elif enabled:
		_scan -= 1
		if _scan <= 0:
			_scan = MARKER_SCAN_TICKS
			_scan_markers(pos)
	_prev_pos = pos
	if profile:
		stat_usec += Time.get_ticks_usec() - t0
		stat_ticks += 1


func _tick_run(dt: float, pos: Vector3) -> void:
	var def := active_def
	var teleported := false
	if _own_reset > 0:
		_own_reset -= 1
		teleported = true
	elif pos.distance_squared_to(_prev_pos) > TELEPORT_M * TELEPORT_M:
		teleported = true
		if def.is_timed() and run.is_running():
			run.fail(&"left_event")
			return
	if run.state == EventRun.State.COUNTDOWN:
		if not teleported:
			var o := _hold_ground.origin
			var dx := pos.x - o.x
			var dz := pos.z - o.z
			if dx * dx + dz * dz > HOLD_SLACK_M * HOLD_SLACK_M:
				_place(_hold_ground)
		# brakes on until GO, whoever is feeding the bike (the rider input is off)
		bike.call(&"set_input", 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 0.0)
		run.tick(dt, pos, pos)
		if run != null and run.state == EventRun.State.RUNNING:
			_hold_input(false)
		return
	if _banks_at_end(def) and run.clock + dt >= def.duration_s:
		_flush_scorer()
	run.tick(dt, pos if teleported else _prev_pos, pos)
	if run == null or not run.is_running():
		return
	_aux_t -= dt
	if _aux_t <= 0.0:
		_aux_t += AUX_PERIOD_S
		_aux(def)
	if Input.is_action_pressed(ABANDON_ACTION):
		_abandon_t += dt
		if _abandon_t >= ABANDON_HOLD_S:
			_abandon_t = 0.0
			finish_now()
	else:
		_abandon_t = 0.0


## The 10 Hz part: things that are polled rather than signalled.
func _aux(def: EventDef) -> void:
	match def.type:
		EventDef.Type.DELIVERY:
			_heat = int(heat_provider.call()) if heat_provider.is_valid() else 0
			if _heat > 0:
				run.note_heat(_heat, AUX_PERIOD_S)
		EventDef.Type.STUNT_SESSION:
			if scorer != null:
				run.pending = float(scorer.call(&"get_state").get("pending_xp", 0.0))
		EventDef.Type.GRIND:
			run.pending = 0.0
			if def.grind_metric == EventDef.GRIND_COMBO:
				if scorer != null:
					run.pending = float(scorer.call(&"get_state").get("pending_xp", 0.0))
			elif _grind != null and is_instance_valid(_grind) and _grind.call(&"is_grinding"):
				var st: Dictionary = _grind.call(&"get_grind_state")
				if st.get("spot_id", &"") == def.spot_id:
					run.pending = float(st.get("distance_m", 0.0))


func _scan_markers(pos: Vector3) -> void:
	var best: EventDef = null
	var best_d2 := INF
	for d in defs:
		var p: Vector3 = _marker_pos[d.id]
		var dx := pos.x - p.x
		var dz := pos.z - p.z
		var d2 := dx * dx + dz * dz
		if d2 < best_d2:
			best_d2 = d2
			best = d
	if best == null:
		return
	if best_d2 < SNAP_RANGE * SNAP_RANGE and not _snapped.has(best.id):
		_snap_marker(best)
	if best_d2 > PROMPT_RANGE * PROMPT_RANGE:
		_armed = true
		if _near != null:
			_near = null
			set_prompt("")
		return
	var locked := is_locked(best)
	if best != _near or locked != _near_locked:
		_near = best
		_near_locked = locked
		set_prompt(_prompt_for(best, locked))
	var r := best.marker_radius
	if best_d2 > (r + 2.0) * (r + 2.0):
		_armed = true
	elif best_d2 <= r * r and _armed and auto_start and not locked \
			and absf(pos.y - (_marker_pos[best.id] as Vector3).y) < 5.0:
		_armed = false
		start_event(best.id)


func _prompt_for(def: EventDef, locked: bool) -> String:
	var line := "%s  -  %s" % [def.title.to_upper(), def.type_title()]
	if locked:
		return "%s\nReach rider level %d to enter" % [line, def.min_level]
	var rec := EventRecords.record(def.id)
	var best := float(rec.get("best", 0.0))
	var t := def.medal_targets(_tier())
	var second := "Best %s  %s" % [def.format_value(best), EventDef.MEDAL_NAMES[clampi(int(rec.get("medal", 0)), 0, 3)]] if best > 0.0 else "No result yet"
	if t.size() >= 3:
		second += "     Gold %s  Silver %s  Bronze %s" % [def.format_value(t[0]), def.format_value(t[1]), def.format_value(t[2])]
	return "%s\n%s\nRide into the ring to start" % [line, second]


# ================================================================ run hooks ==

func _on_countdown(number: int) -> void:
	event_countdown.emit(number)


func _on_checkpoint(index: int, total: int, time: float, delta_best: float) -> void:
	world.show_gates(_course, index + 1, active_def.type)
	event_checkpoint.emit(index, total, time, delta_best)


func _on_finished(result: Dictionary) -> void:
	var def := active_def
	last_result = EventRecords.commit(def, result)
	_end_run()
	event_finished.emit(def, last_result)


func _on_failed(reason: StringName) -> void:
	var def := active_def
	_end_run()
	event_failed.emit(def, reason)


func _end_run() -> void:
	_hold_input(false)
	world.hide_gates()
	world.hide_beacon()
	world.set_markers_visible(true)
	_set_foam_scoring(false)
	_armed = false
	_near = null
	_heat = 0
	last_def = active_def
	active_def = null


func _on_combo_banked(_cash: int, xp: int, _multiplier: float) -> void:
	if run != null:
		run.add_score(float(xp))


func _on_grind_scored(spot: Variant = &"", _distance: Variant = 0.0, combo_xp: Variant = 0) -> void:
	if run != null:
		run.note_grind_combo(StringName(str(spot)), float(combo_xp))


func _on_grind_ended(state: Dictionary, _reason: StringName) -> void:
	if run != null:
		run.note_grind(StringName(str(state.get("spot_id", ""))), float(state.get("distance_m", 0.0)))


## Stunt session or combo grind at the bell: what is in the pot is banked if the bike is in
## a state to bank (StuntScorer.bank_now refuses during a crash).
func _flush_scorer() -> void:
	if scorer != null and active_def != null and _banks_at_end(active_def) and scorer.has_method(&"bank_now"):
		scorer.call(&"bank_now")


## Events whose value is banked combo XP: stunt sessions and combo grinds.
static func _banks_at_end(def: EventDef) -> bool:
	return def.type == EventDef.Type.STUNT_SESSION \
			or (def.type == EventDef.Type.GRIND and def.grind_metric == EventDef.GRIND_COMBO)


# ================================================================== helpers ==

func _bind_sources() -> void:
	if scorer == null or not is_instance_valid(scorer):
		scorer = get_tree().get_first_node_in_group(&"stunt_scorer")
	if scorer != null:
		if scorer.has_signal(&"combo_banked") and not scorer.is_connected(&"combo_banked", _on_combo_banked):
			scorer.connect(&"combo_banked", _on_combo_banked)
		if scorer.has_signal(&"grind_scored") and not scorer.is_connected(&"grind_scored", _on_grind_scored):
			scorer.connect(&"grind_scored", _on_grind_scored)
	if _grind == null or not is_instance_valid(_grind):
		_grind = bike.get_node_or_null(^"GrindController")
		if _grind == null:
			_grind = get_tree().get_first_node_in_group(&"grind_controller")
	if _grind != null and _grind.has_signal(&"grind_ended") and not _grind.is_connected(&"grind_ended", _on_grind_ended):
		_grind.connect(&"grind_ended", _on_grind_ended)


func _tier() -> int:
	if scorer != null and is_instance_valid(scorer) and scorer.has_method(&"get_bike_tier"):
		return clampi(int(scorer.call(&"get_bike_tier")), 1, 4)
	if bike != null and &"preset" in bike:
		return clampi(int(bike.get(&"preset")) + 1, 1, 4)
	return 2


func _layout(def: EventDef) -> VenueInfo.Layout:
	if def.venue_id == &"" or not venue_provider.is_valid():
		return null
	var info := venue_provider.call(def.venue_id) as VenueInfo
	return info.layout(def.layout_id) if info != null else null


func _resolve_marker(def: EventDef) -> Vector3:
	if def.venue_id == &"":
		return def.marker_position
	var layout := _layout(def)
	if layout == null:
		return Vector3.INF
	if def.marker_from_spawn != Vector3.ZERO or def.marker_position == Vector3.ZERO:
		return layout.spawn * def.marker_from_spawn
	return def.marker_position


func _build_course(def: EventDef) -> EventCourse:
	if def.type != EventDef.Type.TIME_TRIAL:
		return EventCourse.new()
	var layout := _layout(def)
	if layout != null:
		return EventCourse.from_layout(layout, def.laps)
	return EventCourse.from_route(def.route, def.checkpoint_spacing, def.gate_width, def.laps)


## The ground under `pos` (which already is near it): a short ray, so a roof
## or a bridge above is never taken.
func _on_ground(pos: Vector3) -> Vector3:
	if bike == null or not bike.is_inside_tree():
		return pos
	var space := bike.get_world_3d().direct_space_state
	if space == null:
		return pos
	var query := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * 3.0, pos + Vector3.DOWN * 12.0, 1)
	var hit := space.intersect_ray(query)
	return hit.position if not hit.is_empty() else pos


func _snap_marker(def: EventDef) -> void:
	var p: Vector3 = _marker_pos[def.id]
	var g := _on_ground(p)
	if g != p:
		_snapped[def.id] = true          # only once the streamed ground is really there
		_marker_pos[def.id] = g
		world.move_marker(def.id, g)


func _com_height() -> float:
	if bike != null and bike.has_method(&"get_spec"):
		var spec: Dictionary = bike.call(&"get_spec")
		var geo: Variant = spec.get("geo")
		if geo is Dictionary:
			return float((geo as Dictionary).get("com_height", 0.6))
	return 0.6


## Puts the bike on `ground` (origin on the ground, -Z = forward), stopped.
## Call right before moving the bike other than by riding. Online, the jump
## has to reach the server flagged as a teleport, in the very record that first
## shows the new position: the client flags jumps of more than 8 m by itself,
## the server objects from 6 m, and a flag that arrives a record early or late
## is a violation too. So a watcher that runs ahead of the net client in the
## physics tick raises the flag on the tick the bike has actually moved.
func note_teleport() -> void:
	if not teleport_notice.is_valid() or bike == null:
		return
	if _teleport_watch == null:
		_teleport_watch = TeleportWatch.new()
		_teleport_watch.name = "TeleportWatch"
		_teleport_watch.process_physics_priority = -1000
		add_child(_teleport_watch)
	_teleport_watch.arm(bike, teleport_notice)


class TeleportWatch:
	extends Node
	const TICKS := 12
	const MOVED_M := 1.5

	var _bike: Node3D
	var _notice := Callable()
	var _from := Vector3.ZERO
	var _left := 0

	func _ready() -> void:
		set_physics_process(_left > 0)

	func arm(p_bike: Node3D, notice: Callable) -> void:
		_bike = p_bike
		_notice = notice
		_from = p_bike.global_position
		_left = TICKS
		set_physics_process(true)

	func _physics_process(_dt: float) -> void:
		_left -= 1
		if not is_instance_valid(_bike) or _left <= 0:
			set_physics_process(false)
			return
		if _bike.global_position.distance_to(_from) > MOVED_M:
			if _notice.is_valid():
				_notice.call()
			set_physics_process(false)


func _place(ground: Transform3D) -> void:
	_own_reset = 4
	var far := bike.global_position.distance_to(ground.origin) > FAR_START_M
	if far and host != null and host.has_method(&"teleport_ground"):
		host.call(&"teleport_ground", ground)     # streamed map: loads the block first
		return
	var body := ground
	body.origin.y += _com_height() + 0.03
	if host != null and host.has_method(&"reset_bike"):
		host.call(&"reset_bike", body)
	elif bike.has_method(&"reset_bike"):
		bike.call(&"reset_bike", body)
	else:
		bike.global_transform = body


func _hold_input(hold: bool) -> void:
	if hold == _input_held:
		return
	_input_held = hold
	if rider_input != null and is_instance_valid(rider_input) and &"enabled" in rider_input:
		if hold:
			_input_was = bool(rider_input.get(&"enabled"))
			rider_input.set(&"enabled", false)
		else:
			rider_input.set(&"enabled", _input_was)
	if hold and bike != null and bike.has_method(&"set_input"):
		bike.call(&"set_input", 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)


func _set_foam_scoring(on: bool) -> void:
	if not is_inside_tree():
		return
	for node in get_tree().get_nodes_in_group(&"foam_pit"):
		node.set_meta(&"scores", on)

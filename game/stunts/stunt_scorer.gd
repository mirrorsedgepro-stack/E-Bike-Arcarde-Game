class_name StuntScorer
extends Node
## Combo economy on top of StuntDetector. Group `stunt_scorer`.
##
## Finished stunts are priced by StuntScoringEngine from the catalog
## (res://data/stunts) and pile up in an unbanked pot of XP and cash. The pot
## banks (Wallet.deposit + RiderProgression.add_xp) when the combo's grace
## window runs out while the bike is riding normally. A crash, a bail or a
## bust forfeits the pot. Stunts done in the air are held until their landing
## is judged: the verdict is their landing multiplier.
##
## Finds `player_bike` / `player_rider` by group, both duck-typed and optional;
## reads police heat from the node in group `pursuit_client` and the bike's
## tier from the garage roster.

## `points` is the stunt's XP before the combo multiplier. `detail` holds the
## detector's measurements plus "stunt" (catalog id), "xp", "cash" and
## "breakdown" (every multiplier, see StuntScoringEngine).
signal stunt_scored(id: StringName, points: int, detail: Dictionary)
## `score` is the banked XP, `multiplier` the combo multiplier.
signal combo_banked(cash: int, score: int, multiplier: float)   # -> Wallet.deposit
signal combo_lost(score: int, reason: StringName)               # crash / bail / busted
## Extras (not in the Phase 2 contract):
signal combo_started
signal landing_judged(quality: int, detail: Dictionary)         # StuntDetector.Landing; detail.grade
signal bonus_added(id: StringName, cash: int)
## Right after combo_banked: StuntScoringEngine.bank() summary (stunt_ids,
## duration, mode_tag, xp, cash, entries ...) - what the net client submits.
signal combo_summary(summary: Dictionary)
## A held air stunt did not meet its requirement once the flight was over.
signal stunt_rejected(id: StringName, reason: StringName)
## One per grind of a banked combo, emitted right after combo_banked: the
## grind's spot (&"" if the rail is unnamed), its length and the XP the combo
## that contained it banked. For spot records (game/grind). A grind in a
## forfeited combo emits nothing. `get_last_grinds()` has the full details.
signal grind_scored(spot_id: StringName, distance_m: float, combo_xp: int)

const GROUP := &"stunt_scorer"
const STATS_SECTION := "stats"
const WET_ASPHALT := 1                 # ebike::Surface::WetAsphalt
const WET_MEMORY := 0.5                # s a stunt may start after leaving the wet
# Nothing counts from the moment the bike is put somewhere (reset, respawn,
# map or event start, a frozen or held body, the scorer itself switched off
# for a while) until it has stood or rolled on the ground for VOID_SETTLE s (or is on a rail).
const VOID_SETTLE := 0.35
const VOID_JUMP_SLACK := 1.0           # m off the ballistic path in one tick = it was moved
const VOID_STALL_SPEED := 0.3          # m/s: "in the air" but slower than this ...
const VOID_STALL_TICKS := 6            # ... for this many ticks = held, not flying (an apex takes 4)

## Write the save file whenever a combo is banked.
@export var autosave_on_bank := true
## Award banked XP to RiderProgression.instance().
@export var award_progression := true
## Phase 3 pursuit hold: while true the pot keeps growing and nothing banks
## on its own (bank_now() still does).
var banking_blocked := false
## The rider's handling mode, &"realistic" or &"arcade" (HandlingMode.IDS).
## HandlingControl writes it whenever the mode changes; scoring rules that
## depend on the mode read it here.
var handling_mode: StringName = &"realistic"
## Risk context. -1 / unset = read the `pursuit_client` node; set them to
## drive the risk multiplier yourself (tests, a server-side scorer).
var heat_override := -1
var police_los_override := -1          # -1 auto, 0 no, 1 yes
## Rain: every surface counts as wet (a weather system sets this).
var rain := false
## 1..4 to force the bike class, 0 = from the garage roster.
var bike_tier_override := 0

var detector := StuntDetector.new()
var catalog: StuntCatalog
var engine: StuntScoringEngine

var _bike: Node3D
var _rider: Node
var _pursuit: Node
var _bike_has_velocity := false
var _bike_has_throttle := false
var _bike_has_brakes := false
var _prev_pos := Vector3.ZERO
var _prev_vel := Vector3.ZERO
var _has_prev_pos := false
var _bike_has_freeze := false
var _bike_has_resets := false
var _bike_resets := -1
var _last_tick := -1                   # Engine physics frame of the last _physics_process
var _stall_ticks := 0
var _void_left := VOID_SETTLE          # > 0: nothing counts (see VOID_SETTLE)
var _no_trick := {}
var _no_save_stats := {}
var _no_grind := {}
var _grind_source: Object               # the bike or its grind controller (get_grind_state)
var _grind_lookup_at := -1.0
var _combo_grinds: Array[Dictionary] = []   # detector.grind_ended details of the open combo
var _last_grinds: Array[Dictionary] = []
var _last_wet_time := -100.0

var _combo_active := false
var _time_left := 0.0
var _combo_begin := 0.0               # detector.time when the first stunt of the combo started
var _last_banked := 0
var _last_banked_xp := 0
var _last_summary := {}
var _last_grade: StringName = &""
var _stable := true                    # both wheels down, not crashed
var _is_crashed := false
var _flight: Array = []                # [event id, detail] held until the landing verdict
# M_style: seconds x (multiplier - 1) collected while a wheelie stance is held
# during a balance stunt; spent by the stunt that ends next.
var _rider_has_stance := false
var _style_bonus := 0.0
var _style_seconds := 0.0
var _style_id: StringName = &""
var _style_live := 1.0

var _active: Array[StringName] = []
var _state := {
	"combo_score": 0, "multiplier": 1.0, "combo_time_left": 0.0,
	"active": _active, "last_banked": 0,
	# additions
	"combo_active": false, "bonus_cash": 0, "combo_grace": 2.5, "pending_cash": 0, "stunt_count": 0,
	"pending_xp": 0, "freshness": 1.0, "mode_tag": "[SIM]", "distinct": 0, "flow": 0,
	"last_banked_xp": 0, "held": 0, "style": 1.0, "style_id": &"",
}


func _init() -> void:
	add_to_group(GROUP)
	# Never count the grace window down (and bank) while the game is paused,
	# even under a parent that processes always.
	process_mode = Node.PROCESS_MODE_PAUSABLE
	catalog = StuntCatalog.shared()
	engine = StuntScoringEngine.new(catalog)
	catalog.configure_detector(detector)


func _ready() -> void:
	detector.grind_ended.connect(func(detail: Dictionary) -> void:
		if _combo_active:
			_combo_grinds.append(detail))
	detector.stunt_ended.connect(_on_stunt_ended)
	detector.stunt_failed.connect(_on_stunt_failed)
	detector.landed.connect(_on_landed)
	detector.crashed.connect(_on_crashed)
	detector.bailed.connect(_on_bailed)


func _physics_process(delta: float) -> void:
	_bind_nodes()
	if _bike != null:
		var tel: Dictionary = _bike.get_telemetry()
		var xf := _bike.global_transform
		var vel: Vector3
		if _bike_has_velocity:
			vel = _bike.linear_velocity
		else:
			vel = (xf.origin - _prev_pos) / delta if _has_prev_pos else Vector3.ZERO
		var front: bool = tel.get("front_grounded", true)
		var rear: bool = tel.get("rear_grounded", true)
		_is_crashed = tel.get("crashed", false)
		detector.grind = _read_grind()
		_watch_for_placement(xf.origin, vel, front, rear, delta)
		_prev_pos = xf.origin
		_prev_vel = vel
		_has_prev_pos = true
		var trick: Dictionary = _rider.get_trick_state() if _rider != null else _no_trick
		var throttle: float = _bike.throttle if _bike_has_throttle else -1.0
		if _bike_has_brakes:
			detector.rear_brake = _bike.rear_brake
			detector.front_brake = _bike.front_brake
		_stable = not _is_crashed and front and rear
		if (rear and int(tel.get("rear_surface", 0)) == WET_ASPHALT) \
				or (front and not rear and int(tel.get("front_surface", 0)) == WET_ASPHALT):
			_last_wet_time = detector.time
		detector.update(tel, xf.basis, xf.origin, vel, trick, delta, throttle)
	detector.get_active(_active)
	if _rider_has_stance or _style_bonus > 0.0:
		_update_style(delta)

	# A trick in a hop too short to be a flight never gets a landing verdict.
	if not _flight.is_empty() and not detector.landing_pending and not detector.in_flight():
		_resolve_flight(&"clean", 0.0)

	if _combo_active:
		if detector.is_busy():
			_time_left = catalog.tuning.combo_grace
		else:
			_time_left = maxf(_time_left - delta, 0.0)
			if _time_left <= 0.0 and _stable and not banking_blocked:
				bank_now()


# ------------------------------------------------------------- public API ---

## Contract state. The same Dictionary (and `active` Array) is reused on every
## call: read it, do not keep or modify it.
##   combo_score   unbanked XP before the combo multiplier
##   pending_xp / pending_cash   what banking right now would pay
##   freshness     value of the next performance of the stunt in progress
##                 (or of the last one scored), 1.0 = fresh
func get_state() -> Dictionary:
	var m := get_multiplier()
	_state["combo_score"] = roundi(engine.pot_base_xp())
	_state["multiplier"] = m
	_state["combo_time_left"] = _time_left if _combo_active else 0.0
	_state["last_banked"] = _last_banked
	_state["combo_active"] = _combo_active
	_state["bonus_cash"] = engine.bonus_cash
	_state["combo_grace"] = catalog.tuning.combo_grace
	_state["pending_cash"] = roundi(engine.pot_cash())
	_state["stunt_count"] = engine.stunt_count()
	_state["pending_xp"] = roundi(engine.pot_xp())
	_state["freshness"] = _headline_freshness()
	_state["mode_tag"] = catalog.tuning.mode_tag(handling_mode)
	_state["distinct"] = engine.distinct_count()
	_state["flow"] = engine.flow_transitions()
	_state["last_banked_xp"] = _last_banked_xp
	_state["held"] = _flight.size()
	_state["style"] = _style_live
	_state["style_id"] = _style_id if _style_live > 1.0 else &""
	return _state


## The combo multiplier (M_combo) of the unbanked pot.
func get_multiplier() -> float:
	return engine.combo_multiplier()


func is_combo_active() -> bool:
	return _combo_active


## Adds cash (not XP: it is not multiplied) to the unbanked pot, e.g. a
## time-trial purse or a pursuit-escape reward. It banks or is forfeited with
## the rest of the combo and restarts the grace window.
func add_unbanked_bonus(id: StringName, cash: int) -> void:
	if cash <= 0:
		return
	engine.add_bonus(id, 0.0, cash)
	_touch_combo()
	bonus_added.emit(id, cash)


## Banks the pot immediately (finish line, pursuit escape). `payout_multiplier`
## scales the stunt part of the cash (escape bonus). Ignores banking_blocked
## but not a crash. Returns the cash deposited.
func bank_now(payout_multiplier: float = 1.0) -> int:
	if not _combo_active or _is_crashed:
		return 0
	_refresh_context()
	var finisher_due := engine.finisher_due()
	var summary := engine.bank(payout_multiplier, maxf(detector.time - _combo_begin, 0.0))
	var cash: int = summary.cash
	var xp: int = summary.xp
	var m: float = summary.multiplier
	if finisher_due and not (summary.finisher as Dictionary).is_empty():
		var f: Dictionary = summary.finisher
		stunt_scored.emit(StuntTable.COMBO_FINISHER, roundi(float(f.xp) / m), {
			"stunt": StuntTable.COMBO_FINISHER, "xp": f.xp, "cash": f.cash, "breakdown": f,
			"categories": summary.categories,
		})
		_count_stunt(StuntTable.COMBO_FINISHER)
	_end_combo()
	_last_banked = cash
	_last_banked_xp = xp
	_last_summary = summary
	var wallet := get_node_or_null(^"/root/Wallet")
	if wallet != null and cash > 0:
		wallet.deposit(cash, "combo")
	if award_progression and xp > 0:
		RiderProgression.instance().add_xp(xp, summary.by_discipline,
				int(summary.bike_tier) == catalog.tuning.flagship_tier)
	var stats := _stats()
	_stat_max(stats, "best_combo_score", xp)
	_stat_max(stats, "best_combo_cash", cash)
	_stat_max(stats, "best_multiplier", m)
	stats["combos_banked"] = int(stats.get("combos_banked", 0)) + 1
	stats["stunt_cash_total"] = int(stats.get("stunt_cash_total", 0)) + cash
	stats["stunt_xp_total"] = int(stats.get("stunt_xp_total", 0)) + xp
	_mark_dirty(autosave_on_bank)
	_last_grinds = _combo_grinds
	_combo_grinds = []
	combo_banked.emit(cash, xp, m)
	combo_summary.emit(summary)
	for g in _last_grinds:
		grind_scored.emit(g.get("spot_id", &""), float(g.get("distance", 0.0)), xp)
	return cash


## Throws the unbanked pot away (crash, bail, busted). Returns the lost XP.
func forfeit(reason: StringName = &"forfeit") -> int:
	_flight.clear()
	_combo_grinds.clear()
	if not _combo_active:
		return 0
	var lost: int = engine.bail().xp
	_end_combo()
	var stats := _stats()
	stats["combos_lost"] = int(stats.get("combos_lost", 0)) + 1
	_mark_dirty(false)
	combo_lost.emit(lost, reason)
	return lost


## The bike was just put somewhere (or is being held): whatever it is doing
## is not a stunt. Drops every stunt in progress and every air stunt waiting
## for its landing, without events, and keeps the detector off until the bike
## has been on the ground for VOID_SETTLE seconds. The pot already earned is
## kept. The scorer calls this itself for reset_bike(), teleports, a frozen
## body and its own pauses; call it for anything it cannot see.
func void_stunts() -> void:
	_void_left = VOID_SETTLE
	_stall_ticks = 0
	_flight.clear()
	detector.suspended = true
	detector.reset()


## True while nothing the bike does counts (see void_stunts()).
func is_voided() -> bool:
	return _void_left > 0.0


func _watch_for_placement(pos: Vector3, vel: Vector3, front: bool, rear: bool, delta: float) -> void:
	var tick := Engine.get_physics_frames()
	# (after a pause the bike is where it was; after the scorer alone was
	# switched off it is not)
	var gap := _last_tick >= 0 and tick - _last_tick > 1
	_last_tick = tick
	var moved := gap and _has_prev_pos and pos.distance_to(_prev_pos) > VOID_JUMP_SLACK
	var frozen: bool = _bike_has_freeze and _bike.freeze
	if _bike_has_resets:
		var n: int = _bike.get_reset_count()
		if n != _bike_resets:
			_bike_resets = n
			moved = true
	if _has_prev_pos and not moved and not gap:
		var s := maxf(_prev_vel.length(), vel.length())
		moved = pos.distance_to(_prev_pos + _prev_vel * delta) > 0.5 * s * delta + VOID_JUMP_SLACK
	# "In the air" without moving: held in place (a real flight is this slow
	# only at the top, for a few ticks).
	var grinding: bool = not detector.grind.is_empty() and detector.grind.get("grinding", false)
	if not front and not rear and not grinding and not _is_crashed and vel.length_squared() < VOID_STALL_SPEED * VOID_STALL_SPEED:
		_stall_ticks += 1
	else:
		_stall_ticks = 0
	if moved or frozen or _stall_ticks >= VOID_STALL_TICKS:
		void_stunts()
	elif _void_left > 0.0 and (front or rear or grinding):
		# (pegs on a rail are no phantom: a grind counts from its first tick)
		_void_left = 0.0 if grinding else _void_left - delta
		if _void_left <= 0.0:
			detector.suspended = false


## Foam pit hook: the bike was caught in the air. With `pay` the flight is
## closed like a landing graded `grade` (StuntDetector.soft_catch(): its air,
## flips and spins go into the pot at that landing multiplier); without it the
## flight and every air stunt held for the landing verdict are dropped, no
## event, nothing paid. An unbanked pot from before the jump is kept either
## way. Returns the number of stunts that went into the pot.
func catch_flight(pay: bool = false, grade: StringName = &"sketchy") -> int:
	if not pay:
		detector.reset()
		_flight.clear()
		return 0
	var air: Dictionary = detector.soft_catch()
	if air.is_empty():
		_flight.clear()
		return 0
	var before := engine.stunt_count()
	_resolve_flight(grade, float(air.get("air_time", 0.0)))
	_last_grade = grade
	return engine.stunt_count() - before


## Traffic hook, forwarded to the detector: a pass closer than 1.2 m above
## 40 km/h adds the near-miss bonus XP to the pot.
func report_near_miss(speed: float, distance: float) -> bool:
	return detector.report_near_miss(speed, distance)


## Lifetime stats Dictionary (SaveGame section "stats"; empty without SaveGame).
func get_stats() -> Dictionary:
	return _stats()


## Summary of the last banked combo (see StuntScoringEngine.bank()), {} before
## the first one.
func get_last_summary() -> Dictionary:
	return _last_summary


## Grade of the last judged landing: &"stomped", &"clean", &"sketchy",
## &"crash" (&"" before the first).
func get_last_landing_grade() -> StringName:
	return _last_grade


## 1..4: the class of the bike being ridden (M_bike).
func get_bike_tier() -> int:
	if bike_tier_override > 0:
		return bike_tier_override
	var id: StringName = &""
	if _bike != null and _bike.has_meta(&"garage_bike_id"):
		id = StringName(str(_bike.get_meta(&"garage_bike_id")))
	else:
		var garage := get_tree().get_first_node_in_group(&"garage") if is_inside_tree() else null
		if garage != null and garage.has_method(&"get_active_bike_id"):
			id = garage.call(&"get_active_bike_id")
	if id != &"":
		for row: Dictionary in BikeData.BIKES:
			if row.id == id:
				return int(row.tier)
	return 2


## The grinds of the last banked combo (StuntDetector.grind_ended details:
## spot_id, rail_id, material, kind, distance, duration, transfers, ...).
func get_last_grinds() -> Array[Dictionary]:
	return _last_grinds


# -------------------------------------------------------------- internals ---

## The grind controller's state: the bike itself or a node of group
## "grind_controller" under it that has get_grind_state(). None = not grinding.
func _read_grind() -> Dictionary:
	if not is_instance_valid(_grind_source):
		_grind_source = null
		if detector.time < _grind_lookup_at:
			return _no_grind
		_grind_lookup_at = detector.time + 1.0
		if _bike.has_method(&"get_grind_state"):
			_grind_source = _bike
		else:
			for node in get_tree().get_nodes_in_group(&"grind_controller"):
				if node.has_method(&"get_grind_state") and (_bike.is_ancestor_of(node) or get_tree().get_node_count_in_group(&"grind_controller") == 1):
					_grind_source = node
					break
		if _grind_source == null:
			return _no_grind
	var state: Variant = _grind_source.call(&"get_grind_state")
	return state if state is Dictionary else _no_grind


func _bind_nodes() -> void:
	if not is_instance_valid(_bike):
		_bike = null
		var node := get_tree().get_first_node_in_group(&"player_bike")
		if node is Node3D and node.has_method(&"get_telemetry"):
			_bike = node
			_bike_has_velocity = &"linear_velocity" in node
			_bike_has_throttle = &"throttle" in node
			_bike_has_brakes = &"rear_brake" in node and &"front_brake" in node
			_has_prev_pos = false
			_bike_has_freeze = &"freeze" in node
			_bike_has_resets = node.has_method(&"get_reset_count")
			_bike_resets = -1
			void_stunts()
			detector.rear_brake = -1.0
			detector.front_brake = -1.0
			detector.reset()
			_flight.clear()
			_grind_source = null
			_grind_lookup_at = -1.0
	if not is_instance_valid(_rider):
		_rider = null
		var node := get_tree().get_first_node_in_group(&"player_rider")
		if node != null and node.has_method(&"get_trick_state"):
			_rider = node
			_rider_has_stance = node.has_method(&"get_stance_state")
			if node.has_signal(&"bailed"):
				node.connect(&"bailed", _on_bailed)


## Mode, bike class and police heat as they are right now.
func _refresh_context() -> void:
	engine.mode = handling_mode
	engine.bike_tier = get_bike_tier()
	var heat := 0
	var los := false
	if heat_override >= 0 or police_los_override >= 0:
		heat = maxi(heat_override, 0)
		los = police_los_override > 0
	else:
		if not is_instance_valid(_pursuit):
			_pursuit = null
			var node := get_tree().get_first_node_in_group(&"pursuit_client") if is_inside_tree() else null
			if node != null and node.has_method(&"get_pursuit_view"):
				_pursuit = node
		if _pursuit != null:
			var view: Dictionary = _pursuit.call(&"get_pursuit_view")
			heat = int(view.get(&"heat", 0))
			los = bool(view.get(&"seen", false))
	engine.heat = heat
	engine.police_los = los


func _on_stunt_ended(id: StringName, detail: Dictionary) -> void:
	_record_stats(id, detail)
	if id == StuntTable.NEAR_MISS:
		var t := catalog.tuning
		engine.add_bonus(id, t.near_miss_bonus_xp, roundi(t.near_miss_bonus_cash))
		_touch_combo()
		detail["xp"] = t.near_miss_bonus_xp
		detail["cash"] = t.near_miss_bonus_cash
		_count_stunt(id)
		stunt_scored.emit(id, roundi(t.near_miss_bonus_xp), detail)
		return
	if id == StuntTable.SPIN and detail.get("full_360", false):
		return   # paid as the 360
	var def := catalog.def_for_event(id)
	if def == null:
		return   # measured for the stats only (scrape)
	if def.domain() == StuntDefinition.DOMAIN_AIR:
		if detail.get("in_wheelie", false):
			stunt_rejected.emit(id, &"not_airborne")
			return
		_flight.append([id, detail])
		return
	_commit(id, def, detail, &"clean")


func _on_stunt_failed(id: StringName, _reason: StringName) -> void:
	# A flight that ended in a bail takes its held stunts with it.
	if id == StuntTable.AIR:
		_flight.clear()


func _on_landed(quality: int, detail: Dictionary) -> void:
	var grade: StringName = detail.get("grade", &"clean" if quality == StuntDetector.Landing.CLEAN else &"sketchy")
	if quality == StuntDetector.Landing.CRASH:
		grade = &"crash"
		_flight.clear()
	else:
		_resolve_flight(grade, detail.get("air_time", 0.0))
		var stats := _stats()
		if quality == StuntDetector.Landing.CLEAN:
			stats["clean_landings"] = int(stats.get("clean_landings", 0)) + 1
		if grade == &"stomped":
			stats["stomped_landings"] = int(stats.get("stomped_landings", 0)) + 1
	_last_grade = grade
	landing_judged.emit(quality, detail)


## The flight is over: every held stunt that met its air-time requirement is
## scored with the landing's multiplier.
func _resolve_flight(grade: StringName, air_time: float) -> void:
	if _flight.is_empty():
		return
	var held := _flight
	_flight = []
	for item: Array in held:
		var id: StringName = item[0]
		var detail: Dictionary = item[1]
		var def := catalog.def_for_event(id)
		if def == null:
			continue
		var need := def.param("min_air_s", 0.0)
		if need > 0.0 and air_time < need:
			stunt_rejected.emit(id, &"air_too_short")
			continue
		_commit(id, def, detail, grade)


func _commit(id: StringName, def: StuntDefinition, detail: Dictionary, grade: StringName) -> void:
	var units := 1.0
	var duration: float = detail.get("duration", detail.get("air_time", 0.0))
	if def.per_second:
		units = detail.get("paid_time", duration)
	else:
		units = maxf(float(detail.get("count", 1)), 1.0)
	_refresh_context()
	var wet := rain or _last_wet_time >= detector.time - duration - WET_MEMORY
	# M_style: the time-weighted stance multiplier over the paid seconds.
	var style := 1.0
	if _style_bonus > 0.0 and def.per_second and def.category == catalog.tuning.style_category and units > 0.0:
		style = 1.0 + minf(_style_bonus / units, catalog.tuning.style_multiplier_max() - 1.0)
		detail["style"] = style
		detail["style_id"] = _style_id
		detail["style_seconds"] = _style_seconds
		_style_bonus = 0.0
		_style_seconds = 0.0
	var b := engine.add_stunt(id, units, grade, wet, style)
	if b.is_empty():
		return
	_touch_combo(duration)
	detail["stunt"] = def.id
	detail["xp"] = b.xp
	detail["cash"] = b.cash
	detail["breakdown"] = b
	_count_stunt(id)
	stunt_scored.emit(id, roundi(b.xp), detail)


## Collects M_style while the rider holds a wheelie stance during a per-second
## balance stunt (wheelie, manual, 12 o'clock). Nothing in progress = nothing kept.
func _update_style(delta: float) -> void:
	_style_live = 1.0
	var t := catalog.tuning
	var riding := false
	for id in _active:
		var def := catalog.def_for_event(id)
		if def != null and def.per_second and def.category == t.style_category:
			riding = true
			break
	if not riding:
		_style_bonus = 0.0
		_style_seconds = 0.0
		return
	if not is_instance_valid(_rider) or not _rider_has_stance:
		return
	var st: Dictionary = _rider.call(&"get_stance_state")
	var stance: StringName = st.get(&"id", &"")
	if stance == &"" or int(st.get(&"phase", 0)) != 2 or float(st.get(&"hold_time", 0.0)) < t.style_min_hold_s:
		return
	var m := t.style_multiplier(stance)
	if m <= 1.0:
		return
	_style_live = m
	_style_id = stance
	_style_bonus += delta * (m - 1.0)
	_style_seconds += delta


func _on_crashed(reason: int) -> void:
	forfeit(&"bail" if reason == StuntDetector.CRASH_TRICK_BAIL else &"crash")


func _on_bailed(reason: StringName = &"") -> void:
	forfeit(&"crash" if reason == &"crash" else &"bail")


## `stunt_duration`: how long ago the stunt that (re)starts the window began.
func _touch_combo(stunt_duration: float = 0.0) -> void:
	_time_left = catalog.tuning.combo_grace
	if not _combo_active:
		_combo_active = true
		_combo_begin = detector.time - stunt_duration
		combo_started.emit()
	else:
		_combo_begin = minf(_combo_begin, detector.time - stunt_duration)


func _end_combo() -> void:
	_combo_active = false
	_time_left = 0.0


## Freshness the HUD shows: of the stunt in progress, else of the last scored.
func _headline_freshness() -> float:
	for id in _active:
		var def := catalog.def_for_event(id)
		if def != null and def.counts_for_combo:
			return engine.freshness_of(def.id)
	if not engine.entries.is_empty():
		return float(engine.entries[-1].freshness)
	return 1.0


func _stats() -> Dictionary:
	var save := get_node_or_null(^"/root/SaveGame")
	if save == null:
		return _no_save_stats
	return save.get_section(STATS_SECTION)


func _mark_dirty(write_now: bool) -> void:
	var save := get_node_or_null(^"/root/SaveGame")
	if save == null:
		return
	save.mark_dirty()
	if write_now:
		save.save_if_dirty()


func _stat_max(stats: Dictionary, key: String, value: float) -> void:
	if value > float(stats.get(key, 0.0)):
		stats[key] = value


## Lifetime count of scored stunts by id.
func _count_stunt(id: StringName) -> void:
	var stats := _stats()
	var counts: Dictionary = stats.get("stunt_counts", {})
	var key := String(id)
	counts[key] = int(counts.get(key, 0)) + 1
	stats["stunt_counts"] = counts


func _record_stats(id: StringName, detail: Dictionary) -> void:
	var stats := _stats()
	match id:
		StuntTable.WHEELIE, StuntTable.MANUAL:
			_stat_max(stats, "best_wheelie_m", detail.get("distance", 0.0))
			_stat_max(stats, "longest_wheelie_s", detail.get("duration", 0.0))
		StuntTable.SCRAPE:
			_stat_max(stats, "best_scrape_m", detail.get("distance", 0.0))
		StuntTable.STOPPIE, StuntTable.NOSE_WHEELIE:
			_stat_max(stats, "best_stoppie_m", detail.get("distance", 0.0))
		StuntTable.AIR:
			_stat_max(stats, "longest_air_s", detail.get("air_time", 0.0))
			_stat_max(stats, "highest_air_m", detail.get("height", 0.0))
			_stat_max(stats, "longest_jump_m", detail.get("distance", 0.0))
		StuntTable.BACKFLIP, StuntTable.FRONTFLIP:
			_stat_max(stats, "most_flips", detail.get("rotations", 0))
		StuntTable.WHIP:
			_stat_max(stats, "best_whip_deg", detail.get("max_angle", 0.0))
		StuntTable.DRIFT, StuntTable.LEG_OUT_DRIFT:
			_stat_max(stats, "longest_drift_m", detail.get("distance", 0.0))
		StuntTable.GRIND_5050, StuntTable.GRIND_FEEBLE:
			_stat_max(stats, "longest_grind_m", detail.get("distance", 0.0))
		_:
			return
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.mark_dirty()

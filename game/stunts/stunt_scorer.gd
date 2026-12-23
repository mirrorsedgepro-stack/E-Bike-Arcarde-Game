class_name StuntScorer
extends Node
## Combo economy on top of StuntDetector. Group `stunt_scorer`.
##
## Stunt points pile up in an unbanked combo pot; the pot times the multiplier
## turns into cash (Wallet.deposit) only when the grace window runs out while
## the bike is riding normally. A crash or a rider bail forfeits the pot.
## Finds `player_bike` / `player_rider` by group, both duck-typed and optional.

signal stunt_scored(id: StringName, points: int, detail: Dictionary)
signal combo_banked(cash: int, score: int, multiplier: float)   # -> Wallet.deposit
signal combo_lost(score: int, reason: StringName)               # crash / bail
## Extras (not in the Phase 2 contract, used by the stunt HUD):
signal combo_started
signal landing_judged(quality: int, detail: Dictionary)         # StuntDetector.Landing
signal bonus_added(id: StringName, cash: int)

const GROUP := &"stunt_scorer"
const STATS_SECTION := "stats"

## Scoring data; a default StuntTable is created when left empty.
@export var table: StuntTable
## Write the save file whenever a combo is banked.
@export var autosave_on_bank := true
## Phase 3 pursuit hold: while true the pot keeps growing and nothing banks
## on its own (bank_now() still does).
var banking_blocked := false

var detector := StuntDetector.new()

var _bike: Node3D
var _rider: Node
var _bike_has_velocity := false
var _bike_has_throttle := false
var _prev_pos := Vector3.ZERO
var _has_prev_pos := false
var _no_trick := {}
var _no_save_stats := {}

var _combo_active := false
var _score := 0.0
var _bonus_cash := 0
var _time_left := 0.0
var _stunt_count := 0
var _clean_landings := 0
var _penalty := 1.0
var _flight_points := 0.0
var _types := {}                       # id -> times scored in this combo
var _last_banked := 0
var _stable := true                    # both wheels down, not crashed
var _is_crashed := false

var _active: Array[StringName] = []
var _state := {
	"combo_score": 0, "multiplier": 1.0, "combo_time_left": 0.0,
	"active": _active, "last_banked": 0,
	# additions
	"combo_active": false, "bonus_cash": 0, "combo_grace": 3.0, "pending_cash": 0, "stunt_count": 0,
}


func _init() -> void:
	add_to_group(GROUP)
	# Never count the grace window down (and bank) while the game is paused,
	# even under a parent that processes always.
	process_mode = Node.PROCESS_MODE_PAUSABLE


func _ready() -> void:
	if table == null:
		table = StuntTable.new()
	detector.stunt_started.connect(_on_stunt_started)
	detector.stunt_ended.connect(_on_stunt_ended)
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
		_prev_pos = xf.origin
		_has_prev_pos = true
		var trick: Dictionary = _rider.get_trick_state() if _rider != null else _no_trick
		var throttle: float = _bike.throttle if _bike_has_throttle else -1.0
		_is_crashed = tel.get("crashed", false)
		_stable = not _is_crashed and tel.get("front_grounded", true) and tel.get("rear_grounded", true)
		detector.update(tel, xf.basis, xf.origin, vel, trick, delta, throttle)
	detector.get_active(_active)

	if _combo_active:
		if detector.is_busy():
			_time_left = table.combo_grace
		else:
			_time_left = maxf(_time_left - delta, 0.0)
			if _time_left <= 0.0 and _stable and not banking_blocked:
				bank_now()


# ------------------------------------------------------------- public API ---

## Contract state. The same Dictionary (and `active` Array) is reused on every
## call: read it, do not keep or modify it.
func get_state() -> Dictionary:
	var m := get_multiplier()
	_state["combo_score"] = roundi(_score)
	_state["multiplier"] = m
	_state["combo_time_left"] = _time_left if _combo_active else 0.0
	_state["last_banked"] = _last_banked
	_state["combo_active"] = _combo_active
	_state["bonus_cash"] = _bonus_cash
	_state["combo_grace"] = table.combo_grace
	_state["pending_cash"] = _cash_for(m, 1.0)
	_state["stunt_count"] = _stunt_count
	return _state


func get_multiplier() -> float:
	var m := 1.0 + table.variety_mult_step * maxi(_types.size() - 1, 0) \
			+ table.chain_mult_step * maxi(_stunt_count - 1, 0) \
			+ table.clean_landing_mult_bonus * _clean_landings
	return clampf(m * _penalty, 1.0, table.multiplier_cap)


func is_combo_active() -> bool:
	return _combo_active


## Adds cash (not points: it is not multiplied) to the unbanked pot, e.g. a
## time-trial purse or a pursuit-escape reward. It banks or is forfeited with
## the rest of the combo and restarts the grace window.
func add_unbanked_bonus(id: StringName, cash: int) -> void:
	if cash <= 0:
		return
	_bonus_cash += cash
	_touch_combo()
	bonus_added.emit(id, cash)


## Banks the pot immediately (finish line, pursuit escape). `payout_multiplier`
## scales the stunt part of the payout (escape bonus). Ignores banking_blocked
## but not a crash. Returns the cash deposited.
func bank_now(payout_multiplier: float = 1.0) -> int:
	if not _combo_active or _is_crashed:
		return 0
	var m := get_multiplier()
	var cash := _cash_for(m, payout_multiplier)
	var score := roundi(_score)
	_end_combo()
	_last_banked = cash
	var wallet := get_node_or_null(^"/root/Wallet")
	if wallet != null and cash > 0:
		wallet.deposit(cash, "combo")
	var stats := _stats()
	_stat_max(stats, "best_combo_score", score)
	_stat_max(stats, "best_combo_cash", cash)
	_stat_max(stats, "best_multiplier", m)
	stats["combos_banked"] = int(stats.get("combos_banked", 0)) + 1
	stats["stunt_cash_total"] = int(stats.get("stunt_cash_total", 0)) + cash
	_mark_dirty(autosave_on_bank)
	combo_banked.emit(cash, score, m)
	return cash


## Throws the unbanked pot away (crash, bail, busted). Returns the lost score.
func forfeit(reason: StringName = &"forfeit") -> int:
	if not _combo_active:
		return 0
	var score := roundi(_score)
	_end_combo()
	var stats := _stats()
	stats["combos_lost"] = int(stats.get("combos_lost", 0)) + 1
	_mark_dirty(false)
	combo_lost.emit(score, reason)
	return score


## Traffic hook, forwarded to the detector.
func report_near_miss(speed: float, distance: float) -> bool:
	return detector.report_near_miss(speed, distance)


## Lifetime stats Dictionary (SaveGame section "stats"; empty without SaveGame).
func get_stats() -> Dictionary:
	return _stats()


# -------------------------------------------------------------- internals ---

func _bind_nodes() -> void:
	if not is_instance_valid(_bike):
		_bike = null
		var node := get_tree().get_first_node_in_group(&"player_bike")
		if node is Node3D and node.has_method(&"get_telemetry"):
			_bike = node
			_bike_has_velocity = &"linear_velocity" in node
			_bike_has_throttle = &"throttle" in node
			_has_prev_pos = false
			detector.reset()
	if not is_instance_valid(_rider):
		_rider = null
		var node := get_tree().get_first_node_in_group(&"player_rider")
		if node != null and node.has_method(&"get_trick_state"):
			_rider = node
			if node.has_signal(&"bailed"):
				node.connect(&"bailed", _on_bailed)


func _on_stunt_started(id: StringName) -> void:
	if id == StuntTable.AIR:
		_flight_points = 0.0


func _on_stunt_ended(id: StringName, detail: Dictionary) -> void:
	var raw := table.points_for(id, detail)
	if raw < table.min_points:
		return
	var repeats: int = _types.get(id, 0)
	var stale := table.staleness(repeats)
	_add_points(id, raw * stale, detail, raw, stale)
	var in_flight: bool = id == StuntTable.AIR or id == StuntTable.BACKFLIP or id == StuntTable.FRONTFLIP \
			or id == StuntTable.SPIN or id == StuntTable.WHIP or id == StuntTable.SCRUB \
			or (StuntTable.is_trick(id) and not detail.get("in_wheelie", false))
	if in_flight:
		_flight_points += raw * stale
	_record_stats(id, detail)


func _add_points(id: StringName, points: float, detail: Dictionary, raw: float, stale: float) -> void:
	_types[id] = int(_types.get(id, 0)) + 1
	_stunt_count += 1
	_score += points
	_touch_combo()
	detail["raw_points"] = raw
	detail["staleness"] = stale
	stunt_scored.emit(id, roundi(points), detail)


func _on_landed(quality: int, detail: Dictionary) -> void:
	if quality == StuntDetector.Landing.CLEAN:
		if _combo_active and _flight_points > 0.0:
			_clean_landings += 1
			var pts := table.clean_landing_points + table.clean_landing_air_share * _flight_points
			_score += pts
			_touch_combo()
			stunt_scored.emit(StuntTable.CLEAN_LANDING, roundi(pts), detail)
			var stats := _stats()
			stats["clean_landings"] = int(stats.get("clean_landings", 0)) + 1
	elif quality == StuntDetector.Landing.SKETCHY:
		if _combo_active:
			_penalty *= table.sketchy_landing_mult_factor
	_flight_points = 0.0
	landing_judged.emit(quality, detail)


func _on_crashed(reason: int) -> void:
	forfeit(&"bail" if reason == StuntDetector.CRASH_TRICK_BAIL else &"crash")


func _on_bailed(reason: StringName = &"") -> void:
	forfeit(&"crash" if reason == &"crash" else &"bail")


func _touch_combo() -> void:
	_time_left = table.combo_grace
	if not _combo_active:
		_combo_active = true
		combo_started.emit()


func _end_combo() -> void:
	_combo_active = false
	_score = 0.0
	_bonus_cash = 0
	_time_left = 0.0
	_stunt_count = 0
	_clean_landings = 0
	_penalty = 1.0
	_flight_points = 0.0
	_types.clear()


func _cash_for(multiplier: float, payout_multiplier: float) -> int:
	return roundi(_score * multiplier * table.cash_per_point * payout_multiplier) + _bonus_cash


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


func _record_stats(id: StringName, detail: Dictionary) -> void:
	var stats := _stats()
	var counts: Dictionary = stats.get("stunt_counts", {})
	var key := String(id)
	counts[key] = int(counts.get(key, 0)) + 1
	stats["stunt_counts"] = counts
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
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.mark_dirty()

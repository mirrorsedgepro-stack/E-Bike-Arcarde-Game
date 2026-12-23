class_name VenueTimer
extends Node
## Lap / sector timing for one venue layout.
##
##   var timer := VenueTimer.new()
##   add_child(timer)
##   timer.setup(info, &"main")          # bike: group "player_bike" (or set `bike`)
##
## Gate crossings are detected with a segment-vs-gate test between physics
## ticks (direction checked, sub-tick crossing time), so nothing is missed at
## speed. A lap counts only if every gate was crossed in order. Track limits:
## leaving the layout line by more than its half width + `limits_margin` for
## `limits_grace` seconds (or by `limits_hard` at once) invalidates the lap,
## and so does a teleport (reset). Bests per venue + layout + bike tier live
## in SaveGame section "times". A medal lap pays through the stunt scorer
## (`add_unbanked_bonus(&"time_trial", cash)`), or straight into the Wallet
## when there is no scorer.

signal lap_started
signal sector(index: int, time: float, delta_best: float)
signal lap_finished(time: float, medal: int, cash: int)
signal invalidated(reason: StringName)
signal speed_trap(kmh: float, best_kmh: float)

enum Medal { NONE, BRONZE, SILVER, GOLD }
const MEDAL_NAMES: PackedStringArray = ["", "BRONZE", "SILVER", "GOLD"]
const SECTION := "times"

@export var limits_margin := 1.5
@export var limits_grace := 1.5
@export var limits_hard := 14.0
@export var gate_height := 12.0
## Share of the medal purse paid for repeating a medal already earned.
@export var repeat_share := 0.1
## Bank the purse at the line (otherwise it rides in the current combo).
@export var bank_at_finish := true
@export var check_limits := true

var bike: Node3D
var info: VenueInfo
var layout: VenueInfo.Layout
var tier_override := 0             # 1..4 to force a tier (tests)
## Handling mode the laps are recorded under (HandlingMode.*). -1 = follow the
## scene's HandlingControl (Realistic when there is none).
var mode_override := -1

var running := false
var valid := true
var lap_time := 0.0
var lap_count := 0
var next_gate := 0
var sector_times := PackedFloat32Array()
var last_lap := 0.0
var last_medal := 0
var last_cash := 0
var last_sector_deltas := PackedFloat32Array()
var last_trap_kmh := 0.0
var invalid_reason := &""

var _prev_pos := Vector3.ZERO
var _has_prev := false
var _clock := 0.0                  # s since setup
var _lap_start := 0.0
var _sector_start := 0.0
var _line_hint := -1
var _off_time := 0.0


func _ready() -> void:
	process_physics_priority = 50   # after the bike moved this tick


func setup(venue: VenueInfo, layout_id: StringName = &"") -> void:
	info = venue
	layout = venue.layout(layout_id)
	reset()


func reset() -> void:
	running = false
	valid = true
	lap_time = 0.0
	next_gate = 0
	sector_times = PackedFloat32Array()
	_has_prev = false
	_line_hint = -1
	_off_time = 0.0


func tier() -> int:
	if tier_override > 0:
		return tier_override
	if bike != null and &"preset" in bike:
		return clampi(int(bike.get(&"preset")) + 1, 1, 4)
	return 1


## {best_lap, best_sectors, medal, laps, trap_kmh} for the current layout + tier.
func record() -> Dictionary:
	if info == null or layout == null:
		return {}
	var save := get_node_or_null(^"/root/SaveGame")
	var times: Dictionary = save.get_section(SECTION) if save != null else _memory
	var key := record_key(String(info.id), String(layout.id), tier(), handling_mode())
	if not times.has(key):
		times[key] = {"best_lap": 0.0, "best_sectors": [], "medal": 0, "laps": 0, "trap_kmh": 0.0,
			"mode": HandlingMode.IDS[handling_mode()]}
	return times[key]

var _memory := {}


## Handling mode of the rider being timed.
func handling_mode() -> int:
	if mode_override >= 0:
		return mode_override
	var control := get_tree().get_first_node_in_group(HandlingControl.GROUP) if is_inside_tree() else null
	return int(control.get(&"mode")) if control != null else HandlingMode.REALISTIC


## Key of a record in the "times" section. Realistic keeps the key the saves
## always had (every existing entry is a realistic lap); other modes get their
## own board, so an arcade lap never replaces a realistic best or medal.
static func record_key(venue_id: String, layout_id: String, p_tier: int, mode: int) -> String:
	var key := "%s/%s/t%d" % [venue_id, layout_id, p_tier]
	return key if mode == HandlingMode.REALISTIC else "%s/%s" % [key, HandlingMode.IDS[mode]]


func best_lap() -> float:
	return float(record().get("best_lap", 0.0))


## [gold, silver, bronze] seconds for the current tier (empty if none set).
func medal_targets() -> Array:
	if layout == null:
		return []
	return layout.medal_times.get(tier(), [])


func medal_for(time: float) -> int:
	var t := medal_targets()
	if t.size() < 3:
		return Medal.NONE
	if time <= float(t[0]):
		return Medal.GOLD
	if time <= float(t[1]):
		return Medal.SILVER
	if time <= float(t[2]):
		return Medal.BRONZE
	return Medal.NONE


func purse_for(medal: int) -> int:
	if medal <= 0 or layout == null:
		return 0
	return layout.purse[3 - medal]


func _physics_process(delta: float) -> void:
	if layout == null:
		return
	if bike == null or not is_instance_valid(bike):
		bike = get_tree().get_first_node_in_group(&"player_bike") as Node3D
		_has_prev = false
		if bike == null:
			return
	var pos := bike.global_position
	_clock += delta
	if not _has_prev:
		_prev_pos = pos
		_has_prev = true
		return
	var step := pos - _prev_pos
	# teleport = reset
	var speed := 0.0
	if bike is RigidBody3D:
		speed = (bike as RigidBody3D).linear_velocity.length()
	if step.length() > maxf(3.0, speed * delta * 4.0 + 2.0):
		if running:
			_invalidate(&"reset")
		running = false
		next_gate = 0
		_prev_pos = pos
		_line_hint = -1
		return
	if running:
		lap_time = _clock - _lap_start
		if check_limits and valid:
			_check_limits(pos, delta)
	# gates
	if layout.speed_trap != null:
		var f := _crossing(layout.speed_trap, _prev_pos, pos)
		if f >= 0.0:
			last_trap_kmh = speed * 3.6
			var rec := record()
			if running and valid and last_trap_kmh > float(rec.get("trap_kmh", 0.0)):
				rec["trap_kmh"] = last_trap_kmh
				_mark_dirty()
			speed_trap.emit(last_trap_kmh, float(rec.get("trap_kmh", 0.0)))
	var count := layout.gates.size()
	if count > 0:
		# start / finish first, then the next expected sector gate
		var f0 := _crossing(layout.gates[0], _prev_pos, pos)
		if f0 >= 0.0:
			_cross_start(_clock - delta * (1.0 - f0))
		elif running and next_gate > 0 and next_gate < count:
			var f := _crossing(layout.gates[next_gate], _prev_pos, pos)
			if f >= 0.0:
				_cross_sector(_clock - delta * (1.0 - f))
	_prev_pos = pos


## Fraction 0..1 of the step at which the segment crosses the gate in the
## riding direction, or -1.
func _crossing(gate: VenueInfo.Gate, a: Vector3, b: Vector3) -> float:
	var inv := gate.transform.affine_inverse()
	var la := inv * a
	var lb := inv * b
	if la.z <= 0.0 or lb.z > 0.0:
		return -1.0
	var f := la.z / (la.z - lb.z)
	var hit := la.lerp(lb, f)
	if absf(hit.x) > gate.width * 0.5 or hit.y < -2.0 or hit.y > gate_height:
		return -1.0
	return f


func _cross_start(t: float) -> void:
	var count := layout.gates.size()
	if running:
		if next_gate == count or count == 1:
			_finish_sector(t)
			if valid:
				_finish_lap(t - _lap_start)
		elif valid:
			_invalidate(&"missed_sector")
	running = true
	valid = true
	invalid_reason = &""
	_lap_start = t
	_sector_start = t
	lap_time = _clock - t
	next_gate = 1
	sector_times = PackedFloat32Array()
	_off_time = 0.0
	lap_started.emit()


func _cross_sector(t: float) -> void:
	_finish_sector(t)
	next_gate += 1


func _finish_sector(t: float) -> void:
	var index := sector_times.size()
	var time := t - _sector_start
	_sector_start = t
	sector_times.append(time)
	var best: Array = record().get("best_sectors", [])
	var delta_best := 0.0
	if index < best.size() and float(best[index]) > 0.0:
		delta_best = time - float(best[index])
	if valid:
		sector.emit(index, time, delta_best)


func _finish_lap(time: float) -> void:
	lap_count += 1
	var rec := record()
	var medal := medal_for(time)
	var prev_medal := int(rec.get("medal", 0))
	var cash := 0
	if medal > prev_medal:
		cash = purse_for(medal) - purse_for(prev_medal)
	elif medal > 0:
		cash = int(round(purse_for(medal) * repeat_share))
	rec["laps"] = int(rec.get("laps", 0)) + 1
	rec["medal"] = maxi(medal, prev_medal)
	var best := float(rec.get("best_lap", 0.0))
	last_sector_deltas = PackedFloat32Array()
	var best_sectors: Array = rec.get("best_sectors", [])
	for i in sector_times.size():
		last_sector_deltas.append(sector_times[i] - float(best_sectors[i]) if i < best_sectors.size() and float(best_sectors[i]) > 0.0 else 0.0)
	if best <= 0.0 or time < best:
		rec["best_lap"] = time
	while best_sectors.size() < sector_times.size():
		best_sectors.append(0.0)
	for i in sector_times.size():
		if float(best_sectors[i]) <= 0.0 or sector_times[i] < float(best_sectors[i]):
			best_sectors[i] = sector_times[i]
	rec["best_sectors"] = best_sectors
	_mark_dirty()
	last_lap = time
	last_medal = medal
	last_cash = cash
	if cash > 0:
		_pay(cash)
	lap_finished.emit(time, medal, cash)


func _pay(cash: int) -> void:
	var scorer := get_tree().get_first_node_in_group(&"stunt_scorer")
	if scorer != null and scorer.has_method(&"add_unbanked_bonus"):
		scorer.call(&"add_unbanked_bonus", &"time_trial", cash)
		if bank_at_finish and scorer.has_method(&"bank_now") and not bool(scorer.get(&"banking_blocked")):
			scorer.call(&"bank_now")
		return
	var wallet := get_node_or_null(^"/root/Wallet")
	if wallet != null:
		wallet.call(&"deposit", cash, "time_trial")


func _invalidate(reason: StringName) -> void:
	if not valid:
		return
	valid = false
	invalid_reason = reason
	invalidated.emit(reason)


func _check_limits(pos: Vector3, delta: float) -> void:
	var line := layout.line
	var count := line.size()
	if count < 2:
		return
	var best := -1
	var best_d := INF
	if _line_hint < 0:
		for i in count:
			var d := Vector2(line[i].x - pos.x, line[i].z - pos.z).length_squared()
			if d < best_d:
				best_d = d
				best = i
	else:
		var span := maxi(8, int(30.0 / layout.line_step))
		for k in range(-span, span + 1):
			var i := _line_hint + k
			if layout.closed:
				i = posmod(i, count)
			elif i < 0 or i >= count:
				continue
			var d := Vector2(line[i].x - pos.x, line[i].z - pos.z).length_squared()
			if d < best_d:
				best_d = d
				best = i
	_line_hint = best
	var off := sqrt(best_d) - layout.half_width[best]
	if off > limits_hard:
		_invalidate(&"track_limits")
	elif off > limits_margin:
		_off_time += delta
		if _off_time > limits_grace:
			_invalidate(&"track_limits")
	else:
		_off_time = 0.0


func _mark_dirty() -> void:
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.call(&"mark_dirty")


static func format_time(t: float) -> String:
	if t <= 0.0:
		return "-:--.---"
	var m := int(t / 60.0)
	return "%d:%06.3f" % [m, t - m * 60.0]

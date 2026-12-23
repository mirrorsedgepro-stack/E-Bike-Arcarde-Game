class_name EventRun
extends RefCounted
## The rules of one event run: countdown, clock, gates, score, penalties,
## finish and failure. No nodes and no singletons, so the whole thing runs in
## a headless logic test; EventDirector feeds it what happened in the world.
##
##   var run := EventRun.new()
##   run.begin(def, course, tier, best_splits)
##   run.tick(dt, prev_pos, pos)              # every physics tick
##   run.add_score(xp) / run.note_grind(...) / run.note_heat(stars, dt) / run.note_crash()
##   run.finished -> result Dictionary (EventRecords.commit pays and files it)

enum State { IDLE, COUNTDOWN, RUNNING, FINISHED, FAILED }

signal state_changed(state: State)
## 3, 2, 1, then 0 = GO.
signal countdown_tick(number: int)
## A gate was crossed. `delta_best` = split minus the best run's split at this
## gate (NAN without one).
signal checkpoint(index: int, total: int, time: float, delta_best: float)
signal finished(result: Dictionary)
signal failed(reason: StringName)

## Seconds a session may be outside `area_radius` before it is ended.
const AREA_GRACE_S := 5.0

var def: EventDef
var course: EventCourse
var tier := 2
var state := State.IDLE
## Seconds since GO.
var clock := 0.0
var countdown_left := 0.0
var next_gate := 0
var splits := PackedFloat32Array()
var best_splits := PackedFloat32Array()
## Last split delta shown by the HUD (NAN = none).
var last_delta := NAN
## Score events: XP banked (stunt session), best grind (grind challenge).
var score := 0.0
## Not counted yet: the unbanked pot (stunt session) or the running grind.
var pending := 0.0
var combos := 0
var grinds := 0
## Delivery: seconds added so far, and what made them.
var penalty_s := 0.0
var heat_s := 0.0
var peak_heat := 0
var crashes := 0
var start_pos := Vector3.ZERO
var finish_pos := Vector3.ZERO
var fail_reason: StringName = &""
var result := {}

var _count_shown := -1
var _outside_s := 0.0


func begin(p_def: EventDef, p_course: EventCourse, p_tier: int, p_best_splits: PackedFloat32Array = PackedFloat32Array(),
		p_start: Vector3 = Vector3.ZERO) -> void:
	def = p_def
	course = p_course if p_course != null else EventCourse.new()
	tier = clampi(p_tier, 1, 4)
	best_splits = p_best_splits
	start_pos = p_start
	clock = 0.0
	next_gate = 0
	splits = PackedFloat32Array()
	last_delta = NAN
	score = 0.0
	pending = 0.0
	combos = 0
	grinds = 0
	penalty_s = 0.0
	heat_s = 0.0
	peak_heat = 0
	crashes = 0
	fail_reason = &""
	result = {}
	_outside_s = 0.0
	if def.type == EventDef.Type.DELIVERY and def.route.size() > 0:
		finish_pos = def.route[def.route.size() - 1]
	elif not course.is_empty():
		finish_pos = course.gate_pos[course.size() - 1]
	else:
		finish_pos = p_start
	countdown_left = maxf(def.countdown_s, 0.0)
	_count_shown = -1
	_set_state(State.COUNTDOWN)
	if countdown_left <= 0.0:
		_go()


func is_active() -> bool:
	return state == State.COUNTDOWN or state == State.RUNNING


func is_running() -> bool:
	return state == State.RUNNING


func is_score_event() -> bool:
	return def != null and not def.is_timed()


## Seconds left of a session (score events), or until the time limit.
func time_left() -> float:
	if def == null:
		return 0.0
	if is_score_event():
		return maxf(def.duration_s - clock, 0.0)
	var limit := def.time_limit(tier)
	return maxf(limit - clock, 0.0) if limit > 0.0 else INF


## The value the medals are judged on, as it stands now.
func value() -> float:
	if def == null:
		return 0.0
	match def.type:
		EventDef.Type.TIME_TRIAL:
			return clock
		EventDef.Type.DELIVERY:
			return clock + penalty_s
	return score


## One physics tick. `prev_pos` -> `pos` is the bike's move during it.
func tick(dt: float, prev_pos: Vector3, pos: Vector3) -> void:
	if state == State.COUNTDOWN:
		var shown := int(ceil(countdown_left))
		if shown != _count_shown and shown > 0:
			_count_shown = shown
			countdown_tick.emit(shown)
		countdown_left -= dt
		if countdown_left <= 0.0:
			_go()
		return
	if state != State.RUNNING:
		return
	var t0 := clock
	clock += dt
	match def.type:
		EventDef.Type.TIME_TRIAL:
			# A long tick can cross more than one gate.
			while next_gate < course.size():
				var f := course.crossing(next_gate, prev_pos, pos)
				if f < 0.0:
					break
				_pass_gate(t0 + dt * f)
				if state != State.RUNNING:
					return
		EventDef.Type.DELIVERY:
			var dx := pos.x - finish_pos.x
			var dz := pos.z - finish_pos.z
			if dx * dx + dz * dz <= def.finish_radius * def.finish_radius and absf(pos.y - finish_pos.y) < EventCourse.GATE_HEIGHT:
				_finish()
				return
		_:
			if def.area_radius > 0.0:
				var ox := pos.x - start_pos.x
				var oz := pos.z - start_pos.z
				_outside_s = _outside_s + dt if ox * ox + oz * oz > def.area_radius * def.area_radius else 0.0
				if _outside_s >= AREA_GRACE_S:
					_finish()
					return
			if clock >= def.duration_s:
				clock = def.duration_s
				_finish()
				return
	if def.is_timed():
		var limit := def.time_limit(tier)
		if limit > 0.0 and clock >= limit:
			fail(&"time_limit")


## Stunt session: a combo was banked for `xp`.
func add_score(xp: float) -> void:
	if state != State.RUNNING or def.type != EventDef.Type.STUNT_SESSION or xp <= 0.0:
		return
	score += xp
	combos += 1


## Grind challenge, distance metric: a grind on `spot` ended after `distance_m`.
func note_grind(spot: StringName, distance_m: float) -> void:
	if state != State.RUNNING or def.type != EventDef.Type.GRIND or spot != def.spot_id:
		return
	grinds += 1
	if def.grind_metric == EventDef.GRIND_DISTANCE:
		score = maxf(score, distance_m)


## Grind challenge, combo metric: a combo holding a grind on `spot` banked `xp`.
func note_grind_combo(spot: StringName, xp: float) -> void:
	if state != State.RUNNING or def.type != EventDef.Type.GRIND or spot != def.spot_id:
		return
	if def.grind_metric == EventDef.GRIND_COMBO:
		score = maxf(score, xp)


## Delivery: `dt` seconds were ridden at `stars` heat.
func note_heat(stars: int, dt: float) -> void:
	if state != State.RUNNING or def.type != EventDef.Type.DELIVERY or stars <= 0:
		return
	heat_s += dt
	peak_heat = maxi(peak_heat, stars)
	penalty_s += def.heat_penalty_per_star_s * stars * dt


func note_crash() -> void:
	if state != State.RUNNING:
		return
	crashes += 1
	if def.type == EventDef.Type.DELIVERY:
		penalty_s += def.crash_penalty_s


## Score events: stop now and take what has been scored.
func finish_now() -> void:
	if state == State.RUNNING and is_score_event():
		_finish()


## Give up (or be thrown out): nothing is recorded as a result.
func fail(reason: StringName = &"abandoned") -> void:
	if not is_active():
		return
	fail_reason = reason
	_set_state(State.FAILED)
	failed.emit(reason)


func _go() -> void:
	countdown_left = 0.0
	clock = 0.0
	_set_state(State.RUNNING)
	countdown_tick.emit(0)


func _pass_gate(time: float) -> void:
	var i := next_gate
	splits.append(time)
	last_delta = time - best_splits[i] if i < best_splits.size() and best_splits[i] > 0.0 else NAN
	next_gate += 1
	checkpoint.emit(i, course.size(), time, last_delta)
	if next_gate >= course.size():
		clock = time
		_finish()


func _finish() -> void:
	var v := value()
	result = {
		"id": String(def.id), "type": def.type, "value": v, "time": clock, "tier": tier,
		"medal": def.medal_for(v, tier), "splits": splits.duplicate(), "score": score, "combos": combos,
		"grinds": grinds, "penalty_s": penalty_s, "heat_s": heat_s, "peak_heat": peak_heat, "crashes": crashes,
	}
	_set_state(State.FINISHED)
	finished.emit(result)


func _set_state(s: State) -> void:
	if s == state:
		return
	state = s
	state_changed.emit(s)

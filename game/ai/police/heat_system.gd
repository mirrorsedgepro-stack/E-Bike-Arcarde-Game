class_name HeatSystem
extends RefCounted
## Host-side heat rules: turns what the world reports (player state, events)
## into PursuitState calls and a clean event stream. One instance per world
## host (dedicated server or the in-process single-player host). Pure logic:
## no nodes, no physics. See docs/POLICE.md.
##
## * Offences only count when WITNESSED: a police unit has line of sight to
##   the rider within range (or the helicopter is tracking). The exception is
##   a big crash, which the public may phone in.
## * Heat 1..5 from accumulated severity, per-offence minimum levels and time
##   spent ignoring the pursuit.
## * Each wanted rider is SEEN, SEARCHING or in COOLDOWN, individually; the
##   group state in PursuitState is the most active of its members. Unseen for
##   lose + search + cooldown seconds (faster on lanes cars cannot use), or
##   inside a safehouse while unseen -> escaped, bonus paid. Stopped next to a
##   unit, boxed in, or crashed next to one -> busted, fine.
##
## Sensing is shared: this class runs the (unit, rider) line-of-sight tests at
## `tuning.los_hz` and units read the result (PoliceUnit.sees()).

enum Status { NONE, SEEN, SEARCHING, COOLDOWN }

signal pursuit_started(player_id: int, group_id: int)
signal heat_changed(player_id: int, old_heat: int, new_heat: int, reason: StringName)
signal offence_committed(player_id: int, kind: StringName, severity: float, witness_id: int)
signal status_changed(player_id: int, status: int)
signal lost_sight(player_id: int, last_seen: Vector3)
signal reacquired(player_id: int, unit_id: int)
signal escaped(player_id: int, cash: int, multiplier: float)
signal busted(player_id: int, fine: int)
## Raised by the coordinators / director through this object so that network
## replication and the HUD have a single source.
signal unit_dispatched(group_id: int, unit_id: int, unit_type: int, role: int)
signal unit_released(group_id: int, unit_id: int)
signal unit_stuck(group_id: int, unit_id: int, pos: Vector3, heading: Vector3)
signal roadblock_placed(group_id: int, pos: Vector3)
signal roadblock_removed(group_id: int, pos: Vector3, bypassed: bool)


class PlayerRec:
	extends RefCounted
	var id := 0
	var index := 0
	# kinematics (refreshed every tick)
	var pos := Vector3.ZERO
	var vel := Vector3.ZERO
	var speed := 0.0
	# location on the graph (refreshed at the sensing rate)
	var edge := -1               ## nearest lane of any kind, or -1
	var s := 0.0
	var edge_dist := 0.0
	var edge_kind := -1
	var edge_flags := 0
	var car_edge := -1           ## nearest car-legal lane within reach, or -1
	var car_s := 0.0
	var reachable := true        ## cars can get to the rider
	var off_network := false
	var covered := false         ## tunnel / roof: hidden from the helicopter
	var last_car_edge := -1      ## where the rider left the car network
	var last_car_s := 0.0
	var exit_edge := -1          ## predicted car lane at the far end of the cut-through
	var exit_pos := Vector3.ZERO
	var exit_s := 0.0
	var search_t := 0.0
	var car_search_t := 0.0
	# what the police know: refreshed only while the rider is seen
	var known_edge := -1         ## lane of any kind
	var known_s := 0.0
	var known_car_edge := -1     ## last car lane the rider was seen on / beside
	var known_car_s := 0.0
	var known_off := false       ## seen leaving the car network
	var known_exit_edge := -1
	var known_exit_s := 0.0
	# heat
	var heat := 0
	var peak_heat := 0
	var severity := 0.0
	var level_time := 0.0
	var pursuit_time := 0.0
	var offence_score := 0.0     ## recent offences, decays (distraction weight)
	var status := Status.NONE
	var seen_tick := -1000000
	var seen_unit := 0
	var seen := false
	var unseen_s := 0.0
	var last_seen := Vector3.ZERO
	var last_seen_vel := Vector3.ZERO
	var last_seen_ms := 0
	var bust_t := 0.0
	var box_t := 0.0
	var near_units := 0
	var nearest_unit_m := 1e9
	var in_safehouse := false
	var next_ok: Dictionary = {}     ## offence kind -> time (s) it may count again
	var view: Dictionary = {}


var tuning: PoliceTuning
var ctx: WorldContext
var graph: RoadGraph
var pursuit: PursuitState
## Live police agents (PoliceUnit). The director shares its array.
var units: Array = []
## When true tick() also calls PursuitState.update() (single-player host and
## tests). ServerCore already does it on the dedicated server.
var drive_pursuit_update := false
var log_enabled := false
var event_log := PackedStringArray()
var time_s := 0.0
var now_ms := 0
var tick_count := 0
var los_tests := 0                   ## statistics
var sense_period := 6

var _los_window_t := 0.0
var _los_window_n := 0
var _los_period := 1
var _recs: Dictionary = {}           ## player id -> PlayerRec
var _rec_list: Array[PlayerRec] = []
var _positions: Dictionary = {}
var _safehouses: Array[Vector4] = [] ## x, y, z, radius
var _rng := RandomNumberGenerator.new()
var _group_status: Dictionary = {}
var has_signals := false


## `listen_events`: connect to WorldContext.event_reported (stunt, collision,
## red_light, near_miss, crash). Pass false to feed on_event() yourself.
func setup(p_ctx: WorldContext, p_pursuit: PursuitState, p_tuning: PoliceTuning = null, p_seed: int = 1,
		listen_events: bool = true) -> void:
	ctx = p_ctx
	graph = ctx.graph
	pursuit = p_pursuit
	tuning = p_tuning if p_tuning != null else PoliceTuning.new()
	_rng.seed = hash([p_seed, 0x48454154])
	has_signals = ctx.signals != null and graph.signal_count() > 0
	if listen_events and not ctx.event_reported.is_connected(on_event):
		ctx.event_reported.connect(on_event)


func add_safehouse(pos: Vector3, radius: float) -> void:
	_safehouses.append(Vector4(pos.x, pos.y, pos.z, radius))


func clear_safehouses() -> void:
	_safehouses.clear()


func get_rec(player_id: int) -> PlayerRec:
	return _recs.get(player_id)


func players() -> Array[PlayerRec]:
	return _rec_list


func get_heat(player_id: int) -> int:
	var r: PlayerRec = _recs.get(player_id)
	return r.heat if r != null else 0


func get_status(player_id: int) -> int:
	var r: PlayerRec = _recs.get(player_id)
	return r.status if r != null else Status.NONE


## HUD / replication snapshot of one rider. The Dictionary is reused: read it,
## do not keep it. Keys: heat, peak_heat, group, group_heat, status, seen,
## unseen_s, evade_total_s, evade_progress, last_seen (Vector3), stake, fine,
## pursuit_time, units, in_safehouse.
func get_view(player_id: int) -> Dictionary:
	var r: PlayerRec = _recs.get(player_id)
	if r == null:
		return {}
	var v := r.view
	var gid := pursuit.get_group_id(player_id)
	var g := pursuit.get_group(gid)
	var total := tuning.evade_total_s(r.heat)
	v[&"heat"] = r.heat
	v[&"peak_heat"] = r.peak_heat
	v[&"group"] = gid
	v[&"group_heat"] = g.heat(pursuit) if g != null else 0
	v[&"status"] = r.status
	v[&"seen"] = r.seen
	v[&"unseen_s"] = r.unseen_s
	v[&"evade_total_s"] = total
	v[&"evade_progress"] = clampf(r.unseen_s / total, 0.0, 1.0) if total > 0.0 else 0.0
	v[&"last_seen"] = r.last_seen
	v[&"stake"] = tuning.escape_bonus(r.peak_heat, r.pursuit_time) if r.heat > 0 else 0
	v[&"fine"] = tuning.fine_for(r.heat)
	v[&"pursuit_time"] = r.pursuit_time
	v[&"units"] = g.units.size() if g != null else 0
	v[&"in_safehouse"] = r.in_safehouse
	return v


func log_hash() -> int:
	return hash(event_log)


# ------------------------------------------------------------------ tick ----

func tick(dt: float, p_now_ms: int) -> void:
	now_ms = p_now_ms
	time_s += dt
	tick_count += 1
	var base_period := maxi(1, roundi(1.0 / (maxf(tuning.los_hz, 0.5) * maxf(dt, 0.001))))
	# Ray budget: stretch the period when many unit / rider pairs are in range.
	_los_window_t += dt
	if _los_window_t >= 1.0:
		var rate := (los_tests - _los_window_n) / _los_window_t
		_los_window_n = los_tests
		_los_window_t = 0.0
		var want := float(sense_period) * rate / maxf(tuning.los_budget_per_s * 0.9, 1.0)
		_los_period = clampi(ceili(want), base_period, base_period * 6)
	sense_period = maxi(base_period, _los_period)
	_refresh_players()
	if drive_pursuit_update:
		pursuit.update(dt, _positions)
	var period := sense_period
	var t := tick_count
	# Line-of-sight sensing, staggered over the period.
	var nu := units.size()
	var np := _rec_list.size()
	for ui: int in nu:
		var u: PoliceUnit = units[ui]
		if not u.on_duty:
			continue
		var slow_u := u.kind == PoliceUnit.Kind.ROADBLOCK
		for pi: int in np:
			if (t + ui + pi * 2) % period != 0:
				continue
			var r := _rec_list[pi]
			# Parked roadblock cars and riders a unit is not after are
			# checked every third period; a sighting then counts for three.
			var slow := slow_u or (u.target_id != 0 and u.target_id != r.id)
			if slow and ((t / period) + ui + pi) % 3 != 0:
				continue
			if u.sense(r, self):
				var until := t + 2 * period if slow else t
				if until >= r.seen_tick:
					r.seen_tick = until
					r.seen_unit = u.id
				u.seen_tick[r.id] = until
	# Per-rider rules.
	var sense_dt := period * dt
	for pi: int in np:
		var r := _rec_list[pi]
		var was_seen := r.seen
		r.seen = t - r.seen_tick <= period
		if r.heat != pursuit.get_heat(r.id):
			_adopt_external_heat(r)
		if (t + pi) % period == 0:
			_locate(r, sense_dt)
			_continuous_offences(r)
			r.offence_score = maxf(0.0, r.offence_score - 0.1 * sense_dt)
			# Timers and bust rules run at the sensing rate too.
			if r.heat > 0:
				_update_pursuit(r, sense_dt, was_seen)
	if t % period == 0:
		_sync_group_states()


func _refresh_players() -> void:
	var ids := ctx.player_ids()
	if ids.size() != _rec_list.size():
		_rebuild_players(ids)
	for i: int in ids.size():
		var r := _rec_list[i]
		if r.id != ids[i]:
			_rebuild_players(ids)
			r = _rec_list[i]
		r.pos = ctx.player_position_at(i)
		r.vel = ctx.player_velocity_at(i)
		r.speed = r.vel.length()
		_positions[r.id] = r.pos


func _rebuild_players(ids: PackedInt32Array) -> void:
	var keep: Dictionary = {}
	_rec_list.clear()
	for i: int in ids.size():
		var r: PlayerRec = _recs.get(ids[i])
		if r == null:
			r = PlayerRec.new()
			r.id = ids[i]
		r.index = i
		keep[r.id] = r
		_rec_list.append(r)
	for pid: int in _recs:
		if not keep.has(pid):
			_positions.erase(pid)
	_recs = keep


func _adopt_external_heat(r: PlayerRec) -> void:
	# Somebody else changed PursuitState (debug command, player removed...).
	var h := pursuit.get_heat(r.id)
	var old := r.heat
	r.heat = h
	if h == 0:
		_reset(r)
	else:
		if old == 0:
			_begin(r)
		r.peak_heat = maxi(r.peak_heat, h)
		r.severity = maxf(r.severity, tuning.by_heat_f(tuning.severity_threshold, h))
		r.level_time = 0.0
	_log("heat", r.id, old, h)
	heat_changed.emit(r.id, old, h, &"external")


# ----------------------------------------------------------- localisation ---

func _locate(r: PlayerRec, sense_dt: float) -> void:
	var g := graph
	var prev_car := r.car_edge
	var prev_edge := r.edge
	var st := ctx.player_state_at(r.index)
	r.search_t -= sense_dt
	r.car_search_t -= sense_dt
	# Track the lane incrementally (a projection on the current lane); the
	# full nearest-lane query only runs when the rider leaves it.
	var keep := false
	if r.edge >= 0:
		g.project_on_edge(r.edge, r.pos)
		var len := g.edge_length(r.edge)
		if g.near_dist <= maxf(g.edge_width(r.edge) * 0.5 + 0.5, 1.5) and g.near_s > 0.05 and g.near_s < len - 0.05 \
				and absf(g.sample(r.edge, g.near_s).y - r.pos.y) < 3.0:
			keep = true
			r.s = g.near_s
			r.edge_dist = g.near_dist
	if not keep and (r.search_t <= 0.0 or r.edge >= 0):
		r.search_t = 0.35
		if g.nearest_edge_fast(r.pos, RoadGraph.MASK_ALL, 25.0):
			r.edge = g.near_edge
			r.s = g.near_s
			r.edge_dist = g.near_dist
			r.edge_kind = g.edge_kind(r.edge)
			r.edge_flags = g.edge_flags(r.edge)
		else:
			r.edge = -1
			r.edge_kind = -1
			r.edge_flags = 0
			r.edge_dist = 1e9
	var reach := tuning.roadside_reach_m
	if r.edge >= 0 and (r.edge_flags & RoadGraph.EF_CAR_OK) != 0 and r.edge_dist <= reach:
		r.car_edge = r.edge
		r.car_s = r.s
		r.reachable = true
	else:
		var have := false
		if r.car_edge >= 0:
			g.project_on_edge(r.car_edge, r.pos)
			if g.near_dist <= reach and g.near_s > 0.05 and g.near_s < g.edge_length(r.car_edge) - 0.05:
				have = true
				r.car_s = g.near_s
		if not have and (r.car_search_t <= 0.0 or r.car_edge >= 0):
			r.car_search_t = 0.5
			if g.nearest_edge_fast(r.pos, RoadGraph.MASK_CAR, reach) and g.is_car_lane(g.near_edge):
				r.car_edge = g.near_edge
				r.car_s = g.near_s
				have = true
			else:
				r.car_edge = -1
		elif not have:
			r.car_edge = -1
		r.reachable = have
	r.covered = bool(st.get(&"covered", false)) \
			or (r.edge >= 0 and (r.edge_flags & RoadGraph.EF_TUNNEL) != 0 and r.edge_dist < 10.0)
	if r.reachable:
		if has_signals and prev_car >= 0 and prev_car != r.car_edge:
			_check_red_light(r, prev_car, r.car_edge)
		r.last_car_edge = r.car_edge
		r.last_car_s = r.car_s
		r.off_network = false
		r.exit_edge = -1
	elif not r.off_network or r.edge != prev_edge:
		r.off_network = true
		_predict_exit(r)
	if r.seen:
		if r.edge >= 0:
			r.known_edge = r.edge
			r.known_s = r.s
		r.known_off = r.off_network
		r.known_exit_edge = r.exit_edge
		r.known_exit_s = r.exit_s
		if r.reachable:
			r.known_car_edge = r.car_edge
			r.known_car_s = r.car_s
	# Safehouses.
	r.in_safehouse = false
	for sh: Vector4 in _safehouses:
		var dx := r.pos.x - sh.x
		var dz := r.pos.z - sh.z
		if dx * dx + dz * dz <= sh.w * sh.w and absf(r.pos.y - sh.y) < 6.0:
			r.in_safehouse = true
			break


# Walks the car-free lanes ahead of the rider to the first junction that lies
# beside a car lane again: that is where units try to re-acquire. (Path
# networks are not joined to the lane network by edges, so "beside" is a
# distance test.)
func _predict_exit(r: PlayerRec) -> void:
	r.exit_edge = -1
	var g := graph
	var e := r.edge
	if e < 0 or (r.edge_flags & RoadGraph.EF_CAR_OK) != 0:
		return
	var dir := g.sample_dir(e, r.s)
	if r.vel.x * dir.x + r.vel.z * dir.z < 0.0:
		var opp := _reverse_of(e)
		if opp >= 0:
			e = opp
	for step: int in 8:
		var n := g.edge_to(e)
		var back := g.edge_from(e)
		var np := g.node_position(n)
		if g.nearest_edge_fast(np, RoadGraph.MASK_CAR, tuning.roadside_reach_m + 5.0) and g.is_car_lane(g.near_edge) \
				and (g.edge_flags(g.near_edge) & RoadGraph.EF_JUNCTION) == 0:
			r.exit_edge = g.near_edge
			r.exit_s = g.near_s
			r.exit_pos = np
			return
		var end_dir := g.sample_dir(e, g.edge_length(e))
		var best := -1
		var best_dot := -2.0
		for o: int in g.out_edges(n):
			if g.edge_to(o) == back or g.is_car_lane(o):
				continue
			var d := g.sample_dir(o, 0.0).dot(end_dir)
			if d > best_dot:
				best_dot = d
				best = o
		if best < 0:
			return
		e = best


func _reverse_of(e: int) -> int:
	var g := graph
	var opp := g.edge_opposite(e)
	if opp >= 0:
		return opp
	var a := g.edge_from(e)
	for o: int in g.out_edges(g.edge_to(e)):
		if g.edge_to(o) == a:
			return o
	return -1


func _check_red_light(r: PlayerRec, prev: int, cur: int) -> void:
	var g := graph
	if (g.edge_flags(prev) & RoadGraph.EF_SIGNAL) == 0 or g.edge_from(cur) != g.edge_to(prev):
		return
	var c := g.edge_signal(prev)
	if c < 0 or r.speed < 2.0:
		return
	if ctx.signal_state(c, prev) == WorldContext.SIG_RED:
		_offence(r, &"red_light")


# ---------------------------------------------------------------- offences ---

func _public_road(r: PlayerRec) -> bool:
	return r.edge >= 0 and r.edge_kind != RoadGraph.KIND_TRAIL and r.edge_dist < 12.0


func _continuous_offences(r: PlayerRec) -> void:
	if not r.seen:
		return
	var st := ctx.player_state_at(r.index)
	if bool(st.get(&"in_venue", false)):
		return
	var t := tuning
	# Speeding against the limit of the lane the rider is on.
	if r.edge >= 0 and r.speed >= t.speeding_min_speed and r.edge_dist < 12.0:
		var over := r.speed - graph.edge_speed_limit(r.edge)
		if over >= t.speeding_major_margin:
			_offence(r, &"speeding_major")
		elif over >= t.by_heat_f(t.speeding_margin, r.heat):
			_offence(r, &"speeding")
	if _public_road(r):
		if r.speed >= t.stunt_min_speed and (bool(st.get(&"wheelie", false)) or bool(st.get(&"airborne", false)) \
				or bool(st.get(&"stunting", false))):
			_offence(r, &"stunt")
		if bool(st.get(&"on_footpath", false)) or (r.edge_kind == RoadGraph.KIND_FOOTPATH and r.edge_dist < 1.5):
			if r.speed > 3.0:
				_offence(r, &"footpath")
		if r.edge_kind == RoadGraph.KIND_ROAD and r.speed > 1.0:
			var unreg: bool = st.get(&"unregistered", int(st.get(&"bike_tier", 1)) >= t.unregistered_tier)
			if unreg and ((r.edge_flags & RoadGraph.EF_ARTERIAL) != 0 or bool(st.get(&"in_cbd", false))):
				_offence(r, &"unregistered")


## World events (wire WorldContext.report_event to this, see docs/POLICE.md).
## Understood kinds and data keys:
##   &"stunt"      { player }                      a scored street stunt
##   &"collision"  { player, with, impact }        with: &"traffic" | &"pedestrian" | &"police" | &"prop"
##   &"red_light"  { player }
##   &"near_miss"  { player }
##   &"crash"      { player }                      the rider is down
func on_event(kind: StringName, pos: Vector3, data: Dictionary) -> void:
	var pid := int(data.get(&"player", data.get("player", 0)))
	var r: PlayerRec = _recs.get(pid)
	if r == null:
		return
	if bool(ctx.player_state(pid).get(&"in_venue", false)):
		return
	match kind:
		&"stunt":
			if r.seen and (r.edge < 0 or _public_road(r)):
				_offence(r, &"stunt")
		&"red_light":
			if r.seen:
				_offence(r, &"red_light")
		&"near_miss":
			if r.seen:
				_offence(r, &"near_miss")
		&"collision":
			var with := StringName(str(data.get(&"with", data.get("with", "prop"))))
			var impact := float(data.get(&"impact", data.get("impact", 0.0)))
			var okind := StringName("collision_" + String(with))
			if not tuning.offences.has(okind):
				okind = &"collision_prop"
			if with == &"police" or r.seen:
				_offence(r, okind)
			elif impact >= tuning.public_report_min_impact and r.heat == 0 \
					and _rng.randf() < tuning.public_report_chance:
				# Phoned in: nobody saw it, so the search starts at the crash site.
				_offence(r, &"public_report")
				r.last_seen = pos
				r.last_seen_ms = now_ms
				pursuit.report_sighting(pursuit.get_group_id(pid), pos, now_ms)
		&"crash":
			if r.heat > 0 and r.nearest_unit_m <= tuning.crash_bust_range_m:
				_bust(r)


## Offence reported by the police AI itself (e.g. &"boxin_escaped").
func report_offence(player_id: int, kind: StringName) -> void:
	var r: PlayerRec = _recs.get(player_id)
	if r != null:
		_offence(r, kind)


func _offence(r: PlayerRec, kind: StringName) -> void:
	var spec: Array = tuning.offences.get(kind, [])
	if spec.is_empty():
		return
	if time_s < float(r.next_ok.get(kind, -1.0)):
		return
	r.next_ok[kind] = time_s + float(spec[2])
	var sev := float(spec[0])
	r.severity += sev
	r.offence_score += sev
	var want := maxi(r.heat, int(spec[1]))
	var thr := tuning.severity_threshold
	for level: int in range(PursuitState.MAX_HEAT, 0, -1):
		if r.severity >= thr[level]:
			want = maxi(want, level)
			break
	_log("offence", r.id, r.seen_unit if r.seen else 0, int(sev * 100.0), String(kind))
	offence_committed.emit(r.id, kind, sev, r.seen_unit if r.seen else 0)
	if r.seen:
		for u: PoliceUnit in units:
			if u.id == r.seen_unit:
				u.offence_seen(r.id)
				break
	_set_heat(r, want, kind)


func _begin(r: PlayerRec) -> void:
	r.status = Status.SEEN
	r.pursuit_time = 0.0
	r.peak_heat = 0
	r.unseen_s = 0.0
	r.bust_t = 0.0
	r.box_t = 0.0
	r.last_seen = r.pos
	r.last_seen_vel = r.vel
	r.last_seen_ms = now_ms


func _reset(r: PlayerRec) -> void:
	r.status = Status.NONE
	r.severity = 0.0
	r.level_time = 0.0
	r.unseen_s = 0.0
	r.bust_t = 0.0
	r.box_t = 0.0
	r.offence_score = 0.0
	r.next_ok.clear()


func _set_heat(r: PlayerRec, level: int, reason: StringName) -> void:
	level = clampi(level, 0, PursuitState.MAX_HEAT)
	var old := r.heat
	if level == old:
		return
	r.heat = level
	r.level_time = 0.0
	if level > 0:
		r.severity = maxf(r.severity, tuning.by_heat_f(tuning.severity_threshold, level))
		if level < old:
			r.severity = tuning.by_heat_f(tuning.severity_threshold, level)
		if old == 0:
			_begin(r)
		r.peak_heat = maxi(r.peak_heat, level)
	pursuit.set_heat(r.id, level)
	if old == 0 and level > 0:
		pursuit.report_sighting(pursuit.get_group_id(r.id), r.last_seen, now_ms)
		_log("start", r.id, pursuit.get_group_id(r.id), level)
		pursuit_started.emit(r.id, pursuit.get_group_id(r.id))
		status_changed.emit(r.id, r.status)
	_log("heat", r.id, old, level, String(reason))
	heat_changed.emit(r.id, old, level, reason)


# ----------------------------------------------------------------- pursuit ---

func _update_pursuit(r: PlayerRec, dt: float, _was_seen: bool) -> void:
	var t := tuning
	r.pursuit_time += dt
	# Ground units close by (bust rules).
	var near := 0
	var nearest2 := 1e18
	var box2 := t.box_range_m * t.box_range_m
	for u: PoliceUnit in units:
		if not u.on_duty or u.kind == PoliceUnit.Kind.HELI:
			continue
		var dx := u.gx - r.pos.x
		var dz := u.gz - r.pos.z
		var d2 := dx * dx + dz * dz
		if absf(u.gy - r.pos.y) > 5.0:
			continue
		if d2 < nearest2:
			nearest2 = d2
		if d2 <= box2:
			near += 1
	r.near_units = near
	r.nearest_unit_m = sqrt(nearest2)
	if r.speed < t.bust_speed and r.nearest_unit_m <= t.bust_range_m:
		r.bust_t += dt
	else:
		r.bust_t = maxf(0.0, r.bust_t - dt * 2.0)
	if r.speed < t.box_speed and near >= 2:
		r.box_t += dt
	else:
		r.box_t = maxf(0.0, r.box_t - dt * 2.0)
	if r.bust_t >= t.bust_time_s or r.box_t >= t.box_time_s:
		_bust(r)
		return
	var h := r.heat
	if r.seen:
		if r.status != Status.SEEN:
			var from_cooldown := r.status == Status.COOLDOWN
			r.status = Status.SEEN
			_log("reacquired", r.id, r.seen_unit)
			reacquired.emit(r.id, r.seen_unit)
			status_changed.emit(r.id, r.status)
			if from_cooldown and t.cooldown_reacquire_drop > 0:
				_set_heat(r, maxi(1, h - t.cooldown_reacquire_drop), &"stood_down")
				h = r.heat
		r.unseen_s = 0.0
		r.last_seen = r.pos
		r.last_seen_vel = r.vel
		r.last_seen_ms = now_ms
		pursuit.report_sighting(pursuit.get_group_id(r.id), r.pos, now_ms)
		if r.speed > t.bust_speed and h < PursuitState.MAX_HEAT:
			r.level_time += dt
			if r.level_time >= t.by_heat_f(t.escalate_after_s, h) / maxf(t.difficulty, 0.25):
				_set_heat(r, h + 1, &"evading")
		return
	r.unseen_s += dt * (t.cover_evade_mult if r.off_network else 1.0)
	var k := maxf(t.difficulty, 0.25)
	var lose := t.by_heat_f(t.lose_s, h)
	var search := lose + t.by_heat_f(t.search_s, h) * k
	var total := search + t.by_heat_f(t.cooldown_s, h) * k
	if r.status == Status.SEEN and r.unseen_s >= lose:
		r.status = Status.SEARCHING
		_log("lost", r.id, int(r.last_seen.x), int(r.last_seen.z))
		lost_sight.emit(r.id, r.last_seen)
		status_changed.emit(r.id, r.status)
	if r.status == Status.SEARCHING and r.unseen_s >= search:
		r.status = Status.COOLDOWN
		_log("cooldown", r.id)
		status_changed.emit(r.id, r.status)
	if r.in_safehouse and r.unseen_s >= t.safehouse_min_unseen_s:
		_escape(r, &"safehouse")
	elif r.status == Status.COOLDOWN and r.unseen_s >= total:
		_escape(r, &"evaded")


func _escape(r: PlayerRec, how: StringName) -> void:
	var cash := tuning.escape_bonus(r.peak_heat, r.pursuit_time)
	var mult := tuning.by_heat_f(tuning.escape_multiplier, r.peak_heat)
	var old := r.heat
	r.heat = 0
	_reset(r)
	pursuit.set_heat(r.id, 0)
	_log("escaped", r.id, cash, int(mult * 100.0), String(how))
	heat_changed.emit(r.id, old, 0, how)
	status_changed.emit(r.id, Status.NONE)
	escaped.emit(r.id, cash, mult)


func _bust(r: PlayerRec) -> void:
	var fine := tuning.fine_for(r.heat)
	var old := r.heat
	r.heat = 0
	_reset(r)
	pursuit.set_heat(r.id, 0)
	_log("busted", r.id, fine)
	heat_changed.emit(r.id, old, 0, &"busted")
	status_changed.emit(r.id, Status.NONE)
	busted.emit(r.id, fine)


func _sync_group_states() -> void:
	if pursuit.group_count() == 0:
		return
	_group_status.clear()
	for r: PlayerRec in _rec_list:
		if r.heat <= 0:
			continue
		var gid := pursuit.get_group_id(r.id)
		var cur: int = _group_status.get(gid, Status.COOLDOWN)
		_group_status[gid] = mini(cur, r.status)
	for gid: int in _group_status:
		var st: int = _group_status[gid]
		pursuit.set_group_state(gid, PursuitState.GroupState.PURSUIT if st <= Status.SEEN
				else (PursuitState.GroupState.SEARCH if st == Status.SEARCHING else PursuitState.GroupState.COOLDOWN))


# --------------------------------------------------------- AI notifications --

func notify_dispatch(group_id: int, unit: PoliceUnit) -> void:
	_log("dispatch", group_id, unit.kind, unit.role)
	unit_dispatched.emit(group_id, unit.id, unit.type, unit.role)


func notify_release(group_id: int, unit: PoliceUnit) -> void:
	_log("release", group_id, unit.kind)
	unit_released.emit(group_id, unit.id)


func notify_stuck(group_id: int, unit: PoliceUnit, heading: Vector3) -> void:
	_log("stuck", group_id, unit.kind, int(unit.gx), String.num(unit.gz, 0))
	unit_stuck.emit(group_id, unit.id, Vector3(unit.gx, unit.gy, unit.gz), heading)


func notify_roadblock(group_id: int, pos: Vector3, placed: bool, bypassed: bool = false) -> void:
	_log("roadblock", group_id, 1 if placed else 0, int(pos.x), String.num(pos.z, 0))
	if placed:
		roadblock_placed.emit(group_id, pos)
	else:
		roadblock_removed.emit(group_id, pos, bypassed)


func _log(what: String, a: int = 0, b: int = 0, c: int = 0, d: String = "") -> void:
	if log_enabled:
		event_log.append("%d|%s|%d|%d|%d|%s" % [tick_count, what, a, b, c, d])

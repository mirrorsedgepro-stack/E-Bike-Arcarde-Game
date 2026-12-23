class_name PoliceUnit
extends NpcAgent
## Base of every police agent: headless, deterministic, kinematic.
##
## Ground units drive a "carrot" along road-graph lanes (edge + arc length)
## and the body chases the carrot at the commanded speed, which gives smooth
## arcs through junctions and bounds the per-tick displacement by speed * dt.
## Speed is limited by the class accel / brake / lateral-accel figures with a
## curvature preview along the route. Next to the rider they switch to
## FORMATION driving in the rider's lane frame (pace behind, beside, ahead)
## with explicit clearance rules: a unit never closes the last metres to a
## two-wheeler on purpose (no PIT, no brake checks).
##
## Orders come from the PursuitCoordinator (or the director for ambient
## patrols); sensing results come from HeatSystem.

enum Kind { PATROL, HWP, BIKE, HELI, ROADBLOCK }
enum Order { PATROL, GOTO, CHASE, WANDER, STATIC, RETURN, AIR }
enum Role { NONE, CHASER, BOX_AHEAD, BOX_SIDE, FLANKER, BLOCKER, HOLDER, SEARCHER, AIR }

const PREVIEW: Array[float] = [8.0, 16.0, 28.0, 44.0, 68.0, 100.0, 140.0]

# --- identity / wiring -------------------------------------------------------
var kind := Kind.PATROL
var on_duty := false               ## spawned, sensing, counts for bust rules
var director: PoliceDirector
var heat: HeatSystem
var graph: RoadGraph
var tuning: PoliceTuning
var ctx: WorldContext
var rng := RandomNumberGenerator.new()

# --- orders --------------------------------------------------------------------
var group_id := 0
var role := Role.NONE
var order := Order.PATROL
var target_id := 0
var form_ahead := 0.0              ## CHASE: formation slot, metres ahead of the rider
var form_lateral := 0.0            ## metres to the rider's right
var box_slow := false              ## CHASE: front car of a box-in, slows down once in position
var goal_edge := -1
var goal_s := 0.0
var goal_pos := Vector3.ZERO
var goal_stop := false
var goal_speed := 0.0              ## 0 = class maximum
var arrived := false
var stuck := false                 ## holding at the mouth of a lane it cannot enter
var siren := false
var lights := false
var released_s := 0.0
var spawn_tick := 0
var seen_tick: Dictionary = {}     ## player id -> HeatSystem tick of the last sighting
var retarget_to := 0               ## set when this unit witnesses an offence
var retarget_tick := 0
var teleport_ticks := 0            ## director: new id after re-homing, clients snap
var post_s := 0.0                  ## time spent holding a laneway mouth

# --- class figures ---------------------------------------------------------------
var max_speed := 40.0
var accel := 4.0
var brake := 8.0
var lat_accel := 6.5
var length := 4.8
var width := 1.85
var kind_mask := RoadGraph.MASK_CAR
var require_flags := RoadGraph.EF_CAR_OK

# --- kinematic state ---------------------------------------------------------------
var pos := Vector3.ZERO
var v := 0.0
var heading := Vector3(0.0, 0.0, -1.0)
var edge := -1                     ## carrot lane
var s := 0.0                       ## carrot arc length
var route := PackedInt32Array()
var route_i := 0
var in_formation := false
var box_v := 0.0
var box_locked := false
var _replan_t := 0.0
var _uturn_t := 0.0
var stat_uturns := 0
var _path_fail_t := 0.0
var _plan_goal := -1
var _siren_t := 0.0
var _prev_v := 0.0
var _wait_t := 0.0
var _queue_v := 1e9
var _preview_v := -1.0


func configure(p_kind: int, p_director: PoliceDirector) -> void:
	kind = p_kind
	director = p_director
	heat = p_director.heat
	graph = p_director.graph
	tuning = p_director.tuning
	ctx = p_director.ctx
	var sp: Array = tuning.specs[kind]
	max_speed = sp[0]
	accel = sp[1]
	brake = sp[2]
	lat_accel = sp[3]
	length = sp[4]
	width = sp[5]
	match kind:
		Kind.PATROL: type = NetProtocol.NPC_POLICE_CAR
		Kind.HWP: type = NetProtocol.NPC_POLICE_HWP
		Kind.BIKE:
			type = NetProtocol.NPC_POLICE_BIKE
			kind_mask = RoadGraph.MASK_ALL
			require_flags = 0
		Kind.HELI: type = NetProtocol.NPC_POLICE_HELI
		Kind.ROADBLOCK: type = NetProtocol.NPC_ROADBLOCK


## Puts the unit on lane `e` at arc length `at` (spawn / tests).
func place(e: int, at: float) -> void:
	edge = e
	s = clampf(at, 0.0, graph.edge_length(e))
	pos = graph.sample(e, s)
	heading = graph.sample_dir(e, s)
	heading.y = 0.0
	heading = heading.normalized() if heading.length_squared() > 0.0001 else Vector3(0.0, 0.0, -1.0)
	s = minf(s + tuning.lookahead_m, graph.edge_length(e))
	route.resize(1)
	route[0] = e
	route_i = 0
	v = 0.0
	in_formation = false
	_plan_goal = -1
	_write()


func place_free(p: Vector3, dir: Vector3) -> void:
	pos = p
	heading = dir
	edge = -1
	v = 0.0
	_write()


func reset_orders() -> void:
	group_id = 0
	role = Role.NONE
	order = Order.PATROL
	target_id = 0
	form_ahead = 0.0
	form_lateral = 0.0
	box_slow = false
	box_locked = false
	goal_edge = -1
	goal_stop = false
	goal_speed = 0.0
	arrived = false
	stuck = false
	post_s = 0.0
	siren = false
	lights = false
	retarget_to = 0
	_plan_goal = -1


# ------------------------------------------------------------------ orders ---

func order_patrol() -> void:
	if order != Order.PATROL:
		_leave_formation()
	order = Order.PATROL
	role = Role.NONE
	siren = false
	lights = false
	stuck = false
	post_s = 0.0


func order_return() -> void:
	_leave_formation()
	order = Order.RETURN
	role = Role.NONE
	group_id = 0
	target_id = 0
	siren = false
	lights = false
	stuck = false
	post_s = 0.0
	released_s = 0.0


## Drive to (edge, s). With `stop` the unit halts there and sets `arrived`.
func order_goto(e: int, at: float, stop: bool, p_role: int, speed: float = 0.0) -> void:
	if order != Order.GOTO or goal_edge != e or goal_stop != stop:
		arrived = false
		_plan_goal = -1
		_replan_t = 0.0
	if order == Order.CHASE:
		_leave_formation()
	order = Order.GOTO
	role = p_role
	if goal_edge != e or goal_s != at:
		goal_pos = graph.sample(e, at)
	goal_edge = e
	goal_s = at
	goal_stop = stop
	goal_speed = speed
	lights = true
	siren = p_role != Role.SEARCHER and p_role != Role.HOLDER


## Chase rider `pid`; close in the formation slot (ahead, lateral).
func order_chase(pid: int, p_role: int, ahead: float, lateral: float, slow: bool = false) -> void:
	if order != Order.CHASE or target_id != pid:
		_replan_t = 0.0
		_plan_goal = -1
		box_locked = false
	order = Order.CHASE
	role = p_role
	target_id = pid
	form_ahead = ahead
	form_lateral = lateral
	if slow and not box_slow:
		box_locked = false
	box_slow = slow
	stuck = false
	post_s = 0.0
	lights = true
	siren = true


func order_wander(p_role: int, speed: float) -> void:
	if order == Order.CHASE:
		_leave_formation()
	order = Order.WANDER
	role = p_role
	goal_speed = speed
	lights = true
	siren = false
	stuck = false
	post_s = 0.0


# ----------------------------------------------------------------- sensing ---

## One line-of-sight test against rider record `r` (called by HeatSystem).
func sense(r: HeatSystem.PlayerRec, hs: HeatSystem) -> bool:
	var t := hs.tuning
	var rng_m := t.pursuit_sight_range_m
	if r.heat == 0:
		var tod := hs.ctx.time_of_day
		rng_m = t.witness_range_night_m if (tod >= 20.0 or tod < 5.5) else t.witness_range_m
	var dx := r.pos.x - gx
	var dz := r.pos.z - gz
	if dx * dx + dz * dz > rng_m * rng_m:
		return false
	hs.los_tests += 1
	return hs.ctx.line_of_sight(Vector3(gx, gy + t.eye_height_m, gz), Vector3(r.pos.x, r.pos.y + t.eye_height_m, r.pos.z))


func sees(pid: int) -> bool:
	return heat.tick_count - int(seen_tick.get(pid, -1000000)) <= heat.sense_period


## HeatSystem: this unit just witnessed an offence by `pid` (distraction).
func offence_seen(pid: int) -> void:
	retarget_to = pid
	retarget_tick = heat.tick_count


func dist_to(p: Vector3) -> float:
	var dx := p.x - pos.x
	var dz := p.z - pos.z
	return sqrt(dx * dx + dz * dz)


# -------------------------------------------------------------------- tick ---

func _spawn(_world: NpcWorld, _rng: RandomNumberGenerator) -> void:
	pass


func _despawn() -> void:
	on_duty = false


func _tick(dt: float, _world: NpcWorld) -> void:
	if not on_duty:
		return
	_prev_v = v
	if order == Order.RETURN and released_s < tuning.release_hold_s and kind != Kind.ROADBLOCK and _slow_rider_near():
		# Just released next to a slow / stopped rider (a bust): stay put,
		# lights on, instead of pulling away past them.
		released_s += dt
		lights = true
		v = maxf(0.0, v - brake * dt)
		pos.x += heading.x * v * dt
		pos.z += heading.z * v * dt
		_write()
		return
	if order == Order.RETURN and lights:
		lights = false
	match order:
		Order.PATROL, Order.RETURN:
			_tick_patrol(dt)
		Order.WANDER:
			_tick_wander(dt)
		Order.GOTO:
			_tick_goto(dt)
		Order.CHASE:
			_tick_chase(dt)
		Order.STATIC:
			v = 0.0
	if order == Order.RETURN:
		released_s += dt
	if siren:
		_siren_t -= dt
		if _siren_t <= 0.0:
			_siren_t = 1.0
			director.siren_ping(self)
	_write()


func _write() -> void:
	gx = pos.x
	gy = pos.y
	gz = pos.z
	yaw = atan2(-heading.x, -heading.z)
	speed = v
	var f := 0
	if lights:
		f |= NetProtocol.NF_LIGHTS
	if siren:
		f |= NetProtocol.NF_SIREN
	if v < _prev_v - 0.04:
		f |= NetProtocol.NF_BRAKE
	if teleport_ticks > 0:
		teleport_ticks -= 1
		f |= NetProtocol.NF_TELEPORT
	flags = f
	state = (order & 0x0F) | ((role & 0x0F) << 4)


func _slow_rider_near() -> bool:
	var rr := tuning.release_hold_range_m * tuning.release_hold_range_m
	var ps := heat.players()
	for i: int in ps.size():
		var r := ps[i]
		var dx := r.pos.x - pos.x
		var dz := r.pos.z - pos.z
		if dx * dx + dz * dz <= rr and r.speed < tuning.stopped_exit_speed and absf(r.pos.y - pos.y) < 4.0:
			return true
	return false


## Speed envelope around riders (PoliceTuning.approach_*): the closer to a
## rider this unit is, the nearer its speed must be to the rider's own, down
## to a crawl inside `approach_radius_m`. A unit that already has the rider
## behind it is free to pull away. Applies to every way of moving (route,
## formation, free steering).
func _rider_envelope(target: float) -> float:
	var t := tuning
	var pursuing := group_id != 0 or order == Order.CHASE
	var r0 := t.bike_approach_radius_m if kind == Kind.BIKE else t.approach_radius_m
	var past := -(length * 0.5 + 1.0)
	var k := 2.0 * brake * 0.6
	var hw := width * 0.5 + 2.0
	var hx := heading.x
	var hz := heading.z
	var ps := heat.players()
	for i: int in ps.size():
		var r := ps[i]
		var relx := r.pos.x - pos.x
		var relz := r.pos.z - pos.z
		var d2 := relx * relx + relz * relz
		if d2 > 3600.0 or absf(r.pos.y - pos.y) > 4.0:
			continue
		if relx * hx + relz * hz < past:
			continue
		var creep := t.approach_creep
		if not pursuing and absf(relz * hx - relx * hz) > hw:
			creep = t.pass_speed       # driving by, rider clear of the swept path
		var rs := r.speed
		var c := rs + 2.0 * maxf(0.0, rs - t.stopped_enter_speed) + sqrt(creep * creep + k * maxf(0.0, sqrt(d2) - r0))
		if c < target:
			target = c
	return target


func _tick_patrol(dt: float) -> void:
	if edge < 0:
		return
	var g := graph
	var limit := g.edge_speed_limit(edge) * tuning.patrol_speed_factor
	var stop_d := 1e9
	# Lawful driving: hold the stop line on red.
	var fl := g.edge_flags(edge)
	if (fl & RoadGraph.EF_SIGNAL) != 0 and heat.has_signals:
		var d_end := g.edge_length(edge) - s + tuning.lookahead_m
		if d_end < 45.0:
			var c := g.edge_signal(edge)
			if c >= 0 and ctx.signal_state(c, edge) != WorldContext.SIG_GREEN:
				stop_d = maxf(0.0, d_end - tuning.lookahead_m - 1.5)
	_drive_route(dt, limit, stop_d, true)


func _tick_wander(dt: float) -> void:
	if edge < 0:
		return
	_drive_route(dt, goal_speed if goal_speed > 0.0 else 12.0, 1e9, true)


func _tick_goto(dt: float) -> void:
	if edge < 0:
		return
	# Close enough counts (the goal may be a few metres behind on a one-way lane).
	if not arrived:
		var gx2 := goal_pos.x - pos.x
		var gz2 := goal_pos.z - pos.z
		if gx2 * gx2 + gz2 * gz2 < (49.0 if goal_stop else 100.0) and absf(goal_pos.y - pos.y) < 4.0:
			arrived = true
	if arrived and goal_stop:
		v = maxf(0.0, v - brake * dt)
		pos.x += heading.x * v * dt
		pos.z += heading.z * v * dt
		return
	_replan_t -= dt
	if _plan_goal != goal_edge and _replan_t <= 0.0:
		_plan(goal_edge)
		_replan_t = tuning.replan_s
	var stop_d := 1e9
	if edge == goal_edge and _plan_goal == goal_edge:
		var d := goal_s - s
		if goal_stop:
			stop_d = maxf(0.0, d) + maxf(0.0, pos.distance_to(graph.sample(edge, s)) - 1.0)
			if d <= 0.5 and v < 0.6:
				arrived = true
		elif d <= 2.0:
			arrived = true
	elif goal_stop and route_i + 1 < route.size() and route[route.size() - 1] == goal_edge and route.size() - route_i <= 3:
		# Final approach over the last lanes: sum up the distance.
		var d2 := graph.edge_length(edge) - s
		for i: int in range(route_i + 1, route.size() - 1):
			d2 += graph.edge_length(route[i])
		stop_d = d2 + goal_s
	var cap := goal_speed if goal_speed > 0.0 else max_speed
	if goal_stop:
		# The goal may be on another lane of the same street: slow down nearby
		# so that "close enough" ends in a short stop.
		var gd := dist_to(goal_pos)
		if gd < 60.0:
			cap = minf(cap, sqrt(16.0 + 2.0 * brake * 0.6 * maxf(0.0, gd - 6.0)))
	_drive_route(dt, cap, stop_d, false)


func _tick_chase(dt: float) -> void:
	var r := heat.get_rec(target_id)
	if r == null or r.heat <= 0:
		_tick_wander(dt)
		return
	if _formation_ok(r):
		_drive_formation(dt, r)
		return
	if in_formation:
		_leave_formation()
	if edge < 0:
		return
	_replan_t -= dt
	var cap := max_speed
	var wait := false
	if sees(target_id):
		var relx := r.pos.x - pos.x
		var relz := r.pos.z - pos.z
		var lon := relx * heading.x + relz * heading.z
		var lat := relz * heading.x - relx * heading.z
		var rv := r.vel.x * heading.x + r.vel.z * heading.z
		if lon < -1.0 and absf(lat) < 9.0 and rv > 2.0 and r.reachable:
			# The rider is coming up behind us on this street: ease off and let
			# them come (the formation takes over) instead of going round the block.
			wait = true
			cap = maxf(3.0, rv - 5.0)
		else:
			# Close the gap without overrunning the rider.
			var d := sqrt(relx * relx + relz * relz)
			var away := maxf(0.0, rv)
			cap = minf(cap, sqrt(away * away + 2.0 * brake * maxf(0.0, d - tuning.follow_gap_m - tuning.lookahead_m)))
	# Only what the police know: the lane the rider was last SEEN on.
	var dest := _chase_dest(r)
	# Quarry behind us on a two-way street: turn round instead of driving
	# round the block (lanes are one-way; a lap of the block takes 20+ s).
	_uturn_t -= dt
	if not wait and _uturn_t <= 0.0 and tuning.uturn_enabled and kind != Kind.ROADBLOCK:
		var bx := r.last_seen.x - pos.x
		var bz := r.last_seen.z - pos.z
		var blon := bx * heading.x + bz * heading.z
		if blon < -tuning.uturn_behind_m and absf(bz * heading.x - bx * heading.z) < -blon * 1.5 \
				and (graph.edge_flags(edge) & RoadGraph.EF_JUNCTION) == 0:
			var opp := graph.edge_opposite(edge)
			if opp >= 0 and (graph.edge_flags(opp) & require_flags) == require_flags and graph.is_car_lane(opp):
				if v > tuning.uturn_speed:
					cap = minf(cap, tuning.uturn_speed * 0.8)
				else:
					graph.project_on_edge(opp, pos)
					edge = opp
					s = minf(graph.near_s + 2.0, graph.edge_length(opp))
					route.resize(1)
					route[0] = opp
					route_i = 0
					_plan_goal = -1
					_replan_t = 0.0
					_uturn_t = tuning.uturn_cooldown_s
					stat_uturns += 1
	if not wait and dest >= 0 and _replan_t <= 0.0 and (dest != _plan_goal or route_i >= route.size() - 1):
		_replan_t = tuning.replan_s
		if _plan(dest) and route.size() - route_i > 10:
			_replan_t = tuning.replan_s * 2.0      # a long way off: search less often
	_drive_route(dt, cap, 1e9, false)


func _chase_dest(r: HeatSystem.PlayerRec) -> int:
	return r.known_car_edge


# ------------------------------------------------------------ route driving ---

func _plan(dest: int) -> bool:
	if dest < 0 or edge < 0:
		return false
	if dest == edge:
		_plan_goal = dest
		route.resize(1)
		route[0] = edge
		route_i = 0
		return true
	# Nearly there and the destination moved on by one lane (a rider riding
	# on): extend the route instead of searching again. (Far away a fresh
	# search is worth it: the best way in changes with the rider's position.)
	var n := route.size()
	if _plan_goal >= 0 and n > 0 and route[n - 1] == _plan_goal and route_i < n and n - route_i <= 4 \
			and graph.edge_from(dest) == graph.edge_to(_plan_goal) \
			and (graph.edge_flags(dest) & require_flags) == require_flags and n < 96:
		route.append(dest)
		_plan_goal = dest
		return true
	if heat.time_s < _path_fail_t:
		return false
	# One search per tick for the whole force (a search costs up to a few ms).
	if director.path_tick == heat.tick_count:
		_replan_t = 0.0
		return false
	director.path_tick = heat.tick_count
	var t0 := Time.get_ticks_usec()
	var p := graph.find_path(edge, dest, kind_mask, true, require_flags)
	director.stat_paths += 1
	director.usec_paths += Time.get_ticks_usec() - t0
	if p.is_empty():
		_path_fail_t = heat.time_s + 3.0
		return false
	_plan_goal = dest
	route = p
	route_i = 0
	return true


# Picks the lane after the current one when the route runs out.
func _auto_next(random_turns: bool) -> int:
	var g := graph
	var outs := g.out_edges(g.edge_to(edge))
	var best := -1
	var best_score := -1e9
	var end_dir := g.sample_dir(edge, g.edge_length(edge))
	for o: int in outs:
		if ((kind_mask >> g.edge_kind(o)) & 1) == 0 or (g.edge_flags(o) & require_flags) != require_flags:
			continue
		var score := g.sample_dir(o, g.edge_length(o)).dot(end_dir)
		if (g.edge_flags(o) & RoadGraph.EF_DEAD_END) != 0 or g.edge_turn(o) == RoadGraph.TURN_UTURN:
			score -= 3.0
		if random_turns:
			score = score * 0.35 + rng.randf() * 1.3
		if score > best_score:
			best_score = score
			best = o
	return best


# Advances the carrot by `dist` along the route. Returns false when it cannot
# move on (dead end).
func _advance_carrot(dist: float, random_turns: bool) -> bool:
	var g := graph
	# A lane-change step of the route is taken at once.
	if route_i + 1 < route.size():
		var nx := route[route_i + 1]
		if g.edge_from(nx) != g.edge_to(edge):
			var k := s / maxf(g.edge_length(edge), 0.01)
			edge = nx
			route_i += 1
			s = k * g.edge_length(edge)
	s += dist
	var len := g.edge_length(edge)
	var guard := 0
	while s > len and guard < 8:
		guard += 1
		var nx2 := -1
		if route_i + 1 < route.size():
			nx2 = route[route_i + 1]
			route_i += 1
			if g.edge_from(nx2) != g.edge_to(edge) and route_i + 1 < route.size():
				route_i += 1
				nx2 = route[route_i]
		else:
			nx2 = _auto_next(random_turns)
			if nx2 >= 0:
				route.resize(1)
				route[0] = nx2
				route_i = 0
				_plan_goal = -1
		if nx2 < 0:
			s = len
			return false
		s -= len
		edge = nx2
		len = g.edge_length(edge)
	return true


# Highest speed that still makes the bends ahead with the class limits.
func _preview_speed() -> float:
	var g := graph
	var e := edge
	var ss := s
	var ri := route_i
	var len := g.edge_length(e)
	var prev_dir := g.sample_dir(e, ss)
	var allowed := max_speed
	var prev_d := 0.0
	var reach := v * v / (2.0 * brake) + 24.0
	var n := route.size()
	for k: int in PREVIEW.size():
		var d := PREVIEW[k]
		var adv := d - prev_d
		ss += adv
		var ended := false
		while ss > len:
			if ri + 1 >= n:
				ss = len
				ended = true
				break
			ss -= len
			ri += 1
			e = route[ri]
			len = g.edge_length(e)
		var dir := g.sample_dir(e, ss)
		var c := prev_dir.x * dir.x + prev_dir.z * dir.z
		if c < 0.9995:
			var ang := acos(clampf(c, -1.0, 1.0))
			var lim := sqrt(lat_accel * adv / ang + 2.0 * brake * prev_d)
			if lim < allowed:
				allowed = lim
		prev_dir = dir
		prev_d = d
		if ended or d > reach:
			break
	return allowed


# One step of lane following. `cap` = commanded speed, `stop_d` = distance at
# which the unit must be stationary (1e9 = none).
func _drive_route(dt: float, cap: float, stop_d: float, random_turns: bool) -> void:
	if (heat.tick_count + id) % 3 == 0 or _preview_v < 0.0:
		_preview_v = _preview_speed()
	var target := minf(cap, _preview_v)
	if stop_d < 1e8:
		target = minf(target, sqrt(2.0 * brake * 0.6 * maxf(0.0, stop_d - 0.3)))
	target = _rider_envelope(_yield_cap(target))
	if target > v:
		v = minf(target, v + accel * dt)
	else:
		v = maxf(target, v - brake * dt)
	if v < 0.0:
		v = 0.0
	var L := tuning.lookahead_m
	var cp := graph.sample(edge, s)
	var lead := Vector2(cp.x - pos.x, cp.z - pos.z).length()
	var carrot_v := v + (L - lead) * 2.0
	if stop_d < L:
		carrot_v = minf(carrot_v, stop_d * 4.0)
	if carrot_v > 0.0:
		if not _advance_carrot(carrot_v * dt, random_turns):
			_wait_t += dt
			if lead < 0.5:
				v = maxf(0.0, v - brake * dt)
	_move_body(dt)


# Never drive into a rider (any rider, not only the target) and queue behind
# a moving unit in the same lane. Riders are checked every tick, the other
# units every third tick.
func _yield_cap(target: float) -> float:
	var half := length * 0.5
	var b := brake * 0.8
	var stop_t := v / b
	var stop_d := v * v / (2.0 * b)
	var hw := width * 0.5 + 1.3
	var hx := heading.x
	var hz := heading.z
	var ps := heat.players()
	for i: int in ps.size():
		var r := ps[i]
		var relx := r.pos.x - pos.x
		var relz := r.pos.z - pos.z
		var lon := relx * hx + relz * hz
		if lon <= -1.0 or lon > stop_d + 60.0 or absf(r.pos.y - pos.y) > 3.0:
			continue
		var lat := relz * hx - relx * hz
		var rv := r.vel.x * hx + r.vel.z * hz          # rider speed along our heading
		var rl := r.vel.z * hx - r.vel.x * hz          # ... and across it
		# Where the rider will be, sideways, when we could have stopped.
		var lat2 := lat + rl * minf(stop_t + 0.6, 2.0)
		if (lat > hw and lat2 > hw) or (lat < -hw and lat2 < -hw):
			continue
		# Room left after the rider's own approach while we brake.
		var gap := lon - half - 3.0
		if rv < 0.0:
			gap += rv * (stop_t + 0.4)
		if gap > stop_d + 9.0:
			continue
		var away := maxf(0.0, rv)
		var c := sqrt(away * away + 2.0 * b * maxf(0.0, gap))
		if gap < 0.5:
			c = minf(c, maxf(0.0, away - 0.5))
		if c < target:
			target = c
	if (heat.tick_count + id) % 3 == 0:
		_queue_v = 1e9
		var us := heat.units
		for i: int in us.size():
			var o: PoliceUnit = us[i]
			if o == self or o.v < 1.5 or not o.on_duty or o.kind == Kind.HELI:
				continue
			var relx2 := o.pos.x - pos.x
			var relz2 := o.pos.z - pos.z
			var lon2 := relx2 * hx + relz2 * hz
			if lon2 <= 0.0 or lon2 > stop_d + half + 9.0:
				continue
			var lat2 := relz2 * hx - relx2 * hz
			if lat2 > 1.6 or lat2 < -1.6 or o.heading.x * hx + o.heading.z * hz < 0.5 or absf(o.pos.y - pos.y) > 3.0:
				continue
			var c2 := sqrt(o.v * o.v + 2.0 * b * maxf(0.0, lon2 - half - o.length * 0.5 - 2.0))
			if c2 < _queue_v:
				_queue_v = c2
	return minf(target, _queue_v)


func _move_body(dt: float) -> void:
	var cp := graph.sample(edge, s)
	var dx := cp.x - pos.x
	var dz := cp.z - pos.z
	var d := sqrt(dx * dx + dz * dz)
	if d > 0.05:
		var step := minf(v * dt, d)
		if d > 0.6:
			heading.x = dx / d
			heading.z = dz / d
		pos.x += dx / d * step
		pos.z += dz / d * step
	pos.y = move_toward(pos.y, cp.y, maxf(v, 2.0) * dt)


# --------------------------------------------------------------- formation ---

func _formation_ok(r: HeatSystem.PlayerRec) -> bool:
	if kind == Kind.BIKE:
		return false
	if not r.reachable or r.car_edge < 0 or not r.seen or not sees(r.id):
		return false
	var range_m := tuning.formation_range_m * (1.3 if in_formation else 1.0)
	var dx := r.pos.x - pos.x
	var dz := r.pos.z - pos.z
	if dx * dx + dz * dz > range_m * range_m or absf(r.pos.y - pos.y) > 4.0:
		return false
	var tdir := graph.sample_dir(r.car_edge, r.car_s)
	var lat := -dx * -tdir.z + -dz * tdir.x
	if absf(lat) > 9.0:
		return false
	# Only while driving the rider's way: when the rider turns off, the cars
	# take the corner on their lanes and form up again after it.
	var along := heading.x * tdir.x + heading.z * tdir.z
	if r.vel.x * tdir.x + r.vel.z * tdir.z < -1.0:
		along = -along
	if in_formation:
		return along > 0.6 or (v < 3.0 and along > 0.0)
	# (a stopped car facing the other way drives round instead of pivoting)
	return along > 0.75 or (v < 3.0 and along > 0.3)


func _drive_formation(dt: float, r: HeatSystem.PlayerRec) -> void:
	var t := tuning
	var tdir := graph.sample_dir(r.car_edge, r.car_s)
	tdir.y = 0.0
	var tv := r.vel.x * tdir.x + r.vel.z * tdir.z
	var flipped := tv < -1.0
	if flipped:
		tdir = -tdir
		tv = -tv
	var rx := -tdir.z
	var rz := tdir.x
	var relx := pos.x - r.pos.x
	var relz := pos.z - r.pos.z
	var lon := relx * tdir.x + relz * tdir.z
	var lat := relx * rx + relz * rz
	if not in_formation:
		in_formation = true
		box_locked = false
		# speed along the lane (the body may still be turning in)
		v *= clampf(heading.x * tdir.x + heading.z * tdir.z, 0.0, 1.0)
	var lon_goal := form_ahead
	var lat_goal := form_lateral
	var half := length * 0.5
	var clear_side := t.side_gap_m - 0.5
	# Coming up to a junction (or in one): cars alongside hang back so that a
	# rider who turns passes in front of them, not into them.
	if absf(lat_goal) >= clear_side and lon_goal > -(half + 3.5):
		var to_end := graph.edge_length(r.car_edge) - r.car_s
		if flipped:
			to_end = r.car_s
		if to_end < 14.0 + 2.0 * tv or (graph.edge_flags(r.car_edge) & RoadGraph.EF_JUNCTION) != 0:
			lon_goal = -(half + 3.5)
	# Passing rule: to get past the rider, move out to the side first and only
	# merge back once well clear ahead.
	var in_lane_ahead := lon > half + 1.5 and absf(lat) < clear_side
	if lon_goal > 0.0 and absf(lat_goal) < clear_side and lon < lon_goal - 2.5 and not in_lane_ahead:
		var side := signf(lat) if absf(lat) > 0.6 else 1.0
		lat_goal = side * t.side_gap_m
	# Never squeeze sideways into the rider while overlapping lengthwise.
	if absf(lon) < half + 2.6 and absf(lat_goal) < clear_side:
		var side2 := signf(lat) if absf(lat) > 0.3 else 1.0
		if lon_goal >= 0.0 or lon > -(half + 1.0):
			lat_goal = side2 * maxf(absf(lat), clear_side)
	# Dropping back from ahead or alongside: let the rider go by.
	var freeze_lat := false
	if lon_goal < 0.0 and lon > -(half + 2.0) and absf(lat_goal) < clear_side:
		# Hold a steady line (no sideways moves around a rider who is
		# overtaking); merge in behind once they are through.
		freeze_lat = true
	var v_des := tv + 0.9 * (lon_goal - lon)
	# Behind and in line: keep the rear gap.
	if lon < 0.0 and absf(lat) < clear_side:
		var gap := -lon - t.rear_gap_m
		v_des = minf(v_des, sqrt(maxf(tv, 0.0) * maxf(tv, 0.0) + 2.0 * brake * maxf(0.0, gap)))
		if gap < 0.0:
			v_des = minf(v_des, maxf(tv, 0.0) - 1.0)
		# Wanting to go past: wait behind until clear to the side.
		if lon_goal > lon and absf(lat_goal) >= clear_side and lon > -(half + 4.0):
			v_des = minf(v_des, tv)
	# Front car of a box-in: once in position, slow down gently.
	if box_slow:
		if not box_locked and lon >= lon_goal - 2.5 and absf(lat) < 1.0:
			box_locked = true
			box_v = maxf(tv, v)
		if box_locked:
			box_v = maxf(0.0, box_v - t.box_decel * dt)
			v_des = minf(v_des, box_v)
			if lon < half or absf(lat) > clear_side + 0.6:
				box_locked = false     # the rider got past or changed lanes
	# Never reverse toward a rider behind us.
	var v_min := -2.0 if tv < 3.0 else 0.0
	if lon > 0.0 and absf(lat) < clear_side and lon < half + 8.0:
		v_min = 0.0
	v_des = clampf(v_des, v_min, max_speed)
	if v_des > 0.0:
		v_des = _rider_envelope(v_des)
	# In the rider's lane ahead of them: gentle braking only (no brake checks).
	var dec := brake
	if lon > 0.0 and absf(lat) < clear_side:
		dec = t.box_decel
	if v_des > v:
		v = minf(v_des, v + accel * dt)
	else:
		v = maxf(v_des, v - dec * dt)
	var lat_rate := minf(0.25 * absf(v), 3.0)
	var dlat := clampf(lat_goal - lat, -lat_rate * dt, lat_rate * dt)
	if freeze_lat:
		dlat = 0.0
	var mx := tdir.x * v * dt + rx * dlat
	var mz := tdir.z * v * dt + rz * dlat
	pos.x += mx
	pos.z += mz
	pos.y = move_toward(pos.y, r.pos.y, 3.0 * dt)
	if v > 0.5:
		# Nose along the lane, yawed by the sideways motion (at most ~35 deg,
		# so that slow lateral corrections do not spin the car).
		var fwd := maxf(v, 4.5) * dt
		var hx := tdir.x * fwd + rx * dlat
		var hz := tdir.z * fwd + rz * dlat
		var ml := sqrt(hx * hx + hz * hz)
		if ml > 0.0001:
			heading.x = lerpf(heading.x, hx / ml, 0.2)
			heading.z = lerpf(heading.z, hz / ml, 0.2)
			var hl := sqrt(heading.x * heading.x + heading.z * heading.z)
			if hl > 0.001:
				heading.x /= hl
				heading.z /= hl


# Back onto the lane graph after formation / free driving.
func _leave_formation() -> void:
	if not in_formation:
		return
	in_formation = false
	box_locked = false
	_reanchor()


func _reanchor() -> void:
	var g := graph
	var found := -1
	var at := 0.0
	if g.nearest_edge_fast(pos, kind_mask, 30.0):
		var e := g.near_edge
		at = g.near_s
		if (g.edge_flags(e) & require_flags) == require_flags:
			found = e
			# Prefer the lane running our way.
			var d := g.sample_dir(e, at)
			if d.x * heading.x + d.z * heading.z < -0.2:
				var opp := g.edge_opposite(e)
				if opp >= 0 and (g.edge_flags(opp) & require_flags) == require_flags:
					g.project_on_edge(opp, pos)
					found = opp
					at = g.near_s
	if found < 0:
		var r := heat.get_rec(target_id)
		if r != null and r.known_car_edge >= 0:
			found = r.known_car_edge
			g.project_on_edge(found, pos)
			at = g.near_s
	if found < 0:
		return
	edge = found
	s = minf(at + tuning.lookahead_m, g.edge_length(found))
	route.resize(1)
	route[0] = found
	route_i = 0
	_plan_goal = -1
	_replan_t = 0.0

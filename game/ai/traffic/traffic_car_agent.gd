class_name TrafficCarAgent
extends NpcAgent
## Ambient left-hand traffic vehicle (car / van / bus / emergency parameter
## sets). Headless: lane-graph kinematics only, no scene tree, no physics.
## Behaviour rules and tuning: docs/TRAFFIC.md.
##
## State is primitive fields + three small fixed-size packed arrays; a tick
## in steady state allocates nothing.

const VARIANT_CAR := 0
const VARIANT_VAN := 1
const VARIANT_BUS := 2
const VARIANT_EMERGENCY := 3

const ST_DRIVE := 0
const ST_WAIT := 1          ## stopped for a line, a queue or an obstacle
const ST_YIELD := 2         ## pulled over for a siren
const ST_LANE_CHANGE := 3
const ST_DORMANT := 255     ## slot not in use (no road in the chunk / low density)

const PLAN_MAX := 12
## A* bound of the ambient "head for a destination" searches. The destination
## is in the car's own chunk; a search that needs more than this is a goal on
## another road island and used to flood the whole 150,000-edge graph (22 ms).
const ROUTE_SEARCH_LIMIT := 1500
const RES_MAX := 8
const DORMANT_Y := -1000.0

var shared: TrafficShared
var variant := VARIANT_CAR
var dormant := false
var emergency := false       ## runs a siren, may pass pulled-over cars and red lights
var siren_on := true         ## emergency only: false = drive like anyone else (tests)

# --- parameters ----------------------------------------------------------------
var p_len := 4.5
var p_width := 1.8
var p_acc := 1.9
var p_brake := 2.6
var p_headway := 1.15
var p_vfactor := 1.0

# --- kinematic state -----------------------------------------------------------
var edge := -1               ## current lane
var s := 0.0                 ## arc length of the front bumper on `edge`
var v := 0.0
var lat := 0.0               ## lateral offset from the lane centre (+ = left)
var prev_edge := -1
var lod := 0
var odometer := 0.0
var lane_error := 0.0        ## |lat| beyond intended offsets (diagnostics)
var wait_s := 0.0            ## time standing still
var fail_code := 0           ## why the last junction reservation attempt failed (diagnostics)
var stop_reason := 0         ## 0 none, 1 leader, 2 stop line, 3 obstacle, 4 siren

var _h := -1                 ## TrafficShared car handle
var _plan := PackedInt32Array()
var _plan_n := 0
var _res := PackedInt32Array()
var _res_left := PackedFloat32Array()   ## odometer when the front left the connector, < 0 before
var _res_n := 0
var _inb_e := PackedInt32Array()
var _inb_amt := PackedFloat32Array()
var _route := PackedInt32Array()
var _route_i := -1
var _rs := 1                 ## LCG state
var _acc_dt := 0.0
var _a := 0.0
var _lat_target := 0.0
var _lc_from := -1
var _lc_cool := 0.0
var _want_dir := 0           ## -1 left / +1 right: mandatory lane change
var _own_only := false
var _obs_gap := INF
var _obs_v := 0.0
var _obs_phase := 0
var _yield_t := 0.0
var _horn_t := 0.0
var _horn_cool := 0.0
var _swerve := 0.0
var _swerve_t := 0.0
var _pass_t := 0.0
var _pass_side := -1.6
var _teleport_t := 0.0
var _stuck := 0.0
var _think := 0
var _lod_timer := 0.0
var _dormant_timer := 0.0
var _home := Vector3.ZERO
var _yaw_valid := false
var _stop_dist := INF
var _line_hold := false
var _no_claim := false
var _line_extra := 0.0        ## extra standstill distance to the stop line (stagger, wide body)
var _hard := INF
var _retry_spawn := false
var _wanted_active := true
var _goal := -1


func _init() -> void:
	super._init()
	_plan.resize(PLAN_MAX)
	_res.resize(RES_MAX)
	_res_left.resize(RES_MAX)
	_inb_e.resize(RES_MAX)
	_inb_e.fill(-1)
	_inb_amt.resize(RES_MAX)


## Factory helper: TrafficCarAgent.make(shared, VARIANT_VAN).
static func make(p_shared: TrafficShared, p_variant: int = VARIANT_CAR) -> TrafficCarAgent:
	var a := TrafficCarAgent.new()
	a.shared = p_shared
	a.set_variant(p_variant)
	return a


func set_variant(p_variant: int) -> void:
	variant = p_variant
	emergency = false
	match p_variant:
		VARIANT_VAN:
			p_len = 5.4; p_width = 2.0; p_acc = 1.5; p_brake = 2.4; p_headway = 1.4; p_vfactor = 0.95
		VARIANT_BUS:
			p_len = 11.5; p_width = 2.5; p_acc = 1.0; p_brake = 2.0; p_headway = 1.7; p_vfactor = 0.85
		VARIANT_EMERGENCY:
			p_len = 5.6; p_width = 2.0; p_acc = 2.6; p_brake = 3.2; p_headway = 0.9; p_vfactor = 1.35
			emergency = true
		_:
			p_len = 4.5; p_width = 1.8; p_acc = 1.9; p_brake = 2.6; p_headway = 1.15; p_vfactor = 1.0


## 0 = full logic every tick; 1 / 2 = every tuning.lod1_period / lod2_period
## ticks with the accumulated dt. Normally driven by the distance to the
## nearest player; call with `pin` to fix it (tests).
func set_lod(level: int, pin: bool = false) -> void:
	lod = clampi(level, 0, 2)
	if pin:
		_lod_timer = INF


# ================================================================ NpcAgent ====

func _spawn(_world: NpcWorld, rng: RandomNumberGenerator) -> void:
	_reset_transient()
	_rs = int(rng.randi()) | 1
	var r_active := rng.randf()
	var r_factor := rng.randf()
	set_variant(variant)
	p_vfactor *= lerpf(0.9, 1.08, r_factor)
	var origin_x := RoadGraph.WORLD_MIN + (home_chunk & 15) * RoadGraph.CHUNK_SIZE
	var origin_z := RoadGraph.WORLD_MIN + (home_chunk >> 4) * RoadGraph.CHUNK_SIZE
	_home = Vector3(origin_x + 500.0, 0.0, origin_z + 500.0)
	dormant = true
	_wanted_active = false
	if shared == null or shared.graph == null:
		_go_dormant()
		return
	var hour := shared.ctx.time_of_day if shared.ctx != null else 12.0
	_wanted_active = emergency or r_active < shared.tuning.density_at(hour)
	if not _wanted_active or not _place_random():
		_go_dormant()
		return
	dormant = false
	_output(0.033)


func _tick(dt: float, world: NpcWorld) -> void:
	if dormant:
		_dormant_timer += dt
		if _dormant_timer > 15.0:
			_dormant_timer = 0.0
			_dormant_retry()
		return
	shared.sync(world)
	_acc_dt += dt
	if lod > 0:
		var period := shared.tuning.lod1_period if lod == 1 else shared.tuning.lod2_period
		if (world.tick_count + id) % period != 0:
			return
	var step := minf(_acc_dt, 0.5)
	_acc_dt = 0.0
	_step(step)


func _hibernate() -> void:
	_unregister()
	_plan_n = 0
	_route_i = -1
	_route.clear()


func _wake(asleep_s: float) -> void:
	if dormant:
		_dormant_retry()
		return
	_reset_transient()
	if edge < 0 or shared == null:
		if not _place_random():
			_go_dormant()
		return
	# fast-forward: travel the gap at a typical urban average instead of simulating it
	var g := shared.graph
	var remaining := minf(asleep_s, 180.0) * 0.45 * g.edge_speed_limit(edge) * p_vfactor
	var e := edge
	var ss := s + remaining
	var guard := 0
	while ss > g.edge_length(e) and guard < 400:
		guard += 1
		var nx := _pick_next(e, false)
		if nx < 0:
			ss = g.edge_length(e) * 0.5
			break
		ss -= g.edge_length(e)
		prev_edge = e
		e = nx
	# settle on a real lane with room
	var placed := false
	for attempt: int in 8:
		var f := g.edge_flags(e)
		if not (f & RoadGraph.EF_JUNCTION) and g.edge_length(e) > p_len + 12.0:
			var cand := clampf(ss, p_len + 3.0, g.edge_length(e) - 6.0)
			for k: int in 5:
				var c2 := cand - k * (p_len + 5.0)
				if shared.span_free(e, c2, p_len, 3.0):
					_register(e, c2)
					placed = true
					break
			if placed:
				break
		var nx2 := _pick_next(e, false)
		if nx2 < 0:
			break
		prev_edge = e
		e = nx2
		ss = p_len + 4.0
	if not placed and not _place_random():
		_go_dormant()
		return
	v = 0.6 * minf(shared.edge_vmax[edge], g.edge_speed_limit(edge) * p_vfactor)
	_output(0.033)


func _despawn() -> void:
	_unregister()
	_plan_n = 0
	_route.clear()
	_route_i = -1
	edge = -1
	dormant = false


# =============================================================== public =======

## Places the car on lane `e` at arc length `at_s` (front bumper). Returns
## false when the spot is taken.
func spawn_at(e: int, at_s: float, speed: float = 0.0) -> bool:
	if _h >= 0:
		_unregister()
	if not shared.span_free(e, at_s, p_len, 1.0):
		return false
	_reset_transient()
	dormant = false
	prev_edge = -1
	_register(e, at_s)
	v = speed
	alive = true
	_output(0.033)
	return true


## Routes the car to lane `goal_edge` with A* (it then resumes random turns).
func set_goal(goal_edge: int) -> bool:
	_goal = goal_edge
	if edge < 0:
		return false
	var path := shared.graph.find_path(edge, goal_edge, RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK)
	if path.is_empty():
		_route_i = -1
		return false
	_route = path
	_route_i = 0
	_plan_n = 0
	_cancel_pending()
	return true


func has_route() -> bool:
	return _route_i >= 0


func handle() -> int:
	return _h


func is_registered() -> bool:
	return _h >= 0 and shared.car_edge[_h] == edge


## Hash of the kinematic state (determinism tests).
func state_hash() -> int:
	return hash([edge, snappedf(s, 0.001), snappedf(v, 0.001), snappedf(lat, 0.001), flags, state, _plan_n])


# ============================================================== placement =====

func _reset_transient() -> void:
	_plan_n = 0
	_res_n = 0
	_inb_e.fill(-1)
	_a = 0.0
	lat = 0.0
	_lat_target = 0.0
	_lc_from = -1
	_lc_cool = 0.0
	_want_dir = 0
	_own_only = false
	_obs_gap = INF
	_yield_t = 0.0
	_horn_t = 0.0
	_swerve_t = 0.0
	_pass_t = 0.0
	_stuck = 0.0
	wait_s = 0.0
	_yaw_valid = false
	_acc_dt = 0.0
	_lod_timer = 0.0 if _lod_timer != INF else INF
	flags = 0
	state = ST_DRIVE


func _go_dormant() -> void:
	_unregister()
	dormant = true
	edge = -1
	gx = _home.x
	gz = _home.z
	gy = DORMANT_Y
	speed = 0.0
	steer = 0.0
	flags = 0
	state = ST_DORMANT


func _dormant_retry() -> void:
	if shared == null or shared.graph == null:
		return
	var hour := shared.ctx.time_of_day if shared.ctx != null else 12.0
	# deterministic per slot: compare the slot's fixed draw with today's density
	var want := emergency or (float((_rs >> 20) & 0xffff) / 65536.0) < shared.tuning.density_at(hour)
	if not want:
		return
	if _place_random():
		dormant = false
		_teleport_t = 0.3
		_output(0.033)


func _rand() -> float:
	_rs = (_rs * 6364136223846793005 + 1442695040888963407)
	return float((_rs >> 33) & 0x7fffffff) / 2147483648.0


# Picks a free spot on a car lane of the home chunk. Uses the agent's own RNG.
func _place_random() -> bool:
	var table := shared.spawn_table(home_chunk)
	if table.is_empty():
		return false
	var cum := shared.spawn_cum(home_chunk)
	var total := cum[cum.size() - 1]
	var g := shared.graph
	for attempt: int in 12:
		var r := _rand() * total
		var lo := 0
		var hi := cum.size() - 1
		while lo < hi:
			var mid := (lo + hi) >> 1
			if cum[mid] < r:
				lo = mid + 1
			else:
				hi = mid
		var e := table[lo]
		var l := g.edge_length(e)
		var at := lerpf(p_len + 4.0, l - 7.0, _rand())
		if l < p_len + 12.0:
			continue
		if shared.span_free(e, at, p_len, 4.0):
			prev_edge = -1
			_register(e, at)
			v = 0.7 * minf(shared.edge_vmax[e], g.edge_speed_limit(e) * p_vfactor)
			return true
	return false


func _register(e: int, at_s: float) -> void:
	if _h < 0:
		_h = shared.alloc(self, p_len)
	elif shared.car_edge[_h] >= 0:
		shared.remove(_h)
	edge = e
	s = at_s
	shared.place(_h, e, at_s)
	shared.car_v[_h] = v
	shared.car_flags[_h] = TrafficShared.CF_SIREN if (emergency and siren_on) else 0


func _unregister() -> void:
	if shared == null:
		_h = -1
		return
	_release_all()
	if _lc_from >= 0:
		if shared.edge_shadow[_lc_from] == _h:
			shared.edge_shadow[_lc_from] = -1
		_lc_from = -1
	if _h >= 0:
		shared.release(_h)
		_h = -1


# ================================================================= routing ====

# Chooses the edge that follows `e`. With `all_lanes` and `e` being the
# current lane it may pick a connector of a neighbouring lane: then it sets
# _want_dir and returns the best own-lane alternative.
func _pick_next(e: int, all_lanes: bool) -> int:
	var g := shared.graph
	var outs := g.out_edges(g.edge_to(e))
	var n := outs.size()
	if n == 0:
		return -1
	if n == 1:
		return outs[0] if (g.edge_flags(outs[0]) & RoadGraph.EF_CAR_OK) else -1
	var best := -1
	var best_key := -1.0
	var far := false
	var hx := 0.0
	var hz := 0.0
	var endp := g.node_position(g.edge_to(e))
	var dx := _home.x - endp.x
	var dz := _home.z - endp.z
	var hd := sqrt(dx * dx + dz * dz)
	if hd > shared.tuning.tether_m and not emergency:
		far = true
		hx = dx / hd
		hz = dz / hd
	for o: int in outs:
		var w := _turn_weight(o, far, hx, hz)
		if w <= 0.0:
			continue
		# weighted pick without a second pass: largest u^(1/w)
		var key := pow(_rand(), 1.0 / w)
		if key > best_key:
			best_key = key
			best = o
	if all_lanes and not _own_only and not (g.edge_flags(e) & RoadGraph.EF_JUNCTION):
		for side: int in 2:
			var nb := g.edge_left_neighbour(e) if side == 0 else g.edge_right_neighbour(e)
			if nb < 0 or not (g.edge_flags(nb) & RoadGraph.EF_CAR_OK):
				continue
			for o: int in g.out_edges(g.edge_to(nb)):
				var w := _turn_weight(o, far, hx, hz) * 0.5
				if w <= 0.0:
					continue
				var key := pow(_rand(), 1.0 / w)
				if key > best_key:
					best_key = key
					_want_dir = -1 if side == 0 else 1
					# keep the own-lane choice in `best`: the plan must stay drivable
	return best


func _turn_weight(o: int, far: bool, hx: float, hz: float) -> float:
	var g := shared.graph
	var f := g.edge_flags(o)
	if not (f & RoadGraph.EF_CAR_OK):
		return 0.0
	var w := 1.0
	var lane := o
	if f & RoadGraph.EF_JUNCTION:
		var ol := shared.edge_out_lane[o]
		if ol >= 0:
			lane = ol
		match g.edge_turn(o):
			RoadGraph.TURN_STRAIGHT:
				w = 2.2
			RoadGraph.TURN_LEFT:
				w = 1.0
			RoadGraph.TURN_RIGHT:
				w = 0.8
			_:
				w = 0.02
		if f & RoadGraph.EF_DEAD_END:
			w = 1.0
		if f & RoadGraph.EF_ROUNDABOUT:
			# on the ring: usually take an exit rather than circulate
			w = 0.8 if (ol >= 0 and (g.edge_flags(ol) & RoadGraph.EF_ROUNDABOUT)) else 1.6
	w *= shared.class_weight(lane)
	if not (g.edge_flags(lane) & RoadGraph.EF_MAIN_NET) and shared.main_net:
		w *= 0.03      # leads out of the connected network (dead-end trap)
	if far:
		var d := g.sample_dir(lane, g.edge_length(lane))
		var toward := d.x * hx + d.z * hz
		w *= 3.0 if toward > 0.3 else (0.15 if toward < -0.3 else 1.0)
	return w


func _ensure_plan() -> void:
	var g := shared.graph
	while _plan_n < 10:
		var last := _plan[_plan_n - 1] if _plan_n > 0 else edge
		var nx := -1
		if _route_i >= 0:
			nx = _route_next(last)
		if nx < 0:
			nx = _pick_next(last, _plan_n == 0 and _want_dir == 0 and g.edge_length(edge) - s > 45.0)
		if nx < 0:
			break
		_plan[_plan_n] = nx
		_plan_n += 1
	# publish the next connector on the route for give-way checks
	var conn := -1
	for k: int in _plan_n:
		if g.edge_flags(_plan[k]) & RoadGraph.EF_JUNCTION:
			conn = _plan[k]
			break
	shared.car_conn[_h] = conn


# Next edge after `last` according to the A* route, or -1 (also sets
# _want_dir when the route wants a lane change on the current lane).
func _route_next(last: int) -> int:
	var g := shared.graph
	# position of `last` on the route (the plan may run ahead of _route_i)
	var i := _route_i
	var n := _route.size()
	while i < n and _route[i] != last:
		i += 1
	if i >= n - 1:
		if last == edge and i >= n:
			_route_i = -1
		return -1
	var want := _route[i + 1]
	if g.edge_from(want) == g.edge_to(last):
		return want
	if last == edge:
		if want == g.edge_left_neighbour(edge):
			_want_dir = -1
		elif want == g.edge_right_neighbour(edge):
			_want_dir = 1
	return -1


# ============================================================ reservations ====

func _has_res(e: int) -> bool:
	for i: int in _res_n:
		if _res[i] == e:
			return true
	return false


func _in_junction(jid: int) -> bool:
	for i: int in _res_n:
		if shared.graph.edge_junction(_res[i]) == jid:
			return true
	return false


func _maybe_claim(jid: int, dist: float, now: float) -> void:
	var after := 4.0 if p_len > 8.0 else (shared.tuning.roundabout_claim_after_s if _no_claim else shared.tuning.claim_after_s)
	if dist > 6.0 + _line_extra or wait_s < after:
		return
	var cur := shared.junc_claim[jid]
	if cur == _h:
		return
	if cur >= 0 and now - shared.junc_claim_t[jid] < 1.0 and now >= shared.junc_claim_t[jid]:
		return
	shared.junc_claim[jid] = _h
	shared.junc_claim_t[jid] = now
	shared.junc_claim_since[jid] = now
	shared.stat_claims += 1


func _add_res(e: int) -> void:
	if _res_n >= RES_MAX:
		return
	_res[_res_n] = e
	_res_left[_res_n] = -1.0
	_res_n += 1
	shared.edge_res[e] += 1
	var jid := shared.graph.edge_junction(e)
	if jid >= 0:
		shared.junc_res[jid] += 1
		if p_len > 8.0:
			shared.junc_long[jid] += 1
		if shared.junc_claim[jid] == _h:
			shared.junc_claim[jid] = -1


func _drop_res(i: int) -> void:
	shared.edge_res[_res[i]] -= 1
	var jid := shared.graph.edge_junction(_res[i])
	if jid >= 0:
		shared.junc_res[jid] -= 1
		if p_len > 8.0:
			shared.junc_long[jid] -= 1
	_res_n -= 1
	_res[i] = _res[_res_n]
	_res_left[i] = _res_left[_res_n]


func _add_inbound(e: int, amount: float) -> void:
	for i: int in RES_MAX:
		if _inb_e[i] < 0:
			_inb_e[i] = e
			_inb_amt[i] = amount
			shared.edge_inbound[e] += amount
			return


func _clear_inbound(e: int) -> void:
	for i: int in RES_MAX:
		if _inb_e[i] >= 0 and (e < 0 or _inb_e[i] == e):
			shared.edge_inbound[_inb_e[i]] = maxf(0.0, shared.edge_inbound[_inb_e[i]] - _inb_amt[i])
			_inb_e[i] = -1


func _release_all() -> void:
	while _res_n > 0:
		_drop_res(_res_n - 1)
	_clear_inbound(-1)


# Gives up reservations of connectors not entered yet.
func _cancel_pending() -> void:
	var i := _res_n - 1
	while i >= 0:
		if _res_left[i] < 0.0 and _res[i] != edge:
			_drop_res(i)
		i -= 1
	for k: int in RES_MAX:
		if _inb_e[k] >= 0 and _inb_e[k] != edge:
			var keep := false
			# keep the inbound claim when its connector is still held
			for j: int in _res_n:
				if shared.edge_out_lane[_res[j]] == _inb_e[k]:
					keep = true
			if not keep:
				shared.edge_inbound[_inb_e[k]] = maxf(0.0, shared.edge_inbound[_inb_e[k]] - _inb_amt[k])
				_inb_e[k] = -1
	if _h >= 0:
		shared.car_flags[_h] &= ~TrafficShared.CF_COMMITTED


# Distance to the first connector on the plan that is not reserved yet, or
# INF. Tries to reserve it (and what must follow) when close enough.
func _junction_stop() -> float:
	var g := shared.graph
	var tn := shared.tuning
	# a held reservation is given back when the light changes and stopping is easy
	if _plan_n > 0 and _res_n > 0 and not (emergency and siren_on) and _has_res(_plan[0]):
		var first := _plan[0]
		if (g.edge_flags(first) & RoadGraph.EF_JUNCTION) and not (g.edge_flags(edge) & RoadGraph.EF_JUNCTION):
			var sig := g.edge_signal(edge)
			var d0 := g.edge_length(edge) - s
			if sig >= 0:
				var st0 := shared.ctx.signal_state(sig, edge)
				var revoke := false
				if st0 == WorldContext.SIG_RED:
					revoke = d0 > v * v / 12.0 + 0.3
				elif st0 == WorldContext.SIG_AMBER:
					revoke = d0 > v * v / (2.0 * tn.comfort_stop_decel) + 1.5 and not (v < 1.5 and d0 < 5.0 + _line_extra)
					# will not make it over the line before red
					if not revoke and d0 / maxf(0.5 * (v + minf(v, shared.edge_vmax[first])), 1.0) > shared.ctx.signal_time_left(sig, edge) - 0.3 \
							and d0 > v * v / 12.0 + 0.3:
						revoke = true
				if revoke:
					_cancel_pending()
					return d0
	var dist := g.edge_length(edge) - s
	var k := -1
	for i: int in _plan_n:
		var pe := _plan[i]
		if (g.edge_flags(pe) & RoadGraph.EF_JUNCTION) and not _has_res(pe):
			k = i
			break
		dist += g.edge_length(pe)
		if dist > 140.0:
			return INF
	if k < 0:
		return INF
	# far enough to stop comfortably (<= 3 m/s^2) if the junction is refused, near
	# enough that claims do not starve crossing and turning traffic
	var look := v * 2.5 + 8.0
	if dist > look:
		return INF
	# only the head of a queue may claim the junction; a platoon follows a
	# committed leader through
	if k == 0:
		var ld := shared.car_next[_h]
		if ld >= 0 and not (shared.car_flags[ld] & TrafficShared.CF_COMMITTED) and not (emergency and siren_on):
			return dist
	if _try_reserve(k, dist):
		return INF
	return dist


func _try_reserve(k: int, dist: float) -> bool:
	var g := shared.graph
	var tn := shared.tuning
	var conn := _plan[k]
	if _yield_t > 0.0 and not emergency:
		fail_code = 1
		return false
	var in_lane := shared.edge_in_lane[conn]
	var siren := emergency and siren_on
	if in_lane >= 0 and not siren:
		var sig := g.edge_signal(in_lane)
		if sig >= 0:
			var st := shared.ctx.signal_state(sig, in_lane)
			if st == WorldContext.SIG_RED:
				fail_code = 2
				return false
			if st == WorldContext.SIG_AMBER:
				var left := shared.ctx.signal_time_left(sig, in_lane)
				var can_stop := dist > v * v / (2.0 * tn.comfort_stop_decel) + 0.5
				# a filter turn that waited on the line may clear during amber
				var waiting_turn := v < 1.0 and dist < 4.0 + _line_extra and wait_s > 1.0 and left > 1.3
				if can_stop and not waiting_turn:
					fail_code = 3
					return false
				if not waiting_turn and dist / maxf(0.5 * (v + minf(v, shared.edge_vmax[conn])), 1.0) > left - 0.3:
					fail_code = 4
					return false
	var need := p_len + 1.5
	var kk := k
	var chain_n := 0
	var c0 := -1
	var c1 := -1
	var c2 := -1
	var c3 := -1
	var c4 := -1
	var final_lane := -1
	# time to get clear of the conflict area: rolling, or from a standing start
	var d_clear := dist + g.edge_length(conn) * 0.6 + p_len
	var t_clear := minf(d_clear / maxf(v, 1.0), sqrt(2.0 * d_clear / p_acc))
	# impatience: accept tighter gaps after a long wait
	var gap_t := tn.gap_time * clampf(1.0 - (wait_s - 8.0) / 40.0, 0.35, 1.0)
	var gated := false
	var is_long := p_len > 8.0
	var now := shared.ctx.world_time_s
	# seniority of my own claim (chained reservations cross several junctions:
	# the oldest claim wins everywhere, so claims can never deadlock in a ring)
	# roundabouts work by gap acceptance: holding the ring back for a waiting
	# car costs throughput, so cars claim only after a much longer wait
	var out0 := shared.edge_out_lane[conn]
	_no_claim = not is_long and ((in_lane >= 0 and (g.edge_flags(in_lane) & RoadGraph.EF_ROUNDABOUT) != 0) or (out0 >= 0 and (g.edge_flags(out0) & RoadGraph.EF_ROUNDABOUT) != 0))
	var j_first := g.edge_junction(conn)
	var my_since := INF
	if j_first >= 0 and shared.junc_claim[j_first] == _h:
		my_since = shared.junc_claim_since[j_first]
	while true:
		var c := _plan[kk]
		var jid := g.edge_junction(c)
		var my_claim := false
		if jid >= 0:
			# long vehicles sweep the whole junction: they enter only when it is
			# empty, and nobody joins them. Anything that waited too long at the
			# line CLAIMS the junction: nobody else may make a new reservation
			# there, so it drains and the claimant gets its turn (no starvation).
			my_claim = shared.junc_claim[jid] == _h
			if my_claim:
				shared.junc_claim_t[jid] = now
			elif shared.junc_claim[jid] >= 0 and now - shared.junc_claim_t[jid] < 1.0 and now >= shared.junc_claim_t[jid]:
				var other_since := shared.junc_claim_since[jid]
				if my_since < other_since or (my_since == other_since and my_since < INF and _h < shared.junc_claim[jid]):
					# senior claim: take the junction over
					shared.junc_claim[jid] = _h
					shared.junc_claim_t[jid] = now
					shared.junc_claim_since[jid] = my_since
					my_claim = true
				else:
					fail_code = 7
					return false
			if shared.junc_long[jid] > 0 and not _in_junction(jid):
				fail_code = 5
				_maybe_claim(jid, dist, now)
				return false
			if is_long and shared.junc_res[jid] > 0 and not _in_junction(jid):
				fail_code = 6
				_maybe_claim(jid, dist, now)
				return false
		for i: int in range(g.conflict_begin(c), g.conflict_end(c)):
			var o := g.conflict_edge(i)
			if shared.edge_res[o] > 0 and not _has_res(o):
				fail_code = 8
				if jid >= 0:
					_maybe_claim(jid, dist, now)
				return false
			if not siren and g.conflict_relation(i) == RoadGraph.REL_YIELD:
				gated = true
				if dist > tn.yield_reserve_dist + v:
					fail_code = 9
					return false
				# with an established claim the cross traffic is being held back
				if my_claim and now - shared.junc_claim_since[jid] > 0.4:
					continue
				if _threat(o, t_clear + gap_t):
					shared.stat_yield_waits += 1
					fail_code = 10
					if jid >= 0:
						_maybe_claim(jid, dist, now)
					return false
		match chain_n:
			0: c0 = c
			1: c1 = c
			2: c2 = c
			3: c3 = c
			_: c4 = c
		chain_n += 1
		var out := _plan[kk + 1] if kk + 1 < _plan_n else shared.edge_out_lane[c]
		if out < 0:
			break
		if g.edge_flags(out) & RoadGraph.EF_JUNCTION:
			kk += 1
			if chain_n >= 5:
				break
			continue
		final_lane = out
		# a roundabout ring is never a place to stand: claim the way through to the exit
		var ring := (g.edge_flags(out) & RoadGraph.EF_ROUNDABOUT) != 0
		if (g.edge_length(out) >= need + 1.0 and not ring) or chain_n >= 5:
			break
		# the lane behind the junction is too short to stand on: the next
		# junction must be clear too
		if kk + 2 < _plan_n and (g.edge_flags(_plan[kk + 2]) & RoadGraph.EF_JUNCTION):
			if not siren:
				var s2 := g.edge_signal(out)
				if s2 >= 0 and shared.ctx.signal_state(s2, out) == WorldContext.SIG_RED:
					fail_code = 11
					return false
			t_clear += (g.edge_length(out) + g.edge_length(_plan[kk + 2])) / maxf(v, 3.5)
			kk += 2
			continue
		break
	if final_lane >= 0 and not _exit_space(final_lane, need):
		fail_code = 12
		return false
	_add_res(c0)
	if chain_n > 1:
		_add_res(c1)
	if chain_n > 2:
		_add_res(c2)
	if chain_n > 3:
		_add_res(c3)
	if chain_n > 4:
		_add_res(c4)
	if final_lane >= 0:
		_add_inbound(final_lane, need + 0.5)
	shared.car_flags[_h] |= TrafficShared.CF_COMMITTED
	if gated:
		pass
	return true


# Is a vehicle with right of way about to use connector `o` within `window` s?
func _threat(o: int, window: float) -> bool:
	var g := shared.graph
	var lane := shared.edge_in_lane[o]
	if lane < 0:
		return false
	var sig := g.edge_signal(lane)
	var amber := false
	if sig >= 0:
		var st := shared.ctx.signal_state(sig, lane)
		if st == WorldContext.SIG_RED:
			return false
		amber = st == WorldContext.SIG_AMBER
	var ll := g.edge_length(lane)
	var c := shared.edge_last[lane]
	var n := 0
	while c >= 0 and n < 3:
		if shared.car_conn[c] == o and c != _h:
			var d := ll - shared.car_s[c]
			var cv := shared.car_v[c]
			if d > 80.0:
				break
			var standing := cv < 0.5 and shared.car_wait[c] > 2.0
			if not standing:
				if amber and d > cv * cv / 6.0 + 1.0:
					pass      # it will stop
				elif d / maxf(cv, 2.0) < window:
					return true
		c = shared.car_prev[c]
		n += 1
	if ll < 35.0:
		# short feeder lane (roundabout ring, junction cluster): look one junction upstream
		for f: int in g.in_edges(g.edge_from(lane)):
			var fc := shared.edge_last[f]
			while fc >= 0:
				if shared.car_conn[fc] == o and fc != _h:
					var d2 := g.edge_length(f) - shared.car_s[fc] + ll
					if d2 / maxf(shared.car_v[fc], 2.0) < window:
						return true
				fc = shared.car_prev[fc]
	return false


func _exit_space(lane: int, need: float) -> bool:
	var g := shared.graph
	var inbound := shared.edge_inbound[lane]
	var f := shared.edge_first[lane]
	var ll := g.edge_length(lane)
	if f < 0:
		if ll < need:
			return inbound < 0.01
		return ll - inbound >= need
	var rear := shared.car_s[f] - shared.car_len[f]
	var avail := rear - inbound
	if shared.car_v[f] > 3.0 and avail > 2.0:
		return true
	return avail >= need + shared.tuning.min_gap


# ============================================================== perception ====

func _idm(gap: float, lead_v: float, s0: float) -> float:
	if gap < 0.05:
		return -shared.tuning.emergency_decel
	var dv := v - lead_v
	var sstar := s0 + maxf(0.0, v * p_headway + v * dv / (2.0 * sqrt(p_acc * p_brake)))
	var r := sstar / gap
	return maxf(p_acc * (1.0 - r * r), -shared.tuning.emergency_decel)


# Emergency vehicles may slip past cars that pulled over, once offset enough.
func _passable(c: int, gap: float) -> bool:
	if not (shared.car_flags[c] & TrafficShared.CF_YIELDING):
		return false
	if shared.car_v[c] > 1.5:
		return false
	var cl := shared.car_lat[c]
	if _pass_side < 0.0:
		if cl < 0.4:
			return false
	elif cl > -0.4:
		return false
	if gap > 28.0:
		return false
	_pass_t = 1.2
	return absf(lat - _pass_side) < 0.4


# Gap to and speed of the vehicle ahead. Returns the gap; sets _ld_v.
var _ld_v := 0.0
func _leader() -> float:
	var g := shared.graph
	var gap := INF
	_ld_v = 0.0
	var siren := emergency and siren_on
	var c := shared.car_next[_h]
	if siren:
		while c >= 0 and _passable(c, shared.car_s[c] - shared.car_len[c] - s):
			c = shared.car_next[c]
	if c >= 0:
		gap = shared.car_s[c] - shared.car_len[c] - s
		_ld_v = shared.car_v[c]
	else:
		var dist := g.edge_length(edge) - s
		var node := g.edge_to(edge)
		for k: int in _plan_n:
			if dist > 90.0 or k > 3:
				break
			var pe := _plan[k]
			for o: int in g.out_edges(node):
				var f := shared.edge_first[o]
				if siren and o == pe:
					while f >= 0 and _passable(f, dist + shared.car_s[f] - shared.car_len[f]):
						f = shared.car_next[f]
				if f < 0 or f == _h:
					continue
				var fs := shared.car_s[f]
				var fl := shared.car_len[f]
				# other branches matter while the car's tail is still near the fork
				if o == pe or fs < fl + 8.0:
					var cand := dist + fs - fl
					if cand < gap:
						gap = cand
						_ld_v = shared.car_v[f]
			if gap < INF:
				break
			dist += g.edge_length(pe)
			node = g.edge_to(pe)
	var sh := shared.edge_shadow[edge]
	if sh >= 0 and sh != _h:
		var se := shared.car_edge[sh]
		if se >= 0:
			var ss := shared.car_s[sh] * g.edge_length(edge) / maxf(g.edge_length(se), 0.1)
			if ss > s:
				var cand2 := ss - shared.car_len[sh] - s
				if cand2 < gap:
					gap = cand2
					_ld_v = shared.car_v[sh]
	return gap


func _scan_sirens() -> void:
	var n := shared.siren_count
	if n == 0 or (emergency and siren_on):
		return
	var r := shared.tuning.siren_range
	for i: int in n:
		if shared.siren_id[i] == id:
			continue
		var sp := shared.siren_pos[i]
		var rx := gx - sp.x
		var rz := gz - sp.z
		var d2 := rx * rx + rz * rz
		if d2 > r * r:
			continue
		var sd := shared.siren_dir[i]
		var along := rx * sd.x + rz * sd.z
		var side := absf(rx * sd.z - rz * sd.x)
		if (along > -4.0 and side < 16.0) or d2 < 400.0:
			_yield_t = shared.tuning.siren_hold_s
			return


func _scan_obstacles() -> void:
	var ctx := shared.ctx
	_obs_gap = INF
	_obs_v = 0.0
	if ctx == null:
		return
	var tn := shared.tuning
	var rng := tn.obstacle_range + v * tn.obstacle_time
	var r2 := rng * rng
	for i: int in ctx.player_count():
		var p := ctx.player_position_at(i)
		var dx := p.x - gx
		var dz := p.z - gz
		if dx * dx + dz * dz > r2:
			continue
		_consider(p, ctx.player_velocity_at(i), 0.55, true)
	var buf := shared.scratch
	var n := ctx.agent_hash.query(gx, gz, rng, _OTHER_MASK, buf)
	for i: int in n:
		var a: NpcAgent = buf[i]
		if a == self:
			continue
		var rad := 1.3
		var extra := 0.0
		var horizon := 1.0
		if a.type == NetProtocol.NPC_PEDESTRIAN:
			# state nibble as defined by the pedestrian stream (ai/pedestrians/ped_state.gd)
			var ps := a.state & 0x0F
			if ps == PED_ABSENT:
				continue
			rad = 0.45
			if ps == PED_CROSS:
				# on a crossing or stepping onto it: give way early and generously
				extra = 0.9
				horizon = 2.5
			elif ps == PED_KNOCKED:
				rad = 0.9
		_consider(Vector3(a.gx, a.gy, a.gz), Vector3(-sin(a.yaw) * a.speed, 0.0, -cos(a.yaw) * a.speed), rad, false, extra, horizon)
	if n > 0:
		buf.clear()

const PED_CROSS := 3
const PED_KNOCKED := 12
const PED_ABSENT := 15
const _OTHER_MASK := (1 << NetProtocol.NPC_PEDESTRIAN) | (1 << NetProtocol.NPC_POLICE_CAR) | (1 << NetProtocol.NPC_POLICE_HWP) \
		| (1 << NetProtocol.NPC_POLICE_BIKE) | (1 << NetProtocol.NPC_ROADBLOCK)


func _consider(p: Vector3, vel: Vector3, radius: float, is_player: bool, extra: float = 0.0, horizon: float = 1.0) -> void:
	var g := shared.graph
	if absf(p.y - gy) > 4.0:
		return      # another level (bridge / tunnel / rooftop)
	var e := edge
	var el := g.edge_length(e)
	var rel := g.project_on_edge(e, p)
	var ahead := g.near_s - s
	var base := 0.0
	var k := 0
	while g.near_s >= g.edge_length(e) - 0.05 and k < _plan_n and k < 2:
		base += g.edge_length(e) - (s if k == 0 else 0.0)
		e = _plan[k]
		k += 1
		rel = g.project_on_edge(e, p)
		ahead = base + g.near_s
	if g.near_dist > 12.0:
		return
	var here := e == edge
	var rel_lat := rel - (lat if here else 0.0)
	var corridor := p_width * 0.5 + radius + 0.45 + extra
	var d := g.sample_dir(e, g.near_s)
	var lv := vel.x * d.z - vel.z * d.x          # speed towards the lane's left
	var pred := rel_lat + lv * horizon
	var inside := absf(rel_lat) < corridor or absf(pred) < corridor or rel_lat * pred < 0.0
	if ahead > 0.0 and inside:
		var gap := ahead - radius
		var ov := maxf(0.0, vel.x * d.x + vel.z * d.z)
		if _obs_gap == INF or _idm(gap, ov, 1.5) < _idm(_obs_gap, _obs_v, 1.5):
			_obs_gap = gap
			_obs_v = ov
		if is_player and v > 3.0 and _horn_cool <= 0.0 and gap / maxf(v - ov, 0.1) < shared.tuning.horn_ttc:
			_horn_t = 0.7
			_horn_cool = 4.0
			shared.stat_horns += 1
	if is_player and here and ahead > -p_len - 1.5 and ahead < 10.0:
		var a := absf(rel_lat)
		if a < corridor + 1.1 and a > 0.3:
			_swerve = -signf(rel_lat) * 0.45
			_swerve_t = 0.8


# ==================================================================== step ====

func _step(dt: float) -> void:
	var g := shared.graph
	var tn := shared.tuning
	# --- timers / LOD ---------------------------------------------------------
	_lc_cool -= dt
	_horn_cool -= dt
	_horn_t -= dt
	_swerve_t -= dt
	_pass_t -= dt
	_teleport_t -= dt
	_yield_t -= dt
	_think += 1
	if _lod_timer != INF:
		_lod_timer -= dt
		if _lod_timer <= 0.0:
			_lod_timer = 1.0 + float(id & 7) * 0.05
			var dp := shared.ctx.nearest_player_distance(Vector3(gx, gy, gz)) if shared.ctx != null else 0.0
			lod = 0 if dp < tn.lod1_dist else (1 if dp < tn.lod2_dist else 2)
	if _retry_spawn:
		if _place_random():
			_retry_spawn = false
			_teleport_t = 0.3
			_plan_n = 0
		else:
			return
	if _plan_n < 8:
		_ensure_plan()
	var el := g.edge_length(edge)
	var ef := g.edge_flags(edge)
	var in_junction := (ef & RoadGraph.EF_JUNCTION) != 0
	var siren := emergency and siren_on

	# --- perception -----------------------------------------------------------
	_scan_sirens()
	_obs_phase += 1
	if lod > 0 or (_obs_phase & 1) == 0:
		_scan_obstacles()
	elif _obs_gap < INF:
		_obs_gap -= (v - _obs_v) * dt

	# --- desired speed --------------------------------------------------------
	var v0 := minf(shared.edge_vmax[edge] * (1.15 if siren else 1.0), g.edge_speed_limit(edge) * p_vfactor)
	var dist := el - s
	for k: int in _plan_n:
		if dist > 70.0:
			break
		var pe := _plan[k]
		var vn := minf(shared.edge_vmax[pe] * (1.15 if siren else 1.0), g.edge_speed_limit(pe) * p_vfactor)
		if vn < v0:
			var allowed := sqrt(vn * vn + 2.0 * 1.6 * dist)
			if allowed < v0:
				v0 = allowed
		dist += g.edge_length(pe)
	if shared.ctx != null and shared.ctx.wetness > 0.3:
		v0 *= 1.0 - 0.12 * shared.ctx.wetness
	if siren and (_pass_t > 0.0 or absf(lat) > 0.5):
		v0 = minf(v0, 9.0)
	if _swerve_t > 0.0:
		v0 = minf(v0, maxf(v - 1.0 * dt, 5.0))
	v0 = maxf(v0, 1.0)

	# --- longitudinal ---------------------------------------------------------
	var ratio := v / v0
	var a := p_acc * (1.0 - ratio * ratio * ratio * ratio)
	if a < -p_brake:
		a = -p_brake
	var hard := INF
	stop_reason = 0
	var gap := _leader()
	if gap < INF:
		var al := _idm(gap, _ld_v, tn.min_gap)
		if al < a:
			a = al
			stop_reason = 1
		hard = gap - 0.4
	_stop_dist = INF
	# staggered stop line: the lane next to the centre line stops further
	# back so long vehicles turning into the opposing lanes can sweep past
	_line_extra = (p_width - 1.8) * 2.0
	if g.edge_right_neighbour(edge) < 0 and g.edge_opposite(edge) >= 0 and not (g.edge_flags(edge) & RoadGraph.EF_ROUNDABOUT):
		_line_extra += tn.stop_line_stagger
	if _plan_n > 0:
		# cheap when nothing is near: evaluated fully every tick only close to the line
		_stop_dist = _junction_stop()
		if _stop_dist < INF:
			var as_ := _idm(maxf(_stop_dist - tn.stop_line_gap - _line_extra, 0.01), 0.0, 0.4)
			if as_ < a:
				a = as_
				stop_reason = 2
			hard = minf(hard, _stop_dist - 0.25)
	elif _plan_n == 0:
		# dead end ahead: stop at the end of the lane
		var de := el - s
		var ad := _idm(maxf(de - 1.0, 0.01), 0.0, 0.5)
		if ad < a:
			a = ad
		hard = minf(hard, de - 0.5)
	if _obs_gap < INF:
		var ao := _idm(_obs_gap, _obs_v, 1.8)
		if ao < a:
			a = ao
			stop_reason = 3
		hard = minf(hard, _obs_gap - 0.6)
	var on_ring := (ef & RoadGraph.EF_ROUNDABOUT) != 0
	var yielding := _yield_t > 0.0 and not siren and not in_junction and not on_ring
	if _res_n > 0 and not in_junction and (yielding or (v < 0.2 and wait_s > 3.0 and el - s > 4.0 + _line_extra)):
		_cancel_pending()
	if yielding:
		var ay := -2.4 if v > 0.3 else -1.0
		if ay < a:
			a = ay
			stop_reason = 4
	_a = a

	# --- lane changes ---------------------------------------------------------
	if not in_junction and _lc_from < 0 and not yielding and not on_ring:
		if _want_dir != 0:
			if _lane_change(_want_dir, true):
				_want_dir = 0
				_own_only = true
			elif el - s < 16.0:
				_want_dir = 0
		elif (_think & 15) == (id & 15) and _lc_cool <= 0.0 and lod < 2:
			_discretionary()
		el = g.edge_length(edge)

	# --- integrate ------------------------------------------------------------
	v = maxf(0.0, v + a * dt)
	var ds := v * dt
	if hard < INF:
		var room := maxf(hard, 0.0)
		if ds > room:
			ds = room
			v = minf(v, ds / maxf(dt, 0.001))
	if v < 0.05 and a <= 0.0:
		v = 0.0
		ds = 0.0
	s += ds
	odometer += ds
	if v < 0.2:
		wait_s += dt
		if stop_reason != 4 and stop_reason != 3 and not (stop_reason == 2 and _waiting_for_red()):
			_stuck += dt
	else:
		wait_s = 0.0
		_stuck = 0.0

	# --- advance over lane ends ----------------------------------------------
	var guard := 0
	while s >= el and guard < 6:
		guard += 1
		if _plan_n == 0:
			_ensure_plan()
			if _plan_n == 0:
				_dead_end()
				return
		var nx := _plan[0]
		if (g.edge_flags(nx) & RoadGraph.EF_JUNCTION) and not _has_res(nx):
			# never enter a junction without a reservation
			s = el - 0.01
			v = 0.0
			break
		_advance(nx, s - el)
		el = g.edge_length(edge)
	# reservations are released once the tail is clear of the connector
	var i := _res_n - 1
	while i >= 0:
		if _res_left[i] >= 0.0 and odometer - _res_left[i] >= p_len + 0.5:
			_drop_res(i)
		i -= 1
	if _res_n == 0:
		shared.car_flags[_h] &= ~TrafficShared.CF_COMMITTED

	# --- lateral --------------------------------------------------------------
	var target := 0.0
	if yielding:
		var one_way_right := (ef & RoadGraph.EF_ONEWAY) != 0 and g.edge_left_neighbour(edge) >= 0 and g.edge_right_neighbour(edge) < 0
		target = -tn.yield_offset if one_way_right else tn.yield_offset
		shared.car_flags[_h] |= TrafficShared.CF_YIELDING
	else:
		shared.car_flags[_h] &= ~TrafficShared.CF_YIELDING
	if siren:
		var ow := (ef & RoadGraph.EF_ONEWAY) != 0 and g.edge_left_neighbour(edge) >= 0 and g.edge_right_neighbour(edge) < 0
		_pass_side = 1.6 if ow else -1.6
		if _pass_t > 0.0 and not in_junction:
			target = _pass_side
		# prefer the centre-most lane, where the emergency corridor forms
		if not in_junction and _want_dir == 0 and g.edge_right_neighbour(edge) >= 0 and el - s > 60.0:
			_want_dir = 1
	if _swerve_t > 0.0 and not in_junction:
		target += _swerve
	_lat_target = target
	if lat != target:
		var rate := clampf(0.35 * v, 0.35, tn.lateral_speed)
		if lod > 0 and _lc_from < 0:
			rate = 10.0
		lat = move_toward(lat, target, rate * dt)
	if _lc_from >= 0 and absf(lat) < 1.2:
		if shared.edge_shadow[_lc_from] == _h:
			shared.edge_shadow[_lc_from] = -1
		_lc_from = -1
	lane_error = absf(lat - target)

	# --- publish --------------------------------------------------------------
	shared.car_s[_h] = s
	shared.car_v[_h] = v
	shared.car_lat[_h] = lat
	shared.car_wait[_h] = wait_s
	if siren:
		var nxt := shared.car_next[_h]
		if nxt >= 0 and shared.car_s[nxt] < s:
			shared.reorder(_h)
	if tn.stuck_respawn_s > 0.0 and _stuck > tn.stuck_respawn_s:
		shared.stat_stuck_respawns += 1
		if shared.debug_log != null:
			shared.debug_log.append("stuck id%d e%d s=%.1f/%.1f reason=%d fail=%d plan0=%d stopd=%.1f t=%.0f" % [id, edge, s, g.edge_length(edge), stop_reason, fail_code, _plan[0] if _plan_n > 0 else -1, _stop_dist, shared.ctx.world_time_s])
		_relocate()
		return
	_output(dt)


func _waiting_for_red() -> bool:
	var g := shared.graph
	if g.edge_flags(edge) & RoadGraph.EF_JUNCTION:
		return false
	var sig := g.edge_signal(edge)
	return sig >= 0 and shared.ctx.signal_state(sig, edge) != WorldContext.SIG_GREEN


func _advance(nx: int, carry: float) -> void:
	var g := shared.graph
	var nf := g.edge_flags(nx)
	if nf & RoadGraph.EF_JUNCTION:
		shared.stat_junction_entries += 1
		if not emergency or not siren_on:
			var sig := g.edge_signal(edge)
			# judge the aspect at the moment the bumper crossed the line, not at the tick
			if sig >= 0 and not (g.edge_flags(edge) & RoadGraph.EF_JUNCTION) \
					and shared.ctx.signals.state(sig, edge, shared.ctx.world_time_s - carry / maxf(v, 0.5)) == WorldContext.SIG_RED:
				shared.stat_red_entries += 1
				if shared.debug_log != null:
					shared.debug_log.append("red entry id%d v=%.1f wait=%.1f carry=%.2f res=%d odo=%.0f left=%.2f lod=%d" % [id, v, wait_s, carry, _res_n, odometer, shared.ctx.signal_time_left(sig, edge), lod])
	# leaving a reserved connector: start measuring until the tail is clear
	for i: int in _res_n:
		if _res[i] == edge and _res_left[i] < 0.0:
			_res_left[i] = odometer - carry
	if _lc_from >= 0:
		if shared.edge_shadow[_lc_from] == _h:
			shared.edge_shadow[_lc_from] = -1
		_lc_from = -1
		lat = clampf(lat, -1.0, 1.0)
	shared.remove(_h)
	prev_edge = edge
	edge = nx
	s = carry
	shared.enter(_h, nx, carry)
	_clear_inbound(nx)
	# shift the plan
	_plan_n -= 1
	for i: int in _plan_n:
		_plan[i] = _plan[i + 1]
	if _route_i >= 0:
		if _route_i + 1 < _route.size() and _route[_route_i + 1] == nx:
			_route_i += 1
			if _route_i >= _route.size() - 1:
				_route_i = -1
		else:
			# off the route (fallback turn): try to re-route once from here
			_route_i = -1
			if _goal >= 0 and not (nf & RoadGraph.EF_JUNCTION) and _take_search():
				var path := g.find_path(nx, _goal, RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK, ROUTE_SEARCH_LIMIT)
				if not path.is_empty():
					_route = path
					_route_i = 0
					_plan_n = 0
					_cancel_pending()
	if not (nf & RoadGraph.EF_JUNCTION):
		_own_only = false
		_want_dir = 0
		# occasionally head for a destination instead of wandering
		if _route_i < 0 and not emergency and g.edge_length(nx) > 60.0 and _rand() < shared.tuning.goal_route_chance * 0.2:
			_random_goal()
	_ensure_plan()


func _random_goal() -> void:
	var table := shared.spawn_table(home_chunk)
	if table.is_empty():
		return
	var dest := table[int(_rand() * table.size()) % table.size()]
	if dest == edge or not _take_search():
		return
	var path := shared.graph.find_path(edge, dest, RoadGraph.MASK_CAR, true, RoadGraph.EF_CAR_OK, ROUTE_SEARCH_LIMIT)
	if path.size() > 2:
		_goal = dest
		_route = path
		_route_i = 0
		_plan_n = 0
		_cancel_pending()


# One of this tick's ambient path searches (WorldContext.path_searches_left).
func _take_search() -> bool:
	var c := shared.ctx
	if c == null:
		return true
	if c.path_searches_left <= 0:
		return false
	c.path_searches_left -= 1
	return true


func _dead_end() -> void:
	# one-way road that simply ends (map border, dirty data): re-place the car
	shared.stat_respawns += 1
	_relocate()


func _relocate() -> void:
	_release_all()
	if _h >= 0 and shared.car_edge[_h] >= 0:
		shared.remove(_h)
	_plan_n = 0
	_route_i = -1
	_stuck = 0.0
	wait_s = 0.0
	v = 0.0
	if _place_random():
		_teleport_t = 0.3
		_yaw_valid = false
		_output(0.033)
	else:
		_retry_spawn = true
		gy = DORMANT_Y
		speed = 0.0


## Moves the car to lane `e` at arc length `at_s` (host: WorldSim keeps the
## traffic of a large map around the riders). False, and nothing changes,
## when the car is dormant or the spot is taken. The record carries
## NF_TELEPORT for a moment, as after a stuck re-placement.
func relocate_to(e: int, at_s: float) -> bool:
	if dormant or shared == null or _h < 0 or not shared.span_free(e, at_s, p_len, 4.0):
		return false
	_release_all()
	_plan_n = 0
	_route_i = -1
	_route.clear()
	_stuck = 0.0
	wait_s = 0.0
	prev_edge = -1
	_reset_transient()
	_register(e, at_s)
	v = 0.7 * minf(shared.edge_vmax[e], shared.graph.edge_speed_limit(e) * p_vfactor)
	_teleport_t = 0.3
	_yaw_valid = false
	_output(0.033)
	return true


# ============================================================ lane changes ====

func _discretionary() -> void:
	var g := shared.graph
	var el := g.edge_length(edge)
	if el - s < 35.0 or s < p_len + 4.0:
		return
	var next_turn := RoadGraph.TURN_NONE
	if _plan_n > 0 and (g.edge_flags(_plan[0]) & RoadGraph.EF_JUNCTION):
		next_turn = g.edge_turn(_plan[0])
	var limit := minf(shared.edge_vmax[edge], g.edge_speed_limit(edge) * p_vfactor)
	# overtake on the right when held up
	if stop_reason == 1 and v < limit - 2.5 and next_turn != RoadGraph.TURN_LEFT and _stop_dist == INF:
		if _lane_change(1, false):
			return
	# keep left when the left lane is at least as good
	if g.edge_left_neighbour(edge) >= 0 and next_turn != RoadGraph.TURN_RIGHT and not emergency and _rand() < 0.35:
		_lane_change(-1, false, true)


func _lane_change(dir: int, mandatory: bool, keep_left: bool = false) -> bool:
	var g := shared.graph
	var tn := shared.tuning
	var tgt := g.edge_left_neighbour(edge) if dir < 0 else g.edge_right_neighbour(edge)
	if tgt < 0 or not (g.edge_flags(tgt) & RoadGraph.EF_CAR_OK):
		return false
	if _lc_from >= 0 or (_lc_cool > 0.0 and not mandatory):
		return false
	if shared.edge_shadow[edge] >= 0 or shared.edge_shadow[tgt] >= 0:
		return false
	var el := g.edge_length(edge)
	var tl := g.edge_length(tgt)
	if el - s < (14.0 if mandatory else 30.0) or s < p_len + 3.0:
		return false
	var st := s * tl / el
	shared.neighbours_at(tgt, st)
	var lead := shared.q_lead
	var follow := shared.q_follow
	var gap_lead := INF
	var lead_v := 0.0
	if lead >= 0:
		gap_lead = shared.car_s[lead] - shared.car_len[lead] - st
		lead_v = shared.car_v[lead]
	var gap_follow := INF
	if follow >= 0:
		gap_follow = st - p_len - shared.car_s[follow]
	elif st - p_len < 8.0:
		return false       # something may be entering the lane right behind
	if gap_lead < 1.5 or gap_follow < 1.5:
		return false
	var safe := tn.lane_change_safe_decel * (1.5 if mandatory else 1.0)
	var a_new := _idm(gap_lead, lead_v, tn.min_gap) if lead >= 0 else p_acc
	if a_new < -safe:
		return false
	if follow >= 0:
		# the new follower must not have to brake hard for us
		var fv := shared.car_v[follow]
		var dv := fv - v
		var sstar := tn.min_gap + maxf(0.0, fv * 1.2 + fv * dv / (2.0 * 2.2))
		var r := sstar / gap_follow
		if 1.9 * (1.0 - r * r) < -safe:
			return false
	if not mandatory:
		var gain := a_new - _a
		if keep_left:
			if gain < -0.15 or _a < -0.5:
				return false
		elif gain < tn.lane_change_gain:
			return false
	# go
	_cancel_pending()
	var sep := (g.edge_width(edge) + g.edge_width(tgt)) * 0.5
	shared.remove(_h)
	shared.edge_shadow[edge] = _h
	_lc_from = edge
	shared.place(_h, tgt, st)
	edge = tgt
	s = st
	lat += sep if dir > 0 else -sep       # still physically in the old lane
	_plan_n = 0
	_lc_cool = tn.lane_change_cooldown * (1.6 if keep_left else 1.0)
	shared.stat_lane_changes += 1
	if _route_i >= 0:
		if _route_i + 1 < _route.size() and _route[_route_i + 1] == tgt:
			_route_i += 1
		else:
			_route_i = -1
			if _goal >= 0:
				set_goal(_goal)
	_ensure_plan()
	return true


# ================================================================== output ====

# Position of the point `back` metres behind the front bumper along the path.
func _path_point(back: float) -> Vector3:
	var g := shared.graph
	var ss := s - back
	if ss >= 0.0:
		return g.sample(edge, ss)
	if prev_edge >= 0 and g.edge_to(prev_edge) == g.edge_from(edge):
		return g.sample(prev_edge, g.edge_length(prev_edge) + ss)
	return g.sample(edge, 0.0) + g.sample_dir(edge, 0.0) * ss


func _output(dt: float) -> void:
	var g := shared.graph
	# bicycle-model-lite: the axles ride the lane, the body follows the chord
	var pf := _path_point(p_len * 0.2)
	var pr := _path_point(p_len * 0.8)
	var dx := pf.x - pr.x
	var dz := pf.z - pr.z
	var l := sqrt(dx * dx + dz * dz)
	if l < 0.01:
		var d := g.sample_dir(edge, s)
		dx = d.x
		dz = d.z
		l = 1.0
	dx /= l
	dz /= l
	# left of travel = (dz, -dx)
	gx = (pf.x + pr.x) * 0.5 + dz * lat
	gz = (pf.z + pr.z) * 0.5 - dx * lat
	gy = (pf.y + pr.y) * 0.5
	var new_yaw := atan2(-dx, -dz)
	if _lc_from >= 0 or absf(lat - _lat_target) > 0.05:
		# nose into the lateral motion
		var side := signf(_lat_target - lat) * clampf(absf(_lat_target - lat) * 0.08, 0.0, 0.07)
		new_yaw += side if v > 1.0 else 0.0
	if _yaw_valid and dt > 0.0:
		var rate := angle_difference(yaw, new_yaw) / dt
		var want := clampf(atan(p_len * 0.6 * rate / maxf(v, 1.5)), -0.6, 0.6)
		steer = lerpf(steer, want, clampf(dt * 8.0, 0.0, 1.0))
	else:
		steer = 0.0
	_yaw_valid = true
	yaw = new_yaw
	pitch = atan2(pf.y - pr.y, maxf(l * p_len * 0.6, 0.1)) if absf(pf.y - pr.y) > 0.001 else 0.0
	roll = 0.0
	speed = v
	# --- flags ----------------------------------------------------------------
	var f := 0
	var ctx := shared.ctx
	if emergency or ctx == null or ctx.time_of_day < 6.2 or ctx.time_of_day > 18.3 or ctx.wetness > 0.5:
		f |= NetProtocol.NF_LIGHTS
	if emergency and siren_on:
		f |= NetProtocol.NF_SIREN
	if _a < -0.7 or (v < 0.2 and stop_reason != 0):
		f |= NetProtocol.NF_BRAKE
	if _horn_t > 0.0:
		f |= NetProtocol.NF_HORN
	if _teleport_t > 0.0:
		f |= NetProtocol.NF_TELEPORT
	var ind := 0
	if _lc_from >= 0:
		ind = -1 if lat > 0.0 else 1      # moving towards the lane centre from the old lane
		ind = -ind
	elif _want_dir != 0:
		ind = _want_dir
	elif _yield_t > 0.0 and not emergency:
		ind = -1
	else:
		var ef := g.edge_flags(edge)
		var t := RoadGraph.TURN_NONE
		var c := -1
		if ef & RoadGraph.EF_JUNCTION:
			c = edge
		elif _plan_n > 0 and (g.edge_flags(_plan[0]) & RoadGraph.EF_JUNCTION) and g.edge_length(edge) - s < 45.0:
			c = _plan[0]
		if c >= 0:
			t = g.edge_turn(c)
			# entering a roundabout is not signalled; leaving it is (left)
			var ol := shared.edge_out_lane[c]
			if ol >= 0 and (g.edge_flags(ol) & RoadGraph.EF_ROUNDABOUT):
				t = RoadGraph.TURN_NONE
		if t == RoadGraph.TURN_LEFT:
			ind = -1
		elif t == RoadGraph.TURN_RIGHT or t == RoadGraph.TURN_UTURN:
			ind = 1
	if ind < 0:
		f |= NetProtocol.NF_INDICATOR_L
	elif ind > 0:
		f |= NetProtocol.NF_INDICATOR_R
	flags = f
	if _yield_t > 0.0 and not emergency:
		state = ST_YIELD
	elif _lc_from >= 0:
		state = ST_LANE_CHANGE
	elif v < 0.2:
		state = ST_WAIT
	else:
		state = ST_DRIVE

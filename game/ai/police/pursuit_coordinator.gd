class_name PursuitCoordinator
extends RefCounted
## One per pursuit group: decides at 2 Hz who chases whom and how.
##
##   dispatch  - units per heat from PoliceTuning (patrol / HWP / trail bike /
##               helicopter), one dispatch per `dispatch_interval_s`
##   targets   - PursuitState.pick_target() with each unit's own sight, sticky;
##               a unit that witnesses an offence switches to that rider
##   SEEN      - nearest car paces behind; with two cars close and the rider
##               slow enough: box-in (one ahead slowing, one beside); HWP
##               interceptors flank on the parallel streets and cut in ahead
##   off the car network - nearest car holds at the mouth ("stuck", radios the
##               direction), the others drive round to the predicted far end
##   SEARCHING - fan out over the lanes ahead of the last sighting
##   COOLDOWN  - stand down to one car
##   roadblocks on arterials at heat 3+, removed when bypassed
##
## Units only ever act on what police have SEEN (HeatSystem.PlayerRec.known_*).

const DECIDE_S := 0.5
const DISPATCH_ORDER: Array[int] = [PoliceUnit.Kind.PATROL, PoliceUnit.Kind.HWP, PoliceUnit.Kind.BIKE, PoliceUnit.Kind.HELI]


class Block:
	extends RefCounted
	var pos := Vector3.ZERO
	var dir := Vector3.ZERO
	var cars: Array[PoliceUnit] = []
	var age := 0.0
	var target := 0


var group_id := 0
var director: PoliceDirector
var heat: HeatSystem
var pursuit: PursuitState
var graph: RoadGraph
var tuning: PoliceTuning
var units: Array[PoliceUnit] = []
var blocks: Array[Block] = []
var boxing := false
var stat_boxins := 0
var stat_blocks := 0

var wa_edge := -1                  ## result of _walk_ahead()
var wa_s := 0.0

var _decide_t := 0.0
var _dispatch_t := 0.0
var _retarget_t := 0.0
var _heli_rearm_t := 0.0
var _block_cool := 0.0
var _search_rot := 0
var _search_t := 0.0
var _search_for := 0
var _box_lock_t := 0.0
var _stopped: Dictionary = {}      ## player id -> true while the stopped-rider slots are in use
var _trim := false
var _last_h := 0
var _vis: Dictionary = {}
var _cars: Array[PoliceUnit] = []
var _cand := PackedInt32Array()
var _span_lo := 0.0
var _span_hi := 0.0


func setup(p_group: int, p_director: PoliceDirector) -> void:
	group_id = p_group
	director = p_director
	heat = p_director.heat
	pursuit = p_director.pursuit
	graph = p_director.graph
	tuning = p_director.tuning
	_decide_t = 0.0


func adopt(u: PoliceUnit) -> void:
	if not units.has(u):
		units.append(u)
	u.group_id = group_id
	pursuit.assign_unit(group_id, u.id)


func drop(u: PoliceUnit) -> void:
	units.erase(u)
	pursuit.release_unit(group_id, u.id)
	heat.notify_release(group_id, u)
	director.release(u)


## Group closed (or merged away): hand every unit back.
func close() -> void:
	for b: Block in blocks:
		_remove_block_cars(b)
		heat.notify_roadblock(group_id, b.pos, false, false)
	blocks.clear()
	units.clear()


func count_kind(kind: int) -> int:
	var n := 0
	for u: PoliceUnit in units:
		if u.kind == kind:
			n += 1
	return n


func tick(dt: float) -> void:
	_dispatch_t -= dt
	_heli_rearm_t -= dt
	_decide_t -= dt
	if _decide_t > 0.0:
		return
	_decide_t = DECIDE_S
	var g := pursuit.get_group(group_id)
	if g == null:
		return
	var h := g.heat(pursuit)
	_prune()
	_dispatch(g, h)
	_retarget(g)
	_orders(g, h)
	_roadblocks(g, h)


func _prune() -> void:
	for i: int in range(units.size() - 1, -1, -1):
		var u := units[i]
		if not u.on_duty:
			units.remove_at(i)
			pursuit.release_unit(group_id, u.id)
		elif u.kind == PoliceUnit.Kind.HELI and (u as PoliceHelicopter).mode == PoliceHelicopter.Mode.LEAVE:
			units.remove_at(i)
			pursuit.release_unit(group_id, u.id)
			heat.notify_release(group_id, u)
			u.group_id = 0
			_heli_rearm_t = tuning.heli_rearm_s


# ---------------------------------------------------------------- dispatch ---

func _dispatch(g: PursuitState.Group, h: int) -> void:
	if g.state == PursuitState.GroupState.COOLDOWN:
		# Stand down: the car nearest the last sighting keeps looking, the
		# rest go home.
		var keep: PoliceUnit = null
		var keep_d := 1e18
		for u: PoliceUnit in units:
			if u.kind == PoliceUnit.Kind.PATROL or u.kind == PoliceUnit.Kind.HWP:
				var d := u.pos.distance_squared_to(g.last_seen)
				if d < keep_d:
					keep_d = d
					keep = u
		for i: int in range(units.size() - 1, -1, -1):
			if units[i] != keep:
				drop(units[i])
		return
	# Units already on the job stay when the heat rises (patrol cars hand over
	# gradually); they are only sent home when it drops.
	if h < _last_h:
		_trim = true
	elif h > _last_h:
		_trim = false
	_last_h = h
	if _dispatch_t > 0.0:
		return
	for kind: int in DISPATCH_ORDER:
		var want := tuning.unit_count(kind, h)
		if kind == PoliceUnit.Kind.HELI and _heli_rearm_t > 0.0:
			continue
		var have := count_kind(kind)
		if _trim and have > want and kind != PoliceUnit.Kind.HELI:
			# Heat went down: send the farthest one home.
			var far: PoliceUnit = null
			var far_d := -1.0
			for u: PoliceUnit in units:
				if u.kind == kind:
					var d2 := u.pos.distance_squared_to(g.last_seen)
					if d2 > far_d:
						far_d = d2
						far = u
			if far != null:
				drop(far)
				_dispatch_t = tuning.dispatch_interval_s
				return
		if have >= want:
			continue
		var u := director.dispatch(kind, g.last_seen)
		if u == null:
			continue
		adopt(u)
		u.role = PoliceUnit.Role.AIR if kind == PoliceUnit.Kind.HELI else PoliceUnit.Role.CHASER
		u.lights = true
		u.siren = kind != PoliceUnit.Kind.HELI
		if u.target_id == 0 and not g.members.is_empty():
			u.target_id = g.members[0]
		if kind != PoliceUnit.Kind.HELI:
			u.order_chase(u.target_id, PoliceUnit.Role.CHASER, -tuning.follow_gap_m, 0.0)
		heat.notify_dispatch(group_id, u)
		_dispatch_t = tuning.dispatch_interval_s / maxf(tuning.difficulty, 0.25)
		return


# ----------------------------------------------------------------- targets ---

func _retarget(g: PursuitState.Group) -> void:
	_retarget_t -= DECIDE_S
	var full := _retarget_t <= 0.0
	if full:
		_retarget_t = 4.0
	for u: PoliceUnit in units:
		if u.kind == PoliceUnit.Kind.ROADBLOCK:
			continue
		if u.retarget_to != 0:
			# Distraction: the rider this unit just watched offending.
			# (the offender may take a moment to be merged into this group)
			if g.members.has(u.retarget_to):
				u.target_id = u.retarget_to
				u.retarget_to = 0
				continue
			if heat.tick_count - u.retarget_tick > 90:
				u.retarget_to = 0
		var cur_ok := g.members.has(u.target_id)
		if cur_ok and not full and u.sees(u.target_id):
			continue
		_vis.clear()
		var sees_other := false
		for m: int in g.members:
			var vis := u.sees(m)
			_vis[m] = vis
			if vis and m != u.target_id:
				sees_other = true
		if cur_ok and not full and not sees_other:
			continue
		var pick := pursuit.pick_target(group_id, u.pos, _vis)
		if pick != 0:
			u.target_id = pick


# ------------------------------------------------------------------ orders ---

func _orders(g: PursuitState.Group, h: int) -> void:
	var any_box := false
	for m: int in g.members:
		var r := heat.get_rec(m)
		if r == null or r.heat <= 0:
			continue
		var was_stopped: bool = _stopped.get(m, false)
		var is_stopped := r.speed < (tuning.stopped_exit_speed if was_stopped else tuning.stopped_enter_speed)
		if is_stopped != was_stopped:
			_stopped[m] = is_stopped
		var bike_k := 0
		# Cars after this rider, nearest first.
		_cars.clear()
		for u: PoliceUnit in units:
			if u.target_id != m:
				continue
			if u.kind == PoliceUnit.Kind.PATROL or u.kind == PoliceUnit.Kind.HWP:
				var d := u.dist_to(r.last_seen)
				var at := _cars.size()
				_cars.append(u)
				while at > 0 and _cars[at - 1].dist_to(r.last_seen) > d:
					_cars[at] = _cars[at - 1]
					at -= 1
				_cars[at] = u
			elif u.kind == PoliceUnit.Kind.BIKE:
				_order_bike(u, r, bike_k if is_stopped else -1)
				bike_k += 1
		match r.status:
			HeatSystem.Status.SEEN:
				if r.known_off:
					_orders_off_network(r, false)
				elif r.seen:
					if _orders_seen(r, h):
						any_box = true
				else:
					# Brief loss: carry on to where the rider was last seen.
					for u: PoliceUnit in _cars:
						if u.order != PoliceUnit.Order.CHASE:
							u.order_chase(m, PoliceUnit.Role.CHASER, -tuning.follow_gap_m, 0.0)
			HeatSystem.Status.SEARCHING:
				if r.known_off and r.known_car_edge >= 0:
					_orders_off_network(r, true)
				else:
					_orders_search(r)
			_:
				for u: PoliceUnit in _cars:
					u.order_wander(PoliceUnit.Role.SEARCHER, 9.0)
	# A rider who breaks out of a locked box-in is a serious escalation.
	var locked := false
	for u: PoliceUnit in units:
		if u.box_slow and u.box_locked:
			locked = true
			var r2 := heat.get_rec(u.target_id)
			if _box_lock_t > 2.0 and r2 != null and r2.speed > 10.0 and u.dist_to(r2.pos) > 18.0:
				heat.report_offence(u.target_id, &"boxin_escaped")
				_box_lock_t = 0.0
	_box_lock_t = _box_lock_t + DECIDE_S if locked else maxf(0.0, _box_lock_t - DECIDE_S * 0.25)
	if any_box and not boxing:
		stat_boxins += 1
	boxing = any_box


# Rider in sight on the car network. Returns true while a box-in is on.
func _orders_seen(r: HeatSystem.PlayerRec, h: int) -> bool:
	var t := tuning
	var n := _cars.size()
	if n == 0:
		return false
	# Slow or stopped (a bust in the making): stop around the rider.
	if r.car_edge >= 0 and _stopped.get(r.id, false):
		return _orders_stopped(r)
	var box := h >= 2 and n >= 2 and r.speed <= t.box_max_target_speed \
			and _cars[1].dist_to(r.pos) < 70.0
	if box:
		# Sticky roles: keep whoever already holds a slot.
		var ahead: PoliceUnit = null
		var side: PoliceUnit = null
		var side2: PoliceUnit = null
		for u: PoliceUnit in _cars:
			if u.order == PoliceUnit.Order.CHASE and u.target_id == r.id:
				if u.role == PoliceUnit.Role.BOX_AHEAD and ahead == null:
					ahead = u
				elif u.role == PoliceUnit.Role.BOX_SIDE and u.form_lateral > 0.0 and side == null:
					side = u
				elif u.role == PoliceUnit.Role.BOX_SIDE and u.form_lateral < 0.0 and side2 == null:
					side2 = u
		# With a third car the kerb side is closed too (a rider who filters
		# past on the free side cannot be boxed by two cars).
		var want2 := t.box_kerb_side and n >= 3
		if not want2:
			side2 = null
		for u: PoliceUnit in _cars:
			if u == ahead or u == side or u == side2:
				continue
			if ahead == null:
				ahead = u
			elif side == null:
				side = u
			elif side2 == null and want2:
				side2 = u
		var k := 0
		for u: PoliceUnit in _cars:
			if u == ahead:
				u.order_chase(r.id, PoliceUnit.Role.BOX_AHEAD, t.ahead_gap_m, 0.0, true)
			elif u == side:
				u.order_chase(r.id, PoliceUnit.Role.BOX_SIDE, 0.5, t.side_gap_m)
			elif u == side2:
				u.order_chase(r.id, PoliceUnit.Role.BOX_SIDE, 0.5, -t.side_gap_m)
			else:
				_order_support(u, r, k)
				k += 1
		return true
	_cars[0].order_chase(r.id, PoliceUnit.Role.CHASER, -t.follow_gap_m, 0.0)
	for i: int in range(1, n):
		_order_support(_cars[i], r, i - 1)
	return false


# Rider slow or stopped on the car network: the cars take distinct slots
# around them and brake to a halt there - behind (rear_gap_m), in front
# (stop_ahead_gap_m), then beside on whichever sides are car lanes. Slots are
# sticky; a free car takes the free slot nearest to where it already is.
# Further cars queue behind. Returns true when two or more slots are taken.
func _orders_stopped(r: HeatSystem.PlayerRec) -> bool:
	var t := tuning
	var tdir := graph.sample_dir(r.car_edge, r.car_s)
	tdir.y = 0.0
	var rx := -tdir.z
	var rz := tdir.x
	# slot -> [ahead, lateral]
	var slot_ahead := PackedFloat32Array([-t.rear_gap_m, t.stop_ahead_gap_m, 0.5, 0.5])
	var slot_lat := PackedFloat32Array([0.0, 0.0, t.side_gap_m, -t.side_gap_m])
	var usable: Array[bool] = [true, true, false, false]
	for k: int in [2, 3]:
		var p := Vector3(r.pos.x + tdir.x * slot_ahead[k] + rx * slot_lat[k], r.pos.y,
				r.pos.z + tdir.z * slot_ahead[k] + rz * slot_lat[k])
		if graph.nearest_edge_fast(p, RoadGraph.MASK_CAR, 6.0) and graph.is_car_lane(graph.near_edge) \
				and graph.near_dist <= graph.edge_width(graph.near_edge) * 0.5 + t.slot_kerb_slack_m:
			usable[k] = true
	var holder: Array[PoliceUnit] = [null, null, null, null]
	for u: PoliceUnit in _cars:
		if u.order != PoliceUnit.Order.CHASE or u.target_id != r.id:
			continue
		var k := -1
		if u.role == PoliceUnit.Role.CHASER and u.form_lateral == 0.0 and u.form_ahead == slot_ahead[0]:
			k = 0
		elif u.role == PoliceUnit.Role.BOX_AHEAD:
			k = 1
		elif u.role == PoliceUnit.Role.BOX_SIDE:
			k = 2 if u.form_lateral > 0.0 else 3
		if k >= 0 and usable[k] and holder[k] == null:
			holder[k] = u
	var queued := 0
	var taken := 0
	for u: PoliceUnit in _cars:
		var k := holder.find(u)
		if k < 0:
			var relx := u.pos.x - r.pos.x
			var relz := u.pos.z - r.pos.z
			var lon := relx * tdir.x + relz * tdir.z
			var lat := relx * rx + relz * rz
			var best_d := 1e18
			for j: int in 4:
				if not usable[j] or holder[j] != null:
					continue
				var dl := lon - slot_ahead[j]
				var dw := lat - slot_lat[j]
				# Getting past the rider to a slot further on costs extra.
				var d := dl * dl + dw * dw + (64.0 if lon < 0.0 and slot_ahead[j] > 0.0 and j == 1 else 0.0)
				if d < best_d:
					best_d = d
					k = j
			if k >= 0:
				holder[k] = u
		match k:
			0: u.order_chase(r.id, PoliceUnit.Role.CHASER, slot_ahead[0], 0.0)
			1: u.order_chase(r.id, PoliceUnit.Role.BOX_AHEAD, slot_ahead[1], 0.0, true)
			2, 3: u.order_chase(r.id, PoliceUnit.Role.BOX_SIDE, slot_ahead[k], slot_lat[k])
			_:
				queued += 1
				u.order_chase(r.id, PoliceUnit.Role.CHASER, -t.rear_gap_m - 6.5 * queued, 0.0)
		if k >= 0:
			taken += 1
	return taken >= 2


# Cars beyond the lead / box pair: interceptors flank, patrol cars queue up.
func _order_support(u: PoliceUnit, r: HeatSystem.PlayerRec, k: int) -> void:
	var t := tuning
	if u.kind != PoliceUnit.Kind.HWP:
		u.order_chase(r.id, PoliceUnit.Role.CHASER, -t.follow_gap_m - 6.5 * (k + 1), 0.0)
		return
	var tdir := graph.sample_dir(r.car_edge, r.car_s)
	if r.vel.x * tdir.x + r.vel.z * tdir.z < -1.0:
		tdir = -tdir
	var relx := u.pos.x - r.pos.x
	var relz := u.pos.z - r.pos.z
	var lon := relx * tdir.x + relz * tdir.z
	var dist := sqrt(relx * relx + relz * relz)
	if dist < 45.0 and u.sees(r.id):
		u.order_chase(r.id, PoliceUnit.Role.CHASER, -t.follow_gap_m - 6.5 * (k + 1), 0.0)
		return
	if lon > 25.0 and dist < 220.0:
		# Ahead of the rider: cut in on their street and hold the lane.
		if _walk_ahead(r.car_edge, r.car_s, maxf(30.0, lon - 12.0), false):
			u.order_goto(wa_edge, wa_s, true, PoliceUnit.Role.BLOCKER)
			return
	var side := 1.0 if (k % 2) == 0 else -1.0
	if u is PoliceInterceptor:
		(u as PoliceInterceptor).flank_side = side
	var lead := clampf(r.speed * 7.0, 70.0, 240.0)
	var p := Vector3(r.pos.x + tdir.x * lead - tdir.z * side * t.flank_offset_m, r.pos.y,
			r.pos.z + tdir.z * lead + tdir.x * side * t.flank_offset_m)
	if graph.nearest_edge_fast(p, RoadGraph.MASK_ROAD, 70.0) and graph.is_car_lane(graph.near_edge):
		u.order_goto(graph.near_edge, graph.near_s, false, PoliceUnit.Role.FLANKER)
	else:
		u.order_chase(r.id, PoliceUnit.Role.CHASER, -t.follow_gap_m - 6.5 * (k + 1), 0.0)


# Rider seen leaving the car network (laneway, steps, park): one car holds the
# mouth it cannot enter and radios it in, the next covers the predicted far
# end. With `searching` (sight lost in there) both keep their posts and any
# further cars fan out. Posts are sticky so that cars do not swap ends.
func _orders_off_network(r: HeatSystem.PlayerRec, searching: bool) -> void:
	var n := _cars.size()
	if n == 0 or r.known_car_edge < 0:
		return
	var exit_e := r.known_exit_edge
	var holder: PoliceUnit = null
	var cover: PoliceUnit = null
	for u: PoliceUnit in _cars:
		if u.order != PoliceUnit.Order.GOTO:
			continue
		if u.role == PoliceUnit.Role.HOLDER and u.goal_edge == r.known_car_edge and holder == null:
			holder = u
		elif u.role == PoliceUnit.Role.FLANKER and u.goal_edge == exit_e and cover == null:
			cover = u
	# A lone car gives the mouth a few seconds, then drives round.
	var lone_moves := n == 1 and exit_e >= 0 and _cars[0].post_s >= tuning.hold_time_s
	if lone_moves:
		if cover == null:
			cover = _cars[0]
		holder = null
	else:
		if holder == null:
			for u: PoliceUnit in _cars:
				if u != cover:
					holder = u
					break
		if cover == null and exit_e >= 0:
			for u: PoliceUnit in _cars:
				if u != holder:
					cover = u
					break
	var extra := 0
	for u: PoliceUnit in _cars:
		if u == holder:
			u.order_goto(r.known_car_edge, r.known_car_s, true, PoliceUnit.Role.HOLDER)
			if u.arrived:
				u.post_s += DECIDE_S
				if not u.stuck:
					u.stuck = true
					var hd := Vector3.ZERO
					if r.known_edge >= 0:
						hd = graph.sample_dir(r.known_edge, r.known_s)
					heat.notify_stuck(group_id, u, hd)
		elif u == cover:
			u.stuck = false
			u.order_goto(exit_e, r.known_exit_s, true, PoliceUnit.Role.FLANKER)
		elif searching or exit_e < 0:
			u.stuck = false
			if u.order != PoliceUnit.Order.WANDER:
				u.order_wander(PoliceUnit.Role.SEARCHER, 10.0)
		else:
			# Queue up short of the far end.
			extra += 1
			u.stuck = false
			u.order_goto(exit_e, maxf(0.0, r.known_exit_s - 9.0 * extra), true, PoliceUnit.Role.FLANKER)


func _orders_search(r: HeatSystem.PlayerRec) -> void:
	var n := _cars.size()
	if n == 0:
		return
	if _search_for != r.id or _cand.is_empty():
		_search_for = r.id
		_search_t = 0.0
		_search_rot = 0
		_build_search(r)
	_search_t += DECIDE_S
	if _search_t >= 8.0:
		_search_t = 0.0
		_search_rot += 1
	var nc := _cand.size()
	for i: int in n:
		var u := _cars[i]
		u.stuck = false
		if nc == 0:
			u.order_wander(PoliceUnit.Role.SEARCHER, 10.0)
			continue
		var e := _cand[(i * maxi(1, nc / maxi(n, 1)) + _search_rot * 3) % nc]
		if u.order == PoliceUnit.Order.GOTO and u.goal_edge == e and u.arrived:
			u.order_wander(PoliceUnit.Role.SEARCHER, 10.0)
		elif u.order != PoliceUnit.Order.WANDER or _search_t == 0.0:
			u.order_goto(e, graph.edge_length(e) * 0.5, false, PoliceUnit.Role.SEARCHER, 18.0)


# Lanes worth checking: the predicted far end first, then everything a few
# junctions on from the last sighting (breadth first = a fan).
func _build_search(r: HeatSystem.PlayerRec) -> void:
	_cand.clear()
	if r.known_off and r.known_exit_edge >= 0:
		_cand.append(r.known_exit_edge)
	var start := r.known_car_edge
	if start < 0:
		return
	var g := graph
	var head := _cand.size()
	_cand.append(start)
	while head < _cand.size() and _cand.size() < 18:
		var e := _cand[head]
		head += 1
		for o: int in g.out_edges(g.edge_to(e)):
			if not g.is_car_lane(o) or _cand.has(o) or _cand.size() >= 18:
				continue
			_cand.append(o)
	# Junction connectors are only stepping stones.
	for i: int in range(_cand.size() - 1, -1, -1):
		if (g.edge_flags(_cand[i]) & RoadGraph.EF_JUNCTION) != 0 and _cand.size() > 1:
			_cand.remove_at(i)


# `stop_slot` >= 0: the rider is slow / stopped and this is the k-th bike on
# them - it stops on its own diagonal (the cars take rear, front and sides).
func _order_bike(u: PoliceUnit, r: HeatSystem.PlayerRec, stop_slot: int = -1) -> void:
	match r.status:
		HeatSystem.Status.SEEN:
			if stop_slot >= 0:
				# Behind on either side first, then ahead and wider (clear of the side cars).
				var d := tuning.bike_slot_m + 1.6 * float(stop_slot / 4)
				var front := (stop_slot & 2) != 0
				var lat := (d + 1.4 if front else d) * (1.0 if (stop_slot & 1) == 0 else -1.0)
				u.order_chase(r.id, PoliceUnit.Role.CHASER, d if front else -d - 1.0, lat)
			else:
				u.order_chase(r.id, PoliceUnit.Role.CHASER, 0.0, 0.0)
		HeatSystem.Status.SEARCHING:
			if r.known_edge >= 0 and not (u.order == PoliceUnit.Order.WANDER):
				if u.order == PoliceUnit.Order.GOTO and u.arrived:
					u.order_wander(PoliceUnit.Role.SEARCHER, 9.0)
				else:
					u.order_goto(r.known_edge, r.known_s, false, PoliceUnit.Role.SEARCHER, 16.0)
		_:
			u.order_wander(PoliceUnit.Role.SEARCHER, 8.0)


# -------------------------------------------------------------- prediction ---

## Walks `dist` metres forward from (e, at) along the most likely route:
## straight on, preferring arterials when asked. Result in wa_edge / wa_s.
func _walk_ahead(e: int, at: float, dist: float, arterial: bool) -> bool:
	var g := graph
	if e < 0:
		return false
	for guard: int in 96:
		var rem := g.edge_length(e) - at
		if dist <= rem and (g.edge_flags(e) & RoadGraph.EF_JUNCTION) == 0:
			wa_edge = e
			wa_s = at + maxf(dist, 0.0)
			return true
		dist -= rem
		var end_dir := g.sample_dir(e, g.edge_length(e))
		var best := -1
		var best_score := -1e9
		for o: int in g.out_edges(g.edge_to(e)):
			var fl := g.edge_flags(o)
			if (fl & RoadGraph.EF_CAR_OK) == 0:
				continue
			var turn := g.edge_turn(o)
			if turn == RoadGraph.TURN_UTURN or (fl & RoadGraph.EF_DEAD_END) != 0:
				continue
			var score := g.sample_dir(o, g.edge_length(o)).dot(end_dir)
			if turn == RoadGraph.TURN_STRAIGHT:
				score += 0.5
			if arterial and (fl & RoadGraph.EF_ARTERIAL) != 0:
				score += 0.75
			if score > best_score:
				best_score = score
				best = o
		if best < 0:
			return false
		e = best
		at = 0.0
	return false


# --------------------------------------------------------------- roadblocks ---

func _roadblocks(g: PursuitState.Group, h: int) -> void:
	var t := tuning
	_block_cool -= DECIDE_S
	for i: int in range(blocks.size() - 1, -1, -1):
		var b := blocks[i]
		b.age += DECIDE_S
		var r := heat.get_rec(b.target)
		var passed := false
		var drop_it := b.age > t.roadblock_timeout_s or r == null or r.heat < 3
		if r != null and not drop_it:
			var rel := r.pos - b.pos
			passed = rel.x * b.dir.x + rel.z * b.dir.z > t.roadblock_bypass_m
			if rel.length() > t.roadblock_max_ahead_m * 1.5:
				drop_it = true
		if passed or drop_it:
			_remove_block_cars(b)
			blocks.remove_at(i)
			heat.notify_roadblock(group_id, b.pos, false, passed)
	if g.state != PursuitState.GroupState.PURSUIT or _block_cool > 0.0:
		return
	if blocks.size() >= t.by_heat_i(t.roadblocks, h):
		return
	for m: int in g.members:
		var r := heat.get_rec(m)
		if r == null or r.heat < 3 or not r.seen or not r.reachable or r.speed < t.roadblock_min_target_speed:
			continue
		if (graph.edge_flags(r.car_edge) & RoadGraph.EF_ARTERIAL) == 0:
			continue
		# Travel direction decides which lane direction to predict along.
		var e := r.car_edge
		var at := r.car_s
		var d0 := graph.sample_dir(e, at)
		if r.vel.x * d0.x + r.vel.z * d0.z < 0.0:
			var opp := graph.edge_opposite(e)
			if opp < 0:
				continue
			graph.project_on_edge(opp, r.pos)
			e = opp
			at = graph.near_s
		var ahead := clampf(r.speed * t.roadblock_lead_s, t.roadblock_min_ahead_m, t.roadblock_max_ahead_m)
		if not _walk_ahead(e, at, ahead, true):
			continue
		if (graph.edge_flags(wa_edge) & RoadGraph.EF_ARTERIAL) == 0:
			continue
		var p := graph.sample(wa_edge, wa_s)
		if p.distance_to(r.pos) < t.roadblock_min_ahead_m * 0.8:
			continue
		var clash := false
		for b: Block in blocks:
			if b.pos.distance_to(p) < 150.0:
				clash = true
		if clash:
			continue
		if _place_block(r, wa_edge, wa_s):
			_block_cool = t.roadblock_cooldown_s
			return


func _span_add(lane: int, frac: float, c: Vector3, rx: float, rz: float) -> void:
	var p := graph.sample(lane, frac * graph.edge_length(lane))
	var o := (p.x - c.x) * rx + (p.z - c.z) * rz
	var hw := graph.edge_width(lane) * 0.5
	_span_lo = minf(_span_lo, o - hw)
	_span_hi = maxf(_span_hi, o + hw)


# Angled cars across the whole carriageway with one bike-sized opening.
func _place_block(r: HeatSystem.PlayerRec, e: int, at: float) -> bool:
	var g := graph
	var t := tuning
	var c := g.sample(e, at)
	var dir := g.sample_dir(e, at)
	dir.y = 0.0
	dir = dir.normalized()
	var rx := -dir.z
	var rz := dir.x
	var frac := at / maxf(g.edge_length(e), 0.01)
	_span_lo = 0.0
	_span_hi = 0.0
	_span_add(e, frac, c, rx, rz)
	var opp := g.edge_opposite(e)
	for side: int in 2:
		var nb := g.edge_left_neighbour(e) if side == 0 else g.edge_right_neighbour(e)
		var guard := 0
		while nb >= 0 and guard < 6:
			guard += 1
			_span_add(nb, frac, c, rx, rz)
			if opp < 0:
				opp = g.edge_opposite(nb)
			nb = g.edge_left_neighbour(nb) if side == 0 else g.edge_right_neighbour(nb)
	if opp >= 0:
		_span_add(opp, 1.0 - frac, c, rx, rz)
		for side: int in 2:
			var nb := g.edge_left_neighbour(opp) if side == 0 else g.edge_right_neighbour(opp)
			var guard := 0
			while nb >= 0 and guard < 6:
				guard += 1
				_span_add(nb, 1.0 - frac, c, rx, rz)
				nb = g.edge_left_neighbour(nb) if side == 0 else g.edge_right_neighbour(nb)
	var sp: Array = t.specs[PoliceUnit.Kind.ROADBLOCK]
	var ang := deg_to_rad(t.roadblock_angle_deg)
	# Width a car parked across the road at `ang` covers.
	var span := float(sp[4]) * cos(ang) + float(sp[5]) * sin(ang)
	var road_w := _span_hi - _span_lo
	var n := clampi(ceili((road_w - t.roadblock_gap_m) / span), 2, t.roadblock_max_cars)
	var total := n * span + t.roadblock_gap_m
	var x := (_span_lo + _span_hi) * 0.5 - total * 0.5
	var b := Block.new()
	b.pos = c
	b.dir = dir
	b.target = r.id
	for i: int in n:
		if i == n / 2:
			x += t.roadblock_gap_m
		var lat := x + span * 0.5
		x += span
		var sgn := 1.0 if (i % 2) == 0 else -1.0
		var hd := Vector3(rx * cos(ang) + dir.x * sin(ang) * sgn, 0.0, rz * cos(ang) + dir.z * sin(ang) * sgn)
		var car := director.spawn_roadblock_car(Vector3(c.x + rx * lat, c.y, c.z + rz * lat), hd)
		if car == null:
			break
		car.group_id = group_id
		car.target_id = r.id
		car.role = PoliceUnit.Role.BLOCKER
		b.cars.append(car)
		pursuit.assign_unit(group_id, car.id)
		heat.notify_dispatch(group_id, car)
	if b.cars.size() < 2:
		_remove_block_cars(b)
		return false
	blocks.append(b)
	stat_blocks += 1
	heat.notify_roadblock(group_id, c, true)
	return true


func _remove_block_cars(b: Block) -> void:
	for car: PoliceUnit in b.cars:
		pursuit.release_unit(group_id, car.id)
		director.despawn(car)
	b.cars.clear()

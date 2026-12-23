class_name PoliceTrailBike
extends PoliceUnit
## Trail Bike Unit (heat 4-5): rides every lane kind (footpaths, steps,
## laneways, trails) and, with the rider in sight and close, leaves the graph
## and steers straight at them (open ground is assumed obstacle free: the
## line-of-sight test that allowed the move is the only obstacle check).
## Slower than the apex bikes, but agile.
##
## Car lanes and the path network (footpaths, crossings, laneways, steps,
## trails) are separate graphs that only lie next to each other, so the bike
## is always on ONE of them and hops across where they are adjacent: it routes
## to the lane of its own network nearest the destination's end, then moves
## its carrot onto the other network.

const NET_CAR := 0
const NET_PATH := 1
const MASK_PATH := RoadGraph.MASK_ALL & ~RoadGraph.MASK_ROAD

var direct := false
var net := NET_CAR
var _rejoin_t := 0.0
var _rejoin := Vector3.ZERO
var _has_rejoin := false
var _rejoin_r := 0.0
var _xfer_dest := -1               ## final lane on the other network
var _xfer_pos := Vector3.ZERO
var _xfer_t := 0.0


func place(e: int, at: float) -> void:
	_set_net(NET_CAR if graph.is_car_lane(e) else NET_PATH)
	_xfer_dest = -1
	direct = false
	super.place(e, at)


func _set_net(n: int) -> void:
	net = n
	if n == NET_CAR:
		kind_mask = RoadGraph.MASK_CAR
		require_flags = RoadGraph.EF_CAR_OK
	else:
		kind_mask = MASK_PATH
		require_flags = 0


func _chase_dest(r: HeatSystem.PlayerRec) -> int:
	return r.known_edge


func _tick_chase(dt: float) -> void:
	var r := heat.get_rec(target_id)
	if r != null and r.heat > 0 and r.seen and sees(r.id) and absf(r.pos.y - pos.y) < 8.0:
		var rng_m := tuning.bike_direct_range_m * (1.25 if direct else 1.0)
		if dist_to(r.pos) <= rng_m:
			direct = true
			edge = -1
			_xfer_dest = -1
			if form_ahead != 0.0 or form_lateral != 0.0:
				# Slow / stopped rider: pull up on this bike's own diagonal
				# (lane frame when the rider is on a street, else world axes).
				var fx := 0.0
				var fz := -1.0
				if r.car_edge >= 0:
					var tdir := graph.sample_dir(r.car_edge, r.car_s)
					var tl := sqrt(tdir.x * tdir.x + tdir.z * tdir.z)
					if tl > 0.001:
						fx = tdir.x / tl
						fz = tdir.z / tl
				_drive_direct(dt, Vector3(r.pos.x + fx * form_ahead - fz * form_lateral, r.pos.y,
						r.pos.z + fz * form_ahead + fx * form_lateral), r.vel, 0.0)
			else:
				_drive_direct(dt, r.pos, r.vel, tuning.bike_standoff_m)
			pos.y = move_toward(pos.y, r.pos.y, 4.0 * dt)
			return
	if not _on_graph(dt):
		return
	super._tick_chase(dt)


func _tick_goto(dt: float) -> void:
	if _on_graph(dt):
		super._tick_goto(dt)


func _tick_wander(dt: float) -> void:
	if _on_graph(dt):
		super._tick_wander(dt)


func _tick_patrol(dt: float) -> void:
	if _on_graph(dt):
		super._tick_patrol(dt)


# True when the carrot is on a lane (after hopping networks if one is due).
func _on_graph(dt: float) -> bool:
	if direct or edge < 0:
		direct = false
		return _try_rejoin(dt)
	if _xfer_dest >= 0:
		_xfer_t -= dt
		var dx := _xfer_pos.x - pos.x
		var dz := _xfer_pos.z - pos.z
		if dx * dx + dz * dz < 16.0 * 16.0 and _xfer_t <= 0.0:
			_xfer_t = 0.5
			var want := NET_PATH if net == NET_CAR else NET_CAR
			var mask := MASK_PATH if want == NET_PATH else RoadGraph.MASK_CAR
			if graph.nearest_edge_fast(_xfer_pos, mask, 14.0) \
					and (want == NET_PATH or graph.is_car_lane(graph.near_edge)):
				_set_net(want)
				edge = graph.near_edge
				s = graph.near_s
				route.resize(1)
				route[0] = edge
				route_i = 0
				_plan_goal = -1
				_replan_t = 0.0
				_xfer_dest = -1
	return true


func _plan(dest: int) -> bool:
	if dest < 0 or edge < 0:
		return false
	var dest_net := NET_CAR if graph.is_car_lane(dest) else NET_PATH
	if dest_net == net:
		_xfer_dest = -1
		return super._plan(dest)
	# Other network: head for the lane of ours that lies beside the nearer
	# end of the destination lane.
	if heat.time_s < _path_fail_t:
		return false
	var g := graph
	var a := g.node_position(g.edge_from(dest))
	var b := g.node_position(g.edge_to(dest))
	if dist_to(b) < dist_to(a):
		var tmp := a
		a = b
		b = tmp
	for k: int in 2:
		var p := a if k == 0 else b
		if g.nearest_edge_fast(p, kind_mask, 16.0) and (net == NET_PATH or g.is_car_lane(g.near_edge)):
			var via := g.near_edge
			if super._plan(via):
				_plan_goal = dest
				_xfer_dest = dest
				_xfer_pos = p
				return true
	_path_fail_t = heat.time_s + 3.0
	return false


# Off the graph without a target in sight: ride to the nearest lane.
func _try_rejoin(dt: float) -> bool:
	_rejoin_t -= dt
	if _rejoin_t > 0.0 and not _has_rejoin:
		v = maxf(0.0, v - brake * dt)
		return false
	if _rejoin_t <= 0.0:
		_rejoin_t = 0.5
		_has_rejoin = false
		# widen the search step by step (a wide search is expensive)
		_rejoin_r = 12.0 if _rejoin_r <= 0.0 else minf(_rejoin_r * 3.0, 200.0)
		if graph.nearest_edge_fast(pos, RoadGraph.MASK_ALL, _rejoin_r):
			_rejoin_r = 0.0
			var e := graph.near_edge
			var at := graph.near_s
			if graph.near_dist < 4.0:
				_set_net(NET_CAR if graph.is_car_lane(e) else NET_PATH)
				edge = e
				s = minf(at + 1.0, graph.edge_length(e))
				route.resize(1)
				route[0] = e
				route_i = 0
				_plan_goal = -1
				_replan_t = 0.0
				return true
			_has_rejoin = true
			_rejoin = graph.sample(e, at)
	if _has_rejoin:
		_drive_direct(dt, _rejoin, Vector3.ZERO, 0.0)
		pos.y = move_toward(pos.y, _rejoin.y, 4.0 * dt)
	else:
		v = maxf(0.0, v - brake * dt)
	return false


# Free steering toward `goal` with a turn-rate limit from the lateral grip.
func _drive_direct(dt: float, goal: Vector3, goal_vel: Vector3, standoff: float) -> void:
	var dx := goal.x - pos.x
	var dz := goal.z - pos.z
	var d := sqrt(dx * dx + dz * dz)
	var v_des := 0.0
	if d > 0.01:
		var wx := dx / d
		var wz := dz / d
		var max_turn := lat_accel / maxf(v, 2.5) * dt
		var cur := atan2(heading.x, heading.z)
		var want := atan2(wx, wz)
		var nxt := cur + clampf(wrapf(want - cur, -PI, PI), -max_turn, max_turn)
		heading.x = sin(nxt)
		heading.z = cos(nxt)
		var align := maxf(0.25, heading.x * wx + heading.z * wz)
		# Speed of the goal away from us (negative: it is coming at us).
		var away := goal_vel.x * wx + goal_vel.z * wz
		var room := maxf(0.0, d - standoff - 1.0)
		if away >= 0.0:
			v_des = minf(max_speed, sqrt(away * away + 2.0 * brake * 0.6 * room)) * align
		else:
			v_des = maxf(0.0, minf(max_speed, sqrt(2.0 * brake * 0.6 * room)) + away * 1.5) * align
		if d < standoff + 1.0:
			v_des = minf(v_des, maxf(0.0, away - 1.0 - (standoff + 1.0 - d) * 2.0))
	if v_des > 0.0:
		v_des = _rider_envelope(v_des)
	if v_des > v:
		v = minf(v_des, v + accel * dt)
	else:
		v = maxf(v_des, v - brake * dt)
	pos.x += heading.x * v * dt
	pos.z += heading.z * v * dt

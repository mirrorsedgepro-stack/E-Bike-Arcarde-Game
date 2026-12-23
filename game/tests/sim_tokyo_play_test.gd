extends Node
## The living Tokyo map end to end, with real collision and bike physics:
## MapSession (tokyo, extended) + MapGameplay + LivingWorld (WorldSim, the
## loopback presentation, colliders, police, HUD) and a scripted rider.
##
##   godot --headless --path game --fixed-fps 120 res://tests/sim_tokyo_play_test.tscn
##   (add `-- --trace` for a state line every second)
##
## Phases (about 3 simulated minutes):
##   HEIGHTS  lane points of the road hints against the collision mesh
##   CRUISE   80 s through the street grid along the lanes: traffic around
##            the rider keeps left, nothing inside buildings, proxies sit on
##            the ground, pedestrians are drawn, signals cycle
##   HIT      head-on into a car: the bike is stopped by the collider, the
##            contact is reported, the rider is thrown
##   WHEELIE  a power wheelie in front of a patrol car: heat goes up, the HUD
##            shows it
##   ESCAPE   out of sight into a safehouse: pursuit ends with the bonus
##   BUST     wanted again, stopped beside a unit: busted, fine, back at the
##            spawn with no heat
## SKIPPED (exit 0) when the Tokyo files are not installed. Exit 1 on failure.

const SAVE_PATH := "user://test_sim_tokyo_play.json"
const P := preload("res://net/net_protocol.gd")
const CRUISE_SECONDS := 80.0
const CRUISE_SPEED := 8.5
const WHEELIE_TARGET := deg_to_rad(58.0)
const MAX_GROUND_ERROR := 0.35
const TIMEOUT_SECONDS := 330.0

enum Phase { SETTLE, HEIGHTS, CRUISE, HIT_SETUP, HIT, HIT_AFTER, WHEELIE_SETUP, WHEELIE_ROLL, WHEELIE_LIFT, WHEELIE_HOLD,
		HUD, ESCAPE, BUST_SETUP, BUST, BUST_AFTER, DONE }

var _session: MapSession
var _gameplay: MapGameplay
var _living: LivingWorld
var _bike: EBikeBody3D
var _sim: WorldSim
var _graph: RoadGraph
var _wallet: Node
var _phase := Phase.SETTLE
var _time := 0.0
var _phase_start := 0.0
var _failures: PackedStringArray = []
var _passes := 0
var _trace := false
var _prev_pitch := 0.0
var _wall0 := 0

# route following
var _edge := -1
var _junctions := 0
var _stuck_t := 0.0
var _down_t := 0.0
var _resets := 0

# cruise statistics
var _sample_t := 0.0
var _samples := 0
var _max_vehicles_near := 0
var _max_peds_drawn := 0
var _vehicles_checked := 0
var _in_building := 0
var _max_ground_err := 0.0
var _ground_bad := 0
var _keeps_left := 0
var _keeps_right := 0
var _with_lane := 0
var _against_lane := 0
var _signal_changes := 0
var _signal_prev := PackedInt32Array()
var _types_seen := PackedInt32Array()
var _min_y := 1e9
var _max_visible := 0
var _crashes := 0

# scenario state
var _hits: Array = []
var _hit_target: NpcProxy
var _attempt_spoiled := 0
var _hit_skip := {}   # cars a spoiled attempt involved: not picked again
var _hit_speed_before := 0.0
var _hit_min_dist := 1e9
var _unit: PoliceUnit
var _heat_before := 0
var _escaped: Array = []
var _busted: Array = []
var _cash_before := 0
var _attempt := 0


func _ready() -> void:
	_trace = OS.get_cmdline_user_args().has("--trace")
	var def := MapRegistry.get_map(&"tokyo")
	if def == null or not def.playable or not FileAccess.file_exists(def.road_hints_path):
		print("SKIP  sim_tokyo_play_test: the Tokyo map files are not installed (scripts/models/process_user_models.sh tokyo)")
		print("SIM TOKYO PLAY: SKIPPED")
		get_tree().quit(0)
		set_physics_process(false)
		return
	get_node(^"/root/SaveGame").use_path(SAVE_PATH)       # never the real save
	_wallet = get_node(^"/root/Wallet")
	def.sim["seed"] = 4242                                # reproducible world
	_wall0 = Time.get_ticks_msec()
	_session = def.instantiate() as MapSession
	_session.map_def = def
	_session.add_to_group(&"map_session")
	add_child(_session)
	_gameplay = MapGameplay.new()
	_gameplay.name = "Gameplay"
	_session.add_child(_gameplay)
	_bike = _session.bike
	_session.rider_input.enabled = false
	# Known engine-error spam in ChaseCamera._process (Vector3.slerp of two
	# almost parallel headings) on streets that are not exactly along -Z; the
	# camera is not under test here.
	_session.chase_camera.set_process(false)
	_living = _gameplay.living
	_check(_living != null, "LivingWorld started on Tokyo")
	if _living == null:
		_finish()
		return
	_sim = _living.sim()
	_graph = _living.data.graph
	_living.presenter.npc_hit.connect(func(type: int, closing: float, id: int) -> void:
		_hits.append([type, closing, id, _time])
		_log("npc_hit type %d closing %.1f m/s id %d" % [type, closing, id]))
	_living.pursuit.escaped.connect(func(cash: int, mult: float) -> void:
		_escaped.append([cash, mult])
		_log("ESCAPED cash %d x%.2f" % [cash, mult]))
	_living.pursuit.busted.connect(func(fine: int) -> void:
		_busted.append(fine)
		_log("BUSTED fine %d" % fine))
	_bike.crashed.connect(func(reason: int) -> void:
		_crashes += 1
		_log("bike crashed, reason %d" % reason))
	_types_seen.resize(P.NPC_TYPE_COUNT)
	print("loaded Tokyo + living world in %d ms: %d lanes, %d signal heads, %d safehouses, %d occluders" % [Time.get_ticks_msec() - _wall0,
			_graph.edge_count(), _living.heads.head_count, _living.data.safehouses.size(), _living.data.occluder_rects.size()])
	_check((_bike.collision_mask & NpcPresenter.LAYER_NPC) != 0, "bike body collides with the NPC layer")
	_check((int(_bike.get(&"ground_mask")) & NpcPresenter.LAYER_NPC) == 0, "ground rays do not see the NPC layer (roofs are not road)")
	_check(_living.heads.head_count >= 20, "signal heads at the signalised junctions (%d)" % _living.heads.head_count)
	_check(_living.safehouse_root.get_child_count() >= 4, "safehouse markers built (%d nodes)" % _living.safehouse_root.get_child_count())


# ------------------------------------------------------------------ frame ----

func _physics_process(delta: float) -> void:
	if _phase == Phase.DONE:
		return
	_time += delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	var speed: float = t.forward_speed
	var pitch: float = t.pitch_angle
	var pitch_rate := (pitch - _prev_pitch) / delta
	_prev_pitch = pitch
	var in_phase := _time - _phase_start
	_min_y = minf(_min_y, xf.origin.y)
	_max_visible = maxi(_max_visible, _living.presenter.visible_vehicles)
	if _trace and Engine.get_physics_frames() % 120 == 0:
		var v := _living.pursuit.get_pursuit_view()
		print("  [%6.1f s] %-13s pos %7.1f %5.2f %7.1f  %5.1f km/h  pitch %+5.1f  heat %d st %d  vis %d peds %d col %d  hits %d bails %d" % [_time,
				Phase.keys()[_phase], xf.origin.x, xf.origin.y, xf.origin.z, speed * 3.6, rad_to_deg(pitch), int(v[&"heat"]), int(v[&"status"]),
				_living.presenter.visible_vehicles, _living.presenter.crowd.drawn, _living.presenter.active_colliders, _living.hits, _living.bails])

	match _phase:
		Phase.SETTLE:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if in_phase >= 1.0:
				_enter(Phase.HEIGHTS)
		Phase.HEIGHTS:
			_check_heights()
			_edge = _lane_at(xf.origin, -xf.basis.z)
			_check(_edge >= 0, "the spawn is on a lane of the graph")
			_enter(Phase.CRUISE)
		Phase.CRUISE:
			_cruise(delta, t, xf, CRUISE_SPEED)
			_sample_t -= delta
			if _sample_t <= 0.0:
				_sample_t = 0.5
				_sample_world(xf.origin)
			if in_phase >= CRUISE_SECONDS:
				_report_cruise()
				_enter(Phase.HIT_SETUP)
		Phase.HIT_SETUP:
			_bike.set_input(0.0, 0.0, 0.4, 0.4)
			if in_phase >= 0.5 and _setup_hit():
				_enter(Phase.HIT)
			elif in_phase > 25.0:
				_fail("no car to ride into within 25 s")
				_enter(Phase.WHEELIE_SETUP)
		Phase.HIT:
			_ride_at_target(t, xf, in_phase)
		Phase.HIT_AFTER:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if in_phase >= 4.0:
				_enter(Phase.WHEELIE_SETUP)
		Phase.WHEELIE_SETUP:
			_bike.set_input(0.0, 0.0, 0.5, 0.5)
			if in_phase >= 0.5 and _setup_wheelie():
				_enter(Phase.WHEELIE_ROLL)
			elif in_phase > 40.0:
				_fail("no patrol car on a straight street within 40 s")
				_enter(Phase.ESCAPE)
		Phase.WHEELIE_ROLL:
			_bike.set_input(0.0, clampf((7.0 - speed) * 0.35 + 0.08, 0.0, 0.6) if in_phase > 0.8 else 0.0, 0.0, 0.0)
			if in_phase >= 2.6:
				_enter(Phase.WHEELIE_LIFT)
		Phase.WHEELIE_LIFT:
			_bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0)
			if pitch > deg_to_rad(15.0):
				_enter(Phase.WHEELIE_HOLD)
			elif in_phase > 3.0:
				_retry_wheelie("no lift within 3 s (pitch %.1f deg)" % rad_to_deg(pitch))
		Phase.WHEELIE_HOLD:
			var u := 0.15 + 2.5 * (WHEELIE_TARGET - pitch) - 0.9 * pitch_rate
			_bike.set_input(0.0, clampf(u, 0.0, 1.0), 0.0, clampf(-u * 0.8, 0.0, 1.0), 0.0, -1.0)
			var heat := int(_living.pursuit.get_pursuit_view()[&"heat"])
			if heat > _heat_before:
				_check(true, "a wheelie in view of a patrol car raised heat %d -> %d after %.1f s" % [_heat_before, heat, in_phase])
				_enter(Phase.HUD)
			elif t.crashed or in_phase > 6.0:
				_retry_wheelie("heat did not rise (crashed %s, %.1f s)" % [t.crashed, in_phase])
		Phase.HUD:
			# put the front wheel down, then read the HUD
			_bike.set_input(0.0, 0.0, 0.0, 0.25, 0.0, 0.6)
			if in_phase >= 0.6:
				_check_hud()
				_enter(Phase.ESCAPE)
		Phase.ESCAPE:
			_escape(in_phase)
		Phase.BUST_SETUP:
			_bike.set_input(0.0, 0.0, 1.0, 1.0)
			if in_phase >= 1.0 and _setup_bust():
				_enter(Phase.BUST)
			elif in_phase > 30.0:
				_fail("no police unit to stop beside within 30 s")
				_finish()
		Phase.BUST:
			_bike.set_input(0.0, 0.0, 1.0, 1.0)
			if not _busted.is_empty():
				_check(true, "stopped beside a unit: busted after %.1f s" % in_phase)
				_check(_session.hud.message.begins_with("BUSTED"), "HUD message '%s'" % _session.hud.message)
				_check(int(_living.pursuit.get_pursuit_view()[&"heat"]) == 0, "heat cleared by the bust")
				_enter(Phase.BUST_AFTER)
			elif in_phase > 12.0:
				_attempt += 1
				if _attempt < 3:
					_enter(Phase.BUST_SETUP)
				else:
					_fail("not busted after 12 s beside a unit (heat %d)" % int(_living.pursuit.get_pursuit_view()[&"heat"]))
					_finish()
		Phase.BUST_AFTER:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if in_phase >= LivingWorld.BUSTED_HOLD_S + 2.0:
				var d := _bike.global_position.distance_to(_session.spawn_transform.origin)
				_check(d < 3.0, "back at the spawn after the bust (%.1f m away)" % d)
				_check(not bool(_bike.get_telemetry().crashed), "upright after the reset")
				_check(_session.hud.message == "", "BUSTED message cleared")
				_finish()
	if _time > TIMEOUT_SECONDS and _phase != Phase.DONE:
		_fail("timed out in phase %s" % Phase.keys()[_phase])
		_finish()


# ---------------------------------------------------------------- heights ----

func _ground_y(pos: Vector3, from_above := 6.0) -> float:
	var q := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * from_above, pos + Vector3.DOWN * 40.0, MapSession.LAYER_WORLD)
	var hit := _session.get_world_3d().direct_space_state.intersect_ray(q)
	return hit.position.y if not hit.is_empty() else NAN


func _check_heights() -> void:
	var n := 0
	var missing := 0
	var worst := 0.0
	var worst_at := Vector3.ZERO
	var bad := 0
	var sum := 0.0
	var foot_n := 0
	var foot_worst := 0.0
	var foot_bad := 0
	for e: int in _graph.edge_count():
		var kind := _graph.edge_kind(e)
		if kind != RoadGraph.KIND_ROAD and kind != RoadGraph.KIND_FOOTPATH:
			continue
		if e % (3 if kind == RoadGraph.KIND_ROAD else 5) != 0:
			continue
		var len := _graph.edge_length(e)
		for f: float in [0.15, 0.5, 0.85]:
			var p := _graph.sample(e, len * f)
			var gy := _ground_y(p, 2.5)
			if is_nan(gy):
				missing += 1
				continue
			var err := absf(gy - p.y)
			if kind == RoadGraph.KIND_ROAD:
				n += 1
				sum += err
				if err > worst:
					worst = err
					worst_at = p
				if err > MAX_GROUND_ERROR:
					bad += 1
			else:
				foot_n += 1
				foot_worst = maxf(foot_worst, err)
				if err > MAX_GROUND_ERROR:
					foot_bad += 1
	print("heights: %d road lane points, mean |dy| %.3f m, max %.3f m at %s, %d over %.2f m, %d without ground; %d footpath points, max %.3f m, %d over" % [
			n, sum / maxf(n, 1), worst, worst_at, bad, MAX_GROUND_ERROR, missing, foot_n, foot_worst, foot_bad])
	_check(n > 300, "sampled the road lanes (%d points)" % n)
	_check(missing <= (n + foot_n) / 100, "lane points are over collision (%d of %d without ground)" % [missing, n + foot_n])
	_check(bad == 0, "road hints and collision agree in height: max error %.3f m (limit %.2f)" % [worst, MAX_GROUND_ERROR])
	_check(foot_bad <= foot_n / 50, "footpath hints sit on the kerb: max error %.3f m, %d of %d over the limit" % [foot_worst, foot_bad, foot_n])


# ------------------------------------------------------------------ cruise ----

# Arc length of the point of lane `e` nearest to `pos`.
func _s_on(e: int, pos: Vector3) -> float:
	_graph.project_on_edge(e, pos)
	return _graph.near_s


# Junction connectors carry a turn; plain lanes do not.
func _is_connector(e: int) -> bool:
	return _graph.edge_turn(e) != RoadGraph.TURN_NONE


func _lane_at(pos: Vector3, facing: Vector3) -> int:
	# nearest road lane that runs the way we face
	var best := -1
	var best_d := 1e9
	for e: int in _graph.edge_count():
		if _graph.edge_kind(e) != RoadGraph.KIND_ROAD or _is_connector(e):
			continue
		var s := _s_on(e, pos)
		var p := _graph.sample(e, s)
		var d := Vector2(p.x - pos.x, p.z - pos.z).length()
		if d < best_d and d < 12.0 and _graph.sample_dir(e, s).dot(facing) > 0.5:
			best_d = d
			best = e
	return best


func _next_edge(e: int) -> int:
	var outs := _graph.out_edges(_graph.edge_to(e))
	var dir := _graph.sample_dir(e, _graph.edge_length(e))
	var best := -1
	var best_dot := -2.0
	for o: int in outs:
		if _graph.edge_kind(o) != RoadGraph.KIND_ROAD:
			continue
		# straight on where possible; a pseudo-random turn every few junctions
		var d := _graph.sample_dir(o, _graph.edge_length(o)).dot(dir)
		if (_junctions % 5) == 4 and outs.size() > 1:
			d = -absf(d)
		if d > best_dot:
			best_dot = d
			best = o
	return best


func _cruise(delta: float, t: Dictionary, xf: Transform3D, target_speed: float) -> void:
	var pos := xf.origin
	var speed: float = t.forward_speed
	# down (crashed or thrown): wait, then stand the bike up on the lane
	if bool(t.crashed) or absf(float(t.lean_angle)) > 1.2:
		_down_t += delta
		_bike.set_input(0.0, 0.0, 0.0, 0.0)
		if _down_t > 2.5:
			_put_on_lane()
		return
	_down_t = 0.0
	if _edge < 0:
		_put_on_lane()
		return
	var s := _s_on(_edge, pos)
	var len := _graph.edge_length(_edge)
	if s >= len - 0.6:
		var nxt := _next_edge(_edge)
		if nxt < 0:
			_put_on_lane()
			return
		if _is_connector(nxt) and not _is_connector(_edge):
			_junctions += 1
		_edge = nxt
		s = _s_on(_edge, pos)
		len = _graph.edge_length(_edge)
	# pure pursuit on a point a little ahead on the lane
	var look := clampf(speed * 0.6, 3.0, 7.0)
	var aim_e := _edge
	var aim_s := s + look
	if aim_s > len:
		var n2 := _next_edge(_edge)
		if n2 >= 0:
			aim_s -= len
			aim_e = n2
	var aim := _graph.sample(aim_e, aim_s)
	var fwd := -xf.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized()
	var to := aim - pos
	to.y = 0.0
	var d := to.normalized()
	var right := Vector3(-d.z, 0.0, d.x)
	var heading_err := atan2(fwd.dot(right), fwd.dot(d))
	var steer := clampf(-heading_err * 1.1, -0.45, 0.45)
	# slow down for corners and for anything in the way
	var want := target_speed * clampf(1.0 - absf(heading_err) * 1.2, 0.45, 1.0)
	var gap := _obstacle_ahead(pos, fwd)
	if gap < 14.0:
		want = minf(want, maxf(0.0, (gap - 4.0) * 0.8))
	var throttle := clampf((want - speed) * 0.35 + 0.08, 0.0, 0.6) if want > 0.3 else 0.0
	var brake := clampf((speed - want - 0.5) * 0.2, 0.0, 0.35)
	_bike.set_input(steer, throttle, brake, brake)
	# Waiting in a queue at a red light is fine (a signal slot is 23.5 s);
	# stuck for longer than that means against a kerb or a parked obstacle.
	if speed < 0.6:
		_stuck_t += delta
		if _stuck_t > (30.0 if gap < 14.0 else 6.0):
			_put_on_lane()
	else:
		_stuck_t = 0.0


func _obstacle_ahead(pos: Vector3, fwd: Vector3) -> float:
	var best := 99.0
	var npcs := _living.presenter.view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or p.npc_type == P.NPC_POLICE_HELI:
			continue
		var rel := p.position - pos
		var along := rel.dot(fwd)
		if along < 0.5 or along > 16.0:
			continue
		var side := absf(rel.x * fwd.z - rel.z * fwd.x)
		if side < (1.0 if p.npc_type == P.NPC_PEDESTRIAN else 2.0):
			best = minf(best, along - (0.4 if p.npc_type == P.NPC_PEDESTRIAN else 2.6))
	return best


func _put_on_lane() -> void:
	_resets += 1
	_stuck_t = 0.0
	_down_t = 0.0
	var pos := _bike.global_position
	var e := _edge
	if e < 0 or _is_connector(e):
		e = _lane_at(pos, -_bike.global_transform.basis.z)
	if e < 0:
		e = _lane_at(_session.spawn_transform.origin, -_session.spawn_transform.basis.z)
		pos = _session.spawn_transform.origin
	_edge = e
	# a clear spot further along this lane
	var s := minf(_s_on(e, pos) + 8.0, _graph.edge_length(e) - 1.0)
	_place(_graph.sample(e, s), _graph.sample_dir(e, s))
	_log("put back on lane %d (reset %d)" % [e, _resets])


func _place(ground: Vector3, dir: Vector3) -> void:
	var gy := _ground_y(ground)
	if not is_nan(gy):
		ground.y = gy
	dir.y = 0.0
	var xf := Transform3D(Basis.looking_at(dir.normalized(), Vector3.UP), ground)
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	_session.reset_bike(_session._spawn_on_ground(xf))


func _sample_world(here: Vector3) -> void:
	_samples += 1
	var npcs := _living.presenter.view.npcs
	var near := 0
	var rects := _living.data.occluder_rects
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY:
			continue
		var ty := p.npc_type
		if ty >= 0 and ty < _types_seen.size():
			_types_seen[ty] += 1
		if ty == P.NPC_PEDESTRIAN or ty == P.NPC_POLICE_HELI:
			continue
		var d := p.position.distance_to(here)
		if d > 150.0:
			continue
		near += 1
		_vehicles_checked += 1
		var pp := p.position
		for r: Rect2 in rects:
			if r.grow(-0.6).has_point(Vector2(pp.x, pp.z)):
				_in_building += 1
				break
		var gy := _ground_y(pp, 1.5)
		if not is_nan(gy):
			var err := absf(gy - pp.y)
			_max_ground_err = maxf(_max_ground_err, err)
			if err > MAX_GROUND_ERROR:
				_ground_bad += 1
		if ty <= P.NPC_BUS and absf(p.speed) > 2.0 and _graph.nearest_edge_fast(pp, RoadGraph.MASK_ROAD, 4.0, true):
			var e := _graph.near_edge
			if _is_connector(e):
				continue
			var ld := _graph.sample_dir(e, _graph.near_s)
			var fwd := -p.global_transform.basis.z
			if fwd.dot(ld) > 0.0:
				_with_lane += 1
			else:
				_against_lane += 1
			# which side of the road: the oncoming lane must be on the driver's right
			var o := _graph.edge_opposite(e)
			if o >= 0:
				var q := _graph.sample(o, _s_on(o, pp))
				if (q - pp).dot(Vector3(-fwd.z, 0.0, fwd.x)) > 0.0:
					_keeps_left += 1
				else:
					_keeps_right += 1
	_max_vehicles_near = maxi(_max_vehicles_near, near)
	_max_peds_drawn = maxi(_max_peds_drawn, _living.presenter.crowd.drawn)
	var heads := _living.heads
	if _signal_prev.size() != heads.head_count:
		_signal_prev.resize(heads.head_count)
		_signal_prev.fill(-1)
	for i: int in heads.head_count:
		var st := heads.state_of(i)
		if _signal_prev[i] >= 0 and st != _signal_prev[i]:
			_signal_changes += 1
		_signal_prev[i] = st


func _report_cruise() -> void:
	var ts := _sim.tick_stats()
	var counts := PackedInt32Array()
	_sim.counts_into(counts)
	print("cruise: %d samples, max %d vehicles within 150 m, max %d visible visuals, max %d pedestrians drawn, %d junctions, %d resets, %d bike crashes, %d hits, %d bails, %d near misses" % [
			_samples, _max_vehicles_near, _max_visible, _max_peds_drawn, _junctions, _resets, _crashes, _living.hits, _living.bails, _living.near_misses])
	print("cruise: awake by type %s; sim tick mean %.0f us p99 %d us; vehicle ground error max %.3f m; lane direction %d with / %d against; side of road %d left / %d right" % [
			counts, float(ts.mean_us), int(ts.p99_us), _max_ground_err, _with_lane, _against_lane, _keeps_left, _keeps_right])
	_check(_max_vehicles_near >= 4, "traffic around the rider (max %d vehicles within 150 m)" % _max_vehicles_near)
	_check(_types_seen[P.NPC_CAR] > 0 and _types_seen[P.NPC_PEDESTRIAN] > 0 and _types_seen[P.NPC_POLICE_CAR] > 0, "cars, pedestrians and a patrol car were presented (%s)" % _types_seen)
	_check(_max_peds_drawn >= 3, "pedestrians drawn by the crowd renderer (max %d at once)" % _max_peds_drawn)
	_check(_in_building == 0, "no vehicle inside a building footprint (%d of %d checks)" % [_in_building, _vehicles_checked])
	_check(_ground_bad == 0, "vehicles sit on the road surface: max vertical error %.3f m (%d of %d over %.2f m)" % [_max_ground_err, _ground_bad, _vehicles_checked, MAX_GROUND_ERROR])
	_check(_with_lane >= 20 and _against_lane <= _with_lane / 20, "moving vehicles face along their lane (%d with, %d against)" % [_with_lane, _against_lane])
	_check(_keeps_left >= 10 and _keeps_right <= _keeps_left / 20, "traffic keeps left (%d left, %d right)" % [_keeps_left, _keeps_right])
	# Inline the ride is the same every run (3 junctions). With the sim on its own thread the
	# traffic around the scripted rider depends on wall-clock timing: one junction of margin.
	var need_junctions := 2 if _living.host != null and _living.host.threaded else 3
	_check(_junctions >= need_junctions, "rode through junctions (%d)" % _junctions)
	_check(_signal_changes >= 10, "signal heads change aspect (%d changes seen)" % _signal_changes)
	_check(_min_y > -2.0, "the bike never fell through the world (min y %.2f)" % _min_y)
	_check(_living.presenter.visible_vehicles <= _living.presenter.max_vehicle_visuals + 6, "visible vehicle visuals within the cap (%d, cap %d)" % [_max_visible, _living.presenter.max_vehicle_visuals])
	_check(float(ts.mean_us) <= 2000.0, "sim tick mean %.0f us (budget 1000, fails above 2000)" % float(ts.mean_us))
	_check(_resets <= 6, "the scripted rider needed %d resets in %d s" % [_resets, int(CRUISE_SECONDS)])


# --------------------------------------------------------------------- hit ----

func _setup_hit() -> bool:
	if bool(_bike.get_telemetry().crashed):
		_put_on_lane()
		return false
	var here := _bike.global_position
	var best: NpcProxy = null
	var best_d := 1e9
	var npcs := _living.presenter.view.npcs
	var why := [0, 0, 0, 0, 0, 0]
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or p.npc_type != P.NPC_CAR or _hit_skip.has(id):
			continue
		why[0] += 1
		var d := p.position.distance_to(here)
		if d < 20.0 or d > 400.0 or d >= best_d:
			why[1] += 1
			continue
		# on a straight lane with clear road in front of it
		if not _graph.nearest_edge_fast(p.position, RoadGraph.MASK_ROAD, 3.0, true):
			why[2] += 1
			continue
		var e := _graph.near_edge
		if _is_connector(e):
			why[3] += 1
			continue
		var fwd := -p.global_transform.basis.z
		var q := PhysicsRayQueryParameters3D.create(p.position + Vector3.UP + fwd * 3.0, p.position + Vector3.UP + fwd * 48.0, MapSession.LAYER_WORLD)
		if not _session.get_world_3d().direct_space_state.intersect_ray(q).is_empty():
			why[4] += 1
			continue
		if _obstacle_ahead(p.position + fwd * 2.5, fwd) < 16.0 or absf(p.speed) > 6.0:
			why[5] += 1
			continue
		best = p
		best_d = d
	if best == null:
		if Engine.get_physics_frames() % 240 == 0:
			_log("no car to ride at: %d cars; rejected by distance %d, off lane %d, in junction %d, wall ahead %d, traffic ahead %d" % why)
		return false
	_hit_target = best
	var f := -best.global_transform.basis.z
	_place(best.position + f * (36.0 + absf(best.speed) * 2.0), -f)
	_hits.clear()
	_hit_min_dist = 1e9
	_log("riding head-on at car %d (%.1f m/s)" % [best.entity_id, best.speed])
	return true


func _ride_at_target(t: Dictionary, xf: Transform3D, in_phase: float) -> void:
	if not is_instance_valid(_hit_target) or (in_phase > 12.0 and _hits.is_empty()):
		_attempt += 1
		if _attempt >= 4:
			_fail("could not ride into a car (%d attempts)" % _attempt)
			_enter(Phase.WHEELIE_SETUP)
		else:
			_enter(Phase.HIT_SETUP)
		return
	var speed: float = t.forward_speed
	var fwd := -xf.basis.z
	var to := _hit_target.position - xf.origin
	to.y = 0.0
	var dist := to.length()
	_hit_min_dist = minf(_hit_min_dist, dist)
	var d := to.normalized()
	var right := Vector3(-d.z, 0.0, d.x)
	var heading_err := atan2(fwd.dot(right), fwd.dot(d))
	if in_phase < 0.8:
		_bike.set_input(0.0, 0.0, 0.0, 0.0)
		return
	if _hits.is_empty():
		_hit_speed_before = speed
		_bike.set_input(clampf(-heading_err * 1.2, -0.4, 0.4), clampf((8.5 - speed) * 0.6 + 0.1, 0.0, 1.0), 0.0, 0.0)
		return
	# contact: one more second to see what the bike does
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	var since := _time - float(_hits[0][3])
	if since < 1.0:
		return
	var hit: Array = _hits[0]
	_attempt = 0
	# The contact must name the car the bike is actually against: the target, or a
	# car that pulled into the 36 m between them during the approach (seen with
	# the sim on its own thread: other tick phase, other traffic) - then it is
	# nearer to the bike than the target is.
	var hit_ok := int(hit[0]) == P.NPC_CAR and int(hit[2]) == _hit_target.entity_id
	if not hit_ok and int(hit[0]) == P.NPC_CAR:
		var other: NpcProxy = _living.presenter.view.npcs.get(int(hit[2]))
		if other != null and other.position.distance_to(xf.origin) < minf(6.0, _hit_target.position.distance_to(xf.origin)):
			_log("another car (%d) was in the way of car %d" % [int(hit[2]), _hit_target.entity_id])
			_hit_skip[_hit_target.entity_id] = true
			_hit_target = other
			hit_ok = true
			if float(hit[1]) < LivingWorld.BAIL_SPEED_VEHICLE and _attempt_spoiled < 3:
				# it pulled out in front of the bike before the bike was up to speed:
				# not the head-on hit this phase is about, set it up again
				_attempt_spoiled += 1
				_hit_skip[int(hit[2])] = true
				_log("slow contact (%.1f m/s) with it: riding at another car" % float(hit[1]))
				_enter(Phase.HIT_SETUP)
				return
			_hit_skip.clear()
	_check(hit_ok, "contact reported with the car we rode at")
	_check(float(hit[1]) >= LivingWorld.BAIL_SPEED_VEHICLE, "closing speed measured: %.1f m/s (bike %.1f m/s)" % [float(hit[1]), _hit_speed_before])
	# stopped by the body: the bike is not inside / beyond the car
	var rel := xf.origin - _hit_target.position
	var car_fwd := -_hit_target.global_transform.basis.z
	var along := rel.dot(car_fwd)
	var side := absf(rel.x * car_fwd.z - rel.z * car_fwd.x)
	var up := xf.origin.y - _hit_target.position.y
	# ... or thrown onto it: a head-on hit at 7 m/s often leaves the bike on the bonnet
	_check(along > 1.6 or side > 0.9 or up > 0.8, "the bike was stopped by the car body (%.2f m ahead of its centre, %.2f m to the side, %.2f m up)" % [along, side, up])
	_check(_living.bails >= 1, "the rider was thrown (bails %d)" % _living.bails)
	_check(_living.hits >= 1, "LivingWorld forwarded the collision to the sim (hits %d)" % _living.hits)
	_enter(Phase.HIT_AFTER)


# ----------------------------------------------------------------- wheelie ----

func _setup_wheelie() -> bool:
	if bool(_bike.get_telemetry().crashed):
		_put_on_lane()
		return false
	_unit = null
	for u: PoliceUnit in _sim.police.units:
		if u.type != P.NPC_POLICE_CAR or u.group_id != 0:
			continue
		var fwd := Vector3(-sin(u.yaw), 0.0, -cos(u.yaw))
		var start := u.pos + fwd * 16.0
		if not _graph.nearest_edge_fast(start, RoadGraph.MASK_ROAD, 2.5, true) or _is_connector(_graph.near_edge):
			continue
		# 85 m of straight street ahead of the start, nothing in the lane close by
		var q := PhysicsRayQueryParameters3D.create(start + Vector3.UP * 0.8, start + Vector3.UP * 0.8 + fwd * 85.0, MapSession.LAYER_WORLD)
		if not _session.get_world_3d().direct_space_state.intersect_ray(q).is_empty():
			continue
		if _obstacle_ahead(start, fwd) < 16.0:
			continue
		_unit = u
		_bike.preset = EBikeBody3D.PRESET_APEX_60KW
		_bike.rebuild()
		_bike.power_map = EBikeBody3D.POWER_MAP_FULL
		_place(start, fwd)
		_heat_before = int(_living.pursuit.get_pursuit_view()[&"heat"])
		# the stock tier-1 garage bike is what the police see: registered
		_living.host.player_state[&"unregistered"] = false
		_log("wheelie in front of unit %d at %s" % [u.id, start])
		return true
	return false


func _retry_wheelie(why: String) -> void:
	_attempt += 1
	_log("wheelie attempt %d: %s" % [_attempt, why])
	if _attempt >= 5:
		_fail("a wheelie in view of a patrol car did not raise heat: " + why)
		_enter(Phase.ESCAPE)
	else:
		_enter(Phase.WHEELIE_SETUP)


func _check_hud() -> void:
	_attempt = 0
	var v := _living.pursuit.get_pursuit_view()
	var d := _living.heat_hud.get_display()
	_check(bool(d.visible), "heat HUD visible")
	_check(int(d.stars) == int(v[&"heat"]) and int(d.stars) >= 1, "HUD stars %d = heat %d" % [int(d.stars), int(v[&"heat"])])
	_check(String(d.state) != "", "HUD state line: '%s'" % d.state)
	_check(_gameplay.scorer.banking_blocked, "combo banking is blocked while wanted")
	var police := 0
	var lit := 0
	for n: Node in get_tree().get_nodes_in_group(&"police_units"):
		police += 1
		if (int(n.get(&"flags")) & P.NF_LIGHTS) != 0:
			lit += 1
	_check(lit >= 1, "a police proxy has its lights on (%d of %d)" % [lit, police])
	print("pursuit: view %s" % [v])
	print("debug overlay:\n" + _living.debug_text())


# ------------------------------------------------------------------ escape ----

var _escape_placed := false

func _escape(in_phase: float) -> void:
	_bike.set_input(0.0, 0.0, 1.0, 1.0)
	if not _escape_placed:
		_escape_placed = true
		# Only an escape that happens from here on counts: an earlier pursuit
		# may already have been shaken off on the way to this phase.
		_escaped.clear()
		_cash_before = int(_wallet.cash)
		var sh: Vector4 = _living.data.safehouses[0]
		_place(Vector3(sh.x, sh.y, sh.z), Vector3(1, 0, 0))
		_log("out of sight into the safehouse at %s" % Vector3(sh.x, sh.y, sh.z))
		return
	if not _escaped.is_empty():
		var d := _living.heat_hud.get_display()
		_check(true, "pursuit ended in the safehouse after %.1f s" % in_phase)
		_check(int(_escaped[0][0]) > 0, "escape bonus paid: $%d x%.2f" % [int(_escaped[0][0]), float(_escaped[0][1])])
		_check(int(_living.pursuit.get_pursuit_view()[&"heat"]) == 0, "heat is 0 after the escape")
		_check(String(d.banner) == "ESCAPED", "HUD banner '%s'" % d.banner)
		_check(not _gameplay.scorer.banking_blocked, "banking unblocked")
		_enter(Phase.BUST_SETUP)
	elif in_phase > 100.0:
		var v := _living.pursuit.get_pursuit_view()
		_fail("no escape within 100 s in the safehouse (view %s)" % [v])
		_enter(Phase.BUST_SETUP)


# -------------------------------------------------------------------- bust ----

func _setup_bust() -> bool:
	var u: PoliceUnit = null
	for c: PoliceUnit in _sim.police.units:
		if c.type == P.NPC_POLICE_CAR:
			var fwd := Vector3(-sin(c.yaw), 0.0, -cos(c.yaw))
			if _graph.nearest_edge_fast(c.pos + fwd * 4.5, RoadGraph.MASK_ROAD, 3.0, true):
				u = c
				break
	if u == null:
		return false
	_busted.clear()
	var f := Vector3(-sin(u.yaw), 0.0, -cos(u.yaw))
	_place(u.pos + f * (6.5 + u.speed * 1.5), f)
	# wanted again: a reported offence, then standing still in front of the unit
	_sim.heat.report_offence(LivingWorld.LOCAL_PLAYER, &"stunt")
	_sim.heat.report_offence(LivingWorld.LOCAL_PLAYER, &"collision_police")
	_log("wanted (heat %d), stopped in front of unit %d (%.1f m/s)" % [_sim.heat.get_heat(LivingWorld.LOCAL_PLAYER), u.id, u.speed])
	return _sim.heat.get_heat(LivingWorld.LOCAL_PLAYER) > 0


# ----------------------------------------------------------------- plumbing ----

func _enter(phase: Phase) -> void:
	_log("-> %s" % Phase.keys()[phase])
	_phase = phase
	_phase_start = _time


func _log(text: String) -> void:
	print("  [%6.1f s] %s" % [_time, text])


func _check(ok: bool, what: String) -> void:
	if ok:
		_passes += 1
		print("PASS  " + what)
	else:
		_fail(what)


func _fail(what: String) -> void:
	_failures.append(what)
	print("FAIL  " + what)


func _finish() -> void:
	_phase = Phase.DONE
	if _bike != null:
		_bike.set_input(0.0, 0.0, 0.3, 0.3)
	print("sim_tokyo_play_test: %d passed, %d failed  (%.0f simulated s in %.0f wall s)" % [_passes, _failures.size(), _time, (Time.get_ticks_msec() - _wall0) / 1000.0])
	for f: String in _failures:
		print("  failed: " + f)
	print("SIM TOKYO PLAY: %s" % ("PASS" if _failures.is_empty() else "FAIL"))
	get_tree().quit(0 if _failures.is_empty() else 1)

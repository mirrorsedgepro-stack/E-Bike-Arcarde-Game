extends SceneTree
## Pedestrian AI logic tests (headless, no rendering):
##   godot --headless --path game -s res://tests/ped_logic_test.gd

const W := preload("res://tests/ped_test_world.gd")
const DT := 1.0 / 30.0
const S := preload("res://ai/pedestrians/ped_state.gd")

var t := NetTestUtil.new()


func _init() -> void:
	if not W.graph_index_ok():
		print("WARNING  RoadGraph cell index is unreliable (nearest_edge_fast misses a lane 0.5 m away): "
				+ "tests measure path error by brute force and run zones without graph.height_at()")
	_state_byte()
	_stay_on_path()
	_signal_crossing()
	_gap_crossing()
	_dodge_sweep()
	_react()
	_spectators()
	_knocked()
	_no_stacking()
	_hibernate_wake()
	_determinism()
	_zones_and_night()
	_flee()
	_lod_and_perf()
	t.finish(self, "ped_logic_test")


static func _pct(sorted: PackedFloat32Array, q: float) -> float:
	if sorted.is_empty():
		return 0.0
	return sorted[clampi(int(q * (sorted.size() - 1)), 0, sorted.size() - 1)]


func _state_byte() -> void:
	t.begin("state byte encode/decode round-trip")
	var ok := true
	var seen := {}
	for st: int in S.COUNT:
		for variant: int in S.VARIANT_COUNT:
			for alt: bool in [false, true]:
				var b := S.encode(st, variant, alt)
				ok = ok and b >= 0 and b <= 255 and S.state_of(b) == st and S.variant_of(b) == variant and S.alt_of(b) == alt
				seen[b] = true
	t.check(ok, "a combination did not survive")
	t.eq(seen.size(), 256, "distinct bytes")
	# ... and through the real 19-byte record.
	var a := PedAgent.new()
	a.id = 300
	a.type = NetProtocol.NPC_PEDESTRIAN
	a.state = S.encode(S.REACT_CHEER, 5, true)
	a.flags = S.PF_VOCAL
	a.encode()
	var back := NetNpcState.new()
	NetCodec.read_npc_record(a.record, 0, back)
	t.eq(back.state, a.state, "state through the record")
	t.eq(back.flags & S.PF_VOCAL, S.PF_VOCAL, "flag through the record")
	t.eq(S.PF_DOWN, NetProtocol.NF_BRAKE, "PF_DOWN alias")
	t.eq(S.PF_VOCAL, NetProtocol.NF_HORN, "PF_VOCAL alias")


func _stay_on_path() -> void:
	t.begin("agents stay on footpath edges")
	var w := W.new()
	w.setup(W.city(3, 3))
	for i: int in 30:
		var a := w.add_ped(i)
		w.dir.place_on_path(a)
	var errs := PackedFloat32Array()
	var moved := 0.0
	var crossed := 0
	var start: Array[Vector2] = []
	for a: NpcAgent in w.agents:
		start.append(Vector2(a.gx, a.gz))
	for k: int in 30 * 240:
		w.step(DT)
		if k % 10 == 0:
			for a: PedAgent in w.agents:
				errs.append(w.path_error(a))
				if a.st == S.CROSS:
					crossed += 1
	for i: int in w.agents.size():
		moved += start[i].distance_to(Vector2(w.agents[i].gx, w.agents[i].gz))
	errs.sort()
	var half_w := 1.5
	t.check(_pct(errs, 1.0) <= half_w + 1.0, "max lateral error %.2f m" % _pct(errs, 1.0))
	t.check(_pct(errs, 0.99) <= half_w + 0.1, "p99 lateral error %.2f m" % _pct(errs, 0.99))
	t.check(moved / w.agents.size() > 20.0, "agents barely moved (%.1f m mean)" % (moved / w.agents.size()))
	t.check(crossed > 0, "nobody used a crossing")
	t.note("lateral error p50 %.2f  p99 %.2f  max %.2f m (half width %.1f); mean displacement %.0f m; crossing samples %d" % [
			_pct(errs, 0.5), _pct(errs, 0.99), _pct(errs, 1.0), half_w, moved / w.agents.size(), crossed])


func _signal_crossing() -> void:
	t.begin("waits for don't-walk, crosses on the pedestrian phase")
	var made := W.crossing_line(true)
	var w := W.new()
	w.setup(made[0])
	var cross_e: int = made[1]
	var first := w.graph.edge_opposite(cross_e) - 1      # unused; keeps the layout obvious
	first = 0
	var n := 12
	for i: int in n:
		var a := w.add_ped(100 + i)
		a.enter_path(first, 2.0 + i * 3.0, 1)
		a._pause_in = 1.0e9
	var entered_on_walk := 0
	var entered_bad := 0
	var waited := 0
	var max_wait := 0.0
	var was_cross := PackedByteArray()
	was_cross.resize(n)
	var did_wait := PackedByteArray()
	did_wait.resize(n)
	var done := 0
	var green_for := 0.0
	for k: int in 30 * 150:
		w.step(DT)
		green_for = green_for + DT if w.ctx.crossing_state(cross_e) == WorldContext.SIG_GREEN else 0.0
		for i: int in n:
			var a := w.agents[i] as PedAgent
			if a.st == S.WAIT_CROSS:
				did_wait[i] = 1
				max_wait = maxf(max_wait, a._wait_t)
				t.check(green_for < 0.5 or a._wait_t < 0.5, "still waiting %.1f s into the walk phase" % green_for)
			var on := w.graph.edge_kind(a.edge) == RoadGraph.KIND_CROSSING
			if on and was_cross[i] == 0:
				if w.ctx.crossing_state(a.edge) == WorldContext.SIG_GREEN:
					entered_on_walk += 1
				else:
					entered_bad += 1
			if not on and was_cross[i] == 1:
				done += 1
			was_cross[i] = 1 if on else 0
	for i: int in n:
		waited += did_wait[i]
	t.eq(entered_bad, 0, "stepped out against the signal")
	t.check(entered_on_walk >= n, "only %d crossings started" % entered_on_walk)
	t.check(waited >= 3, "only %d agents ever had to wait" % waited)
	t.check(max_wait > 2.0, "longest wait only %.1f s" % max_wait)
	t.note("%d crossings started, all on walk; %d agents waited, longest %.1f s; %d completed" % [entered_on_walk, waited, max_wait, done])


func _gap_crossing() -> void:
	t.begin("unsignalised crossing: waits for a gap in traffic")
	var made := W.crossing_line(false)
	var w := W.new()
	w.setup(made[0])
	var a := w.add_ped(7)
	a.enter_path(0, 30.0, 1)
	a._pause_in = 1.0e9
	# Cars drive north -> south (+Z) through the crossing centre x = 346 at 12 m/s,
	# 40 m apart (3.3 s headway) for 25 s, then the road is empty.
	# (Strict gap acceptance: PedParams.gap_min_s = 0.)
	var cars: Array[NpcAgent] = []
	for i: int in 3:
		cars.append(w.add_vehicle(Vector3(346.0, 0.0, 440.0 + i * 40.0), PI, 12.0))
	var waited := 0.0
	var min_d := 1.0e9
	var crossed_at := -1.0
	for k: int in 30 * 80:
		for car: NpcAgent in cars:
			car.gz += car.speed * DT
			if car.gz > 560.0:
				if w.time < 25.0:
					car.gz -= 120.0
				else:
					car.speed = 0.0
					car.gz = 700.0
		w.step(DT)
		if a.st == S.WAIT_CROSS:
			waited += DT
		for car: NpcAgent in cars:
			if car.speed > 0.0:
				min_d = minf(min_d, Vector2(a.gx - car.gx, a.gz - car.gz).length())
		if crossed_at < 0.0 and w.graph.edge_kind(a.edge) == RoadGraph.KIND_FOOTPATH and a.gx > 353.0:
			crossed_at = w.time
	t.check(waited > 3.0, "waited only %.1f s with cars passing" % waited)
	t.check(crossed_at > 0.0, "never crossed")
	t.check(min_d > 2.5, "came within %.2f m of a moving car" % min_d)
	t.eq(w.dir.stat_knocked, 0, "knocked")
	t.note("waited %.1f s, crossed at t = %.1f s, closest car %.1f m" % [waited, crossed_at, min_d])


# One pass of a bike along / across the footpath past a walking pedestrian.
# The bike holds a straight line that passes `lateral` m from where the
# pedestrian will be; it only becomes visible `lead` s before the pass (a short
# lead = it swerved onto the footpath / came round a corner).
# Returns [min centre distance, knocked, dodged].
func _dodge_trial(speed: float, lateral: float, angle: float, from_behind: bool, lead: float, seed_value: int) -> Array:
	var w := W.new()
	w.setup(W.strip(300.0, 3.0))
	var a := w.add_ped(seed_value)
	a.enter_path(0, 150.0, 1)
	a._pause_in = 1.0e9
	for k: int in 30:
		w.step(DT)
	var ped := Vector3(a.gx, 0.0, a.gz)
	var aim := ped + Vector3(a.v * lead, 0.0, 0.0)
	var heading := (PI if not from_behind else 0.0) + angle      # 0 = +X (same way as the walker)
	var dirv := Vector3(cos(heading), 0.0, sin(heading))
	var side := Vector3(-dirv.z, 0.0, dirv.x)
	var pos := aim + side * lateral - dirv * speed * lead
	var vel := dirv * speed
	var state := {"speed": speed, "on_footpath": true, "wheelie": false, "airborne": false}
	var min_d := 1.0e9
	for k: int in int((lead + 2.5) / DT):
		pos += vel * DT
		w.ctx.set_player(1, pos, vel, state)
		w.step(DT)
		# swept: the closest point of this step's bike segment
		var q := Geometry2D.get_closest_point_to_segment(Vector2(a.gx, a.gz), Vector2(pos.x - vel.x * DT, pos.z - vel.z * DT), Vector2(pos.x, pos.z))
		min_d = minf(min_d, q.distance_to(Vector2(a.gx, a.gz)))
	return [min_d, w.dir.stat_knocked > 0, w.dir.stat_dodges > 0]


func _dodge_sweep() -> void:
	t.begin("dodges a bike riding along the footpath (sweep)")
	var threshold := 0.6
	var seed_value := 0
	var summary := ""
	for lead: float in [4.0, 1.0, 0.6, 0.35]:
		var dists := PackedFloat32Array()
		var trials := 0
		var knocked := 0
		var dodged := 0
		var safe := 0
		var worst := ""
		var by_speed := ""
		for speed: float in [3.0, 6.0, 10.0, 15.0, 20.0, 25.0, 30.0]:
			var ok_here := 0
			var n_here := 0
			for lateral: float in [-0.6, -0.3, 0.0, 0.3, 0.6]:
				for angle_deg: float in [-20.0, -8.0, 0.0, 8.0, 20.0]:
					for behind: bool in [false, true]:
						var r := _dodge_trial(speed, lateral, deg_to_rad(angle_deg), behind, lead, seed_value)
						seed_value += 1
						trials += 1
						n_here += 1
						dists.append(r[0])
						if r[1]:
							knocked += 1
						if r[2]:
							dodged += 1
						if r[0] >= threshold and not r[1]:
							safe += 1
							ok_here += 1
						elif worst.is_empty():
							worst = "first miss: %.0f m/s lat %.1f angle %.0f behind=%s -> %.2f m" % [speed, lateral, angle_deg, behind, r[0]]
			by_speed += " %d:%d/%d" % [int(speed), ok_here, n_here]
		dists.sort()
		var frac := float(safe) / trials
		var line := "lead %.2f s: %d trials, %.1f %% kept >= %.1f m, %d knocked, %d dodged; separation min %.2f  p5 %.2f  p25 %.2f  p50 %.2f  p95 %.2f m; safe by m/s%s" % [
				lead, trials, frac * 100.0, threshold, knocked, dodged, _pct(dists, 0.0), _pct(dists, 0.05),
				_pct(dists, 0.25), _pct(dists, 0.5), _pct(dists, 0.95), by_speed]
		print("      " + line)
		if lead >= 1.0:
			# Seen coming: the acceptance criterion.
			t.check(frac >= 0.95, "lead %.1f s: only %.1f %% of %d passes kept >= %.1f m (%s)" % [lead, frac * 100.0, trials, threshold, worst])
			t.check(dodged >= trials * 0.9, "lead %.1f s: dodge triggered in only %d of %d" % [lead, dodged, trials])
			summary += "lead %.0f s %.1f %% (min %.2f m); " % [lead, frac * 100.0, _pct(dists, 0.0)]
		else:
			# Surprise appearances are reported, and must at least not be ignored.
			t.check(dodged + knocked >= trials * 0.9, "lead %.2f s: no reaction in %d of %d" % [lead, trials - dodged - knocked, trials])
			summary += "lead %.2f s %.1f %% safe / %d knocked; " % [lead, frac * 100.0, knocked]
	t.note(summary)


func _is_react(st: int) -> bool:
	return st == S.REACT_LOOK or st == S.REACT_CHEER or st == S.REACT_FILM


func _react() -> void:
	t.begin("reacts to a nearby stunt, not to a far one")
	var w := W.new()
	w.setup(W.strip(600.0, 4.0))
	for i: int in 40:
		var a := w.add_ped(300 + i)
		# 20 within ~12 m of x = 200, 20 around x = 600 (400 m away)
		a.enter_path(0, (100.0 + (i % 20) * 1.2 - 12.0) if i < 20 else (488.0 + (i % 20) * 1.0), 1 if i % 2 == 0 else -1)
		a._pause_in = 1.0e9
	for k: int in 30:
		w.step(DT)
	var before := 0
	for a: PedAgent in w.agents:
		if _is_react(a.st):
			before += 1
	w.dir.crowd_reaction(Vector3(200.0, 0.0, 506.0), 0.9)
	var near := {}
	var far := {}
	var cheer := 0
	var facing_ok := 0
	for k: int in 45:
		w.step(DT)
		for i: int in 40:
			var a := w.agents[i] as PedAgent
			if _is_react(a.st):
				if i < 20:
					if not near.has(i) and a.st == S.REACT_CHEER:
						cheer += 1
					near[i] = true
				else:
					far[i] = true
	for i: int in near:
		var a := w.agents[i] as PedAgent
		var want := atan2(-(200.0 - a.gx), -(506.0 - a.gz))
		if absf(wrapf(a.yaw - want, -PI, PI)) < 0.35:
			facing_ok += 1
	t.eq(before, 0, "reacting before anything happened")
	t.check(near.size() >= 12, "only %d of 20 nearby reacted" % near.size())
	t.eq(far.size(), 0, "far agents reacting")
	t.check(facing_ok >= near.size() - 2, "only %d of %d turned to face it" % [facing_ok, near.size()])
	# They go back to walking.
	for k: int in 30 * 14:
		w.step(DT)
	var still := 0
	for a: PedAgent in w.agents:
		if _is_react(a.st):
			still += 1
	t.eq(still, 0, "still reacting 15 s later")
	# The context's own event stream reaches them too (and a wheelie seen directly).
	w.ctx.report_event(&"stunt", Vector3(200.0, 0.0, 506.0), {"points": 600.0})
	for k: int in 20:
		w.step(DT)
	var via_ctx := 0
	for a: PedAgent in w.agents:
		if _is_react(a.st):
			via_ctx += 1
	t.check(via_ctx >= 8, "ctx.report_event(&\"stunt\") reached only %d" % via_ctx)
	for k: int in 30 * 16:
		w.step(DT)
	# A rider wheelies past the far group (wherever it has walked to by now), 7 m to the side.
	var target := w.agents[20] as PedAgent
	var pos := Vector3(target.gx - 6.0, 0.0, target.gz + 7.0)
	var vel := Vector3(4.0, 0.0, 0.0)
	var seen := {}
	for k: int in 90:
		pos += vel * DT
		w.ctx.set_player(1, pos, vel, {"wheelie": true, "airborne": false, "speed": 4.0})
		w.step(DT)
		for i: int in range(20, 40):
			if _is_react((w.agents[i] as PedAgent).st):
				seen[i] = true
	t.check(seen.has(20), "the walker 7 m from a wheelie did not look")
	t.note("near %d/20 reacted (%d cheering, %d facing it), far 0/20; via ctx event %d; wheelie pass %d/20" % [
			near.size(), cheer, facing_ok, via_ctx, seen.size()])


func _spectators() -> void:
	t.begin("spectators stay in their zone, face the track, cheer")
	var w := W.new()
	w.setup(W.strip(100.0))
	var poly := PackedVector2Array([Vector2(400, 300), Vector2(420, 300), Vector2(420, 304), Vector2(400, 304)])
	var track := Vector3(410.0, 0.0, 330.0)
	var zone := SpectatorZone.facing_point(poly, track, 14)
	w.dir.add_spectator_zone(zone)
	var members: Array[PedAgent] = []
	for i: int in 14:
		var a := w.add_ped(500 + i)
		var spot := zone.claim(a.id)
		a.enter_zone(zone, spot)
		members.append(a)
	t.eq(zone.claim(99999), -1, "capacity")
	var calm_alt := 0
	for k: int in 60:
		w.step(DT)
		for a: PedAgent in members:
			if a.alt:
				calm_alt += 1
	# A rider passes along the track at 20 m/s pulling a stunt in front of the stand.
	var pos := Vector3(330.0, 0.0, 322.0)
	var vel := Vector3(20.0, 0.0, 0.0)
	var cheering := {}
	var inside := true
	var max_off := 0.0
	var min_pair := 1.0e9
	for k: int in 30 * 10:
		pos += vel * DT
		w.ctx.set_player(1, pos, vel, {"speed": 20.0})
		if k == 110:
			w.dir.crowd_reaction(pos, 1.0, 1)
		w.step(DT)
		for a: PedAgent in members:
			inside = inside and Geometry2D.is_point_in_polygon(Vector2(a.gx, a.gz), poly)
			var rest := atan2(-(track.x - a.gx), -(track.z - a.gz))
			if a.st == S.SPECTATE:
				max_off = maxf(max_off, absf(wrapf(a.yaw - rest, -PI, PI)))
			# facing the track side at all times (never the back to it)
			var fwd := Vector2(-sin(a.yaw), -cos(a.yaw))
			t.check(fwd.y > 0.3, "a spectator turned away from the track (state %s)" % S.name_of(a.state))
			if a.alt or a.st == S.REACT_CHEER:
				cheering[a.id] = true
	for i: int in members.size():
		for j: int in i:
			min_pair = minf(min_pair, Vector2(members[i].gx - members[j].gx, members[i].gz - members[j].gz).length())
	t.eq(calm_alt, 0, "cheering with nobody around")
	t.check(inside, "left the zone polygon")
	t.check(max_off <= zone.params.track_angle + 0.05, "turned %.2f rad from the track" % max_off)
	t.check(cheering.size() >= 10, "only %d of 14 cheered" % cheering.size())
	t.check(min_pair > 0.45, "spots %.2f m apart" % min_pair)
	for k: int in 30 * 25:
		w.ctx.set_player(1, Vector3(900.0, 0.0, 900.0), Vector3.ZERO, {"speed": 0.0})
		w.step(DT)
	var after := 0
	for a: PedAgent in members:
		if a.alt:
			after += 1
	t.eq(after, 0, "still cheering 25 s later")
	t.note("14/14 inside, max turn %.2f rad, %d cheered during the pass, closest pair %.2f m" % [max_off, cheering.size(), min_pair])


func _knocked() -> void:
	t.begin("knocked down + collision event when actually hit")
	var w := W.new()
	w.setup(W.strip(200.0))
	var a := w.add_ped(11)
	a.enter_path(0, 100.0, 1)
	a._pause_in = 1.0e9
	var got: Array[Dictionary] = []
	w.ctx.event_reported.connect(func(kind: StringName, pos: Vector3, data: Dictionary) -> void:
		if kind == &"collision":
			got.append({"pos": pos, "data": data}))
	# A bike that passes 3 m to the side: nothing.
	var pos := Vector3(a.gx + 40.0, 0.0, a.gz + 3.0)
	var vel := Vector3(-14.0, 0.0, 0.0)
	for k: int in 30 * 5:
		pos += vel * DT
		w.ctx.set_player(1, pos, vel, {"speed": 14.0})
		w.step(DT)
	t.eq(got.size(), 0, "collision reported for a 3 m pass")
	t.eq(w.dir.stat_knocked, 0, "knocked by a 3 m pass")
	# Now the bike appears 1.5 m in front at 12 m/s: no time to dodge.
	pos = Vector3(a.gx + 1.5, 0.0, a.gz)
	vel = Vector3(-12.0, 0.0, 0.0)
	var start := Vector2(a.gx, a.gz)
	var down_ticks := 0
	var flag_ok := true
	for k: int in 30 * 2:
		pos += vel * DT
		w.ctx.set_player(1, pos, vel, {"speed": 12.0})
		w.step(DT)
		if a.st == S.KNOCKED:
			down_ticks += 1
			flag_ok = flag_ok and (a.flags & S.PF_DOWN) != 0 and S.state_of(a.state) == S.KNOCKED
	t.eq(w.dir.stat_knocked, 1, "knocked count")
	t.check(down_ticks > 30, "KNOCKED for only %d ticks" % down_ticks)
	t.check(flag_ok, "PF_DOWN / state byte not set while down")
	if t.eq(got.size(), 1, "collision events"):
		var d: Dictionary = got[0].data
		t.eq(d.get("kind"), &"pedestrian", "event kind")
		t.eq(d.get("player_id"), 1, "event player id")
		t.eq(d.get("npc_id"), a.id, "event npc id")
		t.near(float(d.get("speed")), 12.0, 0.1, "event speed")
		t.check((got[0].pos as Vector3).distance_to(Vector3(start.x, 0.0, start.y)) < 1.0, "event position")
	var slid := start.distance_to(Vector2(a.gx, a.gz))
	t.check(slid > 0.2 and slid < 3.0, "slid %.2f m" % slid)
	w.ctx.set_player(1, Vector3(900.0, 0.0, 900.0), Vector3.ZERO, {})
	var states := {}
	for k: int in 30 * 12:
		w.step(DT)
		states[a.st] = true
	t.check(states.has(S.GETUP) and states.has(S.ANGRY), "no get-up / angry phase")
	t.eq(a.st, S.WALK, "back to walking")
	t.eq(a.flags & S.PF_DOWN, 0, "PF_DOWN cleared")
	t.check(w.path_error(a) < 1.6, "did not return to the footpath (%.2f m)" % w.path_error(a))
	t.eq(got.size(), 1, "exactly one collision event")
	# A slow nudge (1 m/s) only shoves.
	pos = Vector3(a.gx + 0.6, 0.0, a.gz)
	vel = Vector3(-1.0, 0.0, 0.0) if a._fx > 0.0 else Vector3(1.0, 0.0, 0.0)
	pos = Vector3(a.gx - vel.x * 0.6, 0.0, a.gz)
	for k: int in 30:
		pos += vel * DT
		w.ctx.set_player(1, pos, vel, {"speed": 1.0})
		w.step(DT)
	t.eq(w.dir.stat_knocked, 1, "knocked by a walking-pace nudge")
	t.note("down %.1f s, slid %.2f m, 1 collision event {kind pedestrian, player 1, 12 m/s}, recovered to walk" % [down_ticks * DT, slid])


func _no_stacking() -> void:
	t.begin("crowd does not stack")
	var w := W.new()
	w.setup(W.city(2, 1, 40.0))
	var n := 70                                  # ~0.2 per metre of footpath: far denser than the game
	for i: int in n:
		var a := w.add_ped(700 + i)
		w.dir.place_on_path(a)
	for k: int in 30 * 20:                       # let the random start positions sort themselves out
		w.step(DT)
	var nearest := PackedFloat32Array()
	var close := 0
	var very_close := 0
	var samples := 0
	for k: int in 30 * 120:
		w.step(DT)
		if k % 15 != 0:
			continue
		for i: int in n:
			var best := 1.0e9
			var a := w.agents[i]
			for j: int in n:
				if i == j:
					continue
				var b := w.agents[j]
				var dx := a.gx - b.gx
				var dz := a.gz - b.gz
				best = minf(best, dx * dx + dz * dz)
			best = sqrt(best)
			nearest.append(best)
			samples += 1
			if best < 0.4:
				close += 1
			if best < 0.2:
				very_close += 1
	nearest.sort()
	var f_close := float(close) / samples
	t.check(f_close < 0.02, "%.2f %% of samples had a neighbour within 0.4 m" % (f_close * 100.0))
	t.check(float(very_close) / samples < 0.002, "%.3f %% within 0.2 m" % (100.0 * very_close / samples))
	t.note("%d agents on 340 m of footpath, %d samples: nearest neighbour min %.2f  p1 %.2f  p5 %.2f  p50 %.2f m; < 0.4 m: %.2f %%, < 0.2 m: %.3f %%" % [
			n, samples, _pct(nearest, 0.0), _pct(nearest, 0.01), _pct(nearest, 0.05), _pct(nearest, 0.5),
			f_close * 100.0, 100.0 * very_close / samples])


func _hibernate_wake() -> void:
	t.begin("hibernate / wake keeps valid positions")
	var w := W.new()
	w.setup(W.city(3, 3))
	for i: int in 30:
		var a := w.add_ped(900 + i)
		w.dir.place_on_path(a)
	for k: int in 300:
		w.step(DT)
	var worst := 0.0
	var moved := 0.0
	var teleport := true
	for asleep: float in [0.5, 12.0, 45.0, 600.0]:
		for a: PedAgent in w.agents:
			var before := Vector2(a.gx, a.gz)
			a._hibernate()
			a._wake(asleep)
			worst = maxf(worst, w.path_error(a))
			moved += before.distance_to(Vector2(a.gx, a.gz))
			teleport = teleport and (a.flags & NetProtocol.NF_TELEPORT) != 0
			t.check(a.edge >= 0 and a.edge < w.graph.edge_count() and a.s >= -0.001 and a.s <= w.graph.edge_length(a.edge) + 0.001,
					"invalid edge / s after wake")
			t.check(w.dir.is_ped_edge(a.edge), "woke on a non-pedestrian edge")
			t.check(not (is_nan(a.gx) or is_nan(a.gz) or is_nan(a.yaw)), "NaN after wake")
			t.check(w.graph.edge_kind(a.edge) != RoadGraph.KIND_CROSSING or asleep < 1.0, "fast-forwarded onto a crossing")
		for k: int in 90:
			w.step(DT)
		for a: PedAgent in w.agents:
			worst = maxf(worst, w.path_error(a))
	t.check(worst < 2.6, "%.2f m off the footpath after wake" % worst)
	t.check(teleport, "NF_TELEPORT not raised on wake")
	t.check(moved > 100.0, "wake did not fast-forward (%.0f m total)" % moved)
	t.note("4 sleep lengths x 30 agents: worst path error %.2f m, mean fast-forward %.1f m" % [worst, moved / 120.0])


func _host_run(seed_value: int, ticks: int) -> Array:
	var g := W.city(4, 4)
	g.finalize()
	var ctx := WorldContext.new(g)
	var dir := PedDirector.new()
	dir.set_context(ctx)
	dir.add_spectator_zone(SpectatorZone.rect(Vector3(700.0, 0.0, 700.0), Vector2(12.0, 3.0), 0.0, 6))
	var world := NpcWorld.new()
	world.world_seed = seed_value
	world.per_chunk_cap = 32
	dir.register(world, 24)
	world.set_active_chunks(PackedInt32Array([W.CHUNK]))
	var pos := Vector3(150.0, 0.0, 148.0)
	var vel := Vector3(9.0, 0.0, 0.0)
	for k: int in ticks:
		pos += vel * DT
		if pos.x > 420.0 or pos.x < 150.0:
			vel = -vel
		ctx.set_player(1, pos, vel, {"speed": 9.0, "wheelie": (k / 90) % 3 == 0})
		ctx.world_time_s = k * DT
		ctx.sync_agents(world.awake)
		if k == 200:
			dir.crowd_reaction(pos, 0.8, 1)
		world.tick(DT, int(k * DT * 1000.0))
	var h := 0
	for a: NpcAgent in world.awake:
		h = hash([h, (a as PedAgent).state_hash(), a.record])
	return [h, world.awake.size(), dir.stat_dodges, dir.stat_reactions]


func _determinism() -> void:
	t.begin("determinism: same seed -> same state hash")
	var a := _host_run(42, 900)
	var b := _host_run(42, 900)
	var c := _host_run(43, 900)
	t.eq(a[0], b[0], "hash of two runs with seed 42")
	t.check(a[0] != c[0], "seed 43 gave the same world")
	t.eq(a[1], 24, "agents awake")
	t.note("hash %d twice; 24 agents, %d dodges, %d reactions in 30 s" % [a[0], a[2], a[3]])


func _zones_and_night() -> void:
	t.begin("beach loiterers stay in the polygon; fewer walkers at night")
	var w := W.new()
	w.setup(W.strip(100.0))
	var poly := PackedVector2Array([Vector2(600, 600), Vector2(660, 600), Vector2(670, 640), Vector2(630, 655), Vector2(600, 630)])
	var beach := PedZone.new()
	beach.polygon = poly
	beach.capacity = 16
	beach.params = PedParams.beach()
	w.dir.add_loiter_zone(beach)
	var members: Array[PedAgent] = []
	for i: int in 16:
		var a := w.add_ped(1200 + i)
		a.enter_zone(beach, beach.claim(a.id))
		members.append(a)
	var inside := true
	var resting := 0
	var samples := 0
	var walked := {}
	var sat := 0
	for k: int in 30 * 300:
		w.step(DT)
		if k % 30 == 0:
			for a: PedAgent in members:
				inside = inside and Geometry2D.is_point_in_polygon(Vector2(a.gx, a.gz), poly)
				samples += 1
				if a.st == S.SIT or a.st == S.IDLE:
					resting += 1
				if a.st == S.SIT:
					sat += 1
				if a.st == S.WALK:
					walked[a.id] = true
					t.check(a.speed < 1.0, "beachgoer walking at %.2f m/s" % a.speed)
	t.check(inside, "left the beach polygon")
	t.check(float(resting) / samples > 0.6, "resting only %.0f %% of the time" % (100.0 * resting / samples))
	t.check(walked.size() >= 8, "only %d of 16 ever wandered" % walked.size())
	t.check(sat > 0, "nobody sat down")
	# Time of day: population of real NpcWorld spawns at noon vs 3 am.
	var counts := {}
	for hour: float in [12.0, 3.0]:
		var g := W.city(4, 4)
		g.finalize()
		var ctx := WorldContext.new(g)
		ctx.time_of_day = hour
		var dir := PedDirector.new()
		dir.set_context(ctx)
		var present := 0
		for seed_value: int in 20:
			var world := NpcWorld.new()
			world.world_seed = seed_value
			world.per_chunk_cap = 32
			dir.register(world, 20)
			world.set_active_chunks(PackedInt32Array([W.CHUNK]))
			for a: NpcAgent in world.awake:
				if PedState.state_of(a.state) != S.ABSENT:
					present += 1
		counts[hour] = present
	t.eq(counts[12.0], 400, "walkers at noon (20 worlds x 20)")
	t.check(counts[3.0] > 20 and counts[3.0] < 120, "walkers at 3 am: %d of 400" % counts[3.0])
	t.note("beach: resting %.0f %% of samples, %d/16 wandered; street slots filled: noon %d/400, 3 am %d/400" % [
			100.0 * resting / samples, walked.size(), counts[12.0], counts[3.0]])


func _flee() -> void:
	t.begin("flees from a crash, not from a far one")
	var w := W.new()
	w.setup(W.strip(400.0))
	for i: int in 10:
		var a := w.add_ped(1500 + i)
		a.enter_path(0, 190.0 + i * 2.0, 1 if i % 2 == 0 else -1)
		a._pause_in = 1.0e9
	for i: int in 5:
		var a := w.add_ped(1600 + i)
		a.enter_path(0, 380.0 + i * 2.0, 1)
		a._pause_in = 1.0e9
	for k: int in 20:
		w.step(DT)
	var crash := Vector3(300.0, 0.0, 500.0)          # s = 200 on the strip
	var d0: Array[float] = []
	for a: NpcAgent in w.agents:
		d0.append(Vector2(a.gx - crash.x, a.gz - crash.z).length())
	w.ctx.report_event(&"crash", crash, {"intensity": 1.0})
	var fled := {}
	var far_fled := 0
	var top_speed := 0.0
	for k: int in 30 * 4:
		w.step(DT)
		for i: int in w.agents.size():
			var a := w.agents[i] as PedAgent
			if a.st == S.FLEE:
				if i < 10:
					fled[i] = true
					top_speed = maxf(top_speed, a.speed)
				else:
					far_fled += 1
	var further := 0
	for i: int in 10:
		var a := w.agents[i]
		if Vector2(a.gx - crash.x, a.gz - crash.z).length() > d0[i] + 5.0:
			further += 1
	t.check(fled.size() >= 9, "only %d of 10 fled" % fled.size())
	t.check(further >= 9, "only %d of 10 got further away" % further)
	t.eq(far_fled, 0, "agents 180 m away fled")
	t.check(top_speed > 3.0, "flee speed %.1f m/s" % top_speed)
	t.note("%d/10 fled at up to %.1f m/s, %d ended > 5 m further away; far group 0/5" % [fled.size(), top_speed, further])


func _lod_and_perf() -> void:
	t.begin("LOD levels + cost per agent")
	var res := {}
	var n := 240
	for level: int in [0, 1, 2]:
		var w := W.new()
		w.setup(W.city(5, 5))
		for i: int in n:
			var a := w.add_ped(2000 + i)
			w.dir.place_on_path(a)
			a.set_lod(level)
		# One rider doing laps so the player scan and the dodge tests are exercised.
		var pos := Vector3(150.0, 0.0, 145.0)
		var vel := Vector3(11.0, 0.0, 0.0)
		for k: int in 150:
			w.step(DT)
		var start: Array[Vector2] = []
		for a: NpcAgent in w.agents:
			start.append(Vector2(a.gx, a.gz))
		var ticks := 900
		var mem0 := OS.get_static_memory_usage()
		var objs0 := Performance.get_monitor(Performance.OBJECT_COUNT)
		var spent := 0
		for k: int in ticks:
			pos += vel * DT
			if pos.x > 480.0 or pos.x < 150.0:
				vel = -vel
			w.ctx.set_player(1, pos, vel)
			w.world.tick_count += 1
			w.time += DT
			w.ctx.world_time_s = w.time
			w.ctx.sync_agents(w.agents)
			var t0 := Time.get_ticks_usec()
			for a: NpcAgent in w.agents:
				a._tick(DT, w.world)
			spent += Time.get_ticks_usec() - t0
		var us := float(spent) / (ticks * n)
		var moved := 0.0
		var worst := 0.0
		for i: int in n:
			moved += start[i].distance_to(Vector2(w.agents[i].gx, w.agents[i].gz))
			worst = maxf(worst, w.path_error(w.agents[i]))
		res[level] = us
		t.check(moved / n > 5.0, "LOD %d agents did not walk (%.1f m)" % [level, moved / n])
		t.check(worst < 3.6, "LOD %d: %.2f m off the path" % [level, worst])
		print("      LOD %d: %.2f us/agent/tick  (%d agents x %d ticks; mean moved %.0f m; static mem delta %+d B, objects %+d)" % [
				level, us, n, ticks, moved / n, OS.get_static_memory_usage() - mem0,
				int(Performance.get_monitor(Performance.OBJECT_COUNT) - objs0)])
	t.check(res[2] < res[0], "far LOD is not cheaper than full")
	var budget_us := 300.0
	print("      0.3 ms/tick budget here: %d agents at full LOD, %d reduced, %d far" % [
			int(budget_us / res[0]), int(budget_us / res[1]), int(budget_us / res[2])])
	t.note("us/agent/tick: full %.2f, reduced %.2f, far %.2f" % [res[0], res[1], res[2]])

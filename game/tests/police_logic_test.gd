extends SceneTree
## Heat rules on the procedural grid city (RoadGraphGrid + WorldContext):
## witnessed offences, every trigger, escalation, line-of-sight timers,
## cover, safehouses, busts, shared pursuits, rewards.
##   godot --headless --path game -s res://tests/police_logic_test.gd

const K := PoliceUnit.Kind
const S := HeatSystem.Status

var t := NetTestUtil.new()
var sims: Array[PoliceSim] = []


# A fresh city with dispatch disabled: only the units a case places exist.
func _sim(p_seed: int = 1) -> PoliceSim:
	var s := PoliceSim.new(p_seed, 6, 0)
	s.tuning.max_units = 0
	sims.append(s)
	return s


# A parked witness on the northbound side of the arterial x = 0 (it does not
# block the southbound rider).
func _watch(s: PoliceSim, z: float) -> PoliceUnit:
	return s.static_unit(K.PATROL, s.on_vertical(3, z, false), Vector3(0, 0, -1))


# Rider 1 heading south down the arterial x = 0 from z0 to z1.
func _south(s: PoliceSim, z0: float, z1: float, speed: float, id: int = 1) -> PoliceSim.Rider:
	return s.add_rider(id, PackedVector3Array([s.on_vertical(3, z0, true), s.on_vertical(3, z1, true)]), speed, false)


func _initialize() -> void:
	var s: PoliceSim
	var r: PoliceSim.Rider

	t.begin("offences without a witness are ignored")
	s = _sim()
	r = _south(s, -300.0, 300.0, 30.0)
	r.state["wheelie"] = true
	r.tier = 4
	s.run(6.0)
	s.ctx.report_event(&"stunt", r.pos, {"player": 1})
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"traffic", "impact": 3.0})
	s.ctx.report_event(&"red_light", r.pos, {"player": 1})
	s.run(2.0)
	t.eq(s.heat.get_heat(1), 0, "heat")
	t.eq(s.pursuit.group_count(), 0, "groups")
	t.eq(s.events.size(), 0, "events")

	t.begin("speeding past a patrol unit -> heat 1; within the margin -> nothing")
	s = _sim()
	_watch(s, -60.0)
	r = _south(s, -300.0, 300.0, 19.5)          # limit 16.7, margin 4
	s.run(12.0)
	t.eq(s.heat.get_heat(1), 0, "2.8 m/s over is tolerated")
	s = _sim()
	_watch(s, -60.0)
	r = _south(s, -300.0, 300.0, 23.0)
	s.run(20.0, func() -> bool: return s.heat.get_heat(1) > 0)
	t.eq(s.heat.get_heat(1), 1, "heat")
	t.check(s.has_event("heat 1 0>1 speeding"), "reason speeding: %s" % [s.events])
	t.check(s.has_event("started 1"), "pursuit_started")
	t.check(r.pos.z > -60.0 - 160.0, "only once inside sight range (z=%.0f)" % r.pos.z)

	t.begin("major speeding (limit + 12 m/s) -> heat 2")
	s = _sim()
	_watch(s, -60.0)
	r = _south(s, -300.0, 300.0, 31.0)
	r.speed = 31.0
	s.run(6.0, func() -> bool: return s.heat.get_heat(1) > 0)
	t.eq(s.heat.get_heat(1), 2, "heat")

	t.begin("street wheelie in view -> heat 1; on a park trail it is no offence")
	s = _sim()
	_watch(s, -200.0)
	r = _south(s, -250.0, 300.0, 9.0)
	r.state["wheelie"] = true
	s.run(4.0, func() -> bool: return s.heat.get_heat(1) > 0)
	t.eq(s.heat.get_heat(1), 1, "heat")
	t.check(s.has_event("heat 1 0>1 stunt"), "reason stunt")
	s = _sim()
	s.static_unit(K.PATROL, s.on_horizontal(3, 30.0, true), Vector3(1, 0, 0))
	r = s.add_rider(1, PackedVector3Array([Vector3(14, 0, 14), Vector3(60, -3, 60), Vector3(110, 0, 110)]), 8.0, false)
	r.state["wheelie"] = true
	s.run(8.0)
	t.eq(s.heat.get_heat(1), 0, "trail wheelie")

	t.begin("stunt event (scorer hook) counts only when seen")
	s = _sim()
	_watch(s, -200.0)
	r = _south(s, -250.0, 300.0, 9.0)
	s.run(1.0)
	s.ctx.report_event(&"stunt", r.pos, {"player": 1, "id": &"stoppie"})
	s.run(0.2)
	t.eq(s.heat.get_heat(1), 1, "heat")

	t.begin("unregistered tier 3-4 on an arterial in view; tier 2 and back streets are fine")
	s = _sim()
	_watch(s, -200.0)
	r = _south(s, -250.0, 300.0, 12.0)
	r.tier = 2
	s.run(5.0)
	t.eq(s.heat.get_heat(1), 0, "tier 2")
	r.tier = 3
	s.run(1.0)
	t.eq(s.heat.get_heat(1), 1, "tier 3")
	t.check(s.has_event("heat 1 0>1 unregistered"), "reason")
	s = _sim()
	s.static_unit(K.PATROL, Vector3(-240.0 + 1.6, 0, -40.0), Vector3(0, 0, 1))
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(1, -100.0, true), s.on_vertical(1, 100.0, true)]), 9.0, false)
	r.tier = 4
	s.run(6.0)
	t.eq(s.heat.get_heat(1), 0, "tier 4 on a local street")
	r.state["in_cbd"] = true
	s.run(1.0)
	t.eq(s.heat.get_heat(1), 1, "tier 4 on a CBD street (host flag in_cbd)")

	t.begin("collisions: prop 2, traffic 3, pedestrian 3; ramming a unit needs no witness")
	for what: Array in [[&"prop", 2], [&"traffic", 3], [&"pedestrian", 3]]:
		s = _sim()
		_watch(s, -200.0)
		r = _south(s, -250.0, 300.0, 9.0)
		s.run(1.0)
		s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": what[0], "impact": 4.0})
		s.run(0.1)
		t.eq(s.heat.get_heat(1), what[1], "collision with %s" % what[0])
	s = _sim()
	r = _south(s, -250.0, 300.0, 9.0)
	s.run(1.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"police", "impact": 4.0})
	s.run(0.1)
	t.eq(s.heat.get_heat(1), 3, "police car hit")

	t.begin("footpath riding past police")
	s = _sim()
	_watch(s, -200.0)
	r = _south(s, -250.0, 300.0, 8.0)
	s.run(2.0)
	t.eq(s.heat.get_heat(1), 0, "on the road")
	r.state["on_footpath"] = true
	s.run(1.0)
	t.eq(s.heat.get_heat(1), 1, "on the footpath")
	t.check(s.has_event("heat 1 0>1 footpath"), "reason")

	t.begin("running a red light in view (detected from the graph + signal plan)")
	var red_t := -1.0
	var green_t := -1.0
	s = _sim()
	var approach := s.car_edge_near(s.on_vertical(3, -40.0, true), Vector3(0, 0, 1))
	var ctrl := s.graph.edge_signal(approach)
	t.check(ctrl >= 0, "arterial crossing is signalised")
	if ctrl >= 0:
		for i: int in 400:
			var tt := i * 0.5
			var all_red := true
			var all_green := true
			for k: int in 12:
				var st := s.ctx.signals.state(ctrl, approach, tt + 3.0 + k * 0.5)
				all_red = all_red and st == WorldContext.SIG_RED
				all_green = all_green and st == WorldContext.SIG_GREEN
			if all_red and red_t < 0.0:
				red_t = tt
			if all_green and green_t < 0.0:
				green_t = tt
		for want_red: bool in [true, false]:
			s = _sim()
			s.time_s = red_t if want_red else green_t
			_watch(s, -110.0)
			r = _south(s, -70.0, 200.0, 10.0)
			r.speed = 10.0
			s.run(9.0)
			if want_red:
				t.eq(s.heat.get_heat(1), 1, "red")
				t.check(s.has_event("heat 1 0>1 red_light"), "reason: %s" % [s.events])
			else:
				t.eq(s.heat.get_heat(1), 0, "green")

	t.begin("big unwitnessed crash: reported by the public with a probability")
	s = _sim()
	s.tuning.public_report_chance = 1.0
	r = _south(s, -250.0, 300.0, 9.0)
	s.run(1.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"traffic", "impact": 4.0})
	s.run(0.1)
	t.eq(s.heat.get_heat(1), 0, "a small bump is not phoned in")
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"traffic", "impact": 14.0})
	s.run(0.1)
	t.eq(s.heat.get_heat(1), 1, "big crash, chance 1")
	s = _sim()
	s.tuning.public_report_chance = 0.0
	r = _south(s, -250.0, 300.0, 9.0)
	s.run(1.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"traffic", "impact": 14.0})
	s.run(0.1)
	t.eq(s.heat.get_heat(1), 0, "chance 0")
	var hits := 0
	for i: int in 300:
		s.heat.on_event(&"collision", r.pos, {"player": 1, "with": &"traffic", "impact": 14.0})
		s.tuning.public_report_chance = 0.15
		if s.heat.get_heat(1) > 0:
			hits += 1
			s.pursuit.set_heat(1, 0)
			s.run(0.05)
	t.check(hits > 20 and hits < 75, "about 15 %% of 300: %d" % hits)
	t.note("%d of 300 phoned in at the default 15 %%" % hits)

	t.begin("accumulated severity climbs the ladder")
	s = _sim()
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	for z: float in [-200.0, -80.0, 40.0, 160.0, 280.0]:
		_watch(s, z)
	r = _south(s, -250.0, 330.0, 6.0)
	var reached: Array[int] = []
	for i: int in 16:
		s.run(5.2)
		s.ctx.report_event(&"stunt", r.pos, {"player": 1})
		s.run(0.1)
		if reached.is_empty() or reached[-1] != s.heat.get_heat(1):
			reached.append(s.heat.get_heat(1))
	t.eq(reached, [1, 2, 3, 4, 5] as Array[int], "levels")
	t.note("1.0 severity per stunt, thresholds %s" % [s.tuning.severity_threshold])

	t.begin("ignoring the pursuit escalates on the timers 1 -> 5")
	s = _sim()
	s.tuning.escalate_after_s = PackedFloat32Array([0, 2.0, 3.0, 4.0, 5.0, 1e9])
	for z: float in [-200.0, -80.0, 40.0, 160.0, 280.0]:
		_watch(s, z)
	r = _south(s, -250.0, 330.0, 9.0)
	r.state["wheelie"] = true
	s.run(60.0, func() -> bool: return s.heat.get_heat(1) > 0)
	r.state["wheelie"] = false
	var t1 := s.time_s
	s.run(16.0, func() -> bool: return s.heat.get_heat(1) == 5)
	t.eq(s.heat.get_heat(1), 5, "heat")
	t.near(s.time_s - t1, 14.0, 1.2, "2+3+4+5 s")
	t.eq(s.count_events("heat 1"), 5, "five heat_changed events")
	t.check(s.has_event("heat 1 4>5 evading"), "reason evading")

	t.begin("lost sight: SEEN -> SEARCHING -> COOLDOWN -> escaped, with the bonus")
	s = _sim()
	_watch(s, -200.0)
	# south down the arterial, then east along the street z = 0: out of sight
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(3, -250.0, true), s.on_vertical(3, -LANE_Z, true),
			s.on_horizontal(3, 340.0, true)]), 9.0, false)
	r.state["wheelie"] = true
	s.run(2.0)
	r.state["wheelie"] = false
	var t_start := s.time_s - 1.0
	t.eq(s.heat.get_status(1), S.SEEN, "seen")
	var tu := s.tuning
	s.run(60.0, func() -> bool: return s.heat.get_status(1) == S.SEARCHING)
	var t_lost := s.time_s
	var h := s.heat.get_heat(1)        # 20 s of ignoring the unit made it 2 by now
	t.check(s.has_event("lost 1"), "lost_sight")
	s.run(0.3)
	t.eq(s.pursuit.get_group(s.pursuit.get_group_id(1)).state, PursuitState.GroupState.SEARCH, "group SEARCH")
	var v := s.heat.get_view(1)
	t.check(float(v.evade_progress) > 0.1 and float(v.evade_progress) < 0.4, "evade progress %.2f" % float(v.evade_progress))
	t.eq(int(v.stake), tu.escape_bonus(h, float(v.pursuit_time)), "stake readout")
	s.run(60.0, func() -> bool: return s.heat.get_status(1) == S.COOLDOWN)
	t.near(s.time_s - t_lost, tu.search_s[h], 0.3, "search time")
	var t_cool := s.time_s
	s.run(60.0, func() -> bool: return s.heat.get_heat(1) == 0)
	t.near(s.time_s - t_cool, tu.cooldown_s[h], 0.3, "cooldown time")
	t.check(s.has_event("escaped 1"), "escaped")
	var dur := s.time_s - t_start
	var cash := int(s.events[-1].get_slice("$", 1))
	t.check(absi(cash - tu.escape_bonus(h, dur)) <= 5, "bonus %d ~ %d" % [cash, tu.escape_bonus(h, dur)])
	t.eq(s.pursuit.group_count(), 0, "group closed")
	t.note("heat %d: unseen %.0f s in total, bonus $%d" % [h, tu.evade_total_s(h), cash])

	t.begin("re-acquired while SEARCHING: same heat; during COOLDOWN: one level lower")
	s = _sim()
	_watch(s, -200.0)
	var far := s.static_unit(K.PATROL, s.on_horizontal(3, 200.0, true), Vector3(1, 0, 0))
	far.on_duty = false
	r = s.add_rider(1, PackedVector3Array([s.on_vertical(3, -250.0, true), s.on_vertical(3, -LANE_Z, true),
			s.on_horizontal(3, 340.0, true)]), 9.0, false)
	s.run(1.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"traffic"})
	s.run(0.1)
	t.eq(s.heat.get_heat(1), 3, "heat 3")
	s.run(60.0, func() -> bool: return s.heat.get_status(1) == S.SEARCHING)
	r.stopped = true
	far.on_duty = true
	far.pos = r.pos + Vector3(-30, 0, 0)
	far._write()
	s.run(1.0)
	t.eq(s.heat.get_status(1), S.SEEN, "seen again")
	t.eq(s.heat.get_heat(1), 3, "still 3")
	far.on_duty = false
	s.run(60.0, func() -> bool: return s.heat.get_status(1) == S.COOLDOWN)
	far.on_duty = true
	s.run(0.5)
	t.eq(s.heat.get_status(1), S.SEEN, "seen in cooldown")
	t.eq(s.heat.get_heat(1), 2, "stood down one level")
	t.check(s.has_event("heat 1 3>2 stood_down"), "reason")

	t.begin("unseen on a lane cars cannot use: evade timers run 1.5x")
	s = _sim()
	s.static_unit(K.PATROL, s.on_vertical(2, -250.0, false), Vector3(0, 0, -1))
	# north up street 2, then east into the laneway of block (2,1) at z = -180
	r = s.add_rider(1, PackedVector3Array([Vector3(-118.4, 0, -300.0), Vector3(-118.4, 0, -180.0), Vector3(-60.0, 0, -180.0)]), 9.0, false)
	r.state["wheelie"] = true
	s.run(5.0, func() -> bool: return s.heat.get_heat(1) > 0)
	r.state["wheelie"] = false
	s.run(60.0, func() -> bool: return r.done)
	t.check(s.heat.get_heat(1) > 0, "wanted, parked in the laneway")
	t.check(s.heat.get_rec(1).off_network, "off the car network")
	t.check(not s.heat.get_rec(1).seen, "unseen")
	var u0 := s.heat.get_rec(1).unseen_s
	s.run(4.0)
	t.near(s.heat.get_rec(1).unseen_s - u0, 6.0, 0.2, "4 s count as 6")

	t.begin("safehouse: ends the pursuit when unseen, not while seen")
	s = _sim()
	s.director.add_safehouse(Vector3(-60.0, 0, -180.0), 8.0)
	var watcher := s.static_unit(K.PATROL, s.on_vertical(2, -250.0, false), Vector3(0, 0, -1))
	r = s.add_rider(1, PackedVector3Array([Vector3(-118.4, 0, -300.0), Vector3(-118.4, 0, -180.0), Vector3(-60.0, 0, -180.0)]), 9.0, false)
	s.run(1.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"pedestrian"})
	# a second unit looking straight down the laneway from its east end
	var looker := _watch(s, -180.0)
	s.run(60.0, func() -> bool: return r.done)
	s.run(2.0)
	t.check(s.heat.get_rec(1).in_safehouse, "inside the zone")
	t.eq(s.heat.get_heat(1), 3, "seen in the safehouse: still wanted")
	looker.on_duty = false
	watcher.on_duty = false
	var ts := s.time_s
	s.run(10.0, func() -> bool: return s.heat.get_heat(1) == 0)
	t.near(s.time_s - ts, s.tuning.safehouse_min_unseen_s, 0.4, "escape after the unseen delay")
	t.check(s.has_event("heat 1 3>0 safehouse"), "reason safehouse: %s" % [s.events.slice(-3)])
	t.check(s.has_event("escaped 1"), "escaped")

	t.begin("busted: stopped next to a unit for 2 s -> fine; rolling past is fine")
	s = _sim()
	s.static_unit(K.PATROL, s.on_vertical(3, -100.0, true) + Vector3(3.3, 0, 0), Vector3(0, 0, 1))
	r = _south(s, -250.0, -100.0, 9.0)
	r.state["wheelie"] = true
	s.run(40.0, func() -> bool: return s.has_event("busted"))
	t.check(s.has_event("busted 1 $%d" % s.tuning.fine_for(1)), "busted with the heat-1 fine: %s" % [s.events])
	t.eq(s.heat.get_heat(1), 0, "heat cleared")
	t.eq(s.pursuit.group_count(), 0, "group closed")
	s = _sim()
	s.static_unit(K.PATROL, s.on_vertical(3, -100.0, true) + Vector3(3.3, 0, 0), Vector3(0, 0, 1))
	r = _south(s, -250.0, 300.0, 9.0)
	r.state["wheelie"] = true
	s.run(30.0)
	t.check(not s.has_event("busted"), "not busted while moving")

	t.begin("crash within 10 m of a unit -> busted; further away -> not")
	s = _sim()
	s.static_unit(K.PATROL, s.on_vertical(3, -100.0, true) + Vector3(3.3, 0, 0), Vector3(0, 0, 1))
	r = _south(s, -250.0, 300.0, 9.0)
	r.state["wheelie"] = true
	s.run(60.0, func() -> bool: return r.pos.z > -60.0)
	s.ctx.report_event(&"crash", r.pos, {"player": 1})
	t.check(not s.has_event("busted"), "40 m away")
	s = _sim()
	s.static_unit(K.PATROL, s.on_vertical(3, -100.0, true) + Vector3(3.3, 0, 0), Vector3(0, 0, 1))
	r = _south(s, -250.0, 300.0, 9.0)
	r.state["wheelie"] = true
	s.run(60.0, func() -> bool: return r.pos.z > -104.0)
	s.ctx.report_event(&"crash", r.pos, {"player": 1})
	t.check(s.has_event("busted 1"), "next to the unit")

	t.begin("shared pursuit: merge, group heat = max, individual escapes, group closes last")
	s = _sim()
	_watch(s, -200.0)
	r = _south(s, -250.0, 320.0, 9.0, 1)
	# rider 2 follows 40 m behind, then turns east at z = 0 and disappears
	var r2 := s.add_rider(2, PackedVector3Array([s.on_vertical(3, -290.0, true), s.on_vertical(3, -LANE_Z, true),
			s.on_horizontal(3, 340.0, true)]), 9.0, false)
	for z: float in [-80.0, 40.0, 160.0, 280.0]:
		_watch(s, z)
	s.run(1.0)
	s.ctx.report_event(&"collision", r.pos, {"player": 1, "with": &"traffic"})
	s.run(4.0)
	s.ctx.report_event(&"stunt", r2.pos, {"player": 2})
	s.run(0.3)
	t.eq(s.heat.get_heat(1), 3, "rider 1 heat")
	t.eq(s.heat.get_heat(2), 1, "rider 2 heat")
	t.eq(s.pursuit.get_group_id(1), s.pursuit.get_group_id(2), "one group")
	var grp := s.pursuit.get_group(s.pursuit.get_group_id(1))
	t.eq(grp.heat(s.pursuit), 3, "group heat is the max")
	t.eq(int(s.heat.get_view(2).group_heat), 3, "view carries the group heat")
	s.run(90.0, func() -> bool: return s.heat.get_heat(2) == 0)
	t.check(s.has_event("escaped 2"), "rider 2 escaped alone")
	t.eq(s.heat.get_heat(1) > 0, true, "rider 1 still wanted")
	t.eq(s.pursuit.group_count(), 1, "group still open")
	t.eq(grp.members.size(), 1, "one member left")
	for u: PoliceUnit in s.director.units:
		u.on_duty = false
	s.run(120.0, func() -> bool: return s.heat.get_heat(1) == 0)
	t.check(s.has_event("escaped 1"), "rider 1 escaped later")
	t.eq(s.pursuit.group_count(), 0, "closed when the last member is out")

	t.begin("externally set heat (debug command) is adopted")
	s = _sim()
	r = _south(s, -250.0, 300.0, 9.0)
	s.run(0.5)
	s.pursuit.set_heat(1, 4)
	s.run(0.2)
	t.eq(s.heat.get_heat(1), 4, "heat")
	t.eq(s.heat.get_rec(1).peak_heat, 4, "peak")
	t.eq(s.heat.get_status(1), S.SEEN, "status starts SEEN")

	t.begin("venue riders are exempt")
	s = _sim()
	_watch(s, -200.0)
	r = _south(s, -250.0, 300.0, 30.0)
	r.state["in_venue"] = true
	r.state["wheelie"] = true
	s.run(5.0)
	t.eq(s.heat.get_heat(1), 0, "heat")

	for x: PoliceSim in sims:
		x.free_refs()
	t.finish(self, "police_logic_test")


const LANE_Z := 1.65

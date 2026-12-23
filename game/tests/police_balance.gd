extends SceneTree
## Monte-Carlo balance run: scripted rider archetypes against the police at
## every starting heat, default tuning (escalation by time included).
##   godot --headless --path game -s res://tests/police_balance.gd [-- runs=6 cap=240]
##
## Prints one row per archetype x starting heat: outcome rates, mean time to
## escape / bust, mean peak heat and mean escape bonus. This is a report, not
## a pass/fail test (exit code 0 unless a run crashes). The riders are scripts
## (police_sim.gd: waypoint followers that brake behind a blocking car, filter
## past it when a side is free and thread roadblock gaps), NOT humans.

const K := PoliceUnit.Kind

var runs := 6
var cap_s := 240.0
var rows: Array[String] = []


func _ring(s: PoliceSim) -> PackedVector3Array:
	var a := s.grid.line_x(3)
	var b := s.grid.line_x(9)
	var o := PoliceSim.LANE
	return PackedVector3Array([Vector3(a + o, 0, a - o), Vector3(b + o, 0, a - o), Vector3(b + o, 0, b + o), Vector3(a - o, 0, b + o)])


func _dodger() -> PackedVector3Array:
	return PackedVector3Array([Vector3(-232, 0, -60), Vector3(-126, 0, -60), Vector3(-121.65, 0, -60),
			Vector3(-121.65, 0, -180), Vector3(-113, 0, -180), Vector3(-10, 0, -180), Vector3(1.65, 0, -180),
			Vector3(1.65, 0, -118.35), Vector3(-238.35, 0, -118.35), Vector3(-238.35, 0, -60)])


# Arterial east, down the steps into the sunken park, along the trail to the
# far corner, streets back.
func _trail() -> PackedVector3Array:
	return PackedVector3Array([Vector3(-60, 0, -1.65), Vector3(60, 0, -1.65), Vector3(60, 0, 12), Vector3(60, -3, 18), Vector3(60, -3, 60),
			Vector3(87, -1.8, 87), Vector3(112, 0, 112), Vector3(118.35, 0, 121.65), Vector3(-118.35, 0, 121.65),
			Vector3(-121.65, 0, 118), Vector3(-121.65, 0, -1.65)])


# One pursuit. Returns [outcome 0 escaped / 1 busted / 2 still running, seconds, peak heat, cash].
func _one(kind: String, tier: int, start_heat: int, p_seed: int, filtering: bool) -> Array:
	var blocks := 12 if kind == "sprint" else 6
	var s := PoliceSim.new(p_seed, blocks, 2)
	s.heat.log_enabled = false
	var r: PoliceSim.Rider
	match kind:
		"sprint":
			var top: float = [0.0, 12.5, 19.0, 28.0, 36.0][tier]
			r = s.add_rider(1, _ring(s), top, true)
			r.accel = [0.0, 3.5, 4.5, 6.0, 7.0][tier]
			r.corner_speed = 9.0
			s.unit_at(K.PATROL, r.pos + Vector3(-45, 0, 0), Vector3(1, 0, 0))
		"dodge":
			r = s.add_rider(1, _dodger(), 11.0, true)
			r.corner_speed = 6.0
			s.unit_at(K.PATROL, Vector3(-238.35, 0, -110.0), Vector3(0, 0, 1))
		_:
			r = s.add_rider(1, _trail(), 10.0, true)
			r.corner_speed = 5.0
			s.unit_at(K.PATROL, Vector3(-105, 0, -1.65), Vector3(1, 0, 0))
	r.tier = tier
	r.can_swerve = filtering
	# de-phase the runs
	var rng := RandomNumberGenerator.new()
	rng.seed = p_seed * 7919 + 13
	s.run(0.5 + rng.randf() * 2.5)
	s.pursuit.set_heat(1, start_heat)
	var t0 := s.time_s
	var peak := start_heat
	var out := 2
	var cash := 0
	var n := int(cap_s / PoliceSim.DT)
	for i: int in n:
		s.step()
		var h := s.heat.get_heat(1)
		if h > peak:
			peak = h
		if h == 0:
			if s.has_event("busted 1"):
				out = 1
			elif s.has_event("escaped 1"):
				out = 0
				cash = int(s.events[-1].get_slice("$", 1))
			break
	var res := [out, s.time_s - t0, peak, cash]
	s.free_refs()
	return res


func _cell(label: String, kind: String, tier: int, start_heat: int, filtering: bool = true) -> void:
	var esc := 0
	var bust := 0
	var t_esc := 0.0
	var t_bust := 0.0
	var peak := 0.0
	var cash := 0.0
	for i: int in runs:
		var res := _one(kind, tier, start_heat, 1000 + i * 37 + start_heat * 5 + tier, filtering)
		peak += float(res[2])
		if int(res[0]) == 0:
			esc += 1
			t_esc += float(res[1])
			cash += float(res[3])
		elif int(res[0]) == 1:
			bust += 1
			t_bust += float(res[1])
	var row := "| %-26s | %d | %3.0f %% | %3.0f %% | %3.0f %% | %5s | %5s | %.1f | %6s |" % [label, start_heat,
			100.0 * esc / runs, 100.0 * bust / runs, 100.0 * (runs - esc - bust) / runs,
			("%.0f s" % (t_esc / esc)) if esc > 0 else "-", ("%.0f s" % (t_bust / bust)) if bust > 0 else "-",
			peak / runs, ("$%.0f" % (cash / esc)) if esc > 0 else "-"]
	rows.append(row)
	print(row)


func _initialize() -> void:
	for a: String in OS.get_cmdline_user_args():
		if a.begins_with("runs="):
			runs = int(a.get_slice("=", 1))
		elif a.begins_with("cap="):
			cap_s = float(a.get_slice("=", 1))
	print("police balance: %d runs per cell, %d s cap, default tuning" % [runs, int(cap_s)])
	print("| archetype                  | start heat | escaped | busted | running at cap | time to escape | time to bust | mean peak heat | mean bonus |")
	print("|---|---|---|---|---|---|---|---|---|")
	var t0 := Time.get_ticks_msec()
	for tier: int in range(1, 5):
		var top: float = [0.0, 12.5, 19.0, 28.0, 36.0][tier]
		for h: int in range(1, 6):
			_cell("arterial sprinter T%d %2.0f m/s" % [tier, top], "sprint", tier, h)
	# the same slow rider, but one who brakes behind a blocking car instead of
	# filtering past it (kerb side / oncoming lane)
	for h: int in range(1, 6):
		_cell("arterial T1, no filtering", "sprint", 1, h, false)
	for h: int in range(1, 6):
		_cell("laneway dodger 11 m/s", "dodge", 2, h)
	for h: int in range(1, 6):
		_cell("park / trail cutter 10 m/s", "trail", 2, h)
	print("(%d pursuits simulated in %.0f s)" % [rows.size() * runs, (Time.get_ticks_msec() - t0) / 1000.0])
	quit(0)

extends SceneTree
## Headless test: stunt catalog (exact table values, .tres vs. source table),
## StuntScoringEngine (every multiplier of the formula), ComboBankValidator
## and GrindRail sampling.
##
##   godot --headless --path game -s res://tests/stunt_scoring_test.gd
##
## Exit code 0 = pass. Touches no save file.

# The design table, verbatim: id, tier, category, difficulty, base XP, base
# cash, per second.
const TABLE := [
	[&"wheelie", 1, &"balance", 2, 25, 10, true],
	[&"manual", 1, &"balance", 3, 40, 15, true],
	[&"one_footer", 1, &"leg", 2, 80, 30, false],
	[&"grind_5050", 1, &"grind", 3, 60, 25, true],
	[&"stoppie", 2, &"balance", 4, 65, 25, true],
	[&"no_footer", 2, &"leg", 4, 160, 65, false],
	[&"leg_out_drift", 2, &"cornering", 4, 75, 30, true],
	[&"grind_feeble", 2, &"grind", 5, 110, 45, true],
	[&"twelve_oclock", 3, &"balance", 6, 120, 50, true],
	[&"nac_nac", 3, &"leg", 6, 300, 120, false],
	[&"whip", 3, &"air", 6, 280, 110, false],
	[&"rail_transfer", 3, &"grind", 7, 350, 140, false],
	[&"scrub", 4, &"air", 8, 500, 200, false],
	[&"superman", 4, &"leg", 8, 550, 220, false],
	[&"spin_360", 4, &"air", 8, 600, 240, false],
	[&"backflip", 5, &"air", 9, 950, 400, false],
	[&"frontflip", 5, &"air", 10, 950, 400, false],
	[&"combo_finisher", 5, &"hybrid", 10, 1200, 500, false],
]

var _failures := 0
var _checks := 0
var _cat: StuntCatalog
var _tune: StuntTuning


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_cat = StuntCatalog.load_from_disk()
	_tune = _cat.tuning
	for c: String in ["catalog", "formula", "landing", "combo", "freshness", "mode", "bike", "risk",
			"bonus_and_bail", "finisher", "validator", "grind_rail"]:
		var before := _failures
		call("_case_" + c)
		print("%s  %s" % ["PASS" if _failures == before else "FAIL", c])
	print("STUNT SCORING TEST: %s (%d checks, %d failures)" % ["PASS" if _failures == 0 else "FAIL", _checks, _failures])
	quit(0 if _failures == 0 else 1)


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if not ok:
		_failures += 1
		print("    FAIL: ", what)


func _near(a: float, b: float, tol: float, what: String) -> void:
	_check(absf(a - b) <= tol, "%s: %.4f, expected %.4f" % [what, a, b])


func _engine() -> StuntScoringEngine:
	return StuntScoringEngine.new(_cat)


# ---------------------------------------------------------------- catalog ---

func _case_catalog() -> void:
	_check(_cat.load_errors.is_empty(), "catalog load errors: %s" % [_cat.load_errors])
	_check(_cat.stunts.size() == TABLE.size(), "%d stunts on disk, expected %d" % [_cat.stunts.size(), TABLE.size()])
	for row: Array in TABLE:
		var def := _cat.get_def(row[0])
		_check(def != null, "missing stunt %s" % row[0])
		if def == null:
			continue
		_check(ResourceLoader.exists("res://data/stunts/%s.tres" % row[0]), "no .tres for %s" % row[0])
		_check(def.tier == row[1], "%s tier %d" % [row[0], def.tier])
		_check(def.category == row[2], "%s category %s" % [row[0], def.category])
		_check(def.difficulty == row[3], "%s difficulty %d" % [row[0], def.difficulty])
		_near(def.base_xp, row[4], 0.0001, "%s base XP" % row[0])
		_near(def.base_cash, row[5], 0.0001, "%s base cash" % row[0])
		_check(def.per_second == row[6], "%s per_second" % row[0])
		_check(def.display_name != "" and def.requirement != "", "%s has no name / requirement text" % row[0])
	# The .tres files are exactly what the source table generates.
	var diff: PackedStringArray = load("res://stunts/gen_stunt_catalog.gd").run(true)
	_check(diff.is_empty(), ".tres catalog differs from StuntSource: %s" % [diff])
	# Trick variants share a row.
	for pair: Array in [[&"can_can", &"no_footer"], [&"heel_clicker", &"nac_nac"], [&"seat_grab", &"superman"],
			[&"nose_wheelie", &"stoppie"]]:
		var d := _cat.def_for_event(pair[0])
		_check(d != null and d.id == pair[1], "%s does not map to %s" % pair)
	# Detector thresholds come from the catalog.
	var det := StuntDetector.new()
	_cat.configure_detector(det)
	_near(rad_to_deg(det.twelve_min), 72.0, 0.001, "12 o'clock pitch")
	_near(rad_to_deg(det.whip_min_angle), 55.0, 0.001, "whip throw")
	_near(rad_to_deg(det.whip_return_angle), 15.0, 0.001, "whip return")
	_near(rad_to_deg(det.scrub_min_roll), 55.0, 0.001, "scrub lay-over")
	_near(det.scrub_window, 0.25, 0.0001, "scrub window")
	# Support stunts exist, pay little and earn no combo credit.
	for id: StringName in [&"air", &"spin", &"drift", &"burnout"]:
		var s := _cat.get_def(id)
		_check(s != null and s.tier == 0 and not s.counts_for_combo, "support stunt %s" % id)
	_check(_cat.def_for_event(&"scrape") == null and _cat.def_for_event(&"clean_landing") == null, "scrape / clean_landing still score")
	# No stunt of a higher difficulty pays less base XP per performance than an
	# easier one-shot stunt (the table is monotonic).
	for kind in [true, false]:
		for a: StuntDefinition in _cat.stunts:
			for b: StuntDefinition in _cat.stunts:
				if a.per_second == kind and b.per_second == kind and a.difficulty < b.difficulty:
					_check(a.base_xp <= b.base_xp and a.base_cash <= b.base_cash, "%s (difficulty %d) pays more than %s (%d)" % [a.id, a.difficulty, b.id, b.difficulty])
	# Tuning constants of the spec.
	_near(_tune.combo_grace, 2.5, 0.0001, "combo grace")
	_near(_tune.combo_cap, 5.0, 0.0001, "combo cap")
	_near(_tune.stomp_slope_tolerance_deg, 8.0, 0.0001, "stomp slope tolerance")
	_near(_tune.near_miss_max_distance, 1.2, 0.0001, "near-miss distance")
	_near(_tune.near_miss_min_speed_kmh, 40.0, 0.0001, "near-miss speed")


# ---------------------------------------------------------------- formula ---

func _case_formula() -> void:
	var e := _engine()
	var whip := _cat.get_def(&"whip")
	# 280 x stomped 1.5 x combo 2.0 x sim 1.5 x tier-1 air 1.4 x (heat 2 + wet) x fresh 0.65
	var risk := (1.0 + 0.5) * 1.25
	var b := e.compute(whip, 1.0, &"stomped", 2.0, &"realistic", 1, 2, true, true, 0.65)
	_near(b.xp, 280.0 * 1.5 * 2.0 * 1.5 * 1.4 * risk * 0.65, 0.01, "full chain XP")
	_near(b.cash, 110.0 * 1.5 * 2.0 * 1.0 * 1.4 * risk * 0.65, 0.01, "full chain cash")
	for key: String in ["base_xp", "base_cash", "units", "landing", "combo", "mode_xp", "mode_cash", "bike", "risk", "freshness", "xp", "cash"]:
		_check(b.has(key), "breakdown lacks %s" % key)
	_near(float(b.base_xp) * b.units * b.landing * b.combo * b.mode_xp * b.bike * b.risk * b.freshness, b.xp, 0.01, "breakdown multiplies out to its XP")
	_check(StuntScoringEngine.describe(b).contains("x landing 1.50 x combo 2.00 x mode 1.50 x bike 1.40"), "describe(): %s" % StuntScoringEngine.describe(b))
	# Per-second stunts scale with the seconds.
	b = e.compute(_cat.get_def(&"wheelie"), 3.2, &"clean", 1.0, &"arcade", 2, 0, false, false, 1.0)
	_near(b.xp, 80.0, 0.001, "3.2 s arcade wheelie XP")
	_near(b.cash, 80.0, 0.001, "3.2 s arcade wheelie cash (x2.5)")
	# Under the minimum paid time nothing is added.
	_check(e.add_stunt(&"wheelie", 0.2).is_empty() and e.is_empty(), "0.2 s wheelie entered the pot")
	_check(e.add_stunt(&"not_a_stunt").is_empty(), "unknown event entered the pot")
	# Burnouts are capped.
	_near(e.add_stunt(&"burnout", 20.0).units, _cat.get_def(&"burnout").max_seconds, 0.001, "burnout cap")


func _case_landing() -> void:
	var e := _engine()
	var d := _cat.get_def(&"whip")
	var want := {&"stomped": 1.5, &"clean": 1.0, &"sketchy": 0.5, &"bail": 0.0, &"crash": 0.0}
	for grade: StringName in want:
		var b := e.compute(d, 1.0, grade, 1.0, &"arcade", 2, 0, false, false, 1.0)
		_near(b.landing, want[grade], 0.0001, "M_landing %s" % grade)
		_near(b.xp, 280.0 * want[grade], 0.001, "whip XP landed %s" % grade)


func _case_combo() -> void:
	_near(_tune.combo_multiplier(0, 0), 1.0, 0.0001, "empty combo")
	_near(_tune.combo_multiplier(1, 0), 1.0, 0.0001, "one trick")
	_near(_tune.combo_multiplier(2, 0), 1.5, 0.0001, "two distinct")
	_near(_tune.combo_multiplier(4, 0), 2.5, 0.0001, "four distinct")
	_near(_tune.combo_multiplier(9, 0), 5.0, 0.0001, "nine distinct = cap")
	_near(_tune.combo_multiplier(17, 0), 5.0, 0.0001, "cap holds")
	_near(_tune.combo_multiplier(2, 1), 1.75, 0.0001, "one flow transition")
	_near(_tune.combo_multiplier(17, 9), 5.0 + _tune.flow_bonus_cap, 0.0001, "flow bonus is capped too")

	var e := _engine()
	e.mode = &"arcade"
	e.add_stunt(&"wheelie", 2.0)
	_near(e.combo_multiplier(), 1.0, 0.0001, "after one stunt")
	e.add_stunt(&"wheelie", 2.0)
	_near(e.combo_multiplier(), 1.0, 0.0001, "a repeat is not a distinct trick")
	e.add_stunt(&"stoppie", 1.0)
	_near(e.combo_multiplier(), 1.5, 0.0001, "two distinct ground tricks, no flow")
	_check(e.flow_transitions() == 0, "ground -> ground counted as flow")
	e.add_stunt(&"whip", 1.0, &"clean")
	_near(e.combo_multiplier(), 2.0 + 0.25, 0.0001, "ground -> air")
	e.add_stunt(&"grind_5050", 1.0)
	_near(e.combo_multiplier(), 2.5 + 0.5, 0.0001, "ground -> air -> rail")
	_check(e.flow_transitions() == 2 and e.distinct_count() == 4 and e.category_count() == 3, "counts: flow %d distinct %d cats %d" % [e.flow_transitions(), e.distinct_count(), e.category_count()])
	# Support stunts: no step, but plain air is still a ground -> air transition.
	var e2 := _engine()
	e2.add_stunt(&"wheelie", 1.0)
	e2.add_stunt(&"air", 1.0)
	_near(e2.combo_multiplier(), 1.25, 0.0001, "wheelie + plain air")
	e2.add_stunt(&"burnout", 1.0)
	_check(e2.distinct_count() == 1, "burnout earned combo credit")
	# The multiplier applies to the whole pot at the bank.
	var pot := e.pot_base_xp()
	_near(e.pot_xp(), pot * 3.0, 0.01, "pot x multiplier")
	var s := e.bank(1.0, 9.0)
	_near(s.multiplier, 3.0, 0.0001, "banked multiplier")
	# + the finisher (balance, air, grind = 3 categories) at the same multiplier
	_check(not (s.finisher as Dictionary).is_empty(), "three categories did not trigger the finisher")
	_check(absi(int(s.xp) - roundi((pot + 1200.0) * 3.0)) <= 1, "banked %d XP, expected %d" % [s.xp, roundi((pot + 1200.0) * 3.0)])
	_check(e.is_empty() and e.combo_multiplier() == 1.0, "pot not empty after the bank")
	# Cap with nine distinct combo-credit tricks.
	var e3 := _engine()
	for id: StringName in [&"wheelie", &"manual", &"stoppie", &"twelve_oclock", &"leg_out_drift", &"whip", &"scrub", &"spin_360", &"backflip", &"frontflip", &"one_footer"]:
		e3.add_stunt(id, 1.0)
	_check(e3.distinct_count() == 11, "distinct %d" % e3.distinct_count())
	_near(e3.combo_multiplier(), 5.0 + 0.25, 0.0001, "capped chain (+1 flow)")


func _case_freshness() -> void:
	var e := _engine()
	e.mode = &"arcade"
	var seq: Array[float] = []
	for i in 6:
		seq.append(e.add_stunt(&"whip").freshness)
	var want: Array[float] = [1.0, 0.65, 0.35, 0.15, 0.15, 0.15]
	for i in 6:
		_near(seq[i], want[i], 1e-5, "freshness of performance %d" % (i + 1))
	_near(e.freshness_of(&"whip"), 0.15, 1e-5, "freshness_of after six")
	# One other distinct stunt does not reset it ...
	e.add_stunt(&"wheelie", 1.0)
	_near(e.freshness_of(&"whip"), 0.15, 1e-5, "after one other stunt")
	e.add_stunt(&"wheelie", 1.0)
	_near(e.freshness_of(&"whip"), 0.15, 1e-5, "the same other stunt twice is still one")
	# ... two do.
	e.add_stunt(&"stoppie", 1.0)
	_near(e.freshness_of(&"whip"), 1.0, 1e-5, "after two other distinct stunts")
	_near(e.add_stunt(&"whip").xp, 280.0, 0.001, "a fresh whip pays in full again")
	_near(e.add_stunt(&"whip").xp, 280.0 * 0.65, 0.001, "and decays again")
	# Variants of one row share freshness.
	var e2 := _engine()
	e2.add_stunt(&"no_footer")
	_near(e2.add_stunt(&"can_can").freshness, 0.65, 1e-5, "can-can after a no-footer")
	# Freshness survives a bank and a bail (it is per session, not per combo).
	e2.bank()
	_near(e2.freshness_of(&"no_footer"), 0.35, 1e-5, "freshness after a bank")
	e2.add_stunt(&"no_footer")
	e2.bail()
	_near(e2.freshness_of(&"no_footer"), 0.15, 1e-5, "freshness after a bail")
	e2.reset()
	_near(e2.freshness_of(&"no_footer"), 1.0, 1e-5, "freshness after reset()")


func _case_mode() -> void:
	var d := _cat.get_def(&"backflip")
	var e := _engine()
	var sim := e.compute(d, 1.0, &"clean", 1.0, &"realistic", 2, 0, false, false, 1.0)
	var arc := e.compute(d, 1.0, &"clean", 1.0, &"arcade", 2, 0, false, false, 1.0)
	_near(sim.xp, 950.0 * 1.5, 0.001, "realistic XP x1.5")
	_near(sim.cash, 400.0, 0.001, "realistic cash x1.0")
	_near(arc.xp, 950.0, 0.001, "arcade XP x1.0")
	_near(arc.cash, 400.0 * 2.5, 0.001, "arcade cash x2.5")
	_check(_tune.mode_tag(&"realistic") == "[SIM]" and _tune.mode_tag(&"arcade") == "[ARCADE]", "mode tags")
	e.mode = &"arcade"
	e.add_stunt(&"backflip")
	var s := e.bank()
	_check(s.mode_tag == "[ARCADE]" and s.xp == 950 and s.cash == 1000, "arcade bank: %s XP $%s %s" % [s.xp, s.cash, s.mode_tag])


func _case_bike() -> void:
	# tier, category -> multiplier
	var want := [
		[1, &"air", 1.4], [1, &"balance", 1.0], [1, &"leg", 1.0], [1, &"grind", 1.0],
		[2, &"air", 1.0], [2, &"balance", 1.0],
		[3, &"air", 1.15], [3, &"balance", 1.15], [3, &"grind", 1.15],
		[4, &"balance", 1.25], [4, &"air", 1.0], [4, &"leg", 1.0],
	]
	for w: Array in want:
		_near(_tune.bike_multiplier(w[0], w[1]), w[2], 0.0001, "M_bike tier %d %s" % [w[0], w[1]])
	var e := _engine()
	_near(e.compute(_cat.get_def(&"scrub"), 1.0, &"clean", 1.0, &"arcade", 1, 0, false, false, 1.0).xp, 700.0, 0.001, "scrub on a tier 1 conversion")
	_near(e.compute(_cat.get_def(&"twelve_oclock"), 1.0, &"clean", 1.0, &"arcade", 4, 0, false, false, 1.0).xp, 150.0, 0.001, "12 o'clock second on the flagship")
	_near(e.compute(_cat.get_def(&"scrub"), 1.0, &"clean", 1.0, &"arcade", 4, 0, false, false, 1.0).xp, 500.0, 0.001, "scrub on the flagship")


func _case_risk() -> void:
	for h in 6:
		_near(_tune.risk_multiplier(h, true, false), 1.0 + 0.25 * h, 0.0001, "heat %d in sight" % h)
		_near(_tune.risk_multiplier(h, false, false), 1.0, 0.0001, "heat %d out of sight" % h)
	_near(_tune.risk_multiplier(5, true, false), 2.25, 0.0001, "heat 5")
	_near(_tune.risk_multiplier(9, true, false), 2.25, 0.0001, "heat is clamped at 5")
	_near(_tune.risk_multiplier(0, false, true), 1.25, 0.0001, "wet")
	_near(_tune.risk_multiplier(5, true, true), 2.25 * 1.25, 0.0001, "heat 5, wet")
	var e := _engine()
	e.mode = &"arcade"
	e.heat = 5
	e.police_los = true
	var b := e.add_stunt(&"wheelie", 2.0, &"clean", true)
	_near(b.xp, 50.0 * 2.25 * 1.25, 0.001, "wheelie at heat 5 in the wet")
	_check(b.heat == 5 and b.wet, "breakdown heat / wet")


func _case_bonus_and_bail() -> void:
	var e := _engine()
	e.mode = &"arcade"
	e.add_stunt(&"wheelie", 2.0)        # 50
	e.add_stunt(&"whip", 1.0, &"stomped")   # 420
	e.add_bonus(&"near_miss", _tune.near_miss_bonus_xp)
	_near(_tune.near_miss_bonus_xp, 150.0, 0.0001, "near-miss bonus")
	# (50 + 420) x (1.5 + 0.25 flow) + 150 flat
	_near(e.pot_xp(), 470.0 * 1.75 + 150.0, 0.01, "pot with a flat bonus")
	var lost := e.bail()
	_check(lost.xp == roundi(470.0 * 1.75 + 150.0), "bail() reports the lost pot: %s" % [lost])
	_check(e.is_empty() and e.pot_xp() == 0.0 and e.pot_cash() == 0.0, "pot survives a bail")
	var s := e.bank()
	_check(s.xp == 0 and s.cash == 0 and (s.stunt_ids as Array).is_empty(), "bank after a bail paid: %s" % [s])
	# Payout multiplier scales stunt cash only.
	e.reset()
	e.add_stunt(&"wheelie", 4.0)        # $40 x 2.5 arcade = $100
	e.add_bonus(&"time_trial", 0.0, 300)
	_near(e.pot_cash(2.0), 100.0 * 2.0 + 300.0, 0.01, "pot_cash(2.0)")
	s = e.bank(2.0, 6.0)
	_check(s.cash == 500 and s.bonus_cash == 300 and s.duration == 6.0, "bank(2.0): %s" % [s.cash])
	_check(s.stunt_ids == [&"wheelie", &"time_trial"], "stunt_ids: %s" % [s.stunt_ids])
	_check(s.by_discipline == {&"street_balance": 100}, "by_discipline: %s" % [s.by_discipline])


func _case_finisher() -> void:
	var e := _engine()
	e.mode = &"arcade"
	e.add_stunt(&"wheelie", 2.0)
	e.add_stunt(&"one_footer")
	_check(not e.finisher_due(), "finisher after two categories")
	e.add_stunt(&"air", 1.0)            # support stunt: no category credit
	_check(not e.finisher_due(), "plain air counted as a category")
	e.add_stunt(&"whip")
	_check(e.finisher_due(), "balance + leg + air: finisher not due")
	e.add_stunt(&"grind_5050", 1.0)
	e.add_stunt(&"leg_out_drift", 1.0)
	_check(e.category_count() == 5, "categories %d" % e.category_count())
	var s := e.bank()
	var f: Dictionary = s.finisher
	_check(not f.is_empty() and s.stunt_ids[-1] == &"combo_finisher", "no finisher entry")
	# 1200 x (1 + 0.25 x 2 extra categories) x combo
	_near(f.units, 1.5, 0.0001, "finisher scale")
	_near(f.xp, 1200.0 * 1.5 * s.multiplier, 0.01, "finisher XP")
	_check(f.xp >= 1200.0 and f.cash >= 500.0, "finisher under its floor")
	# Hybrid XP is shared between the tracks that took part.
	var total := 0
	for d: StringName in s.by_discipline:
		total += int(s.by_discipline[d])
	_check(absi(total - int(s.xp)) <= 4, "discipline XP %d vs total %d" % [total, s.xp])
	_check((s.by_discipline as Dictionary).size() == 4, "disciplines: %s" % [s.by_discipline])


# -------------------------------------------------------------- validator ---

func _case_validator() -> void:
	var v := ComboBankValidator.new(_cat)
	# Honest banks straight from the engine, across modes / tiers / heat.
	for mode: StringName in [&"realistic", &"arcade"]:
		for tier in [1, 2, 3, 4]:
			for heat in [0, 3, 5]:
				var e := _engine()
				e.mode = mode
				e.bike_tier = tier
				e.heat = heat
				e.police_los = heat > 0
				e.add_stunt(&"wheelie", 4.0, &"clean", true)
				e.add_stunt(&"whip", 1.0, &"stomped")
				e.add_stunt(&"can_can", 1.0, &"stomped")
				e.add_stunt(&"backflip", 2.0, &"stomped")
				e.add_stunt(&"grind_feeble", 1.5)
				e.add_bonus(&"near_miss", 150.0)
				var s := e.bank(1.0, 11.0)
				var r := v.validate(s.stunt_ids, s.duration, s.mode_tag, s.xp, s.cash, {"heat": heat, "bike_tier": tier})
				_check(r.ok, "honest bank refused (%s, tier %d, heat %d): %s %s" % [mode, tier, heat, r.reason, r.detail])
				_check(int(r.max_xp) < int(s.xp) * 6, "bound is loose: %d for %d" % [r.max_xp, s.xp])
	# A staled-out chain is accepted too.
	var e2 := _engine()
	for i in 5:
		e2.add_stunt(&"whip", 1.0, &"stomped")
	var s2 := e2.bank(1.0, 10.0)
	_check(v.validate(s2.stunt_ids, 10.0, "[SIM]", s2.xp, s2.cash, {"bike_tier": 2}).ok, "stale chain refused")

	var ids: Array = [&"wheelie", &"whip"]
	var ok := v.validate(ids, 6.0, "[SIM]", 100, 50, {"bike_tier": 2})
	_check(ok.ok and ok.reason == ComboBankValidator.OK, "plain claim refused: %s" % [ok])
	var cases := [
		["inflated XP", ids, 6.0, "[SIM]", int(ok.max_xp) + 1, 50, {"bike_tier": 2}, ComboBankValidator.R_XP],
		["inflated cash", ids, 6.0, "[SIM]", 100, int(ok.max_cash) + 1, {"bike_tier": 2}, ComboBankValidator.R_CASH],
		["empty list", [], 6.0, "[SIM]", 0, 0, {}, ComboBankValidator.R_EMPTY],
		["unknown stunt", [&"wheelie", &"moon_jump"], 6.0, "[SIM]", 10, 10, {}, ComboBankValidator.R_UNKNOWN],
		["bad mode", ids, 6.0, "[TURBO]", 10, 10, {}, ComboBankValidator.R_BAD_MODE],
		["negative duration", ids, -1.0, "[SIM]", 10, 10, {}, ComboBankValidator.R_BAD_DURATION],
		["absurd duration", ids, 99999.0, "[SIM]", 10, 10, {}, ComboBankValidator.R_BAD_DURATION],
		["negative claim", ids, 6.0, "[SIM]", -5, 10, {}, ComboBankValidator.R_NEGATIVE],
		["ten flips in a second", [&"backflip", &"frontflip", &"backflip", &"frontflip", &"backflip", &"frontflip", &"backflip", &"frontflip", &"backflip", &"frontflip", &"whip", &"scrub"], 0.5, "[SIM]", 10, 10, {}, ComboBankValidator.R_TOO_FAST],
		["finisher with two categories", [&"wheelie", &"whip", &"combo_finisher"], 6.0, "[SIM]", 10, 10, {}, ComboBankValidator.R_FINISHER],
		["two finishers", [&"wheelie", &"whip", &"one_footer", &"combo_finisher", &"combo_finisher"], 6.0, "[SIM]", 10, 10, {}, ComboBankValidator.R_FINISHER],
	]
	for c: Array in cases:
		var r := v.validate(c[1], c[2], c[3], c[4], c[5], c[6])
		_check(not r.ok and r.reason == c[7], "%s: got %s (%s)" % [c[0], r.reason, r.detail])
	var big: Array = []
	big.resize(v.max_stunts + 1)
	big.fill(&"wheelie")
	_check(v.validate(big, 600.0, "[SIM]", 1, 1).reason == ComboBankValidator.R_TOO_MANY, "oversized list accepted")
	# What the server knows bounds the claim: the same numbers pass at heat 5
	# and fail at heat 0; pass on tier 1 and fail on tier 2 (air stunt).
	var hot := v.validate([&"whip"], 2.0, "[SIM]", 1400, 100, {"heat": 5, "bike_tier": 2})
	var cold := v.validate([&"whip"], 2.0, "[SIM]", 1400, 100, {"heat": 0, "bike_tier": 2})
	_check(hot.ok and not cold.ok and cold.reason == ComboBankValidator.R_XP, "heat context: hot %s cold %s" % [hot.reason, cold.reason])
	var t1 := v.validate([&"whip"], 2.0, "[SIM]", 1000, 100, {"bike_tier": 1})
	var t2 := v.validate([&"whip"], 2.0, "[SIM]", 1000, 100, {"bike_tier": 2})
	_check(t1.ok and not t2.ok, "bike context: t1 %s t2 %s" % [t1.reason, t2.reason])
	# Arcade cash claimed under the SIM tag is refused.
	var e3 := _engine()
	e3.mode = &"arcade"
	e3.add_stunt(&"whip", 1.0, &"stomped")
	var s3 := e3.bank(1.0, 2.0)
	_check(v.validate(s3.stunt_ids, 2.0, "[ARCADE]", s3.xp, s3.cash, {"bike_tier": 2}).ok, "arcade whip refused")
	_check(v.validate(s3.stunt_ids, 2.0, "[SIM]", s3.xp, s3.cash, {"bike_tier": 2}).reason == ComboBankValidator.R_CASH, "arcade cash under the SIM tag accepted")
	# Per-second stunts are bounded by the duration.
	var long := v.validate([&"twelve_oclock"], 10.0, "[SIM]", 1800, 500, {"bike_tier": 2})
	var short := v.validate([&"twelve_oclock"], 2.0, "[SIM]", 1800, 500, {"bike_tier": 2})
	_check(long.ok and short.reason == ComboBankValidator.R_XP, "duration bound: long %s short %s" % [long.reason, short.reason])
	# Server-granted purse / payout multiplier.
	_check(not v.validate([&"wheelie"], 4.0, "[SIM]", 10, 900, {"bike_tier": 2}).ok, "purse without server context accepted")
	_check(v.validate([&"wheelie", &"pursuit_escape"], 4.0, "[SIM]", 10, 900, {"bike_tier": 2, "bonus_cash": 800, "cash_payout_multiplier": 2.0}).ok, "server-granted purse refused")
	_check(v.parse_mode(0) == &"realistic" and v.parse_mode(1) == &"arcade" and v.parse_mode("arcade") == &"arcade" and v.parse_mode(7) == &"", "parse_mode")
	_check(v.max_xp_per_second(&"realistic", 5, 4) > v.max_xp_per_second(&"arcade", 0, 2), "max_xp_per_second ordering")
	_near(v.max_xp_per_second(&"arcade", 0, 2), 120.0 * _tune.combo_multiplier_max() * 1.25, 0.01, "max XP/s, arcade tier 2 heat 0")


# ------------------------------------------------------------- grind rail ---

func _case_grind_rail() -> void:
	# Flat 10 m heading -Z at 1 m height, then 10 m dropping 15 deg.
	var drop := 10.0 * tan(deg_to_rad(15.0))
	var rail := GrindRail.from_points(PackedVector3Array([Vector3(0, 1, 0), Vector3(0, 1, -10), Vector3(0, 1.0 - drop, -20)]))
	rail.build_visual = false
	root.add_child(rail)
	_check(GrindRail.rail_count() == 1, "rail not registered")
	var out := {}
	var guard := Vector3(0.0, -0.3, 0.0)
	var vel := Vector3(0, 0, -8)
	var at := func(pos: Vector3, basis: Basis = Basis.IDENTITY) -> Transform3D: return Transform3D(basis, pos - basis * guard)
	_check(GrindRail.sample_all(at.call(Vector3(0.02, 1.03, -4)), vel, guard, false, out), "guard on the rail: no lock")
	_check(out[&"locked"] and out[&"pegs"] == 2, "level lock: %s" % [out])
	_near(rad_to_deg(out[&"slope"]), 0.0, 0.5, "flat section slope")
	_near(out[&"speed"], 8.0, 0.05, "speed along the rail")
	_near(rad_to_deg(out[&"tilt"]), 0.0, 0.5, "tilt, upright")
	# Riding it the other way gives the same slope sign convention (direction of travel).
	_check(GrindRail.sample_all(at.call(Vector3(0, 1, -15 ) + Vector3(0, -5.0 * tan(deg_to_rad(15.0)), 0)), vel, guard, false, out), "no lock on the down section")
	_near(rad_to_deg(out[&"slope"]), -15.0, 0.6, "down section slope")
	_check(GrindRail.sample_all(at.call(Vector3(0, 1, -15) + Vector3(0, -5.0 * tan(deg_to_rad(15.0)), 0), Basis(Vector3.UP, PI)), -vel, guard, false, out), "no lock riding up")
	_near(rad_to_deg(out[&"slope"]), 15.0, 0.6, "slope riding up the same section")
	# Leaned 25 deg on the rail: one peg (feeble).
	var lean := Basis(Vector3.FORWARD, deg_to_rad(25.0))
	_check(GrindRail.sample_all(at.call(Vector3(0, 1, -4), lean), vel, guard, false, out), "no lock when leaned")
	_near(absf(rad_to_deg(out[&"tilt"])), 25.0, 0.6, "tilt when leaned 25 deg")
	_check(out[&"pegs"] == 1, "leaned grind reports both pegs")
	# Near misses: wheels down, half a metre beside it, across it, too slow, past the end.
	_check(not GrindRail.sample_all(at.call(Vector3(0, 1, -4)), vel, guard, true, out), "locked with a wheel on the ground")
	_check(not GrindRail.sample_all(at.call(Vector3(0.5, 1, -4)), vel, guard, false, out) and not out[&"locked"], "locked 0.5 m beside the rail")
	_check(not GrindRail.sample_all(at.call(Vector3(0, 1, -4), Basis(Vector3.UP, deg_to_rad(80.0))), Vector3(-8, 0, 0), guard, false, out), "locked riding across the rail")
	_check(not GrindRail.sample_all(at.call(Vector3(0, 1, -4)), Vector3(0, 0, -0.2), guard, false, out), "locked at walking pace")
	_check(not GrindRail.sample_all(at.call(Vector3(0, 1, 3)), vel, guard, false, out), "locked 3 m before the rail starts")
	rail.free()
	_check(GrindRail.rail_count() == 0, "rail not unregistered")

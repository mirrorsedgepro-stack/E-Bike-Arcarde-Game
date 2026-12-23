extends SceneTree
## Headless test: rider level curve, discipline mastery, titles, the save
## section (round trip + migration of a save from before progression) and the
## dealership level gates in the Garage.
##
##   godot --headless --path game -s res://tests/progression_test.gd
##
## Exit code 0 = pass. Uses scratch saves (user://test_progression*.json).

const SAVE_PATH := "user://test_progression.json"
const OLD_SAVE_PATH := "user://test_progression_old.json"

var _failures := 0
var _checks := 0
var _save: Node
var _wallet: Node
var _tune: StuntTuning


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_save = root.get_node_or_null(^"/root/SaveGame")
	_wallet = root.get_node_or_null(^"/root/Wallet")
	if _save == null or _wallet == null:
		print("PROGRESSION TEST: FAIL - SaveGame / Wallet autoloads missing")
		quit(1)
		return
	_save.use_path(SAVE_PATH)     # FIRST: nothing below may touch the real save
	RiderProgression.reset_instance()
	_tune = StuntCatalog.shared().tuning
	for c: String in ["level_curve", "level_cap", "mastery_routing", "titles", "scorer_awards",
			"save_round_trip", "save_migration", "garage_gates"]:
		var before := _failures
		_save.use_path(SAVE_PATH)
		RiderProgression.reset_instance()
		call("_case_" + c)
		print("%s  %s" % ["PASS" if _failures == before else "FAIL", c])
	RiderProgression.reset_instance()
	_save.save_file()
	for path: String in [SAVE_PATH, SAVE_PATH + ".tmp", OLD_SAVE_PATH, OLD_SAVE_PATH + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	print("PROGRESSION TEST: %s (%d checks, %d failures)" % ["PASS" if _failures == 0 else "FAIL", _checks, _failures])
	quit(0 if _failures == 0 else 1)


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if not ok:
		_failures += 1
		print("    FAIL: ", what)


# ------------------------------------------------------------------ level ---

func _case_level_curve() -> void:
	var p := RiderProgression.new(_tune)
	# XP_next = 500 x Level^1.45
	var want := {1: 500, 2: 1366, 5: 5158, 10: 14092, 25: 53209, 49: 141174}
	for l: int in want:
		_check(p.xp_for_next(l) == roundi(500.0 * pow(l, 1.45)), "xp_for_next(%d) = %d, formula says %d" % [l, p.xp_for_next(l), roundi(500.0 * pow(l, 1.45))])
		_check(p.xp_for_next(l) == int(want[l]), "xp_for_next(%d) = %d, expected %d" % [l, p.xp_for_next(l), want[l]])
	_check(p.level == 1 and p.xp_total == 0 and p.level_progress() == 0.0, "fresh rider: level %d" % p.level)
	var ups: Array = []
	p.level_up.connect(func(l: int, unlocked: String) -> void: ups.append([l, unlocked]))
	p.add_xp(499)
	_check(p.level == 1 and p.xp_in_level == 499, "499 XP: level %d" % p.level)
	p.add_xp(1)
	_check(p.level == 2 and p.xp_in_level == 0 and ups.size() == 1 and ups[0][0] == 2, "500 XP: level %d, %s" % [p.level, ups])
	p.add_xp(1366 - 1)
	_check(p.level == 2, "one XP short of level 3: level %d" % p.level)
	p.add_xp(1)
	_check(p.level == 3, "1866 XP: level %d" % p.level)
	# Thresholds: total_xp_for_level(n) is exactly where level n starts.
	for l in [2, 6, 15, 25, 50]:
		var q := RiderProgression.new(_tune)
		var need := q.total_xp_for_level(l)
		q.add_xp(need - 1)
		_check(q.level == l - 1, "one XP below level %d: level %d" % [l, q.level])
		q.add_xp(1)
		_check(q.level == l, "at %d XP: level %d, expected %d" % [need, q.level, l])
	# Several levels in one bank: one level_up per level, gates carry their text.
	ups.clear()
	var r := RiderProgression.new(_tune)
	r.level_up.connect(func(l: int, unlocked: String) -> void: ups.append([l, unlocked]))
	r.add_xp(r.total_xp_for_level(7))
	_check(ups.size() == 6 and ups[0][0] == 2 and ups[-1][0] == 7, "level_up events: %s" % [ups])
	_check(str(ups[4][1]).contains("Tier 2") and str(ups[0][1]) == "", "gate text on level 6: %s" % [ups[4]])
	_check(r.max_tier() == 2 and r.tier_unlocked(2) and not r.tier_unlocked(3), "tiers at level 7")
	_check(int(r.next_gate().get("level", 0)) == 15, "next gate from level 7: %s" % [r.next_gate()])
	r.add_xp(0)
	r.add_xp(-50)
	_check(r.level == 7 and r.xp_total == r.total_xp_for_level(7), "zero / negative XP changed something")


func _case_level_cap() -> void:
	var p := RiderProgression.new(_tune)
	var top := p.total_xp_for_level(50)
	p.add_xp(top - 1)
	_check(p.level == 49 and not p.is_max_level(), "one XP below the cap: level %d" % p.level)
	p.add_xp(1)
	_check(p.level == 50 and p.is_max_level(), "level %d at the cap XP" % p.level)
	p.add_xp(5_000_000)
	_check(p.level == 50, "level %d past the cap" % p.level)
	_check(p.xp_for_next() == 0 and p.level_progress() == 1.0 and p.xp_in_level == 0, "cap readouts")
	_check(p.xp_total == top + 5_000_000, "XP total stops counting at the cap")
	_check(p.max_tier() == 4 and p.next_gate().is_empty(), "tier / next gate at the cap")


func _case_mastery_routing() -> void:
	# Every category of the catalog lands on the right track.
	var route := {&"balance": &"street_balance", &"air": &"mx_air", &"cornering": &"mx_air", &"leg": &"freestyle_leg", &"grind": &"rail_spot"}
	for cat: StringName in route:
		_check(_tune.discipline_of.get(cat, &"") == route[cat], "category %s -> %s" % [cat, _tune.discipline_of.get(cat, &"")])
	_check(RiderProgression.DISCIPLINES.size() == 4, "four mastery tracks")
	var catalog := StuntCatalog.shared()
	var per_stunt := {&"wheelie": &"street_balance", &"manual": &"street_balance", &"stoppie": &"street_balance",
		&"twelve_oclock": &"street_balance", &"whip": &"mx_air", &"scrub": &"mx_air", &"spin_360": &"mx_air",
		&"backflip": &"mx_air", &"frontflip": &"mx_air", &"leg_out_drift": &"mx_air",
		&"one_footer": &"freestyle_leg", &"no_footer": &"freestyle_leg", &"nac_nac": &"freestyle_leg",
		&"superman": &"freestyle_leg", &"grind_5050": &"rail_spot", &"grind_feeble": &"rail_spot", &"rail_transfer": &"rail_spot"}
	for id: StringName in per_stunt:
		var e := StuntScoringEngine.new(catalog)
		e.mode = &"arcade"
		e.add_stunt(id, 1.0)
		var s := e.bank()
		_check((s.by_discipline as Dictionary).keys() == [per_stunt[id]], "%s routed to %s" % [id, (s.by_discipline as Dictionary).keys()])
		_check(int(s.by_discipline[per_stunt[id]]) == int(s.xp), "%s discipline XP %s vs %s" % [id, s.by_discipline, s.xp])

	var p := RiderProgression.new(_tune)
	var ups: Array = []
	p.mastery_up.connect(func(d: StringName, l: int) -> void: ups.append([d, l]))
	_check(p.mastery_level(&"street_balance") == 0, "fresh mastery level")
	p.add_xp(399, {&"street_balance": 399})
	_check(p.mastery_level(&"street_balance") == 0 and ups.is_empty(), "399 mastery XP")
	p.add_xp(1, {&"street_balance": 1})
	_check(p.mastery_level(&"street_balance") == 1 and ups == [[&"street_balance", 1]], "400 mastery XP: %s" % [ups])
	_check(p.mastery_level(&"mx_air") == 0 and p.mastery_level(&"rail_spot") == 0, "XP leaked to another track")
	# Level 2 needs 400 x 2^1.4 more.
	var need2 := roundi(400.0 * pow(2.0, 1.4))
	_check(_tune.mastery_xp_for_next(1) == need2, "mastery_xp_for_next(1) = %d" % _tune.mastery_xp_for_next(1))
	p.add_xp(need2 - 1, {"street_balance": need2 - 1})      # String keys (after a JSON trip) work too
	_check(p.mastery_level(&"street_balance") == 1 and p.mastery_progress(&"street_balance") > 0.99, "one below mastery 2")
	p.add_xp(1, {&"street_balance": 1, &"no_such_track": 500})
	_check(p.mastery_level(&"street_balance") == 2, "mastery 2")
	_check(not p.mastery_xp.has(&"no_such_track"), "unknown discipline stored")
	p.add_xp(10_000_000, {&"rail_spot": 10_000_000})
	_check(p.mastery_level(&"rail_spot") == _tune.mastery_level_cap and p.mastery_progress(&"rail_spot") == 1.0, "mastery cap")
	_check(p.discipline_name(&"mx_air") == "MX Air / Flow" or p.discipline_name(&"mx_air") != "", "discipline name '%s'" % p.discipline_name(&"mx_air"))


func _case_titles() -> void:
	var p := RiderProgression.new(_tune)
	var got: Array = []
	p.title_unlocked.connect(func(id: StringName, text: String) -> void: got.append([id, text]))
	var to_cap := 0
	for l in _tune.mastery_level_cap:
		to_cap += _tune.mastery_xp_for_next(l)
	_check(p.active_title == "" and p.titles.is_empty(), "fresh rider has a title")
	p.add_xp(to_cap - 1, {&"street_balance": to_cap - 1})
	_check(got.is_empty(), "title one XP early: %s" % [got])
	p.add_xp(1, {&"street_balance": 1})
	_check(got == [[&"wheelie_king", "[WHEELIE KING]"]], "street balance mastery: %s" % [got])
	_check(p.active_title == "[WHEELIE KING]" and p.active_title_id == &"wheelie_king", "first title is worn: '%s'" % p.active_title)
	p.add_xp(to_cap, {&"mx_air": to_cap})
	p.add_xp(to_cap, {&"rail_spot": to_cap})
	_check(p.has_title(&"scrub_pro") and p.has_title(&"rail_shredder"), "titles: %s" % [p.titles])
	_check(p.title_text(&"scrub_pro") == "[SCRUB PRO]" and p.title_text(&"rail_shredder") == "[RAIL SHREDDER]", "title texts")
	_check(p.active_title == "[WHEELIE KING]", "a later title replaced the worn one")
	# Flagship title: XP banked on the tier 4 bike only.
	var flag: Dictionary = {}
	for t: Dictionary in _tune.titles:
		if t.has("flagship_xp"):
			flag = t
	_check(not flag.is_empty() and str(flag.text) == "[THYLACINE MASTER]", "flagship title: %s" % [flag])
	p.add_xp(int(flag.flagship_xp) * 2, {}, false)
	_check(not p.has_title(flag.id), "flagship title without riding the flagship")
	p.add_xp(int(flag.flagship_xp), {}, true)
	_check(p.has_title(flag.id), "flagship title not unlocked")
	_check(got.size() == 4, "title_unlocked fired %d times" % got.size())
	_check(p.set_active_title(flag.id) and p.active_title == "[THYLACINE MASTER]", "set_active_title")
	_check(not p.set_active_title(&"no_such_title") and p.active_title == "[THYLACINE MASTER]", "unknown title selected")
	_check(p.set_active_title(&"") and p.active_title == "", "clearing the title")
	var q := RiderProgression.new(_tune)
	_check(not q.set_active_title(&"wheelie_king"), "locked title selected")


## A banked combo lands in the shared progression object (and so in the save).
func _case_scorer_awards() -> void:
	var prog := RiderProgression.instance()
	_check(prog.level == 1 and prog.xp_total == 0, "scratch save does not start at level 1")
	var scorer := StuntScorer.new()
	scorer.autosave_on_bank = false
	scorer.bike_tier_override = 4
	root.add_child(scorer)
	scorer.engine.mode = &"realistic"
	scorer.engine.bike_tier = 4
	scorer.engine.add_stunt(&"twelve_oclock", 4.0)       # 120 x 4 x 1.5 x 1.25 = 900
	scorer._touch_combo()
	scorer.bank_now()
	_check(prog.xp_total == 900, "banked XP in progression: %d" % prog.xp_total)
	_check(prog.level == 2, "level after 900 XP: %d" % prog.level)
	_check(int(prog.mastery_xp[&"street_balance"]) == 900 and prog.flagship_xp == 900, "mastery %s flagship %d" % [prog.mastery_xp, prog.flagship_xp])
	# A forfeited combo awards nothing.
	scorer.engine.add_stunt(&"whip")
	scorer._touch_combo()
	scorer.forfeit(&"bail")
	_check(prog.xp_total == 900, "a bail awarded XP")
	# award_progression = false (remote players' scorers, tests).
	scorer.award_progression = false
	scorer.engine.add_stunt(&"whip")
	scorer._touch_combo()
	scorer.bank_now()
	_check(prog.xp_total == 900, "award_progression = false still awarded")
	scorer.free()


# ------------------------------------------------------------------- save ---

func _case_save_round_trip() -> void:
	var prog := RiderProgression.instance()
	var to_cap := 0
	for l in _tune.mastery_level_cap:
		to_cap += _tune.mastery_xp_for_next(l)
	prog.add_xp(60_000, {&"street_balance": to_cap, &"mx_air": 1234}, true)
	prog.add_xp(777, {&"freestyle_leg": 777})
	var level := prog.level
	var snapshot := prog.to_dict()
	_check(int(snapshot.version) == RiderProgression.SAVE_VERSION, "section version")
	_check(prog.active_title == "[WHEELIE KING]", "title before the reload")
	_wallet.deposit(1234, "test")
	var cash: int = _wallet.cash
	_check(_save.save_file(), "save_file() failed")
	var text := FileAccess.get_file_as_string(SAVE_PATH)
	_check(text.contains("\"progression\"") and text.contains("\"wheelie_king\""), "progression section not in the file")

	# Same object, reloaded from disk.
	prog.xp_total = 1
	_save.load_file()
	_check(prog.xp_total == 60_777 and prog.level == level, "after load_file(): %d XP, level %d" % [prog.xp_total, prog.level])
	# A brand-new object (next game start).
	RiderProgression.reset_instance()
	var again := RiderProgression.instance()
	_check(not is_same(again, prog), "reset_instance() kept the object")
	_check(again.to_dict() == snapshot, "round trip: %s vs %s" % [again.to_dict(), snapshot])
	_check(again.level == level and again.mastery_level(&"street_balance") == 10 and int(again.mastery_xp[&"mx_air"]) == 1234
			and int(again.mastery_xp[&"freestyle_leg"]) == 777 and again.flagship_xp == 60_000, "fields after the reload")
	_check(again.active_title == "[WHEELIE KING]" and again.has_title(&"thylacine_master"), "titles after the reload: %s '%s'" % [again.titles, again.active_title])
	_check(_wallet.cash == cash, "wallet after the reload")
	# Garbage in the section is survived.
	again.from_dict({"version": 1, "xp": -40, "mastery": "nope", "titles": ["wheelie_king", "hacked_title", 7], "active_title": "hacked_title"})
	_check(again.level == 1 and again.xp_total == 0 and again.titles.size() == 1 and again.titles[0] == &"wheelie_king" and again.active_title == "", "garbage section: level %d titles %s" % [again.level, again.titles])
	again.from_dict({"version": 99, "xp": 500, "future_field": true})
	_check(again.level == 2, "newer-version section not read")


## A save written before progression existed: wallet + garage + stats only.
func _case_save_migration() -> void:
	var old := {
		"wallet": {"cash": 48_250, "lifetime_earned": 91_000},
		"garage": {"version": 1, "active": "quokka_lx6", "bikes": {
			"bodgie_500": {"parts": [], "loadout": {}},
			"quokka_lx6": {"parts": ["lhrb_kit"], "loadout": {"brake_control": "lhrb_kit"}}}},
		"stats": {"best_wheelie_m": 212.5, "combos_banked": 37, "stunt_counts": {"wheelie": 90}},
	}
	var f := FileAccess.open(OLD_SAVE_PATH, FileAccess.WRITE)
	f.store_string(JSON.stringify(old))
	f.close()
	RiderProgression.reset_instance()
	_save.use_path(OLD_SAVE_PATH, false)
	_check(_wallet.cash == 48_250, "cash of the old save: %d" % _wallet.cash)
	var prog := RiderProgression.instance()
	_check(prog.level == 1 and prog.xp_total == 0 and prog.titles.is_empty(), "old save: level %d, %d XP" % [prog.level, prog.xp_total])
	for d in RiderProgression.DISCIPLINES:
		_check(prog.mastery_level(d) == 0, "old save: mastery %s" % d)
	var section: Dictionary = _save.get_section("progression")
	_check(int(section.get("version", 0)) == RiderProgression.SAVE_VERSION and int(section.get("xp", -1)) == 0, "section not written on migration: %s" % [section])
	_check(RiderProgression.migrate({}) == {"xp": 0, "mastery": {}, "flagship_xp": 0, "titles": [], "active_title": "", "version": 1}, "migrate({}): %s" % [RiderProgression.migrate({})])
	_check(RiderProgression.migrate({"version": 1, "xp": 5}).xp == 5, "migrate() touched a current section")
	# Bikes bought before the gates existed stay owned and usable.
	var garage := Garage.new()
	garage.level_gates = true
	root.add_child(garage)
	_check(garage.owns_bike(&"quokka_lx6") and garage.get_active_bike_id() == &"quokka_lx6", "old garage lost its tier 2 bike")
	_check(garage.owns_part(&"quokka_lx6", &"lhrb_kit"), "old garage lost a part")
	_check(not garage.can_buy_bike(&"esplanade_8").ok and garage.can_buy_bike(&"esplanade_8").code == &"level", "level 1 rider can buy another tier 2 bike")
	garage.free()
	# Saving and loading again keeps everything.
	_check(_save.save_file(), "save_file() failed")
	_save.load_file()
	_check(_wallet.cash == 48_250 and float(_save.get_section("stats").best_wheelie_m) == 212.5, "old data after re-saving")
	_check(int(_save.get_section("progression").version) == 1, "progression section after re-saving")


# ------------------------------------------------------------------ gates ---

func _case_garage_gates() -> void:
	var prog := RiderProgression.new(_tune)        # not bound to the save
	var garage := Garage.new()
	garage.level_gates = true
	garage.progression = prog
	root.add_child(garage)
	_wallet.deposit(5_000_000, "test")
	var catalog := garage.catalog
	# The spec's gates.
	_check(prog.level_for_tier(1) == 1 and prog.level_for_tier(2) == 6 and prog.level_for_tier(3) == 15 and prog.level_for_tier(4) == 25, "tier gates")
	var first := {}      # tier -> first bike id of that tier that is not owned
	for id: StringName in catalog.bike_order:
		var tier := int(catalog.bike(id).tier)
		_check(garage.required_level_for_bike(id) == (1 if id == BikeData.STARTER_BIKE else prog.level_for_tier(tier)), "required level of %s" % id)
		if not first.has(tier) and not garage.owns_bike(id):
			first[tier] = id
	_check(first.size() == 4, "a bike of every tier: %s" % [first])
	# Level 1: tier 1 only, with plenty of cash.
	for tier: int in [2, 3, 4]:
		var check := garage.can_buy_bike(first[tier])
		_check(not check.ok and check.code == &"level", "level 1 can buy tier %d (%s)" % [tier, check])
		_check(str(check.reason).contains("level %d" % prog.level_for_tier(tier)), "refusal text: %s" % check.reason)
		var cash: int = _wallet.cash
		_check(not garage.buy_bike(first[tier]) and not garage.owns_bike(first[tier]) and _wallet.cash == cash, "buy_bike went through below the gate")
	_check(garage.can_buy_bike(first[1]).ok and garage.buy_bike(first[1]), "tier 1 bike refused at level 1")
	# Level-gated parts on a tier 1 bike.
	for part: StringName in [&"pegs_waxed", &"scrape_bar_ti"]:
		_check(garage.required_level_for_part(part) == 15, "%s gate: %d" % [part, garage.required_level_for_part(part)])
		var c := garage.can_buy_part(first[1], part)
		_check(not c.ok and c.code == &"level", "%s at level 1: %s" % [part, c])
	# The gate sits next to the price: below the gate AND broke reports the level.
	var all_cash: int = _wallet.cash
	_wallet.spend(all_cash, "test")
	_check(garage.can_buy_bike(first[2]).code == &"level", "broke + below the gate: %s" % garage.can_buy_bike(first[2]).code)
	_wallet.deposit(all_cash, "test")

	# Level 5 -> 6: tier 2 and the left-hand rear brake.
	prog.add_xp(prog.total_xp_for_level(5))
	_check(prog.level == 5 and not garage.can_buy_bike(first[2]).ok, "tier 2 at level 5")
	prog.add_xp(prog.xp_for_next())
	_check(prog.level == 6 and garage.can_buy_bike(first[2]).ok and garage.buy_bike(first[2]), "tier 2 at level 6: %s" % [garage.can_buy_bike(first[2])])
	_check(garage.required_level_for_part(&"lhrb_kit") == 6 and garage.can_buy_part(first[2], &"lhrb_kit").ok, "left-hand rear brake at level 6: %s" % [garage.can_buy_part(first[2], &"lhrb_kit")])
	_check(garage.can_buy_part(first[2], &"pegs_waxed").code == &"level", "waxed pegs at level 6")
	_check(garage.can_buy_bike(first[3]).code == &"level", "tier 3 at level 6")
	# With cash short, an unlocked bike is refused for cash, not level.
	all_cash = _wallet.cash
	_wallet.spend(all_cash, "test")
	_check(garage.can_buy_bike(&"esplanade_8" if first[2] != &"esplanade_8" else &"quokka_lx6").code == &"cash", "unlocked but broke")
	_wallet.deposit(all_cash, "test")

	# Level 15: tier 3, waxed pegs, titanium scrape bar.
	prog.add_xp(prog.total_xp_for_level(15) - prog.xp_total - 1)
	_check(prog.level == 14 and garage.can_buy_bike(first[3]).code == &"level", "tier 3 at level 14")
	prog.add_xp(1)
	_check(prog.level == 15 and garage.buy_bike(first[3]), "tier 3 at level 15")
	for part: StringName in [&"pegs_waxed", &"scrape_bar_ti"]:
		_check(garage.buy_part(first[1], part), "%s at level 15: %s" % [part, garage.can_buy_part(first[1], part)])
	_check(garage.is_equipped(first[1], &"scrape_bar_ti") or garage.equip_part(first[1], &"scrape_bar_ti"), "titanium scrape bar does not fit")
	_check(garage.can_buy_bike(first[4]).code == &"level", "tier 4 at level 15")

	# Level 25: the flagship and its parts.
	prog.add_xp(prog.total_xp_for_level(25) - prog.xp_total)
	_check(prog.level == 25 and garage.buy_bike(first[4]), "tier 4 at level 25: %s" % [garage.can_buy_bike(first[4])])
	for part: StringName in [&"fork_pro_mx", &"shock_pro_mx", &"wrap_works_stripe", &"wrap_circuit_club"]:
		_check(garage.required_level_for_part(part) == 25, "%s gate %d" % [part, garage.required_level_for_part(part)])
		_check(garage.buy_part(first[4], part), "%s on the flagship: %s" % [part, garage.can_buy_part(first[4], part)])
	# Gates off (tests of the cash economy): everything is level 1.
	garage.level_gates = false
	_check(garage.required_level_for_bike(first[4]) == 1 and garage.required_level_for_part(&"pegs_waxed") == 1, "level_gates = false")
	# The catalog accepts the new slot / parts.
	var errors: PackedStringArray = catalog.validate()
	_check(errors.is_empty(), "garage catalog: %s" % [errors])
	garage.free()

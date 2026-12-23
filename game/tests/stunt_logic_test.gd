extends SceneTree
## Headless logic test for res://stunts (detector, scorer, combo economy, HUD smoke).
##
##   godot --headless --path game --import        # once, builds the class cache
##   godot --headless --path game -s res://tests/stunt_logic_test.gd
##
## Drives StuntScorer with scripted synthetic telemetry through a fake bike
## (group player_bike) and a fake rider (group player_rider). The save file is
## redirected to user://test_stunts.json, so the real save is never touched.
## Exit code 0 = all cases passed, 1 = at least one failed.

const DT := 1.0 / 120.0
const G := 9.81
const TEST_SAVE := "user://test_stunts.json"


class FakeBike:
	extends Node3D
	var linear_velocity := Vector3.ZERO
	var throttle := 0.5
	var telemetry: Dictionary = {}

	func _init() -> void:
		add_to_group(&"player_bike")
		cruise(0.0)

	func get_telemetry() -> Dictionary:
		return telemetry

	## Upright, both wheels down, rolling straight toward -Z at `speed` m/s.
	func cruise(speed: float) -> void:
		linear_velocity = Vector3(0.0, 0.0, -speed)
		transform.basis = Basis.IDENTITY
		position.y = 0.6
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"yaw_rate": 0.0, "drift_angle": 0.0, "accel_long": 0.0, "airborne": false,
			"air_time": 0.0, "landing_impact": 0.0, "tail_contact": false,
			"tail_scrape_speed": 0.0, "crashed": false, "crash_reason": 0,
			"front_grounded": true, "rear_grounded": true, "front_bottomed": false,
			"rear_bottomed": false, "front_slip_ratio": 0.0, "rear_slip_ratio": 0.0,
			"rear_surface": 0,
		}


class FakeRider:
	extends Node
	signal trick_started(trick: StringName)
	signal trick_completed(trick: StringName, hold_time: float, extension: float)
	signal bailed(reason: StringName)
	var state := {
		"trick": &"", "phase": 0, "extension": 0.0, "hold_time": 0.0,
		"feet_on_pegs": 2, "hands_on_bars": 2, "leg_out": 0.0,
	}

	func _init() -> void:
		add_to_group(&"player_rider")

	func get_trick_state() -> Dictionary:
		return state

	func pose(trick: StringName, phase: int, extension: float, hold: float = 0.0) -> void:
		var was: StringName = state.trick
		state.trick = trick
		state.phase = phase
		state.extension = extension
		state.hold_time = hold
		if trick != &"" and was == &"":
			trick_started.emit(trick)
		elif trick == &"" and was != &"":
			trick_completed.emit(was, hold, 1.0)


var _bike: FakeBike
var _rider: FakeRider
var _scorer: StuntScorer
var _save: Node
var _wallet: Node
var _failures := 0
var _case_ok := true

var _scored: Array = []      # [id, points, detail]
var _banked: Array = []      # [cash, score, multiplier]
var _lost: Array = []        # [score, reason]
var _landings: Array = []    # [quality, detail]
var _started: Array[StringName] = []
var _failed: Array[StringName] = []


func _initialize() -> void:
	# The root viewport only enters the tree after _initialize(); run on the
	# first idle frame so _ready() and global transforms work.
	_main.call_deferred()


func _main() -> void:
	_save = root.get_node_or_null(^"SaveGame")
	_wallet = root.get_node_or_null(^"Wallet")
	if _save == null or _wallet == null:
		print("FAIL: SaveGame / Wallet autoloads are not available")
		quit(1)
		return
	_save.use_path(TEST_SAVE)

	_bike = FakeBike.new()
	root.add_child(_bike)
	_scorer = StuntScorer.new()
	_scorer.autosave_on_bank = false
	root.add_child(_scorer)
	_scorer.set_physics_process(false)   # the test owns the clock
	_scorer.stunt_scored.connect(func(id: StringName, points: int, detail: Dictionary) -> void:
		_scored.append([id, points, detail]))
	_scorer.combo_banked.connect(func(cash: int, score: int, mult: float) -> void:
		_banked.append([cash, score, mult]))
	_scorer.combo_lost.connect(func(score: int, reason: StringName) -> void:
		_lost.append([score, reason]))
	_scorer.landing_judged.connect(func(quality: int, detail: Dictionary) -> void:
		_landings.append([quality, detail]))
	_scorer.detector.stunt_started.connect(func(id: StringName) -> void: _started.append(id))
	_scorer.detector.stunt_failed.connect(func(id: StringName, _why: StringName) -> void: _failed.append(id))

	for case_name: String in [
		"contract", "wheelie", "manual", "scrape", "stoppie", "air_straight", "backflip",
		"frontflip_double", "whip", "spin_360", "scrub", "landing_sketchy", "flicker",
		"flicker_in_wheelie", "trick_completed", "trick_bail", "rider_bail_signal",
		"slides", "near_miss", "combo_variety_and_staleness", "bank_cash", "crash_forfeits",
		"phase3_hooks", "stats_persist", "hud_smoke",
	]:
		_fresh()
		_case_ok = true
		call("_case_" + case_name)
		print("%s  %s" % ["PASS" if _case_ok else "FAIL", case_name])

	# Leave no test save behind and nothing dirty for the autoload to write.
	_save.use_path(TEST_SAVE, true)
	print("STUNT LOGIC TEST: %s (%d failure%s)" % [
		"PASS" if _failures == 0 else "FAIL", _failures, "" if _failures == 1 else "s"])
	quit(1 if _failures > 0 else 0)


# ----------------------------------------------------------------- harness ---

func _check(cond: bool, what: String) -> void:
	if not cond:
		_failures += 1
		_case_ok = false
		print("    FAIL: " + what)


func _near(value: float, expected: float, tol: float, what: String) -> void:
	_check(absf(value - expected) <= tol, "%s = %.3f, expected %.3f +- %.3f" % [what, value, expected, tol])


## New combo, new place, empty logs. No rider unless a case adds one.
func _fresh() -> void:
	_scorer.forfeit(&"test_reset")
	_scorer.banking_blocked = false
	_scorer.detector.reset()
	_bike.position = Vector3(0.0, 0.6, _bike.position.z - 100.0)
	_bike.cruise(10.0)
	_bike.throttle = 0.5
	if _rider != null:
		_rider.free()
		_rider = null
	_step(2)
	_scored.clear()
	_banked.clear()
	_lost.clear()
	_landings.clear()
	_started.clear()
	_failed.clear()


func _add_rider() -> void:
	_rider = FakeRider.new()
	root.add_child(_rider)


func _step(ticks: int = 1) -> void:
	for i in ticks:
		_bike.position += _bike.linear_velocity * DT
		_scorer._physics_process(DT)


func _seconds(s: float) -> void:
	_step(roundi(s / DT))


func _find(id: StringName) -> Array:
	for e: Array in _scored:
		if e[0] == id:
			return e
	return []


func _count(id: StringName) -> int:
	var n := 0
	for e: Array in _scored:
		if e[0] == id:
			n += 1
	return n


func _wheelie(seconds: float, speed: float, pitch_deg: float, tail: bool = false) -> void:
	var t := _bike.telemetry
	_bike.linear_velocity = Vector3(0.0, 0.0, -speed)
	t.speed = speed
	t.forward_speed = speed
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(pitch_deg)
	t.tail_contact = tail
	t.tail_scrape_speed = speed if tail else 0.0
	_seconds(seconds)
	t.front_grounded = true
	t.pitch_angle = 0.0
	t.tail_contact = false
	t.tail_scrape_speed = 0.0
	_seconds(0.3)   # past the gap grace: the wheelie is closed


func _stoppie(seconds: float, speed: float, pitch_deg: float, decel: float) -> void:
	var t := _bike.telemetry
	_bike.linear_velocity = Vector3(0.0, 0.0, -speed)
	t.speed = speed
	t.forward_speed = speed
	t.rear_grounded = false
	t.pitch_angle = -deg_to_rad(pitch_deg)
	t.accel_long = -decel
	_seconds(seconds)
	t.rear_grounded = true
	t.pitch_angle = 0.0
	t.accel_long = 0.0
	_seconds(0.3)


## Ballistic flight of `seconds` (take-off and landing at the same height) at
## `speed` m/s. `attitude` maps flight progress 0..1 to the bike basis; `tick`
## (optional) is called with the progress every tick. Ends at touchdown with
## both wheels down and `impact` m/s of landing impact; negative = flat-landing
## impact for that air time.
func _fly(seconds: float, speed: float, attitude: Callable = Callable(), tick: Callable = Callable(),
		impact: float = -1.0, settle: float = 0.6) -> void:
	var t := _bike.telemetry
	var n := roundi(seconds / DT)
	var vy0 := G * seconds * 0.5
	var y0 := _bike.position.y
	t.speed = speed
	t.forward_speed = speed
	t.front_grounded = false
	t.rear_grounded = false
	t.airborne = true
	for i in n:
		var time := (i + 1) * DT
		_bike.linear_velocity = Vector3(0.0, vy0 - G * time, -speed)
		if attitude.is_valid():
			_bike.transform.basis = attitude.call(float(i + 1) / n)
		if tick.is_valid():
			tick.call(float(i + 1) / n)
		t.air_time = time
		_step()
	_bike.position.y = y0
	_bike.linear_velocity = Vector3(0.0, 0.0, -speed)
	t.front_grounded = true
	t.rear_grounded = true
	t.airborne = false
	t.air_time = 0.0
	t.landing_impact = impact if impact >= 0.0 else G * seconds * 0.5
	var settle_ticks := roundi(settle / DT)
	for i in settle_ticks:
		_step()
		t.landing_impact *= 1.0 - minf(1.0, DT / 0.6)


# ------------------------------------------------------------------- cases ---

func _case_contract() -> void:
	_check(_scorer.is_in_group(&"stunt_scorer"), "scorer is not in group stunt_scorer")
	_check(root.get_tree().get_first_node_in_group(&"stunt_scorer") == _scorer, "group lookup failed")
	for sig: StringName in [&"stunt_scored", &"combo_banked", &"combo_lost"]:
		_check(_scorer.has_signal(sig), "missing signal %s" % sig)
	var s := _scorer.get_state()
	for key: String in ["combo_score", "multiplier", "combo_time_left", "active", "last_banked"]:
		_check(s.has(key), "get_state() lacks '%s'" % key)
	_check(s.combo_score is int and s.multiplier is float and s.combo_time_left is float
			and s.active is Array and s.last_banked is int, "get_state() value types")
	_check(s.combo_score == 0 and is_equal_approx(s.multiplier, 1.0), "idle state is not zero / x1")
	_check(_rider == null, "case expects no rider")   # scorer ran _fresh() without one


func _case_wheelie() -> void:
	_wheelie(4.0, 10.0, 60.0)
	var e := _find(&"wheelie")
	_check(not e.is_empty(), "no wheelie scored")
	_check(_started.has(&"wheelie"), "no stunt_started for the wheelie")
	if e.is_empty():
		return
	var d: Dictionary = e[2]
	_near(d.distance, 40.0, 0.15, "wheelie distance")
	_near(d.duration, 4.0, 0.02, "wheelie duration")
	_near(d.max_angle, 60.0, 0.01, "wheelie max angle")
	_near(d.avg_angle, 60.0, 0.01, "wheelie avg angle")
	_near(d.balance_time, 4.0, 0.02, "balance-point time")
	_near(d.twelve_time, 0.0, 0.001, "12 o'clock time")
	# 40 m x 2 x 1.6 (balance band) + 4 s x 15
	_near(e[1], 188.0, 2.0, "wheelie points")
	_check(_count(&"scrape") == 0, "scrape scored without tail contact")
	_check(_count(&"manual") == 0, "throttle-on wheelie counted as manual")

	# A 0.2 s front-wheel hop is not a wheelie.
	_scored.clear()
	_wheelie(0.2, 10.0, 30.0)
	_check(_count(&"wheelie") == 0, "0.2 s hop scored as a wheelie")


func _case_manual() -> void:
	_bike.throttle = 0.0
	_wheelie(3.0, 8.0, 40.0)
	var e := _find(&"manual")
	_check(not e.is_empty(), "coasting wheelie was not a manual")
	_check(_count(&"wheelie") == 0, "manual also scored as wheelie")
	if not e.is_empty():
		_near(e[2].distance, 24.0, 0.15, "manual distance")
		# 24 m x 2 x 1.0 (30..55 band) x 1.5
		_near(e[1], 72.0, 1.5, "manual points")


func _case_scrape() -> void:
	_wheelie(1.0, 10.0, 60.0)          # closes, then:
	_scored.clear()
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(80.0)
	_seconds(1.0)
	_check(_scorer.get_state().active.has(&"wheelie"), "wheelie not listed as active")
	t.tail_contact = true
	t.tail_scrape_speed = 10.0
	_seconds(1.5)
	_check(_scorer.get_state().active.has(&"scrape"), "scrape not listed as active")
	_check(_scorer.detector.scrape_active, "detector.scrape_active is false while scraping")
	t.tail_contact = false
	t.tail_scrape_speed = 0.0
	_seconds(0.5)
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(0.3)
	var w := _find(&"wheelie")
	var s := _find(&"scrape")
	_check(not w.is_empty() and not s.is_empty(), "wheelie + scrape not both scored")
	if w.is_empty() or s.is_empty():
		return
	_near(s[2].distance, 15.0, 0.15, "scrape distance")
	_near(w[2].scrape_distance, 15.0, 0.15, "wheelie.scrape_distance")
	_near(w[2].distance, 30.0, 0.15, "scrape wheelie distance")
	_near(w[2].twelve_time, 3.0, 0.02, "12 o'clock time")
	_near(s[1], 20.0 + 15.0 * 6.0, 1.5, "scrape points")


func _case_stoppie() -> void:
	_stoppie(1.0, 8.0, 25.0, 5.0)
	var e := _find(&"stoppie")
	_check(not e.is_empty(), "no stoppie scored")
	if not e.is_empty():
		_near(e[2].distance, 8.0, 0.1, "stoppie distance")
		_near(e[2].max_angle, 25.0, 0.01, "stoppie max angle")
		# 40 + 8 m x 8 + (25 - 10) x 2
		_near(e[1], 134.0, 1.5, "stoppie points")
	_check(_count(&"nose_wheelie") == 0, "braking stoppie classed as nose wheelie")
	_scored.clear()
	_stoppie(2.0, 6.0, 20.0, 0.0)
	_check(_count(&"nose_wheelie") == 1 and _count(&"stoppie") == 0, "coasting endo not a nose wheelie")


func _case_air_straight() -> void:
	_bike.cruise(12.0)
	_fly(1.0, 12.0)
	var e := _find(&"air")
	_check(not e.is_empty(), "no air scored")
	if not e.is_empty():
		_near(e[2].air_time, 1.0, 0.01, "air time")
		_near(e[2].height, G / 8.0, 0.05, "air height")     # g T^2 / 8
		_near(e[2].distance, 12.0, 0.15, "air distance")
	for id: StringName in [&"whip", &"scrub", &"backflip", &"frontflip", &"spin"]:
		_check(_count(id) == 0, "false %s on a straight jump" % id)
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.CLEAN,
			"flat 1 s jump landing should be clean: %s" % [_landings])
	_check(_count(&"clean_landing") == 1, "no clean-landing bonus")

	# A nose-up straight jump (pitched 30 deg the whole way) is still no whip.
	_scored.clear()
	_fly(0.8, 12.0, func(_p: float) -> Basis: return Basis(Vector3.RIGHT, deg_to_rad(30.0)))
	_check(_count(&"air") == 1 and _count(&"whip") == 0 and _count(&"backflip") == 0,
			"pitched straight jump mis-detected")


func _case_backflip() -> void:
	_bike.cruise(14.0)
	_fly(1.4, 14.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, TAU * p))
	var e := _find(&"backflip")
	_check(not e.is_empty(), "no backflip scored")
	if not e.is_empty():
		_check(e[2].rotations == 1 and e[2].quarter_turns == 4,
				"backflip count: %d rotations, %d quarter turns" % [e[2].rotations, e[2].quarter_turns])
		_near(e[2].degrees, 360.0, 1.0, "backflip degrees")
		_near(e[1], 600.0, 1.0, "backflip points")
	_check(_count(&"frontflip") == 0 and _count(&"whip") == 0 and _count(&"spin") == 0 and _count(&"scrub") == 0,
			"backflip also detected as something else")
	_check(_count(&"air") == 1, "backflip without air stunt")

	# 3/4 of a flip is not a flip.
	_scored.clear()
	_fly(1.0, 14.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, deg_to_rad(250.0) * p))
	_check(_count(&"backflip") == 0, "250 deg of rotation counted as a backflip")
	_check(_scorer.detector.flip_quarter_turns() == 3, "250 deg should read 3 quarter turns, got %d" % _scorer.detector.flip_quarter_turns())


func _case_frontflip_double() -> void:
	_bike.cruise(16.0)
	_fly(2.0, 16.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, -2.0 * TAU * p))
	var e := _find(&"frontflip")
	_check(not e.is_empty() and _count(&"backflip") == 0, "no frontflip / wrong direction")
	if not e.is_empty():
		_check(e[2].rotations == 2 and e[2].quarter_turns == 8, "double frontflip count %d" % e[2].rotations)
		_near(e[1], 750.0 * 2 * 1.5, 1.0, "double frontflip points")


func _case_whip() -> void:
	_bike.cruise(13.0)
	# Tail out to 50 deg (with the bike laid over 40 deg at the peak) and back.
	_fly(1.2, 13.0, func(p: float) -> Basis:
		var s := sin(PI * p)
		return Basis(Vector3.UP, deg_to_rad(50.0) * s) * Basis(Vector3.FORWARD, deg_to_rad(40.0) * s))
	var e := _find(&"whip")
	_check(not e.is_empty(), "no whip scored")
	if not e.is_empty():
		_near(e[2].max_angle, 50.0, 1.0, "whip max angle")
		_near(e[1], 80.0 + 30.0 * 4.0, 5.0, "whip points")
	_check(_count(&"scrub") == 0 and _count(&"spin") == 0, "whip also detected as scrub / spin")

	# Whipped out and NOT brought back: no whip, and the landing is not clean.
	_scored.clear()
	_landings.clear()
	_bike.telemetry.drift_angle = 0.0
	_fly(1.0, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, deg_to_rad(40.0) * p),
			func(p: float) -> void: _bike.telemetry.drift_angle = deg_to_rad(40.0) * p)
	_check(_count(&"whip") == 0, "unreturned whip scored")
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.SKETCHY,
			"sideways landing should be sketchy")
	_bike.telemetry.drift_angle = 0.0


func _case_spin_360() -> void:
	_bike.cruise(13.0)
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, -TAU * p))
	var e := _find(&"spin")
	_check(not e.is_empty(), "no spin scored")
	if not e.is_empty():
		_check(e[2].half_turns == 2 and e[2].degrees == 360, "spin: %d half turns" % e[2].half_turns)
		_check(e[2].direction == 1, "spin direction: clockwise expected")
		_near(e[1], 150.0 * 2 * 1.25, 1.0, "360 points")
	_check(_count(&"whip") == 0, "a 360 also counted as a whip")


func _case_scrub() -> void:
	_bike.cruise(15.0)
	# Low, fast jump: 0.5 s of air (0.31 m apex), laid over 55 deg right after
	# the lip and stood back up for the landing.
	_fly(0.5, 15.0, func(p: float) -> Basis:
		var s := sin(PI * minf(p * 1.6, 1.0))
		return Basis(Vector3.UP, deg_to_rad(25.0) * s) * Basis(Vector3.FORWARD, deg_to_rad(55.0) * s))
	var e := _find(&"scrub")
	_check(not e.is_empty(), "no scrub scored")
	if not e.is_empty():
		_near(e[2].max_lean, 55.0, 1.5, "scrub lean")
		_check(e[2].flatness > 0.7, "scrub flatness %.2f" % e[2].flatness)
	_check(_count(&"whip") == 0, "scrub also scored as a whip")

	# Same roll on a big floaty jump is not a scrub.
	_scored.clear()
	_fly(1.6, 15.0, func(p: float) -> Basis:
		return Basis(Vector3.FORWARD, deg_to_rad(55.0) * sin(PI * minf(p * 4.0, 1.0))))
	_check(_count(&"scrub") == 0, "high jump counted as a scrub")


func _case_landing_sketchy() -> void:
	_bike.cruise(12.0)
	_wheelie(2.0, 12.0, 50.0)                 # something in the pot first
	_fly(0.8, 12.0)                           # clean
	var m_clean: float = _scorer.get_state().multiplier
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.CLEAN, "first landing not clean")
	_landings.clear()
	# Hard landing with a bottom-out.
	_fly(0.8, 12.0, Callable(), Callable(), 9.0, 0.0)
	_bike.telemetry.rear_bottomed = true
	_step(3)
	_bike.telemetry.rear_bottomed = false
	_seconds(0.6)
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.SKETCHY, "hard landing not sketchy")
	if _landings.size() == 1:
		var flaws: PackedStringArray = _landings[0][1].flaws
		_check(flaws.has("hard") and flaws.has("bottom_out"), "flaws: %s" % [flaws])
	var m_after: float = _scorer.get_state().multiplier
	_check(m_after < m_clean, "sketchy landing did not cut the multiplier (%.2f -> %.2f)" % [m_clean, m_after])
	_check(_count(&"clean_landing") == 1, "clean bonus count %d (expected 1)" % _count(&"clean_landing"))
	_check(_lost.is_empty(), "sketchy landing forfeited the combo")


func _case_flicker() -> void:
	var t := _bike.telemetry
	for i in 5:
		_seconds(0.3)
		t.front_grounded = false
		t.rear_grounded = false
		t.airborne = true
		t.air_time = DT
		_step(2)
		t.front_grounded = true
		t.rear_grounded = true
		t.airborne = false
		t.air_time = 0.0
		t.landing_impact = 1.0
	_seconds(1.0)
	_check(_scored.is_empty(), "airborne flicker scored: %s" % [_scored])
	_check(_started.is_empty(), "airborne flicker started a stunt: %s" % [_started])
	_check(_landings.is_empty(), "airborne flicker produced a landing verdict")
	_check(not _scorer.is_combo_active(), "flicker opened a combo")


func _case_flicker_in_wheelie() -> void:
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(45.0)
	_seconds(1.0)
	t.rear_grounded = false     # rear skips over a lip for 2 ticks
	t.airborne = true
	_step(2)
	t.rear_grounded = true
	t.airborne = false
	_seconds(1.0)
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(0.3)
	_check(_count(&"wheelie") == 1, "flicker split the wheelie into %d" % _count(&"wheelie"))
	_check(_count(&"air") == 0, "flicker in a wheelie scored air")
	var e := _find(&"wheelie")
	if not e.is_empty():
		_near(e[2].distance, 20.0, 0.3, "wheelie distance across the flicker")


func _case_trick_completed() -> void:
	_add_rider()
	_bike.cruise(13.0)
	_fly(1.5, 13.0, Callable(), func(p: float) -> void:
		if p < 0.15:
			_rider.pose(&"", 0, 0.0)
		elif p < 0.3:
			_rider.pose(&"superman", 1, (p - 0.15) / 0.15)
		elif p < 0.7:
			_rider.pose(&"superman", 2, 1.0, (p - 0.3) * 1.5)
		elif p < 0.85:
			_rider.pose(&"superman", 3, 1.0 - (p - 0.7) / 0.15)
		else:
			_rider.pose(&"", 0, 0.0))
	var e := _find(&"superman")
	_check(not e.is_empty(), "completed superman not scored")
	if not e.is_empty():
		_near(e[2].hold_time, 0.6, 0.03, "superman hold time")
		_near(e[2].extension, 1.0, 0.01, "superman extension")
		_near(e[1], 350.0 * 1.6, 12.0, "superman points")
		_check(not e[2].in_wheelie, "air trick flagged in_wheelie")
	_check(_lost.is_empty(), "completed trick lost the combo")
	_check(_count(&"air") == 1 and _count(&"clean_landing") == 1, "air / clean landing missing after the trick")

	# A trick on the ground (no air, no wheelie) scores nothing.
	_scored.clear()
	_rider.pose(&"no_footer", 2, 1.0)
	_seconds(0.5)
	_rider.pose(&"", 0, 0.0)
	_seconds(0.2)
	_check(_count(&"no_footer") == 0, "trick while riding normally scored")


func _case_trick_bail() -> void:
	_add_rider()
	_bike.cruise(13.0)
	_wheelie(3.0, 13.0, 60.0)     # pot to lose
	var cash_before: int = _wallet.cash
	_check(_scorer.is_combo_active(), "no combo before the bail")
	_fly(1.0, 13.0, Callable(), func(p: float) -> void:
		if p > 0.3:
			_rider.pose(&"no_footer", 2, 1.0, (p - 0.3)))
	_check(_count(&"no_footer") == 0, "trick still extended at touchdown scored")
	_check(_failed.has(&"no_footer"), "no stunt_failed for the unfinished trick")
	_check(_lost.size() == 1, "bail did not forfeit the combo (%d combo_lost)" % _lost.size())
	if _lost.size() == 1:
		_check(_lost[0][1] == &"bail", "combo_lost reason %s" % _lost[0][1])
		_check(_lost[0][0] > 0, "combo_lost score %d" % _lost[0][0])
	_check(not _scorer.is_combo_active(), "combo still active after the bail")
	_rider.pose(&"", 0, 0.0)
	_seconds(4.0)
	_check(_banked.is_empty(), "something banked after a bail")
	_check(_wallet.cash == cash_before, "wallet changed after a bail")


func _case_rider_bail_signal() -> void:
	_add_rider()
	_wheelie(2.0, 10.0, 50.0)
	_check(_scorer.is_combo_active(), "no combo")
	_rider.bailed.emit(&"landed_mid_trick")
	_check(_lost.size() == 1 and _lost[0][1] == &"bail", "rider `bailed` signal did not forfeit")
	_rider.bailed.emit(&"crash")
	_check(_lost.size() == 1, "second bail emitted combo_lost with no combo")


func _case_slides() -> void:
	var t := _bike.telemetry
	# Burnout: rear spinning, bike nearly stationary.
	_bike.cruise(1.0)
	t = _bike.telemetry
	t.rear_slip_ratio = 3.0
	_seconds(2.0)
	t.rear_slip_ratio = 0.0
	_seconds(0.3)
	var b := _find(&"burnout")
	_check(not b.is_empty(), "no burnout scored")
	if not b.is_empty():
		_near(b[2].duration, 2.0, 0.02, "burnout duration")
		_near(b[1], 30.0, 0.5, "burnout points")

	# Drift on hardpack.
	_bike.cruise(12.0)
	t = _bike.telemetry
	t.drift_angle = deg_to_rad(25.0)
	t.rear_surface = 4
	_seconds(2.0)
	t.drift_angle = 0.0
	_seconds(0.3)
	var d := _find(&"drift")
	_check(not d.is_empty(), "no drift scored")
	if not d.is_empty():
		_near(d[2].distance, 24.0, 0.15, "drift distance")
		_near(d[2].max_angle, 25.0, 0.01, "drift angle")
		_check(d[2].on_dirt, "drift on hardpack not flagged on_dirt")
		_near(d[1], 24.0 * 3.0 * 1.25 * 0.8, 1.0, "drift points")

	# Leg-out drift needs the rider's leg out.
	_add_rider()
	_step(2)
	_rider.state.leg_out = 1.0
	t.drift_angle = -deg_to_rad(20.0)
	_seconds(1.5)
	t.drift_angle = 0.0
	_rider.state.leg_out = 0.0
	_seconds(0.3)
	_check(_count(&"leg_out_drift") == 1, "no leg-out drift")

	# A short twitch of drift angle is nothing.
	_scored.clear()
	t.drift_angle = deg_to_rad(30.0)
	_seconds(0.2)
	t.drift_angle = 0.0
	_seconds(0.3)
	_check(_scored.is_empty(), "0.2 s slide scored")


func _case_near_miss() -> void:
	_check(not _scorer.report_near_miss(3.0, 0.5), "slow pass counted as a near miss")
	_check(not _scorer.report_near_miss(20.0, 4.0), "wide pass counted as a near miss")
	_check(_scorer.report_near_miss(18.0, 0.75), "near miss rejected")
	var e := _find(&"near_miss")
	_check(not e.is_empty(), "near miss not scored")
	if not e.is_empty():
		# (50 + 10 x 3) x (1 + 0.5)
		_near(e[1], 120.0, 1.0, "near-miss points")
	_check(_scorer.is_combo_active(), "near miss did not open a combo")


func _case_combo_variety_and_staleness() -> void:
	var tb := _scorer.table
	_wheelie(4.0, 10.0, 60.0)
	_near(_scorer.get_state().multiplier, 1.0, 0.001, "multiplier after one stunt")
	_stoppie(1.0, 8.0, 25.0, 5.0)
	var m2: float = _scorer.get_state().multiplier
	_near(m2, 1.0 + tb.variety_mult_step + tb.chain_mult_step, 0.001, "multiplier after two different stunts")
	_wheelie(4.0, 10.0, 60.0)
	var m3: float = _scorer.get_state().multiplier
	_near(m3, 1.0 + tb.variety_mult_step + 2 * tb.chain_mult_step, 0.001, "multiplier after a repeat")
	_check(m3 - m2 < tb.variety_mult_step, "a repeated stunt raised the multiplier like a new one")
	_wheelie(4.0, 10.0, 60.0)
	_check(_count(&"wheelie") == 3, "expected 3 wheelies, got %d" % _count(&"wheelie"))
	if _count(&"wheelie") == 3:
		var pts: Array = []
		for e: Array in _scored:
			if e[0] == &"wheelie":
				pts.append(e[1])
		_near(pts[1], pts[0] * tb.staleness_factor, 1.5, "2nd wheelie staleness")
		_near(pts[2], pts[0] * tb.staleness_factor * tb.staleness_factor, 1.5, "3rd wheelie staleness")
		_check(pts[0] > pts[1] and pts[1] > pts[2], "repeats do not decay: %s" % [pts])
	# A third kind of stunt steps the multiplier again.
	var before: float = _scorer.get_state().multiplier
	_scorer.report_near_miss(15.0, 1.0)
	_near(_scorer.get_state().multiplier - before, tb.variety_mult_step + tb.chain_mult_step, 0.001, "variety step for a third stunt type")
	_check(_banked.is_empty(), "combo banked mid-chain")
	_check(_scorer.get_state().combo_time_left > 0.0, "no grace time left right after a stunt")


func _case_bank_cash() -> void:
	var tb := _scorer.table
	var cash_before: int = _wallet.cash
	var wallet_events: Array = []
	var on_cash := func(cash: int, delta: int, reason: String) -> void: wallet_events.append([cash, delta, reason])
	_wallet.cash_changed.connect(on_cash)
	_wheelie(4.0, 10.0, 60.0)       # 188
	_stoppie(1.0, 8.0, 25.0, 5.0)   # 134
	var raw_total := 0.0
	for e: Array in _scored:
		raw_total += float(e[2].raw_points) * float(e[2].staleness)
	var mult := 1.0 + tb.variety_mult_step + tb.chain_mult_step
	var expected := roundi(raw_total * mult * tb.cash_per_point)
	_near(raw_total, 322.0, 3.0, "combo points")
	_near(_scorer.get_state().combo_score, raw_total, 1.0, "state.combo_score")
	_check(_scorer.get_state().pending_cash == expected, "pending_cash %d vs %d" % [_scorer.get_state().pending_cash, expected])

	# Nothing is paid until the grace window has run out.
	_seconds(tb.combo_grace - 0.6)
	_check(_banked.is_empty(), "banked before the grace window ran out")
	_check(_wallet.cash == cash_before, "wallet paid before banking")
	_seconds(0.8)
	_check(_banked.size() == 1, "combo did not bank after the grace window (%d)" % _banked.size())
	if _banked.size() == 1:
		_check(_banked[0][0] == expected, "combo_banked cash %d, expected %d" % [_banked[0][0], expected])
		_near(_banked[0][2], mult, 0.001, "combo_banked multiplier")
		_near(_banked[0][1], raw_total, 1.0, "combo_banked score")
	_check(expected == roundi(500.0 * tb.cash_per_point), "expected payout for this combo is $%d, formula gave %d" % [roundi(500.0 * tb.cash_per_point), expected])
	_check(_wallet.cash == cash_before + expected, "wallet %d, expected %d" % [_wallet.cash, cash_before + expected])
	_check(wallet_events.size() == 1 and wallet_events[0][1] == expected and wallet_events[0][2] == "combo",
			"Wallet.cash_changed: %s" % [wallet_events])
	_check(_scorer.get_state().last_banked == expected, "state.last_banked")
	_check(_scorer.get_state().combo_score == 0 and not _scorer.is_combo_active(), "combo not cleared after banking")
	_check(_lost.is_empty(), "combo_lost on a clean bank")
	_wallet.cash_changed.disconnect(on_cash)

	# Timer is held while a stunt is in progress.
	_banked.clear()
	_wheelie(1.0, 10.0, 60.0)
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(60.0)
	_seconds(tb.combo_grace + 2.0)
	_check(_banked.is_empty(), "combo banked in the middle of a wheelie")
	_near(_scorer.get_state().combo_time_left, tb.combo_grace, 0.001, "grace timer held during a stunt")
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(tb.combo_grace + 0.5)
	_check(_banked.size() == 1, "combo did not bank after the held wheelie")


func _case_crash_forfeits() -> void:
	var cash_before: int = _wallet.cash
	_wheelie(4.0, 10.0, 60.0)
	_stoppie(1.0, 8.0, 25.0, 5.0)
	var pot: int = _scorer.get_state().combo_score
	_check(pot > 300, "pot before the crash: %d" % pot)
	# Crash in the middle of another wheelie (loop-out).
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(85.0)
	_seconds(1.0)
	t.crashed = true
	t.crash_reason = 3
	_step(3)
	_check(_lost.size() == 1, "crash did not emit combo_lost once (%d)" % _lost.size())
	if _lost.size() == 1:
		_check(_lost[0][0] == pot, "combo_lost score %d, pot was %d" % [_lost[0][0], pot])
		_check(_lost[0][1] == &"crash", "combo_lost reason %s" % _lost[0][1])
	_check(_count(&"wheelie") == 1, "the crashed wheelie scored")
	_check(_failed.has(&"wheelie"), "no stunt_failed for the crashed wheelie")
	_seconds(5.0)
	t.crashed = false
	t.crash_reason = 0
	_bike.cruise(10.0)
	_seconds(5.0)
	_check(_banked.is_empty(), "banked after a crash")
	_check(_wallet.cash == cash_before, "wallet changed after a crash (%d -> %d)" % [cash_before, _wallet.cash])
	_check(_scorer.get_state().combo_score == 0, "pot not cleared after the crash")

	# Crash on landing: the flight scores nothing that survives.
	_lost.clear()
	_bike.cruise(12.0)
	_fly(1.0, 12.0, Callable(), Callable(), 12.0, 0.0)
	_step(5)
	_bike.telemetry.crashed = true
	_bike.telemetry.crash_reason = 5
	_step(2)
	_check(_lost.size() == 1 and _lost[0][1] == &"crash", "landing crash did not forfeit")
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.CRASH, "landing verdict is not CRASH")
	_seconds(5.0)
	_check(_wallet.cash == cash_before, "wallet changed after a landing crash")

	# TrickBail (crash_reason 6, future core) reads as a bail.
	_bike.cruise(10.0)
	_seconds(0.5)
	_lost.clear()
	_wheelie(2.0, 10.0, 50.0)
	_bike.telemetry.crashed = true
	_bike.telemetry.crash_reason = 6
	_step(2)
	_check(_lost.size() == 1 and _lost[0][1] == &"bail", "crash_reason 6 did not forfeit as a bail")


func _case_phase3_hooks() -> void:
	var tb := _scorer.table
	var cash_before: int = _wallet.cash
	# Bonus cash rides in the pot and is lost with it.
	_scorer.add_unbanked_bonus(&"time_trial", 250)
	_check(_scorer.is_combo_active() and _scorer.get_state().bonus_cash == 250, "bonus not in the pot")
	_check(_wallet.cash == cash_before, "bonus paid before banking")
	_check(_scorer.forfeit(&"busted") == 0 and _lost.size() == 1 and _lost[0][1] == &"busted", "forfeit(reason)")
	_check(_wallet.cash == cash_before, "forfeited bonus was paid")

	# bank_now pays stunt cash (x payout multiplier) + bonus immediately.
	_wheelie(4.0, 10.0, 60.0)                        # 188 points, x1
	_scorer.add_unbanked_bonus(&"pursuit_escape", 400)
	var paid := _scorer.bank_now(2.0)
	_check(paid == roundi(188.0 * tb.cash_per_point * 2.0) + 400, "bank_now(2.0) paid %d" % paid)
	_check(_wallet.cash == cash_before + paid, "wallet after bank_now")
	_check(_scorer.bank_now() == 0, "bank_now with an empty pot paid")

	# banking_blocked (pursuit hold): the pot survives the grace window.
	_banked.clear()
	_scorer.banking_blocked = true
	_wheelie(2.0, 10.0, 50.0)
	_seconds(tb.combo_grace + 2.0)
	_check(_banked.is_empty() and _scorer.is_combo_active(), "banked while banking_blocked")
	_scorer.banking_blocked = false
	_step(2)
	_check(_banked.size() == 1, "did not bank once the hold was released")

	# No banking while crashed.
	_scorer.add_unbanked_bonus(&"x", 10)
	_bike.telemetry.crashed = true
	_step(1)
	_check(_scorer.bank_now() == 0, "bank_now paid while crashed")
	_bike.telemetry.crashed = false


func _case_stats_persist() -> void:
	_wheelie(5.0, 10.0, 60.0)     # 50 m
	_bike.cruise(12.0)
	_fly(1.2, 12.0)
	_seconds(_scorer.table.combo_grace + 0.5)
	_check(_banked.size() == 1, "nothing banked")
	var cash: int = _wallet.cash
	var stats: Dictionary = _scorer.get_stats()
	_check(float(stats.get("best_wheelie_m", 0.0)) >= 49.9, "best_wheelie_m %s" % [stats.get("best_wheelie_m")])
	_check(_save.save_file(), "save_file() failed")

	_save.load_file()             # fresh Dictionaries from disk
	var loaded: Dictionary = _save.get_section("stats")
	_check(not is_same(loaded, stats), "load_file() returned the same Dictionary")
	_near(float(loaded.get("best_wheelie_m", 0.0)), float(stats.best_wheelie_m), 0.001, "best_wheelie_m after reload")
	_check(float(loaded.get("best_wheelie_m", 0.0)) >= 49.9, "best wheelie lost on reload")
	_check(float(loaded.get("longest_air_s", 0.0)) >= 1.19, "longest_air_s after reload")
	_check(int(loaded.get("best_combo_score", 0)) > 0, "best_combo_score after reload")
	_check(int(loaded.get("combos_banked", 0)) >= 1, "combos_banked after reload")
	var counts: Dictionary = loaded.get("stunt_counts", {})
	_check(int(counts.get("wheelie", 0)) >= 1 and int(counts.get("air", 0)) >= 1, "stunt_counts after reload: %s" % [counts])
	_check(_wallet.cash == cash, "wallet cash after reload %d vs %d" % [_wallet.cash, cash])

	# The scorer keeps counting into the reloaded section.
	var before := int(counts.get("wheelie", 0))
	_wheelie(1.0, 10.0, 60.0)
	_check(int(_save.get_section("stats").stunt_counts.wheelie) == before + 1, "counts did not continue after reload")
	_check(float(_save.get_section("stats").best_wheelie_m) >= 49.9, "shorter wheelie overwrote the record")


func _case_hud_smoke() -> void:
	var hud := StuntHud.new()
	root.add_child(hud)
	hud.set_scorer(_scorer)
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(61.5)
	_seconds(4.35)
	hud._process(0.1)
	hud._process(0.1)
	_check(hud._live_label.text.begins_with("WHEELIE  43 m  61"), "live line: '%s'" % hud._live_label.text)
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(0.3)
	hud._process(0.1)
	_check(hud._panel.visible, "combo panel hidden during a combo")
	_check(hud._feed_label.text.contains("WHEELIE  +"), "feed: '%s'" % hud._feed_label.text)
	_check(hud._score_label.text.contains("x1.0"), "score line: '%s'" % hud._score_label.text)
	_seconds(_scorer.table.combo_grace + 0.2)
	hud._process(0.1)
	_check(hud._popup_label.text.begins_with("BANKED  +$"), "popup: '%s'" % hud._popup_label.text)
	_check(hud._cash_label.text == "$%s" % StuntHud._thousands(_wallet.cash), "cash label '%s'" % hud._cash_label.text)
	_wheelie(1.0, 10.0, 60.0)
	_bike.telemetry.crashed = true
	_step(2)
	hud._process(0.1)
	_check(hud._popup_label.text == "COMBO LOST", "popup after crash: '%s'" % hud._popup_label.text)
	_bike.telemetry.crashed = false
	_check(StuntHud._thousands(1234567) == "1,234,567" and StuntHud._thousands(-1200) == "-1,200" and StuntHud._thousands(7) == "7", "thousands separator")
	hud.free()

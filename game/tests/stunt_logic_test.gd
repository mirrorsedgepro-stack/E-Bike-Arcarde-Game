extends SceneTree
## Headless logic test for res://stunts (detector, scorer, combo economy, HUD smoke).
##
##   godot --headless --path game --import        # once, builds the class cache
##   godot --headless --path game -s res://tests/stunt_logic_test.gd
##
## Detector events are checked on the detector's own signals (`_find`,
## `_count`); what they paid on StuntScorer.stunt_scored (`_xp`). Every stunt
## of the catalog has a positive case and a near-miss negative one. The
## formula itself is covered by stunt_scoring_test.gd.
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
	var rear_brake := 0.0
	var front_brake := 0.0
	## The grind controller contract (game/grind): get_grind_state().
	var grind_state := {"grinding": false}

	var telemetry: Dictionary = {}

	func get_grind_state() -> Dictionary:
		return grind_state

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

	## RiderRig.get_stance_state(): the wheelie stance being held.
	var stance := {"id": &"", "mirror": false, "phase": 0, "extension": 0.0, "hold_time": 0.0, "time": 0.0}

	func get_stance_state() -> Dictionary:
		return stance

	func hold_stance(id: StringName, held: float = 1.0) -> void:
		stance.id = id
		stance.phase = 2 if id != &"" else 0
		stance.extension = 1.0 if id != &"" else 0.0
		stance.hold_time = held if id != &"" else 0.0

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

var _ended: Array = []       # detector: [id, 0, detail]
var _scored: Array = []      # scorer: [id, xp, detail]
var _rejected: Array = []    # scorer: [id, reason]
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
	_scorer.detector.stunt_ended.connect(func(id: StringName, detail: Dictionary) -> void:
		_ended.append([id, 0, detail]))
	_scorer.stunt_rejected.connect(func(id: StringName, why: StringName) -> void: _rejected.append([id, why]))
	_scorer.detector.stunt_started.connect(func(id: StringName) -> void: _started.append(id))
	_scorer.detector.stunt_failed.connect(func(id: StringName, _why: StringName) -> void: _failed.append(id))

	for case_name: String in [
		"contract", "wheelie", "manual", "scrape", "stoppie", "air_straight", "backflip",
		"frontflip_double", "whip", "spin_360", "scrub", "landing_sketchy", "flicker",
		"flicker_in_wheelie", "trick_completed", "trick_bail", "rider_bail_signal",
		"slides", "near_miss", "twelve_oclock", "leg_tricks", "grinds", "combo_finisher",
		"style_stances", "combo_variety_and_staleness", "bank_cash", "crash_forfeits",
		"phase3_hooks", "stats_persist", "hud_smoke", "placement_voids",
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
	_scorer.engine.reset()
	_bike.grind_state = {"grinding": false}
	_bike.rear_brake = 0.0
	_bike.front_brake = 0.0
	_bike.transform.basis = Basis.IDENTITY
	_bike.position = Vector3(0.0, 0.6, _bike.position.z - 100.0)
	_bike.cruise(10.0)
	_bike.throttle = 0.5
	if _rider != null:
		_rider.free()
		_rider = null
	# (the jump to a new place voids stunts until the bike has rolled for
	# StuntScorer.VOID_SETTLE seconds: ride that out before the case starts)
	_step(2 + ceili(StuntScorer.VOID_SETTLE / DT))
	_ended.clear()
	_scored.clear()
	_rejected.clear()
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


## First detector event with this id ([id, 0, detail]) or [].
func _find(id: StringName) -> Array:
	for e: Array in _ended:
		if e[0] == id:
			return e
	return []


func _count(id: StringName) -> int:
	var n := 0
	for e: Array in _ended:
		if e[0] == id:
			n += 1
	return n


## XP the scorer paid for the first scored stunt with this id (before the
## combo multiplier), -1 when it was not scored.
func _xp(id: StringName) -> float:
	for e: Array in _scored:
		if e[0] == id:
			return float(e[2].get("xp", e[1]))
	return -1.0


func _scored_count(id: StringName) -> int:
	var n := 0
	for e: Array in _scored:
		if e[0] == id:
			n += 1
	return n


func _clear_events() -> void:
	_ended.clear()
	_scored.clear()
	_rejected.clear()
	_landings.clear()


## A lip: `seconds` on the ground climbing at `vy` m/s (what the ramp face
## gives the bike before it leaves the ground).
func _lip(vy: float, speed: float, seconds: float = 0.2) -> void:
	_bike.linear_velocity = Vector3(0.0, vy, -speed)
	_seconds(seconds)


## KNOWN_ISSUES W6: a bike that is put somewhere, frozen or held is not doing
## a stunt, however long it hangs there with its wheels off the ground.
func _case_placement_voids() -> void:
	var t := _bike.telemetry
	# 1. held a few centimetres above the ground for 4 s, then let go
	t.front_grounded = false
	t.rear_grounded = false
	_bike.linear_velocity = Vector3.ZERO
	_seconds(4.0)
	_check(_scorer.is_voided(), "a bike hanging still in the air is not voided")
	_bike.cruise(10.0)
	_seconds(4.0)
	_check(_scored.is_empty() and _banked.is_empty() and _ended.is_empty(),
			"held in the air, then released: scored %s banked %s" % [_scored, _banked])
	# 2. teleported while in a real flight: the flight does not count
	_lip(4.0, 12.0)
	t.front_grounded = false
	t.rear_grounded = false
	for i in 60:
		_bike.linear_velocity.y -= G * DT
		_step()
	_bike.position += Vector3(3.0, 0.0, 0.0)             # 3 m sideways in one tick
	for i in 60:
		_bike.linear_velocity.y -= G * DT
		_step()
	_bike.cruise(12.0)
	_seconds(4.0)
	_check(_scored.is_empty() and _banked.is_empty(), "teleported mid-flight: scored %s banked %s" % [_scored, _banked])
	# 3. put into the air by a reset and falling for 2 s onto the ground: no air stunt
	_bike.position += Vector3(0.0, 0.0, -50.0)
	_bike.linear_velocity = Vector3(0.0, 0.0, -10.0)
	t.front_grounded = false
	t.rear_grounded = false
	for i in 240:
		_bike.linear_velocity.y -= G * DT
		_step()
	_bike.cruise(10.0)
	_seconds(4.0)
	_check(_scored.is_empty() and _banked.is_empty(), "dropped in by a respawn: scored %s banked %s" % [_scored, _banked])
	# 4. the scorer still works afterwards: a real jump pays
	_fly(1.0, 12.0)
	_seconds(4.0)
	_check(not _scored.is_empty(), "a real jump after all that did not score")
	# 5. the pot earned before a reset is kept, the stunt in progress is not
	_check(not _banked.is_empty(), "the jump's combo was not banked")


## Sets what the bike's grind controller reports (get_grind_state()).
func _rail(grinding: bool, rail: StringName = &"rail_a", stance: StringName = &"fifty_fifty", roll_error_deg: float = 0.0,
		segments: int = 0, transferred: bool = false, kind: StringName = &"flat") -> void:
	var g := _bike.grind_state
	if grinding and (not g.get("grinding", false) or g.get("rail_id", &"") != rail):
		g["distance_m"] = 0.0
		g["time"] = 0.0
	g["grinding"] = grinding
	g["rail_id"] = rail
	g["spot_id"] = &"test_spot"
	g["material"] = &"stainless"
	g["kind"] = kind
	g["stance"] = stance
	g["speed"] = 8.0
	g["roll_error_deg"] = roll_error_deg
	g["segments_crossed"] = segments
	g["transferred"] = transferred
	var t := _bike.telemetry
	t.front_grounded = not grinding
	t.rear_grounded = not grinding


## `seconds` on the rail: the controller's own distance / time count up.
func _grind_for(seconds: float) -> void:
	for i in roundi(seconds / DT):
		_bike.grind_state["distance_m"] = float(_bike.grind_state.get("distance_m", 0.0)) + 8.0 * DT
		_bike.grind_state["time"] = float(_bike.grind_state.get("time", 0.0)) + DT
		_step()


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
	_bike.front_brake = 0.6 if decel > 0.0 else 0.0
	_seconds(seconds)
	t.rear_grounded = true
	t.pitch_angle = 0.0
	t.accel_long = 0.0
	_bike.front_brake = 0.0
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


## Wheelie stances are low-pay style on the wheelie seconds (M_style).
func _case_style_stances() -> void:
	var tune := _scorer.catalog.tuning
	_add_rider()
	_step(2)
	_check(tune.style_modifiers.size() == 5 and is_equal_approx(tune.style_multiplier_max(), 1.25), "style table: %s" % [tune.style_modifiers])
	# The whole wheelie in a seat stander: 4 s x 25 XP/s x 1.5 (realistic) x 1.25.
	_rider.hold_stance(&"seat_stander")
	_wheelie(4.0, 10.0, 60.0)
	_rider.hold_stance(&"")
	var xp := _xp(&"wheelie")
	_check(xp > 150.0 * 1.22 and xp <= 150.0 * 1.25 + 0.5, "seat-stander wheelie paid %.1f XP (plain 150, x1.25 = 187.5)" % xp)
	var detail: Dictionary = _scored[0][2] if not _scored.is_empty() else {}
	_check(detail.get("style_id", &"") == &"seat_stander" and float(detail.get("style", 1.0)) > 1.22 and float(detail.get("style_seconds", 0.0)) > 3.5,
			"style detail: %s / %s / %s" % [detail.get("style_id"), detail.get("style"), detail.get("style_seconds")])
	_check(float((detail.get("breakdown", {}) as Dictionary).get("style", 1.0)) > 1.22, "breakdown has no style factor")
	_check(_scorer.get_state().style == 1.0 and _scorer.get_state().style_id == &"", "live style after the wheelie: %s" % _scorer.get_state().style)

	# Half of it in a foot drag: time-weighted, 1 + 0.10 x 2 / 4.
	_fresh()
	_add_rider()
	_step(2)
	var t := _bike.telemetry
	_bike.linear_velocity = Vector3(0.0, 0.0, -10.0)
	t.speed = 10.0
	t.forward_speed = 10.0
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(60.0)
	_seconds(2.0)
	_rider.hold_stance(&"foot_drag")
	_seconds(1.0)
	_check(is_equal_approx(_scorer.get_state().style, 1.10) and _scorer.get_state().style_id == &"foot_drag", "live style while dragging a foot: %s" % _scorer.get_state().style)
	_seconds(1.0)
	_rider.hold_stance(&"")
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(0.3)
	_near(_xp(&"wheelie"), 150.0 * 1.05, 1.0, "half a wheelie in a foot drag")

	# A stance that was only just taken (below style_min_hold_s) pays nothing.
	_fresh()
	_add_rider()
	_step(2)
	_rider.hold_stance(&"side_saddle", tune.style_min_hold_s * 0.5)
	_wheelie(4.0, 10.0, 60.0)
	_rider.hold_stance(&"")
	_near(_xp(&"wheelie"), 150.0, 1.0, "wheelie under a stance not yet held")
	# An unknown stance id is no style.
	_fresh()
	_add_rider()
	_step(2)
	_rider.hold_stance(&"handstand")
	_wheelie(4.0, 10.0, 60.0)
	_rider.hold_stance(&"")
	_near(_xp(&"wheelie"), 150.0, 1.0, "wheelie under an unknown stance")
	# Style left over from a wheelie never reaches another kind of stunt.
	_fresh()
	_add_rider()
	_step(2)
	_rider.hold_stance(&"seat_stander")
	_rail(true)
	_grind_for(2.0)
	_rail(false)
	_seconds(1.0)
	_rider.hold_stance(&"")
	for e: Array in _scored:
		_check(not (e[2] as Dictionary).has("style"), "%s took a style multiplier" % e[0])
	_check(_scored_count(&"grind_5050") == 1, "the 50-50 of the style case was not scored (%s)" % [_scored])


func _case_wheelie() -> void:
	_wheelie(4.0, 10.0, 60.0)
	var e := _find(&"wheelie")
	_check(not e.is_empty(), "no wheelie detected")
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
	_near(d.paid_time, 4.0, 0.02, "wheelie paid time")
	_near(d.band_time, 0.0, 0.001, "time inside the 25-55 band at 60 deg")
	# 4 s x 25 XP/s x 1.5 (realistic)
	_near(_xp(&"wheelie"), 150.0, 1.0, "wheelie XP")
	_check(_count(&"scrape") == 0, "scrape without tail contact")
	_check(_count(&"manual") == 0, "throttle-on wheelie counted as manual")

	# A 0.2 s front-wheel hop is not a wheelie.
	_clear_events()
	_wheelie(0.2, 10.0, 30.0)
	_check(_count(&"wheelie") == 0, "0.2 s hop detected as a wheelie")

	# Near misses: front barely up (20 deg) or slower than 10 km/h pays nothing.
	_clear_events()
	_wheelie(3.0, 10.0, 20.0)
	_check(_count(&"wheelie") == 1 and _xp(&"wheelie") < 0.0, "20 deg wheelie paid %.1f" % _xp(&"wheelie"))
	_clear_events()
	_wheelie(3.0, 2.5, 40.0)     # 9 km/h
	_check(_xp(&"wheelie") < 0.0, "9 km/h wheelie paid %.1f" % _xp(&"wheelie"))
	_clear_events()
	_wheelie(3.0, 10.0, 40.0)
	_near(_find(&"wheelie")[2].band_time, 3.0, 0.02, "band time at 40 deg")


func _case_manual() -> void:
	_bike.throttle = 0.0
	_wheelie(3.0, 8.0, 40.0)
	var e := _find(&"manual")
	_check(not e.is_empty(), "coasting wheelie was not a manual")
	_check(_count(&"wheelie") == 0, "manual also detected as wheelie")
	if not e.is_empty():
		_near(e[2].distance, 24.0, 0.15, "manual distance")
		# 3 s x 40 XP/s x 1.5
		_near(_xp(&"manual"), 180.0, 1.5, "manual XP")
	# Near miss: a whiff of throttle (5 %) is a wheelie, not a manual.
	_clear_events()
	_bike.throttle = 0.05
	_wheelie(3.0, 8.0, 40.0)
	_check(_count(&"manual") == 0 and _count(&"wheelie") == 1, "5 %% throttle counted as a manual")


func _case_scrape() -> void:
	_wheelie(1.0, 10.0, 60.0)          # closes, then:
	_clear_events()
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(60.0)
	_seconds(1.0)
	_check(_scorer.get_state().active.has(&"wheelie"), "wheelie not listed as active")
	t.tail_contact = true
	t.tail_scrape_speed = 10.0
	_seconds(1.5)
	_check(_scorer.get_state().active.has(&"scrape"), "scrape not listed as active")
	_check(_scorer.detector.scrape_active, "detector.scrape_active is false while scraping")
	_check(not _scorer.detector.twelve_active, "a 60 deg scrape read as 12 o'clock")
	t.tail_contact = false
	t.tail_scrape_speed = 0.0
	_seconds(0.5)
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(0.3)
	var w := _find(&"wheelie")
	var s := _find(&"scrape")
	_check(not w.is_empty() and not s.is_empty(), "wheelie + scrape not both detected")
	if w.is_empty() or s.is_empty():
		return
	_near(s[2].distance, 15.0, 0.15, "scrape distance")
	_near(w[2].scrape_distance, 15.0, 0.15, "wheelie.scrape_distance")
	_near(w[2].distance, 30.0, 0.15, "scrape wheelie distance")
	_check(_count(&"twelve_oclock") == 0, "12 o'clock at 60 deg")
	_check(_xp(&"scrape") < 0.0, "a plain scrape is measured, not paid")


func _case_twelve_oclock() -> void:
	var t := _bike.telemetry
	# 2 s at 80 deg with the scrape bar down on asphalt, rear brake feathered.
	_bike.rear_brake = 0.2
	_wheelie(2.0, 10.0, 80.0, true)
	var e := _find(&"twelve_oclock")
	_check(not e.is_empty(), "no 12 o'clock detected")
	_check(_started.has(&"twelve_oclock"), "no stunt_started for 12 o'clock")
	if not e.is_empty():
		_near(e[2].paid_time, 2.0, 0.02, "12 o'clock time")
		_near(e[2].brake_fraction, 1.0, 0.01, "brake fraction")
		# 2 s x 120 XP/s x 1.5
		_near(_xp(&"twelve_oclock"), 360.0, 3.0, "12 o'clock XP")
	# The scraping time is not also paid as a standard wheelie.
	_check(_xp(&"wheelie") < 0.0, "12 o'clock time also paid as wheelie: %.1f" % _xp(&"wheelie"))

	# Near misses: 70 deg; no brake feathering; scraping on gravel; no contact.
	_clear_events()
	_wheelie(2.0, 10.0, 70.0, true)
	_check(_count(&"twelve_oclock") == 0, "70 deg counted as 12 o'clock")
	_clear_events()
	_bike.rear_brake = 0.0
	_wheelie(2.0, 10.0, 80.0, true)
	_check(_count(&"twelve_oclock") == 0, "12 o'clock without the rear brake")
	_check(_failed.has(&"twelve_oclock"), "no stunt_failed for the unbraked 12 o'clock")
	_near(_find(&"wheelie")[2].paid_time, 2.0, 0.02, "an unbraked 12 o'clock falls back to wheelie time")
	_clear_events()
	_bike.rear_brake = 0.2
	t.tail_surface = 5
	_wheelie(2.0, 10.0, 80.0, true)
	_check(_count(&"twelve_oclock") == 0, "12 o'clock scraping on gravel")
	t.tail_surface = 0
	_clear_events()
	_scorer.engine.reset()
	_wheelie(2.0, 10.0, 80.0, false)
	_check(_count(&"twelve_oclock") == 0, "12 o'clock without the scrape bar down")
	_near(_xp(&"wheelie"), 2.0 * 25.0 * 1.5, 1.5, "an 80 deg wheelie without scraping pays as a standard wheelie")


func _case_stoppie() -> void:
	_stoppie(1.0, 8.0, 30.0, 5.0)
	var e := _find(&"stoppie")
	_check(not e.is_empty(), "no stoppie detected")
	if not e.is_empty():
		_near(e[2].distance, 8.0, 0.1, "stoppie distance")
		_near(e[2].max_angle, 30.0, 0.01, "stoppie max angle")
		_near(e[2].paid_time, 1.0, 0.02, "stoppie paid time")
		# 1 s x 65 XP/s x 1.5
		_near(_xp(&"stoppie"), 97.5, 1.5, "stoppie XP")
	_check(_count(&"nose_wheelie") == 0, "braking stoppie classed as nose wheelie")
	_clear_events()
	_stoppie(2.0, 6.0, 20.0, 0.0)
	_check(_count(&"nose_wheelie") == 1 and _count(&"stoppie") == 0, "coasting endo not a nose wheelie")
	# Near miss: rear lifted only 20 deg pays nothing.
	_check(_scored.is_empty(), "20 deg endo paid: %s" % [_scored])
	_clear_events()
	_stoppie(1.0, 8.0, 24.0, 5.0)
	_check(_count(&"stoppie") == 1 and _xp(&"stoppie") < 0.0, "24 deg stoppie paid")


func _case_air_straight() -> void:
	_bike.cruise(12.0)
	_fly(1.0, 12.0)
	var e := _find(&"air")
	_check(not e.is_empty(), "no air detected")
	if not e.is_empty():
		_near(e[2].air_time, 1.0, 0.01, "air time")
		_near(e[2].height, G / 8.0, 0.05, "air height")     # g T^2 / 8
		_near(e[2].distance, 12.0, 0.15, "air distance")
	for id: StringName in [&"whip", &"scrub", &"backflip", &"frontflip", &"spin", &"spin_360"]:
		_check(_count(id) == 0, "false %s on a straight jump" % id)
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.CLEAN,
			"flat 1 s jump landing should be clean: %s" % [_landings])
	if _landings.size() == 1:
		_check(_landings[0][1].grade == &"stomped", "level landing on flat ground should be STOMPED: %s" % _landings[0][1].grade)
	# 1 s x 20 XP/s x 1.5 (mode) x 1.5 (stomped)
	_near(_xp(&"air"), 45.0, 0.6, "air XP")

	# A nose-up straight jump (pitched 30 deg the whole way) is still no whip,
	# and 30 deg off the slope is a clean landing, not a stomped one.
	_clear_events()
	_fly(0.8, 12.0, func(_p: float) -> Basis: return Basis(Vector3.RIGHT, deg_to_rad(30.0)))
	_check(_count(&"air") == 1 and _count(&"whip") == 0 and _count(&"backflip") == 0,
			"pitched straight jump mis-detected")
	_check(_landings.size() == 1 and _landings[0][1].grade == &"clean", "30 deg nose-up landing graded %s" % [_landings])
	_near(_landings[0][1].slope_error, 30.0, 0.5, "slope error of the nose-up landing")

	# Landing on a 20 deg down-slope with the nose 18 deg down: matched = stomped.
	_clear_events()
	_bike.telemetry["rear_contact_normal"] = Vector3(0.0, cos(deg_to_rad(20.0)), -sin(deg_to_rad(20.0)))
	_fly(0.8, 12.0, func(_p: float) -> Basis: return Basis(Vector3.RIGHT, -deg_to_rad(18.0)))
	_check(_landings.size() == 1 and _landings[0][1].grade == &"stomped", "slope-matched landing graded %s" % [_landings])
	_bike.telemetry.erase("rear_contact_normal")
	_bike.transform.basis = Basis.IDENTITY

	# 0.3 s hop: an air event, but below the 0.4 s it needs to pay.
	_clear_events()
	_fly(0.3, 12.0)
	_check(_count(&"air") == 1 and _xp(&"air") < 0.0, "0.3 s hop paid")


func _case_backflip() -> void:
	_bike.cruise(14.0)
	_fly(1.4, 14.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, TAU * p))
	var e := _find(&"backflip")
	_check(not e.is_empty(), "no backflip detected")
	if not e.is_empty():
		_check(e[2].rotations == 1 and e[2].quarter_turns == 4,
				"backflip count: %d rotations, %d quarter turns" % [e[2].rotations, e[2].quarter_turns])
		_near(e[2].degrees, 360.0, 1.0, "backflip degrees")
		# 950 x 1.5 (stomped) x 1.5 (realistic)
		_near(_xp(&"backflip"), 2137.5, 1.0, "backflip XP")
	_check(_count(&"frontflip") == 0 and _count(&"whip") == 0 and _count(&"spin") == 0 and _count(&"scrub") == 0,
			"backflip also detected as something else")
	_check(_count(&"air") == 1, "backflip without air stunt")

	# 3/4 of a flip is not a flip.
	_clear_events()
	_fly(1.0, 14.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, deg_to_rad(250.0) * p))
	_check(_count(&"backflip") == 0, "250 deg of rotation counted as a backflip")
	_check(_scorer.detector.flip_quarter_turns() == 3, "250 deg should read 3 quarter turns, got %d" % _scorer.detector.flip_quarter_turns())

	# Over-rotated by 45 deg: a full turn, but the landing does not match the slope.
	_clear_events()
	_failed.clear()
	_bike.transform.basis = Basis.IDENTITY
	_fly(1.4, 14.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, deg_to_rad(405.0) * p))
	_check(_count(&"backflip") == 0, "over-rotated flip (45 deg off the slope) counted")
	_check(_failed.has(&"backflip"), "no stunt_failed for the mismatched flip landing")
	_bike.transform.basis = Basis.IDENTITY


func _case_frontflip_double() -> void:
	_bike.cruise(16.0)
	_fly(2.0, 16.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, -2.0 * TAU * p))
	var e := _find(&"frontflip")
	_check(not e.is_empty() and _count(&"backflip") == 0, "no frontflip / wrong direction")
	if not e.is_empty():
		_check(e[2].rotations == 2 and e[2].quarter_turns == 8, "double frontflip count %d" % e[2].rotations)
		# 950 x 2 rotations x 1.5 x 1.5
		_near(_xp(&"frontflip"), 4275.0, 2.0, "double frontflip XP")
	# 300 deg forward is not a frontflip.
	_clear_events()
	_fly(1.2, 16.0, func(p: float) -> Basis: return Basis(Vector3.RIGHT, -deg_to_rad(300.0) * p))
	_check(_count(&"frontflip") == 0, "300 deg counted as a frontflip")
	_bike.transform.basis = Basis.IDENTITY


func _case_whip() -> void:
	_bike.cruise(13.0)
	# Tail out to 65 deg (with the bike laid over 40 deg at the peak) and back.
	_fly(1.2, 13.0, func(p: float) -> Basis:
		var s := sin(PI * p)
		return Basis(Vector3.UP, deg_to_rad(65.0) * s) * Basis(Vector3.FORWARD, deg_to_rad(40.0) * s))
	var e := _find(&"whip")
	_check(not e.is_empty(), "no whip detected")
	if not e.is_empty():
		_near(e[2].max_angle, 65.0, 1.0, "whip max angle")
		# 280 x 1.5 x 1.5
		_near(_xp(&"whip"), 630.0, 1.0, "whip XP")
	_check(_count(&"scrub") == 0 and _count(&"spin") == 0, "whip also detected as scrub / spin")

	# A roll-only whip (bike laid 60 deg flat, no yaw) counts too.
	_clear_events()
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.FORWARD, deg_to_rad(60.0) * sin(PI * p)))
	_check(_count(&"whip") == 1, "roll-only whip not detected")

	# Near miss: thrown 50 deg is not a whip.
	_clear_events()
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, deg_to_rad(50.0) * sin(PI * p)))
	_check(_count(&"whip") == 0, "50 deg whip counted")

	# Whipped out and NOT brought back: no whip, and the landing is not clean.
	_clear_events()
	_bike.telemetry.drift_angle = 0.0
	_fly(1.0, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, deg_to_rad(70.0) * p),
			func(p: float) -> void: _bike.telemetry.drift_angle = deg_to_rad(40.0) * p)
	_check(_count(&"whip") == 0, "unreturned whip detected")
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.SKETCHY,
			"sideways landing should be sketchy")
	_bike.telemetry.drift_angle = 0.0
	_bike.transform.basis = Basis.IDENTITY


func _case_spin_360() -> void:
	_bike.cruise(13.0)
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, -TAU * p))
	var e := _find(&"spin")
	_check(not e.is_empty(), "no spin detected")
	if not e.is_empty():
		_check(e[2].half_turns == 2 and e[2].degrees == 360, "spin: %d half turns" % e[2].half_turns)
		_check(e[2].direction == 1, "spin direction: clockwise expected")
		_check(e[2].full_360, "spin not flagged as a landed 360")
	var f := _find(&"spin_360")
	_check(not f.is_empty(), "no 360 detected")
	if not f.is_empty():
		_near(f[2].landing_error, 0.0, 1.0, "360 landing error")
		# 600 x 1.5 x 1.5, and the 180s are not paid on top
		_near(_xp(&"spin_360"), 1350.0, 1.0, "360 XP")
	_check(_xp(&"spin") < 0.0, "the 360 was also paid as 180 spins")
	_check(_count(&"whip") == 0, "a 360 also counted as a whip")

	# Near miss: 400 deg of yaw = landed 40 deg off the travel vector. No 360;
	# it pays as two 180s.
	_clear_events()
	_failed.clear()
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, -deg_to_rad(400.0) * p))
	_check(_count(&"spin_360") == 0, "360 landed 40 deg off counted")
	_check(_failed.has(&"spin_360"), "no stunt_failed for the crooked 360")
	_check(_xp(&"spin") > 0.0, "crooked 360 did not pay as 180 spins")
	# A 180 alone.
	_bike.transform.basis = Basis.IDENTITY
	_seconds(0.2)
	_clear_events()
	_fly(1.0, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, -PI * p))
	_check(_count(&"spin") == 1 and _count(&"spin_360") == 0, "180 mis-detected: %s" % [_ended])
	_bike.transform.basis = Basis.IDENTITY


func _case_scrub() -> void:
	_bike.cruise(15.0)
	# A lip that throws the bike up at 5 m/s (1.27 m ballistic apex), but the
	# rider lays it over 60 deg right off the lip and leaves at 2.45 m/s:
	# 0.5 s of air, 0.31 m apex, stood back up for the landing.
	_lip(5.0, 15.0)
	_fly(0.5, 15.0, func(p: float) -> Basis:
		var s := sin(PI * minf(p * 1.6, 1.0))
		return Basis(Vector3.UP, deg_to_rad(25.0) * s) * Basis(Vector3.FORWARD, deg_to_rad(60.0) * s))
	var e := _find(&"scrub")
	_check(not e.is_empty(), "no scrub detected")
	if not e.is_empty():
		_near(e[2].max_lean, 60.0, 1.5, "scrub lean")
		_near(e[2].expected_height, 25.0 / 19.62, 0.05, "apex predicted from the lip speed")
		_check(e[2].apex_ratio < 0.3, "scrub apex ratio %.2f" % e[2].apex_ratio)
		_check(e[2].exit_speed_ratio > 0.95, "scrub exit speed ratio %.2f" % e[2].exit_speed_ratio)
		# 500 x 1.5 x 1.5
		_near(_xp(&"scrub"), 1125.0, 1.0, "scrub XP")
	_check(_count(&"whip") == 0, "scrub also detected as a whip")

	# Near miss 1: same lay-over, but the bike flies the full ballistic arc.
	_clear_events()
	_fly(1.0, 15.0, func(p: float) -> Basis:
		return Basis(Vector3.FORWARD, deg_to_rad(60.0) * sin(PI * minf(p * 4.0, 1.0))))
	_check(_count(&"scrub") == 0, "full-height jump counted as a scrub")
	# Near miss 2: low off the lip, but only laid over 45 deg.
	_clear_events()
	_lip(5.0, 15.0)
	_fly(0.5, 15.0, func(p: float) -> Basis:
		return Basis(Vector3.FORWARD, deg_to_rad(45.0) * sin(PI * minf(p * 1.6, 1.0))))
	_check(_count(&"scrub") == 0, "45 deg lay-over counted as a scrub")
	# Near miss 3: flat enough, but too late (peak roll 0.4 s after the lip).
	_clear_events()
	_lip(8.0, 15.0)
	_fly(0.8, 15.0, func(p: float) -> Basis:
		return Basis(Vector3.FORWARD, deg_to_rad(60.0) * maxf(sin(PI * (p - 0.35) / 0.3), 0.0) if p < 0.65 else 0.0))
	_check(_count(&"scrub") == 0, "late lay-over counted as a scrub")
	_bike.transform.basis = Basis.IDENTITY


func _case_landing_sketchy() -> void:
	_bike.cruise(12.0)
	_wheelie(2.0, 12.0, 50.0)                 # something in the pot first
	_fly(0.8, 12.0)                           # stomped
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.CLEAN, "first landing not clean")
	var first := _xp(&"air")
	_near(first, 0.8 * 20.0 * 1.5 * 1.5, 0.6, "stomped air XP")
	_landings.clear()
	_scored.clear()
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
		_check(_landings[0][1].grade == &"sketchy", "grade %s" % _landings[0][1].grade)
	# Second air in a row: 0.65 fresh, x0.5 for the sketchy landing.
	_near(_xp(&"air"), 0.8 * 20.0 * 1.5 * 0.5 * 0.65, 0.5, "sketchy air XP")
	var b: Dictionary = _scored[0][2].breakdown
	_near(b.landing, 0.5, 0.001, "breakdown.landing after a sketchy landing")
	_check(_lost.is_empty(), "sketchy landing forfeited the combo")
	_check(_scorer.get_last_landing_grade() == &"sketchy", "get_last_landing_grade()")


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
	_check(_ended.is_empty() and _scored.is_empty(), "airborne flicker scored: %s" % [_ended])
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
	_check(_count(&"air") == 0, "flicker in a wheelie detected air")
	var e := _find(&"wheelie")
	if not e.is_empty():
		_near(e[2].distance, 20.0, 0.3, "wheelie distance across the flicker")


## Scripted rider pose over a flight: out from `out_at`, held, back by `back_at`
## (flight progress 0..1).
func _trick_flight(trick: StringName, seconds: float, out_at: float = 0.15, back_at: float = 0.8) -> void:
	var ramp := 0.12
	_fly(seconds, 13.0, Callable(), func(p: float) -> void:
		if p < out_at:
			_rider.pose(&"", 0, 0.0)
		elif p < out_at + ramp:
			_rider.pose(trick, 1, (p - out_at) / ramp)
		elif p < back_at - ramp:
			_rider.pose(trick, 2, 1.0, (p - out_at - ramp) * seconds)
		elif p < back_at:
			_rider.pose(trick, 3, (back_at - p) / ramp)
		else:
			_rider.pose(&"", 0, 0.0))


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
	_check(not e.is_empty(), "completed superman not detected")
	if not e.is_empty():
		_near(e[2].hold_time, 0.6, 0.03, "superman hold time")
		_near(e[2].extension, 1.0, 0.01, "superman extension")
		_check(not e[2].in_wheelie, "air trick flagged in_wheelie")
		# 550 x 1.5 (stomped) x 1.5 (realistic); paid once the landing is judged
		_near(_xp(&"superman"), 1237.5, 1.0, "superman XP")
		_check(_stunt_of(&"superman") == &"superman", "detail.stunt of the superman: '%s'" % _stunt_of(&"superman"))
	_check(_lost.is_empty(), "completed trick lost the combo")
	_check(_count(&"air") == 1 and _landings.size() == 1, "air / landing missing after the trick")

	# A trick on the ground (no air, no wheelie) is nothing.
	_clear_events()
	_rider.pose(&"no_footer", 2, 1.0)
	_seconds(0.5)
	_rider.pose(&"", 0, 0.0)
	_seconds(0.2)
	_check(_count(&"no_footer") == 0, "trick while riding normally detected")


func _case_leg_tricks() -> void:
	_add_rider()
	_bike.cruise(13.0)
	# One-footer: 0.7 s of air (> 0.4 s), foot back before impact.
	_trick_flight(&"one_footer", 0.7)
	_near(_xp(&"one_footer"), 80.0 * 1.5 * 1.5, 1.0, "one-footer XP")
	# ... in a 0.36 s hop it does not pay.
	_clear_events()
	_trick_flight(&"one_footer", 0.36, 0.05, 0.7)
	_check(_xp(&"one_footer") < 0.0, "one-footer in a 0.36 s hop paid")
	_check(_rejected.has([&"one_footer", &"air_too_short"]) or _count(&"one_footer") == 0, "short one-footer not rejected: %s" % [_rejected])

	# No-footer and can-can pay as the same stunt (second one is stale).
	_clear_events()
	_trick_flight(&"no_footer", 0.9)
	_near(_xp(&"no_footer"), 160.0 * 1.5 * 1.5, 1.0, "no-footer XP")
	_clear_events()
	_trick_flight(&"can_can", 0.9)
	_near(_xp(&"can_can"), 160.0 * 1.5 * 1.5 * 0.65, 1.0, "can-can XP (same stunt as the no-footer, 2nd in a row)")
	_check(_stunt_of(&"can_can") == &"no_footer", "can-can pays as '%s', not the no_footer row" % _stunt_of(&"can_can"))
	# Strict peg return: feet back only 0.05 s before touchdown = sketchy.
	_clear_events()
	_trick_flight(&"no_footer", 1.0, 0.15, 0.95)
	_check(_landings.size() == 1 and _landings[0][1].grade == &"sketchy" and (_landings[0][1].flaws as PackedStringArray).has("late_feet"),
			"late foot snap not sketchy: %s" % [_landings])

	# Nac-nac needs 0.8 s of air; heel clicker is the same row.
	_clear_events()
	_scorer.engine.reset()
	_trick_flight(&"nac_nac", 1.0)
	_near(_xp(&"nac_nac"), 300.0 * 1.5 * 1.5, 1.0, "nac-nac XP")
	_clear_events()
	_trick_flight(&"nac_nac", 0.7, 0.1, 0.75)
	_check(_count(&"nac_nac") == 1 and _xp(&"nac_nac") < 0.0, "nac-nac in 0.7 s of air paid")
	_check(_rejected.has([&"nac_nac", &"air_too_short"]), "short nac-nac not rejected: %s" % [_rejected])
	_clear_events()
	_scorer.engine.reset()
	_trick_flight(&"heel_clicker", 1.0)
	_check(_stunt_of(&"heel_clicker") == &"nac_nac", "heel clicker pays as '%s', not the nac_nac row" % _stunt_of(&"heel_clicker"))

	# Superman / seat grab needs 1.3 s.
	_clear_events()
	_scorer.engine.reset()
	_trick_flight(&"seat_grab", 1.5)
	_near(_xp(&"seat_grab"), 550.0 * 1.5 * 1.5, 1.0, "seat-grab XP")
	_clear_events()
	_trick_flight(&"superman", 1.1)
	_check(_xp(&"superman") < 0.0 and _rejected.has([&"superman", &"air_too_short"]), "superman in 1.1 s of air paid")


func _case_trick_bail() -> void:
	_add_rider()
	_bike.cruise(13.0)
	_wheelie(3.0, 13.0, 60.0)     # pot to lose
	var cash_before: int = _wallet.cash
	_check(_scorer.is_combo_active(), "no combo before the bail")
	_fly(1.0, 13.0, Callable(), func(p: float) -> void:
		if p > 0.3:
			_rider.pose(&"no_footer", 2, 1.0, (p - 0.3)))
	_check(_count(&"no_footer") == 0, "trick still extended at touchdown detected")
	_check(_failed.has(&"no_footer"), "no stunt_failed for the unfinished trick")
	_check(_lost.size() == 1, "bail did not forfeit the combo (%d combo_lost)" % _lost.size())
	if _lost.size() == 1:
		_check(_lost[0][1] == &"bail", "combo_lost reason %s" % _lost[0][1])
		_check(_lost[0][0] > 0, "combo_lost score %d" % _lost[0][0])
	_check(not _scorer.is_combo_active(), "combo still active after the bail")
	_rider.pose(&"", 0, 0.0)
	_seconds(4.0)
	_check(_banked.is_empty(), "something banked after a bail")
	_check(_scored_count(&"air") == 0, "the bailed flight paid")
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
	_check(not b.is_empty(), "no burnout detected")
	if not b.is_empty():
		_near(b[2].duration, 2.0, 0.02, "burnout duration")
		# 2 s x 10 XP/s x 1.5
		_near(_xp(&"burnout"), 30.0, 0.5, "burnout XP")

	# Power slide on hardpack without the leg out: the support stunt.
	_bike.cruise(12.0)
	t = _bike.telemetry
	t.drift_angle = deg_to_rad(25.0)
	t.rear_surface = 4
	_seconds(2.0)
	t.drift_angle = 0.0
	_seconds(0.3)
	var d := _find(&"drift")
	_check(not d.is_empty(), "no drift detected")
	if not d.is_empty():
		_near(d[2].distance, 24.0, 0.15, "drift distance")
		_near(d[2].max_angle, 25.0, 0.01, "drift angle")
		_check(d[2].on_dirt, "drift on hardpack not flagged on_dirt")
		# 2 s x 30 XP/s x 1.5
		_near(_xp(&"drift"), 90.0, 1.0, "power slide XP")
	_check(_count(&"leg_out_drift") == 0, "leg-out drift without a rider")

	# Leg-out flat-track drift: > 18 deg on loose ground with the leg out.
	_add_rider()
	_step(2)
	_rider.state.leg_out = 1.0
	t.drift_angle = -deg_to_rad(20.0)
	_seconds(1.5)
	t.drift_angle = 0.0
	_rider.state.leg_out = 0.0
	_seconds(0.3)
	_check(_count(&"leg_out_drift") == 1, "no leg-out drift")
	# 1.5 s x 75 XP/s x 1.5
	_near(_xp(&"leg_out_drift"), 168.75, 1.5, "leg-out drift XP")

	# Near misses: 16 deg with the leg out; 20 deg with the leg out on asphalt.
	_clear_events()
	_rider.state.leg_out = 1.0
	t.drift_angle = deg_to_rad(16.0)
	_seconds(1.5)
	t.drift_angle = 0.0
	_seconds(0.3)
	_check(_count(&"leg_out_drift") == 0 and _count(&"drift") == 1, "16 deg slide counted as a flat-track drift")
	_clear_events()
	t.rear_surface = 0
	t.drift_angle = deg_to_rad(20.0)
	_seconds(1.5)
	t.drift_angle = 0.0
	_rider.state.leg_out = 0.0
	_seconds(0.3)
	_check(_count(&"leg_out_drift") == 0 and _count(&"drift") == 1, "asphalt slide counted as a flat-track drift")

	# A short twitch of drift angle is nothing.
	_clear_events()
	t.drift_angle = deg_to_rad(30.0)
	_seconds(0.2)
	t.drift_angle = 0.0
	_seconds(0.3)
	_check(_ended.is_empty(), "0.2 s slide detected")


func _case_near_miss() -> void:
	_check(not _scorer.report_near_miss(3.0, 0.5), "slow pass counted as a near miss")
	_check(not _scorer.report_near_miss(20.0, 4.0), "wide pass counted as a near miss")
	_check(not _scorer.report_near_miss(10.0, 0.5), "36 km/h pass counted as a near miss")
	_check(not _scorer.report_near_miss(20.0, 1.3), "1.3 m pass counted as a near miss")
	_check(_scorer.report_near_miss(18.0, 0.75), "near miss rejected")
	# +150 bonus XP, flat.
	_near(_xp(&"near_miss"), 150.0, 0.01, "near-miss bonus XP")
	_check(_scorer.is_combo_active(), "near miss did not open a combo")
	_check(_scorer.get_state().pending_xp == 150, "near-miss bonus not in the pot: %d" % _scorer.get_state().pending_xp)
	_near(_scorer.get_state().multiplier, 1.0, 0.001, "a near miss is not a trick for the multiplier")
	# It is not multiplied by the combo either.
	_wheelie(2.0, 10.0, 40.0)
	_stoppie(1.0, 8.0, 30.0, 5.0)
	var expect := roundi((2.0 * 25.0 + 65.0) * 1.5 * 1.5) + 150
	_check(absi(_scorer.get_state().pending_xp - expect) <= 2, "pot %d, expected %d" % [_scorer.get_state().pending_xp, expect])


func _case_grinds() -> void:
	var scored: Array = []
	var on_grind := func(spot: StringName, distance: float, xp: int) -> void: scored.append([spot, distance, xp])
	_scorer.grind_scored.connect(on_grind)
	# 50-50: both pegs on, balanced, for 2 s.
	_rail(true)
	_grind_for(2.0)
	_check(_scorer.get_state().active.has(&"grind_5050"), "grind not listed as active")
	_check(_count(&"air") == 0 and not _scorer.detector.in_flight(), "a grind read as air time")
	_rail(false)
	_seconds(1.0)
	var e := _find(&"grind_5050")
	_check(not e.is_empty(), "no 50-50 grind detected")
	if not e.is_empty():
		_near(e[2].paid_time, 2.0, 0.03, "grind time")
		_near(e[2].distance, 16.0, 0.3, "grind distance")
		_check(e[2].spot_id == &"test_spot" and e[2].material == &"stainless" and e[2].rail_id == &"rail_a", "grind detail: %s" % [e[2]])
		# 2 s x 60 XP/s x 1.5
		_near(_xp(&"grind_5050"), 180.0, 3.0, "50-50 XP")
	_check(_count(&"grind_feeble") == 0 and _count(&"rail_transfer") == 0, "straight grind mis-detected")
	_check(_count(&"air") == 0, "leaving the rail onto the ground read as a jump")
	# The grind's record goes out with the bank.
	_check(scored.is_empty(), "grind_scored before the combo banked")
	_seconds(_scorer.catalog.tuning.combo_grace)
	_check(scored.size() == 1 and scored[0][0] == &"test_spot", "grind_scored: %s" % [scored])
	if scored.size() == 1:
		_near(scored[0][1], 16.0, 0.3, "grind_scored distance")
		_check(scored[0][2] == _banked[0][1] and scored[0][2] > 0, "grind_scored combo XP %d vs banked %s" % [scored[0][2], _banked])
		_check(_scorer.get_last_grinds().size() == 1 and _scorer.get_last_grinds()[0].rail_id == &"rail_a", "get_last_grinds()")
	_near(float(_scorer.get_stats().get("longest_grind_m", 0.0)), 16.0, 0.3, "longest_grind_m stat")

	# Near miss: 0.15 s of contact is not a grind.
	_clear_events()
	_started.clear()
	_rail(true)
	_grind_for(0.15)
	_rail(false)
	_seconds(1.0)
	_check(_ended.is_empty() and not _started.has(&"grind_5050"), "0.15 s rail contact detected: %s" % [_ended])
	# Near miss: on the rail but 30 deg off balance the whole time pays nothing.
	_clear_events()
	_rail(true, &"rail_a", &"fifty_fifty", 30.0)
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"grind_5050") == 0 and _scored.is_empty(), "hung-up 50-50 paid: %s" % [_ended])
	# No grind controller answer / empty state: nothing.
	_clear_events()
	_bike.grind_state = {}
	_seconds(0.5)
	_check(_ended.is_empty(), "empty grind state detected something")
	_bike.grind_state = {"grinding": false}

	# Feeble and smith: the controller's stance, held inside the balance window.
	_clear_events()
	_scorer.engine.reset()
	_rail(true, &"rail_a", &"feeble", 8.0)
	_grind_for(1.5)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"grind_feeble") == 1 and _count(&"grind_5050") == 0, "feeble grind: %s" % [_ended])
	# 1.5 s x 110 XP/s x 1.5
	_near(_xp(&"grind_feeble"), 247.5, 4.0, "feeble XP")
	if _count(&"grind_feeble") == 1:
		_check(_find(&"grind_feeble")[2].stance == &"feeble", "stance in the detail")
	_clear_events()
	_rail(true, &"rail_a", &"smith", -10.0)
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"grind_feeble") == 1, "smith grind is not the feeble / smith row: %s" % [_ended])
	# Near miss: a feeble 25 deg off balance (past the 20 deg window).
	_clear_events()
	_rail(true, &"rail_a", &"feeble", 25.0)
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"grind_feeble") == 0 and _count(&"grind_5050") == 0, "unbalanced feeble paid as a grind")

	# Kinked / down rail: the controller counts a segment crossed mid-grind.
	_clear_events()
	_scorer.engine.reset()
	_rail(true, &"rail_k", &"fifty_fifty", 0.0, 0, false, &"kinked")
	_grind_for(1.0)
	_rail(true, &"rail_k", &"fifty_fifty", 0.0, 1, false, &"kinked")
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	var k := _find(&"rail_transfer")
	_check(not k.is_empty(), "no transfer on the kinked rail")
	if not k.is_empty():
		_check(k[2].kind == &"kink" and k[2].rail_kind == &"kinked", "transfer detail %s" % [k[2]])
		# 350 x 1.5
		_near(_xp(&"rail_transfer"), 525.0, 1.0, "rail transfer XP")
	_check(_count(&"rail_transfer") == 1, "one kink paid %d transfers" % _count(&"rail_transfer"))
	_check(_count(&"grind_5050") == 1, "the grind around the kink is one grind, got %d" % _count(&"grind_5050"))
	if _count(&"grind_5050") == 1:
		_near(_find(&"grind_5050")[2].paid_time, 2.0, 0.03, "grind time across the kink")
		_near(_find(&"grind_5050")[2].distance, 16.0, 0.3, "grind distance across the kink")
	# Near misses: the same rail with no segment crossed; a kink crossed 0.05 s
	# before falling off (not held).
	_clear_events()
	_rail(true, &"rail_k", &"fifty_fifty", 0.0, 0, false, &"kinked")
	_grind_for(2.0)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"rail_transfer") == 0, "kinked rail without crossing the kink paid a transfer")
	_clear_events()
	_rail(true, &"rail_k", &"fifty_fifty", 0.0, 0, false, &"kinked")
	_grind_for(1.0)
	_rail(true, &"rail_k", &"fifty_fifty", 0.0, 1, false, &"kinked")
	_grind_for(0.05)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"rail_transfer") == 0, "kink not held for the confirm time paid")

	# Gap to rail: off rail_a for 0.4 s (wheels still off the ground), onto rail_b.
	_clear_events()
	_rail(true, &"rail_a")
	_grind_for(1.0)
	_bike.grind_state["grinding"] = false
	_seconds(0.4)
	_rail(true, &"rail_b", &"fifty_fifty", 0.0, 0, true)
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	var g := _find(&"rail_transfer")
	_check(not g.is_empty() and g[2].kind == &"gap", "no gap-to-rail transfer: %s" % [_ended])
	_check(_count(&"rail_transfer") == 1, "one gap paid %d transfers" % _count(&"rail_transfer"))
	_check(_count(&"grind_5050") == 1, "gap transfer split the grind into %d" % _count(&"grind_5050"))
	if _count(&"grind_5050") == 1:
		_near(_find(&"grind_5050")[2].distance, 16.0, 0.3, "distance over both rails")
	# The controller reports `transferred` on a fresh grind (longer flight between rails).
	_clear_events()
	_rail(true, &"rail_a")
	_grind_for(1.0)
	_bike.grind_state["grinding"] = false
	_seconds(1.0)
	_rail(true, &"rail_b", &"fifty_fifty", 0.0, 0, true)
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"rail_transfer") == 1 and _count(&"grind_5050") == 2, "controller-reported transfer: %s" % [_ended])
	# Near miss: the same, but the bike touched down in between (not transferred).
	_clear_events()
	_rail(true, &"rail_a")
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	_rail(true, &"rail_b")
	_grind_for(1.0)
	_rail(false)
	_seconds(1.0)
	_check(_count(&"rail_transfer") == 0 and _count(&"grind_5050") == 2, "two separate grinds: %s" % [_ended])
	# A crash on the rail scores nothing and reports no grind.
	_clear_events()
	_seconds(3.0)
	scored.clear()
	_rail(true, &"rail_a")
	_grind_for(1.0)
	_bike.telemetry.crashed = true
	_step(3)
	_rail(false)
	_bike.telemetry.crashed = false
	_seconds(4.0)
	_check(_count(&"grind_5050") == 0 and scored.is_empty(), "crashed grind scored: %s %s" % [_ended, scored])
	_scorer.grind_scored.disconnect(on_grind)


func _case_combo_finisher() -> void:
	_add_rider()
	_bike.cruise(13.0)
	# Balance + leg + air chained: three categories.
	_wheelie(2.0, 13.0, 40.0)
	_check(not _scorer.engine.finisher_due(), "finisher due after one category")
	_trick_flight(&"one_footer", 0.8)
	_check(not _scorer.engine.finisher_due(), "finisher due after two categories")
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, deg_to_rad(65.0) * sin(PI * p)))
	_check(_scorer.engine.finisher_due(), "finisher not due after balance + leg + air")
	_scored.clear()
	_seconds(3.0)
	_check(_banked.size() == 1, "chain did not bank")
	_check(_scored_count(&"combo_finisher") == 1, "no combo finisher at the bank")
	var summary := _scorer.get_last_summary()
	_check(not (summary.get("finisher", {}) as Dictionary).is_empty(), "summary has no finisher")
	_check((summary.stunt_ids as Array).has(&"combo_finisher"), "finisher missing from stunt_ids: %s" % [summary.stunt_ids])
	# 3 distinct tricks -> x2.0, ground -> air = +0.25 flow.
	_near(summary.multiplier, 2.25, 0.001, "combo multiplier of the chain")
	if not (summary.get("finisher", {}) as Dictionary).is_empty():
		_near(summary.finisher.xp, 1200.0 * 1.5 * 2.25, 1.0, "finisher XP")

	# Two categories only: no finisher.
	_scored.clear()
	_banked.clear()
	_wheelie(2.0, 13.0, 40.0)
	_trick_flight(&"one_footer", 0.8)
	_seconds(3.0)
	_check(_banked.size() == 1 and _scored_count(&"combo_finisher") == 0, "finisher with two categories")
	# Three categories, then a bail: nothing.
	_scored.clear()
	_wheelie(2.0, 13.0, 40.0)
	_trick_flight(&"one_footer", 0.8)
	_fly(1.2, 13.0, func(p: float) -> Basis: return Basis(Vector3.UP, deg_to_rad(65.0) * sin(PI * p)))
	_rider.bailed.emit(&"landed_mid_trick")
	_seconds(3.0)
	_check(_scored_count(&"combo_finisher") == 0 and _lost.size() == 1, "finisher after a bail")


func _case_combo_variety_and_staleness() -> void:
	var tune := _scorer.catalog.tuning
	_wheelie(4.0, 10.0, 60.0)
	_near(_scorer.get_state().multiplier, 1.0, 0.001, "multiplier after one stunt")
	_stoppie(1.0, 8.0, 30.0, 5.0)
	var m2: float = _scorer.get_state().multiplier
	_near(m2, 1.0 + tune.combo_step, 0.001, "multiplier after two different stunts")
	_wheelie(4.0, 10.0, 60.0)
	_near(_scorer.get_state().multiplier, m2, 0.001, "a repeated stunt raised the multiplier")
	_wheelie(4.0, 10.0, 60.0)
	_check(_scored_count(&"wheelie") == 3, "expected 3 wheelies, got %d" % _scored_count(&"wheelie"))
	if _scored_count(&"wheelie") == 3:
		var pts: Array = []
		for e: Array in _scored:
			if e[0] == &"wheelie":
				pts.append(float(e[2].xp))
		# wheelie, stoppie, wheelie: only ONE other stunt in between -> still stale.
		_near(pts[1], pts[0] * 0.65, 1.0, "2nd wheelie freshness")
		_near(pts[2], pts[0] * 0.35, 1.0, "3rd wheelie freshness")
	_near(_scorer.get_state().freshness, 0.35, 0.001, "state.freshness after the third wheelie")
	# A near miss is a bonus, not a trick.
	var before: float = _scorer.get_state().multiplier
	_scorer.report_near_miss(15.0, 1.0)
	_near(_scorer.get_state().multiplier, before, 0.001, "near miss changed the multiplier")
	# Ground -> air: flow bonus (plain air gives no combo step of its own).
	_bike.cruise(12.0)
	_fly(0.8, 12.0)
	_near(_scorer.get_state().multiplier, before + tune.flow_bonus, 0.001, "flow bonus for ground -> air")
	_check(_banked.is_empty(), "combo banked mid-chain")
	_check(_scorer.get_state().combo_time_left > 0.0, "no grace time left right after a stunt")


func _case_bank_cash() -> void:
	var tune := _scorer.catalog.tuning
	var cash_before: int = _wallet.cash
	var wallet_events: Array = []
	var on_cash := func(cash: int, delta: int, reason: String) -> void: wallet_events.append([cash, delta, reason])
	_wallet.cash_changed.connect(on_cash)
	_wheelie(4.0, 10.0, 60.0)       # 150 XP, $40
	_stoppie(1.0, 8.0, 30.0, 5.0)   # 97.5 XP, $25
	var base_xp := 0.0
	var base_cash := 0.0
	for e: Array in _scored:
		base_xp += float(e[2].xp)
		base_cash += float(e[2].cash)
	var mult := 1.0 + tune.combo_step
	var expected := roundi(base_cash * mult)
	var expected_xp := roundi(base_xp * mult)
	_near(base_xp, 247.5, 2.5, "combo XP before the multiplier")
	_near(base_cash, 65.0, 0.7, "combo cash before the multiplier")
	_near(_scorer.get_state().combo_score, base_xp, 1.0, "state.combo_score")
	_check(_scorer.get_state().pending_cash == expected, "pending_cash %d vs %d" % [_scorer.get_state().pending_cash, expected])
	_check(_scorer.get_state().pending_xp == expected_xp, "pending_xp %d vs %d" % [_scorer.get_state().pending_xp, expected_xp])
	_check(_scorer.get_state().mode_tag == "[SIM]", "mode tag %s" % _scorer.get_state().mode_tag)

	# Nothing is paid until the 2.5 s grace window has run out.
	_near(tune.combo_grace, 2.5, 0.001, "combo grace window")
	_seconds(tune.combo_grace - 0.6)
	_check(_banked.is_empty(), "banked before the grace window ran out")
	_check(_wallet.cash == cash_before, "wallet paid before banking")
	_seconds(0.8)
	_check(_banked.size() == 1, "combo did not bank after the grace window (%d)" % _banked.size())
	if _banked.size() == 1:
		_check(_banked[0][0] == expected, "combo_banked cash %d, expected %d" % [_banked[0][0], expected])
		_near(_banked[0][2], mult, 0.001, "combo_banked multiplier")
		_check(_banked[0][1] == expected_xp, "combo_banked score %d, expected %d XP" % [_banked[0][1], expected_xp])
	_check(_wallet.cash == cash_before + expected, "wallet %d, expected %d" % [_wallet.cash, cash_before + expected])
	_check(wallet_events.size() == 1 and wallet_events[0][1] == expected and wallet_events[0][2] == "combo",
			"Wallet.cash_changed: %s" % [wallet_events])
	_check(_scorer.get_state().last_banked == expected, "state.last_banked")
	_check(_scorer.get_state().last_banked_xp == expected_xp, "state.last_banked_xp")
	_check(_scorer.get_state().combo_score == 0 and not _scorer.is_combo_active(), "combo not cleared after banking")
	_check(_lost.is_empty(), "combo_lost on a clean bank")
	_wallet.cash_changed.disconnect(on_cash)
	# The summary is what the server validator is given.
	var summary := _scorer.get_last_summary()
	_check(summary.stunt_ids == [&"wheelie", &"stoppie"], "summary.stunt_ids %s" % [summary.stunt_ids])
	_check(summary.mode_tag == "[SIM]" and summary.xp == expected_xp and summary.cash == expected, "summary totals")
	_check(summary.duration >= 5.0 + tune.combo_grace and summary.duration < 9.5, "summary.duration %.2f" % summary.duration)
	var verdict := ComboBankValidator.new().validate(summary.stunt_ids, summary.duration, summary.mode_tag,
			summary.xp, summary.cash, {"bike_tier": summary.bike_tier})
	_check(verdict.ok, "validator refused an honest bank: %s %s" % [verdict.reason, verdict.detail])

	# Arcade: 1.0x XP, 2.5x cash.
	_banked.clear()
	_scored.clear()
	_scorer.engine.reset()
	_scorer.handling_mode = &"arcade"
	_wheelie(4.0, 10.0, 60.0)
	_seconds(tune.combo_grace + 0.2)
	_scorer.handling_mode = &"realistic"
	_check(_banked.size() == 1 and _banked[0][1] == 100 and _banked[0][0] == 100, "arcade wheelie banked %s, expected 100 XP / $100" % [_banked])

	# Timer is held while a stunt is in progress.
	_banked.clear()
	_wheelie(1.0, 10.0, 60.0)
	var t := _bike.telemetry
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(60.0)
	_seconds(tune.combo_grace + 2.0)
	_check(_banked.is_empty(), "combo banked in the middle of a wheelie")
	_near(_scorer.get_state().combo_time_left, tune.combo_grace, 0.001, "grace timer held during a stunt")
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(tune.combo_grace + 0.5)
	_check(_banked.size() == 1, "combo did not bank after the held wheelie")


func _case_crash_forfeits() -> void:
	var cash_before: int = _wallet.cash
	_wheelie(4.0, 10.0, 60.0)
	_stoppie(1.0, 8.0, 30.0, 5.0)
	var pot: int = _scorer.get_state().pending_xp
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
	_check(_count(&"wheelie") == 1, "the crashed wheelie was scored")
	_check(_failed.has(&"wheelie"), "no stunt_failed for the crashed wheelie")
	_seconds(5.0)
	t.crashed = false
	t.crash_reason = 0
	_bike.cruise(10.0)
	_seconds(5.0)
	_check(_banked.is_empty(), "banked after a crash")
	_check(_wallet.cash == cash_before, "wallet changed after a crash (%d -> %d)" % [cash_before, _wallet.cash])
	_check(_scorer.get_state().combo_score == 0 and _scorer.get_state().pending_xp == 0, "pot not cleared after the crash")

	# Crash on landing: the flight scores nothing that survives.
	_lost.clear()
	_scored.clear()
	_bike.cruise(12.0)
	_wheelie(2.0, 12.0, 40.0)
	_fly(1.0, 12.0, Callable(), Callable(), 12.0, 0.0)
	_step(5)
	_bike.telemetry.crashed = true
	_bike.telemetry.crash_reason = 5
	_step(2)
	_check(_lost.size() == 1 and _lost[0][1] == &"crash", "landing crash did not forfeit")
	_check(_landings.size() == 1 and _landings[0][0] == StuntDetector.Landing.CRASH, "landing verdict is not CRASH")
	_check(_scored_count(&"air") == 0, "the crashed flight was paid")
	_seconds(5.0)
	_check(_wallet.cash == cash_before, "wallet changed after a landing crash")

	# TrickBail (crash_reason 6, future core) reads as a bail.
	_bike.telemetry.crashed = false
	_bike.cruise(10.0)
	_seconds(0.5)
	_lost.clear()
	_wheelie(2.0, 10.0, 50.0)
	_bike.telemetry.crashed = true
	_bike.telemetry.crash_reason = 6
	_step(2)
	_check(_lost.size() == 1 and _lost[0][1] == &"bail", "crash_reason 6 did not forfeit as a bail")
	_bike.telemetry.crashed = false


func _case_phase3_hooks() -> void:
	var tune := _scorer.catalog.tuning
	var cash_before: int = _wallet.cash
	# Bonus cash rides in the pot and is lost with it.
	_scorer.add_unbanked_bonus(&"time_trial", 250)
	_check(_scorer.is_combo_active() and _scorer.get_state().bonus_cash == 250, "bonus not in the pot")
	_check(_wallet.cash == cash_before, "bonus paid before banking")
	_check(_scorer.forfeit(&"busted") == 0 and _lost.size() == 1 and _lost[0][1] == &"busted", "forfeit(reason)")
	_check(_wallet.cash == cash_before, "forfeited bonus was paid")

	# bank_now pays stunt cash (x payout multiplier) + bonus immediately.
	_wheelie(4.0, 10.0, 60.0)                        # $40, x1
	_scorer.add_unbanked_bonus(&"pursuit_escape", 400)
	var paid := _scorer.bank_now(2.0)
	_check(paid == 40 * 2 + 400, "bank_now(2.0) paid %d" % paid)
	_check(_wallet.cash == cash_before + paid, "wallet after bank_now")
	_check(_scorer.bank_now() == 0, "bank_now with an empty pot paid")

	# Police heat in line of sight: +0.25 per level on what is scored then.
	_scorer.engine.reset()
	_scored.clear()
	_scorer.heat_override = 3
	_scorer.police_los_override = 1
	_wheelie(2.0, 10.0, 40.0)
	_near(_xp(&"wheelie"), 2.0 * 25.0 * 1.5 * 1.75, 1.5, "wheelie XP at heat 3 in sight")
	_scorer.police_los_override = 0
	_scored.clear()
	_scorer.engine.reset()
	_wheelie(2.0, 10.0, 40.0)
	_near(_xp(&"wheelie"), 2.0 * 25.0 * 1.5, 1.5, "wheelie XP at heat 3 out of sight")
	_scorer.heat_override = -1
	_scorer.police_los_override = -1
	# Wet asphalt: x1.25.
	_scored.clear()
	_scorer.engine.reset()
	_bike.telemetry.rear_surface = 1
	_wheelie(2.0, 10.0, 40.0)
	_bike.telemetry.rear_surface = 0
	_near(_xp(&"wheelie"), 2.0 * 25.0 * 1.5 * 1.25, 1.5, "wheelie XP on wet asphalt")
	_check(_scored[0][2].breakdown.wet, "breakdown.wet")
	# Bike class: tier 4 flagship x1.25 on balance stunts.
	_scored.clear()
	_scorer.engine.reset()
	_seconds(2.0)
	_scored.clear()
	_scorer.bike_tier_override = 4
	_wheelie(2.0, 10.0, 40.0)
	_scorer.bike_tier_override = 0
	_near(_xp(&"wheelie"), 2.0 * 25.0 * 1.5 * 1.25, 1.5, "wheelie XP on the tier 4 flagship")
	_scorer.bank_now()

	# banking_blocked (pursuit hold): the pot survives the grace window.
	_banked.clear()
	_scorer.banking_blocked = true
	_wheelie(2.0, 10.0, 50.0)
	_seconds(tune.combo_grace + 2.0)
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
	_seconds(_scorer.catalog.tuning.combo_grace + 0.5)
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
	_check(int(loaded.get("stunt_xp_total", 0)) > 0, "stunt_xp_total after reload")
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
	_check(hud._fresh_label.text.begins_with("FRESH"), "freshness indicator: '%s'" % hud._fresh_label.text)
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(0.3)
	hud._process(0.1)
	_check(hud._panel.visible, "combo panel hidden during a combo")
	_check(hud._feed_label.text.contains("WHEELIE  +"), "feed: '%s'" % hud._feed_label.text)
	_check(hud._score_label.text.contains("XP  x1.0"), "score line: '%s'" % hud._score_label.text)
	_check(hud._pending_label.text.contains("unbanked") and hud._pending_label.text.contains("[SIM]"), "pot line: '%s'" % hud._pending_label.text)
	# A second wheelie straight away shows as stale.
	t.front_grounded = false
	t.pitch_angle = deg_to_rad(45.0)
	_seconds(1.0)
	hud._process(0.1)
	_check(hud._fresh_label.text == "STALE  x0.65", "stale indicator: '%s'" % hud._fresh_label.text)
	t.front_grounded = true
	t.pitch_angle = 0.0
	_seconds(_scorer.catalog.tuning.combo_grace + 0.5)
	hud._process(0.1)
	_check(hud._popup_label.text.begins_with("BANKED  +") and hud._popup_label.text.contains("XP") and hud._popup_label.text.contains("$"),
			"popup: '%s'" % hud._popup_label.text)
	_check(hud._cash_label.text == "$%s" % StuntHud._thousands(_wallet.cash), "cash label '%s'" % hud._cash_label.text)
	_check(hud._level_label.text.begins_with("LV "), "level line: '%s'" % hud._level_label.text)
	# Landing stamps.
	_bike.cruise(12.0)
	_fly(0.8, 12.0)
	_check(hud._stamp_label.text == "STOMPED! 1.5x", "stamp after a perfect landing: '%s'" % hud._stamp_label.text)
	_fly(0.8, 12.0, Callable(), Callable(), 9.0, 0.6)
	_check(hud._stamp_label.text == "SKETCHY 0.5x", "stamp after a hard landing: '%s'" % hud._stamp_label.text)
	_wheelie(1.0, 10.0, 60.0)
	_bike.telemetry.crashed = true
	_step(2)
	hud._process(0.1)
	_check(hud._popup_label.text == "COMBO LOST", "popup after crash: '%s'" % hud._popup_label.text)
	_check(hud._stamp_label.text == "BAILED!", "stamp after a crash: '%s'" % hud._stamp_label.text)
	_bike.telemetry.crashed = false
	# Level-up and title toasts.
	var prog := RiderProgression.instance()
	prog.add_xp(prog.xp_for_next() + 1)
	hud._process(0.1)
	_check(hud._toast_label.text == "RIDER LEVEL %d" % prog.level, "level toast: '%s'" % hud._toast_label.text)
	_check(hud._level_label.text.begins_with("LV %d" % prog.level), "level line after level-up: '%s'" % hud._level_label.text)
	# Layout: nothing in the top-right corner (leaderboard) or over the speed readout.
	hud._process(0.1)
	var vp := hud.get_viewport_rect().size
	# The HUD fills the viewport (it was 0 x 0 once, which put everything at the
	# left edge); the block is on the right, above the minimap, below the corner.
	_check(hud.size.is_equal_approx(vp), "stunt HUD does not fill the viewport: %s vs %s" % [hud.size, vp])
	var block := hud.block_rect()
	_check(block.position.x >= vp.x * 0.5 and block.end.x <= vp.x - 16.0, "HUD block is not at the right edge: %s" % block)
	_check(block.position.y >= hud.top_limit() - 0.5, "HUD block reaches into the top-right corner (top %d px)" % block.position.y)
	_check(block.end.y <= vp.y - HudZones.MINIMAP_BOTTOM - HudZones.MINIMAP_SIZE, "HUD block runs under the minimap (bottom %d px)" % block.end.y)
	# Centre-anchored labels: the speed readout starts 170 px above the bottom edge.
	_check(vp.y * 0.5 + hud._popup_sub_label.offset_bottom <= vp.y - 170.0, "popup overlaps the speed readout")
	_check(hud._toast_label.offset_top >= 110.0 - vp.y * 0.5 and hud._toast_sub_label.offset_bottom <= -160.0, "toast overlaps the heat HUD / HUD message")
	_check(StuntHud._thousands(1234567) == "1,234,567" and StuntHud._thousands(-1200) == "-1,200" and StuntHud._thousands(7) == "7", "thousands separator")
	hud.free()


## Catalog id the scorer paid this event as (&"" = not scored).
func _stunt_of(id: StringName) -> StringName:
	for e: Array in _scored:
		if e[0] == id:
			return e[2].get("stunt", &"")
	return &""

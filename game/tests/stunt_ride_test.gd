extends Node
## Real-physics stunt test: the testbed, the Apex bike, a StuntScorer and a
## scripted rider. Rides a balance-point wheelie (throttle / rear-brake PD as in
## native/tests/core_tests.cpp), lets the combo bank, then hits the kicker and
## lets that bank too.
##
##   godot --headless --path game --fixed-fps 120 res://tests/stunt_ride_test.tscn [-- --trace]
##
## Exit code 0 = pass, 1 = fail. The save file is redirected to
## user://test_stunt_ride.json; the real save is never touched.

const TEST_SAVE := "user://test_stunt_ride.json"
const LANE_X := -70.0            # the kicker's lane (see testbed.gd)
const START_Z := 250.0
const KICKER_Z := -60.0
const WHEELIE_START_SPEED := 20.0 / 3.6
const WHEELIE_TARGET := deg_to_rad(60.0)
const WHEELIE_HOLD_SECONDS := 3.0
const JUMP_SPEED := 12.0
const TIMEOUT_SECONDS := 90.0

enum Phase { SETTLE, ROLL, LIFT, HOLD, PUT_DOWN, BANK_WHEELIE, APPROACH, JUMP, BANK_JUMP, DONE }

var _testbed: Testbed
var _bike: EBikeBody3D
var _scorer: StuntScorer
var _save: Node
var _wallet: Node
var _phase := Phase.SETTLE
var _time := 0.0
var _phase_start := 0.0
var _prev_pitch := 0.0
var _failures: PackedStringArray = []
var _trace := false
var _cash_start := 0
var _crashes := 0
var _airborne_ticks := 0

var _scored: Array = []
var _banked: Array = []
var _lost: Array = []
var _landings: Array = []
var _banked_at_wheelie := 0


func _ready() -> void:
	_save = get_node(^"/root/SaveGame")
	_wallet = get_node(^"/root/Wallet")
	_save.use_path(TEST_SAVE)
	_cash_start = _wallet.cash
	_trace = OS.get_cmdline_user_args().has("--trace")

	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false   # scripted inputs only

	_scorer = get_tree().get_first_node_in_group(&"stunt_scorer") as StuntScorer
	if _scorer == null:
		_scorer = StuntScorer.new()
		_scorer.name = "StuntScorer"
		add_child(_scorer)
	_scorer.autosave_on_bank = false
	_scorer.stunt_scored.connect(func(id: StringName, points: int, detail: Dictionary) -> void:
		_scored.append([id, points, detail])
		_log("scored %s +%d  %s" % [id, points, _brief(detail)]))
	_scorer.combo_banked.connect(func(cash: int, score: int, mult: float) -> void:
		_banked.append([cash, score, mult])
		_log("BANKED $%d (score %d x%.2f)" % [cash, score, mult]))
	_scorer.combo_lost.connect(func(score: int, reason: StringName) -> void:
		_lost.append([score, reason])
		_log("COMBO LOST %d (%s)" % [score, reason]))
	_scorer.landing_judged.connect(func(quality: int, detail: Dictionary) -> void:
		_landings.append([quality, detail])
		_log("landing %s  %s" % [StuntDetector.Landing.keys()[quality], _brief(detail)]))
	_bike.crashed.connect(func(reason: int) -> void:
		_crashes += 1
		_log("bike crashed, reason %d" % reason))

	_bike.preset = EBikeBody3D.PRESET_APEX_60KW
	if _bike.has_method(&"rebuild"):
		_bike.call(&"rebuild")
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	var y: float = _bike.get_spec().geo.com_height + 0.03
	_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(LANE_X, y, START_Z)))
	# A full pack accepts no regen, and the wheelie controller leans on it.
	if _bike.has_method(&"set_state_of_charge"):
		_bike.call(&"set_state_of_charge", 0.9)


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
	if t.airborne:
		_airborne_ticks += 1
	var steer := _lane_steer(xf)
	var in_phase := _time - _phase_start

	match _phase:
		Phase.SETTLE:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			# reset_bike() lands on the next tick and refills the pack, so set
			# the charge while settling rather than straight after the call.
			if _bike.has_method(&"set_state_of_charge"):
				_bike.call(&"set_state_of_charge", 0.9)
			if in_phase >= 0.75:
				_enter(Phase.ROLL)
		Phase.ROLL:
			_bike.set_input(steer, _cruise(speed, WHEELIE_START_SPEED), 0.0, 0.0)
			if in_phase >= 3.0:
				_enter(Phase.LIFT)
		Phase.LIFT:
			_bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0)
			if pitch > deg_to_rad(15.0):
				_enter(Phase.HOLD)
			elif in_phase > 3.0:
				_fail("no power wheelie within 3 s (pitch %.1f deg)" % rad_to_deg(pitch))
				_enter(Phase.PUT_DOWN)
		Phase.HOLD:
			var u := 0.15 + 2.5 * (WHEELIE_TARGET - pitch) - 0.9 * pitch_rate
			_bike.set_input(0.0, clampf(u, 0.0, 1.0), 0.0, clampf(-u * 0.8, 0.0, 1.0), 0.0, -1.0)
			if in_phase >= WHEELIE_HOLD_SECONDS:
				_enter(Phase.PUT_DOWN)
		Phase.PUT_DOWN:
			# Off the throttle, weight forward, a touch of rear brake.
			_bike.set_input(0.0, 0.0, 0.0, 0.25, 0.0, 0.6)
			if t.front_grounded and pitch < deg_to_rad(5.0) and in_phase > 0.3:
				_enter(Phase.BANK_WHEELIE)
		Phase.BANK_WHEELIE:
			_bike.set_input(steer, _cruise(speed, 9.0), _slow(speed, 9.0), 0.0)
			if not _banked.is_empty() or in_phase > 8.0:
				_banked_at_wheelie = _banked.size()
				_enter(Phase.APPROACH)
		Phase.APPROACH:
			_bike.set_input(steer, _cruise(speed, JUMP_SPEED), _slow(speed, JUMP_SPEED), 0.0)
			if xf.origin.z < KICKER_Z + 1.0:
				_enter(Phase.JUMP)
		Phase.JUMP:
			# Neutral over the kicker, then roll out.
			_bike.set_input(0.0, 0.15 if t.airborne else 0.1, 0.0, 0.0)
			if not _landings.is_empty() and not t.airborne and in_phase > 1.0:
				_enter(Phase.BANK_JUMP)
			elif in_phase > 6.0:
				_enter(Phase.BANK_JUMP)
		Phase.BANK_JUMP:
			_bike.set_input(steer * 0.5, _cruise(speed, 6.0), _slow(speed, 6.0), 0.0)
			if _banked.size() > _banked_at_wheelie or not _lost.is_empty() or in_phase > 8.0:
				_finish()
				return

	if _trace and Engine.get_physics_frames() % 30 == 0:
		_log("%s z %.1f x %.2f v %.1f km/h pitch %+.1f lean %+.1f F%d R%d air %.2f | %s" % [
			Phase.keys()[_phase], xf.origin.z, xf.origin.x, speed * 3.6, rad_to_deg(pitch),
			rad_to_deg(t.lean_angle), int(t.front_grounded), int(t.rear_grounded), t.air_time,
			_scorer.get_state()])
	if _time > TIMEOUT_SECONDS:
		_fail("timed out in phase %s" % Phase.keys()[_phase])
		_finish()


func _lane_steer(xf: Transform3D) -> float:
	var f := -xf.basis.z
	var heading := atan2(f.x, -f.z)
	return clampf(-(xf.origin.x - LANE_X) * 0.08 - heading * 0.9, -0.35, 0.35)


func _cruise(speed: float, target: float) -> float:
	return clampf((target - speed) * 0.35 + 0.08, 0.0, 0.6)


func _slow(speed: float, target: float) -> float:
	return clampf((speed - target - 1.0) * 0.12, 0.0, 0.35)


func _enter(phase: Phase) -> void:
	_log("-> %s" % Phase.keys()[phase])
	_phase = phase
	_phase_start = _time


func _find(id: StringName) -> Array:
	for e: Array in _scored:
		if e[0] == id:
			return e
	return []


func _finish() -> void:
	_phase = Phase.DONE
	_bike.set_input(0.0, 0.0, 0.3, 0.3)

	var wheelie := _find(&"wheelie")
	if wheelie.is_empty():
		wheelie = _find(&"manual")
	_check(not wheelie.is_empty(), "no wheelie detected")
	if not wheelie.is_empty():
		var d: Dictionary = wheelie[2]
		_check(d.distance > 15.0, "wheelie distance %.1f m" % d.distance)
		_check(d.duration > WHEELIE_HOLD_SECONDS - 0.5, "wheelie duration %.2f s" % d.duration)
		_check(d.max_angle > 50.0 and d.max_angle < 80.0, "wheelie max angle %.1f deg" % d.max_angle)
		_check(d.balance_time > 1.0, "balance-point time %.2f s" % d.balance_time)
	var air := _find(&"air")
	_check(not air.is_empty(), "no air stunt detected off the kicker")
	if not air.is_empty():
		_check(air[2].air_time > 0.4 and air[2].air_time < 3.0, "air time %.2f s" % air[2].air_time)
		_check(air[2].height > 0.2, "air height %.2f m" % air[2].height)
	for id: StringName in [&"backflip", &"frontflip", &"spin", &"stoppie", &"nose_wheelie", &"burnout"]:
		_check(_find(id).is_empty(), "false %s on a wheelie + straight jump ride" % id)
	_check(_landings.size() >= 1, "no landing verdict")
	_check(_crashes == 0, "bike crashed %d time(s)" % _crashes)
	_check(_lost.is_empty(), "combo lost: %s" % [_lost])
	_check(_banked.size() >= 1, "nothing banked")
	var total := 0
	for b: Array in _banked:
		total += b[0]
	_check(total > 0, "banked cash is %d" % total)
	_check(_wallet.cash == _cash_start + total, "wallet %d, expected %d + %d" % [_wallet.cash, _cash_start, total])

	print("---- stunt ride: %.1f s simulated ----" % _time)
	for e: Array in _scored:
		print("  %-14s +%-5d %s" % [e[0], e[1], _brief(e[2])])
	for l: Array in _landings:
		print("  landing        %s %s" % [StuntDetector.Landing.keys()[l[0]], _brief(l[1])])
	print("  banked         %s   wallet %d -> %d   airborne ticks %d" % [_banked, _cash_start, _wallet.cash, _airborne_ticks])
	for f: String in _failures:
		print("  FAIL: " + f)
	print("STUNT RIDE: %s" % ("PASS" if _failures.is_empty() else "FAIL"))

	_save.use_path(TEST_SAVE, true)    # wipe the scratch save, leave nothing dirty
	get_tree().quit(0 if _failures.is_empty() else 1)


func _brief(detail: Dictionary) -> String:
	var parts := PackedStringArray()
	for key: String in detail:
		var v: Variant = detail[key]
		parts.append("%s=%s" % [key, ("%.2f" % v) if v is float else str(v)])
	return ", ".join(parts)


func _check(cond: bool, what: String) -> void:
	if not cond:
		_fail(what)


func _fail(what: String) -> void:
	_failures.append(what)


func _log(text: String) -> void:
	if _trace:
		print("[%6.2f] %s" % [_time, text])

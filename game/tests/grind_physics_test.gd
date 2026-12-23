extends Node3D
## Grind physics with the REAL bike (PlayerBike + native sim + Jolt), headless:
##
##   godot --headless --path game --fixed-fps 120 res://tests/grind_physics_test.tscn [-- --trace] [-- --fuzz=500]
##
## Exit code 0 = pass, 1 = fail. Prints "GRIND PHYSICS: PASS".

const BIKE_SCENE := "res://bike/player_bike.tscn"
const RAIL_Y := 0.75

var _bike: EBikeBody3D
var _ctl: GrindController
var _failures: PackedStringArray = []
var _trace := false
var _fuzz := 500
var _started: Array = []
var _ended: Array = []
var _report: PackedStringArray = []
var _rails: Array[Node] = []
var _max_dev := 0.0
var _track_dev := false


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a == "--trace":
			_trace = true
		elif a.begins_with("--fuzz="):
			_fuzz = int(a.trim_prefix("--fuzz="))
	var ground := StaticBody3D.new()
	ground.name = "Ground"
	ground.collision_layer = 1
	ground.set_meta(&"surface", 0)
	var box := BoxShape3D.new()
	box.size = Vector3(4000.0, 2.0, 4000.0)
	var cs := CollisionShape3D.new()
	cs.shape = box
	cs.position = Vector3(0.0, -1.0, 0.0)
	ground.add_child(cs)
	add_child(ground)
	_bike = (load(BIKE_SCENE) as PackedScene).instantiate() as EBikeBody3D
	_bike.name = "Bike"
	add_child(_bike)
	_ctl = GrindController.new()
	_ctl.name = "GrindController"
	_ctl.mode_override = 0
	_bike.add_child(_ctl)
	_ctl.grind_started.connect(func(st: Dictionary) -> void:
		_started.append(st)
		_log("  started %s v=%.2f transferred=%s" % [st.rail_id, st.speed, st.transferred]))
	_ctl.grind_ended.connect(func(st: Dictionary, reason: StringName) -> void:
		_ended.append([st, reason])
		_log("  ended %s reason=%s d=%.2f v=%.2f roll=%.1f seg=%d t=%.2f" % [st.rail_id, reason, st.distance_m, st.speed,
				st.roll_error_deg, st.segments_crossed, st.time]))
	_run.call_deferred()


func _physics_process(_dt: float) -> void:
	if _track_dev and _ctl.is_grinding() and float(_ctl.get_grind_state().time) > 0.25:
		var st := _ctl.get_grind_state()
		var contact := _bike.global_transform * _ctl.contact_local()
		_max_dev = maxf(_max_dev, contact.distance_to(st.position))


func _log(text: String) -> void:
	if _trace:
		print(text)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_failures.append(what)
		print("  FAIL: ", what)


func _clear_rails() -> void:
	for r in _rails:
		r.free()
	_rails.clear()
	_started.clear()
	_ended.clear()


func _rail(points: Array, material: StringName = &"stainless", kind: StringName = &"flat", id: StringName = &"r") -> GrindRail3D:
	var rail := GrindRail3D.from_points(PackedVector3Array(points), material, kind, 1, id)
	add_child(rail)
	_rails.append(rail)
	return rail


func _ticks(n: int) -> void:
	for i in n:
		await get_tree().physics_frame


## Puts the bike in the air at `pos` (position of its guard point), nose along
## `dir`, rolled by `roll_deg`, moving at `vel`.
func _launch(guard_pos: Vector3, dir: Vector3, vel: Vector3, roll_deg := 0.0) -> void:
	var fwd := dir.normalized()
	var up0 := (Vector3.UP - fwd * fwd.y).normalized()
	var right0 := fwd.cross(up0)
	var r := deg_to_rad(roll_deg)
	var up := up0 * cos(r) + right0 * sin(r)
	var right := right0 * cos(r) - up0 * sin(r)
	var basis := Basis(right, up, -fwd)
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_bike.reset_bike(Transform3D(basis, guard_pos - basis * _ctl.peg_local()))
	_ctl.enabled = false
	await _ticks(2)
	_bike.linear_velocity = vel
	_bike.angular_velocity = Vector3.ZERO
	_ctl.enabled = true
	_ctl._cooldown_until = 0.0
	_ctl._last_rail = null
	_ctl._touched_ground = true


## Waits until a grind that started has ended (or `seconds` pass).
func _wait_end(seconds: float, count := 1) -> void:
	var left := int(seconds * 120.0)
	while left > 0 and _ended.size() < count:
		await get_tree().physics_frame
		left -= 1


func _run() -> void:
	await _ticks(5)
	await _case_flat_bar()
	await _case_friction()
	await _case_waxed_pegs()
	await _case_down_rail()
	await _case_kinked()
	await _case_balance()
	await _case_pop()
	await _case_transfer()
	await _case_no_lock()
	await _case_arcade_snap()
	await _case_fuzz()
	print("--- report")
	for line in _report:
		print(line)
	if _failures.is_empty():
		print("GRIND PHYSICS: PASS")
	else:
		print("GRIND PHYSICS: FAIL (%d)" % _failures.size())
		for f in _failures:
			print("  - ", f)
	get_tree().quit(0 if _failures.is_empty() else 1)


func _case_flat_bar() -> void:
	print("flat bar: approach, lock, slide, exit")
	_clear_rails()
	_ctl.mode_override = 0
	_ctl.reseed(1)
	_rail([Vector3(0, RAIL_Y, -5), Vector3(0, RAIL_Y, -17)])
	# 1 m before the rail, 0.12 m beside it, 0.2 m above, dropping onto it at 9 m/s.
	_max_dev = 0.0
	_track_dev = true
	await _launch(Vector3(0.12, RAIL_Y + 0.2, -4.0), Vector3(0, 0, -1), Vector3(0.0, -0.3, -9.0))
	await _wait_end(4.0)
	_track_dev = false
	_check(_started.size() == 1, "flat bar: no lock (%d)" % _started.size())
	_check(_ended.size() == 1 and _ended[0][1] == &"end", "flat bar: did not run off the end: %s" % [_ended])
	if _ended.size() == 1:
		var st: Dictionary = _ended[0][0]
		var d: float = st.distance_m
		# Friction 0.08 g plus the controller's air drag, integrated over the slide.
		var expect: float = st.entry_speed
		var x := 0.0
		while x < d:
			expect += (-0.08 * 9.81 - 0.0026 * expect * expect) * (0.001 / expect)
			x += 0.001
		_check(d > 10.0 and d < 12.2, "flat bar: distance %.2f of 12 m" % d)
		_check(absf(float(st.speed) - expect) < 0.25, "flat bar: exit speed %.2f, friction predicts %.2f" % [st.speed, expect])
		await _ticks(1)
		var v := _bike.linear_velocity
		_check(absf(-v.z - float(st.speed)) < 0.4, "flat bar: bike left with %.2f m/s, grind ended at %.2f" % [-v.z, st.speed])
		_check(_max_dev < 0.03, "flat bar: peg strayed %.3f m from the rail" % _max_dev)
		_check(st.stance == &"fifty_fifty", "flat bar: stance %s" % st.stance)
		_report.append("flat bar 12 m stainless: entry %.2f m/s, slid %.2f m, exit %.2f m/s (predicted %.2f), bike velocity after release %.2f m/s, peg deviation max %.1f mm"
				% [st.entry_speed, d, st.speed, expect, -v.z, _max_dev * 1000.0])
	# The bike lands on its wheels afterwards.
	await _ticks(240)
	_check(not _bike.is_crashed(), "flat bar: crashed after the exit")
	_check(_bike.global_position.is_finite() and _bike.global_position.y < 2.0, "flat bar: bike not back on the ground")


func _case_friction() -> void:
	print("friction ordering")
	var dist := {}
	for mat: StringName in GrindMaterials.IDS:
		_clear_rails()
		_ctl.mode_override = 1           # Arcade holds the balance; friction is the same in both modes
		_ctl.reseed(7)
		_rail([Vector3(0, RAIL_Y, -5), Vector3(0, RAIL_Y, -125)], mat)
		await _launch(Vector3(0.1, RAIL_Y + 0.1, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -8.0))
		await _wait_end(25.0)
		_check(_ended.size() == 1 and _ended[0][1] == &"stall", "friction %s: expected a stall, got %s" % [mat, _ended])
		dist[mat] = float(_ended[0][0].distance_m) if _ended.size() == 1 else 0.0
	_check(dist[&"stainless"] > dist[&"painted_steel"] and dist[&"painted_steel"] > dist[&"waxed_concrete"],
			"friction ordering wrong: %s" % [dist])
	_report.append("friction, entry 8.0 m/s on a level rail, slide to stall: stainless %.1f m, painted steel %.1f m, waxed concrete %.1f m"
			% [dist[&"stainless"], dist[&"painted_steel"], dist[&"waxed_concrete"]])


## Waxed stunt pegs: the one friction hook, set by the garage's part application.
func _case_waxed_pegs() -> void:
	print("waxed pegs")
	_check(is_equal_approx(_ctl.get_part_friction_multiplier(), 1.0), "stock multiplier is %.2f" % _ctl.get_part_friction_multiplier())
	var dist := {}
	for waxed: bool in [false, true]:
		_clear_rails()
		_ctl.mode_override = 1
		_ctl.reseed(7)
		# What Garage.apply_to_bike() does with the build's flags.
		var garage := Garage.new()
		garage.apply_part_flags(_bike, {&"waxed_pegs": waxed, &"stunt_pegs": true})
		garage.free()
		_check(is_equal_approx(_ctl.get_part_friction_multiplier(), PartData.WAXED_PEG_GRIND_FRICTION if waxed else 1.0),
				"waxed %s: controller multiplier %.2f" % [waxed, _ctl.get_part_friction_multiplier()])
		_rail([Vector3(0, RAIL_Y, -5), Vector3(0, RAIL_Y, -125)], &"waxed_concrete")
		await _launch(Vector3(0.1, RAIL_Y + 0.1, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -8.0))
		await _wait_end(25.0)
		_check(_ended.size() == 1 and _ended[0][1] == &"stall", "waxed %s: expected a stall, got %s" % [waxed, _ended])
		dist[waxed] = float(_ended[0][0].distance_m) if _ended.size() == 1 else 0.0
	# mu 0.22 -> 0.132: the slide is roughly 1 / 0.6 as long (drag takes a little off).
	var ratio: float = dist[true] / maxf(dist[false], 0.01)
	_check(ratio > 1.4 and ratio < 1.75, "waxed pegs slid %.1f m vs %.1f m (x%.2f, expected about x1.6)" % [dist[true], dist[false], ratio])
	# A controller added after the build was applied reads the flags the garage left on the bike.
	_bike.set_meta(&"garage_flags", {&"waxed_pegs": true})
	var late := GrindController.new()
	late.enabled = false
	_bike.add_child(late)
	_check(is_equal_approx(late.get_part_friction_multiplier(), PartData.WAXED_PEG_GRIND_FRICTION), "late controller multiplier %.2f" % late.get_part_friction_multiplier())
	late.free()
	_bike.remove_meta(&"garage_flags")
	_ctl.set_part_friction_multiplier(1.0)
	_ctl.set_part_friction_multiplier(99.0)
	_check(_ctl.get_part_friction_multiplier() <= 2.0, "multiplier not clamped")
	_ctl.set_part_friction_multiplier(1.0)
	_report.append("waxed pegs (x%.2f friction) on waxed concrete, entry 8.0 m/s: %.1f m stock -> %.1f m" % [
			PartData.WAXED_PEG_GRIND_FRICTION, dist[false], dist[true]])


func _case_down_rail() -> void:
	print("down-rail gains speed")
	_clear_rails()
	_ctl.mode_override = 1
	_ctl.reseed(3)
	var top := Vector3(0, 6.0, -5)
	var bottom := Vector3(0, 1.0, -5 - 10.72)       # 25 degrees
	_rail([top, bottom], &"stainless", &"down")
	var dir := (bottom - top).normalized()
	await _launch(top + dir * 0.4 + Vector3(0.1, 0.12, 0.0), dir, dir * 5.0)
	await _wait_end(6.0)
	_check(_ended.size() == 1 and _ended[0][1] == &"end", "down-rail: %s" % [_ended])
	if _ended.size() == 1:
		var st: Dictionary = _ended[0][0]
		_check(float(st.speed) > float(st.entry_speed) + 2.0, "down-rail: %.2f -> %.2f m/s" % [st.entry_speed, st.speed])
		_check(float(st.slope_deg) < -20.0, "down-rail: slope %.1f" % st.slope_deg)
		_report.append("25 deg stainless down-rail 11.8 m: %.2f -> %.2f m/s" % [st.entry_speed, st.speed])
	await _ticks(200)


func _case_kinked() -> void:
	print("kinked rail")
	_clear_rails()
	_ctl.mode_override = 1
	_ctl.reseed(5)
	_rail([Vector3(0, 3.0, -5), Vector3(0, 3.0, -9), Vector3(0, 1.6, -13), Vector3(0, 1.6, -16), Vector3(0, 0.8, -19)],
			&"stainless", &"kinked")
	await _launch(Vector3(0.1, 3.12, -5.4), Vector3(0, 0, -1), Vector3(0.0, 0.0, -7.0))
	await _wait_end(6.0)
	_check(_ended.size() == 1 and _ended[0][1] == &"end", "kinked: %s" % [_ended])
	if _ended.size() == 1:
		_check(int(_ended[0][0].segments_crossed) == 3, "kinked: segments_crossed %d, want 3" % _ended[0][0].segments_crossed)
		_report.append("double-kink rail: segments_crossed %d, exit %.2f m/s" % [_ended[0][0].segments_crossed, _ended[0][0].speed])
	await _ticks(200)


func _case_balance() -> void:
	print("balance: Realistic falls, Arcade survives")
	var result := {}
	for mode in 2:
		_clear_rails()
		_ctl.mode_override = mode
		_ctl.reseed(11)
		_rail([Vector3(0, 1.2, -5), Vector3(0, 1.2, -65)])
		# Arrives leaning 16 degrees with no rider input.
		await _launch(Vector3(0.1, 1.3, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -11.0), 16.0)
		await _wait_end(12.0)
		result[mode] = _ended[0] if _ended.size() == 1 else [{}, &"none"]
		await _ticks(120)
	_check(result[0][1] == &"fall", "Realistic, 16 deg lean, no input: expected a fall, got %s" % result[0][1])
	_check(result[1][1] == &"end", "Arcade, 16 deg lean, no input: expected to reach the end, got %s" % result[1][1])
	if result[0][1] == &"fall":
		_report.append("16 deg lean, hands off: Realistic fell after %.2f s / %.1f m; Arcade rode all %.1f m"
				% [result[0][0].time, result[0][0].distance_m, result[1][0].get("distance_m", 0.0)])
	# Realistic with a rider who counter-steers stays on.
	_clear_rails()
	_ctl.mode_override = 0
	_ctl.reseed(11)
	_rail([Vector3(0, 1.2, -5), Vector3(0, 1.2, -65)])
	await _launch(Vector3(0.1, 1.3, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -11.0), 16.0)
	var left := 12 * 120
	while left > 0 and _ended.is_empty():
		var st := _ctl.get_grind_state()
		var u := clampf(-float(st.roll_error_deg) / 12.0 - _ctl._roll_rate * 0.6, -1.0, 1.0) if _ctl.is_grinding() else 0.0
		_bike.set_input(u, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
		await get_tree().physics_frame
		left -= 1
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_check(_ended.size() == 1 and _ended[0][1] == &"end", "Realistic with counter-steer: %s" % [_ended])
	await _ticks(120)


func _case_pop() -> void:
	print("pop-off")
	_clear_rails()
	_ctl.mode_override = 0
	_ctl.reseed(2)
	_rail([Vector3(0, 1.0, -5), Vector3(0, 1.0, -45)])
	await _launch(Vector3(0.1, 1.1, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -9.0))
	await _ticks(70)
	_check(_ctl.is_grinding(), "pop: not grinding")
	_ctl.request_pop_off()
	await _ticks(2)
	_check(_ended.size() == 1 and _ended[0][1] == &"pop", "pop: %s" % [_ended])
	_check(_bike.linear_velocity.y > 1.5, "pop: no hop (vy %.2f)" % _bike.linear_velocity.y)
	_check(not _ctl.is_grinding(), "pop: still grinding")
	await _ticks(60)
	_check(not _ctl.is_grinding(), "pop: locked on again right away")
	await _ticks(150)


func _case_transfer() -> void:
	print("rail-to-rail transfer")
	_clear_rails()
	_ctl.mode_override = 1
	_ctl.reseed(4)
	_rail([Vector3(0, 1.6, -5), Vector3(0, 1.6, -12)], &"stainless", &"flat", &"first")
	_rail([Vector3(0, 1.2, -14.5), Vector3(0, 1.2, -24)], &"painted_steel", &"flat", &"second")
	await _launch(Vector3(0.1, 1.7, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -9.0))
	await _wait_end(8.0, 2)
	_check(_started.size() == 2, "transfer: %d grinds started" % _started.size())
	if _started.size() == 2:
		_check(not _started[0].transferred, "transfer: first grind flagged")
		_check(_started[1].transferred and _started[1].rail_id == &"second", "transfer: second grind not flagged: %s" % [_started[1]])
		_report.append("transfer over a 2.5 m gap: second grind transferred=%s on %s" % [_started[1].transferred, _started[1].material])
	await _ticks(240)
	# Touching the ground in between is not a transfer.
	_clear_rails()
	_rail([Vector3(0, 0.9, -5), Vector3(0, 0.9, -10)], &"stainless", &"flat", &"a")
	await _launch(Vector3(0.1, 1.0, -5.5), Vector3(0, 0, -1), Vector3(0.0, -0.2, -8.0))
	await _wait_end(5.0)
	await _ticks(240)
	_rail([Vector3(0, 0.9, -200), Vector3(0, 0.9, -210)], &"stainless", &"flat", &"b")
	_started.clear()
	_ended.clear()
	_ctl.enabled = false
	_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(0.1, 1.0, -199.5) - _ctl.peg_local()))
	await _ticks(2)
	_bike.linear_velocity = Vector3(0, -0.2, -8.0)
	_ctl.enabled = true
	await _wait_end(5.0)
	_check(_started.size() == 1 and not _started[0].transferred, "grind after touching the ground flagged as a transfer")
	await _ticks(120)


func _case_no_lock() -> void:
	print("no lock-on from the wrong height / angle / speed")
	var cases := [
		["0.9 m above", Vector3(0.1, RAIL_Y + 0.9, -5.5), Vector3(0, 0, -1), Vector3(0, 3.5, -9.0)],
		["0.45 m below", Vector3(0.25, RAIL_Y - 0.45, -5.5), Vector3(0, 0, -1), Vector3(0, 1.6, -9.0)],
		["0.8 m beside", Vector3(0.8, RAIL_Y + 0.1, -5.5), Vector3(0, 0, -1), Vector3(0, 0.0, -9.0)],
		["crossing at 70 deg", Vector3(1.2, RAIL_Y + 0.15, -9.0), Vector3(-0.94, 0, -0.34), Vector3(-8.5, -0.3, -3.1)],
		["too slow", Vector3(0.1, RAIL_Y + 0.1, -5.5), Vector3(0, 0, -1), Vector3(0, -0.1, -1.0)],
	]
	for c: Array in cases:
		_clear_rails()
		_ctl.mode_override = 0
		_rail([Vector3(0, RAIL_Y, -5), Vector3(0, RAIL_Y, -11)])
		await _launch(c[1], c[2], c[3])
		await _ticks(150)
		_check(_started.is_empty(), "locked on although %s" % c[0])
		await _ticks(60)
	# Realistic: riding on the ground beside a low ledge does not lock.
	_clear_rails()
	_rail([Vector3(0, 0.45, -5), Vector3(0, 0.45, -45)], &"waxed_concrete", &"ledge")
	_ctl.enabled = false
	_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(0.2, 0.75, 0.0)))
	await _ticks(60)
	_ctl.enabled = true
	for i in 720:
		_bike.set_input(0.0, 0.8, 0.0, 0.0, 0.0, 0.0, 0.0)
		await get_tree().physics_frame
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_check(_started.is_empty(), "Realistic: locked onto a low ledge while riding past on the ground")
	_check(_bike.global_position.z < -20.0, "ride-past did not get going (z %.1f)" % _bike.global_position.z)


func _case_arcade_snap() -> void:
	print("Arcade: steering into a low flat bar from the ground locks on")
	_clear_rails()
	_ctl.mode_override = 1
	_ctl.reseed(6)
	_rail([Vector3(0, 0.45, -12), Vector3(0, 0.45, -40)], &"stainless", &"flat")
	_ctl.enabled = false
	_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(0.75, 0.75, 0.0)))
	await _ticks(60)
	_ctl.enabled = true
	for i in 900:
		var x := _bike.global_position.x
		var steer := clampf(-(x - 0.05) * 1.0, -0.2, 0.2) if _bike.global_position.z < -8.0 else 0.0
		_bike.set_input(steer, 0.6, 0.0, 0.0, 0.0, 0.0, 0.0)
		await get_tree().physics_frame
		if not _started.is_empty():
			break
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_check(_started.size() == 1, "Arcade ground snap: no lock (bike at %s)" % _bike.global_position)
	await _wait_end(10.0)
	if _ended.size() >= 1:
		_check(float(_ended[0][0].distance_m) > 8.0, "Arcade ground snap: grind ended after %.1f m (%s)" % [_ended[0][0].distance_m, _ended[0][1]])
	await _ticks(120)


func _case_fuzz() -> void:
	print("fuzz: %d random approaches" % _fuzz)
	_clear_rails()
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261223
	# A small rail park: flat, down, kinked, curved, ledge, guardrail, in all materials.
	_rail([Vector3(0, 0.6, 0), Vector3(0, 0.6, -10)], &"stainless", &"flat", &"f1")
	_rail([Vector3(3, 2.5, 0), Vector3(3, 0.9, -6)], &"stainless", &"down", &"f2")
	_rail([Vector3(6, 2.0, 0), Vector3(6, 2.0, -3), Vector3(6, 1.0, -6), Vector3(6, 1.0, -9), Vector3(6.5, 0.6, -11)], &"stainless", &"kinked", &"f3")
	var arc := []
	for i in 25:
		var a := PI * i / 24.0
		arc.append(Vector3(-6.0 + cos(a) * 5.0, 0.72, -5.0 - sin(a) * 5.0))
	_rail(arc, &"painted_steel", &"curved", &"f4")
	_rail([Vector3(10, 0.5, 0), Vector3(10, 0.5, -8)], &"waxed_concrete", &"ledge", &"f5")
	_rail([Vector3(-14, 0.72, 2), Vector3(-14, 0.72, -20)], &"painted_steel", &"guardrail", &"f6")
	var rails: Array[GrindRailData] = []
	for r in _rails:
		rails.append((r as GrindRail3D).get_data())
	var locks := 0
	var worst_speed := 0.0
	var bad := 0
	var reasons := {}
	_ended.clear()
	_started.clear()
	for k in _fuzz:
		var d: GrindRailData = rails[rng.randi() % rails.size()]
		var s := rng.randf() * d.length
		var seg := d.segment_at(s)
		var p := d.point_at(s, seg)
		var t := d.tangent(seg) * (1.0 if rng.randf() < 0.5 else -1.0)
		var yaw := rng.randfn(0.0, 0.5)
		var dir := t.rotated(Vector3.UP, yaw)
		var speed := rng.randf_range(0.0, 22.0)
		var vel := dir.rotated(Vector3.UP, rng.randfn(0.0, 0.3)) * speed + Vector3(0, rng.randf_range(-4.0, 3.0), 0)
		var pos := p + Vector3(rng.randf_range(-0.6, 0.6), rng.randf_range(-0.3, 0.6), rng.randf_range(-0.6, 0.6))
		_ctl.mode_override = rng.randi() % 2
		_ctl.reseed(k)
		await _launch(pos, dir, vel, rng.randf_range(-35.0, 35.0))
		_bike.angular_velocity = Vector3(rng.randfn(), rng.randfn(), rng.randfn()) * 2.0
		var input := Vector3(rng.randf_range(-1, 1), rng.randf(), rng.randf())
		for i in 70:
			_bike.set_input(input.x, input.y * 0.3, 0.0, 0.0, -input.x * rng.randf(), 0.0, input.z if i < 30 else 0.0)
			if i == 40 and rng.randf() < 0.2:
				_ctl.request_pop_off()
			await get_tree().physics_frame
			var xf := _bike.global_transform
			var v := _bike.linear_velocity
			if not xf.is_finite() or not v.is_finite() or not _bike.angular_velocity.is_finite() \
					or xf.origin.length() > 500.0 or v.length() > 60.0 or absf(xf.basis.determinant() - 1.0) > 0.01:
				bad += 1
				_log("  fuzz %d: bad state pos %s vel %s" % [k, xf.origin, v])
				break
			worst_speed = maxf(worst_speed, v.length())
	locks = _started.size()
	for e: Array in _ended:
		reasons[e[1]] = int(reasons.get(e[1], 0)) + 1
		var st: Dictionary = e[0]
		if is_nan(float(st.distance_m)) or is_nan(float(st.speed)) or is_nan(float(st.roll_error_deg)):
			bad += 1
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_check(bad == 0, "fuzz: %d approaches produced a non-finite or exploding state" % bad)
	_check(locks > _fuzz / 20, "fuzz: only %d locks in %d approaches (test is not exercising the grind)" % [locks, _fuzz])
	_report.append("fuzz: %d approaches, %d locks, ends %s, max speed %.1f m/s, bad states %d" % [_fuzz, locks, reasons, worst_speed, bad])

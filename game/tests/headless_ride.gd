extends Node
## Headless integration test: instantiates the testbed, rides ~20 simulated
## seconds on scripted inputs and checks the binding end to end, then drops
## the bike from 1 m with the rider's hands off the bars and expects the
## trick-bail crash (Phase 2 trick inputs).
##
##   godot --headless --path game --fixed-fps 120 res://tests/headless_ride.tscn
##
## (scripts/test_headless.sh wraps this and also fails on any engine ERROR.)
## Exit code 0 = pass, 1 = fail. `--fixed-fps 120` makes one rendered frame
## equal one physics tick, so the run is faster than real time and repeatable.

const SIM_SECONDS := 20.0
const SETTLE_END := 0.75        # s, hands off, let the suspension settle
const LANE_PHASE_MAX := 13.0    # s, latest end of the straight surface-lane run
const TURN_SECONDS := 2.5
const STRAIGHTEN_SECONDS := 1.2 # pick the bike up before braking, like a rider would
const RESET_SECONDS := 1.0      # after the ride: preset switch + teleport back to spawn
const DROP_HEIGHT := 1.0        # m, hands-off drop after the reset check
const DROP_SECONDS := 2.0
const MIN_TOP_SPEED_KMH := 30.0

# Telemetry contract (api.hpp): global keys + per-wheel keys with front_/rear_.
const GLOBAL_KEYS: PackedStringArray = [
	"speed", "forward_speed", "lean_angle", "pitch_angle", "steer_angle", "yaw_rate",
	"drift_angle", "accel_long", "accel_lat", "airborne", "air_time", "landing_impact",
	"ground_time", "landing_count", "bottom_out_count", "crash_count", "ctrl_temp_norm",
	"motor_rpm", "motor_torque", "wheel_torque", "power_kw", "battery_voltage",
	"battery_current", "phase_current", "soc", "motor_temp", "motor_temp_norm",
	"ctrl_temp", "thermal_derate", "power_map", "regen_level", "rider_offset",
	"tail_contact", "tail_scrape_speed", "tail_surface", "crashed", "crash_reason",
	"tail_scrape_bar", "rider_english", "tuck", "lift_control",
	"kerb_strike_count", "kerb_strike_speed", "kerb_strike_side", "kerb_contact",
	"hop_count", "hop_strength", "manual_pull",
	"lean_target", "lean_limit", "lean_ease",
]
const WHEEL_KEYS: PackedStringArray = [
	"grounded", "surface", "load", "slip_ratio", "slip_angle", "spin", "long_force",
	"lat_force", "grip_usage", "susp_travel", "susp_travel_norm", "susp_velocity",
	"bottomed", "bottom_out_force", "sinkage", "locked", "rotor_temp", "wheel_speed", "brake_fade",
	"contact_point", "contact_normal", "center",
]

enum Phase { SETTLE, LANE, TURN, STRAIGHTEN, BRAKE, RESET, TRICK_DROP, DONE }

var _testbed: Testbed
var _bike: EBikeBody3D
var _phase := Phase.SETTLE
var _ticks := 0
var _time := 0.0
var _phase_start := 0.0
var _failures: PackedStringArray = []

var _max_speed := 0.0
var _min_height := INF
var _min_up := 1.0
var _max_lean := 0.0
var _surfaces_seen := {}
var _surface_changes := 0
var _last_surface := -1
var _lane_checks := 0
var _lane_mismatches := 0
var _turn_start_heading := 0.0
var _turn_yaw := 0.0
var _brake_start_speed := 0.0
var _end_speed := 0.0
var _max_power_kw := 0.0
var _airborne_ticks := 0
var _signals := { "crashed": 0, "landed": 0, "bottomed_out": 0 }
var _ride_signals := {}
var _last_crash_reason := -1
var _drop_start := {}
var _drop_airborne_ticks := 0
var _drop_max_air_time := 0.0
var _drop_max_ground_time := 0.0
var _counter_regress := false
var _last_counts := [0, 0, 0]
var _sim_usec_sum := 0.0
var _sim_usec_max := 0.0
var _rays_sum := 0
var _wall_start_usec := 0
var _trace := false
var _max_wheel_dz := 0.0
var _max_wheel_dx := 0.0
var _wall_ride_usec := 0
var _ride_ticks := 0
var _ride_end := {}
var _ride_end_radius := 0.0
var _reset_target := Transform3D.IDENTITY
var _reset_mass := 0.0
var _bike_name := ""
var _bike_mass := 0.0


func _ready() -> void:
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate() as Testbed
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false   # scripted inputs only

	_check(_bike != null, "testbed has no bike")
	_check(get_tree().get_first_node_in_group(&"player_bike") == _bike, "bike not in group 'player_bike'")
	_check(Engine.physics_ticks_per_second == 120, "physics tick rate is %d, expected 120" % Engine.physics_ticks_per_second)
	_check(ProjectSettings.get_setting("physics/3d/physics_engine") == "Jolt Physics", "Jolt Physics is not the 3D engine")
	_check(_bike.custom_integrator, "custom_integrator is off")
	_check_contract()
	_check_trick_inputs()
	_check_spec_roundtrip()

	_trace = OS.get_cmdline_user_args().has("--trace")
	_bike.crashed.connect(func(reason: int) -> void:
		_signals.crashed += 1
		_last_crash_reason = reason
		_log_event("crashed reason=%d" % reason))
	_bike.landed.connect(func(impact: float) -> void:
		_signals.landed += 1
		_log_event("landed impact=%.2f m/s" % impact))
	_bike.bottomed_out.connect(func(wheel: int, force: float) -> void:
		_signals.bottomed_out += 1
		_log_event("bottomed_out wheel=%d force=%.0f N" % [wheel, force]))
	_bike_name = _bike.get_spec().name
	_bike_mass = _bike.mass
	_wall_start_usec = Time.get_ticks_usec()


func _physics_process(delta: float) -> void:
	if _phase == Phase.DONE:
		return
	_ticks += 1
	_time += delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	var speed: float = t.speed

	# Event counters never go backwards, not across reset_bike() nor a preset switch.
	var counts := [int(t.landing_count), int(t.bottom_out_count), int(t.crash_count)]
	for i in 3:
		if counts[i] < _last_counts[i]:
			_counter_regress = true
	_last_counts = counts

	# --- scripted rider ---
	match _phase:
		Phase.SETTLE:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if _time >= SETTLE_END:
				_check_wheel_visuals()
				_enter(Phase.LANE)
		Phase.LANE:
			_bike.power_map = EBikeBody3D.POWER_MAP_RACE
			# Hold the lane centre with a little steering, like a rider would.
			var heading_err := _heading(xf)
			var steer := clampf(-xf.origin.x * 0.08 - heading_err * 0.9, -0.35, 0.35)
			_bike.set_input(steer, 0.85, 0.0, 0.0)
			var lane_end := Testbed.SURFACE_LANE_START_Z - Testbed.SURFACE_LANE_PAD_LENGTH * EBikeBody3D.SURFACE_COUNT
			if xf.origin.z < lane_end - 6.0 or _time >= LANE_PHASE_MAX:
				_turn_start_heading = _heading(xf)
				_enter(Phase.TURN)
		Phase.TURN:
			_bike.set_input(0.45, 0.25, 0.0, 0.0)
			_turn_yaw = absf(angle_difference(_turn_start_heading, _heading(xf)))
			if _time - _phase_start >= TURN_SECONDS:
				_enter(Phase.STRAIGHTEN)
		Phase.STRAIGHTEN:
			_bike.set_input(0.0, 0.1, 0.0, 0.0)
			if _time - _phase_start >= STRAIGHTEN_SECONDS:
				_brake_start_speed = speed
				_enter(Phase.BRAKE)
		Phase.BRAKE:
			# Progressive, front-biased squeeze; ease off at walking pace.
			var squeeze := clampf((_time - _phase_start) / 0.4, 0.0, 1.0)
			if speed < 2.5:
				squeeze *= 0.3
			_bike.set_input(0.0, 0.0, 0.45 * squeeze, 0.1 * squeeze)
			_end_speed = speed
			if _time >= SIM_SECONDS:
				_begin_reset()
				return
		Phase.RESET:
			if _time - _phase_start >= RESET_SECONDS:
				_check_reset(t, xf)
				_begin_trick_drop()
			return
		Phase.TRICK_DROP:
			if t.airborne:
				_drop_airborne_ticks += 1
				_drop_max_air_time = maxf(_drop_max_air_time, t.air_time)
				_check(float(t.ground_time) == 0.0, "ground_time is %.3f while airborne" % t.ground_time)
			else:
				_drop_max_ground_time = maxf(_drop_max_ground_time, t.ground_time)
			if _time - _phase_start >= DROP_SECONDS:
				_check_trick_drop(t)
				_finish()
			return

	if _trace and _ticks % 30 == 0:
		_log_event("lean %+5.1f pitch %+5.1f steer %+5.1f | F %s susp %.2f slip %+.2f | R %s susp %.2f slip %+.2f | air %s" % [
			rad_to_deg(t.lean_angle), rad_to_deg(t.pitch_angle), rad_to_deg(t.steer_angle),
			EBikeBody3D.get_surface_name(t.front_surface), t.front_susp_travel_norm, t.front_slip_ratio,
			EBikeBody3D.get_surface_name(t.rear_surface), t.rear_susp_travel_norm, t.rear_slip_ratio, t.airborne])

	# --- per-tick invariants and metrics ---
	_max_speed = maxf(_max_speed, speed)
	_max_power_kw = maxf(_max_power_kw, t.power_kw)
	_min_height = minf(_min_height, xf.origin.y)
	_min_up = minf(_min_up, xf.basis.y.y)
	_max_lean = maxf(_max_lean, absf(t.lean_angle))
	if t.airborne:
		_airborne_ticks += 1
	if not (xf.origin.is_finite() and is_finite(speed)):
		_fail("non-finite state at t=%.2f" % _time)
		_finish()
		return

	# Visual wheel must stay under the frame at speed (catches a wheel
	# transform converted with a stale pose: it would trail by speed/240 m).
	if t.rear_grounded and speed > 8.0:
		var rear_local := _bike.get_wheel_transform(EBikeBody3D.WHEEL_REAR).origin
		var rear_rest := _bike.get_wheel_rest_position(EBikeBody3D.WHEEL_REAR)
		_max_wheel_dz = maxf(_max_wheel_dz, absf(rear_local.z - rear_rest.z))
		_max_wheel_dx = maxf(_max_wheel_dx, absf(rear_local.x))

	if t.rear_grounded:
		var surface: int = t.rear_surface
		_surfaces_seen[surface] = true
		if surface != _last_surface:
			if _last_surface != -1:
				_surface_changes += 1
			_last_surface = surface
		_check_lane_surface(t.rear_contact_point, surface)

	var sim_usec := _bike.get_sim_time_usec()
	_sim_usec_sum += sim_usec
	_sim_usec_max = maxf(_sim_usec_max, sim_usec)
	_rays_sum += _bike.get_rays_last_tick()



func _begin_reset() -> void:
	_ride_ticks = _ticks
	_wall_ride_usec = Time.get_ticks_usec() - _wall_start_usec
	_ride_end = _bike.get_telemetry().duplicate()
	_ride_end_radius = _bike.get_wheel_radius(EBikeBody3D.WHEEL_REAR)
	_ride_signals = _signals.duplicate()
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	_bike.preset = EBikeBody3D.PRESET_APEX_60KW
	(_bike as PlayerBike).rebuild()
	_reset_target = _testbed.spawn_transform
	_reset_target.origin.y = _bike.get_spec().geo.com_height + 0.03
	_bike.reset_bike(_reset_target)
	_enter(Phase.RESET)


## Phase 2: hands off the bars for a 1 m drop. The touchdown must be a
## TrickBail crash (signal + telemetry), counted once.
func _begin_trick_drop() -> void:
	_drop_start = _bike.get_telemetry().duplicate()
	_drop_start["signals"] = _signals.duplicate()
	var xf := _testbed.spawn_transform
	xf.origin.y = _bike.get_spec().geo.com_height + DROP_HEIGHT
	_bike.reset_bike(xf)
	_bike.set_input(0.0, 0.0, 0.0, 0.0)
	# The testbed's rider rig writes the trick inputs every tick; park it so
	# this scripted hands-off value is what the core sees.
	if _testbed.rider != null:
		_testbed.rider.process_mode = Node.PROCESS_MODE_DISABLED
	_bike.set_trick_input(0.0, 1.0)
	_drop_max_ground_time = 0.0
	_enter(Phase.TRICK_DROP)


func _check_trick_drop(t: Dictionary) -> void:
	var sig: Dictionary = _drop_start.signals
	_check(_drop_airborne_ticks > 20 and _drop_max_air_time > 0.3,
			"drop: airborne for %d ticks, air_time %.2f s" % [_drop_airborne_ticks, _drop_max_air_time])
	_check(int(t.landing_count) == int(_drop_start.landing_count) + 1,
			"drop: landing_count %d -> %d, expected one landing" % [_drop_start.landing_count, t.landing_count])
	_check(_signals.landed == sig.landed + 1, "drop: 'landed' fired %d times" % (_signals.landed - sig.landed))
	_check(t.crashed and int(t.crash_reason) == EBikeBody3D.CRASH_TRICK_BAIL,
			"drop: hands-off landing did not bail (crashed=%s reason=%d)" % [t.crashed, t.crash_reason])
	_check(_signals.crashed == sig.crashed + 1 and _last_crash_reason == EBikeBody3D.CRASH_TRICK_BAIL,
			"drop: 'crashed' fired %d times, last reason %d" % [_signals.crashed - sig.crashed, _last_crash_reason])
	_check(int(t.crash_count) == int(_drop_start.crash_count) + 1,
			"drop: crash_count %d -> %d" % [_drop_start.crash_count, t.crash_count])
	# (the crashed bike falls over afterwards, which may unload both wheels again:
	# that is not another landing)
	_check(_drop_max_ground_time > 0.05, "drop: ground_time never counted after touchdown (%.2f s)" % _drop_max_ground_time)
	_bike.set_trick_input(0.0, 0.0)
	_bike.clear_crash()
	_check(not _bike.is_crashed() and int(_bike.get_telemetry().crash_count) == int(t.crash_count),
			"clear_crash() must clear the crash but keep crash_count")


func _check_reset(t: Dictionary, xf: Transform3D) -> void:
	_check(_bike.preset == EBikeBody3D.PRESET_APEX_60KW, "preset switch did not stick")
	var d := xf.origin - _reset_target.origin
	_check(Vector2(d.x, d.z).length() < 0.5 and absf(d.y) < 0.25,
			"reset_bike: bike is at %s, expected near %s" % [xf.origin, _reset_target.origin])
	_check(xf.basis.y.y > 0.95, "reset_bike: bike is not upright (up.y %.2f)" % xf.basis.y.y)
	_check(float(t.speed) < 1.0, "reset_bike: bike still moving at %.2f m/s" % t.speed)
	_check(not t.crashed, "reset_bike: bike crashed after the reset")
	_reset_mass = _bike.mass


func _enter(phase: Phase) -> void:
	_phase = phase
	_phase_start = _time
	_log_event("phase -> %s" % Phase.keys()[phase])


## `-- --trace` on the command line prints events and a 4 Hz state line.
func _log_event(what: String) -> void:
	if _trace:
		var p := _bike.global_position
		print("[%6.2f s] %s  (pos %.1f %.2f %.1f, %.1f km/h)" % [_time, what, p.x, p.y, p.z, _bike.get_speed_kmh()])


## Heading about +Y, 0 = facing -Z, + = turned right (toward +X).
func _heading(xf: Transform3D) -> float:
	var f := -xf.basis.z
	return atan2(f.x, -f.z)


## Inside a lane pad (with a margin for the 2 cm lip and contact-patch
## position) the reported surface must be exactly that pad's surface.
func _check_lane_surface(contact: Vector3, surface: int) -> void:
	if absf(contact.x) > Testbed.SURFACE_LANE_WIDTH * 0.5 - 0.5:
		return
	var along := (Testbed.SURFACE_LANE_START_Z - contact.z) / Testbed.SURFACE_LANE_PAD_LENGTH
	if along < 0.0 or along >= EBikeBody3D.SURFACE_COUNT:
		return
	var frac := along - floorf(along)
	if frac < 0.06 or frac > 0.94:
		return
	_lane_checks += 1
	if surface != int(along):
		_lane_mismatches += 1


func _check_contract() -> void:
	var t := _bike.get_telemetry()
	var missing := PackedStringArray()
	for key in GLOBAL_KEYS:
		if not t.has(key):
			missing.append(key)
	for prefix: String in ["front_", "rear_"]:
		for key in WHEEL_KEYS:
			if not t.has(prefix + key):
				missing.append(prefix + key)
	_check(missing.is_empty(), "telemetry keys missing: %s" % ", ".join(missing))
	_check(t.size() == GLOBAL_KEYS.size() + 2 * WHEEL_KEYS.size(),
			"telemetry has %d keys, contract lists %d" % [t.size(), GLOBAL_KEYS.size() + 2 * WHEEL_KEYS.size()])
	_check(t.get("rear_surface") is int, "rear_surface is not an int")
	_check(t.get("rider_offset") is Vector3, "rider_offset is not a Vector3")
	_check(t.get("front_contact_point") is Vector3, "front_contact_point is not a Vector3")
	_check(t.get("airborne") is bool, "airborne is not a bool")
	_check(t.get("speed") is float, "speed is not a float")
	_check(t.get("landing_count") is int and t.get("bottom_out_count") is int and t.get("crash_count") is int,
			"event counters are not ints")
	_check(t.get("front_wheel_speed") is float and t.get("rear_wheel_speed") is float, "wheel_speed is not a float")
	_check(t.get("ground_time") is float and t.get("ctrl_temp_norm") is float, "ground_time / ctrl_temp_norm are not floats")
	# StringName and String keys must both work from GDScript.
	_check(t.has(&"rear_slip_ratio") and t.has("rear_slip_ratio"), "String/StringName key lookup mismatch")


## Phase 2 trick inputs: script properties (not part of set_input()).
func _check_trick_inputs() -> void:
	for prop: StringName in [&"feet_off", &"hands_off", &"leg_out"]:
		_check(prop in _bike, "EBikeBody3D has no property '%s'" % prop)
	_check(EBikeBody3D.CRASH_TRICK_BAIL == 6, "CRASH_TRICK_BAIL is %d, contract says 6" % EBikeBody3D.CRASH_TRICK_BAIL)
	_bike.feet_off = 0.7
	_bike.hands_off = 2.0     # clamped to 0..1
	_bike.leg_out = -3.0      # clamped to -1..1
	_check(is_equal_approx(_bike.feet_off, 0.7) and is_equal_approx(_bike.hands_off, 1.0) and is_equal_approx(_bike.leg_out, -1.0),
			"trick inputs: got feet_off %.2f hands_off %.2f leg_out %.2f" % [_bike.feet_off, _bike.hands_off, _bike.leg_out])
	# set_input() keeps its Phase 1 signature and does not touch the trick state.
	_bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_check(is_equal_approx(_bike.feet_off, 0.7), "set_input() reset feet_off")
	_bike.set_trick_input(0.0, 0.0, 0.0)
	_check(_bike.feet_off == 0.0 and _bike.hands_off == 0.0 and _bike.leg_out == 0.0, "set_trick_input() did not apply")
	var soc := _bike.get_state_of_charge()
	_bike.set_state_of_charge(0.5)
	_check(is_equal_approx(float(_bike.get_telemetry().soc), 0.5), "set_state_of_charge() did not apply")
	_bike.set_state_of_charge(soc)


func _check_spec_roundtrip() -> void:
	var spec := _bike.get_spec()
	for section: String in ["geo", "front_susp", "rear_susp", "front_wheel", "rear_wheel", "power", "rider", "assist"]:
		_check(spec.get(section) is Dictionary, "spec section missing: " + section)
	for key: String in ["rotor_thermal_mass", "rotor_cooling", "brake_fade_temp"]:
		_check(spec.front_wheel.has(key) and spec.rear_wheel.has(key), "spec wheel field missing: " + key)
	var fade_temp: float = spec.front_wheel.brake_fade_temp
	_bike.set_spec({ "front_wheel": { "brake_fade_temp": fade_temp + 50.0 } })
	_check(is_equal_approx(_bike.get_spec().front_wheel.brake_fade_temp, fade_temp + 50.0), "set_spec did not apply front_wheel.brake_fade_temp")
	_bike.set_spec({ "front_wheel": { "brake_fade_temp": fade_temp } })
	var mass_before := _bike.mass
	var original: float = spec.rider.mass
	_bike.set_spec({ "rider": { "mass": original + 10.0 } })
	_check(is_equal_approx(_bike.get_spec().rider.mass, original + 10.0), "set_spec did not apply rider.mass")
	_check(is_equal_approx(_bike.mass, mass_before + 10.0), "RigidBody3D mass did not follow the spec")
	_bike.set_spec({ "rider": { "mass": original } })
	_check(is_equal_approx(_bike.mass, mass_before), "RigidBody3D mass did not restore")
	_check(_bike.center_of_mass_mode == RigidBody3D.CENTER_OF_MASS_MODE_CUSTOM and _bike.center_of_mass == Vector3.ZERO,
			"centre of mass is not pinned to the body origin")


## At rest the visual wheel transforms must sit where the spec says the axles are.
func _check_wheel_visuals() -> void:
	for i in 2:
		var local := _bike.get_wheel_transform(i).origin
		var rest := _bike.get_wheel_rest_position(i)
		_check(absf(local.x) < 0.03 and absf(local.z - rest.z) < 0.08 and absf(local.y - rest.y) < 0.12,
				"wheel %d visual at %s, expected near %s" % [i, local, rest])
		var radius := _bike.get_wheel_radius(i)
		var world_center := _bike.global_transform * local
		_check(absf(world_center.y - radius) < 0.08,
				"wheel %d centre %.3f m above ground, radius %.3f" % [i, world_center.y, radius])


func _finish() -> void:
	_phase = Phase.DONE
	var wall_ms := _wall_ride_usec / 1000.0
	var t := _ride_end
	var ride_seconds := _ride_ticks / float(Engine.physics_ticks_per_second)

	_check(_max_speed * 3.6 > MIN_TOP_SPEED_KMH, "top speed %.1f km/h <= %.0f" % [_max_speed * 3.6, MIN_TOP_SPEED_KMH])
	_check(_min_height > 0.2, "bike sank to y=%.3f" % _min_height)
	_check(_min_up > 0.5, "bike tipped over (min up.y %.2f)" % _min_up)
	_check(not t.crashed and _ride_signals.crashed == 0, "bike crashed (reason %d)" % t.crash_reason)
	_check(not _counter_regress, "an event counter went backwards")
	_check(int(t.crash_count) == 0, "crash_count %d after a clean ride" % t.crash_count)
	_check(absf(float(t.rear_wheel_speed) - float(t.rear_spin) * _ride_end_radius) < 1e-6, "rear_wheel_speed is not spin x radius")
	_check(_surface_changes >= 3, "surface under the rear wheel changed only %d times" % _surface_changes)
	_check(_lane_checks > 200, "only %d surface-lane samples" % _lane_checks)
	_check(_lane_mismatches == 0, "%d of %d lane samples reported the wrong surface" % [_lane_mismatches, _lane_checks])
	_check(_turn_yaw > deg_to_rad(10.0), "steering turned the bike only %.1f deg" % rad_to_deg(_turn_yaw))
	_check(_end_speed < maxf(_brake_start_speed * 0.5, 1.5),
			"brakes: %.1f -> %.1f m/s" % [_brake_start_speed, _end_speed])
	_check(_max_wheel_dz < 0.05 and _max_wheel_dx < 0.03,
			"rear wheel visual drifts from the frame at speed: dz %.3f m, dx %.3f m" % [_max_wheel_dz, _max_wheel_dx])
	_check(_max_power_kw > 0.5, "motor never drew power (max %.2f kW)" % _max_power_kw)

	var names := PackedStringArray()
	for s: int in _surfaces_seen:
		names.append(EBikeBody3D.get_surface_name(s))
	print("---- headless ride: %d ticks / %.1f s simulated ----" % [_ride_ticks, ride_seconds])
	print("bike              : %s, body mass %.1f kg (after preset switch: %s, %.1f kg)" % [
		_bike_name, _bike_mass, _bike.get_spec().name, _reset_mass])
	print("top speed         : %.1f km/h   max power %.1f kW   end speed %.1f km/h" % [_max_speed * 3.6, _max_power_kw, _end_speed * 3.6])
	print("height / upright  : min y %.3f m, min up.y %.3f, max lean %.1f deg, airborne ticks %d" % [
		_min_height, _min_up, rad_to_deg(_max_lean), _airborne_ticks])
	print("surfaces          : %d changes, seen [%s], lane samples %d (%d wrong)" % [
		_surface_changes, ", ".join(names), _lane_checks, _lane_mismatches])
	print("turn / brake      : yaw %.1f deg in %.1f s, braking %.1f -> %.1f m/s" % [
		rad_to_deg(_turn_yaw), TURN_SECONDS, _brake_start_speed, _end_speed])
	print("wheel visuals     : rear wheel max offset from rest at speed dz %.3f m, dx %.3f m" % [_max_wheel_dz, _max_wheel_dx])
	print("signals (ride)    : crashed %d, landed %d, bottomed_out %d   counters: landings %d, bottom-outs %d, crashes %d" % [
		_ride_signals.crashed, _ride_signals.landed, _ride_signals.bottomed_out, t.landing_count, t.bottom_out_count, t.crash_count])
	print("hands-off drop    : %.1f m, air %.2f s, crash reason %d (CRASH_TRICK_BAIL = %d), landing impact signal count %d" % [
		DROP_HEIGHT, _drop_max_air_time, _last_crash_reason, EBikeBody3D.CRASH_TRICK_BAIL, _signals.landed - _ride_signals.landed])
	print("battery           : %.1f V, SoC %.1f%%, motor %.1f C" % [t.battery_voltage, float(t.soc) * 100.0, t.motor_temp])
	# "whole tick" is wall clock per main-loop iteration (physics step + scripts
	# + headless frame overhead); "bike sim" is BikeSim::advance incl. its rays.
	print("physics per tick  : bike sim %.1f us avg / %.1f us max (%.1f ground rays, %d substeps); whole tick %.3f ms" % [
		_sim_usec_sum / _ride_ticks, _sim_usec_max, float(_rays_sum) / _ride_ticks,
		_bike.get_substeps_last_tick(), wall_ms / _ride_ticks])
	print("wall clock        : %.0f ms for the ride (%.1fx real time)" % [wall_ms, ride_seconds * 1000.0 / wall_ms])

	if _failures.is_empty():
		print("HEADLESS RIDE: PASS")
	else:
		for f in _failures:
			print("FAIL: ", f)
		print("HEADLESS RIDE: FAIL (%d)" % _failures.size())
	get_tree().quit(0 if _failures.is_empty() else 1)


func _check(ok: bool, what: String) -> void:
	if not ok:
		_fail(what)


func _fail(what: String) -> void:
	if not _failures.has(what):
		_failures.append(what)

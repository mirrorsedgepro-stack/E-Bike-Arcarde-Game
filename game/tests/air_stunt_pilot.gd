class_name AirStuntPilot
extends RefCounted
## Scripted "skilled rider" for the air stunts on the testbed jump line
## (Testbed.JUMPS). It only uses what a player has: steering, throttle, both
## brakes, the body stick (lat / fore), crouch, and the handling mode. Used by
## air_stunt_ride_test.gd (success rates over N attempts) and
## stunt_catalog_ride_test.gd (one attempt per stunt).
##
## Technique per stunt (the numbers are in DEFAULTS, per handling mode):
##   backflip   slow into the steep ramp, weight back before the lip, throttle
##              pinned up the face and in the air (rear wheel spin-up), tucked;
##              open up, then brake / weight to set the bike on the landing.
##   frontflip  weight forward over the lip, both brakes in the air, tucked;
##              throttle to stop the rotation.
##   whip       carve across the face, throw bars and weight in the air, then
##              the opposite to bring yaw and roll back to the flight path.
##   scrub      turn the bike down on the lip (bars + weight), lay it over,
##              pick it up before the landing.
##   spin360    Arcade: the bars spin the bike in the air.
##
## tick() returns true when the attempt is over; `result` then holds what was
## measured from the bike itself (not from the stunt detector).

const DEFAULTS := {
	"backflip": {
		"realistic": {"jump": "flip", "speed": 10.5, "map": 2, "pre_t": 0.3, "thr_d": 2.0, "g_fore": -1.0, "g_throttle": 1.0, "g_crouch": 0.0,
			"open_deg": 250.0, "kp": 4.0, "kd": 1.0, "land_bias_deg": 0.0},
		"arcade": {"jump": "flip", "speed": 10.5, "map": 2, "pre_t": 0.0, "thr_d": 0.0, "g_fore": 0.0, "g_throttle": 0.5, "g_crouch": 0.0,
			"open_deg": 240.0, "kp": 4.0, "kd": 1.0, "land_bias_deg": 0.0, "land_abs_deg": -18.0},
	},
	"frontflip": {
		"realistic": {"jump": "flip", "speed": 13.2, "map": 2, "pre_t": 0.35, "thr_d": 1.0, "g_fore": 1.0, "g_throttle": 0.0, "g_crouch": 0.0,
			"open_deg": 260.0, "kp": 4.0, "kd": 1.0, "land_bias_deg": 0.0},
		"arcade": {"jump": "flip", "speed": 10.5, "map": 2, "pre_t": 0.0, "thr_d": 0.0, "g_fore": 0.0, "g_throttle": 0.5, "g_crouch": 0.0,
			"open_deg": 275.0, "kp": 4.0, "kd": 1.0, "land_bias_deg": 0.0},
	},
	"whip": {
		"realistic": {"jump": "large", "speed": 13.0, "map": 2, "carve_d": 1.9, "carve_steer": 0.45, "carve_lat": 1.0, "carve_throttle": 0.55,
			"throw_deg": 57.0, "throw_t": 0.92, "ky": 2.6, "kl": 6.4, "kld": 0.87, "throw_steer": 0.0, "throw_lat": 1.0},
		"arcade": {"jump": "medium", "speed": 12.0, "map": 2, "carve_d": 0.0, "carve_steer": 0.0, "carve_lat": 0.0, "carve_throttle": 0.5,
			"throw_deg": 60.0, "throw_t": 0.8, "ky": 0.0, "kl": 0.0, "kld": 0.0, "throw_steer": 0.0, "throw_lat": 1.0},
	},
	"scrub": {
		"realistic": {"jump": "medium", "speed": 12.0, "map": 2, "carve_d": 5.0, "carve_steer": 0.6, "carve_lat": 1.0, "carve_throttle": 0.2,
			"carve_crouch": 1.0, "hold_t": 0.25, "kl": 6.0, "kld": 0.6, "air_crouch": -1.0},
		# (carve_steer -1 = the stick INTO the scrub for the last 3 m of the
		# face; it used to be 0.4 the other way, with the rider's weight
		# tipping the bike in against the stick. The lean loop now holds the
		# bike against the rider's weight, so the bike is laid over the way
		# the stick says. air_steer is the old 0.4 of opposite bars once off
		# the lip.)
		"arcade": {"jump": "medium", "speed": 12.0, "map": 2, "carve_d": 3.0, "carve_steer": -1.0, "air_steer": 0.4, "carve_lat": 1.0, "carve_throttle": 0.2,
			"carve_crouch": 1.0, "hold_t": 0.25, "kl": 6.0, "kld": 0.0, "air_crouch": -1.0},
	},
	"spin360": {
		"realistic": {"jump": "large", "speed": 15.0, "map": 2, "pre_d": 3.0, "g_steer": 0.6, "spin_steer": 1.0, "stop_deg": 300.0, "ky": 3.0},
		"arcade": {"jump": "large", "speed": 15.0, "map": 2, "pre_d": 0.0, "g_steer": 0.0, "spin_steer": 1.0, "stop_deg": 300.0, "ky": 3.0},
	},
	"jump": {
		"realistic": {"jump": "medium", "speed": 12.0, "map": 2},
		"arcade": {"jump": "medium", "speed": 12.0, "map": 2},
	},
}
const RUNUP := 55.0              # m of the run-up used (the lanes have 70)
const SETTLE := 0.6

var stunt := ""
var arcade := false
var P := {}
var jump := {}
var result := {}
var trace := false

var _bike: EBikeBody3D
var _step := 0
var _t := 0.0
var _step_t := 0.0
var _lane_x := 0.0
var _speed := 0.0
var _dir := 1.0                  # +1 = thrown / spun to the right
var _flip := 0.0
var _spin := 0.0
var _prev_basis := Basis.IDENTITY
var _prev_pitch := 0.0
var _air := 0.0
var _air_total := 0.0
var _yaw_max := 0.0
var _roll_max := 0.0
var _roll_early := 0.0
var _thrown := false
var _opened := false
var _takeoff_speed := 0.0
var _takeoff_y := 0.0
var _apex := 0.0
var _vy_face := 0.0
var _crashed := false
var _pitch0 := 0.0
var _rate_x := 0.0
var _rate_lean := 0.0
var _rate_yaw := 0.0
var _phi := 0.0
var _phi_rate := 0.0
var _delta_t := 1.0 / 120.0


## `jitter`: x = entry speed offset (m/s), y = lane offset (m). `overrides`
## replaces single technique numbers (sweeps, --set on the test command line).
func start(p_stunt: String, bike: EBikeBody3D, p_arcade: bool, jumps: Dictionary, jitter := Vector2.ZERO,
		overrides := {}, direction := 1.0) -> void:
	stunt = p_stunt
	arcade = p_arcade
	_bike = bike
	P = (DEFAULTS[stunt]["arcade" if arcade else "realistic"] as Dictionary).duplicate()
	for key: String in overrides:
		P[key] = overrides[key]
	jump = jumps[String(P.jump)]
	_lane_x = float(jump.foot.x) + jitter.y
	_speed = float(P.speed) + jitter.x
	_dir = direction
	_step = 0
	_t = 0.0
	_step_t = 0.0
	_flip = 0.0
	_spin = 0.0
	_air = 0.0
	_air_total = 0.0
	_yaw_max = 0.0
	_roll_max = 0.0
	_roll_early = 0.0
	_thrown = false
	_opened = false
	_crashed = false
	_apex = 0.0
	_vy_face = 0.0
	_phi = 0.0
	_phi_rate = 0.0
	result = {}


func tick(delta: float) -> bool:
	_t += delta
	_delta_t = delta
	var t := _bike.get_telemetry()
	var xf := _bike.global_transform
	var vel := _bike.linear_velocity
	var dt := _t - _step_t
	var pitch: float = t.pitch_angle
	var pitch_rate := (pitch - _prev_pitch) / delta
	if absf(pitch - _prev_pitch) > PI:
		pitch_rate = 0.0
	_prev_pitch = pitch
	var lean: float = t.lean_angle
	var foot_z: float = jump.foot.z
	var lip_z: float = jump.lip.z
	var d_lip := xf.origin.z - lip_z                   # m before the lip (the lanes head -Z)
	var t_lip := d_lip / maxf(-vel.z, 1.0)
	if bool(t.crashed) and (_step >= 2 or (_step == 1 and dt > 0.2)):
		_crashed = true
		if not result.has("crash_reason"):
			result["crash_reason"] = int(t.crash_reason)
			result["crash_air"] = _air
	match _step:
		0:
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			if dt < delta * 1.5:
				var y: float = _bike.get_spec().geo.com_height + 0.03
				_bike.clear_crash()
				_bike.reset_bike(Transform3D(Basis.IDENTITY, Vector3(_lane_x, y, foot_z + RUNUP)))
				_bike.power_map = int(P.map)
				if _bike.has_method(&"set_state_of_charge"):
					_bike.call(&"set_state_of_charge", 0.9)
			if dt >= SETTLE:
				_go(1)
		1:
			# Run-up: hold the lane and the entry speed, then the lip technique.
			var steer := _lane(xf, _lane_x)
			var throttle := clampf((_speed - float(t.forward_speed)) * 0.35 + 0.08, 0.0, 0.6)
			var brake := clampf((float(t.forward_speed) - _speed - 0.6) * 0.12, 0.0, 0.35)
			var c := {"steer": steer, "throttle": throttle, "front": brake, "rear": 0.0, "lat": 0.0, "fore": 0.0, "crouch": 0.0}
			if xf.origin.z < foot_z + 12.0:
				c.front = 0.0
				c.throttle = clampf((_speed - float(t.forward_speed)) * 0.6 + 0.15, 0.0, 0.8)
			_ground(c, d_lip, t_lip, xf.origin.z < foot_z)
			_bike.set_input(c.steer, c.throttle, c.front, c.rear, c.lat, c.fore, c.crouch)
			if not bool(t.airborne):
				_vy_face = maxf(_vy_face, vel.y)
			if bool(t.airborne) and d_lip < 1.5:
				_prev_basis = xf.basis
				_pitch0 = asin(clampf(-xf.basis.z.y, -1.0, 1.0))
				_takeoff_speed = Vector2(vel.x, vel.z).length()
				_takeoff_y = xf.origin.y
				_go(2)
			elif dt > 25.0 or _crashed:
				_go(3)
		2:
			var q := (_prev_basis.transposed() * xf.basis).get_rotation_quaternion()
			var k := 2.0 if q.w >= 0.0 else -2.0
			_flip += q.x * k
			_spin -= q.y * k
			_prev_basis = xf.basis
			var wb := xf.basis.inverse() * _bike.angular_velocity
			_rate_x = wb.x
			_rate_lean = -wb.z
			_rate_yaw = _bike.angular_velocity.y
			_air += delta
			_apex = maxf(_apex, xf.origin.y - _takeoff_y)
			var hv := Vector2(vel.x, vel.z)
			var f := -xf.basis.z
			var yaw := Vector2(f.x, f.z).angle_to(hv) if xf.basis.y.y > 0.0 else 0.0     # + = nose left of the path
			_yaw_max = maxf(_yaw_max, absf(yaw))
			_roll_max = maxf(_roll_max, absf(lean))
			if _air <= 0.25:
				_roll_early = maxf(_roll_early, absf(lean))
			var c := {"steer": 0.0, "throttle": 0.0, "front": 0.0, "rear": 0.0, "lat": 0.0, "fore": 0.0, "crouch": 0.0}
			_fly(c, t, pitch, pitch_rate, lean, yaw, vel, delta)
			_bike.set_input(c.steer, c.throttle, c.front, c.rear, c.lat, c.fore, c.crouch)
			if trace and Engine.get_physics_frames() % 6 == 0:
				print("     F%d R%d tail %d " % [int(t.front_grounded), int(t.rear_grounded), int(t.tail_contact)], "air %.2f flip %+.0f spin %+.0f pitch %+.0f lean %+.0f yaw %+.0f y %.2f | st %+.2f th %.2f rb %.2f lat %+.2f fore %+.2f cr %+.1f" % [
					_air, rad_to_deg(_flip), rad_to_deg(_spin), rad_to_deg(pitch), rad_to_deg(lean), rad_to_deg(yaw), xf.origin.y,
					c.steer, c.throttle, c.rear, c.lat, c.fore, c.crouch])
			if not bool(t.airborne) and _air > 0.25:
				_air_total = _air
				result["land_pitch_deg"] = rad_to_deg(pitch)
				result["land_yaw_deg"] = rad_to_deg(yaw)
				result["land_lean_deg"] = rad_to_deg(lean)
				result["exit_ratio"] = hv.length() / maxf(_takeoff_speed, 0.1)
				_go(3)
			elif not bool(t.airborne) and _air > 0.0 and dt > 0.1:
				_air = 0.0      # a hop on the face, not the flight
				_go(1)
			elif _crashed or dt > 8.0:
				_air_total = _air
				_go(3)
		3:
			_bike.set_input(_lane(xf, _lane_x) * 0.5, 0.0, 0.15, 0.1)
			if dt > 1.6 or (_crashed and dt > 0.8):
				result.merge({"air_time": _air_total, "flip_deg": rad_to_deg(_flip), "spin_deg": rad_to_deg(_spin),
						"yaw_max_deg": rad_to_deg(_yaw_max), "roll_max_deg": rad_to_deg(_roll_max), "roll_early_deg": rad_to_deg(_roll_early),
						"apex": _apex, "apex_face": _vy_face * _vy_face / 19.62, "takeoff_speed": _takeoff_speed,
						"crashed": _crashed or bool(t.crashed), "entry_speed": _speed})
				return true
	return false


func _go(step: int) -> void:
	_step = step
	_step_t = _t


func _lane(xf: Transform3D, lane_x: float) -> float:
	var f := -xf.basis.z
	var heading := atan2(f.x, -f.z)
	return clampf(-(xf.origin.x - lane_x) * 0.08 - heading * 0.9, -0.35, 0.35)


# ------------------------------------------------------------ techniques ---

func _ground(c: Dictionary, d_lip: float, t_lip: float, on_face: bool) -> void:
	match stunt:
		"backflip", "frontflip":
			if not arcade and t_lip < float(P.pre_t):
				c.fore = float(P.g_fore)
				c.crouch = float(P.g_crouch)
			if d_lip < float(P.thr_d):
				c.throttle = float(P.g_throttle)
				c.front = float(P.get("g_front", 0.0))
		"whip":
			if d_lip < float(P.carve_d):
				c.steer = -_dir * float(P.carve_steer)      # countersteer: the bike falls to _dir
				c.lat = _dir * float(P.carve_lat)
				c.throttle = float(P.carve_throttle)
		"scrub":
			if d_lip < float(P.carve_d):
				c.steer = -_dir * float(P.carve_steer)
				c.lat = _dir * float(P.carve_lat)
				c.throttle = float(P.carve_throttle)
				c.crouch = float(P.carve_crouch)
		"spin360":
			if d_lip < float(P.pre_d):
				c.steer = _dir * float(P.g_steer)


func _fly(c: Dictionary, t: Dictionary, pitch: float, pitch_rate: float, lean: float, yaw: float, vel: Vector3, _delta: float) -> void:
	# Default: fly it level like a rider (throttle / rear brake and weight).
	var land_pitch := -deg_to_rad(float(jump.get("landing_angle_deg", 0.0))) * 0.6
	var want := clampf(atan2(vel.y, Vector2(vel.x, vel.z).length()) * 0.5, land_pitch, deg_to_rad(8.0))
	var e := want - pitch
	if not arcade:
		c.throttle = clampf(e * 6.0 - pitch_rate * 1.0, 0.0, 1.0)
		c.rear = clampf(-e * 5.0 + pitch_rate * 1.0 - 0.15, 0.0, 1.0)
		c.fore = clampf(-e * 5.0 + pitch_rate * 0.8, -1.0, 1.0)
	match stunt:
		"backflip", "frontflip":
			var s := 1.0 if stunt == "backflip" else -1.0
			var done := s * _flip
			if not _opened and done >= deg_to_rad(float(P.open_deg)):
				_opened = true
			if not _opened:
				c.fore = -s
				c.crouch = 0.0 if arcade else 1.0
				c.throttle = (1.0 if s > 0.0 else 0.0) if not arcade else 0.0
				c.rear = 0.0 if s > 0.0 else 1.0
				c.front = 0.0 if s > 0.0 else 1.0
			else:
				# Spot the landing: pitch to the landing slope, rate to zero.
				var target := -deg_to_rad(float(jump.get("landing_angle_deg", 0.0)) + float(P.land_bias_deg))
				if P.has("land_abs_deg"):
					target = deg_to_rad(float(P.land_abs_deg))
				# (rotation still to go, from the integrated angle: the pitch
				# reading is no use upside down)
				var err := s * TAU + (target - _pitch0) - _flip
				var u := float(P.kp) * err - float(P.kd) * _rate_x      # + = wants more nose-up
				c.crouch = 0.0
				c.front = 0.0
				if arcade:
					c.fore = clampf(-u * 0.6, -1.0, 1.0)
					c.throttle = 0.0
					c.rear = 0.0
				else:
					c.fore = clampf(-u, -1.0, 1.0)
					c.throttle = clampf(u, 0.0, 1.0)
					c.rear = clampf(-u, 0.0, 1.0)
		"whip":
			# Flick it off the lip, throw the weight, then bring roll and yaw
			# back with the opposite weight and bars. The wheels' gyroscopic
			# effect swings the bike round and back by itself in about 1.5 s
			# at this speed: the flight has to be about that long.
			var peak := maxf(_yaw_max, _roll_max)
			if not _thrown and (peak >= deg_to_rad(float(P.throw_deg)) or _air > float(P.throw_t)):
				_thrown = true
			if _thrown:
				c.steer = clampf(float(P.ky) * yaw, -1.0, 1.0)
				c.lat = clampf(-float(P.kl) * lean - float(P.kld) * _rate_lean, -1.0, 1.0)
			else:
				c.steer = -_dir * float(P.throw_steer)
				c.lat = _dir * float(P.throw_lat)
		"scrub":
			if _air < float(P.hold_t):
				c.lat = _dir * 1.0
				c.steer = -_dir * float(P.get("air_steer", P.carve_steer))
			else:
				c.lat = clampf(-float(P.kl) * lean - float(P.kld) * _rate_lean, -1.0, 1.0)
				c.steer = clampf(float(P.get("ky", 2.0)) * yaw, -1.0, 1.0)
			c.crouch = float(P.air_crouch)
		"spin360":
			var done := absf(_spin)
			if done < deg_to_rad(float(P.stop_deg)):
				c.steer = _dir * float(P.spin_steer)
			else:
				c.steer = clampf(float(P.ky) * yaw, -1.0, 1.0)


## Seconds until the bike's ballistic path meets the landing (the line from
## the knuckle to the end of the landing, the table before it).
func _time_to_land() -> float:
	var pos := _bike.global_position
	var vel := _bike.linear_velocity
	var k: Vector3 = jump.knuckle
	var e: Vector3 = jump.end
	var h: float = _bike.get_spec().geo.com_height
	var vz := minf(vel.z, -1.0)
	var best := 5.0
	for i in 200:
		var tt := 0.02 * (i + 1)
		var z := pos.z + vz * tt
		var y := pos.y + vel.y * tt - 4.905 * tt * tt - h
		var ground := k.y
		if z < k.z:
			ground = lerpf(k.y, e.y, clampf((k.z - z) / maxf(k.z - e.z, 0.1), 0.0, 1.0))
		if y <= ground:
			best = tt
			break
	return best

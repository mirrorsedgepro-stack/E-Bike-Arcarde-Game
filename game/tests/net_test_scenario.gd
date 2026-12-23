class_name NetTestScenario
extends RefCounted
## Deterministic scripted bike trajectories for the multiplayer integration
## test. Every trajectory is a pure function of SERVER time, so any client can
## compute where any other client's bike truly is at the instant its proxy is
## displaying, and measure the interpolation error.

const C_NEAR_FROM_MS := 12000.0    ## C teleports next to A/B at this server time
const C_NEAR_UNTIL_MS := 19000.0   ## and back to the far corner at this one

# Outputs of eval().
static var pos := Vector3.ZERO     ## global
static var vel := Vector3.ZERO
static var yaw := 0.0
static var lean := 0.0


static func _circle(cx: float, cz: float, radius: float, speed: float, t_ms: float, phase: float = 0.0) -> void:
	if radius <= 0.0 or speed == 0.0:
		pos = Vector3(cx, 0.6, cz)
		vel = Vector3.ZERO
		yaw = phase
		lean = 0.0
		return
	var a := speed / radius * t_ms * 0.001 + phase
	pos = Vector3(cx + radius * cos(a), 0.6, cz + radius * sin(a))
	vel = Vector3(-sin(a), 0.0, cos(a)) * speed
	yaw = atan2(-vel.x, -vel.z)
	lean = atan(speed * speed / (radius * 9.81))       # turning right (clockwise from above)


## Evaluates the trajectory of the client called `name` at server time `t_ms`.
static func eval(name: String, t_ms: float) -> void:
	match name:
		"A": _circle(500.0, 500.0, 60.0, 15.0, t_ms)                 # chunk (8,8)
		"B": _circle(1500.0, 500.0, 80.0, 20.0, t_ms)                # chunk (9,8): A's neighbour
		"C":
			if t_ms >= C_NEAR_FROM_MS and t_ms < C_NEAR_UNTIL_MS:
				_circle(520.0, 1480.0, 40.0, 10.0, t_ms)             # chunk (8,9): next to A and B
			else:
				_circle(-5500.0, -5500.0, 50.0, 12.0, t_ms)          # chunk (2,2): far away
		"D": _circle(500.0, 450.0, 0.0, 0.0, t_ms)                   # parked in A's chunk (dead-band)
		"X": _circle(-3500.0, 3500.0, 30.0, 9.0, t_ms)               # lone rider, chunk (4,11)
		_:
			# Bench riders "P<n>": all inside chunk (8,8).
			var n := name.substr(1).to_int()
			_circle(500.0, 500.0, 20.0 + n * 12.0, 8.0 + n * 2.0, t_ms, n * 0.7)


static func rotation() -> Quaternion:
	return Quaternion(Vector3.UP, yaw) * Quaternion(Vector3.FORWARD, lean)


class Source:
	extends NetSnapshotSource
	## Scripted bike streamed by the headless test clients.
	var name := "A"
	var client: NetClient
	var _last := Vector3.ZERO
	var _have := false

	func capture(out: NetBikeSnapshot, _origin: Vector3) -> bool:
		var t := client.server_time_ms()
		NetTestScenario.eval(name, t)
		var p := NetTestScenario.pos
		var v := NetTestScenario.vel
		out.set_global(p.x, p.y, p.z)
		out.rot = NetTestScenario.rotation()
		out.lin_vel = v
		out.ang_vel = Vector3(0.0, -v.length() / 60.0, 0.0)
		out.steer = 0.05
		var moving := 1.0 if v.length_squared() > 0.01 else 0.0     # a parked bike is truly still
		out.fork = 0.35 + 0.1 * sin(t * 0.006) * moving
		out.shock = 0.35 + 0.1 * cos(t * 0.006) * moving
		out.spin_front = v.length() / 0.34
		out.spin_rear = v.length() / 0.34
		out.throttle = 0.4
		out.motor_rpm = v.length() * 200.0
		out.flags = NetProtocol.BF_FRONT_GROUNDED | NetProtocol.BF_REAR_GROUNDED
		out.surf_front = 0
		out.surf_rear = 0
		out.has_ik = false
		if _have and p.distance_to(_last) > 8.0:
			out.flags |= NetProtocol.BF_TELEPORT
		_last = p
		_have = true
		return true

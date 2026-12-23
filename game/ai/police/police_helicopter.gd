class_name PoliceHelicopter
extends PoliceUnit
## Air Wing helicopter (heat 4-5). Flies in at altitude, orbits the rider it
## tracks with the searchlight on and gives the whole group line of sight
## through open sky. It cannot see a rider who is COVERED (tunnel lanes, or
## player_state.covered from the host: under a roof / bridge / dense canopy);
## after `heli_cover_lose_s` under cover it loses the track and widens its
## orbit around the last position. It leaves when the fuel time runs out.

enum Mode { INBOUND, TRACK, SEARCH, LEAVE }

var mode := Mode.INBOUND
var vel := Vector3.ZERO
var phi := 0.0
var fuel_s := 0.0
var covered_t := 0.0
var center := Vector3.ZERO
var altitude := 70.0
var gone := false                  ## left the area: the director may despawn it


func start(p: Vector3, toward: Vector3, p_fuel: float) -> void:
	pos = p
	center = toward
	vel = Vector3.ZERO
	fuel_s = p_fuel
	mode = Mode.INBOUND
	covered_t = 0.0
	gone = false
	phi = atan2(p.z - toward.z, p.x - toward.x)
	order = Order.AIR
	role = Role.AIR
	lights = true
	siren = false
	edge = -1
	_write()


func sense(r: HeatSystem.PlayerRec, hs: HeatSystem) -> bool:
	if mode == Mode.LEAVE or r.covered:
		return false
	# The air wing only joins pursuits: it is not a witness of new offenders.
	if r.heat == 0:
		return false
	var dx := r.pos.x - gx
	var dz := r.pos.z - gz
	var range_m := hs.tuning.heli_sight_range_m
	return dx * dx + dz * dz <= range_m * range_m


func _tick(dt: float, _world: NpcWorld) -> void:
	if not on_duty:
		return
	var t := tuning
	var r := heat.get_rec(target_id)
	var tracking := false
	if mode != Mode.LEAVE:
		if mode != Mode.INBOUND:
			fuel_s -= dt
		if order == Order.RETURN or fuel_s <= 0.0 or r == null or r.heat <= 0:
			mode = Mode.LEAVE
		elif sees(r.id):
			center = r.pos
			covered_t = 0.0
			mode = Mode.TRACK
			tracking = true
			altitude = t.by_heat_f(t.heli_altitude_m, r.heat)
		else:
			if r.seen:
				center = r.last_seen       # radioed in by a ground unit
			covered_t += dt
			if mode == Mode.TRACK and covered_t >= t.heli_cover_lose_s:
				mode = Mode.SEARCH
	var goal := Vector3.ZERO
	if mode == Mode.LEAVE:
		var out := Vector3(pos.x - center.x, 0.0, pos.z - center.z)
		if out.length_squared() < 1.0:
			out = Vector3(1.0, 0.0, 0.0)
		out = out.normalized()
		goal = pos + out * 500.0
		goal.y = center.y + altitude + 60.0
		released_s += dt
		if dist_to(center) > t.heli_spawn_dist_m:
			gone = true
	else:
		var radius := t.heli_orbit_radius_m
		if mode == Mode.SEARCH:
			radius *= minf(4.0, 1.5 + covered_t * 0.06)
		phi = fposmod(phi + t.heli_orbit_speed / radius * dt, TAU)
		goal = Vector3(center.x + cos(phi) * radius, center.y + altitude, center.z + sin(phi) * radius)
	var to := goal - pos
	var d := to.length()
	var want := Vector3.ZERO
	if d > 0.01:
		# braking curve: no overshoot when arriving at speed
		want = to / d * minf(max_speed, minf(d * 0.9, sqrt(2.0 * accel * 0.7 * d)))
	if mode != Mode.LEAVE and d < 120.0:
		# feed-forward: the orbit point moves with the rider and round the circle
		var k := 1.0 - d / 120.0
		want.x += -sin(phi) * t.heli_orbit_speed * k
		want.z += cos(phi) * t.heli_orbit_speed * k
		if tracking and r != null:
			want.x += r.vel.x * k
			want.z += r.vel.z * k
		want = want.limit_length(max_speed)
	vel = vel.move_toward(want, accel * dt)
	pos += vel * dt
	v = vel.length()
	if v > 1.0:
		heading = Vector3(vel.x, 0.0, vel.z)
		var hl := heading.length()
		heading = heading / hl if hl > 0.01 else Vector3(0.0, 0.0, -1.0)
	gx = pos.x
	gy = pos.y
	gz = pos.z
	yaw = atan2(-heading.x, -heading.z)
	pitch = -clampf(v / max_speed, 0.0, 1.0) * 0.18
	speed = v
	var f := NetProtocol.NF_LIGHTS
	if tracking and dist_to(center) <= t.heli_spot_range_m:
		f |= NetProtocol.NF_SPOTLIGHT
	if teleport_ticks > 0:
		teleport_ticks -= 1
		f |= NetProtocol.NF_TELEPORT
	flags = f
	state = (order & 0x0F) | ((role & 0x0F) << 4) | 0  # mode is implied by NF_SPOTLIGHT

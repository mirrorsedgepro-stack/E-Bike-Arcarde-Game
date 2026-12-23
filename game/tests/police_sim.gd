class_name PoliceSim
extends RefCounted
## Headless harness for the police tests: the procedural grid city
## (RoadGraphGrid), a WorldContext with the building footprints as occluders,
## a PursuitState, the PoliceDirector and scripted riders. No NpcWorld: the
## director ticks the units itself (police_world_test.gd covers NpcWorld).

const DT := 1.0 / 30.0
const LANE := 1.65                     ## rider offset left of a street centre line


## A scripted "player": follows a waypoint loop with accel / brake / corner
## limits and reacts to police units the way a rider has to (it cannot ride
## through a car): it brakes behind a blocking unit and, with `can_swerve`,
## moves over when the space beside is free.
class Rider:
	extends RefCounted
	var id := 1
	var pos := Vector3.ZERO
	var vel := Vector3.ZERO
	var speed := 0.0
	var dir := Vector3(0.0, 0.0, 1.0)
	var top_speed := 14.0
	var accel := 4.5
	var brake := 7.0
	var corner_speed := 7.0
	var can_swerve := false
	var thread_speed := 5.0            ## through a roadblock gap
	var tier := 1
	var state := {"speed": 0.0, "wheelie": false, "airborne": false, "on_footpath": false,
			"bike_tier": 1, "crashed": false, "covered": false}
	var pts := PackedVector3Array()
	var loop := true
	var seg := 0
	var seg_s := 0.0
	var dodge := 0.0
	var done := false
	var stopped := false               ## scripted halt
	var blocked_s := 0.0
	var turn_t := 99.0                 ## since the last (instant, scripted) corner

	func set_path(p: PackedVector3Array, p_loop: bool = true) -> void:
		pts = p
		loop = p_loop
		turn_t = 0.0
		seg = 0
		seg_s = 0.0
		pos = p[0]
		dir = (p[1] - p[0]).normalized()
		done = false

	func _next(i: int) -> int:
		return (i + 1) % pts.size() if loop else mini(i + 1, pts.size() - 1)

	func step(dt: float, units: Array) -> void:
		state["bike_tier"] = tier
		turn_t += dt
		if pts.size() < 2 or done or stopped:
			speed = maxf(0.0, speed - brake * dt)
			vel = dir * speed
			pos += vel * dt
			state["speed"] = speed
			return
		var a := pts[seg]
		var b := pts[_next(seg)]
		var seg_len := a.distance_to(b)
		var d := (b - a) / maxf(seg_len, 0.001)
		dir = d
		var want := top_speed
		# Corner ahead.
		var c := pts[_next(_next(seg))]
		var to_next := seg_len - seg_s
		var turn := 1.0
		if c != b:
			turn = d.dot((c - b).normalized())
		if turn < 0.95 or (not loop and _next(seg) == pts.size() - 1):
			var vc := corner_speed if turn < 0.95 else 0.0
			want = minf(want, sqrt(vc * vc + 2.0 * brake * 0.8 * maxf(0.0, to_next - 1.0)))
		# Police units in the way.
		var rx := -d.z
		var rz := d.x
		var lat_goal := 0.0
		var cap := 1e9
		var left_busy := false
		var right_busy := false
		var block_lat := 0.0
		var block_gap := 0.0
		var hold := false
		for u: PoliceUnit in units:
			if not u.on_duty or u.kind == PoliceUnit.Kind.HELI:
				continue
			var relx := u.pos.x - pos.x
			var relz := u.pos.z - pos.z
			var lon := relx * d.x + relz * d.z
			var lat := relx * rx + relz * rz - dodge
			var half := u.length * 0.5
			if u.kind == PoliceUnit.Kind.ROADBLOCK:
				# Thread the gap slowly.
				if lon > -6.0 and lon < 30.0 and absf(lat) < 12.0:
					cap = minf(cap, sqrt(thread_speed * thread_speed + 2.0 * brake * maxf(0.0, lon - 8.0)))
				continue
			if lon > -half - 2.0 and lon < half + 7.0:
				if lat < -1.2 and lat > -4.4:
					left_busy = true
				elif lat > 1.2 and lat < 4.4:
					right_busy = true
			# Still alongside a unit: do not cut back in.
			if lon > -half - 4.0 and lon < half + 1.0 and absf(lat) < 4.4:
				hold = true
			var need := half + 3.0 + speed * 0.6
			if lon > 0.0 and lon < need + 10.0 and absf(lat) < 1.5:
				var uv := u.heading.x * d.x * u.v + u.heading.z * d.z * u.v
				var gap := lon - half - 2.5
				var c2 := sqrt(maxf(uv, 0.0) * maxf(uv, 0.0) + 2.0 * brake * maxf(0.0, gap))
				if gap < 1.0:
					c2 = minf(c2, maxf(uv, 0.0))
				if c2 < cap:
					cap = c2
					block_lat = lat
					block_gap = gap
		if cap < want and can_swerve:
			# Go round on the free side.
			if not right_busy and block_lat <= 0.3:
				lat_goal = dodge + block_lat + 2.9
			elif not left_busy and block_lat >= -0.3:
				lat_goal = dodge + block_lat - 2.9
			lat_goal = clampf(lat_goal, -3.2, 5.0)
			if lat_goal != 0.0 and block_gap > 1.0:
				# creep up while moving over; full speed once clear to the side
				cap = maxf(cap, minf(want * 0.8, 2.5))
		elif hold:
			lat_goal = dodge
		want = minf(want, cap)
		if want < 1.0 and top_speed > 1.0:
			blocked_s += dt
		if want > speed:
			speed = minf(want, speed + accel * dt)
		else:
			speed = maxf(want, speed - brake * dt)
		if not loop and _next(seg) == pts.size() - 1 and to_next < 1.6 and speed < 0.3:
			done = true
		dodge = move_toward(dodge, lat_goal, minf(3.0, 0.3 * speed) * dt)
		seg_s += speed * dt
		while seg_s >= seg_len:
			if not loop and _next(seg) == pts.size() - 1:
				seg_s = seg_len
				done = true
				break
			seg_s -= seg_len
			seg = _next(seg)
			turn_t = 0.0
			a = pts[seg]
			b = pts[_next(seg)]
			seg_len = a.distance_to(b)
			d = (b - a) / maxf(seg_len, 0.001)
			dir = d
			rx = -d.z
			rz = d.x
		var np := a + d * seg_s + Vector3(rx, 0.0, rz) * dodge
		vel = (np - pos) / dt
		pos = np
		state["speed"] = speed


var grid: RoadGraphGrid
var graph: RoadGraph
var ctx: WorldContext
var pursuit: PursuitState
var director: PoliceDirector
var heat: HeatSystem
var tuning: PoliceTuning
var world: NpcWorld                    ## optional: set after director.attach_world()
var riders: Array[Rider] = []
var time_s := 0.0
var ticks := 0
var events: Array[String] = []

# statistics
var min_approach := 1e9                ## rider <-> ground unit centre distance
var min_approach_kind := -1
var min_police_approach := 1e9         ## same, only while the unit moves toward the rider
var min_police_kind := -1
var min_police_info := ""
var trace_below := 0.0                 ## debugging: print every unit closer than this
var max_step_ratio := 0.0              ## displacement / (class max speed * dt)
var max_step_kind := -1
var _prev: Dictionary = {}


func _init(p_seed: int = 1, blocks: int = 6, ambient: int = 0, p_tuning: PoliceTuning = null) -> void:
	grid = RoadGraphGrid.new()
	grid.blocks_x = blocks
	grid.blocks_z = blocks
	graph = grid.build()
	ctx = WorldContext.new(graph)
	grid.add_occluders(ctx, 20.0)
	pursuit = PursuitState.new()
	tuning = p_tuning if p_tuning != null else PoliceTuning.new()
	tuning.ambient_per_player = ambient
	director = PoliceDirector.new()
	director.setup(ctx, pursuit, p_seed, tuning)
	heat = director.heat
	heat.drive_pursuit_update = true
	heat.log_enabled = true
	heat.pursuit_started.connect(func(p: int, g: int) -> void: events.append("started %d g%d" % [p, g]))
	heat.heat_changed.connect(func(p: int, a: int, b: int, why: StringName) -> void: events.append("heat %d %d>%d %s" % [p, a, b, why]))
	heat.lost_sight.connect(func(p: int, _pos: Vector3) -> void: events.append("lost %d" % p))
	heat.escaped.connect(func(p: int, cash: int, _m: float) -> void: events.append("escaped %d $%d" % [p, cash]))
	heat.busted.connect(func(p: int, fine: int) -> void: events.append("busted %d $%d" % [p, fine]))
	heat.unit_dispatched.connect(func(g: int, _u: int, type: int, _r: int) -> void: events.append("dispatch g%d t%d" % [g, type]))
	heat.unit_stuck.connect(func(g: int, _u: int, _p: Vector3, _h: Vector3) -> void: events.append("stuck g%d" % g))
	heat.roadblock_placed.connect(func(g: int, _p: Vector3) -> void: events.append("roadblock g%d" % g))
	heat.roadblock_removed.connect(func(g: int, _p: Vector3, by: bool) -> void: events.append("roadblock_removed g%d %s" % [g, by]))


func free_refs() -> void:
	# Break the RefCounted cycles so headless runs exit clean.
	for u: PoliceUnit in director.units:
		u.director = null
		u.heat = null
	for k: Variant in director._pool:
		for u: PoliceUnit in director._pool[k]:
			u.director = null
			u.heat = null
	for c: PursuitCoordinator in director._coord_list:
		c.director = null
	director.units.clear()
	director.heat = null


func add_rider(id: int, path: PackedVector3Array, top_speed: float, loop: bool = true) -> Rider:
	var r := Rider.new()
	r.id = id
	r.top_speed = top_speed
	r.set_path(path, loop)
	riders.append(r)
	ctx.set_player(id, r.pos, r.vel, r.state)
	return r


func count_events(prefix: String) -> int:
	var n := 0
	for e: String in events:
		if e.begins_with(prefix):
			n += 1
	return n


func has_event(prefix: String) -> bool:
	return count_events(prefix) > 0


func step() -> void:
	for r: Rider in riders:
		r.step(DT, director.units)
		ctx.set_player(r.id, r.pos, r.vel, r.state)
	_prev.clear()
	for u: PoliceUnit in director.units:
		_prev[u] = u.pos
	time_s += DT
	ticks += 1
	ctx.world_time_s = time_s
	director.tick(DT, int(time_s * 1000.0))
	if world != null:
		world.tick(DT, int(time_s * 1000.0))
	for u: PoliceUnit in director.units:
		if u.spawn_tick != heat.tick_count and _prev.has(u) and u.max_speed > 0.0:
			var ratio := (u.pos - (_prev[u] as Vector3)).length() / (u.max_speed * DT)
			if ratio > max_step_ratio:
				max_step_ratio = ratio
				max_step_kind = u.kind
		if u.kind == PoliceUnit.Kind.HELI or not u.on_duty:
			continue
		var uv: Vector3 = (u.pos - (_prev[u] as Vector3)) / DT if _prev.has(u) else Vector3.ZERO
		for r: Rider in riders:
			var dx := r.pos.x - u.pos.x
			var dz := r.pos.z - u.pos.z
			var d := sqrt(dx * dx + dz * dz)
			if absf(u.pos.y - r.pos.y) >= 4.0:
				continue
			if d < min_approach:
				min_approach = d
				min_approach_kind = u.kind
			# Police-caused: the unit is moving toward the rider and faster
			# than the rider is moving toward the unit (a scripted rider who
			# rides into a car that is stopping for them does not count, nor
			# does the 1.5 s after one of the script's instant 90 degree turns
			# across a unit's bow, which no driver could react to).
			if d < min_police_approach and d > 0.001:
				var closing := (uv.x * dx + uv.z * dz) / d
				var rider_closing := -(r.vel.x * dx + r.vel.z * dz) / d
				if closing > 1.0 and closing > rider_closing and r.turn_t > 1.5:
					min_police_approach = d
					min_police_kind = u.kind
					min_police_info = "t=%.1f kind %d order %d role %d form %s v=%.1f closing %.1f rider v=%.1f" % [time_s, u.kind, u.order, u.role,
							u.in_formation, u.v, closing, r.speed]
			if trace_below > 0.0 and d < trace_below:
				print("   TRACE t=%.2f d=%.2f u(%.1f,%.1f) h(%.2f,%.2f) v=%.1f k%d o%d r%d F%s lock=%s fa=%.1f fl=%.1f | rider (%.1f,%.1f) dir(%.1f,%.1f) v=%.1f dodge=%.1f" % [time_s, d, u.pos.x, u.pos.z,
						u.heading.x, u.heading.z, u.v, u.kind, u.order, u.role, u.in_formation, u.box_locked, u.form_ahead, u.form_lateral, r.pos.x, r.pos.z, r.dir.x, r.dir.z, r.speed, r.dodge])


## Runs for `seconds` or until `until` returns true. Returns the time run.
func run(seconds: float, until: Callable = Callable()) -> float:
	var t0 := time_s
	var n := int(seconds / DT)
	for i: int in n:
		step()
		if until.is_valid() and until.call():
			break
	return time_s - t0


# ----------------------------------------------------------------- helpers ---

## Lane-centre point on street `axis` ("x" = runs along z at line_x(i)) for a
## rider heading in +dir along it. Left-hand traffic: keep left.
func on_vertical(i: int, z: float, heading_south: bool) -> Vector3:
	# heading +z: left is +x; heading -z: left is -x
	return Vector3(grid.line_x(i) + (LANE if heading_south else -LANE), grid.origin.y, z)


func on_horizontal(j: int, x: float, heading_east: bool) -> Vector3:
	# heading +x: left is -z; heading -x: left is +z
	return Vector3(x, grid.origin.y, grid.line_z(j) + (-LANE if heading_east else LANE))


func car_edge_near(p: Vector3, heading: Vector3 = Vector3.ZERO) -> int:
	var best := -1
	var best_d := 1e9
	for e: int in graph.edge_count():
		if not graph.is_car_lane(e) or (graph.edge_flags(e) & RoadGraph.EF_JUNCTION) != 0:
			continue
		graph.project_on_edge(e, p)
		if heading != Vector3.ZERO and graph.sample_dir(e, graph.near_s).dot(heading) < 0.5:
			continue
		if graph.near_dist < best_d:
			best_d = graph.near_dist
			best = e
	return best


## Spawns a unit on the car lane nearest `p` running along `heading`.
func unit_at(kind: int, p: Vector3, heading: Vector3 = Vector3.ZERO) -> PoliceUnit:
	var e := car_edge_near(p, heading)
	graph.project_on_edge(e, p)
	var u := director.spawn_unit(kind, e, graph.near_s)
	u.order_patrol()
	return u


## A parked witness: on duty, never moves.
func static_unit(kind: int, p: Vector3, heading: Vector3 = Vector3.ZERO) -> PoliceUnit:
	var u := unit_at(kind, p, heading)
	u.order = PoliceUnit.Order.STATIC
	return u

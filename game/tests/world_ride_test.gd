extends Node3D
## Rides the real bike through the streamed Oran Park map: from the town spawn
## along the lane graph (a route of 2+ km through at least two roundabouts and
## across at least three chunk borders), then off the road onto the grass.
## The rider is VenueAiRider on a line built from the lane centre lines.
##
##   godot --headless --path game --fixed-fps 120 res://tests/world_ride_test.tscn
##   ... -- --trace          position log every 2 s
##
## Exit code 0 = pass (or skipped: map data not installed), 1 = fail.

const ROUTE_MIN_M := 2100.0
const ROUTE_MAX_M := 4200.0
const TOP_SPEED := 12.5            # m/s (45 km/h)
const VEER_LENGTH := 75.0
const VEER_RADIUS := 8.0
const VEER_ANGLE := 0.9            # rad
const KERB_SPEED := 4.5            # m/s

var failures: PackedStringArray = []
var checks := 0
var session: OranParkMap
var bike: EBikeBody3D
var ai: VenueAiRider
var trace := false

var _route: PackedInt32Array
var _road_len := 0.0
var _line := PackedVector3Array()
var _round_ids := {}
var _time := 0.0
var _ticks := 0
var _surf_road := {}
var _surf_grass := {}
var _road_ticks := 0
var _asphalt_ticks := 0
var _grass_ticks := 0
var _borders := 0
var _last_chunk := Vector2i(-99, -99)
var _rounds_seen := {}
var _crashes := 0
var _odometer := 0.0
var _last_pos := Vector3.ZERO
var _max_speed := 0.0
var _min_clear := 1.0e9
var _done := false
var _first_grass_s := -1.0
var _stuck_t := 0.0
var _wall0 := 0
var _air_ticks := 0
var _max_xt_road := 0.0
var _fell := false
var _max_xt_at := ""
var _buildings: WorldCollision


func check(ok: bool, what: String) -> void:
	checks += 1
	print("%s  %s" % ["PASS" if ok else "FAIL", what])
	if not ok:
		failures.append(what)


func _ready() -> void:
	trace = OS.get_cmdline_user_args().has("--trace")
	var def := MapRegistry.get_map(&"oran_park")
	if def == null or not def.playable:
		print("SKIP  world_ride_test: the Oran Park map data is not installed (tools/install_oran_park.sh --link game/assets)")
		get_tree().quit(0)
		set_physics_process(false)
		return
	_wall0 = Time.get_ticks_msec()
	session = def.instantiate() as OranParkMap
	session.map_def = def
	session.add_to_group(&"map_session")
	add_child(session)
	bike = session.bike
	if session.streamer == null and session.graph == null and not str(session.asset_note).is_empty():
		# Playable, but on its empty fallback pad: the git-ignored map data is absent.
		print("SKIP  world_ride_test: %s" % session.asset_note)
		get_tree().quit(0)
		set_physics_process(false)
		return
	if bike == null or session.graph == null or session.spawn_edge < 0 or session.streamer == null:
		print("FAIL  world_ride_test: the map did not come up (bike %s, graph %s, spawn edge %d): %s" % [bike != null, session.graph != null, session.spawn_edge, session.asset_note])
		get_tree().quit(1)
		set_physics_process(false)
		return
	print("    map up in %d ms; spawn on edge %d at %s" % [Time.get_ticks_msec() - _wall0, session.spawn_edge, bike.global_position])
	session.rider_input.enabled = false
	session.chase_camera.set_process(false)
	if not _plan_route():
		print("FAIL  world_ride_test: no route of %.0f m through 2 roundabouts and 3 chunk borders found from the spawn lane" % ROUTE_MIN_M)
		get_tree().quit(1)
		set_physics_process(false)
		return
	var layout := VenueInfo.Layout.new()
	layout.id = &"route"
	layout.closed = false
	layout.line = _line
	layout.line_step = 1.0
	layout.length = _line.size() - 1.0
	var hw := PackedFloat32Array()
	hw.resize(_line.size())
	hw.fill(1.6)
	layout.half_width = hw
	# Slow down to leave the road: the kerb is a 0.15 m step, taken at an angle.
	layout.ai = {"mu": 0.9, "lat_g": 0.24, "brake_g": 0.3, "top": TOP_SPEED,
			"zones": [{"s0": _road_len - 12.0, "s1": _road_len + 22.0, "v": KERB_SPEED}]}
	ai = VenueAiRider.new()
	ai.name = "Ai"
	add_child(ai)
	ai.setup(bike, layout, 3)
	# On the grass: keep rolling (the rider's traction management closes the
	# throttle with the steering, which stalls the bike on soft ground).
	ai.modifier = func(a: VenueAiRider, c: Dictionary) -> void:
		var v := float(bike.get_telemetry().forward_speed)
		if a.s > _road_len - 4.0 and a.s < _road_len + 12.0:
			c.throttle = clampf((KERB_SPEED - v) * 0.3, 0.05, 0.3)      # gently over the kerb (no wheelie)
		elif a.s >= _road_len + 12.0 and v < 6.0:
			c.throttle = maxf(float(c.throttle), 0.4)
			c.front_brake = 0.0
			c.rear_brake = 0.0
	bike.crashed.connect(func(reason: int) -> void:
		_crashes += 1
		print("    crash (reason %d) at s = %.0f m, %s" % [reason, ai.s, bike.global_position]))
	_last_pos = bike.global_position


# ------------------------------------------------------------------ route ---

func _plan_route() -> bool:
	var g := session.graph
	_buildings = WorldCollision.new()
	_buildings.open(session.data.map_dir)
	_buildings.lazy = true
	var rng := RandomNumberGenerator.new()
	rng.seed = 2026
	var best: PackedInt32Array
	var best_score := -1.0
	for attempt in 3000:
		var route := PackedInt32Array([session.spawn_edge])
		var used := {session.spawn_edge: true}
		var length := g.edge_length[session.spawn_edge] * 0.65
		var rounds := {}
		var borders := 0
		var chunk := WorldData.chunk_of(g.edge_start(session.spawn_edge).x, g.edge_start(session.spawn_edge).z)
		var e := session.spawn_edge
		var ok := false
		while length < ROUTE_MAX_M:
			var options: Array = []
			for n: Array in g.next_edges(e):
				var to: int = n[0]
				if used.has(to) or not g.is_car(to) or to == g.edge_opposite[e]:
					continue
				if g.edge_opposite[to] >= 0 and used.has(g.edge_opposite[to]):
					continue                                   # no coming back on the same street
				if int(n[1]) == 4:                             # u-turn
					continue
				options.append(to)
			if options.is_empty():
				break
			e = options[rng.randi() % options.size()]
			used[e] = true
			route.append(e)
			length += g.edge_length[e]
			if g.in_roundabout(e):
				rounds[g.roundabout_of(e)] = true
			var c := WorldData.chunk_of(g.edge_end(e).x, g.edge_end(e).z)
			if c != chunk:
				borders += 1
				chunk = c
			if length >= ROUTE_MIN_M and rounds.size() >= 2 and borders >= 3 and not g.in_roundabout(e) and g.edge_length[e] > 40.0:
				var veer := _veer_line(route)
				if not veer.is_empty():
					ok = true
					break
		if ok:
			var score := 10000.0 - length
			if score > best_score:
				best_score = score
				best = route
				_round_ids = rounds
			if attempt > 400:
				break
	if best.is_empty():
		return false
	_route = best
	_build_line()
	return true


## Centre line of the route, resampled at 1 m.
func _route_points(route: PackedInt32Array) -> PackedVector3Array:
	var g := session.graph
	var raw := PackedVector3Array()
	for k in route.size():
		var pts := g.edge_points(route[k])
		if k == 0:
			# start where the bike stands
			var start := bike.global_position
			var best_i := 0
			var best_d := 1.0e12
			for i in pts.size():
				var d := Vector2(pts[i].x - start.x, pts[i].z - start.z).length_squared()
				if d < best_d:
					best_d = d
					best_i = i
			pts = pts.slice(best_i)
			pts.insert(0, start)
		for p in pts:
			if raw.is_empty() or Vector2(p.x - raw[raw.size() - 1].x, p.z - raw[raw.size() - 1].z).length() > 0.05:
				raw.append(p)
	return _resample(raw)


static func _resample(raw: PackedVector3Array) -> PackedVector3Array:
	var out := PackedVector3Array()
	if raw.size() < 2:
		return out
	out.append(raw[0])
	var carry := 0.0
	for i in raw.size() - 1:
		var a := Vector2(raw[i].x, raw[i].z)
		var b := Vector2(raw[i + 1].x, raw[i + 1].z)
		var seg := a.distance_to(b)
		var d := 1.0 - carry
		while d <= seg:
			var p := a.lerp(b, d / seg)
			out.append(Vector3(p.x, 0.0, p.y))
			d += 1.0
		carry = fmod(carry + seg, 1.0)
	return out


## A line that leaves the end of the route to one side over open grass, or
## empty when there is a building, a road or anything but grass in the way.
func _veer_line(route: PackedInt32Array) -> PackedVector3Array:
	var g := session.graph
	var pts := g.edge_points(route[route.size() - 1])
	var n := pts.size()
	if n < 2:
		return PackedVector3Array()
	var end := pts[n - 1]
	var dir := Vector2(end.x - pts[n - 2].x, end.z - pts[n - 2].z).normalized()
	# leave 25 m before the end of the lane (before the junction)
	var from := Vector2(end.x, end.z) - dir * 25.0
	for side: float in [-1.0, 1.0]:                       # left first (the kerb side in left-hand traffic)
		var nrm := Vector2(dir.y, -dir.x) * -side         # side -1 = left of the direction of travel
		var line := PackedVector3Array()
		var ok := true
		var p := from
		var u := 0.0
		for d in range(1, int(VEER_LENGTH) + 1):
			# An arc of VEER_RADIUS up to VEER_ANGLE off the road, then straight on:
			# the kerb (1.7 m from the lane centre) is met at about 40 degrees.
			var th := minf((d - 0.5) / VEER_RADIUS, VEER_ANGLE)
			p += dir * cos(th) + nrm * sin(th)
			u += sin(th)
			line.append(Vector3(p.x, 0.0, p.y))
			# The surface raster does not mark buildings (grass runs under them): ask the footprints.
			for probe: Vector2 in [p, p + nrm * 5.0, p - nrm * 5.0, p + dir * 5.0, p - dir * 5.0]:
				if not _buildings.building_at(Vector3(probe.x, 0.0, probe.y)).is_empty():
					ok = false
				elif u > 9.0 and session.data.surface_raw_at(probe.x, probe.y) != WorldData.SURFACE_GRASS:
					ok = false
			if not ok:
				break
		if ok:
			return line
	return PackedVector3Array()


func _build_line() -> void:
	var road := _route_points(_route)
	# cut 25 m before the end, where the veer line starts
	road.resize(maxi(2, road.size() - 25))
	_road_len = road.size() - 1.0
	var veer := _veer_line(_route)
	var all := road
	all.append_array(veer)
	all = _resample(all)
	# Smooth the corners at junctions (lanes meet at an angle): two passes of a +-3 m mean.
	for pass_i in 2:
		var sm := all.duplicate()
		for i in range(3, all.size() - 3):
			var acc := Vector3.ZERO
			for k in range(-3, 4):
				acc += all[i + k]
			sm[i] = acc / 7.0
		all = sm
	for i in all.size():
		all[i].y = session.data.ground_height(all[i].x, all[i].z)
	_line = all
	var g := session.graph
	var rounds := PackedStringArray()
	for id: int in _round_ids:
		var c := g.roundabout_centre(id)
		rounds.append("#%d at (%.0f, %.0f) r %.0f m" % [id, c.x, c.z, g.roundabout_radius(id)])
	print("    route: %d lanes, %.0f m on roads + %.0f m onto the grass, roundabouts: %s" % [_route.size(), _road_len, _line.size() - 1.0 - _road_len, ", ".join(rounds)])
	print("    route ends at (%.0f, %.0f)" % [_line[_line.size() - 1].x, _line[_line.size() - 1].z])


# ------------------------------------------------------------------- ride ---

func _physics_process(delta: float) -> void:
	if _done or bike == null or ai == null:
		return
	_time += delta
	_ticks += 1
	var t: Dictionary = bike.get_telemetry()
	var pos := bike.global_position
	_odometer += Vector2(pos.x - _last_pos.x, pos.z - _last_pos.z).length()
	_last_pos = pos
	var v := float(t.get(&"forward_speed", 0.0))
	_max_speed = maxf(_max_speed, v)
	var c := WorldData.chunk_of(pos.x, pos.z)
	if c != _last_chunk:
		if _last_chunk.x > -99:
			_borders += 1
			if trace:
				print("    [%6.1f] chunk border %s -> %s at s %.0f" % [_time, _last_chunk, c, ai.s])
		_last_chunk = c
	for id: int in _round_ids:
		var rc := session.graph.roundabout_centre(id)
		if Vector2(pos.x - rc.x, pos.z - rc.z).length() < session.graph.roundabout_radius(id) + 6.0:
			_rounds_seen[id] = true
	var surf := int(t.get(&"rear_surface", -1))
	var airborne := bool(t.get(&"airborne", false))
	if ai.s < _road_len and absf(ai.cross_track) > _max_xt_road:
		_max_xt_road = absf(ai.cross_track)
		_max_xt_at = "s = %.0f m, (%.0f, %.0f), %.1f m/s" % [ai.s, pos.x, pos.z, v]
	if airborne:
		_air_ticks += 1
	elif ai.s < _road_len - 2.0:
		_road_ticks += 1
		_surf_road[surf] = int(_surf_road.get(surf, 0)) + 1
		if surf == 0:
			_asphalt_ticks += 1
	elif ai.s > _road_len + 25.0:
		_surf_grass[surf] = int(_surf_grass.get(surf, 0)) + 1
		if surf == WorldData.SURFACE_GRASS:
			_grass_ticks += 1
			if _first_grass_s < 0.0:
				_first_grass_s = ai.s
	if trace and ai.s > _road_len - 5.0 and _ticks % 20 == 0:
		print("    [%6.2f] s %.0f v %.1f xt %+.2f surf %d/%d air %s lean %.0f pitch %.0f pos %s line %s ctl %s" % [_time, ai.s, v, ai.cross_track, int(t.get(&"front_surface", -1)), surf, airborne,
				rad_to_deg(float(t.lean_angle)), rad_to_deg(float(t.pitch_angle)), pos, _line[mini(ai.index + 1, _line.size() - 1)], ai.controls])
	if trace and _ticks % 240 == 0:
		print("    [%6.1f] s %.0f v %.1f xt %+.2f surf %d chunk %s pos %s" % [_time, ai.s, v, ai.cross_track, surf, c, pos])
	_stuck_t = _stuck_t + delta if v < 0.5 else 0.0
	if absf(float(t.lean_angle)) > deg_to_rad(70.0) and not _fell:
		_fell = true
		print("    the bike fell over at s = %.0f m, %s" % [ai.s, pos])
	var finished := ai.s >= _line.size() - 6.0
	if finished or _crashes > 0 or _fell or _stuck_t > 12.0 or _time > 900.0 or session.fall_rescues > 0:
		_done = true
		_report(finished)


func _report(finished: bool) -> void:
	bike.set_input(0.0, 0.0, 0.5, 0.5)
	var st: Dictionary = session.streamer.stats_report()
	print("    rode %.0f m in %.0f s (avg %.1f km/h, max %.1f km/h), wall %.0f s; %d chunk borders; max cross-track %.2f m; airborne ticks %d" % [
			_odometer, _time, _odometer / maxf(_time, 0.1) * 3.6, _max_speed * 3.6, (Time.get_ticks_msec() - _wall0) / 1000.0, _borders, ai.max_cross_track, _air_ticks])
	print("    rear wheel surface on the road part: %s; on the grass part: %s" % [_surf_road, _surf_grass])
	print("    streamer: slices p50 %.2f / p99 %.2f / max %.2f ms, %d chunks unloaded, anchor changes %d" % [
			st.get("slice_p50_ms", 0.0), st.get("slice_p99_ms", 0.0), st.get("max_slice_ms", 0.0), st.get("chunks_unloaded", 0), st.get("anchor_changes", 0)])
	check(finished, "the rider reached the end of the route (s = %.0f of %d m, stuck %.0f s, t = %.0f s)" % [ai.s, _line.size() - 1, _stuck_t, _time])
	check(_crashes == 0 and not _fell, "no crash, the bike never fell over")
	check(session.fall_rescues == 0, "never fell through the world (%d rescues)" % session.fall_rescues)
	check(_odometer >= 2000.0, "rode at least 2 km (%.0f m)" % _odometer)
	check(_rounds_seen.size() >= 2, "went through at least 2 roundabouts (%d)" % _rounds_seen.size())
	check(_borders >= 3, "crossed at least 3 chunk borders (%d)" % _borders)
	var frac := float(_asphalt_ticks) / maxf(_road_ticks, 1.0)
	check(frac >= 0.97, "the wheel is on asphalt on the roads (%.2f %% of %d ticks)" % [frac * 100.0, _road_ticks])
	check(_max_xt_road < 2.5, "the rider stayed in its lane on the roads (max %.2f m off the lane centre at %s)" % [_max_xt_road, _max_xt_at])
	check(_grass_ticks >= 120, "off the road the surface changes to grass (%d ticks on grass, first at s = %.0f m, road ends at %.0f m)" % [_grass_ticks, _first_grass_s, _road_len])
	print("%s  world_ride_test: %d checks, %d failed" % ["PASS" if failures.is_empty() else "FAIL", checks, failures.size()])
	for f in failures:
		print("  failed: " + f)
	get_tree().quit(0 if failures.is_empty() else 1)

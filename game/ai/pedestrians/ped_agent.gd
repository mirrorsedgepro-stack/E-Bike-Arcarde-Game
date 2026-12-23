class_name PedAgent
extends NpcAgent
## Headless pedestrian. Plain numeric state only; no nodes, no physics, no
## per-tick allocation in steady state (graph geometry is cached per 8 m
## segment, neighbours are sampled every `percept_s`, players come from the
## director's per-tick snapshot).
##
## Three navigation modes: PATH (footpath / crossing / steps edges of the road
## graph), STAND (a spot in a SpectatorZone) and WANDER (inside a PedZone
## polygon: beach, park). State machine: docs/PEDESTRIANS.md.

enum { MODE_ABSENT, MODE_PATH, MODE_STAND, MODE_WANDER }
enum { FACE_TRAVEL, FACE_POINT, FACE_PLAYER, FACE_FIXED }
enum { NEXT_UNKNOWN, NEXT_CHOSEN, NEXT_DEAD_END }

const SEG_LEN := 8.0
## A* expansions allowed for a stroll to a destination in the home chunk. A
## destination on a footpath island the walker cannot reach would otherwise
## search the whole network (Oran Park: ~100 ms); it just wanders instead.
const PATH_SEARCH_LIMIT := 1500
const LOD_NEAR_M := 60.0
const LOD_MID_M := 160.0
const PLAYER_SCAN_M := 50.0

var director: PedDirector
var params: PedParams

# --- behaviour ---------------------------------------------------------------
var mode := MODE_ABSENT
var st := PedState.ABSENT
var alt := false
var variant := 0
var st_t := 0.0                ## time left in a timed state
var intensity := 0.0           ## 0..1 pose parameter (cheer level), replicated in `steer`
var lod := 0                   ## 0 full, 1 reduced (every 3rd tick), 2 far (every 10th, walking only)
var lod_forced := -1

# --- path navigation ---------------------------------------------------------
var edge := -1
var s := 0.0                   ## arc length along `edge`
var travel := 1                ## +1 from -> to, -1 against the edge direction
var lat := 0.0                 ## metres to the left of the travel direction
var _edge_len := 1.0
var _half_w := 0.5
var _on_crossing := false
var _side_frac := 0.5
var _lat_base := 0.0
var _avoid_lat := 0.0
var _avoid_speed := 1.0
var _next_state := NEXT_UNKNOWN
var _next_edge := -1
var _next_travel := 1
var _next_crossing := false
var _route := PackedInt32Array()
var _route_i := 0
var _wander_left := 0
var _seg_s0 := 0.0
var _seg_len := -1.0
var _seg_px := 0.0
var _seg_py := 0.0
var _seg_pz := 0.0
var _seg_dx := 0.0             ## position derivative per metre of s
var _seg_dy := 0.0
var _seg_dz := 0.0
var _seg_tx := 1.0             ## unit horizontal tangent (+s)
var _seg_tz := 0.0
var _home_x0 := 0.0
var _home_z0 := 0.0
var _home_x1 := 0.0
var _home_z1 := 0.0

# --- zone navigation ---------------------------------------------------------
var zone: PedZone
var _wx := 0.0                 ## base position in a zone
var _wy := 0.0
var _wz := 0.0
var _tx := 0.0                 ## wander target
var _tz := 0.0
var _has_target := false
var _rest_st := PedState.IDLE
var _rest_yaw := 0.0

# --- motion ------------------------------------------------------------------
var v := 0.0
var _v_pref := 1.3
var _gait := 0.0
var _off_x := 0.0              ## free offset from the base position (dodge, knock, separation)
var _off_z := 0.0
var _fx := 0.0                 ## unit forward (travel direction)
var _fz := -1.0
var _yaw_t := 0.0
var _face := FACE_TRAVEL
var _face_x := 0.0
var _face_z := 0.0
var _face_pid := 0
var _lean := 0.0

# --- timers / reactions ------------------------------------------------------
var _pause_in := 30.0
var _percept_t := 0.0
var _check_t := 0.0
var _wait_t := 0.0
var _react_cd := 0.0
var _ev_seen := 0
var _siren_t := 0.0
var _dodge_x := 0.0
var _dodge_z := 0.0
var _dodge_left := 0.0
var _dodge_delay := 0.0
var _kvx := 0.0
var _kvz := 0.0
var _acc_dt := 0.0
var _near2 := 1.0e12
var _rs := 1
var _dirty := true            ## replicated fields were rewritten since the last encode()


# ================================================================== rng =====

func rand() -> float:
	_rs = (_rs * 1103515245 + 12345) & 0x7FFFFFFF
	return float(_rs >> 7) / 16777216.0


func rand_range(a: float, b: float) -> float:
	return a + (b - a) * rand()


# ============================================================= lifecycle ====

func _spawn(world: NpcWorld, rng: RandomNumberGenerator) -> void:
	type = NetProtocol.NPC_PEDESTRIAN
	_rs = (rng.randi() & 0x7FFFFFFF) | 1
	variant = rng.randi() % PedState.VARIANT_COUNT
	_reset()
	var org := InterestManager.chunk_origin(home_chunk)
	gx = org.x + 500.0
	gz = org.y + 500.0
	gy = 0.0
	if director == null:
		enter_absent(-1.0)
	else:
		director.ensure_context(world)
		params = director.params
		var m := params.home_margin
		_home_x0 = org.x - m
		_home_z0 = org.y - m
		_home_x1 = org.x + NetProtocol.CHUNK_SIZE + m
		_home_z1 = org.y + NetProtocol.CHUNK_SIZE + m
		_ev_seen = director.ev_seq
		director.place(self)
	flags = NetProtocol.NF_TELEPORT
	_write()


func _reset() -> void:
	mode = MODE_ABSENT
	st = PedState.ABSENT
	alt = false
	st_t = 0.0
	intensity = 0.0
	lod = 0
	lod_forced = -1
	edge = -1
	s = 0.0
	travel = 1
	lat = 0.0
	_avoid_lat = 0.0
	_avoid_speed = 1.0
	_next_state = NEXT_UNKNOWN
	_route.resize(0)
	_route_i = 0
	_wander_left = 0
	_seg_len = -1.0
	zone = null
	_has_target = false
	v = 0.0
	_off_x = 0.0
	_off_z = 0.0
	_face = FACE_TRAVEL
	_lean = 0.0
	_react_cd = 0.0
	_siren_t = 0.0
	_acc_dt = 0.0
	_near2 = 1.0e12
	pitch = 0.0
	roll = 0.0
	steer = 0.0
	speed = 0.0
	if params == null:
		params = director.params if director != null else PedParams.street()


func _hibernate() -> void:
	if mode != MODE_ABSENT and st != PedState.SIT and st != PedState.IDLE:
		_resume()
	_off_x = 0.0
	_off_z = 0.0
	_acc_dt = 0.0


func _wake(asleep_s: float) -> void:
	flags |= NetProtocol.NF_TELEPORT
	if director == null:
		return
	_ev_seen = director.ev_seq
	match mode:
		MODE_ABSENT:
			if st_t > 0.0:
				st_t = maxf(st_t - asleep_s, 0.5)
		MODE_PATH:
			# Fast-forward along the footpath: no crossings, no pauses.
			var dist := _v_pref * asleep_s * 0.7
			var hops := 0
			st = PedState.CROSS if _on_crossing else PedState.WALK
			while dist > 0.0 and hops < 6:
				var rem := (_edge_len - s) if travel > 0 else s
				if dist < rem:
					s += travel * dist
					break
				dist -= rem
				s = _edge_len if travel > 0 else 0.0
				hops += 1
				if _next_state == NEXT_UNKNOWN:
					_choose_next()
				if _next_state != NEXT_CHOSEN or _next_crossing:
					_turn_around()
				else:
					_arrive()
			_off_x = 0.0
			_off_z = 0.0
			lat = _lat_base
			_place()
			yaw = _yaw_t
		MODE_WANDER:
			st_t = maxf(st_t - asleep_s, 0.0)
	_write()


func _despawn() -> void:
	if zone != null:
		zone.release(id)
	zone = null
	_route.resize(0)
	mode = MODE_ABSENT
	st = PedState.ABSENT


## 0 full, 1 reduced, 2 far; -1 returns to automatic (distance to the nearest
## player: < 60 m full, < 160 m reduced, else far).
func set_lod(level: int) -> void:
	lod_forced = level
	if level >= 0:
		lod = clampi(level, 0, 2)


## Order-independent digest of the simulation state (determinism tests).
func state_hash() -> int:
	return hash([id, mode, st, edge, roundi(s * 1000.0), roundi(gx * 1000.0), roundi(gz * 1000.0),
			roundi(yaw * 1000.0), variant, _rs])


# ================================================================ placing ===

func enter_absent(retry_s: float) -> void:
	if zone != null:
		zone.release(id)
		zone = null
	mode = MODE_ABSENT
	st = PedState.ABSENT
	alt = false
	st_t = retry_s
	v = 0.0


func enter_path(e: int, at_s: float, trav: int) -> void:
	mode = MODE_PATH
	params = director.params
	_v_pref = rand_range(params.walk_speed_min, params.walk_speed_max)
	_side_frac = rand_range(params.side_frac_min, params.side_frac_max)
	_gait = rand() * TAU
	_pause_in = rand_range(params.pause_every_min, params.pause_every_max)
	_percept_t = rand() * params.percept_s
	_set_edge(e, trav)
	s = clampf(at_s, 0.0, _edge_len)
	lat = _lat_base
	st = PedState.CROSS if _on_crossing else PedState.WALK
	alt = false
	v = _v_pref
	_face = FACE_TRAVEL
	_place()
	yaw = _yaw_t


func enter_zone(z: PedZone, spot: int) -> void:
	zone = z
	params = z.params
	var p := z.spots[spot]
	_wx = p.x
	_wz = p.y
	_wy = z.y
	_v_pref = rand_range(params.walk_speed_min, params.walk_speed_max)
	_gait = rand() * TAU
	_percept_t = rand() * params.percept_s
	_has_target = false
	if z.kind == PedZone.STAND:
		mode = MODE_STAND
		st = PedState.SPECTATE
		_face = FACE_FIXED
		_yaw_t = z.facing_yaw + rand_range(-0.15, 0.15)
		if z.has_target:
			_yaw_t = atan2(-(z.look_target.x - _wx), -(z.look_target.z - _wz))
		_rest_yaw = _yaw_t
	else:
		mode = MODE_WANDER
		_yaw_t = rand() * TAU
		_face = FACE_TRAVEL
		_start_rest()
		st_t *= rand()          # desynchronise the first rest
	_ground()
	yaw = _yaw_t
	v = 0.0
	_place()


func _ground() -> void:
	if director.has_height:
		_wy = director.graph.height_at(Vector3(_wx, zone.y if zone != null else gy, _wz))


# ================================================================== tick ====

func _tick(dt: float, world: NpcWorld) -> void:
	if mode == MODE_ABSENT:
		if st_t >= 0.0:
			st_t -= dt
			if st_t <= 0.0 and director != null:
				director.sync(world, dt)
				_tick_absent(director)
		return
	var raw_dt := dt
	if lod > 0:
		_acc_dt += dt
		if (world.tick_count + id) % (3 if lod == 1 else 10) != 0:
			return
		dt = _acc_dt
		_acc_dt = 0.0
	var d := director
	d.sync(world, raw_dt)
	flags &= ~NetProtocol.NF_TELEPORT
	if d.p_count > 0:
		_scan_players(d, dt)
		if lod_forced < 0:
			lod = 0 if _near2 < LOD_NEAR_M * LOD_NEAR_M else (1 if _near2 < LOD_MID_M * LOD_MID_M else 2)
	if lod < 2:
		_percept_t -= dt
		if _percept_t <= 0.0:
			_percept_t += params.percept_s
			if _percept_t < 0.0:
				_percept_t = 0.0
			_perceive(d)
		if _react_cd > 0.0:
			_react_cd -= dt
		if _siren_t > 0.0:
			_siren_t -= dt
	_update(dt, d)
	_place()
	# Turn towards the target yaw at a human rate.
	var dy := wrapf(_yaw_t - yaw, -PI, PI)
	var step := params.turn_rate * dt
	yaw += clampf(dy, -step, step)
	_write()


## Skips the record encode on ticks this agent sat out (LOD, absent).
func encode() -> bool:
	if not _dirty:
		return false
	_dirty = false
	return super.encode()


func _write() -> void:
	_dirty = true
	state = (st & 0x0F) | (variant << 4) | (0x80 if alt else 0)
	steer = intensity * 0.8
	roll = _lean
	if st == PedState.KNOCKED:
		flags |= PedState.PF_DOWN
	else:
		flags &= ~PedState.PF_DOWN
	if (st == PedState.ANGRY and alt) or (intensity > 0.5 and (st == PedState.REACT_CHEER or st == PedState.SPECTATE)):
		flags |= PedState.PF_VOCAL
	else:
		flags &= ~PedState.PF_VOCAL


# The absence timer ran out: come back if the street wants more people.
func _tick_absent(d: PedDirector) -> void:
	st_t = rand_range(30.0, 90.0)
	if rand() < d.density(home_chunk) and d.place_on_path(self):
		# Step out of a doorway: only where no player is close enough to see the pop.
		for i: int in d.p_count:
			var dx := gx - d.p_x[i]
			var dz := gz - d.p_z[i]
			if dx * dx + dz * dz < 35.0 * 35.0:
				enter_absent(rand_range(5.0, 15.0))
				_write()
				return
		flags |= NetProtocol.NF_TELEPORT
		_write()


# Computes the base position on the path / in the zone, the travel direction
# and the replicated position.
func _place() -> void:
	if mode == MODE_PATH:
		if s < _seg_s0 - 0.001 or s > _seg_s0 + _seg_len + 0.001 or _seg_len < 0.0:
			_refresh_seg()
		var u := s - _seg_s0
		_fx = _seg_tx * travel
		_fz = _seg_tz * travel
		gx = _seg_px + _seg_dx * u + _fz * lat + _off_x
		gy = _seg_py + _seg_dy * u
		gz = _seg_pz + _seg_dz * u - _fx * lat + _off_z
	else:
		gx = _wx + _off_x
		gy = _wy
		gz = _wz + _off_z
	match _face:
		FACE_TRAVEL:
			_yaw_t = atan2(-_fx, -_fz)
		FACE_POINT:
			_yaw_t = atan2(-(_face_x - gx), -(_face_z - gz))
		FACE_PLAYER:
			var i := director.player_index(_face_pid)
			if i >= 0:
				_yaw_t = atan2(-(director.p_x[i] - gx), -(director.p_z[i] - gz))
	if mode == MODE_STAND and _face != FACE_FIXED:
		# Spectators never turn their back on the track.
		var lim := params.track_angle + 0.3
		_yaw_t = _rest_yaw + clampf(wrapf(_yaw_t - _rest_yaw, -PI, PI), -lim, lim)


func _refresh_seg() -> void:
	var g := director.graph
	var a := floorf(s / SEG_LEN) * SEG_LEN
	if a >= _edge_len - 0.01:
		a = maxf(_edge_len - SEG_LEN, 0.0)
	var b := minf(a + SEG_LEN, _edge_len)
	var p0: Vector3 = g.sample(edge, a)
	var p1: Vector3 = g.sample(edge, b)
	_seg_s0 = a
	_seg_len = maxf(b - a, 0.001)
	_seg_px = p0.x
	_seg_py = p0.y
	_seg_pz = p0.z
	var inv := 1.0 / _seg_len
	_seg_dx = (p1.x - p0.x) * inv
	_seg_dy = (p1.y - p0.y) * inv
	_seg_dz = (p1.z - p0.z) * inv
	var hl := sqrt(_seg_dx * _seg_dx + _seg_dz * _seg_dz)
	if hl > 1.0e-5:
		_seg_tx = _seg_dx / hl
		_seg_tz = _seg_dz / hl


func _set_edge(e: int, trav: int) -> void:
	var g := director.graph
	edge = e
	travel = trav
	_edge_len = maxf(float(g.edge_length(e)), 0.01)
	_on_crossing = int(g.edge_kind(e)) == director.kind_crossing
	_half_w = maxf(float(g.edge_width(e)) * 0.5 - params.edge_margin, 0.0)
	_lat_base = _side_frac * _half_w
	_seg_len = -1.0
	_next_state = NEXT_UNKNOWN


# ============================================================== perception ==

func _scan_players(d: PedDirector, dt: float) -> void:
	var near2 := 1.0e12
	var p := params
	var watch := lod == 0 and _react_cd <= 0.0 and (st == PedState.WALK or st == PedState.IDLE or st == PedState.SPECTATE)
	for i: int in d.p_count:
		var rx := gx - d.p_x[i]
		var rz := gz - d.p_z[i]
		var d2 := rx * rx + rz * rz
		if d2 < near2:
			near2 = d2
		if d2 > PLAYER_SCAN_M * PLAYER_SCAN_M:
			continue
		var ry := d.p_y[i] - gy
		if ry > 2.0 or ry < -2.2:
			continue                   # flying overhead or on another level
		if _threat(rx, rz, d.p_vx[i], d.p_vz[i], d2, dt, p.hit_radius, p.dodge_miss, d.p_id[i], true):
			continue
		if watch and d.p_stunt[i] != 0 and d2 < p.stunt_watch_r * p.stunt_watch_r:
			watch = false
			_react_to(d.p_x[i], d.p_z[i], 0.45 + 0.3 * rand(), d.p_id[i])
	_near2 = near2


# Collision / dodge test against something at (self - r) moving with (vx, vz).
# Returns true when it caused a state change.
func _threat(rx: float, rz: float, vx: float, vz: float, d2: float, sweep_dt: float,
		hit_r: float, miss_r: float, src_id: int, is_player: bool) -> bool:
	var sp2 := vx * vx + vz * vz
	if sp2 < 0.01:
		return false
	var p := params
	var along := rx * vx + rz * vz             # > 0: closing
	if st != PedState.KNOCKED:
		# Swept over the last step so a fast bike cannot tunnel through.
		var u := clampf(-along / sp2, 0.0, sweep_dt)
		var hx := rx + vx * u
		var hz := rz + vz * u
		if hx * hx + hz * hz < hit_r * hit_r and (along > 0.0 or u > 0.0):
			if sp2 >= p.knock_speed * p.knock_speed:
				_knock(vx, vz, sqrt(sp2), src_id, is_player)
				return true
			if st != PedState.DODGE and st != PedState.GETUP:
				# Slow contact: shove aside instead of falling over.
				var inv := 1.0 / maxf(sqrt(hx * hx + hz * hz), 0.05)
				_start_dodge(hx * inv, hz * inv, 0.6, 0.0, src_id, is_player)
				return true
	if along <= 0.0 or sp2 < p.min_threat_speed * p.min_threat_speed:
		return false
	if st == PedState.KNOCKED or st == PedState.GETUP or st == PedState.DODGE:
		return false
	var ttc := along / sp2
	if ttc > p.ttc_threshold:
		return false
	var miss2 := d2 - along * along / sp2
	if miss2 > miss_r * miss_r:
		return false
	# Sidestep perpendicular to the threat's path, to the side we are already on.
	var inv_sp := 1.0 / sqrt(sp2)
	var nx := -vz * inv_sp
	var nz := vx * inv_sp
	var side := rx * nx + rz * nz
	if absf(side) < 0.08:
		# Dead centre: go towards our own side of the footpath.
		var lx := _fz
		var lz := -_fx
		var pref := (lx * nx + lz * nz) * (1.0 if lat >= 0.0 else -1.0)
		if absf(pref) < 0.2:
			pref = 1.0 if (id & 1) == 0 else -1.0
		side = 0.0
		if pref < 0.0:
			nx = -nx
			nz = -nz
	elif side < 0.0:
		nx = -nx
		nz = -nz
		side = -side
	var need := maxf(p.dodge_clear + (miss_r - p.dodge_miss) - side, 0.3)
	var delay := p.reaction_s * rand_range(0.7, 1.2)
	if rx * _fx + rz * _fz > 0.0:
		delay *= 1.6                           # it comes from behind
	delay = minf(delay, maxf(ttc - need / p.dodge_speed, 0.05))
	_start_dodge(nx, nz, need, delay, src_id, is_player)
	return true


func _perceive(d: PedDirector) -> void:
	# --- crowd events --------------------------------------------------------
	if _ev_seen < d.ev_seq:
		var first := maxi(_ev_seen, d.ev_seq - PedDirector.EVENT_RING)
		_ev_seen = d.ev_seq
		for n: int in range(first, d.ev_seq):
			_on_event(d, n % PedDirector.EVENT_RING)
	if lod != 0 or not d.has_agents_near:
		_avoid_lat = 0.0
		_avoid_speed = 1.0
		return
	# --- neighbours ----------------------------------------------------------
	var p := params
	var moving := st == PedState.WALK or st == PedState.CROSS
	var list: Array = d.query_near(Vector3(gx, gy, gz), p.scan_r, d.scan_mask)
	var push := 0.0
	var slow := 1.0
	var ar2 := p.avoid_r * p.avoid_r
	for o: NpcAgent in list:
		if o == self:
			continue
		var rx := o.gx - gx
		var rz := o.gz - gz
		var d2 := rx * rx + rz * rz
		if o.type != NetProtocol.NPC_PEDESTRIAN:
			var ovx := -sin(o.yaw) * o.speed
			var ovz := -cos(o.yaw) * o.speed
			if (o.flags & NetProtocol.NF_SIREN) != 0:
				_siren_t = 3.0
			if absf(o.gy - gy) < 2.5:
				_threat(-rx, -rz, ovx, ovz, d2, p.percept_s, p.hit_radius_vehicle, p.dodge_miss_vehicle, o.id, false)
			continue
		if d2 > ar2 or (o.state & 0x0F) == PedState.ABSENT:
			continue
		if d2 < p.personal_r * p.personal_r and mode != MODE_STAND:
			# Too close: step apart (each of the pair takes half).
			var dist := sqrt(d2)
			var k := (p.personal_r - dist) * 0.5
			if dist > 0.01:
				_off_x -= rx / dist * k
				_off_z -= rz / dist * k
			else:
				var sgn := 1.0 if id > o.id else -1.0
				_off_x += _fz * k * sgn
				_off_z -= _fx * k * sgn
		if not moving:
			continue
		var ahead := rx * _fx + rz * _fz
		if ahead < -0.2:
			continue
		var side := rx * _fz - rz * _fx          # > 0: the other is on my left
		var aside := absf(side)
		if aside >= p.avoid_side:
			continue
		var sgn2 := -1.0
		if side < -0.05:
			sgn2 = 1.0
		elif side <= 0.05:
			# Straight ahead: oncoming walkers both keep left, followers split by id.
			var oncoming := (-sin(o.yaw) * _fx - cos(o.yaw) * _fz) < 0.0
			sgn2 = 1.0 if (oncoming or id < o.id) else -1.0
		push += sgn2 * (p.avoid_side - aside) * (1.0 - clampf(ahead / p.avoid_r, 0.0, 1.0))
		if ahead > 0.0 and ahead < 1.3 and aside < 0.45:
			slow = minf(slow, clampf(ahead - 0.3, 0.15, 0.8))
	_avoid_lat = clampf(_avoid_lat * 0.5 + push, -1.2, 1.2)
	_avoid_speed = slow


func _on_event(d: PedDirector, i: int) -> void:
	if st == PedState.KNOCKED or st == PedState.GETUP or st == PedState.DODGE:
		return
	var p := params
	var ex := d.ev_x[i]
	var ez := d.ev_z[i]
	var dx := ex - gx
	var dz := ez - gz
	var d2 := dx * dx + dz * dz
	var inten := d.ev_intensity[i]
	match d.ev_kind[i]:
		PedDirector.EV_STUNT:
			var r := p.react_radius * (0.5 + 0.5 * inten)
			if d2 > r * r or _react_cd > 0.0 or st == PedState.CROSS or st == PedState.FLEE:
				return
			if absf(d.ev_y[i] - gy) > 12.0:
				return
			# Not everyone bothers: weak stunts far away turn fewer heads.
			if rand() > 0.35 + 0.65 * inten * (1.0 - sqrt(d2) / r * 0.5):
				return
			if d.has_los and not d.ctx.line_of_sight(Vector3(gx, gy + 1.6, gz), Vector3(ex, d.ev_y[i] + 1.0, ez)):
				return
			_react_to(ex, ez, inten, d.ev_pid[i])
		PedDirector.EV_CRASH:
			var fr := p.flee_radius * (0.4 + 0.6 * inten)
			if d2 > 4.0 * fr * fr:
				return
			if inten >= 0.5 and d2 < fr * fr and mode != MODE_STAND:
				_flee(ex, ez)
			elif _react_cd <= 0.0 and st != PedState.CROSS and st != PedState.FLEE:
				_enter_react(PedState.REACT_LOOK, ex, ez, 0, rand_range(p.react_min, p.react_max), 0.2, rand() < 0.3)
		PedDirector.EV_SIREN:
			if d2 < p.siren_radius * p.siren_radius:
				_siren_t = 4.0
				if _react_cd <= 0.0 and (st == PedState.WALK or st == PedState.IDLE or st == PedState.WAIT_CROSS):
					_enter_react(PedState.REACT_LOOK, ex, ez, 0, 1.5, 0.1, false)


# ============================================================ transitions ===

func _react_to(x: float, z: float, inten: float, pid: int) -> void:
	var p := params
	var r := rand()
	var kind := PedState.REACT_LOOK
	if r < p.film_chance and inten > 0.3:
		kind = PedState.REACT_FILM
	elif r < p.film_chance + 0.2 + 0.6 * inten:
		kind = PedState.REACT_CHEER
	_enter_react(kind, x, z, pid, lerpf(p.react_min, p.react_max, clampf(inten + 0.3 * rand(), 0.0, 1.0)),
			inten, inten > 0.65)


func _enter_react(kind: int, x: float, z: float, pid: int, dur: float, inten: float, p_alt: bool) -> void:
	if mode == MODE_WANDER and (st == PedState.SIT or st == PedState.IDLE):
		_rest_st = st
	st = kind
	st_t = dur
	alt = p_alt
	intensity = inten
	v = 0.0
	_react_cd = dur + params.react_cooldown
	if pid > 0 and director.player_index(pid) >= 0:
		_face = FACE_PLAYER
		_face_pid = pid
	else:
		_face = FACE_POINT
		_face_x = x
		_face_z = z
	director.stat_reactions += 1


func _start_dodge(nx: float, nz: float, need: float, delay: float, src_id: int, is_player: bool) -> void:
	st = PedState.DODGE
	_dodge_x = nx
	_dodge_z = nz
	_dodge_left = need
	_dodge_delay = delay
	st_t = delay + need / params.dodge_speed
	# ALT = leaning to the figure's right.
	var right_x := -_fz
	var right_z := _fx
	alt = nx * right_x + nz * right_z > 0.0
	intensity = 0.0
	_face_pid = src_id if is_player else 0
	director.stat_dodges += 1


func _knock(vx: float, vz: float, sp: float, src_id: int, is_player: bool) -> void:
	var d := director
	st = PedState.KNOCKED
	st_t = params.knocked_s
	alt = false
	intensity = 0.0
	v = 0.0
	_lean = 0.0
	# Thrown a little along the vehicle's direction, then slides to a stop.
	var k := minf(sp, 6.0) * 0.5 / maxf(sp, 0.1)
	_kvx = vx * k
	_kvz = vz * k
	_face = FACE_FIXED
	_face_pid = src_id if is_player else 0
	d.stat_knocked += 1
	if d.has_report:
		d.ctx.report_event(&"collision", Vector3(gx, gy, gz), {
			"kind": &"pedestrian", "npc_id": id, "speed": sp,
			"player_id": src_id if is_player else 0, "other_id": src_id,
		})
	if not d.events_connected:
		# Bystanders look round (otherwise the context's signal brings it back).
		d._push_event(PedDirector.EV_CRASH, Vector3(gx, gy, gz), 0.3, 0)
	_ev_seen = d.ev_seq


func _flee(x: float, z: float) -> void:
	st = PedState.FLEE
	st_t = params.flee_s * rand_range(0.7, 1.2)
	alt = true
	intensity = 0.0
	_face = FACE_TRAVEL
	_face_x = x
	_face_z = z
	director.stat_flees += 1
	if mode == MODE_PATH:
		if _fx * (gx - x) + _fz * (gz - z) < 0.0:
			_turn_around()
	elif mode == MODE_WANDER:
		# Run to the far side of the zone.
		var dx := gx - x
		var dz := gz - z
		var l := maxf(sqrt(dx * dx + dz * dz), 0.1)
		var r := zone.radius
		while r > 1.0:
			if zone.contains(_wx + dx / l * r, _wz + dz / l * r):
				break
			r *= 0.6
		_tx = _wx + dx / l * r
		_tz = _wz + dz / l * r
		_has_target = r > 1.0


func _turn_around() -> void:
	travel = -travel
	lat = -lat
	_fx = -_fx
	_fz = -_fz
	_next_state = NEXT_UNKNOWN
	_route.resize(0)


# Back to the navigation mode's normal state.
func _resume() -> void:
	alt = false
	intensity = 0.0
	_lean = 0.0
	match mode:
		MODE_PATH:
			st = PedState.CROSS if _on_crossing else PedState.WALK
			_face = FACE_TRAVEL
		MODE_STAND:
			st = PedState.SPECTATE
			_face = FACE_FIXED
			_yaw_t = _rest_yaw
		MODE_WANDER:
			_face = FACE_TRAVEL
			if st_t > 0.0 and (_rest_st == PedState.SIT or _rest_st == PedState.IDLE) and not _has_target:
				st = _rest_st
			else:
				st = PedState.WALK


func _start_rest() -> void:
	var p := params
	st_t = rand_range(p.pause_min, p.pause_max)
	v = 0.0
	if mode == MODE_WANDER and rand() < p.sit_chance:
		st = PedState.SIT
		alt = rand() < p.lie_chance
	else:
		st = PedState.IDLE
		alt = rand() < p.phone_chance
		if mode == MODE_PATH and not alt:
			# Window shopping: turn to the near side of the footpath.
			_face = FACE_FIXED
			var sgn := 1.0 if lat >= 0.0 else -1.0
			_yaw_t = atan2(-_fz * sgn, _fx * sgn)
	_rest_st = st


# ================================================================ update ====

func _update(dt: float, d: PedDirector) -> void:
	var p := params
	# Offsets relax back to the path whenever the figure is on its feet.
	if (_off_x != 0.0 or _off_z != 0.0) and st != PedState.DODGE and st != PedState.KNOCKED and st != PedState.STUMBLE:
		var ol := sqrt(_off_x * _off_x + _off_z * _off_z)
		var k := maxf(ol - p.offset_decay * dt, 0.0) / maxf(ol, 1.0e-6)
		if st != PedState.WALK and st != PedState.CROSS and st != PedState.FLEE and ol < p.max_offset:
			k = 1.0                    # standing: stay where the sidestep ended
		_off_x *= k
		_off_z *= k
	match st:
		PedState.WALK, PedState.CROSS, PedState.FLEE:
			if mode == MODE_PATH:
				_walk_path(dt, d)
			elif mode == MODE_WANDER:
				_walk_zone(dt)
			else:
				_resume()
		PedState.SPECTATE:
			_spectate(dt, d)
		PedState.WAIT_CROSS:
			v = 0.0
			_wait_t += dt
			_check_t -= dt
			if _check_t <= 0.0:
				_check_t = p.cross_check_s
				alt = _wait_t > 12.0
				if _can_cross(d):
					alt = false
					_arrive()
				elif _wait_t > p.cross_patience:
					_turn_around()
					st = PedState.WALK
					alt = false
		PedState.DODGE:
			if _dodge_delay > 0.0:
				_dodge_delay -= dt
				v = 0.0
			else:
				var step := minf(p.dodge_speed * dt, _dodge_left)
				_dodge_left -= step
				_off_x += _dodge_x * step
				_off_z += _dodge_z * step
				v = p.dodge_speed if step > 0.0 else 0.0
				_lean = 0.3 if alt else -0.3
			st_t -= dt
			if st_t <= 0.0 and _dodge_left <= 0.001:
				st = PedState.STUMBLE
				st_t = p.stumble_s
				v = 0.0
				_lean *= 0.5
		PedState.STUMBLE:
			st_t -= dt
			if st_t <= 0.0:
				_lean = 0.0
				st = PedState.ANGRY
				st_t = p.angry_s * rand_range(0.7, 1.3)
				alt = rand() < 0.5
				if _face_pid > 0:
					_face = FACE_PLAYER
		PedState.KNOCKED:
			_off_x += _kvx * dt
			_off_z += _kvz * dt
			var kd := maxf(1.0 - 4.0 * dt, 0.0)
			_kvx *= kd
			_kvz *= kd
			st_t -= dt
			if st_t <= 0.0:
				st = PedState.GETUP
				st_t = p.getup_s
		PedState.GETUP:
			st_t -= dt
			if st_t <= 0.0:
				st = PedState.ANGRY
				st_t = p.angry_s
				alt = true
				if _face_pid > 0:
					_face = FACE_PLAYER
		PedState.SIT, PedState.IDLE:
			v = 0.0
			st_t -= dt
			if st_t <= 0.0:
				alt = false
				_face = FACE_TRAVEL
				if mode == MODE_PATH:
					st = PedState.WALK
					_pause_in = rand_range(p.pause_every_min, p.pause_every_max)
				elif mode == MODE_WANDER:
					_pick_wander_target()
				else:
					_resume()
		_:
			# REACT_*, ANGRY: timed, standing.
			v = 0.0
			st_t -= dt
			if st_t <= 0.0:
				_resume()
	# Clamp the free offset.
	var o2 := _off_x * _off_x + _off_z * _off_z
	if o2 > p.max_offset * p.max_offset:
		var c := p.max_offset / sqrt(o2)
		_off_x *= c
		_off_z *= c
	speed = v


func _walk_path(dt: float, d: PedDirector) -> void:
	var p := params
	var target := _v_pref
	if st == PedState.FLEE:
		target = p.run_speed
		st_t -= dt
		if st_t <= 0.0:
			_resume()
	elif st == PedState.CROSS:
		target = _v_pref * p.cross_speed_scale
		if alt:
			target = p.run_speed * 0.8
		_check_t -= dt
		if _check_t <= 0.0:
			_check_t = 0.5
			alt = _phase(d, edge) == 0         # caught by the red man: hurry
	else:
		_gait += dt * 0.35
		target *= (1.0 + p.speed_wobble * sin(_gait)) * _avoid_speed
		if lod < 2:
			_pause_in -= dt
			if _pause_in <= 0.0:
				if _near2 > 3600.0 and d.p_count > 0 and rand() > d.density(home_chunk) + 0.5:
					# The street has emptied (night): go indoors, out of sight.
					enter_absent(rand_range(30.0, 90.0))
					return
				_start_rest()
				return
	v = move_toward(v, target, p.accel * dt)
	s += travel * v * dt
	var want := clampf(_lat_base + _avoid_lat, -_half_w, _half_w)
	lat = move_toward(lat, want, p.lateral_rate * dt)
	var rem := (_edge_len - s) if travel > 0 else s
	if rem < 3.0:
		if _next_state == NEXT_UNKNOWN:
			_choose_next()
		if _next_state == NEXT_CHOSEN and _next_crossing and st == PedState.WALK and rem <= p.kerb_stop and lod < 2:
			if not _can_cross(d):
				st = PedState.WAIT_CROSS
				_wait_t = 0.0
				_check_t = p.cross_check_s * rand()
				v = 0.0
				# Face across the road.
				_face = FACE_POINT
				var g := d.graph
				var far: Vector3 = g.sample(_next_edge, float(g.edge_length(_next_edge)) if _next_travel > 0 else 0.0)
				_face_x = far.x
				_face_z = far.z
				return
		if rem <= 0.0:
			if _next_state == NEXT_CHOSEN and not (st == PedState.FLEE and _next_crossing):
				_arrive()
			else:
				s = clampf(s, 0.0, _edge_len)
				if st == PedState.FLEE:
					# Nowhere left to run: stop and look back.
					_enter_react(PedState.REACT_LOOK, _face_x, _face_z, 0, 2.0, 0.2, false)
				else:
					_turn_around()


# Moves onto `_next_edge`, keeping the world position continuous.
func _arrive() -> void:
	var ox := gx
	var oz := gz
	var over := (s - _edge_len) if travel > 0 else -s
	_set_edge(_next_edge, _next_travel)
	over = clampf(over, 0.0, _edge_len)
	s = over if travel > 0 else _edge_len - over
	if _wander_left > 0:
		_wander_left -= 1
	lat = clampf(lat, -_half_w, _half_w)
	_face = FACE_TRAVEL
	if st == PedState.WALK or st == PedState.CROSS or st == PedState.WAIT_CROSS:
		st = PedState.CROSS if _on_crossing else PedState.WALK
		alt = false
		_check_t = 0.5
	_refresh_seg()
	var u := s - _seg_s0
	var fx := _seg_tx * travel
	var fz := _seg_tz * travel
	_off_x = ox - (_seg_px + _seg_dx * u + fz * lat)
	_off_z = oz - (_seg_pz + _seg_dz * u - fx * lat)


# Picks the edge after the node ahead: the planned route if there is one,
# else a random walk weighted to busy footpaths inside the home area.
func _choose_next() -> void:
	var d := director
	var g := d.graph
	var p := params
	var node: int = g.edge_to(edge) if travel > 0 else g.edge_from(edge)
	_next_state = NEXT_DEAD_END
	_next_edge = -1
	if _route_i < _route.size():
		var r := _route[_route_i]
		_route_i += 1
		if int(g.edge_from(r)) == node and d.is_ped_edge(r):
			_next_edge = r
			_next_travel = 1
		elif int(g.edge_to(r)) == node and d.is_ped_edge(r):
			_next_edge = r
			_next_travel = -1
		else:
			_route.resize(0)
	if _next_edge < 0:
		if _route_i >= _route.size() and _route.size() > 0:
			_route.resize(0)
		var opp: int = g.edge_opposite(edge)
		var total := 0.0
		for pass_i: int in 2:
			var list: PackedInt32Array = g.out_edges(node) if pass_i == 0 else g.in_edges(node)
			for c: int in list:
				if c == edge or c == opp or not d.is_ped_edge(c):
					continue
				if pass_i == 1 and int(g.edge_opposite(c)) >= 0:
					continue           # its twin was offered in the out-edge pass
				var k: int = g.edge_kind(c)
				var w := d.edge_busy(c)
				if k == d.kind_crossing:
					if st == PedState.FLEE:
						continue
					w *= p.crossing_weight
				elif k == d.kind_steps:
					w *= p.steps_weight
				var far: Vector3 = g.node_position(g.edge_to(c) if pass_i == 0 else g.edge_from(c))
				if far.x < _home_x0 or far.x > _home_x1 or far.z < _home_z0 or far.z > _home_z1:
					w *= p.away_weight
				if w <= 0.0:
					continue
				total += w
				if rand() * total < w:
					_next_edge = c
					_next_travel = 1 if pass_i == 0 else -1
		if _next_edge >= 0 and _wander_left <= 0 and _route.is_empty():
			# Time for a new plan: a destination somewhere in the home chunk, or more wandering.
			_wander_left = p.wander_nodes_min + int(rand() * (p.wander_nodes_max - p.wander_nodes_min + 1))
			if rand() < p.dest_chance and (d.ctx == null or d.ctx.path_searches_left > 0):
				if d.ctx != null:
					d.ctx.path_searches_left -= 1
				var edges := d._edges_of(home_chunk)
				if not edges.is_empty():
					var dest := edges[int(rand() * edges.size()) % edges.size()]
					var path: PackedInt32Array = g.find_path(_next_edge, dest, d.ped_mask, true, 0, PATH_SEARCH_LIMIT)
					if path.size() >= 2 and path[0] == _next_edge:
						_route = path
						_route_i = 1
						_wander_left = 0
	if _next_edge >= 0:
		_next_state = NEXT_CHOSEN
		_next_crossing = int(g.edge_kind(_next_edge)) == d.kind_crossing


# Pedestrian phase of crossing edge `e`:
# -1 unsignalled, 0 don't walk, 1 walk, 2 clearance (finish, do not start).
func _phase(d: PedDirector, e: int) -> int:
	if d.ctx == null or not d.edge_signalled(e):
		return -1
	var cs := -1
	if d.has_crossing_state:
		cs = int(d.ctx.crossing_state(e))
	elif d.has_signal_state:
		var g := d.graph
		var c: int = g.signal_at(g.edge_from(e))
		if c < 0:
			c = g.signal_at(g.edge_to(e))
		if c < 0:
			return -1
		cs = int(d.ctx.signal_state(c, e))
	else:
		return -1
	return 1 if cs == d.sig_walk else (2 if cs == d.sig_clear else 0)


# May we step onto `_next_edge` now?
func _can_cross(d: PedDirector) -> bool:
	var ph := _phase(d, _next_edge)
	if ph >= 0:
		return ph == 1
	if _siren_t > 0.0:
		return false
	# Unsignalled: wait for a gap in the traffic and for players to pass.
	var p := params
	var g := d.graph
	var clen := float(g.edge_length(_next_edge))
	var mid: Vector3 = g.sample(_next_edge, clen * 0.5)
	var t_need := clen / maxf(_v_pref * p.cross_speed_scale, 0.5) + p.gap_margin_s
	if p.gap_min_s > 0.0:
		# Zebra priority: the longer the wait, the smaller the gap accepted
		# (only sensible when traffic yields to pedestrians on crossings).
		t_need = lerpf(t_need, minf(p.gap_min_s, t_need), clampf(_wait_t / p.gap_assert_s, 0.0, 1.0))
	var reach := clen * 0.5 + 2.0
	for i: int in d.p_count:
		if not _gap_ok(mid.x - d.p_x[i], mid.z - d.p_z[i], d.p_vx[i], d.p_vz[i], t_need, reach):
			return false
	if d.has_agents_near:
		var list: Array = d.query_near(mid, minf(p.gap_scan_r, 22.0 * t_need + reach), d.vehicle_mask)
		for o: NpcAgent in list:
			if o.type == NetProtocol.NPC_PEDESTRIAN:
				continue
			if not _gap_ok(mid.x - o.gx, mid.z - o.gz, -sin(o.yaw) * o.speed, -cos(o.yaw) * o.speed, t_need, reach):
				return false
	return true


# (rx, rz): crossing midpoint relative to the vehicle; false if it gets there too soon.
static func _gap_ok(rx: float, rz: float, vx: float, vz: float, t_need: float, reach: float) -> bool:
	var sp2 := vx * vx + vz * vz
	if sp2 < 0.25:
		return true
	var along := rx * vx + rz * vz
	if along <= -reach * sqrt(sp2):
		return true                    # already past
	var d2 := rx * rx + rz * rz
	var miss2 := d2 - along * along / sp2
	if miss2 > reach * reach:
		return true
	return (along / sp2) - reach / sqrt(sp2) > t_need


func _walk_zone(dt: float) -> void:
	var p := params
	if not _has_target:
		_start_rest()
		return
	var dx := _tx - _wx
	var dz := _tz - _wz
	var dist := sqrt(dx * dx + dz * dz)
	var target := _v_pref * p.zone_speed_scale * _avoid_speed
	if st == PedState.FLEE:
		target = p.run_speed
		st_t -= dt
	v = move_toward(v, target, p.accel * dt)
	if dist < maxf(v * dt, 0.15):
		_wx = _tx
		_wz = _tz
		_has_target = false
		_ground()
		if st == PedState.FLEE:
			_enter_react(PedState.REACT_LOOK, _face_x, _face_z, 0, 3.0, 0.2, false)
		else:
			_start_rest()
		return
	_fx = dx / dist
	_fz = dz / dist
	_wx += _fx * v * dt
	_wz += _fz * v * dt


func _pick_wander_target() -> void:
	# A short stroll to somewhere nearby in the polygon. A few tries per call;
	# staying put for another rest is a fine fallback.
	var r := params.wander_radius
	for i: int in 4:
		var x := _wx + (rand() * 2.0 - 1.0) * r
		var z := _wz + (rand() * 2.0 - 1.0) * r
		if zone.contains(x, z) and zone.contains((_wx + x) * 0.5, (_wz + z) * 0.5):
			_tx = x
			_tz = z
			_has_target = true
			st = PedState.WALK
			alt = false
			return
	_start_rest()


func _spectate(dt: float, d: PedDirector) -> void:
	v = 0.0
	var z := zone
	if z == null:
		return
	# Cheer level follows the zone, with a little personal lag.
	intensity = move_toward(intensity, z.excitement, dt * (1.5 + 0.2 * variant))
	alt = intensity > 0.45
	if not params.track_players or d.p_count == 0:
		_yaw_t = _rest_yaw
		return
	# Follow the nearest rider with the body, within +-track_angle of the rest facing.
	var best := 60.0 * 60.0
	var bi := -1
	for i: int in d.p_count:
		var dx := d.p_x[i] - gx
		var dz := d.p_z[i] - gz
		var d2 := dx * dx + dz * dz
		if d2 < best:
			best = d2
			bi = i
	if bi < 0:
		_yaw_t = _rest_yaw
		return
	var want := atan2(-(d.p_x[bi] - gx), -(d.p_z[bi] - gz))
	_yaw_t = _rest_yaw + clampf(wrapf(want - _rest_yaw, -PI, PI), -params.track_angle, params.track_angle)

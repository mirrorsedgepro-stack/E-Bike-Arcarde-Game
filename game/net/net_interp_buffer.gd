class_name NetInterpBuffer
extends RefCounted
## Jitter buffer + snapshot interpolation for one remote entity.
##
## push() stores samples (time on the server clock, position, velocity,
## rotation, N float channels, M int channels) in a ring. sample(now) renders
## at `now - delay`:
##   * between two samples: cubic Hermite on position (uses both velocities),
##     slerp on rotation, lerp on the float channels, ints from the older one;
##   * past the newest sample: velocity extrapolation for at most
##     `max_extrapolation_ms`, then hold;
##   * a gap flagged as teleport (or larger than `snap_distance` beyond what
##     the velocities explain) is not interpolated across: the entity snaps.
## `delay` adapts between `min_delay_ms` and `max_delay_ms` from the measured
## send interval and arrival jitter (LAN: 50-80 ms).
## No allocation after construction.

enum Mode { EMPTY, INTERPOLATE, EXTRAPOLATE, HOLD, SNAP }

const CAPACITY := 32

var min_delay_ms := 50.0
var max_delay_ms := 80.0
var max_extrapolation_ms := 250.0
var snap_distance := 5.0
## Time constant for blending out the error left when real data replaces an
## extrapolated pose.
var correction_tau := 0.08

# Outputs of sample().
var out_pos := Vector3.ZERO
var out_vel := Vector3.ZERO
var out_rot := Quaternion.IDENTITY
var out_floats := PackedFloat32Array()
var out_ints := PackedInt32Array()
var out_mode := Mode.EMPTY
var out_snapped := false           ## true on the frame a teleport was applied

var delay_ms := 60.0
var jitter_ms := 0.0               ## mean absolute deviation of the latency
var interval_ms := 16.7            ## smoothed send interval
var latency_ms := 0.0              ## smoothed (arrival - sample time)
var count := 0
var extrapolated_frames := 0
var snaps := 0

var _nf := 0
var _ni := 0
var _time := PackedFloat64Array()
var _pos := PackedVector3Array()
var _vel := PackedVector3Array()
var _rot: Array[Quaternion] = []
var _teleport := PackedByteArray()
var _floats := PackedFloat32Array()
var _ints := PackedInt32Array()
var _head := -1                    ## index of the newest sample
var _last_time := -1.0
var _have_stats := false
var _correction := Vector3.ZERO
var _last_sample_now := -1.0
var _was_extrapolating := false
var _last_out_valid := false
var _snap_done_time := -1.0


func _init(float_channels: int = 0, int_channels: int = 0) -> void:
	_nf = float_channels
	_ni = int_channels
	_time.resize(CAPACITY)
	_pos.resize(CAPACITY)
	_vel.resize(CAPACITY)
	_rot.resize(CAPACITY)
	_teleport.resize(CAPACITY)
	_floats.resize(CAPACITY * maxi(_nf, 1))
	_ints.resize(CAPACITY * maxi(_ni, 1))
	out_floats.resize(_nf)
	out_ints.resize(_ni)


func clear() -> void:
	count = 0
	_head = -1
	_last_time = -1.0
	_have_stats = false
	_correction = Vector3.ZERO
	_last_out_valid = false
	out_mode = Mode.EMPTY


func newest_time() -> float:
	return _last_time


## Adds a sample. `time_ms` = sample time on the server clock, `arrival_ms` =
## local estimate of the server clock now. Out-of-order / duplicate samples
## are dropped. `floats` / `ints` must have the channel counts given to _init.
func push(time_ms: float, arrival_ms: float, pos: Vector3, vel: Vector3, rot: Quaternion,
		floats: PackedFloat32Array, ints: PackedInt32Array, teleport: bool = false) -> bool:
	if count > 0 and time_ms <= _last_time:
		return false
	# A long silence is a discontinuity, not something to interpolate across.
	var gap := time_ms - _last_time if count > 0 else 0.0
	var tp := teleport or gap > 1000.0
	if count > 0 and not tp:
		var prev := _pos[_head]
		var dt := gap * 0.001
		var explained := maxf(_vel[_head].length(), vel.length()) * dt
		if prev.distance_to(pos) > snap_distance + explained * 1.5:
			tp = true
	_head = (_head + 1) % CAPACITY
	_time[_head] = time_ms
	_pos[_head] = pos
	_vel[_head] = vel
	_rot[_head] = rot
	_teleport[_head] = 1 if tp else 0
	var fo := _head * _nf
	for i: int in _nf:
		_floats[fo + i] = floats[i]
	var io := _head * _ni
	for i: int in _ni:
		_ints[io + i] = ints[i]
	count = mini(count + 1, CAPACITY)

	var lat := arrival_ms - time_ms
	if not _have_stats:
		latency_ms = lat
		jitter_ms = 0.0
		_have_stats = true
	else:
		if gap > 0.0 and gap < 500.0:
			interval_ms = lerpf(interval_ms, gap, 0.1)
		jitter_ms = lerpf(jitter_ms, absf(lat - latency_ms), 0.1)
		latency_ms = lerpf(latency_ms, lat, 0.1)
	_last_time = time_ms
	return true


## Renders the entity for server time `now_ms`. Returns out_mode.
func sample(now_ms: float) -> Mode:
	out_snapped = false
	if count == 0:
		out_mode = Mode.EMPTY
		return out_mode
	var frame_dt := 0.0
	if _last_sample_now >= 0.0:
		frame_dt = clampf((now_ms - _last_sample_now) * 0.001, 0.0, 0.25)
	_last_sample_now = now_ms

	# Adaptive delay: latency + one send interval + headroom for jitter.
	var want := clampf(maxf(latency_ms, 0.0) + interval_ms + 3.0 * jitter_ms + 4.0, min_delay_ms, max_delay_ms)
	delay_ms = move_toward(delay_ms, want, 30.0 * frame_dt)   # <= 30 ms per second
	var t := now_ms - delay_ms

	var newest := _head
	var prev_pos := out_pos
	var base := newest
	if t >= _time[newest]:
		# Ran out of data: extrapolate with the last velocity, bounded.
		var over := t - _time[newest]
		_copy_all(newest)
		if over > max_extrapolation_ms:
			out_pos += out_vel * (max_extrapolation_ms * 0.001)
			out_vel = Vector3.ZERO
			out_mode = Mode.HOLD
			_was_extrapolating = true
		else:
			out_pos += out_vel * (over * 0.001)
			if over > interval_ms * 0.5:
				out_mode = Mode.EXTRAPOLATE
				extrapolated_frames += 1
				_was_extrapolating = true
			else:
				out_mode = Mode.INTERPOLATE
	else:
		# Find the pair a (older) / b (newer) with time[a] <= t < time[b].
		var b := newest
		var a := -1
		for k: int in count - 1:
			var cand := (b - 1 + CAPACITY) % CAPACITY
			if _time[cand] <= t:
				a = cand
				break
			b = cand
		if a < 0:
			# Older than everything held: show the oldest sample.
			_copy_all(b)
			base = b
			out_mode = Mode.HOLD
		elif _teleport[b] != 0:
			# Never blend across a discontinuity: coast on `a` until t
			# reaches b, then snap.
			_copy_all(a)
			out_pos += out_vel * (minf(t - _time[a], max_extrapolation_ms) * 0.001)
			base = a
			out_mode = Mode.EXTRAPOLATE
		else:
			var span := _time[b] - _time[a]
			var u := clampf((t - _time[a]) / span, 0.0, 1.0)
			var h := span * 0.001
			var u2 := u * u
			var u3 := u2 * u
			var m0 := _vel[a] * h
			var m1 := _vel[b] * h
			# Cubic Hermite with end velocities.
			out_pos = _pos[a] * (2.0 * u3 - 3.0 * u2 + 1.0) + m0 * (u3 - 2.0 * u2 + u) \
					+ _pos[b] * (-2.0 * u3 + 3.0 * u2) + m1 * (u3 - u2)
			out_vel = _vel[a].lerp(_vel[b], u)
			out_rot = _rot[a].slerp(_rot[b], u)
			var fa := a * _nf
			var fb := b * _nf
			for i: int in _nf:
				out_floats[i] = lerpf(_floats[fa + i], _floats[fb + i], u)
			_copy_discrete(a)
			base = a
			out_mode = Mode.INTERPOLATE

	# Snap exactly once when a teleport-flagged sample becomes the base.
	var snapped := false
	if _teleport[base] != 0 and _time[base] != _snap_done_time:
		_snap_done_time = _time[base]
		snapped = _last_out_valid
	if snapped or not _last_out_valid:
		_correction = Vector3.ZERO
		_was_extrapolating = false
	elif _was_extrapolating and out_mode == Mode.INTERPOLATE:
		# Back on real data: keep the displayed pose continuous and bleed the
		# difference out instead of popping.
		_was_extrapolating = false
		var err := (prev_pos + out_vel * frame_dt) - (out_pos + _correction)
		if err.length() > snap_distance:
			snapped = true
			_correction = Vector3.ZERO
		else:
			_correction += err
	if _correction != Vector3.ZERO:
		_correction *= exp(-frame_dt / correction_tau)
		if _correction.length_squared() < 1e-8:
			_correction = Vector3.ZERO
		out_pos += _correction
	if snapped:
		out_snapped = true
		snaps += 1
	_last_out_valid = true
	return out_mode


func _copy_discrete(idx: int) -> void:
	var io := idx * _ni
	for i: int in _ni:
		out_ints[i] = _ints[io + i]


func _copy_all(idx: int) -> void:
	out_pos = _pos[idx]
	out_vel = _vel[idx]
	out_rot = _rot[idx]
	for i: int in _nf:
		out_floats[i] = _floats[idx * _nf + i]
	_copy_discrete(idx)

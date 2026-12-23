class_name NetClock
extends RefCounted
## Client estimate of the server clock from PING/PONG round trips.
##
##   offset = server_ms + rtt / 2 - client_ms_at_receive
## The sample with the smallest RTT in a sliding window of 8 is the least
## disturbed by queueing, so that one defines the offset. The applied offset
## slews towards it (never steps after the first sync) so interpolation time
## stays monotonic.

const WINDOW := 8
const MAX_SLEW_MS_PER_S := 20.0
const STEP_THRESHOLD_MS := 250.0

var synced := false
var rtt_ms := 0.0                  ## smoothed round-trip time
var best_rtt_ms := 0.0
var samples := 0
var _offset := 0.0                 ## applied: server = local + offset
var _target := 0.0
var _rtts := PackedFloat32Array()
var _offsets := PackedFloat64Array()
var _head := 0
var _last_local_ms := -1


func _init() -> void:
	_rtts.resize(WINDOW)
	_offsets.resize(WINDOW)
	_rtts.fill(-1.0)


## Feed one PONG: `sent_local_ms` is the echoed PING stamp, `server_ms` the
## server clock when it answered, `now_local_ms` the local receive time.
func add_sample(sent_local_ms: int, server_ms: int, now_local_ms: int) -> void:
	var rtt := float(now_local_ms - sent_local_ms)
	if rtt < 0.0 or rtt > 5000.0:
		return
	_rtts[_head] = rtt
	_offsets[_head] = float(server_ms) + rtt * 0.5 - float(now_local_ms)
	_head = (_head + 1) % WINDOW
	samples += 1
	var best := -1
	for i: int in WINDOW:
		if _rtts[i] >= 0.0 and (best < 0 or _rtts[i] < _rtts[best]):
			best = i
	_target = _offsets[best]
	best_rtt_ms = _rtts[best]
	rtt_ms = rtt if samples == 1 else lerpf(rtt_ms, rtt, 0.2)
	if not synced or absf(_target - _offset) > STEP_THRESHOLD_MS:
		_offset = _target
		synced = true


## Seed from the WELCOME stamp (no RTT known yet; refined by the first PONGs).
func seed(server_ms: int, now_local_ms: int) -> void:
	if not synced:
		_offset = float(server_ms - now_local_ms)
		_target = _offset


## Server time in ms (float) for a local Time.get_ticks_msec()/usec value.
func server_ms(now_local_ms: float) -> float:
	if _last_local_ms >= 0 and _offset != _target:
		var dt := maxf(0.0, (now_local_ms - _last_local_ms) * 0.001)
		_offset = move_toward(_offset, _target, MAX_SLEW_MS_PER_S * dt)
	_last_local_ms = int(now_local_ms)
	return now_local_ms + _offset


func offset_ms() -> float:
	return _offset

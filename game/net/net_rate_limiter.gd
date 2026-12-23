class_name NetRateLimiter
extends RefCounted
## Token bucket: `rate` tokens per second, at most `burst` stored.

var rate := 10.0
var burst := 20.0
var _tokens := 0.0
var _last_ms := -1
var dropped := 0


func _init(p_rate: float = 10.0, p_burst: float = 20.0) -> void:
	rate = p_rate
	burst = p_burst
	_tokens = p_burst


## True (and consumes `cost`) when the action is within budget at `now_ms`.
func allow(now_ms: int, cost: float = 1.0) -> bool:
	if _last_ms >= 0:
		_tokens = minf(burst, _tokens + (now_ms - _last_ms) * 0.001 * rate)
	_last_ms = now_ms
	if _tokens >= cost:
		_tokens -= cost
		return true
	dropped += 1
	return false

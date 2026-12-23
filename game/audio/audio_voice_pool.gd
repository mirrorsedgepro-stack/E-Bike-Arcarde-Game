class_name AudioVoicePool
extends RefCounted
## A fixed number of one-shot voices handed out by priority.
##
## acquire() returns a free slot, else steals the slot with the lowest
## priority (the one closest to finishing among equals) provided the newcomer
## is at least as important; otherwise it returns -1 and the sound is dropped.
## The cap is therefore hard: never more than `size` voices at once.
## Pure bookkeeping (time passed in), so it runs without any audio node; the
## owner keeps one player per slot.

var size := 0
var priorities := PackedInt32Array()
var ends := PackedFloat64Array()         ## time (s) at which the slot is free again
var sound_ids: Array[StringName] = []
var played := 0
var stolen := 0
var dropped := 0


func _init(p_size: int) -> void:
	size = maxi(p_size, 0)
	priorities.resize(size)
	ends.resize(size)
	sound_ids.resize(size)
	for i: int in size:
		ends[i] = -1.0


## Slot for a sound of `duration` seconds starting at `now`, or -1.
func acquire(id: StringName, priority: int, duration: float, now: float) -> int:
	var best := -1
	var best_prio := 0x7fffffff
	var best_end := INF
	for i: int in size:
		if ends[i] <= now:
			best = i
			best_prio = -0x7fffffff
			break
		if priorities[i] < best_prio or (priorities[i] == best_prio and ends[i] < best_end):
			best = i
			best_prio = priorities[i]
			best_end = ends[i]
	if best < 0 or best_prio > priority:
		dropped += 1
		return -1
	if ends[best] > now:
		stolen += 1
	priorities[best] = priority
	ends[best] = now + maxf(duration, 0.0)
	sound_ids[best] = id
	played += 1
	return best


func active(now: float) -> int:
	var n := 0
	for i: int in size:
		if ends[i] > now:
			n += 1
	return n


func release_all() -> void:
	for i: int in size:
		ends[i] = -1.0

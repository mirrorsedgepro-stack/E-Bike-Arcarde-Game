class_name AudioNearestPool
extends RefCounted
## A fixed number of positional voices shared by many possible sources
## (traffic cars, other players' bikes): the `cap` nearest inside
## `max_distance` hold a voice, everything else is silent. Pure selection
## logic; GameAudio owns one AudioStreamPlayer3D per slot, created once.
##
##   pool.begin()
##   pool.add(id, distance, user)      # any number of sources, any order
##   pool.commit()                     # -> slot_id / slot_user / slot_new
##
## Stable: a source that holds a voice keeps its slot while it stays chosen,
## and it is ranked as if it were `sticky` times closer, so two sources at
## the same distance do not swap the voice back and forth. A source further
## than `max_distance` is not counted at all; one that holds a voice keeps it
## out to max_distance * 1.1.

const NO_ID := -1

var cap := 4
var max_distance := 60.0
var sticky := 0.85

var slot_id := PackedInt32Array()        ## source id per slot, NO_ID = free
var slot_user := PackedInt32Array()      ## the caller's value for that source (e.g. an index)
var slot_dist := PackedFloat32Array()
var slot_new: Array[bool] = []           ## the slot was given to a new source by the last commit
var heard := 0                           ## sources in range at the last commit
var culled := 0                          ## in range but over the cap

var _ids := PackedInt32Array()
var _dist := PackedFloat32Array()
var _rank := PackedFloat32Array()
var _user := PackedInt32Array()


func _init(p_cap: int = 4, p_max_distance: float = 60.0) -> void:
	cap = maxi(p_cap, 0)
	max_distance = p_max_distance
	slot_id.resize(cap)
	slot_user.resize(cap)
	slot_dist.resize(cap)
	slot_new.resize(cap)
	for i: int in cap:
		slot_id[i] = NO_ID


func begin() -> void:
	_ids.clear()
	_dist.clear()
	_rank.clear()
	_user.clear()


func holds(id: int) -> bool:
	return slot_id.has(id)


## One candidate. Returns false when it is out of range (not counted).
func add(id: int, distance: float, user: int = 0) -> bool:
	var held := slot_id.has(id)
	if distance > (max_distance * 1.1 if held else max_distance):
		return false
	_ids.append(id)
	_dist.append(distance)
	_rank.append(distance * sticky if held else distance)
	_user.append(user)
	return true


## Assigns the slots. Returns the number of voices in use.
func commit() -> int:
	var n := _ids.size()
	heard = n
	var chosen := PackedInt32Array()
	var taken: Array[bool] = []
	taken.resize(n)
	for k: int in mini(cap, n):
		var best := -1
		for i: int in n:
			if not taken[i] and (best < 0 or _rank[i] < _rank[best]):
				best = i
		taken[best] = true
		chosen.append(best)
	culled = n - chosen.size()
	var placed: Array[bool] = []
	placed.resize(chosen.size())
	for slot: int in cap:
		slot_new[slot] = false
		var keep := false
		if slot_id[slot] != NO_ID:
			for c: int in chosen.size():
				if _ids[chosen[c]] == slot_id[slot]:
					placed[c] = true
					keep = true
					slot_user[slot] = _user[chosen[c]]
					slot_dist[slot] = _dist[chosen[c]]
					break
		if not keep:
			slot_id[slot] = NO_ID
	var used := 0
	for c: int in chosen.size():
		if placed[c]:
			used += 1
			continue
		for slot: int in cap:
			if slot_id[slot] == NO_ID:
				slot_id[slot] = _ids[chosen[c]]
				slot_user[slot] = _user[chosen[c]]
				slot_dist[slot] = _dist[chosen[c]]
				slot_new[slot] = true
				used += 1
				break
	return used


func active() -> int:
	var n := 0
	for slot: int in cap:
		if slot_id[slot] != NO_ID:
			n += 1
	return n


func clear() -> void:
	begin()
	for slot: int in cap:
		slot_id[slot] = NO_ID
		slot_new[slot] = false

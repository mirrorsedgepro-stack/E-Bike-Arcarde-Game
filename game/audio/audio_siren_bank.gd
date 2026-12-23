class_name AudioSirenBank
extends RefCounted
## Which police units get a siren voice.
##
## Sources are whatever currently wails (id, position, kind); at most `cap`
## of them - the nearest ones inside `max_distance` - hold a voice. A unit
## that already has a voice keeps its slot while it stays among the nearest
## (no restarts when two cars swap rank by a metre). Pure selection logic;
## GameAudio owns one AudioStreamPlayer3D per slot.
##
## Modes (all generic synthesis): wail = slow sweep (pursuit cars), yelp = the
## same unit once it is close, hilo = two-tone (trail bikes).

const NO_UNIT := -1
const MODE_IDS: Array[StringName] = [&"siren_wail", &"siren_yelp", &"siren_hilo"]
const MODE_WAIL := 0
const MODE_YELP := 1
const MODE_HILO := 2

var cap := 3
var max_distance := 240.0
## Closer than this a car switches from wail to yelp (and back 15 m further out).
var yelp_distance := 45.0

var slot_unit := PackedInt32Array()      ## unit id per slot, NO_UNIT = free
var slot_mode := PackedInt32Array()
var slot_pos := PackedVector3Array()
var heard := 0                           ## sources in range this update
var culled := 0                          ## in range but over the cap

var _ids := PackedInt32Array()
var _dist := PackedFloat32Array()
var _pos := PackedVector3Array()
var _two_tone: Array[bool] = []


func _init(p_cap: int = 3) -> void:
	cap = maxi(p_cap, 0)
	slot_unit.resize(cap)
	slot_mode.resize(cap)
	slot_pos.resize(cap)
	for i: int in cap:
		slot_unit[i] = NO_UNIT


func begin() -> void:
	_ids.clear()
	_dist.clear()
	_pos.clear()
	_two_tone.clear()


## One wailing unit this update. `two_tone` = a unit that uses the hi-lo tone.
func add_source(unit_id: int, pos: Vector3, listener: Vector3, two_tone: bool = false) -> void:
	var d := pos.distance_to(listener)
	if d > max_distance:
		return
	_ids.append(unit_id)
	_dist.append(d)
	_pos.append(pos)
	_two_tone.append(two_tone)


## Assigns slots. Returns the number of voices in use.
func commit() -> int:
	var n := _ids.size()
	heard = n
	# The `cap` nearest sources (n is a handful: selection by repeated minimum).
	var chosen := PackedInt32Array()
	var taken: Array[bool] = []
	taken.resize(n)
	for k: int in mini(cap, n):
		var best := -1
		for i: int in n:
			if not taken[i] and (best < 0 or _dist[i] < _dist[best]):
				best = i
		taken[best] = true
		chosen.append(best)
	culled = n - chosen.size()
	# Free the slots whose unit is no longer chosen, keep the others in place.
	var placed: Array[bool] = []
	placed.resize(chosen.size())
	for slot: int in cap:
		var keep := false
		if slot_unit[slot] != NO_UNIT:
			for c: int in chosen.size():
				if _ids[chosen[c]] == slot_unit[slot]:
					placed[c] = true
					keep = true
					_fill(slot, chosen[c])
					break
		if not keep:
			slot_unit[slot] = NO_UNIT
	var used := 0
	for c: int in chosen.size():
		if placed[c]:
			used += 1
			continue
		for slot: int in cap:
			if slot_unit[slot] == NO_UNIT:
				slot_mode[slot] = MODE_WAIL
				_fill(slot, chosen[c])
				used += 1
				break
	return used


func _fill(slot: int, i: int) -> void:
	slot_unit[slot] = _ids[i]
	slot_pos[slot] = _pos[i]
	if _two_tone[i]:
		slot_mode[slot] = MODE_HILO
	elif slot_mode[slot] == MODE_YELP:
		slot_mode[slot] = MODE_YELP if _dist[i] < yelp_distance + 15.0 else MODE_WAIL
	else:
		slot_mode[slot] = MODE_YELP if _dist[i] < yelp_distance else MODE_WAIL


func active() -> int:
	var n := 0
	for slot: int in cap:
		if slot_unit[slot] != NO_UNIT:
			n += 1
	return n


func clear() -> void:
	begin()
	for slot: int in cap:
		slot_unit[slot] = NO_UNIT

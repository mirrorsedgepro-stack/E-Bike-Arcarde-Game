class_name InterestManager
extends RefCounted
## 16x16 chunk interest management (pure logic, no nodes, no networking).
##
## Grid convention = docs/ARCHITECTURE.md 6.1: 1 km chunks, (cx, cz) in 0..15,
## chunk (cx, cz) spans global x in [cx*1000 - 8000, +1000), z likewise; chunk
## index = cz * 16 + cx.
##
## * Observers (connected players) have an ANCHOR chunk. The anchor follows
##   the observer's position with hysteresis: it only moves once the observer
##   is more than `anchor_hysteresis_m` past the anchor chunk's border, so
##   riding along a chunk edge does not thrash the 3x3 bubble.
## * Entities (players and NPCs) live in a spatial hash keyed by chunk.
## * An entity is relevant to an observer when its chunk is inside the 3x3
##   block around the observer's anchor; once relevant it stays relevant until
##   it is more than `entity_margin_m` outside that block.
## * active_chunks() is the union of the 3x3 blocks of all observers that
##   activate NPCs, anchor chunks first.

const GRID := 16
const CHUNK := 1000.0
const WORLD_MIN := -8000.0

var anchor_hysteresis_m := 150.0
var entity_margin_m := 100.0


class Observer:
	extends RefCounted
	var id := 0
	var gx := 0.0
	var gz := 0.0
	var anchor := 0                    ## chunk index
	var sees_everything := false       ## agent clients: every player is relevant
	var activates_npcs := true
	var relevant := PackedInt32Array() ## entity ids, refreshed by update_relevance()
	var entered := PackedInt32Array()  ## since the previous update_relevance()
	var left := PackedInt32Array()
	var _set: Dictionary = {}          ## id -> true, mirror of `relevant`


var _observers: Dictionary = {}        ## id -> Observer
var _buckets: Array[Dictionary] = []   ## chunk index -> { entity id: true }
var _ent_chunk: Dictionary = {}        ## entity id -> chunk index
var _ent_x: Dictionary = {}            ## entity id -> global x
var _ent_z: Dictionary = {}
var _active := PackedInt32Array()
var _active_dirty := true
var _ring: Dictionary = {}             ## scratch: chunk -> ring (0 anchor, 1 neighbour)


func _init() -> void:
	_buckets.resize(GRID * GRID)
	for i: int in GRID * GRID:
		_buckets[i] = {}


# ---------------------------------------------------------------- helpers ---

static func chunk_of(gx: float, gz: float) -> int:
	var cx := clampi(int(floor((gx - WORLD_MIN) / CHUNK)), 0, GRID - 1)
	var cz := clampi(int(floor((gz - WORLD_MIN) / CHUNK)), 0, GRID - 1)
	return cz * GRID + cx


static func chunk_xy(chunk: int) -> Vector2i:
	return Vector2i(chunk & 15, chunk >> 4)


## Global x/z of a chunk's minimum corner.
static func chunk_origin(chunk: int) -> Vector2:
	return Vector2(WORLD_MIN + (chunk & 15) * CHUNK, WORLD_MIN + (chunk >> 4) * CHUNK)


## Chebyshev distance in chunks between two chunk indices.
static func chunk_distance(a: int, b: int) -> int:
	return maxi(absi((a & 15) - (b & 15)), absi((a >> 4) - (b >> 4)))


# -------------------------------------------------------------- observers ---

func add_observer(id: int, gx: float, gz: float, sees_everything: bool = false, activates_npcs: bool = true) -> Observer:
	var o := Observer.new()
	o.id = id
	o.gx = gx
	o.gz = gz
	o.anchor = chunk_of(gx, gz)
	o.sees_everything = sees_everything
	o.activates_npcs = activates_npcs
	_observers[id] = o
	_active_dirty = true
	return o


func remove_observer(id: int) -> void:
	if _observers.erase(id):
		_active_dirty = true


func get_observer(id: int) -> Observer:
	return _observers.get(id)


func observer_count() -> int:
	return _observers.size()


## Moves an observer. Returns true when its anchor chunk changed.
func update_observer(id: int, gx: float, gz: float) -> bool:
	var o: Observer = _observers.get(id)
	if o == null:
		return false
	o.gx = gx
	o.gz = gz
	var ax := o.anchor & 15
	var az := o.anchor >> 4
	var min_x := WORLD_MIN + ax * CHUNK
	var min_z := WORLD_MIN + az * CHUNK
	var h := anchor_hysteresis_m
	if gx >= min_x - h and gx < min_x + CHUNK + h and gz >= min_z - h and gz < min_z + CHUNK + h:
		return false
	var c := chunk_of(gx, gz)
	if c == o.anchor:
		return false                   # outside the world edge: clamped to the same chunk
	o.anchor = c
	_active_dirty = true
	return true


func get_anchor(id: int) -> int:
	var o: Observer = _observers.get(id)
	return o.anchor if o != null else -1


# --------------------------------------------------------------- entities ---

## Inserts or moves an entity in the spatial hash.
func set_entity(id: int, gx: float, gz: float) -> void:
	var c := chunk_of(gx, gz)
	var old: int = _ent_chunk.get(id, -1)
	if old != c:
		if old >= 0:
			_buckets[old].erase(id)
		_buckets[c][id] = true
		_ent_chunk[id] = c
	_ent_x[id] = gx
	_ent_z[id] = gz


func remove_entity(id: int) -> void:
	var old: int = _ent_chunk.get(id, -1)
	if old >= 0:
		_buckets[old].erase(id)
		_ent_chunk.erase(id)
		_ent_x.erase(id)
		_ent_z.erase(id)


func has_entity(id: int) -> bool:
	return _ent_chunk.has(id)


func entity_chunk(id: int) -> int:
	return _ent_chunk.get(id, -1)


func entity_count() -> int:
	return _ent_chunk.size()


func chunk_population(chunk: int) -> int:
	return _buckets[chunk].size()


## Entity ids in a chunk (the live Dictionary keys; do not modify).
func entities_in_chunk(chunk: int) -> Array:
	return _buckets[chunk].keys()


# -------------------------------------------------------------- relevance ---

## True when `chunk` is inside the observer's 3x3 block.
func in_bubble(observer_id: int, chunk: int) -> bool:
	var o: Observer = _observers.get(observer_id)
	return o != null and chunk_distance(o.anchor, chunk) <= 1


## Recomputes `relevant`, `entered` and `left` of one observer. The observer's
## own id is never listed.
func update_relevance(observer_id: int) -> Observer:
	var o: Observer = _observers.get(observer_id)
	if o == null:
		return null
	var prev := o._set
	var now: Dictionary = {}
	o.relevant.clear()
	o.entered.clear()
	o.left.clear()
	if o.sees_everything:
		for id: int in _ent_chunk:
			if id != o.id and id <= NetProtocol.ID_PLAYER_LAST:
				now[id] = true
	else:
		var ax := o.anchor & 15
		var az := o.anchor >> 4
		for dz: int in range(-1, 2):
			var cz := az + dz
			if cz < 0 or cz >= GRID:
				continue
			for dx: int in range(-1, 2):
				var cx := ax + dx
				if cx < 0 or cx >= GRID:
					continue
				for id: int in _buckets[cz * GRID + cx]:
					if id != o.id:
						now[id] = true
		# Hysteresis: previously relevant entities linger inside the margin.
		if entity_margin_m > 0.0 and not prev.is_empty():
			var lo_x := WORLD_MIN + (ax - 1) * CHUNK - entity_margin_m
			var hi_x := WORLD_MIN + (ax + 2) * CHUNK + entity_margin_m
			var lo_z := WORLD_MIN + (az - 1) * CHUNK - entity_margin_m
			var hi_z := WORLD_MIN + (az + 2) * CHUNK + entity_margin_m
			for id: int in prev:
				if now.has(id) or not _ent_chunk.has(id):
					continue
				var x: float = _ent_x[id]
				var z: float = _ent_z[id]
				if x >= lo_x and x < hi_x and z >= lo_z and z < hi_z:
					now[id] = true
	for id: int in now:
		o.relevant.append(id)
		if not prev.has(id):
			o.entered.append(id)
	for id: int in prev:
		if not now.has(id):
			o.left.append(id)
	o._set = now
	return o


func is_relevant(observer_id: int, entity_id: int) -> bool:
	var o: Observer = _observers.get(observer_id)
	return o != null and o._set.has(entity_id)


# ---------------------------------------------------------- active chunks ---

## Union of the 3x3 blocks of every NPC-activating observer, ordered by
## priority: anchor chunks (ring 0) first, then neighbours, each group by
## ascending chunk index. Cached until an anchor changes.
func active_chunks() -> PackedInt32Array:
	if not _active_dirty:
		return _active
	_active_dirty = false
	_ring.clear()
	for o: Observer in _observers.values():
		if not o.activates_npcs:
			continue
		var ax := o.anchor & 15
		var az := o.anchor >> 4
		for dz: int in range(-1, 2):
			var cz := az + dz
			if cz < 0 or cz >= GRID:
				continue
			for dx: int in range(-1, 2):
				var cx := ax + dx
				if cx < 0 or cx >= GRID:
					continue
				var c := cz * GRID + cx
				var ring := 0 if (dx == 0 and dz == 0) else 1
				if not _ring.has(c) or ring < int(_ring[c]):
					_ring[c] = ring
	var ring0 := PackedInt32Array()
	var ring1 := PackedInt32Array()
	for c: int in _ring:
		if int(_ring[c]) == 0:
			ring0.append(c)
		else:
			ring1.append(c)
	ring0.sort()
	ring1.sort()
	_active = ring0
	_active.append_array(ring1)
	return _active


func is_chunk_active(chunk: int) -> bool:
	return active_chunks().has(chunk)

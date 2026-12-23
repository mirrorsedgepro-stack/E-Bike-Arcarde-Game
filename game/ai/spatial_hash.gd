class_name SpatialHash
extends RefCounted
## Uniform-grid spatial hash over NpcAgent refs (x/z plane), rebuilt from a
## list each tick (O(n), no per-agent objects). Query fills a caller-owned
## Array so steady-state queries do not allocate.

var cell := 32.0
var _heads: Dictionary = {}             ## cell key -> first index
var _next := PackedInt32Array()
var _items: Array = []                  ## NpcAgent
var _count := 0


func _init(p_cell: float = 32.0) -> void:
	cell = p_cell


func clear() -> void:
	_heads.clear()
	_count = 0


func size() -> int:
	return _count


## Replaces the content with `agents` (anything with gx / gz / type).
func rebuild(agents: Array) -> void:
	_heads.clear()
	var n := agents.size()
	if n > _items.size():
		_items.resize(maxi(64, n))
		_next.resize(_items.size())
	# insert() inlined: this runs for every awake agent every sim tick.
	var heads := _heads
	var c := cell
	var i := 0
	for a: NpcAgent in agents:
		_items[i] = a
		var key := (int(floor(a.gz / c)) + 32768) * 65536 + int(floor(a.gx / c)) + 32768
		_next[i] = heads.get(key, -1)
		heads[key] = i
		i += 1
	_count = n


func insert(a: NpcAgent) -> void:
	var i := _count
	if i >= _items.size():
		_items.resize(maxi(64, _items.size() * 2))
		_next.resize(_items.size())
	_items[i] = a
	var key := (int(floor(a.gz / cell)) + 32768) * 65536 + int(floor(a.gx / cell)) + 32768
	_next[i] = _heads.get(key, -1)
	_heads[key] = i
	_count = i + 1


## Appends every agent within `radius` (x/z distance) of (x, z) whose type bit
## (1 << type) is in `type_mask` to `out`. Returns the number appended.
func query(x: float, z: float, radius: float, type_mask: int, out: Array) -> int:
	var found := 0
	var r2 := radius * radius
	var cx0 := int(floor((x - radius) / cell))
	var cx1 := int(floor((x + radius) / cell))
	var cz0 := int(floor((z - radius) / cell))
	var cz1 := int(floor((z + radius) / cell))
	for cz: int in range(cz0, cz1 + 1):
		for cx: int in range(cx0, cx1 + 1):
			var i: int = _heads.get((cz + 32768) * 65536 + cx + 32768, -1)
			while i >= 0:
				var a: NpcAgent = _items[i]
				if (type_mask >> a.type) & 1:
					var dx := a.gx - x
					var dz := a.gz - z
					if dx * dx + dz * dz <= r2:
						out.append(a)
						found += 1
				i = _next[i]
	return found

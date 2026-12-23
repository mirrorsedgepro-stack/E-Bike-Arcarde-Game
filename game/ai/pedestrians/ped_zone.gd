class_name PedZone
extends RefCounted
## A polygon pedestrians are assigned to instead of the footpath graph:
## beach / park loitering (WANDER) or spectators (STAND, see SpectatorZone).
## Coordinates are global metres; the polygon is in the x/z plane.

enum { WANDER, STAND }

var kind := WANDER
var polygon := PackedVector2Array()    ## global (x, z), any winding, simple polygon
var y := 0.0                           ## ground height (used when the graph has none)
var capacity := 8
var params: PedParams
var name := ""

# Spectator fields (kind == STAND)
var facing_yaw := 0.0                  ## Godot yaw the crowd faces when nothing happens
var look_target := Vector3.ZERO        ## optional point on the track to face
var has_target := false
var min_spacing := 0.7

# Derived / runtime (PedDirector)
var chunk := 0
var centre := Vector2.ZERO
var radius := 0.0
var excitement := 0.0                  ## 0..1, decays; drives cheering
var spots := PackedVector2Array()      ## `capacity` deterministic standing spots
var spot_owner := PackedInt32Array()   ## agent id or 0
var _min := Vector2.ZERO
var _max := Vector2.ZERO


## Recomputes bounds and the deterministic spot list. Called by the director.
func bake(seed_value: int = 0) -> void:
	if polygon.size() < 3:
		push_error("PedZone: polygon needs at least 3 points")
		return
	_min = polygon[0]
	_max = polygon[0]
	centre = Vector2.ZERO
	for p: Vector2 in polygon:
		_min = _min.min(p)
		_max = _max.max(p)
		centre += p
	centre /= polygon.size()
	radius = 0.0
	for p: Vector2 in polygon:
		radius = maxf(radius, p.distance_to(centre))
	chunk = NetProtocol.chunk_index_of(centre.x, centre.y)
	var rng := RandomNumberGenerator.new()
	rng.seed = hash([seed_value, polygon.size(), roundi(centre.x * 10.0), roundi(centre.y * 10.0), capacity])
	spots.resize(0)
	var spacing := min_spacing if kind == STAND else 1.6
	var tries := 0
	while spots.size() < capacity and tries < capacity * 60:
		tries += 1
		if tries % (capacity * 12) == 0:
			spacing *= 0.8             # crowded zone: pack tighter rather than fail
		var p := Vector2(rng.randf_range(_min.x, _max.x), rng.randf_range(_min.y, _max.y))
		if not Geometry2D.is_point_in_polygon(p, polygon):
			continue
		var ok := true
		for q: Vector2 in spots:
			if q.distance_squared_to(p) < spacing * spacing:
				ok = false
				break
		if ok:
			spots.append(p)
	spot_owner.resize(spots.size())
	spot_owner.fill(0)


func contains(x: float, z: float) -> bool:
	if x < _min.x or x > _max.x or z < _min.y or z > _max.y:
		return false
	return Geometry2D.is_point_in_polygon(Vector2(x, z), polygon)


## Takes a free spot for `agent_id`; -1 when the zone is full.
func claim(agent_id: int) -> int:
	for i: int in spot_owner.size():
		if spot_owner[i] == 0:
			spot_owner[i] = agent_id
			return i
	return -1


func release(agent_id: int) -> void:
	for i: int in spot_owner.size():
		if spot_owner[i] == agent_id:
			spot_owner[i] = 0


func occupied() -> int:
	var n := 0
	for o: int in spot_owner:
		if o != 0:
			n += 1
	return n

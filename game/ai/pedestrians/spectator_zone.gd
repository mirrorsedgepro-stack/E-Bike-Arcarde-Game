class_name SpectatorZone
extends PedZone
## Track-side spectator area: a polygon, where the crowd faces, how many fit.
## Used by the pump / race / MX venues and by street events.
##
##   var z := SpectatorZone.facing_point(poly, track_point, 12)
##   director.add_spectator_zone(z)


func _init() -> void:
	kind = STAND
	params = PedParams.spectator()


## Crowd faces `target` (a point on the track, global metres).
static func facing_point(poly: PackedVector2Array, target: Vector3, p_capacity: int, ground_y: float = 0.0) -> SpectatorZone:
	var z := SpectatorZone.new()
	z.polygon = poly
	z.capacity = p_capacity
	z.y = ground_y
	z.look_target = target
	z.has_target = true
	var c := Vector2.ZERO
	for p: Vector2 in poly:
		c += p
	c /= maxi(poly.size(), 1)
	z.facing_yaw = atan2(-(target.x - c.x), -(target.z - c.y))
	return z


## Crowd faces a fixed direction (unit x/z vector, global).
static func facing_dir(poly: PackedVector2Array, dir: Vector2, p_capacity: int, ground_y: float = 0.0) -> SpectatorZone:
	var z := SpectatorZone.new()
	z.polygon = poly
	z.capacity = p_capacity
	z.y = ground_y
	z.facing_yaw = atan2(-dir.x, -dir.y)
	return z


## Rectangle helper: `centre` global, `size` (along, depth), rotated by `yaw`
## so that the crowd looks along the rectangle's local -Z.
static func rect(centre: Vector3, size: Vector2, yaw: float, p_capacity: int) -> SpectatorZone:
	var poly := PackedVector2Array()
	var b := Basis(Vector3.UP, yaw)
	for c: Vector2 in [Vector2(-0.5, -0.5), Vector2(0.5, -0.5), Vector2(0.5, 0.5), Vector2(-0.5, 0.5)]:
		var w := b * Vector3(c.x * size.x, 0.0, c.y * size.y)
		poly.append(Vector2(centre.x + w.x, centre.z + w.z))
	var z := SpectatorZone.new()
	z.polygon = poly
	z.capacity = p_capacity
	z.y = centre.y
	z.facing_yaw = yaw
	return z

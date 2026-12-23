class_name GrindRail
extends Path3D
## A grindable rail: a Path3D whose curve is the top edge of the rail, coping
## or ledge. Place it in a level, draw the curve; StuntScorer asks all rails
## every physics tick whether the bike's bash guard / pegs are locked on one
## and hands the answer to StuntDetector (`detector.grind`).
##
## Lock rule (geometry only - this node applies no forces):
##   * neither wheel is on the ground,
##   * the bike's guard point (under the pegs) is within `snap_radius` of the
##     spline,
##   * the bike points along the rail within `max_heading_deg` (either way),
##   * it moves along the rail faster than `min_speed`.
## Once locked the radius widens by `release_margin` so a wobble does not
## drop the grind.
##
## State written for the detector (GrindRail.sample_all):
##   locked: bool, rail: int (instance id), pegs: int (2 = level and centred,
##   1 = hung up on one side), tilt: rad (bike roll about the rail),
##   slope: rad (+ = uphill in the direction of travel), speed: m/s along
##   the rail, offset: m along the curve, lateral: m off the spline.

@export var snap_radius := 0.22
@export var release_margin := 0.08
@export var max_heading_deg := 35.0
@export var min_speed := 1.5
## |tilt| and lateral offset under which both pegs count as on the rail.
@export var level_tilt_deg := 12.0
@export var level_lateral := 0.12
## Builds a simple tube + posts so the rail can be seen (no collision).
@export var build_visual := true
@export var tube_radius := 0.035
@export var color := Color(0.75, 0.77, 0.8)

static var _rails: Array[GrindRail] = []

var _bounds := AABB()
var _locked_last := false


func _enter_tree() -> void:
	if not _rails.has(self):
		_rails.append(self)


func _exit_tree() -> void:
	_rails.erase(self)


func _ready() -> void:
	refresh()


## Call after editing the curve at run time.
func refresh() -> void:
	_bounds = AABB()
	if curve == null or curve.point_count < 2:
		return
	var pts := curve.get_baked_points()
	if pts.is_empty():
		return
	_bounds = AABB(pts[0], Vector3.ZERO)
	for p in pts:
		_bounds = _bounds.expand(p)
	_bounds = _bounds.grow(snap_radius + release_margin + 0.5)
	if build_visual:
		_build_visual(pts)


static func rail_count() -> int:
	return _rails.size()


## Asks every rail in the tree; writes the lock state into `out` (reused, see
## the header) and returns whether the bike is locked on one.
##   guard_local: the bash-guard point in the bike's frame
##   wheels_down: either wheel has ground contact
static func sample_all(bike_xf: Transform3D, velocity: Vector3, guard_local: Vector3,
		wheels_down: bool, out: Dictionary) -> bool:
	out[&"locked"] = false
	if _rails.is_empty() or wheels_down:
		for r in _rails:
			r._locked_last = false
		return false
	var point := bike_xf * guard_local
	var found := false
	for r in _rails:
		if not found and r.probe(point, bike_xf.basis, velocity, out):
			found = true
			r._locked_last = true
		else:
			r._locked_last = false
	return found


## One rail: is `point` (world, the bike's guard point) locked on it?
func probe(point: Vector3, bike_basis: Basis, velocity: Vector3, out: Dictionary) -> bool:
	if curve == null or curve.point_count < 2:
		return false
	var inv := global_transform.affine_inverse()
	var local := inv * point
	if not _bounds.has_point(local):
		return false
	var offset := curve.get_closest_offset(local)
	var xf := curve.sample_baked_with_rotation(offset, true)
	var on_rail := xf.origin
	var radius := snap_radius + (release_margin if _locked_last else 0.0)
	var delta := local - on_rail
	if delta.length_squared() > radius * radius:
		return false
	# Everything below in world space.
	var basis_w := global_transform.basis
	var tangent := (basis_w * -xf.basis.z).normalized()
	var fwd := -bike_basis.z
	var along := fwd.dot(tangent)
	if absf(along) < cos(deg_to_rad(max_heading_deg)):
		return false
	var speed := velocity.dot(tangent)
	if absf(speed) < min_speed:
		return false
	var dir := tangent if speed >= 0.0 else -tangent
	# Rail "up": world up with the tangent taken out.
	var up := (Vector3.UP - dir * dir.y).normalized()
	var side := dir.cross(up)
	var bike_up := bike_basis.y
	var tilt := atan2(bike_up.dot(side), bike_up.dot(up))
	var lateral := (basis_w * delta).dot(side)
	out[&"locked"] = true
	out[&"rail"] = get_instance_id()
	out[&"tilt"] = tilt
	out[&"slope"] = asin(clampf(dir.y, -1.0, 1.0))
	out[&"speed"] = absf(speed)
	out[&"offset"] = offset
	out[&"lateral"] = lateral
	out[&"pegs"] = 2 if absf(tilt) <= deg_to_rad(level_tilt_deg) and absf(lateral) <= level_lateral else 1
	return true


## Convenience for level code: a rail through `points` (local space, straight
## segments; a change of slope between segments is a kink).
static func from_points(points: PackedVector3Array) -> GrindRail:
	var rail := GrindRail.new()
	var c := Curve3D.new()
	c.bake_interval = 0.1
	for p in points:
		c.add_point(p)
	rail.curve = c
	return rail


func _build_visual(pts: PackedVector3Array) -> void:
	var old := get_node_or_null(^"RailVisual")
	if old != null:
		old.free()
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.metallic = 0.85
	mat.roughness = 0.3
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	var box := BoxMesh.new()
	box.size = Vector3(tube_radius * 2.0, tube_radius * 2.0, 1.0)
	box.material = mat
	mm.mesh = box
	# One stretched box per control-point segment, one post per control point.
	var n := curve.point_count
	mm.instance_count = (n - 1) + n
	var i := 0
	for k in n - 1:
		var a := curve.get_point_position(k)
		var b := curve.get_point_position(k + 1)
		var length := a.distance_to(b)
		if length < 0.001:
			mm.set_instance_transform(i, Transform3D(Basis.from_scale(Vector3.ZERO), a))
		else:
			var basis := Basis.looking_at(b - a, Vector3.UP if absf((b - a).normalized().y) < 0.99 else Vector3.RIGHT)
			mm.set_instance_transform(i, Transform3D(basis.scaled_local(Vector3(1.0, 1.0, length)), (a + b) * 0.5))
		i += 1
	for k in n:
		var p := curve.get_point_position(k)
		var h := maxf(p.y, 0.05)
		mm.set_instance_transform(i, Transform3D(Basis(Vector3.RIGHT, PI * 0.5).scaled_local(Vector3(1.0, 1.0, h)),
				Vector3(p.x, p.y - h * 0.5, p.z)))
		i += 1
	var mi := MultiMeshInstance3D.new()
	mi.name = "RailVisual"
	mi.multimesh = mm
	add_child(mi)

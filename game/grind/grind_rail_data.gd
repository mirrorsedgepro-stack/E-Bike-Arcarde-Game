class_name GrindRailData
extends RefCounted
## One grindable rail as the controller sees it: a world-space polyline (the
## top edge the pegs slide on) plus its tags. Built from a chunk JSON record
## (no node at all), or from any Path3D in group "grind_rail" (GrindRail3D, a
## Spot Builder rail, ...).

## Corners sharper than this count as a kink (segments_crossed, balance jolt).
const KINK_ANGLE := deg_to_rad(5.0)

var rail_id: StringName = &""
var spot_id: StringName = &""
var material: StringName = GrindMaterials.STAINLESS
var kind: StringName = GrindMaterials.KIND_FLAT
var tier := 1
var points := PackedVector3Array()
## Arc length at every point (cum[0] = 0).
var cum := PackedFloat32Array()
var length := 0.0
var aabb := AABB()
## The node this rail came from (null for chunk data).
var node: Node3D
## Body holding this rail's solid (ledge, barrier); the bike stops colliding
## with it while grinding. Optional.
var solid: PhysicsBody3D
## Bookkeeping of GrindRailIndex.
var cells: Array[Vector2i] = []
## Cells computed ahead of GrindRailIndex.add() (worker thread); emptied by add().
var planned: Array[Vector2i] = []
var stamp := 0
var owner_key: Variant = null


static func from_record(rec: Dictionary) -> GrindRailData:
	var d := GrindRailData.new()
	d.rail_id = rec["rail_id"]
	d.spot_id = rec.get("spot_id", &"")
	d.material = rec["material"]
	d.kind = rec["kind"]
	d.tier = int(rec["tier"])
	d.set_points(rec["points"])
	return d


## Reads a Path3D: exported properties when it has them, metadata otherwise
## (rail_id, spot_id, material_type, kind, difficulty_tier).
static func from_path(path: Path3D) -> GrindRailData:
	var d := GrindRailData.new()
	d.node = path
	d.rail_id = StringName(str(_tag(path, &"rail_id", path.name)))
	d.spot_id = StringName(str(_tag(path, &"spot_id", "")))
	var m := StringName(str(_tag(path, &"material_type", "stainless")))
	d.material = m if GrindMaterials.is_material(m) else GrindMaterials.STAINLESS
	var k := StringName(str(_tag(path, &"kind", "flat")))
	d.kind = k if GrindMaterials.KINDS.has(k) else GrindMaterials.KIND_FLAT
	d.tier = clampi(int(_tag(path, &"difficulty_tier", 1)), 1, 5)
	d.set_points(world_points(path))
	return d


static func _tag(n: Node, key: StringName, fallback: Variant) -> Variant:
	if key in n:
		return n.get(key)
	if n.has_meta(key):
		return n.get_meta(key)
	return fallback


## The curve of a Path3D as a world-space polyline: its control points when
## they are all sharp (a polyline), the baked curve otherwise.
static func world_points(path: Path3D) -> PackedVector3Array:
	var out := PackedVector3Array()
	var c := path.curve
	if c == null or c.point_count < 2:
		return out
	var xf := path.global_transform if path.is_inside_tree() else path.transform
	var sharp := true
	for i in c.point_count:
		if c.get_point_in(i) != Vector3.ZERO or c.get_point_out(i) != Vector3.ZERO:
			sharp = false
			break
	if sharp:
		out.resize(c.point_count)
		for i in c.point_count:
			out[i] = xf * c.get_point_position(i)
	else:
		for p in c.tessellate(4, 3.0):
			out.append(xf * p)
	return out


func set_points(p: PackedVector3Array) -> void:
	points = p
	cum.resize(p.size())
	length = 0.0
	if p.is_empty():
		aabb = AABB()
		return
	aabb = AABB(p[0], Vector3.ZERO)
	cum[0] = 0.0
	for i in range(1, p.size()):
		length += p[i - 1].distance_to(p[i])
		cum[i] = length
		aabb = aabb.expand(p[i])


func is_valid() -> bool:
	return points.size() >= 2 and length > 0.05


## Segment index holding arc length `s`, searching from `hint`.
func segment_at(s: float, hint := 0) -> int:
	var n := points.size() - 1
	var i := clampi(hint, 0, n - 1)
	while i < n - 1 and s > cum[i + 1]:
		i += 1
	while i > 0 and s < cum[i]:
		i -= 1
	return i


func point_at(s: float, seg: int) -> Vector3:
	var a := points[seg]
	var b := points[seg + 1]
	var l := cum[seg + 1] - cum[seg]
	return a.lerp(b, clampf((s - cum[seg]) / l, 0.0, 1.0)) if l > 0.0 else a


## Unit direction of segment `seg` in point order.
func tangent(seg: int) -> Vector3:
	var d := points[seg + 1] - points[seg]
	var l := d.length()
	return d / l if l > 0.00001 else Vector3.FORWARD


## Turn angle at interior vertex `i` (0 at the ends).
func corner_angle(i: int) -> float:
	if i <= 0 or i >= points.size() - 1:
		return 0.0
	return tangent(i - 1).angle_to(tangent(i))


## Closest point on segments [seg0, seg1] to `p`. Returns [arc length, segment,
## unclamped parameter along the best segment in metres from its start].
func closest(p: Vector3, seg0 := 0, seg1 := -1) -> Array:
	var n := points.size() - 1
	if seg1 < 0 or seg1 >= n:
		seg1 = n - 1
	var best_d := INF
	var best_s := 0.0
	var best_i := seg0
	var best_raw := 0.0
	for i in range(maxi(seg0, 0), seg1 + 1):
		var a := points[i]
		var ab := points[i + 1] - a
		var l := cum[i + 1] - cum[i]
		if l <= 0.00001:
			continue
		var raw := (p - a).dot(ab) / l
		var t := clampf(raw, 0.0, l)
		var d := p.distance_squared_to(a + ab * (t / l))
		if d < best_d:
			best_d = d
			best_s = cum[i] + t
			best_i = i
			best_raw = cum[i] + raw
	return [best_s, best_i, best_raw]

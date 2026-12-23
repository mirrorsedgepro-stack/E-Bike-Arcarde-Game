class_name EventCourse
extends RefCounted
## The gates of one event run, in the order they must be crossed, and the
## crossing test. Built from a street route (EventDef.route) or from a venue
## layout's timing gates. No nodes: the director feeds it positions.

## A gate counts this far above / below its ground point (bridges, jumps).
const GATE_HEIGHT := 12.0

var gate_pos := PackedVector3Array()      ## middle of the gate, on the ground
var gate_fwd := PackedVector3Array()      ## unit riding direction through it (horizontal)
var gate_half := PackedFloat32Array()     ## half width (m)
var gate_s := PackedFloat32Array()        ## distance from the start along the course (m)
var gate_lap := PackedInt32Array()        ## lap (1..) the gate belongs to
var length := 0.0
var laps := 1


func size() -> int:
	return gate_pos.size()


func is_empty() -> bool:
	return gate_pos.is_empty()


func add_gate(pos: Vector3, fwd: Vector3, width: float, s: float, lap: int = 1) -> void:
	var f := Vector3(fwd.x, 0.0, fwd.z)
	f = f.normalized() if f.length_squared() > 1e-8 else Vector3.FORWARD
	gate_pos.append(pos)
	gate_fwd.append(f)
	gate_half.append(maxf(width, 1.0) * 0.5)
	gate_s.append(s)
	gate_lap.append(lap)


## Gates every `spacing` metres along `route` and one at its end. A closed
## route (last point = first point) repeated for `p_laps` laps.
static func from_route(route: PackedVector3Array, spacing: float, width: float, p_laps: int = 1) -> EventCourse:
	var c := EventCourse.new()
	if route.size() < 2:
		return c
	var cum := PackedFloat32Array()
	cum.resize(route.size())
	for i in range(1, route.size()):
		cum[i] = cum[i - 1] + route[i - 1].distance_to(route[i])
	var total := cum[route.size() - 1]
	if total < 1.0:
		return c
	var stations := PackedFloat32Array()
	if spacing > 1.0:
		var n := int(floor(total / spacing))
		for k in range(1, n + 1):
			var s := spacing * k
			if s < total - spacing * 0.4:
				stations.append(s)
	stations.append(total)
	c.laps = maxi(p_laps, 1)
	for lap in c.laps:
		for s in stations:
			c.add_gate(point_at(route, cum, s), tangent_at(route, cum, s), width, total * lap + s, lap + 1)
	c.length = total * c.laps
	return c


## The gates of a venue layout: per lap the sector gates in riding order, then
## the start / finish line. The first pass over the line after a start behind
## it is not a gate (the clock runs from GO).
static func from_layout(layout: VenueInfo.Layout, p_laps: int = 1) -> EventCourse:
	var c := EventCourse.new()
	if layout == null or layout.gates.is_empty():
		return c
	c.laps = maxi(p_laps, 1)
	var n := layout.gates.size()
	for lap in c.laps:
		for k in range(1, n + 1):
			var g: VenueInfo.Gate = layout.gates[k % n]
			var s := g.s if k < n else layout.length
			c.add_gate(g.transform.origin, -g.transform.basis.z, g.width, layout.length * lap + s, lap + 1)
	c.length = layout.length * c.laps
	return c


## Where the move a -> b crosses gate `i` in riding direction: the fraction
## 0..1 of the move, or -1.0 when it does not.
func crossing(i: int, a: Vector3, b: Vector3) -> float:
	if i < 0 or i >= gate_pos.size():
		return -1.0
	var p := gate_pos[i]
	var f := gate_fwd[i]
	var da := (a.x - p.x) * f.x + (a.z - p.z) * f.z
	var db := (b.x - p.x) * f.x + (b.z - p.z) * f.z
	if da >= 0.0 or db < 0.0:
		return -1.0
	var t := da / (da - db)
	var cx := a.x + (b.x - a.x) * t - p.x
	var cz := a.z + (b.z - a.z) * t - p.z
	var lateral := cx * -f.z + cz * f.x
	if absf(lateral) > gate_half[i]:
		return -1.0
	if absf(a.y + (b.y - a.y) * t - p.y) > GATE_HEIGHT:
		return -1.0
	return t


## Horizontal distance from `pos` to gate `i`.
func distance_to(i: int, pos: Vector3) -> float:
	if i < 0 or i >= gate_pos.size():
		return 0.0
	var p := gate_pos[i]
	return Vector2(pos.x - p.x, pos.z - p.z).length()


## Gate `i` as a transform: origin on the ground, -Z = riding direction.
func gate_transform(i: int) -> Transform3D:
	return Transform3D(Basis.looking_at(gate_fwd[i], Vector3.UP), gate_pos[i])


static func point_at(route: PackedVector3Array, cum: PackedFloat32Array, s: float) -> Vector3:
	var n := route.size()
	if s <= 0.0:
		return route[0]
	for i in range(1, n):
		if s <= cum[i]:
			var seg := cum[i] - cum[i - 1]
			return route[i - 1].lerp(route[i], (s - cum[i - 1]) / seg if seg > 1e-6 else 0.0)
	return route[n - 1]


## Riding direction at `s`, averaged over a few metres so a gate on a corner
## faces the way the rider is actually going.
static func tangent_at(route: PackedVector3Array, cum: PackedFloat32Array, s: float, span: float = 6.0) -> Vector3:
	var total := cum[cum.size() - 1]
	var a := point_at(route, cum, clampf(s - span, 0.0, total))
	var b := point_at(route, cum, clampf(s + span * 0.25, 0.0, total))
	var d := Vector3(b.x - a.x, 0.0, b.z - a.z)
	return d.normalized() if d.length_squared() > 1e-6 else Vector3.FORWARD


static func route_length(route: PackedVector3Array) -> float:
	var total := 0.0
	for i in range(1, route.size()):
		total += route[i - 1].distance_to(route[i])
	return total

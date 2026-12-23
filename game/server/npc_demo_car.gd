class_name NpcDemoCar
extends NpcAgent
## Trivial demo agent proving the NPC plumbing end to end: a car that laps a
## rounded rectangle inside its home chunk at constant speed with its lights
## on. Not traffic AI - Phase 3 replaces it with lane-graph agents.

const CORNER_R := 14.0

var _half := Vector2(200.0, 150.0)     ## half extents of the loop (centre lines)
var _center := Vector2.ZERO            ## global x/z
var _s := 0.0                          ## distance along the loop
var _perimeter := 1.0
var _cruise := 10.0


func _spawn(_world: NpcWorld, rng: RandomNumberGenerator) -> void:
	var origin := InterestManager.chunk_origin(home_chunk)
	_half = Vector2(rng.randf_range(120.0, 380.0), rng.randf_range(120.0, 380.0))
	_center = origin + Vector2(500.0, 500.0) + Vector2(rng.randf_range(-80.0, 80.0), rng.randf_range(-80.0, 80.0))
	_cruise = rng.randf_range(8.0, 16.0)
	_perimeter = 4.0 * (_half.x + _half.y) - 8.0 * CORNER_R + TAU * CORNER_R
	_s = rng.randf() * _perimeter
	type = NetProtocol.NPC_CAR
	flags = NetProtocol.NF_LIGHTS
	speed = _cruise
	gy = 0.0
	_place()


func _tick(dt: float, _world: NpcWorld) -> void:
	_s = fposmod(_s + _cruise * dt, _perimeter)
	_place()


func _wake(asleep_s: float) -> void:
	# Fast-forward along the loop instead of simulating the gap.
	_s = fposmod(_s + _cruise * asleep_s, _perimeter)
	_place()


# Rounded rectangle, clockwise seen from above (+X east, +Z south):
# north edge heading east, east edge heading south, and so on.
func _place() -> void:
	var sx := 2.0 * (_half.x - CORNER_R)
	var sz := 2.0 * (_half.y - CORNER_R)
	var arc := PI * 0.5 * CORNER_R
	var d := _s
	var px := 0.0
	var pz := 0.0
	var heading := 0.0             # direction of travel as an angle: 0 = +X, PI/2 = +Z
	var turning := false
	for leg: int in 4:
		var straight := sx if (leg % 2) == 0 else sz
		var hx := _half.x if (leg % 2) == 0 else _half.y
		var hz := _half.y if (leg % 2) == 0 else _half.x
		var base := leg * PI * 0.5
		if d < straight:
			# local frame of this leg: travel along +u at v = -hz
			var u := -hx + CORNER_R + d
			var lp := Vector2(u, -hz).rotated(base)
			px = lp.x
			pz = lp.y
			heading = base
			break
		d -= straight
		if d < arc:
			var ang := d / CORNER_R
			var c := Vector2(hx - CORNER_R, -hz + CORNER_R)
			var lp2 := (c + Vector2(sin(ang), -cos(ang)) * CORNER_R).rotated(base)
			px = lp2.x
			pz = lp2.y
			heading = base + ang
			turning = true
			break
		d -= arc
	gx = _center.x + px
	gz = _center.y + pz
	# Godot yaw: forward (-Z) rotated about +Y. Travel dir = (cos h, sin h) in x/z.
	yaw = atan2(-cos(heading), -sin(heading))
	steer = 0.35 if turning else 0.0
	roll = 0.04 if turning else 0.0

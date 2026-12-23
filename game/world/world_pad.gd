class_name WorldPad
extends RefCounted
## A graded building platform in the terrain: the ground inside `rect` is
## levelled to `y` (minus `sink` away from the edge, so a venue's own ground
## grid sits on top without z-fighting) and blended back to the natural
## terrain over `margin` metres outside it.
##
## The result is a function of the global position and the natural height
## only, so neighbouring chunks agree on their shared border, and the client
## streamer, the Terrain3D backend and the server height fields can all apply
## the same pad.

## Global x / z rectangle (Rect2.position = min x, min z).
var rect := Rect2()
var y := 0.0
## Blend distance outside the rectangle (m).
var margin := 30.0
## How far the pad is lowered inside the rectangle, reached `inner` metres in.
var sink := 0.35
var inner := 3.0
## Road meshes, building meshes and their colliders are removed inside the
## rectangle grown by this much.
var clear_margin := 2.0
var id := &""


static func make(p_id: StringName, p_rect: Rect2, p_y: float, p_margin := 30.0) -> WorldPad:
	var pad := WorldPad.new()
	pad.id = p_id
	pad.rect = p_rect
	pad.y = p_y
	pad.margin = p_margin
	return pad


func outer_rect() -> Rect2:
	return rect.grow(margin)


func clear_rect() -> Rect2:
	return rect.grow(clear_margin)


func affects_chunk(cx: int, cz: int) -> bool:
	var o := WorldData.chunk_origin(cx, cz)
	return outer_rect().intersects(Rect2(o.x, o.z, WorldData.CHUNK, WorldData.CHUNK), true)


## Height after grading for a point whose natural height is `natural`.
func height(x: float, z: float, natural: float) -> float:
	var dx := maxf(maxf(rect.position.x - x, x - rect.end.x), 0.0)
	var dz := maxf(maxf(rect.position.y - z, z - rect.end.y), 0.0)
	if dx <= 0.0 and dz <= 0.0:
		var depth := minf(minf(x - rect.position.x, rect.end.x - x), minf(z - rect.position.y, rect.end.y - z))
		return y - sink * smoothstep(0.0, inner, depth)
	var d := sqrt(dx * dx + dz * dz)
	if d >= margin:
		return natural
	return lerpf(y, natural, smoothstep(0.0, 1.0, d / margin))


## Grades a 513 x 513 height array of chunk (cx, cz) in place.
func apply(heights: PackedFloat32Array, cx: int, cz: int) -> void:
	var o := WorldData.chunk_origin(cx, cz)
	var outer := outer_rect()
	var s := WorldData.SPACING
	var n := WorldData.NODES
	var i0 := clampi(int(floor((outer.position.x - o.x) / s)), 0, n - 1)
	var i1 := clampi(int(ceil((outer.end.x - o.x) / s)), 0, n - 1)
	var j0 := clampi(int(floor((outer.position.y - o.z) / s)), 0, n - 1)
	var j1 := clampi(int(ceil((outer.end.y - o.z) / s)), 0, n - 1)
	for j in range(j0, j1 + 1):
		var z := o.z + j * s
		for i in range(i0, i1 + 1):
			var k := j * n + i
			heights[k] = height(o.x + i * s, z, heights[k])

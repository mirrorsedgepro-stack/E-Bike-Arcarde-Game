class_name TrafficDebugImage
extends RefCounted
## Headless top-down rasteriser for a RoadGraph (and optional car boxes):
## writes a PNG without any renderer. North (-z) is up, east (+x) right.

const KIND_COLORS: Array[Color] = [
	Color(0.85, 0.85, 0.9), Color(0.9, 0.6, 0.2), Color(0.3, 0.8, 0.4),
	Color(0.9, 0.3, 0.8), Color(0.6, 0.45, 0.2), Color(1.0, 1.0, 0.2)]

var image: Image
var rect: Rect2
var scale := 4.0     ## pixels per metre


func begin(p_rect: Rect2, px_per_m: float) -> void:
	rect = p_rect
	scale = px_per_m
	image = Image.create(maxi(int(rect.size.x * scale), 8), maxi(int(rect.size.y * scale), 8), false, Image.FORMAT_RGB8)
	image.fill(Color(0.08, 0.09, 0.1))


func to_px(p: Vector3) -> Vector2:
	return Vector2((p.x - rect.position.x) * scale, (p.z - rect.position.y) * scale)


func line(a: Vector2, b: Vector2, c: Color) -> void:
	var n := int(maxf(absf(b.x - a.x), absf(b.y - a.y))) + 1
	var w := image.get_width()
	var h := image.get_height()
	for i: int in n + 1:
		var p := a.lerp(b, float(i) / n)
		var x := int(p.x)
		var y := int(p.y)
		if x >= 0 and y >= 0 and x < w and y < h:
			image.set_pixel(x, y, c)


func draw_graph(g: RoadGraph, arrows: bool = true) -> void:
	for e: int in g.edge_count():
		var c := KIND_COLORS[g.edge_kind(e)]
		var f := g.edge_flags(e)
		if f & RoadGraph.EF_JUNCTION:
			c = Color(0.3, 0.55, 0.9)
			match g.edge_turn(e):
				RoadGraph.TURN_LEFT: c = Color(0.2, 0.8, 0.8)
				RoadGraph.TURN_RIGHT: c = Color(0.9, 0.4, 0.3)
				RoadGraph.TURN_UTURN: c = Color(0.9, 0.2, 0.6)
		elif g.edge_kind(e) == RoadGraph.KIND_ROAD and (f & RoadGraph.EF_ARTERIAL):
			c = Color(1, 1, 1)
		var n := g.edge_point_count(e)
		for i: int in n - 1:
			line(to_px(g.edge_point(e, i)), to_px(g.edge_point(e, i + 1)), c)
		if arrows and (f & RoadGraph.EF_CAR_OK) and not (f & RoadGraph.EF_JUNCTION) and g.edge_length(e) > 6.0:
			var s := g.edge_length(e) * 0.5
			var p := g.sample(e, s)
			var d := g.sample_dir(e, s)
			var l := Vector3(d.z, 0, -d.x)
			line(to_px(p + d * 1.5), to_px(p - d * 1.5 + l * 0.9), Color(1, 0.8, 0))
			line(to_px(p + d * 1.5), to_px(p - d * 1.5 - l * 0.9), Color(1, 0.8, 0))


func box(pos: Vector3, yaw: float, length: float, width: float, c: Color) -> void:
	var f := Vector3(-sin(yaw), 0, -cos(yaw))
	var r := Vector3(f.z, 0, -f.x)
	var a := to_px(pos + f * length * 0.5 + r * width * 0.5)
	var b := to_px(pos + f * length * 0.5 - r * width * 0.5)
	var cc := to_px(pos - f * length * 0.5 - r * width * 0.5)
	var d := to_px(pos - f * length * 0.5 + r * width * 0.5)
	line(a, b, c)
	line(b, cc, c)
	line(cc, d, c)
	line(d, a, c)


func dot(pos: Vector3, c: Color, r: int = 2) -> void:
	var p := to_px(pos)
	for dx: int in range(-r, r + 1):
		for dy: int in range(-r, r + 1):
			var x := int(p.x) + dx
			var y := int(p.y) + dy
			if x >= 0 and y >= 0 and x < image.get_width() and y < image.get_height():
				image.set_pixel(x, y, c)


func save(path: String) -> Error:
	return image.save_png(path)

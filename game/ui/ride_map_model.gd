class_name RideMapModel
extends RefCounted
## The in-ride map as plain data (no nodes; tests drive it directly).
##
## A square WORLD WINDOW (metres, x / z) is drawn once into a cached texture:
## the road polylines inside it. Everything that moves or can change - the
## player, other riders, safehouses, venues, hero spots - is a MARKER, placed
## over the texture each time the map is redrawn. Small maps (Tokyo) fit in one
## fixed window; streamed maps (Oran Park) use a window of `stream_window`
## metres that follows the player in steps of `stream_step`.
##
## North (-Z) is up, +X is right.

const PLAYER := 0
const RIDER := 1
const SAFEHOUSE := 2
const VENUE := 3
const SPOT := 4
const PLACE := 5
const KIND_NAMES: PackedStringArray = ["You", "Rider", "Safehouse", "Venue", "Grind spot", "Place"]
## Kinds that stay on the minimap's edge when out of range (others are hidden).
const EDGE_KINDS: Array[int] = [SAFEHOUSE, VENUE]

## World rectangle (x, z) covered by the cached road texture.
var window := Rect2(-500.0, -500.0, 1000.0, 1000.0)
## True: the window follows the player (streamed map).
var streamed := false
var stream_window := 3000.0
var stream_step := 500.0
## Road polylines inside the window: [{ points: PackedVector2Array (world x / z), width: float, kind: String }].
var roads: Array = []
## Bumped whenever `roads` or `window` changed: the texture must be redrawn.
var roads_revision := 0
## Fixed markers: [{ kind, pos: Vector2 (world x / z), label }].
var markers: Array = []
## Other riders: id -> { pos: Vector2, name }.
var riders: Dictionary = {}
var player := Vector2.ZERO
## Radians, 0 = north (-Z), clockwise positive (east = PI / 2).
var player_heading := 0.0
## Bumped whenever a marker, a rider or the player moved enough to redraw.
var markers_revision := 0


# ------------------------------------------------------------- window -----

## The smallest square around `bounds` plus a margin (metres).
static func fit_window(bounds: Rect2, margin: float = 40.0) -> Rect2:
	var side := maxf(bounds.size.x, bounds.size.y) + margin * 2.0
	var c := bounds.get_center()
	return Rect2(c.x - side * 0.5, c.y - side * 0.5, side, side)


func set_window(rect: Rect2) -> void:
	if rect.is_equal_approx(window):
		return
	window = rect
	roads_revision += 1


## Streamed maps: the window centred on the `stream_step` cell the player is in.
func stream_window_for(pos: Vector2) -> Rect2:
	var cx := (floorf(pos.x / stream_step) + 0.5) * stream_step
	var cz := (floorf(pos.y / stream_step) + 0.5) * stream_step
	return Rect2(cx - stream_window * 0.5, cz - stream_window * 0.5, stream_window, stream_window)


## Moves the window when the player left its cell. True = it moved (the caller
## refills the roads).
func follow(pos: Vector2) -> bool:
	if not streamed:
		return false
	var want := stream_window_for(pos)
	if want.is_equal_approx(window):
		return false
	window = want
	roads.clear()
	roads_revision += 1
	return true


## World chunk coordinates (size `chunk_m`, grid origin `origin`) the window touches.
func window_chunks(chunk_m: float, origin: Vector2) -> Array[Vector2i]:
	var out: Array[Vector2i] = []
	var x0 := int(floor((window.position.x - origin.x) / chunk_m))
	var z0 := int(floor((window.position.y - origin.y) / chunk_m))
	var x1 := int(floor((window.end.x - 0.001 - origin.x) / chunk_m))
	var z1 := int(floor((window.end.y - 0.001 - origin.y) / chunk_m))
	for z: int in range(z0, z1 + 1):
		for x: int in range(x0, x1 + 1):
			out.append(Vector2i(x, z))
	return out


# -------------------------------------------------------------- roads -----

func clear_roads() -> void:
	roads.clear()
	roads_revision += 1


## Adds a polyline (world metres). Points closer than `min_step` to the last
## kept one are dropped; lines wholly outside the window are skipped. Returns
## true when it was kept.
func add_polyline(points: PackedVector3Array, width: float, kind: String = "road", min_step: float = 2.0) -> bool:
	if points.size() < 2:
		return false
	var out := PackedVector2Array()
	var box := Rect2(Vector2(points[0].x, points[0].z), Vector2.ZERO)
	var last := Vector2(INF, INF)
	for i: int in points.size():
		var p := Vector2(points[i].x, points[i].z)
		box = box.expand(p)
		if i == points.size() - 1 or last.distance_squared_to(p) >= min_step * min_step:
			out.append(p)
			last = p
	if out.size() < 2 or not window.grow(width).intersects(box.grow(0.01)):
		return false
	roads.append({"points": out, "width": width, "kind": kind})
	roads_revision += 1
	return true


## Bounding rectangle of a set of polylines / points (world x / z).
static func bounds_of(lines: Array) -> Rect2:
	var have := false
	var box := Rect2()
	for line: Variant in lines:
		for p: Vector3 in (line as PackedVector3Array):
			var q := Vector2(p.x, p.z)
			if not have:
				box = Rect2(q, Vector2.ZERO)
				have = true
			else:
				box = box.expand(q)
	return box


# ------------------------------------------------------------ mapping -----

## World (x, z) -> 0..1 inside the window (0, 0 = north-west corner).
func to_unit(world: Vector2) -> Vector2:
	return (world - window.position) / window.size


## World (x, z) -> pixels of a square of `side` showing the whole window.
func to_px(world: Vector2, side: float) -> Vector2:
	return to_unit(world) * side


## The part of the window the minimap shows: a square of 2 x `radius` metres
## around the player, kept inside the window.
func mini_view(radius: float) -> Rect2:
	var side := minf(radius * 2.0, window.size.x)
	var pos := player - Vector2(side, side) * 0.5
	pos.x = clampf(pos.x, window.position.x, window.end.x - side)
	pos.y = clampf(pos.y, window.position.y, window.end.y - side)
	return Rect2(pos, Vector2(side, side))


## Where a world point lands in a widget of `side` pixels showing `view`.
## { pos: Vector2, inside: bool, clamped: Vector2 (on the edge when outside) }
static func place_in_view(world: Vector2, view: Rect2, side: float, edge_margin: float = 8.0) -> Dictionary:
	var p := (world - view.position) / view.size * side
	var inside := p.x >= 0.0 and p.y >= 0.0 and p.x <= side and p.y <= side
	var c := Vector2(clampf(p.x, edge_margin, side - edge_margin), clampf(p.y, edge_margin, side - edge_margin))
	return {"pos": p, "inside": inside, "clamped": c}


## Heading for the map (0 = north, clockwise) from a world forward vector.
static func heading_of(forward: Vector3) -> float:
	if absf(forward.x) < 0.0001 and absf(forward.z) < 0.0001:
		return 0.0
	return atan2(forward.x, -forward.z)


# ------------------------------------------------------------ markers -----

func set_markers(list: Array) -> void:
	markers = list
	markers_revision += 1


func add_marker(kind: int, pos: Vector2, label: String = "") -> void:
	markers.append({"kind": kind, "pos": pos, "label": label})
	markers_revision += 1


## Player position (world x / z) and heading. True when it moved by more than
## `min_move` metres or turned by more than ~3 degrees since the last redraw.
func set_player(pos: Vector2, heading: float, min_move: float = 0.5) -> bool:
	if pos.distance_to(player) < min_move and absf(angle_difference(heading, player_heading)) < 0.05:
		return false
	player = pos
	player_heading = heading
	markers_revision += 1
	return true


## Replaces the other riders: { id: Vector2 } and { id: name }. True when
## somebody joined, left or moved more than `min_move` metres.
func set_riders(positions: Dictionary, names: Dictionary = {}, min_move: float = 1.0) -> bool:
	var dirty := positions.size() != riders.size()
	for id: Variant in positions:
		var pos: Vector2 = positions[id]
		if not riders.has(id) or (riders[id].pos as Vector2).distance_to(pos) >= min_move:
			dirty = true
	if not dirty:
		return false
	var next := {}
	for id: Variant in positions:
		next[id] = {"pos": positions[id], "name": str(names.get(id, "Rider %s" % id))}
	riders = next
	markers_revision += 1
	return true


## Everything to draw over a view of the map, player last (on top):
## [{ kind, pos (px in a square of `side`), label, edge (bool: pinned to the border) }].
## Markers outside the view are dropped unless their kind is in EDGE_KINDS and
## `pin_edges` is on (the minimap); riders outside are always dropped.
func draw_list(view: Rect2, side: float, pin_edges: bool) -> Array:
	var out: Array = []
	for m: Dictionary in markers:
		var at := place_in_view(m.pos, view, side)
		if bool(at.inside):
			out.append({"kind": int(m.kind), "pos": at.pos, "label": str(m.get("label", "")), "edge": false})
		elif pin_edges and EDGE_KINDS.has(int(m.kind)):
			out.append({"kind": int(m.kind), "pos": at.clamped, "label": str(m.get("label", "")), "edge": true})
	for id: Variant in riders:
		var at := place_in_view(riders[id].pos, view, side)
		if bool(at.inside):
			out.append({"kind": RIDER, "pos": at.pos, "label": str(riders[id].name), "edge": false})
	var me := place_in_view(player, view, side)
	out.append({"kind": PLAYER, "pos": me.clamped if not bool(me.inside) else me.pos, "label": "", "edge": not bool(me.inside)})
	return out


## Nearest fixed marker of `kind` to the player: { label, distance } or {}.
func nearest(kind: int) -> Dictionary:
	var best := {}
	for m: Dictionary in markers:
		if int(m.kind) != kind:
			continue
		var d := player.distance_to(m.pos)
		if best.is_empty() or d < float(best.distance):
			best = {"label": str(m.get("label", "")), "distance": d}
	return best

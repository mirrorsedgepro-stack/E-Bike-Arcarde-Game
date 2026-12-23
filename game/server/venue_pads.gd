class_name ServerVenuePads
extends RefCounted
## The graded venue platforms of a streamed map, for the headless server.
##
## The clients level the terrain under each venue (WorldPad, built by
## OranParkMap.venue_pads() from the 513 x 513 height tiles) and put the
## venue's own floor on top. The server has neither the tiles nor the map
## scripts in every pack, so the same pads are listed here: footprint, blend
## margin, pad level and floor lift. WorldCollision.open() installs them, so
## height_at() and line_of_sight() see the venue floor the riders are on
## instead of the natural hillside.
##
## Source of truth, in this order:
##   1. <map_dir>/server/venue_pads.json, when the map data brings one:
##      { "pads": [ { "id", "rect": [min_x, min_z, size_x, size_z], "y",
##                    "margin", "lift" } ] }
##   2. BUILTIN below (docs/WORLD_STREAMING.md section 7). The levels depend
##      on the installed map data: tests/world_server_collision_test.gd
##      compares them with OranParkMap.venue_pads() and fails when the map
##      was rebuilt and they moved.

const CHUNK := 1000.0
const HALF := 8000.0

## map id -> [ [id, min x, min z, size x, size z, pad level, blend margin, floor lift] ]
const BUILTIN := {
	"oran_park": [
		["pump_track", 10.0, 132.5, 76.0, 40.0, 100.30, 12.0, 0.15],       # origin 48, 152
		["race_circuit", 272.0, -4697.0, 540.0, 790.0, 63.43, 60.0, 0.03], # origin 572, -4292
		["mx_track", -4196.0, 639.0, 312.0, 357.0, 67.27, 30.0, 0.03],     # origin -4036, 820
	],
}


class Pad:
	extends RefCounted
	var id := &""
	var rect := Rect2()                ## global x / z footprint
	var y := 0.0                       ## pad level (the clients' WorldPad.y)
	var margin := 30.0                 ## blend back to the natural terrain outside the rect
	var lift := 0.03                   ## venue floor above the pad level

	func outer_rect() -> Rect2:
		return rect.grow(margin)

	func affects_chunk(cx: int, cz: int) -> bool:
		return outer_rect().intersects(Rect2(cx * CHUNK - HALF, cz * CHUNK - HALF, CHUNK, CHUNK), true)

	## The ground a wheel stands on: the venue floor inside the footprint, the
	## graded blend (same smoothstep as WorldPad.height) in the margin.
	func height(x: float, z: float, natural: float) -> float:
		var dx := maxf(maxf(rect.position.x - x, x - rect.end.x), 0.0)
		var dz := maxf(maxf(rect.position.y - z, z - rect.end.y), 0.0)
		if dx <= 0.0 and dz <= 0.0:
			return y + lift
		var d := sqrt(dx * dx + dz * dz)
		if d >= margin:
			return natural
		return lerpf(y, natural, smoothstep(0.0, 1.0, d / margin))


static func make(id: StringName, rect: Rect2, y: float, margin: float, lift: float) -> Pad:
	var p := Pad.new()
	p.id = id
	p.rect = rect
	p.y = y
	p.margin = maxf(margin, 0.01)
	p.lift = lift
	return p


## Pads of `map_id`; `map_dir` may bring its own list. [] for a map without venues.
static func for_map(map_id: String, map_dir := "") -> Array:
	var out: Array = []
	var path := map_dir.path_join("server/venue_pads.json") if not map_dir.is_empty() else ""
	if not path.is_empty() and FileAccess.file_exists(path):
		var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if typeof(doc) == TYPE_DICTIONARY and typeof(doc.get("pads")) == TYPE_ARRAY:
			for row: Variant in doc["pads"]:
				if typeof(row) != TYPE_DICTIONARY:
					continue
				var r: Variant = (row as Dictionary).get("rect")
				if typeof(r) != TYPE_ARRAY or (r as Array).size() != 4:
					continue
				var rect := Rect2(float(r[0]), float(r[1]), float(r[2]), float(r[3]))
				var y := float(row.get("y", NAN))
				if is_nan(y) or rect.size.x <= 0.0 or rect.size.y <= 0.0 or rect.size.x > 4000.0 or rect.size.y > 4000.0:
					continue
				out.append(make(StringName(str(row.get("id", ""))), rect, y,
						clampf(float(row.get("margin", 30.0)), 0.0, 500.0), clampf(float(row.get("lift", 0.03)), -2.0, 2.0)))
			return out
	for row: Array in BUILTIN.get(map_id, []):
		out.append(make(StringName(row[0]), Rect2(row[1], row[2], row[3], row[4]), row[5], row[6], row[7]))
	return out

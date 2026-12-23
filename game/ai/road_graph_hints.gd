class_name RoadGraphHints
extends RefCounted
## Builds a RoadGraph from a small hand- or tool-authored JSON of road
## centre-lines (schema "ebike-road-hints" v1, documented in docs/TRAFFIC.md).
## This is how scene-based maps (Tokyo) provide roads.
##
##   var graph := RoadGraphHints.load_file("res://ai/traffic/data/tokyo_centre_roads.json",
##           Transform3D(Basis().scaled(Vector3.ONE * 2.0), map_origin))
##
## The optional transform maps hint coordinates into world metres AFTER the
## file's own "scale" / "origin" / "yaw_deg"; lane widths and speeds are taken
## as world units (already at the scaled size) unless "scale_widths" is true.

const KIND_NAMES := {
	"road": RoadGraph.KIND_ROAD, "laneway": RoadGraph.KIND_LANEWAY, "footpath": RoadGraph.KIND_FOOTPATH,
	"steps": RoadGraph.KIND_STEPS, "trail": RoadGraph.KIND_TRAIL, "crossing": RoadGraph.KIND_CROSSING,
}

## Road classes used by map-generated files ("tokyo_road_hints.json"):
## class -> [speed km/h, rank, arterial]
const ROAD_CLASSES := {
	"boulevard": [50.0, 5, true], "avenue": [40.0, 4, true], "street": [40.0, 3, false],
	"side_street": [30.0, 2, false], "alley": [20.0, 1, false],
}

## Files without a "signals" list: signalise every listed intersection where
## at least one arterial meets another road.
var signalise_intersections := true
var max_car_lane_width := 3.6
var builder := RoadGraphBuilder.new()
var errors: PackedStringArray = []


static func load_file(path: String, xform: Transform3D = Transform3D.IDENTITY) -> RoadGraph:
	var text := FileAccess.get_file_as_string(path)
	if text.is_empty():
		return null
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		push_warning("RoadGraphHints: cannot parse %s" % path)
		return null
	return RoadGraphHints.new().build(parsed, xform)


func build(doc: Dictionary, xform: Transform3D = Transform3D.IDENTITY) -> RoadGraph:
	var scale := float(doc.get("scale", 1.0))
	var o: Variant = doc.get("origin", [0, 0, 0])
	var origin := Vector3(float(o[0]), float(o[1]), float(o[2])) if typeof(o) == TYPE_ARRAY and (o as Array).size() >= 3 else Vector3.ZERO
	var local := Transform3D(Basis(Vector3.UP, deg_to_rad(float(doc.get("yaw_deg", 0.0)))).scaled(Vector3.ONE * scale), origin)
	var full := xform * local
	var total_scale := full.basis.get_scale().x
	var wscale := total_scale if bool(doc.get("scale_widths", false)) else 1.0
	var defaults: Dictionary = doc.get("defaults", {}) if typeof(doc.get("defaults")) == TYPE_DICTIONARY else {}
	var count := 0
	var fp_sum := 0.0
	var fp_n := 0
	for r: Variant in doc.get("roads", []):
		if typeof(r) != TYPE_DICTIONARY:
			continue
		var road: Dictionary = r
		var pts := PackedVector3Array()
		for p: Variant in road.get("points", []):
			if typeof(p) != TYPE_ARRAY:
				continue
			var a: Array = p
			if a.size() == 2:
				pts.append(full * Vector3(float(a[0]), 0.0, float(a[1])))
			elif a.size() >= 3:
				pts.append(full * Vector3(float(a[0]), float(a[1]), float(a[2])))
		if pts.size() < 2:
			errors.append("road %d: fewer than 2 points" % count)
			continue
		var kind_name := str(_attr(road, defaults, "kind", "road"))
		# map-generated dialect: kind is a road class, lanes_each_way,
		# carriageway_width, per-road footpath_width
		if ROAD_CLASSES.has(kind_name):
			var rc: Array = ROAD_CLASSES[kind_name]
			road = road.duplicate()
			if not road.has("speed_kmh"):
				road["speed_kmh"] = rc[0]
			if not road.has("rank"):
				road["rank"] = rc[1]
			if not road.has("arterial"):
				road["arterial"] = rc[2]
			if kind_name == "alley" and not road.has("car"):
				road["car"] = false
			kind_name = "laneway" if kind_name == "alley" else "road"
		if road.has("lanes_each_way"):
			if not road.has("lanes_fwd"):
				road["lanes_fwd"] = int(road.lanes_each_way)
			if not road.has("lanes_back"):
				road["lanes_back"] = int(road.lanes_each_way)
		if road.has("footpath_width"):
			fp_sum += float(road.footpath_width)
			fp_n += 1
		if not KIND_NAMES.has(kind_name):
			errors.append("road %d: unknown kind '%s'" % [count, kind_name])
			continue
		var kind: int = KIND_NAMES[kind_name]
		var is_car_kind := kind == RoadGraph.KIND_ROAD or kind == RoadGraph.KIND_LANEWAY
		var oneway := bool(_attr(road, defaults, "oneway", false))
		var nf := int(_attr(road, defaults, "lanes_fwd", 1))
		var nb := 0 if oneway else int(_attr(road, defaults, "lanes_back", nf))
		var lw := float(_attr(road, defaults, "lane_width", 3.2)) * wscale
		if road.has("width") and nf + nb > 0 and not road.has("lane_width"):
			lw = float(road.width) * wscale / (nf + nb)
		var car := bool(_attr(road, defaults, "car", kind == RoadGraph.KIND_ROAD)) and is_car_kind and lw >= 2.3
		var cw := float(road.get("carriageway_width", 0.0)) * wscale
		var flags := 0
		if bool(_attr(road, defaults, "arterial", false)):
			flags |= RoadGraph.EF_ARTERIAL
		if bool(road.get("bridge", false)):
			flags |= RoadGraph.EF_BRIDGE
		if bool(road.get("tunnel", false)):
			flags |= RoadGraph.EF_TUNNEL
		if bool(road.get("roundabout", false)):
			flags |= RoadGraph.EF_ROUNDABOUT
			nb = 0
		var sw_name := str(_attr(road, defaults, "sidewalks", "both" if kind == RoadGraph.KIND_ROAD else "none"))
		var sw := 0
		match sw_name:
			"both": sw = RoadGraphBuilder.SIDE_LEFT | RoadGraphBuilder.SIDE_RIGHT
			"left": sw = RoadGraphBuilder.SIDE_LEFT
			"right": sw = RoadGraphBuilder.SIDE_RIGHT
		builder.add_way(pts, {
			"kind": kind, "car": car, "lanes_fwd": nf, "lanes_back": nb, "lane_width": lw,
			"speed": float(_attr(road, defaults, "speed_kmh", 40.0 if is_car_kind else 5.0)) / 3.6,
			"surface": int(_attr(road, defaults, "surface", 0 if is_car_kind else 3)), "flags": flags,
			"rank": int(_attr(road, defaults, "rank", 4 if (flags & RoadGraph.EF_ARTERIAL) else 2)),
			"sidewalks": sw if car else 0,
			"width": float(road.get("width", 2.0)) * wscale,
			"median": maxf(float(road.get("median", 0.0)) * wscale, (cw - lw * (nf + nb)) if (cw > 0.0 and nb > 0) else 0.0),
		})
		count += 1
	if "footpath_width" in doc:
		builder.footpath_width = float(doc.footpath_width) * wscale
	elif fp_n > 0:
		# the builder has one footpath width: use the mean of the per-road values
		builder.footpath_width = clampf(fp_sum / fp_n * wscale, 1.2, 6.0)
	if bool(doc.get("auto_intersect", true)):
		builder.auto_intersect(float(doc.get("snap", 1.0)) * total_scale)
	for sp: Variant in doc.get("signals", []):
		if typeof(sp) == TYPE_ARRAY and (sp as Array).size() >= 2:
			var a: Array = sp
			var p3 := full * (Vector3(float(a[0]), 0.0, float(a[1])) if a.size() == 2 else Vector3(float(a[0]), float(a[1]), float(a[2])))
			if not builder.mark_signal_near(p3, float(doc.get("signal_snap", 8.0)) * total_scale):
				errors.append("signal at %s: no road vertex nearby" % str(sp))
	var marked := 0
	if not doc.has("signals") and signalise_intersections:
		for it: Variant in doc.get("intersections", []):
			if typeof(it) != TYPE_DICTIONARY or typeof(it.get("position")) != TYPE_ARRAY:
				continue
			if it.has("signals") and not bool(it.signals):
				continue
			var a: Array = it.position
			if a.size() < 3:
				continue
			if builder.mark_signal_near(full * Vector3(float(a[0]), float(a[1]), float(a[2])), 3.0 * total_scale):
				marked += 1
	var g := builder.build()
	g.meta["intersections_signalised"] = marked
	g.meta["source"] = "hints"
	g.meta["name"] = str(doc.get("name", ""))
	if not errors.is_empty():
		g.meta["errors"] = errors
	return g


static func _attr(road: Dictionary, defaults: Dictionary, key: String, fallback: Variant) -> Variant:
	if road.has(key):
		return road[key]
	return defaults.get(key, fallback)

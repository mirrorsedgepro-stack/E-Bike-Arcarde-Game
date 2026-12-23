class_name RoadGraphOsm
extends RefCounted
## Loads the per-chunk map JSON written by scripts/assets/build_map_data.py
## (docs/ASSETS.md; the Oran Park extension of the same schema) into a
## RoadGraph through RoadGraphBuilder.
##
##   var graph := RoadGraphOsm.load_dir("res://assets/map_data/chunks")
##
## * roads[]  -> car ways: lanes.forward / lanes.backward, lane width, speed,
##   surface, bridge / tunnel, arterial flag and priority rank from the class,
##   junction=roundabout rings (EF_ROUNDABOUT, one-way in drawing order)
## * paths[]  -> footpath / steps / trail edge pairs (never driven by traffic)
## * signals  -> intersections[].signals and points[] kind traffic_signals
## * chunk borders stitch by OSM node id, or by position for the inserted cut
##   points (node id 0)
## Dirty data is tolerated: missing lanes, zero-length pieces, duplicate
## pieces, ways that dangle at the edge of the extract (one-way dead ends
## recycle their cars).

const CLASS_RANK := {
	"motorway": 7, "trunk": 6, "primary": 5, "secondary": 4, "tertiary": 3,
	"unclassified": 2, "residential": 2, "living_street": 1, "service": 1, "road": 2, "busway": 2,
}
const ARTERIAL := ["motorway", "trunk", "primary", "secondary"]

var builder := RoadGraphBuilder.new()
## Generate footpaths along roads of these classes (OSM footways are used
## as mapped; suburbs often have none mapped). Empty = never.
var sidewalk_classes: PackedStringArray = []
var default_lane_width := 3.2
var min_car_width := 2.6           ## narrower "roads" become non-car laneways
var stats := {"chunks": 0, "roads": 0, "paths": 0, "skipped": 0, "signals": 0, "roundabout_ways": 0, "duplicates": 0}

var _seen: Dictionary = {}
var _signal_ids: Dictionary = {}


## Loads every chunk_*.json in `dir` and builds the graph. Returns null if no
## chunk was found.
static func load_dir(dir: String, sidewalks_for: PackedStringArray = PackedStringArray()) -> RoadGraph:
	var o := RoadGraphOsm.new()
	o.sidewalk_classes = sidewalks_for
	var d := DirAccess.open(dir)
	if d == null:
		return null
	var files: Array = []
	for f: String in d.get_files():
		if f.begins_with("chunk_") and f.ends_with(".json"):
			files.append(f)
	files.sort()
	for f: String in files:
		o.add_chunk_file(dir.path_join(f))
	if o.stats.chunks == 0:
		return null
	return o.build()


func add_chunk_file(path: String) -> bool:
	var text := FileAccess.get_file_as_string(path)
	if text.is_empty():
		return false
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		push_warning("RoadGraphOsm: cannot parse %s" % path)
		return false
	add_chunk(parsed)
	return true


func add_chunk(chunk: Dictionary) -> void:
	stats.chunks += 1
	for it: Variant in chunk.get("intersections", []):
		if typeof(it) == TYPE_DICTIONARY and it.get("signals", false):
			_signal_ids[int(it.get("id", 0))] = true
	for pt: Variant in chunk.get("points", []):
		if typeof(pt) == TYPE_DICTIONARY and str(pt.get("kind", "")) == "traffic_signals":
			_signal_ids[int(pt.get("id", 0))] = true
	for way: Variant in chunk.get("roads", []):
		if typeof(way) == TYPE_DICTIONARY:
			_add_road(way)
	for way: Variant in chunk.get("paths", []):
		if typeof(way) == TYPE_DICTIONARY:
			_add_path(way)


func build() -> RoadGraph:
	for id: int in _signal_ids:
		if id != 0:
			builder.mark_signal(Vector3.ZERO, id)
			stats.signals += 1
	var g := builder.build()
	g.meta["source"] = "osm"
	g.meta["loader"] = stats
	return g


func _points(way: Dictionary, ids: PackedInt64Array) -> PackedVector3Array:
	var out := PackedVector3Array()
	var raw: Variant = way.get("points", [])
	var nodes: Variant = way.get("nodes", [])
	if typeof(raw) != TYPE_ARRAY:
		return out
	for i: int in (raw as Array).size():
		var p: Variant = raw[i]
		if typeof(p) != TYPE_ARRAY or (p as Array).size() < 3:
			continue
		out.append(Vector3(float(p[0]), float(p[1]), float(p[2])))
		ids.append(int(nodes[i]) if typeof(nodes) == TYPE_ARRAY and i < (nodes as Array).size() and nodes[i] != null else 0)
	return out


func _dup(way: Dictionary, group: String) -> bool:
	var key := "%s:%d:%d" % [group, int(way.get("id", 0)), int(way.get("piece", 0))]
	if _seen.has(key):
		stats.duplicates += 1
		return true
	_seen[key] = true
	return false


func _add_road(way: Dictionary) -> void:
	if _dup(way, "r"):
		return
	var ids := PackedInt64Array()
	var pts := _points(way, ids)
	if pts.size() < 2:
		stats.skipped += 1
		return
	var cls := str(way.get("class", "unclassified"))
	var base := cls.trim_suffix("_link")
	var lanes: Dictionary = way.get("lanes", {}) if typeof(way.get("lanes")) == TYPE_DICTIONARY else {}
	var oneway := bool(way.get("oneway", false))
	var roundabout := bool(way.get("roundabout", false)) or str(way.get("junction", "")) == "roundabout"
	if roundabout:
		oneway = true
		stats.roundabout_ways += 1
	var nf := int(lanes.get("forward", 1))
	var nb := int(lanes.get("backward", 0 if oneway else 1))
	var lw := float(lanes.get("lane_width_m", default_lane_width))
	var width := float(way.get("width_m", lw * maxi(nf + nb, 1)))
	if oneway:
		nb = 0
		nf = maxi(nf, 1)
	elif nb == 0:
		# two-way road mapped with a single shared lane: one lane each way,
		# as wide as the carriageway allows
		nb = 1
		nf = maxi(nf, 1)
		lw = clampf(width * 0.5, 1.7, default_lane_width)
	nf = maxi(nf, 1)      # a way always carries traffic in its drawing direction
	if lw < 1.5 or lw > 6.0:
		lw = default_lane_width
	var access := str(way.get("access", ""))
	var car := bool(way.get("car_passable", true)) and access != "no" and access != "private" and width >= min_car_width
	var laneway := bool(way.get("laneway", false))
	var flags := 0
	if base in ARTERIAL:
		flags |= RoadGraph.EF_ARTERIAL
	if way.get("bridge", false):
		flags |= RoadGraph.EF_BRIDGE
	if way.get("tunnel", false):
		flags |= RoadGraph.EF_TUNNEL
	if roundabout:
		flags |= RoadGraph.EF_ROUNDABOUT
	var speed := float(way.get("maxspeed_kmh", 50.0)) / 3.6
	if speed < 1.5:
		speed = 50.0 / 3.6
	var attrs := {
		"kind": RoadGraph.KIND_LANEWAY if (laneway or base == "service") else RoadGraph.KIND_ROAD,
		"car": car, "lanes_fwd": nf, "lanes_back": nb, "lane_width": lw, "speed": speed,
		"surface": int(way.get("surface", 0)), "flags": flags, "rank": int(CLASS_RANK.get(base, 2)),
		"width": width,
		"sidewalks": (RoadGraphBuilder.SIDE_LEFT | RoadGraphBuilder.SIDE_RIGHT) if (car and base in sidewalk_classes and not roundabout) else 0,
	}
	if not car:
		attrs.speed = minf(speed, 4.0)
	builder.add_way(pts, attrs, ids)
	stats.roads += 1


func _add_path(way: Dictionary) -> void:
	if _dup(way, "p"):
		return
	var ids := PackedInt64Array()
	var pts := _points(way, ids)
	if pts.size() < 2:
		stats.skipped += 1
		return
	var cls := str(way.get("class", "footway"))
	var surface := int(way.get("surface", 3))
	var kind := RoadGraph.KIND_FOOTPATH
	if cls == "steps" or bool(way.get("steps", false)):
		kind = RoadGraph.KIND_STEPS
	elif cls == "track" or cls == "bridleway" or (cls == "path" and surface >= 4):
		kind = RoadGraph.KIND_TRAIL
	var flags := 0
	if way.get("bridge", false):
		flags |= RoadGraph.EF_BRIDGE
	if way.get("tunnel", false):
		flags |= RoadGraph.EF_TUNNEL
	builder.add_way(pts, {
		"kind": kind, "car": false, "width": float(way.get("width_m", 2.0)), "surface": surface, "flags": flags,
		"bike_only": cls == "cycleway" and str(way.get("foot", "")) == "no",
	}, ids)
	stats.paths += 1

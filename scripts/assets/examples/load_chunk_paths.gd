class_name ChunkPathLoader
extends Node3D
## Example: turn one chunk JSON written by build_map_data.py into Path3D nodes.
##
##   var loader := ChunkPathLoader.new()
##   add_child(loader)
##   loader.load_chunk("res://assets/map_data/chunks/chunk_07_06.json")
##
## Each road / path piece becomes a Path3D whose Curve3D follows the centre
## line; the OSM-derived fields are kept as node metadata ("class", "surface",
## "oneway", "lanes", ...). Lane centre curves for traffic are derived with
## lane_curve(): in left-hand traffic the lanes that travel with the way are
## on its left, which is a NEGATIVE lateral offset in the JSON.
##
## Coordinates in the JSON are global game metres (+x east, +z south, +y up).
## The nodes are placed relative to the chunk origin so the chunk root can be
## moved by the floating-origin system.

## Lift the curves a little above the (low-resolution) terrain.
@export var y_offset: float = 0.05
## Skip ways that are in tunnels: their y comes from the terrain above them.
@export var skip_tunnels: bool = true

var chunk: Dictionary = {}

func load_chunk(json_path: String) -> int:
	var text := FileAccess.get_file_as_string(json_path)
	var parsed: Variant = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		push_error("ChunkPathLoader: cannot parse %s" % json_path)
		return 0
	chunk = parsed
	var origin := Vector3(float(chunk["origin"][0]), 0.0, float(chunk["origin"][1]))
	name = "chunk_%02d_%02d" % [int(chunk["chunk"][0]), int(chunk["chunk"][1])]
	position = origin
	var count := 0
	for group: String in ["roads", "paths"]:
		var holder := Node3D.new()
		holder.name = group
		add_child(holder)
		for way: Dictionary in chunk[group]:
			if skip_tunnels and bool(way["tunnel"]):
				continue
			var path := _make_path(way, origin)
			if path != null:
				path.set_meta("group", group)
				holder.add_child(path)
				count += 1
	return count

func _make_path(way: Dictionary, origin: Vector3) -> Path3D:
	var pts: Array = way["points"]
	if pts.size() < 2:
		return null
	var curve := Curve3D.new()
	curve.bake_interval = 2.0
	for p: Array in pts:
		curve.add_point(Vector3(float(p[0]), float(p[1]) + y_offset, float(p[2])) - origin)
	var path := Path3D.new()
	path.name = "%s_%d_%d" % [way["class"], int(way["id"]), int(way["piece"])]
	path.curve = curve
	for key: String in ["id", "class", "name", "surface", "surface_name", "oneway", "maxspeed_kmh",
			"bridge", "layer", "width_m", "car_passable", "length_m"]:
		if way.has(key) and way[key] != null:
			path.set_meta(key, way[key])
	if way.has("lanes"):
		path.set_meta("lanes", way["lanes"])
	return path

## Centre line of one lane: the way's curve shifted sideways by the lane's
## offset_m (negative = left of the way direction). dir = -1 lanes are returned
## reversed, so the curve always runs in the direction of travel.
static func lane_curve(path: Path3D, lane: Dictionary) -> Curve3D:
	var src := path.curve
	var out := Curve3D.new()
	var offset := float(lane["offset_m"])
	var n := src.point_count
	var pts := PackedVector3Array()
	for i in n:
		var a := src.get_point_position(maxi(i - 1, 0))
		var b := src.get_point_position(mini(i + 1, n - 1))
		var dir := (b - a)
		dir.y = 0.0
		dir = dir.normalized() if dir.length_squared() > 0.0 else Vector3.FORWARD
		# Right of the direction of travel on the ground plane (+x east, +z south).
		var right := Vector3(-dir.z, 0.0, dir.x)
		pts.append(src.get_point_position(i) + right * offset)
	if int(lane["dir"]) < 0:
		pts.reverse()
	for p in pts:
		out.add_point(p)
	return out

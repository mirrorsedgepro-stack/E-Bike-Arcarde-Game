class_name SimMapData
extends RefCounted
## Everything the headless world simulation needs to know about one map:
## the lane graph, building footprints for line of sight, safehouses and the
## per-map SimConfig. No scene, no assets, no physics: the same object feeds
## the single-player host and the dedicated server.
##
## Sources:
##   SimMapData.grid()                    procedural test city (always available)
##   SimMapData.from_hints(id, path)      road-hints JSON (scene maps, e.g. Tokyo)
##   SimMapData.load_bundle(json_path)    exported bundle: <id>.simmap.json + <id>.rgc
##   SimMapData.for_map(map_def)          what a client uses: bundle if present,
##                                        else hints through the user:// cache
##
## Bundle (written by save_bundle; shipped in the server pack when present,
## see docs/INTEGRATION.md): a small JSON with the occluders, safehouses and
## config, next to the binary RoadGraph cache it names.

const BUNDLE_FORMAT := "ebike-sim-map"
const BUNDLE_VERSION := 1
## Where bundles live in the project (git-ignored: derived from user-supplied
## scenes) and where a server operator may drop one without rebuilding the pack.
const BUNDLE_DIRS: PackedStringArray = ["res://assets/sim", "user://sim"]
const CACHE_DIR := "user://cache"

var map_id := ""
var title := ""
var graph: RoadGraph
var config := SimConfig.new()
## Building footprints: Rect2 in x/z (world metres) + roof height.
var occluder_rects: Array[Rect2] = []
var occluder_tops := PackedFloat32Array()
## Vector4(x, y, z, radius).
var safehouses: Array[Vector4] = []
var safehouse_names: PackedStringArray = []
## Where the data came from, for logs ("grid", "hints:<path>", "bundle:<path>").
var source := ""


func is_valid() -> bool:
	return graph != null and graph.edge_count() > 0


func add_occluder(rect: Rect2, top_y: float) -> void:
	occluder_rects.append(rect)
	occluder_tops.append(top_y)


func add_safehouse(pos: Vector3, radius: float, label: String = "") -> void:
	safehouses.append(Vector4(pos.x, pos.y, pos.z, radius))
	safehouse_names.append(label)


func safehouse_position(i: int) -> Vector3:
	var s := safehouses[i]
	return Vector3(s.x, s.y, s.z)


func apply_occluders(ctx: WorldContext) -> void:
	for i: int in occluder_rects.size():
		ctx.add_occluder(occluder_rects[i], occluder_tops[i])


# ---------------------------------------------------------------- sources ---

## The procedural 6 x 6 block test city (RoadGraphGrid), centred on `origin`.
static func grid(origin: Vector3 = Vector3.ZERO) -> SimMapData:
	var d := SimMapData.new()
	d.map_id = "grid"
	d.title = "Grid city"
	d.source = "grid"
	var city := RoadGraphGrid.new()
	city.origin = origin
	d.graph = city.build()
	for r: Rect2 in city.building_rects:
		d.add_occluder(r, origin.y + 20.0)
	# One safehouse in the park, one in the far corner block.
	d.add_safehouse(Vector3(city.line_x(city.blocks_x / 2) + city.block_size * 0.5, origin.y,
			city.line_z(city.blocks_z / 2) + city.block_size * 0.5), 9.0, "Park shed")
	return d


## Graph from a road-hints JSON through the binary cache in user://cache
## (keyed by the file's content so an updated map rebuilds by itself).
static func from_hints(id: String, hints_path: String, use_cache: bool = true) -> SimMapData:
	if not FileAccess.file_exists(hints_path):
		return null
	var d := SimMapData.new()
	d.map_id = id
	d.source = "hints:" + hints_path
	if use_cache:
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(CACHE_DIR))
		var key := FileAccess.get_md5(hints_path).substr(0, 10)
		var cache := "%s/%s_%s_v%d.rgc" % [CACHE_DIR, id, key, RoadGraph.CACHE_VERSION]
		d.graph = TrafficDirector.load_or_build(cache, func() -> RoadGraph: return RoadGraphHints.load_file(hints_path))
	else:
		d.graph = RoadGraphHints.load_file(hints_path)
	return d if d.is_valid() else null


static func bundle_path(id: String) -> String:
	for dir: String in BUNDLE_DIRS:
		var p := "%s/%s.simmap.json" % [dir, id]
		if FileAccess.file_exists(p):
			return p
	return ""


## Cheap check (no graph loading): is this a bundle of the current format
## whose graph cache file is there?
static func bundle_usable(json_path: String) -> bool:
	if not FileAccess.file_exists(json_path):
		return false
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(json_path))
	if typeof(parsed) != TYPE_DICTIONARY:
		return false
	var doc: Dictionary = parsed
	return str(doc.get("format", "")) == BUNDLE_FORMAT and int(doc.get("version", 0)) == BUNDLE_VERSION \
			and FileAccess.file_exists(json_path.get_base_dir().path_join(str(doc.get("graph_cache", ""))))


## Map ids a dedicated server on this machine can run: every usable bundle in
## BUNDLE_DIRS (sorted), `configured` when `configured_bundle` is a usable
## bundle path, and the procedural "grid" city last (always available).
static func server_map_ids(configured: String = "", configured_bundle: String = "") -> PackedStringArray:
	var out := PackedStringArray()
	for dir: String in BUNDLE_DIRS:
		if not DirAccess.dir_exists_absolute(dir):
			continue
		var files := DirAccess.get_files_at(dir)
		files.sort()
		for f: String in files:
			if f.ends_with(".simmap.json"):
				var id := f.trim_suffix(".simmap.json")
				if id != "grid" and not out.has(id) and bundle_usable(dir.path_join(f)):
					out.append(id)
	if not configured.is_empty() and configured != "grid" and not out.has(configured) \
			and not configured_bundle.is_empty() and bundle_usable(configured_bundle):
		out.insert(0, configured)
	out.append("grid")
	return out


## Loads `<id>.simmap.json` and the graph cache it names. Null when the file
## is missing, malformed or the cache has another format version.
static func load_bundle(json_path: String) -> SimMapData:
	if not FileAccess.file_exists(json_path):
		return null
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(json_path))
	if typeof(parsed) != TYPE_DICTIONARY:
		return null
	var doc: Dictionary = parsed
	if str(doc.get("format", "")) != BUNDLE_FORMAT or int(doc.get("version", 0)) != BUNDLE_VERSION:
		return null
	var d := SimMapData.new()
	d.map_id = str(doc.get("map_id", ""))
	d.title = str(doc.get("title", ""))
	d.source = "bundle:" + json_path
	d.graph = RoadGraph.load_cache(json_path.get_base_dir().path_join(str(doc.get("graph_cache", ""))))
	if d.graph == null:
		return null
	if typeof(doc.get("config")) == TYPE_DICTIONARY:
		d.config = SimConfig.from_dict(doc["config"])
	for o: Variant in doc.get("occluders", []):
		if typeof(o) == TYPE_ARRAY and (o as Array).size() >= 5:
			d.add_occluder(Rect2(float(o[0]), float(o[1]), float(o[2]), float(o[3])), float(o[4]))
	for s: Variant in doc.get("safehouses", []):
		if typeof(s) == TYPE_ARRAY and (s as Array).size() >= 4:
			d.add_safehouse(Vector3(float(s[0]), float(s[1]), float(s[2])), float(s[3]),
					str(s[4]) if (s as Array).size() > 4 else "")
	return d if d.is_valid() else null


## Writes `<dir>/<map_id>.simmap.json` and `<dir>/<map_id>.rgc`.
func save_bundle(dir: String) -> Error:
	if not is_valid() or map_id.is_empty():
		return ERR_INVALID_DATA
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir) if dir.contains("://") else dir)
	var err := graph.save_cache(dir.path_join(map_id + ".rgc"))
	if err != OK:
		return err
	var occ: Array = []
	for i: int in occluder_rects.size():
		var r := occluder_rects[i]
		occ.append([snappedf(r.position.x, 0.01), snappedf(r.position.y, 0.01), snappedf(r.size.x, 0.01),
				snappedf(r.size.y, 0.01), snappedf(occluder_tops[i], 0.01)])
	var safe: Array = []
	for i: int in safehouses.size():
		var s := safehouses[i]
		safe.append([s.x, s.y, s.z, s.w, safehouse_names[i]])
	var doc := {"format": BUNDLE_FORMAT, "version": BUNDLE_VERSION, "map_id": map_id, "title": title,
		"graph_cache": map_id + ".rgc", "graph_hash": graph.content_hash(), "config": config.to_dict(),
		"occluders": occ, "safehouses": safe,
		"note": "Derived from the map's road hints and building boxes; no meshes or textures."}
	var f := FileAccess.open(dir.path_join(map_id + ".simmap.json"), FileAccess.WRITE)
	if f == null:
		return FileAccess.get_open_error()
	f.store_string(JSON.stringify(doc))
	f.close()
	return OK


## Client / tool entry: the data for a registered map, or null when the map
## has no road graph (testbed, venues) or its files are not installed.
static func for_map(def: MapDef) -> SimMapData:
	if def == null:
		return null
	var id := String(def.id)
	var d: SimMapData = null
	if id == "grid":
		d = grid()
	elif not def.sim_builder.is_empty() and ResourceLoader.exists(def.sim_builder):
		# Map-specific builder: adds occluders and safehouses from the map's own files.
		var script := load(def.sim_builder) as GDScript
		if script != null:
			d = script.call(&"build_sim_data", def) as SimMapData
	if d == null and not def.road_hints_path.is_empty():
		d = from_hints(id, def.road_hints_path)
	if d == null:
		var p := bundle_path(id)
		if not p.is_empty():
			d = load_bundle(p)
	if d != null:
		if d.title.is_empty():
			d.title = def.title
		if not def.sim.is_empty():
			d.config = SimConfig.from_dict(def.sim)
		for s: Variant in def.safehouses:
			if s is Vector4:
				d.add_safehouse(Vector3(s.x, s.y, s.z), s.w)
	return d


## Cheap test (no loading): could for_map() produce something for this map?
static func has_source(def: MapDef) -> bool:
	if def == null:
		return false
	return String(def.id) == "grid" or not def.sim_builder.is_empty() or not def.road_hints_path.is_empty() \
			or not bundle_path(String(def.id)).is_empty()


## Dedicated server entry: `map_id` "grid", or a bundle found by id / given by
## path. Null = no graph for this map on this machine (demo population).
static func for_server(map_id: String, bundle: String = "") -> SimMapData:
	if not bundle.is_empty():
		return load_bundle(bundle)
	if map_id == "grid":
		var d := grid()
		d.config.detect_contacts = true
		return d
	var p := bundle_path(map_id)
	return load_bundle(p) if not p.is_empty() else null

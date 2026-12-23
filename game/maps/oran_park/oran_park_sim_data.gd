class_name OranParkSimData
extends RefCounted
## Living-world data of the Oran Park map (MapDef.sim_builder): the lane graph
## of all 256 chunks, the safehouses and the SimConfig.
##
##   var data := OranParkSimData.build_sim_data(MapRegistry.get_map(&"oran_park"))
##   data.save_bundle("res://assets/sim")      # what the dedicated server loads
##
## Export for the server (writes game/assets/sim/oran_park.simmap.json +
## oran_park.rgc, git-ignored like the map data they are derived from):
##   godot --headless --path game -s res://sim/export_sim_bundle.gd -- --map=oran_park
##
## The graph comes from the chunk JSON through RoadGraphOsm (docs/TRAFFIC.md:
## 42,564 car lanes, 115 signal controllers, 1,751 roundabout ring lanes,
## give-way relations on every connector). Parsing and building takes 6-10 s,
## so it is done once: the result is kept as a RoadGraph cache and found again
## by a key made from the map's index files, in this order:
##   1. the exported bundle graph res://assets/sim/oran_park.rgc / user://sim/
##   2. user://cache/oran_park_<key>_v<n>.rgc
##   3. build from <map_data>/chunks/chunk_*.json, then write (2)
##
## No occluder rectangles: 55,270 buildings as Rect2 would cost every line of
## sight a scan. Line of sight on this map is WorldCollision.line_of_sight
## (height fields + footprint prisms of the ACTIVE chunks only), installed as
## WorldContext.los_override by the server (ServerCore) and by LivingWorld.

const MAP_ID := "oran_park"
const TITLE := "Oran Park, NSW (1:1)"
const SAFEHOUSE_RADIUS := 9.0
## Meta key of the graph cache: identity of the map data it was built from.
const META_KEY := "data_key"

## Safehouses: [x, y, z, name]. Off-street spots (a yard, a reserve, a paddock
## corner) at least 16 m from the nearest car lane, on dry ground, 12 m clear
## of every building footprint and outside the venue pads: one next to each
## place a rider starts from or quick-travels to (town spawn, the three
## venues, the two districts) and one near the densest streets of each 4 km
## cell of the map. y = ground-truth terrain height (server height field).
## Proposed by tests/oran_safehouse_pick.gd; checked by tests/oran_sim_test.gd.
const SAFEHOUSES: Array = [
	[12.0, 97.1, 0.0, "Town centre yard"],
	[110.0, 100.2, 152.0, "Pump track shed"],
	[824.0, 64.6, -4292.0, "Circuit paddock"],
	[-3840.0, 67.8, 820.0, "MX pit corner"],
	[445.5, 114.4, 6392.9, "Estate reserve"],
	[1483.0, 84.4, 4454.0, "Warehouse yard"],
	[-6138.0, 90.4, -7350.0, "North-west back lot"],
	[-6143.7, 78.7, -2514.5, "West back lot"],
	[-6241.4, 61.2, 507.5, "West reserve"],
	[-7878.0, 86.5, 4050.0, "South-west back lot"],
	[-4307.9, 76.8, 6126.9, "South-west reserve"],
	[-1068.0, 82.0, -6718.8, "North back lot"],
	[-315.7, 85.4, 4279.7, "South back lot"],
	[-1581.3, 125.2, -849.9, "Central back lot"],
	[1986.0, 100.5, 1650.0, "Central reserve"],
	[2426.4, 102.6, 5994.5, "South reserve"],
	[709.6, 60.6, -6402.2, "North reserve"],
	[5274.0, 75.6, -5550.0, "North-east back lot"],
	[6116.2, 104.9, -2862.3, "North-east reserve"],
	[7350.0, 59.6, 3450.0, "South-east back lot"],
	[6426.0, 79.4, 5550.0, "South-east reserve"],
]


## SimConfig of the map: suburban traffic (docs/TRAFFIC.md) thinned to what a
## rider can see - the 3 x 3 km bubble is far more than is ever in sight, so the
## population is focused on the riders and each chunk carries 8 vehicles and 6
## pedestrians. Traffic is 3/4 of the tick cost: 8 riders in 8 separate bubbles
## are 9 chunks x 14 slots x 8 = 1008 agents, which is what the cap allows.
static func sim_config() -> SimConfig:
	var c := SimConfig.new()
	c.cars = 6
	c.vans = 1
	c.buses = 1
	c.pedestrians = 6
	c.police = 6
	c.global_cap = 1040
	c.traffic_focus_m = 450.0
	c.ped_focus_m = 220.0
	return c


static func build_sim_data(def: MapDef) -> SimMapData:
	var dir := MapRegistry.ORAN_PARK_DIR
	var d := SimMapData.new()
	d.map_id = MAP_ID
	d.title = def.title if def != null and not def.title.is_empty() else TITLE
	d.config = sim_config()
	var key := data_key(dir)
	if key.is_empty():
		# No map data here (a dedicated server): only an exported bundle will do.
		var p := SimMapData.bundle_path(MAP_ID)
		return SimMapData.load_bundle(p) if not p.is_empty() else null
	d.graph = _cached_graph(key)
	if d.graph != null:
		d.source = "cache:" + str(d.graph.meta.get("_path", ""))
		d.graph.meta.erase("_path")
	else:
		var t0 := Time.get_ticks_msec()
		d.graph = RoadGraphOsm.load_dir(dir.path_join("chunks"))
		if d.graph == null or d.graph.edge_count() == 0:
			return null
		d.graph.meta[META_KEY] = key
		d.graph.meta["build_ms"] = Time.get_ticks_msec() - t0
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(SimMapData.CACHE_DIR))
		d.graph.save_cache(_cache_path(key))
		d.source = "osm:" + dir.path_join("chunks")
	add_safehouses(d)
	return d if d.is_valid() else null


## Adds SAFEHOUSES to `d`.
static func add_safehouses(d: SimMapData) -> void:
	for s: Array in SAFEHOUSES:
		d.add_safehouse(Vector3(float(s[0]), float(s[1]), float(s[2])), SAFEHOUSE_RADIUS, str(s[3]))


## Identity of the installed map data ("" = not installed): the two index
## files every rebuild of the map rewrites.
static func data_key(dir: String) -> String:
	var a := dir.path_join("index.json")
	var b := dir.path_join("roads_index.json")
	if not FileAccess.file_exists(a) or not FileAccess.file_exists(b) \
			or not FileAccess.file_exists(dir.path_join("chunks/chunk_08_08.json")):
		return ""
	return (FileAccess.get_md5(a) + FileAccess.get_md5(b)).md5_text().substr(0, 12)


static func _cache_path(key: String) -> String:
	return "%s/%s_%s_v%d.rgc" % [SimMapData.CACHE_DIR, MAP_ID, key, RoadGraph.CACHE_VERSION]


static func _cached_graph(key: String) -> RoadGraph:
	var paths := PackedStringArray()
	for dir: String in SimMapData.BUNDLE_DIRS:
		paths.append("%s/%s.rgc" % [dir, MAP_ID])
	paths.append(_cache_path(key))
	for p: String in paths:
		if not FileAccess.file_exists(p):
			continue
		var g := RoadGraph.load_cache(p)
		if g != null and str(g.meta.get(META_KEY, "")) == key:
			g.meta["_path"] = p
			return g
	return null

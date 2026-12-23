extends SceneTree
## Tool (not a test): proposes the OranParkSimData.SAFEHOUSES table.
##   godot --headless --path game -s res://tests/oran_safehouse_pick.gd
## One spot near each named place and near the densest street cluster of every
## 4 km cell of the map: 16-40 m from the nearest car lane, on dry ground,
## 12 m clear of every building footprint.

const NAMED := [
	[0.0, 0.0, "Town centre yard"], [110.0, 152.0, "Pump track shed"], [572.0, -4292.0, "Circuit paddock"],
	[-3840.0, 820.0, "MX pit corner"], [491.0, 6432.0, "Estate reserve"], [1483.0, 4430.0, "Warehouse yard"],
]


func _init() -> void:
	var data := OranParkSimData.build_sim_data(MapRegistry.get_map(&"oran_park"))
	var g := data.graph
	var wc := WorldCollision.new()
	wc.lazy = true
	if not wc.open(MapRegistry.ORAN_PARK_DIR):
		printerr("no server collision subset")
		quit(1)
		return
	var anchors: Array = NAMED.duplicate()
	# densest 300 m cell of car lanes per 4 km cell
	var dens := {}
	for e: int in g.edge_count():
		if not g.is_car_lane(e) or (g.edge_flags(e) & RoadGraph.EF_JUNCTION) != 0:
			continue
		var p := g.sample(e, g.edge_length(e) * 0.5)
		var k := Vector2i(int(floor(p.x / 300.0)), int(floor(p.z / 300.0)))
		dens[k] = float(dens.get(k, 0.0)) + g.edge_length(e)
	var best := {}
	for k: Vector2i in dens:
		var big := Vector2i(int(floor((k.x * 300.0 + 8000.0) / 4000.0)), int(floor((k.y * 300.0 + 8000.0) / 4000.0)))
		if not best.has(big) or float(dens[k]) > float(dens[best[big]]):
			best[big] = k
	var n := 0
	for big: Vector2i in best:
		var k: Vector2i = best[big]
		if float(dens[k]) < 1500.0:
			continue
		n += 1
		anchors.append([k.x * 300.0 + 150.0, k.y * 300.0 + 150.0, "Suburb %d" % n])
	var picked: Array[Vector3] = []
	for a: Array in anchors:
		var c := Vector3(float(a[0]), 0.0, float(a[1]))
		var found := false
		for ring: int in range(0, 40):
			var r := ring * 12.0
			var steps := maxi(1, int(TAU * r / 12.0))
			for i: int in steps:
				var p := c + Vector3(cos(TAU * i / steps) * r, 0.0, sin(TAU * i / steps) * r)
				if _ok(g, wc, p, picked, anchors.find(a) < NAMED.size()):
					p.y = wc.height_at(p)
					picked.append(p)
					print("	[%.1f, %.1f, \"%s\"],   # y %.1f, lane %.0f m" % [p.x, p.z, a[2], p.y, g.near_dist])
					found = true
					break
			if found:
				break
		if not found:
			print("# no spot near %s" % str(a))
	quit(0)


func _ok(g: RoadGraph, wc: WorldCollision, p: Vector3, picked: Array[Vector3], named: bool) -> bool:
	for id: StringName in OranParkMap.VENUE_SITES:
		if OranParkMap.venue_rect(id).grow(10.0).has_point(Vector2(p.x, p.z)):
			return false
	if absf(p.x) > 7900.0 or absf(p.z) > 7900.0:
		return false
	for q: Vector3 in picked:
		if Vector2(q.x - p.x, q.z - p.z).length() < (150.0 if named else 1800.0):
			return false
	if is_nan(wc.height_at(p)) or wc.surface_raw_at(p) == 255:
		return false
	for i: int in 9:
		var q := p if i == 0 else p + Vector3(cos(TAU * i / 8.0), 0.0, sin(TAU * i / 8.0)) * 12.0
		if not wc.building_at(q).is_empty() or wc.surface_raw_at(q) == 255:
			return false
	if not g.nearest_edge_fast(p, RoadGraph.MASK_CAR, 300.0 if named else 60.0, true):
		return named
	return g.near_dist >= 16.0 and (named or g.near_dist <= 40.0)

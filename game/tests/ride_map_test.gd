extends SceneTree
## The ride map's logic (RideMapModel): window fitting, world -> map mapping,
## road polylines, the streamed window, marker lists for the minimap and the
## big map, rider updates; plus RideMap on a small road graph (node smoke).
##
##   godot --headless --path game -s res://tests/ride_map_test.gd

var _failures: PackedStringArray = []
var _checks := 0


func _initialize() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if OS.get_cmdline_user_args().has("--verbose-checks"):
		print("%s %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		_failures.append(what)


func _kinds(list: Array) -> Array:
	var out: Array = []
	for m: Dictionary in list:
		out.append(int(m.kind))
	return out


func _find(list: Array, kind: int) -> Dictionary:
	for m: Dictionary in list:
		if int(m.kind) == kind:
			return m
	return {}


func _run() -> void:
	_test_window_and_mapping()
	_test_roads()
	_test_markers()
	_test_streamed()
	await _test_node()
	await _test_streamed_node()
	if _failures.is_empty():
		print("RIDE MAP TEST: PASS (%d checks)" % _checks)
	else:
		for line: String in _failures:
			print("FAIL: " + line)
		print("RIDE MAP TEST: FAIL (%d of %d)" % [_failures.size(), _checks])
	quit(0 if _failures.is_empty() else 1)


func _test_window_and_mapping() -> void:
	var w := RideMapModel.fit_window(Rect2(-100, -300, 400, 200), 50.0)
	_check(is_equal_approx(w.size.x, 500.0) and is_equal_approx(w.size.y, 500.0), "fit_window is square with the margin (%s)" % w)
	_check(w.get_center().is_equal_approx(Vector2(100, -200)), "fit_window keeps the centre (%s)" % w.get_center())
	var m := RideMapModel.new()
	m.set_window(Rect2(-500, -500, 1000, 1000))
	_check(m.to_unit(Vector2(-500, -500)).is_equal_approx(Vector2.ZERO) and m.to_unit(Vector2(500, 500)).is_equal_approx(Vector2.ONE), "to_unit corners")
	_check(m.to_px(Vector2(0, 0), 1024.0).is_equal_approx(Vector2(512, 512)), "world origin is the texture centre")
	# North (-Z) is up, east (+X) is right.
	_check(m.to_px(Vector2(0, -400), 100.0).y < 50.0 and m.to_px(Vector2(400, 0), 100.0).x > 50.0, "north is up, east is right")
	_check(is_equal_approx(RideMapModel.heading_of(Vector3(0, 0, -1)), 0.0), "facing -Z = heading 0 (north)")
	_check(is_equal_approx(RideMapModel.heading_of(Vector3(1, 0, 0)), PI * 0.5), "facing +X = heading 90 deg (east)")
	_check(is_equal_approx(absf(RideMapModel.heading_of(Vector3(0, 0, 1))), PI), "facing +Z = heading 180 deg")
	var rev := m.roads_revision
	m.set_window(Rect2(-500, -500, 1000, 1000))
	_check(m.roads_revision == rev, "setting the same window does not ask for a redraw")
	# The minimap view follows the player but stays inside the window.
	m.set_player(Vector2(0, 0), 0.0)
	_check(m.mini_view(150.0).is_equal_approx(Rect2(-150, -150, 300, 300)), "mini view centred on the player (%s)" % m.mini_view(150.0))
	m.set_player(Vector2(480, -490), 0.0)
	var v := m.mini_view(150.0)
	_check(is_equal_approx(v.end.x, 500.0) and is_equal_approx(v.position.y, -500.0) and is_equal_approx(v.size.x, 300.0), "mini view clamped at the window edge (%s)" % v)
	_check(m.mini_view(5000.0).is_equal_approx(m.window), "a radius larger than the map shows the whole window")


func _test_roads() -> void:
	var m := RideMapModel.new()
	m.set_window(Rect2(0, 0, 1000, 1000))
	var rev := m.roads_revision
	var line := PackedVector3Array()
	for i: int in 101:
		line.append(Vector3(i * 1.0, 3.0, 500.0))          # 100 m, a point every metre
	_check(m.add_polyline(line, 6.0), "polyline inside the window is kept")
	_check(m.roads_revision > rev, "adding a road asks for a texture redraw")
	var kept: PackedVector2Array = m.roads[0].points
	_check(kept.size() >= 50 and kept.size() <= 52, "points closer than 2 m are thinned (%d of 101)" % kept.size())
	_check(kept[0].is_equal_approx(Vector2(0, 500)) and kept[kept.size() - 1].is_equal_approx(Vector2(100, 500)), "both ends survive the thinning")
	_check(not m.add_polyline(PackedVector3Array([Vector3(2000, 0, 2000), Vector3(2100, 0, 2000)]), 6.0), "a line outside the window is skipped")
	_check(not m.add_polyline(PackedVector3Array([Vector3(1, 0, 1)]), 6.0), "a single point is not a line")
	_check(m.add_polyline(PackedVector3Array([Vector3(-50, 0, 10), Vector3(50, 0, 10)]), 4.0, "path"), "a line crossing the border is kept")
	_check(m.roads.size() == 2 and str(m.roads[1].kind) == "path", "kinds are stored")
	var b := RideMapModel.bounds_of([line, PackedVector3Array([Vector3(-20, 0, 900)])])
	_check(b.is_equal_approx(Rect2(-20, 500, 120, 400)), "bounds_of (%s)" % b)
	m.clear_roads()
	_check(m.roads.is_empty(), "clear_roads")


func _test_markers() -> void:
	var m := RideMapModel.new()
	m.set_window(Rect2(-1000, -1000, 2000, 2000))
	m.set_markers([
		{"kind": RideMapModel.SAFEHOUSE, "pos": Vector2(50, 0), "label": "Garage"},
		{"kind": RideMapModel.SAFEHOUSE, "pos": Vector2(800, 0), "label": "Far safehouse"},
		{"kind": RideMapModel.VENUE, "pos": Vector2(0, -900), "label": "Pump track"},
		{"kind": RideMapModel.SPOT, "pos": Vector2(-700, 700), "label": "Dock"},
		{"kind": RideMapModel.SPOT, "pos": Vector2(-20, 30), "label": "Plaza"},
	])
	m.set_player(Vector2(0, 0), 0.0)
	var view := m.mini_view(100.0)
	var mini := m.draw_list(view, 200.0, true)
	# In range: the near safehouse and the near spot. Pinned: far safehouse + venue. Dropped: far spot.
	_check(mini.size() == 5, "minimap draws 2 near + 2 pinned + the player (%d: %s)" % [mini.size(), _kinds(mini)])
	_check(int(mini[mini.size() - 1].kind) == RideMapModel.PLAYER, "the player is drawn last (on top)")
	_check((mini[mini.size() - 1].pos as Vector2).is_equal_approx(Vector2(100, 100)), "the player is at the minimap centre")
	var near: Dictionary = mini[0]
	_check(int(near.kind) == RideMapModel.SAFEHOUSE and not bool(near.edge) and (near.pos as Vector2).is_equal_approx(Vector2(150, 100)), "near safehouse 50 m east = 50 px right (%s)" % [near])
	var far: Dictionary = mini[1]
	_check(bool(far.edge) and is_equal_approx((far.pos as Vector2).x, 192.0) and is_equal_approx((far.pos as Vector2).y, 100.0), "far safehouse pinned to the east edge (%s)" % [far])
	var venue := _find(mini, RideMapModel.VENUE)
	_check(bool(venue.edge) and is_equal_approx((venue.pos as Vector2).y, 8.0), "venue to the north pinned to the top edge (%s)" % [venue])
	var spots := 0
	for e: Dictionary in mini:
		if int(e.kind) == RideMapModel.SPOT:
			spots += 1
	_check(spots == 1, "a grind spot out of range is hidden, not pinned (%d)" % spots)
	var big := m.draw_list(m.window, 800.0, false)
	_check(big.size() == 6, "the big map draws every marker + the player (%d)" % big.size())
	for e: Dictionary in big:
		_check(not bool(e.edge), "nothing is pinned on the big map (%s)" % [e])
	_check(not m.draw_list(view, 200.0, false).any(func(e: Dictionary) -> bool: return bool(e.edge) and int(e.kind) != RideMapModel.PLAYER), "pin_edges = false drops out-of-range markers")
	var n := m.nearest(RideMapModel.SAFEHOUSE)
	_check(str(n.label) == "Garage" and is_equal_approx(float(n.distance), 50.0), "nearest safehouse (%s)" % [n])
	_check(m.nearest(RideMapModel.RIDER).is_empty(), "nearest() of a kind with no markers is empty")

	# Player movement: small jitters do not redraw, real movement does.
	var rev := m.markers_revision
	_check(not m.set_player(Vector2(0.2, 0.1), 0.01), "20 cm / 0.6 deg is not a redraw")
	_check(m.markers_revision == rev, "no revision bump for jitter")
	_check(m.set_player(Vector2(2.0, 0.0), 0.0) and m.markers_revision == rev + 1, "2 m is a redraw")
	_check(m.set_player(Vector2(2.0, 0.0), 0.5), "turning on the spot is a redraw")

	# Other riders.
	_check(m.set_riders({7: Vector2(30, 30), 9: Vector2(900, 900)}, {7: "Bo"}), "two riders appear")
	_check(str(m.riders[7].name) == "Bo" and str(m.riders[9].name) == "Rider 9", "names, with a fallback (%s)" % [m.riders])
	_check(not m.set_riders({7: Vector2(30.3, 30), 9: Vector2(900, 900)}, {7: "Bo"}), "30 cm of rider movement is not a redraw")
	_check(m.set_riders({7: Vector2(40, 30), 9: Vector2(900, 900)}, {7: "Bo"}), "10 m of rider movement is")
	mini = m.draw_list(m.mini_view(100.0), 200.0, true)
	var riders := 0
	for e: Dictionary in mini:
		if int(e.kind) == RideMapModel.RIDER:
			riders += 1
			_check(str(e.label) == "Bo", "the near rider is Bo")
	_check(riders == 1, "only the rider in range is on the minimap (%d)" % riders)
	big = m.draw_list(m.window, 800.0, false)
	_check(_kinds(big).count(RideMapModel.RIDER) == 2, "both riders are on the big map")
	_check(m.set_riders({9: Vector2(900, 900)}), "a rider leaving is a change")
	_check(m.riders.size() == 1 and not m.riders.has(7), "the rider who left is gone")
	_check(m.set_riders({}) and m.riders.is_empty(), "offline: no riders")
	_check(not m.set_riders({}), "still nobody: no redraw")
	# The player outside the window (fell off the map) is pinned, not lost.
	m.set_player(Vector2(5000, 0), 0.0)
	var me := _find(m.draw_list(m.window, 800.0, false), RideMapModel.PLAYER)
	_check(bool(me.edge) and (me.pos as Vector2).x <= 800.0, "a player outside the window is pinned to its edge (%s)" % [me])


func _test_streamed() -> void:
	var m := RideMapModel.new()
	m.streamed = true
	m.stream_window = 3000.0
	m.stream_step = 500.0
	_check(m.follow(Vector2(120, -80)), "first follow() places the window")
	_check(m.window.is_equal_approx(Rect2(-1250, -1750, 3000, 3000)), "window centred on the player's 500 m cell (%s)" % m.window)
	var rev := m.roads_revision
	_check(not m.follow(Vector2(480, -20)), "moving inside the cell keeps the window")
	_check(m.roads_revision == rev, "...and the cached texture")
	m.add_polyline(PackedVector3Array([Vector3(0, 0, 0), Vector3(100, 0, 0)]), 6.0)
	_check(m.follow(Vector2(520, -20)), "crossing into the next cell moves the window")
	_check(m.roads.is_empty() and m.roads_revision > rev, "the roads are refilled for the new window")
	_check(is_equal_approx(m.window.get_center().x, 750.0), "the window moved one step east (%s)" % m.window.get_center())
	var chunks := m.window_chunks(1000.0, Vector2(-8000, -8000))
	_check(chunks.size() == 16 and chunks.has(Vector2i(7, 6)) and chunks.has(Vector2i(10, 9)), "window_chunks covers the 3 km window (%d: %s)" % [chunks.size(), chunks])
	var fixed := RideMapModel.new()
	_check(not fixed.follow(Vector2(9000, 9000)), "a fixed map never moves its window")


func _test_node() -> void:
	# A 3 x 3 block grid as the road graph, a session stand-in with a "bike".
	var data := SimMapData.grid()
	_check(data != null and data.graph != null and data.graph.edge_count() > 0, "grid sim data has a road graph")
	if data == null or data.graph == null:
		return
	data.add_safehouse(Vector3(40, 0, 40), 8.0, "Lock-up")
	var session := _FakeSession.new()
	root.add_child(session)
	var living := _FakeLiving.new()
	living.data = data
	root.add_child(living)
	var map := RideMap.new()
	root.add_child(map)
	_check(map.setup(session, living), "RideMap.setup() on a map with a road graph")
	_check(map.model.roads.size() > 10, "roads were taken from the graph (%d)" % map.model.roads.size())
	_check(map.model.window.size.x > 100.0 and is_equal_approx(map.model.window.size.x, map.model.window.size.y), "window fitted around the graph (%s)" % map.model.window)
	var last: Dictionary = map.model.markers[map.model.markers.size() - 1] if not map.model.markers.is_empty() else {}
	_check(map.model.markers.size() == data.safehouses.size() and str(last.get("label", "")) == "Lock-up" and int(last.get("kind", -1)) == RideMapModel.SAFEHOUSE
			and (last.pos as Vector2).is_equal_approx(Vector2(40, 40)), "one marker per safehouse, with its name (%s)" % [map.model.markers])
	session.bike.position = Vector3(25.0, 0.5, -10.0)
	session.bike.rotation.y = -PI * 0.5           # facing +X
	await process_frame
	await create_timer(0.25).timeout
	_check(map.model.player.distance_to(Vector2(25, -10)) < 0.01, "player sampled from the bike (%s)" % map.model.player)
	_check(absf(map.model.player_heading - PI * 0.5) < 0.01, "heading east (%.2f)" % map.model.player_heading)
	_check(not map.is_big_open(), "big map starts closed")
	var toggles := [0]
	map.big_toggled.connect(func(_on: bool) -> void: toggles[0] += 1)
	map.set_big_open(true)
	_check(map.is_big_open() and toggles[0] == 1 and not map._mini.visible, "big map opens, minimap hides")
	var esc := InputEventAction.new()
	esc.action = &"ui_cancel"
	esc.pressed = true
	Input.parse_input_event(esc)
	await process_frame
	await process_frame
	_check(not map.is_big_open() and map._mini.visible, "Esc / B closes the big map")
	if InputMap.has_action(RideMap.ACTION):
		var ev := InputEventAction.new()
		ev.action = RideMap.ACTION
		ev.pressed = true
		Input.parse_input_event(ev)
		await process_frame
		await process_frame
		_check(map.is_big_open(), "the toggle_map action opens the big map")
		map.set_big_open(false)
	else:
		_check(false, "toggle_map action is registered")
	map.set_mini_enabled(false)
	_check(not map._mini.visible, "the minimap can be switched off (HUD toggle)")
	map.set_big_open(true)
	map.set_big_open(false)
	_check(not map._mini.visible, "...and stays off after the big map closes")
	# Riders from a LivingWorld-shaped object.
	living.online = true
	living.presenter.view.far_players = {4: {"pos": Vector3(60, 0, 70), "ms": 0}}
	var proxy := Node3D.new()
	root.add_child(proxy)
	proxy.position = Vector3(-15, 0, 5)
	living.presenter.view.bikes = {5: proxy}
	living.client.roster = {4: {"name": "Cy"}, 5: {"name": "Bo"}}
	var pos := RideMap.rider_positions(living)
	_check(pos.size() == 2 and (pos[4] as Vector2).is_equal_approx(Vector2(60, 70)) and (pos[5] as Vector2).is_equal_approx(Vector2(-15, 5)), "rider positions from proxies and radar (%s)" % [pos])
	_check(RideMap.rider_names(living) == {4: "Cy", 5: "Bo"}, "rider names from the roster")
	living.online = false
	_check(RideMap.rider_positions(living).is_empty(), "offline: no riders")
	# A scene without road lines has no map.
	var bare := RideMap.new()
	root.add_child(bare)
	_check(not bare.setup(session, null), "setup() is false without road lines")
	bare.queue_free()
	map.queue_free()
	proxy.queue_free()
	session.queue_free()
	living.queue_free()
	await process_frame


class _FakeSession extends Node3D:
	var bike := Node3D.new()
	var map_def: MapDef = null

	func _init() -> void:
		add_child(bike)


class _FakeView extends Node:
	var far_players := {}
	var bikes := {}


class _FakePresenter extends Node:
	var view := _FakeView.new()

	func _init() -> void:
		add_child(view)


class _FakeClient extends Node:
	var roster := {}


class _FakeLiving extends Node:
	var data: SimMapData
	var online := false
	var presenter := _FakePresenter.new()
	var client := _FakeClient.new()

	func _init() -> void:
		add_child(presenter)
		add_child(client)

	func is_online() -> bool:
		return online


# ---- streamed map: per-chunk meshes built on worker threads -----------------

class _FakeChunkData extends RefCounted:
	var dir := ""
	var asked := {}           # file -> times its path was asked for

	func path_of(rel: String) -> String:
		asked[rel] = int(asked.get(rel, 0)) + 1
		return dir.path_join(rel.get_file())


class _FakeStreamer extends Node:
	var data: RefCounted
	var polyline_calls := 0

	func road_polylines(_coord: Vector2i) -> Array:
		polyline_calls += 1
		return [{"points": PackedVector3Array([Vector3(0, 0, 0), Vector3(100, 0, 0)]), "width": 6.0, "kind": "road"}]


class _StreamSession extends Node:
	var bike: Node3D
	var streamer: Node
	var map_def: Variant = null


func _test_streamed_node() -> void:
	# triangulate(): pure geometry
	var tris: Array = RideMap.triangulate([
		[PackedVector2Array([Vector2(0, 0), Vector2(10, 0), Vector2(10.5, 0), Vector2(20, 0)]), 4.0, true],
		[PackedVector2Array([Vector2(0, 5), Vector2(0, 15)]), 1.0, false],
		[PackedVector2Array([Vector2(3, 3)]), 1.0, true],
	], 3.0, 4.0)
	var roads: PackedVector2Array = tris[1]
	var paths: PackedVector2Array = tris[0]
	_check(roads.size() == 12, "triangulate: the 0.5 m stub is merged, two road segments = 12 vertices (%d)" % roads.size())
	_check(paths.size() == 6, "triangulate: one path segment (%d)" % paths.size())
	var top := -INF
	var right := -INF
	for v: Vector2 in roads:
		top = maxf(top, absf(v.y))
		right = maxf(right, v.x)
	_check(is_equal_approx(top, 2.1) and is_equal_approx(right, 22.1), "triangulate: at least 1.4 px wide (4.2 m at 3 m / px), square caps (half width %.2f, end %.2f)" % [top, right])

	# chunk files in a scratch folder: the window's nine chunks around the origin
	var dir := "user://test_ride_map_chunks"
	DirAccess.make_dir_recursive_absolute(dir)
	var written: PackedStringArray = []
	for cz: int in range(5, 12):
		for cx: int in range(5, 12):
			var x0 := cx * 1000.0 - 8000.0
			var z0 := cz * 1000.0 - 8000.0
			var doc := {"roads": [{"width_m": 7.0, "points": [[x0, 0, z0 + 500.0], [x0 + 500.0, 0, z0 + 500.0], [x0 + 1000.0, 0, z0 + 500.0]]}],
					"paths": [{"width_m": 2.0, "points": [[x0 + 500.0, 0, z0], [x0 + 500.0, 0, z0 + 1000.0]]}]}
			var f := FileAccess.open(dir.path_join("%s.json" % WorldData.stem(cx, cz)), FileAccess.WRITE)
			f.store_string(JSON.stringify(doc))
			f.close()
			written.append(dir.path_join("%s.json" % WorldData.stem(cx, cz)))
	var session := _StreamSession.new()
	session.bike = Node3D.new()
	session.add_child(session.bike)
	var streamer := _FakeStreamer.new()
	var data := _FakeChunkData.new()
	data.dir = dir
	streamer.data = data
	session.streamer = streamer
	session.add_child(streamer)
	root.add_child(session)
	session.bike.position = Vector3(100.0, 0.5, 100.0)
	var map := RideMap.new()
	root.add_child(map)
	_check(map.setup(session, null), "RideMap.setup() on a streamed map")
	_check(map.model.streamed and is_equal_approx(map.model.window.size.x, 3000.0), "streamed window of 3 km")
	var want: Array[Vector2i] = map.model.window_chunks(1000.0, Vector2(-8000, -8000))
	var worst_ms := 0.0
	for i in 400:
		var t0 := Time.get_ticks_usec()
		map._process(0.016)
		worst_ms = maxf(worst_ms, (Time.get_ticks_usec() - t0) / 1000.0)
		if map._chunk_queue.is_empty() and map._jobs.is_empty():
			break
		await process_frame
	var have := 0
	for coord: Vector2i in want:
		var pair: Variant = map._chunk_meshes.get(coord)
		if pair is Array and (pair as Array)[0] is ArrayMesh and (pair as Array)[1] is ArrayMesh:
			have += 1
	_check(want.size() >= 9 and have == want.size(), "every chunk of the window has a road and a path mesh (%d of %d)" % [have, want.size()])
	_check(streamer.polyline_calls == 0, "the chunk files were read on worker threads, not through road_polylines() on the main thread")
	_check(map._chunk_meshes.size() > want.size(), "the ring around the window is prepared ahead (%d chunks cached, window %d)" % [map._chunk_meshes.size(), want.size()])
	print("ride map: worst _process() while the chunks came in %.2f ms" % worst_ms)
	# The window moves one step east: everything it shows is already cached.
	var cached_before := map._chunk_meshes.size()
	session.bike.position = Vector3(600.0, 0.5, 100.0)
	map._sample()
	var moved: Array[Vector2i] = map.model.window_chunks(1000.0, Vector2(-8000, -8000))
	var ready := 0
	for coord: Vector2i in moved:
		if map._chunk_meshes.has(coord):
			ready += 1
	_check(moved != want and ready == moved.size(), "after a window step no chunk of the new window has to be built (%d of %d cached, %d before)" % [ready, moved.size(), cached_before])
	for i in 400:
		map._process(0.016)
		if map._chunk_queue.is_empty() and map._jobs.is_empty():
			break
		await process_frame
	# Without chunk files (a streamer that only hands out polylines) the lines still arrive.
	var session2 := _StreamSession.new()
	session2.bike = Node3D.new()
	session2.add_child(session2.bike)
	var streamer2 := _FakeStreamer.new()
	session2.streamer = streamer2
	session2.add_child(streamer2)
	root.add_child(session2)
	var map2 := RideMap.new()
	root.add_child(map2)
	map2.setup(session2, null)
	for i in 100:
		map2._process(0.016)
	_check(streamer2.polyline_calls > 0 and map2._chunk_meshes.size() >= 9, "fallback: polylines from the streamer (%d calls, %d chunks)" % [streamer2.polyline_calls, map2._chunk_meshes.size()])
	map.queue_free()
	map2.queue_free()
	session.queue_free()
	session2.queue_free()
	await process_frame
	for path: String in written:
		DirAccess.remove_absolute(path)
	DirAccess.remove_absolute(dir)

class_name RideMap
extends CanvasLayer
## Minimap (corner) and big map (M / pause menu "Map") for maps that expose
## road lines. See RideMapModel for the data side.
##
##   var map := RideMap.new()
##   host.add_child(map)
##   if not map.setup(session, living):     # false: this map has no road lines
##       map.queue_free()
##
## Sources, all found by duck typing so the map needs nothing from the maps:
##   roads      a RoadGraph (LivingWorld.data.graph: Tokyo), or a streamer with
##              road_polylines(coord) (Oran Park: streamer.road_polylines)
##   markers    LivingWorld.data.safehouses, session.venues / session.places
##              (Oran Park), HeroSpots.sites() on the streamed map
##   riders     LivingWorld.presenter.view.bikes / far_players + the roster names
##
## Cost: the roads are drawn ONCE into a 1024 x 1024 SubViewport texture
## (again only when the streamed window moves); per frame only a textured quad
## and a handful of marker shapes are drawn, and marker positions are sampled
## at 10 Hz.
##
## Streamed map: one pair of meshes (paths, roads) per 1 km chunk, in world
## coordinates, kept in a small cache. A chunk's file is read, parsed and
## turned into triangles on a WorkerThreadPool thread; the main thread only
## wraps the finished vertex arrays in an ArrayMesh, one chunk per frame. The
## chunks one window step around the current window are prepared ahead, so
## when the window moves everything it shows is already there: the move costs
## one redraw of the texture and no script time.

signal big_toggled(open: bool)

const ACTION := &"toggle_map"
const TEX := 1024
const MINI := HudZones.MINIMAP_SIZE
const COVER_KEY := &"big_map"
const COL_BG := Color(0.05, 0.06, 0.08, 0.80)
const COL_ROAD := Color(0.80, 0.82, 0.86)
const COL_PATH := Color(0.55, 0.62, 0.52)
const COL_EDGE := Color(0.62, 0.66, 0.72)
const MARKER_COLOURS: Array[Color] = [
	Color(1, 1, 1), Color(0.35, 0.85, 1.0), Color(0.30, 0.85, 0.40), Color(0.95, 0.55, 0.10), Color(1.0, 0.84, 0.25), Color(0.75, 0.78, 0.84),
]

var model := RideMapModel.new()
var session: Node
var living: Node
## Metres from the player to the minimap's edge.
var mini_radius := 160.0
var mini_enabled := true
var title := ""

var _viewport: SubViewport
var _road_canvas: Control
var _mini: Control
var _big: Control
var _big_open := false
var _drawn_roads := -1
var _drawn_markers := -1
var _sample_t := 0.0
var _streamer: Node
var _chunk_queue: Array[Vector2i] = []
## Streamed map: coord -> [path mesh or null, road mesh or null] (world x / z).
var _chunk_meshes: Dictionary = {}
var _chunk_lru: Array[Vector2i] = []
var _window_chunks: Array[Vector2i] = []      ## chunks the current window shows
var _jobs: Dictionary = {}                    ## coord -> WorkerThreadPool task id
var _reap: PackedInt64Array = []              ## task ids whose result was taken, not yet collected
var _done_mutex := Mutex.new()
var _done: Array = []                         ## [coord, paths, roads] finished on a worker
var _data_source: Object                      ## streamer.data when it can name chunk files
const CHUNK_CACHE := 48
const MAX_JOBS := 2
const MIN_STEP := 4.0
var _road_meshes: Array[ArrayMesh] = []
var _path_meshes: Array[ArrayMesh] = []
var _meshed := 0                     ## model.roads already in the meshes
var _chunk_m := 1000.0
var _chunk_origin := Vector2(-8000.0, -8000.0)
var _hint: InputPromptBar


func _init() -> void:
	layer = 45
	process_mode = Node.PROCESS_MODE_ALWAYS


## True when the map has road lines to show (else: no map on this scene).
func setup(p_session: Node, p_living: Node = null) -> bool:
	session = p_session
	living = p_living
	var def: Variant = session.get(&"map_def")
	title = str(def.title) if def is MapDef else ""
	var streamer: Variant = session.get(&"streamer")
	if streamer is Node and (streamer as Node).has_method(&"road_polylines"):
		_streamer = streamer
		model.streamed = true
		mini_radius = 260.0
		_chunk_m = WorldData.CHUNK
		_chunk_origin = Vector2(-WorldData.HALF, -WorldData.HALF)
		var data: Variant = _streamer.get(&"data")
		if data is Object and (data as Object).has_method(&"path_of"):
			_data_source = data
		model.follow(_player_xz())
		_queue_chunks()
	else:
		var graph := _graph()
		if graph == null or graph.edge_count() == 0:
			return false
		_fill_from_graph(graph)
	_collect_markers()
	_build()
	_sample()
	return true


func _graph() -> RoadGraph:
	var data: Variant = living.get(&"data") if living != null else null
	return data.graph as RoadGraph if data is SimMapData else null


func _fill_from_graph(graph: RoadGraph) -> void:
	var lines: Array = []
	var widths := PackedFloat32Array()
	var kinds := PackedStringArray()
	for e: int in graph.edge_count():
		var kind := graph.edge_kind(e)
		if kind == RoadGraph.KIND_CROSSING or kind == RoadGraph.KIND_STEPS:
			continue
		lines.append(graph.edge_points(e))
		widths.append(maxf(graph.edge_width(e), 2.0))
		kinds.append("road" if kind == RoadGraph.KIND_ROAD or kind == RoadGraph.KIND_LANEWAY else "path")
	model.set_window(RideMapModel.fit_window(RideMapModel.bounds_of(lines)))
	for i: int in lines.size():
		model.add_polyline(lines[i], widths[i], kinds[i])


# The chunks the window shows, then the ring one window step around it (what
# the next move can bring in). Already cached or in-flight ones are skipped.
func _queue_chunks() -> void:
	_window_chunks = model.window_chunks(_chunk_m, _chunk_origin)
	var ahead := RideMapModel.new()
	ahead.window = model.window.grow(model.stream_step)
	_chunk_queue.clear()
	var later: Array[Vector2i] = []
	for coord: Vector2i in ahead.window_chunks(_chunk_m, _chunk_origin):
		if _chunk_meshes.has(coord) or _jobs.has(coord):
			continue
		if _window_chunks.has(coord):
			_chunk_queue.append(coord)
		else:
			later.append(coord)
	# pop_back() takes from the end: the window's own chunks last in the array
	_chunk_queue = later + _chunk_queue
	_drawn_roads = -1                     # redraw with what is there now


func _chunk_path(coord: Vector2i) -> String:
	if _data_source == null or not WorldData.in_grid(coord.x, coord.y):
		return ""
	return str(_data_source.call(&"path_of", "chunks/%s.json" % WorldData.stem(coord.x, coord.y)))


# Worker thread: file -> triangles. Touches nothing but its arguments.
func _chunk_job(coord: Vector2i, path: String, metres_per_px: float) -> void:
	var lines: Array = []
	if not path.is_empty() and FileAccess.file_exists(path):
		var doc: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if typeof(doc) == TYPE_DICTIONARY:
			for key: String in ["roads", "paths"]:
				for r: Variant in (doc as Dictionary).get(key, []):
					if not (r is Dictionary):
						continue
					var pts := PackedVector2Array()
					for p: Variant in (r as Dictionary).get("points", []):
						if p is Array and (p as Array).size() >= 3:
							pts.append(Vector2(float(p[0]), float(p[2])))
					lines.append([pts, float((r as Dictionary).get("width_m", 3.0)), key == "roads"])
	var tris := triangulate(lines, metres_per_px, MIN_STEP)
	_done_mutex.lock()
	_done.append([coord, tris[0], tris[1]])
	_done_mutex.unlock()


## Road ribbons as triangle lists. `lines`: [[PackedVector2Array (world x / z),
## width m, is_road], ...]; points closer than `min_step` to the last kept one
## are dropped. Returns [paths, roads] (PackedVector2Array each). Pure: safe
## on any thread.
static func triangulate(lines: Array, metres_per_px: float, min_step: float = 0.0) -> Array:
	var verts := [PackedVector2Array(), PackedVector2Array()]       # path, road
	for line: Array in lines:
		var pts: PackedVector2Array = line[0]
		var road: bool = line[2]
		var half := maxf(float(line[1]), (1.4 if road else 1.0) * metres_per_px) * 0.5
		var out: PackedVector2Array = verts[1 if road else 0]
		var n_pts := pts.size()
		if n_pts < 2:
			continue
		var a := pts[0]
		for i: int in range(1, n_pts):
			var b := pts[i]
			var d := b - a
			var len := d.length()
			if len < 0.001 or (len < min_step and i < n_pts - 1):
				continue
			d /= len
			var n := Vector2(-d.y, d.x) * half
			var a2 := a - d * half            # square caps close the joints
			var b2 := b + d * half
			out.append(a2 + n)
			out.append(b2 + n)
			out.append(b2 - n)
			out.append(a2 + n)
			out.append(b2 - n)
			out.append(a2 - n)
			a = b
		verts[1 if road else 0] = out
	return verts


static func _mesh_of(v: PackedVector2Array) -> ArrayMesh:
	if v.is_empty():
		return null
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = v
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _store_chunk(coord: Vector2i, paths: PackedVector2Array, roads: PackedVector2Array) -> void:
	_chunk_meshes[coord] = [_mesh_of(paths), _mesh_of(roads)]
	_chunk_lru.erase(coord)
	_chunk_lru.append(coord)
	var k := 0
	while _chunk_lru.size() > CHUNK_CACHE and k < _chunk_lru.size():
		var old := _chunk_lru[k]
		if _window_chunks.has(old):
			k += 1
			continue
		_chunk_lru.remove_at(k)
		_chunk_meshes.erase(old)
	# A chunk of the window that came late (first load, a teleport): one redraw
	# when the last of them is there, not one per chunk.
	if _window_chunks.has(coord):
		for c: Vector2i in _window_chunks:
			if not _chunk_meshes.has(c):
				return
		model.roads_revision += 1


# One step of the streamed map's road pipeline per frame: start worker jobs,
# take ONE finished chunk and make its meshes.
func _pump_chunks() -> void:
	var metres_per_px := model.window.size.x / float(TEX)
	while not _chunk_queue.is_empty() and _jobs.size() < MAX_JOBS:
		var coord: Vector2i = _chunk_queue.pop_back()
		if _chunk_meshes.has(coord) or _jobs.has(coord):
			continue
		if _data_source != null:
			_jobs[coord] = WorkerThreadPool.add_task(_chunk_job.bind(coord, _chunk_path(coord), metres_per_px), false, "ride map roads")
		else:
			# A streamer that only hands out polylines (no file to read on a worker): on this thread.
			var lines: Array = []
			for line: Variant in _streamer.call(&"road_polylines", coord):
				if line is Dictionary:
					var pts := PackedVector2Array()
					for p: Vector3 in (line.points as PackedVector3Array):
						pts.append(Vector2(p.x, p.z))
					lines.append([pts, float(line.get("width", 3.0)), str(line.get("kind", "road")) == "road"])
			var tris := triangulate(lines, metres_per_px, MIN_STEP)
			_store_chunk(coord, tris[0], tris[1])
			return
	if _jobs.is_empty():
		return
	var item: Array = []
	_done_mutex.lock()
	if not _done.is_empty():
		item = _done.pop_front()
	_done_mutex.unlock()
	if item.is_empty():
		return
	var coord: Vector2i = item[0]
	if _jobs.has(coord):
		_reap.append(_jobs[coord])
		_jobs.erase(coord)
	_store_chunk(coord, item[1], item[2])


# A finished task has to be collected with wait_for_task_completion(); only
# once the pool says it has returned, so the main thread never waits for a
# worker that was descheduled between handing over its result and returning.
func _reap_tasks() -> void:
	for i: int in range(_reap.size() - 1, -1, -1):
		if WorkerThreadPool.is_task_completed(_reap[i]):
			WorkerThreadPool.wait_for_task_completion(_reap[i])
			_reap.remove_at(i)


func _exit_tree() -> void:
	if _big_open:
		HudZones.cover(get_tree(), COVER_KEY, false)      # never leave the next ride's HUD hidden
	for coord: Vector2i in _jobs:
		WorkerThreadPool.wait_for_task_completion(_jobs[coord])
	_jobs.clear()
	for id: int in _reap:
		WorkerThreadPool.wait_for_task_completion(id)
	_reap.clear()


func _collect_markers() -> void:
	var list: Array = []
	var data: Variant = living.get(&"data") if living != null else null
	if data is SimMapData:
		var sd := data as SimMapData
		for i: int in sd.safehouses.size():
			var sh := sd.safehouses[i]
			var name := sd.safehouse_names[i] if i < sd.safehouse_names.size() and not sd.safehouse_names[i].is_empty() else "Safehouse"
			list.append({"kind": RideMapModel.SAFEHOUSE, "pos": Vector2(sh.x, sh.z), "label": name})
	var venue_keys := {}
	var venues: Variant = session.get(&"venues")
	if venues is Dictionary:
		for id: Variant in venues:
			var v: Variant = venues[id]
			if v is Dictionary and (v as Dictionary).get("rect") is Rect2:
				list.append({"kind": RideMapModel.VENUE, "pos": ((v as Dictionary).rect as Rect2).get_center(),
						"label": str(Venues.TITLES.get(StringName(str(id)), str(id).capitalize()))})
				venue_keys[str(id)] = true
	var places: Variant = session.get(&"places")
	if places is Dictionary:
		for key: Variant in places:
			var k := str(key)
			if k in ["pump", "race", "mx"] or venue_keys.has(k) or not (places[key] is Transform3D):
				continue
			var o: Vector3 = (places[key] as Transform3D).origin
			list.append({"kind": RideMapModel.PLACE, "pos": Vector2(o.x, o.z), "label": k.capitalize()})
	if _streamer != null:
		for site: Variant in HeroSpots.sites():
			if site is Dictionary and (site as Dictionary).get("origin") is Array:
				var o: Array = site.origin
				list.append({"kind": RideMapModel.SPOT, "pos": Vector2(float(o[0]), float(o[1])), "label": str(site.get("title", site.get("id", "Spot")))})
	model.set_markers(list)


func _build() -> void:
	_viewport = SubViewport.new()
	_viewport.name = "RoadTexture"
	_viewport.size = Vector2i(TEX, TEX)
	_viewport.transparent_bg = true
	_viewport.disable_3d = true
	_viewport.msaa_2d = Viewport.MSAA_4X          # the road meshes have no antialiased edges of their own
	_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED
	add_child(_viewport)
	_road_canvas = Control.new()
	_road_canvas.size = Vector2(TEX, TEX)
	_road_canvas.draw.connect(_draw_roads)
	_viewport.add_child(_road_canvas)

	_mini = Control.new()
	_mini.name = "Mini"
	_mini.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	_mini.offset_left = -(MINI + HudZones.MINIMAP_RIGHT)
	_mini.offset_right = -HudZones.MINIMAP_RIGHT
	_mini.offset_top = -(MINI + HudZones.MINIMAP_BOTTOM)
	_mini.offset_bottom = -HudZones.MINIMAP_BOTTOM
	_mini.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_mini.clip_contents = true
	_mini.draw.connect(_draw_mini)
	add_child(_mini)
	HudZones.register(_mini)

	_big = Control.new()
	_big.name = "Big"
	_big.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_big.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_big.visible = false
	_big.draw.connect(_draw_big)
	add_child(_big)
	_hint = InputPromptBar.new()
	_hint.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_hint.offset_top = -64
	_hint.offset_bottom = -30
	_hint.offset_left = -200
	_hint.offset_right = 200
	_hint.alignment = BoxContainer.ALIGNMENT_CENTER
	_big.add_child(_hint)
	_hint.set_prompts([[ACTION, "Close the map"]])
	_mini.visible = mini_enabled


# -------------------------------------------------------------- state -----

func is_big_open() -> bool:
	return _big_open


func set_big_open(on: bool) -> void:
	if on == _big_open or _big == null:
		return
	_big_open = on
	_big.visible = on
	_mini.visible = mini_enabled and not on
	HudZones.cover(get_tree(), COVER_KEY, on)      # the full-screen map replaces the ride HUD
	_sample()
	_big.queue_redraw()
	big_toggled.emit(on)


func toggle_big() -> void:
	set_big_open(not _big_open)


func set_mini_enabled(on: bool) -> void:
	mini_enabled = on
	if _mini != null:
		_mini.visible = on and not _big_open


func _input(event: InputEvent) -> void:
	if not _big_open or not event.is_pressed() or event.is_echo():
		return
	# The big map is up: Esc / B / Start close it instead of opening the pause menu.
	if event.is_action(&"pause") or event.is_action(&"ui_cancel") or (event is InputEventJoypadButton and event.button_index == JOY_BUTTON_B):
		get_viewport().set_input_as_handled()
		set_big_open(false)


func _unhandled_input(event: InputEvent) -> void:
	if _big == null or not InputMap.has_action(ACTION) or not event.is_action_pressed(ACTION):
		return
	if not _big_open:
		var mouse := MouseCapture.instance()
		if get_tree().paused or (mouse != null and mouse.menu_open()):
			return                                  # a menu has the keys
	get_viewport().set_input_as_handled()
	toggle_big()


func _process(delta: float) -> void:
	if _viewport == null:
		return
	if _streamer != null and is_instance_valid(_streamer) and (not _chunk_queue.is_empty() or not _jobs.is_empty()):
		_pump_chunks()
	if not _reap.is_empty():
		_reap_tasks()
	_sample_t -= delta
	if _sample_t <= 0.0:
		_sample_t = 0.1
		_sample()
	# Streamed: redraw when the window moved (with what is cached: normally all of
	# it) and once more per chunk of the window that arrives late.
	if _drawn_roads != model.roads_revision:
		_drawn_roads = model.roads_revision
		_road_canvas.queue_redraw()
		_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
		_drawn_markers = -1
	if _drawn_markers != model.markers_revision:
		_drawn_markers = model.markers_revision
		if _mini.visible:
			_mini.queue_redraw()
		if _big_open:
			_big.queue_redraw()


func _player_xz() -> Vector2:
	var bike: Variant = session.get(&"bike") if session != null else null
	if bike is Node3D and is_instance_valid(bike) and (bike as Node3D).is_inside_tree():
		var p := (bike as Node3D).global_position
		return Vector2(p.x, p.z)
	return model.player


## Reads the player and the other riders (10 Hz).
func _sample() -> void:
	var bike: Variant = session.get(&"bike") if session != null and is_instance_valid(session) else null
	if bike is Node3D and (bike as Node3D).is_inside_tree():
		var xf := (bike as Node3D).global_transform
		model.set_player(Vector2(xf.origin.x, xf.origin.z), RideMapModel.heading_of(-xf.basis.z))
	if model.follow(model.player):
		_queue_chunks()
	model.set_riders(rider_positions(living), rider_names(living))


## Other riders from a LivingWorld: { id: Vector2(x, z) }. Near riders come
## from their proxies, far ones from the server's radar blips.
static func rider_positions(p_living: Node) -> Dictionary:
	var out := {}
	if p_living == null or not is_instance_valid(p_living) or not p_living.has_method(&"is_online") or not bool(p_living.call(&"is_online")):
		return out
	var presenter: Variant = p_living.get(&"presenter")
	var view: Variant = presenter.get(&"view") if presenter is Node else null
	if not (view is Node):
		return out
	var far: Variant = view.get(&"far_players")
	if far is Dictionary:
		for id: Variant in far:
			var e: Variant = far[id]
			if e is Dictionary and (e as Dictionary).get("pos") is Vector3:
				out[id] = Vector2(e.pos.x, e.pos.z)
	var bikes: Variant = view.get(&"bikes")
	if bikes is Dictionary:
		for id: Variant in bikes:
			var proxy: Variant = bikes[id]
			if proxy is Node3D and is_instance_valid(proxy) and (proxy as Node3D).is_inside_tree():
				var p := (proxy as Node3D).global_position
				out[id] = Vector2(p.x, p.z)
	return out


static func rider_names(p_living: Node) -> Dictionary:
	var out := {}
	var client: Variant = p_living.get(&"client") if p_living != null and is_instance_valid(p_living) else null
	var roster: Variant = client.get(&"roster") if client is Node else null
	if roster is Dictionary:
		for id: Variant in roster:
			if roster[id] is Dictionary:
				out[id] = str((roster[id] as Dictionary).get("name", "Rider"))
	return out


# --------------------------------------------------------------- draw -----

# The roads are drawn as a few meshes, not as one draw_polyline per road: a
# polyline is a polygon to the canvas renderer and polygons are never batched,
# so a town window was 5,400 draw calls and a 35 - 45 ms frame every time the
# streamed window moved (docs/PERFORMANCE.md). The meshes are built from the
# roads added since the last call (one chunk per frame on a streamed map), in
# world coordinates; the draw only sets the window transform.
func _mesh_new_roads() -> void:
	if model.roads.size() < _meshed:
		_meshed = 0                       # the window moved: the model dropped its roads
		_road_meshes.clear()
		_path_meshes.clear()
	if model.roads.size() == _meshed:
		return
	var lines: Array = []
	for k: int in range(_meshed, model.roads.size()):
		var r: Dictionary = model.roads[k]
		lines.append([r.points, float(r.width), str(r.kind) == "road"])
	var verts := triangulate(lines, model.window.size.x / float(TEX))
	_meshed = model.roads.size()
	for which: int in 2:
		var mesh := _mesh_of(verts[which])
		if mesh != null:
			(_road_meshes if which == 1 else _path_meshes).append(mesh)


func _draw_roads() -> void:
	var c := _road_canvas
	var scale := float(TEX) / model.window.size.x
	c.draw_set_transform(-model.window.position * scale, 0.0, Vector2(scale, scale))
	# Paths first, roads over them.
	if _streamer != null:
		for which: int in 2:
			for coord: Vector2i in _window_chunks:
				var pair: Variant = _chunk_meshes.get(coord)
				if pair is Array and (pair as Array)[which] != null:
					c.draw_mesh((pair as Array)[which], null, Transform2D.IDENTITY, COL_PATH if which == 0 else COL_ROAD)
		c.draw_set_transform(Vector2.ZERO, 0.0, Vector2.ONE)
		return
	_mesh_new_roads()
	for mesh: ArrayMesh in _path_meshes:
		c.draw_mesh(mesh, null, Transform2D.IDENTITY, COL_PATH)
	for mesh: ArrayMesh in _road_meshes:
		c.draw_mesh(mesh, null, Transform2D.IDENTITY, COL_ROAD)
	c.draw_set_transform(Vector2.ZERO, 0.0, Vector2.ONE)


func _draw_mini() -> void:
	var c := _mini
	var side := c.size.x
	c.draw_rect(Rect2(Vector2.ZERO, c.size), COL_BG)
	var view := model.mini_view(mini_radius)
	if _viewport != null:
		var unit := Rect2(model.to_unit(view.position), view.size / model.window.size)
		c.draw_texture_rect_region(_viewport.get_texture(), Rect2(Vector2.ZERO, c.size),
				Rect2(unit.position * TEX, unit.size * TEX), Color(1, 1, 1, 0.9))
	_draw_markers(c, view, side, true, false)
	c.draw_rect(Rect2(Vector2.ZERO, c.size), COL_EDGE, false, 2.0)
	var font := c.get_theme_default_font()
	c.draw_string(font, Vector2(side - 18.0, 18.0), "N", HORIZONTAL_ALIGNMENT_LEFT, -1, 14, COL_EDGE)


func _draw_big() -> void:
	var c := _big
	c.draw_rect(Rect2(Vector2.ZERO, c.size), Color(0.02, 0.03, 0.04, 0.72))
	var side := minf(c.size.y - 190.0, c.size.x - 520.0)
	var origin := Vector2((c.size.x - side) * 0.5, 100.0)
	var font := c.get_theme_default_font()
	c.draw_string(font, Vector2(origin.x, 70.0), ("MAP   " + title).strip_edges().to_upper(), HORIZONTAL_ALIGNMENT_LEFT, -1, 34, Color(0.93, 0.94, 0.96))
	c.draw_rect(Rect2(origin, Vector2(side, side)), COL_BG)
	if _viewport != null:
		c.draw_texture_rect(_viewport.get_texture(), Rect2(origin, Vector2(side, side)), false)
	c.draw_set_transform(origin)
	_draw_markers(c, model.window, side, false, true)
	c.draw_set_transform(Vector2.ZERO)
	c.draw_rect(Rect2(origin, Vector2(side, side)), COL_EDGE, false, 2.0)
	c.draw_string(font, origin + Vector2(side - 26.0, 28.0), "N", HORIZONTAL_ALIGNMENT_LEFT, -1, 22, COL_EDGE)
	# Scale bar and legend.
	var bar_m := _nice_length(model.window.size.x * 0.2)
	var bar_px := bar_m / model.window.size.x * side
	var b0 := origin + Vector2(16.0, side - 20.0)
	c.draw_line(b0, b0 + Vector2(bar_px, 0.0), Color(1, 1, 1), 3.0)
	c.draw_string(font, b0 + Vector2(0.0, -8.0), "%d m" % int(bar_m) if bar_m < 1000.0 else "%.1f km" % (bar_m / 1000.0), HORIZONTAL_ALIGNMENT_LEFT, -1, 18, Color(1, 1, 1))
	var lx := origin.x + side + 28.0
	var ly := origin.y + 24.0
	var seen := {}
	for m: Dictionary in model.markers:
		seen[int(m.kind)] = true
	if not model.riders.is_empty():
		seen[RideMapModel.RIDER] = true
	for kind: int in [RideMapModel.PLAYER, RideMapModel.RIDER, RideMapModel.SAFEHOUSE, RideMapModel.VENUE, RideMapModel.SPOT, RideMapModel.PLACE]:
		if kind != RideMapModel.PLAYER and not seen.has(kind):
			continue
		_draw_marker(c, kind, Vector2(lx + 10.0, ly - 7.0), 1.2, 0.0)
		c.draw_string(font, Vector2(lx + 30.0, ly), RideMapModel.KIND_NAMES[kind], HORIZONTAL_ALIGNMENT_LEFT, -1, 20, Color(0.90, 0.92, 0.95))
		ly += 34.0
	if model.streamed:
		ly += 10.0
		c.draw_string(font, Vector2(lx, ly), "Showing %.0f km around you" % (model.window.size.x / 1000.0), HORIZONTAL_ALIGNMENT_LEFT, -1, 18, COL_EDGE)


func _draw_markers(c: Control, view: Rect2, side: float, pin_edges: bool, labels: bool) -> void:
	var font := c.get_theme_default_font()
	var list := model.draw_list(view, side, pin_edges)
	for m: Dictionary in list:
		_draw_marker(c, int(m.kind), m.pos, 1.3 if labels else 1.0, model.player_heading, bool(m.edge))
	if not labels:
		return
	# Names: riders first, then safehouses, venues, grind spots, places; a name
	# that would cover one already drawn is left out (the symbol stays).
	var taken: Array[Rect2] = []
	for kind: int in [RideMapModel.RIDER, RideMapModel.SAFEHOUSE, RideMapModel.VENUE, RideMapModel.SPOT, RideMapModel.PLACE]:
		for m: Dictionary in list:
			if int(m.kind) != kind or str(m.label).is_empty():
				continue
			var text := str(m.label)
			var w := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, 16).x
			var at: Vector2 = m.pos + Vector2(12.0, 5.0)
			if at.x + w > side - 4.0:
				at.x = m.pos.x - 12.0 - w
			var box := Rect2(at.x - 3.0, at.y - 15.0, w + 6.0, 20.0)
			var clear := true
			for other: Rect2 in taken:
				if other.intersects(box):
					clear = false
					break
			if not clear:
				continue
			taken.append(box)
			c.draw_string_outline(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, 16, 4, Color(0, 0, 0, 0.85))
			c.draw_string(font, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, 16, MARKER_COLOURS[kind])


func _draw_marker(c: Control, kind: int, at: Vector2, scale: float, heading: float, faded := false) -> void:
	var col := MARKER_COLOURS[kind]
	if faded:
		col.a = 0.7
	var black := Color(0, 0, 0, 0.9)
	match kind:
		RideMapModel.PLAYER:
			var pts := PackedVector2Array([Vector2(0, -10), Vector2(7, 8), Vector2(0, 4), Vector2(-7, 8)])
			var outline := PackedVector2Array()
			for i: int in pts.size():
				pts[i] = at + (pts[i] * scale).rotated(heading)
				outline.append(pts[i])
			outline.append(pts[0])
			c.draw_colored_polygon(pts, col)
			c.draw_polyline(outline, black, 1.5, true)
		RideMapModel.RIDER:
			c.draw_circle(at, 5.5 * scale, black)
			c.draw_circle(at, 4.0 * scale, col)
		RideMapModel.SAFEHOUSE:
			var s := 6.0 * scale
			c.draw_rect(Rect2(at - Vector2(s, s) - Vector2(1.5, 1.5), Vector2(s, s) * 2.0 + Vector2(3, 3)), black)
			c.draw_rect(Rect2(at - Vector2(s, s), Vector2(s, s) * 2.0), col)
			c.draw_rect(Rect2(at - Vector2(s * 0.35, 0.0), Vector2(s * 0.7, s)), black)      # a door
		RideMapModel.VENUE:
			var d := 8.0 * scale
			var pts := PackedVector2Array([at + Vector2(0, -d), at + Vector2(d, 0), at + Vector2(0, d), at + Vector2(-d, 0)])
			c.draw_colored_polygon(pts, col)
			pts.append(pts[0])
			c.draw_polyline(pts, black, 1.5, true)
		RideMapModel.SPOT:
			var t := 7.0 * scale
			var pts := PackedVector2Array([at + Vector2(0, -t), at + Vector2(t, t * 0.8), at + Vector2(-t, t * 0.8)])
			c.draw_colored_polygon(pts, col)
			pts.append(pts[0])
			c.draw_polyline(pts, black, 1.5, true)
		_:
			c.draw_circle(at, 4.0 * scale, black)
			c.draw_circle(at, 2.8 * scale, col)


static func _nice_length(metres: float) -> float:
	var best := 50.0
	for v: float in [50.0, 100.0, 200.0, 250.0, 500.0, 1000.0, 2000.0, 5000.0]:
		if v <= metres:
			best = v
	return best

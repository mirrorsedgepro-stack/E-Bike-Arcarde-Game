class_name OranParkMap
extends MapSession
## Oran Park, NSW at 1:1 (16 km x 16 km) as a playable map: the chunk streamer
## with terrain around the bike, and the three venues embedded on graded pads.
##
##   godot --path game res://maps/map_launcher.tscn -- --map=oran_park
##   ... -- --map=oran_park --skyline=2 --terrain=builtin --place=race
##
## Data: tools/install_oran_park.sh [--link], then `godot --headless --path game
## --import` (docs/ORAN_PARK.md, docs/WORLD_STREAMING.md). Without the data the
## scene still loads: a flat asphalt pad and an on-screen note.
##
## Debug quick travel (debug builds): F5 town centre, F6 pump track, F7 race
## circuit, F8 MX track; `teleport_to(&"race")` from code.
##
## Minimap hook: `streamer.road_polylines(chunk)` per loaded chunk
## (`streamer.chunk_loaded` / `chunk_unloaded` signals say when).

signal venue_entered(id: StringName)
signal venue_left(id: StringName)

## Venue sites, re-evaluated with the real venue bounds (docs/WORLD_STREAMING.md
## section 7). `origin` = venue origin x / z, `yaw` in degrees, `margin` = pad
## blend width, `lift` = venue floor above the pad level.
const VENUE_SITES := {
	&"pump_track": {"origin": Vector2(48.0, 152.0), "yaw": 0.0, "margin": 12.0, "lift": 0.15, "key": &"pump"},
	&"race_circuit": {"origin": Vector2(572.0, -4292.0), "yaw": 90.0, "margin": 60.0, "lift": 0.03, "key": &"race"},
	&"mx_track": {"origin": Vector2(-4036.0, 820.0), "yaw": 90.0, "margin": 30.0, "lift": 0.03, "key": &"mx"},
}
## Quick-travel spots besides the town spawn and the venues (teleport_to):
## the densest housing estate (1,125 houses in the square kilometre) and the
## biggest group of warehouses of the map.
const DISTRICTS := {
	&"residential": Vector3(491.0, 0.0, 6432.0),
	&"industrial": Vector3(1483.0, 0.0, 4430.0),
}

## Venue bounds in venue space (min x, min z, size x, size z): must match what
## the builders report (checked after the build; a mismatch is logged).
const VENUE_BOUNDS := {
	&"pump_track": Rect2(-38.0, -19.5, 76.0, 40.0),
	&"race_circuit": Rect2(-385.0, -300.0, 790.0, 540.0),
	&"mx_track": Rect2(-176.0, -160.0, 357.0, 312.0),
}
## [skyline radius, building LOD0 distance, terrain detail scale, shadow distance] per Quality preset.
## Row 3 is MINI_PC_LOW (appended: preset values are stable). Building shadows and the
## texture limit of the ladder are read by the streamer itself (settings/quality.gd).
const QUALITY_TABLE := [[2, 220.0, 0.8, 80.0], [3, 300.0, 1.0, 110.0], [3, 400.0, 1.3, 150.0], [2, 150.0, 0.6, 50.0]]

@export var environment_preset := "day"
## Map data directory; empty = WorldData.DEFAULT_MAP_DIR (res://assets/map_data).
@export var map_dir := ""
## -1 = from the Quality autoload, else 0 (mini PC) / 1 (balanced) / 2 (high).
@export var quality_override := -1
## -1 = from the quality table, else the skyline radius in chunks (2 = 5 x 5, 3 = 7 x 7, 0 = off).
@export var skyline_radius := -1
@export var terrain_backend := "auto"
@export var embed_venues := true
@export var debug_keys := true
## Draw a frame per progress step while the spawn block loads.
@export var show_loading_screen := true
## Where to start: &"town", &"pump", &"race", &"mx".
@export var start_place: StringName = &"town"

var data: WorldData
var streamer: ChunkStreamer
var graph: WorldRoadGraph
## id -> {info: VenueInfo, pad: WorldPad, rect: Rect2, transform: Transform3D}
var venues := {}
## Quick-travel points: place -> ground transform (origin on the ground, -Z = forward).
var places := {}
var active_venue: StringName = &""
var venue_timer: VenueTimer
var venue_hud: VenueHud
## Numbers for tests and the report.
var build_stats := {}
var fall_rescues := 0
## Lane edge (WorldRoadGraph index) the town spawn stands on, -1 = none.
var spawn_edge := -1

var _spawn_ground := Transform3D.IDENTITY
var _venue_layer: CanvasLayer
var _loading_layer: CanvasLayer
var _loading_bar: ProgressBar
var _installed := false
var _sun: DirectionalLight3D


func _build_world() -> void:
	var t0 := Time.get_ticks_msec()
	kill_height = -1000.0                     # the map has its own fall-through rescue
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--skyline="):
			skyline_radius = int(arg.trim_prefix("--skyline="))
		elif arg.begins_with("--place="):
			start_place = StringName(arg.trim_prefix("--place="))
		elif arg.begins_with("--terrain="):
			terrain_backend = arg.trim_prefix("--terrain=")
	data = WorldData.new()
	_installed = data.open(map_dir)
	if not _installed:
		asset_note = "Oran Park map data is not installed (tools/install_oran_park.sh --link, then godot --headless --path game --import). Showing an empty pad."
		build_environment(environment_preset)
		_build_fallback()
		build_stats = {"mode": "fallback"}
		return
	var q := _quality_row()
	build_environment(environment_preset, 0.00030, float(q[3]))
	_tune_environment()

	graph = WorldRoadGraph.new()
	if not graph.load_bin(data.path_of("road_graph.bin")):
		graph = null
		asset_note = "road_graph.bin is missing: spawning at the map origin."
	places[&"town"] = _town_spawn()
	for key: StringName in DISTRICTS:
		var lane := lane_near(DISTRICTS[key])
		if lane != Transform3D.IDENTITY:
			places[key] = lane

	if embed_venues:
		_plan_venues()
	HeroSpots.plan(data)                       # graded pads of the curated grind zones

	streamer = ChunkStreamer.new()
	streamer.name = "Streamer"
	streamer.data = data
	streamer.terrain_backend = terrain_backend
	streamer.skyline_radius = skyline_radius if skyline_radius >= 0 else int(q[0])
	streamer.lod0_end = float(q[1])
	world.add_child(streamer)
	streamer.terrain.set_detail_scale(float(q[2]))
	if WorldMaterials.fallback_slots.size() > 0:
		asset_note = "Oran Park textures are not imported (%d material slots use flat colours)." % WorldMaterials.fallback_slots.size()

	var t1 := Time.get_ticks_msec()
	if embed_venues:
		_build_venues()
	HeroSpots.place_all(world, places)
	ChunkRailLoader.install(world, streamer, data.map_dir)   # OSM rails follow chunk_loaded / chunk_unloaded
	ChunkDressingLoader.install(world, streamer, data.map_dir)   # trees, lights, signs, fences (optional sidecar)
	ChunkDressingLawn.soften(world)                              # venue lawns fade into the dry terrain
	var t2 := Time.get_ticks_msec()
	_build_bounds()
	if not places.has(start_place):
		start_place = &"town"
	_spawn_ground = places[start_place]
	_show_loading(true)
	var load_ms := streamer.load_around_blocking(_spawn_ground.origin, _on_load_progress)
	_show_loading(false)
	build_stats = {
		"mode": "streamed", "terrain": streamer.terrain.backend_name(), "skyline_radius": streamer.skyline_radius,
		"setup_ms": t1 - t0, "venues_ms": t2 - t1, "spawn_load_ms": load_ms, "build_ms": Time.get_ticks_msec() - t0,
		"low_res_fallback": data.low_res_fallback,
	}


func _pick_spawn() -> Transform3D:
	return _spawn_ground


func _assemble_player() -> void:
	super._assemble_player()
	if bike == null or streamer == null:
		return
	streamer.target = bike
	# The bike caches the surface of every collider it has touched by instance
	# id; streamed colliders come and go, so the cache is emptied with them.
	streamer.chunk_unloaded.connect(func(_coord: Vector2i) -> void:
		if bike != null and bike.has_method(&"clear_surface_cache"):
			bike.clear_surface_cache())
	chase_camera.far = 9000.0
	_venue_layer = CanvasLayer.new()
	_venue_layer.name = "VenueLayer"
	add_child(_venue_layer)


# ----------------------------------------------------------------- quality ---

func _quality_row() -> Array:
	var preset := quality_override
	if preset < 0:
		var q := get_node_or_null(^"/root/Quality")
		preset = int(q.get(&"current")) if q != null else 0
	return QUALITY_TABLE[clampi(preset, 0, QUALITY_TABLE.size() - 1)]


## Hook for the Quality autoload: call after Quality.apply(preset).
func apply_quality(preset: int) -> void:
	quality_override = preset
	var q := _quality_row()
	if streamer != null:
		streamer.apply_quality(skyline_radius if skyline_radius >= 0 else int(q[0]), float(q[1]), float(q[2]))
	if _sun != null:
		_sun.directional_shadow_max_distance = float(q[3])
	ChunkDressingLoader.set_quality_index(preset)      # trees, lights, signs: density and ranges


func _tune_environment() -> void:
	# The view reaches 3 km of skyline: thin fog, aerial perspective, a far camera.
	var world_env := world.get_node_or_null(^"Environment") as WorldEnvironment
	if world_env != null:
		var env := world_env.environment
		env.fog_density = 0.00030
		env.fog_aerial_perspective = 0.55
		env.fog_sky_affect = 0.15
		env.fog_sun_scatter = 0.08
		env.ambient_light_energy = 1.0
	_sun = world.get_node_or_null(^"Sun") as DirectionalLight3D
	if _sun != null:
		_sun.directional_shadow_split_1 = 0.22
		_sun.directional_shadow_fade_start = 0.85
		_sun.shadow_normal_bias = 1.5


# ------------------------------------------------------------------ spawns ---

## Ground transform on the car lane nearest to `pos` (-Z along the lane), or
## IDENTITY when there is no lane within 400 m.
func lane_near(pos: Vector3) -> Transform3D:
	if graph == null:
		return Transform3D.IDENTITY
	var e := graph.nearest_edge(pos, WorldRoadGraph.FLAG_CAR_OK, 400.0)
	return graph.lane_transform(e, 0.5) if e >= 0 else Transform3D.IDENTITY


## A car lane close to the town-centre origin: mid-block, not in a roundabout,
## on the left side of its street (lane centre lines are already offset).
func _town_spawn() -> Transform3D:
	if graph != null:
		var best := -1
		var best_score := 1.0e12
		var skip := WorldRoadGraph.FLAG_JUNCTION | WorldRoadGraph.FLAG_BRIDGE | WorldRoadGraph.FLAG_TUNNEL | WorldRoadGraph.FLAG_LINK
		for e in graph.edge_count:
			if graph.edge_length[e] < 45.0 or not graph.is_car(e) or graph.in_roundabout(e):
				continue
			if (graph.edge_flags[e] & skip) != 0 or graph.edge_info[e * 4 + 2] != 0:
				continue                     # mid-block kerbside lanes only
			var a := graph.edge_start(e)
			var d := a.x * a.x + a.z * a.z
			if d < best_score:
				best_score = d
				best = e
		if best >= 0:
			spawn_edge = best
			return graph.lane_transform(best, 0.35)
	var h := data.natural_height(0.0, 0.0)
	return Transform3D(Basis.IDENTITY, Vector3(0.0, h if not is_nan(h) else 0.0, 0.0))


# ------------------------------------------------------------------ venues ---

static func venue_transform(id: StringName, y: float) -> Transform3D:
	var site: Dictionary = VENUE_SITES[id]
	var o: Vector2 = site["origin"]
	return Transform3D(Basis(Vector3.UP, deg_to_rad(float(site["yaw"]))), Vector3(o.x, y, o.y))


## Footprint of a venue in global x / z.
static func venue_rect(id: StringName) -> Rect2:
	var xf := venue_transform(id, 0.0)
	var b: Rect2 = VENUE_BOUNDS[id]
	var out := Rect2()
	var first := true
	for corner: Vector2 in [b.position, Vector2(b.end.x, b.position.y), b.end, Vector2(b.position.x, b.end.y)]:
		var p := xf * Vector3(corner.x, 0.0, corner.y)
		if first:
			out = Rect2(p.x, p.z, 0.0, 0.0)
			first = false
		else:
			out = out.expand(Vector2(p.x, p.z))
	return out


## The pads the venues need, from the map data alone (the headless server
## applies the same list: WorldCollision.set_pads(OranParkMap.venue_pads(data))).
static func venue_pads(world_data: WorldData) -> Array[WorldPad]:
	var out: Array[WorldPad] = []
	for id: StringName in VENUE_SITES:
		var rect := venue_rect(id)
		# Pad level = mean natural height under the footprint (balanced cut and fill).
		var sum := 0.0
		var n := 0
		var step := maxf(4.0, maxf(rect.size.x, rect.size.y) / 48.0)
		var z := rect.position.y
		while z <= rect.end.y:
			var x := rect.position.x
			while x <= rect.end.x:
				var h := world_data.natural_height(x, z)
				if not is_nan(h):
					sum += h
					n += 1
				x += step
			z += step
		if n == 0:
			continue
		var pad := WorldPad.make(id, rect, snappedf(sum / n, 0.01), float(VENUE_SITES[id]["margin"]))
		out.append(pad)
	return out


func _plan_venues() -> void:
	for pad in venue_pads(data):
		data.add_pad(pad)
		venues[pad.id] = {"pad": pad, "rect": pad.rect}


func _build_venues() -> void:
	for id: StringName in venues:
		var v: Dictionary = venues[id]
		var pad: WorldPad = v["pad"]
		var site: Dictionary = VENUE_SITES[id]
		var builder := Venues.create(id)
		if builder == null:
			continue
		var xf := venue_transform(id, pad.y + float(site["lift"]))
		var info := builder.build(world, xf)
		v["info"] = info
		v["transform"] = xf
		var b := info.bounds
		var built := Rect2(b.position.x, b.position.z, b.size.x, b.size.z)
		if not pad.rect.grow(1.0).encloses(built):
			push_warning("OranParkMap: venue %s bounds %s exceed its pad %s (update VENUE_BOUNDS)" % [id, built, pad.rect])
		places[site["key"]] = info.layout().spawn
		_build_access_road(id, pad)


## A short gravel track from the nearest street to the venue's pad.
func _build_access_road(id: StringName, pad: WorldPad) -> void:
	if graph == null:
		return
	var centre := pad.rect.get_center()
	var e := graph.nearest_edge(Vector3(centre.x, 0.0, centre.y), WorldRoadGraph.FLAG_CAR_OK, 900.0)
	if e < 0:
		return
	var best := Vector3.ZERO
	var best_d := 1.0e12
	for p in graph.edge_points(e):
		var q := Vector2(clampf(p.x, pad.rect.position.x, pad.rect.end.x), clampf(p.z, pad.rect.position.y, pad.rect.end.y))
		var d := q.distance_squared_to(Vector2(p.x, p.z))
		if d < best_d:
			best_d = d
			best = p
	var gate := Vector2(clampf(best.x, pad.rect.position.x, pad.rect.end.x), clampf(best.z, pad.rect.position.y, pad.rect.end.y))
	var from := Vector2(best.x, best.z)
	var length := from.distance_to(gate)
	if length < 6.0 or length > 900.0:
		return
	var dir := (gate - from) / length
	gate += dir * 6.0                                   # run a little onto the pad
	length += 6.0
	var side := Vector2(-dir.y, dir.x) * 2.5
	var steps := int(ceil(length / 4.0))
	var verts := PackedVector3Array()
	var uvs := PackedVector2Array()
	for i in steps + 1:
		var c := from.lerp(gate, float(i) / steps)
		for s: float in [-1.0, 1.0]:
			var p := c + side * s
			var h := data.ground_height(p.x, p.y)
			verts.append(Vector3(p.x, (h if not is_nan(h) else best.y) + 0.10, p.y))
			uvs.append(Vector2(s * 0.5 + 0.5, float(i) * 4.0 / 5.0))
	var idx := PackedInt32Array()
	var faces := PackedVector3Array()
	for i in steps:
		var a := i * 2
		for k: int in [a, a + 2, a + 1, a + 1, a + 2, a + 3]:
			idx.append(k)
			faces.append(verts[k])
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in verts.size():
		st.set_uv(uvs[i])
		st.add_vertex(verts[i])
	for k in idx:
		st.add_index(k)
	st.generate_normals()
	var mat := StandardMaterial3D.new()
	var tex_path := "res://assets/textures/oran_park/op_gravel_trail/op_gravel_trail_albedo.png"
	if ResourceLoader.exists(tex_path):
		mat.albedo_texture = load(tex_path)
	else:
		mat.albedo_color = Color(0.5, 0.48, 0.44)
	mat.roughness = 1.0
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	var mi := MeshInstance3D.new()
	mi.name = "Access_%s" % id
	mi.mesh = st.commit()
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	world.add_child(mi)
	var body := new_static_body("AccessBody_%s" % id, EBikeBody3D.SURFACE_GRAVEL if ClassDB.class_exists(&"EBikeBody3D") else 5)
	add_trimesh_shape(body, faces)
	(venues[id] as Dictionary)["access"] = {"from": best, "to": Vector3(gate.x, pad.y, gate.y), "length": length}


func _update_active_venue() -> void:
	var p := bike.global_position
	var inside: StringName = &""
	for id: StringName in venues:
		var v: Dictionary = venues[id]
		if not v.has("info"):
			continue
		var grow := 6.0 if id != active_venue else 14.0       # hysteresis at the fence
		if (v["rect"] as Rect2).grow(grow).has_point(Vector2(p.x, p.z)):
			inside = id
			break
	if inside == active_venue:
		return
	if active_venue != &"":
		if is_instance_valid(venue_timer):
			venue_timer.queue_free()
		if is_instance_valid(venue_hud):
			venue_hud.queue_free()
		venue_timer = null
		venue_hud = null
		venue_left.emit(active_venue)
	active_venue = inside
	if inside == &"":
		return
	var info: VenueInfo = venues[inside]["info"]
	venue_timer = VenueTimer.new()
	venue_timer.name = "VenueTimer"
	venue_timer.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(venue_timer)
	venue_timer.bike = bike
	venue_timer.setup(info, info.default_layout)
	venue_hud = VenueHud.new()
	venue_hud.name = "VenueHud"
	_venue_layer.add_child(venue_hud)
	venue_hud.set_timer(venue_timer)
	venue_entered.emit(inside)


# ------------------------------------------------------------ quick travel ---

## Loads the block around a place and puts the bike there. Places: &"town",
## &"pump", &"race", &"mx", &"residential", &"industrial" (see `places`).
func teleport_to(place: StringName) -> bool:
	if not places.has(place) or streamer == null or bike == null:
		return false
	teleport_ground(places[place])
	return true


## `ground`: origin on the ground, -Z = riding direction.
func teleport_ground(ground: Transform3D) -> void:
	_show_loading(true)
	streamer.load_around_blocking(ground.origin, _on_load_progress)
	_show_loading(false)
	_spawn_ground = ground
	spawn_transform = _spawn_on_ground(ground)
	reset_bike(spawn_transform)


func _unhandled_input(event: InputEvent) -> void:
	if debug_keys and OS.is_debug_build() and event is InputEventKey and event.pressed and not event.echo and bike != null:
		match (event as InputEventKey).keycode:
			KEY_F5:
				teleport_to(&"town")
				return
			KEY_F6:
				teleport_to(&"pump")
				return
			KEY_F7:
				teleport_to(&"race")
				return
			KEY_F8:
				teleport_to(&"mx")
				return
			KEY_F9:
				teleport_to(&"residential")
				return
			KEY_F10:
				teleport_to(&"industrial")
				return
	super._unhandled_input(event)


func _physics_process(delta: float) -> void:
	super._physics_process(delta)
	if bike == null or streamer == null:
		return
	_update_active_venue()
	# Fall-through rescue: never let the bike sink below the terrain.
	var p := bike.global_position
	var h := streamer.height_at(p.x, p.z)
	if is_nan(h):
		if not streamer.is_ground_ready(p) and WorldData.in_grid(WorldData.chunk_of(p.x, p.z).x, WorldData.chunk_of(p.x, p.z).y):
			# Outran the streamer (teleport by another system, extreme speed): finish the block now.
			streamer.load_around_blocking(p)
	elif p.y < h - 4.0:
		fall_rescues += 1
		var heading := -bike.global_transform.basis.z
		heading.y = 0.0
		heading = heading.normalized() if heading.length_squared() > 0.01 else Vector3.FORWARD
		reset_bike(_spawn_on_ground(Transform3D(Basis.looking_at(heading, Vector3.UP), Vector3(p.x, h + 0.2, p.z))))


# ---------------------------------------------------------------- fallback ---

func _build_fallback() -> void:
	var body := new_static_body("FallbackPad", 0)
	add_box_shape(body, Vector3(0.0, -0.5, 0.0), Vector3(600.0, 1.0, 600.0))
	var mesh := BoxMesh.new()
	mesh.size = Vector3(600.0, 1.0, 600.0)
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.2, 0.2, 0.21)
	mat.roughness = 0.95
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.position = Vector3(0.0, -0.5, 0.0)
	body.add_child(mi)


## Invisible walls on the map edge (the data ends at +/- 8 km).
func _build_bounds() -> void:
	var body := new_static_body("Bounds", 0)
	var e := WorldData.HALF - 4.0
	add_box_shape(body, Vector3(-e - 2.0, 150.0, 0.0), Vector3(4.0, 600.0, 2.0 * WorldData.HALF))
	add_box_shape(body, Vector3(e + 2.0, 150.0, 0.0), Vector3(4.0, 600.0, 2.0 * WorldData.HALF))
	add_box_shape(body, Vector3(0.0, 150.0, -e - 2.0), Vector3(2.0 * WorldData.HALF, 600.0, 4.0))
	add_box_shape(body, Vector3(0.0, 150.0, e + 2.0), Vector3(2.0 * WorldData.HALF, 600.0, 4.0))


# ---------------------------------------------------------- loading screen ---

func _show_loading(on: bool) -> void:
	if not show_loading_screen or DisplayServer.get_name() == "headless":
		return
	if on and _loading_layer == null:
		_loading_layer = CanvasLayer.new()
		_loading_layer.layer = 50
		add_child(_loading_layer)
		var bg := ColorRect.new()
		bg.color = Color(0.05, 0.06, 0.08)
		bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		_loading_layer.add_child(bg)
		var label := Label.new()
		label.text = "Oran Park"
		label.add_theme_font_size_override(&"font_size", 42)
		label.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
		label.offset_top = -80.0
		label.offset_left = -110.0
		_loading_layer.add_child(label)
		_loading_bar = ProgressBar.new()
		_loading_bar.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
		_loading_bar.offset_left = -260.0
		_loading_bar.offset_right = 260.0
		_loading_bar.offset_top = 10.0
		_loading_bar.offset_bottom = 34.0
		_loading_layer.add_child(_loading_bar)
	if _loading_layer != null:
		_loading_layer.visible = on
		if on:
			_loading_bar.value = 0.0


var _last_draw_ms := 0

func _on_load_progress(done: int, total: int) -> void:
	if _loading_layer == null or not _loading_layer.visible:
		return
	_loading_bar.value = 100.0 * done / maxf(total, 1.0)
	var now := Time.get_ticks_msec()
	if now - _last_draw_ms >= 33 and is_inside_tree():
		_last_draw_ms = now
		RenderingServer.force_draw(false)

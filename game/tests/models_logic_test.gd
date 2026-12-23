extends SceneTree
## Headless checks for the user-model integration (maps, model bikes, traffic
## car visuals). Passes in BOTH situations:
##   * assets installed (scripts/models/install_user_models.sh): checks the
##     real data - collision surfaces, spawn ray, a 10 s ride, axle alignment,
##     triangle budgets;
##   * fresh clone without the models: checks that every piece falls back to
##     its placeholder without errors.
##
##   godot --headless --path game --fixed-fps 120 -s res://tests/models_logic_test.gd
##
## Prints "MODELS LOGIC: PASS" and exits 0, or lists the failures and exits 1.

const RIDE_SECONDS := 10.0
const BIKE_TRI_BUDGET := 25000
const CAR_TRI_BUDGET := 5000

var _failures: PackedStringArray = []
var _notes: PackedStringArray = []


func _initialize() -> void:
	_run()


func _check(cond: bool, what: String) -> bool:
	if not cond:
		_failures.append(what)
		print("  FAIL: ", what)
	return cond


func _run() -> void:
	await process_frame
	_test_registry()
	await _test_map(&"tokyo")
	await _test_map(&"tokyo_centre")
	await _test_model_bikes()
	await _test_traffic_cars()
	for note in _notes:
		print("  note: ", note)
	if _failures.is_empty():
		print("MODELS LOGIC: PASS")
		quit(0)
	else:
		print("MODELS LOGIC: FAIL (%d)" % _failures.size())
		for f in _failures:
			print("  - ", f)
		quit(1)


# ---------------------------------------------------------------- registry ---

func _test_registry() -> void:
	print("registry")
	for id: StringName in [&"testbed", &"tokyo", &"tokyo_centre", &"oran_park"]:
		_check(MapRegistry.has_map(id), "registry has %s" % id)
	var tokyo := MapRegistry.get_map(&"tokyo")
	_check(tokyo != null and tokyo.left_hand_traffic, "tokyo keeps left")
	_check(tokyo != null and tokyo.playable and ResourceLoader.exists(tokyo.scene_path), "tokyo scene exists")
	_check(not MapRegistry.has_map(&"sydney"), "sydney placeholder is gone")
	_check(MapRegistry.playable_ids().has(&"testbed"), "testbed is playable")
	if tokyo != null:
		_notes.append("tokyo installed=%s missing=%d" % [tokyo.is_installed(), tokyo.missing_files().size()])


# -------------------------------------------------------------------- maps ---

func _test_map(id: StringName) -> void:
	print("map ", id)
	var def := MapRegistry.get_map(id)
	var installed := def.is_installed()
	var session := def.instantiate() as MapSession
	if not _check(session != null, "%s instantiates as a MapSession" % id):
		return
	session.map_def = def
	var ready_seen := [false]
	session.session_ready.connect(func(_s: MapSession) -> void: ready_seen[0] = true)
	root.add_child(session)
	for i in 4:
		await physics_frame
	_check(ready_seen[0], "%s emitted session_ready" % id)
	_check(session.bike != null and session.rider_input != null and session.chase_camera != null and session.hud != null,
			"%s assembled bike/input/camera/hud" % id)
	var tokyo := session as TokyoMap
	var mode: String = tokyo.build_stats.get("mode", "") if tokyo != null else ""
	if installed:
		_check(mode == ("extended" if id == &"tokyo" else "centre"), "%s built in mode '%s'" % [id, mode])
		_check(session.asset_note.is_empty(), "%s has no fallback note" % id)
	else:
		_check(not session.asset_note.is_empty() or mode != "fallback", "%s explains its fallback on screen" % id)
		_notes.append("%s: assets missing, mode=%s" % [id, mode])

	# Every collider carries a surface id.
	var surfaces := {}
	var bodies := 0
	for node in session.world.get_children():
		if node is StaticBody3D:
			bodies += 1
			_check(node.has_meta(&"surface"), "%s body %s has the surface meta" % [id, node.name])
			surfaces[int(node.get_meta(&"surface", -1))] = true
	_check(bodies > 0, "%s has static bodies" % id)
	if mode == "extended" or mode == "centre":
		for want: int in [0, 2, 3]:
			_check(surfaces.has(want), "%s has a collider for surface %d" % [id, want])
		_check(int(tokyo.build_stats.get("collision_boxes", 0)) > 500, "%s has building boxes" % id)

	if session.bike == null:
		session.queue_free()
		return
	var bike := session.bike
	# Ray from the spawn straight down must hit road.
	var from := bike.global_position
	var query := PhysicsRayQueryParameters3D.create(from, from + Vector3.DOWN * 20.0, MapSession.LAYER_WORLD)
	var hit := session.get_world_3d().direct_space_state.intersect_ray(query)
	if _check(not hit.is_empty(), "%s spawn ray hits ground" % id):
		_check(int((hit.collider as Node).get_meta(&"surface", -1)) == 0, "%s spawns on asphalt (surface 0)" % id)
		_check(absf(hit.position.y) < 0.05, "%s road surface is at y = 0 (%.3f)" % [id, hit.position.y])

	# Ride straight for 10 s at half throttle.
	session.rider_input.enabled = false
	var start := bike.global_position
	var min_y := INF
	var min_up := 1.0
	var max_speed := 0.0
	var seen := {}
	for i in int(RIDE_SECONDS * Engine.physics_ticks_per_second):
		bike.set_throttle(0.5)
		await physics_frame
		min_y = minf(min_y, bike.global_position.y)
		min_up = minf(min_up, bike.global_transform.basis.y.y)
		max_speed = maxf(max_speed, bike.get_speed_kmh())
		var t := bike.get_telemetry()
		if t.get(&"rear_grounded", false):
			seen[int(t.get(&"rear_surface", -1))] = true
	var dist := bike.global_position.distance_to(start)
	print("  rode %.1f m, top %.1f km/h, min y %.2f, min up %.2f, surfaces %s" % [dist, max_speed, min_y, min_up, seen.keys()])
	_check(min_y > 0.2, "%s bike stayed above the road (min y %.2f)" % [id, min_y])
	_check(not bike.is_crashed(), "%s bike did not crash" % id)
	_check(min_up > 0.5, "%s bike stayed upright" % id)
	_check(dist > 40.0, "%s bike covered ground (%.1f m)" % [id, dist])
	_check(seen.has(0) or seen.has(2), "%s wheels read road surfaces %s" % [id, seen.keys()])

	# Reset goes back to the spawn and tops the pack down to allow regen.
	session.reset_bike(session.spawn_transform)
	for i in 6:
		await physics_frame
	_check(bike.global_position.distance_to(session.spawn_transform.origin) < 1.0, "%s reset returns to the spawn" % id)
	if bike.has_method(&"get_state_of_charge"):
		_check(bike.get_state_of_charge() <= 0.96, "%s reset leaves regen headroom" % id)

	root.remove_child(session)
	session.queue_free()
	for i in 3:
		await process_frame


# ------------------------------------------------------------- model bikes ---

func _test_model_bikes() -> void:
	print("model bikes")
	if not ResourceLoader.exists("res://vehicles/model_bike_visual.gd"):
		_notes.append("model_bike_visual.gd not present")
		return
	var script: GDScript = load("res://vehicles/model_bike_visual.gd")
	var bike := (load("res://bike/player_bike.tscn") as PackedScene).instantiate() as EBikeBody3D
	bike.freeze = true
	bike.position = Vector3(0.0, 500.0, 0.0)
	root.add_child(bike)
	await physics_frame

	# Unknown id -> silent fallback, placeholder stays.
	var none: Node = script.new()
	none.set(&"model_id", "no_such_bike")
	bike.add_child(none)
	await process_frame
	_check(not bool(none.call(&"is_model_loaded")), "unknown bike id falls back")
	var placeholder := bike.get_node_or_null(^"Visual") as Node3D
	# (the procedural bike of BikeVisuals stands in for the placeholder boxes when it is active)
	var procedural := bike.get_node_or_null(^"ProcBike") as Node3D
	_check(placeholder != null and placeholder.visible and ((placeholder.get_child(0) as Node3D).visible or (procedural != null and procedural.visible)),
			"placeholder / procedural bike stays visible on fallback")
	none.queue_free()
	await process_frame

	var ids: PackedStringArray = script.call(&"available_models")
	_notes.append("model bikes installed: %s" % [ids])
	for id in ids:
		var visual: Node3D = script.new()
		visual.set(&"model_id", id)
		visual.set(&"override_spec", true)
		bike.add_child(visual)
		for i in 3:
			await physics_frame
		if not _check(bool(visual.call(&"is_model_loaded")), "bike %s loads" % id):
			visual.queue_free()
			continue
		var tris: int = visual.call(&"get_triangle_count")
		_check(tris > 500 and tris <= BIKE_TRI_BUDGET, "bike %s LOD0 within budget (%d tris)" % [id, tris])
		# Axles of the model sit on the physics wheel centres.
		for w in 2:
			var want := bike.get_wheel_rest_position(w)
			var got: Vector3 = visual.call(&"get_wheel_axle_local", w)
			_check(got.distance_to(want) < 0.01, "bike %s wheel %d axle within 1 cm (%.4f)" % [id, w, got.distance_to(want)])
		var spec: Dictionary = visual.call(&"get_spec_override")
		_check(spec.has("wheelbase") and float(spec.wheelbase) > 0.8 and float(spec.wheelbase) < 1.8, "bike %s has a sane wheelbase override" % id)
		var mounts: RiderMounts = visual.call(&"get_rider_mounts")
		_check(mounts != null and mounts.grip_left.x < 0.0 and mounts.grip_right.x > 0.0 and mounts.grip_left.z < mounts.seat.z
				and mounts.peg_left.x < 0.0 and mounts.peg_right.x > 0.0,
				"bike %s provides rider mounts" % id)
		# Steering turns the fork node, spin turns the wheels.
		var fork: Node3D = visual.call(&"get_part", "Fork")
		var front: Node3D = visual.call(&"get_part", "FrontWheel")
		_check(fork != null and front != null, "bike %s has Fork and FrontWheel parts" % id)
		if fork != null and front != null:
			var b0 := fork.transform.basis
			visual.call(&"apply_pose", bike.get_wheel_transform(0), bike.get_wheel_transform(1), 0.3)
			_check(not fork.transform.basis.is_equal_approx(b0), "bike %s fork steers" % id)
			var spun := bike.get_wheel_transform(0)
			spun.basis = spun.basis * Basis(Vector3.RIGHT, 1.0)
			var w0 := front.transform.basis
			visual.call(&"apply_pose", spun, bike.get_wheel_transform(1), 0.0)
			_check(not front.transform.basis.is_equal_approx(w0), "bike %s front wheel spins" % id)
		await process_frame
		var shown := false
		for ph in bike.get_children():
			if ph == visual or ph.is_queued_for_deletion() or ph.get_node_or_null(^"WheelFront") == null:
				continue
			for child in ph.get_children():
				if child is Node3D and child.name != &"Rider" and (child as Node3D).visible:
					shown = true
		_check(not shown, "bike %s hides the placeholder parts" % id)
		visual.queue_free()
		await process_frame
		bike.rebuild()
	root.remove_child(bike)
	bike.queue_free()
	await process_frame


# ------------------------------------------------------------ traffic cars ---

func _test_traffic_cars() -> void:
	print("traffic cars")
	if not ResourceLoader.exists("res://vehicles/traffic_models.gd"):
		_notes.append("traffic_models.gd not present")
		return
	var registry: GDScript = load("res://vehicles/traffic_models.gd")
	var visual_script: GDScript = load("res://vehicles/traffic_car_visual.gd")
	var ids: PackedStringArray = registry.call(&"ids")
	_check(ids.size() >= 3, "traffic registry lists the car models")
	var installed := 0
	for id in ids:
		var info: Dictionary = registry.call(&"get_model", id)
		_check(float(info.get("length", 0.0)) > 3.0 and float(info.get("width", 0.0)) > 1.5, "car %s has dimensions" % id)
		var car: Node3D = visual_script.new()
		car.set(&"model_id", id)
		root.add_child(car)
		await process_frame
		var loaded: bool = car.call(&"is_model_loaded")
		if bool(registry.call(&"is_installed", id)):
			installed += 1
			_check(loaded, "car %s loads its model" % id)
			var tris: int = car.call(&"get_triangle_count", 0)
			_check(tris > 300 and tris <= CAR_TRI_BUDGET, "car %s LOD0 within budget (%d tris)" % [id, tris])
			_check(int(car.call(&"get_wheel_count")) == 4, "car %s has four wheel nodes" % id)
		else:
			_check(not loaded, "car %s falls back to the placeholder box" % id)
		_check(car.get_child_count() > 0, "car %s shows something" % id)
		car.call(&"set_lights", true, true, 0)
		car.call(&"set_wheel_state", 1.0, 0.2)
		car.queue_free()
		await process_frame
	_notes.append("traffic cars installed: %d of %d" % [installed, ids.size()])

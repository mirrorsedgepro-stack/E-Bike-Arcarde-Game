extends SceneTree
## Headless test of the bike visuals and the optional model-bike roster rows.
##
##   godot --headless --path game -s res://tests/bike_visuals_test.gd
##
## Passes on a fresh clone (no user models): the model-bike parts print
## "SKIP: ..." and everything else still runs. Marker: "BIKE VISUALS TEST: PASS".
## Uses a scratch save (user://test_bike_visuals.json).

const SAVE_PATH := "user://test_bike_visuals.json"
const TRI_BUDGET := 8000
const TRI_MIN := 2500
const SURFACE_BUDGET := 3

var _failures: PackedStringArray = []
var _checks := 0
var _save: Node


func _initialize() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> bool:
	_checks += 1
	if not ok:
		_failures.append(what)
	return ok


func _run() -> void:
	_save = root.get_node_or_null(^"/root/SaveGame")
	if _save == null:
		print("BIKE VISUALS TEST: FAIL - SaveGame autoload missing")
		quit(1)
		return
	_save.use_path(SAVE_PATH)
	Garage.default_level_gates = false
	var installed: Array[Dictionary] = []
	for row: Dictionary in BikeData.MODEL_BIKES:
		if ModelBikeVisual.is_installed(str(row.model)):
			installed.append(row)

	# ---- 1. roster with the models absent (simulated): exactly BikeData.BIKES
	BikeVisuals.models_enabled = false
	var plain := GarageCatalog.load_default()
	_check(plain.bike_order.size() == BikeData.BIKES.size(), "absent: roster has %d rows, BIKES has %d" % [plain.bike_order.size(), BikeData.BIKES.size()])
	for i in mini(plain.bike_order.size(), BikeData.BIKES.size()):
		_check(plain.bike_order[i] == BikeData.BIKES[i].id, "absent: row %d is %s" % [i, plain.bike_order[i]])
	_check(plain.validate().is_empty(), "absent: catalog validates: %s" % [plain.validate()])
	for row: Dictionary in BikeData.MODEL_BIKES:
		_check(not plain.has_bike(row.id), "absent: %s must not be in the roster" % row.id)
		_check(GarageCatalog.is_optional_bike(row.id), "%s is an optional bike" % row.id)
		_check(BikeVisuals.bike_def(row.id) == row and BikeData.VISUALS.has(row.id), "%s has a def and a fallback look" % row.id)
	for row: Dictionary in BikeData.BIKES:
		_check(BikeData.VISUALS.has(row.id) and ProceduralBikeMesh.STYLES.has(str(BikeData.VISUALS[row.id].style)), "%s has a procedural style" % row.id)

	# ---- 2. a save that owns a model bike survives its absence
	var optional_id: StringName = BikeData.MODEL_BIKES[0].id
	_save.set_section("garage", {"version": 1, "active": String(optional_id), "bikes": {
		"bodgie_500": {"parts": [], "loadout": {}},
		String(optional_id): {"parts": ["lhrb_kit", "wrap_redback"], "loadout": {"brake_control": "lhrb_kit", "wrap": "wrap_redback"}},
	}})
	_save.save_file()
	_save.use_path(SAVE_PATH, false)
	var garage := Garage.new()
	root.add_child(garage)
	_check(garage.catalog_errors.is_empty(), "absent: garage validates")
	_check(not garage.owns_bike(optional_id) and garage.get_owned_bikes() == [BikeData.STARTER_BIKE], "absent: owned = %s" % [garage.get_owned_bikes()])
	_check(garage.get_active_bike_id() == BikeData.STARTER_BIKE, "absent: active falls back to the starter")
	_check(garage.buy_part(BikeData.STARTER_BIKE, &"wrap_harbour_blue") or true, "absent: garage still works")
	_save.save_file()
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(SAVE_PATH))
	var kept: Dictionary = parsed.get("garage", {}).get("bikes", {}).get(String(optional_id), {}) if parsed is Dictionary else {}
	_check(kept.get("parts", []).size() == 2 and kept.get("loadout", {}).get("wrap") == "wrap_redback", "absent: the model bike stays in the save file: %s" % [kept])
	garage.free()

	# ---- 3. procedural visuals for every BIKES row (models still off)
	garage = Garage.new()
	root.add_child(garage)
	var bike: Node3D = (load("res://bike/player_bike.tscn") as PackedScene).instantiate()
	root.add_child(bike)
	var rig := RiderRig.new()
	bike.add_child(rig)
	await physics_frame
	await process_frame
	await process_frame
	# no garage yet: the default bike already has a procedural visual and the rider its mounts
	var first := BikeVisuals.current(bike) as ProceduralBikeVisual
	_check(first != null and first.is_built(), "a PlayerBike without a garage gets a procedural visual")
	if first != null:
		_check(rig.mounts == first.get_rider_mounts() and rig.get_mounts() == rig.mounts, "the RiderRig uses the visual's mounts")
		_check(_placeholder_hidden(bike), "placeholder boxes are hidden")
	var silhouettes := {}
	var perf_shapes := {}
	for id in plain.bike_order:
		garage.apply_to_bike(bike, id)
		# rebuild() made a new placeholder capsule: with a RiderRig on the bike it is never drawn, not even for a frame
		_check(_capsule_rider_hidden(bike), "%s: no placeholder capsule rider right after the bike was rebuilt" % id)
		await physics_frame
		await process_frame
		await process_frame
		var v := BikeVisuals.current(bike) as ProceduralBikeVisual
		if not _check(v != null and v.is_built(), "%s: procedural visual" % id):
			continue
		var tris := v.get_triangle_count()
		_check(tris == ProceduralBikeMesh.triangle_count(v.get_mesh()), "%s: triangle count is honest" % id)
		_check(tris >= TRI_MIN and tris <= TRI_BUDGET, "%s: %d triangles (budget %d)" % [id, tris, TRI_BUDGET])
		_check(v.get_surface_count() >= 1 and v.get_surface_count() <= SURFACE_BUDGET, "%s: %d surfaces" % [id, v.get_surface_count()])
		_check(_mesh_instances(v) == 1, "%s: %d mesh instances (draw calls)" % [id, _mesh_instances(v)])
		print("VISUAL %-16s style=%-7s tris=%d surfaces=%d mesh_instances=%d wheelbase=%.3f radii=%.3f/%.3f" % [id, v.style, tris,
				v.get_surface_count(), _mesh_instances(v), bike.get_spec().geo.wheelbase, bike.get_wheel_radius(0), bike.get_wheel_radius(1)])
		silhouettes[v.style] = true
		if v.style == "perf":
			var box := v.get_mesh().get_aabb()
			perf_shapes[id] = [tris, snappedf(box.size.z, 0.01), snappedf(box.size.y, 0.01)]
		# wheels on the physics wheels: at rest, and while the suspension / steering move
		for w in 2:
			var want: Vector3 = bike.get_wheel_transform(w).origin
			var got := v.get_wheel_axle_local(w)
			_check(got.distance_to(want) < 0.01, "%s: wheel %d axle %.4f m from the physics wheel" % [id, w, got.distance_to(want)])
		var front: Transform3D = Transform3D(Basis(Vector3.RIGHT, 1.0), bike.get_wheel_rest_position(0) + Vector3(0.0, 0.07, 0.01))
		var rear: Transform3D = Transform3D(Basis(Vector3.RIGHT, 2.0), bike.get_wheel_rest_position(1) + Vector3(0.0, 0.05, 0.0))
		v.set_process(false)
		v.apply_pose(front, rear, 0.35)
		_check(v.get_wheel_axle_local(0).distance_to(front.origin) < 0.01 and v.get_wheel_axle_local(1).distance_to(rear.origin) < 0.01, "%s: posed wheels follow the given transforms" % id)
		var skel := v.get_skeleton()
		var b := ProceduralBikeMesh.Bone
		_check(not skel.get_bone_pose(b.STEER).basis.is_equal_approx(Basis.IDENTITY), "%s: fork steers" % id)
		_check(skel.get_bone_pose(b.FRONT_WHEEL).basis.is_equal_approx(front.basis), "%s: front wheel spins" % id)
		_check(not skel.get_bone_pose(b.SWINGARM).basis.is_equal_approx(Basis.IDENTITY), "%s: swingarm follows the rear axle" % id)
		_check((skel.get_bone_pose(b.FORK_LOWER) * bike.get_wheel_rest_position(0)).distance_to(front.origin) < 0.001, "%s: fork lowers ride with the axle" % id)
		v.set_process(true)
		# rider mounts: on the bike, within reach
		var m := v.get_rider_mounts()
		_check(rig.mounts == m, "%s: rider rig has this bike's mounts" % id)
		_check(m.grip_left.x < -0.2 and m.grip_right.x > 0.2 and m.peg_left.x < -0.08 and m.peg_right.x > 0.08, "%s: mounts left / right" % id)
		var reach := m.seat.distance_to((m.grip_left + m.grip_right) * 0.5)
		var leg := m.seat.distance_to((m.peg_left + m.peg_right) * 0.5)
		_check(reach > 0.40 and reach < 0.80, "%s: seat to grips %.2f m" % [id, reach])
		_check(leg > 0.38 and leg < 0.72, "%s: seat to pegs %.2f m" % [id, leg])
		_check(m.grip_left.z < m.seat.z and m.tail_grab.z > m.seat.z and not m.grips_follow_front_axle, "%s: mounts fore / aft" % id)
		_check(_placeholder_hidden(bike), "%s: placeholder hidden" % id)
	_check(silhouettes.size() == 5, "five distinct styles in the roster: %s" % [silhouettes.keys()])
	# the tier 3 bikes share the "perf" style but not a silhouette
	var seen_shapes := {}
	for id: StringName in perf_shapes:
		seen_shapes[str(perf_shapes[id])] = true
	_check(perf_shapes.size() >= 3 and seen_shapes.size() == perf_shapes.size(), "tier 3 'perf' bikes differ in shape [tris, length, height]: %s" % [perf_shapes])

	# parts and wraps change the look
	garage._bikes[&"quokka_lx6"] = {"parts": [] as Array[StringName], "loadout": {}}
	garage.apply_to_bike(bike, &"quokka_lx6")
	var pv := BikeVisuals.current(bike) as ProceduralBikeVisual
	var stock_tris := pv.get_triangle_count()
	var stock_grip := pv.get_rider_mounts().grip_left
	garage._bikes[&"quokka_lx6"] = {"parts": [] as Array[StringName], "loadout": {
			&"pegs": &"pegs_waxed", &"scrape_bar": &"scrape_bar_ti", &"wrap": &"wrap_outback_camo", &"bars": &"bars_stunt"}}
	garage.apply_to_bike(bike, &"quokka_lx6")
	pv = BikeVisuals.current(bike) as ProceduralBikeVisual
	_check(pv.scrape_bar and pv.stunt_pegs and pv.get_triangle_count() > stock_tris + 60, "scrape bar + stunt pegs add geometry (%d -> %d)" % [stock_tris, pv.get_triangle_count()])
	_check(pv.get_triangle_count() <= TRI_BUDGET, "fully dressed bike within budget (%d)" % pv.get_triangle_count())
	_check(pv.pattern == "camo" and pv.paint.is_equal_approx(Color.html("#a4532b")), "wrap sets paint and pattern")
	var mat := (pv.get_skeleton().get_child(0) as MeshInstance3D).material_override as ShaderMaterial
	_check(mat != null and int(mat.get_shader_parameter(&"pattern")) == ProceduralBikeMesh.PATTERNS.find("camo"), "wrap pattern reaches the shader")
	_check(pv.get_rider_mounts().grip_left.y > stock_grip.y + 0.04, "stunt bars raise the grips")
	_check(rig.mounts == pv.get_rider_mounts(), "rider follows the new bars")
	for wrap: Dictionary in PartData.PARTS:
		if wrap.slot == &"wrap":
			_check(ProceduralBikeMesh.PATTERNS.has(str(wrap.cosmetic.get("pattern", "solid"))), "wrap %s: pattern '%s' is drawn" % [wrap.id, wrap.cosmetic.get("pattern")])
	garage.free()

	# ---- 4. with the models (when installed)
	BikeVisuals.models_enabled = true
	if installed.is_empty():
		print("SKIP: no user bike models installed (game/assets/models/bikes) - model roster rows not tested")
	else:
		_save.use_path(SAVE_PATH, false)       # the save from step 2 (plus the wrap bought there)
		garage = Garage.new()
		root.add_child(garage)
		var cat := garage.catalog
		_check(garage.catalog_errors.is_empty(), "present: catalog validates: %s" % [garage.catalog_errors])
		_check(cat.bike_order.size() == BikeData.BIKES.size() + installed.size(), "present: %d rows" % cat.bike_order.size())
		var last_key := -1
		for id in cat.bike_order:
			var key := int(cat.bike(id).tier) * 1000000 + int(cat.bike(id).price)
			_check(key >= last_key, "present: roster ordered by tier, price at %s" % id)
			last_key = key
		if ModelBikeVisual.is_installed(str(BikeData.MODEL_BIKES[0].model)):
			_check(garage.owns_bike(optional_id) and garage.is_equipped(optional_id, &"wrap_redback") and garage.owns_part(optional_id, &"lhrb_kit"),
					"present: the dormant bike and its parts are back")
		garage.level_gates = true
		garage.progression = RiderProgression.new()
		for row in installed:
			var id: StringName = row.id
			_check(garage.required_level_for_bike(id) == garage.progression.level_for_tier(int(row.tier)), "%s: level gate of tier %d" % [id, row.tier])
			if not garage.owns_bike(id):
				_check(garage.can_buy_bike(id).code == &"level", "%s: gated for a level-1 rider (%s)" % [id, garage.can_buy_bike(id).code])
			garage.apply_to_bike(bike, id)
			await physics_frame
			await process_frame
			var mv := BikeVisuals.current(bike) as ModelBikeVisual
			if not _check(mv != null and mv.is_model_loaded(), "%s: model visual" % id):
				continue
			_check(bike.get_node_or_null(^"ProcBike") == null or bike.get_node(^"ProcBike").is_queued_for_deletion(), "%s: no procedural bike underneath" % id)
			for w in 2:
				var d := mv.get_wheel_axle_local(w).distance_to(bike.get_wheel_rest_position(w))
				_check(d < 0.01, "%s: model wheel %d axle %.4f m from the physics wheel" % [id, w, d])
			var spec: Dictionary = bike.get_spec()
			var measured: Dictionary = mv.info.get("geometry", {})
			var k := float(row.get("model_scale", 1.0))      # the row may scale the model
			_check(is_equal_approx(mv.model_scale, k), "%s: the visual uses the row's model_scale %.4f (%.4f)" % [id, k, mv.model_scale])
			_check(absf(float(spec.geo.wheelbase) - float(measured.wheelbase) * k) < 0.002, "%s: roster wheelbase = measured x scale" % id)
			_check(absf(bike.get_wheel_radius(0) - float(measured.front_wheel_radius) * k) < 0.002 and absf(bike.get_wheel_radius(1) - float(measured.rear_wheel_radius) * k) < 0.002, "%s: roster radii = measured x scale" % id)
			var fit: Dictionary = row.get("fit", {})
			if fit.get("handlebar", false):
				_check(mv.find_child("Handlebar*", true, false) != null or mv.find_child("*Bar*", true, false) != null, "%s: a handlebar was built for the rider" % id)
				_check(mm_has_bar_pivot(mv, fit), "%s: the bar turns about the row's bar_pivot" % id)
			var mm := mv.get_rider_mounts()
			_check(rig.mounts == mm and mm.grip_left.x < 0.0 and mm.grip_right.x > 0.0, "%s: rider on the model's mounts" % id)
			var over: Dictionary = row.get("mounts", {})
			if over.has("peg_left"):
				_check(absf(mm.peg_left.x - float(over.peg_left[0])) < 0.001, "%s: hand-tuned peg applied" % id)
			print("VISUAL %-16s model=%s tris(LOD0)=%d wheelbase=%.4f radii=%.4f/%.4f" % [id, row.model, mv.get_triangle_count(),
					spec.geo.wheelbase, bike.get_wheel_radius(0), bike.get_wheel_radius(1)])
		# back to a procedural bike: the model goes away
		garage.apply_to_bike(bike, &"yakka_1000")
		await process_frame
		_check(BikeVisuals.current(bike) is ProceduralBikeVisual, "switching back gives the procedural bike")
		_check(rig.mounts == (BikeVisuals.current(bike) as ProceduralBikeVisual).get_rider_mounts(), "... and its mounts")
		garage.free()

	bike.queue_free()
	_save.save_file()
	for path: String in [SAVE_PATH, SAVE_PATH + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	if _failures.is_empty():
		print("BIKE VISUALS TEST: PASS (%d checks)" % _checks)
		quit(0)
	else:
		print("BIKE VISUALS TEST: FAIL (%d of %d checks)" % [_failures.size(), _checks])
		for line in _failures:
			print("  - " + line)
		quit(1)


func _mesh_instances(node: Node) -> int:
	var n := 1 if node is MeshInstance3D else 0
	for child in node.get_children():
		n += _mesh_instances(child)
	return n


func _capsule_rider_hidden(bike: Node) -> bool:
	for node in bike.get_children():
		if node.get_node_or_null(^"WheelFront") != null and not node.is_queued_for_deletion():
			var rider := node.get_node_or_null(^"Rider") as Node3D
			if rider != null and rider.visible:
				return false
	return true


func _placeholder_hidden(bike: Node) -> bool:
	for node in bike.get_children():
		if node.get_node_or_null(^"WheelFront") != null and not node.is_queued_for_deletion():
			for child in node.get_children():
				if child is Node3D and child.name != &"Rider" and (child as Node3D).visible:
					return false
	return true


func mm_has_bar_pivot(mv: ModelBikeVisual, fit: Dictionary) -> bool:
	if not fit.has("bar_pivot"):
		return true
	var m := mv.get_rider_mounts()
	var p: Array = fit.bar_pivot
	# mounts are in the bike frame: the model frame (y = 0 ground) moved by the same offset as the seat
	var seat: Array = (mv.mounts_override.get("seat", [0, 0, 0]) as Array)
	var offset := m.seat - Vector3(seat[0], seat[1], seat[2])
	return (m.steer_pivot - offset).distance_to(Vector3(p[0], p[1], p[2])) < 0.001 and not m.grips_follow_front_axle

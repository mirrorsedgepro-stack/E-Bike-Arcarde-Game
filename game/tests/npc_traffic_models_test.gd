extends Node
## Which car visuals does live traffic use? Loads every playable map that has
## a living world (traffic), lets the in-process sim run, and inspects the
## NpcVisual of every traffic / police car the presenter built:
##   * user car models installed  -> every car must be drawn with its model;
##   * `-- --no-car-models` (or a fresh clone) -> none may claim a model and
##     every one must still have four wheels (fallback path).
##
##   godot --headless --path game --fixed-fps 120 res://tests/npc_traffic_models_test.tscn [-- --no-car-models]
##
## Prints "NPC TRAFFIC MODELS: PASS" and exits 0, or the failures and exits 1.
## Maps that are not installed are skipped with a SKIP line.

const P := preload("res://net/net_protocol.gd")
const RUN_S := 12.0

var _failures: PackedStringArray = []


func _ready() -> void:
	_run()


func _check(cond: bool, what: String) -> bool:
	if not cond:
		_failures.append(what)
		print("  FAIL: ", what)
	return cond


func _run() -> void:
	await get_tree().process_frame
	get_node(^"/root/SaveGame").call(&"use_path", "user://test_npc_traffic_models.json")
	var want_models := not TrafficModels.installed_ids().is_empty()
	print("car models installed: ", TrafficModels.installed_ids(), "  assets disabled: ", TrafficModels.assets_disabled())
	var tested := 0
	for map_id: StringName in MapRegistry.ids():
		var def := MapRegistry.get_map(map_id)
		if def == null or not SimMapData.has_source(def):
			continue
		if not def.playable or not def.is_installed():
			print("SKIP: map %s has traffic but is not installed" % def.id)
			continue
		tested += 1
		await _test_map(def, want_models)
	if tested == 0:
		print("SKIP: no installed map with a living world")
	if _failures.is_empty():
		print("NPC TRAFFIC MODELS: PASS")
		get_tree().quit(0)
	else:
		print("NPC TRAFFIC MODELS: FAIL (%d)" % _failures.size())
		get_tree().quit(1)


func _test_map(def: MapDef, want_models: bool) -> void:
	print("map ", def.id)
	var session := def.instantiate() as MapSession
	if not _check(session != null, "%s instantiates" % def.id):
		return
	session.map_def = def
	add_child(session)
	var gameplay := MapGameplay.new()
	gameplay.name = "Gameplay"
	session.add_child(gameplay)
	session.rider_input.enabled = false
	var living := gameplay.living
	if not _check(living != null and living.presenter != null, "%s has a living world (%s)" % [def.id, living.note if living != null else "none"]):
		session.queue_free()
		return
	var cars := {}          # id -> [model id, loaded, wheels, npc type]
	var t := 0.0
	while t < RUN_S:
		await get_tree().physics_frame
		t += 1.0 / 120.0
		for id: int in living.presenter.view.npcs:
			var proxy: NpcProxy = living.presenter.view.npcs[id]
			var visual := proxy.find_child("Visual", true, false) as NpcVisual
			if visual != null and visual.car != null and visual.car.is_node_ready() and not cars.has(id):
				cars[id] = [visual.car.model_id, visual.car.is_model_loaded(), visual.car.get_wheel_count(), proxy.npc_type]
	var loaded := 0
	var by_model := {}
	for id: int in cars:
		var c: Array = cars[id]
		if c[1]:
			loaded += 1
		by_model[c[0]] = int(by_model.get(c[0], 0)) + 1
		_check(int(c[2]) == 4, "%s: car %d (%s) has four wheels" % [def.id, id, c[0]])
	_check(cars.size() >= 5, "%s: traffic cars were built (%d)" % [def.id, cars.size()])
	if want_models:
		_check(loaded == cars.size(), "%s: %d of %d cars use the installed user model" % [def.id, loaded, cars.size()])
	else:
		_check(loaded == 0, "%s: no car claims a model without the assets (%d)" % [def.id, loaded])
	print("  %s: %d car visuals built in %.0f s, %d drawn with a user model, by model %s; NPC counts %s" % [
			def.id, cars.size(), RUN_S, loaded, by_model, living.presenter.counts])
	session.queue_free()
	for i: int in 10:
		await get_tree().process_frame

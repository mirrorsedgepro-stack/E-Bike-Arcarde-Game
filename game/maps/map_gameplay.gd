class_name MapGameplay
extends Node
## Attaches the Phase 2 systems (garage, rider, stunts, dirt shader) to any
## MapSession, the same way the testbed does. Add as a child of the session.

var session: MapSession
var garage: Garage
var garage_menu: GarageMenu
var scorer: StuntScorer
var stunt_hud: StuntHud
var rider: RiderRig

var _garage_dirty := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	session = get_parent() as MapSession
	if session == null or session.bike == null:
		push_warning("MapGameplay needs a ready MapSession parent")
		return
	var bike := session.bike

	garage = Garage.new()
	garage.name = "Garage"
	add_child(garage)
	garage.apply_to_bike(bike)
	_refresh_hud()
	garage.active_bike_changed.connect(func(_id: StringName) -> void: _garage_dirty = true)
	garage.loadout_changed.connect(func(id: StringName) -> void:
		if id == garage.get_active_bike_id():
			_garage_dirty = true)
	garage_menu = GarageMenu.new()
	garage_menu.name = "GarageMenu"
	add_child(garage_menu)
	garage_menu.closed.connect(_on_garage_closed)

	rider = RiderRig.new()
	rider.name = "RiderRig"
	rider.process_mode = Node.PROCESS_MODE_PAUSABLE
	bike.add_child(rider)

	scorer = StuntScorer.new()
	scorer.name = "StuntScorer"
	scorer.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(scorer)
	var layer := CanvasLayer.new()
	layer.name = "StuntLayer"
	add_child(layer)
	stunt_hud = StuntHud.new()
	stunt_hud.name = "StuntHud"
	layer.add_child(stunt_hud)
	stunt_hud.set_scorer(scorer)

	session.bike_reset.connect(func(_xf: Transform3D) -> void:
		if rider != null:
			rider.recover())
	_apply_dirt_materials()
	# The garage's bike differs from the one the session spawned with.
	session.spawn_transform = session._spawn_on_ground(session._pick_spawn())
	session.reset_bike(session.spawn_transform)


func _input(event: InputEvent) -> void:
	if garage == null:
		return
	if event.is_action_pressed(&"next_bike"):
		get_viewport().set_input_as_handled()   # the session would cycle raw presets
		var owned := garage.get_owned_bikes()
		if owned.size() > 1:
			garage.set_active_bike(owned[(owned.find(garage.get_active_bike_id()) + 1) % owned.size()])
			_refit_bike()
	elif event.is_action_pressed(&"open_garage") and not garage_menu.is_open():
		get_viewport().set_input_as_handled()
		get_tree().paused = true
		garage_menu.open()


func _on_garage_closed() -> void:
	get_tree().paused = false
	if _garage_dirty:
		_refit_bike()
	SaveGame.save_if_dirty()


func _refit_bike() -> void:
	_garage_dirty = false
	garage.apply_to_bike(session.bike)
	_refresh_hud()
	rider.rebuild_mounts()
	_apply_dirt_materials()
	session.reset_bike(session.upright_here())


func _refresh_hud() -> void:
	if session.hud != null and session.hud.has_method(&"refresh_bike_name"):
		session.hud.refresh_bike_name()


func _apply_dirt_materials() -> void:
	var visual := session.bike.get_node_or_null(^"Visual")
	if visual == null or session.vfx == null:
		return
	for node: Node in visual.find_children("*", "MeshInstance3D", true, false):
		var mesh := node as MeshInstance3D
		var base := mesh.material_override as StandardMaterial3D
		if base == null or base.emission_enabled or base.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED:
			continue
		var dirt := VfxDirtAccumulator.make_material(base.albedo_color)
		dirt.set_shader_parameter(&"roughness_scale", base.roughness)
		dirt.set_shader_parameter(&"metallic_scale", base.metallic)
		mesh.material_override = dirt
		session.vfx.register_dirt_mesh(mesh)

class_name MapGameplay
extends Node
## Attaches the Phase 2 systems (garage, rider, stunts, dirt shader) to any
## MapSession, the same way the testbed does, and - on maps with a road graph -
## the Phase 3 living world (LivingWorld: traffic, pedestrians, police, heat
## HUD, LAN play). Add as a child of the session.

var session: MapSession
var garage: Garage
var garage_menu: GarageMenu
var scorer: StuntScorer
var stunt_hud: StuntHud
var rider: RiderRig
## Traffic, pedestrians, police + heat (null on maps without a road graph).
var living: LivingWorld
## The player's handling mode (Realistic / Arcade): applies it to the bike.
var handling: HandlingControl
## Top-right session scoreboard (best banked combo per player).
var scoreboard: ScoreboardHud
## Pause menu, controls screen, drone camera, Spot Builder, HUD prompts.
var ride_controls: RideControls
## The map's playable events (null on maps without any).
var events: EventDirector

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

	handling = HandlingControl.new()
	handling.name = "HandlingControl"
	add_child(handling)
	handling.setup(bike, scorer, session.hud)
	garage_menu.handling = handling
	GrindKit.attach(bike, String(session.map_def.id) if session.map_def != null else "", session.world, layer)   # rails, grinds, spot records

	scoreboard = ScoreboardHud.new()
	scoreboard.name = "ScoreboardHud"
	layer.add_child(scoreboard)
	scoreboard.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	scoreboard.bind_offline(scorer, handling, String(session.map_def.id) if session.map_def != null else "")

	session.bike_reset.connect(func(_xf: Transform3D) -> void:
		if rider != null:
			rider.recover())
	_apply_dirt_materials()
	# The garage's bike differs from the one the session spawned with.
	session.spawn_transform = session._spawn_on_ground(session._pick_spawn())
	session.reset_bike(session.spawn_transform)
	_start_living_world()
	# Last child: its _input runs before everything above (Esc, drone, builder).
	ride_controls = RideControls.new()
	ride_controls.name = "RideControls"
	add_child(ride_controls)
	ride_controls.setup(bike, session.rider_input, session.chase_camera, session.world,
			String(session.map_def.id) if session.map_def != null else "map", handling,
			func() -> bool: return living != null and living.is_online())
	ShellRide.attach(session, self)    # settings / garage / map rows of the pause menu, ride map, HUD toggles
	events = EventDirector.attach_to_session(session, self)    # start rings, timed events, results (docs/EVENTS.md)


# The living city (docs/INTEGRATION.md). Maps without sim data stay as they were.
func _start_living_world() -> void:
	if session.map_def == null or not SimMapData.has_source(session.map_def) or OS.get_cmdline_user_args().has("--no-sim"):
		return
	living = LivingWorld.new()
	living.name = "LivingWorld"
	add_child(living)
	living.handling = handling
	living.scoreboard = scoreboard
	if not living.start(session, scorer, rider, garage):
		push_warning("MapGameplay: no living world on '%s': %s" % [session.map_def.id, living.note])
		living.queue_free()
		living = null


func _input(event: InputEvent) -> void:
	if garage == null:
		return
	if event is InputEventJoypadButton and Input.is_joy_button_pressed(event.device, JOY_BUTTON_RIGHT_STICK):
		return                                  # R3 combos (handling, LAN menu, overlay) are not "next bike"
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
	handling.reapply()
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

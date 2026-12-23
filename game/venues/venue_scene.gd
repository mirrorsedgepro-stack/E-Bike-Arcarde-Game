class_name VenueScene
extends MapSession
## Standalone playable venue: a MapSession (bike, input, chase camera, HUD,
## VFX, feedback) whose world is one venue on a grass slab, plus lap timing
## and - unless `with_extras` is off - the garage, rider rig and stunt scorer
## exactly as the testbed wires them.
##
##   godot --path game res://venues/pump_track_scene.tscn
##   godot --path game res://maps/map_launcher.tscn -- --map=pump_track   (once registered)
##
## Extra keys (remappable actions, InputBindings): `venue_next_layout` (L) and
## `venue_next_spawn` (O). With `with_extras` the scene also carries
## RideControls: pause menu, controls screen, drone camera (P), Spot Builder.

@export var venue_id: StringName = &"pump_track"
@export var layout_id: StringName = &""
## "day", "dusk" or "night" (MapSession.build_environment presets).
@export var environment_preset := "day"
## Garage + garage menu + rider rig + stunt scorer/HUD. Turn off when a host
## scene attaches its own on `session_ready`.
@export var with_extras := true

var venue: VenueBuilder
var info: VenueInfo
var garage: Garage
var garage_menu: GarageMenu
var scorer: StuntScorer
var stunt_hud: StuntHud
var rider: RiderRig
## Realistic / Arcade handling of the player's bike (lap boards are per mode).
var handling: HandlingControl
var timer: VenueTimer
var venue_hud: VenueHud
## Pause menu, controls screen, drone camera, Spot Builder (with_extras only).
var ride_controls: RideControls

var _garage_dirty := false
var _spawn_index := 0
var _spawn_ground := Transform3D.IDENTITY


func _build_world() -> void:
	build_environment(environment_preset, 0.0008, 140.0)
	_build_slab()
	venue = Venues.create(venue_id)
	info = venue.build(world, Transform3D.IDENTITY)
	if layout_id == &"" or not info.layouts.has(layout_id):
		layout_id = info.default_layout
	_spawn_ground = info.layout(layout_id).spawn


func _pick_spawn() -> Transform3D:
	return _spawn_ground


func _assemble_player() -> void:
	super._assemble_player()
	if bike == null:
		return
	var layer := CanvasLayer.new()
	layer.name = "VenueLayer"
	add_child(layer)
	if with_extras:
		garage = Garage.new()
		garage.name = "Garage"
		add_child(garage)
		garage.apply_to_bike(bike)
		hud.refresh_bike_name()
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
		bike_reset.connect(func(_xf: Transform3D) -> void:
			if is_instance_valid(rider):
				rider.recover())

		scorer = StuntScorer.new()
		scorer.name = "StuntScorer"
		add_child(scorer)
		stunt_hud = StuntHud.new()
		stunt_hud.name = "StuntHud"
		layer.add_child(stunt_hud)
		stunt_hud.set_scorer(scorer)
		handling = HandlingControl.new()
		handling.name = "HandlingControl"
		add_child(handling)
		handling.setup(bike, scorer, hud)
		garage_menu.handling = handling
		GrindKit.attach(bike, String(venue_id), world, layer)   # rails, grinds, spot records
		_apply_dirt_materials()

	timer = VenueTimer.new()
	timer.name = "VenueTimer"
	timer.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(timer)
	timer.bike = bike
	timer.setup(info, layout_id)
	venue_hud = VenueHud.new()
	venue_hud.name = "VenueHud"
	layer.add_child(venue_hud)
	venue_hud.set_timer(timer)
	if with_extras:
		# Last child: its _input runs before everything above (Esc, drone, builder).
		ride_controls = RideControls.new()
		ride_controls.name = "RideControls"
		add_child(ride_controls)
		ride_controls.setup(bike, rider_input, chase_camera, world, String(venue_id), handling)
		ShellRide.attach(self, self)


## Switch the timed layout and put the bike on its grid spot.
func set_layout(id: StringName) -> void:
	layout_id = id
	if timer != null:
		timer.setup(info, id)
	place_on(info.layout(id).spawn)


## `on_surface`: a transform whose origin is on the ground (VenueInfo spawns).
func place_on(on_surface: Transform3D) -> void:
	_spawn_ground = on_surface
	if bike == null:
		return
	spawn_transform = _spawn_on_ground(on_surface)
	reset_bike(spawn_transform)


func _unhandled_input(event: InputEvent) -> void:
	if bike == null:
		return
	if ride_controls != null and ride_controls.mode != RideControls.RIDE:
		return                                  # pause menu, drone camera or builder has the keys
	if with_extras and _pressed(event, &"next_bike"):
		var owned := garage.get_owned_bikes()
		if owned.size() > 1:
			garage.set_active_bike(owned[(owned.find(garage.get_active_bike_id()) + 1) % owned.size()])
			_refit_bike()
	elif with_extras and _pressed(event, &"open_garage") and not garage_menu.is_open():
		get_tree().paused = true
		garage_menu.open()
	elif _pressed(event, &"venue_next_layout") and info.layouts.size() > 1:
		var keys: Array = info.layouts.keys()
		set_layout(keys[(keys.find(layout_id) + 1) % keys.size()])
		hud.message = info.layout(layout_id).title
	elif _pressed(event, &"venue_next_spawn") and info.spawn_points.size() > 1:
		_spawn_index = (_spawn_index + 1) % info.spawn_points.size()
		place_on(info.spawn_points[_spawn_index])
	else:
		super._unhandled_input(event)


func _on_garage_closed() -> void:
	get_tree().paused = false
	if _garage_dirty:
		_refit_bike()
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.call(&"save_if_dirty")


func _refit_bike() -> void:
	_garage_dirty = false
	garage.apply_to_bike(bike)
	if handling != null:
		handling.reapply()
	hud.refresh_bike_name()
	rider.rebuild_mounts()
	_apply_dirt_materials()
	spawn_transform = _spawn_on_ground(_spawn_ground)
	reset_bike(upright_here())


func _apply_dirt_materials() -> void:
	var visual := bike.get_node_or_null(^"Visual")
	if visual == null:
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
		vfx.register_dirt_mesh(mesh)


func _build_slab() -> void:
	# Safety net and horizon: a big grass slab just under the venue's own ground.
	var body := StaticBody3D.new()
	body.name = "Slab"
	body.collision_layer = LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", EBikeBody3D.SURFACE_GRASS)
	body.position = Vector3(0.0, -0.65, 0.0)
	var shape := BoxShape3D.new()
	shape.size = Vector3(4000.0, 1.0, 4000.0)
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	var mesh := BoxMesh.new()
	mesh.size = shape.size
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.25, 0.43, 0.19)
	mat.roughness = 1.0
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	body.add_child(mi)
	world.add_child(body)

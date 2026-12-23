class_name Testbed
extends Node3D
## Phase-1 physics testbed. All geometry is generated here.
##
## Layout (bike spawns at the origin facing -Z, metres):
##   x =    0   SURFACE LANE   ten 14 m pads in a row, one per ebike::Surface —
##                             ride straight ahead to cross every surface
##   x =  +30.. SURFACE STRIPS ten 24 m x 280 m strips, one per surface
##   x =  -20   WHEELIE STRIP  280 m of dry asphalt with 10 m distance lines
##   x =  -40   SLALOM         cones every 12 m (visual only)
##   x =  -70   KICKER         1.4 m kicker, 9 m tabletop, 12 m down-slope (hardpack)
##   x = -100   WHOOPS         ten 0.35 m rollers, 4 m pitch (hardpack)
##   x = -130   WOOD RAMP      wooden up-ramp, deck and down-ramp
##   x = -160   WET PATCH      wet asphalt with painted zebra stripes
##   x = -190.. JUMP LINE      five lanes, all heading -Z, take-off foot at z = -20,
##                             70 m of flat run-up from z = +50 (see JUMP_DESIGNS / JUMPS):
##     x = -190  SMALL   tabletop, 2.0 m lip @ 25 deg,  9 m/s at the lip, ~0.9 s of air
##     x = -204  MEDIUM  tabletop, 3.5 m lip @ 29 deg, 12 m/s, ~1.3 s
##     x = -220  LARGE   tabletop, 6.0 m lip @ 35 deg, 15 m/s, ~1.9 s
##     x = -240  FLIP RAMP  freestyle ramp (2.6 m @ 58 deg, R 5.5) + 4 m landing hill, 11 m/s
##     x = -258  FOAM PIT   the same ramp into a foam pit (soft catch + respawn)
##   Speeds are lip speeds; the signs show the flat approach speed that coasts
##   up the face to them (sqrt(v^2 + 2 g h)).
##
## Surface tagging: every StaticBody3D carries meta `surface` (int,
## EBikeBody3D.SURFACE_*), which is what the bike's ground rays read.

const LAYER_WORLD := 1
const PAD_LIP := 0.02            # pads sit 2 cm proud of the base so rays hit them first

const SURFACE_LANE_START_Z := -20.0
const SURFACE_LANE_PAD_LENGTH := 14.0
const SURFACE_LANE_WIDTH := 8.0

## ---- jump line -------------------------------------------------------------
## Designs, positions and the table live in JumpLine (testbed/jump_line.gd, no
## scene dependencies); these are aliases for tests that hold a Testbed.
const JUMP_FOOT_Z := JumpLine.FOOT_Z
const JUMP_RUNUP := JumpLine.RUNUP
const JUMP_ORDER := JumpLine.ORDER
const FOAM_PIT_HEIGHT := JumpLine.FOAM_PIT_HEIGHT
const FOAM_ARREST_TAU := 0.22    # s, velocity decay of a bike at the top of the foam (it gets firmer with depth)
const FOAM_RESPAWN_DELAY := 1.0  # s in the foam before the bike is put back on the run-up

## Jump table for tests and signs, by name ("small", "medium", "large", "flip",
## "foam"): see JumpLine.table() for the fields (run_start, lip, heading,
## design_speed, approach_speed, air_time, spec, ...).
static var JUMPS: Dictionary = JumpLine.table()

const SURFACE_LABELS: PackedStringArray = [
	"DRY ASPHALT", "WET ASPHALT", "PAINT / METAL", "PUMP TARMAC", "HARDPACK",
	"GRAVEL", "MUD", "SAND", "GRASS", "WOOD",
]
const SURFACE_COLORS: Array[Color] = [
	Color(0.24, 0.24, 0.26),   # dry asphalt
	Color(0.10, 0.12, 0.16),   # wet asphalt
	Color(0.74, 0.74, 0.70),   # paint / metal
	Color(0.52, 0.53, 0.55),   # pump tarmac
	Color(0.60, 0.36, 0.22),   # hardpack clay
	Color(0.58, 0.56, 0.50),   # gravel
	Color(0.27, 0.18, 0.11),   # mud
	Color(0.86, 0.76, 0.52),   # sand
	Color(0.26, 0.50, 0.20),   # grass
	Color(0.62, 0.44, 0.24),   # wood
]
# roughness per surface (wet/paint are shiny)
const SURFACE_ROUGHNESS: PackedFloat32Array = [0.9, 0.12, 0.35, 0.7, 0.95, 1.0, 0.6, 1.0, 1.0, 0.75]

@onready var bike: EBikeBody3D = $Bike
@onready var rider_input: RiderInput = $RiderInput
@onready var chase_camera: ChaseCamera = $ChaseCamera
@onready var hud: BikeHud = $HUD

var spawn_transform := Transform3D.IDENTITY
var vfx: VfxDirector
var garage: Garage
var garage_menu: GarageMenu
var scorer: StuntScorer
var stunt_hud: StuntHud
var rider: RiderRig
## Realistic / Arcade handling of the player's bike (H, garage menu).
var handling: HandlingControl

var _garage_dirty := false
var _foam_area: Area3D
var _foam_box := AABB()
var _foam_time := -1.0           # >= 0: seconds the bike has been in the foam
var _foam_crash_detection := true

var _grid_texture: ImageTexture
var _materials: Array[StandardMaterial3D] = []
var _world: Node3D


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_world = Node3D.new()
	_world.name = "World"
	_world.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(_world)
	for node: Node in [bike, rider_input, chase_camera]:
		node.process_mode = Node.PROCESS_MODE_PAUSABLE

	_build_materials()
	_build_environment()
	_build_base()
	_build_surface_lane()
	_build_surface_strips()
	_build_wheelie_strip()
	_build_slalom()
	_build_kicker()
	_build_whoops()
	_build_wood_ramp()
	_build_wet_patch()
	_build_jump_line()

	# Garage: owned bikes + fitted parts decide what the player rides.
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

	_place_spawn()
	bike.crashed.connect(_on_bike_crashed)

	# IK rider with tricks and ragdoll bails (binds to its parent bike).
	rider = RiderRig.new()
	rider.name = "RiderRig"
	rider.process_mode = Node.PROCESS_MODE_PAUSABLE
	bike.add_child(rider)

	# Stunt detection, combos and cash.
	scorer = StuntScorer.new()
	scorer.name = "StuntScorer"
	add_child(scorer)
	var stunt_layer := CanvasLayer.new()
	stunt_layer.name = "StuntLayer"
	add_child(stunt_layer)
	stunt_hud = StuntHud.new()
	stunt_hud.name = "StuntHud"
	stunt_layer.add_child(stunt_hud)
	stunt_hud.set_scorer(scorer)
	handling = HandlingControl.new()
	handling.name = "HandlingControl"
	add_child(handling)
	handling.setup(bike, scorer, hud)
	garage_menu.handling = handling
	GrindKit.attach(bike, "testbed", _world, stunt_layer)   # rails, grinds, spot records
	EventDirector.attach(self, &"testbed", bike, {"scorer": scorer, "rider_input": rider_input, "world": _world})   # docs/EVENTS.md

	# Physics-driven effects; the director finds the bike through the
	# "player_bike" group on its own.
	vfx = VfxDirector.new()
	vfx.name = "Vfx"
	vfx.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(vfx)

	# Haptics + procedural audio (native node; absent if the extension was
	# built without the feedback library).
	if ClassDB.class_exists(&"EBikeFeedback"):
		var feedback: Node = ClassDB.instantiate(&"EBikeFeedback")
		feedback.name = "Feedback"
		add_child(feedback)
		feedback.add_child(HapticsGate.new())   # pad stays still unless a player is using it (res://feedback/haptics_gate.gd)
		# Landing verdict, grind and rail-kink haptics (res://feedback/feel_events.gd).
		var feel := FeelEvents.new()
		feel.name = "FeelEvents"
		add_child(feel)
	hud.vfx = vfx
	GameAudio.install(self)   # sound director (res://audio); null and silent when headless
	_apply_dirt_materials()
	_top_up_charge()
	# Pause menu, controls screen, drone camera, Spot Builder, prompts (last: its _input runs first).
	var ride_controls := RideControls.new()
	ride_controls.name = "RideControls"
	add_child(ride_controls)
	ride_controls.setup(bike, rider_input, chase_camera, _world, "testbed", handling)


func _place_spawn() -> void:
	var com_height: float = bike.get_spec().geo.com_height
	spawn_transform = Transform3D(Basis.IDENTITY, Vector3(0.0, com_height + 0.03, 0.0))
	bike.global_transform = spawn_transform
	bike.reset_physics_interpolation()
	chase_camera.snap()


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed(&"pause"):
		get_tree().paused = not get_tree().paused
		hud.message = "PAUSED" if get_tree().paused else ""
	elif event.is_action_pressed(&"reset_to_spawn"):
		reset_bike(spawn_transform)
	elif event.is_action_pressed(&"reset_bike"):
		reset_bike(_upright_here())
	elif event.is_action_pressed(&"next_bike"):
		var owned := garage.get_owned_bikes()
		if owned.size() > 1:
			garage.set_active_bike(owned[(owned.find(garage.get_active_bike_id()) + 1) % owned.size()])
			_refit_bike()
	elif event.is_action_pressed(&"open_garage") and not garage_menu.is_open():
		get_tree().paused = true      # the menu pauses nothing itself
		garage_menu.open()


func _on_garage_closed() -> void:
	get_tree().paused = false
	if _garage_dirty:
		_refit_bike()
	SaveGame.save_if_dirty()


## Rebuild the bike from the garage's active bike + fitted parts.
func _refit_bike() -> void:
	_garage_dirty = false
	garage.apply_to_bike(bike)
	handling.reapply()
	hud.refresh_bike_name()
	rider.rebuild_mounts()
	_apply_dirt_materials()
	_place_spawn_height_only()
	reset_bike(_upright_here())


## Mud and dust on the bike. The real bike visual (ProceduralBikeVisual) and
## the rider carry the dirt parameters in their own shaders and VfxDirector
## registers them by itself (get_dirt_meshes), on every map. Only when the
## placeholder boxes are what is drawn (BikeVisuals switched off) are their
## plain materials swapped for the accumulation shader here; the visuals are
## rebuilt with the bike, so this runs after every rebuild.
func _apply_dirt_materials() -> void:
	var visual := bike.get_node_or_null(^"Visual")
	if visual == null or BikeVisuals.current(bike) != null:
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


## A completely full pack accepts no regen, which removes engine braking and
## makes wheelies harder to hold; start a touch below full.
func _top_up_charge() -> void:
	await get_tree().physics_frame
	await get_tree().physics_frame
	if bike.has_method(&"set_state_of_charge"):
		bike.call(&"set_state_of_charge", 0.95)


func reset_bike(xf: Transform3D) -> void:
	bike.reset_bike(xf)
	hud.message = ""
	# The teleport lands on the next physics tick; snap the camera after it.
	await get_tree().physics_frame
	await get_tree().physics_frame
	chase_camera.snap()
	rider.recover()
	if bike.has_method(&"set_state_of_charge"):
		bike.call(&"set_state_of_charge", 0.95)


func _place_spawn_height_only() -> void:
	var com_height: float = bike.get_spec().geo.com_height
	spawn_transform.origin.y = com_height + 0.03


## Upright at the bike's current position and heading, set down on whatever
## is underneath.
func _upright_here() -> Transform3D:
	var com_height: float = bike.get_spec().geo.com_height
	var pos := bike.global_position
	var heading := -bike.global_transform.basis.z
	heading.y = 0.0
	heading = heading.normalized() if heading.length_squared() > 0.001 else Vector3.FORWARD
	var query := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * 3.0, pos + Vector3.DOWN * 50.0, LAYER_WORLD)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	var ground_y: float = hit.position.y if not hit.is_empty() else 0.0
	return Transform3D(Basis.looking_at(heading, Vector3.UP), Vector3(pos.x, ground_y + com_height + 0.05, pos.z))


func _on_bike_crashed(_reason: int) -> void:
	pass   # HUD shows the reason; the rider resets when ready.


# ------------------------------------------------------------------ world ---

func _build_materials() -> void:
	# One shared 1 m grid texture, world-triplanar, tinted per surface: gives a
	# sense of speed without any authored textures.
	var img := Image.create(64, 64, false, Image.FORMAT_RGB8)
	img.fill(Color(1, 1, 1))
	for i in 64:
		for j in 2:
			img.set_pixel(i, j, Color(0.72, 0.72, 0.72))
			img.set_pixel(j, i, Color(0.72, 0.72, 0.72))
	img.generate_mipmaps()
	_grid_texture = ImageTexture.create_from_image(img)
	for s in EBikeBody3D.SURFACE_COUNT:
		_materials.append(_make_material(SURFACE_COLORS[s], SURFACE_ROUGHNESS[s]))


func _make_material(color: Color, roughness: float) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.albedo_texture = _grid_texture
	mat.roughness = roughness
	mat.metallic_specular = 0.3
	mat.uv1_triplanar = true
	mat.uv1_world_triplanar = true
	mat.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	return mat


func _build_environment() -> void:
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.25, 0.45, 0.80)
	sky_mat.sky_horizon_color = Color(0.70, 0.80, 0.90)
	sky_mat.ground_bottom_color = Color(0.20, 0.18, 0.16)
	sky_mat.ground_horizon_color = Color(0.70, 0.80, 0.90)
	var sky := Sky.new()
	sky.sky_material = sky_mat
	sky.radiance_size = Sky.RADIANCE_SIZE_64
	sky.process_mode = Sky.PROCESS_MODE_INCREMENTAL

	# Mini-PC budget: no SDFGI / SSAO / SSR / volumetric fog; glow on its
	# cheapest setting only so emissives (tail light, later lightbars) bloom.
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 0.9
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.glow_enabled = true
	env.glow_intensity = 0.5
	env.glow_bloom = 0.0
	env.glow_hdr_threshold = 1.1
	env.set_glow_level(0, 0.0)
	env.set_glow_level(1, 0.0)
	env.set_glow_level(2, 1.0)
	env.set_glow_level(3, 0.0)
	env.set_glow_level(4, 1.0)
	env.set_glow_level(5, 0.0)
	env.set_glow_level(6, 0.0)
	env.fog_enabled = true
	env.fog_density = 0.0012
	env.fog_light_color = Color(0.70, 0.80, 0.90)
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	_world.add_child(world_env)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-48.0, -35.0, 0.0)
	sun.light_energy = 1.2
	sun.shadow_enabled = true
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	sun.directional_shadow_max_distance = 110.0
	sun.directional_shadow_split_1 = 0.18
	sun.directional_shadow_blend_splits = false
	sun.shadow_bias = 0.06
	_world.add_child(sun)


func _build_base() -> void:
	_add_box("Ground", Vector3(0.0, -0.5, 0.0), Vector3(600.0, 1.0, 600.0), EBikeBody3D.SURFACE_DRY_ASPHALT)
	_add_label("SURFACE LANE", Vector3(-SURFACE_LANE_WIDTH * 0.5 - 1.5, 2.6, SURFACE_LANE_START_Z + 2.0), 96)


func _build_surface_lane() -> void:
	for s in EBikeBody3D.SURFACE_COUNT:
		var z0 := SURFACE_LANE_START_Z - SURFACE_LANE_PAD_LENGTH * s
		_add_pad("Lane_%s" % EBikeBody3D.get_surface_name(s),
				Vector3(0.0, 0.0, z0 - SURFACE_LANE_PAD_LENGTH * 0.5),
				Vector2(SURFACE_LANE_WIDTH, SURFACE_LANE_PAD_LENGTH), s)
		_add_label(SURFACE_LABELS[s], Vector3(-SURFACE_LANE_WIDTH * 0.5 - 1.5, 1.4, z0 - SURFACE_LANE_PAD_LENGTH * 0.5), 64)


func _build_surface_strips() -> void:
	const WIDTH := 24.0
	const LENGTH := 280.0
	for s in EBikeBody3D.SURFACE_COUNT:
		var x := 30.0 + WIDTH * (s + 0.5)
		_add_pad("Strip_%s" % EBikeBody3D.get_surface_name(s), Vector3(x, 0.0, -LENGTH * 0.5), Vector2(WIDTH, LENGTH), s)
		_add_label(SURFACE_LABELS[s], Vector3(x, 3.0, 4.0), 160)
		_add_label(SURFACE_LABELS[s], Vector3(x, 3.0, -LENGTH - 4.0), 160)


func _build_wheelie_strip() -> void:
	const X := -20.0
	_add_label("WHEELIE STRIP", Vector3(X, 3.0, 4.0), 140)
	var paint := _make_material(Color(0.78, 0.78, 0.74), 0.5)
	for i in 29:
		var z := -10.0 * i
		_add_visual_box(Vector3(X, 0.006, z), Vector3(6.0, 0.012, 0.25), paint)
		if i % 5 == 0 and i > 0:
			_add_label("%d m" % (i * 10), Vector3(X - 4.2, 1.0, z), 72)
	for side: float in [-3.0, 3.0]:
		_add_visual_box(Vector3(X + side, 0.006, -140.0), Vector3(0.15, 0.012, 280.0), paint)


func _build_slalom() -> void:
	const X := -40.0
	_add_label("SLALOM", Vector3(X, 3.0, 4.0), 140)
	var cone_mesh := CylinderMesh.new()
	cone_mesh.top_radius = 0.03
	cone_mesh.bottom_radius = 0.17
	cone_mesh.height = 0.5
	cone_mesh.radial_segments = 8
	cone_mesh.rings = 1
	var cone_mat := _make_material(Color(1.0, 0.42, 0.05), 0.6)
	cone_mat.albedo_texture = null
	# MultiMesh: 16 cones, one draw call.
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.mesh = cone_mesh
	mm.instance_count = 16
	for i in mm.instance_count:
		mm.set_instance_transform(i, Transform3D(Basis.IDENTITY, Vector3(X, 0.25, -20.0 - 12.0 * i)))
	var node := MultiMeshInstance3D.new()
	node.name = "SlalomCones"
	node.multimesh = mm
	node.material_override = cone_mat
	_world.add_child(node)


func _build_kicker() -> void:
	const X := -70.0
	const WIDTH := 5.0
	_add_label("KICKER / TABLETOP", Vector3(X, 3.5, -40.0), 140)
	# Curved take-off (7 m long, 1.4 m lip at ~22 deg), then a tabletop 0.4 m
	# below the lip so coming up short is a flat landing rather than a wall,
	# then a 12 m down-slope for clearing it properly.
	var profile := PackedVector2Array()
	for i in 15:
		var u := i / 14.0
		profile.append(Vector2(-7.0 * u, 1.4 * u * u))
	profile.append(Vector2(-7.0, 1.0))
	profile.append(Vector2(-16.0, 1.0))
	profile.append(Vector2(-28.0, 0.0))
	_add_profile("Kicker", Vector3(X, 0.0, -60.0), WIDTH, profile, EBikeBody3D.SURFACE_HARDPACK)


func _build_whoops() -> void:
	const X := -100.0
	const PITCH := 4.0
	const HEIGHT := 0.35
	_add_label("ROLLERS / WHOOPS", Vector3(X, 3.0, -34.0), 140)
	var profile := PackedVector2Array()
	var steps := 10 * 12
	for i in steps + 1:
		var d := PITCH * 10.0 * i / steps
		profile.append(Vector2(-d, HEIGHT * 0.5 * (1.0 - cos(TAU * d / PITCH))))
	_add_profile("Whoops", Vector3(X, 0.0, -40.0), 5.0, profile, EBikeBody3D.SURFACE_HARDPACK)


func _build_wood_ramp() -> void:
	const X := -130.0
	_add_label("WOOD RAMP", Vector3(X, 3.5, -34.0), 140)
	var profile := PackedVector2Array([
		Vector2(0.0, 0.0), Vector2(-5.0, 1.0), Vector2(-9.0, 1.0), Vector2(-15.0, 0.0),
	])
	_add_profile("WoodRamp", Vector3(X, 0.0, -40.0), 3.0, profile, EBikeBody3D.SURFACE_WOOD)


func _build_wet_patch() -> void:
	const X := -160.0
	_add_label("WET + PAINT", Vector3(X, 3.0, -14.0), 140)
	_add_pad("WetPatch", Vector3(X, 0.0, -50.0), Vector2(16.0, 60.0), EBikeBody3D.SURFACE_WET_ASPHALT)
	# Zebra crossing: painted stripes are their own (slippery) surface.
	for i in 8:
		_add_pad("ZebraStripe%d" % i, Vector3(X, 0.005, -40.0 - 1.2 * i), Vector2(12.0, 0.6), EBikeBody3D.SURFACE_PAINT_METAL)


# -------------------------------------------------------------- jump line ---

func _build_jump_line() -> void:
	var paint := _make_material(Color(0.78, 0.78, 0.74), 0.5)
	var mat := _materials[EBikeBody3D.SURFACE_HARDPACK]
	_add_label("JUMP LINE", Vector3(-222.0, 6.0, JUMP_FOOT_Z + JUMP_RUNUP + 6.0), 220)
	for key: String in JUMP_ORDER:
		var j: Dictionary = JUMPS[key]
		var sp: Dictionary = j.spec
		JumpKit.build(_world, "Jump_%s" % key, j.transform, sp, mat)
		var x: float = (j.foot as Vector3).x
		var half: float = float(sp.width) * 0.5
		# start line, lane edges along the run-up, sign by the take-off and at the start
		_add_visual_box(Vector3(x, 0.006, JUMP_FOOT_Z + JUMP_RUNUP), Vector3(2.0 * half, 0.012, 0.3), paint)
		for side: float in [-half, half]:
			_add_visual_box(Vector3(x + side, 0.006, JUMP_FOOT_Z + JUMP_RUNUP * 0.5), Vector3(0.12, 0.012, JUMP_RUNUP), paint)
		var sign_text := "%s\n%d km/h" % [j.title, roundi(float(j.approach_speed) * 3.6)]
		if key != "foam":
			sign_text += "  -  %.1f s air" % float(j.air_time)
		_add_label(sign_text, Vector3(x - half - 1.6, 3.2, JUMP_FOOT_Z + 1.0), 110)
		_add_label(sign_text, Vector3(x, 3.4, JUMP_FOOT_Z + JUMP_RUNUP + 3.0), 90)
	_build_foam_pit(JUMPS["foam"])


## Foam pit behind the foam ramp: an Area3D (group `foam_pit`, no collider the
## bike can hit) with a bed of foam blocks drawn in it. _physics_process()
## arrests the player's bike inside it and puts it back on the run-up.
func _build_foam_pit(j: Dictionary) -> void:
	_foam_box = j.pit
	var centre := _foam_box.get_center()
	_foam_area = Area3D.new()
	_foam_area.name = "FoamPit"
	_foam_area.add_to_group(&"foam_pit")
	_foam_area.position = centre
	_foam_area.collision_layer = 0
	_foam_area.collision_mask = 0xFFFFFFFF
	_foam_area.monitorable = false
	_foam_area.set_meta(&"respawn", j.run_start)
	var shape := BoxShape3D.new()
	shape.size = _foam_box.size
	var col := CollisionShape3D.new()
	col.shape = shape
	_foam_area.add_child(col)
	_world.add_child(_foam_area)
	# the bed: one dark slab (so nothing shows between the blocks) + two layers of blocks
	var slab_mat := StandardMaterial3D.new()
	slab_mat.albedo_color = Color(0.10, 0.16, 0.30)
	slab_mat.roughness = 1.0
	_add_visual_box(Vector3(centre.x, (FOAM_PIT_HEIGHT - 0.5) * 0.5, centre.z), Vector3(_foam_box.size.x - 0.1, FOAM_PIT_HEIGHT - 0.5, _foam_box.size.z - 0.1), slab_mat)
	const BLOCK := 0.62
	var nx := int(floor(_foam_box.size.x / BLOCK))
	var nz := int(floor(_foam_box.size.z / BLOCK))
	var block := BoxMesh.new()
	block.size = Vector3(BLOCK, BLOCK, BLOCK) * 0.93
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = block
	mm.instance_count = nx * nz
	var rng := RandomNumberGenerator.new()
	rng.seed = 77
	var shades: Array[Color] = [Color(0.20, 0.42, 0.85), Color(0.26, 0.52, 0.92), Color(0.14, 0.32, 0.72), Color(0.95, 0.78, 0.20)]
	for iz in nz:
		for ix in nx:
			var p := Vector3(_foam_box.position.x + (ix + 0.5) * _foam_box.size.x / nx, FOAM_PIT_HEIGHT - BLOCK * 0.5 - rng.randf() * 0.18,
					_foam_box.position.z + (iz + 0.5) * _foam_box.size.z / nz)
			var basis := Basis.from_euler(Vector3(rng.randf_range(-0.25, 0.25), rng.randf_range(-PI, PI), rng.randf_range(-0.25, 0.25)))
			mm.set_instance_transform(iz * nx + ix, Transform3D(basis, p))
			mm.set_instance_color(iz * nx + ix, shades[3] if rng.randf() < 0.08 else shades[rng.randi() % 3])
	var foam_mat := StandardMaterial3D.new()
	foam_mat.vertex_color_use_as_albedo = true
	foam_mat.roughness = 1.0
	var blocks := MultiMeshInstance3D.new()
	blocks.name = "FoamBlocks"
	blocks.multimesh = mm
	blocks.material_override = foam_mat
	_world.add_child(blocks)
	# padded walls on the three open sides (visual only: riding into the pit from the side is caught too)
	var wall_mat := StandardMaterial3D.new()
	wall_mat.albedo_color = Color(0.85, 0.30, 0.12)
	wall_mat.roughness = 0.8
	var wall_h := FOAM_PIT_HEIGHT - 0.25
	for side: float in [-1.0, 1.0]:
		_add_visual_box(Vector3(centre.x + side * (_foam_box.size.x * 0.5 + 0.12), wall_h * 0.5, centre.z), Vector3(0.24, wall_h, _foam_box.size.z + 0.48), wall_mat)
	_add_visual_box(Vector3(centre.x, wall_h * 0.5, _foam_box.position.z - 0.12), Vector3(_foam_box.size.x, wall_h, 0.24), wall_mat)


## Foam pit catch. While the player's bike is inside the pit volume its
## velocity and spin decay (time constant FOAM_ARREST_TAU at the top, shorter
## with depth) and gravity is carried by the foam, so it sinks about a metre
## and stops above the floor; crash
## detection is off for that time; whatever flight / trick the stunt detector
## was tracking is dropped without a verdict (no crash, no pay, an unbanked
## combo pot from before the jump is kept). After FOAM_RESPAWN_DELAY the bike
## is put back at the foam ramp's run-up start.
func _physics_process(delta: float) -> void:
	if _foam_area == null or get_tree().paused:
		return
	var inside := _foam_box.has_point(bike.global_position)
	if _foam_time < 0.0:
		if not inside:
			return
		_foam_time = 0.0
		_foam_crash_detection = bike.crash_detection
		bike.crash_detection = false
		# A stunt session (EventDirector) sets the pit's `scores` meta: the
		# flight then counts, graded as a sketchy landing.
		if scorer != null and bool(_foam_area.get_meta(&"scores", false)):
			scorer.catch_flight(true)
		else:
			_foam_drop_flight()
		hud.message = "FOAM PIT"
	_foam_time += delta
	if inside:
		# soft on top, firm further down: the bike never reaches the floor
		var depth := clampf((FOAM_PIT_HEIGHT - bike.global_position.y) / (FOAM_PIT_HEIGHT - 0.9), 0.0, 1.0)
		var k := exp(-delta * (1.0 + 7.0 * depth * depth) / FOAM_ARREST_TAU)
		bike.linear_velocity = bike.linear_velocity * k + Vector3.UP * 9.81 * delta
		bike.angular_velocity = bike.angular_velocity * k
		_foam_drop_flight()
	if _foam_time >= FOAM_RESPAWN_DELAY or (not inside and _foam_time > 0.1):
		var respawn := inside
		_foam_time = -1.0
		bike.crash_detection = _foam_crash_detection
		if respawn:
			foam_pit_respawn()


## Puts the bike on the foam ramp's run-up start (also clears a crash).
func foam_pit_respawn() -> void:
	var start: Vector3 = JUMPS["foam"].run_start
	bike.clear_crash()
	_foam_drop_flight()
	reset_bike(Transform3D(Basis.IDENTITY, start + Vector3.UP * (float(bike.get_spec().geo.com_height) + 0.03)))


func is_in_foam_pit() -> bool:
	return _foam_time >= 0.0


## The scorer holds air stunts until the landing verdict; a catch in the foam
## is no landing, so drop them (and the detector's flight) without any event.
func _foam_drop_flight() -> void:
	if scorer == null:
		return
	scorer.catch_flight(false)


# --------------------------------------------------------------- builders ---

## Flat pad whose top sits PAD_LIP above `center.y`. `size` is (x, z).
func _add_pad(pad_name: String, center: Vector3, size: Vector2, surface: int) -> StaticBody3D:
	const THICKNESS := 0.5
	return _add_box(pad_name, Vector3(center.x, center.y + PAD_LIP - THICKNESS * 0.5, center.z),
			Vector3(size.x, THICKNESS, size.y), surface)


func _add_box(box_name: String, center: Vector3, size: Vector3, surface: int) -> StaticBody3D:
	var body := _new_body(box_name, surface)
	body.position = center
	var shape := BoxShape3D.new()
	shape.size = size
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	var mesh := BoxMesh.new()
	mesh.size = size
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = _materials[surface]
	body.add_child(mi)
	return body


## Extrudes a (z, y) height profile across `width` (along X) into a ramp with
## a triangle-mesh collider. Profile z runs toward -Z (the riding direction);
## origin is the centre of the profile's first edge on the ground.
func _add_profile(profile_name: String, origin: Vector3, width: float, profile: PackedVector2Array, surface: int) -> StaticBody3D:
	var body := _new_body(profile_name, surface)
	body.position = origin
	var half := width * 0.5
	var faces := PackedVector3Array()
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i in profile.size() - 1:
		var a := profile[i]
		var b := profile[i + 1]
		var l0 := Vector3(-half, a.y, a.x)
		var r0 := Vector3(half, a.y, a.x)
		var l1 := Vector3(-half, b.y, b.x)
		var r1 := Vector3(half, b.y, b.x)
		# Top surface (or a vertical face where the profile steps).
		var out := Vector3.UP if absf(a.x - b.x) > 0.0001 else Vector3(0.0, 0.0, signf(b.y - a.y))
		_quad(st, faces, l0, r0, r1, l1, out)
		# Side skirts down to the ground.
		_quad(st, faces, l0, l1, Vector3(-half, 0.0, b.x), Vector3(-half, 0.0, a.x), Vector3.LEFT)
		_quad(st, faces, r0, r1, Vector3(half, 0.0, b.x), Vector3(half, 0.0, a.x), Vector3.RIGHT)
	var mi := MeshInstance3D.new()
	mi.mesh = st.commit()
	mi.material_override = _materials[surface]
	body.add_child(mi)
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = true
	shape.set_faces(faces)
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	return body


## Adds two triangles for the quad p0..p3 with the visible side facing `out`.
func _quad(st: SurfaceTool, faces: PackedVector3Array, p0: Vector3, p1: Vector3, p2: Vector3, p3: Vector3, out: Vector3) -> void:
	for tri: Array in [[p0, p1, p2], [p0, p2, p3]]:
		var a: Vector3 = tri[0]
		var b: Vector3 = tri[1]
		var c: Vector3 = tri[2]
		# Godot front faces wind clockwise: normal = (c - a) x (b - a).
		var n := (c - a).cross(b - a)
		if n.length_squared() < 1e-10:
			continue   # degenerate (skirt of a profile point on the ground)
		if n.dot(out) < 0.0:
			var tmp := b
			b = c
			c = tmp
			n = -n
		n = n.normalized()
		for v: Vector3 in [a, b, c]:
			st.set_normal(n)
			st.add_vertex(v)
			faces.append(v)


func _new_body(body_name: String, surface: int) -> StaticBody3D:
	var body := StaticBody3D.new()
	body.name = body_name
	body.collision_layer = LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", surface)
	_world.add_child(body)
	return body


func _add_visual_box(center: Vector3, size: Vector3, mat: Material) -> void:
	var mesh := BoxMesh.new()
	mesh.size = size
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.position = center
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_world.add_child(mi)


func _add_label(text: String, pos: Vector3, font_size: int) -> void:
	var label := Label3D.new()
	label.text = text
	label.position = pos
	label.font_size = font_size
	label.pixel_size = 0.01
	label.outline_size = font_size / 6
	label.billboard = BaseMaterial3D.BILLBOARD_FIXED_Y
	label.modulate = Color(1, 1, 1)
	label.outline_modulate = Color(0, 0, 0, 0.9)
	_world.add_child(label)

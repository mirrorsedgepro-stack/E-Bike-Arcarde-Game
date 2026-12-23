class_name MapSession
extends Node3D
## Base class of a playable map scene: builds the world (subclass), then puts
## the player stack on it exactly as the testbed does - bike, rider input,
## chase camera, HUD, VFX director, haptics/audio feedback - and exposes the
## pieces under the same names Testbed uses:
##
##   bike, rider_input, chase_camera, hud, vfx, spawn_transform, reset_bike()
##
## Other systems attach after `session_ready` (or right after add_child(), the
## stack is complete when _ready() returns):
##
##   var map := MapRegistry.get_map(&"tokyo").instantiate() as MapSession
##   map.session_ready.connect(func(s: MapSession) -> void:
##       s.add_child(StuntScorer.new())            # finds the bike by group
##       s.bike.add_child(RiderRig.new())
##       garage.apply_to_bike(s.bike))
##   add_child(map)
##
## Subclasses override _build_world() (add everything under `world`, give every
## StaticBody3D the `surface` meta) and _pick_spawn().

signal session_ready(session: MapSession)
## Emitted after every reset/teleport (spawn, reset key, fall-through rescue).
signal bike_reset(transform: Transform3D)

const LAYER_WORLD := 1
const BIKE_SCENE := "res://bike/player_bike.tscn"

## Build the player stack in _ready(). Turn off for a server / AI-only world.
@export var spawn_player := true
## Below this height the bike is put back on its spawn (fell off the world).
@export var kill_height := -25.0
## State of charge applied after a reset (a 100 % pack has no regen).
@export_range(0.05, 1.0, 0.01) var reset_state_of_charge := 0.95

var map_def: MapDef
var world: Node3D
var bike: EBikeBody3D
var rider_input: RiderInput
var chase_camera: ChaseCamera
var hud: BikeHud
var vfx: VfxDirector
var feedback: Node
var spawn_transform := Transform3D.IDENTITY
## Why the map is showing a fallback (empty = fully loaded).
var asset_note := ""

var _note_label: Label
var _rescue_cooldown := 0.0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	world = Node3D.new()
	world.name = "World"
	world.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(world)
	_build_world()
	if spawn_player:
		_assemble_player()
		spawn_transform = _spawn_on_ground(_pick_spawn())
		place_bike(spawn_transform)
	if not asset_note.is_empty():
		_show_note(asset_note)
	session_ready.emit(self)


# ------------------------------------------------------------- overrides ---

## Add the level under `world`.
func _build_world() -> void:
	pass


## Where the bike starts: origin on the ground, -Z = riding direction.
func _pick_spawn() -> Transform3D:
	return Transform3D.IDENTITY


# ------------------------------------------------------------ player stack ---

func _assemble_player() -> void:
	if not ClassDB.class_exists(&"EBikeBody3D") or not ResourceLoader.exists(BIKE_SCENE):
		asset_note = "The native bike extension is missing: run scripts/build.sh"
		return
	bike = (load(BIKE_SCENE) as PackedScene).instantiate() as EBikeBody3D
	bike.name = "Bike"
	bike.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(bike)

	rider_input = RiderInput.new()
	rider_input.name = "RiderInput"
	rider_input.process_mode = Node.PROCESS_MODE_PAUSABLE
	rider_input.bike_path = NodePath("../Bike")
	add_child(rider_input)

	chase_camera = ChaseCamera.new()
	chase_camera.name = "ChaseCamera"
	chase_camera.far = 1600.0
	chase_camera.process_mode = Node.PROCESS_MODE_PAUSABLE
	chase_camera.target_path = NodePath("../Bike")
	add_child(chase_camera)
	chase_camera.current = true

	hud = BikeHud.new()
	hud.name = "HUD"
	hud.bike_path = NodePath("../Bike")
	add_child(hud)

	vfx = VfxDirector.new()
	vfx.name = "Vfx"
	vfx.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(vfx)
	hud.vfx = vfx

	if ClassDB.class_exists(&"EBikeFeedback"):
		feedback = ClassDB.instantiate(&"EBikeFeedback")
		feedback.name = "Feedback"
		add_child(feedback)
		feedback.add_child(HapticsGate.new())   # pad stays still unless a player is using it (res://feedback/haptics_gate.gd)
		# Landing verdict, grind and rail-kink haptics (res://feedback/feel_events.gd).
		var feel := FeelEvents.new()
		feel.name = "FeelEvents"
		add_child(feel)
	GameAudio.install(self)   # sound director (res://audio); null and silent when headless / on a server
	bike.crashed.connect(_on_bike_crashed)


## Teleport without the crash-clearing reset (used for the first placement).
func place_bike(xf: Transform3D) -> void:
	if bike == null:
		return
	bike.global_transform = xf
	bike.reset_physics_interpolation()
	if chase_camera != null:
		chase_camera.snap()
	_after_reset(xf)


func reset_bike(xf: Transform3D) -> void:
	if bike == null:
		return
	bike.reset_bike(xf)
	if hud != null:
		hud.message = ""
	await _after_reset(xf)


func _after_reset(xf: Transform3D) -> void:
	# The teleport lands on the next physics tick.
	await get_tree().physics_frame
	await get_tree().physics_frame
	if not is_instance_valid(bike):
		return
	if bike.has_method(&"set_state_of_charge"):
		bike.set_state_of_charge(reset_state_of_charge)
	if chase_camera != null:
		chase_camera.snap()
	bike_reset.emit(xf)


func _unhandled_input(event: InputEvent) -> void:
	if bike == null:
		return
	if _pressed(event, &"pause"):
		get_tree().paused = not get_tree().paused
		if hud != null:
			hud.message = "PAUSED" if get_tree().paused else ""
	elif _pressed(event, &"reset_to_spawn"):
		reset_bike(spawn_transform)
	elif _pressed(event, &"reset_bike"):
		reset_bike(upright_here())
	elif _pressed(event, &"next_bike"):
		bike.preset = ((bike.preset + 1) % EBikeBody3D.PRESET_COUNT) as EBikeBody3D.Preset
		bike.rebuild()
		if hud != null and hud.has_method(&"refresh_bike_name"):
			hud.refresh_bike_name()
		spawn_transform = _spawn_on_ground(_pick_spawn())
		reset_bike(upright_here())


static func _pressed(event: InputEvent, action: StringName) -> bool:
	return InputMap.has_action(action) and event.is_action_pressed(action)


func _physics_process(delta: float) -> void:
	if bike == null:
		return
	_rescue_cooldown = maxf(0.0, _rescue_cooldown - delta)
	if bike.global_position.y < kill_height and _rescue_cooldown <= 0.0:
		_rescue_cooldown = 1.0
		reset_bike(spawn_transform)


## Height of the ground under `pos` (world layer), or `fallback`.
func ground_height(pos: Vector3, fallback := 0.0) -> float:
	var query := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * 30.0, pos + Vector3.DOWN * 200.0, LAYER_WORLD)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	return hit.position.y if not hit.is_empty() else fallback


## Upright at the bike's current position and heading, on whatever is below.
func upright_here() -> Transform3D:
	var pos := bike.global_position
	var heading := -bike.global_transform.basis.z
	heading.y = 0.0
	heading = heading.normalized() if heading.length_squared() > 0.001 else Vector3.FORWARD
	var query := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * 3.0, pos + Vector3.DOWN * 80.0, LAYER_WORLD)
	var hit := get_world_3d().direct_space_state.intersect_ray(query)
	var ground_y: float = hit.position.y if not hit.is_empty() else spawn_transform.origin.y - _com_height()
	return Transform3D(Basis.looking_at(heading, Vector3.UP), Vector3(pos.x, ground_y + _com_height() + 0.05, pos.z))


func _com_height() -> float:
	return float(bike.get_spec().geo.com_height) if bike != null else 0.6


## `ground` is a transform ON the ground; returns the bike body transform.
func _spawn_on_ground(ground: Transform3D) -> Transform3D:
	var out := ground
	out.origin.y += _com_height() + 0.03
	return out


func _on_bike_crashed(_reason: int) -> void:
	pass   # the HUD shows the reason; the rider resets when ready


# ------------------------------------------------------------ world tools ---

## StaticBody3D on the world layer carrying the `surface` meta the bike's
## ground rays read (EBikeBody3D.SURFACE_*).
func new_static_body(body_name: String, surface: int, parent: Node = null) -> StaticBody3D:
	var body := StaticBody3D.new()
	body.name = body_name
	body.collision_layer = LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", surface)
	(parent if parent != null else world).add_child(body)
	return body


func add_box_shape(body: StaticBody3D, center: Vector3, size: Vector3) -> CollisionShape3D:
	var shape := BoxShape3D.new()
	shape.size = size
	var col := CollisionShape3D.new()
	col.shape = shape
	col.position = center
	body.add_child(col)
	return col


func add_trimesh_shape(body: StaticBody3D, faces: PackedVector3Array) -> CollisionShape3D:
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = true
	shape.set_faces(faces)
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	return col


## Cheap outdoor lighting for the mini PC: procedural sky, one sun with two
## shadow splits, depth fog. `preset`: "day", "dusk" or "night".
func build_environment(preset := "day", fog_density := 0.0012, shadow_distance := 110.0) -> WorldEnvironment:
	var night := preset == "night"
	var dusk := preset == "dusk"
	var sky_mat := ProceduralSkyMaterial.new()
	var horizon := Color(0.70, 0.80, 0.90)
	if dusk:
		sky_mat.sky_top_color = Color(0.16, 0.20, 0.42)
		horizon = Color(0.95, 0.55, 0.35)
	elif night:
		sky_mat.sky_top_color = Color(0.01, 0.012, 0.03)
		horizon = Color(0.05, 0.06, 0.10)
	else:
		sky_mat.sky_top_color = Color(0.25, 0.45, 0.80)
	sky_mat.sky_horizon_color = horizon
	sky_mat.ground_bottom_color = Color(0.20, 0.18, 0.16) if not night else Color(0.01, 0.01, 0.012)
	sky_mat.ground_horizon_color = horizon
	var sky := Sky.new()
	sky.sky_material = sky_mat
	sky.radiance_size = Sky.RADIANCE_SIZE_64
	sky.process_mode = Sky.PROCESS_MODE_INCREMENTAL

	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 0.9 if not night else 2.5
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.glow_enabled = true
	env.glow_intensity = 0.5 if not night else 0.9
	env.glow_bloom = 0.0
	env.glow_hdr_threshold = 1.1 if not night else 0.8
	for level in 7:
		env.set_glow_level(level, 1.0 if level == 2 or level == 4 else 0.0)
	env.fog_enabled = true
	env.fog_density = fog_density
	env.fog_light_color = horizon
	env.fog_sky_affect = 0.2
	var world_env := WorldEnvironment.new()
	world_env.name = "Environment"
	world_env.environment = env
	world.add_child(world_env)

	var sun := DirectionalLight3D.new()
	sun.name = "Sun"
	sun.rotation_degrees = Vector3(-48.0, -35.0, 0.0) if not dusk else Vector3(-14.0, -70.0, 0.0)
	sun.light_energy = 1.2 if not night else 0.08
	sun.light_color = Color(1.0, 0.97, 0.92) if not dusk else Color(1.0, 0.70, 0.45)
	sun.shadow_enabled = not night
	sun.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_2_SPLITS
	sun.directional_shadow_max_distance = shadow_distance
	sun.directional_shadow_split_1 = 0.18
	sun.directional_shadow_blend_splits = false
	sun.shadow_bias = 0.06
	world.add_child(sun)
	return world_env


func _show_note(text: String) -> void:
	if hud != null:
		hud.message = text
	if _note_label == null:
		var layer := CanvasLayer.new()
		layer.name = "MapNote"
		layer.layer = 20
		add_child(layer)
		_note_label = Label.new()
		_note_label.set_anchors_and_offsets_preset(Control.PRESET_TOP_WIDE)
		_note_label.offset_top = 12.0
		_note_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		_note_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		_note_label.add_theme_font_size_override(&"font_size", 20)
		_note_label.add_theme_color_override(&"font_color", Color(1.0, 0.85, 0.3))
		_note_label.add_theme_color_override(&"font_outline_color", Color(0, 0, 0))
		_note_label.add_theme_constant_override(&"outline_size", 6)
		layer.add_child(_note_label)
	_note_label.text = text
	push_warning("MapSession: " + text)

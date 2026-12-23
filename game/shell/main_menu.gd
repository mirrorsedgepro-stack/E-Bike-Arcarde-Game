class_name MainMenu
extends Node3D
## The game's front end and the project's main scene.
##
##   Continue      the last map of the most recently played save slot
##   Play          map select -> loading screen -> map launcher
##   Events        every event with medal targets and bests; starts one
##   Multiplayer   the LAN browser; a chosen server is joined through the
##                 existing flow (the map starts, LivingWorld connects and runs
##                 the map picker / mode picker)
##   Garage        the garage of the active slot (the turntable shows its bike)
##   Settings      graphics, audio, gameplay, HUD, controls
##   Help          how every mechanic works; "Play the tutorial"
##   Save slot     the three slots
##   Quit
##
## Background: the active bike on a slowly orbited turntable - one bike, one
## floor disc, one shadowed light, no post-processing (cheap on a 680M).
##
## Command line: `-- --map=<id>` skips the menu (straight to the launcher),
## `-- --menu` or nothing shows it. `--no-first-run` skips the first-run flow.

const ORBIT_SPEED := 0.14          ## rad / s
const ORBIT_RADIUS := 4.3
const ORBIT_HEIGHT := 1.25

var home: MenuHome
var slot_picker: SlotPicker
var map_select: MapSelect
var settings: SettingsScreen
var first_run: FirstRun
var events: EventsScreen
var help: HelpScreen
var browser: LanBrowser
var garage: Garage
var garage_menu: GarageMenu
var bike: Node3D
var _bike_serial := 0
var camera: Camera3D
## False: the first-run flow is not started automatically (tests drive it).
var auto_first_run := true

var _ui: CanvasLayer
var _browser_shade: ColorRect
var _orbit := 0.6
var _toast: Label
var _toast_t := 0.0


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	var args := OS.get_cmdline_user_args()
	if not Shell.boot_handled:
		Shell.boot_handled = true
		if Shell.boot_target(args, false) == "map":
			get_tree().change_scene_to_file.call_deferred(Shell.LAUNCHER_SCENE)
			return
	get_tree().paused = false
	GameAudio.install()   # sound director: menu music + UI sounds (null and silent when headless)
	_build_background()
	_build_ui()
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null:
		save.connect(&"loaded", _on_save_loaded)
	_update_continue()
	home.open()
	var gs := get_node_or_null(^"/root/GameSettings")
	var request := Shell.menu_request
	Shell.menu_request = ""
	if auto_first_run and not args.has("--no-first-run") and gs != null and not bool(gs.call(&"get_value", "first_run_done")):
		_open_first_run.call_deferred()
	elif request == "multiplayer":
		_open_browser.call_deferred()


# ----------------------------------------------------------- background ---

func _build_background() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.045, 0.055, 0.075)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.55, 0.62, 0.75)
	env.ambient_light_energy = 0.55
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	env.fog_enabled = true
	env.fog_light_color = Color(0.045, 0.055, 0.075)
	env.fog_density = 0.035
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)
	var key := DirectionalLight3D.new()
	key.rotation_degrees = Vector3(-42.0, 38.0, 0.0)
	key.light_energy = 1.5
	key.light_color = Color(1.0, 0.93, 0.84)
	key.shadow_enabled = true
	key.directional_shadow_mode = DirectionalLight3D.SHADOW_ORTHOGONAL
	key.directional_shadow_max_distance = 14.0
	add_child(key)
	var rim := OmniLight3D.new()
	rim.position = Vector3(-2.6, 2.2, -2.8)
	rim.light_color = Color(1.0, 0.55, 0.15)
	rim.light_energy = 2.2
	rim.omni_range = 7.0
	add_child(rim)
	# The bike's wheels are ray casts: give them a floor to stand on.
	var floor_body := StaticBody3D.new()
	floor_body.collision_layer = 1
	var floor_shape := CollisionShape3D.new()
	var floor_box := BoxShape3D.new()
	floor_box.size = Vector3(8.0, 0.5, 8.0)
	floor_shape.shape = floor_box
	floor_shape.position = Vector3(0.0, -0.25, 0.0)
	floor_body.add_child(floor_shape)
	add_child(floor_body)
	var floor_mesh := CylinderMesh.new()
	floor_mesh.top_radius = 3.2
	floor_mesh.bottom_radius = 3.2
	floor_mesh.height = 0.12
	floor_mesh.radial_segments = 48
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.11, 0.12, 0.14)
	floor_mat.roughness = 0.55
	floor_mat.metallic = 0.2
	var floor_node := MeshInstance3D.new()
	floor_node.mesh = floor_mesh
	floor_node.material_override = floor_mat
	floor_node.position.y = -0.06
	add_child(floor_node)
	var ring := TorusMesh.new()
	ring.inner_radius = 3.16
	ring.outer_radius = 3.22
	ring.rings = 64
	ring.ring_segments = 6
	var ring_mat := StandardMaterial3D.new()
	ring_mat.albedo_color = ShellTheme.COL_FOCUS
	ring_mat.emission_enabled = true
	ring_mat.emission = ShellTheme.COL_FOCUS
	ring_mat.emission_energy_multiplier = 1.4
	var ring_node := MeshInstance3D.new()
	ring_node.mesh = ring
	ring_node.material_override = ring_mat
	add_child(ring_node)

	garage = Garage.new()
	garage.name = "Garage"
	add_child(garage)
	_build_bike()
	camera = Camera3D.new()
	camera.fov = 42.0
	camera.h_offset = -0.95            # the bike sits right of the menu column
	add_child(camera)
	camera.current = true
	_place_camera()


# The player's bike as a prop: the real PlayerBike scene with its rider, let
# down onto the turntable for a few physics frames and then frozen upright,
# so it is drawn exactly like in the game but never ridden.
func _build_bike() -> void:
	_bike_serial += 1
	if bike != null:
		bike.queue_free()
		bike = null
	if not ClassDB.class_exists(&"EBikeBody3D") or not ResourceLoader.exists(MapSession.BIKE_SCENE):
		return
	var packed := load(MapSession.BIKE_SCENE) as PackedScene
	if packed == null:
		return
	bike = packed.instantiate() as Node3D
	if bike == null:
		return
	add_child(bike)
	if garage != null and garage.get_active_bike_id() != &"":
		garage.apply_to_bike(bike)
	var rig := RiderRig.new()
	rig.foot_down_when_stopped = false
	rig.auto_leg_out = false
	bike.add_child(rig)
	_settle_bike(bike, rig, _bike_serial)


func _settle_bike(prop: Node3D, rig: RiderRig, serial: int) -> void:
	var spec: Variant = prop.call(&"get_spec")
	var com := 0.6
	if spec is Dictionary and (spec as Dictionary).get("geo") is Dictionary:
		com = float(((spec as Dictionary).geo as Dictionary).get("com_height", com))
	prop.visible = false
	prop.call(&"reset_bike", Transform3D(Basis.IDENTITY, Vector3(0.0, com + 0.02, 0.0)))
	for i: int in 30:
		await get_tree().physics_frame
		if serial != _bike_serial or not is_instance_valid(prop):
			return
	prop.set(&"freeze", true)
	# Stand it straight, wheels on the floor.
	var lift := 0.0
	for w: int in 2:
		var axle: Vector3 = (prop.call(&"get_wheel_transform", w) as Transform3D).origin
		lift += (float(prop.call(&"get_wheel_radius", w)) - axle.y) * 0.5
	prop.global_transform = Transform3D(Basis.IDENTITY, Vector3(0.0, lift, 0.0))
	await get_tree().process_frame
	if serial != _bike_serial or not is_instance_valid(prop):
		return
	rig.rebuild_mounts()
	rig.recover()
	for node: Node in prop.get_children():
		var placeholder := node.get_node_or_null(^"Rider") as Node3D
		if placeholder != null:
			placeholder.visible = false
	prop.visible = true


func _place_camera() -> void:
	if camera == null:
		return
	var target := Vector3(0.0, 0.85, 0.0)
	camera.position = target + Vector3(sin(_orbit) * ORBIT_RADIUS, ORBIT_HEIGHT - 0.62, cos(_orbit) * ORBIT_RADIUS)
	camera.look_at(target, Vector3.UP)


func _process(delta: float) -> void:
	_orbit = fmod(_orbit + ORBIT_SPEED * delta, TAU)
	_place_camera()
	if _toast_t > 0.0:
		_toast_t -= delta
		if _toast_t <= 0.0 and _toast != null:
			_toast.text = ""


# ------------------------------------------------------------------- ui ---

func _build_ui() -> void:
	_ui = CanvasLayer.new()
	_ui.name = "Ui"
	_ui.layer = 10
	add_child(_ui)
	home = MenuHome.new()
	home.name = "Home"
	_ui.add_child(home)
	home.chosen.connect(_on_home_chosen)
	_toast = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_WARN, HORIZONTAL_ALIGNMENT_CENTER)
	_toast.set_anchors_and_offsets_preset(Control.PRESET_CENTER_BOTTOM)
	_toast.offset_left = -600
	_toast.offset_right = 600
	_toast.offset_top = -90
	_toast.offset_bottom = -50
	_ui.add_child(_toast)
	slot_picker = SlotPicker.new()
	slot_picker.name = "SlotPicker"
	_ui.add_child(slot_picker)
	map_select = MapSelect.new()
	map_select.name = "MapSelect"
	_ui.add_child(map_select)
	map_select.map_chosen.connect(_on_map_chosen)
	settings = SettingsScreen.new()
	settings.name = "Settings"
	_ui.add_child(settings)
	events = EventsScreen.new()
	events.name = "Events"
	_ui.add_child(events)
	events.event_chosen.connect(_on_event_chosen)
	help = HelpScreen.new()
	help.name = "Help"
	_ui.add_child(help)
	help.tutorial_requested.connect(start_tutorial)
	first_run = FirstRun.new()
	first_run.name = "FirstRun"
	_ui.add_child(first_run)
	first_run.tutorial_requested.connect(start_tutorial)
	garage_menu = GarageMenu.new()
	garage_menu.name = "GarageMenu"
	garage_menu.garage = garage
	add_child(garage_menu)
	garage_menu.closed.connect(_on_garage_closed)


func toast(text: String, seconds := 3.5) -> void:
	if _toast != null:
		_toast.text = text
		_toast_t = seconds


func _save() -> Node:
	return get_node_or_null(^"/root/SaveGame")


func _on_home_chosen(id: String) -> void:
	if home.covered:
		return
	match id:
		"continue":
			continue_game()
		"play":
			home.cover_with(map_select)
			map_select.open()
		"events":
			home.cover_with(events)
			events.open()
		"help":
			home.cover_with(help)
			help.open()
		"multiplayer":
			_open_browser()
		"garage":
			home.cover_with(garage_menu)
			garage_menu.open()
		"settings":
			home.cover_with(settings)
			settings.open()
		"slots":
			home.cover_with(slot_picker)
			slot_picker.open()
		"quit":
			Shell.quit_game(get_tree())


## What Continue would start: { slot, map, env } ({} = nothing to continue).
## The most recently played slot; a slot without a (still installed) last map
## gives map "".
func continue_target() -> Dictionary:
	var save := _save()
	if save == null or not save.has_method(&"slot_summary"):
		return {}
	var best := {}
	for n: int in range(1, int(save.get(&"SLOT_COUNT")) + 1):
		var s: Dictionary = save.call(&"slot_summary", n)
		if str(s.status) != "ok":
			continue
		if best.is_empty() or int(s.last_played) > int(best.last_played) or (int(s.last_played) == int(best.last_played) and bool(s.active)):
			best = s
	if best.is_empty():
		return {}
	var map := str(best.last_map)
	if not MapSwitch.is_installed(StringName(map)):
		map = ""
	return {"slot": int(best.slot), "map": map}


func _update_continue() -> void:
	var t := continue_target()
	var note := ""
	if not t.is_empty() and not str(t.map).is_empty():
		note = "    %s" % MapRegistry.get_map(StringName(str(t.map))).title
	home.set_continue_note(note)


func continue_game() -> void:
	var t := continue_target()
	var save := _save()
	if t.is_empty() or save == null:
		return
	save.call(&"select_slot", int(t.slot))
	if str(t.map).is_empty():
		home.cover_with(map_select)       # nothing ridden yet on this slot: choose a map
		map_select.open()
		return
	Shell.launch_map(get_tree(), StringName(str(t.map)), str(save.call(&"last_env")))


func _on_map_chosen(id: String, env: String) -> void:
	if not Shell.launch_map(get_tree(), StringName(id), env):
		toast("%s could not be started." % id)


func _on_event_chosen(row: Dictionary) -> void:
	if not EventsAdapter.launch(get_tree(), row):
		toast("%s could not be started." % str(row.get("title", "The event")))


## Leaves the menu for the tutorial yard (first run, Help screen).
func start_tutorial() -> void:
	Shell.launch_tutorial(get_tree())


func _on_garage_closed() -> void:
	var save := _save()
	if save != null:
		save.call(&"save_if_dirty")
	_build_bike()
	home._refresh()


func _on_save_loaded() -> void:
	# Another slot: its garage (the Garage node reloads itself first) and summary.
	_build_bike.call_deferred()
	_update_continue.call_deferred()


func _open_first_run() -> void:
	if first_run.is_open():
		return
	home.cover_with(first_run)
	first_run.open()


# ---------------------------------------------------------- multiplayer ---

func _open_browser() -> void:
	if browser == null:
		_browser_shade = ColorRect.new()
		_browser_shade.color = Color(0, 0, 0, 0.6)
		_browser_shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		_ui.add_child(_browser_shade)
		browser = LanBrowser.new()
		browser.name = "LanBrowser"
		browser.visible = false
		browser.theme = ShellTheme.control_theme()
		_ui.add_child(browser)
		browser.closed.connect(_close_browser)
		browser.connect_requested.connect(_on_connect_requested)
	var gs := get_node_or_null(^"/root/GameSettings")
	var name_edit := browser.get(&"_name") as LineEdit
	if name_edit != null and gs != null and name_edit.text.is_empty():
		var saved := str(gs.call(&"get_value", "player_name"))
		name_edit.text = saved if not saved.is_empty() else OS.get_environment("EBIKE_PLAYER_NAME")
	home.cover_with(browser)
	_browser_shade.visible = true
	browser.visible = true


func _close_browser() -> void:
	if browser != null:
		browser.visible = false
		_browser_shade.visible = false


## The browser asked to join a server: start a map that can host the LAN
## client (the server's own map when it is installed here) and let the
## existing join flow run once it is up.
func _on_connect_requested(address: String, port: int) -> void:
	var server_map := ""
	var lobby := false
	for s: Variant in browser.listener.sorted_servers():
		if s is Dictionary and str(s.get("ip", "")) == address and int(s.get("port", 0)) == port:
			server_map = str(s.get("map", ""))
			lobby = bool(s.get("lobby", false))
	if not lobby and not server_map.is_empty() and MapRegistry.has_map(StringName(server_map)) and not MapSwitch.is_installed(StringName(server_map)):
		browser.show_error(JoinFlow.missing_text(server_map))
		return
	var save := _save()
	var map := Shell.join_map("" if lobby else server_map, str(save.call(&"last_map")) if save != null and save.has_method(&"last_map") else "")
	if map.is_empty():
		browser.show_error("No installed map can join a LAN game on this machine.")
		return
	var name_edit := browser.get(&"_name") as LineEdit
	var player := name_edit.text.strip_edges() if name_edit != null else ""
	var gs := get_node_or_null(^"/root/GameSettings")
	if gs != null and not player.is_empty():
		gs.call(&"set_value", "player_name", player)
	_close_browser()
	Shell.launch_map(get_tree(), StringName(map), "", {"ip": address, "port": port, "name": player})

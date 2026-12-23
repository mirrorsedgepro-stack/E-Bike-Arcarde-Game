class_name RideControls
extends Node
## Everything a riding scene needs for keyboard + mouse (and the same things
## on a pad): the pause menu, the Controls & Sensitivity screen, photo / drone
## camera, the Spot Builder and the HUD prompts with device-aware glyphs.
##
##   var controls := RideControls.new()
##   add_child(controls)                 # LAST, so its _input runs first
##   controls.setup(bike, rider_input, chase_camera, world, "tokyo", handling, is_online)
##
## Modes: RIDE -> PAUSED (Esc / Start), DRONE (P / pad B), BUILDER (B / pad X).
##   * Offline, pause and the drone camera pause the scene tree; the builder
##     does not (physics queries must see freshly placed pieces): the rider's
##     inputs are zeroed and the bike is left standing.
##   * Online nothing ever pauses: the rider's inputs are zeroed instead.
## While another screen holds the pointer (garage, LAN browser, a picker),
## this node leaves Esc and its other keys alone.

signal mode_changed(mode: int)
## The pause menu's Garage / Map rows (the pause is already closed): the scene
## that owns a garage menu / ride map connects and opens it.
signal garage_requested
signal map_requested

enum { RIDE, PAUSED, DRONE, BUILDER }

const MENU_SCENE := "res://shell/main_menu.tscn"
## Gameplay actions swallowed while the drone / builder / pause menu is up.
const BLOCKED: Array[StringName] = [
	&"open_garage", &"next_bike", &"reset_bike", &"reset_to_spawn", &"toggle_handling", &"net_menu",
]
const RIDE_PROMPTS := [
	[&"throttle", "Throttle"], [&"front_brake", "Front brake"], [&"rear_brake", "Rear brake"],
	[&"body_back", "Wheelie"], [&"crouch", "Hop"], [&"stunt_modifier", "Stunt"],
	[&"power_map_up", "Power map"], [&"camera_cycle", "Camera"], [&"pause", "Pause, help"],
]
const BUILDER_PROMPTS := [
	[&"builder_place", "Place"], [&"builder_delete", "Delete"], [&"builder_rotate_right", "Rotate"],
	[&"builder_slope_align", "Slope align"], [&"builder_next_piece", "Next piece"], [&"spot_builder", "Done"],
]
## On a controller the builder's own button (X) is "delete" while it is open,
## so it is left with B (or Start) and the prompt says so.
const BUILDER_CLOSE_PAD := JOY_BUTTON_B
const DRONE_PROMPTS := [
	[&"throttle", "Fly"], [&"body_right", "Up"], [&"body_left", "Down"], [&"body_back", "Fast"], [&"drone_cam", "Back to the bike"],
]

var mode := RIDE
var bike: Node3D
var rider_input: RiderInput
var camera: ChaseCamera
var handling: HandlingControl
var is_online: Callable
var pause_menu: PauseMenu
var controls_menu: ControlsMenu
var settings_menu: SettingsScreen
var help_screen: HelpScreen
var builder: SpotBuilder
var prompts: InputPromptBar
## Seconds the riding prompts stay up after the scene starts / the device changes.
var ride_prompt_time := 9.0

var _toast: Label
var _toast_t := 0.0
var _prompt_t := 0.0
var _we_paused := false
var _input_was_enabled := true
var _drone_capture := 0
var _long_dev := -1                # pad whose View button is being held (back to spawn)
var _long_t := 0.0


func _init() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS


func setup(p_bike: Node3D, p_input: RiderInput, p_camera: ChaseCamera, world: Node3D, map_id: String,
		p_handling: HandlingControl = null, p_online: Callable = Callable()) -> void:
	bike = p_bike
	rider_input = p_input
	camera = p_camera
	handling = p_handling
	is_online = p_online

	var layer := CanvasLayer.new()
	layer.name = "RideControlsLayer"
	layer.layer = 40
	add_child(layer)
	prompts = InputPromptBar.new()
	# Top left: the bike HUD owns the bottom edge, perf and scoreboard the top right.
	prompts.set_anchors_preset(Control.PRESET_TOP_LEFT)
	prompts.offset_left = 28
	prompts.offset_top = 22
	layer.add_child(prompts)
	HudZones.register(prompts)
	_toast = Label.new()
	_toast.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_toast.offset_left = -500
	_toast.offset_right = 500
	_toast.offset_top = 132
	_toast.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_toast.add_theme_font_size_override(&"font_size", 26)
	_toast.add_theme_color_override(&"font_color", Color(1.0, 0.86, 0.35))
	_toast.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.8))
	_toast.add_theme_constant_override(&"outline_size", 6)
	_toast.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.add_child(_toast)

	pause_menu = PauseMenu.new()
	pause_menu.name = "PauseMenu"
	pause_menu.has_menu_scene = ResourceLoader.exists(MENU_SCENE)
	add_child(pause_menu)
	pause_menu.resumed.connect(resume)
	pause_menu.controls_requested.connect(_open_controls)
	pause_menu.handling_toggled.connect(_toggle_handling)
	pause_menu.settings_requested.connect(_open_settings)
	pause_menu.help_requested.connect(open_help)
	pause_menu.garage_requested.connect(func() -> void:
		resume()
		garage_requested.emit())
	pause_menu.map_requested.connect(func() -> void:
		resume()
		map_requested.emit())
	pause_menu.quit_to_menu.connect(_quit_to_menu)
	pause_menu.quit_to_desktop.connect(func() -> void: Shell.quit_game(get_tree()))
	controls_menu = ControlsMenu.new()
	controls_menu.name = "ControlsMenu"
	add_child(controls_menu)
	controls_menu.closed.connect(func() -> void:
		if settings_menu == null or not settings_menu.is_open():
			pause_menu.set_covered(false))
	settings_menu = SettingsScreen.in_layer(self)
	settings_menu.closed.connect(func() -> void: pause_menu.set_covered(false))
	help_screen = HelpScreen.in_layer(self)
	help_screen.closed.connect(func() -> void: pause_menu.set_covered(false))
	settings_menu.controls_requested.connect(func() -> void:
		settings_menu.cover_with(controls_menu)
		controls_menu.open())

	builder = SpotBuilder.new()
	builder.name = "SpotBuilder"
	builder.world = world
	builder.camera = camera
	builder.bike = bike
	builder.map_id = map_id
	builder.is_online = is_online
	add_child(builder)
	builder.refused.connect(toast)
	builder.closed.connect(func() -> void:
		if mode == BUILDER:
			_leave_mode())
	# Headless runs (tests, servers) and --no-spots never pull the player's saved spots in.
	if DisplayServer.get_name() != "headless" and not OS.get_cmdline_user_args().has("--no-spots"):
		builder.load_saved()

	if camera != null:
		camera.mode_changed.connect(func(m: int) -> void: toast("CAMERA: %s" % ChaseCamera.MODE_NAMES[m].to_upper()))
	if rider_input != null:
		rider_input.throttle_ceiling_changed.connect(func(c: float) -> void: toast("THROTTLE CEILING %d %%" % roundi(c * 100.0)))
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.device_changed.connect(func(_d: int) -> void: _show_prompts())
	_drone_capture = MouseCapture.capture(self, func() -> bool: return mode == DRONE, true)
	_show_prompts()


func _exit_tree() -> void:
	MouseCapture.drop(_drone_capture)
	if _we_paused and get_tree() != null:
		get_tree().paused = false


func online() -> bool:
	return is_online.is_valid() and bool(is_online.call())


## Shows a short message under the top of the screen.
func toast(text: String, seconds := 1.8) -> void:
	if _toast != null:
		_toast.text = text
		_toast_t = seconds


func _show_prompts() -> void:
	if prompts == null:
		return
	match mode:
		BUILDER:
			prompts.set_prompts(builder_prompts())
		DRONE:
			prompts.set_prompts(DRONE_PROMPTS)
		_:
			prompts.set_prompts(RIDE_PROMPTS)
			_prompt_t = ride_prompt_time
	prompts.visible = mode != PAUSED
	prompts.modulate.a = 1.0


## The builder's prompt row for the device in use: on a controller "Done" is B.
func builder_prompts() -> Array:
	var mgr := InputHub.manager()
	if mgr == null or mgr.is_kbm():
		return BUILDER_PROMPTS
	var list := BUILDER_PROMPTS.duplicate()
	var shapes: bool = mgr.device == mgr.PAD_SHAPES
	var names: Dictionary = mgr.PAD_BUTTON_SHAPES if shapes else mgr.PAD_BUTTON_LETTERS
	list[list.size() - 1] = [{"kind": "pad", "text": str(names[BUILDER_CLOSE_PAD]), "shape": str(mgr.PAD_BUTTON_GLYPH[BUILDER_CLOSE_PAD]), "shapes_pad": shapes}, "Done"]
	return list


func _process(delta: float) -> void:
	if _toast_t > 0.0:
		_toast_t -= delta
		if _toast_t <= 0.0:
			_toast.text = ""
	if mode == RIDE and prompts != null and prompts.visible:
		_prompt_t -= delta
		# Hidden under the garage and the full-screen map like the rest of the ride HUD.
		prompts.modulate.a = 0.0 if HudZones.is_covered(get_tree()) else clampf(_prompt_t, 0.0, 1.0)
		if _prompt_t <= 0.0:
			prompts.visible = false
	_poll_long_press(delta)
	if pause_menu != null and pause_menu.is_open() and handling != null:
		pause_menu.handling_text = "Handling: %s" % HandlingMode.title(handling.mode)


# -------------------------------------------------------------------- modes ---

func open_pause() -> void:
	if mode != RIDE:
		return
	_enter_mode(PAUSED, true)
	pause_menu.note = "Online: the game keeps running" if online() else ""
	pause_menu.handling_text = ("Handling: %s" % HandlingMode.title(handling.mode)) if handling != null and handling.managed else ""
	pause_menu.open()


func resume() -> void:
	if mode != PAUSED:
		return
	if controls_menu.is_open():
		controls_menu.close()
	if settings_menu != null and settings_menu.is_open():
		settings_menu.close()
	if help_screen != null and help_screen.is_open():
		help_screen.close()
	pause_menu.close()
	_leave_mode()


func toggle_drone() -> void:
	if mode == DRONE:
		camera.exit_drone()
		_leave_mode()
	elif mode == RIDE and camera != null:
		_enter_mode(DRONE, true)
		var mgr := InputHub.manager()
		if mgr != null:
			mgr.look_only = true
		camera.drone_wheel_fov = true
		camera.enter_drone()


func toggle_builder() -> void:
	if mode == BUILDER:
		builder.close()            # -> closed -> _leave_mode()
	elif mode == RIDE:
		if builder.open():
			_enter_mode(BUILDER, false)


func _enter_mode(p_mode: int, pause_tree: bool) -> void:
	mode = p_mode
	if rider_input != null:
		_input_was_enabled = rider_input.enabled
		rider_input.enabled = false
	if handling != null:
		handling.input_enabled = false
	if pause_tree and not online() and not get_tree().paused:
		get_tree().paused = true
		_we_paused = true
	_show_prompts()
	mode_changed.emit(mode)


func _leave_mode() -> void:
	mode = RIDE
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.look_only = false
	if _we_paused:
		get_tree().paused = false
		_we_paused = false
	if rider_input != null:
		rider_input.enabled = _input_was_enabled
	if handling != null and handling.managed:
		handling.input_enabled = true
	_show_prompts()
	mode_changed.emit(mode)


func _open_controls() -> void:
	pause_menu.set_covered(true)
	controls_menu.open()


## The "How to ride" screen over the pause menu (pauses first when riding).
## `page_id`: a HelpContent page ("power", "grind", ...), "" = where it was.
func open_help(page_id := "") -> void:
	if mode == RIDE:
		open_pause()
	if mode != PAUSED:
		return
	pause_menu.set_covered(true)
	if page_id.is_empty():
		help_screen.open()
	else:
		help_screen.open_page(page_id)


func _open_settings() -> void:
	pause_menu.set_covered(true)
	settings_menu.open()


func _toggle_handling() -> void:
	if handling != null:
		handling.set_mode((handling.mode + 1) % HandlingMode.COUNT, false)


func _quit_to_menu() -> void:
	resume()
	Shell.return_to_menu(get_tree())


# -------------------------------------------------------------------- input ---

## True while a screen this node does not own has the pointer (garage, LAN
## browser, pickers): their Esc is theirs.
func _foreign_menu_open() -> bool:
	if pause_menu.is_open() or controls_menu.is_open() or (settings_menu != null and settings_menu.is_open()) \
			or (help_screen != null and help_screen.is_open()):
		return false
	var mouse := MouseCapture.instance()
	return mouse != null and mouse.menu_open()


func _input(event: InputEvent) -> void:
	if pause_menu == null or not event.is_pressed() or event.is_echo():
		return
	if mode == RIDE:
		if _pad_ride_combo(event):
			get_viewport().set_input_as_handled()
		elif event.is_action(&"pause") and not _pad_combo(event) and not _foreign_menu_open() and not get_tree().paused:
			get_viewport().set_input_as_handled()
			open_pause()
		return
	if mode == BUILDER and event is InputEventJoypadButton:
		var button := (event as InputEventJoypadButton).button_index
		if button == BUILDER_CLOSE_PAD and not Input.is_action_pressed(&"stunt_modifier"):
			get_viewport().set_input_as_handled()
			toggle_builder()
			return
	# Not riding: gameplay keys must not reach the scene underneath.
	for action in BLOCKED:
		if InputMap.has_action(action) and event.is_action(action):
			get_viewport().set_input_as_handled()
			return
	if mode == PAUSED:
		return                                   # the menus read their own input
	if event.is_action(&"pause"):
		get_viewport().set_input_as_handled()
		if mode == DRONE:
			toggle_drone()
		else:
			toggle_builder()


func _unhandled_input(event: InputEvent) -> void:
	if pause_menu == null or not event.is_pressed() or event.is_echo() or mode == PAUSED:
		return
	if _pad_combo(event) or (mode == RIDE and (get_tree().paused or _foreign_menu_open())):
		return
	if event.is_action(&"drone_cam") and mode != BUILDER:
		get_viewport().set_input_as_handled()
		toggle_drone()
	elif event.is_action(&"spot_builder") and mode != DRONE:
		if mode == BUILDER and event is InputEventJoypadButton:
			return                               # the pad's X deletes while the builder is open; B / Start close it
		get_viewport().set_input_as_handled()
		toggle_builder()


## Controller combinations while riding (InputDeviceManager.PAD_COMBOS): R3 + X
## opens the map, R3 + B the garage. Each is sent on as the action the keyboard
## uses, so whoever owns the action (RideMap, MapGameplay) handles it as usual.
func _pad_ride_combo(event: InputEvent) -> bool:
	if not (event is InputEventJoypadButton):
		return false
	var e := event as InputEventJoypadButton
	if e.button_index == JOY_BUTTON_BACK and not Input.is_joy_button_pressed(e.device, JOY_BUTTON_RIGHT_STICK):
		_long_dev = e.device                     # a long press is "back to spawn" (_poll_long_press)
		_long_t = 0.0
		return false                             # the press itself stays the bike reset
	if not Input.is_joy_button_pressed(e.device, JOY_BUTTON_RIGHT_STICK) or get_tree().paused:
		return false
	for action: StringName in [&"toggle_map", &"open_garage"]:
		var combo: Dictionary = InputHub.manager().PAD_COMBOS[action] if InputHub.manager() != null else {}
		if int(combo.get("press", -1)) == e.button_index and InputMap.has_action(action):
			if action == &"open_garage" and _foreign_menu_open():
				return true
			_send_action(action)
			return true
	return false


func _send_action(action: StringName) -> void:
	for pressed: bool in [true, false]:
		var a := InputEventAction.new()
		a.action = action
		a.pressed = pressed
		Input.parse_input_event(a)


## View held for LONG_PRESS_S: back to the spawn point (the keyboard's
## Backspace). Not during an event, where holding View ends the event.
func _poll_long_press(delta: float) -> void:
	if _long_dev < 0:
		return
	var director := EventDirector.find(get_tree())
	if mode != RIDE or get_tree().paused or not Input.is_joy_button_pressed(_long_dev, JOY_BUTTON_BACK) \
			or (director != null and director.is_active()):
		_long_dev = -1
		return
	_long_t += delta
	var mgr := InputHub.manager()
	if _long_t >= (mgr.LONG_PRESS_S if mgr != null else 0.8):
		_long_dev = -1
		if InputMap.has_action(&"reset_to_spawn"):
			_send_action(&"reset_to_spawn")


# Pad face buttons mean something else while R1 / RB (tricks) or R3 (combos) is held.
static func _pad_combo(event: InputEvent) -> bool:
	if not (event is InputEventJoypadButton):
		return false
	return Input.is_action_pressed(&"stunt_modifier") or Input.is_joy_button_pressed(event.device, JOY_BUTTON_RIGHT_STICK)

extends Node
## Autoload `InputDeviceManager`: which device the player is using right now,
## what to call each action on it, the KB/M bindings + control settings, and
## the mouse pointer.
##
##   InputDeviceManager.device                      # KBM / PAD_LETTERS / PAD_SHAPES
##   InputDeviceManager.device_changed (signal)     # the instant it switches
##   InputDeviceManager.glyph(&"rear_brake")        # {kind, text, shape} for the active device
##   InputDeviceManager.label(&"rear_brake")        # "Space" / "LB" / "L1"
##   InputDeviceManager.bindings                    # InputBindings (remaps, settings, JSON)
##   InputDeviceManager.mouse                       # MouseCapture (the only owner of mouse_mode)
##   InputDeviceManager.take_look_delta()           # mouse motion for the camera this frame
##   InputDeviceManager.take_balance_delta()        # mouse motion for rider weight this tick
##
## Switching: any key or mouse button -> KB+M; mouse motion only once it adds
## up to `mouse_switch_px` within `mouse_switch_window_s` (sensor noise and a
## bumped desk do not flip the glyphs); any pad button, or a stick / trigger
## past `pad_switch_axis` -> that pad. PAD_SHAPES is chosen for pads whose
## reported name marks them as shape-button pads; everything else gets letters.
##
## Scripts run with `godot -s` have no autoloads: use InputDeviceManager via
## `InputHub.manager()` (null there) rather than the global name.

signal device_changed(device: int)
signal bindings_changed

const KBM := 0
const PAD_LETTERS := 1
const PAD_SHAPES := 2
const DEVICE_NAMES: PackedStringArray = ["KB+M", "Controller (A B X Y)", "Controller (shapes)"]

const SHAPE_PAD_HINTS: PackedStringArray = ["dualsense", "dualshock", "ps5", "ps4", "ps3", "playstation", "sony"]

const PAD_BUTTON_LETTERS := {
	JOY_BUTTON_A: "A", JOY_BUTTON_B: "B", JOY_BUTTON_X: "X", JOY_BUTTON_Y: "Y",
	JOY_BUTTON_BACK: "View", JOY_BUTTON_GUIDE: "Home", JOY_BUTTON_START: "Menu",
	JOY_BUTTON_LEFT_STICK: "L3", JOY_BUTTON_RIGHT_STICK: "R3",
	JOY_BUTTON_LEFT_SHOULDER: "LB", JOY_BUTTON_RIGHT_SHOULDER: "RB",
	JOY_BUTTON_DPAD_UP: "D-pad up", JOY_BUTTON_DPAD_DOWN: "D-pad down",
	JOY_BUTTON_DPAD_LEFT: "D-pad left", JOY_BUTTON_DPAD_RIGHT: "D-pad right",
	JOY_BUTTON_MISC1: "Share", JOY_BUTTON_TOUCHPAD: "Pad",
}
const PAD_BUTTON_SHAPES := {
	JOY_BUTTON_A: "Cross", JOY_BUTTON_B: "Circle", JOY_BUTTON_X: "Square", JOY_BUTTON_Y: "Triangle",
	JOY_BUTTON_BACK: "Create", JOY_BUTTON_GUIDE: "Home", JOY_BUTTON_START: "Options",
	JOY_BUTTON_LEFT_STICK: "L3", JOY_BUTTON_RIGHT_STICK: "R3",
	JOY_BUTTON_LEFT_SHOULDER: "L1", JOY_BUTTON_RIGHT_SHOULDER: "R1",
	JOY_BUTTON_DPAD_UP: "D-pad up", JOY_BUTTON_DPAD_DOWN: "D-pad down",
	JOY_BUTTON_DPAD_LEFT: "D-pad left", JOY_BUTTON_DPAD_RIGHT: "D-pad right",
	JOY_BUTTON_MISC1: "Mic", JOY_BUTTON_TOUCHPAD: "Touchpad",
}
## Glyph shape ids drawn by InputGlyph (ui/input_glyph.gd).
const PAD_BUTTON_GLYPH := {
	JOY_BUTTON_A: "face_down", JOY_BUTTON_B: "face_right", JOY_BUTTON_X: "face_left", JOY_BUTTON_Y: "face_up",
	JOY_BUTTON_LEFT_SHOULDER: "bumper", JOY_BUTTON_RIGHT_SHOULDER: "bumper",
	JOY_BUTTON_LEFT_STICK: "stick_click", JOY_BUTTON_RIGHT_STICK: "stick_click",
	JOY_BUTTON_DPAD_UP: "dpad_up", JOY_BUTTON_DPAD_DOWN: "dpad_down",
	JOY_BUTTON_DPAD_LEFT: "dpad_left", JOY_BUTTON_DPAD_RIGHT: "dpad_right",
}

@export var mouse_switch_px := 24.0
@export var mouse_switch_window_s := 0.25
@export_range(0.1, 1.0, 0.01) var pad_switch_axis := 0.5

## Controller inputs that are a combination or a long press, not one InputMap
## event: hold `hold` and press `press`, or keep `long` down for LONG_PRESS_S.
## glyph() / label() name them ("R3 + X", "Hold View"); the handlers are
## HandlingControl (handling), LivingWorld (LAN menu) and RideControls (map,
## garage, back to spawn). The ride's own buttons are untouched: R3 alone is
## still look back, View alone the bike reset.
const PAD_COMBOS := {
	&"toggle_handling": {"hold": JOY_BUTTON_RIGHT_STICK, "press": JOY_BUTTON_Y},
	&"toggle_map": {"hold": JOY_BUTTON_RIGHT_STICK, "press": JOY_BUTTON_X},
	&"open_garage": {"hold": JOY_BUTTON_RIGHT_STICK, "press": JOY_BUTTON_B},
	&"net_menu": {"hold": JOY_BUTTON_RIGHT_STICK, "press": JOY_BUTTON_START},
	&"reset_to_spawn": {"long": JOY_BUTTON_BACK},
}
const LONG_PRESS_S := 0.8

var device := KBM
## Joypad id of the last pad that was used (-1: none yet).
var pad_device := -1
## True once a real input event chose the device (before that it is a guess).
var confirmed := false
var bindings := InputBindings.new()
var mouse := MouseCapture.new()
## True (drone cam, builder look): all captured mouse motion is camera look.
var look_only := false
## File the bindings are loaded from / saved to.
var bindings_path := InputBindings.DEFAULT_PATH

var _mouse_travel := 0.0
var _mouse_travel_t := 0.0
var _look := Vector2.ZERO
var _balance := Vector2.ZERO


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	mouse.apply_to_os = DisplayServer.get_name() != "headless"
	var args := OS.get_cmdline_user_args()
	if not args.has("--input-defaults"):
		bindings.load_file(bindings_path)
		if bindings.load_status == "corrupt":
			push_warning("InputDeviceManager: %s is not readable, using the default controls" % bindings_path)
	bindings.apply()
	bindings.changed.connect(_on_bindings_changed)
	var pads := Input.get_connected_joypads()
	if not pads.is_empty():
		pad_device = pads[0]
		device = _pad_kind(pad_device)
	Input.joy_connection_changed.connect(_on_joy_connection)


func _on_bindings_changed() -> void:
	bindings.apply()
	bindings_changed.emit()


func save_bindings() -> bool:
	return bindings.save_file(bindings_path)


func is_kbm() -> bool:
	return device == KBM


func device_name() -> String:
	return DEVICE_NAMES[device]


## Forces the device (tests, screenshots).
func set_device(p_device: int, p_pad := -1) -> void:
	confirmed = true
	if p_pad >= 0:
		pad_device = p_pad
	if p_device == device:
		return
	device = p_device
	device_changed.emit(device)


func setting(key: String) -> Variant:
	return bindings.settings.get(key, InputBindings.SETTING_DEFAULTS.get(key))


# ------------------------------------------------------------------ events ---

func _input(event: InputEvent) -> void:
	observe(event)


## Feeds one event to the detector (also called directly by tests).
func observe(event: InputEvent) -> void:
	if event is InputEventKey:
		if (event as InputEventKey).pressed and not (event as InputEventKey).echo:
			# Esc always frees the pointer at once; whoever opens next decides again.
			if (event as InputEventKey).physical_keycode == KEY_ESCAPE or (event as InputEventKey).keycode == KEY_ESCAPE:
				mouse.force_visible()
			_switch(KBM, -1)
	elif event is InputEventMouseButton:
		if (event as InputEventMouseButton).pressed:
			_switch(KBM, -1)
	elif event is InputEventMouseMotion:
		var rel := (event as InputEventMouseMotion).relative
		if mouse.mode == MouseCapture.CAPTURED:
			if not look_only and bool(setting("mouse_balance")) and not Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
				_balance += rel
			else:
				_look += rel
		if device != KBM:
			var now := Time.get_ticks_msec() * 0.001
			if now - _mouse_travel_t > mouse_switch_window_s:
				_mouse_travel = 0.0
				_mouse_travel_t = now
			_mouse_travel += rel.length()
			if _mouse_travel >= mouse_switch_px:
				_switch(KBM, -1)
	elif event is InputEventJoypadButton:
		if (event as InputEventJoypadButton).pressed:
			_switch(_pad_kind(event.device), event.device)
	elif event is InputEventJoypadMotion:
		if absf((event as InputEventJoypadMotion).axis_value) >= pad_switch_axis:
			_switch(_pad_kind(event.device), event.device)


func _switch(p_device: int, p_pad: int) -> void:
	confirmed = true
	_mouse_travel = 0.0
	if p_pad >= 0:
		pad_device = p_pad
	if p_device != device:
		device = p_device
		device_changed.emit(device)


func _pad_kind(pad: int) -> int:
	var joy_name := Input.get_joy_name(pad).to_lower()
	for hint in SHAPE_PAD_HINTS:
		if joy_name.contains(hint):
			return PAD_SHAPES
	return PAD_LETTERS


func _on_joy_connection(pad: int, connected: bool) -> void:
	if not connected and pad == pad_device and device != KBM:
		var pads := Input.get_connected_joypads()
		if pads.is_empty():
			_switch(KBM, -1)
		else:
			_switch(_pad_kind(pads[0]), pads[0])


## Mouse motion (px) meant for the camera since the last call.
func take_look_delta() -> Vector2:
	var d := _look
	_look = Vector2.ZERO
	return d


## Mouse motion (px) meant for rider weight (Pro Mouse-Balance) since the last call.
func take_balance_delta() -> Vector2:
	var d := _balance
	_balance = Vector2.ZERO
	return d


## True while the mouse is acting as free-look (not as rider weight).
func mouse_is_look() -> bool:
	return look_only or not bool(setting("mouse_balance")) or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT)


# ------------------------------------------------------------ mouse pointer ---

func _process(_delta: float) -> void:
	mouse.paused = get_tree().paused
	var before := mouse.mode
	mouse.evaluate()
	if mouse.mode != before or mouse.mode != MouseCapture.CAPTURED:
		_look = Vector2.ZERO
		_balance = Vector2.ZERO


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_APPLICATION_FOCUS_OUT, NOTIFICATION_WM_WINDOW_FOCUS_OUT:
			mouse.focused = false
			mouse.force_visible()
		NOTIFICATION_APPLICATION_FOCUS_IN, NOTIFICATION_WM_WINDOW_FOCUS_IN:
			mouse.focused = true
		NOTIFICATION_WM_CLOSE_REQUEST:
			# The window's close button / Alt+F4: the engine quits by itself
			# (auto accept quit); save first and make sure the process ends.
			mouse.force_visible()
			var save := get_node_or_null(^"/root/SaveGame")
			if save != null and save.has_method(&"save_if_dirty"):
				save.call(&"save_if_dirty")
			ExitWatchdog.arm()
		NOTIFICATION_PREDELETE:
			if mouse != null:
				mouse.force_visible()


# ------------------------------------------------------------------ glyphs ---

## What to draw for `action` on `for_device` (default: the active one):
##   { kind: "key" | "mouse" | "pad" | "none", text: String, shape: String, shapes_pad: bool }
## kind "mouse": shape = "left" / "right" / "middle" / "side"; kind "pad":
## shape = one of PAD_BUTTON_GLYPH's values, "trigger_l/r", "stick_l/r" (+ "_up/_down/_left/_right").
func glyph(action: StringName, for_device := -1) -> Dictionary:
	var dev := device if for_device < 0 else for_device
	if dev == KBM:
		var spec := bindings.get_binding(action, 0)
		if spec.is_empty() and InputMap.has_action(action):
			for ev: InputEvent in InputMap.action_get_events(action):
				spec = InputBindings.event_to_spec(ev)
				if not spec.is_empty():
					break
		if spec.begins_with("mouse:"):
			var idx := int(spec.substr(6))
			var which := "left" if idx == 1 else ("right" if idx == 2 else ("middle" if idx == 3 else "side"))
			return {"kind": "mouse", "text": InputBindings.spec_label(spec), "shape": which, "shapes_pad": false}
		if spec.is_empty():
			return {"kind": "none", "text": "-", "shape": "", "shapes_pad": false}
		return {"kind": "key", "text": InputBindings.spec_label(spec), "shape": "", "shapes_pad": false}
	var shapes := dev == PAD_SHAPES
	if PAD_COMBOS.has(action):
		return {"kind": "key", "text": pad_combo_text(action, shapes), "shape": "", "shapes_pad": shapes}
	if InputMap.has_action(action):
		for ev: InputEvent in InputMap.action_get_events(action):
			if ev is InputEventJoypadButton:
				var b := (ev as InputEventJoypadButton).button_index
				var names: Dictionary = PAD_BUTTON_SHAPES if shapes else PAD_BUTTON_LETTERS
				var text := str(names.get(b, "Btn %d" % b))
				var side := "_l" if b == JOY_BUTTON_LEFT_SHOULDER or b == JOY_BUTTON_LEFT_STICK else "_r"
				var shape := str(PAD_BUTTON_GLYPH.get(b, "button"))
				if shape == "bumper" or shape == "stick_click":
					shape += side
				return {"kind": "pad", "text": text, "shape": shape, "shapes_pad": shapes}
			if ev is InputEventJoypadMotion:
				var m := ev as InputEventJoypadMotion
				match m.axis:
					JOY_AXIS_TRIGGER_LEFT:
						return {"kind": "pad", "text": "L2" if shapes else "LT", "shape": "trigger_l", "shapes_pad": shapes}
					JOY_AXIS_TRIGGER_RIGHT:
						return {"kind": "pad", "text": "R2" if shapes else "RT", "shape": "trigger_r", "shapes_pad": shapes}
				var left := m.axis == JOY_AXIS_LEFT_X or m.axis == JOY_AXIS_LEFT_Y
				var horizontal := m.axis == JOY_AXIS_LEFT_X or m.axis == JOY_AXIS_RIGHT_X
				var dir := ("left" if m.axis_value < 0.0 else "right") if horizontal else ("up" if m.axis_value < 0.0 else "down")
				return {"kind": "pad", "text": "%s stick %s" % ["L" if left else "R", dir],
						"shape": "stick_%s_%s" % ["l" if left else "r", dir], "shapes_pad": shapes}
	return {"kind": "none", "text": "-", "shape": "", "shapes_pad": shapes}


## "R3 + X" / "Hold View" for an action in PAD_COMBOS ("" for any other).
static func pad_combo_text(action: StringName, shapes := false) -> String:
	var combo: Dictionary = PAD_COMBOS.get(action, {})
	var names: Dictionary = PAD_BUTTON_SHAPES if shapes else PAD_BUTTON_LETTERS
	if combo.has("long"):
		return "Hold %s" % str(names.get(combo.long, "?"))
	if combo.has("hold"):
		return "%s + %s" % [str(names.get(combo.hold, "?")), str(names.get(combo.press, "?"))]
	return ""


## Plain-text name of the binding ("Space", "LB", "L1", "R stick up", "R3 + X").
func label(action: StringName, for_device := -1) -> String:
	return str(glyph(action, for_device).text)

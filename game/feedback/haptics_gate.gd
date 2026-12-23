class_name HapticsGate
extends Node
## Decides whether the native EBikeFeedback node may move the controller, and
## how hard. Add it as a child of that node.
##
## The pad stays still unless all of these hold:
##  - a real session: not headless, not the Dummy audio driver (every test and
##    benchmark run uses it), no EBIKE_NO_HAPTICS=1 and no `--no-haptics`;
##  - the window has focus;
##  - the player is using the pad (the last input came from it);
##  - "Controller vibration" in the settings is above 0.
## Strength and road feel come from the settings `vibration` and
## `road_vibration` (percent).

var _automated := false
var _focused := true
var _pad_in_use := false
var _last := -1


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_automated = (DisplayServer.get_name() == "headless"
			or AudioServer.get_driver_name().to_lower() == "dummy"
			or OS.get_environment("EBIKE_NO_HAPTICS") == "1"
			or OS.get_cmdline_user_args().has("--no-haptics"))
	var gs := get_node_or_null(^"/root/GameSettings")
	if gs != null and gs.has_signal(&"changed"):
		gs.connect(&"changed", func(_key: String) -> void: _apply())
	_apply()


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT or what == NOTIFICATION_WM_WINDOW_FOCUS_OUT:
		_focused = false
		_apply()
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN or what == NOTIFICATION_WM_WINDOW_FOCUS_IN:
		_focused = true
		_apply()


func _input(event: InputEvent) -> void:
	var pad := _pad_in_use
	if event is InputEventJoypadButton:
		pad = true
	elif event is InputEventJoypadMotion:
		if absf((event as InputEventJoypadMotion).axis_value) > 0.35:
			pad = true
	elif event is InputEventKey or event is InputEventMouseButton:
		pad = false
	if pad != _pad_in_use:
		_pad_in_use = pad
		_apply()


static func _percent(key: String, fallback: int) -> float:
	var tree := Engine.get_main_loop() as SceneTree
	var gs := tree.root.get_node_or_null(^"GameSettings") if tree != null else null
	var v: Variant = gs.call(&"get_value", key) if gs != null else null
	return clampf(float(v if (v is int or v is float) else fallback) / 100.0, 0.0, 1.0)


func _apply() -> void:
	var fb := get_parent()
	if fb == null or not fb.has_method(&"set_haptics_enabled"):
		return
	var strength := _percent("vibration", 60)
	var on := not _automated and _focused and _pad_in_use and strength > 0.0
	if fb.has_method(&"set_rumble_gain"):
		fb.call(&"set_rumble_gain", strength)
		fb.call(&"set_road_gain", _percent("road_vibration", 0))
	var state := int(on)
	if state != _last:
		_last = state
		fb.call(&"set_haptics_enabled", on)

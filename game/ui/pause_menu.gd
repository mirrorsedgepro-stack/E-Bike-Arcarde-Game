class_name PauseMenu
extends CanvasLayer
## Pause menu: Resume, (tutorial: Skip this step, End tutorial), Map, Garage,
## Settings, Controls, How to ride, Handling, Return to the main menu, Quit.
## Built in code,
## usable with mouse, keyboard (arrows / Enter / Esc) and pad (D-pad, A, B).
## It does not pause anything itself: the owner (RideControls) pauses the tree
## offline and only cuts the rider's inputs online. The pointer is VISIBLE
## while it is open (MouseCapture).

signal resumed
signal controls_requested
signal settings_requested
signal help_requested
signal tutorial_skip_step
signal tutorial_end
signal garage_requested
signal map_requested
signal handling_toggled
signal quit_to_menu
signal quit_to_desktop

const COL_PANEL := Color(0.08, 0.10, 0.13, 0.95)
const COL_FOCUS := Color(0.95, 0.55, 0.10)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.60, 0.64, 0.70)

## Text of the handling row ("Handling: Realistic"); "" hides the row.
var handling_text := "":
	set(value):
		handling_text = value
		if _handling != null:
			_handling.text = value
			_handling.visible = not value.is_empty()
## False: no "Return to main menu" row.
var has_menu_scene := true:
	set(value):
		has_menu_scene = value
		if _to_menu != null:
			_to_menu.visible = value
## Shown under the title (e.g. "Online: the game keeps running").
var note := "":
	set(value):
		note = value
		if _note != null:
			_note.text = value
			_note.visible = not value.is_empty()

## False: no "Garage" row (scenes without a garage).
var has_garage := false:
	set(value):
		has_garage = value
		if _garage != null:
			_garage.visible = value
## False: no "Map" row (maps without a ride map).
var has_map := false:
	set(value):
		has_map = value
		if _map != null:
			_map.visible = value

## True while the riding tutorial runs: adds "Skip this step" / "End tutorial".
var has_tutorial := false:
	set(value):
		has_tutorial = value
		for b: Button in [_skip_step, _end_tutorial]:
			if b != null:
				b.visible = value

var _root: Control
var _skip_step: Button
var _end_tutorial: Button
var _garage: Button
var _map: Button
var _last_focus: Button
var _note: Label
var _handling: Button
var _to_menu: Button
var _buttons: Array[Button] = []
var _hint: HBoxContainer
var _quiet_frame := 0


func _ready() -> void:
	layer = 60
	process_mode = Node.PROCESS_MODE_ALWAYS
	_root = Control.new()
	_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.visible = false
	add_child(_root)
	var shade := ColorRect.new()
	shade.color = Color(0.0, 0.0, 0.0, 0.45)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.add_child(center)
	var panel := PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = COL_PANEL
	box.set_corner_radius_all(10)
	box.set_content_margin_all(28)
	panel.add_theme_stylebox_override(&"panel", box)
	panel.custom_minimum_size = Vector2(460, 0)
	center.add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 10)
	panel.add_child(col)
	var title := Label.new()
	title.text = "PAUSED"
	title.add_theme_font_size_override(&"font_size", 40)
	title.add_theme_color_override(&"font_color", COL_TEXT)
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	col.add_child(title)
	_note = Label.new()
	_note.add_theme_font_size_override(&"font_size", 18)
	_note.add_theme_color_override(&"font_color", COL_DIM)
	_note.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_note.text = note
	_note.visible = not note.is_empty()
	col.add_child(_note)
	_button(col, "Resume", func() -> void: resumed.emit())
	_skip_step = _button(col, "Skip this step", func() -> void: tutorial_skip_step.emit())
	_skip_step.visible = has_tutorial
	_end_tutorial = _button(col, "End tutorial", func() -> void: tutorial_end.emit())
	_end_tutorial.visible = has_tutorial
	_map = _button(col, "Map", func() -> void: map_requested.emit())
	_map.visible = has_map
	_garage = _button(col, "Garage", func() -> void: garage_requested.emit())
	_garage.visible = has_garage
	_button(col, "Settings", func() -> void: settings_requested.emit())
	_button(col, "Controls", func() -> void: controls_requested.emit())
	_button(col, "How to ride", func() -> void: help_requested.emit())
	_handling = _button(col, handling_text, func() -> void: handling_toggled.emit())
	_handling.visible = not handling_text.is_empty()
	_to_menu = _button(col, "Return to main menu", func() -> void: quit_to_menu.emit())
	_to_menu.visible = has_menu_scene
	_button(col, "Quit to desktop", func() -> void: quit_to_desktop.emit())
	_hint = InputPromptBar.new()
	_hint.alignment = BoxContainer.ALIGNMENT_CENTER
	col.add_child(_hint)
	(_hint as InputPromptBar).set_prompts([[&"pause", "Resume"]])
	MouseCapture.watch_menu(self, is_open)


func _button(parent: Control, text: String, on_press: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.custom_minimum_size = Vector2(0, 52)
	b.add_theme_font_size_override(&"font_size", 24)
	var focus := StyleBoxFlat.new()
	focus.bg_color = Color(COL_FOCUS, 0.25)
	focus.border_color = COL_FOCUS
	focus.set_border_width_all(2)
	focus.set_corner_radius_all(6)
	b.add_theme_stylebox_override(&"focus", focus)
	b.pressed.connect(func() -> void: ShellTheme.sound(&"accept"))
	b.pressed.connect(on_press)
	b.focus_entered.connect(func() -> void:
		if _last_focus != b and Engine.get_process_frames() > _quiet_frame and is_open():
			ShellTheme.sound(&"move")
		_last_focus = b)
	parent.add_child(b)
	_buttons.append(b)
	return b


func is_open() -> bool:
	return _root != null and _root.visible


func open() -> void:
	_root.visible = true
	_quiet_frame = Engine.get_process_frames() + 2
	_last_focus = null
	_buttons[0].grab_focus.call_deferred()


func close() -> void:
	if not is_open():
		return
	var focus := get_viewport().gui_get_focus_owner()
	if focus != null and _root.is_ancestor_of(focus):
		focus.release_focus()
	_root.visible = false


## Hides the panel while a sub-screen (Controls) is on top, keeping "paused".
func set_covered(covered: bool) -> void:
	_root.modulate.a = 0.0 if covered else 1.0
	if not covered and is_open():
		var back_to := _last_focus if _last_focus != null and _last_focus.visible else _buttons[0]
		back_to.grab_focus.call_deferred()


## Labels of the visible rows, top to bottom (tests).
func row_texts() -> PackedStringArray:
	var out := PackedStringArray()
	for b: Button in _buttons:
		if b.visible:
			out.append(b.text)
	return out


func _input(event: InputEvent) -> void:
	if not is_open() or _root.modulate.a < 0.5 or not event.is_pressed() or event.is_echo():
		return
	if event is InputEventJoypadButton and event.button_index == JOY_BUTTON_A:
		get_viewport().set_input_as_handled()
		var focus := get_viewport().gui_get_focus_owner()
		if focus is Button and _root.is_ancestor_of(focus):
			(focus as Button).pressed.emit()
	elif event.is_action(&"pause") or event.is_action(&"ui_cancel") or (event is InputEventJoypadButton and event.button_index == JOY_BUTTON_B):
		get_viewport().set_input_as_handled()
		ShellTheme.sound(&"back")
		resumed.emit()

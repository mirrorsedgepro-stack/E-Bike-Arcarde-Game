class_name ShellScreen
extends Control
## Base of every shell screen: a full-rect Control that is either open or
## closed, frees the pointer while open (MouseCapture), and gives every screen
## the same controller behaviour:
##
##   D-pad / stick / arrows   move the focus (Godot's ui_* actions)
##   A / Enter                press the focused button
##   B / Esc                  back (the screen's _on_back(); default: close)
##   left / right             step a focused ShellOption
##   LB / RB or Q / E         previous / next tab (screens with tabs: _on_tab())
##
## The pad's A / B are read here, as in the pause and garage menus, so the
## shell does not depend on the project's ui_accept / ui_cancel bindings.

signal opened
signal closed

## False: B / Esc does nothing (a choice is required).
var can_cancel := true
## A child screen is on top: this one keeps its place but ignores input.
var covered := false

var _was_focus: Control
var _stick_dir := 0
## Focus changes up to this frame are the screen placing its own focus (no "move" sound).
var _quiet_frame := 0


func _init() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	visible = false


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	MouseCapture.watch_menu(self, is_open)
	get_viewport().gui_focus_changed.connect(_on_focus_changed)
	_build()


## Override: create the widgets (called once from _ready).
func _build() -> void:
	pass


## Override: refresh the content; called by open() before the screen shows.
func _refresh() -> void:
	pass


## Override: the control that gets the focus when the screen opens.
func _first_focus() -> Control:
	return null


func is_open() -> bool:
	return visible and is_inside_tree()


func open() -> void:
	covered = false
	visible = true
	_refresh()
	focus_first()
	opened.emit()


func focus_first() -> void:
	_quiet_frame = Engine.get_process_frames() + 2
	var f := _first_focus()
	if f != null:
		f.grab_focus.call_deferred()


func _on_focus_changed(control: Control) -> void:
	if is_open() and not covered and control != null and is_ancestor_of(control) and Engine.get_process_frames() > _quiet_frame:
		ShellTheme.sound(&"move")


func close() -> void:
	if not visible:
		return
	var focus := get_viewport().gui_get_focus_owner() if is_inside_tree() else null
	if focus != null and is_ancestor_of(focus):
		focus.release_focus()
	visible = false
	closed.emit()


## Hides this screen while `child` is open and comes back (focus restored)
## when it closes.
func cover_with(child: Object) -> void:
	covered = true
	_was_focus = get_viewport().gui_get_focus_owner()
	modulate.a = 0.0
	var on_closed := func() -> void:
		covered = false
		modulate.a = 1.0
		if is_open():
			_refresh()
			if _was_focus != null and is_instance_valid(_was_focus) and is_ancestor_of(_was_focus) and _was_focus.is_visible_in_tree():
				_quiet_frame = Engine.get_process_frames() + 2
				_was_focus.grab_focus.call_deferred()
			else:
				focus_first()
	child.connect(&"closed", on_closed, CONNECT_ONE_SHOT)


func _on_back() -> void:
	close()


func _back_pressed() -> void:
	ShellTheme.sound(&"back" if can_cancel else &"deny")
	if can_cancel:
		_on_back()


## Override in screens with tabs. direction = -1 / +1.
func _on_tab(_direction: int) -> void:
	pass


func focused() -> Control:
	var f := get_viewport().gui_get_focus_owner() if is_inside_tree() else null
	return f if f != null and is_ancestor_of(f) else null


func _input(event: InputEvent) -> void:
	if not is_open() or covered:
		return
	var dir := _horizontal(event)
	if not event.is_pressed() and dir == 0:
		return
	var focus := focused()
	if dir != 0:
		if focus is ShellOption and not (focus as ShellOption).disabled:
			get_viewport().set_input_as_handled()
			(focus as ShellOption).step(dir)
		return
	if event.is_echo():
		return
	if focus is LineEdit and event is InputEventKey and not event.is_action(&"ui_cancel"):
		return                                  # typing
	if event is InputEventJoypadButton:
		match (event as InputEventJoypadButton).button_index:
			JOY_BUTTON_A:
				get_viewport().set_input_as_handled()
				if focus is BaseButton and not (focus as BaseButton).disabled:
					(focus as BaseButton).pressed.emit()
				elif focus is BaseButton:
					ShellTheme.sound(&"deny")
				return
			JOY_BUTTON_B:
				get_viewport().set_input_as_handled()
				_back_pressed()
				return
			JOY_BUTTON_LEFT_SHOULDER:
				get_viewport().set_input_as_handled()
				_on_tab(-1)
				return
			JOY_BUTTON_RIGHT_SHOULDER:
				get_viewport().set_input_as_handled()
				_on_tab(1)
				return
	if event.is_action(&"ui_cancel"):
		get_viewport().set_input_as_handled()
		_back_pressed()
	elif event is InputEventKey and not (focus is LineEdit):
		match (event as InputEventKey).physical_keycode:
			KEY_Q:
				get_viewport().set_input_as_handled()
				_on_tab(-1)
			KEY_E:
				get_viewport().set_input_as_handled()
				_on_tab(1)


# -1 / +1 for a "left" / "right" press (keys and D-pad repeat, the stick steps
# once per push so a stick resting near the threshold cannot machine-gun).
func _horizontal(event: InputEvent) -> int:
	if event is InputEventJoypadMotion:
		var m := event as InputEventJoypadMotion
		if m.axis != JOY_AXIS_LEFT_X:
			return 0
		var d := 0 if absf(m.axis_value) < 0.6 else (1 if m.axis_value > 0.0 else -1)
		if d == _stick_dir:
			return 0
		_stick_dir = d
		return d
	if not event.is_pressed():
		return 0
	if event.is_action(&"ui_left"):
		return -1
	if event.is_action(&"ui_right"):
		return 1
	return 0


## The bottom prompt row: [["accept", "Select"], ["back", "Back"], ...] with
## ShellTheme.nav_glyph ids; redrawn when the device changes.
func make_prompts(entries: Array) -> ShellPromptBar:
	var bar := ShellPromptBar.new()
	bar.entries = entries
	return bar

class_name ControlsMenu
extends CanvasLayer
## Controls & Sensitivity: the keyboard / mouse settings and the remapping
## screen. Edits InputDeviceManager.bindings live (the InputMap follows at
## once) and writes user://input_bindings.json when it closes.
##
## Settings page: controller (stick dead zone, steering sensitivity, steering
## response curve), keyboard and mouse (steering speed, throttle ramp speed,
## mouse look sensitivity, invert Y, Pro Mouse-Balance, mouse wheel: off /
## throttle ceiling / power map), camera (field of view, smoothing, shake).
## Remap page: two slots per action. Click a slot, press a key or a mouse
## button (Esc cancels, Delete / Backspace clears the slot). A key that is
## already used in an overlapping context is refused until the player picks
## Replace or Cancel. "Reset to defaults" restores the whole table.

signal closed

const COL_PANEL := Color(0.08, 0.10, 0.13, 0.97)
const COL_ROW := Color(0.14, 0.16, 0.20)
const COL_FOCUS := Color(0.95, 0.55, 0.10)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.60, 0.64, 0.70)
const COL_WARN := Color(1.0, 0.45, 0.35)

const PAGE_SETTINGS := 0
const PAGE_REMAP := 1

## Bindings being edited (default: the autoload's).
var bindings: InputBindings
## Where to save on close ("" = InputDeviceManager.save_bindings()).
var save_path := ""

var _root: Control
var _pages: Array[Control] = []
var _tabs: Array[Button] = []
var _page := PAGE_SETTINGS
var _message: Label
var _slot_buttons := {}          # "action|slot" -> Button
var _conflict_row: HBoxContainer
var _conflict_label: Label
var _sliders := {}
var _checks := {}
var _wheel: OptionButton
var _device_label: Label

# Capture state.
var _capture_action: StringName = &""
var _capture_slot := -1
var _pending_spec := ""
var _pending_conflicts: Array[StringName] = []


var _quiet_frame := 0


func _ready() -> void:
	layer = 70
	process_mode = Node.PROCESS_MODE_ALWAYS
	if bindings == null:
		bindings = InputHub.bindings()
	if bindings == null:
		bindings = InputBindings.new()
	_build()
	_root.visible = false
	MouseCapture.watch_menu(self, is_open)
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.device_changed.connect(func(_d: int) -> void: _refresh_device())
	get_viewport().gui_focus_changed.connect(_on_focus_changed)


# Menu sounds, like the ShellScreen menus: "move" when the focus moves inside
# this screen (not for the focus it takes on opening or changing page).
func _on_focus_changed(control: Control) -> void:
	if is_open() and control != null and _root.is_ancestor_of(control) and Engine.get_process_frames() > _quiet_frame:
		ShellTheme.sound(&"move")


func is_open() -> bool:
	return _root != null and _root.visible


func open(page: int = PAGE_SETTINGS) -> void:
	_quiet_frame = Engine.get_process_frames() + 2
	_root.visible = true
	_cancel_capture()
	_refresh_all()
	show_page(page)


func close() -> void:
	if not is_open():
		return
	_cancel_capture()
	ShellTheme.sound(&"back")
	var focus := get_viewport().gui_get_focus_owner()
	if focus != null and _root.is_ancestor_of(focus):
		focus.release_focus()
	_root.visible = false
	if not save_path.is_empty():
		bindings.save_file(save_path)
	else:
		var mgr := InputHub.manager()
		if mgr != null and mgr.bindings == bindings:
			mgr.save_bindings()
	closed.emit()


func show_page(page: int) -> void:
	_quiet_frame = maxi(_quiet_frame, Engine.get_process_frames() + 2)
	_page = clampi(page, 0, _pages.size() - 1)
	for i in _pages.size():
		_pages[i].visible = i == _page
		_tabs[i].button_pressed = i == _page
	_tabs[_page].grab_focus.call_deferred()


func current_page() -> int:
	return _page


## True while the remap page waits for a key.
func is_capturing() -> bool:
	return _capture_action != &""


# -------------------------------------------------------------------- build ---

func _build() -> void:
	_root = Control.new()
	_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(_root)
	var shade := ColorRect.new()
	shade.color = Color(0.0, 0.0, 0.0, 0.55)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.add_child(shade)
	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	for side in ["left", "right"]:
		margin.add_theme_constant_override("margin_" + side, 260)
	for side in ["top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 70)
	_root.add_child(margin)
	var panel := PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = COL_PANEL
	box.set_corner_radius_all(10)
	box.set_content_margin_all(26)
	panel.add_theme_stylebox_override(&"panel", box)
	margin.add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 12)
	panel.add_child(col)

	var head := HBoxContainer.new()
	head.add_theme_constant_override(&"separation", 14)
	col.add_child(head)
	var title := _label("CONTROLS", 34, COL_TEXT)
	head.add_child(title)
	var spacer := Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head.add_child(spacer)
	for i in 2:
		var tab := Button.new()
		tab.text = ["Settings", "Key bindings"][i]
		tab.toggle_mode = true
		tab.custom_minimum_size = Vector2(190, 44)
		tab.add_theme_font_size_override(&"font_size", 20)
		tab.pressed.connect(show_page.bind(i))
		head.add_child(tab)
		_tabs.append(tab)
	var back := Button.new()
	back.text = "Back"
	back.custom_minimum_size = Vector2(120, 44)
	back.add_theme_font_size_override(&"font_size", 20)
	back.pressed.connect(close)
	head.add_child(back)

	_device_label = _label("", 18, COL_DIM)
	col.add_child(_device_label)

	var settings := _build_settings()
	settings.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(settings)
	_pages.append(settings)
	var remap := _build_remap()
	remap.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(remap)
	_pages.append(remap)

	_message = _label("", 18, COL_DIM)
	_message.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_message)


func _build_settings() -> Control:
	var grid := GridContainer.new()
	grid.columns = 3
	grid.add_theme_constant_override(&"h_separation", 24)
	grid.add_theme_constant_override(&"v_separation", 10)
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_heading(grid, "Controller")
	_slider(grid, "pad_deadzone", "Stick dead zone", 0.02, 0.30, "raise it if the bike steers by itself", 0.01)
	_slider(grid, "pad_steer_sensitivity", "Steering sensitivity", 0.5, 2.0, "above 1: full lock before the end of the stick")
	_slider(grid, "pad_steer_curve", "Steering response curve", 0.0, 1.0, "0 = linear, 1 = finest around the centre")
	_heading(grid, "Keyboard and mouse")
	_slider(grid, "steer_sensitivity", "Keyboard steering speed", 0.5, 2.0, "how fast a held key turns the bars")
	_slider(grid, "throttle_ramp_scale", "Throttle ramp speed", 0.5, 2.0, "1.0 = 0.18 s Realistic / 0.08 s Arcade")
	_slider(grid, "look_sensitivity", "Mouse look sensitivity", 0.2, 3.0, "free-look, drone, mouse-balance")
	_check(grid, "invert_y", "Invert Y", "mouse up looks down / leans back")
	_check(grid, "mouse_balance", "Pro Mouse-Balance", "mouse Y = rider pitch, mouse X = whip; hold right-click to look around")
	grid.add_child(_label("Mouse wheel while riding", 22, COL_TEXT))
	_wheel = OptionButton.new()
	_wheel.custom_minimum_size = Vector2(360, 40)
	_wheel.add_theme_font_size_override(&"font_size", 20)
	for t in InputBindings.WHEEL_MODE_TITLES:
		_wheel.add_item(t)
	_wheel.item_selected.connect(func(i: int) -> void: bindings.set_setting("wheel_mode", InputBindings.WHEEL_MODES[i]))
	grid.add_child(_wheel)
	grid.add_child(_label("keyboard riding only", 16, COL_DIM))
	_heading(grid, "Camera")
	_slider(grid, "camera_fov", "Field of view", 55.0, 90.0, "degrees at a standstill; it widens with speed", 1.0)
	_slider(grid, "camera_smoothing", "Camera smoothing", 0.0, 1.5, "0 = bolted to the bike, 1 = standard")
	_slider(grid, "camera_shake", "Camera shake", 0.0, 2.0, "landings, kerbs, crashes; 0 = off")
	var reset := Button.new()
	reset.text = "Reset settings"
	reset.custom_minimum_size = Vector2(220, 42)
	reset.add_theme_font_size_override(&"font_size", 20)
	reset.pressed.connect(func() -> void:
		bindings.reset_settings()
		_refresh_all())
	grid.add_child(reset)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.follow_focus = true
	scroll.add_child(grid)
	return scroll


# A section title across the settings grid.
func _heading(grid: GridContainer, text: String) -> void:
	grid.add_child(_label(text.to_upper(), 18, COL_FOCUS))
	grid.add_child(Control.new())
	grid.add_child(Control.new())


func _slider(grid: GridContainer, key: String, text: String, lo: float, hi: float, hint: String, step := 0.05) -> void:
	grid.add_child(_label(text, 22, COL_TEXT))
	var row := HBoxContainer.new()
	row.add_theme_constant_override(&"separation", 12)
	var s := HSlider.new()
	s.min_value = lo
	s.max_value = hi
	s.step = step
	s.custom_minimum_size = Vector2(300, 32)
	var value := _label("", 22, COL_FOCUS)
	value.custom_minimum_size = Vector2(60, 0)
	s.value_changed.connect(func(v: float) -> void:
		value.text = ("%.0f" % v) if step >= 1.0 else ("%.2f" % v)
		if absf(float(bindings.settings.get(key, 0.0)) - v) > 0.0001:
			bindings.set_setting(key, v))
	row.add_child(s)
	row.add_child(value)
	grid.add_child(row)
	grid.add_child(_label(hint, 16, COL_DIM))
	_sliders[key] = s


func _check(grid: GridContainer, key: String, text: String, hint: String) -> void:
	grid.add_child(_label(text, 22, COL_TEXT))
	var c := CheckButton.new()
	c.toggled.connect(func(on: bool) -> void:
		if bool(bindings.settings.get(key, false)) != on:
			bindings.set_setting(key, on))
	grid.add_child(c)
	grid.add_child(_label(hint, 16, COL_DIM))
	_checks[key] = c


func _build_remap() -> Control:
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 8)
	var bar := HBoxContainer.new()
	bar.add_theme_constant_override(&"separation", 14)
	col.add_child(bar)
	var hint := _label("Click a slot, then press a key or mouse button.   Esc: cancel   Delete: clear", 18, COL_DIM)
	hint.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bar.add_child(hint)
	var reset := Button.new()
	reset.text = "Reset to defaults"
	reset.custom_minimum_size = Vector2(220, 40)
	reset.add_theme_font_size_override(&"font_size", 18)
	reset.pressed.connect(reset_bindings)
	bar.add_child(reset)

	_conflict_row = HBoxContainer.new()
	_conflict_row.add_theme_constant_override(&"separation", 12)
	_conflict_row.visible = false
	col.add_child(_conflict_row)
	_conflict_label = _label("", 20, COL_WARN)
	_conflict_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_conflict_row.add_child(_conflict_label)
	var replace := Button.new()
	replace.text = "Replace"
	replace.custom_minimum_size = Vector2(130, 38)
	replace.pressed.connect(confirm_replace)
	_conflict_row.add_child(replace)
	var cancel := Button.new()
	cancel.text = "Cancel"
	cancel.custom_minimum_size = Vector2(130, 38)
	cancel.pressed.connect(_cancel_capture)
	_conflict_row.add_child(cancel)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	col.add_child(scroll)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	grid.add_theme_constant_override(&"h_separation", 28)
	grid.add_theme_constant_override(&"v_separation", 4)
	scroll.add_child(grid)
	# Two columns of groups: [Riding] | [Stunts, Camera & tools, Spot Builder].
	var left := VBoxContainer.new()
	var right := VBoxContainer.new()
	for side: VBoxContainer in [left, right]:
		side.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		side.add_theme_constant_override(&"separation", 4)
		grid.add_child(side)
	var group := ""
	var count := 0
	var half := (InputBindings.ACTIONS.size() + 4) / 2
	var target := left
	for a: Dictionary in InputBindings.ACTIONS:
		if str(a.group) != group:
			if count >= half - 6:
				target = right
			group = str(a.group)
			var heading := _label(group.to_upper(), 18, COL_FOCUS)
			target.add_child(heading)
			count += 1
		target.add_child(_remap_row(a))
		count += 1
	return col


func _remap_row(a: Dictionary) -> Control:
	var row := HBoxContainer.new()
	row.add_theme_constant_override(&"separation", 8)
	var name := _label(str(a.label), 19, COL_TEXT)
	name.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	name.clip_text = true
	row.add_child(name)
	for slot in InputBindings.MAX_SLOTS:
		var b := Button.new()
		b.custom_minimum_size = Vector2(118, 34)
		b.add_theme_font_size_override(&"font_size", 18)
		b.pressed.connect(begin_capture.bind(a.id, slot))
		row.add_child(b)
		_slot_buttons["%s|%d" % [a.id, slot]] = b
	return row


func _label(text: String, font_size: int, colour: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override(&"font_size", font_size)
	l.add_theme_color_override(&"font_color", colour)
	return l


# ------------------------------------------------------------------ refresh ---

func _refresh_all() -> void:
	for key: String in _sliders:
		(_sliders[key] as HSlider).value = float(bindings.settings.get(key, 1.0))
		(_sliders[key] as HSlider).value_changed.emit((_sliders[key] as HSlider).value)
	for key: String in _checks:
		(_checks[key] as CheckButton).button_pressed = bool(bindings.settings.get(key, false))
	_wheel.selected = maxi(0, InputBindings.WHEEL_MODES.find(str(bindings.settings.get("wheel_mode", "off"))))
	_refresh_slots()
	_refresh_device()


func _refresh_slots() -> void:
	for key: String in _slot_buttons:
		var parts := key.split("|")
		var b: Button = _slot_buttons[key]
		var spec := bindings.get_binding(StringName(parts[0]), int(parts[1]))
		var capturing := _capture_action == StringName(parts[0]) and _capture_slot == int(parts[1])
		b.text = "press..." if capturing and _pending_spec.is_empty() else (InputBindings.spec_label(spec) if not spec.is_empty() else "-")
		b.modulate = COL_FOCUS if capturing else Color.WHITE


func _refresh_device() -> void:
	var mgr := InputHub.manager()
	_device_label.text = "Active device: %s        Controller buttons are fixed; this screen remaps keyboard and mouse." % (
			mgr.device_name() if mgr != null else "KB+M")


func slot_text(action: StringName, slot: int) -> String:
	var b: Button = _slot_buttons.get("%s|%d" % [action, slot])
	return b.text if b != null else ""


# -------------------------------------------------------------------- remap ---

func begin_capture(action: StringName, slot: int) -> void:
	_cancel_capture()
	_capture_action = action
	_capture_slot = slot
	_message.text = "Press a key or mouse button for \"%s\"..." % str(bindings.action_info(action).get("label", action))
	_refresh_slots()


func _cancel_capture() -> void:
	_capture_action = &""
	_capture_slot = -1
	_pending_spec = ""
	_pending_conflicts.clear()
	if _conflict_row != null:
		_conflict_row.visible = false
		_message.text = ""
		_refresh_slots()


## Offers `spec` for the slot being captured. Returns "bound", "conflict"
## (waiting for Replace / Cancel) or "ignored".
func offer(spec: String) -> String:
	if _capture_action == &"" or spec.is_empty():
		return "ignored"
	var conflicts := bindings.find_conflicts(_capture_action, spec)
	if conflicts.is_empty():
		bindings.set_binding(_capture_action, _capture_slot, spec)
		_cancel_capture()
		return "bound"
	_pending_spec = spec
	_pending_conflicts = conflicts
	var names := PackedStringArray()
	for id in conflicts:
		names.append(str(bindings.action_info(id).get("label", id)))
	_conflict_label.text = "%s is already used by: %s" % [InputBindings.spec_label(spec), ", ".join(names)]
	_conflict_row.visible = true
	_message.text = "Replace takes the key away from the other action."
	_refresh_slots()
	return "conflict"


func confirm_replace() -> void:
	if _pending_spec.is_empty():
		return
	bindings.unbind(_pending_spec, _pending_conflicts)
	bindings.set_binding(_capture_action, _capture_slot, _pending_spec)
	_cancel_capture()


func reset_bindings() -> void:
	_cancel_capture()
	bindings.reset_to_defaults()
	_refresh_slots()
	_message.text = "Key bindings reset to defaults."


func _input(event: InputEvent) -> void:
	if not is_open():
		return
	if _capture_action != &"" and _pending_spec.is_empty():
		if event is InputEventKey and event.pressed and not event.echo:
			get_viewport().set_input_as_handled()
			var code := (event as InputEventKey).physical_keycode
			if code == KEY_ESCAPE:
				_cancel_capture()
			elif code == KEY_DELETE or code == KEY_BACKSPACE:
				bindings.set_binding(_capture_action, _capture_slot, "")
				_cancel_capture()
			else:
				offer(InputBindings.event_to_spec(event))
		elif event is InputEventMouseButton and event.pressed:
			var spec := InputBindings.event_to_spec(event)
			if not spec.is_empty():
				get_viewport().set_input_as_handled()
				offer(spec)
		return
	if not event.is_pressed() or event.is_echo():
		return
	if event is InputEventJoypadButton and event.button_index == JOY_BUTTON_A:
		get_viewport().set_input_as_handled()
		var focus := get_viewport().gui_get_focus_owner()
		if focus is BaseButton and _root.is_ancestor_of(focus):
			if (focus as BaseButton).toggle_mode:
				(focus as BaseButton).button_pressed = not (focus as BaseButton).button_pressed
			(focus as BaseButton).pressed.emit()
	elif event.is_action(&"ui_cancel") or event.is_action(&"pause") or (event is InputEventJoypadButton and event.button_index == JOY_BUTTON_B):
		get_viewport().set_input_as_handled()
		if not _pending_spec.is_empty():
			_cancel_capture()
		else:
			close()

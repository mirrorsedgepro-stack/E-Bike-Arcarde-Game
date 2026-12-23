class_name FirstRun
extends ShellScreen
## First start: two pages, shown once (GameSettings "first_run_done"; the
## command line's `--no-first-run` skips the whole flow, tutorial included).
##
##   1. HANDLING   Realistic or Arcade, with what each one means. Stored as the
##                 player's default through GameSettings.set_default_handling():
##                 the active save slot and every slot without a choice of its
##                 own ride in it.
##   2. CONTROLS   one screen with the dozen inputs that matter, drawn for the
##                 device in the player's hands (InputGlyph); then "Ride the
##                 tutorial" (a few minutes, starting on the starter bike: throttle,
##                 brakes, lean, power maps, wheelie, jump, grind, garage,
##                 LAN) or "Skip to the menu".
##
## `finished` fires after page 2 either way, `tutorial_requested` as well when
## the tutorial was chosen; B / Esc on page 2 goes back to page 1.

signal finished
signal tutorial_requested

const PRIMER := [
	[&"throttle", "Throttle"], [&"front_brake", "Front brake"],
	[&"steer_left", "Steer left"], [&"steer_right", "Steer right"],
	[&"rear_brake", "Rear brake"], [&"body_back", "Lean back: wheelie"],
	[&"crouch", "Hold, release: hop"], [&"stunt_modifier", "Stunt modifier (hold)"],
	[&"camera_cycle", "Camera"], [&"reset_bike", "Reset the bike"],
	[&"open_garage", "Garage"], [&"toggle_map", "Map"],
	[&"toggle_handling", "Realistic / Arcade"], [&"pause", "Pause, settings"],
]

var page := 0
var _pages: Array[Control] = []
var _mode_buttons: Array[Button] = []
var _start: Button
var _skip: Button
var _device: Label


func _build() -> void:
	can_cancel = true
	var bg := ColorRect.new()
	bg.color = Color(0.03, 0.04, 0.06, 0.86)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(bg)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)
	var stack := Control.new()
	stack.custom_minimum_size = Vector2(1180, 760)
	stack.mouse_filter = Control.MOUSE_FILTER_IGNORE
	center.add_child(stack)
	_pages.append(_build_handling())
	_pages.append(_build_primer())
	for p: Control in _pages:
		p.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		stack.add_child(p)
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.connect(&"device_changed", _on_device_changed)


func _build_handling() -> Control:
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 16)
	col.add_child(ShellTheme.label("WELCOME", ShellTheme.FONT_BODY, ShellTheme.COL_FOCUS))
	col.add_child(ShellTheme.label("How do you want the bike to handle?", ShellTheme.FONT_HEAD + 6))
	var sub := ShellTheme.label("Your own choice, kept with your save slot. Change it any time: H while riding (pad: R3 + Y), the pause menu or Settings.",
			ShellTheme.FONT_BODY, ShellTheme.COL_DIM)
	sub.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(sub)
	var gap := Control.new()
	gap.custom_minimum_size.y = 10
	col.add_child(gap)
	for m: int in HandlingMode.COUNT:
		var b := ShellTheme.button("%s\n%s" % [HandlingMode.TITLES[m].to_upper(), HandlingMode.DESCRIPTIONS[m]],
				func() -> void: _choose_mode(m), 124, ShellTheme.FONT_ROW)
		b.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		b.mouse_entered.connect(func() -> void: b.grab_focus())
		col.add_child(b)
		_mode_buttons.append(b)
	ShellTheme.chain_focus(_mode_buttons)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(spacer)
	col.add_child(make_prompts([["move", "Choose"], ["accept", "Confirm"]]))
	return col


func _build_primer() -> Control:
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 14)
	col.add_child(ShellTheme.label("CONTROLS", ShellTheme.FONT_BODY, ShellTheme.COL_FOCUS))
	col.add_child(ShellTheme.label("The dozen inputs that matter", ShellTheme.FONT_HEAD + 6))
	_device = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_DIM)
	_device.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_device)
	var panel := ShellTheme.panel(ShellTheme.COL_PANEL, 22)
	col.add_child(panel)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override(&"h_separation", 60)
	grid.add_theme_constant_override(&"v_separation", 16)
	panel.add_child(grid)
	for entry: Array in PRIMER:
		var g := InputGlyph.new()
		g.glyph_height = 38.0
		g.action = entry[0]
		g.caption = str(entry[1])
		g.custom_minimum_size.x = 500
		grid.add_child(g)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(spacer)
	_start = ShellTheme.button("Ride the tutorial    (a few minutes: throttle to grinds, starting on the starter bike)", func() -> void: _finish(true), 58)
	_start.alignment = HORIZONTAL_ALIGNMENT_CENTER
	_start.mouse_entered.connect(func() -> void: _start.grab_focus())
	col.add_child(_start)
	_skip = ShellTheme.button("Skip to the menu    (the tutorial stays under Help)", func() -> void: _finish(false), 58)
	_skip.alignment = HORIZONTAL_ALIGNMENT_CENTER
	_skip.mouse_entered.connect(func() -> void: _skip.grab_focus())
	col.add_child(_skip)
	ShellTheme.chain_focus([_start, _skip])
	col.add_child(make_prompts([["move", "Choose"], ["accept", "Select"], ["back", "Handling"]]))
	return col


func _refresh() -> void:
	show_page(0)
	_refresh_device()


func _on_device_changed(_device: int) -> void:
	_refresh_device()


func _refresh_device() -> void:
	if _device == null:
		return
	var mgr := InputHub.manager()
	var name := str(mgr.call(&"device_name")) if mgr != null else "KB+M"
	_device.text = "Shown for: %s. Pick up the other device and this page follows. Every key can be changed in Settings, Controls." % name


func show_page(p: int) -> void:
	page = clampi(p, 0, _pages.size() - 1)
	for i: int in _pages.size():
		_pages[i].visible = i == page
	focus_first()


func _first_focus() -> Control:
	if page == 0:
		var settings := get_node_or_null(^"/root/GameSettings")
		var mode: int = int(settings.call(&"handling")) if settings != null else HandlingMode.REALISTIC
		return _mode_buttons[clampi(mode, 0, _mode_buttons.size() - 1)]
	return _start


func _choose_mode(mode: int) -> void:
	var settings := get_node_or_null(^"/root/GameSettings")
	if settings != null:
		settings.call(&"set_default_handling", mode)      # this slot and every slot without a choice of its own
	show_page(1)


func _finish(tutorial: bool) -> void:
	var settings := get_node_or_null(^"/root/GameSettings")
	if settings != null:
		settings.call(&"set_value", "first_run_done", true)
	close()
	finished.emit()
	if tutorial:
		tutorial_requested.emit()


func _on_back() -> void:
	if page == 1:
		show_page(0)

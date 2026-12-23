class_name ChoiceMenu
extends Control
## A small modal list: title, a line of explanation, one big button per choice
## (optional description under it), usable with keyboard, mouse and pad
## (D-pad / stick: move, A / Enter: choose, B / Esc: back). Built in code.
## Used for the map picker and the Realistic / Arcade choice when joining.
##
##   var menu := ChoiceMenu.new()
##   layer.add_child(menu)
##   menu.open("CHOOSE THE MAP", "You are first on this server.", [
##       { "id": "tokyo", "title": "Tokyo" },
##       { "id": "oran_park", "title": "Oran Park", "enabled": false, "note": "not installed" }], 0)
##   menu.chosen.connect(func(id: String) -> void: ...)
##
## Entry keys: id (String), title, description (optional second line),
## note (appended to the title), enabled (default true; false = greyed, skipped).

signal chosen(id: String)
signal cancelled

const COL_PANEL := Color(0.08, 0.10, 0.13, 0.95)
const COL_ROW := Color(0.14, 0.16, 0.20)
const COL_FOCUS := Color(0.95, 0.55, 0.10)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.60, 0.64, 0.70)

## False: B / Esc does nothing (a choice is required).
var can_cancel := true
## What B / Esc does, for the hint line.
var cancel_text := "leave"

var _panel: PanelContainer
var _title: Label
var _subtitle: Label
var _list: VBoxContainer
var _hint: Label
var _buttons: Array[Button] = []
var _ids: PackedStringArray = []


func _ready() -> void:
	MouseCapture.watch_menu(self, is_visible_in_tree)   # pointer free while the menu is up
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_STOP
	process_mode = Node.PROCESS_MODE_ALWAYS
	var dim := ColorRect.new()
	dim.color = Color(0, 0, 0, 0.45)
	dim.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	dim.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(dim)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)
	_panel = PanelContainer.new()
	_panel.custom_minimum_size = Vector2(720, 0)
	var box := StyleBoxFlat.new()
	box.bg_color = COL_PANEL
	box.set_corner_radius_all(12)
	box.set_content_margin_all(26)
	_panel.add_theme_stylebox_override(&"panel", box)
	center.add_child(_panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 12)
	_panel.add_child(col)
	_title = _label(34, COL_TEXT)
	col.add_child(_title)
	_subtitle = _label(21, COL_DIM)
	_subtitle.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_subtitle)
	_list = VBoxContainer.new()
	_list.add_theme_constant_override(&"separation", 8)
	col.add_child(_list)
	_hint = _label(18, COL_DIM)
	col.add_child(_hint)
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.connect(&"device_changed", func(_device: int) -> void:
			_hint.text = hint_text(cancel_text if can_cancel else ""))
	visible = false


func is_open() -> bool:
	return visible


## Shows the menu. `focus` = index of the entry that starts selected.
func open(title: String, subtitle: String, entries: Array, focus: int = 0) -> void:
	_title.text = title
	_subtitle.text = subtitle
	_subtitle.visible = not subtitle.is_empty()
	for b: Button in _buttons:
		_list.remove_child(b)
		b.queue_free()
	_buttons.clear()
	_ids.clear()
	for e: Dictionary in entries:
		var enabled := bool(e.get("enabled", true))
		var text := str(e.get("title", e.get("id", "")))
		if not str(e.get("note", "")).is_empty():
			text += "    (%s)" % e.note
		if not str(e.get("description", "")).is_empty():
			text += "\n" + str(e.description)
		var b := Button.new()
		b.text = text
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.disabled = not enabled
		b.focus_mode = Control.FOCUS_ALL if enabled else Control.FOCUS_NONE
		b.custom_minimum_size.y = 58 if str(e.get("description", "")).is_empty() else 84
		b.add_theme_font_size_override(&"font_size", 24)
		b.add_theme_stylebox_override(&"normal", _row_box(COL_ROW))
		b.add_theme_stylebox_override(&"hover", _row_box(COL_ROW.lightened(0.08)))
		b.add_theme_stylebox_override(&"disabled", _row_box(COL_ROW.darkened(0.25)))
		b.add_theme_stylebox_override(&"focus", _row_box(COL_FOCUS))
		b.add_theme_stylebox_override(&"pressed", _row_box(COL_FOCUS.darkened(0.15)))
		b.add_theme_color_override(&"font_focus_color", Color(0.05, 0.05, 0.05))
		b.add_theme_color_override(&"font_disabled_color", Color(1, 1, 1, 0.35))
		var id := str(e.get("id", ""))
		b.pressed.connect(func() -> void: _choose(id))
		_list.add_child(b)
		_buttons.append(b)
		_ids.append(id)
	# Vertical focus wraps over the enabled entries only.
	var live: Array[Button] = []
	for b: Button in _buttons:
		if not b.disabled:
			live.append(b)
	for i: int in live.size():
		var b := live[i]
		b.focus_neighbor_top = b.get_path_to(live[(i - 1 + live.size()) % live.size()])
		b.focus_neighbor_bottom = b.get_path_to(live[(i + 1) % live.size()])
		b.focus_neighbor_left = NodePath(".")
		b.focus_neighbor_right = NodePath(".")
		b.focus_previous = b.focus_neighbor_top
		b.focus_next = b.focus_neighbor_bottom
	_hint.text = hint_text(cancel_text if can_cancel else "")
	visible = true
	if focus >= 0 and focus < _buttons.size() and not _buttons[focus].disabled:
		_buttons[focus].grab_focus.call_deferred()
	elif not live.is_empty():
		live[0].grab_focus.call_deferred()


func close() -> void:
	if not visible:
		return
	var focus := get_viewport().gui_get_focus_owner() if is_inside_tree() else null
	if focus != null and is_ancestor_of(focus):
		focus.release_focus()
	visible = false


## Id of the focused entry ("" when none), and the entry ids (tests).
func focused_id() -> String:
	var focus := get_viewport().gui_get_focus_owner()
	for i: int in _buttons.size():
		if _buttons[i] == focus:
			return _ids[i]
	return ""


func entry_ids() -> PackedStringArray:
	return _ids


func is_entry_enabled(id: String) -> bool:
	var i := _ids.find(id)
	return i >= 0 and not _buttons[i].disabled


func _choose(id: String) -> void:
	if not visible:
		return
	close()
	chosen.emit(id)


func _input(event: InputEvent) -> void:
	if not visible or not event.is_pressed() or event.is_echo():
		return
	# The pad's A / B are handled here so the menu does not depend on the
	# project's ui_accept / ui_cancel bindings (same as the garage menu).
	if event is InputEventJoypadButton and event.button_index == JOY_BUTTON_A:
		get_viewport().set_input_as_handled()
		var focus := get_viewport().gui_get_focus_owner()
		if focus is Button and is_ancestor_of(focus) and not (focus as Button).disabled:
			(focus as Button).pressed.emit()
		return
	if event.is_action(&"ui_cancel") or (event is InputEventJoypadButton and event.button_index == JOY_BUTTON_B):
		get_viewport().set_input_as_handled()
		if can_cancel:
			close()
			cancelled.emit()


func _label(font_size: int, colour: Color) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override(&"font_size", font_size)
	l.add_theme_color_override(&"font_color", colour)
	return l


static func _row_box(colour: Color) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = colour
	s.set_corner_radius_all(8)
	s.content_margin_left = 18
	s.content_margin_right = 18
	s.content_margin_top = 8
	s.content_margin_bottom = 8
	return s


# ----------------------------------------------------------- ready-made ----

## The map picker shown to the first player on a server in its lobby.
## `rows` from JoinFlow.picker_rows(); `focus` from JoinFlow.default_row().
func open_map_picker(server_name: String, rows: Array, focus: int) -> void:
	var entries: Array = []
	for r: Dictionary in rows:
		entries.append({"id": r.id, "title": r.title, "note": r.note, "enabled": r.available})
	var any := focus >= 0
	cancel_text = "leave the server"
	open("CHOOSE THE MAP", ("You are first on %s: pick the map everyone will ride." % server_name) if any
			else "%s offers no map that is installed on this machine." % server_name, entries, focus)


## Realistic / Arcade, `saved` preselected.
func open_mode_picker(saved: int) -> void:
	var entries: Array = []
	for m: int in HandlingMode.COUNT:
		entries.append({"id": HandlingMode.IDS[m], "title": HandlingMode.TITLES[m].to_upper(),
				"description": HandlingMode.DESCRIPTIONS[m]})
	cancel_text = "keep the current one"
	open("HANDLING", "Your own choice; other riders pick theirs. Change it any time with H (pad: R3 + Y) or in the garage.",
			entries, clampi(saved, 0, HandlingMode.COUNT - 1))


## The hint line for the device in use ("" = no back entry).
static func hint_text(back: String) -> String:
	var mgr := InputHub.manager()
	var device: int = int(mgr.get(&"device")) if mgr != null else 0
	var names: Array = [["Arrows", "Enter", "Esc"], ["D-pad / stick", "A", "B"], ["D-pad / stick", "Cross", "Circle"]][clampi(device, 0, 2)]
	return "%s: move      %s: choose" % [names[0], names[1]] + (("      %s: %s" % [names[2], back]) if not back.is_empty() else "")

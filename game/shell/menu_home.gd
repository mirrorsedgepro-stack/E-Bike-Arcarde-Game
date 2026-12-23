class_name MenuHome
extends ShellScreen
## The main menu's own list: Continue / Play / Events / Multiplayer / Garage /
## Settings / Help and tutorial / Save slot / Quit, the game title, and a card with the active save slot.
## Emits `chosen(id)`; MainMenu decides what each id opens.

signal chosen(id: String)

const ENTRIES := [
	["continue", "Continue"], ["play", "Play"], ["events", "Events"], ["multiplayer", "Multiplayer"], ["garage", "Garage"],
	["settings", "Settings"], ["help", "Help and tutorial"], ["slots", "Save slot"], ["quit", "Quit"],
]

var buttons := {}                 # id -> Button
var _slot_label: Label
var _continue_note := ""


func _build() -> void:
	can_cancel = false
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	# A soft dark band behind the list so it reads over any background.
	var band := ColorRect.new()
	band.color = Color(0.03, 0.04, 0.06, 0.72)
	band.set_anchors_preset(Control.PRESET_LEFT_WIDE)
	band.offset_right = 640
	band.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(band)
	var col := VBoxContainer.new()
	col.set_anchors_preset(Control.PRESET_LEFT_WIDE)
	col.offset_left = 90
	col.offset_right = 560
	col.offset_top = 56
	col.offset_bottom = -40
	col.add_theme_constant_override(&"separation", 10)
	add_child(col)
	col.add_child(ShellTheme.label(str(ProjectSettings.get_setting("application/config/name", "E-Bike Sim")).to_upper(), ShellTheme.FONT_TITLE))
	col.add_child(ShellTheme.label("Street, dirt and rails on electric bikes", ShellTheme.FONT_BODY, ShellTheme.COL_DIM))
	var gap := Control.new()
	gap.custom_minimum_size.y = 14
	col.add_child(gap)
	for e: Array in ENTRIES:
		var id := str(e[0])
		var b := ShellTheme.button(str(e[1]), func() -> void: chosen.emit(id), 58, ShellTheme.FONT_ROW + 2)
		b.mouse_entered.connect(func() -> void:
			if not b.disabled:
				b.grab_focus())
		col.add_child(b)
		buttons[id] = b
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(spacer)
	_slot_label = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_DIM)
	_slot_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_slot_label)
	var bar := make_prompts([["move", "Move"], ["accept", "Select"]])
	bar.alignment = BoxContainer.ALIGNMENT_BEGIN
	col.add_child(bar)
	var version := ShellTheme.label(BuildInfo.version_string(), ShellTheme.FONT_SMALL, ShellTheme.COL_DIM)
	version.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_RIGHT)
	version.offset_left = -520
	version.offset_top = -44
	version.offset_right = -24
	version.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	add_child(version)


func _refresh() -> void:
	var save := get_node_or_null(^"/root/SaveGame")
	var can_continue := false
	var s := {}
	if save != null and save.has_method(&"slot_summary"):
		s = save.call(&"slot_summary", int(save.get(&"slot")))
		can_continue = bool(save.call(&"any_slot_exists"))
	(buttons["continue"] as Button).disabled = not can_continue
	(buttons["continue"] as Button).focus_mode = Control.FOCUS_ALL if can_continue else Control.FOCUS_NONE
	(buttons["continue"] as Button).text = "Continue" + _continue_note if can_continue else "Continue"
	var slot := int(s.get("slot", 1))
	(buttons["slots"] as Button).text = "Save slot %d" % slot
	if str(s.get("status", "empty")) == "ok":
		_slot_label.text = "SLOT %d    Rider level %d    %s    %d bike%s    %s" % [slot, int(s.level), ShellTheme.money(int(s.cash)),
				int(s.bikes), "" if int(s.bikes) == 1 else "s", ShellTheme.play_time_text(int(s.play_time_s))]
	else:
		_slot_label.text = "SLOT %d    New rider" % slot
	var list: Array = []
	for e: Array in ENTRIES:
		list.append(buttons[str(e[0])])
	ShellTheme.chain_focus(list)


## Text appended to "Continue" (the map it resumes).
func set_continue_note(text: String) -> void:
	_continue_note = text
	if is_inside_tree() and not buttons.is_empty():
		_refresh()


func _first_focus() -> Control:
	var c := buttons["continue"] as Button
	return c if not c.disabled else buttons["play"]


func focused_id() -> String:
	var f := focused()
	for id: String in buttons:
		if buttons[id] == f:
			return id
	return ""

class_name MapSelect
extends ShellScreen
## Map select: the playable maps on the left, the focused map's details on the
## right (description, size, installed or not and why, best scores of the
## active save slot), a lighting choice where the map has one. A / Enter on a
## map starts it through Shell.launch_map() (loading screen -> map launcher).

signal map_chosen(id: String, env: String)

var rows: Array = []
var _list: VBoxContainer
var _buttons: Array[Button] = []
var _env: ShellOption
var _title: Label
var _kind: Label
var _desc: Label
var _size: Label
var _state: Label
var _note: Label
var _scores: Label
var _message: Label
var _focus_id := ""
var _env_choice := {}        # map id -> env id chosen in this session


func _build() -> void:
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.55)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(shade)
	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	for side: String in ["left", "right"]:
		margin.add_theme_constant_override("margin_" + side, 90)
	margin.add_theme_constant_override(&"margin_top", 60)
	margin.add_theme_constant_override(&"margin_bottom", 40)
	add_child(margin)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 16)
	margin.add_child(col)
	col.add_child(ShellTheme.label("CHOOSE A MAP", ShellTheme.FONT_HEAD))
	var split := HBoxContainer.new()
	split.add_theme_constant_override(&"separation", 28)
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(split)

	var left := VBoxContainer.new()
	left.custom_minimum_size.x = 620
	left.add_theme_constant_override(&"separation", 10)
	split.add_child(left)
	_list = VBoxContainer.new()
	_list.add_theme_constant_override(&"separation", 8)
	left.add_child(_list)
	var gap := Control.new()
	gap.custom_minimum_size.y = 8
	left.add_child(gap)
	_env = ShellOption.choice("Time of day", Shell.ENVIRONMENT_TITLES, 0)
	_env.value_changed.connect(func(v: int) -> void:
		if not _focus_id.is_empty():
			_env_choice[_focus_id] = Shell.ENVIRONMENTS[v])
	left.add_child(_env)

	var detail := ShellTheme.panel()
	detail.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	split.add_child(detail)
	var d := VBoxContainer.new()
	d.add_theme_constant_override(&"separation", 12)
	detail.add_child(d)
	_kind = ShellTheme.label("", ShellTheme.FONT_SMALL, ShellTheme.COL_FOCUS)
	d.add_child(_kind)
	_title = ShellTheme.label("", ShellTheme.FONT_HEAD + 6)
	_title.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	d.add_child(_title)
	_desc = ShellTheme.label("", ShellTheme.FONT_ROW - 2, ShellTheme.COL_DIM)
	_desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	d.add_child(_desc)
	_size = ShellTheme.label("", ShellTheme.FONT_BODY)
	d.add_child(_size)
	_state = ShellTheme.label("", ShellTheme.FONT_BODY)
	d.add_child(_state)
	_note = ShellTheme.label("", ShellTheme.FONT_SMALL, ShellTheme.COL_DIM)
	_note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	d.add_child(_note)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	d.add_child(spacer)
	d.add_child(ShellTheme.label("BEST ON THIS SAVE", ShellTheme.FONT_SMALL, ShellTheme.COL_FOCUS))
	_scores = ShellTheme.label("", ShellTheme.FONT_BODY)
	d.add_child(_scores)

	_message = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_WARN, HORIZONTAL_ALIGNMENT_CENTER)
	col.add_child(_message)
	col.add_child(make_prompts([["accept", "Ride"], ["change", "Time of day"], ["back", "Back"]]))


func _refresh() -> void:
	var save := get_node_or_null(^"/root/SaveGame")
	rows = MapSelectModel.rows(save)
	for b: Button in _buttons:
		_list.remove_child(b)
		b.queue_free()
	_buttons.clear()
	for r: Dictionary in rows:
		var text := str(r.title) if bool(r.installed) else "%s    (not installed)" % r.title
		var id := str(r.id)
		var b := ShellTheme.button(text, func() -> void: _choose(id), 58)
		if not bool(r.installed):
			b.add_theme_color_override(&"font_color", ShellTheme.COL_DIM)
		b.focus_entered.connect(func() -> void: _show(id))
		b.mouse_entered.connect(func() -> void: b.grab_focus())
		_list.add_child(b)
		_buttons.append(b)
	var chain: Array = _buttons.duplicate()
	ShellTheme.chain_focus(chain)
	_message.text = ""
	if _focus_id.is_empty() and save != null and save.has_method(&"last_map"):
		_focus_id = str(save.call(&"last_map"))
	if row_index(_focus_id) < 0:
		_focus_id = str(rows[0].id) if not rows.is_empty() else ""
	_show(_focus_id)


func _first_focus() -> Control:
	var i := row_index(_focus_id)
	return _buttons[i] if i >= 0 else null


func row_index(id: String) -> int:
	for i: int in rows.size():
		if str(rows[i].id) == id:
			return i
	return -1


func focused_id() -> String:
	var f := focused()
	var i := _buttons.find(f)
	return str(rows[i].id) if i >= 0 else ""


## The lighting the focused map would start in ("" = it has no choice).
func chosen_env(id: String) -> String:
	var i := row_index(id)
	if i < 0 or (rows[i].envs as PackedStringArray).is_empty():
		return ""
	return str(_env_choice.get(id, rows[i].default_env))


func _show(id: String) -> void:
	var i := row_index(id)
	if i < 0:
		return
	_focus_id = id
	var r: Dictionary = rows[i]
	_kind.text = str(r.kind).to_upper()
	_title.text = str(r.title)
	_desc.text = str(r.description)
	_size.text = "Size: %s" % r.size if not str(r.size).is_empty() else ""
	_size.visible = not _size.text.is_empty()
	if bool(r.installed):
		_state.text = "Installed"
		_state.add_theme_color_override(&"font_color", ShellTheme.COL_GOOD)
	else:
		_state.text = "Not installed (%d file%s missing)" % [int(r.missing), "" if int(r.missing) == 1 else "s"]
		_state.add_theme_color_override(&"font_color", ShellTheme.COL_WARN)
	_note.text = str(r.note)
	_note.visible = not _note.text.is_empty()
	_scores.text = MapSelectModel.scores_text(r)
	var envs: PackedStringArray = r.envs
	_env.disabled = envs.is_empty()
	_env.focus_mode = Control.FOCUS_NONE
	_env.caption = "Time of day" if not envs.is_empty() else "Time of day (fixed on this map)"
	_env.set_value_quiet(maxi(Shell.ENVIRONMENTS.find(chosen_env(id)), 0))
	_env._recolour()


# Left / right on a map row changes that map's time of day.
func _input(event: InputEvent) -> void:
	if is_open() and not covered and focused() in _buttons and not _env.disabled:
		var dir := _horizontal(event)
		if dir != 0:
			get_viewport().set_input_as_handled()
			_env.step(dir)
			return
	super._input(event)


func _choose(id: String) -> void:
	var i := row_index(id)
	if i < 0:
		return
	_show(id)
	if not bool(rows[i].installed):
		_message.text = "%s is not installed on this machine." % rows[i].title
		return
	_message.text = ""
	map_chosen.emit(id, chosen_env(id))

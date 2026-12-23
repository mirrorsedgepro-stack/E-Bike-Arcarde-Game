class_name EventsScreen
extends ShellScreen
## The Events page: every event of the game on the left, grouped by map; the
## focused event's details on the right (what it is, the medal targets, the
## rewards, the best result of the active save slot in the current handling
## mode). A / Enter starts it: loading screen, the event's map, countdown.
## Events on maps that are not installed, or above the rider's level, are
## listed greyed and say why. The list comes from EventsAdapter, so a build
## without events shows an empty page instead of failing.

signal event_chosen(row: Dictionary)

var rows: Array[Dictionary] = []
var _scroll: ScrollContainer
var _list: VBoxContainer
var _buttons: Array[Button] = []
var _button_rows: Array[int] = []       # button -> index into rows
var _empty: Label
var _kind: Label
var _title: Label
var _desc: Label
var _targets: Label
var _rewards: Label
var _best: Label
var _state: Label
var _message: Label
var _back: Button
var _detail: Control
var _focus_id := ""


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
	col.add_child(ShellTheme.label("EVENTS", ShellTheme.FONT_HEAD))
	var split := HBoxContainer.new()
	split.add_theme_constant_override(&"separation", 28)
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(split)

	var left := VBoxContainer.new()
	left.custom_minimum_size.x = 700
	left.add_theme_constant_override(&"separation", 10)
	split.add_child(left)
	_scroll = ScrollContainer.new()
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_scroll.follow_focus = true
	left.add_child(_scroll)
	_list = VBoxContainer.new()
	_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_list.add_theme_constant_override(&"separation", 8)
	_scroll.add_child(_list)
	_empty = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_DIM)
	_empty.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	left.add_child(_empty)
	_back = ShellTheme.button("Back", close, 52)
	_back.mouse_entered.connect(func() -> void: _back.grab_focus())
	left.add_child(_back)

	var detail := ShellTheme.panel()
	detail.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	split.add_child(detail)
	_detail = detail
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
	_state = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_WARN)
	_state.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	d.add_child(_state)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	d.add_child(spacer)
	d.add_child(ShellTheme.label("MEDAL TARGETS", ShellTheme.FONT_SMALL, ShellTheme.COL_FOCUS))
	_targets = ShellTheme.label("", ShellTheme.FONT_BODY)
	_targets.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	d.add_child(_targets)
	_rewards = ShellTheme.label("", ShellTheme.FONT_SMALL, ShellTheme.COL_CASH)
	_rewards.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	d.add_child(_rewards)
	d.add_child(ShellTheme.label("YOUR BEST ON THIS SAVE", ShellTheme.FONT_SMALL, ShellTheme.COL_FOCUS))
	_best = ShellTheme.label("", ShellTheme.FONT_BODY)
	d.add_child(_best)

	_message = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_WARN, HORIZONTAL_ALIGNMENT_CENTER)
	col.add_child(_message)
	col.add_child(make_prompts([["move", "Event"], ["accept", "Start"], ["back", "Back"]]))


func _refresh() -> void:
	rows = EventsAdapter.rows()
	for child: Node in _list.get_children():
		_list.remove_child(child)
		child.queue_free()
	_buttons.clear()
	_button_rows.clear()
	var map := ""
	for i: int in rows.size():
		var r := rows[i]
		if str(r.map_id) != map:
			map = str(r.map_id)
			var head := ShellTheme.label(str(r.map_title).to_upper() + ("" if bool(r.installed) else "    (not installed)"),
					ShellTheme.FONT_SMALL, ShellTheme.COL_FOCUS if bool(r.installed) else ShellTheme.COL_DIM)
			_list.add_child(head)
		var medal := clampi(int(r.get("medal", 0)), 0, 3)
		var text := str(r.title)
		if medal > 0:
			text += "    %s" % EventsAdapter.MEDAL_TITLES[medal].to_upper()
		var b := ShellTheme.button(text, func() -> void: _choose(i), 52, ShellTheme.FONT_BODY + 3)
		b.clip_text = true
		if not EventsAdapter.blocked_reason(r).is_empty():
			b.add_theme_color_override(&"font_color", ShellTheme.COL_DIM)
		b.focus_entered.connect(func() -> void: _show(i))
		b.mouse_entered.connect(func() -> void: b.grab_focus())
		_list.add_child(b)
		_buttons.append(b)
		_button_rows.append(i)
	_empty.visible = rows.is_empty()
	_scroll.visible = not rows.is_empty()
	_detail.visible = not rows.is_empty()
	if rows.is_empty():
		_empty.text = "No events are installed in this build." if not EventsAdapter.available() \
				else "There are no events yet. They appear here when event data is added."
	var chain: Array = []
	chain.append_array(_buttons)
	chain.append(_back)
	ShellTheme.chain_focus(chain)
	_message.text = ""
	if row_index(_focus_id) < 0:
		_focus_id = str(rows[0].id) if not rows.is_empty() else ""
	if not rows.is_empty():
		_show(row_index(_focus_id))


func _first_focus() -> Control:
	var i := row_index(_focus_id)
	return _buttons[i] if i >= 0 else _back


func row_index(id: String) -> int:
	for i: int in rows.size():
		if str(rows[i].id) == id:
			return i
	return -1


func focused_id() -> String:
	var i := _buttons.find(focused())
	return str(rows[i].id) if i >= 0 else ""


func _show(i: int) -> void:
	if i < 0 or i >= rows.size():
		return
	var r := rows[i]
	_focus_id = str(r.id)
	_kind.text = ("%s    %s" % [str(r.get("type_title", "Event")), str(r.map_title)]).to_upper()
	_title.text = str(r.title)
	_desc.text = str(r.get("description", ""))
	_state.text = EventsAdapter.blocked_reason(r)
	_state.visible = not _state.text.is_empty()
	_targets.text = EventsAdapter.targets_text(r)
	_rewards.text = EventsAdapter.rewards_text(r)
	_best.text = EventsAdapter.best_text(r)
	_message.text = ""


func _choose(i: int) -> void:
	if i < 0 or i >= rows.size():
		return
	_show(i)
	var reason := EventsAdapter.blocked_reason(rows[i])
	if not reason.is_empty():
		_message.text = reason
		ShellTheme.sound(&"deny")
		return
	event_chosen.emit(rows[i])

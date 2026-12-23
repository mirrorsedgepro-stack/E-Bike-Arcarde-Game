class_name SlotPicker
extends ShellScreen
## The three save slots side by side: rider level, cash, bikes owned, time
## ridden, last map. A / Enter makes the focused slot the active one (an empty
## slot starts a new rider); X / Delete empties a slot after a confirmation
## (its file is moved to saves/backup, never destroyed).

signal slot_picked(slot: int)

var summaries: Array = []
var _cards: Array[Button] = []
var _card_labels: Array = []          # per card: { head, body, state }
var _message: Label
var _confirm: ChoiceMenu
var _confirm_slot := 0


func _build() -> void:
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.55)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 18)
	center.add_child(col)
	col.add_child(ShellTheme.label("SAVE SLOTS", ShellTheme.FONT_HEAD))
	col.add_child(ShellTheme.label("Each slot is its own rider: level, cash, garage, records and handling choice.",
			ShellTheme.FONT_BODY, ShellTheme.COL_DIM))
	var row := HBoxContainer.new()
	row.add_theme_constant_override(&"separation", 22)
	col.add_child(row)
	for n: int in range(1, _slot_count() + 1):
		var card := ShellTheme.button("", func() -> void: _pick(n), 330)
		card.custom_minimum_size = Vector2(430, 400)
		card.mouse_entered.connect(func() -> void: card.grab_focus())
		row.add_child(card)
		var box := VBoxContainer.new()
		box.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		box.offset_left = 24
		box.offset_right = -24
		box.offset_top = 20
		box.offset_bottom = -20
		box.add_theme_constant_override(&"separation", 8)
		box.mouse_filter = Control.MOUSE_FILTER_IGNORE
		card.add_child(box)
		var head := ShellTheme.label("SLOT %d" % n, ShellTheme.FONT_HEAD - 4)
		box.add_child(head)
		var state := ShellTheme.label("", ShellTheme.FONT_SMALL, ShellTheme.COL_DIM)
		box.add_child(state)
		var body := ShellTheme.label("", ShellTheme.FONT_ROW - 2)
		body.add_theme_constant_override(&"line_spacing", 8)
		body.size_flags_vertical = Control.SIZE_EXPAND_FILL
		box.add_child(body)
		_cards.append(card)
		_card_labels.append({"head": head, "body": body, "state": state})
		card.focus_entered.connect(_recolour)
		card.focus_exited.connect(_recolour)
	ShellTheme.chain_focus(_cards, true)
	_message = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_WARN, HORIZONTAL_ALIGNMENT_CENTER)
	col.add_child(_message)
	col.add_child(make_prompts([["accept", "Use this slot"], [_delete_glyph(), "Empty the slot"], ["back", "Back"]]))
	_confirm = ChoiceMenu.new()
	add_child(_confirm)
	_confirm.chosen.connect(_on_confirm)
	_confirm.cancelled.connect(func() -> void:
		covered = false
		focus_first())


func _delete_glyph() -> Dictionary:
	return {"kind": "key", "text": "Del / X"}


func _save() -> Node:
	return get_node_or_null(^"/root/SaveGame")


func _slot_count() -> int:
	var save := _save()
	return int(save.get(&"SLOT_COUNT")) if save != null and save.get(&"SLOT_COUNT") != null else 3


func _refresh() -> void:
	var save := _save()
	summaries.clear()
	for i: int in _cards.size():
		var s: Dictionary = save.call(&"slot_summary", i + 1) if save != null and save.has_method(&"slot_summary") else {"slot": i + 1, "status": "empty", "exists": false, "active": i == 0}
		summaries.append(s)
		var labels: Dictionary = _card_labels[i]
		(labels.head as Label).text = "SLOT %d" % (i + 1)
		(labels.state as Label).text = "IN USE NOW" if bool(s.get("active", false)) else ""
		(labels.body as Label).text = summary_text(s)
	_message.text = ""
	_recolour()


## The card text for one slot summary (SaveGame.slot_summary()).
static func summary_text(s: Dictionary) -> String:
	match str(s.get("status", "empty")):
		"empty":
			return "Empty\n\nStart a new rider here."
		"corrupt":
			return "This save cannot be read.\n\nIt is kept untouched;\nemptying the slot moves it\nto saves/backup."
	var lines := PackedStringArray()
	lines.append("Rider level %d" % int(s.get("level", 1)))
	lines.append("Cash %s" % ShellTheme.money(int(s.get("cash", 0))))
	var bikes := int(s.get("bikes", 1))
	lines.append("%d bike%s" % [bikes, "" if bikes == 1 else "s"])
	var ridden := int(s.get("play_time_s", 0))
	lines.append("Ridden %s" % ShellTheme.play_time_text(ridden) if ridden > 0 else "Not ridden yet")
	var last := str(s.get("last_map", ""))
	if not last.is_empty():
		var def := MapRegistry.get_map(StringName(last))
		lines.append("Last: %s" % (def.title if def != null else last))
	if not str(s.get("handling", "")).is_empty():
		lines.append("Handling: %s" % str(s.handling).capitalize())
	return "\n".join(lines)


func _recolour() -> void:
	for i: int in _cards.size():
		var dark := _cards[i].has_focus()
		var labels: Dictionary = _card_labels[i]
		(labels.head as Label).add_theme_color_override(&"font_color", Color(0.05, 0.05, 0.05) if dark else ShellTheme.COL_TEXT)
		(labels.body as Label).add_theme_color_override(&"font_color", Color(0.05, 0.05, 0.05) if dark else ShellTheme.COL_TEXT)
		(labels.state as Label).add_theme_color_override(&"font_color", Color(0.15, 0.10, 0.02) if dark else ShellTheme.COL_FOCUS)


func _first_focus() -> Control:
	for i: int in summaries.size():
		if bool(summaries[i].get("active", false)):
			return _cards[i]
	return _cards[0] if not _cards.is_empty() else null


func focused_slot() -> int:
	return _cards.find(focused()) + 1


func _pick(n: int) -> void:
	var save := _save()
	if save == null or not save.has_method(&"select_slot"):
		return
	if str(summaries[n - 1].get("status", "")) == "corrupt":
		_message.text = "Slot %d cannot be read. Empty it first (its file is kept in saves/backup)." % n
		return
	if not bool(save.call(&"select_slot", n)):
		_message.text = "Could not open slot %d." % n
		return
	slot_picked.emit(n)
	close()


func ask_delete(n: int) -> void:
	if n < 1 or n > summaries.size() or str(summaries[n - 1].get("status", "empty")) == "empty":
		return
	_confirm_slot = n
	covered = true
	_confirm.cancel_text = "keep it"
	_confirm.open("EMPTY SLOT %d?" % n, "The rider in this slot is removed from the game. The file is moved to saves/backup, not destroyed.", [
		{"id": "keep", "title": "Keep the slot"},
		{"id": "delete", "title": "Empty slot %d" % n}], 0)


func _on_confirm(id: String) -> void:
	covered = false
	if id == "delete":
		var save := _save()
		if save != null and bool(save.call(&"delete_slot", _confirm_slot)):
			_message.text = "Slot %d is empty. Its file is in saves/backup." % _confirm_slot
		else:
			_message.text = "Slot %d could not be emptied." % _confirm_slot
	_refresh()
	var keep := _confirm_slot
	(func() -> void:
		if is_open() and keep >= 1 and keep <= _cards.size():
			_cards[keep - 1].grab_focus()).call_deferred()


func _input(event: InputEvent) -> void:
	if is_open() and not covered and event.is_pressed() and not event.is_echo():
		var del := (event is InputEventKey and (event as InputEventKey).keycode == KEY_DELETE) \
				or (event is InputEventJoypadButton and (event as InputEventJoypadButton).button_index == JOY_BUTTON_X)
		if del and focused_slot() > 0:
			get_viewport().set_input_as_handled()
			ask_delete(focused_slot())
			return
	super._input(event)

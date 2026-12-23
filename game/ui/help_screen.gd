class_name HelpScreen
extends ShellScreen
## "How to ride": every mechanic on one screen, a topic list on the left and
## the chosen topic on the right (HelpContent.PAGES). Buttons are InputGlyphs,
## so the page shows the device in the player's hands and follows rebinding.
## Opened from the main menu (Help) and from the pause menu.
##
##   var help := HelpScreen.in_layer(self)       # own CanvasLayer (pause menu)
##   help.open()                                  # or help.open_page("grind")
##
## `tutorial_requested` fires from the "Play the tutorial" button, shown only
## while something is connected to it.

signal tutorial_requested

const KEY_COLUMN := 330.0
const TEXT_WIDTH := 690.0

var page := 0
var _topics: Array[Button] = []
var _title: Label
var _intro: Label
var _rows: VBoxContainer
var _back: Button
var _tutorial: Button


## A row of glyphs for `actions`; on a controller `pad_text` (when given)
## replaces them. Rebuilt when the device changes.
class Keys extends HBoxContainer:
	var actions: Array = []
	var pad_text := ""
	## The row (this node's parent) is hidden on a controller: the action has no pad binding.
	var kbm_only := false
	var glyph_height := 30.0

	func _ready() -> void:
		add_theme_constant_override(&"separation", 8)
		mouse_filter = Control.MOUSE_FILTER_IGNORE
		var mgr := InputHub.manager()
		if mgr != null:
			mgr.connect(&"device_changed", func(_d: int) -> void: fill())
		fill()

	func fill() -> void:
		for child: Node in get_children():
			remove_child(child)
			child.queue_free()
		if kbm_only and get_parent() is Control:
			(get_parent() as Control).visible = InputHub.is_kbm()
		if not pad_text.is_empty() and not InputHub.is_kbm():
			var g := InputGlyph.new()
			g.glyph_height = glyph_height
			g.set_glyph({"kind": "key", "text": pad_text})
			add_child(g)
			return
		for a: StringName in actions:
			var g := InputGlyph.new()
			g.glyph_height = glyph_height
			g.action = a
			add_child(g)


## A HelpScreen in its own CanvasLayer above the pause menu.
static func in_layer(parent: Node, layer_index: int = 63) -> HelpScreen:
	var layer := CanvasLayer.new()
	layer.name = "HelpLayer"
	layer.layer = layer_index
	layer.process_mode = Node.PROCESS_MODE_ALWAYS
	parent.add_child(layer)
	var screen := HelpScreen.new()
	screen.name = "HelpScreen"
	layer.add_child(screen)
	return screen


func _build() -> void:
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.6)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)
	var panel := ShellTheme.panel()
	center.add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 14)
	panel.add_child(col)
	col.add_child(ShellTheme.label("HOW TO RIDE", ShellTheme.FONT_HEAD))
	var body := HBoxContainer.new()
	body.add_theme_constant_override(&"separation", 28)
	col.add_child(body)

	var list := VBoxContainer.new()
	list.custom_minimum_size.x = 400
	list.add_theme_constant_override(&"separation", 8)
	body.add_child(list)
	for i: int in HelpContent.PAGES.size():
		var b := ShellTheme.button(str(HelpContent.PAGES[i].title), Callable(), 52, ShellTheme.FONT_BODY + 2)
		b.focus_entered.connect(func() -> void: show_page(i))
		b.mouse_entered.connect(func() -> void: b.grab_focus())
		list.add_child(b)
		_topics.append(b)
	var gap := Control.new()
	gap.size_flags_vertical = Control.SIZE_EXPAND_FILL
	list.add_child(gap)
	_tutorial = ShellTheme.button("Play the tutorial", func() -> void: tutorial_requested.emit(), 52, ShellTheme.FONT_BODY + 2)
	_tutorial.mouse_entered.connect(func() -> void: _tutorial.grab_focus())
	list.add_child(_tutorial)
	_back = ShellTheme.button("Back", close, 52, ShellTheme.FONT_BODY + 2)
	_back.mouse_entered.connect(func() -> void: _back.grab_focus())
	list.add_child(_back)

	var content := VBoxContainer.new()
	content.custom_minimum_size = Vector2(KEY_COLUMN + TEXT_WIDTH + 24.0, 700)
	content.add_theme_constant_override(&"separation", 12)
	body.add_child(content)
	_title = ShellTheme.label("", ShellTheme.FONT_ROW + 4, ShellTheme.COL_FOCUS)
	content.add_child(_title)
	_intro = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_TEXT)
	_intro.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_intro.custom_minimum_size.x = KEY_COLUMN + TEXT_WIDTH
	content.add_child(_intro)
	_rows = VBoxContainer.new()
	_rows.add_theme_constant_override(&"separation", 10)
	content.add_child(_rows)
	col.add_child(make_prompts([["move", "Topic"], ["back", "Back"]]))


func _refresh() -> void:
	_tutorial.visible = not tutorial_requested.get_connections().is_empty()
	var chain: Array = []
	chain.append_array(_topics)
	chain.append(_tutorial)
	chain.append(_back)
	ShellTheme.chain_focus(chain)
	show_page(page)


func _first_focus() -> Control:
	return _topics[page]


## Opens the screen on the page with this id ("power", "grind", ...).
func open_page(id: String) -> void:
	for i: int in HelpContent.PAGES.size():
		if str(HelpContent.PAGES[i].id) == id:
			page = i
	open()


func show_page(index: int) -> void:
	page = clampi(index, 0, HelpContent.PAGES.size() - 1)
	var p: Dictionary = HelpContent.PAGES[page]
	for i: int in _topics.size():
		_topics[i].add_theme_color_override(&"font_color", ShellTheme.COL_FOCUS if i == page else ShellTheme.COL_TEXT)
	_title.text = str(p.title).to_upper()
	_intro.text = str(p.intro)
	_intro.visible = not str(p.intro).is_empty()
	for child: Node in _rows.get_children():
		_rows.remove_child(child)
		child.queue_free()
	for row: Dictionary in p.rows:
		var line := HBoxContainer.new()
		line.add_theme_constant_override(&"separation", 16)
		var keys := Keys.new()
		keys.actions = row.actions
		keys.pad_text = str(row.get("pad_text", ""))
		keys.kbm_only = bool(row.get("kbm_only", false))
		keys.custom_minimum_size.x = KEY_COLUMN
		keys.size_flags_vertical = Control.SIZE_SHRINK_BEGIN
		line.add_child(keys)
		var text := ShellTheme.label(str(row.text), ShellTheme.FONT_BODY - 1)
		text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		text.custom_minimum_size.x = TEXT_WIDTH
		line.add_child(text)
		_rows.add_child(line)
	if not (p.notes as Array).is_empty():
		var gap := Control.new()
		gap.custom_minimum_size.y = 4
		_rows.add_child(gap)
	for note: String in p.notes:
		var l := ShellTheme.label(note, ShellTheme.FONT_BODY - 1, ShellTheme.COL_DIM)
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		l.custom_minimum_size.x = KEY_COLUMN + TEXT_WIDTH
		_rows.add_child(l)


## Text of the page on screen: title, rows, notes (tests).
func page_text() -> String:
	var out := PackedStringArray([_title.text, _intro.text])
	for child: Node in _rows.find_children("*", "Label", true, false):
		out.append((child as Label).text)
	return "\n".join(out)

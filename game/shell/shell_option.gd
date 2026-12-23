class_name ShellOption
extends Button
## One settings row: a caption on the left and "<  value  >" on the right.
## Left / right (keys, D-pad, stick) step the value, A / Enter / click step
## forward (a click on the "<" side steps back). Two flavours:
##
##   ShellOption.choice("Quality", ["Mini PC", "Balanced", "High"], 0)
##   ShellOption.slider("Master volume", 0, 100, 5, 80, "%")
##
## `value_changed(index_or_value)` fires on every step.

signal value_changed(value: int)

var caption := ""
var choices: PackedStringArray = []
var value := 0
var lo := 0
var hi := 0
var step_size := 1
var suffix := ""
## Slider text for the lowest value ("" = the number), e.g. "Auto" or "Off".
var lo_text := ""
var wrap := true

var _caption_label: Label
var _value_label: Label
var _click_x := -1.0


static func choice(p_caption: String, p_choices: PackedStringArray, index: int) -> ShellOption:
	var o := ShellOption.new()
	o.caption = p_caption
	o.choices = p_choices
	o.lo = 0
	o.hi = p_choices.size() - 1
	o.value = clampi(index, 0, maxi(o.hi, 0))
	return o


static func slider(p_caption: String, p_lo: int, p_hi: int, p_step: int, p_value: int, p_suffix := "", p_lo_text := "") -> ShellOption:
	var o := ShellOption.new()
	o.caption = p_caption
	o.lo = p_lo
	o.hi = p_hi
	o.step_size = p_step
	o.suffix = p_suffix
	o.lo_text = p_lo_text
	o.wrap = false
	o.value = clampi(p_value, p_lo, p_hi)
	return o


static func toggle(p_caption: String, on: bool) -> ShellOption:
	return choice(p_caption, PackedStringArray(["Off", "On"]), 1 if on else 0)


func _ready() -> void:
	custom_minimum_size = Vector2(0, 52)
	focus_mode = Control.FOCUS_ALL
	ShellTheme.style_button(self, ShellTheme.FONT_BODY + 2)
	text = ""
	var row := HBoxContainer.new()
	row.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	row.offset_left = 18
	row.offset_right = -18
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(row)
	_caption_label = ShellTheme.label(caption, ShellTheme.FONT_BODY + 2)
	_caption_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_caption_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_caption_label.size_flags_vertical = Control.SIZE_EXPAND_FILL
	row.add_child(_caption_label)
	_value_label = ShellTheme.label("", ShellTheme.FONT_BODY + 2, ShellTheme.COL_TEXT, HORIZONTAL_ALIGNMENT_CENTER)
	_value_label.custom_minimum_size.x = 300
	_value_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_value_label.size_flags_vertical = Control.SIZE_EXPAND_FILL
	row.add_child(_value_label)
	focus_entered.connect(_recolour)
	focus_exited.connect(_recolour)
	pressed.connect(_on_pressed)
	_refresh()


func value_text() -> String:
	if not choices.is_empty():
		return choices[clampi(value, 0, choices.size() - 1)]
	if value == lo and not lo_text.is_empty():
		return lo_text
	return "%d%s" % [value, suffix]


func set_value_quiet(v: int) -> void:
	value = clampi(v, lo, hi)
	_refresh()


## Moves one step in `direction` (-1 / +1). Returns true when the value changed.
func step(direction: int) -> bool:
	var next := value + direction * step_size
	if next > hi:
		next = lo if wrap else hi
	elif next < lo:
		next = hi if wrap else lo
	if next == value:
		if direction != 0:
			ShellTheme.sound(&"deny")           # the end of a slider
		return false
	value = next
	_refresh()
	ShellTheme.sound(&"move")
	value_changed.emit(value)
	return true


func _refresh() -> void:
	if _value_label == null:
		return
	_caption_label.text = caption
	_value_label.text = "<   %s   >" % value_text()
	_recolour()


func _recolour() -> void:
	if _value_label == null:
		return
	var dark := has_focus()
	var c := Color(0.05, 0.05, 0.05) if dark else ShellTheme.COL_TEXT
	_caption_label.add_theme_color_override(&"font_color", c if not disabled else Color(1, 1, 1, 0.35))
	_value_label.add_theme_color_override(&"font_color", c if not disabled else Color(1, 1, 1, 0.35))


func _gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.pressed:
		_click_x = (event as InputEventMouseButton).position.x


func _on_pressed() -> void:
	var back := false
	if _click_x >= 0.0 and _value_label != null:
		back = _click_x < _value_label.position.x + 18.0 + _value_label.size.x * 0.5 and _click_x >= _value_label.position.x
	_click_x = -1.0
	if not step(-1 if back else 1) and not wrap:
		step(0)

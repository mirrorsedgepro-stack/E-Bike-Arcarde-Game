class_name SpotBuilderPanel
extends CanvasLayer
## The Spot Builder's catalogue (left) and status line. Clicking a row selects
## the piece; the rows never take keyboard focus, so W A S D keep flying the
## camera.

const COL_PANEL := Color(0.08, 0.10, 0.13, 0.90)
const COL_FOCUS := Color(0.95, 0.55, 0.10)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.60, 0.64, 0.70)
const COL_WARN := Color(1.0, 0.45, 0.35)

var builder: SpotBuilder

var _rows: Array[Button] = []
var _count: Label
var _state: Label
var _status: Label
var _prompts: InputPromptBar


func _ready() -> void:
	layer = 45
	process_mode = Node.PROCESS_MODE_ALWAYS
	var panel := PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = COL_PANEL
	box.set_corner_radius_all(8)
	box.set_content_margin_all(16)
	panel.add_theme_stylebox_override(&"panel", box)
	panel.set_anchors_preset(Control.PRESET_TOP_LEFT)
	panel.position = Vector2(24, 70)
	panel.custom_minimum_size = Vector2(280, 0)
	add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 6)
	panel.add_child(col)
	col.add_child(_label("SPOT BUILDER", 26, COL_TEXT))
	_count = _label("", 18, COL_DIM)
	col.add_child(_count)
	var i := 0
	for p: Dictionary in SpotCatalog.PIECES:
		var b := Button.new()
		b.text = "%d   %s" % [i + 1, p.title]
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.focus_mode = Control.FOCUS_NONE
		b.custom_minimum_size = Vector2(0, 36)
		b.add_theme_font_size_override(&"font_size", 19)
		b.pressed.connect(func() -> void: builder.select(_rows.find(b)))
		col.add_child(b)
		_rows.append(b)
		i += 1
	_state = _label("", 18, COL_TEXT)
	col.add_child(_state)
	_status = _label("", 24, COL_WARN)
	_status.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_status.offset_top = 90
	_status.offset_left = -500
	_status.offset_right = 500
	_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_status.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_status)
	refresh()


func refresh() -> void:
	if builder == null or _count == null:
		return
	if builder.online():
		_count.text = "%d / %d of your pieces  (%d on the server)" % [builder.piece_count(), builder.piece_limit(), builder.net_pieces().size()]
	else:
		_count.text = "%d / %d pieces" % [builder.piece_count(), builder.piece_limit()]
	for i in _rows.size():
		_rows[i].modulate = COL_FOCUS if i == builder.selected else Color.WHITE
	_state.text = "Rotation %d deg\nSlope align: %s" % [roundi(builder.yaw_deg), "ON" if builder.slope_align else "off"]


func set_status(text: String) -> void:
	if _status != null and _status.text != text:
		_status.text = text


func _label(text: String, font_size: int, colour: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override(&"font_size", font_size)
	l.add_theme_color_override(&"font_color", colour)
	return l

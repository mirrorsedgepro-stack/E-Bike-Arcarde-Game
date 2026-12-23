class_name RailKingBanner
extends Control
## "KING OF THE RAIL": a small panel on the left edge, shown while the player
## rides near a named rail spot whose record somebody ELSE holds - holder,
## distance (m, one decimal), combo XP when there is one, the handling-mode
## tag ("[SIM]" / "[ARCADE]") and the spot's title. Offline it shows the
## player's own personal best as "YOUR BEST". Taking a record flashes
## "NEW RAIL RECORD" (offline "NEW PERSONAL BEST") in the same panel.
##
##   var banner := RailKingBanner.create(records)   # a SpotRecords node
##   layer.add_child(banner)
##
## Layout: 380 x 132 px at the left edge, from 6 px below the vertical centre
## (1080p: y 546..678). Free of the debug text (top-left, ends at y 520), the
## bottom-left info label (starts 250 px above the bottom), the centre column
## (toasts, heat banner, stamps: x within 640 px of the centre) and the whole
## right-hand column (frame times, scoreboard, stunt block).
##
## Cost: nothing is drawn or allocated while no spot is near; the distance
## check runs at 4 Hz over the spot table (packed arrays, no allocations) and
## the panel is rebuilt only when the spot, the mode or the records change.

const WIDTH := 380.0
const HEIGHT := 132.0
const LEFT := 28.0
const TOP := 6.0                   ## below the vertical centre
const PAD := 14.0
const POLL_S := 0.25
const TOAST_S := 4.5
const COL_BG := Color(0.04, 0.05, 0.07, 0.62)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.66, 0.70, 0.76)
const COL_GOLD := Color(1.0, 0.84, 0.25)
const COL_TOAST_BG := Color(0.20, 0.14, 0.02, 0.78)

var records: SpotRecords

var _canvas: Control
var _bg := StyleBoxFlat.new()
var _toast_bg := StyleBoxFlat.new()
var _poll_t := 0.0
var _state: Dictionary = {}        ## SpotRecords.banner_state() of the spot on show
var _spot := &""
var _mode := -1
var _revision := -1
var _forced := false
var _toast: Dictionary = {}        ## { heading, title, value, tag }
var _toast_until_ms := 0
# Draw strings, built when the state changes (not per frame).
var _line_value := ""
var _line_xp := ""


static func create(p_records: SpotRecords) -> RailKingBanner:
	var b := RailKingBanner.new()
	b.name = "RailKingBanner"
	b.records = p_records
	return b


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_bg.bg_color = COL_BG
	_bg.set_corner_radius_all(10)
	_toast_bg.bg_color = COL_TOAST_BG
	_toast_bg.set_corner_radius_all(10)
	_toast_bg.border_color = COL_GOLD
	_toast_bg.set_border_width_all(2)
	_canvas = Control.new()
	_canvas.name = "Panel"
	_canvas.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_canvas.set_anchors_preset(Control.PRESET_CENTER_LEFT)
	_canvas.offset_left = LEFT
	_canvas.offset_right = LEFT + WIDTH
	_canvas.offset_top = TOP
	_canvas.offset_bottom = TOP + HEIGHT
	_canvas.visible = false
	_canvas.draw.connect(_draw_panel)
	add_child(_canvas)
	if records != null:
		records.record_taken.connect(_on_record_taken)


## True while the panel (banner or toast) is on screen.
func is_showing() -> bool:
	return _canvas != null and _canvas.visible


## The banner state on show ({} when hidden or a toast is up).
func shown_state() -> Dictionary:
	return _state if is_showing() and _toast.is_empty() else {}


## The toast on show ({} when none): { heading, title, value, tag }.
func shown_toast() -> Dictionary:
	return _toast


## Screenshot / test hook: shows the banner with exactly this content until
## debug_hide(), whatever the player's position or the records are.
## `holder` "" = the offline "YOUR BEST" form.
func debug_show(spot_id: StringName, holder: String, distance_m: float, xp: int, mode: int) -> void:
	_forced = true
	_toast = {}
	_set_state({"show": true, "kind": &"king" if not holder.is_empty() else &"best", "spot_id": spot_id,
		"title": SpotRecords.spot_title(spot_id), "heading": "KING OF THE RAIL" if not holder.is_empty() else "YOUR BEST",
		"holder": holder if not holder.is_empty() else SpotRecords.LOCAL_HOLDER, "distance_m": distance_m, "xp": xp,
		"xp_holder": "", "mode": mode,
		"tag": records.mode_tag(mode) if records != null else SpotRecords.FALLBACK_TAGS[clampi(mode, 0, 1)]})


## Screenshot / test hook: the record toast, until debug_hide().
func debug_toast(spot_id: StringName, board: StringName, value: float, mode: int) -> void:
	_forced = true
	_on_record_taken(spot_id, board, value, mode)
	_toast_until_ms = 0x7FFFFFFFFFFF


func debug_hide() -> void:
	_forced = false
	_toast = {}
	_spot = &""
	_revision = -1
	_set_state({})


## Runs the 4 Hz check now (tests).
func poll_now() -> void:
	_poll()


func _process(delta: float) -> void:
	_poll_t -= delta
	if _poll_t > 0.0:
		return
	_poll_t = POLL_S
	_poll()


func _poll() -> void:
	if not _toast.is_empty() and Time.get_ticks_msec() >= _toast_until_ms:
		_toast = {}
		_revision = -1                 # rebuild whatever is underneath
		if _forced:
			_canvas.queue_redraw()
	if _forced or records == null or not is_instance_valid(records):
		return
	var spot := &""
	if records.has_player():
		spot = records.nearest_spot(records.player_position())
	var mode := records.current_mode()
	if spot == _spot and mode == _mode and records.revision == _revision:
		return
	_spot = spot
	_mode = mode
	_revision = records.revision
	_set_state(records.banner_state(spot, mode) if spot != &"" else {})


func _set_state(state: Dictionary) -> void:
	_state = state if bool(state.get("show", false)) else {}
	if not _state.is_empty():
		_line_value = "%.1f m" % float(_state.distance_m) if float(_state.distance_m) > 0.0 else ""
		_line_xp = ""
		if int(_state.xp) > 0:
			_line_xp = "%s XP" % ScoreboardModel.format_score(int(_state.xp))
			if not str(_state.xp_holder).is_empty():
				_line_xp += "  " + str(_state.xp_holder)
	_canvas.visible = not _state.is_empty() or not _toast.is_empty()
	_canvas.queue_redraw()


func _on_record_taken(spot_id: StringName, board: StringName, value: float, mode: int) -> void:
	var online := records != null and is_instance_valid(records) and records.is_online()
	_toast = {
		"heading": "NEW RAIL RECORD" if online else "NEW PERSONAL BEST",
		"title": SpotRecords.spot_title(spot_id),
		"value": "%.1f m" % value if board == SpotRecords.BOARD_DISTANCE else "%s XP" % ScoreboardModel.format_score(int(value)),
		"tag": records.mode_tag(mode) if records != null and is_instance_valid(records) else SpotRecords.FALLBACK_TAGS[clampi(mode, 0, 1)],
	}
	_toast_until_ms = Time.get_ticks_msec() + int(TOAST_S * 1000.0)
	_canvas.visible = true
	_canvas.queue_redraw()


func _draw_panel() -> void:
	var font := ThemeDB.fallback_font
	var w := WIDTH
	var inner := w - PAD * 2.0
	if not _toast.is_empty():
		_canvas.draw_style_box(_toast_bg, Rect2(0, 0, w, HEIGHT))
		_canvas.draw_string(font, Vector2(PAD, 28), str(_toast.heading), HORIZONTAL_ALIGNMENT_LEFT, inner - 90, 20, COL_GOLD)
		_canvas.draw_string(font, Vector2(PAD, 28), str(_toast.tag), HORIZONTAL_ALIGNMENT_RIGHT, inner, 15, COL_DIM)
		_canvas.draw_string(font, Vector2(PAD, 58), str(_toast.title), HORIZONTAL_ALIGNMENT_LEFT, inner, 20, COL_TEXT)
		_canvas.draw_string(font, Vector2(PAD, 104), str(_toast.value), HORIZONTAL_ALIGNMENT_LEFT, inner, 38, COL_GOLD)
		return
	if _state.is_empty():
		return
	_canvas.draw_style_box(_bg, Rect2(0, 0, w, HEIGHT))
	_canvas.draw_string(font, Vector2(PAD, 24), str(_state.heading), HORIZONTAL_ALIGNMENT_LEFT, inner - 90, 15, COL_DIM)
	_canvas.draw_string(font, Vector2(PAD, 24), str(_state.tag), HORIZONTAL_ALIGNMENT_RIGHT, inner, 15, COL_DIM)
	_canvas.draw_string(font, Vector2(PAD, 50), str(_state.title), HORIZONTAL_ALIGNMENT_LEFT, inner, 19, COL_TEXT)
	_canvas.draw_string(font, Vector2(PAD, 84), str(_state.holder), HORIZONTAL_ALIGNMENT_LEFT, inner - 130, 27, COL_GOLD)
	_canvas.draw_string(font, Vector2(PAD, 84), _line_value, HORIZONTAL_ALIGNMENT_RIGHT, inner, 27, COL_TEXT)
	if not _line_xp.is_empty():
		_canvas.draw_string(font, Vector2(PAD, 114), _line_xp, HORIZONTAL_ALIGNMENT_RIGHT, inner, 17, COL_DIM)

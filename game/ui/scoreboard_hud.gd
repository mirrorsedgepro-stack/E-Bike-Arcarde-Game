class_name ScoreboardHud
extends Control
## Compact scoreboard in the top-right corner: rank, name, handling tag (R / A)
## and the best single banked combo of every player this map session; the
## local player's row is highlighted. Offline it is the local player alone
## plus the saved personal best for the map ("PB").
##
##   var board := ScoreboardHud.new()
##   layer.add_child(board)
##   board.bind_offline(scorer, handling, "tokyo")   # StuntScorer.combo_banked feeds it
##   board.bind_online(net_client)                   # after WELCOME; go_offline() after
##
## Redraws only when the data changes (ScoreboardModel.revision). The panel
## spans y 112..340 px at most (8 rows): below the frame-time readout, above
## the stunt HUD's right-hand block (which reads `panel_bottom()` and makes room, see
## HudZones), right of the F3 overlay. `layout_changed(bottom)` reports how far
## down it reaches.

signal layout_changed(bottom: float)

const SAVE_SECTION := "scores"
const GROUP := &"hud_scoreboard"
const WIDTH := HudZones.COLUMN_W
const RIGHT := HudZones.RIGHT_MARGIN
const TOP := HudZones.SCOREBOARD_TOP
const PAD := 10.0
const TITLE_H := 24.0
const ROW_H := 23.0
const COL_BG := Color(0.04, 0.05, 0.07, 0.62)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.66, 0.70, 0.76)
const COL_LOCAL := Color(1.0, 0.84, 0.25)
const COL_LOCAL_BG := Color(1.0, 0.72, 0.10, 0.22)

var model := ScoreboardModel.new()
var map_id := ""
var player_name := "You"

var _canvas: Control
var _client: NetClient
var _handling: HandlingControl
var _drawn_revision := -1
var _display: Array = []
var _bottom := TOP


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_to_group(GROUP)
	HudZones.register(self)
	_canvas = Control.new()
	_canvas.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_canvas.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_canvas.draw.connect(_draw_board)
	add_child(_canvas)
	if model.rows.is_empty():
		model.set_offline(player_name, HandlingMode.REALISTIC)
	_refresh()


## Wires the local sources: the stunt scorer's banked combos, the handling
## mode for the tag, and the saved personal best of `p_map_id`.
func bind_offline(scorer: Node, handling: HandlingControl, p_map_id: String) -> void:
	map_id = p_map_id
	_handling = handling
	model.personal_best = _load_pb()
	model.set_offline(player_name, handling.mode if handling != null else HandlingMode.REALISTIC, true)
	if scorer != null and scorer.has_signal(&"combo_banked"):
		scorer.connect(&"combo_banked", _on_combo_banked)
	if handling != null:
		handling.mode_changed.connect(func(mode: int) -> void:
			if not model.online:
				model.set_local_mode(mode)
				_refresh())
	_refresh()


## The server's board replaces the local one until go_offline().
func bind_online(client: NetClient) -> void:
	if _client != null and _client.scoreboard_updated.is_connected(_on_server_board):
		_client.scoreboard_updated.disconnect(_on_server_board)
	_client = client
	client.scoreboard_updated.connect(_on_server_board)
	_on_server_board(client.scoreboard)


## Back to the single local row (a fresh session: best starts at 0).
func go_offline() -> void:
	if _client != null and _client.scoreboard_updated.is_connected(_on_server_board):
		_client.scoreboard_updated.disconnect(_on_server_board)
	_client = null
	model.set_offline(player_name, _handling.mode if _handling != null else HandlingMode.REALISTIC, true)
	_refresh()


## Screen y (pixels from the top) where the panel ends.
func panel_bottom() -> float:
	return _bottom


func _on_combo_banked(_cash: int, score: int, _multiplier: float) -> void:
	var pb_before := model.personal_best
	if model.report_local(score):
		if model.personal_best > pb_before:
			_store_pb(model.personal_best)
		_refresh()


func _on_server_board(rows: Array) -> void:
	if _client == null:
		return
	if rows.is_empty():
		# Nothing received yet: the roster with zero scores.
		rows = []
		for id: int in _client.roster:
			var e: Dictionary = _client.roster[id]
			if int(e.get("role", 0)) == NetProtocol.ROLE_PLAYER:
				rows.append({"id": id, "name": e.get("name", "?"), "mode": e.get("mode", 0), "best": 0})
	model.set_rows(rows, _client.my_id)
	_refresh()


func _refresh() -> void:
	if _canvas == null or model.revision == _drawn_revision:
		return
	_drawn_revision = model.revision
	_display = model.display_rows()
	var h := PAD * 2.0 + TITLE_H + ROW_H * _display.size() + (ROW_H if not model.online else 0.0)
	_canvas.offset_left = -(WIDTH + RIGHT)
	_canvas.offset_right = -RIGHT
	_canvas.offset_top = TOP
	_canvas.offset_bottom = TOP + h
	_canvas.queue_redraw()
	if not is_equal_approx(_bottom, TOP + h):
		_bottom = TOP + h
		layout_changed.emit(_bottom)


func _draw_board() -> void:
	var font := ThemeDB.fallback_font
	var w := WIDTH
	var h := _canvas.offset_bottom - _canvas.offset_top
	var bg := StyleBoxFlat.new()
	bg.bg_color = COL_BG
	bg.set_corner_radius_all(10)
	_canvas.draw_style_box(bg, Rect2(0, 0, w, h))
	_canvas.draw_string(font, Vector2(PAD, PAD + 16), "BEST COMBO", HORIZONTAL_ALIGNMENT_LEFT, -1, 15, COL_DIM)
	_canvas.draw_string(font, Vector2(PAD, PAD + 16), "ONLINE" if model.online else "SOLO", HORIZONTAL_ALIGNMENT_RIGHT, w - PAD * 2.0, 15, COL_DIM)
	var y := PAD + TITLE_H
	for r: Dictionary in _display:
		var colour := COL_LOCAL if r.local else COL_TEXT
		if r.local:
			_canvas.draw_rect(Rect2(4, y, w - 8, ROW_H - 1), COL_LOCAL_BG)
		_canvas.draw_string(font, Vector2(PAD, y + 17), "%d" % r.rank, HORIZONTAL_ALIGNMENT_LEFT, 26, 17, colour)
		_canvas.draw_string(font, Vector2(PAD + 30, y + 17), str(r.name), HORIZONTAL_ALIGNMENT_LEFT, w - 170, 17, colour)
		_canvas.draw_string(font, Vector2(w - 132, y + 17), str(r.tag), HORIZONTAL_ALIGNMENT_LEFT, 20, 15,
				COL_DIM if not r.local else colour)
		_canvas.draw_string(font, Vector2(w - 110, y + 17), ScoreboardModel.format_score(int(r.best)),
				HORIZONTAL_ALIGNMENT_RIGHT, 110 - PAD, 17, colour)
		y += ROW_H
	if not model.online:
		_canvas.draw_string(font, Vector2(PAD + 30, y + 17), "PB", HORIZONTAL_ALIGNMENT_LEFT, 60, 15, COL_DIM)
		_canvas.draw_string(font, Vector2(w - 110, y + 17), ScoreboardModel.format_score(model.personal_best),
				HORIZONTAL_ALIGNMENT_RIGHT, 110 - PAD, 15, COL_DIM)


func _save() -> Node:
	return get_node_or_null(^"/root/SaveGame") if is_inside_tree() else null


func _load_pb() -> int:
	var save := _save()
	if save == null or map_id.is_empty():
		return 0
	return int((save.call(&"get_section", SAVE_SECTION) as Dictionary).get(map_id, 0))


func _store_pb(value: int) -> void:
	var save := _save()
	if save == null or map_id.is_empty():
		return
	(save.call(&"get_section", SAVE_SECTION) as Dictionary)[map_id] = value
	save.call(&"mark_dirty")

class_name HeatHud
extends Control
## Wanted-level HUD, built in code. Display only: no input, no focus.
##
##   * five stars (filled = current heat, outlined = the peak this pursuit);
##   * state line: SEEN (red) / SEARCHING (amber) / COOLDOWN (green) with the
##     evade bar (how far along "unseen -> escaped" the rider is);
##   * last-seen hint: bearing arrow + distance to where the police last saw
##     the rider (shown while they are searching);
##   * the escape bonus at stake and the fine if caught now;
##   * ESCAPED / BUSTED banners.
##
## Add it under a CanvasLayer. It finds the `pursuit_client` group by itself,
## or call set_client(). Everything it shows comes from
## PursuitClient.get_pursuit_view() and the client's signals. Text refreshes at
## TEXT_HZ; only the bar, the arrow and the fades run every frame.

const TEXT_HZ := 10.0
const BANNER_SECONDS := 3.5
const STAR_COUNT := 5
const S := HeatSystem.Status

const COLOR_STAR := Color(1.0, 0.82, 0.25)
const COLOR_STAR_PEAK := Color(1.0, 0.82, 0.25, 0.35)
const COLOR_STAR_OFF := Color(1, 1, 1, 0.14)
const COLOR_SEEN := Color(1.0, 0.33, 0.28)
const COLOR_SEARCH := Color(1.0, 0.75, 0.25)
const COLOR_COOL := Color(0.45, 1.0, 0.55)
const COLOR_DIM := Color(0.78, 0.82, 0.88)

## Camera used for the last-seen bearing (defaults to the viewport's 3D camera).
var camera: Camera3D
## Scene-space offset of world coordinates (floating origin); last_seen is in
## world coordinates.
var world_origin := Vector3.ZERO

var _client: Node
var _text_timer := 0.0
var _banner_timer := 0.0
var _blink := 0.0
var _shown_heat := -1
var _shown_peak := -1
var _shown_status := -1
var _shown_stake := -1
var _shown_fine := -1
var _shown_dist := -1

var _panel: PanelContainer
var _stars: Array[Label] = []
var _state_label: Label
var _bar: ProgressBar
var _bar_fill: StyleBoxFlat
var _hint_label: Label
var _arrow: Label
var _stake_label: Label
var _banner: Label
var _banner_sub: Label


func _ready() -> void:
	_ensure_built()
	if _client == null:
		set_client(get_tree().get_first_node_in_group(&"pursuit_client"))
	_refresh(true)



func _ensure_built() -> void:
	if _panel != null:
		return
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	focus_mode = Control.FOCUS_NONE
	_build()
	HudZones.register(self)


func set_client(client: Node) -> void:
	if _client != null and is_instance_valid(_client):
		_client.disconnect(&"escaped", _on_escaped)
		_client.disconnect(&"busted", _on_busted)
		_client.disconnect(&"heat_changed", _on_heat_changed)
	_client = client
	if client != null:
		client.connect(&"escaped", _on_escaped)
		client.connect(&"busted", _on_busted)
		client.connect(&"heat_changed", _on_heat_changed)


## What is on screen, for tests and screen readers.
func get_display() -> Dictionary:
	_ensure_built()
	return {
		"visible": _panel.visible,
		"stars": maxi(_shown_heat, 0),
		"peak": maxi(_shown_peak, 0),
		"state": _state_label.text,
		"bar": _bar.value,
		"hint": _hint_label.text if _hint_label.visible else "",
		"stake": _stake_label.text,
		"banner": _banner.text if _banner.visible else "",
		"banner_sub": _banner_sub.text if _banner.visible else "",
	}


func _process(delta: float) -> void:
	_text_timer -= delta
	if _text_timer <= 0.0:
		_text_timer = 1.0 / TEXT_HZ
		_refresh(false)
	if _client != null and is_instance_valid(_client) and _panel.visible:
		var v: Dictionary = _client.call(&"get_pursuit_view")
		_bar.value = float(v[&"evade_progress"])
		var status := int(v[&"status"])
		if status == S.SEEN:
			# pulse the state line while the police have eyes on the rider
			_blink += delta * 5.0
			_state_label.modulate.a = 0.72 + 0.28 * sin(_blink)
		else:
			_state_label.modulate.a = 1.0
		if _hint_label.visible:
			_update_arrow(v[&"last_seen"])
	if _banner_timer > 0.0:
		_banner_timer -= delta
		var a := clampf(_banner_timer / 0.6, 0.0, 1.0)
		_banner.modulate.a = a
		_banner_sub.modulate.a = a
		if _banner_timer <= 0.0:
			_banner.visible = false
			_banner_sub.visible = false


func _refresh(force: bool) -> void:
	_ensure_built()
	if _client == null or not is_instance_valid(_client):
		_panel.visible = false
		return
	var v: Dictionary = _client.call(&"get_pursuit_view")
	var heat := int(v[&"heat"])
	var peak := int(v[&"peak_heat"])
	var status := int(v[&"status"])
	_panel.visible = heat > 0
	if heat <= 0:
		_shown_heat = 0
		_shown_status = -1
		return
	if force or heat != _shown_heat or peak != _shown_peak:
		_shown_heat = heat
		_shown_peak = peak
		for i: int in STAR_COUNT:
			var star := _stars[i]
			if i < heat:
				star.text = "★"
				star.self_modulate = COLOR_STAR
			elif i < peak:
				star.text = "★"
				star.self_modulate = COLOR_STAR_PEAK
			else:
				star.text = "☆"
				star.self_modulate = COLOR_STAR_OFF
	if force or status != _shown_status:
		_shown_status = status
		var c := COLOR_SEEN
		match status:
			S.SEEN:
				_state_label.text = "SEEN"
			S.SEARCHING:
				_state_label.text = "SEARCHING"
				c = COLOR_SEARCH
			S.COOLDOWN:
				_state_label.text = "COOLDOWN"
				c = COLOR_COOL
			_:
				_state_label.text = ""
		_state_label.self_modulate = c
		_bar_fill.bg_color = c
		_hint_label.visible = status == S.SEARCHING or status == S.COOLDOWN
		_arrow.visible = _hint_label.visible
		_shown_dist = -1
	var stake := int(v[&"stake"])
	var fine := int(v[&"fine"])
	if force or stake != _shown_stake or fine != _shown_fine:
		_shown_stake = stake
		_shown_fine = fine
		var shared := int(v.get(&"shared", 0))
		var txt := "Escape +$%d   ·   Fine −$%d" % [stake, fine]
		if shared > 0:
			txt += "   ·   +%d rider%s" % [shared, "" if shared == 1 else "s"]
		_stake_label.text = txt
	if _hint_label.visible:
		var cam := _camera()
		if cam != null:
			var ls: Vector3 = v[&"last_seen"]
			var d := roundi(cam.global_position.distance_to(ls - world_origin) / 5.0) * 5
			if d != _shown_dist:
				_shown_dist = d
				_hint_label.text = "Last seen %d m" % d
		elif _shown_dist != -2:
			_shown_dist = -2
			_hint_label.text = "Last seen"
			_arrow.visible = false


func _camera() -> Camera3D:
	if camera != null and is_instance_valid(camera):
		return camera
	var vp := get_viewport()
	return vp.get_camera_3d() if vp != null else null


func _update_arrow(last_seen: Vector3) -> void:
	var cam := _camera()
	if cam == null:
		return
	var rel := last_seen - world_origin - cam.global_position
	var b := cam.global_transform.basis
	var right := rel.dot(b.x)
	var fwd := -rel.dot(b.z)
	_arrow.rotation = atan2(right, fwd)


func _on_heat_changed(_old: int, _new: int) -> void:
	_refresh(false)


func _on_escaped(cash: int, multiplier: float) -> void:
	_show_banner("ESCAPED", "+$%d bonus   ·   combo ×%.2f" % [cash, multiplier], COLOR_COOL)


func _on_busted(fine: int) -> void:
	_show_banner("BUSTED", "Fine −$%d   ·   combo lost" % fine, COLOR_SEEN)


func _show_banner(title: String, sub: String, color: Color) -> void:
	_banner.text = title
	_banner_sub.text = sub
	_banner.self_modulate = color
	_banner.modulate.a = 1.0
	_banner_sub.modulate.a = 1.0
	_banner.visible = true
	_banner_sub.visible = true
	_banner_timer = BANNER_SECONDS
	_refresh(false)


# ------------------------------------------------------------------ build ---

func _build() -> void:
	_panel = PanelContainer.new()
	_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.04, 0.05, 0.08, 0.62)
	sb.set_corner_radius_all(8)
	sb.content_margin_left = 14
	sb.content_margin_right = 14
	sb.content_margin_top = 8
	sb.content_margin_bottom = 10
	_panel.add_theme_stylebox_override(&"panel", sb)
	_panel.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_panel.position.y = 18
	add_child(_panel)
	var col := VBoxContainer.new()
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	col.add_theme_constant_override(&"separation", 4)
	_panel.add_child(col)

	var stars := HBoxContainer.new()
	stars.alignment = BoxContainer.ALIGNMENT_CENTER
	stars.add_theme_constant_override(&"separation", 6)
	col.add_child(stars)
	for i: int in STAR_COUNT:
		var star := _tinted("☆", 34, COLOR_STAR_OFF)
		stars.add_child(star)
		_stars.append(star)

	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.add_theme_constant_override(&"separation", 10)
	col.add_child(row)
	_state_label = _tinted("", 20, COLOR_SEEN)
	row.add_child(_state_label)
	_arrow = _label("↑", 20, COLOR_DIM)
	_arrow.custom_minimum_size = Vector2(22, 26)
	_arrow.pivot_offset = Vector2(11, 13)
	_arrow.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_arrow.visible = false
	row.add_child(_arrow)
	_hint_label = _label("", 16, COLOR_DIM)
	_hint_label.visible = false
	row.add_child(_hint_label)

	_bar = ProgressBar.new()
	_bar.min_value = 0.0
	_bar.max_value = 1.0
	_bar.show_percentage = false
	_bar.custom_minimum_size = Vector2(300, 8)
	_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var bg := StyleBoxFlat.new()
	bg.bg_color = Color(1, 1, 1, 0.12)
	bg.set_corner_radius_all(4)
	_bar_fill = StyleBoxFlat.new()
	_bar_fill.bg_color = COLOR_SEEN
	_bar_fill.set_corner_radius_all(4)
	_bar.add_theme_stylebox_override(&"background", bg)
	_bar.add_theme_stylebox_override(&"fill", _bar_fill)
	col.add_child(_bar)

	_stake_label = _label("", 15, COLOR_DIM)
	_stake_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	col.add_child(_stake_label)

	_banner = _tinted("", 64, COLOR_COOL)
	_banner.set_anchors_preset(Control.PRESET_CENTER)
	_banner.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_banner.grow_vertical = Control.GROW_DIRECTION_BOTH
	_banner.position.y -= 90
	_banner.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_banner.add_theme_constant_override(&"outline_size", 10)
	_banner.visible = false
	add_child(_banner)
	_banner_sub = _label("", 24, Color(1, 1, 1))
	_banner_sub.set_anchors_preset(Control.PRESET_CENTER)
	_banner_sub.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_banner_sub.grow_vertical = Control.GROW_DIRECTION_BOTH
	_banner_sub.position.y -= 30
	_banner_sub.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_banner_sub.visible = false
	add_child(_banner_sub)


# A label whose colour changes at runtime: white text tinted with
# self_modulate. A theme colour override on a label in the tree costs 2 - 4 ms
# (five stars: 14 ms in the frame of the first heat star, docs/PERFORMANCE.md);
# self_modulate is a canvas item property and costs nothing.
func _tinted(text: String, size: int, color: Color) -> Label:
	var l := _label(text, size, Color.WHITE)
	l.self_modulate = color
	return l


func _label(text: String, size: int, color: Color) -> Label:
	var l := Label.new()
	l.text = text
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	l.add_theme_font_size_override(&"font_size", size)
	l.add_theme_color_override(&"font_color", color)
	l.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.85))
	l.add_theme_constant_override(&"outline_size", 4)
	return l

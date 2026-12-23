class_name StuntHud
extends Control
## Stunt / combo HUD, built in code. Shows the live combo (active stunts with
## their measurements, recent scores, pot x multiplier, grace-timer bar), a
## banked / lost popup and the wallet cash. Display only: no input, no focus.
##
## Add it under any CanvasLayer (or straight under a Node: it fills the
## viewport). It finds the `stunt_scorer` group by itself, or call set_scorer().
## Text refreshes at TEXT_HZ; only the timer bar and fades run every frame.

const TEXT_HZ := 15.0
const FEED_LINES := 4
const FEED_SECONDS := 3.5
const POPUP_SECONDS := 2.6
const CASH_FLASH_SECONDS := 1.6

const COLOR_TEXT := Color(1, 1, 1)
const COLOR_DIM := Color(0.78, 0.82, 0.88)
const COLOR_GOOD := Color(0.45, 1.0, 0.55)
const COLOR_BAD := Color(1.0, 0.38, 0.32)
const COLOR_ACCENT := Color(1.0, 0.82, 0.25)

var _scorer: Node
var _wallet: Node
var _text_timer := 0.0
var _popup_timer := 0.0
var _cash_flash_timer := 0.0
var _shown_cash := -1

var _cash_label: Label
var _cash_delta_label: Label
var _panel: PanelContainer
var _live_label: Label
var _feed_label: Label
var _score_label: Label
var _pending_label: Label
var _timer_bar: ProgressBar
var _popup_label: Label
var _popup_sub_label: Label

var _feed_text: PackedStringArray = []
var _feed_age: PackedFloat32Array = []
var _live_text := ""


func _ready() -> void:
	set_anchors_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	focus_mode = Control.FOCUS_NONE
	_build()
	_wallet = get_node_or_null(^"/root/Wallet")
	if _wallet != null:
		_wallet.cash_changed.connect(_on_cash_changed)
		_set_cash(_wallet.cash)
	else:
		_cash_label.visible = false
	if _scorer == null:
		set_scorer(get_tree().get_first_node_in_group(&"stunt_scorer"))


## Binds the HUD to a StuntScorer (or any node with the same signals and get_state()).
func set_scorer(scorer: Node) -> void:
	if _scorer == scorer:
		return
	if is_instance_valid(_scorer):
		_scorer.stunt_scored.disconnect(_on_stunt_scored)
		_scorer.combo_banked.disconnect(_on_combo_banked)
		_scorer.combo_lost.disconnect(_on_combo_lost)
		if _scorer.has_signal(&"landing_judged"):
			_scorer.landing_judged.disconnect(_on_landing_judged)
		if _scorer.has_signal(&"bonus_added"):
			_scorer.bonus_added.disconnect(_on_bonus_added)
	_scorer = scorer
	if _scorer == null:
		return
	_scorer.stunt_scored.connect(_on_stunt_scored)
	_scorer.combo_banked.connect(_on_combo_banked)
	_scorer.combo_lost.connect(_on_combo_lost)
	if _scorer.has_signal(&"landing_judged"):
		_scorer.landing_judged.connect(_on_landing_judged)
	if _scorer.has_signal(&"bonus_added"):
		_scorer.bonus_added.connect(_on_bonus_added)


func _process(delta: float) -> void:
	if not is_instance_valid(_scorer):
		_scorer = null
		set_scorer(get_tree().get_first_node_in_group(&"stunt_scorer"))
		if _scorer == null:
			_panel.visible = false
			return

	if _popup_timer > 0.0:
		_popup_timer -= delta
		var a := clampf(_popup_timer / 0.5, 0.0, 1.0)
		_popup_label.modulate.a = a
		_popup_sub_label.modulate.a = a
	if _cash_flash_timer > 0.0:
		_cash_flash_timer -= delta
		_cash_delta_label.modulate.a = clampf(_cash_flash_timer / 0.5, 0.0, 1.0)

	var state: Dictionary = _scorer.get_state()
	var combo_active: bool = state.get("combo_active", state.combo_score > 0)
	var active: Array = state.active
	var grace: float = state.get("combo_grace", 3.0)
	_timer_bar.value = state.combo_time_left / grace if grace > 0.0 else 0.0

	_text_timer -= delta
	if _text_timer > 0.0:
		return
	_text_timer = 1.0 / TEXT_HZ

	# Age the recent-score feed.
	var feed_changed := false
	var i := 0
	while i < _feed_age.size():
		_feed_age[i] += 1.0 / TEXT_HZ
		if _feed_age[i] > FEED_SECONDS:
			_feed_age.remove_at(i)
			_feed_text.remove_at(i)
			feed_changed = true
		else:
			i += 1
	if feed_changed:
		_feed_label.text = "\n".join(_feed_text)

	_panel.visible = combo_active or not active.is_empty() or not _feed_text.is_empty()
	if not _panel.visible:
		return

	var live := ""
	var detector: StuntDetector = _scorer.get(&"detector")
	for id: StringName in active:
		if not live.is_empty():
			live += "\n"
		live += _live_line(id, detector)
	if live != _live_text:
		_live_text = live
		_live_label.text = live
		_live_label.visible = not live.is_empty()

	if combo_active:
		_score_label.text = "%s  x%.1f" % [_thousands(state.combo_score), state.multiplier]
		_pending_label.text = "$%s unbanked" % _thousands(state.get("pending_cash", 0))
	_score_label.visible = combo_active
	_pending_label.visible = combo_active
	_timer_bar.visible = combo_active


# ---------------------------------------------------------------- signals ---

func _on_stunt_scored(id: StringName, points: int, _detail: Dictionary) -> void:
	_push_feed("%s  +%s" % [StuntTable.display_name(id), _thousands(points)])


func _on_landing_judged(quality: int, _detail: Dictionary) -> void:
	if quality == StuntDetector.Landing.SKETCHY:
		_push_feed("SKETCHY LANDING  x0.5")


func _on_bonus_added(id: StringName, cash: int) -> void:
	_push_feed("%s  +$%s" % [StuntTable.display_name(id), _thousands(cash)])


func _on_combo_banked(cash: int, score: int, multiplier: float) -> void:
	_show_popup("BANKED  +$%s" % _thousands(cash), "%s x%.1f" % [_thousands(score), multiplier], COLOR_GOOD)


func _on_combo_lost(score: int, reason: StringName) -> void:
	var why := "BAILED" if reason == &"bail" else ("BUSTED" if reason == &"busted" else "CRASHED")
	_show_popup("COMBO LOST", "%s  -%s" % [why, _thousands(score)], COLOR_BAD)


func _on_cash_changed(cash: int, delta: int, _reason: String) -> void:
	_set_cash(cash)
	if delta != 0:
		_cash_delta_label.text = ("+$%s" if delta > 0 else "-$%s") % _thousands(absi(delta))
		_cash_delta_label.add_theme_color_override(&"font_color", COLOR_GOOD if delta > 0 else COLOR_BAD)
		_cash_delta_label.modulate.a = 1.0
		_cash_flash_timer = CASH_FLASH_SECONDS


# ---------------------------------------------------------------- helpers ---

func _live_line(id: StringName, detector: StuntDetector) -> String:
	var stunt_name := StuntTable.display_name(id)
	if detector == null:
		return stunt_name
	var v := detector.live_value(id)
	match id:
		StuntTable.WHEELIE, StuntTable.MANUAL:
			return "%s  %d m  %d°" % [stunt_name, int(v.x), int(v.y)]
		StuntTable.SCRAPE:
			return "%s  %d m" % [stunt_name, int(v.x)]
		StuntTable.STOPPIE, StuntTable.NOSE_WHEELIE, StuntTable.DRIFT, StuntTable.LEG_OUT_DRIFT:
			return "%s  %d m  %d°" % [stunt_name, int(v.x), int(v.y)]
		StuntTable.AIR:
			return "%s  %.1f s  %.1f m" % [stunt_name, v.x, maxf(v.y, 0.0)]
		StuntTable.BACKFLIP, StuntTable.FRONTFLIP, StuntTable.SPIN:
			return "%s  %d°" % [stunt_name, int(v.y)]
		StuntTable.WHIP:
			return "%s  %d°" % [stunt_name, int(v.x)]
		StuntTable.BURNOUT:
			return "%s  %.1f s" % [stunt_name, v.x]
	return "%s  %.1f s" % [stunt_name, v.x]   # rider tricks: hold time


func _push_feed(line: String) -> void:
	_feed_text.append(line)
	_feed_age.append(0.0)
	while _feed_text.size() > FEED_LINES:
		_feed_text.remove_at(0)
		_feed_age.remove_at(0)
	_feed_label.text = "\n".join(_feed_text)
	_text_timer = 0.0


func _show_popup(title: String, sub: String, color: Color) -> void:
	_popup_label.text = title
	_popup_sub_label.text = sub
	_popup_label.add_theme_color_override(&"font_color", color)
	_popup_label.modulate.a = 1.0
	_popup_sub_label.modulate.a = 1.0
	_popup_timer = POPUP_SECONDS


func _set_cash(cash: int) -> void:
	if cash != _shown_cash:
		_shown_cash = cash
		_cash_label.text = "$%s" % _thousands(cash)


static func _thousands(value: int) -> String:
	var s := str(absi(value))
	var out := ""
	while s.length() > 3:
		out = "," + s.right(3) + out
		s = s.left(s.length() - 3)
	return ("-" if value < 0 else "") + s + out


func _build() -> void:
	# Cash, top right.
	_cash_label = _label(self, 40, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_ACCENT)
	_cash_label.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_cash_label.offset_left = -420
	_cash_label.offset_right = -32
	_cash_label.offset_top = 22
	_cash_label.offset_bottom = 72
	_cash_delta_label = _label(self, 26, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_GOOD)
	_cash_delta_label.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_cash_delta_label.offset_left = -420
	_cash_delta_label.offset_right = -32
	_cash_delta_label.offset_top = 72
	_cash_delta_label.offset_bottom = 106
	_cash_delta_label.modulate.a = 0.0

	# Combo panel, right edge, upper third.
	_panel = PanelContainer.new()
	_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_panel.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_panel.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	_panel.offset_left = -452
	_panel.offset_right = -32
	_panel.offset_top = 130
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.04, 0.05, 0.07, 0.62)
	style.set_corner_radius_all(10)
	style.set_content_margin_all(16)
	_panel.add_theme_stylebox_override(&"panel", style)
	_panel.visible = false
	add_child(_panel)

	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_theme_constant_override(&"separation", 6)
	_panel.add_child(box)

	_live_label = _label(box, 30, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_TEXT)
	_live_label.visible = false
	_feed_label = _label(box, 22, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_DIM)
	_score_label = _label(box, 44, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_ACCENT)
	_pending_label = _label(box, 22, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_GOOD)

	_timer_bar = ProgressBar.new()
	_timer_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_timer_bar.min_value = 0.0
	_timer_bar.max_value = 1.0
	_timer_bar.step = 0.0
	_timer_bar.show_percentage = false
	_timer_bar.custom_minimum_size = Vector2(388, 10)
	var bar_bg := StyleBoxFlat.new()
	bar_bg.bg_color = Color(1, 1, 1, 0.15)
	bar_bg.set_corner_radius_all(5)
	var bar_fill := StyleBoxFlat.new()
	bar_fill.bg_color = COLOR_ACCENT
	bar_fill.set_corner_radius_all(5)
	_timer_bar.add_theme_stylebox_override(&"background", bar_bg)
	_timer_bar.add_theme_stylebox_override(&"fill", bar_fill)
	box.add_child(_timer_bar)

	# Banked / lost popup, upper centre.
	_popup_label = _label(self, 64, HORIZONTAL_ALIGNMENT_CENTER, COLOR_GOOD)
	_popup_label.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_popup_label.offset_left = -500
	_popup_label.offset_right = 500
	_popup_label.offset_top = 150
	_popup_label.offset_bottom = 230
	_popup_label.modulate.a = 0.0
	_popup_sub_label = _label(self, 30, HORIZONTAL_ALIGNMENT_CENTER, COLOR_TEXT)
	_popup_sub_label.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_popup_sub_label.offset_left = -500
	_popup_sub_label.offset_right = 500
	_popup_sub_label.offset_top = 228
	_popup_sub_label.offset_bottom = 270
	_popup_sub_label.modulate.a = 0.0


func _label(parent: Node, font_size: int, align: HorizontalAlignment, color: Color) -> Label:
	var label := Label.new()
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	label.horizontal_alignment = align
	label.add_theme_font_size_override(&"font_size", font_size)
	label.add_theme_color_override(&"font_color", color)
	label.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.85))
	label.add_theme_constant_override(&"outline_size", maxi(font_size / 6, 3))
	parent.add_child(label)
	return label

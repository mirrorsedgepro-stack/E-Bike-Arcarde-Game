class_name StuntHud
extends Control
## Stunt / combo / progression HUD, built in code (the design calls it
## res://scenes/ui/stunt_hud.tscn; this project builds its HUDs in script).
## Display only: no input, no focus.
##
##   right edge, mid-height   cash, rider level + XP bar + title badge, then
##                            the combo panel: live trick with its measurement,
##                            freshness, recent scores, unbanked XP x multiplier,
##                            unbanked cash, grace-timer bar. The block ends just
##                            above the minimap and grows upwards (HudZones); when
##                            the scoreboard above it is long it drops the title,
##                            then feed lines, then the freshness line.
##   centre, below the middle landing stamp (STOMPED! 1.5x / SKETCHY 0.5x /
##                            BAILED!) and the banked / lost popup
##   centre, above the middle level-up, mastery and title toasts
##
## The top-right corner (online leaderboard), the top centre (heat HUD) and
## the bottom edge (speed, info, bars, minimap) are left alone.
##
## Add it under any CanvasLayer (or straight under a Node: it fills the
## viewport). It finds the `stunt_scorer` group by itself, or call set_scorer().
## Text refreshes at TEXT_HZ; only the timer bar and fades run every frame.

const TEXT_HZ := 15.0
const FEED_LINES := 3
const FEED_SECONDS := 3.5
const POPUP_SECONDS := 2.6
const STAMP_SECONDS := 1.8
const TOAST_SECONDS := 3.2
const CASH_FLASH_SECONDS := 1.6
const BLOCK_WIDTH := int(HudZones.STUNT_BLOCK_WIDTH)
## Gap kept between the scoreboard (or the top-right readout) and the block.
const BLOCK_TOP_GAP := 10.0
## Top limit when no scoreboard is shown (the frame-time readout ends there).
const BLOCK_TOP_MIN := 96.0

const COLOR_TEXT := Color(1, 1, 1)
const COLOR_DIM := Color(0.78, 0.82, 0.88)
const COLOR_GOOD := Color(0.45, 1.0, 0.55)
const COLOR_BAD := Color(1.0, 0.38, 0.32)
const COLOR_WARN := Color(1.0, 0.62, 0.2)
const COLOR_ACCENT := Color(1.0, 0.82, 0.25)
const COLOR_XP := Color(0.45, 0.78, 1.0)

var _scorer: Node
var _wallet: Node
var _progression: RiderProgression
var _text_timer := 0.0
var _popup_timer := 0.0
var _stamp_timer := 0.0
var _toast_timer := 0.0
var _cash_flash_timer := 0.0
var _shown_cash := -1
var _toasts: Array = []            # queued [title, sub, color]

var _cash_label: Label
var _cash_delta_label: Label
var _level_label: Label
var _title_label: Label
var _xp_bar: ProgressBar
var _panel: PanelContainer
var _live_label: Label
var _fresh_label: Label
var _feed_label: Label
var _score_label: Label
var _pending_label: Label
var _timer_bar: ProgressBar
var _stamp_label: Label
var _popup_label: Label
var _popup_sub_label: Label
var _toast_label: Label
var _toast_sub_label: Label

var _feed_text: PackedStringArray = []
var _feed_age: PackedFloat32Array = []
var _live_text := ""
var _block: VBoxContainer
var _feed_cap := FEED_LINES        # feed lines that fit under the scoreboard right now
var _fresh_fits := true
var _title_fits := true
var _fit_dirty := true
var _fit_limit := -1.0
var _scoreboard: Node


func _ready() -> void:
	# Anchors and offsets: anchors alone leave a Control under a CanvasLayer 0 x 0,
	# and everything anchored to its right edge or centre lands at the left edge.
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	focus_mode = Control.FOCUS_NONE
	_build()
	HudZones.register(self)
	_wallet = get_node_or_null(^"/root/Wallet")
	if _wallet != null:
		_wallet.cash_changed.connect(_on_cash_changed)
		_set_cash(_wallet.cash)
	else:
		_cash_label.visible = false
	_progression = RiderProgression.instance()
	_progression.level_up.connect(_on_level_up)
	_progression.mastery_up.connect(_on_mastery_up)
	_progression.title_unlocked.connect(_on_title_unlocked)
	_progression.changed.connect(_refresh_progression)
	_refresh_progression()
	if _scorer == null:
		set_scorer(get_tree().get_first_node_in_group(&"stunt_scorer"))


func _exit_tree() -> void:
	if _progression != null and _progression.changed.is_connected(_refresh_progression):
		_progression.level_up.disconnect(_on_level_up)
		_progression.mastery_up.disconnect(_on_mastery_up)
		_progression.title_unlocked.disconnect(_on_title_unlocked)
		_progression.changed.disconnect(_refresh_progression)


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
	if _popup_timer > 0.0:
		_popup_timer -= delta
		var a := clampf(_popup_timer / 0.5, 0.0, 1.0)
		_popup_label.modulate.a = a
		_popup_sub_label.modulate.a = a
	if _stamp_timer > 0.0:
		_stamp_timer -= delta
		_stamp_label.modulate.a = clampf(_stamp_timer / 0.4, 0.0, 1.0)
	if _toast_timer > 0.0:
		_toast_timer -= delta
		var a := clampf(_toast_timer / 0.5, 0.0, 1.0)
		_toast_label.modulate.a = a
		_toast_sub_label.modulate.a = a
	elif not _toasts.is_empty():
		var t: Array = _toasts.pop_front()
		_toast_label.text = t[0]
		_toast_sub_label.text = t[1]
		_toast_label.add_theme_color_override(&"font_color", t[2])
		_toast_label.modulate.a = 1.0
		_toast_sub_label.modulate.a = 1.0
		_toast_timer = TOAST_SECONDS
	if _cash_flash_timer > 0.0:
		_cash_flash_timer -= delta
		_cash_delta_label.modulate.a = clampf(_cash_flash_timer / 0.5, 0.0, 1.0)

	if not is_instance_valid(_scorer):
		_scorer = null
		set_scorer(get_tree().get_first_node_in_group(&"stunt_scorer"))
		if _scorer == null:
			_panel.visible = false
			return

	var state: Dictionary = _scorer.get_state()
	var combo_active: bool = state.get("combo_active", state.combo_score > 0)
	var active: Array = state.active
	var grace: float = state.get("combo_grace", 2.5)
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
		_show_feed()

	var panel_on := combo_active or not active.is_empty() or not _feed_text.is_empty()
	if panel_on != _panel.visible:
		_panel.visible = panel_on
		_fit_dirty = true
	if not panel_on:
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
		_fit_dirty = true

	# Freshness of the trick in progress (or of the last one scored).
	var fresh: float = state.get("freshness", 1.0)
	var fresh_on := combo_active or not active.is_empty()
	if fresh_on != (_fresh_label.visible or not _fresh_fits):
		_fit_dirty = true
	_fresh_label.visible = fresh_on and _fresh_fits
	if fresh >= 0.999:
		_fresh_label.text = "FRESH  x1.0"
		_fresh_label.add_theme_color_override(&"font_color", COLOR_GOOD)
	else:
		_fresh_label.text = "STALE  x%.2f" % fresh
		_fresh_label.add_theme_color_override(&"font_color", COLOR_WARN if fresh > 0.4 else COLOR_BAD)

	if combo_active:
		_score_label.text = "%s XP  x%.1f" % [_thousands(state.combo_score), state.multiplier]
		_pending_label.text = "+%s XP  $%s unbanked  %s" % [
			_thousands(state.get("pending_xp", state.combo_score)), _thousands(state.get("pending_cash", 0)),
			state.get("mode_tag", "")]
	if combo_active != _score_label.visible:
		_fit_dirty = true
	_score_label.visible = combo_active
	_pending_label.visible = combo_active
	_timer_bar.visible = combo_active
	var limit := top_limit()
	if _fit_dirty or not is_equal_approx(limit, _fit_limit):
		_fit(limit, fresh_on)


## Lowest y the block may start at: under the scoreboard when one is shown.
func top_limit() -> float:
	if not is_instance_valid(_scoreboard):
		_scoreboard = get_tree().get_first_node_in_group(ScoreboardHud.GROUP) if is_inside_tree() else null
	if _scoreboard is ScoreboardHud and (_scoreboard as ScoreboardHud).is_visible_in_tree():
		return (_scoreboard as ScoreboardHud).panel_bottom() + BLOCK_TOP_GAP
	return BLOCK_TOP_MIN


## The block's rectangle on screen (for tests and the layout check).
func block_rect() -> Rect2:
	return _block.get_global_rect()


## Drops optional lines until the block fits between `limit` and its bottom
## edge: the title badge first, then feed lines, then the freshness line.
func _fit(limit: float, fresh_on: bool) -> void:
	_fit_dirty = false
	_fit_limit = limit
	var avail := size.y - HudZones.STUNT_BLOCK_BOTTOM - limit
	var has_title := _progression != null and _progression.active_title != ""
	_title_fits = true
	_fresh_fits = true
	_feed_cap = FEED_LINES
	for step in FEED_LINES + 3:
		_title_label.visible = has_title and _title_fits
		_fresh_label.visible = fresh_on and _fresh_fits
		_show_feed()
		if _block.get_combined_minimum_size().y <= avail:
			break
		if _title_fits and has_title:
			_title_fits = false
		elif _feed_cap > 0:
			_feed_cap -= 1
		elif _fresh_fits:
			_fresh_fits = false
		else:
			break


func _show_feed() -> void:
	var from := maxi(_feed_text.size() - _feed_cap, 0)
	var text := "\n".join(_feed_text.slice(from))
	if _feed_label.text != text:
		_feed_label.text = text
	_feed_label.visible = not text.is_empty()


# ---------------------------------------------------------------- signals ---

func _on_stunt_scored(id: StringName, points: int, detail: Dictionary) -> void:
	var line := "%s  +%s XP" % [StuntTable.display_name(id), _thousands(points)]
	var b: Variant = detail.get("breakdown")
	if b is Dictionary:
		if float(b.freshness) < 0.999:
			line += "  stale x%.2f" % float(b.freshness)
		if float(b.risk) > 1.001:
			line += "  risk x%.2f" % float(b.risk)
		if float(b.bike) > 1.001:
			line += "  bike x%.2f" % float(b.bike)
	_push_feed(line)


func _on_landing_judged(quality: int, detail: Dictionary) -> void:
	var t := StuntCatalog.shared().tuning
	match detail.get("grade", &""):
		&"stomped":
			_show_stamp("STOMPED! %.1fx" % t.landing_stomped, COLOR_ACCENT)
		&"sketchy":
			_show_stamp("SKETCHY %.1fx" % t.landing_sketchy, COLOR_WARN)
		&"crash":
			_show_stamp("BAILED!", COLOR_BAD)
		_:
			if quality == StuntDetector.Landing.SKETCHY:
				_show_stamp("SKETCHY %.1fx" % t.landing_sketchy, COLOR_WARN)
			elif quality == StuntDetector.Landing.CRASH:
				_show_stamp("BAILED!", COLOR_BAD)


func _on_bonus_added(id: StringName, cash: int) -> void:
	_push_feed("%s  +$%s" % [StuntTable.display_name(id), _thousands(cash)])


func _on_combo_banked(cash: int, score: int, multiplier: float) -> void:
	_show_popup("BANKED  +%s XP  +$%s" % [_thousands(score), _thousands(cash)], "combo x%.1f" % multiplier, COLOR_GOOD)


func _on_combo_lost(score: int, reason: StringName) -> void:
	var why := "BAILED" if reason == &"bail" else ("BUSTED" if reason == &"busted" else "CRASHED")
	if reason == &"bail" or reason == &"crash":
		_show_stamp("BAILED!", COLOR_BAD)
	_show_popup("COMBO LOST", "%s  -%s XP" % [why, _thousands(score)], COLOR_BAD)


func _on_cash_changed(cash: int, delta: int, _reason: String) -> void:
	_set_cash(cash)
	if delta != 0:
		_cash_delta_label.text = ("+$%s" if delta > 0 else "-$%s") % _thousands(absi(delta))
		_cash_delta_label.add_theme_color_override(&"font_color", COLOR_GOOD if delta > 0 else COLOR_BAD)
		_cash_delta_label.modulate.a = 1.0
		_cash_flash_timer = CASH_FLASH_SECONDS


func _on_level_up(level: int, unlocked: String) -> void:
	_toasts.append(["RIDER LEVEL %d" % level, ("UNLOCKED: " + unlocked) if unlocked != "" else "", COLOR_XP])


func _on_mastery_up(discipline: StringName, level: int) -> void:
	_toasts.append(["%s MASTERY %d" % [_progression.discipline_name(discipline).to_upper(), level], "", COLOR_GOOD])


func _on_title_unlocked(_id: StringName, text: String) -> void:
	_toasts.append(["TITLE UNLOCKED", text, COLOR_ACCENT])


func _refresh_progression() -> void:
	if _progression == null or _level_label == null:
		return
	if _progression.is_max_level():
		_level_label.text = "LV %d  MAX" % _progression.level
	else:
		_level_label.text = "LV %d   %s / %s XP" % [_progression.level,
				_thousands(_progression.xp_in_level), _thousands(_progression.xp_for_next())]
	_xp_bar.value = _progression.level_progress()
	_title_label.text = _progression.active_title
	_title_label.visible = _progression.active_title != "" and _title_fits
	_fit_dirty = true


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
		StuntTable.TWELVE_OCLOCK:
			return "%s  %.1f s  %d°" % [stunt_name, v.x, int(v.y)]
		StuntTable.GRIND_5050, StuntTable.GRIND_FEEBLE:
			return "%s  %.1f s  %d m" % [stunt_name, v.x, int(v.y)]
		StuntTable.SCRUB:
			return "%s  %d°" % [stunt_name, int(v.x)]
		StuntTable.STOPPIE, StuntTable.NOSE_WHEELIE, StuntTable.DRIFT, StuntTable.LEG_OUT_DRIFT:
			return "%s  %d m  %d°" % [stunt_name, int(v.x), int(v.y)]
		StuntTable.AIR:
			return "%s  %.1f s  %.1f m" % [stunt_name, v.x, maxf(v.y, 0.0)]
		StuntTable.BACKFLIP, StuntTable.FRONTFLIP, StuntTable.SPIN, StuntTable.SPIN_360:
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
	_show_feed()
	_fit_dirty = true
	_text_timer = 0.0


func _show_popup(title: String, sub: String, color: Color) -> void:
	_popup_label.text = title
	_popup_sub_label.text = sub
	_popup_label.add_theme_color_override(&"font_color", color)
	_popup_label.modulate.a = 1.0
	_popup_sub_label.modulate.a = 1.0
	_popup_timer = POPUP_SECONDS


func _show_stamp(text: String, color: Color) -> void:
	_stamp_label.text = text
	_stamp_label.add_theme_color_override(&"font_color", color)
	_stamp_label.modulate.a = 1.0
	_stamp_timer = STAMP_SECONDS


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
	# Right-hand block: cash, level, XP bar, title, then the combo panel.
	# Anchored to the bottom right, STUNT_BLOCK_BOTTOM above the bottom edge (just
	# over the minimap), growing upwards as lines appear.
	var block := VBoxContainer.new()
	_block = block
	block.mouse_filter = Control.MOUSE_FILTER_IGNORE
	block.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	block.grow_horizontal = Control.GROW_DIRECTION_BEGIN
	block.grow_vertical = Control.GROW_DIRECTION_BEGIN
	block.offset_left = -(BLOCK_WIDTH + HudZones.RIGHT_MARGIN)
	block.offset_right = -HudZones.RIGHT_MARGIN
	block.offset_top = -HudZones.STUNT_BLOCK_BOTTOM
	block.offset_bottom = -HudZones.STUNT_BLOCK_BOTTOM
	block.alignment = BoxContainer.ALIGNMENT_END
	block.add_theme_constant_override(&"separation", 2)
	add_child(block)

	# Cash, with the last change to its left on the same line.
	var cash_row := HBoxContainer.new()
	cash_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	cash_row.alignment = BoxContainer.ALIGNMENT_END
	cash_row.add_theme_constant_override(&"separation", 14)
	block.add_child(cash_row)
	_cash_delta_label = _label(cash_row, 22, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_GOOD)
	_cash_delta_label.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_cash_delta_label.modulate.a = 0.0
	_cash_label = _label(cash_row, 36, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_ACCENT)
	_level_label = _label(block, 20, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_XP)
	_xp_bar = _bar(block, COLOR_XP, 6)
	_title_label = _label(block, 20, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_ACCENT)
	_title_label.visible = false

	_panel = PanelContainer.new()
	_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.04, 0.05, 0.07, 0.62)
	style.set_corner_radius_all(10)
	style.set_content_margin_all(10)
	_panel.add_theme_stylebox_override(&"panel", style)
	_panel.visible = false
	block.add_child(_panel)

	var box := VBoxContainer.new()
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	box.add_theme_constant_override(&"separation", 4)
	_panel.add_child(box)

	_live_label = _label(box, 28, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_TEXT)
	_live_label.visible = false
	_fresh_label = _label(box, 18, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_GOOD)
	_feed_label = _label(box, 18, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_DIM)
	_feed_label.visible = false
	_score_label = _label(box, 34, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_ACCENT)
	_pending_label = _label(box, 20, HORIZONTAL_ALIGNMENT_RIGHT, COLOR_GOOD)
	_timer_bar = _bar(box, COLOR_ACCENT, 10)

	# Landing stamp and banked / lost popup: centre, below the middle (the heat
	# banner and the HUD message sit above it, the speed readout below).
	_stamp_label = _centre_label(72, COLOR_ACCENT, 60, 140)
	_popup_label = _centre_label(44, COLOR_GOOD, 150, 204)
	_popup_sub_label = _centre_label(26, COLOR_TEXT, 204, 240)
	# Level / mastery / title toasts: centre, above the middle.
	_toast_label = _centre_label(48, COLOR_XP, -270, -212)
	_toast_sub_label = _centre_label(24, COLOR_TEXT, -212, -178)


func _centre_label(font_size: int, color: Color, top: int, bottom: int) -> Label:
	var label := _label(self, font_size, HORIZONTAL_ALIGNMENT_CENTER, color)
	label.set_anchors_preset(Control.PRESET_CENTER)
	label.offset_left = -640
	label.offset_right = 640
	label.offset_top = top
	label.offset_bottom = bottom
	label.modulate.a = 0.0
	return label


func _bar(parent: Node, fill: Color, height: int) -> ProgressBar:
	var bar := ProgressBar.new()
	bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bar.min_value = 0.0
	bar.max_value = 1.0
	bar.step = 0.0
	bar.show_percentage = false
	bar.custom_minimum_size = Vector2(BLOCK_WIDTH - 32, height)
	var bar_bg := StyleBoxFlat.new()
	bar_bg.bg_color = Color(1, 1, 1, 0.15)
	bar_bg.set_corner_radius_all(height / 2)
	var bar_fill := StyleBoxFlat.new()
	bar_fill.bg_color = fill
	bar_fill.set_corner_radius_all(height / 2)
	bar.add_theme_stylebox_override(&"background", bar_bg)
	bar.add_theme_stylebox_override(&"fill", bar_fill)
	parent.add_child(bar)
	return bar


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

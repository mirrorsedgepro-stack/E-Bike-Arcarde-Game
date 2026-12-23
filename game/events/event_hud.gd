class_name EventHud
extends Control
## The in-ride HUD of an event: start prompt near a ring, countdown, a small
## panel at the top (clock or time left, gate n / m, split delta, score,
## penalties) and the result card. Labels only; texts are rebuilt at TEXT_HZ
## and only assigned when they changed, so an idle HUD costs nothing and a
## running one a few microseconds a frame.
##
##   var hud := EventHud.new()
##   canvas_layer.add_child(hud)
##   hud.bind(director)

const TEXT_HZ := 10.0
## Top edge of the run panel and the result card (1080p units): under the
## police HUD's stars and status bar, which own the top centre of the screen.
const PANEL_TOP := HudZones.EVENT_PANEL_TOP
const RESULT_SECONDS := 9.0
const FLASH_SECONDS := 3.0
const COL_TEXT := Color(0.96, 0.96, 0.96)
const COL_DIM := Color(0.74, 0.77, 0.82)
const COL_GOOD := Color(0.35, 0.95, 0.5)
const COL_BAD := Color(1.0, 0.42, 0.36)
const COL_MEDAL: Array[Color] = [Color(0.8, 0.8, 0.8), Color(0.82, 0.54, 0.27), Color(0.84, 0.86, 0.9), Color(1.0, 0.82, 0.25)]

var director: EventDirector
## Cost counters for event_perf_test (off in play).
var profile := false
var stat_usec := 0
var stat_frames := 0

var _panel: PanelContainer
var _title: Label
var _main: Label
var _sub: Label
var _extra: Label
var _big: Label
var _prompt: Label
var _card: PanelContainer
var _card_head: Label
var _card_value: Label
var _card_lines: Label
var _text_t := 0.0
var _big_t := 0.0
var _card_t := 0.0
var _flash_t := 0.0
var _flash_text := ""
var _flash_color := COL_TEXT
var _prompt_text := ""


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	HudZones.register(self)
	_panel = _make_panel(Control.PRESET_CENTER_TOP, Vector2(-190.0, PANEL_TOP), Vector2(380.0, 0.0))
	var box := _panel.get_child(0) as VBoxContainer
	_title = _label(box, 15, COL_DIM)
	_main = _label(box, 34, COL_TEXT)
	_sub = _label(box, 17, COL_TEXT)
	_extra = _label(box, 15, COL_DIM)
	_big = Label.new()
	_big.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	_big.offset_left = -400.0
	_big.offset_right = 400.0
	_big.offset_top = -190.0
	_big.offset_bottom = -70.0
	_big.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_big.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_big.add_theme_font_size_override(&"font_size", 96)
	_big.add_theme_color_override(&"font_outline_color", Color(0.0, 0.0, 0.0, 0.85))
	_big.add_theme_constant_override(&"outline_size", 12)
	_big.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_big)
	_prompt = Label.new()
	# Bottom centre, ending EVENT_PROMPT_GAP above the speed readout and growing
	# upwards with the number of lines (see HudZones).
	_prompt.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_prompt.grow_vertical = Control.GROW_DIRECTION_BEGIN
	_prompt.offset_left = -520.0
	_prompt.offset_right = 520.0
	_prompt.offset_top = -(HudZones.SPEED_TOP + HudZones.EVENT_PROMPT_GAP)
	_prompt.offset_bottom = -(HudZones.SPEED_TOP + HudZones.EVENT_PROMPT_GAP)
	_prompt.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_prompt.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	_prompt.add_theme_font_size_override(&"font_size", 20)
	_prompt.add_theme_color_override(&"font_outline_color", Color(0.0, 0.0, 0.0, 0.9))
	_prompt.add_theme_constant_override(&"outline_size", 6)
	_prompt.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_prompt)
	_card = _make_panel(Control.PRESET_CENTER_TOP, Vector2(-230.0, PANEL_TOP), Vector2(460.0, 0.0))      # above the rider, where the run panel was
	var cbox := _card.get_child(0) as VBoxContainer
	_card_head = _label(cbox, 24, COL_TEXT)
	_card_value = _label(cbox, 44, COL_TEXT)
	_card_lines = _label(cbox, 17, COL_DIM)
	_panel.visible = false
	_card.visible = false
	_big.visible = false
	_prompt.visible = false
	set_process(false)


func _make_panel(preset: int, offset: Vector2, min_size: Vector2) -> PanelContainer:
	var panel := PanelContainer.new()
	panel.set_anchors_and_offsets_preset(preset)
	panel.position += offset
	panel.custom_minimum_size = min_size
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var style := StyleBoxFlat.new()
	style.bg_color = Color(0.03, 0.04, 0.06, 0.62)
	style.set_corner_radius_all(6)
	style.content_margin_left = 16.0
	style.content_margin_right = 16.0
	style.content_margin_top = 8.0
	style.content_margin_bottom = 10.0
	panel.add_theme_stylebox_override(&"panel", style)
	var box := VBoxContainer.new()
	box.add_theme_constant_override(&"separation", 0)
	box.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.add_child(box)
	add_child(panel)
	return panel


func _label(parent: Node, size: int, color: Color) -> Label:
	var l := Label.new()
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.add_theme_font_size_override(&"font_size", size)
	l.add_theme_color_override(&"font_color", color)
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(l)
	return l


func bind(p_director: EventDirector) -> void:
	director = p_director
	director.event_started.connect(_on_started)
	director.event_countdown.connect(_on_countdown)
	director.event_checkpoint.connect(_on_checkpoint)
	director.event_finished.connect(_on_finished)
	director.event_failed.connect(_on_failed)
	director.prompt_changed.connect(set_prompt)


## The line shown near a start ring ("" hides it).
func set_prompt(text: String) -> void:
	if text == _prompt_text:
		return
	_prompt_text = text
	_prompt.text = text
	_prompt.visible = not text.is_empty()


## What the panel shows right now, for tests: {title, main, sub, extra, big, prompt, card}.
func texts() -> Dictionary:
	return {"title": _title.text, "main": _main.text, "sub": _sub.text, "extra": _extra.text,
		"big": _big.text if _big.visible else "", "prompt": _prompt_text,
		"card": "%s|%s|%s" % [_card_head.text, _card_value.text, _card_lines.text] if _card.visible else "",
		"panel": _panel.visible}


func _on_started(def: EventDef) -> void:
	_card.visible = false
	_card_t = 0.0
	_title.text = "%s  -  %s" % [def.title.to_upper(), def.type_title()]
	_main.text = ""
	_sub.text = ""
	_extra.text = ""
	_flash_t = 0.0
	_panel.visible = true
	_text_t = 0.0
	set_process(true)
	_refresh()


func _on_countdown(number: int) -> void:
	_big.text = str(number) if number > 0 else "GO"
	_big.add_theme_color_override(&"font_color", COL_TEXT if number > 0 else COL_GOOD)
	_big.visible = true
	_big_t = 1.1 if number > 0 else 0.9


func _on_checkpoint(_index: int, _total: int, _time: float, delta_best: float) -> void:
	if is_nan(delta_best):
		return
	_flash_text = "%+.2f" % delta_best
	_flash_color = COL_GOOD if delta_best <= 0.0 else COL_BAD
	_flash_t = FLASH_SECONDS
	_refresh()


func _on_finished(def: EventDef, result: Dictionary) -> void:
	_panel.visible = false
	_big.visible = false
	var medal := int(result.get("medal", 0))
	_card_head.text = def.title.to_upper()
	_card_value.text = def.format_value(float(result.get("value", 0.0)))
	_card_value.add_theme_color_override(&"font_color", COL_MEDAL[clampi(medal, 0, 3)])
	var lines := PackedStringArray()
	lines.append(EventDef.MEDAL_NAMES[medal] if medal > 0 else "NO MEDAL")
	if result.get("new_best", false):
		var before := float(result.get("best_before", 0.0))
		lines.append("NEW BEST" if before <= 0.0 else "NEW BEST  (was %s)" % def.format_value(before))
	elif float(result.get("best_before", 0.0)) > 0.0:
		lines.append("Best  %s" % def.format_value(float(result.best_before)))
	if def.type == EventDef.Type.DELIVERY and float(result.get("penalty_s", 0.0)) > 0.0:
		lines.append("Ride %s  +  penalties %.1f s  (heat %.0f s, crashes %d)" % [EventDef.format_time(float(result.time)),
				float(result.penalty_s), float(result.get("heat_s", 0.0)), int(result.get("crashes", 0))])
	var targets := def.medal_targets(int(result.get("tier", 0)))
	if targets.size() >= 3:
		lines.append("Gold %s   Silver %s   Bronze %s" % [def.format_value(targets[0]), def.format_value(targets[1]), def.format_value(targets[2])])
	var cash := int(result.get("cash", 0))
	var xp := int(result.get("xp", 0))
	if cash > 0 or xp > 0:
		lines.append("+$%d   +%d XP" % [cash, xp])
	_card_lines.text = "\n".join(lines)
	_card.visible = true
	_card_t = RESULT_SECONDS
	set_process(true)


func _on_failed(def: EventDef, reason: StringName) -> void:
	_panel.visible = false
	_big.visible = false
	_card_head.text = def.title.to_upper()
	_card_value.text = "EVENT OVER"
	_card_value.add_theme_color_override(&"font_color", COL_BAD)
	_card_lines.text = EventDirector.reason_text(reason)
	_card.visible = true
	_card_t = RESULT_SECONDS * 0.5
	set_process(true)


func _process(delta: float) -> void:
	if not profile:
		_frame(delta)
		return
	var t0 := Time.get_ticks_usec()
	_frame(delta)
	stat_usec += Time.get_ticks_usec() - t0
	stat_frames += 1


func _frame(delta: float) -> void:
	if _big_t > 0.0:
		_big_t -= delta
		if _big_t <= 0.0:
			_big.visible = false
	if _card_t > 0.0:
		_card_t -= delta
		if _card_t <= 0.0:
			_card.visible = false
	if _flash_t > 0.0:
		_flash_t -= delta
	if _panel.visible:
		_text_t -= delta
		if _text_t <= 0.0:
			_text_t = 1.0 / TEXT_HZ
			_refresh()
	elif _big_t <= 0.0 and _card_t <= 0.0:
		set_process(false)


func _set_text(label: Label, text: String) -> void:
	if label.text != text:
		label.text = text


func _refresh() -> void:
	if director == null or director.run == null or director.active_def == null:
		return
	var run := director.run
	var def := director.active_def
	if run.state == EventRun.State.COUNTDOWN:
		_set_text(_main, "GET READY")
		_set_text(_sub, _targets_line(def, run.tier))
		_set_text(_extra, "")
		return
	var quit := "   [%s] quit" % director.abandon_hint()
	match def.type:
		EventDef.Type.TIME_TRIAL:
			_set_text(_main, _clock(run.clock))
			var sub := "GATE %d / %d" % [mini(run.next_gate + 1, run.course.size()), run.course.size()]
			if run.course.laps > 1 and run.next_gate < run.course.size():
				sub = "LAP %d / %d   %s" % [run.course.gate_lap[run.next_gate], run.course.laps, sub]
			if _flash_t > 0.0:
				sub += "   " + _flash_text
				_sub.add_theme_color_override(&"font_color", _flash_color)
			else:
				_sub.add_theme_color_override(&"font_color", COL_TEXT)
			_set_text(_sub, sub)
			_set_text(_extra, "%.0f m to the gate%s" % [director.target_distance(), quit])
		EventDef.Type.DELIVERY:
			_set_text(_main, _clock(run.clock + run.penalty_s))
			_sub.add_theme_color_override(&"font_color", COL_BAD if director.heat() > 0 else COL_TEXT)
			_set_text(_sub, "DROP-OFF %.0f m" % director.target_distance() + ("   HEAT x%d" % director.heat() if director.heat() > 0 else ""))
			_set_text(_extra, ("penalties +%.1f s" % run.penalty_s if run.penalty_s > 0.0 else "stay clean: heat and crashes add time") + quit)
		EventDef.Type.STUNT_SESSION:
			_set_text(_main, _clock(run.time_left()))
			_sub.add_theme_color_override(&"font_color", COL_TEXT)
			_set_text(_sub, "SCORE %d XP" % roundi(run.score) + ("   +%d unbanked" % roundi(run.pending) if run.pending >= 1.0 else ""))
			_set_text(_extra, _targets_line(def, run.tier) + "   [%s] finish" % director.abandon_hint())
		EventDef.Type.GRIND:
			_set_text(_main, _clock(run.time_left()))
			_sub.add_theme_color_override(&"font_color", COL_TEXT)
			var best := def.format_value(run.score) if run.score > 0.0 else "--"
			var live := ""
			if run.pending > 0.0:
				live = "   now %.1f m" % run.pending if def.grind_metric == EventDef.GRIND_DISTANCE else "   +%d unbanked" % roundi(run.pending)
			_set_text(_sub, "BEST %s%s" % [best, live])
			_set_text(_extra, _targets_line(def, run.tier) + "   [%s] finish" % director.abandon_hint())


static func _clock(seconds: float) -> String:
	var s := maxf(seconds, 0.0)
	var whole := int(s / 60.0)
	return "%d:%04.1f" % [whole, s - whole * 60.0]


static func _targets_line(def: EventDef, tier: int) -> String:
	var t := def.medal_targets(tier)
	if t.size() < 3:
		return ""
	return "G %s   S %s   B %s" % [def.format_value(t[0]), def.format_value(t[1]), def.format_value(t[2])]

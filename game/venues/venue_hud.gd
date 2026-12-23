class_name VenueHud
extends Control
## Timing panel for a VenueTimer: current lap, sectors with deltas (green =
## faster than your best sector, purple = best ever set this session and
## saved, red = slower), best lap, medal targets, last lap result.
##
##   var hud := VenueHud.new()
##   canvas_layer.add_child(hud)
##   hud.set_timer(timer)

const COL_TEXT := Color(0.95, 0.95, 0.95)
const COL_DIM := Color(0.70, 0.72, 0.75)
const COL_GREEN := Color(0.30, 0.90, 0.40)
const COL_PURPLE := Color(0.78, 0.45, 1.0)
const COL_RED := Color(1.0, 0.40, 0.35)
const COL_MEDAL: Array[Color] = [Color(0.7, 0.7, 0.7), Color(0.80, 0.52, 0.25), Color(0.82, 0.84, 0.88), Color(1.0, 0.82, 0.25)]

var timer: VenueTimer
var _sectors: Array = []          # [time, delta, is_best]
var _flash := ""
var _flash_color := COL_TEXT
var _flash_time := 0.0


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	HudZones.register(self)


## The panel's rectangle: left edge, middle of the screen (HudZones), clear of
## the scoreboard and the stunt block on the right and of the map's legend.
static func panel_rect() -> Rect2:
	return Rect2(HudZones.LEFT_MARGIN, HudZones.VENUE_PANEL_TOP, HudZones.VENUE_PANEL_W, 206.0)


func set_timer(t: VenueTimer) -> void:
	timer = t
	t.lap_started.connect(func() -> void: _sectors.clear())
	t.sector.connect(func(index: int, time: float, delta_best: float) -> void:
		while _sectors.size() <= index:
			_sectors.append([0.0, 0.0, false])
		_sectors[index] = [time, delta_best, delta_best < 0.0])
	t.lap_finished.connect(func(time: float, medal: int, cash: int) -> void:
		_flash = "LAP %s" % VenueTimer.format_time(time)
		if medal > 0:
			_flash += "  %s" % VenueTimer.MEDAL_NAMES[medal]
		if cash > 0:
			_flash += "  +$%d" % cash
		_flash_color = COL_MEDAL[medal]
		_flash_time = 5.0)
	t.invalidated.connect(func(reason: StringName) -> void:
		_flash = "LAP INVALID: %s" % String(reason).replace("_", " ").to_upper()
		_flash_color = COL_RED
		_flash_time = 4.0)
	t.speed_trap.connect(func(kmh: float, _best: float) -> void:
		if _flash_time <= 0.0:
			_flash = "SPEED TRAP %.0f km/h" % kmh
			_flash_color = COL_TEXT
			_flash_time = 2.5)


func _process(delta: float) -> void:
	_flash_time = maxf(0.0, _flash_time - delta)
	queue_redraw()


func _draw() -> void:
	if timer == null or timer.layout == null:
		return
	# An event that is running has its own clock, gates and medal targets at
	# the top of the screen (EventHud): the free-lap panel steps aside so the
	# rider never reads two clocks and two sets of targets.
	var director := EventDirector.find(get_tree())
	if director != null and director.is_active():
		return
	var font := get_theme_default_font()
	var panel := panel_rect()
	var x := panel.position.x + 14.0
	var y := panel.position.y + 30.0
	draw_rect(panel, Color(0.0, 0.0, 0.0, 0.45))
	var title := "%s  %s" % [timer.info.title, timer.layout.title]
	draw_string(font, Vector2(x, y), title, HORIZONTAL_ALIGNMENT_LEFT, panel.size.x - 20.0, 16, COL_DIM)
	y += 34.0
	var lap_col := COL_TEXT if timer.valid else COL_RED
	var lap_text := VenueTimer.format_time(timer.lap_time) if timer.running else "CROSS THE LINE"
	draw_string(font, Vector2(x, y), lap_text, HORIZONTAL_ALIGNMENT_LEFT, panel.size.x - 20.0, 30, lap_col)
	y += 28.0
	var rec := timer.record()
	var best_sectors: Array = rec.get("best_sectors", [])
	var count := timer.layout.gates.size()
	for i in count:
		var text := "S%d  --.---" % (i + 1)
		var col := COL_DIM
		if i < _sectors.size():
			var e: Array = _sectors[i]
			text = "S%d  %6.3f" % [i + 1, e[0]]
			col = COL_TEXT
			if e[1] != 0.0:
				text += "  %+.3f" % e[1]
				col = COL_GREEN if e[1] < 0.0 else COL_RED
			elif i < best_sectors.size() and is_equal_approx(float(best_sectors[i]), float(e[0])):
				col = COL_PURPLE
		draw_string(font, Vector2(x, y), text, HORIZONTAL_ALIGNMENT_LEFT, panel.size.x - 20.0, 18, col)
		y += 22.0
	y += 4.0
	draw_string(font, Vector2(x, y), "BEST  %s   LAST  %s" % [VenueTimer.format_time(float(rec.get("best_lap", 0.0))), VenueTimer.format_time(timer.last_lap)],
			HORIZONTAL_ALIGNMENT_LEFT, panel.size.x - 20.0, 16, COL_TEXT)
	y += 22.0
	var targets := timer.medal_targets()
	if targets.size() >= 3:
		var got := int(rec.get("medal", 0))
		var names := ["GOLD", "SILVER", "BRONZE"]
		# "FREE LAP": these are the flying-lap targets of the venue's own timing,
		# not those of an event that starts here (standing start, in its prompt).
		draw_string(font, Vector2(x, y), "FREE LAP", HORIZONTAL_ALIGNMENT_LEFT, 80.0, 15, COL_DIM)
		var cx := x + 86.0
		for i in 3:
			var medal := 3 - i
			var col: Color = COL_MEDAL[medal] if got < medal else COL_MEDAL[medal].darkened(0.45)
			draw_string(font, Vector2(cx, y), "%s %s" % [names[i].left(1), VenueTimer.format_time(float(targets[i]))], HORIZONTAL_ALIGNMENT_LEFT, 92.0, 15, col)
			cx += 92.0
	if _flash_time > 0.0:
		# Lap result, invalid lap, speed trap: under the panel, in its own column.
		var at := Vector2(panel.position.x + 2.0, panel.end.y + 36.0)
		draw_string_outline(font, at, _flash, HORIZONTAL_ALIGNMENT_LEFT, -1, 28, 8, Color(0.0, 0.0, 0.0, 0.85))
		draw_string(font, at, _flash, HORIZONTAL_ALIGNMENT_LEFT, -1, 28, _flash_color)

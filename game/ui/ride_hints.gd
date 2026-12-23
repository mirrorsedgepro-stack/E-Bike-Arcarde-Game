class_name RideHints
extends CanvasLayer
## Contextual how-to hints while riding: a small panel (title, one sentence,
## the buttons as glyphs for the device in use) that appears the first times
## something happens that the game otherwise never explains:
##
##   wheelie     front wheel up for a moment      stances, rear brake
##   air         airborne for a moment            tricks
##   lift        the power map cuts torque        lift control, lean back, map up
##   loop_out    crashed by looping out           feather, rear brake, lower map
##   crash       any other crash                  reset keys
##   rail        a grindable rail close ahead     hop onto it
##   grind       locked onto a rail               balance, pop off
##   arcade / realistic   handling mode changed   what the mode does
##   power map changed    one line about the new map (always shown)
##
## Each hint shows LIMITS[id] times per session at most, one at a time, with a
## pause between two. Text lives in HelpContent.HINTS. The "Riding hints" HUD
## setting switches the whole thing off (`enabled`); the tutorial sets
## `suppressed` while it gives its own instructions.
##
##   var hints := RideHints.new()
##   host.add_child(hints)
##   hints.setup(bike, handling)

const SHOW_S := 7.0
const NOTE_S := 4.0
const GAP_S := 4.0
const SAMPLE_S := 0.1
const RAIL_SCAN_S := 0.5
const RAIL_AHEAD_M := 9.0
const RAIL_RADIUS_M := 8.0
const CRASH_LOOP_OUT := 3            # BikeHud.CRASH_NAMES index
const LIMITS := {"wheelie": 2, "air": 2, "lift": 2, "loop_out": 2, "crash": 2, "rail": 3, "grind": 2, "arcade": 2, "realistic": 2}
## Seconds a condition must hold before its hint shows.
const HOLD := {"wheelie": 0.5, "air": 0.35, "lift": 0.6}

var enabled := true:
	set(value):
		enabled = value
		if not value:
			dismiss()
var suppressed := false:
	set(value):
		suppressed = value
		if value:
			dismiss()
var bike: Node3D
var handling: HandlingControl
## How often each hint was shown this session.
var counts := {}
## Id of the hint on screen ("" = none; "power_map" for the map note).
var current := ""

var _panel: PanelContainer
var _title: Label
var _text: Label
var _bar: InputPromptBar
var _left := 0.0
var _gap := 2.0
var _sample := 0.0
var _rail_scan := 0.0
var _held := {"wheelie": 0.0, "air": 0.0, "lift": 0.0}
var _was_crashed := false
var _was_grinding := false
var _rail_near := false
var _power_map := -1
var _grind: Node


func _ready() -> void:
	layer = 41
	process_mode = Node.PROCESS_MODE_ALWAYS
	_panel = PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = Color(0.05, 0.06, 0.08, 0.78)
	box.set_corner_radius_all(8)
	box.border_color = ShellTheme.COL_FOCUS
	box.border_width_left = 4
	box.content_margin_left = 16
	box.content_margin_right = 16
	box.content_margin_top = 10
	box.content_margin_bottom = 10
	_panel.add_theme_stylebox_override(&"panel", box)
	_panel.set_anchors_preset(Control.PRESET_TOP_LEFT)
	_panel.position = Vector2(28, 68)
	_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_panel.visible = false
	add_child(_panel)
	HudZones.register(_panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 6)
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_panel.add_child(col)
	_title = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_FOCUS)
	col.add_child(_title)
	_text = ShellTheme.label("", ShellTheme.FONT_SMALL + 1)
	_text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_text.custom_minimum_size.x = 560
	col.add_child(_text)
	_bar = InputPromptBar.new()
	_bar.glyph_height = 28.0
	col.add_child(_bar)


func setup(p_bike: Node3D, p_handling: HandlingControl = null) -> void:
	bike = p_bike
	handling = p_handling
	if handling != null:
		handling.mode_changed.connect(_on_mode_changed)


## Which hint a riding state asks for ("" = none), by priority. `state` keys:
## crashed_now (bool, the crash happened this sample), crash_reason (int),
## grinding_now (bool, the grind started this sample), rail_near (bool),
## speed (m/s), held { wheelie, air, lift: seconds the condition has held }.
## `shown` = counts so far. Pure: tests call it directly.
static func pick(state: Dictionary, shown: Dictionary) -> String:
	var held: Dictionary = state.get("held", {})
	var order: Array[String] = []
	if bool(state.get("crashed_now", false)):
		order.append("loop_out" if int(state.get("crash_reason", 0)) == CRASH_LOOP_OUT else "crash")
	if bool(state.get("grinding_now", false)):
		order.append("grind")
	if float(held.get("air", 0.0)) >= float(HOLD.air):
		order.append("air")
	if float(held.get("wheelie", 0.0)) >= float(HOLD.wheelie):
		order.append("wheelie")
	if float(held.get("lift", 0.0)) >= float(HOLD.lift):
		order.append("lift")
	if bool(state.get("rail_near", false)) and float(state.get("speed", 0.0)) > 2.5 and not bool(state.get("grinding", false)):
		order.append("rail")
	for id: String in order:
		if int(shown.get(id, 0)) < int(LIMITS.get(id, 1)):
			return id
	return ""


## Shows hint `id` now (counts it). False when its limit is used up or hints are off.
func show_hint(id: String, force := false) -> bool:
	if not HelpContent.HINTS.has(id) or not enabled or suppressed:
		return false
	if not force and int(counts.get(id, 0)) >= int(LIMITS.get(id, 1)):
		return false
	counts[id] = int(counts.get(id, 0)) + 1
	var h: Dictionary = HelpContent.HINTS[id]
	_present(id, str(h.title), str(h.text), h.prompts, SHOW_S)
	return true


func dismiss() -> void:
	current = ""
	_left = 0.0
	if _panel != null:
		_panel.visible = false


func _present(id: String, title: String, text: String, prompts: Array, seconds: float) -> void:
	current = id
	_left = seconds
	_title.text = title
	_text.text = text
	_text.visible = not text.is_empty()
	_bar.set_prompts(prompts)
	_bar.visible = not prompts.is_empty()
	_panel.modulate.a = 1.0
	_panel.visible = true
	_panel.reset_size()


func _on_mode_changed(mode: int) -> void:
	show_hint("arcade" if mode == HandlingMode.ARCADE else "realistic")


func _process(delta: float) -> void:
	if _panel == null:
		return
	if get_tree().paused:
		_panel.visible = false
		return
	if not current.is_empty():
		_left -= delta
		_panel.visible = true
		_panel.modulate.a = clampf(_left / 0.6, 0.0, 1.0)
		if _left <= 0.0:
			dismiss()
			_gap = GAP_S
	else:
		_gap = maxf(_gap - delta, 0.0)
	_sample -= delta
	if _sample <= 0.0:
		_sample = SAMPLE_S
		_step(SAMPLE_S)


func _step(dt: float) -> void:
	if bike == null or not is_instance_valid(bike) or not bike.has_method(&"get_telemetry"):
		return
	var t: Dictionary = bike.call(&"get_telemetry")
	var front := bool(t.get("front_grounded", true))
	var rear := bool(t.get("rear_grounded", true))
	var airborne := bool(t.get("airborne", false)) or (not front and not rear)
	var crashed := bool(t.get("crashed", false))
	_hold("air", airborne and not crashed, dt)
	_hold("wheelie", rear and not front and not crashed and float(t.get("pitch_angle", 0.0)) > 0.14, dt)
	_hold("lift", float(t.get("lift_control", 0.0)) > 0.25 and not crashed, dt)
	if _grind == null or not is_instance_valid(_grind):
		_grind = bike.get_node_or_null(^"GrindController")
	var grinding: bool = _grind != null and bool(_grind.call(&"is_grinding"))
	_rail_scan -= dt
	if _rail_scan <= 0.0:
		_rail_scan = RAIL_SCAN_S
		_rail_near = false
		if int(counts.get("rail", 0)) < int(LIMITS.rail) and not grinding and not airborne:
			var ahead: Vector3 = bike.global_position - bike.global_transform.basis.z * RAIL_AHEAD_M
			_rail_near = not GrindRailIndex.query_radius(ahead, RAIL_RADIUS_M).is_empty()
	# The power map note: always, and it replaces whatever is up.
	var map := int(t.get("power_map", -1))
	if _power_map >= 0 and map != _power_map and map >= 0 and map < HelpContent.POWER_MAP_NOTES.size() and enabled and not suppressed:
		_present("power_map", "POWER MAP", HelpContent.POWER_MAP_NOTES[map], [[&"power_map_down", "Down"], [&"power_map_up", "Up"]], NOTE_S)
	_power_map = map
	var state := {
		"crashed_now": crashed and not _was_crashed, "crash_reason": int(t.get("crash_reason", 0)),
		"grinding_now": grinding and not _was_grinding, "grinding": grinding, "rail_near": _rail_near,
		"speed": float(t.get("speed", 0.0)), "held": _held,
	}
	_was_crashed = crashed
	_was_grinding = grinding
	var want := pick(state, counts)
	if want.is_empty():
		return
	# Crashes and grinds interrupt; everything else waits for a free panel.
	var urgent := want == "loop_out" or want == "crash" or want == "grind"
	if urgent or (current.is_empty() and _gap <= 0.0):
		show_hint(want)


func _hold(id: String, on: bool, dt: float) -> void:
	_held[id] = float(_held[id]) + dt if on else 0.0

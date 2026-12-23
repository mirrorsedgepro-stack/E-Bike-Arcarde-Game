class_name BikeHud
extends CanvasLayer
## Riding HUD + F3 debug overlay. Text refreshes at a fixed low rate to keep
## string formatting off the per-frame path; bars redraw every frame.

const POWER_MAP_NAMES: PackedStringArray = ["ECO", "STREET", "RACE", "FULL"]
const CRASH_NAMES: PackedStringArray = ["", "LOW SIDE", "HIGH SIDE", "LOOP OUT", "ENDO", "IMPACT"]
const TEXT_HZ := 15.0

@export var bike_path: NodePath

var message := "":
	set(value):
		message = value
		if _message_label != null:
			_message_label.text = value

## Optional VfxDirector; when set, the debug overlay shows its particle budget.
var vfx: Node

## Shown next to the speed; refresh_bike_name() re-reads it from the spec.
var bike_name := ""
## Handling mode shown after the bike name ("REALISTIC" / "ARCADE"; HandlingControl sets it).
var handling_tag := ""

## True: the engineering readout (power, volts, temperatures, lean, per-wheel
## bars, frame rate). False: bike, power map, battery only. The riding scenes
## follow the "hud_telemetry" setting (GameSettings.apply_hud); the testbed
## keeps the full readout.
var telemetry := true:
	set(value):
		telemetry = value
		_apply_telemetry()

var _bike: EBikeBody3D
var _t: Dictionary
var _text_timer := 0.0
var _speed_label: Label
var _info_label: Label
var _perf_label: Label
var _debug_label: Label
var _message_label: Label
var _bars: Control


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_bike = get_node_or_null(bike_path) as EBikeBody3D
	if _bike == null:
		_bike = get_tree().get_first_node_in_group(&"player_bike") as EBikeBody3D

	refresh_bike_name()

	var root := Control.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(root)
	HudZones.register(root)

	_speed_label = _label(root, 88, HORIZONTAL_ALIGNMENT_CENTER)
	_speed_label.set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	_speed_label.offset_left = -220
	_speed_label.offset_right = 220
	_speed_label.offset_top = -170
	_speed_label.offset_bottom = -40

	_info_label = _label(root, 22, HORIZONTAL_ALIGNMENT_LEFT)
	_info_label.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
	_info_label.offset_left = 28
	_info_label.offset_right = 520
	_info_label.offset_top = -250
	_info_label.offset_bottom = -24
	_info_label.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM

	_perf_label = _label(root, 18, HORIZONTAL_ALIGNMENT_RIGHT)
	_perf_label.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_perf_label.offset_left = -420
	_perf_label.offset_right = -20
	_perf_label.offset_top = 14
	_perf_label.offset_bottom = 90

	_debug_label = _label(root, 17, HORIZONTAL_ALIGNMENT_LEFT)
	_debug_label.set_anchors_preset(Control.PRESET_TOP_LEFT)
	_debug_label.offset_left = 20
	_debug_label.offset_top = 14
	_debug_label.offset_right = 760
	_debug_label.offset_bottom = 520
	_debug_label.visible = false

	_message_label = _label(root, 44, HORIZONTAL_ALIGNMENT_CENTER)
	_message_label.set_anchors_preset(Control.PRESET_CENTER)
	_message_label.offset_left = -500
	_message_label.offset_right = 500
	_message_label.offset_top = -160
	_message_label.offset_bottom = -80
	_message_label.text = message

	_bars = Control.new()
	_bars.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	_bars.offset_left = -330
	_bars.offset_right = -24
	_bars.offset_top = -206
	_bars.offset_bottom = -24
	_bars.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_bars.draw.connect(_draw_bars)
	root.add_child(_bars)
	_apply_telemetry()


func _apply_telemetry() -> void:
	if _bars == null:
		return
	_bars.visible = telemetry
	_perf_label.visible = telemetry
	_text_timer = 0.0


## "STREET" plus what the map is doing to the front wheel right now.
static func map_text(t: Dictionary) -> String:
	var text := POWER_MAP_NAMES[clampi(int(t.get("power_map", 3)), 0, 3)]
	var lift := float(t.get("lift_control", 0.0))
	if lift > 0.05:
		text += "  LIFT CONTROL %d%%" % roundi(lift * 100.0)
	return text


func refresh_bike_name() -> void:
	if _bike != null:
		bike_name = _bike.get_spec().name


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed(&"debug_overlay"):
		_debug_label.visible = not _debug_label.visible
		_text_timer = 0.0


func _process(delta: float) -> void:
	if _bike == null:
		return
	_t = _bike.get_telemetry()
	_bars.queue_redraw()
	_text_timer -= delta
	if _text_timer > 0.0:
		return
	_text_timer = 1.0 / TEXT_HZ
	_refresh_text()


func _refresh_text() -> void:
	var t := _t
	_speed_label.text = "%d" % roundi(float(t.speed) * 3.6)
	var head := "km/h   %s" % (bike_name if handling_tag.is_empty() else "%s   [%s]" % [bike_name, handling_tag])
	if not telemetry:
		_info_label.text = "%s\nMAP  %s\nBATT %3.0f%%    REGEN %d" % [head, map_text(t), float(t.soc) * 100.0, t.regen_level]
	else:
		_info_label.text = "\n".join(PackedStringArray([
			head,
			"POWER  %5.1f kW   %4.0f Nm" % [t.power_kw, t.wheel_torque],
			"BATT   %4.1f V  %+5.0f A  %3.0f%%" % [t.battery_voltage, t.battery_current, float(t.soc) * 100.0],
			"MOTOR  %3.0f°C  ctrl %3.0f°C  derate %3.0f%%" % [t.motor_temp, t.ctrl_temp, float(t.thermal_derate) * 100.0],
			"MAP    %s    REGEN %d" % [map_text(t), t.regen_level],
			"LEAN  %+5.1f°   PITCH %+5.1f°" % [rad_to_deg(t.lean_angle), rad_to_deg(t.pitch_angle)],
		]))
	_perf_label.text = "%d FPS\nphysics %.2f ms   bike sim %.0f µs" % [
		Engine.get_frames_per_second(),
		Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0,
		_bike.get_sim_time_avg_usec(),
	]
	if t.crashed and message == "":
		_message_label.text = "CRASHED: %s   -   %s to get back on" % [CRASH_NAMES[clampi(t.crash_reason, 0, 5)], InputHub.label(&"reset_bike")]
	elif message == "":
		_message_label.text = ""
	if _debug_label.visible:
		_debug_label.text = _debug_text(t)


func _debug_text(t: Dictionary) -> String:
	var lines := PackedStringArray()
	var pos := _bike.global_position
	lines.append("pos %.1f %.2f %.1f   fwd %.2f m/s   yaw rate %+.2f   drift %+.1f°" % [
		pos.x, pos.y, pos.z, t.forward_speed, t.yaw_rate, rad_to_deg(t.drift_angle)])
	lines.append("accel long %+.2f lat %+.2f   steer %+.1f°   airborne %s (%.2f s)   landing %.1f m/s" % [
		t.accel_long, t.accel_lat, rad_to_deg(t.steer_angle), t.airborne, t.air_time, t.landing_impact])
	lines.append("motor %.0f rpm  %.1f Nm   phase %.0f A   tail contact %s (%.1f m/s)" % [
		t.motor_rpm, t.motor_torque, t.phase_current, t.tail_contact, t.tail_scrape_speed])
	for prefix: String in ["front_", "rear_"]:
		lines.append("")
		lines.append("%s %s  %s  load %5.0f N  spin %6.1f rad/s%s" % [
			prefix.trim_suffix("_").to_upper(),
			EBikeBody3D.get_surface_name(t[prefix + "surface"]),
			"ground" if t[prefix + "grounded"] else "AIR   ",
			t[prefix + "load"], t[prefix + "spin"],
			"  LOCKED" if t[prefix + "locked"] else ""])
		lines.append("   slip ratio %+.3f  angle %+5.1f°  grip %3.0f%%  Fx %+5.0f  Fy %+5.0f" % [
			t[prefix + "slip_ratio"], rad_to_deg(t[prefix + "slip_angle"]),
			float(t[prefix + "grip_usage"]) * 100.0, t[prefix + "long_force"], t[prefix + "lat_force"]])
		lines.append("   susp %3.0f mm (%3.0f%%)  %+.2f m/s%s  sink %2.0f mm  rotor %3.0f°C" % [
			float(t[prefix + "susp_travel"]) * 1000.0, float(t[prefix + "susp_travel_norm"]) * 100.0,
			t[prefix + "susp_velocity"], "  BOTTOM" if t[prefix + "bottomed"] else "",
			float(t[prefix + "sinkage"]) * 1000.0, t[prefix + "rotor_temp"]])
	lines.append("")
	lines.append("substeps %d   ground rays/tick %d   sim %.0f µs (avg %.0f)" % [
		_bike.get_substeps_last_tick(), _bike.get_rays_last_tick(),
		_bike.get_sim_time_usec(), _bike.get_sim_time_avg_usec()])
	if vfx != null:
		var stats: Dictionary = vfx.get_stats()
		lines.append("vfx particles %d / %d   emitters %d   skid decals %d   culled %s" % [
			stats.get(&"total", 0), stats.get(&"cap", 0), stats.get(&"active_emitters", 0),
			stats.get(&"decals", 0), stats.get(&"culled_effects", 0)])
	return "\n".join(lines)


# Per wheel: suspension travel, |slip ratio|, grip usage + surface name.
func _draw_bars() -> void:
	if _t.is_empty():
		return
	var font := ThemeDB.fallback_font
	var w := _bars.size.x
	var y := 0.0
	_bars.draw_rect(Rect2(-10, -8, w + 20, _bars.size.y + 12), Color(0, 0, 0, 0.35))
	for prefix: String in ["front_", "rear_"]:
		var surface: int = _t[prefix + "surface"]
		var title := "%s  %s" % [prefix.trim_suffix("_").to_upper(), EBikeBody3D.get_surface_name(surface)]
		if not _t[prefix + "grounded"]:
			title += "  (air)"
		_bars.draw_string(font, Vector2(0, y + 16), title, HORIZONTAL_ALIGNMENT_LEFT, -1, 16, Color.WHITE)
		y += 22
		y = _bar(font, y, w, "SUSP", _t[prefix + "susp_travel_norm"], Color(0.3, 0.75, 1.0))
		y = _bar(font, y, w, "SLIP", absf(_t[prefix + "slip_ratio"]) / 0.5, Color(1.0, 0.75, 0.2))
		y = _bar(font, y, w, "GRIP", _t[prefix + "grip_usage"], Color(0.4, 0.9, 0.4))
		y += 10


func _bar(font: Font, y: float, width: float, caption: String, value: float, color: Color) -> float:
	const LABEL_W := 52.0
	const H := 14.0
	_bars.draw_string(font, Vector2(0, y + 12), caption, HORIZONTAL_ALIGNMENT_LEFT, -1, 13, Color(0.85, 0.85, 0.85))
	var track := Rect2(LABEL_W, y, width - LABEL_W, H)
	_bars.draw_rect(track, Color(0, 0, 0, 0.45))
	var v := clampf(value, 0.0, 1.0)
	var fill := color if value <= 1.0 else Color(1.0, 0.25, 0.2)
	_bars.draw_rect(Rect2(track.position, Vector2(track.size.x * v, H)), fill)
	return y + H + 5.0


func _label(parent: Control, font_size: int, align: HorizontalAlignment) -> Label:
	var label := Label.new()
	label.horizontal_alignment = align
	label.add_theme_font_size_override(&"font_size", font_size)
	label.add_theme_color_override(&"font_color", Color.WHITE)
	label.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.85))
	label.add_theme_constant_override(&"outline_size", maxi(4, font_size / 6))
	label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	parent.add_child(label)
	return label

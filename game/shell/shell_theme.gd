class_name ShellTheme
extends RefCounted
## Colours, sizes and widget builders shared by the shell screens (main menu,
## slot picker, map select, settings, loading, first run). Same palette as the
## pause / garage / controls menus.

const COL_BG := Color(0.04, 0.05, 0.07)
const COL_PANEL := Color(0.08, 0.10, 0.13, 0.94)
const COL_ROW := Color(0.14, 0.16, 0.20, 0.96)
const COL_FOCUS := Color(0.95, 0.55, 0.10)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.60, 0.64, 0.70)
const COL_CASH := Color(1.0, 0.84, 0.25)
const COL_GOOD := Color(0.30, 0.85, 0.40)
const COL_WARN := Color(1.0, 0.45, 0.35)

const FONT_TITLE := 64
const FONT_HEAD := 36
const FONT_ROW := 26
const FONT_BODY := 21
const FONT_SMALL := 18


## Menu sounds asked for so far, by kind (tests; the sound itself is silent
## in headless runs).
static var sound_counts := {}


static var _audio: GDScript


## Menu feedback through the sound director: "move" (focus / value change),
## "accept", "back", "deny", "purchase".
static func sound(kind: StringName) -> void:
	sound_counts[kind] = int(sound_counts.get(kind, 0)) + 1
	# Bound late and never in a headless run: GameAudio needs the VFX scripts,
	# which the dedicated server's pack leaves out, and this file is in it.
	if DisplayServer.get_name() == "headless":
		return
	if _audio == null:
		_audio = load("res://audio/game_audio.gd")
	if _audio != null:
		_audio.call(&"ui", kind)


static func box(colour: Color, radius := 8, margin := 14) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = colour
	s.set_corner_radius_all(radius)
	s.content_margin_left = margin + 4
	s.content_margin_right = margin + 4
	s.content_margin_top = margin * 0.6
	s.content_margin_bottom = margin * 0.6
	return s


static func label(text: String, font_size: int = FONT_BODY, colour: Color = COL_TEXT,
		align: HorizontalAlignment = HORIZONTAL_ALIGNMENT_LEFT) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override(&"font_size", font_size)
	l.add_theme_color_override(&"font_color", colour)
	l.horizontal_alignment = align
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return l


static func panel(colour: Color = COL_PANEL, margin := 24) -> PanelContainer:
	var p := PanelContainer.new()
	p.add_theme_stylebox_override(&"panel", box(colour, 12, margin))
	return p


## A Theme for screens built from plain engine controls (the LAN browser):
## the shell's panel, row buttons, text fields and list at a size that is
## still readable at 1280x720 (the default 16 px font is 11 px there).
##
##   browser.theme = ShellTheme.control_theme()
static func control_theme(font_size: int = FONT_SMALL + 2) -> Theme:
	var t := Theme.new()
	t.default_font_size = font_size
	t.set_stylebox(&"panel", &"PanelContainer", box(COL_PANEL, 12, 10))
	t.set_stylebox(&"normal", &"Button", box(COL_ROW))
	t.set_stylebox(&"hover", &"Button", box(COL_ROW.lightened(0.10)))
	t.set_stylebox(&"disabled", &"Button", box(Color(COL_ROW.darkened(0.3), 0.8)))
	t.set_stylebox(&"focus", &"Button", box(COL_FOCUS))
	t.set_stylebox(&"pressed", &"Button", box(COL_FOCUS.darkened(0.15)))
	t.set_color(&"font_color", &"Button", COL_TEXT)
	t.set_color(&"font_hover_color", &"Button", COL_TEXT)
	t.set_color(&"font_focus_color", &"Button", Color(0.05, 0.05, 0.05))
	t.set_color(&"font_pressed_color", &"Button", Color(0.05, 0.05, 0.05))
	t.set_color(&"font_disabled_color", &"Button", Color(1, 1, 1, 0.35))
	t.set_color(&"font_color", &"Label", COL_TEXT)
	var field := box(COL_ROW.darkened(0.25), 6, 8)
	var field_focus := box(COL_ROW.darkened(0.25), 6, 8)
	field_focus.border_color = COL_FOCUS
	field_focus.set_border_width_all(2)
	for type: StringName in [&"LineEdit", &"ItemList"]:
		t.set_stylebox(&"normal" if type == &"LineEdit" else &"panel", type, field)
		t.set_stylebox(&"focus", type, field_focus)
		t.set_color(&"font_color", type, COL_TEXT)
	t.set_color(&"font_placeholder_color", &"LineEdit", Color(1, 1, 1, 0.4))
	t.set_color(&"font_selected_color", &"ItemList", Color(0.05, 0.05, 0.05))
	t.set_stylebox(&"selected", &"ItemList", box(COL_FOCUS.darkened(0.2), 4, 4))
	t.set_stylebox(&"selected_focus", &"ItemList", box(COL_FOCUS, 4, 4))
	return t


## The orange-on-focus row button every shell list uses.
static func style_button(b: Button, font_size: int = FONT_ROW) -> void:
	b.add_theme_font_size_override(&"font_size", font_size)
	b.add_theme_stylebox_override(&"normal", box(COL_ROW))
	b.add_theme_stylebox_override(&"hover", box(COL_ROW.lightened(0.10)))
	b.add_theme_stylebox_override(&"disabled", box(Color(COL_ROW.darkened(0.3), 0.8)))
	b.add_theme_stylebox_override(&"focus", box(COL_FOCUS))
	b.add_theme_stylebox_override(&"pressed", box(COL_FOCUS.darkened(0.15)))
	b.add_theme_color_override(&"font_color", COL_TEXT)
	b.add_theme_color_override(&"font_hover_color", COL_TEXT)
	b.add_theme_color_override(&"font_focus_color", Color(0.05, 0.05, 0.05))
	b.add_theme_color_override(&"font_pressed_color", Color(0.05, 0.05, 0.05))
	b.add_theme_color_override(&"font_disabled_color", Color(1, 1, 1, 0.35))


static func button(text: String, on_press: Callable = Callable(), min_height := 56.0, font_size: int = FONT_ROW) -> Button:
	var b := Button.new()
	b.text = text
	b.alignment = HORIZONTAL_ALIGNMENT_LEFT
	b.custom_minimum_size = Vector2(0, min_height)
	b.focus_mode = Control.FOCUS_ALL
	style_button(b, font_size)
	b.pressed.connect(func() -> void: sound(&"accept"))
	if on_press.is_valid():
		b.pressed.connect(on_press)
	return b


## Vertical focus chain over the enabled, visible buttons; wraps. Left / right
## stay on the button unless `horizontal` (then the chain runs sideways).
static func chain_focus(buttons: Array, horizontal := false, wrap := true) -> void:
	var live: Array[Control] = []
	for b: Control in buttons:
		if b.visible and b.focus_mode != Control.FOCUS_NONE and not (b is BaseButton and (b as BaseButton).disabled):
			live.append(b)
	for i: int in live.size():
		var b := live[i]
		var prev := live[(i - 1 + live.size()) % live.size()] if (wrap or i > 0) else b
		var next := live[(i + 1) % live.size()] if (wrap or i < live.size() - 1) else b
		if horizontal:
			b.focus_neighbor_left = b.get_path_to(prev)
			b.focus_neighbor_right = b.get_path_to(next)
		else:
			b.focus_neighbor_top = b.get_path_to(prev)
			b.focus_neighbor_bottom = b.get_path_to(next)
			b.focus_neighbor_left = NodePath(".")
			b.focus_neighbor_right = NodePath(".")
		b.focus_previous = b.get_path_to(prev)
		b.focus_next = b.get_path_to(next)


## "1 h 05 min" / "12 min" / "under a minute".
static func play_time_text(seconds: int) -> String:
	if seconds < 60:
		return "under a minute" if seconds > 0 else "not ridden yet"
	var minutes := int(seconds / 60.0)
	if minutes < 60:
		return "%d min" % minutes
	return "%d h %02d min" % [int(minutes / 60.0), minutes % 60]


static func money(amount: int) -> String:
	var digits := str(absi(amount))
	var out := ""
	while digits.length() > 3:
		out = "," + digits.substr(digits.length() - 3) + out
		digits = digits.substr(0, digits.length() - 3)
	return ("-$" if amount < 0 else "$") + digits + out


## Glyph dictionaries (InputGlyph.set_glyph) for menu navigation on the device
## in the player's hands. `what`: "accept" | "back" | "move" | "change" | "tab".
static func nav_glyph(what: String) -> Dictionary:
	var mgr := InputHub.manager()
	var device: int = int(mgr.get(&"device")) if mgr != null else 0
	if device == 0:
		match what:
			"accept":
				return {"kind": "key", "text": "Enter"}
			"back":
				return {"kind": "key", "text": "Esc"}
			"move":
				return {"kind": "key", "text": "Up / Down"}
			"change":
				return {"kind": "key", "text": "Left / Right"}
			"tab":
				return {"kind": "key", "text": "Q / E"}
		return {"kind": "none", "text": "-"}
	var shapes := device == 2
	match what:
		"accept":
			return {"kind": "pad", "text": "Cross" if shapes else "A", "shape": "face_down", "shapes_pad": shapes}
		"back":
			return {"kind": "pad", "text": "Circle" if shapes else "B", "shape": "face_right", "shapes_pad": shapes}
		"move":
			return {"kind": "pad", "text": "D-pad", "shape": "dpad_up", "shapes_pad": shapes}
		"change":
			return {"kind": "pad", "text": "D-pad", "shape": "dpad_right", "shapes_pad": shapes}
		"tab":
			return {"kind": "pad", "text": "L1 / R1" if shapes else "LB / RB", "shape": "bumper_r", "shapes_pad": shapes}
	return {"kind": "none", "text": "-", "shapes_pad": shapes}

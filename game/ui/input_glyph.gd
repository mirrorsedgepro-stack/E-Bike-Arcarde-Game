class_name InputGlyph
extends Control
## Draws the button for an input action on the device the player is using:
## a keycap, a mouse with the button lit, or a controller button (letters or
## shapes, bumpers, triggers, sticks, D-pad). Everything is vector-drawn here:
## no icon files, no logos. Follows InputDeviceManager.device_changed and the
## remap screen automatically.
##
##   var g := InputGlyph.new()
##   g.action = &"rear_brake"        # or g.set_glyph({kind = "key", text = "Esc"})
##   g.caption = "Rear brake"        # optional text to the right

const COL_FACE := Color(0.93, 0.94, 0.96)
const COL_BODY := Color(0.16, 0.18, 0.22, 0.95)
const COL_EDGE := Color(0.62, 0.66, 0.72)
const COL_ACCENT := Color(0.95, 0.55, 0.10)
const COL_CAPTION := Color(0.90, 0.92, 0.95)

@export var action: StringName = &"":
	set(value):
		action = value
		_refresh()
@export var caption := "":
	set(value):
		caption = value
		_refresh()
@export var glyph_height := 34.0:
	set(value):
		glyph_height = value
		_refresh()
## -1 = the active device; otherwise always draw for this one (the remap
## screen shows keyboard glyphs whatever is in the player's hands).
@export var fixed_device := -1

var _glyph := {"kind": "none", "text": "-", "shape": "", "shapes_pad": false}
var _manual := false
var _glyph_w := 34.0


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.device_changed.connect(func(_d: int) -> void: _refresh())
		mgr.bindings_changed.connect(_refresh)
	_refresh()


## Shows a fixed glyph instead of an action's.
func set_glyph(g: Dictionary) -> void:
	_manual = true
	_glyph = {"kind": str(g.get("kind", "key")), "text": str(g.get("text", "")),
			"shape": str(g.get("shape", "")), "shapes_pad": bool(g.get("shapes_pad", false))}
	_refresh()


func get_glyph() -> Dictionary:
	return _glyph


func _refresh() -> void:
	if not _manual and action != &"":
		var mgr := InputHub.manager()
		if mgr != null:
			_glyph = mgr.glyph(action, fixed_device)
		else:
			_glyph = {"kind": "key", "text": InputHub.label(action), "shape": "", "shapes_pad": false}
	var font := get_theme_default_font()
	var h := glyph_height
	_glyph_w = glyph_width(_glyph, h, font)
	var w := _glyph_w
	if not caption.is_empty():
		w += 8.0 + font.get_string_size(caption, HORIZONTAL_ALIGNMENT_LEFT, -1, int(h * 0.56)).x
	custom_minimum_size = Vector2(ceilf(w), h)
	queue_redraw()


func _draw() -> void:
	var font := get_theme_default_font()
	var h := glyph_height
	draw_glyph(self, Rect2(0.0, (size.y - h) * 0.5, _glyph_w, h), _glyph, font)
	if not caption.is_empty():
		var fs := int(h * 0.56)
		var at := Vector2(_glyph_w + 8.0, size.y * 0.5 + fs * 0.36)
		# Outlined: the prompts sit over sky, road and menus alike.
		draw_string_outline(font, at, caption, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, 5, Color(0.0, 0.0, 0.0, 0.85))
		draw_string(font, at, caption, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, COL_CAPTION)


static func glyph_width(g: Dictionary, h: float, font: Font) -> float:
	var text := str(g.get("text", ""))
	match str(g.get("kind", "none")):
		"mouse":
			return h * 0.72
		"pad":
			var shape := str(g.get("shape", ""))
			if shape.begins_with("face_") or shape.begins_with("stick") or shape.begins_with("dpad"):
				return h
			return maxf(h * 1.25, font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, int(h * 0.5)).x + h * 0.6)
	return maxf(h, font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, int(h * 0.5)).x + h * 0.6)


## Draws glyph `g` (InputDeviceManager.glyph()) into `rect` on `canvas`.
static func draw_glyph(canvas: CanvasItem, rect: Rect2, g: Dictionary, font: Font) -> void:
	var h := rect.size.y
	var c := rect.get_center()
	var text := str(g.get("text", ""))
	var shape := str(g.get("shape", ""))
	match str(g.get("kind", "none")):
		"mouse":
			_draw_mouse(canvas, rect, shape)
		"pad":
			if shape.begins_with("face_"):
				canvas.draw_circle(c, h * 0.48, COL_BODY)
				canvas.draw_arc(c, h * 0.48, 0.0, TAU, 28, COL_EDGE, 1.6, true)
				if bool(g.get("shapes_pad", false)):
					_draw_face_shape(canvas, c, h * 0.24, shape)
				else:
					_text(canvas, font, rect, text, int(h * 0.56), COL_FACE)
			elif shape.begins_with("stick"):
				canvas.draw_circle(c, h * 0.46, COL_BODY)
				canvas.draw_arc(c, h * 0.46, 0.0, TAU, 28, COL_EDGE, 1.6, true)
				canvas.draw_circle(c, h * 0.26, COL_EDGE)
				var dir := _dir(shape)
				if dir != Vector2.ZERO:
					_arrow(canvas, c + dir * h * 0.05, dir, h * 0.3, COL_ACCENT)
				else:
					_text(canvas, font, rect, text, int(h * 0.34), COL_BODY)
			elif shape.begins_with("dpad"):
				var arm := h * 0.30
				canvas.draw_rect(Rect2(c - Vector2(arm * 0.5, h * 0.46), Vector2(arm, h * 0.92)), COL_BODY)
				canvas.draw_rect(Rect2(c - Vector2(h * 0.46, arm * 0.5), Vector2(h * 0.92, arm)), COL_BODY)
				var d := _dir(shape)
				canvas.draw_rect(Rect2(c + d * h * 0.30 - Vector2(arm, arm) * 0.5, Vector2(arm, arm)), COL_ACCENT)
			else:
				# Bumpers and triggers: a pill; triggers taller on the outer side.
				var box := StyleBoxFlat.new()
				box.bg_color = COL_BODY
				box.border_color = COL_EDGE
				box.set_border_width_all(2)
				var r := int(h * 0.32)
				box.set_corner_radius_all(r)
				if shape.begins_with("trigger"):
					box.corner_radius_bottom_left = int(h * 0.12)
					box.corner_radius_bottom_right = int(h * 0.12)
				canvas.draw_style_box(box, rect.grow_individual(0.0, -h * 0.08, 0.0, -h * 0.08))
				_text(canvas, font, rect, text, int(h * 0.48), COL_FACE)
		"none":
			_text(canvas, font, rect, text, int(h * 0.5), COL_EDGE)
		_:
			var cap := StyleBoxFlat.new()
			cap.bg_color = COL_BODY
			cap.border_color = COL_EDGE
			cap.set_border_width_all(2)
			cap.border_width_bottom = 4
			cap.set_corner_radius_all(int(h * 0.18))
			canvas.draw_style_box(cap, rect)
			_text(canvas, font, Rect2(rect.position, rect.size - Vector2(0.0, 2.0)), text, int(h * 0.5), COL_FACE)


static func _text(canvas: CanvasItem, font: Font, rect: Rect2, text: String, fs: int, col: Color) -> void:
	var w := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs).x
	canvas.draw_string(font, Vector2(rect.position.x + (rect.size.x - w) * 0.5, rect.get_center().y + fs * 0.36),
			text, HORIZONTAL_ALIGNMENT_LEFT, -1, fs, col)


static func _dir(shape: String) -> Vector2:
	if shape.ends_with("_up"):
		return Vector2.UP
	if shape.ends_with("_down"):
		return Vector2.DOWN
	if shape.ends_with("_left"):
		return Vector2.LEFT
	if shape.ends_with("_right"):
		return Vector2.RIGHT
	return Vector2.ZERO


static func _arrow(canvas: CanvasItem, at: Vector2, dir: Vector2, length: float, col: Color) -> void:
	var side := Vector2(-dir.y, dir.x)
	canvas.draw_colored_polygon(PackedVector2Array([
		at + dir * length * 0.6, at - dir * length * 0.3 + side * length * 0.45, at - dir * length * 0.3 - side * length * 0.45]), col)


static func _draw_face_shape(canvas: CanvasItem, c: Vector2, r: float, shape: String) -> void:
	match shape:
		"face_down":      # cross
			canvas.draw_line(c + Vector2(-r, -r), c + Vector2(r, r), COL_FACE, 2.5, true)
			canvas.draw_line(c + Vector2(-r, r), c + Vector2(r, -r), COL_FACE, 2.5, true)
		"face_right":     # circle
			canvas.draw_arc(c, r * 1.1, 0.0, TAU, 24, COL_FACE, 2.5, true)
		"face_left":      # square
			canvas.draw_rect(Rect2(c - Vector2(r, r), Vector2(r, r) * 2.0), COL_FACE, false, 2.5)
		_:                # triangle
			var pts := PackedVector2Array([c + Vector2(0.0, -r * 1.2), c + Vector2(r * 1.15, r * 0.85), c + Vector2(-r * 1.15, r * 0.85), c + Vector2(0.0, -r * 1.2)])
			canvas.draw_polyline(pts, COL_FACE, 2.5, true)


static func _draw_mouse(canvas: CanvasItem, rect: Rect2, which: String) -> void:
	var body := StyleBoxFlat.new()
	body.bg_color = COL_BODY
	body.border_color = COL_EDGE
	body.set_border_width_all(2)
	body.set_corner_radius_all(int(rect.size.x * 0.48))
	canvas.draw_style_box(body, rect)
	var w := rect.size.x
	var top := rect.position + Vector2(0.0, 2.0)
	var half_h := rect.size.y * 0.42
	var lit := StyleBoxFlat.new()
	lit.bg_color = COL_ACCENT
	match which:
		"left":
			lit.corner_radius_top_left = int(w * 0.46)
			canvas.draw_style_box(lit, Rect2(top + Vector2(2.0, 0.0), Vector2(w * 0.5 - 3.0, half_h)))
		"right":
			lit.corner_radius_top_right = int(w * 0.46)
			canvas.draw_style_box(lit, Rect2(top + Vector2(w * 0.5 + 1.0, 0.0), Vector2(w * 0.5 - 3.0, half_h)))
		"middle":
			lit.set_corner_radius_all(int(w * 0.1))
			canvas.draw_style_box(lit, Rect2(top + Vector2(w * 0.5 - w * 0.11, half_h * 0.2), Vector2(w * 0.22, half_h * 0.6)))
		_:
			lit.set_corner_radius_all(2)
			canvas.draw_style_box(lit, Rect2(rect.position + Vector2(0.0, rect.size.y * 0.5), Vector2(4.0, rect.size.y * 0.22)))
	canvas.draw_line(rect.position + Vector2(2.0, 2.0 + half_h), rect.position + Vector2(w - 2.0, 2.0 + half_h), COL_EDGE, 1.5)
	if which != "middle":
		canvas.draw_line(top + Vector2(w * 0.5, 0.0), top + Vector2(w * 0.5, half_h), COL_EDGE, 1.5)

class_name InputPromptBar
extends HBoxContainer
## A row of "button + what it does" prompts for the HUD. The buttons are
## InputGlyphs, so the row redraws itself for keyboard + mouse or the
## controller in use the moment the player switches.
##
##   bar.set_prompts([[&"rear_brake", "Rear brake"], [&"camera_cycle", "Camera"]])
## An entry may also be [{kind = "key", text = "Scroll"}, "FOV"] for inputs
## that are not InputMap actions.

@export var glyph_height := 30.0


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_theme_constant_override(&"separation", 22)


func set_prompts(prompts: Array) -> void:
	for child in get_children():
		remove_child(child)
		child.queue_free()
	for p: Array in prompts:
		var g := InputGlyph.new()
		g.glyph_height = glyph_height
		if p[0] is Dictionary:
			g.set_glyph(p[0])
		else:
			g.action = p[0]
		g.caption = str(p[1])
		add_child(g)


## The glyph nodes, in order (tests).
func glyphs() -> Array[InputGlyph]:
	var list: Array[InputGlyph] = []
	for child in get_children():
		if child is InputGlyph:
			list.append(child)
	return list

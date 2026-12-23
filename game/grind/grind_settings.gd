class_name GrindSettings
extends RefCounted
## Player settings of the grind system, saved with the other settings
## (SaveGame section "settings", user://save.json).
##
##   rail_highlight  "auto" | "on" | "off"   the Arcade rail highlight: a soft
##                   glow on grindable rails within 25 m. "auto" (default) =
##                   on in Arcade handling, off in Realistic.

const SAVE_SECTION := "settings"
const KEY_HIGHLIGHT := "rail_highlight"
const AUTO := "auto"
const ON := "on"
const OFF := "off"
const CHOICES: PackedStringArray = ["auto", "on", "off"]

static var _highlight := ""


static func _save() -> Node:
	var loop := Engine.get_main_loop() as SceneTree
	return loop.root.get_node_or_null(^"SaveGame") if loop != null else null


static func rail_highlight() -> String:
	if _highlight.is_empty():
		_highlight = AUTO
		var save := _save()
		if save != null and save.has_method(&"get_section"):
			var v := str((save.call(&"get_section", SAVE_SECTION) as Dictionary).get(KEY_HIGHLIGHT, AUTO))
			if CHOICES.has(v):
				_highlight = v
	return _highlight


static func set_rail_highlight(value: String) -> void:
	if not CHOICES.has(value):
		return
	_highlight = value
	var save := _save()
	if save != null and save.has_method(&"get_section"):
		var section: Dictionary = save.call(&"get_section", SAVE_SECTION)
		if str(section.get(KEY_HIGHLIGHT, AUTO)) != value:
			section[KEY_HIGHLIGHT] = value
			save.call(&"mark_dirty")
			if save.has_method(&"save_if_dirty"):
				save.call(&"save_if_dirty")


## auto -> on -> off -> auto
static func cycle_rail_highlight() -> String:
	set_rail_highlight(CHOICES[(CHOICES.find(rail_highlight()) + 1) % CHOICES.size()])
	return _highlight


## Whether the highlight shows for handling mode `mode` (HandlingMode int).
static func highlight_enabled(mode: int) -> bool:
	match rail_highlight():
		ON:
			return true
		OFF:
			return false
	return mode == 1


## Tests: forget the cached value.
static func reload() -> void:
	_highlight = ""

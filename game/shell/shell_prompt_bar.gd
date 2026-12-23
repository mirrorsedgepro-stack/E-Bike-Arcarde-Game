class_name ShellPromptBar
extends InputPromptBar
## The prompt row at the bottom of a shell screen. Entries are
## [nav id, caption] with ShellTheme.nav_glyph ids ("accept", "back", "move",
## "change", "tab"), or [glyph dictionary, caption], or [action, caption]; the
## row is redrawn when the player switches between keyboard and controller.

var entries: Array = []


func _ready() -> void:
	super._ready()
	alignment = BoxContainer.ALIGNMENT_CENTER
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.connect(&"device_changed", _on_device_changed)
	_fill()


func set_entries(list: Array) -> void:
	entries = list
	if is_inside_tree():
		_fill()


func _on_device_changed(_device: int) -> void:
	_fill()


func _fill() -> void:
	var list: Array = []
	for e: Array in entries:
		list.append([ShellTheme.nav_glyph(str(e[0])), e[1]] if e[0] is String else e)
	set_prompts(list)

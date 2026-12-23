extends Node
## Autoload `SaveGame`: one JSON file, split into named sections so each
## system (wallet, garage, stats, settings) owns its own Dictionary.
## Sections must contain JSON-compatible values only.

signal loaded

const DEFAULT_PATH := "user://save.json"

var path: String = DEFAULT_PATH
## Headless runs (tests, dedicated server) keep the save in memory only, so
## they can never touch the player's file. use_path() turns persistence on.
var persist := true
var _data: Dictionary = {}
var _dirty := false


func _ready() -> void:
	persist = DisplayServer.get_name() != "headless"
	load_file()


func get_section(section: String) -> Dictionary:
	if not _data.has(section):
		_data[section] = {}
	return _data[section]


func set_section(section: String, value: Dictionary) -> void:
	_data[section] = value
	_dirty = true


func mark_dirty() -> void:
	_dirty = true


func load_file() -> void:
	_data = {}
	if persist and FileAccess.file_exists(path):
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		if parsed is Dictionary:
			_data = parsed
	_dirty = false
	loaded.emit()


func save_file() -> bool:
	if not persist:
		_dirty = false
		return true
	# Write to a temp file first so a crash mid-write cannot corrupt the save.
	var tmp := path + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(_data, "\t"))
	f.close()
	if DirAccess.rename_absolute(tmp, path) != OK:
		return false
	_dirty = false
	return true


func save_if_dirty() -> void:
	if _dirty:
		save_file()


## Tests: point at a scratch file and start empty.
func use_path(new_path: String, wipe: bool = true) -> void:
	path = new_path
	persist = true
	if wipe and FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	load_file()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST or what == NOTIFICATION_PREDELETE:
		save_if_dirty()

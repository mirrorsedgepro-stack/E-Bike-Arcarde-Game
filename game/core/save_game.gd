extends Node
## Autoload `SaveGame`: the player's progress, one JSON file per SAVE SLOT,
## split into named sections so each system (wallet, garage, stats, settings)
## owns its own Dictionary. Sections must contain JSON-compatible values only.
##
##   user://saves/slot_1.json .. slot_3.json   one rider each
##   user://saves/slot_N.json.bak              the previous good copy of a slot
##   user://saves/index.json                   active slot, migration marker
##   user://saves/global.json                  machine settings shared by all slots
##   user://saves/backup/                      legacy save copy, deleted slots, corrupt files
##
## The systems keep calling get_section() / mark_dirty() / save_if_dirty()
## exactly as before: they always talk to the ACTIVE slot, and `loaded` fires
## whenever its content was (re)read - at start and on select_slot().
##
## Migration: the game used to keep a single user://save.json. On the first
## start with slots it is copied to backup/ and then into slot 1; the original
## file is never modified or deleted (docs/SHELL.md, "Save slots").
## Corruption: an unreadable slot file is copied to backup/ and the slot's
## .bak is used instead; without one the slot starts empty.
##
## Headless runs (tests, dedicated server) keep everything in memory, so they
## can never touch the player's files. use_path() (one scratch file, no slots)
## and use_slots() (a scratch folder) turn persistence on for tests;
## `-- --save-dir=<dir>` does the same from the command line.

signal loaded
signal slot_changed(slot: int)

const DEFAULT_PATH := "user://save.json"      ## the pre-slots single save
const SAVES_DIR := "user://saves"
const SLOT_COUNT := 3
const META_SECTION := "meta"
const INDEX_VERSION := 1

var path: String = DEFAULT_PATH
var persist := true
## Active slot 1..SLOT_COUNT; 0 = single-file mode (use_path).
var slot := 0
var saves_dir := SAVES_DIR
var legacy_path := DEFAULT_PATH
## What load_file() found: "ok" | "missing" | "restored" (from .bak) | "corrupt" (started empty).
var load_status := "missing"
## What the last migrate_legacy() did: "" | "none" | "migrated" | "corrupt_legacy" | "kept_slot".
var migration_status := ""

var _data: Dictionary = {}
var _dirty := false
var _disk_ok := false
var _global: Dictionary = {}
var _global_dirty := false
var _index: Dictionary = {}


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	persist = DisplayServer.get_name() != "headless"
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--save-dir="):
			var dir := arg.substr(11)
			use_slots(dir, dir.path_join("save.json"))
			return
	if persist:
		_open_slots()
	else:
		slot = 1
		path = slot_path(1)
		load_file()


# ------------------------------------------------------------ sections -----

func get_section(section: String) -> Dictionary:
	if not (_data.get(section) is Dictionary):
		_data[section] = {}
	return _data[section]


func set_section(section: String, value: Dictionary) -> void:
	_data[section] = value
	_dirty = true


func mark_dirty() -> void:
	_dirty = true


## Machine-wide settings (graphics, audio, HUD, first-run flag): the same for
## every slot. mark_global_dirty() + save_global() after changing one.
func get_global(section: String) -> Dictionary:
	if not (_global.get(section) is Dictionary):
		_global[section] = {}
	return _global[section]


func mark_global_dirty() -> void:
	_global_dirty = true


func save_global() -> bool:
	if not _global_dirty:
		return true
	_global_dirty = false
	if not persist or slot == 0:
		return true
	return _write_json(global_path(), _global)


# ------------------------------------------------------------- one file ----

func load_file() -> void:
	_data = {}
	load_status = "missing"
	_disk_ok = false
	if persist and FileAccess.file_exists(path):
		var parsed: Variant = _read_json(path)
		if parsed is Dictionary:
			_data = parsed
			load_status = "ok"
			_disk_ok = true
		else:
			# Never lose the bytes: keep a copy before anything can overwrite them.
			_backup_copy(path, "corrupt_" + path.get_file().get_basename())
			var bak: Variant = _read_json(path + ".bak") if FileAccess.file_exists(path + ".bak") else null
			if bak is Dictionary:
				_data = bak
				load_status = "restored"
				push_warning("SaveGame: %s is not readable; restored the previous copy (.bak)" % path)
			else:
				load_status = "corrupt"
				push_warning("SaveGame: %s is not readable and has no backup; starting empty (a copy is in %s)" % [path, backup_dir()])
	_dirty = load_status == "restored"
	loaded.emit()


func save_file() -> bool:
	if not persist:
		_dirty = false
		return true
	if slot > 0:
		get_section(META_SECTION)["last_played"] = int(Time.get_unix_time_from_system())
	# Write to a temp file first so a crash mid-write cannot corrupt the save.
	var tmp := path + ".tmp"
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(_data, "\t"))
	f.close()
	# The file being replaced becomes the .bak - only when it was readable.
	if slot > 0 and _disk_ok and FileAccess.file_exists(path):
		DirAccess.copy_absolute(path, path + ".bak")
	if DirAccess.rename_absolute(tmp, path) != OK:
		return false
	_dirty = false
	_disk_ok = true
	if load_status != "ok":
		load_status = "ok"
	return true


func save_if_dirty() -> void:
	if _dirty:
		save_file()
	if _global_dirty:
		save_global()


## Tests: point at a scratch file and start empty. Single-file mode, no slots.
func use_path(new_path: String, wipe: bool = true) -> void:
	slot = 0
	path = new_path
	persist = true
	_global = {}
	_global_dirty = false
	if wipe and FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	load_file()


# ---------------------------------------------------------------- slots ----

## Tests / --save-dir: keep the slots in `dir` (created) and look for the
## legacy single save at `legacy` ("" = none). Persistence is turned on.
func use_slots(dir: String, legacy: String = "") -> void:
	saves_dir = dir
	legacy_path = legacy
	persist = true
	_open_slots()


func slot_path(n: int) -> String:
	return saves_dir.path_join("slot_%d.json" % n)


func global_path() -> String:
	return saves_dir.path_join("global.json")


func index_path() -> String:
	return saves_dir.path_join("index.json")


func backup_dir() -> String:
	return saves_dir.path_join("backup")


func slot_exists(n: int) -> bool:
	if n == slot and _has_progress(_data):
		return true
	return persist and FileAccess.file_exists(slot_path(n))


## True when any slot holds a save (Continue is offered).
func any_slot_exists() -> bool:
	for n: int in range(1, SLOT_COUNT + 1):
		if slot_exists(n):
			return true
	return false


## Makes slot `n` the active one: saves the current slot, reads the new one
## (empty when it does not exist yet) and emits `loaded`.
func select_slot(n: int) -> bool:
	if n < 1 or n > SLOT_COUNT:
		return false
	if n == slot:
		return true
	save_if_dirty()
	slot = n
	path = slot_path(n)
	_index["active"] = n
	_write_index()
	load_file()
	slot_changed.emit(slot)
	return true


## Empties slot `n`. Its file is MOVED to backup/, never destroyed.
func delete_slot(n: int) -> bool:
	if n < 1 or n > SLOT_COUNT:
		return false
	if persist:
		for suffix: String in ["", ".bak"]:
			var p := slot_path(n) + suffix
			if FileAccess.file_exists(p):
				if _backup_copy(p, "deleted_slot_%d%s" % [n, suffix.replace(".", "_")]).is_empty():
					return false
				DirAccess.remove_absolute(p)
	if n == slot:
		load_file()
	return true


## What the slot picker shows, read without switching slots:
## { slot, exists, status ("ok" | "empty" | "corrupt"), level, cash, bikes,
##   play_time_s, last_played (unix s, 0 = never), last_map, handling, active }
func slot_summary(n: int) -> Dictionary:
	var out := {"slot": n, "exists": false, "status": "empty", "level": 1, "cash": 0, "bikes": 0,
			"play_time_s": 0, "last_played": 0, "last_map": "", "handling": "", "active": n == slot}
	var data: Variant = null
	if n == slot:
		data = _data
		if not _has_progress(_data) and not (persist and FileAccess.file_exists(slot_path(n))):
			return out
	elif persist and FileAccess.file_exists(slot_path(n)):
		data = _read_json(slot_path(n))
		if not (data is Dictionary):
			data = _read_json(slot_path(n) + ".bak") if FileAccess.file_exists(slot_path(n) + ".bak") else null
			if not (data is Dictionary):
				out.exists = true
				out.status = "corrupt"
				return out
	if not (data is Dictionary):
		return out
	return summarise(data as Dictionary, out)


## Fills a summary from a save's content (pure; tests call it directly).
static func summarise(data: Dictionary, out: Dictionary = {}) -> Dictionary:
	out["exists"] = true
	out["status"] = "ok"
	var wallet: Dictionary = _dict(data.get("wallet"))
	out["cash"] = int(wallet.get("cash", 500))
	var garage: Dictionary = _dict(data.get("garage"))
	out["bikes"] = maxi(_dict(garage.get("bikes")).size(), 1)
	out["level"] = level_for_xp(int(_dict(data.get("progression")).get("xp", 0)))
	var meta: Dictionary = _dict(data.get(META_SECTION))
	out["play_time_s"] = int(meta.get("play_time_s", 0))
	out["last_played"] = int(meta.get("last_played", 0))
	out["last_map"] = str(meta.get("last_map", ""))
	out["handling"] = str(_dict(data.get("settings")).get("handling", ""))
	return out


## Rider level for a saved XP total (RiderProgression's own curve).
static func level_for_xp(xp: int) -> int:
	var p := RiderProgression.new()
	p.from_dict({"version": RiderProgression.SAVE_VERSION, "xp": xp})
	return p.level


## Adds ride time to the active slot (seconds; kept in section "meta").
func add_play_time(seconds: float) -> void:
	if seconds <= 0.0:
		return
	var meta := get_section(META_SECTION)
	meta["play_time_s"] = float(meta.get("play_time_s", 0.0)) + seconds
	_dirty = true


## Remembers what Continue starts ("" env = the map's default).
func set_last_map(map_id: String, env: String = "") -> void:
	var meta := get_section(META_SECTION)
	if str(meta.get("last_map", "")) == map_id and str(meta.get("last_env", "")) == env:
		return
	meta["last_map"] = map_id
	meta["last_env"] = env
	_dirty = true


func last_map() -> String:
	return str(get_section(META_SECTION).get("last_map", ""))


func last_env() -> String:
	return str(get_section(META_SECTION).get("last_env", ""))


# ------------------------------------------------------------ migration ----

## Copies the legacy single save into slot 1 (after a backup copy). Runs once;
## the legacy file itself is left where it is. Returns migration_status.
func migrate_legacy() -> String:
	if bool(_index.get("legacy_migrated", false)):
		migration_status = "none"
		return migration_status
	if legacy_path.is_empty() or not FileAccess.file_exists(legacy_path):
		migration_status = "none"
		return migration_status              # nothing to do yet: stay unmarked, a later start may find one
	var backup := _backup_copy(legacy_path, "legacy_save")
	if backup.is_empty():
		push_error("SaveGame: could not back up %s; the old save is left alone and not migrated" % legacy_path)
		migration_status = "none"
		return migration_status
	if FileAccess.file_exists(slot_path(1)):
		migration_status = "kept_slot"       # slot 1 is already in use: the backup is all we do
	elif _read_json(legacy_path) is Dictionary:
		DirAccess.copy_absolute(legacy_path, slot_path(1))
		migration_status = "migrated" if FileAccess.file_exists(slot_path(1)) else "none"
		if migration_status == "none":
			return migration_status
	else:
		migration_status = "corrupt_legacy"  # unreadable: kept in backup/, slot 1 starts empty
		push_warning("SaveGame: %s is not readable; it was copied to %s and slot 1 starts empty" % [legacy_path, backup])
	_index["legacy_migrated"] = true
	_index["legacy_backup"] = backup
	_index["legacy_status"] = migration_status
	_write_index()
	return migration_status


func _open_slots() -> void:
	DirAccess.make_dir_recursive_absolute(saves_dir)
	var idx: Variant = _read_json(index_path()) if FileAccess.file_exists(index_path()) else null
	_index = idx if idx is Dictionary else {}
	_index["version"] = INDEX_VERSION
	migrate_legacy()
	var g: Variant = _read_json(global_path()) if FileAccess.file_exists(global_path()) else null
	_global = g if g is Dictionary else {}
	_global_dirty = false
	slot = clampi(int(_index.get("active", 1)), 1, SLOT_COUNT)
	path = slot_path(slot)
	load_file()


func _write_index() -> void:
	if persist and slot >= 0 and not saves_dir.is_empty():
		_write_json(index_path(), _index)


# -------------------------------------------------------------- helpers ----

static func _dict(v: Variant) -> Dictionary:
	return v if v is Dictionary else {}


## An in-memory save counts as "in use" once a ride was started on it (the
## systems write their defaults into a fresh slot long before that).
static func _has_progress(data: Dictionary) -> bool:
	return not _dict(data.get(META_SECTION)).is_empty()


static func _read_json(p: String) -> Variant:
	var text := FileAccess.get_file_as_string(p)
	if text.is_empty():
		return null
	var json := JSON.new()
	if json.parse(text) != OK:
		return null
	return json.data


static func _write_json(p: String, data: Dictionary) -> bool:
	DirAccess.make_dir_recursive_absolute(p.get_base_dir())
	var tmp := p + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(data, "\t"))
	f.close()
	return DirAccess.rename_absolute(tmp, p) == OK


## Copies `p` into backup/ under a unique name; returns the copy's path, ""
## when the copy failed or is not byte-identical in size.
func _backup_copy(p: String, label: String) -> String:
	DirAccess.make_dir_recursive_absolute(backup_dir())
	var stamp := Time.get_datetime_string_from_system().replace(":", "").replace("-", "").replace("T", "_")
	var dest := backup_dir().path_join("%s_%s.json" % [label, stamp])
	var n := 1
	while FileAccess.file_exists(dest):
		n += 1
		dest = backup_dir().path_join("%s_%s_%d.json" % [label, stamp, n])
	if DirAccess.copy_absolute(p, dest) != OK:
		return ""
	var a := FileAccess.open(p, FileAccess.READ)
	var b := FileAccess.open(dest, FileAccess.READ)
	if a == null or b == null or a.get_length() != b.get_length():
		return ""
	return dest


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST or what == NOTIFICATION_PREDELETE:
		save_if_dirty()

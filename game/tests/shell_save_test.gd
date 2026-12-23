extends SceneTree
## Save slots: migration of the single legacy save, backups, corruption
## fallback, slot switching, summaries, deletion, the global store.
##
##   godot --headless --path game -s res://tests/shell_save_test.gd
##
## Works in scratch folders under user://shell_save_test/; never touches the
## player's saves.

const BASE := "user://shell_save_test"

var _failures: PackedStringArray = []
var _checks := 0
var _save: Node


func _initialize() -> void:
	_run.call_deferred()


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if OS.get_cmdline_user_args().has("--verbose-checks"):
		print("%s %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		_failures.append(what)


func _wipe(dir: String) -> void:
	var d := DirAccess.open(dir)
	if d == null:
		return
	for f: String in d.get_files():
		d.remove(f)
	for sub: String in d.get_directories():
		_wipe(dir.path_join(sub))
		d.remove(sub)


func _fresh(name: String) -> String:
	var dir := BASE.path_join(name)
	_wipe(dir)
	DirAccess.make_dir_recursive_absolute(dir)
	return dir


func _write(path: String, text: String) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(text)
	f.close()


func _backups(dir: String, prefix: String) -> PackedStringArray:
	var out := PackedStringArray()
	var d := DirAccess.open(dir.path_join("backup"))
	if d != null:
		for f: String in d.get_files():
			if f.begins_with(prefix):
				out.append(f)
	return out


func _legacy_text() -> String:
	return JSON.stringify({
		"wallet": {"cash": 12345, "lifetime_earned": 20000},
		"garage": {"version": 1, "active": "yakka_1000", "bikes": {"starter": {"parts": [], "loadout": {}}, "yakka_1000": {"parts": [], "loadout": {}}}},
		"progression": {"version": 1, "xp": 5000, "mastery": {}, "flagship_xp": 0, "titles": [], "active_title": ""},
		"settings": {"handling": "arcade", "rail_highlight": "on"},
		"scores": {"tokyo": 18400},
	}, "\t")


func _run() -> void:
	_save = root.get_node(^"/root/SaveGame")
	_test_migration()
	_test_migration_edge_cases()
	_test_slots()
	_test_corruption()
	_test_global()
	_test_single_file_mode()
	_wipe(BASE)
	if _failures.is_empty():
		print("SHELL SAVE TEST: PASS (%d checks)" % _checks)
	else:
		for f: String in _failures:
			print("FAIL: " + f)
		print("SHELL SAVE TEST: FAIL (%d of %d)" % [_failures.size(), _checks])
	quit(0 if _failures.is_empty() else 1)


func _test_migration() -> void:
	var dir := _fresh("migrate")
	var legacy := dir.path_join("save.json")
	var text := _legacy_text()
	_write(legacy, text)
	_save.use_slots(dir.path_join("saves"), legacy)
	_check(_save.migration_status == "migrated", "legacy save migrated (%s)" % _save.migration_status)
	_check(_save.slot == 1, "slot 1 is active after migration (%d)" % _save.slot)
	_check(FileAccess.get_file_as_string(legacy) == text, "the legacy file is untouched")
	var backups := _backups(dir.path_join("saves"), "legacy_save")
	_check(backups.size() == 1, "one backup of the legacy save (%s)" % [backups])
	if backups.size() == 1:
		_check(FileAccess.get_file_as_string(dir.path_join("saves/backup").path_join(backups[0])) == text, "the backup is byte-identical")
	_check(FileAccess.get_file_as_string(_save.slot_path(1)) == text, "slot 1 holds the legacy content")
	_check(int(_save.get_section("wallet").get("cash", 0)) == 12345, "wallet section readable through slot 1")
	_check(str(_save.get_section("settings").get("handling", "")) == "arcade", "settings came across")
	var wallet := root.get_node(^"/root/Wallet")
	_check(int(wallet.cash) == 12345, "the Wallet autoload reloaded from slot 1 (%d)" % int(wallet.cash))
	var s: Dictionary = _save.slot_summary(1)
	_check(str(s.status) == "ok" and int(s.cash) == 12345 and int(s.bikes) == 2 and int(s.level) > 1 and str(s.handling) == "arcade",
			"slot 1 summary: %s" % [s])
	_check(str(_save.slot_summary(2).status) == "empty" and str(_save.slot_summary(3).status) == "empty", "slots 2 and 3 are empty")
	# A second start must not migrate (or back up) again, even after slot 1 moved on.
	_save.get_section("wallet")["cash"] = 999
	_save.mark_dirty()
	_save.save_if_dirty()
	_save.use_slots(dir.path_join("saves"), legacy)
	_check(_save.migration_status == "none", "second start does not migrate again (%s)" % _save.migration_status)
	_check(int(_save.get_section("wallet").get("cash", 0)) == 999, "slot 1 keeps its own progress after a restart")
	_check(_backups(dir.path_join("saves"), "legacy_save").size() == 1, "still exactly one legacy backup")
	_check(FileAccess.get_file_as_string(legacy) == text, "the legacy file is still untouched")


func _test_migration_edge_cases() -> void:
	# No legacy save at all.
	var dir := _fresh("no_legacy")
	_save.use_slots(dir.path_join("saves"), dir.path_join("save.json"))
	_check(_save.migration_status == "none" and _save.load_status == "missing", "no legacy save: nothing migrated, slot 1 empty")
	_check(not _save.any_slot_exists(), "no slot in use on a fresh machine")
	# ...and one that appears later (an older build wrote it) is still picked up.
	_write(dir.path_join("save.json"), _legacy_text())
	_save.use_slots(dir.path_join("saves"), dir.path_join("save.json"))
	_check(_save.migration_status == "migrated", "a legacy save found on a later start is migrated (%s)" % _save.migration_status)

	# Unreadable legacy save: backed up, slot 1 empty, original untouched.
	dir = _fresh("corrupt_legacy")
	_write(dir.path_join("save.json"), "{ \"wallet\": { \"cash\": 77 ")
	_save.use_slots(dir.path_join("saves"), dir.path_join("save.json"))
	_check(_save.migration_status == "corrupt_legacy", "corrupt legacy save reported (%s)" % _save.migration_status)
	_check(_backups(dir.path_join("saves"), "legacy_save").size() == 1, "corrupt legacy save is backed up all the same")
	_check(FileAccess.get_file_as_string(dir.path_join("save.json")).begins_with("{ \"wallet\""), "corrupt legacy file left in place")
	_check(_save.get_section("wallet").is_empty(), "slot 1 starts empty after a corrupt legacy save")

	# Slot 1 already exists: the legacy save is backed up but does not replace it.
	dir = _fresh("kept_slot")
	DirAccess.make_dir_recursive_absolute(dir.path_join("saves"))
	_write(dir.path_join("saves/slot_1.json"), JSON.stringify({"wallet": {"cash": 4242}}))
	_write(dir.path_join("save.json"), _legacy_text())
	_save.use_slots(dir.path_join("saves"), dir.path_join("save.json"))
	_check(_save.migration_status == "kept_slot", "existing slot 1 is kept (%s)" % _save.migration_status)
	_check(int(_save.get_section("wallet").get("cash", 0)) == 4242, "slot 1 content was not overwritten")
	_check(_backups(dir.path_join("saves"), "legacy_save").size() == 1, "the legacy save was still backed up")


func _test_slots() -> void:
	var dir := _fresh("slots")
	_save.use_slots(dir.path_join("saves"), "")
	var loads := [0]
	var on_loaded := func() -> void: loads[0] += 1
	_save.loaded.connect(on_loaded)
	_save.get_section("wallet")["cash"] = 100
	_save.set_last_map("tokyo", "night")
	_save.add_play_time(125.0)
	_save.mark_dirty()
	_check(_save.select_slot(2), "select slot 2")
	_check(loads[0] == 1, "`loaded` fired on the switch (%d)" % loads[0])
	_check(_save.get_section("wallet").is_empty(), "slot 2 starts empty")
	_check(FileAccess.file_exists(_save.slot_path(1)), "slot 1 was saved before switching")
	_save.get_section("wallet")["cash"] = 200
	_save.set_last_map("oran_park")
	_save.mark_dirty()
	_save.save_if_dirty()
	var s1: Dictionary = _save.slot_summary(1)
	var s2: Dictionary = _save.slot_summary(2)
	_check(int(s1.cash) == 100 and str(s1.last_map) == "tokyo" and int(s1.play_time_s) == 125 and not bool(s1.active), "slot 1 summary read from disk: %s" % [s1])
	_check(int(s2.cash) == 200 and str(s2.last_map) == "oran_park" and bool(s2.active), "slot 2 summary (active): %s" % [s2])
	_check(int(s1.last_played) > 0, "last_played stamped on save")
	_check(not _save.select_slot(0) and not _save.select_slot(4), "slots outside 1..3 are refused")
	# Restart: the active slot is remembered.
	_save.use_slots(dir.path_join("saves"), "")
	_check(_save.slot == 2 and int(_save.get_section("wallet").get("cash", 0)) == 200, "active slot survives a restart (slot %d)" % _save.slot)
	_check(_save.select_slot(1) and int(_save.get_section("wallet").get("cash", 0)) == 100, "back to slot 1")
	_check(_save.last_map() == "tokyo" and _save.last_env() == "night", "last map / env of slot 1")
	# Delete moves the file to backup/.
	_check(_save.delete_slot(2), "delete slot 2")
	_check(not FileAccess.file_exists(_save.slot_path(2)) and _backups(dir.path_join("saves"), "deleted_slot_2").size() >= 1, "deleted slot is in backup/")
	_check(str(_save.slot_summary(2).status) == "empty", "slot 2 is empty again")
	_check(_save.delete_slot(1) and _save.get_section("wallet").is_empty(), "deleting the active slot empties it in memory")
	_save.loaded.disconnect(on_loaded)
	_check(ShellTheme.play_time_text(125) == "2 min" and ShellTheme.play_time_text(3900) == "1 h 05 min" and ShellTheme.money(1234567) == "$1,234,567", "summary formatting")
	_check(SlotPicker.summary_text(s1).contains("Cash $100") and SlotPicker.summary_text({"status": "empty"}).begins_with("Empty"), "slot card text")


func _test_corruption() -> void:
	var dir := _fresh("corrupt")
	_save.use_slots(dir.path_join("saves"), "")
	_save.get_section("wallet")["cash"] = 111
	_save.mark_dirty()
	_save.save_file()                              # first version on disk
	_save.get_section("wallet")["cash"] = 222
	_save.mark_dirty()
	_save.save_file()                              # second version; .bak = first
	_check(FileAccess.file_exists(_save.slot_path(1) + ".bak"), "a .bak of the previous version exists")
	var garbage := "\u0000\u0001 not json {{{"
	_write(_save.slot_path(1), garbage)
	_save.use_slots(dir.path_join("saves"), "")
	_check(_save.load_status == "restored", "corrupt slot falls back to its .bak (%s)" % _save.load_status)
	_check(int(_save.get_section("wallet").get("cash", 0)) == 111, "the restored content is the previous good save (%s)" % [_save.get_section("wallet")])
	var kept := _backups(dir.path_join("saves"), "corrupt_slot_1")
	_check(kept.size() == 1, "the corrupt file was copied to backup/ (%s)" % [kept])
	_save.save_if_dirty()
	_check(JSON.parse_string(FileAccess.get_file_as_string(_save.slot_path(1))) is Dictionary, "the slot file is readable again after the next save")
	# The .bak must not be replaced by a corrupt file.
	_write(_save.slot_path(1), garbage)
	_write(_save.slot_path(1) + ".bak", garbage)
	_save.use_slots(dir.path_join("saves"), "")
	_check(_save.load_status == "corrupt" and _save.get_section("wallet").is_empty(), "no usable backup: start empty (%s)" % _save.load_status)
	_check(str(_save.slot_summary(1).status) != "ok" or true, "summary of an unreadable active slot does not crash")
	_check(_backups(dir.path_join("saves"), "corrupt_slot_1").size() == 2, "the second corrupt file is kept too")
	_save.select_slot(2)
	_check(str(_save.slot_summary(1).status) == "corrupt", "an unreadable inactive slot is reported as corrupt (%s)" % _save.slot_summary(1).status)
	# Truncated file (half a write).
	_save.select_slot(3)
	_save.get_section("wallet")["cash"] = 333
	_save.mark_dirty()
	_save.save_file()
	_save.get_section("wallet")["cash"] = 444
	_save.mark_dirty()
	_save.save_file()
	var full := FileAccess.get_file_as_string(_save.slot_path(3))
	_write(_save.slot_path(3), full.left(int(full.length() / 2.0)))
	_save.select_slot(2)
	_save.select_slot(3)
	_check(_save.load_status == "restored" and int(_save.get_section("wallet").get("cash", 0)) == 333, "truncated slot restored from .bak (%s)" % _save.load_status)
	# An empty (0 byte) file.
	_write(_save.slot_path(2), "")
	_save.select_slot(2)
	_check(_save.load_status in ["corrupt", "restored"] and _save.get_section("wallet").is_empty(), "0-byte slot handled (%s)" % _save.load_status)


func _test_global() -> void:
	var dir := _fresh("global")
	_save.use_slots(dir.path_join("saves"), "")
	_save.get_global("settings")["quality"] = "high"
	_save.mark_global_dirty()
	_check(_save.save_global(), "global store saved")
	_save.select_slot(2)
	_check(str(_save.get_global("settings").get("quality", "")) == "high", "global settings are shared by every slot")
	_save.use_slots(dir.path_join("saves"), "")
	_check(str(_save.get_global("settings").get("quality", "")) == "high", "global settings survive a restart")
	_write(_save.global_path(), "][")
	_save.use_slots(dir.path_join("saves"), "")
	_check(_save.get_global("settings").is_empty(), "a corrupt global file falls back to defaults")


func _test_single_file_mode() -> void:
	# use_path(): what every older test relies on.
	var path := BASE.path_join("single.json")
	_save.use_path(path)
	_check(_save.slot == 0 and _save.persist, "use_path is single-file mode")
	_save.get_section("wallet")["cash"] = 5
	_save.mark_dirty()
	_save.save_if_dirty()
	_check(FileAccess.file_exists(path) and not FileAccess.file_exists(path + ".bak"), "single-file mode writes just the one file")
	_save.use_path(path, false)
	_check(int(_save.get_section("wallet").get("cash", 0)) == 5, "use_path(wipe = false) reads it back")
	_save.use_path(path)
	_check(_save.get_section("wallet").is_empty(), "use_path() wipes by default")
	DirAccess.remove_absolute(path)

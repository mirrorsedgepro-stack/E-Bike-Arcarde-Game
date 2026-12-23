class_name JoinFlow
extends RefCounted
## What a client has to do next after WELCOME / MAP_CHANGED, as pure logic
## (no nodes): LivingWorld shows the matching screen, tests call it directly.
##
##   lobby, I am the picker        -> PICK_MAP     (map picker)
##   lobby, someone else picks     -> WAIT_PICKER  (message, wait for MAP_CHANGED)
##   loaded, I am on that map      -> PICK_MODE    (Realistic / Arcade, then ride)
##   loaded, another map, have it  -> SWITCH_MAP   (reload on it and re-join)
##   loaded, another map, missing  -> MISSING_MAP  (message + disconnect)
##   loaded, server has no map     -> PICK_MODE    (demo population: any map will do)

enum Step { PICK_MAP, WAIT_PICKER, PICK_MODE, SWITCH_MAP, MISSING_MAP }

const P := preload("res://net/net_protocol.gd")


static func next_step(map_state: int, server_map: String, am_picker: bool, current_map: String,
		installed: PackedStringArray) -> Step:
	if map_state == P.MAP_LOBBY:
		return Step.PICK_MAP if am_picker else Step.WAIT_PICKER
	if server_map.is_empty() or server_map == current_map:
		return Step.PICK_MODE
	return Step.SWITCH_MAP if installed.has(server_map) else Step.MISSING_MAP


## Rows of the map picker: every map the server offers, in its order.
## [{ id, title, available, note }]; `available` = the client has it installed.
## `titles`: id -> display name (missing = the id itself).
static func picker_rows(server_maps: PackedStringArray, installed: PackedStringArray, titles: Dictionary = {}) -> Array:
	var rows: Array = []
	for id: String in server_maps:
		var ok := installed.has(id)
		rows.append({"id": id, "title": str(titles.get(id, id)), "available": ok,
				"note": "" if ok else "not installed"})
	return rows


## Which row the picker starts on: the client's current map when it can be
## chosen, else the server's default, else the first available one. -1 = none.
static func default_row(rows: Array, current_map: String, server_default: String) -> int:
	for want: String in [current_map, server_default]:
		for i: int in rows.size():
			if rows[i].available and rows[i].id == want:
				return i
	for i: int in rows.size():
		if rows[i].available:
			return i
	return -1


## Map ids this client can load right now (registered, playable, files present).
static func installed_maps() -> PackedStringArray:
	var out := PackedStringArray()
	for id: StringName in MapRegistry.ids():
		if MapRegistry.get_map(id).is_installed():
			out.append(String(id))
	return out


static func map_titles() -> Dictionary:
	var out := {}
	for id: StringName in MapRegistry.ids():
		out[String(id)] = MapRegistry.get_map(id).title
	out["grid"] = "Grid city (test)"
	return out


static func missing_text(server_map: String) -> String:
	return "This server runs the map '%s', which is not installed on this machine." % server_map

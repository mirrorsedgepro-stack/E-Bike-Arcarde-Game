class_name EventsAdapter
extends RefCounted
## The shell's view of the events module (game/events, docs/EVENTS.md),
## loaded by path so the menu works - with an empty list - in a build that
## does not have it.
##
##   EventsAdapter.rows()                 # every event, menu order, with the active slot's bests
##   EventsAdapter.launch(tree, row)      # loading screen -> the event's map -> the event starts
##
## A row is the Dictionary EventCatalog.menu_rows() returns (id, title,
## description, map_id, type_title, best, best_text, medal, medal_name, runs,
## finishes, target_texts [gold, silver, bronze], cash, xp, locked,
## min_level, ...) plus `map_title` and `installed` (the map is on this
## machine). Rows without an id or a title are dropped.

const CATALOG_PATH := "res://events/event_catalog.gd"
const DIRECTOR_PATH := "res://events/event_director.gd"
const MEDAL_TITLES: PackedStringArray = ["", "Bronze", "Silver", "Gold"]
const START_WAIT_S := 120.0

## Event to start once the map launched from the Events page is up. One-shot.
static var pending_event := ""
## Tests: a Callable returning the raw rows instead of the catalog's.
static var source_override := Callable()


static func _catalog() -> Script:
	if not ResourceLoader.exists(CATALOG_PATH):
		return null
	return load(CATALOG_PATH) as Script


## True when the events module is in this build.
static func available() -> bool:
	return source_override.is_valid() or _catalog() != null


static func rows() -> Array[Dictionary]:
	var raw: Variant = null
	if source_override.is_valid():
		raw = source_override.call()
	else:
		var catalog := _catalog()
		if catalog != null and catalog.has_method(&"menu_rows"):
			raw = catalog.call(&"menu_rows")
	var out: Array[Dictionary] = []
	if not (raw is Array):
		return out
	for item: Variant in raw:
		if not (item is Dictionary):
			continue
		var row: Dictionary = (item as Dictionary).duplicate()
		var id := str(row.get("id", ""))
		if id.is_empty() or str(row.get("title", "")).is_empty():
			continue
		var map_id := StringName(str(row.get("map_id", "")))
		var def := MapRegistry.get_map(map_id) if MapRegistry.has_map(map_id) else null
		row["id"] = id
		row["map_id"] = String(map_id)
		row["map_title"] = def.title if def != null else String(map_id)
		row["installed"] = def != null and def.is_installed()
		out.append(row)
	return out


## Map ids that have events, in list order.
static func map_ids(list: Array[Dictionary]) -> PackedStringArray:
	var out := PackedStringArray()
	for row: Dictionary in list:
		if not out.has(str(row.map_id)):
			out.append(str(row.map_id))
	return out


## "Gold 0:41.3   Silver 0:47.0   Bronze 0:55.0" ("" without targets).
static func targets_text(row: Dictionary) -> String:
	var texts: Variant = row.get("target_texts")
	if not (texts is PackedStringArray or texts is Array) or texts.size() < 3:
		return ""
	return "Gold %s    Silver %s    Bronze %s" % [texts[0], texts[1], texts[2]]


## "Best 0:44.210 (Silver), 3 runs" / "Not ridden yet".
static func best_text(row: Dictionary) -> String:
	var runs := int(row.get("runs", 0))
	if float(row.get("best", 0.0)) <= 0.0:
		return "Not ridden yet" if runs == 0 else "No finish yet, %d run%s" % [runs, "" if runs == 1 else "s"]
	var medal := clampi(int(row.get("medal", 0)), 0, 3)
	return "Best %s%s, %d run%s" % [str(row.get("best_text", "")), " (%s)" % MEDAL_TITLES[medal] if medal > 0 else "", runs, "" if runs == 1 else "s"]


## "Gold $600 + 900 XP" style reward line ("" when unknown).
static func rewards_text(row: Dictionary) -> String:
	var cash: Variant = row.get("cash")
	var xp: Variant = row.get("xp")
	if not (cash is PackedInt32Array or cash is Array) or cash.size() < 3:
		return ""
	var parts := PackedStringArray()
	for i: int in 3:
		var text := "%s %s" % [["Gold", "Silver", "Bronze"][i], ShellTheme.money(int(cash[i]))]
		if (xp is PackedInt32Array or xp is Array) and xp.size() > i:
			text += " + %d XP" % int(xp[i])
		parts.append(text)
	return "    ".join(parts)


## Why this row cannot be started ("" = it can).
static func blocked_reason(row: Dictionary) -> String:
	if not bool(row.get("installed", false)):
		return "%s is not installed on this machine." % str(row.get("map_title", "The map"))
	if bool(row.get("locked", false)):
		return "Needs rider level %d." % int(row.get("min_level", 1))
	return ""


## Starts the event's map behind the loading screen; the event itself begins
## when the ride is up (start_pending). False = not started.
static func launch(tree: SceneTree, row: Dictionary) -> bool:
	if not blocked_reason(row).is_empty():
		return false
	pending_event = str(row.id)
	if Shell.launch_map(tree, StringName(str(row.map_id))):
		start_pending(tree)
		return true
	pending_event = ""
	return false


## Runs after launch(): waits for the map (loading screen gone, an
## EventDirector in the tree: the city maps and the testbed have one)
## and starts the pending event there. Gives up after START_WAIT_S, or when
## the player is back in the menu.
static func start_pending(tree: SceneTree) -> void:
	if pending_event.is_empty() or tree == null:
		return
	var id := StringName(pending_event)
	var t0 := Time.get_ticks_msec()
	var settle := 30
	while Time.get_ticks_msec() - t0 < START_WAIT_S * 1000.0:
		await tree.process_frame
		if pending_event != String(id):
			return                                    # another launch took over, or it was cancelled
		if tree.root.get_node_or_null(^"LoadingScreen") != null:
			continue
		if tree.current_scene is MainMenu:
			break
		var director := tree.get_first_node_in_group(&"event_director")
		if director == null or not director.has_method(&"start_event"):
			continue
		# The director knows the map's venues a moment after it enters the
		# tree, and the bike must be down: keep asking until it says yes.
		settle -= 1
		if settle > 0 or settle % 20 != 0:
			continue
		if bool(director.call(&"start_event", id)):
			pending_event = ""
			return
	push_warning("EventsAdapter: event '%s' did not start" % id)
	pending_event = ""


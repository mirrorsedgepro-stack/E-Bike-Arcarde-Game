class_name EventCatalog
extends RefCounted
## Every event the game ships (res://data/events/*.tres) and the public API
## menus use to list them with the player's bests. No scene needed:
##
##   for row: Dictionary in EventCatalog.menu_rows(&"oran_park"):
##       print(row.title, "  ", row.best_text, "  ", row.medal_name)
##   EventCatalog.summary(&"tokyo")      # {events, finished, gold, silver, bronze}
##
## docs/EVENTS.md lists the fields of a row.

const DIR := "res://data/events"

static var _defs: Array[EventDef] = []
static var _by_id := {}
static var _loaded := false
## Files that did not load or validate: ["path: reason"].
static var problems: PackedStringArray = []


## Every event, sorted by map, `order`, id.
static func all() -> Array[EventDef]:
	_ensure()
	return _defs


static func for_map(map_id: StringName) -> Array[EventDef]:
	_ensure()
	var out: Array[EventDef] = []
	for d in _defs:
		if d.map_id == map_id:
			out.append(d)
	return out


static func get_def(id: StringName) -> EventDef:
	_ensure()
	return _by_id.get(id) as EventDef


static func has_event(id: StringName) -> bool:
	_ensure()
	return _by_id.has(id)


## Map ids that have at least one event, in first-seen order.
static func map_ids() -> Array[StringName]:
	_ensure()
	var out: Array[StringName] = []
	for d in _defs:
		if not out.has(d.map_id):
			out.append(d.map_id)
	return out


## Adds (or replaces) an event at run time: tests, mods, generated events.
static func register(def: EventDef) -> bool:
	_ensure()
	var why := def.validate() if def != null else "null"
	if not why.is_empty():
		problems.append("%s: %s" % [def.id if def != null else &"?", why])
		return false
	if _by_id.has(def.id):
		_defs.erase(_by_id[def.id])
	_by_id[def.id] = def
	_defs.append(def)
	_sort()
	return true


## Forget everything and read the folder again.
static func reload() -> void:
	_loaded = false
	_defs = []
	_by_id = {}
	problems = PackedStringArray()
	_ensure()


## The player's record of an event in a handling mode (-1 = the current one):
## a copy of {best, medal, tier, runs, finishes, splits, tiers}, {} when never
## started.
static func record(id: StringName, mode: int = -1) -> Dictionary:
	return EventRecords.record(id, mode).duplicate(true)


## One Dictionary per event for a menu page, in menu order. `map_id` empty =
## every map. `mode` = HandlingMode.* (-1 = the current one). `level` = the
## rider's level for the `locked` flag (-1 = read RiderProgression).
##
##   id, title, description, map_id, type (EventDef.Type), type_id, type_title,
##   order, min_level, locked,
##   best (float, 0 = none), best_text, best_tier, medal (0..3), medal_name,
##   runs, finishes,
##   targets [gold, silver, bronze] (for `tier`), target_texts [3 strings],
##   cash [gold, silver, bronze], xp [gold, silver, bronze],
##   lower_is_better, duration_s, laps, length_m (0 when it comes from a venue),
##   marker (Vector3 world position of the start ring; Vector3.INF when it
##   depends on a venue built in the map: ask EventDirector.marker_position())
static func menu_rows(map_id: StringName = &"", mode: int = -1, tier: int = 0, level: int = -1) -> Array[Dictionary]:
	_ensure()
	var m := mode if mode >= 0 else EventRecords.current_mode()
	var lvl := level if level >= 0 else RiderProgression.instance().level
	var out: Array[Dictionary] = []
	for d in _defs:
		if map_id != &"" and d.map_id != map_id:
			continue
		var rec := EventRecords.record(d.id, m)
		var best := float(rec.get("best", 0.0))
		var medal := int(rec.get("medal", 0))
		var t := tier if tier > 0 else int(rec.get("tier", 0))
		var targets := d.medal_targets(t if t > 0 else 2)
		var texts := PackedStringArray()
		for v in targets:
			texts.append(d.format_value(v))
		out.append({
			"id": d.id, "title": d.title, "description": d.description, "map_id": d.map_id,
			"type": d.type, "type_id": d.type_id(), "type_title": d.type_title(), "order": d.order,
			"min_level": d.min_level, "locked": lvl < d.min_level,
			"best": best, "best_text": d.format_value(best), "best_tier": int(rec.get("tier", 0)),
			"medal": medal, "medal_name": EventDef.MEDAL_NAMES[clampi(medal, 0, 3)],
			"runs": int(rec.get("runs", 0)), "finishes": int(rec.get("finishes", 0)),
			"targets": targets, "target_texts": texts, "cash": d.cash, "xp": d.xp,
			"lower_is_better": d.lower_is_better(), "duration_s": d.duration_s if not d.is_timed() else 0.0,
			"laps": d.laps, "length_m": EventCourse.route_length(d.route) * (d.laps if d.type == EventDef.Type.TIME_TRIAL else 1),
			"marker": d.marker_position if d.venue_id == &"" else Vector3.INF,
		})
	return out


## Totals for a map card: {events, finished, gold, silver, bronze, runs}.
static func summary(map_id: StringName = &"", mode: int = -1) -> Dictionary:
	var out := {"events": 0, "finished": 0, "gold": 0, "silver": 0, "bronze": 0, "runs": 0}
	for row in menu_rows(map_id, mode, 0, 0):
		out.events += 1
		out.runs += int(row.runs)
		if int(row.finishes) > 0:
			out.finished += 1
		match int(row.medal):
			EventDef.Medal.GOLD:
				out.gold += 1
			EventDef.Medal.SILVER:
				out.silver += 1
			EventDef.Medal.BRONZE:
				out.bronze += 1
	return out


static func _ensure() -> void:
	if _loaded:
		return
	_loaded = true
	var dir := DirAccess.open(DIR)
	if dir == null:
		return
	var files := PackedStringArray()
	for f in dir.get_files():
		# An exported pack lists "name.tres.remap" for a converted resource.
		var name := f.trim_suffix(".remap")
		if (name.ends_with(".tres") or name.ends_with(".res")) and not files.has(name):
			files.append(name)
	files.sort()
	for f in files:
		var path := DIR.path_join(f)
		var def := ResourceLoader.load(path) as EventDef
		if def == null:
			problems.append("%s: not an EventDef" % path)
			continue
		var why := def.validate()
		if not why.is_empty():
			problems.append("%s: %s" % [path, why])
			continue
		if _by_id.has(def.id):
			problems.append("%s: duplicate id %s" % [path, def.id])
			continue
		_by_id[def.id] = def
		_defs.append(def)
	_sort()


static func _sort() -> void:
	_defs.sort_custom(func(a: EventDef, b: EventDef) -> bool:
		if a.map_id != b.map_id:
			return String(a.map_id) < String(b.map_id)
		if a.order != b.order:
			return a.order < b.order
		return String(a.id) < String(b.id))

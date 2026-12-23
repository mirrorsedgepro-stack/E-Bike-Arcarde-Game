class_name MapSelectModel
extends RefCounted
## What the map select screen lists, as plain data (no nodes): every playable
## map of MapRegistry with its size, installed state, lighting choices and the
## active save slot's best scores. Tests call it directly.
##
##   var rows := MapSelectModel.rows(SaveGame)
##   rows[0] -> { id, title, description, size, installed, missing, note,
##                envs: PackedStringArray, best_combo, laps: [{ layout, tier, mode, time }], kind }

## Menu order; maps not named here follow in registry order.
const ORDER: PackedStringArray = ["tokyo", "oran_park", "pump_track", "race_circuit", "mx_track", "tokyo_centre", "testbed"]
## Play area per map (MapDef has no size field; from the maps' own docs).
const SIZES := {
	"tokyo": "1.1 x 1.2 km city grid",
	"tokyo_centre": "175 x 135 m",
	"oran_park": "16 x 16 km open world",
	"testbed": "600 x 600 m test pad",
	"pump_track": "Venue, 76 x 40 m",
	"race_circuit": "Venue, 790 x 540 m",
	"mx_track": "Venue, 357 x 312 m",
}
const KINDS := {
	"tokyo": "City", "tokyo_centre": "City", "oran_park": "Open world", "testbed": "Test",
	"pump_track": "Venue", "race_circuit": "Venue", "mx_track": "Venue",
}

static var _env_cache := {}


static func ordered_ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for id: String in ORDER:
		if MapRegistry.has_map(StringName(id)):
			out.append(StringName(id))
	for id: StringName in MapRegistry.ids():
		if not out.has(id):
			out.append(id)
	return out


static func rows(save: Node = null) -> Array:
	var out: Array = []
	for id: StringName in ordered_ids():
		var def := MapRegistry.get_map(id)
		if def == null or not def.playable:
			continue
		out.append(row(def, save))
	return out


static func row(def: MapDef, save: Node = null) -> Dictionary:
	var missing := def.missing_files()
	var id := String(def.id)
	return {
		"id": id,
		"title": def.title,
		"description": def.description,
		"size": str(SIZES.get(id, "")),
		"kind": str(KINDS.get(id, "Map")),
		"installed": missing.is_empty(),
		"missing": missing.size(),
		"note": "" if missing.is_empty() else def.fallback_note,
		"envs": environments(def),
		"default_env": def.environment,
		"best_combo": best_combo(save, id),
		"laps": best_laps(save, id),
	}


## Lighting presets the map can start in: the three presets when its scene's
## script has an `environment_preset` property, otherwise none (no choice).
static func environments(def: MapDef) -> PackedStringArray:
	if _env_cache.has(def.scene_path):
		return _env_cache[def.scene_path]
	var out := PackedStringArray()
	if ResourceLoader.exists(def.scene_path):
		var packed := load(def.scene_path) as PackedScene
		var script: Script = null
		if packed != null:
			var st := packed.get_state()
			for i: int in st.get_node_property_count(0):
				if st.get_node_property_name(0, i) == &"script":
					script = st.get_node_property_value(0, i) as Script
		while script != null and out.is_empty():
			for p: Dictionary in script.get_script_property_list():
				if str(p.name) == "environment_preset":
					out = Shell.ENVIRONMENTS.duplicate()
					break
			script = script.get_base_script()
	_env_cache[def.scene_path] = out
	return out


## Best banked combo on the map in the active slot (section "scores"), 0 = none.
static func best_combo(save: Node, map_id: String) -> int:
	if save == null or not save.has_method(&"get_section"):
		return 0
	return int((save.call(&"get_section", ScoreboardHud.SAVE_SECTION) as Dictionary).get(map_id, 0))


## Best laps recorded on a venue map (section "times", keys
## "<venue>/<layout>/t<tier>[/<mode>]"), fastest first.
static func best_laps(save: Node, map_id: String) -> Array:
	var out: Array = []
	if save == null or not save.has_method(&"get_section"):
		return out
	var times: Dictionary = save.call(&"get_section", VenueTimer.SECTION)
	for key: Variant in times:
		var parts := str(key).split("/")
		if parts.size() < 3 or parts[0] != map_id or not (times[key] is Dictionary):
			continue
		var best := float((times[key] as Dictionary).get("best_lap", 0.0))
		if best <= 0.0:
			continue
		out.append({"layout": parts[1], "tier": int(parts[2].trim_prefix("t")),
				"mode": parts[3] if parts.size() > 3 else HandlingMode.IDS[HandlingMode.REALISTIC], "time": best})
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return float(a.time) < float(b.time))
	return out


static func lap_text(seconds: float) -> String:
	var m := int(seconds / 60.0)
	return "%d:%06.3f" % [m, seconds - m * 60.0]


## One or two lines for the detail panel ("" = nothing recorded).
static func scores_text(r: Dictionary) -> String:
	var lines := PackedStringArray()
	if int(r.get("best_combo", 0)) > 0:
		lines.append("Best combo  %d" % int(r.best_combo))
	var laps: Array = r.get("laps", [])
	for i: int in mini(laps.size(), 3):
		var l: Dictionary = laps[i]
		lines.append("Best lap  %s   (%s, tier %d, %s)" % [lap_text(float(l.time)), str(l.layout), int(l.tier), str(l.mode)])
	return "\n".join(lines) if not lines.is_empty() else "No scores yet on this save slot."

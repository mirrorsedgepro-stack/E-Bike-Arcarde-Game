class_name RiderProgression
extends RefCounted
## Rider XP: the overall level (1..50), the four discipline mastery tracks,
## prestige titles and the dealership level gates. Numbers come from
## StuntTuning (res://data/stunts/stunt_tuning.tres).
##
## The game uses one shared, save-backed object:
##
##   var prog := RiderProgression.instance()     # bound to the SaveGame autoload
##   prog.level, prog.level_progress(), prog.active_title   # "[WHEELIE KING]" or ""
##   prog.level_up.connect(...)
##
## StuntScorer awards XP when a combo banks; Garage asks tier_unlocked() /
## level_for_part(). `RiderProgression.new()` gives an unbound object for
## tests and tools (nothing is saved).
##
## Save: SaveGame section "progression", see to_dict(). A save without that
## section (written before progression existed) loads as level 1 with no XP;
## the wallet and garage sections are not touched.

signal xp_gained(amount: int, total: int)
signal level_up(level: int, unlocked: String)
signal mastery_up(discipline: StringName, level: int)
signal title_unlocked(id: StringName, text: String)
signal changed

const SECTION := "progression"
const SAVE_VERSION := 1
const DISCIPLINES: Array[StringName] = [&"street_balance", &"mx_air", &"freestyle_leg", &"rail_spot"]

static var _instance: RiderProgression

var tuning: StuntTuning
var xp_total := 0
var level := 1
## XP earned inside the current level.
var xp_in_level := 0
var mastery_xp := {}                    # discipline -> int
var flagship_xp := 0                    # XP banked while riding the tier 4 flagship
var titles: Array[StringName] = []      # unlocked title ids, in unlock order
var active_title_id: StringName = &""
## The badge text of the selected title ("" = none), e.g. "[WHEELIE KING]".
var active_title := ""

var _save: Node


func _init(p_tuning: StuntTuning = null) -> void:
	tuning = p_tuning if p_tuning != null else StuntCatalog.shared().tuning
	for d in DISCIPLINES:
		mastery_xp[d] = 0


## The shared object, bound to /root/SaveGame when that autoload exists.
static func instance() -> RiderProgression:
	if _instance == null:
		_instance = RiderProgression.new()
		var loop := Engine.get_main_loop()
		if loop is SceneTree:
			var save := (loop as SceneTree).root.get_node_or_null(^"SaveGame")
			if save != null:
				_instance.bind_save(save)
	return _instance


## Tests: forget the shared object (the next instance() reloads from the save).
static func reset_instance() -> void:
	if _instance != null and _instance._save != null and _instance._save.is_connected(&"loaded", _instance._load):
		_instance._save.disconnect(&"loaded", _instance._load)
	_instance = null


func bind_save(save: Node) -> void:
	_save = save
	if save.has_signal(&"loaded") and not save.is_connected(&"loaded", _load):
		save.connect(&"loaded", _load)
	_load()


# ------------------------------------------------------------------ level ---

## XP needed to go from `p_level` to the next one (0 at the cap).
func xp_for_next(p_level: int = -1) -> int:
	return tuning.xp_for_next(level if p_level < 0 else p_level)


## Total XP at which `p_level` is reached.
func total_xp_for_level(p_level: int) -> int:
	var total := 0
	for l in range(1, mini(p_level, tuning.level_cap)):
		total += tuning.xp_for_next(l)
	return total


## 0..1 through the current level (1.0 at the cap).
func level_progress() -> float:
	var need := xp_for_next()
	return clampf(float(xp_in_level) / need, 0.0, 1.0) if need > 0 else 1.0


func is_max_level() -> bool:
	return level >= tuning.level_cap


## Banks XP. `by_discipline` is {discipline: xp} (StuntScoringEngine.bank());
## `on_flagship` when it was earned on the tier 4 flagship.
func add_xp(amount: int, by_discipline: Dictionary = {}, on_flagship: bool = false) -> void:
	if amount <= 0:
		return
	xp_total += amount
	var old_level := level
	_derive_level()
	xp_gained.emit(amount, xp_total)
	for l in range(old_level + 1, level + 1):
		level_up.emit(l, str(tuning.gate_descriptions.get(l, "")))
	for key: Variant in by_discipline:
		var d := StringName(str(key))
		if not mastery_xp.has(d):
			continue
		var before := mastery_level(d)
		mastery_xp[d] = int(mastery_xp[d]) + maxi(int(by_discipline[key]), 0)
		for l in range(before + 1, mastery_level(d) + 1):
			mastery_up.emit(d, l)
	if on_flagship:
		flagship_xp += amount
	_check_titles(true)
	_store()
	changed.emit()


# ---------------------------------------------------------------- mastery ---

func mastery_level(discipline: StringName) -> int:
	var xp := int(mastery_xp.get(discipline, 0))
	var l := 0
	while l < tuning.mastery_level_cap:
		var need := tuning.mastery_xp_for_next(l)
		if xp < need:
			break
		xp -= need
		l += 1
	return l


## 0..1 through the current mastery level.
func mastery_progress(discipline: StringName) -> float:
	var xp := int(mastery_xp.get(discipline, 0))
	var l := 0
	while l < tuning.mastery_level_cap:
		var need := tuning.mastery_xp_for_next(l)
		if xp < need:
			return float(xp) / need
		xp -= need
		l += 1
	return 1.0


func discipline_name(discipline: StringName) -> String:
	return str(tuning.discipline_names.get(discipline, String(discipline).capitalize()))


# ----------------------------------------------------------------- titles ---

func has_title(id: StringName) -> bool:
	return titles.has(id)


func title_text(id: StringName) -> String:
	for t: Dictionary in tuning.titles:
		if StringName(str(t.get("id", ""))) == id:
			return str(t.get("text", ""))
	return ""


## Selects the badge shown next to the rider's name (&"" = none). Only
## unlocked titles can be selected.
func set_active_title(id: StringName) -> bool:
	if id != &"" and not titles.has(id):
		return false
	active_title_id = id
	active_title = title_text(id)
	_store()
	changed.emit()
	return true


func _title_earned(t: Dictionary) -> bool:
	if t.has("flagship_xp"):
		return flagship_xp >= int(t.flagship_xp)
	return mastery_level(StringName(str(t.get("discipline", "")))) >= int(t.get("mastery", 999))


func _check_titles(announce: bool) -> void:
	for t: Dictionary in tuning.titles:
		var id := StringName(str(t.get("id", "")))
		if id == &"" or titles.has(id) or not _title_earned(t):
			continue
		titles.append(id)
		# The first title is worn straight away; later ones are a choice.
		if active_title_id == &"":
			active_title_id = id
			active_title = str(t.get("text", ""))
		if announce:
			title_unlocked.emit(id, str(t.get("text", "")))


# ------------------------------------------------------------------ gates ---

func level_for_tier(tier: int) -> int:
	return tuning.level_for_tier(tier)


func tier_unlocked(tier: int) -> bool:
	return level >= level_for_tier(tier)


## Highest bike tier the rider may buy.
func max_tier() -> int:
	var best := 0
	for key: Variant in tuning.tier_gates:
		if level >= int(tuning.tier_gates[key]):
			best = maxi(best, int(key))
	return best


## Rider level a catalog part needs: its own "level" when the row has one,
## else the gate of the lowest tier it fits.
func level_for_part(part: Dictionary) -> int:
	if part.has("level"):
		return int(part.level)
	var lowest := 99
	for t: Variant in part.get("tiers", []):
		lowest = mini(lowest, int(t))
	return level_for_tier(lowest) if lowest < 99 else 1


## The next gate above the current level: {level, text} or {} at the top.
func next_gate() -> Dictionary:
	var best := 0
	for key: Variant in tuning.gate_descriptions:
		var l := int(key)
		if l > level and (best == 0 or l < best):
			best = l
	return {"level": best, "text": str(tuning.gate_descriptions[best])} if best > 0 else {}


# ------------------------------------------------------------ persistence ---
# Section "progression":
#   { "version": 1, "xp": 12345,
#     "mastery": { "street_balance": 800, "mx_air": 0, "freestyle_leg": 0, "rail_spot": 0 },
#     "flagship_xp": 0, "titles": ["wheelie_king"], "active_title": "wheelie_king" }

func to_dict() -> Dictionary:
	var m := {}
	for d in DISCIPLINES:
		m[String(d)] = int(mastery_xp.get(d, 0))
	var t: Array = []
	for id in titles:
		t.append(String(id))
	return {"version": SAVE_VERSION, "xp": xp_total, "mastery": m, "flagship_xp": flagship_xp,
			"titles": t, "active_title": String(active_title_id)}


## Brings a saved section of any age to the current layout. Version 0 is a
## save from before progression existed (no section): level 1, no XP.
static func migrate(section: Dictionary) -> Dictionary:
	var out := section.duplicate(true)
	var version := int(out.get("version", 0))
	if version < 1:
		# v0 -> v1: nothing to carry over.
		out = {"xp": 0, "mastery": {}, "flagship_xp": 0, "titles": [], "active_title": ""}
	out["version"] = maxi(version, SAVE_VERSION)
	return out


func from_dict(section: Dictionary) -> void:
	var d := migrate(section)
	if int(d.version) > SAVE_VERSION:
		push_warning("RiderProgression: save is from a newer version (%s) - reading what is understood" % d.version)
	xp_total = maxi(int(d.get("xp", 0)), 0)
	var m: Variant = d.get("mastery", {})
	for disc in DISCIPLINES:
		mastery_xp[disc] = maxi(int(m.get(String(disc), 0)), 0) if m is Dictionary else 0
	flagship_xp = maxi(int(d.get("flagship_xp", 0)), 0)
	titles.clear()
	var saved_titles: Variant = d.get("titles", [])
	if saved_titles is Array:
		for raw: Variant in saved_titles:
			var id := StringName(str(raw))
			if title_text(id) != "" and not titles.has(id):
				titles.append(id)
	_derive_level()
	active_title_id = &""
	active_title = ""
	var wanted := StringName(str(d.get("active_title", "")))
	if titles.has(wanted):
		active_title_id = wanted
		active_title = title_text(wanted)
	# Titles earned under older thresholds stay; newly reachable ones appear.
	_check_titles(false)


func _derive_level() -> void:
	var left := xp_total
	var l := 1
	while l < tuning.level_cap:
		var need := tuning.xp_for_next(l)
		if left < need:
			break
		left -= need
		l += 1
	level = l
	xp_in_level = left if l < tuning.level_cap else 0


func _load() -> void:
	if _save == null:
		return
	var section: Dictionary = _save.call(&"get_section", SECTION)
	var fresh := not section.has("version")
	from_dict(section)
	if fresh or int(section.get("version", 0)) < SAVE_VERSION:
		_store()
	changed.emit()


func _store() -> void:
	if _save == null:
		return
	var section: Dictionary = _save.call(&"get_section", SECTION)
	var d := to_dict()
	section.clear()
	for key: String in d:
		section[key] = d[key]
	_save.call(&"mark_dirty")

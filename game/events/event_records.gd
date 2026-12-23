class_name EventRecords
extends RefCounted
## Personal bests of the events, in the ACTIVE save slot (SaveGame section
## "events"), and the payout of a finished run. Rewards go through the game's
## own economy: Wallet.deposit() for cash, RiderProgression.add_xp() for XP.
##
## One record per event and handling mode. Realistic uses the plain event id
## as its key, Arcade "<id>/arcade" (the same rule the venue lap records use),
## so an Arcade run never replaces a Realistic best:
##
##   { "best": 41.32, "medal": 2, "tier": 2, "runs": 5, "finishes": 3,
##     "splits": [10.1, 20.4, 41.32],
##     "tiers": { "t2": { "best": 41.32, "medal": 2 } } }
##
## `best` / `medal` are the best over every bike; timed events are judged
## against the targets of the tier that was ridden, and `tiers` keeps the best
## per tier.

const SECTION := "events"

## Used instead of the SaveGame autoload when there is none (bare unit tests).
static var _memory := {}


static func key(event_id: StringName, mode: int) -> String:
	var id := String(event_id)
	return id if mode <= HandlingMode.REALISTIC else "%s/%s" % [id, HandlingMode.IDS[clampi(mode, 0, HandlingMode.COUNT - 1)]]


## The handling mode records are filed under right now: the scene's
## HandlingControl when there is one, else the saved choice.
static func current_mode() -> int:
	var tree := Engine.get_main_loop() as SceneTree
	if tree != null:
		var control := tree.get_first_node_in_group(HandlingControl.GROUP)
		if control != null:
			return clampi(int(control.get(&"mode")), 0, HandlingMode.COUNT - 1)
	var save := _save()
	if save != null:
		var s: Dictionary = save.get_section(HandlingMode.SAVE_SECTION)
		return maxi(HandlingMode.IDS.find(str(s.get(HandlingMode.SAVE_KEY, "realistic"))), 0)
	return HandlingMode.REALISTIC


## The stored record (the live Dictionary; empty and unsaved when there is none).
static func record(event_id: StringName, mode: int = -1) -> Dictionary:
	var section := _section()
	var k := key(event_id, mode if mode >= 0 else current_mode())
	var r: Variant = section.get(k)
	return r if r is Dictionary else {}


static func best(event_id: StringName, mode: int = -1) -> float:
	return float(record(event_id, mode).get("best", 0.0))


static func medal(event_id: StringName, mode: int = -1) -> int:
	return int(record(event_id, mode).get("medal", 0))


static func best_splits(event_id: StringName, mode: int = -1) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	var raw: Variant = record(event_id, mode).get("splits", [])
	if raw is Array:
		for v: Variant in raw:
			out.append(float(v))
	return out


## A run was started (counted even when it is abandoned).
static func note_start(event_id: StringName, mode: int = -1) -> void:
	var r := _ensure(event_id, mode if mode >= 0 else current_mode())
	r["runs"] = int(r.get("runs", 0)) + 1
	_dirty(false)


## Files a finished run (EventRun.result) and pays it. Returns the result with
##   best_before, medal_before, new_best, new_medal, cash, xp, mode
## added. `pay` false files the record without paying (tests, replays).
static func commit(def: EventDef, result: Dictionary, mode: int = -1, pay: bool = true) -> Dictionary:
	var m := mode if mode >= 0 else current_mode()
	var out := result.duplicate()
	var r := _ensure(def.id, m)
	var value := float(result.get("value", 0.0))
	var got := int(result.get("medal", 0))
	var tier := clampi(int(result.get("tier", 2)), 1, 4)
	var before := float(r.get("best", 0.0))
	var medal_before := int(r.get("medal", 0))
	var new_best := def.is_better(value, before)
	r["finishes"] = int(r.get("finishes", 0)) + 1
	if new_best:
		r["best"] = value
		r["tier"] = tier
		r["splits"] = Array(result.get("splits", PackedFloat32Array()))
	if got > medal_before:
		r["medal"] = got
	var tiers: Dictionary = r.get("tiers", {}) if r.get("tiers") is Dictionary else {}
	var tk := "t%d" % tier
	var tr: Dictionary = tiers.get(tk, {}) if tiers.get(tk) is Dictionary else {}
	if def.is_better(value, float(tr.get("best", 0.0))):
		tr["best"] = value
	tr["medal"] = maxi(int(tr.get("medal", 0)), got)
	tiers[tk] = tr
	r["tiers"] = tiers

	var cash := 0
	var xp := 0
	if got > medal_before:
		cash = def.cash_for(got) - def.cash_for(medal_before)
		xp = def.xp_for(got) - def.xp_for(medal_before)
	elif got > 0:
		cash = roundi(def.cash_for(got) * def.repeat_share)
		xp = roundi(def.xp_for(got) * def.repeat_share)
	cash = maxi(cash, 0)
	xp = maxi(xp, 0)
	if pay:
		_pay(def, cash, xp, tier)
	_dirty(true)
	out["mode"] = m
	out["best_before"] = before
	out["medal_before"] = medal_before
	out["new_best"] = new_best
	out["new_medal"] = got > medal_before
	out["cash"] = cash
	out["xp"] = xp
	return out


static func _pay(def: EventDef, cash: int, xp: int, tier: int) -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if cash > 0 and tree != null:
		var wallet := tree.root.get_node_or_null(^"Wallet")
		if wallet != null:
			wallet.deposit(cash, "event:" + String(def.id))
	if xp > 0:
		var prog := RiderProgression.instance()
		var by := {}
		if def.discipline != &"" and RiderProgression.DISCIPLINES.has(def.discipline):
			by[def.discipline] = xp
		prog.add_xp(xp, by, tier == prog.tuning.flagship_tier)


static func _ensure(event_id: StringName, mode: int) -> Dictionary:
	var section := _section()
	var k := key(event_id, mode)
	if not (section.get(k) is Dictionary):
		section[k] = {"best": 0.0, "medal": 0, "tier": 0, "runs": 0, "finishes": 0, "splits": [], "tiers": {}}
	return section[k]


static func _save() -> Node:
	var tree := Engine.get_main_loop() as SceneTree
	return tree.root.get_node_or_null(^"SaveGame") if tree != null else null


static func _section() -> Dictionary:
	var save := _save()
	return save.get_section(SECTION) if save != null else _memory


static func _dirty(write_now: bool) -> void:
	var save := _save()
	if save == null:
		return
	save.mark_dirty()
	if write_now:
		save.save_if_dirty()

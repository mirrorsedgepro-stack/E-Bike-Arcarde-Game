class_name Garage
extends Node
## Roster / parts / loadout manager (docs/PHASE2_CONTRACTS.md, "Garage").
##
## Owns: which bikes the player has, which parts were bought for each bike,
## what is fitted in every slot, and which bike is active. Builds the spec
## dictionary for EBikeBody3D.set_spec() from data (GarageCatalog), pays
## through the Wallet autoload and persists in SaveGame section "garage".
##
## Find it with get_tree().get_first_node_in_group(&"garage").
##
## Methods that return bool leave a human-readable explanation of a `false`
## in `last_refusal`; the can_*() twins return {ok, reason, code} without
## changing anything.

signal active_bike_changed(id: StringName)
signal loadout_changed(bike_id: StringName)
## Anything owned changed (bike or part bought / sold).
signal inventory_changed

const GROUP := &"garage"
const SECTION := "garage"
const SAVE_VERSION := 1

## Re-apply the active build to the node in group "player_bike" whenever the
## active bike or its loadout changes. Off by default: applying rebuilds the
## sim, so the owner of the scene decides when (see README hook-up).
@export var auto_apply := false

## Validate the whole catalog when the node enters the tree (~0.1 s, once).
@export var validate_on_ready := true

## What new Garage nodes start with (tests of the cash economy switch it off).
static var default_level_gates := true

## Enforce the rider-level gates on purchases (StuntTuning.tier_gates and the
## parts' "level"). Bikes and parts already owned are never taken away.
var level_gates := default_level_gates
## Rider progression the gates read; null = RiderProgression.instance().
var progression: RiderProgression

var catalog: GarageCatalog
var catalog_errors: PackedStringArray = []
var last_refusal := ""

var _bikes: Dictionary = {}        # StringName -> {"parts": Array[StringName], "loadout": Dictionary}
var _active: StringName = &""
## Owned bikes this install cannot show (optional user-model bikes whose asset
## is absent): kept verbatim and written back, so the save survives.
var _dormant: Dictionary = {}
var _stats_cache: Dictionary = {}


func _init() -> void:
	add_to_group(GROUP)
	catalog = GarageCatalog.load_default()


func _ready() -> void:
	catalog_errors = catalog.validate() if validate_on_ready else PackedStringArray()
	if not catalog_errors.is_empty():
		for line in catalog_errors:
			push_error("Garage catalog: " + line)
		assert(false, "Garage catalog failed validation (%d problems) - see errors above" % catalog_errors.size())
	var save := _save_game()
	if save != null and not save.is_connected(&"loaded", _load):
		save.connect(&"loaded", _load)
	_load()


# ------------------------------------------------------------ ownership -----

## Owned bike ids in roster order.
func get_owned_bikes() -> Array:
	var out: Array = []
	for id in catalog.bike_order:
		if _bikes.has(id):
			out.append(id)
	return out


func owns_bike(id: StringName) -> bool:
	return _bikes.has(id)


func get_active_bike_id() -> StringName:
	return _active


func set_active_bike(id: StringName) -> bool:
	if not _bikes.has(id):
		return _refuse("You do not own this bike")
	if id == _active:
		return true
	_active = id
	_store()
	active_bike_changed.emit(id)
	_auto_apply()
	return true


## Part ids bought for this bike (fitted or on the shelf), catalog order.
func get_owned_parts(bike_id: StringName) -> Array:
	var out: Array = []
	if _bikes.has(bike_id):
		var owned: Array = _bikes[bike_id].parts
		for pid in catalog.part_order:
			if owned.has(pid):
				out.append(pid)
	return out


func owns_part(bike_id: StringName, part_id: StringName) -> bool:
	return _bikes.has(bike_id) and (_bikes[bike_id].parts as Array).has(part_id)


## {slot: part_id} of what is fitted; slots on the stock component are absent.
func get_loadout(bike_id: StringName) -> Dictionary:
	return (_bikes[bike_id].loadout as Dictionary).duplicate() if _bikes.has(bike_id) else {}


## Part fitted in `slot` (&"" = stock component).
func get_equipped(bike_id: StringName, slot: StringName) -> StringName:
	return GarageCatalog.loadout_part(get_loadout(bike_id), slot)


func is_equipped(bike_id: StringName, part_id: StringName) -> bool:
	var p := catalog.part(part_id)
	return not p.is_empty() and get_equipped(bike_id, p.slot) == part_id


## &"equipped" | &"owned" | &"available" | &"locked" (cannot be bought for a
## reason other than cash; can_buy_part() has the reason).
func part_state(bike_id: StringName, part_id: StringName) -> StringName:
	if is_equipped(bike_id, part_id):
		return &"equipped"
	if owns_part(bike_id, part_id):
		return &"owned"
	var check := can_buy_part(bike_id, part_id)
	return &"available" if check.ok or check.code == &"cash" else &"locked"


# --------------------------------------------------------------- buying -----

func can_buy_bike(id: StringName) -> Dictionary:
	if not catalog.has_bike(id):
		return _no("Unknown bike", &"unknown")
	if _bikes.has(id):
		return _no("Already in your garage", &"owned")
	var gate := _check_level(required_level_for_bike(id), "tier %d bikes" % int(catalog.bike(id).tier))
	if not gate.ok:
		return gate
	return _check_cash(int(catalog.bike(id).price))


## Rider level needed to buy this bike (1 = no gate).
func required_level_for_bike(id: StringName) -> int:
	if not level_gates or not catalog.has_bike(id) or id == BikeData.STARTER_BIKE:
		return 1
	return _progression().level_for_tier(int(catalog.bike(id).tier))


## Rider level needed to buy this part (1 = no gate).
func required_level_for_part(part_id: StringName) -> int:
	if not level_gates or not catalog.has_part(part_id):
		return 1
	return _progression().level_for_part(catalog.part(part_id))


func rider_level() -> int:
	return _progression().level


func buy_bike(id: StringName) -> bool:
	var check := can_buy_bike(id)
	if not check.ok:
		return _refuse(check.reason)
	if not _spend(int(catalog.bike(id).price), "bike:%s" % id):
		return _refuse("Payment failed")
	_bikes[id] = {"parts": [] as Array[StringName], "loadout": {}}
	_store()
	inventory_changed.emit()
	return true


## Cash returned for a bike: a fraction of its price and of every part on it.
func bike_sell_value(id: StringName) -> int:
	if not _bikes.has(id):
		return 0
	var value := floori(int(catalog.bike(id).price) * PartData.SELL_FRACTION_BIKE)
	for pid: StringName in _bikes[id].parts:
		value += part_sell_value(pid)
	return value


func can_sell_bike(id: StringName) -> Dictionary:
	if not _bikes.has(id):
		return _no("You do not own this bike", &"unowned")
	if id == BikeData.STARTER_BIKE:
		return _no("Nobody will buy the %s" % catalog.bike(id).name, &"starter")
	return _yes()


## Sells the bike with everything bought for it. Returns the cash paid out.
func sell_bike(id: StringName) -> int:
	var check := can_sell_bike(id)
	if not check.ok:
		_refuse(check.reason)
		return 0
	var value := bike_sell_value(id)
	_bikes.erase(id)
	_stats_cache.clear()
	var was_active := id == _active
	if was_active:
		_active = BikeData.STARTER_BIKE
	_deposit(value, "sell_bike:%s" % id)
	_store()
	inventory_changed.emit()
	if was_active:
		active_bike_changed.emit(_active)
		_auto_apply()
	return value


## {ok, reason, code}. Refused when the part can never fit this bike, when it
## could not be fitted to the build as it stands (e.g. a 72 V pack on a 52 V
## controller - buy the controller first), or when the cash is short.
func can_buy_part(bike_id: StringName, part_id: StringName) -> Dictionary:
	if not catalog.has_bike(bike_id):
		return _no("Unknown bike", &"unknown")
	if not catalog.has_part(part_id):
		return _no("Unknown part", &"unknown")
	if not _bikes.has(bike_id):
		return _no("Buy the %s first" % catalog.bike(bike_id).name, &"unowned")
	if owns_part(bike_id, part_id):
		return _no("Already bought for this bike", &"owned")
	var fit := _fit_check(bike_id, part_id)
	if not fit.ok:
		return fit
	var gate := _check_level(required_level_for_part(part_id), "this part")
	if not gate.ok:
		return gate
	return _check_cash(int(catalog.part(part_id).price))


## Buys the part for that bike (it goes on the shelf; equip_part() fits it).
func buy_part(bike_id: StringName, part_id: StringName) -> bool:
	var check := can_buy_part(bike_id, part_id)
	if not check.ok:
		return _refuse(check.reason)
	if not _spend(int(catalog.part(part_id).price), "part:%s" % part_id):
		return _refuse("Payment failed")
	(_bikes[bike_id].parts as Array).append(part_id)
	_store()
	inventory_changed.emit()
	return true


func part_sell_value(part_id: StringName) -> int:
	return floori(int(catalog.part(part_id).get("price", 0)) * PartData.SELL_FRACTION_PART)


func can_sell_part(bike_id: StringName, part_id: StringName) -> Dictionary:
	if not owns_part(bike_id, part_id):
		return _no("You do not own this part", &"unowned")
	if is_equipped(bike_id, part_id):
		return can_unequip(bike_id, catalog.part(part_id).slot)
	return _yes()


## Sells a part back (taking it off the bike first). Returns the cash paid.
func sell_part(bike_id: StringName, part_id: StringName) -> int:
	var check := can_sell_part(bike_id, part_id)
	if not check.ok:
		_refuse(check.reason)
		return 0
	var was_fitted := is_equipped(bike_id, part_id)
	if was_fitted:
		(_bikes[bike_id].loadout as Dictionary).erase(catalog.part(part_id).slot)
	(_bikes[bike_id].parts as Array).erase(part_id)
	_stats_cache.clear()
	var value := part_sell_value(part_id)
	_deposit(value, "sell_part:%s" % part_id)
	_store()
	inventory_changed.emit()
	if was_fitted:
		_loadout_did_change(bike_id)
	return value


# -------------------------------------------------------------- loadout -----

func can_equip_part(bike_id: StringName, part_id: StringName) -> Dictionary:
	if not owns_part(bike_id, part_id):
		return _no("You do not own this part", &"unowned")
	return _fit_check(bike_id, part_id)


func equip_part(bike_id: StringName, part_id: StringName) -> bool:
	var check := can_equip_part(bike_id, part_id)
	if not check.ok:
		return _refuse(check.reason)
	var slot: StringName = catalog.part(part_id).slot
	if get_equipped(bike_id, slot) == part_id:
		return true
	(_bikes[bike_id].loadout as Dictionary)[slot] = part_id
	_store()
	_loadout_did_change(bike_id)
	return true


## Can the slot go back to the stock component without breaking the build?
func can_unequip(bike_id: StringName, slot: StringName) -> Dictionary:
	if not _bikes.has(bike_id):
		return _no("You do not own this bike", &"unowned")
	var loadout := get_loadout(bike_id)
	if not loadout.has(slot):
		return _yes()
	loadout.erase(slot)
	var problems := catalog.loadout_problems(bike_id, loadout)
	if not problems.is_empty():
		return _no("Stock %s will not work with this build: %s" % [
				String(PartData.SLOT_NAMES.get(slot, slot)).to_lower(), problems[0]], &"compat")
	return _yes()


## Back to the stock component in that slot.
func unequip_slot(bike_id: StringName, slot: StringName) -> bool:
	var check := can_unequip(bike_id, slot)
	if not check.ok:
		return _refuse(check.reason)
	if (_bikes[bike_id].loadout as Dictionary).erase(slot):
		_store()
		_loadout_did_change(bike_id)
	return true


# ----------------------------------------------------------------- spec -----

## Native preset spec + bike overrides + fitted parts (slot order) + clamps:
## pass it to EBikeBody3D.set_spec() after setting `preset`. Works for bikes
## the player does not own yet (stock build).
func build_spec(bike_id: StringName) -> Dictionary:
	return catalog.build_spec(bike_id, get_loadout(bike_id))


## Capabilities of the build for other systems, e.g.
##   power_maps: Array[int]        selectable EBikeBody3D.POWER_MAP_* ids
##   regen_adjustable: bool        may the rider change regen_level
##   left_hand_rear_brake: bool    rear brake on a bar lever (input layer)
##   stunt_pegs: bool
func get_flags(bike_id: StringName = &"") -> Dictionary:
	var id := _active if bike_id == &"" else bike_id
	return catalog.flags_for(id, get_loadout(id))


func has_flag(flag: StringName, bike_id: StringName = &"") -> bool:
	var v: Variant = get_flags(bike_id).get(flag, false)
	return v is bool and v


## {frame: Color, rider: Color, accent: Color, pattern: String, wrap: StringName}
func get_cosmetics(bike_id: StringName = &"") -> Dictionary:
	var id := _active if bike_id == &"" else bike_id
	return catalog.cosmetics_for(id, get_loadout(id))


## Makes `bike` (the player's EBikeBody3D) the given build - the active bike
## when `bike_id` is empty: preset, spec, paint, capability flags. The sim is
## rebuilt, so call bike.reset_bike(transform) afterwards (com_height may
## have changed) - see README hook-up.
func apply_to_bike(bike: Node, bike_id: StringName = &"") -> void:
	var id := _active if bike_id == &"" else bike_id
	var def := catalog.bike(id)
	if bike == null or def.is_empty():
		push_error("Garage.apply_to_bike: no bike node or unknown bike '%s'" % id)
		return
	var spec := catalog.build_spec(id, get_loadout(id))
	# Changing the preset resets the whole spec, including the rider-assist
	# settings the garage does not own: carry those across.
	var current: Variant = bike.call(&"get_spec")
	if current is Dictionary and current.get("assist") is Dictionary:
		spec["assist"] = (current.assist as Dictionary).duplicate()
	var flags := get_flags(id)
	# Scrape bar: the tail scrape point becomes a skid (native geo.scrape_bar,
	# 0..1). Only written when this build of the native library knows the key.
	if current is Dictionary and current.get("geo") is Dictionary and (current.geo as Dictionary).has("scrape_bar") \
			and spec.get("geo") is Dictionary:
		(spec.geo as Dictionary)["scrape_bar"] = PartData.scrape_bar_value(flags)
	bike.set(&"preset", int(def.preset))      # fresh sim on the right preset
	bike.call(&"set_spec", spec)
	var cosmetics := get_cosmetics(id)
	bike.set_meta(&"garage_bike_id", id)
	bike.set_meta(&"garage_flags", flags)
	bike.set_meta(&"garage_cosmetics", cosmetics)
	bike.set_meta(&"garage_loadout", get_loadout(id))
	if &"frame_color" in bike:
		bike.set(&"frame_color", cosmetics.frame)
	if &"rider_color" in bike:
		bike.set(&"rider_color", cosmetics.rider)
	# Keep the selected power map inside what this controller offers.
	var maps: Array = flags.get(&"power_maps", [3])
	if &"power_map" in bike and not maps.is_empty() and not maps.has(int(bike.get(&"power_map"))):
		bike.set(&"power_map", int(maps[maps.size() - 1]))
	if bike.has_method(&"rebuild"):
		bike.call(&"rebuild")                 # PlayerBike: colliders + visuals
	apply_part_flags(bike, flags)


## Part flags that act outside the spec. Waxed pegs: the bike's grind
## controller (a child with set_part_friction_multiplier(), or one of group
## "grind_controller" bound to this bike) slides with less friction. A
## controller added later reads the same flags from the bike's
## `garage_flags` meta by itself.
func apply_part_flags(bike: Node, flags: Dictionary) -> void:
	var friction := PartData.grind_friction_multiplier(flags)
	for node in bike.get_children():
		if node.has_method(&"set_part_friction_multiplier"):
			node.call(&"set_part_friction_multiplier", friction)
	if bike.is_inside_tree():
		for node in bike.get_tree().get_nodes_in_group(&"grind_controller"):
			if node.get_parent() != bike and node.has_method(&"set_part_friction_multiplier") and node.get(&"bike") == bike:
				node.call(&"set_part_friction_multiplier", friction)
	BikeVisuals.refresh(bike)                 # procedural / model bike + rider mounts (game/vehicles)


## Display-ready numbers for the bike as currently fitted (GarageStats.DISPLAY
## lists the rows worth showing).
func get_stats(bike_id: StringName) -> Dictionary:
	return _stats_for(bike_id, get_loadout(bike_id))


## Stats now / with `part_id` fitted in its slot:
## {before, after, delta, ok, reason}. `ok` is can-it-be-fitted; the numbers
## are computed either way so the shop can show what a locked part would do.
func preview_stats(bike_id: StringName, part_id: StringName) -> Dictionary:
	var loadout := get_loadout(bike_id)
	var before := _stats_for(bike_id, loadout)
	var p := catalog.part(part_id)
	if p.is_empty() or not catalog.has_bike(bike_id):
		return {"before": before, "after": before, "delta": {}, "ok": false, "reason": "Unknown part"}
	loadout[p.slot] = part_id
	var after := _stats_for(bike_id, loadout)
	var fit := _fit_check(bike_id, part_id)
	return {"before": before, "after": after, "delta": GarageStats.delta(before, after),
			"ok": fit.ok, "reason": fit.reason}


# ------------------------------------------------------------- internals ----

func _stats_for(bike_id: StringName, loadout: Dictionary) -> Dictionary:
	var key := String(bike_id)
	for slot in catalog.slots:
		var pid := GarageCatalog.loadout_part(loadout, slot)
		if pid != &"":
			key += "|" + String(pid)
	if not _stats_cache.has(key):
		if _stats_cache.size() > 256:
			_stats_cache.clear()
		_stats_cache[key] = GarageStats.compute(catalog.build_spec(bike_id, loadout))
	return (_stats_cache[key] as Dictionary).duplicate()


## Static rules, then the build with the part swapped into its slot.
func _fit_check(bike_id: StringName, part_id: StringName) -> Dictionary:
	var reason := catalog.static_refusal(bike_id, part_id)
	if reason != "":
		return _no(reason, &"compat")
	var loadout := get_loadout(bike_id)
	loadout[catalog.part(part_id).slot] = part_id
	var problems := catalog.loadout_problems(bike_id, loadout, part_id)
	if not problems.is_empty():
		return _no(problems[0], &"compat")
	return _yes()


func _loadout_did_change(bike_id: StringName) -> void:
	loadout_changed.emit(bike_id)
	if bike_id == _active:
		_auto_apply()


func _auto_apply() -> void:
	if auto_apply and is_inside_tree():
		var bike := get_tree().get_first_node_in_group(&"player_bike")
		if bike != null:
			apply_to_bike(bike)


func _yes() -> Dictionary:
	return {"ok": true, "reason": "", "code": &"ok"}


func _no(reason: String, code: StringName) -> Dictionary:
	return {"ok": false, "reason": reason, "code": code}


func _refuse(reason: String) -> bool:
	last_refusal = reason
	return false


func _progression() -> RiderProgression:
	return progression if progression != null else RiderProgression.instance()


## Code &"level": the rider's level is below the gate.
func _check_level(needed: int, what: String) -> Dictionary:
	if not level_gates or needed <= 1:
		return _yes()
	var have := _progression().level
	if have < needed:
		return _no("Reach rider level %d to buy %s (you are level %d)" % [needed, what, have], &"level")
	return _yes()


func _check_cash(price: int) -> Dictionary:
	var wallet := _wallet()
	if wallet == null:
		return _no("No wallet", &"cash")
	var cash: int = wallet.get(&"cash")
	if price > cash:
		return _no("Not enough cash - $%s short" % GarageStats.money(price - cash), &"cash")
	return _yes()


func _spend(amount: int, reason: String) -> bool:
	var wallet := _wallet()
	return wallet != null and bool(wallet.call(&"spend", amount, reason))


func _deposit(amount: int, reason: String) -> void:
	var wallet := _wallet()
	if wallet != null and amount > 0:
		wallet.call(&"deposit", amount, reason)


# Autoloads are looked up by path so this script also parses in tools /
# SceneTree scripts that compile before the autoload globals exist.
func _wallet() -> Node:
	return get_node_or_null(^"/root/Wallet") if is_inside_tree() else null


func _save_game() -> Node:
	return get_node_or_null(^"/root/SaveGame") if is_inside_tree() else null


# ---------------------------------------------------------- persistence -----
# Section "garage":
#   { "version": 1, "active": "bike_id",
#     "bikes": { "bike_id": { "parts": ["part_id", ...],
#                             "loadout": { "slot": "part_id", ... } } } }

func _store() -> void:
	_stats_cache.clear()
	var save := _save_game()
	if save == null:
		return
	var bikes_out := {}
	for id: StringName in _bikes:
		var parts_out: Array = []
		for pid: StringName in _bikes[id].parts:
			parts_out.append(String(pid))
		var loadout_out := {}
		for slot: StringName in _bikes[id].loadout:
			loadout_out[String(slot)] = String(_bikes[id].loadout[slot])
		bikes_out[String(id)] = {"parts": parts_out, "loadout": loadout_out}
	for id: StringName in _dormant:
		bikes_out[String(id)] = _dormant[id]
	var section: Dictionary = save.call(&"get_section", SECTION)
	section.clear()
	section["version"] = SAVE_VERSION
	section["active"] = String(_active)
	section["bikes"] = bikes_out
	save.call(&"mark_dirty")


## Reads the section, dropping anything the catalog no longer knows (removed
## bikes / parts, parts that no longer fit, loadouts that became inconsistent)
## instead of failing: an old save must always load.
func _load() -> void:
	var old_active := _active
	_bikes = {}
	_dormant = {}
	_stats_cache.clear()
	var repaired := false
	var save := _save_game()
	var section: Dictionary = save.call(&"get_section", SECTION) if save != null else {}
	if int(section.get("version", SAVE_VERSION)) > SAVE_VERSION:
		push_warning("Garage: save is from a newer version (%s) - reading what is understood" % section.get("version"))
	var bikes_in: Variant = section.get("bikes", {})
	if bikes_in is Dictionary:
		for key: Variant in bikes_in:
			var id := StringName(str(key))
			var entry: Variant = bikes_in[key]
			if not catalog.has_bike(id) and entry is Dictionary and GarageCatalog.is_optional_bike(id):
				_dormant[id] = (entry as Dictionary).duplicate(true)   # model not installed here
				continue
			if not catalog.has_bike(id) or not (entry is Dictionary):
				push_warning("Garage: dropping unknown bike '%s' from the save" % id)
				repaired = true
				continue
			var owned: Array[StringName] = []
			var parts_in: Variant = entry.get("parts", [])
			if parts_in is Array:
				for raw: Variant in parts_in:
					var pid := StringName(str(raw))
					if catalog.has_part(pid) and not owned.has(pid) and catalog.static_refusal(id, pid, false) == "":
						owned.append(pid)
					else:
						push_warning("Garage: dropping part '%s' on '%s' from the save" % [pid, id])
						repaired = true
			var loadout := {}
			var loadout_in: Variant = entry.get("loadout", {})
			if loadout_in is Dictionary:
				for slot_key: Variant in loadout_in:
					var slot := StringName(str(slot_key))
					var pid := StringName(str(loadout_in[slot_key]))
					if catalog.slots.has(slot) and owned.has(pid) and catalog.part(pid).slot == slot:
						loadout[slot] = pid
					else:
						repaired = true
			# A loadout that stopped being consistent (rules changed): take
			# parts off, last slot first, until it is.
			var order := catalog.slots.duplicate()
			order.reverse()
			for slot: StringName in order:
				if catalog.loadout_problems(id, loadout).is_empty():
					break
				if loadout.erase(slot):
					repaired = true
			_bikes[id] = {"parts": owned, "loadout": loadout}
	if not _bikes.has(BikeData.STARTER_BIKE) and catalog.has_bike(BikeData.STARTER_BIKE):
		_bikes[BikeData.STARTER_BIKE] = {"parts": [] as Array[StringName], "loadout": {}}
		repaired = repaired or not section.is_empty()
	_active = StringName(str(section.get("active", "")))
	if not _bikes.has(_active):
		repaired = repaired or not section.is_empty()
		_active = BikeData.STARTER_BIKE
	if repaired or section.is_empty():
		_store()
	if _active != old_active:
		active_bike_changed.emit(_active)
	inventory_changed.emit()

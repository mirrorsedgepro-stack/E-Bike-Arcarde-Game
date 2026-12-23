class_name GarageCatalog
extends RefCounted
## Indexed, validated view of the roster (BikeData) and parts (PartData), plus
## the pure spec-building logic: preset spec + bike overrides + part deltas.
## No ownership, no cash, no save data - that is Garage (garage.gd).
##
## Spec dictionaries have the shape of EBikeBody3D.get_spec(); field paths are
## "bike_mass" or "section.field" (sections: geo, front_susp, rear_susp,
## front_wheel, rear_wheel, power, rider, assist). Keys this code does not know
## (fields added to the core later) pass through untouched.

const OPS: PackedStringArray = ["set", "add", "mul"]
const MASS_KEYS: PackedStringArray = ["sprung", "front_unsprung", "rear_unsprung"]
## Enum-valued spec fields: only "set" with an in-range int makes sense.
const ENUM_FIELDS := {
	"front_wheel.tire": 3, "rear_wheel.tire": 3, "power.drive": 2,
}
const DRIVE_NAMES := {"hub": 0, "mid": 1}
const PRESET_COUNT := 4

static var _preset_cache: Dictionary = {}

var bikes: Dictionary = {}                 # StringName -> def (stock merged in)
var bike_order: Array[StringName] = []     # catalog order (tier, then price)
var parts: Dictionary = {}                 # StringName -> def (masses normalised)
var part_order: Array[StringName] = []
var slots: Array[StringName] = []
var limits: Dictionary = {}
var load_errors: PackedStringArray = []


static func load_default() -> GarageCatalog:
	return GarageCatalog.new(roster_rows(), PartData.PARTS, BikeData.TIER_STOCK,
			PartData.SLOTS, PartData.SPEC_LIMITS)


## BikeData.BIKES plus the optional BikeData.MODEL_BIKES whose user model is
## installed (BikeVisuals.model_available), merged in by tier, then price.
## A fresh clone has no models: the result is exactly BikeData.BIKES.
static func roster_rows() -> Array:
	var rows: Array = BikeData.BIKES.duplicate()
	for extra: Dictionary in BikeData.MODEL_BIKES:
		if not BikeVisuals.model_available(str(extra.get("model", ""))):
			continue
		var at := rows.size()
		for i in rows.size():
			var row: Dictionary = rows[i]
			if int(row.tier) > int(extra.tier) or (int(row.tier) == int(extra.tier) and int(row.price) > int(extra.price)):
				at = i
				break
		rows.insert(at, extra)
	return rows


## Is `id` a roster bike that is merely not installed here (optional model)?
static func is_optional_bike(id: StringName) -> bool:
	for extra: Dictionary in BikeData.MODEL_BIKES:
		if extra.id == id:
			return true
	return false


func _init(bike_rows: Array, part_rows: Array, tier_stock: Dictionary,
		slot_order: Array, spec_limits: Dictionary) -> void:
	slots.assign(slot_order)
	limits = spec_limits
	for row: Dictionary in part_rows:
		var id := StringName(str(row.get("id", "")))
		if id == &"" or parts.has(id):
			load_errors.append("part id missing or duplicated: '%s'" % id)
			continue
		var def := row.duplicate(true)
		def["id"] = id
		def["slot"] = StringName(str(def.get("slot", "")))
		if def.has("mass"):
			def["mass"] = normalise_mass(def["mass"])
		if def.has("mass_delta"):
			def["mass_delta"] = normalise_mass(def["mass_delta"])
		parts[id] = def
		part_order.append(id)
	for row: Dictionary in bike_rows:
		var id := StringName(str(row.get("id", "")))
		if id == &"" or bikes.has(id):
			load_errors.append("bike id missing or duplicated: '%s'" % id)
			continue
		var def := row.duplicate(true)
		def["id"] = id
		var stock := {}
		var tier_defaults: Dictionary = tier_stock.get(def.get("tier", 0), {})
		var own: Dictionary = def.get("stock", {})
		for slot: StringName in slots:
			var comp: Dictionary = (tier_defaults.get(slot, tier_defaults.get(String(slot), {})) as Dictionary).duplicate(true)
			var over: Dictionary = own.get(slot, own.get(String(slot), {}))
			for key: String in over:
				comp[key] = over[key]
			if comp.has("mass"):
				comp["mass"] = normalise_mass(comp["mass"])
			stock[slot] = comp
		for slot: Variant in own:
			if not slots.has(StringName(str(slot))):
				load_errors.append("bike '%s': stock entry for unknown slot '%s'" % [id, slot])
		def["stock"] = stock
		var equiv: Array[StringName] = []
		for pid: Variant in def.get("stock_equiv", []):
			equiv.append(StringName(str(pid)))
		def["stock_equiv"] = equiv
		bikes[id] = def
		bike_order.append(id)


# ------------------------------------------------------------- lookups ------

func has_bike(id: StringName) -> bool:
	return bikes.has(id)


func has_part(id: StringName) -> bool:
	return parts.has(id)


func bike(id: StringName) -> Dictionary:
	return bikes.get(id, {})


func part(id: StringName) -> Dictionary:
	return parts.get(id, {})


## Part ids for `slot` that fit the bike (tier / frame rules), cheapest first.
## Parts identical to what the bike ships with are left out unless asked for.
func parts_for(bike_id: StringName, slot: StringName, include_stock_equivalent: bool = false) -> Array[StringName]:
	var out: Array[StringName] = []
	for pid in part_order:
		if parts[pid].slot == slot and static_refusal(bike_id, pid, include_stock_equivalent == false) == "":
			out.append(pid)
	out.sort_custom(func(a: StringName, b: StringName) -> bool:
		return int(parts[a].price) < int(parts[b].price))
	return out


## The component sitting in `slot`: the equipped catalog part, else the bike's
## stock component ({name, mass, attrs, flags}).
func component(bike_id: StringName, loadout: Dictionary, slot: StringName) -> Dictionary:
	var pid := loadout_part(loadout, slot)
	if pid != &"" and parts.has(pid):
		return parts[pid]
	return bike(bike_id).get("stock", {}).get(slot, {})


static func loadout_part(loadout: Dictionary, slot: StringName) -> StringName:
	var v: Variant = loadout.get(slot, loadout.get(String(slot), null))
	return StringName(str(v)) if v != null else &""


# ------------------------------------------------------- spec plumbing ------

## The native preset spec (cached; a fresh deep copy every call).
static func preset_spec(preset: int) -> Dictionary:
	if not _preset_cache.has(preset):
		if not ClassDB.class_exists(&"EBikeBody3D") or not ClassDB.can_instantiate(&"EBikeBody3D"):
			push_error("GarageCatalog: EBikeBody3D is not available (extension not loaded)")
			return {}
		var body: Object = ClassDB.instantiate(&"EBikeBody3D")
		body.set(&"preset", preset)
		var spec: Dictionary = body.call(&"get_spec")
		body.free()
		_preset_cache[preset] = spec.duplicate(true)
	return (_preset_cache[preset] as Dictionary).duplicate(true)


static func path_has(spec: Dictionary, path: String) -> bool:
	var dot := path.find(".")
	if dot < 0:
		return spec.has(path) and (spec[path] is float or spec[path] is int)
	var section: Variant = spec.get(path.substr(0, dot))
	if not (section is Dictionary):
		return false
	var v: Variant = (section as Dictionary).get(path.substr(dot + 1))
	return v is float or v is int


static func path_get(spec: Dictionary, path: String) -> Variant:
	var dot := path.find(".")
	if dot < 0:
		return spec.get(path)
	var section: Variant = spec.get(path.substr(0, dot))
	return (section as Dictionary).get(path.substr(dot + 1)) if section is Dictionary else null


static func path_set(spec: Dictionary, path: String, value: Variant) -> void:
	var dot := path.find(".")
	if dot < 0:
		spec[path] = value
		return
	var section: Variant = spec.get(path.substr(0, dot))
	if section is Dictionary:
		(section as Dictionary)[path.substr(dot + 1)] = value


## {sprung, front_unsprung, rear_unsprung} from a number (= sprung) or a dict.
static func normalise_mass(m: Variant) -> Dictionary:
	var out := {"sprung": 0.0, "front_unsprung": 0.0, "rear_unsprung": 0.0}
	if m is float or m is int:
		out["sprung"] = float(m)
	elif m is Dictionary:
		for key: String in MASS_KEYS:
			out[key] = float((m as Dictionary).get(key, 0.0))
	return out


## Mass the part adds at each location on this bike (part - stock for a
## replacement part, the part's own figures for an add-on).
func mass_change(bike_id: StringName, part_id: StringName) -> Dictionary:
	var p := part(part_id)
	if p.has("mass_delta"):
		return (p.mass_delta as Dictionary).duplicate()
	var out := normalise_mass(0.0)
	if p.has("mass"):
		var stock: Dictionary = bike(bike_id).get("stock", {}).get(p.slot, {})
		var stock_mass: Dictionary = stock.get("mass", normalise_mass(0.0))
		for key: String in MASS_KEYS:
			out[key] = float(p.mass[key]) - float(stock_mass[key])
	return out


## The complete delta of a part on a bike: its own ops, then the mass ops
## (bike_mass includes both unsprung masses, so it takes the total).
func resolved_ops(bike_id: StringName, part_id: StringName) -> Array:
	var ops: Array = (part(part_id).get("ops", []) as Array).duplicate(true)
	var dm := mass_change(bike_id, part_id)
	var total: float = dm.sprung + dm.front_unsprung + dm.rear_unsprung
	if not is_zero_approx(total):
		ops.append(["add", "bike_mass", total])
	if not is_zero_approx(dm.front_unsprung):
		ops.append(["add", "front_wheel.unsprung_mass", dm.front_unsprung])
	if not is_zero_approx(dm.rear_unsprung):
		ops.append(["add", "rear_wheel.unsprung_mass", dm.rear_unsprung])
	return ops


static func apply_ops(spec: Dictionary, ops: Array) -> void:
	for op: Array in ops:
		var path: String = op[1]
		if not path_has(spec, path):
			continue   # validated at load; a missing field is skipped, never invented
		var current: Variant = path_get(spec, path)
		var value: Variant = op[2]
		match op[0]:
			"set":
				path_set(spec, path, int(value) if ENUM_FIELDS.has(path) else float(value))
			"add":
				path_set(spec, path, float(current) + float(value))
			"mul":
				path_set(spec, path, float(current) * float(value))


## Spec of the bike before any part: preset + overrides (not yet finalised).
func stock_spec_raw(bike_id: StringName) -> Dictionary:
	var def := bike(bike_id)
	var spec := preset_spec(int(def.get("preset", 0)))
	var overrides: Dictionary = def.get("overrides", {})
	for path: String in overrides:
		if path_has(spec, path):
			path_set(spec, path, overrides[path])
	return spec


## preset spec + bike overrides + the loadout's parts in slot order + derived
## values and sanity clamps. `clamped` (optional) receives the paths that hit
## a limit. Deterministic: the same loadout always gives the same spec.
func build_spec(bike_id: StringName, loadout: Dictionary = {}, clamped: Array = []) -> Dictionary:
	var def := bike(bike_id)
	if def.is_empty():
		return {}
	var spec := stock_spec_raw(bike_id)
	if spec.is_empty():
		return {}
	for slot in slots:
		var pid := loadout_part(loadout, slot)
		if pid != &"" and parts.has(pid) and parts[pid].slot == slot:
			apply_ops(spec, resolved_ops(bike_id, pid))
	_finalise(spec, preset_spec(int(def.preset)), clamped)
	spec["name"] = def.get("name", String(bike_id))
	# Rider assists are a difficulty setting, not a property of the bike:
	# leave them out so set_spec() keeps whatever the game has chosen.
	spec.erase("assist")
	return spec


func _finalise(spec: Dictionary, base: Dictionary, clamped: Array) -> void:
	# Range clamps ("*_wheel.x" / "*_susp.x" cover both ends).
	for key: String in limits:
		var range_: Array = limits[key]
		var paths: PackedStringArray = [key]
		if key.begins_with("*"):
			paths = ["front" + key.substr(1), "rear" + key.substr(1)]
		for path in paths:
			if not path_has(spec, path):
				continue
			var v: float = path_get(spec, path)
			var c := clampf(v, float(range_[0]), float(range_[1]))
			if not is_equal_approx(c, v):
				clamped.append(path)
				path_set(spec, path, int(c) if ENUM_FIELDS.has(path) else c)
	# The wheels cannot outweigh the bike they are bolted to.
	var unsprung: float = float(spec.front_wheel.unsprung_mass) + float(spec.rear_wheel.unsprung_mass)
	var floor_mass := unsprung / PartData.MAX_UNSPRUNG_FRACTION
	if float(spec.bike_mass) < floor_mass:
		spec["bike_mass"] = floor_mass
		clamped.append("bike_mass")
	# Derived: keep the tail scrape point where the preset put it relative to
	# the rear axle when wheelbase / weight bias / rear radius changed
	# (mirrors place_tail() in native/core/src/presets.cpp).
	var bg: Dictionary = base.geo
	var g: Dictionary = spec.geo
	var behind_axle: float = float(bg.tail_z) - float(bg.wheelbase) * (1.0 - float(bg.com_rear_bias))
	g["tail_z"] = float(g.wheelbase) * (1.0 - float(g.com_rear_bias)) + behind_axle
	g["tail_y"] = float(bg.tail_y) + (float(spec.rear_wheel.radius) - float(base.rear_wheel.radius))


# -------------------------------------------------------- compatibility -----

## Why this part can never go on this bike ("" = it can). Tier / bike / frame
## rules only; loadout-dependent rules are in loadout_problems().
func static_refusal(bike_id: StringName, part_id: StringName, check_equiv: bool = true) -> String:
	var def := bike(bike_id)
	var p := part(part_id)
	if def.is_empty():
		return "Unknown bike"
	if p.is_empty():
		return "Unknown part"
	if not (p.get("tiers", []) as Array).has(int(def.tier)):
		return "Does not fit tier %d bikes" % int(def.tier)
	var whitelist: Array = p.get("bikes", [])
	if not whitelist.is_empty() and not whitelist.has(bike_id) and not whitelist.has(String(bike_id)):
		return "Not made for the %s" % def.name
	var tags: Array = def.get("tags", [])
	for tag: String in p.get("needs_tags", []):
		if not tags.has(tag):
			return "Needs a %s frame" % tag
	for tag: String in p.get("not_tags", []):
		if tags.has(tag):
			return "Does not fit a %s frame" % tag
	if check_equiv and (def.stock_equiv as Array).has(part_id):
		return "Same as the part the %s ships with" % def.name
	return ""


## Rules that depend on the whole build. Empty = the loadout is consistent.
## `candidate` only tunes the wording (the part being bought / fitted).
func loadout_problems(bike_id: StringName, loadout: Dictionary, candidate: StringName = &"") -> PackedStringArray:
	var problems: PackedStringArray = []
	var spec := build_spec(bike_id, loadout)
	if spec.is_empty():
		problems.append("Unknown bike")
		return problems
	# 1. The controller must be rated for the pack voltage.
	var volts: float = spec.power.pack_voltage_nominal
	var ctrl := component(bike_id, loadout, &"controller")
	var rated: float = (ctrl.get("attrs", {}) as Dictionary).get("max_voltage", 0.0)
	if volts > rated + 0.01:
		if candidate != &"" and part(candidate).get("slot", &"") == &"controller":
			problems.append("Rated to %d V, but the fitted battery is %d V" % [roundi(rated), roundi(volts)])
		else:
			problems.append("Needs a controller rated for %d V - the %s is rated to %d V" % [
					roundi(volts), ctrl.get("name", "controller"), roundi(rated)])
	# 2. Parts that need a particular drive type (sprockets need a chain).
	var drive: int = spec.power.drive
	for slot in slots:
		var pid := loadout_part(loadout, slot)
		if pid == &"" or not parts.has(pid):
			continue
		var want: String = parts[pid].get("drive", "")
		if want == "" or DRIVE_NAMES.get(want, -1) == drive:
			continue
		var need := "a mid-drive motor" if want == "mid" else "a hub motor"
		var have := "a direct-drive hub" if drive == 0 else "a mid-drive"
		if pid == candidate or candidate == &"":
			problems.append("%s needs %s - this build has %s" % [parts[pid].name, need, have])
		else:
			problems.append("The fitted %s needs %s - remove it first" % [parts[pid].name, need])
	return problems


func flags_for(bike_id: StringName, loadout: Dictionary) -> Dictionary:
	var flags := {}
	for slot in slots:
		var f: Dictionary = component(bike_id, loadout, slot).get("flags", {})
		for key: Variant in f:
			flags[StringName(str(key))] = f[key]
	return flags


## {frame, rider, accent, pattern, wrap}: the wrap's colours over the bike's paint.
func cosmetics_for(bike_id: StringName, loadout: Dictionary) -> Dictionary:
	var paint: Dictionary = bike(bike_id).get("paint", {})
	var out := {
		"frame": Color.html(paint.get("frame", "#808080")),
		"rider": Color.html(paint.get("rider", "#26335c")),
		"accent": Color.html(paint.get("frame", "#808080")).darkened(0.4),
		"pattern": "factory",
		"wrap": &"",
	}
	var wrap := loadout_part(loadout, &"wrap")
	if wrap != &"" and parts.has(wrap):
		var c: Dictionary = parts[wrap].get("cosmetic", {})
		out["frame"] = Color.html(c.get("frame", paint.get("frame", "#808080")))
		out["accent"] = Color.html(c.get("accent", "#202020"))
		out["pattern"] = c.get("pattern", "solid")
		out["wrap"] = wrap
	return out


# ------------------------------------------------------------ validation ----

## Every problem in the catalog. Empty = good. Garage refuses to start on a
## non-empty result (fail loudly: a typo in a field path must not ship).
func validate() -> PackedStringArray:
	var e: PackedStringArray = load_errors.duplicate()
	var reference := preset_spec(0)
	if reference.is_empty():
		e.append("EBikeBody3D extension not available: cannot validate field paths")
		return e

	# Every slot belongs to exactly one shop category.
	var seen_slots := {}
	for cat: Dictionary in PartData.CATEGORIES:
		for slot: StringName in cat.slots:
			if seen_slots.has(slot):
				e.append("slot '%s' is in two categories" % slot)
			seen_slots[slot] = true
			if not slots.has(slot):
				e.append("category '%s' lists unknown slot '%s'" % [cat.id, slot])
	for slot in slots:
		if not seen_slots.has(slot):
			e.append("slot '%s' is in no category" % slot)

	for pid in part_order:
		_validate_part(pid, reference, e)
	if not bikes.has(BikeData.STARTER_BIKE):
		e.append("starter bike '%s' is not in the roster" % BikeData.STARTER_BIKE)
	elif int(bikes[BikeData.STARTER_BIKE].get("price", -1)) != 0:
		e.append("starter bike must be free")
	for bid in bike_order:
		_validate_bike(bid, e)
	if not e.is_empty():
		return e   # the cross checks below assume well-formed rows

	# Cross checks: each part fits something, and no single part pushes a
	# stock bike outside the sanity limits.
	for pid in part_order:
		var fits := 0
		for bid in bike_order:
			if static_refusal(bid, pid, false) != "":
				continue
			fits += 1
			var alone := {parts[pid].slot: pid}
			if not loadout_problems(bid, alone).is_empty():
				continue   # cannot be fitted on its own (needs another part first)
			var clamped: Array = []
			build_spec(bid, alone, clamped)
			if not clamped.is_empty():
				e.append("part '%s' on bike '%s' leaves the spec limits: %s" % [pid, bid, ", ".join(clamped)])
		if fits == 0:
			e.append("part '%s' fits no bike" % pid)
	return e


func _validate_part(pid: StringName, reference: Dictionary, e: PackedStringArray) -> void:
	var p: Dictionary = parts[pid]
	var where := "part '%s'" % pid
	if not slots.has(p.slot):
		e.append("%s: unknown slot '%s'" % [where, p.slot])
	if str(p.get("name", "")) == "":
		e.append("%s: no name" % where)
	if not (p.get("price") is int) or int(p.price) <= 0:
		e.append("%s: price must be a positive int" % where)
	var tiers: Variant = p.get("tiers")
	if not (tiers is Array) or (tiers as Array).is_empty():
		e.append("%s: 'tiers' must be a non-empty array" % where)
	else:
		for t: Variant in tiers:
			if not (t is int) or t < 1 or t > 4:
				e.append("%s: bad tier %s" % [where, t])
	for bid: Variant in p.get("bikes", []):
		if not bikes.has(StringName(str(bid))):
			e.append("%s: whitelists unknown bike '%s'" % [where, bid])
	for key: String in ["needs_tags", "not_tags"]:
		for tag: Variant in p.get(key, []):
			if not PartData.KNOWN_TAGS.has(str(tag)):
				e.append("%s: unknown tag '%s'" % [where, tag])
	if p.has("level") and (not (p.level is int) or int(p.level) < 1 or int(p.level) > 50):
		e.append("%s: 'level' must be an int 1..50" % where)
	if p.has("drive") and not DRIVE_NAMES.has(p.drive):
		e.append("%s: drive must be 'hub' or 'mid'" % where)
	for flag: Variant in (p.get("flags", {}) as Dictionary):
		if not PartData.KNOWN_FLAGS.has(StringName(str(flag))):
			e.append("%s: unknown flag '%s'" % [where, flag])

	if p.slot == &"wrap":
		if not (p.get("cosmetic") is Dictionary) or not Color.html_is_valid(str(p.cosmetic.get("frame", ""))):
			e.append("%s: wrap needs cosmetic.frame as '#rrggbb'" % where)
		if not (p.get("ops", []) as Array).is_empty() or p.has("mass") or p.has("mass_delta"):
			e.append("%s: wraps are cosmetic only (no ops, no mass)" % where)
		return

	if not (p.get("ops") is Array):
		e.append("%s: no 'ops' array" % where)
		return
	if p.has("mass") == p.has("mass_delta"):
		e.append("%s: needs exactly one of 'mass' (replaces stock) or 'mass_delta' (add-on)" % where)
	if p.has("mass"):
		for key: String in MASS_KEYS:
			if float(p.mass[key]) < 0.0:
				e.append("%s: negative absolute mass" % where)
	if p.slot == &"controller" and not (p.get("attrs", {}) as Dictionary).has("max_voltage"):
		e.append("%s: controllers need attrs.max_voltage" % where)
	for op: Variant in p.ops:
		if not (op is Array) or (op as Array).size() != 3:
			e.append("%s: op must be [op, path, value]: %s" % [where, op])
			continue
		var kind: Variant = op[0]
		var path: Variant = op[1]
		var value: Variant = op[2]
		if not (kind is String) or not OPS.has(kind):
			e.append("%s: unknown operation '%s'" % [where, kind])
		if not (path is String) or not path_has(reference, path):
			e.append("%s: unknown spec field '%s'" % [where, path])
			continue
		if not (value is float or value is int) or not is_finite(float(value)):
			e.append("%s: value for '%s' is not a finite number" % [where, path])
			continue
		if ENUM_FIELDS.has(path):
			if kind != "set" or not (value is int) or value < 0 or value >= int(ENUM_FIELDS[path]):
				e.append("%s: '%s' is an enum - use set with an int in range" % [where, path])
		elif path == "bike_mass" or path.ends_with(".unsprung_mass"):
			e.append("%s: do not write '%s' in ops - declare 'mass' / 'mass_delta'" % [where, path])
		elif kind == "mul" and float(value) <= 0.0:
			e.append("%s: mul by %s on '%s'" % [where, value, path])


func _validate_bike(bid: StringName, e: PackedStringArray) -> void:
	var def: Dictionary = bikes[bid]
	var where := "bike '%s'" % bid
	if str(def.get("name", "")) == "":
		e.append("%s: no name" % where)
	if not (def.get("tier") is int) or int(def.tier) < 1 or int(def.tier) > 4:
		e.append("%s: tier must be 1..4" % where)
		return
	if not (def.get("preset") is int) or int(def.preset) < 0 or int(def.preset) >= PRESET_COUNT:
		e.append("%s: preset must be 0..%d" % [where, PRESET_COUNT - 1])
		return
	if not (def.get("price") is int) or int(def.price) < 0:
		e.append("%s: price must be an int >= 0" % where)
	for tag: Variant in def.get("tags", []):
		if not PartData.KNOWN_TAGS.has(str(tag)):
			e.append("%s: unknown tag '%s'" % [where, tag])
	var paint: Dictionary = def.get("paint", {})
	for key: String in ["frame", "rider"]:
		if not Color.html_is_valid(str(paint.get(key, ""))):
			e.append("%s: paint.%s must be '#rrggbb'" % [where, key])
	var base := preset_spec(int(def.preset))
	var overrides: Dictionary = def.get("overrides", {})
	for path: Variant in overrides:
		if not (path is String) or not path_has(base, path):
			e.append("%s: override of unknown spec field '%s'" % [where, path])
			continue
		var v: Variant = overrides[path]
		if not (v is float or v is int) or not is_finite(float(v)):
			e.append("%s: override '%s' is not a finite number" % [where, path])
		elif ENUM_FIELDS.has(path) and (not (v is int) or v < 0 or v >= int(ENUM_FIELDS[path])):
			e.append("%s: override '%s' is an enum - int in range" % [where, path])
	for slot in slots:
		var comp: Dictionary = def.stock.get(slot, {})
		if comp.is_empty() or not comp.has("mass") or str(comp.get("name", "")) == "":
			e.append("%s: no stock component (name + mass) for slot '%s'" % [where, slot])
			continue
		for key: String in MASS_KEYS:
			if float(comp.mass[key]) < 0.0:
				e.append("%s: negative stock mass in slot '%s'" % [where, slot])
		for flag: Variant in (comp.get("flags", {}) as Dictionary):
			if not PartData.KNOWN_FLAGS.has(StringName(str(flag))):
				e.append("%s: unknown flag '%s' on stock %s" % [where, flag, slot])
	var ctrl: Dictionary = def.stock.get(&"controller", {})
	if not (ctrl.get("attrs", {}) as Dictionary).has("max_voltage"):
		e.append("%s: stock controller needs attrs.max_voltage" % where)
	if not ((ctrl.get("flags", {}) as Dictionary).get("power_maps") is Array):
		e.append("%s: stock controller needs flags.power_maps" % where)
	for pid: StringName in def.stock_equiv:
		if not parts.has(pid):
			e.append("%s: stock_equiv lists unknown part '%s'" % [where, pid])
		elif static_refusal(bid, pid, false) != "":
			e.append("%s: stock_equiv part '%s' does not even fit this bike" % [where, pid])
	# The bike as it ships must be a consistent, in-limits build.
	var clamped: Array = []
	var spec := build_spec(bid, {}, clamped)
	if not clamped.is_empty():
		e.append("%s: stock spec leaves the limits: %s" % [where, ", ".join(clamped)])
	for problem in loadout_problems(bid, {}):
		e.append("%s: incompatible as shipped: %s" % [where, problem])
	# Stock unsprung masses must be able to give up the stock components.
	var front_stock := 0.0
	var rear_stock := 0.0
	for slot in slots:
		var m: Dictionary = def.stock.get(slot, {}).get("mass", normalise_mass(0.0))
		front_stock += float(m.front_unsprung)
		rear_stock += float(m.rear_unsprung)
	if not spec.is_empty():
		if front_stock > float(spec.front_wheel.unsprung_mass) or rear_stock > float(spec.rear_wheel.unsprung_mass):
			e.append("%s: stock components outweigh the wheel they sit in" % where)

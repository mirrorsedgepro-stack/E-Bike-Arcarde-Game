extends SceneTree
## Headless logic test for the roster, parts catalog and Garage node.
##
##   godot --headless --path game --import        # once, builds the class cache
##   godot --headless --path game -s res://tests/garage_logic_test.gd
##
## Exit code 0 = all cases passed, 1 = at least one failed. Uses a scratch
## save file (user://test_garage.json) so the real save is never touched.

const SAVE_PATH := "user://test_garage.json"
const TOL := 1e-9

var _failures: PackedStringArray = []
var _checks := 0
var _save: Node
var _wallet: Node
var _garage: Garage
var _catalog: GarageCatalog


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_save = root.get_node_or_null(^"/root/SaveGame")
	_wallet = root.get_node_or_null(^"/root/Wallet")
	if _save == null or _wallet == null:
		print("garage_logic_test: FAIL - SaveGame / Wallet autoloads missing")
		quit(1)
		return
	_save.use_path(SAVE_PATH)   # FIRST: nothing below may touch the real save

	_catalog = GarageCatalog.load_default()
	_case("catalog validates", _test_catalog_validates)
	_case("validation fails loudly on bad data", _test_validation_negative)
	_case("every bike spec is accepted by EBikeBody3D and round-trips", _test_specs_roundtrip)
	_case("part deltas land on the intended fields", _test_part_deltas)
	_case("mass bookkeeping", _test_mass_bookkeeping)

	Garage.default_level_gates = false   # cash / fit rules only; the level gates have their own test (progression_test.gd)
	_garage = Garage.new()
	_garage.name = "Garage"
	root.add_child(_garage)
	_case("fresh garage", _test_fresh)
	_case("incompatible / unaffordable purchases are refused", _test_refusals)
	_case("buying deducts the exact price", _test_buying)
	_case("equip changes the built spec; remove restores it bit-identically", _test_equip)
	_case("loadout rules (voltage, drive type)", _test_loadout_rules)
	_case("selling", _test_selling)
	_case("flags and cosmetics", _test_flags)
	_case("stats are monotonic in the right direction", _test_stats)
	_case("apply_to_bike", _test_apply)
	_case("persistence across a SaveGame reload", _test_persistence)
	_case("load tolerates unknown / removed ids", _test_tolerant_load)

	# Leave no scratch file behind (and nothing dirty for the autoload to flush).
	_garage.queue_free()
	_save.save_file()
	for path: String in [SAVE_PATH, SAVE_PATH + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)

	if _failures.is_empty():
		print("garage_logic_test: PASS (%d checks)" % _checks)
		quit(0)
	else:
		print("garage_logic_test: FAIL (%d of %d checks)" % [_failures.size(), _checks])
		for line in _failures:
			print("  - " + line)
		quit(1)


# ------------------------------------------------------------- harness ------

var _current := ""

func _case(title: String, body: Callable) -> void:
	_current = title
	var before := _failures.size()
	body.call()
	print("[%s] %s" % ["ok" if _failures.size() == before else "FAIL", title])


func _check(ok: bool, what: String) -> bool:
	_checks += 1
	if not ok:
		_failures.append("%s: %s" % [_current, what])
	return ok


func _near(a: float, b: float, tol: float = 1e-6) -> bool:
	return absf(a - b) <= tol * maxf(1.0, maxf(absf(a), absf(b)))


func _cash() -> int:
	return _wallet.cash


## Stands in for the bike's GrindController (the garage's part hook).
class PegStub:
	extends Node
	var friction := -1.0
	var calls := 0

	func set_part_friction_multiplier(multiplier: float) -> void:
		friction = multiplier
		calls += 1


func _new_body() -> Object:
	return ClassDB.instantiate(&"EBikeBody3D")


## Flat {"section.field": number} view of a spec.
func _flatten(spec: Dictionary) -> Dictionary:
	var out := {}
	for key: String in spec:
		var v: Variant = spec[key]
		if v is Dictionary:
			for sub: String in v:
				if v[sub] is float or v[sub] is int:
					out["%s.%s" % [key, sub]] = v[sub]
		elif v is float or v is int:
			out[key] = v
	return out


# --------------------------------------------------------------- cases ------

func _test_catalog_validates() -> void:
	var errors := _catalog.validate()
	_check(errors.is_empty(), "catalog errors: " + "; ".join(errors))
	_check(_catalog.bike_order.size() >= 8, "only %d bikes" % _catalog.bike_order.size())
	var tiers := {}
	for id in _catalog.bike_order:
		tiers[int(_catalog.bike(id).tier)] = true
	_check(tiers.size() == 4, "roster does not cover four tiers")
	_check(int(_catalog.bike(BikeData.STARTER_BIKE).price) == 0, "starter is not free")
	# every category offers something
	for cat: Dictionary in PartData.CATEGORIES:
		var count := 0
		for pid in _catalog.part_order:
			if (cat.slots as Array).has(_catalog.part(pid).slot):
				count += 1
		_check(count > 0, "category %s is empty" % cat.id)
	# prices rise through the roster
	var last := -1
	for id in _catalog.bike_order:
		_check(int(_catalog.bike(id).price) > last, "bike prices not ascending at %s" % id)
		last = int(_catalog.bike(id).price)


func _bad_catalog(bikes: Array, parts: Array) -> PackedStringArray:
	return GarageCatalog.new(bikes, parts, BikeData.TIER_STOCK, PartData.SLOTS, PartData.SPEC_LIMITS).validate()


func _test_validation_negative() -> void:
	var bikes: Array = BikeData.BIKES.duplicate(true)
	var parts: Array = PartData.PARTS.duplicate(true)
	_check(_bad_catalog(bikes, parts).is_empty(), "a plain copy of the catalog should validate")

	var p: Array = parts.duplicate(true)
	p[0].ops.append(["set", "power.pack_voltage_nominall", 60.0])
	_check("unknown spec field" in "\n".join(_bad_catalog(bikes, p)), "typo in a field path not caught")

	p = parts.duplicate(true)
	p[0].ops.append(["divide", "power.pack_capacity_ah", 2.0])
	_check("unknown operation" in "\n".join(_bad_catalog(bikes, p)), "unknown op not caught")

	p = parts.duplicate(true)
	p[0].ops.append(["add", "bike_mass", 3.0])
	_check("declare 'mass'" in "\n".join(_bad_catalog(bikes, p)), "hand-written mass op not caught")

	p = parts.duplicate(true)
	p[0]["slot"] = &"turbo"
	_check("unknown slot" in "\n".join(_bad_catalog(bikes, p)), "unknown slot not caught")

	p = parts.duplicate(true)
	p.append(p[0].duplicate(true))
	_check("duplicated" in "\n".join(_bad_catalog(bikes, p)), "duplicate id not caught")

	p = parts.duplicate(true)
	p[0]["tiers"] = []
	_check("tiers" in "\n".join(_bad_catalog(bikes, p)), "empty tier list not caught")

	p = parts.duplicate(true)
	p[0].ops.append(["set", "power.pack_resistance", 50.0])
	_check("leaves the spec limits" in "\n".join(_bad_catalog(bikes, p)), "out-of-range part not caught")

	var b: Array = bikes.duplicate(true)
	b[0].overrides["power.pack_voltage_nominal"] = 72.0   # stock controller is 52 V
	_check("incompatible as shipped" in "\n".join(_bad_catalog(b, parts)), "incompatible default loadout not caught")

	b = bikes.duplicate(true)
	b[0].overrides["geo.wheelbasee"] = 1.2
	_check("override of unknown spec field" in "\n".join(_bad_catalog(b, parts)), "bad override path not caught")

	b = bikes.duplicate(true)
	b[1]["preset"] = 9
	_check("preset must be" in "\n".join(_bad_catalog(b, parts)), "bad preset not caught")


func _test_specs_roundtrip() -> void:
	var body := _new_body()
	if not _check(body != null, "EBikeBody3D cannot be instantiated"):
		return
	for id in _catalog.bike_order:
		var def := _catalog.bike(id)
		var builds: Array[Dictionary] = [{}]
		for pid in _catalog.part_order:
			var alone := {_catalog.part(pid).slot: pid}
			if _catalog.static_refusal(id, pid, false) == "" and _catalog.loadout_problems(id, alone).is_empty():
				builds.append(alone)
		for loadout in builds:
			var clamped: Array = []
			var spec := _catalog.build_spec(id, loadout, clamped)
			var label := "%s %s" % [id, loadout.values()]
			_check(clamped.is_empty(), "%s clamps %s" % [label, clamped])
			body.set(&"preset", int(def.preset))
			body.call(&"set_spec", spec)
			var back: Dictionary = body.call(&"get_spec")
			var want := _flatten(spec)
			var got := _flatten(back)
			var bad := PackedStringArray()
			for path: String in want:
				if not got.has(path) or not _near(float(got[path]), float(want[path]), TOL):
					bad.append("%s %s->%s" % [path, want[path], got.get(path)])
				elif not is_finite(float(got[path])):
					bad.append(path + " not finite")
			_check(bad.is_empty(), "%s does not round-trip: %s" % [label, ", ".join(bad)])
			if loadout.is_empty():
				_check(back.name == def.name, "%s: spec name is '%s'" % [id, back.name])
				_check(_near(body.get(&"mass"), float(spec.bike_mass) + float(spec.rider.mass), 1e-6),
						"%s: body mass %.2f != bike + rider %.2f" % [id, body.get(&"mass"), float(spec.bike_mass) + float(spec.rider.mass)])
	body.free()


func _test_part_deltas() -> void:
	for id in _catalog.bike_order:
		var base := _flatten(_catalog.build_spec(id, {}))
		for pid in _catalog.part_order:
			var part := _catalog.part(pid)
			var alone := {part.slot: pid}
			if _catalog.static_refusal(id, pid, false) != "" or not _catalog.loadout_problems(id, alone).is_empty():
				continue
			var built := _flatten(_catalog.build_spec(id, alone))
			# expected: replay the resolved ops on the stock values
			var expected := base.duplicate()
			var touched := {}
			for op: Array in _catalog.resolved_ops(id, pid):
				var path: String = op[1]
				touched[path] = true
				match op[0]:
					"set": expected[path] = op[2]
					"add": expected[path] = float(expected[path]) + float(op[2])
					"mul": expected[path] = float(expected[path]) * float(op[2])
			for path: String in base:
				if path == "geo.tail_y" or path == "geo.tail_z":
					continue   # derived from the geometry
				if touched.has(path):
					_check(_near(float(built[path]), float(expected[path]), 1e-9),
							"%s + %s: %s is %s, expected %s" % [id, pid, path, built[path], expected[path]])
				else:
					_check(built[path] == base[path], "%s + %s: untouched field %s changed" % [id, pid, path])
			if part.slot != &"wrap":
				_check(not touched.is_empty() or (part.get("flags", {}) as Dictionary).size() > 0,
						"%s + %s: part does nothing" % [id, pid])
			else:
				_check(touched.is_empty(), "wrap %s changes physics" % pid)


## Independent of GarageCatalog.mass_change(): straight from the data rows.
func _raw_mass(m: Variant) -> Array:
	if m is Dictionary:
		return [float(m.get("sprung", 0.0)), float(m.get("front_unsprung", 0.0)), float(m.get("rear_unsprung", 0.0))]
	return [float(m), 0.0, 0.0] if m != null else [0.0, 0.0, 0.0]


func _raw_stock_mass(bike_row: Dictionary, slot: StringName) -> Array:
	var own: Dictionary = bike_row.get("stock", {})
	if own.has(String(slot)) and (own[String(slot)] as Dictionary).has("mass"):
		return _raw_mass(own[String(slot)].mass)
	return _raw_mass(BikeData.TIER_STOCK[bike_row.tier][String(slot)].mass)


func _test_mass_bookkeeping() -> void:
	var part_rows := {}
	for row: Dictionary in PartData.PARTS:
		part_rows[row.id] = row
	for bike_row: Dictionary in BikeData.BIKES:
		var id: StringName = bike_row.id
		var base := _catalog.build_spec(id, {})
		# 1. every part alone
		var stack := {}
		var stack_delta := [0.0, 0.0, 0.0]
		for pid in _catalog.part_order:
			var row: Dictionary = part_rows[pid]
			if _catalog.static_refusal(id, pid, false) != "" or row.slot == &"wrap":
				continue
			var delta: Array
			if row.has("mass"):
				var pm := _raw_mass(row.mass)
				var sm := _raw_stock_mass(bike_row, row.slot)
				delta = [pm[0] - sm[0], pm[1] - sm[1], pm[2] - sm[2]]
			else:
				delta = _raw_mass(row.mass_delta)
			var alone := {row.slot: pid}
			if not _catalog.loadout_problems(id, alone).is_empty():
				continue
			var spec := _catalog.build_spec(id, alone)
			var total: float = delta[0] + delta[1] + delta[2]
			_check(_near(float(spec.bike_mass) - float(base.bike_mass), total, 1e-9),
					"%s + %s: bike_mass moved %.3f kg, parts say %.3f" % [id, pid, float(spec.bike_mass) - float(base.bike_mass), total])
			_check(_near(float(spec.front_wheel.unsprung_mass) - float(base.front_wheel.unsprung_mass), delta[1], 1e-9),
					"%s + %s: front unsprung delta wrong" % [id, pid])
			_check(_near(float(spec.rear_wheel.unsprung_mass) - float(base.rear_wheel.unsprung_mass), delta[2], 1e-9),
					"%s + %s: rear unsprung delta wrong" % [id, pid])
			# 2. build a full stack: the most expensive compatible part per slot
			var trial := stack.duplicate()
			trial[row.slot] = pid
			if _catalog.loadout_problems(id, trial).is_empty():
				if stack.has(row.slot):
					continue   # keep the first one that fitted; one per slot
				stack = trial
				for i in 3:
					stack_delta[i] += delta[i]
		var clamped: Array = []
		var full := _catalog.build_spec(id, stack, clamped)
		if clamped.has("bike_mass") or clamped.has("front_wheel.unsprung_mass") or clamped.has("rear_wheel.unsprung_mass"):
			continue
		_check(stack.size() >= 6, "%s: stack only has %d parts" % [id, stack.size()])
		_check(_near(float(full.bike_mass) - float(base.bike_mass), stack_delta[0] + stack_delta[1] + stack_delta[2], 1e-9),
				"%s: stacked bike_mass does not add up (%d parts)" % [id, stack.size()])
		_check(_near(float(full.rear_wheel.unsprung_mass) - float(base.rear_wheel.unsprung_mass), stack_delta[2], 1e-9),
				"%s: stacked rear unsprung mass does not add up" % id)
	# The physical direction: a hub motor is unsprung, a mid-drive is not.
	var hub := _catalog.build_spec(&"yakka_1000", {})
	var mid := _catalog.build_spec(&"yakka_1000", {&"motor": &"motor_t1_mid"})
	_check(_near(float(hub.rear_wheel.unsprung_mass) - float(mid.rear_wheel.unsprung_mass), 6.5, 1e-9),
			"mid-drive kit should take the 6.5 kg hub out of the rear wheel")
	_check(int(mid.power.drive) == 1 and int(hub.power.drive) == 0, "drive type not switched")
	var big_hub := _catalog.build_spec(&"quokka_lx6", {&"motor": &"motor_t2_hub"})
	var stock_mid := _catalog.build_spec(&"quokka_lx6", {})
	_check(_near(float(big_hub.rear_wheel.unsprung_mass) - float(stock_mid.rear_wheel.unsprung_mass), 13.5, 1e-9),
			"hub motor mass must land on the rear wheel")
	_check(_near(float(big_hub.bike_mass) - float(stock_mid.bike_mass), 13.5 - 7.0, 1e-9), "hub swap total mass wrong")
	var heavy := _catalog.build_spec(&"southerly_20", {&"battery": &"batt_84v65", &"controller": &"ctrl_m_450"})
	var stock := _catalog.build_spec(&"southerly_20", {})
	_check(float(heavy.bike_mass) > float(stock.bike_mass) + 9.0, "a 30 kg pack must make the bike heavier")


func _test_fresh() -> void:
	_check(_garage.catalog_errors.is_empty(), "garage reports catalog errors")
	_check(root.get_tree().get_first_node_in_group(&"garage") == _garage, "not in group 'garage'")
	_check(_garage.get_owned_bikes() == [BikeData.STARTER_BIKE], "fresh garage should own only the starter: %s" % [_garage.get_owned_bikes()])
	_check(_garage.get_active_bike_id() == BikeData.STARTER_BIKE, "starter not active")
	_check(_cash() == 500, "scratch save should start with $500, has $%d" % _cash())
	_check(_save.get_section("garage").get("version") == Garage.SAVE_VERSION, "garage section not written")


func _refused(check: Dictionary, needle: String, what: String) -> void:
	_check(not check.ok, what + ": was allowed")
	_check(str(check.reason) != "", what + ": no reason given")
	_check(needle.to_lower() in str(check.reason).to_lower(), "%s: reason '%s' does not mention '%s'" % [what, check.reason, needle])


func _test_refusals() -> void:
	var s := BikeData.STARTER_BIKE
	var cash := _cash()
	# voltage: stock controller is rated to 52 V
	_refused(_garage.can_buy_part(s, &"batt_60v24"), "controller", "60 V pack on a 52 V controller")
	_check(not _garage.buy_part(s, &"batt_60v24"), "buy_part should fail")
	_check("controller" in _garage.last_refusal.to_lower(), "last_refusal not set: '%s'" % _garage.last_refusal)
	# tier
	_refused(_garage.can_buy_part(s, &"ctrl_m_350"), "tier", "tier-3 controller on a tier-1 bike")
	_check(not _garage.buy_part(s, &"ctrl_m_350"), "tier-3 controller bought")
	# drive type: no chain on a direct-drive hub
	_refused(_garage.can_buy_part(s, &"sprocket_short_1"), "mid-drive", "sprocket on a hub motor")
	_check(not _garage.buy_part(s, &"sprocket_short_1"), "sprocket bought for a hub bike")
	# hub motors only on tier 1-2 frames
	_check(_catalog.static_refusal(&"southerly_20", &"motor_t2_hub") != "", "hub motor offered on a tier-3 frame")
	_check(_catalog.static_refusal(&"thylacine_mx60", &"batt_84v65") != "", "LV pack offered on the HV apex")
	_check(_catalog.static_refusal(&"southerly_20", &"batt_hv_race") != "", "HV pack offered on a 72 V bike")
	# not owned
	_refused(_garage.can_buy_part(&"quokka_lx6", &"ctrl_m_150"), "first", "part for a bike you do not own")
	# identical to stock
	_refused(_garage.can_buy_part(&"yakka_1000", &"batt_48v20"), "first", "unowned bike")
	_check(_catalog.static_refusal(&"yakka_1000", &"batt_48v20") != "", "stock-equivalent part not refused")
	# cash
	_refused(_garage.can_buy_bike(&"yakka_1000"), "cash", "bike that costs more than the wallet")
	_check(not _garage.buy_bike(&"yakka_1000"), "overspent on a bike")
	_refused(_garage.can_buy_part(s, &"fork_t1_dc200"), "cash", "$640 fork with $500")
	_check(not _garage.buy_part(s, &"fork_t1_dc200"), "overspent on a part")
	_refused(_garage.can_buy_bike(&"no_such_bike"), "unknown", "unknown bike")
	_refused(_garage.can_buy_part(s, &"no_such_part"), "unknown", "unknown part")
	_check(not _garage.equip_part(s, &"batt_52v20"), "equipped a part that was never bought")
	_check(not _garage.set_active_bike(&"quokka_lx6"), "activated a bike that is not owned")
	# nothing above may have cost anything or changed ownership
	_check(_cash() == cash, "refused purchases changed the wallet: %d -> %d" % [cash, _cash()])
	_check(_garage.get_owned_bikes().size() == 1 and _garage.get_owned_parts(s).is_empty(), "refused purchases changed ownership")


func _test_buying() -> void:
	var s := BikeData.STARTER_BIKE
	var cash := _cash()
	var price: int = _catalog.part(&"batt_52v20").price
	_check(_garage.part_state(s, &"batt_52v20") == &"available", "state before buying")
	_check(_garage.buy_part(s, &"batt_52v20"), "could not buy the 52 V pack: " + _garage.last_refusal)
	_check(_cash() == cash - price, "paid %d, price is %d" % [cash - _cash(), price])
	_check(_garage.owns_part(s, &"batt_52v20"), "part not owned after buying")
	_check(_garage.part_state(s, &"batt_52v20") == &"owned", "state after buying")
	_check(not _garage.is_equipped(s, &"batt_52v20"), "buying must not fit the part")
	_refused(_garage.can_buy_part(s, &"batt_52v20"), "already", "buying the same part twice")
	_check(not _garage.buy_part(s, &"batt_52v20") and _cash() == cash - price, "second purchase went through")
	# cannot overspend with what is left ($60)
	_check(not _garage.buy_part(s, &"brake_t1_hyd180"), "bought a $160 part with $%d" % _cash())
	_check(_cash() == cash - price, "failed purchase changed the wallet")
	# exactly enough is enough
	_wallet.deposit(_catalog.part(&"brake_t1_hyd180").price - _cash(), "test")
	_check(_garage.buy_part(s, &"brake_t1_hyd180") and _cash() == 0, "could not spend the last dollar")
	_check(not _garage.buy_part(s, &"tire_t1_r_knobby") and _cash() == 0, "bought something with an empty wallet")
	# bikes
	_wallet.deposit(400000, "test")
	_check(_garage.buy_part(s, &"tire_t1_r_knobby"), "tyre: " + _garage.last_refusal)
	cash = _cash()
	_check(_garage.buy_bike(&"yakka_1000"), "could not buy a bike: " + _garage.last_refusal)
	_check(_cash() == cash - int(_catalog.bike(&"yakka_1000").price), "bike price not deducted exactly")
	_check(_garage.owns_bike(&"yakka_1000") and _garage.get_active_bike_id() == s, "buying must add but not activate")
	_check(not _garage.buy_bike(&"yakka_1000"), "bought the same bike twice")
	# parts are per bike
	_check(not _garage.owns_part(&"yakka_1000", &"batt_52v20"), "part ownership leaked between bikes")


func _test_equip() -> void:
	var s := BikeData.STARTER_BIKE
	var stock := _garage.build_spec(s)
	var events: Array = []
	var on_change := func(bike_id: StringName) -> void: events.append(bike_id)
	_garage.loadout_changed.connect(on_change)
	_check(_garage.equip_part(s, &"batt_52v20"), "equip failed: " + _garage.last_refusal)
	_check(events == [s], "loadout_changed not emitted once: %s" % [events])
	var built := _garage.build_spec(s)
	_check(_near(built.power.pack_voltage_nominal, 52.0), "voltage is %s after fitting the 52 V pack" % built.power.pack_voltage_nominal)
	_check(_near(built.power.pack_capacity_ah, 20.0), "capacity not applied")
	_check(_near(float(built.bike_mass) - float(stock.bike_mass), 6.0 - 3.8), "bike did not gain the heavier pack's 2.2 kg")
	_check(_garage.get_equipped(s, &"battery") == &"batt_52v20" and _garage.is_equipped(s, &"batt_52v20"), "get_equipped")
	_check(_garage.part_state(s, &"batt_52v20") == &"equipped", "part_state")
	_check(_garage.equip_part(s, &"tire_t1_r_knobby"), "second part")
	_check(int(_garage.build_spec(s).rear_wheel.tire) == 2, "tyre type not applied")
	# determinism + reversibility (ARCHITECTURE phase-2 acceptance 2)
	_check(_garage.build_spec(s).hash() == _garage.build_spec(s).hash(), "build_spec is not deterministic")
	_check(_garage.unequip_slot(s, &"battery") and _garage.unequip_slot(s, &"tire_rear"), "unequip failed")
	_check(_garage.build_spec(s) == stock, "removing every part does not restore the stock spec exactly")
	_check(_garage.get_loadout(s).is_empty(), "loadout not empty after removing everything")
	_check(_garage.owns_part(s, &"batt_52v20"), "removing a part must not sell it")
	_garage.loadout_changed.disconnect(on_change)

	# active bike
	var active_events: Array = []
	var on_active := func(id: StringName) -> void: active_events.append(id)
	_garage.active_bike_changed.connect(on_active)
	_check(_garage.set_active_bike(&"yakka_1000") and _garage.get_active_bike_id() == &"yakka_1000", "set_active_bike")
	_check(active_events == [&"yakka_1000"], "active_bike_changed not emitted")
	_check(_garage.set_active_bike(&"yakka_1000") and active_events.size() == 1, "re-selecting must not re-emit")
	_garage.active_bike_changed.disconnect(on_active)
	_garage.set_active_bike(s)


func _test_loadout_rules() -> void:
	var b := &"yakka_1000"
	# 72 V needs the 72 V controller first
	_check(not _garage.buy_part(b, &"batt_72v20"), "72 V pack bought before a 72 V controller")
	_check(_garage.buy_part(b, &"ctrl_t1_60") and _garage.equip_part(b, &"ctrl_t1_60"), "controller: " + _garage.last_refusal)
	_check(_garage.buy_part(b, &"batt_72v20") and _garage.equip_part(b, &"batt_72v20"), "72 V pack: " + _garage.last_refusal)
	var spec := _garage.build_spec(b)
	_check(_near(spec.power.pack_voltage_nominal, 72.0) and _near(spec.power.battery_amps_max, 60.0), "power build not applied")
	# the controller cannot come off (or be swapped down) while the 72 V pack is in
	var cash := _cash()
	_check(not _garage.unequip_slot(b, &"controller"), "stock 52 V controller refitted under a 72 V pack")
	_check("72" in _garage.last_refusal, "refusal does not explain the voltage: " + _garage.last_refusal)
	_refused(_garage.can_buy_part(b, &"ctrl_t1_45"), "72 V", "60 V controller under a 72 V pack")
	_check(_garage.sell_part(b, &"ctrl_t1_60") == 0 and _garage.owns_part(b, &"ctrl_t1_60"), "sold a controller the build depends on")
	_check(_cash() == cash, "refused loadout changes moved cash")
	_check(_garage.get_equipped(b, &"controller") == &"ctrl_t1_60", "controller came off anyway")
	# sprockets: need the mid-drive kit; then the hub cannot go back in
	_check(not _garage.buy_part(b, &"sprocket_short_2"), "sprocket on the hub build")
	_check(_garage.buy_part(b, &"motor_t1_mid") and _garage.equip_part(b, &"motor_t1_mid"), "mid kit: " + _garage.last_refusal)
	_check(_garage.buy_part(b, &"sprocket_short_2") and _garage.equip_part(b, &"sprocket_short_2"), "sprocket: " + _garage.last_refusal)
	_check(_near(_garage.build_spec(b).power.gear_ratio, 9.0 * 1.13), "sprocket must multiply the kit's 9:1 (got %s)" % _garage.build_spec(b).power.gear_ratio)
	_check(not _garage.unequip_slot(b, &"motor"), "hub refitted with a sprocket still on")
	_check("mid-drive" in _garage.last_refusal, "refusal does not explain the drive type: " + _garage.last_refusal)
	_refused(_garage.can_buy_part(b, &"motor_t1_hub3000"), "mid-drive", "hub motor while a sprocket is fitted")
	_check(_garage.unequip_slot(b, &"sprocket") and _garage.unequip_slot(b, &"motor"), "could not undo in the right order")
	_check(_garage.equip_part(b, &"motor_t1_mid") and _garage.equip_part(b, &"sprocket_short_2"), "refit")


func _test_selling() -> void:
	var b := &"yakka_1000"
	var cash := _cash()
	_check(_garage.buy_part(b, &"brake_t1_dh203") and _garage.equip_part(b, &"brake_t1_dh203"), "brakes: " + _garage.last_refusal)
	var price: int = _catalog.part(&"brake_t1_dh203").price
	var refund := floori(price * PartData.SELL_FRACTION_PART)
	_check(_garage.part_sell_value(&"brake_t1_dh203") == refund, "sell value")
	_check(_garage.sell_part(b, &"brake_t1_dh203") == refund, "sell_part return value")
	_check(_cash() == cash - price + refund, "sell-back paid the wrong amount")
	_check(not _garage.owns_part(b, &"brake_t1_dh203") and _garage.get_equipped(b, &"brakes") == &"", "sold part still on the bike")
	_check(_near(_garage.build_spec(b).front_wheel.brake_torque_max, 140.0), "brakes did not go back to stock")
	_check(_garage.sell_part(b, &"brake_t1_dh203") == 0 and _cash() == cash - price + refund, "sold the same part twice")
	# bikes
	_check(_garage.sell_bike(BikeData.STARTER_BIKE) == 0 and _garage.owns_bike(BikeData.STARTER_BIKE), "sold the starter")
	_check(_garage.buy_bike(&"shedline_1500") and _garage.buy_part(&"shedline_1500", &"bars_wide"), "setup")
	_garage.set_active_bike(&"shedline_1500")
	cash = _cash()
	var expect := floori(3900 * PartData.SELL_FRACTION_BIKE) + floori(70 * PartData.SELL_FRACTION_PART)
	_check(_garage.bike_sell_value(&"shedline_1500") == expect, "bike sell value %d != %d" % [_garage.bike_sell_value(&"shedline_1500"), expect])
	_check(_garage.sell_bike(&"shedline_1500") == expect and _cash() == cash + expect, "sell_bike payout")
	_check(not _garage.owns_bike(&"shedline_1500"), "bike still owned")
	_check(_garage.get_active_bike_id() == BikeData.STARTER_BIKE, "selling the active bike must fall back to the starter")


func _test_flags() -> void:
	_check(_garage.has_flag(&"left_hand_rear_brake", BikeData.STARTER_BIKE), "bicycle conversions have the rear brake on the bars")
	_check(_garage.get_flags(BikeData.STARTER_BIKE).power_maps == [3], "stock tier-1 controller should offer one map")
	_check(_garage.get_flags(&"yakka_1000").power_maps == [0, 1, 2, 3], "programmable controller should unlock all maps")
	_check(_garage.has_flag(&"regen_adjustable", &"yakka_1000"), "programmable controller: adjustable regen")
	_check(_garage.buy_bike(&"quokka_lx6"), "buy tier 2")
	_check(not _garage.has_flag(&"left_hand_rear_brake", &"quokka_lx6"), "e-moto has a foot brake as stock")
	_check(_garage.buy_part(&"quokka_lx6", &"lhrb_kit") and _garage.equip_part(&"quokka_lx6", &"lhrb_kit"), "LHRB kit")
	_check(_garage.has_flag(&"left_hand_rear_brake", &"quokka_lx6"), "LHRB kit does not set its flag")
	_check(_near(float(_garage.build_spec(&"quokka_lx6").bike_mass), 57.0 + 0.35), "LHRB kit mass")
	_check(_garage.get_flags(&"thylacine_mx60").power_maps == [0, 1, 2, 3] and _garage.has_flag(&"regen_adjustable", &"thylacine_mx60"),
			"apex: fly-by-wire maps and adjustable regen")
	# cosmetics
	var paint: Color = _garage.get_cosmetics(&"quokka_lx6").frame
	_check(paint.is_equal_approx(Color.html("#e85d14")), "default paint")
	var before := _garage.build_spec(&"quokka_lx6")
	_check(_garage.buy_part(&"quokka_lx6", &"wrap_redback") and _garage.equip_part(&"quokka_lx6", &"wrap_redback"), "wrap")
	_check(_garage.get_cosmetics(&"quokka_lx6").frame.is_equal_approx(Color.html("#15151a")), "wrap colour")
	_check(_garage.get_cosmetics(&"quokka_lx6").pattern == "stripe", "wrap pattern id")
	_check(_garage.build_spec(&"quokka_lx6") == before, "a wrap changed the physics")


func _stats_with(bike: StringName, loadout: Dictionary) -> Dictionary:
	return GarageStats.compute(_catalog.build_spec(bike, loadout))


func _test_stats() -> void:
	for id in _catalog.bike_order:
		var st := _stats_with(id, {})
		for row: Dictionary in GarageStats.DISPLAY:
			_check(st.has(row.key) and is_finite(float(st[row.key])), "%s: stat %s missing / not finite" % [id, row.key])
		_check(st.top_speed_kmh > 25.0 and st.top_speed_kmh < 200.0, "%s: top speed %.0f" % [id, st.top_speed_kmh])
		_check(st.peak_power_kw > 0.4, "%s: peak power %.2f kW" % [id, st.peak_power_kw])
	# roster progression: each tier's flagship out-powers the tier below
	var order: Array[StringName] = [&"bodgie_500", &"yakka_1000", &"shedline_1500", &"quokka_lx6", &"currawong_12", &"southerly_20", &"brickfielder_25", &"thylacine_mx60"]
	for i in range(1, order.size()):
		_check(_stats_with(order[i], {}).peak_power_kw > _stats_with(order[i - 1], {}).peak_power_kw, "%s is not more powerful than %s" % [order[i], order[i - 1]])
	# class figures
	_check(_stats_with(&"thylacine_mx60", {}).peak_power_kw > 55.0, "apex should be ~60 kW")
	var t2: float = _stats_with(&"quokka_lx6", {}).peak_power_kw
	_check(t2 > 5.5 and t2 < 9.0, "tier 2 should be 6-8 kW, is %.1f" % t2)

	var b := &"yakka_1000"
	var stock := _stats_with(b, {})
	# more voltage
	var v52 := _stats_with(b, {&"battery": &"batt_52v20"})
	_check(v52.peak_power_kw > stock.peak_power_kw and v52.top_speed_kmh > stock.top_speed_kmh, "52 V should give more power and speed than 48 V")
	# bigger controller
	var c45 := _stats_with(b, {&"controller": &"ctrl_t1_45"})
	_check(c45.peak_power_kw > stock.peak_power_kw * 1.2 and c45.wheel_torque_nm > stock.wheel_torque_nm, "45 A controller should add power and torque")
	var both := _stats_with(b, {&"controller": &"ctrl_t1_60", &"battery": &"batt_72v20"})
	_check(both.peak_power_kw > c45.peak_power_kw and both.top_speed_kmh > v52.top_speed_kmh, "72 V + 60 A should beat either alone")
	_check(both.bike_mass_kg > stock.bike_mass_kg, "the bigger pack is heavier")
	_check(both.motor_heat_score < stock.motor_heat_score, "more phase amps through the same hub = worse thermal margin")
	# tier 3
	var s20 := _stats_with(&"southerly_20", {})
	var s20up := _stats_with(&"southerly_20", {&"battery": &"batt_84v50", &"controller": &"ctrl_m_350"})
	_check(s20up.peak_power_kw > s20.peak_power_kw * 1.3 and s20up.top_speed_kmh > s20.top_speed_kmh, "tier-3 power build")
	_check(s20up.battery_wh > s20.battery_wh, "84 V 50 Ah holds more than 72 V 55 Ah")
	# tyres
	var knob := _stats_with(b, {&"tire_front": &"tire_t1_f_knobby", &"tire_rear": &"tire_t1_r_knobby"})
	_check(knob.grip_dirt > stock.grip_dirt and knob.grip_road < stock.grip_road, "knobbies: more dirt grip, less road grip")
	var slick := _stats_with(b, {&"tire_front": &"tire_t1_f_slick", &"tire_rear": &"tire_t1_r_slick"})
	_check(slick.grip_dirt < stock.grip_dirt and slick.grip_road > stock.grip_road, "slicks: less dirt grip, more road grip")
	_check(slick.grip_road > knob.grip_road, "slicks out-grip knobbies on the road")
	# brakes
	var brakes := _stats_with(b, {&"brakes": &"brake_t1_dh203"})
	_check(brakes.braking_score > stock.braking_score and brakes.brake_decel_g > stock.brake_decel_g, "DH brakes should stop harder")
	var moto_brakes := _stats_with(&"southerly_20", {&"brakes": &"brake_race"})
	_check(moto_brakes.braking_score > s20.braking_score, "race brakes raise the braking score")
	# suspension
	var fork := _stats_with(b, {&"fork": &"fork_t1_dc200"})
	_check(fork.travel_front_mm > stock.travel_front_mm + 60.0, "200 mm fork")
	# gearing (on the mid-drive)
	var mid := {&"motor": &"motor_t1_mid", &"controller": &"ctrl_t1_45"}
	var mid_stats := _stats_with(b, mid)
	var short_gear := mid.duplicate()
	short_gear[&"sprocket"] = &"sprocket_short_2"
	var tall_gear := mid.duplicate()
	tall_gear[&"sprocket"] = &"sprocket_tall_2"
	_check(_stats_with(b, short_gear).wheel_torque_nm > mid_stats.wheel_torque_nm, "shorter gearing: more wheel torque")
	_check(_stats_with(b, tall_gear).wheel_torque_nm < mid_stats.wheel_torque_nm, "taller gearing: less wheel torque")
	_check(_stats_with(b, short_gear).top_speed_kmh < _stats_with(b, tall_gear).top_speed_kmh, "taller gearing: more top speed")
	# preview_stats mirrors the above with before / after / delta
	var preview := _garage.preview_stats(BikeData.STARTER_BIKE, &"batt_52v20")
	_check(preview.ok and preview.delta.peak_power_kw > 0.0 and preview.delta.top_speed_kmh > 0.0, "preview_stats delta")
	_check(_near(preview.after.peak_power_kw - preview.before.peak_power_kw, preview.delta.peak_power_kw), "preview delta = after - before")
	var locked := _garage.preview_stats(BikeData.STARTER_BIKE, &"batt_72v20")
	_check(not locked.ok and locked.reason != "" and locked.delta.peak_power_kw > 0.0, "preview of a locked part still shows numbers and the reason")
	_check(_garage.get_stats(BikeData.STARTER_BIKE) == preview.before, "get_stats == preview.before")


func _test_apply() -> void:
	var body := _new_body() as Node
	root.add_child(body)
	_garage.set_active_bike(&"yakka_1000")
	_garage.apply_to_bike(body)
	_check(int(body.get(&"preset")) == 0, "preset not applied")
	var got: Dictionary = body.call(&"get_spec")
	var want := _garage.build_spec(&"yakka_1000")
	_check(_near(got.power.pack_voltage_nominal, want.power.pack_voltage_nominal) and _near(got.bike_mass, want.bike_mass), "spec not applied")
	_check(got.name == "Yakka 1000", "spec name '%s'" % got.name)
	_check(body.get_meta(&"garage_bike_id") == &"yakka_1000", "meta garage_bike_id")
	_check((body.get_meta(&"garage_flags") as Dictionary).has(&"power_maps"), "meta garage_flags")
	_garage.apply_to_bike(body, &"thylacine_mx60")
	_check(int(body.get(&"preset")) == 3 and _near((body.call(&"get_spec") as Dictionary).power.pack_voltage_nominal, 360.0), "explicit bike id")
	# rider-assist settings belong to the game, not the garage: they survive
	_check(not _garage.build_spec(&"yakka_1000").has("assist"), "build_spec must leave the assist section alone")
	body.call(&"set_spec", {"assist": {"wheelie_assist": 0.75, "balance": 0.5}})
	_garage.apply_to_bike(body, &"quokka_lx6")
	var assist: Dictionary = (body.call(&"get_spec") as Dictionary).assist
	_check(_near(assist.wheelie_assist, 0.75) and _near(assist.balance, 0.5), "apply_to_bike reset the assist settings: %s" % [assist])
	# stock tier-1 controller has one map: the bike must be put on it
	body.set(&"power_map", 1)
	_garage.apply_to_bike(body, BikeData.STARTER_BIKE)
	_check(int(body.get(&"power_map")) == 3, "power map not clamped to the controller's maps")
	# Part flags with an effect outside the spec ops: waxed pegs reach the
	# bike's grind controller, the scrape bar the native geo.scrape_bar.
	var pegs := PegStub.new()
	body.add_child(pegs)
	_garage.apply_to_bike(body, &"quokka_lx6")
	_check(_near(pegs.friction, 1.0) and pegs.calls == 1, "stock pegs: grind friction multiplier %.2f (%d calls)" % [pegs.friction, pegs.calls])
	var has_bar_key: bool = ((body.call(&"get_spec") as Dictionary).geo as Dictionary).has("scrape_bar")
	if has_bar_key:
		_check(_near(float((body.call(&"get_spec") as Dictionary).geo.scrape_bar), 0.0), "stock tail: geo.scrape_bar should be 0")
	var loadout: Dictionary = _garage._bikes[&"quokka_lx6"].loadout
	var kept := loadout.duplicate()
	loadout[&"pegs"] = &"pegs_waxed"
	loadout[&"scrape_bar"] = &"scrape_bar_ti"
	_check(_garage.has_flag(&"waxed_pegs", &"quokka_lx6") and _garage.has_flag(&"scrape_bar", &"quokka_lx6"), "flags of the fitted parts")
	_garage.apply_to_bike(body, &"quokka_lx6")
	_check(_near(pegs.friction, PartData.WAXED_PEG_GRIND_FRICTION) and PartData.WAXED_PEG_GRIND_FRICTION < 1.0,
			"waxed pegs: grind friction multiplier %.2f" % pegs.friction)
	_check((body.get_meta(&"garage_flags") as Dictionary).get(&"waxed_pegs", false), "meta garage_flags has no waxed_pegs")
	if has_bar_key:
		_check(_near(float((body.call(&"get_spec") as Dictionary).geo.scrape_bar), 1.0), "scrape bar: geo.scrape_bar is %s" % [(body.call(&"get_spec") as Dictionary).geo.scrape_bar])
	else:
		print("    note: this native build has no geo.scrape_bar; the garage left the spec alone")
	loadout.clear()
	loadout.merge(kept)
	_garage.apply_to_bike(body, &"quokka_lx6")
	_check(_near(pegs.friction, 1.0), "parts removed: grind friction multiplier %.2f" % pegs.friction)
	if has_bar_key:
		_check(_near(float((body.call(&"get_spec") as Dictionary).geo.scrape_bar), 0.0), "scrape bar removed: geo.scrape_bar not back to 0")
	_check(_near(PartData.grind_friction_multiplier({}), 1.0) and _near(PartData.scrape_bar_value({}), 0.0), "PartData helpers on empty flags")
	body.queue_free()
	_garage.set_active_bike(BikeData.STARTER_BIKE)


func _snapshot() -> Dictionary:
	var out := {"active": _garage.get_active_bike_id(), "bikes": {}}
	for id: StringName in _garage.get_owned_bikes():
		out.bikes[id] = {"parts": _garage.get_owned_parts(id), "loadout": _garage.get_loadout(id),
				"spec": _garage.build_spec(id).hash()}
	return out


func _test_persistence() -> void:
	_garage.set_active_bike(&"quokka_lx6")
	var before := _snapshot()
	var cash := _cash()
	_check((before.bikes as Dictionary).size() == 3, "expected 3 bikes before saving, have %d" % (before.bikes as Dictionary).size())
	_check((before.bikes[&"yakka_1000"].loadout as Dictionary).size() >= 4, "expected a fitted yakka before saving")
	_check(_save.save_file(), "save_file failed")
	# 1. reload in place (SaveGame.loaded -> Garage + Wallet re-read)
	_garage.sell_part(&"quokka_lx6", &"wrap_redback")   # unsaved change that must be rolled back
	_save.use_path(SAVE_PATH, false)
	_check(_snapshot() == before, "state differs after reloading the save in place")
	_check(_cash() == cash, "cash differs after reload: %d vs %d" % [_cash(), cash])
	# 2. a brand new Garage node reading the same file
	_garage.free()
	_save.use_path(SAVE_PATH, false)
	_garage = Garage.new()
	root.add_child(_garage)
	_check(_snapshot() == before, "a new Garage does not restore the saved state")
	_check(_garage.get_active_bike_id() == &"quokka_lx6", "active bike not restored")
	_check(_garage.is_equipped(&"yakka_1000", &"batt_72v20") and _garage.is_equipped(&"yakka_1000", &"sprocket_short_2"), "loadout not restored")
	_check(_garage.is_equipped(&"quokka_lx6", &"lhrb_kit"), "tier-2 loadout not restored")
	# the file on disk is plain JSON with string ids
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(SAVE_PATH))
	_check(parsed is Dictionary and parsed.get("garage", {}).get("active") == "quokka_lx6", "save file content")
	_check(int(parsed.garage.version) == Garage.SAVE_VERSION, "save version")


func _test_tolerant_load() -> void:
	var section: Dictionary = _save.get_section("garage")
	section["bikes"]["hoverboard_9000"] = {"parts": ["flux_capacitor"], "loadout": {"battery": "flux_capacitor"}}
	section["bikes"]["yakka_1000"]["parts"].append("flux_capacitor")
	section["bikes"]["yakka_1000"]["parts"].append("ctrl_m_450")              # real part, wrong tier
	section["bikes"]["yakka_1000"]["loadout"]["warp_drive"] = "flux_capacitor"   # unknown slot
	section["bikes"]["yakka_1000"]["loadout"]["brakes"] = "brake_race"            # not owned
	section["bikes"]["quokka_lx6"]["loadout"]["battery"] = "lhrb_kit"             # wrong slot
	section["active"] = "hoverboard_9000"
	section["future_field"] = [1, 2, 3]
	_save.mark_dirty()
	_save.save_file()
	_garage.free()
	_save.use_path(SAVE_PATH, false)
	_garage = Garage.new()
	root.add_child(_garage)
	_check(not _garage.owns_bike(&"hoverboard_9000"), "unknown bike kept")
	_check(_garage.get_owned_bikes().size() == 3, "known bikes lost: %s" % [_garage.get_owned_bikes()])
	_check(not _garage.owns_part(&"yakka_1000", &"flux_capacitor") and not _garage.owns_part(&"yakka_1000", &"ctrl_m_450"), "bad parts kept")
	_check(_garage.owns_part(&"yakka_1000", &"batt_72v20") and _garage.is_equipped(&"yakka_1000", &"batt_72v20"), "good parts lost")
	_check(_garage.get_equipped(&"yakka_1000", &"brakes") == &"", "unowned part left fitted")
	_check(_garage.get_equipped(&"quokka_lx6", &"battery") == &"", "part left in the wrong slot")
	_check(_garage.get_active_bike_id() == BikeData.STARTER_BIKE, "unknown active bike should fall back to the starter")
	_check(_catalog.loadout_problems(&"yakka_1000", _garage.get_loadout(&"yakka_1000")).is_empty(), "restored loadout is inconsistent")
	var spec := _garage.build_spec(&"yakka_1000")
	_check(not spec.is_empty() and _near(spec.power.pack_voltage_nominal, 72.0), "build after tolerant load")

	# An inconsistent loadout in the file (72 V pack, controller missing) is repaired.
	section = _save.get_section("garage")
	section["bikes"]["yakka_1000"]["loadout"].erase("controller")
	_save.mark_dirty()
	_save.save_file()
	_garage.free()
	_save.use_path(SAVE_PATH, false)
	_garage = Garage.new()
	root.add_child(_garage)
	_check(_catalog.loadout_problems(&"yakka_1000", _garage.get_loadout(&"yakka_1000")).is_empty(), "inconsistent loadout not repaired")
	_check(_garage.owns_part(&"yakka_1000", &"batt_72v20"), "repair must take parts off, not delete them")

	# Garbage instead of a section.
	_save.set_section("garage", {"version": 99, "bikes": "nope", "active": 7})
	_save.save_file()
	_garage.free()
	_save.use_path(SAVE_PATH, false)
	_garage = Garage.new()
	root.add_child(_garage)
	_check(_garage.get_owned_bikes() == [BikeData.STARTER_BIKE] and _garage.get_active_bike_id() == BikeData.STARTER_BIKE,
			"garbage section should fall back to a fresh garage")

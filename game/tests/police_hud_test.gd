extends SceneTree
## PursuitClient + HeatHud: the view the HUD shows, the scorer / wallet side
## effects of escaping and being busted, the multiplayer (MSG_HEAT) path.
##   godot --headless --path game -s res://tests/police_hud_test.gd

const K := PoliceUnit.Kind
const S := HeatSystem.Status


class FakeScorer extends Node:
	var banking_blocked := false
	var calls: Array[String] = []
	func add_unbanked_bonus(id: StringName, cash: int) -> void:
		calls.append("bonus %s %d" % [id, cash])
	func bank_now(mult: float = 1.0) -> int:
		calls.append("bank %.2f blocked=%s" % [mult, banking_blocked])
		return 0
	func forfeit(reason: StringName = &"forfeit") -> int:
		calls.append("forfeit %s" % reason)
		return 0


class FakeWallet extends Node:
	var cash := 400
	var log: Array[String] = []
	func spend(amount: int, reason: String = "") -> bool:
		if amount > cash:
			return false
		cash -= amount
		log.append("spend %d %s" % [amount, reason])
		return true
	func deposit(amount: int, reason: String = "") -> void:
		cash += amount
		log.append("deposit %d %s" % [amount, reason])


var t := NetTestUtil.new()


func _rig(s: PoliceSim) -> Array:
	var scorer := FakeScorer.new()
	var wallet := FakeWallet.new()
	var client := PursuitClient.new()
	client.attach_searchlights = false
	client.set_scorer(scorer)
	client.set_wallet(wallet)
	root.add_child(scorer)
	root.add_child(wallet)
	root.add_child(client)
	if s != null:
		client.bind_heat_system(s.heat, 1)
	var hud := HeatHud.new()
	hud.set_client(client)
	root.add_child(hud)
	return [client, hud, scorer, wallet]


func _drop(rig: Array) -> void:
	(rig[0] as PursuitClient).unbind()
	for n: Node in rig:
		root.remove_child(n)
		n.free()


func _initialize() -> void:
	t.begin("single-player: stars, state line, evade bar, stake; escape pays through the scorer")
	var s := PoliceSim.new(3, 6, 0)
	s.tuning.max_units = 0
	var rig := _rig(s)
	var client: PursuitClient = rig[0]
	var hud: HeatHud = rig[1]
	var scorer: FakeScorer = rig[2]
	var wallet: FakeWallet = rig[3]
	var seen: Array[String] = []
	client.heat_changed.connect(func(a: int, b: int) -> void: seen.append("heat %d>%d" % [a, b]))
	client.status_changed.connect(func(st: int) -> void: seen.append("status %d" % st))
	client.escaped.connect(func(c: int, m: float) -> void: seen.append("escaped %d %.2f" % [c, m]))
	hud._refresh(true)
	t.check(not bool(hud.get_display().visible), "hidden at heat 0")
	var w := s.static_unit(K.PATROL, s.on_vertical(3, -100.0, false), Vector3(0, 0, -1))
	var r := s.add_rider(1, PackedVector3Array([s.on_vertical(3, -300.0, true), s.on_vertical(3, 300.0, true)]), 12.0, false)
	s.run(2.0)
	s.pursuit.set_heat(1, 3)
	s.run(0.5)
	hud._refresh(false)
	hud._process(0.2)
	var d := hud.get_display()
	t.check(bool(d.visible), "shown when wanted")
	t.eq(int(d.stars), 3, "three stars")
	t.eq(String(d.state), "SEEN", "state line")
	t.check(scorer.banking_blocked, "banking blocked while wanted")
	t.check(String(d.stake).contains("$%d" % s.tuning.escape_bonus(3, float(client.get_pursuit_view()[&"pursuit_time"]))), "stake shown: %s" % d.stake)
	t.check(String(d.stake).contains("$%d" % s.tuning.fine_for(3)), "fine shown")
	# the witness leaves: searching, bar fills, last-seen hint
	w.on_duty = false
	s.run(40.0, func() -> bool: return s.heat.get_status(1) == S.SEARCHING)
	s.run(3.0)
	hud._refresh(false)
	hud._process(0.2)
	d = hud.get_display()
	t.eq(String(d.state), "SEARCHING", "state line while unseen")
	t.check(float(d.bar) > 0.1 and float(d.bar) < 0.9, "evade bar %.2f" % float(d.bar))
	t.check(String(d.hint).begins_with("Last seen"), "last-seen hint: '%s'" % d.hint)
	s.run(120.0, func() -> bool: return s.heat.get_heat(1) == 0)
	hud._refresh(false)
	d = hud.get_display()
	t.eq(String(d.banner), "ESCAPED", "banner")
	t.check(seen.has("status %d" % S.SEARCHING) and seen.has("status %d" % S.COOLDOWN), "status signals: %s" % [seen])
	t.check(scorer.calls.size() == 2 and scorer.calls[0].begins_with("bonus pursuit_escape ") and scorer.calls[1].begins_with("bank 2.00 blocked=false"),
			"escape: bonus added then banked with the heat-3 multiplier, unblocked first: %s" % [scorer.calls])
	t.check(not scorer.banking_blocked, "banking allowed again")
	t.check(not bool(d.visible), "panel hidden after the pursuit")
	t.note(str(seen))
	_drop(rig)
	s.free_refs()
	r = null

	t.begin("single-player: busted forfeits the combo and fines at most the wallet")
	s = PoliceSim.new(4, 6, 0)
	s.tuning.max_units = 0
	rig = _rig(s)
	client = rig[0]
	hud = rig[1]
	scorer = rig[2]
	wallet = rig[3]
	s.static_unit(K.PATROL, s.on_vertical(3, -100.0, true) + Vector3(3.3, 0, 0), Vector3(0, 0, 1))
	s.add_rider(1, PackedVector3Array([s.on_vertical(3, -160.0, true), s.on_vertical(3, -100.0, true)]), 9.0, false)
	s.run(0.5)
	s.pursuit.set_heat(1, 3)
	var paid := [-1]
	client.busted.connect(func(f: int) -> void: paid[0] = f)
	s.run(40.0, func() -> bool: return s.has_event("busted"))
	hud._refresh(false)
	t.check(s.has_event("busted 1"), "busted: %s" % [s.events])
	t.eq(scorer.calls, ["forfeit busted"] as Array[String], "combo forfeited")
	t.eq(wallet.cash, 0, "fine capped at the wallet (had 400, fine %d)" % s.tuning.fine_for(3))
	t.eq(int(paid[0]), 400, "busted signal carries what was paid")
	t.eq(String(hud.get_display().banner), "BUSTED", "banner")
	_drop(rig)
	s.free_refs()

	t.begin("multiplayer: a heat message without the view fields (protocol 1 shape) drives the same view (estimated timers)")
	rig = _rig(null)
	client = rig[0]
	hud = rig[1]
	scorer = rig[2]
	wallet = rig[3]
	var msg := _legacy(NetMessages.encode_heat(1, 2, 7, 2, PursuitState.GroupState.PURSUIT, PackedInt32Array([1, 5]), PackedInt32Array([300, 301])))
	client.apply_net_heat(_legacy(NetMessages.encode_heat(9, 4, 8, 4, 0, PackedInt32Array([9]), PackedInt32Array())))
	t.eq(int(client.get_pursuit_view()[&"heat"]), 0, "another player's message is ignored")
	client.apply_net_heat(msg)
	var v := client.get_pursuit_view()
	t.eq(int(v[&"heat"]), 2, "heat")
	t.eq(int(v[&"status"]), S.SEEN, "PURSUIT -> SEEN")
	t.eq(int(v[&"shared"]), 1, "one other rider in the pursuit")
	t.eq(int(v[&"units"]), 2, "units")
	t.check(scorer.banking_blocked, "banking blocked")
	client._process(10.0)
	client.apply_net_heat(_legacy(NetMessages.encode_heat(1, 2, 7, 2, PursuitState.GroupState.SEARCH, PackedInt32Array([1, 5]), PackedInt32Array([300]))))
	client._process(2.0)
	hud._refresh(false)
	hud._process(0.1)
	d = hud.get_display()
	t.eq(String(d.state), "SEARCHING", "SEARCH -> SEARCHING")
	var want := (client.tuning.by_heat_f(client.tuning.lose_s, 2) + 2.0) / client.tuning.evade_total_s(2)
	t.near(float(d.bar), want, 0.02, "estimated evade bar")
	client.apply_net_heat(_legacy(NetMessages.encode_heat(1, 2, 7, 2, PursuitState.GroupState.COOLDOWN, PackedInt32Array([1, 5]), PackedInt32Array())))
	client._process(3.0)
	client.apply_net_heat(_legacy(NetMessages.encode_heat(1, 0, 0, 0, 0, PackedInt32Array(), PackedInt32Array())))
	hud._refresh(false)
	t.eq(String(hud.get_display().banner), "ESCAPED", "heat 0 out of COOLDOWN = escaped")
	t.check(scorer.calls.size() == 2 and scorer.calls[0] == "bonus pursuit_escape %d" % client.tuning.escape_bonus(2, 15.0), "estimated bonus: %s" % [scorer.calls])
	# with the extended fields the server's numbers win
	scorer.calls.clear()
	client.apply_net_heat({"id": 1, "heat": 4, "group": 3, "group_heat": 4, "group_state": 0, "members": PackedInt32Array([1]), "units": PackedInt32Array(),
			"status": S.SEARCHING, "unseen_s": 12.0, "evade_total_s": 48.0, "last_seen": Vector3(10, 0, 20), "stake": 4321, "peak_heat": 4, "fine": 1200})
	hud._refresh(false)
	hud._process(0.1)
	d = hud.get_display()
	t.eq(String(d.state), "SEARCHING", "explicit status wins over group state")
	t.near(float(d.bar), 0.25, 0.001, "exact evade bar")
	t.check(String(d.stake).contains("$4321"), "server stake: %s" % d.stake)
	client.apply_net_heat({"id": 1, "heat": 0, "group": 0, "group_heat": 0, "group_state": 0, "members": PackedInt32Array(), "units": PackedInt32Array(),
			"status": S.NONE, "outcome": "busted", "fine": 1200})
	t.eq(scorer.calls, ["forfeit busted"] as Array[String], "explicit outcome")
	t.eq(wallet.cash, 0, "fine capped at the wallet")
	# ... and they survive the wire (protocol 2: MSG_HEAT carries the view)
	scorer.calls.clear()
	wallet.cash = 5000
	client.apply_net_heat(NetMessages.decode_heat(NetMessages.encode_heat(1, 3, 3, 3, 0, PackedInt32Array([1]), PackedInt32Array([300]),
			{"status": S.COOLDOWN, "peak_heat": 4, "unseen_s": 21.5, "evade_total_s": 43.0, "last_seen": Vector3(-120.5, 3.25, 44.0), "stake": 2750, "fine": 600})))
	hud._refresh(false)
	hud._process(0.1)
	d = hud.get_display()
	v = client.get_pursuit_view()
	t.eq(int(v[&"status"]), S.COOLDOWN, "wire: status")
	t.eq(int(v[&"peak_heat"]), 4, "wire: peak heat")
	t.near(float(d.bar), 0.5, 0.005, "wire: evade bar")
	t.check((v[&"last_seen"] as Vector3).distance_to(Vector3(-120.5, 3.25, 44.0)) < 0.02, "wire: last seen %s" % v[&"last_seen"])
	t.check(String(d.stake).contains("$2750"), "wire: stake %s" % d.stake)
	client.apply_net_heat(NetMessages.decode_heat(NetMessages.encode_heat(1, 0, 0, 0, 0, PackedInt32Array(), PackedInt32Array(),
			{"outcome": NetProtocol.HEAT_OUTCOME_ESCAPED, "cash": 2750, "mult": 2.0})))
	t.eq(scorer.calls, ["bonus pursuit_escape 2750", "bank 2.00 blocked=false"] as Array[String], "wire: escape outcome with the server's cash and multiplier")
	scorer.calls.clear()
	client.apply_net_heat(NetMessages.decode_heat(NetMessages.encode_heat(1, 2, 3, 2, 0, PackedInt32Array([1]), PackedInt32Array(), {"status": S.SEEN})))
	client.apply_net_heat(NetMessages.decode_heat(NetMessages.encode_heat(1, 0, 0, 0, 0, PackedInt32Array(), PackedInt32Array(),
			{"outcome": NetProtocol.HEAT_OUTCOME_CLEARED})))
	t.eq(scorer.calls.size(), 0, "wire: a cleared pursuit pays nothing and fines nothing: %s" % [scorer.calls])
	t.check(not scorer.banking_blocked, "banking unblocked after clear")
	_drop(rig)

	t.finish(self, "police_hud_test")


# A decoded MSG_HEAT reduced to what protocol 1 carried (no per-player view):
# PursuitClient then estimates timers, stake and outcome from PoliceTuning.
func _legacy(packet: PackedByteArray) -> Dictionary:
	var d := NetMessages.decode_heat(packet)
	for key: String in ["status", "peak_heat", "unseen_s", "evade_total_s", "last_seen", "stake", "fine", "outcome", "cash", "mult"]:
		d.erase(key)
	return d

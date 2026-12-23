extends SceneTree
## ServerCore with map_select=first_player on a mock transport: lobby, map
## picker, MAP_SELECT validation, late joiners, picker hand-over, return to
## the lobby, handling modes, per-mode lap boards and the session scoreboard.
##   godot --headless --path game -s res://tests/net_lobby_test.gd

const P := preload("res://net/net_protocol.gd")


class MockTransport:
	extends RefCounted
	var sent: Array = []               ## [peer, bytes, channel, reliable]
	var disconnects: Array = []

	func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void:
		sent.append([peer_id, data.duplicate(), channel, reliable])

	func disconnect_peer(peer_id: int, immediately: bool) -> void:
		disconnects.append([peer_id, immediately])

	## Payloads of one type sent to a peer, from index `from` of `sent`.
	func of_type(peer_id: int, type: int, from: int = 0) -> Array:
		var out: Array = []
		for i: int in range(from, sent.size()):
			var s: Array = sent[i]
			if s[0] == peer_id and (s[1] as PackedByteArray).decode_u8(1) == type:
				out.append(s[1])
		return out


var t := NetTestUtil.new()
var tr: MockTransport
var core: ServerCore
var now := 1000
var _seq: Dictionary = {}
var _have_tokyo := false


func _make(args: Array = []) -> void:
	var cfg := ServerConfig.new()
	var a := PackedStringArray(["--state-dir=user://net_lobby_test", "--lan-cidrs=any", "--world-seed=7", "--lobby-grace-s=2"])
	for x: String in args:
		a.append(x)
	cfg.load_all(a, false)
	tr = MockTransport.new()
	ServerLog.quiet = not OS.has_environment("P4_VERBOSE")
	core = ServerCore.new(cfg, tr)
	now = 1000
	core.now_ms = now
	_seq.clear()


func _join(peer: int, name: String, mode: int = P.MODE_REALISTIC) -> int:
	core.peer_connected(peer, "192.168.1.%d" % (10 + peer))
	core.packet(peer, NetMessages.encode_hello(P.PROTOCOL_VERSION, P.game_version(), P.ROLE_PLAYER, name, "light_emoto", "{}", mode))
	var s: ServerCore.Session = core.sessions.get(peer)
	return s.player_id if s != null else 0


func _welcome(peer: int) -> Dictionary:
	var w := tr.of_type(peer, P.MSG_WELCOME)
	return NetMessages.decode_welcome(w[w.size() - 1]) if not w.is_empty() else {}


func _last(peer: int, type: int, from: int = 0) -> PackedByteArray:
	var m := tr.of_type(peer, type, from)
	return m[m.size() - 1] if not m.is_empty() else PackedByteArray()


func _state(peer: int, pos: Vector3) -> void:
	var s := NetBikeSnapshot.new()
	s.set_global(pos.x, pos.y, pos.z)
	_seq[peer] = int(_seq.get(peer, 0)) + 1
	s.seq = _seq[peer]
	s.time_ms = now
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, s)
	core.now_ms = now
	core.packet(peer, buf)


func _tick(n: int = 1, riders: Dictionary = {}) -> void:
	for i: int in n:
		now += 16 if (core.tick_count % 3) != 0 else 18
		for peer: int in riders:
			_state(peer, riders[peer])
		core.tick(1.0 / 60.0, now)


func _wait(seconds: float) -> void:
	now += 400                         # refill the event rate limiter between steps
	core.now_ms = now
	_tick(int(seconds * 60.0))


func _npc_records(peer: int, from: int) -> int:
	var n := 0
	for data: PackedByteArray in tr.of_type(peer, P.MSG_NPC_BATCH, from):
		n += NetCodec.batch_count(data, P.MSG_NPC_BATCH)
	return n


func _initialize() -> void:
	_have_tokyo = SimMapData.server_map_ids().has("tokyo")
	_test_lobby_flow()
	_test_rejections()
	_test_picker_handover()
	_test_fixed_mode()
	_test_modes_and_boards()
	_test_scoreboard()
	t.finish(self, "net_lobby_test")


func _test_lobby_flow() -> void:
	t.begin("lobby: the server boots without a map and offers what it can run")
	_make(["--map=tokyo"])
	t.check(core.first_player_mode and core.in_lobby() and core.sim == null and core.map_id.is_empty(), "boots in the lobby, nothing loaded")
	t.check(core.map_list.has("grid"), "grid is always offered: %s" % [core.map_list])
	t.eq(core.map_list.has("tokyo"), _have_tokyo, "tokyo is offered exactly when its bundle is installed")
	t.eq(core.default_map, "tokyo" if _have_tokyo else core.map_list[0], "config `map` is the highlighted default when available")
	_tick(30)
	t.eq(core.npc_world.awake_count(), 0, "no NPCs in the lobby")
	t.note("maps offered: %s" % ", ".join(core.map_list))

	t.begin("lobby: the first player is the picker, WELCOME says so")
	var a := _join(1, "Ana")
	var wa := _welcome(1)
	t.eq([wa.get("map_state"), wa.get("map_id"), wa.get("picker")], [P.MAP_LOBBY, "", a], "lobby, Ana picks")
	t.eq(Array(wa.get("maps", PackedStringArray())), Array(core.map_list), "map list in WELCOME")
	t.eq(wa.get("default_map"), core.default_map, "default in WELCOME")
	var b := _join(2, "Bo")
	var wb := _welcome(2)
	t.eq([wb.get("map_state"), wb.get("picker")], [P.MAP_LOBBY, a], "the second player is told who picks")
	_tick(20, {1: Vector3(40, 0.5, 40), 2: Vector3(60, 0.5, 40)})
	t.eq(_npc_records(1, 0), 0, "still no NPCs while the picker thinks")

	t.begin("select: the picker's choice loads the map and everyone is told")
	var want := "tokyo" if _have_tokyo else "grid"
	var mark := tr.sent.size()
	core.packet(1, NetMessages.encode_map_select(want))
	t.check(not core.in_lobby() and core.sim != null, "map loaded")
	t.eq(core.map_id, want, "map id")
	for peer: int in [1, 2]:
		var mc := NetMessages.decode_map_changed(_last(peer, P.MSG_MAP_CHANGED, mark))
		t.eq([mc.get("state"), mc.get("map_id"), mc.get("picker")], [P.MAP_LOADED, want, a], "MAP_CHANGED to peer %d" % peer)
	var spot := Vector3(40, 0.5, 40)
	if want == "tokyo":
		spot = core.sim.graph.sample(0, 1.0) + Vector3(0, 0.5, 0)
	_tick(120, {1: spot, 2: spot + Vector3(6, 0, 0)})
	t.check(_npc_records(1, mark) > 0 and _npc_records(2, mark) > 0, "both players receive the map's NPCs (%d / %d records)" % [_npc_records(1, mark), _npc_records(2, mark)])
	t.note("%s: %d NPC records to A in 2 s, %d awake" % [want, _npc_records(1, mark), core.npc_world.awake_count()])

	t.begin("late joiner: gets the chosen map in WELCOME, no picker")
	var c := _join(3, "Cy")
	var wc := _welcome(3)
	t.eq([wc.get("map_state"), wc.get("map_id"), wc.get("picker")], [P.MAP_LOADED, want, 0], "loaded map, nobody picks")
	t.check(c > 0, "joined")
	mark = tr.sent.size()
	core.packet(3, NetMessages.encode_map_select("grid"))
	t.eq(core.map_id, want, "a late joiner cannot change the map")
	t.eq(tr.of_type(3, P.MSG_NOTICE, mark).size(), 1, "and is told why")
	t.eq(tr.of_type(1, P.MSG_MAP_CHANGED, mark).size(), 0, "nobody else hears about it")

	t.begin("empty server: back to the lobby after the grace period, sim freed")
	for peer: int in [1, 2, 3]:
		core.peer_disconnected(peer)
	_tick(60)
	t.check(not core.in_lobby() and core.sim != null, "map kept during the grace period (1 s of 2)")
	var d := _join(4, "Di")
	t.eq(_welcome(4).get("map_state"), P.MAP_LOADED, "someone joining inside the grace period keeps the map")
	core.peer_disconnected(4)
	_tick(100)
	t.check(not core.in_lobby(), "the grace period restarted when Di left")
	_tick(40)
	t.check(core.in_lobby() and core.sim == null and core.map_id.is_empty(), "lobby again after 2 s empty")
	t.eq([core.npc_world.awake_count(), core.npc_world.agents.size(), core.pursuit.group_count()], [0, 0, 0], "NPC world and pursuits are fresh")
	var e := _join(5, "Ed")
	var we := _welcome(5)
	t.eq([we.get("map_state"), we.get("picker")], [P.MAP_LOBBY, e], "the next player picks again")
	mark = tr.sent.size()
	core.packet(5, NetMessages.encode_map_select("grid"))
	t.eq(core.map_id, "grid", "a second map loads on the same server")
	_tick(120, {5: Vector3(40, 0.5, 40)})
	t.check(_npc_records(5, mark) > 0, "and populates (%d records)" % _npc_records(5, mark))
	t.eq(core.stat_maps_loaded, 2, "two maps loaded in this run")
	t.check(d > 0, "Di had joined")


func _test_rejections() -> void:
	t.begin("MAP_SELECT: unknown ids, non-pickers, malformed and repeated selections are refused")
	_make()
	var a := _join(1, "Ana")
	_join(2, "Bo")
	var mark := tr.sent.size()
	core.packet(2, NetMessages.encode_map_select("grid"))
	t.check(core.in_lobby(), "Bo is not the picker")
	t.eq(tr.of_type(2, P.MSG_NOTICE, mark).size(), 1, "Bo gets a notice")
	for bad: String in ["nowhere", "../../etc/passwd", "GRID", "grid2", "tokyo_centre"]:
		core.packet(1, NetMessages.encode_map_select(bad))
		t.check(core.in_lobby() and core.sim == null, "'%s' is not on the server's list" % bad)
		now += 300
		core.now_ms = now
	var violations := core.stat_violations
	t.check(violations >= 5, "refusals are counted (%d)" % violations)
	var raw := NetMessages.encode_map_select("grid")
	raw.append(0)
	var malformed := core.stat_malformed
	core.packet(1, raw)
	t.check(core.in_lobby() and core.stat_malformed == malformed + 1, "trailing bytes: malformed, not acted on")
	raw = NetMessages.encode_map_select("grid")
	raw[2] = 250
	core.packet(1, raw)
	t.check(core.in_lobby() and core.stat_malformed == malformed + 2, "lying length: malformed")
	t.eq(tr.of_type(1, P.MSG_MAP_CHANGED, mark).size(), 0, "no MAP_CHANGED was sent for any of it")
	# Flood: the event limiter (10/s, burst 20) drops the excess.
	now += 5000
	core.now_ms = now
	var limited := core.stat_rate_limited
	for i: int in 60:
		core.packet(1, NetMessages.encode_map_select("nowhere"))
	t.check(core.stat_rate_limited - limited >= 35, "a MAP_SELECT flood is rate-limited (%d dropped)" % (core.stat_rate_limited - limited))
	now += 5000
	core.now_ms = now
	core.packet(1, NetMessages.encode_map_select("grid"))
	t.eq(core.map_id, "grid", "the picker can still choose afterwards")
	mark = tr.sent.size()
	core.packet(1, NetMessages.encode_map_select("grid"))
	t.eq(tr.of_type(2, P.MSG_MAP_CHANGED, mark).size(), 0, "a second selection is refused (already chosen)")
	t.eq(tr.of_type(1, P.MSG_NOTICE, mark).size(), 1, "with a notice")
	t.check(a == 1, "ids")
	# Before HELLO nothing but HELLO is read.
	core.peer_connected(9, "192.168.1.99")
	core.packet(9, NetMessages.encode_map_select("grid"))
	t.eq((core.sessions[9] as ServerCore.Session).state, ServerCore.ST_PENDING, "MAP_SELECT before HELLO is ignored")


func _test_picker_handover() -> void:
	t.begin("picker leaves before choosing: the next player gets the picker")
	_make()
	var a := _join(1, "Ana")
	var b := _join(2, "Bo")
	var c := _join(3, "Cy")
	t.eq(core.picker_id, a, "Ana picks first")
	var mark := tr.sent.size()
	core.peer_disconnected(1)
	t.eq(core.picker_id, b, "Bo (the longest-connected) is next")
	for peer: int in [2, 3]:
		var mc := NetMessages.decode_map_changed(_last(peer, P.MSG_MAP_CHANGED, mark))
		t.eq([mc.get("state"), mc.get("picker")], [P.MAP_LOBBY, b], "peer %d is told the new picker" % peer)
	now += 300
	core.packet(3, NetMessages.encode_map_select("grid"))
	t.check(core.in_lobby(), "Cy still cannot pick")
	core.peer_disconnected(2)
	t.eq(core.picker_id, c, "then Cy")
	core.peer_disconnected(3)
	t.eq(core.picker_id, 0, "nobody left: no picker")
	_tick(200)
	t.check(core.in_lobby(), "an empty lobby stays a lobby")
	var d := _join(4, "Di")
	t.eq([core.picker_id, _welcome(4).get("picker")], [d, d], "the next arrival picks")
	now += 300
	core.packet(4, NetMessages.encode_map_select("grid"))
	t.eq(core.map_id, "grid", "and can")


func _test_fixed_mode() -> void:
	t.begin("map_select=fixed: the configured map from the start, MAP_SELECT never accepted")
	_make(["--map-select=fixed", "--map=grid"])
	t.check(not core.first_player_mode and not core.in_lobby() and core.map_id == "grid" and core.sim != null, "grid loaded at boot")
	var a := _join(1, "Ana")
	var w := _welcome(1)
	t.eq([w.get("map_state"), w.get("map_id"), w.get("picker")], [P.MAP_LOADED, "grid", 0], "WELCOME: loaded, no picker")
	core.packet(1, NetMessages.encode_map_select("grid"))
	t.eq(tr.of_type(1, P.MSG_MAP_CHANGED).size(), 0, "selection refused")
	core.peer_disconnected(1)
	_tick(400)
	t.check(not core.in_lobby() and core.sim != null, "a fixed server never unloads its map")
	t.check(a == 1, "id")
	var cfg := ServerConfig.new()
	cfg.load_all(PackedStringArray(["--map-select=sometimes", "--lobby-grace-s=-5"]), false)
	t.eq([cfg.s("map_select"), cfg.f("lobby_grace_s"), cfg.errors.size()], ["first_player", 0.0, 1], "config: bad map_select reported, grace clamped")
	_make(["--npc-mode=agent"])
	t.check(not core.first_player_mode and not core.in_lobby(), "npc_mode=agent keeps the fixed behaviour")


func _test_modes_and_boards() -> void:
	t.begin("handling mode: HELLO, roster, change relay, validation")
	_make(["--map-select=fixed"])
	var a := _join(1, "Ana", P.MODE_ARCADE)
	var b := _join(2, "Bo")
	t.eq(_welcome(2).roster[0].mode, P.MODE_ARCADE, "roster carries Ana's mode")
	t.eq(NetMessages.decode_player_join(_last(1, P.MSG_PLAYER_JOIN)).get("mode"), P.MODE_REALISTIC, "join broadcast carries Bo's mode")
	var mark := tr.sent.size()
	core.packet(2, NetMessages.encode_player_mode(P.MODE_ARCADE))
	var pm := NetMessages.decode_player_mode_s2c(_last(1, P.MSG_PLAYER_MODE, mark))
	t.eq([pm.get("id"), pm.get("mode")], [b, P.MODE_ARCADE], "Ana hears Bo went Arcade")
	t.eq(core.session_of_player(b).mode, P.MODE_ARCADE, "stored")
	mark = tr.sent.size()
	now += 300
	core.packet(2, NetMessages.encode_player_mode(P.MODE_ARCADE))
	t.eq(tr.of_type(1, P.MSG_PLAYER_MODE, mark).size(), 0, "no relay when nothing changed")
	var bad := NetMessages.encode_player_mode(1)
	bad[2] = 9
	var malformed := core.stat_malformed
	core.packet(2, bad)
	t.eq([core.session_of_player(b).mode, core.stat_malformed], [P.MODE_ARCADE, malformed + 1], "mode 9 is malformed")
	core.packet(2, NetMessages.encode_player_mode_relay(a, P.MODE_REALISTIC))
	t.eq(core.session_of_player(a).mode, P.MODE_ARCADE, "a client cannot set someone else's mode")

	t.begin("lap boards: Arcade laps go to their own board, existing rows stay Realistic")
	t.eq([ServerCore.lap_board(3, P.MODE_REALISTIC), ServerCore.lap_board(3, P.MODE_ARCADE)], ["lap:3", "lap:3:arcade"], "board names")
	t.check(Leaderboards.lower_is_better("lap:3:arcade"), "arcade lap boards sort by time")
	core.boards.submit("lap:3", "Old", 61000)                     # a row from before modes existed
	core.gates.add_venue(3, "loop", TimingGates.Kind.RACE_CIRCUIT, [[Vector3(0, 0, 0), Vector3(10, 0, 0)], [Vector3(200, 0, 0), Vector3(210, 0, 0)]])
	now += 2000
	for peer: int in [1, 2]:
		_state(peer, Vector3(5, 1, 0))
	_tick(2)
	# Bo (Arcade now) and a Realistic rider each do a lap of 40 s.
	core.packet(2, NetMessages.encode_player_mode(P.MODE_REALISTIC))
	var laps := 0
	for lap_mode: int in [P.MODE_REALISTIC, P.MODE_ARCADE]:
		now += 1000
		core.now_ms = now
		core.packet(2, NetMessages.encode_player_mode(lap_mode))
		_state(2, Vector3(5, 1, 0))
		core.packet(2, NetMessages.encode_gate_cross(3, 0, now))
		for step: int in 40:
			now += 1000
			_state(2, Vector3(5.0 + 4.875 * (step + 1), 1, 0) if step < 39 else Vector3(205, 1, 0))
			core.tick(1.0 / 60.0, now)
		core.packet(2, NetMessages.encode_gate_cross(3, 1, now))
		for step: int in 40:
			now += 1000
			_state(2, Vector3(205.0 - 5.0 * (step + 1), 1, 0))
			core.tick(1.0 / 60.0, now)
		core.packet(2, NetMessages.encode_gate_cross(3, 0, now))
		laps += 1
	t.check(core.boards.get_value("lap:3", "Bo") > 0, "the Realistic lap is on lap:3 (%d ms)" % core.boards.get_value("lap:3", "Bo"))
	t.check(core.boards.get_value("lap:3:arcade", "Bo") > 0, "the Arcade lap is on lap:3:arcade (%d ms)" % core.boards.get_value("lap:3:arcade", "Bo"))
	t.eq(core.boards.get_value("lap:3", "Old"), 61000, "the pre-existing row is untouched (Realistic board)")
	t.eq(core.boards.get_value("lap:3:arcade", "Old"), 0, "and is not on the Arcade board")
	t.eq(laps, 2, "two laps ridden")


func _best(peer: int, from: int = 0) -> Array:
	var data := _last(peer, P.MSG_SCOREBOARD, from)
	return (NetMessages.decode_scoreboard(data).get("rows", []) as Array) if not data.is_empty() else []


func _test_scoreboard() -> void:
	t.begin("scoreboard: best single banked combo per player, sent on change and to joiners")
	_make()
	var a := _join(1, "Ana")
	core.packet(1, NetMessages.encode_map_select("grid"))
	var b := _join(2, "Bo", P.MODE_ARCADE)
	var rows := _best(2)
	t.eq(rows.size(), 2, "the joiner gets the whole board")
	var mark := tr.sent.size()
	_wait(0.5)
	core.packet(1, NetTestUtil.combo(12000, 120, 8.5, P.MODE_REALISTIC))
	rows = _best(2, mark)
	t.eq([rows[0].id, rows[0].best, rows[1].id, rows[1].best, rows[1].mode], [a, 12000, b, 0, P.MODE_ARCADE], "Ana leads, modes attached")
	t.eq(tr.of_type(1, P.MSG_SCOREBOARD, mark).size(), 1, "one broadcast for the change")
	mark = tr.sent.size()
	_wait(0.5)
	core.packet(1, NetTestUtil.combo(9000, 90, 5.0, P.MODE_REALISTIC))
	t.eq(tr.of_type(2, P.MSG_SCOREBOARD, mark).size(), 0, "a lower combo changes nothing: no broadcast")
	t.eq(core.session_of_player(a).best_score, 12000, "best kept")
	_wait(0.5)
	core.packet(2, NetTestUtil.combo(30000, 300, 40.0, P.MODE_ARCADE))
	rows = _best(1, mark)
	t.eq([rows[0].id, rows[0].best, rows[1].id], [b, 30000, a], "Bo overtakes: sorted best first")

	t.begin("scoreboard: bounds, rate limit, leavers, reset on map change")
	mark = tr.sent.size()
	var rejected := core.stat_combo_rejected
	for bad: PackedByteArray in [NetMessages.encode_combo_banked(0, 0, 2.0, 0, [&"wheelie"]),
			NetMessages.encode_combo_banked(core.boards.max_combo_score + 1, 0, 2.0, 0, [&"wheelie"]),
			NetMessages.encode_combo_banked(4000000000, 0, 2.0, 0, [&"wheelie"]),
			NetMessages.encode_combo_banked(50000, 0, 4.0, 0, [&"wheelie", &"stoppie"]),
			NetMessages.encode_combo_banked(50000, 0, 2.0, 0, [&"backflip", &"spin_360", &"superman"])]:
		_wait(1.5)
		core.packet(1, bad)
	t.eq(core.session_of_player(a).best_score, 12000, "zero / above the cap / u32 max / more than the list can pay / flips nobody saw: refused")
	t.eq(core.stat_combo_rejected - rejected, 5, "each one counted")
	t.eq(tr.of_type(2, P.MSG_SCOREBOARD, mark).size(), 0, "nothing broadcast")
	t.eq(tr.of_type(1, P.MSG_NOTICE, mark).size(), 5, "the sender is told every time")
	core.boards.max_combo_score = 12500
	_wait(1.5)
	core.packet(1, NetTestUtil.combo(13000, 0, 20.0))
	t.eq(core.session_of_player(a).best_score, 12000, "a believable combo above Leaderboards.max_combo_score is still refused")
	_wait(1.5)
	core.packet(1, NetTestUtil.combo(12400, 0, 20.0))
	t.eq(core.session_of_player(a).best_score, 12400, "and one below it counts")
	core.boards.max_combo_score = 5_000_000
	_wait(3.0)
	var limited := core.stat_rate_limited
	var flood := NetTestUtil.stunts_for(31000, 40.0, 0, 1)
	for i: int in 30:
		core.packet(2, NetMessages.encode_combo_banked(31000 + i, 0, 40.0, 1, flood))
	t.check(core.stat_rate_limited - limited >= 20, "a combo flood is rate-limited (%d dropped)" % (core.stat_rate_limited - limited))
	t.check(core.session_of_player(b).best_score < 31029, "so the flood's last score did not land")
	mark = tr.sent.size()
	core.peer_disconnected(2)
	rows = _best(1, mark)
	t.eq([rows.size(), rows[0].id], [1, a], "a player who leaves drops off the board")
	var c := _join(3, "Cy")
	t.eq(core.session_of_player(c).best_score, 0, "a new player starts at 0")
	# Everyone leaves, the map unloads, the next session starts clean.
	core.peer_disconnected(1)
	core.peer_disconnected(3)
	_tick(140)
	t.check(core.in_lobby(), "back in the lobby")
	var d := _join(4, "Ana")
	rows = _best(4)
	t.eq([rows.size(), rows[0].best], [1, 0], "same name, new session: best is 0 again")
	core.packet(4, NetTestUtil.combo(700, 7, 2.0))
	now += 400
	mark = tr.sent.size()
	core.packet(4, NetMessages.encode_map_select("grid"))
	rows = _best(4, mark)
	t.eq([rows.size(), rows[0].best], [1, 0], "choosing the map resets the board (lobby scores do not carry over)")
	t.check(core.boards.get_value("best_combo", "Ana") >= 12400, "the persistent all-time board is untouched by resets")
	t.check(d > 0 and c > 0, "ids")

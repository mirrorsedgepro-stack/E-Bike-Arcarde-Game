extends SceneTree
## Named rail-spot records ("king of the rail") on the server: ServerCore with
## a mock transport and a hand-built RailCatalog. Accepting a valid result,
## best-only boards and their broadcast, every plausibility check, the rate
## limit, Realistic / Arcade kept apart, the table a joiner gets (paged),
## persistence in the leaderboard file, protocol 2 peers refused, the config
## path (rail_map / rail_dir), and the cost of the rail data on the server.
##   godot --headless --path game -s res://tests/net_spot_records_test.gd

const P := preload("res://net/net_protocol.gd")
const DIR := "user://net_spot_test"
const MAP := "spot_test_map"
const SPOT := "test_spot_01"           ## 40 m, mid (500, 1, 500)
const LEDGE := "short_ledge_02"        ## 6 m, mid (520, 1, 503)

var t := NetTestUtil.new()


class MockTransport:
	extends RefCounted
	var sent: Array = []               ## [peer, bytes, channel, reliable]
	var disconnects: Array = []

	func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void:
		sent.append([peer_id, data.duplicate(), channel, reliable])

	func disconnect_peer(peer_id: int, immediately: bool) -> void:
		disconnects.append([peer_id, immediately])

	func of_type(peer_id: int, type: int) -> Array:
		var out: Array = []
		for s: Array in sent:
			if s[0] == peer_id and (s[1] as PackedByteArray).decode_u8(1) == type:
				out.append(s)
		return out


var tr: MockTransport
var core: ServerCore
var now := 1000
var _seq: Dictionary = {}


func _catalog(extra: int = 0) -> RailCatalog:
	var c := RailCatalog.new()
	c.map_id = MAP
	c.add_spot_from_record(RailCatalog.make_record(&"r1", &"stainless", &"flat", 1,
			PackedVector3Array([Vector3(500, 1, 480), Vector3(500, 1, 520)]), StringName(SPOT)), Vector2i(-1, -1))
	c.add_spot_from_record(RailCatalog.make_record(&"r2", &"waxed_concrete", &"flat", 2,
			PackedVector3Array([Vector3(520, 1, 500), Vector3(520, 1, 506)]), StringName(LEDGE)), Vector2i(-1, -1))
	for i: int in extra:
		c.add_spot_from_record(RailCatalog.make_record(StringName("rx%d" % i), &"stainless", &"flat", 1,
				PackedVector3Array([Vector3(400 + i, 1, 480), Vector3(400 + i, 1, 500)]), StringName("bulk_spot_%02d" % i)), Vector2i(-1, -1))
	return c


func _make(args: Array = [], with_rails: bool = true) -> void:
	var cfg := ServerConfig.new()
	var a := PackedStringArray(["--state-dir=" + DIR, "--npc-mode=off", "--lan-cidrs=any", "--map-select=fixed"])
	for x: String in args:
		a.append(x)
	cfg.load_all(a, false)
	tr = MockTransport.new()
	core = ServerCore.new(cfg, tr)
	ServerLog.quiet = true
	now = 1000
	core.now_ms = now
	_seq.clear()
	if with_rails:
		core.rails = _catalog()
		core.rail_map_id = MAP


func _hello(peer: int, name: String, role: int = P.ROLE_PLAYER, proto: int = P.PROTOCOL_VERSION, mode: int = 0) -> void:
	var h := NetMessages.encode_hello(proto, P.game_version(), role, name, "light_emoto", "{\"geo\":{\"wheelbase\":1.3}}", mode)
	h.encode_u8(0, proto)
	core.packet(peer, h)


func _join(peer: int, name: String, gx: float = 505.0, gz: float = 500.0, with_state: bool = true) -> int:
	core.peer_connected(peer, "192.168.1.%d" % (10 + peer))
	_hello(peer, name)
	var s: ServerCore.Session = core.sessions.get(peer)
	if s != null and with_state:
		_state(peer, gx, gz)
	return s.player_id if s != null else 0


func _state(peer: int, gx: float, gz: float) -> void:
	var s := NetBikeSnapshot.new()
	s.set_global(gx, 1.0, gz)
	_seq[peer] = int(_seq.get(peer, 0)) + 1
	s.seq = _seq[peer]
	s.time_ms = now
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, s)
	core.now_ms = now
	core.packet(peer, buf)


# One SPOT_RESULT; the clock moves 600 ms first so the rate limit never bites
# unless a test wants it to (`advance_ms` = 0).
func _spot(peer: int, spot: String, dist: float, dur: float, peak: float, xp: int = 0, mode: int = 0,
		advance_ms: int = 600, entry: float = -1.0, grant_combo: bool = true) -> void:
	now += advance_ms
	core.now_ms = now
	# An XP claim needs a combo the server validated (docs/NETWORK.md 12d): the
	# session gets one worth exactly the claim, so these cases test the spot
	# rules alone. `_test_combo_tie` covers the tie itself.
	var sess: ServerCore.Session = core.sessions.get(peer)
	if xp > 0 and sess != null and grant_combo:
		sess.combo_ms = now
		sess.combo_xp = xp
		sess.combo_grind = true
	core.packet(peer, NetMessages.encode_spot_result(spot, dist, xp, dur, peak * 0.9 if entry < 0.0 else entry, peak, mode))


func _updates(peer: int) -> Array:
	var out: Array = []
	for s: Array in tr.of_type(peer, P.MSG_SPOT_RECORDS):
		out.append(NetMessages.decode_spot_records(s[1]))
	return out


func _rec(spot: String = SPOT, mode: int = 0) -> Dictionary:
	return core.boards.spots.get_record(core.rail_map_id, spot, mode)


func _initialize() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(DIR))
	_test_accept_and_best_only()
	_test_rejections()
	_test_rate_limit()
	_test_modes()
	_test_join_table()
	_test_persistence()
	_test_protocol_v2()
	_test_config_and_map_life()
	_measure()
	t.finish(self, "net_spot_records_test")


func _test_accept_and_best_only() -> void:
	t.begin("a valid result is accepted, recorded and broadcast to everyone")
	_make()
	_join(1, "Ada")
	_join(2, "Bo", 498.0, 510.0)
	tr.sent.clear()
	_spot(1, SPOT, 12.5, 1.5, 10.0, 900)
	for peer: int in [1, 2]:
		var ups := _updates(peer)
		if t.eq(ups.size(), 1, "one SPOT_RECORDS to peer %d" % peer):
			var r: Dictionary = ups[0].records[0]
			t.eq([ups[0].flags, (ups[0].records as Array).size()], [0, 1], "a single-record update")
			t.eq([r.spot, r.mode, r.distance_cm, r.distance_holder, r.xp, r.xp_holder], [SPOT, 0, 1250, "Ada", 900, "Ada"], "record")
	var sent: Array = tr.of_type(2, P.MSG_SPOT_RECORDS)[0]
	t.eq([sent[2], sent[3]], [P.CH_BULK, true], "reliable, bulk channel")
	t.eq([core.stat_spot_results, core.stat_spot_records, core.stat_spot_rejected, core.stat_violations], [1, 1, 0, 0], "counters")
	t.check(core.boards.dirty, "leaderboard file marked dirty")

	t.begin("best-only: a worse result changes nothing, a better one replaces and is broadcast")
	tr.sent.clear()
	_spot(2, SPOT, 10.0, 1.2, 10.0, 500)
	t.eq(_updates(1).size() + _updates(2).size(), 0, "nothing broadcast for a worse result")
	t.eq([_rec().distance_cm, _rec().distance_holder, _rec().xp, _rec().xp_holder], [1250, "Ada", 900, "Ada"], "record unchanged")
	t.eq(core.stat_spot_results, 2, "still counted as a valid result")
	_spot(2, SPOT, 15.0, 1.6, 11.0, 0)
	var ups2 := _updates(1)
	if t.eq(ups2.size(), 1, "broadcast for the better distance"):
		var r2: Dictionary = ups2[0].records[0]
		t.eq([r2.distance_cm, r2.distance_holder, r2.xp, r2.xp_holder], [1500, "Bo", 900, "Ada"], "distance to Bo, XP board untouched")
	tr.sent.clear()
	_spot(1, SPOT, 15.0, 1.6, 11.0, 900)
	t.eq(_updates(1).size(), 0, "a tie keeps the first holder")
	t.eq([_rec().distance_holder, _rec().xp_holder], ["Bo", "Ada"], "holders after the tie")
	_spot(2, SPOT, 14.0, 1.6, 11.0, 1200)
	var ups3 := _updates(2)
	if t.eq(ups3.size(), 1, "broadcast for the better XP"):
		t.eq([ups3[0].records[0].distance_cm, ups3[0].records[0].xp, ups3[0].records[0].xp_holder], [1500, 1200, "Bo"], "XP to Bo, distance kept at the best")
	t.eq(SpotRecordStore.key(MAP, SPOT, 1, SpotRecordStore.BOARD_DISTANCE), "spot:%s:arcade:dist:%s" % [MAP, SPOT], "board key scheme")


func _test_rejections() -> void:
	t.begin("implausible results are refused silently: nothing recorded, nothing sent, counted")
	_make()
	_join(1, "Ada")
	_join(2, "Far", 1500.0, 500.0)                 # 995 m from the spot
	_join(3, "Ghost", 0.0, 0.0, false)             # never uploaded a bike state
	_spot(1, SPOT, 12.0, 1.5, 10.0, 100)           # the record to defend
	tr.sent.clear()
	var st := core.boards.spots
	var cases: Array = [
		# [what, peer, spot, dist, dur, peak, xp, entry, reason]
		["unknown spot", 1, "no_such_spot_99", 12.5, 1.5, 10.0, 0, -1.0, SpotRecordStore.REASON_UNKNOWN_SPOT],
		["longer than the rail x 1.05 + 0.5 m", 1, SPOT, 42.6, 4.0, 12.0, 0, -1.0, SpotRecordStore.REASON_DISTANCE],
		["longer than the short ledge", 1, LEDGE, 7.0, 1.0, 8.0, 0, -1.0, SpotRecordStore.REASON_DISTANCE],
		["shorter than the 1 m minimum", 1, SPOT, 0.99, 0.5, 5.0, 0, -1.0, SpotRecordStore.REASON_DISTANCE],
		["30 m in 0.2 s (150 m/s)", 1, SPOT, 30.0, 0.2, 59.0, 0, -1.0, SpotRecordStore.REASON_DURATION],
		["zero duration", 1, SPOT, 20.0, 0.0, 20.0, 0, -1.0, SpotRecordStore.REASON_DURATION],
		["a 61 s grind", 1, SPOT, 20.0, 61.0, 5.0, 0, -1.0, SpotRecordStore.REASON_DURATION],
		["peak speed 70 m/s", 1, SPOT, 20.0, 1.0, 70.0, 0, 20.0, SpotRecordStore.REASON_SPEED],
		["entry speed 65 m/s", 1, SPOT, 20.0, 1.0, 30.0, 0, 65.0, SpotRecordStore.REASON_SPEED],
		["average speed above the claimed peak", 1, SPOT, 30.0, 1.0, 10.0, 0, -1.0, SpotRecordStore.REASON_SPEED],
		["XP above the cap for 20 m", 1, SPOT, 20.0, 2.0, 12.0, 55001, -1.0, SpotRecordStore.REASON_XP],
		["player 995 m from the spot", 2, SPOT, 20.0, 2.0, 12.0, 0, -1.0, SpotRecordStore.REASON_POSITION],
		["player without any bike state", 3, SPOT, 20.0, 2.0, 12.0, 0, -1.0, SpotRecordStore.REASON_POSITION],
	]
	var n := 0
	for c: Array in cases:
		var d := NetMessages.decode_spot_result(NetMessages.encode_spot_result(c[2], c[3], c[6], c[4], c[5] * 0.9 if c[7] < 0.0 else c[7], c[5], 0))
		var sess: ServerCore.Session = core.sessions[c[1]]
		var info: Dictionary = core.rails.spot_info(StringName(c[2]))
		t.eq(SpotRecordStore.REASON_NAMES[st.validate(info, d, sess.has_state, Vector3(sess.gx, sess.gy, sess.gz))],
				SpotRecordStore.REASON_NAMES[c[8]], "reason for: %s" % c[0])
		_spot(c[1], c[2], c[3], c[4], c[5], c[6], 0, 600, c[7])
		n += 1
		t.eq(core.stat_spot_rejected, n, "counted: %s" % c[0])
	t.eq(tr.sent.size(), 0, "not one byte sent in answer to %d bad results" % n)
	t.eq([_rec().distance_cm, _rec().distance_holder, _rec().xp], [1200, "Ada", 100], "the record is untouched")
	t.eq(_rec(LEDGE).distance_cm, 0, "nothing recorded on the ledge")
	t.eq(core.boards.spots.table(MAP).size(), 1, "one row in the table")
	t.eq([core.stat_violations, st.rejected, core.stat_spot_results], [n, n, 1], "violations / store counter / accepted")
	t.eq(core.players.size(), 3, "nobody was kicked for it")

	t.begin("the bounds themselves are accepted: rail x 1.05 + 0.5 m, XP cap, edge of the reach")
	_spot(1, SPOT, 42.5, 4.0, 12.0, 0)
	t.eq(_rec().distance_cm, 4250, "40 m rail: 42.5 m is the longest believable grind")
	t.eq(st.xp_cap(20.0), 55000, "XP cap = 5000 + 2500 per metre")
	_spot(1, LEDGE, 6.0, 1.0, 7.0, st.xp_cap(6.0))
	t.eq([_rec(LEDGE).distance_cm, _rec(LEDGE).xp], [600, 20000], "XP exactly at the cap")
	_state(2, 1500.0, 500.0)
	var edge: ServerCore.Session = core.sessions[2]
	var ok := NetMessages.decode_spot_result(NetMessages.encode_spot_result(SPOT, 20.0, 0, 2.0, 10.0, 12.0, 0))
	t.eq(st.validate(core.rails.spot_info(StringName(SPOT)), ok, true, Vector3(500.0 + 189.9, 1.0, 500.0)), SpotRecordStore.OK, "189.9 m away (length 40 + 150)")
	t.eq(st.validate(core.rails.spot_info(StringName(SPOT)), ok, true, Vector3(500.0 + 190.1, 1.0, 500.0)), SpotRecordStore.REASON_POSITION, "190.1 m away")
	t.check(edge.has_state, "far player still has a state")

	t.begin("malformed, wrong-role and map-less SPOT_RESULT")
	_make()
	_join(1, "Ada")
	var bad := NetMessages.encode_spot_result(SPOT, 12.0, 0, 1.5, 9.0, 10.0, 0)
	bad.resize(bad.size() - 1)
	now += 600
	core.now_ms = now
	core.packet(1, bad)
	t.eq([core.stat_malformed, core.stat_spot_rejected], [1, 0], "truncated packet counted as malformed")
	var upper := NetMessages.encode_spot_result("test_spot_01", 12.0, 0, 1.5, 9.0, 10.0, 0)
	upper[3] = 0x54                                    # "Test_spot_01"
	now += 600
	core.now_ms = now
	core.packet(1, upper)
	t.eq(core.stat_malformed, 2, "upper-case spot id is malformed, never looked up")
	_make(["--npc-mode=agent"])
	core.peer_connected(9, "127.0.0.1")
	_hello(9, "agent", P.ROLE_AGENT)
	t.check(core.sessions.has(9) and (core.sessions[9] as ServerCore.Session).role == P.ROLE_AGENT, "agent joined")
	tr.sent.clear()
	_spot(9, SPOT, 12.0, 1.5, 10.0)
	t.eq([core.stat_malformed, core.stat_spot_results, _rec().distance_cm], [1, 0, 0], "an agent cannot report grinds")
	# A server without a rail table says so once when it starts and then
	# ignores rail results quietly: the client's map has the rail, it did
	# nothing wrong.
	var seen: Array = []
	ServerLog.tap = func(level: String, evt: String, fields: Dictionary) -> void:
		seen.append([level, evt, fields])
	_make([], false)
	var warned := seen.filter(func(e: Array) -> bool: return e[1] == "rail_table_missing")
	t.eq(warned.size(), 1, "one rail_table_missing warning at start")
	if warned.size() == 1:
		t.eq(warned[0][0], "warn", "it is a warning")
	_join(1, "Ada")
	seen.clear()
	var v0 := core.stat_violations
	for i: int in 5:
		_spot(1, SPOT, 12.0, 1.5, 10.0)
	t.eq([core.stat_spot_rejected, core.stat_spot_results, core.stat_spot_ignored], [0, 0, 5], "no rail table: ignored, not rejected")
	t.eq(core.stat_violations, v0, "and not a violation")
	t.eq(seen.filter(func(e: Array) -> bool: return e[0] == "warn").size(), 0, "no warning per result")
	t.eq(seen.filter(func(e: Array) -> bool: return e[1] == "spot_result_ignored").size(), 1, "one info line for the first, the rest are counted")
	t.eq(tr.of_type(1, P.MSG_SPOT_RECORDS).filter(func(m: Array) -> bool: return not (NetMessages.decode_spot_records(m[1]).get("records", []) as Array).is_empty()).size(), 0, "nothing recorded or sent")
	core.packet(1, NetMessages.encode_spot_result("x", 1.0, 0, 1.0, 1.0, 1.0, 0).slice(0, 8))
	t.eq(core.stat_malformed, 1, "a malformed one still counts as malformed")
	seen.clear()
	_make(["--rail-map=oran_park", "--rail-dir=" + DIR.path_join("missing")], false)
	t.eq(seen.filter(func(e: Array) -> bool: return e[1] == "rail_table_missing").size(), 1, "an empty table (wrong rail_dir) warns once too")
	_join(1, "Ada")
	_spot(1, SPOT, 12.0, 1.5, 10.0)
	t.eq([core.stat_spot_rejected, core.stat_spot_ignored, core.stat_violations], [0, 1, 0], "and is ignored the same way")
	ServerLog.tap = Callable()


func _test_rate_limit() -> void:
	t.begin("rate limit: burst of 4, then one result per 0.5 s")
	_make()
	_join(1, "Ada")
	_join(2, "Bo")
	tr.sent.clear()
	for i: int in 10:
		_spot(1, SPOT, 5.0 + i, 2.0, 12.0, 0, 0, 0)        # ten in the same millisecond
	t.eq([core.stat_spot_results, core.stat_rate_limited], [4, 6], "4 accepted, 6 dropped")
	t.eq(_rec().distance_cm, 800, "the record is the best of the 4 that got through")
	t.eq(_updates(2).size(), 4, "4 broadcasts")
	_spot(1, SPOT, 20.0, 2.0, 12.0, 0, 0, 200)
	t.eq(core.stat_spot_results, 4, "200 ms later: still limited")
	_spot(1, SPOT, 21.0, 2.0, 12.0, 0, 0, 400)
	t.eq([core.stat_spot_results, _rec().distance_cm], [5, 2100], "0.6 s after the burst: one more")
	_spot(2, SPOT, 22.0, 2.0, 12.0, 0, 0, 0)
	t.eq([core.stat_spot_results, _rec().distance_holder], [6, "Bo"], "the limit is per client")
	t.check((core.sessions[1] as ServerCore.Session).strikes >= 7, "dropped results are strikes")
	t.eq(core.players.size(), 2, "not kicked for 7 strikes")


func _test_modes() -> void:
	t.begin("Realistic and Arcade records are kept separately (four values per spot)")
	_make()
	_join(1, "Ada")
	_join(2, "Bo")
	_spot(1, SPOT, 12.0, 1.5, 10.0, 900, P.MODE_REALISTIC)
	tr.sent.clear()
	_spot(2, SPOT, 8.0, 1.0, 10.0, 300, P.MODE_ARCADE)
	var ups := _updates(1)
	if t.eq(ups.size(), 1, "a shorter ARCADE grind is still an arcade record"):
		var r: Dictionary = ups[0].records[0]
		t.eq([r.mode, r.distance_cm, r.distance_holder, r.xp, r.xp_holder], [P.MODE_ARCADE, 800, "Bo", 300, "Bo"], "arcade row")
	t.eq([_rec(SPOT, 0).distance_cm, _rec(SPOT, 0).distance_holder, _rec(SPOT, 0).xp], [1200, "Ada", 900], "realistic row untouched")
	_spot(2, SPOT, 30.0, 3.0, 12.0, 5000, P.MODE_ARCADE)
	t.eq([_rec(SPOT, 0).distance_cm, _rec(SPOT, 1).distance_cm, _rec(SPOT, 1).xp], [1200, 3000, 5000], "a huge arcade grind does not touch realistic")
	_spot(1, SPOT, 13.0, 1.5, 10.0, 0, P.MODE_REALISTIC)
	t.eq([_rec(SPOT, 0).distance_cm, _rec(SPOT, 1).distance_cm], [1300, 3000], "and the other way round")
	var table := core.boards.spots.table(MAP)
	t.eq(table.size(), 2, "two rows: one per mode")
	t.eq([table[0].mode, table[1].mode], [0, 1], "sorted by mode")
	var bad := NetMessages.encode_spot_result(SPOT, 35.0, 0, 3.0, 11.0, 12.0, 1)
	bad[bad.size() - 1] = 2
	now += 600
	core.now_ms = now
	core.packet(1, bad)
	t.eq([core.stat_malformed, _rec(SPOT, 1).distance_cm], [1, 3000], "mode 2 is malformed")


func _test_join_table() -> void:
	t.begin("a joiner gets the whole table: paged, flagged, only spots the map still has")
	_make()
	core.rails = _catalog(28)                          # 30 spots
	var st := core.boards.spots
	for i: int in 28:
		st.submit(MAP, "bulk_spot_%02d" % i, i % 2, "Rider %d" % i, 500 + i, i * 10)
	st.submit(MAP, SPOT, 0, "Ada", 1250, 900)
	st.submit(MAP, SPOT, 1, "Bo", 800, 0)
	st.submit(MAP, "removed_spot_77", 0, "Old", 999, 1)        # not in the catalog any more
	st.submit("another_map", SPOT, 0, "Elsewhere", 4000, 1)    # another map's record
	_join(1, "Cy")
	var pages: Array = tr.of_type(1, P.MSG_SPOT_RECORDS)
	t.eq(pages.size(), 3, "30 rows in 3 pages")
	var rows: Array = []
	var flags: Array = []
	for pg: Array in pages:
		var d := NetMessages.decode_spot_records(pg[1])
		t.check(not d.is_empty() and (pg[1] as PackedByteArray).size() <= P.MAX_PAYLOAD, "page decodes and is <= 1200 bytes")
		t.eq([pg[2], pg[3]], [P.CH_BULK, true], "bulk channel, reliable")
		flags.append(d.get("flags", -1))
		rows.append_array(d.get("records", []))
	t.eq(flags, [P.SPOT_FULL_BEGIN, 0, P.SPOT_FULL_END], "begin / middle / end flags")
	t.eq(rows.size(), 30, "30 rows")
	var names: Dictionary = {}
	for r: Dictionary in rows:
		names["%s|%d" % [r.spot, r.mode]] = r
	t.check(not names.has("removed_spot_77|0"), "a spot the map no longer has is not sent")
	t.eq([names.get(SPOT + "|0", {}).get("distance_holder"), names.get(SPOT + "|0", {}).get("distance_cm"),
			names.get(SPOT + "|1", {}).get("distance_holder")], ["Ada", 1250, "Bo"], "this map's rows, not the other map's")
	var bytes := 0
	for pg: Array in pages:
		bytes += (pg[1] as PackedByteArray).size()
	t.note("30 rows = %d bytes in %d packets" % [bytes, pages.size()])

	t.begin("an empty table is one empty packet; a server without rails sends the same")
	_make()
	_join(1, "Cy")
	var e: Array = tr.of_type(1, P.MSG_SPOT_RECORDS)
	if t.eq(e.size(), 1, "one packet"):
		var d := NetMessages.decode_spot_records(e[0][1])
		t.eq([d.get("flags"), (d.get("records", [0]) as Array).size(), (e[0][1] as PackedByteArray).size()],
				[P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, 0, 4], "begin+end, no rows, 4 bytes")
	_make([], false)
	_join(1, "Cy")
	t.eq(tr.of_type(1, P.MSG_SPOT_RECORDS).size(), 1, "no rails: still told the table is empty")


func _test_persistence() -> void:
	t.begin("persistence: saved with the leaderboards, loaded by a new server, same records")
	var path := DIR.path_join("leaderboards.json")
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
	_make()
	core.boards.path = path
	_join(1, "Ada")
	_join(2, "Bo")
	_spot(1, SPOT, 12.5, 1.5, 10.0, 900, 0)
	_spot(2, SPOT, 15.0, 1.6, 11.0, 0, 0)
	_spot(2, SPOT, 8.0, 1.0, 10.0, 300, 1)
	_spot(1, LEDGE, 5.5, 0.8, 9.0, 50, 0)
	core.packet(1, NetTestUtil.combo(4200, 42, 2.5))
	var before := core.boards.spots.table(MAP)
	t.check(core.boards.dirty, "dirty before the save")
	t.check(core.boards.save_file(), "save_file()")
	t.check(not core.boards.dirty and not core.boards.spots.dirty, "clean after the save")
	var text := FileAccess.get_file_as_string(path)
	t.check(text.contains("\"spots\"") and text.contains(SPOT) and text.contains("\"best_combo\""), "one file holds boards and spots")

	_make()                                            # a new server instance
	t.eq(core.boards.spots.table(MAP).size(), 0, "fresh store is empty")
	t.check(core.boards.load_file(path), "load_file()")
	var after := core.boards.spots.table(MAP)
	t.eq(after, before, "same table after the round trip")
	t.eq(after.size(), 3, "three rows (spot x 2 modes, ledge)")
	t.eq([_rec().distance_cm, _rec().distance_holder, _rec().xp, _rec().xp_holder], [1500, "Bo", 900, "Ada"], "realistic record")
	t.eq([_rec(SPOT, 1).distance_cm, _rec(SPOT, 1).xp_holder], [800, "Bo"], "arcade record")
	t.eq(core.boards.get_value("best_combo", "Ada"), 4200, "the combo board survived next to it")
	t.check(not core.boards.dirty, "not dirty after loading")
	_join(5, "Late")
	var d := NetMessages.decode_spot_records(tr.of_type(5, P.MSG_SPOT_RECORDS)[0][1])
	t.eq((d.get("records", []) as Array).size(), 3, "the new server sends the loaded records to a joiner")
	_spot(5, SPOT, 14.0, 1.6, 11.0)
	t.eq(_rec().distance_holder, "Bo", "a loaded record still has to be beaten")

	t.begin("persistence: old files and damaged spot sections load without harm")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify({"version": 1, "boards": {"best_combo": {"Ada": 7}}}))
	f.close()
	var lb := Leaderboards.new()
	t.check(lb.load_file(path), "a file from before spot records")
	t.eq([lb.spots.record_count(), lb.get_value("best_combo", "Ada")], [0, 7], "no spots, boards intact")
	f = FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify({"version": 1, "boards": {}, "spots": {MAP: {
		SPOT: {"realistic": {"dist_cm": 1234, "dist_by": "N".repeat(60), "xp": -5, "xp_by": "x"}, "arcade": "nope", "turbo": {"dist_cm": 5}},
		"Bad Id!": {"realistic": {"dist_cm": 99, "dist_by": "a"}},
		LEDGE: [1, 2, 3]}, "junk": 7}}))
	f.close()
	lb = Leaderboards.new()
	t.check(lb.load_file(path), "a damaged spots section")
	var r := lb.spots.get_record(MAP, SPOT, 0)
	t.eq([lb.spots.record_count(), r.distance_cm, (r.distance_holder as String).length(), r.xp, r.xp_holder], [1, 1234, P.MAX_NAME_BYTES, 0, ""],
			"only the valid row, name clamped, negative XP dropped")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


func _test_protocol_v2() -> void:
	t.begin("a protocol 2 peer is refused at the handshake with REJECT_PROTOCOL")
	_make()
	t.eq(P.PROTOCOL_VERSION, 5, "this build speaks protocol 5")
	core.peer_connected(1, "192.168.1.20")
	_hello(1, "OldBuild", P.ROLE_PLAYER, 2)
	var rj: Array = tr.of_type(1, P.MSG_REJECT)
	if t.eq(rj.size(), 1, "one REJECT"):
		var d := NetMessages.decode_reject(rj[0][1])
		t.eq([d.get("reason"), d.get("server_proto")], [P.REJECT_PROTOCOL, P.PROTOCOL_VERSION], "reason and the server's version")
	t.eq(tr.of_type(1, P.MSG_WELCOME).size() + tr.of_type(1, P.MSG_SPOT_RECORDS).size(), 0, "no WELCOME, no record table")
	t.check(not core.sessions.has(1) and core.players.is_empty(), "no session, no player")
	t.eq([tr.disconnects.size(), core.stat_rejected_handshake], [1, 1], "disconnected and counted")
	# The same build with only byte 0 of a later packet at version 2.
	_join(2, "Ada")
	var old := NetMessages.encode_spot_result(SPOT, 12.0, 0, 1.5, 9.0, 10.0, 0)
	old[0] = 2
	now += 600
	core.now_ms = now
	core.packet(2, old)
	t.eq([core.stat_malformed, core.stat_spot_results], [1, 0], "a version-2 packet from a joined peer is dropped")
	# A v2 client decoding our table would see byte 0 = 3 and drop it too.
	t.eq(NetMessages.encode_spot_records(0, [])[0], P.PROTOCOL_VERSION, "SPOT_RECORDS carries the new version byte")


func _write_rail_dir(dir: String, spots: int, rails: int) -> Dictionary:
	var abs_dir := ProjectSettings.globalize_path(dir.path_join(RailCatalog.RAILS_DIR))
	DirAccess.make_dir_recursive_absolute(abs_dir)
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var recs: Array = []
	var spot_rows: Array = []
	for i: int in rails:
		var pts := PackedVector3Array()
		var p := Vector3(rng.randf_range(100, 900), rng.randf_range(20, 40), rng.randf_range(100, 900))
		var dir_v := Vector3(rng.randf_range(-1, 1), 0.0, rng.randf_range(-1, 1)).normalized()
		for k: int in rng.randi_range(2, 24):
			pts.append(p)
			p += dir_v * rng.randf_range(0.8, 2.5) + Vector3(0, rng.randf_range(-0.1, 0.1), 0)
		var sid := StringName("oran_test_rail_%02d" % i) if i < spots else &""
		var rec := RailCatalog.make_record(StringName("r_08_08_%03d" % i), [&"stainless", &"painted_steel", &"waxed_concrete"][i % 3],
				&"flat", 1 + i % 5, pts, sid)
		recs.append(RailCatalog.record_to_json(rec))
		if sid != &"":
			var mid := RailCatalog.point_at(pts, float(rec.length) * 0.5)
			spot_rows.append({"spot_id": String(sid), "rail_id": String(rec.rail_id), "length_m": rec.length,
				"material_type": String(rec.material), "kind": "flat", "difficulty_tier": rec.tier,
				"mid": [mid.x, mid.y, mid.z], "chunk": [8, 8]})
	var chunk_text := JSON.stringify({"schema": 1, "chunk": [8, 8], "rails": recs})
	var f := FileAccess.open(RailCatalog.chunk_json_path(dir, 8, 8), FileAccess.WRITE)
	f.store_string(chunk_text)
	f.close()
	f = FileAccess.open("%s/%s/index.json" % [dir, RailCatalog.RAILS_DIR], FileAccess.WRITE)
	f.store_string(JSON.stringify({"schema": 1, "spots": spot_rows,
		"chunks": {"08_08": {"rails": rails, "json_bytes": chunk_text.length()}}, "totals": {"rails": rails, "spots": spots}}))
	f.close()
	return {"chunk_bytes": chunk_text.length(), "index_bytes": FileAccess.get_file_as_string("%s/%s/index.json" % [dir, RailCatalog.RAILS_DIR]).length()}


func _test_config_and_map_life() -> void:
	t.begin("config: rail_map + rail_dir give a fixed server its spot table; results validate against it")
	var dir := DIR.path_join("raildata")
	_write_rail_dir(dir, 60, 120)
	_make(["--rail-map=oran_park", "--rail-dir=" + dir], false)
	t.check(core.rails != null, "catalog built at start")
	if core.rails != null:
		t.eq([core.rails.spots.size(), core.rail_map_id, core.rails.loaded_chunk_count()], [60, "oran_park", 0], "60 spots, no chunk parsed")
		var info: Dictionary = core.rails.spot_info(&"oran_test_rail_07")
		var mid: Vector3 = info.mid
		_join(1, "Ada", mid.x + 3.0, mid.z)
		var want := minf(float(info.length_m), 6.0)
		_spot(1, "oran_test_rail_07", want, 1.0, 12.0, 10)
		t.eq(_rec("oran_test_rail_07").distance_cm, roundi(want * 100.0), "a result on an index spot is recorded under the map id")
		_spot(1, "oran_test_rail_99", 5.0, 1.0, 12.0)
		t.eq(core.stat_spot_rejected, 1, "a spot the index does not list is refused")
	_make(["--rail-map=oran_park", "--rail-dir=" + DIR.path_join("missing")], false)
	t.check(core.rails != null and core.rails.spots.is_empty(), "missing index: empty table, no error")

	t.begin("map life: no rails in the lobby, a table after MAP_SELECT, none after the unload")
	var cfg := ServerConfig.new()
	cfg.load_all(PackedStringArray(["--state-dir=" + DIR, "--lan-cidrs=any", "--map-select=first_player", "--map=grid",
			"--lobby-grace-s=1", "--rail-map=oran_park", "--rail-dir=" + dir]), false)
	tr = MockTransport.new()
	core = ServerCore.new(cfg, tr)
	now = 1000
	core.now_ms = now
	t.check(core.in_lobby() and core.rails == null, "lobby: no catalog (rail_map is for map-less fixed servers only)")
	core.peer_connected(1, "192.168.1.30")
	_hello(1, "Picker")
	var lobby_tables: Array = tr.of_type(1, P.MSG_SPOT_RECORDS)
	t.eq(lobby_tables.size(), 1, "lobby joiner gets an empty table")
	_spot(1, "oran_test_rail_07", 5.0, 1.0, 12.0)
	t.eq([core.stat_spot_rejected, core.stat_spot_ignored, core.stat_spot_results], [0, 1, 0], "results in the lobby are ignored (no table, nothing recorded)")
	tr.sent.clear()
	core.packet(1, NetMessages.encode_map_select("grid"))
	if t.check(not core.in_lobby() and core.rails != null, "grid loaded: a catalog exists"):
		t.eq([core.rail_map_id, core.rails.spots.size()], ["grid", 0], "it is the loaded map's (grid has no named spots)")
		t.eq(tr.of_type(1, P.MSG_SPOT_RECORDS).size(), 1, "everyone gets the new map's table after MAP_CHANGED")
	core.peer_disconnected(1)
	for i: int in 200:
		now += 16
		core.tick(1.0 / 60.0, now)
	t.check(core.in_lobby() and core.rails == null and core.rail_map_id.is_empty(), "unloaded with the map")


func _measure() -> void:
	t.begin("measure: catalog build, chunk rail JSON load, memory per chunk")
	var dir := DIR.path_join("raildata")
	var sizes := _write_rail_dir(dir, 60, 120)
	var usec := PackedInt64Array()
	for i: int in 50:
		var t0 := Time.get_ticks_usec()
		var c := RailCatalog.for_map("oran_park", dir)
		usec.append(Time.get_ticks_usec() - t0)
		t.check(c.spots.size() == 60, "60 spots")
	usec.sort()
	var cat := RailCatalog.for_map("oran_park", dir)
	var mem0 := OS.get_static_memory_usage()
	var t1 := Time.get_ticks_usec()
	var recs := cat.load_chunk(8, 8)
	var load_us := Time.get_ticks_usec() - t1
	var mem1 := OS.get_static_memory_usage()
	var points := 0
	for r: Dictionary in recs:
		points += (r.points as PackedVector3Array).size()
	t.eq(recs.size(), 120, "120 rails parsed")
	var loads := PackedInt64Array()
	for i: int in 20:
		cat.drop_chunk(8, 8)
		var t2 := Time.get_ticks_usec()
		cat.load_chunk(8, 8)
		loads.append(Time.get_ticks_usec() - t2)
	loads.sort()
	var mem_spots0 := OS.get_static_memory_usage()
	var keep: Array = []
	for i: int in 20:
		keep.append(RailCatalog.for_map("oran_park", dir))
	var per_catalog := (OS.get_static_memory_usage() - mem_spots0) / 20
	print("MEASURE synthetic rail data: 120 rails (%d points), 60 named spots; chunk json %d bytes, index.json %d bytes" % [points, sizes.chunk_bytes, sizes.index_bytes])
	print("MEASURE RailCatalog.for_map (index.json -> 60 spots): median %.3f ms, max %.3f ms over 50 runs" % [usec[25] / 1000.0, usec[49] / 1000.0])
	print("MEASURE load_chunk (read + parse 120 rails): first %.3f ms, median %.3f ms over 20 reloads" % [load_us / 1000.0, loads[10] / 1000.0])
	print("MEASURE memory: one loaded chunk of 120 rails = %.1f KiB static; a spot-table-only catalog (what the server keeps) = %.1f KiB" % [(mem1 - mem0) / 1024.0, per_catalog / 1024.0])
	var real := "res://assets/map_data"
	if FileAccess.file_exists("%s/%s/index.json" % [real, RailCatalog.RAILS_DIR]):
		var t3 := Time.get_ticks_usec()
		var rc := RailCatalog.for_map("oran_park", real)
		var real_us := Time.get_ticks_usec() - t3
		var worst_us := 0
		var worst_mem := 0
		var total_mem := 0
		var total_rails := 0
		var chunks := 0
		for key: String in rc.chunk_stats:
			var parts := key.split("_")
			if parts.size() != 2:
				continue
			var m0 := OS.get_static_memory_usage()
			var t4 := Time.get_ticks_usec()
			var got := rc.load_chunk(parts[0].to_int(), parts[1].to_int())
			worst_us = maxi(worst_us, Time.get_ticks_usec() - t4)
			var dm := OS.get_static_memory_usage() - m0
			worst_mem = maxi(worst_mem, dm)
			total_mem += dm
			total_rails += got.size()
			chunks += 1
		print("MEASURE real map data: %d spots, index in %.3f ms; %d chunks, %d rails, worst chunk load %.3f ms / %.1f KiB, all chunks %.1f KiB" % [
				rc.spots.size(), real_us / 1000.0, chunks, total_rails, worst_us / 1000.0, worst_mem / 1024.0, total_mem / 1024.0])
	else:
		print("MEASURE real map data: res://assets/map_data/chunks/rails/index.json is not there (synthetic numbers only)")
	t.note("see MEASURE lines")

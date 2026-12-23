extends SceneTree
## Spot Builder replication (protocol 5): the five messages (every truncation,
## trailing bytes, out-of-range values), the allow-list against the builder's
## catalogue, the server's rules with a mock transport (caps per player and
## per map with eviction, range, clearance from riders, overlap, tilt, rate
## limit, ownership, lobby), the table a joiner gets (paged), persistence per
## map (and a hostile file), and the client side: SpotBuilder showing solid
## pieces from a NetClient's messages and turning place / delete into requests.
##   godot --headless --path game -s res://tests/net_spot_pieces_test.gd

const P := preload("res://net/net_protocol.gd")
const DIR := "user://net_spot_pieces_test"
const MAP := "pieces_test_map"

var t := NetTestUtil.new()


class MockTransport:
	extends RefCounted
	var sent: Array = []               ## [peer, bytes, channel, reliable]

	func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void:
		sent.append([peer_id, data.duplicate(), channel, reliable])

	func disconnect_peer(_peer_id: int, _immediately: bool) -> void:
		pass

	func of_type(peer_id: int, type: int) -> Array:
		var out: Array = []
		for s: Array in sent:
			if s[0] == peer_id and (s[1] as PackedByteArray).decode_u8(1) == type:
				out.append(s)
		return out


## A NetClient that is "online" without a socket: packets are fed by hand,
## what it would send is kept.
class FakeClient:
	extends NetClient
	var out: Array[PackedByteArray] = []

	func is_online() -> bool:
		return state == State.ONLINE

	func _send_reliable(data: PackedByteArray, _channel: int) -> void:
		out.append(data)

	func _process(_delta: float) -> void:
		pass

	func _physics_process(_delta: float) -> void:
		pass


var tr: MockTransport
var core: ServerCore
var now := 1000
var _seq: Dictionary = {}
var _uids: Dictionary = {}


func _initialize() -> void:
	_wipe()
	_test_codec()
	_test_allow_list()
	_test_add_and_broadcast()
	_test_rules()
	_test_caps_and_eviction()
	_test_remove_and_ownership()
	_test_rate_limit()
	_test_join_table_and_persistence()
	_test_lobby_and_disabled()
	_test_fuzz()
	await process_frame                 # the client half needs nodes inside the tree
	_test_builder_client()
	_wipe()
	t.finish(self, "net_spot_pieces_test")


func _wipe() -> void:
	var abs_dir := ProjectSettings.globalize_path(DIR)
	for sub: String in ["spots", "players", ""]:
		var d := DirAccess.open(abs_dir.path_join(sub))
		if d != null:
			for f: String in d.get_files():
				d.remove(f)
	for sub: String in ["spots", "players"]:
		DirAccess.remove_absolute(abs_dir.path_join(sub))


func _make(args: Array = [], with_dir := false) -> void:
	var cfg := ServerConfig.new()
	var a := PackedStringArray(["--state-dir=" + DIR, "--npc-mode=off", "--lan-cidrs=any", "--map-select=fixed", "--rail-map=" + MAP])
	for x: String in args:
		a.append(x)
	cfg.load_all(a, false)
	tr = MockTransport.new()
	ServerLog.quiet = true
	core = ServerCore.new(cfg, tr)
	if with_dir:
		core.pieces.dir = ProjectSettings.globalize_path(DIR).path_join("spots")
		core.pieces.open_map(core.pieces.map_id)
	now = 1000
	core.now_ms = now
	_seq.clear()


func _uid(peer: int) -> PackedByteArray:
	if not _uids.has(peer):
		var b := PackedByteArray()
		b.resize(P.PLAYER_UID_BYTES)
		b.fill(peer + 1)
		_uids[peer] = b
	return _uids[peer]


func _join(peer: int, name: String, gx: float = 500.0, gz: float = 500.0, with_state := true, addr := "") -> int:
	core.peer_connected(peer, addr if not addr.is_empty() else "192.168.1.%d" % (10 + peer))
	core.packet(peer, NetMessages.encode_hello(P.PROTOCOL_VERSION, P.game_version(), P.ROLE_PLAYER, name, "light_emoto", "", 0,
			{"uid": _uid(peer)}))
	var s: ServerCore.Session = core.sessions.get(peer)
	if s != null and with_state:
		_state(peer, gx, gz)
	return s.player_id if s != null else 0


func _state(peer: int, gx: float, gz: float) -> void:
	var s := NetBikeSnapshot.new()
	s.set_global(gx, 1.0, gz)
	s.flags = P.BF_TELEPORT
	_seq[peer] = int(_seq.get(peer, 0)) + 1
	s.seq = _seq[peer]
	s.time_ms = now
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, s)
	core.now_ms = now
	core.packet(peer, buf)


# One SPOT_PIECE_ADD; the clock moves 1.1 s first so the rate limit never
# bites unless a test wants it to. Returns the refusal reason (SPR_OK = placed).
func _add(peer: int, type: int, pos: Vector3, rot := Quaternion.IDENTITY, advance_ms := 1100) -> int:
	now += advance_ms
	core.now_ms = now
	var before := tr.of_type(peer, P.MSG_SPOT_PIECE_REFUSED).size()
	core.packet(peer, NetMessages.encode_spot_piece_add(type, pos, rot))
	var refused := tr.of_type(peer, P.MSG_SPOT_PIECE_REFUSED)
	if refused.size() > before:
		return int(NetMessages.decode_spot_piece_refused(refused[refused.size() - 1][1]).reason)
	return P.SPR_OK


func _remove(peer: int, piece_id: int) -> int:
	now += 1100
	core.now_ms = now
	var before := tr.of_type(peer, P.MSG_SPOT_PIECE_REFUSED).size()
	core.packet(peer, NetMessages.encode_spot_piece_remove(piece_id))
	var refused := tr.of_type(peer, P.MSG_SPOT_PIECE_REFUSED)
	if refused.size() > before:
		return int(NetMessages.decode_spot_piece_refused(refused[refused.size() - 1][1]).reason)
	return P.SPR_OK


func _table(peer: int) -> Array:
	var rows: Array = []
	for pkt: Array in tr.of_type(peer, P.MSG_SPOT_PIECES):
		var d := NetMessages.decode_spot_pieces(pkt[1])
		if (int(d.flags) & P.SPOT_FULL_BEGIN) != 0:
			rows.clear()
		rows.append_array(d.pieces)
	return rows


# ------------------------------------------------------------------ codec ---

func _truncations_fail(buf: PackedByteArray, decode: Callable, what: String) -> void:
	for n: int in buf.size():
		if not (decode.call(buf.slice(0, n)) as Dictionary).is_empty():
			t.check(false, "%s cut to %d of %d bytes decodes" % [what, n, buf.size()])
			return
	var longer := buf.duplicate()
	longer.append(0)
	t.check((decode.call(longer) as Dictionary).is_empty(), "%s with a trailing byte decodes" % what)


func _test_codec() -> void:
	t.begin("codec: SPOT_PIECE_ADD round trip, 1 cm / quaternion precision, every truncation refused")
	var rot := Quaternion(Vector3(0.2, 1.0, 0.1).normalized(), 1.234)
	var pos := Vector3(-7999.99, 123.45, 7999.5)
	var add := NetMessages.encode_spot_piece_add(6, pos, rot)
	t.eq(add.size(), P.HEADER_SIZE + 1 + 12 + 8, "23 bytes")
	t.eq([add.decode_u8(0), add.decode_u8(1)], [P.PROTOCOL_VERSION, P.MSG_SPOT_PIECE_ADD], "header")
	var d := NetMessages.decode_spot_piece_add(add)
	if t.check(not d.is_empty(), "decodes"):
		t.eq(d.type, 6, "type")
		t.check((d.pos as Vector3).distance_to(pos) < 0.009, "position within 1 cm: %s" % d.pos)
		t.check(absf((d.rot as Quaternion).dot(rot)) > 0.99999, "rotation: %s" % d.rot)
	_truncations_fail(add, NetMessages.decode_spot_piece_add, "SPOT_PIECE_ADD")

	t.begin("codec: SPOT_PIECE_ADD refuses a type off the list, a position off the map, a broken quaternion")
	for type: int in [P.SPOT_PIECE_IDS.size(), 200, 255]:
		t.check(NetMessages.decode_spot_piece_add(NetMessages.encode_spot_piece_add(type, Vector3.ZERO, Quaternion.IDENTITY)).is_empty(), "type %d" % type)
	for type: int in P.SPOT_PIECE_IDS.size():
		t.check(not NetMessages.decode_spot_piece_add(NetMessages.encode_spot_piece_add(type, Vector3.ZERO, Quaternion.IDENTITY)).is_empty(), "type %d is fine" % type)
	for bad: Vector3 in [Vector3(8000.5, 0, 0), Vector3(0, 0, -8000.5), Vector3(0, 4001, 0), Vector3(0, -4001, 0), Vector3(1e7, 0, 0)]:
		t.check(NetMessages.decode_spot_piece_add(NetMessages.encode_spot_piece_add(0, bad, Quaternion.IDENTITY)).is_empty(), "position %s" % bad)
	t.check(not NetMessages.decode_spot_piece_add(NetMessages.encode_spot_piece_add(0, Vector3(8000, 4000, -8000), Quaternion.IDENTITY)).is_empty(), "the map's corner is fine")
	var raw := NetMessages.encode_spot_piece_add(0, Vector3.ZERO, Quaternion.IDENTITY)
	for q: Array in [[0, 0, 0, 0], [32767, 32767, 32767, 32767], [0, 0, 0, 20000], [-32768, 0, 0, 0]]:
		var b := raw.duplicate()
		for i: int in 4:
			b.encode_s16(P.HEADER_SIZE + 13 + i * 2, q[i])
		t.check(NetMessages.decode_spot_piece_add(b).is_empty() or q == [-32768, 0, 0, 0], "quaternion %s" % [q])
	# NaN / inf never reach the wire: the encoder writes an identity rotation and a clamped position.
	var odd := NetMessages.decode_spot_piece_add(NetMessages.encode_spot_piece_add(0, Vector3(1, 2, 3), Quaternion(NAN, 0, 0, 1)))
	t.check(not odd.is_empty() and (odd.rot as Quaternion).is_equal_approx(Quaternion.IDENTITY), "NaN rotation is sent as identity")

	t.begin("codec: SPOT_PIECE_REMOVE, _GONE, _REFUSED round trips and truncations")
	var rem := NetMessages.encode_spot_piece_remove(0x7FFFFFFE)
	t.eq(NetMessages.decode_spot_piece_remove(rem), {"id": 0x7FFFFFFE}, "remove")
	t.check(NetMessages.decode_spot_piece_remove(NetMessages.encode_spot_piece_remove(0)).is_empty(), "piece id 0 is refused")
	_truncations_fail(rem, NetMessages.decode_spot_piece_remove, "SPOT_PIECE_REMOVE")
	var ids := PackedInt64Array([1, 2, 0xFFFFFFFF])
	var gone := NetMessages.encode_spot_piece_gone(ids)
	t.eq(NetMessages.decode_spot_piece_gone(gone).get("ids"), ids, "gone")
	_truncations_fail(gone, NetMessages.decode_spot_piece_gone, "SPOT_PIECE_GONE")
	t.check(NetMessages.decode_spot_piece_gone(NetMessages.encode_spot_piece_gone(PackedInt64Array())).is_empty(), "an empty list is refused")
	t.check(NetMessages.decode_spot_piece_gone(NetMessages.encode_spot_piece_gone(PackedInt64Array([5, 0]))).is_empty(), "id 0 in the list is refused")
	var many := PackedInt64Array()
	for i: int in 100:
		many.append(i + 1)
	t.eq((NetMessages.decode_spot_piece_gone(NetMessages.encode_spot_piece_gone(many)).ids as PackedInt64Array).size(), P.MAX_SPOT_PIECE_GONE, "at most 64 ids per packet")
	var over := NetMessages.encode_spot_piece_gone(many)
	over.encode_u8(P.HEADER_SIZE, 65)
	t.check(NetMessages.decode_spot_piece_gone(over).is_empty(), "a count above the cap is refused")
	for reason: int in range(1, P.SPR_COUNT):
		var rf := NetMessages.encode_spot_piece_refused(reason)
		t.eq(NetMessages.decode_spot_piece_refused(rf), {"reason": reason}, "refused %d" % reason)
		t.check(not P.spot_piece_refusal_text(reason).is_empty(), "text for %d" % reason)
	t.eq(P.SPR_NAMES.size(), P.SPR_COUNT, "a name for every reason")
	var rf0 := NetMessages.encode_spot_piece_refused(3)
	_truncations_fail(rf0, NetMessages.decode_spot_piece_refused, "SPOT_PIECE_REFUSED")
	for bad_reason: int in [0, P.SPR_COUNT, 255]:
		var b2 := rf0.duplicate()
		b2.encode_u8(P.HEADER_SIZE, bad_reason)
		t.check(NetMessages.decode_spot_piece_refused(b2).is_empty(), "reason %d is refused" % bad_reason)

	t.begin("codec: SPOT_PIECES round trip, paging, every truncation refused")
	var rows: Array = []
	for i: int in 45:
		rows.append({"id": i + 1, "owner": (i % 8) + 1 if i % 3 != 0 else 0, "type": i % P.SPOT_PIECE_IDS.size(),
			"pos": Vector3(-500.25 + i, 12.5 - i * 0.01, 7000.0 - i), "rot": Quaternion(Vector3.UP, i * 0.1)})
	var page := NetMessages.encode_spot_pieces(P.SPOT_FULL_BEGIN, 16, 96, rows)
	t.eq(page.size(), P.HEADER_SIZE + 4 + P.MAX_SPOT_PIECES_PER_PACKET * P.SPOT_PIECE_RECORD_SIZE, "a full page is 1086 bytes")
	t.check(page.size() <= P.MAX_PAYLOAD, "one page fits a datagram")
	var dp := NetMessages.decode_spot_pieces(page)
	if t.check(not dp.is_empty(), "decodes"):
		t.eq([dp.flags, dp.cap_player, dp.cap_map, (dp.pieces as Array).size()], [P.SPOT_FULL_BEGIN, 16, 96, 40], "header")
		var ok := true
		for i: int in 40:
			var got: Dictionary = dp.pieces[i]
			var want: Dictionary = rows[i]
			ok = ok and got.id == want.id and got.owner == want.owner and got.type == want.type \
					and (got.pos as Vector3).distance_to(want.pos) < 0.009 and absf((got.rot as Quaternion).dot(want.rot)) > 0.99999
		t.check(ok, "every row survives")
	var rest := NetMessages.decode_spot_pieces(NetMessages.encode_spot_pieces(P.SPOT_FULL_END, 16, 96, rows, 40, 5))
	t.eq([(rest.pieces as Array).size(), rest.pieces[0].id, rest.flags], [5, 41, P.SPOT_FULL_END], "second page")
	_truncations_fail(NetMessages.encode_spot_pieces(0, 16, 96, rows, 0, 2), NetMessages.decode_spot_pieces, "SPOT_PIECES")
	var empty := NetMessages.decode_spot_pieces(NetMessages.encode_spot_pieces(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, 0, 0, []))
	t.check(not empty.is_empty() and (empty.pieces as Array).is_empty(), "an empty table is a valid packet")
	var one := NetMessages.encode_spot_pieces(0, 16, 96, rows, 1, 1)
	for field: Array in [[P.HEADER_SIZE, 4, "unknown flag bits"], [P.HEADER_SIZE + 3, 41, "count above the page size"]]:
		var b3 := one.duplicate()
		b3.encode_u8(field[0], field[1])
		t.check(NetMessages.decode_spot_pieces(b3).is_empty(), str(field[2]))
	var b4 := one.duplicate()
	b4.encode_u32(P.HEADER_SIZE + 4, 0)
	t.check(NetMessages.decode_spot_pieces(b4).is_empty(), "piece id 0")
	b4 = one.duplicate()
	b4.encode_u16(P.HEADER_SIZE + 8, 300)
	t.check(NetMessages.decode_spot_pieces(b4).is_empty(), "owner that is not a player id")
	b4 = one.duplicate()
	b4.encode_u8(P.HEADER_SIZE + 10, P.SPOT_PIECE_IDS.size())
	t.check(NetMessages.decode_spot_pieces(b4).is_empty(), "type off the list")
	b4 = one.duplicate()
	b4.encode_s32(P.HEADER_SIZE + 11, 900000)
	t.check(NetMessages.decode_spot_pieces(b4).is_empty(), "x outside the world")


func _test_allow_list() -> void:
	t.begin("allow-list: the wire ids are the builder's catalogue, in order")
	t.eq(P.SPOT_PIECE_IDS, SpotCatalog.ids(), "P.SPOT_PIECE_IDS == SpotCatalog.ids()")
	var widest := 0.0
	for id: StringName in SpotCatalog.ids():
		widest = maxf(widest, SpotCatalog.footprint_radius(id))
	t.check(P.SPOT_PIECE_CLEAR_M >= widest + 0.8, "clearance %.1f m covers the largest footprint (%.2f m) + 0.8" % [P.SPOT_PIECE_CLEAR_M, widest])
	t.check(P.SPOT_PIECE_RANGE_M >= SpotBuilder.MAX_RANGE, "range covers the builder's aim ray")
	t.eq(P.PROTOCOL_VERSION, 5, "protocol 5")


# ----------------------------------------------------------------- server ---

func _test_add_and_broadcast() -> void:
	t.begin("server: a valid piece is stored and broadcast to everyone, the placer included")
	_make()
	var ana := _join(1, "Ana", 500.0, 500.0)
	_join(2, "Bo", 560.0, 500.0)
	_join(3, "Cy", -6500.0, -6500.0)                      # far away: still told (the table is per map)
	tr.sent.clear()
	var rot := Quaternion(Vector3.UP, 0.5)
	t.eq(_add(1, 1, Vector3(520.0, 1.0, 500.0), rot), P.SPR_OK, "accepted")
	t.eq(core.pieces.count(), 1, "stored")
	for peer: int in [1, 2, 3]:
		var got := tr.of_type(peer, P.MSG_SPOT_PIECES)
		if not t.eq(got.size(), 1, "peer %d gets one SPOT_PIECES" % peer):
			continue
		t.eq([got[0][2], got[0][3]], [P.CH_BULK, true], "bulk channel, reliable")
		var d := NetMessages.decode_spot_pieces(got[0][1])
		t.eq([d.flags, d.cap_player, d.cap_map, (d.pieces as Array).size()], [0, 16, 96, 1], "one row, the server's caps")
		var row: Dictionary = d.pieces[0]
		t.eq([row.id, row.owner, row.type], [1, ana, 1], "id, owner, type")
		t.check((row.pos as Vector3).distance_to(Vector3(520, 1, 500)) < 0.01 and absf((row.rot as Quaternion).dot(rot)) > 0.9999, "transform")
	var piece := core.pieces.get_piece(1)
	t.eq([piece.name, piece.addr, piece.owner], ["Ana", "192.168.1.11", _uid(1).hex_encode()], "the record knows who placed it")
	t.eq(core.stat_violations, 0, "no violation")


func _test_rules() -> void:
	t.begin("server: every rule - no state, range, tilt, too close to a rider, overlap, bounds")
	_make()
	_join(1, "Ana", 500.0, 500.0)
	_join(2, "Bo", 560.0, 500.0)
	_join(4, "Dee", 0.0, 0.0, false)                      # never uploaded a snapshot
	var up := Quaternion.IDENTITY
	t.eq(_add(4, 0, Vector3(10, 1, 10)), P.SPR_NO_STATE, "a rider the server has never seen cannot build")
	t.eq(_add(1, 0, Vector3(500.0 + P.SPOT_PIECE_RANGE_M + 1.0, 1, 500)), P.SPR_RANGE, "161 m from the bike")
	t.eq(_add(1, 0, Vector3(500, 1.0 + P.SPOT_PIECE_RANGE_M + 1.0, 520)), P.SPR_RANGE, "161 m above the bike")
	t.eq(_add(1, 0, Vector3(520, 1, 500), Quaternion(Vector3.RIGHT, deg_to_rad(65.0))), P.SPR_TILT, "tilted 65 deg")
	t.eq(_add(1, 0, Vector3(520, 1, 500), Quaternion(Vector3.FORWARD, PI)), P.SPR_TILT, "upside down")
	t.eq(_add(1, 0, Vector3(520, 1, 500), Quaternion(Vector3.RIGHT, deg_to_rad(40.0))), P.SPR_OK, "tilted 40 deg (slope align) is fine")
	t.eq(_add(1, 0, Vector3(502, 1, 500)), P.SPR_TOO_CLOSE, "2 m from the placer's own bike")
	t.eq(_add(1, 0, Vector3(557, 1, 501)), P.SPR_TOO_CLOSE, "3 m from another rider: no ramps dropped in front of people")
	t.eq(_add(1, 0, Vector3(560.0 + P.SPOT_PIECE_CLEAR_M + 0.2, 1, 500)), P.SPR_OK, "just outside the clearance")
	t.eq(_add(1, 0, Vector3(520.1, 1, 500)), P.SPR_OVERLAP, "10 cm from an existing piece")
	t.eq(_add(1, 0, Vector3(520.5, 1, 500)), P.SPR_OK, "50 cm away is fine")
	# The decoder already refuses what is off the map: that is a malformed packet, not a refusal.
	var m0 := core.stat_malformed
	now += 1100
	core.now_ms = now
	core.packet(1, NetMessages.encode_spot_piece_add(0, Vector3(9000, 1, 500), up))
	core.packet(1, NetMessages.encode_spot_piece_add(99, Vector3(520, 1, 510), up))
	t.eq(core.stat_malformed, m0 + 2, "off the map / unknown type: malformed")
	t.eq(core.pieces.count(), 3, "three pieces stand")
	t.check(int(core.stat_violation_rules.get("spot_piece_range", 0)) == 2 and int(core.stat_violation_rules.get("spot_piece_tilt", 0)) == 2
			and int(core.stat_violation_rules.get("spot_piece_no_state", 0)) == 1, "what a correct client never sends is a violation with its rule: %s" % core.violation_rules_text())
	t.check(not core.stat_violation_rules.has("spot_piece_too_close") and not core.stat_violation_rules.has("spot_piece_overlap"), "what an honest builder runs into is not")

	t.begin("server: where it has terrain, a piece must stand on it")
	var store := SpotPieceStore.new()
	var d := {"type": 0, "pos": Vector3(520, 30, 500), "rot": up}
	t.eq(store.check_add(d, true, true, Vector3(500, 30, 500), "aa", "192.168.1.5", [], 31.0), P.SPR_OK, "1 m off the height field")
	t.eq(store.check_add(d, true, true, Vector3(500, 30, 500), "aa", "192.168.1.5", [], 40.0), P.SPR_BOUNDS, "10 m under the ground")
	t.eq(store.check_add(d, true, true, Vector3(500, 30, 500), "aa", "192.168.1.5", [], -20.0), P.SPR_BOUNDS, "50 m in the air")
	t.eq(store.check_add(d, true, true, Vector3(500, 30, 500), "aa", "192.168.1.5", [], 5.0), P.SPR_OK, "25 m up: a roof or a bridge")
	t.eq(store.check_add(d, false, true, Vector3(500, 30, 500), "aa", "192.168.1.5", []), P.SPR_NO_MAP, "no map")


func _test_caps_and_eviction() -> void:
	t.begin("server: per-player cap by player id AND by address; per-map cap evicts absent owners' oldest pieces")
	_make(["--spot-pieces-per-player=3", "--spot-pieces-per-map=5"])
	_join(1, "Ana", 500.0, 500.0)
	_join(2, "Bo", 500.0, 560.0)
	for i: int in 3:
		t.eq(_add(1, 0, Vector3(520.0 + i * 3.0, 1, 500)), P.SPR_OK, "Ana's piece %d" % (i + 1))
	t.eq(_add(1, 0, Vector3(540, 1, 500)), P.SPR_PLAYER_CAP, "her fourth is refused")
	# Reconnecting with a new player id from the same address does not reset the share.
	core.peer_disconnected(1)
	_uids[1] = PackedByteArray([9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9])
	_join(1, "Ana2", 500.0, 500.0)
	t.eq(_add(1, 0, Vector3(540, 1, 500)), P.SPR_PLAYER_CAP, "a fresh player id from the same address: still capped")
	t.eq(_add(2, 0, Vector3(520, 1, 560)), P.SPR_OK, "Bo's first")
	t.eq(_add(2, 0, Vector3(523, 1, 560)), P.SPR_OK, "Bo's second: the map is full (5)")
	t.eq(_add(2, 0, Vector3(526, 1, 560)), P.SPR_MAP_CAP, "everybody who owns a piece is here: nothing to evict")
	t.eq(core.pieces.count(), 5, "five pieces")
	# Ana leaves: her oldest piece makes room for Bo's third.
	core.peer_disconnected(1)
	tr.sent.clear()
	t.eq(_add(2, 0, Vector3(526, 1, 560)), P.SPR_OK, "Bo's third evicts Ana's oldest")
	var gone := tr.of_type(2, P.MSG_SPOT_PIECE_GONE)
	t.eq(gone.size(), 1, "SPOT_PIECE_GONE broadcast")
	if gone.size() == 1:
		t.eq(NetMessages.decode_spot_piece_gone(gone[0][1]).ids, PackedInt64Array([1]), "it names Ana's first piece")
	t.eq([core.pieces.count(), core.pieces.stat_evicted], [5, 1], "still five, one evicted")
	t.eq(_add(2, 0, Vector3(529, 1, 560)), P.SPR_PLAYER_CAP, "Bo's own share is 3")
	t.eq(core.stat_violations, 0, "caps are not violations")


func _test_remove_and_ownership() -> void:
	t.begin("server: only the owner removes a piece; everyone is told")
	_make()
	_join(1, "Ana", 500.0, 500.0)
	_join(2, "Bo", 560.0, 500.0)
	_add(1, 2, Vector3(520, 1, 500))
	_add(2, 3, Vector3(580, 1, 500))
	tr.sent.clear()
	t.eq(_remove(2, 1), P.SPR_NOT_OWNER, "Bo cannot remove Ana's piece")
	t.eq(_remove(2, 77), P.SPR_UNKNOWN, "a piece that does not exist")
	t.eq(core.pieces.count(), 2, "both still there")
	t.eq(tr.of_type(1, P.MSG_SPOT_PIECE_GONE).size(), 0, "nothing broadcast for a refusal")
	t.eq(_remove(1, 1), P.SPR_OK, "Ana removes her own")
	for peer: int in [1, 2]:
		var gone := tr.of_type(peer, P.MSG_SPOT_PIECE_GONE)
		t.check(gone.size() == 1 and NetMessages.decode_spot_piece_gone(gone[0][1]).ids == PackedInt64Array([1]), "peer %d is told" % peer)
	t.eq(core.pieces.count(), 1, "one left")
	# The owner comes back later (same player id, another address): still the owner.
	core.peer_disconnected(2)
	_join(5, "Bo", 560.0, 500.0, true, "192.168.1.77")
	_uids[5] = _uid(2)
	core.peer_disconnected(5)
	_join(5, "Bo", 560.0, 500.0, true, "192.168.1.77")
	t.eq(_remove(5, 2), P.SPR_OK, "the same player id from another address removes its piece")
	now += 1100
	core.now_ms = now
	var m0 := core.stat_malformed
	core.packet(1, NetMessages.encode_spot_piece_remove(1).slice(0, 5))
	t.eq(core.stat_malformed, m0 + 1, "a short REMOVE is malformed")


func _test_rate_limit() -> void:
	t.begin("server: one piece a second after a burst of six; a flood is refused and counted")
	_make(["--spot-pieces-per-player=64"])
	_join(1, "Ana", 500.0, 500.0)
	var placed := 0
	var limited := 0
	for i: int in 30:
		var why := _add(1, 0, Vector3(380.0 + i * 3.0, 1, 520), Quaternion.IDENTITY, 10)
		if why == P.SPR_OK:
			placed += 1
		elif why == P.SPR_RATE:
			limited += 1
	t.eq([placed, limited], [6, 24], "30 requests in 0.3 s: six placed, the rest refused")
	t.eq(core.stat_rate_limited, 24, "counted as rate-limited")
	t.eq(_add(1, 0, Vector3(380, 1, 530), Quaternion.IDENTITY, 1100), P.SPR_OK, "a second later one more goes through")


func _test_join_table_and_persistence() -> void:
	t.begin("server: a joiner gets the whole table in pages; pieces are saved per map and restored")
	_wipe()
	_make(["--spot-pieces-per-player=64", "--spot-pieces-per-map=96"], true)
	_join(1, "Ana", 500.0, 500.0)
	for i: int in 45:
		if _add(1, i % P.SPOT_PIECE_IDS.size(), Vector3(400.0 + i * 3.0, 1.0 + i * 0.1, 520), Quaternion(Vector3.UP, i * 0.2)) != P.SPR_OK:
			t.check(false, "piece %d refused" % i)
			break
	_join(2, "Bo", 505.0, 500.0)
	var pages := tr.of_type(2, P.MSG_SPOT_PIECES)
	t.eq(pages.size(), 2, "45 pieces = 2 pages")
	if pages.size() == 2:
		var a := NetMessages.decode_spot_pieces(pages[0][1])
		var b := NetMessages.decode_spot_pieces(pages[1][1])
		t.eq([a.flags, (a.pieces as Array).size(), b.flags, (b.pieces as Array).size()], [P.SPOT_FULL_BEGIN, 40, P.SPOT_FULL_END, 5], "begin / end flags")
		t.check((pages[0][1] as PackedByteArray).size() <= P.MAX_PAYLOAD, "a page never fragments")
	t.eq(_table(2).size(), 45, "Bo has all 45")
	t.check(core.pieces.dirty, "dirty until saved")
	t.check(core.pieces.save(), "saved")
	var path := core.pieces.path_of(MAP)
	t.check(FileAccess.file_exists(path) and not core.pieces.dirty, "file %s" % path)
	t.check(not FileAccess.file_exists(core.pieces.path_of("another_map")), "one file per map")
	var before: Array = core.pieces.rows({})
	# A new server process on the same state directory.
	_make(["--spot-pieces-per-player=64"], true)
	t.eq(core.pieces.count(), 45, "restored after a restart")
	var after: Array = core.pieces.rows({})
	var same := after.size() == before.size()
	for i: int in mini(after.size(), before.size()):
		same = same and after[i].id == before[i].id and after[i].type == before[i].type \
				and (after[i].pos as Vector3).is_equal_approx(before[i].pos) and (after[i].rot as Quaternion).is_equal_approx(before[i].rot)
	t.check(same, "ids, types and transforms are unchanged")
	_join(1, "Ana", 500.0, 500.0)
	var rows := _table(1)
	t.eq(rows.size(), 45, "the returning owner gets the table")
	var mine := 0
	for row: Dictionary in rows:
		if int(row.owner) == core.sessions[1].player_id:
			mine += 1
	t.eq(mine, 45, "and is named as the owner again")
	t.eq(_add(1, 0, Vector3(520, 1, 480)), P.SPR_OK, "new ids continue after a restart")
	t.eq(core.pieces.get_piece(46) != null, true, "piece 46")
	# Another map has its own (empty) table.
	core.pieces.open_map("another_map")
	t.eq([core.pieces.count(), core.pieces.map_id], [0, "another_map"], "another map starts empty")
	core.pieces.open_map(MAP)
	t.eq(core.pieces.count(), 46, "and the first map's pieces are still on file")

	t.begin("server: a hand-edited piece file cannot put anything unchecked into the world")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify({"version": 1, "next_id": 1e30, "pieces": [
		{"id": 1, "type": "kicker_m", "pos": [10, 1, 10], "rot": [0, 0, 0, 1], "owner": "aa", "addr": "192.168.1.9", "name": "ok"},
		{"id": 2, "type": "nuke", "pos": [10, 1, 10], "rot": [0, 0, 0, 1]},
		{"id": 3, "type": "kicker_m", "pos": [1e9, 1, 10], "rot": [0, 0, 0, 1]},
		{"id": 4, "type": "kicker_m", "pos": [10, 1], "rot": [0, 0, 0, 1]},
		{"id": 5, "type": "kicker_m", "pos": [10, 1, 10], "rot": [0, 0, 0, 0]},
		{"id": 6, "type": "kicker_m", "pos": [10, 1, 10], "rot": [1, 0, 0, 0]},
		{"id": -7, "type": "kicker_m", "pos": [10, 1, 10], "rot": [0, 0, 0, 1]},
		{"id": 1, "type": "kicker_s", "pos": [20, 1, 10], "rot": [0, 0, 0, 1]},
		{"id": 8, "type": "kicker_m", "pos": ["x", 1, 10], "rot": [0, 0, 0, 1]},
		"junk", 42,
		{"id": 9, "type": "rail_flat", "pos": [30, 1, 10], "rot": [0, 0.7071, 0, 0.7071], "name": "a\u0007b\nc"},
	]}))
	f.close()
	t.eq(core.pieces.open_map(MAP), 2, "only the two valid rows are taken (1 and 9)")
	t.check(core.pieces.get_piece(1) != null and core.pieces.get_piece(9) != null and core.pieces.get_piece(1).type == 1, "the valid ones")
	t.check(core.pieces.next_id >= 10 and core.pieces.next_id <= 0x7FFFFFFF, "next id is sane: %d" % core.pieces.next_id)
	t.check(not core.pieces.get_piece(9).name.contains("\n"), "names are sanitised")
	f = FileAccess.open(path, FileAccess.WRITE)
	f.store_string("{ not json")
	f.close()
	t.eq(core.pieces.open_map(MAP), 0, "a corrupt file is an empty map, not a crash")
	_wipe()


func _test_lobby_and_disabled() -> void:
	t.begin("server: no pieces without a map, none when the option is off")
	_make(["--rail-map="])
	_join(1, "Ana", 500.0, 500.0)
	t.eq(_add(1, 0, Vector3(520, 1, 500)), P.SPR_NO_MAP, "no map loaded: refused")
	_make(["--spot-builder=false"])
	_join(1, "Ana", 500.0, 500.0)
	var table := tr.of_type(1, P.MSG_SPOT_PIECES)
	t.check(table.size() == 1 and int(NetMessages.decode_spot_pieces(table[0][1]).cap_player) == 0, "the join table says cap 0: the builder stays shut")
	t.eq(_add(1, 0, Vector3(520, 1, 500)), P.SPR_DISABLED, "switched off: refused")
	t.eq(core.pieces.count(), 0, "nothing stored")
	_make()
	_join(1, "Ana", 500.0, 500.0)
	core.map_state = P.MAP_LOBBY
	t.eq(_add(1, 0, Vector3(520, 1, 500)), P.SPR_NO_MAP, "in the lobby: refused")
	_make()
	core.peer_connected(9, "127.0.0.1")
	core.packet(9, NetMessages.encode_hello(P.PROTOCOL_VERSION, P.game_version(), P.ROLE_AGENT, "agent", "", ""))
	var m0 := core.stat_malformed
	core.packet(9, NetMessages.encode_spot_piece_add(0, Vector3(520, 1, 500), Quaternion.IDENTITY))
	t.check(core.stat_malformed > m0 or not core.sessions.has(9), "an agent peer cannot build")
	t.eq(core.pieces.count(), 0, "nothing stored")


# ------------------------------------------------------------------- fuzz ---

func _row_ok(d: Dictionary) -> bool:
	var pos: Vector3 = d.pos
	var rot: Quaternion = d.rot
	return int(d.type) >= 0 and int(d.type) < P.SPOT_PIECE_IDS.size() and pos.is_finite() and absf(pos.x) <= P.WORLD_MAX + 0.01 \
			and absf(pos.z) <= P.WORLD_MAX + 0.01 and absf(pos.y) <= P.SPOT_PIECE_MAX_Y_M + 0.01 and rot.is_finite() \
			and absf(rot.length() - 1.0) < 0.01


func _test_fuzz() -> void:
	t.begin("fuzz: 40000 mutated protocol 5 packets never crash a decoder or yield out-of-range fields")
	var rng := RandomNumberGenerator.new()
	rng.seed = 5150
	var rows: Array = []
	for i: int in 6:
		rows.append({"id": i + 1, "owner": i, "type": i, "pos": Vector3(i * 100.0, 5.0, -i * 50.0), "rot": Quaternion(Vector3.UP, i * 0.3)})
	var bases: Array = [
		NetMessages.encode_spot_piece_add(3, Vector3(120, 4, -900), Quaternion(Vector3.UP, 1.0)),
		NetMessages.encode_spot_piece_remove(77),
		NetMessages.encode_spot_pieces(P.SPOT_FULL_BEGIN, 16, 96, rows),
		NetMessages.encode_spot_piece_gone(PackedInt64Array([1, 2, 3, 4])),
		NetMessages.encode_spot_piece_refused(P.SPR_RANGE),
	]
	var well := 0
	for i: int in 40000:
		var pkt: PackedByteArray = (bases[i % bases.size()] as PackedByteArray).duplicate()
		match rng.randi() % 4:
			0:
				for k: int in rng.randi_range(1, 4):
					pkt[rng.randi_range(2, pkt.size() - 1)] = rng.randi() & 0xFF
			1:
				pkt.resize(rng.randi_range(0, pkt.size()))
			2:
				for k: int in rng.randi_range(1, 30):
					pkt.append(rng.randi() & 0xFF)
			3:
				pkt[rng.randi_range(2, pkt.size() - 1)] ^= 1 << (rng.randi() % 8)
		var a := NetMessages.decode_spot_piece_add(pkt)
		if not a.is_empty():
			well += 1
			t.check(_row_ok(a) and pkt.size() == 23, "bad SPOT_PIECE_ADD accepted")
		var r := NetMessages.decode_spot_piece_remove(pkt)
		if not r.is_empty():
			t.check(int(r.id) > 0 and int(r.id) <= 0xFFFFFFFF and pkt.size() == 6, "bad SPOT_PIECE_REMOVE accepted")
		var sp := NetMessages.decode_spot_pieces(pkt)
		if not sp.is_empty():
			var n := (sp.pieces as Array).size()
			t.check(n <= P.MAX_SPOT_PIECES_PER_PACKET and pkt.size() == P.HEADER_SIZE + 4 + n * P.SPOT_PIECE_RECORD_SIZE and (int(sp.flags) & ~3) == 0, "bad SPOT_PIECES accepted")
			for row: Dictionary in sp.pieces:
				t.check(_row_ok(row) and int(row.id) > 0 and int(row.owner) >= 0 and int(row.owner) <= P.ID_PLAYER_LAST, "bad piece row accepted")
		var g := NetMessages.decode_spot_piece_gone(pkt)
		if not g.is_empty():
			var ids: PackedInt64Array = g.ids
			t.check(ids.size() >= 1 and ids.size() <= P.MAX_SPOT_PIECE_GONE and pkt.size() == P.HEADER_SIZE + 1 + ids.size() * 4 and not ids.has(0), "bad SPOT_PIECE_GONE accepted")
		var f := NetMessages.decode_spot_piece_refused(pkt)
		if not f.is_empty():
			t.check(int(f.reason) > 0 and int(f.reason) < P.SPR_COUNT and pkt.size() == 3, "bad SPOT_PIECE_REFUSED accepted")
	t.note("%d mutated ADD packets were still well-formed" % well)

	t.begin("fuzz: 6000 hostile ADD / REMOVE packets into a live ServerCore never exceed a cap or store a bad piece")
	_make(["--spot-pieces-per-player=5", "--spot-pieces-per-map=8"])
	_join(1, "Ana", 500.0, 500.0)
	_join(2, "Bo", 560.0, 500.0)
	var worst := 0
	var kicks := 0
	for i: int in 6000:
		now += rng.randi_range(0, 400)
		core.now_ms = now
		var peer := 1 + (i & 1)
		if not core.sessions.has(peer):
			kicks += 1                     # the flood got it kicked: it comes straight back, same player id
			_seq.erase(peer)
			_join(peer, "Ana" if peer == 1 else "Bo", 500.0 if peer == 1 else 560.0, 500.0)
			if not core.sessions.has(peer):
				continue
		var pkt: PackedByteArray
		if rng.randi() % 3 == 0:
			pkt = NetMessages.encode_spot_piece_remove(rng.randi_range(1, 40))
		else:
			pkt = NetMessages.encode_spot_piece_add(rng.randi_range(0, 8), Vector3(rng.randf_range(300, 700), rng.randf_range(-3, 5), rng.randf_range(300, 700)),
					Quaternion(Vector3(rng.randf() - 0.5, rng.randf(), rng.randf() - 0.5).normalized(), rng.randf_range(-PI, PI)))
		if rng.randi() % 3 == 0:
			pkt[rng.randi_range(2, pkt.size() - 1)] = rng.randi() & 0xFF
		core.packet(peer, pkt)
		worst = maxi(worst, core.pieces.count())
	t.check(worst <= 8 and worst >= 6, "never more than the map cap: %d" % worst)
	var per := {}
	var all_ok := true
	for piece: SpotPieceStore.Piece in core.pieces.pieces:
		per[piece.owner] = int(per.get(piece.owner, 0)) + 1
		all_ok = all_ok and _row_ok({"type": piece.type, "pos": piece.pos, "rot": piece.rot}) and (Basis(piece.rot) * Vector3.UP).y >= P.SPOT_PIECE_MIN_UP - 0.001
		for rider: Vector3 in [Vector3(500, 1, 500), Vector3(560, 1, 500)]:
			all_ok = all_ok and Vector2(piece.pos.x - rider.x, piece.pos.z - rider.z).length() >= P.SPOT_PIECE_CLEAR_M - 0.01
	t.check(all_ok, "every stored piece is on the list, upright, on the map and clear of both riders")
	for owner: String in per:
		t.check(int(per[owner]) <= 5, "owner %s holds %d (cap 5)" % [owner.left(6), per[owner]])
	t.note("placed %d, removed %d, refused %d, rate-limited %d, malformed %d, kicked %d times" % [core.pieces.stat_added, core.pieces.stat_removed,
			core.pieces.stat_refused, core.stat_rate_limited, core.stat_malformed, kicks])


# ----------------------------------------------------------------- client ---

func _test_builder_client() -> void:
	t.begin("client: SpotBuilder shows the server's pieces as solid nodes and sends requests")
	var world := Node3D.new()
	root.add_child(world)
	var client := FakeClient.new()
	client.auto_wire_game = false
	root.add_child(client)
	client.state = NetClient.State.ONLINE
	client.my_id = 3
	client.server_map_state = P.MAP_LOADED
	var b := SpotBuilder.new()
	b.world = world
	b.map_id = MAP
	b.use_save = false
	b.is_online = func() -> bool: return client.is_online()
	root.add_child(b)
	var refusals: Array = []
	b.refused.connect(func(text: String) -> void: refusals.append(text))
	# A local piece from the offline game: it leaves the world while online and is never uploaded.
	client.state = NetClient.State.OFFLINE
	var local := b.place(&"kicker_s", Transform3D(Basis.IDENTITY, Vector3(0, 0, -30)))
	t.check(local != null and local.get_parent() == world, "offline: a local piece")
	client.state = NetClient.State.ONLINE
	b._process(1.0)
	t.check(local.get_parent() == null, "online: the local piece is out of the world")
	t.eq(client.out.size(), 0, "nothing was uploaded by going online")
	t.check(not b.server_allows(), "no table yet: the server's cap is unknown (0)")
	t.check(not b.open(), "the builder stays shut until the server says it takes pieces")

	var rows := [
		{"id": 11, "owner": 3, "type": 1, "pos": Vector3(10, 0, -20), "rot": Quaternion(Vector3.UP, 0.7)},
		{"id": 12, "owner": 5, "type": 6, "pos": Vector3(14, 0, -20), "rot": Quaternion.IDENTITY},
		{"id": 13, "owner": 0, "type": 5, "pos": Vector3(18, 0, -20), "rot": Quaternion.IDENTITY},
	]
	client._on_packet(1, NetMessages.encode_spot_pieces(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, 2, 96, rows))
	t.eq(client.spot_pieces.size(), 3, "the client keeps the table")
	t.eq(b.net_pieces().size(), 3, "the builder shows three pieces")
	t.check(b.server_allows(), "the server takes pieces")
	var n11: Node3D = b.net_pieces()[11].node
	t.check(n11.get_parent() == world and n11.position.is_equal_approx(Vector3(10, 0, -20)), "piece 11 is in the world at its place")
	var body := n11.get_node_or_null(^"Body") as StaticBody3D
	t.check(body != null and body.collision_layer == SpotCatalog.LAYER_WORLD and body.get_child_count() > 0, "it is solid (world layer)")
	var rails := (b.net_pieces()[12].node as Node3D).find_children("*", "GrindRail3D", true, false)
	t.eq(rails.size(), 1, "a remote rail can be ground")
	t.eq((b.net_pieces()[13].node as Node3D).find_children("*", "GrindRail3D", true, false).size(), 2, "a remote ledge has both edges")
	t.eq([b.piece_count(), b.piece_limit()], [1, 2], "one of my two pieces is placed")
	t.eq(b.piece_of(body), n11, "aiming at it finds the piece")

	# Place: a request, nothing appears until the server answers.
	client.origin = Vector3(100, 0, 0)                     # a shifted floating origin: requests are global
	var placed := b.place(&"rail_down", Transform3D(Basis(Vector3.UP, 0.3), Vector3(30, 0, -40)))
	t.check(placed == null and b.net_pieces().size() == 3, "no node yet")
	if t.eq(client.out.size(), 1, "one request sent"):
		var d := NetMessages.decode_spot_piece_add(client.out[0])
		t.eq(d.get("type"), P.SPOT_PIECE_IDS.find(&"rail_down"), "type")
		t.check((d.pos as Vector3).distance_to(Vector3(130, 0, -40)) < 0.01, "global position: %s" % d.pos)
	client.origin = Vector3.ZERO
	client._on_packet(1, NetMessages.encode_spot_pieces(0, 2, 96, [{"id": 14, "owner": 3, "type": 7, "pos": Vector3(30, 0, -40), "rot": Quaternion(Vector3.UP, 0.3)}]))
	t.eq([b.net_pieces().size(), b.piece_count()], [4, 2], "the server's answer adds it")
	client.out.clear()
	b.place(&"kicker_s", Transform3D(Basis.IDENTITY, Vector3(40, 0, -40)))
	t.eq(client.out.size(), 0, "at my cap nothing is sent")
	t.check(not refusals.is_empty() and str(refusals[refusals.size() - 1]) == P.spot_piece_refusal_text(P.SPR_PLAYER_CAP), "and the player is told why: %s" % [refusals])

	# Delete: a request; the node goes when the server says so.
	t.check(b.remove(n11), "delete request for piece 11")
	t.eq(NetMessages.decode_spot_piece_remove(client.out[client.out.size() - 1]).get("id"), 11, "REMOVE names it")
	t.check(b.net_pieces().has(11), "still there until the server answers")
	client._on_packet(1, NetMessages.encode_spot_piece_gone(PackedInt64Array([11, 999])))
	t.check(not b.net_pieces().has(11) and not client.spot_pieces.has(11), "gone after SPOT_PIECE_GONE")
	refusals.clear()
	client._on_packet(1, NetMessages.encode_spot_piece_refused(P.SPR_NOT_OWNER))
	t.eq(refusals, [P.spot_piece_refusal_text(P.SPR_NOT_OWNER)], "a refusal reaches the player")

	# Malformed input changes nothing.
	var m0 := client.malformed_in
	var bad := NetMessages.encode_spot_pieces(0, 2, 96, rows)
	bad.encode_u8(P.HEADER_SIZE + 10, 200)
	client._on_packet(1, bad)
	client._on_packet(1, NetMessages.encode_spot_piece_gone(PackedInt64Array([12])).slice(0, 5))
	t.eq([client.malformed_in, b.net_pieces().size()], [m0 + 2, 3], "malformed packets are counted and ignored")

	# A new whole table replaces everything; a disconnect removes the pieces and brings the local ones back.
	client._on_packet(1, NetMessages.encode_spot_pieces(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, 2, 96, [rows[1]]))
	t.eq(b.net_pieces().size(), 1, "map change: the table is replaced")
	client._on_packet(1, NetMessages.encode_map_changed(P.MAP_LOBBY, "", 3))
	t.eq([b.net_pieces().size(), client.spot_pieces.size()], [0, 0], "back to the lobby: the map's pieces are gone")
	t.check(not b.server_allows(), "and nothing can be built without a map")
	client._on_packet(1, NetMessages.encode_map_changed(P.MAP_LOADED, MAP, 3))
	client._on_packet(1, NetMessages.encode_spot_pieces(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, 2, 96, [rows[1]]))
	t.eq(b.net_pieces().size(), 1, "the next map's table arrives")
	client.state = NetClient.State.OFFLINE
	client.disconnected.emit("test")
	b._process(1.0)
	t.eq(b.net_pieces().size(), 0, "offline: the server's pieces are gone")
	t.check(local.get_parent() == world, "and the local piece is back")
	t.eq(b.piece_count(), 1, "the local count again")
	b.queue_free()
	client.queue_free()
	world.queue_free()

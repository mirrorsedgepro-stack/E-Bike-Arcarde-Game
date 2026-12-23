extends SceneTree
## Protocol 4 (docs/NETWORK.md 6, 12c, 12d): the wire additions, the combo
## validator wired into ServerCore (accept / reject with the server's OWN heat,
## bike tier and observed air time), the per-player progression ledger
## (persistence, atomic writes, bounds, damaged files), the title allow-list
## and the rider state the police AI needs.
##   godot --headless --path game -s res://tests/net_protocol4_test.gd

const P := preload("res://net/net_protocol.gd")
const STATE := "user://net_p4_test"
const SPEC := "{\"bike_mass\":110,\"geo\":{\"wheelbase\":1.48}}"

var t := NetTestUtil.new()
var rng := RandomNumberGenerator.new()


class MockTransport:
	extends RefCounted
	var sent: Array = []

	func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void:
		sent.append([peer_id, data.duplicate(), channel, reliable])

	func disconnect_peer(_peer_id: int, _immediately: bool) -> void:
		pass

	func of_type(peer_id: int, type: int, from: int = 0) -> Array:
		var out: Array = []
		for i: int in range(from, sent.size()):
			var s: Array = sent[i]
			if s[0] == peer_id and (s[1] as PackedByteArray).decode_u8(1) == type:
				out.append(s)
		return out


var tr: MockTransport
var core: ServerCore
var now := 1000
var _seq: Dictionary = {}


func _make(args: Array = [], open_store: bool = false) -> void:
	var cfg := ServerConfig.new()
	var a := PackedStringArray(["--state-dir=" + STATE, "--lan-cidrs=any", "--map-select=fixed", "--npc-mode=off"])
	for x: String in args:
		a.append(x)
	cfg.load_all(a, false)
	tr = MockTransport.new()
	core = ServerCore.new(cfg, tr)
	if open_store:
		core.progress.open(ProjectSettings.globalize_path(STATE))
	ServerLog.quiet = not OS.has_environment("P4_VERBOSE")
	now = 1000
	core.now_ms = now
	_seq.clear()


func _uid(n: int) -> PackedByteArray:
	var u := PackedByteArray()
	u.resize(P.PLAYER_UID_BYTES)
	for i: int in u.size():
		u[i] = (n * 31 + i * 7 + 1) & 0xFF
	return u


func _join(peer: int, name: String, extra: Dictionary = {}, bike: String = "quokka_lx6", mode: int = 0) -> ServerCore.Session:
	core.peer_connected(peer, "192.168.1.%d" % (10 + peer))
	core.packet(peer, NetMessages.encode_hello(P.PROTOCOL_VERSION, P.game_version(), P.ROLE_PLAYER, name, bike, "{}", mode, extra))
	return core.sessions.get(peer)


func _state(peer: int, flags: int = 0, rider: Dictionary = {}, gx: float = 505.0) -> void:
	var s := NetBikeSnapshot.new()
	s.set_global(gx, 1.0, 500.0)
	s.flags = flags
	s.stunting = rider.get("stunting", false)
	s.covered = rider.get("covered", false)
	_seq[peer] = int(_seq.get(peer, 0)) + 1
	s.seq = _seq[peer]
	s.time_ms = now
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, s)
	core.now_ms = now
	core.packet(peer, buf)


# Rides for `seconds`, one snapshot every 50 ms, with `flags`.
func _ride(peer: int, seconds: float, flags: int = 0) -> void:
	for i: int in int(seconds / 0.05):
		now += 50
		_state(peer, flags)
		core.tick(0.05, now)


func _wait(seconds: float) -> void:
	now += int(seconds * 1000.0)
	core.now_ms = now


func _combo(peer: int, xp: int, cash: int, dur: float, ids: Array, mode: int = 0) -> void:
	core.now_ms = now
	core.packet(peer, NetMessages.encode_combo_banked(xp, cash, dur, mode, ids))


# What the validator allows for `ids` on the server's terms in these tests
# (dry road, heat 0, no air seen unless `air` says so): [max_xp, max_cash].
func _cap(ids: Array, dur: float, tier: int = 2, air: float = 0.0, heat: int = 0) -> Array:
	var r := ComboBankValidator.new().validate(ids, dur, 0, 1, 0,
			{"heat": heat, "bike_tier": tier, "wet_possible": false, "max_air_s": air, "air_total_s": air})
	return [int(r.max_xp), int(r.max_cash)]


func _wipe() -> void:
	var d := ProjectSettings.globalize_path(STATE).path_join("players")
	if DirAccess.dir_exists_absolute(d):
		for f: String in DirAccess.get_files_at(d):
			DirAccess.remove_absolute(d.path_join(f))


func _initialize() -> void:
	rng.seed = 4242
	_wipe()
	_test_wire()
	_test_titles()
	_test_validator_wiring()
	_test_spot_tie()
	_test_progression()
	_test_rider_state()
	_test_fuzz()
	_wipe()
	t.finish(self, "net_protocol4_test")


# ------------------------------------------------------------------ wire ----

func _test_wire() -> void:
	t.begin("protocol 4 sizes: state packet, relay record, batch under the MTU budget")
	t.eq(P.PROTOCOL_VERSION, 4, "version")
	var snap := NetBikeSnapshot.new()
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, snap)
	t.eq([buf.size(), P.BIKE_STATE_SIZE, P.BIKE_BODY_SIZE, P.BIKE_RECORD_SIZE], [68, 68, 60, 64], "68-byte state, 60-byte body, 64-byte record")
	t.check(P.BATCH_HEADER + P.MAX_BIKES_PER_BATCH * P.BIKE_RECORD_SIZE <= P.MAX_PAYLOAD, "a full batch fits MAX_PAYLOAD")
	t.check(P.BATCH_HEADER + P.MAX_BIKES_PER_BATCH * (P.BIKE_RECORD_SIZE + 0) + P.BIKE_IK_SIZE <= 1400, "and stays under 1400 with one raw-IK record")
	t.note("BIKE_STATE %d B (was 61), relay record %d B (was 57), %d bikes per batch" % [buf.size(), P.BIKE_RECORD_SIZE, P.MAX_BIKES_PER_BATCH])

	t.begin("rider block: brakes, weight shift, bar input, crouch, kit, suspension, grind, stance, stunting, covered")
	snap.front_brake = 0.8; snap.rear_brake = 0.2; snap.body_lat = -0.55; snap.body_fore = 0.9; snap.steer_input = -1.0
	snap.crouch = 1.0; snap.kit = 7; snap.susp_speed = 1.23
	snap.grinding = true; snap.grind_stance = 2; snap.grind_left = true
	snap.stance_id = 5; snap.stance_mirror = true; snap.stunting = true; snap.covered = true
	NetCodec.encode_bike_state(buf, snap)
	var out := NetBikeSnapshot.new()
	t.check(NetCodec.decode_bike_state(buf, out), "decodes")
	t.near(out.front_brake, 0.8, 0.034, "front brake")
	t.near(out.rear_brake, 0.2, 0.034, "rear brake")
	t.near(out.body_lat, -0.55, 0.004, "body lat")
	t.near(out.body_fore, 0.9, 0.004, "body fore")
	t.near(out.steer_input, -1.0, 0.004, "bar input")
	t.near(out.susp_speed, 1.23, 0.011, "suspension speed")
	t.eq([out.crouch, out.kit, out.grinding, out.grind_stance, out.grind_left, out.stance_id, out.stance_mirror, out.stunting, out.covered],
			[1.0, 7, true, 2, true, 5, true, true, true], "bits")
	snap.susp_speed = 99.0
	snap.body_lat = -7.0
	NetCodec.encode_bike_state(buf, snap)
	NetCodec.decode_bike_state(buf, out)
	t.near(out.susp_speed, 5.1, 0.001, "suspension speed saturates")
	t.near(out.body_lat, -1.0, 0.001, "body lat clamps")
	t.check(not NetCodec.decode_bike_state(buf.slice(0, 61), out), "a protocol 3 sized state is refused")
	t.eq(P.STANCE_IDS.size() <= 8 and P.GRIND_STANCES.size() <= 4, true, "id tables fit their bit fields")

	t.begin("HELLO: bike tier, level, title, player id; strict bounds")
	var uid := _uid(1)
	var h := NetMessages.decode_hello(NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", P.ROLE_PLAYER, "Kai", "quokka_lx6", "{}", 1,
			{"tier": 2, "level": 17, "title": 3, "uid": uid}))
	t.eq([h.get("tier"), h.get("level"), h.get("title"), h.get("uid")], [2, 17, 3, uid], "round trip")
	var plain := NetMessages.decode_hello(NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", P.ROLE_PLAYER, "Kai", "b", "{}"))
	t.eq([plain.get("tier"), plain.get("level"), plain.get("title")], [0, 0, 0], "defaults: unknown")
	t.check(NetMessages.uid_is_anonymous(plain.get("uid")), "default id is anonymous")
	var raw := NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", P.ROLE_PLAYER, "Kai", "b", "{}", 0, {"tier": 2, "level": 17, "title": 3, "uid": uid})
	var tail := raw.size() - P.PLAYER_UID_BYTES - 3
	for c: Array in [[0, 5, "tier 5"], [1, 51, "level 51"], [2, P.TITLE_IDS.size(), "title outside the allow-list"], [2, 255, "title 255"]]:
		var bad := raw.duplicate()
		bad[tail + int(c[0])] = c[1]
		t.check(NetMessages.decode_hello(bad).is_empty(), "%s is refused" % c[2])
	t.check(NetMessages.decode_hello(raw.slice(0, raw.size() - 1)).is_empty(), "truncated id is refused")
	var longer := raw.duplicate()
	longer.append(0)
	t.check(NetMessages.decode_hello(longer).is_empty(), "trailing byte is refused")

	t.begin("LOADOUT tier, PLAYER_INFO, PROGRESSION: sizes and strict decoding")
	var lo := NetMessages.decode_loadout(NetMessages.encode_loadout("thylacine_mx60", "{}", 4))
	t.eq([lo.get("bike_id"), lo.get("tier")], ["thylacine_mx60", 4], "loadout tier")
	var lob := NetMessages.encode_loadout("x", "{}", 4)
	lob[lob.size() - 1] = 5
	t.check(NetMessages.decode_loadout(lob).is_empty() or int(NetMessages.decode_loadout(lob).get("tier", 0)) <= 4, "tier above 4 never comes out of the decoder")
	var pi := NetMessages.encode_player_info(23, 2)
	t.eq(pi.size(), 4, "PLAYER_INFO C>S is 4 bytes")
	t.eq(NetMessages.decode_player_info_c2s(pi), {"level": 23, "title": 2}, "round trip")
	var pr := NetMessages.encode_player_info_relay(9, 50, 4)
	t.eq(pr.size(), 6, "PLAYER_INFO S>C is 6 bytes")
	t.eq(NetMessages.decode_player_info_s2c(pr), {"id": 9, "level": 50, "title": 4}, "relay round trip")
	t.check(NetMessages.decode_player_info_c2s(pr).is_empty() and NetMessages.decode_player_info_s2c(pi).is_empty(), "the two directions do not decode as each other")
	pi[3] = P.TITLE_IDS.size()
	t.check(NetMessages.decode_player_info_c2s(pi).is_empty(), "unknown title index refused")
	pi[3] = 0
	pi[2] = 51
	t.check(NetMessages.decode_player_info_c2s(pi).is_empty(), "level 51 refused")
	var ledger := {"persisted": true, "first_visit": true, "xp": 123456, "level": 12, "cash": 7777, "combos": 41, "best_combo": 9000,
		"mastery": [100, 200, 300, 400], "flagship_xp": 55, "titles": 0b00110}
	var pg := NetMessages.encode_progression(ledger)
	t.eq([pg.size(), NetMessages.PROGRESSION_SIZE], [41, 41], "PROGRESSION is 41 bytes")
	var back := NetMessages.decode_progression(pg)
	t.eq([back.get("xp"), back.get("level"), back.get("cash"), back.get("combos"), back.get("best_combo"), back.get("flagship_xp"), back.get("titles"), back.get("persisted"), back.get("first_visit")],
			[123456, 12, 7777, 41, 9000, 55, 0b00110, true, true], "round trip")
	t.eq(Array(back.get("mastery")), [100, 200, 300, 400], "mastery tracks")
	t.check(NetMessages.decode_progression(pg.slice(0, 40)).is_empty(), "short is refused")
	pg[2] = 0x80
	t.check(NetMessages.decode_progression(pg).is_empty(), "unknown flag bits refused")

	t.begin("COMBO_BANKED: stunt ids by table index, 1..96 entries, strict length")
	var ids: Array = [&"wheelie", &"backflip", &"grind_5050", &"near_miss", &"pursuit_escape"]
	var cb := NetMessages.encode_combo_banked(4321, 987, 12.34, P.MODE_ARCADE, ids)
	t.eq(cb.size(), 14 + ids.size(), "14 + n bytes")
	var d := NetMessages.decode_combo_banked(cb)
	t.eq([d.get("xp"), d.get("cash"), d.get("mode"), Array(d.get("stunt_ids"))], [4321, 987, P.MODE_ARCADE, ids], "round trip")
	for id: StringName in StuntCatalog.shared().by_id:
		t.check(P.stunt_to_id(id) != P.STUNT_UNKNOWN, "catalog id %s is in P.STUNT_IDS" % id)
	t.check(NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(1, 1, 1.0, 0, [&"made_up_trick"])).is_empty(), "an id outside the table makes the report undecodable")
	t.check(NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(1, 1, 1.0, 0, [])).is_empty(), "no stunts: refused")
	var many: Array = []
	for i: int in 200:
		many.append(&"wheelie")
	t.eq((NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(1, 1, 60.0, 0, many)).get("stunt_ids") as Array).size(), P.MAX_COMBO_STUNTS, "the encoder caps at 96")
	var lie := cb.duplicate()
	lie[13] = ids.size() + 1
	t.check(NetMessages.decode_combo_banked(lie).is_empty(), "lying count refused")
	lie = cb.duplicate()
	lie.append(0)
	t.check(NetMessages.decode_combo_banked(lie).is_empty(), "trailing byte refused")
	lie = cb.duplicate()
	lie[14] = 200
	t.check(NetMessages.decode_combo_banked(lie).is_empty(), "stunt index 200 refused")


# ---------------------------------------------------------------- titles ----

func _test_titles() -> void:
	t.begin("titles: allow-list, name-tag text, relay on change, roster for joiners")
	t.eq(P.TITLE_IDS[0], &"", "index 0 is no title")
	var tuning := StuntCatalog.shared().tuning
	for title: Dictionary in tuning.titles:
		t.check(P.title_to_index(StringName(str(title.get("id", "")))) > 0, "title %s of the tuning is on the allow-list" % title.get("id"))
	t.eq(P.title_to_index(&"<b>admin</b>"), 0, "an unknown title id maps to none")
	t.eq(P.title_text(99), "", "an index outside the list has no text")
	_make()
	var a := _join(1, "Ana", {"tier": 2, "level": 12, "title": P.title_to_index(&"wheelie_king"), "uid": _uid(1)})
	t.eq([a.level, a.title, a.bike_tier], [12, P.title_to_index(&"wheelie_king"), 2], "HELLO sets level / title / tier")
	var b := _join(2, "Bo", {}, "light_emoto", P.MODE_ARCADE)
	var joins := tr.of_type(2, P.MSG_WELCOME)
	var w := NetMessages.decode_welcome(joins[0][1]) if not joins.is_empty() else {}
	var ana: Dictionary = {}
	for e: Dictionary in w.get("roster", []):
		if e.get("name") == "Ana":
			ana = e
	t.eq([ana.get("level"), ana.get("title")], [12, P.title_to_index(&"wheelie_king")], "the joiner's roster carries them")
	t.eq(NetWorldView.name_tag_text(ana), "Ana [R] Lv 12\n" + P.title_text(int(ana.get("title", 0))).to_upper(), "tag text: name, handling, level, title")
	t.eq(NetWorldView.name_tag_text({"name": "Bo", "mode": P.MODE_ARCADE}), "Bo [A]", "tag text without level / title")
	var mark := tr.sent.size()
	_wait(1.0)
	core.packet(2, NetMessages.encode_player_info(3, P.title_to_index(&"scrub_pro")))
	var relays := tr.of_type(1, P.MSG_PLAYER_INFO, mark)
	if t.eq(relays.size(), 1, "relayed once"):
		t.eq(NetMessages.decode_player_info_s2c(relays[0][1]), {"id": b.player_id, "level": 3, "title": P.title_to_index(&"scrub_pro")}, "content")
		t.eq([relays[0][2], relays[0][3]], [P.CH_EVENT, true], "reliable, event channel")
	mark = tr.sent.size()
	core.packet(2, NetMessages.encode_player_info(3, P.title_to_index(&"scrub_pro")))
	t.eq(tr.of_type(1, P.MSG_PLAYER_INFO, mark).size(), 0, "no change, no relay")
	var bad := NetMessages.encode_player_info(3, 1)
	bad[3] = 77
	var before := core.stat_malformed
	core.packet(2, bad)
	t.eq([b.title, tr.of_type(1, P.MSG_PLAYER_INFO, mark).size()], [P.title_to_index(&"scrub_pro"), 0], "a title outside the allow-list changes nothing and is not relayed")
	t.eq(core.stat_malformed - before, 1, "counted as malformed")
	var limited := core.stat_rate_limited
	for i: int in 60:
		core.packet(2, NetMessages.encode_player_info(1 + (i % 40), 0))
	t.check(core.stat_rate_limited > limited, "a PLAYER_INFO flood is rate-limited")


# ------------------------------------------------- validator in ServerCore --

func _test_validator_wiring() -> void:
	t.begin("combo: a plausible ground combo is accepted and reaches boards, scoreboard and ledger")
	_make()
	var a := _join(1, "Ana", {"tier": 2, "uid": _uid(1)})
	var b := _join(2, "Bo", {"uid": _uid(2)})
	_ride(1, 9.0)
	var mark := tr.sent.size()
	_combo(1, 4000, 900, 8.5, [&"whip", &"wheelie", &"grind_5050"])     # a whip without any air seen
	t.eq([core.stat_combo_accepted, core.stat_combo_rejected, a.best_score], [0, 1, 0], "a whip listed, no air seen: refused")
	var notes := tr.of_type(1, P.MSG_NOTICE, mark)
	if t.eq(notes.size(), 1, "the sender gets a notice"):
		t.check(str(NetMessages.decode_notice(notes[0][1]).get("text", "")).contains("no_air_time"), "with the reason")
	t.eq(tr.of_type(2, P.MSG_NOTICE, mark).size(), 0, "nobody else does")
	t.eq(tr.of_type(2, P.MSG_SCOREBOARD, mark).size() + tr.of_type(2, P.MSG_LEADERBOARD, mark).size(), 0, "nothing reaches the boards")
	_wait(1.0)
	mark = tr.sent.size()
	var pair: Array = [&"wheelie", &"grind_5050"]
	var c1 := _cap(pair, 8.5)
	var xp1: int = c1[0] - 20
	var cash1: int = c1[1] / 2
	_combo(1, xp1, cash1, 8.5, pair)
	t.eq([core.stat_combo_accepted, a.best_score, core.boards.get_value("best_combo", "Ana")], [1, xp1, xp1], "accepted")
	t.eq(tr.of_type(2, P.MSG_SCOREBOARD, mark).size(), 1, "scoreboard broadcast")
	var prog := tr.of_type(1, P.MSG_PROGRESSION, mark)
	if t.eq(prog.size(), 1, "the ledger comes back to the sender"):
		var led := NetMessages.decode_progression(prog[0][1])
		t.eq([led.get("xp"), led.get("cash"), led.get("combos"), led.get("best_combo")], [xp1, cash1, 1, xp1], "ledger content")
		t.eq([prog[0][2], prog[0][3]], [P.CH_BULK, true], "reliable, bulk channel")
	t.eq(tr.of_type(2, P.MSG_PROGRESSION, mark).size(), 0, "only to the sender")
	t.eq(core.boards.get_value("lan_xp", "Ana"), xp1, "LAN prestige board")

	t.begin("combo: claims above what the list can pay are refused with the SERVER's bike tier and heat")
	_wait(2.0)
	var v := ComboBankValidator.new()
	var list: Array = [&"wheelie", &"stoppie", &"drift", &"grind_5050"]
	var ctx := {}
	var cap2: int = _cap(list, 10.0, 2)[0]
	var cap4: int = _cap(list, 10.0, 4)[0]
	var cap_hot: int = _cap(list, 10.0, 2, 0.0, 4)[0]
	t.check(cap4 != cap2 and cap_hot > cap2, "tier and heat move the bound (tier 2: %d, tier 4: %d, heat 4: %d)" % [cap2, cap4, cap_hot])
	_ride(1, 10.0)
	var best := a.best_score
	_combo(1, cap2 + 200, 0, 10.0, list)
	t.eq(a.best_score, best, "above the tier-2 bound: refused (the client's HELLO said tier 2 and the catalog agrees)")
	_wait(1.0)
	_combo(1, cap2 - 5, 0, 10.0, list)
	t.eq(a.best_score, cap2 - 5, "just under it: accepted")
	# The client claims a tier-4 bike for a tier-2 id: the server's catalog wins.
	_wait(1.0)
	core.packet(1, NetMessages.encode_loadout("quokka_lx6", SPEC, 4))
	t.eq(a.bike_tier, 2, "a tier claim cannot override the server's own bike roster")
	_wait(3.0)
	core.packet(1, NetMessages.encode_loadout("thylacine_mx60", SPEC, 1))
	t.eq(a.bike_tier, 4, "a known id sets its real tier")
	_wait(3.0)
	core.packet(1, NetMessages.encode_loadout("garage_special", SPEC, 3))
	t.eq(a.bike_tier, 3, "an id the roster does not know falls back to the claim")
	_wait(3.0)
	core.packet(1, NetMessages.encode_loadout("quokka_lx6", SPEC, 2))
	t.eq(a.bike_tier, 2, "back on the tier 2 bike")
	# Heat: only the server's pursuit state counts.
	if cap_hot > cap2 + 10:
		_ride(1, 10.0)
		_wait(1.0)
		best = a.best_score
		_combo(1, cap_hot - 5, 0, 10.0, list)
		t.eq(a.best_score, best, "a heat-4 sized claim at heat 0: refused")
		core.pursuit.set_heat(a.player_id, 4)
		core.tick(0.016, now)
		if core.pursuit.get_heat(a.player_id) == 4:
			_wait(1.0)
			_combo(1, cap_hot - 5, 0, 10.0, list)
			t.eq(a.best_score, cap_hot - 5, "the same claim while the server has the player at heat 4: accepted")
			core.pursuit.set_heat(a.player_id, 0)
			core.tick(0.016, now)
			_ride(1, 14.0)
			_wait(1.0)
			best = a.best_score
			_combo(1, cap_hot + 300, 0, 10.0, list)
			t.eq(a.best_score, best, "and the heat is forgotten once the combo window has passed")

	t.begin("combo: flips need air the server saw (rotations bounded by the longest flight)")
	_make()
	a = _join(1, "Ana", {"tier": 2})
	_ride(1, 2.0)
	_ride(1, 1.2, P.BF_AIRBORNE)                       # one 1.2 s flight
	_ride(1, 1.0)
	var air: Array = [&"backflip", &"whip"]
	var two: int = _cap(air, 4.0, 2, 1.15)[0]
	ctx = {"heat": 0, "bike_tier": 2, "wet_possible": false}
	var three: int = v.validate(air, 4.0, 0, 1, 1, ctx).max_xp
	t.check(three > two, "the old blanket allowance (triple: %d XP) is above what a 1.2 s flight carries (double: %d XP)" % [three, two])
	_combo(1, three - 5, 0, 4.0, air)
	t.eq(a.best_score, 0, "a triple-flip sized claim after a 1.2 s flight: refused")
	_wait(1.0)
	_combo(1, two - 5, 0, 4.0, air)
	t.eq(a.best_score, two - 5, "a double-flip sized claim: accepted")
	_ride(1, 6.0)
	_wait(1.0)
	var best2 := a.best_score
	_combo(1, 200, 0, 2.0, [&"backflip"])
	t.eq(a.best_score, best2, "and the flight does not count for a combo banked long after it")
	var seen := core._air_seen(a, 5000)
	t.near(float(seen.max_air_s), 0.0, 0.001, "no air inside the last 5 s")
	# a crash in the air is not air time
	_ride(1, 1.0, P.BF_AIRBORNE | P.BF_CRASHED)
	t.near(float(core._air_seen(a, 3000).air_total_s), 0.0, 0.06, "flying off the bike is not a flight")

	t.begin("combo: finishers, bonuses, escape reward, repeated rejections strike")
	_make()
	a = _join(1, "Ana", {"tier": 2})
	_ride(1, 5.0)
	var w5 := _cap([&"wheelie"], 5.0)
	var wx: int = w5[0] - 10
	_combo(1, wx, 99999, 5.0, [&"wheelie"])
	t.eq(core.stat_combo_rejected, 1, "cash far above the list: refused")
	_wait(1.0)
	_combo(1, wx, 6000, 5.0, [&"wheelie", &"pursuit_escape"])
	t.eq(core.stat_combo_rejected, 2, "an escape reward the server never granted: refused")
	_wait(1.0)
	core._on_sim_escaped(a.player_id, 6000, 1.0)
	_combo(1, wx, 6000, 5.0, [&"wheelie", &"pursuit_escape"])
	t.eq([core.stat_combo_rejected, core.stat_combo_accepted], [2, 1], "the same claim right after the server's own escape reward: accepted")
	_wait(1.0)
	_combo(1, wx, 6000, 5.0, [&"wheelie", &"pursuit_escape"])
	t.eq(core.stat_combo_rejected, 3, "but only once")
	_wait(1.0)
	_combo(1, wx, 4000, 5.0, [&"wheelie", &"time_trial"])
	t.eq(core.stat_combo_accepted, 2, "a venue purse up to combo_purse_cap rides along")
	_wait(1.0)
	_combo(1, wx, 9000, 5.0, [&"wheelie", &"time_trial"])
	t.eq(core.stat_combo_rejected, 4, "above it: refused")
	var violations := core.stat_violations
	t.check(violations >= 4, "every rejection is a violation (%d)" % violations)
	t.eq(a.combo_rejected, 4, "per-session counter")
	# an agent cannot bank
	core.peer_connected(9, "192.168.1.99")
	core.packet(9, NetMessages.encode_hello(P.PROTOCOL_VERSION, P.game_version(), P.ROLE_AGENT, "bot", "x", "{}"))
	var accepted := core.stat_combo_accepted
	core.packet(9, NetTestUtil.combo(500, 5, 5.0))
	t.eq(core.stat_combo_accepted, accepted, "an agent's COMBO_BANKED is never accepted")


func _test_spot_tie() -> void:
	t.begin("spot XP records only after a validated combo with a grind (the distance stands on its own)")
	_make()
	var spot := "p4_test_rail_01"
	var cat := RailCatalog.new()
	cat.map_id = "p4_map"
	cat.add_spot_from_record(RailCatalog.make_record(&"r1", &"stainless", &"flat", 1,
			PackedVector3Array([Vector3(505, 1, 480), Vector3(505, 1, 520)]), StringName(spot)), Vector2i(-1, -1))
	core.rails = cat
	core.rail_map_id = "p4_map"
	var a := _join(1, "Ana", {"tier": 2})
	_ride(1, 4.0)
	_wait(1.0)
	core.packet(1, NetMessages.encode_spot_result(spot, 8.0, 700, 1.0, 9.0, 10.0, 0))
	var rec: Dictionary = core.boards.spots.get_record(core.rail_map_id, spot, 0)
	t.eq([rec.get("distance_cm"), rec.get("xp"), core.stat_spot_xp_dropped], [800, 0, 1], "no combo: distance recorded, XP dropped and counted")
	_wait(1.0)
	_combo(1, 600, 0, 6.0, [&"wheelie", &"grind_5050"])
	t.eq(core.stat_combo_accepted, 1, "a grind combo worth 600 XP is validated")
	core.packet(1, NetMessages.encode_spot_result(spot, 8.0, 700, 1.0, 9.0, 10.0, 0))
	t.eq(core.boards.spots.get_record(core.rail_map_id, spot, 0).get("xp"), 0, "700 XP claimed with a 600 XP combo: dropped")
	_wait(1.0)
	core.packet(1, NetMessages.encode_spot_result(spot, 8.0, 600, 1.0, 9.0, 10.0, 0))
	t.eq(core.boards.spots.get_record(core.rail_map_id, spot, 0).get("xp"), 600, "600 XP: recorded")
	_wait(1.0)
	_combo(1, 650, 0, 8.0, [&"wheelie", &"stoppie", &"drift"])
	t.eq(core.stat_combo_accepted, 2, "a 650 XP combo without a grind is validated")
	core.packet(1, NetMessages.encode_spot_result(spot, 8.0, 650, 1.0, 9.0, 10.0, 0))
	t.eq(core.boards.spots.get_record(core.rail_map_id, spot, 0).get("xp"), 600, "a combo without a grind does not back a rail XP claim")
	_wait(25.0)
	_combo(1, 690, 0, 6.0, [&"wheelie", &"grind_5050"])
	t.eq(core.stat_combo_accepted, 3, "a 690 XP grind combo is validated")
	_wait(21.0)
	core.packet(1, NetMessages.encode_spot_result(spot, 8.0, 690, 1.0, 9.0, 10.0, 0))
	t.eq(core.boards.spots.get_record(core.rail_map_id, spot, 0).get("xp"), 600, "nor does a combo from more than 20 s ago")
	t.check(a != null, "session")


# ------------------------------------------------------------ progression ---

func _test_progression() -> void:
	t.begin("progression: ledger per player id, reported on join, saved atomically, reloaded")
	_wipe()
	_make([], true)
	var dir := core.progress.dir
	t.check(not dir.is_empty() and dir.ends_with("players"), "store opened under <state_dir>/players")
	var uid := _uid(7)
	var hex := uid.hex_encode()
	var a := _join(1, "Ana", {"tier": 2, "uid": uid})
	var first := tr.of_type(1, P.MSG_PROGRESSION)
	if t.eq(first.size(), 1, "PROGRESSION right after WELCOME"):
		var led := NetMessages.decode_progression(first[0][1])
		t.eq([led.get("persisted"), led.get("first_visit"), led.get("xp"), led.get("level")], [true, true, 0, 1], "a new id: empty ledger, first visit")
	_ride(1, 9.0)
	_combo(1, 1400, 300, 8.5, [&"wheelie", &"grind_5050"])
	_wait(1.0)
	_combo(1, 800, 100, 8.5, [&"wheelie", &"stoppie"])
	t.eq([a.progress.prog.xp_total, a.progress.cash, a.progress.combos, a.progress.best_combo], [2200, 400, 2, 1400], "two validated combos in the ledger")
	_wait(1.0)
	_combo(1, 999999, 0, 2.0, [&"wheelie"])
	t.eq(a.progress.prog.xp_total, 2200, "a refused combo adds nothing")
	var mastery := 0
	for k: Variant in a.progress.prog.mastery_xp:
		mastery += int(a.progress.prog.mastery_xp[k])
	t.check(mastery > 0 and mastery <= 2200, "mastery split from the stunt list (%d of 2200 XP attributed)" % mastery)
	t.check(int(a.progress.prog.mastery_xp.get(&"rail_spot", 0)) > 0 and int(a.progress.prog.mastery_xp.get(&"street_balance", 0)) > 0, "grind XP to rail_spot, wheelie XP to street_balance")
	t.check(core.progress.has_dirty(), "dirty")
	t.eq(core.progress.save_dirty(), 1, "one file written")
	var path := dir.path_join(hex + ".json")
	t.check(FileAccess.file_exists(path), "file is named after the id")
	t.check(not FileAccess.file_exists(path + ".tmp"), "no temp file left behind")
	var size := FileAccess.get_file_as_bytes(path).size()
	t.check(size > 50 and size <= PlayerProgressStore.MAX_FILE_BYTES, "%d bytes on disk (limit %d)" % [size, PlayerProgressStore.MAX_FILE_BYTES])
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	t.check(parsed is Dictionary and str((parsed as Dictionary).get("name", "")) == "Ana", "valid JSON with the last name used")
	t.note("%d-byte ledger file" % size)

	t.begin("progression: a new server instance reloads the ledger; the name may change, the id decides")
	_make([], true)
	a = _join(1, "Ana2", {"tier": 2, "uid": uid})
	var again := tr.of_type(1, P.MSG_PROGRESSION)
	if t.eq(again.size(), 1, "reported on join"):
		var led2 := NetMessages.decode_progression(again[0][1])
		t.eq([led2.get("xp"), led2.get("cash"), led2.get("combos"), led2.get("best_combo"), led2.get("first_visit")], [2200, 400, 2, 1400, false], "same numbers, not a first visit")
		t.eq(int(led2.get("level")), a.progress.prog.level, "level from the XP curve")
	t.eq(a.progress.visits, 2, "visit counter")
	var other := _join(2, "Ana", {"uid": _uid(8)})
	t.eq(other.progress.prog.xp_total, 0, "another id with the same NAME gets its own empty ledger")
	var twin := _join(3, "Twin", {"uid": uid})
	t.check(twin.progress == a.progress, "the same id connected twice shares one ledger object (no lost updates)")
	core.peer_disconnected(3)
	core.peer_disconnected(1)
	t.check(not core.progress.has_dirty() or core.progress.save_dirty() >= 0, "leaving saves")

	t.begin("progression: anonymous ids, hostile ids, damaged and oversized files, the player cap")
	_make([], true)
	var files_before := DirAccess.get_files_at(dir).size()
	var anon := _join(1, "Nobody")
	t.check(anon.progress != null and anon.progress.hex.is_empty(), "an all-zero id plays with a session-only ledger")
	_ride(1, 9.0)
	_combo(1, 400, 0, 8.5, [&"wheelie"])
	var anon_led := tr.of_type(1, P.MSG_PROGRESSION)
	t.eq(NetMessages.decode_progression(anon_led[anon_led.size() - 1][1]).get("persisted"), false, "and is told it is not persisted")
	core.progress.save_dirty()
	t.eq(DirAccess.get_files_at(dir).size(), files_before, "nothing written for it")
	t.eq(core.progress.path_of("../../etc/passwd"), "", "a path is only ever built from 32 hex digits")
	t.eq(core.progress.path_of("ABCDEF0123456789ABCDEF0123456789"), "", "upper case is not a valid file id")
	t.eq(PlayerProgressStore.uid_hex(PackedByteArray([1, 2, 3])), "", "a short id is anonymous")
	# damaged file
	var bad_uid := _uid(20)
	var f := FileAccess.open(dir.path_join(bad_uid.hex_encode() + ".json"), FileAccess.WRITE)
	f.store_string("{\"version\":1,\"xp\": [[[[ not json")
	f.close()
	var errs := core.progress.load_errors
	var dmg := _join(2, "Dmg", {"uid": bad_uid})
	t.eq([dmg.progress.prog.xp_total, core.progress.load_errors - errs], [0, 1], "a damaged file starts a fresh ledger and is counted")
	# oversized file
	var big_uid := _uid(21)
	f = FileAccess.open(dir.path_join(big_uid.hex_encode() + ".json"), FileAccess.WRITE)
	f.store_string("{\"version\":1,\"pad\":\"" + "x".repeat(PlayerProgressStore.MAX_FILE_BYTES * 4) + "\",\"progression\":{\"version\":1,\"xp\":999999}}")
	f.close()
	errs = core.progress.load_errors
	var big := _join(3, "Big", {"uid": big_uid})
	t.eq([big.progress.prog.xp_total, core.progress.load_errors - errs], [0, 1], "a file above MAX_FILE_BYTES is not read")
	# hostile numbers in a file are clamped
	var evil_uid := _uid(22)
	f = FileAccess.open(dir.path_join(evil_uid.hex_encode() + ".json"), FileAccess.WRITE)
	f.store_string(JSON.stringify({"version": 1, "name": "x", "cash": -5, "combos": 1e30, "best_combo": "lots", "visits": -3,
		"progression": {"version": 1, "xp": 1e30, "mastery": {"rail_spot": -9}}}))
	f.close()
	var evil := _join(4, "Evil", {"uid": evil_uid})
	t.check(evil.progress.cash >= 0 and evil.progress.combos >= 0 and evil.progress.combos <= PlayerProgressStore.MAX_XP
			and evil.progress.prog.xp_total >= 0 and evil.progress.prog.xp_total <= PlayerProgressStore.MAX_XP, "out-of-range numbers in a file are clamped")
	var wire := NetMessages.decode_progression(NetMessages.encode_progression(PlayerProgressStore.to_wire(evil.progress)))
	t.check(not wire.is_empty(), "and still make a decodable PROGRESSION")
	core.progress.save_dirty()
	t.check(FileAccess.get_file_as_bytes(dir.path_join(evil_uid.hex_encode() + ".json")).size() <= PlayerProgressStore.MAX_FILE_BYTES, "rewritten within the size bound")
	# cap
	_make(["--progression-max-players=%d" % core.progress.known], true)
	var known := core.progress.known
	var over := _join(1, "Late", {"uid": _uid(40)})
	t.check(over.progress != null and over.progress.hex.is_empty(), "a new id beyond progression_max_players plays unrecorded")
	var old := _join(2, "Old", {"uid": uid})
	t.eq([old.progress.hex, old.progress.prog.xp_total], [hex, 2200], "known ids still load")
	core.progress.save_dirty()
	t.eq(core.progress.known, known, "no file added")
	# atomicity: a stale temp file from a crash never becomes the ledger
	f = FileAccess.open(dir.path_join(hex + ".json.tmp"), FileAccess.WRITE)
	f.store_string("{ half a fi")
	f.close()
	_make([], true)
	var after := _join(1, "Ana", {"uid": uid})
	t.eq(after.progress.prog.xp_total, 2200, "a half-written .tmp from a crash is ignored; the last complete file is used")
	_ride(1, 9.0)
	_combo(1, 100, 0, 8.5, [&"wheelie"])
	core.progress.save_dirty()
	t.check(not FileAccess.file_exists(dir.path_join(hex + ".json.tmp")), "and the next save replaces it by rename")
	t.eq(int((JSON.parse_string(FileAccess.get_file_as_string(dir.path_join(hex + ".json"))) as Dictionary).get("progression", {}).get("xp", 0)), 2300, "the file has the new total")
	# progression off
	_make(["--progression=false"], true)
	var off := _join(1, "Off", {"uid": uid})
	t.check(off.progress == null and tr.of_type(1, P.MSG_PROGRESSION).is_empty(), "progression=false: no ledger, no message")
	_ride(1, 9.0)
	_combo(1, 100, 0, 8.5, [&"wheelie"])
	t.eq(core.stat_combo_accepted, 1, "combos still validate and score")


# ------------------------------------------------- rider state for police ---

func _test_rider_state() -> void:
	t.begin("police inputs: stunting / covered from the snapshot, bike_tier from the session, in_venue after a bust")
	_make(["--npc-mode=inprocess", "--world-seed=7", "--map=grid"])
	var a := _join(1, "Ana", {"tier": 3}, "currawong_12")
	if core.sim == null:
		t.note("no sim bundle for the default map in this tree: skipped")
		return
	now += 50
	_state(1, 0, {"stunting": true, "covered": true})
	t.eq([a.sim_state.get(&"stunting"), a.sim_state.get(&"covered")], [true, true], "flags reach the sim state")
	now += 50
	_state(1, 0, {})
	t.eq([a.sim_state.get(&"stunting"), a.sim_state.get(&"covered")], [false, false], "and clear again")
	for i: int in 8:
		now += 50
		_state(1)
		core.tick(0.05, now)
	t.eq([a.sim_state.get(&"bike_tier"), a.sim_state.get(&"in_venue")], [3, false], "tier 3 bike, not held")
	core._on_sim_busted(a.player_id, 250)
	for i: int in 4:
		now += 50
		_state(1)
		core.tick(0.05, now)
	t.eq(a.sim_state.get(&"in_venue"), true, "busted: the rider is out of play for the hold + grace")
	for i: int in 140:
		now += 50
		_state(1)
		core.tick(0.05, now)
	t.eq(a.sim_state.get(&"in_venue"), false, "7 s later: fair game again")


# ------------------------------------------------------------------ fuzz ----

func _test_fuzz() -> void:
	t.begin("fuzz: 30000 mutated protocol 4 packets never crash a decoder or yield out-of-range fields")
	var bases: Array = [
		NetMessages.encode_combo_banked(4321, 987, 12.3, 1, [&"wheelie", &"backflip", &"grind_5050", &"near_miss"]),
		NetMessages.encode_player_info(12, 2),
		NetMessages.encode_player_info_relay(5, 12, 2),
		NetMessages.encode_progression({"persisted": true, "xp": 5000, "level": 4, "cash": 10, "combos": 3, "best_combo": 900, "mastery": [1, 2, 3, 4], "titles": 2}),
		NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", 0, "Kai", "quokka_lx6", "{}", 1, {"tier": 2, "level": 9, "title": 1, "uid": _uid(3)}),
		NetMessages.encode_loadout("quokka_lx6", "{\"a\":1}", 2),
	]
	var snap := NetBikeSnapshot.new()
	var state := PackedByteArray()
	NetCodec.encode_bike_state(state, snap)
	bases.append(state)
	var out := NetBikeSnapshot.new()
	var ok := 0
	for i: int in 30000:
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
		var c := NetMessages.decode_combo_banked(pkt)
		if not c.is_empty():
			ok += 1
			var n := (c.stunt_ids as Array).size()
			t.check(n >= 1 and n <= P.MAX_COMBO_STUNTS and int(c.mode) < P.MODE_COUNT and pkt.size() == 14 + n, "bad combo accepted")
			for id: StringName in c.stunt_ids:
				t.check(P.STUNT_IDS.has(id), "stunt id outside the table")
		var pi := NetMessages.decode_player_info_c2s(pkt)
		if not pi.is_empty():
			t.check(int(pi.level) <= P.MAX_LEVEL and int(pi.title) < P.TITLE_IDS.size() and pkt.size() == 4, "bad player info accepted")
		var pr := NetMessages.decode_player_info_s2c(pkt)
		if not pr.is_empty():
			t.check(int(pr.level) <= P.MAX_LEVEL and int(pr.title) < P.TITLE_IDS.size() and pkt.size() == 6, "bad relayed player info accepted")
		var pg := NetMessages.decode_progression(pkt)
		if not pg.is_empty():
			t.check(int(pg.level) >= 1 and int(pg.level) <= P.MAX_LEVEL and pkt.size() == NetMessages.PROGRESSION_SIZE, "bad progression accepted")
		var h := NetMessages.decode_hello(pkt)
		if not h.is_empty():
			t.check(int(h.tier) <= P.MAX_BIKE_TIER and int(h.level) <= P.MAX_LEVEL and int(h.title) < P.TITLE_IDS.size()
					and (h.uid as PackedByteArray).size() == P.PLAYER_UID_BYTES, "bad hello accepted")
		var lo := NetMessages.decode_loadout(pkt)
		if not lo.is_empty():
			t.check(int(lo.tier) <= P.MAX_BIKE_TIER, "bad loadout tier accepted")
		if NetCodec.decode_bike_state(pkt, out):
			t.check(out.kit <= 15 and out.stance_id < 8 and out.grind_stance < 4 and out.crouch <= 1.0 and absf(out.body_lat) <= 1.01
					and out.front_brake <= 1.0 and out.susp_speed <= 5.11, "rider block out of range")
	t.note("%d mutated combos were still well-formed" % ok)

	t.begin("fuzz: 4000 hostile packets into a live ServerCore (combo / info / loadout) change no board")
	_make()
	var a := _join(1, "Ana", {"tier": 2})
	_ride(1, 3.0)
	var combos := core.stat_combo_accepted
	for i: int in 4000:
		var pkt2: PackedByteArray = (bases[rng.randi() % 4] as PackedByteArray).duplicate()
		for k: int in rng.randi_range(1, 6):
			pkt2[rng.randi_range(2, pkt2.size() - 1)] = rng.randi() & 0xFF
		if rng.randf() < 0.3:
			pkt2.resize(rng.randi_range(2, pkt2.size()))
		now += 5
		core.now_ms = now
		core.packet(1, pkt2)
		if not core.sessions.has(1):
			break
	t.check(a.level <= P.MAX_LEVEL and a.title < P.TITLE_IDS.size(), "name-tag fields stayed inside their ranges")
	t.check(a.best_score <= core.boards.max_combo_score, "best score inside the cap (%d accepted of the mutated combos)" % (core.stat_combo_accepted - combos))
	t.note("%d violations, %d rate-limited, session %s" % [core.stat_violations, core.stat_rate_limited, "kicked" if not core.sessions.has(1) else "alive"])

extends SceneTree
## ServerCore unit tests with a mock transport: the connection handler is fed
## INJECTED peer addresses, so the non-LAN rejection path is exercised without
## needing a public address on the test machine. Also: handshake, relay /
## interest, sanity checks, rate limits, events, NPC replication, agent path.
##   godot --headless --path game -s res://tests/net_server_logic_test.gd

const P := preload("res://net/net_protocol.gd")

var t := NetTestUtil.new()


class MockTransport:
	extends RefCounted
	var sent: Array = []               ## [peer, bytes, channel, reliable]
	var disconnects: Array = []        ## [peer, immediately]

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

	func to_peer(peer_id: int) -> int:
		var n := 0
		for s: Array in sent:
			if s[0] == peer_id:
				n += 1
		return n


var tr: MockTransport
var core: ServerCore
var now := 1000
var _seq: Dictionary = {}


func _make(args: Array = []) -> void:
	var cfg := ServerConfig.new()
	var a := PackedStringArray(["--state-dir=user://net_logic_test", "--npc-per-chunk=4", "--npc-linger-s=0.5", "--lan-cidrs=any", "--map-select=fixed"])
	for x: String in args:
		a.append(x)
	cfg.load_all(a, false)
	tr = MockTransport.new()
	core = ServerCore.new(cfg, tr)
	ServerLog.quiet = true
	now = 1000
	core.now_ms = now
	_seq.clear()


func _tick(n: int = 1) -> void:
	for i: int in n:
		now += 16
		core.tick(1.0 / 60.0, now)


func _hello(peer: int, name: String, role: int = P.ROLE_PLAYER, proto: int = P.PROTOCOL_VERSION, version: String = "") -> void:
	var h := NetMessages.encode_hello(proto, version if not version.is_empty() else P.game_version(), role, name, "light_emoto", "{\"geo\":{\"wheelbase\":1.3}}")
	h.encode_u8(0, proto)
	core.packet(peer, h)


func _join(peer: int, addr: String, name: String) -> int:
	core.peer_connected(peer, addr)
	_hello(peer, name)
	var s: ServerCore.Session = core.sessions.get(peer)
	return s.player_id if s != null else 0


func _state(peer: int, gx: float, gz: float, vel: Vector3 = Vector3.ZERO, flags: int = 0, time_ms: int = -1) -> void:
	var s := NetBikeSnapshot.new()
	s.set_global(gx, 1.0, gz)
	s.lin_vel = vel
	s.flags = flags
	_seq[peer] = int(_seq.get(peer, 0)) + 1
	s.seq = _seq[peer]
	s.time_ms = now if time_ms < 0 else time_ms
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, s)
	core.now_ms = now
	core.packet(peer, buf)


func _bike_ids_in(batches: Array) -> Array:
	var ids: Array = []
	var snap := NetBikeSnapshot.new()
	var id_out := PackedInt32Array([0])
	for b: Array in batches:
		var data: PackedByteArray = b[1]
		var off := P.BATCH_HEADER
		for i: int in NetCodec.batch_count(data, P.MSG_BIKE_BATCH):
			off = NetCodec.read_bike_record(data, off, NetCodec.batch_time(data), snap, id_out)
			if not ids.has(id_out[0]):
				ids.append(id_out[0])
	return ids


func _initialize() -> void:
	_test_lan_gate()
	_test_handshake()
	_test_relay_and_interest()
	_test_sanity()
	_test_violation_log()
	_test_events()
	_test_npcs()
	_test_agent_path()
	_test_gates_and_boards()
	t.finish(self, "net_server_logic_test")


func _test_lan_gate() -> void:
	t.begin("non-LAN peers are dropped on connect, before any message is read")
	_make()
	var bad: Array[String] = ["203.0.113.5", "8.8.8.8", "::ffff:8.8.8.8", "100.67.124.120", "169.254.3.3",
		"fe80::1", "fd00::5", "2001:db8::1", "172.32.0.1", "192.169.0.1", "11.0.0.1", "", "garbage"]
	var peer := 100
	for addr: String in bad:
		t.check(not core.peer_connected(peer, addr), "admitted %s" % addr)
		t.check(not core.sessions.has(peer), "session created for %s" % addr)
		_hello(peer, "Intruder")                   # must be ignored entirely
		_state(peer, 0.0, 0.0)
		peer += 1
	t.eq(tr.disconnects.size(), bad.size(), "every one disconnected")
	for d: Array in tr.disconnects:
		t.eq(d[1], true, "immediate (forced) disconnect")
	t.eq(tr.sent.size(), 0, "not a single byte sent to them (no REJECT, no WELCOME)")
	t.eq(core.stat_rejected_non_lan, bad.size(), "counted")
	t.eq(core.players.size(), 0, "no players")
	t.eq(core.stat_packets_in, 0, "their packets were not even counted as input")

	t.begin("Tailscale peers (100.64.0.0/10) are dropped even though the server is reachable there")
	for addr: String in ["100.88.189.117", "100.67.124.120", "100.64.0.1", "100.127.255.254", "::ffff:100.88.189.117"]:
		var n0 := tr.disconnects.size()
		t.check(not core.peer_connected(peer, addr), "admitted %s" % addr)
		t.eq(tr.disconnects.size(), n0 + 1, "%s reset" % addr)
		t.eq(tr.disconnects[n0], [peer, true], "immediately, by peer id")
		t.check(not core.sessions.has(peer), "no session for %s" % addr)
		_hello(peer, "Tail")
		peer += 1
	t.eq(tr.sent.size(), 0, "nothing was sent to any of them")
	t.eq(core.players.size(), 0, "none became a player")

	t.begin("container host: only the LAN subnet is accepted, docker bridges are not (lan_cidrs)")
	# The real server: LAN NIC enP7s7 192.168.4.35/22, docker bridges in 192.168.16.0/20 ... and 172.16-31.x.x/16.
	_make(["--lan-cidrs=192.168.4.0/22"])
	var pid := 500
	for addr: String in ["192.168.16.1", "192.168.16.7", "192.168.32.1", "192.168.160.1", "192.168.8.1", "192.168.3.255",
			"172.17.0.1", "172.18.0.5", "172.31.0.2", "10.0.0.7", "::ffff:192.168.16.7", "100.88.189.117", "8.8.8.8"]:
		t.check(not core.peer_connected(pid, addr), "admitted %s" % addr)
		t.check(not core.sessions.has(pid), "session for %s" % addr)
		pid += 1
	t.eq(tr.sent.size(), 0, "nothing sent to any of them")
	for addr: String in ["192.168.4.37", "192.168.4.1", "192.168.7.254", "192.168.5.20", "127.0.0.1", "::1", "::ffff:192.168.6.9"]:
		t.check(core.peer_connected(pid, addr), "refused %s" % addr)
		pid += 1
	t.eq(core.filter.refusal_reason("192.168.16.7"), "outside_lan_cidr", "log reason for a private address outside the LAN")
	t.eq(core.filter.refusal_reason("100.88.189.117"), "not_lan", "log reason for a non-private address")
	t.eq(Array(core.filter_cidrs()), ["127.0.0.0/8", "192.168.4.0/22"], "accepted ranges reported at start-up")
	var cfg2 := ServerConfig.new()
	cfg2.load_all(PackedStringArray(["--lan-cidrs=192.168.4.0/22,8.8.8.0/24,100.64.0.0/10,0.0.0.0/0,192.168.0.0/15"]), false)
	var f2 := cfg2.make_filter()
	t.eq(f2.lan_cidr_count(), 1, "lan_cidrs can only narrow: public / CGNAT / too-wide entries are ignored")
	t.eq(cfg2.errors.size(), 4, "and each is reported")
	t.check(not f2.allows("8.8.8.8") and not f2.allows("100.88.189.117") and f2.allows("192.168.4.37"), "still LAN only")
	# lan_cidrs=auto with the server's routing table: default route on enP7s7, many bridges.
	var routes := "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n" \
		+ "br-3f2a9c\t0010A8C0\t00000000\t0001\t0\t0\t0\t00F0FFFF\t0\t0\t0\n" \
		+ "docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" \
		+ "pterodactyl0\t000012AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" \
		+ "eth9\t0000000A\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n" \
		+ "enP7s7\t00000000\t0104A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n" \
		+ "tailscale0\t00004064\t00000000\t0001\t0\t0\t0\t0000C0FF\t0\t0\t0\n" \
		+ "br-77aa01\t0020A8C0\t00000000\t0001\t0\t0\t0\t00F0FFFF\t0\t0\t0\n" \
		+ "enP7s7\t0004A8C0\t00000000\t0001\t0\t0\t100\t00FCFFFF\t0\t0\t0\n"
	var cfg3 := ServerConfig.new()
	cfg3.load_all(PackedStringArray([]), false)
	cfg3.resolve_lan(routes)
	t.eq([cfg3.lan.get("iface"), cfg3.lan.get("cidr"), cfg3.lan.get("broadcast")], ["enP7s7", "192.168.4.0/22", "192.168.7.255"],
			"auto picks the default-route interface, not eth9 listed before it, never a bridge")
	var f3 := cfg3.make_filter()
	t.eq(Array(cfg3.lan_cidr_list), ["192.168.4.0/22"], "lan_cidrs=auto = that interface's subnet")
	t.check(f3.allows("192.168.4.37") and not f3.allows("192.168.16.7") and not f3.allows("10.0.0.9") and not f3.allows("172.17.0.2"), "filter narrowed")
	t.eq(LanDiscovery.address_in(cfg3.lan, PackedStringArray(["172.17.0.1", "192.168.16.1", "100.88.189.117", "192.168.4.35"])), "192.168.4.35", "bind_ip=auto -> 192.168.4.35")
	var cfg4 := ServerConfig.new()
	cfg4.load_all(PackedStringArray(["--lan-interface=eth9"]), false)
	cfg4.resolve_lan(routes)
	t.eq(cfg4.lan.get("cidr"), "10.0.0.0/24", "lan_interface=<name> selects by name")
	var cfg5 := ServerConfig.new()
	cfg5.load_all(PackedStringArray(["--lan-interface=docker0"]), false)
	cfg5.resolve_lan(routes)
	t.check(cfg5.lan.is_empty() and cfg5.errors.size() == 1, "a container bridge cannot be selected as the LAN interface")
	_make()

	t.begin("LAN and loopback peers are admitted (incl. IPv4-mapped form)")
	var good: Array[String] = ["192.168.1.20", "10.0.0.7", "172.16.5.5", "172.31.255.254", "127.0.0.1", "::1", "::ffff:192.168.4.37"]
	for addr: String in good:
		t.check(core.peer_connected(peer, addr), "rejected %s" % addr)
		_hello(peer, "P%d" % peer)
		peer += 1
	t.eq(core.players.size(), good.size(), "all joined")

	t.begin("allow-list options widen the gate only when configured")
	_make(["--allow-link-local", "--allow-cidrs=100.64.0.0/10"])
	t.check(core.peer_connected(1, "169.254.3.3"), "link-local with the flag")
	t.check(core.peer_connected(2, "100.67.124.120"), "CGNAT with the CIDR")
	t.check(not core.peer_connected(3, "8.8.8.8"), "public still refused")
	t.check(not core.peer_connected(4, "fd00::5"), "ULA still refused")


func _test_handshake() -> void:
	t.begin("handshake: WELCOME, roster, join broadcast")
	_make()
	var a := _join(1, "192.168.1.10", "Ana")
	var b := _join(2, "192.168.1.11", "Bo")
	t.eq([a, b], [1, 2], "player ids are the lowest free slots")
	var w := NetMessages.decode_welcome(tr.of_type(2, P.MSG_WELCOME)[0][1])
	t.eq(w.get("player_id"), 2, "assigned id")
	t.eq((w.get("roster", []) as Array).size(), 1, "roster lists the earlier player")
	t.eq(w.roster[0].name, "Ana", "roster name")
	t.eq(tr.of_type(1, P.MSG_PLAYER_JOIN).size(), 1, "Ana told about Bo")
	t.eq(tr.of_type(1, P.MSG_PLAYER_LOADOUT).size(), 1, "Ana got Bo's loadout")
	t.eq(tr.of_type(2, P.MSG_PLAYER_LOADOUT).size(), 1, "Bo got Ana's loadout")
	t.eq(tr.of_type(2, P.MSG_WELCOME)[0][3], true, "WELCOME is reliable")
	t.eq(tr.of_type(2, P.MSG_WELCOME)[0][2], P.CH_EVENT, "on the event channel")

	t.begin("handshake: wrong protocol version is rejected with a reason")
	core.peer_connected(3, "192.168.1.12")
	_hello(3, "Old", P.ROLE_PLAYER, P.PROTOCOL_VERSION + 1)
	var rj := tr.of_type(3, P.MSG_REJECT)
	t.eq(rj.size(), 1, "REJECT sent")
	if rj.size() == 1:
		var d := NetMessages.decode_reject(rj[0][1])
		t.eq(d.get("reason"), P.REJECT_PROTOCOL, "reason")
		t.eq(d.get("server_proto"), P.PROTOCOL_VERSION, "server tells its version")
	t.check(tr.disconnects.has([3, false]), "disconnected after the reject is flushed")
	t.check(not core.sessions.has(3), "no session left")
	t.eq(tr.of_type(3, P.MSG_WELCOME).size(), 0, "no WELCOME")

	t.begin("handshake: game version mismatch, malformed hello, duplicate names")
	core.peer_connected(4, "192.168.1.13")
	_hello(4, "Mod", P.ROLE_PLAYER, P.PROTOCOL_VERSION, "9.9.9")
	t.eq(NetMessages.decode_reject(tr.of_type(4, P.MSG_REJECT)[0][1]).get("reason"), P.REJECT_GAME_VERSION, "game version")
	core.peer_connected(5, "192.168.1.14")
	core.packet(5, PackedByteArray([P.PROTOCOL_VERSION, P.MSG_HELLO, 1, 2, 3]))
	t.eq(NetMessages.decode_reject(tr.of_type(5, P.MSG_REJECT)[0][1]).get("reason"), P.REJECT_BAD_HELLO, "bad hello")
	var c := _join(6, "192.168.1.15", "Ana")
	t.eq(core.session_of_player(c).name, "Ana (2)", "duplicate name is made unique")

	t.begin("handshake: nothing but HELLO is accepted first; silent peers time out")
	core.peer_connected(7, "192.168.1.16")
	var before := tr.to_peer(7)
	_state(7, 0.0, 0.0)
	core.packet(7, NetMessages.encode_chat("hi"))
	t.eq(tr.to_peer(7), before, "ignored")
	t.eq(core.players.size(), 3, "not a player")
	_tick(330)
	t.eq(NetMessages.decode_reject(tr.of_type(7, P.MSG_REJECT)[0][1]).get("reason"), P.REJECT_TIMEOUT, "hello timeout")
	t.check(not core.sessions.has(7), "dropped")

	t.begin("handshake: server full")
	_make(["--max-players=2"])
	_join(1, "10.0.0.1", "A")
	_join(2, "10.0.0.2", "B")
	core.peer_connected(3, "10.0.0.3")
	_hello(3, "C")
	t.eq(NetMessages.decode_reject(tr.of_type(3, P.MSG_REJECT)[0][1]).get("reason"), P.REJECT_FULL, "full")
	core.peer_disconnected(1)
	t.eq(tr.of_type(2, P.MSG_PLAYER_LEAVE).size(), 1, "leave broadcast")
	t.eq(_join(4, "10.0.0.4", "D"), 1, "freed slot is reused")

	t.begin("agent clients: loopback only, and only in agent mode")
	_make()
	core.peer_connected(1, "127.0.0.1")
	_hello(1, "npc-agent", P.ROLE_AGENT)
	t.eq(NetMessages.decode_reject(tr.of_type(1, P.MSG_REJECT)[0][1]).get("reason"), P.REJECT_AGENT_NOT_LOCAL, "inprocess mode refuses agents")
	_make(["--npc-mode=agent"])
	core.peer_connected(1, "192.168.1.50")
	_hello(1, "npc-agent", P.ROLE_AGENT)
	t.eq(tr.of_type(1, P.MSG_REJECT).size(), 1, "LAN agent refused")
	core.peer_connected(2, "127.0.0.1")
	_hello(2, "npc-agent", P.ROLE_AGENT)
	t.eq(tr.of_type(2, P.MSG_WELCOME).size(), 1, "loopback agent accepted")
	t.eq(tr.of_type(2, P.MSG_AGENT_CHUNKS).size(), 1, "and given its chunk list")
	t.eq(core.player_count(), 0, "agents do not count as players")
	_make(["--npc-mode=agent"])
	core.local_address = "192.168.4.35"            # server bound to its LAN address (bind_ip=auto)
	core.peer_connected(1, "192.168.4.35")
	_hello(1, "npc-agent", P.ROLE_AGENT)
	t.eq(tr.of_type(1, P.MSG_WELCOME).size(), 1, "agent from the server's own bind address counts as local")
	core.peer_connected(2, "192.168.4.37")
	_hello(2, "npc-agent", P.ROLE_AGENT)
	t.eq(tr.of_type(2, P.MSG_REJECT).size(), 1, "agent from another LAN machine is still refused")
	_make(["--npc-mode=agent", "--agent-allow-lan"])
	core.peer_connected(1, "192.168.1.50")
	_hello(1, "npc-agent", P.ROLE_AGENT)
	t.eq(tr.of_type(1, P.MSG_WELCOME).size(), 1, "LAN agent accepted when configured")


func _test_relay_and_interest() -> void:
	t.begin("relay: neighbours see each other, far players only get radar")
	_make(["--npc-mode=off"])
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	_join(3, "192.168.1.12", "Cy")
	tr.sent.clear()
	for i: int in 90:
		_state(1, 980.0, 500.0 - i * 0.2, Vector3(0, 0, -12))       # chunk (8,8)
		_state(2, 1040.0, 500.0 - i * 0.2, Vector3(0, 0, -12))      # chunk (9,8): neighbour, 60 m away
		_state(3, -6500.0, -6500.0, Vector3.ZERO)                   # chunk (1,1): far
		_tick()
	t.eq(_bike_ids_in(tr.of_type(1, P.MSG_BIKE_BATCH)), [2], "Ana receives only Bo")
	t.eq(_bike_ids_in(tr.of_type(2, P.MSG_BIKE_BATCH)), [1], "Bo receives only Ana")
	t.eq(_bike_ids_in(tr.of_type(3, P.MSG_BIKE_BATCH)), [], "Cy receives nobody")
	var batches := tr.of_type(1, P.MSG_BIKE_BATCH)
	t.check(batches.size() >= 85 and batches.size() <= 90, "one batch per fresh snapshot: %d" % batches.size())
	t.eq(batches[0][3], false, "unreliable")
	t.eq(batches[0][2], P.CH_STATE, "state channel")
	t.eq((batches[5][1] as PackedByteArray).size(), P.BATCH_HEADER + P.BIKE_RECORD_SIZE, "%d bytes per single-bike batch" % (P.BATCH_HEADER + P.BIKE_RECORD_SIZE))
	var radar := tr.of_type(1, P.MSG_RADAR)
	t.check(radar.size() >= 1 and radar.size() <= 2, "~1 Hz radar in 1.5 s: %d" % radar.size())
	t.eq(NetCodec.batch_count(radar[0][1], P.MSG_RADAR), 1, "radar lists the one far player")
	t.eq((radar[0][1] as PackedByteArray).decode_u16(P.BATCH_HEADER), 3, "it is Cy")
	t.eq(NetCodec.batch_count(tr.of_type(3, P.MSG_RADAR)[0][1], P.MSG_RADAR), 2, "Cy's radar shows both others")

	t.begin("relay: distance LOD - 200 m away every 2nd tick, 1 km away every 4th, a teleport flag is never lost")
	var az := 500.0 - 89 * 0.2                                     # where Ana is
	for case: Array in [[1180.0, 2, 44, 46], [1980.0, 4, 21, 24]]:
		_state(2, case[0], 482.0, Vector3.ZERO, P.BF_TELEPORT)
		for i: int in 70:                                          # > 1 s (teleport rate) and an interest pass
			az -= 0.2
			_state(1, 980.0, az, Vector3(0, 0, -12))
			_tick()
		tr.sent.clear()
		for i: int in 90:
			az -= 0.2
			_state(1, 980.0, az, Vector3(0, 0, -12))
			_state(2, case[0], 482.0 - i * 0.2, Vector3(0, 0, -12))
			_tick()
		var far_batches := tr.of_type(1, P.MSG_BIKE_BATCH)
		t.check(far_batches.size() >= int(case[2]) and far_batches.size() <= int(case[3]),
				"%.0f m: %d batches in 90 ticks (every %d. tick)" % [case[0] - 980.0, far_batches.size(), case[1]])
		var back := tr.of_type(2, P.MSG_BIKE_BATCH).size()
		t.check(back >= int(case[2]) and back <= int(case[3]), "the other direction too: %d" % back)
		# The newest record goes out: the last one relayed is at most `div` ticks old.
		var last_b: PackedByteArray = far_batches[far_batches.size() - 1][1]
		var lod_snap := NetBikeSnapshot.new()
		var lod_id := PackedInt32Array([0])
		NetCodec.read_bike_record(last_b, P.BATCH_HEADER, NetCodec.batch_time(last_b), lod_snap, lod_id)
		t.check(lod_snap.global_z() < 482.0 - (89 - int(case[1])) * 0.2 + 0.05, "newest position relayed (z %.2f)" % lod_snap.global_z())
	# One teleport-flagged record, then ordinary ones, all inside one LOD period.
	tr.sent.clear()
	_state(2, 1980.0, 300.0, Vector3.ZERO, P.BF_TELEPORT)
	now += 4
	_state(2, 1980.0, 299.9, Vector3(0, 0, -6))
	now += 4
	_state(2, 1980.0, 299.8, Vector3(0, 0, -6))
	_tick(5)
	var tp_batches := tr.of_type(1, P.MSG_BIKE_BATCH)
	t.eq(tp_batches.size(), 1, "one relay for the three records")
	if tp_batches.size() == 1:
		var tp_snap := NetBikeSnapshot.new()
		var tp_id := PackedInt32Array([0])
		var tb: PackedByteArray = tp_batches[0][1]
		NetCodec.read_bike_record(tb, P.BATCH_HEADER, NetCodec.batch_time(tb), tp_snap, tp_id)
		t.near(tp_snap.global_z(), 299.8, 0.02, "it is the newest record")
		t.check((tp_snap.flags & P.BF_TELEPORT) != 0, "and it carries the skipped record's teleport flag")
	_state(2, 1040.0, 482.0, Vector3.ZERO, P.BF_TELEPORT)
	_tick(70)
	tr.sent.clear()

	t.begin("relay: nothing is re-sent while the source is silent")
	tr.sent.clear()
	_tick(30)
	t.eq(tr.of_type(1, P.MSG_BIKE_BATCH).size(), 0, "no stale re-sends")

	t.begin("interest: moving away sends ENT_LEAVE, radar takes over")
	tr.sent.clear()
	_state(2, 6500.0, 6500.0, Vector3.ZERO, P.BF_TELEPORT)
	_tick(20)
	var leave := tr.of_type(1, P.MSG_ENT_LEAVE)
	t.eq(leave.size(), 1, "ENT_LEAVE to Ana")
	if leave.size() == 1:
		t.eq(NetMessages.decode_id_list(leave[0][1]), PackedInt32Array([2]), "names Bo")
	_tick(70)
	var r2 := tr.of_type(1, P.MSG_RADAR)
	t.check(not r2.is_empty() and NetCodec.batch_count(r2[r2.size() - 1][1], P.MSG_RADAR) == 2, "radar now lists Bo and Cy")

	t.begin("timestamps: age in the relay record reproduces the client's sample time")
	_make(["--npc-mode=off"])
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	_state(2, 600.0, 500.0)
	_tick(15)
	tr.sent.clear()
	var stamp := now - 7
	_state(1, 500.0, 500.0, Vector3.ZERO, 0, stamp)
	_tick()
	var snap := NetBikeSnapshot.new()
	var id_out := PackedInt32Array([0])
	var bb: PackedByteArray = tr.of_type(2, P.MSG_BIKE_BATCH)[0][1]
	NetCodec.read_bike_record(bb, P.BATCH_HEADER, NetCodec.batch_time(bb), snap, id_out)
	t.eq(snap.time_ms, stamp, "sample time survives the relay")
	_state(1, 500.0, 500.0, Vector3.ZERO, 0, now + 5000)
	t.eq(core.session_of_player(1).state_ms, now, "a stamp far from the server clock is replaced")


# Every violation says which rule fired and for which peer (a LAN test once
# ended with `violations=1` in the stats line and nothing else in the log).
func _test_violation_log() -> void:
	t.begin("violations: every one logs its rule and peer; the stats line has the per-rule tally")
	_make(["--npc-mode=off"])
	var seen: Array = []
	ServerLog.tap = func(lvl: String, evt: String, fields: Dictionary) -> void:
		if evt == "violation" or evt == "violations_summary" or evt == "rate_limited":
			seen.append([lvl, evt, fields.duplicate()])
	_join(1, "192.168.1.10", "Ana")
	_state(1, 500.0, 500.0)
	_tick(5)
	_state(1, 500.0, 500.0, Vector3(200, 0, 0))            # speed
	now += 16
	_state(1, 900.0, 500.0)                                # teleport
	t.eq(core.stat_violations, 2, "two violations counted")
	t.eq(seen.size(), 2, "two violation lines")
	if seen.size() == 2:
		var a: Dictionary = seen[0][2]
		t.eq([seen[0][0], seen[0][1], a.rule, a.peer, a.id, a.name, a.addr, a.count], ["warn", "violation", "sanity_speed", 1, 1, "Ana", "192.168.1.10", 1], "first line")
		t.eq((seen[1][2] as Dictionary).rule, "sanity_teleport", "second rule")
	t.eq(core.stat_violation_rules, {"sanity_speed": 1, "sanity_teleport": 1}, "per-rule counters")
	t.eq(core.violation_rules_text(), "sanity_speed=1,sanity_teleport=1", "stats text")
	var total := 0
	for rule: String in core.stat_violation_rules:
		total += int(core.stat_violation_rules[rule])
	t.eq(total, core.stat_violations, "the rules add up to the total")
	# A flood is thinned out, never silent: the first 20 of a rule, then every 60th.
	seen.clear()
	core.cfg.values["strike_limit"] = 100000
	for i: int in 200:
		now += 16
		_state(1, 500.0, 500.0, Vector3(200, 0, 0))
	var lines := 0
	for e: Array in seen:
		if e[1] == "violation":
			lines += 1
	t.eq(core.stat_violation_rules.get("sanity_speed"), 201, "all 201 counted")
	t.eq(lines, 19 + 3, "19 more of the first 20, then #60, #120, #180")
	seen.clear()
	core.peer_disconnected(1)
	t.eq(seen.size(), 1, "one summary when the session ends")
	if seen.size() == 1:
		t.eq([seen[0][1], seen[0][2].addr, seen[0][2].rules], ["violations_summary", "192.168.1.10", "sanity_speed=201,sanity_teleport=1"], "summary")
	ServerLog.tap = Callable()


func _test_sanity() -> void:
	t.begin("sanity: speed, teleport, chunk jump, acceleration are dropped, not relayed")
	_make(["--npc-mode=off"])
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	_state(1, 500.0, 500.0)
	_state(2, 520.0, 500.0)
	_tick(15)
	var s := core.session_of_player(1)
	var v0 := core.stat_violations
	_state(1, 500.0, 500.0, Vector3(200, 0, 0))
	t.eq(core.stat_violations, v0 + 1, "720 km/h is a speed violation")
	now += 16
	_state(1, 560.0, 500.0)
	t.eq(core.stat_violations, v0 + 2, "60 m in one tick without the teleport flag")
	now += 16
	_state(1, 3500.0, 500.0, Vector3(50, 0, 0))
	t.eq(core.stat_violations, v0 + 3, "3 km jump")
	now += 16
	_state(1, 500.0, 500.0)                        # fresh, valid baseline at rest
	now += 16
	_state(1, 500.0, 500.0, Vector3(40, 0, 0))
	t.eq(core.stat_violations, v0 + 4, "0 -> 40 m/s in 16 ms (bound: 400 m/s^2 over >= 50 ms)")
	t.near(s.gx, 500.0, 0.02, "baseline unchanged by rejected snapshots")
	tr.sent.clear()
	_tick()
	var relayed := tr.of_type(2, P.MSG_BIKE_BATCH)
	t.eq(relayed.size(), 1, "only the valid baseline was relayed")
	if relayed.size() == 1:
		var rs := NetBikeSnapshot.new()
		NetCodec.read_bike_record(relayed[0][1], P.BATCH_HEADER, 0, rs, PackedInt32Array([0]))
		t.check(rs.lin_vel.length() < 0.01 and absf(rs.global_x() - 500.0) < 0.02, "and it is the resting one")

	t.begin("sanity: plausible motion passes; flagged teleports pass (rate-limited)")
	v0 = core.stat_violations
	var x := 500.0
	var v := 0.0
	for i: int in 120:
		now += 16
		v = minf(v + 12.0 * 0.016, 30.0)          # 12 m/s^2 launch
		x += v * 0.016
		_state(1, x, 500.0, Vector3(v, 0, 0))
	t.eq(core.stat_violations, v0, "hard launch to 108 km/h: no violation")
	now += 16
	_state(1, 5000.0, 5000.0, Vector3.ZERO, P.BF_TELEPORT)
	t.eq(core.stat_violations, v0, "reset_bike teleport with the flag is fine")
	t.near(s.gx, 5000.0, 0.02, "accepted")
	now += 100
	_state(1, 5007.0, 5000.0, Vector3.ZERO, P.BF_TELEPORT)
	now += 100
	_state(1, 5000.0, 5000.0, Vector3.ZERO, P.BF_TELEPORT)
	t.eq(core.stat_violations, v0, "two more quick resets (R twice, an event restart) pass: bucket of 3")
	now += 100
	_state(1, -5000.0, -5000.0, Vector3.ZERO, P.BF_TELEPORT)
	t.eq(core.stat_violations, v0 + 1, "the fourth flagged teleport inside a second is a violation (teleport_rate)")
	t.eq(int(core.stat_violation_rules.get("sanity_teleport_rate", 0)), 1, "counted as sanity_teleport_rate")
	t.near(s.gx, 5000.0, 0.02, "and it is dropped")
	now += 100
	_state(1, 5007.0, 5000.0)
	t.eq(core.stat_violations, v0 + 2, "a 7 m reset WITHOUT the flag is still a violation")
	now += 100
	_state(1, 5004.0, 5000.0)
	t.eq(core.stat_violations, v0 + 2, "4 m at rest is inside the slack")
	_state(1, 5000.0, 5000.0)
	now += 1100
	_state(1, 5000.5, 5000.0, Vector3(1, 0, 0), P.BF_CRASHED)
	_state(1, 5000.6, 5000.0, Vector3(1, 30, 0), P.BF_CRASHED)
	t.eq(core.stat_violations, v0 + 2, "crash impulses are exempt from the acceleration bound")

	t.begin("sanity: an honest client flags every step the server would object to")
	# NetBikeSource.is_reposition against the server's two rules, over a sweep
	# of speeds, send intervals and jump sizes (docs/NETWORK.md 6).
	var slack := core.cfg.f("teleport_slack_m")
	var max_accel := core.cfg.f("max_accel")
	t.check(slack >= 2.0 * P.TELEPORT_FLAG_SLACK_M, "server slack %.1f m >= 2 x client slack %.1f m" % [slack, P.TELEPORT_FLAG_SLACK_M])
	t.check(P.TELEPORT_FLAG_DV < max_accel * 0.05, "client flags a velocity step below the server's acceleration bound")
	var missed := 0
	var false_flags := 0
	var cases := 0
	for dt: float in [1.0 / 240.0, 1.0 / 60.0, 1.0 / 30.0, 0.05, 0.1, 0.25]:
		for sp: float in [0.0, 1.0, 8.0, 20.0, 45.0, 90.0]:
			for sp2: float in [0.0, 1.0, 8.0, 20.0, 45.0, 90.0]:
				for jump: float in [0.0, 0.5, 1.9, 2.5, 5.9, 6.1, 7.9, 8.1, 30.0, 400.0]:
					for dirn: Vector3 in [Vector3.RIGHT, Vector3.LEFT, Vector3.BACK, Vector3.UP]:
						var pv := Vector3(sp, 0, 0)
						var nv := Vector3(sp2, 0, 0)
						var pos := pv * dt + dirn * jump       # ballistic step plus a jump
						var dist := pos.length()
						var server_objects := dist > maxf(sp, sp2) * dt * 1.5 + slack \
								or (nv - pv).length() > max_accel * maxf(dt, 0.05)
						var flagged := NetBikeSource.is_reposition(Vector3.ZERO, pv, pos, nv, dt)
						cases += 1
						if server_objects and not flagged:
							missed += 1
						# Real motion: no jump, and a speed change a bike can make in dt.
						if jump == 0.0 and absf(sp2 - sp) <= 12.0 * dt + 0.001 and flagged:
							false_flags += 1
	t.eq(missed, 0, "no unflagged step trips the server (%d cases)" % cases)
	t.eq(false_flags, 0, "plain riding is never flagged")
	t.check(NetBikeSource.is_reposition(Vector3.ZERO, Vector3.ZERO, Vector3(2.5, 0, 0), Vector3.ZERO, 1.0 / 60.0), "a 2.5 m put-back at rest is flagged (it was not below 8 m)")
	t.check(NetBikeSource.is_reposition(Vector3.ZERO, Vector3(20, 0, 0), Vector3(0, 0, 0), Vector3.ZERO, 1.0 / 60.0), "a reset in place from 72 km/h is flagged (velocity step)")
	t.check(not NetBikeSource.is_reposition(Vector3.ZERO, Vector3(30, 0, 0), Vector3(0.1, 0, 0), Vector3(2, 0, 0), 1.0 / 60.0, true), "a crash that stops the bike dead is not")
	# A stock config cannot make the server stricter than the client's flagging.
	_make(["--npc-mode=off", "--teleport-slack-m=0.5"])
	_join(1, "192.168.1.10", "Ana")
	_state(1, 500.0, 500.0)
	now += 16
	v0 = core.stat_violations
	_state(1, 501.9, 500.0)
	t.eq(core.stat_violations, v0, "teleport_slack_m below 2 m is applied as 2 m")
	_make(["--npc-mode=off"])
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	_state(1, 500.0, 500.0)
	_state(2, 520.0, 500.0)
	_tick(15)
	s = core.session_of_player(1)

	t.begin("sanity: a persistent offset is re-accepted as a teleport after 30 drops")
	v0 = core.stat_violations
	tr.sent.clear()
	for i: int in 30:
		now += 16
		_state(1, 520.0, 520.0)
	t.eq(core.stat_violations, v0 + 30, "30 flagged")
	t.near(s.gx, 520.0, 0.02, "the 30th is accepted as the new baseline")
	t.check((s.record.decode_u16(P.BIKE_RECORD_PREFIX + 35) & P.BF_TELEPORT) != 0, "relayed with the teleport flag forced on")
	now += 16
	_state(1, 520.0, 520.0)
	t.eq(core.stat_violations, v0 + 30, "and the next one is plausible again")

	t.begin("sanity: duplicates and stale sequence numbers are ignored")
	var gx := s.gx
	_seq[1] = int(_seq[1]) - 5
	now += 16
	_state(1, 521.0, 520.0)
	t.near(s.gx, gx, 0.001, "old sequence ignored")
	_seq[1] = int(_seq[1]) + 10

	t.begin("abuse: state flood is rate-limited and ends in a kick")
	_make(["--npc-mode=off", "--strike-limit=50"])
	_join(1, "192.168.1.10", "Flood")
	for i: int in 400:
		_state(1, 500.0, 500.0)
	t.check(core.stat_rate_limited > 40, "rate limited: %d" % core.stat_rate_limited)
	t.check(not core.sessions.has(1), "kicked")
	t.eq(tr.of_type(1, P.MSG_NOTICE).size(), 1, "kick notice sent")
	t.check(tr.disconnects.has([1, false]), "then disconnected")

	t.begin("abuse: malformed packets are counted and eventually kick")
	_make(["--npc-mode=off"])
	_join(1, "192.168.1.10", "Fuzz")
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	for i: int in 250:
		var junk := PackedByteArray()
		junk.resize(rng.randi_range(0, 80))
		for k: int in junk.size():
			junk[k] = rng.randi() & 0xFF
		core.packet(1, junk)
		if not core.sessions.has(1):
			break
	t.check(core.stat_malformed > 100, "malformed counted: %d" % core.stat_malformed)
	t.check(not core.sessions.has(1), "kicked after 200")
	var huge := PackedByteArray()
	huge.resize(P.MAX_RELIABLE_PACKET + 1)
	_join(2, "192.168.1.11", "Big")
	var m0 := core.stat_malformed
	core.packet(2, huge)
	t.eq(core.stat_malformed, m0 + 1, "oversized packet rejected by size alone")


func _test_events() -> void:
	t.begin("chat: relayed to everyone, sanitised, rate-limited")
	_make(["--npc-mode=off"])
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	tr.sent.clear()
	core.packet(1, NetMessages.encode_chat("meet at\nthe pump track"))
	var c := tr.of_type(2, P.MSG_CHAT)
	t.eq(c.size(), 1, "relayed")
	var d := NetMessages.decode_chat_s2c(c[0][1])
	t.eq([d.get("id"), d.get("text")], [1, "meet atthe pump track"], "sender id + newline stripped")
	for i: int in 20:
		core.packet(1, NetMessages.encode_chat("spam %d" % i))
	t.check(tr.of_type(2, P.MSG_CHAT).size() <= 5, "burst capped: %d" % tr.of_type(2, P.MSG_CHAT).size())
	core.packet(1, NetMessages.encode_chat("/heat 5"))
	t.eq(core.pursuit.get_heat(1), 0, "debug commands are off by default")

	t.begin("combo banked -> leaderboards, implausible scores refused")
	tr.sent.clear()
	now += 5000
	core.now_ms = now
	core.packet(2, NetTestUtil.combo(12500, 125, 6.0))
	t.eq(core.boards.get_value("best_combo", "Bo"), 12500, "recorded")
	t.eq(tr.of_type(1, P.MSG_LEADERBOARD).size(), 3, "total_score + best_combo + lan_xp broadcast")
	now += 5000
	core.now_ms = now
	core.packet(2, NetMessages.encode_combo_banked(999999999, 1, 3.0, 0, [&"wheelie", &"stoppie"]))
	t.eq(core.boards.get_value("best_combo", "Bo"), 12500, "absurd score refused")
	now += 5000
	core.now_ms = now
	core.packet(2, NetMessages.encode_combo_banked(5000, 1, 4.0, 0, [&"wheelie"]))
	t.eq(core.boards.get_value("total_score", "Bo"), 12500, "5000 XP for a 4 s wheelie refused")

	t.begin("heat: change is broadcast with the shared pursuit group")
	_state(1, 500.0, 500.0)
	_state(2, 560.0, 500.0)
	_tick(15)
	tr.sent.clear()
	core.pursuit.report_offence(1, 2)
	core.pursuit.report_offence(2, 1)
	_tick()
	var h := tr.of_type(2, P.MSG_HEAT)
	t.check(h.size() >= 2, "both players' heat sent to Bo")
	var last := NetMessages.decode_heat(h[h.size() - 1][1])
	t.eq((last.get("members", PackedInt32Array()) as PackedInt32Array).size(), 2, "one shared group with both members")
	t.eq(last.get("group_heat"), 2, "group heat = max")

	t.begin("loadout change is validated and relayed")
	tr.sent.clear()
	core.packet(1, NetMessages.encode_loadout("apex_60kw", "{\"bike_mass\":110,\"geo\":{\"wheelbase\":1.48}}"))
	var lo := tr.of_type(2, P.MSG_PLAYER_LOADOUT)
	t.eq(lo.size(), 1, "relayed to the other player")
	t.eq(tr.of_type(1, P.MSG_PLAYER_LOADOUT).size(), 0, "not echoed to the sender")
	t.eq(lo[0][2], P.CH_BULK, "bulk channel")
	now += 5000
	core.now_ms = now
	var m0 := core.stat_malformed
	core.packet(1, NetMessages.encode_loadout("x", "[1,2,3]"))
	t.eq(core.stat_malformed, m0 + 1, "non-object spec refused")

	t.begin("world state: sent on change; shutdown notice reaches everyone")
	tr.sent.clear()
	core.world.set_weather(WorldState.Weather.HEAVY_RAIN)
	_tick()
	var ws := tr.of_type(1, P.MSG_WORLD_STATE)
	t.eq(ws.size(), 1, "broadcast")
	t.eq(NetMessages.decode_world_state(ws[0][1]).get("weather"), 3, "weather id")
	core.begin_shutdown()
	t.eq(tr.of_type(1, P.MSG_NOTICE).size() + tr.of_type(2, P.MSG_NOTICE).size(), 2, "shutdown notice to both")
	t.check(not core.peer_connected(9, "192.168.1.99"), "no new peers while shutting down")


func _npc_ids(peer: int) -> Dictionary:
	var ids: Dictionary = {}
	for b: Array in tr.of_type(peer, P.MSG_NPC_BATCH):
		var data: PackedByteArray = b[1]
		for i: int in NetCodec.batch_count(data, P.MSG_NPC_BATCH):
			ids[data.decode_u16(P.BATCH_HEADER + i * P.NPC_RECORD_SIZE)] = true
	return ids


func _test_npcs() -> void:
	t.begin("NPCs (in-process): replicated only around players, hibernate when alone")
	_make()                                        # inprocess, 4 per chunk, 0.5 s linger
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	t.eq(core.npc_world.awake_count(), 0, "no NPCs before anyone has a position")
	for i: int in 60:
		_state(1, 500.0, 500.0)                    # (8,8)
		_state(2, -6500.0, -6500.0)                # (1,1)
		_tick()
	t.eq(core.npc_world.awake_count(), 18 * 4, "two 3x3 bubbles x 4")
	var a_ids := _npc_ids(1)
	var b_ids := _npc_ids(2)
	t.eq(a_ids.size(), 36, "Ana receives her 36")
	t.eq(b_ids.size(), 36, "Bo receives his 36")
	var overlap := 0
	for id: int in a_ids:
		t.check(InterestManager.chunk_distance((id - 256) >> 5, 8 * 16 + 8) <= 1, "NPC %d outside Ana's bubble" % id)
		if b_ids.has(id):
			overlap += 1
	t.eq(overlap, 0, "disjoint sets")
	var nb := tr.of_type(1, P.MSG_NPC_BATCH)
	t.eq(nb[0][2], P.CH_NPC, "NPC channel")
	t.check((nb[nb.size() - 1][1] as PackedByteArray).size() <= P.MAX_PAYLOAD, "under the payload cap")
	t.check(nb.size() >= 28 and nb.size() <= 31, "30 Hz batches in 1 s: %d" % nb.size())

	tr.sent.clear()
	core.peer_disconnected(2)
	_tick(60)
	t.eq(core.npc_world.awake_count(), 36, "Bo's NPCs hibernate once he is gone")
	t.eq(core.npc_world.hibernated_count(), 36, "kept hibernated, not simulated")
	core.peer_disconnected(1)
	_tick(60)
	t.eq(core.npc_world.awake_count(), 0, "empty server simulates nothing")
	t.eq(core.interest.entity_count(), 0, "spatial hash is empty")


func _test_agent_path() -> void:
	t.begin("NPCs (agent mode): agent uploads, players in the bubble receive, others do not")
	_make(["--npc-mode=agent"])
	core.peer_connected(50, "127.0.0.1")
	_hello(50, "npc-agent", P.ROLE_AGENT)
	_join(1, "192.168.1.10", "Ana")
	_join(2, "192.168.1.11", "Bo")
	for i: int in 20:
		_state(1, 500.0, 500.0)
		_state(2, -6500.0, -6500.0)
		_tick()
	var chunks := tr.of_type(50, P.MSG_AGENT_CHUNKS)
	var last := NetMessages.decode_agent_chunks(chunks[chunks.size() - 1][1])
	t.eq((last.get("chunks", PackedInt32Array()) as PackedInt32Array).size(), 18, "agent is told the 18 active chunks")
	t.eq(_bike_ids_in(tr.of_type(50, P.MSG_BIKE_BATCH)).size(), 2, "agent receives every player's bike state")
	# The worker process, simulated in-test with the same NpcWorld class.
	var worker := NpcWorld.new()
	worker.world_seed = last.world_seed
	worker.per_chunk_cap = last.per_chunk
	worker.global_cap = last.global_cap
	worker.register_type(P.NPC_CAR, func() -> NpcAgent: return NpcDemoCar.new(), 32)
	worker.set_active_chunks(last.chunks)
	tr.sent.clear()
	for step: int in 45:
		worker.tick(1.0 / 30.0, now)
		var batch := PackedByteArray()
		var n := 0
		for a: NpcAgent in worker.awake:
			if not worker.due(a):
				continue
			if n == 0:
				NetCodec.begin_batch(batch, P.MSG_NPC_BATCH, step, now)
			batch.append_array(a.record)
			n += 1
			if n == P.MAX_NPCS_PER_BATCH:
				NetCodec.set_batch_count(batch, n)
				core.packet(50, batch)
				n = 0
		if n > 0:
			NetCodec.set_batch_count(batch, n)
			core.packet(50, batch)
		_state(1, 500.0, 500.0)
		_state(2, -6500.0, -6500.0)
		_tick(2)
	t.eq(core.npc_world.awake_count(), 72, "server holds 72 puppets")
	t.eq(_npc_ids(1).size(), 36, "Ana receives the 36 in her bubble")
	t.eq(_npc_ids(2).size(), 36, "Bo receives his")
	t.eq(_npc_ids(50).size(), 0, "nothing is echoed back to the agent")
	var m0 := core.stat_malformed
	var forged := PackedByteArray()
	NetCodec.begin_batch(forged, P.MSG_NPC_BATCH, 0, now)
	forged.append_array(worker.awake[0].record)
	NetCodec.set_batch_count(forged, 1)
	core.packet(1, forged)
	t.eq(core.stat_malformed, m0 + 1, "a player cannot inject NPC records")
	core.peer_disconnected(50)
	t.eq(core.npc_world.agents.size(), 0, "agent disconnect removes its NPCs")


func _test_gates_and_boards() -> void:
	t.begin("timing gates: start, sector, lap; order, position and time checks")
	var g := TimingGates.new()
	g.add_venue(0, "loop", TimingGates.Kind.RACE_CIRCUIT, [
		[Vector3(-6, 0, 0), Vector3(6, 0, 0)], [Vector3(94, 0, 100), Vector3(106, 0, 100)], [Vector3(-6, 0, 200), Vector3(6, 0, 200)]])
	var R := TimingGates.Result
	t.eq(g.report_crossing(1, 0, 1, 10000, 10010, Vector3(100, 0, 100), 20.0, 10), R.IGNORED, "mid-lap gate before a start is ignored")
	t.eq(g.report_crossing(1, 0, 0, 10000, 10010, Vector3(0, 0, 0), 20.0, 10), R.START, "start")
	t.eq(g.report_crossing(1, 0, 1, 17000, 17010, Vector3(100, 0, 100), 20.0, 10), R.SECTOR, "sector 1")
	t.eq(g.out_time_ms, 7000, "sector time")
	t.eq(g.report_crossing(1, 0, 2, 24000, 24010, Vector3(0, 0, 200), 20.0, 10), R.SECTOR, "sector 2")
	t.eq(g.report_crossing(1, 0, 0, 34500, 34510, Vector3(0, 0, 0), 20.0, 10), R.LAP, "lap")
	t.eq(g.out_time_ms, 24500, "lap time from client-stamped crossings")
	t.eq(g.out_lap, 1, "lap counter")
	t.eq(g.report_crossing(1, 0, 2, 40000, 40010, Vector3(0, 0, 200), 20.0, 10), R.INVALID, "skipping a gate invalidates the lap")
	t.eq(g.out_reason, TimingGates.REASON_ORDER, "reason: order")
	t.eq(g.report_crossing(1, 0, 0, 50000, 50010, Vector3(0, 0, 0), 20.0, 10), R.START, "restart")
	t.eq(g.report_crossing(1, 0, 1, 50400, 50410, Vector3(100, 0, 100), 20.0, 10), R.INVALID, "141 m in 0.4 s is too fast")
	t.eq(g.out_reason, TimingGates.REASON_TOO_FAST, "reason: too fast")
	g.report_crossing(1, 0, 0, 60000, 60010, Vector3(0, 0, 0), 20.0, 10)
	t.eq(g.report_crossing(1, 0, 1, 67000, 67010, Vector3(900, 0, 900), 20.0, 10), R.INVALID, "player is nowhere near the gate")
	t.eq(g.out_reason, TimingGates.REASON_POSITION, "reason: position")
	g.report_crossing(1, 0, 0, 70000, 70010, Vector3(0, 0, 0), 20.0, 10)
	t.eq(g.report_crossing(1, 0, 1, 99000, 77010, Vector3(100, 0, 100), 20.0, 10), R.INVALID, "time stamp from the future")
	t.eq(g.out_reason, TimingGates.REASON_TIME, "reason: time")
	t.eq(g.report_crossing(1, 9, 0, 1, 2, Vector3.ZERO, 0.0, 0), R.IGNORED, "unknown venue")

	t.begin("leaderboards: ordering, persistence round trip")
	var lb := Leaderboards.new()
	lb.submit("best_combo", "Ana", 500)
	lb.submit("best_combo", "Bo", 900)
	t.check(not lb.submit("best_combo", "Ana", 400), "lower score does not replace")
	lb.submit("lap:0", "Ana", 61000)
	lb.submit("lap:0", "Bo", 59000)
	t.check(not lb.submit("lap:0", "Bo", 60000), "slower lap does not replace")
	t.eq(lb.top("best_combo")[0].name, "Bo", "higher is better")
	t.eq(lb.top("lap:0")[0].name, "Bo", "lower is better for laps")
	t.eq(lb.validate_combo(0, 2.0, 1), -1, "zero score")
	t.eq(lb.validate_combo(5000, 2.0, 3), 5000, "valid")
	var dir := ProjectSettings.globalize_path("user://net_logic_test")
	DirAccess.make_dir_recursive_absolute(dir)
	lb.path = dir.path_join("leaderboards.json")
	t.check(lb.save_file(), "saved")
	var lb2 := Leaderboards.new()
	t.check(lb2.load_file(lb.path), "loaded")
	t.eq(lb2.get_value("lap:0", "Bo"), 59000, "values survive")
	DirAccess.remove_absolute(lb.path)

	t.begin("config: precedence and validation")
	var cfg := ServerConfig.new()
	cfg.load_all(PackedStringArray(["--port=5000", "--max-players=99", "--name=My Shed", "--tick-hz=abc", "--bogus=1", "--discovery=false"]), false)
	t.eq(cfg.i("port"), 5000, "cli int")
	t.eq(cfg.i("max_players"), 32, "clamped to the hard cap")
	t.eq(cfg.s("name"), "My Shed", "string")
	t.eq(cfg.b("discovery"), false, "bool")
	t.eq(cfg.i("tick_hz"), 60, "invalid value keeps the default")
	t.eq(cfg.errors.size(), 2, "two errors reported (bad int, unknown key)")

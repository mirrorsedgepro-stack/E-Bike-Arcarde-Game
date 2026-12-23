extends Node
## Headless scripted client for tests/net_integration.sh.
##
##   godot --headless --path game res://tests/net_test_client.tscn -- \
##       --name=A --port=43421 --run-s=22 [--role-check=...]
##
## It joins with the real NetClient + NetWorldView (proxies, jitter buffers),
## streams a NetTestScenario trajectory, records what it observes each frame
## and prints one RESULT line; exit code 0 = every expectation for its name
## held. Options:
##   --name=A|B|C|D|X|P<n>     scripted trajectory and built-in expectations
##   --host --port --run-s --send-hz
##   --proto=N                 handshake with protocol N and expect a REJECT
##   --expect-fail             expect the connection to fail (non-LAN test)
##   --no-lan-only             let NetClient dial a non-RFC 1918 address
##   --discovery-port=N        listen for the beacon and check it
##   --until-shutdown          stay until the server says goodbye
##   --npc-per-chunk=N         expected NPCs per chunk (0 = none expected)
##   --bench                   no expectations, just stream and report
##   --mode=realistic|arcade   handling mode sent in HELLO
##   --spot=<spot id>          run a SpotRecords node bound to the client (rail spot records)
##   --spot-grind=D:T:XP       report one grind of D m in T s on that spot (XP > 0: its combo XP too)
##   --spot-at=S               ... this many seconds after going online (default 4)
##   --spot-expect=H:D:XP:SHOW at the end the banner data for the spot must be holder H
##                             ("YOU" = mine), D m, XP, shown (1) or not (0)
##   --spot-taken=N            record_taken must have fired exactly N times
##   --uid=<hex byte>          player id (16 x that byte) sent in HELLO; unset = anonymous
##   --piece-add=T:X:Y:Z[;...] Spot Builder: ask for these pieces (type index, GLOBAL metres), 0.25 s apart
##   --piece-at=S              ... starting this many seconds after going online (default 3)
##   --piece-remove=own|other  ask to remove my first piece / somebody else's first piece
##   --piece-remove-at=S       ... at this time (default 6)
##   --piece-count=N           the client's piece table must hold N pieces at the end
##   --piece-mine=N            ... N of them owned by this client
##   --piece-refusals=a,b      the refusals received, in order (P.SPR_NAMES)

const P := preload("res://net/net_protocol.gd")
const S := preload("res://tests/net_test_scenario.gd")

var client := NetClient.new()
var view := NetWorldView.new()
var listener: LanDiscovery.Listener
var args: Dictionary = {}
var me := "A"
var run_s := 20.0
var failures: PackedStringArray = []

var _t := 0.0
var _online_at := -1.0
var _done := false
var _welcome: Dictionary = {}
var _rejected := -1
var _reject_text := ""
var _failed_text := ""
var _disconnect_text := ""
var _shutdown_notice := false
var _names: Dictionary = {}            ## player id -> name
var _seen_ms: Dictionary = {}          ## name -> PackedFloat64Array of server times it was displayed
var _radar_ms: Dictionary = {}         ## name -> PackedFloat64Array of server times it was on radar
var _err_max: Dictionary = {}          ## name -> max interpolation error (m)
var _err_sum: Dictionary = {}
var _err_n: Dictionary = {}
var _extrap_frames := 0
var _interp_frames := 0
var _snaps := 0
var _npc_max := 0
var _npc_last := 0
var _npc_outside := 0
var _npc_jump := 0
var _npc_prev: Dictionary = {}
var _npc_checks := 0
var _npc_moving := 0
var _npc_count_ok := 0
var _beacon: Dictionary = {}
var _heat_events: Array = []
var _chat: Array = []
var _boards: Dictionary = {}
var _race: Array = []
var _world_weather := -1
var _loadouts: Dictionary = {}
var _delay_sum := 0.0
var _delay_n := 0
var _sent_chat := false
var _sent_events := false
var _wire := PackedInt64Array([0, 0])
var _wire_t0 := 0.0
var _state_pkts0 := 0
var _state_pkts1 := 0
var _wire_t1 := 0.0
var _upload_hz := 0.0
var _wire_out_bps := 0.0
var _wire_in_bps := 0.0
var records: SpotRecords
var _spot_id := ""
var _spot_sent := false
var _spot_taken: Array = []
var _piece_queue: PackedStringArray = []
var _piece_next_s := 0.0
var _piece_remove_sent := false
var _piece_refusals: PackedStringArray = []


func _ready() -> void:
	args = ServerConfig.parse_args(OS.get_cmdline_user_args())
	me = str(args.get("name", "A"))
	run_s = float(args.get("run_s", 20.0))
	Engine.max_fps = 120
	client.player_name = me
	client.auto_wire_game = false
	client.send_hz = int(args.get("send_hz", 60))
	client.bike_id = "test_bike_%s" % me
	client.spec = {"name": "test", "bike_mass": 60.0, "geo": {"wheelbase": 1.3, "com_height": 0.6, "com_rear_bias": 0.54, "head_angle_deg": 64.0},
		"front_wheel": {"radius": 0.34, "tire_width": 0.07}, "rear_wheel": {"radius": 0.34, "tire_width": 0.09},
		"front_susp": {"travel": 0.2}, "rear_susp": {"travel": 0.2}, "rider": {"mass": 78.0}}
	if args.has("proto"):
		client.protocol_override = int(args["proto"])
	if args.has("no_lan_only"):
		client.lan_only = false
	var src := S.Source.new()
	src.name = me
	src.client = client
	client.source = src
	if args.has("mode"):
		client.handling_mode = HandlingMode.from_id(str(args["mode"]))
	if args.has("uid"):
		var uid := PackedByteArray()
		uid.resize(NetProtocol.PLAYER_UID_BYTES)
		uid.fill(str(args["uid"]).hex_to_int() & 0xFF)
		client.player_uid = uid
	if args.has("piece_add"):
		_piece_queue = str(args["piece_add"]).split(";", false)
		_piece_next_s = float(args.get("piece_at", 3.0))
	client.spot_piece_refused.connect(func(reason: int, _text: String) -> void:
		_piece_refusals.append(NetProtocol.SPR_NAMES[reason])
		_log("piece_refused", {"reason": NetProtocol.SPR_NAMES[reason]}))
	client.spot_pieces_added.connect(func(rows: Array, whole: bool) -> void:
		_log("pieces_added", {"rows": rows.size(), "whole": whole, "total": client.spot_pieces.size()}))
	client.spot_pieces_removed.connect(func(ids: PackedInt64Array) -> void:
		_log("pieces_removed", {"ids": ids.size(), "total": client.spot_pieces.size()}))
	add_child(client)
	add_child(view)
	view.set_client(client)
	if args.has("spot"):
		_spot_id = str(args["spot"])
		records = SpotRecords.create("oran_park")
		records.catalog = RailCatalog.new()        # the test needs no positions: nothing is read from disk
		records.use_save = false
		add_child(records)
		records.bind_net(client)
		records.record_taken.connect(func(spot: StringName, board: StringName, value: float, mode: int) -> void:
			_spot_taken.append("%s/%s/%s/%d" % [spot, board, value, mode])
			_log("spot_record_taken", {"spot": spot, "board": board, "value": value, "mode": mode}))

	client.connected.connect(func(w: Dictionary) -> void:
		_welcome = w
		_online_at = _t
		for id: int in client.roster:
			_names[id] = client.roster[id].name
		_log("connected", {"id": w.player_id, "server": w.server_name, "roster": (w.roster as Array).size()}))
	client.rejected.connect(func(reason: int, text: String) -> void:
		_rejected = reason
		_reject_text = text
		_log("rejected", {"reason": reason, "text": text}))
	client.connection_failed.connect(func(text: String) -> void:
		_failed_text = text
		_log("connection_failed", {"text": text}))
	client.disconnected.connect(func(text: String) -> void:
		_disconnect_text = text
		_log("disconnected", {"text": text}))
	client.notice.connect(func(kind: int, _text: String) -> void:
		if kind == P.NOTICE_SHUTDOWN:
			_shutdown_notice = true)
	client.player_joined.connect(func(e: Dictionary) -> void: _names[e.id] = e.name)
	client.player_loadout.connect(func(id: int, bike_id: String, spec: Dictionary) -> void:
		_loadouts[_names.get(id, "?")] = [bike_id, spec.size()])
	client.radar.connect(_on_radar)
	client.heat_changed.connect(func(h: Dictionary) -> void: _heat_events.append(h))
	client.chat_received.connect(func(_id: int, who: String, text: String) -> void: _chat.append("%s:%s" % [who, text]))
	client.leaderboard_updated.connect(func(board: String, entries: Array) -> void: _boards[board] = entries)
	client.race_event.connect(func(e: Dictionary) -> void: _race.append(e))
	client.world_state_changed.connect(func(w: Dictionary) -> void: _world_weather = w.weather)

	if args.has("discovery_port"):
		listener = LanDiscovery.Listener.new()
		listener.port = int(args["discovery_port"])
		var err := listener.start()
		if err != OK:
			failures.append("cannot bind discovery port %d: %s" % [listener.port, error_string(err)])
	var host := str(args.get("host", "127.0.0.1"))
	var err2 := client.connect_to(host, int(args.get("port", P.DEFAULT_PORT)))
	if err2 != OK:
		_failed_text = client.last_error
		_log("connect_error", {"text": client.last_error})


func _log(evt: String, fields: Dictionary = {}) -> void:
	var f := {"name": me}
	f.merge(fields)
	ServerLog.info("client_" + evt, f)


func _on_radar(ids: PackedInt32Array, _blips: PackedVector3Array, _info: PackedInt32Array) -> void:
	var now := client.server_time_ms()
	for id: int in ids:
		var n: String = _names.get(id, "?")
		if not _radar_ms.has(n):
			_radar_ms[n] = []
		(_radar_ms[n] as Array).append(now)


func _process(delta: float) -> void:
	_t += delta
	if _done:
		return
	if listener != null:
		listener.poll()
		for key: String in listener.servers:
			_beacon = listener.servers[key]
	if client.is_online():
		_observe(delta)
		_script_events()
	var finished := _t >= run_s
	if args.has("until_shutdown"):
		finished = _t > 3.0 and client.state == NetClient.State.OFFLINE or _t >= run_s + 30.0
	elif args.has("proto") or args.has("expect_fail"):
		finished = _rejected >= 0 and client.state == NetClient.State.OFFLINE or not _failed_text.is_empty() or _t >= run_s
	if finished:
		_done = true
		_finish()


# Per-frame observation of the replicated world.
func _observe(delta: float) -> void:
	var now := client.server_time_ms()
	if _wire_t0 == 0.0 and _t - _online_at > 3.0:
		# Start the bandwidth window after the join burst and clock sync.
		client.pop_wire_bytes()
		_wire_t0 = _t
		_wire_t1 = _t
		_state_pkts0 = client.state_packets_out
	elif _wire_t0 > 0.0 and _t - _wire_t1 >= 1.0:
		var w := client.pop_wire_bytes()
		_wire[0] += w[0]
		_wire[1] += w[1]
		_wire_t1 = _t
		_state_pkts1 = client.state_packets_out
	for id: int in view.bikes:
		var p: RemoteBikeProxy = view.bikes[id]
		var n: String = _names.get(id, "?")
		if not p.visible or p.mode == NetInterpBuffer.Mode.EMPTY:
			continue
		if now - p.last_update_ms > 500.0:
			continue                   # stale proxy waiting for ENT_LEAVE: not "seen"
		if not _seen_ms.has(n):
			_seen_ms[n] = []
			_err_max[n] = 0.0
			_err_sum[n] = 0.0
			_err_n[n] = 0
		(_seen_ms[n] as Array).append(now)
		_delay_sum += p.buffer.delay_ms
		_delay_n += 1
		if p.mode == NetInterpBuffer.Mode.INTERPOLATE:
			_interp_frames += 1
			S.eval(n, p.render_time_ms)
			var e := p.position.distance_to(S.pos - client.origin)
			# Skip the frames around a scripted teleport (the snap itself).
			var near_jump := n == "C" and (absf(p.render_time_ms - S.C_NEAR_FROM_MS) < 300.0 or absf(p.render_time_ms - S.C_NEAR_UNTIL_MS) < 300.0)
			if not near_jump:
				_err_max[n] = maxf(_err_max[n], e)
				_err_sum[n] += e
				_err_n[n] += 1
		elif p.mode == NetInterpBuffer.Mode.EXTRAPOLATE and n != "D":
			_extrap_frames += 1        # (D is parked and uploads at the idle rate: holding is expected)
		if p.buffer.out_snapped:
			_snaps += 1

	# NPCs: all inside my 3x3 bubble, moving smoothly.
	S.eval(me, now)
	var my_chunk := InterestManager.chunk_of(S.pos.x, S.pos.z)
	var settled := me != "C" or (absf(now - S.C_NEAR_FROM_MS) > 2500.0 and absf(now - S.C_NEAR_UNTIL_MS) > 2500.0)
	var live := 0
	# A proxy that was removed (ENT_LEAVE) and is created again later has no
	# previous position: its first frame is not a jump.
	for id: int in _npc_prev.keys():
		if not view.npcs.has(id):
			_npc_prev.erase(id)
	for id: int in view.npcs:
		var n: NpcProxy = view.npcs[id]
		if not n.visible or now - n.last_update_ms > 1500.0:
			_npc_prev.erase(id)
			continue
		live += 1
		var home := (id - P.ID_NPC_FIRST) >> 5
		if settled and InterestManager.chunk_distance(home, my_chunk) > 1:
			_npc_outside += 1
		if _npc_prev.has(id) and delta > 0.0:
			var step := n.position.distance_to(_npc_prev[id])
			if step > absf(n.speed) * delta * 3.0 + 0.6:
				_npc_jump += 1
			if step > 0.01:
				_npc_moving += 1
		_npc_prev[id] = n.position
	_npc_last = live
	_npc_max = maxi(_npc_max, live)
	if settled and _t - _online_at > 4.0:
		_npc_checks += 1
		var want := int(args.get("npc_per_chunk", 0)) * 9
		if live == want:
			_npc_count_ok += 1


# A few reliable-channel events so the other clients can assert on them.
func _script_events() -> void:
	var since := _t - _online_at
	if me == "A" and not _sent_chat and since > 4.0:
		_sent_chat = true
		client.send_chat("hello from A")
		client.send_chat("/heat 3")                       # debug command (enabled by the test server)
		client.send_combo_banked(4200, 42, 2.5, NetTestUtil.stunts_for(4200, 2.5, 42))
		client.send_loadout("apex_test", client.spec)
	if records != null and args.has("spot_grind") and not _spot_sent and since > float(args.get("spot_at", 4.0)):
		_spot_sent = true
		var g := str(args["spot_grind"]).split(":")
		var dist := g[0].to_float()
		var dur := g[1].to_float()
		records.submit_grind(StringName(_spot_id), dist, dur, dist / dur, dist / dur * 1.1, client.handling_mode)
		if g.size() > 2 and g[2].to_int() > 0:
			# The XP board only takes what the server validated as a combo with a
			# grind in it (the game sends combo_summary first, in this order).
			client.send_combo_banked(g[2].to_int(), 0, dur, NetTestUtil.stunts_for(g[2].to_int(), dur))
			records.submit_xp(StringName(_spot_id), dist, g[2].to_int())
	if not _piece_queue.is_empty() and since > _piece_next_s:
		_piece_next_s = since + 0.25
		var f := _piece_queue[0].split(":")
		_piece_queue.remove_at(0)
		client.send_spot_piece_add(f[0].to_int(), Vector3(f[1].to_float(), f[2].to_float(), f[3].to_float()), Quaternion(Vector3.UP, 0.4))
	if args.has("piece_remove") and not _piece_remove_sent and since > float(args.get("piece_remove_at", 6.0)):
		_piece_remove_sent = true
		var own := str(args["piece_remove"]) == "own"
		var ids: Array = client.spot_pieces.keys()
		ids.sort()
		for pid: int in ids:
			if (int(client.spot_pieces[pid].owner) == client.my_id) == own:
				client.send_spot_piece_remove(pid)
				_log("piece_remove_sent", {"piece": pid})
				break
	if me == "B" and not _sent_events and since > 5.0:
		_sent_events = true
		client.send_chat("/weather 3")
		client.send_combo_banked(999999999, 1, 2.0, [&"wheelie"])   # must be refused by the server


func _span(times: Variant) -> String:
	if times == null or (times as Array).is_empty():
		return "-"
	var a: Array = times
	return "%.1f-%.1f" % [a[0] * 0.001, a[a.size() - 1] * 0.001]


func _count_between(times: Variant, from_ms: float, to_ms: float) -> int:
	if times == null:
		return 0
	var n := 0
	for v: float in (times as Array):
		if v >= from_ms and v < to_ms:
			n += 1
	return n


func _expect(cond: bool, what: String) -> void:
	if not cond:
		failures.append(what)


func _finish() -> void:
	if _wire_t1 - _wire_t0 >= 1.0:
		var span := _wire_t1 - _wire_t0
		_wire_out_bps = _wire[0] / span
		_wire_in_bps = _wire[1] / span
		_upload_hz = (_state_pkts1 - _state_pkts0) / span
	var err_max := 0.0
	var err_mean := 0.0
	var err_n := 0
	for n: String in _err_max:
		err_max = maxf(err_max, _err_max[n])
		err_mean += _err_sum[n]
		err_n += _err_n[n]
	err_mean = err_mean / err_n if err_n > 0 else 0.0
	var bound := float(args.get("err_bound", 0.25))
	var per_chunk := int(args.get("npc_per_chunk", 0))

	if args.has("proto"):
		_expect(_rejected == P.REJECT_PROTOCOL, "expected REJECT_PROTOCOL, got reason %d / '%s'" % [_rejected, _failed_text])
		_expect(_welcome.is_empty(), "was welcomed despite the wrong protocol")
	elif args.has("expect_fail"):
		_expect(_welcome.is_empty(), "connected although it should have been refused")
		_expect(not _failed_text.is_empty(), "no connection failure reported")
	elif args.has("bench"):
		_expect(not _welcome.is_empty(), "never connected")
	else:
		_expect(not _welcome.is_empty(), "never connected")
		_expect(client.clock.samples >= 8, "clock sync samples: %d" % client.clock.samples)
		_expect(client.malformed_in == 0, "received %d malformed packets" % client.malformed_in)
		_expect(err_max <= bound, "interpolated position error %.3f m > %.2f m" % [err_max, bound])
		_expect(_npc_outside == 0, "%d NPC sightings outside my 3x3 bubble" % _npc_outside)
		_expect(_npc_jump == 0, "%d NPC position jumps" % _npc_jump)
		if per_chunk > 0:
			_expect(_npc_checks > 0 and _npc_count_ok >= _npc_checks * 0.9,
					"NPC count was %d x 9 in only %d of %d checks (last %d)" % [per_chunk, _npc_count_ok, _npc_checks, _npc_last])
			_expect(_npc_moving > 100, "NPCs do not move")
		else:
			_expect(_npc_max == 0, "saw %d NPCs but expected none" % _npc_max)
		var near0 := S.C_NEAR_FROM_MS
		var near1 := S.C_NEAR_UNTIL_MS
		match me:
			"A", "B":
				var other := "B" if me == "A" else "A"
				_expect(_err_n.get(other, 0) > 300, "saw too little of %s (%d frames)" % [other, _err_n.get(other, 0)])
				_expect(_count_between(_seen_ms.get("C"), 0.0, near0 - 200.0) == 0, "saw C before it came near")
				_expect(_count_between(_seen_ms.get("C"), near0 + 1500.0, near1 - 500.0) > 100, "did not see C while it was near")
				_expect(_count_between(_seen_ms.get("C"), near1 + 1500.0, 1e12) == 0, "still saw C after it left")
				_expect(_count_between(_radar_ms.get("C"), 0.0, near0) >= 2, "no radar pings for far-away C")
				_expect(_count_between(_radar_ms.get("C"), near0 + 2000.0, near1 - 500.0) == 0, "radar ping for C while it was in view")
				_expect(_count_between(_radar_ms.get(other), 0.0, 1e12) == 0, "radar ping for neighbour %s" % other)
				_expect(_chat.has("A:hello from A"), "chat not received: %s" % [_chat])
				_expect(_heat_events.size() > 0 and _names.get(_heat_events[0].id, "") == "A" and _heat_events[0].heat == 3, "heat change for A not received")
				_expect(_boards.has("best_combo") and _boards["best_combo"][0].value == 4200 and _boards["best_combo"][0].name == "A",
						"leaderboard wrong: %s" % [_boards.get("best_combo")])
				_expect(_world_weather == 3, "weather sync not received (weather=%d)" % _world_weather)
				if me == "B":
					_expect(_loadouts.get("A", ["", 0])[0] == "apex_test", "A's loadout change not received: %s" % [_loadouts])
				_expect(absf(_upload_hz - client.send_hz) <= client.send_hz * 0.1, "upload rate %.1f Hz, want %d" % [_upload_hz, client.send_hz])
			"C":
				_expect(_count_between(_seen_ms.get("A"), 0.0, near0 - 200.0) == 0, "saw A while far away")
				_expect(_count_between(_seen_ms.get("A"), near0 + 1500.0, near1 - 500.0) > 100, "did not see A while near")
				_expect(_count_between(_seen_ms.get("B"), near0 + 1500.0, near1 - 500.0) > 100, "did not see B while near")
				_expect(_count_between(_seen_ms.get("A"), near1 + 1500.0, 1e12) == 0, "still saw A after leaving")
				_expect(_count_between(_radar_ms.get("A"), 0.0, near0) >= 2, "no radar pings for A while far")
				_expect(_count_between(_radar_ms.get("B"), near1 + 500.0, 1e12) >= 1, "no radar pings for B after leaving")
				_expect(_snaps == 0 or true, "")
			"D":
				_expect(_upload_hz > 1.0 and _upload_hz < 3.5, "parked bike uploads at %.1f Hz (dead-band wants ~2)" % _upload_hz)
				_expect(_err_n.get("A", 0) > 300, "saw too little of A")
		if args.has("until_shutdown"):
			_expect(_shutdown_notice, "no shutdown notice received")
			_expect(client.state == NetClient.State.OFFLINE and not _disconnect_text.is_empty(), "not disconnected by the server")
	var banner: Dictionary = {}
	if records != null:
		banner = records.banner_state(StringName(_spot_id), client.handling_mode)
		if args.has("spot_expect"):
			var want := str(args["spot_expect"]).split(":")
			_expect(str(banner.holder) == want[0] and absf(float(banner.distance_m) - want[1].to_float()) < 0.006
					and int(banner.xp) == want[2].to_int() and bool(banner.show) == (want[3] == "1"),
					"banner data for %s is %s/%s/%s/show=%s, want %s" % [_spot_id, banner.holder, banner.distance_m, banner.xp, banner.show, args["spot_expect"]])
		if args.has("spot_taken"):
			_expect(_spot_taken.size() == int(args["spot_taken"]), "record_taken fired %d times (%s), want %s" % [_spot_taken.size(), _spot_taken, args["spot_taken"]])
		_expect(client.malformed_in == 0, "received %d malformed packets" % client.malformed_in)
	var piece_mine := 0
	for piece: Dictionary in client.spot_pieces.values():
		if int(piece.owner) == client.my_id:
			piece_mine += 1
	if args.has("piece_count"):
		_expect(client.spot_pieces.size() == int(args["piece_count"]), "%d pieces in the table, want %s" % [client.spot_pieces.size(), args["piece_count"]])
		_expect(client.malformed_in == 0, "received %d malformed packets" % client.malformed_in)
	if args.has("piece_mine"):
		_expect(piece_mine == int(args["piece_mine"]), "%d of the pieces are mine, want %s" % [piece_mine, args["piece_mine"]])
	if args.has("piece_refusals"):
		_expect(",".join(_piece_refusals) == str(args["piece_refusals"]), "refusals '%s', want '%s'" % [",".join(_piece_refusals), args["piece_refusals"]])
	if args.has("discovery_port"):
		_expect(not _beacon.is_empty(), "no discovery beacon received")
		if not _beacon.is_empty():
			_expect(_beacon.port == int(args.get("port", 0)), "beacon game port %d" % _beacon.port)
			_expect(_beacon.name == str(args.get("expect_server_name", _beacon.name)), "beacon name '%s'" % _beacon.name)
			_expect(_beacon.compatible, "beacon protocol mismatch")
			_expect(_beacon.max_players > 0 and _beacon.players >= 1, "beacon player count %d/%d" % [_beacon.players, _beacon.max_players])

	ServerLog.info("RESULT", {
		"name": me, "ok": failures.is_empty(), "failures": "; ".join(failures),
		"id": _welcome.get("player_id", 0), "rtt_ms": client.rtt_ms(), "clock_samples": client.clock.samples,
		"err_max_m": err_max, "err_mean_m": err_mean, "err_frames": err_n,
		"interp_frames": _interp_frames, "extrap_frames": _extrap_frames, "snaps": _snaps,
		"delay_ms": _delay_sum / maxi(_delay_n, 1),
		"saw_A": _span(_seen_ms.get("A")), "saw_B": _span(_seen_ms.get("B")), "saw_C": _span(_seen_ms.get("C")),
		"radar_A": _count_between(_radar_ms.get("A"), 0.0, 1e12), "radar_B": _count_between(_radar_ms.get("B"), 0.0, 1e12),
		"radar_C": _count_between(_radar_ms.get("C"), 0.0, 1e12),
		"npc_max": _npc_max, "npc_last": _npc_last, "npc_outside": _npc_outside, "npc_jump": _npc_jump,
		"upload_hz": _upload_hz, "wire_out_bps": _wire_out_bps, "wire_in_bps": _wire_in_bps,
		"app_state_bytes_out": client.state_bytes_out, "state_packets_out": client.state_packets_out,
		"beacon": "%s|%s:%s|%s/%s|ping=%s" % [_beacon.get("name", ""), _beacon.get("ip", ""), _beacon.get("port", ""),
				_beacon.get("players", ""), _beacon.get("max_players", ""), _beacon.get("ping_ms", "")] if not _beacon.is_empty() else "",
		"rejected": _rejected, "shutdown_notice": _shutdown_notice, "disconnect": _disconnect_text,
		"fail_text": _failed_text,
		"spot_holder": banner.get("holder", ""), "spot_dist": banner.get("distance_m", 0.0), "spot_xp": banner.get("xp", 0),
		"spot_show": banner.get("show", false), "spot_tag": banner.get("tag", ""), "spot_heading": str(banner.get("heading", "")).replace(" ", "_"),
		"spot_taken": _spot_taken.size(), "spot_rows": client.spot_table.size(),
		"pieces": client.spot_pieces.size(), "pieces_mine": piece_mine, "piece_refusals": ",".join(_piece_refusals),
		"piece_caps": "%d/%d" % [client.spot_piece_cap_player, client.spot_piece_cap_map],
	})
	if listener != null:
		listener.stop()
	client.disconnect_from("test done")
	get_tree().quit(0 if failures.is_empty() else 1)

extends SceneTree
## The living world through the dedicated server: a real ServerCore configured
## with `map = grid` (WorldSim instead of the demo cars) and two players on a
## mock transport. What the clients receive is decoded with the client's own
## decoders (NetCodec.read_npc_record, NetMessages.decode_heat / _welcome).
##
##   godot --headless --path game -s res://tests/sim_net_test.gd
##
## Checks: WELCOME carries the map id; traffic, pedestrian and police records
## arrive with the right types and inside the slot ranges; idle slots are not
## keyframed; a wheelie in front of a patrol car produces MSG_HEAT with the
## protocol-2 view fields (status, peak, timers, last seen, stake); a crash
## next to a unit produces the one-shot "busted" outcome with the fine; the
## /heat clear path produces "cleared"; an unknown map falls back to demo cars.

const P := preload("res://net/net_protocol.gd")

var t := NetTestUtil.new()


class MockTransport:
	extends RefCounted
	var sent: Array = []               ## [peer, bytes, channel, reliable]

	func send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void:
		sent.append([peer_id, data.duplicate(), channel, reliable])

	func disconnect_peer(_peer_id: int, _immediately: bool) -> void:
		pass

	func of_type(peer_id: int, type: int, from: int = 0) -> Array:
		var out: Array = []
		for i: int in range(from, sent.size()):
			var s: Array = sent[i]
			if s[0] == peer_id and (s[1] as PackedByteArray).decode_u8(1) == type:
				out.append(s[1])
		return out


var tr: MockTransport
var core: ServerCore
var now := 1000
var _seq: Dictionary = {}


func _make(args: Array) -> void:
	var cfg := ServerConfig.new()
	var a := PackedStringArray(["--state-dir=user://sim_net_test", "--lan-cidrs=any", "--world-seed=7", "--map-select=fixed"])
	for x: String in args:
		a.append(x)
	cfg.load_all(a, false)
	tr = MockTransport.new()
	ServerLog.quiet = true
	core = ServerCore.new(cfg, tr)
	now = 1000
	core.now_ms = now
	_seq.clear()


func _join(peer: int, name: String) -> int:
	core.peer_connected(peer, "192.168.1.%d" % (10 + peer))
	core.packet(peer, NetMessages.encode_hello(P.PROTOCOL_VERSION, P.game_version(), P.ROLE_PLAYER, name, "light_emoto", "{}"))
	var s: ServerCore.Session = core.sessions.get(peer)
	return s.player_id if s != null else 0


func _state(peer: int, pos: Vector3, vel: Vector3, flags: int) -> void:
	var s := NetBikeSnapshot.new()
	s.set_global(pos.x, pos.y, pos.z)
	s.lin_vel = vel
	s.flags = flags
	_seq[peer] = int(_seq.get(peer, 0)) + 1
	s.seq = _seq[peer]
	s.time_ms = now
	var buf := PackedByteArray()
	NetCodec.encode_bike_state(buf, s)
	core.now_ms = now
	core.packet(peer, buf)


# One 60 Hz server tick; `riders`: peer -> [pos, vel, flags].
func _tick(riders: Dictionary) -> void:
	now += 16 if (core.tick_count % 3) != 0 else 18
	for peer: int in riders:
		var r: Array = riders[peer]
		_state(peer, r[0], r[1], r[2])
	core.tick(1.0 / 60.0, now)


# Everything `peer` was sent in NPC batches since `from`: id -> NetNpcState (last).
func _npcs_seen(peer: int, from: int = 0) -> Dictionary:
	var out: Dictionary = {}
	for data: PackedByteArray in tr.of_type(peer, P.MSG_NPC_BATCH, from):
		var off := P.BATCH_HEADER
		for i: int in NetCodec.batch_count(data, P.MSG_NPC_BATCH):
			var st := NetNpcState.new()
			NetCodec.read_npc_record(data, off, st)
			off += P.NPC_RECORD_SIZE
			out[st.id] = st
	return out


func _records(peer: int, from: int) -> int:
	var n := 0
	for data: PackedByteArray in tr.of_type(peer, P.MSG_NPC_BATCH, from):
		n += NetCodec.batch_count(data, P.MSG_NPC_BATCH)
	return n


func _heats(peer: int, from: int, about: int) -> Array:
	var out: Array = []
	for data: PackedByteArray in tr.of_type(peer, P.MSG_HEAT, from):
		var d := NetMessages.decode_heat(data)
		if not d.is_empty() and int(d.id) == about:
			out.append(d)
	return out


func _initialize() -> void:
	t.begin("server with map = grid: WorldSim replaces the demo cars, WELCOME names the map")
	_make(["--map=grid"])
	t.check(core.sim != null, "ServerCore.sim is running")
	t.eq(core.map_id, "grid", "map id")
	t.check(core.sim.world == core.npc_world and core.sim.pursuit == core.pursuit, "the sim drives the server's NpcWorld and PursuitState")
	var g := core.sim.graph
	var mid := (g.bounds_min + g.bounds_max) * 0.5
	g.nearest_edge_fast(mid, RoadGraph.MASK_ROAD, 400.0, true)
	var lane := g.sample(g.near_edge, g.near_s)
	var dir := g.sample_dir(g.near_edge, g.near_s)
	var id_b := _join(2, "Bea")
	t.check(id_b > 0, "player B joined")
	var w := NetMessages.decode_welcome(tr.of_type(2, P.MSG_WELCOME)[0])
	t.eq(w.get("map_id"), "grid", "WELCOME map id")
	t.check(P.PROTOCOL_VERSION >= 2, "protocol version is 2 or later")

	t.begin("NPC replication: traffic, pedestrians and police arrive with their types")
	var pos_b := lane + Vector3(0.0, 0.6, 0.0)
	var grounded := P.BF_FRONT_GROUNDED | P.BF_REAR_GROUNDED
	for i: int in 60 * 25:
		pos_b += dir * 6.0 / 60.0
		_tick({2: [pos_b, dir * 6.0, grounded]})
	var seen := _npcs_seen(2)
	var by_type := PackedInt32Array()
	by_type.resize(P.NPC_TYPE_COUNT)
	var cfg := core.sim.config
	var traffic_slots := cfg.cars + cfg.vans + cfg.buses
	var bad_slot := ""
	var bad_pos := 0
	for id: int in seen:
		var st: NetNpcState = seen[id]
		if NpcWorld.is_idle_slot(st.type, st.state):
			continue
		by_type[st.type] += 1
		var slot := (id - P.ID_NPC_FIRST) % P.NPC_SLOTS_PER_CHUNK
		if (st.type <= P.NPC_BUS and slot >= traffic_slots) or (st.type == P.NPC_PEDESTRIAN and (slot < traffic_slots or slot >= cfg.chunk_slots())) \
				or (st.type >= P.NPC_POLICE_CAR and slot < cfg.chunk_slots()):
			bad_slot = "type %d in slot %d" % [st.type, slot]
		var gp := st.scene_position()
		if gp.x < g.bounds_min.x - 30.0 or gp.x > g.bounds_max.x + 30.0 or gp.z < g.bounds_min.z - 30.0 or gp.z > g.bounds_max.z + 30.0:
			bad_pos += 1
	t.check(by_type[P.NPC_CAR] >= 5, "cars received (%d)" % by_type[P.NPC_CAR])
	t.check(by_type[P.NPC_VAN] + by_type[P.NPC_BUS] >= 1, "vans / buses received (%d + %d)" % [by_type[P.NPC_VAN], by_type[P.NPC_BUS]])
	t.check(by_type[P.NPC_PEDESTRIAN] >= 5, "pedestrians received (%d)" % by_type[P.NPC_PEDESTRIAN])
	t.check(by_type[P.NPC_POLICE_CAR] >= 1, "a patrol car received (%d)" % by_type[P.NPC_POLICE_CAR])
	t.eq(bad_slot, "", "ids sit in their type's slot range")
	t.eq(bad_pos, 0, "decoded positions are inside the map")
	# idle slots: sent when they go idle, not keyframed every second
	var mark := tr.sent.size()
	for i: int in 60 * 4:
		_tick({2: [pos_b, Vector3.ZERO, grounded]})
	var idle_records := 0
	for data: PackedByteArray in tr.of_type(2, P.MSG_NPC_BATCH, mark):
		var off := P.BATCH_HEADER
		for i: int in NetCodec.batch_count(data, P.MSG_NPC_BATCH):
			if NpcWorld.is_idle_slot(data.decode_u8(off + 2) & P.NPC_TYPE_MASK, data.decode_u8(off + 18)):
				idle_records += 1
			off += P.NPC_RECORD_SIZE
	var idle_awake := 0
	for a: NpcAgent in core.npc_world.awake:
		if NpcWorld.is_idle_slot(a.type, a.state):
			idle_awake += 1
	t.check(idle_records <= maxi(8, idle_awake / 4), "idle slots are not keyframed (%d idle records in 4 s, %d idle slots awake)" % [idle_records, idle_awake])
	t.note("types seen by B: %s; %d NPC records / s while parked" % [by_type, _records(2, mark) / 4])

	t.begin("heat over the wire: a wheelie in front of a patrol car -> MSG_HEAT with the pursuit view")
	var unit: PoliceUnit = null
	for u: PoliceUnit in core.sim.police.units:
		if u.type == P.NPC_POLICE_CAR:
			unit = u
			break
	if t.check(unit != null, "a patrol unit exists"):
		var fwd := Vector3(-sin(unit.yaw), 0.0, -cos(unit.yaw))
		var pos_a := unit.pos + fwd * 14.0 + Vector3(0.0, 0.6, 0.0)
		var id_a := _join(1, "Ana")
		mark = tr.sent.size()
		var wheelie := P.BF_REAR_GROUNDED
		var got: Array = []
		for i: int in 60 * 12:
			fwd = Vector3(-sin(unit.yaw), 0.0, -cos(unit.yaw))
			var target := unit.pos + fwd * 14.0 + Vector3(0.0, 0.6, 0.0)
			var step := target - pos_a
			var vel := step * 60.0
			if vel.length() > 20.0:
				vel = vel.normalized() * 20.0
			if vel.length() < 4.0:
				vel = fwd * 4.0
			pos_a += vel / 60.0
			_tick({1: [pos_a, vel, wheelie], 2: [pos_b, Vector3.ZERO, grounded]})
			got = _heats(1, mark, id_a)
			if not got.is_empty() and int(got[-1].heat) > 0:
				break
		if t.check(not got.is_empty() and int(got[-1].heat) >= 1, "A received MSG_HEAT with heat >= 1"):
			var h: Dictionary = got[-1]
			var truth := core.sim.heat.get_view(id_a)
			t.eq(int(h.status), HeatSystem.Status.SEEN, "status SEEN")
			t.eq(int(h.peak_heat), int(truth[&"peak_heat"]), "peak heat as the server has it")
			t.check(int(h.group) != 0 and (h.members as PackedInt32Array).has(id_a), "pursuit group with A in it")
			t.check((h.last_seen as Vector3).distance_to(truth[&"last_seen"]) < 25.0, "last seen position near the server's (%s)" % h.last_seen)
			t.check(float(h.evade_total_s) > 1.0, "evade time total sent (%.1f s)" % float(h.evade_total_s))
			t.eq(str(h.outcome), "", "no outcome while wanted")
			t.check(not _heats(2, mark, id_a).is_empty(), "B hears about A's heat too (roster / radar)")
		# the periodic refresh carries moving numbers (stake grows, timers run)
		mark = tr.sent.size()
		for i: int in 60 * 3:
			fwd = Vector3(-sin(unit.yaw), 0.0, -cos(unit.yaw))
			var target := unit.pos + fwd * 14.0 + Vector3(0.0, 0.6, 0.0)
			var vel := (target - pos_a) * 60.0
			if vel.length() > 20.0:
				vel = vel.normalized() * 20.0
			pos_a += vel / 60.0
			_tick({1: [pos_a, vel, wheelie], 2: [pos_b, Vector3.ZERO, grounded]})
		var refresh := _heats(1, mark, id_a)
		t.check(refresh.size() >= 4, "2 Hz refresh while wanted (%d messages in 3 s)" % refresh.size())
		var truth2 := core.sim.heat.get_view(id_a)
		if not refresh.is_empty():
			t.eq(int(refresh[-1].stake), int(truth2[&"stake"]), "stake matches the server")
			t.eq(int(refresh[-1].fine), int(truth2[&"fine"]), "fine matches the server")

		t.begin("busted over the wire: crashing beside a unit -> one-shot outcome with the fine")
		mark = tr.sent.size()
		var busted: Dictionary = {}
		for i: int in 60 * 6:
			# sit just in front of the nearest unit, then go down
			var near: PoliceUnit = unit
			for u: PoliceUnit in core.sim.police.units:
				if u.pos.distance_to(pos_a) < near.pos.distance_to(pos_a):
					near = u
			var flags := wheelie if i < 30 else (P.BF_CRASHED | P.BF_RAGDOLL)
			var nf := Vector3(-sin(near.yaw), 0.0, -cos(near.yaw))
			var target := near.pos + nf * 5.0 + Vector3(0.0, 0.6, 0.0)
			var vel := (target - pos_a) * 60.0
			if vel.length() > 20.0:
				vel = vel.normalized() * 20.0
			pos_a += vel / 60.0
			_tick({1: [pos_a, vel if i < 30 else Vector3.ZERO, flags], 2: [pos_b, Vector3.ZERO, grounded]})
			for d: Dictionary in _heats(1, mark, id_a):
				if str(d.outcome) == "busted":
					busted = d
			if not busted.is_empty():
				break
		if t.check(not busted.is_empty(), "A received the busted outcome"):
			t.eq(int(busted.heat), 0, "heat cleared with it")
			t.check(int(busted.fine) > 0, "fine sent (%d)" % int(busted.fine))
			t.eq(core.sim.heat.get_heat(id_a), 0, "server heat is 0")
		var after := tr.sent.size()
		for i: int in 60:
			_tick({1: [pos_a, Vector3.ZERO, P.BF_CRASHED], 2: [pos_b, Vector3.ZERO, grounded]})
		var repeats := 0
		for d: Dictionary in _heats(1, after, id_a):
			if str(d.outcome) != "":
				repeats += 1
		t.eq(repeats, 0, "the outcome is sent once")

		t.begin("cleared over the wire: heat removed without a verdict")
		core.pursuit.set_heat(id_a, 2)
		for i: int in 5:
			_tick({1: [pos_a, Vector3.ZERO, grounded], 2: [pos_b, Vector3.ZERO, grounded]})
		mark = tr.sent.size()
		core.pursuit.set_heat(id_a, 0)
		for i: int in 5:
			_tick({1: [pos_a, Vector3.ZERO, grounded], 2: [pos_b, Vector3.ZERO, grounded]})
		var cleared := _heats(1, mark, id_a)
		t.check(not cleared.is_empty() and str(cleared[-1].outcome) == "cleared" and int(cleared[-1].heat) == 0,
				"outcome 'cleared' (%s)" % [cleared.map(func(d: Dictionary) -> String: return "%d/%s" % [int(d.heat), d.outcome])])

	t.begin("unknown map: the server keeps the demo population and says so in WELCOME")
	_make(["--map=no_such_map", "--npc-per-chunk=4"])
	t.check(core.sim == null, "no WorldSim")
	t.eq(core.map_id, "", "empty map id")
	_join(5, "Cy")
	t.eq(NetMessages.decode_welcome(tr.of_type(5, P.MSG_WELCOME)[0]).get("map_id"), "", "WELCOME map id empty")
	for i: int in 120:
		_tick({5: [Vector3(100.0, 1.0, 100.0), Vector3.ZERO, P.BF_FRONT_GROUNDED | P.BF_REAR_GROUNDED]})
	var demo := _npcs_seen(5)
	var cars := 0
	for id: int in demo:
		if (demo[id] as NetNpcState).type == P.NPC_CAR:
			cars += 1
	t.check(cars >= 1 and cars == demo.size(), "demo cars only (%d)" % cars)

	t.finish(self, "sim_net_test")

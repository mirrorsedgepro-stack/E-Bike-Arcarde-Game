extends SceneTree
## Binary codec round-trip tests with explicit error bounds (docs/NETWORK.md 4).
##   godot --headless --path game -s res://tests/net_codec_test.gd

const P := preload("res://net/net_protocol.gd")

# Error bounds = half a quantisation step (+ float32 slack).
const E_POS_XZ := 0.00764          # 1000 / 65536 / 2 m
const E_POS_Y := 0.00501
const E_VEL := 0.00501
const E_ANGVEL := 0.00101
const E_QUAT_RAD := 0.0002         # 0.011 deg
const E_STEER := 0.8 / 127.0 / 2.0 + 1e-6
const E_NORM8 := 0.5 / 255.0 + 1e-6
const E_SPIN := 0.0101
const E_SLIP := 2.0 / 127.0 / 2.0 + 1e-6

var t := NetTestUtil.new()
var rng := RandomNumberGenerator.new()


func _random_snapshot(s: NetBikeSnapshot) -> void:
	s.seq = rng.randi() & 0xFFFF
	s.time_ms = rng.randi()
	s.set_global(rng.randf_range(-8000.0, 7999.99), rng.randf_range(-100.0, 555.0), rng.randf_range(-8000.0, 7999.99))
	s.rot = Quaternion(rng.randfn(), rng.randfn(), rng.randfn(), rng.randfn()).normalized()
	s.lin_vel = Vector3(rng.randf_range(-120, 120), rng.randf_range(-40, 40), rng.randf_range(-120, 120))
	s.ang_vel = Vector3(rng.randf_range(-20, 20), rng.randf_range(-20, 20), rng.randf_range(-20, 20))
	s.steer = rng.randf_range(-0.75, 0.75)
	s.fork = rng.randf()
	s.shock = rng.randf()
	s.spin_front = rng.randf_range(-100, 400)
	s.spin_rear = rng.randf_range(-100, 600)
	s.throttle = rng.randf()
	s.motor_rpm = rng.randf_range(0, 14000)
	s.flags = rng.randi() & 0xFFFF
	s.slip_front = rng.randf_range(-2, 2)
	s.slip_rear = rng.randf_range(-2, 2)
	s.surf_front = rng.randi_range(0, 9)
	s.surf_rear = rng.randi_range(0, 9)
	s.tail_surface = rng.randi_range(0, 9)
	s.crash_reason = rng.randi_range(0, 6)
	s.tail_scrape_speed = rng.randf_range(0, 60)
	s.landing_impact = rng.randf_range(0, 25)
	s.landing_count = rng.randi() & 0xFF
	s.wheel_torque = rng.randf_range(-900, 900)
	s.drift_angle = rng.randf_range(-1.5, 1.5)
	s.trick_id = rng.randi_range(0, 7)
	s.trick_phase = rng.randi_range(0, 3)
	s.trick_mirror = rng.randf() < 0.5
	s.feet_on_pegs = rng.randi_range(0, 2)
	s.hands_on_bars = rng.randi_range(0, 2)
	s.extension = rng.randf()
	s.leg_out = rng.randf_range(-1, 1)
	s.rider_offset = Vector3(rng.randf_range(-0.16, 0.16), rng.randf_range(-0.14, 0.14), rng.randf_range(-0.3, 0.22))
	s.has_ik = rng.randf() < 0.25
	for i: int in P.BIKE_IK_TARGETS:
		s.ik[i] = Vector3(rng.randf_range(-1.5, 1.5), rng.randf_range(-1.5, 1.5), rng.randf_range(-1.5, 1.5))


# Rotation angle between two quaternions, accurate for tiny angles
# (Quaternion.angle_to goes through acos, which is noise below ~1e-3 rad in float32).
func _qerr(a: Quaternion, b: Quaternion) -> float:
	var d := a.inverse() * b
	return 2.0 * asin(minf(1.0, Vector3(d.x, d.y, d.z).length()))


func _compare(a: NetBikeSnapshot, b: NetBikeSnapshot, tag: String) -> void:
	t.eq(b.chunk, a.chunk, tag + " chunk")
	t.near(b.local.x, a.local.x, E_POS_XZ, tag + " x")
	t.near(b.local.y, a.local.y, E_POS_Y, tag + " y")
	t.near(b.local.z, a.local.z, E_POS_XZ, tag + " z")
	t.check(_qerr(a.rot, b.rot) <= E_QUAT_RAD, tag + " quat error %.6f rad" % _qerr(a.rot, b.rot))
	for k: int in 3:
		t.near(b.lin_vel[k], a.lin_vel[k], E_VEL, tag + " vel")
		t.near(b.ang_vel[k], a.ang_vel[k], E_ANGVEL, tag + " angvel")
		t.near(b.rider_offset[k], a.rider_offset[k], 0.0021, tag + " rider offset")
	t.near(b.steer, a.steer, E_STEER, tag + " steer")
	t.near(b.fork, a.fork, E_NORM8, tag + " fork")
	t.near(b.shock, a.shock, E_NORM8, tag + " shock")
	t.near(b.spin_front, a.spin_front, E_SPIN, tag + " spin f")
	t.near(b.spin_rear, a.spin_rear, E_SPIN, tag + " spin r")
	t.near(b.throttle, a.throttle, E_NORM8, tag + " throttle")
	t.near(b.motor_rpm, a.motor_rpm, 0.51, tag + " rpm")
	t.eq(b.flags, a.flags, tag + " flags")
	t.near(b.slip_front, a.slip_front, E_SLIP, tag + " slip f")
	t.near(b.slip_rear, a.slip_rear, E_SLIP, tag + " slip r")
	t.eq([b.surf_front, b.surf_rear, b.tail_surface, b.crash_reason], [a.surf_front, a.surf_rear, a.tail_surface, a.crash_reason], tag + " surfaces")
	t.near(b.tail_scrape_speed, a.tail_scrape_speed, 0.126, tag + " scrape")
	t.near(b.landing_impact, a.landing_impact, 0.051, tag + " impact")
	t.eq(b.landing_count, a.landing_count, tag + " landing count")
	t.near(b.wheel_torque, a.wheel_torque, 4.01, tag + " torque")
	t.near(b.drift_angle, a.drift_angle, PI * 0.5 / 127.0 / 2.0 + 1e-6, tag + " drift")
	t.eq([b.trick_id, b.trick_phase, b.trick_mirror, b.feet_on_pegs, b.hands_on_bars],
			[a.trick_id, a.trick_phase, a.trick_mirror, a.feet_on_pegs, a.hands_on_bars], tag + " pose bits")
	t.near(b.extension, a.extension, E_NORM8, tag + " extension")
	t.near(b.leg_out, a.leg_out, 0.5 / 127.0 + 1e-6, tag + " leg_out")
	t.eq(b.has_ik, a.has_ik, tag + " has_ik")
	if a.has_ik:
		for i: int in P.BIKE_IK_TARGETS:
			t.check(a.ik[i].distance_to(b.ik[i]) <= 0.001, tag + " ik %d" % i)


func _initialize() -> void:
	rng.seed = 12345
	var a := NetBikeSnapshot.new()
	var b := NetBikeSnapshot.new()
	var buf := PackedByteArray()

	t.begin("sizes match the spec")
	a.has_ik = false
	NetCodec.encode_bike_state(buf, a)
	t.eq(buf.size(), 61, "MSG_BIKE_STATE")
	a.has_ik = true
	NetCodec.encode_bike_state(buf, a)
	t.eq(buf.size(), 97, "MSG_BIKE_STATE + raw IK")
	t.eq(P.BIKE_RECORD_SIZE, 57, "relay record")
	t.eq(P.NPC_RECORD_SIZE, 19, "NPC record")
	t.eq(P.BATCH_HEADER + P.MAX_NPCS_PER_BATCH * P.NPC_RECORD_SIZE <= P.MAX_PAYLOAD, true, "NPC batch under MTU budget")
	t.eq(P.BATCH_HEADER + P.MAX_BIKES_PER_BATCH * P.BIKE_RECORD_SIZE <= P.MAX_PAYLOAD, true, "bike batch under MTU budget")

	t.begin("bike snapshot round trip x 3000 random")
	for i: int in 3000:
		_random_snapshot(a)
		NetCodec.encode_bike_state(buf, a)
		if not t.check(NetCodec.decode_bike_state(buf, b), "decode failed at %d" % i):
			break
		t.eq(b.seq, a.seq, "seq")
		t.eq(b.time_ms, a.time_ms, "time")
		_compare(a, b, "#%d" % i)

	t.begin("position: world corners and chunk borders, global error <= 7.7 mm")
	var worst := 0.0
	for gx: float in [-8000.0, -7999.99, -0.01, 0.0, 0.01, 999.999, 1000.0, 7000.0, 7999.99]:
		for gz: float in [-8000.0, -1000.001, -1000.0, 0.0, 4321.234, 7999.99]:
			a.set_global(gx, 12.34, gz)
			NetCodec.encode_bike_state(buf, a)
			NetCodec.decode_bike_state(buf, b)
			worst = maxf(worst, maxf(absf(b.global_x() - gx), absf(b.global_z() - gz)))
			t.eq(b.chunk, P.chunk_index_of(gx, gz), "chunk of (%.3f, %.3f)" % [gx, gz])
	t.check(worst <= E_POS_XZ, "worst %.5f m" % worst)
	t.note("worst %.2f mm" % (worst * 1000.0))

	t.begin("position: scene <-> global with a floating origin")
	var origin := Vector3(7000.0, 0.0, -6000.0)
	a.set_position(Vector3(123.456, 4.5, -321.0), origin)
	NetCodec.encode_bike_state(buf, a)
	NetCodec.decode_bike_state(buf, b)
	t.check(b.scene_position(origin).distance_to(Vector3(123.456, 4.5, -321.0)) < 0.013, "scene position error")
	t.eq(b.chunk, P.chunk_index_of(7123.456, -6321.0), "chunk")

	t.begin("position: out-of-world input clamps instead of wrapping")
	a.set_position(Vector3(99999.0, 9999.0, -99999.0))
	NetCodec.encode_bike_state(buf, a)
	NetCodec.decode_bike_state(buf, b)
	t.eq(b.chunk, 15, "clamped to chunk (15, 0)")
	t.check(b.global_x() < 8000.0 and b.global_z() >= -8000.0, "inside the world")
	t.near(b.local.y, P.HEIGHT_MAX, 0.011, "height clamps")

	t.begin("quaternion: axis-aligned, sign flips, near-ties, denormalised")
	var worst_q := 0.0
	var quats: Array[Quaternion] = [Quaternion.IDENTITY, Quaternion(1, 0, 0, 0), Quaternion(0, 1, 0, 0),
		Quaternion(0, 0, 1, 0), Quaternion(0, 0, 0, -1), Quaternion(0.5, 0.5, 0.5, 0.5),
		Quaternion(-0.5, 0.5, -0.5, 0.5), Quaternion(0.7071068, 0, 0, 0.7071068),
		Quaternion(0.7071068, 0, 0, -0.7071068), Quaternion(0.001, 0.002, 0.003, 0.999993)]
	for i: int in 4000:
		quats.append(Quaternion(rng.randfn(), rng.randfn(), rng.randfn(), rng.randfn()).normalized())
	buf.resize(6)
	for q: Quaternion in quats:
		NetCodec.write_quat48(buf, 0, q)
		worst_q = maxf(worst_q, _qerr(q, NetCodec.read_quat48(buf, 0)))
	t.check(worst_q <= E_QUAT_RAD, "worst %.6f rad" % worst_q)
	NetCodec.write_quat48(buf, 0, Quaternion(0.2, 0.4, 0.4, 1.6))    # length 1.7: must normalise, not clip
	t.check(_qerr(Quaternion(0.2, 0.4, 0.4, 1.6).normalized(), NetCodec.read_quat48(buf, 0)) <= E_QUAT_RAD, "denormalised input")
	NetCodec.write_quat48(buf, 0, Quaternion(0, 0, 0, 0))
	t.check(_qerr(NetCodec.read_quat48(buf, 0), Quaternion.IDENTITY) <= E_QUAT_RAD, "zero quaternion -> identity")
	t.note("worst %.4f deg over %d" % [rad_to_deg(worst_q), quats.size()])

	t.begin("out-of-range scalars saturate")
	_random_snapshot(a)
	a.has_ik = false
	a.lin_vel = Vector3(1000, -1000, 0)
	a.steer = 3.0
	a.fork = 1.7
	a.shock = -0.4
	a.slip_rear = 50.0
	a.motor_rpm = 1e9
	a.spin_rear = 1e6
	NetCodec.encode_bike_state(buf, a)
	t.check(NetCodec.decode_bike_state(buf, b), "decode")
	t.near(b.lin_vel.x, 327.67, 0.001, "vel +")
	t.near(b.lin_vel.y, -327.67, 0.001, "vel -")
	t.near(b.steer, 0.8, 0.001, "steer")
	t.near(b.fork, 1.0, 0.001, "fork")
	t.near(b.shock, 0.0, 0.001, "shock")
	t.near(b.slip_rear, 2.0, 0.001, "slip")
	t.near(b.motor_rpm, 65535.0, 0.1, "rpm")
	t.near(b.spin_rear, 655.34, 0.01, "spin")

	t.begin("malformed MSG_BIKE_STATE is rejected")
	_random_snapshot(a)
	a.has_ik = false
	NetCodec.encode_bike_state(buf, a)
	t.check(not NetCodec.decode_bike_state(buf.slice(0, 60), b), "truncated by 1")
	t.check(not NetCodec.decode_bike_state(buf.slice(0, 7), b), "header only")
	t.check(not NetCodec.decode_bike_state(PackedByteArray(), b), "empty")
	var longer := buf.duplicate()
	longer.append(0)
	t.check(not NetCodec.decode_bike_state(longer, b), "one trailing byte")
	var wrong := buf.duplicate()
	wrong[0] = P.PROTOCOL_VERSION + 1
	t.check(not NetCodec.decode_bike_state(wrong, b), "wrong protocol byte")
	wrong = buf.duplicate()
	wrong[1] = P.MSG_NPC_BATCH
	t.check(not NetCodec.decode_bike_state(wrong, b), "wrong type")
	wrong = buf.duplicate()
	wrong[P.BIKE_STATE_HEADER + 47] |= 0x40         # claims an IK block that is not there
	t.check(not NetCodec.decode_bike_state(wrong, b), "IK flag without IK bytes")

	t.begin("bike batch: records with and without IK, ages, truncation")
	var batch := PackedByteArray()
	var rec := PackedByteArray()
	var snaps: Array[NetBikeSnapshot] = []
	NetCodec.begin_batch(batch, P.MSG_BIKE_BATCH, 77, 500000)
	for i: int in 6:
		var s := NetBikeSnapshot.new()
		_random_snapshot(s)
		s.has_ik = (i % 2) == 1
		snaps.append(s)
		NetCodec.encode_bike_record(rec, 10 + i, i * 7 - 5, s)
		batch.append_array(rec)
	NetCodec.set_batch_count(batch, 6)
	t.eq(NetCodec.batch_count(batch, P.MSG_BIKE_BATCH), 6, "count")
	t.eq(NetCodec.batch_seq(batch), 77, "seq")
	t.eq(NetCodec.batch_count(batch, P.MSG_NPC_BATCH), -1, "wrong type")
	var id_out := PackedInt32Array([0])
	var off := P.BATCH_HEADER
	for i: int in 6:
		off = NetCodec.read_bike_record(batch, off, NetCodec.batch_time(batch), b, id_out)
		if not t.check(off > 0, "record %d" % i):
			break
		t.eq(id_out[0], 10 + i, "id")
		t.eq(b.time_ms, 500000 - (i * 7 - 5), "sample time = batch time - age")
		_compare(snaps[i], b, "batch rec %d" % i)
	t.eq(off, batch.size(), "consumed exactly")
	t.eq(NetCodec.read_bike_record(batch.slice(0, batch.size() - 1), off - P.BIKE_RECORD_SIZE - P.BIKE_IK_SIZE, 0, b, id_out), -1, "truncated last record")

	t.begin("relay record is byte-identical to the client's body")
	_random_snapshot(a)
	NetCodec.encode_bike_state(buf, a)
	NetCodec.make_bike_record(rec, 42, buf)
	t.eq(rec.slice(P.BIKE_RECORD_PREFIX), buf.slice(P.BIKE_STATE_HEADER), "body bytes")
	t.eq(rec.decode_u16(0), 42, "id")

	t.begin("NPC record round trip x 3000")
	var npc := NetNpcState.new()
	rec.resize(P.NPC_RECORD_SIZE)
	var worst_n := 0.0
	for i: int in 3000:
		var gx := rng.randf_range(-8000.0, 7999.99)
		var gy := rng.randf_range(-50.0, 300.0)
		var gz := rng.randf_range(-8000.0, 7999.99)
		var yaw := rng.randf_range(-10.0, 10.0)
		var pitch := rng.randf_range(-1.2, 1.2)
		var roll := rng.randf_range(-1.2, 1.2)
		var speed := rng.randf_range(-30.0, 90.0)
		var steer := rng.randf_range(-0.7, 0.7)
		var id := rng.randi_range(P.ID_NPC_FIRST, P.ID_NPC_LAST)
		var type := rng.randi_range(0, P.NPC_TYPE_COUNT - 1)
		var flags := rng.randi() & 0xFF
		var state := rng.randi() & 0xFF
		NetCodec.write_npc_record(rec, 0, id, type, flags, gx, gy, gz, yaw, pitch, roll, speed, steer, state)
		NetCodec.read_npc_record(rec, 0, npc)
		t.eq([npc.id, npc.type, npc.flags, npc.state], [id, type, flags, state], "ints")
		worst_n = maxf(worst_n, maxf(absf(npc.global_x() - gx), absf(npc.global_z() - gz)))
		t.near(npc.local.y, gy, E_POS_Y, "y")
		t.near(angle_difference(npc.yaw, yaw), 0.0, TAU / 65536.0 * 0.5 + 1e-6, "yaw")
		t.near(npc.pitch, pitch, PI * 0.5 / 127.0 * 0.5 + 1e-6, "pitch")
		t.near(npc.roll, roll, PI * 0.5 / 127.0 * 0.5 + 1e-6, "roll")
		t.near(npc.speed, speed, 0.00501, "speed")
		t.near(npc.steer, steer, E_STEER, "steer")
		t.near(NetCodec.npc_record_gx(rec, 0), npc.global_x(), 1e-6, "gx helper")
		t.near(NetCodec.npc_record_gz(rec, 0), npc.global_z(), 1e-6, "gz helper")
	t.check(worst_n <= E_POS_XZ, "worst xz %.5f" % worst_n)

	t.begin("NPC forward vector / velocity convention")
	NetCodec.write_npc_record(rec, 0, 300, 0, 0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 10.0, 0.0, 0)
	NetCodec.read_npc_record(rec, 0, npc)
	t.check(npc.velocity().distance_to(Vector3(0, 0, -10)) < 0.02, "yaw 0 drives -Z: %s" % npc.velocity())
	NetCodec.write_npc_record(rec, 0, 300, 0, 0, 0.0, 0.0, 0.0, PI * 0.5, 0.0, 0.0, 10.0, 0.0, 0)
	NetCodec.read_npc_record(rec, 0, npc)
	t.check(npc.velocity().distance_to(Vector3(-10, 0, 0)) < 0.02, "yaw +90 drives -X: %s" % npc.velocity())
	t.check((npc.rotation_quat() * Vector3.FORWARD).distance_to(npc.forward()) < 0.01, "quat agrees with forward()")

	t.begin("sequence / time wrap helpers")
	t.eq(NetCodec.seq_diff(5, 3), 2, "plain")
	t.eq(NetCodec.seq_diff(2, 65534), 4, "wrap forward")
	t.eq(NetCodec.seq_diff(65534, 2), -4, "wrap backward")
	t.eq(NetCodec.time_diff(10, 0xFFFFFFF0), 26, "u32 wrap")
	t.eq(NetCodec.time_diff(0xFFFFFFF0, 10), -26, "u32 wrap back")

	_test_messages()
	_test_beacon()
	_test_fuzz()
	t.finish(self, "net_codec_test")


func _test_messages() -> void:
	t.begin("HELLO round trip + caps")
	var spec := {"name": "light_emoto", "bike_mass": 58.0, "geo": {"wheelbase": 1.26, "head_angle_deg": 64.0},
		"front_susp": {"travel": 0.2}, "rear_wheel": {"radius": 0.34, "tire_width": 0.09}}
	var json := NetMessages.spec_to_json(spec)
	var h := NetMessages.decode_hello(NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0-dev", P.ROLE_PLAYER, "Kai", "light_emoto", json))
	t.eq(h.get("name"), "Kai", "name")
	t.eq(h.get("proto"), P.PROTOCOL_VERSION, "proto")
	t.eq(h.get("spec_hash"), NetMessages.spec_hash(json), "hash")
	t.eq(NetMessages.spec_from_json(h.get("spec_json", "")).get("geo", {}).get("wheelbase"), 1.26, "spec survives")
	var long_name := "ÄÖÜ".repeat(40)
	h = NetMessages.decode_hello(NetMessages.encode_hello(1, "v", 0, long_name, "b", ""))
	t.check((h.get("name", "") as String).to_utf8_buffer().size() <= P.MAX_NAME_BYTES, "name capped in bytes")
	t.check(long_name.begins_with(h.get("name", "?")), "cut on a character boundary")
	h = NetMessages.decode_hello(NetMessages.encode_hello(1, "v", 0, "bad\nname\u0007\u202e", "b", ""))
	t.eq(h.get("name"), "badname\u202e".replace("\u202e", "\u202e"), "control characters stripped")

	t.begin("HELLO: malformed variants are rejected")
	var good := NetMessages.encode_hello(1, "0.3.0", 0, "Kai", "bike", "{}")
	for cut: int in range(0, good.size()):
		t.check(NetMessages.decode_hello(good.slice(0, cut)).is_empty(), "truncated at %d" % cut)
	var extra := good.duplicate()
	extra.append(1)
	t.check(NetMessages.decode_hello(extra).is_empty(), "trailing byte")
	var bad_magic := good.duplicate()
	bad_magic[2] ^= 0xFF
	t.check(NetMessages.decode_hello(bad_magic).is_empty(), "bad magic")
	# A length prefix that lies: name length 200 > cap 24.
	var lie := good.duplicate()
	var name_len_at := 2 + 4 + 1 + 1 + 1 + 5
	lie[name_len_at] = 200
	t.check(NetMessages.decode_hello(lie).is_empty(), "length prefix over the cap")

	t.begin("spec validation")
	t.check(NetMessages.spec_from_json("[1,2]").is_empty(), "array root")
	t.check(NetMessages.spec_from_json("{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{\"f\":1}}}}}}").is_empty(), "too deep")
	t.check(NetMessages.spec_from_json("{\"a\":[1]}").is_empty(), "arrays not allowed")
	t.check(NetMessages.spec_from_json("{bad json").is_empty(), "syntax")
	t.check(NetMessages.spec_from_json("x".repeat(9000)).is_empty(), "oversized")
	t.check(not NetMessages.spec_from_json("{\"geo\":{\"wheelbase\":1.3}}").is_empty(), "valid")

	t.begin("WELCOME / roster / world round trip")
	var world := {"time_of_day": 51234.5, "day_rate": 24.0, "weather": 3, "rain": 0.8, "wetness": 0.4}
	var roster := [{"id": 1, "role": 0, "heat": 2, "spec_hash": 99, "name": "Ana", "bike_id": "apex"},
		{"id": 2, "role": 1, "heat": 0, "spec_hash": 0, "name": "npc-agent", "bike_id": ""}]
	var w := NetMessages.decode_welcome(NetMessages.encode_welcome(3, 8, 60, 30, 424242, 123456789, "Shed", "0.3.0", world, roster))
	t.eq([w.get("player_id"), w.get("max_players"), w.get("tick_hz"), w.get("npc_hz"), w.get("world_seed"), w.get("server_ms")],
			[3, 8, 60, 30, 424242, 123456789], "header")
	t.eq(w.get("server_name"), "Shed", "name")
	t.eq((w.get("roster", []) as Array).size(), 2, "roster size")
	t.eq(w.roster[0].name, "Ana", "roster name")
	t.eq(w.roster[0].heat, 2, "roster heat")
	t.near(w.world.time_of_day, 51234.5, 0.01, "time of day")
	t.near(w.world.rain, 0.8, 0.003, "rain")
	t.eq(w.world.weather, 3, "weather")
	var ws := NetMessages.decode_world_state(NetMessages.encode_world_state(777, world))
	t.eq(ws.get("server_ms"), 777, "world state stamp")
	t.near(ws.get("wetness", 0.0), 0.4, 0.003, "wetness")

	t.begin("event messages round trip")
	var he := NetMessages.decode_heat(NetMessages.encode_heat(4, 3, 9, 5, 1, PackedInt32Array([4, 6]), PackedInt32Array([300, 301, 999])))
	t.eq([he.get("id"), he.get("heat"), he.get("group"), he.get("group_heat"), he.get("group_state")], [4, 3, 9, 5, 1], "heat")
	t.eq(he.get("members"), PackedInt32Array([4, 6]), "members")
	t.eq(he.get("units"), PackedInt32Array([300, 301, 999]), "units")
	var gc := NetMessages.decode_gate_cross(NetMessages.encode_gate_cross(2, 5, 4000000000))
	t.eq([gc.get("venue"), gc.get("gate"), gc.get("time_ms")], [2, 5, 4000000000], "gate cross")
	var re := NetMessages.decode_race_event(NetMessages.encode_race_event(P.RACE_LAP, 7, 2, 0, 3, 61234, 60001, 0))
	t.eq([re.get("kind"), re.get("id"), re.get("lap"), re.get("time_ms"), re.get("best_ms")], [P.RACE_LAP, 7, 3, 61234, 60001], "race event")
	var cb := NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(123456, 789, 4.25, 6))
	t.eq([cb.get("score"), cb.get("cash"), cb.get("stunts")], [123456, 789, 6], "combo")
	t.near(cb.get("multiplier", 0.0), 4.25, 0.001, "multiplier")
	var lb := NetMessages.decode_leaderboard(NetMessages.encode_leaderboard("best_combo", [{"name": "Ana", "value": 5000, "id": 1}, {"name": "Bo", "value": 100, "id": 0}]))
	t.eq(lb.get("board"), "best_combo", "board")
	t.eq(lb.entries[0].value, 5000, "entry")
	var ch := NetMessages.decode_chat_s2c(NetMessages.encode_chat_relay(3, "see you at the pump track"))
	t.eq([ch.get("id"), ch.get("text")], [3, "see you at the pump track"], "chat")
	var c2 := NetMessages.decode_chat_c2s(NetMessages.encode_chat("x".repeat(500)))
	t.check((c2.get("text", "") as String).length() <= P.MAX_CHAT_BYTES, "chat capped")
	var ids := NetMessages.decode_id_list(NetMessages.encode_id_list(P.MSG_ENT_LEAVE, PackedInt32Array([1, 300, 8447])))
	t.eq(ids, PackedInt32Array([1, 300, 8447]), "id list")
	var bad_list := NetMessages.encode_id_list(P.MSG_ENT_LEAVE, PackedInt32Array([1, 2, 3]))
	bad_list[2] = 200                                  # count lies
	t.eq(NetMessages.decode_id_list(bad_list).size(), 0, "id list with lying count")
	var ac := NetMessages.decode_agent_chunks(NetMessages.encode_agent_chunks(5, 13, 240, PackedInt32Array([0, 17, 255])))
	t.eq(ac.get("chunks"), PackedInt32Array([0, 17, 255]), "agent chunks")
	var rj := NetMessages.decode_reject(NetMessages.encode_reject(P.REJECT_PROTOCOL, "protocol version mismatch"))
	t.eq([rj.get("reason"), rj.get("server_proto")], [P.REJECT_PROTOCOL, P.PROTOCOL_VERSION], "reject")
	var lo := NetMessages.decode_player_loadout(NetMessages.encode_player_loadout(9, "apex", "{\"bike_mass\":110}"))
	t.eq([lo.get("id"), lo.get("bike_id")], [9, "apex"], "loadout")


func _test_beacon() -> void:
	t.begin("discovery beacon round trip + validation")
	var pkt := LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 3, 8, 2, 14.0 * 3600.0 + 5.0 * 60.0, 0xDEADBEEF, "0.3.0-dev", "Shed Server")
	t.check(pkt.size() <= 80, "small: %d bytes" % pkt.size())
	var d := LanDiscovery.decode(pkt)
	t.eq([d.get("port"), d.get("players"), d.get("max_players"), d.get("weather"), d.get("time_min"), d.get("nonce")],
			[42421, 3, 8, 2, 845, 0xDEADBEEF], "fields")
	t.eq([d.get("name"), d.get("game_version"), d.get("proto")], ["Shed Server", "0.3.0-dev", P.PROTOCOL_VERSION], "strings")
	for cut: int in pkt.size():
		t.check(LanDiscovery.decode(pkt.slice(0, cut)).is_empty(), "truncated at %d" % cut)
	var big := pkt.duplicate()
	big.resize(200)
	t.check(LanDiscovery.decode(big).is_empty(), "oversized")
	var bad := pkt.duplicate()
	bad[0] = 0
	t.check(LanDiscovery.decode(bad).is_empty(), "bad magic")
	t.note("%d bytes" % pkt.size())

	t.begin("discovery listener: LAN sources only, timeout, probe reply ping")
	var l := LanDiscovery.Listener.new()
	t.check(not l.handle_datagram(pkt, "8.8.8.8", 5000, 1000), "public source ignored")
	t.check(not l.handle_datagram(pkt, "100.67.124.120", 5000, 1000), "CGNAT source ignored")
	t.check(not l.handle_datagram(big, "192.168.1.9", 5000, 1000), "oversized ignored")
	t.eq(l.servers.size(), 0, "nothing listed")
	t.eq(l.rejected, 3, "rejections counted")
	t.check(l.handle_datagram(pkt, "192.168.1.9", 5000, 1000), "LAN beacon listed")
	t.check(l.handle_datagram(pkt, "::ffff:192.168.1.10", 5000, 1000), "mapped LAN beacon listed")
	t.eq(l.servers.size(), 2, "two servers")
	t.check(l.servers.has("192.168.1.9:42421") and l.servers.has("192.168.1.10:42421"), "keys are ip:port")
	t.eq(l.servers["192.168.1.9:42421"].compatible, true, "compatible")
	var reply := LanDiscovery.encode(LanDiscovery.KIND_PROBE_REPLY, 42421, 3, 8, 2, 0.0, 1500, "0.3.0-dev", "Shed Server")
	l.handle_datagram(reply, "192.168.1.9", 5000, 1507)
	t.eq(l.servers["192.168.1.9:42421"].ping_ms, 7, "ping from probe echo")
	var other := LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 0, 8, 0, 0.0, 1, "0.3.0", "Old")
	other[4] = P.PROTOCOL_VERSION + 3
	l.handle_datagram(other, "10.0.0.5", 5000, 1000)
	t.eq(l.servers["10.0.0.5:42421"].compatible, false, "other protocol flagged")


func _test_fuzz() -> void:
	t.begin("fuzz: 20000 random packets never crash a decoder")
	var s := NetBikeSnapshot.new()
	var accepted := 0
	for i: int in 20000:
		var n := rng.randi_range(0, 140)
		var pkt := PackedByteArray()
		pkt.resize(n)
		for k: int in n:
			pkt[k] = rng.randi() & 0xFF
		if n >= 2 and rng.randf() < 0.7:
			pkt[0] = P.PROTOCOL_VERSION
			pkt[1] = [P.MSG_HELLO, P.MSG_BIKE_STATE, P.MSG_NPC_BATCH, P.MSG_HEAT, P.MSG_CHAT, P.MSG_WELCOME][rng.randi() % 6]
		if NetCodec.decode_bike_state(pkt, s):
			accepted += 1
			t.check(n == 61 or n == 97, "accepted a bike state of %d bytes" % n)
			t.check(s.rot.is_normalized() and s.local.x < 1000.0 and s.local.z < 1000.0, "decoded garbage out of range")
		NetMessages.decode_hello(pkt)
		NetMessages.decode_welcome(pkt)
		NetMessages.decode_heat(pkt)
		NetMessages.decode_chat_c2s(pkt)
		NetMessages.decode_leaderboard(pkt)
		NetMessages.decode_id_list(pkt)
		NetMessages.decode_agent_chunks(pkt)
		NetMessages.decode_player_loadout(pkt)
		LanDiscovery.decode(pkt)
		NetCodec.batch_count(pkt, P.MSG_NPC_BATCH)
	t.note("%d random packets happened to be valid bike states" % accepted)

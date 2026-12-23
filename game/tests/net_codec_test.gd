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
	s.front_brake = rng.randf()
	s.rear_brake = rng.randf()
	s.body_lat = rng.randf_range(-1, 1)
	s.body_fore = rng.randf_range(-1, 1)
	s.steer_input = rng.randf_range(-1, 1)
	s.crouch = rng.randf()
	s.kit = rng.randi_range(0, 15)
	s.susp_speed = rng.randf_range(0, 5.1)
	s.grinding = rng.randf() < 0.5
	s.grind_stance = rng.randi_range(0, 2)
	s.grind_left = rng.randf() < 0.5
	s.stance_id = rng.randi_range(0, P.STANCE_IDS.size() - 1)
	s.stance_mirror = rng.randf() < 0.5
	s.stunting = rng.randf() < 0.5
	s.covered = rng.randf() < 0.5
	for i: int in P.BIKE_IK_TARGETS:
		s.ik[i] = Vector3(rng.randf_range(-1.5, 1.5), rng.randf_range(-1.5, 1.5), rng.randf_range(-1.5, 1.5))


# Rotation angle between two quaternions, accurate for tiny angles
# (Quaternion.angle_to goes through acos, which is noise below ~1e-3 rad in float32).
func _qerr(a: Quaternion, b: Quaternion) -> float:
	var d := a.inverse() * b
	return 2.0 * asin(minf(1.0, Vector3(d.x, d.y, d.z).length()))


func _compare(a: NetBikeSnapshot, b: NetBikeSnapshot, tag: String) -> void:
	# protocol 4 rider block
	t.near(b.front_brake, a.front_brake, 0.5 / 15.0 + 1e-5, tag + " front brake")
	t.near(b.rear_brake, a.rear_brake, 0.5 / 15.0 + 1e-5, tag + " rear brake")
	t.near(b.body_lat, a.body_lat, 0.5 / 127.0 + 1e-5, tag + " body lat")
	t.near(b.body_fore, a.body_fore, 0.5 / 127.0 + 1e-5, tag + " body fore")
	t.near(b.steer_input, a.steer_input, 0.5 / 127.0 + 1e-5, tag + " steer input")
	t.near(b.crouch, a.crouch, 0.5 / 3.0 + 1e-5, tag + " crouch")
	t.near(b.susp_speed, a.susp_speed, NetCodec.SUSP_SPEED_STEP * 0.5 + 1e-5, tag + " suspension speed")
	t.eq([b.kit, b.grinding, b.grind_stance if a.grinding else 0, b.grind_left, b.stance_id, b.stance_mirror, b.stunting, b.covered],
			[a.kit, a.grinding, a.grind_stance if a.grinding else 0, a.grind_left, a.stance_id, a.stance_mirror, a.stunting, a.covered], tag + " rider bits")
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
	t.eq(buf.size(), 68, "MSG_BIKE_STATE")
	a.has_ik = true
	NetCodec.encode_bike_state(buf, a)
	t.eq(buf.size(), 104, "MSG_BIKE_STATE + raw IK")
	t.eq(P.BIKE_RECORD_SIZE, 64, "relay record")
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
	_test_map_mode_board()
	_test_beacon()
	_test_spot_records()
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
	t.eq(w.get("map_id"), "", "no map id = demo population")
	var wm := NetMessages.decode_welcome(NetMessages.encode_welcome(3, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, roster, "tokyo"))
	t.eq(wm.get("map_id"), "tokyo", "map id")
	t.eq((wm.get("roster", []) as Array).size(), 2, "roster intact before the map id")
	var cut := NetMessages.encode_welcome(3, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, roster, "tokyo")
	cut.resize(cut.size() - 6)
	t.check(NetMessages.decode_welcome(cut).is_empty(), "welcome without its map id is refused")
	var ws := NetMessages.decode_world_state(NetMessages.encode_world_state(777, world))
	t.eq(ws.get("server_ms"), 777, "world state stamp")
	t.near(ws.get("wetness", 0.0), 0.4, 0.003, "wetness")

	t.begin("event messages round trip")
	var he := NetMessages.decode_heat(NetMessages.encode_heat(4, 3, 9, 5, 1, PackedInt32Array([4, 6]), PackedInt32Array([300, 301, 999])))
	t.eq([he.get("id"), he.get("heat"), he.get("group"), he.get("group_heat"), he.get("group_state")], [4, 3, 9, 5, 1], "heat")
	t.eq(he.get("members"), PackedInt32Array([4, 6]), "members")
	t.eq(he.get("units"), PackedInt32Array([300, 301, 999]), "units")
	t.eq([he.get("status"), he.get("peak_heat"), he.get("stake"), he.get("fine"), he.get("outcome"), he.get("cash")],
			[0, 3, 0, 0, "", 0], "heat view defaults (peak = heat)")
	# protocol 2: the per-player pursuit view (docs/POLICE.md "Network fields")
	var hv := NetMessages.decode_heat(NetMessages.encode_heat(4, 3, 9, 5, 1, PackedInt32Array([4, 6]), PackedInt32Array([300]),
			{"status": 2, "peak_heat": 5, "unseen_s": 12.34, "evade_total_s": 61.0, "last_seen": Vector3(-7123.45, -3.2, 6999.99),
			"stake": 4000000000, "fine": 2500}))
	t.eq([hv.get("id"), hv.get("heat"), hv.get("group"), hv.get("group_heat"), hv.get("group_state")], [4, 3, 9, 5, 1], "heat view: head")
	t.eq([hv.get("status"), hv.get("peak_heat"), hv.get("stake"), hv.get("fine")], [2, 5, 4000000000, 2500], "heat view: status, peak, stake, fine")
	t.near(float(hv.get("unseen_s", 0.0)), 12.3, 0.051, "heat view: unseen clock (0.1 s)")
	t.near(float(hv.get("evade_total_s", 0.0)), 61.0, 0.051, "heat view: evade total")
	t.check((hv.get("last_seen", Vector3.ZERO) as Vector3).distance_to(Vector3(-7123.45, -3.2, 6999.99)) < 0.02, "heat view: last seen (cm)")
	t.eq(hv.get("members"), PackedInt32Array([4, 6]), "heat view: members after the view")
	var ho := NetMessages.decode_heat(NetMessages.encode_heat(4, 0, 0, 0, 0, PackedInt32Array(), PackedInt32Array(),
			{"outcome": P.HEAT_OUTCOME_ESCAPED, "cash": 10342, "mult": 3.0}))
	t.eq([ho.get("outcome"), ho.get("cash")], ["escaped", 10342], "heat outcome: escaped + cash")
	t.near(float(ho.get("mult", 0.0)), 3.0, 0.026, "heat outcome: multiplier (x 0.05)")
	var hb := NetMessages.decode_heat(NetMessages.encode_heat(4, 0, 0, 0, 0, PackedInt32Array(), PackedInt32Array(),
			{"outcome": P.HEAT_OUTCOME_BUSTED, "fine": 1200}))
	t.eq([hb.get("outcome"), hb.get("fine")], ["busted", 1200], "heat outcome: busted + fine")
	var bad := NetMessages.encode_heat(4, 3, 9, 5, 1, PackedInt32Array([4]), PackedInt32Array())
	bad.encode_u8(P.HEADER_SIZE + 7, 9)
	t.check(NetMessages.decode_heat(bad).is_empty(), "heat with an unknown status is refused")
	bad = NetMessages.encode_heat(4, 3, 9, 5, 1, PackedInt32Array([4]), PackedInt32Array())
	bad.encode_u8(P.HEADER_SIZE + 31, 200)
	t.check(NetMessages.decode_heat(bad).is_empty(), "heat with an unknown outcome is refused")
	bad = NetMessages.encode_heat(4, 3, 9, 5, 1, PackedInt32Array([4]), PackedInt32Array())
	bad.resize(bad.size() - 3)
	t.check(NetMessages.decode_heat(bad).is_empty(), "truncated heat is refused")
	var gc := NetMessages.decode_gate_cross(NetMessages.encode_gate_cross(2, 5, 4000000000))
	t.eq([gc.get("venue"), gc.get("gate"), gc.get("time_ms")], [2, 5, 4000000000], "gate cross")
	var re := NetMessages.decode_race_event(NetMessages.encode_race_event(P.RACE_LAP, 7, 2, 0, 3, 61234, 60001, 0))
	t.eq([re.get("kind"), re.get("id"), re.get("lap"), re.get("time_ms"), re.get("best_ms")], [P.RACE_LAP, 7, 3, 61234, 60001], "race event")
	var cb := NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(123456, 789, 4.25, 0, [&"wheelie", &"whip", &"grind_5050"]))
	t.eq([cb.get("xp"), cb.get("cash"), cb.get("stunt_ids")], [123456, 789, [&"wheelie", &"whip", &"grind_5050"]], "combo")
	t.near(cb.get("duration_s", 0.0), 4.25, 0.051, "duration")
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


func _test_map_mode_board() -> void:
	t.begin("HELLO carries the handling mode; unknown modes are refused")
	var h := NetMessages.decode_hello(NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", P.ROLE_PLAYER, "Kai", "bike", "{}", P.MODE_ARCADE))
	t.eq(h.get("mode"), P.MODE_ARCADE, "mode")
	t.eq(NetMessages.decode_hello(NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", P.ROLE_PLAYER, "Kai", "bike", "{}")).get("mode"), P.MODE_REALISTIC, "default mode")
	var bad_hello := NetMessages.encode_hello(P.PROTOCOL_VERSION, "0.3.0", P.ROLE_PLAYER, "Kai", "bike", "{}", 1)
	bad_hello[bad_hello.size() - 1 - P.PLAYER_UID_BYTES - 3] = 7      # the mode byte sits before tier / level / title / id
	t.check(NetMessages.decode_hello(bad_hello).is_empty(), "mode 7 is refused")
	bad_hello.resize(bad_hello.size() - 1)
	t.check(NetMessages.decode_hello(bad_hello).is_empty(), "HELLO without the mode byte is refused")

	t.begin("WELCOME: map state, picker, default and map list; roster modes")
	var world := {"time_of_day": 3600.0, "day_rate": 24.0, "weather": 1, "rain": 0.5, "wetness": 0.25}
	var roster := [{"id": 1, "role": 0, "heat": 0, "spec_hash": 1, "name": "Ana", "bike_id": "apex", "mode": P.MODE_ARCADE},
		{"id": 2, "role": 0, "heat": 0, "spec_hash": 2, "name": "Bo", "bike_id": "hub"}]
	var info := {"state": P.MAP_LOBBY, "picker": 2, "default": "tokyo", "maps": ["tokyo", "oran_park", "grid"]}
	var wp := NetMessages.encode_welcome(2, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, roster, "", info)
	var w := NetMessages.decode_welcome(wp)
	t.eq([w.get("map_id"), w.get("map_state"), w.get("picker"), w.get("default_map")], ["", P.MAP_LOBBY, 2, "tokyo"], "lobby block")
	t.eq(Array(w.get("maps", PackedStringArray())), ["tokyo", "oran_park", "grid"], "map list")
	t.eq([w.roster[0].mode, w.roster[1].mode], [P.MODE_ARCADE, P.MODE_REALISTIC], "roster modes")
	var wl := NetMessages.decode_welcome(NetMessages.encode_welcome(2, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, roster, "tokyo",
			{"state": P.MAP_LOADED, "maps": ["tokyo"]}))
	t.eq([wl.get("map_id"), wl.get("map_state"), wl.get("picker")], ["tokyo", P.MAP_LOADED, 0], "loaded block")
	for cut: int in [1, 3, 8, 14]:
		var short := wp.slice(0, wp.size() - cut)
		t.check(NetMessages.decode_welcome(short).is_empty(), "WELCOME truncated by %d is refused" % cut)
	var long := wp.duplicate()
	long.append(0)
	t.check(NetMessages.decode_welcome(long).is_empty(), "WELCOME with a trailing byte is refused")
	var many: Array = []
	for i: int in 40:
		many.append("map%d" % i)
	var wm := NetMessages.decode_welcome(NetMessages.encode_welcome(2, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, [], "", {"state": 0, "maps": many}))
	t.eq((wm.get("maps", PackedStringArray()) as PackedStringArray).size(), P.MAX_MAPS, "map list capped by the encoder")
	# A lying map count above the cap, and a bad state byte.
	var lie := NetMessages.encode_welcome(2, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, [], "", {"state": 0, "maps": []})
	lie[lie.size() - 1] = 200
	t.check(NetMessages.decode_welcome(lie).is_empty(), "map count 200 is refused")
	var bad_state := NetMessages.encode_welcome(2, 8, 60, 30, 1, 2, "Shed", "0.3.0", world, [], "", {"state": 0, "maps": []})
	bad_state[bad_state.size() - 5] = 9
	t.check(NetMessages.decode_welcome(bad_state).is_empty(), "map state 9 is refused")
	var bad_roster := NetMessages.encode_player_join(roster[0])
	bad_roster[bad_roster.size() - 1] = 5
	t.check(NetMessages.decode_player_join(bad_roster).is_empty(), "PLAYER_JOIN with mode 5 is refused")
	t.eq(NetMessages.decode_player_join(NetMessages.encode_player_join(roster[0])).get("mode"), P.MODE_ARCADE, "PLAYER_JOIN mode")

	t.begin("MAP_SELECT / MAP_CHANGED round trip + validation")
	t.eq(NetMessages.decode_map_select(NetMessages.encode_map_select("tokyo")).get("map_id"), "tokyo", "select")
	t.check(NetMessages.decode_map_select(NetMessages.encode_map_select("")).is_empty(), "empty id is refused")
	t.eq((NetMessages.decode_map_select(NetMessages.encode_map_select("x".repeat(80))).get("map_id", "") as String).length(), P.MAX_MAP_ID_BYTES, "id capped by the encoder")
	var over := NetMessages.encode_map_select("tokyo")
	over[2] = 60                                       # length byte beyond the packet and the cap
	t.check(NetMessages.decode_map_select(over).is_empty(), "lying length is refused")
	var ms := NetMessages.encode_map_select("tokyo")
	ms.append(1)
	t.check(NetMessages.decode_map_select(ms).is_empty(), "trailing byte is refused")
	t.eq(NetMessages.decode_map_select(NetMessages.encode_map_select("to\nkyo\u0007")).get("map_id"), "tokyo", "control characters stripped")
	var mc := NetMessages.decode_map_changed(NetMessages.encode_map_changed(P.MAP_LOADED, "tokyo", 3))
	t.eq([mc.get("state"), mc.get("map_id"), mc.get("picker")], [P.MAP_LOADED, "tokyo", 3], "changed")
	var ml := NetMessages.decode_map_changed(NetMessages.encode_map_changed(P.MAP_LOBBY, "", 7))
	t.eq([ml.get("state"), ml.get("map_id"), ml.get("picker")], [P.MAP_LOBBY, "", 7], "lobby + new picker")
	var mb := NetMessages.encode_map_changed(P.MAP_LOADED, "tokyo", 3)
	mb[2] = 4
	t.check(NetMessages.decode_map_changed(mb).is_empty(), "state 4 is refused")
	mb = NetMessages.encode_map_changed(P.MAP_LOADED, "tokyo", 3)
	mb.resize(mb.size() - 1)
	t.check(NetMessages.decode_map_changed(mb).is_empty(), "truncated is refused")

	t.begin("PLAYER_MODE / SCOREBOARD / COMBO_BANKED round trip + validation")
	t.eq(NetMessages.decode_player_mode_c2s(NetMessages.encode_player_mode(P.MODE_ARCADE)).get("mode"), P.MODE_ARCADE, "mode c2s")
	var pm := NetMessages.encode_player_mode(1)
	pm[2] = 2
	t.check(NetMessages.decode_player_mode_c2s(pm).is_empty(), "mode 2 is refused")
	var pr := NetMessages.decode_player_mode_s2c(NetMessages.encode_player_mode_relay(9, P.MODE_ARCADE))
	t.eq([pr.get("id"), pr.get("mode")], [9, P.MODE_ARCADE], "mode relay")
	t.check(NetMessages.decode_player_mode_s2c(NetMessages.encode_player_mode(1)).is_empty(), "c2s layout is not a valid relay")
	var rows := [{"id": 2, "mode": 1, "best": 48000}, {"id": 1, "mode": 0, "best": 12500}, {"id": 3, "mode": 0, "best": 0}]
	var sb := NetMessages.decode_scoreboard(NetMessages.encode_scoreboard(rows))
	t.eq((sb.get("rows", []) as Array).size(), 3, "rows")
	t.eq([sb.rows[0].id, sb.rows[0].mode, sb.rows[0].best, sb.rows[2].best], [2, 1, 48000, 0], "row fields, order kept")
	t.eq((NetMessages.decode_scoreboard(NetMessages.encode_scoreboard([])).get("rows", [0]) as Array).size(), 0, "empty board")
	var sbb := NetMessages.encode_scoreboard(rows)
	sbb[2] = 4                                         # count lies
	t.check(NetMessages.decode_scoreboard(sbb).is_empty(), "lying count is refused")
	sbb = NetMessages.encode_scoreboard(rows)
	sbb[5] = 3                                         # mode of row 0
	t.check(NetMessages.decode_scoreboard(sbb).is_empty(), "bad mode in a row is refused")
	var big: Array = []
	for i: int in 60:
		big.append({"id": i + 1, "mode": 0, "best": i})
	t.eq((NetMessages.decode_scoreboard(NetMessages.encode_scoreboard(big)).rows as Array).size(), P.MAX_PLAYERS_HARD, "capped at the player limit")
	var cb := NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(123456, 789, 12.34, P.MODE_ARCADE, [&"wheelie", &"backflip"]))
	t.eq([cb.get("xp"), (cb.get("stunt_ids") as Array).size(), cb.get("mode")], [123456, 2, P.MODE_ARCADE], "combo: xp, stunts, mode")
	t.near(cb.get("duration_s", 0.0), 12.3, 0.051, "combo duration in 0.1 s")
	t.near(NetMessages.decode_combo_banked(NetMessages.encode_combo_banked(1, 1, 99999.0, 0, [&"wheelie"])).get("duration_s", 0.0), 6553.5, 0.01, "duration saturates")
	var cbb := NetMessages.encode_combo_banked(1, 1, 2.0, 1, [&"wheelie"])
	cbb[12] = 9
	t.check(NetMessages.decode_combo_banked(cbb).is_empty(), "combo with mode 9 is refused")
	var old := PackedByteArray()
	old.resize(16)                                     # the protocol 3 layout
	old[0] = P.PROTOCOL_VERSION
	old[1] = P.MSG_COMBO_BANKED
	t.check(NetMessages.decode_combo_banked(old).is_empty(), "the protocol 3 combo layout is refused")

	t.begin("beacon carries the map id and the lobby flag inside the size limit")
	var b1 := LanDiscovery.decode(LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 1, 8, 0, 0.0, 1, "0.3.0-dev", "Shed", "tokyo", false))
	t.eq([b1.get("map"), (int(b1.get("flags", 0)) & LanDiscovery.FLAG_LOBBY) != 0], ["tokyo", false], "loaded map")
	var b2 := LanDiscovery.decode(LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 0, 8, 0, 0.0, 1, "0.3.0-dev", "Shed", "", true))
	t.eq([b2.get("map"), (int(b2.get("flags", 0)) & LanDiscovery.FLAG_LOBBY) != 0], ["", true], "lobby")
	var biggest := LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 8, 8, 0, 0.0, 1, "v".repeat(40), "n".repeat(80), "m".repeat(80), true)
	t.check(biggest.size() <= LanDiscovery.MAX_SIZE and not LanDiscovery.decode(biggest).is_empty(), "longest beacon is %d bytes" % biggest.size())
	t.note("longest beacon %d of %d bytes" % [biggest.size(), LanDiscovery.MAX_SIZE])
	var lst := LanDiscovery.Listener.new()
	lst.handle_datagram(LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 0, 8, 0, 0.0, 1, P.game_version(), "Shed", "", true), "192.168.1.20", 5000, 100)
	var row: Dictionary = lst.sorted_servers()[0]
	t.eq([row.get("map"), row.get("lobby")], ["", true], "listener row: lobby")
	t.check(lst.handle_datagram(LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 1, 8, 0, 0.0, 1, P.game_version(), "Shed", "tokyo", false), "192.168.1.20", 5000, 200), "a map change updates the list")
	t.eq(LanBrowser.map_text("", true), "lobby (pick a map)", "browser text: lobby")
	t.eq(LanBrowser.map_text("tokyo", false), "Tokyo", "browser text: map title")
	t.eq(LanBrowser.map_text("", false), "no map", "browser text: none")


func _test_spot_records() -> void:
	t.begin("SPOT_RESULT round trip, quantisation, strict id / length / mode")
	t.eq(P.PROTOCOL_VERSION, 4, "protocol version")
	var pkt := NetMessages.encode_spot_result("oran_podium_kink_01", 42.537, 12400, 3.2504, 11.23, 14.87, P.MODE_ARCADE)
	t.eq(pkt.size(), 20 + 19, "size = 20 + id")
	t.eq([pkt[0], pkt[1]], [P.PROTOCOL_VERSION, P.MSG_SPOT_RESULT], "header")
	var d := NetMessages.decode_spot_result(pkt)
	t.eq([d.get("spot"), d.get("distance_cm"), d.get("xp"), d.get("duration_ms"), d.get("mode")],
			["oran_podium_kink_01", 4254, 12400, 3250, P.MODE_ARCADE], "fields")
	t.near(d.get("distance_m", 0.0), 42.54, 0.0001, "distance in cm")
	t.near(d.get("entry_speed", 0.0), 11.23, 0.0051, "entry speed in cm/s")
	t.near(d.get("peak_speed", 0.0), 14.87, 0.0051, "peak speed in cm/s")
	for cut: int in pkt.size():
		t.check(NetMessages.decode_spot_result(pkt.slice(0, cut)).is_empty(), "truncated at %d" % cut)
	var longer := pkt.duplicate()
	longer.append(0)
	t.check(NetMessages.decode_spot_result(longer).is_empty(), "trailing byte refused")
	var bad := pkt.duplicate()
	bad[bad.size() - 1] = 2
	t.check(NetMessages.decode_spot_result(bad).is_empty(), "mode 2 refused")
	for id: String in ["", "Oran_Kink", "kink 01", "kink-01", "../etc", "k\u00e9nk", "a".repeat(41)]:
		var b2 := NetMessages.encode_spot_result("x", 5.0, 0, 1.0, 5.0, 5.0, 0)
		var raw := id.to_utf8_buffer()
		b2 = b2.slice(0, 2) + PackedByteArray([raw.size()]) + raw + b2.slice(4)
		t.check(NetMessages.decode_spot_result(b2).is_empty(), "id '%s' refused" % id)
		t.check(not NetMessages.spot_id_ok(id), "spot_id_ok('%s')" % id)
	t.check(NetMessages.spot_id_ok("a".repeat(40)) and NetMessages.spot_id_ok("pump_plaza_rainbow_02"), "valid ids")
	t.eq(NetMessages.decode_spot_result(NetMessages.encode_spot_result("a".repeat(40), 1.0, 0, 1.0, 1.0, 1.0, 0)).get("spot", ""), "a".repeat(40), "40-byte id")
	var sat := NetMessages.decode_spot_result(NetMessages.encode_spot_result("s", 1e9, -5, 1e12, 1e6, -3.0, 7))
	t.eq([sat.get("distance_cm"), sat.get("xp"), sat.get("duration_ms"), sat.get("mode")],
			[P.MAX_SPOT_DISTANCE_CM, 0, 0xFFFFFFFF, P.MODE_ARCADE], "encoder saturates")
	var over := NetMessages.encode_spot_result("s", 5.0, 0, 1.0, 1.0, 1.0, 0)
	over.encode_u32(4, P.MAX_SPOT_DISTANCE_CM + 1)
	t.check(NetMessages.decode_spot_result(over).is_empty(), "distance above the wire maximum refused")
	t.note("%d bytes for a 19-character id" % pkt.size())

	t.begin("SPOT_RECORDS round trip, paging, strict counts")
	var rows: Array = []
	for i: int in 25:
		rows.append({"spot": "industrial_dock_run_%02d" % i, "mode": i % 2, "distance_cm": 1000 + i * 37,
			"distance_holder": "Rider %d" % i, "xp": i * 500, "xp_holder": "Kai" if i > 0 else ""})
	var one := NetMessages.decode_spot_records(NetMessages.encode_spot_records(0, [rows[3]]))
	t.eq([one.get("flags"), (one.get("records", []) as Array).size()], [0, 1], "single update")
	var r3: Dictionary = one.records[0]
	t.eq([r3.spot, r3.mode, r3.distance_cm, r3.distance_holder, r3.xp, r3.xp_holder],
			["industrial_dock_run_03", 1, 1111, "Rider 3", 1500, "Kai"], "record fields")
	t.near(r3.distance_m, 11.11, 0.0001, "distance in metres")
	var got: Array = []
	var pages := 0
	var i0 := 0
	while i0 < rows.size():
		var n := mini(rows.size() - i0, P.MAX_SPOT_RECORDS_PER_PACKET)
		var flags := (P.SPOT_FULL_BEGIN if i0 == 0 else 0) | (P.SPOT_FULL_END if i0 + n >= rows.size() else 0)
		var page := NetMessages.encode_spot_records(flags, rows, i0, n)
		t.check(page.size() <= P.MAX_PAYLOAD, "page of %d bytes fits an unfragmented packet" % page.size())
		var pd := NetMessages.decode_spot_records(page)
		t.eq(pd.get("flags"), flags, "page flags")
		got.append_array(pd.get("records", []))
		pages += 1
		i0 += n
	t.eq([pages, got.size()], [3, 25], "25 records in 3 pages")
	t.eq([got[24].spot, got[24].distance_cm, got[0].xp_holder], ["industrial_dock_run_24", 1888, ""], "last record; no holder without a value")
	var worst: Array = []
	for i: int in 40:
		worst.append({"spot": "z".repeat(40), "mode": 1, "distance_cm": P.MAX_SPOT_DISTANCE_CM, "distance_holder": "W".repeat(24),
			"xp": 0xFFFFFFFF, "xp_holder": "\u00e9".repeat(12)})
	var wp := NetMessages.encode_spot_records(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, worst)
	t.eq(wp.size(), 4 + P.MAX_SPOT_RECORDS_PER_PACKET * 100, "worst-case page size")
	t.check(wp.size() <= P.MAX_PAYLOAD, "worst-case page <= MAX_PAYLOAD")
	t.eq((NetMessages.decode_spot_records(wp).get("records", []) as Array).size(), P.MAX_SPOT_RECORDS_PER_PACKET, "encoder caps a page")
	var empty := NetMessages.decode_spot_records(NetMessages.encode_spot_records(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, []))
	t.eq([empty.get("flags"), (empty.get("records", [0]) as Array).size()], [3, 0], "empty table")
	var sp := NetMessages.encode_spot_records(0, [rows[3], rows[4]])
	for cut: int in sp.size():
		t.check(NetMessages.decode_spot_records(sp.slice(0, cut)).is_empty(), "truncated at %d" % cut)
	var lie := sp.duplicate()
	lie[3] = 3
	t.check(NetMessages.decode_spot_records(lie).is_empty(), "lying count refused")
	lie = sp.duplicate()
	lie[3] = P.MAX_SPOT_RECORDS_PER_PACKET + 1
	t.check(NetMessages.decode_spot_records(lie).is_empty(), "count above the page limit refused")
	lie = sp.duplicate()
	lie[2] = 4
	t.check(NetMessages.decode_spot_records(lie).is_empty(), "unknown flag bits refused")
	lie = sp.duplicate()
	lie[5] = 0x41                                      # 'A' in the first spot id
	t.check(NetMessages.decode_spot_records(lie).is_empty(), "bad spot id in a record refused")
	lie = sp.duplicate()
	lie[4 + 1 + 22] = 5                                # mode of record 0
	t.check(NetMessages.decode_spot_records(lie).is_empty(), "bad mode in a record refused")
	var ctl := NetMessages.decode_spot_records(NetMessages.encode_spot_records(0, [{"spot": "s", "mode": 0, "distance_cm": 5, "distance_holder": "A\nB\tC", "xp": 0, "xp_holder": "ghost"}]))
	t.eq([ctl.records[0].distance_holder, ctl.records[0].xp_holder], ["ABC", ""], "holder names sanitised; no holder for xp 0")
	t.note("worst page %d bytes, %d records" % [wp.size(), P.MAX_SPOT_RECORDS_PER_PACKET])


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
	var spot_ok := 0
	for i: int in 20000:
		var n := rng.randi_range(0, 140)
		var pkt := PackedByteArray()
		pkt.resize(n)
		for k: int in n:
			pkt[k] = rng.randi() & 0xFF
		if n >= 2 and rng.randf() < 0.7:
			pkt[0] = P.PROTOCOL_VERSION
			pkt[1] = [P.MSG_HELLO, P.MSG_BIKE_STATE, P.MSG_NPC_BATCH, P.MSG_HEAT, P.MSG_CHAT, P.MSG_WELCOME, P.MSG_SPOT_RESULT, P.MSG_SPOT_RECORDS,
					P.MSG_COMBO_BANKED, P.MSG_PLAYER_INFO, P.MSG_PROGRESSION, P.MSG_LOADOUT][rng.randi() % 12]
		if NetCodec.decode_bike_state(pkt, s):
			accepted += 1
			t.check(n == P.BIKE_STATE_SIZE or n == P.BIKE_STATE_SIZE + P.BIKE_IK_SIZE, "accepted a bike state of %d bytes" % n)
			t.check(s.rot.is_normalized() and s.local.x < 1000.0 and s.local.z < 1000.0, "decoded garbage out of range")
		NetMessages.decode_hello(pkt)
		NetMessages.decode_welcome(pkt)
		NetMessages.decode_heat(pkt)
		NetMessages.decode_chat_c2s(pkt)
		NetMessages.decode_leaderboard(pkt)
		NetMessages.decode_id_list(pkt)
		NetMessages.decode_agent_chunks(pkt)
		NetMessages.decode_player_loadout(pkt)
		NetMessages.decode_map_select(pkt)
		NetMessages.decode_map_changed(pkt)
		NetMessages.decode_player_mode_c2s(pkt)
		NetMessages.decode_player_mode_s2c(pkt)
		NetMessages.decode_scoreboard(pkt)
		var cbf := NetMessages.decode_combo_banked(pkt)
		if not cbf.is_empty():
			t.check(int(cbf.mode) < P.MODE_COUNT and (cbf.stunt_ids as Array).size() <= P.MAX_COMBO_STUNTS, "accepted a bad combo")
		NetMessages.decode_player_join(pkt)
		NetMessages.decode_loadout(pkt)
		var pif := NetMessages.decode_player_info_c2s(pkt)
		if not pif.is_empty():
			t.check(int(pif.level) <= P.MAX_LEVEL and int(pif.title) < P.TITLE_IDS.size(), "accepted bad player info")
		pif = NetMessages.decode_player_info_s2c(pkt)
		if not pif.is_empty():
			t.check(int(pif.level) <= P.MAX_LEVEL and int(pif.title) < P.TITLE_IDS.size(), "accepted bad relayed player info")
		NetMessages.decode_progression(pkt)
		var sr := NetMessages.decode_spot_result(pkt)
		if not sr.is_empty():
			spot_ok += 1
			t.check(NetMessages.spot_id_ok(sr.spot) and int(sr.mode) < P.MODE_COUNT and int(sr.distance_cm) <= P.MAX_SPOT_DISTANCE_CM, "accepted a bad spot result")
		var st := NetMessages.decode_spot_records(pkt)
		if not st.is_empty():
			spot_ok += 1
			for rec: Dictionary in st.records:
				t.check(NetMessages.spot_id_ok(rec.spot) and int(rec.mode) < P.MODE_COUNT, "accepted a bad spot record")
		LanDiscovery.decode(pkt)
		NetCodec.batch_count(pkt, P.MSG_NPC_BATCH)
	t.note("%d random packets happened to be valid bike states" % accepted)

	t.begin("fuzz: 20000 mutated SPOT_RESULT / SPOT_RECORDS packets never crash, never yield out-of-range fields")
	var base_result := NetMessages.encode_spot_result("oran_podium_kink_01", 12.5, 900, 1.4, 9.0, 10.5, 1)
	var base_table := NetMessages.encode_spot_records(3, [
		{"spot": "oran_podium_kink_01", "mode": 0, "distance_cm": 1250, "distance_holder": "A", "xp": 900, "xp_holder": "B"},
		{"spot": "pump_plaza_rainbow_02", "mode": 1, "distance_cm": 800, "distance_holder": "Zo\u00eb", "xp": 0, "xp_holder": ""}])
	var survived := 0
	for i: int in 20000:
		var m := (base_result if (i & 1) == 0 else base_table).duplicate()
		for k: int in rng.randi_range(1, 4):
			match rng.randi() % 3:
				0:
					if m.size() > 2:
						m[rng.randi_range(2, m.size() - 1)] = rng.randi() & 0xFF
				1: m.resize(rng.randi_range(2, m.size()))
				2: m.append(rng.randi() & 0xFF)
		var a := NetMessages.decode_spot_result(m)
		if not a.is_empty():
			survived += 1
			t.check(NetMessages.spot_id_ok(a.spot) and int(a.mode) < P.MODE_COUNT and int(a.distance_cm) <= P.MAX_SPOT_DISTANCE_CM
					and m.size() == 20 + (a.spot as String).length(), "mutated spot result accepted out of range")
		var b := NetMessages.decode_spot_records(m)
		if not b.is_empty():
			survived += 1
			t.check((b.records as Array).size() <= P.MAX_SPOT_RECORDS_PER_PACKET and int(b.flags) <= 3, "mutated table out of range")
			for rec: Dictionary in b.records:
				t.check(NetMessages.spot_id_ok(rec.spot) and int(rec.mode) < P.MODE_COUNT and int(rec.distance_cm) <= P.MAX_SPOT_DISTANCE_CM
						and (rec.distance_holder as String).length() <= P.MAX_NAME_BYTES, "mutated record out of range")
	t.note("%d mutants still decoded (all in range); %d random packets decoded as spot messages" % [survived, spot_ok])

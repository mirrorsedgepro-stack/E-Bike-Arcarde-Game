class_name NetCodec
extends RefCounted
## Binary codec for the high-frequency packets (pure GDScript, static, no
## per-packet allocation: callers pass a reused PackedByteArray and reused
## NetBikeSnapshot / NetNpcState objects). All integers little-endian.
## Byte offsets and error bounds: docs/NETWORK.md 4. Reliable messages are in
## NetMessages.

# --- quantisation steps (decode(encode(x)) error is <= step / 2) -------------
const POS_XZ_STEP := 1000.0 / 65536.0    ## 1.526 cm (cell-centred: error <= 0.763 cm)
const POS_Y_STEP := 0.01                 ## 1 cm
const VEL_STEP := 0.01                   ## m/s, range +-327.67
const ANGVEL_STEP := 0.002               ## rad/s, range +-65.5
const STEER_RANGE := 0.8                 ## rad, i8
const SPIN_STEP := 0.02                  ## rad/s, range +-655
const SLIP_RANGE := 2.0                  ## slip ratio clamp, i8
const SCRAPE_STEP := 0.25                ## m/s, u8 -> 63.75
const IMPACT_STEP := 0.1                 ## m/s, u8 -> 25.5
const TORQUE_STEP := 8.0                 ## N m, i8 -> +-1016
const DRIFT_RANGE := PI * 0.5            ## rad, i8
const OFFSET_STEP := 0.004               ## m, i8 -> +-0.508
const IK_STEP := 0.001                   ## m, i16
const SUSP_SPEED_STEP := 0.02            ## m/s, u8 -> 5.1
const QUAT_SCALE := 32767.0              ## 15 bits per component
const NPC_YAW_STEP := TAU / 65536.0
const NPC_TILT_RANGE := PI * 0.5         ## pitch / roll, i8
const NPC_SPEED_STEP := 0.01

const _SQRT1_2 := 0.7071067811865476


# ============================================================ bike snapshot ==

## Writes the 60-byte body (+36 with raw IK) at `off`. Returns the new offset.
## `buf` must already be large enough.
static func write_bike_body(buf: PackedByteArray, off: int, s: NetBikeSnapshot) -> int:
	buf.encode_u8(off, s.chunk & 0xFF)
	buf.encode_u16(off + 1, clampi(int(s.local.x / POS_XZ_STEP), 0, 65535))
	buf.encode_u16(off + 3, clampi(roundi((s.local.y - NetProtocol.HEIGHT_MIN) / POS_Y_STEP), 0, 65535))
	buf.encode_u16(off + 5, clampi(int(s.local.z / POS_XZ_STEP), 0, 65535))
	write_quat48(buf, off + 7, s.rot)
	buf.encode_s16(off + 13, clampi(roundi(s.lin_vel.x / VEL_STEP), -32767, 32767))
	buf.encode_s16(off + 15, clampi(roundi(s.lin_vel.y / VEL_STEP), -32767, 32767))
	buf.encode_s16(off + 17, clampi(roundi(s.lin_vel.z / VEL_STEP), -32767, 32767))
	buf.encode_s16(off + 19, clampi(roundi(s.ang_vel.x / ANGVEL_STEP), -32767, 32767))
	buf.encode_s16(off + 21, clampi(roundi(s.ang_vel.y / ANGVEL_STEP), -32767, 32767))
	buf.encode_s16(off + 23, clampi(roundi(s.ang_vel.z / ANGVEL_STEP), -32767, 32767))
	buf.encode_s8(off + 25, clampi(roundi(s.steer / STEER_RANGE * 127.0), -127, 127))
	buf.encode_u8(off + 26, clampi(roundi(s.fork * 255.0), 0, 255))
	buf.encode_u8(off + 27, clampi(roundi(s.shock * 255.0), 0, 255))
	buf.encode_s16(off + 28, clampi(roundi(s.spin_front / SPIN_STEP), -32767, 32767))
	buf.encode_s16(off + 30, clampi(roundi(s.spin_rear / SPIN_STEP), -32767, 32767))
	buf.encode_u8(off + 32, clampi(roundi(s.throttle * 255.0), 0, 255))
	buf.encode_u16(off + 33, clampi(roundi(absf(s.motor_rpm)), 0, 65535))
	buf.encode_u16(off + 35, s.flags & 0xFFFF)
	buf.encode_s8(off + 37, clampi(roundi(s.slip_front / SLIP_RANGE * 127.0), -127, 127))
	buf.encode_s8(off + 38, clampi(roundi(s.slip_rear / SLIP_RANGE * 127.0), -127, 127))
	buf.encode_u8(off + 39, ((s.surf_front & 0xF) << 4) | (s.surf_rear & 0xF))
	buf.encode_u8(off + 40, ((s.crash_reason & 0xF) << 4) | (s.tail_surface & 0xF))
	buf.encode_u8(off + 41, clampi(roundi(s.tail_scrape_speed / SCRAPE_STEP), 0, 255))
	buf.encode_u8(off + 42, clampi(roundi(s.landing_impact / IMPACT_STEP), 0, 255))
	buf.encode_u8(off + 43, s.landing_count & 0xFF)
	buf.encode_s8(off + 44, clampi(roundi(s.wheel_torque / TORQUE_STEP), -127, 127))
	buf.encode_s8(off + 45, clampi(roundi(s.drift_angle / DRIFT_RANGE * 127.0), -127, 127))
	buf.encode_u8(off + 46, s.trick_id & 0xFF)
	buf.encode_u8(off + 47, (s.trick_phase & 3) | ((s.feet_on_pegs & 3) << 2)
			| ((s.hands_on_bars & 3) << 4) | (0x40 if s.has_ik else 0) | (0x80 if s.trick_mirror else 0))
	buf.encode_u8(off + 48, clampi(roundi(s.extension * 255.0), 0, 255))
	buf.encode_s8(off + 49, clampi(roundi(s.leg_out * 127.0), -127, 127))
	buf.encode_s8(off + 50, clampi(roundi(s.rider_offset.x / OFFSET_STEP), -127, 127))
	buf.encode_s8(off + 51, clampi(roundi(s.rider_offset.y / OFFSET_STEP), -127, 127))
	buf.encode_s8(off + 52, clampi(roundi(s.rider_offset.z / OFFSET_STEP), -127, 127))
	# protocol 4: rider controls and state
	buf.encode_u8(off + 53, (clampi(roundi(s.front_brake * 15.0), 0, 15) << 4) | clampi(roundi(s.rear_brake * 15.0), 0, 15))
	buf.encode_s8(off + 54, clampi(roundi(s.body_lat * 127.0), -127, 127))
	buf.encode_s8(off + 55, clampi(roundi(s.body_fore * 127.0), -127, 127))
	buf.encode_s8(off + 56, clampi(roundi(s.steer_input * 127.0), -127, 127))
	buf.encode_u8(off + 57, (clampi(roundi(s.crouch * 3.0), 0, 3) << 6) | (NetProtocol.RC_STUNTING if s.stunting else 0)
			| (NetProtocol.RC_COVERED if s.covered else 0) | (s.kit & 0xF))
	buf.encode_u8(off + 58, clampi(roundi(s.susp_speed / SUSP_SPEED_STEP), 0, 255))
	buf.encode_u8(off + 59, (NetProtocol.RB_GRINDING if s.grinding else 0)
			| ((s.grind_stance & 3) << NetProtocol.RB_GRIND_STANCE_SHIFT)
			| (NetProtocol.RB_GRIND_LEFT if s.grind_left else 0)
			| ((s.stance_id & 7) << NetProtocol.RB_STANCE_SHIFT)
			| (NetProtocol.RB_STANCE_MIRROR if s.stance_mirror else 0))
	off += NetProtocol.BIKE_BODY_SIZE
	if s.has_ik:
		for i: int in NetProtocol.BIKE_IK_TARGETS:
			var p := s.ik[i]
			buf.encode_s16(off, clampi(roundi(p.x / IK_STEP), -32767, 32767))
			buf.encode_s16(off + 2, clampi(roundi(p.y / IK_STEP), -32767, 32767))
			buf.encode_s16(off + 4, clampi(roundi(p.z / IK_STEP), -32767, 32767))
			off += 6
	return off


## Size of the body starting at `off` (60 or 96), or -1 if it does not fit in
## `end` (exclusive) or is malformed. Does not decode.
static func bike_body_size(buf: PackedByteArray, off: int, end: int) -> int:
	if off < 0 or off + NetProtocol.BIKE_BODY_SIZE > end:
		return -1
	var size := NetProtocol.BIKE_BODY_SIZE
	if (buf.decode_u8(off + 47) & 0x40) != 0:
		size += NetProtocol.BIKE_IK_SIZE
	return size if off + size <= end else -1


## Reads a body written by write_bike_body. Caller must have validated the
## size with bike_body_size(). Returns the new offset.
static func read_bike_body(buf: PackedByteArray, off: int, s: NetBikeSnapshot) -> int:
	s.chunk = buf.decode_u8(off)
	s.local = Vector3(
			(buf.decode_u16(off + 1) + 0.5) * POS_XZ_STEP,
			buf.decode_u16(off + 3) * POS_Y_STEP + NetProtocol.HEIGHT_MIN,
			(buf.decode_u16(off + 5) + 0.5) * POS_XZ_STEP)
	s.rot = read_quat48(buf, off + 7)
	s.lin_vel = Vector3(buf.decode_s16(off + 13), buf.decode_s16(off + 15), buf.decode_s16(off + 17)) * VEL_STEP
	s.ang_vel = Vector3(buf.decode_s16(off + 19), buf.decode_s16(off + 21), buf.decode_s16(off + 23)) * ANGVEL_STEP
	s.steer = buf.decode_s8(off + 25) * (STEER_RANGE / 127.0)
	s.fork = buf.decode_u8(off + 26) * (1.0 / 255.0)
	s.shock = buf.decode_u8(off + 27) * (1.0 / 255.0)
	s.spin_front = buf.decode_s16(off + 28) * SPIN_STEP
	s.spin_rear = buf.decode_s16(off + 30) * SPIN_STEP
	s.throttle = buf.decode_u8(off + 32) * (1.0 / 255.0)
	s.motor_rpm = buf.decode_u16(off + 33)
	s.flags = buf.decode_u16(off + 35)
	s.slip_front = buf.decode_s8(off + 37) * (SLIP_RANGE / 127.0)
	s.slip_rear = buf.decode_s8(off + 38) * (SLIP_RANGE / 127.0)
	var surf := buf.decode_u8(off + 39)
	s.surf_front = surf >> 4
	s.surf_rear = surf & 0xF
	var tail := buf.decode_u8(off + 40)
	s.crash_reason = tail >> 4
	s.tail_surface = tail & 0xF
	s.tail_scrape_speed = buf.decode_u8(off + 41) * SCRAPE_STEP
	s.landing_impact = buf.decode_u8(off + 42) * IMPACT_STEP
	s.landing_count = buf.decode_u8(off + 43)
	s.wheel_torque = buf.decode_s8(off + 44) * TORQUE_STEP
	s.drift_angle = buf.decode_s8(off + 45) * (DRIFT_RANGE / 127.0)
	s.trick_id = buf.decode_u8(off + 46)
	var pose := buf.decode_u8(off + 47)
	s.trick_phase = pose & 3
	s.feet_on_pegs = (pose >> 2) & 3
	s.hands_on_bars = (pose >> 4) & 3
	s.has_ik = (pose & 0x40) != 0
	s.trick_mirror = (pose & 0x80) != 0
	s.extension = buf.decode_u8(off + 48) * (1.0 / 255.0)
	s.leg_out = buf.decode_s8(off + 49) * (1.0 / 127.0)
	s.rider_offset = Vector3(buf.decode_s8(off + 50), buf.decode_s8(off + 51), buf.decode_s8(off + 52)) * OFFSET_STEP
	var brakes := buf.decode_u8(off + 53)
	s.front_brake = (brakes >> 4) * (1.0 / 15.0)
	s.rear_brake = (brakes & 0xF) * (1.0 / 15.0)
	s.body_lat = maxi(buf.decode_s8(off + 54), -127) * (1.0 / 127.0)
	s.body_fore = maxi(buf.decode_s8(off + 55), -127) * (1.0 / 127.0)
	s.steer_input = maxi(buf.decode_s8(off + 56), -127) * (1.0 / 127.0)
	var ck := buf.decode_u8(off + 57)
	s.crouch = (ck >> 6) * (1.0 / 3.0)
	s.stunting = (ck & NetProtocol.RC_STUNTING) != 0
	s.covered = (ck & NetProtocol.RC_COVERED) != 0
	s.kit = ck & 0xF
	s.susp_speed = buf.decode_u8(off + 58) * SUSP_SPEED_STEP
	var rb := buf.decode_u8(off + 59)
	s.grinding = (rb & NetProtocol.RB_GRINDING) != 0
	s.grind_stance = (rb >> NetProtocol.RB_GRIND_STANCE_SHIFT) & 3
	s.grind_left = (rb & NetProtocol.RB_GRIND_LEFT) != 0
	s.stance_id = (rb >> NetProtocol.RB_STANCE_SHIFT) & 7
	s.stance_mirror = (rb & NetProtocol.RB_STANCE_MIRROR) != 0
	off += NetProtocol.BIKE_BODY_SIZE
	if s.has_ik:
		for i: int in NetProtocol.BIKE_IK_TARGETS:
			s.ik[i] = Vector3(buf.decode_s16(off), buf.decode_s16(off + 2), buf.decode_s16(off + 4)) * IK_STEP
			off += 6
	return off


## MSG_BIKE_STATE (client -> server): 8-byte header + body. Resizes `buf`.
static func encode_bike_state(buf: PackedByteArray, s: NetBikeSnapshot) -> void:
	buf.resize(NetProtocol.BIKE_STATE_SIZE + (NetProtocol.BIKE_IK_SIZE if s.has_ik else 0))
	buf.encode_u8(0, NetProtocol.PROTOCOL_VERSION)
	buf.encode_u8(1, NetProtocol.MSG_BIKE_STATE)
	buf.encode_u16(2, s.seq & 0xFFFF)
	buf.encode_u32(4, s.time_ms & 0xFFFFFFFF)
	write_bike_body(buf, NetProtocol.BIKE_STATE_HEADER, s)


## False when the packet is not a well-formed MSG_BIKE_STATE of exactly the
## right length.
static func decode_bike_state(buf: PackedByteArray, s: NetBikeSnapshot) -> bool:
	var n := buf.size()
	if n < NetProtocol.BIKE_STATE_SIZE:
		return false
	if buf.decode_u8(0) != NetProtocol.PROTOCOL_VERSION or buf.decode_u8(1) != NetProtocol.MSG_BIKE_STATE:
		return false
	var body := bike_body_size(buf, NetProtocol.BIKE_STATE_HEADER, n)
	if body < 0 or NetProtocol.BIKE_STATE_HEADER + body != n:
		return false
	s.seq = buf.decode_u16(2)
	s.time_ms = buf.decode_u32(4)
	read_bike_body(buf, NetProtocol.BIKE_STATE_HEADER, s)
	return true


# --- smallest-three quaternion, 48 bits --------------------------------------
# Drop the largest-magnitude component (sign folded so it is positive), store
# the other three as 15-bit values over [-1/sqrt2, 1/sqrt2]. The 2-bit index
# of the dropped component rides in bit 15 of the first two words.

static func write_quat48(buf: PackedByteArray, off: int, q: Quaternion) -> void:
	var qx := q.x
	var qy := q.y
	var qz := q.z
	var qw := q.w
	var ax := absf(qx)
	var ay := absf(qy)
	var az := absf(qz)
	var aw := absf(qw)
	var idx := 3
	var largest := aw
	if ax > largest:
		idx = 0
		largest = ax
	if ay > largest:
		idx = 1
		largest = ay
	if az > largest:
		idx = 2
		largest = az
	if largest < 0.000001:          # degenerate input: identity
		idx = 3
		qx = 0.0; qy = 0.0; qz = 0.0; qw = 1.0
	var a: float
	var b: float
	var c: float
	var sgn: float
	match idx:
		0:
			sgn = -1.0 if qx < 0.0 else 1.0
			a = qy; b = qz; c = qw
		1:
			sgn = -1.0 if qy < 0.0 else 1.0
			a = qx; b = qz; c = qw
		2:
			sgn = -1.0 if qz < 0.0 else 1.0
			a = qx; b = qy; c = qw
		_:
			sgn = -1.0 if qw < 0.0 else 1.0
			a = qx; b = qy; c = qz
	# Normalise by the true length so a slightly denormalised input still fits.
	var inv := sgn / sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
	var k := QUAT_SCALE * 0.5
	var ia := clampi(roundi((a * inv / _SQRT1_2 + 1.0) * k), 0, 32767)
	var ib := clampi(roundi((b * inv / _SQRT1_2 + 1.0) * k), 0, 32767)
	var ic := clampi(roundi((c * inv / _SQRT1_2 + 1.0) * k), 0, 32767)
	buf.encode_u16(off, ia | ((idx & 1) << 15))
	buf.encode_u16(off + 2, ib | ((idx >> 1) << 15))
	buf.encode_u16(off + 4, ic)


static func read_quat48(buf: PackedByteArray, off: int) -> Quaternion:
	var w0 := buf.decode_u16(off)
	var w1 := buf.decode_u16(off + 2)
	var w2 := buf.decode_u16(off + 4) & 0x7FFF
	var idx := (w0 >> 15) | ((w1 >> 15) << 1)
	var k := 2.0 / QUAT_SCALE
	var a := ((w0 & 0x7FFF) * k - 1.0) * _SQRT1_2
	var b := ((w1 & 0x7FFF) * k - 1.0) * _SQRT1_2
	var c := (w2 * k - 1.0) * _SQRT1_2
	var d := sqrt(maxf(0.0, 1.0 - a * a - b * b - c * c))
	var q: Quaternion
	match idx:
		0: q = Quaternion(d, a, b, c)
		1: q = Quaternion(a, d, b, c)
		2: q = Quaternion(a, b, d, c)
		_: q = Quaternion(a, b, c, d)
	return q.normalized()


# ================================================================== batches ==

## Starts a batch packet (MSG_BIKE_BATCH / MSG_NPC_BATCH / MSG_RADAR): 9-byte
## header with count 0. Append records with append_array(), then set_batch_count().
static func begin_batch(buf: PackedByteArray, type: int, seq: int, time_ms: int) -> void:
	buf.resize(NetProtocol.BATCH_HEADER)
	buf.encode_u8(0, NetProtocol.PROTOCOL_VERSION)
	buf.encode_u8(1, type)
	buf.encode_u16(2, seq & 0xFFFF)
	buf.encode_u32(4, time_ms & 0xFFFFFFFF)
	buf.encode_u8(8, 0)


static func set_batch_count(buf: PackedByteArray, count: int) -> void:
	buf.encode_u8(8, count)


## Validates a batch header. Returns the record count or -1.
static func batch_count(buf: PackedByteArray, type: int) -> int:
	if buf.size() < NetProtocol.BATCH_HEADER or buf.size() > NetProtocol.MAX_PAYLOAD + 64:
		return -1
	if buf.decode_u8(0) != NetProtocol.PROTOCOL_VERSION or buf.decode_u8(1) != type:
		return -1
	return buf.decode_u8(8)


static func batch_seq(buf: PackedByteArray) -> int:
	return buf.decode_u16(2)


static func batch_time(buf: PackedByteArray) -> int:
	return buf.decode_u32(4)


## Builds a relay record: [id u16][age i16][body] from the raw body bytes of a
## received MSG_BIKE_STATE (no re-quantisation). `rec` is resized.
static func make_bike_record(rec: PackedByteArray, id: int, state_packet: PackedByteArray) -> void:
	var body := state_packet.size() - NetProtocol.BIKE_STATE_HEADER
	rec.resize(NetProtocol.BIKE_RECORD_PREFIX)
	rec.encode_u16(0, id)
	rec.encode_s16(2, 0)
	rec.append_array(state_packet.slice(NetProtocol.BIKE_STATE_HEADER, NetProtocol.BIKE_STATE_HEADER + body))


## Encodes a record from a snapshot (tests, server-side bots).
static func encode_bike_record(rec: PackedByteArray, id: int, age_ms: int, s: NetBikeSnapshot) -> void:
	rec.resize(NetProtocol.BIKE_RECORD_SIZE + (NetProtocol.BIKE_IK_SIZE if s.has_ik else 0))
	rec.encode_u16(0, id)
	rec.encode_s16(2, clampi(age_ms, -32767, 32767))
	write_bike_body(rec, NetProtocol.BIKE_RECORD_PREFIX, s)


## Reads the record at `off` of a MSG_BIKE_BATCH. Returns the next offset, or
## -1 when the record is truncated. `out_id[0]` receives the entity id;
## s.time_ms = batch time - age.
static func read_bike_record(buf: PackedByteArray, off: int, batch_time_ms: int, s: NetBikeSnapshot, out_id: PackedInt32Array) -> int:
	var n := buf.size()
	if off + NetProtocol.BIKE_RECORD_PREFIX > n:
		return -1
	var body := bike_body_size(buf, off + NetProtocol.BIKE_RECORD_PREFIX, n)
	if body < 0:
		return -1
	out_id[0] = buf.decode_u16(off)
	s.time_ms = (batch_time_ms - buf.decode_s16(off + 2)) & 0xFFFFFFFF
	s.seq = 0
	return read_bike_body(buf, off + NetProtocol.BIKE_RECORD_PREFIX, s)


# ====================================================================== NPC ==
# 19-byte record:
#   0 u16 id | 2 u8 type | 3 u8 flags | 4 u8 chunk | 5 u16 lx | 7 u16 ly |
#   9 u16 lz | 11 u16 yaw | 13 i8 pitch | 14 i8 roll | 15 i16 speed |
#   17 i8 steer | 18 u8 state

static func write_npc_record(rec: PackedByteArray, off: int, id: int, type: int, flags: int,
		gx: float, gy: float, gz: float, yaw: float, pitch: float, roll: float,
		speed: float, steer: float, state: int) -> void:
	var fx := clampf((gx - NetProtocol.WORLD_MIN) / NetProtocol.CHUNK_SIZE, 0.0, 15.99999)
	var fz := clampf((gz - NetProtocol.WORLD_MIN) / NetProtocol.CHUNK_SIZE, 0.0, 15.99999)
	var cx := int(fx)
	var cz := int(fz)
	rec.encode_u16(off, id)
	rec.encode_u8(off + 2, type & 0xFF)
	rec.encode_u8(off + 3, flags & 0xFF)
	rec.encode_u8(off + 4, cz * 16 + cx)
	rec.encode_u16(off + 5, clampi(int((fx - cx) * 65536.0), 0, 65535))
	rec.encode_u16(off + 7, clampi(roundi((gy - NetProtocol.HEIGHT_MIN) / POS_Y_STEP), 0, 65535))
	rec.encode_u16(off + 9, clampi(int((fz - cz) * 65536.0), 0, 65535))
	rec.encode_u16(off + 11, roundi(fposmod(yaw, TAU) / NPC_YAW_STEP) & 0xFFFF)
	rec.encode_s8(off + 13, clampi(roundi(pitch / NPC_TILT_RANGE * 127.0), -127, 127))
	rec.encode_s8(off + 14, clampi(roundi(roll / NPC_TILT_RANGE * 127.0), -127, 127))
	rec.encode_s16(off + 15, clampi(roundi(speed / NPC_SPEED_STEP), -32767, 32767))
	rec.encode_s8(off + 17, clampi(roundi(steer / STEER_RANGE * 127.0), -127, 127))
	rec.encode_u8(off + 18, state & 0xFF)


## Caller guarantees off + NPC_RECORD_SIZE <= buf.size().
static func read_npc_record(buf: PackedByteArray, off: int, s: NetNpcState) -> void:
	s.id = buf.decode_u16(off)
	s.type = buf.decode_u8(off + 2)
	s.flags = buf.decode_u8(off + 3)
	s.chunk = buf.decode_u8(off + 4)
	s.local = Vector3(
			(buf.decode_u16(off + 5) + 0.5) * POS_XZ_STEP,
			buf.decode_u16(off + 7) * POS_Y_STEP + NetProtocol.HEIGHT_MIN,
			(buf.decode_u16(off + 9) + 0.5) * POS_XZ_STEP)
	s.yaw = buf.decode_u16(off + 11) * NPC_YAW_STEP
	s.pitch = buf.decode_s8(off + 13) * (NPC_TILT_RANGE / 127.0)
	s.roll = buf.decode_s8(off + 14) * (NPC_TILT_RANGE / 127.0)
	s.speed = buf.decode_s16(off + 15) * NPC_SPEED_STEP
	s.steer = buf.decode_s8(off + 17) * (STEER_RANGE / 127.0)
	s.state = buf.decode_u8(off + 18)


## Global x/z straight from a record (server ingest of agent batches).
static func npc_record_gx(buf: PackedByteArray, off: int) -> float:
	return NetProtocol.WORLD_MIN + (buf.decode_u8(off + 4) & 15) * NetProtocol.CHUNK_SIZE \
			+ (buf.decode_u16(off + 5) + 0.5) * POS_XZ_STEP


static func npc_record_gz(buf: PackedByteArray, off: int) -> float:
	return NetProtocol.WORLD_MIN + (buf.decode_u8(off + 4) >> 4) * NetProtocol.CHUNK_SIZE \
			+ (buf.decode_u16(off + 9) + 0.5) * POS_XZ_STEP


# ==================================================================== radar ==
# 9-byte record: 0 u16 id | 2 u8 chunk | 3 u16 lx | 5 u16 lz | 7 u8 yaw | 8 u8 info
# info = heat (low 3 bits) | role << 3 | flags (bit 6 airborne, bit 7 crashed)

static func write_radar_record(rec: PackedByteArray, off: int, id: int, gx: float, gz: float, yaw: float, info: int) -> void:
	var fx := clampf((gx - NetProtocol.WORLD_MIN) / NetProtocol.CHUNK_SIZE, 0.0, 15.99999)
	var fz := clampf((gz - NetProtocol.WORLD_MIN) / NetProtocol.CHUNK_SIZE, 0.0, 15.99999)
	var cx := int(fx)
	var cz := int(fz)
	rec.encode_u16(off, id)
	rec.encode_u8(off + 2, cz * 16 + cx)
	rec.encode_u16(off + 3, clampi(int((fx - cx) * 65536.0), 0, 65535))
	rec.encode_u16(off + 5, clampi(int((fz - cz) * 65536.0), 0, 65535))
	rec.encode_u8(off + 7, roundi(fposmod(yaw, TAU) / TAU * 256.0) & 0xFF)
	rec.encode_u8(off + 8, info & 0xFF)


# ============================================================= ping / pong ==
# PING: ver, type, u32 client_ticks_ms                     (6 bytes)
# PONG: ver, type, u32 client_ticks_ms echo, u32 server_ms (10 bytes)

static func encode_ping(buf: PackedByteArray, client_ms: int) -> void:
	buf.resize(6)
	buf.encode_u8(0, NetProtocol.PROTOCOL_VERSION)
	buf.encode_u8(1, NetProtocol.MSG_PING)
	buf.encode_u32(2, client_ms & 0xFFFFFFFF)


static func encode_pong(buf: PackedByteArray, client_ms: int, server_ms: int) -> void:
	buf.resize(10)
	buf.encode_u8(0, NetProtocol.PROTOCOL_VERSION)
	buf.encode_u8(1, NetProtocol.MSG_PONG)
	buf.encode_u32(2, client_ms & 0xFFFFFFFF)
	buf.encode_u32(6, server_ms & 0xFFFFFFFF)


# ================================================================== helpers ==

## Signed difference a - b of two u16 sequence numbers (wrap-aware).
static func seq_diff(a: int, b: int) -> int:
	var d := (a - b) & 0xFFFF
	return d - 0x10000 if d >= 0x8000 else d


## Signed difference a - b of two u32 millisecond stamps (wrap-aware).
static func time_diff(a: int, b: int) -> int:
	var d := (a - b) & 0xFFFFFFFF
	return d - 0x100000000 if d >= 0x80000000 else d


## Yaw (Godot convention) of a rotation's forward (-Z) axis.
static func yaw_of(q: Quaternion) -> float:
	var f := q * Vector3.FORWARD
	return atan2(-f.x, -f.z)

class_name NetMessages
extends RefCounted
## Encoders / decoders for the reliable (low-rate) messages. Decoders take an
## untrusted packet and return a Dictionary, or an empty Dictionary when the
## packet is malformed, oversized or has trailing bytes. Layouts: docs/NETWORK.md 5.

const P := preload("res://net/net_protocol.gd")


static func _begin(type: int) -> StreamPeerBuffer:
	var w := StreamPeerBuffer.new()
	w.big_endian = false
	w.put_u8(P.PROTOCOL_VERSION)
	w.put_u8(type)
	return w


static func _put_str8(w: StreamPeerBuffer, s: String, max_bytes: int) -> void:
	var b := clamp_utf8(s, mini(max_bytes, 255))
	w.put_u8(b.size())
	if b.size() > 0:
		w.put_data(b)


static func _put_str16(w: StreamPeerBuffer, s: String, max_bytes: int) -> void:
	var b := clamp_utf8(s, mini(max_bytes, 65535))
	w.put_u16(b.size())
	if b.size() > 0:
		w.put_data(b)


## UTF-8 bytes of `s`, truncated on a character boundary to `max_bytes`.
static func clamp_utf8(s: String, max_bytes: int) -> PackedByteArray:
	var b := s.to_utf8_buffer()
	while b.size() > max_bytes:
		s = s.substr(0, mini(s.length() - 1, max_bytes))
		b = s.to_utf8_buffer()
	return b


## Message type of a packet, or -1 if it is too short / too long / has the
## wrong protocol byte. `version_out[0]` receives byte 0 when given.
static func peek_type(buf: PackedByteArray, version_out: PackedInt32Array = PackedInt32Array()) -> int:
	var n := buf.size()
	if n < P.HEADER_SIZE or n > P.MAX_RELIABLE_PACKET:
		return -1
	if version_out.size() > 0:
		version_out[0] = buf.decode_u8(0)
	return buf.decode_u8(1)


static func _reader(buf: PackedByteArray) -> NetReader:
	return NetReader.new(buf, P.HEADER_SIZE)


static func _done(r: NetReader, d: Dictionary) -> Dictionary:
	return d if r.ok and r.at_end() else {}


# ---------------------------------------------------------------- HELLO -----
# magic u32 | proto u8 | role u8 | game_version str8 | name str8 | bike_id str8
# | spec_hash u32 | spec_json str16 | mode u8 (P.MODE_*) | tier u8 (0 unknown,
# 1..4) | level u8 (0 unknown, 1..50) | title u8 (P.TITLE_IDS index, 0 none) |
# uid 16 bytes (the client's random player id; all zero = anonymous)
# `extra` keys (all optional): tier, level, title (index), uid (PackedByteArray, 16).
# (proto is repeated in the body so a version-mismatched peer can still be
# told why it is rejected: byte 0 of *this* message is not checked first.)

static func encode_hello(proto: int, game_version: String, role: int, name: String,
		bike_id: String, spec_json: String, mode: int = 0, extra: Dictionary = {}) -> PackedByteArray:
	var w := _begin(P.MSG_HELLO)
	w.put_u32(P.HELLO_MAGIC)
	w.put_u8(proto)
	w.put_u8(role)
	_put_str8(w, game_version, P.MAX_VERSION_BYTES)
	_put_str8(w, name, P.MAX_NAME_BYTES)
	_put_str8(w, bike_id, P.MAX_BIKE_ID_BYTES)
	w.put_u32(spec_hash(spec_json))
	_put_str16(w, spec_json, P.MAX_SPEC_BYTES)
	w.put_u8(mode)
	w.put_u8(clampi(int(extra.get("tier", 0)), 0, P.MAX_BIKE_TIER))
	w.put_u8(clampi(int(extra.get("level", 0)), 0, P.MAX_LEVEL))
	w.put_u8(clampi(int(extra.get("title", 0)), 0, P.TITLE_IDS.size() - 1))
	w.put_data(uid_bytes(extra.get("uid")))
	return w.data_array


## Exactly PLAYER_UID_BYTES bytes: `uid` when it is a PackedByteArray of that
## size, else all zero (anonymous).
static func uid_bytes(uid: Variant) -> PackedByteArray:
	if typeof(uid) == TYPE_PACKED_BYTE_ARRAY and (uid as PackedByteArray).size() == P.PLAYER_UID_BYTES:
		return uid
	var z := PackedByteArray()
	z.resize(P.PLAYER_UID_BYTES)
	return z


## True when the id is all zero: the player asked for no persistence.
static func uid_is_anonymous(uid: PackedByteArray) -> bool:
	for b: int in uid:
		if b != 0:
			return false
	return true


static func decode_hello(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	if r.u32() != P.HELLO_MAGIC:
		return {}
	var d := {
		"proto": r.u8(), "role": r.u8(),
		"game_version": r.str8(P.MAX_VERSION_BYTES),
		"name": NetReader.sanitize(r.str8(P.MAX_NAME_BYTES), P.MAX_NAME_BYTES),
		"bike_id": NetReader.sanitize(r.str8(P.MAX_BIKE_ID_BYTES), P.MAX_BIKE_ID_BYTES),
		"spec_hash": r.u32(), "spec_json": r.str16(P.MAX_SPEC_BYTES), "mode": r.u8(),
		"tier": r.u8(), "level": r.u8(), "title": r.u8(), "uid": r.bytes(P.PLAYER_UID_BYTES),
	}
	if int(d.mode) >= P.MODE_COUNT or int(d.tier) > P.MAX_BIKE_TIER or int(d.level) > P.MAX_LEVEL \
			or int(d.title) >= P.TITLE_IDS.size():
		return {}
	return _done(r, d)


static func spec_hash(spec_json: String) -> int:
	return spec_json.hash() & 0xFFFFFFFF


## JSON text of a spec Dictionary (EBikeBody3D.get_spec() / Garage.build_spec()),
## "" when it would not fit.
static func spec_to_json(spec: Dictionary) -> String:
	if spec.is_empty():
		return ""
	var s := JSON.stringify(spec)
	return s if s.to_utf8_buffer().size() <= P.MAX_SPEC_BYTES else ""


## Parses and validates a received spec: must be a JSON object, nesting <= 4,
## only numbers / strings / bools / dictionaries. {} when invalid or empty.
static func spec_from_json(text: String) -> Dictionary:
	if text.is_empty() or text.length() > P.MAX_SPEC_BYTES:
		return {}
	var j := JSON.new()
	if j.parse(text) != OK or typeof(j.data) != TYPE_DICTIONARY:
		return {}
	return j.data if _spec_ok(j.data, 0) else {}


static func _spec_ok(v: Variant, depth: int) -> bool:
	match typeof(v):
		TYPE_FLOAT, TYPE_INT, TYPE_BOOL:
			return true
		TYPE_STRING:
			return (v as String).length() <= 64
		TYPE_DICTIONARY:
			if depth >= 4 or (v as Dictionary).size() > 64:
				return false
			for k: Variant in v:
				if typeof(k) != TYPE_STRING or not _spec_ok(v[k], depth + 1):
					return false
			return true
	return false


# -------------------------------------------------------------- WELCOME -----
# player_id u16 | max_players u8 | tick_hz u8 | npc_hz u8 | world_seed u32 |
# server_ms u32 | server_name str8 | game_version str8 | world(11) |
# roster_count u8 | roster entries | map_id str8 ("" = no map: demo population
# or lobby) | map_state u8 (P.MAP_*) | picker_id u16 (lobby: who chooses, 0 =
# nobody yet; loaded: 0) | default_map str8 | map_count u8 (<= MAX_MAPS) | map ids str8...
# `map` keys (all optional): state, picker, default, maps (Array of String).

static func encode_welcome(player_id: int, max_players: int, tick_hz: int, npc_hz: int,
		world_seed: int, server_ms: int, server_name: String, game_version: String,
		world: Dictionary, roster: Array, map_id: String = "", map: Dictionary = {}) -> PackedByteArray:
	var w := _begin(P.MSG_WELCOME)
	w.put_u16(player_id)
	w.put_u8(max_players)
	w.put_u8(tick_hz)
	w.put_u8(npc_hz)
	w.put_u32(world_seed)
	w.put_u32(server_ms & 0xFFFFFFFF)
	_put_str8(w, server_name, P.MAX_SERVER_NAME_BYTES)
	_put_str8(w, game_version, P.MAX_VERSION_BYTES)
	_put_world(w, world)
	w.put_u8(mini(roster.size(), 255))
	for i: int in mini(roster.size(), 255):
		_put_roster_entry(w, roster[i])
	_put_str8(w, map_id, P.MAX_MAP_ID_BYTES)
	w.put_u8(clampi(int(map.get("state", P.MAP_LOADED)), 0, 1))
	w.put_u16(int(map.get("picker", 0)))
	_put_str8(w, str(map.get("default", "")), P.MAX_MAP_ID_BYTES)
	var maps: Array = map.get("maps", [])
	var nm := mini(maps.size(), P.MAX_MAPS)
	w.put_u8(nm)
	for i: int in nm:
		_put_str8(w, str(maps[i]), P.MAX_MAP_ID_BYTES)
	return w.data_array


static func decode_welcome(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {
		"player_id": r.u16(), "max_players": r.u8(), "tick_hz": r.u8(), "npc_hz": r.u8(),
		"world_seed": r.u32(), "server_ms": r.u32(),
		"server_name": NetReader.sanitize(r.str8(P.MAX_SERVER_NAME_BYTES), P.MAX_SERVER_NAME_BYTES),
		"game_version": r.str8(P.MAX_VERSION_BYTES),
		"world": _get_world(r),
	}
	var n := r.u8()
	var roster: Array = []
	for i: int in n:
		if not r.ok:
			break
		roster.append(_get_roster_entry(r))
	d["roster"] = roster
	d["map_id"] = NetReader.sanitize(r.str8(P.MAX_MAP_ID_BYTES), P.MAX_MAP_ID_BYTES)
	d["map_state"] = r.u8()
	d["picker"] = r.u16()
	d["default_map"] = NetReader.sanitize(r.str8(P.MAX_MAP_ID_BYTES), P.MAX_MAP_ID_BYTES)
	var nm := r.u8()
	if int(d["map_state"]) > P.MAP_LOADED or nm > P.MAX_MAPS:
		return {}
	var maps := PackedStringArray()
	for i: int in nm:
		if not r.ok:
			break
		maps.append(NetReader.sanitize(r.str8(P.MAX_MAP_ID_BYTES), P.MAX_MAP_ID_BYTES))
	d["maps"] = maps
	return _done(r, d)


# roster entry: id u16 | role u8 | heat u8 | spec_hash u32 | name str8 | bike_id str8 | mode u8
# | level u8 (0 unknown) | title u8 (P.TITLE_IDS index)
static func _put_roster_entry(w: StreamPeerBuffer, e: Dictionary) -> void:
	w.put_u16(e.get("id", 0))
	w.put_u8(e.get("role", 0))
	w.put_u8(e.get("heat", 0))
	w.put_u32(e.get("spec_hash", 0))
	_put_str8(w, e.get("name", ""), P.MAX_NAME_BYTES)
	_put_str8(w, e.get("bike_id", ""), P.MAX_BIKE_ID_BYTES)
	w.put_u8(clampi(int(e.get("mode", 0)), 0, P.MODE_COUNT - 1))
	w.put_u8(clampi(int(e.get("level", 0)), 0, P.MAX_LEVEL))
	w.put_u8(clampi(int(e.get("title", 0)), 0, P.TITLE_IDS.size() - 1))


static func _get_roster_entry(r: NetReader) -> Dictionary:
	var e := {
		"id": r.u16(), "role": r.u8(), "heat": r.u8(), "spec_hash": r.u32(),
		"name": NetReader.sanitize(r.str8(P.MAX_NAME_BYTES), P.MAX_NAME_BYTES),
		"bike_id": NetReader.sanitize(r.str8(P.MAX_BIKE_ID_BYTES), P.MAX_BIKE_ID_BYTES),
		"mode": r.u8(), "level": r.u8(), "title": r.u8(),
	}
	if int(e.mode) >= P.MODE_COUNT or int(e.level) > P.MAX_LEVEL or int(e.title) >= P.TITLE_IDS.size():
		r.ok = false               # unknown handling mode / level / title: the whole message is malformed
	return e


# world block (11 bytes): time_of_day f32 (s since midnight) | day_rate f32
# (game s per real s) | weather u8 | rain u8 (0..255) | wetness u8 (0..255)
static func _put_world(w: StreamPeerBuffer, d: Dictionary) -> void:
	w.put_float(d.get("time_of_day", 43200.0))
	w.put_float(d.get("day_rate", 0.0))
	w.put_u8(d.get("weather", 0))
	w.put_u8(clampi(roundi(float(d.get("rain", 0.0)) * 255.0), 0, 255))
	w.put_u8(clampi(roundi(float(d.get("wetness", 0.0)) * 255.0), 0, 255))


static func _get_world(r: NetReader) -> Dictionary:
	return {
		"time_of_day": clampf(r.f32(), 0.0, 86400.0), "day_rate": clampf(r.f32(), 0.0, 3600.0),
		"weather": r.u8(), "rain": r.u8() / 255.0, "wetness": r.u8() / 255.0,
	}


static func encode_world_state(server_ms: int, world: Dictionary) -> PackedByteArray:
	var w := _begin(P.MSG_WORLD_STATE)
	w.put_u32(server_ms & 0xFFFFFFFF)
	_put_world(w, world)
	return w.data_array


static func decode_world_state(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var ms := r.u32()
	var d := _get_world(r)
	d["server_ms"] = ms
	return _done(r, d)


# ------------------------------------------------ REJECT / NOTICE / LEAVE ---

static func encode_reject(reason: int, text: String) -> PackedByteArray:
	var w := _begin(P.MSG_REJECT)
	w.put_u8(reason)
	w.put_u8(P.PROTOCOL_VERSION)
	_put_str8(w, text, P.MAX_REASON_BYTES)
	return w.data_array


static func decode_reject(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"reason": r.u8(), "server_proto": r.u8(),
		"text": NetReader.sanitize(r.str8(P.MAX_REASON_BYTES), P.MAX_REASON_BYTES)}
	return _done(r, d)


static func encode_notice(kind: int, text: String) -> PackedByteArray:
	var w := _begin(P.MSG_NOTICE)
	w.put_u8(kind)
	_put_str8(w, text, P.MAX_REASON_BYTES)
	return w.data_array


static func decode_notice(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"kind": r.u8(), "text": NetReader.sanitize(r.str8(P.MAX_REASON_BYTES), P.MAX_REASON_BYTES)}
	return _done(r, d)


static func encode_player_join(entry: Dictionary) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_JOIN)
	_put_roster_entry(w, entry)
	return w.data_array


static func decode_player_join(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	return _done(r, _get_roster_entry(r))


static func encode_player_leave(id: int, reason: int) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_LEAVE)
	w.put_u16(id)
	w.put_u8(reason)
	return w.data_array


static func decode_player_leave(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	return _done(r, {"id": r.u16(), "reason": r.u8()})


# -------------------------------------------------------------- LOADOUT -----
# C>S: bike_id str8 | spec_hash u32 | spec_json str16 | tier u8 (0 unknown, 1..4)
# S>C: player_id u16 | bike_id str8 | spec_hash u32 | spec_json str16

static func encode_loadout(bike_id: String, spec_json: String, tier: int = 0) -> PackedByteArray:
	var w := _begin(P.MSG_LOADOUT)
	_put_str8(w, bike_id, P.MAX_BIKE_ID_BYTES)
	w.put_u32(spec_hash(spec_json))
	_put_str16(w, spec_json, P.MAX_SPEC_BYTES)
	w.put_u8(clampi(tier, 0, P.MAX_BIKE_TIER))
	return w.data_array


static func decode_loadout(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"bike_id": NetReader.sanitize(r.str8(P.MAX_BIKE_ID_BYTES), P.MAX_BIKE_ID_BYTES),
		"spec_hash": r.u32(), "spec_json": r.str16(P.MAX_SPEC_BYTES), "tier": r.u8()}
	if int(d.tier) > P.MAX_BIKE_TIER:
		return {}
	return _done(r, d)


static func encode_player_loadout(id: int, bike_id: String, spec_json: String) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_LOADOUT)
	w.put_u16(id)
	_put_str8(w, bike_id, P.MAX_BIKE_ID_BYTES)
	w.put_u32(spec_hash(spec_json))
	_put_str16(w, spec_json, P.MAX_SPEC_BYTES)
	return w.data_array


static func decode_player_loadout(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"id": r.u16(),
		"bike_id": NetReader.sanitize(r.str8(P.MAX_BIKE_ID_BYTES), P.MAX_BIKE_ID_BYTES),
		"spec_hash": r.u32(), "spec_json": r.str16(P.MAX_SPEC_BYTES)}
	return _done(r, d)


# ------------------------------------------------- COMBO / LEADERBOARD ------
# COMBO_BANKED C>S (protocol 4: the banked combo SUMMARY the server validates):
# xp u32 | cash u32 | duration u16 (0.1 s, first stunt to banking, saturating) |
# mode u8 (P.MODE_*) | n u8 (1..MAX_COMBO_STUNTS) | n x stunt u8 (P.STUNT_IDS index)
# Exact length 14 + n. The fields are StuntScorer.combo_summary's xp, cash,
# duration, mode_tag and stunt_ids (catalog ids in the order performed,
# bonuses last). An id that is not in P.STUNT_IDS cannot be encoded: it is
# written as STUNT_UNKNOWN and the server refuses the packet as malformed.

static func encode_combo_banked(xp: int, cash: int, duration_s: float, mode: int, stunt_ids: Array) -> PackedByteArray:
	var w := _begin(P.MSG_COMBO_BANKED)
	w.put_u32(clampi(xp, 0, 0xFFFFFFFF))
	w.put_u32(clampi(cash, 0, 0xFFFFFFFF))
	w.put_u16(clampi(roundi(duration_s * 10.0), 0, 65535))
	w.put_u8(clampi(mode, 0, P.MODE_COUNT - 1))
	var n := mini(stunt_ids.size(), P.MAX_COMBO_STUNTS)
	w.put_u8(n)
	for i: int in n:
		w.put_u8(P.stunt_to_id(StringName(str(stunt_ids[i]))))
	return w.data_array


## { xp, cash, duration_s, mode, stunt_ids: Array[StringName] }, {} when malformed
## (wrong length, no stunt, too many, an id outside P.STUNT_IDS, bad mode).
static func decode_combo_banked(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"xp": r.u32(), "cash": r.u32(), "duration_s": r.u16() * 0.1, "mode": r.u8()}
	var n := r.u8()
	if not r.ok or int(d.mode) >= P.MODE_COUNT or n < 1 or n > P.MAX_COMBO_STUNTS or r.remaining() != n:
		return {}
	var ids: Array[StringName] = []
	for i: int in n:
		var id := r.u8()
		if id >= P.STUNT_IDS.size():
			return {}
		ids.append(P.STUNT_IDS[id])
	d["stunt_ids"] = ids
	return _done(r, d)


# PLAYER_INFO (name-tag data)  C>S: level u8 (0 unknown, 1..MAX_LEVEL) | title u8 (P.TITLE_IDS index)
#                              S>C: player_id u16 | level u8 | title u8
static func encode_player_info(level: int, title: int) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_INFO)
	w.put_u8(clampi(level, 0, P.MAX_LEVEL))
	w.put_u8(clampi(title, 0, P.TITLE_IDS.size() - 1))
	return w.data_array


static func decode_player_info_c2s(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"level": r.u8(), "title": r.u8()}
	if int(d.level) > P.MAX_LEVEL or int(d.title) >= P.TITLE_IDS.size():
		return {}
	return _done(r, d)


static func encode_player_info_relay(player_id: int, level: int, title: int) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_INFO)
	w.put_u16(player_id)
	w.put_u8(clampi(level, 0, P.MAX_LEVEL))
	w.put_u8(clampi(title, 0, P.TITLE_IDS.size() - 1))
	return w.data_array


static func decode_player_info_s2c(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"id": r.u16(), "level": r.u8(), "title": r.u8()}
	if int(d.level) > P.MAX_LEVEL or int(d.title) >= P.TITLE_IDS.size():
		return {}
	return _done(r, d)


# PROGRESSION S>C (41 bytes): the server's ledger of the receiving player id.
# flags u8 (bit 0 persisted: the id is not anonymous; bit 1 first visit) |
# xp u32 | level u8 | cash u32 (cash earned in validated combos) | combos u32 |
# best_combo u32 (XP) | mastery_xp 4 x u32 (street_balance, mx_air,
# freestyle_leg, rail_spot) | flagship_xp u32 | titles u8 (bit i = P.TITLE_IDS[i] unlocked)
# `p` keys: persisted, first_visit, xp, level, cash, combos, best_combo,
# mastery (Array of 4 ints), flagship_xp, titles (bit mask).
const PROGRESSION_SIZE := 41

static func encode_progression(p: Dictionary) -> PackedByteArray:
	var w := _begin(P.MSG_PROGRESSION)
	w.put_u8((1 if bool(p.get("persisted", false)) else 0) | (2 if bool(p.get("first_visit", false)) else 0))
	w.put_u32(clampi(int(p.get("xp", 0)), 0, 0xFFFFFFFF))
	w.put_u8(clampi(int(p.get("level", 1)), 1, P.MAX_LEVEL))
	w.put_u32(clampi(int(p.get("cash", 0)), 0, 0xFFFFFFFF))
	w.put_u32(clampi(int(p.get("combos", 0)), 0, 0xFFFFFFFF))
	w.put_u32(clampi(int(p.get("best_combo", 0)), 0, 0xFFFFFFFF))
	var m: Array = p.get("mastery", [])
	for i: int in P.MASTERY_TRACKS:
		w.put_u32(clampi(int(m[i]) if i < m.size() else 0, 0, 0xFFFFFFFF))
	w.put_u32(clampi(int(p.get("flagship_xp", 0)), 0, 0xFFFFFFFF))
	w.put_u8(int(p.get("titles", 0)) & ((1 << P.TITLE_IDS.size()) - 2))
	return w.data_array


static func decode_progression(buf: PackedByteArray) -> Dictionary:
	if buf.size() != PROGRESSION_SIZE:
		return {}
	var r := _reader(buf)
	var flags := r.u8()
	var d := {"persisted": (flags & 1) != 0, "first_visit": (flags & 2) != 0, "xp": r.u32(), "level": r.u8(),
		"cash": r.u32(), "combos": r.u32(), "best_combo": r.u32()}
	var m: Array[int] = []
	for i: int in P.MASTERY_TRACKS:
		m.append(r.u32())
	d["mastery"] = m
	d["flagship_xp"] = r.u32()
	d["titles"] = r.u8()
	if (flags & ~3) != 0 or int(d.level) < 1 or int(d.level) > P.MAX_LEVEL \
			or (int(d.titles) & ~((1 << P.TITLE_IDS.size()) - 2)) != 0:
		return {}
	return _done(r, d)


# LEADERBOARD S>C: board str8 | count u8 | (rank order) name str8, value u32, player_id u16
static func encode_leaderboard(board: String, entries: Array) -> PackedByteArray:
	var w := _begin(P.MSG_LEADERBOARD)
	_put_str8(w, board, 32)
	var n := mini(entries.size(), P.MAX_LEADERBOARD_ENTRIES)
	w.put_u8(n)
	for i: int in n:
		var e: Dictionary = entries[i]
		_put_str8(w, e.get("name", ""), P.MAX_NAME_BYTES)
		w.put_u32(clampi(int(e.get("value", 0)), 0, 0xFFFFFFFF))
		w.put_u16(e.get("id", 0))
	return w.data_array


static func decode_leaderboard(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var board := NetReader.sanitize(r.str8(32), 32)
	var n := r.u8()
	if n > P.MAX_LEADERBOARD_ENTRIES:
		return {}
	var entries: Array = []
	for i: int in n:
		entries.append({"name": NetReader.sanitize(r.str8(P.MAX_NAME_BYTES), P.MAX_NAME_BYTES),
			"value": r.u32(), "id": r.u16()})
	return _done(r, {"board": board, "entries": entries})


# ----------------------------------------------------------------- HEAT -----
# player_id u16 | heat u8 | group_id u16 | group_heat u8 | group_state u8 |
# status u8 (HeatSystem.Status of THIS player) | peak_heat u8 |
# unseen u16 (0.1 s) | evade_total u16 (0.1 s) | last_seen 3 x i32 (world cm) |
# stake u32 | fine u16 | outcome u8 (P.HEAT_OUTCOME_*) | cash u32 | mult u8 (x 0.05) |
# member_count u8 | member ids u16... | unit_count u8 | unit (npc) ids u16...
#
# `view` keys (all optional, see docs/POLICE.md): status, peak_heat, unseen_s,
# evade_total_s, last_seen (Vector3), stake, fine, outcome (int), cash, mult.

static func encode_heat(player_id: int, heat: int, group_id: int, group_heat: int,
		group_state: int, members: PackedInt32Array, units: PackedInt32Array, view: Dictionary = {}) -> PackedByteArray:
	var w := _begin(P.MSG_HEAT)
	w.put_u16(player_id)
	w.put_u8(heat)
	w.put_u16(group_id)
	w.put_u8(group_heat)
	w.put_u8(group_state)
	w.put_u8(clampi(int(view.get("status", 0)), 0, 255))
	w.put_u8(clampi(int(view.get("peak_heat", heat)), 0, 255))
	w.put_u16(clampi(roundi(float(view.get("unseen_s", 0.0)) * 10.0), 0, 65535))
	w.put_u16(clampi(roundi(float(view.get("evade_total_s", 0.0)) * 10.0), 0, 65535))
	var ls: Vector3 = view.get("last_seen", Vector3.ZERO)
	w.put_32(clampi(roundi(ls.x * 100.0), -2147483647, 2147483647))
	w.put_32(clampi(roundi(ls.y * 100.0), -2147483647, 2147483647))
	w.put_32(clampi(roundi(ls.z * 100.0), -2147483647, 2147483647))
	w.put_u32(clampi(int(view.get("stake", 0)), 0, 0xFFFFFFFF))
	w.put_u16(clampi(int(view.get("fine", 0)), 0, 65535))
	w.put_u8(clampi(int(view.get("outcome", 0)), 0, P.HEAT_OUTCOME_NAMES.size() - 1))
	w.put_u32(clampi(int(view.get("cash", 0)), 0, 0xFFFFFFFF))
	w.put_u8(clampi(roundi(float(view.get("mult", 0.0)) * 20.0), 0, 255))
	var nm := mini(members.size(), P.MAX_PLAYERS_HARD)
	w.put_u8(nm)
	for i: int in nm:
		w.put_u16(members[i])
	var nu := mini(units.size(), 32)
	w.put_u8(nu)
	for i: int in nu:
		w.put_u16(units[i])
	return w.data_array


## Keys: id, heat, group, group_heat, group_state, status, peak_heat,
## unseen_s, evade_total_s, last_seen (Vector3, world), stake, fine, outcome
## ("" | "escaped" | "busted" | "cleared"), cash, mult, members, units.
static func decode_heat(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"id": r.u16(), "heat": r.u8(), "group": r.u16(), "group_heat": r.u8(), "group_state": r.u8()}
	d["status"] = r.u8()
	d["peak_heat"] = r.u8()
	d["unseen_s"] = r.u16() * 0.1
	d["evade_total_s"] = r.u16() * 0.1
	var lx := r.s32()
	var ly := r.s32()
	var lz := r.s32()
	d["last_seen"] = Vector3(lx * 0.01, ly * 0.01, lz * 0.01)
	d["stake"] = r.u32()
	d["fine"] = r.u16()
	var outcome := r.u8()
	if int(d["heat"]) > 5 or int(d["status"]) > 3 or outcome >= P.HEAT_OUTCOME_NAMES.size():
		return {}
	d["outcome"] = P.HEAT_OUTCOME_NAMES[outcome]
	d["cash"] = r.u32()
	d["mult"] = r.u8() * 0.05
	var nm := r.u8()
	if nm > P.MAX_PLAYERS_HARD:
		return {}
	var members := PackedInt32Array()
	for i: int in nm:
		members.append(r.u16())
	var nu := r.u8()
	if nu > 32:
		return {}
	var units := PackedInt32Array()
	for i: int in nu:
		units.append(r.u16())
	d["members"] = members
	d["units"] = units
	return _done(r, d)


# ---------------------------------------------------------- gates / race ----
# GATE_CROSS C>S: venue u8 | gate u8 | time_ms u32 (crossing instant, server clock)

static func encode_gate_cross(venue: int, gate: int, time_ms: int) -> PackedByteArray:
	var w := _begin(P.MSG_GATE_CROSS)
	w.put_u8(venue)
	w.put_u8(gate)
	w.put_u32(time_ms & 0xFFFFFFFF)
	return w.data_array


static func decode_gate_cross(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	return _done(r, {"venue": r.u8(), "gate": r.u8(), "time_ms": r.u32()})


# RACE_EVENT S>C: kind u8 | player_id u16 | venue u8 | gate u8 | lap u8 |
# time_ms u32 (sector or lap duration) | best_ms u32 | detail u8
static func encode_race_event(kind: int, player_id: int, venue: int, gate: int, lap: int,
		time_ms: int, best_ms: int, detail: int) -> PackedByteArray:
	var w := _begin(P.MSG_RACE_EVENT)
	w.put_u8(kind)
	w.put_u16(player_id)
	w.put_u8(venue)
	w.put_u8(gate)
	w.put_u8(lap & 0xFF)
	w.put_u32(time_ms & 0xFFFFFFFF)
	w.put_u32(best_ms & 0xFFFFFFFF)
	w.put_u8(detail)
	return w.data_array


static func decode_race_event(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	return _done(r, {"kind": r.u8(), "id": r.u16(), "venue": r.u8(), "gate": r.u8(), "lap": r.u8(),
		"time_ms": r.u32(), "best_ms": r.u32(), "detail": r.u8()})


# ------------------------------------------- map selection / modes / board ---
# MAP_SELECT C>S: map_id str8 (non-empty)

static func encode_map_select(map_id: String) -> PackedByteArray:
	var w := _begin(P.MSG_MAP_SELECT)
	_put_str8(w, map_id, P.MAX_MAP_ID_BYTES)
	return w.data_array


static func decode_map_select(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var id := NetReader.sanitize(r.str8(P.MAX_MAP_ID_BYTES), P.MAX_MAP_ID_BYTES)
	if id.is_empty():
		return {}
	return _done(r, {"map_id": id})


# MAP_CHANGED S>C: state u8 (P.MAP_*) | map_id str8 | picker_id u16
# lobby: map_id "" and picker = who has to choose (0 = nobody connected);
# loaded: the map everyone must be on and who chose it (0 = server config).
static func encode_map_changed(state: int, map_id: String, picker_id: int) -> PackedByteArray:
	var w := _begin(P.MSG_MAP_CHANGED)
	w.put_u8(state)
	_put_str8(w, map_id, P.MAX_MAP_ID_BYTES)
	w.put_u16(picker_id)
	return w.data_array


static func decode_map_changed(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"state": r.u8(), "map_id": NetReader.sanitize(r.str8(P.MAX_MAP_ID_BYTES), P.MAX_MAP_ID_BYTES),
		"picker": r.u16()}
	if int(d.state) > P.MAP_LOADED:
		return {}
	return _done(r, d)


# PLAYER_MODE C>S: mode u8        S>C: player_id u16 | mode u8
static func encode_player_mode(mode: int) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_MODE)
	w.put_u8(mode)
	return w.data_array


static func decode_player_mode_c2s(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var mode := r.u8()
	if mode >= P.MODE_COUNT:
		return {}
	return _done(r, {"mode": mode})


static func encode_player_mode_relay(player_id: int, mode: int) -> PackedByteArray:
	var w := _begin(P.MSG_PLAYER_MODE)
	w.put_u16(player_id)
	w.put_u8(mode)
	return w.data_array


static func decode_player_mode_s2c(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"id": r.u16(), "mode": r.u8()}
	if int(d.mode) >= P.MODE_COUNT:
		return {}
	return _done(r, d)


# SCOREBOARD S>C: count u8 (<= MAX_PLAYERS_HARD) | (player_id u16, mode u8, best u32)...
# Best single banked combo score of every player since the map was loaded.
static func encode_scoreboard(rows: Array) -> PackedByteArray:
	var w := _begin(P.MSG_SCOREBOARD)
	var n := mini(rows.size(), P.MAX_PLAYERS_HARD)
	w.put_u8(n)
	for i: int in n:
		var e: Dictionary = rows[i]
		w.put_u16(int(e.get("id", 0)))
		w.put_u8(clampi(int(e.get("mode", 0)), 0, P.MODE_COUNT - 1))
		w.put_u32(clampi(int(e.get("best", 0)), 0, 0xFFFFFFFF))
	return w.data_array


## { "rows": [{ id, mode, best }] }, {} when malformed.
static func decode_scoreboard(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var n := r.u8()
	if n > P.MAX_PLAYERS_HARD or r.remaining() != n * 7:
		return {}
	var rows: Array = []
	for i: int in n:
		var e := {"id": r.u16(), "mode": r.u8(), "best": r.u32()}
		if int(e.mode) >= P.MODE_COUNT:
			return {}
		rows.append(e)
	return _done(r, {"rows": rows})


# -------------------------------------------------------- rail spot records --
# SPOT_RESULT C>S: spot str8 (1..40 bytes of [a-z0-9_]) | distance u32 (cm) |
# xp u32 (XP of the combo that contained the grind; 0 = not known yet) |
# duration u32 (ms) | entry_speed u16 (cm/s) | peak_speed u16 (cm/s) | mode u8

## True for a well-formed rail spot id: 1..MAX_SPOT_ID_BYTES of [a-z0-9_].
static func spot_id_ok(id: String) -> bool:
	var n := id.length()
	if n < 1 or n > P.MAX_SPOT_ID_BYTES:
		return false
	for i: int in n:
		var c := id.unicode_at(i)
		if not ((c >= 0x61 and c <= 0x7A) or (c >= 0x30 and c <= 0x39) or c == 0x5F):
			return false
	return true


static func encode_spot_result(spot_id: String, distance_m: float, xp: int, duration_s: float,
		entry_speed: float, peak_speed: float, mode: int) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_RESULT)
	_put_str8(w, spot_id, P.MAX_SPOT_ID_BYTES)
	w.put_u32(clampi(roundi(distance_m * 100.0), 0, P.MAX_SPOT_DISTANCE_CM))
	w.put_u32(clampi(xp, 0, 0xFFFFFFFF))
	w.put_u32(clampi(roundi(duration_s * 1000.0), 0, 0xFFFFFFFF))
	w.put_u16(clampi(roundi(entry_speed * 100.0), 0, 65535))
	w.put_u16(clampi(roundi(peak_speed * 100.0), 0, 65535))
	w.put_u8(clampi(mode, 0, P.MODE_COUNT - 1))
	return w.data_array


## { spot, distance_cm, distance_m, xp, duration_ms, entry_speed, peak_speed, mode }
static func decode_spot_result(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var spot := r.str8(P.MAX_SPOT_ID_BYTES)
	if not r.ok or r.remaining() != 17 or not spot_id_ok(spot):
		return {}
	var cm := r.u32()
	var d := {"spot": spot, "distance_cm": cm, "distance_m": cm * 0.01, "xp": r.u32(), "duration_ms": r.u32(),
		"entry_speed": r.u16() * 0.01, "peak_speed": r.u16() * 0.01, "mode": r.u8()}
	if cm > P.MAX_SPOT_DISTANCE_CM or int(d.mode) >= P.MODE_COUNT:
		return {}
	return _done(r, d)


# SPOT_RECORDS S>C: flags u8 (P.SPOT_FULL_*) | count u8 (<= MAX_SPOT_RECORDS_PER_PACKET) |
# count x ( spot str8 | mode u8 | distance u32 (cm) | distance_holder str8 |
#           xp u32 | xp_holder str8 )
# A value of 0 means "no record on that board" and its holder is "".
# `records`: [{ spot, mode, distance_cm, distance_holder, xp, xp_holder }]; at
# most MAX_SPOT_RECORDS_PER_PACKET from `start` are written.
static func encode_spot_records(flags: int, records: Array, start: int = 0, count: int = -1) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_RECORDS)
	var n := clampi(records.size() - start if count < 0 else count, 0, P.MAX_SPOT_RECORDS_PER_PACKET)
	w.put_u8(flags & (P.SPOT_FULL_BEGIN | P.SPOT_FULL_END))
	w.put_u8(n)
	for i: int in n:
		var e: Dictionary = records[start + i]
		_put_str8(w, str(e.get("spot", "")), P.MAX_SPOT_ID_BYTES)
		w.put_u8(clampi(int(e.get("mode", 0)), 0, P.MODE_COUNT - 1))
		w.put_u32(clampi(int(e.get("distance_cm", 0)), 0, P.MAX_SPOT_DISTANCE_CM))
		_put_str8(w, str(e.get("distance_holder", "")), P.MAX_NAME_BYTES)
		w.put_u32(clampi(int(e.get("xp", 0)), 0, 0xFFFFFFFF))
		_put_str8(w, str(e.get("xp_holder", "")), P.MAX_NAME_BYTES)
	return w.data_array


## { flags, records: [{ spot, mode, distance_cm, distance_m, distance_holder,
## xp, xp_holder }] }, {} when malformed.
static func decode_spot_records(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var flags := r.u8()
	var n := r.u8()
	if not r.ok or n > P.MAX_SPOT_RECORDS_PER_PACKET or (flags & ~(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END)) != 0:
		return {}
	var records: Array = []
	for i: int in n:
		var spot := r.str8(P.MAX_SPOT_ID_BYTES)
		var mode := r.u8()
		var cm := r.u32()
		var dh := NetReader.sanitize(r.str8(P.MAX_NAME_BYTES), P.MAX_NAME_BYTES)
		var xp := r.u32()
		var xh := NetReader.sanitize(r.str8(P.MAX_NAME_BYTES), P.MAX_NAME_BYTES)
		if not r.ok or not spot_id_ok(spot) or mode >= P.MODE_COUNT or cm > P.MAX_SPOT_DISTANCE_CM:
			return {}
		records.append({"spot": spot, "mode": mode, "distance_cm": cm, "distance_m": cm * 0.01,
			"distance_holder": dh if cm > 0 else "", "xp": xp, "xp_holder": xh if xp > 0 else ""})
	return _done(r, {"flags": flags, "records": records})


# ----------------------------------------------- Spot Builder pieces ---------
# Positions are GLOBAL map coordinates in whole centimetres (i32), the rotation
# a unit quaternion as 4 x i16 (x 32767). The decoders refuse anything outside
# the world, a type outside P.SPOT_PIECE_IDS and a quaternion that is not unit.

static func _put_piece_xf(w: StreamPeerBuffer, pos: Vector3, rot: Quaternion) -> void:
	w.put_32(clampi(roundi(pos.x * 100.0), -2147483647, 2147483647))
	w.put_32(clampi(roundi(pos.y * 100.0), -2147483647, 2147483647))
	w.put_32(clampi(roundi(pos.z * 100.0), -2147483647, 2147483647))
	var q := rot.normalized() if rot.is_finite() and rot.length_squared() > 1e-6 else Quaternion.IDENTITY
	for v: float in [q.x, q.y, q.z, q.w]:
		w.put_16(clampi(roundi(v * 32767.0), -32767, 32767))


# Reads x y z + quaternion into d.pos / d.rot. False when out of range.
static func _get_piece_xf(r: NetReader, d: Dictionary) -> bool:
	var x := r.s32() * 0.01
	var y := r.s32() * 0.01
	var z := r.s32() * 0.01
	var q := Quaternion(r.s16() / 32767.0, r.s16() / 32767.0, r.s16() / 32767.0, r.s16() / 32767.0)
	if not r.ok:
		return false
	if x < P.WORLD_MIN or x > P.WORLD_MAX or z < P.WORLD_MIN or z > P.WORLD_MAX or absf(y) > P.SPOT_PIECE_MAX_Y_M:
		return false
	var len2 := q.length_squared()
	if len2 < 0.98 or len2 > 1.02:
		return false
	d["pos"] = Vector3(x, y, z)
	d["rot"] = q.normalized()
	return true


# SPOT_PIECE_ADD C>S: type u8 (P.SPOT_PIECE_IDS index) | x i32 | y i32 | z i32 (cm, global) | quaternion 4 x i16
static func encode_spot_piece_add(type: int, pos: Vector3, rot: Quaternion) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_PIECE_ADD)
	w.put_u8(clampi(type, 0, 255))
	_put_piece_xf(w, pos, rot)
	return w.data_array


## { type, pos (global metres), rot }, {} when malformed.
static func decode_spot_piece_add(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"type": r.u8()}
	if not _get_piece_xf(r, d) or int(d.type) >= P.SPOT_PIECE_IDS.size():
		return {}
	return _done(r, d)


# SPOT_PIECE_REMOVE C>S: piece id u32
static func encode_spot_piece_remove(piece_id: int) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_PIECE_REMOVE)
	w.put_u32(piece_id & 0xFFFFFFFF)
	return w.data_array


static func decode_spot_piece_remove(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"id": r.u32()}
	if not r.ok or int(d.id) == 0:
		return {}
	return _done(r, d)


# SPOT_PIECES S>C: flags u8 (P.SPOT_FULL_*) | per-player cap u8 | per-map cap u8 | count u8 |
# count x ( piece id u32 (never 0) | owner u16 (player id while the owner is connected, else 0) |
#           type u8 | x y z i32 | quaternion 4 x i16 )
# `pieces`: [{ id, owner, type, pos, rot }]; at most MAX_SPOT_PIECES_PER_PACKET from `start`.
static func encode_spot_pieces(flags: int, cap_player: int, cap_map: int, pieces: Array, start: int = 0, count: int = -1) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_PIECES)
	var n := clampi(pieces.size() - start if count < 0 else count, 0, P.MAX_SPOT_PIECES_PER_PACKET)
	w.put_u8(flags & (P.SPOT_FULL_BEGIN | P.SPOT_FULL_END))
	w.put_u8(clampi(cap_player, 0, 255))
	w.put_u8(clampi(cap_map, 0, 255))
	w.put_u8(n)
	for i: int in n:
		var e: Dictionary = pieces[start + i]
		w.put_u32(int(e.get("id", 0)) & 0xFFFFFFFF)
		w.put_u16(clampi(int(e.get("owner", 0)), 0, 0xFFFF))
		w.put_u8(clampi(int(e.get("type", 0)), 0, 255))
		_put_piece_xf(w, e.get("pos", Vector3.ZERO), e.get("rot", Quaternion.IDENTITY))
	return w.data_array


## { flags, cap_player, cap_map, pieces: [{ id, owner, type, pos, rot }] }, {} when malformed.
static func decode_spot_pieces(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var flags := r.u8()
	var cap_player := r.u8()
	var cap_map := r.u8()
	var n := r.u8()
	if not r.ok or n > P.MAX_SPOT_PIECES_PER_PACKET or (flags & ~(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END)) != 0:
		return {}
	var pieces: Array = []
	for i: int in n:
		var d := {"id": r.u32(), "owner": r.u16(), "type": r.u8()}
		if not _get_piece_xf(r, d) or int(d.id) == 0 or int(d.type) >= P.SPOT_PIECE_IDS.size() or int(d.owner) > P.ID_PLAYER_LAST:
			return {}
		pieces.append(d)
	return _done(r, {"flags": flags, "cap_player": cap_player, "cap_map": cap_map, "pieces": pieces})


# SPOT_PIECE_GONE S>C: count u8 (1..MAX_SPOT_PIECE_GONE) | count x piece id u32
static func encode_spot_piece_gone(ids: PackedInt64Array, start: int = 0, count: int = -1) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_PIECE_GONE)
	var n := clampi(ids.size() - start if count < 0 else count, 0, P.MAX_SPOT_PIECE_GONE)
	w.put_u8(n)
	for i: int in n:
		w.put_u32(ids[start + i] & 0xFFFFFFFF)
	return w.data_array


## { ids: PackedInt64Array }, {} when malformed.
static func decode_spot_piece_gone(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var n := r.u8()
	if not r.ok or n == 0 or n > P.MAX_SPOT_PIECE_GONE:
		return {}
	var ids := PackedInt64Array()
	for i: int in n:
		var id := r.u32()
		if not r.ok or id == 0:
			return {}
		ids.append(id)
	return _done(r, {"ids": ids})


# SPOT_PIECE_REFUSED S>C: reason u8 (P.SPR_*, never SPR_OK)
static func encode_spot_piece_refused(reason: int) -> PackedByteArray:
	var w := _begin(P.MSG_SPOT_PIECE_REFUSED)
	w.put_u8(clampi(reason, 1, P.SPR_COUNT - 1))
	return w.data_array


static func decode_spot_piece_refused(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"reason": r.u8()}
	if not r.ok or int(d.reason) == P.SPR_OK or int(d.reason) >= P.SPR_COUNT:
		return {}
	return _done(r, d)


# ----------------------------------------------------------------- CHAT -----
# C>S: text str8        S>C: player_id u16 (0 = server) | text str8

static func encode_chat(text: String) -> PackedByteArray:
	var w := _begin(P.MSG_CHAT)
	_put_str8(w, text, P.MAX_CHAT_BYTES)
	return w.data_array


static func decode_chat_c2s(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	return _done(r, {"text": NetReader.sanitize(r.str8(P.MAX_CHAT_BYTES), P.MAX_CHAT_BYTES)})


static func encode_chat_relay(player_id: int, text: String) -> PackedByteArray:
	var w := _begin(P.MSG_CHAT)
	w.put_u16(player_id)
	_put_str8(w, text, P.MAX_CHAT_BYTES)
	return w.data_array


static func decode_chat_s2c(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	return _done(r, {"id": r.u16(), "text": NetReader.sanitize(r.str8(P.MAX_CHAT_BYTES), P.MAX_CHAT_BYTES)})


# ----------------------------------------------------- id lists / agents ----
# ENT_LEAVE S>C and NPC_DESPAWN agent>S: count u8 | ids u16...

static func encode_id_list(type: int, ids: PackedInt32Array, start: int = 0, count: int = -1) -> PackedByteArray:
	var w := _begin(type)
	var n := mini(ids.size() - start if count < 0 else count, 255)
	w.put_u8(n)
	for i: int in n:
		w.put_u16(ids[start + i])
	return w.data_array


static func decode_id_list(buf: PackedByteArray) -> PackedInt32Array:
	var r := _reader(buf)
	var n := r.u8()
	var ids := PackedInt32Array()
	if r.remaining() != n * 2:
		return ids
	for i: int in n:
		ids.append(r.u16())
	return ids


# AGENT_CHUNKS S>agent: world_seed u32 | per_chunk u8 | global_cap u16 |
# count u16 | chunk index u8 x count (priority order: nearest to players first)
static func encode_agent_chunks(world_seed: int, per_chunk: int, global_cap: int, chunks: PackedInt32Array) -> PackedByteArray:
	var w := _begin(P.MSG_AGENT_CHUNKS)
	w.put_u32(world_seed)
	w.put_u8(per_chunk)
	w.put_u16(global_cap)
	w.put_u16(chunks.size())
	for c: int in chunks:
		w.put_u8(c)
	return w.data_array


static func decode_agent_chunks(buf: PackedByteArray) -> Dictionary:
	var r := _reader(buf)
	var d := {"world_seed": r.u32(), "per_chunk": r.u8(), "global_cap": r.u16()}
	var n := r.u16()
	if n > 256 or r.remaining() != n:
		return {}
	var chunks := PackedInt32Array()
	for i: int in n:
		chunks.append(r.u8())
	d["chunks"] = chunks
	return _done(r, d)

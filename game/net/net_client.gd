class_name NetClient
extends Node
## LAN multiplayer client: connection, handshake, clock sync, upload of the
## local bike snapshot from the physics tick, and decoding of everything the
## server sends (re-emitted as signals). Visuals live in NetWorldView.
##
## It owns a private SceneMultiplayer (not the tree's default), so nothing
## else in the game is touched and several clients can live in one process.
##
##   var net := NetClient.new(); add_child(net)
##   net.player_name = "Kai"
##   net.connect_to("192.168.1.20")            # or from LanBrowser
##
## Signals that pass `snap` / `npc` hand out REUSED objects: copy what you keep.

signal state_changed(state: State)
signal connected(welcome: Dictionary)
signal connection_failed(text: String)
signal disconnected(text: String)
signal rejected(reason: int, text: String)
signal player_joined(entry: Dictionary)
signal player_left(id: int)
signal player_loadout(id: int, bike_id: String, spec: Dictionary)
signal bike_snapshot(id: int, snap: NetBikeSnapshot)
signal npc_snapshot(npc: NetNpcState)
signal entities_left(ids: PackedInt32Array)
## Far players for the minimap, 1 Hz. blips[i] = Vector3(global x, yaw, global z).
signal radar(ids: PackedInt32Array, blips: PackedVector3Array, info: PackedInt32Array)
signal heat_changed(heat: Dictionary)
signal race_event(event: Dictionary)
signal leaderboard_updated(board: String, entries: Array)
signal world_state_changed(world: Dictionary)
signal chat_received(id: int, name: String, text: String)
signal notice(kind: int, text: String)
signal agent_chunks(data: Dictionary)
## The server's map state changed: P.MAP_LOBBY (picker = who has to choose) or
## P.MAP_LOADED (map_id = the map everyone rides, picker = who chose it).
signal map_changed(state: int, map_id: String, picker_id: int)
signal player_mode_changed(id: int, mode: int)
## Session scoreboard, best first: [{ id, name, mode, best }].
signal scoreboard_updated(rows: Array)
## Rail spot records changed (docs/NETWORK.md 12b). `records`: the rows of this
## message, [{ spot, mode, distance_m, distance_holder, xp, xp_holder }];
## `whole` is true when a complete table has just finished arriving (join / map
## load), false for a single record somebody just took. `spot_table` has it all.
signal spot_records_updated(records: Array, whole: bool)
## Another player's name-tag data changed (level, P.TITLE_IDS index).
signal player_info_changed(id: int, level: int, title: int)
## The server's own progression ledger of this player id arrived (on join and
## after every validated combo): { persisted, first_visit, xp, level, cash,
## combos, best_combo, mastery[4], flagship_xp, titles (bit mask) }. It is
## informational - see docs/NETWORK.md 12c; the local save is never changed.
signal progression_received(ledger: Dictionary)
## The server refused the last banked combo (text from its NOTICE).
signal combo_refused(text: String)
## Spot Builder pieces on the server's map (docs/NETWORK.md 12f). `pieces`: the
## rows of this message, [{ id, owner (player id, 0 = not connected), type
## (P.SPOT_PIECE_IDS index), pos (GLOBAL metres), rot }]; `whole_begin` = a
## complete table starts with this message (forget the pieces you had).
## `spot_pieces` has them all, by id.
signal spot_pieces_added(pieces: Array, whole_begin: bool)
signal spot_pieces_removed(ids: PackedInt64Array)
## The server did not do this client's last SPOT_PIECE_ADD / _REMOVE (P.SPR_*).
signal spot_piece_refused(reason: int, text: String)

enum State { OFFLINE, CONNECTING, HANDSHAKE, ONLINE }

## Every NetClient in the tree (the Spot Builder looks its server up here).
const GROUP := &"net_client"

const P := preload("res://net/net_protocol.gd")
const CONNECT_TIMEOUT_MS := 5000
const SILENCE_TIMEOUT_MS := 6000

@export var player_name := "Rider"
@export var role := P.ROLE_PLAYER
## Snapshot upload rate while moving (30-60).
@export_range(10, 120) var send_hz := 60
## Upload rate while parked (dead-band).
@export_range(1, 10) var idle_hz := 2
## Wire the local stunt scorer ("stunt_scorer": combo_banked) and garage
## ("garage": loadout) to the server automatically.
@export var auto_wire_game := true
## Refuse to connect to addresses outside RFC 1918 / loopback.
@export var lan_only := true

var state := State.OFFLINE
var source: NetSnapshotSource
## Floating-origin offset: global = scene + origin (docs/ARCHITECTURE.md 6.9).
var origin := Vector3.ZERO
var bike_id := ""
var spec: Dictionary = {}
var clock := NetClock.new()
var my_id := 0
var server_name := ""
var server_address := ""
var server_port := 0
var welcome: Dictionary = {}
## Map the server simulates ("" = none: demo NPCs), from WELCOME.
var server_map_id := ""
## P.MAP_LOBBY while the server waits for the picker to choose a map.
var server_map_state := P.MAP_LOADED
## Maps the server can run, the one it suggests, and who picks (lobby only).
var server_maps := PackedStringArray()
var server_default_map := ""
var picker_id := 0
## This player's handling mode (P.MODE_*), sent in HELLO; change it with send_mode().
var handling_mode := P.MODE_REALISTIC
## Garage tier of `bike_id` (1..4, 0 = unknown), rider level (0 = unknown) and
## the P.TITLE_IDS index worn on the name tag. Sent in HELLO; later changes go
## out with send_loadout() / send_player_info(). auto_wire_game fills them.
var bike_tier := 0
var rider_level := 0
var rider_title := 0
## Stable random player id (16 bytes) for the server's progression ledger;
## empty / all zero = anonymous (nothing persisted). auto_wire_game loads it
## from the save (section "net", key "player_id"), creating it on first use.
var player_uid := PackedByteArray()
## What the server last reported about this player id ({} before it did).
var server_progression: Dictionary = {}
var scoreboard: Array = []
## Spot Builder pieces on the server's map: piece id -> { id, owner, type, pos
## (global), rot }, and the server's limits (0 = the server has it switched off).
var spot_pieces: Dictionary = {}
var spot_piece_cap_player := 0
var spot_piece_cap_map := 0
## Rail spot records of the server's map: spot id (String) -> Array[MODE_COUNT]
## of { distance_m, distance_holder, xp, xp_holder } (null = no record in that mode).
var spot_table: Dictionary = {}
var roster: Dictionary = {}            ## id -> { id, role, name, bike_id, heat, spec_hash, spec }
var world: Dictionary = {}
var filter := LanFilter.new()
var last_error := ""
## Tests only: handshake with a different protocol version.
var protocol_override := -1
var game_version_override := ""

# statistics (application payload bytes; ENet/UDP overhead excluded)
var bytes_out := 0
var bytes_in := 0
var packets_out := 0
var packets_in := 0
var state_packets_out := 0
var state_bytes_out := 0
var state_bytes_in := 0
var malformed_in := 0

var _enet: ENetMultiplayerPeer
var _mp: SceneMultiplayer
var _snap := NetBikeSnapshot.new()
var _last_sent := NetBikeSnapshot.new()
var _rx_snap := NetBikeSnapshot.new()
var _rx_npc := NetNpcState.new()
var _buf := PackedByteArray()
var _small := PackedByteArray()
var _id_out := PackedInt32Array([0])
var _seq := 0
var _send_accum := 0.0
var _since_send := 0.0
var _ping_timer := 0.0
var _started_ms := 0
var _last_rx_ms := 0
var _last_poll_usec := 0
var _world_ms := 0.0
var _radar_ids := PackedInt32Array()
var _radar_pos := PackedVector3Array()
var _radar_info := PackedInt32Array()
var _wired := false
var _garage: Node
var _reject_text := ""
var _transport_event := 0
var _progression: RiderProgression
var _spot_paging := false          ## inside a paged SPOT_RECORDS table
var _early_spots: Array[PackedByteArray] = []


func _ready() -> void:
	add_to_group(GROUP)
	if source == null:
		source = NetBikeSource.new(get_tree())


func _exit_tree() -> void:
	disconnect_from("client closed")


# ================================================================== public ===

func is_online() -> bool:
	return state == State.ONLINE


## Connects to a server by IP literal ("localhost" allowed). Returns an Error;
## progress arrives through the signals.
func connect_to(address: String, port: int = P.DEFAULT_PORT) -> Error:
	disconnect_from("reconnecting")
	var ip := "127.0.0.1" if address.to_lower() == "localhost" else address.strip_edges()
	if LanFilter.classify(ip) == LanFilter.Kind.INVALID:
		return _fail("'%s' is not an IP address" % address, ERR_INVALID_PARAMETER)
	if lan_only and not filter.allows(ip):
		return _fail(not_lan_message(ip), ERR_UNAUTHORIZED)
	if port < 1 or port > 65535:
		return _fail("invalid port", ERR_INVALID_PARAMETER)
	_enet = ENetMultiplayerPeer.new()
	var err := _enet.create_client(ip, port, P.CHANNEL_COUNT)
	if err != OK:
		_enet = null
		return _fail("cannot open socket (%s)" % error_string(err), err)
	_mp = SceneMultiplayer.new()
	_mp.root_path = get_path() if is_inside_tree() else NodePath("/root")
	_mp.allow_object_decoding = false
	_mp.multiplayer_peer = _enet
	_mp.connected_to_server.connect(_on_transport_connected)
	_mp.connection_failed.connect(_on_transport_failed)
	_mp.server_disconnected.connect(_on_transport_closed)
	_mp.peer_packet.connect(_on_packet)
	server_address = ip
	server_port = port
	_started_ms = Time.get_ticks_msec()
	_reject_text = ""
	_early_spots = []
	clock = NetClock.new()
	_set_state(State.CONNECTING)
	return OK


func disconnect_from(text: String = "disconnected") -> void:
	if state == State.OFFLINE and _enet == null:
		return
	var was := state
	_close_transport()
	roster.clear()
	spot_pieces.clear()
	my_id = 0
	_set_state(State.OFFLINE)
	if was == State.ONLINE:
		disconnected.emit(text)


## Current server-clock estimate in milliseconds.
func server_time_ms() -> float:
	return clock.server_ms(Time.get_ticks_usec() * 0.001)


func rtt_ms() -> float:
	return clock.rtt_ms


## Game time of day (seconds since midnight), advanced locally between syncs.
func time_of_day() -> float:
	if world.is_empty():
		return 43200.0
	var dt := (server_time_ms() - _world_ms) * 0.001
	return fposmod(float(world.time_of_day) + float(world.day_rate) * dt, 86400.0)


func send_chat(text: String) -> void:
	_send_reliable(NetMessages.encode_chat(text), P.CH_BULK)


## Reports a banked combo for validation: the fields of StuntScorer's
## combo_summary (xp, cash, duration, stunt_ids; `mode` < 0 = the current
## handling mode). Ids outside P.STUNT_IDS make the server drop the report.
func send_combo_banked(xp: int, cash: int, duration_s: float, stunt_ids: Array, mode: int = -1) -> void:
	_send_reliable(NetMessages.encode_combo_banked(xp, cash, duration_s, handling_mode if mode < 0 else mode,
			stunt_ids), P.CH_EVENT)


## Name-tag data (rider level 0..50, P.TITLE_IDS index). Sent only on change.
func send_player_info(level: int, title: int) -> void:
	level = clampi(level, 0, P.MAX_LEVEL)
	title = clampi(title, 0, P.TITLE_IDS.size() - 1)
	if level == rider_level and title == rider_title:
		return
	rider_level = level
	rider_title = title
	if roster.has(my_id):
		roster[my_id]["level"] = level
		roster[my_id]["title"] = title
	_send_reliable(NetMessages.encode_player_info(level, title), P.CH_EVENT)


## `time_ms`: the crossing instant on the server clock (server_time_ms() at
## the interpolated crossing between two physics ticks).
func send_gate_cross(venue: int, gate: int, time_ms: float) -> void:
	_send_reliable(NetMessages.encode_gate_cross(venue, gate, int(time_ms)), P.CH_EVENT)


## Tells everyone about a new bike / garage loadout.
func send_loadout(p_bike_id: String, p_spec: Dictionary, p_tier: int = -1) -> void:
	bike_id = p_bike_id
	spec = p_spec
	if p_tier >= 0:
		bike_tier = clampi(p_tier, 0, P.MAX_BIKE_TIER)
	_send_reliable(NetMessages.encode_loadout(bike_id, NetMessages.spec_to_json(spec), bike_tier), P.CH_BULK)


## Lobby only, and only for the designated picker (am_picker()): choose the map.
func send_map_select(map_id: String) -> void:
	_send_reliable(NetMessages.encode_map_select(map_id), P.CH_EVENT)


func am_picker() -> bool:
	return state == State.ONLINE and server_map_state == P.MAP_LOBBY and picker_id == my_id and my_id != 0


## Reports a finished grind on a named rail spot. `xp` = XP of the combo that
## contained it (0 while unknown: send again when the combo banks). The server
## keeps the best distance and the best XP per spot and mode, if it believes it.
func send_spot_result(spot_id: String, distance_m: float, xp: int, duration_s: float,
		entry_speed: float, peak_speed: float, mode: int = -1) -> void:
	if not NetMessages.spot_id_ok(spot_id):
		return
	_send_reliable(NetMessages.encode_spot_result(spot_id, distance_m, xp, duration_s, entry_speed, peak_speed,
			handling_mode if mode < 0 else mode), P.CH_EVENT)


## Spot Builder: asks the server to place a piece (P.SPOT_PIECE_IDS index) at
## a GLOBAL position. The piece exists once `spot_pieces_added` names it; a
## refusal arrives as `spot_piece_refused`. False = not sent (offline, bad type).
func send_spot_piece_add(type: int, global_pos: Vector3, rot: Quaternion) -> bool:
	if state != State.ONLINE or type < 0 or type >= P.SPOT_PIECE_IDS.size() or not global_pos.is_finite():
		return false
	_send_reliable(NetMessages.encode_spot_piece_add(type, global_pos, rot), P.CH_EVENT)
	return true


## Spot Builder: asks the server to remove a piece (only its owner may).
func send_spot_piece_remove(piece_id: int) -> bool:
	if state != State.ONLINE or piece_id <= 0:
		return false
	_send_reliable(NetMessages.encode_spot_piece_remove(piece_id), P.CH_EVENT)
	return true


## { distance_m, distance_holder, xp, xp_holder } of a spot in one mode, {} when
## nobody holds a record there (or offline).
func spot_record(spot_id: String, mode: int) -> Dictionary:
	var row: Variant = spot_table.get(spot_id)
	if row == null or mode < 0 or mode >= P.MODE_COUNT or row[mode] == null:
		return {}
	return row[mode]


## Tells the server (and through it everyone) this player's handling mode.
func send_mode(mode: int) -> void:
	handling_mode = clampi(mode, 0, P.MODE_COUNT - 1)
	if roster.has(my_id):
		roster[my_id]["mode"] = handling_mode
	_send_reliable(NetMessages.encode_player_mode(handling_mode), P.CH_EVENT)


## Raw packet (agent workers use this for NPC batches).
func send_raw(data: PackedByteArray, channel: int, reliable: bool) -> void:
	if state != State.ONLINE:
		return
	_count_out(data.size())
	_mp.send_bytes(data, 1, P.MODE_RELIABLE if reliable else P.MODE_STATE, channel)


## ENet-level byte counters since the last call: [sent, received] including
## ENet framing, excluding UDP/IP headers.
func pop_wire_bytes() -> PackedInt64Array:
	if _enet == null or _enet.host == null:
		return PackedInt64Array([0, 0])
	return PackedInt64Array([
		int(_enet.host.pop_statistic(ENetConnection.HOST_TOTAL_SENT_DATA)),
		int(_enet.host.pop_statistic(ENetConnection.HOST_TOTAL_RECEIVED_DATA))])


# ================================================================ processing =

func _physics_process(delta: float) -> void:
	if state == State.OFFLINE:
		return
	if state == State.ONLINE:
		_upload(delta)
		_ping_timer -= delta
		if _ping_timer <= 0.0:
			_ping_timer = 0.25 if clock.samples < 8 else 1.0
			NetCodec.encode_ping(_small, Time.get_ticks_msec())
			_count_out(_small.size())
			_mp.send_bytes(_small, 1, P.MODE_STATE, P.CH_STATE)
	_poll()


func _process(_delta: float) -> void:
	# Keep receiving when physics is paused or slower than the frame rate.
	if state != State.OFFLINE and Time.get_ticks_usec() - _last_poll_usec > 12000:
		_poll()


func _poll() -> void:
	_last_poll_usec = Time.get_ticks_usec()
	var mp := _mp                      # keep it alive across callbacks
	if mp == null:
		return
	_transport_event = 0
	mp.poll()
	if _transport_event == 1:
		_handle_transport_failed()
	elif _transport_event == 2:
		_handle_transport_closed()
	if _mp == null:
		return
	var now := Time.get_ticks_msec()
	match state:
		State.CONNECTING, State.HANDSHAKE:
			if now - _started_ms > CONNECT_TIMEOUT_MS:
				_close_transport()
				_set_state(State.OFFLINE)
				_fail("no answer from %s:%d" % [server_address, server_port], ERR_TIMEOUT)
				connection_failed.emit(last_error)
		State.ONLINE:
			if now - _last_rx_ms > SILENCE_TIMEOUT_MS:
				disconnect_from("connection lost (timeout)")


func _upload(delta: float) -> void:
	if role != P.ROLE_PLAYER or source == null:
		return
	_send_accum += delta
	_since_send += delta
	var interval := 1.0 / send_hz
	if _send_accum < interval - 0.0001:
		return
	_send_accum = minf(_send_accum - interval, interval)
	var s := _snap
	if not source.capture(s, origin):
		return
	# Dead-band: a parked bike only sends idle_hz keep-alives.
	if _is_idle(s) and _since_send < 1.0 / idle_hz:
		return
	_since_send = 0.0
	_seq = (_seq + 1) & 0xFFFF
	s.seq = _seq
	s.time_ms = int(server_time_ms()) & 0xFFFFFFFF
	NetCodec.encode_bike_state(_buf, s)
	_count_out(_buf.size())
	state_packets_out += 1
	state_bytes_out += _buf.size()
	_mp.send_bytes(_buf, 1, P.MODE_STATE, P.CH_STATE)
	_last_sent.copy_from(s)


func _is_idle(s: NetBikeSnapshot) -> bool:
	var l := _last_sent
	return s.lin_vel.length_squared() < 0.0025 and s.ang_vel.length_squared() < 0.0004 \
			and l.lin_vel.length_squared() < 0.0025 \
			and s.flags == l.flags and s.trick_id == l.trick_id and s.trick_phase == l.trick_phase \
			and s.chunk == l.chunk and s.local.distance_squared_to(l.local) < 0.0004 \
			and absf(s.steer - l.steer) < 0.01 and absf(s.throttle - l.throttle) < 0.02 \
			and absf(s.fork - l.fork) < 0.01 and absf(s.shock - l.shock) < 0.01 \
			and absf(s.extension - l.extension) < 0.01 and absf(s.leg_out - l.leg_out) < 0.02


# ================================================================= transport =

func _on_transport_connected() -> void:
	_set_state(State.HANDSHAKE)
	_started_ms = Time.get_ticks_msec()
	_last_rx_ms = _started_ms
	if auto_wire_game:
		_wire_game()
	var proto := protocol_override if protocol_override >= 0 else P.PROTOCOL_VERSION
	var version := game_version_override if not game_version_override.is_empty() else P.game_version()
	var hello := NetMessages.encode_hello(proto, version, role, player_name, bike_id, NetMessages.spec_to_json(spec),
			handling_mode, {"tier": bike_tier, "level": rider_level, "title": rider_title, "uid": player_uid})
	hello.encode_u8(0, proto)
	_count_out(hello.size())
	_mp.send_bytes(hello, 1, P.MODE_RELIABLE, P.CH_EVENT)


# ENet callbacks fire inside poll(): only flag here, act after poll returns.
func _on_transport_failed() -> void:
	_transport_event = 1


func _on_transport_closed() -> void:
	_transport_event = 2


func _handle_transport_failed() -> void:
	_close_transport()
	_set_state(State.OFFLINE)
	_fail("could not connect to %s:%d" % [server_address, server_port], ERR_CANT_CONNECT)
	connection_failed.emit(last_error)


func _handle_transport_closed() -> void:
	var was := state
	_close_transport()
	roster.clear()
	spot_pieces.clear()
	_set_state(State.OFFLINE)
	if was == State.ONLINE:
		disconnected.emit(_reject_text if not _reject_text.is_empty() else "server closed the connection")
	else:
		_fail(_reject_text if not _reject_text.is_empty() else "server closed the connection", ERR_CONNECTION_ERROR)
		connection_failed.emit(last_error)


func _close_transport() -> void:
	if _mp != null:
		_mp.connected_to_server.disconnect(_on_transport_connected)
		_mp.connection_failed.disconnect(_on_transport_failed)
		_mp.server_disconnected.disconnect(_on_transport_closed)
		_mp.peer_packet.disconnect(_on_packet)
		_mp.multiplayer_peer = null
		_mp = null
	if _enet != null:
		_enet.close()
		_enet = null


func _set_state(s: State) -> void:
	if state != s:
		state = s
		state_changed.emit(s)


## Why `ip` is refused by a LAN-only client, in words a player can act on.
static func not_lan_message(ip: String) -> String:
	match LanFilter.classify(ip):
		LanFilter.Kind.CGNAT:
			return "%s is not a LAN address (100.64.0.0/10 is a VPN / Tailscale / carrier range). Use the server's 192.168.x.x or 10.x.x.x address." % ip
		LanFilter.Kind.LINK_LOCAL:
			return "%s is a link-local address, not a LAN address. Use the server's 192.168.x.x or 10.x.x.x address." % ip
		LanFilter.Kind.PRIVATE_10, LanFilter.Kind.PRIVATE_172, LanFilter.Kind.PRIVATE_192, LanFilter.Kind.LOOPBACK:
			return "%s is not allowed by this client's address filter" % ip
	return "%s is not a LAN address; this game only connects inside the local network (192.168.x.x, 10.x.x.x, 172.16-31.x.x)." % ip


func _fail(text: String, err: Error) -> Error:
	last_error = text
	return err


func _count_out(n: int) -> void:
	bytes_out += n
	packets_out += 1


func _send_reliable(data: PackedByteArray, channel: int) -> void:
	if state != State.ONLINE:
		return
	_count_out(data.size())
	_mp.send_bytes(data, 1, P.MODE_RELIABLE, channel)


# =================================================================== receive =

func _on_packet(peer: int, data: PackedByteArray) -> void:
	if peer != 1:
		return                         # only the server talks to us
	var n := data.size()
	bytes_in += n
	packets_in += 1
	_last_rx_ms = Time.get_ticks_msec()
	if n < P.HEADER_SIZE or n > P.MAX_RELIABLE_PACKET:
		malformed_in += 1
		return
	var type := data.decode_u8(1)
	if type == P.MSG_REJECT:
		var rj := NetMessages.decode_reject(data)
		_reject_text = str(rj.get("text", "rejected"))
		if rj.get("reason", 0) == P.REJECT_PROTOCOL:
			_reject_text += " (server protocol %d, ours %d)" % [rj.get("server_proto", 0), P.PROTOCOL_VERSION]
		rejected.emit(rj.get("reason", 0), _reject_text)
		return
	if data.decode_u8(0) != P.PROTOCOL_VERSION:
		malformed_in += 1
		return
	if state == State.HANDSHAKE:
		if type == P.MSG_WELCOME:
			_on_welcome(data)
			# The record table is sent right behind WELCOME on another channel:
			# if it overtook it, it was kept and is read now.
			var early := _early_spots
			_early_spots = []
			for pkt: PackedByteArray in early:
				_on_packet(1, pkt)
		elif (type == P.MSG_SPOT_RECORDS or type == P.MSG_SPOT_PIECES) and _early_spots.size() < 40:
			_early_spots.append(data)
		return
	if state != State.ONLINE:
		return
	match type:
		P.MSG_BIKE_BATCH: _on_bike_batch(data)
		P.MSG_NPC_BATCH: _on_npc_batch(data)
		P.MSG_PONG:
			if n == 10:
				clock.add_sample(data.decode_u32(2), data.decode_u32(6), Time.get_ticks_msec())
		P.MSG_RADAR: _on_radar(data)
		P.MSG_ENT_LEAVE:
			var ids := NetMessages.decode_id_list(data)
			if not ids.is_empty():
				entities_left.emit(ids)
		P.MSG_PLAYER_JOIN:
			var e := NetMessages.decode_player_join(data)
			if not e.is_empty():
				roster[e.id] = e
				player_joined.emit(e)
		P.MSG_PLAYER_LEAVE:
			var l := NetMessages.decode_player_leave(data)
			if not l.is_empty():
				roster.erase(l.id)
				player_left.emit(l.id)
				entities_left.emit(PackedInt32Array([l.id]))
		P.MSG_PLAYER_LOADOUT:
			var lo := NetMessages.decode_player_loadout(data)
			if not lo.is_empty():
				var sp := NetMessages.spec_from_json(lo.spec_json)
				if roster.has(lo.id):
					roster[lo.id]["bike_id"] = lo.bike_id
					roster[lo.id]["spec"] = sp
				player_loadout.emit(lo.id, lo.bike_id, sp)
		P.MSG_HEAT:
			var h := NetMessages.decode_heat(data)
			if not h.is_empty():
				if roster.has(h.id):
					roster[h.id]["heat"] = h.heat
				heat_changed.emit(h)
		P.MSG_RACE_EVENT:
			var r := NetMessages.decode_race_event(data)
			if not r.is_empty():
				race_event.emit(r)
		P.MSG_LEADERBOARD:
			var lb := NetMessages.decode_leaderboard(data)
			if not lb.is_empty():
				leaderboard_updated.emit(lb.board, lb.entries)
		P.MSG_WORLD_STATE:
			var w := NetMessages.decode_world_state(data)
			if not w.is_empty():
				_apply_world(w, w.server_ms)
		P.MSG_CHAT:
			var c := NetMessages.decode_chat_s2c(data)
			if not c.is_empty():
				var who: Dictionary = roster.get(c.id, {})
				chat_received.emit(c.id, str(who.get("name", "server" if c.id == 0 else "?")), c.text)
		P.MSG_NOTICE:
			var nt := NetMessages.decode_notice(data)
			if not nt.is_empty():
				if nt.kind != P.NOTICE_INFO:
					_reject_text = nt.text
				elif (nt.text as String).begins_with("Combo not counted"):
					combo_refused.emit(nt.text)
				notice.emit(nt.kind, nt.text)
		P.MSG_MAP_CHANGED:
			var mc := NetMessages.decode_map_changed(data)
			if mc.is_empty():
				malformed_in += 1
			else:
				server_map_state = mc.state
				server_map_id = mc.map_id
				if server_map_state == P.MAP_LOBBY:
					spot_table.clear()         # records belong to a map (a loaded map sends its whole table, on the bulk channel)
					if not spot_pieces.is_empty():
						spot_pieces.clear()    # so do the built pieces
						spot_pieces_added.emit([], true)
				picker_id = mc.picker if server_map_state == P.MAP_LOBBY else 0
				map_changed.emit(mc.state, mc.map_id, mc.picker)
		P.MSG_PLAYER_MODE:
			var pm := NetMessages.decode_player_mode_s2c(data)
			if pm.is_empty():
				malformed_in += 1
			else:
				if roster.has(pm.id):
					roster[pm.id]["mode"] = pm.mode
				player_mode_changed.emit(pm.id, pm.mode)
		P.MSG_SCOREBOARD:
			var sb := NetMessages.decode_scoreboard(data)
			if sb.is_empty():
				malformed_in += 1
			else:
				scoreboard = sb.rows
				for row: Dictionary in scoreboard:
					var who: Dictionary = roster.get(row.id, {})
					row["name"] = str(who.get("name", "Rider %d" % row.id))
				scoreboard_updated.emit(scoreboard)
		P.MSG_SPOT_PIECES:
			var sp := NetMessages.decode_spot_pieces(data)
			if sp.is_empty():
				malformed_in += 1
			else:
				var begin := (int(sp.flags) & P.SPOT_FULL_BEGIN) != 0
				if begin:
					spot_pieces.clear()
				spot_piece_cap_player = sp.cap_player
				spot_piece_cap_map = sp.cap_map
				var fresh: Array = []
				for piece: Dictionary in sp.pieces:
					# Bounded whatever the server says: a table never grows past the hard cap.
					if spot_pieces.size() >= P.SPOT_PIECE_HARD_PER_MAP and not spot_pieces.has(piece.id):
						continue
					spot_pieces[piece.id] = piece
					fresh.append(piece)
				spot_pieces_added.emit(fresh, begin)
		P.MSG_SPOT_PIECE_GONE:
			var sg := NetMessages.decode_spot_piece_gone(data)
			if sg.is_empty():
				malformed_in += 1
			else:
				for pid: int in sg.ids:
					spot_pieces.erase(pid)
				spot_pieces_removed.emit(sg.ids)
		P.MSG_SPOT_PIECE_REFUSED:
			var sf := NetMessages.decode_spot_piece_refused(data)
			if sf.is_empty():
				malformed_in += 1
			else:
				spot_piece_refused.emit(sf.reason, P.spot_piece_refusal_text(sf.reason))
		P.MSG_SPOT_RECORDS:
			var sr := NetMessages.decode_spot_records(data)
			if sr.is_empty():
				malformed_in += 1
			else:
				if (int(sr.flags) & P.SPOT_FULL_BEGIN) != 0:
					spot_table.clear()
				for rec: Dictionary in sr.records:
					var row: Variant = spot_table.get(rec.spot)
					if row == null:
						row = []
						(row as Array).resize(P.MODE_COUNT)
						spot_table[rec.spot] = row
					row[rec.mode] = {"distance_m": rec.distance_m, "distance_holder": rec.distance_holder,
						"xp": rec.xp, "xp_holder": rec.xp_holder}
				# Pages of a table are announced once, when the last one is in.
				var paged := (int(sr.flags) & (P.SPOT_FULL_BEGIN | P.SPOT_FULL_END)) != 0 or _spot_paging
				_spot_paging = paged and (int(sr.flags) & P.SPOT_FULL_END) == 0
				if not _spot_paging:
					spot_records_updated.emit(sr.records, paged)
		P.MSG_PLAYER_INFO:
			var pi := NetMessages.decode_player_info_s2c(data)
			if pi.is_empty():
				malformed_in += 1
			else:
				if roster.has(pi.id):
					roster[pi.id]["level"] = pi.level
					roster[pi.id]["title"] = pi.title
				player_info_changed.emit(pi.id, pi.level, pi.title)
		P.MSG_PROGRESSION:
			var pg := NetMessages.decode_progression(data)
			if pg.is_empty():
				malformed_in += 1
			else:
				server_progression = pg
				progression_received.emit(pg)
		P.MSG_AGENT_CHUNKS:
			var ac := NetMessages.decode_agent_chunks(data)
			if not ac.is_empty():
				agent_chunks.emit(ac)
		_:
			malformed_in += 1


func _on_welcome(data: PackedByteArray) -> void:
	var w := NetMessages.decode_welcome(data)
	if w.is_empty():
		malformed_in += 1
		return
	welcome = w
	my_id = w.player_id
	server_name = w.server_name
	server_map_id = str(w.get("map_id", ""))
	server_map_state = int(w.get("map_state", P.MAP_LOADED))
	server_maps = w.get("maps", PackedStringArray())
	server_default_map = str(w.get("default_map", ""))
	picker_id = int(w.get("picker", 0))
	scoreboard = []
	spot_table.clear()
	_spot_paging = false
	server_progression = {}
	clock.seed(w.server_ms, Time.get_ticks_msec())
	roster.clear()
	for e: Dictionary in w.roster:
		roster[e.id] = e
	roster[my_id] = {"id": my_id, "role": role, "name": player_name, "bike_id": bike_id, "heat": 0,
		"spec_hash": 0, "spec": spec, "mode": handling_mode, "level": rider_level, "title": rider_title}
	_apply_world(w.world, w.server_ms)
	_ping_timer = 0.0
	_send_accum = 0.0
	_seq = 0
	_set_state(State.ONLINE)
	connected.emit(w)


func _apply_world(w: Dictionary, server_ms: int) -> void:
	world = w
	_world_ms = float(server_ms)
	world_state_changed.emit(w)


func _on_bike_batch(data: PackedByteArray) -> void:
	var count := NetCodec.batch_count(data, P.MSG_BIKE_BATCH)
	if count < 0 or count > P.MAX_BIKES_PER_BATCH:
		malformed_in += 1
		return
	state_bytes_in += data.size()
	var t := NetCodec.batch_time(data)
	var off := P.BATCH_HEADER
	for i: int in count:
		off = NetCodec.read_bike_record(data, off, t, _rx_snap, _id_out)
		if off < 0:
			malformed_in += 1
			return
		if _id_out[0] != my_id:
			bike_snapshot.emit(_id_out[0], _rx_snap)


func _on_npc_batch(data: PackedByteArray) -> void:
	var count := NetCodec.batch_count(data, P.MSG_NPC_BATCH)
	if count < 0 or P.BATCH_HEADER + count * P.NPC_RECORD_SIZE != data.size():
		malformed_in += 1
		return
	state_bytes_in += data.size()
	var t := NetCodec.batch_time(data)
	var off := P.BATCH_HEADER
	for i: int in count:
		NetCodec.read_npc_record(data, off, _rx_npc)
		_rx_npc.time_ms = t
		off += P.NPC_RECORD_SIZE
		if P.is_npc_id(_rx_npc.id):
			npc_snapshot.emit(_rx_npc)


func _on_radar(data: PackedByteArray) -> void:
	var count := NetCodec.batch_count(data, P.MSG_RADAR)
	if count < 0 or P.BATCH_HEADER + count * P.RADAR_RECORD_SIZE != data.size():
		malformed_in += 1
		return
	_radar_ids.resize(count)
	_radar_pos.resize(count)
	_radar_info.resize(count)
	var off := P.BATCH_HEADER
	for i: int in count:
		var chunk := data.decode_u8(off + 2)
		_radar_ids[i] = data.decode_u16(off)
		_radar_pos[i] = Vector3(
				P.WORLD_MIN + (chunk & 15) * P.CHUNK_SIZE + (data.decode_u16(off + 3) + 0.5) * NetCodec.POS_XZ_STEP,
				data.decode_u8(off + 7) * (TAU / 256.0),
				P.WORLD_MIN + (chunk >> 4) * P.CHUNK_SIZE + (data.decode_u16(off + 5) + 0.5) * NetCodec.POS_XZ_STEP)
		_radar_info[i] = data.decode_u8(off + 8)
		off += P.RADAR_RECORD_SIZE
	radar.emit(_radar_ids, _radar_pos, _radar_info)


# ============================================================== game wiring ==

# Duck-typed hooks into the Phase 2 systems (docs/PHASE2_CONTRACTS.md).
func _wire_game() -> void:
	if role != P.ROLE_PLAYER:
		return
	var tree := get_tree()
	if tree == null:
		return
	_garage = tree.get_first_node_in_group(&"garage")
	if _garage != null and _garage.has_method(&"get_active_bike_id") and _garage.has_method(&"build_spec"):
		bike_id = String(_garage.call(&"get_active_bike_id"))
		var sp: Variant = _garage.call(&"build_spec", StringName(bike_id))
		if typeof(sp) == TYPE_DICTIONARY:
			spec = _with_look(sp, bike_id)
		bike_tier = _garage_tier(bike_id)
	elif spec.is_empty():
		var bike := tree.get_first_node_in_group(&"player_bike")
		if bike != null and bike.has_method(&"get_spec"):
			spec = bike.call(&"get_spec")
			bike_id = str(spec.get("name", "bike"))
			spec = _with_look(spec, "")
	_load_identity(tree)
	if _wired:
		return
	_wired = true
	# The banked combo summary (stunt ids, duration, mode, XP, cash) goes to the
	# server for validation; combo_banked alone does not carry the stunt list.
	var scorer := tree.get_first_node_in_group(&"stunt_scorer")
	if scorer != null and scorer.has_signal(&"combo_summary"):
		scorer.connect(&"combo_summary", _on_local_combo_summary)
	if _progression != null and _progression.has_signal(&"changed"):
		_progression.connect(&"changed", _on_local_progression_changed)
	if _garage != null:
		if _garage.has_signal(&"loadout_changed"):
			_garage.connect(&"loadout_changed", _on_local_loadout_changed)
		if _garage.has_signal(&"active_bike_changed"):
			_garage.connect(&"active_bike_changed", _on_local_loadout_changed)


func _on_local_combo_summary(summary: Dictionary) -> void:
	var ids: Array = summary.get("stunt_ids", [])
	if ids.is_empty():
		return
	var mode := handling_mode
	match String(summary.get("mode", "")):
		"realistic": mode = P.MODE_REALISTIC
		"arcade": mode = P.MODE_ARCADE
	send_combo_banked(int(summary.get("xp", 0)), int(summary.get("cash", 0)), float(summary.get("duration", 0.0)), ids, mode)


# Rider level and the title worn, from the shared RiderProgression; the stable
# player id from the save (created once: 16 random bytes, never an account).
func _load_identity(tree: SceneTree) -> void:
	if _progression == null:
		_progression = RiderProgression.instance()
	if _progression != null:
		rider_level = clampi(int(_progression.level), 0, P.MAX_LEVEL)
		rider_title = P.title_to_index(_progression.active_title_id)
	if not player_uid.is_empty():
		return
	var save := tree.root.get_node_or_null(^"SaveGame")
	if save == null or not save.has_method(&"get_section"):
		return
	var section: Dictionary = save.call(&"get_section", "net")
	var hex := str(section.get("player_id", ""))
	if PlayerProgressStore.hex_ok(hex):
		player_uid = hex.hex_decode()
	else:
		player_uid = Crypto.new().generate_random_bytes(P.PLAYER_UID_BYTES)
		section["player_id"] = player_uid.hex_encode()
		save.call(&"set_section", "net", section)


func _garage_tier(id: String) -> int:
	if _garage == null or not (&"catalog" in _garage):
		return 0
	var cat: Variant = _garage.get(&"catalog")
	if cat == null or not cat.has_method(&"has_bike") or not cat.call(&"has_bike", StringName(id)):
		return 0
	return clampi(int((cat.call(&"bike", StringName(id)) as Dictionary).get("tier", 0)), 0, P.MAX_BIKE_TIER)


func _on_local_progression_changed() -> void:
	if _progression != null and state == State.ONLINE:
		send_player_info(int(_progression.level), P.title_to_index(_progression.active_title_id))


func _on_local_loadout_changed(_id: Variant = null) -> void:
	if _garage == null or not is_instance_valid(_garage):
		return
	var id := String(_garage.call(&"get_active_bike_id"))
	var sp: Variant = _garage.call(&"build_spec", StringName(id))
	send_loadout(id, _with_look(sp, id) if typeof(sp) == TYPE_DICTIONARY else {}, _garage_tier(id))


# The spec plus its "look" block (RemoteBikeProxy.look_from): paint, wrap
# pattern, bars, pegs and preset, so the others draw this bike as it is here.
# From the garage when there is one, else from what the bike node carries.
# Left out when the spec would no longer fit MAX_SPEC_BYTES.
func _with_look(p_spec: Dictionary, id: String) -> Dictionary:
	var cosmetics := {}
	var flags := {}
	var loadout := {}
	var preset := 1
	var bike := get_tree().get_first_node_in_group(&"player_bike") if is_inside_tree() else null
	if _garage != null and is_instance_valid(_garage) and id != "" and _garage.has_method(&"get_cosmetics"):
		var sid := StringName(id)
		cosmetics = _garage.call(&"get_cosmetics", sid)
		if _garage.has_method(&"get_flags"):
			flags = _garage.call(&"get_flags", sid)
		if _garage.has_method(&"get_loadout"):
			loadout = _garage.call(&"get_loadout", sid)
		var cat: Variant = _garage.get(&"catalog")
		if cat != null and cat.has_method(&"bike"):
			preset = int((cat.call(&"bike", sid) as Dictionary).get("preset", 1))
	elif bike != null:
		cosmetics = bike.get_meta(&"garage_cosmetics", {})
		flags = bike.get_meta(&"garage_flags", {})
		loadout = bike.get_meta(&"garage_loadout", {})
		if cosmetics.is_empty() and bike.get(&"frame_color") is Color:
			cosmetics = {"frame": bike.get(&"frame_color")}
		if bike.get(&"preset") is int:
			preset = bike.get(&"preset")
	var out := p_spec.duplicate()
	out[RemoteBikeProxy.LOOK_KEY] = RemoteBikeProxy.look_from(cosmetics, flags, loadout, preset)
	return out if not NetMessages.spec_to_json(out).is_empty() else p_spec

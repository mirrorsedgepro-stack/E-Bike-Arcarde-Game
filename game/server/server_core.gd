class_name ServerCore
extends RefCounted
## The dedicated server's brain, independent of the socket layer so it can be
## unit-tested with injected addresses and packets (tests/net_server_logic_test.gd).
##
## The host (server_main.gd) owns an ENet transport and forwards:
##   peer_connected(peer, address) / peer_disconnected(peer) / packet(peer, bytes)
## and calls tick() at the fixed server rate. The core answers through
## `transport`, any object with:
##   send(peer_id: int, data: PackedByteArray, channel: int, reliable: bool) -> void
##   disconnect_peer(peer_id: int, immediately: bool) -> void
##
## Authority (docs/NETWORK.md 2): clients own their bike state; the core
## sanity-checks and relays it, and owns everything else.

const P := preload("res://net/net_protocol.gd")

enum { ST_PENDING, ST_READY }

const VIOLATION_RESYNC := 30       ## consecutive rejected snapshots before the baseline is re-accepted
const STRIKE_WINDOW_MS := 10000
const VIOLATION_LOG_FIRST := 20        ## violations of one rule by one session that are each logged
const VIOLATION_LOG_EVERY := 60        ## after that: every n-th
const RADAR_INTERVAL_S := 1.0
const COMBO_WINDOW_SLACK_MS := 3000    ## how far before a combo's own start the server looks for its heat / air time
const ESCAPE_GRANT_MS := 15000         ## a pursuit-escape reward may show up in a combo banked this long after it
const SPOT_COMBO_MS := 20000           ## a SPOT_RESULT may quote the XP of a combo validated this long ago
const BUSTED_HOLD_MS := 6500           ## arrested + released grace: HeatSystem ignores the rider (LivingWorld: 2.5 s + 4 s)
const AIR_SEGMENTS := 32               ## finished flights remembered per player


class Session:
	extends RefCounted
	var peer_id := 0
	var address := ""
	var state := ST_PENDING
	var connected_ms := 0
	# identity
	var player_id := 0                 ## aliased as `id` for NpcWorld context
	var id := 0
	var role := 0
	var name := ""
	var bike_id := ""
	var spec_json := ""
	var mode := 0                      ## handling mode (P.MODE_REALISTIC / P.MODE_ARCADE)
	var bike_tier := 0                 ## garage tier 1..4 of the bike in the session (0 = unknown): the server's own catalog by bike id, else the client's claim
	var level := 0                     ## rider level shown on the name tag (client claim, 0 = unknown)
	var title := 0                     ## P.TITLE_IDS index shown on the name tag (allow-listed)
	var progress: PlayerProgressStore.Record   ## this server's ledger of the player id (null for agents)
	var uid_hex := ""                  ## the HELLO's player id as hex, "" = anonymous (owner key of Spot Builder pieces)
	# what the server itself saw of the rider, for the combo validator
	var heat_log := PackedInt64Array() ## (ms, heat) pairs, oldest first
	var air_start_ms := -1             ## sample time the current flight began (-1 = on the ground)
	var air_log := PackedInt64Array()  ## (end ms, length ms) of finished flights
	var escape_ms := -1000000          ## when the server granted the last pursuit-escape reward
	var escape_cash := 0
	var escape_mult := 1.0
	var busted_ms := -1000000
	var wet_ms := -1000000             ## last time the road was wet while this player was connected
	var combo_ms := -1000000           ## last VALIDATED combo: when, its XP, whether it listed a grind
	var combo_xp := 0
	var combo_grind := false
	var combo_rejected := 0
	var best_score := 0                ## best banked combo since the current map was loaded
	var join_seq := 0                  ## join order (the next map picker is the longest-connected player)
	# last validated bike state (global coordinates)
	var has_state := false
	var gx := 0.0
	var gy := 0.0
	var gz := 0.0
	var vel := Vector3.ZERO
	var speed := 0.0
	var yaw := 0.0
	var flags := 0
	var chunk := 0
	var state_ms := 0                  ## sample time (server clock)
	var recv_ms := 0
	var last_seq := -1
	var record := PackedByteArray()    ## relay record [id][age][body]
	var record_tick := -1
	var last_teleport_ms := -100000
	var teleport_tokens := -1.0                ## flagged teleports left in the bucket (< 0: not filled yet)
	var teleport_refill_ms := 0
	var sim_state: Dictionary = {}     ## WorldSim player state (speed, wheelie, airborne, crashed ...)
	# interest
	var observer: InterestManager.Observer
	var rel_players: Array[Session] = []
	var rel_npcs: Array[NpcAgent] = []
	var rel_player_div := PackedByteArray()    ## relay every n-th tick, parallel to rel_players (distance LOD)
	var rel_npc_div := PackedByteArray()       ## send every n-th NPC tick, parallel to rel_npcs
	var teleport_tick := -1000000              ## record_tick of the last teleport-flagged record
	var sent_rec: Dictionary = {}              ## player id -> record_tick of the record last relayed to this session
	var force_npc: Dictionary = {}
	var last_relay_tick := -1
	var batch_seq := 0
	var npc_seq := 0
	# abuse control
	var lim_state := NetRateLimiter.new(80.0, 40.0)
	var lim_ping := NetRateLimiter.new(8.0, 16.0)
	var lim_event := NetRateLimiter.new(10.0, 20.0)
	var lim_chat := NetRateLimiter.new(1.0, 4.0)
	var lim_bulk := NetRateLimiter.new(0.5, 3.0)
	var lim_npc := NetRateLimiter.new(400.0, 200.0)
	var lim_spot := NetRateLimiter.new(2.0, 4.0)       ## SPOT_RESULT: one per 0.5 s, burst 4
	var lim_piece := NetRateLimiter.new(1.0, 6.0)      ## SPOT_PIECE_ADD / _REMOVE: one a second, burst 6
	var strikes := 0
	var strike_window_ms := 0
	var consecutive_violations := 0
	var violations: Dictionary = {}    ## rule -> how often this session broke it
	var rate_limited := 0
	var malformed := 0
	# stats (application payload bytes)
	var bytes_in := 0
	var bytes_out := 0
	var packets_in := 0
	var packets_out := 0
	var state_bytes_in := 0
	var state_packets_in := 0


var cfg: ServerConfig
var transport: Object
var filter: LanFilter
var interest := InterestManager.new()
var npc_world := NpcWorld.new()
var pursuit := PursuitState.new()
var world := WorldState.new()
var gates := TimingGates.new()
var boards := Leaderboards.new()
## Per-player-id progression ledgers (docs/NETWORK.md 12c). The host points it
## at <state_dir>/players; unopened = in memory only.
var progress := PlayerProgressStore.new()
var validator := ComboBankValidator.new()
## Spot Builder pieces of the loaded map (docs/NETWORK.md 12f). The host points
## `pieces.dir` at <state_dir>/spots; unset = in memory only.
var pieces := SpotPieceStore.new()
## Living world (traffic, pedestrians, police + heat) when a map with a road
## graph is configured (`map`, `sim_bundle`); null = demo cars only.
var sim: WorldSim
var map_id := ""
## Rail spots of the loaded map (named-spot records, docs/NETWORK.md 12b): the
## headless RailCatalog of `map_id`, or of cfg `rail_map` while the server runs
## the demo population without a map. null = no map, every SPOT_RESULT is refused.
var rails: RailCatalog
var rail_map_id := ""                  ## the map the spot records are filed under
## Headless terrain + building line of sight of a streamed map (Oran Park:
## docs/WORLD_STREAMING.md 10), loaded per ACTIVE chunk. null = the map has no
## server collision subset under cfg `rail_dir`; the sim then uses the bundle's
## occluder boxes (Tokyo, grid) or sees through everything.
var world_collision: WorldCollision
## Map selection (docs/NETWORK.md 12a). `map_select=first_player`: the server
## boots in MAP_LOBBY with nothing loaded; the first player to join (the
## picker) chooses one of `map_list`; an empty server returns to the lobby
## after `lobby_grace_s`. `fixed`: MAP_LOADED from the start, as configured.
var map_state := P.MAP_LOADED
var map_list := PackedStringArray()    ## map ids this server can run right now
var default_map := ""                  ## highlighted in the picker (cfg `map` when it is in the list)
var picker_id := 0                     ## lobby: player id allowed to send MAP_SELECT (0 = nobody connected)
var first_player_mode := false
var stat_maps_loaded := 0

var now_ms := 0
var tick_count := 0
var sessions: Dictionary = {}          ## peer id -> Session
var players: Dictionary = {}           ## player id -> Session (READY only)
var shutting_down := false

# counters
var stat_rejected_non_lan := 0
var stat_rejected_handshake := 0
var stat_violations := 0
var stat_violation_rules: Dictionary = {}  ## rule -> count; the sum is stat_violations
var stat_malformed := 0
var stat_rate_limited := 0
var stat_kicks := 0
var stat_bytes_out := 0
var stat_bytes_in := 0
var stat_packets_out := 0
var stat_packets_in := 0
var stat_spot_results := 0             ## accepted SPOT_RESULT messages
var stat_spot_rejected := 0            ## implausible ones (also counted in stat_violations)
var stat_spot_records := 0             ## record changes broadcast
var stat_spot_ignored := 0             ## SPOT_RESULT messages dropped because this server has no rail table
var _rail_warned: Dictionary = {}      ## map id -> true: rail_table_missing was logged
var stat_spot_xp_dropped := 0          ## SPOT_RESULT XP claims without a validated combo behind them
var stat_combo_accepted := 0           ## COMBO_BANKED that passed ComboBankValidator
var stat_combo_rejected := 0           ## implausible ones (also counted in stat_violations)

var _snap := NetBikeSnapshot.new()
var _buf := PackedByteArray()
var _small := PackedByteArray()
var _radar_rec := PackedByteArray()
var _interest_timer := 0.0
var _npc_accum := 0.0
var _radar_timer := 0.0
var _heat_dirty: Dictionary = {}
var _heat_last: Dictionary = {}        ## player id -> heat in the last MSG_HEAT
var _heat_outcome: Dictionary = {}     ## player id -> { outcome, cash, mult, fine } until sent
var _heat_view: Dictionary = {}
var _heat_refresh := 0.0
var _active_sent := PackedInt32Array()
var _npc_players: Array = []
var _positions: Dictionary = {}
var _version := PackedInt32Array([0])
var _inprocess := false
## The server's own bind address when it is bound to one interface: an agent
## connecting from it is on this machine (loopback is not served then).
var local_address := ""
var _far_div := 2
## Spread each NPC tick over two server ticks (NpcWorld.tick `part`): the
## agents with an even id and their batches on the NPC tick, the odd ones on
## the next. Used when the in-process world runs at tick_hz >= 2 x npc_hz;
## halves the cost of the server's most expensive tick. false = one tick.
var npc_split := true
var _npc_second := false
var _bike_near2 := 0.0                 ## squared LOD distances (0 = distance LOD off)
var _bike_far2 := 0.0
var _npc_near2 := 0.0
var _npc_far2 := 0.0
var _empty_s := 0.0                    ## how long a loaded first_player server has had no players
var _join_counter := 0
var _score_rows: Array = []


func _init(p_cfg: ServerConfig, p_transport: Object) -> void:
	cfg = p_cfg
	transport = p_transport
	filter = cfg.make_filter()
	_radar_rec.resize(P.RADAR_RECORD_SIZE)
	world.time_of_day = cfg.f("time_of_day")
	world.day_rate = cfg.f("day_rate")
	world.set_weather(cfg.i("weather"))
	_inprocess = cfg.s("npc_mode") == "inprocess"
	_far_div = cfg.i("npc_far_divisor")
	_bike_near2 = cfg.f("bike_lod_near_m") * cfg.f("bike_lod_near_m")
	_bike_far2 = maxf(cfg.f("bike_lod_far_m"), cfg.f("bike_lod_near_m")) ** 2
	_npc_near2 = cfg.f("npc_lod_near_m") * cfg.f("npc_lod_near_m")
	_npc_far2 = maxf(cfg.f("npc_lod_far_m"), cfg.f("npc_lod_near_m")) ** 2
	_configure_world()
	# The lobby needs the sim in this process: an agent worker (npc_mode=agent)
	# or npc_mode=off keeps the configured map.
	first_player_mode = _inprocess and cfg.s("map_select") == "first_player"
	if first_player_mode:
		map_list = SimMapData.server_map_ids(cfg.s("map"), cfg.s("sim_bundle"))
		default_map = cfg.s("map") if map_list.has(cfg.s("map")) else (map_list[0] if not map_list.is_empty() else "")
		map_state = P.MAP_LOBBY
		ServerLog.info("lobby_ready", {"maps": ",".join(map_list), "default": default_map,
				"grace_s": cfg.f("lobby_grace_s")})
	elif _inprocess:
		_setup_population()
		if not map_id.is_empty():
			map_list.append(map_id)
			default_map = map_id
	gates.max_speed = cfg.f("max_speed")
	progress.max_players = cfg.i("progression_max_players")
	pieces.enabled = cfg.b("spot_builder")
	pieces.per_player = cfg.i("spot_pieces_per_player")
	pieces.per_map = cfg.i("spot_pieces_per_map")
	if map_state == P.MAP_LOADED and rails == null:
		_load_rails()


# Settings of the current (empty) NpcWorld / PursuitState pair. Called once at
# start and again whenever the map is unloaded and both are replaced.
func _configure_world() -> void:
	npc_world.world_seed = cfg.i("world_seed")
	npc_world.per_chunk_cap = cfg.i("npc_per_chunk")
	npc_world.global_cap = cfg.i("npc_global_cap")
	npc_world.deactivate_linger_s = cfg.f("npc_linger_s")
	npc_world.hibernate_keep_s = cfg.f("npc_hibernate_keep_s")
	npc_world.keyframe_ticks = maxi(cfg.i("npc_hz"), 1)
	npc_world.interest = interest
	npc_world.pursuit = pursuit
	npc_world.world_state = world
	pursuit.heat_changed.connect(func(pid: int) -> void: _heat_dirty[pid] = true)
	pursuit.group_changed.connect(_on_group_changed)


# Living world when the configured map has a road graph on this machine,
# otherwise the demo cars (docs/INTEGRATION.md). map_select=fixed only.
func _setup_population() -> void:
	var want := cfg.s("map")
	if not want.is_empty():
		if _start_sim(want):
			return
		ServerLog.warn("sim_unavailable", {"map": want, "bundle": cfg.s("sim_bundle"),
				"hint": "export it with sim/export_sim_bundle.gd; running the demo population"})
	npc_world.register_type(P.NPC_CAR, func() -> NpcAgent: return NpcDemoCar.new(), cfg.i("npc_per_chunk"))


# Builds the WorldSim of `want` into the current (empty) NpcWorld. False when
# this machine has no usable sim data for it; nothing is changed then.
func _start_sim(want: String) -> bool:
	var data := SimMapData.for_server(want, cfg.s("sim_bundle") if want == cfg.s("map") else "")
	if data == null:
		return false
	data.config.detect_contacts = true
	var w := WorldSim.new()
	if not w.setup(data, cfg.i("world_seed"), npc_world, pursuit):
		return false
	sim = w
	map_id = want
	stat_maps_loaded += 1
	_load_rails()
	_load_world_collision()
	sim.heat.escaped.connect(_on_sim_escaped)
	sim.heat.busted.connect(_on_sim_busted)
	ServerLog.info("sim_ready", {"map": want, "source": data.source, "lanes": data.graph.edge_count(),
			"traffic": sim.config.cars + sim.config.vans + sim.config.buses,
			"pedestrians": sim.config.pedestrians, "police": sim.config.police,
			"safehouses": data.safehouses.size()})
	return true


# Back to the lobby: the sim and everything it populated are dropped, the next
# player to join picks again. Only called while no player is connected.
func _unload_map(reason: String) -> void:
	var old := map_id
	if sim != null:
		sim.heat.escaped.disconnect(_on_sim_escaped)
		sim.heat.busted.disconnect(_on_sim_busted)
	npc_world.ctx = null
	world_collision = null
	sim = null
	map_id = ""
	rails = null
	rail_map_id = ""
	pieces.open_map("")                # saves the map's pieces, empties the table
	map_state = P.MAP_LOBBY
	picker_id = 0
	_empty_s = 0.0
	interest = InterestManager.new()
	npc_world = NpcWorld.new()
	pursuit = PursuitState.new()
	_configure_world()
	_active_sent = PackedInt32Array()
	_npc_players.clear()
	_positions.clear()
	_heat_dirty.clear()
	_heat_last.clear()
	_heat_outcome.clear()
	ServerLog.info("map_unloaded", {"map": old, "reason": reason})


## True while the server waits for a player to choose the map.
func in_lobby() -> bool:
	return map_state == P.MAP_LOBBY


func _map_info() -> Dictionary:
	return {"state": map_state, "picker": picker_id if map_state == P.MAP_LOBBY else 0,
		"default": default_map, "maps": map_list}


# Lobby: the longest-connected player chooses. 0 when nobody is there.
func _next_picker() -> int:
	var best: Session = null
	for o: Session in players.values():
		if o.role == P.ROLE_PLAYER and (best == null or o.join_seq < best.join_seq):
			best = o
	return best.player_id if best != null else 0


func player_count() -> int:
	var n := 0
	for s: Session in players.values():
		if s.role == P.ROLE_PLAYER:
			n += 1
	return n


func session_of_player(player_id: int) -> Session:
	return players.get(player_id)


# ============================================================ connections ====

## Returns true when the peer was admitted to the handshake stage.
func peer_connected(peer_id: int, address: String) -> bool:
	if not filter.allows(address):
		# Guard rail: anything not RFC 1918 / loopback is dropped before a
		# single game message is read. No reply is sent.
		stat_rejected_non_lan += 1
		ServerLog.warn("peer_rejected", {"peer": peer_id, "addr": address, "reason": filter.refusal_reason(address),
				"kind": LanFilter.Kind.keys()[LanFilter.classify(address)]})
		transport.disconnect_peer(peer_id, true)
		return false
	if shutting_down or sessions.size() >= cfg.i("max_players") + 8:
		ServerLog.warn("peer_rejected", {"peer": peer_id, "addr": address, "reason": "busy"})
		transport.disconnect_peer(peer_id, true)
		return false
	var s := Session.new()
	s.peer_id = peer_id
	s.address = address
	s.connected_ms = now_ms
	sessions[peer_id] = s
	ServerLog.info("peer_connected", {"peer": peer_id, "addr": address})
	return true


func peer_disconnected(peer_id: int) -> void:
	var s: Session = sessions.get(peer_id)
	if s == null:
		return
	sessions.erase(peer_id)
	if s.state == ST_READY:
		_drop_player(s, 0)
	_log_violation_summary(s)
	ServerLog.info("peer_disconnected", {"peer": peer_id, "id": s.player_id, "name": s.name})


func _drop_player(s: Session, reason: int) -> void:
	players.erase(s.player_id)
	interest.remove_observer(s.player_id)
	interest.remove_entity(s.player_id)
	pursuit.remove_player(s.player_id)
	gates.remove_player(s.player_id)
	_heat_dirty.erase(s.player_id)
	_heat_last.erase(s.player_id)
	_heat_outcome.erase(s.player_id)
	if sim != null:
		sim.remove_player(s.player_id)
	if s.role == P.ROLE_AGENT:
		npc_world.remove_owner(s.player_id)
	if s.progress != null:
		s.progress.last_seen = int(Time.get_unix_time_from_system())
		progress.mark(s.progress)
		progress.save_dirty()
	for o: Session in players.values():
		var at := o.rel_players.find(s)
		if at >= 0:
			o.rel_players.remove_at(at)
			if at < o.rel_player_div.size():
				o.rel_player_div.remove_at(at)
		o.sent_rec.erase(s.player_id)
	_broadcast(NetMessages.encode_player_leave(s.player_id, reason), P.CH_EVENT)
	if s.role == P.ROLE_PLAYER:
		# The picker left before choosing: the next player gets the picker.
		if map_state == P.MAP_LOBBY and s.player_id == picker_id:
			picker_id = _next_picker()
			if picker_id != 0:
				_broadcast(NetMessages.encode_map_changed(P.MAP_LOBBY, "", picker_id), P.CH_EVENT)
			ServerLog.info("map_picker", {"id": picker_id, "reason": "previous picker left"})
		_broadcast_scoreboard()
	ServerLog.info("player_left", {"id": s.player_id, "name": s.name, "role": s.role,
			"players": player_count()})


# One line per ending session that broke any rule: what and how often.
func _log_violation_summary(s: Session) -> void:
	if s.violations.is_empty() and s.malformed == 0 and s.rate_limited == 0:
		return
	var parts := PackedStringArray()
	for rule: String in s.violations:
		parts.append("%s=%d" % [rule, s.violations[rule]])
	parts.sort()
	ServerLog.warn("violations_summary", {"peer": s.peer_id, "id": s.player_id, "name": s.name, "addr": s.address,
			"rules": ",".join(parts) if not parts.is_empty() else "none", "malformed": s.malformed,
			"rate_limited": s.rate_limited})


func _reject(s: Session, reason: int) -> void:
	stat_rejected_handshake += 1
	ServerLog.warn("handshake_rejected", {"peer": s.peer_id, "addr": s.address, "reason": reason,
			"text": P.reject_text(reason)})
	_send(s, NetMessages.encode_reject(reason, P.reject_text(reason)), P.CH_EVENT, true)
	sessions.erase(s.peer_id)
	transport.disconnect_peer(s.peer_id, false)


func kick(s: Session, text: String) -> void:
	stat_kicks += 1
	ServerLog.warn("player_kicked", {"id": s.player_id, "name": s.name, "reason": text})
	_send(s, NetMessages.encode_notice(P.NOTICE_KICK, text), P.CH_EVENT, true)
	_log_violation_summary(s)
	sessions.erase(s.peer_id)
	if s.state == ST_READY:
		_drop_player(s, P.REJECT_KICKED)
	transport.disconnect_peer(s.peer_id, false)


## Tells everyone the server is going away. The host then flushes and closes.
## Source ranges the address filter accepts, for the start-up log line.
func filter_cidrs() -> PackedStringArray:
	var out := PackedStringArray(["127.0.0.0/8"])
	if cfg.lan_cidr_list.is_empty():
		out.append_array(["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"])
	else:
		out.append_array(cfg.lan_cidr_list)
	for c: String in cfg.s("allow_cidrs").split(",", false):
		out.append(c.strip_edges())
	return out


func begin_shutdown(text: String = "server shutting down") -> void:
	if shutting_down:
		return
	shutting_down = true
	_broadcast(NetMessages.encode_notice(P.NOTICE_SHUTDOWN, text), P.CH_EVENT)
	ServerLog.info("shutdown_notified", {"players": players.size()})


# ================================================================ packets ====

func packet(peer_id: int, data: PackedByteArray) -> void:
	var s: Session = sessions.get(peer_id)
	if s == null:
		return                         # never admitted (e.g. non-LAN): ignore everything
	var n := data.size()
	stat_bytes_in += n
	stat_packets_in += 1
	s.bytes_in += n
	s.packets_in += 1
	var type := NetMessages.peek_type(data, _version)
	if type < 0:
		_malformed(s, "size")
		return
	if s.state == ST_PENDING:
		if type == P.MSG_HELLO:
			_on_hello(s, data)
		else:
			_malformed(s, "before_hello")
		return
	if _version[0] != P.PROTOCOL_VERSION:
		_malformed(s, "version")
		return
	match type:
		P.MSG_BIKE_STATE:
			_on_bike_state(s, data)
		P.MSG_PING:
			if n == 6 and s.lim_ping.allow(now_ms):
				NetCodec.encode_pong(_small, data.decode_u32(2), now_ms)
				_send(s, _small, P.CH_STATE, false)
		P.MSG_NPC_BATCH:
			_on_npc_batch(s, data)
		P.MSG_NPC_DESPAWN:
			if s.role == P.ROLE_AGENT and s.lim_event.allow(now_ms):
				for id: int in NetMessages.decode_id_list(data):
					npc_world.remove_puppet(id, s.player_id)
		P.MSG_LOADOUT:
			_on_loadout(s, data)
		P.MSG_COMBO_BANKED:
			_on_combo(s, data)
		P.MSG_GATE_CROSS:
			_on_gate(s, data)
		P.MSG_CHAT:
			_on_chat(s, data)
		P.MSG_MAP_SELECT:
			_on_map_select(s, data)
		P.MSG_PLAYER_MODE:
			_on_player_mode(s, data)
		P.MSG_SPOT_RESULT:
			_on_spot_result(s, data)
		P.MSG_PLAYER_INFO:
			_on_player_info(s, data)
		P.MSG_SPOT_PIECE_ADD:
			_on_piece_add(s, data)
		P.MSG_SPOT_PIECE_REMOVE:
			_on_piece_remove(s, data)
		_:
			_malformed(s, "type_%d" % type)


func _malformed(s: Session, why: String) -> void:
	stat_malformed += 1
	s.malformed += 1
	if s.malformed <= 3 or s.malformed % 100 == 0:
		ServerLog.warn("packet_malformed", {"peer": s.peer_id, "id": s.player_id, "name": s.name, "addr": s.address,
				"why": why, "count": s.malformed})
	if s.malformed > 200:
		kick(s, "too many malformed packets")


func _limited(s: Session, what: String = "") -> void:
	stat_rate_limited += 1
	s.rate_limited += 1
	if s.rate_limited <= 5 or s.rate_limited % 100 == 0:
		ServerLog.warn("rate_limited", {"peer": s.peer_id, "id": s.player_id, "name": s.name, "addr": s.address,
				"limiter": what, "count": s.rate_limited})
	_strike(s, 1)


func _strike(s: Session, n: int) -> void:
	if now_ms - s.strike_window_ms > STRIKE_WINDOW_MS:
		s.strike_window_ms = now_ms
		s.strikes = 0
	s.strikes += n
	if s.strikes > cfg.i("strike_limit"):
		kick(s, "too many protocol violations")


## Counts one protocol / plausibility violation and logs WHICH rule fired and
## for WHOM: every one of the first VIOLATION_LOG_FIRST per session and rule,
## after that every VIOLATION_LOG_EVERY-th (a client that streams bad
## snapshots at 60 Hz must not fill the disk). `stat_violations` in the stats
## line is the sum of `stat_violation_rules`; a session's own tally is logged
## when it ends (`violations_summary`).
func _violation(s: Session, rule: String, detail: Dictionary = {}) -> void:
	stat_violations += 1
	stat_violation_rules[rule] = int(stat_violation_rules.get(rule, 0)) + 1
	var n := 1
	var who := {"peer": 0, "id": 0, "name": "", "addr": ""}
	if s != null:
		n = int(s.violations.get(rule, 0)) + 1
		s.violations[rule] = n
		who = {"peer": s.peer_id, "id": s.player_id, "name": s.name, "addr": s.address}
	if n <= VIOLATION_LOG_FIRST or n % VIOLATION_LOG_EVERY == 0:
		var line := {"rule": rule}
		line.merge(who)
		line["count"] = n
		line["total"] = stat_violations
		line.merge(detail)
		ServerLog.warn("violation", line)


## "rule=count,rule=count" of everything counted so far (stats line).
func violation_rules_text() -> String:
	var parts := PackedStringArray()
	for rule: String in stat_violation_rules:
		parts.append("%s=%d" % [rule, stat_violation_rules[rule]])
	parts.sort()
	return ",".join(parts) if not parts.is_empty() else "none"



# ---------------------------------------------------------------- HELLO -----

func _on_hello(s: Session, data: PackedByteArray) -> void:
	var h := NetMessages.decode_hello(data)
	if h.is_empty():
		_reject(s, P.REJECT_BAD_HELLO)
		return
	if h.proto != P.PROTOCOL_VERSION or _version[0] != P.PROTOCOL_VERSION:
		_reject(s, P.REJECT_PROTOCOL)
		return
	if cfg.b("require_game_version") and h.game_version != P.game_version():
		_reject(s, P.REJECT_GAME_VERSION)
		return
	if h.role == P.ROLE_AGENT:
		if cfg.s("npc_mode") != "agent" \
				or not (LanFilter.is_loopback(s.address) or cfg.b("agent_allow_lan")
					or (not local_address.is_empty() and s.address == local_address)):
			_reject(s, P.REJECT_AGENT_NOT_LOCAL)
			return
	elif h.role == P.ROLE_PLAYER:
		if player_count() >= cfg.i("max_players"):
			_reject(s, P.REJECT_FULL)
			return
	else:
		_reject(s, P.REJECT_BAD_HELLO)
		return
	var pid := _free_player_id()
	if pid == 0:
		_reject(s, P.REJECT_FULL)
		return
	s.player_id = pid
	s.id = pid
	s.role = h.role
	s.name = _unique_name(h.name if not (h.name as String).is_empty() else "Rider %d" % pid)
	s.bike_id = h.bike_id
	s.spec_json = h.spec_json if not NetMessages.spec_from_json(h.spec_json).is_empty() else ""
	s.mode = h.mode
	s.bike_tier = bike_tier_of(s.bike_id, h.tier)
	s.level = h.level
	s.title = h.title
	if s.role == P.ROLE_PLAYER:
		s.uid_hex = PlayerProgressStore.uid_hex(h.uid)
	if s.role == P.ROLE_PLAYER and cfg.b("progression"):
		s.progress = progress.load_player(h.uid, s.name, int(Time.get_unix_time_from_system()))
	_join_counter += 1
	s.join_seq = _join_counter
	s.state = ST_READY
	s.record.resize(P.BIKE_RECORD_PREFIX)
	if map_state == P.MAP_LOBBY and s.role == P.ROLE_PLAYER and picker_id == 0:
		picker_id = pid
		ServerLog.info("map_picker", {"id": pid, "name": s.name, "reason": "first player in the lobby"})

	var roster: Array = []
	for o: Session in players.values():
		roster.append(_roster_entry(o))
	players[pid] = s
	_send(s, NetMessages.encode_welcome(pid, cfg.i("max_players"), cfg.i("tick_hz"), cfg.i("npc_hz"),
			cfg.i("world_seed"), now_ms, cfg.s("name"), P.game_version(), world.to_dict(), roster, map_id, _map_info()),
			P.CH_EVENT, true)
	# Everyone else's loadout to the newcomer, the newcomer's to everyone else.
	for o: Session in players.values():
		if o != s and not o.spec_json.is_empty():
			_send(s, NetMessages.encode_player_loadout(o.player_id, o.bike_id, o.spec_json), P.CH_BULK, true)
	var join := NetMessages.encode_player_join(_roster_entry(s))
	for o: Session in players.values():
		if o != s:
			_send(o, join, P.CH_EVENT, true)
			if not s.spec_json.is_empty():
				_send(o, NetMessages.encode_player_loadout(pid, s.bike_id, s.spec_json), P.CH_BULK, true)
	for board: String in boards.board_names():
		_send(s, NetMessages.encode_leaderboard(board, boards.top(board, P.MAX_LEADERBOARD_ENTRIES)), P.CH_EVENT, true)
	if s.role == P.ROLE_PLAYER:
		_send_spot_table(s)
		_send_piece_table(s)
		if s.progress != null:
			_send(s, NetMessages.encode_progression(PlayerProgressStore.to_wire(s.progress)), P.CH_BULK, true)
			s.progress.first_visit = false
	for o: Session in players.values():
		if pursuit.get_heat(o.player_id) > 0:
			_send(s, _heat_message(o.player_id), P.CH_EVENT, true)
	if s.role == P.ROLE_AGENT:
		s.observer = interest.add_observer(pid, 0.0, 0.0, true, false)
		_send_agent_chunks(s)
	else:
		_empty_s = 0.0
		_broadcast_scoreboard()
	ServerLog.info("player_joined", {"id": pid, "name": s.name, "role": s.role, "addr": s.address,
			"mode": P.MODE_NAMES[s.mode], "map": map_id, "lobby": map_state == P.MAP_LOBBY,
			"bike": s.bike_id, "tier": s.bike_tier, "level": s.level, "title": String(P.TITLE_IDS[s.title]),
			"ledger": (s.progress.hex.substr(0, 8) if s.progress != null and not s.progress.hex.is_empty() else "none"),
			"ledger_xp": s.progress.prog.xp_total if s.progress != null else 0,
			"spec_bytes": s.spec_json.length(), "players": player_count()})


func _free_player_id() -> int:
	for i: int in range(P.ID_PLAYER_FIRST, P.ID_PLAYER_LAST + 1):
		if not players.has(i):
			return i
	return 0


func _unique_name(want: String) -> String:
	var name := want
	var n := 2
	var clash := true
	while clash:
		clash = false
		for o: Session in players.values():
			if o.name == name:
				clash = true
				name = "%s (%d)" % [want.substr(0, P.MAX_NAME_BYTES - 5), n]
				n += 1
				break
	return name


func _roster_entry(s: Session) -> Dictionary:
	return {"id": s.player_id, "role": s.role, "heat": pursuit.get_heat(s.player_id),
		"spec_hash": NetMessages.spec_hash(s.spec_json), "name": s.name, "bike_id": s.bike_id, "mode": s.mode,
		"level": s.level, "title": s.title}


static var _catalog_tiers: Dictionary = {}

## Garage tier (1..4) of a bike id: the server's own copy of the bike roster
## (res://data/bikes.gd is in the server pack) decides; an id the roster does
## not have falls back to the tier the client sent (0 = unknown: the combo
## validator then assumes the most generous class).
static func bike_tier_of(bike_id: String, claimed: int) -> int:
	if _catalog_tiers.is_empty():
		for b: Dictionary in BikeData.BIKES:
			_catalog_tiers[String(b.get("id", ""))] = int(b.get("tier", 0))
	if _catalog_tiers.has(bike_id):
		return int(_catalog_tiers[bike_id])
	return clampi(claimed, 0, P.MAX_BIKE_TIER)


# ----------------------------------------------------------- BIKE_STATE -----

func _on_bike_state(s: Session, data: PackedByteArray) -> void:
	if s.role != P.ROLE_PLAYER:
		_malformed(s, "state_from_agent")
		return
	if not s.lim_state.allow(now_ms):
		_limited(s, "state")
		return
	var snap := _snap
	if not NetCodec.decode_bike_state(data, snap):
		_malformed(s, "bike_state")
		return
	s.state_bytes_in += data.size()
	s.state_packets_in += 1
	if s.last_seq >= 0 and NetCodec.seq_diff(snap.seq, s.last_seq) <= 0:
		return                         # duplicate / out of order
	s.last_seq = snap.seq
	# Client stamps are trusted only near the server clock.
	var t := snap.time_ms
	var skew := NetCodec.time_diff(t, now_ms)
	if skew > 100 or skew < -500:
		t = now_ms
	var gx := snap.global_x()
	var gz := snap.global_z()
	var gy := snap.local.y
	var v := snap.lin_vel
	var speed := v.length()
	var teleport := (snap.flags & P.BF_TELEPORT) != 0
	var why := ""
	if speed > cfg.f("max_speed"):
		why = "speed"
	elif s.has_state:
		var dt := maxf(NetCodec.time_diff(t, s.state_ms) * 0.001, 1.0 / 240.0)
		if teleport:
			# Flagged repositions (reset key, back-to-spawn, put-backs, event
			# starts) are legitimate but rationed: a bucket of `teleport_burst`
			# refilled at one per second, so two quick resets pass and a
			# client cannot hop around the map with the flag.
			var burst := maxf(cfg.f("teleport_burst"), 1.0)
			if s.teleport_tokens < 0.0:
				s.teleport_tokens = burst
			else:
				s.teleport_tokens = minf(burst, s.teleport_tokens + maxf(float(now_ms - s.teleport_refill_ms), 0.0) * 0.001)
			s.teleport_refill_ms = now_ms
			if s.teleport_tokens < 1.0:
				why = "teleport_rate"
			else:
				s.teleport_tokens -= 1.0
		else:
			var dx := gx - s.gx
			var dy := gy - s.gy
			var dz := gz - s.gz
			var dist := sqrt(dx * dx + dy * dy + dz * dz)
			# Never tighter than twice what an honest client flags by itself
			# (NetBikeSource.is_reposition), whatever the config says.
			if dist > maxf(speed, s.speed) * dt * 1.5 + maxf(cfg.f("teleport_slack_m"), 2.0 * P.TELEPORT_FLAG_SLACK_M):
				why = "teleport"
			elif InterestManager.chunk_distance(s.chunk, snap.chunk) > 1:
				why = "chunk_jump"
			elif (snap.flags & P.BF_CRASHED) == 0 and (v - s.vel).length() > cfg.f("max_accel") * maxf(dt, 0.05):
				why = "accel"
	if not why.is_empty():
		s.consecutive_violations += 1
		_violation(s, "sanity_" + why, {"speed": speed, "seq": snap.seq, "chunk": snap.chunk,
				"consecutive": s.consecutive_violations})
		if s.consecutive_violations == 1 or s.consecutive_violations % 60 == 0:
			ServerLog.warn("sanity_violation", {"id": s.player_id, "name": s.name, "check": why,
					"speed": speed, "count": s.consecutive_violations})
		_strike(s, 1)
		if s.consecutive_violations < VIOLATION_RESYNC or not sessions.has(s.peer_id):
			return                     # dropped: not relayed, baseline unchanged
		# The client insists: accept its state as a new baseline, relayed as a
		# teleport so nobody interpolates through the jump.
		teleport = true
		ServerLog.warn("sanity_resync", {"id": s.player_id, "check": why})
	s.consecutive_violations = 0
	if teleport:
		s.last_teleport_ms = now_ms
	_track_air(s, (snap.flags & P.BF_AIRBORNE) != 0 and (snap.flags & (P.BF_CRASHED | P.BF_RAGDOLL)) == 0, t)
	if sim != null:
		_feed_sim_state(s, snap.flags, speed, Vector3(gx, gy, gz))
		s.sim_state[&"stunting"] = snap.stunting
		s.sim_state[&"covered"] = snap.covered or _server_covered(gx, gy, gz)
	s.gx = gx
	s.gy = gy
	s.gz = gz
	s.vel = v
	s.speed = speed
	s.flags = snap.flags
	s.chunk = snap.chunk
	s.yaw = NetCodec.yaw_of(snap.rot)
	s.state_ms = t
	s.recv_ms = now_ms
	NetCodec.make_bike_record(s.record, s.player_id, data)
	if teleport and (snap.flags & P.BF_TELEPORT) == 0:
		var fo := P.BIKE_RECORD_PREFIX + 35
		s.record.encode_u16(fo, s.record.decode_u16(fo) | P.BF_TELEPORT)
	s.record_tick = tick_count + 1     # first relayed by the next tick
	if teleport:
		s.teleport_tick = s.record_tick
	if not s.has_state:
		s.has_state = true
		interest.set_entity(s.player_id, gx, gz)
		s.observer = interest.add_observer(s.player_id, gx, gz)
		_interest_timer = 0.0          # recompute relevance on the next tick
		ServerLog.info("player_spawned", {"id": s.player_id, "chunk": s.chunk,
				"cx": s.chunk & 15, "cz": s.chunk >> 4})


# What the police and pedestrians may know about a rider, from the snapshot
# flags (the server has no bike telemetry): wheelie = rear wheel down, front
# up, moving. A crash is forwarded once, on the rising edge.
func _feed_sim_state(s: Session, flags: int, speed: float, pos: Vector3) -> void:
	var st := s.sim_state
	var airborne := (flags & P.BF_AIRBORNE) != 0
	var crashed := (flags & (P.BF_CRASHED | P.BF_RAGDOLL)) != 0
	st[&"speed"] = speed
	st[&"airborne"] = airborne
	st[&"wheelie"] = not airborne and speed > 3.0 and (flags & P.BF_REAR_GROUNDED) != 0 and (flags & P.BF_FRONT_GROUNDED) == 0
	if crashed and not bool(st.get(&"crashed", false)) and s.has_state:
		sim.report_event(&"crash", s.player_id, pos, {"intensity": clampf(s.speed / 15.0, 0.3, 1.0)})
	st[&"crashed"] = crashed


# Flights the server saw (airborne flag of accepted snapshots, sample times):
# the combo validator bounds flips / 360s with them.
func _track_air(s: Session, airborne: bool, t_ms: int) -> void:
	if airborne:
		if s.air_start_ms < 0:
			s.air_start_ms = t_ms
	elif s.air_start_ms >= 0:
		var length := NetCodec.time_diff(t_ms, s.air_start_ms)
		s.air_start_ms = -1
		if length > 0:
			if s.air_log.size() >= AIR_SEGMENTS * 2:
				s.air_log = s.air_log.slice(2)
			s.air_log.append(now_ms)
			s.air_log.append(mini(length, 60000))


## { max_air_s, air_total_s } of the last `window_ms`.
func _air_seen(s: Session, window_ms: int) -> Dictionary:
	var longest := 0
	var total := 0
	var i := 0
	while i < s.air_log.size():
		if now_ms - s.air_log[i] <= window_ms:
			longest = maxi(longest, s.air_log[i + 1])
			total += s.air_log[i + 1]
		i += 2
	if s.air_start_ms >= 0:
		var run := clampi(NetCodec.time_diff(s.state_ms, s.air_start_ms), 0, 60000)
		longest = maxi(longest, run)
		total += run
	return {"max_air_s": longest * 0.001, "air_total_s": total * 0.001}


func _note_heat(s: Session, heat: int) -> void:
	if s.heat_log.size() >= 64:
		s.heat_log = s.heat_log.slice(2)
	s.heat_log.append(now_ms)
	s.heat_log.append(heat)


## The highest heat the player had in the last `window_ms` (the server's own
## pursuit state, never the client's word).
func _heat_peak(s: Session, window_ms: int) -> int:
	var peak := pursuit.get_heat(s.player_id)
	var i := s.heat_log.size() - 2
	while i >= 0:
		peak = maxi(peak, int(s.heat_log[i + 1]))
		if now_ms - s.heat_log[i] > window_ms:
			break                      # the level that was current when the window opened
		i -= 2
	return peak


# The server's own idea of "under a roof" where it has building data (Oran
# Park: WorldCollision prisms). Elsewhere only the client's flag counts.
func _server_covered(_gx: float, _gy: float, _gz: float) -> bool:
	return false


# ------------------------------------------------------- reliable events ----

func _on_loadout(s: Session, data: PackedByteArray) -> void:
	if not s.lim_bulk.allow(now_ms):
		_limited(s, "bulk")
		return
	var d := NetMessages.decode_loadout(data)
	if d.is_empty():
		_malformed(s, "loadout")
		return
	if not (d.spec_json as String).is_empty() and NetMessages.spec_from_json(d.spec_json).is_empty():
		_malformed(s, "loadout_spec")
		return
	s.bike_id = d.bike_id
	s.spec_json = d.spec_json
	s.bike_tier = bike_tier_of(s.bike_id, d.tier)
	var msg := NetMessages.encode_player_loadout(s.player_id, s.bike_id, s.spec_json)
	for o: Session in players.values():
		if o != s:
			_send(o, msg, P.CH_BULK, true)
	ServerLog.info("loadout_changed", {"id": s.player_id, "bike": s.bike_id, "tier": s.bike_tier})


# A banked combo (docs/NETWORK.md 12d). The client scores; the server decides
# whether the claim is plausible for THIS player right now - with its own
# pursuit heat, its own bike tier, the flights it saw, the rewards it granted -
# and only then lets it touch the boards, the scoreboard, the ledger and (via
# combo_xp) the rail spot XP records.
func _on_combo(s: Session, data: PackedByteArray) -> void:
	if s.role != P.ROLE_PLAYER:
		_malformed(s, "combo_from_agent")
		return
	if not s.lim_event.allow(now_ms, 4.0):
		_limited(s, "event_combo")
		return
	var d := NetMessages.decode_combo_banked(data)
	if d.is_empty():
		_malformed(s, "combo")
		return
	var ids: Array = d.stunt_ids
	var window := int(float(d.duration_s) * 1000.0) + COMBO_WINDOW_SLACK_MS
	var ctx := _air_seen(s, window)
	ctx["heat"] = _heat_peak(s, window)
	ctx["bike_tier"] = s.bike_tier
	ctx["wet_possible"] = world.wetness > 0.01 or now_ms - s.wet_ms < 60000
	var bonus := 0
	if now_ms - s.escape_ms <= ESCAPE_GRANT_MS and ids.has(&"pursuit_escape"):
		bonus += s.escape_cash
		ctx["cash_payout_multiplier"] = s.escape_mult
	bonus += ids.count(&"time_trial") * cfg.i("combo_purse_cap")
	ctx["bonus_cash"] = bonus
	var r := validator.validate(ids, d.duration_s, int(d.mode), int(d.xp), int(d.cash), ctx)
	var why := String(r.reason)
	if r.ok and (int(d.xp) > boards.max_combo_score or (int(d.xp) <= 0 and int(d.cash) <= 0)):
		r.ok = false
		why = "out_of_range"
	if not r.ok:
		_violation(s, "combo_" + why, {"xp": d.xp, "cash": d.cash})
		stat_combo_rejected += 1
		s.combo_rejected += 1
		ServerLog.warn("combo_rejected", {"id": s.player_id, "name": s.name, "reason": why, "detail": r.detail,
				"xp": d.xp, "cash": d.cash, "stunts": ids.size(), "duration_s": d.duration_s,
				"heat": ctx.heat, "tier": s.bike_tier, "air_s": ctx.max_air_s, "count": s.combo_rejected})
		_send(s, NetMessages.encode_notice(P.NOTICE_INFO, "Combo not counted by the server (%s)" % why), P.CH_EVENT, true)
		_strike(s, 1)
		return
	stat_combo_accepted += 1
	var score: int = d.xp
	s.combo_ms = now_ms
	s.combo_xp = score
	s.combo_grind = ids.has(&"grind_5050") or ids.has(&"grind_feeble") or ids.has(&"rail_transfer")
	s.escape_ms = -1000000             # a granted reward is spent by the combo that carried it
	if sim != null and s.has_state:
		sim.report_event(&"stunt", s.player_id, Vector3(s.gx, s.gy, s.gz), {"points": score})
	var improved := false
	if score > 0:
		boards.add("total_score", s.name, score)
		_broadcast(NetMessages.encode_leaderboard("total_score", boards.top("total_score", P.MAX_LEADERBOARD_ENTRIES)), P.CH_EVENT)
		if boards.submit("best_combo", s.name, score):
			_broadcast(NetMessages.encode_leaderboard("best_combo", boards.top("best_combo", P.MAX_LEADERBOARD_ENTRIES)), P.CH_EVENT)
		# Session scoreboard: best single banked combo since this map was loaded.
		improved = score > s.best_score
		if improved:
			s.best_score = score
			_broadcast_scoreboard()
	if s.progress != null:
		progress.apply_combo(s.progress, score, int(d.cash), ids, d.duration_s, s.bike_tier)
		_send(s, NetMessages.encode_progression(PlayerProgressStore.to_wire(s.progress)), P.CH_BULK, true)
		# LAN prestige: XP this server has validated, per name (docs/NETWORK.md 12c).
		if boards.submit("lan_xp", s.name, s.progress.prog.xp_total):
			_broadcast(NetMessages.encode_leaderboard("lan_xp", boards.top("lan_xp", P.MAX_LEADERBOARD_ENTRIES)), P.CH_EVENT)
	ServerLog.info("combo_banked", {"id": s.player_id, "name": s.name, "score": score, "cash": d.cash,
			"stunts": ids.size(), "duration_s": d.duration_s, "mode": P.MODE_NAMES[int(d.mode)],
			"max_xp": r.max_xp, "max_cash": r.max_cash, "heat": ctx.heat, "tier": s.bike_tier,
			"session_best": s.best_score, "improved": improved,
			"ledger_xp": s.progress.prog.xp_total if s.progress != null else 0})


# Name-tag data changed (level up, another title picked).
func _on_player_info(s: Session, data: PackedByteArray) -> void:
	if not s.lim_event.allow(now_ms):
		_limited(s, "event")
		return
	var d := NetMessages.decode_player_info_c2s(data)
	if d.is_empty() or s.role != P.ROLE_PLAYER:
		_malformed(s, "player_info")
		return
	if s.level == int(d.level) and s.title == int(d.title):
		return
	s.level = d.level
	s.title = d.title
	_broadcast(NetMessages.encode_player_info_relay(s.player_id, s.level, s.title), P.CH_EVENT)
	ServerLog.info("player_info", {"id": s.player_id, "name": s.name, "level": s.level, "title": String(P.TITLE_IDS[s.title])})


func _on_gate(s: Session, data: PackedByteArray) -> void:
	if not s.lim_event.allow(now_ms):
		_limited(s, "event")
		return
	var d := NetMessages.decode_gate_cross(data)
	if d.is_empty() or not s.has_state:
		_malformed(s, "gate")
		return
	var res := gates.report_crossing(s.player_id, d.venue, d.gate, d.time_ms, now_ms,
			Vector3(s.gx, s.gy, s.gz), s.speed, now_ms - s.recv_ms)
	var kind := -1
	match res:
		TimingGates.Result.START: kind = P.RACE_START
		TimingGates.Result.SECTOR: kind = P.RACE_SECTOR
		TimingGates.Result.LAP: kind = P.RACE_LAP
		TimingGates.Result.INVALID: kind = P.RACE_INVALID
	if kind < 0:
		return
	var best := 0
	if res == TimingGates.Result.LAP:
		var board := lap_board(d.venue, s.mode)
		if boards.submit(board, s.name, gates.out_time_ms):
			_broadcast(NetMessages.encode_leaderboard(board, boards.top(board, P.MAX_LEADERBOARD_ENTRIES)), P.CH_EVENT)
		best = boards.get_value(board, s.name)
	_broadcast(NetMessages.encode_race_event(kind, s.player_id, d.venue, d.gate, gates.out_lap,
			gates.out_time_ms, best, gates.out_reason), P.CH_EVENT)
	ServerLog.info("race_event", {"id": s.player_id, "kind": kind, "venue": d.venue, "gate": d.gate,
			"lap": gates.out_lap, "ms": gates.out_time_ms, "reason": gates.out_reason})


## Lap board of a venue for one handling mode. Realistic keeps the name the
## boards always had ("lap:<venue>": existing rows are realistic laps), arcade
## laps go to "lap:<venue>:arcade" and never displace them.
static func lap_board(venue: int, mode: int) -> String:
	return "lap:%d" % venue if mode == P.MODE_REALISTIC else "lap:%d:%s" % [venue, P.MODE_NAMES[mode]]


# ------------------------------------------------- map selection / modes ----

func _on_map_select(s: Session, data: PackedByteArray) -> void:
	if not s.lim_event.allow(now_ms):
		_limited(s, "event")
		return
	var d := NetMessages.decode_map_select(data)
	if d.is_empty():
		_malformed(s, "map_select")
		return
	var want: String = d.map_id
	var why := ""
	if s.role != P.ROLE_PLAYER:
		why = "not a player"
	elif not first_player_mode or map_state != P.MAP_LOBBY:
		why = "the map is already chosen"
	elif s.player_id != picker_id:
		why = "another player is choosing the map"
	elif not map_list.has(want):
		why = "this server does not offer that map"
	if why.is_empty():
		var t0 := Time.get_ticks_msec()
		if _start_sim(want):
			map_state = P.MAP_LOADED
			_empty_s = 0.0
			_active_sent = PackedInt32Array()      # activate the chunks around the riders on the next interest pass
			_interest_timer = 0.0
			_reset_scores()
			_broadcast(NetMessages.encode_map_changed(P.MAP_LOADED, map_id, s.player_id), P.CH_EVENT)
			_broadcast_scoreboard()
			for o: Session in players.values():
				if o.role == P.ROLE_PLAYER:
					_send_spot_table(o)
					_send_piece_table(o)
			ServerLog.info("map_selected", {"map": map_id, "by": s.player_id, "name": s.name,
					"load_ms": Time.get_ticks_msec() - t0, "players": player_count()})
			return
		why = "the map data could not be loaded"
		map_list.remove_at(map_list.find(want))
	_violation(s, "map_select", {"map": want, "reason": why})
	ServerLog.warn("map_select_rejected", {"id": s.player_id, "name": s.name, "map": want, "reason": why})
	_send(s, NetMessages.encode_notice(P.NOTICE_INFO, "Map selection refused: " + why), P.CH_EVENT, true)


func _on_player_mode(s: Session, data: PackedByteArray) -> void:
	if not s.lim_event.allow(now_ms):
		_limited(s, "event")
		return
	var d := NetMessages.decode_player_mode_c2s(data)
	if d.is_empty() or s.role != P.ROLE_PLAYER:
		_malformed(s, "player_mode")
		return
	if s.mode == int(d.mode):
		return
	s.mode = d.mode
	_broadcast(NetMessages.encode_player_mode_relay(s.player_id, s.mode), P.CH_EVENT)
	_broadcast_scoreboard()
	ServerLog.info("player_mode", {"id": s.player_id, "name": s.name, "mode": P.MODE_NAMES[s.mode]})


# ------------------------------------------------------ rail spot records ----

# Builds the headless rail catalog (spot table only: no chunk is parsed, no
# node is created) of the loaded map. Called when a map loads.
func _load_rails() -> void:
	var id := map_id if not map_id.is_empty() else cfg.s("rail_map")
	rails = null
	rail_map_id = ""
	# The placed pieces are filed under the same map id as the rail records.
	if pieces.map_id != id or pieces.count() == 0:
		var restored := pieces.open_map(id)
		if not id.is_empty() and pieces.enabled:
			ServerLog.info("spot_pieces_loaded", {"map": id, "pieces": restored, "per_player": pieces.per_player,
					"per_map": pieces.per_map, "file": pieces.path_of(id) if not pieces.dir.is_empty() else "memory"})
	if id.is_empty():
		_warn_no_rail_table("", "no map is loaded and `rail_map` is not set")
		return
	var t0 := Time.get_ticks_usec()
	rails = RailCatalog.for_map(id, cfg.s("rail_dir"))
	rail_map_id = id
	ServerLog.info("rails_loaded", {"map": id, "spots": rails.spots.size(), "dir": cfg.s("rail_dir"),
			"ms": (Time.get_ticks_usec() - t0) / 1000.0})
	if rails.spots.is_empty():
		_warn_no_rail_table(id, "no rail spots found under `rail_dir`")


# Said once per map when the server runs without a rail spot table: grinds on
# named rails are then ignored (not recorded, not a violation), because the
# clients have the table and the server cannot tell a real spot from a made-up one.
func _warn_no_rail_table(id: String, why: String) -> void:
	if _rail_warned.has(id):
		return
	_rail_warned[id] = true
	ServerLog.warn("rail_table_missing", {"map": id, "dir": cfg.s("rail_dir"), "why": why,
			"effect": "rail spot records are off: SPOT_RESULT is ignored",
			"hint": "a server without a loaded map takes its table from rail_map=<map id>"})


func _has_rail_table() -> bool:
	return rails != null and not rails.spots.is_empty()


# The streamed map (oran_park) brings height fields and
# building footprints for the server: police / helicopter line of sight then
# comes from them, for the active chunks only (57 KiB and 5.6 ms per chunk).
func _load_world_collision() -> void:
	world_collision = null
	if sim == null or map_id != "oran_park":
		return
	var wc := WorldCollision.new()
	if not wc.open(cfg.s("rail_dir")):
		ServerLog.warn("world_collision_missing", {"map": map_id, "dir": cfg.s("rail_dir"),
				"hint": "server/heightfields/index.json not found: police see through buildings and hills"})
		return
	world_collision = wc
	sim.ctx.los_override = wc.line_of_sight
	if not _active_sent.is_empty():
		wc.set_active_chunks(_active_sent)
	ServerLog.info("world_collision_ready", {"map": map_id, "dir": cfg.s("rail_dir")})


# The whole record table of the loaded map (only spots the catalog still has,
# only rows with a holder) in pages of MAX_SPOT_RECORDS_PER_PACKET on the bulk
# channel. An empty table (also: no map, no rails) is still one packet, so the
# client knows it is whole and forgets the previous map's records.
func _send_spot_table(s: Session) -> void:
	var cat := rails
	var rows: Array = []
	if cat != null:
		rows = boards.spots.table(rail_map_id, func(spot: String) -> bool: return cat.has_spot(StringName(spot)))
	var i := 0
	while true:
		var n := mini(rows.size() - i, P.MAX_SPOT_RECORDS_PER_PACKET)
		var flags := (P.SPOT_FULL_BEGIN if i == 0 else 0) | (P.SPOT_FULL_END if i + n >= rows.size() else 0)
		_send(s, NetMessages.encode_spot_records(flags, rows, i, n), P.CH_BULK, true)
		i += n
		if i >= rows.size():
			break


func _on_spot_result(s: Session, data: PackedByteArray) -> void:
	if s.role != P.ROLE_PLAYER:
		_malformed(s, "spot_from_agent")
		return
	if not s.lim_spot.allow(now_ms):
		_limited(s, "spot")
		return
	var d := NetMessages.decode_spot_result(data)
	if d.is_empty():
		_malformed(s, "spot_result")
		return
	var spot: String = d.spot
	if not _has_rail_table():
		# This server has no rail table (said once at start: rail_table_missing).
		# The client is not misbehaving: its map has the rail. Well-formed and
		# rate-limited above, so it is only counted.
		stat_spot_ignored += 1
		if stat_spot_ignored == 1:
			ServerLog.info("spot_result_ignored", {"id": s.player_id, "name": s.name, "spot": spot,
					"why": "no rail table on this server; further ones are only counted"})
		return
	var info: Dictionary = rails.spot_info(StringName(spot))
	var why := boards.spots.validate(info, d, s.has_state, Vector3(s.gx, s.gy, s.gz))
	# The XP board only takes what the combo validator has passed: the claim
	# must not exceed this player's last validated combo, which must be recent
	# and must have listed a grind (docs/NETWORK.md 12d).
	# Without one the XP claim alone is dropped (and counted); the distance,
	# which has its own checks above, still stands.
	if why == SpotRecordStore.OK and int(d.xp) > 0 \
			and (now_ms - s.combo_ms > SPOT_COMBO_MS or not s.combo_grind or int(d.xp) > s.combo_xp):
		_violation(s, "spot_xp_without_combo", {"spot": spot, "xp": d.xp})
		stat_spot_xp_dropped += 1
		ServerLog.warn("spot_xp_dropped", {"id": s.player_id, "name": s.name, "spot": spot,
				"reason": SpotRecordStore.REASON_NAMES[SpotRecordStore.REASON_COMBO], "xp": d.xp,
				"combo_xp": s.combo_xp if now_ms - s.combo_ms <= SPOT_COMBO_MS else 0, "count": stat_spot_xp_dropped})
		d.xp = 0
	if why != SpotRecordStore.OK:
		_violation(s, "spot_" + SpotRecordStore.REASON_NAMES[why], {"spot": spot})
		stat_spot_rejected += 1
		boards.spots.rejected += 1
		ServerLog.warn("spot_rejected", {"id": s.player_id, "name": s.name, "spot": spot,
				"reason": SpotRecordStore.REASON_NAMES[why], "distance_m": d.distance_m, "xp": d.xp,
				"duration_ms": d.duration_ms, "peak": d.peak_speed, "count": stat_spot_rejected})
		return
	stat_spot_results += 1
	var mode: int = d.mode
	var changed := boards.spots.submit(rail_map_id, spot, mode, s.name, d.distance_cm, d.xp)
	var which := PackedStringArray()
	for board: StringName in changed:
		which.append(String(board))
	ServerLog.info("spot_result", {"id": s.player_id, "name": s.name, "spot": spot, "mode": P.MODE_NAMES[mode],
			"distance_m": d.distance_m, "xp": d.xp, "duration_ms": d.duration_ms, "records": ",".join(which)})
	if changed.is_empty():
		return
	stat_spot_records += 1
	_broadcast(NetMessages.encode_spot_records(0, [boards.spots.get_record(rail_map_id, spot, mode)]), P.CH_BULK)
	for board: StringName in changed:
		ServerLog.info("spot_record", {"key": SpotRecordStore.key(rail_map_id, spot, mode, board), "holder": s.name,
				"value": d.distance_cm if board == SpotRecordStore.BOARD_DISTANCE else d.xp})


# --------------------------------------------------- Spot Builder pieces ----
# docs/NETWORK.md 12f. A client asks; the server checks the request against
# what it knows itself and tells everyone the result.

func _piece_owner(s: Session) -> String:
	return s.uid_hex


# uid hex and "addr:<address>" of everyone connected -> their player id.
func _piece_owner_ids() -> Dictionary:
	var out := {}
	for o: Session in players.values():
		if o.role != P.ROLE_PLAYER:
			continue
		var hex := _piece_owner(o)
		if not hex.is_empty():
			out[hex] = o.player_id
		out["addr:" + o.address] = o.player_id
	return out


func _pieces_have_map() -> bool:
	return map_state == P.MAP_LOADED and not pieces.map_id.is_empty()


# The whole piece table in pages (an empty table is still one packet, so the
# client forgets the previous map's pieces).
func _send_piece_table(s: Session) -> void:
	var rows: Array = pieces.rows(_piece_owner_ids()) if (pieces.enabled and _pieces_have_map()) else []
	var cap_player := pieces.per_player if pieces.enabled else 0
	var i := 0
	while true:
		var n := mini(rows.size() - i, P.MAX_SPOT_PIECES_PER_PACKET)
		var flags := (P.SPOT_FULL_BEGIN if i == 0 else 0) | (P.SPOT_FULL_END if i + n >= rows.size() else 0)
		_send(s, NetMessages.encode_spot_pieces(flags, cap_player, pieces.per_map, rows, i, n), P.CH_BULK, true)
		i += n
		if i >= rows.size():
			break


func _broadcast_pieces_gone(ids: PackedInt64Array) -> void:
	var i := 0
	while i < ids.size():
		var n := mini(ids.size() - i, P.MAX_SPOT_PIECE_GONE)
		_broadcast(NetMessages.encode_spot_piece_gone(ids, i, n), P.CH_EVENT)
		i += n


func _piece_refused(s: Session, reason: int, what: String, detail: Dictionary = {}) -> void:
	pieces.stat_refused += 1
	_send(s, NetMessages.encode_spot_piece_refused(reason), P.CH_EVENT, true)
	# Caps, range and "too close" are what an honest builder runs into; they
	# are logged but only the ones a correct client never sends are violations.
	var fields := {"id": s.player_id, "name": s.name, "addr": s.address, "what": what, "reason": P.SPR_NAMES[reason]}
	fields.merge(detail)
	ServerLog.info("spot_piece_refused", fields)
	if reason == P.SPR_BOUNDS or reason == P.SPR_RANGE or reason == P.SPR_TILT or reason == P.SPR_NO_STATE:
		_violation(s, "spot_piece_" + P.SPR_NAMES[reason], detail)


func _on_piece_add(s: Session, data: PackedByteArray) -> void:
	if s.role != P.ROLE_PLAYER:
		_malformed(s, "piece_from_agent")
		return
	var d := NetMessages.decode_spot_piece_add(data)
	if d.is_empty():
		_malformed(s, "spot_piece_add")
		return
	if not s.lim_piece.allow(now_ms):
		_limited(s, "piece")
		_send(s, NetMessages.encode_spot_piece_refused(P.SPR_RATE), P.CH_EVENT, true)
		return
	var riders: Array = []
	for o: Session in players.values():
		if o.role == P.ROLE_PLAYER and o.has_state:
			riders.append(Vector3(o.gx, o.gy, o.gz))
	var owner_ids := _piece_owner_ids()
	var pos: Vector3 = d.pos
	var ground := NAN
	if world_collision != null and world_collision.is_loaded(WorldCollision.chunk_id_at(pos.x, pos.z)):
		ground = world_collision.height_at(pos)
	var owner := _piece_owner(s)
	var why := pieces.check_add(d, _pieces_have_map(), s.has_state, Vector3(s.gx, s.gy, s.gz), owner, s.address,
			riders, ground, owner_ids)
	if why != P.SPR_OK:
		_piece_refused(s, why, "add", {"type": String(P.SPOT_PIECE_IDS[int(d.type)]), "x": pos.x, "y": pos.y, "z": pos.z})
		return
	var res := pieces.add(d, owner, s.address, s.name, int(Time.get_unix_time_from_system()), owner_ids)
	var piece: SpotPieceStore.Piece = res.piece
	if not (res.evicted as PackedInt64Array).is_empty():
		_broadcast_pieces_gone(res.evicted)
		ServerLog.info("spot_pieces_evicted", {"map": pieces.map_id, "count": (res.evicted as PackedInt64Array).size(),
				"reason": "map cap reached, owners not connected"})
	_broadcast(NetMessages.encode_spot_pieces(0, pieces.per_player, pieces.per_map, [pieces.row(piece, owner_ids)]), P.CH_BULK)
	ServerLog.info("spot_piece_added", {"id": s.player_id, "name": s.name, "piece": piece.id, "map": pieces.map_id,
			"type": String(P.SPOT_PIECE_IDS[piece.type]), "x": pos.x, "y": pos.y, "z": pos.z,
			"mine": pieces.owned(owner, s.address), "total": pieces.count()})


func _on_piece_remove(s: Session, data: PackedByteArray) -> void:
	if s.role != P.ROLE_PLAYER:
		_malformed(s, "piece_from_agent")
		return
	var d := NetMessages.decode_spot_piece_remove(data)
	if d.is_empty():
		_malformed(s, "spot_piece_remove")
		return
	if not s.lim_piece.allow(now_ms, 0.5):
		_limited(s, "piece")
		_send(s, NetMessages.encode_spot_piece_refused(P.SPR_RATE), P.CH_EVENT, true)
		return
	var why := pieces.remove(int(d.id), _piece_owner(s), s.address) if _pieces_have_map() else P.SPR_NO_MAP
	if why != P.SPR_OK:
		_piece_refused(s, why, "remove", {"piece": d.id})
		return
	_broadcast_pieces_gone(PackedInt64Array([int(d.id)]))
	ServerLog.info("spot_piece_removed", {"id": s.player_id, "name": s.name, "piece": d.id, "map": pieces.map_id,
			"total": pieces.count()})


# -------------------------------------------------------- session scores ----

## [{ id, name, mode, best }] of every connected player, best first (ties: id).
func scoreboard() -> Array:
	var rows: Array = []
	for o: Session in players.values():
		if o.role == P.ROLE_PLAYER:
			rows.append({"id": o.player_id, "name": o.name, "mode": o.mode, "best": o.best_score})
	rows.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return a.best > b.best if a.best != b.best else a.id < b.id)
	return rows


func _broadcast_scoreboard() -> void:
	if players.is_empty():
		return
	_broadcast(NetMessages.encode_scoreboard(scoreboard()), P.CH_EVENT)


func _reset_scores() -> void:
	for o: Session in players.values():
		o.best_score = 0


func _on_chat(s: Session, data: PackedByteArray) -> void:
	if not s.lim_chat.allow(now_ms):
		_limited(s, "chat")
		return
	var d := NetMessages.decode_chat_c2s(data)
	if d.is_empty() or (d.text as String).is_empty():
		_malformed(s, "chat")
		return
	var text: String = d.text
	if text.begins_with("/"):
		if cfg.b("debug_commands"):
			_debug_command(s, text)
		return
	_broadcast(NetMessages.encode_chat_relay(s.player_id, text), P.CH_BULK)
	ServerLog.info("chat", {"id": s.player_id, "name": s.name, "text": text})


func _debug_command(s: Session, text: String) -> void:
	var parts := text.split(" ", false)
	var arg := parts[1] if parts.size() > 1 else ""
	match parts[0]:
		"/heat":
			if arg.is_valid_int():
				pursuit.set_heat(s.player_id, arg.to_int())
		"/weather":
			if arg.is_valid_int():
				world.set_weather(arg.to_int())
		"/time":
			if arg.is_valid_float():
				world.set_time_of_day(arg.to_float() * 3600.0)
	ServerLog.info("debug_command", {"id": s.player_id, "cmd": text})


# ------------------------------------------------------------ agent path ----

func _on_npc_batch(s: Session, data: PackedByteArray) -> void:
	if s.role != P.ROLE_AGENT:
		_malformed(s, "npc_batch_from_player")
		return
	if not s.lim_npc.allow(now_ms):
		_limited(s, "npc")
		return
	var count := NetCodec.batch_count(data, P.MSG_NPC_BATCH)
	if count < 0 or P.BATCH_HEADER + count * P.NPC_RECORD_SIZE != data.size():
		_malformed(s, "npc_batch")
		return
	var t := NetCodec.batch_time(data)
	var skew := NetCodec.time_diff(t, now_ms)
	if skew > 100 or skew < -500:
		t = now_ms
	var off := P.BATCH_HEADER
	for i: int in count:
		if not npc_world.ingest_record(data, off, s.player_id, t):
			_violation(s, "npc_record", {"npc": data.decode_u16(off)})
		off += P.NPC_RECORD_SIZE


func _send_agent_chunks(s: Session) -> void:
	_send(s, NetMessages.encode_agent_chunks(cfg.i("world_seed"), cfg.i("npc_per_chunk"),
			cfg.i("npc_global_cap"), interest.active_chunks()), P.CH_EVENT, true)


# =================================================================== tick ====

func tick(dt: float, p_now_ms: int) -> void:
	now_ms = p_now_ms
	tick_count += 1
	npc_world.now_ms = now_ms

	# Handshake timeouts.
	var hello_ms := int(cfg.f("hello_timeout_s") * 1000.0)
	for s: Session in sessions.values():
		if s.state == ST_PENDING and now_ms - s.connected_ms > hello_ms:
			_reject(s, P.REJECT_TIMEOUT)

	# An empty server gives its map back after the grace period.
	if first_player_mode and map_state == P.MAP_LOADED:
		if player_count() > 0:
			_empty_s = 0.0
		else:
			_empty_s += dt
			if _empty_s >= cfg.f("lobby_grace_s"):
				_unload_map("empty for %.0f s" % _empty_s)

	world.tick(dt)
	if world.wetness > 0.01:
		for s: Session in players.values():
			s.wet_ms = now_ms
	if world.dirty:
		world.mark_sent()
		_broadcast(NetMessages.encode_world_state(now_ms, world.to_dict()), P.CH_EVENT)

	# The interest pass (relevance of every entity for every player, 1 - 2 ms
	# with eight spread riders) never shares a tick with the NPC simulation
	# when the next tick is free of it (tick_hz >= 2 x npc_hz): it waits one
	# tick. Both in one tick were the worst case of the tick budget.
	var npc_dt := 1.0 / cfg.i("npc_hz")
	var npc_due := _npc_accum + dt >= npc_dt - 0.0001
	_interest_timer -= dt
	if _interest_timer <= 0.0 and not (_inprocess and npc_due and _npc_accum + dt - npc_dt + dt < npc_dt - 0.0001):
		_interest_timer = 1.0 / cfg.i("interest_hz")
		_update_interest(1.0 / cfg.i("interest_hz"))

	# NPC simulation + replication at npc_hz.
	var npc_tick := false
	var npc_part := -1                 # which half of the agents this tick stepped (-1 = all)
	_npc_accum += dt
	if _npc_second and _npc_accum < npc_dt - 0.0001:
		# The second half of the NPC tick that began on the previous server tick.
		_npc_second = false
		npc_tick = true
		npc_part = 1
		npc_world.players = _npc_players
		npc_world.tick(npc_dt, now_ms, 1)
	elif _npc_accum >= npc_dt - 0.0001:
		if _npc_second:
			# The server fell behind (or the rates changed): finish the open half first.
			_npc_second = false
			npc_world.tick(npc_dt, now_ms, 1)
		_npc_accum = minf(_npc_accum - npc_dt, npc_dt)
		npc_tick = true
		_npc_second = npc_split and _inprocess and _npc_accum + dt < npc_dt - 0.0001
		npc_part = 0 if _npc_second else -1
		npc_world.players = _npc_players
		if sim != null:
			sim.time_of_day = world.time_of_day / 3600.0
			sim.wetness = world.wetness
			for s: Session in players.values():
				if s.role == P.ROLE_PLAYER and s.has_state:
					# What HeatSystem needs beyond the snapshot flags (docs/INTEGRATION.md 2).
					s.sim_state[&"bike_tier"] = s.bike_tier if s.bike_tier > 0 else 1
					s.sim_state[&"in_venue"] = now_ms - s.busted_ms < BUSTED_HOLD_MS
					sim.set_player(s.player_id, Vector3(s.gx, s.gy, s.gz), s.vel, s.sim_state)
			sim.pre_tick(npc_dt, now_ms)
		npc_world.tick(npc_dt, now_ms, npc_part)

	_radar_timer -= dt
	var radar := _radar_timer <= 0.0
	if radar:
		_radar_timer = RADAR_INTERVAL_S

	for s: Session in players.values():
		_relay_bikes(s)
		if npc_tick and s.role == P.ROLE_PLAYER:
			_send_npcs(s, npc_part)
		if radar and s.role == P.ROLE_PLAYER and s.has_state:
			_send_radar(s)

	for pid: int in _heat_dirty:
		if players.has(pid):
			_note_heat(players[pid], pursuit.get_heat(pid))
			_broadcast(_heat_message(pid), P.CH_EVENT)
			ServerLog.info("heat_changed", {"id": pid, "heat": pursuit.get_heat(pid),
					"group": pursuit.get_group_id(pid)})
	_heat_dirty.clear()
	# While a pursuit runs its owner gets the timers at 2 Hz (the client runs
	# the clocks in between); everyone else only hears about changes.
	_heat_refresh -= dt
	if _heat_refresh <= 0.0:
		_heat_refresh = 0.5
		if sim != null:
			for s: Session in players.values():
				if s.role == P.ROLE_PLAYER and pursuit.get_heat(s.player_id) > 0:
					_send(s, _heat_message(s.player_id), P.CH_EVENT, true)


func _update_interest(dt: float) -> void:
	_npc_players.clear()
	_positions.clear()
	for s: Session in players.values():
		if s.role != P.ROLE_PLAYER or not s.has_state:
			continue
		interest.set_entity(s.player_id, s.gx, s.gz)
		interest.update_observer(s.player_id, s.gx, s.gz)
		_npc_players.append(s)
		_positions[s.player_id] = Vector3(s.gx, s.gy, s.gz)
	pursuit.update(dt, _positions)

	# NPC activation follows the union of the players' bubbles.
	var active := interest.active_chunks()
	if active != _active_sent:
		_active_sent = active.duplicate()
		if _inprocess:
			npc_world.set_active_chunks(active)
			if world_collision != null:
				world_collision.set_active_chunks(active)
		for s: Session in players.values():
			if s.role == P.ROLE_AGENT:
				_send_agent_chunks(s)
		ServerLog.debug("active_chunks", {"count": active.size()})

	for s: Session in players.values():
		if s.observer == null:
			continue
		var o := interest.update_relevance(s.player_id)
		s.rel_players.clear()
		s.rel_npcs.clear()
		s.rel_player_div.clear()
		s.rel_npc_div.clear()
		# Rate LOD by distance, decided here (5 Hz) and not per record per tick:
		# what is near the rider gets every tick, the middle distance every 2nd
		# (`npc_far_divisor`-th for NPCs), the far end of the bubble every 4th.
		var ox := s.gx
		var oz := s.gz
		var anchor := o.anchor
		for id: int in o.relevant:
			if id <= P.ID_PLAYER_LAST:
				var src: Session = players.get(id)
				if src != null:
					s.rel_players.append(src)
					var bd := 1
					if _bike_near2 > 0.0 and s.has_state and src.has_state:
						var bx := src.gx - ox
						var bz := src.gz - oz
						var b2 := bx * bx + bz * bz
						if b2 > _bike_far2:
							bd = 4
						elif b2 > _bike_near2:
							bd = 2
					s.rel_player_div.append(bd)
			else:
				var a := npc_world.get_agent(id)
				if a != null:
					s.rel_npcs.append(a)
					var nd := 1
					if _npc_near2 <= 0.0 or not s.has_state:
						# Distance LOD off: the player's own chunk at full rate.
						nd = 1 if a.record[4] == anchor else _far_div
					else:
						var nx := a.gx - ox
						var nz := a.gz - oz
						var n2 := nx * nx + nz * nz
						if n2 > _npc_far2:
							nd = _far_div * 2
						elif n2 > _npc_near2:
							nd = _far_div
					s.rel_npc_div.append(nd)
		for id: int in o.entered:
			if id > P.ID_PLAYER_LAST:
				s.force_npc[id] = true
			else:
				ServerLog.info("interest_enter", {"observer": s.player_id, "entity": id})
		if not o.left.is_empty():
			for id: int in o.left:
				s.force_npc.erase(id)
				if id <= P.ID_PLAYER_LAST:
					ServerLog.info("interest_leave", {"observer": s.player_id, "entity": id})
			var i := 0
			while i < o.left.size():
				var n := mini(o.left.size() - i, 255)
				_send(s, NetMessages.encode_id_list(P.MSG_ENT_LEAVE, o.left, i, n), P.CH_EVENT, true)
				i += n
	npc_world.gone_ids.clear()


func _relay_bikes(s: Session) -> void:
	var buf := _buf
	var n := 0
	var divs := s.rel_player_div
	var have_div := divs.size() == s.rel_players.size()
	var sent := s.sent_rec
	var idx := -1
	for src: Session in s.rel_players:
		idx += 1
		if not src.has_state:
			continue
		# Distance LOD: a far bike is relayed every 2nd / 4th tick (staggered by
		# id); the newest record goes out on its turn, if this observer has not
		# had it yet.
		var div := divs[idx] if have_div else 1
		if div > 1 and (tick_count + src.player_id) % div != 0:
			continue
		var last: int = sent.get(src.player_id, -1)
		if src.record_tick <= last:
			continue
		sent[src.player_id] = src.record_tick
		# A teleport flag in a record this observer skipped must not be lost.
		var patch_teleport := src.teleport_tick > last
		if n == 0:
			NetCodec.begin_batch(buf, P.MSG_BIKE_BATCH, s.batch_seq, now_ms)
		elif n >= P.MAX_BIKES_PER_BATCH or buf.size() + src.record.size() > P.MAX_PAYLOAD:
			NetCodec.set_batch_count(buf, n)
			_send(s, buf, P.CH_STATE, false)
			s.batch_seq = (s.batch_seq + 1) & 0xFFFF
			NetCodec.begin_batch(buf, P.MSG_BIKE_BATCH, s.batch_seq, now_ms)
			n = 0
		src.record.encode_s16(2, clampi(NetCodec.time_diff(now_ms, src.state_ms), -32767, 32767))
		buf.append_array(src.record)
		if patch_teleport:
			var fo := buf.size() - src.record.size() + P.BIKE_RECORD_PREFIX + 35
			buf.encode_u16(fo, buf.decode_u16(fo) | P.BF_TELEPORT)
		n += 1
	if n > 0:
		NetCodec.set_batch_count(buf, n)
		_send(s, buf, P.CH_STATE, false)
		s.batch_seq = (s.batch_seq + 1) & 0xFFFF
	s.last_relay_tick = tick_count


# `part` >= 0: only the agents of that id parity (the half NpcWorld.tick(part)
# just stepped); -1 = all.
func _send_npcs(s: Session, part: int = -1) -> void:
	if s.rel_npcs.is_empty():
		return
	var buf := _buf
	var n := 0
	var w := npc_world
	var t := w.tick_count
	var key := w.keyframe_ticks
	var force := s.force_npc
	var any_force := not force.is_empty()
	# Rate LOD by distance (decided at the interest rate, see _update_interest):
	# near NPCs go out every NPC tick, the others every `div`-th (staggered by id).
	var divs := s.rel_npc_div
	var have_div := divs.size() == s.rel_npcs.size()
	var idx := -1
	# One batch time per packet (in-process: this tick; agent mode: the agent's stamp).
	var batch_ms := now_ms
	for a: NpcAgent in s.rel_npcs:
		idx += 1
		if not a.awake or (part >= 0 and (a.id & 1) != part):
			continue
		var div := divs[idx] if have_div else 1
		# Idle slots (dormant traffic, ABSENT pedestrians) are never drawn: the
		# change to idle goes out once, no keyframes after that.
		if a.changed_tick < t - div and NpcWorld.is_idle_slot(a.record[2] & P.NPC_TYPE_MASK, a.record[18]):
			continue
		if div <= 1:
			if a.changed_tick < t and ((t + a.id) % key) != 0 and not (any_force and force.has(a.id)):
				continue
		elif ((t + a.id) % div) != 0 or (a.changed_tick <= t - div and ((t + a.id) % key) >= div):
			if not (any_force and force.has(a.id)):
				continue
		if n == 0:
			batch_ms = a.sample_ms
			NetCodec.begin_batch(buf, P.MSG_NPC_BATCH, s.npc_seq, batch_ms)
		elif n >= P.MAX_NPCS_PER_BATCH:
			NetCodec.set_batch_count(buf, n)
			_send(s, buf, P.CH_NPC, false)
			s.npc_seq = (s.npc_seq + 1) & 0xFFFF
			batch_ms = a.sample_ms
			NetCodec.begin_batch(buf, P.MSG_NPC_BATCH, s.npc_seq, batch_ms)
			n = 0
		buf.append_array(a.record)
		n += 1
		if part >= 0 and any_force:
			force.erase(a.id)          # sent; the other half keeps its entries for its own tick
	if n > 0:
		NetCodec.set_batch_count(buf, n)
		_send(s, buf, P.CH_NPC, false)
		s.npc_seq = (s.npc_seq + 1) & 0xFFFF
	if any_force and part < 0:
		force.clear()


# 1 Hz minimap ping: every player outside this player's interest set.
func _send_radar(s: Session) -> void:
	var buf := _buf
	var n := 0
	for o: Session in players.values():
		if o == s or o.role != P.ROLE_PLAYER or not o.has_state:
			continue
		if interest.is_relevant(s.player_id, o.player_id):
			continue
		if n == 0:
			NetCodec.begin_batch(buf, P.MSG_RADAR, 0, now_ms)
		var info := (pursuit.get_heat(o.player_id) & 7) | (0x40 if (o.flags & P.BF_AIRBORNE) != 0 else 0) \
				| (0x80 if (o.flags & P.BF_CRASHED) != 0 else 0)
		NetCodec.write_radar_record(_radar_rec, 0, o.player_id, o.gx, o.gz, o.yaw, info)
		buf.append_array(_radar_rec)
		n += 1
		if n >= P.MAX_RADAR_PER_PACKET:
			break
	if n > 0:
		NetCodec.set_batch_count(buf, n)
		_send(s, buf, P.CH_STATE, false)


# ------------------------------------------------------------- pursuit ------

func _heat_message(pid: int) -> PackedByteArray:
	var gid := pursuit.get_group_id(pid)
	var g := pursuit.get_group(gid)
	var heat := pursuit.get_heat(pid)
	# Per-player view: exact from the HeatSystem when the living world runs,
	# otherwise derived from the group state (debug /heat on the demo world).
	var v := _heat_view
	v.clear()
	if sim != null:
		var hv := sim.heat.get_view(pid)
		for key: StringName in [&"status", &"peak_heat", &"unseen_s", &"evade_total_s", &"last_seen", &"stake", &"fine"]:
			if hv.has(key):
				v[String(key)] = hv[key]
	elif heat > 0 and g != null:
		v["status"] = [HeatSystem.Status.SEEN, HeatSystem.Status.SEARCHING, HeatSystem.Status.COOLDOWN][clampi(g.state, 0, 2)]
	if heat == 0:
		var out: Dictionary = _heat_outcome.get(pid, {})
		if not out.is_empty():
			v.merge(out, true)
			_heat_outcome.erase(pid)
		elif int(_heat_last.get(pid, 0)) > 0:
			v["outcome"] = P.HEAT_OUTCOME_CLEARED
		v["status"] = HeatSystem.Status.NONE
	_heat_last[pid] = heat
	if g == null:
		return NetMessages.encode_heat(pid, heat, 0, 0, 0, PackedInt32Array(), PackedInt32Array(), v)
	return NetMessages.encode_heat(pid, heat, gid, g.heat(pursuit), g.state, g.members, g.units, v)


func _on_sim_escaped(pid: int, cash: int, multiplier: float) -> void:
	_heat_outcome[pid] = {"outcome": P.HEAT_OUTCOME_ESCAPED, "cash": cash, "mult": multiplier}
	var s: Session = players.get(pid)
	if s != null:
		s.escape_ms = now_ms           # the combo validator will accept this reward once
		s.escape_cash = cash
		s.escape_mult = multiplier
	_heat_dirty[pid] = true
	ServerLog.info("pursuit_escaped", {"id": pid, "cash": cash, "mult": multiplier})


func _on_sim_busted(pid: int, fine: int) -> void:
	_heat_outcome[pid] = {"outcome": P.HEAT_OUTCOME_BUSTED, "fine": fine}
	var s: Session = players.get(pid)
	if s != null:
		s.busted_ms = now_ms           # arrested, then released: no offences meanwhile (`in_venue`)
	_heat_dirty[pid] = true
	ServerLog.info("pursuit_busted", {"id": pid, "fine": fine})


func _on_group_changed(gid: int) -> void:
	var g := pursuit.get_group(gid)
	if g != null:
		for m: int in g.members:
			_heat_dirty[m] = true


# ---------------------------------------------------------------- output ----

func _send(s: Session, data: PackedByteArray, channel: int, reliable: bool) -> void:
	var n := data.size()
	s.bytes_out += n
	s.packets_out += 1
	stat_bytes_out += n
	stat_packets_out += 1
	transport.send(s.peer_id, data, channel, reliable)


func _broadcast(data: PackedByteArray, channel: int) -> void:
	for s: Session in players.values():
		_send(s, data, channel, true)

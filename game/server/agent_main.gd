extends Node
## Headless NPC agent worker: a separate Godot process that connects to the
## server over loopback as a special client (HELLO role = AGENT) and runs
## NpcAgents for the chunks the server names. It uses the same NetClient,
## handshake, clock sync and NPC record schema as everything else:
##
##   godot --headless --path game res://server/agent_main.tscn -- --port=42421
##
## Server side: start with --npc-mode=agent (it then hosts no agents itself
## and replicates what this process uploads). Why bother: the NPC simulation
## gets its own CPU core on a 4-core SBC, and a crashed AI build cannot take
## the hub down. Options: --host (default 127.0.0.1), --port, --npc-hz,
## --quit-after-s.

const P := preload("res://net/net_protocol.gd")

var client := NetClient.new()
var world := NpcWorld.new()
## Server collision subset of a streamed map (--map-data=<dir> holding
## server/heightfields): kept on the active chunks so agents that need terrain
## heights or line of sight have them (`world.ctx.los_override`, once the
## worker runs a WorldSim; the demo cars do not use it). null = not given.
var world_collision: WorldCollision
var _npc_hz := 30
var _accum := 0.0
var _buf := PackedByteArray()
var _seq := 0
var _retry := 0.0
var _host := "127.0.0.1"
var _linger_s := 3.0
var _keep_s := 30.0
var _port := P.DEFAULT_PORT
var _stats_timer := 0.0
var _quit_after := 0.0
var _uptime := 0.0
var _sent_records := 0
var _tick_usec := 0
var _ticks := 0


func _ready() -> void:
	var args := ServerConfig.parse_args(OS.get_cmdline_user_args())
	_host = str(args.get("host", _host))
	_port = int(args.get("port", _port))
	_npc_hz = clampi(int(args.get("npc_hz", _npc_hz)), 1, 60)
	_quit_after = float(args.get("quit_after_s", 0.0))
	_linger_s = float(args.get("npc_linger_s", _linger_s))
	_keep_s = float(args.get("npc_hibernate_keep_s", _keep_s))
	var map_data := str(args.get("map_data", ""))
	if not map_data.is_empty():
		var wc := WorldCollision.new()
		if wc.open(map_data):
			world_collision = wc
			if world.ctx != null:
				world.ctx.los_override = wc.line_of_sight
		else:
			ServerLog.warn("world_collision_missing", {"dir": map_data})
	world.deactivate_linger_s = _linger_s
	world.hibernate_keep_s = _keep_s
	Engine.physics_ticks_per_second = 60
	Engine.max_fps = 60
	world.register_type(P.NPC_CAR, func() -> NpcAgent: return NpcDemoCar.new(), P.NPC_SLOTS_PER_CHUNK)
	world.keyframe_ticks = _npc_hz
	client.role = P.ROLE_AGENT
	client.player_name = "npc-agent"
	client.auto_wire_game = false
	client.source = NetSnapshotSource.new()
	add_child(client)
	client.connected.connect(func(w: Dictionary) -> void:
		ServerLog.info("agent_connected", {"id": w.player_id, "server": w.server_name}))
	client.agent_chunks.connect(_on_chunks)
	client.rejected.connect(func(reason: int, text: String) -> void:
		ServerLog.warn("agent_rejected", {"reason": reason, "text": text}))
	client.disconnected.connect(func(text: String) -> void:
		ServerLog.info("agent_disconnected", {"text": text})
		world.set_active_chunks(PackedInt32Array()))
	client.notice.connect(func(kind: int, _text: String) -> void:
		if kind == P.NOTICE_SHUTDOWN:
			ServerLog.info("agent_stopping", {"reason": "server shutdown"})
			get_tree().quit(0))
	ServerLog.info("agent_starting", {"host": _host, "port": _port, "npc_hz": _npc_hz})


func _on_chunks(d: Dictionary) -> void:
	world.world_seed = d.world_seed
	world.per_chunk_cap = d.per_chunk
	world.global_cap = d.global_cap
	# The server's per-chunk count rules; this process registered the type with
	# the maximum and lets the cap trim it.
	world.set_active_chunks(d.chunks)
	if world_collision != null:
		world_collision.set_active_chunks(d.chunks)
	ServerLog.info("agent_chunks", {"active": (d.chunks as PackedInt32Array).size(), "awake": world.awake_count()})


func _physics_process(delta: float) -> void:
	_uptime += delta
	if _quit_after > 0.0 and _uptime > _quit_after:
		get_tree().quit(0)
		return
	if client.state == NetClient.State.OFFLINE:
		_retry -= delta
		if _retry <= 0.0:
			_retry = 1.0
			client.connect_to(_host, _port)
		return
	if not client.is_online():
		return
	_accum += delta
	var dt := 1.0 / _npc_hz
	if _accum < dt - 0.0001:
		return
	_accum = minf(_accum - dt, dt)
	var t0 := Time.get_ticks_usec()
	var now := int(client.server_time_ms()) & 0xFFFFFFFF
	world.tick(dt, now)
	_upload(now)
	if not world.gone_ids.is_empty():
		var i := 0
		while i < world.gone_ids.size():
			var n := mini(world.gone_ids.size() - i, 255)
			client.send_raw(NetMessages.encode_id_list(P.MSG_NPC_DESPAWN, world.gone_ids, i, n), P.CH_EVENT, true)
			i += n
		world.gone_ids.clear()
	_tick_usec += Time.get_ticks_usec() - t0
	_ticks += 1
	_stats_timer += dt
	if _stats_timer >= 5.0:
		ServerLog.info("agent_stats", {"awake": world.awake_count(), "hibernated": world.hibernated_count(),
				"records_per_s": _sent_records / _stats_timer, "tick_ms_avg": _tick_usec / 1000.0 / maxi(_ticks, 1)})
		_stats_timer = 0.0
		_sent_records = 0
		_tick_usec = 0
		_ticks = 0


func _upload(now: int) -> void:
	var n := 0
	for a: NpcAgent in world.awake:
		if not world.due(a):
			continue
		if n == 0:
			NetCodec.begin_batch(_buf, P.MSG_NPC_BATCH, _seq, now)
		_buf.append_array(a.record)
		n += 1
		if n >= P.MAX_NPCS_PER_BATCH:
			_flush(n)
			n = 0
	if n > 0:
		_flush(n)


func _flush(n: int) -> void:
	NetCodec.set_batch_count(_buf, n)
	client.send_raw(_buf, P.CH_NPC, false)
	_seq = (_seq + 1) & 0xFFFF
	_sent_records += n

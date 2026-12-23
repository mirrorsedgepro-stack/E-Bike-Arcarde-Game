extends Node
## Dedicated server entry point (headless).
##
##   godot --headless --display-driver headless --audio-driver Dummy --path game \
##       res://server/server_main.tscn -- --port=42421 --name="Shed" --max-players=8
##
## Options: see ServerConfig (CLI after `--`, EBIKE_* environment, server.cfg).
##
## Shutdown: headless Godot does not turn SIGINT/SIGTERM into a notification
## (verified on 4.8: the process just dies), so graceful stop is requested by
## creating the file <state_dir>/shutdown.request - deploy/ebike-server-run.sh
## traps the signals and does exactly that, and systemd's ExecStop uses it.
## NOTIFICATION_WM_CLOSE_REQUEST is handled as well (windowed / listen-server use).

const SHUTDOWN_FILE := "shutdown.request"
const FLUSH_S := 0.35

var cfg := ServerConfig.new()
var transport := ServerTransport.new()
var core: ServerCore
var beacon: LanDiscovery.Broadcaster

var _t0_ms := 0
var _state_dir := ""
var _stats_timer := 0.0
var _save_timer := 0.0
var _shutdown_timer := 0.0
var _file_timer := 0.0
var _stopping := false
var _uptime := 0.0
var _tick_usec_sum := 0
var _tick_usec_max := 0
var _tick_n := 0
var _beacon_logged := false
var _last_wire_sent := 0
var _last_wire_received := 0
var _last_app_out := 0
var _last_app_in := 0
var _cpu_last_ticks := -1
var _agent_pid := -1


func _ready() -> void:
	get_tree().auto_accept_quit = false
	cfg.load_all()
	ServerLog.set_level(cfg.s("log_level"))
	for e: String in cfg.errors:
		ServerLog.warn("config_error", {"text": e})
	var headless := DisplayServer.get_name() == "headless"
	ServerLog.info("server_starting", {"version": NetProtocol.game_version(),
			"protocol": NetProtocol.PROTOCOL_VERSION, "godot": Engine.get_version_info().string,
			"arch": Engine.get_architecture_name(), "headless": headless,
			"dedicated": OS.has_feature("dedicated_server"), "config": cfg.config_path})

	# Fixed server tick; no rendering, so cap the idle loop to the tick rate.
	var hz := cfg.i("tick_hz")
	Engine.physics_ticks_per_second = hz
	Engine.max_physics_steps_per_frame = 4
	Engine.max_fps = hz
	Engine.physics_jitter_fix = 0.0
	get_tree().physics_interpolation = false

	_state_dir = cfg.state_dir_abs()
	var req := _state_dir.path_join(SHUTDOWN_FILE)
	if FileAccess.file_exists(req):
		DirAccess.remove_absolute(req)

	# The LAN this server serves: one interface, one subnet (docs/NETWORK.md 14).
	if cfg.lan.is_empty():
		cfg.resolve_lan()
	var lan := cfg.lan
	var lan_ip := LanDiscovery.address_in(lan)
	# bind_ip=auto: listen only on this machine's LAN address, so the game
	# port does not exist on VPN (tailscale0) or container interfaces.
	if cfg.s("bind_ip") == "auto":
		if lan_ip.is_empty():
			ServerLog.warn("bind_auto_failed", {"reason": "no LAN interface found, listening on all interfaces (filter + firewall still apply)"})
			cfg.values["bind_ip"] = "*"
		else:
			cfg.values["bind_ip"] = lan_ip
	if lan.is_empty():
		ServerLog.warn("lan_not_found", {"lan_interface": cfg.s("lan_interface"),
				"effect": "lan_cidrs=auto cannot narrow the filter: every RFC 1918 source is accepted unless lan_cidrs lists subnets"})
	else:
		ServerLog.info("lan_network", {"iface": lan.iface, "cidr": lan.cidr, "broadcast": lan.broadcast, "address": lan_ip})
	var err := transport.start(cfg.i("port"), cfg.s("bind_ip"), cfg.i("max_players") + 8, get_path())
	if err != OK:
		ServerLog.warn("server_failed", {"reason": "cannot bind UDP %d on %s" % [cfg.i("port"), cfg.s("bind_ip")],
				"error": error_string(err)})
		get_tree().quit(2)
		return
	core = ServerCore.new(cfg, transport)
	core.local_address = cfg.s("bind_ip") if cfg.s("bind_ip") != "*" else ""
	transport.peer_connected.connect(core.peer_connected)
	transport.peer_disconnected.connect(core.peer_disconnected)
	transport.packet.connect(core.packet)

	if core.boards.load_file(_state_dir.path_join("leaderboards.json")):
		ServerLog.info("leaderboards_loaded", {"boards": core.boards.board_names().size()})
	core.boards.path = _state_dir.path_join("leaderboards.json")
	# Spot Builder pieces, one file per map (the map loaded at boot, if any, now).
	core.pieces.dir = _state_dir.path_join("spots")
	var restored := core.pieces.open_map(core.pieces.map_id)
	if restored > 0:
		ServerLog.info("spot_pieces_loaded", {"map": core.pieces.map_id, "pieces": restored, "file": core.pieces.path_of(core.pieces.map_id)})
	ServerLog.info("map_data", {"dir": cfg.s("rail_dir"), "source": cfg.map_data_source,
			"rails": FileAccess.file_exists(cfg.s("rail_dir").path_join("chunks/rails/index.json")),
			"collision": FileAccess.file_exists(cfg.s("rail_dir").path_join("server/heightfields/index.json"))})
	if cfg.b("progression"):
		if core.progress.open(_state_dir):
			ServerLog.info("progression_ready", {"dir": core.progress.dir, "players": core.progress.known,
					"limit": core.progress.max_players})
		else:
			ServerLog.warn("progression_unavailable", {"state_dir": _state_dir, "effect": "ledgers live in memory only"})
	var venues := core.gates.load_json(_state_dir.path_join("venues.json"))
	if venues == 0:
		venues = core.gates.load_json("res://server/venues.default.json")
	ServerLog.info("venues_loaded", {"count": venues})

	if cfg.b("discovery"):
		beacon = LanDiscovery.Broadcaster.new()
		beacon.port = cfg.i("discovery_port")
		beacon.interval_s = cfg.f("discovery_interval_s")
		beacon.game_port = cfg.i("port")
		beacon.server_name = cfg.s("name")
		beacon.game_version = NetProtocol.game_version()
		beacon.max_players = cfg.i("max_players")
		beacon.filter = core.filter
		for t: String in cfg.s("beacon_targets").split(",", false):
			beacon.targets.append(t.strip_edges())
		if beacon.targets.is_empty() and not cfg.lan.is_empty():
			# Only the chosen LAN interface's directed broadcast (+ loopback
			# for a client on this machine), never other bridges.
			beacon.targets.append(cfg.lan.broadcast)
			beacon.targets.append("127.0.0.1")
		var berr := beacon.start(cfg.s("bind_ip"))
		if berr != OK:
			ServerLog.warn("discovery_failed", {"error": error_string(berr)})

	_t0_ms = Time.get_ticks_msec()
	ServerLog.info("server_listening", {"port": cfg.i("port"), "bind": cfg.s("bind_ip"), "accept": ",".join(core.filter_cidrs()),
			"name": cfg.s("name"), "max_players": cfg.i("max_players"), "tick_hz": hz,
			"npc_hz": cfg.i("npc_hz"), "npc_mode": cfg.s("npc_mode"), "discovery": cfg.b("discovery"),
			"map_select": "first_player" if core.first_player_mode else "fixed",
			"map": core.map_id if not core.in_lobby() else "lobby", "maps": ",".join(core.map_list),
			"state_dir": _state_dir})
	if cfg.s("npc_mode") == "agent" and cfg.b("spawn_agent"):
		_spawn_agent()


func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		request_shutdown("close request")


func request_shutdown(why: String) -> void:
	if _stopping or core == null:
		return
	_stopping = true
	_shutdown_timer = FLUSH_S
	ServerLog.info("server_stopping", {"reason": why})
	core.begin_shutdown()


func _physics_process(delta: float) -> void:
	if core == null:
		return
	var t0 := Time.get_ticks_usec()
	_uptime += delta
	var now := (Time.get_ticks_msec() - _t0_ms) & 0xFFFFFFFF
	core.now_ms = now
	transport.poll()
	core.tick(delta, now)
	transport.poll()                   # flush what this tick queued
	if beacon != null and not _stopping:
		beacon.players = core.player_count()
		beacon.weather = int(core.world.weather)
		beacon.time_of_day_s = core.world.time_of_day
		beacon.map_id = core.map_id
		beacon.lobby = core.in_lobby()
		beacon.poll(delta)
		if beacon.sent >= 1 and not _beacon_logged:
			_beacon_logged = true
			ServerLog.info("discovery_started", {"port": beacon.port, "targets": ",".join(beacon.resolved_targets())})
	var used := Time.get_ticks_usec() - t0
	_tick_usec_sum += used
	_tick_usec_max = maxi(_tick_usec_max, used)
	_tick_n += 1

	if _stopping:
		_shutdown_timer -= delta
		if _shutdown_timer <= 0.0:
			_finish_shutdown()
		return
	_file_timer -= delta
	if _file_timer <= 0.0:
		_file_timer = 0.25
		if FileAccess.file_exists(_state_dir.path_join(SHUTDOWN_FILE)):
			DirAccess.remove_absolute(_state_dir.path_join(SHUTDOWN_FILE))
			request_shutdown("shutdown.request")
	if cfg.f("quit_after_s") > 0.0 and _uptime >= cfg.f("quit_after_s"):
		request_shutdown("quit_after_s")
	_stats_timer += delta
	if _stats_timer >= cfg.f("stats_interval_s"):
		_log_stats(_stats_timer)
		_stats_timer = 0.0
	_save_timer += delta
	if _save_timer >= cfg.f("save_interval_s"):
		_save_timer = 0.0
		_save()


func _finish_shutdown() -> void:
	_log_stats(maxf(_stats_timer, 0.001))
	_save()
	if beacon != null:
		beacon.stop()
	transport.close()                  # ENet disconnects every remaining peer
	if _agent_pid > 0:
		OS.kill(_agent_pid)
	ServerLog.info("server_stopped", {"uptime_s": _uptime})
	core = null
	get_tree().quit(0)


func _save() -> void:
	if core.progress.has_dirty():
		ServerLog.debug("progression_saved", {"files": core.progress.save_dirty()})
	if core.pieces.dirty:
		if core.pieces.save():
			ServerLog.debug("spot_pieces_saved", {"map": core.pieces.map_id, "pieces": core.pieces.count()})
		elif not core.pieces.map_id.is_empty():
			ServerLog.warn("spot_pieces_save_failed", {"path": core.pieces.path_of(core.pieces.map_id)})
	if core.boards.dirty:
		if core.boards.save_file():
			ServerLog.debug("leaderboards_saved", {"path": core.boards.path})
		else:
			ServerLog.warn("leaderboards_save_failed", {"path": core.boards.path})


func _log_stats(interval: float) -> void:
	transport.update_stats()
	var wire_out := transport.wire_sent - _last_wire_sent
	var wire_in := transport.wire_received - _last_wire_received
	_last_wire_sent = transport.wire_sent
	_last_wire_received = transport.wire_received
	var app_out := core.stat_bytes_out - _last_app_out
	var app_in := core.stat_bytes_in - _last_app_in
	_last_app_out = core.stat_bytes_out
	_last_app_in = core.stat_bytes_in
	var n := maxi(_tick_n, 1)
	ServerLog.info("stats", {
		"players": core.player_count(), "peers": core.sessions.size(),
		"map": core.map_id if not core.in_lobby() else "lobby", "maps_loaded": core.stat_maps_loaded,
		"top_score": _top_score(),
		"npcs_awake": core.npc_world.awake_count(), "npcs_hibernated": core.npc_world.hibernated_count(),
		"entities": core.interest.entity_count(), "active_chunks": core.interest.active_chunks().size(),
		"pursuits": core.pursuit.group_count(),
		"wire_out_bps": int(wire_out / interval), "wire_in_bps": int(wire_in / interval),
		"app_out_bps": int(app_out / interval), "app_in_bps": int(app_in / interval),
		"tick_ms_avg": _tick_usec_sum / float(n) / 1000.0, "tick_ms_max": _tick_usec_max / 1000.0,
		"tick_hz_actual": n / interval, "cpu_pct": _cpu_percent(interval),
		"violations": core.stat_violations, "violation_rules": core.violation_rules_text(),
		"malformed": core.stat_malformed,
		"rate_limited": core.stat_rate_limited, "rejected_non_lan": core.stat_rejected_non_lan,
		"rejected_handshake": core.stat_rejected_handshake,
		"spot_results": core.stat_spot_results, "spot_rejected": core.stat_spot_rejected, "spot_ignored": core.stat_spot_ignored,
		"spot_records": core.stat_spot_records,
		"combos": core.stat_combo_accepted, "combo_rejected": core.stat_combo_rejected,
		"spot_pieces": core.pieces.count(), "spot_pieces_refused": core.pieces.stat_refused,
		"ledgers": core.progress.known, "ledger_saves": core.progress.saved,
		"mem_mb": OS.get_static_memory_usage() / 1048576.0,
	})
	_tick_usec_sum = 0
	_tick_usec_max = 0
	_tick_n = 0


func _top_score() -> int:
	var rows := core.scoreboard()
	return int(rows[0].best) if not rows.is_empty() else 0


# Whole-process CPU use over the interval from /proc/self/stat (utime + stime),
# in percent of one core. -1 where /proc is not available.
func _cpu_percent(interval: float) -> float:
	var f := FileAccess.open("/proc/self/stat", FileAccess.READ)
	if f == null:
		return -1.0
	var line := f.get_line()
	var close_paren := line.rfind(")")
	var fields := line.substr(close_paren + 2).split(" ")
	if fields.size() < 13:
		return -1.0
	var ticks := fields[11].to_int() + fields[12].to_int()
	var pct := -1.0
	if _cpu_last_ticks >= 0 and interval > 0.0:
		pct = (ticks - _cpu_last_ticks) / 100.0 / interval * 100.0     # USER_HZ = 100
	_cpu_last_ticks = ticks
	return pct


# npc_mode=agent with spawn_agent: start the headless agent worker ourselves.
func _spawn_agent() -> void:
	var args := PackedStringArray(["--headless", "--display-driver", "headless", "--audio-driver", "Dummy"])
	if OS.has_feature("editor") or not OS.has_feature("template"):
		args.append_array(["--path", ProjectSettings.globalize_path("res://")])
	else:
		for a: String in OS.get_cmdline_args():
			if a.begins_with("--main-pack"):
				args.append(a)
	args.append_array(["res://server/agent_main.tscn", "--", "--port=%d" % cfg.i("port"),
			"--npc-hz=%d" % cfg.i("npc_hz"), "--npc-linger-s=%s" % cfg.f("npc_linger_s"),
			"--npc-hibernate-keep-s=%s" % cfg.f("npc_hibernate_keep_s")])
	if cfg.s("bind_ip") != "*":
		# Bound to one address: loopback is not served, the agent dials that address.
		args.append_array(["--host=%s" % cfg.s("bind_ip")])
	_agent_pid = OS.create_process(OS.get_executable_path(), args)
	ServerLog.info("agent_spawned", {"pid": _agent_pid})

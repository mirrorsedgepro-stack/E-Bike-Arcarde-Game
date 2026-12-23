extends Node
## Headless scripted client for tests/net_lobby_loopback.sh: the real NetClient
## over a real ENet socket, playing one part of the join flow.
##
##   godot --headless --path game res://tests/net_lobby_client.tscn -- \
##       --role=picker|waiter|late|again --name=Ana --port=43421 --map=tokyo --run-s=14
##
##   picker  first on a server in its lobby: is offered the map picker, tries
##           an id the server does not offer (refused), then picks --map once a
##           second player is there; rides on it (NPCs arrive), banks a combo of
##           12000, later switches to Arcade.
##   waiter  joins the lobby second (Arcade in HELLO): told to wait, its own
##           MAP_SELECT is refused; gets MAP_CHANGED, banks 30000, tops the board.
##   late    joins once the map runs: gets it in WELCOME, no picker; sees the
##           board with everyone on it.
##   again   joins after the server went back to its lobby: picks again, the
##           board starts empty.
## Prints one `evt=RESULT ok=true|false failures="..."` line; exit code 0 = ok.

const P := preload("res://net/net_protocol.gd")


class RoadSource:
	extends NetSnapshotSource
	var pos := Vector3(40.0, 0.5, 40.0)

	func capture(out: NetBikeSnapshot, _origin: Vector3) -> bool:
		out.set_global(pos.x, pos.y, pos.z)
		out.rot = Quaternion.IDENTITY
		out.lin_vel = Vector3.ZERO
		out.flags = NetProtocol.BF_FRONT_GROUNDED | NetProtocol.BF_REAR_GROUNDED
		out.has_ik = false
		return true


var client := NetClient.new()
var src := RoadSource.new()
var board := ScoreboardModel.new()
var args: Dictionary = {}
var role := "picker"
var want_map := "tokyo"
var run_s := 14.0
var failures: PackedStringArray = []

var _t := 0.0
var _welcome: Dictionary = {}
var _first_step := -1
var _loaded_step := -1
var _loaded_at := -1.0
var _other_at := -1.0
var _notices: PackedStringArray = []
var _map_events: Array = []
var _mode_events: Array = []
var _boards := 0
var _top_seen: Dictionary = {}     ## best row of the fullest board received
var _rows_max := 0
var _npcs := 0
var _did: Dictionary = {}
var _done := false
var _failed := ""


func _ready() -> void:
	args = ServerConfig.parse_args(OS.get_cmdline_user_args())
	role = str(args.get("role", "picker"))
	want_map = str(args.get("map", "tokyo"))
	run_s = float(args.get("run_s", 14.0))
	Engine.max_fps = 60
	client.player_name = str(args.get("name", role))
	client.auto_wire_game = false
	client.bike_id = "light_emoto"
	client.spec = {}
	client.handling_mode = P.MODE_ARCADE if role == "waiter" else P.MODE_REALISTIC
	client.source = src
	add_child(client)
	client.connected.connect(_on_connected)
	client.connection_failed.connect(func(text: String) -> void: _failed = text)
	client.rejected.connect(func(_reason: int, text: String) -> void: _failed = "rejected: " + text)
	client.map_changed.connect(_on_map_changed)
	client.notice.connect(func(kind: int, text: String) -> void:
		if kind == P.NOTICE_INFO:
			_notices.append(text))
	client.player_joined.connect(func(_e: Dictionary) -> void:
		if _other_at < 0.0:
			_other_at = _t)
	client.player_mode_changed.connect(func(id: int, mode: int) -> void: _mode_events.append([id, mode]))
	client.scoreboard_updated.connect(func(rows: Array) -> void:
		_boards += 1
		board.set_rows(rows, client.my_id)
		_rows_max = maxi(_rows_max, rows.size())
		if not board.rows.is_empty() and int(board.rows[0].best) >= int(_top_seen.get("best", 0)):
			_top_seen = board.rows[0])
	client.npc_snapshot.connect(func(_n: NetNpcState) -> void: _npcs += 1)
	var err := client.connect_to(str(args.get("host", "127.0.0.1")), int(args.get("port", P.DEFAULT_PORT)))
	if err != OK:
		_failed = "connect_to: %s" % client.last_error


func _step() -> int:
	# This headless client has no map loaded ("").
	return JoinFlow.next_step(client.server_map_state, client.server_map_id, client.am_picker(), "", JoinFlow.installed_maps())


func _on_connected(w: Dictionary) -> void:
	_welcome = w
	_first_step = _step()
	print("evt=connected role=%s id=%d map_state=%d map=%s picker=%d maps=%s step=%d" % [role, client.my_id,
			client.server_map_state, client.server_map_id, client.picker_id, ",".join(client.server_maps), _first_step])
	if client.server_map_state == P.MAP_LOADED:
		_on_loaded()
	if role == "waiter":
		client.send_map_select(want_map)       # not ours to choose: must be refused


func _on_map_changed(state: int, map_id: String, picker: int) -> void:
	_map_events.append([state, map_id, picker])
	print("evt=map_changed role=%s state=%d map=%s picker=%d" % [role, state, map_id, picker])
	if state == P.MAP_LOADED:
		_on_loaded()


func _on_loaded() -> void:
	_loaded_at = _t
	_loaded_step = _step()
	# Park on a road of the server's map so its traffic streams to us.
	var data := SimMapData.for_server(client.server_map_id)
	if data != null and data.graph != null and data.graph.edge_count() > 0 and client.server_map_id != "grid":
		src.pos = data.graph.sample(0, 1.0) + Vector3(0, 0.5, 0)


func _once(key: String, at: float, since: float) -> bool:
	if _did.has(key) or since < 0.0 or _t - since < at:
		return false
	_did[key] = true
	return true


func _process(delta: float) -> void:
	_t += delta
	if _done:
		return
	if not _failed.is_empty() or _t >= run_s:
		_finish()
		return
	if not client.is_online():
		return
	match role:
		"picker":
			if _once("bad", 0.6, _other_at):
				client.send_map_select("nowhere")
			if _once("pick", 1.4, _other_at):
				client.send_map_select(want_map)
			if _once("combo", 2.0, _loaded_at):
				client.send_combo_banked(12000, 120, 8.5, NetTestUtil.stunts_for(12000, 8.5, 120))
			if _once("low", 3.0, _loaded_at):
				client.send_combo_banked(900, 9, 1.5, NetTestUtil.stunts_for(900, 1.5, 9))
			if _once("mode", 5.0, _loaded_at):
				client.handling_mode = P.MODE_ARCADE
				client.send_mode(P.MODE_ARCADE)
		"waiter":
			if _once("combo", 3.5, _loaded_at):
				client.send_combo_banked(30000, 300, 40.0, NetTestUtil.stunts_for(30000, 40.0, 300, client.handling_mode))
		"again":
			if _once("lobby_combo", 0.5, 0.0):
				client.send_combo_banked(700, 7, 2.0, NetTestUtil.stunts_for(700, 2.0, 7))
			if _once("pick", 1.5, 0.0):
				client.send_map_select(want_map)


func _expect(cond: bool, what: String) -> void:
	if not cond:
		failures.append(what)


func _finish() -> void:
	_done = true
	var S := JoinFlow.Step
	var rows := board.rows
	var installed := JoinFlow.installed_maps().has(want_map)
	var switch_step: int = S.SWITCH_MAP if installed else S.MISSING_MAP
	_expect(_failed.is_empty(), "connection: " + _failed)
	_expect(not _welcome.is_empty(), "no WELCOME")
	if not _welcome.is_empty():
		match role:
			"picker", "again":
				_expect(int(_welcome.get("map_state", -1)) == P.MAP_LOBBY, "WELCOME was not a lobby")
				_expect(int(_welcome.get("picker", 0)) == client.my_id, "was not named the picker")
				_expect(_first_step == S.PICK_MAP, "first step %d, want PICK_MAP" % _first_step)
				_expect((_welcome.get("maps", PackedStringArray()) as PackedStringArray).has(want_map), "server does not offer " + want_map)
				_expect(client.server_map_state == P.MAP_LOADED and client.server_map_id == want_map, "map not loaded: state %d '%s'" % [client.server_map_state, client.server_map_id])
				_expect(_loaded_step == switch_step, "step after load %d, want %d" % [_loaded_step, switch_step])
			"waiter":
				_expect(int(_welcome.get("map_state", -1)) == P.MAP_LOBBY, "WELCOME was not a lobby")
				_expect(int(_welcome.get("picker", 0)) != client.my_id and int(_welcome.get("picker", 0)) > 0, "picker in WELCOME: %s" % _welcome.get("picker"))
				_expect(_first_step == S.WAIT_PICKER, "first step %d, want WAIT_PICKER" % _first_step)
				_expect(_notices.size() >= 1, "no notice for the unauthorised MAP_SELECT")
				_expect(_loaded_at > 1.0, "the map loaded at %.2f s: before the picker chose?" % _loaded_at)
				_expect(client.server_map_id == want_map, "map '%s'" % client.server_map_id)
				_expect(_loaded_step == switch_step, "step after load %d, want %d" % [_loaded_step, switch_step])
			"late":
				_expect(int(_welcome.get("map_state", -1)) == P.MAP_LOADED and str(_welcome.get("map_id", "")) == want_map, "WELCOME did not carry the map")
				_expect(int(_welcome.get("picker", -1)) == 0, "a picker was named for a loaded map")
				_expect(_first_step == switch_step, "first step %d, want %d" % [_first_step, switch_step])
				_expect(_map_events.is_empty(), "MAP_CHANGED after joining: %s" % [_map_events])
		match role:
			"picker":
				_expect(_notices.size() >= 1, "no notice for the unknown map id")
				_expect(_npcs > 0, "no NPCs of the map arrived")
				_expect(board.local_best() == 12000, "own best %d, want 12000 (the later 900 must not lower it)" % board.local_best())
				_expect(int(_top_seen.get("best", 0)) == 30000 and int(_top_seen.get("mode", 0)) == P.MODE_ARCADE and str(_top_seen.get("name", "")) == "Bo",
						"best row seen: %s" % [_top_seen])
				_expect(_rows_max == 3, "most rows seen %d, want 3" % _rows_max)
				_expect(rows.size() == 1 and int(rows[0].id) == client.my_id, "leavers were not dropped from the board: %s" % [rows])
			"waiter":
				_expect(board.local_best() == 30000 and not rows.is_empty() and int(rows[0].id) == client.my_id, "not on top with 30000: %s" % [rows])
				_expect(rows.size() >= 2 and int(rows[1].best) == 12000, "second row: %s" % [rows])
				var saw_mode := false
				for e: Array in _mode_events:
					saw_mode = saw_mode or (e[0] != client.my_id and e[1] == P.MODE_ARCADE)
				_expect(saw_mode, "did not hear the picker switch to Arcade")
			"late":
				_expect(rows.size() == 3, "board rows %d, want 3" % rows.size())
				_expect(rows.size() == 3 and int(rows[0].best) == 30000 and int(rows[1].best) == 12000 and int(rows[2].best) == 0, "board: %s" % [rows])
				_expect(rows.size() == 3 and str(rows[0].name) == "Bo" and int(rows[0].mode) == P.MODE_ARCADE, "top row name / mode: %s" % [rows.slice(0, 1)])
				_expect(board.display_rows().size() == 3 and board.display_rows()[2].local, "own row is not flagged local")
			"again":
				_expect(rows.size() == 1 and int(rows[0].best) == 0, "new session board: %s" % [rows])
	var ok := failures.is_empty()
	print("evt=RESULT role=%s ok=%s welcome_state=%s map=%s first_step=%d loaded_step=%d loaded_at=%.2f npcs=%d boards=%d rows=%d best=%d top=%d notices=%d failures=\"%s\"" % [
			role, ok, _welcome.get("map_state", -1), client.server_map_id, _first_step, _loaded_step, _loaded_at, _npcs, _boards,
			rows.size(), board.local_best(), int(rows[0].best) if not rows.is_empty() else -1, _notices.size(), "; ".join(failures)])
	client.disconnect_from("test done")
	await get_tree().create_timer(0.3).timeout
	get_tree().quit(0 if ok else 1)

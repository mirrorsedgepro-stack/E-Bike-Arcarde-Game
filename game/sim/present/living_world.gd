class_name LivingWorld
extends Node
## The living city of one map session: traffic, pedestrians, police + heat,
## signals, safehouses and their HUD - offline from an in-process WorldSim, or
## from a LAN server after joining one (F2). MapGameplay adds it when the map
## has sim data (MapDef.sim_builder / road_hints_path / "grid").
##
##   offline:  WorldSimHost -> SimLoopback --.
##   online:   NetClient -------------------+-> NpcPresenter (view, crowd, colliders)
##             PursuitClient <- HeatSystem (offline) | MSG_HEAT (online) -> HeatHud
##
## Keys: F3 (pad: R3 + Back) debug overlay, F2 (pad: R3 + Start) LAN menu.
## Command line (after `--`): --join=IP[:port] connects straight away,
## --sim-log prints the overlay text every 5 s, --no-sim leaves the map empty,
## --no-join-ui answers the join screens by itself (headless runs do anyway).
##
## Joining (JoinFlow, docs/NETWORK.md 12a): a server in its lobby lets the
## first player pick the map (map picker here); when the server's map is not
## the one loaded, the game switches to it through MapSwitch and re-joins, or
## disconnects with a message when it is not installed; then every player
## picks Realistic / Arcade (mode picker).
## docs/INTEGRATION.md has the full wiring.

signal mode_changed(online: bool)

const GROUP := &"living_world"
const LOCAL_PLAYER := 1
## Closing speed (m/s) above which hitting an NPC throws the rider.
const BAIL_SPEED_VEHICLE := 5.0
const BAIL_SPEED_PED := 7.0
const BUSTED_HOLD_S := 2.5
## After a bust the rider is let go: nothing counts for this long after the reset.
const RELEASE_GRACE_S := 4.0
const TYPE_NAMES: PackedStringArray = ["cars", "vans", "buses", "peds", "patrol", "pursuit", "p-bikes", "heli", "roadblock"]

var session: MapSession
var scorer: StuntScorer
var rider: RiderRig
var garage: Garage

var data: SimMapData
var host: WorldSimHost
var presenter: NpcPresenter
var pursuit: PursuitClient
var heat_hud: HeatHud
var heads: SignalHeads
var client: NetClient
var browser: LanBrowser
## Set by MapGameplay before start(): the player's handling mode and the
## top-right scoreboard (both optional).
var handling: HandlingControl
var scoreboard: ScoreboardHud
## Map picker / mode picker (one modal list, reused).
var menu: ChoiceMenu
## True: no join screens; the picker takes the current map (or the server's
## default) and the saved handling mode is kept. Headless and --no-join-ui.
var auto_join := false
var overlay: Label
var safehouse_root: Node3D
## Offline line of sight of a streamed map (null: occluder boxes / none).
var world_collision: WorldCollision
## Why there is no living world (empty = running).
var note := ""
var hits := 0
var bails := 0
var near_misses := 0
var busts := 0
var escapes := 0

var _ui: CanvasLayer
var _busted_t := -1.0
var _grace_t := 0.0
var _log_every := 0.0
var _log_t := 0.0
var _overlay_t := 0.0
var _counts := PackedInt32Array()
var _event := {}
var _map_warning := ""
var _menu_kind := ""               ## "map" | "mode" | ""
var _mode_asked := false           ## the mode picker was shown for this connection
var _wait_text := ""
var _crowd_wired := false


func _init() -> void:
	add_to_group(GROUP)
	process_mode = Node.PROCESS_MODE_ALWAYS


## Call once, after the node is in the tree. False = this map has no road
## graph on this machine (the session stays an empty map; `note` says why).
func start(p_session: MapSession, p_scorer: StuntScorer, p_rider: RiderRig, p_garage: Garage) -> bool:
	session = p_session
	scorer = p_scorer
	rider = p_rider
	garage = p_garage
	data = SimMapData.for_map(session.map_def)
	if data == null:
		note = "no road graph for this map"
		return false
	var bike := session.bike

	presenter = NpcPresenter.new()
	presenter.name = "NpcPresenter"
	presenter.bike = bike
	session.add_child(presenter)
	presenter.npc_hit.connect(_on_npc_hit)
	presenter.near_miss.connect(_on_near_miss)
	# NPC bodies are solid for the bike body; wheels / ground probes keep
	# reading the world layer only (ground_mask untouched).
	bike.collision_mask |= NpcPresenter.LAYER_NPC

	host = WorldSimHost.new()
	host.name = "WorldSimHost"
	host.time_of_day = _time_of_day()
	add_child(host)

	pursuit = PursuitClient.new()
	pursuit.name = "PursuitClient"
	pursuit.process_mode = Node.PROCESS_MODE_PAUSABLE
	pursuit.bike = bike
	pursuit.local_player_id = LOCAL_PLAYER
	add_child(pursuit)
	if scorer != null:
		pursuit.set_scorer(scorer)
		scorer.stunt_scored.connect(_on_stunt_scored)
	pursuit.busted.connect(_on_busted)
	pursuit.escaped.connect(func(_cash: int, _mult: float) -> void: escapes += 1)

	_ui = CanvasLayer.new()
	_ui.name = "LivingWorldUi"
	_ui.layer = 2
	add_child(_ui)
	heat_hud = HeatHud.new()
	heat_hud.name = "HeatHud"
	_ui.add_child(heat_hud)
	# HeatHud only sets its anchors; without the offsets it stays 0 x 0 at the
	# top-left corner and its centred panel hangs half off the screen.
	heat_hud.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	heat_hud.set_client(pursuit)
	heat_hud.camera = session.chase_camera
	_build_overlay()

	heads = SignalHeads.new()
	heads.name = "SignalHeads"
	session.add_child(heads)
	heads.build(data.graph)
	_build_safehouses()

	client = NetClient.new()
	client.name = "NetClient"
	client.process_mode = Node.PROCESS_MODE_ALWAYS
	add_child(client)
	client.connected.connect(_on_connected)
	client.disconnected.connect(_on_disconnected)
	client.map_changed.connect(_on_map_changed)
	client.notice.connect(_on_notice)
	if handling != null:
		client.handling_mode = handling.mode
		handling.mode_changed.connect(_on_handling_changed)
	menu = ChoiceMenu.new()
	menu.name = "JoinMenu"
	_ui.add_child(menu)
	menu.chosen.connect(_on_menu_chosen)
	menu.cancelled.connect(_on_menu_cancelled)
	auto_join = DisplayServer.get_name() == "headless" or OS.get_cmdline_user_args().has("--no-join-ui")
	_register_actions()
	var ok := _go_offline()
	# A map switch asked for by a server (MapSwitch) re-joins it here; --join=
	# does the same from the command line.
	var pending := MapSwitch.take_join()
	var join_target := str(pending.get("ip", ""))
	var join_port := int(pending.get("port", NetProtocol.DEFAULT_PORT))
	var join_name := str(pending.get("name", ""))
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--join=") and join_target.is_empty():
			join_target = arg.substr(7)
			join_port = NetProtocol.DEFAULT_PORT
			if join_target.contains(":"):
				join_port = int(join_target.get_slice(":", 1))
				join_target = join_target.get_slice(":", 0)
		elif arg == "--sim-log":
			_log_every = 5.0
	if not join_target.is_empty():
		client.player_name = join_name if not join_name.is_empty() else _player_name()
		var err := client.connect_to(join_target, join_port)
		if err != OK:
			push_warning("LivingWorld: joining %s:%d failed: %s" % [join_target, join_port, client.last_error])
	return ok


func is_online() -> bool:
	return client != null and client.is_online()


## The local WorldSim (null online). The tick runs on the host's sim thread:
## this waits for the tick in flight, so the caller may touch the sim until
## the next physics frame. Tools and tests only; game code uses host.post(),
## host.mirror and host.stats (see WorldSimHost).
func sim() -> WorldSim:
	if host == null or host.sim == null:
		return null
	host.sync()
	return host.sim


# ------------------------------------------------------------------ modes ----

func _go_offline() -> bool:
	if not host.start(data, session.bike, int(Time.get_unix_time_from_system()) & 0x7FFFFFFF if session.map_def == null or not session.map_def.sim.has("seed") else int(session.map_def.sim["seed"])):
		note = "the world sim could not start"
		return false
	var s := host.sim
	_hook_world_collision(s)
	presenter.set_source(host.loopback)
	pursuit.local_player_id = LOCAL_PLAYER
	pursuit.bind_heat_mirror(host.mirror, LOCAL_PLAYER)
	if scorer != null and s.peds != null and not _crowd_wired:
		# What PedDirector.connect_scorer does, routed through the host: the
		# crowd lives on the sim thread.
		_crowd_wired = true
		scorer.stunt_scored.connect(func(_id: Variant, points: Variant, _detail: Variant) -> void:
			_crowd(PedDirector.intensity_from_points(float(points)), false))
		scorer.combo_banked.connect(func(_cash: Variant, score: Variant, _mult: Variant) -> void:
			_crowd(clampf(float(score) / 1500.0, 0.4, 1.0), false))
		scorer.combo_lost.connect(func(_score: Variant, reason: Variant) -> void:
			if str(reason) == "crash":
				_crowd(0.5, true))
	mode_changed.emit(false)
	return true


# A streamed map (Oran Park) has no occluder boxes in its sim data: police and
# helicopter line of sight comes from the map's headless collision subset
# (height fields + building footprints, docs/WORLD_STREAMING.md 10), the same
# data the dedicated server uses. Lazy: a chunk is read (57 KiB, ~6 ms) the
# first time a sight line crosses it, on the sim thread - the only thread that
# ever touches `world_collision` after this call.
func _hook_world_collision(s: WorldSim) -> void:
	world_collision = null
	if session.map_def == null or session.map_def.id != "oran_park" or not data.occluder_rects.is_empty():
		return
	var wc := WorldCollision.new()
	if not wc.open(MapRegistry.ORAN_PARK_DIR):
		return
	wc.lazy = true
	world_collision = wc
	s.ctx.los_override = wc.line_of_sight


func _crowd(intensity: float, crash: bool) -> void:
	if host == null or not host.is_running():
		return
	var s := host.sim
	if s.peds == null:
		return
	var pos := session.bike.global_position
	if crash:
		host.post(func() -> void: s.peds.on_world_event(&"crash", pos, {"intensity": intensity, "player_id": LOCAL_PLAYER}))
	else:
		host.post(func() -> void: s.peds.crowd_reaction(pos, intensity, LOCAL_PLAYER))


func _on_connected(welcome: Dictionary) -> void:
	# The server owns the world now: no local sim, heat comes over the wire.
	host.stop()
	presenter.set_source(client)
	pursuit.local_player_id = client.my_id
	pursuit.bind_net_client(client)
	_map_warning = ""
	_mode_asked = false
	if browser != null and browser.visible:
		_close_browser()
	if scoreboard != null:
		scoreboard.player_name = client.player_name
		scoreboard.bind_online(client)
	mode_changed.emit(true)
	_advance_join()


func _on_disconnected(_text: String) -> void:
	_map_warning = ""
	_close_menu()
	_set_wait("")
	if scoreboard != null:
		scoreboard.go_offline()
	if host != null and not host.is_running():
		_go_offline()


# ------------------------------------------------------------------- join ----

func _on_map_changed(_state: int, _map_id: String, _picker: int) -> void:
	# A new map session: scores start again (the server sends the board too).
	_advance_join()


func _on_notice(kind: int, text: String) -> void:
	if kind == NetProtocol.NOTICE_INFO and session.hud != null:
		_flash(text, 4.0)


func _on_handling_changed(mode: int) -> void:
	client.handling_mode = mode
	if client.is_online():
		client.send_mode(mode)


## The next join screen for the server's current map state (JoinFlow).
func _advance_join() -> void:
	if not client.is_online():
		return
	var mine := String(session.map_def.id) if session.map_def != null else String(data.map_id)
	var installed := JoinFlow.installed_maps()
	var theirs := client.server_map_id
	_set_wait("")
	match JoinFlow.next_step(client.server_map_state, theirs, client.am_picker(), mine, installed):
		JoinFlow.Step.PICK_MAP:
			var rows := JoinFlow.picker_rows(client.server_maps, installed, JoinFlow.map_titles())
			var focus := JoinFlow.default_row(rows, mine, client.server_default_map)
			if auto_join:
				if focus >= 0:
					client.send_map_select(str(rows[focus].id))
				else:
					_leave_server("This server offers no map that is installed here (%s)." % ", ".join(client.server_maps))
				return
			_open_menu("map")
			menu.can_cancel = true
			menu.open_map_picker(client.server_name, rows, focus)
		JoinFlow.Step.WAIT_PICKER:
			_close_menu()
			var who: Dictionary = client.roster.get(client.picker_id, {})
			_set_wait("Waiting for %s to choose the map..." % str(who.get("name", "the first player")))
		JoinFlow.Step.SWITCH_MAP:
			_close_menu()
			_set_wait("Loading %s..." % str(JoinFlow.map_titles().get(theirs, theirs)))
			# The scene (and this client) is replaced; the new map re-joins.
			var ip := client.server_address
			var port := client.server_port
			var who := client.player_name
			var tree := get_tree()
			(func() -> void:
				if not MapSwitch.switch_to(tree, StringName(theirs), ip, port, who):
					_leave_server(JoinFlow.missing_text(theirs))).call_deferred()
		JoinFlow.Step.MISSING_MAP:
			_leave_server(JoinFlow.missing_text(theirs))
		JoinFlow.Step.PICK_MODE:
			if theirs.is_empty() and not mine.is_empty():
				_map_warning = "Server runs no map (demo cars): its traffic will not match these streets"
			if _mode_asked or handling == null or auto_join:
				_close_menu()
				return
			_mode_asked = true
			_open_menu("mode")
			menu.can_cancel = true
			menu.open_mode_picker(handling.mode)


func _on_menu_chosen(id: String) -> void:
	var kind := _menu_kind
	_close_menu()
	match kind:
		"map":
			client.send_map_select(id)
			_set_wait("Loading the map on the server...")
		"mode":
			if handling != null:
				handling.set_mode(HandlingMode.from_id(id))


func _on_menu_cancelled() -> void:
	var kind := _menu_kind
	_close_menu()
	# Leaving the map picker = leaving the server (the next player picks);
	# leaving the mode picker keeps the saved mode.
	if kind == "map":
		client.disconnect_from("left the server")


func _open_menu(kind: String) -> void:
	_menu_kind = kind
	if session.rider_input != null:
		session.rider_input.process_mode = Node.PROCESS_MODE_DISABLED
	if handling != null:
		handling.input_enabled = false


func _close_menu() -> void:
	if _menu_kind.is_empty():
		return
	_menu_kind = ""
	menu.close()
	if handling != null:
		handling.input_enabled = true
	if session.rider_input != null and (browser == null or not browser.visible):
		session.rider_input.process_mode = Node.PROCESS_MODE_PAUSABLE


func _leave_server(text: String) -> void:
	_close_menu()
	push_warning("LivingWorld: " + text)
	client.disconnect_from(text)
	_flash(text, 6.0)
	if browser != null:
		browser.show_error(text)


func _set_wait(text: String) -> void:
	if session.hud == null:
		return
	if text.is_empty():
		if not _wait_text.is_empty() and session.hud.message == _wait_text:
			session.hud.message = ""
	else:
		session.hud.message = text
	_wait_text = text


func _flash(text: String, seconds: float) -> void:
	if session.hud == null:
		return
	session.hud.message = text
	get_tree().create_timer(seconds).timeout.connect(func() -> void:
		if is_instance_valid(session) and session.hud != null and session.hud.message == text:
			session.hud.message = "")


# ------------------------------------------------------------------ frame ----

func _physics_process(_delta: float) -> void:
	if host == null or not host.is_running() or get_tree().paused:
		return
	var st := host.player_state
	# Arrested / just released: the heat system ignores the rider (same switch
	# venues use), so the car that pulled them over cannot re-offend them.
	st[&"in_venue"] = _busted_t >= 0.0 or _grace_t > 0.0
	st[&"stunting"] = scorer != null and scorer.detector.is_busy()
	if garage != null:
		var id := garage.get_active_bike_id()
		if garage.catalog.has_bike(id):
			st[&"bike_tier"] = int(garage.catalog.bike(id).get("tier", 1))


func _process(delta: float) -> void:
	if heads != null:
		if is_online():
			heads.world_time_s = client.server_time_ms() / 1000.0
		elif host != null and host.sim != null:
			heads.world_time_s = host.loopback.clock_ms / 1000.0
	if not get_tree().paused:
		_grace_t = maxf(0.0, _grace_t - delta)
		if _busted_t >= 0.0:
			_busted_t -= delta
			if _busted_t < 0.0:
				_grace_t = RELEASE_GRACE_S
				# A streamed map's spawn can be kilometres away (and its chunks
				# unloaded): the rider is let go where they were stopped.
				session.reset_bike(session.upright_here() if "streamer" in session else session.spawn_transform)
	if _log_every > 0.0:
		_log_t -= delta
		if _log_t <= 0.0:
			_log_t = _log_every
			print(debug_text() + "\n")
	if overlay != null and overlay.visible:
		_overlay_t -= delta
		if _overlay_t <= 0.0:
			_overlay_t = 0.25
			overlay.text = debug_text()


# ----------------------------------------------------------------- events ----

func _on_npc_hit(npc_type: int, closing: float, npc_id: int) -> void:
	hits += 1
	var with := NpcContact.event_class(npc_type)
	if host != null and host.is_running():
		_event.clear()
		_event[&"with"] = with
		_event[&"impact"] = closing
		_event["npc_id"] = npc_id
		host.report_event(&"collision", _event)
	var limit := BAIL_SPEED_PED if npc_type == NetProtocol.NPC_PEDESTRIAN else BAIL_SPEED_VEHICLE
	if closing >= limit and rider != null and not bool(session.bike.get_telemetry().get("crashed", false)):
		# The native core only crashes on ground impacts (its probes read the
		# world layer); a hit on an NPC throws the rider through the rig.
		bails += 1
		rider.bail(&"collision")
		if scorer != null and scorer.has_method(&"forfeit"):
			scorer.forfeit(&"crash")
		if host != null and host.is_running():
			host.report_event(&"crash", {"intensity": clampf(closing / 15.0, 0.3, 1.0)})


func _on_near_miss(speed: float, gap: float) -> void:
	near_misses += 1
	if scorer != null:
		scorer.report_near_miss(speed, gap)
	if host != null and host.is_running():
		_event.clear()
		_event["speed"] = speed
		_event["distance"] = gap
		host.report_event(&"near_miss", _event)


func _on_stunt_scored(_id: StringName, _points: int, _detail: Dictionary) -> void:
	# Pedestrians hear the scorer through PedDirector.connect_scorer; the
	# police hear it here (not through the context: no double crowd reaction).
	if host != null and host.is_running():
		var s := host.sim
		var pos := session.bike.global_position
		host.post(func() -> void: s.heat.on_event(&"stunt", pos, {&"player": LOCAL_PLAYER}))


func _on_busted(fine: int) -> void:
	busts += 1
	if session.hud != null:
		session.hud.message = "BUSTED   -$%d" % fine
	if _busted_t < 0.0:
		_busted_t = BUSTED_HOLD_S


# ------------------------------------------------------------------ input ----

func _register_actions() -> void:
	# Runtime actions: project.godot's [input] stays as generated.
	if not InputMap.has_action(&"net_menu"):
		InputMap.add_action(&"net_menu")
		var k := InputEventKey.new()
		k.physical_keycode = KEY_F2
		InputMap.action_add_event(&"net_menu", k)


func _input(event: InputEvent) -> void:
	if presenter == null:
		return
	# Pad combos: hold R3 (look back) and press Back / Start. Handled here so
	# the plain Back (reset) / Start (pause) actions do not fire as well.
	if event is InputEventJoypadButton and event.pressed and Input.is_joy_button_pressed(event.device, JOY_BUTTON_RIGHT_STICK):
		if event.button_index == JOY_BUTTON_BACK:
			get_viewport().set_input_as_handled()
			_toggle_overlay(true)
		elif event.button_index == JOY_BUTTON_START:
			get_viewport().set_input_as_handled()
			toggle_browser()


func _unhandled_input(event: InputEvent) -> void:
	if presenter == null:
		return
	if event.is_action_pressed(&"debug_overlay"):
		_toggle_overlay(false)
	elif event.is_action_pressed(&"net_menu"):
		get_viewport().set_input_as_handled()
		toggle_browser()


func _toggle_overlay(also_bike_hud: bool) -> void:
	overlay.visible = not overlay.visible
	_overlay_t = 0.0
	if also_bike_hud and session.hud != null:
		var label: Variant = session.hud.get(&"_debug_label")
		if label is Label:
			(label as Label).visible = overlay.visible


func toggle_browser() -> void:
	if browser != null and browser.visible:
		_close_browser()
		return
	if browser == null:
		browser = LanBrowser.new()
		browser.name = "LanBrowser"
		browser.client = client
		browser.visible = false
		browser.theme = ShellTheme.control_theme()     # readable at 1280x720 (docs/SHELL.md)
		_ui.add_child(browser)
		browser.closed.connect(_close_browser)
	if not _menu_kind.is_empty():
		return                         # a join screen is up: answer that first
	if not client.is_online():
		client.player_name = _player_name()
	if handling != null:
		client.handling_mode = handling.mode
	browser.visible = true
	# The rider keeps both hands off the bars while in the menu.
	if session.rider_input != null:
		session.rider_input.process_mode = Node.PROCESS_MODE_DISABLED


func _close_browser() -> void:
	if browser != null:
		browser.visible = false
	if session.rider_input != null and _menu_kind.is_empty():
		session.rider_input.process_mode = Node.PROCESS_MODE_PAUSABLE


func _player_name() -> String:
	var n := OS.get_environment("EBIKE_PLAYER_NAME")
	return n if not n.is_empty() else "Rider"


# ---------------------------------------------------------------- visuals ----

func _time_of_day() -> float:
	match str(session.get(&"environment_preset")):
		"dusk":
			return 18.5
		"night":
			return 23.0
	return 13.0


func _build_safehouses() -> void:
	safehouse_root = Node3D.new()
	safehouse_root.name = "Safehouses"
	session.add_child(safehouse_root)
	if data.safehouses.is_empty():
		return
	var ring_mat := StandardMaterial3D.new()
	ring_mat.albedo_color = Color(0.15, 1.0, 0.5, 0.22)
	ring_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	ring_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	ring_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	var beam_mat := ring_mat.duplicate() as StandardMaterial3D
	beam_mat.albedo_color = Color(0.2, 1.0, 0.55, 0.35)
	for sh: Vector4 in data.safehouses:
		var pos := Vector3(sh.x, sh.y, sh.z)
		pos.y = session.ground_height(pos, sh.y)
		# low ring on the ground marking the radius
		var ring := MeshInstance3D.new()
		var cyl := CylinderMesh.new()
		cyl.top_radius = sh.w
		cyl.bottom_radius = sh.w
		cyl.height = 0.5
		cyl.radial_segments = 32
		cyl.rings = 1
		cyl.cap_top = false
		cyl.cap_bottom = false
		cyl.material = ring_mat
		ring.mesh = cyl
		ring.position = pos + Vector3(0.0, 0.25, 0.0)
		ring.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		safehouse_root.add_child(ring)
		# tall beacon visible over the rooftops
		var beam := MeshInstance3D.new()
		var bm := CylinderMesh.new()
		bm.top_radius = 0.35
		bm.bottom_radius = 0.35
		bm.height = 60.0
		bm.radial_segments = 8
		bm.rings = 1
		bm.material = beam_mat
		beam.mesh = bm
		beam.position = pos + Vector3(0.0, 30.0, 0.0)
		beam.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		safehouse_root.add_child(beam)


func _build_overlay() -> void:
	overlay = Label.new()
	overlay.name = "SimOverlay"
	overlay.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	# Left of the scoreboard / combo column (top-right corner, 364 px wide).
	overlay.offset_left = -850
	overlay.offset_right = -380
	overlay.offset_top = 112
	overlay.offset_bottom = 520
	overlay.add_theme_font_size_override(&"font_size", 16)
	overlay.add_theme_color_override(&"font_color", Color(0.85, 1.0, 0.9))
	overlay.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.9))
	overlay.add_theme_constant_override(&"outline_size", 5)
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.visible = false
	_ui.add_child(overlay)


## The F3 panel: NPC counts awake by type, sim tick cost, heat, chunk.
func debug_text() -> String:
	var bike := session.bike
	var pos := bike.global_position
	var lines := PackedStringArray()
	var s: WorldSim = host.sim if host != null else null    # presence only: numbers come from the host's copies
	var online := is_online()
	lines.append("WORLD  %s   map %s%s" % ["ONLINE " + client.server_name if online else "offline", data.map_id,
			("   handling " + HandlingMode.title(handling.mode)) if handling != null else ""])
	if online:
		var modes := ""
		for id: int in client.roster:
			var e: Dictionary = client.roster[id]
			if int(e.get("role", 0)) == NetProtocol.ROLE_PLAYER:
				modes += "%s [%s]  " % [e.get("name", "?"), HandlingMode.tag(int(e.get("mode", 0)))]
		lines.append("riders: " + modes)
	if not _map_warning.is_empty():
		lines.append("! " + _map_warning)
	var c := presenter.counts
	if s != null:
		if not host.counts.is_empty():
			c = host.counts
		var ts := host.stats
		lines.append("sim tick  mean %.2f ms  p99 %.2f ms  (30 Hz, %s; main thread %.2f ms)" % [float(ts.mean_us) / 1000.0, float(ts.p99_us) / 1000.0,
				"sim thread" if host.threaded else "inline, budget 1.0", host.main_usec / 1000.0])
		lines.append("awake %d   published/tick %d" % [host.awake_count, host.loopback.last_published])
	var row := ""
	for i: int in mini(c.size(), TYPE_NAMES.size()):
		if c[i] > 0 or i < 4:
			row += "%s %d  " % [TYPE_NAMES[i], c[i]]
	lines.append(("awake: " if s != null else "known: ") + row)
	lines.append("drawn: vehicles %d (cap %d)  peds %d   colliders %d" % [presenter.visible_vehicles, presenter.max_vehicle_visuals, presenter.crowd.drawn, presenter.active_colliders])
	var v := pursuit.get_pursuit_view()
	lines.append("heat %d (peak %d)  %s  unseen %.1f / %.0f s  units %d" % [int(v.get(&"heat", 0)), int(v.get(&"peak_heat", 0)),
			["-", "SEEN", "SEARCHING", "COOLDOWN"][clampi(int(v.get(&"status", 0)), 0, 3)], float(v.get(&"unseen_s", 0.0)),
			float(v.get(&"evade_total_s", 0.0)), int(v.get(&"units", 0))])
	if s != null:
		var st := host.player_state
		lines.append("rider: %s%s%s%s%s" % ["footpath " if st.get(&"on_footpath", false) else "road ", "wheelie " if st.get(&"wheelie", false) else "",
				"air " if st.get(&"airborne", false) else "", "stunt " if st.get(&"stunting", false) else "", "covered" if st.get(&"covered", false) else ""])
	var chunk := NetProtocol.chunk_index_of(pos.x, pos.z)
	lines.append("chunk %d (%d, %d)   pos %.0f, %.0f, %.0f" % [chunk, chunk & 15, chunk >> 4, pos.x, pos.y, pos.z])
	lines.append("hits %d  bails %d  near misses %d  busts %d  escapes %d" % [hits, bails, near_misses, busts, escapes])
	lines.append("signals %d   safehouses %d   F2: LAN" % [heads.head_count, data.safehouses.size()])
	return "\n".join(lines)

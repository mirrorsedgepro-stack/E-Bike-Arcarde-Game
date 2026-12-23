class_name LanBrowser
extends Control
## LAN server browser, built in code, navigable with a controller (focus
## neighbours + ui_accept / ui_cancel) or keyboard and mouse.
##
##   var browser := LanBrowser.new()
##   browser.client = net_client          # a NetClient in the tree
##   ui_layer.add_child(browser)
##
## Lists servers heard on the discovery port (name, players, weather + time,
## version match, ping), refreshes on demand, and has a manual "IP[:port]"
## field for networks where broadcast is filtered. Emits `closed` on ui_cancel.

signal closed
signal connect_requested(address: String, port: int)

const P := preload("res://net/net_protocol.gd")

var client: NetClient:
	set(v):
		if client != null:
			client.state_changed.disconnect(_on_state_changed)
			client.connection_failed.disconnect(_on_failed)
			client.rejected.disconnect(_on_rejected)
			client.disconnected.disconnect(_on_disconnected)
			client.connected.disconnect(_on_connected)
		client = v
		if client != null:
			client.state_changed.connect(_on_state_changed)
			client.connection_failed.connect(_on_failed)
			client.rejected.connect(_on_rejected)
			client.disconnected.connect(_on_disconnected)
			client.connected.connect(_on_connected)
		_refresh_buttons()
var listener := LanDiscovery.Listener.new()
var discovery_port := P.DISCOVERY_PORT

var _list: ItemList
var _status: Label
var _error: Label
var _hint: Label
var _address: LineEdit
var _name: LineEdit
var _connect: Button
var _direct: Button
var _disconnect: Button
var _refresh: Button
var _rows: Array = []
var _selected_key := ""


func _ready() -> void:
	MouseCapture.watch_menu(self, is_visible_in_tree)   # pointer free while the browser is up
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	var panel := PanelContainer.new()
	panel.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	panel.custom_minimum_size = Vector2(860, 560)
	panel.position = -panel.custom_minimum_size * 0.5
	add_child(panel)
	var margin := MarginContainer.new()
	for side: String in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 18)
	panel.add_child(margin)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 10)
	margin.add_child(col)

	var title := Label.new()
	title.text = "LAN MULTIPLAYER"
	title.add_theme_font_size_override("font_size", 26)
	col.add_child(title)

	var name_row := HBoxContainer.new()
	col.add_child(name_row)
	var name_label := Label.new()
	name_label.text = "Rider name"
	name_label.custom_minimum_size.x = 130
	name_row.add_child(name_label)
	_name = LineEdit.new()
	_name.max_length = P.MAX_NAME_BYTES
	_name.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_name.text_changed.connect(func(t: String) -> void:
		if client != null:
			client.player_name = t)
	name_row.add_child(_name)

	_status = Label.new()
	col.add_child(_status)

	_list = ItemList.new()
	_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_list.custom_minimum_size.y = 240
	_list.max_columns = 1
	_list.select_mode = ItemList.SELECT_SINGLE
	_list.item_selected.connect(_on_item_selected)
	_list.item_activated.connect(func(i: int) -> void:
		_on_item_selected(i)
		_connect_selected())
	col.add_child(_list)

	var buttons := HBoxContainer.new()
	buttons.add_theme_constant_override("separation", 10)
	col.add_child(buttons)
	_connect = _button(buttons, "Connect", _connect_selected)
	_refresh = _button(buttons, "Refresh", _on_refresh)
	_disconnect = _button(buttons, "Disconnect", _on_disconnect_pressed)

	var direct_row := HBoxContainer.new()
	direct_row.add_theme_constant_override("separation", 10)
	col.add_child(direct_row)
	var direct_label := Label.new()
	direct_label.text = "Direct IP"
	direct_label.custom_minimum_size.x = 130
	direct_row.add_child(direct_label)
	_address = LineEdit.new()
	_address.placeholder_text = "192.168.1.20  or  192.168.1.20:%d" % P.DEFAULT_PORT
	_address.max_length = 64
	_address.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_address.text_submitted.connect(func(_t: String) -> void: _connect_direct())
	direct_row.add_child(_address)
	_direct = _button(direct_row, "Connect to IP", _connect_direct)

	_error = Label.new()
	_error.add_theme_color_override("font_color", Color(1.0, 0.45, 0.35))
	_error.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_error)
	_hint = Label.new()
	_hint.text = ChoiceMenu.hint_text("back").replace("choose", "select") + "      LAN only (private addresses)"
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.connect(&"device_changed", func(_device: int) -> void:
			_hint.text = ChoiceMenu.hint_text("back").replace("choose", "select") + "      LAN only (private addresses)")
	_hint.add_theme_color_override("font_color", Color(1, 1, 1, 0.55))
	col.add_child(_hint)

	# Controller focus chain: list <-> button row <-> direct row.
	_name.focus_neighbor_bottom = _list.get_path()
	_list.focus_neighbor_top = _name.get_path()
	_list.focus_neighbor_bottom = _connect.get_path()
	for b: Button in [_connect, _refresh, _disconnect]:
		b.focus_neighbor_top = _list.get_path()
		b.focus_neighbor_bottom = _address.get_path()
	_address.focus_neighbor_top = _connect.get_path()
	_direct.focus_neighbor_top = _connect.get_path()

	listener.servers_changed.connect(_rebuild)
	visibility_changed.connect(_on_visibility_changed)
	if client != null:
		_name.text = client.player_name
	_on_visibility_changed()
	_refresh_buttons()


func _exit_tree() -> void:
	listener.stop()


func _process(_delta: float) -> void:
	if not is_visible_in_tree():
		return
	listener.poll()


func _unhandled_input(event: InputEvent) -> void:
	if is_visible_in_tree() and event.is_action_pressed(&"ui_cancel"):
		get_viewport().set_input_as_handled()
		closed.emit()


## "a.b.c.d" or "a.b.c.d:port" -> [ip, port]; [] when malformed.
static func parse_address(text: String) -> Array:
	var t := text.strip_edges()
	var port := P.DEFAULT_PORT
	var colon := t.rfind(":")
	if colon > 0 and t.count(":") == 1:
		var ps := t.substr(colon + 1)
		if not ps.is_valid_int():
			return []
		port = ps.to_int()
		t = t.substr(0, colon)
	if t.to_lower() == "localhost":
		t = "127.0.0.1"
	if LanFilter.parse_ipv4(t) < 0 or port < 1 or port > 65535:
		return []
	return [t, port]


func _button(parent: Node, text: String, handler: Callable) -> Button:
	var b := Button.new()
	b.text = text
	b.custom_minimum_size = Vector2(150, 38)
	b.pressed.connect(handler)
	parent.add_child(b)
	return b


func _on_visibility_changed() -> void:
	if is_visible_in_tree():
		listener.port = discovery_port
		var err := listener.start()
		if err != OK:
			_set_status("Cannot listen on UDP %d (%s): another client on this machine owns it. Use Direct IP." % [
					discovery_port, error_string(err)])
		else:
			_set_status("Searching for servers on the local network...")
		_list.grab_focus.call_deferred()
	else:
		listener.stop()


func _on_refresh() -> void:
	_error.text = ""
	listener.clear()
	if not listener.listening:
		_on_visibility_changed()


func _rebuild() -> void:
	_rows = listener.sorted_servers()
	_list.clear()
	var select := -1
	for i: int in _rows.size():
		var s: Dictionary = _rows[i]
		var ping := "%d ms" % s.ping_ms if int(s.ping_ms) >= 0 else "-- ms"
		var version := "v%s" % s.game_version
		if not s.compatible:
			version += " (incompatible protocol %d)" % s.proto
		elif s.game_version != P.game_version():
			version += " (differs from yours)"
		var text := "%s    %s    %d/%d%s    %s %s    %s    %s    %s:%d" % [
			s.name, map_text(str(s.get("map", "")), bool(s.get("lobby", false))),
			s.players, s.max_players, " FULL" if s.full else "",
			_weather_text(s.weather), _clock(s.time_min), version, ping, s.ip, s.port]
		_list.add_item(text)
		if not s.compatible or s.full:
			_list.set_item_custom_fg_color(i, Color(1, 1, 1, 0.45))
		if "%s:%d" % [s.ip, s.port] == _selected_key:
			select = i
	if select < 0 and not _rows.is_empty():
		select = 0
	if select >= 0:
		_list.select(select)
		_on_item_selected(select)
	if listener.listening:
		_set_status("%d server%s found" % [_rows.size(), "" if _rows.size() == 1 else "s"] if not _rows.is_empty()
				else "Searching for servers on the local network...")
	_refresh_buttons()


## Browser column for the server's map: its title, "lobby" while the first
## player still has to choose, "no map" for a demo-population server.
static func map_text(map_id: String, lobby: bool) -> String:
	if lobby:
		return "lobby (pick a map)"
	if map_id.is_empty():
		return "no map"
	var def := MapRegistry.get_map(StringName(map_id))
	return def.title if def != null else map_id


static func _weather_text(w: int) -> String:
	return ["Clear", "Overcast", "Light rain", "Heavy rain", "Fog"][clampi(w, 0, 4)]


static func _clock(minutes: int) -> String:
	return "%02d:%02d" % [int(minutes / 60.0) % 24, minutes % 60]


func _on_item_selected(i: int) -> void:
	if i >= 0 and i < _rows.size():
		_selected_key = "%s:%d" % [_rows[i].ip, _rows[i].port]
	_refresh_buttons()


func _selected_row() -> Dictionary:
	var sel := _list.get_selected_items()
	if sel.is_empty() or sel[0] >= _rows.size():
		return {}
	return _rows[sel[0]]


func _connect_selected() -> void:
	var s := _selected_row()
	if s.is_empty():
		return
	if not s.compatible:
		_error.text = "That server speaks protocol %d, this game speaks %d. Update the older side." % [s.proto, P.PROTOCOL_VERSION]
		return
	_do_connect(s.ip, s.port)


func _connect_direct() -> void:
	var a := parse_address(_address.text)
	if a.is_empty():
		_error.text = "Enter a LAN IPv4 address, e.g. 192.168.1.20 or 192.168.1.20:%d" % P.DEFAULT_PORT
		return
	_do_connect(a[0], a[1])


func _do_connect(ip: String, port: int) -> void:
	_error.text = ""
	connect_requested.emit(ip, port)
	if client == null:
		return
	if not _name.text.strip_edges().is_empty():
		client.player_name = _name.text.strip_edges()
	var err := client.connect_to(ip, port)
	if err != OK:
		_error.text = client.last_error


func _on_disconnect_pressed() -> void:
	if client != null:
		client.disconnect_from("left the server")


func _on_state_changed(_s: NetClient.State) -> void:
	_refresh_buttons()
	if client == null:
		return
	match client.state:
		NetClient.State.CONNECTING:
			_set_status("Connecting to %s:%d..." % [client.server_address, client.server_port])
		NetClient.State.HANDSHAKE:
			_set_status("Handshake...")
		NetClient.State.OFFLINE:
			_rebuild()


func _on_connected(w: Dictionary) -> void:
	_set_status("Connected to %s as player %d (%d ms)" % [w.server_name, w.player_id, int(client.rtt_ms())])


func _on_failed(text: String) -> void:
	_error.text = "Connection failed: %s" % text


func _on_rejected(_reason: int, text: String) -> void:
	_error.text = "Server refused the connection: %s" % text


func _on_disconnected(text: String) -> void:
	_error.text = "Disconnected: %s" % text


## Shown in the red line (e.g. why the join flow left the server).
func show_error(text: String) -> void:
	if _error != null:
		_error.text = text


func _set_status(text: String) -> void:
	if _status != null:
		_status.text = text


func _refresh_buttons() -> void:
	if _connect == null:
		return
	var offline := client == null or client.state == NetClient.State.OFFLINE
	_connect.disabled = not offline or _selected_row().is_empty()
	_direct.disabled = not offline
	_disconnect.disabled = offline

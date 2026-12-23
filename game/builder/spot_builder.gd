class_name SpotBuilder
extends Node
## Spot Builder: place ramps, rails and a ledge on the map you are riding.
## Offline the pieces are yours alone; on a LAN server they are the server's
## (see "Online" below).
##
##   B / pad X           open / close (riding inputs are off while it is open;
##                       the bike is left standing, the game keeps running)
##   mouse               aims: a ray from the pointer onto the terrain
##   pad                 aims from the centre of the screen (right stick looks)
##   left click / A      place          right click / X   delete the piece aimed at
##   wheel, Z / X, LB/RB rotate, 15 deg steps (hold Shift: smooth, 3 deg)
##   G / Y               slope-align on / off (piece tilts with the ground)
##   Tab / ` , D-pad     next / previous piece, or click the catalogue
##   W A S D, Q / E      fly the camera, hold middle mouse to look, Shift = fast
##
## Rules: at most MAX_PIECES per map; a spot must be ground (not a wall), in
## range, and clear of the bike. The ghost is green where the piece can go and
## red where it cannot.
##
## Saved per map in user://spots/<map id>.json after every change and restored
## by load_saved() when the map starts.
##
## Online (protocol 5, docs/NETWORK.md 12f): the pieces of the server's map
## are shown and solid for everyone. Placing and deleting are REQUESTS: the
## builder sends SPOT_PIECE_ADD / _REMOVE through the NetClient it finds in
## group "net_client", and a piece appears (or goes) when the server says so.
## The server validates (your share of pieces, the map's total, distance from
## your bike, clear of every rider, one piece a second) and keeps the pieces
## per map; a refusal comes back as a `refused` message. Your own offline
## pieces are taken out of the world while you are online (they come back
## offline) and are never uploaded.

signal opened
signal closed
signal pieces_changed
signal refused(reason: String)

const MAX_PIECES := 64
const SAVE_DIR := "user://spots"
const SAVE_VERSION := 1
const SNAP_DEG := 15.0
const SMOOTH_DEG := 3.0
const MAX_RANGE := 150.0
const MIN_GROUND_NORMAL_Y := 0.55
const COL_VALID := Color(0.25, 1.0, 0.45, 0.45)
const COL_INVALID := Color(1.0, 0.25, 0.2, 0.45)
const MSG_ONLINE := "This server does not allow the Spot Builder"
const NET_SERIAL_BASE := 1_000_000      ## rail ids of server pieces never clash with local ones

## Where pieces are added (the map's world node).
var world: Node3D
var camera: ChaseCamera
var bike: Node3D
var map_id := "default"
## Returns true while connected to a server.
var is_online: Callable
## False: nothing is read from or written to user:// (tests set save_dir instead).
var use_save := true
var save_dir := SAVE_DIR

var selected := 0
var yaw_deg := 0.0
var slope_align := false
## Last aim result: {hit, position, normal, piece (Node3D or null), valid, reason}.
var aim := {"hit": false, "valid": false, "reason": "", "piece": null}

var _open := false
var _pieces: Array[Dictionary] = []     # {id, node, xf}
var _ghost: Node3D
var _ghost_id: StringName = &""
var _ghost_valid := true
var _serial := 0
var _suspended := false
var _ui: SpotBuilderPanel
var _capture_id := 0
var _online_poll := 0.0
var _net: NetClient
var _net_pieces: Dictionary = {}        # server piece id -> {id, node, xf, owner}


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_capture_id = MouseCapture.capture(self, func() -> bool:
		return _open and Input.is_mouse_button_pressed(MOUSE_BUTTON_MIDDLE))


func _exit_tree() -> void:
	MouseCapture.drop(_capture_id)


func is_open() -> bool:
	return _open


## Pieces that count against the limit: offline all of them, online the ones
## this player placed on the server.
func piece_count() -> int:
	if not online() or not server_allows():
		return _pieces.size()
	var mine := 0
	for p: Dictionary in _net_pieces.values():
		if _net != null and int(p.owner) == _net.my_id:
			mine += 1
	return mine


func piece_limit() -> int:
	return _net.spot_piece_cap_player if (online() and server_allows()) else MAX_PIECES


## Server pieces shown right now: piece id -> {id, node, xf, owner}.
func net_pieces() -> Dictionary:
	return _net_pieces


## True when the server this client is on takes Spot Builder pieces.
func server_allows() -> bool:
	return _net != null and is_instance_valid(_net) and _net.is_online() and _net.spot_piece_cap_player > 0 \
			and _net.server_map_state == NetProtocol.MAP_LOADED


func pieces() -> Array[Dictionary]:
	return _pieces


func selected_id() -> StringName:
	return SpotCatalog.ids()[selected]


func online() -> bool:
	return is_online.is_valid() and bool(is_online.call())


## Opens the builder. False (and `refused`) on a server that does not take pieces.
func open() -> bool:
	if _open:
		return true
	if online():
		_find_net()
	if online() and not server_allows():
		refused.emit(MSG_ONLINE)
		return false
	_open = true
	if camera != null:
		camera.drone_wheel_fov = false
		var start := camera.global_transform
		if bike != null:
			# Step back and up for an overview of the spot.
			start.origin += start.basis.z * 3.0 + Vector3.UP * 2.0
		camera.enter_drone(start)
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.look_only = true
	if _ui == null:
		_ui = SpotBuilderPanel.new()
		_ui.builder = self
		add_child(_ui)
	_ui.visible = true
	_ui.refresh()
	opened.emit()
	return true


func close() -> void:
	if not _open:
		return
	_open = false
	_drop_ghost()
	if camera != null:
		camera.exit_drone()
		camera.drone_wheel_fov = true
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.look_only = false
	if _ui != null:
		_ui.visible = false
	save()
	closed.emit()


func select(index: int) -> void:
	selected = posmod(index, SpotCatalog.PIECES.size())
	if _ui != null:
		_ui.refresh()


## One rotation step: `steps` notches of 15 deg, snapped; smooth = 3 deg, unsnapped.
func rotate_steps(steps: int, smooth := false) -> void:
	if smooth:
		yaw_deg = wrapf(yaw_deg + SMOOTH_DEG * steps, 0.0, 360.0)
	else:
		yaw_deg = wrapf(snappedf(yaw_deg, SNAP_DEG) + SNAP_DEG * steps, 0.0, 360.0)
	if _ui != null:
		_ui.refresh()


func toggle_slope_align() -> void:
	slope_align = not slope_align
	if _ui != null:
		_ui.refresh()


## Transform of a piece standing at `position` on ground with `normal`.
func piece_transform(position: Vector3, normal: Vector3) -> Transform3D:
	var up := normal.normalized() if slope_align and normal.length_squared() > 0.5 else Vector3.UP
	var fwd := Vector3.FORWARD.rotated(Vector3.UP, deg_to_rad(yaw_deg))
	var z := -(fwd - up * fwd.dot(up))
	if z.length_squared() < 1e-6:
		z = Vector3.BACK
	z = z.normalized()
	var x := up.cross(z).normalized()
	return Transform3D(Basis(x, up, z), position)


## Why a piece cannot go at `position` ("" = it can).
func check_spot(id: StringName, position: Vector3, normal: Vector3) -> String:
	if online():
		return _check_spot_online(id, position, normal)
	if _pieces.size() >= MAX_PIECES:
		return "Piece limit reached (%d)" % MAX_PIECES
	if normal.y < MIN_GROUND_NORMAL_Y:
		return "Too steep here"
	if bike != null and is_instance_valid(bike) and bike.is_inside_tree():
		if bike.global_position.distance_to(position) < SpotCatalog.footprint_radius(id) + 0.8:
			return "Too close to the bike"
	return ""


# The server's rules, checked here first so the ghost is red where the
# request would be refused anyway (the server checks again; it decides).
func _check_spot_online(id: StringName, position: Vector3, normal: Vector3) -> String:
	var P := NetProtocol
	if not server_allows():
		return MSG_ONLINE
	if P.SPOT_PIECE_IDS.find(id) < 0:
		return "This piece cannot be placed on a server"
	if piece_count() >= piece_limit():
		return P.spot_piece_refusal_text(P.SPR_PLAYER_CAP)
	if normal.y < MIN_GROUND_NORMAL_Y:
		return P.spot_piece_refusal_text(P.SPR_TILT)
	var riders: Array[Node] = get_tree().get_nodes_in_group(RemoteBikeProxy.GROUP) if is_inside_tree() else []
	if bike != null and is_instance_valid(bike) and bike.is_inside_tree():
		if bike.global_position.distance_to(position) > P.SPOT_PIECE_RANGE_M - 5.0:
			return P.spot_piece_refusal_text(P.SPR_RANGE)
		riders.append(bike)
	for r: Node in riders:
		var rp := (r as Node3D).global_position
		if (r as Node3D).visible and Vector2(rp.x - position.x, rp.z - position.z).length() < P.SPOT_PIECE_CLEAR_M + 0.3:
			return P.spot_piece_refusal_text(P.SPR_TOO_CLOSE)
	return ""


# Online: ask the server. The piece appears when it answers.
func _request_place(id: StringName, xf: Transform3D) -> void:
	var type := NetProtocol.SPOT_PIECE_IDS.find(id)
	if type < 0 or _net == null or not _net.send_spot_piece_add(type, xf.origin + _net.origin, xf.basis.get_rotation_quaternion()):
		refused.emit("Not connected")


## Places a piece. Returns its node, or null (limit, unknown id; online: the
## request went to the server and the piece arrives with its answer).
func place(id: StringName, xf: Transform3D, check := true) -> Node3D:
	if world == null or not SpotCatalog.has_piece(id):
		return null
	if online():
		if not check:
			return null                     # saved offline pieces are never uploaded
		var why := check_spot(id, xf.origin, xf.basis.y)
		if not why.is_empty():
			refused.emit(why)
			return null
		_request_place(id, xf)
		return null
	if check:
		var reason := check_spot(id, xf.origin, xf.basis.y)
		if not reason.is_empty():
			refused.emit(reason)
			return null
	elif _pieces.size() >= MAX_PIECES:
		return null
	_serial += 1
	var node := SpotCatalog.build(id, false, StringName(map_id), _serial)
	node.transform = xf
	if not _suspended:
		world.add_child(node)
	_pieces.append({"id": id, "node": node, "xf": xf})
	pieces_changed.emit()
	if use_save and check:
		save()
	if _ui != null:
		_ui.refresh()
	return node


func remove(node: Node3D) -> bool:
	for pid: int in _net_pieces:
		if _net_pieces[pid].node == node:
			# A request: the node goes when the server says the piece is gone.
			return _net != null and _net.send_spot_piece_remove(pid)
	for i in _pieces.size():
		if _pieces[i].node == node:
			_pieces.remove_at(i)
			if node.get_parent() != null:
				node.get_parent().remove_child(node)
			node.queue_free()
			pieces_changed.emit()
			if use_save:
				save()
			if _ui != null:
				_ui.refresh()
			return true
	return false


func clear(save_after := true) -> void:
	for p: Dictionary in _pieces:
		var node: Node3D = p.node
		if node.get_parent() != null:
			node.get_parent().remove_child(node)
		node.queue_free()
	_pieces.clear()
	pieces_changed.emit()
	if use_save and save_after:
		save()


## The placed piece a collider belongs to (null: terrain or something else).
func piece_of(collider: Object) -> Node3D:
	var node := collider as Node
	while node != null:
		if node.has_meta(&"spot_net_id") and _net_pieces.has(int(node.get_meta(&"spot_net_id"))):
			return node as Node3D
		for p: Dictionary in _pieces:
			if p.node == node:
				return node as Node3D
		node = node.get_parent()
	return null


## Casts the aim ray and fills `aim`.
func aim_ray(from: Vector3, dir: Vector3) -> Dictionary:
	aim = {"hit": false, "valid": false, "reason": "Aim at the ground", "piece": null}
	if world == null or not world.is_inside_tree():
		return aim
	var query := PhysicsRayQueryParameters3D.create(from, from + dir.normalized() * MAX_RANGE, SpotCatalog.LAYER_WORLD)
	var hit := world.get_world_3d().direct_space_state.intersect_ray(query)
	if hit.is_empty():
		return aim
	aim.hit = true
	aim.position = hit.position
	aim.normal = hit.normal
	aim.piece = piece_of(hit.collider)
	aim.reason = check_spot(selected_id(), hit.position, hit.normal)
	aim.valid = str(aim.reason).is_empty()
	return aim


## Places the selected piece where the last aim_ray() hit.
func place_at_aim() -> Node3D:
	if not bool(aim.hit) or not bool(aim.valid):
		refused.emit(str(aim.reason))
		return null
	return place(selected_id(), piece_transform(aim.position, aim.normal))


func delete_at_aim() -> bool:
	return aim.piece != null and remove(aim.piece)


# --------------------------------------------------------------------- save ---

func save_path() -> String:
	return "%s/%s.json" % [save_dir, map_id.validate_filename()]


func save() -> bool:
	if not use_save:
		return false
	DirAccess.make_dir_recursive_absolute(save_dir)
	var list := []
	for p: Dictionary in _pieces:
		var xf: Transform3D = p.xf
		var q := xf.basis.get_rotation_quaternion()
		list.append({"id": String(p.id), "pos": [xf.origin.x, xf.origin.y, xf.origin.z], "rot": [q.x, q.y, q.z, q.w]})
	var f := FileAccess.open(save_path(), FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify({"version": SAVE_VERSION, "map": map_id, "pieces": list}, "\t"))
	f.close()
	return true


## Replaces the placed pieces with the saved ones. Returns how many were restored.
func load_saved() -> int:
	clear(false)
	if not use_save or not FileAccess.file_exists(save_path()):
		return 0
	var json := JSON.new()
	if json.parse(FileAccess.get_file_as_string(save_path())) != OK or not (json.data is Dictionary):
		push_warning("SpotBuilder: %s is not readable, starting empty" % save_path())
		return 0
	var list: Variant = (json.data as Dictionary).get("pieces", [])
	if not (list is Array):
		return 0
	for e: Variant in list:
		if not (e is Dictionary) or _pieces.size() >= MAX_PIECES:
			continue
		var pos: Variant = e.get("pos")
		var rot: Variant = e.get("rot")
		var id := StringName(str(e.get("id", "")))
		if not SpotCatalog.has_piece(id) or not (pos is Array) or (pos as Array).size() != 3 or not (rot is Array) or (rot as Array).size() != 4:
			continue
		var q := Quaternion(float(rot[0]), float(rot[1]), float(rot[2]), float(rot[3]))
		if not q.is_finite() or q.length_squared() < 0.5:
			continue
		place(id, Transform3D(Basis(q.normalized()), Vector3(float(pos[0]), float(pos[1]), float(pos[2]))), false)
	return _pieces.size()


# ------------------------------------------------------------------ runtime ---

func _process(delta: float) -> void:
	_online_poll -= delta
	if _online_poll <= 0.0:
		_online_poll = 0.5
		var on := online()
		if on and _net == null:
			_find_net()
		_set_suspended(on)
		if not on and not _net_pieces.is_empty():
			_clear_net_pieces()
	if not _open:
		return
	if online() and not server_allows():
		close()
		refused.emit(MSG_ONLINE)
		return
	if camera == null or not camera.is_inside_tree():
		return
	var viewport := camera.get_viewport()
	var point := viewport.get_visible_rect().size * 0.5
	if InputHub.is_kbm() and not Input.is_mouse_button_pressed(MOUSE_BUTTON_MIDDLE):
		point = viewport.get_mouse_position()
	aim_ray(camera.project_ray_origin(point), camera.project_ray_normal(point))
	_update_ghost()
	if _ui != null:
		_ui.set_status(str(aim.reason) if not bool(aim.valid) else "")


# Online: local pieces would exist for this player only. Take them out.
func _set_suspended(suspend: bool) -> void:
	if suspend == _suspended or world == null:
		return
	_suspended = suspend
	for p: Dictionary in _pieces:
		var node: Node3D = p.node
		if suspend and node.get_parent() != null:
			node.get_parent().remove_child(node)
		elif not suspend and node.get_parent() == null:
			world.add_child(node)


# ------------------------------------------------------------------- online ---

# The NetClient of this game (LivingWorld owns it), found by group: the
# builder needs nothing wired from outside.
func _find_net() -> void:
	if _net != null and is_instance_valid(_net):
		return
	_net = null
	if not is_inside_tree():
		return
	for node: Node in get_tree().get_nodes_in_group(NetClient.GROUP):
		if node is NetClient and (node as NetClient).is_online():
			bind_client(node as NetClient)
			return


## Shows the pieces of `client`'s server and sends requests through it
## (_find_net() calls this; tests call it directly).
func bind_client(client: NetClient) -> void:
	if _net == client:
		return
	if _net != null and is_instance_valid(_net):
		_net.spot_pieces_added.disconnect(_on_net_pieces_added)
		_net.spot_pieces_removed.disconnect(_on_net_pieces_removed)
		_net.spot_piece_refused.disconnect(_on_net_piece_refused)
		_net.disconnected.disconnect(_on_net_disconnected)
	_clear_net_pieces()
	_net = client
	if client == null:
		return
	client.spot_pieces_added.connect(_on_net_pieces_added)
	client.spot_pieces_removed.connect(_on_net_pieces_removed)
	client.spot_piece_refused.connect(_on_net_piece_refused)
	client.disconnected.connect(_on_net_disconnected)
	# The table usually arrived before the builder looked.
	_on_net_pieces_added(client.spot_pieces.values(), true)


func _on_net_pieces_added(rows: Array, whole_begin: bool) -> void:
	if whole_begin:
		_clear_net_pieces()
	if world == null or _net == null:
		return
	for row: Dictionary in rows:
		var pid := int(row.get("id", 0))
		var type := int(row.get("type", -1))
		if pid <= 0 or type < 0 or type >= NetProtocol.SPOT_PIECE_IDS.size() or _net_pieces.has(pid) \
				or _net_pieces.size() >= NetProtocol.SPOT_PIECE_HARD_PER_MAP:
			continue
		var id: StringName = NetProtocol.SPOT_PIECE_IDS[type]
		if not SpotCatalog.has_piece(id):
			continue
		var pos: Vector3 = row.get("pos", Vector3.ZERO)
		var rot: Quaternion = row.get("rot", Quaternion.IDENTITY)
		var xf := Transform3D(Basis(rot), pos - _net.origin)
		var node := SpotCatalog.build(id, false, StringName(map_id), NET_SERIAL_BASE + pid)
		node.name = "SpotNet_%d" % pid
		node.set_meta(&"spot_net_id", pid)
		node.transform = xf
		world.add_child(node)
		_net_pieces[pid] = {"id": id, "node": node, "xf": xf, "owner": int(row.get("owner", 0))}
	pieces_changed.emit()
	if _ui != null:
		_ui.refresh()


func _on_net_pieces_removed(ids: PackedInt64Array) -> void:
	for pid: int in ids:
		var p: Variant = _net_pieces.get(pid)
		if p == null:
			continue
		_net_pieces.erase(pid)
		_free_node(p.node)
	pieces_changed.emit()
	if _ui != null:
		_ui.refresh()


func _on_net_piece_refused(_reason: int, text: String) -> void:
	refused.emit(text)


func _on_net_disconnected(_text: String = "") -> void:
	_clear_net_pieces()


func _clear_net_pieces() -> void:
	if _net_pieces.is_empty():
		return
	for p: Dictionary in _net_pieces.values():
		_free_node(p.node)
	_net_pieces.clear()
	pieces_changed.emit()


func _free_node(node: Node3D) -> void:
	if node == null or not is_instance_valid(node):
		return
	if node.get_parent() != null:
		node.get_parent().remove_child(node)
	node.queue_free()


func _update_ghost() -> void:
	var id := selected_id()
	if _ghost == null or _ghost_id != id:
		_drop_ghost()
		_ghost = SpotCatalog.build(id, true)
		_ghost.name = "SpotGhost"
		_ghost_id = id
		_ghost_valid = bool(aim.valid)
		SpotCatalog.tint(_ghost, COL_VALID if _ghost_valid else COL_INVALID)
		world.add_child(_ghost)
	_ghost.visible = bool(aim.hit)
	if not bool(aim.hit):
		return
	_ghost.global_transform = piece_transform(aim.position, aim.normal)
	if bool(aim.valid) != _ghost_valid:
		_ghost_valid = bool(aim.valid)
		SpotCatalog.tint(_ghost, COL_VALID if _ghost_valid else COL_INVALID)


func get_ghost() -> Node3D:
	return _ghost


func _drop_ghost() -> void:
	if _ghost != null:
		_ghost.queue_free()
		_ghost = null
		_ghost_id = &""


func _unhandled_input(event: InputEvent) -> void:
	if not _open or not event.is_pressed() or event.is_echo():
		return
	if event is InputEventMouseButton:
		var b := (event as InputEventMouseButton).button_index
		if b == MOUSE_BUTTON_WHEEL_UP or b == MOUSE_BUTTON_WHEEL_DOWN:
			rotate_steps(1 if b == MOUSE_BUTTON_WHEEL_UP else -1, Input.is_key_pressed(KEY_SHIFT))
			get_viewport().set_input_as_handled()
			return
	if event.is_action(&"builder_place"):
		place_at_aim()
	elif event.is_action(&"builder_delete"):
		delete_at_aim()
	elif event.is_action(&"builder_slope_align"):
		toggle_slope_align()
	elif event.is_action(&"builder_next_piece"):
		select(selected + 1)
	elif event.is_action(&"builder_prev_piece"):
		select(selected - 1)
	elif event.is_action(&"builder_rotate_left"):
		rotate_steps(-1, Input.is_key_pressed(KEY_SHIFT))
	elif event.is_action(&"builder_rotate_right"):
		rotate_steps(1, Input.is_key_pressed(KEY_SHIFT))
	else:
		return
	get_viewport().set_input_as_handled()

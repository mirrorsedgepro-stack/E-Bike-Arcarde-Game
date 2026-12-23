extends Node
## Headless scripted rider for tests/oran_net_loopback.sh: joins a server with
## the real NetClient + NetWorldView, picks the map when it is the picker,
## rides a circle around --at=x,z and reports the NPCs it is shown.
##
##   godot --headless --path game res://tests/oran_net_client.tscn -- \
##       --name=A --port=43421 --at=0,0 --run-s=20 [--map=oran_park] [--bench]
##
## Options: --host --port --name --run-s --map (chosen as the picker, expected
## otherwise) --at=x,z (circle centre, snapped to the nearest road of the
## bundle; the height comes from its lane) --radius --speed --send-hz
## --min-vehicles=N --min-peds=N (expectations) --bench (no expectations).
## One RESULT line; exit code 0 = every expectation held.

const P := preload("res://net/net_protocol.gd")


class Source:
	extends NetSnapshotSource
	var client: NetClient
	var centre := Vector3.ZERO
	var radius := 60.0
	var speed := 12.0
	var pos := Vector3.ZERO

	func capture(out: NetBikeSnapshot, _origin: Vector3) -> bool:
		var a := speed / radius * client.server_time_ms() * 0.001
		pos = centre + Vector3(cos(a), 0.0, sin(a)) * radius
		var v := Vector3(-sin(a), 0.0, cos(a)) * speed
		out.set_global(pos.x, pos.y + 0.6, pos.z)
		out.rot = Quaternion(Vector3.UP, atan2(-v.x, -v.z))
		out.lin_vel = v
		out.ang_vel = Vector3(0.0, -speed / radius, 0.0)
		out.steer = 0.05
		out.fork = 0.35
		out.shock = 0.35
		out.spin_front = speed / 0.34
		out.spin_rear = speed / 0.34
		out.throttle = 0.4
		out.motor_rpm = speed * 200.0
		out.flags = P.BF_FRONT_GROUNDED | P.BF_REAR_GROUNDED
		out.has_ik = false
		return true


var client := NetClient.new()
var view := NetWorldView.new()
var src := Source.new()
var args: Dictionary = {}
var me := "A"
var run_s := 20.0
var want_map := "oran_park"
var failures: PackedStringArray = []

var _t := 0.0
var _online_at := -1.0
var _map_at := -1.0
var _first_npc_at := -1.0
var _done := false
var _selected := false
var _ids: Dictionary = {}              ## every NPC id ever shown
var _ids_outside := 0                  ## ids whose home chunk is outside the 3 x 3 bubble (police roam: allowed types only)
var _max_vehicles := 0
var _max_peds := 0
var _max_police := 0
var _near_vehicles := 0
var _near_peds := 0
var _y_err_max := 0.0
var _moving := 0
var _radar := 0
var _bikes_seen := 0
var _wire := PackedInt64Array([0, 0])
var _wire_t0 := 0.0
var _sample_t := 0.0
var _visited: Dictionary = {}          ## chunks my bike has been in


func _ready() -> void:
	args = ServerConfig.parse_args(OS.get_cmdline_user_args())
	me = str(args.get("name", "A"))
	run_s = float(args.get("run_s", 20.0))
	want_map = str(args.get("map", want_map))
	Engine.max_fps = 60
	var at := str(args.get("at", "0,0")).split(",")
	src.centre = Vector3(float(at[0]), 0.0, float(at[1]) if at.size() > 1 else 0.0)
	src.radius = float(args.get("radius", 60.0))
	src.speed = float(args.get("speed", 12.0))
	# Height and a street to circle on, from the same bundle the server runs.
	var p := SimMapData.bundle_path(want_map)
	if not p.is_empty():
		var data := SimMapData.load_bundle(p)
		if data != null and data.graph.nearest_edge_fast(src.centre, RoadGraph.MASK_ROAD, 600.0, true):
			src.centre = data.graph.sample(data.graph.near_edge, data.graph.near_s)
	src.client = client
	client.player_name = me
	client.auto_wire_game = false
	client.send_hz = int(args.get("send_hz", 60))
	client.bike_id = "oran_bike_%s" % me
	client.source = src
	add_child(client)
	add_child(view)
	view.set_client(client)
	client.connected.connect(func(w: Dictionary) -> void:
		_online_at = _t
		if client.server_map_id == want_map:
			_map_at = _t
		_log("connected", {"id": w.player_id, "map": client.server_map_id, "maps": ",".join(client.server_maps), "picker": client.am_picker()}))
	client.map_changed.connect(func(state: int, map_id: String, _picker: int) -> void:
		if state == P.MAP_LOADED and map_id == want_map and _map_at < 0.0:
			_map_at = _t
		_log("map_changed", {"state": state, "map": map_id}))
	client.rejected.connect(func(reason: int, text: String) -> void:
		failures.append("rejected %d %s" % [reason, text]))
	client.connection_failed.connect(func(text: String) -> void:
		failures.append("connection failed: " + text))
	client.radar.connect(func(ids: PackedInt32Array, _b: PackedVector3Array, _i: PackedInt32Array) -> void:
		_radar = maxi(_radar, ids.size()))
	client.npc_snapshot.connect(_on_npc)
	var err := client.connect_to(str(args.get("host", "127.0.0.1")), int(args.get("port", P.DEFAULT_PORT)))
	if err != OK:
		failures.append("connect: " + client.last_error)


func _log(evt: String, fields: Dictionary = {}) -> void:
	var f := {"name": me}
	f.merge(fields)
	ServerLog.info("client_" + evt, f)


func _on_npc(s: NetNpcState) -> void:
	if NpcWorld.is_idle_slot(s.type, s.state):
		return
	if _first_npc_at < 0.0:
		_first_npc_at = _t
	if _ids.has(s.id):
		return
	_ids[s.id] = s.type


func _process(delta: float) -> void:
	_t += delta
	if _done:
		return
	if client.is_online():
		if client.am_picker() and not _selected:
			_selected = true
			if not client.server_maps.has(want_map):
				failures.append("server does not offer %s (%s)" % [want_map, ",".join(client.server_maps)])
			client.send_map_select(want_map)
		_sample_t -= delta
		if _sample_t <= 0.0:
			_sample_t = 0.5
			_sample()
		if _wire_t0 == 0.0 and _t - _online_at > 4.0:
			client.pop_wire_bytes()
			_wire_t0 = _t
	if _t >= run_s:
		_done = true
		_finish()


func _sample() -> void:
	_visited[P.chunk_index_of(src.pos.x, src.pos.z)] = true
	var v := 0
	var peds := 0
	var police := 0
	var nv := 0
	var np := 0
	var moving := 0
	for id: int in view.npcs:
		var n: NpcProxy = view.npcs[id]
		if not n.visible:
			continue
		var d := Vector2(n.global_position.x - src.pos.x, n.global_position.z - src.pos.z).length()
		if n.npc_type <= P.NPC_BUS:
			v += 1
			if d < 700.0:
				nv += 1
			if absf(n.speed) > 1.0:
				moving += 1
		elif n.npc_type == P.NPC_PEDESTRIAN:
			peds += 1
			if d < 350.0:
				np += 1
		else:
			police += 1
		# Lanes carry terrain heights (42-170 m): an NPC at y = 0 would mean a flat graph.
		_y_err_max = maxf(_y_err_max, absf(n.global_position.y - src.centre.y)) if d < 150.0 else _y_err_max
	_max_vehicles = maxi(_max_vehicles, v)
	_max_peds = maxi(_max_peds, peds)
	_max_police = maxi(_max_police, police)
	_near_vehicles = maxi(_near_vehicles, nv)
	_near_peds = maxi(_near_peds, np)
	_moving = maxi(_moving, moving)
	_bikes_seen = maxi(_bikes_seen, view.bikes.size())


func _finish() -> void:
	var w := client.pop_wire_bytes()
	# Chunk-seeded slots (traffic, pedestrians) belong to a chunk of my 3 x 3
	# bubble; roaming police ids come from wherever the unit was dispatched.
	for id: int in _ids:
		if int(_ids[id]) > P.NPC_PEDESTRIAN:
			continue
		@warning_ignore("integer_division")
		var home := (id - P.ID_NPC_FIRST) / P.NPC_SLOTS_PER_CHUNK
		var mine := false
		for c: int in _visited:
			if InterestManager.chunk_distance(home, c) <= 1:
				mine = true
				break
		if not mine:
			_ids_outside += 1
	var span := maxf(_t - _wire_t0, 0.001) if _wire_t0 > 0.0 else 1.0
	if not args.has("bench"):
		if _online_at < 0.0:
			failures.append("never online")
		if _map_at < 0.0:
			failures.append("map %s never loaded (server map '%s')" % [want_map, client.server_map_id])
		if _near_vehicles < int(args.get("min_vehicles", 3)):
			failures.append("only %d vehicles within 700 m" % _near_vehicles)
		if _near_peds < int(args.get("min_peds", 1)):
			failures.append("only %d pedestrians within 350 m" % _near_peds)
		if _ids_outside > 0:
			failures.append("%d chunk NPCs from outside my 3 x 3 bubble" % _ids_outside)
		if _moving < 1:
			failures.append("no vehicle is moving")
		if _y_err_max > 25.0:
			failures.append("NPC heights are %.0f m off the street" % _y_err_max)
		if src.centre.y < 20.0:
			failures.append("street height %.1f: bundle has no terrain heights" % src.centre.y)
	var ids := PackedStringArray()
	var keys := _ids.keys()
	keys.sort()
	for id: int in keys:
		if int(_ids[id]) <= P.NPC_PEDESTRIAN:
			ids.append(str(id))
	ServerLog.info("RESULT", {"name": me, "ok": failures.is_empty(), "map": client.server_map_id,
		"chunk": P.chunk_index_of(src.centre.x, src.centre.z), "centre": "%.0f,%.0f,%.0f" % [src.centre.x, src.centre.y, src.centre.z],
		"join_to_map_s": snappedf(_map_at - _online_at, 0.01) if _map_at >= 0.0 else -1.0,
		"first_npc_s": snappedf(_first_npc_at - _online_at, 0.01) if _first_npc_at >= 0.0 else -1.0,
		"npc_ids": _ids.size(), "vehicles": _max_vehicles, "peds": _max_peds, "police": _max_police,
		"vehicles_700m": _near_vehicles, "peds_350m": _near_peds, "moving": _moving, "outside_bubble": _ids_outside,
		"y_err_max": snappedf(_y_err_max, 0.1), "radar": _radar, "bikes": _bikes_seen,
		"wire_in_bps": int(w[1] / span), "wire_out_bps": int(w[0] / span),
		"failures": "; ".join(failures), "ids": ",".join(ids)})
	client.disconnect_from("done")
	get_tree().quit(0 if failures.is_empty() else 1)

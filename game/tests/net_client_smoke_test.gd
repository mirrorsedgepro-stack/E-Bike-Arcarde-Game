extends SceneTree
## Client-side smoke test without a server: LanBrowser UI + discovery list,
## NetWorldView spawning proxies from snapshots, RiderRig attachment and trick
## playback, VfxDirector hand-off, telemetry surface of RemoteBikeProxy.
## Other teams' classes (RiderRig, VfxDirector) are used as they exist today;
## their absence is reported as a note, not a failure.
##   godot --headless --path game -s res://tests/net_client_smoke_test.gd

const P := preload("res://net/net_protocol.gd")

var t := NetTestUtil.new()
var _frames := 0
var _client: NetClient
var _view: NetWorldView
var _browser: LanBrowser
var _proxy: RemoteBikeProxy
var _stage := 0


func _initialize() -> void:
	t.begin("LanBrowser.parse_address")
	t.eq(LanBrowser.parse_address("192.168.1.20"), ["192.168.1.20", P.DEFAULT_PORT], "bare address")
	t.eq(LanBrowser.parse_address(" 10.0.0.5:5000 "), ["10.0.0.5", 5000], "address:port")
	t.eq(LanBrowser.parse_address("localhost"), ["127.0.0.1", P.DEFAULT_PORT], "localhost")
	for bad: String in ["", "example.com", "1.2.3", "1.2.3.4:", "1.2.3.4:99999", "1.2.3.4:abc", "::1", "1.2.3.4:5:6"]:
		t.eq(LanBrowser.parse_address(bad), [], "'%s' is refused" % bad)

	_client = NetClient.new()
	_client.auto_wire_game = false
	root.add_child(_client)
	_view = NetWorldView.new()
	root.add_child(_view)
	_view.set_client(_client)
	var cam := Camera3D.new()
	root.add_child(cam)
	cam.make_current()
	_browser = LanBrowser.new()
	_browser.discovery_port = 47000 + randi() % 900
	_browser.client = _client
	root.add_child(_browser)


func _snap(x: float, trick: StringName, phase: int, seq: int, time_ms: int) -> NetBikeSnapshot:
	var s := NetBikeSnapshot.new()
	s.set_global(x, 1.0, 20.0)
	s.rot = Quaternion(Vector3.UP, 0.3)
	s.lin_vel = Vector3(10, 0, 0)
	s.flags = (P.BF_REAR_GROUNDED | P.BF_FRONT_GROUNDED) if phase == 0 else P.BF_AIRBORNE     # tricks happen in the air
	s.fork = 0.4
	s.shock = 0.5
	s.spin_rear = 30.0
	s.spin_front = 30.0
	s.wheel_torque = 120.0
	s.trick_id = P.trick_to_id(trick)
	s.trick_phase = phase
	s.extension = 0.8 if phase > 0 else 0.0
	s.seq = seq
	s.time_ms = time_ms
	return s


func _process(delta: float) -> bool:
	_frames += 1
	var now := int(_client.server_time_ms())
	match _stage:
		0:
			if _frames < 3:
				return false
			t.begin("LanBrowser builds its UI and lists a beacon")
			var lists := _browser.find_children("*", "ItemList", true, false)
			t.eq(lists.size(), 1, "one server list")
			t.check(_browser.find_children("*", "LineEdit", true, false).size() >= 1, "direct-connect field exists")
			var beacon := LanDiscovery.encode(LanDiscovery.KIND_BEACON, 42421, 3, 8, 2, 13.5 * 3600.0, 0, P.game_version(), "Shed LAN")
			_browser.listener.handle_datagram(beacon, "192.168.1.50", 50000, Time.get_ticks_msec())
			_browser.listener.handle_datagram(beacon, "8.8.8.8", 50000, Time.get_ticks_msec())        # not LAN: ignored
			_browser._rebuild()
			var il: ItemList = lists[0]
			t.eq(il.item_count, 1, "exactly the LAN server is listed")
			if il.item_count == 1:
				var text := il.get_item_text(0)
				t.check(text.contains("Shed LAN") and text.contains("3/8") and text.contains("192.168.1.50:42421") and text.contains("13:30"),
						"row shows name, players, address and time: '%s'" % text)
			var got: Array = []
			_browser.connect_requested.connect(func(ip: String, port: int) -> void: got.append([ip, port]))
			_browser._connect_selected()
			t.eq(got, [["192.168.1.50", 42421]], "connect_requested emitted for the selected row")
			t.eq(_client.state, NetClient.State.CONNECTING, "NetClient started connecting")
			_client.disconnect_from("test")
			_browser.visible = false

			t.begin("NetWorldView spawns proxies from snapshots")
			_client.roster[7] = {"id": 7, "name": "Bo", "bike_id": "light_emoto", "spec": {"geo": {"wheelbase": 1.3}}}
			for i: int in 6:
				_client.bike_snapshot.emit(7, _snap(10.0 + i * 0.16, &"", 0, i, now - 100 + i * 16))
			var n := NetNpcState.new()
			n.id = P.ID_NPC_FIRST + 136 * 32
			n.type = P.NPC_POLICE_CAR
			n.flags = P.NF_LIGHTS | P.NF_SIREN
			n.chunk = P.chunk_index_of(30.0, 30.0)
			n.local = Vector3(30.0, 0.5, 30.0)
			n.speed = 12.0
			n.time_ms = now
			_client.npc_snapshot.emit(n)
			_proxy = _view.get_bike(7)
			t.check(_proxy != null, "remote bike proxy exists")
			t.eq(_view.npcs.size(), 1, "NPC proxy exists")
			if _proxy == null:
				_stage = 99
				return false
			t.eq(_proxy.player_name, "Bo", "name from the roster")
			t.check(_proxy.is_in_group(&"remote_bikes") and not _proxy.is_in_group(&"player_bike"), "groups: remote_bikes, never player_bike")
			var police: NpcProxy = _view.npcs.values()[0]
			t.check(police.is_in_group(&"police_units"), "police proxy joins police_units")
			t.eq(police.npc_type, P.NPC_POLICE_CAR, "NPC type")
			_stage = 1
		1:
			# feed a live stream for a while: riding, then a trick
			var k := _frames
			var trick: StringName = &"superman" if k > 30 else &""
			_client.bike_snapshot.emit(7, _snap(11.0 + k * 0.16, trick, 2 if k > 30 else 0, 100 + k, now))
			# NetWorldView only runs its loop while online: drive it by hand here.
			_proxy.advance(now, delta)
			_view._drive_riders()
			if k == 30:
				t.begin("RemoteBikeProxy playback + telemetry surface")
				t.check(_proxy.mode == NetInterpBuffer.Mode.INTERPOLATE or _proxy.mode == NetInterpBuffer.Mode.EXTRAPOLATE, "playing back (mode %d)" % _proxy.mode)
				var tel := _proxy.get_telemetry()
				t.check(tel.has(&"speed") and tel.has(&"rear_grounded") and tel.has(&"front_susp_travel_norm") and tel.has(&"wheel_torque"), "telemetry keys the VFX/audio layers read")
				t.near(float(tel.get("speed", 0.0)), 10.0, 0.3, "speed")
				t.near(_proxy.get_speed(), 10.0, 0.3, "get_speed()")
				t.check(_proxy.get_wheel_radius(1) > 0.1, "wheel radius from the spec")
				t.check(_proxy.get_wheel_transform(1).origin.length() < 1.5 and _proxy.get_wheel_transform(1).origin.z > 0.2, "body-local rear wheel transform, like EBikeBody3D")
				t.begin("RiderRig on a remote bike")
				var rig := _proxy.get_node_or_null("RiderRig")
				if rig == null:
					t.note("RiderRig class not available: rider attachment not exercised")
				else:
					t.check(not rig.is_in_group(&"player_rider"), "remote rig is not in player_rider")
					t.check(get_nodes_in_group(&"player_rider").is_empty(), "no remote rig claims the local-player group")
			if k == 60:
				var rig2 := _proxy.get_node_or_null("RiderRig")
				t.eq(_proxy.trick, &"superman", "trick id replicated")
				t.eq(_proxy.get_trick_state().get("trick"), &"superman", "get_trick_state()")
				if rig2 != null and rig2.has_method(&"get_trick_state"):
					var st: Dictionary = rig2.call(&"get_trick_state")
					t.note("remote rig adopted the trick: %s (rig state: trick=%s phase=%s)" % [st.get("trick") == &"superman", st.get("trick"), st.get("phase")])
				t.begin("VfxDirector hand-off (forced on in headless)")
				if ResourceLoader.exists(NetWorldView.VFX_SCRIPT):
					_view._vfx_script = load(NetWorldView.VFX_SCRIPT)
					_view._assign_vfx()
					t.eq(_view._vfx.size(), _view.max_vfx_directors, "pool of %d directors" % _view.max_vfx_directors)
					if not _view._vfx.is_empty():
						t.eq(_view._vfx[0].call(&"get_target"), _proxy, "nearest remote bike is the first director's target")
						t.check(int(_view._vfx[0].get(&"particle_cap")) <= 1500, "remote director capped at 1500 particles")
				else:
					t.note("VfxDirector not available")
				_stage = 2
		2:
			if _frames == 75:
				t.begin("entities_left removes proxies")
				_client.entities_left.emit(PackedInt32Array([7, P.ID_NPC_FIRST + 136 * 32]))
			if _frames > 78:
				t.check(_view.get_bike(7) == null and _view.npcs.is_empty(), "proxies removed")
				_stage = 99
		99:
			t.finish(self, "net_client_smoke_test")
			return true
	return false

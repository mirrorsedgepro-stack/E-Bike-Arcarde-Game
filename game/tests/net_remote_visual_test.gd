extends Node3D
## Remote players as the others see them: eight RemoteBikeProxy nodes fed with
## snapshots through a NetWorldView (no server, no sockets).
##
##   godot --headless --path game --fixed-fps 120 res://tests/net_remote_visual_test.tscn
##       pass / fail: the roster bike is drawn (not the boxes), paint and parts
##       from the loadout's look block, rider mounts, name tags and their
##       setting, the replicated ragdoll (crash, bail without a crash, re-seat,
##       none far from the camera or without ground), the box fallback.
##   game/tests/net_remote_visual_shots.sh [out dir]
##       rendered: screenshots and frame times of 8 riders (real bikes vs.
##       boxes vs. an empty scene): `-- --shots=DIR --bench`.

const P := preload("res://net/net_protocol.gd")
const DT := 1.0 / 120.0
const RIDERS := 8


class FakeClient:
	extends NetClient
	var now := 100000.0

	func is_online() -> bool:
		return true

	func server_time_ms() -> float:
		return now

	func _process(_delta: float) -> void:
		pass

	func _physics_process(_delta: float) -> void:
		pass


var t := NetTestUtil.new()
var _client: FakeClient
var _view: NetWorldView
var _camera: Camera3D
var _catalog: GarageCatalog
var _ids: Array[StringName] = []
var _snap := NetBikeSnapshot.new()
var _seq := 0
var _sent_ms := 0.0
var _flags: Dictionary = {}            ## rider id -> extra BF_* flags
var _trick: Dictionary = {}            ## rider id -> trick name (shown in the air)
var _far: Dictionary = {}              ## rider id -> true: parked 300 m away
var _moving := true
var _shots := ""
var _bench := false


func _ready() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--shots="):
			_shots = arg.substr(8)
		elif arg == "--bench":
			_bench = true
	RemoteBikeProxy.real_visuals_headless = true
	_build_world()
	_catalog = GarageCatalog.load_default()
	for id: StringName in _catalog.bike_order:
		if not GarageCatalog.is_optional_bike(id):
			_ids.append(id)
	_client = FakeClient.new()
	_client.auto_wire_game = false
	add_child(_client)
	_view = NetWorldView.new()
	add_child(_view)
	_view.set_client(_client)
	await _run()


func _build_world() -> void:
	var ground := StaticBody3D.new()
	ground.collision_layer = 1
	var shape := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = Vector3(400.0, 1.0, 400.0)
	shape.shape = box
	ground.add_child(shape)
	ground.position = Vector3(0.0, -0.5, 0.0)
	add_child(ground)
	var floor_mesh := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(400.0, 400.0)
	floor_mesh.mesh = plane
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.36, 0.38, 0.36)
	mat.roughness = 0.95
	floor_mesh.material_override = mat
	add_child(floor_mesh)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-48.0, 35.0, 0.0)
	sun.shadow_enabled = true
	add_child(sun)
	var env := WorldEnvironment.new()
	env.environment = Environment.new()
	env.environment.background_mode = Environment.BG_COLOR
	env.environment.background_color = Color(0.55, 0.68, 0.82)
	env.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.environment.ambient_light_color = Color(0.6, 0.65, 0.7)
	env.environment.ambient_light_energy = 0.6
	add_child(env)
	_camera = Camera3D.new()
	_camera.fov = 55.0
	add_child(_camera)
	_camera.position = Vector3(0.0, 2.2, 9.0)
	_camera.make_current()


# Roster entry + loadout of rider `id` (1..8): a different roster bike each,
# two of them with a wrap, bars and pegs.
func _add_rider(id: int) -> void:
	var bike_id := _ids[(id - 1) % _ids.size()]
	var spec := _catalog.build_spec(bike_id)
	var cosmetics := _catalog.cosmetics_for(bike_id, {})
	var flags := {}
	var loadout := {}
	if id == 2:
		cosmetics = {"frame": Color(0.9, 0.1, 0.6), "accent": Color(0.1, 0.9, 0.8), "pattern": "stripe"}
		flags = {&"stunt_pegs": true, &"scrape_bar": true}
		loadout = {&"bars": &"bars_stunt"}
	spec[RemoteBikeProxy.LOOK_KEY] = RemoteBikeProxy.look_from(cosmetics, flags, loadout,
			int(_catalog.bike(bike_id).get("preset", 1)))
	# Through the wire format, as a peer's spec arrives.
	var wire := NetMessages.spec_from_json(NetMessages.spec_to_json(spec))
	_client.roster[id] = {"id": id, "name": "Rider %d" % id, "bike_id": String(bike_id), "spec": wire,
		"mode": P.MODE_ARCADE if id % 2 == 0 else P.MODE_REALISTIC, "level": 3 * id,
		"title": P.title_to_index(&"scrub_pro") if id == 1 else 0}


# One snapshot per rider: side by side, 2.2 m apart, riding along -Z at 9 m/s
# in a 60 m loop in front of the camera (or parked 300 m away).
func _feed(now: float) -> void:
	_seq += 1
	for id: int in range(1, RIDERS + 1):
		var s := _snap
		var extra := int(_flags.get(id, 0))
		var down := (extra & (P.BF_CRASHED | P.BF_RAGDOLL)) != 0
		var speed := 0.0 if (down or not _moving) else 9.0
		var z := -fposmod(now * 0.001 * 9.0, 30.0) - 2.0 if _moving else -4.0
		var x := (id - 4.5) * 2.2
		if _far.has(id):
			x += 300.0
		var com := float((_client.roster[id].spec.get("geo", {}) as Dictionary).get("com_height", 0.62))
		var air: bool = _trick.has(id)
		s.seq = _seq
		s.time_ms = int(now)
		s.set_global(x, com + (1.6 if air else 0.0), z)
		s.rot = Quaternion(Vector3.BACK, 1.3) if (extra & P.BF_CRASHED) != 0 else Quaternion.IDENTITY
		s.lin_vel = Vector3(0.0, 0.0, -speed)
		s.ang_vel = Vector3.ZERO
		s.steer = 0.03 * sin(now * 0.004 + id)
		s.fork = 0.35
		s.shock = 0.4
		s.spin_front = speed / 0.34
		s.spin_rear = speed / 0.34
		s.throttle = 0.4
		s.flags = (P.BF_AIRBORNE if air else (P.BF_FRONT_GROUNDED | P.BF_REAR_GROUNDED)) | extra
		s.trick_id = P.trick_to_id(_trick.get(id, &""))
		s.trick_phase = 2 if air else 0
		s.extension = 1.0 if air else 0.0
		s.kit = (id % 6) + 1
		s.crash_reason = 1 if (extra & P.BF_CRASHED) != 0 else 0
		_client.bike_snapshot.emit(id, s)


func _frames(n: int) -> void:
	for i: int in n:
		await get_tree().physics_frame
		_client.now += DT * 1000.0
		if _client.now - _sent_ms >= 16.0:
			_sent_ms = _client.now
			_feed(_client.now)


func _rig(id: int) -> RiderRig:
	var p := _view.get_bike(id)
	return p.get_node_or_null(^"RiderRig") as RiderRig if p != null else null


# Colours cross the wire as 8-bit html.
func _close(a: Color, b: Color) -> bool:
	return absf(a.r - b.r) < 0.004 and absf(a.g - b.g) < 0.004 and absf(a.b - b.b) < 0.004


func _mesh_count(node: Node) -> int:
	return node.find_children("*", "MeshInstance3D", true, false).size()


func _run() -> void:
	for id: int in range(1, RIDERS + 1):
		_add_rider(id)
	await _frames(90)

	t.begin("eight remote players are drawn as their roster bikes")
	t.eq(_view.bikes.size(), RIDERS, "proxies")
	var styles := {}
	for id: int in range(1, RIDERS + 1):
		var p := _view.get_bike(id)
		if not t.check(p != null and p.visible, "rider %d is shown" % id):
			break
		var real := p.get_real_visual()
		if not t.check(real != null, "rider %d has a real bike visual" % id):
			break
		t.eq(p.bike_id, String(_ids[(id - 1) % _ids.size()]), "bike id of rider %d" % id)
		t.eq(_mesh_count(p.visual), 0, "no placeholder boxes under rider %d" % id)
		if real is ProceduralBikeVisual:
			var pv := real as ProceduralBikeVisual
			styles[pv.style] = true
			t.eq(pv.style, str((BikeData.VISUALS.get(StringName(p.bike_id), {}) as Dictionary).get("style", "")), "style of %s" % p.bike_id)
			t.eq(pv.get_surface_count(), 1, "one surface (one draw call) for %s" % p.bike_id)
			t.check(pv.get_triangle_count() > 500, "%s has a mesh" % p.bike_id)
	t.check(styles.size() >= 3, "different bike styles on screen: %s" % [styles.keys()])
	t.note("styles %s" % [styles.keys()])

	t.begin("paint, wrap, bars and pegs come from the loadout's look block")
	var p2 := _view.get_bike(2)
	var pv2 := p2.get_real_visual() as ProceduralBikeVisual
	if t.check(pv2 != null, "rider 2 has a procedural bike"):
		t.check(_close(pv2.paint, Color(0.9, 0.1, 0.6)), "paint: %s" % pv2.paint)
		t.check(_close(pv2.accent, Color(0.1, 0.9, 0.8)), "accent: %s" % pv2.accent)
		t.eq(pv2.pattern, "stripe", "pattern")
		t.eq(pv2.bars, "bars_stunt", "bars")
		t.check(pv2.stunt_pegs and pv2.scrape_bar, "pegs and scrape bar")
	var pv1 := _view.get_bike(1).get_real_visual() as ProceduralBikeVisual
	if pv1 != null:
		var want: Color = _catalog.cosmetics_for(_ids[0], {}).frame
		t.check(pv1.paint.is_equal_approx(Color.html(want.to_html(false))), "factory paint of rider 1: %s" % pv1.paint)
		t.check(not pv1.stunt_pegs and pv1.bars == "", "stock parts on rider 1")

	t.begin("a hostile look block is ignored, not drawn")
	var evil := RemoteBikeProxy.new()
	evil.entity_id = 99
	add_child(evil)
	evil.set_loadout("no_such_bike", {"look": {"frame": "javascript:alert(1)", "accent": 7, "pattern": "../../x",
		"bars": "bars_" + "x".repeat(40), "preset": 99, "stunt_pegs": "yes", "scrape_bar": 1}})
	var epv := evil.get_real_visual() as ProceduralBikeVisual
	if t.check(epv != null, "an unknown bike id still gets a bike"):
		t.eq(epv.pattern, "factory", "pattern falls back")
		t.eq(epv.bars, "", "bars fall back")
		t.check(not epv.stunt_pegs and not epv.scrape_bar, "non-bool flags are off")
		t.eq(evil.preset, 3, "preset is clamped")
	evil.set_loadout("x", {"look": "nope"})
	t.check(evil.get_real_visual() != null, "a look that is not a dictionary is ignored")
	evil.queue_free()

	t.begin("the rider sits on the drawn bike's mounts")
	for id: int in range(1, RIDERS + 1):
		var rig := _rig(id)
		if not t.check(rig != null, "rider %d has a rig" % id):
			break
		var real := _view.get_bike(id).get_real_visual()
		t.check(rig.mounts != null and rig.mounts == real.call(&"get_rider_mounts"), "rig %d uses the visual's mounts" % id)
		t.check(rig.is_remote() and not rig.is_in_group(&"player_rider"), "rig %d is a remote rig" % id)
		var hand := rig.get_hand_position(true)
		var grip := rig.get_grip_position(true)
		t.check(hand.distance_to(grip) < 0.12, "rider %d holds the bar (%.3f m off)" % [id, hand.distance_to(grip)])

	t.begin("name tags: name, mode, level, title; hud_name_tags switches them")
	var tag := _view.get_name_tag(1)
	if t.check(tag != null, "rider 1 has a tag"):
		t.eq(tag.text, "Rider 1 [R] Lv 3\n" + P.title_text(P.title_to_index(&"scrub_pro")).to_upper(), "tag text")
		t.check(tag.visible, "tag visible near the camera")
		t.eq(_view.get_name_tag(2).text, "Rider 2 [A] Lv 6", "tag without a title")
	var settings := get_node_or_null(^"/root/GameSettings")
	if settings != null and settings.has_method(&"set_value"):
		var before: Variant = settings.call(&"get_value", "hud_name_tags")
		settings.call(&"set_value", "hud_name_tags", false)
		await _frames(20)
		t.check(not tag.visible, "hud_name_tags = false hides the tags")
		settings.call(&"set_value", "hud_name_tags", true)
		await _frames(20)
		t.check(tag.visible, "hud_name_tags = true shows them again")
		settings.call(&"set_value", "hud_name_tags", before)
	else:
		_view._tags_on = false
		_view._fade_tags()
		t.check(not tag.visible, "the setting hides the tags")
		_view._tags_on = true
		_view._fade_tags()
		t.note("no GameSettings autoload: switch tested directly")

	if not _shots.is_empty():
		await _shot("01_eight_riders")
		_camera.position = Vector3(-6.5, 1.3, -2.0)
		_camera.look_at(Vector3(-5.0, 0.9, -4.0))
		_moving = false
		await _frames(120)
		await _shot("02_near")
		_moving = true
		_camera.position = Vector3(0.0, 2.2, 9.0)
		_camera.rotation = Vector3.ZERO

	t.begin("an air trick is shown by the remote rider")
	_trick[3] = &"superman"
	await _frames(70)
	var rig3 := _rig(3)
	t.eq(rig3.get_trick_state().get(&"trick", &""), &"superman", "trick")
	t.check(float(rig3.get_trick_state().get(&"extension", 0.0)) > 0.5, "limbs extended")
	if not _shots.is_empty():
		await _shot("03_trick")
	_trick.erase(3)
	await _frames(90)

	t.begin("a bail without a bike crash is replicated (BF_RAGDOLL)")
	_moving = false
	await _frames(60)
	_flags[4] = P.BF_RAGDOLL
	await _frames(40)
	var rig4 := _rig(4)
	t.check(rig4.is_ragdolled(), "rider 4 is a ragdoll")
	t.check(not _rig(5).is_ragdolled(), "rider 5 is not")
	await _frames(360)
	t.check(rig4.is_ragdolled(), "still down after 3 s: the owner decides when it ends")
	var pelvis := rig4.get_bone_position(RiderRig.B.PELVIS)
	t.check(pelvis.y < 0.6 and pelvis.y > -0.2, "the body lies on the ground (pelvis y %.2f)" % pelvis.y)
	_flags.erase(4)
	await _frames(30)
	t.check(not rig4.is_ragdolled(), "back on the bike when the flag clears")

	t.begin("a bike crash throws the remote rider")
	_flags[5] = P.BF_CRASHED | P.BF_RAGDOLL
	await _frames(60)
	var rig5 := _rig(5)
	t.check(rig5.is_ragdolled(), "rider 5 is a ragdoll")
	if not _shots.is_empty():
		_camera.position = Vector3(3.0, 1.6, 1.5)
		_camera.look_at(Vector3(1.1, 0.4, -4.0))
		await _frames(60)
		await _shot("04_crash")
		_camera.position = Vector3(0.0, 2.2, 9.0)
		_camera.rotation = Vector3.ZERO
	_flags[5] = P.BF_CRASHED            # the owner's rider is up, the bike still down
	await _frames(30)
	t.check(rig5.is_ragdolled(), "down while the bike is down")
	_flags.erase(5)
	await _frames(30)
	t.check(not rig5.is_ragdolled(), "re-seated after the reset")

	t.begin("no ragdoll far from the camera")
	_far[6] = true
	await _frames(150)
	_flags[6] = P.BF_CRASHED | P.BF_RAGDOLL
	await _frames(90)
	t.check(_view.get_bike(6).view_distance > _view.ragdoll_distance, "rider 6 is %.0f m away" % _view.get_bike(6).view_distance)
	t.check(not _rig(6).is_ragdolled(), "rider 6 stays on the bike")
	var real6 := _view.get_bike(6).get_real_visual()
	t.check(real6 != null and not real6.is_processing(), "its bike is not posed any more")
	t.check(_view.get_bike(1).get_real_visual().is_processing(), "a near bike is")
	_flags.erase(6)
	_far.erase(6)
	await _frames(150)

	t.begin("a loadout change swaps the bike")
	var other := _ids[(_ids.size() - 1) if _ids.size() > RIDERS else 0]
	var spec := _catalog.build_spec(other)
	spec[RemoteBikeProxy.LOOK_KEY] = RemoteBikeProxy.look_from({"frame": Color(1, 1, 0), "pattern": "camo"}, {}, {}, 1)
	_client.roster[7]["bike_id"] = String(other)
	_client.player_loadout.emit(7, String(other), NetMessages.spec_from_json(NetMessages.spec_to_json(spec)))
	await _frames(40)
	var pv7 := _view.get_bike(7).get_real_visual() as ProceduralBikeVisual
	t.eq(_view.get_bike(7).bike_id, String(other), "bike id")
	if pv7 != null:
		t.check(pv7.paint.is_equal_approx(Color(1, 1, 0)) and pv7.pattern == "camo", "new paint")
	t.check(_rig(7).mounts == _view.get_bike(7).get_real_visual().call(&"get_rider_mounts"), "the rig follows")

	t.begin("the spec with its look block fits the wire")
	var worst := 0
	for id: int in range(1, RIDERS + 1):
		worst = maxi(worst, NetMessages.spec_to_json(_client.roster[id].spec).to_utf8_buffer().size())
	t.check(worst > 0 and worst <= P.MAX_SPEC_BYTES, "largest spec %d bytes of %d" % [worst, P.MAX_SPEC_BYTES])
	t.note("largest spec %d of %d bytes" % [worst, P.MAX_SPEC_BYTES])

	t.begin("box fallback when real visuals are off")
	RemoteBikeProxy.real_visuals = false
	var plain := RemoteBikeProxy.new()
	plain.entity_id = 98
	add_child(plain)
	t.check(plain.get_real_visual() == null, "no real visual")
	t.check(_mesh_count(plain.visual) > 5, "placeholder boxes are built")
	plain.queue_free()
	RemoteBikeProxy.real_visuals = true

	if _bench:
		await _bench_run()
	t.end()
	print("NET REMOTE VISUAL: %d passed, %d failed" % [t.passed, t.failed])
	get_tree().quit(1 if t.failed > 0 else 0)


func _shot(shot_name: String) -> void:
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	DirAccess.make_dir_recursive_absolute(_shots)
	var path := _shots.path_join(shot_name + ".png")
	img.save_png(path)
	print("saved ", path)


# Frame time of the same scene with real bikes, with boxes and with nobody.
func _bench_run() -> void:
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	Engine.max_fps = 0
	_moving = true
	_camera.position = Vector3(0.0, 2.2, 9.0)
	_camera.rotation = Vector3.ZERO
	var results := {}
	for mode: String in ["real", "boxes", "empty"]:
		RemoteBikeProxy.real_visuals = mode == "real"
		_view.clear()
		for i: int in 5:
			await get_tree().process_frame
		if mode != "empty":
			await _frames(240)
		else:
			for i: int in 240:
				await get_tree().process_frame
		var times := PackedFloat32Array()
		var draws := 0
		var prims := 0
		var last := Time.get_ticks_usec()
		for i: int in 1200:
			if mode == "empty":
				await get_tree().process_frame
			else:
				await get_tree().process_frame
				_client.now += (Time.get_ticks_usec() - last) * 0.001
				if _client.now - _sent_ms >= 16.0:
					_sent_ms = _client.now
					_feed(_client.now)
			var now := Time.get_ticks_usec()
			times.append((now - last) * 0.001)
			last = now
			draws = int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME))
			prims = int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME))
		times.sort()
		var sum := 0.0
		for v: float in times:
			sum += v
		results[mode] = {"avg": sum / times.size(), "p95": times[int(times.size() * 0.95)], "p99": times[int(times.size() * 0.99)],
			"draws": draws, "prims": prims}
		print("BENCH %-5s avg %.3f ms  p95 %.3f  p99 %.3f  draw calls %d  primitives %d" % [mode, results[mode].avg,
				results[mode].p95, results[mode].p99, draws, prims])
	RemoteBikeProxy.real_visuals = true
	print("BENCH 8 riders cost: real %+.3f ms avg over empty, boxes %+.3f ms" % [
			results.real.avg - results.empty.avg, results.boxes.avg - results.empty.avg])

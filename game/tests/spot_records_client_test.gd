extends Node
## Client side of the rail-spot records, no server:
##   godot --headless --path game res://tests/spot_records_client_test.tscn
##
## SpotRecords with a fake grind controller / scorer: candidate results from
## grind_ended, what is ignored, per-mode personal records saved to and
## reloaded from user:// (SaveGame), re-binding when the bike is replaced;
## the online path against a NetClient fed with real SPOT_RECORDS packets
## (what is sent, when a record counts as taken, the send throttle); and the
## RailKingBanner state: who it names, when it shows, the toast.

const P := preload("res://net/net_protocol.gd")
const MAP := "spot_test_map"
const SPOT := &"test_spot_01"          ## 40 m, mid (500, 1, 500)
const LEDGE := &"short_ledge_02"       ## 6 m, mid (700, 1, 503)
const SAVE_PATH := "user://spot_records_client_test.json"

var t := NetTestUtil.new()
var taken: Array = []                  ## [spot, board, value, mode]
var changed := 0


class FakeController:
	extends Node
	signal grind_started(state: Dictionary)
	signal grind_ended(state: Dictionary, reason: StringName)
	var state := {"grinding": false, "speed": 0.0}

	func _init() -> void:
		add_to_group(&"grind_controller")

	func get_grind_state() -> Dictionary:
		return state


class FakeScorer:
	extends Node
	signal grind_scored(spot_id: StringName, distance_m: float, combo_xp: int)

	func _init() -> void:
		add_to_group(&"stunt_scorer")


class FakeClient:
	extends NetClient
	var sent: Array = []               ## [spot, distance_m, xp, duration_s, entry, peak, mode]

	func send_spot_result(spot_id: String, distance_m: float, xp: int, duration_s: float,
			entry_speed: float, peak_speed: float, mode: int = -1) -> void:
		sent.append([spot_id, distance_m, xp, duration_s, entry_speed, peak_speed, mode])

	func go(online: bool) -> void:
		state = State.ONLINE if online else State.OFFLINE
		state_changed.emit(state)

	func feed(flags: int, rows: Array) -> void:
		_on_packet(1, NetMessages.encode_spot_records(flags, rows))


var bike: Node3D
var ctl: FakeController
var scorer: FakeScorer
var handling: HandlingControl
var records: SpotRecords
var banner: RailKingBanner


func _catalog() -> RailCatalog:
	var c := RailCatalog.new()
	c.map_id = MAP
	c.add_spot_from_record(RailCatalog.make_record(&"r1", &"stainless", &"flat", 1,
			PackedVector3Array([Vector3(500, 1, 480), Vector3(500, 1, 520)]), SPOT), Vector2i(-1, -1))
	c.add_spot_from_record(RailCatalog.make_record(&"r2", &"waxed_concrete", &"flat", 2,
			PackedVector3Array([Vector3(700, 1, 500), Vector3(700, 1, 506)]), LEDGE), Vector2i(-1, -1))
	return c


func _new_bike(pos: Vector3) -> void:
	bike = Node3D.new()
	bike.name = "Bike"
	add_child(bike)
	bike.global_position = pos
	ctl = FakeController.new()
	bike.add_child(ctl)


func _new_records() -> void:
	records = SpotRecords.create(MAP)
	records.catalog = _catalog()
	records.set_catalog(records.catalog)
	add_child(records)
	records.record_taken.connect(func(spot: StringName, board: StringName, value: float, mode: int) -> void:
		taken.append([spot, board, value, mode]))
	records.records_changed.connect(func() -> void: changed += 1)
	banner = RailKingBanner.create(records)
	add_child(banner)


# One whole grind through the fake controller's signals.
func _grind(spot: StringName, dist: float, dur: float, reason: StringName = &"end", speed: float = 9.0, frames: int = 2) -> void:
	ctl.state = {"grinding": true, "rail_id": &"r1", "spot_id": spot, "distance_m": 0.0, "speed": speed, "time": 0.0,
		"entry_speed": speed, "rail_length_m": 40.0}
	ctl.grind_started.emit(ctl.state)
	for i: int in frames:
		await get_tree().physics_frame
	var end := {"grinding": false, "rail_id": &"r1", "spot_id": spot, "distance_m": dist, "speed": speed * 0.8, "time": dur,
		"entry_speed": speed, "rail_length_m": 40.0, "material": &"stainless", "kind": &"flat", "stance": &"fifty",
		"roll_error_deg": 2.0, "segments_crossed": 1, "transferred": false}
	ctl.state = end
	ctl.grind_ended.emit(end, reason)


func _ready() -> void:
	await get_tree().process_frame
	get_node(^"/root/SaveGame").call(&"use_path", SAVE_PATH)
	scorer = FakeScorer.new()
	add_child(scorer)
	handling = HandlingControl.new()
	handling.use_save = false
	add_child(handling)
	_new_bike(Vector3(503, 1, 500))
	_new_records()
	await _test_offline()
	await _test_persistence_and_rebind()
	await _test_online()
	await _test_banner()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(SAVE_PATH))
	t.finish(get_tree(), "spot_records_client_test")


func _test_offline() -> void:
	t.begin("offline: a grind on a named spot becomes a personal record, tagged with the mode")
	t.check(records.is_in_group(&"spot_records") and not records.is_online(), "group, offline")
	t.eq(records.get_record(SPOT, 0), {"distance_m": 0.0, "distance_holder": "", "xp": 0, "xp_holder": ""}, "no record yet")
	await _grind(SPOT, 12.34, 1.5)
	t.eq(taken, [[SPOT, SpotRecords.BOARD_DISTANCE, 12.34, 0]], "record_taken(distance)")
	var r := records.get_record(SPOT, 0)
	t.eq([r.distance_m, r.distance_holder, r.xp, r.xp_holder], [12.34, "YOU", 0, ""], "the record, holder YOU")
	t.check(changed >= 1, "records_changed emitted")
	taken.clear()
	await _grind(SPOT, 9.0, 1.2)
	t.eq(taken.size(), 0, "a shorter grind takes nothing")
	await _grind(SPOT, 15.5, 1.8)
	t.eq([taken.size(), records.get_record(SPOT, 0).distance_m], [1, 15.5], "a longer one does")

	t.begin("offline: what is NOT a record attempt")
	taken.clear()
	await _grind(&"", 30.0, 3.0)
	await _grind(SPOT, 0.8, 0.2)
	await _grind(SPOT, 35.0, 3.0, &"reset")
	await _grind(&"Bad Spot!", 35.0, 3.0)
	ctl.grind_started.emit({"spot_id": SPOT, "entry_speed": 9.0, "speed": 9.0})
	handling.set_mode(HandlingMode.ARCADE, false)
	ctl.grind_ended.emit({"spot_id": SPOT, "distance_m": 36.0, "time": 3.0, "speed": 9.0, "entry_speed": 9.0}, &"end")
	t.eq(taken.size(), 0, "unnamed rail, < 1 m, reset, bad id, mode switched mid-grind")
	t.eq(records.get_record(SPOT, 0).distance_m, 15.5, "realistic record untouched")
	t.eq(records.get_record(SPOT, 1).distance_m, 0.0, "nothing in arcade either")
	await _grind(SPOT, 20.0, 2.0, &"fall")
	t.eq(taken, [[SPOT, SpotRecords.BOARD_DISTANCE, 20.0, 1]], "a grind that ends in a fall still counts, in ARCADE now")
	t.eq([records.get_record(SPOT, 0).distance_m, records.get_record(SPOT, 1).distance_m], [15.5, 20.0], "modes kept apart")

	t.begin("offline: combo XP arrives later through StuntScorer.grind_scored")
	taken.clear()
	scorer.grind_scored.emit(SPOT, 20.0, 950)
	t.eq(taken, [[SPOT, SpotRecords.BOARD_XP, 950.0, 1]], "record_taken(xp) in the mode of the grind")
	t.eq([records.get_record(SPOT, 1).xp, records.get_record(SPOT, 1).xp_holder, records.get_record(SPOT, 0).xp], [950, "YOU", 0], "XP board")
	scorer.grind_scored.emit(SPOT, 20.0, 400)
	scorer.grind_scored.emit(&"", 20.0, 99999)
	scorer.grind_scored.emit(SPOT, 20.0, 0)
	t.eq([taken.size(), records.get_personal(SPOT, 1).xp], [1, 950], "lower / unnamed / zero XP change nothing")
	handling.set_mode(HandlingMode.REALISTIC, false)


func _test_persistence_and_rebind() -> void:
	t.begin("offline: personal records are saved to user:// and reloaded by a new SpotRecords")
	var save := get_node(^"/root/SaveGame")
	t.check(FileAccess.file_exists(SAVE_PATH), "save file written")
	var text := FileAccess.get_file_as_string(SAVE_PATH)
	var doc: Variant = JSON.parse_string(text)
	t.check(doc is Dictionary and doc.get("spot_records", {}).get(MAP, {}).has(String(SPOT)), "section spot_records / map / spot")
	var before := [records.get_record(SPOT, 0), records.get_record(SPOT, 1)]
	banner.queue_free()
	records.queue_free()
	await get_tree().process_frame
	save.call(&"load_file")                            # what a restart of the game does
	_new_records()
	t.eq([records.get_record(SPOT, 0), records.get_record(SPOT, 1)], before, "same records after the reload")
	t.eq([before[0].distance_m, before[1].distance_m, before[1].xp], [15.5, 20.0, 950], "values")
	var other := SpotRecords.create("another_map")
	add_child(other)
	t.eq(other.get_record(SPOT, 0).distance_m, 0.0, "records are per map")
	other.queue_free()

	t.begin("the bike is replaced: the new grind controller is picked up within a second")
	taken.clear()
	bike.queue_free()
	await get_tree().process_frame
	t.check(not records.has_player(), "no player while there is no bike")
	_new_bike(Vector3(503, 1, 500))
	await get_tree().create_timer(1.25).timeout
	t.check(records.has_player(), "re-bound to the new controller")
	t.near(records.player_position().x, 503.0, 0.001, "player position from the new bike")
	await _grind(SPOT, 22.0, 2.2)
	t.eq(taken, [[SPOT, SpotRecords.BOARD_DISTANCE, 22.0, 0]], "grinds on the new bike count")


func _test_online() -> void:
	t.begin("online: the server's table replaces the personal view; banner data names the holder")
	var client := FakeClient.new()
	client.player_name = "Me"
	client.name = "FakeNetClient"
	records.bind_net(client)
	client.go(true)
	t.check(records.is_online(), "online")
	t.eq(records.get_record(SPOT, 0).distance_m, 0.0, "online: nothing until the table arrives")
	client.feed(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, [
		{"spot": String(SPOT), "mode": 0, "distance_cm": 1500, "distance_holder": "Bo", "xp": 900, "xp_holder": "Ada"}])
	var r := records.get_record(SPOT, 0)
	t.eq([r.distance_m, r.distance_holder, r.xp, r.xp_holder], [15.0, "Bo", 900, "Ada"], "get_record = the server's row")
	var b := records.banner_state(SPOT, 0)
	t.eq([b.show, b.kind, b.heading, b.holder, b.distance_m, b.xp, b.xp_holder, b.tag, b.title],
			[true, &"king", "KING OF THE RAIL", "Bo", 15.0, 900, "Ada", "[SIM]", "Test Spot 01"], "what the banner shows")
	t.eq(records.banner_state(SPOT, 1).show, false, "no arcade record: nothing to show in arcade")
	t.eq(records.banner_state(SPOT, 1).tag, "[ARCADE]", "arcade tag")
	t.eq(taken.size(), 1, "a table on join takes no record")

	t.begin("online: only results that beat the known record are sent; taken = confirmed by the server")
	taken.clear()
	await _grind(SPOT, 12.0, 1.4)
	t.eq(client.sent.size(), 0, "12 m does not beat 15 m: not sent")
	await _grind(SPOT, 20.0, 2.0, &"end", 11.0)
	if t.eq(client.sent.size(), 1, "20 m is sent"):
		var s: Array = client.sent[0]
		t.eq([s[0], s[1], s[2], s[3], s[6]], [String(SPOT), 20.0, 0, 2.0, 0], "spot, distance, no XP yet, duration, mode")
		t.check(s[5] >= 11.0 and s[5] >= s[1] / s[3] and s[4] == 11.0, "entry and peak speed (peak >= entry, >= average)")
	t.eq(taken.size(), 0, "not taken until the server says so")
	client.feed(0, [{"spot": String(SPOT), "mode": 0, "distance_cm": 2000, "distance_holder": "Me", "xp": 900, "xp_holder": "Ada"}])
	t.eq(taken, [[SPOT, SpotRecords.BOARD_DISTANCE, 20.0, 0]], "record_taken once the server broadcasts it with our name")
	b = records.banner_state(SPOT, 0)
	t.eq([b.show, b.holder, b.xp_holder], [true, "YOU", "Ada"], "still shown: Ada holds the XP record")
	taken.clear()
	scorer.grind_scored.emit(SPOT, 20.0, 1500)
	await get_tree().create_timer(0.75).timeout
	if t.eq(client.sent.size(), 2, "the combo XP goes out as a second result"):
		t.eq([client.sent[1][1], client.sent[1][2]], [20.0, 1500], "with the grind's distance")
	client.feed(0, [{"spot": String(SPOT), "mode": 0, "distance_cm": 2000, "distance_holder": "Me", "xp": 1500, "xp_holder": "Me"}])
	t.eq(taken, [[SPOT, SpotRecords.BOARD_XP, 1500.0, 0]], "record_taken(xp)")
	t.eq(records.banner_state(SPOT, 0).show, false, "both records are ours: no banner")
	taken.clear()
	client.feed(0, [{"spot": String(SPOT), "mode": 0, "distance_cm": 2500, "distance_holder": "Cy", "xp": 1500, "xp_holder": "Me"}])
	t.eq(taken.size(), 0, "somebody else's record is not ours")
	b = records.banner_state(SPOT, 0)
	t.eq([b.show, b.holder, b.distance_m, b.xp_holder], [true, "Cy", 25.0, "YOU"], "the banner names the new king")

	t.begin("online: a name the server made unique is still recognised as ours")
	client.sent.clear()
	taken.clear()
	await get_tree().create_timer(0.7).timeout
	await _grind(SPOT, 30.0, 3.0, &"end", 12.0)
	t.eq(client.sent.size(), 1, "sent")
	client.feed(0, [{"spot": String(SPOT), "mode": 0, "distance_cm": 3000, "distance_holder": "Me (2)", "xp": 1500, "xp_holder": "Me (2)"}])
	t.eq(taken, [[SPOT, SpotRecords.BOARD_DISTANCE, 30.0, 0]], "our value came back under 'Me (2)': taken")
	t.eq(records.banner_state(SPOT, 0).show, false, "and it reads as ours")

	t.begin("online: results are throttled to one per 0.6 s; malformed tables are ignored; offline again")
	client.sent.clear()
	await get_tree().create_timer(0.7).timeout
	records.submit_grind(LEDGE, 4.0, 0.6, 8.0, 9.0, 0)
	records.submit_grind(&"other_spot_03", 5.0, 0.7, 8.0, 9.0, 0)
	records.submit_grind(&"other_spot_04", 6.0, 0.8, 8.0, 9.0, 0)
	records.submit_grind(LEDGE, 5.0, 0.7, 8.0, 9.0, 0)       # the first ledge result is already out: queued as a fourth
	t.eq(client.sent.size(), 1, "one goes out at once")
	await get_tree().create_timer(0.3).timeout
	t.eq(client.sent.size(), 1, "nothing more within 0.6 s")
	await get_tree().create_timer(2.2).timeout
	t.eq(client.sent.size(), 4, "the rest follow, one per interval")
	var bad := NetMessages.encode_spot_records(0, [{"spot": "x", "mode": 0, "distance_cm": 9999, "distance_holder": "Evil", "xp": 0, "xp_holder": ""}])
	bad[0] = 2
	var m0 := client.malformed_in
	client._on_packet(1, bad)
	bad[0] = P.PROTOCOL_VERSION
	bad.resize(bad.size() - 1)
	client._on_packet(1, bad)
	t.eq([client.malformed_in - m0, records.get_record(&"x", 0).distance_m], [2, 0.0], "a protocol-2 packet and a truncated one are dropped")
	client.go(false)
	t.check(not records.is_online(), "offline")
	var r2 := records.get_record(SPOT, 0)
	t.eq([r2.distance_m, r2.distance_holder], [30.0, "YOU"], "offline again: the personal best (tracked while online)")
	records.unbind_net()
	client.free()


func _test_banner() -> void:
	t.begin("banner: hidden with no spot near, YOUR BEST offline, hidden where there is no record")
	taken.clear()
	bike.global_position = Vector3(100, 1, 100)
	banner.debug_hide()
	banner.poll_now()
	t.check(not banner.is_showing(), "far from every spot: hidden")
	bike.global_position = Vector3(503, 1, 470)               # 10 m beyond the rail's end, 30 m from its mid
	banner.poll_now()
	t.check(banner.is_showing(), "near the spot: shown")
	var s := banner.shown_state()
	t.eq([s.get("heading"), s.get("holder"), s.get("distance_m"), s.get("tag"), s.get("title")],
			["YOUR BEST", "YOU", 30.0, "[SIM]", "Test Spot 01"], "offline: the personal best")
	bike.global_position = Vector3(503, 1, 500 - 20 - 46)     # 46 m beyond the end of the rail
	banner.poll_now()
	t.check(not banner.is_showing(), "46 m from the rail: hidden")
	bike.global_position = Vector3(700, 1, 503)
	banner.poll_now()
	t.eq([banner.is_showing(), banner.shown_state().get("title"), banner.shown_state().get("distance_m")], [true, "Short Ledge 02", 5.0],
			"at the ledge: its own best (ridden while online)")
	handling.set_mode(HandlingMode.ARCADE, false)
	banner.poll_now()
	t.check(not banner.is_showing(), "no ARCADE best on the ledge: hidden")
	handling.set_mode(HandlingMode.REALISTIC, false)
	banner.poll_now()
	t.eq(records.nearest_spot(Vector3(700, 1, 503)), LEDGE, "it IS the nearest spot")
	t.eq(records.nearest_spot(Vector3(503, 80, 500)), &"", "not from a flyover 79 m above")

	t.begin("banner: online it names the king, switches with the handling mode, hides when the record is yours")
	var client := FakeClient.new()
	client.player_name = "Me"
	records.bind_net(client)
	client.go(true)
	client.feed(P.SPOT_FULL_BEGIN | P.SPOT_FULL_END, [
		{"spot": String(LEDGE), "mode": 0, "distance_cm": 580, "distance_holder": "Ada", "xp": 0, "xp_holder": ""},
		{"spot": String(LEDGE), "mode": 1, "distance_cm": 420, "distance_holder": "Me", "xp": 0, "xp_holder": ""}])
	banner.poll_now()
	s = banner.shown_state()
	t.eq([banner.is_showing(), s.get("heading"), s.get("holder"), s.get("distance_m"), s.get("xp"), s.get("tag")],
			[true, "KING OF THE RAIL", "Ada", 5.8, 0, "[SIM]"], "client B sees A's record at the spot")
	handling.set_mode(HandlingMode.ARCADE, false)
	banner.poll_now()
	t.check(not banner.is_showing(), "in ARCADE the arcade record is ours: hidden")
	client.feed(0, [{"spot": String(LEDGE), "mode": 1, "distance_cm": 500, "distance_holder": "Zed", "xp": 700, "xp_holder": "Zed"}])
	banner.poll_now()
	s = banner.shown_state()
	t.eq([banner.is_showing(), s.get("holder"), s.get("distance_m"), s.get("xp"), s.get("xp_holder"), s.get("tag")],
			[true, "Zed", 5.0, 700, "", "[ARCADE]"], "taken from us: shown again, with XP, tagged [ARCADE]")
	handling.set_mode(HandlingMode.REALISTIC, false)

	t.begin("banner: NEW RAIL RECORD toast, debug_show for screenshots, layout clear of the other HUDs")
	records.submit_grind(LEDGE, 6.0, 0.8, 8.0, 9.0, 0)
	client.feed(0, [{"spot": String(LEDGE), "mode": 0, "distance_cm": 600, "distance_holder": "Me", "xp": 0, "xp_holder": ""}])
	var toast := banner.shown_toast()
	t.eq([toast.get("heading"), toast.get("title"), toast.get("value"), toast.get("tag")],
			["NEW RAIL RECORD", "Short Ledge 02", "6.0 m", "[SIM]"], "toast")
	t.check(banner.is_showing(), "the toast shows even though the banner itself has nothing to say")
	banner.debug_hide()
	t.check(not banner.is_showing(), "debug_hide")
	banner.debug_show(&"oran_podium_kink_01", "Kai", 42.53, 12400, HandlingMode.ARCADE)
	s = banner.shown_state()
	t.eq([banner.is_showing(), s.get("title"), s.get("holder"), s.get("xp"), s.get("tag"), s.get("heading")],
			[true, "Oran Podium Kink 01", "Kai", 12400, "[ARCADE]", "KING OF THE RAIL"], "debug_show forces the banner")
	bike.global_position = Vector3(100, 1, 100)
	banner.poll_now()
	t.check(banner.is_showing(), "forced: stays whatever the position")
	await get_tree().process_frame
	var panel := banner.get_node(^"Panel") as Control
	var rect := panel.get_global_rect()
	var view := get_viewport().get_visible_rect().size
	t.check(rect.size.is_equal_approx(Vector2(RailKingBanner.WIDTH, RailKingBanner.HEIGHT)), "panel size %s" % rect.size)
	t.check(rect.position.x >= 20.0 and rect.end.x <= view.x * 0.5 - 500.0, "left of the centre column (x %.0f..%.0f of %.0f)" % [rect.position.x, rect.end.x, view.x])
	t.check(rect.position.y >= 520.0 and rect.end.y <= view.y - 250.0, "below the debug text, above the info label (y %.0f..%.0f of %.0f)" % [rect.position.y, rect.end.y, view.y])
	t.check(rect.end.x <= view.x - (ScoreboardHud.WIDTH + ScoreboardHud.RIGHT), "clear of the right-hand column")
	banner.debug_toast(&"oran_podium_kink_01", SpotRecords.BOARD_XP, 12400.0, 0)
	t.eq(banner.shown_toast().get("value"), "12,400 XP", "XP toast")
	banner.debug_hide()
	client.go(false)
	records.unbind_net()
	client.free()

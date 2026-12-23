extends Node
## Headless logic test for the join screens and the scoreboard:
##   godot --headless --path game res://tests/join_ui_test.tscn
##
## JoinFlow (what a client does after WELCOME / MAP_CHANGED), the picker rows,
## ChoiceMenu driven with keyboard and pad events, ScoreboardModel (sorting,
## highlight, truncation), ScoreboardHud (offline row, saved personal best,
## layout signal, redraw only on change), HandlingMode persistence and the
## per-mode venue record keys.

const P := preload("res://net/net_protocol.gd")

var t := NetTestUtil.new()


class FakeScorer:
	extends Node
	signal combo_banked(cash: int, score: int, multiplier: float)
	var handling_mode: StringName = &"realistic"


func _ready() -> void:
	await get_tree().process_frame
	_test_join_flow()
	_test_scoreboard_model()
	await _test_scoreboard_hud()
	await _test_choice_menu()
	_test_modes_and_records()
	t.finish(get_tree(), "join_ui_test")


func _test_join_flow() -> void:
	t.begin("JoinFlow: the next step for every server state")
	var S := JoinFlow.Step
	var have := PackedStringArray(["tokyo", "oran_park"])
	t.eq(JoinFlow.next_step(P.MAP_LOBBY, "", true, "tokyo", have), S.PICK_MAP, "lobby + picker")
	t.eq(JoinFlow.next_step(P.MAP_LOBBY, "", false, "tokyo", have), S.WAIT_PICKER, "lobby, someone else picks")
	t.eq(JoinFlow.next_step(P.MAP_LOADED, "tokyo", false, "tokyo", have), S.PICK_MODE, "same map: straight to the mode")
	t.eq(JoinFlow.next_step(P.MAP_LOADED, "tokyo", true, "tokyo", have), S.PICK_MODE, "the picker after choosing its own map")
	t.eq(JoinFlow.next_step(P.MAP_LOADED, "oran_park", false, "tokyo", have), S.SWITCH_MAP, "other map, installed")
	t.eq(JoinFlow.next_step(P.MAP_LOADED, "alps", false, "tokyo", have), S.MISSING_MAP, "other map, not installed")
	t.eq(JoinFlow.next_step(P.MAP_LOADED, "grid", false, "tokyo", have), S.MISSING_MAP, "the server-only test city is not a client map")
	t.eq(JoinFlow.next_step(P.MAP_LOADED, "", false, "tokyo", have), S.PICK_MODE, "server without a map (demo cars)")
	t.check(JoinFlow.missing_text("alps").contains("alps") and JoinFlow.missing_text("alps").contains("not installed"), "missing-map message names the map")

	t.begin("JoinFlow: picker rows list the server's maps, greyed when not installed")
	var rows := JoinFlow.picker_rows(PackedStringArray(["alps", "tokyo", "oran_park", "grid"]), have, {"tokyo": "Tokyo", "oran_park": "Oran Park"})
	t.eq(rows.size(), 4, "one row per server map, server order")
	t.eq([rows[0].available, rows[0].note, rows[0].title], [false, "not installed", "alps"], "unknown map: greyed with a note")
	t.eq([rows[1].available, rows[1].title, rows[1].note], [true, "Tokyo", ""], "installed map with its title")
	t.eq(rows[3].available, false, "grid greyed on a client")
	t.eq(JoinFlow.default_row(rows, "oran_park", "tokyo"), 2, "default: the map the client is on")
	t.eq(JoinFlow.default_row(rows, "testbed", "tokyo"), 1, "else the server's default")
	t.eq(JoinFlow.default_row(rows, "testbed", "alps"), 1, "else the first installed one")
	t.eq(JoinFlow.default_row(JoinFlow.picker_rows(PackedStringArray(["alps", "grid"]), have), "tokyo", "alps"), -1, "nothing in common")
	var installed := JoinFlow.installed_maps()
	t.check(not installed.has("grid"), "installed_maps never lists the server-only grid")
	for id: String in installed:
		t.check(MapSwitch.is_installed(StringName(id)), "%s is switchable" % id)
	t.check(not MapSwitch.is_installed(&"alps") and not MapSwitch.switch_to(get_tree(), &"alps"), "switching to a missing map is refused")
	t.eq([MapSwitch.take_map(), MapSwitch.take_join().size()], [&"", 0], "and leaves nothing pending")
	MapSwitch.pending_map = &"tokyo"
	MapSwitch.pending_join = {"ip": "192.168.1.20", "port": 42421, "name": "Kai"}
	t.eq([MapSwitch.take_map(), MapSwitch.take_join().get("ip"), MapSwitch.take_map(), MapSwitch.take_join().size()],
			[&"tokyo", "192.168.1.20", &"", 0], "pending map / join are one-shot")
	t.note("installed here: %s" % ", ".join(installed))


func _many(n: int) -> Array:
	var rows: Array = []
	for i: int in n:
		rows.append({"id": i + 1, "name": "P%d" % (i + 1), "mode": i % 2, "best": 1000 * (i + 1)})
	return rows


func _test_scoreboard_model() -> void:
	t.begin("scoreboard: sorted best first, ties by id, local row flagged")
	var m := ScoreboardModel.new()
	m.set_rows([{"id": 3, "name": "Cy", "mode": 0, "best": 500}, {"id": 1, "name": "Ana", "mode": 1, "best": 9000},
		{"id": 2, "name": "Bo", "mode": 0, "best": 500}, {"id": 4, "name": "Di", "mode": 0, "best": 0}], 2)
	var d := m.display_rows()
	t.eq([d[0].name, d[1].name, d[2].name, d[3].name], ["Ana", "Bo", "Cy", "Di"], "order")
	t.eq([d[0].rank, d[0].tag, d[0].best, d[0].local], [1, "A", 9000, false], "first row")
	t.eq([d[1].rank, d[1].tag, d[1].local], [2, "R", true], "local row is flagged, with its mode tag")
	t.eq(m.local_best(), 500, "local best")
	t.eq([ScoreboardModel.format_score(0), ScoreboardModel.format_score(999), ScoreboardModel.format_score(12345), ScoreboardModel.format_score(1234567)],
			["0", "999", "12,345", "1,234,567"], "score formatting")

	t.begin("scoreboard: at most 8 rows; the local player's row is always shown")
	m.set_rows(_many(20), 20)                          # local = best
	d = m.display_rows()
	t.eq([d.size(), d[0].id, d[0].local, d[7].rank], [8, 20, true, 8], "local on top: plain top 8")
	m.set_rows(_many(20), 13)                          # local is 8th (rank 8)
	d = m.display_rows()
	t.eq([d.size(), d[7].id, d[7].rank, d[7].local], [8, 13, 8, true], "local exactly 8th: still the top 8")
	m.set_rows(_many(20), 3)                           # local is 18th
	d = m.display_rows()
	t.eq(d.size(), 8, "still 8 rows")
	t.eq([d[6].rank, d[7].rank, d[7].id, d[7].local], [7, 18, 3, true], "top 7 + the local row with its real rank")
	m.set_rows(_many(32), 1)
	d = m.display_rows()
	t.eq([d.size(), d[7].rank], [8, 32], "32 players: last place still sees itself")
	m.set_rows(_many(5), 99)                           # spectator-like: not on the board
	t.eq(m.display_rows().size(), 5, "not on the board: just the rows")
	m.set_rows([{"id": 1, "name": "X", "mode": 7, "best": -5}], 1)
	t.eq([m.rows[0].mode, m.rows[0].best], [1, 0], "bad values from the wire are clamped")

	t.begin("scoreboard: offline row, session best and personal best")
	var o := ScoreboardModel.new()
	o.personal_best = 4000
	o.set_offline("You", HandlingMode.ARCADE, true)
	var rev := o.revision
	t.check(not o.report_local(0) and o.revision == rev, "a zero combo changes nothing")
	t.check(o.report_local(2500) and o.local_best() == 2500 and o.personal_best == 4000, "session best rises, PB stays")
	rev = o.revision
	t.check(not o.report_local(1200) and o.revision == rev, "a lower combo: no change, no redraw")
	t.check(o.report_local(6000) and o.personal_best == 6000 and o.local_best() == 6000, "a new PB")
	o.set_offline("You", HandlingMode.ARCADE)
	t.eq(o.local_best(), 6000, "re-binding keeps the session best")
	o.set_offline("You", HandlingMode.ARCADE, true)
	t.eq([o.local_best(), o.personal_best], [0, 6000], "a new session resets the best, not the PB")
	o.set_rows(_many(3), 2)
	t.check(o.report_local(99999) and o.local_best() == 2000 and o.personal_best == 99999, "online: the server owns the row, PB still tracked")
	o.set_local_mode(HandlingMode.REALISTIC)
	t.eq(o.display_rows()[1].tag, "R", "mode tag follows the local mode")


func _test_scoreboard_hud() -> void:
	t.begin("ScoreboardHud: fed by the scorer's banked combos, PB saved per map")
	var save := get_node(^"/root/SaveGame")
	(save.get_section(ScoreboardHud.SAVE_SECTION) as Dictionary).clear()
	(save.get_section(ScoreboardHud.SAVE_SECTION) as Dictionary)["tokyo"] = 3000
	var scorer := FakeScorer.new()
	add_child(scorer)
	var hud := ScoreboardHud.new()
	add_child(hud)
	var bottoms: Array = []
	hud.layout_changed.connect(func(b: float) -> void: bottoms.append(b))
	hud.bind_offline(scorer, null, "tokyo")
	await get_tree().process_frame
	t.eq([hud.model.personal_best, hud.model.local_best(), hud.model.online], [3000, 0, false], "PB loaded from the save")
	var solo_bottom := hud.panel_bottom()
	t.check(solo_bottom > ScoreboardHud.TOP + 40.0, "panel has a height (%.0f px)" % (solo_bottom - ScoreboardHud.TOP))
	scorer.combo_banked.emit(25, 2500, 2.0)
	t.eq([hud.model.local_best(), int(save.get_section("scores").get("tokyo", 0))], [2500, 3000], "below the PB: session best only")
	scorer.combo_banked.emit(80, 8000, 4.0)
	t.eq([hud.model.local_best(), int(save.get_section("scores").get("tokyo", 0))], [8000, 8000], "a new PB is written to the save")
	var rev := hud.model.revision
	scorer.combo_banked.emit(10, 1000, 1.0)
	t.eq(hud.model.revision, rev, "a lower combo does not redraw")
	t.eq(int(save.get_section("scores").get("oran_park", 0)), 0, "other maps keep their own PB")

	t.begin("ScoreboardHud: online board, layout signal, back offline")
	var client := NetClient.new()
	client.auto_wire_game = false
	client.my_id = 2
	client.roster = {1: {"id": 1, "name": "Ana", "role": 0, "mode": 1}, 2: {"id": 2, "name": "Kai", "role": 0, "mode": 0}}
	hud.bind_online(client)
	t.eq([hud.model.online, hud.model.rows.size(), hud.model.local_best()], [true, 2, 0], "before the first board: the roster at 0")
	client.scoreboard = [{"id": 1, "name": "Ana", "mode": 1, "best": 9000}, {"id": 2, "name": "Kai", "mode": 0, "best": 100}]
	client.scoreboard_updated.emit(client.scoreboard)
	var d := hud.model.display_rows()
	t.eq([d[0].name, d[0].tag, d[1].local], ["Ana", "A", true], "server rows shown")
	t.eq(hud.panel_bottom(), solo_bottom, "2 rows online are as tall as the solo row + PB line")
	var n := bottoms.size()
	client.scoreboard_updated.emit([{"id": 1, "name": "Ana", "mode": 1, "best": 9500}, {"id": 2, "name": "Kai", "mode": 0, "best": 100}])
	t.eq(bottoms.size(), n, "same row count: no layout change")
	client.scoreboard_updated.emit(_many(20))
	t.check(bottoms.size() == n + 1 and hud.panel_bottom() == bottoms[bottoms.size() - 1], "layout_changed carries the new bottom when the height changes")
	t.check(hud.panel_bottom() <= ScoreboardHud.TOP + 20.0 + 24.0 + 23.0 * 8.0 + 1.0, "20 players: the panel stops at 8 rows (%.0f px)" % (hud.panel_bottom() - ScoreboardHud.TOP))
	t.check(hud.panel_bottom() < 360.0, "bottom at %.0f px: clear of the centre of a 1080p screen" % hud.panel_bottom())
	hud.go_offline()
	t.eq([hud.model.online, hud.model.rows.size(), hud.model.local_best(), hud.model.personal_best], [false, 1, 0, 8000], "offline again: fresh session, PB kept")
	client.scoreboard_updated.emit(_many(4))
	t.eq(hud.model.online, false, "a stale client signal is ignored after go_offline")
	hud.queue_free()
	scorer.queue_free()
	client.free()


func _key(code: Key) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventKey.new()
		e.keycode = code
		e.physical_keycode = code
		e.pressed = pressed
		Input.parse_input_event(e)
		Input.flush_buffered_events()
	await get_tree().process_frame


func _pad(button: JoyButton) -> void:
	for pressed: bool in [true, false]:
		var e := InputEventJoypadButton.new()
		e.button_index = button
		e.pressed = pressed
		Input.parse_input_event(e)
		Input.flush_buffered_events()
	await get_tree().process_frame


func _test_choice_menu() -> void:
	t.begin("map picker: keyboard and pad navigation skip greyed maps; A / Enter choose")
	var layer := CanvasLayer.new()
	add_child(layer)
	var menu := ChoiceMenu.new()
	layer.add_child(menu)
	var picked: Array = []
	var cancels: Array = []
	menu.chosen.connect(func(id: String) -> void: picked.append(id))
	menu.cancelled.connect(func() -> void: cancels.append(1))
	var rows := JoinFlow.picker_rows(PackedStringArray(["tokyo", "alps", "oran_park", "grid"]), PackedStringArray(["tokyo", "oran_park"]),
			{"tokyo": "Tokyo", "oran_park": "Oran Park"})
	menu.open_map_picker("Shed", rows, JoinFlow.default_row(rows, "oran_park", "tokyo"))
	await get_tree().process_frame
	await get_tree().process_frame
	t.check(menu.is_open(), "open")
	t.eq(Array(menu.entry_ids()), ["tokyo", "alps", "oran_park", "grid"], "all server maps listed")
	t.eq([menu.is_entry_enabled("tokyo"), menu.is_entry_enabled("alps"), menu.is_entry_enabled("grid")], [true, false, false], "not-installed maps are greyed")
	t.eq(menu.focused_id(), "oran_park", "starts on the default row")
	await _key(KEY_DOWN)
	t.eq(menu.focused_id(), "tokyo", "down wraps past the greyed grid to tokyo")
	await _pad(JOY_BUTTON_DPAD_DOWN)
	t.eq(menu.focused_id(), "oran_park", "D-pad down skips the greyed alps")
	await _pad(JOY_BUTTON_DPAD_UP)
	t.eq(menu.focused_id(), "tokyo", "D-pad up")
	await _pad(JOY_BUTTON_A)
	t.eq(picked, ["tokyo"], "pad A chooses the focused map")
	t.check(not menu.is_open(), "and closes the picker")
	menu.open_map_picker("Shed", rows, 2)
	await get_tree().process_frame
	await get_tree().process_frame
	await _key(KEY_ENTER)
	t.eq(picked, ["tokyo", "oran_park"], "Enter chooses")
	menu.open_map_picker("Shed", rows, 0)
	await get_tree().process_frame
	await _pad(JOY_BUTTON_B)
	t.eq([cancels.size(), menu.is_open(), picked.size()], [1, false, 2], "pad B leaves without choosing")
	menu.open_map_picker("Shed", JoinFlow.picker_rows(PackedStringArray(["alps"]), PackedStringArray(["tokyo"])), -1)
	await get_tree().process_frame
	await _pad(JOY_BUTTON_A)
	await _key(KEY_ENTER)
	t.eq(picked.size(), 2, "nothing can be chosen when no offered map is installed")
	await _key(KEY_ESCAPE)
	t.eq(cancels.size(), 2, "Esc leaves")

	t.begin("mode picker: Realistic / Arcade with descriptions, saved mode preselected")
	menu.open_mode_picker(HandlingMode.ARCADE)
	await get_tree().process_frame
	await get_tree().process_frame
	t.eq(Array(menu.entry_ids()), ["realistic", "arcade"], "two choices")
	t.eq(menu.focused_id(), "arcade", "the saved mode is preselected")
	for m: int in HandlingMode.COUNT:
		t.check(not HandlingMode.DESCRIPTIONS[m].is_empty() and not HandlingMode.DESCRIPTIONS[m].contains("\n"), "one-line description for %s" % HandlingMode.IDS[m])
	await _pad(JOY_BUTTON_DPAD_UP)
	t.eq(menu.focused_id(), "realistic", "up")
	await _pad(JOY_BUTTON_A)
	t.eq(picked[picked.size() - 1], "realistic", "chosen")
	t.eq(HandlingMode.from_id("arcade"), HandlingMode.ARCADE, "id -> mode")
	layer.queue_free()


func _test_modes_and_records() -> void:
	t.begin("handling mode: saved in the settings section, garbage falls back to Realistic")
	var save := get_node(^"/root/SaveGame")
	(save.get_section(HandlingMode.SAVE_SECTION) as Dictionary).erase(HandlingMode.SAVE_KEY)
	t.eq(HandlingMode.load_saved(save), HandlingMode.REALISTIC, "default")
	HandlingMode.store(save, HandlingMode.ARCADE)
	t.eq([HandlingMode.load_saved(save), save.get_section("settings").get("handling")], [HandlingMode.ARCADE, "arcade"], "stored by id")
	(save.get_section("settings") as Dictionary)["handling"] = "turbo"
	t.eq(HandlingMode.load_saved(save), HandlingMode.REALISTIC, "unknown id")
	(save.get_section("settings") as Dictionary).erase("handling")
	t.eq([HandlingMode.tag(0), HandlingMode.tag(1), HandlingMode.IDS[P.MODE_ARCADE], HandlingMode.COUNT], ["R", "A", P.MODE_NAMES[P.MODE_ARCADE], P.MODE_COUNT],
			"tags, and ids agree with the protocol")
	var real := HandlingMode.assist(HandlingMode.REALISTIC)
	var arcade := HandlingMode.assist(HandlingMode.ARCADE)
	t.eq(real.keys(), arcade.keys(), "both presets set the same knobs")
	t.check(float(arcade.wheelie_assist) > float(real.wheelie_assist) and float(arcade.air_stability) > float(real.air_stability)
			and float(arcade.balance) > float(real.balance), "arcade is the assisted one")

	t.begin("venue records: Realistic keeps the old keys, Arcade gets its own")
	t.eq(VenueTimer.record_key("pump_track", "main", 2, HandlingMode.REALISTIC), "pump_track/main/t2", "realistic = the key saves always had")
	t.eq(VenueTimer.record_key("pump_track", "main", 2, HandlingMode.ARCADE), "pump_track/main/t2/arcade", "arcade board")
	var timer := VenueTimer.new()
	add_child(timer)
	var holder := Node3D.new()
	add_child(holder)
	var venue_info: VenueInfo = Venues.create(&"pump_track").build(holder, Transform3D.IDENTITY)
	if venue_info != null:
		timer.setup(venue_info)
		var times: Dictionary = save.get_section(VenueTimer.SECTION)
		var old_key := VenueTimer.record_key(String(venue_info.id), String(timer.layout.id), timer.tier(), HandlingMode.REALISTIC)
		times[old_key] = {"best_lap": 31.5, "best_sectors": [], "medal": 2, "laps": 4, "trap_kmh": 0.0}     # a pre-mode save entry
		timer.mode_override = HandlingMode.REALISTIC
		t.eq([timer.best_lap(), int(timer.record().get("medal", 0))], [31.5, 2], "an existing entry is read as the Realistic record")
		timer.mode_override = HandlingMode.ARCADE
		t.eq([timer.best_lap(), int(timer.record().get("medal", 0)), timer.record().get("mode")], [0.0, 0, "arcade"], "Arcade starts with an empty record, tagged")
		timer.record()["best_lap"] = 20.0
		timer.mode_override = HandlingMode.REALISTIC
		t.eq(timer.best_lap(), 31.5, "an Arcade lap never replaces the Realistic best")
		times.erase(old_key)
		times.erase(old_key + "/arcade")
	holder.queue_free()
	timer.queue_free()

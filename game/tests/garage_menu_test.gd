extends SceneTree
## Drives GarageMenu with synthetic controller / keyboard events and checks
## the flows end to end (focus navigation, tabs, confirm, buy, fit, sell,
## refusals, close).
##
##   godot --headless --path game -s res://tests/garage_menu_test.gd
##
## With a real display, `-- --shots=/abs/dir` also saves PNGs of the main
## screens for a visual check. Uses a scratch save file.

const SAVE_PATH := "user://test_garage_menu.json"

var _failures: PackedStringArray = []
var _checks := 0
var _save: Node
var _wallet: Node
var _garage: Garage
var _menu: GarageMenu
var _shots_dir := ""
var _closed_count := 0


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_save = root.get_node(^"/root/SaveGame")
	_wallet = root.get_node(^"/root/Wallet")
	_save.use_path(SAVE_PATH)
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--shots="):
			_shots_dir = arg.trim_prefix("--shots=")

	Garage.default_level_gates = false   # cash / fit rules only; the level gates have their own test (progression_test.gd)
	_garage = Garage.new()
	root.add_child(_garage)
	_menu = GarageMenu.new()
	root.add_child(_menu)
	_menu.closed.connect(func() -> void: _closed_count += 1)
	await _frames(2)

	_check(not _menu.is_open(), "menu should start closed")
	_menu.open()
	await _frames(3)
	_check(_menu.is_open(), "open()")
	_check(_menu._rows.size() == _garage.catalog.bike_order.size(), "bikes tab lists %d rows" % _menu._rows.size())
	_check(_focused_row().get("id") == BikeData.STARTER_BIKE, "first row should have focus")
	_check(_menu._cash_label.text == "$500", "cash readout '%s'" % _menu._cash_label.text)
	await _shot("01_bikes")

	# focus navigation: down to the second bike; stats compare against the starter
	await _action(&"ui_down")
	_check(_focused_row().get("id") == &"yakka_1000", "ui_down did not move focus (%s)" % [_focused_row().get("id")])
	var rows := _menu._stats.get_rows()
	_check(rows.size() >= 10 and int(rows[0].good) == 1 and rows[0].delta != "", "bike comparison should show a green power delta")
	_check(_menu._detail_reason.text.contains("Not enough cash"), "unaffordable bike should say why: '%s'" % _menu._detail_reason.text)
	await _shot("02_bike_compare")
	# cannot afford it: A gives the reason, no dialog, no purchase
	await _action(&"ui_accept")
	_check(not _menu._confirm.visible and not _garage.owns_bike(&"yakka_1000"), "bought a bike without the cash")
	_check(_menu._message.text.contains("Not enough cash"), "refusal message '%s'" % _menu._message.text)
	# focus wraps
	await _action(&"ui_up")
	await _action(&"ui_up")
	_check(_focused_row().get("id") == _garage.catalog.bike_order[-1], "focus should wrap to the last row")
	await _shot("03_apex")

	# RB -> battery tab (controller button), stock row first
	await _joy(JOY_BUTTON_RIGHT_SHOULDER)
	_check(_menu._tab == 1, "RB should switch to the first parts tab")
	_check(_focused_row().get("kind") == &"stock", "stock component row should come first")
	await _action(&"ui_down")
	_check(_focused_row().get("id") == &"batt_48v20", "cheapest battery second (%s)" % [_focused_row().get("id")])
	rows = _menu._stats.get_rows()
	var by_label := {}
	for r in rows:
		by_label[r.label] = r
	_check(int(by_label["Battery"].good) == 1 and int(by_label["Weight"].good) == -1, "bigger pack: battery green, weight red")
	await _shot("04_battery_preview")
	# buy it: A opens the dialog, B cancels, A + A buys and fits
	await _action(&"ui_accept")
	_check(_menu._confirm.visible, "confirmation dialog should open")
	await _shot("05_confirm")
	await _joy(JOY_BUTTON_B)
	_check(not _menu._confirm.visible and _menu.is_open(), "B should close the dialog, not the menu")
	_check(not _garage.owns_part(BikeData.STARTER_BIKE, &"batt_48v20") and _wallet.cash == 500, "cancel must not buy")
	_check(_focused_row().get("id") == &"batt_48v20", "focus should return to the row")
	await _action(&"ui_accept")
	await _action(&"ui_right")      # CANCEL
	await _action(&"ui_left")       # back to CONFIRM
	_check(_menu._confirm.visible, "left/right inside the dialog must not switch tabs")
	await _joy(JOY_BUTTON_A)
	_check(not _menu._confirm.visible, "dialog should close after confirming")
	_check(_garage.is_equipped(BikeData.STARTER_BIKE, &"batt_48v20"), "part should be bought and fitted")
	_check(_wallet.cash == 180 and _menu._cash_label.text == "$180", "cash readout after buying: %s" % _menu._cash_label.text)
	await _frames(2)
	_check(_focused_row().get("id") == &"batt_48v20", "focus should stay on the row after the list refresh")
	_check((_focused_row().tag_label as Label).text == "FITTED", "row tag should read FITTED")
	# a locked part explains itself (60 V pack, 52 V controller)
	await _action(&"ui_down")
	await _action(&"ui_down")
	_check(_focused_row().get("id") == &"batt_60v24", "third battery (%s)" % [_focused_row().get("id")])
	_check((_focused_row().tag_label as Label).text.begins_with("LOCKED"), "60 V pack should be locked")
	_check(_menu._detail_reason.text.contains("controller"), "locked reason '%s'" % _menu._detail_reason.text)
	await _shot("06_locked")
	await _action(&"ui_accept")
	_check(not _menu._confirm.visible and _menu._message.text.contains("controller"), "locked part: refusal, no dialog")
	# A on the fitted part removes it; A again refits
	await _action(&"ui_up")
	await _action(&"ui_up")
	await _action(&"ui_accept")
	_check(_garage.get_equipped(BikeData.STARTER_BIKE, &"battery") == &"", "A on a fitted part should remove it")
	await _frames(2)
	await _action(&"ui_accept")
	_check(_garage.is_equipped(BikeData.STARTER_BIKE, &"batt_48v20"), "A on an owned part should fit it")
	await _frames(2)
	# X sells (with confirmation)
	await _joy(JOY_BUTTON_X)
	_check(_menu._confirm.visible, "X should ask before selling")
	await _action(&"ui_accept")
	_check(not _garage.owns_part(BikeData.STARTER_BIKE, &"batt_48v20") and _wallet.cash == 180 + 160, "sell-back")
	await _frames(2)

	# keyboard fallback + wrap-around of tabs; every tab builds
	await _key(KEY_Q)
	_check(_menu._tab == 0, "Q should go back one tab")
	await _key(KEY_Q)
	_check(_menu._tab == PartData.CATEGORIES.size(), "tabs should wrap")
	await _shot("07_wraps")
	for i in PartData.CATEGORIES.size() + 1:
		await _joy(JOY_BUTTON_RIGHT_SHOULDER)
		_check(not _menu._rows.is_empty(), "tab %d is empty" % _menu._tab)
		_check(root.gui_get_focus_owner() == _focused_row().get("button"), "tab %d: nothing focused" % _menu._tab)
	_check(_menu._tab == PartData.CATEGORIES.size(), "full circle of tabs")
	# the hardtail has no shock options: just the stock row
	await _joy(JOY_BUTTON_LEFT_SHOULDER)
	await _joy(JOY_BUTTON_LEFT_SHOULDER)
	await _joy(JOY_BUTTON_LEFT_SHOULDER)
	await _joy(JOY_BUTTON_LEFT_SHOULDER)
	_check(PartData.CATEGORIES[_menu._tab - 1].id == &"suspension", "expected the suspension tab")
	await _shot("08_suspension")

	# buying a bike makes it the active one; parts tabs follow it
	_wallet.deposit(100000, "test")
	await _frames(2)
	_menu.open(GarageMenu.TAB_BIKES)
	await _frames(2)
	# (by id, not by row count: optional model bikes shift the rows when installed)
	for i in _garage.catalog.bike_order.find(&"southerly_20"):
		await _action(&"ui_down")
	_check(_focused_row().get("id") == &"southerly_20", "row 7 (%s)" % [_focused_row().get("id")])
	await _action(&"ui_accept")
	await _action(&"ui_accept")
	_check(_garage.owns_bike(&"southerly_20") and _garage.get_active_bike_id() == &"southerly_20", "buy + activate a bike")
	await _frames(2)
	_check(_menu._bike_label.text.contains("Southerly 20"), "header should name the bike in the stand")
	await _shot("09_bike_bought")
	await _key(KEY_E)
	await _key(KEY_E)
	await _action(&"ui_down")
	await _action(&"ui_down")
	await _action(&"ui_down")
	await _shot("10_controller_t3")
	await _key(KEY_E)
	await _key(KEY_E)
	await _key(KEY_E)
	await _key(KEY_E)
	await _action(&"ui_down")
	await _action(&"ui_down")
	await _action(&"ui_down")
	await _shot("11_tyres_t3")

	# B closes and gives the focus back
	await _joy(JOY_BUTTON_B)
	_check(not _menu.is_open() and _closed_count == 1, "B should close the menu and emit closed once")
	_check(root.gui_get_focus_owner() == null, "focus should be released on close")
	await _action(&"ui_accept")
	_check(not _menu.is_open(), "a closed menu must ignore input")

	_garage.queue_free()
	_menu.queue_free()
	_save.save_file()
	for path: String in [SAVE_PATH, SAVE_PATH + ".tmp"]:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	if _failures.is_empty():
		print("garage_menu_test: PASS (%d checks)" % _checks)
		quit(0)
	else:
		print("garage_menu_test: FAIL (%d of %d checks)" % [_failures.size(), _checks])
		for line in _failures:
			print("  - " + line)
		quit(1)


func _focused_row() -> Dictionary:
	var index: int = _menu._focus_index
	return _menu._rows[index] if index < _menu._rows.size() else {}


func _frames(count: int) -> void:
	for i in count:
		await process_frame


func _send(event: InputEvent) -> void:
	Input.parse_input_event(event)
	await _frames(2)


func _action(action: StringName) -> void:
	var press := InputEventAction.new()
	press.action = action
	press.pressed = true
	await _send(press)
	var release := InputEventAction.new()
	release.action = action
	release.pressed = false
	await _send(release)


func _joy(button: JoyButton) -> void:
	for pressed: bool in [true, false]:
		var event := InputEventJoypadButton.new()
		event.button_index = button
		event.pressed = pressed
		await _send(event)


func _key(key: Key) -> void:
	for pressed: bool in [true, false]:
		var event := InputEventKey.new()
		event.keycode = key
		event.physical_keycode = key
		event.pressed = pressed
		await _send(event)


func _shot(shot_name: String) -> void:
	if _shots_dir == "" or DisplayServer.get_name() == "headless":
		return
	await _frames(3)
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	image.save_png(_shots_dir.path_join(shot_name + ".png"))


func _check(ok: bool, what: String) -> void:
	_checks += 1
	if OS.get_cmdline_user_args().has("--verbose-checks"):
		print("%s %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		_failures.append(what)

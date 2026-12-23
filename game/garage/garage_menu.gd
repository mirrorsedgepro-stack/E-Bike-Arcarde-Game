class_name GarageMenu
extends CanvasLayer
## Garage / shop screen, built in code (no scene assets).
##
## Controller first, focus based:
##   D-pad / left stick up-down   move through the list
##   A / Cross  (Enter, Space)    buy / fit / remove / ride
##   X / Square (Delete)          sell
##   LB RB / left-right (Q, E)    switch tab
##   B / Circle (Esc)             back / close
##
## Usage:  var menu := GarageMenu.new(); add_child(menu); menu.open()
## The menu pauses nothing and applies nothing to the bike by itself: listen
## to `closed` (or to the Garage's signals) and decide there.

signal opened
signal closed

const COL_BG := Color(0.04, 0.05, 0.07, 0.90)
const COL_PANEL := Color(0.10, 0.12, 0.15, 0.96)
const COL_ROW := Color(0.14, 0.16, 0.20)
const COL_ROW_FOCUS := Color(0.95, 0.55, 0.10)
const COL_TEXT := Color(0.93, 0.94, 0.96)
const COL_DIM := Color(0.60, 0.64, 0.70)
const COL_CASH := Color(1.0, 0.84, 0.25)
const COL_GOOD := Color(0.30, 0.85, 0.40)
const COL_BAD := Color(0.95, 0.30, 0.28)
const COL_LOCK := Color(0.95, 0.62, 0.25)
const COL_BAR := Color(0.74, 0.78, 0.84)
const COL_BAR_BG := Color(0.19, 0.21, 0.25)

const FONT_TITLE := 44
const FONT_HEAD := 32
const FONT_ROW := 26
const FONT_BODY := 23
const FONT_SMALL := 20
const COVER_KEY := &"garage"
const TAB_BIKES := 0

## Leave null to use the node in group "garage".
var garage: Garage
## Optional: the scene's HandlingControl. With it the menu shows the handling
## mode (Realistic / Arcade) and H / pad Y switches it; applied at once.
var handling: HandlingControl

var _is_open := false
var _tab := TAB_BIKES
var _rows: Array[Dictionary] = []       # per focusable row: {kind, id, slot, button}
var _focus_index := 0
var _refresh_queued := false
var _confirm_action := Callable()

var _root: Control
var _cash_label: Label
var _bike_label: Label
var _tab_buttons: Array[Button] = []
var _list: VBoxContainer
var _scroll: ScrollContainer
var _detail_title: Label
var _detail_sub: Label
var _detail_desc: Label
var _detail_price: Label
var _detail_reason: Label
var _swatch: ColorRect
var _tab_prev: Label
var _tab_next: Label
var _stats: StatBars
var _message: Label
var _hints: Label
var _confirm: Control
var _confirm_text: Label
var _confirm_yes: Button
var _confirm_no: Button


## "12,345" (no currency sign).
static func money(amount: int) -> String:
	return GarageStats.money(amount)


func _ready() -> void:
	layer = 60
	process_mode = Node.PROCESS_MODE_ALWAYS
	_build()
	_root.visible = false
	MouseCapture.watch_menu(self, is_open)   # pointer free while the garage is open
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.connect(&"device_changed", func(_device: int) -> void:
			if _is_open:
				_queue_refresh())
	var wallet := get_node_or_null(^"/root/Wallet")
	if wallet != null:
		wallet.connect(&"cash_changed", _on_cash_changed)


func is_open() -> bool:
	return _is_open


func _exit_tree() -> void:
	if _is_open:
		HudZones.cover(get_tree(), COVER_KEY, false)      # never leave the next ride's HUD hidden


func open(tab: int = TAB_BIKES) -> void:
	if garage == null:
		garage = get_tree().get_first_node_in_group(Garage.GROUP) as Garage
	if garage == null:
		push_error("GarageMenu.open(): no Garage node in group 'garage'")
		return
	for sig: Signal in [garage.inventory_changed, garage.loadout_changed, garage.active_bike_changed]:
		if not sig.is_connected(_queue_refresh):
			sig.connect(_queue_refresh)
	_is_open = true
	_root.visible = true
	HudZones.cover(get_tree(), COVER_KEY, true)      # the ride HUD would show through the see-through parts
	_confirm.visible = false
	_tab = clampi(tab, 0, PartData.CATEGORIES.size())
	_focus_index = 0
	_set_message("", COL_DIM)
	_update_cash()
	_refresh()
	opened.emit()


func close() -> void:
	if not _is_open:
		return
	_is_open = false
	_root.visible = false
	HudZones.cover(get_tree(), COVER_KEY, false)
	_confirm.visible = false
	var focus := get_viewport().gui_get_focus_owner()
	if focus != null and _root.is_ancestor_of(focus):
		focus.release_focus()
	closed.emit()


# ---------------------------------------------------------------- input -----

func _input(event: InputEvent) -> void:
	if not _is_open or not event.is_pressed() or event.is_echo():
		return
	# Godot's default ui_accept / ui_cancel are keyboard only: map the pad's
	# A / Cross and B / Circle here so the menu works without project input
	# map changes.
	if event is InputEventJoypadButton and event.button_index == JOY_BUTTON_A:
		var focus := get_viewport().gui_get_focus_owner()
		if focus is Button and _root.is_ancestor_of(focus):
			(focus as Button).pressed.emit()
		get_viewport().set_input_as_handled()
		return
	var cancel: bool = event.is_action(&"ui_cancel") or (event is InputEventJoypadButton and event.button_index == JOY_BUTTON_B)
	if _confirm.visible:
		if cancel:
			_close_confirm()
			get_viewport().set_input_as_handled()
		return
	var handled := true
	if cancel:
		close()
	elif _is_tab_event(event, -1):
		_switch_tab(-1)
	elif _is_tab_event(event, 1):
		_switch_tab(1)
	elif _is_sell_event(event):
		_sell_focused()
	elif _is_handling_event(event) and handling != null:
		handling.set_mode((handling.mode + 1) % HandlingMode.COUNT, false)
		_refresh_header()
		_set_message("Handling: %s - %s" % [HandlingMode.title(handling.mode),
				HandlingMode.DESCRIPTIONS[handling.mode]], COL_TEXT)
	else:
		handled = false
	if handled:
		get_viewport().set_input_as_handled()


## The name of a menu button on the device in use (keyboard, letter pad or
## shape pad), so the footer and the detail panel never show a controller's
## buttons to a keyboard player. `what`: accept, sell, tab, close, handling.
static func button_name(what: String) -> String:
	const NAMES := {
		"accept": ["Enter", "A", "Cross"], "sell": ["Del", "X", "Square"], "tab": ["Q  E", "LB  RB", "L1  R1"],
		"close": ["Esc", "B", "Circle"], "handling": ["H", "Y", "Triangle"],
	}
	var mgr := InputHub.manager()
	var device: int = clampi(int(mgr.get(&"device")), 0, 2) if mgr != null else 0
	return str((NAMES.get(what, ["", "", ""]) as Array)[device])


static func _keys(text: String) -> String:
	return text.replace("{A}", button_name("accept"))


static func _is_tab_event(event: InputEvent, direction: int) -> bool:
	# Stick motion is left to the focus system (it would repeat here).
	if not (event is InputEventJoypadMotion) and event.is_action(&"ui_left" if direction < 0 else &"ui_right"):
		return true
	if event is InputEventJoypadButton:
		return event.button_index == (JOY_BUTTON_LEFT_SHOULDER if direction < 0 else JOY_BUTTON_RIGHT_SHOULDER)
	if event is InputEventKey:
		var key: Key = event.physical_keycode
		return key == (KEY_Q if direction < 0 else KEY_E) or key == (KEY_PAGEUP if direction < 0 else KEY_PAGEDOWN)
	return false


static func _is_sell_event(event: InputEvent) -> bool:
	if event is InputEventJoypadButton:
		return event.button_index == JOY_BUTTON_X
	if event is InputEventKey:
		return event.physical_keycode == KEY_DELETE or event.physical_keycode == KEY_X
	return false


static func _is_handling_event(event: InputEvent) -> bool:
	if event is InputEventJoypadButton:
		return event.button_index == JOY_BUTTON_Y
	if event is InputEventKey:
		return event.physical_keycode == KEY_H
	return false


func _refresh_header() -> void:
	var text := "IN THE STAND:  %s" % garage.catalog.bike(garage.get_active_bike_id()).get("name", "-")
	if handling != null:
		text += "        HANDLING:  %s  (%s)" % [HandlingMode.title(handling.mode).to_upper(), button_name("handling")]
	_bike_label.text = text


func _switch_tab(direction: int) -> void:
	var count := PartData.CATEGORIES.size() + 1
	_tab = (_tab + direction + count) % count
	_focus_index = 0
	_set_message("", COL_DIM)
	_refresh()


# ------------------------------------------------------------- contents -----

func _queue_refresh(_arg: Variant = null) -> void:
	if _refresh_queued or not _is_open:
		return
	_refresh_queued = true
	_do_queued_refresh.call_deferred()


func _do_queued_refresh() -> void:
	_refresh_queued = false
	if _is_open:
		_refresh()


func _refresh() -> void:
	var active := garage.get_active_bike_id()
	_refresh_header()
	for i in _tab_buttons.size():
		_style_tab(_tab_buttons[i], i == _tab)
	for child in _list.get_children():
		_list.remove_child(child)
		child.queue_free()
	_rows.clear()
	if _tab == TAB_BIKES:
		_fill_bikes()
	else:
		_fill_parts(PartData.CATEGORIES[_tab - 1], active)
	var tab_keys := button_name("tab").split("  ", false)
	_tab_prev.text = tab_keys[0]
	_tab_next.text = tab_keys[1]
	_hints.text = "%s  %s      %s  Sell      %s  Tab      %s  Close" % [button_name("accept"),
			"Buy / Ride" if _tab == TAB_BIKES else "Buy / Fit / Remove", button_name("sell"), button_name("tab"), button_name("close")]
	if handling != null:
		_hints.text += "      %s  Handling" % button_name("handling")
	if _rows.is_empty():
		_show_empty_detail()
		return
	_focus_index = clampi(_focus_index, 0, _rows.size() - 1)
	# Vertical focus wraps inside the list and never leaves it sideways.
	for i in _rows.size():
		var b: Button = _rows[i].button
		b.focus_neighbor_top = b.get_path_to(_rows[(i - 1 + _rows.size()) % _rows.size()].button)
		b.focus_neighbor_bottom = b.get_path_to(_rows[(i + 1) % _rows.size()].button)
		b.focus_neighbor_left = NodePath(".")
		b.focus_neighbor_right = NodePath(".")
		b.focus_previous = b.focus_neighbor_top
		b.focus_next = b.focus_neighbor_bottom
	if not _confirm.visible:
		(_rows[_focus_index].button as Button).grab_focus()
	_show_detail(_focus_index)


func _fill_bikes() -> void:
	var tier := -1
	var active := garage.get_active_bike_id()
	for id in garage.catalog.bike_order:
		var def := garage.catalog.bike(id)
		if int(def.tier) != tier:
			tier = int(def.tier)
			_add_header(BikeData.TIER_NAMES.get(tier, "TIER %d" % tier))
		var tag := "$" + money(int(def.price))
		var colour := COL_TEXT
		if id == active:
			tag = "RIDING"
			colour = COL_GOOD
		elif garage.owns_bike(id):
			tag = "OWNED"
			colour = COL_BAR
		else:
			var check := garage.can_buy_bike(id)
			if check.code == &"level":
				tag = "LV %d  %s" % [garage.required_level_for_bike(id), tag]
				colour = COL_LOCK
			elif not check.ok:
				colour = COL_BAD
		_add_row({"kind": &"bike", "id": id}, def.name, tag, colour)


func _fill_parts(category: Dictionary, bike_id: StringName) -> void:
	var cat_slots: Array = category.slots
	for slot: StringName in cat_slots:
		var ids := garage.catalog.parts_for(bike_id, slot)
		if cat_slots.size() > 1:
			_add_header(String(PartData.SLOT_NAMES.get(slot, slot)).to_upper())
		var stock: Dictionary = garage.catalog.bike(bike_id).stock.get(slot, {})
		var on_stock := garage.get_equipped(bike_id, slot) == &""
		_add_row({"kind": &"stock", "id": &"", "slot": slot}, "Stock: %s" % stock.get("name", "-"),
				"FITTED" if on_stock else "", COL_GOOD)
		for pid in ids:
			var p := garage.catalog.part(pid)
			var tag := "$" + money(int(p.price))
			var colour := COL_TEXT
			match garage.part_state(bike_id, pid):
				&"equipped":
					tag = "FITTED"
					colour = COL_GOOD
				&"owned":
					tag = "OWNED"
					colour = COL_BAR
				&"locked":
					if garage.can_buy_part(bike_id, pid).code == &"level":
						tag = "LV %d  %s" % [garage.required_level_for_part(pid), tag]
					else:
						tag = "LOCKED  " + tag
					colour = COL_LOCK
				_:
					if not garage.can_buy_part(bike_id, pid).ok:
						colour = COL_BAD   # cannot afford it yet
			_add_row({"kind": &"part", "id": pid, "slot": slot}, p.name, tag, colour)


func _add_header(text: String) -> void:
	var label := _label(text, FONT_SMALL, COL_DIM)
	label.custom_minimum_size.y = 40
	label.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	_list.add_child(label)


func _add_row(row: Dictionary, text: String, tag: String, tag_colour: Color) -> void:
	var button := Button.new()
	button.text = "  " + text
	button.alignment = HORIZONTAL_ALIGNMENT_LEFT
	button.clip_text = true
	button.custom_minimum_size = Vector2(0, 52)
	button.add_theme_font_size_override(&"font_size", FONT_ROW)
	button.add_theme_color_override(&"font_color", COL_TEXT)
	button.add_theme_color_override(&"font_focus_color", Color.BLACK)
	button.add_theme_color_override(&"font_hover_color", COL_TEXT)
	button.add_theme_stylebox_override(&"normal", _box(COL_ROW))
	button.add_theme_stylebox_override(&"hover", _box(COL_ROW.lightened(0.08)))
	button.add_theme_stylebox_override(&"pressed", _box(COL_ROW_FOCUS.darkened(0.2)))
	button.add_theme_stylebox_override(&"focus", _box(COL_ROW_FOCUS))
	var tag_label := _label(tag, FONT_ROW, tag_colour, HORIZONTAL_ALIGNMENT_RIGHT)
	tag_label.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	tag_label.offset_right = -16
	tag_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	tag_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	button.add_child(tag_label)
	var index := _rows.size()
	row["button"] = button
	row["tag_label"] = tag_label
	row["tag_colour"] = tag_colour
	button.focus_entered.connect(_on_row_focused.bind(index))
	button.focus_exited.connect(func() -> void: tag_label.add_theme_color_override(&"font_color", tag_colour))
	button.pressed.connect(_activate.bind(index))
	_rows.append(row)
	_list.add_child(button)


func _on_row_focused(index: int) -> void:
	if index >= _rows.size():
		return
	_focus_index = index
	(_rows[index].tag_label as Label).add_theme_color_override(&"font_color", Color.BLACK)
	_show_detail(index)


# --------------------------------------------------------------- detail -----

func _show_empty_detail() -> void:
	_detail_title.text = "Nothing here"
	_detail_sub.text = ""
	_detail_desc.text = "No parts in this category fit the bike in the stand."
	_detail_price.text = ""
	_detail_reason.text = ""
	_swatch.visible = false
	_stats.set_rows([])


func _show_detail(index: int) -> void:
	var row: Dictionary = _rows[index]
	var active := garage.get_active_bike_id()
	_swatch.visible = false
	_detail_reason.text = ""
	match row.kind:
		&"bike":
			var def := garage.catalog.bike(row.id)
			_detail_title.text = def.name
			_detail_sub.text = "%s   -   %s" % [BikeData.TIER_NAMES.get(int(def.tier), ""), def.class_name_text]
			_detail_desc.text = def.description
			_swatch.color = garage.get_cosmetics(row.id).frame
			_swatch.visible = true
			var stats := garage.get_stats(row.id)
			if garage.owns_bike(row.id):
				_detail_price.text = _keys("RIDING" if row.id == active else "OWNED  -  {A} to ride")
				if row.id != BikeData.STARTER_BIKE:
					_detail_price.text += "      sells for $%s" % money(garage.bike_sell_value(row.id))
			else:
				_detail_price.text = _keys("$%s  -  {A} to buy" % money(int(def.price)))
				var need := garage.required_level_for_bike(row.id)
				if need > 1:
					_detail_price.text += "      rider level %d" % need
				var check := garage.can_buy_bike(row.id)
				if not check.ok:
					_set_reason(check.reason, COL_LOCK if check.code == &"level" else COL_BAD)
			# Compare against the bike in the stand.
			if row.id == active:
				_stats.set_rows(_stat_rows(stats, stats))
			else:
				_stats.set_rows(_stat_rows(garage.get_stats(active), stats))
		&"stock":
			var comp: Dictionary = garage.catalog.bike(active).stock.get(row.slot, {})
			_detail_title.text = comp.get("name", "Stock")
			_detail_sub.text = "%s   -   stock component" % PartData.SLOT_NAMES.get(row.slot, "")
			_detail_desc.text = "What the %s shipped with. Free to refit." % garage.catalog.bike(active).name
			var fitted := garage.get_equipped(active, row.slot)
			var now := garage.get_stats(active)
			if fitted == &"":
				_detail_price.text = "FITTED"
				_stats.set_rows(_stat_rows(now, now))
			else:
				_detail_price.text = _keys("{A} to refit")
				var loadout := garage.get_loadout(active)
				loadout.erase(row.slot)
				var after := GarageStats.compute(garage.catalog.build_spec(active, loadout))
				_stats.set_rows(_stat_rows(now, after))
				var check := garage.can_unequip(active, row.slot)
				if not check.ok:
					_set_reason(check.reason, COL_LOCK)
		&"part":
			var p := garage.catalog.part(row.id)
			_detail_title.text = p.name
			_detail_desc.text = p.get("desc", "")
			var dm := garage.catalog.mass_change(active, row.id)
			var total: float = dm.sprung + dm.front_unsprung + dm.rear_unsprung
			_detail_sub.text = "%s   -   %+.1f kg vs stock" % [PartData.SLOT_NAMES.get(p.slot, ""), total]
			if p.slot == &"wrap":
				_detail_sub.text = "Wrap   -   cosmetic"
				_swatch.color = Color.html(p.cosmetic.frame)
				_swatch.visible = true
			var preview := garage.preview_stats(active, row.id)
			var state := garage.part_state(active, row.id)
			match state:
				&"equipped":
					_detail_price.text = _keys("FITTED  -  {A} to remove      sells for $%s" % money(garage.part_sell_value(row.id)))
					_stats.set_rows(_stat_rows(preview.after, preview.after))
				&"owned":
					_detail_price.text = _keys("OWNED  -  {A} to fit      sells for $%s" % money(garage.part_sell_value(row.id)))
					_stats.set_rows(_stat_rows(preview.before, preview.after))
					if not preview.ok:
						_set_reason(preview.reason, COL_LOCK)
				_:
					_detail_price.text = _keys("$%s  -  {A} to buy and fit" % money(int(p.price)))
					var need := garage.required_level_for_part(row.id)
					if need > 1:
						_detail_price.text += "      rider level %d" % need
					_stats.set_rows(_stat_rows(preview.before, preview.after))
					var check := garage.can_buy_part(active, row.id)
					if not check.ok:
						_set_reason(check.reason, COL_BAD if check.code == &"cash" else COL_LOCK)


func _set_reason(text: String, colour: Color) -> void:
	_detail_reason.text = text
	_detail_reason.add_theme_color_override(&"font_color", colour)


func _stat_rows(before: Dictionary, after: Dictionary) -> Array[Dictionary]:
	var rows: Array[Dictionary] = []
	for spec: Dictionary in GarageStats.DISPLAY:
		var key: String = spec.key
		if not after.has(key):
			continue
		var b: float = before.get(key, after[key])
		var a: float = after[key]
		var change := a - b
		var good := 0
		var step := pow(10.0, -int(spec.decimals)) * 0.5
		if absf(change) >= step and a >= 0.0 and b >= 0.0:
			good = signi(int(spec.better)) * (1 if change > 0.0 else -1)
		var delta_text := ""
		if absf(change) >= step and a >= 0.0 and b >= 0.0:
			delta_text = "%+.*f" % [int(spec.decimals), change]
		rows.append({
			"label": spec.label,
			"value": GarageStats.format_value(spec, a),
			"before": clampf(b / float(spec.max), 0.0, 1.0),
			"after": clampf(a / float(spec.max), 0.0, 1.0),
			"delta": delta_text,
			"good": good,
			"neutral": int(spec.better) == 0,
		})
	return rows


# -------------------------------------------------------------- actions -----

func _activate(index: int) -> void:
	if index >= _rows.size() or _confirm.visible:
		return
	_focus_index = index
	var row: Dictionary = _rows[index]
	var active := garage.get_active_bike_id()
	match row.kind:
		&"bike":
			var def := garage.catalog.bike(row.id)
			if garage.owns_bike(row.id):
				if row.id == active:
					_set_message("%s is already in the stand" % def.name, COL_DIM)
				elif garage.set_active_bike(row.id):
					_set_message("Now riding the %s" % def.name, COL_GOOD)
				return
			var check := garage.can_buy_bike(row.id)
			if not check.ok:
				_set_message(check.reason, COL_BAD)
				return
			_ask("Buy the %s for $%s?" % [def.name, money(int(def.price))], func() -> void:
				if garage.buy_bike(row.id):
					garage.set_active_bike(row.id)
					_set_message("Bought the %s" % def.name, COL_GOOD)
				else:
					_set_message(garage.last_refusal, COL_BAD))
		&"stock":
			if garage.get_equipped(active, row.slot) == &"":
				_set_message("Already fitted", COL_DIM)
			elif garage.unequip_slot(active, row.slot):
				_set_message("Stock %s refitted" % String(PartData.SLOT_NAMES.get(row.slot, "part")).to_lower(), COL_GOOD)
			else:
				_set_message(garage.last_refusal, COL_BAD)
		&"part":
			var p := garage.catalog.part(row.id)
			if garage.is_equipped(active, row.id):
				if garage.unequip_slot(active, p.slot):
					_set_message("%s removed" % p.name, COL_GOOD)
				else:
					_set_message(garage.last_refusal, COL_BAD)
			elif garage.owns_part(active, row.id):
				if garage.equip_part(active, row.id):
					_set_message("%s fitted" % p.name, COL_GOOD)
				else:
					_set_message(garage.last_refusal, COL_BAD)
			else:
				var check := garage.can_buy_part(active, row.id)
				if not check.ok:
					_set_message(check.reason, COL_BAD)
					return
				_ask("Buy %s for $%s?" % [p.name, money(int(p.price))], func() -> void:
					if garage.buy_part(active, row.id) and garage.equip_part(active, row.id):
						_set_message("%s bought and fitted" % p.name, COL_GOOD)
					else:
						_set_message(garage.last_refusal, COL_BAD))


func _sell_focused() -> void:
	if _rows.is_empty() or _focus_index >= _rows.size():
		return
	var row: Dictionary = _rows[_focus_index]
	var active := garage.get_active_bike_id()
	match row.kind:
		&"bike":
			var check := garage.can_sell_bike(row.id)
			if not check.ok:
				_set_message(check.reason, COL_BAD)
				return
			var def := garage.catalog.bike(row.id)
			_ask("Sell the %s and its parts for $%s?" % [def.name, money(garage.bike_sell_value(row.id))], func() -> void:
				var paid := garage.sell_bike(row.id)
				_set_message("Sold for $%s" % money(paid) if paid > 0 else garage.last_refusal, COL_GOOD if paid > 0 else COL_BAD))
		&"part":
			var check := garage.can_sell_part(active, row.id)
			if not check.ok:
				_set_message(check.reason, COL_BAD)
				return
			var p := garage.catalog.part(row.id)
			_ask("Sell %s for $%s?" % [p.name, money(garage.part_sell_value(row.id))], func() -> void:
				var paid := garage.sell_part(active, row.id)
				_set_message("Sold for $%s" % money(paid) if paid > 0 else garage.last_refusal, COL_GOOD if paid > 0 else COL_BAD))
		_:
			_set_message("Stock parts cannot be sold", COL_DIM)


func _ask(question: String, action: Callable) -> void:
	_confirm_text.text = question
	_confirm_action = action
	_confirm.visible = true
	_confirm_yes.grab_focus()


func _on_confirm_yes() -> void:
	var action := _confirm_action
	_close_confirm()
	if action.is_valid():
		action.call()


func _close_confirm() -> void:
	_confirm.visible = false
	_confirm_action = Callable()
	if _focus_index < _rows.size() and is_instance_valid(_rows[_focus_index].button):
		(_rows[_focus_index].button as Button).grab_focus()


func _set_message(text: String, colour: Color) -> void:
	_message.text = text
	_message.add_theme_color_override(&"font_color", colour)


func _on_cash_changed(_cash: int, _delta: int, _reason: String) -> void:
	_update_cash()
	_queue_refresh()


func _update_cash() -> void:
	var wallet := get_node_or_null(^"/root/Wallet")
	_cash_label.text = "$" + money(int(wallet.get(&"cash")) if wallet != null else 0)


# ---------------------------------------------------------------- build -----

func _build() -> void:
	_root = Control.new()
	_root.name = "GarageMenuRoot"
	_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.mouse_filter = Control.MOUSE_FILTER_STOP
	add_child(_root)

	var bg := ColorRect.new()
	bg.color = COL_BG
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_root.add_child(bg)

	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	for side: String in ["left", "right"]:
		margin.add_theme_constant_override("margin_" + side, 56)
	margin.add_theme_constant_override(&"margin_top", 36)
	margin.add_theme_constant_override(&"margin_bottom", 32)
	_root.add_child(margin)

	var column := VBoxContainer.new()
	column.add_theme_constant_override(&"separation", 14)
	margin.add_child(column)

	# header
	var header := HBoxContainer.new()
	header.add_theme_constant_override(&"separation", 36)
	column.add_child(header)
	header.add_child(_label("GARAGE", FONT_TITLE, COL_TEXT))
	_bike_label = _label("", FONT_BODY, COL_DIM)
	_bike_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_bike_label.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
	_bike_label.size_flags_vertical = Control.SIZE_FILL
	header.add_child(_bike_label)
	_cash_label = _label("$0", FONT_TITLE, COL_CASH, HORIZONTAL_ALIGNMENT_RIGHT)
	header.add_child(_cash_label)

	# tabs
	var tabs := HBoxContainer.new()
	tabs.add_theme_constant_override(&"separation", 6)
	column.add_child(tabs)
	_tab_prev = _key_hint("LB")
	tabs.add_child(_tab_prev)
	var names: PackedStringArray = ["BIKES"]
	for cat: Dictionary in PartData.CATEGORIES:
		names.append(cat.name)
	for i in names.size():
		var tab := Button.new()
		tab.text = names[i]
		tab.focus_mode = Control.FOCUS_NONE
		tab.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		tab.custom_minimum_size.y = 46
		tab.add_theme_font_size_override(&"font_size", FONT_SMALL)
		tab.pressed.connect(func() -> void:
			_tab = i
			_focus_index = 0
			_refresh())
		tabs.add_child(tab)
		_tab_buttons.append(tab)
	_tab_next = _key_hint("RB")
	tabs.add_child(_tab_next)

	# body
	var body := HBoxContainer.new()
	body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	body.add_theme_constant_override(&"separation", 28)
	column.add_child(body)

	_scroll = ScrollContainer.new()
	_scroll.custom_minimum_size.x = 780
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scroll.follow_focus = true
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	body.add_child(_scroll)
	_list = VBoxContainer.new()
	_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_list.add_theme_constant_override(&"separation", 6)
	_scroll.add_child(_list)

	var panel := PanelContainer.new()
	panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var panel_box := _box(COL_PANEL)
	panel_box.set_content_margin_all(26)
	panel.add_theme_stylebox_override(&"panel", panel_box)
	body.add_child(panel)
	var detail := VBoxContainer.new()
	detail.add_theme_constant_override(&"separation", 8)
	panel.add_child(detail)

	var title_row := HBoxContainer.new()
	title_row.add_theme_constant_override(&"separation", 16)
	detail.add_child(title_row)
	_swatch = ColorRect.new()
	_swatch.custom_minimum_size = Vector2(44, 44)
	_swatch.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	title_row.add_child(_swatch)
	_detail_title = _label("", FONT_HEAD, COL_TEXT)
	_detail_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_detail_title.clip_text = true
	title_row.add_child(_detail_title)
	_detail_sub = _label("", FONT_SMALL, COL_ROW_FOCUS)
	detail.add_child(_detail_sub)
	_detail_desc = _label("", FONT_BODY, COL_TEXT)
	_detail_desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_detail_desc.custom_minimum_size.y = 96
	detail.add_child(_detail_desc)
	_detail_price = _label("", FONT_ROW, COL_CASH)
	detail.add_child(_detail_price)
	_detail_reason = _label("", FONT_BODY, COL_BAD)
	_detail_reason.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_detail_reason.custom_minimum_size.y = 34
	detail.add_child(_detail_reason)
	_stats = StatBars.new()
	_stats.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_stats.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	detail.add_child(_stats)

	# footer
	var footer := HBoxContainer.new()
	footer.add_theme_constant_override(&"separation", 30)
	column.add_child(footer)
	_hints = _label("", FONT_SMALL, COL_DIM)
	footer.add_child(_hints)
	_message = _label("", FONT_BODY, COL_DIM, HORIZONTAL_ALIGNMENT_RIGHT)
	_message.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_message.clip_text = true
	footer.add_child(_message)

	# confirmation overlay
	_confirm = Control.new()
	_confirm.set_anchors_preset(Control.PRESET_FULL_RECT)
	_confirm.mouse_filter = Control.MOUSE_FILTER_STOP
	_confirm.visible = false
	_root.add_child(_confirm)
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.6)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_confirm.add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_preset(Control.PRESET_FULL_RECT)
	_confirm.add_child(center)
	var dialog := PanelContainer.new()
	var dialog_box := _box(COL_PANEL.lightened(0.06))
	dialog_box.set_content_margin_all(36)
	dialog_box.set_border_width_all(2)
	dialog_box.border_color = COL_ROW_FOCUS
	dialog.add_theme_stylebox_override(&"panel", dialog_box)
	center.add_child(dialog)
	var dialog_col := VBoxContainer.new()
	dialog_col.add_theme_constant_override(&"separation", 28)
	dialog.add_child(dialog_col)
	_confirm_text = _label("", FONT_HEAD, COL_TEXT, HORIZONTAL_ALIGNMENT_CENTER)
	_confirm_text.custom_minimum_size.x = 720
	_confirm_text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	dialog_col.add_child(_confirm_text)
	var buttons := HBoxContainer.new()
	buttons.alignment = BoxContainer.ALIGNMENT_CENTER
	buttons.add_theme_constant_override(&"separation", 40)
	dialog_col.add_child(buttons)
	_confirm_yes = _dialog_button("CONFIRM")
	_confirm_no = _dialog_button("CANCEL")
	buttons.add_child(_confirm_yes)
	buttons.add_child(_confirm_no)
	_confirm_yes.pressed.connect(_on_confirm_yes)
	_confirm_no.pressed.connect(_close_confirm)
	_confirm_yes.focus_neighbor_right = _confirm_yes.get_path_to(_confirm_no)
	_confirm_yes.focus_neighbor_left = _confirm_yes.get_path_to(_confirm_no)
	_confirm_no.focus_neighbor_left = _confirm_no.get_path_to(_confirm_yes)
	_confirm_no.focus_neighbor_right = _confirm_no.get_path_to(_confirm_yes)
	for b: Button in [_confirm_yes, _confirm_no]:
		b.focus_neighbor_top = NodePath(".")
		b.focus_neighbor_bottom = NodePath(".")


func _label(text: String, font_size: int, colour: Color, align: HorizontalAlignment = HORIZONTAL_ALIGNMENT_LEFT) -> Label:
	var label := Label.new()
	label.text = text
	label.horizontal_alignment = align
	label.add_theme_font_size_override(&"font_size", font_size)
	label.add_theme_color_override(&"font_color", colour)
	return label


func _key_hint(text: String) -> Label:
	var label := _label(text, FONT_SMALL, COL_DIM, HORIZONTAL_ALIGNMENT_CENTER)
	label.custom_minimum_size = Vector2(56, 46)
	label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	return label


func _dialog_button(text: String) -> Button:
	var button := Button.new()
	button.text = text
	button.custom_minimum_size = Vector2(240, 64)
	button.add_theme_font_size_override(&"font_size", FONT_ROW)
	button.add_theme_color_override(&"font_focus_color", Color.BLACK)
	button.add_theme_stylebox_override(&"normal", _box(COL_ROW))
	button.add_theme_stylebox_override(&"hover", _box(COL_ROW.lightened(0.08)))
	button.add_theme_stylebox_override(&"pressed", _box(COL_ROW_FOCUS.darkened(0.2)))
	button.add_theme_stylebox_override(&"focus", _box(COL_ROW_FOCUS))
	return button


func _style_tab(tab: Button, selected: bool) -> void:
	var box := _box(COL_ROW_FOCUS if selected else COL_ROW)
	for state: String in ["normal", "hover", "pressed"]:
		tab.add_theme_stylebox_override(state, box)
	for state: String in ["font_color", "font_hover_color", "font_pressed_color"]:
		tab.add_theme_color_override(state, Color.BLACK if selected else COL_DIM)


static func _box(colour: Color) -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = colour
	box.set_corner_radius_all(6)
	box.content_margin_left = 10
	box.content_margin_right = 10
	return box


## One custom-drawn control for all stat rows: label, bar, value, delta.
## The bar shows the current value in grey and the change in green (better)
## or red (worse); redrawn only when set_rows() is called.
class StatBars:
	extends Control

	const ROW_H := 37.0
	const LABEL_W := 190.0
	const VALUE_W := 150.0
	const DELTA_W := 100.0

	var _bar_rows: Array[Dictionary] = []

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE

	func set_rows(rows: Array[Dictionary]) -> void:
		_bar_rows = rows
		custom_minimum_size.y = ROW_H * rows.size()
		queue_redraw()

	func get_rows() -> Array[Dictionary]:
		return _bar_rows

	func _draw() -> void:
		var font := get_theme_default_font()
		var row_h := minf(ROW_H, size.y / maxf(_bar_rows.size(), 1.0))
		var font_size := 22 if row_h >= 34.0 else 18
		var bar_x := LABEL_W
		var bar_w := maxf(size.x - LABEL_W - VALUE_W - DELTA_W - 24.0, 60.0)
		for i in _bar_rows.size():
			var row: Dictionary = _bar_rows[i]
			var y := i * row_h
			var base_y := y + row_h * 0.5 + font_size * 0.36
			draw_string(font, Vector2(0, base_y), row.label, HORIZONTAL_ALIGNMENT_LEFT, LABEL_W - 8.0, font_size, GarageMenu.COL_DIM)
			var bar := Rect2(bar_x, y + row_h * 0.5 - 7.0, bar_w, 14.0)
			draw_rect(bar, GarageMenu.COL_BAR_BG)
			var before: float = row.before
			var after: float = row.after
			var low := minf(before, after)
			var high := maxf(before, after)
			draw_rect(Rect2(bar.position, Vector2(bar_w * low, bar.size.y)), GarageMenu.COL_BAR)
			var colour := GarageMenu.COL_DIM
			if int(row.good) > 0:
				colour = GarageMenu.COL_GOOD
			elif int(row.good) < 0:
				colour = GarageMenu.COL_BAD
			if high - low > 0.0005 or row.delta != "":
				# at least 3 px so a small change is still visible
				var seg_w := maxf(bar_w * (high - low), 3.0)
				draw_rect(Rect2(bar.position + Vector2(bar_w * low, 0), Vector2(seg_w, bar.size.y)), colour)
			draw_string(font, Vector2(bar_x + bar_w + 12.0, base_y), row.value, HORIZONTAL_ALIGNMENT_RIGHT, VALUE_W, font_size, GarageMenu.COL_TEXT)
			if row.delta != "":
				draw_string(font, Vector2(bar_x + bar_w + 12.0 + VALUE_W + 12.0, base_y), row.delta, HORIZONTAL_ALIGNMENT_LEFT, DELTA_W, font_size, colour)

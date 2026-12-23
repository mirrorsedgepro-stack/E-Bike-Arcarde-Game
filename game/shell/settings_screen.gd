class_name SettingsScreen
extends ShellScreen
## The settings menu, used by the main menu and the pause menu alike.
##
##   GRAPHICS   quality preset (the four Quality presets, lowest first),
##              resolution scale, upscaler (FSR 1 / bilinear), v-sync, frame
##              cap, fullscreen
##   AUDIO      one volume per mixer bus: master, effects, ambience, music
##   GAMEPLAY   handling mode, rail highlight, Controls & key bindings (the
##              existing ControlsMenu)
##   HUD        speed + bike HUD, stunt HUD, scoreboard, minimap, button
##              prompts, riding hints, rider name tags, telemetry readout
##
## Every change applies and saves at once (GameSettings); there is no "apply"
## step. LB / RB or Q / E switch tabs.
##
##   var settings := SettingsScreen.in_layer(self)     # own CanvasLayer (pause menu)
##   settings.open()

signal controls_requested

## The GameSettings autoload's script (its constants; the node is _settings()).
const GS := preload("res://settings/game_settings.gd")
const TABS: PackedStringArray = ["Graphics", "Audio", "Gameplay", "HUD"]
const SCALE_STEP := 5

var tab := 0
var options := {}                 # key -> ShellOption
var _tab_buttons: Array[Button] = []
var _pages: Array[VBoxContainer] = []
var _page_rows: Array = []        # per tab: Array[Control] (focusable rows)
var _hint: Label
var _back: Button
var _controls: Button
## Owned ControlsMenu when nobody handles `controls_requested`.
var _controls_menu: ControlsMenu


## A SettingsScreen in its own CanvasLayer above the pause menu.
static func in_layer(parent: Node, layer_index: int = 62) -> SettingsScreen:
	var layer := CanvasLayer.new()
	layer.name = "SettingsLayer"
	layer.layer = layer_index
	layer.process_mode = Node.PROCESS_MODE_ALWAYS
	parent.add_child(layer)
	var screen := SettingsScreen.new()
	screen.name = "SettingsScreen"
	layer.add_child(screen)
	return screen


func _settings() -> Node:
	return get_node_or_null(^"/root/GameSettings")


func _build() -> void:
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.6)
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(shade)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(center)
	var panel := ShellTheme.panel()
	panel.custom_minimum_size = Vector2(1040, 0)
	center.add_child(panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 14)
	panel.add_child(col)
	col.add_child(ShellTheme.label("SETTINGS", ShellTheme.FONT_HEAD))
	var tabs := HBoxContainer.new()
	tabs.add_theme_constant_override(&"separation", 8)
	col.add_child(tabs)
	for i: int in TABS.size():
		var b := ShellTheme.button(TABS[i], func() -> void: show_tab(i), 46, ShellTheme.FONT_BODY + 1)
		b.alignment = HORIZONTAL_ALIGNMENT_CENTER
		b.custom_minimum_size.x = 190
		b.toggle_mode = true
		b.focus_mode = Control.FOCUS_NONE       # tabs: LB / RB, Q / E or a click
		tabs.add_child(b)
		_tab_buttons.append(b)
	var stack := Control.new()
	stack.custom_minimum_size = Vector2(0, 8 * 60)
	col.add_child(stack)
	for i: int in TABS.size():
		var page := VBoxContainer.new()
		page.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		page.add_theme_constant_override(&"separation", 8)
		stack.add_child(page)
		_pages.append(page)
		_page_rows.append([])
	_build_graphics()
	_build_audio()
	_build_gameplay()
	_build_hud()
	_hint = ShellTheme.label("", ShellTheme.FONT_SMALL, ShellTheme.COL_DIM)
	_hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_hint.custom_minimum_size.y = 50
	col.add_child(_hint)
	_back = ShellTheme.button("Back", close, 50)
	_back.alignment = HORIZONTAL_ALIGNMENT_CENTER
	col.add_child(_back)
	col.add_child(make_prompts([["change", "Change"], ["tab", "Tab"], ["back", "Back"]]))


func _add(tab_index: int, key: String, option: ShellOption, hint: String, on_change: Callable) -> ShellOption:
	_pages[tab_index].add_child(option)
	(_page_rows[tab_index] as Array).append(option)
	options[key] = option
	option.value_changed.connect(on_change)
	option.focus_entered.connect(func() -> void: _hint.text = hint)
	option.mouse_entered.connect(func() -> void: option.grab_focus())
	return option


func _put(key: String, value: Variant) -> void:
	var s := _settings()
	if s != null:
		s.call(&"set_value", key, value)
	_sync()


func _build_graphics() -> void:
	_add(0, "quality", ShellOption.choice("Quality preset", GS.QUALITY_TITLES, 1),
			"Low: 60 % resolution, hard shadows, short draw distances, for weak integrated graphics. Mini PC: FSR at 77 %, sized for a Radeon 680M. Balanced: 90 %. High: native resolution with MSAA.",
			func(v: int) -> void:
				_put("render_scale", 0)          # a new preset brings its own scale
				_put("quality", GS.QUALITY_IDS[v]))
	_add(0, "render_scale", ShellOption.slider("Resolution scale", 45, 100, SCALE_STEP, 45, " %", "Preset"),
			"3D resolution as a share of the window; the picture is upscaled to fit. Lower = faster. \"Preset\" uses what the quality preset chooses.",
			func(v: int) -> void: _put("render_scale", 0 if v < 50 else v))
	_add(0, "upscaler", ShellOption.choice("Upscaler", GS.UPSCALER_TITLES, 0),
			"How the 3D picture is scaled up when the resolution scale is under 100 %. FSR 1 is sharper, bilinear is softer and a little cheaper.",
			func(v: int) -> void: _put("upscaler", GS.UPSCALERS[v]))
	_add(0, "vsync", ShellOption.toggle("V-Sync", true),
			"On: no tearing, frame rate locked to the display. Off: lowest input delay.",
			func(v: int) -> void: _put("vsync", v == 1))
	var caps := PackedStringArray()
	for cap: int in GS.FRAME_CAPS:
		caps.append("Off" if cap == 0 else "%d fps" % cap)
	var cap_option := ShellOption.choice("Frame rate cap", caps, 0)
	cap_option.wrap = false
	_add(0, "frame_cap", cap_option,
			"Limits the frame rate: a steadier picture and a cooler, quieter machine. Off: as fast as V-Sync or the hardware allows.",
			func(v: int) -> void: _put("frame_cap", GS.FRAME_CAPS[v]))
	_add(0, "fullscreen", ShellOption.toggle("Fullscreen", false),
			"Fullscreen or a window.",
			func(v: int) -> void: _put("fullscreen", v == 1))


func _build_audio() -> void:
	var rows := [
		["master_volume", "Master volume", "Everything."],
		["sfx_volume", "Effects volume", "Motor, tyres, crashes, grinds, traffic, sirens and the menu sounds."],
		["ambience_volume", "Ambience volume", "The background of the place: city hum, suburb, open country."],
		["music_volume", "Music volume", "Menu, ride and pursuit music."],
	]
	for r: Array in rows:
		var key := str(r[0])
		_add(1, key, ShellOption.slider(str(r[1]), 0, 100, 5, int(GS.DEFAULTS[key]), " %", "Off"), str(r[2]),
				func(v: int) -> void: _put(key, v))


func _build_gameplay() -> void:
	_add(2, "handling", ShellOption.choice("Handling", HandlingMode.TITLES, 0),
			"Realistic: the raw bike, stunts earn more XP. Arcade: balance, wheelie and air assists. Kept per save slot.",
			func(v: int) -> void:
				var s := _settings()
				if s != null:
					s.call(&"set_handling", v)
				_sync())
	_add(2, "rail_highlight", ShellOption.choice("Rail highlight", PackedStringArray(["Auto", "On", "Off"]), 0),
			"A soft glow on grindable rails within 25 m. Auto: on in Arcade, off in Realistic.",
			func(v: int) -> void:
				var s := _settings()
				if s != null:
					s.call(&"set_rail_highlight", GrindSettings.CHOICES[v]))
	for r: Array in [
		["vibration", "Controller vibration", "How hard the controller shakes for landings, crashes, kerbs, wheelspin, lock-ups and grinds. Off: never."],
		["road_vibration", "Road feel vibration", "A constant light buzz from the road surface and motor while riding. Off by default."],
	]:
		var vkey := str(r[0])
		_add(2, vkey, ShellOption.slider(str(r[1]), 0, 100, 10, int(GS.DEFAULTS[vkey]), " %", "Off"), str(r[2]),
				func(v: int) -> void: _put(vkey, v))
	_controls = ShellTheme.button("Controls and key bindings...", _open_controls, 52, ShellTheme.FONT_BODY + 2)
	_controls.focus_entered.connect(func() -> void: _hint.text = "Sensitivity, mouse options and the key remap screen.")
	_controls.mouse_entered.connect(func() -> void: _controls.grab_focus())
	_pages[2].add_child(_controls)
	(_page_rows[2] as Array).append(_controls)


func _build_hud() -> void:
	var rows := [
		["hud_speedo", "Speed and bike readout", "The speedometer, battery, power map and bike name at the bottom of the screen."],
		["hud_stunts", "Stunt and combo HUD", "Trick names, combo score and multiplier."],
		["hud_scoreboard", "Scoreboard", "The best-combo board at the top right."],
		["hud_minimap", "Minimap", "The small map in the corner. M still opens the big map."],
		["hud_prompts", "Button prompts", "The row of buttons shown for a few seconds when a ride starts."],
		["hud_hints", "Riding hints", "Short how-to hints when something new happens: first wheelie, first air, a rail nearby, the power map holding the front wheel down."],
		["hud_name_tags", "Rider name tags", "Name, level and title over other riders in LAN play."],
		["hud_telemetry", "Telemetry readout", "Engineering numbers: power, volts, temperatures, lean, per-wheel suspension / slip / grip bars and the frame rate."],
	]
	for r: Array in rows:
		var key := str(r[0])
		_add(3, key, ShellOption.toggle(str(r[1]), bool(GS.DEFAULTS[key])), str(r[2]), func(v: int) -> void: _put(key, v == 1))


func _refresh() -> void:
	_sync()
	show_tab(tab)


## Reads every option back from the settings (after a change or a reset).
func _sync() -> void:
	var s := _settings()
	if s == null:
		return
	(options["quality"] as ShellOption).set_value_quiet(int(s.call(&"quality_index")))
	var scale := int(s.call(&"get_value", "render_scale"))
	(options["render_scale"] as ShellOption).set_value_quiet(45 if scale <= 0 else scale)
	(options["render_scale"] as ShellOption).lo_text = "Preset (%d %%)" % int(s.call(&"effective_scale")) if scale <= 0 else "Preset"
	(options["render_scale"] as ShellOption)._refresh()
	(options["upscaler"] as ShellOption).set_value_quiet(maxi(GS.UPSCALERS.find(str(s.call(&"get_value", "upscaler"))), 0))
	(options["frame_cap"] as ShellOption).set_value_quiet(maxi(GS.FRAME_CAPS.find(int(s.call(&"get_value", "frame_cap"))), 0))
	for key: String in options:
		if GS.DEFAULTS.get(key) is bool:
			(options[key] as ShellOption).set_value_quiet(1 if bool(s.call(&"get_value", key)) else 0)
		elif GS.VOLUME_BUSES.has(key) or key == "vibration" or key == "road_vibration":
			(options[key] as ShellOption).set_value_quiet(int(s.call(&"get_value", key)))
	(options["handling"] as ShellOption).set_value_quiet(int(s.call(&"handling")))
	(options["rail_highlight"] as ShellOption).set_value_quiet(maxi(GrindSettings.CHOICES.find(str(s.call(&"rail_highlight"))), 0))


func show_tab(index: int) -> void:
	tab = posmod(index, TABS.size())
	for i: int in TABS.size():
		_pages[i].visible = i == tab
		_tab_buttons[i].set_pressed_no_signal(i == tab)
	var chain: Array = (_page_rows[tab] as Array).duplicate()
	chain.append(_back)
	ShellTheme.chain_focus(chain)
	if is_open():
		focus_first()


func _first_focus() -> Control:
	var rows: Array = _page_rows[tab]
	return rows[0] if not rows.is_empty() else _back


func _on_tab(direction: int) -> void:
	show_tab(tab + direction)


func _open_controls() -> void:
	if not controls_requested.get_connections().is_empty():
		controls_requested.emit()
		return
	if _controls_menu == null:
		_controls_menu = ControlsMenu.new()
		_controls_menu.name = "ControlsMenu"
		add_child(_controls_menu)
	cover_with(_controls_menu)
	_controls_menu.open()


func close() -> void:
	if _controls_menu != null and _controls_menu.is_open():
		_controls_menu.close()
	super.close()

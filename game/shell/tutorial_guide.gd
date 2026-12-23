class_name TutorialGuide
extends CanvasLayer
## Runs the riding tutorial on a TutorialMap: shows the current step of
## TutorialModel (title, one paragraph, the buttons as glyphs for the device
## in use, a progress bar), feeds the model the bike's state, puts the bike on
## each step's station, lights a beacon at the obstacle of the step, and ends
## with a card that offers the main menu, the server list or riding on.
##
## Every step can be skipped: Enter on the keyboard, or Pause, "Skip this
## step" on any device; "End tutorial" in the pause menu leaves at once. Either
## way the tutorial counts as done (GameSettings "tutorial_done"); it can be
## played again from the main menu's Help screen.

signal finished(choice: String)      ## "menu" | "multiplayer" | "ride" | "skipped"

const DONE_FLASH_S := 1.6

var model := TutorialModel.new()
var session: TutorialMap
var gameplay: MapGameplay
var end_card: EndCard

var _panel: PanelContainer
var _count: Label
var _title: Label
var _text: Label
var _bar: InputPromptBar
var _progress: ProgressBar
var _skip: InputPromptBar
var _done: Label
var _done_t := 0.0
var _beacon: MeshInstance3D
var _grind: Node
var _closed := false


## The last step: a real menu card (pointer free, game paused).
class EndCard extends ShellScreen:
	signal chosen(choice: String)
	var buttons: Array[Button] = []

	func _build() -> void:
		can_cancel = false
		var shade := ColorRect.new()
		shade.color = Color(0, 0, 0, 0.55)
		shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(shade)
		var center := CenterContainer.new()
		center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		center.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(center)
		var panel := ShellTheme.panel()
		panel.custom_minimum_size.x = 860
		center.add_child(panel)
		var col := VBoxContainer.new()
		col.add_theme_constant_override(&"separation", 14)
		panel.add_child(col)
		col.add_child(ShellTheme.label("TUTORIAL DONE", ShellTheme.FONT_BODY, ShellTheme.COL_FOCUS))
		var step: Dictionary = TutorialModel.STEPS[TutorialModel.index_of("lan")]
		col.add_child(ShellTheme.label(str(step.title), ShellTheme.FONT_HEAD))
		var text := ShellTheme.label(str(step.text), ShellTheme.FONT_BODY)
		text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		text.custom_minimum_size.x = 800
		col.add_child(text)
		var more := ShellTheme.label("Everything else - stances, air tricks, power maps, cameras - is under Help in the main menu and in the pause menu, and short hints appear while you ride.",
				ShellTheme.FONT_BODY, ShellTheme.COL_DIM)
		more.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		more.custom_minimum_size.x = 800
		col.add_child(more)
		for entry: Array in [["menu", "Main menu"], ["multiplayer", "Find a LAN game"], ["ride", "Keep riding here"]]:
			var id := str(entry[0])
			var b := ShellTheme.button(str(entry[1]), func() -> void: chosen.emit(id), 56)
			b.mouse_entered.connect(func() -> void: b.grab_focus())
			col.add_child(b)
			buttons.append(b)
		ShellTheme.chain_focus(buttons)
		col.add_child(make_prompts([["move", "Choose"], ["accept", "Select"]]))

	func _first_focus() -> Control:
		return buttons[0]


func _ready() -> void:
	layer = 45
	process_mode = Node.PROCESS_MODE_ALWAYS
	_panel = PanelContainer.new()
	var box := ShellTheme.box(Color(0.05, 0.06, 0.08, 0.82), 10, 16)
	box.border_color = ShellTheme.COL_FOCUS
	box.border_width_top = 3
	_panel.add_theme_stylebox_override(&"panel", box)
	_panel.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_panel.grow_horizontal = Control.GROW_DIRECTION_BOTH
	_panel.position.y = 62
	_panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_panel)
	var col := VBoxContainer.new()
	col.add_theme_constant_override(&"separation", 8)
	col.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_panel.add_child(col)
	var head := HBoxContainer.new()
	head.add_theme_constant_override(&"separation", 18)
	col.add_child(head)
	_count = ShellTheme.label("", ShellTheme.FONT_BODY, ShellTheme.COL_FOCUS)
	head.add_child(_count)
	_title = ShellTheme.label("", ShellTheme.FONT_ROW)
	head.add_child(_title)
	_text = ShellTheme.label("", ShellTheme.FONT_BODY)
	_text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_text.custom_minimum_size.x = 860
	col.add_child(_text)
	_bar = InputPromptBar.new()
	_bar.glyph_height = 34.0
	col.add_child(_bar)
	_progress = ProgressBar.new()
	_progress.min_value = 0.0
	_progress.max_value = 1.0
	_progress.show_percentage = false
	_progress.custom_minimum_size.y = 8
	_progress.add_theme_stylebox_override(&"background", ShellTheme.box(Color(1, 1, 1, 0.12), 4, 0))
	_progress.add_theme_stylebox_override(&"fill", ShellTheme.box(ShellTheme.COL_GOOD, 4, 0))
	col.add_child(_progress)
	_skip = InputPromptBar.new()
	_skip.glyph_height = 28.0
	_skip.modulate.a = 0.9
	col.add_child(_skip)
	_done = ShellTheme.label("", ShellTheme.FONT_HEAD, ShellTheme.COL_GOOD, HORIZONTAL_ALIGNMENT_CENTER)
	_done.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_done.offset_left = -500
	_done.offset_right = 500
	_done.offset_top = 330
	_done.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.85))
	_done.add_theme_constant_override(&"outline_size", 8)
	add_child(_done)
	end_card = EndCard.new()
	end_card.name = "EndCard"
	add_child(end_card)
	end_card.chosen.connect(_on_end_choice)
	var mgr := InputHub.manager()
	if mgr != null:
		mgr.connect(&"device_changed", func(_d: int) -> void: _fill_skip())
	_fill_skip()


func setup(p_session: TutorialMap, p_gameplay: MapGameplay, start_step := 0) -> void:
	session = p_session
	gameplay = p_gameplay
	_build_beacon()
	var hints: Variant = gameplay.get_meta(&"ride_hints") if gameplay.has_meta(&"ride_hints") else null
	if hints is RideHints:
		(hints as RideHints).suppressed = true
	var controls := gameplay.ride_controls
	if controls != null:
		controls.ride_prompt_time = 0.0              # the guide shows the buttons of each step
		if controls.prompts != null:
			controls.prompts.visible = false
		controls.pause_menu.has_tutorial = true
		controls.pause_menu.tutorial_skip_step.connect(func() -> void:
			controls.resume()
			skip_step())
		controls.pause_menu.tutorial_end.connect(func() -> void:
			controls.resume()
			end_tutorial("skipped"))
	model.step_changed.connect(_on_step_changed)
	model.start(start_step)


func skip_step() -> void:
	if not _closed and not end_card.is_open():
		model.skip_step()


## Leaves the tutorial: marks it done and acts on `choice` ("menu",
## "multiplayer", "ride", "skipped" = back to the menu).
func end_tutorial(choice: String) -> void:
	if _closed:
		return
	_closed = true
	model.finish()
	var settings := get_node_or_null(^"/root/GameSettings")
	if settings != null:
		settings.call(&"set_value", "tutorial_done", true)
	if end_card.is_open():
		end_card.close()
	get_tree().paused = false
	_panel.visible = false
	if _beacon != null:
		_beacon.visible = false
	var controls := gameplay.ride_controls if gameplay != null else null
	if controls != null:
		controls.pause_menu.has_tutorial = false
	finished.emit(choice)
	if choice == "ride":
		# Back on the rider's own bike, where the lent one stands.
		if session.use_bike("own"):
			session.reset_bike(session.upright_here())
		var hints: Variant = gameplay.get_meta(&"ride_hints") if gameplay.has_meta(&"ride_hints") else null
		if hints is RideHints:
			(hints as RideHints).suppressed = false
		return
	Shell.menu_request = "multiplayer" if choice == "multiplayer" else ""
	Shell.return_to_menu(get_tree())


func _on_end_choice(choice: String) -> void:
	end_tutorial(choice)


func _fill_skip() -> void:
	if _skip == null:
		return
	if InputHub.is_kbm():
		_skip.set_prompts([[{"kind": "key", "text": "Enter"}, "Skip this step"], [&"reset_to_spawn", "Back to the start of the step"], [&"pause", "Pause, end tutorial"]])
	else:
		_skip.set_prompts([[&"pause", "Pause: skip this step, end tutorial"], [&"reset_bike", "Get back on"]])


func _on_step_changed(index: int) -> void:
	var step := model.step()
	if index > 0 and not _closed:
		_done.text = "%s  -  done" % str(TutorialModel.STEPS[index - 1].title).to_upper()
		_done_t = DONE_FLASH_S
		ShellTheme.sound(&"accept")
	_count.text = "TUTORIAL  %d / %d" % [index + 1, TutorialModel.step_count()]
	_title.text = str(step.title).to_upper()
	_text.text = str(step.text)
	_bar.set_prompts(step.prompts)
	_panel.reset_size()
	if session == null:
		return
	var station_id := str(step.station)
	var swapped := not str(step.bike).is_empty() and session.use_bike(str(step.bike))
	if swapped and station_id.is_empty():
		session.reset_bike(session.upright_here())       # a new bike needs a reset where it stands
	if not station_id.is_empty():
		session.spawn_transform = session._spawn_on_ground(session.station(station_id))
		session.reset_bike(session.spawn_transform)
	var at := session.beacon_point(str(step.id))
	if _beacon != null:
		_beacon.visible = at != Vector3.INF
		if _beacon.visible:
			_beacon.position = at + Vector3(0.0, 9.0, 0.0)
	if str(step.id) == "lan":
		_panel.visible = false
		get_tree().paused = true
		end_card.open()


func _build_beacon() -> void:
	var mesh := CylinderMesh.new()
	mesh.top_radius = 0.35
	mesh.bottom_radius = 0.35
	mesh.height = 12.0
	mesh.radial_segments = 12
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.albedo_color = Color(ShellTheme.COL_FOCUS, 0.35)
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	_beacon = MeshInstance3D.new()
	_beacon.name = "TutorialBeacon"
	_beacon.mesh = mesh
	_beacon.material_override = mat
	_beacon.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	_beacon.visible = false
	session.world.add_child(_beacon)


func _unhandled_input(event: InputEvent) -> void:
	if _closed or end_card.is_open() or get_tree().paused or not event.is_pressed() or event.is_echo():
		return
	if event is InputEventKey and ((event as InputEventKey).physical_keycode == KEY_ENTER or (event as InputEventKey).physical_keycode == KEY_KP_ENTER):
		get_viewport().set_input_as_handled()
		skip_step()


func _process(delta: float) -> void:
	if _done_t > 0.0:
		_done_t -= delta
		_done.modulate.a = clampf(_done_t / 0.5, 0.0, 1.0)
		if _done_t <= 0.0:
			_done.text = ""
	if _closed:
		return
	var paused := get_tree().paused
	# Hidden under the pause menu and the garage (which fills the screen; the panel would show through it).
	_panel.visible = not end_card.is_open() and not paused
	_progress.value = model.progress()


func _physics_process(delta: float) -> void:
	if _closed or session == null or session.bike == null or end_card.is_open():
		return
	var garage_open: bool = gameplay.garage_menu != null and gameplay.garage_menu.is_open()
	if get_tree().paused and not garage_open and model.step_id() != "garage":
		return
	model.update(delta, state(garage_open))


## The bike's state as TutorialModel.update() wants it.
func state(garage_open := false) -> Dictionary:
	var t: Dictionary = session.bike.get_telemetry()
	if _grind == null or not is_instance_valid(_grind):
		_grind = session.bike.get_node_or_null(^"GrindController")
	var confirm := false
	for action: StringName in [&"power_map_up", &"power_map_down", &"power_map_cycle"]:
		if InputMap.has_action(action) and Input.is_action_just_pressed(action):
			confirm = true
	return {
		"speed": float(t.get("speed", 0.0)), "front_grounded": bool(t.get("front_grounded", true)),
		"rear_grounded": bool(t.get("rear_grounded", true)), "pitch": float(t.get("pitch_angle", 0.0)),
		"yaw_rate": float(t.get("yaw_rate", 0.0)), "crashed": bool(t.get("crashed", false)),
		"grinding": _grind != null and bool(_grind.call(&"is_grinding")),
		"garage_open": garage_open, "confirm": confirm, "power_map": int(t.get("power_map", 3)),
		"map_count": (session.bike.get_meta(&"garage_flags", {}) as Dictionary).get(&"power_maps", [3]).size(),
	}

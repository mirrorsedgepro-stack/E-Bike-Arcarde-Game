extends SceneTree
## Regenerates the [input] section of project.godot.
##
##   godot --headless --path game -s res://tools/gen_input_map.gd
##
## Controller bindings use Godot's SDL-normalised layout, so the same entry
## covers DualSense (Cross / R2 / L1 / Share ...) and Xbox (A / RT / LB / View).
## Players can rebind at runtime through InputMap; this file is only the default.

const AXIS_DEADZONE := 0.1   # coarse gate; RiderInput applies the real deadzone/curve


func _initialize() -> void:
	# Controller defaults. Keyboard + mouse defaults are NOT listed here: they
	# come from InputBindings.ACTIONS (input/input_bindings.gd), the one table
	# the remap screen, the docs and this generator share.
	var actions := {
		"steer_left": [_axis(JOY_AXIS_LEFT_X, -1.0)],
		"steer_right": [_axis(JOY_AXIS_LEFT_X, 1.0)],
		"throttle": [_axis(JOY_AXIS_TRIGGER_RIGHT, 1.0)],
		"front_brake": [_axis(JOY_AXIS_TRIGGER_LEFT, 1.0)],
		"rear_brake": [_button(JOY_BUTTON_LEFT_SHOULDER)],
		"body_left": [_axis(JOY_AXIS_RIGHT_X, -1.0)],
		"body_right": [_axis(JOY_AXIS_RIGHT_X, 1.0)],
		"body_fore": [_axis(JOY_AXIS_RIGHT_Y, -1.0)],
		"body_back": [_axis(JOY_AXIS_RIGHT_Y, 1.0)],
		"crouch": [_button(JOY_BUTTON_A)],
		"stunt_modifier": [_button(JOY_BUTTON_RIGHT_SHOULDER)],
		# Tricks: only read while stunt_modifier is held (see input/rider_input.gd),
		# so they may share buttons with crouch and the right stick.
		# Cross / A, Square / X, Circle / B, Triangle / Y.
		"trick_one_footer": [_button(JOY_BUTTON_A)],
		"trick_no_footer": [_button(JOY_BUTTON_X)],
		"trick_can_can": [_button(JOY_BUTTON_B)],
		"trick_nac_nac": [_button(JOY_BUTTON_Y)],
		# Right stick up / down / sideways.
		"trick_superman": [_axis(JOY_AXIS_RIGHT_Y, -1.0)],
		"trick_seat_grab": [_axis(JOY_AXIS_RIGHT_Y, 1.0)],
		"trick_heel_clicker": [_axis(JOY_AXIS_RIGHT_X, -1.0), _axis(JOY_AXIS_RIGHT_X, 1.0)],
		# Same stick axis as the heel clicker: on the ground it is leg-out.
		"leg_out_left": [_axis(JOY_AXIS_RIGHT_X, -1.0)],
		"leg_out_right": [_axis(JOY_AXIS_RIGHT_X, 1.0)],
		"power_map_up": [_button(JOY_BUTTON_DPAD_UP)],
		"power_map_down": [_button(JOY_BUTTON_DPAD_DOWN)],
		"regen_up": [_button(JOY_BUTTON_DPAD_RIGHT)],
		"regen_down": [_button(JOY_BUTTON_DPAD_LEFT)],
		# View; touchpad click on pads that have one.
		"reset_bike": [_button(JOY_BUTTON_BACK), _button(JOY_BUTTON_TOUCHPAD)],
		"look_back": [_button(JOY_BUTTON_RIGHT_STICK)],
		"reset_to_spawn": [],
		# L3: Triangle / Y is a trick button while the stunt modifier is held.
		"next_bike": [_button(JOY_BUTTON_LEFT_STICK)],
		"pause": [_button(JOY_BUTTON_START)],
		# Share / mic button where the pad has one.
		"open_garage": [_button(JOY_BUTTON_MISC1)],
		"debug_overlay": [],
	}
	for a: Dictionary in InputBindings.ACTIONS:
		var id := String(a.id)
		var events: Array = actions.get(id, [])
		if not actions.has(id):
			events.append_array(InputBindings.pad_events(a))
		for spec: String in a.keys:
			var ev := InputBindings.spec_to_event(spec)
			if ev is InputEventKey:
				(ev as InputEventKey).device = -1
			elif ev is InputEventMouseButton:
				(ev as InputEventMouseButton).device = -1
			if ev != null:
				events.append(ev)
		actions[id] = events
	for action: String in actions:
		ProjectSettings.set_setting("input/" + action, {
			"deadzone": AXIS_DEADZONE,
			"events": actions[action],
		})
	var err := ProjectSettings.save()
	print("input map written: ", actions.size(), " actions, err=", err)
	quit(0 if err == OK else 1)


func _key(keycode: Key) -> InputEventKey:
	var ev := InputEventKey.new()
	ev.physical_keycode = keycode
	return ev


func _button(button: JoyButton) -> InputEventJoypadButton:
	var ev := InputEventJoypadButton.new()
	ev.device = -1
	ev.button_index = button
	return ev


func _axis(axis: JoyAxis, value: float) -> InputEventJoypadMotion:
	var ev := InputEventJoypadMotion.new()
	ev.device = -1
	ev.axis = axis
	ev.axis_value = value
	return ev

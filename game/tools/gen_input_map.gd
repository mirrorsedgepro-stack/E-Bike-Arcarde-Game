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
	var actions := {
		"steer_left": [_axis(JOY_AXIS_LEFT_X, -1.0), _key(KEY_A), _key(KEY_LEFT)],
		"steer_right": [_axis(JOY_AXIS_LEFT_X, 1.0), _key(KEY_D), _key(KEY_RIGHT)],
		"throttle": [_axis(JOY_AXIS_TRIGGER_RIGHT, 1.0), _key(KEY_W), _key(KEY_UP)],
		"front_brake": [_axis(JOY_AXIS_TRIGGER_LEFT, 1.0), _key(KEY_S), _key(KEY_DOWN)],
		"rear_brake": [_button(JOY_BUTTON_LEFT_SHOULDER), _key(KEY_SPACE)],
		"body_left": [_axis(JOY_AXIS_RIGHT_X, -1.0), _key(KEY_J)],
		"body_right": [_axis(JOY_AXIS_RIGHT_X, 1.0), _key(KEY_L)],
		"body_fore": [_axis(JOY_AXIS_RIGHT_Y, -1.0), _key(KEY_I)],
		"body_back": [_axis(JOY_AXIS_RIGHT_Y, 1.0), _key(KEY_K)],
		"crouch": [_button(JOY_BUTTON_A), _key(KEY_SHIFT)],
		"stunt_modifier": [_button(JOY_BUTTON_RIGHT_SHOULDER), _key(KEY_CTRL)],
		# Tricks: only read while stunt_modifier is held (see input/rider_input.gd),
		# so they may share buttons with crouch and the right stick.
		# Cross / A, Square / X, Circle / B, Triangle / Y.
		"trick_one_footer": [_button(JOY_BUTTON_A), _key(KEY_1)],
		"trick_no_footer": [_button(JOY_BUTTON_X), _key(KEY_2)],
		"trick_can_can": [_button(JOY_BUTTON_B), _key(KEY_3)],
		"trick_nac_nac": [_button(JOY_BUTTON_Y), _key(KEY_4)],
		# Right stick up / down / sideways.
		"trick_superman": [_axis(JOY_AXIS_RIGHT_Y, -1.0), _key(KEY_5)],
		"trick_seat_grab": [_axis(JOY_AXIS_RIGHT_Y, 1.0), _key(KEY_6)],
		"trick_heel_clicker": [_axis(JOY_AXIS_RIGHT_X, -1.0), _axis(JOY_AXIS_RIGHT_X, 1.0), _key(KEY_7)],
		# Same stick axis as the heel clicker: on the ground it is leg-out.
		"leg_out_left": [_axis(JOY_AXIS_RIGHT_X, -1.0), _key(KEY_Z)],
		"leg_out_right": [_axis(JOY_AXIS_RIGHT_X, 1.0), _key(KEY_X)],
		"power_map_up": [_button(JOY_BUTTON_DPAD_UP), _key(KEY_E)],
		"power_map_down": [_button(JOY_BUTTON_DPAD_DOWN), _key(KEY_Q)],
		"regen_up": [_button(JOY_BUTTON_DPAD_RIGHT), _key(KEY_BRACKETRIGHT)],
		"regen_down": [_button(JOY_BUTTON_DPAD_LEFT), _key(KEY_BRACKETLEFT)],
		# View on Xbox; touchpad click (and Share) on DualSense.
		"reset_bike": [_button(JOY_BUTTON_BACK), _button(JOY_BUTTON_TOUCHPAD), _key(KEY_R)],
		"look_back": [_button(JOY_BUTTON_RIGHT_STICK), _key(KEY_C)],
		"reset_to_spawn": [_key(KEY_BACKSPACE)],
		# L3: Triangle / Y is a trick button while the stunt modifier is held.
		"next_bike": [_button(JOY_BUTTON_LEFT_STICK), _key(KEY_TAB)],
		"pause": [_button(JOY_BUTTON_START), _key(KEY_ESCAPE)],
		# Share / mic button where the pad has one; G on the keyboard.
		"open_garage": [_button(JOY_BUTTON_MISC1), _key(KEY_G)],
		"debug_overlay": [_key(KEY_F3)],
	}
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

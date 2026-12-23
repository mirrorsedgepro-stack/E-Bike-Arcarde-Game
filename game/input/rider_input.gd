class_name RiderInput
extends Node
## Samples the input actions once per physics tick and feeds the bike.
##
## Actions (see project.godot [input], regenerate with tools/gen_input_map.gd):
##   steer_left/right, throttle, front_brake, rear_brake, body_left/right,
##   body_fore/back, crouch, stunt_modifier, power_map_up/down, regen_up/down,
##   trick_one_footer/no_footer/can_can/nac_nac/superman/seat_grab/heel_clicker,
##   leg_out_left/right.
## All of them are ordinary InputMap actions, so rebinding is
## InputMap.action_erase_events() + InputMap.action_add_event() at runtime.
##
## Tricks (stunt layer): while `stunt_modifier` (R1 / RB, Ctrl) is held
##   * the right stick and the crouch button stop feeding the bike (body
##     weight returns to centre, no blend) - they select tricks instead;
##   * a trick action pressed (button, or stick pushed past
##     `trick_press_threshold`) calls request_trick(id, mirror) on the node in
##     group "player_rider"; releasing it or the modifier calls
##     release_trick(). `mirror` (left-hand variant) = steering held left;
##   * leg_out_left / leg_out_right call set_manual_leg_out(-1 / +1) while
##     the bike is on the ground. They share the stick's X axis with
##     trick_heel_clicker: sideways on the ground = leg out, in the air =
##     heel clicker.
## The press must happen while the modifier is down (holding crouch and then
## pressing the modifier does not start a trick). Everything is duck-typed:
## with no rider rig in the scene the trick layer does nothing.
##
## Sticks: radial deadzone, then a power curve (finer control around centre).
## Keyboard: digital keys are slewed toward their target so a tap is a small
## input and a hold ramps to full.

@export var bike_path: NodePath
@export var enabled := true

@export_group("Controller")
@export_range(0.0, 0.5, 0.01) var stick_deadzone := 0.12
@export_range(0.0, 0.3, 0.01) var trigger_deadzone := 0.04
## Exponent applied to stick deflection after the deadzone (1 = linear).
@export_range(1.0, 3.0, 0.05) var steer_curve := 1.6
@export_range(1.0, 3.0, 0.05) var body_curve := 1.3
@export_range(1.0, 3.0, 0.05) var throttle_curve := 1.25
@export_range(1.0, 3.0, 0.05) var brake_curve := 1.4
## L1 / LB is a digital button: ramp it so the rear brake is not an on/off switch.
@export var rear_brake_attack_s := 0.12
@export var rear_brake_release_s := 0.08

@export_group("Keyboard")
## Units per second the digital inputs ramp at.
@export var key_steer_rate := 3.5
@export var key_steer_return_rate := 7.0
@export var key_pedal_rate := 5.0
@export var key_body_rate := 6.0

@export_group("Tricks")
@export var tricks_enabled := true
## Rider rig to talk to. Empty = first node in group "player_rider".
@export var rider_path: NodePath
## Raw action strength that counts as "pressed" / "released" (stick flicks).
@export_range(0.1, 1.0, 0.01) var trick_press_threshold := 0.6
@export_range(0.05, 0.9, 0.01) var trick_release_threshold := 0.35
## Steering beyond this (left) picks the left-hand variant of a trick.
@export_range(0.0, 1.0, 0.01) var trick_mirror_steer := 0.25

signal trick_requested(id: StringName, mirror: bool)
signal trick_released

const TRICK_ACTIONS: Array[StringName] = [
	&"trick_one_footer", &"trick_no_footer", &"trick_can_can", &"trick_nac_nac",
	&"trick_superman", &"trick_seat_grab", &"trick_heel_clicker",
]
const TRICK_IDS: Array[StringName] = [
	&"one_footer", &"no_footer", &"can_can", &"nac_nac",
	&"superman", &"seat_grab", &"heel_clicker",
]
const TRICK_HEEL_CLICKER := 6
const LEG_OUT_LEFT := &"leg_out_left"
const LEG_OUT_RIGHT := &"leg_out_right"

## True while R1 / RB is held: the stunt layer owns the right stick and face buttons.
var stunt_modifier := false

var _rider: Node
var _rider_poll := 0
var _trick_actions_ok := false
var _trick_down: PackedByteArray = [0, 0, 0, 0, 0, 0, 0]
var _leg_left_down := false
var _leg_right_down := false
var _active_trick := -1
var _leg_out_sent := 0.0

var _bike: EBikeBody3D
var _keyboard := false
var _steer := 0.0
var _throttle := 0.0
var _front_brake := 0.0
var _rear_brake := 0.0
var _body := Vector2.ZERO
var _crouch := 0.0


func _ready() -> void:
	_bike = get_node_or_null(bike_path) as EBikeBody3D
	if _bike == null:
		_bike = get_tree().get_first_node_in_group(&"player_bike") as EBikeBody3D
	_trick_actions_ok = InputMap.has_action(LEG_OUT_LEFT) and InputMap.has_action(LEG_OUT_RIGHT)
	for action in TRICK_ACTIONS:
		_trick_actions_ok = _trick_actions_ok and InputMap.has_action(action)
	if not _trick_actions_ok:
		push_warning("RiderInput: trick actions missing from the InputMap (run tools/gen_input_map.gd); tricks disabled")


func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		_keyboard = true
	elif event is InputEventJoypadButton:
		_keyboard = false
	elif event is InputEventJoypadMotion and absf(event.axis_value) > 0.5:
		_keyboard = false


func _physics_process(delta: float) -> void:
	if not enabled or _bike == null:
		_drop_tricks()
		return

	stunt_modifier = Input.is_action_pressed(&"stunt_modifier")
	var steer_raw := _raw_axis(&"steer_left", &"steer_right")
	var body_raw := Vector2(_raw_axis(&"body_left", &"body_right"), _raw_axis(&"body_back", &"body_fore"))
	var throttle_raw := Input.get_action_raw_strength(&"throttle")
	var front_raw := Input.get_action_raw_strength(&"front_brake")
	var rear_raw := Input.get_action_raw_strength(&"rear_brake")
	var crouch_raw := Input.get_action_raw_strength(&"crouch")
	if stunt_modifier:
		# The stunt layer owns the right stick and the face buttons.
		body_raw = Vector2.ZERO
		crouch_raw = 0.0

	if _keyboard:
		var steer_rate := key_steer_rate if absf(steer_raw) > 0.0 else key_steer_return_rate
		_steer = move_toward(_steer, steer_raw, steer_rate * delta)
		_throttle = move_toward(_throttle, throttle_raw, key_pedal_rate * delta)
		_front_brake = move_toward(_front_brake, front_raw, key_pedal_rate * delta)
		_rear_brake = move_toward(_rear_brake, rear_raw, key_pedal_rate * delta)
		_body = _body.move_toward(body_raw, key_body_rate * delta)
		_crouch = move_toward(_crouch, crouch_raw, key_body_rate * delta)
	else:
		_steer = _shape(steer_raw, stick_deadzone, steer_curve)
		_throttle = _shape(throttle_raw, trigger_deadzone, throttle_curve)
		_front_brake = _shape(front_raw, trigger_deadzone, brake_curve)
		var ramp := rear_brake_attack_s if rear_raw > _rear_brake else rear_brake_release_s
		_rear_brake = move_toward(_rear_brake, rear_raw, delta / maxf(ramp, 0.001))
		_body = _shape_radial(body_raw, stick_deadzone, body_curve)
		_crouch = crouch_raw

	if _trick_actions_ok:
		_update_tricks()

	if Input.is_action_just_pressed(&"power_map_up"):
		_bike.power_map = mini(_bike.power_map + 1, EBikeBody3D.POWER_MAP_COUNT - 1) as EBikeBody3D.PowerMapMode
	if Input.is_action_just_pressed(&"power_map_down"):
		_bike.power_map = maxi(_bike.power_map - 1, 0) as EBikeBody3D.PowerMapMode
	if Input.is_action_just_pressed(&"regen_up"):
		_bike.regen_level = mini(_bike.regen_level + 1, 3)
	if Input.is_action_just_pressed(&"regen_down"):
		_bike.regen_level = maxi(_bike.regen_level - 1, 0)

	_bike.set_input(_steer, _throttle, _front_brake, _rear_brake, _body.x, _body.y, _crouch)


## The trick currently requested by the player (&"" = none).
func get_requested_trick() -> StringName:
	return TRICK_IDS[_active_trick] if _active_trick >= 0 else &""


func _update_tricks() -> void:
	var rider := _find_rider()
	var press := trick_press_threshold
	var release := trick_release_threshold
	var pressed := -1
	for i in TRICK_ACTIONS.size():
		var was := _trick_down[i] != 0
		var down := Input.get_action_raw_strength(TRICK_ACTIONS[i]) > (release if was else press)
		_trick_down[i] = 1 if down else 0
		if down and not was:
			pressed = i
	_leg_left_down = Input.get_action_raw_strength(LEG_OUT_LEFT) > (release if _leg_left_down else press)
	_leg_right_down = Input.get_action_raw_strength(LEG_OUT_RIGHT) > (release if _leg_right_down else press)

	var active := stunt_modifier and tricks_enabled
	var airborne: bool = rider != null and rider.has_method(&"is_airborne") and rider.is_airborne()
	# Stick sideways on the ground means leg-out, not a heel clicker.
	if pressed == TRICK_HEEL_CLICKER and (_leg_left_down or _leg_right_down) and not airborne:
		pressed = -1

	if active and pressed >= 0:
		_active_trick = pressed
		var mirror := _steer < -trick_mirror_steer
		if rider != null and rider.has_method(&"request_trick"):
			rider.request_trick(TRICK_IDS[pressed], mirror)
		trick_requested.emit(TRICK_IDS[pressed], mirror)
	elif _active_trick >= 0 and (not active or _trick_down[_active_trick] == 0):
		_release_trick(rider)

	var leg := 0.0
	if active and not airborne:
		leg = float(_leg_right_down) - float(_leg_left_down)
	if leg != _leg_out_sent:
		_leg_out_sent = leg
		if rider != null and rider.has_method(&"set_manual_leg_out"):
			rider.set_manual_leg_out(leg)


func _release_trick(rider: Node) -> void:
	_active_trick = -1
	if rider != null and rider.has_method(&"release_trick"):
		rider.release_trick()
	trick_released.emit()


## Input disabled / no bike: let go of anything the stunt layer was holding.
func _drop_tricks() -> void:
	if _active_trick < 0 and _leg_out_sent == 0.0:
		return
	var rider := _find_rider()
	if _active_trick >= 0:
		_release_trick(rider)
	if _leg_out_sent != 0.0:
		_leg_out_sent = 0.0
		if rider != null and rider.has_method(&"set_manual_leg_out"):
			rider.set_manual_leg_out(0.0)


func _find_rider() -> Node:
	if _rider != null and is_instance_valid(_rider) and _rider.is_inside_tree():
		return _rider
	_rider = null
	_rider_poll -= 1
	if _rider_poll <= 0:
		_rider_poll = 30
		_rider = get_node_or_null(rider_path) if not rider_path.is_empty() else null
		if _rider == null:
			for node in get_tree().get_nodes_in_group(&"player_rider"):
				if not node.is_queued_for_deletion():
					_rider = node
					break
	return _rider


func _raw_axis(negative: StringName, positive: StringName) -> float:
	return Input.get_action_raw_strength(positive) - Input.get_action_raw_strength(negative)


## Deadzone, rescale to 0..1, power curve; sign preserved.
static func _shape(value: float, deadzone: float, curve: float) -> float:
	var mag := absf(value)
	if mag <= deadzone:
		return 0.0
	mag = minf((mag - deadzone) / (1.0 - deadzone), 1.0)
	return signf(value) * pow(mag, curve)


static func _shape_radial(value: Vector2, deadzone: float, curve: float) -> Vector2:
	var mag := value.length()
	if mag <= deadzone:
		return Vector2.ZERO
	var shaped := pow(minf((mag - deadzone) / (1.0 - deadzone), 1.0), curve)
	return value / mag * shaped

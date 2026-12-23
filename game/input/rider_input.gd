class_name RiderInput
extends Node
## Samples the input actions once per physics tick and feeds the bike.
##
## Actions (see project.godot [input], regenerate with tools/gen_input_map.gd):
##   steer_left/right, throttle, front_brake, rear_brake, body_left/right,
##   body_fore/back, crouch, stunt_modifier, power_map_up/down, regen_up/down.
## All of them are ordinary InputMap actions, so rebinding is
## InputMap.action_erase_events() + InputMap.action_add_event() at runtime.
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

## Reserved for Phase 2 (stunt layer); sampled here so there is one input path.
var stunt_modifier := false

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


func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		_keyboard = true
	elif event is InputEventJoypadButton:
		_keyboard = false
	elif event is InputEventJoypadMotion and absf(event.axis_value) > 0.5:
		_keyboard = false


func _physics_process(delta: float) -> void:
	if not enabled or _bike == null:
		return

	var steer_raw := _raw_axis(&"steer_left", &"steer_right")
	var body_raw := Vector2(_raw_axis(&"body_left", &"body_right"), _raw_axis(&"body_back", &"body_fore"))
	var throttle_raw := Input.get_action_raw_strength(&"throttle")
	var front_raw := Input.get_action_raw_strength(&"front_brake")
	var rear_raw := Input.get_action_raw_strength(&"rear_brake")
	var crouch_raw := Input.get_action_raw_strength(&"crouch")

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

	stunt_modifier = Input.is_action_pressed(&"stunt_modifier")

	if Input.is_action_just_pressed(&"power_map_up"):
		_bike.power_map = mini(_bike.power_map + 1, EBikeBody3D.POWER_MAP_COUNT - 1) as EBikeBody3D.PowerMapMode
	if Input.is_action_just_pressed(&"power_map_down"):
		_bike.power_map = maxi(_bike.power_map - 1, 0) as EBikeBody3D.PowerMapMode
	if Input.is_action_just_pressed(&"regen_up"):
		_bike.regen_level = mini(_bike.regen_level + 1, 3)
	if Input.is_action_just_pressed(&"regen_down"):
		_bike.regen_level = maxi(_bike.regen_level - 1, 0)

	_bike.set_input(_steer, _throttle, _front_brake, _rear_brake, _body.x, _body.y, _crouch)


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

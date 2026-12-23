extends Node
## Scripted 30 s demo reel: surface lane, assisted wheelie, kicker jump.
## Record it with scripts/record_demo.sh (Godot movie-maker mode), or run
## headless with `-- --check` to print what happened without rendering.

const SEGMENT := 10.0
const TOTAL := 30.0

var _testbed: Node3D
var _bike: Node3D
var _t := 0.0
var _segment := -1
var _seg_t := 0.0
var _check := false
var _max_pitch := 0.0
var _max_air := 0.0
var _max_speed := 0.0
var _crashes := 0


func _ready() -> void:
	_check = OS.get_cmdline_user_args().has("--check")
	_testbed = (load("res://testbed/testbed.tscn") as PackedScene).instantiate()
	add_child(_testbed)
	_bike = _testbed.bike
	_testbed.rider_input.enabled = false
	if _testbed.get(&"handling") != null:
		_testbed.handling.release()             # the reel sets the assists it needs per segment
	_bike.crashed.connect(_on_crashed)


func _on_crashed(reason: int) -> void:
	_crashes += 1
	if _check:
		print("crash: segment %d at %.2f s, reason %d, speed %.0f km/h, z %.0f"
				% [_segment, _seg_t, reason, _bike.linear_velocity.length() * 3.6, _bike.global_position.z])


func _start_segment(index: int) -> void:
	_segment = index
	_seg_t = 0.0
	var preset: int = [1, 3, 2][index]          # light e-moto, apex, 20 kW
	var lane_x: float = [0.0, -20.0, -70.0][index]
	var caption: String = [
		"SURFACE LANE  -  6 kW light e-moto",
		"WHEELIE STRIP  -  60 kW apex bike",
		"KICKER  -  20 kW e-moto",
	][index]
	_bike.preset = preset
	_bike.rebuild()
	if index == 1:
		_bike.set_spec({"assist": {"wheelie_assist": 1.0}})
	_bike.power_map = 2 if index == 1 else 1
	var height: float = _bike.get_spec().geo.com_height + 0.03
	_testbed.reset_bike(Transform3D(Basis.IDENTITY, Vector3(lane_x, height, 0.0)))
	_testbed.hud.refresh_bike_name()
	_testbed.hud.message = caption


func _physics_process(delta: float) -> void:
	var index := mini(int(_t / SEGMENT), 2)
	if index != _segment:
		_start_segment(index)
	_t += delta
	_seg_t += delta

	var tel: Dictionary = _bike.get_telemetry()
	var lane_x: float = [0.0, -20.0, -70.0][_segment]
	var steer := clampf((lane_x - _bike.global_position.x) * 0.08, -0.3, 0.3)
	var throttle := 0.0
	var front := 0.0
	var body_fore := 0.0
	match _segment:
		0:
			throttle = 1.0 if _seg_t > 0.6 else 0.0
		1:
			if _seg_t > 0.6:
				throttle = 0.55 if _seg_t < 1.6 else 1.0
			if _seg_t > 1.6:
				body_fore = -1.0
		2:
			var landed: bool = _bike.global_position.z < -90.0 and not tel.airborne
			# Hold ~45 km/h so the jump lands on the down-slope, not past it.
			var want: float = 0.85 if tel.speed < 12.5 else 0.12
			throttle = 0.0 if landed else (want if _seg_t > 0.5 else 0.0)
			front = 0.35 if landed else 0.0
	if _seg_t > 3.0:
		_testbed.hud.message = ""
	_bike.set_input(steer, throttle, front, 0.0, 0.0, body_fore, 0.0)

	_max_pitch = maxf(_max_pitch, rad_to_deg(tel.pitch_angle))
	_max_air = maxf(_max_air, tel.air_time)
	_max_speed = maxf(_max_speed, tel.speed * 3.6)
	if _t >= TOTAL:
		if _check:
			print("demo reel: max speed %.0f km/h, max pitch %.0f deg, max air %.2f s, crashes %d"
					% [_max_speed, _max_pitch, _max_air, _crashes])
		get_tree().quit(0)

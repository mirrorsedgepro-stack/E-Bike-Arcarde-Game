class_name ChaseCamera
extends Camera3D
## The bike camera rig. Six views (cycle with `camera_cycle`: C / pad Y):
##   Chase         smoothed follow along the heading the bike is travelling in
##   Far           the same, further back and higher
##   Low Wheelie   low behind the rear wheel, looking up the bike
##   Helmet        the rider's eyes (follows lean and pitch)
##   Handlebar     over the bars
##   Side          level with the bike, from its right
## plus free-look (mouse, or hold R3 and push the right stick) that springs
## back behind the bike `freelook_return_s` after the input goes idle, the
## look-back button, and a photo / drone free camera (enter_drone()).
##
## Helmet view and the rider's head: the camera sits at the centre of the head
## (RiderRig.get_bone_position(HEAD) when a rider rig is on the bike, a fixed
## point otherwise) with the near plane pushed out to `helmet_near`, so the
## head and helmet shell are clipped while arms, bars and the front of the
## bike stay in view. Nothing on the rider is hidden or re-layered.
##
## The chase views follow the heading (not lean or pitch) and widen the FOV
## with speed, as before; `distance`, `height`, ... are the Chase view.
##
## Follow: the camera sits at its place behind the bike minus the bike's
## low-passed velocity times a lag (`1 / position_stiffness` s). That is the
## usual "lerp toward the target" chase camera written in closed form: the
## distance it hangs back depends on the speed only, not on the frame rate
## (the lerp was 23 cm closer at 30 fps than at 144 fps at 70 km/h) and a
## single long frame does not pop it. The velocity is the bike's, interpolated
## between physics ticks like its transform.
##
## Player settings (Controls menu, InputBindings.settings): `camera_fov`
## (base_fov; max_fov keeps its distance above it), `camera_shake`
## (shake_gain) and `camera_smoothing` (`smoothing`).

signal mode_changed(mode: int)
signal drone_changed(active: bool)

enum Mode { CHASE, FAR, LOW_WHEELIE, HELMET, HANDLEBAR, SIDE }
const MODE_COUNT := 6
const MODE_NAMES: PackedStringArray = ["Chase", "Far", "Low Wheelie", "Helmet", "Handlebar", "Side"]

@export var target_path: NodePath
@export var distance := 4.4
@export var height := 1.55
@export var look_ahead := 2.5
@export var look_height := 0.45
## Higher = stiffer follow.
@export var position_stiffness := 7.0
@export var heading_stiffness := 4.0
@export var base_fov := 66.0
@export var max_fov := 90.0
## Speed (m/s) at which max_fov is reached.
@export var fov_speed := 38.0
## Fraction of the bike's lean the camera rolls with.
@export_range(0.0, 1.0, 0.01) var roll_follow := 0.12

@export_group("Views")
@export var far_distance := 8.5
@export var far_height := 2.9
@export var low_distance := 3.1
@export var low_height := 0.05
@export var low_look_height := 0.75
@export var side_distance := 4.6
@export var side_height := 0.55
## Helmet view: eye point above the head bone origin (m, bike frame) and the
## near plane that clips the head.
@export var helmet_eye_offset := Vector3(0.0, 0.11, -0.02)
@export var helmet_near := 0.17
## Used when there is no rider rig (bike frame).
@export var helmet_fallback := Vector3(0.0, 0.96, -0.06)
@export var helmet_pitch_deg := -14.0
@export var handlebar_pitch_deg := -10.0
@export var helmet_fov := 82.0
@export var handlebar_fov := 78.0

@export_group("Free look")
## False: mouse / stick free-look is ignored (scripted cameras).
@export var free_look_enabled := true
## rad per pixel at sensitivity 1.
@export var mouse_look_gain := 0.0032
@export var freelook_pitch_limit_deg := 55.0
## Input idle for this long before the view starts back.
@export var freelook_idle_s := 0.7
## The spring-back takes this long.
@export var freelook_return_s := 0.4

@export_group("Drone")
@export var drone_speed := 9.0
@export var drone_boost := 4.0
@export var drone_fov_min := 20.0
@export var drone_fov_max := 110.0
@export var drone_fov_step := 4.0
## Mouse wheel changes the drone FOV (the Spot Builder turns this off: the
## wheel rotates the piece there).
var drone_wheel_fov := true

## Impact feel (0 disables): a short shake on touchdowns, kerb strikes and
## crashes, and a little extra field of view while the bike is in the air.
@export_range(0.0, 2.0) var shake_gain := 1.0
## Largest shake rotation, deg (a hard landing / crash).
@export var shake_max_deg := 0.7
## Extra FOV at 1 s of air time and more, deg.
@export var air_fov := 4.0
## Scales how far the camera hangs back at speed and how softly it comes round
## to a new heading: 0 = bolted to the bike, 1 = the standard feel.
@export_range(0.0, 1.5) var smoothing := 1.0
## False: the Controls-menu camera settings are not applied (scripted cameras).
@export var use_player_settings := true

var mode := Mode.CHASE

var _target: RigidBody3D
var _heading := Vector3.FORWARD
var _vel_prev := Vector3.ZERO      # the target's velocity at the last two physics ticks
var _vel_now := Vector3.ZERO
var _vel_smooth := Vector3.ZERO    # low-passed (the follow lag)
var _vel_in := Vector3.ZERO        # the velocity the last frame was given
var _want_yaw := 0.0               # the heading the last frame was turning toward
var _head_prev := Vector3.ZERO     # helmet view: the eye point (bike frame) at the last two physics ticks
var _head_now := Vector3.ZERO
var _fov := 66.0
var _base_near := 0.05

# Free look: yaw (+ = look right) and pitch (+ = look up), rad.
var _orbit := Vector2.ZERO
var _orbit_idle := 0.0
var _return_from := Vector2.ZERO
var _return_t := -1.0
var _attach_basis := Basis.IDENTITY
var _attach_valid := false

var _drone := false
var _drone_pos := Vector3.ZERO
var _drone_yaw := 0.0
var _drone_pitch := 0.0
var _drone_fov := 70.0
var _saved_process_mode := Node.PROCESS_MODE_INHERIT
var _rider: Node
var _rider_poll := 0.0
var _head_bone := 4
var _cycle_ms := -1000
var _shake := 0.0
var _shake_t := 0.0
var _air_kick := 0.0
var _prev_landings := -1
var _prev_kerbs := -1
var _prev_crashed := false


func _ready() -> void:
	# Moved every rendered frame from the target's interpolated transform.
	physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	top_level = true
	_target = get_node_or_null(target_path) as RigidBody3D
	if _target == null:
		_target = get_tree().get_first_node_in_group(&"player_bike") as RigidBody3D
	_base_near = near
	_sync_settings()
	var bindings := InputHub.bindings()
	if bindings != null:
		bindings.changed.connect(_sync_settings)
	_fov = base_fov
	snap()


## Copies the Controls-menu camera settings in.
func _sync_settings() -> void:
	if not use_player_settings or InputHub.bindings() == null:
		return
	var span := max_fov - base_fov
	base_fov = float(InputHub.setting("camera_fov"))
	max_fov = base_fov + span
	shake_gain = float(InputHub.setting("camera_shake"))
	smoothing = float(InputHub.setting("camera_smoothing"))


# ------------------------------------------------------------------ views ---

func set_mode(p_mode: int) -> void:
	p_mode = posmod(p_mode, MODE_COUNT)
	if p_mode == mode:
		return
	mode = p_mode as Mode
	_orbit = Vector2.ZERO
	_return_t = -1.0
	_attach_valid = false
	near = helmet_near if mode == Mode.HELMET else _base_near
	if not _drone:
		snap()
	mode_changed.emit(mode)


func cycle_mode(step := 1) -> void:
	set_mode(mode + step)


func mode_name() -> String:
	return MODE_NAMES[mode]


## Current free-look offset (yaw, pitch) in radians.
func get_orbit() -> Vector2:
	return _orbit


## Adds a free-look input (rad). Restarts the idle timer.
func add_orbit(delta_yaw: float, delta_pitch: float) -> void:
	var limit := deg_to_rad(freelook_pitch_limit_deg)
	_orbit.x = wrapf(_orbit.x + delta_yaw, -PI, PI)
	_orbit.y = clampf(_orbit.y + delta_pitch, -limit, limit)
	_orbit_idle = 0.0
	_return_t = -1.0


## Jump straight behind the target (after a reset/teleport).
func snap() -> void:
	if _target == null or _drone:
		return
	var xf := _target.global_transform
	_heading = _flat(-xf.basis.z, Vector3.FORWARD)
	_orbit = Vector2.ZERO
	_return_t = -1.0
	_attach_valid = false
	_vel_now = _target.linear_velocity
	_vel_prev = _vel_now
	_vel_smooth = _vel_now
	_vel_in = _vel_now
	_want_yaw = atan2(_heading.x, _heading.z)
	if mode == Mode.HELMET:
		_head_now = _helmet_point()
		_head_prev = _head_now
	_place(xf, _heading, 0.0)


func _physics_process(_delta: float) -> void:
	if _target != null:
		_vel_prev = _vel_now
		_vel_now = _target.linear_velocity
		if mode == Mode.HELMET and not _drone:
			# The rider's bones move once per physics tick: keep the last two
			# head positions so a rendered frame can sit between them, as the
			# bike under it does (9 mm of shake against the bars in a hop at
			# 144 fps without this).
			_head_prev = _head_now
			_head_now = _helmet_point()


func _process(delta: float) -> void:
	if _drone:
		_process_drone(delta)
		return
	if _target == null:
		return
	# The bike between two physics ticks: its transform and, the same way, its velocity.
	var vel := _vel_prev.lerp(_vel_now, Engine.get_physics_interpolation_fraction()) if is_physics_processing() else _target.linear_velocity
	advance(delta, _target.get_global_transform_interpolated(), vel)


## One rendered frame: the target is at `xf` moving at `vel` (m/s). _process
## calls this; tests call it with their own path and frame times.
func advance(delta: float, xf: Transform3D, vel: Vector3) -> void:
	var speed := vel.length()
	var soft := clampf(smoothing, 0.0, 1.5)

	# Blend from "where the bike points" at walking pace to "where it is going".
	var facing := _flat(-xf.basis.z, _heading)
	var travel := _flat(vel, facing)
	var want := _turn(facing, travel, smoothstep(2.0, 8.0, speed)) if facing.dot(travel) > -0.95 else facing
	# Both low passes are stepped as if their input moved evenly over the frame
	# (exact for a steady turn / a steady acceleration at any frame time).
	var k_head := heading_stiffness / lerpf(0.3, 1.0, minf(soft, 1.0))
	var want_yaw := atan2(want.x, want.z)
	var keep := exp(-k_head * delta)
	var lead := (1.0 - keep) / (k_head * delta) if delta > 1e-6 else 1.0
	var err := keep * angle_difference(atan2(_heading.x, _heading.z), _want_yaw) + lead * angle_difference(_want_yaw, want_yaw)
	_want_yaw = want_yaw
	_heading = Vector3(sin(want_yaw - err), 0.0, cos(want_yaw - err))
	keep = exp(-position_stiffness * delta)
	lead = (1.0 - keep) / (position_stiffness * delta) if delta > 1e-6 else 1.0
	_vel_smooth = vel - keep * (_vel_in - _vel_smooth) - lead * (vel - _vel_in)
	_vel_in = vel

	_update_free_look(delta)
	_place(xf, _heading, delta)

	var wide := max_fov
	var narrow := base_fov
	if mode == Mode.HELMET:
		narrow = helmet_fov
		wide = maxf(max_fov, helmet_fov + 12.0)
	elif mode == Mode.HANDLEBAR:
		narrow = handlebar_fov
		wide = maxf(max_fov, handlebar_fov + 12.0)
	var target_fov := lerpf(narrow, wide, clampf(speed / fov_speed, 0.0, 1.0))
	_fov = lerpf(_fov, target_fov, 1.0 - exp(-3.0 * delta))
	_update_impact_feel(delta)
	fov = _fov + _air_kick


## Shake and air FOV from the bike's telemetry counters (no signals needed).
func _update_impact_feel(delta: float) -> void:
	if shake_gain <= 0.0 or not _target.has_method(&"get_telemetry"):
		_air_kick = 0.0
		return
	var t: Dictionary = _target.call(&"get_telemetry")
	var landings := int(t.get("landing_count", 0))
	var kerbs := int(t.get("kerb_strike_count", 0))
	var crashed := bool(t.get("crashed", false))
	if _prev_landings >= 0:
		if landings != _prev_landings:
			_shake = maxf(_shake, clampf((float(t.get("landing_impact", 0.0)) - 1.5) / 6.0, 0.0, 1.0))
		if kerbs != _prev_kerbs:
			_shake = maxf(_shake, clampf(0.2 + float(t.get("kerb_strike_speed", 0.0)) / 4.0, 0.0, 0.6))
		if crashed and not _prev_crashed:
			_shake = 1.0
	_prev_landings = landings
	_prev_kerbs = kerbs
	_prev_crashed = crashed
	var air := clampf((float(t.get("air_time", 0.0)) - 0.25) / 0.75, 0.0, 1.0) if bool(t.get("airborne", false)) else 0.0
	_air_kick = lerpf(_air_kick, air * air_fov, 1.0 - exp(-4.0 * delta))
	if _shake > 0.001:
		_shake_t += delta
		var amp := deg_to_rad(shake_max_deg) * _shake * shake_gain
		rotate_object_local(Vector3.RIGHT, amp * sin(_shake_t * 71.0))
		rotate_object_local(Vector3.FORWARD, amp * 0.6 * sin(_shake_t * 53.0 + 1.3))
		_shake *= exp(-9.0 * delta)
	else:
		_shake = 0.0


func _update_free_look(delta: float) -> void:
	if not free_look_enabled:
		return
	var mgr := InputHub.manager()
	var active := false
	if mgr != null:
		var d: Vector2 = mgr.take_look_delta()
		if d != Vector2.ZERO:
			var gain := mouse_look_gain * float(mgr.setting("look_sensitivity"))
			var inv := -1.0 if bool(mgr.setting("invert_y")) else 1.0
			add_orbit(d.x * gain, -d.y * gain * inv)
			active = true
	# Pad: hold R3 (look back) and push the right stick toward where to look.
	# Stick centred = straight back, as R3 alone always was.
	if InputMap.has_action(&"look_back") and Input.is_action_pressed(&"look_back") and mgr != null and not bool(mgr.is_kbm()):
		var pad: int = mgr.pad_device
		if pad >= 0:
			var stick := Vector2(Input.get_joy_axis(pad, JOY_AXIS_RIGHT_X), Input.get_joy_axis(pad, JOY_AXIS_RIGHT_Y))
			if stick.length() > 0.3:
				# Relative to the look-back view: stick down = keep looking back.
				var yaw := wrapf(atan2(stick.x, -stick.y) - PI, -PI, PI)
				_orbit.x = lerp_angle(_orbit.x, yaw, 1.0 - exp(-10.0 * delta))
				_orbit_idle = 0.0
				_return_t = -1.0
				active = true
	if active or _orbit == Vector2.ZERO:
		return
	_orbit_idle += delta
	if _orbit_idle < freelook_idle_s:
		return
	if _return_t < 0.0:
		_return_t = 0.0
		_return_from = _orbit
	_return_t += delta
	var k := clampf(_return_t / maxf(freelook_return_s, 0.001), 0.0, 1.0)
	_orbit = _return_from * (1.0 - smoothstep(0.0, 1.0, k))
	if k >= 1.0:
		_orbit = Vector2.ZERO
		_return_t = -1.0


# Positions the camera for the current view (`delta` 0 = no smoothing of the attached views).
func _place(xf: Transform3D, heading: Vector3, delta: float) -> void:
	var look_back := InputMap.has_action(&"look_back") and Input.is_action_pressed(&"look_back")
	var yaw := _orbit.x + (PI if look_back else 0.0)
	var pitch := _orbit.y

	if mode == Mode.HELMET or mode == Mode.HANDLEBAR:
		var local := _handlebar_point()
		if mode == Mode.HELMET:
			local = _head_prev.lerp(_head_now, Engine.get_physics_interpolation_fraction()) if is_physics_processing() and delta > 0.0 else _helmet_point()
		var b := xf.basis.orthonormalized()
		if _attach_valid and delta > 0.0:
			_attach_basis = _attach_basis.slerp(b, 1.0 - exp(-22.0 * delta)).orthonormalized()
		else:
			_attach_basis = b
			_attach_valid = true
		var tilt := deg_to_rad(helmet_pitch_deg if mode == Mode.HELMET else handlebar_pitch_deg)
		var look := _attach_basis * Basis(Vector3.UP, -yaw) * Basis(Vector3.RIGHT, pitch + tilt)
		global_transform = Transform3D(look, xf * local)
		return

	var view := heading.rotated(Vector3.UP, -yaw)
	var dist := distance
	var up := height
	var ahead := look_ahead
	var look_h := look_height
	match mode:
		Mode.FAR:
			dist = far_distance
			up = far_height
		Mode.LOW_WHEELIE:
			dist = low_distance
			up = low_height
			look_h = low_look_height
			ahead = 1.2
		Mode.SIDE:
			# From the bike's right, looking across it.
			view = heading.rotated(Vector3.UP, -(yaw + PI * 0.5))
			dist = side_distance
			up = side_height
			ahead = 0.0
			look_h = 0.35
	var desired := xf.origin - view * dist * cos(pitch) + Vector3.UP * (up + dist * sin(pitch))
	# Hang back by the low-passed velocity (see the header): what a lerp toward
	# `desired` settles to, without its frame-rate dependence.
	global_position = desired - _vel_smooth * (clampf(smoothing, 0.0, 1.5) / maxf(position_stiffness, 0.01))

	var look_target := xf.origin + view * ahead + Vector3.UP * look_h
	if global_position.distance_squared_to(look_target) > 0.01:
		look_at(look_target, Vector3.UP)
		var lean := -asin(clampf(xf.basis.x.y, -1.0, 1.0))
		if mode != Mode.SIDE:
			rotate_object_local(Vector3.FORWARD, lean * roll_follow)


func _helmet_point() -> Vector3:
	_rider_poll -= 1.0
	if _rider == null or not is_instance_valid(_rider) or _rider_poll <= 0.0:
		_rider_poll = 30.0
		_rider = null
		if _target != null:
			for node in get_tree().get_nodes_in_group(&"player_rider"):
				if _target.is_ancestor_of(node) and node.has_method(&"get_bone_position"):
					_rider = node
					var script := node.get_script() as Script
					if script != null:
						var bones: Variant = script.get_script_constant_map().get("B")
						if bones is Dictionary and (bones as Dictionary).has("HEAD"):
							_head_bone = int((bones as Dictionary)["HEAD"])
					break
	if _rider != null:
		var head: Variant = _rider.call(&"get_bone_position", _head_bone)
		if head is Vector3 and (head as Vector3).is_finite() and (head as Vector3).length() < 3.0:
			return (head as Vector3) + helmet_eye_offset
	return helmet_fallback


func _handlebar_point() -> Vector3:
	if _target != null and _target.has_method(&"get_wheel_rest_position") and _target.has_method(&"get_steer_axis"):
		var front: Vector3 = _target.call(&"get_wheel_rest_position", 0)
		var axis: Vector3 = _target.call(&"get_steer_axis")
		# Just above the bars and ahead of the headlight: the front wheel and
		# fender are in view, nothing on the bike is behind the lens.
		var top := front + axis * 0.83
		return Vector3(0.0, top.y + 0.13, minf(top.z, front.z * 0.72) - 0.16)
	return Vector3(0.0, 0.62, -0.42)


# ------------------------------------------------------------------ drone ---

func is_drone() -> bool:
	return _drone


## Detaches the camera for photo / drone flying. It keeps running while the
## tree is paused. `start` = where to begin (default: where the camera is).
func enter_drone(start: Variant = null) -> void:
	if _drone:
		return
	_drone = true
	_saved_process_mode = process_mode
	process_mode = Node.PROCESS_MODE_ALWAYS
	var xf: Transform3D = start if start is Transform3D else global_transform
	_drone_pos = xf.origin
	var fwd := -xf.basis.z
	_drone_yaw = atan2(-fwd.x, -fwd.z)
	_drone_pitch = asin(clampf(fwd.y, -1.0, 1.0))
	_drone_fov = clampf(fov, drone_fov_min, drone_fov_max)
	near = _base_near
	drone_changed.emit(true)


func exit_drone() -> void:
	if not _drone:
		return
	_drone = false
	process_mode = _saved_process_mode
	near = helmet_near if mode == Mode.HELMET else _base_near
	_fov = base_fov
	snap()
	drone_changed.emit(false)


func get_drone_fov() -> float:
	return _drone_fov


func add_drone_fov(steps: float) -> void:
	_drone_fov = clampf(_drone_fov + steps * drone_fov_step, drone_fov_min, drone_fov_max)


## Moves / turns the drone directly (tests, the builder's pad camera).
func drone_move(local_motion: Vector3, d_yaw := 0.0, d_pitch := 0.0) -> void:
	_drone_yaw = wrapf(_drone_yaw + d_yaw, -PI, PI)
	_drone_pitch = clampf(_drone_pitch + d_pitch, -1.5, 1.5)
	var b := Basis(Vector3.UP, _drone_yaw) * Basis(Vector3.RIGHT, _drone_pitch)
	_drone_pos += b * local_motion


func _unhandled_input(event: InputEvent) -> void:
	if not _drone and current and event.is_pressed() and not event.is_echo() and not get_tree().paused \
			and InputMap.has_action(&"camera_cycle") and event.is_action(&"camera_cycle"):
		# Pad Y is a trick with R1 / RB held and the handling toggle with R3 held.
		if event is InputEventJoypadButton and (Input.is_action_pressed(&"stunt_modifier")
				or Input.is_joy_button_pressed(event.device, JOY_BUTTON_RIGHT_STICK)):
			return
		get_viewport().set_input_as_handled()
		# One press, one view (a bouncing switch or a doubled event must not skip one).
		var now := Time.get_ticks_msec()
		if now - _cycle_ms >= 120:
			_cycle_ms = now
			cycle_mode()
		return
	if _drone and drone_wheel_fov and event is InputEventMouseButton and event.is_pressed():
		var b := (event as InputEventMouseButton).button_index
		if b == MOUSE_BUTTON_WHEEL_UP:
			add_drone_fov(-1.0)
			get_viewport().set_input_as_handled()
		elif b == MOUSE_BUTTON_WHEEL_DOWN:
			add_drone_fov(1.0)
			get_viewport().set_input_as_handled()


func _process_drone(delta: float) -> void:
	# Real time: the tree may be paused, and --fixed-fps must not matter.
	var mgr := InputHub.manager()
	var bindings := InputHub.bindings()
	var move := Vector3.ZERO
	var boost := false
	var d_yaw := 0.0
	var d_pitch := 0.0
	if mgr != null:
		var inv := -1.0 if bool(mgr.setting("invert_y")) else 1.0
		var look: Vector2 = mgr.take_look_delta()
		var gain := mouse_look_gain * float(mgr.setting("look_sensitivity")) * clampf(_drone_fov / 70.0, 0.3, 1.5)
		d_yaw -= look.x * gain
		d_pitch -= look.y * gain * inv
		if bool(mgr.is_kbm()) and bindings != null:
			move.z = float(bindings.kbm_down(&"front_brake")) - float(bindings.kbm_down(&"throttle"))
			move.x = float(bindings.kbm_down(&"steer_right")) - float(bindings.kbm_down(&"steer_left"))
			move.y = float(bindings.kbm_down(&"body_right")) - float(bindings.kbm_down(&"body_left"))
			boost = bindings.kbm_down(&"body_back")
		elif int(mgr.pad_device) >= 0:
			var pad: int = mgr.pad_device
			var ls := _stick(pad, JOY_AXIS_LEFT_X, JOY_AXIS_LEFT_Y)
			var rs := _stick(pad, JOY_AXIS_RIGHT_X, JOY_AXIS_RIGHT_Y)
			move.x = ls.x
			move.z = ls.y
			move.y = Input.get_joy_axis(pad, JOY_AXIS_TRIGGER_RIGHT) - Input.get_joy_axis(pad, JOY_AXIS_TRIGGER_LEFT)
			d_yaw -= rs.x * 2.2 * delta
			d_pitch -= rs.y * 1.6 * delta * inv
			boost = Input.is_joy_button_pressed(pad, JOY_BUTTON_LEFT_STICK)
			if drone_wheel_fov:
				add_drone_fov((float(Input.is_joy_button_pressed(pad, JOY_BUTTON_DPAD_DOWN))
						- float(Input.is_joy_button_pressed(pad, JOY_BUTTON_DPAD_UP))) * 6.0 * delta)
	var speed := drone_speed * (drone_boost if boost else 1.0)
	# Forward / strafe follow the view; up / down stay world-vertical.
	var vertical := move.y
	move.y = 0.0
	drone_move(move * speed * delta, d_yaw, d_pitch)
	_drone_pos.y += vertical * speed * delta
	global_transform = Transform3D(Basis(Vector3.UP, _drone_yaw) * Basis(Vector3.RIGHT, _drone_pitch), _drone_pos)
	fov = _drone_fov


static func _stick(pad: int, ax: JoyAxis, ay: JoyAxis) -> Vector2:
	var v := Vector2(Input.get_joy_axis(pad, ax), Input.get_joy_axis(pad, ay))
	var m := v.length()
	if m < 0.15:
		return Vector2.ZERO
	return v / m * minf((m - 0.15) / 0.85, 1.0)


static func _flat(v: Vector3, fallback: Vector3) -> Vector3:
	var f := Vector3(v.x, 0.0, v.z)
	return f.normalized() if f.length_squared() > 0.0001 else fallback


static func _turn(from: Vector3, to: Vector3, t: float) -> Vector3:
	var a := from.normalized()
	var b := to.normalized()
	if a == Vector3.ZERO:
		return b
	if b == Vector3.ZERO:
		return a
	if absf(a.dot(b)) > 0.9999:
		var mix := a.lerp(b, t)
		return mix.normalized() if mix.length_squared() > 1e-8 else a
	return a.slerp(b, t).normalized()

class_name VfxBikeState
extends RefCounted
## One reusable snapshot of the bike telemetry Dictionary, unpacked into typed
## fields once per physics frame so the effects never touch the Dictionary.
## Duck-typed on purpose: the bike only has to expose get_telemetry() (keys per
## native/core/include/ebike/api.hpp) and be a Node3D. No EBikeBody3D reference.

const FRONT := 0
const REAR := 1
const DEFAULT_WHEEL_RADIUS := 0.34

const _K_GROUNDED: Array[StringName] = [&"front_grounded", &"rear_grounded"]
const _K_SURFACE: Array[StringName] = [&"front_surface", &"rear_surface"]
const _K_LOAD: Array[StringName] = [&"front_load", &"rear_load"]
const _K_SLIP_RATIO: Array[StringName] = [&"front_slip_ratio", &"rear_slip_ratio"]
const _K_SLIP_ANGLE: Array[StringName] = [&"front_slip_angle", &"rear_slip_angle"]
const _K_SPIN: Array[StringName] = [&"front_spin", &"rear_spin"]
const _K_SUSP_VEL: Array[StringName] = [&"front_susp_velocity", &"rear_susp_velocity"]
const _K_BOTTOMED: Array[StringName] = [&"front_bottomed", &"rear_bottomed"]
const _K_BOTTOM_FORCE: Array[StringName] = [&"front_bottom_out_force", &"rear_bottom_out_force"]
const _K_SINKAGE: Array[StringName] = [&"front_sinkage", &"rear_sinkage"]
const _K_LOCKED: Array[StringName] = [&"front_locked", &"rear_locked"]
const _K_ROTOR_TEMP: Array[StringName] = [&"front_rotor_temp", &"rear_rotor_temp"]
const _K_CONTACT_POINT: Array[StringName] = [&"front_contact_point", &"rear_contact_point"]
const _K_CONTACT_NORMAL: Array[StringName] = [&"front_contact_normal", &"rear_contact_normal"]
const _K_CENTER: Array[StringName] = [&"front_center", &"rear_center"]

const _K_SPEED := &"speed"
const _K_FORWARD_SPEED := &"forward_speed"
const _K_LEAN := &"lean_angle"
const _K_PITCH := &"pitch_angle"
const _K_DRIFT := &"drift_angle"
const _K_AIRBORNE := &"airborne"
const _K_AIR_TIME := &"air_time"
const _K_LANDING_IMPACT := &"landing_impact"
const _K_MOTOR_TEMP_NORM := &"motor_temp_norm"
const _K_THERMAL_DERATE := &"thermal_derate"
const _K_WHEEL_TORQUE := &"wheel_torque"
const _K_POWER_KW := &"power_kw"
const _K_TAIL_CONTACT := &"tail_contact"
const _K_TAIL_SCRAPE_SPEED := &"tail_scrape_speed"
const _K_TAIL_SURFACE := &"tail_surface"
const _K_TAIL_SCRAPE_BAR := &"tail_scrape_bar"
const _META_GARAGE_FLAGS := &"garage_flags"
const _FLAG_SCRAPE_BAR := &"scrape_bar"
const _K_CRASHED := &"crashed"
const _M_GET_TELEMETRY := &"get_telemetry"
const _P_LINEAR_VELOCITY := &"linear_velocity"

var valid := false

# Chassis.
var xform := Transform3D.IDENTITY
var forward := Vector3.FORWARD
var up := Vector3.UP
var velocity := Vector3.ZERO
var speed := 0.0
var forward_speed := 0.0
var lean_angle := 0.0
var pitch_angle := 0.0
var drift_angle := 0.0
var airborne := false
var air_time := 0.0
var landing_impact := 0.0
var crashed := false

# Powertrain.
var motor_temp_norm := 0.0
var thermal_derate := 1.0
var wheel_torque := 0.0
var power_kw := 0.0

# Tail scrape point.
var tail_contact := false
var tail_scrape_speed := 0.0
var tail_surface := 0
## The tail is scraping on a fitted scrape bar (telemetry `tail_scrape_bar`;
## before the native library reports it: tail contact on a bike whose garage
## build has the `scrape_bar` flag).
var tail_scrape_bar := false

# Per wheel, index 0 = front, 1 = rear.
var grounded: Array[bool] = [false, false]
var locked: Array[bool] = [false, false]
var bottomed: Array[bool] = [false, false]
var wet: Array[bool] = [false, false]            ## derived from the director's wet mask
var surface := PackedInt32Array([0, 0])
var wheel_load := PackedFloat32Array([0.0, 0.0])
var slip_ratio := PackedFloat32Array([0.0, 0.0])
var slip_angle := PackedFloat32Array([0.0, 0.0])
var spin := PackedFloat32Array([0.0, 0.0])
var susp_velocity := PackedFloat32Array([0.0, 0.0])
var bottom_out_force := PackedFloat32Array([0.0, 0.0])
var sinkage := PackedFloat32Array([0.0, 0.0])
var rotor_temp := PackedFloat32Array([20.0, 20.0])
var radius := PackedFloat32Array([DEFAULT_WHEEL_RADIUS, DEFAULT_WHEEL_RADIUS])
var surface_speed := PackedFloat32Array([0.0, 0.0])  ## spin * radius, m/s (tyre tread speed)
var contact_point := PackedVector3Array([Vector3.ZERO, Vector3.ZERO])
var contact_normal := PackedVector3Array([Vector3.UP, Vector3.UP])
var center := PackedVector3Array([Vector3.ZERO, Vector3.ZERO])


## Fills the snapshot from `bike`. Returns false (and clears `valid`) when the
## node cannot provide telemetry.
func read(bike: Node3D, wet_mask: int) -> bool:
	valid = false
	if bike == null or not bike.has_method(_M_GET_TELEMETRY):
		return false
	var raw: Variant = bike.call(_M_GET_TELEMETRY)
	if typeof(raw) != TYPE_DICTIONARY:
		return false
	var t: Dictionary = raw

	xform = bike.global_transform
	forward = -xform.basis.z.normalized()
	up = xform.basis.y.normalized()
	var lv: Variant = bike.get(_P_LINEAR_VELOCITY)
	velocity = lv if typeof(lv) == TYPE_VECTOR3 else Vector3.ZERO

	speed = t.get(_K_SPEED, 0.0)
	forward_speed = t.get(_K_FORWARD_SPEED, 0.0)
	lean_angle = t.get(_K_LEAN, 0.0)
	pitch_angle = t.get(_K_PITCH, 0.0)
	drift_angle = t.get(_K_DRIFT, 0.0)
	airborne = t.get(_K_AIRBORNE, false)
	air_time = t.get(_K_AIR_TIME, 0.0)
	landing_impact = t.get(_K_LANDING_IMPACT, 0.0)
	crashed = t.get(_K_CRASHED, false)
	motor_temp_norm = t.get(_K_MOTOR_TEMP_NORM, 0.0)
	thermal_derate = t.get(_K_THERMAL_DERATE, 1.0)
	wheel_torque = t.get(_K_WHEEL_TORQUE, 0.0)
	power_kw = t.get(_K_POWER_KW, 0.0)
	tail_contact = t.get(_K_TAIL_CONTACT, false)
	tail_scrape_speed = t.get(_K_TAIL_SCRAPE_SPEED, 0.0)
	tail_surface = t.get(_K_TAIL_SURFACE, 0)
	if t.has(_K_TAIL_SCRAPE_BAR):
		tail_scrape_bar = t[_K_TAIL_SCRAPE_BAR]
	elif tail_contact and bike.has_meta(_META_GARAGE_FLAGS):
		var flags: Variant = bike.get_meta(_META_GARAGE_FLAGS)
		tail_scrape_bar = flags is Dictionary and bool((flags as Dictionary).get(_FLAG_SCRAPE_BAR, false))
	else:
		tail_scrape_bar = false

	for i: int in 2:
		var g: bool = t.get(_K_GROUNDED[i], false)
		var s: int = t.get(_K_SURFACE[i], 0)
		grounded[i] = g
		surface[i] = s
		wet[i] = ((wet_mask >> s) & 1) == 1
		locked[i] = t.get(_K_LOCKED[i], false)
		bottomed[i] = t.get(_K_BOTTOMED[i], false)
		wheel_load[i] = t.get(_K_LOAD[i], 0.0)
		slip_ratio[i] = t.get(_K_SLIP_RATIO[i], 0.0)
		slip_angle[i] = t.get(_K_SLIP_ANGLE[i], 0.0)
		spin[i] = t.get(_K_SPIN[i], 0.0)
		susp_velocity[i] = t.get(_K_SUSP_VEL[i], 0.0)
		bottom_out_force[i] = t.get(_K_BOTTOM_FORCE[i], 0.0)
		sinkage[i] = t.get(_K_SINKAGE[i], 0.0)
		rotor_temp[i] = t.get(_K_ROTOR_TEMP[i], 20.0)
		var c: Vector3 = t.get(_K_CENTER[i], Vector3.ZERO)
		var cp: Vector3 = t.get(_K_CONTACT_POINT[i], Vector3.ZERO)
		var cn: Vector3 = t.get(_K_CONTACT_NORMAL[i], Vector3.UP)
		center[i] = c
		contact_point[i] = cp
		contact_normal[i] = cn if cn.length_squared() > 0.25 else Vector3.UP
		if g:
			# Loaded radius straight from the contact geometry; keeps the VFX
			# independent of the bike spec.
			var r := c.distance_to(cp)
			if r > 0.12 and r < 0.6:
				radius[i] = r
		surface_speed[i] = spin[i] * radius[i]

	valid = true
	return true


## Direction the tyre throws material at wheel `i`: tangent to the ground,
## opposite to travel, tilted up by `up_bias` (0 = flat, 1 = 45 degrees).
func throw_direction(i: int, up_bias: float) -> Vector3:
	var n := contact_normal[i]
	var back := -(forward - n * forward.dot(n))
	if back.length_squared() < 0.0001:
		back = -forward
	back = back.normalized()
	if surface_speed[i] < 0.0:
		back = -back
	return (back + n * up_bias).normalized()

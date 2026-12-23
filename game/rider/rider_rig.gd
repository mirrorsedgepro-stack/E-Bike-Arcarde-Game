class_name RiderRig
extends Node3D
## Procedural, physically coupled rider: a Skeleton3D posed every physics
## tick with analytic two-bone IK (hands on the grips, feet on the pegs),
## driven by the bike's telemetry, plus the trick state machine, leg-out
## cornering and the ragdoll bail. See res://rider/README.md.
##
## Add it as a child of the bike (identity transform):
##   var rig := RiderRig.new(); bike.add_child(rig)
## It finds the bike (parent, `bike_path` or group "player_bike"), joins group
## "player_rider" and writes feet_off / hands_off / leg_out to the bike each
## physics tick (only if the bike has those properties).
##
## Space: everything is solved in the rig's local space = bike body frame
## (+X right, +Y up, -Z forward, origin at the bike+rider centre of mass).

signal trick_started(trick: StringName)
## Limbs are back on the bike. `extension` = peak extension reached (0..1).
signal trick_completed(trick: StringName, hold_time: float, extension: float)
## &"landed_mid_trick" or &"crash".
signal bailed(reason: StringName)
## Touched down with a trick slightly open: no bail, but it was close.
signal sketchy_landing(trick: StringName, extension: float)
signal ragdoll_started
signal ragdoll_settled

const GROUP := &"player_rider"

enum B {
	PELVIS, SPINE, CHEST, NECK, HEAD,
	UPPER_ARM_L, LOWER_ARM_L, HAND_L,
	UPPER_ARM_R, LOWER_ARM_R, HAND_R,
	UPPER_LEG_L, LOWER_LEG_L, FOOT_L,
	UPPER_LEG_R, LOWER_LEG_R, FOOT_R,
	COUNT,
}

## Bone names a replacement character must provide (extra bones are fine).
const BONE_NAMES: Array[StringName] = [
	&"pelvis", &"spine", &"chest", &"neck", &"head",
	&"upper_arm_l", &"lower_arm_l", &"hand_l",
	&"upper_arm_r", &"lower_arm_r", &"hand_r",
	&"upper_leg_l", &"lower_leg_l", &"foot_l",
	&"upper_leg_r", &"lower_leg_r", &"foot_r",
]
## Logical parent (index into B) - parents always come first.
const BONE_PARENT: PackedInt32Array = [
	-1, B.PELVIS, B.SPINE, B.CHEST, B.NECK,
	B.CHEST, B.UPPER_ARM_L, B.LOWER_ARM_L,
	B.CHEST, B.UPPER_ARM_R, B.LOWER_ARM_R,
	B.PELVIS, B.UPPER_LEG_L, B.LOWER_LEG_L,
	B.PELVIS, B.UPPER_LEG_R, B.LOWER_LEG_R,
]
## Bone whose origin is this bone's far end (-1 = end bone).
const BONE_CHILD: PackedInt32Array = [
	B.SPINE, B.CHEST, B.NECK, B.HEAD, -1,
	B.LOWER_ARM_L, B.HAND_L, -1,
	B.LOWER_ARM_R, B.HAND_R, -1,
	B.LOWER_LEG_L, B.FOOT_L, -1,
	B.LOWER_LEG_R, B.FOOT_R, -1,
]
## Placeholder rest pose, skeleton space: 1.78 m rider standing, facing -Z,
## arms hanging, soles at y = 0.
const REST_POS: Array[Vector3] = [
	Vector3(0.0, 0.93, 0.0), Vector3(0.0, 1.05, 0.0), Vector3(0.0, 1.21, 0.0),
	Vector3(0.0, 1.47, 0.0), Vector3(0.0, 1.56, 0.0),
	Vector3(-0.19, 1.43, 0.0), Vector3(-0.21, 1.13, 0.0), Vector3(-0.22, 0.86, 0.0),
	Vector3(0.19, 1.43, 0.0), Vector3(0.21, 1.13, 0.0), Vector3(0.22, 0.86, 0.0),
	Vector3(-0.09, 0.90, 0.0), Vector3(-0.09, 0.48, 0.0), Vector3(-0.09, 0.085, 0.0),
	Vector3(0.09, 0.90, 0.0), Vector3(0.09, 0.48, 0.0), Vector3(0.09, 0.085, 0.0),
]
## "Second axis" of each bone in the rest pose (skeleton space). Spine and
## arms: backward. Legs: forward (the way the knee points). Feet: up.
const REST_HINT: Array[Vector3] = [
	Vector3.BACK, Vector3.BACK, Vector3.BACK, Vector3.BACK, Vector3.BACK,
	Vector3.BACK, Vector3.BACK, Vector3.BACK,
	Vector3.BACK, Vector3.BACK, Vector3.BACK,
	Vector3.FORWARD, Vector3.FORWARD, Vector3.UP,
	Vector3.FORWARD, Vector3.FORWARD, Vector3.UP,
]
## Ragdoll segment that carries each bone.
const BONE_SEG: PackedInt32Array = [
	RiderRagdoll.Seg.PELVIS, RiderRagdoll.Seg.PELVIS, RiderRagdoll.Seg.CHEST,
	RiderRagdoll.Seg.HEAD, RiderRagdoll.Seg.HEAD,
	RiderRagdoll.Seg.UPPER_ARM_L, RiderRagdoll.Seg.LOWER_ARM_L, RiderRagdoll.Seg.LOWER_ARM_L,
	RiderRagdoll.Seg.UPPER_ARM_R, RiderRagdoll.Seg.LOWER_ARM_R, RiderRagdoll.Seg.LOWER_ARM_R,
	RiderRagdoll.Seg.UPPER_LEG_L, RiderRagdoll.Seg.LOWER_LEG_L, RiderRagdoll.Seg.LOWER_LEG_L,
	RiderRagdoll.Seg.UPPER_LEG_R, RiderRagdoll.Seg.LOWER_LEG_R, RiderRagdoll.Seg.LOWER_LEG_R,
]
const SURFACE_LOOSE_FIRST := 4   # hardpack
const SURFACE_LOOSE_LAST := 8    # grass
const FOOT_LEN := 0.19
const HAND_LEN := 0.09
const HEAD_LEN := 0.22

## Bike to ride. Empty = the parent if it looks like a bike, else group "player_bike".
@export var bike_path: NodePath
## Contact points. Null = derived from the bike's geometry (RiderMounts.from_bike).
@export var mounts: RiderMounts
## A Skeleton3D below this node to drive instead of building the placeholder
## (a real character with the bone names in BONE_NAMES).
@export var skeleton_path: NodePath

@export_group("Look")
@export var rider_height := 1.78
@export var jersey_color := Color(0.15, 0.2, 0.55)
@export var pants_color := Color(0.10, 0.10, 0.12)
@export var boot_color := Color(0.04, 0.04, 0.05)
@export var helmet_color := Color(0.9, 0.9, 0.92)
## Hide the bike's own placeholder rider (a node named "Rider" under a
## child of the bike whose name contains "Visual").
@export var hide_bike_placeholder := true

@export_group("Body motion")
## The sim moves the rider's centre of mass; a real rider's hips move further.
@export var shift_visual_gain := 1.6
@export var crouch_visual_gain := 1.3
## Pelvis-on-legs spring (Hz, damping ratio) and how much of the bike's
## vertical acceleration reaches it.
@export var bob_frequency := 2.3
@export var bob_damping := 0.55
@export var bob_coupling := 0.0045
## 0 = head rolls with the bike, 1 = head stays level with the horizon.
@export_range(0.0, 1.0) var head_level := 0.75
## Arms / legs never go straighter than this fraction of their length.
@export_range(0.8, 1.0) var max_limb_stretch := 0.985

@export_group("Tricks")
## Touching down with a trick open past TrickController.bail_extension
## throws the rider off.
@export var bail_on_bad_landing := true
@export var auto_leg_out := true
@export var foot_down_when_stopped := true

@export_group("Ragdoll")
@export var ragdoll_enabled := true
@export_flags_3d_physics var ragdoll_layer := 4
@export_flags_3d_physics var ragdoll_mask := 1
## Added to every body at a bail, bike frame (a little pop off the seat).
@export var bail_pop_velocity := Vector3(0.0, 1.2, 0.0)
## Re-seat the rider when the bike stops reporting `crashed`, teleports, or
## (bail without a bike crash) `bail_recover_delay` s after the ragdoll settled.
@export var auto_recover := true
@export var bail_recover_delay := 1.2
@export var bail_recover_timeout := 7.0

var _bike: Node
var _mounts: RiderMounts
var _skel: Skeleton3D
var _mesh: MeshInstance3D
var _tricks: TrickController
var _leg := LegOutController.new()
var _ik := TwoBoneIK.new()
var _ragdoll: RiderRagdoll

# Bike capabilities (duck typing resolved once in bind_bike).
var _has_steer := false
var _has_wheel_xf := false
var _has_velocity := false
var _has_ang_velocity := false
var _has_feet_off := false
var _has_hands_off := false
var _has_leg_out := false
var _rider_mass := 78.0

# Skeleton tables, indexed by B.
var _bone_idx := PackedInt32Array()
var _rest_gb: Array[Basis] = []          # rest global basis
var _rest_off := PackedVector3Array()    # rest origin - logical parent's rest origin (skeleton space)
var _rest_frame_inv: Array[Basis] = []
var _anc_to_parent: Array[Basis] = []    # rest basis of the real parent, relative to the logical parent
var _root_parent_inv := Transform3D.IDENTITY
var _len_upper_arm := 0.30
var _len_lower_arm := 0.27
var _len_upper_leg := 0.42
var _len_lower_leg := 0.40
var _scale := 1.0

# Pose, rig space: delta rotation from rest + origin per bone.
var _D: Array[Basis] = []
var _G: Array[Basis] = []
var _O := PackedVector3Array()
var _O_prev := PackedVector3Array()
var _pose_valid := false
var _pose_count := 0          # consecutive solves (>= 2: _O_prev is one tick old)

# Smoothed state.
var _stand := 0.0
var _rough := 0.0
var _loose := 0.0
var _bob := 0.0
var _bob_vel := 0.0
var _look := 0.0
var _accel_pitch := 0.0
var _prev_velocity := Vector3.ZERO
var _prev_position := Vector3.ZERO
var _have_prev := false
var _was_airborne := false
var _airborne := false
var _crash_handled := false
var _poll := 0
var _last_dt := 1.0 / 120.0
var _grip_l := Vector3.ZERO
var _grip_r := Vector3.ZERO

# Ragdoll bookkeeping.
var _rag_rel: Array[Basis] = []
var _rag_pelvis_local := Vector3.ZERO
var _rag_bike_crashed := false
var _rag_age := 0.0
var _rag_settled_for := -1.0
var _rag_points := PackedVector3Array()
var _rag_velocities := PackedVector3Array()


func _init() -> void:
	_tricks = TrickController.new()
	_tricks.trick_started.connect(_on_trick_started)
	_tricks.trick_completed.connect(_on_trick_completed)
	_tricks.sketchy_landing.connect(_on_sketchy_landing)
	_tricks.bailed.connect(_on_trick_bailed)


func _ready() -> void:
	add_to_group(GROUP)
	# After the input node and the bike's own _physics_process.
	process_physics_priority = 10
	_scale = rider_height / 1.78
	_setup_skeleton()
	var bike := get_node_or_null(bike_path) if not bike_path.is_empty() else null
	if bike == null and get_parent() != null and get_parent().has_method(&"get_telemetry"):
		bike = get_parent()
	if bike == null:
		bike = get_tree().get_first_node_in_group(&"player_bike")
	bind_bike(bike)


# ------------------------------------------------------------- public API ---

## Attach to a bike (duck-typed: get_telemetry() is the only hard requirement).
func bind_bike(bike: Node) -> void:
	if _bike != null and is_instance_valid(_bike) and _bike.has_signal(&"crashed") \
			and _bike.is_connected(&"crashed", _on_bike_crashed):
		_bike.disconnect(&"crashed", _on_bike_crashed)
	_bike = bike
	_have_prev = false
	if _bike == null:
		return
	_has_steer = _bike.has_method(&"get_steer_angle")
	_has_wheel_xf = _bike.has_method(&"get_wheel_transform")
	_has_velocity = &"linear_velocity" in _bike
	_has_ang_velocity = &"angular_velocity" in _bike
	_has_feet_off = &"feet_off" in _bike
	_has_hands_off = &"hands_off" in _bike
	_has_leg_out = &"leg_out" in _bike
	if _bike.has_signal(&"crashed"):
		_bike.connect(&"crashed", _on_bike_crashed)
	rebuild_mounts()
	if _skel != null:
		_solve_pose(0.0, _bike.get_telemetry())
		_write_bones()


func get_bike() -> Node:
	return _bike


## Re-derive the mounts (call after the bike's spec / preset changed; the rig
## also notices a changed wheelbase on its own within half a second).
func rebuild_mounts() -> void:
	if mounts != null:
		_mounts = mounts
	else:
		_mounts = RiderMounts.from_bike(_bike)
		# A placeholder bike whose bar is part of the fork-lower node moves the
		# bar with the axle; follow it so the hands stay on what is drawn.
		_mounts.grips_follow_front_axle = _find_bike_visual(^"Fork") != null \
				and _find_bike_visual(^"Bars") == null
	if _bike != null and _bike.has_method(&"get_spec"):
		var spec: Dictionary = _bike.get_spec()
		var rider: Dictionary = spec.get("rider", {})
		_rider_mass = rider.get("mass", 78.0)
	_grip_l = _mounts.grip_left
	_grip_r = _mounts.grip_right


func get_mounts() -> RiderMounts:
	return _mounts


## Contract dictionary (docs/PHASE2_CONTRACTS.md): trick, phase, extension,
## hold_time, feet_on_pegs, hands_on_bars, leg_out. The same Dictionary
## instance is returned every call - read it, do not store or modify it.
func get_trick_state() -> Dictionary:
	if _ragdoll != null:
		var s := _tricks.get_state(0.0)
		s[&"feet_on_pegs"] = 0
		s[&"hands_on_bars"] = 0
		return s
	return _tricks.get_state(_leg.value)


## Input pressed. The request stays pending while held and starts once the
## bike has been airborne for TrickController.min_air_time. `mirror` picks
## the left-hand variant of one-sided tricks. False = unknown id / no rider.
func request_trick(id: StringName, mirror := false) -> bool:
	if _ragdoll != null:
		return false
	return _tricks.request(id, mirror)


## Input released: the limbs start coming back.
func release_trick() -> void:
	_tricks.release()


## -1 = left leg out, +1 = right, 0 = automatic. Ground only.
func set_manual_leg_out(side: float) -> void:
	_leg.manual = clampf(side, -1.0, 1.0)


func get_leg_out() -> float:
	return _leg.value


func is_airborne() -> bool:
	return _airborne


func is_ragdolled() -> bool:
	return _ragdoll != null


func get_ragdoll() -> RiderRagdoll:
	return _ragdoll


func get_trick_controller() -> TrickController:
	return _tricks


func get_trick_library() -> TrickLibrary:
	return _tricks.library


func get_leg_out_controller() -> LegOutController:
	return _leg


func get_skeleton() -> Skeleton3D:
	return _skel


## The placeholder's skinned mesh (null with a replacement character).
func get_mesh_instance() -> MeshInstance3D:
	return _mesh


## Bone origin in rig space (= bike body frame), by B index.
func get_bone_position(bone: int) -> Vector3:
	return _O[bone]


## Where the hands should be right now (steered grip centres, rig space).
func get_grip_position(right: bool) -> Vector3:
	return _grip_r if right else _grip_l


## Hand / foot contact points of the current pose (rig space): the palm
## centre and the ball of the foot.
func get_hand_position(right: bool) -> Vector3:
	var b := B.HAND_R if right else B.HAND_L
	return _O[b] + _D[b] * (_rest_dir(b) * HAND_LEN * 0.9 * _scale)


## Throw the rider off now (ragdoll) and emit bailed(reason).
func bail(reason: StringName = &"crash") -> void:
	if _ragdoll != null:
		return
	_tricks.reset()
	bailed.emit(reason)
	_start_ragdoll()


## Delete the ragdoll and put the rider back on the bike. Call it after
## resetting the bike (it also happens automatically, see `auto_recover`).
func recover() -> void:
	if _ragdoll != null:
		remove_child(_ragdoll)
		_ragdoll.queue_free()
		_ragdoll = null
		_skel.top_level = false
		_skel.transform = Transform3D.IDENTITY
	_tricks.reset()
	_leg.reset()
	_stand = 0.0
	_bob = 0.0
	_bob_vel = 0.0
	_look = 0.0
	_accel_pitch = 0.0
	_have_prev = false
	_was_airborne = false
	_pose_valid = false
	_pose_count = 0
	if _bike != null and is_instance_valid(_bike) and _skel != null:
		_solve_pose(0.0, _bike.get_telemetry())
		_write_bones()
		if is_inside_tree():
			_skel.reset_physics_interpolation()


# ------------------------------------------------------------------ tick ---

func _physics_process(delta: float) -> void:
	if _bike == null or not is_instance_valid(_bike):
		_bike = null
		_poll += 1
		if _poll % 60 == 0:
			bind_bike(get_tree().get_first_node_in_group(&"player_bike"))
		return
	_last_dt = delta
	_poll += 1
	if _poll % 60 == 0:
		_housekeeping()

	var t: Dictionary = _bike.get_telemetry()
	var crashed: bool = t.get(&"crashed", false)
	var pos: Vector3 = _bike.global_position
	var teleported := _have_prev and pos.distance_squared_to(_prev_position) > 9.0

	if _ragdoll != null:
		_tick_ragdoll(delta, crashed, teleported)
		_prev_position = pos
		return

	if not crashed:
		_crash_handled = false
	elif not _crash_handled:
		_handle_crash(int(t.get(&"crash_reason", 0)))
		if _ragdoll != null:
			_prev_position = pos
			return

	_airborne = t.get(&"airborne", false)
	if _was_airborne and not _airborne:
		_tricks.touchdown()          # may emit bailed -> ragdoll
	_was_airborne = _airborne
	if _ragdoll != null:
		_prev_position = pos
		return

	_tricks.update(delta, _airborne, t.get(&"air_time", 0.0))
	_leg.auto_enabled = auto_leg_out
	_leg.dab_enabled = foot_down_when_stopped
	_leg.update(delta, t, _tricks.is_active())
	_write_bike(_tricks.feet_off(), _tricks.hands_off(), _leg.value)

	if teleported:
		_have_prev = false
		_pose_count = 0
		_bob = 0.0
		_bob_vel = 0.0
	_solve_pose(delta, t)
	_write_bones()
	_prev_position = pos


func _write_bike(feet_off: float, hands_off: float, leg_out: float) -> void:
	if _has_feet_off:
		_bike.feet_off = feet_off
	if _has_hands_off:
		_bike.hands_off = hands_off
	if _has_leg_out:
		_bike.leg_out = leg_out


func _housekeeping() -> void:
	# The core stream adds these properties later; pick them up when they appear.
	_has_feet_off = &"feet_off" in _bike
	_has_hands_off = &"hands_off" in _bike
	_has_leg_out = &"leg_out" in _bike
	if mounts == null and _bike.has_method(&"get_wheel_rest_position"):
		var front: Vector3 = _bike.get_wheel_rest_position(0)
		if not front.is_equal_approx(_mounts.steer_pivot):
			rebuild_mounts()
	if hide_bike_placeholder:
		var placeholder := _find_bike_visual(^"Rider") as Node3D
		if placeholder != null and placeholder.visible:
			placeholder.visible = false


func _find_bike_visual(child: NodePath) -> Node:
	if _bike == null:
		return null
	for node in _bike.get_children():
		if node is Node3D and not node.is_queued_for_deletion() and String(node.name).contains("Visual"):
			var found := node.get_node_or_null(child)
			if found != null:
				return found
	return null


# ---------------------------------------------------------------- pose -----

static func _rot(yaw_right: float, pitch_forward: float, roll_right: float) -> Basis:
	return Basis.from_euler(Vector3(-pitch_forward, -yaw_right, -roll_right), EULER_ORDER_YXZ)


## Orthonormal frame with +Y along `y`; `hint` fixes the roll about it
## (identity for y = up, hint = back).
static func _frame(y: Vector3, hint: Vector3) -> Basis:
	var yn := y.normalized()
	var x := yn.cross(hint)
	var xl := x.length()
	if xl < 1e-4:
		x = yn.cross(Vector3.BACK)
		xl = x.length()
		if xl < 1e-4:
			x = yn.cross(Vector3.RIGHT)
			xl = x.length()
	x /= xl
	return Basis(x, yn, x.cross(yn))


static func _smooth(x: float) -> float:
	x = clampf(x, 0.0, 1.0)
	return x * x * (3.0 - 2.0 * x)


func _rest_dir(bone: int) -> Vector3:
	# Direction of the bone in the rest pose, skeleton space.
	var child := BONE_CHILD[bone]
	if child >= 0:
		var d := _rest_off[child]
		if d.length_squared() > 1e-8:
			return d.normalized()
	if bone == B.HEAD:
		return Vector3.UP
	if bone == B.FOOT_L or bone == B.FOOT_R:
		return Vector3.FORWARD
	return _rest_dir(BONE_PARENT[bone])   # hands continue the forearm


func _limb_target(limb: int, base: Vector3, pelvis: Vector3, bars: Vector3, weight: float) -> Vector3:
	if weight <= 0.0:
		return base
	var trick := _tricks.trick
	var anchor := base
	match trick.limb_anchor[limb]:
		TrickDef.Anchor.PELVIS:
			anchor = pelvis
		TrickDef.Anchor.BARS:
			anchor = bars
		TrickDef.Anchor.TAIL:
			anchor = _mounts.tail_grab
		TrickDef.Anchor.SEAT:
			anchor = _mounts.seat
	var goal := anchor + trick.limb_offset[limb] * _scale
	var ctrl := (base + goal) * 0.5 + trick.limb_via[limb] * (2.0 * _scale)
	var iw := 1.0 - weight
	return base * (iw * iw) + ctrl * (2.0 * iw * weight) + goal * (weight * weight)


## Last tick's joint positions are kept (bail velocities): the two arrays
## trade places and the solve overwrites every entry of the new `_O`.
func _swap_pose_buffers() -> void:
	var previous := _O_prev
	_O_prev = _O
	_O = previous


func _solve_pose(dt: float, t: Dictionary) -> void:
	_swap_pose_buffers()
	_pose_count = _pose_count + 1 if dt > 0.0 else 0
	var m := _mounts
	var s := _scale
	var off: Vector3 = t.get(&"rider_offset", Vector3.ZERO)
	var lean: float = t.get(&"lean_angle", 0.0)
	var bike_pitch: float = t.get(&"pitch_angle", 0.0)
	var speed: float = t.get(&"speed", 0.0)
	var airborne: bool = t.get(&"airborne", false)
	var steer: float = _bike.get_steer_angle() if _has_steer else t.get(&"steer_angle", 0.0)
	var surface: int = t.get(&"rear_surface", 0)
	var trick := _tricks.trick
	var w := _tricks.pose_weight() if trick != null else 0.0
	var leg_out := _leg.value
	var dab := _leg.dab
	var leg_w := _smooth(absf(leg_out))
	var dab_w := _smooth(absf(dab))

	# --- smoothed drivers ---------------------------------------------------
	var susp_v := absf(t.get(&"front_susp_velocity", 0.0)) + absf(t.get(&"rear_susp_velocity", 0.0))
	var blend_slow := minf(dt * 3.0, 1.0)
	_rough = lerpf(_rough, clampf(susp_v * 0.6, 0.0, 1.0), blend_slow)
	var is_loose := surface >= SURFACE_LOOSE_FIRST and surface <= SURFACE_LOOSE_LAST
	_loose = move_toward(_loose, 1.0 if is_loose else 0.0, dt * 3.0)
	var stand_target := maxf(1.0 if airborne else 0.0, clampf(_rough * 1.5, 0.0, 1.0))
	stand_target = maxf(stand_target, clampf(absf(off.z) / (0.12 * s), 0.0, 1.0))
	stand_target = maxf(stand_target, clampf(-off.y / (0.05 * s), 0.0, 1.0))
	if is_loose and speed > 5.0:
		stand_target = maxf(stand_target, 0.55)
	stand_target *= 1.0 - clampf(absf(leg_out) + absf(dab), 0.0, 1.0)   # sit down to put a leg out
	stand_target = maxf(stand_target, w)
	_stand = move_toward(_stand, stand_target, dt * 4.0)
	var st := _smooth(_stand)

	# Pelvis-on-legs spring driven by the bike's acceleration along its up axis.
	var accel_up := 0.0
	var accel_long: float = t.get(&"accel_long", 0.0)
	if _has_velocity and dt > 0.0:
		var v: Vector3 = _bike.linear_velocity
		if _have_prev:
			var up: Vector3 = (_bike as Node3D).global_basis.y
			accel_up = clampf((v - _prev_velocity).dot(up) / dt, -60.0, 60.0)
		_prev_velocity = v
		_have_prev = true
	if dt > 0.0:
		var omega := TAU * bob_frequency
		var push := -accel_up * bob_coupling * omega * omega * (0.3 + 0.7 * st)
		_bob_vel += (-omega * omega * _bob - 2.0 * bob_damping * omega * _bob_vel + push) * dt
		_bob += _bob_vel * dt
		if _bob < -0.16 * s:
			_bob = -0.16 * s
			_bob_vel = maxf(_bob_vel, 0.0)
		elif _bob > 0.07 * s:
			_bob = 0.07 * s
			_bob_vel = minf(_bob_vel, 0.0)
		_accel_pitch = lerpf(_accel_pitch, clampf(accel_long, -12.0, 12.0) * 0.012, minf(dt * 6.0, 1.0))
		var look := clampf(steer * 0.5 + lean * 0.45, -0.7, 0.7)
		_look = lerpf(_look, look, minf(dt * 8.0, 1.0))

	# --- steering: grips turn about the head axis ---------------------------
	var steer_rot := Basis(m.steer_axis, -steer)
	var pivot := m.steer_pivot
	var axle_shift := Vector3.ZERO
	if m.grips_follow_front_axle and _has_wheel_xf:
		var axle: Transform3D = _bike.get_wheel_transform(0)
		axle_shift = axle.origin - pivot
	_grip_l = pivot + axle_shift + steer_rot * (m.grip_left - pivot)
	_grip_r = pivot + axle_shift + steer_rot * (m.grip_right - pivot)
	var bars := (_grip_l + _grip_r) * 0.5
	# The wrist sits behind and a little above the grip (hand wraps the bar).
	var wrist_off := steer_rot * Vector3(0.0, 0.03 * s, 0.075 * s)
	var wrist_l := _grip_l + wrist_off
	var wrist_r := _grip_r + wrist_off

	# --- torso ----------------------------------------------------------------
	var pelvis := m.seat + Vector3(0.0, 0.10 * s, 0.0)
	pelvis += Vector3(0.0, 0.17, -0.02) * (st * s)
	pelvis += Vector3(off.x * shift_visual_gain, off.y * crouch_visual_gain, off.z * shift_visual_gain)
	pelvis.y += _bob
	pelvis.z -= 0.09 * s * leg_w
	pelvis.x += sin(lean) * 0.05 * s * (1.0 - _loose) + signf(leg_out) * 0.03 * s * leg_w
	var pitch := lerpf(0.36, 0.68, st) - off.z * 0.9 + clampf(bike_pitch, -0.6, 1.0) * 0.45 + _accel_pitch
	pitch -= 0.10 * leg_w
	# Dirt: the bike leans under an upright rider. Asphalt: lean in with it.
	var roll := -lean * lerpf(-0.12, 0.40, _loose) + off.x * 1.2
	var yaw := steer * 0.25
	if trick != null:
		pelvis += trick.pelvis_offset * (w * s)
		pitch += trick.torso_pitch * w
		roll += trick.torso_roll * w
		yaw += trick.torso_yaw * w
	pitch = clampf(pitch, -0.2, 1.45)
	roll = clampf(roll, -0.6, 0.6)
	_D[B.PELVIS] = _rot(yaw * 0.3, pitch * 0.55, roll * 0.5)
	_D[B.SPINE] = _rot(yaw * 0.65, pitch * 0.85, roll * 0.8)
	_D[B.CHEST] = _rot(yaw, pitch * 1.1, roll)

	# Offsets from the pelvis origin to hips and shoulders in this posture.
	var hip_l := _D[B.PELVIS] * _rest_off[B.UPPER_LEG_L]
	var hip_r := _D[B.PELVIS] * _rest_off[B.UPPER_LEG_R]
	var chest_rel := _D[B.PELVIS] * _rest_off[B.SPINE] + _D[B.SPINE] * _rest_off[B.CHEST]
	var sho_l := chest_rel + _D[B.CHEST] * _rest_off[B.UPPER_ARM_L]
	var sho_r := chest_rel + _D[B.CHEST] * _rest_off[B.UPPER_ARM_R]

	# --- limb targets ---------------------------------------------------------
	var wl_hand_l := _tricks.limb_weight(TrickDef.Limb.HAND_L) if trick != null else 0.0
	var wl_hand_r := _tricks.limb_weight(TrickDef.Limb.HAND_R) if trick != null else 0.0
	var wl_foot_l := _tricks.limb_weight(TrickDef.Limb.FOOT_L) if trick != null else 0.0
	var wl_foot_r := _tricks.limb_weight(TrickDef.Limb.FOOT_R) if trick != null else 0.0
	var ankle_off := Vector3(0.0, 0.085 * s, 0.07 * s)
	var peg_l := m.peg_left + ankle_off
	var peg_r := m.peg_right + ankle_off
	var arm_len := (_len_upper_arm + _len_lower_arm) * max_limb_stretch
	var leg_len := (_len_upper_leg + _len_lower_leg) * max_limb_stretch

	# Keep the limbs that hold on within reach: pull the whole body toward
	# the pegs first, then toward the grips (hands win).
	var fix := Vector3.ZERO
	if wl_foot_l < 0.5 and leg_w * float(leg_out < 0.0) + dab_w * float(dab < 0.0) < 0.5:
		fix = _reach_fix(pelvis + hip_l, peg_l, leg_len, fix)
	if wl_foot_r < 0.5 and leg_w * float(leg_out > 0.0) + dab_w * float(dab > 0.0) < 0.5:
		fix = _reach_fix(pelvis + hip_r, peg_r, leg_len, fix)
	pelvis += fix
	fix = Vector3.ZERO
	if wl_hand_l < 0.5:
		fix = _reach_fix(pelvis + sho_l, wrist_l, arm_len, fix)
	if wl_hand_r < 0.5:
		fix = _reach_fix(pelvis + sho_r, wrist_r, arm_len, fix)
	pelvis += fix

	# Forward kinematics of the spine.
	_O[B.PELVIS] = pelvis
	_O[B.SPINE] = pelvis + _D[B.PELVIS] * _rest_off[B.SPINE]
	_O[B.CHEST] = pelvis + chest_rel
	_O[B.NECK] = _O[B.CHEST] + _D[B.CHEST] * _rest_off[B.NECK]
	_O[B.UPPER_ARM_L] = pelvis + sho_l
	_O[B.UPPER_ARM_R] = pelvis + sho_r
	_O[B.UPPER_LEG_L] = pelvis + hip_l
	_O[B.UPPER_LEG_R] = pelvis + hip_r

	# --- arms -----------------------------------------------------------------
	var chest := _D[B.CHEST]
	var elbow_up := lerpf(-0.25, 0.40, st)
	var hand_dir := steer_rot * Vector3(0.0, -0.37, -0.93)
	wrist_l = _limb_target(TrickDef.Limb.HAND_L, wrist_l, pelvis, bars, wl_hand_l)
	wrist_r = _limb_target(TrickDef.Limb.HAND_R, wrist_r, pelvis, bars, wl_hand_r)
	_solve_arm(B.UPPER_ARM_L, wrist_l, chest * Vector3(-0.9, elbow_up, 0.5), hand_dir,
			steer_rot * Vector3.LEFT, wl_hand_l)
	_solve_arm(B.UPPER_ARM_R, wrist_r, chest * Vector3(0.9, elbow_up, 0.5), hand_dir,
			steer_rot * Vector3.RIGHT, wl_hand_r)

	# --- legs -----------------------------------------------------------------
	var ankle_l := _limb_target(TrickDef.Limb.FOOT_L, peg_l, pelvis, bars, wl_foot_l)
	var ankle_r := _limb_target(TrickDef.Limb.FOOT_R, peg_r, pelvis, bars, wl_foot_r)
	var free_l := wl_foot_l
	var free_r := wl_foot_r
	var ground_n := Vector3.UP
	if leg_w > 0.0 or dab_w > 0.0:
		# Ground plane under the bike, in rig space.
		var ground_p := Vector3(0.0, m.peg_left.y - 0.38 * s, 0.0)
		if t.get(&"rear_grounded", false) and t.has(&"rear_contact_point"):
			var inv := (_bike as Node3D).global_transform.affine_inverse()
			ground_p = inv * (t[&"rear_contact_point"] as Vector3)
			ground_n = (inv.basis * (t.get(&"rear_contact_normal", Vector3.UP) as Vector3)).normalized()
		if leg_w > 0.0:
			# Inside foot forward and out, skimming just above the ground.
			var side := signf(leg_out)
			var peg := m.peg_right if side > 0.0 else m.peg_left
			var skim := peg + Vector3(side * 0.36, 0.0, -0.52) * s
			skim -= ground_n * ((skim - ground_p).dot(ground_n) - 0.14 * s)
			if side > 0.0:
				ankle_r = ankle_r.lerp(skim, leg_w)
				free_r = maxf(free_r, leg_w)
			else:
				ankle_l = ankle_l.lerp(skim, leg_w)
				free_l = maxf(free_l, leg_w)
		if dab_w > 0.0:
			# Foot flat on the ground beside the bike.
			var side := signf(dab)
			var peg := m.peg_right if side > 0.0 else m.peg_left
			var down := peg + Vector3(side * 0.24, 0.0, -0.06) * s
			down -= ground_n * ((down - ground_p).dot(ground_n) - 0.09 * s)
			if side > 0.0:
				ankle_r = ankle_r.lerp(down, dab_w)
			else:
				ankle_l = ankle_l.lerp(down, dab_w)
	var pel := _D[B.PELVIS]
	var knee_out := (trick.knee_out * w) if trick != null else 0.0
	_solve_leg(B.UPPER_LEG_L, ankle_l, pel * Vector3(-0.30 - knee_out, 0.25, -1.0), free_l, ground_n)
	_solve_leg(B.UPPER_LEG_R, ankle_r, pel * Vector3(0.30 + knee_out, 0.25, -1.0), free_r, ground_n)

	# --- head -----------------------------------------------------------------
	var chest_pitch := pitch * 1.1
	var head_yaw := clampf(yaw * 0.5 + _look + (trick.head_yaw * w if trick != null else 0.0), yaw - 1.1, yaw + 1.1)
	var head_roll := clampf(-lean * head_level, roll - 0.5, roll + 0.5)
	var head_pitch := clampf(bike_pitch * 0.7 + 0.08, chest_pitch - 1.0, chest_pitch + 0.35)
	_D[B.NECK] = _rot((yaw + head_yaw) * 0.5, (chest_pitch + head_pitch) * 0.5, (roll + head_roll) * 0.5)
	_D[B.HEAD] = _rot(head_yaw, head_pitch, head_roll)
	_O[B.HEAD] = _O[B.NECK] + _D[B.NECK] * _rest_off[B.HEAD]
	_pose_valid = true


## Adds to `fix` the shift that brings `root` within `reach` of `target`.
static func _reach_fix(root: Vector3, target: Vector3, reach: float, fix: Vector3) -> Vector3:
	var to := target - (root + fix)
	var dist := to.length()
	if dist > reach:
		fix += to * ((dist - reach) / dist)
	return fix


func _solve_arm(upper: int, wrist: Vector3, pole: Vector3, hand_dir: Vector3, hand_hint: Vector3, free: float) -> void:
	var lower := upper + 1
	var hand := upper + 2
	var root := _O[upper]
	_ik.solve(root, wrist, pole, _len_upper_arm, _len_lower_arm, max_limb_stretch)
	_O[lower] = _ik.mid
	_O[hand] = _ik.end
	var fore := _ik.end - _ik.mid
	_D[upper] = _frame(_ik.mid - root, _ik.bend) * _rest_frame_inv[upper]
	_D[lower] = _frame(fore, _ik.bend) * _rest_frame_inv[lower]
	# On the bar the hand wraps the grip; a free hand just continues the forearm.
	if free >= 1.0:
		_D[hand] = _D[lower]
	else:
		var dir := hand_dir if free <= 0.0 else hand_dir.lerp(fore.normalized(), free)
		_D[hand] = _frame(dir, hand_hint) * _rest_frame_inv[hand]


func _solve_leg(upper: int, ankle: Vector3, pole: Vector3, free: float, up: Vector3) -> void:
	var lower := upper + 1
	var foot := upper + 2
	var root := _O[upper]
	_ik.solve(root, ankle, pole, _len_upper_leg, _len_lower_leg, max_limb_stretch)
	_O[lower] = _ik.mid
	_O[foot] = _ik.end
	var shin := _ik.end - _ik.mid
	_D[upper] = _frame(_ik.mid - root, _ik.bend) * _rest_frame_inv[upper]
	_D[lower] = _frame(shin, _ik.bend) * _rest_frame_inv[lower]
	# Foot: flat on the peg (toes slightly down); a free foot hangs square to the shin.
	var flat_dir := Vector3(0.0, -0.12, -1.0)
	if free <= 0.0:
		_D[foot] = _frame(flat_dir, up) * _rest_frame_inv[foot]
	else:
		var shin_n := shin.normalized()
		var loose_dir := _ik.bend - shin_n * 0.25
		_D[foot] = _frame(flat_dir.lerp(loose_dir, free), up.lerp(-shin_n, free)) * _rest_frame_inv[foot]


func _write_bones() -> void:
	for i in B.COUNT:
		var g := _D[i] * _rest_gb[i]
		_G[i] = g
		var parent := BONE_PARENT[i]
		var idx := _bone_idx[i]
		if parent >= 0:
			var parent_g := _G[parent] * _anc_to_parent[i]
			_skel.set_bone_pose_rotation(idx, (parent_g.inverse() * g).get_rotation_quaternion())
		else:
			var local := _root_parent_inv * Transform3D(g, _O[i])
			_skel.set_bone_pose_position(idx, local.origin)
			_skel.set_bone_pose_rotation(idx, local.basis.get_rotation_quaternion())


# -------------------------------------------------------------- ragdoll ----

const _CRASH_TRICK_BAIL := 6   # ebike::CrashReason::TrickBail


func _on_bike_crashed(reason: int = 0) -> void:
	if _ragdoll == null and not _crash_handled:
		_handle_crash(reason)


func _handle_crash(reason: int = 0) -> void:
	_crash_handled = true
	_tricks.reset()
	_leg.reset()
	# The core throws the bike when the rider lands with limbs still off it;
	# that is a trick bail, not an ordinary crash.
	bailed.emit(&"landed_mid_trick" if reason == _CRASH_TRICK_BAIL else &"crash")
	_start_ragdoll()
	if _ragdoll != null:
		_rag_bike_crashed = true


func _on_trick_started(id: StringName) -> void:
	trick_started.emit(id)


func _on_trick_completed(id: StringName, hold_time: float, extension: float) -> void:
	trick_completed.emit(id, hold_time, extension)


func _on_sketchy_landing(id: StringName, extension: float) -> void:
	sketchy_landing.emit(id, extension)


func _on_trick_bailed(reason: StringName) -> void:
	# Tell the bike on this very tick that nobody is holding on.
	_write_bike(1.0, 1.0, 0.0)
	bailed.emit(reason)
	if bail_on_bad_landing:
		_start_ragdoll()


func _start_ragdoll() -> void:
	if not ragdoll_enabled or _ragdoll != null or _skel == null or not is_inside_tree():
		return
	if not _pose_valid and _bike != null:
		_solve_pose(0.0, _bike.get_telemetry())
		_write_bones()
	var xf := global_transform
	var basis := xf.basis.orthonormalized()
	var bike_v := Vector3.ZERO
	var bike_w := Vector3.ZERO
	if _bike != null and is_instance_valid(_bike):
		if _has_velocity:
			bike_v = _bike.linear_velocity
		if _has_ang_velocity:
			bike_w = _bike.angular_velocity
	var pop := basis * bail_pop_velocity
	var inv_dt := 1.0 / maxf(_last_dt, 1e-4)

	_rag_points.resize(RiderRagdoll.Point.COUNT)
	_rag_velocities.resize(RiderRagdoll.Point.COUNT)
	_rag_point(RiderRagdoll.Point.PELVIS, B.PELVIS, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.CHEST, B.CHEST, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.NECK, B.NECK, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.HEAD_TOP, B.HEAD, _D[B.HEAD] * (_rest_dir(B.HEAD) * HEAD_LEN * _scale), xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.SHOULDER_L, B.UPPER_ARM_L, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.ELBOW_L, B.LOWER_ARM_L, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.HAND_L, B.HAND_L, _D[B.HAND_L] * (_rest_dir(B.HAND_L) * HAND_LEN * _scale), xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.SHOULDER_R, B.UPPER_ARM_R, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.ELBOW_R, B.LOWER_ARM_R, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.HAND_R, B.HAND_R, _D[B.HAND_R] * (_rest_dir(B.HAND_R) * HAND_LEN * _scale), xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.HIP_L, B.UPPER_LEG_L, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.KNEE_L, B.LOWER_LEG_L, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.FOOT_L, B.FOOT_L, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.HIP_R, B.UPPER_LEG_R, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.KNEE_R, B.LOWER_LEG_R, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.FOOT_R, B.FOOT_R, Vector3.ZERO, xf, basis, bike_v, bike_w, pop, inv_dt)

	_ragdoll = RiderRagdoll.new()
	_ragdoll.body_layer = ragdoll_layer
	_ragdoll.body_mask = ragdoll_mask
	_ragdoll.build(_rag_points, _rag_velocities, _rider_mass, basis.x)
	_ragdoll.settled.connect(_on_ragdoll_settled)
	add_child(_ragdoll)

	# From here the skeleton is posed in world space from the bodies.
	for i in B.COUNT:
		var body := _ragdoll.bodies[BONE_SEG[i]]
		_rag_rel[i] = body.transform.basis.inverse() * (basis * _D[i])
	var pelvis_body := _ragdoll.bodies[RiderRagdoll.Seg.PELVIS]
	_rag_pelvis_local = pelvis_body.transform.affine_inverse() * _rag_points[RiderRagdoll.Point.PELVIS]
	_skel.top_level = true
	_skel.global_transform = Transform3D.IDENTITY
	_rag_bike_crashed = false
	_rag_age = 0.0
	_rag_settled_for = -1.0
	_pose_from_ragdoll()
	_skel.reset_physics_interpolation()
	_write_bike(1.0, 1.0, 0.0)
	ragdoll_started.emit()


func _rag_point(point: int, bone: int, tip: Vector3, xf: Transform3D, basis: Basis,
		bike_v: Vector3, bike_w: Vector3, pop: Vector3, inv_dt: float) -> void:
	var world := xf * (_O[bone] + tip)
	_rag_points[point] = world
	var limb_v := Vector3.ZERO
	if _pose_count >= 2:
		limb_v = (basis * (_O[bone] - _O_prev[bone])) * inv_dt
	_rag_velocities[point] = bike_v + bike_w.cross(world - xf.origin) + limb_v.limit_length(8.0) + pop


func _on_ragdoll_settled() -> void:
	_rag_settled_for = 0.0
	ragdoll_settled.emit()


func _tick_ragdoll(delta: float, crashed: bool, teleported: bool) -> void:
	_rag_age += delta
	if _rag_settled_for >= 0.0:
		_rag_settled_for += delta
	if crashed:
		_rag_bike_crashed = true
		_crash_handled = true      # this crash already has its bail
	_write_bike(1.0, 1.0, 0.0)
	if auto_recover:
		var done := teleported or (_rag_bike_crashed and not crashed)
		if not _rag_bike_crashed and (_rag_settled_for >= bail_recover_delay or _rag_age >= bail_recover_timeout):
			done = true
		if done:
			recover()
			return
	if not _ragdoll.is_frozen():
		_pose_from_ragdoll()


func _pose_from_ragdoll() -> void:
	var bodies := _ragdoll.bodies
	for i in B.COUNT:
		_D[i] = bodies[BONE_SEG[i]].global_basis * _rag_rel[i]
	_O[B.PELVIS] = bodies[RiderRagdoll.Seg.PELVIS].global_transform * _rag_pelvis_local
	_write_bones()


# ---------------------------------------------------------- construction ---

func _setup_skeleton() -> void:
	if not skeleton_path.is_empty():
		_skel = get_node_or_null(skeleton_path) as Skeleton3D
		if _skel == null:
			push_warning("RiderRig: skeleton_path does not point to a Skeleton3D; building the placeholder")
	if _skel == null:
		_build_placeholder()
	_cache_skeleton()


func _build_placeholder() -> void:
	_skel = Skeleton3D.new()
	_skel.name = "Skeleton3D"
	for i in B.COUNT:
		_skel.add_bone(BONE_NAMES[i])
	for i in B.COUNT:
		var parent := BONE_PARENT[i]
		if parent >= 0:
			_skel.set_bone_parent(i, parent)
		var origin := REST_POS[i] * _scale
		if parent >= 0:
			origin -= REST_POS[parent] * _scale
		_skel.set_bone_rest(i, Transform3D(Basis.IDENTITY, origin))
	_skel.reset_bone_poses()
	add_child(_skel)

	var builder := RiderMeshBuilder.new()
	_mesh = MeshInstance3D.new()
	_mesh.name = "Body"
	_mesh.mesh = builder.build(_scale, jersey_color, pants_color, boot_color, helmet_color)
	_mesh.skin = _skel.create_skin_from_rest_transforms()
	_mesh.extra_cull_margin = 1.0
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.vertex_color_is_srgb = true
	mat.roughness = 0.78
	_mesh.material_override = mat
	_skel.add_child(_mesh)
	_mesh.skeleton = _mesh.get_path_to(_skel)


func _cache_skeleton() -> void:
	_bone_idx.resize(B.COUNT)
	_rest_off.resize(B.COUNT)
	_O.resize(B.COUNT)
	_O_prev.resize(B.COUNT)
	_rest_gb.resize(B.COUNT)
	_rest_frame_inv.resize(B.COUNT)
	_anc_to_parent.resize(B.COUNT)
	_D.resize(B.COUNT)
	_G.resize(B.COUNT)
	_rag_rel.resize(B.COUNT)
	var rest_origin := PackedVector3Array()
	rest_origin.resize(B.COUNT)
	for i in B.COUNT:
		var idx := _skel.find_bone(BONE_NAMES[i])
		if idx < 0:
			push_error("RiderRig: skeleton has no bone '%s'" % BONE_NAMES[i])
			idx = 0
		_bone_idx[i] = idx
		var rest := _skel.get_bone_global_rest(idx)
		_rest_gb[i] = rest.basis.orthonormalized()
		rest_origin[i] = rest.origin
		_D[i] = Basis.IDENTITY
		_G[i] = _rest_gb[i]
		_rag_rel[i] = Basis.IDENTITY
	for i in B.COUNT:
		var parent := BONE_PARENT[i]
		_rest_off[i] = rest_origin[i] - rest_origin[parent] if parent >= 0 else rest_origin[i]
		# Bones between this one and its logical parent (clavicles, extra
		# spine joints) are treated as rigidly attached to the logical parent.
		var real_parent := _skel.get_bone_parent(_bone_idx[i])
		if parent >= 0:
			var real_basis := _skel.get_bone_global_rest(real_parent).basis.orthonormalized() if real_parent >= 0 else Basis.IDENTITY
			_anc_to_parent[i] = _rest_gb[parent].inverse() * real_basis
		else:
			_anc_to_parent[i] = Basis.IDENTITY
			_root_parent_inv = _skel.get_bone_global_rest(real_parent).affine_inverse() if real_parent >= 0 else Transform3D.IDENTITY
	for i in B.COUNT:
		_rest_frame_inv[i] = _frame(_rest_dir(i), REST_HINT[i]).inverse()
		_O[i] = rest_origin[i]
		_O_prev[i] = rest_origin[i]
	_len_upper_arm = _rest_off[B.LOWER_ARM_L].length()
	_len_lower_arm = _rest_off[B.HAND_L].length()
	_len_upper_leg = _rest_off[B.LOWER_LEG_L].length()
	_len_lower_leg = _rest_off[B.FOOT_L].length()
	if _mesh == null:
		# Adopted character: scale the poses to its leg length.
		_scale = (_len_upper_leg + _len_lower_leg) / 0.815

class_name RiderRig
extends Node3D
## Procedural, physically coupled rider: a complete human body (helmet, torso,
## arms, gloved hands with fingers, legs, boots) on a Skeleton3D, posed every
## physics tick. Hands and feet are held on the grips / pegs by analytic
## two-bone IK; everything between them is a physical layer
## (RiderBodyDynamics: spring-damper masses driven by the bike's real
## accelerations) plus the direct response to the player's controls (lean,
## steer, weight shift, throttle wrist, brake fingers). Also the trick state
## machine, leg-out cornering and the ragdoll bail. See res://rider/README.md.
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
## A wheelie stance (StanceLibrary.WHEELIE_IDS) started / is fully gone.
## reason: &"released", &"wheelie_ended", &"switched", &"reset".
signal stance_started(id: StringName, mirror: bool)
signal stance_ended(id: StringName, hold_time: float, reason: StringName)
## Arcade only: an air trick was brought back to the pegs / bars because the
## ground was `time_to_ground` s away.
signal peg_snapped(trick: StringName, time_to_ground: float)

const GROUP := &"player_rider"

enum B {
	PELVIS, SPINE, CHEST, NECK, HEAD,
	UPPER_ARM_L, LOWER_ARM_L, HAND_L,
	UPPER_ARM_R, LOWER_ARM_R, HAND_R,
	UPPER_LEG_L, LOWER_LEG_L, FOOT_L,
	UPPER_LEG_R, LOWER_LEG_R, FOOT_R,
	FINGERS_L, FINGERS_R,
	COUNT,
}
## Bones a replacement character may leave out.
const FIRST_OPTIONAL_BONE := B.FINGERS_L

## Bone names a replacement character must provide (extra bones are fine).
const BONE_NAMES: Array[StringName] = [
	&"pelvis", &"spine", &"chest", &"neck", &"head",
	&"upper_arm_l", &"lower_arm_l", &"hand_l",
	&"upper_arm_r", &"lower_arm_r", &"hand_r",
	&"upper_leg_l", &"lower_leg_l", &"foot_l",
	&"upper_leg_r", &"lower_leg_r", &"foot_r",
	&"fingers_l", &"fingers_r",
]
## Logical parent (index into B) - parents always come first.
const BONE_PARENT: PackedInt32Array = [
	-1, B.PELVIS, B.SPINE, B.CHEST, B.NECK,
	B.CHEST, B.UPPER_ARM_L, B.LOWER_ARM_L,
	B.CHEST, B.UPPER_ARM_R, B.LOWER_ARM_R,
	B.PELVIS, B.UPPER_LEG_L, B.LOWER_LEG_L,
	B.PELVIS, B.UPPER_LEG_R, B.LOWER_LEG_R,
	B.HAND_L, B.HAND_R,
]
## Bone whose origin is this bone's far end (-1 = end bone).
const BONE_CHILD: PackedInt32Array = [
	B.SPINE, B.CHEST, B.NECK, B.HEAD, -1,
	B.LOWER_ARM_L, B.HAND_L, -1,
	B.LOWER_ARM_R, B.HAND_R, -1,
	B.LOWER_LEG_L, B.FOOT_L, -1,
	B.LOWER_LEG_R, B.FOOT_R, -1,
	-1, -1,
]
## Knuckle line relative to the wrist (right hand; mirror X for the left).
const FINGER_PIVOT := Vector3(0.030, -0.106, 0.0)
## Rest pose, skeleton space: 1.78 m adult standing, facing -Z, arms hanging,
## boot soles at y = 0. Thigh 0.43, shin 0.43, upper arm 0.31, forearm 0.26,
## hip joints 0.18 apart, shoulder joints 0.38.
const REST_POS: Array[Vector3] = [
	Vector3(0.0, 0.975, 0.0), Vector3(0.0, 1.09, 0.0), Vector3(0.0, 1.25, 0.0),
	Vector3(0.0, 1.48, 0.0), Vector3(0.0, 1.56, 0.0),
	Vector3(-0.19, 1.43, 0.0), Vector3(-0.215, 1.12, 0.0), Vector3(-0.232, 0.857, 0.0),
	Vector3(0.19, 1.43, 0.0), Vector3(0.215, 1.12, 0.0), Vector3(0.232, 0.857, 0.0),
	Vector3(-0.09, 0.945, 0.0), Vector3(-0.09, 0.515, 0.0), Vector3(-0.09, 0.085, 0.0),
	Vector3(0.09, 0.945, 0.0), Vector3(0.09, 0.515, 0.0), Vector3(0.09, 0.085, 0.0),
	Vector3(-0.232 - 0.030, 0.857 - 0.106, 0.0), Vector3(0.232 + 0.030, 0.857 - 0.106, 0.0),
]
## Leg length (hip -> ankle) of the rest pose above.
const REST_LEG_LENGTH := 0.86
## "Second axis" of each bone in the rest pose (skeleton space). Spine and
## arms: backward. Legs: forward (the way the knee points). Feet: up.
const REST_HINT: Array[Vector3] = [
	Vector3.BACK, Vector3.BACK, Vector3.BACK, Vector3.BACK, Vector3.BACK,
	Vector3.BACK, Vector3.BACK, Vector3.BACK,
	Vector3.BACK, Vector3.BACK, Vector3.BACK,
	Vector3.FORWARD, Vector3.FORWARD, Vector3.UP,
	Vector3.FORWARD, Vector3.FORWARD, Vector3.UP,
	Vector3.BACK, Vector3.BACK,
]
## Ragdoll segment that carries each bone.
const BONE_SEG: PackedInt32Array = [
	RiderRagdoll.Seg.PELVIS, RiderRagdoll.Seg.PELVIS, RiderRagdoll.Seg.CHEST,
	RiderRagdoll.Seg.HEAD, RiderRagdoll.Seg.HEAD,
	RiderRagdoll.Seg.UPPER_ARM_L, RiderRagdoll.Seg.LOWER_ARM_L, RiderRagdoll.Seg.LOWER_ARM_L,
	RiderRagdoll.Seg.UPPER_ARM_R, RiderRagdoll.Seg.LOWER_ARM_R, RiderRagdoll.Seg.LOWER_ARM_R,
	RiderRagdoll.Seg.UPPER_LEG_L, RiderRagdoll.Seg.LOWER_LEG_L, RiderRagdoll.Seg.LOWER_LEG_L,
	RiderRagdoll.Seg.UPPER_LEG_R, RiderRagdoll.Seg.LOWER_LEG_R, RiderRagdoll.Seg.LOWER_LEG_R,
	RiderRagdoll.Seg.LOWER_ARM_L, RiderRagdoll.Seg.LOWER_ARM_R,
]
const SURFACE_LOOSE_FIRST := 4   # hardpack
const SURFACE_LOOSE_LAST := 8    # grass
const FOOT_LEN := 0.19
const GRAVITY := 9.81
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
## Riding-gear colours: an index into RiderMeshBuilder.KITS, or -1 to use the
## four colours below. Remote players get a kit from their entity id.
@export var kit_preset := 0
@export var jersey_color := Color(0.15, 0.2, 0.55)
@export var pants_color := Color(0.10, 0.10, 0.12)
@export var boot_color := Color(0.04, 0.04, 0.05)
@export var helmet_color := Color(0.9, 0.9, 0.92)
## Camera distance (m) beyond which the cheap mesh is drawn.
@export var lod_distance := 22.0
## Hide the bike's own placeholder rider (a node named "Rider" under a
## child of the bike whose name contains "Visual").
@export var hide_bike_placeholder := true

@export_group("Body motion")
## The sim moves the rider's centre of mass; a real rider's hips move further.
@export var shift_visual_gain := 1.6
@export var crouch_visual_gain := 1.3
## Overall strength of the physical layer (RiderBodyDynamics): 0 = statue,
## 1 = as tuned. Fine tuning: get_dynamics() exposes every spring.
@export_range(0.0, 2.0) var dynamics_gain := 1.0
## Extra hang-off of the upper body when leaned over at speed on tarmac.
@export_range(0.0, 2.0) var hang_off := 1.0
## How far the shoulders follow the lean / steer inputs (0 = not at all).
@export_range(0.0, 2.0) var input_response := 1.0
## Radians the throttle hand rolls at full throttle.
@export var throttle_wrist_roll := 0.5
## 0 = head rolls with the bike, 1 = head stays level with the horizon.
@export_range(0.0, 1.0) var head_level := 0.75
## Arms / legs never go straighter than this fraction of their length, nor
## fold tighter than the second (elbow / knee flexion limits).
@export_range(0.8, 1.0) var max_limb_stretch := 0.975
@export_range(0.0, 0.6) var min_arm_fold := 0.30
@export_range(0.0, 0.6) var min_leg_fold := 0.40
## Elbows / knees swing at most this fast (rad/s) around the limb's axis: an
## IK pole change can never pop a joint from one tick to the next.
@export var joint_swing_rate := 14.0

@export_group("Tricks")
## Touching down with a trick open past TrickController.bail_extension
## throws the rider off.
@export var bail_on_bad_landing := true
@export var auto_leg_out := true
@export var foot_down_when_stopped := true
## Arcade auto peg-snap: an air trick that is still open when the bike is
## about to touch down is brought back to the pegs / bars by itself.
## -1 = in Arcade handling only (HandlingControl, else the bike's assist
## preset), 0 = never, 1 = always.
@export_range(-1, 1) var peg_snap_mode := -1
## Seconds before the predicted touchdown at which the limbs start back.
@export var peg_snap_lead := 0.30
## They are back on the bike this long before it (the scorer's late-feet margin is 0.12 s).
@export var peg_snap_margin := 0.13
## What counts as ground for the prediction ray.
@export_flags_3d_physics var peg_snap_mask := 1

@export_group("Stances")
## Wheelie stances need the rear wheel down, the front up and at least this
## much pitch (rad). RiderInput routes the stance keys with the same number.
@export var stance_min_pitch := 0.07
## Pose the rider from the grind controller's stance (fifty_fifty / feeble / smith).
@export var grind_stances := true
## A foot / hand counts as on its peg / grip within this distance (m, at 1.78 m).
@export var limb_on_distance := 0.05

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
## Seconds the body takes to blend from where the ragdoll lay back onto the
## bike (only when it is within `recover_blend_radius` m; else it snaps).
@export var recover_blend_time := 0.45
@export var recover_blend_radius := 2.5

@export_group("Remote")
## Riders of bikes in group "remote_bikes" (other players) are solved less
## often with distance from the camera: every tick up to this many metres,
## every 3rd up to 3x that, every 8th beyond.
@export var remote_full_rate_distance := 30.0

var _bike: Node
var _mounts: RiderMounts
var _skel: Skeleton3D
var _mesh: MeshInstance3D
var _mesh_far: MeshInstance3D
var _tricks: TrickController
var _stance: StanceController
var _leg := LegOutController.new()
var _ik := TwoBoneIK.new()
var _dyn := RiderBodyDynamics.new()
var _ragdoll: RiderRagdoll

# Bike capabilities (duck typing resolved once in bind_bike).
var _has_steer := false
var _has_wheel_xf := false
var _has_velocity := false
var _has_ang_velocity := false
var _has_feet_off := false
var _has_hands_off := false
var _has_leg_out := false
var _has_stance_offset := false  # EBikeBody3D.set_stance_offset(Vector3)
var _has_inputs := false         # steer / throttle / brakes / body_* inputs readable
var _has_throttle := false
var _bike_3d := false
var _remote := false
var _rider_mass := 78.0
var _shift_lat := 0.16
var _shift_fore := 0.22
var _shift_aft := 0.30

# Skeleton tables, indexed by B.
var _bone_idx := PackedInt32Array()
var _rest_gb: Array[Basis] = []          # rest global basis
var _rest_off := PackedVector3Array()    # rest origin - logical parent's rest origin (skeleton space)
var _rest_frame_inv: Array[Basis] = []
var _anc_to_parent: Array[Basis] = []    # rest basis of the real parent, relative to the logical parent
var _root_parent_inv := Transform3D.IDENTITY
var _len_upper_arm := 0.31
var _len_lower_arm := 0.26
var _len_upper_leg := 0.43
var _len_lower_leg := 0.43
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
var _look := 0.0
var _hang := 0.0              # signed hang-off, + = right
var _prev_velocity := Vector3.ZERO
var _prev_ang_velocity := Vector3.ZERO
var _prev_position := Vector3.ZERO
var _have_prev := false
var _frame_accel := Vector3.ZERO       # what the masses feel, bike axes (see RiderBodyDynamics)
var _frame_ang_accel := Vector3.ZERO
var _was_airborne := false
var _airborne := false
var _crash_handled := false
var _poll := 0
var _last_dt := 1.0 / 120.0
var _grip_l := Vector3.ZERO
var _grip_r := Vector3.ZERO
# Controls as the body shows them (smoothed).
var _in_throttle := 0.0
var _in_front_brake := 0.0
var _in_rear_brake := 0.0
var _in_steer := 0.0
var _in_steer_slow := 0.0
var _in_lat := 0.0
var _in_fore := 0.0
var _in_lat_pre := 0.0
# Weight shift / leg-out as posed: a short low-pass, so a reversal of either
# changes the body's velocity gradually (the sources move at fixed rates).
var _off_s := Vector3.ZERO
var _leg_s := 0.0
var _dab_s := 0.0
var _soft_valid := false
var _k_soft := 0.0
var _torso_pitch := 0.0       # last solved chest pitch (rad, + = forward), for tests / tuning
var _torso_roll := 0.0
# Elbow / knee swing limiter: last bend direction per limb (arm L, arm R, leg L, leg R).
var _bend_prev: Array[Vector3] = [Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO]
var _bend_cos := 1.0
var _solve_dt := 0.0
# Low-pass coefficients 1 - exp(-dt / tau), re-derived when dt changes.
var _rate_dt := -1.0
var _k_accel := 0.0
var _k_ang := 0.0
var _k_hand := 0.0
var _k_body := 0.0
var _k_steer := 0.0
var _k_steer_slow := 0.0
var _k_rough := 0.0
var _k_look := 0.0
var _k_hang := 0.0
# Remote level of detail.
var _tick_div := 1
var _tick_phase := 0
var _dt_acc := 0.0

# Ragdoll bookkeeping.
var _rag_rel: Array[Basis] = []
var _rag_pelvis_local := Vector3.ZERO
var _rag_bike_crashed := false
var _rag_age := 0.0
var _rag_settled_for := -1.0
var _rag_points := PackedVector3Array()
var _rag_velocities := PackedVector3Array()
# Blend from the ragdoll's last pose back onto the bike.
var _skel_origin := Vector3.ZERO          # world position of the skeleton node while ragdolled
var _blend_left := 0.0
var _blend_time := 0.0
var _blend_D: Array[Basis] = []
var _blend_pelvis := Vector3.ZERO

# The pose being blended in this tick: the air trick, else the wheelie stance.
var _pose_def: TrickDef
# Ground plane under the bike, rig space (leg-out, foot-down, foot drag).
var _ground_p := Vector3.ZERO
var _ground_n := Vector3.UP
# Where each wrist / ankle is when it is on its grip / peg (rig space, last solve).
var _mt_wrist_l := Vector3.ZERO
var _mt_wrist_r := Vector3.ZERO
var _mt_ankle_l := Vector3.ZERO
var _mt_ankle_r := Vector3.ZERO
var _limb_state := {
	"left_foot_on": true, "right_foot_on": true, "left_hand_on": true, "right_hand_on": true,
	"feet_on": 2, "hands_on": 2,
	"left_foot_dist": 0.0, "right_foot_dist": 0.0, "left_hand_dist": 0.0, "right_hand_dist": 0.0,
}
var _stance_offset_sent := Vector3.ZERO
# Arcade peg-snap.
## Tests: a Callable returning the seconds until touchdown (INF = none in
## sight) replaces the physics ray.
var touchdown_probe: Callable
var _snap_armed := false
var _snapped := false
var _ray: PhysicsRayQueryParameters3D
# Grind stance layer (posture only): weight per StanceLibrary.GRIND_IDS, the
# side the bike leans to, and the summed posture.
var _grind_source: Object
var _grind_defs: Array[StanceDef] = []
var _gw := PackedFloat32Array([0.0, 0.0, 0.0])
var _grind_w := 0.0
var _g_side := 1.0
var _g_side_raw := 1.0
var _gl_pelvis := Vector3.ZERO
var _gl_pitch := 0.0
var _gl_roll := 0.0
var _gl_yaw := 0.0
var _gl_head_yaw := 0.0
var _gl_knee := 0.0
var _grind_pose := {"grinding": false, "stance": &"", "weight": 0.0, "side": 1.0}
var _remote_trick := &""          # apply_remote_state(): what was last asked for
var _remote_stance := &""
var _remote_stance_mirror := false


func _init() -> void:
	_tricks = TrickController.new()
	_tricks.trick_started.connect(_on_trick_started)
	_tricks.trick_completed.connect(_on_trick_completed)
	_tricks.sketchy_landing.connect(_on_sketchy_landing)
	_tricks.bailed.connect(_on_trick_bailed)
	_stance = StanceController.new()
	_stance.stance_started.connect(_on_stance_started)
	_stance.stance_ended.connect(_on_stance_ended)
	for id in StanceLibrary.GRIND_IDS:
		_grind_defs.append(_stance.library.get_stance(id))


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
	# The first ragdoll of a process is expensive: pay for it while loading.
	# (Rendered runs only: a headless test may quit before the dummy is freed.)
	if ragdoll_enabled and DisplayServer.get_name() != "headless":
		RiderRagdoll.prewarm(self)


# ------------------------------------------------------------- public API ---

## Attach to a bike (duck-typed: get_telemetry() is the only hard requirement).
func bind_bike(bike: Node) -> void:
	if _bike != null and is_instance_valid(_bike) and _bike.has_signal(&"crashed") \
			and _bike.is_connected(&"crashed", _on_bike_crashed):
		_bike.disconnect(&"crashed", _on_bike_crashed)
	_bike = bike
	_reset_motion()
	if _bike == null:
		return
	_bike_3d = _bike is Node3D
	_has_steer = _bike.has_method(&"get_steer_angle")
	_has_wheel_xf = _bike.has_method(&"get_wheel_transform")
	_has_velocity = &"linear_velocity" in _bike
	_has_ang_velocity = &"angular_velocity" in _bike
	_has_feet_off = &"feet_off" in _bike
	_has_hands_off = &"hands_off" in _bike
	_has_leg_out = &"leg_out" in _bike
	_has_stance_offset = _bike.has_method(&"set_stance_offset")
	_stance_offset_sent = Vector3.ZERO
	_stance.reset()
	_snap_armed = false
	_ray = null
	_find_grind_source()
	# The controls the player gives the bike (EBikeBody3D properties). AI and
	# remote bikes do not have them: the body then reads them off the motion.
	_has_throttle = &"throttle" in _bike
	_has_inputs = _has_throttle and &"front_brake" in _bike and &"rear_brake" in _bike \
			and &"body_lat" in _bike and &"body_fore" in _bike and &"steer" in _bike
	_remote = _bike.is_in_group(&"remote_bikes")
	_rate_dt = -1.0
	_tick_div = 1
	if _remote and kit_preset >= 0 and &"entity_id" in _bike:
		set_kit(int(_bike.entity_id))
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
		# The sim's own weight-shift range: the body's "full lean" matches it.
		_shift_lat = maxf(float(rider.get("shift_lat", 0.16)), 0.02)
		_shift_fore = maxf(float(rider.get("shift_fore", 0.22)), 0.02)
		_shift_aft = maxf(float(rider.get("shift_aft", 0.30)), 0.02)
	_grip_l = _mounts.grip_left
	_grip_r = _mounts.grip_right
	_hide_placeholder()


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


## The replicated rider of a remote bike (NetWorldView calls it every frame
## with RemoteBikeProxy.get_remote_state(); docs/NETWORK.md 8.2):
## { trick, phase (1 entering / 2 held show it), mirror, leg_out,
##   stance (wheelie stance id, &"" = none), stance_mirror, kit (-1 = keep) }.
## The controls (brakes, weight shift, bars) and the grind are read off the
## proxy like off any bike, so they need nothing here.
func apply_remote_state(state: Dictionary) -> void:
	if _ragdoll != null:
		_remote_trick = &""
		_remote_stance = &""
		return
	var phase := int(state.get(&"phase", 0))
	var want: StringName = state.get(&"trick", &"") if (phase == 1 or phase == 2) else &""
	if want != _remote_trick:
		_remote_trick = want
		if want == &"":
			_tricks.release()
		else:
			_tricks.request(want, bool(state.get(&"mirror", false)))
	var stance_id: StringName = state.get(&"stance", &"")
	var stance_mirror := bool(state.get(&"stance_mirror", false))
	if stance_id != _remote_stance or (stance_id != &"" and stance_mirror != _remote_stance_mirror):
		if stance_id == &"":
			_stance.release()
		elif _stance.get_stance_id() != stance_id or _stance.mirrored != stance_mirror or _remote_stance == &"":
			_stance.request(stance_id, stance_mirror, true)
		_remote_stance = stance_id
		_remote_stance_mirror = stance_mirror
	var leg := float(state.get(&"leg_out", 0.0))
	_leg.manual = clampf(leg, -1.0, 1.0) if absf(leg) > 0.05 else 0.0
	var kit := int(state.get(&"kit", -1))
	if kit >= 0 and kit != kit_preset and kit_preset >= 0:
		set_kit(kit)


## A wheelie stance (StanceLibrary.WHEELIE_IDS: foot_drag, knee_knock,
## knee_to_knee_hop, side_saddle, seat_stander). Taken only while the front
## wheel is up with the rear on the ground; it lets go by itself when the
## wheelie ends, on a crash, on release_stance(), or when the same stance is
## requested again while still held. Another id replaces it. `mirror` = the
## left-hand variant. False = unknown id, not in a wheelie, or no rider.
func request_stance(id: StringName, mirror := false) -> bool:
	if _ragdoll != null or _bike == null or not is_instance_valid(_bike) or _tricks.is_active():
		return false
	return _stance.request(id, mirror, _in_wheelie(_bike.get_telemetry()))


## Input released: the stance is shown for its min_hold, then the limbs return.
func release_stance() -> void:
	_stance.release()


## { id (&"" = none), mirror, phase (0 idle, 1 entering, 2 held, 3 exiting),
##   extension 0..1, hold_time (s held), time (s since it started),
##   feet_off, hands_off (what the bike is told), com_offset (Vector3, what
##   set_stance_offset() gets) }. The same Dictionary every call: read it, do
## not keep or modify it.
func get_stance_state() -> Dictionary:
	return _stance.get_state()


func get_stance_controller() -> StanceController:
	return _stance


func get_stance_library() -> StanceLibrary:
	return _stance.library


## What the grind layer is showing: { grinding, stance (&"fifty_fifty" /
## &"feeble" / &"smith", &"" off a rail), weight 0..1, side (+1 = the bike
## leans right) }. Reused Dictionary.
func get_grind_pose_state() -> Dictionary:
	return _grind_pose


## Per-limb contact, measured on the solved pose (the ankle against its peg,
## the wrist against its grip), not taken from the trick id:
## { left_foot_on, right_foot_on, left_hand_on, right_hand_on: bool,
##   feet_on, hands_on: int 0..2,
##   left_foot_dist, right_foot_dist, left_hand_dist, right_hand_dist: m }.
## A leg out in a corner or a foot down at a stop is off its peg too; in a
## ragdoll everything is off. Reused Dictionary: read it, do not keep it.
func get_limb_state() -> Dictionary:
	var d := _limb_state
	var tol := limb_on_distance * _scale
	var fl := INF
	var fr := INF
	var hl := INF
	var hr := INF
	if _ragdoll == null and _pose_valid:
		fl = _O[B.FOOT_L].distance_to(_mt_ankle_l)
		fr = _O[B.FOOT_R].distance_to(_mt_ankle_r)
		hl = _O[B.HAND_L].distance_to(_mt_wrist_l)
		hr = _O[B.HAND_R].distance_to(_mt_wrist_r)
	d[&"left_foot_on"] = fl <= tol
	d[&"right_foot_on"] = fr <= tol
	d[&"left_hand_on"] = hl <= tol
	d[&"right_hand_on"] = hr <= tol
	d[&"feet_on"] = int(fl <= tol) + int(fr <= tol)
	d[&"hands_on"] = int(hl <= tol) + int(hr <= tol)
	d[&"left_foot_dist"] = fl
	d[&"right_foot_dist"] = fr
	d[&"left_hand_dist"] = hl
	d[&"right_hand_dist"] = hr
	return d


## True when the Arcade peg-snap would act on a trick started now.
func is_peg_snap_enabled() -> bool:
	if peg_snap_mode >= 0:
		return peg_snap_mode > 0
	if _remote or _bike == null or not is_instance_valid(_bike):
		return false
	if is_inside_tree():
		var control := get_tree().get_first_node_in_group(&"handling_control")
		if control != null and &"mode" in control and bool(control.get(&"managed")):
			return int(control.get(&"mode")) == HandlingMode.ARCADE
	return HandlingMode.bike_matches(_bike, HandlingMode.ARCADE)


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


## The built body mesh (null with a replacement character). `far` = the
## distance LOD.
func get_mesh_instance(far := false) -> MeshInstance3D:
	return _mesh_far if far else _mesh


## The physical layer (springs, gains, limits): tune it here, then call
## get_dynamics().invalidate().
func get_dynamics() -> RiderBodyDynamics:
	return _dyn


## What the body's masses feel right now, bike axes, m/s^2: the bike's
## acceleration beyond standing still under gravity (+Z = braking,
## +Y = compression, -9.81 on Y = free fall).
func get_frame_acceleration() -> Vector3:
	return _frame_accel


## 0 = seated .. 1 = standing on the pegs.
func get_stance() -> float:
	return _stand


## Chest pitch (rad, + = forward) and roll (+ = right) of the last solve.
func get_torso_pitch() -> float:
	return _torso_pitch


func get_torso_roll() -> float:
	return _torso_roll


## The controls as the body shows them (smoothed): steer, lean, fore -1..1,
## throttle, front_brake, rear_brake 0..1. New Dictionary: not for per-tick use.
func get_control_state() -> Dictionary:
	return {&"steer": _in_steer, &"lean": _in_lat, &"fore": _in_fore, &"throttle": _in_throttle,
		&"front_brake": _in_front_brake, &"rear_brake": _in_rear_brake, &"from_inputs": _has_inputs}


func is_remote() -> bool:
	return _remote


## True while the body is blending from the ragdoll back onto the bike.
func is_reseating() -> bool:
	return _blend_left > 0.0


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


## Switch the riding gear to RiderMeshBuilder.KITS[index] (wraps).
func set_kit(index: int) -> void:
	kit_preset = posmod(index, RiderMeshBuilder.KITS.size())
	_apply_meshes()


## Throw the rider off now (ragdoll) and emit bailed(reason).
func bail(reason: StringName = &"crash") -> void:
	if _ragdoll != null:
		return
	_tricks.reset()
	_stance.reset()
	bailed.emit(reason)
	_start_ragdoll()
	# A bail the bike did not cause (hit by a car, scripted): the bike goes
	# down with it - riderless it would otherwise ride on. The native core
	# reports CRASH_FORCED; the rig is already ragdolled, so its own crash
	# handler does nothing more.
	if reason != &"crash" and _bike != null and is_instance_valid(_bike) and _bike.has_method(&"force_crash") \
			and _bike.has_method(&"get_telemetry") and not bool(_bike.call(&"get_telemetry").get("crashed", false)):
		_bike.call(&"force_crash")


## Delete the ragdoll and put the rider back on the bike. Call it after
## resetting the bike (it also happens automatically, see `auto_recover`).
func recover() -> void:
	var blend := false
	if _ragdoll != null:
		# Where the body lies, in the bike's frame: the re-seat blends from it.
		if recover_blend_time > 0.0 and is_inside_tree() and _pose_valid:
			var xf := global_transform
			var inv := xf.basis.orthonormalized().inverse()
			var pelvis := xf.affine_inverse() * _O[B.PELVIS]
			if pelvis.is_finite() and pelvis.length() < recover_blend_radius:
				blend = true
				_blend_pelvis = pelvis
				for i in B.COUNT:
					_blend_D[i] = (inv * _D[i]).orthonormalized()
		remove_child(_ragdoll)
		_ragdoll.queue_free()
		_ragdoll = null
		_skel.top_level = false
		_skel.transform = Transform3D.IDENTITY
		_skel_origin = Vector3.ZERO
	_tricks.reset()
	_stance.reset()
	_send_stance_offset(Vector3.ZERO)
	_leg.reset()
	_stand = 0.0
	_look = 0.0
	_hang = 0.0
	_reset_motion()
	_was_airborne = false
	_pose_valid = false
	_pose_count = 0
	_blend_time = recover_blend_time
	_blend_left = recover_blend_time if blend else 0.0
	if _bike != null and is_instance_valid(_bike) and _skel != null:
		_solve_pose(0.0, _bike.get_telemetry())
		if _blend_left > 0.0:
			_apply_blend()
		_write_bones()
		if is_inside_tree():
			_skel.reset_physics_interpolation()


## Forget every velocity / acceleration history (teleport, re-seat, rebind).
func _reset_motion() -> void:
	_have_prev = false
	_frame_accel = Vector3.ZERO
	_frame_ang_accel = Vector3.ZERO
	_dyn.reset()
	for i in 4:
		_bend_prev[i] = Vector3.ZERO
	_tick_phase = 0
	_dt_acc = 0.0
	_soft_valid = false


# ------------------------------------------------------------------ tick ---

func _physics_process(delta: float) -> void:
	if _bike == null or not is_instance_valid(_bike):
		_bike = null
		_poll += 1
		if _poll % 60 == 0:
			bind_bike(get_tree().get_first_node_in_group(&"player_bike"))
		return
	_poll += 1
	if _poll % 60 == 0:
		_housekeeping()
	# Other players far from the camera: solve every 3rd / 8th tick.
	if _tick_div > 1:
		_dt_acc += delta
		_tick_phase += 1
		if _tick_phase < _tick_div:
			return
		_tick_phase = 0
		delta = _dt_acc
		_dt_acc = 0.0
	_last_dt = delta

	var t: Dictionary = _bike.get_telemetry()
	var crashed: bool = t.get(&"crashed", false)
	var pos: Vector3 = (_bike as Node3D).global_position if _bike_3d else Vector3.ZERO
	var teleported := _have_prev and pos.distance_squared_to(_prev_position) > 9.0 * float(_tick_div * _tick_div)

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

	# A wheelie stance holds the limbs until it has let go: an air trick
	# requested meanwhile waits for it.
	_stance.update(delta, _in_wheelie(t), _airborne)
	var stance_on := _stance.phase != StanceController.Phase.IDLE
	_tricks.update(delta, _airborne and not stance_on, t.get(&"air_time", 0.0))
	if _snap_armed and _airborne and not _snapped and _tricks.phase != TrickController.Phase.IDLE:
		_update_peg_snap()
	_leg.auto_enabled = auto_leg_out
	_leg.dab_enabled = foot_down_when_stopped
	_leg.update(delta, t, _tricks.is_active() or stance_on)
	if stance_on:
		_write_bike(maxf(_tricks.feet_off(), _stance.feet_off()), maxf(_tricks.hands_off(), _stance.hands_off()), _leg.value)
		_send_stance_offset(_stance.com_offset())
	else:
		_write_bike(_tricks.feet_off(), _tricks.hands_off(), _leg.value)
		_send_stance_offset(Vector3.ZERO)
	if _grind_source != null or _grind_w > 0.0:
		_update_grind(delta)

	if teleported:
		_reset_motion()
		_pose_count = 0
		_blend_left = 0.0
	_solve_pose(delta, t)
	if _blend_left > 0.0:
		_blend_left -= delta
		if _blend_left > 0.0:
			_apply_blend()
	_write_bones()
	_prev_position = pos


func _write_bike(feet_off: float, hands_off: float, leg_out: float) -> void:
	if _has_feet_off:
		_bike.feet_off = feet_off
	if _has_hands_off:
		_bike.hands_off = hands_off
	if _has_leg_out:
		_bike.leg_out = leg_out


## The stance's centre-of-mass shift goes to the sim (body frame, +Z back);
## only changes are sent, and zero once when it is over.
func _send_stance_offset(offset: Vector3) -> void:
	if offset == _stance_offset_sent:
		return
	_stance_offset_sent = offset
	if _has_stance_offset:
		_bike.call(&"set_stance_offset", offset)


## Front wheel up, rear wheel on the ground, not crashed.
func _in_wheelie(t: Dictionary) -> bool:
	if t.get(&"crashed", false) or t.get(&"airborne", false):
		return false
	var pitch: float = t.get(&"pitch_angle", 0.0)
	if t.has(&"front_grounded") and t.has(&"rear_grounded"):
		return bool(t[&"rear_grounded"]) and not bool(t[&"front_grounded"]) and pitch > stance_min_pitch
	return pitch > stance_min_pitch * 2.0


# --------------------------------------------------------------- peg snap ---

## Seconds until a wheel meets the ground on the present trajectory, looking
## `peg_snap_lead` ahead (INF = not within that): one ray per wheel from the
## bottom of the tyre along the ballistic chord.
func predict_touchdown() -> float:
	if touchdown_probe.is_valid():
		return float(touchdown_probe.call())
	if not (_has_velocity and _bike_3d and is_inside_tree()):
		return INF
	var body := _bike as Node3D
	var space := body.get_world_3d().direct_space_state
	if space == null:
		return INF
	if _ray == null:
		_ray = PhysicsRayQueryParameters3D.new()
		if _bike is CollisionObject3D:
			_ray.exclude = [(_bike as CollisionObject3D).get_rid()]
	_ray.collision_mask = peg_snap_mask
	var horizon := peg_snap_lead + 0.05
	var v: Vector3 = _bike.linear_velocity
	var travel := v * horizon + Vector3(0.0, -0.5 * GRAVITY * horizon * horizon, 0.0)
	var length := travel.length()
	if length < 1e-3:
		return INF
	var xf := body.global_transform
	var best := INF
	for wheel in 2:
		var from := xf.origin
		if _has_wheel_xf:
			from = xf * (_bike.get_wheel_transform(wheel) as Transform3D).origin
			from.y -= float(_bike.get_wheel_radius(wheel)) if _bike.has_method(&"get_wheel_radius") else 0.3
		_ray.from = from
		_ray.to = from + travel
		var hit := space.intersect_ray(_ray)
		if not hit.is_empty():
			best = minf(best, horizon * from.distance_to(hit[&"position"]) / length)
	return best


func _update_peg_snap() -> void:
	var ttg := predict_touchdown()
	if ttg > peg_snap_lead:
		return
	var id := _tricks.get_trick_id()
	if _tricks.snap_back(maxf(ttg - peg_snap_margin, 0.04)):
		_snapped = true
		peg_snapped.emit(id, ttg)


# ------------------------------------------------------------ grind layer ---

func _find_grind_source() -> void:
	_grind_source = null
	if _bike == null or not grind_stances:
		return
	if _bike.has_method(&"get_grind_state"):      # also a RemoteBikeProxy: the replicated grind
		_grind_source = _bike
		return
	if _remote:
		return
	for node in _bike.get_children():
		if node.has_method(&"get_grind_state"):
			_grind_source = node
			return
	if is_inside_tree():
		for node in get_tree().get_nodes_in_group(&"grind_controller"):
			if node.has_method(&"get_grind_state") and node.get(&"bike") == _bike:
				_grind_source = node
				return


## The grind stance as a posture layer: each stance's weight follows the
## controller's `stance` over ~0.2 s, the side follows the sign of the roll,
## and the three postures are summed (so a change of stance is a blend, and
## an air trick on the rail simply goes on top).
func _update_grind(dt: float) -> void:
	var grinding := false
	var id := &""
	var roll := 0.0
	if _grind_source != null:
		if not is_instance_valid(_grind_source):
			_grind_source = null
		elif grind_stances:
			var st: Variant = _grind_source.call(&"get_grind_state")
			if st is Dictionary and (st as Dictionary).get("grinding", false):
				grinding = true
				id = (st as Dictionary).get("stance", &"fifty_fifty")
				roll = (st as Dictionary).get("roll_error_deg", 0.0)
	if not grinding and _grind_w <= 0.0 and not _grind_pose[&"grinding"]:
		return      # nothing to blend out: the usual case, kept cheap
	if grinding and absf(roll) > 1.0:
		_g_side_raw = move_toward(_g_side_raw, signf(roll), dt * 4.0)
		# Eased at both ends: the counter-lean swaps sides without a jerk.
		_g_side = _g_side_raw * (1.5 - 0.5 * _g_side_raw * _g_side_raw)
	var total := 0.0
	var pelvis := Vector3.ZERO
	_gl_pitch = 0.0
	_gl_roll = 0.0
	_gl_yaw = 0.0
	_gl_head_yaw = 0.0
	_gl_knee = 0.0
	for i in 3:
		var def := _grind_defs[i]
		_gw[i] = move_toward(_gw[i], 1.0 if grinding and id == def.id else 0.0, dt / maxf(def.extend_time, 0.01))
		var w := _smooth(_gw[i])
		if w <= 0.0:
			continue
		total += w
		pelvis += Vector3(def.pelvis_offset.x * _g_side, def.pelvis_offset.y, def.pelvis_offset.z) * w
		_gl_pitch += def.torso_pitch * w
		_gl_roll += def.torso_roll * _g_side * w
		_gl_yaw += def.torso_yaw * _g_side * w
		_gl_head_yaw += def.head_yaw * _g_side * w
		_gl_knee += def.knee_out * w
	_gl_pelvis = pelvis
	_grind_w = minf(total, 1.0)
	_grind_pose[&"grinding"] = grinding
	_grind_pose[&"stance"] = id
	_grind_pose[&"weight"] = _grind_w
	_grind_pose[&"side"] = _g_side


func _housekeeping() -> void:
	# The core stream adds these properties later; pick them up when they appear.
	_has_feet_off = &"feet_off" in _bike
	_has_hands_off = &"hands_off" in _bike
	_has_leg_out = &"leg_out" in _bike
	_has_stance_offset = _bike.has_method(&"set_stance_offset")
	if _grind_source == null or not is_instance_valid(_grind_source):
		_find_grind_source()
	if mounts == null and _bike.has_method(&"get_wheel_rest_position"):
		var front: Vector3 = _bike.get_wheel_rest_position(0)
		if not front.is_equal_approx(_mounts.steer_pivot):
			rebuild_mounts()
	_hide_placeholder()
	if _remote and _bike_3d and is_inside_tree():
		var camera := get_viewport().get_camera_3d()
		var div := 1
		if camera != null:
			var dist := camera.global_position.distance_to((_bike as Node3D).global_position)
			if dist > remote_full_rate_distance * 3.0:
				div = 8
			elif dist > remote_full_rate_distance:
				div = 3
		if div != _tick_div:
			_tick_div = div
			_tick_phase = 0
			_dt_acc = 0.0


## Meshes whose material takes the dirt instance parameters (VfxDirector
## registers them with its VfxDirtAccumulator).
func get_dirt_meshes() -> Array[GeometryInstance3D]:
	var out: Array[GeometryInstance3D] = []
	if _mesh != null:
		out.append(_mesh)
	if _mesh_far != null:
		out.append(_mesh_far)
	return out


func _hide_placeholder() -> void:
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
	if bone == B.FINGERS_L:
		return _rest_dir(B.LOWER_ARM_L)
	if bone == B.FINGERS_R:
		return _rest_dir(B.LOWER_ARM_R)
	return _rest_dir(BONE_PARENT[bone])   # hands continue the forearm


func _limb_target(limb: int, base: Vector3, pelvis: Vector3, bars: Vector3, weight: float) -> Vector3:
	if weight <= 0.0:
		return base
	var trick := _pose_def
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
	if trick.limb_anchor[limb] == TrickDef.Anchor.GROUND:
		# Dropped onto the ground under the bike, at ankle height.
		goal -= _ground_n * ((goal - _ground_p).dot(_ground_n) - 0.10 * _scale)
	var ctrl := (base + goal) * 0.5 + trick.limb_via[limb] * (2.0 * _scale)
	var iw := 1.0 - weight
	return base * (iw * iw) + ctrl * (2.0 * iw * weight) + goal * (weight * weight)


## Last tick's joint positions are kept (bail velocities): the two arrays
## trade places and the solve overwrites every entry of the new `_O`.
func _swap_pose_buffers() -> void:
	var previous := _O_prev
	_O_prev = _O
	_O = previous


## The frame acceleration the rider's masses feel (see RiderBodyDynamics):
## bike specific force minus 1 g along the bike's up axis, bike axes, plus the
## bike's angular acceleration. From the body's velocities when it has them
## (any bike: local, AI, remote), else from telemetry.
func _measure_frame(dt: float, t: Dictionary) -> void:
	var raw := Vector3.ZERO
	var raw_ang := Vector3.ZERO
	if _has_velocity and _bike_3d:
		var basis := (_bike as Node3D).global_basis
		var v: Vector3 = _bike.linear_velocity
		var w: Vector3 = _bike.angular_velocity if _has_ang_velocity else Vector3.ZERO
		if _have_prev:
			var force := (v - _prev_velocity) / dt
			force.y += GRAVITY                 # specific force = acceleration - gravity
			raw = force * basis                # world -> bike axes
			raw.y -= GRAVITY                   # minus the 1 g of standing still
			raw_ang = ((w - _prev_ang_velocity) / dt) * basis
		_prev_velocity = v
		_prev_ang_velocity = w
		_have_prev = true
	else:
		raw.z = -float(t.get(&"accel_long", 0.0))
	if not raw.is_finite() or not raw_ang.is_finite():
		raw = Vector3.ZERO
		raw_ang = Vector3.ZERO
	raw = raw.clampf(-60.0, 60.0)
	raw_ang = raw_ang.clampf(-90.0, 90.0)
	_frame_accel += (raw - _frame_accel) * _k_accel
	_frame_ang_accel += (raw_ang - _frame_ang_accel) * _k_ang


## The player's controls, as the body shows them. Read from the bike when it
## has them (the same values RiderInput gave it), else estimated from what the
## bike does, so AI and remote riders move too.
func _read_controls(t: Dictionary, off: Vector3, steer_angle: float) -> void:
	var steer := 0.0
	var throttle := 0.0
	var front := 0.0
	var rear := 0.0
	var lat := 0.0
	var fore := 0.0
	if _has_inputs:
		steer = _bike.steer
		throttle = _bike.throttle
		front = _bike.front_brake
		rear = _bike.rear_brake
		lat = _bike.body_lat
		fore = _bike.body_fore
	else:
		steer = clampf(steer_angle / 0.4, -1.0, 1.0)
		# Longitudinal acceleration without the share of gravity a pitched bike feels.
		var az := _frame_accel.z + GRAVITY * sin(float(t.get(&"pitch_angle", 0.0)))
		if _has_throttle:
			throttle = _bike.throttle
		elif not _airborne:
			throttle = clampf(-az / 5.0, 0.0, 1.0)
		if not _airborne and throttle < 0.1:
			front = clampf((az - 1.5) / 6.0, 0.0, 1.0)
			rear = front * 0.6
		lat = clampf(off.x / _shift_lat, -1.0, 1.0)
		fore = clampf(-off.z / (_shift_fore if off.z < 0.0 else _shift_aft), -1.0, 1.0)
	var k := _k_hand
	_in_throttle += (clampf(throttle, 0.0, 1.0) - _in_throttle) * k
	_in_front_brake += (clampf(front, 0.0, 1.0) - _in_front_brake) * k
	_in_rear_brake += (clampf(rear, 0.0, 1.0) - _in_rear_brake) * k
	_in_lat_pre += (clampf(lat, -1.0, 1.0) - _in_lat_pre) * _k_hand
	_in_lat += (_in_lat_pre - _in_lat) * _k_body
	_in_fore += (clampf(fore, -1.0, 1.0) - _in_fore) * _k_body
	steer = clampf(steer, -1.0, 1.0)
	_in_steer += (steer - _in_steer) * _k_steer
	_in_steer_slow += (steer - _in_steer_slow) * _k_steer_slow


## Every smoothing here is 1 - exp(-dt / tau): the same motion at any tick rate.
func _update_rates(dt: float) -> void:
	_rate_dt = dt
	_bend_cos = cos(minf(joint_swing_rate * dt, 3.0)) if dt > 0.0 else -2.0
	if dt <= 0.0:
		return
	# One-tick spikes (contacts, network steps) are clipped, then smoothed
	# over ~25 ms (remote bikes: 80 ms, their velocity arrives in steps).
	_k_accel = 1.0 - exp(-dt / (0.08 if _remote else 0.025))
	_k_ang = 1.0 - exp(-dt / 0.04)
	_k_hand = 1.0 - exp(-dt / 0.06)
	_k_body = 1.0 - exp(-dt / 0.09)
	_k_soft = 1.0 - exp(-dt / 0.03)
	_k_steer = 1.0 - exp(-dt / 0.07)
	_k_steer_slow = 1.0 - exp(-dt / 0.55)
	_k_rough = 1.0 - exp(-dt * 3.0)
	_k_look = 1.0 - exp(-dt * 8.0)
	_k_hang = 1.0 - exp(-dt * 4.0)


func _solve_pose(dt: float, t: Dictionary) -> void:
	_swap_pose_buffers()
	_pose_count = _pose_count + 1 if dt > 0.0 else 0
	_solve_dt = dt
	if dt != _rate_dt:
		_update_rates(dt)
	var m := _mounts
	var s := _scale
	var off: Vector3 = t.get(&"rider_offset", Vector3.ZERO)
	if _soft_valid and dt > 0.0:
		_off_s += (off - _off_s) * _k_soft
		_leg_s += (_leg.value - _leg_s) * _k_soft
		_dab_s += (_leg.dab - _dab_s) * _k_soft
	else:
		_off_s = off
		_leg_s = _leg.value
		_dab_s = _leg.dab
		_soft_valid = true
	off = _off_s
	var lean: float = t.get(&"lean_angle", 0.0)
	var bike_pitch: float = t.get(&"pitch_angle", 0.0)
	var speed: float = t.get(&"speed", 0.0)
	var airborne: bool = t.get(&"airborne", false)
	var steer: float = _bike.get_steer_angle() if _has_steer else t.get(&"steer_angle", 0.0)
	var surface: int = t.get(&"rear_surface", 0)
	# The pose blended in: the air trick, else the wheelie stance (never both:
	# a trick waits until the stance has let go).
	var trick := _tricks.trick
	var w := _tricks.pose_weight() if trick != null else 0.0
	var hop := 0.0
	if trick == null and _stance.stance != null:
		trick = _stance.stance
		w = _stance.pose_weight()
		hop = _stance.hop()
	_pose_def = trick
	var gw := _grind_w
	var leg_out := _leg_s
	var dab := _dab_s
	var leg_w := _smooth(absf(leg_out))
	var dab_w := _smooth(absf(dab))
	var dyn := _dyn
	var dg := dynamics_gain

	# --- smoothed drivers ---------------------------------------------------
	var susp_v := absf(t.get(&"front_susp_velocity", 0.0)) + absf(t.get(&"rear_susp_velocity", 0.0))
	_rough += (clampf(susp_v * 0.6, 0.0, 1.0) - _rough) * _k_rough
	var is_loose := surface >= SURFACE_LOOSE_FIRST and surface <= SURFACE_LOOSE_LAST
	_loose = move_toward(_loose, 1.0 if is_loose else 0.0, dt * 3.0)
	# Stand on the pegs in the air, on rough ground, off-road at speed, when
	# the weight goes far forward / back or the rider crouches; sit otherwise.
	var stand_target := maxf(1.0 if airborne else 0.0, clampf(_rough * 1.5, 0.0, 1.0))
	stand_target = maxf(stand_target, clampf(absf(off.z) / (0.12 * s), 0.0, 1.0))
	stand_target = maxf(stand_target, clampf(-off.y / (0.05 * s), 0.0, 1.0))
	if is_loose and speed > 5.0:
		stand_target = maxf(stand_target, 0.55)
	stand_target *= 1.0 - clampf(absf(leg_out) + absf(dab), 0.0, 1.0)   # sit down to put a leg out
	if trick != null and trick.seated:
		stand_target *= 1.0 - w
	else:
		stand_target = maxf(stand_target, w)
	stand_target = maxf(stand_target, gw)
	_stand = move_toward(_stand, stand_target, dt * 4.0)
	var st := _smooth(_stand)

	if dt > 0.0:
		# The physical layer: what the bike's motion does to the body.
		_measure_frame(dt, t)
		dyn.step(dt, _frame_accel, _frame_ang_accel, st, s)
		_read_controls(t, off, steer)
		var look := clampf(steer * 0.5 + lean * 0.45, -0.7, 0.7)
		_look += (look - _look) * _k_look
		# Hang-off: leaned over at speed on a grippy surface, the body goes inside.
		var hang_target := _smooth((absf(lean) - 0.22) / 0.42) * _smooth((speed - 6.0) / 9.0) * (1.0 - _loose)
		if airborne:
			hang_target = 0.0
		_hang += (signf(lean) * hang_target * hang_off - _hang) * _k_hang
	var hang := _hang
	var hang_abs := absf(hang)
	var gi := input_response
	# Countersteer: the transient of the steering input, at speed, shows as a
	# push of the shoulders into the turn.
	var push := clampf(_in_steer - _in_steer_slow, -1.0, 1.0) * _smooth((speed - 3.0) / 6.0) * gi
	var lat_in := _in_lat * gi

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
	# The wrist sits behind and a little above the grip (hand wraps the bar);
	# the throttle hand rolls about the grip.
	var wrist_rest := Vector3(0.0, 0.03 * s, 0.075 * s)
	var hand_rest := Vector3(0.0, -0.37, -0.93)
	var wrist_l := _grip_l + steer_rot * wrist_rest
	var twist := Basis(Vector3.RIGHT, _in_throttle * throttle_wrist_roll)
	var wrist_r := _grip_r + steer_rot * (twist * wrist_rest)
	var hand_dir_l := steer_rot * hand_rest
	var hand_dir_r := steer_rot * (twist * hand_rest)

	# --- torso ----------------------------------------------------------------
	var pelvis := m.seat + Vector3(0.0, 0.10 * s, 0.0)
	pelvis += Vector3(0.0, 0.17, -0.02) * (st * s)
	# The sim's own centre-of-mass shift (lean / fore-aft / crouch inputs go
	# through its body servo): the hips follow it, so what is seen is what the
	# physics used.
	pelvis += Vector3(off.x * shift_visual_gain, off.y * crouch_visual_gain, off.z * shift_visual_gain)
	pelvis += dyn.pelvis * dg
	pelvis.z -= 0.09 * s * leg_w
	pelvis.x += hang * 0.04 * s + signf(leg_out) * 0.03 * s * leg_w
	var pitch := lerpf(0.36, 0.68, st) - off.z * 0.9 + clampf(bike_pitch, -0.6, 1.0) * 0.45
	pitch += dyn.torso_pitch * dg - 0.10 * leg_w + 0.10 * hang_abs
	# Dirt: the bike leans under an upright rider. Asphalt: lean in with it,
	# and hang off inside at speed. Lean input moves the shoulders with the hips.
	var roll := -lean * lerpf(-0.04, 0.40, _loose) + off.x * 0.45 + hang * 0.07
	roll += lat_in * (0.03 + 0.04 * hang_abs) + push * 0.08 + dyn.torso_roll * dg
	var yaw := steer * 0.25 + hang * 0.12 + lat_in * 0.05 + push * 0.06
	if trick != null:
		pelvis += trick.pelvis_offset * (w * s)
		pelvis.y += hop * s
		pitch += trick.torso_pitch * w
		roll += trick.torso_roll * w
		yaw += trick.torso_yaw * w
	if gw > 0.0:
		pelvis += _gl_pelvis * s
		pitch += _gl_pitch
		roll += _gl_roll
		yaw += _gl_yaw
	pitch = clampf(pitch, -0.2, 1.45)
	roll = clampf(roll, -0.6, 0.6)
	_torso_pitch = pitch * 1.1
	_torso_roll = roll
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
	var wl_hand_l := 0.0
	var wl_hand_r := 0.0
	var wl_foot_l := 0.0
	var wl_foot_r := 0.0
	var need_ground := leg_w > 0.0 or dab_w > 0.0
	if trick != null:
		var off_limbs := trick.limb_off
		wl_hand_l = w if off_limbs[TrickDef.Limb.HAND_L] != 0 else 0.0
		wl_hand_r = w if off_limbs[TrickDef.Limb.HAND_R] != 0 else 0.0
		wl_foot_l = w if off_limbs[TrickDef.Limb.FOOT_L] != 0 else 0.0
		wl_foot_r = w if off_limbs[TrickDef.Limb.FOOT_R] != 0 else 0.0
		var anchors := trick.limb_anchor
		need_ground = need_ground or anchors[0] == TrickDef.Anchor.GROUND or anchors[1] == TrickDef.Anchor.GROUND
	var ground_n := Vector3.UP
	if need_ground:
		# Ground plane under the bike, in rig space.
		_ground_p = Vector3(0.0, m.peg_left.y - 0.38 * s, 0.0)
		_ground_n = Vector3.UP
		if t.get(&"rear_grounded", false) and t.has(&"rear_contact_point") and _bike_3d:
			var inv := (_bike as Node3D).global_transform.affine_inverse()
			_ground_p = inv * (t[&"rear_contact_point"] as Vector3)
			_ground_n = (inv.basis * (t.get(&"rear_contact_normal", Vector3.UP) as Vector3)).normalized()
		ground_n = _ground_n
	var ankle_off := Vector3(0.0, 0.085 * s, 0.07 * s)
	var peg_l := m.peg_left + ankle_off
	var peg_r := m.peg_right + ankle_off
	_mt_ankle_l = peg_l
	_mt_ankle_r = peg_r
	_mt_wrist_l = wrist_l
	_mt_wrist_r = wrist_r
	var arm_full := _len_upper_arm + _len_lower_arm
	var leg_full := _len_upper_leg + _len_lower_leg
	var arm_len := arm_full * max_limb_stretch
	var leg_len := leg_full * max_limb_stretch
	var arm_min := arm_full * min_arm_fold
	var leg_min := leg_full * min_leg_fold

	# Keep the limbs that hold on within their joint range: move the whole
	# body toward (or away from) the pegs first, then the grips (hands win).
	# A limb that is letting go stops pulling gradually (no step at any weight).
	var fix := Vector3.ZERO
	var hold := (1.0 - _smooth(wl_foot_l * 1.6)) * (1.0 - leg_w * float(leg_out < 0.0)) * (1.0 - dab_w * float(dab < 0.0))
	if hold > 0.0:
		fix = _reach_fix(pelvis + hip_l, peg_l, leg_min, leg_len, fix, hold)
	hold = (1.0 - _smooth(wl_foot_r * 1.6)) * (1.0 - leg_w * float(leg_out > 0.0)) * (1.0 - dab_w * float(dab > 0.0))
	if hold > 0.0:
		fix = _reach_fix(pelvis + hip_r, peg_r, leg_min, leg_len, fix, hold)
	pelvis += fix
	fix = Vector3.ZERO
	if wl_hand_l < 0.625:
		fix = _reach_fix(pelvis + sho_l, wrist_l, arm_min, arm_len, fix, 1.0 - _smooth(wl_hand_l * 1.6))
	if wl_hand_r < 0.625:
		fix = _reach_fix(pelvis + sho_r, wrist_r, arm_min, arm_len, fix, 1.0 - _smooth(wl_hand_r * 1.6))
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
	wrist_l = _limb_target(TrickDef.Limb.HAND_L, wrist_l, pelvis, bars, wl_hand_l)
	wrist_r = _limb_target(TrickDef.Limb.HAND_R, wrist_r, pelvis, bars, wl_hand_r)
	# Fingers: wrapped round the grip; two of them reach for the lever and
	# pull it with the brake (right hand = front, left = rear).
	var curl_l := lerpf(1.30, 0.62, _smooth(_in_rear_brake * 4.0)) + 0.40 * _in_rear_brake
	var curl_r := lerpf(1.30, 0.62, _smooth(_in_front_brake * 4.0)) + 0.40 * _in_front_brake
	_solve_arm(0, B.UPPER_ARM_L, wrist_l, chest * Vector3(-0.9, elbow_up, 0.5), hand_dir_l,
			steer_rot * Vector3.LEFT, wl_hand_l, curl_l, -1.0)
	_solve_arm(1, B.UPPER_ARM_R, wrist_r, chest * Vector3(0.9, elbow_up, 0.5), hand_dir_r,
			steer_rot * Vector3.RIGHT, wl_hand_r, curl_r, 1.0)

	# --- legs -----------------------------------------------------------------
	var ankle_l := _limb_target(TrickDef.Limb.FOOT_L, peg_l, pelvis, bars, wl_foot_l)
	var ankle_r := _limb_target(TrickDef.Limb.FOOT_R, peg_r, pelvis, bars, wl_foot_r)
	var free_l := wl_foot_l
	var free_r := wl_foot_r
	# Feet that stand on something else than the pegs stay flat on it: level
	# with the seat, or with the ground for a dragging foot.
	var level_l := 0.0
	var level_r := 0.0
	if trick != null and trick.feet_flat:
		if trick.limb_anchor[TrickDef.Limb.FOOT_L] == TrickDef.Anchor.GROUND:
			level_l = free_l
		if trick.limb_anchor[TrickDef.Limb.FOOT_R] == TrickDef.Anchor.GROUND:
			level_r = free_r
		free_l = 0.0
		free_r = 0.0
	if leg_w > 0.0 or dab_w > 0.0:
		var ground_p := _ground_p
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
	var knee_out := ((trick.knee_out * w) if trick != null else 0.0) + _gl_knee * float(gw > 0.0)
	# The inside knee opens into the turn (hang-off, lean input).
	var knee_l := knee_out + maxf(-hang, 0.0) * 0.55 + maxf(-lat_in, 0.0) * 0.20
	var knee_r := knee_out + maxf(hang, 0.0) * 0.55 + maxf(lat_in, 0.0) * 0.20
	_solve_leg(2, B.UPPER_LEG_L, ankle_l, pel * Vector3(-0.30 - knee_l, 0.25, -1.0), free_l, ground_n, level_l)
	_solve_leg(3, B.UPPER_LEG_R, ankle_r, pel * Vector3(0.30 + knee_r, 0.25, -1.0), free_r, ground_n, level_r)

	# --- head -----------------------------------------------------------------
	# Levelled against the bike's lean and pitch, looking into the turn; the
	# head mass adds its own lag (nods under braking, sways after the torso).
	var chest_pitch := pitch * 1.1
	var head_yaw := clampf(yaw * 0.5 + _look + (trick.head_yaw * w if trick != null else 0.0) + _gl_head_yaw * float(gw > 0.0),
			yaw - 1.1, yaw + 1.1)
	var head_roll := clampf(-lean * head_level + dyn.head_roll * dg, roll - 0.5, roll + 0.5)
	var head_pitch := clampf(bike_pitch * 0.7 + 0.08 + (dyn.head_pitch + dyn.torso_pitch * 0.35) * dg,
			chest_pitch - 1.0, chest_pitch + 0.35)
	_D[B.NECK] = _rot((yaw + head_yaw) * 0.5, (chest_pitch + head_pitch) * 0.5, (roll + head_roll) * 0.5)
	_D[B.HEAD] = _rot(head_yaw, head_pitch, head_roll)
	_O[B.HEAD] = _O[B.NECK] + _D[B.NECK] * _rest_off[B.HEAD]
	_pose_valid = true


## Adds to `fix` the shift that brings `root` between `nearest` and `reach`
## from `target`.
static func _reach_fix(root: Vector3, target: Vector3, nearest: float, reach: float, fix: Vector3, weight := 1.0) -> Vector3:
	var to := target - (root + fix)
	var dist := to.length()
	if dist > reach:
		fix += to * ((dist - reach) / dist * weight)
	elif dist < nearest and dist > 1e-4:
		fix -= to * ((nearest - dist) / dist * weight)
	return fix


## Elbows and knees swing about the limb's axis at a bounded rate: the bend
## direction the IK wants is approached, never jumped to.
func _limit_bend(limb: int) -> void:
	var want := _ik.bend
	var prev := _bend_prev[limb]
	if _solve_dt > 0.0 and prev != Vector3.ZERO:
		# Last tick's direction, made perpendicular to today's limb axis.
		var p := prev - _ik.dir * prev.dot(_ik.dir)
		var pl := p.length()
		if pl > 1e-4:
			p /= pl
			var c := p.dot(want)
			if c < _bend_cos:
				var step := joint_swing_rate * _solve_dt
				var axis := p.cross(want)
				var al := axis.length()
				axis = axis / al if al > 1e-5 else _ik.dir
				_ik.rebend(p.rotated(axis, step))
				want = _ik.bend
	_bend_prev[limb] = want


func _solve_arm(limb: int, upper: int, wrist: Vector3, pole: Vector3, hand_dir: Vector3, hand_hint: Vector3,
		free: float, curl: float, side: float) -> void:
	var lower := upper + 1
	var hand := upper + 2
	var fingers := B.FINGERS_L if side < 0.0 else B.FINGERS_R
	var root := _O[upper]
	_ik.solve(root, wrist, pole, _len_upper_arm, _len_lower_arm, max_limb_stretch, min_arm_fold)
	_limit_bend(limb)
	_O[lower] = _ik.mid
	_O[hand] = _ik.end
	var fore := _ik.end - _ik.mid
	_D[upper] = _frame(_ik.mid - root, _ik.bend) * _rest_frame_inv[upper]
	_D[lower] = _frame(fore, _ik.bend) * _rest_frame_inv[lower]
	# On the bar the hand wraps the grip; a free hand just continues the forearm.
	if free >= 1.0:
		_D[hand] = _D[lower]
		curl = 0.45
	else:
		var dir := hand_dir if free <= 0.0 else hand_dir.lerp(fore.normalized(), free)
		_D[hand] = _frame(dir, hand_hint) * _rest_frame_inv[hand]
		curl = lerpf(curl, 0.45, free)
	# Fingers curl toward the palm (the palm faces the body in the rest pose).
	_D[fingers] = _D[hand] * Basis(Vector3.BACK, -side * curl)
	_O[fingers] = _O[hand] + _D[hand] * _rest_off[fingers]


func _solve_leg(limb: int, upper: int, ankle: Vector3, pole: Vector3, free: float, up: Vector3, level := 0.0) -> void:
	var lower := upper + 1
	var foot := upper + 2
	var root := _O[upper]
	_ik.solve(root, ankle, pole, _len_upper_leg, _len_lower_leg, max_limb_stretch, min_leg_fold)
	_limit_bend(limb)
	_O[lower] = _ik.mid
	_O[foot] = _ik.end
	var shin := _ik.end - _ik.mid
	_D[upper] = _frame(_ik.mid - root, _ik.bend) * _rest_frame_inv[upper]
	_D[lower] = _frame(shin, _ik.bend) * _rest_frame_inv[lower]
	# Foot: flat on the peg (toes slightly down); a free foot hangs square to the shin.
	var flat_dir := Vector3(0.0, -0.12, -1.0)
	if level > 0.0:
		# Sole parallel to the ground under the bike (a dragging foot).
		var n := _ground_n
		var along := Vector3.FORWARD - n * Vector3.FORWARD.dot(n)
		_D[foot] = _frame(flat_dir.lerp(along.normalized() - n * 0.05, level), up.lerp(n, level)) * _rest_frame_inv[foot]
	elif free <= 0.0:
		_D[foot] = _frame(flat_dir, up) * _rest_frame_inv[foot]
	else:
		var shin_n := shin.normalized()
		var loose_dir := _ik.bend - shin_n * 0.25
		_D[foot] = _frame(flat_dir.lerp(loose_dir, free), up.lerp(-shin_n, free)) * _rest_frame_inv[foot]


## Re-seat blend: the solved pose, pulled back toward where the ragdoll lay.
func _apply_blend() -> void:
	var k := _smooth(1.0 - _blend_left / maxf(_blend_time, 1e-3))
	for i in B.COUNT:
		_D[i] = _blend_D[i].slerp(_D[i].orthonormalized(), k)
	# Joint positions follow from the blended rotations (bones keep their
	# length), so what is reported is what is drawn.
	_O[B.PELVIS] = _blend_pelvis.lerp(_O[B.PELVIS], k)
	for i in range(1, B.COUNT):
		var parent := BONE_PARENT[i]
		_O[i] = _O[parent] + _D[parent] * _rest_off[i]


func _write_bones() -> void:
	for i in B.COUNT:
		var g := _D[i] * _rest_gb[i]
		_G[i] = g
		var parent := BONE_PARENT[i]
		var idx := _bone_idx[i]
		if idx < 0:
			continue
		if parent >= 0:
			var parent_g := _G[parent] * _anc_to_parent[i]
			_skel.set_bone_pose_rotation(idx, (parent_g.inverse() * g).get_rotation_quaternion())
		else:
			var local := _root_parent_inv * Transform3D(g, _O[i] - _skel_origin)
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
	_stance.reset()
	_leg.reset()
	# The core throws the bike when the rider lands with limbs still off it;
	# that is a trick bail, not an ordinary crash.
	bailed.emit(&"landed_mid_trick" if reason == _CRASH_TRICK_BAIL else &"crash")
	_start_ragdoll()
	if _ragdoll != null:
		_rag_bike_crashed = true


func _on_trick_started(id: StringName) -> void:
	_snapped = false
	_snap_armed = is_peg_snap_enabled()
	trick_started.emit(id)


func _on_stance_started(id: StringName, mirror: bool) -> void:
	stance_started.emit(id, mirror)


func _on_stance_ended(id: StringName, hold_time: float, reason: StringName) -> void:
	stance_ended.emit(id, hold_time, reason)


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
	if _ragdoll == null and _pose_valid:
		# No ragdoll (switched off): the limbs come back over a moment instead
		# of snapping onto the bike.
		_blend_pelvis = _O[B.PELVIS]
		for i in B.COUNT:
			_blend_D[i] = _D[i].orthonormalized()
		_blend_time = 0.30
		_blend_left = _blend_time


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

	_rag_points.resize(RiderRagdoll.Point.COUNT_WITH_TOES)
	_rag_velocities.resize(RiderRagdoll.Point.COUNT_WITH_TOES)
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
	var toe := Vector3(0.0, -0.035, -FOOT_LEN) * _scale
	_rag_point(RiderRagdoll.Point.TOE_L, B.FOOT_L, _D[B.FOOT_L] * toe, xf, basis, bike_v, bike_w, pop, inv_dt)
	_rag_point(RiderRagdoll.Point.TOE_R, B.FOOT_R, _D[B.FOOT_R] * toe, xf, basis, bike_v, bike_w, pop, inv_dt)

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
	_blend_left = 0.0
	_pose_from_ragdoll()
	_skel.reset_physics_interpolation()
	_write_bike(1.0, 1.0, 0.0)
	_send_stance_offset(Vector3.ZERO)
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
	# The skeleton node rides along with the body: culling and the LOD ranges
	# go by where the node is, not by where its bones are.
	_skel_origin = _O[B.PELVIS]
	_skel.global_transform = Transform3D(Basis.IDENTITY, _skel_origin)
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

	# One skinned surface, one material, two levels of detail by camera distance.
	var skin := _skel.create_skin_from_rest_transforms()
	_mesh = _make_body("Body", skin)
	_mesh.visibility_range_end = lod_distance
	_mesh.visibility_range_end_margin = 2.0
	_mesh_far = _make_body("BodyFar", skin)
	_mesh_far.visibility_range_begin = lod_distance
	_mesh_far.visibility_range_begin_margin = 2.0
	_apply_meshes()


func _make_body(node_name: String, skin: Skin) -> MeshInstance3D:
	var body := MeshInstance3D.new()
	body.name = node_name
	body.skin = skin
	body.material_override = RiderMeshBuilder.make_material()
	_skel.add_child(body)
	body.skeleton = body.get_path_to(_skel)
	return body


func _kit() -> Dictionary:
	if kit_preset < 0:
		return RiderMeshBuilder.custom_kit(jersey_color, pants_color, boot_color, helmet_color)
	return RiderMeshBuilder.kit(kit_preset)


func _apply_meshes() -> void:
	if _mesh == null:
		return
	var colours := _kit()
	_mesh.mesh = RiderMeshBuilder.get_mesh(_scale, colours, 0)
	_mesh_far.mesh = RiderMeshBuilder.get_mesh(_scale, colours, 1)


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
	_blend_D.resize(B.COUNT)
	var rest_origin := PackedVector3Array()
	rest_origin.resize(B.COUNT)
	for i in B.COUNT:
		var idx := _skel.find_bone(BONE_NAMES[i])
		_D[i] = Basis.IDENTITY
		_rag_rel[i] = Basis.IDENTITY
		_blend_D[i] = Basis.IDENTITY
		if idx < 0 and i >= FIRST_OPTIONAL_BONE:
			# No finger bones on this character: solved, not written.
			var hand := BONE_PARENT[i]
			_bone_idx[i] = -1
			_rest_gb[i] = _rest_gb[hand]
			rest_origin[i] = rest_origin[hand]
			_G[i] = _rest_gb[i]
			continue
		if idx < 0:
			push_error("RiderRig: skeleton has no bone '%s'" % BONE_NAMES[i])
			idx = 0
		_bone_idx[i] = idx
		var rest := _skel.get_bone_global_rest(idx)
		_rest_gb[i] = rest.basis.orthonormalized()
		rest_origin[i] = rest.origin
		_G[i] = _rest_gb[i]
	for i in B.COUNT:
		var parent := BONE_PARENT[i]
		_rest_off[i] = rest_origin[i] - rest_origin[parent] if parent >= 0 else rest_origin[i]
		# Bones between this one and its logical parent (clavicles, extra
		# spine joints) are treated as rigidly attached to the logical parent.
		var real_parent := _skel.get_bone_parent(_bone_idx[i]) if _bone_idx[i] >= 0 else -1
		if _bone_idx[i] < 0:
			_anc_to_parent[i] = Basis.IDENTITY
		elif parent >= 0:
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
		_scale = (_len_upper_leg + _len_lower_leg) / REST_LEG_LENGTH

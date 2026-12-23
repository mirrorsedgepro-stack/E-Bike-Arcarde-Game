class_name NetBikeSnapshot
extends RefCounted
## One bike state sample in engineering units: what a client streams to the
## server (MSG_BIKE_STATE) and what the server relays (MSG_BIKE_BATCH records).
## Reused, never allocated per packet. Layout and quantisation: NetCodec /
## docs/NETWORK.md 6.2.
##
## Position is chunk + local so the 16 km world never passes through a
## float32 Vector3: `chunk` = cz * 16 + cx, `local.x/.z` in [0, 1000) metres
## from the chunk corner, `local.y` = absolute height.

var seq := 0                       ## u16, per sender
var time_ms := 0                   ## sample time on the server clock (u32 ms)

var chunk := 0
var local := Vector3.ZERO
var rot := Quaternion.IDENTITY
var lin_vel := Vector3.ZERO        ## m/s world
var ang_vel := Vector3.ZERO        ## rad/s world
var steer := 0.0                   ## rad, + = right
var fork := 0.0                    ## front susp_travel_norm 0..1
var shock := 0.0                   ## rear susp_travel_norm 0..1
var spin_front := 0.0              ## rad/s
var spin_rear := 0.0
var throttle := 0.0                ## 0..1 (audio)
var motor_rpm := 0.0               ## (audio)
var flags := 0                     ## NetProtocol.BF_*
var slip_front := 0.0              ## slip ratio, clamped to +-2
var slip_rear := 0.0
var surf_front := 0                ## ebike::Surface
var surf_rear := 0
var tail_surface := 0
var crash_reason := 0
var tail_scrape_speed := 0.0       ## m/s
var landing_impact := 0.0          ## m/s
var landing_count := 0             ## u8 event counter (wraps)
var wheel_torque := 0.0            ## N m at the rear wheel
var drift_angle := 0.0             ## rad
# Rider pose: the receiver re-runs IK from these.
var trick_id := 0                  ## NetProtocol.TRICK_IDS index
var trick_phase := 0               ## 0 idle, 1 extending, 2 held, 3 returning
var trick_mirror := false
var feet_on_pegs := 2
var hands_on_bars := 2
var extension := 0.0
var leg_out := 0.0
var rider_offset := Vector3.ZERO   ## body-frame CoM shift
# Rider controls and state (protocol 4, body bytes 53-59): what the remote
# rider rig shows instead of estimating it from the bike's motion.
var front_brake := 0.0             ## 0..1 lever (4 bits)
var rear_brake := 0.0
var body_lat := 0.0                ## -1..1 weight left / right (the rider's input)
var body_fore := 0.0               ## -1..1 weight back / forward
var steer_input := 0.0             ## -1..1 bar input (not the steer angle)
var crouch := 0.0                  ## 0..1 (2 bits)
var kit := 0                       ## riding gear preset 0..15
var susp_speed := 0.0              ## |fork velocity| + |shock velocity|, m/s (0..5.1): how hard the bike works under the rider
var grinding := false
var grind_stance := 0              ## NetProtocol.GRIND_STANCES index
var grind_left := false
var stance_id := 0                 ## NetProtocol.STANCE_IDS index (wheelie stance shown; 0 = none)
var stance_mirror := false
var stunting := false              ## stunt detector busy (server: police state `stunting`)
var covered := false               ## under a roof / bridge (server: police helicopter `covered`)
## Optional raw IK targets (body frame, metres): hand L/R, foot L/R, pelvis, head.
var has_ik := false
var ik := PackedVector3Array([Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO])


## Sets chunk + local from a scene position and the floating-origin offset
## (global = scene + origin; docs/ARCHITECTURE.md 6.9). Scalars are doubles.
func set_position(scene: Vector3, origin: Vector3 = Vector3.ZERO) -> void:
	var gx := clampf(float(scene.x) + float(origin.x), NetProtocol.WORLD_MIN, NetProtocol.WORLD_MAX - 0.001)
	var gz := clampf(float(scene.z) + float(origin.z), NetProtocol.WORLD_MIN, NetProtocol.WORLD_MAX - 0.001)
	set_global(gx, float(scene.y) + float(origin.y), gz)


func set_global(gx: float, gy: float, gz: float) -> void:
	var fx := (gx - NetProtocol.WORLD_MIN) / NetProtocol.CHUNK_SIZE
	var fz := (gz - NetProtocol.WORLD_MIN) / NetProtocol.CHUNK_SIZE
	var cx := clampi(int(floor(fx)), 0, NetProtocol.GRID - 1)
	var cz := clampi(int(floor(fz)), 0, NetProtocol.GRID - 1)
	chunk = cz * NetProtocol.GRID + cx
	local = Vector3((fx - cx) * NetProtocol.CHUNK_SIZE, gy, (fz - cz) * NetProtocol.CHUNK_SIZE)


func global_x() -> float:
	return NetProtocol.WORLD_MIN + (chunk & 15) * NetProtocol.CHUNK_SIZE + local.x


func global_z() -> float:
	return NetProtocol.WORLD_MIN + (chunk >> 4) * NetProtocol.CHUNK_SIZE + local.z


## Scene-space position for a client whose floating origin is `origin`.
func scene_position(origin: Vector3 = Vector3.ZERO) -> Vector3:
	return Vector3(global_x() - origin.x, local.y - origin.y, global_z() - origin.z)


func copy_from(o: NetBikeSnapshot) -> void:
	seq = o.seq; time_ms = o.time_ms; chunk = o.chunk; local = o.local; rot = o.rot
	lin_vel = o.lin_vel; ang_vel = o.ang_vel; steer = o.steer; fork = o.fork; shock = o.shock
	spin_front = o.spin_front; spin_rear = o.spin_rear; throttle = o.throttle
	motor_rpm = o.motor_rpm; flags = o.flags; slip_front = o.slip_front; slip_rear = o.slip_rear
	surf_front = o.surf_front; surf_rear = o.surf_rear; tail_surface = o.tail_surface
	crash_reason = o.crash_reason; tail_scrape_speed = o.tail_scrape_speed
	landing_impact = o.landing_impact; landing_count = o.landing_count
	wheel_torque = o.wheel_torque; drift_angle = o.drift_angle; trick_id = o.trick_id
	trick_phase = o.trick_phase; trick_mirror = o.trick_mirror; feet_on_pegs = o.feet_on_pegs
	hands_on_bars = o.hands_on_bars; extension = o.extension; leg_out = o.leg_out
	rider_offset = o.rider_offset; has_ik = o.has_ik
	front_brake = o.front_brake; rear_brake = o.rear_brake; body_lat = o.body_lat; body_fore = o.body_fore
	steer_input = o.steer_input; crouch = o.crouch; kit = o.kit; susp_speed = o.susp_speed
	grinding = o.grinding; grind_stance = o.grind_stance; grind_left = o.grind_left; stance_id = o.stance_id; stance_mirror = o.stance_mirror
	stunting = o.stunting; covered = o.covered
	if has_ik:
		for i: int in NetProtocol.BIKE_IK_TARGETS:
			ik[i] = o.ik[i]

class_name AudioTraffic
extends RefCounted
## How other road users sound: the mapping from a traffic car's or another
## player's bike's motion to the gain and pitch of its positional loop. Pure
## functions; AudioNearestPool decides who gets a voice, GameAudio owns the
## players.
##
## Sources are found by group and duck typing, never by class:
##   cars    group "npc_proxies": `npc_type` (car / van / bus / police car),
##           `speed` (m/s) or `linear_velocity`
##   bikes   group "remote_bikes": `linear_velocity`, `throttle` (0..1,
##           optional), `get_spec()` (optional: picks hub / mid / high-voltage)

const GROUP_CARS := &"npc_proxies"          # NpcProxy.GROUP
const GROUP_BIKES := &"remote_bikes"        # RemoteBikeProxy.GROUP
const CAR_ID: StringName = &"npc_car"

## Hard voice limits and audible radius (m).
const MAX_CAR_VOICES := 5
const MAX_BIKE_VOICES := 4
const CAR_RADIUS := 55.0
const BIKE_RADIUS := 70.0
## AudioStreamPlayer3D set-up: inverse distance from `unit` metres, a linear
## fade to silence at the radius, and a low-pass that closes with distance.
const CAR_UNIT_SIZE := 8.0
const BIKE_UNIT_SIZE := 4.0
const CAR_DB := -8.0
const BIKE_DB := -8.0
const FILTER_CUTOFF_HZ := 3500.0
const SOUND_SPEED := 343.0

## NetProtocol NPC types that roll on four or more wheels (copies, compared in the test).
const NPC_CAR := 0
const NPC_VAN := 1
const NPC_BUS := 2
const NPC_POLICE_CAR := 4
const NPC_POLICE_HWP := 5
const CAR_PITCH_MIN := 0.75
const CAR_PITCH_MAX := 1.6
## Speed (m/s) at which a remote bike's motor reaches the top of its pitch range, per drive kind.
const BIKE_TOP_SPEED: PackedFloat32Array = [12.0, 22.0, 36.0]
const BIKE_PITCH_MIN := 0.5
const BIKE_PITCH_MAX := 2.0


static func is_car_type(npc_type: int) -> bool:
	return npc_type == NPC_CAR or npc_type == NPC_VAN or npc_type == NPC_BUS or npc_type == NPC_POLICE_CAR or npc_type == NPC_POLICE_HWP


## Linear gain of a car's loop: an idle murmur at rest, full by 72 km/h.
static func car_gain(speed: float) -> float:
	return lerpf(0.22, 1.0, clampf(absf(speed) / 20.0, 0.0, 1.0))


## Pitch of a car's loop (monotonic in speed); vans and buses sit lower.
static func car_pitch(speed: float, npc_type: int = NPC_CAR) -> float:
	var size := 0.72 if npc_type == NPC_BUS else (0.86 if npc_type == NPC_VAN else 1.0)
	return lerpf(CAR_PITCH_MIN, CAR_PITCH_MAX, clampf(absf(speed) / 33.0, 0.0, 1.0)) * size


## Pitch of another rider's motor loop: follows speed, monotonic, per drive kind.
static func bike_pitch(speed: float, kind: int) -> float:
	var top := BIKE_TOP_SPEED[clampi(kind, 0, BIKE_TOP_SPEED.size() - 1)]
	return lerpf(BIKE_PITCH_MIN, BIKE_PITCH_MAX, pow(clampf(absf(speed) / top, 0.0, 1.0), 0.8))


## Linear gain of another rider's motor: silent parked, a whirr coasting,
## full on the throttle.
static func bike_gain(speed: float, throttle: float) -> float:
	var moving := clampf(absf(speed) / 1.5, 0.0, 1.0)
	var t := clampf(throttle, 0.0, 1.0)
	return maxf(moving, minf(1.0, t * 2.0)) * (0.3 + 0.7 * pow(t, 0.7))


## Doppler pitch factor for a source at `src` moving at `src_vel` heard at
## `ear` moving at `ear_vel` (clamped to +-20 %: interpolated positions jitter).
static func doppler(src: Vector3, src_vel: Vector3, ear: Vector3, ear_vel: Vector3) -> float:
	var to_ear := ear - src
	var d := to_ear.length()
	if d < 0.5:
		return 1.0
	var dir := to_ear / d
	var v_src := src_vel.dot(dir)            # > 0: the source comes at the listener
	var v_ear := -ear_vel.dot(dir)           # > 0: the listener goes at the source
	return clampf((SOUND_SPEED + v_ear) / maxf(SOUND_SPEED - v_src, 1.0), 0.8, 1.2)

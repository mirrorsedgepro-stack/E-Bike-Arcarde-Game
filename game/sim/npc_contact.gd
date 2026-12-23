class_name NpcContact
extends RefCounted
## Geometry shared by every "did the rider touch / shave that NPC" test: the
## sim-side detector of WorldSim (dedicated server) and the client-side
## NpcContactSensor (what the player actually sees). Plain maths on the
## replicated record fields; no nodes, no physics, no allocation.
##
## An NPC vehicle is a box in x/z around its record position (origin on the
## ground under the middle of the body, forward = -Z at yaw 0); a pedestrian a
## circle. The bike is three probe points along its heading (front axle,
## middle, rear axle) with a radius.

const BIKE_RADIUS := 0.28
const BIKE_HALF_LENGTH := 0.62
const PED_RADIUS := 0.30
## Above this height difference the two are not in contact (helicopters,
## a rider flying over a bonnet).
const MAX_DY := 2.2

const _HALF: Array[Vector3] = [
	Vector3(0.93, 1.45, 2.30),   # NPC_CAR      half width, height, half length
	Vector3(1.00, 2.00, 2.65),   # NPC_VAN
	Vector3(1.28, 3.00, 5.60),   # NPC_BUS
	Vector3(0.30, 1.75, 0.30),   # NPC_PEDESTRIAN
	Vector3(0.95, 1.50, 2.40),   # NPC_POLICE_CAR
	Vector3(0.95, 1.50, 2.40),   # NPC_POLICE_HWP
	Vector3(0.35, 1.40, 1.00),   # NPC_POLICE_BIKE
	Vector3(1.00, 2.20, 2.80),   # NPC_POLICE_HELI
	Vector3(0.95, 1.50, 2.40),   # NPC_ROADBLOCK
]


## Vector3(half width, height, half length) of an NPC type's contact box.
static func half_extents(type: int) -> Vector3:
	return _HALF[type] if type >= 0 and type < _HALF.size() else _HALF[0]


static func is_vehicle(type: int) -> bool:
	return type != NetProtocol.NPC_PEDESTRIAN and type != NetProtocol.NPC_POLICE_HELI


## Collision class name used in `collision` events (HeatSystem offence kinds).
static func event_class(type: int) -> StringName:
	if type == NetProtocol.NPC_PEDESTRIAN:
		return &"pedestrian"
	if type >= NetProtocol.NPC_POLICE_CAR:
		return &"police"
	return &"traffic"


## Gap in metres between a point (radius `r`) and the NPC in the x/z plane;
## <= 0 means overlap.
static func point_clearance(px: float, pz: float, r: float, nx: float, nz: float, nyaw: float, type: int) -> float:
	var dx := px - nx
	var dz := pz - nz
	if type == NetProtocol.NPC_PEDESTRIAN:
		return sqrt(dx * dx + dz * dz) - PED_RADIUS - r
	var h := _HALF[type] if type >= 0 and type < _HALF.size() else _HALF[0]
	var s := sin(nyaw)
	var c := cos(nyaw)
	var lx := absf(dx * c - dz * s) - h.x
	var lf := absf(-dx * s - dz * c) - h.z
	if lx <= 0.0 and lf <= 0.0:
		return maxf(lx, lf) - r
	lx = maxf(lx, 0.0)
	lf = maxf(lf, 0.0)
	return sqrt(lx * lx + lf * lf) - r


## Gap between the bike (position, unit heading in x/z) and the NPC.
static func bike_clearance(pos: Vector3, fwd: Vector3, nx: float, nz: float, nyaw: float, type: int) -> float:
	var best := point_clearance(pos.x, pos.z, BIKE_RADIUS, nx, nz, nyaw, type)
	if best > 4.0:
		return best
	var ox := fwd.x * BIKE_HALF_LENGTH
	var oz := fwd.z * BIKE_HALF_LENGTH
	best = minf(best, point_clearance(pos.x + ox, pos.z + oz, BIKE_RADIUS, nx, nz, nyaw, type))
	return minf(best, point_clearance(pos.x - ox, pos.z - oz, BIKE_RADIUS, nx, nz, nyaw, type))

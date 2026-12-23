class_name NetNpcState
extends RefCounted
## One NPC sample (19-byte record of MSG_NPC_BATCH). Reused by the decoder.

var id := 0
var type := 0                      ## NetProtocol.NPC_*
var flags := 0                     ## NetProtocol.NF_*
var chunk := 0
var local := Vector3.ZERO          ## x/z within the chunk, y absolute
var yaw := 0.0                     ## rad, Godot convention (rotation about +Y, 0 = facing -Z)
var pitch := 0.0                   ## rad, + = nose up
var roll := 0.0                    ## rad, + = leaning right
var speed := 0.0                   ## m/s along forward (signed)
var steer := 0.0                   ## rad
var state := 0                     ## agent-defined (animation / AI state id)
var time_ms := 0                   ## batch time (filled by the decoder)


func global_x() -> float:
	return NetProtocol.WORLD_MIN + (chunk & 15) * NetProtocol.CHUNK_SIZE + local.x


func global_z() -> float:
	return NetProtocol.WORLD_MIN + (chunk >> 4) * NetProtocol.CHUNK_SIZE + local.z


func scene_position(origin: Vector3 = Vector3.ZERO) -> Vector3:
	return Vector3(global_x() - origin.x, local.y - origin.y, global_z() - origin.z)


## Unit forward vector from yaw/pitch (forward = -Z at yaw 0).
func forward() -> Vector3:
	var cp := cos(pitch)
	return Vector3(-sin(yaw) * cp, sin(pitch), -cos(yaw) * cp)


func velocity() -> Vector3:
	return forward() * speed


func rotation_quat() -> Quaternion:
	return Quaternion.from_euler(Vector3(pitch, yaw, -roll))

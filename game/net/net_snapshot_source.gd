class_name NetSnapshotSource
extends RefCounted
## Where NetClient gets the local bike state from. Pluggable so headless
## tests and bots can stream a scripted bike without the physics extension.
## The default implementation reads the node in group "player_bike".


## Fills `out` (everything except seq / time_ms, which NetClient stamps).
## `origin` is the client's floating-origin offset (global = scene + origin).
## Return false when there is nothing to send this tick.
func capture(_out: NetBikeSnapshot, _origin: Vector3) -> bool:
	return false

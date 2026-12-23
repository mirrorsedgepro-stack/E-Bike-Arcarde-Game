class_name SimLoopback
extends RefCounted
## The NPC half of a NetClient, fed by an in-process NpcWorld instead of a
## socket: single-player maps hand this to NetWorldView.set_source() and get
## exactly the presentation the multiplayer client has (same 19-byte records,
## same quantisation, same jitter buffer and interpolation).
##
##   loopback.publish(world, now_ms)     after every NpcWorld.tick()
##   loopback.clock_ms = ...             the host advances it every frame

signal npc_snapshot(npc: NetNpcState)
signal entities_left(ids: PackedInt32Array)

## Floating-origin offset, as NetClient.origin (global = scene + origin).
var origin := Vector3.ZERO
## "Server" clock in milliseconds: the sim clock plus the time since its last tick.
var clock_ms := 0.0
var online := true
## Records published by the last publish() (statistics).
var last_published := 0

var _state := NetNpcState.new()


func is_online() -> bool:
	return online


func server_time_ms() -> float:
	return clock_ms


## Emits every record a network observer would get this tick: changed ones,
## 1 s keyframes of the rest, and the ids that stopped being replicated.
func publish(world: NpcWorld, now_ms: int) -> void:
	var st := _state
	var n := 0
	for a: NpcAgent in world.awake:
		if not world.due(a):
			continue
		NetCodec.read_npc_record(a.record, 0, st)
		st.time_ms = now_ms
		n += 1
		npc_snapshot.emit(st)
	last_published = n
	if not world.gone_ids.is_empty():
		entities_left.emit(world.gone_ids)
		world.gone_ids.clear()


## Same, from the hand-off buffer of a tick that ran on the sim thread:
## `records` holds `count` 19-byte records back to back, `times[i]` is the sim
## time of record i. Runs on the main thread (WorldSimHost).
func publish_packed(records: PackedByteArray, times: PackedInt32Array, count: int, gone: PackedInt32Array) -> void:
	var st := _state
	var size := NetProtocol.NPC_RECORD_SIZE
	for i: int in count:
		NetCodec.read_npc_record(records, i * size, st)
		st.time_ms = times[i]
		npc_snapshot.emit(st)
	last_published = count
	if not gone.is_empty():
		entities_left.emit(gone)

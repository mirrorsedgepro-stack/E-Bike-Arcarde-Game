class_name NpcAgent
extends RefCounted
## Base class / interface of a headless NPC agent hosted by NpcWorld.
##
## Phase 3 traffic, pedestrian and police controllers subclass this and
## override the underscore methods. An agent owns nothing but plain state: no
## nodes, no rendering. It can run inside the server process or inside a
## separate headless agent process (res://server/agent_main.tscn); in both
## cases NpcWorld drives it and the same 19-byte record leaves the machine.
##
## The replicated fields below ARE the network schema (NetCodec NPC record):
## write them in _tick() in global coordinates; NpcWorld encodes them.

# --- replicated state --------------------------------------------------------
var id := 0                    ## deterministic: 256 + home_chunk * 32 + slot
var type := NetProtocol.NPC_CAR
var flags := 0                 ## NetProtocol.NF_*
var gx := 0.0                  ## global position (double precision scalars)
var gy := 0.0
var gz := 0.0
var yaw := 0.0
var pitch := 0.0
var roll := 0.0
var speed := 0.0               ## m/s along forward
var steer := 0.0
var state := 0                 ## agent-defined, replicated as a byte

# --- bookkeeping (NpcWorld) --------------------------------------------------
var home_chunk := 0
var slot := 0
var alive := false             ## spawned and not despawned
var awake := false             ## ticking and replicated
var owner := 0                 ## 0 = this process; else player id of the agent peer
## Not owned by its home chunk (police units): added with NpcWorld.add_roaming(),
## never hibernated / despawned / pooled with the chunk; its owner removes it.
var roaming := false
var record := PackedByteArray()## last encoded 19-byte record
var changed_tick := -1         ## NpcWorld tick at which `record` last changed
var sample_ms := 0             ## server-clock time of `record`
var hibernated_s := 0.0         ## how long the agent slept, set by NpcWorld right before _wake()
var sleep_from := 0.0          ## NpcWorld sleep clock when it went to sleep
var _scratch := PackedByteArray()


func _init() -> void:
	record.resize(NetProtocol.NPC_RECORD_SIZE)
	_scratch.resize(NetProtocol.NPC_RECORD_SIZE)


## Called when the agent is (re)taken from the pool for `chunk`/`slot`.
## `rng` is seeded from (world seed, chunk, slot): use only it for spawn
## decisions so every process derives the same world.
func _spawn(_world: NpcWorld, _rng: RandomNumberGenerator) -> void:
	pass


## One simulation step. `ctx` gives read access to the world (players,
## pursuit state, time of day) - see NpcWorld.
func _tick(_dt: float, _world: NpcWorld) -> void:
	pass


## The agent's chunk left every player's bubble: stop expensive work but keep
## state; _wake() follows if a player returns before the despawn timeout.
func _hibernate() -> void:
	pass


## Called on wake with the time spent hibernated so the agent can fast-forward
## cheaply (e.g. advance along its lane) instead of simulating the gap.
func _wake(_asleep_s: float) -> void:
	pass


## Returned to the pool. Drop references.
func _despawn() -> void:
	pass


## Writes the replicated fields into `record`. Returns true if it changed.
func encode() -> bool:
	NetCodec.write_npc_record(_scratch, 0, id, type, flags, gx, gy, gz, yaw, pitch, roll, speed, steer, state)
	if _scratch == record:
		return false
	var t := record
	record = _scratch
	_scratch = t
	return true

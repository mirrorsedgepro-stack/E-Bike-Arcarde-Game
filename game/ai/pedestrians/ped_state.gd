class_name PedState
extends RefCounted
## Pedestrian behaviour states and the layout of the replicated `state` byte.
##
##   bit 7      ALT: state-dependent modifier (see table in docs/PEDESTRIANS.md)
##   bits 4..6  variant 0..7: appearance / animation set, fixed at spawn
##   bits 0..3  behaviour state (constants below)
##
## Flags (NetProtocol.NF_* bits reinterpreted for NPC_PEDESTRIAN records):
##   PF_DOWN  = NF_BRAKE     lying on the ground (KNOCKED)
##   PF_VOCAL = NF_HORN      shouting / cheering right now (audio cue)
##   NF_TELEPORT             position jumped (spawn, wake, re-entry)

const WALK := 0          ## ALT: running (late for the lights)
const IDLE := 1          ## ALT: on the phone (else window shopping / standing)
const WAIT_CROSS := 2    ## at the kerb. ALT: impatient
const CROSS := 3         ## on a crossing. ALT: hurrying (phase ended)
const REACT_LOOK := 4    ## turned to watch something. ALT: pointing
const REACT_CHEER := 5   ## arms up. ALT: jumping (high intensity)
const REACT_FILM := 6    ## phone held up, tracking the rider
const DODGE := 7         ## sidestep. ALT: leaning to the figure's right (else left)
const STUMBLE := 8       ## recovering balance after a dodge
const ANGRY := 9         ## fist shake at the rider. ALT: shouting
const FLEE := 10         ## running away
const SPECTATE := 11     ## standing in a spectator zone. ALT: cheering
const KNOCKED := 12      ## on the ground
const GETUP := 13        ## getting back up
const SIT := 14          ## sitting (beach, park). ALT: lying down
const ABSENT := 15       ## not in the world right now (indoors): do not draw
const COUNT := 16

const STATE_MASK := 0x0F
const VARIANT_SHIFT := 4
const VARIANT_MASK := 0x07
const VARIANT_COUNT := 8
const ALT_BIT := 0x80

const PF_DOWN := 1 << 2      # NetProtocol.NF_BRAKE
const PF_VOCAL := 1 << 5     # NetProtocol.NF_HORN

const NAMES: PackedStringArray = [
	"walk", "idle", "wait_cross", "cross", "react_look", "react_cheer", "react_film",
	"dodge", "stumble", "angry", "flee", "spectate", "knocked", "getup", "sit", "absent",
]


static func encode(state: int, variant: int, alt: bool) -> int:
	return (state & STATE_MASK) | ((variant & VARIANT_MASK) << VARIANT_SHIFT) | (ALT_BIT if alt else 0)


static func state_of(b: int) -> int:
	return b & STATE_MASK


static func variant_of(b: int) -> int:
	return (b >> VARIANT_SHIFT) & VARIANT_MASK


static func alt_of(b: int) -> bool:
	return (b & ALT_BIT) != 0


static func name_of(b: int) -> String:
	return NAMES[b & STATE_MASK]


## True for states in which the figure is drawn but is not walking a path.
static func is_stationary(b: int) -> bool:
	var s := b & STATE_MASK
	return s != WALK and s != CROSS and s != FLEE and s != DODGE

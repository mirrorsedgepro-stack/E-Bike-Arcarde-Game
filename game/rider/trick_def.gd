class_name TrickDef
extends Resource
## One freestyle trick as data: which limbs leave the bike, where they go,
## how the body moves and how long it all takes.
##
## Space: bike body frame, metres. +X = right, +Y = up, -Z = forward.
## Tricks are authored for their RIGHT-hand variant; TrickController mirrors
## them (swap left/right limbs, negate X, yaw and roll) when asked to.
##
## Limb index: 0 = left foot, 1 = right foot, 2 = left hand, 3 = right hand.

enum Limb { FOOT_L, FOOT_R, HAND_L, HAND_R }

## What a limb target offset is relative to.
enum Anchor {
	MOUNT,    ## the limb's own footpeg / bar grip
	PELVIS,   ## the rider's (posed) pelvis, bike axes
	BARS,     ## midpoint between the two grips (turns with the steering)
	TAIL,     ## RiderMounts.tail_grab
	SEAT,     ## RiderMounts.seat
	GROUND,   ## the limb's own mount + offset, dropped onto the ground under the bike (a dragging foot)
}

@export var id: StringName
@export var title := ""
## 1 (safe) .. 5 (hardest): longer commitment, more limbs off.
@export_range(1, 5) var difficulty := 1

@export_group("Timing")
## Seconds from pegs/bars to the full pose.
@export var extend_time := 0.25
## Seconds the full pose is held at least once it is reached.
@export var min_hold := 0.15
## Seconds from the full pose back onto the bike.
@export var return_time := 0.30
## May be started with the wheels on the ground (default: air only).
@export var allow_grounded := false

@export_group("Limbs")
## 1 = this limb leaves its peg / grip. Size 4, see Limb.
@export var limb_off: PackedByteArray = [0, 0, 0, 0]
## Anchor per limb (Anchor enum), only used for limbs that are off.
@export var limb_anchor: PackedInt32Array = [0, 0, 0, 0]
## Target = anchor + offset, at full extension.
@export var limb_offset: PackedVector3Array = [Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO]
## Bulge of the path on the way there (added at the path's midpoint), so a
## leg arcs over the seat instead of passing through it.
@export var limb_via: PackedVector3Array = [Vector3.ZERO, Vector3.ZERO, Vector3.ZERO, Vector3.ZERO]

@export_group("Body")
## Pelvis shift at full extension.
@export var pelvis_offset := Vector3.ZERO
## Extra torso angles at full extension (rad). pitch + = forward, yaw + = to
## the right, roll + = to the right.
@export var torso_pitch := 0.0
@export var torso_yaw := 0.0
@export var torso_roll := 0.0
## Extra head yaw (rad, + = looks right).
@export var head_yaw := 0.0
## Pushes the knees outward (m of pole offset) - legs going around the arms.
@export var knee_out := 0.0
## The rider sits for this pose (wheelie stances); default = stands on the pegs.
@export var seated := false
## Feet that left the pegs stay level (standing / kneeling on the seat,
## dragging on the ground) instead of hanging square to the shin.
@export var feet_flat := false


func feet_off_count() -> int:
	return int(limb_off[Limb.FOOT_L] != 0) + int(limb_off[Limb.FOOT_R] != 0)


func hands_off_count() -> int:
	return int(limb_off[Limb.HAND_L] != 0) + int(limb_off[Limb.HAND_R] != 0)


## The left-hand variant of this trick (new resource; cache it).
func mirrored() -> TrickDef:
	var m := duplicate(true) as TrickDef
	for pair: Array in [[Limb.FOOT_L, Limb.FOOT_R], [Limb.HAND_L, Limb.HAND_R]]:
		var a: int = pair[0]
		var b: int = pair[1]
		m.limb_off[a] = limb_off[b]
		m.limb_off[b] = limb_off[a]
		m.limb_anchor[a] = limb_anchor[b]
		m.limb_anchor[b] = limb_anchor[a]
		m.limb_offset[a] = _flip(limb_offset[b])
		m.limb_offset[b] = _flip(limb_offset[a])
		m.limb_via[a] = _flip(limb_via[b])
		m.limb_via[b] = _flip(limb_via[a])
	m.pelvis_offset = _flip(pelvis_offset)
	m.torso_yaw = -torso_yaw
	m.torso_roll = -torso_roll
	m.head_yaw = -head_yaw
	return m


static func _flip(v: Vector3) -> Vector3:
	return Vector3(-v.x, v.y, v.z)

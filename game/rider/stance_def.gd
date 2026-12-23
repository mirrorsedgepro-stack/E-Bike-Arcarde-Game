class_name StanceDef
extends TrickDef
## One stance as data: a pose the rider holds with the wheels on something -
## the wheelie stances (foot drag, knee knock, side saddle, seat stander) and
## the three grind stances. Same pose fields as a trick (TrickDef: limb
## targets, pelvis offset, torso angles; right-hand variant, mirrored on
## request) plus what the stance does to the bike.
##
## Timing reuses TrickDef: extend_time (into the pose), min_hold (a tap still
## shows the stance this long), return_time (back to the pegs).

## Shift of the rider's centre of mass at full weight, bike body frame, metres:
## +X right, +Y up, +Z BACK. Sent to EBikeBody3D.set_stance_offset() (clamped
## natively); keep it within a few centimetres.
@export var com_offset := Vector3.ZERO
## What the bike is told while the stance is fully in (0..1, see
## BikeInput::feet_off / hands_off): how much of the rider no longer braces
## on the pegs / bars. Not simply "limbs off / 2": feet on the seat still hold.
@export_range(0.0, 1.0) var bike_feet_off := 0.0
@export_range(0.0, 1.0) var bike_hands_off := 0.0
## The pelvis rises by this much (m) half-way into the pose and comes back
## down: the hop of the knee-to-knee hop.
@export var hop_height := 0.0
## A grind stance (driven by the grind controller's state, body posture only).
@export var grind := false


func mirrored() -> TrickDef:
	var m := super.mirrored() as StanceDef
	m.com_offset = _flip(com_offset)
	return m

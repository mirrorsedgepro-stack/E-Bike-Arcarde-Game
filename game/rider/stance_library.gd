class_name StanceLibrary
extends RefCounted
## The stance table: five wheelie stances and three grind stances, each a
## StanceDef. Built in code like TrickLibrary; register() replaces one.
##
## Poses are authored for a 1.78 m rider, right-hand variant, in the bike's
## frame (+X right, +Y up, -Z forward). In a wheelie the bike is pitched nose
## up, so "behind the pegs" is also "toward the ground".
##
## Wheelie stances (request_stance):
##   foot_drag         one foot off the peg, dragging on the ground behind it
##   knee_knock        one knee up on the seat, the other foot on its peg
##   knee_to_knee_hop  a hop onto both knees (second tap of knee_knock)
##   side_saddle       both legs on one side of the bike
##   seat_stander      standing on the seat, hands on the bars
## Grind stances (from GrindController.get_grind_state().stance; no limb
## leaves the bike - these are body postures, authored for a bike leaning to
## the RIGHT and mirrored for the other side):
##   fifty_fifty       centred, crouched over the pegs
##   feeble            bike leaning away from the rail, rider low and over the rail
##   smith             bike leaning over the rail, rider tall and back

const WHEELIE_IDS: Array[StringName] = [
	&"foot_drag", &"knee_knock", &"knee_to_knee_hop", &"side_saddle", &"seat_stander",
]
const GRIND_IDS: Array[StringName] = [&"fifty_fifty", &"feeble", &"smith"]

const FL := TrickDef.Limb.FOOT_L
const FR := TrickDef.Limb.FOOT_R

var _stances: Dictionary = {}    # StringName -> StanceDef
var _mirrored: Dictionary = {}   # StringName -> StanceDef (lazy)


func _init() -> void:
	_build_defaults()


## A wheelie stance of this id exists.
func has_stance(id: StringName) -> bool:
	var def: StanceDef = _stances.get(id)
	return def != null and not def.grind


func has_grind_stance(id: StringName) -> bool:
	var def: StanceDef = _stances.get(id)
	return def != null and def.grind


## `mirror` = left-hand variant. Null for an unknown id.
func get_stance(id: StringName, mirror := false) -> StanceDef:
	var def: StanceDef = _stances.get(id)
	if def == null or not mirror:
		return def
	var m: StanceDef = _mirrored.get(id)
	if m == null:
		m = def.mirrored() as StanceDef
		_mirrored[id] = m
	return m


func get_ids() -> Array[StringName]:
	var ids: Array[StringName] = []
	ids.assign(_stances.keys())
	return ids


## Adds or replaces a stance.
func register(def: StanceDef) -> void:
	_stances[def.id] = def
	_mirrored.erase(def.id)


func _make(id: StringName, title: String, extend: float, hold: float, ret: float) -> StanceDef:
	var d := StanceDef.new()
	d.id = id
	d.title = title
	d.difficulty = 1
	d.extend_time = extend
	d.min_hold = hold
	d.return_time = ret
	d.allow_grounded = true
	return d


func _limb(d: StanceDef, limb: int, anchor: int, offset: Vector3, via := Vector3.ZERO) -> void:
	d.limb_off[limb] = 1
	d.limb_anchor[limb] = anchor
	d.limb_offset[limb] = offset
	d.limb_via[limb] = via


func _build_defaults() -> void:
	var d: StanceDef

	# Right foot off the peg, out a little and back, sole skimming the ground.
	d = _make(&"foot_drag", "Foot Drag", 0.26, 0.30, 0.28)
	_limb(d, FR, TrickDef.Anchor.GROUND, Vector3(0.20, -0.10, 0.34), Vector3(0.08, 0.0, 0.0))
	d.pelvis_offset = Vector3(0.03, -0.03, 0.05)
	d.torso_roll = 0.05
	d.seated = true
	d.feet_flat = true
	d.com_offset = Vector3(0.02, -0.03, 0.03)
	d.bike_feet_off = 0.5
	register(d)

	# Right knee up on the seat (a tall kneel on that leg: thigh down to the
	# knee, shin back along the seat), the left foot stays on its peg.
	d = _make(&"knee_knock", "Knee Knock", 0.30, 0.30, 0.32)
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.10, -0.27, 0.24), Vector3(0.14, 0.06, 0.0))
	d.pelvis_offset = Vector3(-0.03, 0.24, -0.04)
	d.torso_roll = -0.06
	d.torso_pitch = 0.14
	d.seated = true
	d.com_offset = Vector3(-0.02, 0.05, 0.0)
	d.bike_feet_off = 0.5
	register(d)

	# Both knees on the seat; the pelvis pops up on the way in.
	d = _make(&"knee_to_knee_hop", "Knee-to-Knee Hop", 0.30, 0.35, 0.34)
	_limb(d, FL, TrickDef.Anchor.PELVIS, Vector3(-0.10, -0.29, 0.22), Vector3(-0.14, 0.06, 0.0))
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.10, -0.29, 0.22), Vector3(0.14, 0.06, 0.0))
	d.pelvis_offset = Vector3(0.0, 0.34, -0.04)
	d.torso_pitch = 0.20
	d.knee_out = -0.16
	d.seated = true
	d.hop_height = 0.09
	d.com_offset = Vector3(0.0, 0.07, 0.0)
	d.bike_feet_off = 0.8
	register(d)

	# Sitting across the seat: the left leg comes over to the right side,
	# both feet hang beside the right peg.
	d = _make(&"side_saddle", "Side Saddle", 0.40, 0.35, 0.42)
	_limb(d, FL, TrickDef.Anchor.PELVIS, Vector3(0.30, -0.56, -0.20), Vector3(-0.06, 0.26, 0.04))
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.36, -0.60, 0.04), Vector3(0.06, 0.0, 0.0))
	d.pelvis_offset = Vector3(0.08, 0.02, 0.0)
	d.torso_yaw = 0.30
	d.torso_roll = -0.08
	d.head_yaw = -0.35
	d.seated = true
	d.com_offset = Vector3(0.06, 0.0, 0.0)
	d.bike_feet_off = 0.9
	register(d)

	# Standing on the seat, bent to the bars (the bars come up to the rider in
	# a wheelie; the arms decide how tall the stand can be).
	d = _make(&"seat_stander", "Seat Stander", 0.42, 0.40, 0.44)
	_limb(d, FL, TrickDef.Anchor.SEAT, Vector3(-0.09, 0.09, 0.10), Vector3(-0.14, 0.10, 0.0))
	_limb(d, FR, TrickDef.Anchor.SEAT, Vector3(0.09, 0.09, -0.06), Vector3(0.14, 0.10, 0.0))
	d.pelvis_offset = Vector3(0.0, 0.52, -0.10)
	d.torso_pitch = 0.60
	d.feet_flat = true
	d.com_offset = Vector3(0.0, 0.08, 0.04)
	d.bike_feet_off = 0.7
	register(d)

	# ---- grind stances: posture only, feet and hands stay on -----------------
	d = _make(&"fifty_fifty", "50-50", 0.20, 0.0, 0.20)
	d.grind = true
	d.pelvis_offset = Vector3(0.0, -0.04, 0.03)
	d.torso_pitch = 0.08
	d.knee_out = 0.10
	register(d)

	# Bike leaning right, away from the rail on its left: hips low and toward
	# the rail, shoulders over it, head down the rail.
	d = _make(&"feeble", "Feeble", 0.20, 0.0, 0.20)
	d.grind = true
	d.pelvis_offset = Vector3(-0.07, -0.09, 0.08)
	d.torso_pitch = 0.04
	d.torso_roll = -0.16
	d.torso_yaw = -0.14
	d.head_yaw = -0.20
	d.knee_out = 0.22
	register(d)

	# Bike leaning right, over the rail: rider tall, hips back and off to the
	# high side, arms long.
	d = _make(&"smith", "Smith", 0.20, 0.0, 0.20)
	d.grind = true
	d.pelvis_offset = Vector3(-0.04, 0.03, -0.02)
	d.torso_pitch = -0.05
	d.torso_roll = -0.12
	d.torso_yaw = 0.10
	d.head_yaw = 0.18
	d.knee_out = 0.04
	register(d)

class_name TrickLibrary
extends RefCounted
## The trick table. Built in code so the project needs no .tres files, but
## every entry is a TrickDef resource: register() your own or replace one.
##
##   var lib := TrickLibrary.new()
##   lib.get_trick(&"superman").extend_time
##
## Poses are authored for a 1.78 m rider on an MX-sized bike, right-hand
## variant (see TrickDef). Timings: extend / min hold / return, seconds.

const IDS: Array[StringName] = [
	&"one_footer", &"no_footer", &"can_can", &"nac_nac",
	&"heel_clicker", &"superman", &"seat_grab",
]

const FL := TrickDef.Limb.FOOT_L
const FR := TrickDef.Limb.FOOT_R
const HL := TrickDef.Limb.HAND_L
const HR := TrickDef.Limb.HAND_R

var _tricks: Dictionary = {}     # StringName -> TrickDef
var _mirrored: Dictionary = {}   # StringName -> TrickDef (lazy)


func _init() -> void:
	_build_defaults()


func has_trick(id: StringName) -> bool:
	return _tricks.has(id)


## `mirror` = left-hand variant. Returns null for an unknown id.
func get_trick(id: StringName, mirror := false) -> TrickDef:
	var def: TrickDef = _tricks.get(id)
	if def == null or not mirror:
		return def
	var m: TrickDef = _mirrored.get(id)
	if m == null:
		m = def.mirrored()
		_mirrored[id] = m
	return m


func get_ids() -> Array[StringName]:
	var ids: Array[StringName] = []
	ids.assign(_tricks.keys())
	return ids


## Adds or replaces a trick.
func register(def: TrickDef) -> void:
	_tricks[def.id] = def
	_mirrored.erase(def.id)


func _make(id: StringName, title: String, difficulty: int, extend: float, hold: float, ret: float) -> TrickDef:
	var d := TrickDef.new()
	d.id = id
	d.title = title
	d.difficulty = difficulty
	d.extend_time = extend
	d.min_hold = hold
	d.return_time = ret
	return d


func _limb(d: TrickDef, limb: int, anchor: int, offset: Vector3, via := Vector3.ZERO) -> void:
	d.limb_off[limb] = 1
	d.limb_anchor[limb] = anchor
	d.limb_offset[limb] = offset
	d.limb_via[limb] = via


func _build_defaults() -> void:
	var d: TrickDef

	# One foot kicked straight out to the side.
	d = _make(&"one_footer", "One Footer", 1, 0.20, 0.12, 0.24)
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.50, -0.50, -0.12))
	d.pelvis_offset = Vector3(-0.03, 0.06, 0.0)
	d.torso_roll = -0.06
	register(d)

	# Both feet off, legs spread.
	d = _make(&"no_footer", "No Footer", 2, 0.24, 0.14, 0.30)
	_limb(d, FL, TrickDef.Anchor.PELVIS, Vector3(-0.52, -0.48, -0.10))
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.52, -0.48, -0.10))
	d.pelvis_offset = Vector3(0.0, 0.10, 0.02)
	register(d)

	# Right leg lifted over the seat/tank to the left side of the bike.
	d = _make(&"can_can", "Can-Can", 3, 0.32, 0.16, 0.36)
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(-0.44, -0.20, -0.40), Vector3(0.10, 0.30, -0.05))
	d.pelvis_offset = Vector3(0.02, 0.13, 0.05)
	d.torso_roll = 0.08
	d.torso_pitch = -0.08
	register(d)

	# Right leg swung back over the rear fender to the left side; the rider
	# twists to look back at it.
	d = _make(&"nac_nac", "Nac-Nac", 3, 0.34, 0.16, 0.40)
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(-0.40, -0.18, 0.56), Vector3(0.22, 0.30, 0.12))
	d.pelvis_offset = Vector3(-0.04, 0.17, -0.04)
	d.torso_yaw = -0.32
	d.torso_pitch = 0.10
	d.head_yaw = -0.75
	register(d)

	# Both legs up and around the arms, heels clicked above the bars.
	d = _make(&"heel_clicker", "Heel Clicker", 4, 0.38, 0.18, 0.44)
	_limb(d, FL, TrickDef.Anchor.BARS, Vector3(-0.07, 0.30, -0.14), Vector3(-0.42, 0.05, 0.10))
	_limb(d, FR, TrickDef.Anchor.BARS, Vector3(0.07, 0.30, -0.14), Vector3(0.42, 0.05, 0.10))
	d.pelvis_offset = Vector3(0.0, 0.20, -0.06)
	d.torso_pitch = -0.30
	d.knee_out = 0.9
	register(d)

	# Body flat behind the bars, both legs straight back.
	d = _make(&"superman", "Superman", 4, 0.40, 0.20, 0.50)
	_limb(d, FL, TrickDef.Anchor.PELVIS, Vector3(-0.13, 0.08, 0.80), Vector3(-0.12, 0.0, 0.0))
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.13, 0.08, 0.80), Vector3(0.12, 0.0, 0.0))
	d.pelvis_offset = Vector3(0.0, 0.30, 0.42)
	d.torso_pitch = 0.70
	register(d)

	# Superman with the right hand moved to the tail grab: the rider is
	# hanging off the back, one hand on the bars.
	d = _make(&"seat_grab", "Superman Seat Grab", 5, 0.46, 0.22, 0.56)
	_limb(d, FL, TrickDef.Anchor.PELVIS, Vector3(-0.13, 0.10, 0.80), Vector3(-0.12, 0.0, 0.0))
	_limb(d, FR, TrickDef.Anchor.PELVIS, Vector3(0.13, 0.10, 0.80), Vector3(0.12, 0.0, 0.0))
	_limb(d, HR, TrickDef.Anchor.TAIL, Vector3(0.04, 0.03, -0.02), Vector3(0.22, 0.10, 0.0))
	d.pelvis_offset = Vector3(0.06, 0.20, 0.62)
	d.torso_pitch = 0.58
	d.torso_yaw = 0.30
	d.head_yaw = -0.20
	register(d)

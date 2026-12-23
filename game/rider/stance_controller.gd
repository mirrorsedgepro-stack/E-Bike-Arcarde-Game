class_name StanceController
extends RefCounted
## Wheelie-stance state machine (no scene access: unit-testable on its own).
##
##   request(id, mirror, in_wheelie) - input pressed. Only taken while the
##                front wheel is up. The same stance again while it is still
##                held releases it; another stance replaces it (the limbs go
##                back to the pegs first).
##   release()  - input released. The pose is still shown for
##                StanceDef.min_hold (`commit_on_tap`), then the limbs return.
##   update(dt, in_wheelie, airborne) - once per physics tick. The stance ends
##                by itself `wheelie_grace` s after the front wheel came down,
##                and at once when the bike leaves the ground.
##   reset()    - crash / respawn: gone now.
##
## Phases: 0 idle, 1 entering, 2 held, 3 exiting.

signal stance_started(id: StringName, mirror: bool)
## reason: &"released", &"wheelie_ended", &"switched", &"reset".
signal stance_ended(id: StringName, hold_time: float, reason: StringName)

enum Phase { IDLE, ENTERING, HELD, EXITING }

const REASON_RELEASED := &"released"
const REASON_WHEELIE := &"wheelie_ended"
const REASON_SWITCHED := &"switched"
const REASON_RESET := &"reset"

var library: StanceLibrary
var commit_on_tap := true
## Seconds the front wheel may be down (a bounce) before the stance lets go.
var wheelie_grace := 0.15
## A limb counts as off its peg / grip above this extension.
var limb_off_extension := 0.08

var stance: StanceDef          # null when idle
var phase: int = Phase.IDLE
var extension := 0.0           # 0..1, linear in time
var hold_time := 0.0           # s in the held phase
var time := 0.0                # s since the stance started
var mirrored := false

var _held := false
var _next := &""
var _next_mirror := false
var _lost := 0.0
var _reason := REASON_RELEASED
var _state := {
	"id": &"", "mirror": false, "phase": 0, "extension": 0.0, "hold_time": 0.0, "time": 0.0,
	"feet_off": 0.0, "hands_off": 0.0, "com_offset": Vector3.ZERO,
}


func _init(lib: StanceLibrary = null) -> void:
	library = lib if lib != null else StanceLibrary.new()


## False for an unknown id or when the front wheel is not up.
func request(id: StringName, mirror := false, in_wheelie := true) -> bool:
	if not library.has_stance(id) or not in_wheelie:
		return false
	if stance != null and phase != Phase.EXITING and stance.id == id and mirrored == mirror:
		if _held:
			release()              # second request of the stance being held
		else:
			_held = true           # tapped again before it let go: keep it
		return true
	_next = id
	_next_mirror = mirror
	_held = true
	if stance != null and phase != Phase.EXITING:
		phase = Phase.EXITING
		_reason = REASON_SWITCHED
	return true


## A stance that was requested but has not started yet (the previous one is
## still letting go) is still shown for its min_hold: tap-tap works.
func release() -> void:
	_held = false
	if not commit_on_tap:
		_next = &""


func is_active() -> bool:
	return phase != Phase.IDLE


func get_stance_id() -> StringName:
	return stance.id if stance != null else &""


func update(dt: float, in_wheelie: bool, airborne := false) -> void:
	_lost = 0.0 if in_wheelie else _lost + dt
	var gone := airborne or _lost > wheelie_grace
	match phase:
		Phase.IDLE:
			if _next != &"":
				if gone:
					_next = &""
				elif in_wheelie:
					_start()
		Phase.ENTERING:
			time += dt
			extension = minf(extension + dt / maxf(stance.extend_time, 0.001), 1.0)
			if gone:
				_exit(REASON_WHEELIE)
			elif extension >= 1.0:
				phase = Phase.HELD
			elif not _held and not commit_on_tap:
				_exit(REASON_RELEASED)
		Phase.HELD:
			time += dt
			hold_time += dt
			if gone:
				_exit(REASON_WHEELIE)
			elif not _held and (not commit_on_tap or hold_time >= stance.min_hold):
				_exit(REASON_RELEASED)
		Phase.EXITING:
			time += dt
			# Off the ground the feet are wanted back on the pegs now.
			extension -= dt / maxf(stance.return_time, 0.001) * (2.0 if airborne else 1.0)
			if extension <= 0.0:
				_complete()
				if _next != &"" and in_wheelie:
					_start()


## Hard reset (crash, respawn). Emits stance_ended(…, &"reset") if one was on.
func reset() -> void:
	var id := get_stance_id()
	var held := hold_time
	_clear()
	_next = &""
	_held = false
	_lost = 0.0
	if id != &"":
		stance_ended.emit(id, held, REASON_RESET)


## Smoothed 0..1 pose weight (ease in / out of `extension`).
func pose_weight() -> float:
	return extension * extension * (3.0 - 2.0 * extension)


## 0..1 how far `limb` (TrickDef.Limb) is toward its stance target.
func limb_weight(limb: int) -> float:
	if stance == null or stance.limb_off[limb] == 0:
		return 0.0
	return pose_weight()


## What the bike is told (BikeInput::feet_off / hands_off).
func feet_off() -> float:
	return 0.0 if stance == null else extension * stance.bike_feet_off


func hands_off() -> float:
	return 0.0 if stance == null else extension * stance.bike_hands_off


## Centre-of-mass shift for EBikeBody3D.set_stance_offset(), body frame.
func com_offset() -> Vector3:
	return Vector3.ZERO if stance == null else stance.com_offset * pose_weight()


## Extra pelvis height of the hop on the way into the pose (m, unscaled).
func hop() -> float:
	if stance == null or phase != Phase.ENTERING or stance.hop_height == 0.0:
		return 0.0
	return stance.hop_height * sin(PI * extension)


## { id, mirror, phase, extension, hold_time, time, feet_off, hands_off,
##   com_offset }. The same instance every call: read it, do not keep it.
func get_state() -> Dictionary:
	_state[&"id"] = stance.id if stance != null else &""
	_state[&"mirror"] = mirrored
	_state[&"phase"] = phase
	_state[&"extension"] = extension
	_state[&"hold_time"] = hold_time
	_state[&"time"] = time
	_state[&"feet_off"] = feet_off()
	_state[&"hands_off"] = hands_off()
	_state[&"com_offset"] = com_offset()
	return _state


func _start() -> void:
	stance = library.get_stance(_next, _next_mirror)
	mirrored = _next_mirror
	_next = &""
	phase = Phase.ENTERING
	extension = 0.0
	hold_time = 0.0
	time = 0.0
	_reason = REASON_RELEASED
	stance_started.emit(stance.id, mirrored)


func _exit(reason: StringName) -> void:
	phase = Phase.EXITING
	_reason = reason
	if reason == REASON_WHEELIE:
		_next = &""
		_held = false


func _complete() -> void:
	var id := stance.id
	var held := hold_time
	var reason := _reason
	_clear()
	stance_ended.emit(id, held, reason)


func _clear() -> void:
	stance = null
	phase = Phase.IDLE
	extension = 0.0
	hold_time = 0.0
	time = 0.0
	mirrored = false

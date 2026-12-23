class_name TrickController
extends RefCounted
## Trick state machine (no scene access: unit-testable on its own).
##
##   request(id)  - input pressed. Stays pending while held until the bike has
##                  been airborne for `min_air_time`, then the trick starts.
##   release()    - input released. The limbs come back, which takes
##                  TrickDef.return_time: landing first is a bail.
##   update(dt, airborne, air_time) - once per physics tick.
##   touchdown()  - call on the tick the wheels meet the ground again.
##
## Phases (contract): 0 idle, 1 extending, 2 held, 3 returning.
##
## Tap behaviour (`commit_on_tap`, default on): a trick that has started
## always goes to full extension and is held for TrickDef.min_hold before it
## returns - a tap gives the shortest clean version of the trick, holding the
## input holds the pose. With it off, releasing starts the return at once.

signal trick_started(trick: StringName)
## Limbs are back on the bike. `extension` is the peak extension reached.
signal trick_completed(trick: StringName, hold_time: float, extension: float)
signal bailed(reason: StringName)
## Touched down with a trick still slightly open (below `bail_extension`):
## no bail, the limbs snap back, but the bike was told the feet/hands were off.
signal sketchy_landing(trick: StringName, extension: float)

enum Phase { IDLE, EXTENDING, HELD, RETURNING }

const REASON_LANDED := &"landed_mid_trick"

var library: TrickLibrary
var commit_on_tap := true
## Touching down with extension at or above this is a bail.
var bail_extension := 0.35
## A limb counts as off its peg/grip above this extension.
var limb_off_extension := 0.08
## Airborne seconds before a trick may start (keeps kerb hops from starting one).
var min_air_time := 0.12
## Return-speed multiplier after a sketchy landing.
var sketchy_return_scale := 2.5

var trick: TrickDef            # null when idle
var phase: int = Phase.IDLE
var extension := 0.0           # 0..1, linear in time
var hold_time := 0.0
var peak_extension := 0.0
var mirrored := false

var _wanted := &""
var _wanted_mirror := false
var _held := false
var _held_id := &""
var _return_scale := 1.0
var _state := {
	"trick": &"", "phase": 0, "extension": 0.0, "hold_time": 0.0,
	"feet_on_pegs": 2, "hands_on_bars": 2, "leg_out": 0.0,
}


func _init(lib: TrickLibrary = null) -> void:
	library = lib if lib != null else TrickLibrary.new()


## Returns false for an unknown trick id.
func request(id: StringName, mirror := false) -> bool:
	if not library.has_trick(id):
		return false
	_wanted = id
	_wanted_mirror = mirror
	_held = true
	_held_id = id
	return true


func release() -> void:
	_held = false
	_wanted = &""


func is_active() -> bool:
	return phase != Phase.IDLE


func get_trick_id() -> StringName:
	return trick.id if trick != null else &""


func update(dt: float, airborne: bool, air_time: float) -> void:
	match phase:
		Phase.IDLE:
			if _wanted != &"" and _held:
				var def := library.get_trick(_wanted, _wanted_mirror)
				if def != null and (def.allow_grounded or (airborne and air_time >= min_air_time)):
					_start(def)
		Phase.EXTENDING:
			extension = minf(extension + dt / maxf(trick.extend_time, 0.001), 1.0)
			peak_extension = maxf(peak_extension, extension)
			if extension >= 1.0:
				phase = Phase.HELD
			elif not _is_held() and not commit_on_tap:
				phase = Phase.RETURNING
		Phase.HELD:
			hold_time += dt
			if not _is_held() and (not commit_on_tap or hold_time >= trick.min_hold):
				phase = Phase.RETURNING
		Phase.RETURNING:
			extension -= dt / maxf(trick.return_time, 0.001) * _return_scale
			if extension <= 0.0:
				_complete()


## Call when the bike touches down. Returns true when that was a bail.
func touchdown() -> bool:
	if phase == Phase.IDLE or trick == null:
		return false
	if trick.feet_off_count() + trick.hands_off_count() == 0 or trick.allow_grounded:
		return false
	if extension >= bail_extension:
		reset()
		bailed.emit(REASON_LANDED)
		return true
	if extension > 0.0:
		sketchy_landing.emit(trick.id, extension)
		_return_scale = sketchy_return_scale
	_held = false
	_wanted = &""
	phase = Phase.RETURNING
	return false


## Arcade peg-snap: the limbs come back NOW and are on the bike again within
## `seconds` (never slower than the trick's own return). The input that held
## the trick is dropped. Returns false when there was nothing to bring back.
func snap_back(seconds: float) -> bool:
	if phase == Phase.IDLE or trick == null:
		return false
	_held = false
	_wanted = &""
	if extension > 0.0:
		var needed := extension * maxf(trick.return_time, 0.001)
		_return_scale = maxf(_return_scale, needed / maxf(seconds, 0.01))
	phase = Phase.RETURNING
	return true


## Hard reset without signals (crash, respawn).
func reset() -> void:
	_clear_active()
	_wanted = &""
	_held = false
	_held_id = &""


func _clear_active() -> void:
	trick = null
	phase = Phase.IDLE
	extension = 0.0
	hold_time = 0.0
	peak_extension = 0.0
	mirrored = false
	_return_scale = 1.0


## The input that started the running trick is still down.
func _is_held() -> bool:
	return _held and _held_id == trick.id


## Smoothed 0..1 pose weight for this tick (ease in/out of `extension`).
func pose_weight() -> float:
	return extension * extension * (3.0 - 2.0 * extension)


## 0..1 how far `limb` (TrickDef.Limb) is toward its trick target.
func limb_weight(limb: int) -> float:
	if trick == null or trick.limb_off[limb] == 0:
		return 0.0
	return pose_weight()


## 0 = both feet planted .. 1 = both fully off (what the bike is told).
func feet_off() -> float:
	return 0.0 if trick == null else extension * trick.feet_off_count() * 0.5


func hands_off() -> float:
	return 0.0 if trick == null else extension * trick.hands_off_count() * 0.5


func feet_on_pegs() -> int:
	if trick == null or extension <= limb_off_extension:
		return 2
	return 2 - trick.feet_off_count()


func hands_on_bars() -> int:
	if trick == null or extension <= limb_off_extension:
		return 2
	return 2 - trick.hands_off_count()


## The contract dictionary (docs/PHASE2_CONTRACTS.md). The same instance is
## returned every call and updated in place: read it, do not keep or edit it.
func get_state(leg_out: float = 0.0) -> Dictionary:
	_state[&"trick"] = trick.id if trick != null else &""
	_state[&"phase"] = phase
	_state[&"extension"] = extension
	_state[&"hold_time"] = hold_time
	_state[&"feet_on_pegs"] = feet_on_pegs()
	_state[&"hands_on_bars"] = hands_on_bars()
	_state[&"leg_out"] = leg_out
	return _state


func _start(def: TrickDef) -> void:
	trick = def
	mirrored = _wanted_mirror
	phase = Phase.EXTENDING
	extension = 0.0
	hold_time = 0.0
	peak_extension = 0.0
	_return_scale = 1.0
	_wanted = &""          # consumed; _held/_held_id keep tracking the input
	trick_started.emit(def.id)


func _complete() -> void:
	var id := trick.id
	var held := hold_time
	var peak := peak_extension
	_clear_active()
	trick_completed.emit(id, held, peak)

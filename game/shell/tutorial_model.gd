class_name TutorialModel
extends RefCounted
## The riding tutorial as data and rules, no nodes: the steps, what finishes
## each one and how far along it is. TutorialGuide feeds it the bike's state
## every physics tick and draws what it says.
##
##   var model := TutorialModel.new()
##   model.update(dt, {speed, front_grounded, rear_grounded, pitch, yaw_rate,
##                     crashed, grinding, garage_open, power_map, map_count, confirm})
##   model.step_id()  model.progress()  model.finished
##
## Steps, in order: throttle, brake, lean (on the tier 1 starter bike), then
## on a lent bigger bike with a STREET map: power (power maps and lift
## control), wheelie, jump, grind; then garage and lan. Every step can be
## skipped (skip_step); the last one is a card with buttons, finished by the
## guide.

signal step_changed(index: int)
signal completed

const THROTTLE_SPEED := 6.4          ## m/s (23 km/h)
const BRAKE_ARM_SPEED := 3.5
const BRAKE_STOP_SPEED := 0.7
const LEAN_TURN_DEG := 40.0          ## heading change wanted each way
const WHEELIE_S := 1.0               ## front wheel up, summed over the attempts
const WHEELIE_PITCH := 0.10          ## rad
const JUMP_AIR_S := 0.22             ## both wheels off, in one go
const GRIND_S := 0.6                 ## on a rail, summed over the attempts
const DWELL_S := 0.25                ## a speed condition must hold this long

## `station`: where the bike is put when the step starts ("" = where it is).
## `bike`: "starter" | "loaner" | "own" - the bike the step is ridden on ("" = as it is).
## `prompts`: [action, caption]; drawn as glyphs for the device in use.
const STEPS: Array[Dictionary] = [
	{"id": "throttle", "title": "Throttle", "station": "start", "bike": "starter",
		"text": "Roll the throttle on and ride straight ahead. Reach 23 km/h.",
		"prompts": [[&"throttle", "Throttle"]]},
	{"id": "brake", "title": "Brakes", "station": "", "bike": "",
		"text": "Now stop. The front brake does most of the work, the rear steadies the bike.",
		"prompts": [[&"front_brake", "Front brake"], [&"rear_brake", "Rear brake"]]},
	{"id": "lean", "title": "Steer and lean", "station": "", "bike": "",
		"text": "Ride a turn to the left and a turn to the right. The bike leans into it; at speed a small input is enough.",
		"prompts": [[&"steer_left", "Left"], [&"steer_right", "Right"], [&"throttle", "Throttle"]]},
	{"id": "power", "title": "Power maps", "station": "start", "bike": "loaner",
		"text": "You are on a bigger bike now, and it has several power maps (HUD: MAP). STREET keeps the front wheel down for you; the HUD says LIFT CONTROL when it steps in. FULL gives everything: pin the throttle there and the bike flips over backwards in well under a second. Switch up to FULL, then back down to STREET.",
		"prompts": [[&"power_map_up", "Up: FULL"], [&"power_map_down", "Down: STREET"]]},
	{"id": "wheelie", "title": "Wheelie", "station": "start", "bike": "loaner",
		"text": "Stay in STREET. From a slow roll, lean back and open the throttle: leaning back tells lift control you want the wheel up, and it holds the wheelie for you. Keep the front wheel up for one second in total. A tap of rear brake brings it down.",
		"prompts": [[&"body_back", "Lean back"], [&"throttle", "Throttle"], [&"rear_brake", "Nose down"]]},
	{"id": "jump", "title": "Jump", "station": "jump", "bike": "loaner",
		"text": "Ride over the kicker ahead at a steady speed. On flat ground: hold the jump button to crouch, let go to hop.",
		"prompts": [[&"throttle", "Throttle"], [&"crouch", "Hold, release: hop"]]},
	{"id": "grind", "title": "Grind", "station": "grind", "bike": "loaner",
		"text": "Ride straight off the end of this deck: the rail starts there and the pegs lock onto it. Steer to balance and stay on for a moment; the jump button pops you off. Out in the world you jump onto a rail. In Arcade, steering into a low one is enough.",
		"prompts": [[&"throttle", "Throttle"], [&"steer_left", ""], [&"steer_right", "Balance"], [&"crouch", "Pop off"]]},
	{"id": "garage", "title": "The garage", "station": "", "bike": "",
		"text": "This bike was only lent. Cash from stunts buys bikes and parts here: motors, controllers with more power maps, tyres, pegs, paint. Open it, have a look, and close it again.",
		"prompts": [[&"open_garage", "Garage"]]},
	{"id": "lan", "title": "Riding with others", "station": "", "bike": "",
		"text": "Main menu, Multiplayer lists the servers on your network; pick one and you ride on its map with everyone there. While riding in a city, the LAN key opens the same list.",
		"prompts": [[&"net_menu", "LAN servers (city maps)"]]},
]

var index := 0
var finished := false

var _dwell := 0.0
var _sum := 0.0
var _armed := false
var _turn_left := 0.0
var _turn_right := 0.0
var _garage_seen := false
var _entry_map := -1
var _progress := 0.0


static func step_count() -> int:
	return STEPS.size()


static func index_of(id: String) -> int:
	for i: int in STEPS.size():
		if str(STEPS[i].id) == id:
			return i
	return -1


func step() -> Dictionary:
	return STEPS[clampi(index, 0, STEPS.size() - 1)]


func step_id() -> String:
	return str(step().id)


## 0..1 of the current step.
func progress() -> float:
	return clampf(_progress, 0.0, 1.0)


func start(at := 0) -> void:
	finished = false
	_enter(clampi(at, 0, STEPS.size() - 1))


func skip_step() -> void:
	_advance()


## Ends the tutorial now (skipped or the last card answered).
func finish() -> void:
	if not finished:
		finished = true
		completed.emit()


## Feeds one tick of bike state; returns true when the step changed.
func update(dt: float, s: Dictionary) -> bool:
	if finished or dt <= 0.0:
		return false
	var speed := float(s.get("speed", 0.0))
	var front := bool(s.get("front_grounded", true))
	var rear := bool(s.get("rear_grounded", true))
	var crashed := bool(s.get("crashed", false))
	var done := false
	match step_id():
		"throttle":
			_progress = speed / THROTTLE_SPEED
			done = _hold(speed >= THROTTLE_SPEED and not crashed, dt)
		"brake":
			if speed >= BRAKE_ARM_SPEED:
				_armed = true
			_progress = 0.0 if not _armed else 1.0 - clampf((speed - BRAKE_STOP_SPEED) / THROTTLE_SPEED, 0.0, 1.0)
			done = _hold(_armed and speed <= BRAKE_STOP_SPEED and not crashed, dt)
		"lean":
			if speed > 2.0 and front and rear and not crashed:
				var turned := rad_to_deg(float(s.get("yaw_rate", 0.0))) * dt
				if turned > 0.0:
					_turn_left += turned
				else:
					_turn_right -= turned
			_progress = (minf(_turn_left, LEAN_TURN_DEG) + minf(_turn_right, LEAN_TURN_DEG)) / (2.0 * LEAN_TURN_DEG)
			done = _turn_left >= LEAN_TURN_DEG and _turn_right >= LEAN_TURN_DEG
		"power":
			# Away from the map the step started in and back; a bike with one map: any map button.
			var map := int(s.get("power_map", 3))
			if int(s.get("map_count", 1)) < 2:
				done = bool(s.get("confirm", false))
			else:
				if _entry_map < 0:
					_entry_map = map
				elif map != _entry_map:
					_armed = true
				_progress = 0.5 if _armed else 0.0
				done = _armed and map == _entry_map
		"wheelie":
			if rear and not front and not crashed and float(s.get("pitch", 0.0)) > WHEELIE_PITCH:
				_sum += dt
			_progress = _sum / WHEELIE_S
			done = _sum >= WHEELIE_S
		"jump":
			var air := not front and not rear and not crashed and not bool(s.get("grinding", false))
			_dwell = _dwell + dt if air else 0.0
			_progress = maxf(_progress, _dwell / JUMP_AIR_S)
			done = _dwell >= JUMP_AIR_S
		"grind":
			if bool(s.get("grinding", false)):
				_sum += dt
			_progress = _sum / GRIND_S
			done = _sum >= GRIND_S
		"garage":
			var open := bool(s.get("garage_open", false))
			if open:
				_garage_seen = true
			_progress = 0.5 if _garage_seen else 0.0
			done = _garage_seen and not open
		"lan":
			_progress = 0.0
			done = false                     # the end card's buttons finish it
	if done:
		_advance()
	return done


func _hold(on: bool, dt: float) -> bool:
	_dwell = _dwell + dt if on else 0.0
	return _dwell >= DWELL_S


func _advance() -> void:
	if finished:
		return
	if index >= STEPS.size() - 1:
		finish()
		return
	_enter(index + 1)


func _enter(i: int) -> void:
	index = i
	_dwell = 0.0
	_sum = 0.0
	_armed = false
	_turn_left = 0.0
	_turn_right = 0.0
	_garage_seen = false
	_entry_map = -1
	_progress = 0.0
	step_changed.emit(index)

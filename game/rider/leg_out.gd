class_name LegOutController
extends RefCounted
## Decides when the rider's inside leg comes off the peg for cornering.
##
## value: -1..1, + = right leg out. This is what the bike is told (`leg_out`)
## and what drives the foot IK.
##
## Automatic rule (all on the ground, 2.5-24 m/s):
##   loose dirt (gravel, mud, sand, grass): lean > 16 deg and (drift > 4 deg
##       or the bars are turned > 3 deg) - a flat-track turn;
##   hardpack: the same from 21 deg;
##   asphalt / tarmac / wood: only in a real slide - lean > 28 deg, drift > 12
##       deg and below 16 m/s (supermoto style). Upright on asphalt: never.
## The leg stays out until the lean drops to 60 % of the threshold.
## Manual: set `manual` to -1 / +1 (trick modifier + stick); ground only.
##
## dab: -1..1, a foot put down at walking pace / standstill (visual only, the
## bike is not told).

const SURFACE_HARDPACK := 4
const SURFACE_GRAVEL := 5
const SURFACE_MUD := 6
const SURFACE_SAND := 7
const SURFACE_GRASS := 8

var value := 0.0
var dab := 0.0
var manual := 0.0
var auto_enabled := true
var dab_enabled := true

var min_speed := 2.5
var max_speed := 24.0
var lean_loose := deg_to_rad(16.0)
var lean_hardpack := deg_to_rad(21.0)
var lean_asphalt := deg_to_rad(28.0)
var drift_dirt := deg_to_rad(4.0)
var steer_dirt := deg_to_rad(3.0)
var drift_asphalt := deg_to_rad(12.0)
var max_speed_asphalt := 16.0
var release_ratio := 0.6
var out_rate := 4.5      # 1/s
var in_rate := 3.5
var dab_speed_on := 1.0
var dab_speed_off := 2.2

var _auto_side := 0.0
var _dab_side := 0.0


## `blocked` = a trick is running (legs are busy).
func update(dt: float, t: Dictionary, blocked: bool) -> void:
	var airborne: bool = t.get(&"airborne", false)
	var grounded: bool = t.get(&"rear_grounded", not airborne) and not airborne
	var speed: float = absf(t.get(&"forward_speed", t.get(&"speed", 0.0)))
	var lean: float = t.get(&"lean_angle", 0.0)
	var target := 0.0

	if grounded and not blocked and not t.get(&"crashed", false):
		if manual != 0.0:
			target = signf(manual)
			_auto_side = 0.0
		elif auto_enabled:
			var surface: int = t.get(&"rear_surface", 0)
			var drift: float = absf(t.get(&"drift_angle", 0.0))
			var steer: float = absf(t.get(&"steer_angle", 0.0))
			var threshold := lean_asphalt
			var trigger := false
			var top := max_speed
			if surface == SURFACE_GRAVEL or surface == SURFACE_MUD or surface == SURFACE_SAND or surface == SURFACE_GRASS:
				threshold = lean_loose
				trigger = drift > drift_dirt or steer > steer_dirt
			elif surface == SURFACE_HARDPACK:
				threshold = lean_hardpack
				trigger = drift > drift_dirt or steer > steer_dirt
			else:
				trigger = drift > drift_asphalt
				top = max_speed_asphalt
			var a := absf(lean)
			if _auto_side != 0.0:
				# Engaged: hold until the bike is picked up again.
				if a < threshold * release_ratio or speed < min_speed * 0.6 or speed > top * 1.15 \
						or signf(lean) != _auto_side:
					_auto_side = 0.0
			elif a > threshold and trigger and speed > min_speed and speed < top:
				_auto_side = signf(lean)
			target = _auto_side
	else:
		_auto_side = 0.0

	# Slew; changing sides passes through zero (one leg at a time).
	if target != 0.0 and signf(value) == -target:
		value = move_toward(value, 0.0, in_rate * dt)
	elif target != 0.0:
		value = move_toward(value, target, out_rate * dt)
	else:
		value = move_toward(value, 0.0, in_rate * dt)

	# Foot down at a standstill.
	var dab_target := 0.0
	if dab_enabled and grounded and not blocked and value == 0.0 and not t.get(&"crashed", false):
		if _dab_side != 0.0:
			if speed > dab_speed_off:
				_dab_side = 0.0
		elif speed < dab_speed_on:
			_dab_side = signf(lean) if absf(lean) > 0.01 else -1.0
		dab_target = _dab_side
	else:
		_dab_side = 0.0
	if dab_target != 0.0 and signf(dab) == -dab_target:
		dab = move_toward(dab, 0.0, in_rate * dt)
	else:
		dab = move_toward(dab, dab_target, (out_rate if dab_target != 0.0 else in_rate) * dt)


func reset() -> void:
	value = 0.0
	dab = 0.0
	manual = 0.0
	_auto_side = 0.0
	_dab_side = 0.0

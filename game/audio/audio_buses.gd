class_name AudioBuses
extends RefCounted
## The four mixer buses of the game. They normally come from
## res://default_bus_layout.tres (Godot loads that path by itself); ensure()
## recreates whatever is missing so code never plays into a bus that is not
## there (an unknown bus name silently falls back to Master).
##
##   Master ─┬─ Music
##           ├─ SFX        hard limiter (ceiling -1 dB): bike, tyres, hits, UI, sirens, grinds
##           └─ Ambience   city / suburb beds

const MASTER := &"Master"
const MUSIC := &"Music"
const SFX := &"SFX"
const AMBIENCE := &"Ambience"
const NAMES: Array[StringName] = [MASTER, MUSIC, SFX, AMBIENCE]


## Adds the missing buses (all sent to Master). Returns how many were added.
static func ensure() -> int:
	var added := 0
	for bus_name: StringName in NAMES:
		if AudioServer.get_bus_index(bus_name) >= 0:
			continue
		var i := AudioServer.bus_count
		AudioServer.add_bus(i)
		AudioServer.set_bus_name(i, bus_name)
		AudioServer.set_bus_send(i, MASTER)
		if bus_name == SFX:
			var lim := AudioEffectHardLimiter.new()
			lim.ceiling_db = -1.0
			AudioServer.add_bus_effect(i, lim)
		added += 1
	return added


static func has_all() -> bool:
	for bus_name: StringName in NAMES:
		if AudioServer.get_bus_index(bus_name) < 0:
			return false
	return true


## Linear 0..1 volume of a bus (unknown bus: no-op / 0).
static func set_volume(bus: StringName, linear: float) -> void:
	var i := AudioServer.get_bus_index(bus)
	if i >= 0:
		AudioServer.set_bus_volume_linear(i, clampf(linear, 0.0, 1.0))


static func get_volume(bus: StringName) -> float:
	var i := AudioServer.get_bus_index(bus)
	return AudioServer.get_bus_volume_linear(i) if i >= 0 else 0.0


static func set_mute(bus: StringName, muted: bool) -> void:
	var i := AudioServer.get_bus_index(bus)
	if i >= 0:
		AudioServer.set_bus_mute(i, muted)


static func is_muted(bus: StringName) -> bool:
	var i := AudioServer.get_bus_index(bus)
	return i >= 0 and AudioServer.is_bus_mute(i)

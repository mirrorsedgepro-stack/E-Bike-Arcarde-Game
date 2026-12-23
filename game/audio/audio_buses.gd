class_name AudioBuses
extends RefCounted
## The four mixer buses of the game. They normally come from
## res://default_bus_layout.tres (Godot loads that path by itself); ensure()
## recreates whatever is missing so code never plays into a bus that is not
## there (an unknown bus name silently falls back to Master).
##
##   Master ─┬─ Music      menu / ride / pursuit loops (AudioMusic)
##           ├─ SFX        hard limiter (ceiling -1 dB): bike, tyres, hits, UI, sirens, traffic, grinds
##           └─ Ambience   city / suburb beds
##   Master: hard limiter (ceiling -0.3 dB) as a safety net under the sum.
##
## Who owns the volumes: all four belong to the player. GameSettings writes
## its four sliders into them at start-up (100 / 100 / 100 / 80 % for Master /
## SFX / Ambience / Music by default, which is where the layout's 0 / 0 / 0 /
## -1.94 dB come from). The mix balance is therefore NOT in the bus volumes:
## it is in what plays into each bus (AudioRideModel.LEVEL, GameAudio's
## AMBIENCE_TRIM / SIREN_DB / UI_LEVEL, AudioMusic.TRIM, AudioTraffic's dB),
## set so that every slider at its default gives the measured balance in the
## README and a slider at 100 % is always a sane maximum.

const MASTER := &"Master"
const MUSIC := &"Music"
const SFX := &"SFX"
const AMBIENCE := &"Ambience"
const NAMES: Array[StringName] = [MASTER, MUSIC, SFX, AMBIENCE]
## Default volume of each bus, dB: default_bus_layout.tres and the settings
## defaults (Music at 80 % = -1.94 dB).
const DEFAULT_DB := {MASTER: 0.0, MUSIC: -1.94, SFX: 0.0, AMBIENCE: 0.0}
const SFX_CEILING_DB := -1.0
const MASTER_CEILING_DB := -0.3


## Adds the missing buses (all sent to Master, at their default volume) and
## the limiters. Returns how many buses were added.
static func ensure() -> int:
	var added := 0
	for bus_name: StringName in NAMES:
		if AudioServer.get_bus_index(bus_name) >= 0:
			continue
		var i := AudioServer.bus_count
		AudioServer.add_bus(i)
		AudioServer.set_bus_name(i, bus_name)
		AudioServer.set_bus_send(i, MASTER)
		AudioServer.set_bus_volume_db(i, float(DEFAULT_DB[bus_name]))
		added += 1
	_ensure_limiter(SFX, SFX_CEILING_DB)
	_ensure_limiter(MASTER, MASTER_CEILING_DB)
	return added


static func _ensure_limiter(bus: StringName, ceiling_db: float) -> void:
	var i := AudioServer.get_bus_index(bus)
	if i < 0:
		return
	for e: int in AudioServer.get_bus_effect_count(i):
		if AudioServer.get_bus_effect(i, e) is AudioEffectHardLimiter:
			return
	var lim := AudioEffectHardLimiter.new()
	lim.ceiling_db = ceiling_db
	AudioServer.add_bus_effect(i, lim)


## Linear gain of a bus at its default volume (offline mixes, tests).
static func default_linear(bus: StringName) -> float:
	return db_to_linear(float(DEFAULT_DB.get(bus, 0.0)))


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

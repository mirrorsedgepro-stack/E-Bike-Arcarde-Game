class_name HeatMirror
extends RefCounted
## Main-thread face of a HeatSystem that is ticked on the sim thread
## (WorldSimHost). The host records the heat signals while a tick runs and
## re-emits them here, on the main thread, when it collects the tick; `view`
## is the local rider's HeatSystem.get_view() (plus `shared`) as of that tick.
## PursuitClient.bind_heat_mirror() consumes it; nothing here touches the sim.

signal pursuit_started(player_id: int, group_id: int)
signal heat_changed(player_id: int, old_heat: int, new_heat: int, reason: StringName)
signal status_changed(player_id: int, status: int)
signal escaped(player_id: int, cash: int, multiplier: float)
signal busted(player_id: int, fine: int)

const SIGNALS: Array[StringName] = [&"pursuit_started", &"heat_changed", &"status_changed", &"escaped", &"busted"]

var tuning: PoliceTuning
## Snapshot for the HUD (same keys as HeatSystem.get_view + `shared`); empty
## until the sim has seen the rider. Replaced (never mutated) on every collect.
var view: Dictionary = {}

class_name HandlingMode
extends RefCounted
## The two handling modes a player can ride in, and nothing else: preset
## data, names, and the saved choice. Tune the numbers HERE.
##
##   Realistic  the sim as it always was (the native AssistSpec defaults:
##              a rider who balances and counter-steers for you, but no
##              throttle or brake help - a pinned throttle loops the bike out).
##   Arcade     stronger balance and feet-down stability; front-lift control
##              (a pinned throttle accelerates instead of flipping the bike;
##              lean back to ask for a wheelie) and the wheelie limiter that
##              then holds it at the balance point; more body authority in the
##              air, flight levelling, and direct air rotation (air_spin: body
##              stick back / forward flips, bars spin, side stick lays the bike
##              over - not momentum conserving); a lower lean cap and a wider
##              grip margin; a stronger, more forgiving bunny hop (hop_assist)
##              and a wheelie that every bike can pull and that is held for
##              you (manual_assist: lean back and give it throttle).
## In Realistic the air is physics only: what the lip gave, the wheels'
## angular momentum (throttle = nose up, brakes = nose down), the rider's body
## english (limited, momentum conserving) and the tuck (crouch).
## What a mode pays (XP / cash multipliers) is the stunt scorer's business:
## it reads StuntScorer.handling_mode, which HandlingControl keeps current.
##
## A mode is a per-player, client-side choice: it only changes the `assist`
## section of the local bike's spec (EBikeBody3D.set_spec merges it into the
## running sim, the bike is not reset). The choice is saved in the SaveGame
## section "settings" (user://save.json), key "handling".
## HandlingControl (settings/handling_control.gd) is the node that applies it.

const REALISTIC := 0
const ARCADE := 1
const COUNT := 2
const IDS: PackedStringArray = ["realistic", "arcade"]
const TITLES: PackedStringArray = ["Realistic", "Arcade"]
## One-letter tag for name lists and the scoreboard.
const TAGS: PackedStringArray = ["R", "A"]
const DESCRIPTIONS: PackedStringArray = [
	"The raw bike: you hold the wheelie and level the jumps yourself. Stunts earn more XP.",
	"Balance, wheelie and air assists keep you upright. Lean back to wheelie.",
]

## AssistSpec values per mode (native/core/include/ebike/api.hpp). Realistic
## repeats the native defaults on purpose: switching back must restore every
## key Arcade touched.
const PRESETS: Array[Dictionary] = [
	{   # Realistic
		"balance": 1.0,
		"low_speed_stability": 1.0,
		"max_lean_deg": 52.0,
		"wheelie_assist": 0.0,
		"air_control": 1.0,
		"grip_lean_margin": 0.84,
		"wheelie_control": 0.0,
		"air_stability": 0.0,
		"air_spin": 0.0,
		"hop_assist": 0.0,
		"manual_assist": 0.0,
	},
	{   # Arcade
		"balance": 1.6,
		"low_speed_stability": 2.0,
		"max_lean_deg": 42.0,
		"wheelie_assist": 1.0,
		"air_control": 1.8,
		"grip_lean_margin": 0.72,
		"wheelie_control": 1.0,
		"air_stability": 1.0,
		"air_spin": 1.0,
		"hop_assist": 1.0,
		"manual_assist": 1.0,
	},
]

const SAVE_SECTION := "settings"
const SAVE_KEY := "handling"


static func is_valid(mode: int) -> bool:
	return mode >= 0 and mode < COUNT


static func title(mode: int) -> String:
	return TITLES[clampi(mode, 0, COUNT - 1)]


static func tag(mode: int) -> String:
	return TAGS[clampi(mode, 0, COUNT - 1)]


## A copy of the assist section for `mode`.
static func assist(mode: int) -> Dictionary:
	return PRESETS[clampi(mode, 0, COUNT - 1)].duplicate()


static func from_id(id: String) -> int:
	var i := IDS.find(id.to_lower())
	return i if i >= 0 else REALISTIC


## Writes the mode's assist values into the bike's running sim. Nothing else
## of the spec is touched and the bike keeps its state (position, speed, lean).
static func apply_to_bike(bike: Node, mode: int) -> void:
	if bike != null and bike.has_method(&"set_spec"):
		bike.call(&"set_spec", {"assist": assist(mode)})


## True when the bike's assist section equals the preset of `mode`.
static func bike_matches(bike: Node, mode: int) -> bool:
	if bike == null or not bike.has_method(&"get_spec"):
		return false
	var spec: Variant = bike.call(&"get_spec")
	if not (spec is Dictionary) or not ((spec as Dictionary).get("assist") is Dictionary):
		return false
	var have: Dictionary = spec.assist
	var want: Dictionary = PRESETS[clampi(mode, 0, COUNT - 1)]
	for key: String in want:
		if absf(float(have.get(key, -999.0)) - float(want[key])) > 0.0005:
			return false
	return true


## The saved mode (Realistic when nothing was saved or there is no SaveGame).
static func load_saved(save: Node) -> int:
	if save == null or not save.has_method(&"get_section"):
		return REALISTIC
	var section: Dictionary = save.call(&"get_section", SAVE_SECTION)
	return from_id(str(section.get(SAVE_KEY, IDS[REALISTIC])))


static func store(save: Node, mode: int) -> void:
	if save == null or not save.has_method(&"get_section"):
		return
	var section: Dictionary = save.call(&"get_section", SAVE_SECTION)
	if str(section.get(SAVE_KEY, "")) == IDS[clampi(mode, 0, COUNT - 1)]:
		return
	section[SAVE_KEY] = IDS[clampi(mode, 0, COUNT - 1)]
	save.call(&"mark_dirty")
	if save.has_method(&"save_if_dirty"):
		save.call(&"save_if_dirty")

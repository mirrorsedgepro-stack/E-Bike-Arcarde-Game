class_name StuntTuning
extends Resource
## Every number of the scoring formula and of rider progression that is not a
## per-stunt value (res://data/stunts/stunt_tuning.tres, generated from
## StuntSource.TUNING). StuntScoringEngine, RiderProgression, the garage gates
## and ComboBankValidator all read this one resource.

@export_group("Landing (M_landing)")
@export var landing_stomped := 1.5
@export var landing_clean := 1.0
@export var landing_sketchy := 0.5
@export var landing_bail := 0.0
## Bike pitch within this many degrees of the terrain slope at touchdown.
@export var stomp_slope_tolerance_deg := 8.0
## Feet back on the pegs later than this before touchdown = late foot snap.
@export var late_feet_margin_s := 0.12

@export_group("Combo (M_combo)")
## Seconds to start the next stunt before the combo banks.
@export var combo_grace := 2.5
## Added per distinct trick after the first.
@export var combo_step := 0.5
@export var combo_cap := 5.0
## Added per ground / air / rail transition, on top of the capped chain value.
@export var flow_bonus := 0.25
@export var flow_bonus_cap := 1.0

@export_group("Freshness (M_freshness)")
## Value of the 1st, 2nd, 3rd, 4th+ consecutive performance of one stunt.
@export var freshness_steps: PackedFloat32Array = [1.0, 0.65, 0.35, 0.15]
## Distinct other stunts that restore a stunt to full value.
@export var freshness_reset_distinct := 2

@export_group("Mode (M_mode)")
@export var mode_xp := {&"realistic": 1.5, &"arcade": 1.0}
@export var mode_cash := {&"realistic": 1.0, &"arcade": 2.5}
@export var mode_tags := {&"realistic": "[SIM]", &"arcade": "[ARCADE]"}

@export_group("Bike class (M_bike)")
## tier -> {category or "*": multiplier}; anything not listed is 1.0.
@export var bike_class := {
	1: {&"air": 1.4},
	2: {},
	3: {&"*": 1.15},
	4: {&"balance": 1.25, &"air": 1.0},
}

@export_group("Risk (M_risk)")
## Per heat level while a police unit has line of sight.
@export var heat_step := 0.25
@export var heat_max := 5
@export var wet_multiplier := 1.25
## Flat bonus per near miss (not multiplied, lost with the combo on a bail).
@export var near_miss_bonus_xp := 150.0
@export var near_miss_bonus_cash := 0.0
@export var near_miss_max_distance := 1.2
@export var near_miss_min_speed_kmh := 40.0

@export_group("Style (M_style)")
## Wheelie stance (rider get_stance_state().id) -> multiplier on the seconds
## of a `style_category` per-second stunt ridden in that stance. Low pay on
## purpose: a stance is style on top of the wheelie, not a stunt of its own.
@export var style_modifiers := {}
## Category whose per-second stunts take the style multiplier.
@export var style_category: StringName = &"balance"
## A stance counts once it has been fully held this long.
@export var style_min_hold_s := 0.3

@export_group("Scoring limits")
## Per-second stunts shorter than this pay nothing.
@export var min_paid_seconds := 0.25

@export_group("Rider level")
@export var level_cap := 50
@export var level_xp_base := 500.0
@export var level_xp_exponent := 1.45

@export_group("Discipline mastery")
@export var mastery_level_cap := 10
@export var mastery_xp_base := 400.0
@export var mastery_xp_exponent := 1.4
## category -> discipline track. Hybrid stunts are split over the tracks of
## the categories that took part.
@export var discipline_of := {
	&"balance": &"street_balance", &"cornering": &"mx_air", &"air": &"mx_air",
	&"leg": &"freestyle_leg", &"grind": &"rail_spot",
}
@export var discipline_names := {
	&"street_balance": "Street Balance", &"mx_air": "MX Air / Flow",
	&"freestyle_leg": "Freestyle Leg-Tricks", &"rail_spot": "Rail / Spot Builder",
}
## Prestige titles: {id, text, discipline + mastery} or {id, text, flagship_xp}.
@export var titles: Array[Dictionary] = []
@export var flagship_tier := 4

@export_group("Dealership gates")
## Bike tier -> rider level needed to buy it (and parts made for it).
@export var tier_gates := {1: 1, 2: 6, 3: 15, 4: 25}
## What each gate opens, for the garage UI.
@export var gate_descriptions := {}

@export_group("Support stunts")
## Stunts the detector reports that are not rows of the design table (plain
## air, 180 spins, power slides, burnouts). Small values, no combo credit.
@export var support: Array[StuntDefinition] = []


func mode_xp_for(mode: StringName) -> float:
	return float(mode_xp.get(mode, mode_xp.get(&"realistic", 1.0)))


func mode_cash_for(mode: StringName) -> float:
	return float(mode_cash.get(mode, mode_cash.get(&"realistic", 1.0)))


func mode_tag(mode: StringName) -> String:
	return str(mode_tags.get(mode, "[SIM]"))


func bike_multiplier(tier: int, category: StringName) -> float:
	var row: Dictionary = bike_class.get(tier, {})
	if row.has(category):
		return float(row[category])
	return float(row.get(&"*", 1.0))


## Largest M_bike any category gets on this tier.
func bike_multiplier_max(tier: int) -> float:
	var best := 1.0
	var row: Dictionary = bike_class.get(tier, {})
	for key: Variant in row:
		best = maxf(best, float(row[key]))
	return best


func risk_multiplier(heat: int, police_los: bool, wet: bool) -> float:
	var m := 1.0
	if police_los and heat > 0:
		m += heat_step * mini(heat, heat_max)
	if wet:
		m *= wet_multiplier
	return m


## M_style of one stance (1.0 = none / unknown).
func style_multiplier(stance: StringName) -> float:
	return maxf(float(style_modifiers.get(stance, 1.0)), 1.0)


## The largest M_style any stance gives.
func style_multiplier_max() -> float:
	var best := 1.0
	for key: Variant in style_modifiers:
		best = maxf(best, float(style_modifiers[key]))
	return best


func freshness(repeats: int) -> float:
	if freshness_steps.is_empty():
		return 1.0
	return freshness_steps[clampi(repeats, 0, freshness_steps.size() - 1)]


func combo_multiplier(distinct: int, flow_transitions: int) -> float:
	var chain := minf(1.0 + combo_step * maxi(distinct - 1, 0), combo_cap)
	return chain + minf(flow_bonus * maxi(flow_transitions, 0), flow_bonus_cap)


func combo_multiplier_max() -> float:
	return combo_cap + flow_bonus_cap


func landing_multiplier(grade: StringName) -> float:
	match grade:
		&"stomped":
			return landing_stomped
		&"sketchy":
			return landing_sketchy
		&"bail", &"crash":
			return landing_bail
	return landing_clean


## XP needed to go from `level` to `level + 1` (0 at the cap).
func xp_for_next(level: int) -> int:
	if level >= level_cap:
		return 0
	return roundi(level_xp_base * pow(float(maxi(level, 1)), level_xp_exponent))


func mastery_xp_for_next(level: int) -> int:
	if level >= mastery_level_cap:
		return 0
	return roundi(mastery_xp_base * pow(float(level + 1), mastery_xp_exponent))


func level_for_tier(tier: int) -> int:
	return int(tier_gates.get(tier, 1))

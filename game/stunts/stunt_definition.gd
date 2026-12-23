class_name StuntDefinition
extends Resource
## One stunt of the catalog (res://data/stunts/<id>.tres): what it is worth
## and what the detector must measure before it pays. Data only.
##
## The .tres files are generated from StuntSource (res://data/stunts/
## stunt_source.gd) by res://stunts/gen_stunt_catalog.gd; edit the source
## table and regenerate rather than editing a .tres by hand.

## Scoring categories (the "Category" column of the design table).
const CAT_BALANCE := &"balance"
const CAT_LEG := &"leg"
const CAT_GRIND := &"grind"
const CAT_CORNERING := &"cornering"
const CAT_AIR := &"air"
const CAT_HYBRID := &"hybrid"

## Where the stunt happens; a change of domain inside a combo is a flow
## transition (ground -> air -> rail).
const DOMAIN_GROUND := &"ground"
const DOMAIN_AIR := &"air"
const DOMAIN_RAIL := &"rail"
const DOMAIN_NONE := &""

const CATEGORY_NAMES := {
	&"balance": "Balance", &"leg": "Leg Stunt", &"grind": "Grind Rail",
	&"cornering": "Cornering", &"air": "Air / MX", &"hybrid": "Hybrid Chain",
}

@export var id: StringName
@export var display_name := ""
## Row number in the design table (catalog order).
@export var order := 0
## 1..5 = catalog tier (T1 Entry .. T5). 0 = support stunt (not in the table).
@export_range(0, 5) var tier := 1
@export var category: StringName = CAT_BALANCE
@export_range(0, 10) var difficulty := 1
## XP / cash per performance, or per qualifying second when `per_second`.
@export var base_xp := 0.0
@export var base_cash := 0.0
@export var per_second := false
## Detector event ids that pay as this stunt (variants share a row, e.g.
## no_footer and can_can). Empty = [id].
@export var event_ids: Array[StringName] = []
## Counts as a distinct trick for the combo multiplier and the finisher.
@export var counts_for_combo := true
## Longest paid time of one per-second performance, 0 = no cap.
@export var max_seconds := 0.0
## Physics / execution requirement, as shown to the player.
@export_multiline var requirement := ""
## Detection thresholds (degrees, seconds, km/h): see StuntCatalog.configure_detector().
@export var params: Dictionary = {}


func domain() -> StringName:
	match category:
		CAT_AIR, CAT_LEG:
			return DOMAIN_AIR
		CAT_GRIND:
			return DOMAIN_RAIL
		CAT_HYBRID:
			return DOMAIN_NONE
	return DOMAIN_GROUND


func events() -> Array[StringName]:
	if event_ids.is_empty():
		return [id]
	return event_ids


func category_name() -> String:
	return CATEGORY_NAMES.get(category, String(category).capitalize())


func param(key: String, fallback: float) -> float:
	return float(params.get(key, fallback))

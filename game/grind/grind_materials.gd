class_name GrindMaterials
extends RefCounted
## The three rail materials: friction, feel and look. Pure data (no nodes),
## so the headless server can read the same table. Tune the numbers HERE.
##
##   stainless        stainless / galvanised handrails, flat bars, bench edges
##   painted_steel    painted W-beam guardrails, pit-lane barriers
##   waxed_concrete   waxed ledges, planter edges, concrete barriers

const STAINLESS := &"stainless"
const PAINTED_STEEL := &"painted_steel"
const WAXED_CONCRETE := &"waxed_concrete"
const IDS: Array[StringName] = [STAINLESS, PAINTED_STEEL, WAXED_CONCRETE]

const KIND_FLAT := &"flat"
const KIND_DOWN := &"down"
const KIND_KINKED := &"kinked"
const KIND_CURVED := &"curved"
const KIND_LEDGE := &"ledge"
const KIND_GUARDRAIL := &"guardrail"
const KINDS: Array[StringName] = [KIND_FLAT, KIND_DOWN, KIND_KINKED, KIND_CURVED, KIND_LEDGE, KIND_GUARDRAIL]

## friction        kinetic coefficient of the pegs / bash guard on the rail
## spark_rate      0..1 share of the spark emitter that fires at full speed
## spark_color     HDR colour of the sparks
## debris_rate     0..1 paint chips / concrete dust
## debris_color    tint of that debris
## pitch_hz        centre of the synthesised scrape tone
## ring            0..1 how tonal (1 = clean metallic ring, 0 = pure grit)
## hollow          0..1 low hollow body resonance (guardrail clang)
const TABLE := {
	&"stainless": {
		"friction": 0.08, "spark_rate": 1.0, "spark_color": Color(3.6, 2.6, 1.5), "debris_rate": 0.0,
		"debris_color": Color(0.8, 0.8, 0.8), "pitch_hz": 2400.0, "ring": 0.9, "hollow": 0.1,
		"title": "Stainless rail",
	},
	&"painted_steel": {
		"friction": 0.14, "spark_rate": 0.55, "spark_color": Color(2.6, 1.5, 0.6), "debris_rate": 0.5,
		"debris_color": Color(0.82, 0.84, 0.8), "pitch_hz": 520.0, "ring": 0.55, "hollow": 0.9,
		"title": "Painted steel",
	},
	&"waxed_concrete": {
		"friction": 0.22, "spark_rate": 0.12, "spark_color": Color(1.5, 0.8, 0.35), "debris_rate": 1.0,
		"debris_color": Color(0.62, 0.6, 0.56), "pitch_hz": 900.0, "ring": 0.1, "hollow": 0.2,
		"title": "Waxed concrete",
	},
}


static func is_material(id: StringName) -> bool:
	return TABLE.has(id)


static func params(id: StringName) -> Dictionary:
	return TABLE.get(id, TABLE[STAINLESS])


static func friction(id: StringName) -> float:
	return float(params(id)["friction"])


static func index_of(id: StringName) -> int:
	return maxi(IDS.find(id), 0)

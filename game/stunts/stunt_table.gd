class_name StuntTable
extends RefCounted
## Stunt event ids (what StuntDetector emits and StuntScorer reports) and
## their short HUD names. Values live in the catalog: res://data/stunts/*.tres
## (StuntDefinition, one per stunt) and stunt_tuning.tres (StuntTuning).

# Stunt ids emitted by StuntDetector / scored by StuntScorer.
const WHEELIE := &"wheelie"
const MANUAL := &"manual"
const SCRAPE := &"scrape"
const TWELVE_OCLOCK := &"twelve_oclock"
const STOPPIE := &"stoppie"
const NOSE_WHEELIE := &"nose_wheelie"
const AIR := &"air"
const BACKFLIP := &"backflip"
const FRONTFLIP := &"frontflip"
const SPIN := &"spin"
const SPIN_360 := &"spin_360"
const WHIP := &"whip"
const SCRUB := &"scrub"
const BURNOUT := &"burnout"
const DRIFT := &"drift"
const LEG_OUT_DRIFT := &"leg_out_drift"
const GRIND_5050 := &"grind_5050"
const GRIND_FEEBLE := &"grind_feeble"
const RAIL_TRANSFER := &"rail_transfer"
const NEAR_MISS := &"near_miss"
## Awarded by the scorer when a combo banks with 3+ categories and no bail.
const COMBO_FINISHER := &"combo_finisher"

const TRICK_IDS: Array[StringName] = [
	&"one_footer", &"no_footer", &"can_can", &"nac_nac", &"heel_clicker", &"superman", &"seat_grab",
]

const DISPLAY_NAMES := {
	&"wheelie": "WHEELIE", &"manual": "MANUAL", &"scrape": "SCRAPE", &"stoppie": "STOPPIE",
	&"twelve_oclock": "12 O'CLOCK", &"nose_wheelie": "NOSE WHEELIE", &"air": "AIR",
	&"backflip": "BACKFLIP", &"frontflip": "FRONTFLIP", &"spin": "180 SPIN", &"spin_360": "360 SPIN",
	&"whip": "WHIP", &"scrub": "SCRUB", &"burnout": "BURNOUT", &"drift": "POWER SLIDE",
	&"leg_out_drift": "LEG-OUT DRIFT", &"grind_5050": "50-50 GRIND", &"grind_feeble": "FEEBLE GRIND",
	&"rail_transfer": "RAIL TRANSFER", &"near_miss": "NEAR MISS", &"combo_finisher": "COMBO FINISHER",
	&"one_footer": "ONE FOOTER", &"no_footer": "NO FOOTER", &"can_can": "CAN CAN",
	&"nac_nac": "NAC NAC", &"heel_clicker": "HEEL CLICKER", &"superman": "SUPERMAN",
	&"seat_grab": "SEAT GRAB", &"time_trial": "TIME TRIAL", &"pursuit_escape": "ESCAPE",
}


static func display_name(id: StringName) -> String:
	return DISPLAY_NAMES.get(id, String(id).to_upper().replace("_", " "))


static func is_trick(id: StringName) -> bool:
	return TRICK_IDS.has(id)

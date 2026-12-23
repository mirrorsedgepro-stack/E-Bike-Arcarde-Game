class_name StuntTable
extends Resource
## Tunable scoring data: points per stunt, combo economy, points -> cash.
## Every value is an exported property, so a designer can save a tweaked copy
## as a .tres and assign it to StuntScorer.table. Formulas live in
## points_for(); see res://stunts/README.md.

# Stunt ids emitted by StuntDetector / scored by StuntScorer.
const WHEELIE := &"wheelie"
const MANUAL := &"manual"
const SCRAPE := &"scrape"
const STOPPIE := &"stoppie"
const NOSE_WHEELIE := &"nose_wheelie"
const AIR := &"air"
const BACKFLIP := &"backflip"
const FRONTFLIP := &"frontflip"
const SPIN := &"spin"
const WHIP := &"whip"
const SCRUB := &"scrub"
const BURNOUT := &"burnout"
const DRIFT := &"drift"
const LEG_OUT_DRIFT := &"leg_out_drift"
const NEAR_MISS := &"near_miss"
const CLEAN_LANDING := &"clean_landing"

const TRICK_IDS: Array[StringName] = [
	&"one_footer", &"no_footer", &"can_can", &"nac_nac", &"heel_clicker", &"superman", &"seat_grab",
]

const DISPLAY_NAMES := {
	&"wheelie": "WHEELIE", &"manual": "MANUAL", &"scrape": "SCRAPE", &"stoppie": "STOPPIE",
	&"nose_wheelie": "NOSE WHEELIE", &"air": "AIR", &"backflip": "BACKFLIP",
	&"frontflip": "FRONTFLIP", &"spin": "SPIN", &"whip": "WHIP", &"scrub": "SCRUB",
	&"burnout": "BURNOUT", &"drift": "DRIFT", &"leg_out_drift": "LEG-OUT DRIFT",
	&"near_miss": "NEAR MISS", &"clean_landing": "CLEAN LANDING",
	&"one_footer": "ONE FOOTER", &"no_footer": "NO FOOTER", &"can_can": "CAN CAN",
	&"nac_nac": "NAC NAC", &"heel_clicker": "HEEL CLICKER", &"superman": "SUPERMAN",
	&"seat_grab": "SEAT GRAB",
}

@export_group("Wheelie / manual")
## Points per metre, before the angle-band factor.
@export var wheelie_per_m := 2.0
## Angle-band factor on the distance points, chosen by the average pitch.
@export var wheelie_band_low := 0.6        # below 30 deg
@export var wheelie_band_mid := 1.0        # 30..55 deg
@export var wheelie_band_balance := 1.6    # 55..70 deg (balance point)
@export var wheelie_band_twelve := 2.0     # above 70 deg
@export var wheelie_balance_per_s := 15.0  # per second inside 55..70 deg
@export var wheelie_twelve_per_s := 40.0   # per second in the 12 o'clock zone (75 deg+)
@export var wheelie_min_distance := 3.0    # shorter wheelies score nothing
@export var manual_factor := 1.5           # manual = wheelie points x this
@export var scrape_base := 20.0
@export var scrape_per_m := 6.0
@export var scrape_min_distance := 1.0

@export_group("Stoppie")
@export var stoppie_base := 40.0
@export var stoppie_per_m := 8.0
@export var stoppie_per_deg := 2.0         # per degree of peak angle above 10
@export var nose_wheelie_factor := 1.5

@export_group("Air")
@export var air_min_time := 0.4            # s; shorter hops score nothing
@export var air_per_s := 80.0
@export var air_per_m_height := 15.0
@export var air_per_m_distance := 1.0
@export var backflip_points := 600.0       # per full rotation
@export var frontflip_points := 750.0
@export var flip_multi_bonus := 0.5        # each extra rotation is worth +50 % more
@export var spin_per_half := 150.0         # per 180 deg
@export var spin_multi_bonus := 0.25
@export var whip_base := 80.0
@export var whip_per_deg := 4.0            # per degree of peak whip above 20 (capped at 90)
@export var scrub_base := 120.0
@export var scrub_per_deg := 5.0           # per degree of peak roll above 35 (capped at 80)
@export var scrub_flatness_bonus := 100.0  # x flatness (0..1, how low the flight stayed)

@export_group("Rider tricks")
## Base points per trick id (difficulty).
@export var trick_points := {
	&"one_footer": 60.0, &"no_footer": 100.0, &"can_can": 120.0, &"nac_nac": 150.0,
	&"heel_clicker": 200.0, &"seat_grab": 260.0, &"superman": 350.0,
}
@export var trick_default_points := 80.0   # unknown trick ids
@export var trick_hold_factor := 1.0       # points x (1 + factor * hold seconds)
@export var trick_hold_cap := 2.0          # s of hold that still adds value
@export var trick_wheelie_factor := 0.6    # tricks done in a wheelie instead of in the air

@export_group("Slides")
@export var burnout_per_s := 15.0
@export var burnout_cap_s := 6.0
@export var drift_per_m := 3.0             # x (average drift angle / 20 deg)
@export var drift_dirt_factor := 0.8       # sliding on loose ground is easier
@export var leg_out_factor := 1.4

@export_group("Traffic")
@export var near_miss_base := 50.0
@export var near_miss_per_ms := 3.0        # per m/s above 8
@export var near_miss_close_bonus := 1.0   # x (1 + bonus * closeness 0..1)

@export_group("Landings")
@export var clean_landing_points := 50.0
@export var clean_landing_air_share := 0.2 # + this share of the points scored in that flight
@export var clean_landing_mult_bonus := 0.25
@export var sketchy_landing_mult_factor := 0.5

@export_group("Combo")
@export var combo_grace := 3.0             # s to start the next stunt
@export var variety_mult_step := 0.5       # per distinct stunt type after the first
@export var chain_mult_step := 0.05        # per scored stunt after the first
@export var multiplier_cap := 8.0
@export var staleness_factor := 0.7        # n-th repeat of a stunt in a combo scores x factor^n
@export var staleness_floor := 0.2
@export var cash_per_point := 0.5          # points x multiplier x this = dollars (paced against garage prices)
@export var min_points := 1.0              # stunts worth less are ignored


static func display_name(id: StringName) -> String:
	return DISPLAY_NAMES.get(id, String(id).to_upper().replace("_", " "))


static func is_trick(id: StringName) -> bool:
	return TRICK_IDS.has(id)


## Raw points for a finished stunt (before staleness and the combo multiplier).
func points_for(id: StringName, d: Dictionary) -> float:
	match id:
		WHEELIE, MANUAL:
			var dist: float = d.get("distance", 0.0)
			if dist < wheelie_min_distance:
				return 0.0
			var p := dist * wheelie_per_m * wheelie_band(d.get("avg_angle", 0.0))
			p += float(d.get("balance_time", 0.0)) * wheelie_balance_per_s
			p += float(d.get("twelve_time", 0.0)) * wheelie_twelve_per_s
			return p * (manual_factor if id == MANUAL else 1.0)
		SCRAPE:
			var dist: float = d.get("distance", 0.0)
			return scrape_base + dist * scrape_per_m if dist >= scrape_min_distance else 0.0
		STOPPIE, NOSE_WHEELIE:
			var p := stoppie_base + float(d.get("distance", 0.0)) * stoppie_per_m
			p += maxf(float(d.get("max_angle", 0.0)) - 10.0, 0.0) * stoppie_per_deg
			return p * (nose_wheelie_factor if id == NOSE_WHEELIE else 1.0)
		AIR:
			var t: float = d.get("air_time", 0.0)
			if t < air_min_time:
				return 0.0
			return t * air_per_s + maxf(d.get("height", 0.0), 0.0) * air_per_m_height \
					+ float(d.get("distance", 0.0)) * air_per_m_distance
		BACKFLIP, FRONTFLIP:
			var n: int = d.get("rotations", 0)
			var base := backflip_points if id == BACKFLIP else frontflip_points
			return base * n * (1.0 + flip_multi_bonus * (n - 1)) if n > 0 else 0.0
		SPIN:
			var n: int = d.get("half_turns", 0)
			return spin_per_half * n * (1.0 + spin_multi_bonus * (n - 1)) if n > 0 else 0.0
		WHIP:
			return whip_base + clampf(float(d.get("max_angle", 0.0)) - 20.0, 0.0, 70.0) * whip_per_deg
		SCRUB:
			return scrub_base + clampf(float(d.get("max_lean", 0.0)) - 35.0, 0.0, 45.0) * scrub_per_deg \
					+ clampf(d.get("flatness", 0.0), 0.0, 1.0) * scrub_flatness_bonus
		BURNOUT:
			return minf(d.get("duration", 0.0), burnout_cap_s) * burnout_per_s
		DRIFT, LEG_OUT_DRIFT:
			var p := float(d.get("distance", 0.0)) * drift_per_m * clampf(float(d.get("avg_angle", 0.0)) / 20.0, 0.5, 3.0)
			if d.get("on_dirt", false):
				p *= drift_dirt_factor
			return p * (leg_out_factor if id == LEG_OUT_DRIFT else 1.0)
		NEAR_MISS:
			var p := near_miss_base + maxf(float(d.get("speed", 0.0)) - 8.0, 0.0) * near_miss_per_ms
			return p * (1.0 + near_miss_close_bonus * clampf(d.get("closeness", 0.0), 0.0, 1.0))
		_:
			var base: float = trick_points.get(id, trick_default_points)
			var hold := minf(d.get("hold_time", 0.0), trick_hold_cap)
			var p := base * (1.0 + trick_hold_factor * hold) * clampf(d.get("extension", 1.0), 0.0, 1.0)
			return p * (trick_wheelie_factor if d.get("in_wheelie", false) else 1.0)


func wheelie_band(avg_angle_deg: float) -> float:
	if avg_angle_deg < 30.0:
		return wheelie_band_low
	if avg_angle_deg < 55.0:
		return wheelie_band_mid
	if avg_angle_deg <= 70.0:
		return wheelie_band_balance
	return wheelie_band_twelve


func staleness(repeats: int) -> float:
	return maxf(pow(staleness_factor, repeats), staleness_floor)

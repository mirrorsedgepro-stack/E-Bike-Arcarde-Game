class_name StuntSource
extends RefCounted
## The one source table of the stunt catalog and of the scoring / progression
## tuning. DATA ONLY. After editing run
##
##   godot --headless --path game -s res://stunts/gen_stunt_catalog.gd
##
## which rewrites res://data/stunts/<id>.tres (one StuntDefinition per row) and
## res://data/stunts/stunt_tuning.tres. `-- --check` compares instead of
## writing (exit code 1 when a .tres is stale); stunt_catalog_test does the
## same comparison.
##
## Row fields: id, name, tier (1..5), category (balance | leg | grind |
## cornering | air | hybrid), difficulty (1..10), xp, cash, per_second,
## events (detector ids that pay as this row; default [id]), requirement,
## params (detection thresholds the detector is configured from).

const TIER_NAMES := {
	1: "T1 - Entry", 2: "T2 - Street & Flow", 3: "T3 - Technical", 4: "T4 - Pro", 5: "T5 - Elite",
}

const STUNTS: Array[Dictionary] = [
	# ---------------------------------------------------------- T1 Entry ----
	{"id": &"wheelie", "name": "Standard Wheelie", "tier": 1, "category": &"balance",
		"difficulty": 2, "xp": 25.0, "cash": 10.0, "per_second": true,
		"requirement": "Rear wheel grounded, pitch 25-55 deg, speed > 10 km/h",
		"params": {"pitch_min_deg": 25.0, "pitch_max_deg": 55.0, "min_speed_kmh": 10.0}},
	{"id": &"manual", "name": "Manual (Coaster)", "tier": 1, "category": &"balance",
		"difficulty": 3, "xp": 40.0, "cash": 15.0, "per_second": true,
		"requirement": "Wheelie held with 0% throttle (pure body-weight balance)",
		"params": {"throttle_max": 0.02, "coast_fraction": 0.8}},
	{"id": &"one_footer", "name": "One-Footer", "tier": 1, "category": &"leg",
		"difficulty": 2, "xp": 80.0, "cash": 30.0, "per_second": false,
		"requirement": "Airborne > 0.4 s, one foot off the peg and back before impact",
		"params": {"min_air_s": 0.4, "feet_off": 1}},
	{"id": &"grind_5050", "name": "50-50 Peg Grind", "tier": 1, "category": &"grind",
		"difficulty": 3, "xp": 60.0, "cash": 25.0, "per_second": true,
		"requirement": "Both pegs / bash guard locked on a rail spline",
		"params": {"min_time_s": 0.25, "max_roll_error_deg": 15.0}},
	# -------------------------------------------------- T2 Street & Flow ----
	{"id": &"stoppie", "name": "Stoppie / Rolling Endo", "tier": 2, "category": &"balance",
		"difficulty": 4, "xp": 65.0, "cash": 25.0, "per_second": true,
		"events": [&"stoppie", &"nose_wheelie"],
		"requirement": "Front wheel only, rear lifted > 25 deg, modulated front brake without an endo flip",
		"params": {"pitch_min_deg": 25.0}},
	{"id": &"no_footer", "name": "No-Footer / Can-Can", "tier": 2, "category": &"leg",
		"difficulty": 4, "xp": 160.0, "cash": 65.0, "per_second": false,
		"events": [&"no_footer", &"can_can"],
		"requirement": "Both feet off the pegs (or one crossed over the frame); feet back on the pegs before landing",
		"params": {"min_air_s": 0.5}},
	{"id": &"leg_out_drift", "name": "Leg-Out Flat-Track Drift", "tier": 2, "category": &"cornering",
		"difficulty": 4, "xp": 75.0, "cash": 30.0, "per_second": true,
		"requirement": "Dirt / gravel slide > 18 deg slip angle with the inside leg extended forward",
		"params": {"slip_min_deg": 18.0, "leg_out_min": 0.5}},
	{"id": &"grind_feeble", "name": "Feeble / Smith Grind", "tier": 2, "category": &"grind",
		"difficulty": 5, "xp": 110.0, "cash": 45.0, "per_second": true,
		"requirement": "Angled rail grind that needs active roll-balance counter-steering",
		"params": {"max_roll_error_deg": 20.0}},
	# ------------------------------------------------------ T3 Technical ----
	{"id": &"twelve_oclock", "name": "12-O'Clock Scrape Wheelie", "tier": 3, "category": &"balance",
		"difficulty": 6, "xp": 120.0, "cash": 50.0, "per_second": true,
		"requirement": "Pitch > 72 deg, rear scrape bar sparking on asphalt, feathered rear brake",
		"params": {"pitch_min_deg": 72.0, "brake_fraction": 0.1, "min_scrape_kmh": 10.0}},
	{"id": &"nac_nac", "name": "Nac-Nac / Heel-Clicker", "tier": 3, "category": &"leg",
		"difficulty": 6, "xp": 300.0, "cash": 120.0, "per_second": false,
		"events": [&"nac_nac", &"heel_clicker"],
		"requirement": "Extended limb detachment (> 0.8 s of air); high bail risk if late",
		"params": {"min_air_s": 0.8}},
	{"id": &"whip", "name": "Motocross Whip", "tier": 3, "category": &"air",
		"difficulty": 6, "xp": 280.0, "cash": 110.0, "per_second": false,
		"requirement": "Yaw / roll thrown > 55 deg mid-air and snapped back < 15 deg before touchdown",
		"params": {"throw_min_deg": 55.0, "return_max_deg": 15.0}},
	{"id": &"rail_transfer", "name": "Kinked / Down-Rail Transfer", "tier": 3, "category": &"grind",
		"difficulty": 7, "xp": 350.0, "cash": 140.0, "per_second": false,
		"requirement": "Continuous grind across a slope change or a gap-to-rail transfer",
		"params": {"gap_max_s": 0.6, "confirm_s": 0.15}},
	# ------------------------------------------------------------ T4 Pro ----
	{"id": &"scrub", "name": "Pro MX Scrub", "tier": 4, "category": &"air",
		"difficulty": 8, "xp": 500.0, "cash": 200.0, "per_second": false,
		"requirement": "Bike laid > 55 deg flat off the jump lip; low apex and a high exit speed",
		"params": {"roll_min_deg": 55.0, "window_s": 0.25, "return_max_deg": 15.0,
			"apex_ratio_max": 0.8, "exit_speed_ratio_min": 0.85, "min_speed_kmh": 21.6}},
	{"id": &"superman", "name": "Superman / Seat-Grab", "tier": 4, "category": &"leg",
		"difficulty": 8, "xp": 550.0, "cash": 220.0, "per_second": false,
		"events": [&"superman", &"seat_grab"],
		"requirement": "Full extension behind the seat; air > 1.3 s and a precise re-mount",
		"params": {"min_air_s": 1.3}},
	{"id": &"spin_360", "name": "360 Spin", "tier": 4, "category": &"air",
		"difficulty": 8, "xp": 600.0, "cash": 240.0, "per_second": false,
		"requirement": "Full 360 deg yaw, landed within 20 deg of the travel vector",
		"params": {"yaw_min_deg": 340.0, "landing_tolerance_deg": 20.0}},
	# ---------------------------------------------------------- T5 Elite ----
	{"id": &"backflip", "name": "Backflip", "tier": 5, "category": &"air",
		"difficulty": 9, "xp": 950.0, "cash": 400.0, "per_second": false,
		"requirement": "Full 360 deg backward pitch rotation; landing matched to the slope",
		"params": {"rotation_min_deg": 330.0, "landing_slope_tolerance_deg": 30.0}},
	{"id": &"frontflip", "name": "Frontflip", "tier": 5, "category": &"air",
		"difficulty": 10, "xp": 950.0, "cash": 400.0, "per_second": false,
		"requirement": "Full 360 deg forward pitch rotation; landing matched to the slope",
		"params": {"rotation_min_deg": 330.0, "landing_slope_tolerance_deg": 30.0}},
	{"id": &"combo_finisher", "name": "Combo Finisher", "tier": 5, "category": &"hybrid",
		"difficulty": 10, "xp": 1200.0, "cash": 500.0, "per_second": false,
		"requirement": "3+ distinct categories chained inside the 2.5 s combo window, zero bails",
		# Scaled: x (1 + extra_per_category per category beyond the third).
		"params": {"min_categories": 3, "extra_per_category": 0.25}},
]

## Detector events that are not rows of the design table. They keep the combo
## alive and pay a little, but give no combo credit.
const SUPPORT: Array[Dictionary] = [
	{"id": &"air", "name": "Air", "category": &"air", "xp": 20.0, "cash": 8.0, "per_second": true,
		"requirement": "Both wheels off the ground for 0.4 s or more", "params": {"min_air_s": 0.4}},
	{"id": &"spin", "name": "180 Spin", "category": &"air", "xp": 120.0, "cash": 45.0, "per_second": false,
		"requirement": "Half a turn of yaw in the air (per 180 deg short of a landed 360)"},
	{"id": &"drift", "name": "Power Slide", "category": &"cornering", "xp": 30.0, "cash": 12.0, "per_second": true,
		"requirement": "Sustained slide > 12 deg slip angle, both wheels down"},
	{"id": &"burnout", "name": "Burnout", "category": &"balance", "xp": 10.0, "cash": 4.0, "per_second": true,
		"max_seconds": 6.0, "requirement": "Rear wheel spinning with the bike held"},
]

const TUNING := {
	# M_landing
	"landing_stomped": 1.5, "landing_clean": 1.0, "landing_sketchy": 0.5, "landing_bail": 0.0,
	"stomp_slope_tolerance_deg": 8.0, "late_feet_margin_s": 0.12,
	# M_combo
	"combo_grace": 2.5, "combo_step": 0.5, "combo_cap": 5.0, "flow_bonus": 0.25, "flow_bonus_cap": 1.0,
	# M_freshness
	"freshness_steps": [1.0, 0.65, 0.35, 0.15], "freshness_reset_distinct": 2,
	# M_mode
	"mode_xp": {&"realistic": 1.5, &"arcade": 1.0},
	"mode_cash": {&"realistic": 1.0, &"arcade": 2.5},
	"mode_tags": {&"realistic": "[SIM]", &"arcade": "[ARCADE]"},
	# M_bike: tier -> {category | "*": multiplier}
	"bike_class": {
		1: {&"air": 1.4},
		2: {},
		3: {&"*": 1.15},
		4: {&"balance": 1.25, &"air": 1.0},
	},
	# M_risk
	"heat_step": 0.25, "heat_max": 5, "wet_multiplier": 1.25,
	"near_miss_bonus_xp": 150.0, "near_miss_bonus_cash": 0.0,
	"near_miss_max_distance": 1.2, "near_miss_min_speed_kmh": 40.0,
	"min_paid_seconds": 0.25,
	# M_style: wheelie stance -> multiplier on the balance seconds ridden in it
	# (low pay; the wheelie itself is the stunt).
	"style_modifiers": {
		&"foot_drag": 1.10, &"knee_knock": 1.10, &"knee_to_knee_hop": 1.15,
		&"side_saddle": 1.20, &"seat_stander": 1.25,
	},
	"style_category": &"balance", "style_min_hold_s": 0.3,
	# Rider level: XP_next = base x level ^ exponent
	"level_cap": 50, "level_xp_base": 500.0, "level_xp_exponent": 1.45,
	# Discipline mastery
	"mastery_level_cap": 10, "mastery_xp_base": 400.0, "mastery_xp_exponent": 1.4,
	"discipline_of": {
		&"balance": &"street_balance", &"cornering": &"mx_air", &"air": &"mx_air",
		&"leg": &"freestyle_leg", &"grind": &"rail_spot",
	},
	"discipline_names": {
		&"street_balance": "Street Balance", &"mx_air": "MX Air / Flow",
		&"freestyle_leg": "Freestyle Leg-Tricks", &"rail_spot": "Rail / Spot Builder",
	},
	"titles": [
		{"id": &"wheelie_king", "text": "[WHEELIE KING]", "discipline": &"street_balance", "mastery": 10},
		{"id": &"scrub_pro", "text": "[SCRUB PRO]", "discipline": &"mx_air", "mastery": 10},
		{"id": &"rail_shredder", "text": "[RAIL SHREDDER]", "discipline": &"rail_spot", "mastery": 10},
		# XP banked while riding the tier 4 flagship (BikeData: Thylacine MX60).
		{"id": &"thylacine_master", "text": "[THYLACINE MASTER]", "flagship_xp": 25000},
	],
	"flagship_tier": 4,
	# Dealership gates: bike tier -> rider level
	"tier_gates": {1: 1, 2: 6, 3: 15, 4: 25},
	"gate_descriptions": {
		1: "Tier 1 DIY hub conversions, basic batteries and brakes",
		6: "Tier 2 light e-motos, left-hand rear brake and hydraulic upgrades",
		15: "Tier 3 72 V / 84 V high-power builds, controller torque maps, titanium scrape bar, waxed stunt pegs",
		25: "Tier 4 flagship, fly-by-wire tuning, pro MX suspension valving, exclusive liveries",
	},
}

class_name BikeData
extends RefCounted
## Bike roster. DATA ONLY - no logic lives here (see res://garage/README.md).
##
## A bike = one of the four native presets (EBikeBody3D.PRESET_*, numbers in
## native/core/src/presets.cpp) + `overrides` (flat "section.field" -> value,
## written on top of the preset spec) + economy / presentation data.
##
## Model names are fictional and descriptions are class-style on purpose: no
## real brand or product is represented.
##
## Mass bookkeeping: `stock` (merged over TIER_STOCK[tier]) says what the
## factory component in every upgrade slot weighs and where that mass sits.
## A catalog part with an absolute `mass` REPLACES the stock component, so the
## spec changes by (part - stock). Mass locations:
##   sprung          -> bike_mass
##   front_unsprung  -> bike_mass AND front_wheel.unsprung_mass
##   rear_unsprung   -> bike_mass AND rear_wheel.unsprung_mass
## (BikeSpec.bike_mass includes both unsprung masses.) A bare number = sprung.
##
## Stock components also carry `attrs` (compatibility data, e.g. the stock
## controller's max_voltage) and `flags` (capabilities the input layer can
## query through Garage.get_flags()).

const STARTER_BIKE := &"bodgie_500"

const TIER_NAMES := {
	1: "TIER 1 - DIY CONVERSION",
	2: "TIER 2 - LIGHT E-MOTO",
	3: "TIER 3 - HIGH POWER",
	4: "TIER 4 - APEX",
}

## PowerMap ids (api.hpp): 0 Eco, 1 Street, 2 Race, 3 Full. Map 3 is always
## "everything the controller has"; a basic controller offers nothing else.
const TIER_STOCK := {
	1: {
		"battery": {"name": "48 V 20 Ah triangle pack, zip-tied", "mass": 5.6},
		"controller": {"name": "30 A square-wave controller", "mass": 0.6,
			"attrs": {"max_voltage": 52.0},
			"flags": {"power_maps": [3], "regen_adjustable": false}},
		"motor": {"name": "1000 W direct-drive rear hub", "mass": {"rear_unsprung": 6.5}},
		"sprocket": {"name": "Stock chainring", "mass": 0.3},
		"fork": {"name": "120 mm coil trail fork", "mass": 2.4},
		"shock": {"name": "Hardtail - no shock", "mass": 0.0},
		"tire_front": {"name": "2.3 in. all-rounder", "mass": {"front_unsprung": 1.0}},
		"tire_rear": {"name": "2.3 in. all-rounder", "mass": {"rear_unsprung": 1.0}},
		"brakes": {"name": "Cable discs, 160 mm", "mass": {"front_unsprung": 0.35, "rear_unsprung": 0.35}},
		"brake_control": {"name": "Bicycle levers (rear brake on the bars)", "mass": 0.0,
			"flags": {"left_hand_rear_brake": true}},
		"bars": {"name": "720 mm alloy bars", "mass": 0.5},
		"pegs": {"name": "Flat pedals", "mass": 0.4},
		"scrape_bar": {"name": "No scrape bar", "mass": 0.0},
		"wrap": {"name": "Rattle-can factory finish", "mass": 0.0},
	},
	2: {
		"battery": {"name": "60 V 38 Ah pack", "mass": 12.5},
		"controller": {"name": "110 A sine-wave controller", "mass": 2.0,
			"attrs": {"max_voltage": 72.0},
			"flags": {"power_maps": [1, 3], "regen_adjustable": false}},
		"motor": {"name": "6 kW mid-drive", "mass": 7.0},
		"sprocket": {"name": "Stock final drive", "mass": 0.7},
		"fork": {"name": "200 mm inverted fork", "mass": 6.5},
		"shock": {"name": "Linkage coil shock", "mass": 2.2},
		"tire_front": {"name": "Light knobby", "mass": {"front_unsprung": 2.4}},
		"tire_rear": {"name": "Light knobby", "mass": {"rear_unsprung": 2.9}},
		"brakes": {"name": "Hydraulic discs, 203 mm", "mass": {"front_unsprung": 0.9, "rear_unsprung": 0.8}},
		"brake_control": {"name": "Foot rear brake", "mass": 0.0,
			"flags": {"left_hand_rear_brake": false}},
		"bars": {"name": "Stock bars", "mass": 0.9},
		"pegs": {"name": "Stock pegs", "mass": 0.5},
		"scrape_bar": {"name": "Plastic tail guard", "mass": 0.0},
		"wrap": {"name": "Factory plastics", "mass": 0.0},
	},
	3: {
		"battery": {"name": "72 V 55 Ah pack", "mass": 22.0},
		"controller": {"name": "280 A FOC controller", "mass": 3.2,
			"attrs": {"max_voltage": 84.0},
			"flags": {"power_maps": [0, 1, 3], "regen_adjustable": true}},
		"motor": {"name": "20 kW mid-drive", "mass": 11.0},
		"sprocket": {"name": "Stock final drive", "mass": 0.9},
		"fork": {"name": "220 mm inverted fork", "mass": 8.5},
		"shock": {"name": "Linkage shock", "mass": 3.0},
		"tire_front": {"name": "Dual-sport", "mass": {"front_unsprung": 3.8}},
		"tire_rear": {"name": "Dual-sport", "mass": {"rear_unsprung": 5.0}},
		"brakes": {"name": "Hydraulic discs, 240 mm", "mass": {"front_unsprung": 1.3, "rear_unsprung": 1.1}},
		"brake_control": {"name": "Foot rear brake", "mass": 0.0,
			"flags": {"left_hand_rear_brake": false}},
		"bars": {"name": "Stock bars", "mass": 1.0},
		"pegs": {"name": "Stock pegs", "mass": 0.6},
		"scrape_bar": {"name": "Plastic tail guard", "mass": 0.0},
		"wrap": {"name": "Factory plastics", "mass": 0.0},
	},
	4: {
		"battery": {"name": "360 V 18 Ah HV pack", "mass": 34.0},
		"controller": {"name": "60 kW fly-by-wire inverter", "mass": 5.0,
			"attrs": {"max_voltage": 420.0},
			"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true}},
		"motor": {"name": "60 kW liquid-cooled motor", "mass": 17.0},
		"sprocket": {"name": "Stock final drive", "mass": 1.1},
		"fork": {"name": "310 mm closed-cartridge fork", "mass": 10.5},
		"shock": {"name": "Linkage shock, 310 mm", "mass": 3.8},
		"tire_front": {"name": "MX knobby", "mass": {"front_unsprung": 4.0}},
		"tire_rear": {"name": "MX knobby", "mass": {"rear_unsprung": 5.4}},
		"brakes": {"name": "Hydraulic discs, 260 mm", "mass": {"front_unsprung": 1.5, "rear_unsprung": 1.2}},
		"brake_control": {"name": "Foot rear brake", "mass": 0.0,
			"flags": {"left_hand_rear_brake": false}},
		"bars": {"name": "Stock bars", "mass": 1.1},
		"pegs": {"name": "Stock pegs", "mass": 0.7},
		"scrape_bar": {"name": "Plastic tail guard", "mass": 0.0},
		"wrap": {"name": "Factory plastics", "mass": 0.0},
	},
}

## Fields per bike:
##   id, name, tier (1..4), preset (EBikeBody3D.PRESET_* int), price ($, 0 = free)
##   class_name_text  short class-style label     description  one paragraph
##   paint            {frame, rider} "#rrggbb" default colours
##   tags             frame traits the part rules test (bicycle / moto, hub,
##                    hardtail, cruiser, hv)
##   overrides        {"section.field": value} on top of the preset spec
##   stock            per-slot overrides of TIER_STOCK[tier]
##   stock_equiv      catalog parts identical to what the bike ships with
##                    (refused in the shop: nothing to gain)
const BIKES: Array[Dictionary] = [
	# ------------------------------------------------------------ tier 1 ----
	{
		"id": &"bodgie_500", "name": "Bodgie 500", "tier": 1, "preset": 0, "price": 0,
		"class_name_text": "500 W rear-hub MTB conversion",
		"description": "A tired hardtail with a 500 W hub laced into the back wheel and a bottle battery held on with zip ties. Slow, heavy at the wrong end and barely stops - but it is yours.",
		"paint": {"frame": "#6f7a80", "rider": "#26335c"},
		"tags": ["bicycle", "hub", "hardtail"],
		"overrides": {
			"bike_mass": 28.0,
			"rear_wheel.unsprung_mass": 9.5,
			"rear_wheel.spin_inertia": 0.27,
			"front_wheel.brake_torque_max": 120.0,
			"rear_wheel.brake_torque_max": 95.0,
			"power.pack_capacity_ah": 13.0,
			"power.pack_resistance": 0.14,
			"power.battery_amps_max": 15.0,
			"power.phase_amps_max": 45.0,
			"power.motor_kv": 6.6,
			"power.motor_resistance": 0.19,
			"power.motor_thermal_mass": 1500.0,
			"power.motor_cooling": 4.0,
			"power.regen_amps_max": 6.0,
		},
		"stock": {
			"battery": {"name": "48 V 13 Ah bottle pack, zip-tied", "mass": 3.8},
			"controller": {"name": "15 A square-wave controller", "mass": 0.4},
			"motor": {"name": "500 W direct-drive rear hub", "mass": {"rear_unsprung": 4.5}},
			"brakes": {"name": "Cable discs, 140 mm"},
		},
		"stock_equiv": [],
	},
	{
		"id": &"yakka_1000", "name": "Yakka 1000", "tier": 1, "preset": 0, "price": 1600,
		"class_name_text": "1000 W rear-hub MTB conversion",
		"description": "The classic backyard build: 48 V triangle pack, 1 kW direct-drive hub, cable discs that fade on the first long hill and a fork that twists when you brake.",
		"paint": {"frame": "#c4421c", "rider": "#26335c"},
		"tags": ["bicycle", "hub", "hardtail"],
		"overrides": {},
		"stock": {},
		"stock_equiv": [&"batt_48v20"],
	},
	{
		"id": &"shedline_1500", "name": "Shedline 1500", "tier": 1, "preset": 0, "price": 3900,
		"class_name_text": "1500 W rear-hub MTB conversion, 52 V",
		"description": "A proper shed build on a stout frame: wide-stator 1500 W hub, 52 V pack bolted in a steel cradle, hydraulic brakes and a 140 mm fork. Overheats if you bully it uphill.",
		"paint": {"frame": "#1f7a4d", "rider": "#3a3a3a"},
		"tags": ["bicycle", "hub", "hardtail"],
		"overrides": {
			"bike_mass": 35.5,
			"geo.fork_flex": 0.55,
			"geo.steer_damping": 0.9,
			"front_susp.travel": 0.14,
			"front_susp.spring_rate": 8200.0,
			"front_susp.damp_compression": 340.0,
			"front_susp.damp_rebound": 520.0,
			"rear_wheel.unsprung_mass": 12.8,
			"rear_wheel.spin_inertia": 0.33,
			"front_wheel.brake_torque_max": 200.0,
			"rear_wheel.brake_torque_max": 150.0,
			"power.pack_voltage_nominal": 52.0,
			"power.pack_resistance": 0.095,
			"power.battery_amps_max": 45.0,
			"power.phase_amps_max": 120.0,
			"power.motor_kv": 8.0,
			"power.motor_resistance": 0.095,
			"power.motor_thermal_mass": 2900.0,
			"power.motor_cooling": 6.5,
			"power.regen_amps_max": 15.0,
		},
		"stock": {
			"battery": {"name": "52 V 20 Ah pack in a steel cradle", "mass": 6.0},
			"controller": {"name": "45 A sine-wave controller", "mass": 0.7,
				"attrs": {"max_voltage": 60.0}},
			"motor": {"name": "1500 W wide-stator rear hub", "mass": {"rear_unsprung": 7.8}},
			"fork": {"name": "140 mm coil fork", "mass": 2.6},
			"brakes": {"name": "Hydraulic discs, 180 mm", "mass": {"front_unsprung": 0.42, "rear_unsprung": 0.42}},
		},
		"stock_equiv": [&"batt_52v20", &"motor_t1_hub1500"],
	},
	# ------------------------------------------------------------ tier 2 ----
	{
		"id": &"quokka_lx6", "name": "Quokka LX6", "tier": 2, "preset": 1, "price": 8500,
		"class_name_text": "6 kW light e-moto, 60 V mid-drive",
		"description": "A featherweight electric dirt bike: 57 kg, 200 mm of travel and a 6 kW mid-drive. Wheelies on the throttle alone - the stunt all-rounder.",
		"paint": {"frame": "#e85d14", "rider": "#26335c"},
		"tags": ["moto"],
		"overrides": {},
		"stock": {},
		"stock_equiv": [&"batt_60v38", &"tire_lm_f_knobby", &"tire_lm_r_knobby"],
	},
	{
		"id": &"esplanade_8", "name": "Esplanade 8", "tier": 2, "preset": 1, "price": 11500,
		"class_name_text": "8 kW moped-style cruiser, 72 V",
		"description": "A long, low moped-style cruiser with a bench seat, twin shocks and fat road-biased tyres. 8 kW at 72 V: quick off the lights, planted on tarmac, out of its depth in the rough.",
		"paint": {"frame": "#1d3f6e", "rider": "#5b4632"},
		"tags": ["moto", "cruiser"],
		"overrides": {
			"bike_mass": 74.0,
			"geo.wheelbase": 1.33,
			"geo.head_angle_deg": 63.0,
			"geo.com_height": 0.66,
			"geo.com_rear_bias": 0.57,
			"geo.steer_inertia": 0.26,
			"geo.steer_damping": 1.8,
			"geo.fork_flex": 0.30,
			"geo.drag_area": 0.62,
			"front_susp.travel": 0.15,
			"front_susp.spring_rate": 9000.0,
			"front_susp.damp_compression": 560.0,
			"front_susp.damp_rebound": 950.0,
			"rear_susp.travel": 0.13,
			"rear_susp.spring_rate": 16000.0,
			"rear_susp.progression": 0.15,
			"rear_susp.damp_compression": 850.0,
			"rear_susp.damp_rebound": 1400.0,
			"front_wheel.unsprung_mass": 6.6,
			"front_wheel.tire": 1,
			"front_wheel.tire_width": 0.090,
			"front_wheel.brake_torque_max": 380.0,
			"rear_wheel.unsprung_mass": 8.4,
			"rear_wheel.tire": 1,
			"rear_wheel.tire_width": 0.110,
			"rear_wheel.brake_torque_max": 260.0,
			"power.pack_voltage_nominal": 72.0,
			"power.pack_capacity_ah": 35.0,
			"power.pack_resistance": 0.042,
			"power.phase_amps_max": 280.0,
			"power.motor_kv": 62.0,
			"power.gear_ratio": 6.4,
			"power.motor_thermal_mass": 5000.0,
			"rider.shift_fore": 0.16,
			"rider.shift_aft": 0.22,
			"rider.shift_vert": 0.10,
		},
		"stock": {
			"battery": {"name": "72 V 35 Ah underseat pack", "mass": 14.0},
			"controller": {"name": "110 A sine-wave controller", "mass": 2.2},
			"motor": {"name": "8 kW mid-drive", "mass": 7.5},
			"fork": {"name": "150 mm conventional fork", "mass": 6.0},
			"shock": {"name": "Twin shocks", "mass": 2.6},
			"tire_front": {"name": "Fat road tyre", "mass": {"front_unsprung": 3.0}},
			"tire_rear": {"name": "Fat road tyre", "mass": {"rear_unsprung": 3.6}},
		},
		"stock_equiv": [&"batt_72v35"],
	},
	# ------------------------------------------------------------ tier 3 ----
	{
		"id": &"currawong_12", "name": "Currawong 12", "tier": 3, "preset": 2, "price": 17000,
		"class_name_text": "12 kW performance e-moto, 72 V",
		"description": "The entry to real power: 72 V, 12 kW and proper linkage suspension. Friendly gearing and a controller with plenty of headroom for upgrades.",
		"paint": {"frame": "#d9b310", "rider": "#1e1e1e"},
		"tags": ["moto"],
		"overrides": {
			"bike_mass": 80.0,
			"front_wheel.brake_torque_max": 440.0,
			"rear_wheel.brake_torque_max": 280.0,
			"power.pack_capacity_ah": 45.0,
			"power.pack_resistance": 0.030,
			"power.battery_amps_max": 170.0,
			"power.phase_amps_max": 420.0,
			"power.gear_ratio": 6.6,
			"power.motor_thermal_mass": 5800.0,
			"power.motor_cooling": 18.0,
			"power.regen_amps_max": 45.0,
		},
		"stock": {
			"battery": {"name": "72 V 45 Ah pack", "mass": 18.0},
			"controller": {"name": "170 A FOC controller", "mass": 2.8},
			"motor": {"name": "12 kW mid-drive", "mass": 9.5},
		},
		"stock_equiv": [&"batt_72v45", &"tire_fs_f_dual", &"tire_fs_r_dual"],
	},
	{
		"id": &"southerly_20", "name": "Southerly 20", "tier": 3, "preset": 2, "price": 24000,
		"class_name_text": "20 kW performance e-moto, 72 V",
		"description": "72 V and 280 battery amps through a 20 kW mid-drive. Needs a careful throttle hand out of slow corners and rewards one everywhere else.",
		"paint": {"frame": "#b01e2f", "rider": "#1e1e1e"},
		"tags": ["moto"],
		"overrides": {},
		"stock": {},
		"stock_equiv": [&"batt_72v55", &"tire_fs_f_dual", &"tire_fs_r_dual"],
	},
	{
		"id": &"brickfielder_25", "name": "Brickfielder 25", "tier": 3, "preset": 2, "price": 32000,
		"class_name_text": "25 kW performance e-moto, 84 V",
		"description": "The 84 V flagship of the class: 25 kW on tall gearing for long legs, a stiffer fork, 240 mm of travel and brakes to match. As fast as most riders will ever need.",
		"paint": {"frame": "#2b2b2f", "rider": "#b01e2f"},
		"tags": ["moto"],
		"overrides": {
			"bike_mass": 93.0,
			"geo.fork_flex": 0.08,
			"geo.steer_damping": 2.2,
			"front_susp.travel": 0.24,
			"rear_susp.travel": 0.24,
			"front_wheel.brake_torque_max": 520.0,
			"rear_wheel.brake_torque_max": 320.0,
			"power.pack_voltage_nominal": 84.0,
			"power.pack_capacity_ah": 50.0,
			"power.pack_resistance": 0.024,
			"power.battery_amps_max": 300.0,
			# Phase amps and gearing keep launch thrust just under the wheelie
			# limit (like the 20): the extra 5 kW goes into top speed.
			"power.phase_amps_max": 560.0,
			"power.motor_kv": 60.0,
			"power.gear_ratio": 5.7,
			"power.motor_resistance": 0.009,
			"power.motor_thermal_mass": 8000.0,
			"power.motor_cooling": 26.0,
			"power.regen_amps_max": 70.0,
		},
		"stock": {
			"battery": {"name": "84 V 50 Ah pack", "mass": 23.5},
			"controller": {"name": "300 A FOC controller", "mass": 3.6,
				"attrs": {"max_voltage": 96.0},
				"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true}},
			"motor": {"name": "25 kW mid-drive", "mass": 12.0},
			"fork": {"name": "240 mm inverted fork", "mass": 9.0},
		},
		"stock_equiv": [&"batt_84v50", &"tire_fs_f_dual", &"tire_fs_r_dual"],
	},
	# ------------------------------------------------------------ tier 4 ----
	{
		"id": &"thylacine_mx60", "name": "Thylacine MX60", "tier": 4, "preset": 3, "price": 55000,
		"class_name_text": "60 kW full-size MX e-moto, 360 V",
		"description": "A full-size motocross machine with an 80 hp, 360 V powertrain, fly-by-wire power maps and adjustable regen. 310 mm of travel, nothing left to prove, and it will loop out on a careless throttle hand.",
		"paint": {"frame": "#e9e9ec", "rider": "#b01e2f"},
		"tags": ["moto", "hv"],
		"overrides": {},
		"stock": {},
		"stock_equiv": [&"tire_fs_f_knobby", &"tire_fs_r_knobby"],
	},
]

## Optional roster rows that exist only while their user-supplied 3D model is
## installed under res://assets/models/bikes/<model>/ (git-ignored, see
## docs/USER_MODELS.md). Same fields as BIKES plus:
##   model    folder name of the processed model (ModelBikeVisual.model_id)
##   mounts   hand-tuned rider mounts in the MODEL frame (y = 0 ground, z = 0
##            midway between the axles, -Z forward): keys grip_left/right,
##            peg_left/right, seat, tail - each replaces the measured one.
##            In FINAL metres: model_scale is not applied to them
##   model_scale  (optional) uniform scale of the model about the ground point
##            between its axles; the geometry overrides of the row have to
##            carry the scaled wheelbase and wheel radii
##   fit      (optional) what ModelBikeVisual adds for the rider: handlebar /
##            pegs (true = build a bar with grips / footpegs at the mounts, for
##            a model that has none where the rider needs them), bar_pivot +
##            bar_axis (where and about what axis that bar turns)
## GarageCatalog.load_default() merges the available ones into the roster
## (tier, then price); on a fresh clone the roster is exactly BIKES. A save
## that owns one keeps it (dormant) while the model is absent.
## Geometry overrides are MEASURED on the models; the scale of both comes from
## an ASSUMED wheelbase (scripts/models/bikes/*.json), not a confirmed one.
const MODEL_BIKES: Array[Dictionary] = [
	{
		"id": &"wombat_rx7", "name": "Wombat RX7", "tier": 2, "preset": 1, "price": 9800,
		"model": "ronny",
		"class_name_text": "7 kW light e-moto, 60 V mid-drive",
		"description": "A well-used trail bike straight out of somebody's shed, scuffs and all: a hotter controller than the showroom lightweights, slightly bigger rear wheel, and every scratch earned.",
		"paint": {"frame": "#59615a", "rider": "#2f2f33"},
		"tags": ["moto"],
		"overrides": {
			"bike_mass": 61.0,
			"geo.wheelbase": 1.2475,
			"front_wheel.radius": 0.3219,
			"rear_wheel.radius": 0.3338,
			"power.battery_amps_max": 125.0,
			"power.phase_amps_max": 330.0,
			"power.motor_thermal_mass": 4800.0,
		},
		"stock": {
			"controller": {"name": "125 A sine-wave controller", "mass": 2.1},
			"motor": {"name": "7 kW mid-drive", "mass": 7.4},
		},
		"stock_equiv": [&"batt_60v38", &"tire_lm_f_knobby", &"tire_lm_r_knobby"],
		"mounts": {"peg_left": [-0.15, 0.43, 0.10], "peg_right": [0.15, 0.43, 0.10]},
	},
	{
		"id": &"nullarbor_gt22", "name": "Nullarbor GT22", "tier": 3, "preset": 2, "price": 28000,
		"model": "moto_e",
		"class_name_text": "22 kW hub-steer street e-moto, 72 V",
		"description": "A long, low concept machine with hub-centre steering and wide road rubber. 1.7 m between the axles: unshakeable in a straight line and through fast sweepers, reluctant to wheelie and hard work in tight stuff.",
		"paint": {"frame": "#d8d8dc", "rider": "#1e1e1e"},
		"tags": ["moto"],
		"overrides": {
			"bike_mass": 132.0,
			"geo.wheelbase": 1.70,
			"geo.head_angle_deg": 62.0,
			"geo.fork_offset": 0.03,
			"geo.com_height": 0.56,
			"geo.com_rear_bias": 0.52,
			"geo.steer_inertia": 0.34,
			"geo.steer_damping": 2.6,
			"geo.drag_area": 0.50,
			"front_susp.travel": 0.12,
			"front_susp.spring_rate": 15000.0,
			"front_susp.damp_compression": 800.0,
			"front_susp.damp_rebound": 1400.0,
			"rear_susp.travel": 0.12,
			"rear_susp.spring_rate": 24000.0,
			"rear_susp.damp_compression": 1300.0,
			"rear_susp.damp_rebound": 2100.0,
			"front_wheel.radius": 0.3138,
			"front_wheel.unsprung_mass": 11.0,
			"front_wheel.tire": 0,
			"front_wheel.tire_width": 0.115,
			"front_wheel.brake_torque_max": 560.0,
			"rear_wheel.radius": 0.3137,
			"rear_wheel.unsprung_mass": 14.0,
			"rear_wheel.tire": 0,
			"rear_wheel.tire_width": 0.13,
			"rear_wheel.brake_torque_max": 340.0,
			"power.pack_capacity_ah": 60.0,
			"power.pack_resistance": 0.020,
			"power.battery_amps_max": 300.0,
			"power.phase_amps_max": 600.0,
			"power.gear_ratio": 5.2,
			"power.motor_thermal_mass": 8500.0,
			"power.motor_cooling": 24.0,
			"rider.shift_fore": 0.14,
			"rider.shift_aft": 0.18,
			"rider.shift_vert": 0.08,
		},
		"stock": {
			"battery": {"name": "72 V 60 Ah structural pack", "mass": 24.0},
			"controller": {"name": "300 A FOC controller", "mass": 3.6},
			"motor": {"name": "22 kW mid-drive", "mass": 12.0},
			"fork": {"name": "Hub-centre front arm, 120 mm", "mass": 11.0},
			"shock": {"name": "Twin monoshocks, 120 mm", "mass": 4.2},
			"tire_front": {"name": "Wide sport tyre", "mass": {"front_unsprung": 5.0}},
			"tire_rear": {"name": "Wide sport tyre", "mass": {"rear_unsprung": 6.5}},
		},
		"stock_equiv": [],
		# The processed model is sized from an assumed 1.60 m wheelbase, which makes its wheels 0.59 m
		# across and the cockpit small for the 1.78 m rider. 1.0625 gives 0.63 m wheels (a 17 in. sport
		# rear tyre) and the 1.70 m wheelbase the catalog limits allow (PartData.LIMITS); wheelbase and
		# radii above are the measured values times this.
		"model_scale": 1.0625,
		# Final metres in the scaled model frame (y = 0 ground, z = 0 midway between the axles, -z forward).
		"mounts": {"seat": [0.0, 0.285, 0.40], "grip_left": [-0.25, 0.70, -0.18], "grip_right": [0.25, 0.70, -0.18],
			"peg_left": [-0.27, 0.24, -0.47], "peg_right": [0.27, 0.24, -0.47]},
		# The model has no bar or pegs a rider could use: draw them (ModelBikeVisual.fit).
		"fit": {"handlebar": true, "pegs": true, "bar_pivot": [0.0, 0.47, -0.35], "bar_axis": [0.0, 0.85, 0.53]},
	},
]

## How ProceduralBikeVisual draws each roster bike (ProceduralBikeMesh.STYLES;
## `variant` picks the battery on the MTBs and the trim on the e-motos).
## Bikes not listed (and bikes without a garage) follow their native preset.
const VISUALS := {
	&"bodgie_500": {"style": "mtb", "variant": 0},
	&"yakka_1000": {"style": "mtb", "variant": 1},
	&"shedline_1500": {"style": "mtb", "variant": 2},
	&"quokka_lx6": {"style": "light", "variant": 0},
	&"esplanade_8": {"style": "cruiser", "variant": 0},
	&"currawong_12": {"style": "perf", "variant": 0},
	&"southerly_20": {"style": "perf", "variant": 1},
	&"brickfielder_25": {"style": "perf", "variant": 2},
	&"thylacine_mx60": {"style": "mx", "variant": 0},
	&"wombat_rx7": {"style": "light", "variant": 1},
	&"nullarbor_gt22": {"style": "perf", "variant": 1},
}

class_name PartData
extends RefCounted
## Upgrade-parts catalog. DATA ONLY (see res://garage/README.md).
##
## Every non-cosmetic part is a PHYSICS DELTA on the BikeSpec dictionary
## (EBikeBody3D.get_spec() shape, native/gdextension/spec_dict.cpp):
##
##   ops   [[op, "section.field", value], ...]   op = "set" | "add" | "mul"
##   mass        absolute component mass (kg): REPLACES the bike's stock
##               component in that slot -> spec changes by (part - stock)
##   mass_delta  add-on mass (kg) on top of whatever is fitted
##               both: number = sprung, or {sprung, front_unsprung, rear_unsprung}
##
## Compatibility:
##   tiers       [1..4] whitelist (required)
##   bikes       optional bike-id whitelist
##   needs_tags  every tag must be on the bike      not_tags  none may be
##   drive       "hub" | "mid": drive type the finished build must have
##   attrs       {max_voltage} on controllers: must cover the pack voltage
## Capabilities for other systems: flags {power_maps, regen_adjustable,
## left_hand_rear_brake, stunt_pegs}. Wraps carry `cosmetic` and no physics.

## Slots in APPLICATION ORDER (deterministic build): later slots see the
## result of earlier ones (the sprocket multiplies the motor's gear ratio).
const SLOTS: Array[StringName] = [
	&"battery", &"controller", &"motor", &"sprocket", &"fork", &"shock",
	&"tire_front", &"tire_rear", &"brakes", &"brake_control", &"bars", &"pegs", &"scrape_bar", &"wrap",
]

const SLOT_NAMES := {
	&"battery": "Battery", &"controller": "Controller", &"motor": "Motor",
	&"sprocket": "Gearing", &"fork": "Fork", &"shock": "Shock",
	&"tire_front": "Front tyre", &"tire_rear": "Rear tyre", &"brakes": "Brakes",
	&"brake_control": "Brake controls", &"bars": "Bars", &"pegs": "Pegs", &"scrape_bar": "Scrape bar",
	&"wrap": "Wrap",
}

## Shop tabs, in order.
const CATEGORIES: Array[Dictionary] = [
	{"id": &"battery", "name": "BATTERY", "slots": [&"battery"]},
	{"id": &"controller", "name": "CONTROLLER", "slots": [&"controller"]},
	{"id": &"motor", "name": "MOTOR", "slots": [&"motor"]},
	{"id": &"gearing", "name": "GEARING", "slots": [&"sprocket"]},
	{"id": &"suspension", "name": "SUSPENSION", "slots": [&"fork", &"shock"]},
	{"id": &"tires", "name": "TYRES", "slots": [&"tire_front", &"tire_rear"]},
	{"id": &"brakes", "name": "BRAKES", "slots": [&"brakes", &"brake_control"]},
	{"id": &"controls", "name": "PEGS / BARS", "slots": [&"bars", &"pegs", &"scrape_bar"]},
	{"id": &"wraps", "name": "WRAPS", "slots": [&"wrap"]},
]

const SELL_FRACTION_PART := 0.5
const SELL_FRACTION_BIKE := 0.6

const KNOWN_FLAGS: Array[StringName] = [
	&"power_maps", &"regen_adjustable", &"left_hand_rear_brake", &"stunt_pegs",
	&"scrape_bar", &"waxed_pegs",
]
## Flag `waxed_pegs`: rail friction is multiplied by this
## (GrindController.set_part_friction_multiplier, docs/GRIND_RAILS.md).
const WAXED_PEG_GRIND_FRICTION := 0.6
## Flag `scrape_bar`: native spec key geo.scrape_bar (0 = none, 1 = bar fitted).
const SCRAPE_BAR_SPEC_VALUE := 1.0
const KNOWN_TAGS: Array[String] = ["bicycle", "moto", "hub", "hardtail", "cruiser", "hv"]

## Sanity clamps applied to the finished spec ("section.field" -> [min, max]).
## "*_wheel" / "*_susp" apply to both ends. Stock bikes and every single part
## must stay inside them (checked at load); stacked parts are clamped.
const SPEC_LIMITS := {
	"bike_mass": [14.0, 220.0],
	"geo.wheelbase": [0.95, 1.70],
	"geo.head_angle_deg": [58.0, 74.0],
	"geo.com_height": [0.40, 1.10],
	"geo.com_rear_bias": [0.40, 0.68],
	"geo.steer_inertia": [0.05, 0.60],
	"geo.steer_damping": [0.2, 8.0],
	"geo.fork_flex": [0.0, 1.0],
	"geo.drag_area": [0.30, 0.90],
	"*_susp.travel": [0.02, 0.36],
	"*_susp.spring_rate": [3000.0, 90000.0],
	"*_susp.progression": [0.0, 1.2],
	"*_susp.preload": [0.0, 0.04],
	"*_susp.damp_compression": [120.0, 2600.0],
	"*_susp.damp_rebound": [180.0, 4200.0],
	"*_susp.bump_stop_rate": [80000.0, 900000.0],
	"*_susp.bump_stop_len": [0.004, 0.04],
	"*_wheel.unsprung_mass": [1.2, 30.0],
	"*_wheel.spin_inertia": [0.05, 1.4],
	"*_wheel.tire_stiffness": [60000.0, 320000.0],
	"*_wheel.tire_width": [0.035, 0.16],
	"*_wheel.tire": [0, 2],
	"*_wheel.brake_torque_max": [40.0, 1400.0],
	"power.drive": [0, 1],
	"power.pack_voltage_nominal": [24.0, 450.0],
	"power.pack_capacity_ah": [4.0, 120.0],
	"power.pack_resistance": [0.004, 0.5],
	"power.battery_amps_max": [5.0, 600.0],
	"power.phase_amps_max": [10.0, 1200.0],
	"power.motor_kv": [2.0, 200.0],
	"power.motor_resistance": [0.002, 0.5],
	"power.gear_ratio": [1.0, 16.0],
	"power.efficiency": [0.5, 0.99],
	"power.regen_amps_max": [0.0, 200.0],
	"power.motor_thermal_mass": [500.0, 40000.0],
	"power.motor_cooling": [1.0, 120.0],
	"power.ctrl_thermal_mass": [100.0, 8000.0],
	"power.ctrl_cooling": [1.0, 80.0],
	"power.ctrl_resistance": [0.0005, 0.05],
	"rider.shift_fore": [0.05, 0.40],
	"rider.shift_aft": [0.05, 0.50],
	"rider.shift_lat": [0.05, 0.30],
	"rider.shift_vert": [0.03, 0.26],
	"rider.agility": [3.0, 16.0],
}
## Both wheels together may not weigh more than this share of the bike.
const MAX_UNSPRUNG_FRACTION := 0.62

## Mirror of kGrip in native/core/src/surfaces.cpp ([tire][surface] multiplier
## on mu) - display only (GarageStats grip scores); the core does the physics.
## Surface order: dry, wet, paint, pump, hardpack, gravel, mud, sand, grass, wood.
const TIRE_GRIP: Array[Array] = [
	[1.00, 0.90, 0.90, 1.00, 0.80, 0.70, 0.50, 0.60, 0.65, 1.00],   # slick
	[0.95, 0.98, 1.00, 0.95, 1.00, 0.95, 0.85, 0.85, 0.95, 0.97],   # dual-sport
	[0.88, 0.95, 0.95, 0.88, 1.12, 1.15, 1.25, 1.15, 1.20, 0.90],   # knobby
]
const TIRE_NAMES: PackedStringArray = ["Slick", "Dual-sport", "Knobby"]

const T_ALL := [1, 2, 3, 4]
const T_MOTO := [2, 3, 4]

const PARTS: Array[Dictionary] = [
	# ===================================================== BATTERY ==========
	# Pack mass follows energy (~5.6 kg/kWh incl. case + BMS); resistance
	# follows cell count and quality. Voltage must be covered by the controller.
	{"id": &"batt_48v20", "slot": &"battery", "name": "48 V 20 Ah triangle pack", "price": 320, "tiers": [1],
		"desc": "960 Wh. More range and less sag than a bottle pack.",
		"mass": 5.6,
		"ops": [["set", "power.pack_voltage_nominal", 48.0], ["set", "power.pack_capacity_ah", 20.0], ["set", "power.pack_resistance", 0.10]]},
	{"id": &"batt_52v20", "slot": &"battery", "name": "52 V 20 Ah pack", "price": 440, "tiers": [1],
		"desc": "1040 Wh. The cheap overvolt: 8 % more speed on a 48 V controller.",
		"mass": 6.0,
		"ops": [["set", "power.pack_voltage_nominal", 52.0], ["set", "power.pack_capacity_ah", 20.0], ["set", "power.pack_resistance", 0.095]]},
	{"id": &"batt_60v24", "slot": &"battery", "name": "60 V 24 Ah pack", "price": 780, "tiers": [1],
		"desc": "1440 Wh. Needs a controller rated for 60 V. Heavy for a bicycle frame.",
		"mass": 8.2,
		"ops": [["set", "power.pack_voltage_nominal", 60.0], ["set", "power.pack_capacity_ah", 24.0], ["set", "power.pack_resistance", 0.080],
			["add", "geo.com_height", 0.005]]},
	{"id": &"batt_72v20", "slot": &"battery", "name": "72 V 20 Ah high-discharge pack", "price": 980, "tiers": [1],
		"desc": "1440 Wh of 72 V in a bicycle triangle. Needs a 72 V controller. This is how hub motors melt.",
		"mass": 8.4,
		"ops": [["set", "power.pack_voltage_nominal", 72.0], ["set", "power.pack_capacity_ah", 20.0], ["set", "power.pack_resistance", 0.085],
			["add", "geo.com_height", 0.005]]},
	{"id": &"batt_60v38", "slot": &"battery", "name": "60 V 38 Ah pack", "price": 1400, "tiers": [2],
		"desc": "2280 Wh. The light e-moto standard.",
		"mass": 12.5,
		"ops": [["set", "power.pack_voltage_nominal", 60.0], ["set", "power.pack_capacity_ah", 38.0], ["set", "power.pack_resistance", 0.045]]},
	{"id": &"batt_72v35", "slot": &"battery", "name": "72 V 35 Ah pack", "price": 1900, "tiers": [2],
		"desc": "2520 Wh. 20 % more voltage: more top speed and more power from the same amps.",
		"mass": 14.0,
		"ops": [["set", "power.pack_voltage_nominal", 72.0], ["set", "power.pack_capacity_ah", 35.0], ["set", "power.pack_resistance", 0.042]]},
	{"id": &"batt_72v45", "slot": &"battery", "name": "72 V 45 Ah pack", "price": 2600, "tiers": [2, 3],
		"desc": "3240 Wh, low-resistance cells. 18 kg.",
		"mass": 18.0,
		"ops": [["set", "power.pack_voltage_nominal", 72.0], ["set", "power.pack_capacity_ah", 45.0], ["set", "power.pack_resistance", 0.030]]},
	{"id": &"batt_72v55", "slot": &"battery", "name": "72 V 55 Ah pack", "price": 3400, "tiers": [3],
		"desc": "3960 Wh. Holds its voltage under 300 A.",
		"mass": 22.0,
		"ops": [["set", "power.pack_voltage_nominal", 72.0], ["set", "power.pack_capacity_ah", 55.0], ["set", "power.pack_resistance", 0.022]]},
	{"id": &"batt_84v50", "slot": &"battery", "name": "84 V 50 Ah pack", "price": 4600, "tiers": [3],
		"desc": "4200 Wh at 84 V. Needs an 84 V controller.",
		"mass": 23.5,
		"ops": [["set", "power.pack_voltage_nominal", 84.0], ["set", "power.pack_capacity_ah", 50.0], ["set", "power.pack_resistance", 0.024]]},
	{"id": &"batt_84v65", "slot": &"battery", "name": "84 V 65 Ah endurance pack", "price": 6200, "tiers": [3],
		"desc": "5460 Wh. 30 kg of range and almost no sag - you will feel it in the air.",
		"mass": 30.0,
		"ops": [["set", "power.pack_voltage_nominal", 84.0], ["set", "power.pack_capacity_ah", 65.0], ["set", "power.pack_resistance", 0.018],
			["add", "geo.com_height", 0.006]]},
	{"id": &"batt_hv_sprint", "slot": &"battery", "name": "HV sprint pack, 360 V 12 Ah", "price": 5200, "tiers": [4],
		"desc": "4320 Wh. Ten kilos lighter for moto-length sessions; sags more and empties fast.",
		"mass": 24.0,
		"ops": [["set", "power.pack_voltage_nominal", 360.0], ["set", "power.pack_capacity_ah", 12.0], ["set", "power.pack_resistance", 0.125],
			["add", "geo.com_height", -0.006]]},
	{"id": &"batt_hv_range", "slot": &"battery", "name": "HV long-range pack, 360 V 22 Ah", "price": 7500, "tiers": [4],
		"desc": "7920 Wh. More range, less sag, seven more kilos.",
		"mass": 41.0,
		"ops": [["set", "power.pack_voltage_nominal", 360.0], ["set", "power.pack_capacity_ah", 22.0], ["set", "power.pack_resistance", 0.075],
			["add", "geo.com_height", 0.004]]},
	{"id": &"batt_hv_race", "slot": &"battery", "name": "HV race pack, 400 V 18 Ah", "price": 11000, "tiers": [4],
		"desc": "7200 Wh at 400 V with race cells: 11 % more voltage everywhere.",
		"mass": 36.5,
		"ops": [["set", "power.pack_voltage_nominal", 400.0], ["set", "power.pack_capacity_ah", 18.0], ["set", "power.pack_resistance", 0.070]]},

	# ===================================================== CONTROLLER =======
	{"id": &"ctrl_t1_45", "slot": &"controller", "name": "45 A sine-wave FOC, 60 V", "price": 240, "tiers": [1],
		"desc": "45 battery / 120 phase amps, rated to 60 V. Three ride modes and adjustable regen.",
		"mass": 0.7, "attrs": {"max_voltage": 60.0},
		"flags": {"power_maps": [0, 1, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 45.0], ["set", "power.phase_amps_max", 120.0], ["set", "power.regen_amps_max", 15.0],
			["set", "power.ctrl_resistance", 0.009], ["set", "power.ctrl_cooling", 4.5], ["set", "power.ctrl_thermal_mass", 450.0]]},
	{"id": &"ctrl_t1_60", "slot": &"controller", "name": "60 A programmable FOC, 72 V", "price": 480, "tiers": [1],
		"desc": "60 battery / 160 phase amps, rated to 72 V. All four power maps. More than a bicycle hub can take for long.",
		"mass": 1.0, "attrs": {"max_voltage": 72.0},
		"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 60.0], ["set", "power.phase_amps_max", 160.0], ["set", "power.regen_amps_max", 20.0],
			["set", "power.ctrl_resistance", 0.007], ["set", "power.ctrl_cooling", 6.0], ["set", "power.ctrl_thermal_mass", 600.0]]},
	{"id": &"ctrl_m_150", "slot": &"controller", "name": "150 A FOC, 72 V", "price": 950, "tiers": [2],
		"desc": "150 battery / 400 phase amps. All four power maps, adjustable regen.",
		"mass": 2.4, "attrs": {"max_voltage": 72.0},
		"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 150.0], ["set", "power.phase_amps_max", 400.0], ["set", "power.regen_amps_max", 40.0],
			["set", "power.ctrl_resistance", 0.0035], ["set", "power.ctrl_cooling", 8.0], ["set", "power.ctrl_thermal_mass", 1100.0]]},
	{"id": &"ctrl_m_220", "slot": &"controller", "name": "220 A FOC, 84 V", "price": 1700, "tiers": [2, 3],
		"desc": "220 battery / 480 phase amps, rated to 84 V. All four power maps.",
		"mass": 3.0, "attrs": {"max_voltage": 84.0},
		"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 220.0], ["set", "power.phase_amps_max", 480.0], ["set", "power.regen_amps_max", 50.0],
			["set", "power.ctrl_resistance", 0.0030], ["set", "power.ctrl_cooling", 10.0], ["set", "power.ctrl_thermal_mass", 1300.0]]},
	{"id": &"ctrl_m_350", "slot": &"controller", "name": "350 A FOC, 84 V", "price": 3000, "tiers": [3],
		"desc": "350 battery / 680 phase amps. All four power maps, strong regen.",
		"mass": 3.9, "attrs": {"max_voltage": 84.0},
		"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 350.0], ["set", "power.phase_amps_max", 680.0], ["set", "power.regen_amps_max", 80.0],
			["set", "power.ctrl_resistance", 0.0022], ["set", "power.ctrl_cooling", 14.0], ["set", "power.ctrl_thermal_mass", 1800.0]]},
	{"id": &"ctrl_m_450", "slot": &"controller", "name": "450 A race FOC, 96 V", "price": 4600, "tiers": [3],
		"desc": "450 battery / 850 phase amps, rated to 96 V. The pack and the rear tyre become the limit.",
		"mass": 4.6, "attrs": {"max_voltage": 96.0},
		"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 450.0], ["set", "power.phase_amps_max", 850.0], ["set", "power.regen_amps_max", 100.0],
			["set", "power.ctrl_resistance", 0.0018], ["set", "power.ctrl_cooling", 18.0], ["set", "power.ctrl_thermal_mass", 2200.0]]},
	{"id": &"ctrl_hv_race", "slot": &"controller", "name": "HV race inverter, 200 A", "price": 9500, "tiers": [4],
		"desc": "200 battery / 340 phase amps at up to 450 V: 72 kW from the stock pack. Stronger regen.",
		"mass": 5.6, "attrs": {"max_voltage": 450.0},
		"flags": {"power_maps": [0, 1, 2, 3], "regen_adjustable": true},
		"ops": [["set", "power.battery_amps_max", 200.0], ["set", "power.phase_amps_max", 340.0], ["set", "power.regen_amps_max", 60.0],
			["set", "power.ctrl_resistance", 0.005], ["set", "power.ctrl_cooling", 38.0], ["set", "power.ctrl_thermal_mass", 2900.0]]},

	# ===================================================== MOTOR ============
	# A hub motor's mass is UNSPRUNG (rear wheel); a mid-drive hangs in the frame.
	{"id": &"motor_t1_hub1500", "slot": &"motor", "name": "1500 W wide-stator hub", "price": 380, "tiers": [1],
		"desc": "Faster wind, lower resistance, more copper to soak up heat. 7.8 kg in the rear wheel.",
		"mass": {"rear_unsprung": 7.8},
		"ops": [["set", "power.drive", 0], ["set", "power.gear_ratio", 1.0], ["set", "power.efficiency", 0.98],
			["set", "power.motor_kv", 8.0], ["set", "power.motor_resistance", 0.095],
			["set", "power.motor_thermal_mass", 2900.0], ["set", "power.motor_cooling", 6.5], ["set", "rear_wheel.spin_inertia", 0.33]]},
	{"id": &"motor_t1_hub3000", "slot": &"motor", "name": "3 kW hot-rod hub", "price": 720, "tiers": [1],
		"desc": "A moped-size hub in a bicycle wheel: takes real phase amps without cooking, and puts 10.5 kg on the rear axle.",
		"mass": {"rear_unsprung": 10.5},
		"ops": [["set", "power.drive", 0], ["set", "power.gear_ratio", 1.0], ["set", "power.efficiency", 0.98],
			["set", "power.motor_kv", 9.0], ["set", "power.motor_resistance", 0.060],
			["set", "power.motor_thermal_mass", 4200.0], ["set", "power.motor_cooling", 8.0], ["set", "rear_wheel.spin_inertia", 0.40]]},
	{"id": &"motor_t1_mid", "slot": &"motor", "name": "3 kW mid-drive conversion kit", "price": 1150, "tiers": [1],
		"desc": "Moves the motor into the frame: the heavy hub comes out of the rear wheel and a 9:1 reduction multiplies torque. Unlocks gearing changes.",
		"mass": 6.0,
		"ops": [["set", "power.drive", 1], ["set", "power.gear_ratio", 9.0], ["set", "power.efficiency", 0.90],
			["set", "power.motor_kv", 70.0], ["set", "power.motor_resistance", 0.035],
			["set", "power.motor_thermal_mass", 2600.0], ["set", "power.motor_cooling", 9.0], ["set", "rear_wheel.spin_inertia", 0.19]]},
	{"id": &"motor_t2_hub", "slot": &"motor", "name": "8 kW hub-motor rear wheel", "price": 1300, "tiers": [2],
		"desc": "Silent, chainless direct drive. 13.5 kg of motor in the rear wheel: the suspension will tell you about every bump.",
		"mass": {"rear_unsprung": 13.5},
		"ops": [["set", "power.drive", 0], ["set", "power.gear_ratio", 1.0], ["set", "power.efficiency", 0.98],
			["set", "power.motor_kv", 11.0], ["set", "power.motor_resistance", 0.045],
			["set", "power.motor_thermal_mass", 6000.0], ["set", "power.motor_cooling", 10.0], ["add", "rear_wheel.spin_inertia", 0.22]]},
	{"id": &"motor_t2_torque", "slot": &"motor", "name": "Torque-wind mid motor", "price": 850, "tiers": [2],
		"desc": "Lower kv: 14 % more torque per amp, 12 % less top speed.",
		"mass": 7.4,
		"ops": [["mul", "power.motor_kv", 0.88], ["mul", "power.motor_resistance", 1.08], ["mul", "power.motor_thermal_mass", 1.05]]},
	{"id": &"motor_t2_race", "slot": &"motor", "name": "Race mid motor, forced-air", "price": 1500, "tiers": [2],
		"desc": "Higher kv for top end, lower resistance and far better cooling.",
		"mass": 8.4,
		"ops": [["mul", "power.motor_kv", 1.15], ["mul", "power.motor_resistance", 0.85],
			["mul", "power.motor_thermal_mass", 1.30], ["mul", "power.motor_cooling", 1.35]]},
	{"id": &"motor_t3_race", "slot": &"motor", "name": "Liquid-cooled race motor", "price": 3200, "tiers": [3],
		"desc": "12 % more kv, 20 % less resistance and a water jacket: stays out of thermal derate.",
		"mass": 13.0,
		"ops": [["mul", "power.motor_kv", 1.12], ["mul", "power.motor_resistance", 0.80],
			["mul", "power.motor_thermal_mass", 1.35], ["mul", "power.motor_cooling", 1.50]]},
	{"id": &"motor_t4_factory", "slot": &"motor", "name": "Factory-spec rotor and oil cooling", "price": 8000, "tiers": [4],
		"desc": "Lower losses and 40 % more cooling for full-power motos.",
		"mass": 17.5,
		"ops": [["mul", "power.motor_resistance", 0.85], ["mul", "power.motor_thermal_mass", 1.15], ["mul", "power.motor_cooling", 1.40]]},

	# ===================================================== GEARING ==========
	# gear_ratio = motor revs per wheel rev. Direct-drive hubs have no gearing.
	{"id": &"sprocket_short_2", "slot": &"sprocket", "name": "Rear sprocket +5 teeth", "price": 85, "tiers": T_ALL, "drive": "mid",
		"desc": "13 % shorter: more wheel torque, less top speed.",
		"mass_delta": 0.15, "ops": [["mul", "power.gear_ratio", 1.13]]},
	{"id": &"sprocket_short_1", "slot": &"sprocket", "name": "Rear sprocket +3 teeth", "price": 60, "tiers": T_ALL, "drive": "mid",
		"desc": "7 % shorter gearing.",
		"mass_delta": 0.08, "ops": [["mul", "power.gear_ratio", 1.07]]},
	{"id": &"sprocket_tall_1", "slot": &"sprocket", "name": "Rear sprocket -3 teeth", "price": 60, "tiers": T_ALL, "drive": "mid",
		"desc": "7 % taller gearing.",
		"mass_delta": -0.06, "ops": [["mul", "power.gear_ratio", 0.93]]},
	{"id": &"sprocket_tall_2", "slot": &"sprocket", "name": "Rear sprocket -5 teeth", "price": 85, "tiers": T_ALL, "drive": "mid",
		"desc": "13 % taller: more top speed if the motor has the power to pull it.",
		"mass_delta": -0.10, "ops": [["mul", "power.gear_ratio", 0.87]]},

	# ===================================================== SUSPENSION =======
	{"id": &"fork_t1_air140", "slot": &"fork", "name": "140 mm air trail fork", "price": 260, "tiers": [1],
		"desc": "Stiffer chassis, real damping and a progressive air spring.",
		"mass": 2.1,
		"ops": [["set", "front_susp.travel", 0.14], ["set", "front_susp.spring_rate", 7800.0], ["set", "front_susp.progression", 0.25],
			["set", "front_susp.preload", 0.008], ["set", "front_susp.damp_compression", 420.0], ["set", "front_susp.damp_rebound", 650.0],
			["set", "front_susp.bump_stop_rate", 220000.0], ["set", "front_susp.bump_stop_len", 0.014],
			["set", "geo.fork_flex", 0.45], ["add", "geo.com_height", 0.005]]},
	{"id": &"fork_t1_dc200", "slot": &"fork", "name": "200 mm dual-crown DH fork", "price": 640, "tiers": [1],
		"desc": "Two crowns, 200 mm of travel, hardly any flex. Slackens the head angle a degree and adds steering mass.",
		"mass": 3.1,
		"ops": [["set", "front_susp.travel", 0.20], ["set", "front_susp.spring_rate", 7200.0], ["set", "front_susp.progression", 0.15],
			["set", "front_susp.preload", 0.010], ["set", "front_susp.damp_compression", 520.0], ["set", "front_susp.damp_rebound", 850.0],
			["set", "front_susp.bump_stop_rate", 240000.0], ["set", "front_susp.bump_stop_len", 0.016],
			["set", "geo.fork_flex", 0.20], ["add", "geo.head_angle_deg", -1.0], ["add", "geo.com_height", 0.015],
			["add", "geo.steer_inertia", 0.02]]},
	{"id": &"fork_revalve", "slot": &"fork", "name": "Fork re-valve and springs", "price": 450, "tiers": T_MOTO,
		"desc": "Firmer springs and 20 % more damping: holds up under braking and landings.",
		"mass_delta": 0.0,
		"ops": [["mul", "front_susp.spring_rate", 1.08], ["mul", "front_susp.damp_compression", 1.20], ["mul", "front_susp.damp_rebound", 1.20],
			["mul", "front_susp.bump_stop_rate", 1.25], ["mul", "geo.fork_flex", 0.80]]},
	{"id": &"fork_longtravel", "slot": &"fork", "name": "Long-travel fork kit, +30 mm", "price": 900, "tiers": [2, 3],
		"desc": "30 mm more stroke for bigger hits. Sits a little taller.",
		"mass_delta": 0.6,
		"ops": [["add", "front_susp.travel", 0.03], ["mul", "front_susp.spring_rate", 0.96], ["mul", "front_susp.damp_compression", 1.10],
			["mul", "front_susp.damp_rebound", 1.10], ["add", "geo.com_height", 0.012]]},
	{"id": &"fork_cartridge", "slot": &"fork", "name": "Closed-cartridge fork kit", "price": 1400, "tiers": T_MOTO,
		"desc": "Race damping: 40 % more control, progressive, deeper bump stops, half the flex.",
		"mass_delta": 0.3,
		"ops": [["mul", "front_susp.spring_rate", 1.12], ["add", "front_susp.progression", 0.05],
			["mul", "front_susp.damp_compression", 1.40], ["mul", "front_susp.damp_rebound", 1.35],
			["mul", "front_susp.bump_stop_rate", 1.50], ["add", "front_susp.bump_stop_len", 0.005], ["mul", "geo.fork_flex", 0.50]]},
	{"id": &"fork_pro_mx", "slot": &"fork", "name": "Pro MX fork valving", "price": 2400, "tiers": [4],
		"desc": "Works-style shim stacks for the flagship's fork: firmer mid-stroke and far more bottoming control for big landings.",
		"mass_delta": 0.0,
		"ops": [["mul", "front_susp.spring_rate", 1.05], ["add", "front_susp.progression", 0.08],
			["mul", "front_susp.damp_compression", 1.25], ["mul", "front_susp.damp_rebound", 1.20],
			["mul", "front_susp.bump_stop_rate", 1.40]]},
	{"id": &"shock_revalve", "slot": &"shock", "name": "Shock re-valve and spring", "price": 380, "tiers": T_MOTO,
		"desc": "Firmer spring and 20 % more damping.",
		"mass_delta": 0.0,
		"ops": [["mul", "rear_susp.spring_rate", 1.08], ["mul", "rear_susp.damp_compression", 1.20], ["mul", "rear_susp.damp_rebound", 1.20],
			["mul", "rear_susp.bump_stop_rate", 1.25]]},
	{"id": &"shock_longtravel", "slot": &"shock", "name": "Long-travel shock, +30 mm", "price": 800, "tiers": [2, 3],
		"desc": "30 mm more rear wheel travel. Sits a little taller.",
		"mass_delta": 0.4,
		"ops": [["add", "rear_susp.travel", 0.03], ["mul", "rear_susp.spring_rate", 0.96], ["mul", "rear_susp.damp_compression", 1.10],
			["mul", "rear_susp.damp_rebound", 1.10], ["add", "geo.com_height", 0.010]]},
	{"id": &"shock_piggyback", "slot": &"shock", "name": "Piggyback reservoir shock", "price": 1250, "tiers": T_MOTO,
		"desc": "Race shock: 40 % more damping, more progression, big-hit bottoming control.",
		"mass_delta": 0.5,
		"ops": [["mul", "rear_susp.spring_rate", 1.12], ["add", "rear_susp.progression", 0.10],
			["mul", "rear_susp.damp_compression", 1.40], ["mul", "rear_susp.damp_rebound", 1.35],
			["mul", "rear_susp.bump_stop_rate", 1.50], ["add", "rear_susp.bump_stop_len", 0.005]]},

	# ===================================================== TYRES ============
	# tire: 0 slick, 1 dual-sport, 2 knobby (grip per surface: TIRE_GRIP above).
	# -- bicycle sizes (tier 1) --
	{"id": &"tire_t1_f_slick", "slot": &"tire_front", "name": "2.4 in. street slick", "price": 45, "tiers": [1],
		"desc": "Best grip on tarmac, hopeless in mud.",
		"mass": {"front_unsprung": 0.8},
		"ops": [["set", "front_wheel.tire", 0], ["set", "front_wheel.tire_width", 0.060], ["mul", "front_wheel.tire_stiffness", 1.08], ["mul", "front_wheel.spin_inertia", 0.93]]},
	{"id": &"tire_t1_f_knobby", "slot": &"tire_front", "name": "2.6 in. trail knobby", "price": 55, "tiers": [1],
		"desc": "Bites in dirt, squirms on tarmac.",
		"mass": {"front_unsprung": 1.15},
		"ops": [["set", "front_wheel.tire", 2], ["set", "front_wheel.tire_width", 0.066], ["mul", "front_wheel.tire_stiffness", 0.95], ["mul", "front_wheel.spin_inertia", 1.06]]},
	{"id": &"tire_t1_r_slick", "slot": &"tire_rear", "name": "2.4 in. street slick", "price": 45, "tiers": [1],
		"desc": "Best grip on tarmac, hopeless in mud.",
		"mass": {"rear_unsprung": 0.8},
		"ops": [["set", "rear_wheel.tire", 0], ["set", "rear_wheel.tire_width", 0.060], ["mul", "rear_wheel.tire_stiffness", 1.08], ["mul", "rear_wheel.spin_inertia", 0.97]]},
	{"id": &"tire_t1_r_knobby", "slot": &"tire_rear", "name": "2.6 in. trail knobby", "price": 55, "tiers": [1],
		"desc": "Drive traction off-road.",
		"mass": {"rear_unsprung": 1.15},
		"ops": [["set", "rear_wheel.tire", 2], ["set", "rear_wheel.tire_width", 0.066], ["mul", "rear_wheel.tire_stiffness", 0.95], ["mul", "rear_wheel.spin_inertia", 1.03]]},
	{"id": &"tire_t1_r_fat", "slot": &"tire_rear", "name": "3.0 in. moped-rated rear", "price": 85, "tiers": [1],
		"desc": "A stiff, heavy all-surface carcass that survives hub-motor torque. Floats better on sand.",
		"mass": {"rear_unsprung": 1.9},
		"ops": [["set", "rear_wheel.tire", 1], ["set", "rear_wheel.tire_width", 0.076], ["mul", "rear_wheel.tire_stiffness", 1.20], ["mul", "rear_wheel.spin_inertia", 1.12]]},
	# -- light moto sizes (tier 2) --
	{"id": &"tire_lm_f_slick", "slot": &"tire_front", "name": "Supermoto slick, front", "price": 110, "tiers": [2],
		"desc": "Tarmac grip and a stiffer carcass.",
		"mass": {"front_unsprung": 2.2},
		"ops": [["set", "front_wheel.tire", 0], ["mul", "front_wheel.tire_stiffness", 1.08], ["mul", "front_wheel.spin_inertia", 0.96]]},
	{"id": &"tire_lm_f_dual", "slot": &"tire_front", "name": "Dual-sport, front", "price": 95, "tiers": [2],
		"desc": "The compromise: fine everywhere, best nowhere.",
		"mass": {"front_unsprung": 2.3},
		"ops": [["set", "front_wheel.tire", 1]]},
	{"id": &"tire_lm_f_knobby", "slot": &"tire_front", "name": "Light knobby, front", "price": 100, "tiers": [2],
		"desc": "Dirt front-end bite.",
		"mass": {"front_unsprung": 2.4},
		"ops": [["set", "front_wheel.tire", 2]]},
	{"id": &"tire_lm_r_slick", "slot": &"tire_rear", "name": "Supermoto slick, rear (wide)", "price": 130, "tiers": [2],
		"desc": "Tarmac drive grip, 10 % wider.",
		"mass": {"rear_unsprung": 2.7},
		"ops": [["set", "rear_wheel.tire", 0], ["mul", "rear_wheel.tire_width", 1.10], ["mul", "rear_wheel.tire_stiffness", 1.08], ["mul", "rear_wheel.spin_inertia", 0.97]]},
	{"id": &"tire_lm_r_dual", "slot": &"tire_rear", "name": "Dual-sport, rear", "price": 115, "tiers": [2],
		"desc": "The compromise: fine everywhere, best nowhere.",
		"mass": {"rear_unsprung": 2.8},
		"ops": [["set", "rear_wheel.tire", 1]]},
	{"id": &"tire_lm_r_knobby", "slot": &"tire_rear", "name": "Light knobby, rear", "price": 120, "tiers": [2],
		"desc": "Dirt drive traction.",
		"mass": {"rear_unsprung": 2.9},
		"ops": [["set", "rear_wheel.tire", 2]]},
	{"id": &"tire_lm_r_paddle", "slot": &"tire_rear", "name": "Soft-terrain knobby, rear (wide)", "price": 170, "tiers": [2],
		"desc": "25 % wider with tall lugs: floats on sand and mud, heavy and vague on tarmac.",
		"mass": {"rear_unsprung": 3.5},
		"ops": [["set", "rear_wheel.tire", 2], ["mul", "rear_wheel.tire_width", 1.25], ["mul", "rear_wheel.tire_stiffness", 0.92], ["mul", "rear_wheel.spin_inertia", 1.10]]},
	# -- full-size moto (tiers 3-4) --
	{"id": &"tire_fs_f_slick", "slot": &"tire_front", "name": "Supermoto slick, front", "price": 190, "tiers": [3, 4],
		"desc": "Tarmac grip and a stiffer carcass.",
		"mass": {"front_unsprung": 3.5},
		"ops": [["set", "front_wheel.tire", 0], ["mul", "front_wheel.tire_stiffness", 1.08], ["mul", "front_wheel.spin_inertia", 0.96]]},
	{"id": &"tire_fs_f_dual", "slot": &"tire_front", "name": "Dual-sport, front", "price": 170, "tiers": [3, 4],
		"desc": "The compromise: fine everywhere, best nowhere.",
		"mass": {"front_unsprung": 3.8},
		"ops": [["set", "front_wheel.tire", 1]]},
	{"id": &"tire_fs_f_knobby", "slot": &"tire_front", "name": "MX knobby, front", "price": 180, "tiers": [3, 4],
		"desc": "Dirt front-end bite.",
		"mass": {"front_unsprung": 4.0},
		"ops": [["set", "front_wheel.tire", 2]]},
	{"id": &"tire_fs_r_slick", "slot": &"tire_rear", "name": "Supermoto slick, rear (wide)", "price": 230, "tiers": [3, 4],
		"desc": "Tarmac drive grip, 10 % wider.",
		"mass": {"rear_unsprung": 4.6},
		"ops": [["set", "rear_wheel.tire", 0], ["mul", "rear_wheel.tire_width", 1.10], ["mul", "rear_wheel.tire_stiffness", 1.08], ["mul", "rear_wheel.spin_inertia", 0.97]]},
	{"id": &"tire_fs_r_dual", "slot": &"tire_rear", "name": "Dual-sport, rear", "price": 200, "tiers": [3, 4],
		"desc": "The compromise: fine everywhere, best nowhere.",
		"mass": {"rear_unsprung": 5.0},
		"ops": [["set", "rear_wheel.tire", 1]]},
	{"id": &"tire_fs_r_knobby", "slot": &"tire_rear", "name": "MX knobby, rear", "price": 210, "tiers": [3, 4],
		"desc": "Dirt drive traction.",
		"mass": {"rear_unsprung": 5.4},
		"ops": [["set", "rear_wheel.tire", 2]]},
	{"id": &"tire_fs_r_paddle", "slot": &"tire_rear", "name": "Soft-terrain knobby, rear (wide)", "price": 280, "tiers": [3, 4],
		"desc": "20 % wider with tall lugs: floats on sand and mud, heavy and vague on tarmac.",
		"mass": {"rear_unsprung": 6.2},
		"ops": [["set", "rear_wheel.tire", 2], ["mul", "rear_wheel.tire_width", 1.20], ["mul", "rear_wheel.tire_stiffness", 0.92], ["mul", "rear_wheel.spin_inertia", 1.08]]},

	# ===================================================== BRAKES ===========
	{"id": &"brake_t1_hyd180", "slot": &"brakes", "name": "Hydraulic 2-piston, 180 mm rotors", "price": 160, "tiers": [1],
		"desc": "Real stopping power for a bicycle frame.",
		"mass": {"front_unsprung": 0.42, "rear_unsprung": 0.42},
		"ops": [["set", "front_wheel.brake_torque_max", 230.0], ["set", "rear_wheel.brake_torque_max", 170.0]]},
	{"id": &"brake_t1_dh203", "slot": &"brakes", "name": "4-piston DH brakes, 203 mm rotors", "price": 340, "tiers": [1],
		"desc": "Downhill-race brakes: more torque than the front tyre can use. Mind the fork.",
		"mass": {"front_unsprung": 0.55, "rear_unsprung": 0.50},
		"ops": [["set", "front_wheel.brake_torque_max", 330.0], ["set", "rear_wheel.brake_torque_max", 230.0]]},
	{"id": &"brake_sintered", "slot": &"brakes", "name": "Sintered pads and braided lines", "price": 180, "tiers": T_MOTO,
		"desc": "15 % more brake torque at the same lever.",
		"mass_delta": 0.0,
		"ops": [["mul", "front_wheel.brake_torque_max", 1.15], ["mul", "rear_wheel.brake_torque_max", 1.15]]},
	{"id": &"brake_bigrotor", "slot": &"brakes", "name": "Oversize rotors, 4-piston front", "price": 650, "tiers": T_MOTO,
		"desc": "35 % more front and 20 % more rear torque. Half a kilo more unsprung mass.",
		"mass_delta": {"front_unsprung": 0.35, "rear_unsprung": 0.15},
		"ops": [["mul", "front_wheel.brake_torque_max", 1.35], ["mul", "rear_wheel.brake_torque_max", 1.20]]},
	{"id": &"brake_race", "slot": &"brakes", "name": "Monobloc race brakes", "price": 1500, "tiers": [3, 4],
		"desc": "60 % more front and 30 % more rear torque from lighter parts.",
		"mass_delta": {"front_unsprung": 0.25, "rear_unsprung": 0.10},
		"ops": [["mul", "front_wheel.brake_torque_max", 1.60], ["mul", "rear_wheel.brake_torque_max", 1.30]]},
	{"id": &"lhrb_kit", "slot": &"brake_control", "name": "Left-hand rear brake kit", "price": 220, "tiers": T_MOTO,
		"desc": "Moves the rear brake to a lever on the left bar: fine wheelie control with your feet off the pegs.",
		"mass_delta": 0.35,
		"flags": {"left_hand_rear_brake": true},
		"ops": []},
	{"id": &"shock_pro_mx", "slot": &"shock", "name": "Pro MX shock valving", "price": 2200, "tiers": [4],
		"desc": "Works-style valving for the flagship's shock: holds up on jump faces and flat landings.",
		"mass_delta": 0.0,
		"ops": [["mul", "rear_susp.spring_rate", 1.05], ["add", "rear_susp.progression", 0.08],
			["mul", "rear_susp.damp_compression", 1.25], ["mul", "rear_susp.damp_rebound", 1.20],
			["mul", "rear_susp.bump_stop_rate", 1.40]]},

	# ===================================================== PEGS / BARS ======
	{"id": &"bars_wide", "slot": &"bars", "name": "Wide riser bars", "price": 70, "tiers": T_ALL,
		"desc": "More leverage and room to move: a little more side-to-side body range, slightly slower steering.",
		"mass_delta": 0.10,
		"ops": [["add", "geo.steer_inertia", 0.012], ["add", "rider.shift_lat", 0.012]]},
	{"id": &"bars_stunt", "slot": &"bars", "name": "High-rise stunt bars", "price": 120, "tiers": T_ALL,
		"desc": "Tall bars to hang off the back: more rearward and vertical body range.",
		"mass_delta": 0.25,
		"ops": [["add", "geo.steer_inertia", 0.015], ["add", "rider.shift_aft", 0.03], ["add", "rider.shift_vert", 0.010]]},
	{"id": &"bars_damper", "slot": &"bars", "name": "Fat bars with steering damper", "price": 280, "tiers": T_ALL,
		"desc": "A steering damper calms headshake at speed and on landings. Heavier steering at walking pace.",
		"mass_delta": 0.45,
		"ops": [["add", "geo.steer_inertia", 0.010], ["add", "geo.steer_damping", 1.0]]},
	{"id": &"pegs_wide", "slot": &"pegs", "name": "Wide platform pegs", "price": 90, "tiers": T_ALL,
		"desc": "A bigger platform to push against: more crouch range, quicker weight shifts.",
		"mass_delta": 0.20,
		"ops": [["add", "rider.shift_vert", 0.012], ["add", "rider.shift_lat", 0.008], ["mul", "rider.agility", 1.05]]},
	{"id": &"pegs_stunt", "slot": &"pegs", "name": "Stunt pegs and axle pegs", "price": 160, "tiers": T_ALL,
		"desc": "Extra pegs on the rear axle and wider mains: more fore-aft body range for wheelies and stoppies.",
		"mass_delta": {"sprung": 0.3, "rear_unsprung": 0.3},
		"flags": {"stunt_pegs": true},
		"ops": [["add", "rider.shift_aft", 0.035], ["add", "rider.shift_fore", 0.015]]},
	{"id": &"pegs_rearset", "slot": &"pegs", "name": "Rear-set race pegs", "price": 140, "tiers": T_MOTO,
		"desc": "Feet back and up for tarmac: more forward body range, less rearward.",
		"mass_delta": 0.10,
		"ops": [["add", "rider.shift_fore", 0.025], ["add", "rider.shift_aft", -0.02], ["mul", "rider.agility", 1.04]]},
	# "level": rider level needed to buy (default: the gate of the lowest tier
	# the part fits, StuntTuning.tier_gates).
	{"id": &"pegs_waxed", "slot": &"pegs", "name": "Waxed stunt pegs", "price": 420, "tiers": T_ALL, "level": 15,
		"desc": "Hardened, waxed grind pegs front and rear: made to slide on rails and ledges.",
		"mass_delta": {"sprung": 0.4, "rear_unsprung": 0.4},
		"flags": {"stunt_pegs": true, "waxed_pegs": true},
		"ops": [["add", "rider.shift_aft", 0.035], ["add", "rider.shift_fore", 0.015]]},
	{"id": &"scrape_bar_ti", "slot": &"scrape_bar", "name": "Titanium scrape bar", "price": 650, "tiers": T_ALL, "level": 15,
		"desc": "A titanium skid bar under the tail for 12 o'clock wheelies: showers of white sparks on tarmac.",
		"mass_delta": 0.35,
		"flags": {"scrape_bar": true},
		"ops": []},

	# ===================================================== WRAPS ============
	# Cosmetic only: no ops, no mass. `pattern` is an id for the art pipeline.
	{"id": &"wrap_harbour_blue", "slot": &"wrap", "name": "Harbour Blue", "price": 60, "tiers": T_ALL,
		"desc": "Solid deep blue.", "cosmetic": {"frame": "#14508c", "accent": "#e8e8e8", "pattern": "solid"}},
	{"id": &"wrap_redback", "slot": &"wrap", "name": "Redback", "price": 90, "tiers": T_ALL,
		"desc": "Gloss black with a red stripe.", "cosmetic": {"frame": "#15151a", "accent": "#d01420", "pattern": "stripe"}},
	{"id": &"wrap_wattle", "slot": &"wrap", "name": "Wattle", "price": 90, "tiers": T_ALL,
		"desc": "Green and gold.", "cosmetic": {"frame": "#f0b90c", "accent": "#0d5e33", "pattern": "two_tone"}},
	{"id": &"wrap_galah", "slot": &"wrap", "name": "Galah", "price": 150, "tiers": T_ALL,
		"desc": "Loud pink over grey.", "cosmetic": {"frame": "#e8528f", "accent": "#8b9198", "pattern": "two_tone"}},
	{"id": &"wrap_outback_camo", "slot": &"wrap", "name": "Outback Camo", "price": 240, "tiers": T_ALL,
		"desc": "Red-dirt camouflage.", "cosmetic": {"frame": "#a4532b", "accent": "#3f2a1c", "pattern": "camo"}},
	{"id": &"wrap_southern_cross", "slot": &"wrap", "name": "Midnight Chrome", "price": 400, "tiers": T_ALL,
		"desc": "Mirror-dark chrome with a star-field graphic.", "cosmetic": {"frame": "#3d4654", "accent": "#b9c4d6", "pattern": "stars"}},
	# Flagship-only liveries (tier 4 = rider level 25).
	{"id": &"wrap_works_stripe", "slot": &"wrap", "name": "Works Stripe", "price": 900, "tiers": [4],
		"desc": "Factory race team white with a tiger stripe.", "cosmetic": {"frame": "#f2f2ee", "accent": "#e2671c", "pattern": "stripe"}},
	{"id": &"wrap_circuit_club", "slot": &"wrap", "name": "Circuit Club", "price": 1200, "tiers": [4],
		"desc": "Members-only circuit livery: deep green with gold numbers.", "cosmetic": {"frame": "#0f3d2e", "accent": "#d4a938", "pattern": "two_tone"}},
]


## Rail-friction multiplier of a build's capability flags (Garage.get_flags()).
static func grind_friction_multiplier(flags: Dictionary) -> float:
	return WAXED_PEG_GRIND_FRICTION if bool(flags.get(&"waxed_pegs", false)) else 1.0


## geo.scrape_bar of a build's capability flags.
static func scrape_bar_value(flags: Dictionary) -> float:
	return SCRAPE_BAR_SPEC_VALUE if bool(flags.get(&"scrape_bar", false)) else 0.0

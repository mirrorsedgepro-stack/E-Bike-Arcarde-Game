class_name GarageStats
extends RefCounted
## Display-ready performance numbers derived from a spec dictionary.
##
## These are ESTIMATES for the shop UI: a steady-state mirror of
## native/core/src/powertrain.cpp (Full power map, full pack, cold motor) on
## flat dry asphalt. The physics core stays authoritative; the ride test
## (tests/garage_ride_test.gd) checks that the direction of every upgrade the
## stats promise is what the core delivers.

const G := 9.81
const AIR_DENSITY := 1.20
const CRR_ASPHALT := 0.012
const MU_ASPHALT := 1.10
const FULL_PACK_FACTOR := 1.14       # open-circuit V / nominal at 100 % SoC
const SWEEP_STEP := 0.25             # m/s
const SWEEP_MAX := 90.0              # m/s
const RANGE_CRUISE_FRACTION := 0.6   # range is quoted cruising at 60 % of top speed
const ROAD_SURFACES: PackedInt32Array = [0, 1]            # dry, wet asphalt
const ROAD_WEIGHTS: PackedFloat32Array = [0.7, 0.3]       # mostly dry
const DIRT_SURFACES: PackedInt32Array = [4, 5, 6, 7, 8]   # hardpack .. grass

## Rows the UI shows, in order. `max` scales the bar; `better` is +1 when a
## higher number is an improvement, -1 when lower is, 0 when it is neutral.
const DISPLAY: Array[Dictionary] = [
	{"key": "peak_power_kw", "label": "Peak power", "unit": "kW", "max": 80.0, "decimals": 1, "better": 1},
	{"key": "top_speed_kmh", "label": "Top speed", "unit": "km/h", "max": 160.0, "decimals": 0, "better": 1},
	{"key": "wheel_torque_nm", "label": "Wheel torque", "unit": "N m", "max": 1100.0, "decimals": 0, "better": 1},
	{"key": "zero_to_40_s", "label": "0-40 km/h", "unit": "s", "max": 25.0, "decimals": 1, "better": -1},
	{"key": "bike_mass_kg", "label": "Weight", "unit": "kg", "max": 150.0, "decimals": 1, "better": -1},
	{"key": "power_to_weight", "label": "Power / weight", "unit": "W/kg", "max": 320.0, "decimals": 0, "better": 1},
	{"key": "battery_wh", "label": "Battery", "unit": "Wh", "max": 8000.0, "decimals": 0, "better": 1},
	{"key": "range_km", "label": "Range", "unit": "km", "max": 160.0, "decimals": 0, "better": 1},
	{"key": "braking_score", "label": "Braking", "unit": "", "max": 100.0, "decimals": 0, "better": 1},
	{"key": "travel_front_mm", "label": "Fork travel", "unit": "mm", "max": 340.0, "decimals": 0, "better": 1},
	{"key": "travel_rear_mm", "label": "Rear travel", "unit": "mm", "max": 340.0, "decimals": 0, "better": 1},
	{"key": "grip_road", "label": "Road grip", "unit": "", "max": 125.0, "decimals": 0, "better": 1},
	{"key": "grip_dirt", "label": "Dirt grip", "unit": "", "max": 125.0, "decimals": 0, "better": 1},
	{"key": "motor_heat_score", "label": "Motor cooling", "unit": "", "max": 100.0, "decimals": 0, "better": 1},
]


## Steady-state drive at road speed v: {torque (N m at the wheel), power_w
## (electrical), i_phase, v_batt}. Mirrors powertrain_eval + the voltage sag
## of powertrain_integrate, solved to its fixed point.
static func drive_at(power: Dictionary, wheel_radius: float, v: float) -> Dictionary:
	var kv := maxf(float(power.motor_kv), 0.001)
	var kt := 60.0 / (TAU * kv)
	var g: float = power.gear_ratio
	var r := maxf(float(power.motor_resistance) + float(power.ctrl_resistance), 1e-4)
	var voc: float = float(power.pack_voltage_nominal) * FULL_PACK_FACTOR
	var e := kt * (v / wheel_radius) * g
	var volts := voc
	var i := 0.0
	var p := 0.0
	for _iter in 12:
		var i_cmd: float = power.phase_amps_max
		var i_head := (volts - e) / r
		var p_max := volts * float(power.battery_amps_max)
		var i_pow := (-e + sqrt(e * e + 4.0 * r * p_max)) / (2.0 * r)
		i = maxf(minf(i_cmd, minf(i_pow, i_head)), 0.0)
		p = e * i + i * i * r
		var target := maxf(voc - p / maxf(volts, 1.0) * float(power.pack_resistance), 0.5 * voc)
		volts = lerpf(volts, target, 0.6)
	return {
		"torque": kt * i * g * float(power.efficiency),
		"power_w": p,
		"i_phase": i,
		"v_batt": volts,
	}


static func compute(spec: Dictionary) -> Dictionary:
	if spec.is_empty():
		return {}
	var power: Dictionary = spec.power
	var geo: Dictionary = spec.geo
	var fw: Dictionary = spec.front_wheel
	var rw: Dictionary = spec.rear_wheel
	var radius: float = rw.radius
	var bike_mass: float = spec.bike_mass
	var mass: float = bike_mass + float(spec.rider.mass)
	var wheelbase: float = geo.wheelbase
	var bias: float = geo.com_rear_bias
	var com_h: float = maxf(float(geo.com_height), 0.1)

	var grip_f: Array = PartData.TIRE_GRIP[clampi(int(fw.tire), 0, 2)]
	var grip_r: Array = PartData.TIRE_GRIP[clampi(int(rw.tire), 0, 2)]

	# ---- speed sweep: tractive force vs resistance -------------------------
	var peak_elec := 0.0
	var peak_wheel := 0.0
	var peak_torque := 0.0
	var top_speed := 0.0
	var t_to_40 := -1.0
	var t := 0.0
	var topped := false
	# Launch is limited by rear grip and by the wheelie (CoM over the contact).
	var a_wheelie := G * wheelbase * (1.0 - bias) / com_h
	var a_grip := MU_ASPHALT * float(grip_r[0]) * G
	var a_cap := minf(a_wheelie, a_grip)
	var v := 0.0
	while v <= SWEEP_MAX:
		var d := drive_at(power, radius, v)
		var torque: float = d.torque
		peak_torque = maxf(peak_torque, torque)
		peak_elec = maxf(peak_elec, float(d.power_w))
		peak_wheel = maxf(peak_wheel, torque * v / radius)
		var resist := 0.5 * AIR_DENSITY * float(geo.drag_area) * v * v + CRR_ASPHALT * mass * G
		var thrust := torque / radius
		if not topped:
			if thrust > resist:
				top_speed = v
				var a := minf((thrust - resist) / mass, a_cap)
				if t_to_40 < 0.0 and a > 1e-4:
					t += SWEEP_STEP / a
					if v + SWEEP_STEP >= 40.0 / 3.6:
						t_to_40 = t
			else:
				topped = true
		v += SWEEP_STEP

	# ---- battery -----------------------------------------------------------
	var wh: float = float(power.pack_voltage_nominal) * float(power.pack_capacity_ah)
	var cruise := top_speed * RANGE_CRUISE_FRACTION
	var range_km := 0.0
	if cruise > 0.5:
		var f_c := 0.5 * AIR_DENSITY * float(geo.drag_area) * cruise * cruise + CRR_ASPHALT * mass * G
		var p_c := f_c * cruise / (float(power.efficiency) * 0.88)   # motor + controller losses
		range_km = wh / p_c * cruise * 3.6

	# ---- brakes ------------------------------------------------------------
	var brake_force: float = float(fw.brake_torque_max) / float(fw.radius) + float(rw.brake_torque_max) / float(rw.radius)
	var brake_torque_g := brake_force / (mass * G)          # what the hardware can do
	var grip_g := MU_ASPHALT * (0.7 * float(grip_f[0]) + 0.3 * float(grip_r[0]))
	var stoppie_g := wheelbase * bias / com_h               # rear wheel lifts beyond this
	var brake_decel_g := minf(brake_torque_g, minf(grip_g, stoppie_g))
	var braking_score := 100.0 * (0.7 * minf(brake_decel_g, 1.1) / 1.1 + 0.3 * minf(brake_torque_g, 2.4) / 2.4)

	# ---- grip profile ------------------------------------------------------
	var road := 0.0
	for i in ROAD_SURFACES.size():
		var s := ROAD_SURFACES[i]
		road += ROAD_WEIGHTS[i] * 0.5 * (float(grip_f[s]) + float(grip_r[s]))
	var dirt := 0.0
	for s in DIRT_SURFACES:
		dirt += 0.5 * (float(grip_f[s]) + float(grip_r[s]))

	# ---- motor heat: share of peak phase current it can hold forever --------
	# continuous I^2 R = cooling * (derate_start - ambient 25)
	var i_cont := sqrt(maxf(float(power.motor_cooling) * (float(power.motor_temp_derate_start) - 25.0), 0.0)
			/ maxf(float(power.motor_resistance), 1e-4))
	var heat_score := 100.0 * clampf(i_cont / maxf(float(power.phase_amps_max), 1.0), 0.0, 1.0)

	return {
		"peak_power_kw": peak_elec / 1000.0,
		"wheel_power_kw": peak_wheel / 1000.0,
		"top_speed_kmh": top_speed * 3.6,
		"wheel_torque_nm": peak_torque,
		"zero_to_40_s": t_to_40,                 # -1 = never gets there
		"bike_mass_kg": bike_mass,
		"total_mass_kg": mass,
		"power_to_weight": peak_elec / mass,     # W per kg, rider included
		"battery_wh": wh,
		"range_km": range_km,
		"brake_torque_g": brake_torque_g,
		"brake_decel_g": brake_decel_g,
		"braking_score": braking_score,
		"travel_front_mm": float(spec.front_susp.travel) * 1000.0,
		"travel_rear_mm": float(spec.rear_susp.travel) * 1000.0,
		"grip_road": 100.0 * road,
		"grip_dirt": 100.0 * dirt / DIRT_SURFACES.size(),
		"motor_heat_score": heat_score,
		"pack_voltage": float(power.pack_voltage_nominal),
		"drive": int(power.drive),
		"gear_ratio": float(power.gear_ratio),
		"tire_front": int(fw.tire),
		"tire_rear": int(rw.tire),
	}


## after - before for every numeric key both have.
static func delta(before: Dictionary, after: Dictionary) -> Dictionary:
	var out := {}
	for key: String in after:
		if before.has(key) and (after[key] is float or after[key] is int):
			out[key] = float(after[key]) - float(before[key])
	return out


static func format_value(row: Dictionary, value: float) -> String:
	if row.key == "zero_to_40_s" and value < 0.0:
		return "-"
	var text := String.num(value, int(row.decimals))
	if int(row.decimals) > 0 and not text.contains("."):
		text += ".0"
	return text if row.unit == "" else "%s %s" % [text, row.unit]


## 12345 -> "12,345".
static func money(amount: int) -> String:
	var digits := str(absi(amount))
	var out := ""
	while digits.length() > 3:
		out = "," + digits.right(3) + out
		digits = digits.left(digits.length() - 3)
	return ("-" if amount < 0 else "") + digits + out

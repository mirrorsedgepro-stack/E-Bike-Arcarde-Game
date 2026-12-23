class_name TrafficTuning
extends RefCounted
## Tuning knobs of the ambient traffic (one instance per TrafficShared).
## See docs/TRAFFIC.md for the table.

# --- population ----------------------------------------------------------------
var density := 1.0              ## global multiplier on the share of active slots
var night_density := 0.3        ## share of slots active at 03:00 (relative to rush hour)
var midday_density := 0.75
var weight_arterial := 3.0      ## spawn / turn attractiveness per road class
var weight_street := 1.0
var weight_laneway := 0.08
var tether_m := 650.0           ## beyond this distance from the home chunk centre cars steer back
var goal_route_chance := 0.15   ## share of route choices that pick an A* destination

# --- longitudinal (IDM) --------------------------------------------------------
var min_gap := 2.0              ## standstill gap, m
var stop_line_gap := 0.7        ## standstill distance to a stop line
var stop_line_stagger := 2.0    ## extra for the lane next to the centre line (bus sweep)
var lateral_accel := 2.2        ## comfortable cornering, m/s^2
var emergency_decel := 8.5      ## hard limit, m/s^2
var comfort_stop_decel := 3.0   ## amber dilemma: stop if this is enough

# --- junctions -----------------------------------------------------------------
var gap_time := 1.5             ## extra seconds a give-way car wants over the crossing time
var yield_reserve_dist := 14.0  ## give-way cars decide this close to the line
var claim_after_s := 25.0       ## a car refused this long at the line claims the junction
var roundabout_claim_after_s := 50.0  ## same at a roundabout entry (starved arm under saturation)
var stuck_respawn_s := 180.0    ## safety valve: a car standing this long is re-placed (0 = off)

# --- lane changes --------------------------------------------------------------
var lane_change_cooldown := 5.0
var lane_change_gain := 0.35    ## m/s^2 advantage needed for a discretionary change
var lane_change_safe_decel := 3.0
var lateral_speed := 1.2        ## m/s sideways during a lane change

# --- perception ----------------------------------------------------------------
var obstacle_range := 24.0      ## + speed * obstacle_time
var obstacle_time := 3.5
var siren_range := 75.0
var siren_hold_s := 2.0
var yield_offset := 0.7         ## pull-over distance inside the lane
var horn_ttc := 1.4             ## honk when a player cuts in with less time to collision

# --- LOD (distance to the nearest player, m -> tick period) ---------------------
var lod1_dist := 130.0
var lod2_dist := 380.0
var lod1_period := 4
var lod2_period := 8


## Share of slots that should be driving at `hour` (0..24): two rush-hour
## peaks, quiet nights.
func density_at(hour: float) -> float:
	var h := fposmod(hour, 24.0)
	var am := exp(-pow((h - 8.0) / 1.8, 2.0))
	var pm := exp(-pow((h - 17.5) / 2.2, 2.0))
	var day := clampf(1.0 - absf(h - 13.0) / 9.0, 0.0, 1.0)
	var d := night_density + (midday_density - night_density) * day
	d = maxf(d, maxf(am, pm))
	return clampf(d * density, 0.0, 1.0)

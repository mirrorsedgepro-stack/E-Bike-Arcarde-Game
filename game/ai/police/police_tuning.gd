class_name PoliceTuning
extends RefCounted
## Every tuning number of the heat system and the police agents in one place.
## One instance is shared by HeatSystem, PoliceDirector, the coordinators and
## all units. Arrays indexed "by heat" have six entries (index 0 = no heat).
## See docs/POLICE.md for the meaning and the balance data behind the defaults.

# --- global ------------------------------------------------------------------
## > 1 = harder: more units, faster dispatch, longer search. 1 = as documented.
var difficulty := 1.0
## Hard cap on live police agents (ambient + pursuit + roadblock cars).
var max_units := 24
## Ambient patrol cars kept around each player at heat 0 (witnesses).
var ambient_per_player := 2
var ambient_min_dist_m := 160.0
var ambient_max_dist_m := 420.0
var ambient_despawn_dist_m := 650.0

# --- sensing -----------------------------------------------------------------
var los_hz := 5.0                       ## per (unit, player) pair
var los_budget_per_s := 40.0       ## line-of-sight tests per second (the sensing period stretches to keep it)
var witness_range_m := 90.0             ## offence witnessing, daylight
var witness_range_night_m := 60.0       ## 20:00 - 05:30
var pursuit_sight_range_m := 150.0      ## a unit keeping sight of a wanted rider
var heli_sight_range_m := 320.0         ## horizontal
var heli_cover_lose_s := 6.0            ## target under cover this long -> heli loses track
var eye_height_m := 1.3
var roadside_reach_m := 7.0             ## rider this close to a car lane is reachable by cars

# --- offences ----------------------------------------------------------------
## kind -> [severity, min_level, repeat cooldown s]
var offences := {
	&"speeding": [1.0, 1, 6.0],
	&"speeding_major": [2.0, 2, 6.0],
	&"stunt": [1.0, 1, 5.0],
	&"unregistered": [1.0, 1, 20.0],
	&"footpath": [0.75, 1, 8.0],
	&"red_light": [1.0, 1, 3.0],
	&"near_miss": [1.0, 1, 4.0],
	&"collision_prop": [1.5, 2, 2.0],
	&"collision_traffic": [2.5, 3, 2.0],
	&"collision_pedestrian": [3.0, 3, 2.0],
	&"collision_police": [3.0, 3, 2.0],
	&"evading": [0.0, 0, 0.0],          ## time based, see escalate_after_s
	&"boxin_escaped": [2.0, 4, 10.0],
	&"public_report": [1.0, 1, 30.0],
}
## Speed over the lane limit (m/s) that counts as speeding, by current heat.
var speeding_margin := PackedFloat32Array([4.0, 2.5, 2.5, 2.0, 2.0, 2.0])
var speeding_major_margin := 12.0
var speeding_min_speed := 9.0           ## never an offence below this (m/s)
var stunt_min_speed := 3.0
## Tier >= this is an unregistered high-power bike (or player_state.unregistered).
var unregistered_tier := 3
## Unwitnessed crash is phoned in by the public with this probability when the
## impact speed is at least public_report_min_impact (m/s).
var public_report_chance := 0.15
var public_report_min_impact := 8.0

# --- escalation --------------------------------------------------------------
## Accumulated severity needed for each heat level.
var severity_threshold := PackedFloat32Array([0.0, 0.75, 3.0, 6.0, 10.0, 15.0])
## Seconds of active pursuit (seen, not stopped) at a level before the next.
var escalate_after_s := PackedFloat32Array([0.0, 20.0, 60.0, 90.0, 120.0, 1e9])

# --- line of sight, search, cooldown ------------------------------------------
var lose_s := PackedFloat32Array([0.0, 3.0, 4.0, 5.0, 6.0, 6.0])        ## unseen -> SEARCH
var search_s := PackedFloat32Array([0.0, 8.0, 12.0, 16.0, 22.0, 28.0])  ## SEARCH -> COOLDOWN
var cooldown_s := PackedFloat32Array([0.0, 6.0, 8.0, 10.0, 12.0, 14.0]) ## COOLDOWN -> escaped
## Evade timers run this much faster while the unseen rider is on a lane cars
## cannot use (laneway, steps, trail, footpath away from a road).
var cover_evade_mult := 1.5
var safehouse_min_unseen_s := 1.0
## Re-acquired during COOLDOWN: pursuit resumes this many levels lower (min 1).
var cooldown_reacquire_drop := 1

# --- busted --------------------------------------------------------------------
var bust_speed := 1.4                   ## m/s (5 km/h)
var bust_range_m := 6.0
var bust_time_s := 2.0
var box_speed := 3.0                    ## boxed in: below this with >= 2 units close
var box_range_m := 8.0
var box_time_s := 3.0
var crash_bust_range_m := 10.0

# --- rewards -----------------------------------------------------------------
var escape_base := PackedInt32Array([0, 150, 400, 900, 1800, 3500])
var escape_duration_ref_s := 120.0      ## bonus x (1 + min(duration, cap) / ref)
var escape_duration_cap_s := 300.0
var escape_multiplier := PackedFloat32Array([1.0, 1.25, 1.5, 2.0, 3.0, 4.0])  ## StuntScorer.bank_now()
var fine := PackedInt32Array([0, 100, 250, 600, 1200, 2500])

# --- dispatch (units per group, by heat) -----------------------------------------
var units_patrol := PackedInt32Array([0, 1, 2, 2, 1, 1])
var units_hwp := PackedInt32Array([0, 0, 0, 2, 2, 3])
var units_bike := PackedInt32Array([0, 0, 0, 0, 2, 3])
var units_heli := PackedInt32Array([0, 0, 0, 0, 1, 1])
var roadblocks := PackedInt32Array([0, 0, 0, 1, 1, 2])
var dispatch_interval_s := 2.0          ## between two dispatches of one group
var spawn_min_dist_m := 180.0           ## from every player
var spawn_max_dist_m := 420.0
var heli_spawn_dist_m := 900.0
var release_despawn_dist_m := 300.0     ## released unit leaves when this far and unseen
var release_timeout_s := 60.0

# --- driving -----------------------------------------------------------------
## kind -> [max_speed m/s, accel, brake, lateral accel, length, width]
var specs := {
	PoliceUnit.Kind.PATROL: [47.0, 4.0, 8.0, 6.5, 4.8, 1.85],
	PoliceUnit.Kind.HWP: [62.0, 6.0, 9.5, 8.5, 4.9, 1.9],
	PoliceUnit.Kind.BIKE: [30.0, 6.5, 8.0, 9.0, 2.1, 0.8],
	PoliceUnit.Kind.HELI: [60.0, 9.0, 9.0, 9.0, 12.0, 9.0],
	PoliceUnit.Kind.ROADBLOCK: [0.0, 0.0, 0.0, 0.0, 4.8, 1.85],
}
var lookahead_m := 5.0                  ## pure-pursuit carrot distance
var patrol_speed_factor := 0.85         ## of the lane limit, ambient cruising
var corner_radius_m := 9.0              ## junction turn radius for the speed limit
var follow_gap_m := 7.0                 ## behind the rider
var rear_gap_m := 5.5                    ## centre distance a car keeps when stopped behind the rider
var side_gap_m := 2.6                   ## lateral centre offset of the box-in side car
var ahead_gap_m := 9.0                  ## box-in front car leads by this
var uturn_enabled := true               ## chasing units turn round on two-way streets
var uturn_behind_m := 25.0              ## ... when the last sighting is this far behind them
var uturn_speed := 6.0                  ## ... after slowing to this
var uturn_cooldown_s := 8.0
var box_kerb_side := true               ## a third car closes the kerb side of a box-in (may ride the footpath edge on narrow streets)
var box_decel := 2.0                    ## front car slows this gently (m/s^2): no brake checks
var box_max_target_speed := 26.0        ## no box-in attempt above this rider speed
# Slow / stopped rider (a bust in progress): no unit arrives at speed.
## Every ground unit that is not already past a rider obeys
##   v <= rider speed + 2 x max(0, rider speed - stopped_enter_speed) + sqrt(creep^2 + 2 x 0.6 x brake x max(0, d - approach_radius_m))
## (d = centre distance), so next to a stopped rider it crawls and a fast
## rider's escort is not affected. Pursuit units use `approach_creep`; units
## merely driving by (ambient patrols, released cars) use `pass_speed` while
## the rider is clear of their swept path (half width + 2 m).
var approach_radius_m := 7.0
var approach_creep := 2.5               ## m/s (9 km/h) inside the radius
var pass_speed := 6.0
var bike_approach_radius_m := 5.0       ## trail bikes (standoff 3.5 m)
var bike_slot_m := 3.4                  ## trail bikes stop on the diagonals, outside the cars' slots
## Box-in slots around a rider slower than `stopped_enter_speed` (until faster
## than `stopped_exit_speed`): rear (rear_gap_m), front (stop_ahead_gap_m,
## inside box_range_m), then the sides that are on a car lane.
var stopped_enter_speed := 3.0
var stopped_exit_speed := 6.0
var stop_ahead_gap_m := 6.5
var slot_kerb_slack_m := 0.6            ## a side slot may overhang its lane by this much
## Released units (bust, escape) next to a slow rider stay put this long with
## the lights on instead of driving off past them.
var release_hold_s := 4.0
var release_hold_range_m := 14.0
var formation_range_m := 38.0           ## switch from route following to formation driving
var flank_offset_m := 110.0             ## interceptors flank this far to the side (one block)
var replan_s := 1.0
var hold_time_s := 6.0                  ## car waits at a laneway mouth before repositioning
var traffic_avoidance := true

# --- trail bikes ---------------------------------------------------------------
var bike_direct_range_m := 55.0         ## off-graph steering inside this, with sight
var bike_standoff_m := 3.5

# --- helicopter ----------------------------------------------------------------
var heli_altitude_m := PackedFloat32Array([70.0, 70.0, 70.0, 70.0, 60.0, 35.0])
var heli_orbit_radius_m := 45.0
var heli_orbit_speed := 14.0
var heli_fuel_s := 150.0                ## time on station
var heli_rearm_s := 90.0                ## before the group may get another
var heli_spot_range_m := 160.0

# --- roadblocks ------------------------------------------------------------------
var roadblock_min_ahead_m := 300.0
var roadblock_max_ahead_m := 800.0
var roadblock_lead_s := 18.0            ## aim this many seconds ahead of the rider
var roadblock_min_target_speed := 6.0
## Opening left between the two centre cars. Cars (1.8 m) cannot pass; a bike
## (0.8 m) can thread it at low speed: the block is a slow-down, not a wall.
var roadblock_gap_m := 1.6
var roadblock_max_cars := 4
var roadblock_angle_deg := 32.0
var roadblock_bypass_m := 45.0          ## rider this far past the line -> removed
var roadblock_timeout_s := 75.0
var roadblock_cooldown_s := 12.0


func by_heat_i(a: PackedInt32Array, heat: int) -> int:
	return a[clampi(heat, 0, 5)]


func by_heat_f(a: PackedFloat32Array, heat: int) -> float:
	return a[clampi(heat, 0, 5)]


## Units of `kind` a group at `heat` should hold (difficulty scales cars only).
func unit_count(kind: int, heat: int) -> int:
	var n := 0
	match kind:
		PoliceUnit.Kind.PATROL: n = by_heat_i(units_patrol, heat)
		PoliceUnit.Kind.HWP: n = by_heat_i(units_hwp, heat)
		PoliceUnit.Kind.BIKE: n = by_heat_i(units_bike, heat)
		PoliceUnit.Kind.HELI: return by_heat_i(units_heli, heat)
	if n > 0 and difficulty != 1.0:
		n = maxi(1, roundi(n * difficulty))
	return n


func escape_bonus(peak_heat: int, duration_s: float) -> int:
	var base := by_heat_i(escape_base, peak_heat)
	return roundi(base * (1.0 + minf(duration_s, escape_duration_cap_s) / escape_duration_ref_s))


func fine_for(heat: int) -> int:
	return by_heat_i(fine, heat)


func evade_total_s(heat: int) -> float:
	var k := maxf(difficulty, 0.25)
	return by_heat_f(lose_s, heat) + (by_heat_f(search_s, heat) + by_heat_f(cooldown_s, heat)) * k


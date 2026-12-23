class_name PedParams
extends RefCounted
## Tuning of one pedestrian population. All values are plain public vars: copy
## a preset and change what you need. See docs/PEDESTRIANS.md for the table.

# --- locomotion --------------------------------------------------------------
var walk_speed_min := 1.05       ## m/s, preferred speed range (per agent)
var walk_speed_max := 1.65
var speed_wobble := 0.12         ## +- fraction, slow sine per agent
var accel := 2.5                 ## m/s^2
var run_speed := 3.6             ## flee / hurry
var cross_speed_scale := 1.2
var turn_rate := 6.0             ## rad/s
var side_frac_min := 0.25        ## keep-left offset as a fraction of the half width
var side_frac_max := 0.8
var edge_margin := 0.3           ## m kept clear of the footpath edge
var lateral_rate := 0.8          ## m/s

# --- pauses ------------------------------------------------------------------
var pause_every_min := 15.0      ## s of walking between pauses
var pause_every_max := 70.0
var pause_min := 2.0
var pause_max := 9.0
var phone_chance := 0.4          ## pause is "on the phone" instead of window shopping
var sit_chance := 0.0            ## zone wanderers: sit / lie instead of standing
var lie_chance := 0.0

# --- goals -------------------------------------------------------------------
var dest_chance := 0.35          ## chance to pick a destination (A*) instead of wandering
var wander_nodes_min := 3
var wander_nodes_max := 8
var crossing_weight := 0.35      ## reluctance to cross when wandering
var steps_weight := 0.5
var home_margin := 60.0          ## m outside the home chunk still considered "home"
var away_weight := 0.05          ## weight of edges that lead away from home

# --- crossings ---------------------------------------------------------------
var kerb_stop := 0.6             ## m before the node
var cross_check_s := 0.25
var gap_margin_s := 1.5          ## safety on top of the crossing time
var gap_scan_r := 160.0           ## upper bound; the query uses 22 m/s x the gap needed
var gap_min_s := 0.0             ## > 0: accept gaps down to this after gap_assert_s of waiting
var gap_assert_s := 10.0         ##      (zebra priority; needs traffic that yields)
var cross_patience := 45.0       ## s, then turn back

# --- perception --------------------------------------------------------------
var percept_s := 0.3
var scan_r := 12.0               ## agents_near radius (vehicles + pedestrians)
var avoid_r := 2.5
var personal_r := 0.6
var avoid_side := 0.9            ## lateral clearance wanted from another walker

# --- dodge / hit -------------------------------------------------------------
var ttc_threshold := 1.6         ## s
var dodge_miss := 1.0            ## m: threat passes closer than this -> dodge (bikes)
var dodge_miss_vehicle := 1.9
var dodge_clear := 1.6           ## m from the threat path after the sidestep
var dodge_speed := 3.6
var reaction_s := 0.22           ## x1.6 when the threat comes from behind
var min_threat_speed := 1.0
var stumble_s := 0.7
var angry_s := 1.8
var offset_decay := 1.2          ## m/s back to the path
var max_offset := 3.5
var hit_radius := 0.55           ## m, bike centre line to pedestrian centre
var hit_radius_vehicle := 1.2
var knock_speed := 2.0           ## closing speed needed to knock someone over
var knocked_s := 3.0
var getup_s := 1.2

# --- reactions ---------------------------------------------------------------
var react_radius := 28.0         ## m at intensity 1
var react_min := 2.0
var react_max := 5.0
var react_cooldown := 6.0
var film_chance := 0.25
var stunt_watch_r := 18.0        ## wheelie / air seen directly via player_state
var flee_radius := 18.0
var flee_s := 5.0
var siren_radius := 30.0

# --- zone behaviour ----------------------------------------------------------
var zone_speed_scale := 1.0
var wander_radius := 12.0        ## m, length of one stroll inside a zone
var track_players := true        ## spectators turn their heads / bodies after riders
var track_angle := 0.6           ## rad either side of the zone facing


static func street() -> PedParams:
	return PedParams.new()


## Beachgoers: mostly sitting / lying, slow wander inside the polygon.
static func beach() -> PedParams:
	var p := PedParams.new()
	p.walk_speed_min = 0.5
	p.walk_speed_max = 0.9
	p.pause_every_min = 0.0
	p.pause_every_max = 0.0
	p.pause_min = 20.0
	p.pause_max = 90.0
	p.sit_chance = 0.75
	p.lie_chance = 0.6
	p.phone_chance = 0.2
	p.react_radius = 20.0
	return p


## Park: strolling, some sitting on the grass.
static func park() -> PedParams:
	var p := PedParams.new()
	p.walk_speed_min = 0.7
	p.walk_speed_max = 1.2
	p.pause_min = 8.0
	p.pause_max = 40.0
	p.sit_chance = 0.4
	p.lie_chance = 0.2
	return p


## Track-side spectators: stand, face the track, cheer.
static func spectator() -> PedParams:
	var p := PedParams.new()
	p.react_radius = 45.0
	p.react_cooldown = 1.0
	p.film_chance = 0.15
	return p

class_name StuntDetector
extends RefCounted
## Detects and measures stunts from bike telemetry. Pure logic: no nodes, no
## scene access. Feed update() once per physics tick; listen to the signals.
##
## Stunt ids are the constants in StuntTable (wheelie, manual, scrape,
## twelve_oclock, stoppie, nose_wheelie, air, backflip, frontflip, spin,
## spin_360, whip, scrub, burnout, drift, leg_out_drift, grind_5050,
## grind_feeble, rail_transfer, near_miss and the rider trick ids).
##
## Inputs beyond update()'s arguments are plain members the caller refreshes
## before each update(): `rear_brake`, `front_brake` (0..1, < 0 = unknown) and
## `grind` (the grind controller's state, see the `grind` property).
## Thresholds default to the design table; StuntCatalog.configure_detector()
## overwrites them from res://data/stunts/*.tres.
##
## Steady state allocates nothing: all measurements are plain members and a
## detail Dictionary is only built when a stunt ends.

## A stunt passed its minimum time and is now being measured.
signal stunt_started(id: StringName)
## ~10 Hz while a stunt is active: the same two numbers live_value() returns.
signal stunt_progress(id: StringName, primary: float, secondary: float)
## Completed, scoreable stunt. `detail` holds the measurements (see README).
signal stunt_ended(id: StringName, detail: Dictionary)
## A stunt that was active or pending was voided (crash, bail, incomplete trick).
signal stunt_failed(id: StringName, reason: StringName)
## Touchdown verdict after a real flight; quality is a Landing value.
signal landed(quality: int, detail: Dictionary)
signal crashed(reason: int)
## Rider touched down with a trick still extended.
signal bailed(reason: StringName)
## A grind is over (after the transfer window): { spot_id, rail_id, material,
## kind, distance (m), duration, transfers, fifty_fifty_time, feeble_time }.
signal grind_ended(detail: Dictionary)

enum Landing { CLEAN, SKETCHY, CRASH }

const CRASH_TRICK_BAIL := 6
const DIRT_SURFACE_FIRST := 4   # Hardpack, Gravel, Mud, Sand, Grass
const DIRT_SURFACE_LAST := 8

# ------------------------------------------------------------ thresholds ---
var wheelie_min_pitch := deg_to_rad(10.0)   # the front is up: measuring starts
var wheelie_min_speed := 1.0            # m/s
var wheelie_min_time := 0.3             # s before it counts
var wheelie_pay_min_pitch := deg_to_rad(25.0)   # paid ("Standard Wheelie") from here
var wheelie_band_max := deg_to_rad(55.0)        # top of the standard band
var wheelie_pay_min_speed := 10.0 / 3.6         # m/s
var balance_min := deg_to_rad(55.0)     # balance-point band
var balance_max := deg_to_rad(70.0)
var twelve_min := deg_to_rad(72.0)      # 12 o'clock zone (loop-out is at 95)
var twelve_min_time := 0.2              # s of scraping at 12 o'clock before it counts
var twelve_brake_fraction := 0.1        # share of that time with the rear brake feathered
var hard_surface_last := 3              # tail_surface 0..3 = asphalt / paint / tarmac
var manual_throttle := 0.02             # throttle below this = coasting
var manual_fraction := 0.8              # share of the wheelie spent coasting
var scrape_min_speed := 10.0 / 3.6      # m/s
var brake_feather_min := 0.02           # brake input above this = on the lever

var stoppie_min_pitch := deg_to_rad(8.0)
var stoppie_min_speed := 0.5
var stoppie_min_time := 0.3
var stoppie_pay_min_pitch := deg_to_rad(25.0)   # rear lifted this far = paid
var stoppie_brake_decel := 2.0          # m/s^2; above = braking (rolling stoppie)

var air_min_time := 0.25                # s; anything shorter is a flicker / hop
var flip_tolerance := deg_to_rad(30.0)  # a rotation counts from 330 deg
var flip_min_air_angle := deg_to_rad(240.0)     # least rotation in the air for a lip-to-slope flip to count
var flip_landing_tolerance := deg_to_rad(30.0)  # bike pitch vs. terrain slope at touchdown
var spin_tolerance := deg_to_rad(25.0)  # a 180 counts from 155 deg
var spin360_min := deg_to_rad(340.0)    # a 360 counts from here
var spin360_landing_tolerance := deg_to_rad(20.0)   # heading vs. travel vector at touchdown
var whip_min_angle := deg_to_rad(55.0)  # yaw or roll thrown this far
var whip_return_angle := deg_to_rad(15.0)
var scrub_min_roll := deg_to_rad(55.0)
var scrub_return_roll := deg_to_rad(15.0)
var scrub_window := 0.25                # s after leaving the lip to get the bike flat
var scrub_min_speed := 6.0              # m/s at take-off
var scrub_apex_ratio_max := 0.8         # apex / apex predicted from the face's vertical speed
var scrub_min_expected_apex := 0.25     # m; smaller lips are not a scrub
var scrub_exit_ratio_min := 0.85        # horizontal speed at touchdown / at take-off
var scrub_vy_window := 0.3              # s: the face's vertical speed is the highest of the last 1..2 windows

var grind_min_time := 0.25              # s locked before a grind counts
var grind_flat_roll_error := 15.0       # deg off balance up to which 50-50 time pays
var grind_feeble_roll_error := 20.0     # ... and feeble / smith time (needs active balancing)
var transfer_gap := 0.6                 # s off the rail that still continues the grind
var transfer_confirm := 0.15            # s locked after the kink / gap before it pays

var trick_min_extension := 0.6          # pose must get this far to count
var trick_bail_extension := 0.25        # still this far out at touchdown = bail
var late_feet_margin := 0.12            # s; limbs back later than this before touchdown = sketchy
var stomp_tolerance := deg_to_rad(8.0)  # pitch vs. terrain slope for a STOMPED landing

var burnout_min_slip := 0.5
var burnout_max_speed := 3.5
var burnout_min_time := 0.5
var drift_min_angle := deg_to_rad(12.0)
var drift_pay_min_angle := deg_to_rad(18.0)     # leg-out flat-track drift: slip angle on loose ground
var drift_pay_max_angle := deg_to_rad(55.0)     # ...and no more than this: past it the bike is going round, not drifting
var drift_spin_angle := deg_to_rad(72.0)        # slip angle that makes the slide a spin-out: nothing of it pays
var drift_min_speed := 4.0
var drift_min_time := 0.5
var leg_out_min := 0.5

var gap_grace := 0.15                   # s a stunt survives its condition dropping out
var landing_window := 0.4               # s after touchdown that decide the verdict
var landing_max_wheel_gap := 0.3        # s between the two wheels touching
var landing_max_drift := deg_to_rad(12.0)
var landing_max_roll := deg_to_rad(20.0)
var landing_impact_base := 3.0          # m/s always forgiven (larger of the two wheels)
var landing_impact_per_s := 4.5         # + this per second of air time
var near_miss_min_speed := 40.0 / 3.6
var near_miss_max_distance := 1.2
var teleport_distance := 5.0            # m in one tick = reset, not a stunt
var progress_interval := 0.1

# ---------------------------------------------------------------- inputs ---
## True while what the bike does must not count (it was just put somewhere,
## it is frozen, it has not touched the ground since): every stunt in progress
## is dropped without an event and none starts. Crashes are still reported.
var suspended := false
## Rider brake inputs 0..1 (< 0 = unknown: the brake conditions are waived).
var rear_brake := -1.0
var front_brake := -1.0
## Grind state, refreshed by the caller every tick: what the bike's grind
## controller returns from get_grind_state() (game/grind). Empty or
## `grinding` false / missing = not grinding. Keys read here:
##   grinding: bool          pegs / bash guard are on a rail this tick
##   rail_id: StringName     changes on a rail-to-rail transfer
##   spot_id: StringName     named spot ("" if none) - passed through
##   material, kind: StringName   passed through to the event detail
##   stance: StringName      &"fifty_fifty" | &"feeble" | &"smith"
##   speed: float            m/s along the rail
##   distance_m: float       length of this grind so far (controller's count)
##   roll_error_deg: float   deviation from the balanced attitude
##   segments_crossed: int   slope changes / kinks passed in this grind
##   transferred: bool       arrived from another rail without touching ground
var grind: Dictionary = {}

# ------------------------------------------------------------ live state ---
var time := 0.0

var wheelie_active := false
var wheelie_time := 0.0
var wheelie_distance := 0.0
var wheelie_angle := 0.0                # rad, current
var wheelie_max_angle := 0.0
var wheelie_balance_time := 0.0
var wheelie_twelve_time := 0.0
var wheelie_paid_time := 0.0            # s inside the paid band (not counting 12 o'clock scraping)
var wheelie_band_time := 0.0            # s between wheelie_pay_min_pitch and wheelie_band_max
var twelve_active := false              # scraping at 12 o'clock right now
var twelve_scrape_time := 0.0
var twelve_distance := 0.0
var scrape_active := false              # tail on the ground right now
var scrape_distance := 0.0
var scrape_time := 0.0

var stoppie_active := false
var stoppie_time := 0.0
var stoppie_distance := 0.0
var stoppie_max_angle := 0.0
var stoppie_paid_time := 0.0

var air_active := false
var air_time := 0.0
var air_height := 0.0                   # m above the take-off point (max so far)
var air_distance := 0.0
var flip_angle := 0.0                   # rad, + = backflip
var spin_angle := 0.0                   # rad, + = clockwise seen from above
var whip_angle := 0.0                   # rad, current yaw offset to the flight path
var whip_max_angle := 0.0
## Measurements of the last finished flight (see _touchdown).
var last_air := {}
var air_roll := 0.0                     # rad, current |roll|
var air_roll_max := 0.0
var air_expected_apex := 0.0            # m, from the vertical speed the lip gave

var grind_active := false
var grind_time := 0.0                   # s locked in this grind (all rails of the chain)
var grind_distance := 0.0
var grind_flat_time := 0.0              # s as a 50-50
var grind_feeble_time := 0.0            # s as a feeble / smith
var grind_transfers := 0

var trick_id: StringName = &""
var trick_hold := 0.0
var trick_extension := 0.0

var burnout_active := false
var burnout_time := 0.0
var drift_active := false
var drift_time := 0.0
var drift_distance := 0.0
var drift_max_angle := 0.0
var drift_paid_time := 0.0              # s of leg-out slide past drift_pay_min_angle on loose ground

var landing_pending := false

# -------------------------------------------------------------- internals ---
var _has_prev := false
var _prev_pos := Vector3.ZERO
var _prev_basis := Basis.IDENTITY
var _prev_fwd_speed := 0.0
var _was_crashed := false
var _prev_crash_count := -1
var _prev_bottom_count := -1
var _progress_t := 0.0

var _wh_candidate := false
var _wh_gap := 0.0
var _wh_angle_sum := 0.0
var _wh_zero_throttle_t := 0.0
var _wh_throttle_known := false
var _wh_zero_paid_t := 0.0
var _scr_started := false
var _tw_started := false
var _tw_brake_t := 0.0
var _tw_brake_known := false

var _st_candidate := false
var _st_gap := 0.0
var _st_brake_t := 0.0
var _vy_recent := 0.0
var _vy_bucket_new := 0.0
var _vy_bucket_old := 0.0
var _vy_bucket_t := 0.0

var _air_candidate := false
var _air_takeoff_pos := Vector3.ZERO
var _air_takeoff_speed := 0.0
var _air_early_roll := 0.0
var _dr_spun := false
var _air_whip0 := -1.0
var _air_roll0 := 0.0
var _air_pitch0 := 0.0
var _air_vy_ref := 0.0
var _air_tricks: Array[StringName] = []

var _trick_in_wheelie := false
var _trick_ext_now := 0.0
var _trick_end_time := -10.0
var _feet_on_pegs := 2

var _gr_candidate := false
var _gr_locked := false
var _gr_gap := 0.0
var _gr_rail: StringName = &""
var _gr_segments := 0
var _gr_spot: StringName = &""
var _gr_material: StringName = &""
var _gr_kind: StringName = &""
var _gr_stance: StringName = &""
var _gr_reported := 0.0                 # controller's distance_m, summed over the rails of the chain
var _gr_reported_rail := 0.0
var _gr_pending_kind: StringName = &""
var _gr_pending_t := 0.0
var _gr_started_id: StringName = &""

var _bo_candidate := false
var _bo_gap := 0.0
var _dr_candidate := false
var _dr_gap := 0.0
var _dr_angle_sum := 0.0
var _dr_leg_t := 0.0
var _dr_dirt_t := 0.0

var _land_t := 0.0
var _land_air_time := 0.0
var _land_gap := -1.0
var _land_impact := 0.0
var _land_drift := 0.0
var _land_roll := 0.0
var _land_bottomed := false
var _land_slope_err := 0.0
var _land_late_feet := false


## Feed one physics tick.
##  tel      : EBikeBody3D.get_telemetry()
##  basis    : bike world basis (orthonormal; right +X, up +Y, forward -Z)
##  position : bike world position, velocity: world linear velocity
##  trick    : rider get_trick_state() Dictionary, or {} without a rider
##  throttle : 0..1 rider throttle, or < 0 when unknown (no manual detection)
func update(tel: Dictionary, basis: Basis, position: Vector3, velocity: Vector3,
		trick: Dictionary, dt: float, throttle: float = -1.0) -> void:
	if dt <= 0.0:
		return
	time += dt
	if _has_prev and position.distance_squared_to(_prev_pos) > teleport_distance * teleport_distance:
		reset()   # teleport / respawn: drop everything silently

	var front: bool = tel.get("front_grounded", true)
	var rear: bool = tel.get("rear_grounded", true)
	var grinding: bool = not grind.is_empty() and grind.get("grinding", false)
	var airborne := not front and not rear and not grinding
	var pitch: float = tel.get("pitch_angle", 0.0)
	var fwd_speed: float = tel.get("forward_speed", 0.0)
	var speed: float = tel.get("speed", absf(fwd_speed))

	# ---- crash (level or counter, whichever the binding provides) ----
	var is_crashed: bool = tel.get("crashed", false)
	var crash_count: int = tel.get("crash_count", -1)
	var crash_edge := is_crashed and not _was_crashed
	if crash_count >= 0 and _prev_crash_count >= 0 and crash_count > _prev_crash_count:
		crash_edge = true
	_prev_crash_count = crash_count
	_was_crashed = is_crashed
	if crash_edge:
		_on_crash(int(tel.get("crash_reason", 0)))
	if is_crashed or crash_edge:
		_store_prev(basis, position, fwd_speed, tel)
		return

	if suspended:
		reset()
		return

	var bottomed: bool = tel.get("front_bottomed", false) or tel.get("rear_bottomed", false)
	var bottom_count: int = tel.get("bottom_out_count", -1)
	if bottom_count >= 0 and _prev_bottom_count >= 0 and bottom_count > _prev_bottom_count:
		bottomed = true

	_update_trick(trick, airborne, dt)
	_update_air(tel, basis, position, velocity, front, rear, airborne, pitch, dt)
	if grinding or _gr_candidate:
		_update_grind(grinding, dt)
	if landing_pending:
		_update_landing(tel, front, rear, pitch, speed, bottomed, dt)
	_update_wheelie(tel, front, rear, pitch, fwd_speed, throttle, dt)
	_update_stoppie(tel, front, rear, pitch, fwd_speed, dt)
	_update_slides(tel, trick, front, rear, speed, dt)

	_progress_t += dt
	if _progress_t >= progress_interval:
		_progress_t = 0.0
		_emit_progress()
	_store_prev(basis, position, fwd_speed, tel)


## Traffic system hook: the player passed a vehicle at `speed` m/s with
## `distance` m of clearance. Returns true if it counted.
func report_near_miss(speed: float, distance: float) -> bool:
	if speed < near_miss_min_speed or distance > near_miss_max_distance or distance < 0.0 or _was_crashed:
		return false
	stunt_ended.emit(StuntTable.NEAR_MISS, {
		"speed": speed, "distance": distance,
		"closeness": 1.0 - distance / near_miss_max_distance,
	})
	return true


## Drops every stunt in progress without events (teleport, respawn, pause).
func reset() -> void:
	wheelie_active = false
	_wh_candidate = false
	scrape_active = false
	_scr_started = false
	stoppie_active = false
	_st_candidate = false
	air_active = false
	_air_candidate = false
	trick_id = &""
	burnout_active = false
	_bo_candidate = false
	drift_active = false
	_dr_candidate = false
	landing_pending = false
	twelve_active = false
	_tw_started = false
	grind_active = false
	_gr_candidate = false
	_gr_locked = false
	_gr_pending_kind = &""
	_vy_recent = 0.0
	_has_prev = false


## A soft catch (foam pit): the flight ends here without touching down. The
## air, the flips and the spins it had are reported like a landing would (no
## slope to match, so a flip counts by how far the bike went round); a trick
## still held is dropped. Everything is reset afterwards. Returns the AIR
## detail, {} when the bike was not in a counted flight.
func soft_catch() -> Dictionary:
	var detail := {}
	if air_active:
		detail = {
			"air_time": air_time, "paid_time": air_time, "height": air_height, "distance": air_distance,
			"takeoff_speed": _air_takeoff_speed, "soft_catch": true,
		}
		stunt_ended.emit(StuntTable.AIR, detail)
		var rotations := flip_rotations()
		if rotations >= 1:
			stunt_ended.emit(StuntTable.BACKFLIP if flip_angle > 0.0 else StuntTable.FRONTFLIP, {
				"rotations": rotations, "count": rotations, "quarter_turns": flip_quarter_turns(),
				"degrees": rad_to_deg(absf(flip_angle)), "slope_error": 0.0, "soft_catch": true,
			})
		var halves := spin_half_turns()
		if halves >= 1:
			stunt_ended.emit(StuntTable.SPIN, {
				"half_turns": halves, "count": halves, "degrees": halves * 180,
				"direction": 1 if spin_angle > 0.0 else -1, "full_360": false, "soft_catch": true,
			})
	reset()
	return detail


## True while anything is active, pending or still being judged: the scorer
## holds the combo timer for as long as this is true.
func is_busy() -> bool:
	return _wh_candidate or _st_candidate or _air_candidate or _bo_candidate or _dr_candidate \
			or landing_pending or trick_id != &"" or _gr_candidate


## True from the first airborne tick until touchdown.
func in_flight() -> bool:
	return _air_candidate


## Appends the ids of the stunts being measured right now to `out` (cleared first).
func get_active(out: Array[StringName]) -> void:
	out.clear()
	if wheelie_active:
		out.append(wheelie_id())
		if twelve_active:
			out.append(StuntTable.TWELVE_OCLOCK)
		elif _scr_started:
			out.append(StuntTable.SCRAPE)
	if stoppie_active:
		out.append(StuntTable.STOPPIE)
	if air_active:
		out.append(StuntTable.AIR)
		if flip_quarter_turns() >= 2:
			out.append(StuntTable.BACKFLIP if flip_angle > 0.0 else StuntTable.FRONTFLIP)
		if absf(spin_angle) >= spin360_min:
			out.append(StuntTable.SPIN_360)
		elif spin_half_turns() >= 1:
			out.append(StuntTable.SPIN)
		elif _scrub_candidate():
			out.append(StuntTable.SCRUB)
		elif maxf(whip_max_angle, air_roll_max) >= whip_min_angle:
			out.append(StuntTable.WHIP)
	if grind_active:
		out.append(grind_id())
	if trick_id != &"":
		out.append(trick_id)
	if burnout_active:
		out.append(StuntTable.BURNOUT)
	if drift_active:
		out.append(drift_id())


## Two live numbers per active stunt for the HUD:
##  wheelie/manual (metres, degrees) · scrape (metres, s) · stoppie (metres, peak deg)
##  air (seconds, height m) · flips (quarter turns, degrees) · spin (half turns, degrees)
##  whip (peak deg, current deg) · burnout (s, 0) · drifts (metres, peak deg)
##  tricks (hold s, extension)
func live_value(id: StringName) -> Vector2:
	match id:
		StuntTable.WHEELIE, StuntTable.MANUAL:
			return Vector2(wheelie_distance, rad_to_deg(wheelie_angle))
		StuntTable.SCRAPE:
			return Vector2(scrape_distance, scrape_time)
		StuntTable.TWELVE_OCLOCK:
			return Vector2(twelve_scrape_time, rad_to_deg(wheelie_angle))
		StuntTable.GRIND_5050, StuntTable.GRIND_FEEBLE:
			return Vector2(grind_time, grind_distance)
		StuntTable.SPIN_360:
			return Vector2(spin_half_turns(), rad_to_deg(absf(spin_angle)))
		StuntTable.STOPPIE, StuntTable.NOSE_WHEELIE:
			return Vector2(stoppie_distance, rad_to_deg(stoppie_max_angle))
		StuntTable.AIR:
			return Vector2(air_time, air_height)
		StuntTable.BACKFLIP, StuntTable.FRONTFLIP:
			return Vector2(flip_quarter_turns(), rad_to_deg(absf(flip_angle)))
		StuntTable.SPIN:
			return Vector2(spin_half_turns(), rad_to_deg(absf(spin_angle)))
		StuntTable.WHIP:
			return Vector2(rad_to_deg(maxf(whip_max_angle, air_roll_max)), rad_to_deg(whip_angle))
		StuntTable.SCRUB:
			return Vector2(rad_to_deg(air_roll_max), air_height)
		StuntTable.BURNOUT:
			return Vector2(burnout_time, 0.0)
		StuntTable.DRIFT, StuntTable.LEG_OUT_DRIFT:
			return Vector2(drift_distance, rad_to_deg(drift_max_angle))
	if id == trick_id and id != &"":
		return Vector2(trick_hold, trick_extension)
	return Vector2.ZERO


## Wheelie or manual, as it would be classified if it ended now.
func wheelie_id() -> StringName:
	if _wh_throttle_known and wheelie_time > 0.0 and _wh_zero_throttle_t >= manual_fraction * wheelie_time:
		return StuntTable.MANUAL
	return StuntTable.WHEELIE


## Leg-out flat-track drift once enough of the slide met its requirement
## (slip angle, loose ground, inside leg out), a plain power slide otherwise.
func drift_id() -> StringName:
	if drift_paid_time >= drift_min_time:
		return StuntTable.LEG_OUT_DRIFT
	return StuntTable.DRIFT


## 50-50 or feeble / smith, whichever this grind has been for longer.
func grind_id() -> StringName:
	return StuntTable.GRIND_FEEBLE if grind_feeble_time > grind_flat_time else StuntTable.GRIND_5050


## Quarter turns of pitch rotation in this flight (4 = one full flip).
func flip_quarter_turns() -> int:
	return int((absf(flip_angle) + flip_tolerance) / (PI * 0.5))


func flip_rotations() -> int:
	return int((absf(flip_angle) + flip_tolerance) / TAU)


## Full flips of this flight as the bike touches down. A flip off a steep lip
## onto a down-slope turns well under 360 deg in the air (the bike leaves nose
## up and lands nose down), a front flip well over: what counts is how often
## the bike went round, so the pitch change between lift-off and touchdown is
## taken out of the integrated angle. At least `flip_min_air_angle` of real
## rotation in the air is required either way.
func landed_flip_rotations(basis: Basis) -> int:
	if basis.y.y <= 0.0 or absf(flip_angle) < flip_min_air_angle:
		return 0 if basis.y.y <= 0.0 else flip_rotations()
	return int((absf(_landed_flip_angle(basis)) + flip_tolerance) / TAU)


func _landed_flip_angle(basis: Basis) -> float:
	if basis.y.y <= 0.0:
		return flip_angle
	return flip_angle - (asin(clampf(-basis.z.y, -1.0, 1.0)) - _air_pitch0)


func spin_half_turns() -> int:
	return int((absf(spin_angle) + spin_tolerance) / PI)


# ------------------------------------------------------------------ crash ---

func _on_crash(reason: int) -> void:
	var why: StringName = &"bail" if reason == CRASH_TRICK_BAIL else &"crash"
	if wheelie_active:
		stunt_failed.emit(wheelie_id(), why)
	if stoppie_active:
		stunt_failed.emit(StuntTable.STOPPIE, why)
	if air_active:
		stunt_failed.emit(StuntTable.AIR, why)
	if grind_active:
		stunt_failed.emit(grind_id(), why)
	if trick_id != &"":
		stunt_failed.emit(trick_id, why)
	if burnout_active:
		stunt_failed.emit(StuntTable.BURNOUT, why)
	if drift_active:
		stunt_failed.emit(drift_id(), why)
	if landing_pending:
		landing_pending = false
		landed.emit(Landing.CRASH, {"air_time": _land_air_time, "impact": _land_impact,
				"flaws": PackedStringArray(["crash"]), "grade": &"crash", "stomped": false})
	reset()
	crashed.emit(reason)


func _store_prev(basis: Basis, position: Vector3, fwd_speed: float, tel: Dictionary) -> void:
	_has_prev = true
	_prev_basis = basis
	_prev_pos = position
	_prev_fwd_speed = fwd_speed
	_prev_bottom_count = tel.get("bottom_out_count", -1)


# ----------------------------------------------------------- rider tricks ---

func _update_trick(trick: Dictionary, airborne: bool, dt: float) -> void:
	var tid: StringName = &""
	var phase := 0
	var ext := 0.0
	_feet_on_pegs = 2
	if not trick.is_empty():
		tid = trick.get("trick", &"")
		phase = trick.get("phase", 0)
		ext = trick.get("extension", 0.0)
		_feet_on_pegs = trick.get("feet_on_pegs", 2)
	_trick_ext_now = ext
	# Tricks count in the air (from the first airborne tick) or in a wheelie.
	var context_ok := _air_candidate or airborne or wheelie_active
	if trick_id == &"":
		if tid != &"" and phase != 0 and context_ok:
			trick_id = tid
			trick_hold = 0.0
			trick_extension = ext
			_trick_in_wheelie = not (_air_candidate or airborne)
			stunt_started.emit(tid)
		return
	if tid == trick_id and phase != 0:
		if not context_ok:
			# e.g. the wheelie came down with a foot still off: no points, and
			# whether the rider falls is the rider rig's call.
			stunt_failed.emit(trick_id, &"context_lost")
			trick_id = &""
			return
		trick_extension = maxf(trick_extension, ext)
		if phase == 2:
			trick_hold = maxf(trick_hold + dt, trick.get("hold_time", 0.0))
		return
	# Limbs are back (or the rider switched tricks mid-pose).
	var done := trick_id
	trick_id = &""
	_trick_end_time = time
	if (tid == &"" or phase == 0) and trick_extension >= trick_min_extension:
		if not _trick_in_wheelie and not _air_tricks.has(done):
			_air_tricks.append(done)
		stunt_ended.emit(done, {
			"hold_time": trick_hold, "extension": trick_extension,
			"in_wheelie": _trick_in_wheelie, "air_variety": _air_tricks.size(),
		})
	else:
		stunt_failed.emit(done, &"incomplete")


# -------------------------------------------------------------------- air ---

func _update_air(tel: Dictionary, basis: Basis, position: Vector3, velocity: Vector3,
		front: bool, rear: bool, airborne: bool, pitch: float, dt: float) -> void:
	_vy_bucket_t += dt
	if _vy_bucket_t >= scrub_vy_window:
		_vy_bucket_t = 0.0
		_vy_bucket_old = _vy_bucket_new
		_vy_bucket_new = 0.0
	if not airborne:
		# Remember the vertical speed the ground is giving the bike: on a lip
		# this is what a ballistic flight would start with (scrub reference).
		# (the highest of the last scrub_vy_window..2x that: laying the bike
		# over on the lip takes vertical speed out in the last metres, which
		# is the scrub, so the reference must not follow it down)
		# (a wheel-light hop on the face does not clear it: only time does)
		_vy_bucket_new = maxf(_vy_bucket_new, velocity.y)
		_vy_recent = maxf(_vy_bucket_new, _vy_bucket_old)
		if _air_candidate:
			_air_candidate = false
			if air_active:
				air_active = false
				_touchdown(tel, basis, velocity, front, rear)
		return

	var roll := absf(asin(clampf(basis.x.y, -1.0, 1.0)))
	if not _air_candidate:
		_air_candidate = true
		air_time = 0.0
		air_height = 0.0
		air_distance = 0.0
		flip_angle = 0.0
		spin_angle = 0.0
		whip_angle = 0.0
		whip_max_angle = 0.0
		air_roll_max = 0.0
		_air_early_roll = 0.0
		_air_whip0 = -1.0
		_air_roll0 = roll
		var b0 := _prev_basis if _has_prev else basis
		_air_pitch0 = asin(clampf(-b0.z.y, -1.0, 1.0)) if b0.y.y > 0.0 else 0.0
		_air_vy_ref = maxf(_vy_recent, velocity.y)
		air_expected_apex = _air_vy_ref * _air_vy_ref / 19.62 if _air_vy_ref > 0.0 else 0.0
		_vy_recent = 0.0
		_air_takeoff_pos = _prev_pos if _has_prev else position   # last grounded tick
		_air_takeoff_speed = Vector2(velocity.x, velocity.z).length()
		_air_tricks.clear()
	if _has_prev:
		# Body-frame rotation since the last tick (small angle from the quaternion).
		var q := (_prev_basis.transposed() * basis).get_rotation_quaternion()
		var k := 2.0 if q.w >= 0.0 else -2.0
		flip_angle += q.x * k       # about body right: nose up = backflip
		spin_angle -= q.y * k       # about body up: + = clockwise from above
	air_time += dt
	air_height = maxf(air_height, position.y - _air_takeoff_pos.y)
	air_distance = Vector2(position.x - _air_takeoff_pos.x, position.z - _air_takeoff_pos.z).length()
	air_roll = roll
	air_roll_max = maxf(air_roll_max, roll)
	if air_time <= scrub_window:
		_air_early_roll = maxf(_air_early_roll, roll)

	# Whip: heading vs. flight path, only while roughly level in pitch (the
	# projection is meaningless mid-flip).
	var hv := Vector2(velocity.x, velocity.z)
	var fh := Vector2(-basis.z.x, -basis.z.z)
	if hv.length_squared() > 4.0 and fh.length_squared() > 0.25 and basis.y.y > 0.0:
		whip_angle = absf(fh.angle_to(hv))
		if _air_whip0 < 0.0:
			_air_whip0 = whip_angle
		whip_max_angle = maxf(whip_max_angle, whip_angle)

	if not air_active and air_time >= air_min_time:
		air_active = true
		if landing_pending:
			_finish_landing(true, false, false, 0.0)   # bounced back into the air
		stunt_started.emit(StuntTable.AIR)


func _touchdown(tel: Dictionary, basis: Basis, velocity: Vector3, front: bool, rear: bool) -> void:
	# Trick still out: bail. Nothing from this flight counts.
	if trick_id != &"" and not _trick_in_wheelie and _trick_ext_now >= trick_bail_extension:
		var t := trick_id
		trick_id = &""
		stunt_failed.emit(t, &"landed_mid_trick")
		stunt_failed.emit(StuntTable.AIR, &"landed_mid_trick")
		bailed.emit(&"landed_mid_trick")
		return

	var on_rail: bool = not grind.is_empty() and grind.get("grinding", false)
	var slope_err := 0.0 if on_rail else _slope_error(tel, basis, front, rear)
	stunt_ended.emit(StuntTable.AIR, {
		"air_time": air_time, "paid_time": air_time, "height": air_height, "distance": air_distance,
		"takeoff_speed": _air_takeoff_speed,
	})
	var rotations := landed_flip_rotations(basis)
	if rotations >= 1:
		var flip_id := StuntTable.BACKFLIP if _landed_flip_angle(basis) > 0.0 else StuntTable.FRONTFLIP
		if slope_err <= flip_landing_tolerance:
			stunt_ended.emit(flip_id, {
				"rotations": rotations, "count": rotations, "quarter_turns": flip_quarter_turns(),
				"degrees": rad_to_deg(absf(flip_angle)), "slope_error": rad_to_deg(slope_err),
			})
		else:
			stunt_failed.emit(flip_id, &"landing_mismatch")
	var halves := spin_half_turns()
	var full_360 := absf(spin_angle) >= spin360_min and whip_angle <= spin360_landing_tolerance
	if halves >= 1:
		stunt_ended.emit(StuntTable.SPIN, {
			"half_turns": halves, "count": halves, "degrees": halves * 180,
			"direction": 1 if spin_angle > 0.0 else -1, "full_360": full_360,
		})
	if full_360:
		var turns := maxi(int((absf(spin_angle) + TAU - spin360_min) / TAU), 1)
		stunt_ended.emit(StuntTable.SPIN_360, {
			"turns": turns, "count": turns, "degrees": rad_to_deg(absf(spin_angle)),
			"landing_error": rad_to_deg(whip_angle), "direction": 1 if spin_angle > 0.0 else -1,
		})
	elif absf(spin_angle) >= spin360_min:
		stunt_failed.emit(StuntTable.SPIN_360, &"landing_mismatch")
	var hspeed := Vector2(velocity.x, velocity.z).length()
	var exit_ratio := hspeed / _air_takeoff_speed if _air_takeoff_speed > 0.1 else 0.0
	var apex_ratio := maxf(air_height, 0.0) / air_expected_apex if air_expected_apex > 0.001 else 1.0
	# What this flight measured, whatever it was called in the end (coaching
	# prompts, tests): angles in degrees.
	last_air = {
		"air_time": air_time, "height": air_height, "expected_height": air_expected_apex, "apex_ratio": apex_ratio,
		"exit_speed_ratio": exit_ratio, "early_roll": rad_to_deg(_air_early_roll), "max_roll": rad_to_deg(air_roll_max),
		"max_yaw": rad_to_deg(whip_max_angle), "end_roll": rad_to_deg(air_roll), "end_yaw": rad_to_deg(whip_angle),
		"flip": rad_to_deg(flip_angle), "spin": rad_to_deg(spin_angle), "slope_error": rad_to_deg(slope_err),
	}
	if _scrub_candidate() and air_roll <= scrub_return_roll and rotations == 0 and halves == 0 \
			and apex_ratio <= scrub_apex_ratio_max and exit_ratio >= scrub_exit_ratio_min:
		stunt_ended.emit(StuntTable.SCRUB, {
			"max_lean": rad_to_deg(air_roll_max), "height": air_height,
			"expected_height": air_expected_apex, "apex_ratio": apex_ratio,
			"exit_speed_ratio": exit_ratio, "flatness": 1.0 - apex_ratio,
		})
	elif halves == 0 and rotations == 0 and whip_angle <= whip_return_angle and air_roll <= whip_return_angle \
			and ((whip_max_angle >= whip_min_angle and whip_max_angle - maxf(_air_whip0, 0.0) >= whip_min_angle * 0.5)
			or (air_roll_max >= whip_min_angle and air_roll_max - _air_roll0 >= whip_min_angle * 0.5)):
		stunt_ended.emit(StuntTable.WHIP, {
			"max_angle": rad_to_deg(maxf(whip_max_angle, air_roll_max)),
			"max_yaw": rad_to_deg(whip_max_angle), "max_lean": rad_to_deg(air_roll_max),
		})

	landing_pending = true
	_land_t = 0.0
	_land_air_time = air_time
	_land_gap = 0.0 if ((front and rear) or on_rail) else -1.0
	_land_impact = tel.get("landing_impact", 0.0)
	_land_drift = 0.0
	_land_roll = air_roll
	_land_bottomed = false
	_land_slope_err = slope_err
	# Limbs still on their way back (the rider rig calls it a sketchy landing)
	# or back only a moment before the wheels touched.
	_land_late_feet = _feet_on_pegs < 2 or _trick_ext_now > 0.0 or time - _trick_end_time < late_feet_margin


## True while this flight can still become a scrub: the bike was laid flat
## inside the window after the lip, off a lip that was worth scrubbing.
func _scrub_candidate() -> bool:
	return _air_early_roll >= scrub_min_roll and _air_takeoff_speed >= scrub_min_speed \
			and air_expected_apex >= scrub_min_expected_apex


## |bike pitch - terrain slope along the heading| at touchdown, rad. PI when
## the bike is not upright. The slope comes from the contact normal of the
## wheel that touched (flat ground when the telemetry has none).
func _slope_error(tel: Dictionary, basis: Basis, front: bool, rear: bool) -> float:
	if basis.y.y < 0.2:
		return PI
	var f := -basis.z
	var fh := Vector2(f.x, f.z)
	var fl := fh.length()
	if fl < 0.2:
		return PI * 0.5
	var n: Vector3 = tel.get("rear_contact_normal" if rear or not front else "front_contact_normal", Vector3.UP)
	if n.length_squared() < 0.25 or n.y < 0.2:
		n = Vector3.UP
	var slope := atan2(-(n.x * fh.x + n.z * fh.y) / fl, n.y)
	return absf(asin(clampf(f.y, -1.0, 1.0)) - slope)


func _update_landing(tel: Dictionary, front: bool, rear: bool, pitch: float, speed: float,
		bottomed: bool, dt: float) -> void:
	_land_t += dt
	_land_impact = maxf(_land_impact, tel.get("landing_impact", 0.0))
	if _land_gap < 0.0 and front and rear:
		_land_gap = _land_t
	if speed > 3.0:
		_land_drift = maxf(_land_drift, absf(tel.get("drift_angle", 0.0)))
	if bottomed:
		_land_bottomed = true
	if _land_t >= landing_window:
		_finish_landing(false, front, rear, pitch)


func _finish_landing(bounced: bool, front: bool, rear: bool, pitch: float) -> void:
	landing_pending = false
	var flaws := PackedStringArray()
	if bounced:
		flaws.append("bounce")
	if _land_impact > landing_impact_base + landing_impact_per_s * _land_air_time:
		flaws.append("hard")
	if _land_bottomed:
		flaws.append("bottom_out")
	if _land_drift > landing_max_drift:
		flaws.append("sideways")
	if _land_roll > landing_max_roll:
		flaws.append("leaned")
	if _land_gap > landing_max_wheel_gap:
		flaws.append("wheel_gap")
	elif _land_gap < 0.0 and not bounced:
		# Still on one wheel: fine if it is a held wheelie, sloppy otherwise.
		if not (rear and not front and pitch > wheelie_min_pitch):
			flaws.append("one_wheel")
	if _land_late_feet:
		flaws.append("late_feet")
	var clean := flaws.is_empty()
	var stomped := clean and _land_slope_err <= stomp_tolerance
	landed.emit(Landing.CLEAN if clean else Landing.SKETCHY, {
		"air_time": _land_air_time, "impact": _land_impact, "drift": rad_to_deg(_land_drift),
		"wheel_gap": _land_gap, "flaws": flaws, "slope_error": rad_to_deg(_land_slope_err),
		"stomped": stomped, "grade": &"stomped" if stomped else (&"clean" if clean else &"sketchy"),
	})


# ---------------------------------------------------------------- wheelie ---

func _update_wheelie(tel: Dictionary, front: bool, rear: bool, pitch: float, fwd_speed: float,
		throttle: float, dt: float) -> void:
	if rear and not front and pitch > wheelie_min_pitch and fwd_speed > wheelie_min_speed:
		if not _wh_candidate:
			_wh_candidate = true
			wheelie_time = 0.0
			wheelie_distance = 0.0
			wheelie_max_angle = 0.0
			wheelie_balance_time = 0.0
			wheelie_twelve_time = 0.0
			scrape_distance = 0.0
			scrape_time = 0.0
			_wh_angle_sum = 0.0
			_wh_zero_throttle_t = 0.0
			_wh_throttle_known = false
			_wh_zero_paid_t = 0.0
			_scr_started = false
			wheelie_paid_time = 0.0
			wheelie_band_time = 0.0
			twelve_scrape_time = 0.0
			twelve_distance = 0.0
			_tw_started = false
			_tw_brake_t = 0.0
			_tw_brake_known = false
		_wh_gap = 0.0
		wheelie_time += dt
		wheelie_distance += fwd_speed * dt
		wheelie_angle = pitch
		wheelie_max_angle = maxf(wheelie_max_angle, pitch)
		_wh_angle_sum += pitch * dt
		if pitch >= balance_min and pitch <= balance_max:
			wheelie_balance_time += dt
		elif pitch >= twelve_min:
			wheelie_twelve_time += dt
		var coasting := false
		if throttle >= 0.0:
			_wh_throttle_known = true
			if throttle < manual_throttle:
				coasting = true
				_wh_zero_throttle_t += dt
		scrape_active = false
		twelve_active = false
		if tel.get("tail_contact", false):
			var scrape_speed: float = tel.get("tail_scrape_speed", fwd_speed)
			if scrape_speed >= scrape_min_speed:
				scrape_active = true
				scrape_distance += scrape_speed * dt
				scrape_time += dt
				# 12 o'clock: past vertical-ish with the scrape bar on a hard surface.
				if pitch >= twelve_min and int(tel.get("tail_surface", 0)) <= hard_surface_last:
					twelve_active = true
					twelve_scrape_time += dt
					twelve_distance += scrape_speed * dt
					if rear_brake >= 0.0:
						_tw_brake_known = true
						if rear_brake > brake_feather_min:
							_tw_brake_t += dt
					if wheelie_active and not _tw_started and twelve_scrape_time >= twelve_min_time:
						_tw_started = true
						stunt_started.emit(StuntTable.TWELVE_OCLOCK)
				if wheelie_active and not _scr_started:
					_scr_started = true
					stunt_started.emit(StuntTable.SCRAPE)
		if pitch >= wheelie_pay_min_pitch and fwd_speed > wheelie_pay_min_speed and not twelve_active:
			wheelie_paid_time += dt
			if pitch <= wheelie_band_max:
				wheelie_band_time += dt
			if coasting:
				_wh_zero_paid_t += dt
		if not wheelie_active and wheelie_time >= wheelie_min_time:
			wheelie_active = true
			stunt_started.emit(StuntTable.WHEELIE)
			if scrape_time > 0.0:
				_scr_started = true
				stunt_started.emit(StuntTable.SCRAPE)
	elif _wh_candidate:
		_wh_gap += dt
		scrape_active = false
		twelve_active = false
		if _wh_gap > gap_grace:
			_wh_candidate = false
			if wheelie_active:
				wheelie_active = false
				var id := wheelie_id()
				# 12 o'clock needs the rear brake feathered; without it that
				# time is just more wheelie.
				var brake_fraction := _tw_brake_t / twelve_scrape_time if _tw_brake_known and twelve_scrape_time > 0.0 else -1.0
				var twelve_ok := twelve_scrape_time >= twelve_min_time \
						and (not _tw_brake_known or brake_fraction >= twelve_brake_fraction)
				if not twelve_ok:
					wheelie_paid_time += twelve_scrape_time
					if _wh_throttle_known and id == StuntTable.MANUAL:
						_wh_zero_paid_t += twelve_scrape_time
				stunt_ended.emit(id, {
					"distance": wheelie_distance, "duration": wheelie_time,
					"max_angle": rad_to_deg(wheelie_max_angle),
					"avg_angle": rad_to_deg(_wh_angle_sum / wheelie_time),
					"balance_time": wheelie_balance_time, "twelve_time": wheelie_twelve_time,
					"scrape_distance": scrape_distance,
					"coast_fraction": _wh_zero_throttle_t / wheelie_time if _wh_throttle_known else 0.0,
					"paid_time": _wh_zero_paid_t if id == StuntTable.MANUAL else wheelie_paid_time,
					"band_time": wheelie_band_time,
				})
				if scrape_time > 0.0:
					stunt_ended.emit(StuntTable.SCRAPE, {"distance": scrape_distance, "duration": scrape_time})
				if twelve_ok:
					stunt_ended.emit(StuntTable.TWELVE_OCLOCK, {
						"paid_time": twelve_scrape_time, "duration": twelve_scrape_time,
						"distance": twelve_distance, "brake_fraction": brake_fraction,
						"max_angle": rad_to_deg(wheelie_max_angle),
					})
				elif twelve_scrape_time >= twelve_min_time:
					stunt_failed.emit(StuntTable.TWELVE_OCLOCK, &"no_brake_feather")
			_scr_started = false
			_tw_started = false


# ---------------------------------------------------------------- stoppie ---

func _update_stoppie(tel: Dictionary, front: bool, rear: bool, pitch: float, fwd_speed: float, dt: float) -> void:
	if front and not rear and pitch < -stoppie_min_pitch and fwd_speed > stoppie_min_speed:
		if not _st_candidate:
			_st_candidate = true
			stoppie_time = 0.0
			stoppie_distance = 0.0
			stoppie_max_angle = 0.0
			stoppie_paid_time = 0.0
			_st_brake_t = 0.0
		_st_gap = 0.0
		stoppie_time += dt
		stoppie_distance += fwd_speed * dt
		stoppie_max_angle = maxf(stoppie_max_angle, -pitch)
		if -pitch >= stoppie_pay_min_pitch:
			stoppie_paid_time += dt
		if front_brake >= 0.0:
			if front_brake > brake_feather_min:
				_st_brake_t += dt
		else:
			var decel: float = -float(tel.get("accel_long", (fwd_speed - _prev_fwd_speed) / dt if _has_prev else 0.0))
			if decel > stoppie_brake_decel:
				_st_brake_t += dt
		if not stoppie_active and stoppie_time >= stoppie_min_time:
			stoppie_active = true
			stunt_started.emit(StuntTable.STOPPIE)
	elif _st_candidate:
		_st_gap += dt
		if _st_gap > gap_grace:
			_st_candidate = false
			if stoppie_active:
				stoppie_active = false
				# Braking most of the way = rolling stoppie; coasting on the
				# front wheel = nose wheelie.
				var braking := _st_brake_t >= 0.5 * stoppie_time
				stunt_ended.emit(StuntTable.STOPPIE if braking else StuntTable.NOSE_WHEELIE, {
					"distance": stoppie_distance, "duration": stoppie_time,
					"max_angle": rad_to_deg(stoppie_max_angle),
					"brake_fraction": _st_brake_t / stoppie_time,
					"paid_time": stoppie_paid_time,
				})


# ----------------------------------------------------- burnout and drifts ---

func _update_slides(tel: Dictionary, trick: Dictionary, front: bool, rear: bool, speed: float, dt: float) -> void:
	var both := front and rear
	# Burnout: rear wheel spinning up while the bike barely moves.
	var slip: float = tel.get("rear_slip_ratio", 0.0)
	var spinning := slip > burnout_min_slip and float(tel.get("rear_wheel_speed", burnout_max_speed)) >= burnout_max_speed
	if both and spinning and speed < burnout_max_speed:
		if not _bo_candidate:
			_bo_candidate = true
			burnout_time = 0.0
		_bo_gap = 0.0
		burnout_time += dt
		if not burnout_active and burnout_time >= burnout_min_time:
			burnout_active = true
			stunt_started.emit(StuntTable.BURNOUT)
	elif _bo_candidate:
		_bo_gap += dt
		if _bo_gap > gap_grace:
			_bo_candidate = false
			if burnout_active:
				burnout_active = false
				stunt_ended.emit(StuntTable.BURNOUT, {"duration": burnout_time, "paid_time": burnout_time})

	# Power slide / drift: sustained body slip angle with both wheels down.
	var drift := absf(tel.get("drift_angle", 0.0))
	if both and drift > drift_min_angle and speed > drift_min_speed and not landing_pending:
		if not _dr_candidate:
			_dr_candidate = true
			drift_time = 0.0
			drift_distance = 0.0
			drift_max_angle = 0.0
			_dr_angle_sum = 0.0
			_dr_leg_t = 0.0
			_dr_dirt_t = 0.0
			_dr_spun = false
			drift_paid_time = 0.0
		_dr_gap = 0.0
		drift_time += dt
		drift_distance += speed * dt
		drift_max_angle = maxf(drift_max_angle, drift)
		_dr_angle_sum += drift * dt
		var leg := not trick.is_empty() and absf(trick.get("leg_out", 0.0)) >= leg_out_min
		if leg:
			_dr_leg_t += dt
		var surface: int = tel.get("rear_surface", 0)
		if surface >= DIRT_SURFACE_FIRST and surface <= DIRT_SURFACE_LAST:
			_dr_dirt_t += dt
			if leg and drift >= drift_pay_min_angle and drift <= drift_pay_max_angle and not _dr_spun:
				drift_paid_time += dt
		if drift >= drift_spin_angle and not _dr_spun:
			# Spun out: the slide stops paying and what it had earned is void.
			_dr_spun = true
			drift_paid_time = 0.0
		if not drift_active and drift_time >= drift_min_time:
			drift_active = true
			stunt_started.emit(StuntTable.DRIFT)
	elif _dr_candidate:
		_dr_gap += dt
		if _dr_gap > gap_grace:
			_dr_candidate = false
			if drift_active:
				drift_active = false
				var did := drift_id()
				if _dr_spun:
					stunt_failed.emit(StuntTable.LEG_OUT_DRIFT, &"spun_out")
				stunt_ended.emit(did, {
					"spun_out": _dr_spun,
					"paid_time": drift_paid_time if did == StuntTable.LEG_OUT_DRIFT else drift_time,
					"distance": drift_distance, "duration": drift_time,
					"max_angle": rad_to_deg(drift_max_angle),
					"avg_angle": rad_to_deg(_dr_angle_sum / drift_time),
					"on_dirt": _dr_dirt_t >= 0.5 * drift_time,
					"leg_out_fraction": _dr_leg_t / drift_time,
				})


# ------------------------------------------------------------ rail grinds ---

## `grind` is the grind controller's state. A grind survives up to
## transfer_gap off the rail (a gap-to-rail transfer when it comes back on
## another rail). A kink / slope change (segments_crossed going up), a new
## rail_id or `transferred` pays rail_transfer once the grind has held for
## transfer_confirm after it. Time pays as 50-50 or feeble / smith by the
## controller's `stance`, while the roll error is inside that stance's limit.
func _update_grind(grinding: bool, dt: float) -> void:
	if grinding:
		var rail: StringName = grind.get("rail_id", &"")
		var segments: int = grind.get("segments_crossed", 0)
		var stance: StringName = grind.get("stance", &"fifty_fifty")
		var roll_error := absf(grind.get("roll_error_deg", 0.0))
		var reported: float = grind.get("distance_m", 0.0)
		if not _gr_candidate:
			_gr_candidate = true
			grind_time = 0.0
			grind_distance = 0.0
			grind_flat_time = 0.0
			grind_feeble_time = 0.0
			grind_transfers = 0
			_gr_started_id = &""
			_gr_pending_kind = &""
			_gr_rail = rail
			_gr_segments = segments
			_gr_reported = 0.0
			_gr_reported_rail = 0.0
			if grind.get("transferred", false):
				_gr_pending_kind = &"gap"
				_gr_pending_t = 0.0
		elif rail != _gr_rail:
			_gr_rail = rail
			_gr_segments = segments
			_gr_reported += _gr_reported_rail
			_gr_reported_rail = 0.0
			_gr_pending_kind = &"gap"
			_gr_pending_t = 0.0
		elif segments > _gr_segments:
			_gr_segments = segments
			if _gr_pending_kind == &"":
				_gr_pending_kind = &"kink"
				_gr_pending_t = 0.0
		elif segments < _gr_segments or reported < _gr_reported_rail - 0.5:
			# The controller started a new grind on the same rail.
			_gr_segments = segments
			_gr_reported += _gr_reported_rail
		_gr_reported_rail = reported
		_gr_spot = grind.get("spot_id", &"")
		_gr_material = grind.get("material", &"")
		_gr_kind = grind.get("kind", &"")
		_gr_stance = stance
		_gr_locked = true
		_gr_gap = 0.0
		grind_time += dt
		grind_distance += absf(grind.get("speed", 0.0)) * dt
		if stance == &"fifty_fifty":
			if roll_error <= grind_flat_roll_error:
				grind_flat_time += dt
		elif roll_error <= grind_feeble_roll_error:
			grind_feeble_time += dt
		if not grind_active and grind_time >= grind_min_time:
			grind_active = true
			_gr_started_id = grind_id()
			stunt_started.emit(_gr_started_id)
		if _gr_pending_kind != &"":
			_gr_pending_t += dt
			if grind_active and _gr_pending_t >= transfer_confirm:
				grind_transfers += 1
				stunt_ended.emit(StuntTable.RAIL_TRANSFER, {
					"kind": _gr_pending_kind, "rail_kind": _gr_kind, "rail_id": _gr_rail, "spot_id": _gr_spot,
					"segments_crossed": segments, "count": 1, "grind_time": grind_time,
				})
				_gr_pending_kind = &""
		return
	_gr_locked = false
	_gr_gap += dt
	if _gr_gap > transfer_gap or (_gr_gap > gap_grace and not grind_active):
		_gr_candidate = false
		_gr_pending_kind = &""
		if grind_active:
			grind_active = false
			# The controller's own length when it reported one, else speed x time.
			var reported := _gr_reported + _gr_reported_rail
			var distance := reported if reported > 0.0 else grind_distance
			for pass_id: StringName in [StuntTable.GRIND_5050, StuntTable.GRIND_FEEBLE]:
				var paid := grind_flat_time if pass_id == StuntTable.GRIND_5050 else grind_feeble_time
				if paid >= grind_min_time:
					stunt_ended.emit(pass_id, {
						"paid_time": paid, "duration": grind_time, "distance": distance,
						"transfers": grind_transfers, "spot_id": _gr_spot, "rail_id": _gr_rail,
						"material": _gr_material, "kind": _gr_kind, "stance": _gr_stance,
					})
			grind_ended.emit({
				"spot_id": _gr_spot, "rail_id": _gr_rail, "material": _gr_material, "kind": _gr_kind,
				"distance": distance, "duration": grind_time, "transfers": grind_transfers,
				"fifty_fifty_time": grind_flat_time, "feeble_time": grind_feeble_time,
			})


func _emit_progress() -> void:
	if wheelie_active:
		stunt_progress.emit(wheelie_id(), wheelie_distance, rad_to_deg(wheelie_angle))
	if stoppie_active:
		stunt_progress.emit(StuntTable.STOPPIE, stoppie_distance, rad_to_deg(stoppie_max_angle))
	if air_active:
		stunt_progress.emit(StuntTable.AIR, air_time, air_height)
	if trick_id != &"":
		stunt_progress.emit(trick_id, trick_hold, trick_extension)
	if burnout_active:
		stunt_progress.emit(StuntTable.BURNOUT, burnout_time, 0.0)
	if drift_active:
		stunt_progress.emit(drift_id(), drift_distance, rad_to_deg(drift_max_angle))
	if grind_active:
		stunt_progress.emit(grind_id(), grind_time, grind_distance)

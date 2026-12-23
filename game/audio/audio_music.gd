class_name AudioMusic
extends RefCounted
## Which music loop plays, how loud, and how it gets out of the way. Pure
## logic like AudioRideModel: step() writes one linear gain per track;
## GameAudio owns one AudioStreamPlayer per track on the Music bus.
##
## States: menu / ride / pursuit / none. `request` is what a caller asked for
## (GameAudio.set_music); AUTO (the default) resolves by itself:
##   no map bound        -> menu
##   a map is running    -> ride, or pursuit while the rider is wanted
## Pursuit has hysteresis so it never flaps: it starts after the heat level
## has been above zero for `pursuit_enter_s` and ends only after it has been
## zero for `pursuit_exit_s` (the cooldown music keeps going while the units
## still search).
##
## Tracks cross-fade (equal power) over `fade_time`; into pursuit the fade is
## `pursuit_fade_time`. A track that has faded out restarts from its top.
##
## Ducking is smoothed gain automation on the music players (not on the Music
## bus: that volume is the player's slider). The dip is the largest of
##   engine load        up to LOAD_DUCK_DB at full power
##   a siren close by   up to SIREN_DUCK_DB (`siren` 0..1 = nearness)
##   an impact          hit(amount): crash / hard landing, HIT_DUCK_DB, held then released
##   the pause menu     PAUSE_DUCK_DB
## and moves there in ~`duck_attack` s, back in ~`duck_release` s.

const NONE := &"none"
const MENU := &"menu"
const RIDE := &"ride"
const PURSUIT := &"pursuit"
const AUTO := &"auto"
const STATES: Array[StringName] = [MENU, RIDE, PURSUIT]
const TRACK_IDS: Array[StringName] = [&"music_menu", &"music_ride", &"music_pursuit"]
const LAYER_COUNT := 3
## Linear level of each track at full volume (into the Music bus). Set from
## the measured loop levels (-15.8 / -15.6 / -15.5 dBFS RMS, -21.8 / -20.7 /
## -20.1 dB(A) as stored): with the Music slider at its default 80 % the menu
## loop plays at about -21 dBFS RMS / -27 dB(A) (it is alone there), ride at
## -25 / -30 and pursuit at -24 / -29: under the bike at any cruise (-21 dBFS
## RMS at 50 km/h), above the ambience bed (-30).
const TRIM: PackedFloat32Array = [0.70, 0.43, 0.46]

const LOAD_DUCK_DB := 4.0
const SIREN_DUCK_DB := 7.0
const HIT_DUCK_DB := 10.0
const PAUSE_DUCK_DB := 5.0

var fade_time := 2.5
var pursuit_fade_time := 1.0
var pursuit_enter_s := 0.5
var pursuit_exit_s := 6.0
var duck_attack := 0.08
var duck_release := 0.9

## What was asked for: AUTO or one of the states / NONE.
var request: StringName = AUTO
## The state in effect.
var state: StringName = NONE
## False = silent whatever the state (Music bus muted or at zero).
var enabled := true
var ids: Array[StringName] = TRACK_IDS
var gains := PackedFloat32Array()        ## final linear gain per track
var duck := 1.0                          ## current duck gain (1 = not ducked)
var duck_db := 0.0                       ## where the duck is heading, dB below full
var in_pursuit := false

var _level := PackedFloat32Array()
var _ready: Array[bool] = [true, true, true]
var _hot_t := 0.0
var _cold_t := 0.0
var _hit := 0.0
var _hit_hold := 0.0


func _init() -> void:
	gains.resize(LAYER_COUNT)
	_level.resize(LAYER_COUNT)


## &"menu", &"ride", &"pursuit", &"none", or &"auto" (pick from the game state).
func set_request(what: StringName) -> void:
	request = what if (what == AUTO or what == NONE or STATES.has(what)) else AUTO


## A track whose buffer is not built yet stays at zero and fades in once it is.
func set_ready(layer: int, is_ready: bool) -> void:
	_ready[layer] = is_ready


## An impact: dips the music by `amount` (0..1) of HIT_DUCK_DB for `hold` s.
func hit(amount: float, hold: float = 0.5) -> void:
	_hit = maxf(_hit, clampf(amount, 0.0, 1.0))
	_hit_hold = maxf(_hit_hold, hold)


## The pursuit latch alone (tests): feeds `heat` for dt and returns it.
func step_pursuit(dt: float, heat: int) -> bool:
	if heat > 0:
		_hot_t += dt
		_cold_t = 0.0
		if _hot_t >= pursuit_enter_s:
			in_pursuit = true
	else:
		_cold_t += dt
		_hot_t = maxf(0.0, _hot_t - dt)
		if _cold_t >= pursuit_exit_s:
			in_pursuit = false
	return in_pursuit


## One frame. `in_map`: a map session is running. `heat`: the rider's heat
## level (0 = not wanted). `load` 0..1: engine load. `siren` 0..1: how close
## the nearest siren is. `paused`: the tree is paused.
func step(dt: float, in_map: bool, heat: int, load: float, siren: float, paused: bool) -> void:
	if in_map:
		step_pursuit(dt, heat)
	else:
		in_pursuit = false
		_hot_t = 0.0
		_cold_t = 0.0
	var want := request
	if want == AUTO:
		want = (PURSUIT if in_pursuit else RIDE) if in_map else MENU
	if not enabled:
		want = NONE
	state = want

	# ---- duck
	if _hit_hold > 0.0:
		_hit_hold -= dt
	else:
		_hit = maxf(0.0, _hit - dt * 1.2)
	var want_db := maxf(maxf(clampf(load, 0.0, 1.0) * LOAD_DUCK_DB, clampf(siren, 0.0, 1.0) * SIREN_DUCK_DB), _hit * HIT_DUCK_DB)
	if paused:
		want_db = maxf(want_db, PAUSE_DUCK_DB)
	duck_db = want_db
	var target := db_to_linear(-want_db)
	var tau := duck_attack if target < duck else duck_release
	duck += (target - duck) * (1.0 - exp(-dt / maxf(tau, 0.001)))

	# ---- cross-fade
	var rate := dt / maxf(pursuit_fade_time if want == PURSUIT else fade_time, 0.05)
	for i: int in LAYER_COUNT:
		if not _ready[i]:
			_level[i] = 0.0
		else:
			_level[i] = move_toward(_level[i], 1.0 if STATES[i] == want else 0.0, rate)
		gains[i] = sin(_level[i] * PI * 0.5) * TRIM[i] * duck


## Un-ducked cross-fade level of a track, 0..1 (tests).
func level_of(layer: int) -> float:
	return _level[layer]

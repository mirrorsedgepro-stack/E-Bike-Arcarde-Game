class_name GameAudio
extends Node
## The game's sound director. One call wires a map session:
##
##   GameAudio.install(session)      # MapSession does this; everything else is found by itself
##
## and menus need nothing but the static calls:
##
##   GameAudio.install()             # main menu: creates the director, menu music starts
##   GameAudio.ui(&"accept")         # move / accept / back / deny / purchase
##   GameAudio.set_ambience(&"city") # city / suburb / open / none (a map sets its own)
##   GameAudio.set_music(&"none")    # menu / ride / pursuit / none / auto (auto = the default)
##   GameAudio.set_muted(true)
##
## What it plays (all synthesised by AudioBank, see res://audio/README.md):
##   * bike loops driven by AudioRideModel from the VFX director's telemetry
##     snapshot: motor (per drive type), inverter whine, regen, tyre roll per
##     surface, skid, wind, chain;
##   * one-shots: landing, bottom-out, crash, UI;
##   * ambience beds per map with slow cross-fades (AudioAmbience);
##   * positional sirens for the nearest wailing police units (AudioSirenBank);
##   * positional engine loops for the nearest traffic cars and the nearest
##     other players' bikes (AudioTraffic + AudioNearestPool);
##   * music: menu / ride / pursuit loops on the Music bus, cross-faded, with
##     ducking under load, sirens and impacts (AudioMusic). By default the
##     state picks itself: menu with no map, ride in a map, pursuit while the
##     rider is wanted (the heat level of the PursuitClient / HeatMirror).
##
## Voice budget (hard caps): 12 looping + 4 one-shot + 3 music non-positional
## players and 3 siren + 5 car + 4 bike positional players = 31
## AudioStreamPlayers, created once. Loops at zero level are stopped, so a
## quiet moment mixes nothing.
##
## Silent by design: under --headless, with the Dummy audio driver, on a
## dedicated server or with `-- --no-audio`, install() returns null and no
## node or player is ever created; every static call is then a no-op.
##
## The native EBikeFeedback node (native/feedback, a real-time DSP synth for
## motor / tyres / wind / chain / impacts) and this director must not both
## voice the bike. `bike_voice` decides: AUTO = the native synth when it is
## present and enabled, the sample loops otherwise; SAMPLES = always the loops
## (the native audio is switched off); NATIVE = never the loops. Command line:
## `-- --bike-audio=samples|native`.

enum BikeVoice { AUTO, SAMPLES, NATIVE }

const GROUP := &"game_audio"
const MAX_LOOP_VOICES := 12
const MAX_ONESHOT_VOICES := 4
const MAX_SIREN_VOICES := 3
const MAX_MUSIC_VOICES := AudioMusic.LAYER_COUNT
const MAX_CAR_VOICES := AudioTraffic.MAX_CAR_VOICES
const MAX_BIKE_VOICES := AudioTraffic.MAX_BIKE_VOICES
const MAX_PLAYERS := MAX_LOOP_VOICES + MAX_ONESHOT_VOICES + MAX_SIREN_VOICES + MAX_MUSIC_VOICES + MAX_CAR_VOICES + MAX_BIKE_VOICES

const UI_SOUNDS := {
	&"move": &"ui_move",
	&"accept": &"ui_accept",
	&"back": &"ui_back",
	&"deny": &"ui_deny",
	&"purchase": &"ui_purchase",
}
const UI_LEVEL := 0.7
const UI_PRIORITY := 100
const SHOT_LEVEL := 0.85
const SIREN_DB := -10.0
const SIREN_UNIT_SIZE := 14.0
const START_GAIN := 0.004
const STOP_GAIN := 0.002
## The ambience beds as authored are as loud as the bike at a cruise; this
## puts them ~10 dB under it (the Ambience bus volume is the player's slider).
const AMBIENCE_TRIM := 0.32
const AMBIENCE_BASE := AudioRideModel.LAYER_COUNT
const GROUP_BIKE := &"player_bike"
const GROUP_POLICE := &"police_units"       # NpcProxy.GROUP_POLICE
const NF_SIREN := 1 << 1                    # NetProtocol.NF_SIREN
const NPC_POLICE_BIKE := 6                  # NetProtocol.NPC_POLICE_BIKE
const GROUP_PURSUIT := &"pursuit_client"    # PursuitClient.GROUP: get_pursuit_view()[&"heat"]
const GROUP_SIM_HOST := &"world_sim_host"   # WorldSimHost.GROUP: mirror.view[&"heat"] (fallback)
## Traffic candidates looked at per frame while a scan is running.
const SCAN_PER_FRAME := 32
const SCAN_INTERVAL := 0.5
const TRAFFIC_PARAM_INTERVAL := 1.0 / 15.0
## A siren this close ducks the music fully; beyond SIREN_DUCK_FAR not at all.
const SIREN_DUCK_NEAR := 15.0
const SIREN_DUCK_FAR := 90.0

## Tests set this to build the players even under the headless driver.
static var force_enabled := false
static var bike_voice := BikeVoice.AUTO
static var _inst: GameAudio
static var _auto_enabled := -1

var ride := AudioRideModel.new()
var ambience := AudioAmbience.new()
var sirens := AudioSirenBank.new(MAX_SIREN_VOICES)
var shots := AudioVoicePool.new(MAX_ONESHOT_VOICES)
var music := AudioMusic.new()
var cars := AudioNearestPool.new(MAX_CAR_VOICES, AudioTraffic.CAR_RADIUS)
var bikes := AudioNearestPool.new(MAX_BIKE_VOICES, AudioTraffic.BIKE_RADIUS)
## Microseconds spent in the last _process / the running average.
var last_process_usec := 0
var avg_process_usec := 0.0

var _host: Node
var _bound := false
var _bike: Node3D
var _vfx: Node
var _feedback: Node
var _native_active := false
var _native_ducked := false
var _own_state := VfxBikeState.new()
var _loops: Array[AudioStreamPlayer] = []
var _loop_id: Array[StringName] = []
var _loop_on: Array[bool] = []
var _loop_gain := PackedFloat32Array()
var _loop_pitch := PackedFloat32Array()
var _shot_players: Array[AudioStreamPlayer] = []
var _siren_players: Array[AudioStreamPlayer3D] = []
var _siren_mode := PackedInt32Array()
var _siren_nodes: Array[Node3D] = []
var _siren_unit := PackedInt32Array()
var _police_by_id := {}
var _quieted := {}                 # instance id of a police node whose built-in siren was silenced
var _rescan_t := 0.0
var _siren_t := 0.0
var _grind_bike := 0
var _grind_tries := 0
var _queued_shots: Array[Array] = []
var _clock := 0.0
var _music_players: Array[AudioStreamPlayer] = []
var _music_on: Array[bool] = []
var _music_gain := PackedFloat32Array()
var _pursuit: Node
var _sim_host: Node
var _heat := 0
var _heat_t := 0.0
var _siren_near := 0.0
var _car_players: Array[AudioStreamPlayer3D] = []
var _car_nodes: Array[Node3D] = []
var _car_type := PackedInt32Array()
var _bike_players: Array[AudioStreamPlayer3D] = []
var _bike_nodes: Array[Node3D] = []
var _bike_kind := PackedInt32Array()
var _scan_t := 0.0
var _scan_active := false
var _scan_list: Array[Node] = []
var _scan_i := 0
var _scan_cands: Array = []            # untyped: a candidate may be freed while a scan is spread over frames
var _car_live: Array[bool] = []
var _bike_live: Array[bool] = []
var _scan_ear := Vector3.ZERO
var _traffic_t := 0.0
var _traffic_live := false
var _traffic_dirty := false
var _follow_flip := false


# ------------------------------------------------------------- static API ---

## False where nothing may sound: headless display, Dummy audio driver,
## dedicated server, or `-- --no-audio`. (`-- --force-audio` / force_enabled
## build the players regardless: integration tests under the Dummy driver.)
static func is_enabled() -> bool:
	if force_enabled:
		return true
	if _auto_enabled < 0:
		var args := OS.get_cmdline_user_args()
		var off := DisplayServer.get_name() == "headless" or OS.has_feature("dedicated_server") \
				or AudioServer.get_driver_name() == "Dummy" or args.has("--no-audio")
		_auto_enabled = 1 if (args.has("--force-audio") or not off) else 0
	return _auto_enabled == 1


## Creates the director once (under the scene root, so it outlives map
## changes) and binds it to `host` - a MapSession or any node of the running
## map. Safe to call again for every new map. Returns null when audio is off.
static func install(host: Node = null) -> GameAudio:
	if not is_enabled():
		return null
	var a := _ensure()
	if a != null and host != null:
		a.bind(host)
	return a


## The director, or null (audio off / nothing asked for a sound yet).
static func instance() -> GameAudio:
	return _inst if is_instance_valid(_inst) else null


## Menu feedback: &"move", &"accept", &"back", &"deny", &"purchase".
## Works before any map exists and while the tree is paused.
static func ui(kind: StringName, volume: float = 1.0) -> void:
	if not UI_SOUNDS.has(kind) or not is_enabled():
		return
	var a := _ensure()
	if a != null:
		a.play_oneshot(UI_SOUNDS[kind], UI_LEVEL * volume, 1.0, UI_PRIORITY, true)


## Ambient bed: &"city", &"suburb", &"open" or &"none". A map picks its own
## on install(); menus can override (e.g. &"none" on the title screen).
static func set_ambience(place: StringName) -> void:
	if is_enabled():
		var a := _ensure()
		if a != null:
			a.ambience.set_place(place)
			AudioBank.prebuild(a.ambience.wanted_ids())


## Music: &"menu", &"ride", &"pursuit", &"none" (silence) or &"auto" (the
## default: menu with no map running, ride in a map, pursuit while wanted).
## Works with no map loaded and while paused; tracks cross-fade.
static func set_music(state: StringName) -> void:
	if is_enabled():
		var a := _ensure()
		if a != null:
			a.music.set_request(state)


## The music state in effect (&"none" when audio is off).
static func get_music() -> StringName:
	var a := instance()
	return a.music.state if a != null else AudioMusic.NONE


## Same, from a map id (tokyo -> city, oran_park -> suburb, others -> open).
static func set_map(map_id: StringName) -> void:
	set_ambience(AudioAmbience.place_for_map(map_id))


## Mutes / unmutes everything (the Master bus).
static func set_muted(muted: bool) -> void:
	AudioBuses.set_mute(AudioBuses.MASTER, muted)


static func is_muted() -> bool:
	return AudioBuses.is_muted(AudioBuses.MASTER)


## Linear 0..1 volume of &"Master", &"Music", &"SFX" or &"Ambience".
static func set_bus_volume(bus: StringName, linear: float) -> void:
	AudioBuses.set_volume(bus, linear)


static func get_bus_volume(bus: StringName) -> float:
	return AudioBuses.get_volume(bus)


static func _ensure() -> GameAudio:
	if is_instance_valid(_inst):
		return _inst
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or tree.root == null:
		return null
	AudioBuses.ensure()
	_inst = GameAudio.new()
	_inst.name = "GameAudio"
	# Deferred: install() is usually called from a _ready(), while the tree is busy.
	tree.root.add_child.call_deferred(_inst)
	return _inst


# --------------------------------------------------------------- instance ---

func _init() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	add_to_group(GROUP)
	for arg: String in OS.get_cmdline_user_args():
		if arg == "--bike-audio=samples":
			bike_voice = BikeVoice.SAMPLES
		elif arg == "--bike-audio=native":
			bike_voice = BikeVoice.NATIVE
	for i: int in MAX_LOOP_VOICES:
		var p := AudioStreamPlayer.new()
		p.name = "Loop%d" % i
		p.bus = AudioBuses.AMBIENCE if i >= AMBIENCE_BASE else AudioBuses.SFX
		p.volume_linear = 0.0
		add_child(p)
		_loops.append(p)
		_loop_id.append(&"")
		_loop_on.append(false)
	_loop_gain.resize(MAX_LOOP_VOICES)
	_loop_pitch.resize(MAX_LOOP_VOICES)
	for i: int in MAX_ONESHOT_VOICES:
		var p := AudioStreamPlayer.new()
		p.name = "Shot%d" % i
		p.bus = AudioBuses.SFX
		add_child(p)
		_shot_players.append(p)
	for i: int in MAX_SIREN_VOICES:
		var p := AudioStreamPlayer3D.new()
		p.name = "Siren%d" % i
		p.bus = AudioBuses.SFX
		p.unit_size = SIREN_UNIT_SIZE
		p.max_distance = sirens.max_distance
		p.volume_db = SIREN_DB
		p.attenuation_filter_cutoff_hz = 6000.0
		p.doppler_tracking = AudioStreamPlayer3D.DOPPLER_TRACKING_DISABLED
		add_child(p)
		_siren_players.append(p)
		_siren_nodes.append(null)
	_siren_mode.resize(MAX_SIREN_VOICES)
	_siren_unit.resize(MAX_SIREN_VOICES)
	for i: int in MAX_SIREN_VOICES:
		_siren_mode[i] = -1
		_siren_unit[i] = AudioSirenBank.NO_UNIT
	for i: int in MAX_MUSIC_VOICES:
		var p := AudioStreamPlayer.new()
		p.name = "Music%d" % i
		p.bus = AudioBuses.MUSIC
		p.volume_linear = 0.0
		add_child(p)
		_music_players.append(p)
		_music_on.append(false)
	_music_gain.resize(MAX_MUSIC_VOICES)
	for i: int in MAX_CAR_VOICES:
		_car_players.append(_positional("Car%d" % i, AudioTraffic.CAR_UNIT_SIZE, AudioTraffic.CAR_RADIUS, AudioTraffic.CAR_DB))
		_car_nodes.append(null)
		_car_live.append(false)
	_car_type.resize(MAX_CAR_VOICES)
	for i: int in MAX_BIKE_VOICES:
		_bike_players.append(_positional("Bike%d" % i, AudioTraffic.BIKE_UNIT_SIZE, AudioTraffic.BIKE_RADIUS, AudioTraffic.BIKE_DB))
		_bike_nodes.append(null)
		_bike_live.append(false)
	_bike_kind.resize(MAX_BIKE_VOICES)


# A pooled positional voice on the SFX bus: inverse distance from `unit`
# metres, linear fade to silence at `radius`, low-pass closing with distance.
func _positional(p_name: String, unit: float, radius: float, db: float) -> AudioStreamPlayer3D:
	var p := AudioStreamPlayer3D.new()
	p.name = p_name
	p.bus = AudioBuses.SFX
	p.attenuation_model = AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE
	p.unit_size = unit
	p.max_distance = radius
	p.max_db = 0.0
	p.volume_db = db
	p.attenuation_filter_cutoff_hz = AudioTraffic.FILTER_CUTOFF_HZ
	p.doppler_tracking = AudioStreamPlayer3D.DOPPLER_TRACKING_DISABLED     # done by hand (AudioTraffic.doppler)
	add_child(p)
	return p


func _ready() -> void:
	AudioBank.prebuild(AudioBank.UI_IDS)
	_check_music_bus()
	if music.enabled and not _bound:
		AudioBank.prebuild([AudioMusic.TRACK_IDS[0]])      # the menu loop, on a worker
	for q: Array in _queued_shots:
		play_oneshot(q[0], q[1], q[2], q[3], true)
	_queued_shots.clear()


## Points the director at a running map: `host` is a MapSession (its `vfx`,
## `feedback` and `map_def` are used when present) or any other node; the bike
## is whatever sits in group "player_bike".
func bind(host: Node) -> void:
	_host = host
	_bound = true
	_bike = null
	_vfx = null
	_feedback = null
	_native_active = false
	_rescan_t = 0.0
	_pursuit = null
	_sim_host = null
	_heat = 0
	AudioBank.prebuild(AudioBank.RIDE_IDS)
	AudioBank.prebuild([AudioTraffic.CAR_ID])
	_check_music_bus()
	if music.enabled:
		AudioBank.prebuild([AudioMusic.TRACK_IDS[1], AudioMusic.TRACK_IDS[2]])
	var def: Variant = host.get(&"map_def")
	var map_id: StringName = &""
	if def is Object and def.get(&"id") != null:
		map_id = def.get(&"id")
	ambience.set_place(AudioAmbience.place_for_map(map_id))
	AudioBank.prebuild(ambience.wanted_ids())


func get_host() -> Node:
	return _host if is_instance_valid(_host) else null


## True while the native synth (not the sample loops) voices the bike.
func is_native_bike_voice() -> bool:
	return _native_active


## Plays a one-shot from the pool. Returns false when it was dropped (pool
## full of more important sounds, or the buffer is not built yet).
func play_oneshot(id: StringName, gain: float, pitch: float = 1.0, priority: int = 50, wait_for_build: bool = false) -> bool:
	if not is_inside_tree():
		_queued_shots.append([id, gain, pitch, priority])
		return true
	var stream := AudioBank.fetch(id) if wait_for_build else AudioBank.peek(id)
	if stream == null:
		return false
	pitch = clampf(pitch, 0.25, 4.0)
	var slot := shots.acquire(id, priority, stream.get_length() / pitch, _clock)
	if slot < 0:
		return false
	var p := _shot_players[slot]
	p.stream = stream
	p.volume_linear = clampf(gain, 0.0, 1.0)
	p.pitch_scale = pitch
	p.play()
	return true


func get_stats() -> Dictionary:
	var loops := 0
	for on: bool in _loop_on:
		if on:
			loops += 1
	return {
		"loops": loops, "oneshots": shots.active(_clock), "sirens": sirens.active(),
		"cars": cars.active(), "bikes": bikes.active(), "music": music.state, "music_duck_db": music.duck_db, "heat": _heat,
		"players": _loops.size() + _shot_players.size() + _siren_players.size() + _music_players.size() + _car_players.size() + _bike_players.size(),
		"native_bike_voice": _native_active, "place": ambience.place,
		"process_usec": last_process_usec, "process_usec_avg": avg_process_usec,
	}


func _process(delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	advance(delta)
	last_process_usec = Time.get_ticks_usec() - t0
	avg_process_usec += (last_process_usec - avg_process_usec) * 0.02


## One frame of the director (also what _process runs).
func advance(delta: float) -> void:
	_clock += delta
	var paused := get_tree().paused
	_rescan_t -= delta
	if _rescan_t <= 0.0:
		_rescan_t = 0.5
		_rescan()
	if _native_active and paused != _native_ducked and is_instance_valid(_feedback):
		# The native synth holds its last state while the bike is paused: duck it.
		_native_ducked = paused
		_feedback.set(&"volume", 0.0 if paused else 1.0)

	# ---- bike. The model runs whoever voices the bike (the music ducks under
	# its load and events); its loops only sound when the samples are the voice.
	var samples := not _native_active and bike_voice != BikeVoice.NATIVE
	if _bike != null and not paused:
		var s := _state()
		var throttle := 0.0
		if s.valid and _bike.has_method(&"get_throttle"):
			throttle = _bike.call(&"get_throttle")
		ride.step(s, throttle, delta)
		for e: Array in ride.events:
			if samples:
				play_oneshot(e[0], float(e[1]) * SHOT_LEVEL, e[2], e[3])
			if e[0] == &"crash_clatter":
				music.hit(1.0, 0.8)
			elif e[0] == &"land_hard":
				music.hit(0.5, 0.25)
	else:
		ride.silence(delta)
	ride.events.clear()
	if samples:
		for i: int in AudioRideModel.LAYER_COUNT:
			_apply(i, ride.ids[i], ride.gains[i], ride.pitches[i])
	else:
		for i: int in AudioRideModel.LAYER_COUNT:
			_apply(i, ride.ids[i], 0.0, 1.0)

	# ---- music
	_heat_t -= delta
	if _heat_t <= 0.0:
		_heat_t = 0.25
		_heat = _read_heat()
	var track := AudioMusic.STATES.find(music.state)
	if track >= 0 and _music_players[track].stream == null:
		_music_players[track].stream = AudioBank.peek(AudioMusic.TRACK_IDS[track])
		music.set_ready(track, _music_players[track].stream != null)
	music.step(delta, _bound, _heat, ride.motor_load, _siren_near, paused)
	for i: int in MAX_MUSIC_VOICES:
		_apply_music(i, music.gains[i])

	# ---- ambience
	# The bed gives way to the wind as the bike gets fast (it is masked anyway).
	ambience.duck = 0.5 if paused else 1.0 - 0.4 * ride.wind_intensity
	ambience.step(delta)
	for i: int in AudioAmbience.LAYER_COUNT:
		_apply(AMBIENCE_BASE + i, ambience.ids[i], ambience.gains[i] * AMBIENCE_TRIM, 1.0)

	# ---- sirens
	_siren_t -= delta
	if _siren_t <= 0.0:
		_siren_t = 0.12
		_update_sirens(paused)
	for slot: int in MAX_SIREN_VOICES:
		var n := _siren_nodes[slot]
		if n != null:
			if is_instance_valid(n):
				_siren_players[slot].global_position = n.global_position
			else:
				_siren_nodes[slot] = null

	# ---- traffic and other riders
	_advance_traffic(delta, paused)


func _apply_music(i: int, gain: float) -> void:
	var p := _music_players[i]
	if gain < (STOP_GAIN if _music_on[i] else START_GAIN) or p.stream == null:
		if _music_on[i]:
			p.stop()
			_music_on[i] = false
		return
	if not _music_on[i]:
		p.volume_linear = gain
		p.play()                                      # a track that comes back starts from its top
		_music_on[i] = true
		_music_gain[i] = gain
		return
	if absf(gain - _music_gain[i]) > 0.01 * maxf(gain, 0.02):
		p.volume_linear = gain
		_music_gain[i] = gain


# The Music bus is the player's slider: at zero / muted nothing is built or played.
func _check_music_bus() -> void:
	var i := AudioServer.get_bus_index(AudioBuses.MUSIC)
	music.enabled = i >= 0 and not AudioServer.is_bus_mute(i) and AudioServer.get_bus_volume_db(i) > -59.0


# The rider's heat level, main-thread sources only: the PursuitClient's view
# (single player and online), else the sim host's HeatMirror. Never host.sim.
func _read_heat() -> int:
	if not _bound:
		return 0
	if _pursuit != null and is_instance_valid(_pursuit):
		var v: Variant = _pursuit.call(&"get_pursuit_view")
		if v is Dictionary:
			return int((v as Dictionary).get(&"heat", 0))
	elif _sim_host != null and is_instance_valid(_sim_host):
		var mirror: Variant = _sim_host.get(&"mirror")
		if mirror is Object:
			var view: Variant = (mirror as Object).get(&"view")
			if view is Dictionary:
				return int((view as Dictionary).get(&"heat", 0))
	return 0


func _apply(i: int, id: StringName, gain: float, pitch: float) -> void:
	var p := _loops[i]
	if id == &"" or gain < (STOP_GAIN if _loop_on[i] else START_GAIN):
		if _loop_on[i]:
			p.stop()
			_loop_on[i] = false
		return
	if _loop_id[i] != id:
		var stream := AudioBank.peek(id)
		if stream == null:
			return                                    # still being built: stay quiet
		if _loop_on[i]:
			p.stop()
			_loop_on[i] = false
		p.stream = stream
		_loop_id[i] = id
	pitch = clampf(pitch, 0.1, 4.0)
	if not _loop_on[i]:
		p.volume_linear = gain
		p.pitch_scale = pitch
		p.play(randf() * p.stream.get_length())           # loops never start in step
		_loop_on[i] = true
		_loop_gain[i] = gain
		_loop_pitch[i] = pitch
		return
	if absf(gain - _loop_gain[i]) > 0.012 * maxf(gain, 0.02):
		p.volume_linear = gain
		_loop_gain[i] = gain
	if absf(pitch - _loop_pitch[i]) > 0.004:
		p.pitch_scale = pitch
		_loop_pitch[i] = pitch


func _state() -> VfxBikeState:
	# The VFX director already unpacked this physics frame's telemetry.
	if _vfx != null and is_instance_valid(_vfx):
		var s: VfxBikeState = _vfx.get(&"state")
		if s != null and s.valid:
			return s
	_own_state.read(_bike, VfxSurface.ALWAYS_WET_MASK)
	return _own_state


# Twice a second: find the bike, the VFX director, the native synth, the grind
# players; re-read the powertrain (the garage can swap it at any time).
func _rescan() -> void:
	if _bound and not is_instance_valid(_host):
		# The map is gone (back to a menu): bike voices fade, the bed goes quiet.
		_bound = false
		_host = null
		_bike = null
		_vfx = null
		_feedback = null
		_pursuit = null
		_sim_host = null
		_heat = 0
		_native_active = false
		ambience.set_place(AudioAmbience.NONE)
	_check_music_bus()
	if not _bound:
		return
	if _pursuit == null or not is_instance_valid(_pursuit):
		var pc := get_tree().get_first_node_in_group(GROUP_PURSUIT)
		_pursuit = pc if pc != null and pc.has_method(&"get_pursuit_view") else null
		if _pursuit == null and (_sim_host == null or not is_instance_valid(_sim_host)):
			_sim_host = get_tree().get_first_node_in_group(GROUP_SIM_HOST)
	if _bike == null or not is_instance_valid(_bike):
		_bike = get_tree().get_first_node_in_group(GROUP_BIKE) as Node3D
	if _bike == null:
		return
	if _vfx == null or not is_instance_valid(_vfx):
		var v: Variant = _host.get(&"vfx")
		_vfx = v if v is Node else null
	if _feedback == null or not is_instance_valid(_feedback):
		var f: Variant = _host.get(&"feedback")
		_feedback = f if f is Node else _host.get_node_or_null(^"Feedback")
	var native_on := false
	if _feedback != null and _feedback.get(&"audio_enabled") != null:
		if bike_voice == BikeVoice.SAMPLES:
			_feedback.set(&"audio_enabled", false)
		native_on = _feedback.get(&"audio_enabled") == true
		_to_sfx(_feedback)
	_native_active = native_on
	if _bike.has_method(&"get_spec"):
		var spec: Variant = _bike.call(&"get_spec")
		if spec is Dictionary:
			ride.set_spec(spec)
	# Grind loop / clank players are created on the default bus: send them to SFX.
	if _grind_bike != _bike.get_instance_id():
		_grind_bike = _bike.get_instance_id()
		_grind_tries = 8
	if _grind_tries > 0:
		_grind_tries -= 1
		var fx := _bike.find_child("GrindFx", true, false)
		if fx != null:
			_to_sfx(fx)
			_grind_tries = 0


# Direct AudioStreamPlayer children still on the default bus move to SFX, so
# the SFX volume slider covers them.
static func _to_sfx(node: Node) -> void:
	for c: Node in node.get_children():
		var p := c as AudioStreamPlayer
		if p != null and p.bus == AudioBuses.MASTER:
			p.bus = AudioBuses.SFX


func _listener_position() -> Vector3:
	var cam := get_viewport().get_camera_3d()
	if cam != null:
		return cam.global_position
	if _bike != null and is_instance_valid(_bike):
		return _bike.global_position
	return Vector3.ZERO


func _update_sirens(paused: bool) -> void:
	sirens.begin()
	_police_by_id.clear()
	if not paused and _bound:
		var ear := _listener_position()
		for n: Node in get_tree().get_nodes_in_group(GROUP_POLICE):
			var unit := n as Node3D
			if unit == null:
				continue
			var flags: Variant = unit.get(&"flags")
			if typeof(flags) != TYPE_INT or (int(flags) & NF_SIREN) == 0:
				continue
			var unit_id := int(unit.get(&"entity_id")) if unit.get(&"entity_id") != null else int(unit.get_instance_id() & 0x3fffffff)
			sirens.add_source(unit_id, unit.global_position, ear, unit.get(&"npc_type") == NPC_POLICE_BIKE)
			_police_by_id[unit_id] = unit
			_quiet_builtin_siren(unit)
	sirens.commit()
	var nearest := INF
	if sirens.active() > 0:
		var ear2 := _listener_position()
		for slot: int in MAX_SIREN_VOICES:
			if sirens.slot_unit[slot] != AudioSirenBank.NO_UNIT:
				nearest = minf(nearest, sirens.slot_pos[slot].distance_to(ear2))
	_siren_near = clampf((SIREN_DUCK_FAR - nearest) / (SIREN_DUCK_FAR - SIREN_DUCK_NEAR), 0.0, 1.0)
	for slot: int in MAX_SIREN_VOICES:
		var p := _siren_players[slot]
		var unit_id := sirens.slot_unit[slot]
		if unit_id == AudioSirenBank.NO_UNIT:
			if _siren_unit[slot] != AudioSirenBank.NO_UNIT:
				p.stop()
				_siren_unit[slot] = AudioSirenBank.NO_UNIT
				_siren_nodes[slot] = null
			continue
		var mode := sirens.slot_mode[slot]
		var stream := AudioBank.peek(AudioSirenBank.MODE_IDS[mode])
		if stream == null:
			continue
		_siren_nodes[slot] = _police_by_id.get(unit_id)
		p.global_position = sirens.slot_pos[slot]
		if _siren_unit[slot] != unit_id or _siren_mode[slot] != mode or not p.playing:
			p.stream = stream
			# Each unit starts at its own point of the sweep: no phase-locked chorus.
			p.play(fposmod(unit_id * 0.37, stream.get_length()))
			_siren_unit[slot] = unit_id
			_siren_mode[slot] = mode


# The NPC visual carries its own two-tone player on the default bus; this
# director voices sirens instead (SFX bus, nearest-first, capped), so that
# one is turned right down rather than heard twice.
func _quiet_builtin_siren(unit: Node3D) -> void:
	var key := unit.get_instance_id()
	if _quieted.has(key):
		return
	var found := false
	for c: Node in unit.find_children("*", "AudioStreamPlayer3D", true, false):
		(c as AudioStreamPlayer3D).volume_db = -80.0
		found = true
	if found:
		_quieted[key] = true
		if _quieted.size() > 512:
			_quieted.clear()


# ------------------------------------------------- traffic / other riders ---

# Positional loops for the nearest traffic cars and other players' bikes.
# Who holds a voice is decided SCAN_INTERVAL apart; the cars (there can be
# hundreds) are looked at SCAN_PER_FRAME per frame, so a scan never costs
# more than ~10 us in one frame. Voices follow their node at 30 Hz; gain /
# pitch / doppler are refreshed at 15 Hz.
func _advance_traffic(delta: float, paused: bool) -> void:
	if paused or not _bound:
		if _traffic_dirty:
			_stop_traffic()
		return
	_scan_t -= delta
	if _scan_t <= 0.0 and not _scan_active:
		_scan_t = SCAN_INTERVAL
		_scan_ear = _listener_position()
		_scan_bikes()
		_scan_list = get_tree().get_nodes_in_group(AudioTraffic.GROUP_CARS)
		_scan_i = 0
		_scan_cands.clear()
		cars.begin()
		_scan_active = true
		_traffic_dirty = true
	if _scan_active:
		_scan_cars()
	if not _traffic_live:
		return
	# 30 Hz is plenty for panning: cars on one frame, bikes on the next
	_follow_flip = not _follow_flip
	if _follow_flip:
		_follow(_car_players, _car_nodes, _car_live)
	else:
		_follow(_bike_players, _bike_nodes, _bike_live)
	_traffic_t -= delta
	if _traffic_t <= 0.0:
		_traffic_t = TRAFFIC_PARAM_INTERVAL
		_update_traffic_params()


func _stop_traffic() -> void:
	_traffic_dirty = false
	_traffic_live = false
	_scan_t = 0.0
	_scan_active = false
	_scan_list = []
	_scan_cands.clear()
	cars.clear()
	bikes.clear()
	for slot: int in MAX_CAR_VOICES:
		_car_players[slot].stop()
		_car_nodes[slot] = null
		_car_live[slot] = false
	for slot: int in MAX_BIKE_VOICES:
		_bike_players[slot].stop()
		_bike_nodes[slot] = null
		_bike_live[slot] = false


static func _source_id(n: Node) -> int:
	var id: Variant = n.get(&"entity_id")
	return int(id) if typeof(id) == TYPE_INT and int(id) != 0 else int(n.get_instance_id() & 0x3fffffff)


func _scan_cars() -> void:
	var end := mini(_scan_i + SCAN_PER_FRAME, _scan_list.size())
	var reach := AudioTraffic.CAR_RADIUS * 1.1
	var reach2 := reach * reach
	while _scan_i < end:
		var o: Variant = _scan_list[_scan_i]
		_scan_i += 1
		if not is_instance_valid(o):
			continue
		var n := o as Node3D
		if n == null or not n.visible or not n.is_inside_tree():
			continue
		var d2 := n.global_position.distance_squared_to(_scan_ear)
		if d2 > reach2:
			continue
		var t: Variant = n.get(&"npc_type")
		if typeof(t) != TYPE_INT or not AudioTraffic.is_car_type(t):
			continue
		if cars.add(_source_id(n), sqrt(d2), _scan_cands.size()):
			_scan_cands.append(n)
	if _scan_i < _scan_list.size():
		return
	_scan_active = false
	cars.commit()
	var stream := AudioBank.peek(AudioTraffic.CAR_ID)
	for slot: int in MAX_CAR_VOICES:
		var p := _car_players[slot]
		var cand: Variant = _scan_cands[cars.slot_user[slot]] if cars.slot_id[slot] != AudioNearestPool.NO_ID else null
		if stream == null or not is_instance_valid(cand):     # free slot, or the car went away during the scan
			if p.playing:
				p.stop()
			_car_nodes[slot] = null
			_car_live[slot] = false
			continue
		var n: Node3D = cand
		_car_nodes[slot] = n
		_car_live[slot] = true
		if cars.slot_new[slot] or not p.playing:
			var t: Variant = n.get(&"npc_type")
			_car_type[slot] = int(t) if typeof(t) == TYPE_INT else 0
			p.stream = stream
			p.global_position = n.global_position
			_set_car(slot, n, 1.0)
			# each car starts at its own point of the loop: no phase-locked chorus
			p.play(fposmod(cars.slot_id[slot] * 0.37, stream.get_length()))
			_traffic_live = true
	_scan_list = []
	_scan_cands.clear()


func _scan_bikes() -> void:
	bikes.begin()
	var found: Array[Node3D] = []
	for o: Node in get_tree().get_nodes_in_group(AudioTraffic.GROUP_BIKES):
		var n := o as Node3D
		if n == null or not n.visible or n == _bike:
			continue
		if bikes.add(_source_id(n), n.global_position.distance_to(_scan_ear), found.size()):
			found.append(n)
	bikes.commit()
	for slot: int in MAX_BIKE_VOICES:
		var p := _bike_players[slot]
		if bikes.slot_id[slot] == AudioNearestPool.NO_ID:
			if p.playing:
				p.stop()
			_bike_nodes[slot] = null
			_bike_live[slot] = false
			continue
		var n := found[bikes.slot_user[slot]]
		_bike_nodes[slot] = n
		_bike_live[slot] = true
		if bikes.slot_new[slot] or not p.playing:
			var kind := AudioRideModel.KIND_MID
			if n.has_method(&"get_spec"):
				var spec: Variant = n.call(&"get_spec")
				if spec is Dictionary:
					kind = AudioRideModel.kind_for_spec(spec)
			var stream := AudioBank.peek(AudioRideModel.MOTOR_IDS[kind])
			if stream == null:
				continue
			_bike_kind[slot] = kind
			p.stream = stream
			p.global_position = n.global_position
			_set_bike(slot, n, 1.0)
			p.play(fposmod(bikes.slot_id[slot] * 0.37, stream.get_length()))
			_traffic_live = true


# (A freed node compares equal to null: the `live` flags, not the references,
# say which slots are in use.)
func _follow(players: Array[AudioStreamPlayer3D], nodes: Array[Node3D], live: Array[bool]) -> void:
	for slot: int in live.size():
		if not live[slot]:
			continue
		if is_instance_valid(nodes[slot]):
			players[slot].global_position = nodes[slot].global_position
		else:
			live[slot] = false
			nodes[slot] = null
			players[slot].stop()


func _update_traffic_params() -> void:
	var ear := _listener_position()
	var ear_vel := Vector3.ZERO
	if _bike != null and is_instance_valid(_bike):
		var v: Variant = _bike.get(&"linear_velocity")
		if v is Vector3:
			ear_vel = v
	var any := false
	for slot: int in MAX_CAR_VOICES:
		if _car_live[slot] and is_instance_valid(_car_nodes[slot]):
			var n := _car_nodes[slot]
			_set_car(slot, n, AudioTraffic.doppler(n.global_position, _velocity_of(n), ear, ear_vel))
			any = true
	for slot: int in MAX_BIKE_VOICES:
		if _bike_live[slot] and is_instance_valid(_bike_nodes[slot]):
			var n := _bike_nodes[slot]
			_set_bike(slot, n, AudioTraffic.doppler(n.global_position, _velocity_of(n), ear, ear_vel))
			any = true
	_traffic_live = any or _scan_active


static func _velocity_of(n: Node) -> Vector3:
	var v: Variant = n.get(&"linear_velocity")
	return v if v is Vector3 else Vector3.ZERO


func _set_car(slot: int, n: Node3D, doppler: float) -> void:
	var sp: Variant = n.get(&"speed")
	var speed: float = absf(sp) if (sp is float or sp is int) else _velocity_of(n).length()
	var p := _car_players[slot]
	p.volume_db = AudioTraffic.CAR_DB + linear_to_db(AudioTraffic.car_gain(speed))
	p.pitch_scale = AudioTraffic.car_pitch(speed, _car_type[slot]) * doppler


func _set_bike(slot: int, n: Node3D, doppler: float) -> void:
	var speed := _velocity_of(n).length()
	var th: Variant = n.get(&"throttle")
	var throttle: float = th if th is float else 0.5
	var p := _bike_players[slot]
	p.volume_db = AudioTraffic.BIKE_DB + linear_to_db(maxf(AudioTraffic.bike_gain(speed, throttle), 0.0001))
	p.pitch_scale = AudioTraffic.bike_pitch(speed, _bike_kind[slot]) * doppler

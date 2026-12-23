class_name GameAudio
extends Node
## The game's sound director. One call wires a map session:
##
##   GameAudio.install(session)      # MapSession does this; everything else is found by itself
##
## and menus need nothing but the static calls:
##
##   GameAudio.ui(&"accept")         # move / accept / back / deny / purchase
##   GameAudio.set_ambience(&"city") # city / suburb / open / none (a map sets its own)
##   GameAudio.set_muted(true)
##
## What it plays (all synthesised by AudioBank, see res://audio/README.md):
##   * bike loops driven by AudioRideModel from the VFX director's telemetry
##     snapshot: motor (per drive type), inverter whine, regen, tyre roll per
##     surface, skid, wind, chain;
##   * one-shots: landing, bottom-out, crash, UI;
##   * ambience beds per map with slow cross-fades (AudioAmbience);
##   * positional sirens for the nearest wailing police units (AudioSirenBank).
##
## Voice budget (hard caps): 12 looping + 4 one-shot non-positional players
## and 3 positional siren players = 19 AudioStreamPlayers, created once.
## Loops at zero level are stopped, so a quiet moment mixes nothing.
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

const UI_SOUNDS := {
	&"move": &"ui_move",
	&"accept": &"ui_accept",
	&"back": &"ui_back",
	&"deny": &"ui_deny",
	&"purchase": &"ui_purchase",
}
const UI_LEVEL := 0.55
const UI_PRIORITY := 100
const SHOT_LEVEL := 0.85
const SIREN_DB := -7.0
const START_GAIN := 0.004
const STOP_GAIN := 0.002
const AMBIENCE_BASE := AudioRideModel.LAYER_COUNT
const GROUP_BIKE := &"player_bike"
const GROUP_POLICE := &"police_units"       # NpcProxy.GROUP_POLICE
const NF_SIREN := 1 << 1                    # NetProtocol.NF_SIREN
const NPC_POLICE_BIKE := 6                  # NetProtocol.NPC_POLICE_BIKE

## Tests set this to build the players even under the headless driver.
static var force_enabled := false
static var bike_voice := BikeVoice.AUTO
static var _inst: GameAudio
static var _auto_enabled := -1

var ride := AudioRideModel.new()
var ambience := AudioAmbience.new()
var sirens := AudioSirenBank.new(MAX_SIREN_VOICES)
var shots := AudioVoicePool.new(MAX_ONESHOT_VOICES)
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
		p.unit_size = 14.0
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


func _ready() -> void:
	AudioBank.prebuild(AudioBank.UI_IDS)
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
	AudioBank.prebuild(AudioBank.RIDE_IDS)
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
		"players": _loops.size() + _shot_players.size() + _siren_players.size(),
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

	# ---- bike
	if _bike != null and not paused and not _native_active and bike_voice != BikeVoice.NATIVE:
		var s := _state()
		var throttle := 0.0
		if s.valid and _bike.has_method(&"get_throttle"):
			throttle = _bike.call(&"get_throttle")
		ride.step(s, throttle, delta)
		for e: Array in ride.events:
			play_oneshot(e[0], float(e[1]) * SHOT_LEVEL, e[2], e[3])
	else:
		ride.silence(delta)
	ride.events.clear()
	for i: int in AudioRideModel.LAYER_COUNT:
		_apply(i, ride.ids[i], ride.gains[i], ride.pitches[i])

	# ---- ambience
	ambience.duck = 0.5 if paused else 1.0
	ambience.step(delta)
	for i: int in AudioAmbience.LAYER_COUNT:
		_apply(AMBIENCE_BASE + i, ambience.ids[i], ambience.gains[i], 1.0)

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
		_native_active = false
		ambience.set_place(AudioAmbience.NONE)
	if not _bound:
		return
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
	if not _native_active and _bike.has_method(&"get_spec"):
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

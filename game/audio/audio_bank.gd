class_name AudioBank
extends RefCounted
## Every game sound, synthesised in code: nothing is downloaded or stored.
##
## Each id is a short mono 16 bit AudioStreamWAV (loops are seamless) built
## once and then only pitch-scaled / faded by the players - no per-frame
## sample generation anywhere. Buffers are built lazily per id:
##
##   AudioBank.prebuild(ids)   worker threads, returns at once (start-up)
##   AudioBank.peek(id)        the stream if it exists, else null (+ queues it)
##   AudioBank.fetch(id)       the stream, building it right now if needed
##   AudioBank.render(id)      the raw float samples (tests, preview tool)
##   AudioBank.samples_of(id)  the same, read back from a built stream
##
## ids() / SOUNDS are the effects; the three long music loops live in MUSIC
## (music_ids()) and go through the same peek / prebuild / fetch calls.
##
## All sounds are generic synthesis (sines, filtered noise, grains); the
## sirens are textbook wail / yelp / two-tone sweeps, not a recording or copy
## of any real force's unit.

const R_AMB := 8000
const R_LOW := 11025
const R_SIREN := 12000
const R_MID := 16000
const R_STD := 22050
const R_HIGH := 32000

## id -> [mix rate, looped, peak after normalisation, bus-independent description]
const SOUNDS := {
	# --- motor (loops, pitch = rpm)
	&"motor_hub": [R_STD, true, 0.85, "direct-drive hub: low hum, slot-harmonic buzz"],
	&"motor_mid": [R_STD, true, 0.85, "mid-drive: gear-mesh whine over the electrical tone"],
	&"motor_hv": [R_STD, true, 0.85, "high-voltage drive: bright beating inverter scream"],
	&"motor_regen": [R_STD, true, 0.85, "regen braking: hollow tremolo whirr"],
	&"motor_pwm": [R_HIGH, true, 0.8, "inverter switching whine (carrier + sidebands)"],
	# --- tyre roll (loops, pitch + level = speed)
	&"roll_asphalt": [R_MID, true, 0.8, "dry sealed road hiss"],
	&"roll_wet": [R_MID, true, 0.8, "wet road: bright spray hiss + wash"],
	&"roll_gravel": [R_MID, true, 0.85, "gravel crunch"],
	&"roll_dirt": [R_MID, true, 0.8, "hardpack rumble with sparse grit"],
	&"roll_mud": [R_MID, true, 0.8, "mud: low squelchy drag"],
	&"roll_sand": [R_MID, true, 0.75, "sand: soft low hiss"],
	&"roll_grass": [R_MID, true, 0.75, "grass swish"],
	&"roll_wood": [R_MID, true, 0.8, "timber boards: hollow knocks"],
	# --- skid (loops, level = slide speed)
	&"skid_squeal": [R_STD, true, 0.8, "rubber squeal on dry sealed surfaces"],
	&"skid_wet": [R_STD, true, 0.8, "wet slide: hiss, no squeal"],
	&"skid_scrabble": [R_STD, true, 0.85, "loose-surface scrabble"],
	# --- wind / chain (loops)
	&"wind": [R_AMB, true, 0.8, "wind noise by airspeed"],
	&"chain_rattle": [R_STD, true, 0.8, "chain slap / rattle"],
	# --- impacts (one-shots)
	&"land_thump": [R_STD, false, 0.9, "landing: tyre + suspension thump"],
	&"land_hard": [R_STD, false, 0.95, "hard landing: thump, clunk, rattle"],
	&"bottom_clunk": [R_STD, false, 0.8, "suspension bottom-out clunk"],
	&"crash_clatter": [R_STD, false, 0.95, "crash: body thud + metal clatter"],
	# --- UI (one-shots)
	&"ui_move": [R_STD, false, 0.5, "menu cursor tick"],
	&"ui_accept": [R_STD, false, 0.6, "confirm: rising two-note blip"],
	&"ui_back": [R_STD, false, 0.6, "back: falling two-note blip"],
	&"ui_deny": [R_STD, false, 0.4, "refused: low double buzz"],
	&"ui_purchase": [R_STD, false, 0.7, "purchase: bell arpeggio + coin shimmer"],
	# --- ambience (loops)
	&"amb_city_bed": [R_AMB, true, 0.7, "city: distant traffic rumble, road wash, faint hum"],
	&"amb_city_detail": [R_AMB, true, 0.6, "city: far pass-bys, a soft horn, crossing pips"],
	&"amb_suburb_bed": [R_AMB, true, 0.7, "suburb: wind in trees, very distant traffic"],
	&"amb_birds": [R_MID, true, 0.6, "suburb: sparse bird calls"],
	&"amb_cicadas": [R_MID, true, 0.6, "suburb: summer cicada drone"],
	# --- sirens (loops, generic)
	&"siren_wail": [R_SIREN, true, 0.8, "slow wail sweep"],
	&"siren_yelp": [R_SIREN, true, 0.8, "fast yelp sweep"],
	&"siren_hilo": [R_SIREN, true, 0.8, "two-tone hi-lo"],
	# --- other road users (positional loops, pitch + level = their speed)
	&"npc_car": [R_MID, true, 0.8, "traffic car: low engine hum + tyre roll"],
}

## The music loops (AudioMusicLib): long, so they are kept out of ids() /
## SOUNDS and built only when the Music bus is audible. Same layout as SOUNDS.
const MUSIC := {
	&"music_menu": [R_STD, true, 0.8, "menu: slow pad + sparse arp, A minor, 80 BPM, 24 s"],
	&"music_ride": [R_STD, true, 0.8, "ride: bass + arp + light drums, D minor, 110 BPM, 34.9 s"],
	&"music_pursuit": [R_STD, true, 0.8, "pursuit: driving 16th bass, four-on-the-floor, E minor, 140 BPM, 27.4 s"],
}

## What a ride needs straight away (ambience / sirens follow on demand).
const RIDE_IDS: Array[StringName] = [
	&"motor_hub", &"motor_mid", &"motor_hv", &"motor_regen", &"motor_pwm",
	&"roll_asphalt", &"roll_wet", &"roll_gravel", &"roll_dirt", &"roll_mud", &"roll_sand", &"roll_grass", &"roll_wood",
	&"skid_squeal", &"skid_wet", &"skid_scrabble", &"wind", &"chain_rattle",
	&"land_thump", &"land_hard", &"bottom_clunk", &"crash_clatter",
]
const UI_IDS: Array[StringName] = [&"ui_move", &"ui_accept", &"ui_back", &"ui_deny", &"ui_purchase"]

static var _streams := {}          # id -> AudioStreamWAV
static var _pending := {}          # id -> true while a worker builds it
static var _mutex := Mutex.new()
static var _build_usec := {}       # id -> microseconds spent synthesising


static func ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for id: StringName in SOUNDS:
		out.append(id)
	return out


static func music_ids() -> Array[StringName]:
	var out: Array[StringName] = []
	for id: StringName in MUSIC:
		out.append(id)
	return out


static func has(id: StringName) -> bool:
	return SOUNDS.has(id) or MUSIC.has(id)


static func _info(id: StringName) -> Array:
	return SOUNDS[id] if SOUNDS.has(id) else MUSIC.get(id, [])


static func rate_of(id: StringName) -> int:
	return int(_info(id)[0]) if has(id) else R_STD


static func is_loop(id: StringName) -> bool:
	return has(id) and bool(_info(id)[1])


static func peak_of(id: StringName) -> float:
	return float(_info(id)[2]) if has(id) else 0.0


## Bytes of sample data built so far: [sounds, music].
static func memory_bytes() -> Vector2i:
	var sfx := 0
	var music := 0
	_mutex.lock()
	for id: StringName in _streams:
		var size: int = (_streams[id] as AudioStreamWAV).data.size()
		if MUSIC.has(id):
			music += size
		else:
			sfx += size
	_mutex.unlock()
	return Vector2i(sfx, music)


## The samples of a built stream as floats (tests and the preview tool read
## the long music loops back instead of synthesising them twice). Empty when
## the stream does not exist yet.
static func samples_of(id: StringName) -> PackedFloat32Array:
	_mutex.lock()
	var s: AudioStreamWAV = _streams.get(id)
	_mutex.unlock()
	var out := PackedFloat32Array()
	if s == null:
		return out
	var data := s.data
	var n := data.size() / 2
	out.resize(n)
	for i: int in n:
		out[i] = data.decode_s16(i * 2) / 32767.0
	return out


## Non-blocking: the stream, or null while it is still being built (queued on
## a worker thread the first time it is asked for).
static func peek(id: StringName) -> AudioStreamWAV:
	_mutex.lock()
	var s: AudioStreamWAV = _streams.get(id)
	var queue := s == null and has(id) and not _pending.has(id)
	if queue:
		_pending[id] = true
	_mutex.unlock()
	if queue:
		WorkerThreadPool.add_task(_build.bind(id), false, "audio bank")
	return s


## Blocking: builds on the calling thread when missing (a few ms for the
## short UI sounds; use peek() for the long loops during play).
static func fetch(id: StringName) -> AudioStreamWAV:
	_mutex.lock()
	var s: AudioStreamWAV = _streams.get(id)
	_mutex.unlock()
	if s == null and has(id):
		_build(id)
		_mutex.lock()
		s = _streams.get(id)
		_mutex.unlock()
	return s


## Queues every missing id on the worker pool; returns at once.
static func prebuild(list: Array[StringName]) -> void:
	for id: StringName in list:
		peek(id)


## Builds every missing id in `list` across the worker pool and waits.
## Returns the wall-clock microseconds it took.
static func build_now(list: Array[StringName]) -> int:
	var todo: Array[StringName] = []
	_mutex.lock()
	for id: StringName in list:
		if has(id) and not _streams.has(id):
			todo.append(id)
	_mutex.unlock()
	if todo.is_empty():
		return 0
	var t0 := Time.get_ticks_usec()
	var group := WorkerThreadPool.add_group_task(func(i: int) -> void: _build(todo[i]), todo.size(), -1, true, "audio bank")
	WorkerThreadPool.wait_for_group_task_completion(group)
	return Time.get_ticks_usec() - t0


static func is_ready(list: Array[StringName]) -> bool:
	_mutex.lock()
	var ok := true
	for id: StringName in list:
		if not _streams.has(id):
			ok = false
			break
	_mutex.unlock()
	return ok


## Sum of the per-sound synthesis times so far (CPU microseconds, all threads).
static func total_build_usec() -> int:
	_mutex.lock()
	var sum := 0
	for id: StringName in _build_usec:
		sum += int(_build_usec[id])
	_mutex.unlock()
	return sum


static func build_usec_of(id: StringName) -> int:
	_mutex.lock()
	var v := int(_build_usec.get(id, 0))
	_mutex.unlock()
	return v


## Drops every built stream (tests: measure a cold build).
static func clear() -> void:
	_mutex.lock()
	_streams.clear()
	_pending.clear()
	_build_usec.clear()
	_mutex.unlock()


## Normalised float samples of `id` (DC removed, peak = SOUNDS[id][2]).
static func render(id: StringName) -> PackedFloat32Array:
	if not has(id):
		return PackedFloat32Array()
	var buf := _make(id)
	var fit := _fit(buf, peak_of(id))
	for i: int in buf.size():
		buf[i] = (buf[i] - fit.x) * fit.y
	return buf


static func _build(id: StringName) -> void:
	var t0 := Time.get_ticks_usec()
	var buf := _make(id)
	var fit := _fit(buf, peak_of(id))
	# Normalise and pack in one pass.
	var n := buf.size()
	var bytes := PackedByteArray()
	bytes.resize(n * 2)
	var dc := fit.x
	var k := fit.y * 32767.0
	for i: int in n:
		bytes.encode_s16(i * 2, int((buf[i] - dc) * k))
	var w := AudioStreamWAV.new()
	w.format = AudioStreamWAV.FORMAT_16_BITS
	w.mix_rate = rate_of(id)
	w.stereo = false
	w.data = bytes
	if is_loop(id):
		w.loop_mode = AudioStreamWAV.LOOP_FORWARD
		w.loop_begin = 0
		w.loop_end = n
	var dt := Time.get_ticks_usec() - t0
	_mutex.lock()
	_streams[id] = w
	_pending.erase(id)
	_build_usec[id] = dt
	_mutex.unlock()


static func _make(id: StringName) -> PackedFloat32Array:
	if MUSIC.has(id):
		return AudioMusicLib.make(id, rate_of(id))
	return AudioSynthLib.make(id, rate_of(id))


## (dc offset, scale) that centre `buf` and bring its peak to `peak_target`.
static func _fit(buf: PackedFloat32Array, peak_target: float) -> Vector2:
	var n := buf.size()
	if n == 0:
		return Vector2(0.0, 1.0)
	var sum := 0.0
	var lo := INF
	var hi := -INF
	for v: float in buf:
		sum += v
		if v < lo:
			lo = v
		if v > hi:
			hi = v
	var dc := sum / n
	return Vector2(dc, peak_target / maxf(maxf(hi - dc, dc - lo), 0.000001))

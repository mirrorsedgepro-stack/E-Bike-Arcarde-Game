extends SceneTree
## Renders every AudioBank sound and a 20 s simulated ride to WAV files, and
## prints numbers a reader can sanity-check without speakers.
##
##   godot --headless --path game -s res://audio/tools/render_audio_preview.gd
##   python3 game/audio/tools/spectro_summary.py build/audio_preview        # optional, needs numpy
##
## Output (build/ is git-ignored): build/audio_preview/
##   sounds/<id>.wav       each sound at its own rate (loops repeated to >= 2 s so a seam click would be audible)
##   motor_<kind>.wav      6 s full-throttle run-up then 2 s of regen, per drive type, through AudioRideModel
##   siren_pass.wav        a unit driving past: wail -> yelp -> wail with distance attenuation
##   ride_mix.wav          the 20 s ride below through AudioRideModel + AudioAmbience (what the SFX + Ambience buses get)
##   ride_mix_music.wav    the same with the music on top (AudioMusic: ride -> pursuit, ducking), bus defaults applied
##   ride_mix.csv          per-frame layer gains / pitches of that ride
##   stems/<layer>.wav     the same ride, one layer group per file (which layer carries the mix)
##   sounds/manifest.json  per sound: rate, loop, samples per period, highest pitch scale the game uses
##   motor_tracks.csv      speed / rpm / pitch scale every 0.25 s of the run-ups
##   motor_<kind>_load.wav steady speed: 2 s coasting, half throttle, full throttle, regen
##   balance.csv           steady scenarios: every source with its mix gain and pitch (loudness table)
##
## The offline mixer here is a plain linear-interpolating resampler: it shows
## levels, balance and spectra, not Godot's exact resampling or the limiter.

const OUT_RATE := 24000
const FPS := 60
const FRAME := OUT_RATE / FPS
const M := preload("res://audio/audio_ride_model.gd")

var _dir := ""
var _buffers := {}
var _tracks := ""


class Voice:
	var id: StringName = &""
	var pos := 0.0
	var gain := 0.0


func _initialize() -> void:
	_dir = ProjectSettings.globalize_path("res://").path_join("../build/audio_preview").simplify_path()
	DirAccess.make_dir_recursive_absolute(_dir.path_join("sounds"))
	print("AUDIO PREVIEW -> ", _dir)
	_render_sounds()
	_write_manifest()
	_tracks = "kind,phase,t,kmh,rpm,pitch\n"
	for kind: int in 3:
		_render_motor(kind)
		_render_motor_load(kind)
	_save_text("motor_tracks.csv", _tracks)
	_write_balance()
	_render_siren_pass()
	_render_ride()
	print("AUDIO PREVIEW: DONE")
	quit(0)


func _buf(id: StringName) -> PackedFloat32Array:
	if not _buffers.has(id):
		_buffers[id] = AudioBank.render(id)
	return _buffers[id]


# ------------------------------------------------------------------ stats ---

## [peak, rms, dc, rms-frequency Hz, zero crossings per second]. The
## "rms-frequency" sqrt(mean(x'^2)/mean(x^2)) * rate / TAU is the spectrum's
## second moment: a coarse brightness figure in the spirit of a centroid.
static func stats(buf: PackedFloat32Array, rate: int, from: int = 0, to: int = -1) -> Array:
	if to < 0:
		to = buf.size()
	var n := to - from
	if n < 2:
		return [0.0, 0.0, 0.0, 0.0, 0.0]
	var peak := 0.0
	var sum := 0.0
	var sq := 0.0
	var dsq := 0.0
	var zc := 0
	for i: int in range(from, to):
		var v := buf[i]
		peak = maxf(peak, absf(v))
		sum += v
		sq += v * v
		if i > from:
			var d := v - buf[i - 1]
			dsq += d * d
			if (v >= 0.0) != (buf[i - 1] >= 0.0):
				zc += 1
	var rms := sqrt(sq / n)
	var bright := 0.0
	if sq > 0.0:
		# exact for a sine: 2 sin(w/2) = sqrt(dsq/sq)
		bright = asin(clampf(sqrt(dsq / sq) * 0.5, 0.0, 1.0)) * 2.0 * rate / TAU
	return [peak, rms, sum / n, bright, float(zc) * rate / n]


func _write(path: String, buf: PackedFloat32Array, rate: int) -> void:
	var n := buf.size()
	var data := PackedByteArray()
	data.resize(n * 2)
	for i: int in n:
		data.encode_s16(i * 2, clampi(int(buf[i] * 32767.0), -32767, 32767))
	var w := AudioStreamWAV.new()
	w.format = AudioStreamWAV.FORMAT_16_BITS
	w.mix_rate = rate
	w.stereo = false
	w.data = data
	var err := w.save_to_wav(path)
	if err != OK:
		push_error("could not write %s (%d)" % [path, err])


func _line(label: String, buf: PackedFloat32Array, rate: int) -> void:
	var s := stats(buf, rate)
	var clipped := 0
	for v: float in buf:
		if absf(v) >= 0.999:
			clipped += 1
	print("  %-18s %6.2f s  peak %.3f  rms %.3f (%5.1f dB)  dc %+.4f  bright %5.0f Hz  zc %5.0f/s%s" % [
		label, float(buf.size()) / rate, s[0], s[1], linear_to_db(maxf(s[1], 0.00001)), s[2], s[3], s[4],
		"  CLIPPED x%d" % clipped if clipped > 0 else ""])


# ------------------------------------------------------------ single sounds ---

func _render_sounds() -> void:
	# The music loops are long: built in parallel on the worker pool and read back.
	var t0 := Time.get_ticks_msec()
	AudioBank.build_now(AudioBank.music_ids())
	var cpu := 0
	for id: StringName in AudioBank.music_ids():
		_buffers[id] = AudioBank.samples_of(id)
		cpu += AudioBank.build_usec_of(id)
	print("music: %d loops built in %d ms wall (%d ms of CPU on worker threads), %.2f MB of 16 bit mono" % [
		AudioBank.music_ids().size(), Time.get_ticks_msec() - t0, cpu / 1000, AudioBank.memory_bytes().y / 1048576.0])
	print("sounds (as stored):")
	for id: StringName in AudioBank.ids() + AudioBank.music_ids():
		var buf := _buf(id)
		var rate := AudioBank.rate_of(id)
		_line(String(id), buf, rate)
		var out := buf
		if AudioBank.is_loop(id):
			out = PackedFloat32Array()
			while out.size() < rate * 2:
				out.append_array(buf)
		_write(_dir.path_join("sounds/%s.wav" % id), out, rate)


# ------------------------------------------------------------------- mixer ---

# Adds one frame of `v` into `out` at `at`, ramping the gain from the voice's
# previous value to `gain`.
func _mix_loop(out: PackedFloat32Array, at: int, v: Voice, id: StringName, gain: float, pitch: float) -> void:
	if id != v.id:
		v.id = id
		v.pos = 0.0
		v.gain = 0.0
	if id == &"" or (gain <= 0.0 and v.gain <= 0.0):
		v.gain = gain
		return
	var buf := _buf(id)
	var n := buf.size()
	var step := pitch * AudioBank.rate_of(id) / OUT_RATE
	var g := v.gain
	var dg := (gain - g) / FRAME
	var pos := v.pos
	for k: int in FRAME:
		var i := int(pos)
		var frac := pos - i
		var a := buf[i]
		var b := buf[i + 1 if i + 1 < n else 0]
		out[at + k] += (a + (b - a) * frac) * g
		g += dg
		pos += step
		if pos >= n:
			pos -= n
	v.pos = pos
	v.gain = gain


func _mix_shot(out: PackedFloat32Array, at: int, id: StringName, gain: float, pitch: float) -> void:
	var buf := _buf(id)
	var n := buf.size()
	var step := pitch * AudioBank.rate_of(id) / OUT_RATE
	var pos := 0.0
	var k := at
	while pos < n - 1 and k < out.size():
		var i := int(pos)
		out[k] += (buf[i] + (buf[i + 1] - buf[i]) * (pos - i)) * gain
		pos += step
		k += 1


func _state(speed: float, surface: int, slip: float, power_kw: float) -> VfxBikeState:
	var s := VfxBikeState.new()
	s.valid = true
	s.speed = speed
	s.forward_speed = speed
	s.power_kw = power_kw
	for i: int in 2:
		s.grounded[i] = true
		s.surface[i] = surface
		s.spin[i] = speed / 0.34
		s.surface_speed[i] = speed
	s.spin[1] = (speed + slip) / 0.34
	s.surface_speed[1] = speed + slip
	return s


const SPECS := [
	{"power": {"drive": 0, "pack_voltage_nominal": 48.0, "motor_kv": 7.4, "gear_ratio": 1.0, "battery_amps_max": 30.0}},
	{"power": {"drive": 1, "pack_voltage_nominal": 60.0, "motor_kv": 76.0, "gear_ratio": 7.6, "battery_amps_max": 110.0}},
	{"power": {"drive": 1, "pack_voltage_nominal": 360.0, "motor_kv": 27.5, "gear_ratio": 10.2, "battery_amps_max": 160.0}},
]
const TOP_SPEED: PackedFloat32Array = [11.0, 19.0, 33.0]


# Motor layers only: run-up, then regen.
func _render_motor(kind: int) -> void:
	var m := AudioRideModel.new()
	m.set_spec(SPECS[kind])
	var frames := 8 * FPS
	var out := PackedFloat32Array()
	out.resize(frames * FRAME)
	var voices: Array[Voice] = [Voice.new(), Voice.new(), Voice.new()]
	print("motor_%s: run-up 0 -> %.0f km/h in 6 s at full throttle, then 2 s of regen" % [M.MOTOR_IDS[kind].trim_prefix("motor_"), TOP_SPEED[kind] * 3.6])
	for f: int in frames:
		var t := float(f) / FPS
		var speed := TOP_SPEED[kind] * (minf(t / 6.0, 1.0) if t < 6.0 else 1.0 - (t - 6.0) * 0.3)
		var s := _state(speed, 0, 0.0, m.peak_kw * 0.9 if t < 6.0 else -m.peak_kw * 0.2)
		m.step(s, 1.0 if t < 6.0 else 0.0, 1.0 / FPS)
		if f % 15 == 0:
			_tracks += "%s,%s,%.3f,%.2f,%.0f,%.4f\n" % [M.MOTOR_IDS[kind].trim_prefix("motor_"), "runup" if t < 6.0 else "regen", t, speed * 3.6,
					absf(s.spin[1]) * m.gear_ratio * 60.0 / TAU, m.pitches[M.L_MOTOR]]
		for layer: int in 3:
			_mix_loop(out, f * FRAME, voices[layer], m.ids[layer], m.gains[layer], m.pitches[layer])
		if f % FPS == FPS - 1:
			var st := stats(out, OUT_RATE, (f - FPS + 1) * FRAME, (f + 1) * FRAME)
			print("    t %d s  %5.1f km/h  pitch %.2f  motor %.2f pwm %.2f regen %.2f   rms %.3f  bright %5.0f Hz" % [
				int(t) + 1, speed * 3.6, m.pitches[M.L_MOTOR], m.gains[M.L_MOTOR], m.gains[M.L_PWM], m.gains[M.L_REGEN], st[1], st[3]])
	var path := "motor_%s.wav" % M.MOTOR_IDS[kind].trim_prefix("motor_")
	_line(path, out, OUT_RATE)
	_write(_dir.path_join(path), out, OUT_RATE)


func _save_text(file_name: String, text: String) -> void:
	var file := FileAccess.open(_dir.path_join(file_name), FileAccess.WRITE)
	if file != null:
		file.store_string(text)
		file.close()


static func _const(script: GDScript, key: String, fallback: float) -> float:
	return float(script.get_script_constant_map().get(key, fallback))


## Highest pitch scale the game plays `id` at (AudioRideModel's ranges): a
## loop's spectrum moves up by this factor.
static func pitch_max_of(id: StringName) -> float:
	var s := String(id)
	if s == "motor_pwm":
		return _const(M, "PWM_PITCH_MAX", 1.11)
	if s == "motor_regen":
		return _const(M, "MOTOR_PITCH_MAX", 2.5) * 0.9
	if s.begins_with("motor_"):
		return _const(M, "MOTOR_PITCH_MAX", 2.5)
	if s.begins_with("roll_"):
		return _const(M, "ROLL_PITCH_MAX", 1.77)
	if s.begins_with("skid_"):
		return 1.15
	if s == "wind":
		return 1.4
	if s == "chain_rattle":
		return 1.15
	if s.begins_with("land_"):
		return 1.2
	if s == "npc_car":
		return 1.6
	return 1.0


func _write_manifest() -> void:
	var d := {}
	for id: StringName in AudioBank.ids() + AudioBank.music_ids():
		d[String(id)] = {"rate": AudioBank.rate_of(id), "loop": AudioBank.is_loop(id), "samples": _buf(id).size(), "pitch_max": pitch_max_of(id)}
	_save_text("sounds/manifest.json", JSON.stringify(d, " "))


# Steady 60 % of top speed: coast, half throttle, full throttle, regen (2 s each).
func _render_motor_load(kind: int) -> void:
	var m := AudioRideModel.new()
	m.set_spec(SPECS[kind])
	var frames := 8 * FPS
	var out := PackedFloat32Array()
	out.resize(frames * FRAME)
	var voices: Array[Voice] = [Voice.new(), Voice.new(), Voice.new()]
	var speed := TOP_SPEED[kind] * 0.6
	for f: int in frames:
		var seg := f / (2 * FPS)
		var throttle: float = [0.0, 0.5, 1.0, 0.0][seg]
		var power: float = [0.0, 0.35, 0.95, -0.25][seg] * m.peak_kw
		m.step(_state(speed, 0, 0.0, power), throttle, 1.0 / FPS)
		for layer: int in 3:
			_mix_loop(out, f * FRAME, voices[layer], m.ids[layer], m.gains[layer], m.pitches[layer])
	_write(_dir.path_join("motor_%s_load.wav" % M.MOTOR_IDS[kind].trim_prefix("motor_")), out, OUT_RATE)


func _balance_ride(name: String, spec: int, kmh: float, throttle: float, power_frac: float, place: StringName) -> String:
	var m := AudioRideModel.new()
	m.set_spec(SPECS[spec])
	var s := _state(kmh / 3.6, 0, 0.0, power_frac * m.peak_kw)
	for i: int in 240:
		m.step(s, throttle, 1.0 / FPS)
	var rows := ""
	for i: int in M.LAYER_COUNT:
		if m.gains[i] > 0.0:
			rows += "%s,%s,%s,%.4f,%.4f\n" % [name, M.LAYER_NAMES[i], m.ids[i], m.gains[i], m.pitches[i]]
	rows += _balance_bed(name, place)
	return rows


func _balance_bed(name: String, place: StringName) -> String:
	var row: Array = AudioAmbience.PLACES[place]
	var rows := ""
	for k: int in [0, 2, 4]:
		if row[k] != &"":
			rows += "%s,%s,%s,%.4f,1.0\n" % [name, ["bed", "", "detail1", "", "detail2"][k], row[k], float(row[k + 1]) * _amb_trim()]
	return rows


func _amb_trim() -> float:
	return GameAudio.AMBIENCE_TRIM * AudioBuses.default_linear(AudioBuses.AMBIENCE)


func _write_balance() -> void:
	var t := "scenario,source,sound,gain,pitch\n"
	t += _balance_bed("parked city", &"city")
	t += _balance_bed("parked suburb", &"suburb")
	t += _balance_ride("mid cruise 25", 1, 25.0, 0.25, 0.12, &"city")
	t += _balance_ride("mid cruise 50", 1, 50.0, 0.35, 0.25, &"city")
	t += _balance_ride("mid full throttle 50", 1, 50.0, 1.0, 0.95, &"city")
	t += _balance_ride("hub full throttle 35", 0, 35.0, 1.0, 0.95, &"suburb")
	t += _balance_ride("hv cruise 100", 2, 100.0, 0.4, 0.3, &"city")
	t += _balance_ride("hv full throttle 100", 2, 100.0, 1.0, 0.95, &"city")
	t += _balance_ride("hv coast 100", 2, 100.0, 0.0, 0.0, &"city")
	for kind: StringName in GameAudio.UI_SOUNDS:
		t += "ui %s,ui,%s,%.4f,1.0\n" % [kind, GameAudio.UI_SOUNDS[kind], GameAudio.UI_LEVEL]
	for d: float in [10.0, 50.0, 150.0]:
		t += "siren wail %d m,siren,siren_wail,%.4f,1.0\n" % [int(d), _siren_gain(d)]
	t += "siren yelp 10 m,siren,siren_yelp,%.4f,1.0\n" % _siren_gain(10.0)
	t += "3 sirens 10/30/60 m,siren a,siren_yelp,%.4f,1.0\n" % _siren_gain(10.0)
	t += "3 sirens 10/30/60 m,siren b,siren_yelp,%.4f,1.0\n" % _siren_gain(30.0)
	t += "3 sirens 10/30/60 m,siren c,siren_wail,%.4f,1.0\n" % _siren_gain(60.0)
	t += "crash,shot,crash_clatter,%.4f,1.0\n" % GameAudio.SHOT_LEVEL
	t += "hard landing,shot,land_hard,%.4f,0.9\n" % GameAudio.SHOT_LEVEL
	t += "landing,shot,land_thump,%.4f,1.0\n" % (GameAudio.SHOT_LEVEL * 0.6)
	# music: track trim x the Music bus default; ducked = under a close siren
	var music_bus := AudioBuses.default_linear(AudioBuses.MUSIC)
	for i: int in AudioMusic.LAYER_COUNT:
		t += "music %s,music,%s,%.4f,1.0\n" % [AudioMusic.STATES[i], AudioMusic.TRACK_IDS[i], AudioMusic.TRIM[i] * music_bus]
	t += "music pursuit under a siren,music,music_pursuit,%.4f,1.0\n" % (AudioMusic.TRIM[2] * music_bus * db_to_linear(-AudioMusic.SIREN_DUCK_DB))
	t += "music ride under a crash,music,music_ride,%.4f,1.0\n" % (AudioMusic.TRIM[1] * music_bus * db_to_linear(-AudioMusic.HIT_DUCK_DB))
	# traffic: inverse distance from the unit size, linear fade to the radius (the distance low-pass is not modelled)
	for d: float in [5.0, 15.0, 40.0]:
		t += "car 50 km/h at %d m,car,npc_car,%.4f,%.3f\n" % [int(d), _traffic_gain(d, AudioTraffic.CAR_UNIT_SIZE, AudioTraffic.CAR_RADIUS, AudioTraffic.CAR_DB) * AudioTraffic.car_gain(13.9), AudioTraffic.car_pitch(13.9)]
	var k := 0
	for d: float in [6.0, 10.0, 18.0, 30.0, 45.0]:
		t += "5 cars 6..45 m,car %d,npc_car,%.4f,%.3f\n" % [k, _traffic_gain(d, AudioTraffic.CAR_UNIT_SIZE, AudioTraffic.CAR_RADIUS, AudioTraffic.CAR_DB) * AudioTraffic.car_gain(8.0 + 3.0 * k), AudioTraffic.car_pitch(8.0 + 3.0 * k)]
		k += 1
	for d: float in [5.0, 20.0, 50.0]:
		t += "remote bike full throttle at %d m,bike,motor_mid,%.4f,%.3f\n" % [int(d), _traffic_gain(d, AudioTraffic.BIKE_UNIT_SIZE, AudioTraffic.BIKE_RADIUS, AudioTraffic.BIKE_DB) * AudioTraffic.bike_gain(15.0, 1.0), AudioTraffic.bike_pitch(15.0, 1)]
	_save_text("balance.csv", t)


func _traffic_gain(d: float, unit: float, radius: float, db: float) -> float:
	return db_to_linear(db) * minf(1.0, unit / maxf(d, 0.1)) * clampf(1.0 - d / radius, 0.0, 1.0)


## AudioStreamPlayer3D, inverse distance with unit_size 14 and the linear
## fade to max_distance (the distance low-pass is not modelled).
func _siren_gain(d: float) -> float:
	var unit := _const(GameAudio, "SIREN_UNIT_SIZE", 14.0)
	return db_to_linear(GameAudio.SIREN_DB) * minf(1.0, unit / maxf(d, 0.1)) * clampf(1.0 - d / 240.0, 0.0, 1.0)


# One unit driving past the listener at 25 m/s, 8 m to the side.
func _render_siren_pass() -> void:
	var bank := AudioSirenBank.new(3)
	var frames := 10 * FPS
	var out := PackedFloat32Array()
	out.resize(frames * FRAME)
	var v := Voice.new()
	var modes := ""
	for f: int in frames:
		var t := float(f) / FPS
		var pos := Vector3(-125.0 + 25.0 * t, 0, 8.0)
		bank.begin()
		bank.add_source(1, pos, Vector3.ZERO)
		bank.commit()
		var mode := bank.slot_mode[bank.slot_unit.find(1)]
		if f % FPS == 0:
			modes += ["wail ", "yelp ", "hilo "][mode]
		# AudioStreamPlayer3D inverse-distance attenuation with unit_size 14
		var gain := _siren_gain(pos.length())
		_mix_loop(out, f * FRAME, v, AudioSirenBank.MODE_IDS[mode], gain, 1.0)
	print("siren_pass: mode each second: ", modes)
	_line("siren_pass.wav", out, OUT_RATE)
	_write(_dir.path_join("siren_pass.wav"), out, OUT_RATE)


# The 20 s ride. Returns nothing; prints one line per second.
func _render_ride() -> void:
	var m := AudioRideModel.new()
	m.set_spec(SPECS[1])
	var amb := AudioAmbience.new()
	amb.fade_time = 3.0
	amb.set_place(AudioAmbience.CITY)
	var sirens := AudioSirenBank.new(3)
	var frames := 20 * FPS
	var sfx := PackedFloat32Array()
	sfx.resize(frames * FRAME)
	var stems := {}
	for stem: String in ["motor", "roll", "skid", "wind", "chain", "shots", "siren"]:
		var b := PackedFloat32Array()
		b.resize(frames * FRAME)
		stems[stem] = b
	var stem_of: PackedStringArray = ["motor", "motor", "motor", "roll", "roll", "skid", "wind", "chain"]
	# Music: AUTO state (ride, then pursuit once the unit is on the rider from 14 s), ducked like in game.
	var mus := AudioMusic.new()
	var music := PackedFloat32Array()
	music.resize(frames * FRAME)
	var music_voices: Array[Voice] = [Voice.new(), Voice.new(), Voice.new()]
	var music_bus := AudioBuses.default_linear(AudioBuses.MUSIC)
	var music_log := ""
	var bed := PackedFloat32Array()
	bed.resize(frames * FRAME)
	var voices: Array[Voice] = []
	for i: int in M.LAYER_COUNT + AudioAmbience.LAYER_COUNT + 1:
		voices.append(Voice.new())
	var csv := "t,phase,speed_kmh"
	for i: int in M.LAYER_COUNT:
		csv += ",%s_gain,%s_pitch" % [M.LAYER_NAMES[i], M.LAYER_NAMES[i]]
	csv += ",bed_a,bed_b,detail_1,detail_2,siren\n"
	print("ride_mix: 20 s, mid-drive bike")
	var phase := ""
	var shots_log := ""
	for f: int in frames:
		var t := float(f) / FPS
		var dt := 1.0 / FPS
		var speed := 0.0
		var surface := VfxSurface.DRY_ASPHALT
		var slip := 0.0
		var power := 0.0
		var throttle := 0.0
		var s: VfxBikeState
		if t < 4.0:
			phase = "accelerate"
			speed = 14.0 * t / 4.0
			throttle = 1.0
			power = 6.0
		elif t < 6.0:
			phase = "cruise"
			speed = 14.0
			throttle = 0.35
			power = 1.5
		elif t < 7.5:
			phase = "wheelspin"
			speed = 14.0
			throttle = 1.0
			power = 6.4
			slip = 8.0
		elif t < 10.0:
			phase = "gravel"
			speed = 11.0
			surface = VfxSurface.GRAVEL
			throttle = 0.4
			power = 1.8
		elif t < 11.0:
			phase = "airborne"
			speed = 12.0
		elif t < 13.0:
			phase = "wet road"
			speed = 17.0
			surface = VfxSurface.WET_ASPHALT
			throttle = 0.5
			power = 3.0
		elif t < 15.0:
			phase = "regen"
			speed = lerpf(17.0, 5.0, (t - 13.0) / 2.0)
			power = -1.6
		elif t < 17.0:
			phase = "grass"
			speed = 6.0
			surface = VfxSurface.GRASS
			throttle = 0.3
			power = 0.8
		elif t < 18.5:
			phase = "locked skid"
			speed = lerpf(12.0, 6.0, (t - 17.0) / 1.5)
		else:
			phase = "crashed"
			speed = maxf(0.0, 6.0 - (t - 18.5) * 12.0)
		s = _state(speed, surface, slip, power)
		if phase == "gravel":
			s.susp_velocity[1] = 2.2 if f % 13 == 0 else 0.2
		elif phase == "airborne":
			s.airborne = true
			s.air_time = t - 10.0
			s.grounded[0] = false
			s.grounded[1] = false
		elif phase == "wet road":
			s.wet[0] = true
			s.wet[1] = true
			if t - 11.0 < 0.1:
				s.landing_impact = 5.2
		elif phase == "locked skid":
			s.locked[1] = true
		elif phase == "crashed":
			s.crashed = true
		m.step(s, throttle, dt)
		for e: Array in m.events:
			_mix_shot(stems["shots"], f * FRAME, e[0], float(e[1]) * GameAudio.SHOT_LEVEL, e[2])
			shots_log += "%.2f s %s (%.2f)  " % [t, e[0], e[1]]
			if e[0] == &"crash_clatter":
				mus.hit(1.0, 0.8)
			elif e[0] == &"land_hard":
				mus.hit(0.5, 0.25)
		m.events.clear()
		if f == int(19.2 * FPS):
			_mix_shot(stems["shots"], f * FRAME, &"ui_accept", GameAudio.UI_LEVEL, 1.0)
		if f == int(19.5 * FPS):
			_mix_shot(stems["shots"], f * FRAME, &"ui_purchase", GameAudio.UI_LEVEL, 1.0)
		for i: int in M.LAYER_COUNT:
			_mix_loop(stems[stem_of[i]], f * FRAME, voices[i], m.ids[i], m.gains[i], m.pitches[i])
		# a pursuit unit closes in from 14 s on
		var siren_gain := 0.0
		var siren_id: StringName = &""
		if t >= 14.0 and t < 18.5:
			var cop := Vector3(180.0 - 40.0 * (t - 14.0), 0, 6.0)
			sirens.begin()
			sirens.add_source(1, cop, Vector3.ZERO)
			sirens.commit()
			siren_id = AudioSirenBank.MODE_IDS[sirens.slot_mode[sirens.slot_unit.find(1)]]
			siren_gain = _siren_gain(cop.length())
		_mix_loop(stems["siren"], f * FRAME, voices[M.LAYER_COUNT + AudioAmbience.LAYER_COUNT], siren_id, siren_gain, 1.0)
		var siren_near := 0.0
		if siren_gain > 0.0:
			var cop_d := Vector3(180.0 - 40.0 * (t - 14.0), 0, 6.0).length()
			siren_near = clampf((GameAudio.SIREN_DUCK_FAR - cop_d) / (GameAudio.SIREN_DUCK_FAR - GameAudio.SIREN_DUCK_NEAR), 0.0, 1.0)
		mus.step(dt, true, 2 if t >= 14.0 else 0, m.motor_load, siren_near, false)
		for i: int in AudioMusic.LAYER_COUNT:
			_mix_loop(music, f * FRAME, music_voices[i], AudioMusic.TRACK_IDS[i], mus.gains[i] * music_bus, 1.0)
		if f % FPS == FPS - 1:
			music_log += "%d s %s duck %.1f dB  " % [int(t) + 1, mus.state, linear_to_db(mus.duck)]
		amb.duck = 1.0 - 0.4 * m.wind_intensity
		if f == 10 * FPS:
			amb.set_place(AudioAmbience.SUBURB)
		amb.step(dt)
		for i: int in AudioAmbience.LAYER_COUNT:
			_mix_loop(bed, f * FRAME, voices[M.LAYER_COUNT + i], amb.ids[i], amb.gains[i] * _amb_trim(), 1.0)
		csv += "%.3f,%s,%.1f" % [t, phase, speed * 3.6]
		for i: int in M.LAYER_COUNT:
			csv += ",%.3f,%.3f" % [m.gains[i], m.pitches[i]]
		csv += ",%.3f,%.3f,%.3f,%.3f,%.3f\n" % [amb.gains[0], amb.gains[1], amb.gains[2], amb.gains[3], siren_gain]
		for stem: String in stems:
			var sb2: PackedFloat32Array = stems[stem]
			for k: int in range(f * FRAME, (f + 1) * FRAME):
				sfx[k] += sb2[k]
		if f % FPS == FPS - 1:
			var a := (f - FPS + 1) * FRAME
			var b := (f + 1) * FRAME
			var st := stats(sfx, OUT_RATE, a, b)
			var sb := stats(bed, OUT_RATE, a, b)
			print("    t %2d s %-11s %5.1f km/h | motor %.2f@%.2f pwm %.2f regen %.2f roll %.2f/%.2f skid %.2f wind %.2f chain %.2f siren %.2f | sfx peak %.2f rms %.3f bright %5.0f Hz | bed rms %.3f" % [
				int(t) + 1, phase, speed * 3.6, m.gains[M.L_MOTOR], m.pitches[M.L_MOTOR], m.gains[M.L_PWM], m.gains[M.L_REGEN],
				m.gains[M.L_ROLL_A], m.gains[M.L_ROLL_B], m.gains[M.L_SKID], m.gains[M.L_WIND], m.gains[M.L_CHAIN], siren_gain,
				st[0], st[1], st[3], sb[1]])
	print("    one-shots: ", shots_log)
	print("    music: ", music_log)
	var over := 0
	var mix := PackedFloat32Array()
	mix.resize(sfx.size())
	var limit := db_to_linear(-1.0)
	for i: int in sfx.size():
		if absf(sfx[i]) > limit:
			over += 1
		# what the SFX hard limiter does, crudely: clamp at -1 dB; then add the bed
		mix[i] = clampf(sfx[i], -limit, limit) + bed[i]
	print("    SFX samples over the -1 dB limiter ceiling: %d of %d (%.2f %%)" % [over, sfx.size(), 100.0 * over / sfx.size()])
	_line("ride_sfx (pre-lim)", sfx, OUT_RATE)
	_line("ride_ambience", bed, OUT_RATE)
	_line("ride_mix.wav", mix, OUT_RATE)
	_write(_dir.path_join("ride_mix.wav"), mix, OUT_RATE)
	_save_text("ride_mix.csv", csv)
	DirAccess.make_dir_recursive_absolute(_dir.path_join("stems"))
	for stem: String in stems:
		_write(_dir.path_join("stems/%s.wav" % stem), stems[stem], OUT_RATE)
	_write(_dir.path_join("stems/ambience.wav"), bed, OUT_RATE)
	_write(_dir.path_join("stems/music.wav"), music, OUT_RATE)
	var full := PackedFloat32Array()
	full.resize(mix.size())
	var master := db_to_linear(AudioBuses.MASTER_CEILING_DB)
	var over_master := 0
	for i: int in mix.size():
		var v := mix[i] + music[i]
		if absf(v) > master:
			over_master += 1
		full[i] = clampf(v, -master, master)
	print("    with music: samples over the Master ceiling (%.1f dB): %d" % [AudioBuses.MASTER_CEILING_DB, over_master])
	_line("ride_music", music, OUT_RATE)
	_line("ride_mix_music.wav", full, OUT_RATE)
	_write(_dir.path_join("ride_mix_music.wav"), full, OUT_RATE)

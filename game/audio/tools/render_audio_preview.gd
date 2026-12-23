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
##   ride_mix.csv          per-frame layer gains / pitches of that ride
##
## The offline mixer here is a plain linear-interpolating resampler: it shows
## levels, balance and spectra, not Godot's exact resampling or the limiter.

const OUT_RATE := 24000
const FPS := 60
const FRAME := OUT_RATE / FPS
const M := preload("res://audio/audio_ride_model.gd")

var _dir := ""
var _buffers := {}


class Voice:
	var id: StringName = &""
	var pos := 0.0
	var gain := 0.0


func _initialize() -> void:
	_dir = ProjectSettings.globalize_path("res://").path_join("../build/audio_preview").simplify_path()
	DirAccess.make_dir_recursive_absolute(_dir.path_join("sounds"))
	print("AUDIO PREVIEW -> ", _dir)
	_render_sounds()
	for kind: int in 3:
		_render_motor(kind)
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
	print("sounds (as stored):")
	for id: StringName in AudioBank.ids():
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
		for layer: int in 3:
			_mix_loop(out, f * FRAME, voices[layer], m.ids[layer], m.gains[layer], m.pitches[layer])
		if f % FPS == FPS - 1:
			var st := stats(out, OUT_RATE, (f - FPS + 1) * FRAME, (f + 1) * FRAME)
			print("    t %d s  %5.1f km/h  pitch %.2f  motor %.2f pwm %.2f regen %.2f   rms %.3f  bright %5.0f Hz" % [
				int(t) + 1, speed * 3.6, m.pitches[M.L_MOTOR], m.gains[M.L_MOTOR], m.gains[M.L_PWM], m.gains[M.L_REGEN], st[1], st[3]])
	var path := "motor_%s.wav" % M.MOTOR_IDS[kind].trim_prefix("motor_")
	_line(path, out, OUT_RATE)
	_write(_dir.path_join(path), out, OUT_RATE)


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
		var gain := db_to_linear(GameAudio.SIREN_DB) * minf(1.0, 14.0 / maxf(pos.length(), 0.1))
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
			_mix_shot(sfx, f * FRAME, e[0], float(e[1]) * GameAudio.SHOT_LEVEL, e[2])
			shots_log += "%.2f s %s (%.2f)  " % [t, e[0], e[1]]
		m.events.clear()
		if f == int(19.2 * FPS):
			_mix_shot(sfx, f * FRAME, &"ui_accept", GameAudio.UI_LEVEL, 1.0)
		if f == int(19.5 * FPS):
			_mix_shot(sfx, f * FRAME, &"ui_purchase", GameAudio.UI_LEVEL, 1.0)
		for i: int in M.LAYER_COUNT:
			_mix_loop(sfx, f * FRAME, voices[i], m.ids[i], m.gains[i], m.pitches[i])
		# a pursuit unit closes in from 14 s on
		var siren_gain := 0.0
		var siren_id: StringName = &""
		if t >= 14.0 and t < 18.5:
			var cop := Vector3(180.0 - 40.0 * (t - 14.0), 0, 6.0)
			sirens.begin()
			sirens.add_source(1, cop, Vector3.ZERO)
			sirens.commit()
			siren_id = AudioSirenBank.MODE_IDS[sirens.slot_mode[sirens.slot_unit.find(1)]]
			siren_gain = db_to_linear(GameAudio.SIREN_DB) * minf(1.0, 14.0 / maxf(cop.length(), 0.1))
		_mix_loop(sfx, f * FRAME, voices[M.LAYER_COUNT + AudioAmbience.LAYER_COUNT], siren_id, siren_gain, 1.0)
		if f == 10 * FPS:
			amb.set_place(AudioAmbience.SUBURB)
		amb.step(dt)
		for i: int in AudioAmbience.LAYER_COUNT:
			_mix_loop(bed, f * FRAME, voices[M.LAYER_COUNT + i], amb.ids[i], amb.gains[i], 1.0)
		csv += "%.3f,%s,%.1f" % [t, phase, speed * 3.6]
		for i: int in M.LAYER_COUNT:
			csv += ",%.3f,%.3f" % [m.gains[i], m.pitches[i]]
		csv += ",%.3f,%.3f,%.3f,%.3f,%.3f\n" % [amb.gains[0], amb.gains[1], amb.gains[2], amb.gains[3], siren_gain]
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
	var file := FileAccess.open(_dir.path_join("ride_mix.csv"), FileAccess.WRITE)
	if file != null:
		file.store_string(csv)
		file.close()

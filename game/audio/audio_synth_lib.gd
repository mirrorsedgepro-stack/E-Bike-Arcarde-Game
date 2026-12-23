class_name AudioSynthLib
extends RefCounted
## The synthesis recipes behind AudioBank. Pure functions: `make(id, rate)`
## returns un-normalised mono float samples (AudioBank removes DC, sets the
## peak and packs them). Deterministic (seeded per id) and thread-safe (no
## shared state), so the bank builds many ids at once on the worker pool.
##
## Loops are seamless by construction: tonal partials complete a whole number
## of cycles per loop, noise beds are cross-faded over the seam and grains
## wrap around the end.


static func make(id: StringName, rate: int) -> PackedFloat32Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(String(id)) & 0x7fffffff
	match id:
		# Motor loops: cycles per 0.4 s loop (x2.5 = Hz at pitch 1). A partial
		# one cycle off its neighbour beats at 2.5 Hz. The game plays them at
		# pitch 0.4 .. 2.2 (AudioRideModel), so the strong lines are placed to
		# stay below ~2 kHz at the top and above ~60 Hz at the bottom; what
		# lands in the 2-5 kHz band at full pitch is kept under a fifth of
		# the energy (tools/spectro_summary.py prints it).
		&"motor_hub":
			# 150 Hz hum and its harmonics, slot-harmonic buzz around 900 Hz.
			return _partials(rate, 0.4, [[60, 0.42], [120, 0.36], [180, 0.16], [181, 0.08], [360, 0.22], [362, 0.10], [540, 0.06], [720, 0.03]], 0.03, rng)
		&"motor_mid":
			# 160 Hz electrical tone, gear-mesh whine at 700 Hz (beating pair) with weak overtones.
			return _partials(rate, 0.4, [[64, 0.26], [128, 0.22], [192, 0.12], [280, 0.46], [281, 0.18], [283, 0.10], [560, 0.16], [563, 0.07], [840, 0.05]], 0.025, rng)
		&"motor_hv":
			# 900 Hz inverter tone (beating pair), octave above it, a low 220 Hz body.
			return _partials(rate, 0.4, [[88, 0.18], [176, 0.14], [360, 0.44], [362, 0.26], [720, 0.20], [723, 0.10], [1080, 0.07], [1084, 0.035]], 0.02, rng)
		&"motor_regen":
			return _tremolo(_partials(rate, 0.2, [[32, 0.15], [96, 0.40], [98, 0.34], [160, 0.24], [288, 0.20], [291, 0.14]], 0.03, rng), 3, 0.35)
		&"motor_pwm":
			# 0.125 s loop (x8 = Hz): 650 cycles = 5.2 kHz carrier, +-37 cycles = +-296 Hz sidebands;
			# the 7.8 kHz overtone is kept weak (it only adds hiss at the level this layer plays at).
			return _partials(rate, 0.125, [[650, 0.50], [613, 0.22], [687, 0.22], [576, 0.10], [724, 0.10], [975, 0.10], [938, 0.04], [1012, 0.04]], 0.04, rng)
		&"roll_asphalt":
			return _roll_asphalt(rate, rng)
		&"roll_wet":
			return _roll_wet(rate, rng)
		&"roll_gravel":
			return _roll_grainy(rate, rng, 420.0, 0.7, 0.30, 110.0, 0.002, 0.007, 900.0, 4200.0, false, 1.0)
		&"roll_dirt":
			return _roll_grainy(rate, rng, 300.0, 0.8, 0.75, 26.0, 0.003, 0.010, 600.0, 1900.0, false, 0.6)
		&"roll_mud":
			return _tremolo(_roll_grainy(rate, rng, 210.0, 0.9, 0.80, 14.0, 0.010, 0.030, 260.0, 720.0, false, 0.7), 6, 0.4)
		&"roll_sand":
			return _tremolo(_bed(rate, 1.0, rng, [[750.0, 0.5, 1.0], [240.0, 0.7, 0.6]]), 3, 0.25)
		&"roll_grass":
			return _tremolo(_bed(rate, 1.0, rng, [[1100.0, 0.5, 1.0], [130.0, 0.9, 0.45]]), 11, 0.45)
		&"roll_wood":
			return _roll_grainy(rate, rng, 480.0, 0.7, 0.30, 15.0, 0.030, 0.060, 170.0, 330.0, true, 1.0)
		&"skid_squeal":
			return _skid_squeal(rate, rng)
		&"skid_wet":
			return _tremolo(_bed(rate, 0.7, rng, [[1900.0, 0.5, 1.0], [520.0, 0.6, 0.6]]), 9, 0.2)
		&"skid_scrabble":
			return _skid_scrabble(rate, rng)
		&"wind":
			return _tremolo(_bed(rate, 2.0, rng, [[480.0, 0.45, 1.0], [130.0, 0.6, 0.9]]), 1, 0.22, 3, 0.12)
		&"chain_rattle":
			return _chain(rate, rng)
		&"land_thump":
			return _thump(rate, rng, 0.36, false)
		&"land_hard":
			return _thump(rate, rng, 0.55, true)
		&"bottom_clunk":
			return _clunk(rate, rng)
		&"crash_clatter":
			return _crash(rate, rng)
		&"ui_move":
			return _ui_tick(rate)
		&"ui_accept":
			return _ui_notes(rate, [880.0, 1320.0], 0.07, 0.25)
		&"ui_back":
			return _ui_notes(rate, [660.0, 440.0], 0.07, 0.25)
		&"ui_deny":
			return _ui_deny(rate)
		&"ui_purchase":
			return _ui_purchase(rate, rng)
		&"amb_city_bed":
			return _amb_city_bed(rate, rng)
		&"amb_city_detail":
			return _amb_city_detail(rate, rng)
		&"amb_suburb_bed":
			return _amb_suburb_bed(rate, rng)
		&"amb_birds":
			return _amb_birds(rate, rng)
		&"amb_cicadas":
			return _amb_cicadas(rate, rng)
		&"siren_wail":
			return _siren(rate, 3.6, 0)
		&"siren_yelp":
			return _siren(rate, 0.72, 1)
		&"siren_hilo":
			return _siren(rate, 1.1, 2)
		&"npc_car":
			return _npc_car(rate, rng)
	return PackedFloat32Array()


# ------------------------------------------------------------- primitives ---

static func _zeros(n: int) -> PackedFloat32Array:
	var b := PackedFloat32Array()
	b.resize(n)
	return b


static func _white(n: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var b := PackedFloat32Array()
	b.resize(n)
	for i: int in n:
		b[i] = rng.randf() * 2.0 - 1.0
	return b


## Band-pass (TPT state-variable filter, unity peak gain) of `src`, scaled by
## `gain` and ADDED into `dst`.
static func _add_bp(dst: PackedFloat32Array, src: PackedFloat32Array, freq: float, q: float, rate: int, gain: float) -> void:
	var g := tan(PI * minf(freq, rate * 0.45) / rate)
	var k := 1.0 / q
	var a1 := 1.0 / (1.0 + g * (g + k))
	var a2 := g * a1
	var a3 := g * a2
	var ic1 := 0.0
	var ic2 := 0.0
	var gk := gain * k
	# Warm the filter up on the tail so a later seam cross-fade has matching state.
	var n := src.size()
	for i: int in range(maxi(0, n - 256), n):
		var w3 := src[i] - ic2
		var w1 := a1 * ic1 + a2 * w3
		var w2 := ic2 + a2 * ic1 + a3 * w3
		ic1 = 2.0 * w1 - ic1
		ic2 = 2.0 * w2 - ic2
	for i: int in n:
		var v3 := src[i] - ic2
		var v1 := a1 * ic1 + a2 * v3
		var v2 := ic2 + a2 * ic1 + a3 * v3
		ic1 = 2.0 * v1 - ic1
		ic2 = 2.0 * v2 - ic2
		dst[i] += v1 * gk


## Cross-fades the last `fade` samples into the first ones and drops them:
## the result loops without a click.
static func _seam(buf: PackedFloat32Array, fade: int) -> PackedFloat32Array:
	var n := buf.size() - fade
	for i: int in fade:
		var a := float(i) / fade
		# equal-power: the two halves are uncorrelated noise
		buf[i] = buf[i] * sin(a * PI * 0.5) + buf[n + i] * cos(a * PI * 0.5)
	buf.resize(n)
	return buf


## Amplitude modulation with a whole number of cycles per loop (seamless).
## A second modulation (cycles2, depth2) can ride along in the same pass.
static func _tremolo(buf: PackedFloat32Array, cycles: int, depth: float, cycles2: int = 0, depth2: float = 0.0) -> PackedFloat32Array:
	var n := buf.size()
	var w := TAU * cycles / n
	if depth2 <= 0.0:
		for i: int in n:
			buf[i] *= 1.0 - depth * (0.5 + 0.5 * sin(w * i))
		return buf
	var w2 := TAU * cycles2 / n
	for i: int in n:
		buf[i] *= (1.0 - depth * (0.5 + 0.5 * sin(w * i))) * (1.0 - depth2 * (0.5 + 0.5 * sin(w2 * i + 1.3)))
	return buf


## Sum of sine partials, each [cycles per loop, amplitude]; plus a little
## band-limited noise so the tone is not sterile.
static func _partials(rate: int, seconds: float, parts: Array, noise: float, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * seconds)
	var out := _zeros(n)
	for p: Array in parts:
		var w := TAU * float(p[0]) / n
		var a := float(p[1])
		var ph := rng.randf() * TAU
		for i: int in n:
			out[i] += a * sin(w * i + ph)
	if noise > 0.0:
		var lp := 0.0
		var first := 0.0
		for i: int in n:
			lp += (rng.randf() * 2.0 - 1.0 - lp) * 0.35
			if i == 0:
				first = lp
			# fade the noise to its first value over the last 64 samples
			var tail := n - i
			out[i] += noise * (lp if tail > 64 else lerpf(first, lp, tail / 64.0))
	return out


## Noise bed: white noise through several band-passes [freq, q, gain], seamed.
static func _bed(rate: int, seconds: float, rng: RandomNumberGenerator, bands: Array) -> PackedFloat32Array:
	var fade := int(rate * 0.08)
	var n := int(rate * seconds) + fade
	var white := _white(n, rng)
	var out := _zeros(n)
	for b: Array in bands:
		_add_bp(out, white, float(b[0]), float(b[1]), rate, float(b[2]))
	return _seam(out, fade)


## Adds `per_second` short grains that wrap around the loop end. A grain is
## noise ring-modulated by a sine (a noise band centred on f) or, `tonal`, a
## decaying sine (a knock).
static func _add_grains(out: PackedFloat32Array, rate: int, rng: RandomNumberGenerator, per_second: float,
		dur_min: float, dur_max: float, f_min: float, f_max: float, tonal: bool, amp: float) -> void:
	var n := out.size()
	var count := int(per_second * n / rate)
	for g: int in count:
		var start := rng.randi_range(0, n - 1)
		var span := int(rng.randf_range(dur_min, dur_max) * rate)
		var f := rng.randf_range(f_min, f_max)
		var a := amp * rng.randf_range(0.25, 1.0)
		var w := TAU * f / rate
		var decay := 5.0 / span
		for j: int in span:
			var env := a * exp(-decay * j) * minf(1.0, j * 0.25)
			var s := sin(w * j)
			if not tonal:
				s *= rng.randf() * 2.0 - 1.0
			out[(start + j) % n] += env * s


static func _roll_grainy(rate: int, rng: RandomNumberGenerator, bed_f: float, bed_q: float, bed_gain: float,
		per_second: float, dur_min: float, dur_max: float, f_min: float, f_max: float, tonal: bool, grain_amp: float) -> PackedFloat32Array:
	var out := _bed(rate, 1.0, rng, [[bed_f, bed_q, bed_gain * 3.0]])
	_add_grains(out, rate, rng, per_second, dur_min, dur_max, f_min, f_max, tonal, grain_amp)
	return out


static func _roll_asphalt(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	return _tremolo(_bed(rate, 0.9, rng, [[1100.0, 0.6, 1.0], [550.0, 0.6, 0.6], [170.0, 1.0, 0.8]]), 7, 0.12)


static func _roll_wet(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	return _tremolo(_bed(rate, 0.9, rng, [[1700.0, 0.5, 1.0], [900.0, 0.6, 0.6], [450.0, 0.6, 0.5]]), 5, 0.2)


static func _skid_squeal(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var fade := int(rate * 0.05)
	var n := int(rate * 0.7) + fade
	var out := _zeros(n)
	var white := _white(n, rng)
	_add_bp(out, white, 2600.0, 0.8, rate, 0.5)
	var phase := 0.0
	var wob := 0.0
	var rough := 0.0
	for i: int in n:
		wob += (white[i] - wob) * 0.0015                 # slow pitch drift
		rough += (absf(white[(i * 7) % n]) - rough) * 0.01   # ~35 Hz stick-slip roughness
		phase += TAU * 1180.0 * (1.0 + wob * 1.6) / rate
		var tone := sin(phase) + 0.42 * sin(2.0 * phase) + 0.2 * sin(3.0 * phase + 0.6)
		out[i] += tone * (0.55 + 0.9 * rough)
	return _seam(out, fade)


static func _skid_scrabble(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var out := _bed(rate, 0.8, rng, [[1250.0, 0.6, 1.2], [420.0, 0.8, 0.9]])
	var n := out.size()
	# Stone-catch amplitude steps every ~8 ms, smoothed, seamless (period n).
	var step := int(rate * 0.008)
	var steps := n / step + 1
	var levels := PackedFloat32Array()
	levels.resize(steps)
	for s: int in steps:
		levels[s] = rng.randf_range(0.3, 1.0)
	levels[steps - 1] = levels[0]
	var lv := levels[0]
	for i: int in n:
		lv += (levels[i / step] - lv) * 0.02
		out[i] *= lv
	_add_grains(out, rate, rng, 150.0, 0.002, 0.006, 1200.0, 5200.0, false, 0.9)
	return out


static func _chain(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := rate
	var out := _zeros(n)
	var t := 0.0
	while t < 1.0:
		var start := int(t * rate)
		var a := rng.randf_range(0.3, 1.0)
		var f1 := rng.randf_range(1500.0, 1900.0)
		var f2 := f1 * 1.63
		var f3 := f1 * 2.71
		var span := int(rate * 0.022)
		for j: int in span:
			var tt := float(j) / rate
			var env := a * exp(-tt * 230.0)
			out[(start + j) % n] += env * (sin(TAU * f1 * tt) + 0.6 * sin(TAU * f2 * tt) + 0.35 * sin(TAU * f3 * tt)
					+ (rng.randf() - 0.5) * exp(-tt * 700.0) * 1.6)
		t += rng.randf_range(0.014, 0.042)
	return out


static func _thump(rate: int, rng: RandomNumberGenerator, seconds: float, hard: bool) -> PackedFloat32Array:
	var n := int(rate * seconds)
	var out := _zeros(n)
	var white := _white(n, rng)
	var thud := _zeros(n)
	_add_bp(thud, white, 210.0, 0.8, rate, 1.0)
	var slap := _zeros(n)
	_add_bp(slap, white, 1500.0, 0.7, rate, 1.0)
	var phase := 0.0
	for i: int in n:
		var t := float(i) / rate
		var f := lerpf(52.0, 135.0, exp(-t * 16.0))
		phase += TAU * f / rate
		var attack := minf(1.0, t * 400.0)
		# The sub alone vanishes on small speakers: the 210 Hz thud and the tyre slap carry it there.
		out[i] = attack * (sin(phase) * exp(-t * 11.0) * 0.6 + thud[i] * exp(-t * 24.0) * 3.2 + slap[i] * exp(-t * 60.0) * 2.5
				+ exp(-t * 26.0) * (0.45 * sin(TAU * 176.0 * t) + 0.3 * sin(TAU * 311.0 * t + 1.0)))
		if hard:
			out[i] += attack * exp(-t * 30.0) * (0.6 * sin(TAU * 380.0 * t) + 0.4 * sin(TAU * 913.0 * t))
	if hard:
		for hit: float in [0.045, 0.10, 0.17, 0.26]:
			_metal_hit(out, rate, rng, hit, 0.5 * exp(-hit * 6.0), 1800.0, 5200.0, 60.0)
	var tail := int(rate * 0.02)
	for i: int in tail:
		out[n - 1 - i] *= float(i) / tail
	return out


static func _metal_hit(out: PackedFloat32Array, rate: int, rng: RandomNumberGenerator, at: float, amp: float,
		f_min: float, f_max: float, decay: float) -> void:
	var n := out.size()
	var start := int(at * rate)
	var span := mini(n - start, int(rate * 4.5 / decay))
	if span <= 0:
		return
	var f1 := rng.randf_range(f_min, f_max)
	var f2 := f1 * rng.randf_range(1.35, 1.75)
	var f3 := f1 * rng.randf_range(2.2, 2.9)
	var f4 := f1 * rng.randf_range(0.42, 0.61)
	for j: int in span:
		var t := float(j) / rate
		var env := amp * exp(-t * decay)
		out[start + j] += env * (sin(TAU * f1 * t) + 0.7 * sin(TAU * f2 * t) + 0.45 * sin(TAU * f3 * t) + 0.6 * sin(TAU * f4 * t)) * 0.4 \
				+ amp * (rng.randf() - 0.5) * exp(-t * 320.0) * 1.2


static func _clunk(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 0.2)
	var out := _zeros(n)
	for i: int in n:
		var t := float(i) / rate
		out[i] = minf(1.0, t * 600.0) * exp(-t * 42.0) * (sin(TAU * 236.0 * t) + 0.55 * sin(TAU * 612.0 * t) + 0.25 * sin(TAU * 1490.0 * t)) \
				+ (rng.randf() - 0.5) * exp(-t * 260.0) * 0.8
	return out


static func _crash(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 1.15)
	var out := _zeros(n)
	var white := _white(n, rng)
	var scrape := _zeros(n)
	_add_bp(scrape, white, 2100.0, 0.6, rate, 1.0)
	var body := _zeros(n)
	_add_bp(body, white, 160.0, 0.8, rate, 1.0)
	for i: int in n:
		var t := float(i) / rate
		out[i] = minf(1.0, t * 500.0) * (sin(TAU * 78.0 * t) * exp(-t * 13.0) * 0.9 + body[i] * exp(-t * 16.0) * 2.0) \
				+ scrape[i] * exp(-t * 3.5) * (0.5 + 0.5 * sin(TAU * 17.0 * t)) * 0.9
	var amp := 1.0
	for hit: float in [0.0, 0.085, 0.20, 0.35, 0.52, 0.74]:
		_metal_hit(out, rate, rng, hit, amp, 650.0, 3600.0, rng.randf_range(16.0, 34.0))
		amp *= 0.72
	var tail := int(rate * 0.08)
	for i: int in tail:
		out[n - 1 - i] *= float(i) / tail
	return out


static func _ui_tick(rate: int) -> PackedFloat32Array:
	var n := int(rate * 0.05)
	var out := _zeros(n)
	for i: int in n:
		var t := float(i) / rate
		out[i] = minf(1.0, t * 2500.0) * exp(-t * 95.0) * (sin(TAU * 1250.0 * t) + 0.3 * sin(TAU * 2500.0 * t))
	return out


static func _ui_notes(rate: int, freqs: Array, note_s: float, overtone: float) -> PackedFloat32Array:
	var n := int(rate * (note_s * freqs.size() + 0.06))
	var out := _zeros(n)
	var k := 0
	for f: float in freqs:
		var start := int(rate * note_s * k)
		for j: int in n - start:
			var t := float(j) / rate
			out[start + j] += minf(1.0, t * 700.0) * exp(-t * 26.0) * (sin(TAU * f * t) + overtone * sin(TAU * 2.0 * f * t))
		k += 1
	var tail := int(rate * 0.01)
	for i: int in tail:
		out[n - 1 - i] *= float(i) / tail
	return out


static func _ui_deny(rate: int) -> PackedFloat32Array:
	var n := int(rate * 0.24)
	var out := _zeros(n)
	for i: int in n:
		var t := float(i) / rate
		var local := fmod(t, 0.12)
		var env := clampf(local * 300.0, 0.0, 1.0) * clampf((0.085 - local) * 200.0, 0.0, 1.0)
		var ph := TAU * 155.0 * t
		out[i] = env * (sin(ph) + 0.4 * sin(3.0 * ph) + 0.22 * sin(5.0 * ph) + 0.12 * sin(7.0 * ph))
	return out


static func _ui_purchase(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 0.6)
	var out := _zeros(n)
	var k := 0
	for f: float in [1046.5, 1318.5, 1568.0, 2093.0]:
		var start := int(rate * 0.055 * k)
		for j: int in n - start:
			var t := float(j) / rate
			out[start + j] += minf(1.0, t * 900.0) * exp(-t * 11.0) * (sin(TAU * f * t) + 0.35 * sin(TAU * 2.76 * f * t) * exp(-t * 20.0))
		k += 1
	# coin shimmer
	_add_grains(out, rate, rng, 60.0, 0.004, 0.012, 5200.0, 8200.0, true, 0.12)
	for i: int in n:
		out[i] *= minf(1.0, float(n - i) / (rate * 0.12))
	return out


static func _amb_city_bed(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var out := _tremolo(_bed(rate, 4.5, rng, [[105.0, 0.6, 1.6], [480.0, 0.35, 0.5]]), 1, 0.25, 2, 0.15)
	var n := out.size()
	# Faint transformer / ventilation hum: whole cycles per loop.
	var c1 := roundf(100.0 * n / rate)
	for i: int in n:
		out[i] += 0.012 * sin(TAU * c1 * i / n) + 0.008 * sin(TAU * 2.0 * c1 * i / n)
	return out


static func _swell(out: PackedFloat32Array, src: PackedFloat32Array, rate: int, at: float, width: float, amp: float) -> void:
	var n := out.size()
	var start := int((at - width * 2.5) * rate)
	var span := int(width * 5.0 * rate)
	for j: int in span:
		var x := (float(j) / rate - width * 2.5) / width
		var i := posmod(start + j, n)
		out[i] += src[i] * amp * exp(-x * x)


static func _amb_city_detail(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 7.0)
	var out := _zeros(n)
	var white := _white(n, rng)
	var pass_by := _zeros(n)
	_add_bp(pass_by, white, 700.0, 0.5, rate, 1.0)
	_swell(out, pass_by, rate, 1.2, 0.55, 0.9)        # a car a block away
	_swell(out, pass_by, rate, 5.3, 0.75, 0.6)
	# A soft far horn: two tones, slow attack.
	var h0 := int(3.1 * rate)
	for j: int in int(0.42 * rate):
		var t := float(j) / rate
		var env := clampf(t * 18.0, 0.0, 1.0) * clampf((0.42 - t) * 9.0, 0.0, 1.0) * 0.16
		out[h0 + j] += env * (sin(TAU * 392.0 * t) + 0.8 * sin(TAU * 494.0 * t) + 0.25 * sin(TAU * 784.0 * t))
	# Pedestrian-crossing style pips, far away.
	for p: int in 6:
		var p0 := int((4.0 + 0.22 * p) * rate)
		for j: int in int(0.07 * rate):
			var t := float(j) / rate
			out[p0 + j] += clampf(t * 300.0, 0.0, 1.0) * clampf((0.07 - t) * 300.0, 0.0, 1.0) * 0.07 * sin(TAU * 1960.0 * t)
	return out


static func _amb_suburb_bed(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	# Leaves: a broad band that swells irregularly (three incommensurate
	# whole-cycle modulations); far traffic underneath.
	var leaves := _tremolo(_bed(rate, 4.5, rng, [[1200.0, 0.35, 1.0], [2400.0, 0.5, 0.4]]), 1, 0.45, 3, 0.3)
	var far := _bed(rate, 4.5, rng, [[150.0, 0.7, 0.8]])
	for i: int in leaves.size():
		leaves[i] += far[i]
	return leaves


static func _amb_birds(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 6.0)
	var out := _zeros(n)
	var t := 0.3
	while t < 5.2:
		var kind := rng.randi_range(0, 2)
		var amp := rng.randf_range(0.2, 1.0)
		match kind:
			0:   # chirp bursts: quick upward sweeps
				var reps := rng.randi_range(2, 5)
				var f0 := rng.randf_range(2800.0, 3800.0)
				for r: int in reps:
					_bird_note(out, rate, t + r * 0.11, 0.07, f0, f0 * 1.4, 0.0, amp)
			1:   # two-note whistle with vibrato
				var f1 := rng.randf_range(1800.0, 2400.0)
				_bird_note(out, rate, t, 0.22, f1, f1 * 0.98, 30.0, amp)
				_bird_note(out, rate, t + 0.27, 0.3, f1 * 0.8, f1 * 0.76, 30.0, amp * 0.9)
			_:   # trill
				var f2 := rng.randf_range(4200.0, 5400.0)
				for r: int in 9:
					_bird_note(out, rate, t + r * 0.045, 0.03, f2, f2 * 0.93, 0.0, amp * 0.8)
		t += rng.randf_range(0.5, 1.1)
	return out


static func _bird_note(out: PackedFloat32Array, rate: int, at: float, dur: float, f_from: float, f_to: float, vibrato_hz: float, amp: float) -> void:
	var start := int(at * rate)
	var span := mini(int(dur * rate), out.size() - start)
	var phase := 0.0
	for j: int in span:
		var x := float(j) / span
		var f := lerpf(f_from, f_to, x)
		if vibrato_hz > 0.0:
			f *= 1.0 + 0.03 * sin(TAU * vibrato_hz * j / rate)
		phase += TAU * f / rate
		out[start + j] += amp * sin(PI * x) * (sin(phase) + 0.18 * sin(2.0 * phase))


static func _amb_cicadas(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var out := _bed(rate, 1.2, rng, [[5200.0, 4.0, 1.0], [6500.0, 5.0, 0.7]])
	var n := out.size()
	var pulses := roundf(72.0 * n / rate)             # whole pulses per loop
	for i: int in n:
		var p := fposmod(pulses * i / n, 1.0)
		out[i] *= 0.25 + 0.75 * exp(-p * 5.0)
	return _tremolo(out, 1, 0.3)


## Somebody else's car from outside: a low engine hum (60 Hz firing tone and
## harmonics, whole cycles per loop) under broadband tyre roll around 1 kHz.
## Played positionally at pitch 0.75 .. 1.6 by speed.
static func _npc_car(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var out := _tremolo(_bed(rate, 1.0, rng, [[950.0, 0.5, 1.0], [320.0, 0.7, 0.7]]), 5, 0.15)
	var n := out.size()
	var hum := _partials(rate, float(n) / rate, [[60, 0.50], [120, 0.42], [180, 0.26], [181, 0.10], [240, 0.12], [300, 0.06]], 0.0, rng)
	# the bed's RMS is ~0.2 of its band gain: the hum sits level with the roll
	for i: int in n:
		out[i] = out[i] * 2.2 + hum[i] * 0.55
	return out


## mode 0 = wail (slow up / down), 1 = yelp (fast sweep), 2 = two-tone hi-lo.
## The frequency curve is scaled a hair so the loop holds whole cycles.
static func _siren(rate: int, seconds: float, mode: int) -> PackedFloat32Array:
	var n := int(rate * seconds)
	var freq := PackedFloat32Array()
	freq.resize(n)
	var total := 0.0
	for i: int in n:
		var x := float(i) / n
		var f := 0.0
		match mode:
			0:
				f = 620.0 * pow(1320.0 / 620.0, 0.5 - 0.5 * cos(TAU * x))
			1:
				var y := fposmod(x * 2.0, 1.0)
				f = 660.0 * pow(1480.0 / 660.0, sin(PI * minf(y / 0.82, 1.0) * 0.5) if y < 0.82 else 1.0 - (y - 0.82) / 0.18)
			_:
				# Two tones joined by 15 ms raised-cosine glides (phase-continuous: no gap, no click).
				var g := 0.015 / seconds
				var up := smoothstep(0.0, g, x) if x < 0.25 else 1.0 - smoothstep(0.5, 0.5 + g, x)
				f = lerpf(540.0, 700.0, up)
		freq[i] = f
		total += f / rate
	var k := roundf(total) / total
	var out := _zeros(n)
	var phase := 0.0
	for i: int in n:
		phase += TAU * freq[i] * k / rate
		# 3rd harmonic at -14 dB (tops out at 4.4 kHz: inside the 12 kHz buffer), a little 2nd for body.
		out[i] = sin(phase) + 0.12 * sin(2.0 * phase + 0.4) + 0.2 * sin(3.0 * phase)
	return out

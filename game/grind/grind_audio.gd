class_name GrindAudio
extends RefCounted
## Procedurally synthesised grind sounds: one seamless 1 s loop per rail
## material and one short "clank" (lock-on, kinks). Generated once, on a worker
## thread, the first time a grind starts; nothing is downloaded or stored.
##
##   stainless        crisp high metallic ring over a bright hiss
##   painted_steel    deep hollow clang: low body resonances, mid rattle
##   waxed_concrete   gritty stone scrape: grainy low-passed noise, hardly any tone

const RATE := 22050
const LOOP_SECONDS := 1.0

static var _loops := {}            # material -> AudioStreamWAV
static var _clank: AudioStreamWAV
static var _task := -1
static var _ready := false
static var _mutex := Mutex.new()


static func is_ready() -> bool:
	return _ready


## Starts the synthesis (idempotent, returns at once).
static func request() -> void:
	if _ready or _task >= 0:
		return
	_task = WorkerThreadPool.add_task(_build_all, false, "grind audio")


static func loop_for(material: StringName) -> AudioStreamWAV:
	_mutex.lock()
	var s: AudioStreamWAV = _loops.get(material)
	_mutex.unlock()
	return s


static func clank() -> AudioStreamWAV:
	return _clank if _ready else null


## Blocks until the streams exist (tests).
static func build_now() -> void:
	if _ready:
		return
	if _task >= 0:
		WorkerThreadPool.wait_for_task_completion(_task)
	else:
		_build_all()


static func _build_all() -> void:
	var loops := {}
	for id: StringName in GrindMaterials.IDS:
		loops[id] = _make_loop(id)
	var c := _make_clank()
	_mutex.lock()
	_loops = loops
	_clank = c
	_mutex.unlock()
	_ready = true


static func _wav(samples: PackedFloat32Array, looped: bool) -> AudioStreamWAV:
	var peak := 0.0001
	for v in samples:
		peak = maxf(peak, absf(v))
	var bytes := PackedByteArray()
	bytes.resize(samples.size() * 2)
	var k := 30000.0 / peak
	for i in samples.size():
		bytes.encode_s16(i * 2, int(samples[i] * k))
	var w := AudioStreamWAV.new()
	w.format = AudioStreamWAV.FORMAT_16_BITS
	w.mix_rate = RATE
	w.stereo = false
	w.data = bytes
	if looped:
		w.loop_mode = AudioStreamWAV.LOOP_FORWARD
		w.loop_begin = 0
		w.loop_end = samples.size()
	return w


static func _make_loop(material: StringName) -> AudioStreamWAV:
	var p := GrindMaterials.params(material)
	var n := int(RATE * LOOP_SECONDS)
	var out := PackedFloat32Array()
	out.resize(n)
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(material)
	var ring: float = p["ring"]
	var hollow: float = p["hollow"]
	var f0 := roundf(float(p["pitch_hz"]))
	# Whole numbers of cycles per second: the sines loop without a click.
	var partials := [f0, roundf(f0 * 1.32), roundf(f0 * 1.87), roundf(f0 * 2.41)]
	var body := [roundf(140.0 + 60.0 * hollow), roundf(310.0 + 90.0 * hollow)]
	var lp := 0.0
	var lp2 := 0.0
	var prev := 0.0
	var grain := 1.0
	var cutoff := lerpf(0.18, 0.75, ring)           # one-pole low-pass coefficient of the noise bed
	for i in n:
		var t := float(i) / RATE
		var white := rng.randf_range(-1.0, 1.0)
		lp += (white - lp) * cutoff
		var hiss := white - prev                    # crude high-pass
		prev = white
		lp2 += (lp - lp2) * 0.08
		if i % 180 == 0:
			grain = rng.randf_range(0.35, 1.0)      # stone grains catching
		var tone := 0.0
		var k := 0
		for f: float in partials:
			tone += sin(TAU * f * t) * (0.5 / (k + 1)) * (0.75 + 0.25 * sin(TAU * (3.0 + k) * t))
			k += 1
		var boom := (sin(TAU * body[0] * t) + 0.6 * sin(TAU * body[1] * t)) * (0.6 + 0.4 * sin(TAU * 7.0 * t))
		var gritty := (lp * 0.8 + lp2 * 2.2) * grain
		out[i] = tone * ring * 0.55 + hiss * ring * 0.22 + boom * hollow * 0.5 + gritty * (1.0 - ring * 0.7) * 0.9
	# Cross-fade the noise part over the seam.
	var fade := n / 20
	for i in fade:
		var a := float(i) / fade
		out[i] = out[i] * a + out[n - fade + i] * (1.0 - a)
	out.resize(n - fade)
	return _wav(out, true)


static func _make_clank() -> AudioStreamWAV:
	var n := int(RATE * 0.22)
	var out := PackedFloat32Array()
	out.resize(n)
	var rng := RandomNumberGenerator.new()
	rng.seed = 77
	for i in n:
		var t := float(i) / RATE
		var env := exp(-t * 22.0)
		out[i] = env * (sin(TAU * 410.0 * t) * 0.6 + sin(TAU * 1130.0 * t) * 0.4 + sin(TAU * 2770.0 * t) * 0.25) \
				+ rng.randf_range(-1.0, 1.0) * exp(-t * 90.0) * 0.7
	return _wav(out, false)

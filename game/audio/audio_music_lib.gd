class_name AudioMusicLib
extends RefCounted
## The three music loops, synthesised in code like every other sound (nothing
## is stored or downloaded; nobody has listened to them - see README).
##
##   music_menu      80 BPM,  8 bars, A minor   pad, sparse arp with echo, soft kick
##   music_ride     110 BPM, 16 bars, D minor   bass in 8ths, arp, pad, kick / snare / hats, a lead in the second half
##   music_pursuit  140 BPM, 16 bars, E minor   galloping 16th bass, four-on-the-floor, 16th arp
##
## Built to be easy on the ear rather than clever: every pitched voice is a
## sine with at most two weak overtones, percussion is filtered noise at a low
## level, the progressions are plain i-VI-III-VII moves. make() is a pure
## function (seeded, no shared state): AudioBank runs it on a worker thread.
##
## Seamless by construction: the loop is a whole number of beats long and
## every note, echo and drum tail that runs past the end wraps to the start.

const V_BASS := 0
const V_PAD := 1
const V_PLUCK := 2
const V_LEAD := 3

## Levels were set from the band shares the analysis prints (the first version
## had 98 % of its energy below 500 Hz - bass and kick only): bass and kick
## are kept low, pad / arp / lead carry the 150 Hz - 2 kHz range.
##
## One chord = [bass midi note, [pad notes], bars it lasts]. "arp_up" moves
## the arp notes up by that many semitones. The arp walks
## the pad notes and the same notes an octave up.
const TRACKS := {
	&"music_menu": {
		"bpm": 80.0, "bars": 8,
		"prog": [[45, [57, 60, 64], 2], [41, [57, 60, 65], 2], [48, [55, 60, 64], 2], [43, [55, 59, 62], 2]],
		"pad": 0.2,
		# [beat in the bar, length in beats, semitones up, level]
		"bass": [[0.0, 2.6, 0, 1.0], [3.0, 0.8, 12, 0.5]], "bass_level": 0.2,
		# arp: steps per beat, one bar of indexes into the six arp notes (-1 = rest), level, echo (steps later, gain)
		"arp_div": 2, "arp": [0, -1, 2, 3, -1, 2, 4, -1], "arp_level": 0.32, "arp_up": 12, "echo_steps": 3, "echo": 0.4,
		"kick": [0.0], "kick_level": 0.16, "snare": [], "snare_level": 0.0,
		"hat_div": 2, "hat_level": 0.02, "hat_offbeat_only": true,
		"lead": [],
	},
	&"music_ride": {
		"bpm": 110.0, "bars": 16,
		"prog": [[38, [57, 62, 65], 2], [46, [58, 62, 65], 2], [41, [57, 60, 65], 2], [48, [55, 60, 64], 2],
				[38, [57, 62, 65], 2], [46, [58, 62, 65], 2], [41, [57, 60, 65], 2], [48, [55, 60, 64], 2]],
		"pad": 0.16,
		"bass": [[0.0, 0.42, 0, 1.0], [0.5, 0.42, 0, 0.7], [1.0, 0.42, 12, 0.8], [1.5, 0.42, 0, 0.7],
				[2.0, 0.42, 0, 0.9], [2.5, 0.42, 0, 0.7], [3.0, 0.42, 12, 0.8], [3.5, 0.42, 7, 0.7]], "bass_level": 0.2,
		"arp_div": 2, "arp": [0, 2, 4, 2, 3, 2, 4, 1], "arp_level": 0.26, "arp_up": 12, "echo_steps": 3, "echo": 0.35,
		"kick": [0.0, 2.0, 2.5], "kick_level": 0.26, "snare": [1.0, 3.0], "snare_level": 0.15,
		"hat_div": 2, "hat_level": 0.035, "hat_offbeat_only": false,
		# lead, per chord of the second half: [beat from the chord start, length, midi note]
		"lead_from_chord": 4, "lead_level": 0.24,
		"lead": [[[0.0, 1.5, 74], [2.0, 1.0, 72], [3.0, 1.0, 69], [4.0, 2.5, 65]],
				[[0.0, 1.5, 70], [2.0, 1.0, 69], [3.0, 1.0, 65], [4.0, 2.5, 62]],
				[[0.0, 1.5, 72], [2.0, 1.0, 69], [3.0, 1.0, 65], [4.0, 2.5, 69]],
				[[0.0, 1.5, 67], [2.0, 1.0, 64], [3.0, 1.0, 67], [4.0, 3.0, 72]]],
	},
	&"music_pursuit": {
		"bpm": 140.0, "bars": 16,
		"prog": [[40, [59, 64, 67], 2], [48, [60, 64, 67], 2], [40, [59, 64, 67], 2], [50, [57, 62, 66], 2],
				[40, [59, 64, 67], 2], [48, [60, 64, 67], 2], [43, [59, 62, 67], 2], [50, [57, 62, 66], 2]],
		"pad": 0.14,
		"bass": [[0.0, 0.2, 0, 1.0], [0.25, 0.2, 0, 0.6], [0.5, 0.2, 12, 0.75], [0.75, 0.2, 0, 0.6],
				[1.0, 0.2, 0, 0.9], [1.25, 0.2, 0, 0.6], [1.5, 0.2, 12, 0.75], [1.75, 0.2, 0, 0.6],
				[2.0, 0.2, 0, 1.0], [2.25, 0.2, 0, 0.6], [2.5, 0.2, 12, 0.75], [2.75, 0.2, 0, 0.6],
				[3.0, 0.2, 0, 0.9], [3.25, 0.2, 12, 0.7], [3.5, 0.2, 0, 0.75], [3.75, 0.2, 12, 0.7]], "bass_level": 0.22,
		"arp_div": 4, "arp": [0, 1, 2, 3, 2, 1, 2, 4, 0, 1, 2, 3, 5, 3, 2, 1], "arp_level": 0.2, "arp_up": 12, "echo_steps": 0, "echo": 0.0,
		"kick": [0.0, 1.0, 2.0, 3.0], "kick_level": 0.3, "snare": [1.0, 3.0], "snare_level": 0.17,
		"hat_div": 4, "hat_level": 0.028, "hat_offbeat_only": false,
		"lead": [],
	},
}


static func has(id: StringName) -> bool:
	return TRACKS.has(id)


## Exact loop length in samples: a whole number of beats.
static func length_samples(id: StringName, rate: int) -> int:
	var cfg: Dictionary = TRACKS[id]
	return roundi(float(cfg["bars"]) * 4.0 * 60.0 / float(cfg["bpm"]) * rate)


static func length_seconds(id: StringName) -> float:
	var cfg: Dictionary = TRACKS[id]
	return float(cfg["bars"]) * 4.0 * 60.0 / float(cfg["bpm"])


static func make(id: StringName, rate: int) -> PackedFloat32Array:
	if not TRACKS.has(id):
		return PackedFloat32Array()
	var cfg: Dictionary = TRACKS[id]
	var rng := RandomNumberGenerator.new()
	rng.seed = hash(String(id)) & 0x7fffffff
	var n := length_samples(id, rate)
	var out := PackedFloat32Array()
	out.resize(n)
	var beat := float(n) / (float(cfg["bars"]) * 4.0)          # samples per beat (exact)
	var bar := beat * 4.0

	# ---- pitched voices, chord by chord
	var prog: Array = cfg["prog"]
	var lead: Array = cfg["lead"]
	var arp: Array = cfg["arp"]
	var arp_div := int(cfg["arp_div"])
	var step := beat / arp_div
	var chord_start := 0.0
	var chord_i := 0
	for chord: Array in prog:
		var bars := int(chord[2])
		var notes: Array = chord[1]
		var span := bars * bar
		for m: int in notes:
			_tone(out, int(chord_start), int(span), _hz(m), float(cfg["pad"]), rate, V_PAD)
		for b: int in bars:
			var bar_start := chord_start + b * bar
			for e: Array in cfg["bass"]:
				_tone(out, int(bar_start + float(e[0]) * beat), int(float(e[1]) * beat), _hz(int(chord[0]) + int(e[2])),
						float(cfg["bass_level"]) * float(e[3]), rate, V_BASS)
			for s: int in arp.size():
				var k := int(arp[s])
				if k < 0:
					continue
				var midi := int(notes[k % notes.size()]) + (12 if k >= notes.size() else 0) + int(cfg["arp_up"])
				# every other step a touch softer: a line, not a machine
				var level := float(cfg["arp_level"]) * (1.0 if s % 2 == 0 else 0.8)
				var at := bar_start + s * step
				_tone(out, int(at), int(step * 1.6), _hz(midi), level, rate, V_PLUCK)
				if float(cfg["echo"]) > 0.0:
					_tone(out, int(at + int(cfg["echo_steps"]) * step), int(step * 1.6), _hz(midi), level * float(cfg["echo"]), rate, V_PLUCK)
		if not lead.is_empty() and chord_i >= int(cfg["lead_from_chord"]):
			for e: Array in lead[(chord_i - int(cfg["lead_from_chord"])) % lead.size()]:
				_tone(out, int(chord_start + float(e[0]) * beat), int(float(e[1]) * beat), _hz(int(e[2])), float(cfg["lead_level"]), rate, V_LEAD)
		chord_start += span
		chord_i += 1

	# ---- percussion: three short hits rendered once, then stamped
	var kick := _kick(rate)
	var snare := _snare(rate, rng)
	var hat := _hat(rate, rng)
	var hat_div := int(cfg["hat_div"])
	for b: int in int(cfg["bars"]):
		var bar_start := b * bar
		for at: float in cfg["kick"]:
			_stamp(out, kick, int(bar_start + at * beat), float(cfg["kick_level"]))
		for at: float in cfg["snare"]:
			_stamp(out, snare, int(bar_start + at * beat), float(cfg["snare_level"]))
		for h: int in 4 * hat_div:
			var on_beat := h % hat_div == 0
			if on_beat and bool(cfg["hat_offbeat_only"]):
				continue
			# the off-beat eighth carries the accent, the rest sit under it
			var accent := 1.0 if (hat_div == 2 and not on_beat) or (hat_div == 4 and h % hat_div == 2) else 0.6
			_stamp(out, hat, int(bar_start + h * beat / hat_div), float(cfg["hat_level"]) * accent)
	return out


static func _hz(midi: int) -> float:
	return 440.0 * pow(2.0, (midi - 69) / 12.0)


## One note, added into `out` from `start` (wrapping at the loop end). `span`
## is the held length in samples; the release tail comes on top.
static func _tone(out: PackedFloat32Array, start: int, span: int, freq: float, amp: float, rate: int, voice: int) -> void:
	var n := out.size()
	var attack := 0.006
	var release := 0.05
	var decay := 0.0             # 1/s; 0 = held
	var sustain := 1.0
	var h2 := 0.0
	var h3 := 0.0
	var detune := 0.0
	match voice:
		V_BASS:
			attack = 0.008
			release = 0.04
			decay = 7.0
			sustain = 0.55
			h2 = 0.55            # the overtones carry the line on speakers with no low end
			h3 = 0.3
		V_PAD:
			attack = 0.45
			release = 0.7
			h2 = 0.35
			detune = 0.0035      # a second voice 6 cents up: slow beating instead of a static tone
		V_PLUCK:
			attack = 0.004
			release = 0.12
			decay = 9.0
			sustain = 0.12
			h2 = 0.3
		V_LEAD:
			attack = 0.02
			release = 0.25
			decay = 2.5
			sustain = 0.45
			h2 = 0.18
			h3 = 0.05
	var rel := int(release * rate)
	var total := span + rel
	var w := TAU * freq / rate
	var att := 1.0 / maxf(attack * rate, 1.0)
	var i := start % n
	if voice == V_PAD:
		# Long and low (nothing above 1.5 kHz): computed at half the rate and
		# interpolated, which halves the cost of the most expensive voice.
		var w2 := w * (1.0 + detune)
		var prev := 0.0
		for k: int in total / 2:
			var j := k * 2
			var env := minf(1.0, j * att)
			if j > span:
				env *= 1.0 - float(j - span) / rel
			var ph := w * j
			var v := amp * env * (0.6 * (sin(ph) + h2 * sin(2.0 * ph)) + 0.4 * sin(w2 * j))
			out[i] += 0.5 * (prev + v)
			i += 1
			if i >= n:
				i = 0
			out[i] += v
			i += 1
			if i >= n:
				i = 0
			prev = v
		return
	var fall := exp(-decay / rate)
	var d := 1.0
	for j: int in total:
		var env := minf(1.0, j * att) * (sustain + (1.0 - sustain) * d)
		d *= fall
		if j > span:
			env *= 1.0 - float(j - span) / rel
		var ph := w * j
		var s := sin(ph) + h2 * sin(2.0 * ph)
		if h3 > 0.0:
			s += h3 * sin(3.0 * ph)
		out[i] += amp * env * s
		i += 1
		if i >= n:
			i = 0


static func _stamp(out: PackedFloat32Array, hit: PackedFloat32Array, start: int, amp: float) -> void:
	if amp <= 0.0:
		return
	var n := out.size()
	var i := start % n
	for v: float in hit:
		out[i] += v * amp
		i += 1
		if i >= n:
			i = 0


## Kick: a sine falling from 120 to 48 Hz. No click on top.
static func _kick(rate: int) -> PackedFloat32Array:
	var n := int(rate * 0.26)
	var out := PackedFloat32Array()
	out.resize(n)
	var phase := 0.0
	for i: int in n:
		var t := float(i) / rate
		phase += TAU * (48.0 + 72.0 * exp(-t * 30.0)) / rate
		out[i] = sin(phase) * exp(-t * 13.0) * minf(1.0, t * 600.0) * minf(1.0, (n - i) / (rate * 0.02))
	return out


## Snare: low-passed noise (~2.5 kHz) over a 185 Hz body.
static func _snare(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 0.2)
	var out := PackedFloat32Array()
	out.resize(n)
	var lp := 0.0
	var a := 1.0 - exp(-TAU * 2500.0 / rate)
	for i: int in n:
		var t := float(i) / rate
		lp += (rng.randf() * 2.0 - 1.0 - lp) * a
		out[i] = (lp * 1.6 * exp(-t * 24.0) + 0.5 * sin(TAU * 185.0 * t) * exp(-t * 32.0)) * minf(1.0, t * 900.0) * minf(1.0, (n - i) / (rate * 0.02))
	return out


## Hat: a 35 ms noise tick, band-limited to roughly 3-7 kHz (high-passed, then
## low-passed) so it ticks without hissing.
static func _hat(rate: int, rng: RandomNumberGenerator) -> PackedFloat32Array:
	var n := int(rate * 0.035)
	var out := PackedFloat32Array()
	out.resize(n)
	var lo := 0.0
	var hi := 0.0
	var a_lo := 1.0 - exp(-TAU * 3000.0 / rate)
	var a_hi := 1.0 - exp(-TAU * 7000.0 / rate)
	for i: int in n:
		var t := float(i) / rate
		var x := rng.randf() * 2.0 - 1.0
		lo += (x - lo) * a_lo
		hi += ((x - lo) - hi) * a_hi
		out[i] = hi * exp(-t * 110.0) * minf(1.0, t * 3000.0)
	return out

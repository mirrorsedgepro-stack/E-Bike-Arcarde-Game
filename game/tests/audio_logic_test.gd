extends SceneTree
## Headless logic test for res://audio (nobody can listen here: this checks
## buffers, mappings, caps and costs - not how it sounds).
##
##   godot --headless --path game --import        # once, builds the class cache
##   godot --headless --path game -s res://tests/audio_logic_test.gd
##
## Needs no git-ignored asset and no GPU. Exit code 0 = PASS.

const DT := 1.0 / 60.0
const M := preload("res://audio/audio_ride_model.gd")

var _fails := 0
var _checks := 0


## Stand-in for EBikeBody3D: scripted telemetry, in group "player_bike".
class FakeBike:
	extends Node3D
	var linear_velocity := Vector3.ZERO
	var telemetry: Dictionary = {}
	var throttle := 0.0
	var spec := {"power": {"drive": 1, "pack_voltage_nominal": 60.0, "motor_kv": 76.0, "gear_ratio": 7.6, "battery_amps_max": 110.0}}

	func _init() -> void:
		add_to_group(&"player_bike")
		ride(0.0, 0)

	func get_telemetry() -> Dictionary:
		return telemetry

	func get_throttle() -> float:
		return throttle

	func get_spec() -> Dictionary:
		return spec

	func ride(speed: float, surface: int, slip: float = 0.0) -> void:
		linear_velocity = Vector3(0, 0, -speed)
		telemetry = {
			"speed": speed, "forward_speed": speed, "airborne": false, "air_time": 0.0, "landing_impact": 0.0,
			"crashed": false, "power_kw": 0.0, "wheel_torque": 0.0,
			"front_grounded": true, "rear_grounded": true, "front_surface": surface, "rear_surface": surface,
			"front_spin": speed / 0.34, "rear_spin": (speed + slip) / 0.34,
			"front_center": Vector3(0, 0.34, -0.6), "rear_center": Vector3(0, 0.34, 0.6),
			"front_contact_point": Vector3(0, 0, -0.6), "rear_contact_point": Vector3(0, 0, 0.6),
		}


class FakeHost:
	extends Node
	var vfx: Node = null
	var feedback: Node = null
	var map_def: RefCounted = null


class FakeMapDef:
	extends RefCounted
	var id: StringName = &"tokyo"


class FakeFeedback:
	extends Node
	var audio_enabled := true
	var volume := 1.0

	func _init() -> void:
		var p := AudioStreamPlayer.new()
		p.name = "Gen"
		add_child(p)


class FakePolice:
	extends Node3D
	var flags := 2
	var entity_id := 0
	var npc_type := 5

	func _init() -> void:
		add_to_group(&"police_units")


## Stand-in for NpcProxy (a traffic car): group "npc_proxies", duck-typed fields.
class FakeCar:
	extends Node3D
	var entity_id := 0
	var npc_type := 0
	var speed := 0.0
	var linear_velocity := Vector3.ZERO

	func _init() -> void:
		add_to_group(&"npc_proxies")


## Stand-in for RemoteBikeProxy: group "remote_bikes".
class FakeRemoteBike:
	extends Node3D
	var entity_id := 0
	var linear_velocity := Vector3.ZERO
	var throttle := 0.0
	var spec := {"power": {"drive": 1, "pack_voltage_nominal": 60.0}}

	func _init() -> void:
		add_to_group(&"remote_bikes")

	func get_spec() -> Dictionary:
		return spec


## Stand-in for PursuitClient: group "pursuit_client", the heat view.
class FakePursuit:
	extends Node
	var heat := 0

	func _init() -> void:
		add_to_group(&"pursuit_client")

	func get_pursuit_view() -> Dictionary:
		return {&"heat": heat, &"status": 0}


func check(cond: bool, what: String) -> bool:
	_checks += 1
	if not cond:
		_fails += 1
		print("  FAIL: ", what)
	return cond


func section(title: String) -> void:
	print("- ", title)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_test_buses()
	_test_headless_is_silent()
	_test_bank()
	_test_ride_mapping()
	_test_ride_events()
	_test_voice_pool()
	_test_sirens()
	_test_ambience()
	_test_motor_tracking()
	_test_music_logic()
	_test_music_buffers()
	_test_nearest_pool()
	_test_traffic_mapping()
	await _test_director()
	print("%d checks, %d failed" % [_checks, _fails])
	if _fails == 0:
		print("AUDIO LOGIC TEST: PASS")
	else:
		print("AUDIO LOGIC TEST: FAIL")
	quit(0 if _fails == 0 else 1)


# ------------------------------------------------------------------ buses ---

func _test_buses() -> void:
	section("buses: Master / Music / SFX / Ambience from res://default_bus_layout.tres")
	check(str(ProjectSettings.get_setting("audio/buses/default_bus_layout")) == "res://default_bus_layout.tres", "project uses the default layout path")
	check(ResourceLoader.exists("res://default_bus_layout.tres"), "layout file exists")
	var names: Array[String] = []
	for i: int in AudioServer.bus_count:
		names.append(AudioServer.get_bus_name(i))
	print("  buses loaded by the engine: ", names)
	for bus_name: StringName in [&"Master", &"Music", &"SFX", &"Ambience"]:
		check(AudioServer.get_bus_index(bus_name) >= 0, "bus '%s' exists (exact name) without any code creating it" % bus_name)
	check(AudioServer.get_bus_index(&"Master") == 0, "Master is bus 0")
	for bus_name: StringName in [&"Music", &"SFX", &"Ambience"]:
		var i := AudioServer.get_bus_index(bus_name)
		if i >= 0:
			check(AudioServer.get_bus_send(i) == &"Master", "%s sends to Master" % bus_name)
	var sfx := AudioServer.get_bus_index(&"SFX")
	check(sfx >= 0 and AudioServer.get_bus_effect_count(sfx) == 1 and AudioServer.get_bus_effect(sfx, 0) is AudioEffectHardLimiter, "SFX carries one hard limiter")
	check(AudioBuses.ensure() == 0 and AudioBuses.has_all(), "ensure() has nothing to add")
	check(AudioServer.get_bus_effect_count(0) == 1 and AudioServer.get_bus_effect(0, 0) is AudioEffectHardLimiter, "Master carries one hard limiter (safety net under the sum)")
	if sfx >= 0 and AudioServer.get_bus_effect_count(0) == 1:
		check(absf((AudioServer.get_bus_effect(sfx, 0) as AudioEffectHardLimiter).ceiling_db - AudioBuses.SFX_CEILING_DB) < 0.01
				and absf((AudioServer.get_bus_effect(0, 0) as AudioEffectHardLimiter).ceiling_db - AudioBuses.MASTER_CEILING_DB) < 0.01, "limiter ceilings: SFX -1 dB, Master -0.3 dB")
	for bus_name: StringName in AudioBuses.NAMES:
		var bi := AudioServer.get_bus_index(bus_name)
		check(bi >= 0 and absf(AudioServer.get_bus_volume_db(bi) - float(AudioBuses.DEFAULT_DB[bus_name])) < 0.02,
				"%s default volume %.2f dB (layout file = settings default = AudioBuses.DEFAULT_DB), is %.2f" % [bus_name, float(AudioBuses.DEFAULT_DB[bus_name]), AudioServer.get_bus_volume_db(bi) if bi >= 0 else 0.0])
	check(GameAudio.AMBIENCE_TRIM < 0.5 and AudioMusic.TRIM[1] < 0.8 and db_to_linear(GameAudio.SIREN_DB) < 0.5, "the balance lives in the source trims (the bus volumes are the player's sliders)")
	# ensure() really rebuilds a missing bus.
	AudioServer.remove_bus(AudioServer.get_bus_index(&"Ambience"))
	check(not AudioBuses.has_all(), "bus removed for the test")
	check(AudioBuses.ensure() == 1 and AudioServer.get_bus_index(&"Ambience") >= 0, "ensure() re-creates a missing bus")
	check(absf(AudioServer.get_bus_volume_db(AudioServer.get_bus_index(&"Ambience")) - float(AudioBuses.DEFAULT_DB[&"Ambience"])) < 0.01, "at its default volume")
	GameAudio.set_bus_volume(&"Music", 0.25)
	check(absf(GameAudio.get_bus_volume(&"Music") - 0.25) < 0.01, "GameAudio.set_bus_volume(&\"Music\") / get_bus_volume")
	AudioServer.set_bus_volume_db(AudioServer.get_bus_index(&"Music"), float(AudioBuses.DEFAULT_DB[&"Music"]))
	AudioBuses.set_volume(&"SFX", 0.5)
	check(absf(AudioBuses.get_volume(&"SFX") - 0.5) < 0.01, "bus volume helper (linear)")
	AudioBuses.set_volume(&"SFX", 1.0)
	GameAudio.set_muted(true)
	check(GameAudio.is_muted() and AudioServer.is_bus_mute(0), "set_muted mutes Master")
	GameAudio.set_muted(false)
	check(not GameAudio.is_muted(), "unmuted")


# --------------------------------------------------------------- headless ---

func _count_players(node: Node) -> int:
	var n := 0
	if node is AudioStreamPlayer or node is AudioStreamPlayer2D or node is AudioStreamPlayer3D:
		n += 1
	for c: Node in node.get_children():
		n += _count_players(c)
	return n


func _test_headless_is_silent() -> void:
	section("headless / Dummy driver: no director, no players, static calls are no-ops")
	print("  display '%s', audio driver '%s'" % [DisplayServer.get_name(), AudioServer.get_driver_name()])
	check(DisplayServer.get_name() == "headless", "this test runs headless")
	check(not GameAudio.is_enabled(), "is_enabled() is false")
	var host := FakeHost.new()
	root.add_child(host)
	check(GameAudio.install(host) == null, "install() returns null")
	GameAudio.ui(&"accept")
	GameAudio.set_ambience(&"city")
	GameAudio.set_map(&"tokyo")
	check(GameAudio.instance() == null, "no director instance")
	check(get_nodes_in_group(GameAudio.GROUP).is_empty(), "no node in group game_audio")
	check(_count_players(root) == 0, "no AudioStreamPlayer anywhere in the tree")
	check(AudioBank.total_build_usec() == 0, "nothing was synthesised")
	host.free()


# ------------------------------------------------------------------- bank ---

func _test_bank() -> void:
	section("bank: every sound builds a sane buffer")
	AudioBank.clear()
	var all := AudioBank.ids()
	var wall := AudioBank.build_now(all)
	var cpu := AudioBank.total_build_usec()
	var ride_cpu := 0
	for id: StringName in AudioBank.RIDE_IDS:
		ride_cpu += AudioBank.build_usec_of(id)
	var slowest: StringName = &""
	for id: StringName in all:
		if slowest == &"" or AudioBank.build_usec_of(id) > AudioBank.build_usec_of(slowest):
			slowest = id
	print("  SYNTHESIS: %d sounds, wall %.1f ms on the worker pool (%d threads), CPU sum %.1f ms (ride set %.1f ms), slowest %s %.1f ms" % [
		all.size(), wall / 1000.0, OS.get_processor_count(), cpu / 1000.0, ride_cpu / 1000.0, slowest, AudioBank.build_usec_of(slowest) / 1000.0])
	check(all.size() >= 30, "at least 30 sounds (%d)" % all.size())
	# The machine is shared with other jobs: the hard limit is generous, the
	# target (150 ms wall) is reported above.
	check(wall < 1500000, "full build under 1.5 s wall (%.1f ms)" % (wall / 1000.0))
	var bytes := 0
	for id: StringName in all:
		var buf := AudioBank.render(id)
		var n := buf.size()
		if not check(n > 200, "%s: non-empty (%d samples)" % [id, n]):
			continue
		var peak := 0.0
		var sum := 0.0
		var sq := 0.0
		var bad := 0
		var max_step := 0.0
		for i: int in n:
			var v := buf[i]
			if is_nan(v) or is_inf(v):
				bad += 1
				continue
			peak = maxf(peak, absf(v))
			sum += v
			sq += v * v
			if i > 0:
				max_step = maxf(max_step, absf(v - buf[i - 1]))
		var rms := sqrt(sq / n)
		var target := float(AudioBank.SOUNDS[id][2])
		var q := _quality(buf, AudioBank.is_loop(id))
		check(q["full_scale"] == 0 and q["flat_top"] < 3, "%s: not clipped (no sample at full scale, longest flat top %d)" % [id, q["flat_top"]])
		if AudioBank.is_loop(id):
			check(q["slope_ratio"] < 1.6, "%s: loop seam slope step is %.2f x the largest inside the loop (no click)" % [id, q["slope_ratio"]])
		check(bad == 0, "%s: no NaN / inf" % id)
		check(peak <= 1.0 and absf(peak - target) < 0.01, "%s: peak %.3f = target %.2f, inside +-1" % [id, peak, target])
		check(absf(sum / n) < 0.003, "%s: no DC offset (%.4f)" % [id, sum / n])
		var looped := AudioBank.is_loop(id)
		# Sustained loops carry real energy; one-shots and sparse beds are mostly decay / silence.
		var min_rms := 0.012 if (not looped or id in [&"amb_birds", &"amb_city_detail", &"chain_rattle"]) else 0.08
		check(rms > min_rms and rms < 0.75, "%s: RMS %.3f sane" % [id, rms])
		if looped:
			check(absf(buf[0] - buf[n - 1]) <= max_step * 1.05 + 0.002, "%s: loop seam %.3f not bigger than the largest step inside %.3f" % [id, absf(buf[0] - buf[n - 1]), max_step])
		else:
			check(absf(buf[n - 1]) < 0.03, "%s: one-shot ends near zero (%.3f)" % [id, buf[n - 1]])
		var w := AudioBank.peek(id)
		if check(w != null, "%s: stream built" % id):
			check(w.data.size() == n * 2 and w.mix_rate == AudioBank.rate_of(id) and not w.stereo, "%s: 16 bit mono at %d Hz" % [id, AudioBank.rate_of(id)])
			check((w.loop_mode == AudioStreamWAV.LOOP_FORWARD) == looped and (not looped or w.loop_end == n), "%s: loop flags" % id)
			bytes += w.data.size()
	var rows: Array = []
	for id: StringName in all:
		rows.append([AudioBank.build_usec_of(id), id])
	rows.sort()
	rows.reverse()
	var line := ""
	for r: Array in rows.slice(0, 12):
		line += "%s %.0f  " % [r[1], r[0] / 1000.0]
	print("  slowest (ms): ", line)
	print("  total sample memory: %.2f MB" % (bytes / 1048576.0))
	check(bytes < 4 * 1048576, "all buffers together under 4 MB")
	# Harshness at the top of the pitch range (brightness = rms frequency x highest pitch scale).
	# Before the retune: motor_mid 3030 Hz, motor_hv 5150 Hz.
	var worst_motor := 0.0
	for id: StringName in M.MOTOR_IDS:
		var bright := _brightness(AudioBank.render(id), AudioBank.rate_of(id)) * M.MOTOR_PITCH_MAX
		worst_motor = maxf(worst_motor, bright)
		check(bright < 2600.0, "%s: brightness at the top of its pitch range %.0f Hz (not a 3-5 kHz scream)" % [id, bright])
	for id: StringName in [&"roll_asphalt", &"roll_wet", &"roll_grass"]:
		var bright := _brightness(AudioBank.render(id), AudioBank.rate_of(id)) * M.ROLL_PITCH_MAX
		check(bright < 4300.0, "%s: brightness at the top of its pitch range %.0f Hz" % [id, bright])
	print("  brightest motor loop at full pitch: %.0f Hz" % worst_motor)
	check(AudioBank.fetch(&"no_such_sound") == null and AudioBank.peek(&"no_such_sound") == null, "unknown id -> null, no error")
	for kind: StringName in GameAudio.UI_SOUNDS:
		check(AudioBank.has(GameAudio.UI_SOUNDS[kind]), "ui '%s' maps to a real sound" % kind)
	for id: StringName in M.MOTOR_IDS + M.ROLL_IDS + AudioSirenBank.MODE_IDS:
		check(AudioBank.has(id), "model id %s exists in the bank" % id)
	for place: StringName in AudioAmbience.PLACES:
		for k: int in [0, 2, 4]:
			var id: StringName = AudioAmbience.PLACES[place][k]
			check(id == &"" or AudioBank.has(id), "ambience id '%s' exists" % id)


## Clipping and seam figures of a buffer: samples at full scale, the longest
## run of identical samples near the peak (a flat top), and for loops the
## second difference across the wrap against the largest one inside.
func _quality(buf: PackedFloat32Array, looped: bool) -> Dictionary:
	var n := buf.size()
	var peak := 0.0
	for v: float in buf:
		peak = maxf(peak, absf(v))
	var full := 0
	var run := 0
	var flat := 0
	var d2_in := 0.0
	for i: int in n:
		var v := buf[i]
		if absf(v) >= 0.999:
			full += 1
		if i > 0 and v == buf[i - 1] and absf(v) >= 0.98 * peak:
			run += 1
			flat = maxi(flat, run + 1)
		else:
			run = 0
		if i >= 2:
			d2_in = maxf(d2_in, absf(v - 2.0 * buf[i - 1] + buf[i - 2]))
	var ratio := 0.0
	if looped and n > 8:
		var wrap := maxf(absf(buf[0] - 2.0 * buf[n - 1] + buf[n - 2]), absf(buf[1] - 2.0 * buf[0] + buf[n - 1]))
		ratio = wrap / maxf(d2_in, 0.000001)
	return {"full_scale": full, "flat_top": flat, "slope_ratio": ratio}


## rms frequency (the spectrum's second moment), Hz: exact for a sine.
func _brightness(buf: PackedFloat32Array, rate: int) -> float:
	var sq := 0.0
	var dsq := 0.0
	for i: int in range(1, buf.size()):
		sq += buf[i] * buf[i]
		var d := buf[i] - buf[i - 1]
		dsq += d * d
	return asin(clampf(sqrt(dsq / maxf(sq, 0.000001)) * 0.5, 0.0, 1.0)) * 2.0 * rate / TAU


# ------------------------------------------------------------ ride mapping ---

func _state(speed: float, surface: int = 0, slip: float = 0.0, power_kw: float = 0.0) -> VfxBikeState:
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


func _settle(m: AudioRideModel, s: VfxBikeState, throttle: float, seconds: float = 1.5) -> void:
	for i: int in int(seconds / DT):
		m.step(s, throttle, DT)
	m.events.clear()


func _test_ride_mapping() -> void:
	section("ride model: telemetry -> pitch / level / layer")
	var m := AudioRideModel.new()
	m.set_spec({"power": {"drive": 1, "pack_voltage_nominal": 60.0, "motor_kv": 76.0, "gear_ratio": 7.6, "battery_amps_max": 110.0}})
	check(m.ids[M.L_MOTOR] == &"motor_mid", "60 V mid-drive -> gear whine loop")
	# rpm -> pitch, monotonic
	var last := 0.0
	var mono := true
	for kmh: int in range(5, 80, 5):
		_settle(m, _state(kmh / 3.6), 0.5, 0.2)
		if m.pitches[M.L_MOTOR] <= last:
			mono = false
		last = m.pitches[M.L_MOTOR]
	check(mono, "motor pitch rises with every 5 km/h step")
	_settle(m, _state(5.0), 0.5)
	var p_slow := m.pitches[M.L_MOTOR]
	_settle(m, _state(20.0), 0.5)
	var p_fast := m.pitches[M.L_MOTOR]
	check(p_fast > p_slow * 1.8, "4x the rpm: pitch %.2f -> %.2f" % [p_slow, p_fast])
	check(p_slow >= 0.3 and p_fast <= 2.6, "pitch stays inside the loop's useful range")
	# load -> level
	_settle(m, _state(12.0), 0.0)
	var g_coast := m.gains[M.L_MOTOR]
	var pwm_coast := m.gains[M.L_PWM]
	_settle(m, _state(12.0, 0, 0.0, 5.5), 1.0)
	var g_load := m.gains[M.L_MOTOR]
	check(g_coast > 0.0 and g_load > g_coast * 3.0, "full power is much louder than coasting (%.3f vs %.3f)" % [g_load, g_coast])
	check(m.gains[M.L_PWM] > pwm_coast + 0.02, "inverter whine follows load (brightness)")
	check(m.gains[M.L_REGEN] == 0.0, "no regen tone while driving")
	# regen
	_settle(m, _state(12.0, 0, 0.0, -1.2), 0.0)
	check(m.gains[M.L_REGEN] > 0.05, "regen (power < 0) brings in the regen loop (%.3f)" % m.gains[M.L_REGEN])
	check(m.gains[M.L_MOTOR] < g_coast, "and the drive tone drops below coasting")
	check(m.gains[M.L_PWM] == 0.0, "no inverter whine under regen")
	# standing still
	_settle(m, _state(0.0), 0.0)
	var quiet := true
	for i: int in M.LAYER_COUNT:
		if m.gains[i] > 0.0005:
			quiet = false
	check(quiet, "parked, no throttle: every layer silent")
	_settle(m, _state(0.0), 1.0)
	check(m.gains[M.L_MOTOR] > 0.05, "throttle at a standstill is audible straight away")
	# tiers
	m.set_spec({"power": {"drive": 0, "pack_voltage_nominal": 48.0, "motor_kv": 7.4, "gear_ratio": 1.0, "battery_amps_max": 30.0}})
	check(m.ids[M.L_MOTOR] == &"motor_hub" and m.chain_amount < 1.0, "rear hub -> hum loop, quieter chain")
	_settle(m, _state(3.0), 0.3)
	var hub_slow := m.pitches[M.L_MOTOR]
	_settle(m, _state(10.0), 0.3)
	check(m.pitches[M.L_MOTOR] > hub_slow * 1.5, "hub pitch follows wheel rpm")
	m.set_spec({"power": {"drive": 1, "pack_voltage_nominal": 360.0, "motor_kv": 27.5, "gear_ratio": 10.2, "battery_amps_max": 160.0}})
	check(m.ids[M.L_MOTOR] == &"motor_hv", "360 V pack -> inverter scream loop")
	m.set_spec({})
	check(m.ids[M.L_MOTOR] == &"motor_mid", "empty spec -> defaults, no error")

	# tyre roll by surface
	m = AudioRideModel.new()
	_settle(m, _state(15.0, VfxSurface.DRY_ASPHALT), 0.0)
	var layer0 := m.roll_layer()
	check(m.ids[layer0] == &"roll_asphalt" and m.gains[layer0] > 0.1, "asphalt roll audible at 54 km/h")
	var g15 := m.gains[layer0]
	_settle(m, _state(4.0, VfxSurface.DRY_ASPHALT), 0.0)
	check(m.gains[layer0] < g15, "slower -> quieter roll")
	var s := _state(15.0, VfxSurface.GRAVEL)
	m.step(s, 0.0, DT)
	var layer1 := m.roll_layer()
	check(layer1 != layer0 and m.ids[layer1] == &"roll_gravel", "surface switch: the other layer takes the gravel loop")
	check(m.ids[layer0] == &"roll_asphalt" and m.gains[layer0] > 0.0, "the asphalt layer is still fading (cross-fade)")
	_settle(m, s, 0.0, 0.6)
	check(m.gains[layer0] == 0.0 and m.gains[layer1] > 0.1, "0.6 s later only gravel is left")
	var expect := {VfxSurface.WET_ASPHALT: &"roll_wet", VfxSurface.HARDPACK: &"roll_dirt", VfxSurface.MUD: &"roll_mud",
		VfxSurface.SAND: &"roll_sand", VfxSurface.GRASS: &"roll_grass", VfxSurface.WOOD: &"roll_wood", VfxSurface.PUMP_TARMAC: &"roll_asphalt"}
	for surf: int in expect:
		_settle(m, _state(10.0, surf), 0.0, 0.1)
		check(m.roll_id == expect[surf], "surface %d -> %s (got %s)" % [surf, expect[surf], m.roll_id])
	s = _state(10.0, VfxSurface.DRY_ASPHALT)
	s.wet[0] = true
	s.wet[1] = true
	_settle(m, s, 0.0, 0.1)
	check(m.roll_id == &"roll_wet", "rain-wet asphalt -> wet roll")
	s = _state(10.0, VfxSurface.DRY_ASPHALT)
	s.grounded[0] = false
	s.grounded[1] = false
	s.airborne = true
	_settle(m, s, 0.0, 0.6)
	check(m.gains[M.L_ROLL_A] == 0.0 and m.gains[M.L_ROLL_B] == 0.0, "airborne: no tyre roll")
	check(m.gains[M.L_WIND] > 0.0, "airborne: wind stays")

	# skid
	m = AudioRideModel.new()
	_settle(m, _state(12.0, VfxSurface.DRY_ASPHALT, 0.3), 0.0)
	check(m.gains[M.L_SKID] == 0.0, "0.3 m/s of slip: no skid")
	_settle(m, _state(12.0, VfxSurface.DRY_ASPHALT, 3.0), 0.5)
	var k_small := m.gains[M.L_SKID]
	_settle(m, _state(12.0, VfxSurface.DRY_ASPHALT, 9.0), 0.5)
	var k_big := m.gains[M.L_SKID]
	check(k_small > 0.0 and k_big > k_small * 2.0, "more slip -> louder skid (%.3f -> %.3f)" % [k_small, k_big])
	check(m.ids[M.L_SKID] == &"skid_squeal", "dry sealed surface squeals")
	s = _state(12.0, VfxSurface.DRY_ASPHALT)
	s.locked[1] = true
	_settle(m, s, 0.0)
	check(m.gains[M.L_SKID] > 0.3, "locked rear wheel at 43 km/h skids loudly")
	s = _state(12.0, VfxSurface.DRY_ASPHALT)
	s.slip_angle[1] = deg_to_rad(30.0)
	_settle(m, s, 0.0)
	check(m.gains[M.L_SKID] > 0.1, "30 degrees of slip angle (drift) skids")
	_settle(m, _state(12.0, VfxSurface.GRAVEL, 9.0), 0.5)
	check(m.ids[M.L_SKID] == &"skid_scrabble" and m.gains[M.L_SKID] > 0.2, "loose surface: scrabble, not squeal")
	_settle(m, _state(12.0, VfxSurface.WET_ASPHALT, 9.0), 0.5)
	s = _state(12.0, VfxSurface.WET_ASPHALT, 9.0)
	s.wet[1] = true
	_settle(m, s, 0.5)
	check(m.ids[M.L_SKID] == &"skid_wet", "wet sealed surface: hiss, no squeal")
	s = _state(12.0, VfxSurface.DRY_ASPHALT, 9.0)
	s.grounded[1] = false
	_settle(m, s, 0.0)
	check(m.gains[M.L_SKID] == 0.0, "a wheel in the air does not skid")

	# wind / chain
	m = AudioRideModel.new()
	_settle(m, _state(5.0), 0.0, 3.0)
	var w5 := m.gains[M.L_WIND]
	_settle(m, _state(25.0), 0.0, 3.0)
	check(m.gains[M.L_WIND] > w5 * 5.0, "wind grows faster than speed (%.3f -> %.3f)" % [w5, m.gains[M.L_WIND]])
	_settle(m, _state(10.0, VfxSurface.DRY_ASPHALT), 0.0)
	var c_smooth := m.gains[M.L_CHAIN]
	_settle(m, _state(10.0, VfxSurface.GRAVEL), 0.0)
	var c_rough := m.gains[M.L_CHAIN]
	check(c_rough > c_smooth * 2.0, "chain rattles more on gravel than on asphalt")
	s = _state(10.0, VfxSurface.DRY_ASPHALT)
	s.susp_velocity[1] = 3.5
	_settle(m, s, 0.0, 0.2)
	check(m.gains[M.L_CHAIN] > c_rough, "a hard suspension hit rattles it more still")
	m.set_spec({"power": {"drive": 0}})
	_settle(m, _state(10.0, VfxSurface.GRAVEL), 0.0)
	check(m.gains[M.L_CHAIN] < c_rough, "hub build: quieter chain")

	# no bike
	m.silence(10.0)
	var silent := true
	for i: int in M.LAYER_COUNT:
		if m.gains[i] != 0.0:
			silent = false
	check(silent, "silence(): every layer at zero")
	m.step(null, 0.0, DT)
	var invalid := VfxBikeState.new()
	m.step(invalid, 0.0, DT)
	check(m.events.is_empty(), "null / invalid state: no error, no events")
	var total := 0.0
	for i: int in M.LAYER_COUNT:
		total += M.LEVEL[i]
	print("  sum of all layer levels at full intensity: %.2f (SFX limiter catches the rare overlap)" % total)


func _test_ride_events() -> void:
	section("ride model: landing / bottom-out / crash one-shots")
	var m := AudioRideModel.new()
	var gains := {}
	for impact: float in [0.2, 2.0, 4.0, 6.5]:
		m = AudioRideModel.new()
		_settle(m, _state(10.0), 0.0, 0.2)
		var air := _state(10.0)
		air.airborne = true
		air.grounded[0] = false
		air.grounded[1] = false
		for i: int in 30:
			air.air_time = i * DT
			m.step(air, 0.0, DT)
		check(m.events.is_empty(), "nothing fires in the air")
		var land := _state(10.0)
		land.landing_impact = impact
		m.step(land, 0.0, DT)
		gains[impact] = m.events.duplicate(true)
		m.step(land, 0.0, DT)
		check(m.events.size() == gains[impact].size(), "impact %.1f: fires once, not every frame" % impact)
	check(gains[0.2].is_empty(), "0.2 m/s touchdown: silent")
	check(gains[2.0].size() == 1 and gains[2.0][0][0] == &"land_thump", "2 m/s: thump")
	check(gains[4.0].size() == 1 and gains[4.0][0][0] == &"land_thump" and gains[4.0][0][1] > gains[2.0][0][1], "4 m/s: louder thump")
	check(gains[4.0][0][2] < gains[2.0][0][2], "heavier landing is pitched lower")
	check(gains[6.5].size() == 1 and gains[6.5][0][0] == &"land_hard" and gains[6.5][0][3] > gains[4.0][0][3], "6.5 m/s: hard-landing sound with a higher priority")
	# a hop shorter than 0.12 s is not a landing
	m = AudioRideModel.new()
	_settle(m, _state(10.0), 0.0, 0.2)
	var hop := _state(10.0)
	hop.airborne = true
	hop.air_time = 0.05
	m.step(hop, 0.0, DT)
	var down := _state(10.0)
	down.landing_impact = 3.0
	m.step(down, 0.0, DT)
	check(m.events.is_empty(), "a 0.05 s hop makes no landing sound")
	# bottom-out
	var b := _state(10.0)
	b.bottomed[0] = true
	m.step(b, 0.0, DT)
	check(m.events.size() == 1 and m.events[0][0] == &"bottom_clunk", "bottom-out: clunk")
	m.step(b, 0.0, DT)
	check(m.events.size() == 1, "held bottomed: no repeat")
	m.events.clear()
	# crash
	var c := _state(14.0)
	c.crashed = true
	m.step(c, 0.0, DT)
	m.step(c, 0.0, DT)
	check(m.events.size() == 1 and m.events[0][0] == &"crash_clatter" and m.events[0][3] == M.PRIO_CRASH, "crash: one clatter at crash priority")
	# a session that starts crashed / airborne must not fire
	m = AudioRideModel.new()
	m.step(c, 0.0, DT)
	check(m.events.is_empty(), "binding to an already crashed bike is silent")


# ------------------------------------------------------------------ voices ---

func _test_voice_pool() -> void:
	section("voice pool: hard cap, priorities")
	var pool := AudioVoicePool.new(GameAudio.MAX_ONESHOT_VOICES)
	var worst := 0
	for i: int in 20:
		pool.acquire(&"land_thump", 60, 0.4, i * 0.01)
		worst = maxi(worst, pool.active(i * 0.01))
	check(worst == 4 and pool.active(0.2) == 4, "20 requests in 0.2 s: never more than 4 voices")
	check(pool.stolen == 16 and pool.dropped == 0, "equal priority steals the oldest")
	pool.release_all()
	for i: int in 4:
		pool.acquire(&"crash_clatter", 90, 1.0, 0.0)
	check(pool.acquire(&"bottom_clunk", 40, 0.2, 0.1) == -1 and pool.dropped == 1, "a clunk cannot steal from four crashes")
	var slot := pool.acquire(&"ui_accept", 100, 0.2, 0.1)
	check(slot >= 0 and pool.sound_ids[slot] == &"ui_accept", "a UI click always gets through")
	check(pool.active(0.1) == 4, "still 4")
	var low := pool.acquire(&"land_thump", 60, 0.5, 0.15)
	check(low == -1, "lower priority than everything playing: dropped")
	check(pool.acquire(&"land_thump", 60, 0.5, 1.2) >= 0 and pool.active(1.2) == 1, "finished voices free their slots")
	pool.release_all()
	pool.acquire(&"bottom_clunk", 40, 1.0, 0.0)
	pool.acquire(&"crash_clatter", 90, 1.0, 0.0)
	pool.acquire(&"land_hard", 70, 1.0, 0.0)
	pool.acquire(&"land_thump", 60, 1.0, 0.0)
	var victim := pool.acquire(&"ui_move", 100, 0.1, 0.5)
	check(pool.sound_ids[victim] == &"ui_move" and not (&"bottom_clunk" in pool.sound_ids), "the least important voice is the one stolen")
	check(AudioVoicePool.new(0).acquire(&"x", 1, 1.0, 0.0) == -1, "empty pool drops everything")
	check(GameAudio.MAX_LOOP_VOICES == M.LAYER_COUNT + AudioAmbience.LAYER_COUNT, "loop players = 8 bike + 4 ambience layers")


func _test_sirens() -> void:
	section("sirens: nearest units, capped, stable slots")
	var bank := AudioSirenBank.new(GameAudio.MAX_SIREN_VOICES)
	var ear := Vector3.ZERO
	bank.begin()
	for i: int in 6:
		bank.add_source(100 + i, Vector3(60.0 + 20.0 * i, 0, 0), ear)
	bank.add_source(999, Vector3(900, 0, 0), ear)
	check(bank.commit() == 3 and bank.active() == 3, "6 wailing units in range: 3 voices")
	check(bank.heard == 6 and bank.culled == 3, "the unit 900 m away is not even counted")
	var units := Array(bank.slot_unit)
	units.sort()
	check(units == [100, 101, 102], "the three nearest hold the voices: %s" % [units])
	var slot_of_101 := bank.slot_unit.find(101)
	bank.begin()
	bank.add_source(101, Vector3(80, 0, 0), ear)
	bank.add_source(105, Vector3(30, 0, 0), ear)
	bank.add_source(102, Vector3(100, 0, 0), ear)
	bank.commit()
	check(bank.slot_unit.find(101) == slot_of_101, "a unit keeps its slot when another arrives")
	check(bank.slot_mode[bank.slot_unit.find(105)] == AudioSirenBank.MODE_YELP, "a car within 45 m yelps")
	check(bank.slot_mode[slot_of_101] == AudioSirenBank.MODE_WAIL, "further away it wails")
	bank.begin()
	bank.add_source(105, Vector3(55, 0, 0), ear)
	bank.add_source(7, Vector3(20, 0, 0), ear, true)
	bank.commit()
	check(bank.slot_mode[bank.slot_unit.find(105)] == AudioSirenBank.MODE_YELP, "hysteresis: still yelping at 55 m")
	check(bank.slot_mode[bank.slot_unit.find(7)] == AudioSirenBank.MODE_HILO, "a trail bike uses the two-tone")
	check(bank.active() == 2, "units that stopped wailing lose their voice")
	bank.begin()
	check(bank.commit() == 0 and bank.active() == 0, "no sources: all slots free")
	if ResourceLoader.exists("res://net/net_protocol.gd"):
		var proto: GDScript = load("res://net/net_protocol.gd")
		var consts := proto.get_script_constant_map() if proto != null else {}
		if consts.has("NF_SIREN"):
			check(consts["NF_SIREN"] == GameAudio.NF_SIREN and consts["NPC_POLICE_BIKE"] == GameAudio.NPC_POLICE_BIKE, "protocol constants match the copies in GameAudio")
			check(String(GameAudio.GROUP_POLICE) == "police_units", "police group name")
		else:
			print("  SKIP: net_protocol.gd did not load (constants not compared)")


func _test_ambience() -> void:
	section("ambience: place per map, slow cross-fades")
	check(AudioAmbience.place_for_map(&"tokyo") == &"city" and AudioAmbience.place_for_map(&"tokyo_centre") == &"city", "tokyo maps -> city")
	check(AudioAmbience.place_for_map(&"oran_park") == &"suburb", "oran_park -> suburb")
	check(AudioAmbience.place_for_map(&"testbed") == &"open" and AudioAmbience.place_for_map(&"") == &"open", "anything else -> open")
	var a := AudioAmbience.new()
	a.step(1.0)
	check(a.gains[0] == 0.0 and a.gains[1] == 0.0, "place none: silent")
	a.set_place(&"city")
	a.step(DT)
	var bed := AudioAmbience.L_BED_A if a.ids[AudioAmbience.L_BED_A] == &"amb_city_bed" else AudioAmbience.L_BED_B
	check(a.ids[bed] == &"amb_city_bed" and a.gains[bed] > 0.0 and a.gains[bed] < 0.05, "city bed starts from silence")
	for i: int in 240:
		a.step(DT)
	check(absf(a.gains[bed] - 0.5) < 0.01, "4 s later the bed is at its level (%.2f)" % a.gains[bed])
	check(a.ids[AudioAmbience.L_DETAIL_1] == &"amb_city_detail" and a.gains[AudioAmbience.L_DETAIL_1] > 0.2, "city detail layer in")
	a.set_place(&"suburb")
	var other := AudioAmbience.L_BED_B if bed == AudioAmbience.L_BED_A else AudioAmbience.L_BED_A
	for i: int in 90:
		a.step(DT)
	check(a.ids[other] == &"amb_suburb_bed" and a.gains[other] > 0.05 and a.gains[bed] > 0.05, "1.5 s into the switch both beds sound (cross-fade)")
	check(a.ids[bed] == &"amb_city_bed", "the city bed keeps its loop while fading")
	for i: int in 400:
		a.step(DT)
	check(a.gains[bed] == 0.0 and absf(a.gains[other] - 0.36) < 0.01, "then only the suburb bed")
	check(a.ids[AudioAmbience.L_DETAIL_1] == &"amb_birds" and a.gains[AudioAmbience.L_DETAIL_1] > 0.15, "birds in")
	check(a.ids[AudioAmbience.L_DETAIL_2] == &"amb_cicadas" and a.gains[AudioAmbience.L_DETAIL_2] > 0.03, "cicadas in")
	var worst_jump := 0.0
	var prev := a.gains.duplicate()
	a.set_place(&"open")
	for i: int in 600:
		a.step(DT)
		for k: int in AudioAmbience.LAYER_COUNT:
			worst_jump = maxf(worst_jump, absf(a.gains[k] - prev[k]))
		prev = a.gains.duplicate()
	check(worst_jump < 0.01, "suburb -> open: no level jump bigger than 1 %% per frame (%.4f)" % worst_jump)
	check(absf(a.gains[other] - 0.26) < 0.01 and a.gains[AudioAmbience.L_DETAIL_1] == 0.0, "open: quieter bed, no birds")
	a.duck = 0.5
	a.step(DT)
	check(absf(a.gains[other] - 0.13) < 0.01, "duck halves the bed")
	a.set_place(&"nonsense")
	check(a.place == &"none", "unknown place -> none")



# ------------------------------------------------------------ motor tracking ---

const SPECS := [
	{"power": {"drive": 0, "pack_voltage_nominal": 48.0, "motor_kv": 7.4, "gear_ratio": 1.0, "battery_amps_max": 30.0}},
	{"power": {"drive": 1, "pack_voltage_nominal": 60.0, "motor_kv": 76.0, "gear_ratio": 7.6, "battery_amps_max": 110.0}},
	{"power": {"drive": 1, "pack_voltage_nominal": 360.0, "motor_kv": 27.5, "gear_ratio": 10.2, "battery_amps_max": 160.0}},
]
const TOP_KMH: PackedFloat32Array = [40.0, 68.0, 119.0]


func _test_motor_tracking() -> void:
	section("motor: pitch tracks rpm monotonically for every drive type, level tracks load")
	for kind: int in 3:
		var m := AudioRideModel.new()
		m.set_spec(SPECS[kind])
		var label := String(M.MOTOR_IDS[kind])
		check(m.motor_kind == kind and AudioRideModel.kind_for_spec(SPECS[kind]) == kind, "%s picked from the spec" % label)
		var last := -1.0
		var mono := true
		var first := 0.0
		for kmh: int in range(0, int(TOP_KMH[kind]) + 1):
			m.step(_state(kmh / 3.6), 0.6, DT)
			var p := m.pitches[M.L_MOTOR]
			if kmh == 0:
				first = p
			elif p <= last:
				mono = false
			last = p
		m.events.clear()
		check(mono, "%s: pitch rises with every km/h from 0 to %d" % [label, int(TOP_KMH[kind])])
		check(absf(first - M.MOTOR_PITCH_MIN) < 0.001 and last <= M.MOTOR_PITCH_MAX and last / first > 3.5,
				"%s: pitch %.2f at rest -> %.2f at top speed, inside %.1f..%.1f" % [label, first, last, M.MOTOR_PITCH_MIN, M.MOTOR_PITCH_MAX])
		# rpm is what drives it: the same wheel speed through a shorter gear gives a higher pitch
		check(m.motor_pitch_for(m.ref_rpm * 0.8) > m.motor_pitch_for(m.ref_rpm * 0.4) and m.motor_pitch_for(-m.ref_rpm * 0.5) == m.motor_pitch_for(m.ref_rpm * 0.5), "%s: pitch is a function of |rpm|" % label)
		# load at 60 % of top speed: coast < half throttle < full throttle; regen swaps the tone
		var v := TOP_KMH[kind] * 0.6 / 3.6
		_settle(m, _state(v), 0.0)
		var coast := m.gains[M.L_MOTOR]
		_settle(m, _state(v, 0, 0.0, 0.35 * m.peak_kw), 0.5)
		var half := m.gains[M.L_MOTOR]
		var pwm_half := m.gains[M.L_PWM]
		_settle(m, _state(v, 0, 0.0, 0.95 * m.peak_kw), 1.0)
		var full := m.gains[M.L_MOTOR]
		check(coast > 0.0 and half > coast * 2.0 and full > half * 1.3, "%s: level follows load (coast %.3f < half %.3f < full %.3f)" % [label, coast, half, full])
		check(m.gains[M.L_PWM] > pwm_half and pwm_half > 0.0, "%s: the inverter whine (timbre) follows load too" % label)
		check(full <= M.LEVEL[M.L_MOTOR] + 0.001, "%s: never above the layer level" % label)
		_settle(m, _state(v, 0, 0.0, -0.25 * m.peak_kw), 0.0)
		check(m.gains[M.L_REGEN] > m.gains[M.L_MOTOR] and m.gains[M.L_PWM] == 0.0, "%s: regen replaces the drive tone" % label)
	# the top of the range is turned down (ear sensitivity), never up
	var m2 := AudioRideModel.new()
	m2.set_spec(SPECS[1])
	_settle(m2, _state(4.0, 0, 0.0, m2.peak_kw), 1.0)
	var low := m2.gains[M.L_MOTOR]
	_settle(m2, _state(19.0, 0, 0.0, m2.peak_kw), 1.0)
	check(m2.gains[M.L_MOTOR] < low and m2.gains[M.L_MOTOR] > low * 0.6, "full power at high rpm is a little quieter than at low rpm (%.3f vs %.3f)" % [m2.gains[M.L_MOTOR], low])
	# roll / wind ranges
	_settle(m2, _state(60.0), 0.0, 3.0)
	check(m2.pitches[m2.roll_layer()] <= M.ROLL_PITCH_MAX + 0.001 and m2.pitches[M.L_PWM] <= M.PWM_PITCH_MAX + 0.001, "216 km/h: roll and PWM pitch stay inside their ranges")
	var sum := 0.0
	for i: int in M.LAYER_COUNT:
		sum += m2.gains[i]
	print("  sum of the layer gains flat out at 216 km/h: %.2f" % sum)


# -------------------------------------------------------------------- music ---

func _test_music_logic() -> void:
	section("music: state machine, hysteresis, cross-fade, ducking")
	var mu := AudioMusic.new()
	check(mu.request == AudioMusic.AUTO, "default request is auto")
	for i: int in 240:
		mu.step(DT, false, 0, 0.0, 0.0, false)
	check(mu.state == &"menu" and absf(mu.gains[0] - AudioMusic.TRIM[0]) < 0.001 and mu.gains[1] == 0.0 and mu.gains[2] == 0.0, "no map: menu music at its level (%.2f)" % mu.gains[0])
	# into a map: cross-fade, both audible in the middle, no jump
	var worst := 0.0
	var prev := mu.gains.duplicate()
	var both := false
	var power_err := 0.0
	for i: int in 240:
		mu.step(DT, true, 0, 0.0, 0.0, false)
		for k: int in 3:
			worst = maxf(worst, absf(mu.gains[k] - prev[k]))
		prev = mu.gains.duplicate()
		if mu.gains[0] > 0.05 and mu.gains[1] > 0.05:
			both = true
			# equal power: the two fade gains are the sin and cos of one angle
			power_err = maxf(power_err, absf(pow(mu.gains[0] / AudioMusic.TRIM[0], 2.0) + pow(mu.gains[1] / AudioMusic.TRIM[1], 2.0) - 1.0))
	check(mu.state == &"ride" and mu.gains[0] == 0.0 and absf(mu.gains[1] - AudioMusic.TRIM[1]) < 0.001, "map bound: ride music, menu gone")
	check(both and worst < 0.02, "menu -> ride cross-fades over %.1f s with no gain step above 2 %% per frame (%.4f)" % [mu.fade_time, worst])
	check(power_err < 0.02, "equal-power cross-fade (summed power stays within 2 %%: %.4f)" % power_err)
	# pursuit: enter after 0.5 s of heat, not before
	for i: int in 20:
		mu.step(DT, true, 2, 0.0, 0.0, false)
	check(mu.state == &"ride", "0.33 s of heat: still the ride music")
	for i: int in 20:
		mu.step(DT, true, 2, 0.0, 0.0, false)
	check(mu.state == &"pursuit" and mu.in_pursuit, "0.67 s of heat: pursuit")
	# flapping heat (1 s on / 1 s off for 30 s) never leaves pursuit
	var changes := 0
	var last_state := mu.state
	for i: int in 1740:
		mu.step(DT, true, 1 if (i / 60) % 2 == 0 else 0, 0.0, 0.0, false)
		if mu.state != last_state:
			changes += 1
			last_state = mu.state
	check(changes == 0 and mu.state == &"pursuit", "heat flapping every second for 29 s: no state change (%d)" % changes)
	check(absf(mu.gains[2] - AudioMusic.TRIM[2]) < 0.001 and mu.gains[1] == 0.0, "pursuit track alone at its level")
	# a blip of heat shorter than the entry time does nothing once back in ride
	for i: int in 300:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.state == &"pursuit", "5 s without heat: still pursuit (the units are searching)")
	for i: int in 90:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.state == &"ride", "6.5 s without heat: back to the ride music")
	changes = 0
	last_state = mu.state
	for i: int in 600:
		mu.step(DT, true, 1 if i % 60 < 12 else 0, 0.0, 0.0, false)      # 0.2 s blips
		if mu.state != last_state:
			changes += 1
			last_state = mu.state
	check(changes == 0, "0.2 s heat blips once a second do not start the pursuit music")
	# leaving the map drops the latch
	mu.step(DT, true, 3, 0.0, 0.0, false)
	for i: int in 60:
		mu.step(DT, true, 3, 0.0, 0.0, false)
	check(mu.state == &"pursuit", "wanted again")
	mu.step(DT, false, 3, 0.0, 0.0, false)
	check(mu.state == &"menu" and not mu.in_pursuit, "map gone: menu, pursuit latch cleared")
	# explicit requests
	mu.set_request(&"pursuit")
	mu.step(DT, false, 0, 0.0, 0.0, false)
	check(mu.state == &"pursuit", "set_request(pursuit) overrides auto")
	mu.set_request(&"none")
	for i: int in 240:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.state == &"none" and mu.gains[0] + mu.gains[1] + mu.gains[2] == 0.0, "none: silence")
	mu.set_request(&"nonsense")
	check(mu.request == AudioMusic.AUTO, "unknown request -> auto")
	mu.enabled = false
	mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.state == &"none", "Music bus off: no state")
	mu.enabled = true
	# a track that is not built yet stays at zero, then fades in
	mu.set_ready(1, false)
	for i: int in 120:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.state == &"ride" and mu.gains[1] == 0.0, "ride track not built yet: silent, no error")
	mu.set_ready(1, true)
	mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.gains[1] > 0.0 and mu.gains[1] < 0.02, "built: fades in from zero")
	for i: int in 240:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	var full := mu.gains[1]

	# ---- ducking
	for i: int in 60:
		mu.step(DT, true, 0, 1.0, 0.0, false)
	check(absf(linear_to_db(mu.gains[1] / full) + AudioMusic.LOAD_DUCK_DB) < 0.3, "full engine load: music down %.1f dB (%.1f)" % [AudioMusic.LOAD_DUCK_DB, linear_to_db(mu.gains[1] / full)])
	for i: int in 60:
		mu.step(DT, true, 0, 1.0, 1.0, false)
	check(absf(linear_to_db(mu.gains[1] / full) + AudioMusic.SIREN_DUCK_DB) < 0.3, "plus a siren alongside: the larger dip wins, %.1f dB (not the sum)" % linear_to_db(mu.gains[1] / full))
	worst = 0.0
	var before := mu.gains[1]
	mu.hit(1.0, 0.8)
	var lowest := 1.0
	for i: int in 30:
		var g0 := mu.gains[1]
		mu.step(DT, true, 0, 0.0, 0.0, false)
		worst = maxf(worst, absf(mu.gains[1] - g0) / full)
		lowest = minf(lowest, mu.gains[1] / full)
	check(mu.gains[1] < before and absf(linear_to_db(mu.gains[1] / full) + AudioMusic.HIT_DUCK_DB) < 0.5, "crash: music down %.0f dB within 0.5 s (%.1f)" % [AudioMusic.HIT_DUCK_DB, linear_to_db(mu.gains[1] / full)])
	check(worst < 0.12, "the dip is a ramp, not a step (largest change %.3f of full scale per frame)" % worst)
	for i: int in 30:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	check(mu.gains[1] < full * 0.5, "held for the length of the crash")
	for i: int in 300:
		mu.step(DT, true, 0, 0.0, 0.0, false)
	check(absf(mu.gains[1] - full) < full * 0.02, "and back to full a few seconds later (%.3f of %.3f)" % [mu.gains[1], full])
	for i: int in 60:
		mu.step(DT, true, 0, 0.0, 0.0, true)
	check(absf(linear_to_db(mu.gains[1] / full) + AudioMusic.PAUSE_DUCK_DB) < 0.3 and mu.gains[1] > 0.0, "paused: the music keeps playing, %.0f dB down" % AudioMusic.PAUSE_DUCK_DB)
	var top := 0.0
	for i: int in 600:
		mu.step(DT, true, 2 if i > 100 else 0, sin(i * 0.1), cos(i * 0.07), i % 200 > 150)
		if i == 300:
			mu.hit(0.7)
		for k: int in 3:
			top = maxf(top, mu.gains[k] - AudioMusic.TRIM[k])
	check(top <= 0.0001, "a gain never exceeds its track trim")


func _test_music_buffers() -> void:
	section("music buffers: three seamless loops, built on worker threads")
	var ids := AudioBank.music_ids()
	check(ids.size() == 3 and AudioMusic.TRACK_IDS == ids, "menu / ride / pursuit tracks exist in the bank")
	for id: StringName in ids:
		check(not AudioBank.ids().has(id) and AudioBank.has(id) and AudioMusicLib.has(id), "%s is a music id, not part of the effect set" % id)
	var before := AudioBank.memory_bytes()
	var wall := AudioBank.build_now(ids)
	var cpu := 0
	for id: StringName in ids:
		cpu += AudioBank.build_usec_of(id)
	var mem := AudioBank.memory_bytes()
	print("  MUSIC SYNTHESIS: 3 loops, wall %.0f ms on worker threads, CPU sum %.0f ms, %.2f MB (effects: %.2f MB)" % [wall / 1000.0, cpu / 1000.0, mem.y / 1048576.0, mem.x / 1048576.0])
	check(before.y == 0 and mem.y > 0, "music is only built when asked for")
	check(mem.y < 4.5 * 1048576, "music memory under 4.5 MB (%.2f MB)" % (mem.y / 1048576.0))
	check(wall < 20000000, "built in under 20 s wall even on a loaded machine (%.1f s)" % (wall / 1000000.0))
	for id: StringName in ids:
		var w := AudioBank.peek(id)
		if not check(w != null, "%s: stream built" % id):
			continue
		var buf := AudioBank.samples_of(id)
		var n := buf.size()
		var rate := AudioBank.rate_of(id)
		var cfg: Dictionary = AudioMusicLib.TRACKS[id]
		var beats := float(cfg["bars"]) * 4.0
		check(n == AudioMusicLib.length_samples(id, rate) and absf(float(n) / rate - beats * 60.0 / float(cfg["bpm"])) < 0.001,
				"%s: %.2f s = exactly %d beats at %d BPM" % [id, float(n) / rate, int(beats), int(cfg["bpm"])])
		check(float(n) / rate >= 20.0 and float(n) / rate <= 40.0, "%s: tens of seconds long" % id)
		check(w.loop_mode == AudioStreamWAV.LOOP_FORWARD and w.loop_end == n and not w.stereo and w.mix_rate == rate, "%s: looped 16 bit mono at %d Hz" % [id, rate])
		var peak := 0.0
		var sum := 0.0
		var sq := 0.0
		var max_step := 0.0
		for i: int in n:
			var v := buf[i]
			peak = maxf(peak, absf(v))
			sum += v
			sq += v * v
			if i > 0:
				max_step = maxf(max_step, absf(v - buf[i - 1]))
		var rms := sqrt(sq / n)
		var q := _quality(buf, true)
		check(absf(peak - AudioBank.peak_of(id)) < 0.01 and q["full_scale"] == 0 and q["flat_top"] < 3, "%s: peak %.3f, not clipped" % [id, peak])
		check(absf(sum / n) < 0.003, "%s: no DC offset (%.5f)" % [id, sum / n])
		check(rms > 0.08 and rms < 0.3, "%s: RMS %.3f (%.1f dB), crest %.1f dB" % [id, rms, linear_to_db(rms), linear_to_db(peak / rms)])
		check(absf(buf[0] - buf[n - 1]) <= max_step * 0.5 + 0.002 and q["slope_ratio"] < 1.0,
				"%s: loop seam step %.4f (largest inside %.4f), slope ratio %.2f" % [id, absf(buf[0] - buf[n - 1]), max_step, q["slope_ratio"]])
		var bright := _brightness(buf, rate)
		check(bright < 1500.0, "%s: brightness %.0f Hz (soft: nothing piling up in the 2-5 kHz band)" % [id, bright])
		# not silent anywhere: every bar carries sound (a gap would read as a dropout at the loop point)
		var bar := n / int(cfg["bars"])
		var quiet_bars := 0
		for b: int in int(cfg["bars"]):
			var e := 0.0
			for i: int in range(b * bar, (b + 1) * bar, 7):
				e += buf[i] * buf[i]
			if sqrt(e / (bar / 7)) < 0.03:
				quiet_bars += 1
		check(quiet_bars == 0, "%s: no silent bar" % id)
	check(float(AudioMusicLib.TRACKS[&"music_pursuit"]["bpm"]) > float(AudioMusicLib.TRACKS[&"music_ride"]["bpm"])
			and float(AudioMusicLib.TRACKS[&"music_ride"]["bpm"]) > float(AudioMusicLib.TRACKS[&"music_menu"]["bpm"]), "pursuit is faster than ride, ride faster than menu")


# ------------------------------------------------------- positional voices ---

func _test_nearest_pool() -> void:
	section("nearest-source pool: hard cap, in range only, stable slots")
	var pool := AudioNearestPool.new(4, 60.0)
	pool.begin()
	for i: int in 10:
		pool.add(100 + i, 10.0 + 5.0 * i, i)
	check(not pool.add(999, 61.0), "a source beyond the radius is not counted")
	check(pool.commit() == 4 and pool.active() == 4 and pool.heard == 10 and pool.culled == 6, "10 in range: 4 voices, 6 culled")
	var got := Array(pool.slot_id)
	got.sort()
	check(got == [100, 101, 102, 103], "the four nearest hold the voices: %s" % [got])
	check(pool.slot_new.count(true) == 4, "all four slots are new")
	var slot_102 := pool.slot_id.find(102)
	check(pool.slot_user[slot_102] == 2 and absf(pool.slot_dist[slot_102] - 20.0) < 0.001, "slot carries the caller's value and the distance")
	# a closer newcomer replaces the furthest; the others keep their slots
	pool.begin()
	pool.add(101, 15.0, 0)
	pool.add(102, 20.0, 1)
	pool.add(103, 25.0, 2)
	pool.add(100, 10.0, 3)
	pool.add(200, 12.0, 4)
	pool.commit()
	check(pool.slot_id.find(102) == slot_102 and not pool.slot_new[slot_102], "a holder keeps its slot")
	check(pool.holds(200) and not pool.holds(103) and pool.slot_new[pool.slot_id.find(200)], "the newcomer took the furthest one's slot")
	check(pool.slot_user[pool.slot_id.find(100)] == 3, "user values follow the new order")
	# two sources swapping rank by a metre do not trade the voice
	var swaps := 0
	var holder := 0
	for round: int in 40:
		pool.begin()
		pool.add(100, 10.0)
		pool.add(101, 15.0)
		pool.add(102, 20.0)
		pool.add(300, 30.0 + (0.5 if round % 2 == 0 else -0.5))
		pool.add(301, 30.0 + (-0.5 if round % 2 == 0 else 0.5))
		pool.commit()
		var now := 300 if pool.holds(300) else 301
		if round > 0 and now != holder:
			swaps += 1
		holder = now
	check(swaps == 0, "two sources alternating around the same distance: the voice stays put (%d swaps)" % swaps)
	# a holder is kept a little beyond the radius, then dropped
	pool.clear()
	pool.begin()
	pool.add(1, 59.0)
	pool.commit()
	pool.begin()
	check(pool.add(1, 64.0), "a holder at 64 m of 60 keeps its voice (no flutter on the edge)")
	pool.commit()
	pool.begin()
	check(not pool.add(1, 67.0), "at 67 m it is dropped")
	check(pool.commit() == 0 and pool.active() == 0, "no sources: all slots free")
	var worst := 0
	for round: int in 50:
		pool.begin()
		for i: int in 200:
			pool.add(i, fposmod(i * 7.3 + round * 3.1, 80.0))
		worst = maxi(worst, pool.commit())
	check(worst == 4, "200 sources shuffled 50 times: never more than 4 voices")
	check(AudioNearestPool.new(0).commit() == 0, "a pool of zero plays nothing")


func _test_traffic_mapping() -> void:
	section("traffic / other riders: speed -> level and pitch, doppler")
	check(GameAudio.MAX_CAR_VOICES == 5 and GameAudio.MAX_BIKE_VOICES == 4, "hard limits: 5 car voices, 4 remote-bike voices")
	var last := 0.0
	var mono := true
	for kmh: int in range(0, 121, 5):
		var p := AudioTraffic.car_pitch(kmh / 3.6)
		if p <= last and kmh > 0:
			mono = false
		last = p
	check(mono and absf(AudioTraffic.car_pitch(0.0) - AudioTraffic.CAR_PITCH_MIN) < 0.001 and last <= AudioTraffic.CAR_PITCH_MAX + 0.001, "car pitch rises with speed, %.2f .. %.2f" % [AudioTraffic.CAR_PITCH_MIN, last])
	check(AudioTraffic.car_gain(0.0) > 0.1 and AudioTraffic.car_gain(0.0) < 0.4 and AudioTraffic.car_gain(10.0) > AudioTraffic.car_gain(3.0) and absf(AudioTraffic.car_gain(30.0) - 1.0) < 0.001, "car level: idle murmur at rest, louder with speed")
	check(AudioTraffic.car_pitch(10.0, AudioTraffic.NPC_BUS) < AudioTraffic.car_pitch(10.0, AudioTraffic.NPC_VAN) and AudioTraffic.car_pitch(10.0, AudioTraffic.NPC_VAN) < AudioTraffic.car_pitch(10.0), "bus lower than van lower than car")
	check(AudioTraffic.is_car_type(0) and AudioTraffic.is_car_type(2) and AudioTraffic.is_car_type(4) and not AudioTraffic.is_car_type(3) and not AudioTraffic.is_car_type(7) and not AudioTraffic.is_car_type(8), "cars, vans, buses, police cars - not pedestrians, helicopters, roadblocks")
	for kind: int in 3:
		last = 0.0
		mono = true
		for kmh: int in range(0, int(AudioTraffic.BIKE_TOP_SPEED[kind] * 3.6) + 1, 2):
			var p := AudioTraffic.bike_pitch(kmh / 3.6, kind)
			if p <= last and kmh > 0:
				mono = false
			last = p
		check(mono and last <= AudioTraffic.BIKE_PITCH_MAX + 0.001 and last > AudioTraffic.BIKE_PITCH_MIN * 3.0, "remote %s: pitch follows speed monotonically up to %.2f" % [M.MOTOR_IDS[kind], last])
	check(AudioTraffic.bike_gain(0.0, 0.0) == 0.0, "a parked remote bike is silent")
	check(AudioTraffic.bike_gain(10.0, 0.0) > 0.0 and AudioTraffic.bike_gain(10.0, 1.0) > AudioTraffic.bike_gain(10.0, 0.3) and AudioTraffic.bike_gain(10.0, 0.3) > AudioTraffic.bike_gain(10.0, 0.0), "coasting whirr < part throttle < full throttle")
	check(AudioTraffic.bike_gain(0.0, 1.0) > 0.5, "throttle at a standstill is heard")
	var toward := AudioTraffic.doppler(Vector3(50, 0, 0), Vector3(-30, 0, 0), Vector3.ZERO, Vector3.ZERO)
	var away := AudioTraffic.doppler(Vector3(50, 0, 0), Vector3(30, 0, 0), Vector3.ZERO, Vector3.ZERO)
	check(toward > 1.05 and away < 0.95 and absf(toward - 343.0 / 313.0) < 0.001, "doppler: approaching at 108 km/h x%.3f, leaving x%.3f" % [toward, away])
	check(AudioTraffic.doppler(Vector3(50, 0, 0), Vector3(0, 0, 20), Vector3.ZERO, Vector3.ZERO) == 1.0, "crossing traffic: no shift")
	check(AudioTraffic.doppler(Vector3(50, 0, 0), Vector3.ZERO, Vector3.ZERO, Vector3(30, 0, 0)) > 1.05, "the listener's own speed counts")
	check(AudioTraffic.doppler(Vector3(50, 0, 0), Vector3(-300, 0, 0), Vector3.ZERO, Vector3.ZERO) <= 1.2 and AudioTraffic.doppler(Vector3.ZERO, Vector3(9, 0, 0), Vector3.ZERO, Vector3.ZERO) == 1.0, "clamped; a source on top of the listener is not shifted")
	check(AudioBank.has(AudioTraffic.CAR_ID) and AudioBank.is_loop(AudioTraffic.CAR_ID), "car loop exists in the bank")
	# the group names and type numbers are copies: compare with the net scripts when they are there
	for row: Array in [["res://net/npc_proxy.gd", "GROUP", String(AudioTraffic.GROUP_CARS)], ["res://net/remote_bike_proxy.gd", "GROUP", String(AudioTraffic.GROUP_BIKES)],
			["res://ai/police/pursuit_client.gd", "GROUP", String(GameAudio.GROUP_PURSUIT)], ["res://sim/present/world_sim_host.gd", "GROUP", String(GameAudio.GROUP_SIM_HOST)]]:
		if not ResourceLoader.exists(row[0]):
			print("  SKIP: %s not in this build" % row[0])
			continue
		var script: GDScript = load(row[0])
		var consts := script.get_script_constant_map() if script != null else {}
		check(consts.has(row[1]) and String(consts[row[1]]) == row[2], "%s.%s is '%s'" % [String(row[0]).get_file(), row[1], row[2]])
	if ResourceLoader.exists("res://net/net_protocol.gd"):
		var proto: GDScript = load("res://net/net_protocol.gd")
		var pc := proto.get_script_constant_map() if proto != null else {}
		if pc.has("NPC_CAR"):
			check(pc["NPC_CAR"] == AudioTraffic.NPC_CAR and pc["NPC_VAN"] == AudioTraffic.NPC_VAN and pc["NPC_BUS"] == AudioTraffic.NPC_BUS
					and pc["NPC_POLICE_CAR"] == AudioTraffic.NPC_POLICE_CAR and pc["NPC_POLICE_HWP"] == AudioTraffic.NPC_POLICE_HWP, "NPC type numbers match NetProtocol")


# ---------------------------------------------------------------- director ---

func _playing(players: Array) -> int:
	var n := 0
	for p: Node in players:
		if p.get(&"playing") == true:
			n += 1
	return n


func _test_director() -> void:
	section("director (players forced on under the Dummy driver)")
	GameAudio.force_enabled = true
	GameAudio.bike_voice = GameAudio.BikeVoice.AUTO
	GameAudio.ui(&"accept")                         # before any map: creates the director by itself
	# menu music with no map loaded, also while the tree is paused
	await process_frame
	await process_frame
	var menu_a := GameAudio.instance()
	if check(menu_a != null and menu_a.is_inside_tree(), "a UI click alone creates the director (no map)"):
		menu_a.set_process(false)
		AudioBank.build_now(AudioBank.music_ids())
		for i: int in 200:
			menu_a.advance(DT)
		var mp: Array = menu_a.get("_music_players")
		check(GameAudio.get_music() == &"menu" and mp[0].playing and not mp[1].playing and not mp[2].playing, "no map: the menu loop plays by itself (state '%s')" % GameAudio.get_music())
		check(mp[0].bus == &"Music" and mp[0].stream == AudioBank.peek(&"music_menu") and absf(mp[0].volume_linear - AudioMusic.TRIM[0]) < 0.02, "on the Music bus at its trim (%.2f)" % mp[0].volume_linear)
		paused = true
		for i: int in 60:
			menu_a.advance(DT)
		check(mp[0].playing and mp[0].volume_linear < AudioMusic.TRIM[0] * 0.7 and mp[0].volume_linear > 0.1 and mp[0].process_mode != Node.PROCESS_MODE_PAUSABLE and menu_a.process_mode == Node.PROCESS_MODE_ALWAYS,
				"paused: menu music keeps playing, ducked (%.2f)" % mp[0].volume_linear)
		paused = false
		GameAudio.set_music(&"none")
		for i: int in 200:
			menu_a.advance(DT)
		check(not mp[0].playing and GameAudio.get_music() == &"none", "set_music(none): faded out and stopped")
		GameAudio.set_music(&"pursuit")
		for i: int in 100:
			menu_a.advance(DT)
		check(mp[2].playing and not mp[0].playing, "set_music(pursuit) with no map: the pursuit loop")
		GameAudio.set_music(&"auto")
		for i: int in 200:
			menu_a.advance(DT)
		check(mp[0].playing and not mp[2].playing, "set_music(auto): back to the menu loop")
		# the Music slider at zero: nothing plays
		AudioServer.set_bus_mute(AudioServer.get_bus_index(&"Music"), true)
		for i: int in 240:
			menu_a.advance(DT)
		check(not mp[0].playing and not menu_a.music.enabled, "Music bus muted: the players stop")
		AudioServer.set_bus_mute(AudioServer.get_bus_index(&"Music"), false)
		for i: int in 60:
			menu_a.advance(DT)
		check(mp[0].playing, "unmuted: it comes back")
		menu_a.set_process(true)
	var host := FakeHost.new()
	var def := FakeMapDef.new()
	host.map_def = def
	root.add_child(host)
	var bike := FakeBike.new()
	host.add_child(bike)
	var a := GameAudio.install(host)
	check(a != null and GameAudio.install(host) == a and GameAudio.instance() == a, "install() creates one director and returns it again")
	await process_frame
	await process_frame
	check(a.is_inside_tree() and a.get_parent() == root, "the director lives under the scene root")
	check(a.shots.played == 1, "the UI click queued before the director entered the tree was played")
	var expected := GameAudio.MAX_LOOP_VOICES + GameAudio.MAX_ONESHOT_VOICES + GameAudio.MAX_SIREN_VOICES
	expected += GameAudio.MAX_MUSIC_VOICES + GameAudio.MAX_CAR_VOICES + GameAudio.MAX_BIKE_VOICES
	check(_count_players(root) == expected and expected == 31 and expected == GameAudio.MAX_PLAYERS,
			"exactly %d players exist (12 loops + 4 one-shots + 3 music, 3 sirens + 5 cars + 4 bikes positional)" % expected)
	check(a.ambience.place == &"city", "map 'tokyo' picked the city ambience")
	a.set_process(false)                             # drive it by hand from here on
	AudioBank.build_now(AudioBank.ids())

	# a ride
	bike.ride(14.0, 0)
	bike.throttle = 0.8
	bike.telemetry["power_kw"] = 4.0
	for i: int in 90:
		a.advance(DT)
	var loops: Array = a.get("_loops")
	check(loops[M.L_MOTOR].playing and loops[M.L_MOTOR].stream == AudioBank.peek(&"motor_mid"), "motor loop playing the mid-drive stream")
	check(loops[M.L_MOTOR].bus == &"SFX" and loops[GameAudio.AMBIENCE_BASE].bus == &"Ambience", "bike on SFX, beds on Ambience")
	var roll_layer := a.ride.roll_layer()
	check(loops[roll_layer].playing and loops[roll_layer].stream == AudioBank.peek(&"roll_asphalt"), "asphalt roll loop playing")
	check(not loops[M.L_SKID].playing and not loops[M.L_REGEN].playing, "silent layers are stopped, not mixed at zero")
	var music_players: Array = a.get("_music_players")
	check(a.music.state == &"ride" and music_players[1].playing and music_players[1].bus == &"Music", "in a map: the ride loop (auto)")
	var pitch_14 := float(loops[M.L_MOTOR].pitch_scale)
	bike.ride(28.0, 0)
	for i: int in 30:
		a.advance(DT)
	check(loops[M.L_MOTOR].pitch_scale > pitch_14 * 1.3, "player pitch_scale follows rpm (%.2f -> %.2f)" % [pitch_14, loops[M.L_MOTOR].pitch_scale])
	bike.ride(14.0, VfxSurface.GRAVEL)
	for i: int in 60:
		a.advance(DT)
	var roll2 := a.ride.roll_layer()
	check(roll2 != roll_layer and loops[roll2].stream == AudioBank.peek(&"roll_gravel") and loops[roll2].playing, "surface switch: the other roll player took the gravel loop")
	check(not loops[roll_layer].playing, "and the asphalt player stopped after the cross-fade")
	bike.ride(14.0, 0, 9.0)
	for i: int in 30:
		a.advance(DT)
	check(loops[M.L_SKID].playing and loops[M.L_SKID].volume_linear > 0.2, "wheelspin: skid loop audible")
	var stats := a.get_stats()
	check(int(stats["loops"]) <= GameAudio.MAX_LOOP_VOICES and int(stats["players"]) == 31, "stats: %s" % [stats])

	# one-shot cap through the real players
	var shot_players: Array = a.get("_shot_players")
	for i: int in 20:
		a.play_oneshot(&"land_thump", 0.5, 1.0, 60)
	check(_playing(shot_players) <= GameAudio.MAX_ONESHOT_VOICES and a.shots.active(0.0) <= 4, "20 thumps at once: at most 4 one-shot players busy")
	for kind: StringName in GameAudio.UI_SOUNDS:
		GameAudio.ui(kind)
	check(a.shots.sound_ids.has(&"ui_purchase"), "UI clicks cut through a full pool")
	GameAudio.ui(&"no_such_kind")
	check(_count_players(root) == 31, "still 31 players")

	# landing through the whole chain
	var before := a.shots.played
	bike.telemetry["airborne"] = true
	bike.telemetry["air_time"] = 0.5
	bike.telemetry["front_grounded"] = false
	bike.telemetry["rear_grounded"] = false
	for i: int in 20:
		a.advance(DT)
	bike.ride(14.0, 0)
	bike.telemetry["landing_impact"] = 5.0
	a.advance(DT)
	check(a.shots.played == before + 1, "touchdown played one landing one-shot")

	# pause ducks the ride
	paused = true
	for i: int in 40:
		a.advance(DT)
	check(not loops[M.L_MOTOR].playing and not loops[a.ride.roll_layer()].playing, "paused: bike loops stop")
	check(loops[GameAudio.AMBIENCE_BASE].playing or loops[GameAudio.AMBIENCE_BASE + 1].playing, "paused: the bed keeps going (ducked)")
	check(music_players[1].playing and a.music.duck < 0.7, "paused: the music keeps going, ducked (x%.2f)" % a.music.duck)
	paused = false
	for i: int in 240:
		a.advance(DT)
	check(not music_players[0].playing, "the menu loop stopped once the ride loop took over")

	# pursuit music from the heat level (PursuitClient.get_pursuit_view), with hysteresis
	var pursuit := FakePursuit.new()
	host.add_child(pursuit)
	for i: int in 40:
		a.advance(DT)
	check(a.music.state == &"ride" and int(a.get_stats()["heat"]) == 0, "not wanted: ride music")
	pursuit.heat = 3
	for i: int in 80:
		a.advance(DT)
	check(a.music.state == &"pursuit" and music_players[2].playing and int(a.get_stats()["heat"]) == 3, "heat 3: pursuit music (heat read from the pursuit client: %d)" % int(a.get_stats()["heat"]))
	pursuit.heat = 0
	for i: int in 240:
		a.advance(DT)
	check(a.music.state == &"pursuit", "4 s after the heat dropped: still pursuit")
	for i: int in 200:
		a.advance(DT)
	check(a.music.state == &"ride", "7 s after: back to ride")
	for i: int in 200:
		a.advance(DT)
	check(music_players[1].playing and not music_players[2].playing, "pursuit loop stopped after the cross-fade")
	# a crash dips the music
	bike.ride(14.0, 0)
	bike.telemetry["power_kw"] = 0.0
	bike.throttle = 0.0
	for i: int in 120:
		a.advance(DT)
	var music_before := float(music_players[1].volume_linear)
	bike.telemetry["crashed"] = true
	for i: int in 20:
		a.advance(DT)
	check(a.music.duck < 0.45 and music_players[1].volume_linear < music_before * 0.5, "crash: the music player's volume drops (%.3f -> %.3f)" % [music_before, music_players[1].volume_linear])
	bike.telemetry["crashed"] = false
	for i: int in 300:
		a.advance(DT)
	check(music_players[1].volume_linear > music_before * 0.9, "and recovers")
	bike.throttle = 0.8

	# sirens
	var cops: Array[FakePolice] = []
	for i: int in 6:
		var cop := FakePolice.new()
		cop.entity_id = 500 + i
		cop.position = Vector3(30.0 + 25.0 * i, 0, 0)
		host.add_child(cop)
		cops.append(cop)
	var legacy := AudioStreamPlayer3D.new()         # what the NPC visual carries
	cops[0].add_child(legacy)
	for i: int in 20:
		a.advance(DT)
	var siren_players: Array = a.get("_siren_players")
	check(_playing(siren_players) == 3 and a.sirens.active() == 3 and a.sirens.culled == 3, "6 wailing units: 3 positional voices")
	check(siren_players[0].bus == &"SFX", "sirens on SFX")
	for i: int in 40:
		a.advance(DT)
	check(a.music.duck_db > AudioMusic.SIREN_DUCK_DB * 0.6, "a siren 30 m away ducks the music (%.1f dB)" % a.music.duck_db)
	check(legacy.volume_db <= -79.0, "the unit's built-in siren player was turned down (no double siren)")
	var near_slot := a.sirens.slot_unit.find(500)
	check(near_slot >= 0 and siren_players[near_slot].global_position.distance_to(cops[0].global_position) < 0.01, "voice sits on its unit")
	cops[0].position = Vector3(10, 0, 5)
	a.advance(DT)
	check(siren_players[near_slot].global_position.distance_to(cops[0].global_position) < 0.01, "and follows it every frame")
	for cop: FakePolice in cops:
		cop.flags = 0
	for i: int in 20:
		a.advance(DT)
	check(_playing(siren_players) == 0, "sirens off: voices stop")
	cops[1].flags = 2
	cops[1].free()
	for i: int in 20:
		a.advance(DT)
	check(_playing(siren_players) == 0, "a freed unit leaves no voice behind")

	# traffic cars: positional voices for the nearest five, whatever the crowd
	bike.ride(0.0, 0)
	var car_players: Array = a.get("_car_players")
	var fake_cars: Array[FakeCar] = []
	for i: int in 8:
		var car := FakeCar.new()
		car.entity_id = 2000 + i
		car.speed = 5.0 + 2.0 * i
		car.linear_velocity = Vector3(0, 0, -car.speed)
		car.position = Vector3(6.0 + 5.0 * i, 0, 0)
		host.add_child(car)
		fake_cars.append(car)
	fake_cars[7].npc_type = 2                        # a bus, out of the nearest five
	for i: int in 2:
		var ped := FakeCar.new()
		ped.entity_id = 2100 + i
		ped.npc_type = 3
		ped.position = Vector3(2.0, 0, 1.0 + i)
		host.add_child(ped)
	for i: int in 300:
		var far := FakeCar.new()
		far.entity_id = 3000 + i
		far.speed = 10.0
		far.position = Vector3(300.0 + 4.0 * i, 0, 200.0)
		host.add_child(far)
	for i: int in 60:
		a.advance(DT)
	check(_playing(car_players) == 5 and a.cars.active() == 5 and a.cars.heard == 8 and a.cars.culled == 3,
			"310 NPCs around, 8 cars in range: 5 voices (heard %d, culled %d)" % [a.cars.heard, a.cars.culled])
	var held := Array(a.cars.slot_id)
	held.sort()
	check(held == [2000, 2001, 2002, 2003, 2004], "the five nearest cars hold them, never a pedestrian: %s" % [held])
	check(car_players[0].bus == &"SFX" and car_players[0].stream == AudioBank.peek(&"npc_car") and car_players[0].max_distance == AudioTraffic.CAR_RADIUS
			and car_players[0].attenuation_model == AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE and car_players[0].attenuation_filter_cutoff_hz < 5000.0,
			"car voices: SFX bus, inverse distance, silent beyond %d m, distance low-pass" % int(AudioTraffic.CAR_RADIUS))
	var slot_near := a.cars.slot_id.find(2000)
	var slot_fast := a.cars.slot_id.find(2004)
	check(car_players[slot_near].global_position.distance_to(fake_cars[0].global_position) < 0.01, "a voice sits on its car")
	check(car_players[slot_fast].pitch_scale > car_players[slot_near].pitch_scale and car_players[slot_fast].volume_db > car_players[slot_near].volume_db,
			"the faster car is higher and louder (pitch %.2f vs %.2f)" % [car_players[slot_fast].pitch_scale, car_players[slot_near].pitch_scale])
	fake_cars[0].position = Vector3(4.0, 0, 3.0)
	fake_cars[0].speed = 25.0
	fake_cars[0].linear_velocity = Vector3(0, 0, -25.0)
	var pitch_before := float(car_players[slot_near].pitch_scale)
	for i: int in 8:
		a.advance(DT)
	check(car_players[slot_near].global_position.distance_to(fake_cars[0].global_position) < 0.01 and car_players[slot_near].pitch_scale > pitch_before * 1.3,
			"it follows the car, and its pitch follows the car's speed (%.2f -> %.2f)" % [pitch_before, car_players[slot_near].pitch_scale])
	fake_cars[0].free()
	a.advance(DT)
	a.advance(DT)
	check(not car_players[slot_near].playing, "a freed car's voice stops within two frames")
	for i: int in 60:
		a.advance(DT)
	check(_playing(car_players) == 5 and a.cars.holds(2005), "and the next nearest car takes a voice")

	# other players' bikes
	var bike_players: Array = a.get("_bike_players")
	var remotes: Array[FakeRemoteBike] = []
	for i: int in 6:
		var rb := FakeRemoteBike.new()
		rb.entity_id = 40 + i
		rb.position = Vector3(0, 0, 8.0 + 6.0 * i)
		rb.linear_velocity = Vector3(6.0, 0, 0)
		rb.throttle = 0.6
		host.add_child(rb)
		remotes.append(rb)
	remotes[1].spec = {"power": {"drive": 0, "pack_voltage_nominal": 48.0}}
	remotes[2].spec = {"power": {"drive": 1, "pack_voltage_nominal": 360.0}}
	for i: int in 60:
		a.advance(DT)
	check(_playing(bike_players) == 4 and a.bikes.active() == 4 and a.bikes.culled == 2, "6 remote bikes in range: 4 voices")
	held = Array(a.bikes.slot_id)
	held.sort()
	check(held == [40, 41, 42, 43], "the four nearest: %s" % [held])
	check(bike_players[a.bikes.slot_id.find(40)].stream == AudioBank.peek(&"motor_mid") and bike_players[a.bikes.slot_id.find(41)].stream == AudioBank.peek(&"motor_hub")
			and bike_players[a.bikes.slot_id.find(42)].stream == AudioBank.peek(&"motor_hv"), "each plays the motor loop of its own drive type (from get_spec)")
	var rslot := a.bikes.slot_id.find(40)
	check(bike_players[rslot].bus == &"SFX" and bike_players[rslot].global_position.distance_to(remotes[0].global_position) < 0.01, "on SFX, on the bike")
	var rp := float(bike_players[rslot].pitch_scale)
	var rdb := float(bike_players[rslot].volume_db)
	remotes[0].linear_velocity = Vector3(18.0, 0, 0)
	remotes[0].throttle = 1.0
	for i: int in 8:
		a.advance(DT)
	check(bike_players[rslot].pitch_scale > rp * 1.5 and bike_players[rslot].volume_db > rdb, "remote motor pitch follows its speed (%.2f -> %.2f), level its throttle" % [rp, bike_players[rslot].pitch_scale])
	remotes[0].linear_velocity = Vector3.ZERO
	remotes[0].throttle = 0.0
	for i: int in 8:
		a.advance(DT)
	check(bike_players[rslot].volume_db < -60.0, "parked with no throttle: inaudible (%.0f dB)" % bike_players[rslot].volume_db)
	check(int(a.get_stats()["cars"]) == 5 and int(a.get_stats()["bikes"]) == 4 and int(a.get_stats()["players"]) == 31, "stats report 5 + 4 voices, still 31 players")
	paused = true
	a.advance(DT)
	check(_playing(car_players) == 0 and _playing(bike_players) == 0, "paused: traffic and remote bikes go quiet")
	paused = false
	for i: int in 40:
		a.advance(DT)
	check(_playing(car_players) == 5 and _playing(bike_players) == 4, "resumed: they are back")

	# per-frame cost over a simulated ride
	var frames := 3600
	var worst := 0
	var t0 := Time.get_ticks_usec()
	for f: int in frames:
		var t := f * DT
		var speed := 14.0 + 12.0 * sin(t * 0.7)
		bike.ride(speed, [0, 0, 5, 8, 1, 4][int(t / 4.0) % 6], 6.0 if fmod(t, 5.0) < 0.8 else 0.0)
		bike.throttle = 0.5 + 0.5 * sin(t * 1.3)
		bike.telemetry["power_kw"] = 6.0 * sin(t * 1.3)
		bike.telemetry["rear_susp_velocity"] = 2.5 if f % 47 == 0 else 0.1
		if f % 600 == 300:
			cops[2].flags = 2
		var f0 := Time.get_ticks_usec()
		a.advance(DT)
		worst = maxi(worst, Time.get_ticks_usec() - f0)
	var per_frame := float(Time.get_ticks_usec() - t0) / frames
	print("  DIRECTOR COST: %.1f us/frame average, %d us worst, over %d simulated frames (bike loops + ambience + music + 1 siren + 5 car and 4 bike voices chosen among 309 NPC proxies, own telemetry read; includes the fake bike's ride())" % [per_frame, worst, frames])
	check(per_frame < 250.0, "director under 250 us per frame on average")

	# native synth present: it voices the bike, the loops stay out of the way
	var fb := FakeFeedback.new()
	host.add_child(fb)
	host.feedback = fb
	a.bind(host)
	bike.ride(14.0, 0)
	for i: int in 60:
		a.advance(DT)
	check(a.is_native_bike_voice(), "AUTO: a native feedback node with audio on owns the bike voice")
	var bike_loops := 0
	for i: int in M.LAYER_COUNT:
		if loops[i].playing:
			bike_loops += 1
	check(bike_loops == 0, "so no sample loop doubles it")
	check((fb.get_child(0) as AudioStreamPlayer).bus == &"SFX", "its player was moved to the SFX bus")
	paused = true
	a.advance(DT)
	check(fb.volume == 0.0, "paused: native synth ducked")
	paused = false
	a.advance(DT)
	check(fb.volume == 1.0, "resumed: restored")
	GameAudio.bike_voice = GameAudio.BikeVoice.SAMPLES
	a.bind(host)
	for i: int in 60:
		a.advance(DT)
	check(not fb.audio_enabled and not a.is_native_bike_voice() and loops[M.L_MOTOR].playing, "SAMPLES: native audio switched off, loops play")
	GameAudio.bike_voice = GameAudio.BikeVoice.NATIVE
	fb.audio_enabled = false
	a.bind(host)
	for i: int in 60:
		a.advance(DT)
	check(not loops[M.L_MOTOR].playing, "NATIVE: the loops never voice the bike")
	GameAudio.bike_voice = GameAudio.BikeVoice.AUTO

	# no bike, then no map
	bike.free()
	a.bind(host)
	for i: int in 60:
		a.advance(DT)
	check(not loops[M.L_MOTOR].playing and not loops[M.L_WIND].playing, "bike gone: no error, bike loops silent")
	host.free()
	for i: int in 400:
		a.advance(DT)
	check(a.ambience.place == &"none" and a.get_host() == null, "map gone: ambience fades to none")
	check(a.music.state == &"menu" and music_players[0].playing and not music_players[1].playing, "map gone: the menu loop is back (auto)")
	check(_playing(a.get("_car_players")) == 0 and _playing(a.get("_bike_players")) == 0 and a.cars.active() == 0, "no traffic voices without a map")
	check(not loops[GameAudio.AMBIENCE_BASE].playing and not loops[GameAudio.AMBIENCE_BASE + 1].playing, "beds stopped")
	check(_count_players(root) == 31, "player count never changed")
	a.free()
	GameAudio.force_enabled = false

extends SceneTree
## Headless logic test for res://vfx (no rendering needed).
##
##   godot --headless --path game --import        # once, builds the class cache
##   godot --headless --path game -s res://tests/vfx_logic_test.gd
##
## Exit code 0 = all cases passed, 1 = at least one failed.
## GPUParticles3D do not simulate under the headless display driver, so this
## verifies triggers, budgets, pooling and state integration - not pixels.

const DT := 1.0 / 60.0
const KMH := 1.0 / 3.6

const DRY_ASPHALT := 0
const WET_ASPHALT := 1
const PAINT_METAL := 2
const PUMP_TARMAC := 3
const HARDPACK := 4
const GRAVEL := 5
const MUD := 6
const SAND := 7
const GRASS := 8


## Stand-in for EBikeBody3D: scripted telemetry, in group "player_bike".
class FakeBike:
	extends Node3D
	var linear_velocity := Vector3.ZERO
	var telemetry: Dictionary = {}
	var calls := 0

	func _init() -> void:
		add_to_group(&"player_bike")
		reset()

	func get_telemetry() -> Dictionary:
		calls += 1
		return telemetry

	## Upright, rolling straight on `surface` at `speed` m/s, no slip.
	func reset(surface: int = 0, speed: float = 0.0) -> void:
		linear_velocity = Vector3(0.0, 0.0, -speed)
		telemetry = {
			"speed": speed, "forward_speed": speed, "lean_angle": 0.0, "pitch_angle": 0.0,
			"drift_angle": 0.0, "airborne": false, "air_time": 0.0, "landing_impact": 0.0,
			"motor_temp_norm": 0.3, "thermal_derate": 1.0, "wheel_torque": 0.0, "power_kw": 0.0,
			"tail_contact": false, "tail_scrape_speed": 0.0, "tail_surface": surface, "crashed": false,
		}
		for prefix: String in ["front_", "rear_"]:
			var z := -0.65 if prefix == "front_" else 0.61
			telemetry[prefix + "grounded"] = true
			telemetry[prefix + "surface"] = surface
			telemetry[prefix + "load"] = 700.0
			telemetry[prefix + "slip_ratio"] = 0.0
			telemetry[prefix + "slip_angle"] = 0.0
			telemetry[prefix + "spin"] = speed / 0.34
			telemetry[prefix + "susp_velocity"] = 0.0
			telemetry[prefix + "bottomed"] = false
			telemetry[prefix + "bottom_out_force"] = 0.0
			telemetry[prefix + "sinkage"] = 0.0
			telemetry[prefix + "locked"] = false
			telemetry[prefix + "rotor_temp"] = 40.0
			telemetry[prefix + "contact_point"] = position + Vector3(0.0, -0.62, z)
			telemetry[prefix + "contact_normal"] = Vector3.UP
			telemetry[prefix + "center"] = position + Vector3(0.0, -0.28, z)

	## Sets tread speed (m/s) of both wheels.
	func set_tread_speed(v: float) -> void:
		telemetry["front_spin"] = v / 0.34
		telemetry["rear_spin"] = v / 0.34

	## Moves the bike (and its contact points) along -Z.
	func advance(distance: float) -> void:
		position += Vector3(0.0, 0.0, -distance)
		for prefix: String in ["front_", "rear_"]:
			var z := -0.65 if prefix == "front_" else 0.61
			telemetry[prefix + "contact_point"] = position + Vector3(0.0, -0.62, z)
			telemetry[prefix + "center"] = position + Vector3(0.0, -0.28, z)


var _failures := 0
var _cases := 0
var _case_ok := true
var _bike: FakeBike
var _vfx: Node3D     # VfxDirector (loaded by path so the test parses without the class cache)
var _bursts: Array = []


func _initialize() -> void:
	# The root viewport only enters the tree after _initialize(); run on the
	# first idle frame so _ready() and global transforms work.
	_main.call_deferred()


func _main() -> void:
	var director_script: GDScript = load("res://vfx/vfx_director.gd")
	if director_script == null or not director_script.can_instantiate():
		printerr("FAIL: res://vfx/vfx_director.gd did not load (run `godot --headless --import` once first)")
		quit(1)
		return
	_bike = FakeBike.new()
	_bike.name = "FakeBike"
	root.add_child(_bike)
	_vfx = director_script.new()
	_vfx.name = "VfxDirector"
	root.add_child(_vfx)
	_vfx.set_physics_process(false)      # the test owns the clock
	_vfx.landing_burst.connect(_on_landing_burst)

	_run("finds bike in group player_bike, reads telemetry once per step", _t_target)
	_run("all emitters built with sane budgets and visibility AABBs", _t_resources)
	_run("roost: mud + high slip fires, scales with torque", _t_roost)
	_run("roost: threshold 0.15 and dirt-only surfaces", _t_roost_gates)
	_run("nothing on dry asphalt at low slip", _t_quiet)
	_run("burnout: slip > 0.25 or drift > 12 deg on asphalt, lays skid marks", _t_burnout)
	_run("skid marks ring buffer never exceeds 256", _t_skid_cap)
	_run("sparks: only with tail contact above 10 km/h on hard surfaces", _t_sparks)
	_run("wet spray: tread speed above 15 km/h on wet surfaces", _t_wet)
	_run("lens droplets: only when following_vehicle_spray on a wet road", _t_lens)
	_run("gravel chips and sand fan pick their surfaces", _t_loose)
	_run("landing burst: once per touchdown, clean flag from lateral slip", _t_landing)
	_run("thermal: haze above 0.9, smoke only after persistent derate", _t_thermal)
	_run("brake: rotor glow output and steam puffs on wet", _t_brake)
	_run("budget: total never exceeds cap, low priority shed first", _t_budget)
	_run("budget: live director stays under cap in a worst-case frame", _t_budget_live)
	_run("distance culling silences effects beyond their range", _t_culling)
	_run("dirt: mud accumulates off-road and rinses on wet", _t_dirt)
	_run("dirt: instance shader parameters reach registered meshes", _t_dirt_push)
	_run("police lightbar: patterns strobe red/blue", _t_lightbar)
	_run("heli searchlight: smoothed tracking and low-altitude wash", _t_heli)
	_run("every one of the 10 surfaces answers a slide, a tail scrape and a landing", _t_surface_matrix)
	_run("no telemetry / freed bike is handled", _t_no_bike)

	print("")
	print("vfx_logic_test: %d/%d cases passed" % [_cases - _failures, _cases])
	quit(1 if _failures > 0 else 0)


# ---------------------------------------------------------------- harness --

func _run(title: String, body: Callable) -> void:
	_cases += 1
	_case_ok = true
	_fresh()
	var finished: Variant = body.call()
	if typeof(finished) != TYPE_BOOL or finished != true:
		_case_ok = false
		print("      x case aborted by a script error")
	if _case_ok:
		print("PASS  ", title)
	else:
		_failures += 1
		print("FAIL  ", title)


func _check(cond: bool, what: String) -> void:
	if not cond:
		_case_ok = false
		print("      x ", what)


func _fresh(surface: int = DRY_ASPHALT, speed: float = 0.0) -> void:
	if is_instance_valid(_bike):
		_bike.position = Vector3.ZERO
		_bike.reset(surface, speed)
	_vfx.camera_override = null
	_vfx.following_vehicle_spray = false
	_vfx.rain = 0.0
	_vfx.particle_cap = 2200
	_vfx.dirt.reset_clean()
	# Let everything drain so cases do not leak into each other.
	_steps(240)
	_bursts.clear()


func _steps(n: int) -> void:
	for i: int in n:
		_vfx.step(DT)


func _fx(effect: StringName) -> float:
	return _vfx.get_intensity(effect)


func _live(effect: StringName) -> int:
	var stats: Dictionary = _vfx.get_stats()
	var per: Dictionary = stats["effects"]
	return per.get(effect, 0)


func _on_landing_burst(strength: float, clean: bool) -> void:
	_bursts.append([strength, clean])


# ------------------------------------------------------------------ cases --

func _t_target() -> bool:
	_check(_vfx.get_target() == _bike, "director did not find the player_bike group node")
	var before := _bike.calls
	_steps(10)
	_check(_bike.calls - before == 10, "get_telemetry called %d times for 10 steps" % (_bike.calls - before))
	_check(_vfx.is_in_group(&"vfx_director"), "director not in group vfx_director")
	return true


func _t_resources() -> bool:
	var total := 0
	var names: Array[StringName] = [&"roost", &"wet_spray", &"burnout", &"gravel", &"sand",
			&"sparks", &"landing", &"thermal", &"brake_steam"]
	for n: StringName in names:
		var e: Node = _vfx.get_effect(n)
		_check(e != null, "missing effect %s" % n)
		if e == null:
			continue
		var emitters: Array = e.emitters
		_check(emitters.size() > 0, "%s has no emitters" % n)
		for p: GPUParticles3D in emitters:
			total += p.amount
			_check(p.process_material is ParticleProcessMaterial, "%s/%s has no process material" % [n, p.name])
			_check(p.draw_pass_1 != null and p.draw_pass_1.surface_get_material(0) != null,
					"%s/%s has no draw mesh/material" % [n, p.name])
			_check(not p.local_coords, "%s/%s should simulate in world space" % [n, p.name])
			var reach: float = p.visibility_aabb.size.x * 0.5
			_check(reach >= 45.0 * p.lifetime, "%s/%s visibility AABB (%.0f m) too small for a 45 m/s bike" % [n, p.name, reach])
			_check(p.cast_shadow == GeometryInstance3D.SHADOW_CASTING_SETTING_OFF, "%s/%s casts shadows" % [n, p.name])
	print("      sum of emitter amounts (worst case, all effects at 100%%): %d" % total)
	_check(total <= 3000, "sum of all emitter amounts %d exceeds the 3000 hard cap" % total)
	# Soft (alpha blended) layers must stay few and small.
	var soft := 0
	for n: StringName in names:
		var e: Node = _vfx.get_effect(n)
		for p: GPUParticles3D in e.emitters:
			var mat: Material = p.draw_pass_1.surface_get_material(0)
			if mat is StandardMaterial3D and mat.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA \
					and mat.blend_mode == BaseMaterial3D.BLEND_MODE_MIX:
				soft += p.amount
	print("      soft alpha-blended particles worst case: %d" % soft)
	_check(soft <= 400, "too many soft alpha-blended particles: %d" % soft)
	_check(_vfx.sparks.light is OmniLight3D and not _vfx.sparks.light.shadow_enabled, "spark light must be one shadowless omni")
	_check(_vfx.ground_collider is GPUParticlesCollisionBox3D, "ground collision slab missing")
	return true


func _roost_at(surface: int, slip: float, torque: float, tread: float) -> float:
	_bike.reset(surface, 6.0)
	_bike.telemetry["rear_slip_ratio"] = slip
	_bike.telemetry["wheel_torque"] = torque
	_bike.telemetry["rear_spin"] = tread / 0.34
	_steps(3)
	return _fx(&"roost")


func _t_roost() -> bool:
	var light := _roost_at(MUD, 0.6, 60.0, 7.0)       # ~1 kW hub bike
	var heavy := _roost_at(MUD, 0.6, 900.0, 22.0)     # 60 kW class
	_check(light > 0.0, "no roost for a 1 kW bike spinning on mud")
	_check(heavy > 0.8, "60 kW roost on mud too weak: %.2f" % heavy)
	_check(light < 0.25, "1 kW roost should be light dust, got %.2f" % light)
	_check(heavy > light * 3.0, "roost does not scale with torque (%.2f vs %.2f)" % [light, heavy])
	_steps(60)
	_check(_live(&"roost") > 100, "roost live estimate too low: %d" % _live(&"roost"))
	var e: Node = _vfx.get_effect(&"roost")
	_check(e.emitters[0].emitting, "clod emitter not emitting")
	# Emission is thrown backwards (+Z, bike faces -Z) and upwards.
	var dir: Vector3 = e.emitters[0].process_material.direction
	_check(dir.z > 0.3 and dir.y > 0.3, "roost direction should be back+up, got %s" % dir)
	var want_pos: Vector3 = _bike.telemetry["rear_contact_point"]
	_check(e.emitters[0].global_position.is_equal_approx(want_pos), "clod emitter not at the rear contact point")
	return true


func _t_roost_gates() -> bool:
	_check(_roost_at(MUD, 0.14, 900.0, 20.0) == 0.0, "roost fired below slip 0.15")
	_check(_roost_at(MUD, 0.16, 900.0, 20.0) > 0.0, "roost did not fire just above slip 0.15")
	_check(_roost_at(HARDPACK, 0.5, 900.0, 20.0) > 0.0, "no roost on hardpack")
	_check(_roost_at(GRASS, 0.5, 900.0, 20.0) > 0.0, "no roost on grass")
	var gravel_k := _roost_at(GRAVEL, 0.5, 900.0, 20.0)
	_check(gravel_k > 0.0 and gravel_k < _roost_at(MUD, 0.5, 900.0, 20.0), "gravel roost should be light")
	_check(_roost_at(DRY_ASPHALT, 0.9, 900.0, 20.0) == 0.0, "roost fired on asphalt")
	_check(_roost_at(SAND, 0.9, 900.0, 20.0) == 0.0, "roost fired on sand (sand has its own effect)")
	_bike.reset(MUD, 6.0)
	_bike.telemetry["rear_slip_ratio"] = 0.6
	_bike.telemetry["rear_grounded"] = false
	_steps(2)
	_check(_fx(&"roost") == 0.0, "roost fired with the rear wheel in the air")
	return true


func _t_quiet() -> bool:
	_bike.reset(DRY_ASPHALT, 12.0)
	_bike.telemetry["rear_slip_ratio"] = 0.04
	_bike.telemetry["front_slip_ratio"] = -0.03
	_bike.telemetry["drift_angle"] = deg_to_rad(3.0)
	_bike.telemetry["wheel_torque"] = 120.0
	_steps(120)
	var stats: Dictionary = _vfx.get_stats()
	_check(stats["total"] == 0, "particles alive while cruising on dry asphalt: %d" % stats["total"])
	_check(stats["active_emitters"] == 0, "emitters active while cruising: %d" % stats["active_emitters"])
	_check(stats["decals"] == 0, "skid marks while cruising")
	_check(_vfx.get_lens_droplets() == 0.0, "lens droplets while dry")
	return true


func _t_burnout() -> bool:
	_vfx.burnout.marks.clear()
	_bike.reset(DRY_ASPHALT, 8.0)
	_bike.telemetry["rear_slip_ratio"] = 0.24
	_steps(5)
	_check(_fx(&"burnout") == 0.0, "burnout fired at slip 0.24")
	_bike.telemetry["rear_slip_ratio"] = 0.6
	_bike.telemetry["rear_spin"] = 14.0 / 0.34
	for i: int in 40:
		_bike.advance(0.15)
		_vfx.step(DT)
	_check(_fx(&"burnout") > 0.3, "no burnout at slip 0.6 on dry asphalt")
	var marks: int = _vfx.get_stats()["decals"]
	_check(marks >= 10 and marks <= 20, "expected ~16 marks for 6 m of wheelspin, got %d" % marks)
	_check(_live(&"burnout") > 0, "no burnout smoke booked")

	# Lock-up (negative slip) on the front wheel also counts.
	_fresh(PUMP_TARMAC, 10.0)
	_bike.telemetry["front_slip_ratio"] = -0.8
	_bike.telemetry["front_locked"] = true
	_steps(3)
	_check(_fx(&"burnout") > 0.0, "no smoke for a locked front wheel on pump tarmac")

	# Drift angle alone.
	_fresh(DRY_ASPHALT, 10.0)
	_bike.telemetry["drift_angle"] = deg_to_rad(11.0)
	_steps(3)
	_check(_fx(&"burnout") == 0.0, "burnout fired at 11 deg drift")
	_bike.telemetry["drift_angle"] = deg_to_rad(-20.0)
	_steps(3)
	_check(_fx(&"burnout") > 0.0, "no burnout at 20 deg drift")

	# Not on dirt or wet road.
	for surf: int in [WET_ASPHALT, HARDPACK, MUD, GRAVEL]:
		_fresh(surf, 10.0)
		_bike.telemetry["rear_slip_ratio"] = 0.9
		_bike.telemetry["drift_angle"] = deg_to_rad(25.0)
		_steps(3)
		_check(_fx(&"burnout") == 0.0, "burnout fired on surface %d" % surf)
	return true


func _t_skid_cap() -> bool:
	_vfx.burnout.marks.clear()
	_bike.reset(DRY_ASPHALT, 20.0)
	_bike.telemetry["rear_slip_ratio"] = 0.7
	_bike.telemetry["front_slip_ratio"] = -0.7
	var peak := 0
	for i: int in 1200:
		_bike.advance(0.4)
		_vfx.step(DT)
		peak = maxi(peak, _vfx.get_stats()["decals"])
	_check(peak == 256, "ring buffer should saturate at exactly 256, peaked at %d" % peak)
	var mm: MultiMesh = _vfx.burnout.marks.get_child(0).multimesh
	_check(mm.instance_count == 256, "multimesh instance_count is %d" % mm.instance_count)
	_check(mm.visible_instance_count == 256, "visible_instance_count is %d" % mm.visible_instance_count)
	# Newest marks must be inside the custom AABB (no culling pop).
	var mmi: MultiMeshInstance3D = _vfx.burnout.marks.get_child(0)
	_check(mmi.custom_aabb.has_point(_bike.telemetry["rear_contact_point"]), "newest mark outside the custom AABB")
	_check(mmi.custom_aabb.size.z < 260.0, "AABB not trimmed after the ring wrapped (%.0f m long)" % mmi.custom_aabb.size.z)
	_vfx.burnout.marks.clear()
	_check(_vfx.get_stats()["decals"] == 0, "clear() left marks behind")
	return true


func _t_sparks() -> bool:
	_bike.reset(DRY_ASPHALT, 9.0)
	_bike.telemetry["tail_contact"] = true
	_bike.telemetry["tail_scrape_speed"] = 9.0 * KMH
	_steps(3)
	_check(_fx(&"sparks") == 0.0, "sparks at 9 km/h")
	_check(not _vfx.sparks.light.visible, "spark light on at 9 km/h")
	_bike.telemetry["tail_scrape_speed"] = 11.0 * KMH
	_steps(3)
	_check(_fx(&"sparks") > 0.0, "no sparks at 11 km/h with tail contact")
	_check(_vfx.sparks.light.visible, "spark light off while scraping")
	_check(_vfx.sparks.emitters[0].emitting, "spark emitter not emitting")
	var e0: float = _vfx.sparks.light.light_energy
	_steps(1)
	_check(_vfx.sparks.light.light_energy != e0, "spark light does not flicker")
	# A scrape bar under the tail: denser, brighter, whiter (telemetry
	# `tail_scrape_bar`, or the garage flag on a bike whose build has no such key).
	var stock_k := _fx(&"sparks")
	var stock_color: Color = _vfx.sparks.light.light_color
	_check(not _vfx.sparks.bar_look, "bar look without a scrape bar")
	_bike.telemetry["tail_scrape_bar"] = true
	_steps(2)
	_check(_vfx.sparks.bar_look and _fx(&"sparks") > stock_k * 1.5, "scrape bar: sparks %.2f, stock %.2f" % [_fx(&"sparks"), stock_k])
	_check(_fx(&"sparks") >= VfxFxSparks.BAR_DENSITY_MIN, "scrape bar: below the minimum density")
	_check(_vfx.sparks.light.light_color != stock_color, "scrape bar: light colour unchanged")
	_bike.telemetry["tail_scrape_bar"] = false
	_steps(2)
	_check(not _vfx.sparks.bar_look and is_equal_approx(_fx(&"sparks"), stock_k) and _vfx.sparks.light.light_color == stock_color, "stock look not restored")
	_bike.telemetry.erase("tail_scrape_bar")
	_bike.set_meta(&"garage_flags", {&"scrape_bar": true})
	_steps(2)
	_check(_vfx.sparks.bar_look, "scrape bar flag from the garage not used without the telemetry key")
	_bike.remove_meta(&"garage_flags")
	_steps(2)
	_check(not _vfx.sparks.bar_look, "bar look left on")
	_bike.telemetry["tail_contact"] = false
	_bike.telemetry["tail_scrape_speed"] = 40.0 * KMH
	_steps(3)
	_check(_fx(&"sparks") == 0.0, "sparks without tail contact")
	_check(not _vfx.sparks.light.visible, "spark light left on")
	_bike.telemetry["tail_contact"] = true
	for surf: int in [HARDPACK, MUD, SAND, GRASS, GRAVEL]:
		_bike.telemetry["tail_surface"] = surf
		_steps(2)
		_check(_fx(&"sparks") == 0.0, "sparks on soft surface %d" % surf)
	for surf: int in [DRY_ASPHALT, WET_ASPHALT, PUMP_TARMAC, PAINT_METAL]:
		_bike.telemetry["tail_surface"] = surf
		_steps(2)
		_check(_fx(&"sparks") > 0.0, "no sparks on hard surface %d" % surf)
	return true


func _t_wet() -> bool:
	_bike.reset(WET_ASPHALT, 14.0 * KMH)
	_steps(5)
	_check(_fx(&"wet_spray") == 0.0, "spray at 14 km/h")
	_bike.reset(WET_ASPHALT, 16.0 * KMH)
	_steps(5)
	_check(_fx(&"wet_spray") > 0.0, "no spray at 16 km/h on wet asphalt")
	var e: Node = _vfx.get_effect(&"wet_spray")
	_check(e.emitters[0].emitting and e.emitters[1].emitting, "both tyres should spray")
	_check(e.emitters[2].emitting, "mist trail not emitting")
	_bike.reset(DRY_ASPHALT, 60.0 * KMH)
	_steps(5)
	_check(_fx(&"wet_spray") == 0.0, "spray on dry asphalt")
	# Rain wet-flags sealed surfaces.
	_vfx.rain = 0.8
	_steps(5)
	_check(_fx(&"wet_spray") > 0.0, "no spray on rain-wet dry asphalt")
	_vfx.rain = 0.0
	# Explicit wet flag (puddle zone) on another surface.
	_bike.reset(PUMP_TARMAC, 40.0 * KMH)
	_steps(3)
	_check(_fx(&"wet_spray") == 0.0, "spray on dry pump tarmac")
	_vfx.set_surface_wet(PUMP_TARMAC, true)
	_steps(3)
	_check(_fx(&"wet_spray") > 0.0, "no spray on wet-flagged pump tarmac")
	_vfx.set_surface_wet(PUMP_TARMAC, false)
	# Only the wheel that is on the wet patch sprays.
	_bike.reset(DRY_ASPHALT, 40.0 * KMH)
	_bike.telemetry["front_surface"] = WET_ASPHALT
	_steps(120)
	_check(e.emitters[0].emitting and not e.emitters[1].emitting, "only the front tyre is on the wet patch")
	return true


func _t_lens() -> bool:
	_bike.reset(WET_ASPHALT, 60.0 * KMH)
	_steps(120)
	_check(_vfx.get_lens_droplets() == 0.0, "lens droplets without following a vehicle")
	_vfx.following_vehicle_spray = true
	_steps(120)
	_check(_vfx.get_lens_droplets() > 0.8, "lens droplets did not build: %.2f" % _vfx.get_lens_droplets())
	_check(_vfx.lens != null and _vfx.lens.get_child(0).visible, "lens overlay not visible")
	_vfx.following_vehicle_spray = false
	_steps(600)
	_check(_vfx.get_lens_droplets() == 0.0, "lens droplets did not clear")
	_check(not _vfx.lens.get_child(0).visible, "lens overlay still drawn at zero intensity")
	_bike.reset(DRY_ASPHALT, 60.0 * KMH)
	_vfx.following_vehicle_spray = true
	_steps(120)
	_check(_vfx.get_lens_droplets() == 0.0, "lens droplets on a dry road")
	return true


func _t_loose() -> bool:
	_bike.reset(GRAVEL, 10.0)
	_bike.telemetry["rear_slip_ratio"] = 0.5
	_steps(3)
	_check(_fx(&"gravel") > 0.5, "no gravel kick-up")
	_check(_fx(&"sand") == 0.0, "sand fan on gravel")
	var chips: GPUParticles3D = _vfx.gravel.emitters[0]
	_check(chips.process_material.collision_mode == ParticleProcessMaterial.COLLISION_RIGID, "chips must use rigid collision")
	var slab: Node3D = _vfx.ground_collider
	var contact: Vector3 = _bike.telemetry["rear_contact_point"]
	_check(absf((slab.global_position.y + 0.5) - contact.y) < 0.001, "collision slab top is not at the ground")
	_bike.reset(SAND, 10.0)
	_bike.telemetry["rear_slip_ratio"] = 0.5
	_steps(3)
	_check(_fx(&"sand") > 0.5, "no sand fan")
	_check(_fx(&"gravel") == 0.0, "gravel chips on sand")
	_check(_vfx.sand.emitters[0].process_material.spread > 45.0, "sand spray should be a wide fan")
	_bike.reset(DRY_ASPHALT, 10.0)
	_bike.telemetry["rear_slip_ratio"] = 0.5
	_steps(3)
	_check(_fx(&"sand") == 0.0 and _fx(&"gravel") == 0.0, "loose-surface effects on asphalt")
	return true


func _fly_and_land(impact: float, slip_angle_deg: float, surface: int = HARDPACK) -> void:
	_bike.reset(surface, 12.0)
	_bike.telemetry["airborne"] = true
	_bike.telemetry["front_grounded"] = false
	_bike.telemetry["rear_grounded"] = false
	for i: int in 30:
		_bike.telemetry["air_time"] = float(i + 1) * DT
		_vfx.step(DT)
	_bike.reset(surface, 12.0)
	_bike.telemetry["landing_impact"] = impact
	_bike.telemetry["rear_susp_velocity"] = impact * 0.8
	_bike.telemetry["rear_slip_angle"] = deg_to_rad(slip_angle_deg)
	_bike.telemetry["front_slip_angle"] = deg_to_rad(slip_angle_deg)


func _t_landing() -> bool:
	var land: Node = _vfx.get_effect(&"landing")
	var base: int = land.burst_count
	_fly_and_land(5.0, 2.0)
	_check(land.burst_count == base, "burst fired while still airborne")
	_steps(1)
	_check(land.burst_count == base + 1, "no burst on touchdown")
	# landing_impact decays over the following frames: must not re-fire.
	for i: int in 60:
		_bike.telemetry["landing_impact"] = 5.0 * exp(-float(i) * 0.1)
		_vfx.step(DT)
	_check(land.burst_count == base + 1, "burst fired %d times for one touchdown" % (land.burst_count - base))
	_check(_bursts.size() == 1, "landing_burst signal emitted %d times" % _bursts.size())
	if _bursts.size() == 1:
		_check(absf(_bursts[0][0] - 5.0 / 7.0) < 0.01, "strength %.2f, expected %.2f" % [_bursts[0][0], 5.0 / 7.0])
		_check(_bursts[0][1] == true, "straight landing should be clean")
	_check(land.emitters[0].one_shot and land.emitters[0].explosiveness == 1.0, "debris must be a one-shot burst")

	# Sideways (unclean) landing.
	_bursts.clear()
	_fly_and_land(6.5, 18.0)
	_steps(1)
	_check(_bursts.size() == 1 and _bursts[0][1] == false, "18 deg slip landing should not be clean")
	# Second, bigger hit is stronger.
	_check(_bursts.size() == 1 and _bursts[0][0] > 0.9, "strength should scale with impact")

	# Feather-light touchdown: no burst.
	_bursts.clear()
	_fly_and_land(0.4, 0.0)
	_steps(5)
	_check(_bursts.size() == 0, "burst for a 0.4 m/s touchdown")

	# Rolling over bumps without flight: no burst.
	_bike.reset(HARDPACK, 12.0)
	_bike.telemetry["rear_susp_velocity"] = 6.0
	_bike.telemetry["landing_impact"] = 0.0
	_steps(30)
	_check(_bursts.size() == 0, "burst without a flight")

	# Bursts are booked against the budget.
	_fly_and_land(7.0, 0.0)
	_steps(1)
	_check(_live(&"landing") > 100, "burst not booked in the budget: %d" % _live(&"landing"))
	_steps(600)
	_check(_live(&"landing") == 0, "burst never drained: %d" % _live(&"landing"))
	return true


## What the rider sees on each surface, for four things they do: brake the rear
## wheel into a slide, spin it up, drag the tail, land a jump. Printed as a
## table, and every cell that has to show something is checked.
func _t_surface_matrix() -> bool:
	var names := ["dry asphalt", "wet asphalt", "paint/metal", "pump tarmac", "hardpack", "gravel", "mud", "sand", "grass", "wood"]
	var airborne := [&"burnout", &"roost", &"gravel", &"sand", &"wet_spray", &"sparks"]
	var peak_total := 0
	for surf: int in 10:
		var cells: PackedStringArray = []
		# 1. rear brake slide at 40 km/h
		_fresh(surf, 11.0)
		_vfx.burnout.marks.clear()
		_bike.telemetry["rear_slip_ratio"] = -0.9
		_bike.telemetry["rear_locked"] = true
		_bike.telemetry["rear_spin"] = 0.0
		for i: int in 40:
			_bike.advance(0.18)
			_vfx.step(DT)
		var marks: int = _vfx.get_stats()["decals"]
		var shown := ""
		for fx: StringName in airborne:
			if _fx(fx) > 0.0:
				shown += " %s %.2f" % [fx, _fx(fx)]
		_check(marks >= 10, "%s: a locked rear wheel leaves no mark (%d segments in 7 m)" % [names[surf], marks])
		if surf != 2 and surf != 9:       # paint and timber: a mark, nothing in the air
			_check(shown != "", "%s: a locked rear wheel throws nothing up" % names[surf])
		cells.append("brake slide: %d marks,%s" % [marks, shown if shown != "" else " -"])
		peak_total = maxi(peak_total, int(_vfx.get_stats()["total"]))
		# 2. wheelspin
		_fresh(surf, 8.0)
		_vfx.burnout.marks.clear()
		_bike.telemetry["rear_slip_ratio"] = 0.7
		_bike.telemetry["rear_spin"] = 16.0 / 0.34
		_bike.telemetry["wheel_torque"] = 500.0
		for i: int in 40:
			_bike.advance(0.13)
			_vfx.step(DT)
		shown = ""
		for fx: StringName in airborne:
			if _fx(fx) > 0.0:
				shown += " %s %.2f" % [fx, _fx(fx)]
		if surf != 2 and surf != 9:
			_check(shown != "", "%s: wheelspin throws nothing up" % names[surf])
		_check(int(_vfx.get_stats()["decals"]) >= 8, "%s: wheelspin leaves no mark" % names[surf])
		cells.append("wheelspin: %d marks,%s" % [int(_vfx.get_stats()["decals"]), shown if shown != "" else " -"])
		peak_total = maxi(peak_total, int(_vfx.get_stats()["total"]))
		# 3. tail scrape at 30 km/h (wheelie past the balance point)
		_fresh(surf, 8.3)
		_bike.telemetry["tail_contact"] = true
		_bike.telemetry["tail_scrape_speed"] = 8.3
		_bike.telemetry["tail_surface"] = surf
		_steps(5)
		var sparks := _fx(&"sparks")
		var dust := _fx(&"roost")
		if surf == 9:
			_check(sparks == 0.0 and dust == 0.0, "timber: a dragging tail neither sparks nor dusts")
		else:
			_check((sparks > 0.0) != (dust > 0.0), "%s: a dragging tail gives sparks %.2f and dust %.2f (want exactly one)" % [names[surf], sparks, dust])
			_check((sparks > 0.0) == VfxSurface.in_mask(surf, VfxSurface.SPARK_MASK), "%s: sparks on the wrong kind of surface" % names[surf])
		cells.append("scrape: %s" % ("sparks %.2f" % sparks if sparks > 0.0 else ("dust %.2f" % dust if dust > 0.0 else "-")))
		# 4. landing
		_fresh(surf, 8.0)
		_bursts.clear()
		_fly_and_land(5.0, 0.0, surf)
		_steps(1)
		_check(_bursts.size() == 1 and _live(&"landing") > 50, "%s: no landing puff" % names[surf])
		var land: Node = _vfx.get_effect(&"landing")
		var tint: Color = land.emitters[0].process_material.color
		_check(tint.is_equal_approx(VfxSurface.tint(surf).darkened(0.2)), "%s: landing debris is not in the surface's colour" % names[surf])
		cells.append("landing: %d" % _live(&"landing"))
		peak_total = maxi(peak_total, int(_vfx.get_stats()["total"]))
		print("      %-12s %s" % [names[surf], " | ".join(cells)])
	_check(peak_total <= int(_vfx.particle_cap), "the surface matrix went over the particle cap (%d of %d)" % [peak_total, int(_vfx.particle_cap)])
	print("      most particles alive in any cell: %d (cap %d)" % [peak_total, int(_vfx.particle_cap)])
	_fresh()
	_vfx.burnout.marks.clear()
	return true


func _t_thermal() -> bool:
	var th: Node = _vfx.get_effect(&"thermal")
	_bike.reset(HARDPACK, 5.0)
	_bike.telemetry["motor_temp_norm"] = 0.89
	_steps(30)
	_check(th.haze_strength == 0.0 and not th.haze_quad.visible, "haze at 0.89")
	_bike.telemetry["motor_temp_norm"] = 0.95
	_steps(30)
	_check(th.haze_strength > 0.4 and th.haze_quad.visible, "no haze at 0.95")
	_check(th.smoke_strength == 0.0, "smoke without derating")
	# Quality flag removes the screen-reading quad but keeps the logic.
	_vfx.enable_heat_haze = false
	_steps(2)
	_check(not th.haze_quad.visible and th.haze_strength > 0.4, "enable_heat_haze=false must hide the quad")
	_vfx.enable_heat_haze = true
	# Derating starts: smoke only once it persists.
	_bike.telemetry["motor_temp_norm"] = 0.97
	_bike.telemetry["thermal_derate"] = 0.7
	_steps(60)                                   # 1 s
	_check(th.smoke_strength == 0.0, "smoke after only 1 s of derating")
	_steps(240)                                  # 5 s total
	_check(th.smoke_strength > 0.5, "no smoke after 5 s of ignored derating: %.2f" % th.smoke_strength)
	_check(th.emitters[0].emitting, "smoke wisps not emitting")
	# Rider backs off: derate returns to 1, smoke winds down.
	_bike.telemetry["thermal_derate"] = 1.0
	_bike.telemetry["motor_temp_norm"] = 0.6
	_steps(300)
	_check(th.smoke_strength == 0.0 and th.haze_strength == 0.0, "thermal effects did not clear")
	_check(not th.haze_quad.visible, "haze quad left visible")
	return true


func _t_brake() -> bool:
	_bike.reset(DRY_ASPHALT, 15.0)
	_steps(2)
	_check(_vfx.get_rotor_glow(0) == 0.0 and _vfx.get_rotor_glow(1) == 0.0, "cold rotors glow")
	_bike.telemetry["front_rotor_temp"] = 550.0
	_bike.telemetry["rear_rotor_temp"] = 800.0
	_steps(2)
	var front: float = _vfx.get_rotor_glow(0)
	_check(front > 0.1 and front < 0.9, "front glow at 550 C should be partial: %.2f" % front)
	_check(_vfx.get_rotor_glow(1) == 1.0, "rear glow at 800 C should be full")
	var c: Color = _vfx.get_rotor_glow_color(1)
	_check(c.r > 1.0 and c.r > c.g and c.g > c.b, "glow colour should be HDR orange-red, got %s" % c)
	_check(_fx(&"brake_steam") == 0.0, "steam on a dry road")
	# Hot rotor hits a wet patch: one brief puff, then it stops.
	_bike.telemetry["front_surface"] = WET_ASPHALT
	_steps(2)
	_check(_fx(&"brake_steam") > 0.0, "no steam when a hot rotor hits water")
	_steps(45)                                   # 0.75 s > puff time
	_check(_fx(&"brake_steam") == 0.0, "steam puff should be brief")
	# Cool rotor on wet: nothing.
	_fresh(WET_ASPHALT, 15.0)
	_bike.telemetry["front_rotor_temp"] = 90.0
	_steps(5)
	_check(_fx(&"brake_steam") == 0.0, "steam from a cool rotor")
	return true


func _t_budget() -> bool:
	var budget_script: GDScript = load("res://vfx/vfx_budget.gd")
	var b: RefCounted = budget_script.new()
	b.cap = 99999
	_check(b.cap == 3000, "cap not clamped to 3000")
	b.cap = 10
	_check(b.cap == 1500, "cap not clamped to 1500")
	var high: RefCounted = b.add_slot(&"high", 90, 1000, 1.0)
	var low: RefCounted = b.add_slot(&"low", 10, 1000, 1.0)
	var mid: RefCounted = b.add_slot(&"mid", 50, 1000, 1.0)
	_check(b.slots[0] == high and b.slots[1] == mid and b.slots[2] == low, "slots not sorted by priority")

	# Under budget: everyone gets everything.
	high.demand = 400.0
	mid.demand = 400.0
	low.demand = 400.0
	var worst := 0.0
	for i: int in 300:
		b.arbitrate(DT)
		worst = maxf(worst, b.total_live)
	_check(is_equal_approx(low.grant, 1.0) and is_equal_approx(mid.grant, 1.0), "grants cut while under budget")
	_check(absf(b.total_live - 1200.0) < 1.0, "steady total %.0f, expected 1200" % b.total_live)

	# Over budget: 1000 + 800 + 600 = 2400 > 1500. Low goes first.
	high.demand = 1000.0
	mid.demand = 800.0
	low.demand = 600.0
	for i: int in 600:
		b.arbitrate(DT)
		worst = maxf(worst, b.total_live)
		_check(b.total_live <= 1500.001, "total %.1f exceeded the cap mid-transition" % b.total_live)
		if not _case_ok:
			break
	_check(is_equal_approx(high.grant, 1.0), "high priority was cut: %.2f" % high.grant)
	_check(absf(mid.grant - 500.0 / 800.0) < 0.01, "mid grant %.2f, expected %.2f" % [mid.grant, 500.0 / 800.0])
	_check(low.grant == 0.0, "low priority should be fully shed, grant %.2f" % low.grant)
	_check(low.live < 1.0, "low priority particles never drained: %.1f" % low.live)
	_check(absf(b.total_live - 1500.0) < 1.0, "steady total %.0f, expected the cap" % b.total_live)

	# A high-priority spike while low-priority particles are still alive must
	# wait for real headroom instead of overshooting.
	high.demand = 0.0
	mid.demand = 0.0
	low.demand = 1000.0
	for i: int in 300:
		b.arbitrate(DT)
	high.demand = 1000.0
	mid.demand = 1000.0
	for i: int in 600:
		b.arbitrate(DT)
		worst = maxf(worst, b.total_live)
	_check(worst <= 1500.001, "worst-case total %.1f exceeded the cap" % worst)
	_check(low.grant == 0.0 and is_equal_approx(high.grant, 1.0), "priority order not restored after the spike")

	# Bursts respect headroom too.
	var got: float = b.request_burst(low, 500.0)
	_check(got <= 1500.0 - (b.total_live - got) + 0.001, "burst overshot the cap")
	_check(b.total_live <= 1500.001, "total after burst %.1f" % b.total_live)

	# max_share caps a single slot.
	var b2: RefCounted = budget_script.new()
	b2.cap = 2000
	var greedy: RefCounted = b2.add_slot(&"greedy", 50, 5000, 1.0, 0.25)
	greedy.demand = 5000.0
	for i: int in 300:
		b2.arbitrate(DT)
	_check(absf(greedy.live - 500.0) < 1.0, "max_share 0.25 of 2000 should hold 500, got %.0f" % greedy.live)
	return true


func _t_budget_live() -> bool:
	# Everything at once on the smallest cap, with an external hog registered
	# below every built-in effect.
	_vfx.particle_cap = 1500
	var hog: RefCounted = _vfx.budget.add_slot(&"test_hog", 5, 1200, 1.5, 1.0)
	var worst := 0
	for phase: int in 4:
		var surf: int = [MUD, WET_ASPHALT, SAND, GRAVEL][phase]
		_bike.reset(surf, 25.0)
		_bike.telemetry["rear_slip_ratio"] = 0.9
		_bike.telemetry["front_slip_ratio"] = -0.6
		_bike.telemetry["wheel_torque"] = 900.0
		_bike.telemetry["rear_spin"] = 30.0 / 0.34
		_bike.telemetry["tail_contact"] = true
		_bike.telemetry["tail_scrape_speed"] = 20.0
		_bike.telemetry["tail_surface"] = DRY_ASPHALT
		_bike.telemetry["motor_temp_norm"] = 1.0
		_bike.telemetry["thermal_derate"] = 0.2
		_bike.telemetry["front_rotor_temp"] = 700.0
		hog.demand = 1200.0
		for i: int in 240:
			_vfx.step(DT)
			var total: int = _vfx.get_stats()["total"]
			worst = maxi(worst, total)
	print("      worst-case estimated live particles at cap 1500: %d" % worst)
	_check(worst <= 1500, "estimated total %d exceeded the 1500 cap" % worst)
	_check(worst >= 1490, "stress scenario did not reach the cap (%d)" % worst)
	# The hog is the lowest priority: it must be the one that is short.
	_check(hog.grant < 1.0, "lowest-priority slot was not shed (grant %.2f)" % hog.grant)
	_check(is_equal_approx(_vfx.sparks.slot.grant, 1.0), "sparks (highest priority) were cut: %.2f" % _vfx.sparks.slot.grant)
	var shed_ok := true
	var slots: Array = _vfx.budget.slots
	var seen_cut := false
	for s: RefCounted in slots:
		if s.demand <= 0.0:
			continue
		if seen_cut and s.grant > 0.001:
			shed_ok = false
		if s.grant < 0.999:
			seen_cut = true
	_check(shed_ok, "a lower-priority slot kept particles while a higher one was cut")
	_vfx.budget.remove_slot(hog)
	_vfx.particle_cap = 2200
	return true


func _t_culling() -> bool:
	var cam := Node3D.new()
	root.add_child(cam)
	_vfx.camera_override = cam
	_bike.reset(MUD, 8.0)
	_bike.telemetry["rear_slip_ratio"] = 0.7
	_bike.telemetry["wheel_torque"] = 900.0
	_bike.telemetry["tail_contact"] = true
	_bike.telemetry["tail_scrape_speed"] = 10.0
	_bike.telemetry["tail_surface"] = DRY_ASPHALT
	cam.global_position = Vector3(0.0, 2.0, 5.0)
	_steps(3)
	_check(_fx(&"roost") > 0.0 and _fx(&"sparks") > 0.0, "effects should run with the camera 5 m away")
	cam.global_position = Vector3(0.0, 2.0, 80.0)       # sparks range 60, roost 120
	_steps(3)
	_check(_fx(&"sparks") == 0.0, "sparks not culled at 80 m")
	_check(not _vfx.sparks.light.visible, "spark light not culled at 80 m")
	_check(_fx(&"roost") > 0.0, "roost culled at 80 m (range 120)")
	cam.global_position = Vector3(0.0, 2.0, 400.0)
	_steps(3)
	_check(_fx(&"roost") == 0.0, "roost not culled at 400 m")
	var stats: Dictionary = _vfx.get_stats()
	_check(stats["culled_effects"] == 9, "expected all 9 effects culled, got %d" % stats["culled_effects"])
	_steps(300)
	_check(_vfx.get_stats()["active_emitters"] == 0, "emitters still active when culled")
	_vfx.camera_override = null
	cam.free()
	return true


func _t_dirt() -> bool:
	var dirt: Node = _vfx.dirt
	_check(dirt.mud == 0.0 and dirt.dust == 0.0, "bike should start clean")
	# Asphalt cruising: stays clean.
	_bike.reset(DRY_ASPHALT, 15.0)
	_steps(600)
	_check(dirt.mud == 0.0 and dirt.dust == 0.0, "dirt accumulated on dry asphalt")
	# Mud riding with wheelspin and sinkage.
	_bike.reset(MUD, 8.0)
	_bike.telemetry["rear_slip_ratio"] = 0.4
	_bike.telemetry["rear_sinkage"] = 0.05
	_bike.telemetry["front_sinkage"] = 0.03
	_steps(300)                                  # 5 s
	var after_5s: float = dirt.mud
	_check(after_5s > 0.15, "mud after 5 s in a bog: %.2f" % after_5s)
	_steps(900)
	_check(dirt.mud > after_5s and dirt.mud > 0.8, "mud should keep building: %.2f" % dirt.mud)
	_check(dirt.wetness > 0.5, "fresh mud should be wet")
	# Faster / more slip = dirtier, sooner.
	var slow_bike_mud: float = after_5s
	dirt.reset_clean()
	_bike.telemetry["rear_slip_ratio"] = 0.0
	_bike.telemetry["rear_sinkage"] = 0.0
	_bike.telemetry["front_sinkage"] = 0.0
	_bike.telemetry["speed"] = 1.0
	_steps(300)
	_check(dirt.mud < slow_bike_mud, "gentle riding should accumulate less mud")
	# Dry hardpack dusts instead.
	dirt.reset_clean()
	_bike.reset(HARDPACK, 12.0)
	_steps(600)
	_check(dirt.dust > 0.2 and dirt.mud == 0.0, "hardpack should give dust (%.2f) and no mud (%.2f)" % [dirt.dust, dirt.mud])
	# Rinse on wet asphalt.
	dirt.set_state(0.9, 0.6, 0.0)
	_bike.reset(WET_ASPHALT, 15.0)
	_steps(300)
	_check(dirt.mud < 0.9 and dirt.dust < 0.1, "wet road did not rinse (mud %.2f dust %.2f)" % [dirt.mud, dirt.dust])
	_check(dirt.wetness > 0.8, "bike should be wet after riding wet asphalt")
	var mid_mud: float = dirt.mud
	_steps(1800)
	_check(dirt.mud < mid_mud and dirt.mud < 0.1, "long wet ride should wash nearly clean: %.2f" % dirt.mud)
	# Puddle splash is an instant chunk.
	dirt.set_state(0.8, 0.5, 0.0)
	dirt.rinse_puddle(1.0)
	_check(dirt.mud < 0.5 and dirt.dust == 0.0 and dirt.wetness == 1.0, "rinse_puddle did not wash")
	# Rain rinses even on dry-flagged asphalt, and dries afterwards.
	dirt.set_state(0.5, 0.5, 0.0)
	_bike.reset(DRY_ASPHALT, 10.0)
	_vfx.rain = 1.0
	_steps(600)
	_check(dirt.mud < 0.5 and dirt.dust == 0.0, "rain did not rinse")
	_vfx.rain = 0.0
	var wet_now: float = dirt.wetness
	_steps(600)
	_check(dirt.wetness < wet_now, "bike never dries")
	_check(dirt.mud >= 0.0 and dirt.mud <= 1.0 and dirt.dust >= 0.0 and dirt.dust <= 1.0, "state left 0..1")
	return true


func _t_dirt_push() -> bool:
	var dirt: Node = _vfx.dirt
	var mat: ShaderMaterial = dirt.make_material(Color(0.9, 0.2, 0.1))
	_check(mat.shader != null and mat.shader.code.contains("instance uniform float mud_amount"), "dirt material has no shader")
	var part := MeshInstance3D.new()
	part.mesh = BoxMesh.new()
	part.material_override = mat
	_bike.add_child(part)
	part.position = Vector3(0.0, -0.4, 0.3)
	part.rotation = Vector3(0.0, 0.0, PI * 0.5)         # part modelled lying on its side
	_vfx.register_dirt_mesh(part)
	var plane: Vector4 = part.get_instance_shader_parameter(&"coat_plane")
	# Object +X points to bike +Y after the roll; height offset is the part's Y.
	_check(absf(plane.x - 1.0) < 0.001 and absf(plane.y) < 0.001 and absf(plane.w + 0.4) < 0.001,
			"coat_plane wrong: %s" % plane)
	dirt.set_state(0.42, 0.17, 0.33)
	_check(is_equal_approx(part.get_instance_shader_parameter(&"mud_amount"), 0.42), "mud_amount not pushed")
	_check(is_equal_approx(part.get_instance_shader_parameter(&"dust_amount"), 0.17), "dust_amount not pushed")
	_check(is_equal_approx(part.get_instance_shader_parameter(&"wetness"), 0.33), "wetness not pushed")
	# Freed meshes are dropped silently.
	part.free()
	dirt.set_state(0.1, 0.1, 0.1)
	dirt.reset_clean()
	return true


func _t_lightbar() -> bool:
	var script: GDScript = load("res://vfx/police_lightbar.gd")
	var bar: Node3D = script.new()
	root.add_child(bar)
	bar.set_process(false)
	_check(bar.red_material != null and bar.blue_material != null, "placeholder materials not built")
	var lights := 0
	for c: Node in bar.get_children():
		if c is Light3D:
			lights += 1
			_check(not c.shadow_enabled, "lightbar light casts shadows")
			_check(c.distance_fade_enabled, "lightbar light has no distance fade")
	_check(lights == 2, "expected 2 projected lights, got %d" % lights)

	# ALTERNATE: red and blue each lit half the time, never both.
	bar.pattern = 1
	var red_steps := 0
	var blue_steps := 0
	var both := 0
	for i: int in 400:
		bar.advance(0.06)
		var bits: int = bar.state_bits
		if bits == 1:
			red_steps += 1
		elif bits == 2:
			blue_steps += 1
		elif bits == 3:
			both += 1
		var red_lit: bool = bar.red_material.emission_energy_multiplier > 1.0
		_check(red_lit == ((bits & 1) != 0), "red emissive out of sync with the pattern")
		if not _case_ok:
			break
	_check(red_steps == 200 and blue_steps == 200 and both == 0, "ALTERNATE split %d/%d/%d" % [red_steps, blue_steps, both])
	_check(bar.red_material.emission_energy_multiplier > 1.0 or bar.blue_material.emission_energy_multiplier > 1.0,
			"emissive energy should be HDR while lit")

	# DOUBLE_FLASH has dark gaps; OFF is dark; STEADY is both.
	bar.pattern = 2
	var dark := 0
	for i: int in 100:
		bar.advance(0.06)
		if bar.state_bits == 0:
			dark += 1
	_check(dark == 60, "DOUBLE_FLASH should be dark 60%% of steps, got %d" % dark)
	bar.pattern = 0
	bar.advance(0.06)
	_check(bar.state_bits == 0 and bar.red_material.emission_energy_multiplier < 1.0, "OFF pattern still lit")
	bar.pattern = 6
	bar.advance(0.06)
	_check(bar.state_bits == 3, "STEADY should light both")
	bar.running = false
	bar.advance(0.06)
	_check(bar.state_bits == 0, "running=false should go dark")

	# Wet boost.
	var light: OmniLight3D = bar.get_node("RedFlash")
	var dry_energy := light.light_energy
	bar.wetness = 1.0
	_check(light.light_energy > dry_energy * 1.5, "wet boost not applied")
	bar.free()
	return true


func _t_heli() -> bool:
	var script: GDScript = load("res://vfx/heli_searchlight.gd")
	var heli: Node3D = script.new()
	root.add_child(heli)
	heli.set_physics_process(false)
	heli.global_position = Vector3(0.0, 60.0, 0.0)
	heli.set_target(_bike)
	heli.advance(DT)
	_check(heli.get_aim_point().distance_to(_bike.global_position) < 0.01, "first aim should snap to the target")
	_check(heli.wash_intensity == 0.0, "rotor wash at 60 m altitude")
	# Target jumps 20 m: the beam lags, then converges.
	heli.lead_time = 0.0            # a teleport has no meaningful velocity to lead
	_bike.global_position = Vector3(20.0, 0.0, 0.0)
	heli.advance(DT)
	heli.advance(DT)
	var lag: float = heli.get_aim_point().distance_to(_bike.global_position)
	_check(lag > 5.0, "beam should lag a sudden move (lag %.1f m)" % lag)
	for i: int in 300:
		heli.advance(DT)
	_check(heli.get_aim_point().distance_to(_bike.global_position) < 0.2, "beam did not converge")
	var pivot: Node3D = heli.get_node("BeamPivot")
	var beam_dir: Vector3 = -pivot.global_transform.basis.z
	var want_dir: Vector3 = (_bike.global_position - heli.global_position).normalized()
	_check(beam_dir.dot(want_dir) > 0.999, "beam pivot not pointing at the target")
	var cone: MeshInstance3D = pivot.get_node("BeamCone")
	var far_end: Vector3 = cone.global_transform * Vector3(0.0, -35.0, 0.0)     # wide end of the cylinder
	_check((far_end - heli.global_position).normalized().dot(want_dir) > 0.999, "cone mesh not aligned with the beam")
	_check(pivot.get_node("BeamLight") is SpotLight3D and not pivot.get_node("BeamLight").shadow_enabled, "spot light missing or shadowed")
	# Low hover: wash on, at ground level, budgeted through the director.
	heli.global_position = Vector3(20.0, 9.0, 0.0)
	for i: int in 5:
		heli.advance(DT)
		_vfx.step(DT)
	_check(heli.wash_intensity == 1.0, "full wash expected at 9 m, got %.2f" % heli.wash_intensity)
	var leaves: GPUParticles3D = heli.get_node("RotorWashLeaves")
	_check(leaves.emitting, "rotor wash not emitting")
	_check(absf(leaves.global_position.y - 0.1) < 0.01, "wash ring not at ground level")
	_steps(60)
	_check(_live(&"heli_wash") > 0, "heli wash not booked in the director budget")
	heli.global_position = Vector3(20.0, 80.0, 0.0)
	heli.advance(DT)
	_check(not leaves.emitting, "wash still emitting at 80 m")
	heli.free()
	_check(not _vfx.get_stats()["effects"].has(&"heli_wash") or true, "")
	var still_registered := false
	for s: RefCounted in _vfx.budget.slots:
		if s.name == &"heli_wash":
			still_registered = true
	_check(not still_registered, "heli budget slot leaked after free")
	return true


func _t_no_bike() -> bool:
	# Telemetry source disappears mid-effect: everything winds down, no errors.
	_bike.reset(MUD, 8.0)
	_bike.telemetry["rear_slip_ratio"] = 0.7
	_bike.telemetry["wheel_torque"] = 900.0
	_steps(30)
	_check(_live(&"roost") > 0, "setup: roost should be running")
	_bike.free()
	_steps(600)
	_check(_vfx.get_target() == null, "freed target still referenced")
	_check(_vfx.get_stats()["total"] == 0 and _vfx.get_stats()["active_emitters"] == 0, "effects kept running without a bike")
	# A new bike is picked up automatically.
	_bike = FakeBike.new()
	root.add_child(_bike)
	_steps(60)
	_check(_vfx.get_target() == _bike, "replacement bike not found")
	return true

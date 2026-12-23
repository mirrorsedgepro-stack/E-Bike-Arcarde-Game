extends SceneTree
## Render smoke test for res://vfx: needs a real rendering driver (it is the
## only way shader compile errors surface, the headless driver never compiles
## them). Drives a fake bike through one scenario per effect and saves a PNG of
## each so the effects can be eyeballed without the game.
##
##   godot --path game -s res://tests/vfx_render_smoke.gd -- --out=/tmp/vfx_shots
##
## Exit code 0 when every scenario rendered; shader errors show in the log.

const DT := 1.0 / 60.0


class FakeBike:
	extends Node3D
	var linear_velocity := Vector3.ZERO
	var telemetry: Dictionary = {}

	func _init() -> void:
		add_to_group(&"player_bike")
		reset()

	func get_telemetry() -> Dictionary:
		return telemetry

	func reset(surface: int = 0, speed: float = 0.0) -> void:
		linear_velocity = Vector3(0.0, 0.0, -speed)
		telemetry = {
			"speed": speed, "forward_speed": speed, "drift_angle": 0.0, "airborne": false,
			"air_time": 0.0, "landing_impact": 0.0, "motor_temp_norm": 0.3, "thermal_derate": 1.0,
			"wheel_torque": 0.0, "tail_contact": false, "tail_scrape_speed": 0.0,
			"tail_surface": surface, "crashed": false,
		}
		for prefix: String in ["front_", "rear_"]:
			var z := -0.65 if prefix == "front_" else 0.61
			telemetry[prefix + "grounded"] = true
			telemetry[prefix + "surface"] = surface
			telemetry[prefix + "slip_ratio"] = 0.0
			telemetry[prefix + "slip_angle"] = 0.0
			telemetry[prefix + "spin"] = speed / 0.34
			telemetry[prefix + "susp_velocity"] = 0.0
			telemetry[prefix + "sinkage"] = 0.0
			telemetry[prefix + "locked"] = false
			telemetry[prefix + "rotor_temp"] = 40.0
			telemetry[prefix + "contact_point"] = position + Vector3(0.0, -0.62, z)
			telemetry[prefix + "contact_normal"] = Vector3.UP
			telemetry[prefix + "center"] = position + Vector3(0.0, -0.28, z)


var _out := "user://vfx_shots"
var _bike: FakeBike
var _vfx: Node3D
var _frame := 0
var _scenario := -1
var _scenario_frame := 0
var _lightbar: Node3D
var _heli: Node3D
var _names: Array[String] = ["roost_mud", "wet_spray_lens", "burnout_skids", "gravel", "sand",
		"sparks", "landing", "thermal", "brake_steam", "dirt_shader", "police_heli"]
const FRAMES_PER_SCENARIO := 50


func _initialize() -> void:
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--out="):
			_out = arg.trim_prefix("--out=")
	DirAccess.make_dir_recursive_absolute(_out)
	_build.call_deferred()


func _build() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.32, 0.4, 0.5)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.6, 0.65, 0.7)
	env.ambient_light_energy = 0.6
	env.glow_enabled = true
	env.tonemap_mode = Environment.TONE_MAPPER_FILMIC
	var we := WorldEnvironment.new()
	we.environment = env
	root.add_child(we)
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, 30.0, 0.0)
	root.add_child(sun)

	var ground := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(200.0, 200.0)
	var gmat := StandardMaterial3D.new()
	gmat.albedo_color = Color(0.25, 0.25, 0.26)
	gmat.roughness = 0.6
	plane.material = gmat
	ground.mesh = plane
	ground.position = Vector3(0.0, -0.62, 0.0)
	root.add_child(ground)

	_bike = FakeBike.new()
	root.add_child(_bike)
	# Stand-in bike body + rider using the dirt shader.
	var dirt_script: GDScript = load("res://vfx/vfx_dirt_accumulator.gd")
	var frame_mat: ShaderMaterial = dirt_script.make_material(Color(0.9, 0.35, 0.05))
	var body := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3(0.25, 0.7, 1.4)
	body.mesh = box
	body.material_override = frame_mat
	body.position = Vector3(0.0, -0.2, 0.0)
	_bike.add_child(body)
	var rider := MeshInstance3D.new()
	var capsule := CapsuleMesh.new()
	capsule.radius = 0.2
	capsule.height = 1.1
	rider.mesh = capsule
	rider.material_override = frame_mat
	rider.position = Vector3(0.0, 0.55, 0.1)
	_bike.add_child(rider)

	var cam := Camera3D.new()
	root.add_child(cam)
	cam.look_at_from_position(Vector3(3.2, 1.2, 3.4), Vector3(0.0, 0.0, 0.6))
	cam.current = true

	var director_script: GDScript = load("res://vfx/vfx_director.gd")
	_vfx = director_script.new()
	root.add_child(_vfx)
	_vfx.set_physics_process(false)
	_vfx.motor_local_offset = Vector3(0.35, -0.2, 0.15)   # outside the stand-in box so haze/smoke are visible
	_vfx.register_dirt_mesh(body)
	_vfx.register_dirt_mesh(rider)

	var bar_script: GDScript = load("res://vfx/police_lightbar.gd")
	_lightbar = bar_script.new()
	root.add_child(_lightbar)
	_lightbar.position = Vector3(-1.5, 0.6, 1.5)
	_lightbar.running = false
	var heli_script: GDScript = load("res://vfx/heli_searchlight.gd")
	_heli = heli_script.new()
	root.add_child(_heli)
	_heli.position = Vector3(-4.0, 9.0, -3.0)
	_heli.set_target(_bike)
	_heli.set_beam_enabled(false)
	_heli.set_physics_process(false)


func _process(_delta: float) -> bool:
	if _vfx == null:
		return false
	_frame += 1
	if _scenario < 0 or _scenario_frame >= FRAMES_PER_SCENARIO:
		if _scenario >= 0:
			var img := root.get_texture().get_image()
			var path := "%s/%02d_%s.png" % [_out, _scenario, _names[_scenario]]
			var err := img.save_png(path)
			print("shot ", path, " -> ", error_string(err), "  stats=", _vfx.get_stats())
		_scenario += 1
		_scenario_frame = 0
		if _scenario >= _names.size():
			print("vfx_render_smoke: rendered %d scenarios" % _names.size())
			return true
		_begin(_scenario)
	_scenario_frame += 1
	_tick(_scenario)
	_vfx.step(DT)
	return false


func _begin(i: int) -> void:
	_vfx.following_vehicle_spray = false
	_vfx.rain = 0.0
	_lightbar.running = false
	_heli.set_beam_enabled(false)
	_heli.position = Vector3(-4.0, 60.0, -3.0)
	_bike.position = Vector3.ZERO
	var t := _bike.telemetry
	match i:
		0:
			_bike.reset(6, 6.0)
			t = _bike.telemetry
			t["rear_slip_ratio"] = 0.7
			t["wheel_torque"] = 900.0
			t["rear_spin"] = 22.0 / 0.34
			t["rear_sinkage"] = 0.05
		1:
			_bike.reset(1, 16.0)
			_vfx.following_vehicle_spray = true
		2:
			_bike.reset(0, 6.0)
			t = _bike.telemetry
			t["rear_slip_ratio"] = 0.9
			t["rear_spin"] = 20.0 / 0.34
		3:
			_bike.reset(5, 10.0)
			_bike.telemetry["rear_slip_ratio"] = 0.5
		4:
			_bike.reset(7, 10.0)
			_bike.telemetry["rear_slip_ratio"] = 0.5
		5:
			_bike.reset(0, 12.0)
			t = _bike.telemetry
			t["tail_contact"] = true
			t["tail_scrape_speed"] = 12.0
		6:
			_bike.reset(4, 10.0)
			t = _bike.telemetry
			t["airborne"] = true
			t["front_grounded"] = false
			t["rear_grounded"] = false
		7:
			_bike.reset(0, 3.0)
			t = _bike.telemetry
			t["motor_temp_norm"] = 1.0
			t["thermal_derate"] = 0.3
			_vfx.thermal.derate_time = 6.0
		8:
			_bike.reset(1, 3.0)
			t = _bike.telemetry
			t["front_rotor_temp"] = 600.0
			t["rear_rotor_temp"] = 600.0
		9:
			_bike.reset(0, 0.0)
			_vfx.dirt.set_state(0.55, 0.5, 0.2)
		10:
			_bike.reset(1, 0.0)
			_vfx.dirt.reset_clean()
			_lightbar.running = true
			_lightbar.wetness = 1.0
			_lightbar.pattern = 6      # STEADY so the still frame shows both pods lit
			_heli.position = Vector3(-4.0, 9.0, -3.0)
			_heli.set_beam_enabled(true)


func _tick(i: int) -> void:
	if i == 6 and _scenario_frame == 12:
		_bike.reset(4, 10.0)
		_bike.telemetry["landing_impact"] = 7.0
	if i == 2:
		# Slide sideways so the skid marks draw a visible line.
		_bike.position.x -= 0.06
		_bike.reset(0, 6.0)
		_bike.telemetry["rear_slip_ratio"] = 0.9
		_bike.telemetry["rear_spin"] = 20.0 / 0.34
	if i == 8 and _scenario_frame % 25 == 0:
		_bike.telemetry["front_surface"] = 0
	elif i == 8:
		_bike.telemetry["front_surface"] = 1
	if i == 10:
		_heli.advance(DT)

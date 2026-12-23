extends Node
## Developer probe (not a pass/fail test): builds a venue, prints its layout
## sketch + stats, optionally rides it with the scripted rider and traces.
##   godot --headless --path game --fixed-fps 120 res://tests/venue_dev.tscn -- --venue=pump_track --tier=2 [--ride] [--trace] [--layout=x] [--time=60]

var _scene: VenueScene
var _ai: VenueAiRider
var _args := {}
var _time := 0.0
var _crashes := 0
var _max_acc := 0.0
var _prev_vy := 0.0
var _min_y := INF
var _stall := 0.0
var _step_t := -1.0
var _pump_d0 := -1.0
var _pump_mark := -1


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.trim_prefix("--").split("=")
		_args[kv[0]] = kv[1] if kv.size() > 1 else "1"
	_scene = VenueScene.new()
	_scene.venue_id = StringName(_args.get("venue", "pump_track"))
	add_child(_scene)
	var info := _scene.info
	print("venue %s: build %.0f ms, stats %s" % [info.id, info.build_ms, info.stats])
	print("surfaces %s" % [info.surface_summary])
	for key: StringName in info.layouts:
		var l := info.layout(key)
		print("layout %s: %.1f m, gates %s" % [key, l.length, l.gates.map(func(g: VenueInfo.Gate) -> float: return snappedf(g.s, 0.1))])
	for f in info.features:
		print("  feature %s" % [f])
	if _args.has("ascii"):
		for prop: String in ["main_path", "sm_path", "transfer_path", "path"]:
			var pth: Variant = _scene.venue.get(prop)
			if pth is TrackPath:
				print("%s: %.1f m, min self distance (>60 m apart) %.1f m" % [prop, pth.length, pth.min_self_distance(60.0)])
				print(pth.ascii(int(_args.get("cols", "110")), float(_args.get("mark", "100"))))
	if _args.has("probe"):
		await get_tree().physics_frame
		await get_tree().physics_frame
		var l0 := info.layout()
		for sv: String in String(_args["probe"]).split(","):
			var p0 := l0.line[int(float(sv) / l0.line_step) % l0.line.size()]
			var q := PhysicsRayQueryParameters3D.create(p0 + Vector3.UP * 6.0, p0 + Vector3.DOWN * 6.0, 1)
			var hit := get_viewport().world_3d.direct_space_state.intersect_ray(q)
			print("probe s=%s line %s -> %s y %.3f n %s" % [sv, p0, hit.collider.name if not hit.is_empty() else "-", hit.position.y if not hit.is_empty() else 0.0, hit.get("normal", Vector3.ZERO)])
	if not _args.has("ride"):
		get_tree().quit()
		return
	var tier := int(_args.get("tier", "2"))
	_scene.rider_input.enabled = false
	_scene.bike.preset = tier - 1
	_scene.bike.rebuild()
	_scene.bike.power_map = EBikeBody3D.POWER_MAP_FULL
	var lid := StringName(_args.get("layout", String(info.default_layout)))
	_scene.set_layout(lid)
	_scene.timer.tier_override = tier
	_ai = VenueAiRider.new()
	if _args.has("scale"):
		_ai.speed_scale = float(_args["scale"])
	add_child(_ai)
	_ai.setup(_scene.bike, info.layout(lid), tier)
	if _args.has("step"):
		_ai.modifier = func(a: VenueAiRider, c: Dictionary) -> void:
			var sp := float(_args["step"])
			var tt := _scene.bike.get_telemetry()
			if _step_t < 0.0 and float(tt.forward_speed) >= sp:
				_step_t = _time
			if _step_t >= 0.0:
				c.steer = float(_args.get("amt", "0.6"))
				c.throttle = float(_args.get("thr", "0.1"))
				c.front_brake = 0.0
				c.rear_brake = 0.0
				if int((_time - _step_t) * 120.0 + 0.5) % 12 == 0:
					print("t+%.1f lean %.1f alat %.2f v %.1f" % [_time - _step_t, rad_to_deg(tt.lean_angle), float(tt.forward_speed) * float(tt.yaw_rate) / 9.81, float(tt.forward_speed)])
				if _time - _step_t > 2.0:
					get_tree().quit()
	if _args.has("pump"):
		var pt := _scene.venue as PumpTrack
		var mode: String = _args["pump"]
		var lead := float(_args.get("lead", "0.5"))
		_scene.bike.set_regen_level(int(_args.get("regen", "0")))
		var z0: float = pt.roller_zones[0][0]
		_ai.modifier = func(a: VenueAiRider, c: Dictionary) -> void:
			var v := float(_scene.bike.get_telemetry().forward_speed)
			if _pump_d0 < 0.0 and a.distance > 20.0 and a.s >= z0 - 3.0 and a.s < z0:
				_pump_d0 = a.distance
				print("pump start v %.2f" % v)
			if _pump_d0 < 0.0:
				return
			c.throttle = 0.0
			c.front_brake = 0.0
			c.rear_brake = 0.0
			c.body_fore = 0.0
			var amp := float(_args.get("amp", "0.34"))
			var hn := clampf(pt.main_feature_height(a.s + lead) / amp, 0.0, 1.0)
			match mode:
				"low": c.crouch = 1.0
				"pump": c.crouch = hn
				"anti": c.crouch = 1.0 - hn
				"slope": c.crouch = 1.0 if pt.main_feature_slope(a.s + lead) > 0.0 else 0.0
				"sq": c.crouch = 1.0 if hn > 0.5 else 0.0
				_: c.crouch = 0.0
			var d := a.distance - _pump_d0
			if int(d / 25.0) != _pump_mark:
				_pump_mark = int(d / 25.0)
				print("pump d %.0f v %.2f crouch %.2f off %s" % [d, v, c.crouch, _scene.bike.get_telemetry().get("rider_offset", "?")])
			if v < 1.5:
				print("pump end: coasted %.1f m" % d)
				get_tree().quit()
	if _args.has("nosteer"):
		_ai.modifier = func(_a: VenueAiRider, c: Dictionary) -> void: c.steer = 0.0
	if _args.has("omega"):
		_ai.steer_omega = float(_args["omega"])
	if _args.has("zeta"):
		_ai.steer_damping = float(_args["zeta"])
	_scene.bike.crashed.connect(func(r: int) -> void:
		_crashes += 1
		print("[%.2f] CRASH reason %d at s=%.1f" % [_time, r, _ai.s]))
	_scene.timer.sector.connect(func(i: int, t: float, _d: float) -> void: print("[%.2f] sector %d: %.3f" % [_time, i + 1, t]))
	_scene.timer.lap_finished.connect(func(t: float, m: int, c: int) -> void: print("[%.2f] LAP %.3f medal %d cash %d" % [_time, t, m, c]))
	_scene.timer.invalidated.connect(func(r: StringName) -> void: print("[%.2f] INVALID %s" % [_time, r]))
	_scene.timer.speed_trap.connect(func(k: float, _b: float) -> void: print("[%.2f] trap %.1f km/h" % [_time, k]))


func _physics_process(delta: float) -> void:
	if _ai == null:
		return
	_time += delta
	var t := _scene.bike.get_telemetry()
	var vy := _scene.bike.linear_velocity.y
	if not t.airborne and _time > 1.0:
		_max_acc = maxf(_max_acc, absf(vy - _prev_vy) / delta)
	_prev_vy = vy
	_min_y = minf(_min_y, _scene.bike.global_position.y)
	if _time < 0.6:
		_ai.enabled = false
		_scene.bike.set_input(0, 0, 0, 0)
		_scene.bike.set_state_of_charge(0.9)
		return
	_ai.enabled = _crashes == 0
	if _args.has("trace") and _ai.s >= float(_args.get("from", "-1")) and _ai.s <= float(_args.get("to", "1e9")) and Engine.get_physics_frames() % int(_args.get("every", "30")) == 0:
		var p := _scene.bike.global_position
		print("[%6.2f] s %.1f xt %+.2f v %.1f (tgt %.1f) y %.2f pitch %+.1f lean %+.1f air %d thr %.2f fb %.2f st %+.2f surf %d/%d alat %.1f drift %+.1f gu %.2f/%.2f" % [
			_time, _ai.s, _ai.cross_track, float(t.forward_speed), _ai.target_speed, p.y, rad_to_deg(t.pitch_angle),
			rad_to_deg(t.lean_angle), int(t.airborne), _ai.controls.get("throttle", 0.0), _ai.controls.get("front_brake", 0.0),
			_ai.controls.get("steer", 0.0), t.front_surface, t.rear_surface, float(t.forward_speed) * float(t.yaw_rate) / 9.81, rad_to_deg(t.drift_angle), t.front_grip_usage, t.rear_grip_usage])
	if float(t.speed) < 0.3 and _time > 3.0:
		_stall += delta
	if _time > float(_args.get("time", "60")) or _stall > 0.5 or (_crashes > 0 and _time > 1.0) or _ai.laps >= int(_args.get("laps", "2")):
		for j: Dictionary in _ai.jumps:
			print("jump s %.1f v %.1f -> s %.1f  dist %.1f air %.2f impact %.1f pitch_err %+.1f" % [j.s0, j.v0, j.s1, j.dist, j.air_s, j.impact, j.pitch_err_deg])
		print("done: t %.1f laps %d dist %.1f crashes %d max|xt| %.2f max vert acc %.1f m/s2 min y %.2f" % [_time, _ai.laps, _ai.distance, _crashes, _ai.max_cross_track, _max_acc, _min_y])
		get_tree().quit()

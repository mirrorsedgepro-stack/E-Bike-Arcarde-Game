extends Node
## End-to-end play session: the real game from its main scene, played by a
## scripted "player" that only produces input events (keys, or pad buttons and
## axes) and reads the game's state to decide what to press next - the way a
## person reads the screen.
##
##   game/tests/e2e_play.sh tokyo kbm realistic        (rendered, private compositor, play + relaunch)
##
## Direct use (see e2e_play.sh for the full command line):
##   godot --path game -s res://tests/e2e_play.gd -- --e2e-map=tokyo --e2e-device=kbm|pad
##       --e2e-handling=realistic|arcade --e2e-phase=play|verify --e2e-out=/abs/dir
##       --save-dir=/abs/dir [--e2e-steps=a,b,c] [--e2e-venues=ride|keys|none] [--e2e-short]
##
## Phase `play`: first run -> save slot 2 -> Play -> map -> ride (cruise,
## wheelie, hop + air trick, kicker from the Spot Builder, grind, crash and
## recover, police and escape, cash / XP, garage purchase, next bike) ->
## pause -> main menu -> Quit. Phase `verify` (a second process on the same
## save folder): no first run, the slot card and Continue show the progress,
## Continue loads the same map with the same cash, parts, bike and handling.
##
## What is NOT input: reading state, and the placements marked STAGED in the
## report (the bike is put on an approach line with MapSession.reset_bike so
## that a step does not depend on minutes of roaming). Every step is recorded
## in <out>/report_<phase>.json as { name, ok, note, staged }.

const P := preload("res://net/net_protocol.gd")

const PAD := 0
const PWM_PERIOD := 0.15

var map_id := "tokyo"
var device := "kbm"
var handling := "realistic"
var phase := "play"
var out_dir := ""
var venues_mode := "none"
var short := false
var only_steps := PackedStringArray()
var slot_wanted := 2
var lan_pick := ""          # phase lan: the map this client chooses when it is offered the picker
var lan_players := 2        # phase lan: riders expected on the server
var lan_until := 0.0        # phase lan: unix time at which every client looks at the board (headless clients run faster than real time)

var _steps: Array = []
var _notes: PackedStringArray = []
var _metrics := {}
var _frame := 0
var _hz := 120.0
var _t := 0.0

# game handles (refreshed)
var _session: MapSession
var _gameplay: MapGameplay
var _bike: EBikeBody3D
var _living: LivingWorld
var _graph: RoadGraph
var _tel := {}

# controls the "player" wants right now
var _c := {"steer": 0.0, "throttle": 0.0, "front": 0.0, "rear": 0.0, "body": 0.0, "crouch": false, "mod": false}
var _down := {}          # key / pad button currently held
var _axes := {}          # pad axis -> value last sent

# lane following
var _edge := -1
var _route := PackedInt32Array()
var _route_i := 0
var _junctions := 0
var _stuck_t := 0.0
var _down_t := 0.0
var _resets := 0
var _spawn_resets := 0
var _crashes := 0
var _dist := 0.0
var _last_pos := Vector3.ZERO
var _max_speed := 0.0

# events
var _scored: Array = []
var _banked: Array = []
var _lost: Array = []
var _grinds: Array = []
var _escaped: Array = []
var _busted: Array = []
var _venues: Array = []
var _hits := 0
var _seen := {"vehicles": 0, "peds": 0, "police": 0}


# The SceneTree members this script uses, so the steps read like a main-loop script.
var root: Window:
	get:
		return get_tree().root
var physics_frame: Signal:
	get:
		return get_tree().physics_frame
var process_frame: Signal:
	get:
		return get_tree().process_frame
var current_scene: Node:
	get:
		return get_tree().current_scene
var paused: bool:
	get:
		return get_tree().paused


func change_scene_to_file(path: String) -> void:
	get_tree().change_scene_to_file(path)


func quit(code := 0) -> void:
	get_tree().quit(code)


func get_nodes_in_group(group: StringName) -> Array[Node]:
	return get_tree().get_nodes_in_group(group)


func get_first_node_in_group(group: StringName) -> Node:
	return get_tree().get_first_node_in_group(group)


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--e2e-map="):
			map_id = arg.get_slice("=", 1)
		elif arg.begins_with("--e2e-device="):
			device = arg.get_slice("=", 1)
		elif arg.begins_with("--e2e-handling="):
			handling = arg.get_slice("=", 1)
		elif arg.begins_with("--e2e-phase="):
			phase = arg.get_slice("=", 1)
		elif arg.begins_with("--e2e-out="):
			out_dir = arg.get_slice("=", 1)
		elif arg.begins_with("--e2e-venues="):
			venues_mode = arg.get_slice("=", 1)
		elif arg.begins_with("--e2e-steps="):
			only_steps = arg.get_slice("=", 1).split(",", false)
		elif arg.begins_with("--e2e-slot="):
			slot_wanted = int(arg.get_slice("=", 1))
		elif arg.begins_with("--lan-pick="):
			lan_pick = arg.get_slice("=", 1)
		elif arg.begins_with("--lan-players="):
			lan_players = int(arg.get_slice("=", 1))
		elif arg.begins_with("--lan-until="):
			lan_until = float(arg.get_slice("=", 1))
		elif arg == "--e2e-verbose":
			_verbose = true
		elif arg == "--e2e-short":
			short = true
	if out_dir.is_empty():
		out_dir = OS.get_user_data_dir().path_join("e2e")
	DirAccess.make_dir_recursive_absolute(out_dir)
	_hz = float(Engine.physics_ticks_per_second)
	physics_frame.connect(_on_physics)
	_run.call_deferred()


func _on_physics() -> void:
	if phase == "lan":
		# Headless clients skip the join screens (LivingWorld.auto_join); this run wants them.
		for n: Node in get_nodes_in_group(&"map_session"):
			var lw: Variant = n.get_node_or_null(^"Gameplay").get(&"living") if n.get_node_or_null(^"Gameplay") != null else null
			if lw != null and lw.auto_join and not OS.get_cmdline_user_args().has("--no-join-ui"):
				lw.auto_join = false
	_frame += 1
	_t = _frame / _hz


# ------------------------------------------------------------------ report ---

func _log(text: String) -> void:
	print("e2e %7.2f  %s" % [_t, text])


func _step(step_name: String, ok: bool, note: String = "", staged: bool = false) -> void:
	_steps.append({"name": step_name, "ok": ok, "note": note, "staged": staged, "t": snappedf(_t, 0.01)})
	print("e2e %7.2f  STEP %-28s %s%s  %s" % [_t, step_name, "ok  " if ok else "FAIL", " (staged)" if staged else "", note])
	_write_report(false)


func _note(text: String) -> void:
	_notes.append(text)
	print("e2e %7.2f  NOTE %s" % [_t, text])


func _write_report(done: bool) -> void:
	var failed := 0
	for s: Dictionary in _steps:
		if not bool(s.ok):
			failed += 1
	var f := FileAccess.open(out_dir.path_join("report_%s.json" % phase), FileAccess.WRITE)
	if f != null:
		f.store_string(JSON.stringify({"map": map_id, "device": device, "handling": handling, "phase": phase, "done": done,
				"failed": failed, "steps": _steps, "notes": _notes, "metrics": _metrics}, "  "))
		f.close()


func _finish_report() -> void:
	_metrics["resets"] = _resets
	_metrics["spawn_resets"] = _spawn_resets
	_metrics["crashes"] = _crashes
	_metrics["distance_m"] = snappedf(_dist, 1.0)
	_metrics["max_speed_kmh"] = snappedf(_max_speed * 3.6, 0.1)
	_metrics["npc_hits"] = _hits
	_metrics["seen"] = _seen
	_metrics["orphans"] = int(Performance.get_monitor(Performance.OBJECT_ORPHAN_NODE_COUNT))
	_metrics["nodes"] = int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT))
	_metrics["static_mem_mib"] = snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1)
	_write_report(true)
	var failed := 0
	var staged := 0
	for s: Dictionary in _steps:
		failed += 0 if bool(s.ok) else 1
		staged += 1 if bool(s.staged) else 0
	print("E2E PLAY %s: %s (%d steps, %d failed, %d staged) map=%s device=%s handling=%s" % [phase.to_upper(),
			"PASS" if failed == 0 else "FAIL", _steps.size(), failed, staged, map_id, device, handling])


func _want(step_name: String) -> bool:
	return only_steps.is_empty() or only_steps.has(step_name)


# ------------------------------------------------------------------- waits ---

func _frames(count: int) -> void:
	for i: int in count:
		await process_frame


func _seconds(s: float) -> void:
	var until := _t + s
	while _t < until:
		await physics_frame


func _wait_for(cond: Callable, seconds: float) -> bool:
	# Game time, with a wall-clock cap on top (a paused or loading tree still draws frames).
	var until := _t + seconds
	var wall := Time.get_ticks_msec() + int(seconds * 4000.0) + 20000
	while _t < until and Time.get_ticks_msec() < wall:
		if cond.call():
			return true
		await process_frame
	return bool(cond.call())


func _shot(shot_name: String) -> void:
	if DisplayServer.get_name() == "headless":
		return
	await process_frame
	await RenderingServer.frame_post_draw
	var image := root.get_texture().get_image()
	if image == null:
		return
	var path := out_dir.path_join("%s_%02d_%s.png" % [phase, _shot_n, shot_name])
	_shot_n += 1
	image.save_png(path)
	print("e2e %7.2f  shot %s" % [_t, path.get_file()])

var _shot_n := 0
var _verbose := false


# ------------------------------------------------------------------- input ---

func _key(code: Key, down: bool) -> void:
	if bool(_down.get(code, false)) == down:
		return
	_down[code] = down
	var e := InputEventKey.new()
	e.keycode = code
	e.physical_keycode = code
	e.pressed = down
	if code == KEY_SHIFT:
		e.shift_pressed = down
	elif code == KEY_CTRL:
		e.ctrl_pressed = down
	elif code == KEY_ALT:
		e.alt_pressed = down
	Input.parse_input_event(e)


func _button(index: int, down: bool) -> void:
	var k := "b%d" % index
	if bool(_down.get(k, false)) == down:
		return
	_down[k] = down
	var e := InputEventJoypadButton.new()
	e.device = PAD
	e.button_index = index as JoyButton
	e.pressed = down
	e.pressure = 1.0 if down else 0.0
	Input.parse_input_event(e)


func _axis(axis: int, value: float) -> void:
	value = snappedf(clampf(value, -1.0, 1.0), 0.02)
	if is_equal_approx(float(_axes.get(axis, 0.0)), value):
		return
	_axes[axis] = value
	var e := InputEventJoypadMotion.new()
	e.device = PAD
	e.axis = axis as JoyAxis
	e.axis_value = value
	Input.parse_input_event(e)


func _tap_key(code: Key, hold_frames := 3) -> void:
	_key(code, true)
	await _frames(hold_frames)
	_key(code, false)
	await _frames(3)


func _tap_button(index: int, hold_frames := 3) -> void:
	_button(index, true)
	await _frames(hold_frames)
	_button(index, false)
	await _frames(3)


## A press of a named control with the device in use: [key, pad button] (-1 = no pad binding).
const CONTROLS := {
	"up": [KEY_UP, JOY_BUTTON_DPAD_UP], "down": [KEY_DOWN, JOY_BUTTON_DPAD_DOWN],
	"left": [KEY_LEFT, JOY_BUTTON_DPAD_LEFT], "right": [KEY_RIGHT, JOY_BUTTON_DPAD_RIGHT],
	"accept": [KEY_ENTER, JOY_BUTTON_A], "back": [KEY_ESCAPE, JOY_BUTTON_B], "pause": [KEY_ESCAPE, JOY_BUTTON_START],
	"tab_next": [KEY_E, JOY_BUTTON_RIGHT_SHOULDER], "tab_prev": [KEY_Q, JOY_BUTTON_LEFT_SHOULDER],
	"reset": [KEY_R, JOY_BUTTON_BACK], "garage": [KEY_G, JOY_BUTTON_MISC1], "next_bike": [KEY_N, JOY_BUTTON_LEFT_STICK],
	"builder": [KEY_B, JOY_BUTTON_X], "builder_done": [KEY_B, JOY_BUTTON_B], "camera": [KEY_C, JOY_BUTTON_Y], "map": [KEY_M, -1],
}

func _press(what: String) -> void:
	var pair: Array = CONTROLS[what]
	if device == "pad" and int(pair[1]) >= 0:
		await _tap_button(int(pair[1]))
	else:
		await _tap_key(pair[0] as Key)
	await _frames(2)


func _release_all() -> void:
	for k: Variant in _down.keys():
		if bool(_down[k]):
			if k is String:
				_button(int(str(k).substr(1)), false)
			else:
				_key(k as Key, false)
	for a: Variant in _axes.keys():
		_axis(int(a), 0.0)
	for k: String in _c:
		_c[k] = false if _c[k] is bool else 0.0


func _pwm(value: float, offset := 0.0) -> bool:
	if value >= 0.97:
		return true
	if value <= 0.03:
		return false
	return fposmod(_t + offset, PWM_PERIOD) < PWM_PERIOD * value


## Turns the wanted controls into held keys (pulse width for the "analog" ones) or pad axes.
func _apply_controls() -> void:
	var steer := clampf(float(_c.steer), -1.0, 1.0)
	var body := clampf(float(_c.body), -1.0, 1.0)
	if device == "pad":
		_axis(JOY_AXIS_LEFT_X, steer)
		_axis(JOY_AXIS_TRIGGER_RIGHT, float(_c.throttle))
		_axis(JOY_AXIS_TRIGGER_LEFT, float(_c.front))
		_axis(JOY_AXIS_RIGHT_Y, -body)                 # stick back (+Y) = weight back
		_button(JOY_BUTTON_LEFT_SHOULDER, float(_c.rear) > 0.5)
		_button(JOY_BUTTON_A, bool(_c.crouch))
		_button(JOY_BUTTON_RIGHT_SHOULDER, bool(_c.mod))
	else:
		_key(KEY_A, steer < 0.0 and _pwm(-steer))
		_key(KEY_D, steer > 0.0 and _pwm(steer))
		_key(KEY_W, _pwm(float(_c.throttle), 0.05))
		_key(KEY_S, _pwm(float(_c.front), 0.02))
		_key(KEY_SPACE, _pwm(float(_c.rear), 0.03))
		_key(KEY_SHIFT, body < -0.5)
		_key(KEY_CTRL, body > 0.5)
		_key(KEY_ALT, bool(_c.crouch))
		_key(KEY_F, bool(_c.mod))


func _trick(index: int, down: bool) -> void:
	# Air tricks / wheelie stances 1..4 (the stunt modifier must be held).
	if device == "pad":
		_button([JOY_BUTTON_A, JOY_BUTTON_X, JOY_BUTTON_Y, JOY_BUTTON_B][index], down)
	else:
		_key([KEY_1, KEY_2, KEY_3, KEY_4][index], down)


# ----------------------------------------------------------------- sensing ---

func _find(type_name: String) -> Node:
	for n: Node in root.find_children("*", "", true, false):
		var s: Script = n.get_script()
		while s != null:
			if s.get_global_name() == type_name:
				return n
			s = s.get_base_script()
	return null


func _focus_text() -> String:
	var f := root.gui_get_focus_owner()
	if f is Button:
		return (f as Button).text.strip_edges()
	return "" if f == null else str(f.name)


## Moves the menu focus until the focused control's text contains `needle` (case-insensitive).
func _focus_to(needle: String, dir := "down", tries := 24) -> bool:
	for i: int in tries:
		if _focus_is(needle):
			return true
		if _verbose:
			var f := root.gui_get_focus_owner()
			_log("focus_to '%s': on '%s' (%s), pressing %s" % [needle, _focus_text(), f.get_path() if f != null else "none", dir])
		await _press(dir)
	return _focus_is(needle)


## "^text" = the focused row starts with it, else contains it (case-insensitive).
func _focus_is(needle: String) -> bool:
	var text := _focus_text().to_lower()
	if needle.begins_with("^"):
		return text.begins_with(needle.substr(1).to_lower())
	return text.contains(needle.to_lower())


func _refresh() -> bool:
	if _session == null or not is_instance_valid(_session):
		_session = null
		for n: Node in get_nodes_in_group(&"map_session"):
			if n is MapSession and (n as MapSession).bike != null:
				_session = n as MapSession
		if _session == null:
			return false
		_bike = _session.bike
		_gameplay = _session.get_node_or_null(^"Gameplay") as MapGameplay
		_living = _gameplay.living if _gameplay != null else null
		_graph = _living.data.graph if _living != null and _living.data != null else null
		_edge = -1
		_route = PackedInt32Array()
		_hook()
	if _bike == null or not is_instance_valid(_bike):
		return false
	_tel = _bike.get_telemetry()
	return true


func _hook() -> void:
	_bike.crashed.connect(func(reason: int) -> void:
		_crashes += 1
		_log("bike crashed (reason %d) at %s, %.0f km/h" % [reason, _bike.global_position.snappedf(0.1), float(_tel.get("speed", 0.0)) * 3.6]))
	if _gameplay != null and _gameplay.scorer != null:
		var sc := _gameplay.scorer
		sc.stunt_scored.connect(func(id: StringName, points: int, _d: Dictionary) -> void:
			_scored.append([String(id), points, _t]))
		sc.combo_banked.connect(func(cash: int, score: int, mult: float) -> void:
			_banked.append([cash, score, mult, _t])
			_log("combo banked: $%d, score %d, x%.2f" % [cash, score, mult]))
		sc.combo_lost.connect(func(score: int, reason: StringName) -> void:
			_lost.append([score, String(reason), _t]))
		sc.grind_scored.connect(func(spot: StringName, dist: float, xp: int) -> void:
			_grinds.append([String(spot), dist, xp, _t])
			_log("grind scored: %s %.1f m, %d xp" % [spot, dist, xp]))
	if _living != null:
		_living.pursuit.escaped.connect(func(cash: int, mult: float) -> void:
			_escaped.append([cash, mult, _t])
			_log("ESCAPED: $%d x%.2f" % [cash, mult]))
		_living.pursuit.busted.connect(func(fine: int) -> void:
			_busted.append([fine, _t])
			_log("BUSTED: fine $%d" % fine))
		_living.presenter.npc_hit.connect(func(_type: int, _closing: float, _id: int) -> void: _hits += 1)
	if _session.has_signal(&"venue_entered"):
		_session.connect(&"venue_entered", func(id: StringName) -> void:
			_venues.append(String(id))
			_log("venue entered: %s at %s" % [id, _bike.global_position.snappedf(1.0)]))
	_last_pos = _bike.global_position


func _speed() -> float:
	return float(_tel.get("speed", 0.0))


func _fwd() -> Vector3:
	var f := -_bike.global_transform.basis.z
	f.y = 0.0
	return f.normalized() if f.length_squared() > 0.0001 else Vector3.FORWARD


func _heat() -> int:
	if _living == null:
		return 0
	return int(_living.pursuit.get_pursuit_view().get(&"heat", 0))


func _wallet() -> Node:
	return root.get_node(^"/root/Wallet")


func _save() -> Node:
	return root.get_node(^"/root/SaveGame")


func _xp() -> int:
	return int(RiderProgression.instance().get(&"xp_total")) if RiderProgression.instance() != null else 0


func _front_up() -> bool:
	return not bool(_tel.get("front_grounded", true)) and bool(_tel.get("rear_grounded", true))


func _is_down() -> bool:
	return bool(_tel.get("crashed", false)) or absf(float(_tel.get("lean_angle", 0.0))) > 1.2


func _count_npcs() -> void:
	if _living == null or _living.presenter == null:
		return
	var here := _bike.global_position
	var v := 0
	var p := 0
	var pol := 0
	var npcs: Dictionary = _living.presenter.view.npcs
	for id: int in npcs:
		var proxy: NpcProxy = npcs[id]
		if proxy.mode == NetInterpBuffer.Mode.EMPTY or proxy.position.distance_to(here) > 90.0:
			continue
		if proxy.npc_type == P.NPC_PEDESTRIAN:
			p += 1
		elif proxy.npc_type >= P.NPC_POLICE_CAR:
			pol += 1
		else:
			v += 1
	_seen.vehicles = maxi(int(_seen.vehicles), v)
	_seen.peds = maxi(int(_seen.peds), p)
	_seen.police = maxi(int(_seen.police), pol)


# ------------------------------------------------------------------ riding ---

## One physics step of riding: `ctl` fills _c, this presses the keys. False = the session is gone.
func _tick() -> bool:
	_apply_controls()
	await physics_frame
	if not _refresh():
		return false
	var pos := _bike.global_position
	var step := pos.distance_to(_last_pos)
	if step < 3.0:
		_dist += step
	_last_pos = pos
	_max_speed = maxf(_max_speed, _speed())
	if (_frame % 60) == 0:
		_count_npcs()
	_dt = 1.0 / _hz
	return true

var _dt := 1.0 / 120.0


func _ride(seconds: float, ctl: Callable, until: Callable = Callable()) -> bool:
	var end := _t + seconds
	while _t < end:
		if not await _tick():
			return false
		ctl.call(_dt)
		if until.is_valid() and until.call():
			return true
	return not until.is_valid()


func _idle(_dt: float) -> void:
	_c.steer = 0.0
	_c.throttle = 0.0
	_c.front = 0.0
	_c.rear = 0.0
	_c.body = 0.0


func _brake(_dt: float) -> void:
	_c.steer = 0.0
	_c.throttle = 0.0
	_c.front = 0.6
	_c.rear = 1.0
	_c.body = 0.0


func _is_connector(e: int) -> bool:
	return _graph.edge_turn(e) != RoadGraph.TURN_NONE


func _s_on(e: int, pos: Vector3) -> float:
	_graph.project_on_edge(e, pos)
	return _graph.near_s


func _lane_near(pos: Vector3, facing: Vector3, max_d := 40.0) -> int:
	# Nearest car lane; one that runs the way we face is preferred.
	var best := -1
	var best_cost := 1e9
	for radius: float in [12.0, max_d]:
		if not _graph.nearest_edge_fast(pos, RoadGraph.MASK_ROAD, radius, true):
			continue
		# nearest_edge_fast gives one candidate; look at its opposite lane too.
		for e: int in [_graph.near_edge, _graph.edge_opposite(_graph.near_edge)]:
			if e < 0 or _graph.edge_kind(e) != RoadGraph.KIND_ROAD:
				continue
			var s := _s_on(e, pos)
			var p := _graph.sample(e, s)
			var d := Vector2(p.x - pos.x, p.z - pos.z).length()
			var cost := d + (0.0 if _graph.sample_dir(e, s).dot(facing) > 0.2 else 25.0) + (6.0 if _is_connector(e) else 0.0)
			if cost < best_cost:
				best_cost = cost
				best = e
		if best >= 0:
			break
	return best


func _next_edge(e: int) -> int:
	if not _route.is_empty():
		var i := _route.find(e, maxi(0, _route_i - 1))
		if i >= 0 and i + 1 < _route.size():
			return _route[i + 1]
	var outs := _graph.out_edges(_graph.edge_to(e))
	var dir := _graph.sample_dir(e, _graph.edge_length(e))
	var best := -1
	var best_dot := -2.0
	for o: int in outs:
		if _graph.edge_kind(o) != RoadGraph.KIND_ROAD:
			continue
		var d := _graph.sample_dir(o, _graph.edge_length(o)).dot(dir)
		if (_junctions % 4) == 3 and outs.size() > 1:
			d = -absf(d)
		if d > best_dot:
			best_dot = d
			best = o
	return best


func _obstacle_ahead(pos: Vector3, fwd: Vector3) -> float:
	var best := 99.0
	if _living == null or _living.presenter == null:
		return best
	var npcs: Dictionary = _living.presenter.view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or p.npc_type == P.NPC_POLICE_HELI:
			continue
		var rel := p.position - pos
		var along := rel.dot(fwd)
		if along < 0.5 or along > 18.0:
			continue
		var side := absf(rel.x * fwd.z - rel.z * fwd.x)
		if side < (1.0 if p.npc_type == P.NPC_PEDESTRIAN else 1.9):
			best = minf(best, along - (0.4 if p.npc_type == P.NPC_PEDESTRIAN else 2.6))
	return best


## Steering + speed towards a point: fills _c.
func _aim_at(aim: Vector3, want_speed: float, gain := 1.6) -> float:
	var pos := _bike.global_position
	var fwd := _fwd()
	var to := aim - pos
	to.y = 0.0
	var d := to.normalized()
	var right := Vector3(-d.z, 0.0, d.x)
	var err := atan2(fwd.dot(right), fwd.dot(d))
	_c.steer = clampf(-err * gain, -1.0, 1.0)
	var speed := float(_tel.get("forward_speed", _speed()))
	var want := want_speed * clampf(1.0 - absf(err) * 1.1, 0.4, 1.0)
	_c.throttle = clampf((want - speed) * 0.45 + 0.1, 0.0, 1.0) if want > 0.3 else 0.0
	var over := speed - want
	_c.front = clampf((over - 1.0) * 0.25, 0.0, 0.5)
	_c.rear = 1.0 if over > 1.5 else 0.0
	_c.body = 0.0
	return err


## Recovery the way a player does it: wait, then the reset key; back to spawn when that keeps failing.
func _recover(dt: float) -> bool:
	if _is_down():
		_down_t += dt
		_idle(dt)
		if _down_t > 2.0:
			_down_t = -1.5
			_resets += 1
			_edge = -1
			_log("down for 2 s at %s: reset key" % _bike.global_position.snappedf(0.1))
			_press("reset")
		return true
	_down_t = minf(_down_t + dt, 0.0) if _down_t < 0.0 else 0.0
	return false


func _cruise(dt: float, target_speed: float) -> void:
	if _graph == null:
		_c.steer = 0.0
		_c.throttle = 0.5 if _speed() < target_speed else 0.0
		return
	if _recover(dt):
		return
	var pos := _bike.global_position
	var speed := _speed()
	if _edge < 0:
		_edge = _lane_near(pos, _fwd())
		if _edge < 0:
			_idle(dt)
			return
	var s := _s_on(_edge, pos)
	var length := _graph.edge_length(_edge)
	if s >= length - 0.8:
		var nxt := _next_edge(_edge)
		if nxt < 0:
			_edge = -1
			return
		if _is_connector(nxt) and not _is_connector(_edge):
			_junctions += 1
		_edge = nxt
		s = _s_on(_edge, pos)
		length = _graph.edge_length(_edge)
	# far off the lane (thrown, pushed): look for the lane again
	var on := _graph.sample(_edge, s)
	if Vector2(on.x - pos.x, on.z - pos.z).length() > 14.0:
		_edge = -1
		return
	var look := clampf(speed * 0.7, 3.5, 12.0)
	var aim_e := _edge
	var aim_s := s + look
	var turn_ahead := _is_connector(_edge)
	if aim_s > length:
		var n2 := _next_edge(_edge)
		if n2 >= 0:
			aim_s = minf(aim_s - length, _graph.edge_length(n2))
			aim_e = n2
			turn_ahead = turn_ahead or _is_connector(n2)
		else:
			aim_s = length
	var want := target_speed
	if turn_ahead or length - s < speed * 1.5:
		var n3 := _next_edge(_edge)
		if turn_ahead or (n3 >= 0 and _graph.edge_turn(n3) != RoadGraph.TURN_NONE and _graph.edge_turn(n3) != RoadGraph.TURN_STRAIGHT):
			want = minf(want, 6.0)
	var gap := _obstacle_ahead(pos, _fwd())
	if gap < 16.0:
		want = minf(want, maxf(0.0, (gap - 4.0) * 0.8))
	_aim_at(_graph.sample(aim_e, aim_s), want)
	if speed < 0.6:
		_stuck_t += dt
		if _stuck_t > (30.0 if gap < 16.0 else 7.0):
			_stuck_t = 0.0
			_resets += 1
			_edge = -1
			if (_resets % 3) == 0 and device != "pad":
				_spawn_resets += 1
				_log("stuck again at %s: back to spawn" % pos.snappedf(0.1))
				_tap_key(KEY_BACKSPACE)
			else:
				_log("stuck at %s: reset key" % pos.snappedf(0.1))
				_press("reset")
	else:
		_stuck_t = 0.0


## STAGED placement: on the ground at `ground`, facing `dir`.
func _stage(ground: Vector3, dir: Vector3) -> void:
	_release_all()
	_apply_controls()
	ground.y = _session.ground_height(ground + Vector3.UP * 2.0, ground.y)
	dir.y = 0.0
	var xf := Transform3D(Basis.looking_at(dir.normalized(), Vector3.UP), ground)
	_session.reset_bike(_session._spawn_on_ground(xf))
	_edge = -1
	await _seconds(0.6)
	_refresh()
	_last_pos = _bike.global_position


## A straight piece of car lane with `length` metres free of walls ahead: [start, dir] or [].
func _find_straight(length: float, near: Vector3, max_dist := 400.0) -> Array:
	var best := []
	var best_d := 1e9
	var space := _session.get_world_3d().direct_space_state
	for e: int in _graph.edge_count():
		if _graph.edge_kind(e) != RoadGraph.KIND_ROAD or _is_connector(e) or _graph.edge_length(e) < 30.0:
			continue
		var a := _graph.sample(e, 2.0)
		var d := a.distance_to(near)
		if d > max_dist or d >= best_d:
			continue
		var dir := _graph.sample_dir(e, 2.0)
		var from := a + Vector3.UP * 0.9
		var q := PhysicsRayQueryParameters3D.create(from, from + dir * length, MapSession.LAYER_WORLD)
		if not space.intersect_ray(q).is_empty():
			continue
		if absf(_session.ground_height(a + dir * length, a.y) - a.y) > 1.0:
			continue
		best = [a, dir]
		best_d = d
	return best


# ------------------------------------------------------------------- menus ---

func _menu() -> MainMenu:
	return current_scene as MainMenu if current_scene is MainMenu else null


func _boot() -> bool:
	var scene := str(ProjectSettings.get_setting("application/run/main_scene"))
	change_scene_to_file(scene)
	var ok := await _wait_for(func() -> bool: return _menu() != null and _menu().home != null and _menu().home.is_open(), 30.0)
	await _frames(20)
	return ok


func _do_first_run() -> void:
	var menu := _menu()
	var fr := menu.first_run
	var open := await _wait_for(func() -> bool: return fr.is_open(), 3.0)
	_step("first_run_shown", open, "the first-run flow opens on a new save folder")
	if not open:
		return
	await _shot("first_run_handling")
	# Esc / B must not skip the choice.
	await _press("back")
	_step("first_run_no_skip", fr.is_open() and fr.page == 0, "back does not skip the handling choice")
	var want := "arcade" if handling == "arcade" else "realistic"
	var found := await _focus_to(want, "down", 4)
	await _press("accept")
	await _frames(6)
	var gs := root.get_node(^"/root/GameSettings")
	var mode_ok: bool = int(gs.call(&"handling")) == (HandlingMode.ARCADE if handling == "arcade" else HandlingMode.REALISTIC)
	_step("first_run_handling", found and fr.page == 1 and mode_ok, "chose %s (page %d)" % [want, fr.page])
	await _shot("first_run_primer")
	# The primer offers the tutorial first; this session goes to the menu (the tutorial has its own step).
	var primer_rows := _focus_text()
	if not _focus_is("^skip") and not _focus_is("^start"):
		await _focus_to("^skip", "down", 4)
	await _press("accept")
	await _frames(10)
	if _menu() == null:
		_step("first_run_done", false, "leaving the primer with '%s' focused left the main menu (first focus was '%s')" % [_focus_text(), primer_rows])
		return
	_step("first_run_done", not fr.is_open() and bool(gs.call(&"get_value", "first_run_done")) and menu.home.is_open() and not menu.home.covered, "primer closed with '%s' (first focus '%s'), home is back" % ["Skip", primer_rows.left(24)])


func _pick_slot(n: int) -> void:
	var menu := _menu()
	var ok := await _focus_to("save slot", "down", 10)
	await _press("accept")
	await _frames(8)
	var sp := menu.slot_picker
	if not (ok and sp.is_open()):
		_step("slot_picker_open", false, "focus '%s'" % _focus_text())
		return
	for i: int in 4:
		if sp.focused_slot() == n:
			break
		await _press("right" if sp.focused_slot() < n else "left")
	await _shot("slot_picker")
	var focused := sp.focused_slot()
	await _press("accept")
	await _frames(10)
	var active := int(_save().get(&"slot"))
	_step("slot_selected", focused == n and active == n and not sp.is_open() and menu.home.is_open(), "focused %d, active slot %d" % [focused, active])


func _start_map(id: String) -> bool:
	var menu := _menu()
	var ok := await _focus_to("^play", "up", 10)
	await _shot("main_menu")
	await _press("accept")
	await _frames(8)
	var ms := menu.map_select
	if not (ok and ms.is_open()):
		_step("map_select_open", false, "focus '%s'" % _focus_text())
		return false
	for i: int in 12:
		if ms.focused_id() == id:
			break
		await _press("down")
	await _shot("map_select")
	if ms.focused_id() != id:
		_step("map_select_row", false, "could not reach the %s row (on '%s')" % [id, ms.focused_id()])
		return false
	var wall0 := Time.get_ticks_msec()
	await _press("accept")
	return await _wait_ride(id, wall0, "map_loaded")


func _wait_ride(id: String, wall0: int, step_name: String) -> bool:
	await _frames(4)
	var saw_loading := _find("LoadingScreen") != null
	_session = null
	var up := await _wait_for(func() -> bool:
		return _refresh() and root.get_node_or_null(^"LoadingScreen") == null and _find("LoadingScreen") == null, 150.0)
	var secs := (Time.get_ticks_msec() - wall0) / 1000.0
	_metrics["load_s_" + step_name] = snappedf(secs, 0.1)
	var is_map := up and _session.map_def != null and String(_session.map_def.id) == id
	if up and not is_map and phase == "lan" and _session.map_def != null:
		# --join= connected during the load and the server is on another map: the client is taken there.
		_log("started on %s, the server moved this client to %s" % [id, _session.map_def.id])
		is_map = true
	_step(step_name, is_map, "%s up in %.1f s (loading screen %s)%s" % [id, secs, "seen" if saw_loading else "NOT seen",
			"" if not up or _session.asset_note.is_empty() else ", note: " + _session.asset_note])
	if not up:
		return false
	await _seconds(1.5)
	_refresh()
	return is_map


# -------------------------------------------------------------- ride steps ---

func _step_start_checks() -> void:
	await _shot("ride_start")
	var mouse := MouseCapture.instance()
	var hud_ok := _session.hud != null and _session.hud.visible
	var gp := _gameplay != null and _gameplay.scorer != null and _gameplay.garage != null and _gameplay.ride_controls != null
	_step("ride_stack", hud_ok and gp and not paused, "hud %s, gameplay %s, living world %s, paused %s" % [hud_ok, gp, _living != null, paused])
	if mouse != null and DisplayServer.get_name() != "headless":
		_metrics["mouse_mode_ride"] = int(Input.mouse_mode)
	var mode: int = _gameplay.handling.mode if _gameplay != null and _gameplay.handling != null else -1
	var want_mode := HandlingMode.ARCADE if handling == "arcade" else HandlingMode.REALISTIC
	_step("ride_handling_mode", mode == want_mode, "handling in the ride: %s (chosen on the first-run screen: %s)" % [HandlingMode.title(mode) if mode >= 0 else "?", handling])
	if mode != want_mode and mode >= 0:
		# Put it right the way a player would, so the rest of the session runs in the wanted mode.
		if device == "pad":
			await _press("pause")
			await _seconds(0.4)
			if await _focus_to("handling", "down", 10):
				await _press("accept")
			await _seconds(0.3)
			await _press("back")
		else:
			await _tap_key(KEY_H)
		await _seconds(0.5)
		_step("handling_toggle_in_ride", _gameplay.handling.mode == want_mode and not paused, "switched with %s: now %s" % ["the pause menu's Handling row" if device == "pad" else "the H key", HandlingMode.title(_gameplay.handling.mode)])
	_metrics["bike"] = String(_gameplay.garage.get_active_bike_id()) if _gameplay != null else ""
	_metrics["telemetry_keys"] = _tel.keys()


func _step_cruise(seconds: float, speed: float) -> void:
	var d0 := _dist
	var r0 := _resets
	var c0 := _crashes
	var shot_at := _t + seconds * 0.5
	var shot_done := false
	var end := _t + seconds
	while _t < end:
		if not await _tick():
			break
		_cruise(_dt, speed)
		if not shot_done and _t > shot_at:
			shot_done = true
			await _shot("cruise")
	var moved := _dist - d0
	var note := "%.0f m in %.0f s, %d resets, %d crashes, up to %d vehicles / %d pedestrians / %d police within 90 m" % [moved, seconds,
			_resets - r0, _crashes - c0, int(_seen.vehicles), int(_seen.peds), int(_seen.police)]
	_step("cruise", moved > seconds * speed * 0.35, note)
	if _living != null:
		_step("traffic_and_pedestrians", int(_seen.vehicles) >= 1 and int(_seen.peds) >= 1, "%d vehicles, %d pedestrians seen near the bike" % [int(_seen.vehicles), int(_seen.peds)])
	if _resets - r0 > 2:
		_note("cruise needed %d resets in %.0f s with %s (%s)" % [_resets - r0, seconds, device, handling])


func _on_straight(length: float, step_name: String) -> bool:
	if _graph == null:
		return true
	var st := _find_straight(length, _bike.global_position)
	if st.is_empty():
		_note("%s: no %d m straight found near the bike" % [step_name, int(length)])
		return false
	await _stage(st[0], st[1])
	return true


func _step_wheelie() -> void:
	var staged := false
	var scored0 := _scored.size()
	var cash0 := int(_wallet().cash)
	var tries: Array = []
	var best_up := 0.0
	var best_pitch := 0.0
	var loops := 0
	var shot := false
	var target := 30.0 if device != "pad" else 38.0
	# Pull at walking pace, then at two higher speeds: what a player would try.
	for pull_speed: float in [1.2, 3.5, 6.0]:
		staged = await _on_straight(110.0, "wheelie") or staged
		var dir := _fwd()
		var line := _bike.global_position
		var t0 := _t
		var up_time := 0.0
		var max_pitch := 0.0
		var looped := false
		var prev_pitch := 0.0
		var pulling := false
		var pull_t := 0.0
		while _t - t0 < 13.0:
			if not await _tick():
				return
			var pitch := rad_to_deg(float(_tel.get("pitch_angle", 0.0)))
			_aim_at(line + dir * ((_bike.global_position - line).dot(dir) + 14.0), 99.0, 1.0)
			_c.front = 0.0
			_c.rear = 0.0
			if not pulling and (_speed() > pull_speed or _t - t0 > 5.0):
				pulling = true
				pull_t = _t
			if not pulling:
				_c.throttle = 0.7
				_c.body = 0.0
			else:
				# pull, then balance on the throttle / rear brake / body like a rider does
				var rate := (pitch - prev_pitch) / _dt
				var u := 0.15 + 2.5 * deg_to_rad(target - pitch) - 0.9 * deg_to_rad(rate)
				_c.body = -1.0 if pitch < 14.0 else (0.0 if pitch < target + 6.0 else 1.0)
				_c.throttle = clampf(u, 0.0, 1.0)
				_c.rear = 1.0 if u < -0.2 or pitch > target + 12.0 else 0.0
			prev_pitch = pitch
			if _front_up() and _speed() > 1.0:
				up_time += _dt
				max_pitch = maxf(max_pitch, pitch)
			if _verbose and (_frame % 6) == 0 and pulling and _t - pull_t < 2.5:
				_log("wheelie t %.2f pitch %5.1f speed %4.1f thr %.2f rear %.0f body %.0f front_up %s" % [_t - pull_t, pitch, _speed(), float(_c.throttle), float(_c.rear), float(_c.body), _front_up()])
			if not shot and up_time > 0.5:
				shot = true
				await _shot("wheelie")
			if bool(_tel.get("crashed", false)):
				looped = true
				loops += 1
				break
			if up_time > 3.0 or (pulling and _t - pull_t > 5.0):
				break
		tries.append("pull at %.0f km/h: front wheel up %.1f s, max pitch %.0f deg%s" % [pull_speed * 3.6, up_time, max_pitch, ", looped out (crash)" if looped else ""])
		best_up = maxf(best_up, up_time)
		best_pitch = maxf(best_pitch, max_pitch)
		await _ride(1.5, _idle)
		if looped or _is_down():
			await _get_up("wheelie")
		if up_time > 2.0 and not looped:
			break
	await _ride(3.0, _idle)
	var ids := PackedStringArray()
	for i: int in range(scored0, _scored.size()):
		if not ids.has(str(_scored[i][0])):
			ids.append(str(_scored[i][0]))
	_metrics["wheelie_pitch_deg"] = snappedf(best_pitch, 0.1)
	_metrics["wheelie_seconds"] = snappedf(best_up, 0.01)
	_metrics["wheelie_tries"] = tries
	_metrics["wheelie_loop_outs"] = loops
	_step("wheelie", best_up > 1.0 and best_pitch > 12.0, "best: front wheel up %.1f s, max pitch %.0f deg on %s (%s); stunts scored: %s; tries: %s" % [best_up, best_pitch,
			_metrics.get("bike", ""), handling, ids, tries], staged)
	_metrics["cash_after_wheelie"] = int(_wallet().cash) - cash0


func _get_up(why: String) -> bool:
	# Crashed: wait like a player, press reset, expect to be riding again.
	await _ride(2.2, _idle)
	await _press("reset")
	await _ride(1.0, _idle)
	var ok := not _is_down()
	if not ok:
		_note("after %s the reset key did not stand the bike up (crashed %s, lean %.2f)" % [why, _tel.get("crashed"), float(_tel.get("lean_angle", 0.0))])
	return ok


func _step_hop_trick() -> void:
	var staged := await _on_straight(140.0, "hop")
	var dir := _fwd()
	var line := _bike.global_position
	var scored0 := _scored.size()
	var tries: Array = []
	var best_air := 0.0
	var best_h := 0.0
	var tricked := false
	# The hop is preload-and-release: try it the ways a player would (short, long, with a pull back).
	for variant: Array in [[0.35, false], [0.7, false], [0.7, true], [1.2, true]]:
		var hold: float = variant[0]
		var pull: bool = variant[1]
		var t0 := _t
		var air := 0.0
		var off := 0.0
		var max_h := 0.0
		var y0 := 0.0
		var state := 0
		while _t - t0 < 9.0:
			if not await _tick():
				return
			_aim_at(line + dir * ((_bike.global_position - line).dot(dir) + 14.0), 8.5, 1.0)
			var airborne := bool(_tel.get("airborne", false))
			var wheels_off: bool = not bool(_tel.get("front_grounded", true)) and not bool(_tel.get("rear_grounded", true))
			match state:
				0:
					if _speed() > 6.0 or _t - t0 > 4.0:
						state = 1
						_mark = _t
						y0 = _bike.global_position.y
				1:
					_c.crouch = true            # preload
					if _t - _mark > hold:
						state = 2
						_mark = _t
				2:
					_c.crouch = false           # release = hop
					_c.body = -1.0 if pull else 0.0
					if airborne or wheels_off:
						_c.mod = true
						_trick(0, true)
						tricked = true
						if not _shot_hop:
							_shot_hop = true
							await _shot("hop_air")
					else:
						_c.mod = false
						_trick(0, false)
					max_h = maxf(max_h, _bike.global_position.y - y0)
					if _t - _mark > 1.3:
						break
			if airborne:
				air += _dt
			if wheels_off:
				off += _dt
		_trick(0, false)
		_c.mod = false
		_c.crouch = false
		tries.append("hold %.2f s%s: airborne %.2f s, both wheels off %.2f s, body +%.2f m at %.0f km/h" % [hold, " + pull" if pull else "", air, off, max_h, _speed() * 3.6])
		best_air = maxf(best_air, maxf(air, off))
		best_h = maxf(best_h, max_h)
		if _is_down():
			await _get_up("hop")
			await _on_straight(140.0, "hop")
			dir = _fwd()
			line = _bike.global_position
	await _ride(2.0, _idle)
	var ids := PackedStringArray()
	for i: int in range(scored0, _scored.size()):
		ids.append(str(_scored[i][0]))
	_metrics["hop_air_s"] = snappedf(best_air, 0.01)
	_metrics["hop_height_m"] = snappedf(best_h, 0.01)
	_metrics["hop_tries"] = tries
	_step("bunny_hop", best_air > 0.08, "best air %.2f s, +%.2f m on %s; trick key pressed in the air: %s; stunts scored: %s; tries: %s" % [best_air, best_h, _metrics.get("bike", ""), tricked, ids, tries], staged)
	if _is_down():
		await _get_up("hop")

var _mark := 0.0
var _shot_hop := false


## Places a kicker with the Spot Builder (real inputs), rides it and throws an air trick.
func _step_builder_jump() -> void:
	var staged := await _on_straight(120.0, "builder")
	if _gameplay == null or _gameplay.ride_controls == null:
		_step("builder_open", false, "no RideControls")
		return
	var rc := _gameplay.ride_controls
	var builder := rc.builder
	var before := builder.get_child_count()
	var pieces0 := _builder_pieces(builder)
	await _press("builder")
	await _seconds(0.6)
	var open := rc.mode == RideControls.BUILDER
	await _shot("builder_open")
	if not open:
		_step("builder_open", false, "the builder key did not open the Spot Builder (mode %d)" % rc.mode, staged)
		return
	# A new piece faces north: turn it to the way the bike is pointing (15 degree steps).
	var want_yaw := rad_to_deg(atan2(-_fwd().x, -_fwd().z))
	var turns := 0
	for i: int in 26:
		var diff := wrapf(want_yaw - float(builder.get(&"yaw_deg")), -180.0, 180.0)
		if absf(diff) <= 8.0:
			break
		turns += 1
		if device == "pad":
			await _tap_button(JOY_BUTTON_RIGHT_SHOULDER)
		else:
			await _tap_key(KEY_X)
	_metrics["builder_rotate_presses"] = turns
	_metrics["builder_yaw_error_deg"] = snappedf(wrapf(want_yaw - float(builder.get(&"yaw_deg")), -180.0, 180.0), 0.1)
	# Aim: the pointer (keyboard + mouse) or the screen centre (pad).
	var centre := Vector2(root.size) * Vector2(0.5, 0.62)
	if device != "pad":
		var mm := InputEventMouseMotion.new()
		mm.position = centre
		mm.global_position = centre
		Input.parse_input_event(mm)
		Input.warp_mouse(centre)
		await _frames(6)
		for down: bool in [true, false]:
			var mb := InputEventMouseButton.new()
			mb.button_index = MOUSE_BUTTON_LEFT
			mb.pressed = down
			mb.position = centre
			mb.global_position = centre
			Input.parse_input_event(mb)
			await _frames(4)
	else:
		await _tap_button(JOY_BUTTON_A)
	await _seconds(0.4)
	await _shot("builder_placed")
	var pieces1 := _builder_pieces(builder)
	await _press("builder_done")               # what the prompt row shows as "Done": B on the keyboard, B on a pad
	await _seconds(0.5)
	var closed := rc.mode == RideControls.RIDE
	if not closed:
		# The prompt row says the builder control is "Done"; when it is not, Start / Esc is.
		var left := _builder_pieces(builder)
		_note("Spot Builder (%s): the control the prompt row shows as 'Done' did not close the builder%s; Start / pause closes it" % [device,
				" - it deleted the piece under the aim instead (pieces %d -> %d)" % [pieces1, left] if left < pieces1 else ""])
		if left < pieces1:
			await _tap_button(JOY_BUTTON_A)        # place it again
			await _seconds(0.4)
		await _press("pause")
		await _seconds(0.5)
		closed = rc.mode == RideControls.RIDE
		pieces1 = _builder_pieces(builder)
	var aim: Dictionary = builder.get(&"aim")
	_step("builder_place", pieces1 > pieces0 and closed, "pieces %d -> %d (%s), %d rotate presses (yaw error %.0f deg), builder closed again: %s, last aim: hit %s valid %s '%s' (children %d)" % [pieces0, pieces1,
			builder.call(&"selected_id"), turns, float(_metrics.builder_yaw_error_deg), closed, aim.get("hit"), aim.get("valid"), aim.get("reason"), before], staged)
	if pieces1 <= pieces0:
		return
	# Where did it land? Ride at it.
	var piece := _builder_last_piece(builder)
	if piece == null:
		return
	var target := piece.global_position
	var dir := (target - _bike.global_position)
	dir.y = 0.0
	dir = dir.normalized()
	# A run-up: the starter bike needs it (STAGED, the step already is).
	await _stage(target - dir * 38.0, dir)
	var start := _bike.global_position
	var dist := (target - start).dot(dir)
	_metrics["kicker_distance_m"] = snappedf(dist, 0.1)
	var air := 0.0
	var max_h := 0.0
	var y0 := start.y
	var scored0 := _scored.size()
	var t0 := _t
	var crashed := false
	var tricked := false
	var landed_t := -1.0
	while _t - t0 < 16.0:
		if not await _tick():
			return
		var along := (_bike.global_position - start).dot(dir)
		_aim_at(start + dir * (along + 12.0), 12.0, 1.2)
		var airborne := bool(_tel.get("airborne", false))
		if airborne and along > dist - 4.0:
			air += _dt
			max_h = maxf(max_h, _bike.global_position.y - y0)
			_c.mod = true
			_trick(1, air > 0.1 and air < 0.45)     # No-Footer, let go before the landing
			tricked = tricked or air > 0.1
			_c.throttle = 0.0
		else:
			_c.mod = false
			_trick(1, false)
			if air > 0.15 and landed_t < 0.0:
				landed_t = _t
		if air > 0.15 and not _shot_jump:
			_shot_jump = true
			await _shot("kicker_air")
		if bool(_tel.get("crashed", false)):
			crashed = true
			break
		if landed_t > 0.0 and _t - landed_t > 1.5:
			break
	_trick(1, false)
	_c.mod = false
	await _ride(2.0, _brake)
	var ids := PackedStringArray()
	for i: int in range(scored0, _scored.size()):
		ids.append(str(_scored[i][0]))
	_metrics["kicker_air_s"] = snappedf(air, 0.01)
	_step("kicker_jump", air > 0.25, "kicker %.0f m ahead: air %.2f s, +%.2f m, trick in the air %s, crashed on landing: %s, stunts scored: %s" % [dist, air, max_h, tricked, crashed, ids], staged)
	if crashed or _is_down():
		await _get_up("kicker landing")

var _shot_jump := false


func _builder_pieces(builder: Node) -> int:
	return int(builder.call(&"piece_count"))


func _builder_last_piece(builder: Node) -> Node3D:
	var all: Array = builder.call(&"pieces")
	if all.is_empty():
		return null
	return (all.back() as Dictionary).get("node") as Node3D


func _step_grind() -> void:
	GrindRailIndex.sync_group(get_tree())
	var rails := GrindRailIndex.query_radius(_bike.global_position, 600.0)
	if rails.is_empty() and map_id == "tokyo":
		rails = GrindRailIndex.query_radius(Vector3(-15.0, 0.2, -175.8), 60.0)
	if rails.is_empty():
		_step("grind", false, "no grind rail within 600 m of the bike (GrindRailIndex has %d)" % GrindRailIndex.rail_count())
		return
	# The longest low, straight rail that has a clear run-up.
	var space := _session.get_world_3d().direct_space_state
	var pick: GrindRailData = null
	var pick_start := Vector3.ZERO
	var pick_dir := Vector3.ZERO
	var best := 0.0
	for r: Variant in rails:
		var d := r as GrindRailData
		if d == null or d.points.size() < 2 or d.length < 4.0:
			continue
		for flip: bool in [false, true]:
			var a := d.points[d.points.size() - 1] if flip else d.points[0]
			var b := d.points[d.points.size() - 2] if flip else d.points[1]
			var dir := (b - a)
			dir.y = 0.0
			if dir.length() < 0.2:
				continue
			dir = dir.normalized()
			var ground := _session.ground_height(a - dir * 2.0 + Vector3.UP, a.y)
			var height := a.y - ground
			if height < 0.15 or height > 0.75:
				continue
			var from := a - dir * 16.0
			from.y = ground + 0.8
			var q := PhysicsRayQueryParameters3D.create(from, a - dir * 0.5 + Vector3.UP * (0.8 - height), MapSession.LAYER_WORLD)
			if not space.intersect_ray(q).is_empty():
				continue
			if absf(_session.ground_height(a - dir * 16.0 + Vector3.UP, ground) - ground) > 0.25:
				continue
			var score := d.length - height * 4.0
			if score > best:
				best = score
				pick = d
				pick_start = a
				pick_dir = dir
	if pick == null:
		_step("grind", false, "%d rails near the bike but none with a clear 16 m run-up at hop height" % rails.size())
		return
	var ctl := get_first_node_in_group(&"grind_controller")
	var ground_y := _session.ground_height(pick_start - pick_dir * 2.0 + Vector3.UP, pick_start.y)
	var height := pick_start.y - ground_y
	var result := {}
	var attempts := 0
	var locks0 := 0
	if ctl != null:
		locks0 = int(ctl.get(&"stats").locks)
	# Hop timing is the unknown: try a few release distances like a player learning the rail.
	var side := Vector3(-pick_dir.z, 0.0, pick_dir.x)
	for plan: Array in [[3.4, 0.0], [2.6, 0.3], [2.6, -0.3], [4.2, 0.4], [2.0, -0.4], [5.0, 0.2]]:
		var hop_at: float = plan[0]
		attempts += 1
		var from := pick_start + side * float(plan[1])
		await _stage(from - pick_dir * 15.0, pick_dir)
		result = await _grind_attempt(pick, from, pick_dir, hop_at, ctl)
		result["offset"] = plan[1]
		if float(result.get("time", 0.0)) > 0.25:
			break
		if _is_down():
			await _get_up("grind attempt")
	_metrics["grind"] = result
	# The grind pays when its combo is banked: ride on until it is.
	var banked0 := _banked.size()
	var ok := float(result.get("time", 0.0)) > 0.25
	if ok:
		await _ride(6.0, func(_dt: float) -> void:
			_c.steer = 0.0
			_c.throttle = 0.25
			_c.front = 0.0
			_c.rear = 0.0, func() -> bool: return _banked.size() > banked0 or _is_down())
	_metrics["grind_combo_banked"] = _banked.size() > banked0
	_step("grind", ok, "rail %s (%s, %.1f m long, %.2f m high): %s after %d attempt(s), hop released %.1f m before the rail, line %.1f m beside it; grind events scored: %d" % [pick.rail_id, pick.kind, pick.length, height,
			("ground %.2f s / %.1f m, ended '%s'" % [float(result.get("time", 0.0)), float(result.get("distance", 0.0)), result.get("reason", "?")]) if ok else "never locked on",
			attempts, float(result.get("hop_at", 0.0)), float(result.get("offset", 0.0)), _grinds.size()], true)
	if ctl != null:
		_metrics["grind_locks"] = int(ctl.get(&"stats").locks) - locks0
	await _ride(1.5, _brake)
	if _is_down():
		await _get_up("grind")


func _grind_attempt(_rail: GrindRailData, start: Vector3, dir: Vector3, hop_at: float, ctl: Node) -> Dictionary:
	var out := {"time": 0.0, "distance": 0.0, "reason": "", "hop_at": hop_at}
	var t0 := _t
	var state := 0
	var grind_t := 0.0
	var ended := [""]
	var end_state := [{}]
	var on_end := func(state_at_end: Dictionary, reason: StringName) -> void:
		ended[0] = String(reason)
		end_state[0] = state_at_end.duplicate()
	if ctl != null and ctl.has_signal(&"grind_ended"):
		ctl.connect(&"grind_ended", on_end)
	var shot := false
	while _t - t0 < 9.0:
		if not await _tick():
			break
		var along := (_bike.global_position - start).dot(dir)           # < 0 before the rail
		_aim_at(start + dir * (along + 8.0), 6.5, 2.2)
		var grinding: bool = ctl != null and bool(ctl.call(&"is_grinding"))
		match state:
			0:
				if along > -(hop_at + 0.55 * maxf(_speed(), 3.0)):
					state = 1
					_mark = _t
			1:
				_c.crouch = true
				if along > -hop_at or _t - _mark > 0.6:
					state = 2
			2:
				_c.crouch = false
		if grinding:
			grind_t += _dt
			_c.steer = 0.0
			_c.throttle = 0.0
			_c.front = 0.0
			_c.rear = 0.0
		if grind_t > 0.2 and not shot:
			shot = true
			await _shot("grind")
		if not ended[0].is_empty() or (state == 2 and (_bike.global_position - start).dot(dir) > 14.0 and grind_t <= 0.0):
			break
	if ctl != null and ctl.has_signal(&"grind_ended") and ctl.is_connected(&"grind_ended", on_end):
		ctl.disconnect(&"grind_ended", on_end)
	_c.crouch = false
	out.time = snappedf(grind_t, 0.01)
	out.reason = ended[0]
	var st: Dictionary = end_state[0]
	if st.is_empty() and ctl != null:
		st = ctl.call(&"get_grind_state")
	out.distance = snappedf(float(st.get("distance_m", 0.0)), 0.01)
	out["entry_kmh"] = snappedf(float(st.get("entry_speed", 0.0)) * 3.6, 0.1)
	return out


func _step_crash_recover() -> void:
	var staged := await _on_straight(60.0, "crash")
	var c0 := _crashes
	var t0 := _t
	var dir := _fwd()
	var line := _bike.global_position
	var how := ""
	var braking := false
	# 1: weight forward + full front brake at speed.
	while _t - t0 < 9.0 and _crashes == c0 and not _is_down():
		if not await _tick():
			return
		_aim_at(line + dir * ((_bike.global_position - line).dot(dir) + 14.0), 99.0, 1.0)
		if _speed() > 9.0 or _t - t0 > 5.0:
			braking = true
		if braking:
			_c.throttle = 0.0
			_c.front = 1.0
			_c.rear = 0.0
			_c.body = 1.0
	var tried := PackedStringArray(["front brake + weight forward from %.0f km/h" % (_max_speed * 3.6)])
	if _crashes > c0 or _is_down():
		how = "over the bars (weight forward + front brake)"
	if how.is_empty():
		# 2: throttle pinned with the weight back until it loops out.
		await _ride(1.5, _brake)
		t0 = _t
		while _t - t0 < 7.0 and _crashes == c0 and not _is_down():
			if not await _tick():
				return
			_c.steer = 0.0
			_c.throttle = 1.0
			_c.front = 0.0
			_c.rear = 0.0
			_c.body = -1.0
		tried.append("throttle pinned + weight back for 7 s")
		if _crashes > c0 or _is_down():
			how = "looped out (throttle pinned, weight back)"
	if how.is_empty():
		# 3: full steering lock at speed.
		t0 = _t
		while _t - t0 < 9.0 and _crashes == c0 and not _is_down():
			if not await _tick():
				return
			_c.body = 0.0
			_c.throttle = 1.0
			_c.steer = 1.0 if _t - t0 > 4.0 else 0.0
		tried.append("full steering lock at %.0f km/h" % (_speed() * 3.6))
		if _crashes > c0 or _is_down():
			how = "thrown down with full steering lock"
	if how.is_empty():
		# 4: flat out into the nearest wall.
		var space := _session.get_world_3d().direct_space_state
		var wall := Vector3.ZERO
		var best := 1e9
		for a: int in 16:
			var d := Vector3(cos(a * TAU / 16.0), 0.0, sin(a * TAU / 16.0))
			var from := _bike.global_position + Vector3.UP * 0.8
			var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + d * 90.0, MapSession.LAYER_WORLD))
			var cost := from.distance_to(hit.position) + (1.0 - d.dot(_fwd())) * 20.0 if not hit.is_empty() else 1e9
			if not hit.is_empty() and cost < best and from.distance_to(hit.position) > 28.0:
				best = cost
				wall = hit.position
		if best < 1e8:
			t0 = _t
			var wall_d := _bike.global_position.distance_to(wall)
			while _t - t0 < 16.0 and _crashes == c0 and not _is_down():
				if not await _tick():
					return
				_aim_at(wall, 99.0, 2.0)
				_c.throttle = 1.0
				_c.front = 0.0
				_c.rear = 0.0
			if _crashes > c0 or _is_down():
				how = "into a wall %.0f m away" % wall_d
			else:
				tried.append("rode at a wall %.0f m away for 16 s (now %.1f m from it at %.0f km/h)" % [wall_d, _bike.global_position.distance_to(wall), _speed() * 3.6])
	await _ride(0.4, _idle)
	await _shot("crashed")
	var hud_msg := str(_session.hud.message) if _session.hud != null else ""
	var crashed := _crashes > c0 or _is_down()
	_step("crash", crashed, ("%s; HUD message '%s'" % [how, hud_msg]) if crashed else "could not crash the bike; tried: %s" % [tried], staged)
	_metrics["crash_tried"] = tried
	if not crashed:
		return
	await _ride(2.0, _idle)
	var lost := _lost.size()
	await _press("reset")
	await _ride(1.2, _idle)
	var up := not _is_down()
	# and it rides again
	var d0 := _dist
	_edge = -1
	await _ride(5.0, func(dt: float) -> void: _cruise(dt, 7.0))
	await _shot("recovered")
	var rode := _dist - d0
	var how_out := "rode off"
	if rode < 6.0:
		# Nose against what was hit and no reverse: full lock and throttle, then back to spawn.
		var space := _session.get_world_3d().direct_space_state
		var from := _bike.global_position + Vector3.UP * 0.6
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + _fwd() * 4.0, MapSession.LAYER_WORLD))
		_note("after the reset key the bike stands %s and did not get away in 5 s (moved %.1f m): the reset keeps the heading and there is no reverse / walk-back" % [
				("%.1f m from the wall it hit, facing it" % from.distance_to(hit.position)) if not hit.is_empty() else "with nothing within 4 m ahead", rode])
		d0 = _dist
		await _ride(6.0, func(_dt: float) -> void:
			_c.steer = 1.0
			_c.throttle = 0.6
			_c.front = 0.0
			_c.rear = 0.0
			_c.body = 0.0)
		_edge = -1
		await _ride(4.0, func(dt: float) -> void: _cruise(dt, 7.0))
		how_out = "full lock + throttle for 6 s"
		if _dist - d0 < 8.0:
			how_out = "back to spawn (Backspace)" if device != "pad" else "nothing worked (the pad has no back-to-spawn control)"
			if device != "pad":
				await _tap_key(KEY_BACKSPACE)
				await _seconds(1.0)
				_edge = -1
				d0 = _dist
				await _ride(5.0, func(dt: float) -> void: _cruise(dt, 7.0))
		rode = _dist - d0
	_step("recover", up and rode > 6.0, "reset key: upright %s; riding again by: %s (%.0f m; combos lost so far: %d)" % [up, how_out, rode, lost])


func _step_police() -> void:
	if _living == null:
		_step("police_attract", false, "no living world on this map")
		return
	var staged := false
	var cash0 := int(_wallet().cash)
	var t0 := _t
	var natural_budget := 25.0 if short else 75.0
	# Natural: ride the streets pulling wheelies until someone in a patrol car sees it.
	while _t - t0 < natural_budget and _heat() == 0:
		if not await _tick():
			return
		_cruise(_dt, 9.0)
		if fposmod(_t - t0, 6.0) > 2.5 and absf(float(_c.steer)) < 0.25 and not _is_down():
			_c.body = -1.0
			_c.throttle = 1.0
	if _heat() == 0:
		# STAGED: start right in front of a patrol car, then earn the star by input.
		for attempt: int in 4:
			var unit := _patrol_car()
			if unit.is_empty():
				await _ride(3.0, func(dt: float) -> void: _cruise(dt, 8.0))
				continue
			staged = true
			if attempt >= 2:
				# Last resort, and what a player does sooner or later: ride into the patrol car.
				await _stage(unit.pos + unit.fwd * 16.0, -unit.fwd)
				var t2 := _t
				while _t - t2 < 7.0 and _heat() == 0:
					if not await _tick():
						return
					var again := _patrol_car()
					_aim_at(again.pos if not again.is_empty() else unit.pos, 99.0, 0.0)
					_c.throttle = 1.0
					_c.front = 0.0
					_c.rear = 0.0
				_metrics["police_attract_how"] = "rode into a patrol car"
				if _heat() > 0:
					break
				if _is_down():
					await _get_up("riding into the patrol car")
				continue
			await _stage(unit.pos + unit.fwd * 15.0, unit.fwd)
			var dir := _fwd()
			var line := _bike.global_position
			var t1 := _t
			while _t - t1 < 9.0 and _heat() == 0:
				if not await _tick():
					return
				_aim_at(line + dir * ((_bike.global_position - line).dot(dir) + 14.0), 99.0, 1.0)
				_c.body = -1.0 if _t - t1 > 0.8 else 0.0
				_c.throttle = 1.0
				_c.front = 0.0
				_c.rear = 0.0
			if _heat() > 0:
				break
			if _is_down():
				await _get_up("wheelie at the patrol car")
	var heat := _heat()
	await _ride(1.0, func(dt: float) -> void: _cruise(dt, 9.0))
	await _shot("wanted")
	var disp: Dictionary = _living.heat_hud.get_display() if _living.heat_hud != null else {}
	_step("police_attract", heat > 0, "heat %d after %.0f s; HUD visible %s, stars %s, state '%s'" % [heat, _t - t0, disp.get("visible"), disp.get("stars"), disp.get("state", "")], staged)
	if heat == 0:
		return
	# Run for it along the streets for a while (the chase itself), then make for a safehouse.
	var chase := 8.0 if short else 20.0
	await _ride(chase, func(dt: float) -> void: _cruise(dt, 12.0))
	await _shot("chase")
	_metrics["peak_heat"] = int(_living.pursuit.get_pursuit_view().get(&"peak_heat", _heat()))
	if not _busted.is_empty():
		_step("police_escape", false, "busted during the chase (fine $%d) before reaching a safehouse" % int(_busted[0][0]))
		return
	var esc0 := _escaped.size()
	var sh := _nearest_safehouse()
	var esc_staged := false
	var reached := false
	if sh != Vector3.INF:
		var t2 := _t
		# By the streets to the lane nearest the safehouse, then straight in.
		var target_edge := -1
		if _graph.nearest_edge_fast(sh, RoadGraph.MASK_ROAD, 120.0, true):
			target_edge = _graph.near_edge
		_plan_route_to_edge(target_edge)
		while _t - t2 < 70.0 and _escaped.size() == esc0 and _busted.is_empty():
			var here := _bike.global_position
			var d := Vector2(here.x - sh.x, here.z - sh.z).length()
			if d < 5.0:
				reached = true
				break
			if not await _tick():
				return
			if d < 45.0 and not _is_down():
				_aim_at(sh, 7.0 if d > 12.0 else 3.0, 1.8)
			else:
				_cruise(_dt, 12.0)
		_route = PackedInt32Array()
		if not reached and _escaped.size() == esc0 and _busted.is_empty():
			esc_staged = true
			await _stage(sh, Vector3(1, 0, 0))
	var t3 := _t
	while _t - t3 < 110.0 and _escaped.size() == esc0 and _busted.is_empty():
		if not await _tick():
			return
		_brake(_dt)
	await _shot("escape")
	var escaped := _escaped.size() > esc0
	var banner := str((_living.heat_hud.get_display() as Dictionary).get("banner", "")) if _living.heat_hud != null else ""
	_step("police_escape", escaped and _heat() == 0, ("escaped %.0f s after reaching the safehouse%s: bonus $%d x%.2f, banner '%s'" % [_t - t3, "" if reached else " (did not reach it by riding)",
			int(_escaped[-1][0]), float(_escaped[-1][1]), banner]) if escaped else ("no escape: heat %d, busted %s, view %s" % [_heat(), not _busted.is_empty(), _living.pursuit.get_pursuit_view()]), esc_staged)
	_metrics["cash_from_police"] = int(_wallet().cash) - cash0


func _patrol_car() -> Dictionary:
	var sim := _living.sim()
	if sim == null or sim.police == null:
		return {}
	var space := _session.get_world_3d().direct_space_state
	for u: PoliceUnit in sim.police.units:
		if u.type != P.NPC_POLICE_CAR:
			continue
		var fwd := Vector3(-sin(u.yaw), 0.0, -cos(u.yaw))
		var start := u.pos + fwd * 15.0
		if not _graph.nearest_edge_fast(start, RoadGraph.MASK_ROAD, 2.5, true) or _is_connector(_graph.near_edge):
			continue
		var from := start + Vector3.UP * 0.8
		if not space.intersect_ray(PhysicsRayQueryParameters3D.create(from, from + fwd * 70.0, MapSession.LAYER_WORLD)).is_empty():
			continue
		if _obstacle_ahead(start, fwd) < 16.0:
			continue
		return {"pos": u.pos, "fwd": fwd}
	return {}


func _nearest_safehouse() -> Vector3:
	var best := Vector3.INF
	var best_d := 1e9
	for sh: Variant in _living.data.safehouses:
		var v := sh as Vector4
		var p := Vector3(v.x, v.y, v.z)
		var d := p.distance_to(_bike.global_position)
		if d < best_d:
			best_d = d
			best = p
	return best


func _plan_route_to_edge(target: int, goal := Vector3.INF) -> bool:
	_route = PackedInt32Array()
	_route_i = 0
	if target < 0 or _graph == null:
		return false
	var from := _lane_near(_bike.global_position, _fwd())
	if from < 0 and _graph.nearest_edge_fast(_bike.global_position, RoadGraph.MASK_ROAD, 200.0, true):
		from = _graph.near_edge
	if from < 0:
		_plan_note = "no lane within 200 m of the bike"
		return false
	# The lane nearest to the goal may be one that cannot be reached (other carriageway,
	# a venue's own loop): try the lanes around the goal too, nearest first.
	var targets := PackedInt32Array([target])
	if goal != Vector3.INF:
		for ring: float in [30.0, 80.0, 160.0, 300.0]:
			for a: int in 8:
				var p := goal + Vector3(cos(a * TAU / 8.0), 0.0, sin(a * TAU / 8.0)) * ring
				if _graph.nearest_edge_fast(p, RoadGraph.MASK_ROAD, 120.0, true) and not targets.has(_graph.near_edge):
					targets.append(_graph.near_edge)
	var tried := 0
	for t: int in targets:
		tried += 1
		var path: Variant = _graph.find_path(from, t, RoadGraph.MASK_ROAD)
		if path is PackedInt32Array and not (path as PackedInt32Array).is_empty():
			_route = path
			_edge = from
			var end := _graph.sample(t, _graph.edge_length(t) * 0.5)
			_plan_note = "lane %d -> lane %d (candidate %d of %d, %d lanes, ends %.0f m from the goal)" % [from, t, tried, targets.size(), _route.size(),
					Vector2(end.x - goal.x, end.z - goal.z).length() if goal != Vector3.INF else 0.0]
			return true
	_plan_note = "no lane route from lane %d to any of %d lanes around the goal (last search: %d expansions)" % [from, targets.size(), _graph.last_expansions]
	return false

var _plan_note := ""


func _step_progress() -> void:
	var cash := int(_wallet().cash)
	var earned := int(_wallet().lifetime_earned)
	var prog := RiderProgression.instance()
	var xp := int(prog.get(&"xp_total")) if prog != null and prog.get(&"xp_total") != null else -1
	var level := int(prog.get(&"level")) if prog != null and prog.get(&"level") != null else -1
	_metrics["cash"] = cash
	_metrics["lifetime_earned"] = earned
	_metrics["xp"] = xp
	_metrics["level"] = level
	_metrics["combos_banked"] = _banked.size()
	_metrics["combos_lost"] = _lost.size()
	_metrics["stunts_scored"] = _scored.size()
	_step("earned_cash_xp", earned > 0 and xp > 0, "cash $%d (earned $%d this slot), XP %d, level %d; %d stunts scored, %d combos banked, %d lost" % [cash, earned, xp, level, _scored.size(), _banked.size(), _lost.size()])


func _step_garage() -> void:
	if _gameplay == null:
		return
	var gm := _gameplay.garage_menu
	var garage := _gameplay.garage
	await _ride(2.0, _brake)
	_release_all()
	_apply_controls()
	await _press("garage")
	await _seconds(0.5)
	var via := "the garage key"
	if not gm.is_open():
		# The pad's garage button (Misc1 / share) may not exist on a pad: use the pause menu row.
		via = "pause menu > Garage (the direct button did nothing)"
		await _press("pause")
		await _seconds(0.4)
		if await _focus_to("^garage", "down", 10):
			await _press("accept")
		await _seconds(0.6)
	_step("garage_open", gm.is_open() and paused, "opened with %s; tree paused %s" % [via, paused])
	if not gm.is_open():
		return
	await _shot("garage_bikes")
	var cash0 := int(_wallet().cash)
	var active := garage.get_active_bike_id()
	_metrics["bikes_owned_before"] = garage.get_owned_bikes().size()
	# A bike first when one can be afforded (veteran saves), else a part.
	var bought_bike := ""
	var rows: Array = gm.get(&"_rows")
	for i: int in rows.size():
		var row: Dictionary = rows[i]
		if row.kind == &"bike" and not garage.owns_bike(row.id) and bool(garage.can_buy_bike(row.id).ok):
			if await _garage_focus_row(gm, i):
				await _press("accept")
				await _seconds(0.3)
				await _shot("garage_confirm_bike")
				await _press("accept")          # the confirm dialog opens on Yes
				await _seconds(0.4)
				if garage.owns_bike(row.id):
					bought_bike = String(row.id)
			break
	if not bought_bike.is_empty():
		_step("garage_buy_bike", garage.get_active_bike_id() == StringName(bought_bike) and int(_wallet().cash) < cash0,
				"bought %s for $%d, now the active bike: %s" % [bought_bike, cash0 - int(_wallet().cash), garage.get_active_bike_id()])
		active = garage.get_active_bike_id()
		cash0 = int(_wallet().cash)
	# Parts: tab by tab until something affordable shows up.
	var bought_part := ""
	for tab: int in PartData.CATEGORIES.size():
		await _press("tab_next")
		await _seconds(0.25)
		rows = gm.get(&"_rows")
		var found := -1
		for i: int in rows.size():
			var row: Dictionary = rows[i]
			if row.kind == &"part" and not garage.owns_part(active, row.id) and bool(garage.can_buy_part(active, row.id).ok):
				found = i
				break
		if found < 0:
			continue
		var pid: StringName = rows[found].id
		if not await _garage_focus_row(gm, found):
			_note("garage: could not move the focus to row %d of tab %d with %s" % [found, tab + 1, device])
			continue
		await _shot("garage_part")
		await _press("accept")
		await _seconds(0.3)
		await _shot("garage_confirm_part")
		await _press("accept")
		await _seconds(0.4)
		if garage.owns_part(active, pid):
			bought_part = String(pid)
			_metrics["part_bought"] = bought_part
			_metrics["part_equipped"] = garage.is_equipped(active, pid)
		break
	var spent := cash0 - int(_wallet().cash)
	_step("garage_buy_part", not bought_part.is_empty() and spent > 0, ("bought %s for $%d, fitted: %s, message '%s'" % [bought_part, spent, _metrics.get("part_equipped"), (gm.get(&"_message") as Label).text])
			if not bought_part.is_empty() else "nothing affordable to buy with $%d on %s" % [cash0, active])
	await _shot("garage_after")
	await _press("back")
	await _seconds(0.6)
	if gm.is_open():
		await _press("back")
		await _seconds(0.4)
	# From the pause-menu route the pause menu may still be up.
	if _gameplay.ride_controls.mode == RideControls.PAUSED:
		await _press("back")
		await _seconds(0.4)
	_step("garage_close", not gm.is_open() and not paused, "garage closed, tree paused %s, ride mode %d" % [paused, _gameplay.ride_controls.mode])
	_metrics["bikes_owned"] = garage.get_owned_bikes().size()
	_metrics["active_bike"] = String(garage.get_active_bike_id())
	await _ride(1.0, _idle)
	var d0 := _dist
	await _ride(4.0, func(dt: float) -> void: _cruise(dt, 8.0))
	_step("ride_after_garage", _dist - d0 > 5.0 and not _is_down(), "rode %.0f m in 4 s after the refit" % (_dist - d0))


func _garage_focus_row(gm: GarageMenu, index: int) -> bool:
	for i: int in 60:
		var cur := int(gm.get(&"_focus_index"))
		var f := root.gui_get_focus_owner()
		var rows: Array = gm.get(&"_rows")
		if cur == index and index < rows.size() and f == rows[index].button:
			return true
		await _press("down" if cur < index or f == null else "up")
	return false


func _step_next_bike() -> void:
	if _gameplay == null:
		return
	var garage := _gameplay.garage
	var owned := garage.get_owned_bikes()
	if owned.size() < 2:
		_step("switch_bike", true, "only one bike owned (%s, $%d in the wallet): nothing to switch to - covered by the veteran-save runs" % [garage.get_active_bike_id(), int(_wallet().cash)])
		return
	await _ride(1.5, _brake)
	var before := garage.get_active_bike_id()
	var name0 := str(_session.hud.get(&"bike_name")) if _session.hud != null and _session.hud.get(&"bike_name") != null else ""
	await _press("next_bike")
	await _seconds(1.0)
	_refresh()
	var after := garage.get_active_bike_id()
	await _shot("next_bike")
	var d0 := _dist
	await _ride(4.0, func(dt: float) -> void: _cruise(dt, 8.0))
	# The HUD line is read again AFTER the switch (it used to report the name from before it).
	var name1 := str(_session.hud.get(&"bike_name")) if _session.hud != null and _session.hud.get(&"bike_name") != null else ""
	var want := str(garage.catalog.bike(after).get("name", ""))
	_step("switch_bike", after != before and _dist - d0 > 5.0 and (want.is_empty() or name1 == want),
			"%s -> %s with the next-bike control, rode %.0f m on it (hud '%s' -> '%s')" % [before, after, _dist - d0, name0, name1])
	_metrics["active_bike"] = String(after)


func _step_pause_and_map() -> void:
	if _gameplay == null:
		return
	var rc := _gameplay.ride_controls
	var ride_map: Variant = _gameplay.get_meta(&"ride_map") if _gameplay.has_meta(&"ride_map") else null
	if device != "pad":
		await _press("map")
		await _seconds(0.5)
		await _shot("big_map")
		if ride_map != null:
			_step("big_map", bool(ride_map.call(&"is_big_open")) and HudZones.is_covered(get_tree()), "M opens the map; the ride HUD is hidden under it")
		await _press("map")
		await _seconds(0.3)
	else:
		# Controller: R3 + X opens the map, B closes it.
		_button(JOY_BUTTON_RIGHT_STICK, true)
		await _frames(3)
		await _tap_button(JOY_BUTTON_X)
		_button(JOY_BUTTON_RIGHT_STICK, false)
		await _seconds(0.5)
		await _shot("big_map")
		if ride_map != null:
			_step("big_map", bool(ride_map.call(&"is_big_open")) and rc.mode == RideControls.RIDE and HudZones.is_covered(get_tree()),
					"R3 + X opens the map (not the Spot Builder); the ride HUD is hidden under it")
		await _tap_button(JOY_BUTTON_B)
		await _seconds(0.3)
		if ride_map != null and bool(ride_map.call(&"is_big_open")):
			_note("big map (pad): B did not close the map")
			ride_map.call(&"set_big_open", false)
	await _press("camera")
	await _seconds(0.4)
	await _shot("camera_2")
	for i: int in 5:
		await _press("camera")
	await _press("pause")
	await _seconds(0.5)
	await _shot("pause_menu")
	var rows := rc.pause_menu.row_texts()
	_step("pause_menu", rc.mode == RideControls.PAUSED and paused and rc.pause_menu.is_open(), "rows: %s" % [rows])
	await _press("back")
	await _seconds(0.4)
	_step("pause_resume", rc.mode == RideControls.RIDE and not paused, "back resumes")


func _quit_to_menu_and_desktop() -> void:
	var rc := _gameplay.ride_controls
	await _ride(1.5, _brake)
	_release_all()
	_apply_controls()
	_expect_cash = int(_wallet().cash)
	await _press("pause")
	await _seconds(0.5)
	var ok := await _focus_to("main menu", "down", 12)
	await _press("accept")
	var back := await _wait_for(func() -> bool: return _menu() != null and _menu().home != null and _menu().home.is_open(), 30.0)
	await _frames(30)
	await _shot("menu_after_ride")
	_step("return_to_menu", ok and back and not paused, "pause > Return to main menu (ride mode before: %d)" % (rc.mode if rc != null and is_instance_valid(rc) else -1))
	if not back:
		_finish_report()
		quit(1)
		return
	var menu := _menu()
	var cont := menu.home.buttons.get("continue") as Button
	_step("continue_offered", cont != null and not cont.disabled and cont.text.to_lower().contains(_map_title().to_lower()), "Continue row: '%s'" % (cont.text.strip_edges() if cont != null else "?"))
	_write_expect()
	ok = await _focus_to("^quit", "down", 12)
	_step("quit_row", ok, "focus on '%s'" % _focus_text())
	_finish_report()
	await _press("accept")
	# The game quits itself; if it does not, that is a defect.
	await _frames(240)
	print("e2e: the Quit row did not end the process within 240 frames")
	_steps.append({"name": "quit_exits", "ok": false, "note": "Quit did not end the process", "staged": false})
	_write_report(true)
	quit(1)

var _expect_cash := 0


func _map_title() -> String:
	var def := MapRegistry.get_map(StringName(map_id))
	return def.title if def != null else map_id


func _write_expect() -> void:
	var garage := _find("Garage") as Garage
	var active := String(garage.get_active_bike_id()) if garage != null else ""
	var parts: Array = []
	if garage != null:
		for p: Variant in garage.get_owned_parts(StringName(active)):
			parts.append(String(p))
	var prog := RiderProgression.instance()
	var f := FileAccess.open(out_dir.path_join("expect.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify({"slot": int(_save().get(&"slot")), "cash": int(_wallet().cash), "xp": int(prog.get(&"xp_total")) if prog != null else 0,
			"active_bike": active, "bikes": garage.get_owned_bikes().size() if garage != null else 0, "parts": parts, "handling": handling, "map": map_id}))
	f.close()


# ----------------------------------------------------------- Oran Park venues ---

const PADS := {"pump_track": Vector3(48.0, 0.0, 152.0), "race_circuit": Vector3(572.0, 0.0, -4292.0), "mx_track": Vector3(-4036.0, 0.0, 820.0)}

func _step_venues() -> void:
	if not _session.has_signal(&"venue_entered"):
		_step("venues", false, "the map has no venues")
		return
	if venues_mode == "keys":
		# Debug quick travel (F6 / F7 / F8, debug builds only): each pad loads and can be ridden.
		for pair: Array in [[KEY_F6, "pump_track"], [KEY_F7, "race_circuit"], [KEY_F8, "mx_track"]]:
			var wall0 := Time.get_ticks_msec()
			await _tap_key(pair[0])
			await _seconds(1.5)
			_refresh()
			var pad: Vector3 = PADS[pair[1]]
			var here := _bike.global_position
			var d := Vector2(here.x - pad.x, here.z - pad.z).length()
			await _shot("venue_" + str(pair[1]))
			var d0 := _dist
			await _ride(8.0, func(_dt: float) -> void:
				_c.steer = 0.0
				_c.throttle = 0.6 if _speed() < 8.0 else 0.0
				_c.front = 0.0
				_c.rear = 0.0)
			_step("venue_" + str(pair[1]), d < 600.0 and _dist - d0 > 15.0 and not _is_down(), "quick travel key: %.0f m from the pad origin after %.1f s, rode %.0f m straight on, ground y %.1f, active venue '%s'" % [d,
					(Time.get_ticks_msec() - wall0) / 1000.0, _dist - d0, _bike.global_position.y, _session.get(&"active_venue")])
			# Reset inside the venue, then ride on.
			await _ride(1.0, _brake)
			var before := _bike.global_position
			await _press("reset")
			await _seconds(1.0)
			var moved_by_reset := before.distance_to(_bike.global_position)
			var d1 := _dist
			await _ride(5.0, func(_dt: float) -> void:
				_c.steer = 0.0
				_c.throttle = 0.7
				_c.front = 0.0
				_c.rear = 0.0)
			_step("venue_reset_" + str(pair[1]), _dist - d1 > 8.0, "reset key in the venue moved the bike %.1f m; then rode %.0f m in 5 s at 70 %% throttle (%.0f km/h at the end), down: %s" % [moved_by_reset, _dist - d1, _speed() * 3.6, _is_down()])
		await _back_to_town()
		return
	# Ride pad to pad along the streets.
	for id: String in ["pump_track", "race_circuit", "mx_track"]:
		var pad: Vector3 = PADS[id]
		var t0 := _t
		var d0 := _dist
		var r0 := _resets
		var start := _bike.global_position
		var straight := Vector2(start.x - pad.x, start.z - pad.z).length()
		var target_edge := -1
		if _graph.nearest_edge_fast(pad, RoadGraph.MASK_ROAD, 900.0, true):
			target_edge = _graph.near_edge
		var w0 := Time.get_ticks_msec()
		var planned := _plan_route_to_edge(target_edge, pad)
		_log("route to %s: %s" % [id, _plan_note])
		var plan_ms := Time.get_ticks_msec() - w0
		var budget := straight / 9.0 + 240.0
		var arrived := false
		var next_shot := _t + 45.0
		var replans := 0
		var leg_stuck := 0.0
		var direct_until := 0.0
		var unstuck := 0
		while _t - t0 < budget:
			var here := _bike.global_position
			var d := Vector2(here.x - pad.x, here.z - pad.z).length()
			if _venues.has(id) or d < 25.0:
				arrived = true
				break
			if not await _tick():
				return
			var near_end := not _route.is_empty() and _edge == _route[_route.size() - 1]
			# Standing still (inside a venue, off the lanes, something in the way): head straight
			# for the lane the route is on for a while.
			if _speed() < 1.0 and not _is_down():
				leg_stuck += _dt
			elif _speed() > 3.0:
				leg_stuck = 0.0
			if planned and leg_stuck > 5.0 and _t > direct_until:
				direct_until = _t + 12.0
				leg_stuck = 0.0
				unstuck += 1
			if (near_end or d < 140.0 or not planned) and not _is_down():
				_aim_at(pad, 9.0 if d > 30.0 else 4.0, 1.6)
			elif _t < direct_until and not _is_down():
				var lane := _route[mini(_route_i + 1, _route.size() - 1)] if not _route.is_empty() else _edge
				_aim_at(_graph.sample(lane, _graph.edge_length(lane) * 0.5) if lane >= 0 else pad, 7.0, 1.6)
				_c.throttle = maxf(float(_c.throttle), 0.5)
				_edge = -1
			else:
				_cruise(_dt, 19.0)
			# Off the planned route (a reset, a wrong lane): plan again from here.
			if planned and _edge >= 0 and not _route.has(_edge) and (_frame % 240) == 0 and replans < 40:
				replans += 1
				planned = _plan_route_to_edge(target_edge, pad)
			if _t > next_shot:
				next_shot = _t + 90.0
				await _shot("to_" + id)
		_route = PackedInt32Array()
		await _ride(1.5, _brake)
		await _shot("venue_" + id)
		var here2 := _bike.global_position
		_step("venue_" + id, arrived, "%s: %.0f m as the crow flies, rode %.0f m in %.0f s (avg %.0f km/h), %d resets, %d re-plans, %d times stuck, route %s (%d ms), ended %.0f m from the pad origin, venue_entered %s" % [id, straight,
				_dist - d0, _t - t0, (_dist - d0) / maxf(_t - t0, 1.0) * 3.6, _resets - r0, replans, unstuck, ("found: " + _plan_note) if planned else ("NOT found: " + _plan_note), plan_ms,
				Vector2(here2.x - pad.x, here2.z - pad.z).length(), _venues.has(id)])
		if not arrived:
			# Carry on from the pad so the next leg is still tested.
			_note("venue leg to %s not completed by riding; continuing from the pad (STAGED)" % id)
			if _session.has_method(&"teleport_ground"):
				_session.call(&"teleport_ground", Transform3D(Basis.IDENTITY, Vector3(pad.x, _session.ground_height(pad, 0.0), pad.z)))
				await _seconds(1.5)
				_refresh()
	await _back_to_town()


## The rest of the session (traffic, police, rails) is town riding: F5, the debug quick travel.
func _back_to_town() -> void:
	await _ride(1.0, _brake)
	await _tap_key(KEY_F5)
	await _seconds(2.0)
	_refresh()
	_edge = -1
	_route = PackedInt32Array()
	_log("back in town (F5): %s, venue '%s'" % [_bike.global_position, _session.get(&"active_venue")])


# --------------------------------------------------------------------- run ---

func _run() -> void:
	_log("e2e start: map %s, device %s, handling %s, phase %s, out %s, display %s" % [map_id, device, handling, phase, out_dir, DisplayServer.get_name()])
	if not await _boot():
		_step("boot_menu", false, "the main menu did not open within 30 s")
		_finish_report()
		quit(1)
		return
	_step("boot_menu", true, "main menu open; version text: %s" % BuildInfo.version_string())
	if phase == "verify":
		await _run_verify()
	elif phase == "lan":
		await _run_lan()
	else:
		await _run_play()


func _run_play() -> void:
	var menu := _menu()
	var gs := root.get_node(^"/root/GameSettings")
	if not bool(gs.call(&"get_value", "first_run_done")):
		await _do_first_run()
	else:
		_step("first_run_shown", not menu.first_run.is_open(), "save folder already past the first run: not shown again")
	if device == "pad":
		# The prompt row follows the device in use.
		var mgr := root.get_node(^"/root/InputDeviceManager")
		_step("device_switch", int(mgr.get(&"device")) != int(mgr.get(&"KBM")), "active device after pad input: %s" % mgr.get(&"device"))
	if _menu() == null:
		_finish_report()
		quit(1)
		return
	await _pick_slot(slot_wanted)
	var cont := menu.home.buttons.get("continue") as Button
	_metrics["continue_before"] = cont.text.strip_edges() if cont != null else ""
	if _want("menu_garage") and _veteran():
		await _menu_garage()
	if not await _start_map(map_id):
		_finish_report()
		quit(1)
		return
	await _step_start_checks()
	if _want("cruise"):
		await _step_cruise(20.0 if short else 45.0, 9.0)
	if _want("venues") and venues_mode != "none":
		await _step_venues()
	if _want("wheelie"):
		await _step_wheelie()
	if _want("hop"):
		await _step_hop_trick()
	if _want("builder"):
		await _step_builder_jump()
	if _want("grind"):
		await _step_grind()
	if _want("crash"):
		await _step_crash_recover()
	if _want("police"):
		await _step_police()
	if _want("progress"):
		await _step_progress()
	if _want("garage"):
		await _step_garage()
	if _want("next_bike"):
		await _step_next_bike()
	if _want("pause"):
		await _step_pause_and_map()
	await _quit_to_menu_and_desktop()


func _veteran() -> bool:
	return int(_wallet().cash) >= 20000


## From the main menu: Garage, buy the best bike the slot can afford, back.
func _menu_garage() -> void:
	var menu := _menu()
	var ok := await _focus_to("^garage", "down", 10)
	await _press("accept")
	await _seconds(0.5)
	var gm := menu.garage_menu
	if not (ok and gm.is_open()):
		_step("menu_garage_open", false, "focus '%s'" % _focus_text())
		return
	var garage := menu.garage
	var cash0 := int(_wallet().cash)
	var rows: Array = gm.get(&"_rows")
	var pick := -1
	for i: int in rows.size():
		var row: Dictionary = rows[i]
		if row.kind == &"bike" and not garage.owns_bike(row.id) and bool(garage.can_buy_bike(row.id).ok):
			pick = i                         # the last affordable one = the highest tier
	var bought := ""
	if pick >= 0 and await _garage_focus_row(gm, pick):
		await _shot("menu_garage")
		await _press("accept")
		await _seconds(0.3)
		await _press("accept")
		await _seconds(0.5)
		if garage.owns_bike(rows[pick].id):
			bought = String(rows[pick].id)
	await _shot("menu_garage_bought")
	await _press("back")
	await _seconds(1.2)
	_step("menu_garage_buy", not bought.is_empty() and not gm.is_open() and menu.home.is_open() and not menu.home.covered,
			"bought %s for $%d in the main-menu garage; active bike %s; home is back: %s" % [bought, cash0 - int(_wallet().cash), garage.get_active_bike_id(), menu.home.is_open()])
	await _shot("menu_turntable_new_bike")


func _run_verify() -> void:
	var menu := _menu()
	var expect := {}
	var f := FileAccess.open(out_dir.path_join("expect.json"), FileAccess.READ)
	if f != null:
		var parsed: Variant = JSON.parse_string(f.get_as_text())
		if parsed is Dictionary:
			expect = parsed
	if expect.is_empty():
		_step("expect_file", false, "no expect.json from the play phase in " + out_dir)
		_finish_report()
		quit(1)
		return
	await _frames(30)
	_step("no_first_run_again", not menu.first_run.is_open(), "first run not shown on the second start")
	await _shot("menu_relaunch")
	var active := int(_save().get(&"slot"))
	_step("slot_remembered", active == int(expect.slot), "active slot %d (expected %d)" % [active, int(expect.slot)])
	_step("cash_saved", int(_wallet().cash) == int(expect.cash), "cash $%d (expected $%d)" % [int(_wallet().cash), int(expect.cash)])
	var prog := RiderProgression.instance()
	_step("xp_saved", prog != null and int(prog.get(&"xp_total")) == int(expect.xp), "XP %d (expected %d)" % [int(prog.get(&"xp_total")) if prog != null else -1, int(expect.xp)])
	var gs := root.get_node(^"/root/GameSettings")
	var mode := int(gs.call(&"handling"))
	_step("handling_saved", mode == (HandlingMode.ARCADE if str(expect.handling) == "arcade" else HandlingMode.REALISTIC), "handling %s" % HandlingMode.title(mode))
	var garage := menu.garage
	var parts_ok := true
	for p: Variant in (expect.parts as Array):
		parts_ok = parts_ok and garage.owns_part(StringName(str(expect.active_bike)), StringName(str(p)))
	_step("garage_saved", String(garage.get_active_bike_id()) == str(expect.active_bike) and garage.get_owned_bikes().size() == int(expect.bikes) and parts_ok,
			"active bike %s, %d bikes, parts %s kept: %s" % [garage.get_active_bike_id(), garage.get_owned_bikes().size(), expect.parts, parts_ok])
	# The slot card.
	if await _focus_to("save slot", "down", 10):
		await _press("accept")
		await _frames(10)
		await _shot("slot_card")
		var s: Dictionary = _save().call(&"slot_summary", int(expect.slot))
		_step("slot_card", menu.slot_picker.is_open() and str(s.get("status", "")) == "ok" and int(s.get("cash", -1)) == int(expect.cash) and str(s.get("last_map", "")) == str(expect.map),
				"slot %d summary: %s" % [int(expect.slot), s])
		await _press("back")
		await _frames(10)
	# Continue.
	var ok := await _focus_to("^continue", "up", 10)
	var cont := menu.home.buttons.get("continue") as Button
	_step("continue_row", ok and cont != null and not cont.disabled, "'%s'" % (cont.text.strip_edges() if cont != null else "?"))
	var wall0 := Time.get_ticks_msec()
	await _press("accept")
	if not await _wait_ride(str(expect.map), wall0, "continue_loads_map"):
		_finish_report()
		quit(1)
		return
	await _shot("continued_ride")
	var g2 := _gameplay.garage if _gameplay != null else null
	_step("ride_state_restored", g2 != null and String(g2.get_active_bike_id()) == str(expect.active_bike) and int(_wallet().cash) == int(expect.cash),
			"in the ride: bike %s, cash $%d" % [g2.get_active_bike_id() if g2 != null else &"?", int(_wallet().cash)])
	var d0 := _dist
	await _ride(8.0, func(dt: float) -> void: _cruise(dt, 8.0))
	_step("ride_after_continue", _dist - d0 > 10.0, "rode %.0f m in 8 s" % (_dist - d0))
	# Quit to desktop from the pause menu.
	await _ride(1.0, _brake)
	_release_all()
	_apply_controls()
	await _press("pause")
	await _seconds(0.5)
	ok = await _focus_to("desktop", "down", 12)
	_step("quit_to_desktop_row", ok, "focus on '%s'" % _focus_text())
	_finish_report()
	await _press("accept")
	await _frames(240)
	_steps.append({"name": "quit_exits", "ok": false, "note": "Quit to desktop did not end the process", "staged": false})
	_write_report(true)
	quit(1)


# ------------------------------------------------------------- LAN session ---
# phase "lan": the real client against a dedicated server (tests/e2e_lan.sh).
# Menu -> slot -> start map, the command line's --join= connects, then the
# join screens are worked with input events: map picker (first player) or the
# wait message, the handling picker, then a ride with the other clients.

func _lan_alive() -> bool:
	if _session == null or not is_instance_valid(_session) or _living == null or not is_instance_valid(_living):
		_session = null
		return _refresh() and _living != null
	return true


func _lan_choose(menu: ChoiceMenu, id: String) -> bool:
	for i: int in 8:
		if menu.focused_id() == id:
			break
		await _press("down")
	if menu.focused_id() != id:
		return false
	await _press("accept")
	return true


func _run_lan() -> void:
	var gs := root.get_node(^"/root/GameSettings")
	if not bool(gs.call(&"get_value", "first_run_done")):
		await _do_first_run()
	await _pick_slot(slot_wanted)
	if not await _start_map(map_id):
		_finish_report()
		quit(1)
		return
	var t0 := _t
	var joined := await _wait_for(func() -> bool: return _lan_alive() and _living.client != null and _living.client.is_online(), 20.0)
	_step("lan_connected", joined, ("server '%s' %s:%d, my id %d, map state %d ('%s'), offers %s" % [_living.client.server_name, _living.client.server_address,
			_living.client.server_port, _living.client.my_id, _living.client.server_map_state, _living.client.server_map_id, _living.client.server_maps])
			if joined else "not online 20 s after the map came up (--join=)")
	if not joined:
		_finish_report()
		quit(1)
		return
	# Join screens.
	var picked := ""
	var waited := ""
	var mode_done := false
	var switched := false
	var first_map := map_id
	while _t - t0 < 90.0 and not mode_done:
		await _frames(6)
		if not _lan_alive():
			continue
		if _session.map_def != null and String(_session.map_def.id) != first_map and not switched:
			switched = true
			_log("map switched by the server: now on %s" % _session.map_def.id)
		var kind := str(_living.get(&"_menu_kind"))
		var wait_text := str(_living.get(&"_wait_text"))
		if not wait_text.is_empty() and waited.is_empty():
			waited = wait_text
			await _shot("lan_wait")
		if kind == "map" and _living.menu.is_open() and picked.is_empty():
			await _shot("lan_map_picker")
			var ids := _living.menu.entry_ids()
			var want := lan_pick if not lan_pick.is_empty() else _living.menu.focused_id()
			var ok := await _lan_choose(_living.menu, want)
			picked = want
			_step("lan_map_picker", ok, "first on the server: picker offered %s, chose '%s' with %s" % [ids, want, device])
		elif kind == "mode" and _living.menu.is_open():
			await _shot("lan_mode_picker")
			var ok2 := await _lan_choose(_living.menu, handling)
			await _frames(10)
			mode_done = true
			_step("lan_handling_picker", ok2 and _lan_alive() and _living.handling.mode == HandlingMode.from_id(handling),
					"chose %s; the ride is %s, sent to the server as mode %d" % [handling, HandlingMode.TITLES[_living.handling.mode], _living.client.handling_mode])
	if not mode_done:
		_step("lan_handling_picker", false, "the handling picker never opened (menu kind '%s', wait text '%s')" % [_living.get(&"_menu_kind") if _lan_alive() else "?", waited])
	if picked.is_empty():
		_step("lan_waited_for_picker", not waited.is_empty() or switched or _living.client.server_map_state == P.MAP_LOADED,
				"not the picker: wait message '%s', map switched under me: %s" % [waited, switched])
	_lan_alive()
	_hook()
	var server_map := _living.client.server_map_id
	_step("lan_on_server_map", _session.map_def != null and String(_session.map_def.id) == server_map,
			"server map '%s', riding '%s' (started on '%s')" % [server_map, _session.map_def.id if _session.map_def != null else &"?", first_map])
	var snaps := {}
	_living.client.bike_snapshot.connect(func(id: int, _snap: Variant) -> void: snaps[id] = int(snaps.get(id, 0)) + 1)
	await _wait_for(func() -> bool: return _living.client.roster.size() >= lan_players, 40.0)
	var names := PackedStringArray()
	for id: int in _living.client.roster:
		names.append(str(_living.client.roster[id].get("name", "?")))
	_step("lan_roster", _living.client.roster.size() >= lan_players, "%d of %d riders in the roster: %s" % [_living.client.roster.size(), lan_players, names])
	# Ride with them.
	var d0 := _dist
	await _ride(8.0, func(dt: float) -> void: _cruise(dt, 8.0))
	_step("lan_ride", _dist - d0 > 15.0 and _living.client.is_online(), "rode %.0f m online; NPCs from the server: %d" % [_dist - d0, _living.presenter.view.npcs.size()])
	await _shot("lan_riding")
	# Rails only lock on with the Arcade assists on the starter bike (docs/KNOWN_ISSUES.md): the
	# Realistic rider wheelies instead and stays at 0 on the board.
	if _want("grind") and handling == "arcade":
		await _step_grind()
	elif _want("wheelie"):
		await _step_wheelie()
	await _ride(6.0, func(dt: float) -> void: _cruise(dt, 8.0))
	# Stay until everybody has had time to score.
	while Time.get_unix_time_from_system() < lan_until:
		await _ride(1.0, func(dt: float) -> void: _cruise(dt, 7.0))
	await _shot("lan_scoreboard")
	var rows: Array = _living.scoreboard.model.rows
	var board := PackedStringArray()
	var mine := 0
	for r: Dictionary in rows:
		board.append("%s %s %d" % [r.get("name"), "A" if int(r.get("mode", 0)) == P.MODE_ARCADE else "R", int(r.get("best", 0))])
		if int(r.get("id", -1)) == _living.client.my_id:
			mine = int(r.get("best", 0))
	var my_best := 0
	for b: Array in _banked:
		my_best = maxi(my_best, int(b[1]))
	_step("lan_scoreboard", bool(_living.scoreboard.model.online) and rows.size() >= lan_players and (my_best == 0 or mine > 0),
			"online board, %d rows: %s; my best banked combo %d, on the board %d" % [rows.size(), board, my_best, mine])
	_step("lan_remote_bikes", snaps.size() >= lan_players - 1, "bike snapshots received from %d other rider(s): %s" % [snaps.size(), snaps])
	var table: Dictionary = _living.client.spot_table
	_step("lan_spot_records", not table.is_empty() and (handling != "arcade" or not _grinds.is_empty()),
			"spot records known to this client: %d %s; own grinds scored: %d" % [table.size(), str(table).left(260), _grinds.size()])
	var pg: Dictionary = _living.client.server_progression
	_step("lan_progression", not pg.is_empty(), "server ledger for this player: %s; local wallet $%d, XP %d" % [str(pg).left(260), int(_wallet().cash), _xp()])
	# Leave: pause > Return to main menu must drop the connection.
	map_id = String(_session.map_def.id) if _session.map_def != null else map_id
	# Everybody looks at the same moment; nobody leaves before the others have looked.
	var leave_at := Time.get_unix_time_from_system() + 4.0
	while Time.get_unix_time_from_system() < leave_at:
		await _ride(0.5, func(dt: float) -> void: _cruise(dt, 6.0))
	await _quit_to_menu_and_desktop()

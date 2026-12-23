extends Node
## The 30 s demo reel of the current game. scripts/record_demo.sh records it:
## one Godot process per STAGE in movie-maker mode (`--write-movie`, fixed
## 60 fps), every stage prints the frame ranges of its CLIPS, the script cuts
## exactly those frames out of the stage movies and joins them in plan order.
##
##   godot --path game res://demo/demo_reel.tscn -- --plan
##       prints the plan for the maps installed here (REEL_PLAN lines) and quits
##   godot --path game --fixed-fps 60 --write-movie X.avi res://demo/demo_reel.tscn -- --stage=tokyo --sim-thread=off
##       records one stage; prints `REEL_CLIP name=.. start=<movie frame> frames=<n>` per clip
##       and `REEL_STAGE_DONE stage=.. problems=<n>` at the end
##   godot --headless --path game --fixed-fps 120 res://demo/demo_reel.tscn -- --check
##       runs every stage's logic without rendering and prints one summary line
##       (`demo reel check: ... crashes 0`); exit 1 on a crash or a failed shot
##   `--no-maps` plans as if no map were installed (what a fresh clone records),
##   `--stage=<name>` with --check runs one stage, `--reel-debug` prints staging details.
##
## Stages and clips with every map installed (1800 frames):
##   menu     00_menu      main menu, bike on the turntable
##   tokyo    01_ride      Tokyo street ride in traffic
##            02_wheelie   balance-point wheelie on a Tokyo street
##   oran     03_grind     rail grind in a hero zone of Oran Park
##            06_flight    camera flight over Oran Park town centre
##   park     04_jump      backflip on the stunt park's jump line
##   pursuit  05_pursuit   Tokyo at dusk with three stars and police behind
## A map that is not installed (fresh clone: game/assets is git-ignored) is
## replaced by stunt-park clips of the same length, so the reel is always 30 s.
##
## The reel is a showreel, not a test: it teleports the bike, feeds inputs,
## forces heat and places cameras. Nothing here waits on the wall clock;
## everything is counted in physics ticks / frames, the sim runs inline
## (`--sim-thread=off`) with a fixed seed.

const TICKS_PER_FRAME := 2            ## 120 Hz physics, 60 fps movie
const MOVIE_LATENCY := 0
const SIM_SEED := 4242
const SETTLE_QUANTUM := 300
const TOTAL_FRAMES := 1800

const CAPTIONS := {
	"00_menu": "",
	"01_ride": "TOKYO  -  STREET RIDE",
	"02_wheelie": "WHEELIE",
	"03_grind": "RAIL GRIND",
	"04_jump": "BACKFLIP",
	"05_pursuit": "PURSUIT",
	"06_flight": "ORAN PARK  -  16 x 16 KM",
	"01_park_ride": "STUNT PARK",
	"05_park_spin": "360 SPIN",
	"06_park_flight": "JUMP LINE",
}

signal _clip_finished

var _check := false
var _debug := false
var _no_maps := false
var _plan_only := false
var _stage_arg := ""
var _headless := false

var _frame := 0                       ## movie frame index of the frame being processed
var _tick := 0
var _clip_name := ""
var _clip_left := 0.0                 ## frames
var _clip_pending: Array = []
var _clip_done_flag := false
var _tick_fn := Callable()
var _frame_fn := Callable()

var _root: Node                       ## the stage's scene (freed between stages)
var _cam: Camera3D
var _caption_layer: CanvasLayer
var _caption: Label
var _caption_bar: ColorRect

# The ride of the current stage.
var _bike: EBikeBody3D
var _session: MapSession
var _gameplay: MapGameplay
var _living: LivingWorld
var _testbed: Node
var _scorer: Node
var _handling: Node
var _rider: Node

# Summary of a run.
var _crashes := 0
var _problems := 0
var _clips_done := 0
var _frames_done := 0
var _in_clip := false
var _stat_pitch := 0.0
var _stat_grind := 0.0
var _stat_air := 0.0
var _stat_flip := 0.0
var _stat_heat := 0
var _stat_police_m := -1.0
var _stat_chunks := 0
var _stat_npcs := 0

# Camera rig state.
var _cam_pos := Vector3.ZERO
var _cam_look := Vector3.ZERO
var _cam_snap := true
var _heading := Vector3.FORWARD

# Path ride (Tokyo).
var _path := PackedVector3Array()
var _path_s := PackedFloat32Array()
var _stretches: Array = []            ## [s0, length] straight parts of the path, longest first


func _ready() -> void:
	process_priority = 1000               # cameras after everything moved
	process_physics_priority = -100       # inputs before the bike steps
	process_mode = Node.PROCESS_MODE_ALWAYS
	for arg: String in OS.get_cmdline_user_args():
		if arg == "--check":
			_check = true
		elif arg == "--plan":
			_plan_only = true
		elif arg == "--reel-debug":
			_debug = true
		elif arg == "--no-maps":
			_no_maps = true                # plan as on a clone without game/assets
		elif arg.begins_with("--stage="):
			_stage_arg = arg.trim_prefix("--stage=")
	_headless = DisplayServer.get_name() == "headless"
	if _plan_only:
		for row: Array in _plan():
			print("REEL_PLAN stage=%s clip=%s frames=%d" % row)
		get_tree().quit(0)
		return
	if not _check and _stage_arg.is_empty():
		_check = _headless                 # nothing to record without a stage
		if not _check:
			print("demo reel: use scripts/record_demo.sh, or `-- --stage=<name>` / `-- --check` / `-- --plan`")
			get_tree().quit(2)
			return
	var save := get_node_or_null(^"/root/SaveGame")
	if save != null and _headless and save.has_method(&"use_path"):
		save.call(&"use_path", "user://demo_reel_check.json")
	_cam = Camera3D.new()
	_cam.name = "ReelCamera"
	_cam.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	_cam.far = 2000.0
	add_child(_cam)
	_build_caption()
	_run.call_deferred()


# ------------------------------------------------------------------- plan ---

func _installed(id: StringName) -> bool:
	if _no_maps:
		return false
	var def := MapRegistry.get_map(id)
	return def != null and def.playable


## [stage, clip, frames] in the order of the final video.
func _plan() -> Array:
	var tokyo := _installed(&"tokyo")
	var oran := _installed(&"oran_park")
	var out: Array = [["menu", "00_menu", 150]]
	if tokyo:
		out.append(["tokyo", "01_ride", 300])
		out.append(["tokyo", "02_wheelie", 240])
	else:
		out.append(["park", "01_park_ride", 300])
		out.append(["park", "02_wheelie", 240])
	out.append(["oran" if oran else "park", "03_grind", 240])
	out.append(["park", "04_jump", 270])
	if tokyo:
		out.append(["pursuit", "05_pursuit", 270])
	else:
		out.append(["park", "05_park_spin", 270])
	if oran:
		out.append(["oran", "06_flight", 330])
	else:
		out.append(["park", "06_park_flight", 330])
	return out


func _stage_clips(stage: String) -> Dictionary:
	var out := {}
	for row: Array in _plan():
		if row[0] == stage:
			out[row[1]] = int(row[2])
	return out


# -------------------------------------------------------------------- run ---

func _run() -> void:
	await _ticks(2)
	var stages: Array = []
	if _check and _stage_arg.is_empty():
		for row: Array in _plan():
			if not stages.has(row[0]):
				stages.append(row[0])
	else:
		stages = [_stage_arg]
	for stage: String in stages:
		var clips := _stage_clips(stage)
		if stage == "calib":
			clips = {"calib": 3}
		if clips.is_empty():
			print("REEL_STAGE_DONE stage=%s problems=0 (nothing planned for this stage here)" % stage)
			continue
		var before := _problems
		match stage:
			"menu":
				await _stage_menu(clips)
			"tokyo":
				await _stage_tokyo(clips)
			"pursuit":
				await _stage_pursuit(clips)
			"oran":
				await _stage_oran(clips)
			"park":
				await _stage_park(clips)
			"calib":
				await _stage_calib()
			_:
				_problem("unknown stage '%s'" % stage)
		await _close_stage()
		print("REEL_STAGE_DONE stage=%s problems=%d" % [stage, _problems - before])
	if _check:
		print("demo reel check: %d stages, %d clips, %d frames, wheelie %.0f deg, grind %.1f m, air %.2f s, flip %.0f deg, heat %d, police at %.0f m, npcs %d, problems %d, crashes %d" % [
				stages.size(), _clips_done, _frames_done, _stat_pitch, _stat_grind, _stat_air, _stat_flip, _stat_heat, _stat_police_m,
				_stat_npcs, _problems, _crashes])
		if _stage_arg.is_empty() and _frames_done != TOTAL_FRAMES:
			print("demo reel check: FAIL the plan has %d frames, not %d" % [_frames_done, TOTAL_FRAMES])
			_problems += 1
	get_tree().quit(1 if (_problems > 0 or _crashes > 0) else 0)


func _problem(text: String) -> void:
	_problems += 1
	print("REEL_PROBLEM %s" % text)


func _physics_process(delta: float) -> void:
	_tick += 1
	if _tick_fn.is_valid():
		_tick_fn.call(delta)
	if _check and _clip_left > 0.0:
		# Headless there are no movie frames: a frame is two physics ticks.
		_clip_left -= 1.0 / TICKS_PER_FRAME
		if _clip_left <= 0.0:
			_end_clip()


func _process(delta: float) -> void:
	if _clip_done_flag:
		_clip_done_flag = false
		_in_clip = false
		_clip_finished.emit()
	if not _clip_pending.is_empty():
		_clip_name = _clip_pending[0]
		_clip_left = float(_clip_pending[1])
		_clip_pending = []
		_in_clip = true
		_set_caption(str(CAPTIONS.get(_clip_name, "")))
		if not _check:
			# Movie frame n is the frame of main-loop iteration n (checked by
			# `scripts/record_demo.sh --selftest`).
			print("REEL_CLIP name=%s start=%d frames=%d" % [_clip_name, _frame + MOVIE_LATENCY, int(_clip_left)])
	if _frame_fn.is_valid():
		_frame_fn.call(delta)
	if not _check and _clip_left > 0.0:
		_clip_left -= 1.0
		if _clip_left <= 0.0:
			_end_clip()
	_frame += 1


func _end_clip() -> void:
	_clip_left = 0.0
	_clip_done_flag = true            # reported at the start of the next frame: this one is still in the clip


## Records `frames` frames starting with the next one, returns after the last.
func _record(clip: String, frames: int) -> void:
	_clip_pending = [clip, frames]
	await _clip_finished
	_clips_done += 1
	_frames_done += frames
	_set_caption("")


func _ticks(n: int) -> void:
	for i: int in n:
		await get_tree().physics_frame


func _frames(n: int) -> void:
	for i: int in n:
		await get_tree().process_frame


func _close_stage() -> void:
	_tick_fn = Callable()
	_frame_fn = Callable()
	_cam.clear_current()
	if _root != null and is_instance_valid(_root):
		_root.queue_free()
	_root = null
	_bike = null
	_session = null
	_gameplay = null
	_living = null
	_testbed = null
	_scorer = null
	_handling = null
	_rider = null
	_path = PackedVector3Array()
	_path_s = PackedFloat32Array()
	_stretches = []
	get_tree().paused = false
	await _frames(4)


# ---------------------------------------------------------------- caption ---

func _build_caption() -> void:
	_caption_layer = CanvasLayer.new()
	_caption_layer.layer = 90
	add_child(_caption_layer)
	_caption_bar = ColorRect.new()
	_caption_bar.color = Color(1.0, 0.72, 0.1)
	_caption_bar.position = Vector2(56, 58)
	_caption_bar.size = Vector2(6, 40)
	_caption_layer.add_child(_caption_bar)
	_caption = Label.new()
	_caption.position = Vector2(76, 54)
	_caption.add_theme_font_size_override(&"font_size", 34)
	_caption.add_theme_color_override(&"font_color", Color(1, 1, 1))
	_caption.add_theme_color_override(&"font_outline_color", Color(0, 0, 0, 0.85))
	_caption.add_theme_constant_override(&"outline_size", 8)
	_caption_layer.add_child(_caption)
	_set_caption("")


func _set_caption(text: String) -> void:
	if _caption == null:
		return
	_caption.text = text
	_caption_layer.visible = not text.is_empty()


# ----------------------------------------------------------------- camera ---

func _look(from: Vector3, at: Vector3, fov := 60.0) -> void:
	if from.distance_squared_to(at) < 0.0001:
		return
	_cam.fov = fov
	_cam.global_transform = Transform3D(Basis.IDENTITY, from).looking_at(at, Vector3.UP)
	if not _cam.current:
		_cam.make_current()


func _bike_xf() -> Transform3D:
	if _bike == null or not is_instance_valid(_bike):
		return Transform3D.IDENTITY
	return _bike.get_global_transform_interpolated() if _bike.is_inside_tree() else _bike.global_transform


## Riding direction in the ground plane: the velocity when moving, else the nose.
func _update_heading(blend := 1.0) -> Vector3:
	var v := _bike.linear_velocity
	v.y = 0.0
	var h := v
	if v.length() < 2.0:
		h = -_bike.global_transform.basis.z
		h.y = 0.0
	if h.length() > 0.01:
		_heading = _heading.lerp(h.normalized(), clampf(blend, 0.0, 1.0)).normalized()
	return _heading


## Follow rig: the camera sits at `offset` (x right, y up, z back) from the bike in the
## heading frame and looks at `aim` (same frame). `stiff` 0 = rigid.
func _cam_follow(delta: float, offset: Vector3, aim: Vector3, fov: float, stiff := 0.0) -> void:
	var xf := _bike_xf()
	var fwd := _update_heading(1.0 if _cam_snap else delta * 3.0)
	var right := fwd.cross(Vector3.UP).normalized()
	var want := xf.origin + right * offset.x + Vector3.UP * offset.y - fwd * offset.z
	var look := xf.origin + right * aim.x + Vector3.UP * aim.y - fwd * aim.z
	if _cam_snap or stiff <= 0.0:
		_cam_pos = want
		_cam_look = look
	else:
		var k := 1.0 - exp(-stiff * delta)
		_cam_pos = _cam_pos.lerp(want, k)
		_cam_look = _cam_look.lerp(look, 1.0 - exp(-stiff * 2.5 * delta))
	_cam_snap = false
	_look(_cam_pos, _cam_look, fov)


## Keeps the camera above the ground of the world layer.
func _cam_floor(min_clear := 0.35) -> void:
	var space := _cam.get_world_3d().direct_space_state if _cam.is_inside_tree() else null
	if space == null:
		return
	var p := _cam.global_position
	var q := PhysicsRayQueryParameters3D.create(p + Vector3.UP * 6.0, p + Vector3.DOWN * 2.0, 1)
	var hit := space.intersect_ray(q)
	if not hit.is_empty() and p.y < float(hit.position.y) + min_clear:
		_cam.global_position.y = float(hit.position.y) + min_clear


# --------------------------------------------------------------- HUD tidy ---

## Hides what is not part of the picture: frame-time readout, wheel debug bars,
## input prompt bar, debug overlays, "asset note" labels.
func _tidy_hud(host: Node, keep_bike_hud := true) -> void:
	if host == null:
		return
	var hud: Variant = host.get(&"hud")
	if hud is Node:
		if &"telemetry" in (hud as Node):
			(hud as Node).set(&"telemetry", false)          # bike, power map, battery only
		for key: StringName in [&"_perf_label", &"_debug_label", &"_bars"]:
			var n: Variant = (hud as Node).get(key)
			if n is CanvasItem:
				(n as CanvasItem).visible = false
		if not keep_bike_hud and hud is CanvasLayer:
			(hud as CanvasLayer).visible = false
	for n: Node in host.find_children("*", "Control", true, false):
		if n is InputPromptBar and not _under_hints(n):
			(n as Control).visible = false
			n.set_process(false)
	# The contextual how-to hints share the top-left corner with the reel's caption.
	for n: Node in host.find_children("RideHints*", "", true, false):
		if &"enabled" in n:
			n.set(&"enabled", false)
	var note: Variant = host.get(&"_note_label")
	if note is CanvasItem:
		(note as CanvasItem).visible = false
	if _living != null and _living.overlay != null:
		_living.overlay.visible = false
	_fix_stunt_hud(host)


func _under_hints(n: Node) -> bool:
	var p := n.get_parent()
	while p != null:
		if String(p.name).begins_with("RideHints"):
			return true
		p = p.get_parent()
	return false


## The stunt HUD (cash, level, combo panel, landing stamp) is laid out against its own rect.
## When that rect is empty (see the defect note in the reel's report: StuntHud._ready sets the
## anchors of a Control under a CanvasLayer without the offsets) everything lands off-screen
## to the left; the reel gives it the full screen so the combo text is in the picture.
func _fix_stunt_hud(host: Node) -> void:
	for n: Node in host.find_children("StuntHud*", "Control", true, false):
		var c := n as Control
		if c.size.x < 8.0:
			c.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)


func _hide_all_hud(host: Node) -> void:
	if host == null:
		return
	for n: Node in host.find_children("*", "CanvasLayer", true, false):
		(n as CanvasLayer).visible = false


func _mute_chase_camera(cam: Variant) -> void:
	if cam is Camera3D:
		(cam as Node).set_process(false)
		(cam as Node).set_physics_process(false)
		(cam as Node).set_process_input(false)
		(cam as Node).set_process_unhandled_input(false)


func _on_bike_crashed(reason: int) -> void:
	if _in_clip:
		_crashes += 1
		print("REEL_CRASH clip=%s reason=%d speed=%.0f km/h" % [_clip_name, reason, _bike.linear_velocity.length() * 3.6 if _bike != null else 0.0])


# ------------------------------------------------------------ stage: calib ---

## Self-test of the frame arithmetic (scripts/record_demo.sh --selftest): a black screen that is
## white during exactly the three frames of the clip "calib". The script checks that the frames
## it cuts are white and their neighbours black.
func _stage_calib() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 100
	_root = layer
	add_child(layer)
	var rect := ColorRect.new()
	rect.color = Color.BLACK
	rect.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	layer.add_child(rect)
	_frame_fn = func(_delta: float) -> void:
		rect.color = Color.WHITE if _in_clip else Color.BLACK
	await _frames(20)
	await _record("calib", 3)
	await _frames(10)
	_frame_fn = Callable()


# ------------------------------------------------------------- stage: menu ---

func _stage_menu(clips: Dictionary) -> void:
	var packed := load("res://shell/main_menu.tscn") as PackedScene
	if packed == null:
		_problem("the main menu scene is missing")
		await _fill(clips)
		return
	# Shell.boot_handled keeps the menu from acting on the command line.
	Shell.boot_handled = true
	var menu := packed.instantiate()
	menu.set(&"auto_first_run", false)
	_root = menu
	add_child(menu)
	_cam.clear_current()
	var menu_cam: Variant = menu.get(&"camera")
	if menu_cam is Camera3D:
		(menu_cam as Camera3D).make_current()
	# The turntable bike drops onto the floor, freezes and gets its rider: 30 ticks + a frame.
	await _ticks(150)
	await _frames(4)
	if menu.get(&"bike") == null:
		_problem("the main menu has no turntable bike")
	if menu.get(&"home") == null:
		_problem("the main menu has no home screen")
	for clip: String in clips:
		await _record(clip, int(clips[clip]))


## Keeps the plan's length when a stage cannot run (a missing scene).
func _fill(clips: Dictionary) -> void:
	for clip: String in clips:
		await _record(clip, int(clips[clip]))


# ---------------------------------------------------------- map stages ---

func _open_map(id: StringName, env: String) -> bool:
	var def := MapRegistry.get_map(id)
	if def == null or not def.playable:
		_problem("map '%s' is not installed" % id)
		return false
	def.sim["seed"] = SIM_SEED
	_session = def.instantiate() as MapSession
	if _session == null:
		_problem("map '%s' did not load" % id)
		return false
	_session.map_def = def
	if not env.is_empty():
		_session.set(&"environment_preset", env)
	if &"show_loading_screen" in _session:
		_session.set(&"show_loading_screen", false)       # it draws frames from inside the blocking load
	_session.add_to_group(&"map_session")
	_root = _session
	add_child(_session)
	if _session.bike == null:
		_problem("map '%s' has no bike (native extension missing?)" % id)
		return false
	_gameplay = MapGameplay.new()
	_gameplay.name = "Gameplay"
	_session.add_child(_gameplay)
	_living = _gameplay.living
	_bike = _session.bike
	_scorer = _gameplay.scorer
	_handling = _gameplay.handling
	_rider = _gameplay.rider
	_session.rider_input.enabled = false
	_mute_chase_camera(_session.chase_camera)
	_cam.far = 6000.0 if id == &"oran_park" else 1800.0
	_cam.make_current()
	_bike.crashed.connect(_on_bike_crashed)
	if _handling != null:
		_handling.set(&"use_save", false)
	if _scorer != null:
		_scorer.set(&"autosave_on_bank", false)
	_tidy_hud(_session)
	return true


func _set_handling(arcade: bool) -> void:
	var mode := HandlingMode.ARCADE if arcade else HandlingMode.REALISTIC
	if _handling != null and _handling.has_method(&"set_mode"):
		_handling.set(&"use_save", false)
		_handling.call(&"set_mode", mode, false)
	if _bike != null:
		HandlingMode.apply_to_bike(_bike, mode)


## The fast bike for the stunts (the scripted techniques are tuned on it).
func _use_apex() -> void:
	_bike.preset = EBikeBody3D.PRESET_APEX_60KW
	if _bike.has_method(&"rebuild"):
		_bike.call(&"rebuild")
	_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	if _handling != null and _handling.has_method(&"reapply"):
		_handling.call(&"reapply")
	if _rider != null and _rider.has_method(&"rebuild_mounts"):
		_rider.call(&"rebuild_mounts")
	var hud: Variant = (_session if _session != null else _testbed).get(&"hud")
	if hud is Node and &"bike_name" in (hud as Node):
		(hud as Node).set(&"bike_name", "Apex 60")           # the preset's own name is an id ("apex_60kw")


## Stunt detection off while the reel stages a shot (a parked or teleported bike reads as
## "airborne" and would bank a phantom combo), on again with a clean detector.
func _scoring(on: bool) -> void:
	if _scorer == null or not is_instance_valid(_scorer):
		return
	_scorer.set_physics_process(on)
	if on:
		var det: Variant = _scorer.get(&"detector")
		if det is Object and (det as Object).has_method(&"reset"):
			(det as Object).call(&"reset")


func _com_height() -> float:
	return float(_bike.get_spec().geo.com_height)


func _ground_y(pos: Vector3) -> float:
	var space := _bike.get_world_3d().direct_space_state
	var q := PhysicsRayQueryParameters3D.create(pos + Vector3.UP * 4.0, pos + Vector3.DOWN * 60.0, 1)
	var hit := space.intersect_ray(q)
	return float(hit.position.y) if not hit.is_empty() else pos.y


## Puts the bike on the ground at `pos`, heading `dir`, rolling at `speed`.
func _launch(pos: Vector3, dir: Vector3, speed: float) -> void:
	dir.y = 0.0
	dir = dir.normalized()
	var xf := Transform3D(Basis.looking_at(dir, Vector3.UP), Vector3(pos.x, _ground_y(pos) + _com_height() + 0.03, pos.z))
	_scoring(false)
	_bike.freeze = false
	if _bike.has_method(&"clear_crash"):
		_bike.call(&"clear_crash")
	_bike.reset_bike(xf)
	await _ticks(2)
	if _rider != null and _rider.has_method(&"recover"):
		_rider.call(&"recover")
	if _bike.has_method(&"set_state_of_charge"):
		_bike.call(&"set_state_of_charge", 0.9)
	_bike.linear_velocity = dir * speed
	_bike.angular_velocity = Vector3.ZERO
	_heading = dir
	_cam_snap = true
	await _ticks(12)
	_scoring(true)


## Stands the bike on the ground at `pos` and holds it there (frozen, not scored).
func _park(pos: Vector3, dir: Vector3) -> void:
	dir.y = 0.0
	_scoring(false)
	_bike.freeze = true
	_bike.global_transform = Transform3D(Basis.looking_at(dir.normalized(), Vector3.UP), Vector3(pos.x, _ground_y(pos) + _com_height() + 0.03, pos.z))
	_bike.linear_velocity = Vector3.ZERO
	_heading = dir.normalized()


# Lane polyline from the bike's nearest road edge: straight on at junctions, a left turn at every third.
func _build_path(graph: RoadGraph, from: Vector3, want_len: float) -> bool:
	_path = PackedVector3Array()
	_path_s = PackedFloat32Array()
	if graph == null or not graph.nearest_edge_fast(from, RoadGraph.MASK_ROAD, 400.0, true):
		return false
	var e: int = graph.near_edge
	var s: float = graph.near_s
	var total := 0.0
	var junctions := 0
	var guard := 0
	while total < want_len and guard < 4000:
		guard += 1
		var length := graph.edge_length(e)
		while s < length:
			_push_point(graph.sample(e, s))
			s += 4.0
		total += length
		var pick := -1
		var want_turn := RoadGraph.TURN_LEFT if (junctions % 3) == 2 else RoadGraph.TURN_STRAIGHT
		for pass_i: int in 3:
			for o: int in graph.out_edges(graph.edge_to(e)):
				if (graph.edge_flags(o) & RoadGraph.EF_CAR_OK) == 0:
					continue
				var turn := graph.edge_turn(o)
				if pass_i == 0 and turn != want_turn and turn != RoadGraph.TURN_NONE:
					continue
				if pass_i == 1 and turn == RoadGraph.TURN_UTURN:
					continue
				pick = o
				break
			if pick >= 0:
				break
		if pick < 0:
			break
		if graph.edge_turn(pick) != RoadGraph.TURN_NONE:
			junctions += 1
		e = pick
		s = 0.0
	if _path.size() < 8:
		return false
	_find_stretches()
	return true


func _push_point(p: Vector3) -> void:
	if not _path.is_empty():
		var d := _path[_path.size() - 1].distance_to(p)
		if d < 0.5:
			return
		_path_s.append(_path_s[_path_s.size() - 1] + d)
	else:
		_path_s.append(0.0)
	_path.append(p)


func _path_at(s: float) -> Transform3D:
	var total := _path_s[_path_s.size() - 1]
	s = clampf(s, 0.0, total - 0.01)
	var i := clampi(_path_s.bsearch(s) - 1, 0, _path.size() - 2)
	var a := _path[i]
	var b := _path[i + 1]
	var f := clampf((s - _path_s[i]) / maxf(_path_s[i + 1] - _path_s[i], 0.001), 0.0, 1.0)
	var dir := _path[mini(i + 2, _path.size() - 1)] - a
	dir.y = 0.0
	dir = dir.normalized() if dir.length_squared() > 0.0001 else Vector3.FORWARD
	return Transform3D(Basis.looking_at(dir, Vector3.UP), a.lerp(b, f))


# Straight parts of the path (within 0.6 m of a line), longest first.
func _find_stretches() -> void:
	_stretches = []
	var n := _path.size()
	var i := 0
	while i < n - 2:
		var a := _path[i]
		var j := i + 1
		var dir := Vector3.ZERO
		while j < n:
			var d := _path[j] - a
			d.y = 0.0
			if j == i + 1:
				dir = d.normalized()
			elif absf(d.cross(dir).y) > 0.6 or d.dot(dir) < 0.0:
				break
			j += 1
		var length := _path_s[j - 1] - _path_s[i]
		if length >= 60.0:
			_stretches.append([_path_s[i], length])
		i = maxi(j - 1, i + 1)
	_stretches.sort_custom(func(x: Array, y: Array) -> bool: return float(x[1]) > float(y[1]))


## Steering + cruise control along the path. Returns the path position.
func _follow_path(s_hint: float, speed: float, max_throttle := 0.7) -> float:
	var pos := _bike.global_position
	# nearest path position around the hint
	var best_s := s_hint
	var best_d := 1e9
	var s := maxf(s_hint - 6.0, 0.0)
	while s < s_hint + 14.0:
		var d := _path_at(s).origin.distance_squared_to(pos)
		if d < best_d:
			best_d = d
			best_s = s
		s += 0.5
	var at := _path_at(best_s + 3.0)
	var dir := -at.basis.z
	var right := dir.cross(Vector3.UP).normalized()
	var f := -_bike.global_transform.basis.z
	var e := (pos - _path_at(best_s).origin).dot(right)
	var h := atan2(f.dot(right), f.dot(dir))
	var steer := clampf(-e * 0.08 - h * 0.9, -0.35, 0.35)
	var v: float = _bike.get_telemetry().forward_speed
	# weight forward under power: the strong bikes lift the front otherwise
	_bike.set_input(steer, clampf((speed - v) * 0.35 + 0.08, 0.0, max_throttle), clampf((v - speed - 1.0) * 0.12, 0.0, 0.35), 0.0, 0.0, 0.6)
	return best_s


# ------------------------------------------------------------ the wheelie ---

## Balance-point wheelie (throttle / rear-brake PD, as tests/stunt_ride_test.gd). State in `w`.
func _wheelie_tick(w: Dictionary, delta: float) -> void:
	var t := _bike.get_telemetry()
	var pitch: float = t.pitch_angle
	var rate := (pitch - float(w.get("prev", pitch))) / delta
	w["prev"] = pitch
	w["t"] = float(w.get("t", 0.0)) + delta
	var target := deg_to_rad(float(w.get("target_deg", 58.0)))
	_stat_pitch = maxf(_stat_pitch, rad_to_deg(pitch)) if _in_clip else _stat_pitch
	match int(w.get("phase", 0)):
		0:      # roll
			w["s"] = _steer_straight(w)
			var v: float = t.forward_speed
			_bike.set_input(float(w.s), clampf((float(w.speed) - v) * 0.35 + 0.08, 0.0, 0.6), 0.0, 0.0)
			if float(w.t) >= float(w.get("lift_at", 0.6)):
				w["phase"] = 1
				w["t"] = 0.0
		1:      # lift
			_bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0)
			if pitch > deg_to_rad(15.0) or float(w.t) > 3.0:
				w["phase"] = 2
				w["t"] = 0.0
		2:      # hold
			var u := 0.15 + 2.5 * (target - pitch) - 0.9 * rate
			_bike.set_input(0.0, clampf(u, 0.0, 1.0), 0.0, clampf(-u * 0.8, 0.0, 1.0), 0.0, -1.0)
			if float(w.t) >= float(w.get("hold", 2.6)):
				w["phase"] = 3
				w["t"] = 0.0
		3:      # put it down
			_bike.set_input(0.0, 0.0, 0.0, 0.25, 0.0, 0.6)
			if bool(t.front_grounded) and pitch < deg_to_rad(5.0) and float(w.t) > 0.3:
				w["phase"] = 4
		_:
			var v2: float = t.forward_speed
			_bike.set_input(_steer_straight(w), clampf((9.0 - v2) * 0.35 + 0.08, 0.0, 0.5), clampf((v2 - 10.0) * 0.12, 0.0, 0.3), 0.0)


func _steer_straight(w: Dictionary) -> float:
	var origin: Vector3 = w.origin
	var dir: Vector3 = w.dir
	var right := dir.cross(Vector3.UP).normalized()
	var f := -_bike.global_transform.basis.z
	var e := (_bike.global_position - origin).dot(right)
	return clampf(-e * 0.08 - atan2(f.dot(right), f.dot(dir)) * 0.9, -0.35, 0.35)


## Rolls from `pos` along `dir`, lifts into a wheelie and records it.
func _shot_wheelie(clip: String, frames: int, pos: Vector3, dir: Vector3) -> void:
	_use_apex()
	_set_handling(false)
	var w := {"origin": pos, "dir": dir.normalized(), "speed": 20.0 / 3.6, "lift_at": 2.2, "hold": frames / 60.0 - 2.0}
	await _launch(pos, dir, 5.0)
	_tick_fn = func(delta: float) -> void: _wheelie_tick(w, delta)
	_frame_fn = func(delta: float) -> void:
		# low three-quarter front view that swings to the side as the wheel comes up
		_cam_follow(delta, Vector3(3.3, 0.75, -4.2), Vector3(0.0, 0.55, -0.6), 52.0, 5.0)
		_cam_floor()
	await _ticks(int(1.7 * 120.0))           # rolling; the lift comes 0.5 s into the clip
	await _record(clip, frames)
	_tick_fn = Callable()
	if _stat_pitch < 35.0:
		_problem("%s: the wheelie only reached %.0f deg" % [clip, _stat_pitch])


# -------------------------------------------------------------- the grind ---

func _hero_rails(host: Node) -> Array:
	var out: Array = []
	for node: Node in host.find_children("Hero_*", "Node3D", true, false):
		var rails: Variant = node.get(&"rails")
		if rails is Array:
			for r: Variant in (rails as Array):
				if r is Path3D:
					out.append(r)
	return out


## The longest flat bar / ledge / guardrail of the map's hero zones.
func _pick_rail(host: Node, prefer: StringName = &"") -> Path3D:
	var best: Path3D = null
	var best_score := 0.0
	for r: Path3D in _hero_rails(host):
		var kind := StringName(str(r.get(&"kind")))
		if not kind in [&"flat", &"ledge", &"guardrail"]:
			continue
		var pts := GrindRailData.world_points(r)
		if pts.size() < 2:
			continue
		var length := RailCatalog.polyline_length(pts)
		var drop := absf(pts[0].y - pts[pts.size() - 1].y)
		var score := length - drop * 20.0
		if StringName(str(r.get(&"material_type"))) == &"stainless":
			score += 4.0
		if prefer != &"" and str(r.get(&"rail_id")).contains(String(prefer)):
			score += 1000.0
		if score > best_score:
			best_score = score
			best = r
	return best


func _shot_grind(clip: String, frames: int, host: Node, rail: Path3D) -> void:
	var ctl := _bike.get_node_or_null(^"GrindController") as GrindController
	if ctl == null or rail == null:
		_problem("%s: %s" % [clip, "the bike has no GrindController" if ctl == null else "no rail to grind"])
		await _fill({clip: frames})
		return
	_use_apex()
	_set_handling(true)
	var pts := GrindRailData.world_points(rail)
	var length := RailCatalog.polyline_length(pts)
	var at := RailCatalog.point_at(pts, 1.0)
	var dir := (RailCatalog.point_at(pts, 1.8) - at).normalized()
	var right := dir.cross(Vector3.UP).normalized()
	var basis := Basis(right, Vector3.UP, -dir)
	var speed := clampf(length * 0.55, 7.0, 11.0)
	print("REEL_INFO grind rail %s kind=%s material=%s length=%.1f m, entry %.1f m/s" % [rail.get(&"rail_id"), rail.get(&"kind"),
			rail.get(&"material_type"), length, speed])
	# Dropped onto the rail from a hand above it, as tests/rail_shots.gd does.
	ctl.enabled = false
	_scoring(false)
	_bike.freeze = false
	if _bike.has_method(&"clear_crash"):
		_bike.call(&"clear_crash")
	_bike.reset_bike(Transform3D(basis, at + Vector3(0.0, 0.15, 0.0) + right * ctl.peg_offset - basis * ctl.peg_local()))
	await _ticks(2)
	if _rider != null and _rider.has_method(&"recover"):
		_rider.call(&"recover")
	_bike.linear_velocity = dir * speed + Vector3(0.0, -0.6, 0.0)
	_bike.angular_velocity = Vector3.ZERO
	_heading = dir
	_scoring(true)
	ctl.enabled = true
	ctl.set(&"_cooldown_until", 0.0)
	ctl.set(&"_last_rail", null)
	ctl.set(&"_touched_ground", true)
	var state := {"ended": false, "after": 0.0}
	_tick_fn = func(delta: float) -> void:
		if ctl.is_grinding():
			_bike.set_input(0.0, 0.0, 0.0, 0.0)
			_stat_grind = maxf(_stat_grind, float(ctl.get_grind_state().get("distance_m", 0.0)))
		else:
			# rolled off the end: stay upright and roll out
			state.after = float(state.after) + delta
			_bike.set_input(0.0, 0.1, 0.0, 0.05 if float(state.after) > 0.4 else 0.0)
	var side := 1.0
	_cam_snap = true
	_frame_fn = func(delta: float) -> void:
		_cam_follow(delta, Vector3(3.6 * side, 0.9, -3.4), Vector3(0.0, 0.1, -0.4), 50.0, 6.0)
		_cam_floor()
	var waited := 0
	while not ctl.is_grinding() and waited < 120:
		await get_tree().physics_frame
		waited += 1
	if not ctl.is_grinding():
		_problem("%s: the bike did not lock onto %s" % [clip, rail.get(&"rail_id")])
	await _ticks(6)
	await _record(clip, frames)
	_tick_fn = Callable()
	if _stat_grind < 4.0:
		_problem("%s: the grind was only %.1f m" % [clip, _stat_grind])
	if host == null:
		return


# ------------------------------------------------------------ stage: tokyo ---

func _no_offences() -> void:
	if _living != null:
		_living.set(&"_grace_t", 1.0e9)         # the scripted rider ignores lights and limits: no heat for it


func _npc_count() -> int:
	if _living == null or _living.presenter == null:
		return 0
	return int(_living.presenter.get(&"visible_vehicles")) + (int(_living.presenter.crowd.get(&"drawn")) if _living.presenter.get(&"crowd") != null else 0)


## Nearest vehicle ahead of `from` that drives along `dir` within `half_width` of the line:
## [distance ahead, speed] or [].
func _lead_vehicle(from: Vector3, dir: Vector3, min_ahead: float, max_ahead: float, half_width: float) -> Array:
	if _living == null or _living.presenter == null or _living.presenter.view == null:
		return []
	var right := dir.cross(Vector3.UP).normalized()
	var best: Array = []
	var npcs: Dictionary = _living.presenter.view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or p.npc_type > NetProtocol.NPC_BUS:
			continue
		var rel := p.position - from
		var along := rel.dot(dir)
		if along < min_ahead or along > max_ahead or absf(rel.dot(right)) > half_width:
			continue
		if (-p.global_transform.basis.z).dot(dir) < 0.8:
			continue
		if best.is_empty() or along < float(best[0]):
			best = [along, absf(p.speed)]
	return best


## The moving car with the most traffic and pedestrians ahead of it on its own street:
## [position, heading, speed, vehicles, pedestrians] or [].
func _busiest_car() -> Array:
	if _living == null or _living.presenter == null or _living.presenter.view == null:
		return []
	var npcs: Dictionary = _living.presenter.view.npcs
	var live: Array[NpcProxy] = []
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode != NetInterpBuffer.Mode.EMPTY:
			live.append(p)
	var best: Array = []
	var best_score := -1.0
	for car: NpcProxy in live:
		if car.npc_type > NetProtocol.NPC_BUS or absf(car.speed) < 7.0:
			continue
		var dir := -car.global_transform.basis.z
		dir.y = 0.0
		dir = dir.normalized()
		var right := dir.cross(Vector3.UP)
		var vehicles := 0
		var peds := 0
		for other: NpcProxy in live:
			if other == car:
				continue
			var rel := other.position - car.position
			var along := rel.dot(dir)
			if along < -30.0 or along > 150.0 or absf(rel.dot(right)) > 22.0:
				continue
			if other.npc_type <= NetProtocol.NPC_BUS:
				vehicles += 1
			elif other.npc_type == NetProtocol.NPC_PEDESTRIAN:
				peds += 1
		var score := vehicles * 2.0 + minf(peds, 6.0)
		if score > best_score:
			best_score = score
			best = [car.position, dir, absf(car.speed), vehicles, peds, score]
	return best


func _stage_tokyo(clips: Dictionary) -> void:
	if not _open_map(&"tokyo", "day"):
		await _fill(clips)
		return
	_no_offences()
	var graph: RoadGraph = _living.data.graph if _living != null and _living.data != null else null
	if _living != null and _living.host != null:
		_living.host.sync()
	if not _build_path(graph, _bike.global_position, 2600.0) or _stretches.is_empty():
		_problem("tokyo: no lane path from the spawn point")
		await _fill(clips)
		return
	for i: int in mini(_stretches.size(), 6):
		print("REEL_INFO tokyo straight %d: s0 %.0f m, %.0f m long at %s" % [i, _stretches[i][0], _stretches[i][1], _path_at(float(_stretches[i][0])).origin])
	# --- street ride: the straight nearest the spawn point (the main street), in traffic
	var st: Array = _stretches[0]
	for cand: Array in _stretches:
		if float(cand[0]) < float(st[0]):
			st = cand
	var s0 := float(st[0]) + float(st[1]) * 0.3
	var start := _path_at(s0)
	var dir := -start.basis.z
	_park(start.origin, dir)
	# Traffic and pedestrians gather around the rider; the reel waits (8 to 40 s of game time)
	# for a moment when one street has both (at least two vehicles and three pedestrians).
	await _ticks(8 * 120)
	for i: int in (2 if _check else 32):       # the CI check keeps to its time budget
		var found := _busiest_car()
		if _debug:
			print("REEL_DEBUG tokyo wait %d s: %s" % [8 + i, found])
		if not found.is_empty() and int(found[3]) >= 2 and int(found[4]) >= 3:
			break
		await _ticks(120)
	# The bike passes through whatever it touches (no collision with the NPC layer): the scripted
	# rider keeps its distance to the car ahead, but a bail would end the shot.
	_bike.collision_mask &= ~4
	# Tokyo's traffic is thin and kept in a ring around the rider, so the reel goes where it is:
	# behind the moving car that has the most company on its street.
	var cruise := 44.0 / 3.6
	var tour_path := _path                      # the wheelie afterwards uses the tour's straights again
	var tour_s := _path_s
	var tour_stretches := _stretches
	var busy := _busiest_car()
	var lead_text := "none"
	if not busy.is_empty():
		var car_pos: Vector3 = busy[0]
		var car_dir: Vector3 = busy[1]
		if _build_path(graph, car_pos - car_dir * 16.0, 420.0) and (-_path_at(0.0).basis.z).dot(car_dir) > 0.8:
			s0 = 0.0
			lead_text = "%.0f km/h, %d vehicles and %d pedestrians on its street" % [float(busy[2]) * 3.6, busy[3], busy[4]]
		else:
			_path = tour_path
			_path_s = tour_s
			_stretches = tour_stretches
	start = _path_at(s0)
	dir = -start.basis.z
	print("REEL_INFO tokyo ride: starts at %s, %d vehicles and %d pedestrians drawn, lead car: %s" % [start.origin, int(_living.presenter.get(&"visible_vehicles")),
			int(_living.presenter.crowd.get(&"drawn")), lead_text])
	await _launch(start.origin, dir, clampf(float(busy[2]), 6.0, cruise) if not busy.is_empty() else cruise)
	var ride := {"s": s0}
	_tick_fn = func(_delta: float) -> void:
		# adaptive cruise: hold 10 m to the vehicle ahead in this lane
		var v := cruise
		var here := _path_at(float(ride.s))
		var ahead := _lead_vehicle(_bike.global_position, -here.basis.z, 0.5, 40.0, 1.9)
		if not ahead.is_empty():
			v = clampf(float(ahead[1]) + (float(ahead[0]) - 10.0) * 0.6, 0.0, cruise)
		ride.s = _follow_path(float(ride.s), v)
	_frame_fn = func(delta: float) -> void:
		_cam_follow(delta, Vector3(1.7, 1.9, 5.8), Vector3(0.3, 1.0, -10.0), 66.0, 6.0)
		_cam_floor()
	await _ticks(120)
	if clips.has("01_ride"):
		_stat_npcs = maxi(_stat_npcs, _npc_count())
		await _record("01_ride", int(clips["01_ride"]))
		_stat_npcs = maxi(_stat_npcs, _npc_count())
	_tick_fn = Callable()
	_path = tour_path
	_path_s = tour_s
	_stretches = tour_stretches
	# --- wheelie: the second straight (or the same one again)
	if clips.has("02_wheelie"):
		var st2: Array = _stretches[1] if _stretches.size() > 1 else st
		var w0 := _path_at(float(st2[0]) + 4.0)
		await _shot_wheelie("02_wheelie", int(clips["02_wheelie"]), w0.origin, -w0.basis.z)


# ---------------------------------------------------------- stage: pursuit ---

func _offend(times: int) -> void:
	if _living == null or _living.host == null or not _living.host.is_running():
		return
	var s: WorldSim = _living.host.sim
	_living.host.post(func() -> void:
		for i: int in times:
			s.heat.report_offence(LivingWorld.LOCAL_PLAYER, &"collision_police"))


func _heat() -> int:
	if _living == null or _living.pursuit == null:
		return 0
	return int(_living.pursuit.get_pursuit_view().get(&"heat", 0))


## Nearest police vehicle with its lights on: [position, distance] or [].
func _nearest_police(lit := true) -> Array:
	if _living == null or _living.presenter == null or _living.presenter.view == null:
		return []
	var P := NetProtocol
	var here := _bike.global_position
	var best: Array = []
	var best_d := 400.0
	var npcs: Dictionary = _living.presenter.view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY or p.npc_type < P.NPC_POLICE_CAR or p.npc_type > P.NPC_POLICE_BIKE:
			continue
		if lit and (p.flags & P.NF_LIGHTS) == 0:
			continue
		var d := p.position.distance_to(here)
		if d < best_d:
			best_d = d
			best = [p.position, d]
	return best


func _stage_pursuit(clips: Dictionary) -> void:
	if not _open_map(&"tokyo", "dusk"):
		await _fill(clips)
		return
	var graph: RoadGraph = _living.data.graph if _living != null and _living.data != null else null
	if _living != null and _living.host != null:
		_living.host.sync()
	if not _build_path(graph, _bike.global_position, 2600.0) or _stretches.is_empty():
		_problem("pursuit: no lane path from the spawn point")
		await _fill(clips)
		return
	var frames := int(clips.get("05_pursuit", 270))
	var speed := 54.0 / 3.6
	var pick: Array = _stretches[1] if _stretches.size() > 1 else _stretches[0]
	_use_apex()
	_set_handling(false)
	var s_film := float(pick[0]) + float(pick[1]) * 0.25
	_bike.collision_mask &= ~4
	# Parked at the start of the straight with three stars until a unit with its lights on is
	# close, then away along the street with the police behind.
	var at := _path_at(s_film)
	_park(at.origin, -at.basis.z)
	var st := {"s": s_film, "ride": false, "heat_t": 0.0}
	_tick_fn = func(delta: float) -> void:
		st.heat_t = float(st.heat_t) - delta
		if float(st.heat_t) <= 0.0:
			st.heat_t = 1.0
			var h := _heat()
			if h < 3:
				_offend(3 - h)
		if bool(st.ride):
			st.s = _follow_path(float(st.s), speed, 0.3)
	_frame_fn = func(delta: float) -> void:
		_pursuit_camera(delta)
	var guard := 0
	var near := 0
	while guard < 120 * 45:
		await get_tree().physics_frame
		guard += 1
		var seen := _nearest_police()
		if not seen.is_empty() and float(seen[1]) < 34.0:
			near += 1
			if near > 10:
				break
		if _debug and guard % 120 == 0:
			print("REEL_DEBUG pursuit wait t=%d heat=%d police=%s any=%s" % [guard / 120, _heat(), seen, _nearest_police(false)])
	var hold := _tick_fn
	_tick_fn = Callable()
	await _launch(at.origin, -at.basis.z, speed * 0.8)
	_tick_fn = hold
	st.ride = true
	_cam_snap = true
	await _ticks(70)
	var police := _nearest_police()
	print("REEL_INFO pursuit: waited %.1f s, heat %d, nearest police with lights %s" % [guard / 120.0, _heat(), ("%.0f m" % float(police[1])) if not police.is_empty() else "none"])
	_stat_heat = _heat()
	_stat_police_m = float(police[1]) if not police.is_empty() else -1.0
	if _stat_heat < 1:
		_problem("05_pursuit: no heat")
	if police.is_empty() or float(police[1]) > 120.0:
		_problem("05_pursuit: no police unit near the bike")
	if _debug:
		var dbg := _tick_fn
		_tick_fn = func(delta: float) -> void:
			dbg.call(delta)
			if _tick % 60 == 0:
				var pp := _nearest_police()
				if not pp.is_empty():
					var rel: Vector3 = (pp[0] as Vector3) - _bike.global_position
					print("REEL_DEBUG pursuit clip: police %.0f m, ahead %.0f, right %.0f, speed %.0f km/h, view %s" % [pp[1], rel.dot(_heading), rel.dot(_heading.cross(Vector3.UP)),
							_bike.linear_velocity.length() * 3.6, _living.pursuit.get_pursuit_view().get(&"status")])
	await _record("05_pursuit", frames)
	_stat_npcs = maxi(_stat_npcs, _npc_count())
	_tick_fn = Callable()


# In front of the bike looking back along the street: the rider, and whoever is behind it.
var _pc_side := 1.0
func _pursuit_camera(delta: float) -> void:
	var xf := _bike_xf()
	var fwd := _update_heading(1.0 if _cam_snap else delta * 3.0)
	var right := fwd.cross(Vector3.UP).normalized()
	var police := _nearest_police()
	var look := xf.origin + Vector3.UP * 0.7 - fwd * 3.0
	if not police.is_empty() and float(police[1]) < 90.0:
		var pp: Vector3 = police[0]
		var rel := pp - xf.origin
		if rel.dot(fwd) < 0.0:
			# aim between the rider and the unit, the camera on the unit's far side
			var want_side := -signf(rel.dot(right)) if absf(rel.dot(right)) > 0.8 else _pc_side
			_pc_side = lerpf(_pc_side, want_side, clampf(delta * 1.5, 0.0, 1.0))
			look = xf.origin.lerp(pp, 0.35) + Vector3.UP * 0.8
	var want := xf.origin + fwd * 6.2 + right * 2.3 * _pc_side + Vector3.UP * 1.25
	if _cam_snap:
		_cam_pos = want
		_cam_look = look
	else:
		_cam_pos = _cam_pos.lerp(want, 1.0 - exp(-6.0 * delta))
		_cam_look = _cam_look.lerp(look, 1.0 - exp(-5.0 * delta))
	_cam_snap = false
	_look(_cam_pos, _cam_look, 58.0)
	_cam_floor()


# ------------------------------------------------------------- stage: oran ---

func _settle_streaming(max_frames := 3600) -> void:
	var streamer: Variant = _session.get(&"streamer")
	var loader := _session.find_child("ChunkRailLoader", true, false)
	var n := 0
	while n < max_frames:
		await get_tree().process_frame
		n += 1
		var busy := 0
		if streamer is Node and (streamer as Node).has_method(&"pending_work"):
			busy += int((streamer as Node).call(&"pending_work"))
		if loader != null and loader.has_method(&"pending_work"):
			busy += int(loader.call(&"pending_work"))
		if n > 20 and busy == 0:
			break
	await _frames(30)
	# Chunks load on worker threads, so the wait above takes a different number of frames on
	# every run. Carry on at the next 5 s boundary of the stage clock: the simulation is then
	# in the same state every time (unless the load lands within a frame of a boundary).
	while _frame % SETTLE_QUANTUM != 0:
		await get_tree().process_frame


func _stage_oran(clips: Dictionary) -> void:
	if not _open_map(&"oran_park", ""):
		await _fill(clips)
		return
	_no_offences()
	_bike.collision_mask &= ~4
	await _settle_streaming()
	if clips.has("03_grind"):
		var rail := _pick_rail(_session, &"")
		if rail != null:
			var pts := GrindRailData.world_points(rail)
			var at := pts[0]
			var dir := pts[mini(1, pts.size() - 1)] - at
			dir.y = 0.0
			if _session.has_method(&"teleport_ground"):
				var g := Transform3D(Basis.looking_at(dir.normalized() if dir.length() > 0.01 else Vector3.FORWARD, Vector3.UP), at - dir.normalized() * 6.0 + Vector3(0.0, -0.6, 0.0))
				_session.call(&"teleport_ground", g)
				await _settle_streaming()
		await _shot_grind("03_grind", int(clips["03_grind"]), _session, rail)
	if clips.has("06_flight"):
		await _shot_oran_flight("06_flight", int(clips["06_flight"]))


class FlightProbe extends Node3D:
	var linear_velocity := Vector3.ZERO


func _shot_oran_flight(clip: String, frames: int) -> void:
	var streamer: Variant = _session.get(&"streamer")
	var data: Variant = _session.get(&"data")
	if not (streamer is Node) or data == null:
		_problem("%s: Oran Park is not streamed here" % clip)
		await _fill({clip: frames})
		return
	_hide_all_hud(_session)
	_caption_layer.visible = true
	if _living != null and _living.safehouse_root != null:
		_living.safehouse_root.visible = false     # the marker beams are for the rider, not for an aerial shot
	for markers: Node in get_tree().root.find_children("*", "EventWorld", true, false):
		if markers is Node3D:
			(markers as Node3D).visible = false    # event start rings and beams
	_bike.freeze = true
	_session.set_physics_process(false)            # no fall rescue for the parked bike
	var probe := FlightProbe.new()
	_session.add_child(probe)
	# Over the town centre: a descending pass along the main street.
	var from := Vector3(-330.0, 0.0, 330.0)
	var to := Vector3(110.0, 0.0, -40.0)
	var places: Variant = _session.get(&"places")
	if places is Dictionary and (places as Dictionary).has(&"town"):
		var town: Transform3D = (places as Dictionary)[&"town"]
		var fwd := -town.basis.z
		fwd.y = 0.0
		fwd = fwd.normalized()
		from = town.origin - fwd * 230.0
		to = town.origin + fwd * 100.0
	var dir := (to - from).normalized()
	var length := from.distance_to(to)
	var seconds := frames / 60.0
	var fly_speed := length / seconds
	probe.linear_velocity = dir * fly_speed
	var fly := {"t": 0.0}
	var place := func(t: float) -> void:
		var u := clampf(t / seconds, 0.0, 1.0)
		var p := from + dir * (length * u)
		var ground: float = (data as Object).call(&"ground_height", p.x, p.z)
		var alt := lerpf(62.0, 14.0, smoothstep(0.0, 1.0, u))
		probe.global_position = Vector3(p.x, ground + alt, p.z)
		var ahead := from + dir * (length * u + 120.0)
		var ground_ahead: float = (data as Object).call(&"ground_height", ahead.x, ahead.z)
		_look(probe.global_position, Vector3(ahead.x, ground_ahead + lerpf(6.0, 8.0, u), ahead.z), 62.0)
	place.call(0.0)
	(streamer as Node).set(&"target", probe)
	(streamer as Node).call(&"load_around_blocking", probe.global_position)
	await _settle_streaming()
	_stat_chunks = int(((streamer as Node).call(&"loaded_chunks") as Array).size())
	print("REEL_INFO oran flight: %.0f m at %.0f km/h, %d chunks loaded" % [length, fly_speed * 3.6, _stat_chunks])
	_frame_fn = func(_delta: float) -> void:
		if _in_clip:
			fly.t = float(fly.t) + 1.0 / 60.0
		place.call(float(fly.t))
	if _check:
		_frame_fn = Callable()
		_tick_fn = func(delta: float) -> void:
			if _in_clip:
				fly.t = float(fly.t) + delta
			place.call(float(fly.t))
	await _record(clip, frames)
	_tick_fn = Callable()
	_frame_fn = Callable()


# ------------------------------------------------------------- stage: park ---

func _open_park() -> bool:
	var packed := load("res://testbed/testbed.tscn") as PackedScene
	if packed == null:
		_problem("the stunt park scene is missing")
		return false
	_testbed = packed.instantiate()
	_root = _testbed
	add_child(_testbed)
	_bike = _testbed.get(&"bike") as EBikeBody3D
	if _bike == null:
		_problem("the stunt park has no bike (native extension missing?)")
		return false
	_scorer = _testbed.get(&"scorer")
	_handling = _testbed.get(&"handling")
	_rider = _testbed.get(&"rider")
	var input: Variant = _testbed.get(&"rider_input")
	if input is Node:
		(input as Node).set(&"enabled", false)
	_mute_chase_camera(_testbed.get(&"chase_camera"))
	_cam.far = 3000.0
	_cam.make_current()
	_bike.crashed.connect(_on_bike_crashed)
	if _handling != null:
		_handling.set(&"use_save", false)
	if _scorer != null:
		_scorer.set(&"autosave_on_bank", false)
	# The city maps have the session scoreboard through MapGameplay; the stunt park gets the same one.
	var layer := _testbed.get_node_or_null(^"StuntLayer")
	if layer != null and _scorer != null and _handling is HandlingControl:
		var board := ScoreboardHud.new()
		board.name = "ScoreboardHud"
		layer.add_child(board)
		board.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		board.bind_offline(_scorer, _handling as HandlingControl, "testbed")
	_tidy_hud(_testbed)
	return true


func _stage_park(clips: Dictionary) -> void:
	if not _open_park():
		await _fill(clips)
		return
	await _ticks(30)
	if clips.has("01_park_ride"):
		await _shot_park_ride("01_park_ride", int(clips["01_park_ride"]))
	if clips.has("02_wheelie"):
		await _shot_wheelie("02_wheelie", int(clips["02_wheelie"]), Vector3(-20.0, 0.0, 0.0), Vector3(0.0, 0.0, -1.0))
	if clips.has("03_grind"):
		await _shot_grind("03_grind", int(clips["03_grind"]), _testbed, _pick_rail(_testbed))
	if clips.has("04_jump"):
		await _shot_jump("04_jump", int(clips["04_jump"]), "backflip", true)
	if clips.has("05_park_spin"):
		await _shot_jump("05_park_spin", int(clips["05_park_spin"]), "spin360", true)
	if clips.has("06_park_flight"):
		await _shot_park_flight("06_park_flight", int(clips["06_park_flight"]))


func _shot_park_ride(clip: String, frames: int) -> void:
	_set_handling(false)
	var origin := Vector3(0.0, 0.0, 30.0)
	var dir := Vector3(0.0, 0.0, -1.0)
	var w := {"origin": origin, "dir": dir}
	var speed := 40.0 / 3.6
	await _launch(origin, dir, speed)
	_tick_fn = func(_delta: float) -> void:
		var v: float = _bike.get_telemetry().forward_speed
		_bike.set_input(_steer_straight(w), clampf((speed - v) * 0.35 + 0.08, 0.0, 0.7), 0.0, 0.0)
	_frame_fn = func(delta: float) -> void:
		_cam_follow(delta, Vector3(1.5, 1.7, 5.4), Vector3(0.2, 0.9, -8.0), 64.0, 6.0)
	await _ticks(60)
	await _record(clip, frames)
	_tick_fn = Callable()


func _shot_jump(clip: String, frames: int, stunt: String, arcade: bool) -> void:
	var pilot_script := load("res://tests/air_stunt_pilot.gd") as GDScript
	var jumps: Variant = _testbed.get(&"JUMPS")
	if pilot_script == null or not (jumps is Dictionary):
		_problem("%s: the stunt pilot or the jump line is missing" % clip)
		await _fill({clip: frames})
		return
	_use_apex()
	_set_handling(arcade)
	if _rider != null and _rider.has_method(&"is_ragdolled") and bool(_rider.call(&"is_ragdolled")):
		_rider.call(&"recover")
	var pilot: RefCounted = pilot_script.new()
	_scoring(false)                            # the pilot's first step teleports the bike to the run-up
	pilot.call(&"start", stunt, _bike, arcade, jumps)
	var jump: Dictionary = pilot.get(&"jump")
	var lip: Vector3 = jump.lip
	var end: Vector3 = jump.end
	var state := {"done": false}
	_tick_fn = func(delta: float) -> void:
		if not bool(state.done):
			state.done = bool(pilot.call(&"tick", delta))
		else:
			_bike.set_input(0.0, 0.0, 0.2, 0.2)
		if _in_clip:
			_stat_air = maxf(_stat_air, float(pilot.get(&"_air")))
			_stat_flip = maxf(_stat_flip, absf(rad_to_deg(float(pilot.get(&"_flip" if stunt != "spin360" else &"_spin")))))
	# A crane beside the landing that follows the bike with a long lens.
	var top := maxf(float(jump.lip_height), float(jump.landing_height))
	var crane := Vector3(lip.x + 13.0, top * 0.5 + 1.6, (lip.z + end.z) * 0.5 + 3.0)
	_frame_fn = func(_delta: float) -> void:
		var p := _bike_xf().origin
		var d := crane.distance_to(p)
		_look(crane, p + Vector3(0.0, 0.25, 0.0), clampf(rad_to_deg(2.0 * atan(5.2 / maxf(d, 1.0))), 22.0, 62.0))
	# The clip starts 2 s before the lip: run-up, flight, landing and a short roll-out.
	var guard := 0
	var scored := false
	while guard < 120 * 30:
		await get_tree().physics_frame
		guard += 1
		if not scored and int(pilot.get(&"_step")) >= 1:
			scored = true
			_scoring(true)
		var vz := maxf(-_bike.linear_velocity.z, 1.0)
		if int(pilot.get(&"_step")) >= 1 and (_bike.global_position.z - lip.z) / vz < 2.0:
			break
	await _record(clip, frames)
	_tick_fn = Callable()
	var result: Dictionary = pilot.get(&"result")
	print("REEL_INFO %s: %s air %.2f s, rotation %.0f deg, result %s" % [clip, stunt, _stat_air, _stat_flip, result])


func _shot_park_flight(clip: String, frames: int) -> void:
	# A pass along the jump line while the bike takes the medium jump.
	var pilot_script := load("res://tests/air_stunt_pilot.gd") as GDScript
	var jumps: Variant = _testbed.get(&"JUMPS")
	_hide_all_hud(_testbed)
	_caption_layer.visible = true
	var state := {"done": true, "t": 0.0}
	var pilot: RefCounted = null
	if pilot_script != null and jumps is Dictionary:
		_use_apex()
		_set_handling(true)
		pilot = pilot_script.new()
		pilot.call(&"start", "jump", _bike, true, jumps)
		state.done = false
	_tick_fn = func(delta: float) -> void:
		if pilot != null and not bool(state.done):
			state.done = bool(pilot.call(&"tick", delta))
		else:
			_bike.set_input(0.0, 0.0, 0.2, 0.2)
		if _in_clip:
			state.t = float(state.t) + delta
	var seconds := frames / 60.0
	_frame_fn = func(_delta: float) -> void:
		var u := clampf(float(state.t) / seconds, 0.0, 1.0)
		var from := Vector3(-150.0, 30.0, 80.0).lerp(Vector3(-178.0, 9.0, -70.0), smoothstep(0.0, 1.0, u))
		_look(from, Vector3(-222.0, 2.0, lerpf(20.0, -60.0, u)), 58.0)
	await _ticks(int(2.4 * 120.0))
	await _record(clip, frames)
	_tick_fn = Callable()

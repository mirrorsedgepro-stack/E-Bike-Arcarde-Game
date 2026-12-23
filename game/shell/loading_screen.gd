class_name LoadingScreen
extends CanvasLayer
## Full-screen loading screen with a progress bar, kept on the scene tree's
## root while the scene underneath is replaced by the map launcher.
##
##   0 - 30 %   the map scene and its scripts, loaded on a thread (real progress)
##   30 %       "Building the world" - the map builds itself inside one blocking
##              _ready(), so the bar can only move when the map reports progress:
##   30 - 100 % a streamed map (Oran Park) reports its chunk loading through
##              ChunkStreamer.load_progress; the bar follows it and the frame is
##              redrawn from inside the load (as the map's own bar always did)
##   done       the map is in the tree and three frames were drawn: fade out.
##
## Started by Shell.launch_map(); frees itself.

signal finished

enum { IDLE, PRELOAD, HANDOVER, BUILDING, FADING }

const PRELOAD_SHARE := 0.30
const TIMEOUT_S := 90.0
const TIPS: PackedStringArray = [
	"Lean back and roll the throttle on to lift the front wheel.",
	"Hold the stunt modifier in the air for tricks; land straight to bank the combo.",
	"A safehouse ends a pursuit - if nobody saw you ride in.",
	"Press M for the map. G opens the garage, H switches Realistic / Arcade.",
	"Rails glow when the rail highlight is on (Settings, Gameplay).",
]

var state := IDLE
var progress := 0.0
var map_id := ""
## Seconds from start() to the map being ready (tests, tuning).
var elapsed := 0.0

var _def: MapDef
var _bar: ProgressBar
var _status: Label
var _root: Control
var _frames := 0
var _hold: Resource
var _last_draw_ms := 0
var _stream_seen := false
var _old_session := 0


func _init() -> void:
	layer = 100
	process_mode = Node.PROCESS_MODE_ALWAYS


func start(def: MapDef, env: String = "") -> void:
	_def = def
	map_id = String(def.id)
	_build(def, env)
	state = PRELOAD
	_frames = 0
	if ResourceLoader.exists(def.scene_path):
		ResourceLoader.load_threaded_request(def.scene_path)
	get_tree().node_added.connect(_on_node_added)
	RenderingServer.frame_post_draw.connect(_on_frame_drawn)
	MouseCapture.watch_menu(self, func() -> bool: return state != IDLE)


func _build(def: MapDef, env: String) -> void:
	_root = Control.new()
	_root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_root.mouse_filter = Control.MOUSE_FILTER_STOP
	add_child(_root)
	var bg := ColorRect.new()
	bg.color = ShellTheme.COL_BG
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_root.add_child(bg)
	var col := VBoxContainer.new()
	col.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	col.offset_left = 140
	col.offset_right = -140
	col.offset_top = 120
	col.offset_bottom = -110
	col.add_theme_constant_override(&"separation", 14)
	_root.add_child(col)
	col.add_child(ShellTheme.label("LOADING", ShellTheme.FONT_BODY, ShellTheme.COL_FOCUS))
	col.add_child(ShellTheme.label(def.title, ShellTheme.FONT_TITLE))
	var sub := def.description
	if not env.is_empty():
		sub += "   -   " + Shell.ENVIRONMENT_TITLES[maxi(Shell.ENVIRONMENTS.find(env), 0)]
	var desc := ShellTheme.label(sub, ShellTheme.FONT_ROW, ShellTheme.COL_DIM)
	desc.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(desc)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(spacer)
	var tip := ShellTheme.label("TIP   " + TIPS[absi(hash(map_id) + int(Time.get_unix_time_from_system())) % TIPS.size()],
			ShellTheme.FONT_BODY, ShellTheme.COL_DIM)
	tip.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(tip)
	_status = ShellTheme.label("Loading the map...", ShellTheme.FONT_BODY)
	col.add_child(_status)
	_bar = ProgressBar.new()
	_bar.custom_minimum_size = Vector2(0, 22)
	_bar.show_percentage = false
	_bar.max_value = 1.0
	_bar.step = 0.0
	_bar.add_theme_stylebox_override(&"background", ShellTheme.box(ShellTheme.COL_ROW, 6, 0))
	_bar.add_theme_stylebox_override(&"fill", ShellTheme.box(ShellTheme.COL_FOCUS, 6, 0))
	col.add_child(_bar)


func _set_progress(p: float, text: String = "") -> void:
	progress = clampf(maxf(p, progress), 0.0, 1.0)
	if _bar != null:
		_bar.value = progress
	if not text.is_empty() and _status != null:
		_status.text = text


func _process(delta: float) -> void:
	if state == IDLE:
		return
	elapsed += delta
	match state:
		PRELOAD:
			var p: Array = []
			var st := ResourceLoader.load_threaded_get_status(_def.scene_path, p) if ResourceLoader.exists(_def.scene_path) else ResourceLoader.THREAD_LOAD_FAILED
			if st == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
				_set_progress(float(p[0]) * PRELOAD_SHARE if not p.is_empty() else 0.0)
			else:
				if st == ResourceLoader.THREAD_LOAD_LOADED:
					_hold = ResourceLoader.load_threaded_get(_def.scene_path)   # keeps it cached for the launcher
				_set_progress(PRELOAD_SHARE, "Building the world...")
				state = HANDOVER
				_frames = 0
		HANDOVER:
			# Two drawn frames so "Building the world" is on screen before the blocking build.
			_frames += 1
			if _frames >= 2:
				state = BUILDING
				_frames = 0
				var old := get_tree().get_first_node_in_group(&"map_session")
				_old_session = old.get_instance_id() if old != null else 0
				get_tree().change_scene_to_file(Shell.LAUNCHER_SCENE)
		BUILDING:
			var session := get_tree().get_first_node_in_group(&"map_session")
			if session != null and session.get_instance_id() != _old_session:
				_frames += 1
				if _frames >= 3:
					_set_progress(1.0, "Ready")
					state = FADING
					_frames = 0
			elif elapsed > TIMEOUT_S:
				_finish()
		FADING:
			_root.modulate.a = maxf(_root.modulate.a - delta / 0.25, 0.0)
			if _root.modulate.a <= 0.0:
				_finish()


func _finish() -> void:
	state = IDLE
	_hold = null
	finished.emit()
	queue_free()


# A streamed map reports its blocking chunk load: follow it.
func _on_node_added(node: Node) -> void:
	if state == BUILDING and node.has_signal(&"load_progress") and not node.is_connected(&"load_progress", _on_stream_progress):
		node.connect(&"load_progress", _on_stream_progress)


func _on_stream_progress(done: int, total: int) -> void:
	if state != BUILDING:
		return
	_stream_seen = true
	_set_progress(PRELOAD_SHARE + (1.0 - PRELOAD_SHARE) * float(done) / maxf(float(total), 1.0), "Streaming the world in...")
	# The map redraws from inside its load when it shows its own bar; when it
	# does not, keep this one moving (at most 20 frames a second).
	var now := Time.get_ticks_msec()
	if now - _last_draw_ms >= 50 and is_inside_tree():
		RenderingServer.force_draw(false)


func _on_frame_drawn() -> void:
	_last_draw_ms = Time.get_ticks_msec()

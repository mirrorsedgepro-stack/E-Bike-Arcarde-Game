extends Node
## Autoload `GameSettings`: the player's machine settings (graphics, window,
## audio, HUD toggles, first-run flag), stored in SaveGame's GLOBAL store
## (user://saves/global.json, section "settings") so every save slot shares
## them, and applied at start.
##
##   GameSettings.set_value("quality", "balanced")     # stores + applies
##   GameSettings.get_value("hud_minimap")
##
## Two settings are the rider's own and stay where their systems keep them, in
## the active SLOT's "settings" section: the handling mode (HandlingMode) and
## the rail highlight (GrindSettings). handling() / set_handling() and
## rail_highlight() / set_rail_highlight() are the menu's way to them.
##
## Graphics go through the Quality autoload (Quality.apply); this node only
## chooses the preset and adds the resolution scale / upscaler on top.
## `--quality=` / `--scale=` on the command line win over the stored values.

signal changed(key: String)

const SECTION := "settings"
## Menu order: by quality, lowest first. Quality.Preset values are NOT in this
## order (MINI_PC_LOW was appended as 3): QUALITY_PRESETS maps id -> preset.
const QUALITY_IDS: PackedStringArray = ["low", "minipc", "balanced", "high"]
const QUALITY_TITLES: PackedStringArray = ["Low", "Mini PC", "Balanced", "High"]
const QUALITY_PRESETS := {"low": 3, "minipc": 0, "balanced": 1, "high": 2}
## Frame caps offered by the menu (0 = no cap).
const FRAME_CAPS: PackedInt32Array = [0, 30, 45, 60, 75, 90, 120, 144]
const UPSCALERS: PackedStringArray = ["auto", "fsr", "bilinear"]
const UPSCALER_TITLES: PackedStringArray = ["Preset default", "FSR 1 (sharp)", "Bilinear (soft)"]
const BUS_SFX := &"SFX"
const BUS_MUSIC := &"Music"
const BUS_AMBIENCE := &"Ambience"
## Volume setting -> mixer bus (res://default_bus_layout.tres).
const VOLUME_BUSES := {"master_volume": &"Master", "sfx_volume": &"SFX", "ambience_volume": &"Ambience", "music_volume": &"Music"}
const HUD_KEYS: PackedStringArray = ["hud_speedo", "hud_stunts", "hud_scoreboard", "hud_minimap", "hud_prompts", "hud_hints", "hud_telemetry"]

const DEFAULTS := {
	"quality": "minipc",
	"render_scale": 0,          # percent 50..100; 0 = what the preset uses
	"upscaler": "auto",
	"vsync": true,
	"frame_cap": 0,             # frames per second, one of FRAME_CAPS; 0 = no cap
	"fullscreen": false,
	"master_volume": 100,       # percent
	"sfx_volume": 100,
	"ambience_volume": 100,
	"music_volume": 80,
	"vibration": 60,            # percent, controller rumble strength; 0 = off (HapticsGate)
	"road_vibration": 0,        # percent, continuous road texture and motor hum in the pad; 0 = events only
	"hud_speedo": true,
	"hud_stunts": true,
	"hud_scoreboard": true,
	"hud_minimap": true,
	"hud_prompts": true,        # the row of button prompts when a ride starts
	"hud_hints": true,          # contextual how-to hints while riding (RideHints)
	"hud_telemetry": false,     # engineering readout: volts, temperatures, per-wheel bars, frame rate
	"hud_name_tags": true,      # name / level / title over other players (NetWorldView)
	"first_run_done": false,
	"tutorial_done": false,     # the riding tutorial was finished or skipped once
	"player_name": "",          # LAN name typed in the main menu's server browser
	"default_handling": "",     # HandlingMode id chosen on the first-run screen: what a slot without its own choice rides in
}

## False (headless): window mode and v-sync are left alone.
var apply_window := true
var _ride_host: WeakRef
var _cli_quality := false
var _cli_scale := false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	apply_window = DisplayServer.get_name() != "headless"
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--quality="):
			_cli_quality = true
		elif arg.begins_with("--scale="):
			_cli_scale = true
	ensure_buses()
	var save := _save()
	if save != null:
		save.connect(&"loaded", _on_slot_loaded)
		_seed_slot_handling()                # the active slot was read before this autoload was ready
	get_tree().node_added.connect(_on_node_added)
	apply_all()


# ------------------------------------------------------------------ store ---

func _save() -> Node:
	return get_node_or_null(^"/root/SaveGame")


func _section() -> Dictionary:
	var save := _save()
	return save.call(&"get_global", SECTION) if save != null and save.has_method(&"get_global") else {}


func get_value(key: String) -> Variant:
	if not DEFAULTS.has(key):
		return null
	return clean_value(key, _section().get(key, DEFAULTS[key]))


## Stores `value` (cleaned), saves, applies what it controls and emits `changed`.
func set_value(key: String, value: Variant) -> void:
	if not DEFAULTS.has(key):
		return
	var clean: Variant = clean_value(key, value)
	if _section().has(key) and get_value(key) == clean and typeof(_section()[key]) == typeof(clean):
		return
	_section()[key] = clean
	var save := _save()
	if save != null and save.has_method(&"mark_global_dirty"):
		save.call(&"mark_global_dirty")
		save.call(&"save_global")
	_apply_key(key)
	changed.emit(key)


## A value of the right type and range for `key` (anything else = the default).
static func clean_value(key: String, value: Variant) -> Variant:
	var d: Variant = DEFAULTS.get(key)
	match key:
		"quality":
			return str(value) if QUALITY_IDS.has(str(value)) else d
		"default_handling":
			return str(value) if HandlingMode.IDS.has(str(value)) else d
		"upscaler":
			return str(value) if UPSCALERS.has(str(value)) else d
		"render_scale":
			var s := int(value) if (value is int or value is float) else 0
			return 0 if s <= 0 else clampi(s, 50, 100)
		"master_volume", "sfx_volume", "music_volume", "ambience_volume", "vibration", "road_vibration":
			return clampi(int(value), 0, 100) if (value is int or value is float) else d
		"frame_cap":
			return int(value) if (value is int or value is float) and FRAME_CAPS.has(int(value)) else d
	if d is bool:
		return value if value is bool else d
	if d is String:
		return str(value).strip_edges().left(24)
	return value


func reset_to_defaults() -> void:
	for key: String in DEFAULTS:
		if key != "first_run_done" and key != "tutorial_done" and key != "player_name" and key != "default_handling":
			set_value(key, DEFAULTS[key])


# --------------------------------------------------- rider (slot) settings ---

func handling() -> int:
	var control := _handling_control()
	return control.mode if control != null else HandlingMode.load_saved(_save())


func set_handling(mode: int) -> void:
	if not HandlingMode.is_valid(mode):
		return
	var control := _handling_control()
	if control != null and control.managed:
		control.set_mode(mode, false)        # stores it too
	else:
		HandlingMode.store(_save(), mode)
	changed.emit("handling")


## The first-run choice. It is the player's default: the active slot rides in
## it from now on, and so does every slot that has no handling choice of its
## own yet (see _seed_slot_handling). A slot that was never ridden is not
## written to disk for it.
func set_default_handling(mode: int) -> void:
	if not HandlingMode.is_valid(mode):
		return
	set_value("default_handling", HandlingMode.IDS[mode])
	var save := _save()
	var in_use: bool = save != null and save.has_method(&"slot_exists") and bool(save.call(&"slot_exists", int(save.get(&"slot"))))
	if in_use or _handling_control() != null:
		set_handling(mode)
		return
	if save != null and save.has_method(&"get_section"):
		(save.call(&"get_section", HandlingMode.SAVE_SECTION) as Dictionary)[HandlingMode.SAVE_KEY] = HandlingMode.IDS[mode]
	changed.emit("handling")


## A slot without a handling choice of its own takes the first-run choice
## (it used to fall back to Realistic whatever the player had picked). Held in
## memory; it reaches the disk with the slot's first real save.
func _seed_slot_handling() -> void:
	var id := str(get_value("default_handling"))
	var save := _save()
	if id.is_empty() or save == null or not save.has_method(&"get_section"):
		return
	var section: Dictionary = save.call(&"get_section", HandlingMode.SAVE_SECTION)
	if str(section.get(HandlingMode.SAVE_KEY, "")).is_empty():
		section[HandlingMode.SAVE_KEY] = id


func rail_highlight() -> String:
	return GrindSettings.rail_highlight()


func set_rail_highlight(value: String) -> void:
	GrindSettings.set_rail_highlight(value)
	changed.emit("rail_highlight")


func _handling_control() -> HandlingControl:
	return get_tree().get_first_node_in_group(HandlingControl.GROUP) as HandlingControl


func _on_slot_loaded() -> void:
	GrindSettings.reload()                   # its cached choice belongs to the previous slot
	_seed_slot_handling()


# ------------------------------------------------------------------ apply ---

func apply_all() -> void:
	apply_graphics()
	apply_audio()
	apply_hud()


func _apply_key(key: String) -> void:
	match key:
		"quality", "render_scale", "upscaler", "vsync", "fullscreen", "frame_cap":
			apply_graphics()
		"master_volume", "sfx_volume", "music_volume", "ambience_volume":
			apply_audio()
		_:
			if HUD_KEYS.has(key):
				apply_hud()


## The stored quality as a Quality.Preset value (not a menu row).
func quality_preset() -> int:
	return int(QUALITY_PRESETS.get(str(get_value("quality")), 0))


## The stored quality as a row of QUALITY_IDS / QUALITY_TITLES.
func quality_index() -> int:
	return maxi(QUALITY_IDS.find(str(get_value("quality"))), 0)


func apply_graphics() -> void:
	var quality := get_node_or_null(^"/root/Quality")
	var vp := get_viewport()
	if quality != null:
		var preset := int(quality.get(&"current")) if _cli_quality else quality_preset()
		var scale := int(get_value("render_scale"))
		if _cli_scale:
			quality.call(&"apply", preset, vp.scaling_3d_scale)
		else:
			quality.call(&"apply", preset, scale / 100.0 if scale > 0 else -1.0)
		match str(get_value("upscaler")):
			"fsr":
				vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR
			"bilinear":
				vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
		# Maps with their own quality rows (draw distances, shadow range).
		for node: Node in get_tree().get_nodes_in_group(&"map_session"):
			if node.has_method(&"apply_quality"):
				node.call(&"apply_quality", preset)
	if not apply_window:
		return
	# `--max-fps` / `--disable-vsync` / `--fixed-fps` (benchmarks, recordings) win over the stored values.
	var engine_args := OS.get_cmdline_args()
	if not engine_args.has("--max-fps") and not engine_args.has("--fixed-fps"):
		Engine.max_fps = int(get_value("frame_cap"))
	var want_vsync := DisplayServer.VSYNC_ENABLED if bool(get_value("vsync")) else DisplayServer.VSYNC_DISABLED
	if not engine_args.has("--disable-vsync") and DisplayServer.window_get_vsync_mode() != want_vsync:
		DisplayServer.window_set_vsync_mode(want_vsync)
	var is_full := DisplayServer.window_get_mode() in [DisplayServer.WINDOW_MODE_FULLSCREEN, DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN]
	if bool(get_value("fullscreen")) != is_full:
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN if bool(get_value("fullscreen")) else DisplayServer.WINDOW_MODE_WINDOWED)


## The render scale in effect, percent (after preset / override).
func effective_scale() -> int:
	return roundi(get_viewport().scaling_3d_scale * 100.0)


## Creates whichever of the Music / SFX / Ambience buses the loaded bus layout
## does not have (normally none: res://default_bus_layout.tres has them all).
func ensure_buses() -> void:
	AudioBuses.ensure()


func apply_audio() -> void:
	ensure_buses()
	for key: String in VOLUME_BUSES:
		_set_bus(VOLUME_BUSES[key], int(get_value(key)))


static func volume_db(percent: int) -> float:
	return linear_to_db(clampf(percent / 100.0, 0.0001, 1.0))


func _set_bus(bus: StringName, percent: int) -> void:
	var i := AudioServer.get_bus_index(bus)
	if i < 0:
		return
	AudioServer.set_bus_mute(i, percent <= 0)
	AudioServer.set_bus_volume_db(i, volume_db(percent))


# The game's sound players were written before there were buses: everything
# that would play on Master is an effect, so it is routed to SFX as it enters
# the tree (a player that names another bus keeps it).
func _on_node_added(node: Node) -> void:
	if node is AudioStreamPlayer or node is AudioStreamPlayer3D or node is AudioStreamPlayer2D:
		if node.get(&"bus") == &"Master":
			node.set(&"bus", BUS_SFX)


# -------------------------------------------------------------------- HUD ---

## The riding scene's host (MapGameplay or VenueScene): its HUD parts follow
## the hud_* toggles from now on.
func register_ride(host: Node) -> void:
	_ride_host = weakref(host)
	apply_hud()


func apply_hud() -> void:
	var host: Node = _ride_host.get_ref() if _ride_host != null else null
	if host == null or not is_instance_valid(host):
		return
	var session: Node = host.get(&"session") if host.get(&"session") is Node else host
	_show(session.get(&"hud"), bool(get_value("hud_speedo")))
	var bike_hud: Variant = session.get(&"hud")
	if bike_hud is Node and &"telemetry" in (bike_hud as Node):       # BikeHud, duck-typed: no UI class in this autoload
		(bike_hud as Node).set(&"telemetry", bool(get_value("hud_telemetry")))
	var hints: Variant = host.get_meta(&"ride_hints") if host.has_meta(&"ride_hints") else null
	if hints is Node:
		(hints as Node).set(&"enabled", bool(get_value("hud_hints")))
	_show(host.get(&"stunt_hud"), bool(get_value("hud_stunts")))
	_show(host.get(&"scoreboard"), bool(get_value("hud_scoreboard")))
	var ride_map: Variant = host.get_meta(&"ride_map") if host.has_meta(&"ride_map") else null
	if ride_map is Node and (ride_map as Node).has_method(&"set_mini_enabled"):
		(ride_map as Node).call(&"set_mini_enabled", bool(get_value("hud_minimap")))
	var controls: Variant = host.get(&"ride_controls")
	if controls is RideControls:
		(controls as RideControls).ride_prompt_time = 9.0 if bool(get_value("hud_prompts")) else 0.0
		if not bool(get_value("hud_prompts")) and (controls as RideControls).mode == RideControls.RIDE and (controls as RideControls).prompts != null:
			(controls as RideControls).prompts.visible = false


static func _show(node: Variant, on: bool) -> void:
	if node is CanvasLayer:
		(node as CanvasLayer).visible = on
	elif node is CanvasItem:
		(node as CanvasItem).visible = on

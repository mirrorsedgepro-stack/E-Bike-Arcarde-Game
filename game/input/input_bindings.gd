class_name InputBindings
extends RefCounted
## Keyboard + mouse bindings and the control settings: the default table, the
## player's remaps, conflict detection and the JSON file.
##
## Single source of truth for the KB/M defaults: ACTIONS below. The [input]
## section of project.godot is generated from it (tools/gen_input_map.gd) and
## the InputDeviceManager autoload applies the player's saved remaps on top at
## start-up. Controller bindings are never touched here: `apply()` only
## replaces the InputEventKey / InputEventMouseButton events of an action.
##
## A binding is a string: "key:<name>" (physical key, OS.get_keycode_string
## names: "key:W", "key:Shift", "key:Space") or "mouse:<button index>"
## ("mouse:1" left, 2 right, 3 middle, 8 / 9 thumb buttons).
##
## File (user://input_bindings.json):
##   { "version": 1, "settings": { ... }, "bindings": { "throttle": ["key:W", "key:Up"], ... } }
## Unknown actions / settings / malformed entries are ignored; a file that does
## not parse (or is not an object) leaves the defaults in place.

signal changed

const VERSION := 1
const DEFAULT_PATH := "user://input_bindings.json"
const MAX_SLOTS := 2

## Contexts decide which actions may share a key:
##   ride      on the bike
##   stunt     stunt modifier held (any state), air = airborne, wheelie = front wheel up
##   builder   Spot Builder open (riding inputs are off)
##   global    always live
const CTX_RIDE := "ride"
const CTX_STUNT := "stunt"
const CTX_AIR := "air"
const CTX_WHEELIE := "wheelie"
const CTX_BUILDER := "builder"
const CTX_GLOBAL := "global"

const SETTING_DEFAULTS := {
	"steer_sensitivity": 1.0,      # 0.5 .. 2.0, scales the keyboard steering rise rate
	"throttle_ramp_scale": 1.0,    # 0.5 .. 2.0, >1 = faster throttle ramp
	"look_sensitivity": 1.0,       # 0.2 .. 3.0, mouse free-look / drone
	"invert_y": false,             # free-look, drone and mouse-balance pitch
	"mouse_balance": false,        # Pro Mouse-Balance mode
	"wheel_mode": "off",           # mouse wheel while riding: off | ceiling | power_map
	"pad_deadzone": 0.10,          # 0.02 .. 0.30, controller stick dead zone (PadAnalog)
	"pad_steer_sensitivity": 1.0,  # 0.5 .. 2.0, controller steering: > 1 = full lock before the stick's end
	"pad_steer_curve": 0.45,       # 0 .. 1, controller steering expo: 0 = linear, 1 = finest around the centre
	"camera_smoothing": 1.0,       # 0 .. 1.5, how far the chase camera hangs back / how softly it follows
	"camera_shake": 1.0,           # 0 .. 2, landing / kerb / crash shake and the air FOV kick; 0 = off
	"camera_fov": 66.0,            # 55 .. 90 deg, chase views at a standstill (it widens with speed)
}
## Range of each float setting (anything not listed: 0.5 .. 2.0).
const SETTING_RANGES := {
	"look_sensitivity": [0.2, 3.0], "pad_deadzone": [0.02, 0.30], "pad_steer_curve": [0.0, 1.0],
	"camera_smoothing": [0.0, 1.5], "camera_shake": [0.0, 2.0], "camera_fov": [55.0, 90.0],
}
const WHEEL_MODES: PackedStringArray = ["off", "ceiling", "power_map"]
const WHEEL_MODE_TITLES: PackedStringArray = ["Off", "Throttle ceiling 30-100 %", "Power map"]

## id, label, group (menu heading), ctx, keys (defaults), and for actions this
## module adds: pad ([["b", JOY_BUTTON_*]] / [["a", JOY_AXIS_*, sign]]).
## `mod_cut`: a riding input the stunt modifier switches off, so stunt-context
## actions may reuse its key (Q / E are whip, and leg-out with the modifier).
const ACTIONS: Array[Dictionary] = [
	{"id": &"throttle", "label": "Throttle", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:W", "key:Up"]},
	{"id": &"front_brake", "label": "Front brake", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:S", "key:Down"]},
	{"id": &"steer_left", "label": "Steer / lean left", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:A", "key:Left"]},
	{"id": &"steer_right", "label": "Steer / lean right", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:D", "key:Right"]},
	{"id": &"rear_brake", "label": "Rear brake (tap = feather)", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Space"]},
	{"id": &"body_back", "label": "Weight back / wheelie pull", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Shift"], "mod_cut": true},
	{"id": &"body_fore", "label": "Weight forward / tuck", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Ctrl"], "mod_cut": true},
	{"id": &"body_left", "label": "Whip / scrub left", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Q"], "mod_cut": true},
	{"id": &"body_right", "label": "Whip / scrub right", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:E"], "mod_cut": true},
	{"id": &"crouch", "label": "Jump / bunny hop / rail pop-off", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Alt", "mouse:3"], "mod_cut": true},
	{"id": &"power_map_up", "label": "Power map up", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:X"]},
	{"id": &"power_map_down", "label": "Power map down", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Z"]},
	{"id": &"power_map_cycle", "label": "Power map cycle", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Tab"], "pad": []},
	{"id": &"regen_up", "label": "Regen up", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:BracketRight"]},
	{"id": &"regen_down", "label": "Regen down", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:BracketLeft"]},
	{"id": &"reset_bike", "label": "Reset bike", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:R"]},
	{"id": &"reset_to_spawn", "label": "Back to spawn", "group": "Riding", "ctx": CTX_RIDE, "keys": ["key:Backspace"]},

	{"id": &"stunt_modifier", "label": "Stunt modifier (hold)", "group": "Stunts", "ctx": CTX_RIDE, "keys": ["key:F", "mouse:1"]},
	{"id": &"trick_one_footer", "label": "Air: One-Footer", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:1"]},
	{"id": &"trick_no_footer", "label": "Air: No-Footer", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:2"]},
	{"id": &"trick_nac_nac", "label": "Air: Nac-Nac", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:3"]},
	{"id": &"trick_superman", "label": "Air: Superman", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:4"]},
	{"id": &"trick_can_can", "label": "Air: Can-Can", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:5"]},
	{"id": &"trick_seat_grab", "label": "Air: Seat-Grab", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:6"]},
	{"id": &"trick_heel_clicker", "label": "Air: Heel Clicker", "group": "Stunts", "ctx": CTX_AIR, "keys": ["key:7"]},
	{"id": &"stance_foot_drag", "label": "Wheelie: Foot Drag", "group": "Stunts", "ctx": CTX_WHEELIE, "keys": ["key:1"], "pad": [["b", JOY_BUTTON_A]]},
	{"id": &"stance_knee_knock", "label": "Wheelie: Knee Knock / Hop", "group": "Stunts", "ctx": CTX_WHEELIE, "keys": ["key:2"], "pad": [["b", JOY_BUTTON_X]]},
	{"id": &"stance_side_saddle", "label": "Wheelie: Side Saddle", "group": "Stunts", "ctx": CTX_WHEELIE, "keys": ["key:3"], "pad": [["b", JOY_BUTTON_B]]},
	{"id": &"stance_seat_stander", "label": "Wheelie: Seat Stander", "group": "Stunts", "ctx": CTX_WHEELIE, "keys": ["key:4"], "pad": [["b", JOY_BUTTON_Y]]},
	{"id": &"leg_out_left", "label": "Leg out left (ground)", "group": "Stunts", "ctx": CTX_STUNT, "keys": ["key:Q"]},
	{"id": &"leg_out_right", "label": "Leg out right (ground)", "group": "Stunts", "ctx": CTX_STUNT, "keys": ["key:E"]},

	{"id": &"camera_cycle", "label": "Cycle camera", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:C"], "pad": [["b", JOY_BUTTON_Y]]},
	{"id": &"look_back", "label": "Look back", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:V"]},
	{"id": &"drone_cam", "label": "Photo / drone camera", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:P"], "pad": [["b", JOY_BUTTON_B]]},
	{"id": &"spot_builder", "label": "Spot Builder", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:B"], "pad": [["b", JOY_BUTTON_X]]},
	{"id": &"open_garage", "label": "Garage", "group": "Camera & tools", "ctx": CTX_RIDE, "keys": ["key:G"]},
	{"id": &"next_bike", "label": "Next bike", "group": "Camera & tools", "ctx": CTX_RIDE, "keys": ["key:N"]},
	{"id": &"toggle_handling", "label": "Handling: Realistic / Arcade", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:H"], "pad": []},
	{"id": &"net_menu", "label": "LAN servers", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:F2"], "pad": []},
	{"id": &"debug_overlay", "label": "Debug overlay", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:F3"]},
	{"id": &"toggle_map", "label": "Map", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:M"], "pad": []},
	{"id": &"venue_next_layout", "label": "Venue: next layout", "group": "Camera & tools", "ctx": CTX_RIDE, "keys": ["key:L"], "pad": []},
	{"id": &"venue_next_spawn", "label": "Venue: next start point", "group": "Camera & tools", "ctx": CTX_RIDE, "keys": ["key:O"], "pad": []},
	{"id": &"pause", "label": "Pause", "group": "Camera & tools", "ctx": CTX_GLOBAL, "keys": ["key:Escape"]},

	{"id": &"builder_place", "label": "Builder: place", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["mouse:1"], "pad": [["b", JOY_BUTTON_A]]},
	{"id": &"builder_delete", "label": "Builder: delete", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["mouse:2"], "pad": [["b", JOY_BUTTON_X]]},
	{"id": &"builder_slope_align", "label": "Builder: slope align", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["key:G"], "pad": [["b", JOY_BUTTON_Y]]},
	{"id": &"builder_next_piece", "label": "Builder: next piece", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["key:Tab"], "pad": [["b", JOY_BUTTON_DPAD_RIGHT]]},
	{"id": &"builder_prev_piece", "label": "Builder: previous piece", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["key:QuoteLeft"], "pad": [["b", JOY_BUTTON_DPAD_LEFT]]},
	{"id": &"builder_rotate_left", "label": "Builder: rotate left", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["key:Z"], "pad": [["b", JOY_BUTTON_LEFT_SHOULDER]]},
	{"id": &"builder_rotate_right", "label": "Builder: rotate right", "group": "Spot Builder", "ctx": CTX_BUILDER, "keys": ["key:X"], "pad": [["b", JOY_BUTTON_RIGHT_SHOULDER]]},
]

const MOUSE_NAMES := {1: "LMB", 2: "RMB", 3: "MMB", 8: "Mouse 4", 9: "Mouse 5"}
const KEY_SHORT := {
	"Escape": "Esc", "BracketLeft": "[", "BracketRight": "]", "Backspace": "Bksp",
	"Comma": ",", "Period": ".", "Slash": "/", "Semicolon": ";", "Apostrophe": "'",
	"Minus": "-", "Equal": "=", "QuoteLeft": "`", "BackSlash": "\\",
}

## action id (StringName) -> Array[String] of binding specs.
var bindings: Dictionary = {}
var settings: Dictionary = SETTING_DEFAULTS.duplicate()
## "ok" | "missing" | "corrupt" after load_file().
var load_status := "missing"

var _index: Dictionary = {}          # id -> ACTIONS entry
var _poll: Dictionary = {}           # id -> PackedInt32Array [kind, code, ...] (kbm_down cache)


func _init() -> void:
	for a: Dictionary in ACTIONS:
		_index[a.id] = a
	reset_to_defaults(false)


static func defaults() -> Dictionary:
	var d := {}
	for a: Dictionary in ACTIONS:
		d[a.id] = (a.keys as Array).duplicate()
	return d


func action_ids() -> Array[StringName]:
	var ids: Array[StringName] = []
	for a: Dictionary in ACTIONS:
		ids.append(a.id)
	return ids


func action_info(id: StringName) -> Dictionary:
	return _index.get(id, {})


func reset_to_defaults(emit := true) -> void:
	bindings = defaults()
	_poll.clear()
	if emit:
		changed.emit()


func reset_settings() -> void:
	settings = SETTING_DEFAULTS.duplicate()
	changed.emit()


func get_binding(id: StringName, slot: int) -> String:
	var list: Array = bindings.get(id, [])
	return str(list[slot]) if slot >= 0 and slot < list.size() else ""


## Sets (or with "" clears) one slot. Does not check conflicts: ask
## find_conflicts() first and decide.
func set_binding(id: StringName, slot: int, spec: String) -> void:
	if not _index.has(id) or slot < 0 or slot >= MAX_SLOTS:
		return
	var list: Array = (bindings.get(id, []) as Array).duplicate()
	if spec.is_empty():
		if slot < list.size():
			list.remove_at(slot)
	elif not is_valid_spec(spec):
		return
	elif list.has(spec):
		return
	elif slot < list.size():
		list[slot] = spec
	else:
		list.append(spec)
	bindings[id] = list
	_poll.clear()
	changed.emit()


## Removes `spec` from every action in `ids`.
func unbind(spec: String, ids: Array) -> void:
	for id: StringName in ids:
		var list: Array = (bindings.get(id, []) as Array).duplicate()
		list.erase(spec)
		bindings[id] = list
	_poll.clear()
	changed.emit()


func set_setting(key: String, value: Variant) -> void:
	if not SETTING_DEFAULTS.has(key):
		return
	settings[key] = _clean_setting(key, value)
	changed.emit()


## Actions (other than `id`) that already use `spec` in a context that
## overlaps with `id`'s.
func find_conflicts(id: StringName, spec: String) -> Array[StringName]:
	var found: Array[StringName] = []
	if not _index.has(id) or spec.is_empty():
		return found
	for other: StringName in bindings:
		if other == id or not _index.has(other):
			continue
		if (bindings[other] as Array).has(spec) and contexts_overlap(_index[id], _index[other]):
			found.append(other)
	return found


## Every conflicting pair in the current table: [[a, b, spec], ...].
func all_conflicts() -> Array:
	var pairs := []
	var ids := action_ids()
	for i in ids.size():
		for spec: String in bindings.get(ids[i], []):
			for j in range(i + 1, ids.size()):
				if (bindings.get(ids[j], []) as Array).has(spec) and contexts_overlap(_index[ids[i]], _index[ids[j]]):
					pairs.append([ids[i], ids[j], spec])
	return pairs


static func contexts_overlap(a: Dictionary, b: Dictionary) -> bool:
	var ca: String = a.ctx
	var cb: String = b.ctx
	if ca == cb:
		return true
	# The builder owns the keyboard while it is open; only truly global keys collide.
	if ca == CTX_BUILDER or cb == CTX_BUILDER:
		return ca == CTX_GLOBAL or cb == CTX_GLOBAL
	if ca == CTX_GLOBAL or cb == CTX_GLOBAL:
		return true
	var stunt_a := ca != CTX_RIDE
	var stunt_b := cb != CTX_RIDE
	if stunt_a and stunt_b:
		# air and wheelie never happen together; "stunt" overlaps both.
		return ca == CTX_STUNT or cb == CTX_STUNT
	# One riding action, one stunt action: fine only if the modifier cuts the riding one.
	var ride: Dictionary = b if stunt_a else a
	return not bool(ride.get("mod_cut", false))


# ---------------------------------------------------------------- InputMap ---

## Writes the table into the InputMap: creates missing actions (with their
## pad defaults) and replaces the key / mouse-button events of each one.
func apply() -> void:
	for a: Dictionary in ACTIONS:
		var id: StringName = a.id
		if not InputMap.has_action(id):
			InputMap.add_action(id, 0.1)
			for ev: InputEvent in pad_events(a):
				InputMap.action_add_event(id, ev)
		for ev: InputEvent in InputMap.action_get_events(id):
			if ev is InputEventKey or ev is InputEventMouseButton:
				InputMap.action_erase_event(id, ev)
		for spec: String in bindings.get(id, []):
			var ev := spec_to_event(spec)
			if ev != null:
				InputMap.action_add_event(id, ev)
	_poll.clear()


static func pad_events(a: Dictionary) -> Array[InputEvent]:
	var events: Array[InputEvent] = []
	for p: Array in a.get("pad", []):
		if str(p[0]) == "b":
			var b := InputEventJoypadButton.new()
			b.device = -1
			b.button_index = int(p[1]) as JoyButton
			events.append(b)
		else:
			var m := InputEventJoypadMotion.new()
			m.device = -1
			m.axis = int(p[1]) as JoyAxis
			m.axis_value = float(p[2])
			events.append(m)
	return events


## True while a key / mouse button bound to `id` is physically down
## (keyboard and mouse only - controller state never counts).
func kbm_down(id: StringName) -> bool:
	var codes: PackedInt32Array
	if _poll.has(id):
		codes = _poll[id]
	else:
		codes = PackedInt32Array()
		for spec: String in bindings.get(id, []):
			var ev := spec_to_event(spec)
			if ev is InputEventKey:
				codes.append(0)
				codes.append((ev as InputEventKey).physical_keycode)
			elif ev is InputEventMouseButton:
				codes.append(1)
				codes.append((ev as InputEventMouseButton).button_index)
		_poll[id] = codes
	var i := 0
	while i < codes.size():
		if codes[i] == 0:
			if Input.is_physical_key_pressed(codes[i + 1] as Key):
				return true
		elif Input.is_mouse_button_pressed(codes[i + 1] as MouseButton):
			return true
		i += 2
	return false


# ------------------------------------------------------------------ specs ---

static func is_valid_spec(spec: String) -> bool:
	return spec_to_event(spec) != null


static func spec_to_event(spec: String) -> InputEvent:
	if spec.begins_with("key:"):
		var code := OS.find_keycode_from_string(spec.substr(4))
		if code == KEY_NONE or code == KEY_UNKNOWN:
			return null
		var k := InputEventKey.new()
		k.physical_keycode = code
		return k
	if spec.begins_with("mouse:"):
		var idx := spec.substr(6)
		if not idx.is_valid_int() or int(idx) < 1 or int(idx) > 9 or (int(idx) >= 4 and int(idx) <= 7):
			return null      # wheel "buttons" (4-7) are not bindable
		var m := InputEventMouseButton.new()
		m.button_index = int(idx) as MouseButton
		return m
	return null


## "" for events that cannot be bound (wheel, unknown keys, controller).
static func event_to_spec(event: InputEvent) -> String:
	if event is InputEventKey:
		var k := event as InputEventKey
		var code := k.physical_keycode if k.physical_keycode != KEY_NONE else k.keycode
		var name := OS.get_keycode_string(code)
		if name.is_empty() or OS.find_keycode_from_string(name) != code:
			return ""
		return "key:" + name
	if event is InputEventMouseButton:
		var spec := "mouse:%d" % (event as InputEventMouseButton).button_index
		return spec if is_valid_spec(spec) else ""
	return ""


## Short text for a glyph: "W", "Shift", "LMB".
static func spec_label(spec: String) -> String:
	if spec.begins_with("key:"):
		var name := spec.substr(4)
		return str(KEY_SHORT.get(name, name))
	if spec.begins_with("mouse:"):
		return str(MOUSE_NAMES.get(int(spec.substr(6)), "Mouse " + spec.substr(6)))
	return ""


# ------------------------------------------------------------------- file ---

func to_dict() -> Dictionary:
	var b := {}
	for id: StringName in bindings:
		b[String(id)] = (bindings[id] as Array).duplicate()
	return {"version": VERSION, "settings": settings.duplicate(), "bindings": b}


## Merges a parsed file over the defaults. False = not usable (defaults kept).
func from_variant(data: Variant) -> bool:
	if not (data is Dictionary):
		return false
	var d: Dictionary = data
	var fresh_bindings := defaults()
	var fresh_settings := SETTING_DEFAULTS.duplicate()
	var s: Variant = d.get("settings", {})
	if s is Dictionary:
		for key: Variant in s:
			if fresh_settings.has(str(key)):
				fresh_settings[str(key)] = _clean_setting(str(key), (s as Dictionary)[key])
	var b: Variant = d.get("bindings", {})
	if b is Dictionary:
		for key: Variant in b:
			var id := StringName(str(key))
			var list: Variant = (b as Dictionary)[key]
			if not _index.has(id) or not (list is Array):
				continue
			var clean: Array = []
			for spec: Variant in list:
				if spec is String and is_valid_spec(spec) and not clean.has(spec) and clean.size() < MAX_SLOTS:
					clean.append(spec)
			fresh_bindings[id] = clean
	bindings = fresh_bindings
	settings = fresh_settings
	_poll.clear()
	return true


func load_file(path: String = DEFAULT_PATH) -> String:
	reset_to_defaults(false)
	settings = SETTING_DEFAULTS.duplicate()
	if not FileAccess.file_exists(path):
		load_status = "missing"
		return load_status
	var text := FileAccess.get_file_as_string(path)
	var json := JSON.new()
	if json.parse(text) != OK or not from_variant(json.data):
		reset_to_defaults(false)
		settings = SETTING_DEFAULTS.duplicate()
		load_status = "corrupt"
	else:
		load_status = "ok"
	changed.emit()
	return load_status


func save_file(path: String = DEFAULT_PATH) -> bool:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(to_dict(), "\t"))
	f.close()
	return true


static func _clean_setting(key: String, value: Variant) -> Variant:
	var def: Variant = SETTING_DEFAULTS[key]
	if def is bool:
		return value if value is bool else def
	if def is float:
		if not (value is float or value is int):
			return def
		var v := float(value)
		if is_nan(v) or is_inf(v):
			return def
		var r: Array = SETTING_RANGES.get(key, [0.5, 2.0])
		return clampf(v, r[0], r[1])
	if key == "wheel_mode":
		return value if value is String and WHEEL_MODES.has(value) else def
	return def

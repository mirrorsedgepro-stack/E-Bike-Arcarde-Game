class_name HandlingControl
extends Node
## Applies the player's handling mode (HandlingMode: Realistic / Arcade) to the
## local bike and keeps the things that depend on it in step: the stunt
## scorer's `handling_mode` property (its scoring rules read it) and the HUD tag. One per gameplay scene (MapGameplay,
## VenueScene, Testbed add it); group `handling_control`.
##
##   var handling := HandlingControl.new()
##   add_child(handling)
##   handling.setup(bike, scorer, hud)       # applies the saved mode
##   handling.set_mode(HandlingMode.ARCADE)  # any time: applied at once, saved,
##                                           # the bike is NOT reset
##
## Keys: H toggles (pad: hold R3 and press Y). The garage menu and the join
## screen call set_mode(). `mode_changed` is what the net client listens to.
##
## The garage rebuilds the sim on a bike or part change but carries the assist
## section across (Garage.apply_to_bike); `reapply()` after a refit and a 1 Hz
## check cover anything else that resets the spec (raw preset switches).

signal mode_changed(mode: int)

const GROUP := &"handling_control"
const ACTION := &"toggle_handling"

var mode := HandlingMode.REALISTIC
var bike: Node
var scorer: Node
var hud: Node
## False: do not read or write the save (tests).
var use_save := true
## False: ignore the toggle key (a menu is open).
var input_enabled := true
## False after release(): a scripted scene owns the bike's assist settings.
var managed := true

var _check_t := 0.0


func _init() -> void:
	add_to_group(GROUP)
	process_mode = Node.PROCESS_MODE_ALWAYS


func _ready() -> void:
	if not InputMap.has_action(ACTION):
		# Runtime action: project.godot's [input] stays as generated.
		InputMap.add_action(ACTION)
		var k := InputEventKey.new()
		k.physical_keycode = KEY_H
		InputMap.action_add_event(ACTION, k)


## Binds the nodes (any may be null) and applies the saved mode.
func setup(p_bike: Node, p_scorer: Node = null, p_hud: Node = null) -> void:
	bike = p_bike
	scorer = p_scorer
	hud = p_hud
	if use_save:
		mode = HandlingMode.load_saved(_save())
	_apply()


## For scripted scenes (demo reel) that set the bike's assists themselves:
## nothing is applied, re-applied, saved or toggled from here any more. The
## bike is left as it is; a rebuilt bike has the native (Realistic) defaults.
func release() -> void:
	managed = false
	input_enabled = false
	mode = HandlingMode.REALISTIC
	if is_instance_valid(scorer) and &"handling_mode" in scorer:
		scorer.set(&"handling_mode", StringName(HandlingMode.IDS[mode]))
	if is_instance_valid(hud) and &"handling_tag" in hud:
		hud.set(&"handling_tag", "")


## Switches mode: applied to the running bike immediately (no reset), saved.
func set_mode(p_mode: int, announce: bool = true) -> void:
	if not managed:
		return
	p_mode = clampi(p_mode, 0, HandlingMode.COUNT - 1)
	var changed := p_mode != mode
	mode = p_mode
	_apply()
	if use_save:
		HandlingMode.store(_save(), mode)
	if changed:
		mode_changed.emit(mode)
		if announce and hud != null and &"message" in hud:
			var text := "HANDLING: %s" % HandlingMode.title(mode).to_upper()
			hud.set(&"message", text)
			get_tree().create_timer(1.6).timeout.connect(func() -> void:
				if is_instance_valid(hud) and str(hud.get(&"message")) == text:
					hud.set(&"message", ""))


func toggle() -> void:
	set_mode((mode + 1) % HandlingMode.COUNT)


## Call after the bike's sim was rebuilt (garage refit, preset change).
func reapply() -> void:
	_apply()


func _apply() -> void:
	if not managed:
		return
	if is_instance_valid(bike):
		HandlingMode.apply_to_bike(bike, mode)
	if is_instance_valid(scorer) and &"handling_mode" in scorer:
		scorer.set(&"handling_mode", StringName(HandlingMode.IDS[mode]))
	if is_instance_valid(hud) and &"handling_tag" in hud:
		hud.set(&"handling_tag", HandlingMode.title(mode).to_upper())


func _process(delta: float) -> void:
	_check_t -= delta
	if _check_t > 0.0:
		return
	_check_t = 1.0
	if is_instance_valid(bike) and not HandlingMode.bike_matches(bike, mode):
		_apply()


func _input(event: InputEvent) -> void:
	if not input_enabled or get_tree().paused:
		return
	# Pad: hold R3 (look back) and press Y, like the other R3 combos.
	if event is InputEventJoypadButton and event.pressed and event.button_index == JOY_BUTTON_Y \
			and Input.is_joy_button_pressed(event.device, JOY_BUTTON_RIGHT_STICK):
		get_viewport().set_input_as_handled()
		toggle()


func _unhandled_input(event: InputEvent) -> void:
	if input_enabled and not get_tree().paused and event.is_action_pressed(ACTION):
		get_viewport().set_input_as_handled()
		toggle()


func _save() -> Node:
	return get_node_or_null(^"/root/SaveGame") if is_inside_tree() else null

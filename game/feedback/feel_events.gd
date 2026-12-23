class_name FeelEvents
extends Node

## Game-side haptic events for the native EBikeFeedback node: the things the
## bike telemetry does not carry.
##
##   landing verdict (StuntDetector.landed)   stomped = short crisp tick,
##                                            clean = medium thump,
##                                            sketchy = long heavy double hit
##   grind (GrindController.get_grind_state)  continuous layer, rougher and
##                                            heavier with the rail material's
##                                            friction, lighter on waxed pegs
##   rail kink (GrindController.kink_crossed) knock scaled by the angle
##
## Kerb strikes, the scrape bar, bottom-outs and the raw touchdown thump come
## from the telemetry inside the native mixer (native/feedback) and need no
## wiring. Add one of these next to the EBikeFeedback node; it finds the
## scorer / detector and the grind controller by itself and keeps looking
## until they exist. Without the native node it does nothing.
##
## Tuning: the constants below (all strengths 0..1, times in seconds).

const LAND_STOMPED := Vector3(0.25, 0.70, 0.05)    # low, high, decay
const LAND_CLEAN := Vector3(0.45, 0.35, 0.10)
const LAND_SKETCHY := Vector3(0.85, 0.55, 0.22)
const SKETCHY_ECHO_DELAY := 0.14                    # s: the second, lighter hit of a sketchy landing
const SKETCHY_ECHO := Vector3(0.50, 0.30, 0.12)
const GRIND_SPEED_FULL := 12.0                      # m/s at which the grind layer is at full level
const GRIND_LEVEL_MIN := 0.35
const GRIND_FRICTION_SMOOTH := 0.05                 # friction that reads as roughness 0 (waxed steel)
const GRIND_FRICTION_ROUGH := 0.22                  # ... and as roughness 1 (concrete)
const KINK_PULSE := Vector3(0.55, 0.80, 0.06)       # at 30 deg and more

var feedback: Node
var detector: Object
var grind: Node

## Counters for tests and the debug overlay.
var landing_pulses := 0
var kink_pulses := 0
var grind_level := 0.0
var grind_roughness := 0.0

var _echo_t := -1.0
var _search_t := 0.0


func _ready() -> void:
	process_physics_priority = 50   # after the grind controller
	_find()


func _physics_process(delta: float) -> void:
	if feedback == null or detector == null or grind == null:
		_search_t -= delta
		if _search_t <= 0.0:
			_search_t = 0.5
			_find()
	if _echo_t >= 0.0:
		_echo_t -= delta
		if _echo_t < 0.0:
			_pulse(SKETCHY_ECHO)
	var level := 0.0
	var rough := 0.0
	if grind != null and is_instance_valid(grind):
		var st: Dictionary = grind.get_grind_state()
		if bool(st.get("grinding", false)):
			var speed := absf(float(st.get("speed", 0.0)))
			level = clampf(lerpf(GRIND_LEVEL_MIN, 1.0, speed / GRIND_SPEED_FULL), 0.0, 1.0) if speed > 0.3 else 0.0
			var mu := GrindMaterials.friction(st.get("material", GrindMaterials.STAINLESS))
			if "friction_multiplier" in grind:
				mu *= float(grind.get("friction_multiplier"))
			rough = clampf(inverse_lerp(GRIND_FRICTION_SMOOTH, GRIND_FRICTION_ROUGH, mu), 0.0, 1.0)
	if level != grind_level or rough != grind_roughness:
		grind_level = level
		grind_roughness = rough
		if feedback != null and is_instance_valid(feedback):
			feedback.call(&"set_grind", level, rough)


func _find() -> void:
	if feedback == null or not is_instance_valid(feedback):
		feedback = null
		var parent := get_parent()
		if parent != null:
			for child in parent.get_children():
				if child.is_class("EBikeFeedback") and child.has_method(&"pulse"):
					feedback = child
					break
	if detector == null or not is_instance_valid(detector):
		detector = null
		for node in get_tree().get_nodes_in_group(&"stunt_scorer"):
			var d: Variant = node.get("detector")
			if d is Object and (d as Object).has_signal(&"landed"):
				detector = d
				(d as Object).connect(&"landed", _on_landed)
				break
	if grind == null or not is_instance_valid(grind):
		grind = get_tree().get_first_node_in_group(GrindController.GROUP)
		if grind != null and grind.has_signal(&"kink_crossed"):
			grind.connect(&"kink_crossed", _on_kink)


func _on_landed(quality: int, detail: Dictionary) -> void:
	landing_pulses += 1
	match quality:
		StuntDetector.Landing.CLEAN:
			_pulse(LAND_STOMPED if bool(detail.get("stomped", false)) else LAND_CLEAN)
		StuntDetector.Landing.SKETCHY:
			_pulse(LAND_SKETCHY)
			_echo_t = SKETCHY_ECHO_DELAY
		_:
			pass   # a crash has its own hit in the native mixer


func _on_kink(angle: float) -> void:
	kink_pulses += 1
	var k := clampf(absf(angle) / deg_to_rad(30.0), 0.3, 1.0)
	_pulse(Vector3(KINK_PULSE.x * k, KINK_PULSE.y * k, KINK_PULSE.z))


func _pulse(p: Vector3) -> void:
	if feedback != null and is_instance_valid(feedback):
		feedback.call(&"pulse", p.x, p.y, p.z)

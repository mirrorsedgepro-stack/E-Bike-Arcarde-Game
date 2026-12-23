class_name EventPilot
extends Node
## Scripted rider that plays one event from the countdown to the result. It
## is what the medal targets were measured with (events/tools/event_measure)
## and what the ride tests use. Like a player it only starts the event and
## then feeds the bike's controls - with one exception that is named where it
## is used: a grind challenge sets the bike down on the rail (GRIND below).
##
##   var pilot := EventPilot.new()
##   host.add_child(pilot)
##   pilot.play(director, &"tokyo_sprint", 2)          # tier 1..4
##   await pilot.finished                              # result or {} on failure
##
## How each type is ridden:
##   TIME_TRIAL     VenueAiRider on the venue layout, or on a line built from
##                  the event's route (corners rounded, 1 m stations).
##   DELIVERY       the same on the route's reference line. After a crash it
##                  waits RECOVER_S and uprights the bike where it lies.
##   STUNT_SESSION  by EventDef.reference["pilot"]:
##                    "wheelies" (default)  power wheelies held with throttle
##                                and rear brake along the start heading
##                    "foam"      (testbed) backflips off the foam ramp into
##                                the pit, again after every respawn
##                    "venue"     laps of the venue layout for the whole session
##   GRIND          the bike is set on the start of the spot's rail at
##                  GRIND_SPEED (the way tests/grind_world_test rides rails),
##                  slides it, and repeats while time is left. Not a ridden
##                  approach: hopping onto a rail is not scripted.

signal finished(result: Dictionary)

const RECOVER_S := 1.5
const GRIND_SPEED := 9.0
const GRIND_TRIES := 2
const WHEELIE_TARGET := deg_to_rad(58.0)
const STUCK_S := 3.0
## Street lines are kinked (junction corners of a few metres radius, lane
## changes) and Oran Park's streets slope: the two big bikes brake earlier and
## softer (they endo on 0.5 g downhill) and get STREET_THROTTLE of the twist
## grip (they spin up and low-side out of a walking-pace corner on all of it).
const STREET_HINTS := {"lat_g": [0.42, 0.45, 0.42, 0.42], "brake_g": [0.4, 0.45, 0.32, 0.28], "top": [40.0, 40.0, 32.0, 34.0]}
const STREET_THROTTLE: Array[float] = [1.0, 1.0, 0.75, 0.5]

var director: EventDirector
var bike: EBikeBody3D
var def: EventDef
var tier := 2
var result := {}
var failed_reason: StringName = &""
var done := false
## Times the line rider stood still for STUCK_S and was put back on its line.
var stucks := 0
## Statistics of the ride for reports and tests.
var crashes := 0
var recoveries := 0
var max_cross_track := 0.0
var top_speed := 0.0
var trace := false

var _ai: VenueAiRider
var _mode := &""
var _phase := 0
var _phase_t := 0.0
var _time := 0.0
var _phase_log: Array = []
var _prev_pitch := 0.0
var _down_t := -1.0
var _still_t := 0.0
var _heading := Vector3.FORWARD
var _line_origin := Vector3.ZERO
var _rail: GrindRailData
var _grind_tries := 0
var _grind_wait := 0.0
var _trace_t := 0.0


## Sets the bike to `p_tier`, starts the event and rides it. False when the
## event could not be started.
func play(p_director: EventDirector, event_id: StringName, p_tier: int = 2, set_tier: bool = true) -> bool:
	director = p_director
	bike = director.bike as EBikeBody3D
	def = EventCatalog.get_def(event_id)
	tier = clampi(p_tier, 1, 4)
	done = false
	result = {}
	failed_reason = &""
	if def == null or bike == null:
		return false
	process_physics_priority = -10         # controls are set before the bike steps
	if set_tier:
		apply_tier(bike, director.scorer, tier)
	if director.rider_input != null:
		director.rider_input.set(&"enabled", false)
	if not director.event_finished.is_connected(_on_finished):
		director.event_finished.connect(_on_finished)
		director.event_failed.connect(_on_failed)
	if bike.has_signal(&"crashed") and not bike.is_connected(&"crashed", _on_crashed):
		bike.connect(&"crashed", _on_crashed)
	if trace and director.scorer != null and not director.scorer.is_connected(&"stunt_scored", _trace_stunt):
		director.scorer.connect(&"stunt_scored", _trace_stunt)
	if not director.start_event(event_id):
		return false
	_setup()
	return true


func _trace_stunt(id: StringName, points: int, detail: Dictionary) -> void:
	print("  [%6.1f] stunt %s %d pts xp %.0f %s" % [_time, id, points, float(detail.get("xp", 0.0)),
			"air %.2f" % float(detail.get("air_time", 0.0)) if detail.has("air_time") else ""])


static func apply_tier(p_bike: EBikeBody3D, scorer: Node, p_tier: int) -> void:
	p_bike.preset = (p_tier - 1) as EBikeBody3D.Preset
	p_bike.rebuild()
	p_bike.power_map = EBikeBody3D.POWER_MAP_FULL
	if scorer != null and &"bike_tier_override" in scorer:
		scorer.set(&"bike_tier_override", p_tier)


## A VenueAiRider line from a street route: corners rounded, one point a metre,
## carried on 40 m past the end so the finish is crossed at speed.
static func layout_from_route(route: PackedVector3Array, half_width: float = 3.5, hints: Dictionary = STREET_HINTS) -> VenueInfo.Layout:
	var pts := route.duplicate()
	var closed := pts.size() >= 4 and pts[0].distance_to(pts[pts.size() - 1]) < 1.0
	if closed:
		pts.remove_at(pts.size() - 1)
		# start the ring in the middle of a straight so the rounding never meets the seam
		pts.append(pts[0].lerp(route[route.size() - 2], 0.5))
		pts.insert(0, pts[pts.size() - 1])
	elif pts.size() >= 2:
		var last := pts[pts.size() - 1]
		var dir := last - pts[pts.size() - 2]
		dir.y = 0.0
		if dir.length() > 0.01:
			pts.append(last + dir.normalized() * 40.0)
	for pass_i in 2:
		pts = _round_corners(pts, 4.0 if pass_i == 0 else 2.0)
	var layout := VenueInfo.Layout.new()
	layout.id = &"route"
	layout.closed = closed
	layout.line_step = 1.0
	var cum := PackedFloat32Array()
	cum.resize(pts.size())
	for i in range(1, pts.size()):
		cum[i] = cum[i - 1] + pts[i - 1].distance_to(pts[i])
	var total := cum[pts.size() - 1]
	var n := int(floor(total)) + (0 if closed else 1)
	layout.line.resize(n)
	layout.half_width.resize(n)
	for i in n:
		layout.line[i] = EventCourse.point_at(pts, cum, float(i))
		layout.half_width[i] = half_width
	layout.length = total
	layout.ai = hints.duplicate(true)
	if route.size() >= 2:
		layout.spawn = Transform3D(Basis.looking_at((route[1] - route[0]).normalized(), Vector3.UP), route[0])
	return layout


static func _round_corners(pts: PackedVector3Array, cut: float) -> PackedVector3Array:
	var n := pts.size()
	if n < 3:
		return pts
	var out := PackedVector3Array()
	out.append(pts[0])
	for i in range(1, n - 1):
		var a := pts[i - 1]
		var b := pts[i]
		var c := pts[i + 1]
		var la := a.distance_to(b)
		var lc := b.distance_to(c)
		var d := minf(cut, minf(la, lc) * 0.45)
		if d < 0.05 or (b - a).normalized().dot((c - b).normalized()) > 0.9995:
			out.append(b)
			continue
		var p0 := b + (a - b) / la * d
		var p1 := b + (c - b) / lc * d
		for k in 5:
			var t := k / 4.0
			out.append(p0.lerp(b, t).lerp(b.lerp(p1, t), t))
	out.append(pts[n - 1])
	return out


func _setup() -> void:
	_time = 0.0
	_phase = 0
	_phase_t = 0.0
	_down_t = -1.0
	_grind_tries = 0
	if _ai != null:
		_ai.queue_free()
		_ai = null
	var ground := director.start_ground(def)
	_heading = -ground.basis.z
	_line_origin = ground.origin
	var style := String(def.reference.get("pilot", ""))
	match def.type:
		EventDef.Type.TIME_TRIAL, EventDef.Type.DELIVERY:
			_mode = &"line"
			var layout := director._layout(def) if def.type == EventDef.Type.TIME_TRIAL else null
			var street := layout == null
			if street:
				layout = layout_from_route(def.route)
			_make_ai(layout)
			if street:
				_ai.max_throttle = STREET_THROTTLE[tier - 1]
		EventDef.Type.STUNT_SESSION:
			if style == "foam":
				_mode = &"foam"
			elif style == "venue" and director._layout(def) != null:
				_mode = &"line"
				_make_ai(director._layout(def))
			else:
				_mode = &"wheelies"
		EventDef.Type.GRIND:
			_mode = &"grind"
			_rail = null


func _make_ai(layout: VenueInfo.Layout) -> void:
	_ai = VenueAiRider.new()
	_ai.name = "PilotAi"
	_ai.process_physics_priority = -10
	add_child(_ai)
	_ai.setup(bike, layout, tier)
	_ai.enabled = false


func _on_finished(_def: EventDef, p_result: Dictionary) -> void:
	result = p_result
	_stop()


func _on_failed(_def: EventDef, reason: StringName) -> void:
	failed_reason = reason
	result = {}
	_stop()


func _stop() -> void:
	if done:
		return
	done = true
	if _ai != null:
		max_cross_track = _ai.max_cross_track
		_ai.enabled = false
	if is_instance_valid(bike):
		bike.set_input(0.0, 0.0, 0.3, 0.3, 0.0, 0.0, 0.0)
	finished.emit(result)


func _on_crashed(reason: int) -> void:
	if not done:
		crashes += 1
		_down_t = 0.0
		if trace and _mode == "wheelies":
			print("        last phases: %s" % [_phase_log])
		if trace:
			var t: Dictionary = bike.get_telemetry()
			print("  [%6.1f] CRASH reason %d in %s phase %d (%.1f s) pitch %.0f lean %.0f v %.1f" % [_time, reason, _mode, _phase, _phase_t,
					rad_to_deg(float(t.pitch_angle)), rad_to_deg(float(t.lean_angle)), float(t.forward_speed)])


func _physics_process(dt: float) -> void:
	if done or director == null or def == null or director.run == null:
		return
	var run := director.run
	if run.state == EventRun.State.COUNTDOWN:
		bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
		return
	if not run.is_running():
		return
	_time += dt
	var t: Dictionary = bike.get_telemetry()
	var speed: float = bike.linear_velocity.length()
	top_speed = maxf(top_speed, speed)
	if trace:
		_trace_t -= dt
		if _trace_t <= 0.0:
			_trace_t = 1.0
			print("  [%6.1f] %s v %.1f pos %s gate %d score %.0f pend %.0f%s" % [_time, _mode, speed, bike.global_position.snapped(Vector3.ONE * 0.1),
					run.next_gate, run.score, run.pending, " xt %+.1f s %.0f" % [_ai.cross_track, _ai.s] if _ai != null else ""])
	# Down: wait, then stand the bike up where it is (what the reset key does).
	if _down_t >= 0.0 or bool(t.get("crashed", false)):
		if _ai != null:
			_ai.enabled = false
		_down_t = maxf(_down_t, 0.0) + dt
		bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
		if _down_t >= RECOVER_S:
			_down_t = -1.0
			recoveries += 1
			_upright()
			_phase = 0
			_phase_t = 0.0
		return
	match _mode:
		&"line":
			_ai.enabled = true
			# Stopped against a kerb or a wall off the line: back onto the line
			# where it is, facing along it (a player backs out and carries on).
			_still_t = _still_t + dt if speed < 0.4 and run.is_running() else 0.0
			if _still_t >= STUCK_S:
				_still_t = 0.0
				stucks += 1
				var i := clampi(_ai.index, 0, _ai.layout.line.size() - 2)
				var a := _ai.layout.line[i]
				var dir := _ai.layout.line[i + 1] - a
				dir.y = 0.0
				if trace:
					print("  [%6.1f] STUCK at %s, back onto the line at %s" % [_time, bike.global_position.snapped(Vector3.ONE * 0.1), a.snapped(Vector3.ONE * 0.1)])
				director.note_teleport()
				bike.reset_bike(Transform3D(Basis.looking_at(dir.normalized(), Vector3.UP), a + Vector3.UP * 0.75))
		&"wheelies":
			_wheelies(t, dt)
		&"foam":
			_foam(t)
		&"grind":
			_grind(dt)


func _upright() -> void:
	var host := director.host
	if host != null and host.has_method(&"upright_here"):
		host.call(&"reset_bike", host.call(&"upright_here"))
	elif host != null and host.has_method(&"_upright_here"):
		host.call(&"reset_bike", host.call(&"_upright_here"))
	else:
		var p := bike.global_position
		var fwd := -bike.global_transform.basis.z
		fwd.y = 0.0
		bike.reset_bike(Transform3D(Basis.looking_at(fwd.normalized() if fwd.length() > 0.01 else Vector3.FORWARD, Vector3.UP), p + Vector3.UP * 0.2))


## Steer value that holds the start line (a lean request, as VenueAiRider uses it).
func _hold_line(gain: float = 1.0) -> float:
	var p := bike.global_position - _line_origin
	var right := Vector3(-_heading.z, 0.0, _heading.x)
	var cross := p.dot(right)
	var fwd := -bike.global_transform.basis.z
	var psi := Vector2(fwd.x, fwd.z).angle_to(Vector2(_heading.x, _heading.z))
	max_cross_track = maxf(max_cross_track, absf(cross))
	return clampf((-0.08 * cross + 0.9 * psi) * gain, -0.5, 0.5)


## Roll up to speed, lift with full throttle and the weight back, hold the
## balance point with throttle / rear brake, set it down, let the combo bank.
func _wheelies(t: Dictionary, dt: float) -> void:
	_phase_t += dt
	var pitch: float = t.pitch_angle
	var rate := (pitch - _prev_pitch) / dt
	_prev_pitch = pitch
	var speed: float = float(t.forward_speed)
	var steer := _hold_line()
	match _phase:
		0:      # roll at the speed this bike still has the torque to lift from
			var roll: float = [2.5, 4.0, 5.5, 7.0][tier - 1]
			var over := speed - roll
			bike.set_input(steer, clampf(-over * 0.35 + 0.08, 0.0, 0.6), 0.0, clampf(over * 0.25, 0.0, 0.6) if over > 0.8 else 0.0, 0.0, 0.0, 0.0)
			# back on the line and straight before the front comes up: nothing steers a wheelie
			if _phase_t >= 2.0 and absf(over) < 1.0 and absf(steer) < 0.06:
				_next_phase()
		1:      # lift
			bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0, 0.0)
			if pitch > deg_to_rad(15.0 if tier > 1 else 6.0):
				_next_phase()
			elif _phase_t > 2.0:
				_phase = 0
				_phase_t = 0.0
		2:      # hold: the balance-point PD of stunt_ride_test, a lower target on the bikes that run out of speed
			var target := WHEELIE_TARGET if tier >= 4 else deg_to_rad(48.0 if tier > 1 else 38.0)
			var u := 0.15 + 2.5 * (target - pitch) - (0.9 if tier > 1 else 1.2) * rate
			# the lightest bike comes up at walking pace with the weight back: it is held with the weight neutral
			bike.set_input(steer * 0.3, clampf(u, 0.0, 1.0), 0.0, clampf(-u * 0.8, 0.0, 1.0), 0.0, -1.0 if tier > 1 else 0.0, 0.0)
			# ... and it loses its speed up there: once it is nearly stopped the rear brake has nothing left to bring it down with
			var bail := pitch > deg_to_rad(68.0) if tier > 1 else (pitch + 0.2 * rate > deg_to_rad(54.0) or speed < 2.2)
			if _phase_t >= [1.5, 3.0, 3.5, 5.0][tier - 1] or pitch < deg_to_rad(4.0) or bail or director.run.time_left() < 3.2:
				_next_phase()
		3:      # down (off the throttle, weight forward, rear brake) and roll out until the combo has banked
			var up := pitch > deg_to_rad(5.0)
			bike.set_input(steer if not up else 0.0, 0.0, 0.0, ((0.25 if tier > 1 else (1.0 if rate > 0.0 else 0.0)) if pitch < deg_to_rad(55.0) else 1.0) if up else 0.0, 0.0, 0.6 if tier > 1 else 1.0, 0.0)
			if _phase_t >= 0.8 and not up and (director.run.pending < 1.0 or _phase_t >= 4.5):
				_phase = 0
				_phase_t = 0.0


func _next_phase() -> void:
	if trace:
		_phase_log.append("%d: %.2f s -> pitch %.0f v %.1f" % [_phase, _phase_t, rad_to_deg(_prev_pitch), bike.linear_velocity.length()])
		if _phase_log.size() > 4:
			_phase_log.remove_at(0)
		if _time < 20.0:
			print("  [%6.1f] %s" % [_time, _phase_log[-1]])
	_phase += 1
	_phase_t = 0.0


## The testbed's foam ramp, the way AirStuntPilot flips it: approach at the
## speed that coasts up the face to the design lip speed, weight back and the
## throttle pinned from the foot of the ramp and through the air (rear wheel
## spin-up = nose up), tucked. The pit catches the bike and the testbed puts
## it back on the run-up, so this is the whole script.
func _foam(t: Dictionary) -> void:
	var j: Dictionary = JumpLine.table()["foam"]
	var to_foot: float = bike.global_position.z - (j.foot as Vector3).z      # the lane heads -Z
	if bool(t.get("airborne", false)):
		bike.set_input(0.0, 1.0, 0.0, 0.0, 0.0, -1.0, 1.0)
		return
	if to_foot < 0.5:
		# up the face: the small bikes need everything, the big ones loop out on it
		bike.set_input(0.0, 1.0 if tier <= 2 else 0.2, 0.0, 0.0, 0.0, -1.0 if tier <= 2 else 0.0, 0.0)
		return
	_cruise(t, float(def.reference.get("pilot_speed", j.approach_speed)))


## Holds `target` m/s along the start line without looping a strong bike out:
## the throttle comes off as the front lifts, the weight goes forward.
func _cruise(t: Dictionary, target: float) -> void:
	var speed: float = float(t.forward_speed)
	var throttle := clampf((target - speed) * 0.5 + 0.1, 0.0, 1.0)
	var pitch: float = t.pitch_angle
	if pitch > deg_to_rad(4.0):
		throttle *= clampf(1.0 - (pitch - deg_to_rad(4.0)) / deg_to_rad(12.0), 0.0, 1.0)
	bike.set_input(_hold_line(), throttle, 0.0, 0.0, 0.0, 0.7 if throttle > 0.4 else 0.0, 0.0)


func _find_rail() -> GrindRailData:
	var best: GrindRailData = null
	for d: GrindRailData in GrindRailIndex.query_radius(bike.global_position, 400.0):
		if d.spot_id == def.spot_id and (best == null or d.length > best.length):
			best = d
	return best


func _grind(dt: float) -> void:
	var ctl := bike.get_node_or_null(^"GrindController") as GrindController
	if ctl == null:
		director.finish_now()
		return
	if ctl.is_grinding():
		bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
		_grind_wait = 0.0
		return
	_grind_wait += dt
	if _grind_wait < 1.2:
		return
	if _grind_tries >= GRIND_TRIES or director.run.time_left() < 6.0:
		director.finish_now()
		return
	if _rail == null:
		_rail = _find_rail()
		if _rail == null:
			if _grind_wait > 6.0:
				director.finish_now()         # the spot is not in the world
			return
	_grind_tries += 1
	_grind_wait = -1.0
	# Set the bike on the head of the rail, moving along it (see the class comment).
	var pts := _rail.points
	var s0 := minf(0.6, _rail.length * 0.1)
	var at := RailCatalog.point_at(pts, s0)
	var dir := (RailCatalog.point_at(pts, s0 + 0.5) - at).normalized()
	var up0 := (Vector3.UP - dir * dir.y).normalized()
	var right0 := dir.cross(up0)
	var basis := Basis(right0, up0, -dir)
	var guard := at + Vector3(0.0, 0.2, 0.0) + right0 * ctl.peg_offset
	bike.set_input(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	director.note_teleport()
	bike.reset_bike(Transform3D(basis, guard - basis * ctl.peg_local()))
	_drop_on_rail.call_deferred(dir)


func _drop_on_rail(dir: Vector3) -> void:
	await get_tree().physics_frame
	await get_tree().physics_frame
	if not is_instance_valid(bike) or done:
		return
	bike.linear_velocity = dir * GRIND_SPEED + Vector3(0.0, -0.8, 0.0)
	bike.angular_velocity = Vector3.ZERO

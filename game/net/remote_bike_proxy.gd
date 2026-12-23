class_name RemoteBikeProxy
extends Node3D
## Visual-only stand-in for another player's bike (or a server-driven NPC
## that uses the full bike record). No physics body.
##
## Snapshots go into a NetInterpBuffer; advance() renders the bike 50-80 ms in
## the past (Hermite position, slerp rotation, lerped scalars, bounded
## extrapolation, teleport snap) and rebuilds what the rest of the game needs
## to treat it like a bike:
##   * get_telemetry() -> Dictionary with the keys VfxBikeState and the rider
##     rig read (api.hpp names), refreshed in place every frame;
##   * linear_velocity / angular_velocity, get_steer_angle(),
##     get_wheel_transform(i), get_wheel_radius(i), get_spec();
##   * group "remote_bikes".
## A VfxDirector with set_target(proxy) shows this rider's sparks and roost; a
## RiderRig child plays their tricks (NetWorldView attaches both).
##
## What is drawn: the player's roster bike, built by BikeVisuals exactly as on
## the owner's machine (procedural mesh or the installed user model, paint /
## wrap / bars / pegs from the "look" block of the loadout spec). NetBikeVisual
## then only supplies the geometry (wheel rest points, steer axis) and its
## boxes are not built; without game/vehicles (server pack), headless, or with
## `real_visuals` off the boxes are the fallback.

signal crashed(reason: int)
signal landed(impact: float)
signal snapped

const GROUP := &"remote_bikes"
const P := preload("res://net/net_protocol.gd")
const BIKE_VISUALS_SCRIPT := "res://vehicles/bike_visuals.gd"
const LOOK_KEY := "look"               ## sub-dictionary of the loadout spec (see look_from())
const LOOK_BARS: PackedStringArray = ["", "bars_wide", "bars_stunt", "bars_damper"]
const LOOK_PATTERNS: PackedStringArray = ["factory", "solid", "stripe", "two_tone", "camo", "stars"]

## Draw the real roster bike instead of the placeholder boxes.
static var real_visuals := true
## Also when running headless (tests; a headless client draws nothing).
static var real_visuals_headless := false

# Float channels in the interpolation buffer.
enum { F_STEER, F_FORK, F_SHOCK, F_SPIN_F, F_SPIN_R, F_THROTTLE, F_RPM, F_SLIP_F, F_SLIP_R,
	F_SCRAPE, F_IMPACT, F_TORQUE, F_DRIFT, F_EXT, F_LEG, F_OFF_X, F_OFF_Y, F_OFF_Z,
	F_AV_X, F_AV_Y, F_AV_Z,
	F_BRAKE_F, F_BRAKE_R, F_BODY_LAT, F_BODY_FORE, F_STEER_IN, F_CROUCH, F_SUSP, F_COUNT }
enum { I_FLAGS, I_SURF_F, I_SURF_R, I_TAIL_SURF, I_CRASH, I_LANDINGS, I_TRICK, I_POSE, I_RIDER, I_COUNT }

var entity_id := 0
var player_name := ""
var is_npc := false
var buffer := NetInterpBuffer.new(F_COUNT, I_COUNT)
var visual: NetBikeVisual
var spec: Dictionary = {}
## Roster bike id of this player ("" = unknown): BikeVisuals picks the model /
## procedural style from it.
var bike_id := ""
## Read by BikeVisuals when the bike id is not in the roster (native preset
## 0..3 -> style) and when the spec carries no paint.
var preset := 1
var frame_color := Color(0.1, 0.55, 0.9)
## Beyond this distance from the camera the bike mesh is not drawn (m).
var draw_distance := 400.0
## Beyond this the bike's bones are not posed any more (wheel spin, fork,
## swingarm are not visible from there); re-evaluated by NetWorldView at 2 Hz.
var pose_distance := 90.0
var view_distance := 0.0           ## last camera distance NetWorldView measured

# Duck-typed bike surface (see header).
var linear_velocity := Vector3.ZERO
var angular_velocity := Vector3.ZERO
var feet_off := 0.0                ## written by a RiderRig child; ignored
var hands_off := 0.0
var leg_out := 0.0

# Decoded, interpolated state for consumers (audio, HUD name tags, rider rig).
var throttle := 0.0
var motor_rpm := 0.0
# The rider's own inputs (protocol 4). With these five and `throttle` present
# a RiderRig reads the controls here instead of guessing them from the motion
# (brake fingers, weight shift, bar push), exactly as on a local bike.
var steer := 0.0                   ## bar input -1..1
var front_brake := 0.0
var rear_brake := 0.0
var body_lat := 0.0
var body_fore := 0.0
var crouch := 0.0
var susp_speed := 0.0              ## |fork| + |shock| speed of the owner's suspension, m/s
var kit := -1                      ## RiderMeshBuilder.KITS index (-1 = not sent)
var grinding := false
var grind_stance: StringName = &""
var grind_side := 1.0              ## +1 = the rider's grind posture leans right
var stance: StringName = &""       ## wheelie stance shown (StanceLibrary id, &"" = none)
var stance_mirror := false
var stunting := false
var flags := 0
var trick: StringName = &""
var trick_phase := 0
var trick_mirror := false
var trick_extension := 0.0
var rider_leg_out := 0.0
var feet_on_pegs := 2
var hands_on_bars := 2
var has_raw_ik := false
var raw_ik := PackedVector3Array()
var last_update_ms := 0.0          ## server time of the newest snapshot
var render_time_ms := 0.0          ## server time currently displayed
var mode := NetInterpBuffer.Mode.EMPTY

var _tel: Dictionary = {}
var _remote: Dictionary = {}
var _grind := {"grinding": false, "stance": &"", "roll_error_deg": 0.0}
var _floats := PackedFloat32Array()
var _ints := PackedInt32Array()
var _wheel_angle := PackedFloat32Array([0.0, 0.0])
var _prev_fork := 0.3
var _prev_shock := 0.3
var _air_time := 0.0
var _ground_time := 0.0
var _landing_count := -1
var _crash_count := 0
var _was_crashed := false
var _mass := 136.0
var _built := false
var _real: Node3D
static var _bike_visuals: GDScript


func _init() -> void:
	_floats.resize(F_COUNT)
	_ints.resize(I_COUNT)
	raw_ik.resize(P.BIKE_IK_TARGETS)
	visual = NetBikeVisual.new()
	visual.configure({})
	_init_telemetry()


func _ready() -> void:
	add_to_group(GROUP)
	add_child(visual)
	_built = true
	_rebuild_visual()
	visible = false                    # until the first snapshot is rendered


## Applies a garage loadout spec (EBikeBody3D.get_spec() layout).
func set_spec(p_spec: Dictionary) -> void:
	set_loadout(bike_id, p_spec)


## The player's roster bike and its spec (HELLO / PLAYER_LOADOUT). The spec's
## optional "look" block carries paint, wrap pattern, bars and pegs.
func set_loadout(p_bike_id: String, p_spec: Dictionary) -> void:
	bike_id = p_bike_id
	spec = p_spec
	visual.configure(spec)
	var bike_mass := float(spec.get("bike_mass", 58.0))
	var rider: Dictionary = spec.get("rider", {})
	_mass = bike_mass + float(rider.get("mass", 78.0))
	if _built:
		_rebuild_visual()


## The drawn bike (ProceduralBikeVisual / ModelBikeVisual), null while the
## placeholder boxes are shown.
func get_real_visual() -> Node3D:
	return _real if _real != null and is_instance_valid(_real) else null


## Hands the drawn bike's grips / pegs / seat to a RiderRig child (the visual
## also does this by itself four times a second while it is being posed).
func push_rider_mounts() -> void:
	var real := get_real_visual()
	if real != null and real.has_method(&"get_rider_mounts"):
		_bike_visuals.call(&"push_mounts", self, real.call(&"get_rider_mounts"))


## Called by NetWorldView with the camera distance (2 Hz): far bikes stop
## posing their bones.
func set_view_distance(d: float) -> void:
	view_distance = d
	var real := get_real_visual()
	if real != null:
		var on := d <= pose_distance
		if real.is_processing() != on:
			real.set_process(on)


## The "look" block a client adds to its loadout spec so everyone draws the
## same bike: paint and accent as html colours, the wrap pattern, bars part,
## the two visible garage flags and the native preset. Only plain numbers,
## bools and short strings (NetMessages.spec_from_json accepts nothing else).
static func look_from(cosmetics: Dictionary, flags: Dictionary, loadout: Dictionary, p_preset: int) -> Dictionary:
	var look := {"preset": clampi(p_preset, 0, 3)}
	var frame: Variant = cosmetics.get("frame")
	if frame is Color:
		look["frame"] = (frame as Color).to_html(false)
		var accent: Variant = cosmetics.get("accent")
		if accent is Color:
			look["accent"] = (accent as Color).to_html(false)
		var pattern := str(cosmetics.get("pattern", "factory"))
		if LOOK_PATTERNS.has(pattern):
			look["pattern"] = pattern
	for key: String in ["scrape_bar", "stunt_pegs"]:
		var v: Variant = flags.get(StringName(key), flags.get(key, false))
		if v is bool and v:
			look[key] = true
	var bars := str(loadout.get(&"bars", loadout.get("bars", "")))
	if bars != "" and LOOK_BARS.has(bars):
		look["bars"] = bars
	return look


# Writes the node metadata BikeVisuals reads (the same keys the garage sets on
# the local bike) from the bike id and the spec's look block. Everything a
# peer sent is checked against an allow-list or parsed as a colour.
func _apply_look() -> void:
	var look_v: Variant = spec.get(LOOK_KEY)
	var look: Dictionary = look_v if look_v is Dictionary else {}
	set_meta(&"garage_bike_id", bike_id)
	var pre: Variant = look.get("preset")
	preset = clampi(int(pre), 0, 3) if (pre is float or pre is int) else 1
	var cosmetics := {}
	var frame := str(look.get("frame", ""))
	if frame.length() <= 9 and Color.html_is_valid(frame):
		cosmetics["frame"] = Color.html(frame)
		frame_color = cosmetics.frame
		var accent := str(look.get("accent", ""))
		if accent.length() <= 9 and Color.html_is_valid(accent):
			cosmetics["accent"] = Color.html(accent)
		var pattern := str(look.get("pattern", "factory"))
		cosmetics["pattern"] = pattern if LOOK_PATTERNS.has(pattern) else "factory"
	set_meta(&"garage_cosmetics", cosmetics)
	set_meta(&"garage_flags", {&"scrape_bar": is_same(look.get("scrape_bar"), true), &"stunt_pegs": is_same(look.get("stunt_pegs"), true)})
	var bars := str(look.get("bars", ""))
	set_meta(&"garage_loadout", {&"bars": bars} if bars != "" and LOOK_BARS.has(bars) else {})


func _rebuild_visual() -> void:
	_real = null
	var want := real_visuals and (real_visuals_headless or DisplayServer.get_name() != "headless") \
			and not is_npc and ResourceLoader.exists(BIKE_VISUALS_SCRIPT)
	if want:
		if _bike_visuals == null:
			_bike_visuals = load(BIKE_VISUALS_SCRIPT) as GDScript
		if _bike_visuals != null:
			# Geometry nodes only: the rider rig's mounts and the VFX read them.
			if not visual.is_built() or visual.has_meshes:
				visual.build(false)
			_apply_look()
			_bike_visuals.call(&"refresh", self)
			_real = _bike_visuals.call(&"current", self) as Node3D
	if _real == null:
		visual.build(true)
		return
	for mi: Node in _real.find_children("*", "MeshInstance3D", true, false):
		(mi as MeshInstance3D).visibility_range_end = draw_distance
		(mi as MeshInstance3D).gi_mode = GeometryInstance3D.GI_MODE_DISABLED


func get_spec() -> Dictionary:
	return spec


## Feeds one decoded snapshot. `arrival_ms` = NetClient.server_time_ms() now,
## `origin` = the local floating-origin offset.
func push_snapshot(s: NetBikeSnapshot, arrival_ms: float, origin: Vector3) -> void:
	var f := _floats
	f[F_STEER] = s.steer; f[F_FORK] = s.fork; f[F_SHOCK] = s.shock
	f[F_SPIN_F] = s.spin_front; f[F_SPIN_R] = s.spin_rear
	f[F_THROTTLE] = s.throttle; f[F_RPM] = s.motor_rpm
	f[F_SLIP_F] = s.slip_front; f[F_SLIP_R] = s.slip_rear
	f[F_SCRAPE] = s.tail_scrape_speed; f[F_IMPACT] = s.landing_impact
	f[F_TORQUE] = s.wheel_torque; f[F_DRIFT] = s.drift_angle
	f[F_EXT] = s.extension; f[F_LEG] = s.leg_out
	f[F_OFF_X] = s.rider_offset.x; f[F_OFF_Y] = s.rider_offset.y; f[F_OFF_Z] = s.rider_offset.z
	f[F_AV_X] = s.ang_vel.x; f[F_AV_Y] = s.ang_vel.y; f[F_AV_Z] = s.ang_vel.z
	f[F_BRAKE_F] = s.front_brake; f[F_BRAKE_R] = s.rear_brake
	f[F_BODY_LAT] = s.body_lat; f[F_BODY_FORE] = s.body_fore
	f[F_STEER_IN] = s.steer_input; f[F_CROUCH] = s.crouch; f[F_SUSP] = s.susp_speed
	var n := _ints
	n[I_FLAGS] = s.flags; n[I_SURF_F] = s.surf_front; n[I_SURF_R] = s.surf_rear
	n[I_TAIL_SURF] = s.tail_surface; n[I_CRASH] = s.crash_reason; n[I_LANDINGS] = s.landing_count
	n[I_TRICK] = s.trick_id
	n[I_POSE] = s.trick_phase | (s.feet_on_pegs << 2) | (s.hands_on_bars << 4) | (0x80 if s.trick_mirror else 0)
	n[I_RIDER] = s.kit | (s.grind_stance << 4) | (s.stance_id << 6) | (0x200 if s.grinding else 0) \
			| (0x400 if s.grind_left else 0) | (0x800 if s.stance_mirror else 0) | (0x1000 if s.stunting else 0)
	if buffer.push(float(s.time_ms), arrival_ms, s.scene_position(origin), s.lin_vel, s.rot, f, n,
			(s.flags & P.BF_TELEPORT) != 0):
		last_update_ms = float(s.time_ms)
		has_raw_ik = s.has_ik
		if s.has_ik:
			for i: int in P.BIKE_IK_TARGETS:
				raw_ik[i] = s.ik[i]


## The floating origin moved by `delta` (new_origin - old_origin): buffered
## scene positions are stale, so restart from the next snapshot.
func origin_shifted(delta: Vector3) -> void:
	position -= delta
	buffer.clear()


## Renders the proxy for server time `now_ms`. Call once per frame.
func advance(now_ms: float, delta: float) -> void:
	mode = buffer.sample(now_ms)
	if mode == NetInterpBuffer.Mode.EMPTY:
		return
	render_time_ms = now_ms - buffer.delay_ms
	var b := buffer
	var f := b.out_floats
	transform = Transform3D(Basis(b.out_rot), b.out_pos)
	visible = true
	linear_velocity = b.out_vel
	angular_velocity = Vector3(f[F_AV_X], f[F_AV_Y], f[F_AV_Z])
	if mode == NetInterpBuffer.Mode.EXTRAPOLATE and delta > 0.0:
		# Keep turning with the last angular velocity while data is missing.
		var w := angular_velocity
		var wl := w.length()
		if wl > 0.01:
			var over := minf((render_time_ms - b.newest_time()) * 0.001, b.max_extrapolation_ms * 0.001)
			transform.basis = Basis(w / wl, wl * over) * transform.basis
	if b.out_snapped:
		snapped.emit()
		if has_method(&"reset_physics_interpolation"):
			reset_physics_interpolation()

	# Wheels: integrate the replicated spin locally (no angle on the wire).
	_wheel_angle[0] = fposmod(_wheel_angle[0] + f[F_SPIN_F] * delta, TAU)
	_wheel_angle[1] = fposmod(_wheel_angle[1] + f[F_SPIN_R] * delta, TAU)
	var offset := Vector3(f[F_OFF_X], f[F_OFF_Y], f[F_OFF_Z])
	visual.pose(f[F_STEER], f[F_FORK], f[F_SHOCK], _wheel_angle[0], _wheel_angle[1], offset)

	var n := b.out_ints
	flags = n[I_FLAGS]
	throttle = f[F_THROTTLE]
	motor_rpm = f[F_RPM]
	trick = P.trick_from_id(n[I_TRICK])
	trick_phase = n[I_POSE] & 3
	feet_on_pegs = (n[I_POSE] >> 2) & 3
	hands_on_bars = (n[I_POSE] >> 4) & 3
	trick_mirror = (n[I_POSE] & 0x80) != 0
	trick_extension = f[F_EXT]
	rider_leg_out = f[F_LEG]
	front_brake = f[F_BRAKE_F]
	rear_brake = f[F_BRAKE_R]
	body_lat = f[F_BODY_LAT]
	body_fore = f[F_BODY_FORE]
	steer = f[F_STEER_IN]
	crouch = f[F_CROUCH]
	susp_speed = f[F_SUSP]
	var r := n[I_RIDER]
	kit = (r & 0xF) - 1
	grinding = (r & 0x200) != 0
	grind_stance = P.GRIND_STANCES[(r >> 4) & 3] if grinding else &""
	grind_side = -1.0 if (r & 0x400) != 0 else 1.0
	stance = P.STANCE_IDS[mini((r >> 6) & 7, P.STANCE_IDS.size() - 1)]
	stance_mirror = (r & 0x800) != 0
	stunting = (r & 0x1000) != 0
	_grind[&"grinding"] = grinding
	_grind[&"stance"] = grind_stance
	_grind[&"roll_error_deg"] = 5.0 * grind_side
	_update_telemetry(delta, f, n)


# ------------------------------------------------------- duck-typed bike ----

func get_telemetry() -> Dictionary:
	return _tel


func get_steer_angle() -> float:
	return buffer.out_floats[F_STEER] if buffer.count > 0 else 0.0


func get_steer_axis() -> Vector3:
	return visual.steer_axis


func get_wheel_transform(i: int) -> Transform3D:
	return visual.wheel_transform(i)


func get_wheel_rest_position(i: int) -> Vector3:
	return visual.rest[i]


func get_wheel_radius(i: int) -> float:
	return visual.wheel_radius[i]


func get_speed() -> float:
	return linear_velocity.length()


func is_crashed() -> bool:
	return (flags & P.BF_CRASHED) != 0


## Trick state in the docs/PHASE2_CONTRACTS.md shape, for a remote rider rig.
func get_trick_state() -> Dictionary:
	return {&"trick": trick, &"phase": trick_phase, &"extension": trick_extension, &"hold_time": 0.0,
		&"feet_on_pegs": feet_on_pegs, &"hands_on_bars": hands_on_bars, &"leg_out": rider_leg_out,
		&"mirror": trick_mirror}


## Everything RiderRig.apply_remote_state() takes: the trick state plus the
## wheelie stance and the kit. The same Dictionary every call.
func get_remote_state() -> Dictionary:
	var d := _remote
	d[&"trick"] = trick
	d[&"phase"] = trick_phase
	d[&"mirror"] = trick_mirror
	d[&"extension"] = trick_extension
	d[&"leg_out"] = rider_leg_out
	d[&"feet_on_pegs"] = feet_on_pegs
	d[&"hands_on_bars"] = hands_on_bars
	d[&"stance"] = stance
	d[&"stance_mirror"] = stance_mirror
	d[&"kit"] = kit
	d[&"crouch"] = crouch
	return d


## The replicated grind in GrindController.get_grind_state() shape (the keys a
## rider rig reads): { grinding, stance, roll_error_deg (sign = posture side) }.
func get_grind_state() -> Dictionary:
	return _grind


# ----------------------------------------------------------- telemetry ------

func _init_telemetry() -> void:
	_tel = {
		&"speed": 0.0, &"forward_speed": 0.0, &"lean_angle": 0.0, &"pitch_angle": 0.0,
		&"steer_angle": 0.0, &"yaw_rate": 0.0, &"drift_angle": 0.0, &"accel_long": 0.0, &"accel_lat": 0.0,
		&"airborne": false, &"air_time": 0.0, &"ground_time": 0.0, &"landing_impact": 0.0,
		&"motor_rpm": 0.0, &"motor_torque": 0.0, &"wheel_torque": 0.0, &"power_kw": 0.0,
		&"motor_temp_norm": 0.3, &"thermal_derate": 1.0, &"soc": 1.0,
		&"rider_offset": Vector3.ZERO, &"tail_contact": false, &"tail_scrape_speed": 0.0,
		&"tail_surface": 0, &"crashed": false, &"crash_reason": 0,
		&"landing_count": 0, &"bottom_out_count": 0, &"crash_count": 0,
		&"front_wheel_speed": 0.0, &"rear_wheel_speed": 0.0,
	}
	for prefix: String in ["front_", "rear_"]:
		_tel[StringName(prefix + "grounded")] = false
		_tel[StringName(prefix + "surface")] = 0
		_tel[StringName(prefix + "load")] = 0.0
		_tel[StringName(prefix + "slip_ratio")] = 0.0
		_tel[StringName(prefix + "slip_angle")] = 0.0
		_tel[StringName(prefix + "spin")] = 0.0
		_tel[StringName(prefix + "susp_travel")] = 0.0
		_tel[StringName(prefix + "susp_travel_norm")] = 0.0
		_tel[StringName(prefix + "susp_velocity")] = 0.0
		_tel[StringName(prefix + "bottomed")] = false
		_tel[StringName(prefix + "bottom_out_force")] = 0.0
		_tel[StringName(prefix + "sinkage")] = 0.0
		_tel[StringName(prefix + "locked")] = false
		_tel[StringName(prefix + "rotor_temp")] = 20.0
		_tel[StringName(prefix + "grip_usage")] = 0.0
		_tel[StringName(prefix + "contact_point")] = Vector3.ZERO
		_tel[StringName(prefix + "contact_normal")] = Vector3.UP
		_tel[StringName(prefix + "center")] = Vector3.ZERO


func _update_telemetry(delta: float, f: PackedFloat32Array, n: PackedInt32Array) -> void:
	var t := _tel
	var fl := n[I_FLAGS]
	var basis := transform.basis
	var fwd := -basis.z
	var speed := linear_velocity.length()
	var airborne := (fl & P.BF_AIRBORNE) != 0
	var is_crashed_now := (fl & P.BF_CRASHED) != 0
	if airborne:
		_air_time += delta
		_ground_time = 0.0
	else:
		_air_time = 0.0
		_ground_time += delta
	if _landing_count >= 0 and n[I_LANDINGS] != (_landing_count & 0xFF):
		_landing_count += (n[I_LANDINGS] - _landing_count) & 0xFF
		landed.emit(f[F_IMPACT])
	elif _landing_count < 0:
		_landing_count = n[I_LANDINGS]
	if is_crashed_now and not _was_crashed:
		_crash_count += 1
		crashed.emit(n[I_CRASH])
	_was_crashed = is_crashed_now

	t[&"speed"] = speed
	t[&"forward_speed"] = linear_velocity.dot(fwd)
	t[&"lean_angle"] = asin(clampf(-basis.x.y, -1.0, 1.0))
	t[&"pitch_angle"] = asin(clampf(fwd.y, -1.0, 1.0))
	t[&"steer_angle"] = f[F_STEER]
	t[&"yaw_rate"] = f[F_AV_Y]
	t[&"drift_angle"] = f[F_DRIFT]
	t[&"airborne"] = airborne
	t[&"air_time"] = _air_time
	t[&"ground_time"] = _ground_time
	t[&"landing_impact"] = f[F_IMPACT]
	t[&"motor_rpm"] = f[F_RPM]
	t[&"wheel_torque"] = f[F_TORQUE]
	t[&"power_kw"] = f[F_TORQUE] * f[F_SPIN_R] * 0.001
	t[&"motor_temp_norm"] = 0.95 if (fl & P.BF_OVERHEAT) != 0 else 0.3
	t[&"thermal_derate"] = 0.6 if (fl & P.BF_DERATE) != 0 else 1.0
	t[&"rider_offset"] = Vector3(f[F_OFF_X], f[F_OFF_Y], f[F_OFF_Z])
	t[&"tail_contact"] = (fl & P.BF_TAIL_CONTACT) != 0
	t[&"tail_scrape_speed"] = f[F_SCRAPE]
	t[&"tail_surface"] = n[I_TAIL_SURF]
	t[&"crashed"] = is_crashed_now
	t[&"crash_reason"] = n[I_CRASH]
	t[&"landing_count"] = maxi(_landing_count, 0)
	t[&"crash_count"] = _crash_count
	t[&"front_wheel_speed"] = f[F_SPIN_F] * visual.wheel_radius[0]
	t[&"rear_wheel_speed"] = f[F_SPIN_R] * visual.wheel_radius[1]

	var inv_dt := 1.0 / delta if delta > 0.0001 else 0.0
	var xf := global_transform
	# front
	var gf := (fl & P.BF_FRONT_GROUNDED) != 0
	var cf := xf * visual.wheel_transform(0).origin
	t[&"front_grounded"] = gf
	t[&"front_surface"] = n[I_SURF_F]
	t[&"front_load"] = _mass * 9.81 * (1.0 - visual.rear_bias) if gf else 0.0
	t[&"front_slip_ratio"] = f[F_SLIP_F]
	t[&"front_spin"] = f[F_SPIN_F]
	t[&"front_susp_travel_norm"] = f[F_FORK]
	t[&"front_susp_travel"] = f[F_FORK] * visual.travel[0]
	var vf := (f[F_FORK] - _prev_fork) * visual.travel[0] * inv_dt
	var vr := (f[F_SHOCK] - _prev_shock) * visual.travel[1] * inv_dt
	# The travel on the wire is 1/255 steps at the relay rate: the owner's own
	# suspension speed (protocol 4) sets the size, the travel only the split.
	var seen := absf(vf) + absf(vr)
	if seen > 0.0005:
		var k := f[F_SUSP] / seen
		vf *= k
		vr *= k
	else:
		vf = f[F_SUSP] * 0.5
		vr = vf
	t[&"front_susp_velocity"] = vf
	t[&"front_bottomed"] = (fl & P.BF_FRONT_BOTTOMED) != 0
	t[&"front_locked"] = (fl & P.BF_FRONT_LOCKED) != 0
	t[&"front_center"] = cf
	t[&"front_contact_point"] = cf - Vector3.UP * visual.wheel_radius[0]
	# rear
	var gr := (fl & P.BF_REAR_GROUNDED) != 0
	var cr := xf * visual.wheel_transform(1).origin
	t[&"rear_grounded"] = gr
	t[&"rear_surface"] = n[I_SURF_R]
	t[&"rear_load"] = _mass * 9.81 * visual.rear_bias if gr else 0.0
	t[&"rear_slip_ratio"] = f[F_SLIP_R]
	t[&"rear_spin"] = f[F_SPIN_R]
	t[&"rear_susp_travel_norm"] = f[F_SHOCK]
	t[&"rear_susp_travel"] = f[F_SHOCK] * visual.travel[1]
	t[&"rear_susp_velocity"] = vr
	t[&"rear_bottomed"] = (fl & P.BF_REAR_BOTTOMED) != 0
	t[&"rear_locked"] = (fl & P.BF_REAR_LOCKED) != 0
	t[&"rear_center"] = cr
	t[&"rear_contact_point"] = cr - Vector3.UP * visual.wheel_radius[1]
	_prev_fork = f[F_FORK]
	_prev_shock = f[F_SHOCK]

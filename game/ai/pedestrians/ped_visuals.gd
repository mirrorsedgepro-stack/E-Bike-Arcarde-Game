class_name PedCrowdRenderer
extends Node3D
## Draws every replicated pedestrian with a handful of MultiMesh batches (one
## per PedSkin) and a vertex-shader animation: no skeletons, no
## AnimationPlayers, no per-pedestrian nodes.
##
## Per frame (client side, after the NPC proxies were interpolated):
##
##   crowd.begin_frame(delta)                       # camera_position is read here
##   for each pedestrian:  crowd.push(id, scene_pos, yaw, speed, state, flags)
##   crowd.end_frame()
##
## or simply `crowd.update_from_proxies(world_view.npcs.values(), delta)`.
##
## Instances keep a stable slot while they stay visible, and the renderer only
## touches the MultiMesh for instances that moved or changed pose, so a
## standing crowd costs (almost) nothing on the CPU. Distance culling uses
## `max_distance`; when more than `max_visible` are in range the draw radius
## shrinks smoothly until the count fits.

const GROUP := &"ped_crowd"
const SHADER := preload("res://ai/pedestrians/ped_crowd.gdshader")
const S := preload("res://ai/pedestrians/ped_state.gd")

# Shader pose ids (ped_crowd.gdshader).
enum { P_NONE, P_PHONE, P_CHEER, P_FILM, P_DODGE_L, P_DODGE_R, P_STUMBLE, P_ANGRY, P_KNOCKED,
		P_GETUP, P_SIT, P_LIE, P_POINT, P_WAIT, P_CLAP, P_JUMP }

## Shirt colours; index = hash(id, variant).
const SHIRTS: Array[Color] = [
	Color(0.80, 0.12, 0.12), Color(0.13, 0.35, 0.70), Color(0.92, 0.92, 0.90), Color(0.10, 0.10, 0.12),
	Color(0.95, 0.75, 0.15), Color(0.20, 0.55, 0.30), Color(0.55, 0.25, 0.60), Color(0.90, 0.45, 0.15),
	Color(0.45, 0.60, 0.75), Color(0.60, 0.60, 0.62), Color(0.85, 0.55, 0.65), Color(0.25, 0.30, 0.25),
]

@export var max_distance := 120.0
@export var max_visible := 256
## Pedestrians nearer than this are offered to `near_handler` (rigged-character
## upgrade path); 0 disables it.
@export var near_distance := 0.0
## `func(id: int, scene_pos: Vector3, yaw: float, speed: float, state: int) -> bool`:
## return true to take the pedestrian over (the crowd stops drawing it).
var near_handler := Callable()
## Camera position in scene coordinates; taken from the viewport's camera in
## begin_frame() unless `auto_camera` is false.
var camera_position := Vector3.ZERO
var auto_camera := true
## Floating origin (global metres of the scene origin) for static crowds.
var origin := Vector3.ZERO

var skins: Array[PedSkin] = []
var drawn := 0                      ## instances drawn last frame
var in_range := 0                   ## wanted last frame (before the cap)
var rs_calls := 0                   ## MultiMesh updates issued last frame

var _mmi: Array[MultiMeshInstance3D] = []
var _mm: Array[MultiMesh] = []
var _free: Array[PackedInt32Array] = []     ## per skin: free slots (stack)
var _high: PackedInt32Array = []            ## per skin: slots ever used
var _variant_skin := PackedInt32Array()
var _handles: Dictionary = {}               ## id -> handle
var _h_free := PackedInt32Array()
var _h_id := PackedInt32Array()
var _h_skin := PackedInt32Array()
var _h_slot := PackedInt32Array()
var _h_seen := PackedInt32Array()
var _h_pos := PackedVector3Array()
var _h_yaw := PackedFloat32Array()
var _h_scale := PackedFloat32Array()
var _h_phase := PackedFloat32Array()        ## phase offset x (phase = x + rate * time)
var _h_rate := PackedFloat32Array()         ## walk rate sent to the shader, rad/s
var _h_state := PackedInt32Array()          ## last state byte seen
var _h_k := PackedFloat32Array()            ## rad per metre walked (TAU / stride)
var _h_was := PackedByteArray()             ## was moving before the last stamped change
var _h_pose := PackedInt32Array()
var _h_prev := PackedInt32Array()
var _h_pose_t := PackedFloat32Array()
var _frame := 0
var _time := 0.0
var _dt := 0.0
var _radius := 120.0
var _count := 0
var _hidden := Transform3D(Basis.from_scale(Vector3.ZERO), Vector3(0.0, -1000.0, 0.0))
var _statics: Array[Dictionary] = []


func _init() -> void:
	name = "PedCrowdRenderer"


func _ready() -> void:
	add_to_group(GROUP)
	if skins.is_empty():
		set_skins(default_skins())


## Three builds of the smooth procedural figure sharing one shader: average,
## slim (with the skirt / dress and long hair geometry) and stocky. Outfit,
## hat and colours vary per instance inside each batch (see outfit_of()).
static func default_skins() -> Array[PedSkin]:
	var out: Array[PedSkin] = []
	out.append(PedSkin.procedural(1.0, false, SHADER))
	out.append(PedSkin.procedural(0.88, true, SHADER))
	out.append(PedSkin.procedural(1.2, false, SHADER))
	return out


## The 168-triangle box figures the crowd used before (cheapest skins).
static func box_skins() -> Array[PedSkin]:
	var out: Array[PedSkin] = []
	out.append(PedSkin.box(1.0, false, SHADER))
	out.append(PedSkin.box(0.86, true, SHADER))
	out.append(PedSkin.box(1.18, false, SHADER))
	return out


## Appearance seed (COLOR.a) of a look hash: one of 1024 steps, centred so the
## shader's floor(seed * 1024) is exact.
static func seed_of(hsh: int) -> float:
	return (float((hsh >> 8) & 0x3FF) + 0.5) / 1024.0


## What the shader derives from an appearance seed: { outfit: PedFigureMesh.OUTFIT_*,
## hat: bool, long_hair: bool }. `has_skirt` = PedSkin.has_skirt of the skin
## drawing it: without the geometry a dress becomes tee + trousers, a skirt
## tee + shorts, and there is no long hair.
static func outfit_of(seed_f: float, has_skirt: bool = true) -> Dictionary:
	var look := int(floor(seed_f * 1024.0))
	var outfit := PedFigureMesh.OUTFIT_TABLE[look & 15]
	if not has_skirt:
		if outfit == PedFigureMesh.OUTFIT_DRESS:
			outfit = PedFigureMesh.OUTFIT_TEE_TROUSERS
		elif outfit == PedFigureMesh.OUTFIT_SKIRT:
			outfit = PedFigureMesh.OUTFIT_TEE_SHORTS
	return {
		"outfit": outfit,
		"hat": outfit == PedFigureMesh.OUTFIT_HIVIS or ((look >> 4) & 3) == 3,
		"long_hair": has_skirt and ((look >> 6) & 1) == 1,
	}


## Replaces the looks. Every visible instance is dropped and re-created on the
## next frame.
func set_skins(list: Array[PedSkin]) -> void:
	for m: MultiMeshInstance3D in _mmi:
		m.queue_free()
	_mmi.clear()
	_mm.clear()
	_free.clear()
	_high.clear()
	_handles.clear()
	_h_free.clear()
	for h: int in _h_id.size():
		_h_free.append(h)
		_h_seen[h] = -1
	skins = list
	for i: int in skins.size():
		var skin := skins[i]
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.use_colors = true
		mm.use_custom_data = true
		mm.mesh = skin.mesh
		mm.instance_count = max_visible
		mm.visible_instance_count = 0
		var node := MultiMeshInstance3D.new()
		node.name = "Skin%d" % i
		node.multimesh = mm
		node.material_override = skin.material
		node.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if skin.cast_shadows else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		# Instances move every frame: never let the batch be frustum-culled by a stale box.
		node.custom_aabb = AABB(Vector3(-1.0e5, -1.0e4, -1.0e5), Vector3(2.0e5, 2.0e4, 2.0e5))
		node.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		# push() runs in _process with positions the NPC proxies have already
		# interpolated to the frame. With physics interpolation left on, the engine
		# interpolated every instance a second time between two physics ticks and
		# warned that the transforms came "from outside physics process"
		# (docs/KNOWN_ISSUES.md W1). The node's mode is what the MultiMesh follows.
		node.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
		add_child(node)
		_mmi.append(node)
		_mm.append(mm)
		_free.append(PackedInt32Array())
		_high.append(0)
	_variant_skin.resize(S.VARIANT_COUNT)
	for v: int in S.VARIANT_COUNT:
		_variant_skin[v] = v % maxi(skins.size(), 1)
	for i: int in skins.size():
		for v: int in skins[i].variants:
			_variant_skin[v & 7] = i


# ------------------------------------------------------------------ frame ----

func begin_frame(delta: float) -> void:
	if skins.is_empty():
		set_skins(default_skins())
	_frame += 1
	_dt = delta
	_time += delta
	if _time > 3600.0:
		_time -= 3600.0                  # keeps float32 precision; one blended pose glitch per hour
		for h: int in _h_pose_t.size():
			_h_pose_t[h] -= 3600.0
			_h_phase[h] = fposmod(_h_phase[h] + _h_rate[h] * 3600.0, TAU)
			if _h_seen[h] >= 0:
				_send_custom(h)
	_count = 0
	in_range = 0
	rs_calls = 0
	if auto_camera and is_inside_tree():
		var cam := get_viewport().get_camera_3d()
		if cam != null:
			camera_position = to_local(cam.global_position)
	for sk: PedSkin in skins:
		if sk.material is ShaderMaterial:
			(sk.material as ShaderMaterial).set_shader_parameter(&"u_time", _time)
	for st: Dictionary in _statics:
		_push_static(st)


## One pedestrian this frame. `pos` is in this node's local space (the scene
## position of the proxy), `yaw` the Godot yaw (0 = facing -Z), `state` the
## replicated state byte, `flags` the record flags.
func push(id: int, pos: Vector3, yaw: float, speed: float, state: int, _flags: int = 0) -> void:
	var st := state & 0x0F
	if st == S.ABSENT:
		return
	var d2 := pos.distance_squared_to(camera_position)
	if d2 > _radius * _radius:
		return
	in_range += 1
	if near_distance > 0.0 and d2 < near_distance * near_distance and near_handler.is_valid():
		if near_handler.call(id, pos, yaw, speed, state):
			return
	var h: int = _handles.get(id, -1)
	if h < 0:
		if _count >= max_visible:
			return
		h = _alloc(id, state)
		if h < 0:
			return
	_count += 1
	_h_seen[h] = _frame
	var mm := _mm[_h_skin[h]]
	var slot := _h_slot[h]
	# --- transform ---------------------------------------------------------
	if _h_pos[h].distance_squared_to(pos) > 0.000025 or absf(_h_yaw[h] - yaw) > 0.002:
		_h_pos[h] = pos
		_h_yaw[h] = yaw
		mm.set_instance_transform(slot, Transform3D(Basis(Vector3.UP, yaw).scaled(Vector3.ONE * _h_scale[h]), pos))
		rs_calls += 1
	# --- pose + locomotion -------------------------------------------------
	var sp := absf(speed)
	if state == _h_state[h] and absf(sp * _h_k[h] - _h_rate[h]) <= 0.06 * _h_rate[h] + 0.02:
		return                           # same pose, same pace: nothing to send
	_h_state[h] = state
	var alt := (state & 0x80) != 0
	var pose := P_NONE
	var moving := false
	match st:
		S.WALK, S.CROSS, S.FLEE:
			moving = sp > 0.05
		S.IDLE:
			pose = P_PHONE if alt else P_NONE
		S.WAIT_CROSS:
			pose = P_WAIT
		S.REACT_LOOK:
			pose = P_POINT if alt else P_NONE
		S.REACT_CHEER:
			pose = P_JUMP if alt else P_CHEER
		S.REACT_FILM:
			pose = P_FILM
		S.DODGE:
			pose = P_DODGE_R if alt else P_DODGE_L
		S.STUMBLE:
			pose = P_STUMBLE
		S.ANGRY:
			pose = P_ANGRY
		S.SPECTATE:
			pose = P_CHEER if alt else P_CLAP
		S.KNOCKED:
			pose = P_KNOCKED
		S.GETUP:
			pose = P_GETUP
		S.SIT:
			pose = P_LIE if alt else P_SIT
	var was_moving := _h_rate[h] > 0.0
	var rate := sp * _h_k[h] if moving else 0.0
	var stamp := moving != was_moving
	if pose != _h_pose[h]:
		if _h_pose[h] >= 0:
			_h_prev[h] = _h_pose[h]
			stamp = true
		else:
			_h_prev[h] = pose                # fresh instance: no blend
			stamp = false
		_h_pose[h] = pose
	elif stamp:
		_h_prev[h] = pose
	if stamp:
		_h_pose_t[h] = _time
		_h_was[h] = 1 if was_moving else 0
	if rate != _h_rate[h]:
		# phase = x + rate * time must not jump when the pace changes
		_h_phase[h] = fposmod(_h_phase[h] + (_h_rate[h] - rate) * _time, TAU)
		_h_rate[h] = rate
	_send_custom(h)


func _send_custom(h: int) -> void:
	_mm[_h_skin[h]].set_instance_custom_data(_h_slot[h], Color(
			_h_phase[h], _h_rate[h] + (100.0 if _h_was[h] != 0 else 0.0),
			_h_pose[h] + _h_prev[h] / 32.0, _h_pose_t[h]))
	rs_calls += 1


func end_frame() -> void:
	# Hide what was not pushed this frame (gone, culled or taken over).
	if _handles.size() != _count:
		for h: int in _h_seen.size():
			if _h_seen[h] >= 0 and _h_seen[h] != _frame:
				_release(_h_id[h], h)
	drawn = _count
	# Fit the cap by adjusting the draw radius; grow back slowly when there is room.
	if in_range > max_visible:
		_radius = maxf(_radius * 0.92, 15.0)
	elif in_range < max_visible * 0.8:
		_radius = minf(_radius * 1.03 + 0.2, max_distance)
	_radius = minf(_radius, max_distance)


## Convenience for NetWorldView: draws every NPC_PEDESTRIAN proxy of `proxies`
## (NpcProxy: entity_id / npc_type / mode / position / rotation / speed /
## state / flags). Proxies without a sample yet (mode EMPTY) are skipped; the
## proxy's own `visible` is ignored so the host may hide its placeholder body.
func update_from_proxies(proxies: Array, delta: float) -> void:
	begin_frame(delta)
	for p: NpcProxy in proxies:
		if p.npc_type != NetProtocol.NPC_PEDESTRIAN or p.mode == NetInterpBuffer.Mode.EMPTY:
			continue
		push(p.entity_id, p.position, p.rotation.y, p.speed, p.state, p.flags)
	end_frame()


## Drops every instance (map change, origin shift of more than a few metres).
func clear() -> void:
	for h: int in _h_seen.size():
		if _h_seen[h] >= 0:
			_release(_h_id[h], h)


func origin_shifted(delta: Vector3) -> void:
	origin += delta
	for h: int in _h_pos.size():
		_h_pos[h] -= delta
	# Transforms are rewritten by the next push(): positions changed for everyone.
	for h: int in _h_yaw.size():
		_h_yaw[h] = -100.0


# ------------------------------------------------------- static crowds -------

## Client-only decorative spectators (not replicated, no AI): `count` figures
## at deterministic spots of `zone`, cheering with set_crowd_excitement() /
## cheer(). Use for grandstands that need more bodies than the NPC slots give.
## Returns a handle.
func add_static_crowd(zone: SpectatorZone, count: int, seed_value: int = 1) -> int:
	var z := SpectatorZone.new()
	z.polygon = zone.polygon
	z.capacity = count
	z.y = zone.y
	z.facing_yaw = zone.facing_yaw
	z.look_target = zone.look_target
	z.has_target = zone.has_target
	z.min_spacing = zone.min_spacing
	z.bake(seed_value)
	var rng := RandomNumberGenerator.new()
	rng.seed = hash([seed_value, count])
	var yaws := PackedFloat32Array()
	var thresholds := PackedFloat32Array()
	var variants := PackedInt32Array()
	for p: Vector2 in z.spots:
		var yaw := z.facing_yaw
		if z.has_target:
			yaw = atan2(-(z.look_target.x - p.x), -(z.look_target.z - p.y))
		yaws.append(yaw + rng.randf_range(-0.2, 0.2))
		thresholds.append(rng.randf_range(0.15, 0.75))
		variants.append(rng.randi() % S.VARIANT_COUNT)
	_statics.append({"zone": z, "yaw": yaws, "thr": thresholds, "variant": variants, "excitement": 0.0,
			"base_id": -1000000 * (_statics.size() + 1)})
	return _statics.size() - 1


func set_crowd_excitement(handle: int, value: float) -> void:
	_statics[handle].excitement = clampf(value, 0.0, 1.0)


## Something worth cheering happened at `global_pos`: excites static crowds in
## range (they calm down again on their own).
func cheer(global_pos: Vector3, intensity: float) -> void:
	for st: Dictionary in _statics:
		var z: SpectatorZone = st.zone
		var r := z.radius + 45.0 * intensity
		if Vector2(global_pos.x, global_pos.z).distance_squared_to(z.centre) < r * r:
			st.excitement = maxf(st.excitement, clampf(intensity, 0.0, 1.0))


func _push_static(st: Dictionary) -> void:
	var z: SpectatorZone = st.zone
	var c := Vector3(z.centre.x - origin.x, z.y - origin.y, z.centre.y - origin.z)
	st.excitement = float(st.excitement) * exp(-_dt / 4.0)
	var lim := _radius + z.radius
	if c.distance_squared_to(camera_position) > lim * lim:
		return
	var e: float = st.excitement
	var yaws: PackedFloat32Array = st.yaw
	var thr: PackedFloat32Array = st.thr
	var variants: PackedInt32Array = st.variant
	var base: int = st.base_id
	for i: int in z.spots.size():
		var p := z.spots[i]
		var state := S.SPECTATE | (variants[i] << 4) | (0x80 if e > thr[i] else 0)
		push(base - i, Vector3(p.x - origin.x, z.y - origin.y, p.y - origin.z), yaws[i], 0.0, state)


# --------------------------------------------------------------- slots -------

func _alloc(id: int, state: int) -> int:
	var variant := (state >> 4) & 7
	var skin := _variant_skin[variant]
	var slot := -1
	var free := _free[skin]
	if not free.is_empty():
		slot = free[free.size() - 1]
		free.remove_at(free.size() - 1)
		_free[skin] = free
	elif _high[skin] < _mm[skin].instance_count:
		slot = _high[skin]
		_high[skin] += 1
		_mm[skin].visible_instance_count = _high[skin]
	else:
		return -1
	var h := -1
	if not _h_free.is_empty():
		h = _h_free[_h_free.size() - 1]
		_h_free.remove_at(_h_free.size() - 1)
	else:
		h = _h_id.size()
		_h_id.append(0)
		_h_skin.append(0)
		_h_slot.append(0)
		_h_seen.append(-1)
		_h_pose.append(0)
		_h_prev.append(0)
		_h_yaw.append(0.0)
		_h_scale.append(1.0)
		_h_phase.append(0.0)
		_h_rate.append(0.0)
		_h_k.append(1.0)
		_h_was.append(0)
		_h_state.append(-1)
		_h_pose_t.append(0.0)
		_h_pos.append(Vector3.ZERO)
	_handles[id] = h
	_h_id[h] = id
	_h_skin[h] = skin
	_h_slot[h] = slot
	# Deterministic look from (id, variant): every client draws the same person.
	var hsh := hash(id * 7919 + variant * 104729)
	var shirt := SHIRTS[(hsh & 0x7FFFFFFF) % SHIRTS.size()]
	var seed_f := seed_of(hsh)
	# Height: variant sets the class (short .. tall), the id adds a few centimetres:
	# 1.60 .. 1.85 m for the 1.75 m figure.
	_h_scale[h] = skins[skin].scale * _height_scale(variant, hsh)
	_h_pos[h] = Vector3(INF, INF, INF)
	_h_yaw[h] = -100.0
	_h_phase[h] = seed_f * TAU
	_h_rate[h] = 0.0
	_h_state[h] = -1
	_h_was[h] = 0
	_h_k[h] = TAU / (skins[skin].stride_m * _h_scale[h])
	_h_pose[h] = -1
	_h_prev[h] = 0
	_h_pose_t[h] = _time - 10.0
	_mm[skin].set_instance_color(slot, Color(shirt.r, shirt.g, shirt.b, seed_f))
	return h


func _release(id: int, h: int) -> void:
	var skin := _h_skin[h]
	var slot := _h_slot[h]
	_mm[skin].set_instance_transform(slot, _hidden)
	_free[skin].append(slot)
	_handles.erase(id)
	_h_seen[h] = -1
	_h_free.append(h)


## Appearance of pedestrian `id` (for a rigged near-LOD character that should
## match the crowd figure it replaces): { shirt: Color, seed: float, scale: float, skin: int,
## outfit: int, hat: bool, long_hair: bool }.
func appearance_of(id: int, state: int) -> Dictionary:
	var variant := (state >> 4) & 7
	var hsh := hash(id * 7919 + variant * 104729)
	var skin := _variant_skin[variant] if not _variant_skin.is_empty() else 0
	var out := {
		"shirt": SHIRTS[(hsh & 0x7FFFFFFF) % SHIRTS.size()],
		"seed": seed_of(hsh),
		"scale": _height_scale(variant, hsh),
		"skin": skin,
	}
	out.merge(outfit_of(out.seed, skin < skins.size() and skins[skin].has_skirt))
	return out


static func _height_scale(variant: int, hsh: int) -> float:
	return 0.915 + 0.018 * variant + 0.016 * float((hsh >> 24) & 0xFF) / 255.0

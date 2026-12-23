class_name NpcPresenter
extends Node3D
## Everything the local player sees and touches of the NPC world, for the
## in-process sim and for a server alike (ONE path):
##
##   source (SimLoopback | NetClient) -> NetWorldView -> NpcProxy (+ NpcVisual)
##                                                    -> PedCrowdRenderer
##                                                    -> collider pool + contact sensor
##
## * Visuals: NpcVisual per vehicle, hidden beyond `vehicle_distance` and
##   capped at `max_vehicle_visuals` (the radius shrinks while over the cap);
##   pedestrians are MultiMesh instances.
## * Collisions: the bike is a Jolt body, the NPCs are not simulated bodies.
##   The `vehicle_colliders` nearest vehicles and `ped_colliders` nearest
##   pedestrians get a kinematic AnimatableBody3D on LAYER_NPC (layer 3,
##   value 4). The owner adds LAYER_NPC to the bike's collision_mask and NOT
##   to its ground_mask: wheels and ground probes never treat a roof as road.
## * Contacts: NpcContact geometry on the proxies gives `npc_hit(type,
##   closing_speed, id)` once per touch and `near_miss(speed, gap)` for a
##   fast pass without one.
##
## Keep this node at the scene origin (identity transform).

signal npc_hit(npc_type: int, closing_speed: float, npc_id: int)
signal near_miss(speed: float, gap: float)

const P := preload("res://net/net_protocol.gd")
const LAYER_NPC := 4                       ## physics layer 3
const HIT_GAP := 0.10
const MIN_HIT_SPEED := 0.8
const NEAR_GAP := 1.2
const NEAR_MIN_SPEED := 6.0

@export var vehicle_distance := 260.0
@export var max_vehicle_visuals := 40
@export var ped_distance := 110.0
@export var max_peds := 160
@export var vehicle_colliders := 12
@export var ped_colliders := 8
@export var collider_radius := 28.0
@export var ped_collider_radius := 9.0

var view: NetWorldView
var crowd: PedCrowdRenderer
var bike: Node3D
## Statistics of the last frame (debug overlay, tests).
var visible_vehicles := 0
var known_npcs := 0
var active_colliders := 0
var counts := PackedInt32Array()

var _radius := 260.0
var _bodies: Array[AnimatableBody3D] = []
var _shapes: Array[Shape3D] = []
var _slot_proxy: Array[NpcProxy] = []
var _slot_warm := PackedInt32Array()
var _slot_gap := PackedFloat32Array()      ## clearance last physics frame
var _slot_min := PackedFloat32Array()      ## closest pass while inside NEAR_GAP * 2
var _slot_closing := PackedFloat32Array()
var _slot_cool := PackedFloat32Array()
var _slot_rel := PackedFloat32Array()
var _assign_t := 0.0
var _prewarming := true
var _cand: Array[NpcProxy] = []
var _cand_d := PackedFloat32Array()


func _init() -> void:
	process_mode = Node.PROCESS_MODE_PAUSABLE
	counts.resize(P.NPC_TYPE_COUNT)


## Quality ladder hook (group "quality_listener", settings/quality.gd): draw
## caps and distances of NPC vehicles and pedestrians.
func apply_quality(preset: int = -1) -> void:
	var q := get_node_or_null(^"/root/Quality")
	if q == null or not q.has_method(&"settings"):
		return
	var s: Dictionary = q.call(&"settings", preset)
	max_vehicle_visuals = int(s.get("npc_vehicles", max_vehicle_visuals))
	vehicle_distance = float(s.get("npc_distance", vehicle_distance))
	_radius = minf(_radius, vehicle_distance)
	max_peds = int(s.get("peds", max_peds))
	if crowd != null:
		crowd.max_visible = max_peds


func _ready() -> void:
	add_to_group(&"quality_listener")
	# The exported defaults are the MINI_PC row: only another preset overrides them.
	var quality := get_node_or_null(^"/root/Quality")
	if quality != null and int(quality.get(&"current")) != 0:
		apply_quality()
	crowd = PedCrowdRenderer.new()
	crowd.name = "PedCrowd"
	crowd.max_distance = ped_distance
	crowd.max_visible = max_peds
	add_child(crowd)                      # before the view: proxies look the group up
	view = NetWorldView.new()
	view.name = "NetWorldView"
	view.npc_visual_builder = NpcVisual.build
	add_child(view)
	view.frame_advanced.connect(_on_frame)
	view.entity_removed.connect(_on_removed)
	_radius = vehicle_distance
	for i: int in vehicle_colliders + ped_colliders:
		var body := AnimatableBody3D.new()
		body.name = "NpcCollider%d" % i
		body.sync_to_physics = false
		body.collision_layer = 0
		body.collision_mask = 0
		body.set_meta(&"npc_collider", true)
		var cs := CollisionShape3D.new()
		var shape: Shape3D
		if i < vehicle_colliders:
			shape = BoxShape3D.new()
		else:
			var cap := CapsuleShape3D.new()
			cap.radius = NpcContact.PED_RADIUS
			cap.height = 1.7
			shape = cap
			cs.position.y = 0.87
		cs.shape = shape
		body.add_child(cs)
		body.position = Vector3(0.0, -500.0 - i * 4.0, 0.0)
		add_child(body)
		_bodies.append(body)
		_shapes.append(shape)
		_slot_proxy.append(null)
	var n := _bodies.size()
	_slot_warm.resize(n)
	_slot_gap.resize(n)
	_slot_min.resize(n)
	_slot_closing.resize(n)
	_slot_cool.resize(n)
	_slot_rel.resize(n)


## `src`: a SimLoopback (offline) or a NetClient (online); null detaches.
func set_source(src: Object) -> void:
	_clear_slots()
	view.clear()
	crowd.clear()
	if src is NetClient:
		view.set_client(src as NetClient)
	else:
		view.set_source(src)


# --------------------------------------------------------------- visuals ----

func _process(_delta: float) -> void:
	# Car paint textures, one per frame right after loading (see NpcVisual).
	if _prewarming:
		_prewarming = NpcVisual.prewarm_step(self)


func _on_frame(delta: float) -> void:
	var here := bike.global_position if bike != null and is_instance_valid(bike) else Vector3.ZERO
	var r2 := _radius * _radius
	var shown := 0
	for i: int in counts.size():
		counts[i] = 0
	crowd.begin_frame(delta)
	var npcs := view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		if p.mode == NetInterpBuffer.Mode.EMPTY:
			continue
		var t := p.npc_type
		if t >= 0 and t < counts.size():
			counts[t] += 1
		if t == P.NPC_PEDESTRIAN:
			crowd.push(id, p.position, p.rotation.y, p.speed, p.state, p.flags)
			continue
		# Helicopters and anything with its lights on stay visible further out.
		var far := t == P.NPC_POLICE_HELI or (t >= P.NPC_POLICE_CAR and (p.flags & P.NF_LIGHTS) != 0)
		var d2 := p.position.distance_squared_to(here)
		var hide := d2 > (r2 * 4.0 if far else r2)
		if p.culled != hide:
			p.culled = hide
		if not hide:
			shown += 1
	crowd.end_frame()
	known_npcs = npcs.size()
	visible_vehicles = shown
	# Hard cap: pull the radius in while over it, let it out again slowly.
	if shown > max_vehicle_visuals:
		_radius = maxf(60.0, _radius * 0.97)
	elif shown < max_vehicle_visuals - 4 and _radius < vehicle_distance:
		_radius = minf(vehicle_distance, _radius + 20.0 * delta)


func _on_removed(id: int) -> void:
	for i: int in _slot_proxy.size():
		var p := _slot_proxy[i]
		if p != null and (not is_instance_valid(p) or p.entity_id == id):
			_release(i)


# ------------------------------------------------------------- colliders ----

func _physics_process(delta: float) -> void:
	if bike == null or not is_instance_valid(bike) or view == null:
		return
	_assign_t -= delta
	if _assign_t <= 0.0:
		_assign_t = 0.1
		_assign()
	var bpos := bike.global_position
	var fwd := -bike.global_transform.basis.z
	var bvel: Vector3 = bike.get(&"linear_velocity")
	var active := 0
	for i: int in _bodies.size():
		var p := _slot_proxy[i]
		if p == null:
			continue
		if not is_instance_valid(p) or p.mode == NetInterpBuffer.Mode.EMPTY:
			_release(i)
			continue
		active += 1
		var body := _bodies[i]
		body.global_transform = p.global_transform
		if _slot_warm[i] > 0:
			# One step at the new place before it becomes solid: no sweep
			# from the parking spot through the world.
			_slot_warm[i] -= 1
			if _slot_warm[i] == 0:
				body.collision_layer = LAYER_NPC
			continue
		if absf(p.position.y - bpos.y) > NpcContact.MAX_DY:
			_slot_gap[i] = 99.0
			continue
		var gap := NpcContact.bike_clearance(bpos, fwd, p.position.x, p.position.z, p.rotation.y, p.npc_type)
		var closing := (_slot_gap[i] - gap) / delta if _slot_gap[i] < 50.0 else 0.0
		var rel := (bvel - p.linear_velocity).length()
		if _slot_cool[i] > 0.0:
			_slot_cool[i] -= delta
		elif gap <= HIT_GAP:
			_slot_cool[i] = 1.2
			_slot_min[i] = 99.0
			var impact := clampf(maxf(closing, _slot_closing[i]), 0.0, rel + 1.0)
			if impact >= MIN_HIT_SPEED:          # leaning on a bumper is not a collision
				npc_hit.emit(p.npc_type, impact, p.entity_id)
		elif gap < NEAR_GAP:
			if gap < _slot_min[i]:
				_slot_min[i] = gap
				_slot_rel[i] = rel
		elif _slot_min[i] < NEAR_GAP and gap > NEAR_GAP * 1.5:
			# Passed and clear again without touching.
			if _slot_rel[i] >= NEAR_MIN_SPEED and NpcContact.is_vehicle(p.npc_type):
				near_miss.emit(_slot_rel[i], _slot_min[i])
			_slot_min[i] = 99.0
		_slot_closing[i] = closing
		_slot_gap[i] = gap
	active_colliders = active


# Nearest vehicles / pedestrians get the pooled bodies; a slot keeps its NPC
# while that NPC stays in range (no churn while riding through traffic).
func _assign() -> void:
	var here := bike.global_position
	var vr2 := collider_radius * collider_radius
	var pr2 := ped_collider_radius * ped_collider_radius
	for i: int in _slot_proxy.size():
		var p := _slot_proxy[i]
		if p == null:
			continue
		if not is_instance_valid(p):
			_release(i)
			continue
		var lim := vr2 if i < vehicle_colliders else pr2
		if p.position.distance_squared_to(here) > lim * 1.3 or NpcWorld.is_idle_slot(p.npc_type, p.state):
			_release(i)
	_cand.clear()
	_cand_d.clear()
	var npcs := view.npcs
	for id: int in npcs:
		var p: NpcProxy = npcs[id]
		var t := p.npc_type
		if p.mode == NetInterpBuffer.Mode.EMPTY or t == P.NPC_POLICE_HELI:
			continue
		var d2 := p.position.distance_squared_to(here)
		if d2 > (pr2 if t == P.NPC_PEDESTRIAN else vr2) or _slot_proxy.has(p):
			continue
		if t == P.NPC_PEDESTRIAN and (p.state & 0x0F) == PedCrowdRenderer.S.KNOCKED:
			continue                        # lying on the ground: ride over
		_cand.append(p)
		_cand_d.append(d2)
	# Few candidates: selection by repeated minimum, no sort allocation.
	for _n: int in _cand.size():
		var best := -1
		for k: int in _cand.size():
			if _cand[k] != null and (best < 0 or _cand_d[k] < _cand_d[best]):
				best = k
		if best < 0:
			break
		var p := _cand[best]
		_cand[best] = null
		var ped := p.npc_type == P.NPC_PEDESTRIAN
		var slot := -1
		for i: int in (range(vehicle_colliders, _bodies.size()) if ped else range(vehicle_colliders)):
			if _slot_proxy[i] == null:
				slot = i
				break
		if slot < 0:
			continue
		_slot_proxy[slot] = p
		_slot_warm[slot] = 2
		_slot_gap[slot] = 99.0
		_slot_min[slot] = 99.0
		_slot_closing[slot] = 0.0
		_slot_cool[slot] = 0.0
		if not ped:
			var h := NpcContact.half_extents(p.npc_type)
			var box := _shapes[slot] as BoxShape3D
			var size := Vector3(h.x * 2.0, h.y - 0.25, h.z * 2.0)
			if not box.size.is_equal_approx(size):
				box.size = size
			(_bodies[slot].get_child(0) as CollisionShape3D).position.y = 0.25 + size.y * 0.5
		_bodies[slot].global_transform = p.global_transform


func _release(i: int) -> void:
	_slot_proxy[i] = null
	_bodies[i].collision_layer = 0
	_bodies[i].position = Vector3(0.0, -500.0 - i * 4.0, 0.0)


func _clear_slots() -> void:
	for i: int in _slot_proxy.size():
		if _slot_proxy[i] != null:
			_release(i)

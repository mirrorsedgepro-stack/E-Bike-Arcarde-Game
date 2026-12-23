class_name NetWorldView
extends Node3D
## Client-side replicated world: spawns and drives RemoteBikeProxy / NpcProxy
## nodes from a NetClient's snapshot signals, attaches rider rigs and VFX
## directors to remote bikes, and keeps the far-player radar for the minimap.
##
##   var view := NetWorldView.new(); add_child(view)   # at the scene origin
##   view.set_client(net_client)
##
## Keep this node at the scene origin with identity transform: proxies are
## placed in scene space (global minus the client's floating origin).
##
## Offline the same view presents the in-process world: set_source() takes any
## object with the NPC half of NetClient's surface (signals `npc_snapshot`,
## `entities_left`; `is_online()`, `server_time_ms()`, `origin`) - see
## game/sim/sim_loopback.gd. One presentation path for both modes.

signal remote_bike_spawned(proxy: RemoteBikeProxy)
signal npc_spawned(proxy: NpcProxy)
signal entity_removed(id: int)
## End of _process(): every proxy has its pose for this frame.
signal frame_advanced(delta: float)

const P := preload("res://net/net_protocol.gd")
const RIDER_SCRIPT := "res://rider/rider_rig.gd"
const VFX_SCRIPT := "res://vfx/vfx_director.gd"
const BIKE_STALE_MS := 3000.0
const NPC_STALE_MS := 4500.0

## Attach a RiderRig (if the class exists) to every remote bike.
@export var attach_riders := true
## VfxDirectors shared by the nearest remote bikes. Each one has its own
## particle budget (min 1500 est. particles), so keep this small: see
## docs/NETWORK.md 8.3.
@export_range(0, 6) var max_vfx_directors := 2
@export var remote_vfx_particle_cap := 1500
@export var remote_vfx_range_scale := 0.6
## Name tags over remote players: "Name [R|A] Lv N  TITLE". The player's
## switch is GameSettings key `hud_name_tags` (default on); this export is the
## scene's own switch (both must be on).
@export var name_tags := true
@export var name_tag_full_m := 45.0        ## fully opaque up to here
@export var name_tag_end_m := 70.0         ## gone from here on
@export var name_tag_height := 2.15        ## m above the bike origin
## A remote rider is thrown off as a ragdoll only this close to the camera and
## only over loaded ground (a streamed chunk without collision would let the
## body fall for ever); further away the rider stays on the fallen bike.
@export var ragdoll_distance := 120.0
@export_flags_3d_physics var ground_mask := 1

var client: NetClient
## What drives the view: `client`, or a loopback source (see class comment).
var source: Object
## Optional `func(proxy: NpcProxy) -> Node3D`: builds the visual of an NPC
## (game/vehicles/npc_visual.gd). Unset = NpcProxy's placeholder boxes.
var npc_visual_builder := Callable()
var bikes: Dictionary = {}             ## id -> RemoteBikeProxy
var npcs: Dictionary = {}              ## id -> NpcProxy
## Far players (1 Hz): id -> { "pos": Vector3 scene, "yaw", "info", "ms" }.
var far_players: Dictionary = {}

var _vfx: Array[Node] = []
var _vfx_timer := 0.0
var _stale_timer := 0.0
var _headless := false
var _rider_script: GDScript
var _vfx_script: GDScript
var _riders: Dictionary = {}           ## id -> rig node
var _rider_trick: Dictionary = {}      ## id -> last requested trick
var _tags: Dictionary = {}             ## id -> Label3D
var _tag_timer := 0.0
var _tags_on := true
var _lod_timer := 0.0
var _ground_tick := 0
var _ground_ray: PhysicsRayQueryParameters3D
var _rag_ok: Dictionary = {}           ## id -> may this rider ragdoll here (ground under the bike, near the camera)


func _ready() -> void:
	_headless = DisplayServer.get_name() == "headless"
	if attach_riders and ResourceLoader.exists(RIDER_SCRIPT):
		_rider_script = load(RIDER_SCRIPT) as GDScript
	if max_vfx_directors > 0 and not _headless and ResourceLoader.exists(VFX_SCRIPT):
		_vfx_script = load(VFX_SCRIPT) as GDScript
	var settings := get_node_or_null(^"/root/GameSettings")
	if settings != null and settings.has_signal(&"changed"):
		settings.connect(&"changed", _on_setting_changed)
	_read_tag_setting()


func set_client(c: NetClient) -> void:
	_unbind_source()
	if client != null:
		client.bike_snapshot.disconnect(_on_bike_snapshot)
		client.npc_snapshot.disconnect(_on_npc_snapshot)
		client.entities_left.disconnect(_on_entities_left)
		client.player_loadout.disconnect(_on_player_loadout)
		client.player_info_changed.disconnect(_on_player_info)
		client.player_mode_changed.disconnect(_on_player_info)
		client.radar.disconnect(_on_radar)
		client.disconnected.disconnect(_on_disconnected)
	client = c
	source = c
	if client != null:
		client.bike_snapshot.connect(_on_bike_snapshot)
		client.npc_snapshot.connect(_on_npc_snapshot)
		client.entities_left.connect(_on_entities_left)
		client.player_loadout.connect(_on_player_loadout)
		client.player_info_changed.connect(_on_player_info)
		client.player_mode_changed.connect(_on_player_info)
		client.radar.connect(_on_radar)
		client.disconnected.connect(_on_disconnected)


## Drives the NPC half of the view from something that is not a NetClient
## (the in-process world of a single-player map). Pass null to detach.
func set_source(src: Object) -> void:
	if client != null:
		set_client(null)
	_unbind_source()
	source = src
	if src != null:
		src.connect(&"npc_snapshot", _on_npc_snapshot)
		src.connect(&"entities_left", _on_entities_left)


func _unbind_source() -> void:
	if source != null and source != client and is_instance_valid(source):
		source.disconnect(&"npc_snapshot", _on_npc_snapshot)
		source.disconnect(&"entities_left", _on_entities_left)
	if source != client:
		source = null


## Call when the local floating origin moves (docs/ARCHITECTURE.md 6.9):
## set client.origin first, then pass new_origin - old_origin.
func origin_shifted(delta: Vector3) -> void:
	for p: RemoteBikeProxy in bikes.values():
		p.origin_shifted(delta)
	for n: NpcProxy in npcs.values():
		n.origin_shifted(delta)
	for id: int in far_players:
		far_players[id].pos -= delta


func clear() -> void:
	for id: int in bikes.keys():
		_remove(id)
	for id: int in npcs.keys():
		_remove(id)
	far_players.clear()


func get_bike(id: int) -> RemoteBikeProxy:
	return bikes.get(id)


func _process(delta: float) -> void:
	if source == null or not source.is_online():
		return
	var now: float = source.server_time_ms()
	for id: int in bikes:
		(bikes[id] as RemoteBikeProxy).advance(now, delta)
	for id: int in npcs:
		(npcs[id] as NpcProxy).advance(now, delta)
	_drive_riders()
	_stale_timer -= delta
	if _stale_timer <= 0.0:
		_stale_timer = 0.5
		_drop_stale(now)
	frame_advanced.emit(delta)
	_lod_timer -= delta
	if _lod_timer <= 0.0:
		_lod_timer = 0.5
		_update_lod()
	if not _tags.is_empty():
		_tag_timer -= delta
		if _tag_timer <= 0.0:
			_tag_timer = 0.1
			_fade_tags()
	if _vfx_script != null:
		_vfx_timer -= delta
		if _vfx_timer <= 0.0:
			_vfx_timer = 0.5
			_assign_vfx()


# ---------------------------------------------------------------- signals ---

func _on_bike_snapshot(id: int, snap: NetBikeSnapshot) -> void:
	var p: RemoteBikeProxy = bikes.get(id)
	if p == null:
		p = RemoteBikeProxy.new()
		p.entity_id = id
		p.is_npc = id > P.ID_PLAYER_LAST
		p.name = "RemoteBike%d" % id
		var entry: Dictionary = client.roster.get(id, {})
		p.player_name = str(entry.get("name", ""))
		var sp: Variant = entry.get("spec")
		p.set_loadout(str(entry.get("bike_id", "")), sp if typeof(sp) == TYPE_DICTIONARY else {})
		add_child(p)
		bikes[id] = p
		far_players.erase(id)
		_attach_rider(p)
		_attach_tag(p)
		remote_bike_spawned.emit(p)
	p.push_snapshot(snap, client.server_time_ms(), client.origin)


func _on_npc_snapshot(s: NetNpcState) -> void:
	var n: NpcProxy = npcs.get(s.id)
	# Idle slots (dormant traffic: state 255, pedestrians indoors: state
	# nibble 15) are alive on the host but not in the world: never shown.
	if NpcWorld.is_idle_slot(s.type, s.state):
		if n != null:
			_remove(s.id)
		return
	if n == null:
		n = NpcProxy.new()
		n.entity_id = s.id
		n.name = "Npc%d" % s.id
		n.visual_builder = npc_visual_builder
		add_child(n)
		npcs[s.id] = n
		npc_spawned.emit(n)
	n.push_state(s, source.server_time_ms(), source.origin)


func _on_entities_left(ids: PackedInt32Array) -> void:
	for id: int in ids:
		_remove(id)


func _on_player_loadout(id: int, bike_id: String, spec: Dictionary) -> void:
	var p: RemoteBikeProxy = bikes.get(id)
	if p != null and (not spec.is_empty() or bike_id != p.bike_id):
		p.set_loadout(bike_id, spec if not spec.is_empty() else p.spec)
		var rig: Node = _riders.get(id)
		if rig != null and rig.has_method(&"rebuild_mounts"):
			rig.call(&"rebuild_mounts")
		p.push_rider_mounts()


func _on_radar(ids: PackedInt32Array, blips: PackedVector3Array, info: PackedInt32Array) -> void:
	var now := client.server_time_ms()
	for i: int in ids.size():
		var b := blips[i]
		far_players[ids[i]] = {
			"pos": Vector3(b.x - client.origin.x, 0.0, b.z - client.origin.z),
			"yaw": b.y, "info": info[i], "ms": now}
	for id: int in far_players.keys():
		if now - float(far_players[id].ms) > 3500.0:
			far_players.erase(id)


func _on_disconnected(_text: String) -> void:
	clear()


# ---------------------------------------------------------------- helpers ---

func _remove(id: int) -> void:
	var node: Node = bikes.get(id)
	if node != null:
		for d: Node in _vfx:
			if d.call(&"get_target") == node:
				d.call(&"set_target", null)
		bikes.erase(id)
		_tags.erase(id)
		_riders.erase(id)
		_rag_ok.erase(id)
		_rider_trick.erase(id)
	else:
		node = npcs.get(id)
		npcs.erase(id)
	if node != null:
		node.queue_free()
		entity_removed.emit(id)


func _drop_stale(now: float) -> void:
	for id: int in bikes.keys():
		if now - (bikes[id] as RemoteBikeProxy).last_update_ms > BIKE_STALE_MS:
			_remove(id)
	for id: int in npcs.keys():
		if now - (npcs[id] as NpcProxy).last_update_ms > NPC_STALE_MS:
			_remove(id)


# Remote riders: a RiderRig child solves IK locally from the replicated trick
# id / phase (docs/PHASE2_CONTRACTS.md); only the compact pose crosses the wire.
func _attach_rider(p: RemoteBikeProxy) -> void:
	if _rider_script == null or p.is_npc or not _rider_script.can_instantiate():
		return
	var rig: Variant = _rider_script.new()
	if not (rig is Node3D):
		return
	(rig as Node3D).name = "RiderRig"
	# The owner's flags end a ragdoll (_drive_riders), not the rig's own timer:
	# otherwise it would re-seat while the owner still lies on the road.
	if &"auto_recover" in rig:
		rig.set(&"auto_recover", false)
	# World only: nothing (the local bike least of all) collides with a remote body.
	if &"ragdoll_layer" in rig:
		rig.set(&"ragdoll_layer", 0)
	p.add_child(rig)
	# The local player's rig owns the "player_rider" group (stunt scorer, HUD).
	if (rig as Node).is_in_group(&"player_rider"):
		(rig as Node).remove_from_group(&"player_rider")
	if (rig as Node).has_method(&"bind_bike"):
		(rig as Node).call(&"bind_bike", p)
	p.visual.set_rider_placeholder_visible(false)
	p.push_rider_mounts()
	# The rig recovers by itself when the owner's bike is reset; a bail without
	# a bike crash is ended by the owner's BF_RAGDOLL flag (see _drive_riders).
	_riders[p.entity_id] = rig


func _drive_riders() -> void:
	for id: int in _riders:
		var rig: Node = _riders[id]
		var p: RemoteBikeProxy = bikes.get(id)
		if p == null or not is_instance_valid(rig):
			continue
		if rig.has_method(&"apply_remote_state"):
			_drive_ragdoll(id, rig, p)
			rig.call(&"apply_remote_state", p.get_remote_state())
			continue
		var want: StringName = p.trick if (p.trick_phase == 1 or p.trick_phase == 2) else &""
		if want != _rider_trick.get(id, &""):
			_rider_trick[id] = want
			if want == &"":
				if rig.has_method(&"release_trick"):
					rig.call(&"release_trick")
			elif rig.has_method(&"request_trick"):
				rig.call(&"request_trick", want, p.trick_mirror)
		if rig.has_method(&"set_manual_leg_out"):
			rig.call(&"set_manual_leg_out", p.rider_leg_out if absf(p.rider_leg_out) > 0.05 else 0.0)


# The replicated ragdoll: BF_RAGDOLL says the owner's rider is off the bike
# (crash, bad trick landing, hit by a car), BF_CRASHED that the bike is down.
# The body itself is simulated here from the pose and velocity at that moment
# (17 bones of ragdoll state at 60 Hz would cost more than the bike); it ends
# when the owner is back on the bike.
func _drive_ragdoll(id: int, rig: Node, p: RemoteBikeProxy) -> void:
	if not rig.has_method(&"is_ragdolled"):
		return
	var allowed: bool = _rag_ok.get(id, false)
	if &"ragdoll_enabled" in rig and rig.get(&"ragdoll_enabled") != allowed:
		rig.set(&"ragdoll_enabled", allowed)
	var down := (p.flags & (P.BF_RAGDOLL | P.BF_CRASHED)) != 0
	var ragdolled: bool = rig.call(&"is_ragdolled")
	if ragdolled:
		if not down or p.buffer.out_snapped:
			rig.call(&"recover")
	elif allowed and p.visible and (p.flags & P.BF_RAGDOLL) != 0 and rig.has_method(&"bail"):
		# A bike crash reaches the rig through the telemetry; this is the bail
		# the bike did not cause.
		rig.call(&"bail", &"crash" if (p.flags & P.BF_CRASHED) != 0 else &"remote")


# Twice a second: how far every remote bike is from the camera (bone posing
# LOD) and whether its rider may ragdoll there.
func _update_lod() -> void:
	var cam := get_viewport().get_camera_3d() if is_inside_tree() and get_viewport() != null else null
	for id: int in bikes:
		var p: RemoteBikeProxy = bikes[id]
		var d := cam.global_position.distance_to(p.global_position) if cam != null else 0.0
		p.set_view_distance(d)


func _physics_process(_delta: float) -> void:
	if _riders.is_empty():
		return
	_ground_tick += 1
	if _ground_tick % 30 != 0:
		return
	var space := get_world_3d().direct_space_state if get_world_3d() != null else null
	if _ground_ray == null:
		_ground_ray = PhysicsRayQueryParameters3D.new()
		_ground_ray.collision_mask = ground_mask
	for id: int in _riders:
		var p: RemoteBikeProxy = bikes.get(id)
		if p == null or not p.visible or space == null:
			_rag_ok[id] = false
			continue
		if p.view_distance > ragdoll_distance:
			_rag_ok[id] = false
			continue
		var pos := p.global_position
		_ground_ray.from = pos + Vector3(0.0, 1.0, 0.0)
		_ground_ray.to = pos - Vector3(0.0, 30.0, 0.0)
		_rag_ok[id] = not space.intersect_ray(_ground_ray).is_empty()


# The nearest `max_vfx_directors` remote bikes each get a VfxDirector.
func _assign_vfx() -> void:
	if client == null:
		return
	while _vfx.size() < max_vfx_directors:
		var d: Variant = _vfx_script.new()
		if not (d is Node):
			_vfx_script = null
			return
		d.set(&"auto_find_target", false)
		d.set(&"enable_lens_droplets", false)      # screen-space: local player only
		d.set(&"enable_heat_haze", false)
		d.set(&"particle_cap", remote_vfx_particle_cap)
		d.set(&"cull_range_scale", remote_vfx_range_scale)
		(d as Node).name = "RemoteVfx%d" % _vfx.size()
		add_child(d)
		_vfx.append(d)
	var cam := get_viewport().get_camera_3d() if get_viewport() != null else null
	if cam == null:
		return
	var cam_pos := cam.global_position
	var ranked: Array = []
	for p: RemoteBikeProxy in bikes.values():
		if p.visible:
			ranked.append([p.global_position.distance_squared_to(cam_pos), p])
	ranked.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0])
	for i: int in _vfx.size():
		var target: Node3D = ranked[i][1] if i < ranked.size() else null
		if _vfx[i].call(&"get_target") != target:
			_vfx[i].call(&"set_target", target)


# ------------------------------------------------------------- name tags ----
# One Label3D per remote player (billboard, depth tested, no shadows): the
# text is built when the roster entry changes, the fade is a quantised alpha
# at 10 Hz, so a tag costs one small quad and nothing per frame.

## The tag text of a roster entry ("Mia [A] Lv 12  WHEELIE KING"). Level 0 and
## title 0 (unknown / none) are left out.
static func name_tag_text(entry: Dictionary) -> String:
	var text := str(entry.get("name", ""))
	text += " [%s]" % ("A" if int(entry.get("mode", 0)) == P.MODE_ARCADE else "R")
	var level := int(entry.get("level", 0))
	if level > 0:
		text += " Lv %d" % level
	var title := P.title_text(int(entry.get("title", 0)))
	if not title.is_empty():
		text += "\n" + title.to_upper()
	return text


func get_name_tag(id: int) -> Label3D:
	return _tags.get(id)


func _attach_tag(p: RemoteBikeProxy) -> void:
	if p.is_npc or client == null:
		return
	var tag := Label3D.new()
	tag.name = "NameTag"
	tag.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	tag.shaded = false
	tag.double_sided = false
	tag.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	tag.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	tag.font_size = 40
	tag.outline_size = 10
	tag.pixel_size = 0.0045
	tag.line_spacing = -6.0
	tag.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	tag.position = Vector3(0.0, name_tag_height, 0.0)
	tag.visible = false
	tag.text = name_tag_text(client.roster.get(p.entity_id, {}))
	p.add_child(tag)
	_tags[p.entity_id] = tag


func _refresh_tags() -> void:
	if client == null:
		return
	for id: int in _tags:
		var tag: Label3D = _tags[id]
		var text := name_tag_text(client.roster.get(id, {}))
		if tag.text != text:
			tag.text = text
		var p: RemoteBikeProxy = bikes.get(id)
		if p != null:
			p.player_name = str((client.roster.get(id, {}) as Dictionary).get("name", p.player_name))


func _on_player_info(_id: int = 0, _level: int = 0, _title: int = 0) -> void:
	_refresh_tags()


func _read_tag_setting() -> void:
	var settings := get_node_or_null(^"/root/GameSettings")
	var v: Variant = settings.call(&"get_value", "hud_name_tags") if settings != null and settings.has_method(&"get_value") else null
	_tags_on = v if v is bool else true


func _on_setting_changed(key: String) -> void:
	if key == "hud_name_tags":
		_read_tag_setting()
		_fade_tags()


func _fade_tags() -> void:
	var cam := get_viewport().get_camera_3d() if is_inside_tree() else null
	var on := name_tags and _tags_on and cam != null
	var eye := cam.global_position if cam != null else Vector3.ZERO
	var span := maxf(name_tag_end_m - name_tag_full_m, 0.1)
	for id: int in _tags:
		var tag: Label3D = _tags[id]
		var p: RemoteBikeProxy = bikes.get(id)
		if not on or p == null or not p.visible:
			tag.visible = false
			continue
		var d := eye.distance_to(p.global_position)
		# 8 alpha steps: the label mesh is rebuilt only when the step changes.
		var a := snappedf(clampf((name_tag_end_m - d) / span, 0.0, 1.0), 0.125)
		tag.visible = a > 0.0
		if a > 0.0 and not is_equal_approx(tag.modulate.a, a):
			tag.modulate.a = a
			tag.outline_modulate.a = a

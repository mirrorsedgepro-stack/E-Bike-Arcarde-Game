extends Node
## Single-player Oran Park with the living world, end to end: OranParkMap
## (chunk streaming, real collision) + MapGameplay + LivingWorld on the
## sim bundle, the bike parked at the town spawn, then moved 6 km.
##
##   godot --headless --path game --fixed-fps 120 res://tests/oran_play_test.tscn
##
## Checks: LivingWorld starts from the map's sim builder, line of sight is the
## map's WorldCollision, traffic and pedestrians are drawn around the bike and
## stand on the streamed ground, signal heads and safehouse markers exist; a
## bust lets the rider go where they stopped (not at a spawn kilometres away);
## after a quick-travel the population follows into the new chunks.
## SKIPPED (exit 0) when the map data is not installed. Exit 1 on failure.

const SAVE_PATH := "user://test_oran_play.json"
const P := preload("res://net/net_protocol.gd")
const TIMEOUT_S := 150.0

enum Phase { TOWN, BUST, TRAVEL, FAR, DONE }

var _session: OranParkMap
var _living: LivingWorld
var _bike: EBikeBody3D
var _phase := Phase.TOWN
var _t := 0.0
var _phase_t := 0.0
var _failures: PackedStringArray = []
var _passes := 0
var _wall0 := 0
var _max_v := 0
var _max_p := 0
var _ground_err := 0.0
var _ground_n := 0
var _bust_pos := Vector3.ZERO
var _far_place: StringName = &""


func _check(ok: bool, what: String) -> void:
	print("%s  %s" % ["PASS" if ok else "FAIL", what])
	if ok:
		_passes += 1
	else:
		_failures.append(what)


func _ready() -> void:
	var def := MapRegistry.get_map(&"oran_park")
	if def == null or not def.playable or not SimMapData.has_source(def):
		print("SKIP  oran_play_test: the Oran Park map data is not installed")
		print("ORAN PLAY TEST: SKIPPED")
		get_tree().quit(0)
		set_physics_process(false)
		return
	get_node(^"/root/SaveGame").use_path(SAVE_PATH)       # never the real save
	def.sim["seed"] = 4242
	_wall0 = Time.get_ticks_msec()
	_session = def.instantiate() as OranParkMap
	_session.map_def = def
	_session.add_to_group(&"map_session")
	add_child(_session)
	var map_ms := Time.get_ticks_msec() - _wall0
	var gameplay := MapGameplay.new()
	gameplay.name = "Gameplay"
	var t0 := Time.get_ticks_msec()
	_session.add_child(gameplay)
	var living_ms := Time.get_ticks_msec() - t0
	_bike = _session.bike
	_session.rider_input.enabled = false
	_session.chase_camera.set_process(false)
	_living = gameplay.living
	_check(_living != null, "LivingWorld started on Oran Park (map %d ms, gameplay + living world %d ms)" % [map_ms, living_ms])
	if _living == null:
		_finish()
		return
	var data := _living.data
	_check(data.graph.edge_count() > 100000 and data.source != "", "sim data: %d lanes from %s" % [data.graph.edge_count(), data.source])
	_check(_living.world_collision != null and _living.sim().ctx.los_override.is_valid(), "line of sight comes from the map's WorldCollision")
	_check(_living.heads.head_count > 50, "signal heads at the signalised junctions (%d controllers)" % _living.heads.head_count)
	_check(_living.safehouse_root.get_child_count() == data.safehouses.size() * 2 and data.safehouses.size() >= 10,
			"safehouse markers (%d safehouses)" % data.safehouses.size())
	for key: StringName in _session.places:
		var d := (_session.places[key] as Transform3D).origin.distance_to(_bike.global_position)
		if d > 3000.0 and _far_place == &"":
			_far_place = key


func _sample() -> void:
	var v := 0
	var peds := 0
	var bp := _bike.global_position
	var view := _living.presenter.view
	for id: int in view.npcs:
		var n: NpcProxy = view.npcs[id]
		if not n.visible:
			continue
		var d := Vector2(n.global_position.x - bp.x, n.global_position.z - bp.z).length()
		if n.npc_type <= P.NPC_BUS and d < 600.0:
			v += 1
			if d < 180.0:
				# The lane heights of the bundle against the streamed collision.
				var gy := _session.ground_height(n.global_position, NAN)
				if not is_nan(gy):
					_ground_err = maxf(_ground_err, absf(gy - n.global_position.y))
					_ground_n += 1
		elif n.npc_type == P.NPC_PEDESTRIAN and d < 350.0:
			peds += 1
	_max_v = maxi(_max_v, v)
	_max_p = maxi(_max_p, maxi(peds, _living.presenter.crowd.drawn if _living.presenter.crowd != null else 0))


func _physics_process(delta: float) -> void:
	_t += delta
	_phase_t += delta
	if _t > TIMEOUT_S:
		_check(false, "timeout in phase %d" % _phase)
		_finish()
		return
	if Engine.get_physics_frames() % 30 == 0:
		_sample()
	match _phase:
		Phase.TOWN:
			if _phase_t >= 14.0:
				_check(_max_v >= 4, "traffic around the bike in the town centre (%d vehicles within 600 m)" % _max_v)
				_check(_max_p >= 2, "pedestrians around the bike in the town centre (%d within 350 m)" % _max_p)
				_check(_ground_n > 0 and _ground_err < 1.2, "vehicles stand on the streamed ground (%d samples, worst %.2f m)" % [_ground_n, _ground_err])
				_check(_bike.global_position.y > 20.0, "the bike is on the terrain (y %.1f)" % _bike.global_position.y)
				# Stopped 150 m from the spawn, then arrested.
				var xf := _session.spawn_transform
				var away := Vector3(150.0, 0.0, 0.0)
				var p := xf.origin + away
				p.y = _session.ground_height(p, xf.origin.y) + 0.7
				if _living.data.graph.nearest_edge_fast(p, RoadGraph.MASK_ROAD, 200.0, true):
					p = _living.data.graph.sample(_living.data.graph.near_edge, _living.data.graph.near_s) + Vector3(0.0, 0.7, 0.0)
				_session.reset_bike(Transform3D(xf.basis, p))
				_next(Phase.BUST)
		Phase.BUST:
			if _phase_t >= 1.5 and _bust_pos == Vector3.ZERO:
				_bust_pos = _bike.global_position
				_living._on_busted(100)
			if _phase_t >= 1.5 + LivingWorld.BUSTED_HOLD_S + 1.0:
				var moved := _bike.global_position.distance_to(_bust_pos)
				var from_spawn := _bike.global_position.distance_to(_session.spawn_transform.origin)
				_check(moved < 8.0 and from_spawn > 60.0, "after a bust the rider is let go on the spot (moved %.1f m, %.0f m from the spawn)" % [moved, from_spawn])
				_check(_living.busts == 1, "the bust was counted")
				if _far_place == &"":
					_check(false, "no quick-travel place 3 km away")
					_finish()
					return
				_session.teleport_to(_far_place)
				_max_v = 0
				_max_p = 0
				_next(Phase.FAR)
		Phase.FAR:
			if _phase_t >= 14.0:
				var sim := _living.sim()
				var here := P.chunk_index_of(_bike.global_position.x, _bike.global_position.z)
				_check(sim._active.has(here), "the sim's active chunks followed the bike to '%s' (chunk %d)" % [_far_place, here])
				_check(_max_v >= 3, "traffic around the bike after the quick-travel (%d vehicles within 600 m)" % _max_v)
				print("      sim: awake %d, tick %s" % [sim.world.awake_count(), str(sim.tick_stats())])
				_next(Phase.DONE)
				_finish()


func _next(p: Phase) -> void:
	_phase = p
	_phase_t = 0.0


func _finish() -> void:
	set_physics_process(false)
	print("ORAN PLAY TEST: %d passed, %d failed (%.0f s simulated, %.1f s wall)" % [_passes, _failures.size(), _t, (Time.get_ticks_msec() - _wall0) / 1000.0])
	if _living != null and _living.host != null:
		_living.host.stop()
	get_tree().quit(1 if not _failures.is_empty() else 0)

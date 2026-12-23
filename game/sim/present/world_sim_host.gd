class_name WorldSimHost
extends Node
## Runs a WorldSim inside a single-player map: steps it at 30 Hz from the
## physics clock (fixed timestep accumulator, at most two catch-up ticks per
## physics frame), feeds it the local rider and publishes the NPC records to a
## SimLoopback, which NetWorldView presents exactly like a server would.
##
##   var host := WorldSimHost.new()
##   add_child(host)
##   host.start(SimMapData.for_map(def), bike)
##   view.set_source(host.loopback)
##
## Player state comes from the bike telemetry (speed, wheelie, airborne,
## crashed) plus whatever the owner writes into `player_state` (stunting,
## bike_tier, unregistered, in_venue). `covered` is one upward ray on the
## world layer every 0.25 s.

signal ticked(now_ms: int)

const GROUP := &"world_sim_host"
const STEP := 1.0 / WorldSim.NPC_HZ
const MAX_CATCH_UP := 2
const COVER_RAY := 45.0

var sim: WorldSim
var loopback := SimLoopback.new()
var bike: Node3D
var player_id := 1
## Extra state merged by the owner (kept by reference, see WorldSim.set_player).
var player_state: Dictionary = {}
var world_layer := 1
var time_of_day := 13.0
var wetness := 0.0
## Ticks run by the last physics frame (0..MAX_CATCH_UP).
var ticks_last_frame := 0

var _acc := 0.0
var _now_ms := 0
var _cover_t := 0.0
var _was_crashed := false
var _ray: PhysicsRayQueryParameters3D


func _init() -> void:
	add_to_group(GROUP)
	process_mode = Node.PROCESS_MODE_PAUSABLE
	process_physics_priority = 10          # after the bike integrated this step


## False when the data has no road graph (the map then simply stays empty).
func start(data: SimMapData, p_bike: Node3D, world_seed: int = 1) -> bool:
	bike = p_bike
	var s := WorldSim.new()
	if data == null or not s.setup(data, world_seed):
		return false
	sim = s
	loopback.online = true
	return true


func stop() -> void:
	sim = null
	loopback.online = false


func is_running() -> bool:
	return sim != null


func _physics_process(delta: float) -> void:
	ticks_last_frame = 0
	if sim == null or bike == null or not is_instance_valid(bike):
		return
	_acc += delta
	if _acc > STEP * (MAX_CATCH_UP + 1):
		_acc = STEP * MAX_CATCH_UP           # long hitch: drop the backlog, never spiral
	_cover_t -= delta
	while _acc >= STEP and ticks_last_frame < MAX_CATCH_UP:
		_acc -= STEP
		ticks_last_frame += 1
		_now_ms += roundi(STEP * 1000.0) if (sim.tick_count % 3) != 0 else 34   # 33 + 33 + 34 ms
		_feed_player()
		sim.time_of_day = time_of_day
		sim.wetness = wetness
		sim.tick(STEP, _now_ms)
		loopback.publish(sim.world, _now_ms)
		ticked.emit(_now_ms)


func _process(_delta: float) -> void:
	# The presentation clock runs smoothly between sim ticks.
	if sim != null:
		loopback.clock_ms = _now_ms + (_acc + Engine.get_physics_interpolation_fraction() / Engine.physics_ticks_per_second) * 1000.0


func _feed_player() -> void:
	var st := player_state
	var pos := bike.global_position
	var vel: Vector3 = bike.get(&"linear_velocity")
	var speed := vel.length()
	var crashed := false
	st[&"speed"] = speed
	if bike.has_method(&"get_telemetry"):
		var tel: Dictionary = bike.call(&"get_telemetry")
		var airborne: bool = tel.get("airborne", false)
		crashed = tel.get("crashed", false)
		st[&"airborne"] = airborne
		st[&"wheelie"] = not airborne and speed > 3.0 and bool(tel.get("rear_grounded", true)) and not bool(tel.get("front_grounded", true))
		st[&"crashed"] = crashed
	if _cover_t <= 0.0:
		_cover_t = 0.25
		st[&"covered"] = _covered(pos)
	sim.set_player(player_id, pos + loopback.origin, vel, st)
	if crashed and not _was_crashed:
		sim.report_event(&"crash", player_id, pos + loopback.origin, {"intensity": clampf(speed / 15.0, 0.3, 1.0)})
	_was_crashed = crashed


func _covered(pos: Vector3) -> bool:
	if not bike.is_inside_tree():
		return false
	if _ray == null:
		_ray = PhysicsRayQueryParameters3D.new()
		_ray.collision_mask = world_layer
	_ray.from = pos + Vector3(0.0, 2.2, 0.0)
	_ray.to = pos + Vector3(0.0, COVER_RAY, 0.0)
	return not bike.get_world_3d().direct_space_state.intersect_ray(_ray).is_empty()


## Forwards a gameplay event of the local rider (see WorldSim.report_event).
func report_event(kind: StringName, data: Dictionary = {}) -> void:
	if sim != null and bike != null:
		sim.report_event(kind, player_id, bike.global_position + loopback.origin, data)

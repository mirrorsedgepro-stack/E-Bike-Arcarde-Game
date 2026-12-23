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
##
## THREADING (docs/PERFORMANCE.md): with `threaded` the tick runs on a
## dedicated sim thread, never on the main thread:
##
##   main, physics frame, tick due and the sim thread idle ("the window"):
##     collect the finished tick -> feed the rider -> run posted calls
##     -> flush recorded heat signals -> hand the next tick(s) to the thread
##   sim thread:   WorldSim.tick(), then pack every due record + gone ids +
##                 the rider's heat view + counts into the back buffer
##   main, any later physics / idle frame: the tick is done -> swap buffers,
##     SimLoopback.publish_packed(), re-emit the heat signals on `mirror`
##
## The main thread never waits for a tick (a tick that is still running when
## the next one is due simply delays it; the catch-up rule is unchanged).
## Rules for main-thread code:
##   * never touch `sim` directly while a tick may be running. Use `post()`
##     (runs in the next window), `report_event()`, `mirror` (heat signals and
##     HUD view) and `stats` / `counts` (debug numbers); or call `sync()`
##     first (waits for the running tick: tools and tests only).
##   * `player_state` is main-thread only; the sim gets a copy per tick and
##     `on_footpath` is copied back.
## Without `threaded` the same code path runs the tick inline (headless
## default: tests and the dedicated server's own code are unchanged).

signal ticked(now_ms: int)

const GROUP := &"world_sim_host"
const STEP := 1.0 / WorldSim.NPC_HZ
const MAX_CATCH_UP := 2
## New (never published) NPCs handed to the presentation per sim tick: 180 / s.
const MAX_NEW_PER_TICK := 6
const P := preload("res://net/net_protocol.gd")
const COVER_RAY := 45.0

var sim: WorldSim
var loopback := SimLoopback.new()
## The most expensive hand-over to the main thread so far, usec per part
## (publish = everything connected to the loopback: proxies, new visuals).
var worst_collect: Dictionary = {}
var _known: Dictionary = {}          ## ids the presentation has been told about (sim thread)
var bike: Node3D
var player_id := 1
## Extra state merged by the owner (kept by reference, see WorldSim.set_player).
var player_state: Dictionary = {}
var world_layer := 1
var time_of_day := 13.0
var wetness := 0.0
## Ticks run by the last physics frame (0..MAX_CATCH_UP).
var ticks_last_frame := 0

## Tick on the sim thread. Default: on with a display, off headless;
## `--sim-thread=on|off` after `--` overrides. Set before start().
var threaded := false
## Main-thread face of the heat system (signals + HUD view), see HeatMirror.
var mirror := HeatMirror.new()
## Debug numbers of the last collected tick (main-thread copies).
var stats := {"mean_us": 0.0, "p99_us": 0, "max_us": 0, "samples": 0}
var counts := PackedInt32Array()
var awake_count := 0
## Main-thread cost of the last window + collect (microseconds).
var main_usec := 0
## Ticks that were due while the previous one was still running (statistics).
var late_ticks := 0

var _acc := 0.0
var _now_ms := 0
var _cover_t := 0.0
var _was_crashed := false
var _ray: PhysicsRayQueryParameters3D
var _sim_state: Dictionary = {}        ## the copy of player_state the sim owns
var _posted: Array[Callable] = []      ## main thread only
var _sigq: Array = []                  ## [signal, args...] recorded by whoever runs the sim
var _thread: Thread
var _go := Semaphore.new()
var _done := Semaphore.new()
var _quit := false
var _busy := false                     ## a job was handed over and not collected yet
var _job_times := PackedInt32Array()
var _job_tod := 13.0
var _job_wet := 0.0
# Hand-off buffers, written by the job, read by the main thread after `_done`.
var _out_records := PackedByteArray()
var _out_times := PackedInt32Array()
var _out_count := 0
var _out_gone := PackedInt32Array()
var _out_view: Dictionary = {}
var _out_stats: Dictionary = {}
var _out_counts := PackedInt32Array()
var _out_awake := 0
var _out_footpath := false
var _out_ticks := PackedInt32Array()


func _init() -> void:
	add_to_group(GROUP)
	process_mode = Node.PROCESS_MODE_PAUSABLE
	process_physics_priority = 10          # after the bike integrated this step
	threaded = DisplayServer.get_name() != "headless"
	for arg: String in OS.get_cmdline_user_args():
		if arg == "--sim-thread=on":
			threaded = true
		elif arg == "--sim-thread=off":
			threaded = false


## False when the data has no road graph (the map then simply stays empty).
func start(data: SimMapData, p_bike: Node3D, world_seed: int = 1) -> bool:
	stop()
	bike = p_bike
	var s := WorldSim.new()
	if data == null or not s.setup(data, world_seed):
		return false
	sim = s
	_sim_state = {}
	_sigq.clear()
	_posted.clear()
	_acc = 0.0
	mirror.tuning = s.heat.tuning
	mirror.view = {}
	# Heat signals fire inside the tick (sim thread) or inside a posted call:
	# record them, _flush_signals() re-emits them on the mirror (main thread).
	var q := _sigq
	s.heat.pursuit_started.connect(func(a: int, b: int) -> void: q.append([&"pursuit_started", a, b]))
	s.heat.heat_changed.connect(func(a: int, b: int, c: int, d: StringName) -> void: q.append([&"heat_changed", a, b, c, d]))
	s.heat.status_changed.connect(func(a: int, b: int) -> void: q.append([&"status_changed", a, b]))
	s.heat.escaped.connect(func(a: int, b: int, c: float) -> void: q.append([&"escaped", a, b, c]))
	s.heat.busted.connect(func(a: int, b: int) -> void: q.append([&"busted", a, b]))
	loopback.online = true
	if threaded:
		_quit = false
		_thread = Thread.new()
		_thread.start(_thread_main)
	return true


func stop() -> void:
	sync()
	if _thread != null:
		_quit = true
		_go.post()
		_thread.wait_to_finish()
		_thread = null
	if sim != null:
		sim.dispose()          # breaks the reference rings: a dropped WorldSim is not freed by itself
	sim = null
	_posted.clear()
	_sigq.clear()
	_known.clear()
	loopback.online = false


func is_running() -> bool:
	return sim != null


func _exit_tree() -> void:
	stop()


## Runs `c` on the main thread the next time the sim is idle (before the next
## tick): the way for main-thread code to call into the sim. Runs at once
## when no tick is in flight.
func post(c: Callable) -> void:
	if sim == null:
		return
	if _busy:
		_posted.append(c)
	else:
		c.call()
		_flush_signals()


## Waits for the tick in flight (if any) and publishes it. After this the sim
## may be touched directly until this node's next _physics_process. Tools and
## tests; the game itself never waits.
func sync() -> void:
	_collect(true)


func _physics_process(delta: float) -> void:
	ticks_last_frame = 0
	if sim == null or bike == null or not is_instance_valid(bike):
		return
	var t0 := Time.get_ticks_usec()
	_collect(false)
	_acc += delta
	if _acc > STEP * (MAX_CATCH_UP + 1):
		_acc = STEP * MAX_CATCH_UP           # long hitch: drop the backlog, never spiral
	_cover_t -= delta
	if _acc >= STEP:
		if _busy:
			late_ticks += 1                  # still running: next physics frame
		else:
			_window()
	main_usec = Time.get_ticks_usec() - t0


func _process(_delta: float) -> void:
	if sim == null:
		return
	if _busy:
		_collect(false)
	# The presentation clock runs smoothly between sim ticks.
	loopback.clock_ms = _now_ms + (_acc + Engine.get_physics_interpolation_fraction() / Engine.physics_ticks_per_second) * 1000.0


# The sim is idle: feed it, run what the main thread posted, start the next
# tick(s).
func _window() -> void:
	_job_times.clear()
	var tc := sim.tick_count
	while _acc >= STEP and _job_times.size() < MAX_CATCH_UP:
		_acc -= STEP
		_now_ms += roundi(STEP * 1000.0) if (tc % 3) != 0 else 34   # 33 + 33 + 34 ms
		tc += 1
		_job_times.append(_now_ms)
	ticks_last_frame = _job_times.size()
	_feed_player()
	if not _posted.is_empty():
		var calls := _posted.duplicate()
		_posted.clear()
		for c: Callable in calls:
			c.call()
	_flush_signals()
	_job_tod = time_of_day
	_job_wet = wetness
	_busy = true
	if _thread != null:
		_go.post()
	else:
		_job()
		_collect(true)


func _thread_main() -> void:
	while true:
		_go.wait()
		if _quit:
			return
		_job()
		_done.post()


# One or two ticks and the hand-off buffers. Sim thread (or inline).
func _job() -> void:
	var s := sim
	var w := s.world
	_out_records.clear()
	_out_times.clear()
	_out_gone.clear()
	_out_ticks.clear()
	var n := 0
	for t: int in _job_times:
		s.time_of_day = _job_tod
		s.wetness = _job_wet
		s.tick(STEP, t)
		# NPCs the presentation has not seen yet are let through a few per tick:
		# when the rider's chunk bubble moves, 60 - 70 of them wake in one tick,
		# and building that many proxies and visuals in one frame cost 15 - 25 ms
		# plus a 45 ms frame at their first draw. Everything at once only at the
		# very first publish (the loading frame).
		var budget := MAX_NEW_PER_TICK if not _known.is_empty() else 1 << 30
		for a: NpcAgent in w.awake:
			if w.due(a):
				if not _known.has(a.id):
					var rec := a.record
					if not NpcWorld.is_idle_slot(rec[2] & P.NPC_TYPE_MASK, rec[18]):
						if budget <= 0:
							continue          # moving agents are due again next tick, parked ones at their keyframe
						budget -= 1
					_known[a.id] = true
				_out_records.append_array(a.record)
				_out_times.append(t)
				n += 1
		if not w.gone_ids.is_empty():
			for id: int in w.gone_ids:
				_known.erase(id)
			_out_gone.append_array(w.gone_ids)
			w.gone_ids.clear()
		_out_ticks.append(t)
	_out_count = n
	var v := s.heat.get_view(player_id)
	if v.is_empty():
		_out_view = v
	else:
		v = v.duplicate()
		var g := s.heat.pursuit.get_group(int(v[&"group"]))
		v[&"shared"] = maxi(0, g.members.size() - 1) if g != null else 0
		_out_view = v
	_out_footpath = bool(_sim_state.get(&"on_footpath", false))
	_out_awake = w.awake_count()
	if (s.tick_count & 7) == 0:
		_out_stats = s.tick_stats()
		s.counts_into(_out_counts)


# Takes over a finished job: publish, signals, statistics. Main thread.
func _collect(wait: bool) -> void:
	if not _busy:
		return
	if _thread != null:
		if wait:
			_done.wait()
		elif not _done.try_wait():
			return
	_busy = false
	var t0 := Time.get_ticks_usec()
	loopback.publish_packed(_out_records, _out_times, _out_count, _out_gone)
	var t1 := Time.get_ticks_usec()
	player_state[&"on_footpath"] = _out_footpath
	if not _out_view.is_empty():
		mirror.view = _out_view
	if not _out_stats.is_empty():
		stats = _out_stats
		counts = _out_counts.duplicate()
	awake_count = _out_awake
	_flush_signals()
	var t2 := Time.get_ticks_usec()
	for t: int in _out_ticks:
		ticked.emit(t)
	var t3 := Time.get_ticks_usec()
	if t3 - t0 > int(worst_collect.get("usec", 0)):
		worst_collect = {"usec": t3 - t0, "publish": t1 - t0, "signals": t2 - t1, "ticked": t3 - t2, "records": _out_count, "gone": _out_gone.size()}


func _flush_signals() -> void:
	if _sigq.is_empty():
		return
	var q := _sigq.duplicate()
	_sigq.clear()
	for e: Array in q:
		mirror.emit_signal.callv(e)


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
	# The sim owns a copy (it reads it on its thread and writes `on_footpath`).
	var foot: Variant = _sim_state.get(&"on_footpath")
	_sim_state.merge(st, true)
	if foot != null:
		_sim_state[&"on_footpath"] = foot
	sim.set_player(player_id, pos + loopback.origin, vel, _sim_state)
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
## Applied at once when the sim is idle, else before its next tick.
func report_event(kind: StringName, data: Dictionary = {}) -> void:
	if sim != null and bike != null:
		var pos := bike.global_position + loopback.origin
		var d := data.duplicate()
		var s := sim
		var pid := player_id
		post(func() -> void: s.report_event(kind, pid, pos, d))

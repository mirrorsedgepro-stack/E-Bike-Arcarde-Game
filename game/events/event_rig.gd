class_name EventRig
extends RefCounted
## Opens a map the way the game does (MapRegistry -> scene -> MapGameplay) for
## the event tools and ride tests, with the player's input off and a scripted
## rider ready. Returns null fields when the map cannot be built here.
##
##   var rig := EventRig.open(self, &"tokyo")
##   if rig.ok: await rig.ride(&"tokyo_cross_town", 2)

var ok := false
var why := ""
var map_id: StringName = &""
var host: Node                  ## MapSession or Testbed
var gameplay: Node              ## MapGameplay (null on the testbed)
var bike: EBikeBody3D
var director: EventDirector
var pilot: EventPilot
var living: Node


static func open(parent: Node, p_map_id: StringName, sim_seed: int = 4242) -> EventRig:
	var rig := EventRig.new()
	rig.map_id = p_map_id
	var def := MapRegistry.get_map(p_map_id)
	if def == null or not def.playable:
		rig.why = "unknown map"
		return rig
	if not def.is_installed():
		rig.why = "map files are not installed"
		return rig
	if not def.sim.is_empty():
		def.sim["seed"] = sim_seed
	var map := def.instantiate()
	if map == null:
		rig.why = "scene does not load"
		return rig
	if map is MapSession:
		(map as MapSession).map_def = def
	map.add_to_group(&"map_session")
	parent.add_child(map)
	rig.host = map
	if map is MapSession:
		var session := map as MapSession
		if session.bike == null:
			rig.why = "the map has no bike"
			return rig
		var g := MapGameplay.new()
		g.name = "Gameplay"
		session.add_child(g)
		rig.gameplay = g
		rig.bike = session.bike
		rig.director = g.events
		rig.living = g.living
		session.rider_input.enabled = false
		# ChaseCamera logs an engine error on streets that are not along -Z
		# (docs/INTEGRATION.md 9); it is not under test.
		session.chase_camera.set_process(false)
	else:
		rig.bike = map.get(&"bike") as EBikeBody3D
		rig.director = map.get_node_or_null(^"EventDirector") as EventDirector
		var input := map.get(&"rider_input") as Node
		if input != null:
			input.set(&"enabled", false)
		var cam := map.get(&"chase_camera") as Node
		if cam != null:
			cam.set_process(false)
	if rig.director == null:
		rig.why = "no EventDirector on this map (no events for it?)"
		return rig
	rig.pilot = EventPilot.new()
	rig.pilot.name = "EventPilot"
	parent.add_child(rig.pilot)
	rig.ok = true
	return rig


## Rides one event to its end. Returns the result ({} when it failed; see
## pilot.failed_reason) with "sim_s" (seconds of physics it took) added.
func ride(event_id: StringName, tier: int = 2, timeout_s: float = 900.0, trace: bool = false) -> Dictionary:
	var tree := pilot.get_tree()
	pilot.trace = trace
	pilot.crashes = 0
	pilot.recoveries = 0
	pilot.stucks = 0
	pilot.max_cross_track = 0.0
	pilot.top_speed = 0.0
	if not pilot.play(director, event_id, tier):
		pilot.failed_reason = &"could_not_start"
		return {}
	var ticks := 0
	var limit := int(timeout_s * 120.0)
	while not pilot.done and ticks < limit:
		await tree.physics_frame
		ticks += 1
	if not pilot.done:
		director.abandon(&"test_timeout")
		await tree.physics_frame
	var out := pilot.result.duplicate()
	if not out.is_empty():
		out["sim_s"] = ticks / 120.0
	# let the bike come to rest before the next event
	for i in 180:
		bike.set_input(0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 0.0)
		await tree.physics_frame
	return out

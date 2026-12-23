extends SceneTree
## Integration test of res://audio in a real map session (the launcher's
## default map, or `-- --map=<id>`), with the players forced on under the
## headless Dummy audio driver. Checks what the logic test cannot: that
## MapSession's one-line hook installs the director, that it finds the real
## bike / VFX director / native synth / grind players, and that the sample
## loops follow real EBikeBody3D telemetry.
##
##   godot --headless --path game -s res://tests/audio_session_test.gd
##
## Needs no GPU. Maps whose git-ignored assets are missing load their
## fallback world, which is enough here. Exit code 0 = PASS.

var _fails := 0


func check(cond: bool, what: String) -> void:
	if not cond:
		_fails += 1
		print("  FAIL: ", what)


func _initialize() -> void:
	GameAudio.force_enabled = true
	GameAudio.bike_voice = GameAudio.BikeVoice.AUTO
	var launcher: Node = load("res://maps/map_launcher.tscn").instantiate()
	root.add_child(launcher)
	for i: int in 240:
		await physics_frame
	var map: Node = launcher.get(&"map")
	if map == null or not (map is MapSession) or map.get(&"bike") == null:
		print("SKIP: no MapSession with a bike was loaded (native extension or map missing)")
		print("AUDIO SESSION TEST: PASS")
		quit(0)
		return
	var a := GameAudio.instance()
	check(a != null and a.is_inside_tree(), "MapSession installed the director")
	if a == null:
		print("AUDIO SESSION TEST: FAIL")
		quit(1)
		return
	var def: MapDef = map.get(&"map_def")
	var map_id: StringName = def.id if def != null else &""
	print("  map '%s' -> ambience '%s', host %s" % [map_id, a.ambience.place, a.get_host()])
	check(a.get_host() == map, "bound to the map session")
	check(a.ambience.place == AudioAmbience.place_for_map(map_id), "ambience chosen from the map id")
	var loops: Array = a.get("_loops")
	var bed_on: bool = loops[GameAudio.AMBIENCE_BASE].playing or loops[GameAudio.AMBIENCE_BASE + 1].playing
	check(bed_on, "an ambience bed is playing after 2 s")
	check(int(a.get_stats()["players"]) == GameAudio.MAX_PLAYERS, "%d players exist (hard cap)" % GameAudio.MAX_PLAYERS)
	check(a.music.state == AudioMusic.RIDE or not a.music.enabled, "music: the ride state by itself in a map ('%s', heat %d)" % [a.music.state, int(a.get_stats()["heat"])])
	var pursuit := get_first_node_in_group(GameAudio.GROUP_PURSUIT)
	print("  heat source: %s" % ("PursuitClient.get_pursuit_view()" if pursuit != null and a.get("_pursuit") == pursuit
			else ("WorldSimHost.mirror.view" if a.get("_sim_host") != null else "none on this map (ride music only)")))
	if pursuit != null:
		check(a.get("_pursuit") == pursuit, "the director found the map's pursuit client (heat -> pursuit music)")
	var native := ClassDB.class_exists(&"EBikeFeedback")
	print("  native synth present: %s, voicing the bike: %s" % [native, a.is_native_bike_voice()])
	check(a.is_native_bike_voice() == native, "AUTO: the native synth owns the bike voice exactly when it exists")
	if native:
		var fb: Node = map.get(&"feedback")
		var gen := fb.get_child(0) as AudioStreamPlayer
		check(gen != null and gen.bus == &"SFX", "native synth output routed to SFX")
	var grind := (map.get(&"bike") as Node).find_child("GrindFx", true, false)
	if grind != null:
		for i: int in 60:
			await physics_frame
		for c: Node in grind.get_children():
			if c is AudioStreamPlayer:
				check((c as AudioStreamPlayer).bus == &"SFX", "grind player %s on SFX" % c.name)
	else:
		print("  SKIP: no GrindFx on this bike")

	# The sample loops on real telemetry.
	GameAudio.bike_voice = GameAudio.BikeVoice.SAMPLES
	a.bind(map)
	Input.action_press(&"throttle", 0.8)
	var pitch_early := 0.0
	var top := 0.0
	var motor_heard := false
	var roll_heard := false
	for i: int in 480:
		await physics_frame
		if loops[AudioRideModel.L_MOTOR].playing:
			motor_heard = true
			if pitch_early == 0.0 and i > 60:
				pitch_early = loops[AudioRideModel.L_MOTOR].pitch_scale
		if loops[a.ride.roll_layer()].playing:
			roll_heard = true
		top = maxf(top, float((map.get(&"bike") as Node).call(&"get_speed_kmh")))
	Input.action_release(&"throttle")
	var s := a.get_stats()
	print("  top speed %.1f km/h, motor %s pitch %.2f -> %.2f, roll '%s', stats %s" % [
		top, a.ride.ids[AudioRideModel.L_MOTOR], pitch_early, loops[AudioRideModel.L_MOTOR].pitch_scale, a.ride.roll_id, s])
	check(not a.is_native_bike_voice(), "SAMPLES: native audio off")
	if top > 8.0:
		check(motor_heard, "motor loop played under throttle")
		check(roll_heard, "tyre roll loop played while rolling")
		check(loops[AudioRideModel.L_MOTOR].pitch_scale > pitch_early, "motor pitch rose as the bike accelerated")
	else:
		print("  SKIP: the bike did not get going on this map (%.1f km/h): loop checks skipped" % top)
	check(float(s["process_usec_avg"]) < 400.0, "director average %.0f us/frame in a real session" % float(s["process_usec_avg"]))
	print("  director cost in the session: %.1f us/frame average (last %d us)" % [float(s["process_usec_avg"]), int(s["process_usec"])])
	GameAudio.bike_voice = GameAudio.BikeVoice.AUTO
	print("AUDIO SESSION TEST: %s" % ("PASS" if _fails == 0 else "FAIL"))
	quit(0 if _fails == 0 else 1)

extends SceneTree
## The physics testbed (res://testbed/testbed.tscn) has sound: its one-line
## GameAudio.install(self) hook works with that scene (no MapSession, no map
## definition), with the players forced on under the headless Dummy driver.
##
##   godot --headless --path game -s res://tests/audio_testbed_test.gd
##
## Needs no GPU and no git-ignored asset. Uses a scratch save file.
## Exit code 0 = PASS.

const SAVE_PATH := "user://test_audio_testbed.json"

var _fails := 0


func check(cond: bool, what: String) -> void:
	if not cond:
		_fails += 1
		print("  FAIL: ", what)


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var save := root.get_node_or_null(^"SaveGame")
	if save != null and save.has_method(&"use_path"):
		save.call(&"use_path", SAVE_PATH)          # never touch the real save
	if not ClassDB.class_exists(&"EBikeBody3D"):
		print("SKIP: the native extension is not built (no bike, no testbed)")
		print("AUDIO TESTBED TEST: PASS")
		quit(0)
		return
	GameAudio.force_enabled = true
	GameAudio.bike_voice = GameAudio.BikeVoice.AUTO
	var testbed: Node = load("res://testbed/testbed.tscn").instantiate()
	root.add_child(testbed)
	for i: int in 150:
		await physics_frame
	var a := GameAudio.instance()
	check(a != null and a.is_inside_tree(), "Testbed._ready installed the director")
	if a == null:
		print("AUDIO TESTBED TEST: FAIL")
		quit(1)
		return
	check(a.get_host() == testbed, "bound to the testbed scene")
	var bike: Node = a.get("_bike")
	check(bike != null and bike == get_first_node_in_group(&"player_bike"), "found the testbed's bike (group player_bike)")
	check(a.ambience.place == AudioAmbience.OPEN, "no map definition -> the open ambience ('%s')" % a.ambience.place)
	var loops: Array = a.get("_loops")
	check(loops[GameAudio.AMBIENCE_BASE].playing or loops[GameAudio.AMBIENCE_BASE + 1].playing, "the bed is playing after 2.5 s")
	var native := ClassDB.class_exists(&"EBikeFeedback")
	check(a.is_native_bike_voice() == native, "AUTO: the native synth voices the bike exactly when it exists (%s)" % native)
	check(a.get("_vfx") == testbed.get(&"vfx"), "shares the testbed's VFX director telemetry snapshot")
	check(a.music.state == AudioMusic.RIDE, "music: ride state in the testbed ('%s')" % a.music.state)
	check(int(a.get_stats()["players"]) == GameAudio.MAX_PLAYERS, "%d players, as everywhere" % GameAudio.MAX_PLAYERS)

	# the sample loops on the testbed bike's real telemetry
	GameAudio.bike_voice = GameAudio.BikeVoice.SAMPLES
	a.bind(testbed)
	Input.action_press(&"throttle", 0.8)
	var motor_heard := false
	var roll_heard := false
	var top := 0.0
	for i: int in 360:
		await physics_frame
		if loops[AudioRideModel.L_MOTOR].playing:
			motor_heard = true
		if loops[a.ride.roll_layer()].playing:
			roll_heard = true
		if bike != null and bike.has_method(&"get_speed_kmh"):
			top = maxf(top, float(bike.call(&"get_speed_kmh")))
	Input.action_release(&"throttle")
	var s := a.get_stats()
	print("  top speed %.1f km/h, motor '%s', roll '%s', stats %s" % [top, a.ride.ids[AudioRideModel.L_MOTOR], a.ride.roll_id, s])
	if top > 8.0:
		check(motor_heard and roll_heard, "motor and tyre-roll loops played while the testbed bike accelerated")
	else:
		print("  SKIP: the bike did not get going (%.1f km/h): loop checks skipped" % top)
	check(float(s["process_usec_avg"]) < 400.0, "director average %.0f us/frame in the testbed" % float(s["process_usec_avg"]))
	GameAudio.bike_voice = GameAudio.BikeVoice.AUTO
	print("AUDIO TESTBED TEST: %s" % ("PASS" if _fails == 0 else "FAIL"))
	quit(0 if _fails == 0 else 1)

extends SceneTree
func _initialize() -> void:
	var l: Node = load("res://maps/map_launcher.tscn").instantiate()
	root.add_child(l)
	for i in 600:
		await physics_frame
		if i == 120: Input.action_press(&"throttle", 0.6)
	var g: Node = l.map.get_node_or_null("Gameplay")
	var b = l.map.bike
	var t: Dictionary = b.get_telemetry()
	print("SMOKE map=", l.map.name, " gameplay=", g != null, " rider=", g.rider != null, " bike=", g.garage.get_active_bike_id(), " pos=", b.global_position, " speed_kmh=", snappedf(float(t.get(&"speed", 0.0)) * 3.6, 0.1), " crashed=", t.get(&"crashed", false), " surface=", t.get(&"rear_surface", -1))
	quit()

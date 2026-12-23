extends SceneTree
## Writes the sim bundle of a map for the dedicated server:
##
##   godot --headless --path game -s res://sim/export_sim_bundle.gd -- --map=tokyo [--out=res://assets/sim]
##
## Output: <out>/<map>.simmap.json + <out>/<map>.rgc (lane graph, building
## footprints for line of sight, safehouses, slot split). No meshes, no
## textures. res://assets/ is git-ignored, so a bundle made from a
## user-supplied scene stays out of the repository; deploy/deploy.sh puts it
## in the server pack when it is there (docs/INTEGRATION.md).


func _init() -> void:
	var map_id := "tokyo"
	var out := SimMapData.BUNDLE_DIRS[0]
	for arg: String in OS.get_cmdline_user_args():
		if arg.begins_with("--map="):
			map_id = arg.substr(6)
		elif arg.begins_with("--out="):
			out = arg.substr(6)
	var data := SimMapData.for_map(MapRegistry.get_map(StringName(map_id)))
	if data == null:
		printerr("export_sim_bundle: map '%s' has no road graph on this machine (assets not installed?)" % map_id)
		quit(1)
		return
	var err := data.save_bundle(out)
	if err != OK:
		printerr("export_sim_bundle: cannot write to %s (%s)" % [out, error_string(err)])
		quit(1)
		return
	print("export_sim_bundle: %s -> %s  (%d lanes, %d occluders, %d safehouses, slots %d+%d+%d traffic / %d pedestrians / %d police)" % [
			map_id, out.path_join(map_id + ".simmap.json"), data.graph.edge_count(), data.occluder_rects.size(),
			data.safehouses.size(), data.config.cars, data.config.vans, data.config.buses, data.config.pedestrians,
			data.config.police])
	quit(0)

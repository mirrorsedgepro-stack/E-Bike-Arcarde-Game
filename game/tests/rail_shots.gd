extends Node
## Rendered screenshots of the grind rails (needs a display: tests/rail_shots.sh
## runs it in a private virtual compositor).
##
##   godot --path game res://tests/rail_shots.tscn -- --map=testbed --out=<dir>
##   godot --path game res://tests/rail_shots.tscn -- --map=oran_park --out=<dir>
##
## testbed:   every hero zone, a grind with sparks on each material, the
##            Arcade rail highlight, the record banner.
## oran_park: the hero zones at their real sites, an OSM stair rail, a
##            guardrail, a park ledge and bench.

var _map: Node
var _bike: EBikeBody3D
var _ctl: GrindController
var _cam: Camera3D
var _out := "user://rail_shots"
var _map_id := "testbed"
var _shots := 0
var _problems: PackedStringArray = []


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			_out = a.trim_prefix("--out=")
		elif a.begins_with("--map="):
			_map_id = a.trim_prefix("--map=")
	DirAccess.make_dir_recursive_absolute(_out)
	var launcher: Node = load("res://maps/map_launcher.tscn").instantiate()
	add_child(launcher)
	_run.call_deferred(launcher)


func _frames(n: int) -> void:
	for i in n:
		await get_tree().process_frame


func _ticks(n: int) -> void:
	for i in n:
		await get_tree().physics_frame


func _shot(shot_name: String) -> void:
	await _frames(3)
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var path := "%s/%s_%s.png" % [_out, _map_id, shot_name]
	img.save_png(path)
	_shots += 1
	print("shot ", path)


func _look(from: Vector3, at: Vector3, fov := 60.0) -> void:
	_cam.fov = fov
	_cam.global_transform = Transform3D(Basis.IDENTITY, from).looking_at(at, Vector3.UP)
	_cam.make_current()
	_cam.reset_physics_interpolation()


func _run(launcher: Node) -> void:
	await _frames(20)
	_map = launcher.get(&"map")
	_bike = _map.get(&"bike")
	_ctl = _bike.get_node_or_null("GrindController") as GrindController
	if _ctl == null:
		_problems.append("the bike has no GrindController on map " + _map_id)
		_ctl = GrindKit.attach(_bike, _map_id)
	_cam = Camera3D.new()
	_cam.far = 6000.0
	add_child(_cam)
	if _map_id == "oran_park":
		await _oran()
	else:
		await _static()
	print("RAIL SHOTS: %d images, %d problems" % [_shots, _problems.size()])
	for p in _problems:
		print("  problem: ", p)
	get_tree().quit(0 if _problems.is_empty() else 1)


# ------------------------------------------------------------------ testbed ---

func _static() -> void:
	var spots := _map.find_children("Hero_*", "Node3D", true, false)
	if spots.is_empty():
		_problems.append("no hero zone on map " + _map_id)
		return
	for node in spots:
		var spot := node as HeroSpot
		var c := spot.global_position
		var r := maxf(spot.size.x, spot.size.y)
		_look(c + spot.global_basis * Vector3(-r * 0.42, r * 0.34, r * 0.5), c + Vector3(0, 0.5, 0), 62.0)
		await _shot("zone_%s" % spot.zone_id)
		_look(c + spot.global_basis * Vector3(-spot.size.x * 0.5 - 3.0, 2.2, 0.0), c + Vector3(0, 0.6, 0), 70.0)
		await _shot("zone_%s_rider_view" % spot.zone_id)
	# A grind on each material, shot from the side while the sparks fly.
	var want := {&"stainless": null, &"painted_steel": null, &"waxed_concrete": null}
	for node in spots:
		for rail in (node as HeroSpot).rails:
			var length := RailCatalog.polyline_length(GrindRailData.world_points(rail))
			if want[rail.material_type] == null and rail.kind in [&"flat", &"ledge", &"guardrail"] and length > 9.0:
				want[rail.material_type] = rail
	var handling: Node = _map.get(&"handling")
	if handling == null and _map.has_node("Gameplay"):
		handling = _map.get_node("Gameplay").get(&"handling")
	for mat: StringName in want:
		var rail: GrindRail3D = want[mat]
		if rail == null:
			if _map_id == "testbed":
				_problems.append("no long %s rail to grind" % mat)
			continue
		await _grind_shot(rail, "grind_%s" % mat)
	# Arcade highlight: glow on the rails within 25 m of the bike.
	if handling != null:
		handling.call(&"set_mode", HandlingMode.ARCADE, false)
	var first := spots[0] as HeroSpot
	_bike.call(&"reset_bike", Transform3D(first.global_basis, first.global_position + first.global_basis * Vector3(-4.0, 0.7, -6.0)))
	await _ticks(60)
	var p := _bike.global_position
	_look(p + first.global_basis * Vector3(-9.0, 5.0, 9.0), p + first.global_basis * Vector3(4.0, 0.2, -1.0), 65.0)
	await _shot("arcade_highlight_on")
	if handling != null:
		handling.call(&"set_mode", HandlingMode.REALISTIC, false)
	await _ticks(90)
	await _shot("arcade_highlight_off_realistic")
	# Record banner + toast.
	var banner := _find_banner()
	if banner == null:
		_problems.append("no RailKingBanner in the HUD")
	else:
		var chase: Camera3D = _map.get(&"chase_camera")
		if chase != null:
			chase.make_current()
		banner.debug_show(&"pump_plaza_rainbow_02", "Mack", 14.2, 18450, 0)
		await _shot("banner_king_of_the_rail")
		banner.debug_show(&"oran_podium_kink_01", "", 9.6, 7200, 1)
		await _shot("banner_personal_best_arcade")
		banner.debug_toast(&"industrial_dock_run_03", &"distance", 48.7, 0)
		await _shot("banner_new_record_toast")


func _find_banner() -> RailKingBanner:
	for n in get_tree().root.find_children("*", "Control", true, false):
		if n is RailKingBanner:
			return n
	return null


func _grind_shot(rail: GrindRail3D, shot_name: String) -> void:
	var pts := GrindRailData.world_points(rail)
	var at := RailCatalog.point_at(pts, 1.0)
	var dir := (RailCatalog.point_at(pts, 1.6) - at).normalized()
	var right := dir.cross(Vector3.UP).normalized()
	var basis := Basis(right, Vector3.UP, -dir)
	var guard := at + Vector3(0, 0.15, 0) + right * _ctl.peg_offset
	_ctl.enabled = false
	_bike.call(&"reset_bike", Transform3D(basis, guard - basis * _ctl.peg_local()))
	await _ticks(2)
	_bike.linear_velocity = dir * 10.0 + Vector3(0, -0.6, 0)
	_bike.angular_velocity = Vector3.ZERO
	_ctl.enabled = true
	_ctl._cooldown_until = 0.0
	_ctl._last_rail = null
	_ctl._touched_ground = true
	var waited := 0
	while not _ctl.is_grinding() and waited < 120:
		await get_tree().physics_frame
		waited += 1
	if not _ctl.is_grinding():
		_problems.append("%s: the bike did not lock onto %s" % [shot_name, rail.rail_id])
		return
	await _ticks(45)
	var p := _bike.global_position
	_look(p + right * 4.2 + Vector3(0, 0.9, 0) + dir * 2.4, p + Vector3(0, -0.25, 0) + dir * 0.3, 55.0)
	await _shot(shot_name)
	p = _bike.global_position
	_look(p + right * 1.6 + Vector3(0, 0.25, 0) - dir * 1.6, p + Vector3(0, -0.5, 0), 55.0)
	await _shot(shot_name + "_close")
	_ctl.request_pop_off()
	await _ticks(30)


# ---------------------------------------------------------------- oran park ---

func _settle() -> void:
	var streamer: Node = _map.get(&"streamer")
	var loader := _map.find_child("ChunkRailLoader", true, false)
	var n := 0
	while n < 1800:
		await get_tree().process_frame
		n += 1
		if n > 30 and streamer != null and int(streamer.call(&"pending_work")) == 0 and (loader == null or int(loader.call(&"pending_work")) == 0):
			break
	await _frames(20)


func _goto(ground: Vector3, heading: Vector3) -> void:
	var xf := Transform3D(Basis.looking_at(heading.normalized(), Vector3.UP), ground)
	_map.call(&"teleport_ground", xf)
	await _settle()


func _oran() -> void:
	if _map.get(&"streamer") == null:
		_problems.append("Oran Park data is not installed")
		return
	var loader := _map.find_child("ChunkRailLoader", true, false)
	if loader == null:
		_problems.append("no ChunkRailLoader in the Oran Park map")
	var spots := _map.find_children("Hero_*", "Node3D", true, false)
	if spots.size() < 6:
		_problems.append("only %d hero zones placed" % spots.size())
	for node in spots:
		var spot := node as HeroSpot
		var c := spot.global_position
		await _goto(c + spot.global_basis * Vector3(-spot.size.x * 0.5 - 6.0, 0.0, 0.0), spot.global_basis.x)
		var r := maxf(spot.size.x, spot.size.y)
		_look(c + spot.global_basis * Vector3(-r * 0.45, r * 0.36, r * 0.55), c + Vector3(0, 0.5, 0), 62.0)
		await _shot("site_%s" % spot.zone_id)
		_look(c + spot.global_basis * Vector3(-spot.size.x * 0.5 - 4.0, 2.4, spot.size.y * 0.2), c + Vector3(0, 0.6, 0), 70.0)
		await _shot("site_%s_ground" % spot.zone_id)
	# One baked rail of each family, nearest the town centre.
	var cat := RailCatalog.for_map("oran_park", String(_map.get(&"data").map_dir))
	var wanted := {"o_st_": "osm_stair_rail", "o_gr_": "osm_guard_rail", "p_br_": "bridge_guardrail", "p_ac_": "arterial_curve",
		"p_lg_": "park_ledge", "o_bn_": "park_bench"}
	var best := {}
	for key: String in cat.chunk_stats.keys():
		var parts := key.split("_")
		var cx := int(parts[0])
		var cz := int(parts[1])
		for rec: Dictionary in cat.load_chunk(cx, cz):
			var id := String(rec["rail_id"])
			var tag := id.substr(0, 5)
			if not wanted.has(tag):
				continue
			var pts: PackedVector3Array = rec["points"]
			var total := RailCatalog.polyline_length(pts)
			var mid := RailCatalog.point_at(pts, total * 0.5)
			var d := Vector2(mid.x, mid.z).length()
			if tag == "o_st_":
				d -= absf(pts[0].y - pts[pts.size() - 1].y) * 3000.0     # prefer a real drop
			if not best.has(tag) or d < float(best[tag][0]):
				best[tag] = [d, rec]
		cat.drop_chunk(cx, cz)
	for tag: String in wanted:
		if not best.has(tag):
			_problems.append("no baked rail of family %s" % tag)
			continue
		var rec: Dictionary = best[tag][1]
		var pts: PackedVector3Array = rec["points"]
		var total := RailCatalog.polyline_length(pts)
		var mid := RailCatalog.point_at(pts, total * 0.5)
		var dir := (pts[pts.size() - 1] - pts[0])
		dir.y = 0.0
		dir = dir.normalized() if dir.length() > 0.01 else Vector3.FORWARD
		var side := dir.cross(Vector3.UP)
		var ground := pts[0] - dir * 6.0 + side * 2.5
		ground.y = pts[0].y - 0.6
		await _goto(ground, dir)
		var dist := clampf(total * 0.55, 4.0, 16.0)
		_look(mid + side * dist + Vector3(0, dist * 0.45, 0) - dir * dist * 0.4, mid, 60.0)
		await _shot("%s_%s" % [wanted[tag], rec["rail_id"]])
		_look(mid - side * dist * 0.8 + Vector3(0, dist * 0.3, 0) + dir * dist * 0.5, mid, 60.0)
		await _shot("%s_%s_other_side" % [wanted[tag], rec["rail_id"]])
		print("baked %s: %s kind=%s material=%s len=%.1f drop=%.2f at %s" % [tag, rec["rail_id"], rec["kind"], rec["material"], total,
				pts[0].y - pts[pts.size() - 1].y, mid])
	if loader != null:
		print("loader stats: ", loader.get(&"stats"))

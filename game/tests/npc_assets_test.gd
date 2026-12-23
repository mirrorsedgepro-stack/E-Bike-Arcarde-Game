extends SceneTree
## Headless checks of the procedural NPC looks: the smooth crowd pedestrian
## (PedFigureMesh.build_smooth + ped_crowd.gdshader) and the procedural
## fallback traffic cars (TrafficCarMesh).
##
##   godot --headless --path game -s res://tests/npc_assets_test.gd
##
## Needs no git-ignored assets and no GPU. Triangle budgets, every variant
## builds, meshes are closed the right way round (no inside-out parts), the
## outfit table matches the shader, and the car fallback path works with the
## user's car models switched off (TrafficModels.set_assets_disabled). When
## the car models ARE installed it also checks they load; otherwise it prints
## a SKIP line for that part. Prints "NPC ASSETS: PASS" and exits 0, or lists
## the failures and exits 1.

const PED_TRI_BUDGET := 800
const CAR_TRI_BUDGET := 600

var _failures: PackedStringArray = []


func _initialize() -> void:
	_run()


func _check(cond: bool, what: String) -> bool:
	if not cond:
		_failures.append(what)
		print("  FAIL: ", what)
	return cond


func _run() -> void:
	await process_frame
	_test_pedestrians()
	_test_outfits()
	_test_car_meshes()
	await _test_car_fallback()
	TrafficCarMesh.clear_cache()
	if _failures.is_empty():
		print("NPC ASSETS: PASS")
		quit(0)
	else:
		print("NPC ASSETS: FAIL (%d)" % _failures.size())
		for f: String in _failures:
			print("  - ", f)
		quit(1)


# Signed volume of a triangle mesh, positive when the (clockwise) front faces
# point outwards, and the number of zero-area triangles.
func _measure(mesh: Mesh) -> Dictionary:
	var arrays := mesh.surface_get_arrays(0)
	var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
	var normals: PackedVector3Array = arrays[Mesh.ARRAY_NORMAL]
	var idx := PackedInt32Array()
	if arrays[Mesh.ARRAY_INDEX] != null:
		idx = arrays[Mesh.ARRAY_INDEX]
	if idx.is_empty():
		for i: int in verts.size():
			idx.append(i)
	var volume := 0.0
	var degenerate := 0
	var against := 0
	for t: int in range(0, idx.size(), 3):
		var a := verts[idx[t]]
		var b := verts[idx[t + 1]]
		var c := verts[idx[t + 2]]
		volume += a.dot(c.cross(b)) / 6.0
		var fn := (c - a).cross(b - a)
		if fn.length() < 1e-9:
			degenerate += 1
		elif fn.normalized().dot(normals[idx[t]] + normals[idx[t + 1]] + normals[idx[t + 2]]) <= 0.0:
			against += 1
	var bad_normals := 0
	var lo := Vector3(INF, INF, INF)
	var hi := -lo
	for i: int in verts.size():
		if absf(normals[i].length() - 1.0) > 0.01:
			bad_normals += 1
		lo = lo.min(verts[i])
		hi = hi.max(verts[i])
	return {"tris": idx.size() / 3, "volume": volume, "degenerate": degenerate, "against": against,
			"bad_normals": bad_normals, "lo": lo, "hi": hi, "verts": verts.size()}


# ------------------------------------------------------------ pedestrians ----

func _test_pedestrians() -> void:
	print("pedestrians")
	var skins := PedCrowdRenderer.default_skins()
	_check(skins.size() == 3, "three default skins (three draw calls)")
	var names := ["average", "slim + skirt + long hair", "stocky"]
	for i: int in skins.size():
		var mesh := skins[i].mesh
		_check(mesh.get_surface_count() == 1, "skin %d is one surface" % i)
		var m := _measure(mesh)
		_check(int(m.tris) > 400 and int(m.tris) <= PED_TRI_BUDGET, "skin %d within budget (%d triangles)" % [i, int(m.tris)])
		_check(int(m.degenerate) == 0, "skin %d has no zero-area triangles (%d)" % [i, int(m.degenerate)])
		_check(int(m.bad_normals) == 0, "skin %d normals are unit length (%d bad)" % [i, int(m.bad_normals)])
		_check(int(m.against) == 0, "skin %d: %d faces wound against their normals" % [i, int(m.against)])
		_check(float(m.volume) > 0.035 and float(m.volume) < 0.14, "skin %d faces outwards, body volume %.3f m3" % [i, float(m.volume)])
		_check(absf((m.lo as Vector3).y) < 0.01, "skin %d stands on the ground (%.3f)" % [i, (m.lo as Vector3).y])
		_check(absf((m.hi as Vector3).y - 1.775) < 0.01, "skin %d hat top at 1.775 m (%.3f)" % [i, (m.hi as Vector3).y])
		_check((m.hi as Vector3).x < 0.32 and (m.lo as Vector3).x > -0.32, "skin %d is not wider than a person" % i)
		# ids the shader reads
		var arrays := mesh.surface_get_arrays(0)
		var uv: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV]
		var uv2: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV2]
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var parts := {}
		var classes := {}
		var groups := {}
		var top_without_hat := 0.0
		for v: int in uv.size():
			parts[int(uv[v].x * 16.0)] = true
			classes[int(uv2[v].x * 8.0)] = true
			var group := int(uv2[v].y * 8.0)
			groups[group] = true
			if group == PedFigureMesh.G_ALWAYS:
				top_without_hat = maxf(top_without_hat, verts[v].y)
		_check(parts.size() == 12, "skin %d has 12 body parts (%d)" % [i, parts.size()])
		_check(classes.size() == 8, "skin %d has 8 material classes (%d)" % [i, classes.size()])
		_check(groups.has(PedFigureMesh.G_HAT) and groups.has(PedFigureMesh.G_ALWAYS), "skin %d has the hat group" % i)
		_check(groups.has(PedFigureMesh.G_SKIRT) == (i == 1) and groups.has(PedFigureMesh.G_LONG_HAIR) == (i == 1),
				"skin %d skirt / long hair geometry only on the slim build" % i)
		_check(absf(top_without_hat - PedFigureMesh.HEIGHT) < 0.01, "skin %d is %.2f m tall bare-headed (%.3f)" % [i, PedFigureMesh.HEIGHT, top_without_hat])
		_check(skins[i].material is ShaderMaterial and (skins[i].material as ShaderMaterial).shader == PedCrowdRenderer.SHADER, "skin %d uses the crowd shader" % i)
		print("  skin %d (%s): %d triangles, %d vertices" % [i, names[i], int(m.tris), int(m.verts)])
	# the cheapest skins still build
	var boxes := PedCrowdRenderer.box_skins()
	_check(boxes.size() == 3 and PedFigureMesh.triangle_count(boxes[0].mesh) == 168, "box skins: 168 triangles")
	# Heights of the figures as drawn (bare-headed).
	var lo := INF
	var hi := 0.0
	var crowd := PedCrowdRenderer.new()
	for id: int in 4000:
		var look := crowd.appearance_of(id, PedState.encode(PedState.WALK, id % 8, false))
		var h := float(look.scale) * PedFigureMesh.HEIGHT
		lo = minf(lo, h)
		hi = maxf(hi, h)
	crowd.free()
	_check(lo >= 1.59 and hi <= 1.86, "adult heights %.2f .. %.2f m" % [lo, hi])
	print("  heights %.2f .. %.2f m" % [lo, hi])
	var code := PedCrowdRenderer.SHADER.code
	_check(code.contains("INSTANCE_CUSTOM") and code.contains("foot_rise") and code.contains("OUTFIT_TABLE"), "crowd shader has the walk cycle + outfits")


func _test_outfits() -> void:
	print("outfits")
	# The table in the shader is the one in PedFigureMesh.
	var code := PedCrowdRenderer.SHADER.code
	var parts: PackedStringArray = []
	for v: int in PedFigureMesh.OUTFIT_TABLE:
		parts.append(str(v))
	_check(code.contains("int[16](%s)" % ", ".join(parts)), "shader OUTFIT_TABLE matches PedFigureMesh.OUTFIT_TABLE")
	var skins := PedCrowdRenderer.default_skins()
	_check(not skins[0].has_skirt and skins[1].has_skirt and not skins[2].has_skirt, "only the slim build wears skirts")
	_check((skins[1].material as ShaderMaterial).get_shader_parameter(&"has_skirt") == true, "has_skirt reaches the material")
	var seen := {}
	var hats := 0
	var crowd := PedCrowdRenderer.new()
	var n := 3000
	for id: int in n:
		var look := crowd.appearance_of(id, PedState.encode(PedState.IDLE, id % 8, false))
		var seed_f := float(look.seed)
		if seed_f <= 0.0 or seed_f >= 1.0:
			_check(false, "seed %f outside 0..1" % seed_f)
		# the seed survives a 32-bit float (and a 16-bit half float) round trip
		var as_f32 := PackedFloat32Array([seed_f])[0]
		if int(floor(as_f32 * 1024.0)) != int(floor(seed_f * 1024.0)):
			_check(false, "seed %f changes look after float32 rounding" % seed_f)
		var worn: Dictionary = PedCrowdRenderer.outfit_of(seed_f, true)
		if int(PedCrowdRenderer.outfit_of(seed_f, false).outfit) in [PedFigureMesh.OUTFIT_DRESS, PedFigureMesh.OUTFIT_SKIRT]:
			_check(false, "skirt outfit on a build without the skirt geometry (seed %f)" % seed_f)
		seen[int(worn.outfit)] = int(seen.get(int(worn.outfit), 0)) + 1
		if look.hat:
			hats += 1
	crowd.free()
	for o: int in PedFigureMesh.OUTFIT_COUNT:
		_check(seen.has(o), "outfit '%s' occurs" % PedFigureMesh.OUTFIT_NAMES[o])
	_check(hats > n / 10 and hats < n / 2, "some wear hats (%d of %d)" % [hats, n])
	var line: PackedStringArray = []
	for o: int in PedFigureMesh.OUTFIT_COUNT:
		line.append("%s %d%%" % [PedFigureMesh.OUTFIT_NAMES[o], roundi(100.0 * int(seen.get(o, 0)) / n)])
	print("  ", ", ".join(line), "; hats %d%%" % roundi(100.0 * hats / n))


# ------------------------------------------------------------------- cars ----

func _test_car_meshes() -> void:
	print("procedural cars")
	for style: int in TrafficCarMesh.STYLE_COUNT:
		var info := TrafficCarMesh.default_info(style)
		var label := TrafficCarMesh.STYLE_NAMES[style]
		var body := TrafficCarMesh.body_mesh(info, style)
		var all := TrafficCarMesh.combined_mesh(info, style)
		var wheel := TrafficCarMesh.wheel_mesh(float(info.wheel_radius))
		_check(TrafficCarMesh.body_mesh(info, style) == body, "%s body mesh is cached" % label)
		var m := _measure(all)
		var body_tris := TrafficCarMesh.triangle_count(body)
		var wheel_tris := TrafficCarMesh.triangle_count(wheel)
		_check(int(m.tris) == body_tris + 4 * wheel_tris, "%s combined = body + 4 wheels" % label)
		_check(int(m.tris) > 300 and int(m.tris) <= CAR_TRI_BUDGET, "%s within budget (%d triangles)" % [label, int(m.tris)])
		_check(all.get_surface_count() == 1, "%s is one surface" % label)
		_check(int(m.degenerate) == 0, "%s has no zero-area triangles (%d)" % [label, int(m.degenerate)])
		_check(int(m.bad_normals) == 0, "%s normals are unit length" % label)
		_check(int(m.against) == 0, "%s: %d faces wound against their normals" % [label, int(m.against)])
		var box_volume := float(info.length) * float(info.width) * float(info.height)
		_check(float(m.volume) > box_volume * 0.35 and float(m.volume) < box_volume * 1.5, "%s faces outwards (volume %.1f of a %.1f m3 box)" % [label, float(m.volume), box_volume])
		var size: Vector3 = (m.hi as Vector3) - (m.lo as Vector3)
		_check(absf(size.z - float(info.length)) < 0.08, "%s length %.2f m (wanted %.2f)" % [label, size.z, float(info.length)])
		_check(absf(size.x - float(info.width)) < 0.06, "%s width %.2f m (wanted %.2f)" % [label, size.x, float(info.width)])
		_check(absf(size.y - float(info.height)) < 0.03, "%s height %.2f m (wanted %.2f)" % [label, size.y, float(info.height)])
		_check(absf((m.lo as Vector3).y) < 0.005, "%s wheels touch the ground" % label)
		var classes := {}
		for uv: Vector2 in (all.surface_get_arrays(0)[Mesh.ARRAY_TEX_UV] as PackedVector2Array):
			classes[int(uv.x * 8.0)] = true
		_check(classes.size() == 8, "%s has paint, glass, both lights, trim, tyre and rim (%d classes)" % [label, classes.size()])
		print("  %s: %d triangles (body %d + 4 x %d)" % [label, int(m.tris), body_tris, wheel_tris])
	_check(TrafficCarMesh.material() == TrafficCarMesh.material(), "one shared material")
	var styles := {}
	for id: String in TrafficModels.ids():
		for paint: Color in TrafficModels.PAINTS:
			styles[TrafficCarMesh.style_for(TrafficModels.get_model(id), paint)] = true
	_check(styles.size() == TrafficCarMesh.STYLE_COUNT, "registry ids x paints give all %d styles (%d)" % [TrafficCarMesh.STYLE_COUNT, styles.size()])


func _test_car_fallback() -> void:
	print("fallback without the car models")
	var installed_before := TrafficModels.installed_ids().size()
	TrafficModels.set_assets_disabled(true)
	_check(TrafficModels.installed_ids().is_empty(), "set_assets_disabled(true): nothing reports installed")
	var patched := 0
	for id: String in TrafficModels.ids():
		var info := TrafficModels.get_model(id)
		_check(not bool(info.installed) and float(info.length) > 3.0, "%s falls back to registry dimensions" % id)
		# the game's car node
		var car := TrafficCarVisual.new()
		car.model_id = id
		car.paint = TrafficModels.PAINTS[1]
		root.add_child(car)
		await process_frame
		_check(not car.is_model_loaded(), "%s: TrafficCarVisual does not load a model" % id)
		_check(car.get_wheel_count() == 4, "%s: fallback has four wheels" % id)
		_check(car.get_child_count() > 0, "%s: fallback shows something" % id)
		car.set_lights(true, true)
		car.set_wheel_state(1.0, 0.2)
		if car.find_child("ProcBody", true, false) != null:
			patched += 1
		car.queue_free()
		# the builder, as a drop-in
		var holder := Node3D.new()
		root.add_child(holder)
		var built := TrafficCarMesh.build_into(holder, info, TrafficModels.PAINTS[3])
		_check(built.body is MeshInstance3D and (built.wheels as Array).size() == 4 and (built.front as Array).size() == 4
				and (built.wheel_rest as Array).size() == 4, "%s: build_into gives a body and four wheels" % id)
		_check(built.front[0] and built.front[1] and not built.front[2] and not built.front[3], "%s: front wheels first" % id)
		var wheel: Node3D = built.wheels[0]
		_check(absf(wheel.position.y - float(info.wheel_radius)) < 0.001 and wheel.position.x < 0.0 and wheel.position.z < 0.0,
				"%s: Wheel_FL sits front left on the ground" % id)
		TrafficCarMesh.set_lights(built.body, true, true)
		_check((built.body as MeshInstance3D).get_instance_shader_parameter(&"lights") == Vector2(1.0, 1.0), "%s: lights reach the body" % id)
		holder.queue_free()
		await process_frame
	print("  TrafficCarVisual draws %s" % ("the procedural car" if patched == TrafficModels.ids().size()
			else "its box placeholder (TrafficCarMesh not wired in: see docs/ASSETS.md)"))
	TrafficModels.set_assets_disabled(false)
	_check(TrafficModels.installed_ids().size() == installed_before, "set_assets_disabled(false) restores the installed models")
	if installed_before == 0:
		print("  SKIP: user car models not installed (game/assets/models/cars): model loading not checked")
		return
	for id: String in TrafficModels.installed_ids():
		var car := TrafficCarVisual.new()
		car.model_id = id                 # no repaint: its texture cache would outlive the renderer at exit
		root.add_child(car)
		await process_frame
		_check(car.is_model_loaded(), "%s: installed model is used" % id)
		car.queue_free()
		await process_frame
	print("  %d installed car models load" % installed_before)

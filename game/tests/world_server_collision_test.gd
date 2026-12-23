extends Node3D
## Headless test of game/server/world_collision.gd on the installed Oran Park
## server subset: heights and surfaces against the files, line of sight
## against known building footprints and against Jolt ray casts on the
## client's building colliders, chunk activation / unloading, performance.
##
##   godot --headless --path game res://tests/world_server_collision_test.tscn
##
## Exit code 0 = pass (or skipped: map data not installed), 1 = fail.

var failures: PackedStringArray = []
var checks := 0


func check(ok: bool, what: String) -> void:
	checks += 1
	print("%s  %s" % ["PASS" if ok else "FAIL", what])
	if not ok:
		failures.append(what)


func _ready() -> void:
	_run.call_deferred()


func _run() -> void:
	var wc := WorldCollision.new()
	if not wc.open() or not FileAccess.file_exists(wc.map_dir.path_join("chunks/collision/chunk_08_08_bld.json")):
		print("SKIP  world_server_collision_test: the Oran Park server subset is not installed (tools/install_oran_park.sh --server)")
		get_tree().quit(0)
		return
	var rng := RandomNumberGenerator.new()
	rng.seed = 11

	# ---- activation -----------------------------------------------------------
	var ring := PackedInt32Array()
	for cz in range(7, 10):
		for cx in range(7, 10):
			ring.append(cz * 16 + cx)
	var mem0 := OS.get_static_memory_usage()
	var t0 := Time.get_ticks_usec()
	wc.set_active_chunks(ring)
	var load_ms := (Time.get_ticks_usec() - t0) / 1000.0
	var mem1 := OS.get_static_memory_usage()
	var bytes := 0
	for id in ring:
		bytes += wc.chunk_bytes(id)
	print("    9 town chunks: %.1f ms to load (%.1f ms each), %d buildings, %.0f KiB of arrays per chunk, %.0f KiB static memory per chunk" % [
			load_ms, load_ms / 9.0, wc.stats["buildings"], bytes / 9.0 / 1024.0, (mem1 - mem0) / 9.0 / 1024.0])
	check(wc.active_chunk_count() == 9 and wc.is_loaded(8 * 16 + 8), "set_active_chunks loads the listed chunks")
	check(is_nan(wc.height_at(Vector3(3500.0, 0.0, 0.0))) and wc.line_of_sight(Vector3(3400, 80, 0), Vector3(3600, 80, 0)),
			"inactive chunks: height NAN, line of sight clear")

	# ---- heights and surfaces against the files ---------------------------------
	var hb := FileAccess.get_file_as_bytes(wc.map_dir.path_join("server/heightfields/chunk_08_08.h16"))
	var sb := FileAccess.get_file_as_bytes(wc.map_dir.path_join("server/heightfields/chunk_08_08.s8"))
	var worst := 0.0
	var s_bad := 0
	for i in 500:
		var ix := rng.randi_range(0, 64)
		var iz := rng.randi_range(0, 64)
		var p := Vector3(ix * 15.625, 0.0, iz * 15.625)
		var want := -32.0 + float(hb.decode_u16((iz * 65 + ix) * 2)) / 65535.0 * 512.0
		var in_pad := false          # the pump track's pad is in this chunk: the venue floor, not the field
		for vpad: Object in wc.pads:
			in_pad = in_pad or (vpad.call(&"outer_rect") as Rect2).grow(1.0).has_point(Vector2(p.x, p.z))
		if ix < 64 and iz < 64 and not in_pad:
			worst = maxf(worst, absf(wc.height_at(p + Vector3(0.001, 0, 0.001)) - want))
		var raw := sb[iz * 65 + ix]
		var ws := 6 if raw == 255 else raw
		if wc.surface_at(p) != ws:
			s_bad += 1
	check(worst < 0.01, "height_at() = .h16 at the nodes outside the venue pads (worst %.4f m)" % worst)
	check(s_bad == 0, "surface_at() = .s8 at the nodes")
	check(absf(wc.height_at(Vector3(999.99, 0, 500.0)) - wc.height_at(Vector3(1000.01, 0, 500.0))) < 0.02, "heights are continuous across a chunk border")
	# Against the client's full-resolution tile (which is 0.08 m lower under sealed roads).
	var data := WorldData.new()
	var have_client := data.open()
	if have_client:
		var diff_sum := 0.0
		var diff_max := 0.0
		for i in 2000:
			var x := rng.randf_range(0.0, 999.0)
			var z := rng.randf_range(0.0, 999.0)
			var d := absf(wc.height_at(Vector3(x, 0, z)) - data.natural_height(x, z))
			diff_sum += d
			diff_max = maxf(diff_max, d)
		print("    65 x 65 server field vs 512 x 512 client tile in chunk (8, 8): mean |dh| %.3f m, max %.2f m" % [diff_sum / 2000.0, diff_max])
		check(diff_sum / 2000.0 < 0.5, "server heights follow the client terrain (mean difference %.3f m)" % (diff_sum / 2000.0))

	# ---- line of sight against known footprints ---------------------------------
	var doc: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(wc.map_dir.path_join("chunks/collision/chunk_08_08_bld.json")))
	var blocked := 0
	var over := 0
	var inside := 0
	var n := 0
	for b: Dictionary in doc["buildings"]:
		var fp: Array = b["fp"]
		if fp.size() != 4 or n >= 200:
			continue
		n += 1
		var c := Vector2.ZERO
		for p: Array in fp:
			c += Vector2(p[0], p[1])
		c /= 4.0
		var a: Array = b["aabb"]
		var mid := (float(b["y0"]) + float(b["ycol"])) * 0.5
		var w := Vector3(float(a[0]) - 3.0, mid, c.y)
		var e := Vector3(float(a[2]) + 3.0, mid, c.y)
		if not wc.line_of_sight(w, e, false):
			blocked += 1
		var top := float(b["ycol"]) + 0.5
		if wc.line_of_sight(Vector3(float(a[0]) - 0.3, top, c.y), Vector3(float(a[2]) + 0.3, top, c.y), false):
			over += 1
		if not wc.building_at(Vector3(c.x, 0, c.y)).is_empty():
			inside += 1
	check(n >= 100 and blocked == n, "a segment through a building at mid height is blocked (%d of %d)" % [blocked, n])
	check(over >= n * 0.8, "a segment 0.5 m above the collision top is clear of that building (%d of %d; the rest clip a neighbour)" % [over, n])
	check(inside == n, "building_at() finds the footprint under its centroid (%d of %d)" % [inside, n])
	var hill := wc.height_at(Vector3(500, 0, 500))
	check(not wc.line_of_sight(Vector3(400, hill - 30.0, 500), Vector3(600, hill - 30.0, 500)), "terrain blocks a segment below ground")
	check(wc.line_of_sight(Vector3(400, 400.0, 500), Vector3(600, 400.0, 500)), "a segment high above everything is clear")

	# ---- against Jolt ray casts on the client's building colliders --------------
	var agree := 0
	var total := 0
	var phys_blocked := 0
	if have_client:
		var streamer := ChunkStreamer.new()
		streamer.data = data
		streamer.build_visuals = false
		streamer.skyline_radius = 0
		streamer.detail_radius = 0
		add_child(streamer)
		streamer.load_around_blocking(Vector3(500, 90, 500))
		await get_tree().physics_frame
		await get_tree().physics_frame
		var space := get_world_3d().direct_space_state
		for i in 3000:
			var a := Vector3(rng.randf_range(60.0, 940.0), 0.0, rng.randf_range(60.0, 940.0))
			var ang := rng.randf() * TAU
			var b := a + Vector3(cos(ang), 0.0, sin(ang)) * rng.randf_range(20.0, 220.0)
			if b.x < 5.0 or b.z < 5.0 or b.x > 995.0 or b.z > 995.0:
				continue
			# An end point inside a building: the prism (solid) blocks, a ray cast from
			# inside a triangle mesh (back faces) does not. Not comparable.
			if not wc.building_at(a).is_empty() or not wc.building_at(b).is_empty():
				continue
			a.y = wc.height_at(a) + rng.randf_range(1.0, 6.0)
			b.y = wc.height_at(b) + rng.randf_range(1.0, 6.0)
			# Physics: first building hit along the segment (skip terrain and road pieces).
			var hit_building := false
			var exclude: Array[RID] = []
			for k in 24:
				var q := PhysicsRayQueryParameters3D.create(a, b, 1)
				q.exclude = exclude
				q.hit_from_inside = true
				var hit := space.intersect_ray(q)
				if hit.is_empty():
					break
				if (hit.collider as Object).get_meta(&"kind", &"") == &"building":
					hit_building = true
					break
				exclude.append(hit.rid)
			total += 1
			if hit_building:
				phys_blocked += 1
			if wc.line_of_sight(a, b, false) == (not hit_building):
				agree += 1
			elif total - agree <= 6:
				print("    disagreement: a %s b %s physics blocked %s, building_at(a) %s, building_at(b) %s" % [a, b, hit_building, wc.building_at(a), wc.building_at(b)])
		streamer.queue_free()
		print("    buildings-only line of sight vs Jolt ray casts on the collision prisms: %d of %d agree (%.2f %%), %d blocked" % [
				agree, total, 100.0 * agree / maxf(total, 1), phys_blocked])
		check(total > 1500 and agree >= total * 0.985 and phys_blocked > total * 0.2, "line_of_sight agrees with physics ray casts (%.2f %%)" % (100.0 * agree / maxf(total, 1)))

	# ---- performance --------------------------------------------------------------
	var segs: Array = []
	for i in 20000:
		var a := Vector3(rng.randf_range(-900.0, 1900.0), 0.0, rng.randf_range(-900.0, 1900.0))
		var ang := rng.randf() * TAU
		var b := a + Vector3(cos(ang), 0.0, sin(ang)) * rng.randf_range(30.0, 300.0)
		b.x = clampf(b.x, -990.0, 1990.0)
		b.z = clampf(b.z, -990.0, 1990.0)
		a.y = wc.height_at(a) + 1.2
		b.y = wc.height_at(b) + 1.2
		segs.append(a)
		segs.append(b)
	t0 = Time.get_ticks_usec()
	var clear := 0
	for i in range(0, segs.size(), 2):
		if wc.line_of_sight(segs[i], segs[i + 1]):
			clear += 1
	var us_los := float(Time.get_ticks_usec() - t0) / 20000.0
	t0 = Time.get_ticks_usec()
	var acc := 0.0
	for i in range(0, segs.size(), 2):
		acc += wc.height_at(segs[i])
	var us_h := float(Time.get_ticks_usec() - t0) / 20000.0
	t0 = Time.get_ticks_usec()
	var sacc := 0
	for i in range(0, segs.size(), 2):
		sacc += wc.surface_at(segs[i])
	var us_s := float(Time.get_ticks_usec() - t0) / 20000.0
	print("    20,000 eye-level segments of 30-300 m in town: %.1f us per line_of_sight (%d %% clear), %.2f us per height_at, %.2f us per surface_at" % [
			us_los, int(100.0 * clear / 20000.0), us_h, us_s])
	check(us_los < 150.0, "line_of_sight costs under 150 us (%.1f us)" % us_los)
	check(us_h < 5.0 and us_s < 5.0, "height_at / surface_at cost under 5 us")

	# ---- pads -----------------------------------------------------------------------
	var pad := WorldPad.make(&"test", Rect2(400.0, 400.0, 100.0, 100.0), 150.0, 20.0)
	var wc2 := WorldCollision.new()
	wc2.open()
	wc2.set_pads([pad])
	wc2.set_active_chunks(PackedInt32Array([8 * 16 + 8]))
	check(absf(wc2.height_at(Vector3(450, 0, 450)) - (150.0 - pad.sink)) < 0.05 and absf(wc2.height_at(Vector3(700, 0, 700)) - wc.height_at(Vector3(700, 0, 700))) < 0.001,
			"terrain pads are applied to the height field")

	# ---- venue pads (ServerVenuePads: installed by open()) ----------------------------
	var wv := WorldCollision.new()
	wv.open()
	check(wv.map_id == "oran_park" and wv.pads.size() == 3, "open() installs the three Oran Park venue pads (%d)" % wv.pads.size())
	var vp_raw := WorldCollision.new()
	vp_raw.open()
	vp_raw.set_pads([])
	wv.lazy = true
	vp_raw.lazy = true
	var vp_origins := {&"pump_track": Vector2(48, 152), &"race_circuit": Vector2(572, -4292), &"mx_track": Vector2(-4036, 820)}
	var vp_flat_ok := true
	var vp_blend_ok := true
	var vp_relief := PackedStringArray()
	for sp: ServerVenuePads.Pad in wv.pads:
		var vp_o: Vector2 = vp_origins.get(sp.id, Vector2.INF)
		vp_flat_ok = vp_flat_ok and vp_o != Vector2.INF and sp.rect.has_point(vp_o)
		var vp_lo := 1.0e9
		var vp_hi := -1.0e9
		var vp_nlo := 1.0e9
		var vp_nhi := -1.0e9
		for vp_k in 400:
			var vp_q := sp.rect.position + Vector2(rng.randf(), rng.randf()) * sp.rect.size
			var vp_h := wv.height_at(Vector3(vp_q.x, 0, vp_q.y))
			var nat := vp_raw.height_at(Vector3(vp_q.x, 0, vp_q.y))
			vp_lo = minf(vp_lo, vp_h); vp_hi = maxf(vp_hi, vp_h); vp_nlo = minf(vp_nlo, nat); vp_nhi = maxf(vp_nhi, nat)
		vp_flat_ok = vp_flat_ok and absf(vp_lo - (sp.y + sp.lift)) < 0.001 and absf(vp_hi - (sp.y + sp.lift)) < 0.001
		vp_relief.append("%s floor %.2f m (field under it %.1f .. %.1f m)" % [sp.id, sp.y + sp.lift, vp_nlo, vp_nhi])
		# Outside the blend margin nothing changes; at the vp_edge the terrain meets the pad level.
		var vp_far := Vector3(sp.rect.end.x + sp.margin + 5.0, 0, sp.rect.get_center().y)
		var vp_edge := Vector3(sp.rect.end.x + 0.01, 0, sp.rect.get_center().y)
		vp_blend_ok = vp_blend_ok and absf(wv.height_at(vp_far) - vp_raw.height_at(vp_far)) < 0.001 and absf(wv.height_at(vp_edge) - sp.y) < 0.05
		# Eye level across the whole platform: the levelled floor never hides vp_a rider.
		var vp_a := Vector3(sp.rect.position.x + 2.0, sp.y + sp.lift + 1.2, sp.rect.position.y + 2.0)
		var vp_b := Vector3(sp.rect.end.x - 2.0, sp.y + sp.lift + 1.2, sp.rect.end.y - 2.0)
		vp_flat_ok = vp_flat_ok and wv.line_of_sight(vp_a, vp_b)
		vp_flat_ok = vp_flat_ok and wv.building_at(Vector3(vp_o.x, 0, vp_o.y)).is_empty()
	print("    " + "; ".join(vp_relief))
	check(vp_flat_ok, "inside each venue footprint the server height is the venue floor (pad level + lift), the vp_origins pump (48,152), race (572,-4292), MX (-4036,820) are on it, and eye-level sight across the platform is clear")
	check(vp_blend_ok, "the pads blend into the terrain at the footprint edge and leave it alone beyond the margin")
	# Against the clients' own pads (needs the full map data: 513 x 513 height tiles).
	var wd := WorldData.new()
	if wd.open() and not is_nan(wd.natural_height(48.0, 152.0)):
		var vp_client_pads := OranParkMap.venue_pads(wd)
		var vp_same := vp_client_pads.size() == wv.pads.size()
		var vp_worst := 0.0
		var vp_rows := PackedStringArray()
		for cp: WorldPad in vp_client_pads:
			var vp_found := false
			for sp: ServerVenuePads.Pad in wv.pads:
				if sp.id == cp.id:
					vp_found = true
					vp_same = vp_same and sp.rect.is_equal_approx(cp.rect) and is_equal_approx(sp.margin, cp.margin) \
							and is_equal_approx(sp.lift, float(OranParkMap.VENUE_SITES[cp.id]["lift"]))
					vp_worst = maxf(vp_worst, absf(sp.y - cp.y))
					vp_rows.append("%s client %.2f server %.2f" % [cp.id, cp.y, sp.y])
					# The client's graded terrain in the margin, 3 m off the footprint.
					wd.add_pad(cp)
			vp_same = vp_same and vp_found
		print("    pad levels: " + "; ".join(vp_rows))
		check(vp_same and vp_worst < 0.011, "ServerVenuePads.BUILTIN equals OranParkMap.venue_pads(): footprints, margins, lifts, levels (worst %.3f m)" % vp_worst)
		var vp_dmax := 0.0
		for cp: WorldPad in vp_client_pads:
			for vp_k in 200:
				var vp_q := cp.rect.position + Vector2(rng.randf(), rng.randf()) * cp.rect.size
				# client: terrain sunk under the venue's own floor; the floor is pad level + lift
				var vp_floor_y: float = cp.y + float(OranParkMap.VENUE_SITES[cp.id]["lift"])
				vp_dmax = maxf(vp_dmax, absf(wv.height_at(Vector3(vp_q.x, 0, vp_q.y)) - vp_floor_y))
				vp_dmax = maxf(vp_dmax, absf(wd.ground_height(vp_q.x, vp_q.y) - (cp.y - cp.sink * smoothstep(0.0, cp.inner, minf(minf(vp_q.x - cp.rect.position.x, cp.rect.end.x - vp_q.x), minf(vp_q.y - cp.rect.position.y, cp.rect.end.y - vp_q.y))))))
		check(vp_dmax < 0.011, "600 random points on the three platforms: server height = the client's venue floor (max %.3f m)" % vp_dmax)
	else:
		print("SKIP  client height tiles not installed: BUILTIN pad levels not compared with OranParkMap.venue_pads()")

	# ---- unloading -------------------------------------------------------------------
	wc.set_active_chunks(PackedInt32Array([8 * 16 + 8]))
	check(wc.active_chunk_count() == 1 and wc.stats["chunks_unloaded"] == 8 and is_nan(wc.height_at(Vector3(-500, 0, 500))), "chunks that left the list are unloaded")
	wc.set_active_chunks(PackedInt32Array())
	check(wc.active_chunk_count() == 0 and wc.stats["buildings"] == 0 and wc._spill.is_empty(), "everything unloads (no index entries left)")
	wc.lazy = true
	check(not is_nan(wc.height_at(Vector3(-2500, 0, 2500))) and wc.active_chunk_count() == 1, "lazy mode loads a chunk on first query")

	print("%s  world_server_collision_test: %d checks, %d failed" % ["PASS" if failures.is_empty() else "FAIL", checks, failures.size()])
	for f in failures:
		print("  failed: " + f)
	get_tree().quit(0 if failures.is_empty() else 1)

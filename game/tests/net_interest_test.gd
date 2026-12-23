extends SceneTree
## 16x16 chunk interest manager, NPC world (activation / hibernation / pooling /
## budgets / deterministic ids) and shared pursuit state: pure-logic tests.
##   godot --headless --path game -s res://tests/net_interest_test.gd

const P := preload("res://net/net_protocol.gd")

var t := NetTestUtil.new()


# Centre of chunk (cx, cz) in global coordinates.
func _c(cx: int, cz: int) -> Vector2:
	return Vector2(-8000.0 + cx * 1000.0 + 500.0, -8000.0 + cz * 1000.0 + 500.0)


func _initialize() -> void:
	t.begin("grid convention matches ARCHITECTURE.md 6.1")
	t.eq(InterestManager.chunk_of(-8000.0, -8000.0), 0, "world min corner -> (0,0)")
	t.eq(InterestManager.chunk_of(7999.9, 7999.9), 255, "world max corner -> (15,15)")
	t.eq(InterestManager.chunk_of(0.0, 0.0), 8 * 16 + 8, "origin -> (8,8)")
	t.eq(InterestManager.chunk_of(-0.001, 0.0), 8 * 16 + 7, "just west of origin -> (7,8)")
	t.eq(InterestManager.chunk_of(-7000.0, -8000.0), 1, "cx grows east")
	t.eq(InterestManager.chunk_of(-8000.0, -7000.0), 16, "cz grows south")
	t.eq(InterestManager.chunk_of(-99999.0, 99999.0), 15 * 16, "out of world clamps")
	t.eq(InterestManager.chunk_origin(8 * 16 + 8), Vector2(0, 0), "origin of (8,8)")
	t.eq(InterestManager.chunk_distance(0, 255), 15, "chebyshev")
	t.eq(P.chunk_index_of(1234.0, -5678.0), InterestManager.chunk_of(1234.0, -5678.0), "protocol helper agrees")

	t.begin("3x3 relevance: neighbours in, everything else out")
	var im := InterestManager.new()
	im.entity_margin_m = 0.0
	var o := _c(5, 5)
	im.add_observer(1, o.x, o.y)
	im.set_entity(1, o.x, o.y)
	var id := 1000
	var expect_in := 0
	for cz: int in 16:
		for cx: int in 16:
			var p := _c(cx, cz)
			im.set_entity(id, p.x, p.y)
			if absi(cx - 5) <= 1 and absi(cz - 5) <= 1:
				expect_in += 1
			id += 1
	var ob := im.update_relevance(1)
	t.eq(ob.relevant.size(), expect_in, "9 chunks' entities (self excluded)")
	t.eq(expect_in, 9, "sanity")
	for e: int in ob.relevant:
		t.check(InterestManager.chunk_distance(im.entity_chunk(e), 5 * 16 + 5) <= 1, "entity %d outside the bubble" % e)
	t.check(not ob.relevant.has(1), "observer does not list itself")
	t.eq(ob.entered.size(), 9, "all entered on first update")

	t.begin("bubble is clipped at the world edge")
	im = InterestManager.new()
	var corner := _c(0, 0)
	im.add_observer(1, corner.x, corner.y)
	t.eq(im.active_chunks().size(), 4, "corner player activates 4 chunks")
	t.eq(Array(im.active_chunks()), [0, 1, 16, 17], "anchor first, then neighbours")
	var edge := _c(15, 7)
	im.add_observer(2, edge.x, edge.y)
	t.eq(im.active_chunks().size(), 4 + 6, "edge player adds 6")

	t.begin("anchor hysteresis at chunk borders (150 m)")
	im = InterestManager.new()
	var start := _c(8, 8)
	im.add_observer(1, start.x, start.y)
	var border_x := 1000.0          # east border of chunk (8,8)
	t.check(not im.update_observer(1, border_x + 10.0, start.y), "10 m past the border: anchor holds")
	t.check(not im.update_observer(1, border_x + 149.0, start.y), "149 m past: holds")
	t.eq(im.get_anchor(1), 8 * 16 + 8, "still (8,8)")
	t.check(im.update_observer(1, border_x + 151.0, start.y), "151 m past: anchor moves")
	t.eq(im.get_anchor(1), 8 * 16 + 9, "now (9,8)")
	t.check(not im.update_observer(1, border_x - 100.0, start.y), "back across by 100 m: holds in (9,8)")
	t.check(im.update_observer(1, border_x - 151.0, start.y), "back by 151 m: returns")
	# Riding along the border must not thrash.
	var changes := 0
	for i: int in 400:
		if im.update_observer(1, border_x + sin(i * 0.7) * 60.0, start.y + i * 2.0 - 400.0):
			changes += 1
	t.eq(changes, 0, "weaving +-60 m across a border for 800 m: no anchor change")
	t.check(im.update_observer(1, 5000.0, 5000.0), "teleport far away re-anchors at once")
	t.eq(im.get_anchor(1), InterestManager.chunk_of(5000.0, 5000.0), "anchor = new chunk")

	t.begin("entity hysteresis: lingers within the margin, then leaves")
	im = InterestManager.new()
	im.entity_margin_m = 100.0
	im.add_observer(1, start.x, start.y)
	var bubble_east := 2000.0       # east edge of the 3x3 block around (8,8)
	im.set_entity(50, bubble_east - 5.0, 500.0)
	t.check(im.update_relevance(1).relevant.has(50), "inside")
	im.set_entity(50, bubble_east + 60.0, 500.0)
	ob = im.update_relevance(1)
	t.check(ob.relevant.has(50) and ob.left.is_empty(), "60 m outside: still relevant")
	im.set_entity(50, bubble_east + 120.0, 500.0)
	ob = im.update_relevance(1)
	t.check(not ob.relevant.has(50), "120 m outside: gone")
	t.eq(Array(ob.left), [50], "reported in `left`")
	im.set_entity(50, bubble_east + 60.0, 500.0)
	t.check(not im.update_relevance(1).relevant.has(50), "re-entering needs to be inside the block, not the margin")
	im.set_entity(50, bubble_east - 1.0, 500.0)
	ob = im.update_relevance(1)
	t.eq(Array(ob.entered), [50], "entered again")
	im.remove_entity(50)
	t.eq(Array(im.update_relevance(1).left), [50], "removed entity is reported as left")

	t.begin("two players: mutual visibility only within 3x3; active chunk union")
	im = InterestManager.new()
	var a := _c(3, 3)
	var b := _c(4, 4)
	var far := _c(12, 12)
	for pid: int in [1, 2, 3]:
		var p: Vector2 = [a, b, far][pid - 1]
		im.add_observer(pid, p.x, p.y)
		im.set_entity(pid, p.x, p.y)
	t.check(im.update_relevance(1).relevant.has(2), "1 sees 2")
	t.check(im.update_relevance(2).relevant.has(1), "2 sees 1")
	t.check(not im.update_relevance(1).relevant.has(3), "1 does not see 3")
	t.eq(im.update_relevance(3).relevant.size(), 0, "3 sees nobody")
	t.eq(im.active_chunks().size(), 9 + 5 + 9, "union: 9 + 5 new + 9")
	var act := im.active_chunks()
	t.eq([act[0], act[1], act[2]], [3 * 16 + 3, 4 * 16 + 4, 12 * 16 + 12], "anchor chunks come first")
	im.remove_observer(3)
	t.eq(im.active_chunks().size(), 14, "union shrinks when a player leaves")
	im.remove_observer(1)
	im.remove_observer(2)
	t.eq(im.active_chunks().size(), 0, "no players, no active chunks")

	t.begin("agent observer sees every player, activates nothing")
	im = InterestManager.new()
	im.add_observer(9, 0.0, 0.0, true, false)
	im.set_entity(1, a.x, a.y)
	im.set_entity(2, far.x, far.y)
	im.set_entity(400, far.x, far.y)
	ob = im.update_relevance(9)
	t.eq(ob.relevant.size(), 2, "both players, no NPCs")
	t.eq(im.active_chunks().size(), 0, "does not activate chunks")

	t.begin("spatial hash bookkeeping")
	im = InterestManager.new()
	im.set_entity(7, 10.0, 10.0)
	t.eq(im.entity_chunk(7), 8 * 16 + 8, "inserted")
	im.set_entity(7, 1010.0, 10.0)
	t.eq(im.entity_chunk(7), 8 * 16 + 9, "moved")
	t.eq(im.chunk_population(8 * 16 + 8), 0, "old bucket emptied")
	t.eq(im.chunk_population(8 * 16 + 9), 1, "new bucket filled")
	im.remove_entity(7)
	t.eq(im.entity_count(), 0, "removed")
	im.remove_entity(7)

	_test_npc_world()
	_test_pursuit()
	t.finish(self, "net_interest_test")


func _make_world(im: InterestManager, per_chunk: int, cap: int) -> NpcWorld:
	var w := NpcWorld.new()
	w.world_seed = 42
	w.per_chunk_cap = per_chunk
	w.global_cap = cap
	w.deactivate_linger_s = 1.0
	w.hibernate_keep_s = 5.0
	w.interest = im
	w.register_type(P.NPC_CAR, func() -> NpcAgent: return NpcDemoCar.new(), per_chunk)
	return w


func _run(w: NpcWorld, seconds: float, ms: Array) -> void:
	var steps := int(round(seconds * 30.0))
	for i: int in steps:
		ms[0] += 33
		w.tick(1.0 / 30.0, ms[0])


func _test_npc_world() -> void:
	t.begin("NPCs spawn only in active chunks, with deterministic ids")
	var im := InterestManager.new()
	var w := _make_world(im, 5, 1000)
	var ms := [0]
	var p := _c(6, 6)
	im.add_observer(1, p.x, p.y)
	w.set_active_chunks(im.active_chunks())
	t.eq(w.awake_count(), 9 * 5, "9 chunks x 5")
	for a: NpcAgent in w.awake:
		t.check(InterestManager.chunk_distance(a.home_chunk, 6 * 16 + 6) <= 1, "agent outside the bubble")
		t.eq(a.id, P.ID_NPC_FIRST + a.home_chunk * 32 + a.slot, "id formula")
		t.eq(im.entity_chunk(a.id), a.home_chunk, "mirrored into the spatial hash in its home chunk")
	t.eq(im.update_relevance(1).relevant.size(), 45, "player sees all 45")

	t.begin("same seed -> same population (server and agent worker agree)")
	var w2 := _make_world(null, 5, 1000)
	w2.set_active_chunks(im.active_chunks())
	var same := true
	for a: NpcAgent in w.awake:
		var other := w2.get_agent(a.id)
		if other == null or other.record != a.record:
			same = false
	t.check(same and w2.awake_count() == w.awake_count(), "identical records for identical ids")
	var w3 := _make_world(null, 5, 1000)
	w3.world_seed = 43
	w3.set_active_chunks(im.active_chunks())
	t.check(w3.get_agent(w.awake[0].id).record != w.awake[0].record, "different seed -> different world")

	t.begin("agents move, records change, keyframes fire for the rest")
	var first := w.awake[0]
	var before := first.record.duplicate()
	var x0 := first.gx
	var z0 := first.gz
	_run(w, 1.0, ms)
	t.check(first.record != before, "record changed")
	var moved := Vector2(first.gx - x0, first.gz - z0).length()
	t.check(moved > 5.0 and moved < 17.0, "moved %.2f m in 1 s (cruise 8-16 m/s)" % moved)
	t.check(w.due(first), "moving agent is due every tick")
	t.eq(InterestManager.chunk_of(first.gx, first.gz), first.home_chunk, "demo car stays in its chunk")

	t.begin("leaving: linger -> hibernate -> despawn into the pool")
	var far := _c(12, 12)
	im.update_observer(1, far.x, far.y)
	w.set_active_chunks(im.active_chunks())
	t.eq(w.awake_count(), 90, "old chunks linger while the new ones fill (45 + 45)")
	w.gone_ids.clear()
	_run(w, 1.2, ms)
	t.eq(w.awake_count(), 45, "after the linger time only the new bubble is awake")
	t.eq(w.hibernated_count(), 45, "old agents hibernate (state kept)")
	t.eq(w.gone_ids.size(), 45, "45 ids reported gone")
	t.eq(im.update_relevance(1).relevant.size(), 45, "player only sees the new bubble")
	t.eq(w.chunk_state(6 * 16 + 6), NpcWorld.ChunkState.HIBERNATED, "chunk state")
	var sleeper := w.get_agent(NpcWorld.npc_id(6 * 16 + 6, 0))
	var rec_asleep := sleeper.record.duplicate()
	_run(w, 2.0, ms)
	t.eq(sleeper.record, rec_asleep, "hibernated agents are not simulated")

	t.begin("returning before the despawn timeout wakes the same agents, fast-forwarded")
	im.update_observer(1, p.x, p.y)
	w.set_active_chunks(im.active_chunks())
	t.check(sleeper.awake, "woken")
	t.check(sleeper.record != rec_asleep, "fast-forwarded along its loop")
	t.eq(w.stats_woken, 45, "45 woken, not respawned")
	t.eq(w.stats_spawned, 90, "no extra spawns")

	t.begin("everyone leaves: all agents hibernate, then despawn; pool is reused")
	im.remove_observer(1)
	w.set_active_chunks(im.active_chunks())
	_run(w, 1.2, ms)
	t.eq(w.awake_count(), 0, "nothing awake with no players")
	t.eq(im.entity_count(), 0, "nothing in the spatial hash")
	_run(w, 5.5, ms)
	t.eq(w.agents.size(), 0, "despawned after hibernate_keep_s")
	t.eq(w.stats_despawned, 90, "90 despawned")
	im.add_observer(1, p.x, p.y)
	w.set_active_chunks(im.active_chunks())
	t.eq(w.awake_count(), 45, "respawned")
	t.eq(w.stats_spawned, 135, "spawn counter")
	var pooled: Array = w._pool.get(P.NPC_CAR, [])
	t.eq(pooled.size(), 45, "45 instances still pooled (90 pooled - 45 reused)")

	t.begin("budgets: per-chunk cap and global cap, anchor chunks filled first")
	im = InterestManager.new()
	w = _make_world(im, 14, 60)
	var q := _c(3, 3)
	var r := _c(10, 10)
	im.add_observer(1, q.x, q.y)
	im.add_observer(2, r.x, r.y)
	w.set_active_chunks(im.active_chunks())
	t.eq(w.awake_count(), 60, "global cap respected (18 chunks x 14 would be 252)")
	var in_q := 0
	var in_r := 0
	for a: NpcAgent in w.awake:
		if a.home_chunk == 3 * 16 + 3:
			in_q += 1
		if a.home_chunk == 10 * 16 + 10:
			in_r += 1
	t.eq([in_q, in_r], [14, 14], "both players' own chunks are full before any neighbour")
	w.per_chunk_cap = 99
	t.eq(w.per_chunk_cap, 32, "per-chunk cap clamps to the id space (32 slots)")

	t.begin("puppets: server ingests an agent worker's records")
	im = InterestManager.new()
	var server := NpcWorld.new()
	server.interest = im
	server.global_cap = 100
	var worker := _make_world(null, 3, 100)
	worker.set_active_chunks(PackedInt32Array([6 * 16 + 6]))
	var batch := PackedByteArray()
	NetCodec.begin_batch(batch, P.MSG_NPC_BATCH, 0, 1000)
	for a: NpcAgent in worker.awake:
		batch.append_array(a.record)
	var off := P.BATCH_HEADER
	for i: int in 3:
		t.check(server.ingest_record(batch, off, 7, 1000), "ingest %d" % i)
		off += P.NPC_RECORD_SIZE
	t.eq(server.awake_count(), 3, "3 puppets")
	t.eq(im.chunk_population(6 * 16 + 6), 3, "puppets are in the spatial hash")
	t.check(not server.ingest_record(batch, P.BATCH_HEADER, 8, 1000), "another owner cannot overwrite them")
	var bogus := batch.slice(P.BATCH_HEADER, P.BATCH_HEADER + P.NPC_RECORD_SIZE)
	bogus.encode_u16(0, 5)
	t.check(not server.ingest_record(bogus, 0, 7, 1000), "player-range id rejected")
	server.tick(1.0 / 30.0, 1033)
	t.check(server.due(server.awake[0]), "new puppet is due on the next tick")
	server.tick(1.0 / 30.0, 6000)
	t.eq(server.awake_count(), 0, "silent puppets time out")
	off = P.BATCH_HEADER
	for i: int in 3:
		server.ingest_record(batch, off, 7, 6000)
		off += P.NPC_RECORD_SIZE
	server.remove_owner(7)
	t.eq(server.agents.size(), 0, "owner disconnect removes its puppets")


func _test_pursuit() -> void:
	t.begin("pursuit: heat, shared groups, split, decay")
	var ps := PursuitState.new()
	var changed: Array = []
	ps.heat_changed.connect(func(pid: int) -> void: changed.append(pid))
	var pos := {1: Vector3(0, 0, 0), 2: Vector3(100, 0, 0), 3: Vector3(5000, 0, 0)}
	ps.update(0.2, pos)
	ps.report_offence(1, 1)
	t.eq(ps.get_heat(1), 1, "heat 1")
	t.check(ps.get_group_id(1) != 0, "group opened")
	t.eq(ps.get_heat(2), 0, "a nearby rider is a witness, not wanted")
	t.eq(ps.get_group_id(2), 0, "witness has no group")
	ps.report_offence(2, 2)
	t.eq(ps.get_group_id(2), ps.get_group_id(1), "nearby offender joins the same pursuit")
	var g := ps.get_group(ps.get_group_id(1))
	t.eq(g.heat(ps), 2, "group heat = max member heat")
	ps.report_offence(3, 4)
	t.check(ps.get_group_id(3) != ps.get_group_id(1), "far away offender gets a separate pursuit")
	t.eq(ps.group_count(), 2, "two groups")
	ps.assign_unit(g.id, 300)
	ps.assign_unit(g.id, 301)
	t.eq(g.units.size(), 2, "units assigned to the group")
	t.eq(ps.pick_target(g.id, Vector3(40, 0, 0)), 2, "unit prefers the hotter member at similar range")
	t.eq(ps.pick_target(g.id, Vector3(40, 0, 0), {2: false}), 1, "hidden member loses priority: distraction works")
	ps.report_offence(1, 1)
	t.eq(ps.get_heat(1), 2, "repeat offence escalates by one")
	ps.set_heat(1, 9)
	t.eq(ps.get_heat(1), 5, "heat caps at 5")
	# merge when the far rider comes close
	pos[3] = Vector3(150, 0, 0)
	ps.update(0.2, pos)
	t.eq(ps.group_count(), 1, "groups merge within the merge radius")
	t.eq(ps.get_group_id(3), ps.get_group_id(1), "merged")
	# split
	pos[2] = Vector3(4000, 0, 0)
	for i: int in 110:
		ps.update(0.2, pos)
	t.check(ps.get_group_id(2) != ps.get_group_id(1), "member isolated for > 20 s splits off")
	t.eq(ps.get_group(ps.get_group_id(2)).units.size(), 0, "and takes no units with it")
	# decay
	ps.decay_group(ps.get_group_id(2))
	t.eq(ps.get_heat(2), 1, "decay drops a level")
	ps.decay_group(ps.get_group_id(2))
	t.eq(ps.get_heat(2), 0, "escaped")
	t.eq(ps.get_group_id(2), 0, "left the group")
	ps.remove_player(1)
	ps.remove_player(3)
	t.eq(ps.group_count(), 0, "groups close when empty")
	t.check(changed.has(1) and changed.has(2) and changed.has(3), "heat_changed fired for all")

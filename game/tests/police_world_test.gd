extends SceneTree
## Police units inside the real NpcWorld + InterestManager: they are roaming
## agents in the reserved slots 24..31, ticked and encoded by the world like
## any NPC, re-homed (new id + NF_TELEPORT) when their home chunk leaves the
## active set, and given up when they are hibernated out from under us.
##   godot --headless --path game -s res://tests/police_world_test.gd

const K := PoliceUnit.Kind

var t := NetTestUtil.new()


func _ids_ok(s: PoliceSim, w: NpcWorld) -> String:
	var seen: Dictionary = {}
	for u: PoliceUnit in s.director.units:
		if not NetProtocol.is_npc_id(u.id):
			return "id %d out of the NPC range" % u.id
		if seen.has(u.id):
			return "duplicate id %d" % u.id
		seen[u.id] = true
		if u.slot < PoliceDirector.ROAM_SLOT_FIRST:
			return "slot %d below the reserved range" % u.slot
		if NpcWorld.npc_id(u.home_chunk, u.slot) != u.id:
			return "id %d does not match chunk %d slot %d" % [u.id, u.home_chunk, u.slot]
		if w.agents.get(u.id) != u:
			return "unit %d not registered in NpcWorld.agents" % u.id
		if u.awake and not w.awake.has(u):
			return "unit %d missing from NpcWorld.awake" % u.id
	return ""


func _group_ids_ok(s: PoliceSim) -> String:
	for g: PursuitState.Group in s.pursuit.get_groups():
		for id: int in g.units:
			if s.director.get_unit(id) == null:
				return "group %d lists unit %d which the director does not have" % [g.id, id]
	for u: PoliceUnit in s.director.units:
		if u.group_id != 0:
			var g2 := s.pursuit.get_group(u.group_id)
			if g2 == null or not g2.units.has(u.id):
				return "unit %d is not in its group %d" % [u.id, u.group_id]
	return ""


func _initialize() -> void:
	t.begin("units are NpcWorld agents: reserved slots, awake, ticked once, encoded, tracked")
	var s := PoliceSim.new(3, 12, 0)
	var w := NpcWorld.new()
	var im := InterestManager.new()
	w.interest = im
	w.pursuit = s.pursuit
	var r := s.add_rider(1, PackedVector3Array([s.on_horizontal(3, -600.0, true), s.on_horizontal(3, 650.0, true)]), 14.0, false)
	r.can_swerve = true
	im.add_observer(1, r.pos.x, r.pos.z)
	w.set_active_chunks(im.active_chunks())
	s.director.attach_world(w)
	s.world = w
	s.tuning.escalate_after_s = PackedFloat32Array([0, 1e9, 1e9, 1e9, 1e9, 1e9])
	s.tuning.bust_time_s = 1e9
	s.tuning.box_time_s = 1e9
	s.tuning.box_max_target_speed = 0.0
	t.check(w.per_chunk_cap <= PoliceDirector.ROAM_SLOT_FIRST, "traffic cap %d leaves the roaming slots free" % w.per_chunk_cap)
	s.unit_at(K.PATROL, s.on_horizontal(3, -640.0, true), Vector3(1, 0, 0))
	s.unit_at(K.PATROL, s.on_horizontal(3, -670.0, true), Vector3(1, 0, 0))
	s.run(1.0)
	s.pursuit.set_heat(1, 3)
	var err := ""
	var moved := 0.0
	var encoded := 0
	var u0: PoliceUnit = s.director.units[0]
	var p0 := u0.pos
	for i: int in int(12.0 / PoliceSim.DT):
		s.step()
		im.update_observer(1, r.pos.x, r.pos.z)
		if err == "":
			err = _ids_ok(s, w)
		if err == "":
			err = _group_ids_ok(s)
		for u: PoliceUnit in s.director.units:
			if u.changed_tick == w.tick_count:
				encoded += 1
	moved = u0.pos.distance_to(p0)
	t.eq(err, "", "id / registration invariants")
	t.check(s.director.units.size() >= 4, "units on the job: %d" % s.director.units.size())
	t.check(moved > 60.0, "the world ticks the units (%.0f m)" % moved)
	t.check(s.max_step_ratio <= 1.02, "ticked once per world tick (max step %.3f)" % s.max_step_ratio)
	t.check(encoded > 300, "records re-encoded on change (%d)" % encoded)
	t.eq(u0.record.size(), NetProtocol.NPC_RECORD_SIZE, "record size")
	t.check(im.has_entity(u0.id), "InterestManager tracks the unit")
	var st := NetNpcState.new()
	NetCodec.read_npc_record(u0.record, 0, st)
	t.eq(st.id, u0.id, "record id")
	t.eq(st.type, NetProtocol.NPC_POLICE_CAR, "record type")
	t.check((st.flags & NetProtocol.NF_LIGHTS) != 0 and (st.flags & NetProtocol.NF_SIREN) != 0, "record flags: lights + siren")
	t.check(absf(NetCodec.npc_record_gx(u0.record, 0) - u0.pos.x) < 0.1 and absf(NetCodec.npc_record_gz(u0.record, 0) - u0.pos.z) < 0.1, "record position")
	t.note("%d units, ids %s" % [s.director.units.size(), s.director.units.map(func(u: PoliceUnit) -> int: return u.id)])

	t.begin("home chunk leaves the active set: re-homed with a new id + NF_TELEPORT, group follows")
	# Narrow the active set to the rider's own chunk, so that crossing x = 0
	# (chunk border) strands the old home chunk.
	var crossed := false
	var teleports := 0
	var old_ids: Dictionary = {}
	for u: PoliceUnit in s.director.units:
		old_ids[u.id] = true
	var gone: Dictionary = {}
	err = ""
	var before := s.director.stat_rehomed
	for i: int in int(60.0 / PoliceSim.DT):
		var one := PackedInt32Array([NetProtocol.chunk_index_of(r.pos.x, r.pos.z)])
		w.set_active_chunks(one)
		s.step()
		for id: int in w.gone_ids:
			gone[id] = true
		w.gone_ids.clear()
		for u: PoliceUnit in s.director.units:
			if (u.flags & NetProtocol.NF_TELEPORT) != 0:
				teleports += 1
		if err == "":
			err = _ids_ok(s, w)
		if err == "":
			err = _group_ids_ok(s)
		if r.pos.x > 0.0:
			crossed = true
		if r.pos.x > 250.0:
			break
	var rehomed := s.director.stat_rehomed - before
	t.check(crossed, "the rider crossed the chunk border")
	# NpcWorld.add_roaming() (integration): units are not owned by their home
	# chunk any more, so they keep their ids across the border. Without it the
	# director re-homes them (new id + NF_TELEPORT).
	var roaming_api := w.has_method(&"add_roaming")
	if roaming_api:
		t.eq(rehomed, 0, "roaming API: nobody is re-homed")
	else:
		t.check(rehomed >= 1, "units re-homed: %d" % rehomed)
	t.check(teleports >= rehomed, "NF_TELEPORT flagged on the re-homed record (%d)" % teleports)
	t.eq(err, "", "id / registration / group invariants throughout")
	var new_chunk := NetProtocol.chunk_index_of(r.pos.x, r.pos.z)
	var following := 0
	var kept := 0
	for u: PoliceUnit in s.director.units:
		if u.group_id != 0 and u.kind != K.ROADBLOCK and u.dist_to(r.pos) < 150.0:
			following += 1
			if roaming_api:
				kept += 1 if old_ids.has(u.id) else 0
			else:
				t.eq(u.home_chunk, new_chunk, "home chunk of a unit beside the rider")
				t.check(not old_ids.has(u.id), "new id %d" % u.id)
	t.check(following >= 1, "the pursuit carried on across the border (%d units within 150 m)" % following)
	if roaming_api:
		t.check(kept >= 1, "units beside the rider kept their ids across the border (%d)" % kept)
	var old_gone := 0
	for id: int in old_ids:
		if gone.has(id):
			old_gone += 1
	t.check(old_gone >= rehomed, "old ids announced as gone (%d)" % old_gone)
	t.note("%d re-homed, %d still on the rider" % [rehomed, following])

	t.begin("hibernated from under us (no active chunk): units are given up cleanly")
	w.set_active_chunks(PackedInt32Array())
	w.deactivate_linger_s = 0.5
	for i: int in int(6.0 / PoliceSim.DT):
		w.set_active_chunks(PackedInt32Array())
		s.step()
	t.eq(s.director.units.size(), 0, "no units left")
	var listed := 0
	for g: PursuitState.Group in s.pursuit.get_groups():
		listed += g.units.size()
	t.eq(listed, 0, "no unit ids left in PursuitState")
	var leftover := 0
	for id: int in w.agents:
		if w.agents[id] is PoliceUnit and (w.agents[id] as PoliceUnit).awake:
			leftover += 1
	t.eq(leftover, 0, "no awake police agents left in NpcWorld")
	t.check(s.heat.get_heat(1) > 0, "the rider is still wanted (units come back when chunks do)")

	t.begin("chunks active again: the pursuit is re-staffed")
	w.set_active_chunks(im.active_chunks())
	for i: int in int(8.0 / PoliceSim.DT):
		im.update_observer(1, r.pos.x, r.pos.z)
		w.set_active_chunks(im.active_chunks())
		s.step()
		if s.heat.get_heat(1) == 0:
			break
	t.check(s.director.units.size() >= 1 or s.heat.get_heat(1) == 0, "units dispatched again: %d" % s.director.units.size())
	t.eq(_ids_ok(s, w), "", "invariants")

	s.free_refs()
	t.finish(self, "police_world_test")

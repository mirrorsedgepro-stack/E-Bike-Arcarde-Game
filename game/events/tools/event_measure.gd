extends Node
## Rides the shipped events with the scripted rider (EventPilot) and sets the
## medal targets from what it measured.
##
##   godot --headless --path game --fixed-fps 120 res://events/tools/event_measure.tscn -- --map=tokyo --no-sim
##   ... -- --map=oran_park --no-sim --only=oran_town --tiers=2,3 --trace
##   ... -- --map=tokyo --no-sim --write          # also update res://data/events/*.tres
##
## --no-sim (read by MapGameplay) leaves traffic and police out: the reference
## of a street event is a clean run on empty streets. Without it the same
## rider meets the traffic (it does not avoid it; a crash costs RECOVER_S and
## the delivery penalty), which is how the events were checked for being
## completable, not how targets are set.
##
## Targets from a reference r (docs/EVENTS.md, "Medal targets"):
##   time trial on a venue     gold 0.97 r   silver 1.08 r   bronze 1.25 r   (the venue lap rule)
##   time trial on the street  gold 1.00 r   silver 1.12 r   bronze 1.30 r
##   delivery                  gold 1.05 r   silver 1.20 r   bronze 1.45 r
##   stunt session             gold 1.50 r   silver 1.00 r   bronze 0.50 r   (the rider does the session's trick over and over)
##   stunt session, "venue"    gold 4.00 r   silver 2.50 r   bronze 1.50 r   (the rider only laps the venue: its jumps
##                                                                           score as plain air, no trick, no combo)
##   grind, distance           gold 0.90 r   silver 0.60 r   bronze 0.30 r
##   grind, combo              gold 1.20 r   silver 0.80 r   bronze 0.40 r
## Times are rounded up to 0.1 s, scores down to 5 XP, metres to 0.5 m. Timed
## events and stunt sessions get one row per bike tier; `medals` (the row for
## a tier without one) is tier 2's. A grind challenge has one row, from tier 2.

const SAVE_PATH := "user://event_measure.json"
const F_VENUE := [0.97, 1.08, 1.25]
const F_STREET := [1.0, 1.12, 1.3]
const F_DELIVERY := [1.05, 1.2, 1.45]
const F_SESSION := [1.5, 1.0, 0.5]
const F_SESSION_LAP := [4.0, 2.5, 1.5]
const F_GRIND := [0.9, 0.6, 0.3]
const F_GRIND_COMBO := [1.2, 0.8, 0.4]

var _args := {}


func _ready() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.trim_prefix("--").split("=")
		_args[kv[0]] = kv[1] if kv.size() > 1 else "1"
	get_node(^"/root/SaveGame").use_path(SAVE_PATH)       # never the real save
	_main.call_deferred()


func _main() -> void:
	await get_tree().physics_frame
	var map_id := StringName(_args.get("map", "testbed"))
	var rig := EventRig.open(self, map_id)
	if not rig.ok:
		print("SKIP  event_measure: %s: %s" % [map_id, rig.why])
		get_tree().quit(0)
		return
	for i in 60:
		await get_tree().physics_frame
	var tiers: Array[int] = []
	for s: String in String(_args.get("tiers", "1,2,3,4")).split(","):
		tiers.append(int(s))
	var only := String(_args.get("only", ""))
	var traffic := rig.living != null
	var rows: Array = []
	rig.director.locks_enabled = false
	for def in rig.director.events():
		var wanted := only.is_empty()
		for prefix: String in only.split(",", false):
			wanted = wanted or String(def.id).begins_with(prefix)
		if not wanted:
			continue
		var limit_was := def.time_limit_s
		def.time_limit_s = 1500.0          # the reference run is not cut off by targets that are not set yet
		var ref := {}
		var notes := PackedStringArray()
		for tier in tiers:
			var wall := Time.get_ticks_msec()
			var r: Dictionary = await rig.ride(def.id, tier, float(_args.get("timeout", "1200")), _args.has("trace"))
			var p := rig.pilot
			if r.is_empty():
				print("%-22s t%d  FAILED: %s (crashes %d)" % [def.id, tier, p.failed_reason, p.crashes])
				notes.append("t%d failed: %s" % [tier, p.failed_reason])
				continue
			if def.is_timed() and (p.crashes > 0 or p.stucks > 0):
				# Not a clean run. A stronger bike is then judged on the row of the
				# tier below it (EventDef.medal_targets); the weakest bike has no
				# tier below, so its slow run stands as a lenient reference.
				var keep := tier == 1
				print("%-22s t%d  %-12s NOT CLEAN: %d crashes, %d times stuck, penalty %.0f s -> %s" % [def.id, tier, def.format_value(float(r.value)), p.crashes, p.stucks,
						float(r.get("penalty_s", 0.0)), "kept as a lenient reference (no weaker tier to fall back on)" if keep else "no reference"])
				notes.append("t%d not clean (%d crashes, %d stuck)%s" % [tier, p.crashes, p.stucks, ": kept, lenient" if keep else ""])
				if not keep:
					continue
			ref["t%d" % tier] = snappedf(float(r.value), 0.01)
			print("%-22s t%d  %-12s time %7.2f  penalty %5.1f  crashes %d  top %.1f m/s  xt %.1f m  combos %d grinds %d  (%.0f s sim in %.1f s)" % [
					def.id, tier, def.format_value(float(r.value)), float(r.time), float(r.get("penalty_s", 0.0)), p.crashes,
					p.top_speed, p.max_cross_track, int(r.get("combos", 0)), int(r.get("grinds", 0)), float(r.sim_s), (Time.get_ticks_msec() - wall) / 1000.0])
		def.time_limit_s = limit_was
		rows.append([def, ref, notes])
	print("--- targets%s" % (" (WITH TRAFFIC: not written)" if traffic else ""))
	for row: Array in rows:
		var def: EventDef = row[0]
		var ref: Dictionary = row[1]
		if ref.is_empty():
			print("%-22s NO REFERENCE (%s)" % [def.id, ", ".join(row[2] as PackedStringArray)])
			continue
		var t := targets(def, ref)
		print("%-22s ref %s -> %s %s" % [def.id, ref, t.medals, t.by_tier])
		if _args.has("write") and not traffic:
			_write(def, ref, tiers, row[2])
	var abs_path := ProjectSettings.globalize_path(SAVE_PATH)
	if FileAccess.file_exists(abs_path):
		DirAccess.remove_absolute(abs_path)
	get_tree().quit(0)


static func factors(def: EventDef) -> Array:
	match def.type:
		EventDef.Type.TIME_TRIAL:
			return F_VENUE if def.venue_id != &"" else F_STREET
		EventDef.Type.DELIVERY:
			return F_DELIVERY
		EventDef.Type.STUNT_SESSION:
			return F_SESSION_LAP if String(def.reference.get("pilot", "")) == "venue" else F_SESSION
	return F_GRIND if def.grind_metric == EventDef.GRIND_DISTANCE else F_GRIND_COMBO


static func round_target(def: EventDef, v: float) -> float:
	if def.is_timed():
		return ceilf(v * 10.0 - 0.001) / 10.0
	if def.type == EventDef.Type.GRIND and def.grind_metric == EventDef.GRIND_DISTANCE:
		return maxf(floorf(v * 2.0 + 0.001) / 2.0, 0.5)
	return maxf(floorf(v / 5.0 + 0.001) * 5.0, 5.0)


static func row_for(def: EventDef, r: float) -> PackedFloat32Array:
	var f := factors(def)
	return PackedFloat32Array([round_target(def, r * f[0]), round_target(def, r * f[1]), round_target(def, r * f[2])])


static func has_tier_rows(def: EventDef) -> bool:
	return def.type != EventDef.Type.GRIND


## {medals, by_tier} from the per-tier references {"t2": value, ...}. A tier
## whose run scored nothing gets no row (it falls back to `medals`).
static func targets(def: EventDef, ref: Dictionary) -> Dictionary:
	var by_tier := {}
	var medals := PackedFloat32Array()
	var first := 0.0
	for tier in [2, 1, 3, 4]:
		var r := float(ref.get("t%d" % tier, 0.0))
		if r <= 0.0:
			continue
		if first <= 0.0:
			first = r
		if has_tier_rows(def):
			by_tier[tier] = row_for(def, r)
	if first > 0.0:
		medals = row_for(def, first)
	return {"medals": medals, "by_tier": by_tier}


func _write(def: EventDef, ref: Dictionary, tiers: Array[int], notes: PackedStringArray) -> void:
	var path := EventCatalog.DIR.path_join(String(def.id) + ".tres")
	var merged := def.reference.duplicate()
	for tier in tiers:
		merged.erase("t%d" % tier)         # a tier that was ridden again and failed loses its old reference
	merged["notes"] = ", ".join(notes)
	merged["route_m"] = snappedf(EventCourse.route_length(def.route), 0.1)
	for key: Variant in ref:
		merged[key] = ref[key]
	merged["factors"] = factors(def)
	merged["rider"] = "EventPilot, empty streets" if def.venue_id == &"" and def.map_id != &"testbed" else "EventPilot"
	def.reference = merged
	# every tier that has a reference gets its row; tiers measured earlier stay
	var t := targets(def, merged)
	if (t.medals as PackedFloat32Array).size() < 3:
		print("  NOT written: %s has no usable reference (the file keeps its old targets)" % def.id)
		return
	def.medals = t.medals
	def.medals_by_tier = t.by_tier
	var err := ResourceSaver.save(def, path)
	print("  wrote %s%s" % [path, "" if err == OK else " FAILED %d" % err])

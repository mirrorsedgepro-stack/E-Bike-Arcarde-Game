extends SceneTree
## Prints the shipped events as the Markdown tables of docs/EVENTS.md.
##
##   godot --headless --path game -s res://events/tools/event_table.gd


func _init() -> void:
	var maps := {&"testbed": "Testbed", &"tokyo": "Tokyo", &"oran_park": "Oran Park"}
	for map_id: StringName in maps:
		print("\n### %s\n" % maps[map_id])
		print("| id | title | type | course | rider level | reference (scripted rider, tier 1 / 2 / 3 / 4) | gold / silver / bronze on tier 2 | pays (gold / silver / bronze) |")
		print("|---|---|---|---|---|---|---|---|")
		for def in EventCatalog.for_map(map_id):
			var course := ""
			if not def.route.is_empty():
				course = "%.0f m" % EventCourse.route_length(def.route)
				if def.laps > 1:
					course += " x %d laps" % def.laps
			elif def.venue_id != &"":
				course = "%s / %s%s" % [def.venue_id, def.layout_id, " x %d laps" % def.laps if def.laps > 1 else ""]
			if def.type == EventDef.Type.STUNT_SESSION:
				course = ("%s, " % course if course != "" else "") + "%.0f s" % def.duration_s
			elif def.type == EventDef.Type.GRIND:
				course = "%s, %s, %.0f s" % [def.spot_id, def.grind_metric, def.duration_s]
			var refs := PackedStringArray()
			for tier in [1, 2, 3, 4]:
				var v := float(def.reference.get("t%d" % tier, 0.0))
				refs.append(def.format_value(v) if v > 0.0 else "-")
			var t := def.medal_targets(2)
			var targets := "%s / %s / %s" % [def.format_value(t[0]), def.format_value(t[1]), def.format_value(t[2])] if t.size() >= 3 else "-"
			print("| `%s` | %s | %s | %s | %d | %s | %s | $%d / $%d / $%d, %d / %d / %d XP |" % [def.id, def.title, def.type_title(), course, def.min_level,
					" / ".join(refs), targets, def.cash[0], def.cash[1], def.cash[2], def.xp[0], def.xp[1], def.xp[2]])
	quit(0)

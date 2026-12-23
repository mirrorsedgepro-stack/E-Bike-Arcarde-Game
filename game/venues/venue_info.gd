class_name VenueInfo
extends RefCounted
## What a built venue tells the rest of the game. Everything is in the space
## the venue was built in (the `origin` passed to VenueBuilder.build applied).

class Gate:
	extends RefCounted
	## -Z = riding direction, +X = right, origin on the track surface at the
	## middle of the gate.
	var transform := Transform3D.IDENTITY
	var width := 10.0
	var kind := &"sector"          # &"start", &"sector", &"trap"
	var name := ""
	var s := 0.0                   # arc length on the layout's line


class Layout:
	extends RefCounted
	var id := &"main"
	var title := ""
	var closed := true
	var length := 0.0
	## gates[0] = start / finish, then the sector gates in riding order
	## (3 sectors = 3 gates). Sector i ends at gates[(i + 1) % size].
	var gates: Array[Gate] = []
	var speed_trap: Gate
	## Timing / AI line on the track surface, one point every `line_step` m,
	## with the usable half-width at each point (track limits).
	var line := PackedVector3Array()
	var half_width := PackedFloat32Array()
	var line_step := 1.0
	var spawn := Transform3D.IDENTITY
	## tier (1..4) -> [gold, silver, bronze] lap seconds.
	var medal_times := {}
	## [gold, silver, bronze] cash.
	var purse := PackedInt32Array([1000, 400, 150])
	## Hints for VenueAiRider: {"zones": [{s0, s1, v: [4 speeds m/s], u: m}],
	## "lat_g": [4], "brake_g": [4], "top": [4]}.
	var ai := {}

	func gate_count() -> int:
		return gates.size()


var id := &"venue"
var title := ""
var root: Node3D
var bounds := AABB()
var spawn_points: Array[Transform3D] = []
## Gates of the default layout (same objects as layouts[default_layout].gates).
var timing_gates: Array[Gate] = []
var layouts := {}                  # StringName -> Layout
var default_layout := &"main"
var spectator_zones: Array[PackedVector3Array] = []
var marshal_posts: Array[Transform3D] = []
## {"limit": m/s, "polygon": PackedVector3Array, "name": String}
var speed_zones: Array[Dictionary] = []
## Surface name -> share of the rideable area triangles (0..1).
var surface_summary := {}
var recommended_tiers := PackedInt32Array([1, 2, 3, 4])
## Optional lanes for AI traffic / racers:
## {"nodes": [Vector3], "edges": [{from, to, points, width, surface, speed_limit, kind, oneway}]}
var road_graph_patch := {}
## Jump / feature table: [{name, kind, s, lip_deg, lip_h, gap, v_min, v_max, ...}]
var features: Array[Dictionary] = []
var stats := {}
var build_ms := 0.0


func layout(layout_id: StringName = &"") -> Layout:
	return layouts.get(layout_id if layout_id != &"" else default_layout) as Layout


## Move everything from venue-local space into the parent's space.
func apply_transform(xf: Transform3D) -> void:
	if xf == Transform3D.IDENTITY:
		return
	bounds = xf * bounds
	for i in spawn_points.size():
		spawn_points[i] = xf * spawn_points[i]
	for i in marshal_posts.size():
		marshal_posts[i] = xf * marshal_posts[i]
	for i in spectator_zones.size():
		spectator_zones[i] = xf * spectator_zones[i]
	for z in speed_zones:
		if z.has("polygon"):
			z["polygon"] = xf * (z["polygon"] as PackedVector3Array)
	for key: StringName in layouts:
		var l: Layout = layouts[key]
		l.line = xf * l.line
		l.spawn = xf * l.spawn
		for g in l.gates:
			g.transform = xf * g.transform
		if l.speed_trap != null:
			l.speed_trap.transform = xf * l.speed_trap.transform
	if road_graph_patch.has("nodes"):
		var nodes: Array = road_graph_patch.nodes
		for i in nodes.size():
			nodes[i] = xf * (nodes[i] as Vector3)
		for e: Dictionary in road_graph_patch.edges:
			e["points"] = xf * (e["points"] as PackedVector3Array)
	for f in features:
		for key: String in ["position", "run_start", "landing"]:
			if f.has(key):
				f[key] = xf * (f[key] as Vector3)
		if f.has("heading"):
			f["heading"] = xf.basis * (f["heading"] as Vector3)

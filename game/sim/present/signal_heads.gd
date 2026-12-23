class_name SignalHeads
extends Node3D
## Placeholder traffic lights: one pole + three-lamp head per signalised
## junction approach, on the near-side kerb at the stop line, showing
## SignalControllerSet.state(controller, lane, world_time). The aspect is a
## pure function of (graph, time), so the same node works offline (sim clock)
## and online (server clock) without any replication.
##
##   heads.build(graph)                 once
##   heads.world_time_s = <seconds>     every frame (or less often)
##
## Three MultiMeshes (poles, housings, lit lamps): three draw calls for the
## whole city; lamps are rewritten only when an aspect changes.

const SIG_GREEN := 0
const SIG_AMBER := 1
const SIG_RED := 2
const HEAD_HEIGHT := 3.4
const LAMP_SPACING := 0.3
const COLOURS: Array[Color] = [Color(0.1, 1.0, 0.35), Color(1.0, 0.7, 0.05), Color(1.0, 0.08, 0.05)]

## Set every frame by the owner; applied at 5 Hz.
var world_time_s := 0.0
## Drive on the left: the head stands on the left kerb of the approach.
var left_hand := true
var head_count := 0

var _signals: SignalControllerSet
var _ctrl := PackedInt32Array()
var _edge := PackedInt32Array()
var _state := PackedInt32Array()
var _pos := PackedVector3Array()          ## centre of the housing
var _face := PackedVector3Array()         ## unit vector towards the approaching traffic
var _lamps: MultiMesh
var _timer := 0.0


func build(graph: RoadGraph) -> int:
	for c: Node in get_children():
		c.queue_free()
	_ctrl.clear()
	_edge.clear()
	_pos.clear()
	_face.clear()
	head_count = 0
	if graph == null or graph.signal_count() == 0:
		return 0
	_signals = SignalControllerSet.new(graph)
	for c: int in graph.signal_count():
		# One head per approach direction (8 sectors): the lane nearest the kerb.
		var best: Dictionary = {}          # sector -> [edge, lateral]
		var centre := graph.node_position(graph.signal_node[c])
		for e: int in graph.signal_approach_edges[c]:
			if graph.edge_kind(e) != RoadGraph.KIND_ROAD:
				continue
			var len := graph.edge_length(e)
			var d := graph.sample_dir(e, len)
			var p := graph.sample(e, len)
			var side := Vector3(d.z, 0.0, -d.x) * (1.0 if left_hand else -1.0)
			var lateral := (p - centre).dot(side)
			var sector := posmod(roundi(atan2(d.x, d.z) / (PI * 0.25)), 8)
			if not best.has(sector) or lateral > float(best[sector][1]):
				best[sector] = [e, lateral]
		for sector: int in best:
			var e: int = best[sector][0]
			var len := graph.edge_length(e)
			var d := graph.sample_dir(e, len)
			var p := graph.sample(e, len)
			var side := Vector3(d.z, 0.0, -d.x) * (1.0 if left_hand else -1.0)
			_ctrl.append(c)
			_edge.append(e)
			_pos.append(p + side * (graph.edge_width(e) * 0.5 + 0.9) + Vector3(0.0, HEAD_HEIGHT, 0.0))
			_face.append(-d)
	head_count = _ctrl.size()
	if head_count == 0:
		return 0
	_state.resize(head_count)
	_state.fill(-1)

	var dark := StandardMaterial3D.new()
	dark.albedo_color = Color(0.09, 0.1, 0.1)
	dark.roughness = 0.7
	var pole_mesh := CylinderMesh.new()
	pole_mesh.top_radius = 0.07
	pole_mesh.bottom_radius = 0.09
	pole_mesh.height = HEAD_HEIGHT
	pole_mesh.radial_segments = 6
	pole_mesh.rings = 1
	pole_mesh.material = dark
	var head_mesh := BoxMesh.new()
	head_mesh.size = Vector3(0.34, 1.05, 0.26)
	head_mesh.material = dark
	var lamp_mesh := SphereMesh.new()
	lamp_mesh.radius = 0.12
	lamp_mesh.height = 0.24
	lamp_mesh.radial_segments = 8
	lamp_mesh.rings = 4
	var lamp_mat := StandardMaterial3D.new()
	lamp_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	lamp_mat.vertex_color_use_as_albedo = true
	lamp_mesh.material = lamp_mat

	var poles := _multimesh(pole_mesh, false)
	var heads := _multimesh(head_mesh, false)
	_lamps = _multimesh(lamp_mesh, true)
	for i: int in head_count:
		var basis := Basis.looking_at(-_face[i], Vector3.UP)      # local -Z looks along the traffic's travel
		poles.set_instance_transform(i, Transform3D(Basis.IDENTITY, _pos[i] - Vector3(0.0, HEAD_HEIGHT * 0.5, 0.0)))
		heads.set_instance_transform(i, Transform3D(basis, _pos[i]))
	_timer = 0.0
	_refresh()
	return head_count


func _multimesh(mesh: Mesh, colours: bool) -> MultiMesh:
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = colours
	mm.mesh = mesh
	mm.instance_count = head_count
	var mmi := MultiMeshInstance3D.new()
	mmi.multimesh = mm
	mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	# Lamps switch at 5 Hz from _process and never move: no physics interpolation
	# (it would keep two transform sets per instance and warn on every refresh).
	mmi.physics_interpolation_mode = Node.PHYSICS_INTERPOLATION_MODE_OFF
	add_child(mmi)
	return mm


func _process(delta: float) -> void:
	if head_count == 0:
		return
	_timer -= delta
	if _timer <= 0.0:
		_timer = 0.2
		_refresh()


## Aspect of head `i` right now (tests).
func state_of(i: int) -> int:
	return _signals.state(_ctrl[i], _edge[i], world_time_s)


func head_position(i: int) -> Vector3:
	return _pos[i]


func _refresh() -> void:
	for i: int in head_count:
		var st := _signals.state(_ctrl[i], _edge[i], world_time_s)
		if st == _state[i]:
			continue
		_state[i] = st
		# red on top, amber in the middle, green at the bottom; lamp sits proud of the face
		var y := LAMP_SPACING * (1.0 if st == SIG_RED else (0.0 if st == SIG_AMBER else -1.0))
		_lamps.set_instance_transform(i, Transform3D(Basis.IDENTITY, _pos[i] + Vector3(0.0, y, 0.0) + _face[i] * 0.1))
		_lamps.set_instance_color(i, COLOURS[st])

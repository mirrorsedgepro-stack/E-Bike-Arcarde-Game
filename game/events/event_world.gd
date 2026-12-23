class_name EventWorld
extends Node3D
## What an event looks like in the world: the start rings you ride into, the
## next two gates of a running time trial, and the drop-off beacon of a
## delivery. Everything is a few shared meshes and unshaded materials; nothing
## here has a collider or a script per frame (EventDirector moves the gates
## when one is passed).

const MARKER_RANGE := 420.0          ## rings and beams are drawn up to here
const LABEL_RANGE := 90.0
const BEAM_HEIGHT := 26.0
const TYPE_COLORS: Array[Color] = [
	Color(0.25, 0.75, 1.0),      # time trial
	Color(1.0, 0.72, 0.2),       # stunt session
	Color(0.75, 0.45, 1.0),      # grind challenge
	Color(0.35, 0.95, 0.5),      # delivery
]
const COLOR_FINISH := Color(1.0, 1.0, 1.0)
const COLOR_LOCKED := Color(0.55, 0.55, 0.58)

var _markers := {}                   ## event id -> Node3D
var _gate_next: Node3D
var _gate_after: Node3D
var _beacon: Node3D
var _ring_mesh: TorusMesh
var _beam_mesh: CylinderMesh
var _post_mesh: CylinderMesh
var _bar_mesh: BoxMesh
var _mats := {}


func _init() -> void:
	name = "EventWorld"
	_ring_mesh = TorusMesh.new()
	_ring_mesh.inner_radius = 0.9
	_ring_mesh.outer_radius = 1.0
	_ring_mesh.rings = 32
	_ring_mesh.ring_segments = 6
	_beam_mesh = CylinderMesh.new()
	_beam_mesh.top_radius = 0.35
	_beam_mesh.bottom_radius = 0.35
	_beam_mesh.height = 1.0
	_beam_mesh.radial_segments = 8
	_beam_mesh.rings = 1
	_beam_mesh.cap_top = false
	_beam_mesh.cap_bottom = false
	_post_mesh = CylinderMesh.new()
	_post_mesh.top_radius = 0.12
	_post_mesh.bottom_radius = 0.12
	_post_mesh.height = 1.0
	_post_mesh.radial_segments = 8
	_post_mesh.rings = 1
	_bar_mesh = BoxMesh.new()
	_bar_mesh.size = Vector3.ONE


func _material(color: Color, alpha: float) -> StandardMaterial3D:
	var key := "%s/%.2f" % [color.to_html(false), alpha]
	if _mats.has(key):
		return _mats[key]
	var m := StandardMaterial3D.new()
	m.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	m.albedo_color = Color(color.r, color.g, color.b, alpha)
	if alpha < 0.999:
		m.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		m.cull_mode = BaseMaterial3D.CULL_DISABLED
	m.disable_receive_shadows = true
	_mats[key] = m
	return m


func _mesh(parent: Node3D, mesh: Mesh, mat: Material, xf: Transform3D, range_end: float) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.transform = xf
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	if range_end > 0.0:
		mi.visibility_range_end = range_end
	parent.add_child(mi)
	return mi


# ------------------------------------------------------------- start rings ---

func add_marker(def: EventDef, pos: Vector3, locked: bool = false) -> void:
	remove_marker(def.id)
	var color: Color = COLOR_LOCKED if locked else TYPE_COLORS[clampi(def.type, 0, TYPE_COLORS.size() - 1)]
	var root := Node3D.new()
	root.name = "Marker_" + String(def.id)
	root.position = pos
	add_child(root)
	var r := def.marker_radius
	_mesh(root, _ring_mesh, _material(color, 1.0), Transform3D(Basis.from_scale(Vector3(r, 2.2, r)), Vector3(0.0, 0.1, 0.0)), MARKER_RANGE)
	_mesh(root, _beam_mesh, _material(color, 0.22),
			Transform3D(Basis.from_scale(Vector3(1.0, BEAM_HEIGHT, 1.0)), Vector3(0.0, BEAM_HEIGHT * 0.5, 0.0)), MARKER_RANGE)
	var label := Label3D.new()
	label.text = "%s\n%s" % [def.title.to_upper(), def.type_title()]
	label.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	label.no_depth_test = false
	label.font_size = 72
	label.outline_size = 14
	label.pixel_size = 0.006
	label.modulate = color.lightened(0.35)
	label.position = Vector3(0.0, 3.4, 0.0)
	label.visibility_range_end = LABEL_RANGE
	root.add_child(label)
	_markers[def.id] = root


func remove_marker(id: StringName) -> void:
	var node: Node3D = _markers.get(id)
	if node != null:
		_markers.erase(id)
		node.queue_free()


func move_marker(id: StringName, pos: Vector3) -> void:
	var node: Node3D = _markers.get(id)
	if node != null:
		node.position = pos


func has_marker(id: StringName) -> bool:
	return _markers.has(id)


func marker_count() -> int:
	return _markers.size()


func set_markers_visible(on: bool) -> void:
	for id: StringName in _markers:
		(_markers[id] as Node3D).visible = on


# -------------------------------------------------------------------- gates ---

func _make_gate() -> Node3D:
	var g := Node3D.new()
	for i in 3:
		_mesh(g, _post_mesh if i < 2 else _bar_mesh, null, Transform3D.IDENTITY, 0.0)
	g.visible = false
	add_child(g)
	return g


func _place_gate(g: Node3D, xf: Transform3D, width: float, color: Color, alpha: float, height: float) -> void:
	g.transform = xf
	var half := width * 0.5
	var post := _material(color, 1.0)
	var left := g.get_child(0) as MeshInstance3D
	var right := g.get_child(1) as MeshInstance3D
	var bar := g.get_child(2) as MeshInstance3D
	left.material_override = post
	right.material_override = post
	left.transform = Transform3D(Basis.from_scale(Vector3(1.0, height, 1.0)), Vector3(-half, height * 0.5, 0.0))
	right.transform = Transform3D(Basis.from_scale(Vector3(1.0, height, 1.0)), Vector3(half, height * 0.5, 0.0))
	bar.material_override = _material(color, alpha)
	bar.transform = Transform3D(Basis.from_scale(Vector3(width, 0.9, 0.06)), Vector3(0.0, height - 0.45, 0.0))
	g.visible = true


## Shows gate `index` of the course (the next one to cross) and the one after
## it, fainter; the last gate is drawn as the finish. index >= size hides both.
func show_gates(course: EventCourse, index: int, color_type: int = 0) -> void:
	if _gate_next == null:
		_gate_next = _make_gate()
		_gate_after = _make_gate()
	var n := course.size() if course != null else 0
	var color: Color = TYPE_COLORS[clampi(color_type, 0, TYPE_COLORS.size() - 1)]
	if index < n:
		var last := index == n - 1
		_place_gate(_gate_next, course.gate_transform(index), course.gate_half[index] * 2.0, COLOR_FINISH if last else color, 0.55, 5.0)
	else:
		_gate_next.visible = false
	if index + 1 < n:
		var last2 := index + 1 == n - 1
		_place_gate(_gate_after, course.gate_transform(index + 1), course.gate_half[index + 1] * 2.0, COLOR_FINISH if last2 else color, 0.22, 4.0)
	else:
		_gate_after.visible = false


func hide_gates() -> void:
	if _gate_next != null:
		_gate_next.visible = false
		_gate_after.visible = false


# ------------------------------------------------------------------- beacon ---

## The drop-off of a delivery: a ring of `radius` and a tall beam.
func show_beacon(pos: Vector3, radius: float) -> void:
	if _beacon == null:
		_beacon = Node3D.new()
		_beacon.name = "Beacon"
		add_child(_beacon)
		var color: Color = TYPE_COLORS[EventDef.Type.DELIVERY]
		_mesh(_beacon, _ring_mesh, _material(color, 1.0), Transform3D.IDENTITY, 0.0)
		_mesh(_beacon, _beam_mesh, _material(color, 0.3),
				Transform3D(Basis.from_scale(Vector3(2.0, 90.0, 2.0)), Vector3(0.0, 45.0, 0.0)), 0.0)
	_beacon.position = pos
	(_beacon.get_child(0) as MeshInstance3D).transform = Transform3D(Basis.from_scale(Vector3(radius, 2.5, radius)), Vector3(0.0, 0.12, 0.0))
	_beacon.visible = true


func hide_beacon() -> void:
	if _beacon != null:
		_beacon.visible = false

class_name GrindRail3D
extends Path3D
## A grindable rail as a node: a Path3D whose curve is the top edge the pegs
## slide on, in group "grind_rail". The GrindController accepts ANY Path3D in
## that group and reads these five tags as properties or as metadata, so a
## Spot Builder rail needs nothing from this class.
##
## (The class is not called `GrindRail`: res://stunts/grind_rail.gd, the stunt
## system's lock sampler, already owns that global name. See docs/GRIND_RAILS.md.)
##
## Convention for kind "ledge": the solid is to the LEFT of the point order;
## the bike grinds on the right.

@export var rail_id: StringName = &""
@export var spot_id: StringName = &""
@export var material_type: StringName = &"stainless"
@export var kind: StringName = &"flat"
@export_range(1, 5) var difficulty_tier := 1
## Adds a GrindTrigger (Area3D) child. Off by default: the lock test is analytic.
@export var with_trigger := false
## Builds a plain visual from the curve (tube / ledge / W-beam by kind).
## Hero spots and chunk rails bring their own merged meshes and leave it off.
@export var build_visual := false
## Height of the rail above the ground under it, for the built visual's posts.
@export var visual_drop := 0.9

var trigger: GrindTrigger


static func from_points(points: PackedVector3Array, p_material: StringName = &"stainless", p_kind: StringName = &"flat",
		p_tier := 1, p_rail_id: StringName = &"", p_spot_id: StringName = &"") -> GrindRail3D:
	var rail := GrindRail3D.new()
	rail.rail_id = p_rail_id
	rail.spot_id = p_spot_id
	rail.material_type = p_material
	rail.kind = p_kind
	rail.difficulty_tier = p_tier
	rail.set_points(points)
	if p_rail_id != &"":
		rail.name = String(p_rail_id)
	return rail


static func from_record(rec: Dictionary) -> GrindRail3D:
	return from_points(rec["points"], rec["material"], rec["kind"], int(rec["tier"]), rec["rail_id"], rec.get("spot_id", &""))


## Straight segments between `points` (local space).
func set_points(points: PackedVector3Array) -> void:
	var c := Curve3D.new()
	c.bake_interval = 0.5
	for p in points:
		c.add_point(p)
	curve = c
	if is_inside_tree():
		refresh()


func get_points() -> PackedVector3Array:
	var out := PackedVector3Array()
	if curve != null:
		for i in curve.point_count:
			out.append(curve.get_point_position(i))
	return out


func get_data() -> GrindRailData:
	return GrindRailIndex.data_of(self)


func to_record() -> Dictionary:
	return RailCatalog.make_record(rail_id, material_type, kind, difficulty_tier, GrindRailData.world_points(self), spot_id)


func _enter_tree() -> void:
	add_to_group(GrindRailIndex.GROUP)


func _ready() -> void:
	refresh()


func _exit_tree() -> void:
	GrindRailIndex.remove_node(self)


## Call after moving the node or editing the curve at run time.
func refresh() -> void:
	if rail_id == &"":
		rail_id = StringName(name)
	GrindRailIndex.add_node(self)
	if with_trigger and trigger == null:
		trigger = GrindTrigger.for_points(get_points())
		add_child(trigger)
	if build_visual:
		_build_visual()


func _build_visual() -> void:
	for n in ["RailMesh", "RailMeshSolid"]:
		var old := get_node_or_null(n)
		if old != null:
			old.free()
	var pts := get_points()
	if pts.size() < 2:
		return
	var b := RailMeshBuilder.new()
	var mat := GrindMaterials.index_of(material_type)
	match kind:
		&"ledge":
			b.ledge(pts, 0.5, visual_drop, mat)
		&"guardrail":
			b.w_beam(pts, visual_drop, 2.0, mat)
		_:
			b.tube(mat, pts, 0.03)
			b.posts_along(mat, pts, visual_drop, 2.0, 0.022, Vector3(0.0, -0.03, 0.0))
	var body := b.attach(self)
	var d := get_data()
	if d != null:
		d.solid = body

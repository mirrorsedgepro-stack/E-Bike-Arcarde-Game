class_name GrindTrigger
extends Area3D
## Optional broad-phase volume around a rail: one box per rail, on the bike's
## layer. The controller's lock test is analytic (GrindRailIndex), so nothing
## depends on this node; it exists for systems that want enter / exit events
## ("a bike is at this rail": prompts, cameras, AI) without polling.

signal bike_entered(bike: Node3D)
signal bike_exited(bike: Node3D)

const LAYER_BIKE := 2
const MARGIN := 1.2


static func for_points(points: PackedVector3Array) -> GrindTrigger:
	var t := GrindTrigger.new()
	t.name = "GrindTrigger"
	t.collision_layer = 0
	t.collision_mask = LAYER_BIKE
	t.monitorable = false
	if points.size() >= 2:
		var box := AABB(points[0], Vector3.ZERO)
		for p in points:
			box = box.expand(p)
		box = box.grow(MARGIN)
		var shape := BoxShape3D.new()
		shape.size = box.size
		var cs := CollisionShape3D.new()
		cs.shape = shape
		cs.position = box.get_center()
		t.add_child(cs)
	return t


func _ready() -> void:
	body_entered.connect(func(b: Node3D) -> void: bike_entered.emit(b))
	body_exited.connect(func(b: Node3D) -> void: bike_exited.emit(b))

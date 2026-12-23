class_name GrindKit
extends RefCounted
## One call that gives a player bike the whole grind feature:
##
##   GrindKit.attach(bike, map_id, world, hud_layer)
##
##   GrindController  child of the bike (group "grind_controller")
##   GrindFx          sparks / dust / sound / Arcade rail highlight
##   static rails     the map's built-in hero zones (StaticRails), under `world`
##   SpotRecords + RailKingBanner   named-spot records and the "KING OF THE RAIL" banner
##
## Safe to call twice (returns the existing controller) and with nulls
## (`world` null: no static rails; `hud_layer` null: its own CanvasLayer).

const CONTROLLER_NAME := "GrindController"


static func attach(bike: Node3D, map_id := "", world: Node3D = null, hud_layer: Node = null) -> GrindController:
	if bike == null:
		return null
	var existing := bike.get_node_or_null(CONTROLLER_NAME) as GrindController
	if existing != null:
		return existing
	var controller := GrindController.new()
	controller.name = CONTROLLER_NAME
	bike.add_child(controller)
	var fx := GrindFx.new()
	fx.name = "GrindFx"
	controller.add_child(fx)
	fx.bind(controller)
	if world != null:
		add_static_rails(world, map_id)
	var records := SpotRecords.create(map_id)
	records.name = "SpotRecords"
	controller.add_child(records)
	if hud_layer == null:
		var layer := CanvasLayer.new()
		layer.name = "GrindLayer"
		controller.add_child(layer)
		hud_layer = layer
	hud_layer.add_child(RailKingBanner.create(records))
	return controller


## The map's built-in hero zones (nothing for streamed or unknown maps).
static func add_static_rails(world: Node3D, map_id: String) -> Array[HeroSpot]:
	var out: Array[HeroSpot] = []
	if world.has_node(^"StaticRails"):
		return out
	var rows := StaticRails.placements(map_id)
	if rows.is_empty():
		return out
	var root := Node3D.new()
	root.name = "StaticRails"
	world.add_child(root)
	for row: Array in rows:
		var spot := HeroSpot.new()
		spot.zone_id = row[0]
		spot.name = "Hero_" + String(row[0])
		spot.transform = StaticRails.transform_of(row)
		root.add_child(spot)
		out.append(spot)
	return out

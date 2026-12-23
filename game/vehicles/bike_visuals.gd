class_name BikeVisuals
extends RefCounted
## Picks and maintains what a player bike looks like:
##   * a roster bike with an installed user model  -> ModelBikeVisual
##   * every other bike                            -> ProceduralBikeVisual
## and hands that visual's grips / pegs / seat to the RiderRig on the bike.
##
## refresh(bike) is called by PlayerBike.rebuild() and Garage.apply_to_bike();
## it reads the node metadata the garage sets (garage_bike_id, garage_flags,
## garage_cosmetics, garage_loadout). Without a garage the style follows the
## native preset and the paint is PlayerBike.frame_color. Idempotent.

## Master switch (a test or a dedicated server can leave the boxes alone).
static var enabled := true
## Test hook: behave as if no user bike model were installed.
static var models_enabled := true

## Native preset -> [style, variant] when the bike is not a roster bike.
const PRESET_STYLES: Array = [["mtb", 1], ["light", 0], ["perf", 1], ["mx", 0]]


## Roster row (BikeData.BIKES or MODEL_BIKES) for an id; {} when unknown.
static func bike_def(id: StringName) -> Dictionary:
	if id == &"":
		return {}
	for row: Dictionary in BikeData.BIKES:
		if row.id == id:
			return row
	for row: Dictionary in BikeData.MODEL_BIKES:
		if row.id == id:
			return row
	return {}


## Is this optional roster row usable (its user model is installed)?
static func model_available(model_id: String) -> bool:
	return models_enabled and ModelBikeVisual.is_installed(model_id)


const MANAGED := &"bike_visuals_managed"


## The visual refresh() put on the bike (ModelBikeVisual / ProceduralBikeVisual), or null.
static func current(bike: Node) -> Node3D:
	if bike == null:
		return null
	for child in bike.get_children():
		if child.has_meta(MANAGED) and not child.is_queued_for_deletion():
			return child as Node3D
	return null


# A ModelBikeVisual somebody else added by hand (tests, tools): it wins.
static func _foreign_model(bike: Node) -> bool:
	for child in bike.get_children():
		if child is ModelBikeVisual and not child.has_meta(MANAGED) and not child.is_queued_for_deletion() \
				and (child as ModelBikeVisual).is_model_loaded():
			return true
	return false


static func refresh(bike: Node) -> void:
	if bike == null or not is_instance_valid(bike) or not (bike is Node3D):
		return
	hide_placeholder_rider(bike)
	if not enabled or not bike.has_method(&"get_spec"):
		return
	if _foreign_model(bike):
		_drop(bike, current(bike))
		return
	var id := StringName(str(bike.get_meta(&"garage_bike_id", "")))
	var def := bike_def(id)
	var model := str(def.get("model", ""))
	var old := current(bike)
	if model != "" and model_available(model):
		var mv := old as ModelBikeVisual
		if mv == null or mv.model_id != model:
			_drop(bike, old)
			mv = ModelBikeVisual.new()
			mv.set_meta(MANAGED, true)
			mv.model_id = model
			mv.mounts_override = def.get("mounts", {})
			mv.model_scale = float(def.get("model_scale", 1.0))
			mv.fit = def.get("fit", {})
			bike.add_child(mv)
		else:
			mv.mounts_override = def.get("mounts", {})
			mv.fit = def.get("fit", {})
			mv.refit()
		if mv.is_model_loaded():
			push_mounts(bike, mv.get_rider_mounts())
			return
		_drop(bike, mv)      # broken asset: fall through to the procedural bike
		old = null
	var pv := old as ProceduralBikeVisual
	if pv == null:
		_drop(bike, old)
		pv = ProceduralBikeVisual.new()
		pv.set_meta(MANAGED, true)
	var look: Dictionary = BikeData.VISUALS.get(id, {})
	var preset := clampi(int(bike.get(&"preset")) if &"preset" in bike else 1, 0, PRESET_STYLES.size() - 1)
	pv.style = str(look.get("style", PRESET_STYLES[preset][0]))
	pv.variant = int(look.get("variant", PRESET_STYLES[preset][1]))
	var cosmetics: Dictionary = bike.get_meta(&"garage_cosmetics", {})
	if cosmetics.has("frame"):
		pv.paint = cosmetics.frame
		pv.accent = cosmetics.get("accent", (cosmetics.frame as Color).darkened(0.4))
		pv.pattern = str(cosmetics.get("pattern", "factory"))
	else:
		var frame: Variant = bike.get(&"frame_color") if &"frame_color" in bike else null
		pv.paint = frame if frame is Color else Color(0.92, 0.38, 0.08)
		pv.accent = Color(0.93, 0.93, 0.9) if pv.paint.get_luminance() < 0.5 else Color(0.10, 0.10, 0.11)
		pv.pattern = "factory"
	var flags: Dictionary = bike.get_meta(&"garage_flags", {})
	pv.scrape_bar = _flag(flags, &"scrape_bar")
	pv.stunt_pegs = _flag(flags, &"stunt_pegs")
	var loadout: Dictionary = bike.get_meta(&"garage_loadout", {})
	pv.bars = str(loadout.get(&"bars", loadout.get("bars", "")))
	if pv.get_parent() == null:
		bike.add_child(pv)       # _ready() builds
	else:
		pv.rebuild()


## Gives `mounts` to every RiderRig that is a child of the bike.
static func push_mounts(bike: Node, mounts: RiderMounts) -> void:
	if bike == null or mounts == null:
		return
	for child in bike.get_children():
		if child is RiderRig and (child as RiderRig).mounts != mounts:
			(child as RiderRig).mounts = mounts
			if child.is_node_ready():
				(child as RiderRig).rebuild_mounts()


## Takes them back (the rig derives its own again).
static func release_mounts(bike: Node, mounts: RiderMounts) -> void:
	if bike == null or mounts == null:
		return
	for child in bike.get_children():
		if child is RiderRig and (child as RiderRig).mounts == mounts:
			(child as RiderRig).mounts = null
			if child.is_node_ready() and not child.is_queued_for_deletion():
				(child as RiderRig).rebuild_mounts()


## PlayerBike.rebuild() makes a new placeholder "Rider" (capsule + ball) every
## time, visible. A RiderRig on the bike hides it when it next ticks - which is
## up to half a second later, and never while the tree is paused (the garage
## at a safehouse rebuilds the bike under a paused tree). This hides it in the
## same call, whenever a full-body rider is on the bike.
static func hide_placeholder_rider(bike: Node) -> void:
	var has_rig := false
	for child in bike.get_children():
		if child is RiderRig and (child as RiderRig).hide_bike_placeholder and not child.is_queued_for_deletion():
			has_rig = true
			break
	if not has_rig:
		return
	for node in bike.get_children():
		if node is Node3D and not node.is_queued_for_deletion() and not (node is RiderRig):
			var rider := node.get_node_or_null(^"Rider") as Node3D
			if rider != null and rider.visible and node.get_node_or_null(^"WheelFront") != null:
				rider.visible = false


## Shows / hides PlayerBike's placeholder boxes (never its Rider node: the
## RiderRig owns that). PlayerBike names the root "Visual"; right after a
## rebuild() the new one is auto-renamed, so also recognise it by its wheels.
static func set_placeholder_visible(bike: Node, shown: bool) -> void:
	for node in bike.get_children():
		if not (node is Node3D) or node.is_queued_for_deletion() or node is ModelBikeVisual or node is ProceduralBikeVisual:
			continue
		if not String(node.name).contains("Visual") and node.get_node_or_null(^"WheelFront") == null:
			continue
		for child in node.get_children():
			if child is Node3D and child.name != &"Rider" and (child as Node3D).visible != shown:
				(child as Node3D).visible = shown


static func _flag(flags: Dictionary, key: StringName) -> bool:
	var v: Variant = flags.get(key, flags.get(String(key), false))
	return v is bool and v


static func _drop(bike: Node, node: Node) -> void:
	if node != null and node.get_parent() == bike:
		bike.remove_child(node)
		node.queue_free()

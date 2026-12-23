class_name TutorialMap
extends MapSession
## The tutorial yard: a flat pad with two lanes, built in code from the Spot
## Builder's pieces (no asset files), where TutorialGuide walks a new player
## through the basics: the first steps on the tier 1 starter bike, the rest
## on a lent bigger bike (LOANER_BIKE) that has a STREET power map.
##
##   x =  0   start pad and the JUMP lane: Kicker S at z = -45
##   x = 14   the GRIND lane: a low deck the bike starts on, and a 16 m level
##            rail from its end, beside the centre line
##
## The bike rides -Z. Started with Shell.launch_tutorial(tree) (first-run
## flow, Help screen); it is not a MapRegistry map, so it never becomes "last map",
## has no ride map and no LAN client.

const SCENE := Shell.TUTORIAL_SCENE
## The bike lent from the power-map step on. Measured (stock, weight back,
## throttle pinned for 5 s from a slow roll): in STREET it is the smallest
## bike that holds a wheelie instead of either not lifting (every tier 2
## bike: 7..11 deg) or looping out - 42 deg for 4.0 s in Realistic, 27 deg
## for 4.4 s in Arcade; in FULL it loops out in 0.36 s in Realistic.
const LOANER_BIKE := &"southerly_20"
const PAD_SIZE := 700.0
const LANE_JUMP_X := 0.0
const LANE_GRIND_X := 14.0
const KICKER_Z := -45.0
const DECK_START_Z := -1.0
const DECK_END_Z := -26.0
const DECK_WIDTH := 4.0
const DECK_HEIGHT := 0.6
const RAIL_OFFSET_X := -0.22         ## rail beside the lane's centre line (the wheels pass it)
const RAIL_ABOVE_DECK := 0.04
const RAIL_GAP := 0.25               ## deck edge to the rail's first point
const RAIL_LENGTH := 16.0
const SURFACE_ASPHALT := 0

var gameplay: MapGameplay
var guide: TutorialGuide
## Step to start on (tests, "replay from step").
var start_step := 0


func _ready() -> void:
	add_to_group(&"map_session")
	super._ready()
	if bike == null:
		return
	gameplay = MapGameplay.new()
	gameplay.name = "Gameplay"
	add_child(gameplay)
	guide = TutorialGuide.new()
	guide.name = "TutorialGuide"
	add_child(guide)
	guide.setup(self, gameplay, start_step)


func _pick_spawn() -> Transform3D:
	return station("start")


## Ground transforms the guide puts the bike on.
func station(id: String) -> Transform3D:
	match id:
		"jump":
			return Transform3D(Basis.IDENTITY, Vector3(LANE_JUMP_X, 0.0, -4.0))
		"grind":
			return Transform3D(Basis.IDENTITY, Vector3(LANE_GRIND_X, DECK_HEIGHT, -4.0))
	return Transform3D(Basis.IDENTITY, Vector3(LANE_JUMP_X, 0.0, 0.0))


## Where the beacon of a step stands (Vector3.INF = no beacon).
func beacon_point(step_id: String) -> Vector3:
	match step_id:
		"jump":
			return Vector3(LANE_JUMP_X, 0.0, KICKER_Z)
		"grind":
			return Vector3(LANE_GRIND_X, 0.0, DECK_END_Z - 4.0)
	return Vector3.INF


## Catalogue id of a tutorial bike: "starter" = the tier 1 starter (whatever
## the player owns: a tier 4 bike at full power loops out in about a second),
## "loaner" = LOANER_BIKE, or without it the first tier 2+ bike whose
## controller has a STREET map, "own" = the slot's active bike.
func tutorial_bike(kind: String) -> StringName:
	var catalog := gameplay.garage.catalog
	if kind == "own":
		return gameplay.garage.get_active_bike_id()
	if kind == "loaner":
		if catalog.has_bike(LOANER_BIKE) and (catalog.flags_for(LOANER_BIKE, {}).get(&"power_maps", []) as Array).has(EBikeBody3D.POWER_MAP_STREET):
			return LOANER_BIKE
		for id: StringName in catalog.bike_order:
			var maps: Array = catalog.flags_for(id, {}).get(&"power_maps", [])
			if int(catalog.bike(id).tier) >= 2 and maps.has(EBikeBody3D.POWER_MAP_STREET):
				return id
	return BikeData.STARTER_BIKE if catalog.has_bike(BikeData.STARTER_BIKE) else gameplay.garage.get_active_bike_id()


## Puts the rider on a tutorial bike (the garage's build of it: stock for a
## bike the player does not own; nothing is bought or saved). The loaner starts in STREET. Returns true when the bike changed.
func use_bike(kind: String) -> bool:
	var id := tutorial_bike(kind)
	if id == &"" or bike.get_meta(&"garage_bike_id", &"") == id:
		return false
	gameplay.garage.apply_to_bike(bike, id)
	if kind == "loaner":
		bike.power_map = EBikeBody3D.POWER_MAP_STREET
	if gameplay.handling != null:
		gameplay.handling.reapply()
	if hud != null:
		hud.refresh_bike_name()
	if gameplay.rider != null:
		gameplay.rider.rebuild_mounts()
	return true


func _build_world() -> void:
	build_environment("day", 0.0018, 90.0)
	var ground := new_static_body("Ground", SURFACE_ASPHALT)
	add_box_shape(ground, Vector3(0.0, -0.5, -PAD_SIZE * 0.25), Vector3(PAD_SIZE, 1.0, PAD_SIZE))
	var plane := PlaneMesh.new()
	plane.size = Vector2(PAD_SIZE, PAD_SIZE)
	var ground_mesh := MeshInstance3D.new()
	ground_mesh.mesh = plane
	ground_mesh.position = Vector3(0.0, 0.0, -PAD_SIZE * 0.25)
	ground_mesh.material_override = _flat(Color(0.20, 0.21, 0.23), 0.92)
	world.add_child(ground_mesh)
	var paint := _flat(Color(0.86, 0.86, 0.82), 0.7)
	var accent := _flat(ShellTheme.COL_FOCUS, 0.6)
	# Start box and the two lanes' edge lines.
	_quad(Vector3(LANE_JUMP_X, 0.0, 2.2), Vector2(6.0, 0.25), paint)
	for side: float in [-1.0, 1.0]:
		_quad(Vector3(LANE_JUMP_X + side * 3.0, 0.0, -30.0), Vector2(0.14, 64.0), paint)
	for i: int in 7:
		_quad(Vector3(LANE_JUMP_X, 0.0, -8.0 - 5.0 * i), Vector2(0.14, 2.0), accent)
	# 10 m marks along the open side of the pad (speed reference for the first steps).
	for i: int in 16:
		_quad(Vector3(-9.0, 0.0, -10.0 * i), Vector2(3.0, 0.2), paint)

	_piece(&"kicker_s", Vector3(LANE_JUMP_X, 0.0, KICKER_Z), 1)
	_build_grind_lane()
	_sign("JUMP", Vector3(LANE_JUMP_X - 3.6, 0.0, KICKER_Z + 6.0))
	_sign("GRIND", Vector3(LANE_GRIND_X + 3.6, 0.0, DECK_END_Z))


# The grind lane: a low deck the bike starts on and, from just past its end,
# a level rail at deck height beside the centre line. Riding straight off the
# end puts both wheels in the air with the pegs a hand above the rail, which
# is what a lock-on needs in both handling modes (Realistic never locks with
# a wheel on the ground); no jump has to be timed.
func _build_grind_lane() -> void:
	var deck := new_static_body("GrindDeck", SURFACE_ASPHALT)
	var mid_z := (DECK_START_Z + DECK_END_Z) * 0.5
	var size := Vector3(DECK_WIDTH, DECK_HEIGHT, DECK_START_Z - DECK_END_Z)
	add_box_shape(deck, Vector3(LANE_GRIND_X, DECK_HEIGHT * 0.5, mid_z), size)
	var box := BoxMesh.new()
	box.size = size
	var mi := MeshInstance3D.new()
	mi.mesh = box
	mi.position = Vector3(LANE_GRIND_X, DECK_HEIGHT * 0.5, mid_z)
	mi.material_override = _flat(Color(0.30, 0.31, 0.34), 0.85)
	world.add_child(mi)
	var accent := _flat(ShellTheme.COL_FOCUS, 0.6)
	_quad(Vector3(LANE_GRIND_X, DECK_HEIGHT, DECK_END_Z + 0.3), Vector2(DECK_WIDTH, 0.3), accent)
	for i: int in 4:
		_quad(Vector3(LANE_GRIND_X, DECK_HEIGHT, DECK_START_Z - 6.0 - 5.0 * i), Vector2(0.14, 2.0), accent)
	var x := LANE_GRIND_X + RAIL_OFFSET_X
	var y := DECK_HEIGHT + RAIL_ABOVE_DECK
	var pts := PackedVector3Array([Vector3(x, y, DECK_END_Z - RAIL_GAP), Vector3(x, y, DECK_END_Z - RAIL_GAP - RAIL_LENGTH)])
	var root := Node3D.new()
	root.name = "TutorialRail"
	world.add_child(root)
	var body := StaticBody3D.new()
	body.name = "Body"
	body.collision_layer = LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", SpotCatalog.surface_id("PAINT_METAL"))
	body.add_to_group(SpotCatalog.SOLID_GROUP)
	root.add_child(body)
	SpotCatalog._build_rail_geometry(body, body, pts, SpotCatalog.COL_PAINTED)
	var info := {"material_type": &"stainless", "rail_kind": &"flat", "tier": 1}
	root.add_child(SpotCatalog.make_rail(info, pts, &"tutorial_rail", "tutorial_rail"))


func _piece(id: StringName, at: Vector3, serial: int) -> void:
	var node := SpotCatalog.build(id, false, &"", serial)
	if node != null:
		node.position = at
		world.add_child(node)


func _quad(at: Vector3, size: Vector2, mat: Material) -> void:
	var mesh := PlaneMesh.new()
	mesh.size = size
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.position = at + Vector3(0.0, 0.012, 0.0)
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	world.add_child(mi)


func _sign(text: String, at: Vector3) -> void:
	var label := Label3D.new()
	label.text = text
	label.font_size = 160
	label.pixel_size = 0.008
	label.outline_size = 24
	label.modulate = ShellTheme.COL_FOCUS
	label.billboard = BaseMaterial3D.BILLBOARD_FIXED_Y
	label.position = at + Vector3(0.0, 2.4, 0.0)
	world.add_child(label)


static func _flat(colour: Color, roughness: float) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = colour
	mat.roughness = roughness
	return mat

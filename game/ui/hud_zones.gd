class_name HudZones
extends RefCounted
## Where each part of the ride HUD lives, in 1920x1080 canvas units (the project
## stretches the canvas, so 1280x720 is the same layout at two thirds the size),
## and the one switch that hides the whole ride HUD under a full-screen menu.
##
##   top left        button prompt row, riding hints (RideControls, RideHints)
##   left, middle    venue lap panel and its lap flash (VenueHud)
##   bottom left     bike info lines (BikeHud)
##   top centre      wanted stars and status (HeatHud), then the event run panel
##                   and result card from EVENT_PANEL_TOP (EventHud)
##   centre          toasts, messages, countdown, landing stamp, banked popup
##   bottom centre   event start prompt, ending EVENT_PROMPT_GAP above the speed
##                   readout (BikeHud)
##   top right       frame times (telemetry only), then the scoreboard from
##                   SCOREBOARD_TOP down to SCOREBOARD_MAX_BOTTOM at most
##   right, middle   cash, level and the combo panel (StuntHud): the block ends
##                   STUNT_GAP above the minimap and grows upwards, and drops its
##                   optional lines when the scoreboard is long
##   bottom right    minimap (RideMap), telemetry bars under it (BikeHud)
##
## Full-screen menus that leave the 3D view visible (garage, big map) hide the
## ride HUD with `cover()` instead of drawing over it.

const RIGHT_MARGIN := 32.0
const LEFT_MARGIN := 28.0
const COLUMN_W := 330.0

const SCOREBOARD_TOP := 112.0
const SCOREBOARD_MAX_BOTTOM := 340.0

const MINIMAP_SIZE := 230.0
const MINIMAP_RIGHT := 24.0
## Distance of the minimap's bottom edge from the bottom of the screen (the
## telemetry bars sit under it).
const MINIMAP_BOTTOM := 226.0
const STUNT_GAP := 14.0
## Bottom edge of the stunt block, measured up from the bottom of the screen.
const STUNT_BLOCK_BOTTOM := MINIMAP_BOTTOM + MINIMAP_SIZE + STUNT_GAP
const STUNT_BLOCK_WIDTH := 420.0

const VENUE_PANEL_TOP := 530.0
const VENUE_PANEL_W := 384.0

const EVENT_PANEL_TOP := 160.0
## The speed readout's label starts this far above the bottom edge.
const SPEED_TOP := 170.0
const EVENT_PROMPT_GAP := 34.0

## Group of every Control that belongs to the ride HUD.
const GROUP := &"ride_hud"
const _META := &"hud_cover_keys"


## Registers a HUD root so `cover()` can hide it. Call from `_ready()`.
static func register(item: CanvasItem) -> void:
	item.add_to_group(GROUP)
	var tree := item.get_tree() if item.is_inside_tree() else null
	if tree != null and is_covered(tree):
		item.modulate.a = 0.0


## Hides (`on`) or shows the whole ride HUD. `key` names who asks; the HUD
## comes back when every key has been released. Visibility flags are left
## alone (the HUD settings own those), the parts are made transparent instead.
static func cover(tree: SceneTree, key: StringName, on: bool) -> void:
	if tree == null:
		return
	var keys: Array = tree.get_meta(_META, [])
	if on and not keys.has(key):
		keys.append(key)
	elif not on:
		keys.erase(key)
	tree.set_meta(_META, keys)
	var alpha := 0.0 if not keys.is_empty() else 1.0
	for node: Node in tree.get_nodes_in_group(GROUP):
		if node is CanvasItem:
			(node as CanvasItem).modulate.a = alpha


static func is_covered(tree: SceneTree) -> bool:
	return tree != null and not (tree.get_meta(_META, []) as Array).is_empty()

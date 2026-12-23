class_name MapDef
extends RefCounted
## One playable map: what to load, what it needs on disk, how traffic drives.
## Built by MapRegistry; plain data so menus, the server and tests can read it
## without loading the map.

var id: StringName
var title := ""
var description := ""
## Scene whose root is a MapSession (or, for the testbed, the Testbed node).
var scene_path := ""
## Properties set on the scene root before it enters the tree.
var scene_properties := {}
## Files that must exist for the full map; when some are missing the scene
## still loads and shows a fallback (see `fallback_note`).
var required_files: PackedStringArray = []
var fallback_note := ""
## Japan and Australia both keep left.
var left_hand_traffic := true
## Metres per source unit applied by the map builder (1 = as authored).
var world_scale := 1.0
## Optional road centre-line hints for the traffic AI (world metres JSON).
var road_hints_path := ""
## Lighting preset name understood by the map scene ("day", "dusk", "night").
var environment := "day"
## False = listed but not buildable yet (placeholder entry).
var playable := true


func missing_files() -> PackedStringArray:
	var out: PackedStringArray = []
	for path in required_files:
		if not (FileAccess.file_exists(path) or ResourceLoader.exists(path)):
			out.append(path)
	return out


func is_installed() -> bool:
	return playable and missing_files().is_empty()


## Instantiates the map scene with its properties applied (not yet in the tree).
func instantiate() -> Node:
	if not playable or scene_path.is_empty() or not ResourceLoader.exists(scene_path):
		return null
	var packed := load(scene_path) as PackedScene
	if packed == null:
		return null
	var node := packed.instantiate()
	for key: String in scene_properties:
		node.set(key, scene_properties[key])
	return node

extends Node
## Autoload `Quality`: render-quality presets sized for mini-PC iGPUs, and the
## fallback ladder for weaker ones (docs/PERFORMANCE.md has the measurements).
##
## The project defaults (project.godot) already are the MINI_PC preset; this
## node lets the game or the command line switch at runtime:
##
##   godot --path game -- --quality=balanced --scale=0.85
##   godot --path game -- --quality=low            # MINI_PC_LOW: Intel iGPUs, 4 GB machines
##
## For very weak GPUs start with the Mobile renderer instead:
##   godot --path game --rendering-method mobile
## (single-pass lighting, no FSR; scaling falls back to bilinear).
##
## apply() sets the viewport (scale, AA, shadow filter) and then tells the
## world: every node in the group "map_session" with `apply_quality(preset)`
## (OranParkMap: skyline, LOD distances, shadow range, building shadows,
## texture limit) and every node in the group "quality_listener" (NpcPresenter:
## draw caps; VfxDirector: particle cap). Nodes created later read
## `Quality.settings()` in their _ready().

## Values are stable (saves, GameSettings and maps index tables with them):
## new presets are appended.
enum Preset { MINI_PC = 0, BALANCED = 1, HIGH = 2, MINI_PC_LOW = 3 }

const PRESET_NAMES := {
	"minipc": Preset.MINI_PC, "balanced": Preset.BALANCED, "high": Preset.HIGH,
	"low": Preset.MINI_PC_LOW, "minipc_low": Preset.MINI_PC_LOW,
}
const LISTENER_GROUP := &"quality_listener"

## The ladder. Keys:
##   scale              3D render scale (FSR 1 upscale below 1.0)
##   msaa, fxaa         anti-aliasing
##   shadow_filter      RenderingServer.SHADOW_QUALITY_*
##   shadow_distance    sun shadow range on streamed maps, metres
##   building_shadows   LOD0 buildings cast shadows (streamed maps)
##   skyline            far ring radius in chunks: 2 = 5 x 5, 3 = 7 x 7
##   lod0_end           building LOD0 -> LOD1 distance, metres
##   terrain_detail     scale of the terrain LOD ranges
##   texture_limit      largest edge of the shared world textures (0 = as imported, 2048)
##   npc_vehicles       hard cap of NPC vehicle visuals
##   npc_distance       NPC vehicle draw distance, metres
##   peds               pedestrians drawn at most
##   particles          VfxDirector.particle_cap (estimated live particles)
const LADDER := {
	Preset.MINI_PC_LOW: {
		"scale": 0.6, "msaa": Viewport.MSAA_DISABLED, "fxaa": true, "shadow_filter": RenderingServer.SHADOW_QUALITY_HARD,
		"shadow_distance": 50.0, "building_shadows": false, "skyline": 2, "lod0_end": 150.0, "terrain_detail": 0.6,
		"texture_limit": 1024, "npc_vehicles": 24, "npc_distance": 180.0, "peds": 80, "particles": 1500,
	},
	Preset.MINI_PC: {
		"scale": 0.77, "msaa": Viewport.MSAA_DISABLED, "fxaa": true, "shadow_filter": RenderingServer.SHADOW_QUALITY_SOFT_VERY_LOW,
		"shadow_distance": 80.0, "building_shadows": true, "skyline": 2, "lod0_end": 220.0, "terrain_detail": 0.8,
		"texture_limit": 0, "npc_vehicles": 40, "npc_distance": 260.0, "peds": 160, "particles": 2200,
	},
	Preset.BALANCED: {
		"scale": 0.9, "msaa": Viewport.MSAA_DISABLED, "fxaa": true, "shadow_filter": RenderingServer.SHADOW_QUALITY_SOFT_LOW,
		"shadow_distance": 110.0, "building_shadows": true, "skyline": 3, "lod0_end": 300.0, "terrain_detail": 1.0,
		"texture_limit": 0, "npc_vehicles": 40, "npc_distance": 260.0, "peds": 160, "particles": 2500,
	},
	Preset.HIGH: {
		"scale": 1.0, "msaa": Viewport.MSAA_2X, "fxaa": false, "shadow_filter": RenderingServer.SHADOW_QUALITY_SOFT_MEDIUM,
		"shadow_distance": 150.0, "building_shadows": true, "skyline": 3, "lod0_end": 400.0, "terrain_detail": 1.3,
		"texture_limit": 0, "npc_vehicles": 48, "npc_distance": 300.0, "peds": 200, "particles": 3000,
	},
}

var current: Preset = Preset.MINI_PC


func _ready() -> void:
	var preset := current
	var scale_override := -1.0
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--quality="):
			preset = PRESET_NAMES.get(arg.trim_prefix("--quality=").to_lower(), preset)
		elif arg.begins_with("--scale="):
			scale_override = clampf(arg.trim_prefix("--scale=").to_float(), 0.4, 1.0)
	apply(preset, scale_override)


## The ladder row of `preset` (default: the current one). Read-only.
func settings(preset: int = -1) -> Dictionary:
	return LADDER.get(preset if preset >= 0 else int(current), LADDER[Preset.MINI_PC])


func preset_name(preset: int = -1) -> String:
	match (preset if preset >= 0 else int(current)):
		Preset.MINI_PC_LOW:
			return "MINI_PC_LOW"
		Preset.BALANCED:
			return "BALANCED"
		Preset.HIGH:
			return "HIGH"
	return "MINI_PC"


func apply(preset: Preset, scale_override := -1.0) -> void:
	if not LADDER.has(preset):
		preset = Preset.MINI_PC
	current = preset
	var s: Dictionary = LADDER[preset]
	var vp := get_viewport()
	vp.msaa_3d = s["msaa"]
	vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA if s["fxaa"] else Viewport.SCREEN_SPACE_AA_DISABLED
	var scale: float = scale_override if scale_override > 0.0 else float(s["scale"])
	vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR if float(s["scale"]) < 1.0 else Viewport.SCALING_3D_MODE_BILINEAR
	vp.scaling_3d_scale = scale
	RenderingServer.directional_soft_shadow_filter_set_quality(s["shadow_filter"])
	RenderingServer.positional_soft_shadow_filter_set_quality(s["shadow_filter"])
	# The world: maps first (they own draw distances), then everything else that listens.
	var tree := get_tree()
	if tree == null:
		return
	for map: Node in tree.get_nodes_in_group(&"map_session"):
		if map.has_method(&"apply_quality"):
			map.call(&"apply_quality", int(preset))
	tree.call_group(LISTENER_GROUP, &"apply_quality", int(preset))

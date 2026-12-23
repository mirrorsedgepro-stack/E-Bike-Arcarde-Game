extends Node
## Autoload `Quality`: render-quality presets sized for a Radeon 680M mini PC.
##
## The project defaults (project.godot) already are the MINI_PC preset; this
## node lets the game or the command line switch at runtime:
##
##   godot --path game -- --quality=balanced --scale=0.85
##
## For very weak GPUs start with the Mobile renderer instead:
##   godot --path game --rendering-method mobile
## (single-pass lighting, no FSR; scaling falls back to bilinear).

enum Preset { MINI_PC, BALANCED, HIGH }

const PRESET_NAMES := { "minipc": Preset.MINI_PC, "balanced": Preset.BALANCED, "high": Preset.HIGH }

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


func apply(preset: Preset, scale_override := -1.0) -> void:
	current = preset
	var vp := get_viewport()
	var shadow_quality := RenderingServer.SHADOW_QUALITY_SOFT_VERY_LOW
	match preset:
		Preset.MINI_PC:
			vp.msaa_3d = Viewport.MSAA_DISABLED
			vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA
			vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR
			vp.scaling_3d_scale = 0.77
		Preset.BALANCED:
			vp.msaa_3d = Viewport.MSAA_DISABLED
			vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_FXAA
			vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_FSR
			vp.scaling_3d_scale = 0.9
			shadow_quality = RenderingServer.SHADOW_QUALITY_SOFT_LOW
		Preset.HIGH:
			vp.msaa_3d = Viewport.MSAA_2X
			vp.screen_space_aa = Viewport.SCREEN_SPACE_AA_DISABLED
			vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
			vp.scaling_3d_scale = 1.0
			shadow_quality = RenderingServer.SHADOW_QUALITY_SOFT_MEDIUM
	if scale_override > 0.0:
		vp.scaling_3d_scale = scale_override
	RenderingServer.directional_soft_shadow_filter_set_quality(shadow_quality)
	RenderingServer.positional_soft_shadow_filter_set_quality(shadow_quality)

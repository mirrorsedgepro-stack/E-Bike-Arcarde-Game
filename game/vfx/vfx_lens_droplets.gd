class_name VfxLensDroplets
extends CanvasLayer
## Screen-space camera lens droplets. Driven by VfxDirector from
## VfxFxWetSpray.lens_droplets; can also be used standalone via set_intensity().

const _SHADER := preload("res://vfx/shaders/lens_droplets.gdshader")
const _P_INTENSITY := &"intensity"

var intensity := 0.0

var _rect: ColorRect
var _material: ShaderMaterial


func _init() -> void:
	layer = 5      # above the 3D view, below the HUD (HUD layers should be > 5)
	_material = ShaderMaterial.new()
	_material.shader = _SHADER
	_rect = ColorRect.new()
	_rect.name = "LensDropletRect"
	_rect.material = _material
	_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_rect.set_anchors_preset(Control.PRESET_FULL_RECT)
	_rect.visible = false
	add_child(_rect)


func set_intensity(value: float) -> void:
	value = clampf(value, 0.0, 1.0)
	if value < 0.01:
		if _rect.visible:
			_rect.visible = false
			intensity = 0.0
		return
	if absf(value - intensity) > 0.01:
		intensity = value
		_material.set_shader_parameter(_P_INTENSITY, value)
	if not _rect.visible:
		_rect.visible = true

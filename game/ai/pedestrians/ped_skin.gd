class_name PedSkin
extends Resource
## One drawable pedestrian look for PedCrowdRenderer: a mesh plus a material
## that understands the crowd instance data (see docs/PEDESTRIANS.md
## "Renderer"). The default skins are the procedural smooth figure; real
## characters drop in by supplying a baked mesh + a vertex-animation-texture
## material that reads the same INSTANCE_CUSTOM / COLOR channels.

@export var mesh: Mesh
## ShaderMaterial with a `u_time` uniform (seconds, set once per frame).
@export var material: Material
## Metres walked per full walk cycle (two steps) at scale 1.
@export var stride_m := 1.45
## Extra uniform scale applied to every instance of this skin.
@export var scale := 1.0
## State-byte variants (0..7) drawn with this skin. Empty = renderer assigns
## variants round-robin over all skins.
@export var variants := PackedInt32Array()
@export var cast_shadows := false
## The mesh carries the skirt geometry (group G_SKIRT of PedFigureMesh):
## instances with a dress / skirt outfit wear it.
@export var has_skirt := false


## Smooth procedural figure (PedFigureMesh.build_smooth). `long_top` true adds
## the skirt / dress and long hair geometry to this build.
static func procedural(girth: float, long_top: bool, shader: Shader) -> PedSkin:
	var s := PedSkin.new()
	s.mesh = PedFigureMesh.build_smooth(girth, long_top)
	s.has_skirt = long_top
	var m := ShaderMaterial.new()
	m.shader = shader
	m.set_shader_parameter(&"has_skirt", long_top)
	s.material = m
	return s


## The original 168-triangle box figure (cheapest skin; same shader).
static func box(girth: float, long_top: bool, shader: Shader) -> PedSkin:
	var s := PedSkin.new()
	s.mesh = PedFigureMesh.build(girth, long_top)
	var m := ShaderMaterial.new()
	m.shader = shader
	s.material = m
	return s

class_name PedSkin
extends Resource
## One drawable pedestrian look for PedCrowdRenderer: a mesh plus a material
## that understands the crowd instance data (see docs/PEDESTRIANS.md
## "Renderer"). The default skins are the procedural box figure; real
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


static func procedural(girth: float, long_top: bool, shader: Shader) -> PedSkin:
	var s := PedSkin.new()
	s.mesh = PedFigureMesh.build(girth, long_top)
	var m := ShaderMaterial.new()
	m.shader = shader
	s.material = m
	return s

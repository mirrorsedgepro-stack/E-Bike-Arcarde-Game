// Fake-volumetric helicopter searchlight cone. No volumetric fog, no depth
// reads: an additive cone mesh whose brightness follows a view-angle (fresnel)
// term, so the beam is bright through its core and dissolves at the
// silhouette, plus a fade along its length.
shader_type spatial;
render_mode unshaded, blend_add, cull_disabled, depth_draw_never, shadows_disabled;

uniform vec4 beam_color : source_color = vec4(0.82, 0.9, 1.0, 1.0);
uniform float intensity = 0.35;
uniform float fresnel_power = 2.2;
uniform float length_fade = 1.4;
uniform float cone_height = 60.0;      // must match the CylinderMesh height

varying float v_along;                  // 0 at the lamp, 1 at the far end

void vertex() {
	// CylinderMesh: +Y is the narrow (lamp) end.
	v_along = clamp(0.5 - VERTEX.y / cone_height, 0.0, 1.0);
}

void fragment() {
	float facing = abs(dot(normalize(NORMAL), normalize(VIEW)));
	float core = pow(facing, fresnel_power);
	float fade = 1.0 - pow(v_along, length_fade);
	// Hot spot right at the lamp.
	float lamp = 1.0 + 2.0 * (1.0 - smoothstep(0.0, 0.08, v_along));
	ALBEDO = beam_color.rgb * intensity * lamp;
	ALPHA = core * fade * beam_color.a;
}

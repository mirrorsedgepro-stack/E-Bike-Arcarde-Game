// Skid mark quad for VfxSkidMarks (MultiMesh, one draw call).
// Per instance: COLOR.rgb = mark colour (rubber black on sealed roads, dark
// soil for a rut in loose ground), COLOR.a = mark strength,
// INSTANCE_CUSTOM.x = birth time (s).
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_never, cull_disabled, shadows_disabled;

uniform float now = 0.0;
uniform float fade_time = 45.0;
uniform float max_opacity : hint_range(0.0, 1.0) = 0.8;

varying float v_alpha;
varying vec3 v_color;

void vertex() {
	float age = now - INSTANCE_CUSTOM.x;
	float fade = clamp(1.0 - age / fade_time, 0.0, 1.0);
	// Hold full strength for the first half of the life, then fade.
	v_color = COLOR.rgb;
	v_alpha = COLOR.a * smoothstep(0.0, 0.5, fade) * max_opacity;
}

void fragment() {
	// Soft edges across the tyre width; segments overlap along their length.
	float edge = smoothstep(0.0, 0.22, UV.x) * smoothstep(1.0, 0.78, UV.x);
	ALBEDO = v_color;
	ALPHA = v_alpha * edge;
}

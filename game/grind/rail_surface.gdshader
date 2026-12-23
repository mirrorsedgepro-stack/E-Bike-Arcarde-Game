// Shared surface of every grindable rail (three materials use it: stainless,
// painted steel, waxed concrete). The vertex colour's red channel is the
// grind-wear mask written by the pipeline / RailMeshBuilder: 1 on the strip
// the pegs slide on. There the base finish gives way to the wear finish
// (polished stripe, bare steel under chipped paint, dark glossy wax), which is
// what makes a rail readable at speed. No textures: breakup is value noise in
// world space. `highlight` is the Arcade rail-highlight: a soft glow on the
// wear strip within `highlight_range` of `focus` (the player's bike).
shader_type spatial;
render_mode cull_disabled, diffuse_burley, specular_schlick_ggx;

uniform vec3 base_color : source_color = vec3(0.6);
uniform vec3 wear_color : source_color = vec3(0.8);
uniform float base_roughness = 0.45;
uniform float wear_roughness = 0.15;
uniform float base_metallic = 0.9;
uniform float wear_metallic = 1.0;
uniform float grain = 0.15;            // albedo / roughness breakup of the base finish
uniform float grain_scale = 9.0;       // 1/m
uniform float edge_breakup = 0.35;     // how ragged the edge of the wear strip is
uniform float wear_specular = 0.5;
uniform vec3 focus = vec3(0.0, -10000.0, 0.0);
uniform float highlight = 0.0;
uniform float highlight_range = 25.0;
uniform vec3 highlight_color : source_color = vec3(0.25, 0.9, 1.0);

varying vec3 wpos;

float hash13(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.zyx + 31.32);
	return fract((p.x + p.y) * p.z);
}

float vnoise(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	float a = mix(mix(hash13(i), hash13(i + vec3(1, 0, 0)), f.x), mix(hash13(i + vec3(0, 1, 0)), hash13(i + vec3(1, 1, 0)), f.x), f.y);
	float b = mix(mix(hash13(i + vec3(0, 0, 1)), hash13(i + vec3(1, 0, 1)), f.x), mix(hash13(i + vec3(0, 1, 1)), hash13(i + vec3(1, 1, 1)), f.x), f.y);
	return mix(a, b, f.z);
}

void vertex() {
	wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	float n = vnoise(wpos * grain_scale) * 0.65 + vnoise(wpos * grain_scale * 3.7) * 0.35;
	float wear = smoothstep(0.3, 0.7, COLOR.r + (n - 0.5) * edge_breakup);
	vec3 base = base_color * (1.0 - grain + 2.0 * grain * n);
	ALBEDO = mix(base, wear_color, wear);
	ROUGHNESS = clamp(mix(base_roughness * (0.85 + 0.3 * n), wear_roughness, wear), 0.04, 1.0);
	METALLIC = mix(base_metallic, wear_metallic, wear);
	SPECULAR = mix(0.5, wear_specular, wear);
	if (highlight > 0.001) {
		float d = distance(wpos, focus);
		float near = 1.0 - smoothstep(highlight_range * 0.6, highlight_range, d);
		float rim = pow(1.0 - clamp(dot(normalize(NORMAL), normalize(VIEW)), 0.0, 1.0), 2.0);
		float pulse = 0.75 + 0.25 * sin(TIME * 3.0 - d * 0.5);
		EMISSION = highlight_color * highlight * near * pulse * (COLOR.r * 1.4 + rim * 0.45);
	}
}

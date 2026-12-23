// Powertrain heat haze: one small camera-facing quad that re-samples the
// screen with a wobbling offset. Reading the screen texture forces a
// back-buffer copy, which is the expensive part on an iGPU - VfxDirector hides
// the quad entirely (enable_heat_haze = false, or strength 0) so the copy is
// only paid while a motor is actually cooking.
shader_type spatial;
render_mode unshaded, blend_mix, cull_disabled, depth_draw_never, shadows_disabled;

uniform sampler2D screen_tex : hint_screen_texture, repeat_disable, filter_linear;
uniform float strength : hint_range(0.0, 1.0) = 0.0;
uniform float distortion = 0.006;     // max UV offset at strength 1
uniform float rise_speed = 1.1;

void vertex() {
	// Billboard, keeping the quad's authored size.
	MODELVIEW_MATRIX = VIEW_MATRIX * mat4(INV_VIEW_MATRIX[0], INV_VIEW_MATRIX[1], INV_VIEW_MATRIX[2], MODEL_MATRIX[3]);
	MODELVIEW_NORMAL_MATRIX = mat3(MODELVIEW_MATRIX);
}

void fragment() {
	// Soft elliptical mask, stronger at the bottom (near the heat source).
	vec2 c = UV - vec2(0.5);
	float mask = clamp(1.0 - dot(c, c) * 4.0, 0.0, 1.0);
	mask *= mix(0.35, 1.0, UV.y);
	// Two cheap rising sine ripples instead of a noise texture fetch.
	float t = TIME * rise_speed;
	float y = UV.y * 9.0 + t * 3.0;
	vec2 wobble = vec2(
			sin(y + UV.x * 7.0) + 0.5 * sin(y * 2.3 - t),
			cos(y * 1.7 + UV.x * 5.0));
	vec2 offset = wobble * distortion * strength * mask;
	ALBEDO = texture(screen_tex, SCREEN_UV + offset).rgb;
	ALPHA = mask * step(0.001, strength);
}

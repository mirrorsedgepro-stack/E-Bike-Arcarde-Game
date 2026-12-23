// Cheap screen-space camera lens droplets (full-screen ColorRect on a
// CanvasLayer). One screen-texture fetch, one hashed cell lookup, no textures.
// VfxLensDroplets hides the rect at intensity 0 so nothing is paid when dry.
shader_type canvas_item;
render_mode unshaded;

uniform sampler2D screen_tex : hint_screen_texture, repeat_disable, filter_linear;
uniform float intensity : hint_range(0.0, 1.0) = 0.0;
uniform float cells = 6.0;            // droplet grid rows
uniform float coverage : hint_range(0.0, 1.0) = 0.4;   // share of cells holding a drop at intensity 1
uniform float refraction = 0.045;     // UV offset inside a droplet

vec2 hash22(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.xx + q.yz) * q.zy);
}

void fragment() {
	float aspect = SCREEN_PIXEL_SIZE.y / SCREEN_PIXEL_SIZE.x;
	vec2 grid = SCREEN_UV * vec2(aspect, 1.0) * cells;
	// Stagger alternate rows so the grid does not read as a grid.
	grid.x += 0.5 * mod(floor(grid.y), 2.0);
	vec2 cell = floor(grid);
	vec2 local = fract(grid) - 0.5;
	// Each cell re-rolls its droplet every few seconds, out of phase.
	vec2 seed = hash22(cell);
	float epoch = floor(TIME * 0.35 + seed.x * 7.0);
	vec2 rnd = hash22(cell + epoch * 17.0);
	float present = step(1.0 - intensity * coverage, rnd.x);
	vec2 size_rnd = hash22(cell + epoch * 5.0 + 3.7);
	float radius = mix(0.05, 0.2, size_rnd.x * size_rnd.x);
	// Keep the whole drop inside its cell.
	vec2 center = (vec2(size_rnd.y, rnd.y) - 0.5) * (1.0 - 2.0 * radius);
	vec2 d = local - center;
	// Drops sag slightly: taller than wide.
	d.y *= 0.8;
	float dist = length(d);
	float drop = smoothstep(radius, radius * 0.6, dist) * present;
	// Lens-like refraction (image flips towards the droplet centre).
	vec2 uv = SCREEN_UV - d * drop * refraction * 4.0;
	vec3 col = texture(screen_tex, uv).rgb;
	// Thin bright rim highlight on the upper edge.
	float rim = smoothstep(radius * 0.6, radius, dist) * drop * clamp(-d.y * 8.0, 0.0, 1.0);
	col = col * (1.0 - 0.12 * drop) + rim * 0.12;
	COLOR = vec4(col, drop);
}

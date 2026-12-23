// Built-in chunked height-map terrain (game/world/world_terrain_builtin.gd).
// One material per chunk; every LOD patch of the chunk shares it. Heights are
// fetched in the vertex shader from the chunk's 513 x 513 float texture, the
// splat comes from the 512 x 512 surface-id raster (one textureGather), three
// tiling albedo textures and a macro tint. No triplanar, no normal maps.
shader_type spatial;
render_mode world_vertex_coords, cull_back;

uniform sampler2D height_tex : filter_linear, repeat_disable;
uniform sampler2D surface_tex : filter_nearest, repeat_disable;
uniform vec2 chunk_origin;
uniform sampler2D grass_tex : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D dirt_tex : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D gravel_tex : source_color, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D macro_tex : filter_linear_mipmap, repeat_enable;
uniform vec3 grass_far : source_color = vec3(0.30, 0.36, 0.17);
uniform vec3 dirt_far : source_color = vec3(0.45, 0.33, 0.24);
uniform vec3 gravel_far : source_color = vec3(0.50, 0.48, 0.44);
uniform float detail_tile_m = 5.0;
uniform float fade_start = 90.0;
uniform float fade_end = 420.0;

const float NODES = 513.0;
const float SPACING = 1.953125;

varying vec2 chunk_m;

void vertex() {
	vec2 m = VERTEX.xz - chunk_origin;
	vec2 uv = (m / SPACING + 0.5) / NODES;
	float h = textureLod(height_tex, uv, 0.0).r;
	// One-sided at the tile border, central inside.
	vec2 lo = vec2(0.5 / NODES);
	vec2 hi = vec2(1.0 - 0.5 / NODES);
	vec2 e = vec2(1.0 / NODES, 0.0);
	vec2 ux0 = clamp(uv - e.xy, lo, hi);
	vec2 ux1 = clamp(uv + e.xy, lo, hi);
	vec2 uz0 = clamp(uv - e.yx, lo, hi);
	vec2 uz1 = clamp(uv + e.yx, lo, hi);
	float sx = (textureLod(height_tex, ux1, 0.0).r - textureLod(height_tex, ux0, 0.0).r) / max((ux1.x - ux0.x) * NODES * SPACING, 0.001);
	float sz = (textureLod(height_tex, uz1, 0.0).r - textureLod(height_tex, uz0, 0.0).r) / max((uz1.y - uz0.y) * NODES * SPACING, 0.001);
	NORMAL = normalize(vec3(-sx, 1.0, -sz));
	// COLOR.r = skirt depth / 32 m, COLOR.g = LOD bias / 4 m (keeps coarse LODs under the road meshes).
	VERTEX.y = h - COLOR.r * 32.0 - COLOR.g * 4.0;
	chunk_m = m;
}

float class_weight(vec4 ids, vec4 w, float id) {
	return dot(w, vec4(1.0) - step(vec4(0.5), abs(ids - vec4(id))));
}

void fragment() {
	vec2 st = chunk_m / SPACING - 0.5;
	vec2 f = fract(st);
	vec4 ids = textureGather(surface_tex, (floor(st) + 1.0) / 512.0, 0) * 255.0;
	vec4 w = vec4((1.0 - f.x) * f.y, f.x * f.y, f.x * (1.0 - f.y), (1.0 - f.x) * (1.0 - f.y));
	float w_asphalt = class_weight(ids, w, 0.0) + class_weight(ids, w, 1.0) + class_weight(ids, w, 2.0);
	float w_concrete = class_weight(ids, w, 3.0);
	float w_hardpack = class_weight(ids, w, 4.0);
	float w_gravel = class_weight(ids, w, 5.0);
	float w_mud = class_weight(ids, w, 6.0);
	float w_sand = class_weight(ids, w, 7.0);
	float w_wood = class_weight(ids, w, 9.0);
	float w_water = class_weight(ids, w, 255.0);
	float w_grass = max(0.0, 1.0 - (w_asphalt + w_concrete + w_hardpack + w_gravel + w_mud + w_sand + w_wood + w_water));

	vec2 world = chunk_m + chunk_origin;
	vec2 duv = world / detail_tile_m;
	float dist = length(VERTEX);
	float fade = smoothstep(fade_start, fade_end, dist);
	vec3 grass = mix(texture(grass_tex, duv).rgb, grass_far, fade);
	vec3 dirt = mix(texture(dirt_tex, duv * 0.7).rgb, dirt_far, fade);
	vec3 gravel = mix(texture(gravel_tex, duv * 1.3).rgb, gravel_far, fade);
	float macro = texture(macro_tex, world / 310.0).r * 0.6 + texture(macro_tex, world / 47.0).r * 0.4;

	vec3 col = grass * (0.72 + 0.56 * macro) * w_grass;
	col += dirt * (0.8 + 0.4 * macro) * w_hardpack;
	col += dirt * vec3(0.55, 0.50, 0.45) * w_mud;
	col += gravel * w_gravel;
	col += gravel * vec3(1.35, 1.25, 1.0) * w_sand;
	col += gravel * vec3(0.42, 0.42, 0.44) * w_asphalt;
	col += gravel * vec3(1.15, 1.15, 1.13) * w_concrete;
	col += dirt * vec3(0.9, 0.75, 0.6) * w_wood;
	col += vec3(0.04, 0.10, 0.12) * w_water;
	ALBEDO = col;
	ROUGHNESS = mix(0.95, 0.08, w_water);
	SPECULAR = mix(0.25, 0.6, w_water);
	METALLIC = 0.0;
}

// Dynamic dirt & mud accumulation for the bike and rider (zero particle cost).
//
// Base: standard PBR with a packed ORM texture (R = ambient occlusion,
// G = roughness, B = metallic) and an albedo tint for runtime-tintable
// anodised parts.
// On top: a tri-planar (object-space, so it sticks to the mesh) breakup mask
// thresholded by `mud_amount` / `dust_amount`, weighted by
//   * height in BIKE space (lower frame, forks, boots coat first), and
//   * the surface normal (roost comes from below: undersides and vertical
//     faces catch mud; dust settles on upward faces).
//
// mud_amount / dust_amount / wetness / coat_plane are INSTANCE uniforms:
// VfxDirtAccumulator pushes them with set_instance_shader_parameter(), so one
// material can be shared by every part with no material duplication and the
// meshes still batch.
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_burley, specular_schlick_ggx;

group_uniforms base;
uniform vec4 albedo_tint : source_color = vec4(1.0);
uniform sampler2D albedo_texture : source_color, hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
// AO = R, roughness = G, metallic = B. BC7/BPTC, linear (NOT sRGB).
uniform sampler2D orm_texture : hint_default_white, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D normal_texture : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float normal_scale : hint_range(0.0, 2.0) = 1.0;
uniform float roughness_scale : hint_range(0.0, 2.0) = 1.0;
uniform float metallic_scale : hint_range(0.0, 1.0) = 1.0;
uniform float ao_light_affect : hint_range(0.0, 1.0) = 0.3;
uniform vec2 uv_scale = vec2(1.0);

group_uniforms dirt;
// Seamless breakup mask: R drives mud, G drives dust.
uniform sampler2D dirt_mask : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform float mask_scale = 3.0;                 // tiles per metre (object space)
uniform float triplanar_sharpness = 4.0;
uniform vec3 mud_color : source_color = vec3(0.27, 0.17, 0.11);   // wet NSW clay
uniform vec3 dust_color : source_color = vec3(0.62, 0.45, 0.33);  // dry red-brown dust
uniform float mud_roughness_dry : hint_range(0.0, 1.0) = 0.95;
uniform float mud_roughness_wet : hint_range(0.0, 1.0) = 0.35;
uniform float mud_edge_softness : hint_range(0.01, 0.5) = 0.12;
// Bike-space heights (metres, origin = chassis origin ~ CoM): everything
// below `low` coats first, `high` only when nearly fully caked.
uniform float coat_height_low = -0.6;
uniform float coat_height_high = 0.45;

group_uniforms;
// Per-instance state, written by VfxDirtAccumulator.
instance uniform float mud_amount : hint_range(0.0, 1.0) = 0.0;
instance uniform float dust_amount : hint_range(0.0, 1.0) = 0.0;
instance uniform float wetness : hint_range(0.0, 1.0) = 0.0;
// Object-space plane giving bike-space height: h = dot(xyz, vertex) + w.
instance uniform vec4 coat_plane = vec4(0.0, 1.0, 0.0, 0.0);

varying vec3 v_obj_pos;
varying vec3 v_obj_normal;

void vertex() {
	v_obj_pos = VERTEX;
	v_obj_normal = NORMAL;
	UV = UV * uv_scale;
}

void fragment() {
	vec4 base = texture(albedo_texture, UV) * albedo_tint;
	vec3 orm = texture(orm_texture, UV).rgb;
	vec3 albedo = base.rgb;
	float ao = orm.r;
	float roughness = clamp(orm.g * roughness_scale, 0.0, 1.0);
	float metallic = clamp(orm.b * metallic_scale, 0.0, 1.0);

	// --- tri-planar breakup (3 fetches, object space) ---
	vec3 n_obj = normalize(v_obj_normal);
	vec3 w = pow(abs(n_obj), vec3(triplanar_sharpness));
	w /= (w.x + w.y + w.z);
	vec3 p = v_obj_pos * mask_scale;
	vec2 breakup = texture(dirt_mask, p.zy).rg * w.x
			+ texture(dirt_mask, p.xz).rg * w.y
			+ texture(dirt_mask, p.xy).rg * w.z;

	// --- where does it stick? ---
	float height = dot(coat_plane.xyz, v_obj_pos) + coat_plane.w;
	float low = 1.0 - smoothstep(coat_height_low, coat_height_high, height);   // 1 at the bottom
	float up_facing = dot(normalize(coat_plane.xyz), n_obj);                    // -1 under, +1 top
	float mud_normal_w = mix(1.0, 0.55, smoothstep(0.2, 0.9, up_facing));
	float dust_normal_w = mix(0.6, 1.0, up_facing * 0.5 + 0.5);

	// Coverage climbs the bike as the amount grows: at amount 0.3 only the
	// lowest parts pass the threshold, at 1.0 nearly everything does.
	float mud_cover = mud_amount * (0.35 + 1.4 * low) * mud_normal_w;
	float mud = smoothstep(breakup.r - mud_edge_softness, breakup.r + mud_edge_softness, mud_cover * 1.15)
			* step(0.001, mud_amount);
	float dust_cover = dust_amount * (0.5 + 0.9 * low) * dust_normal_w;
	float dust = clamp(dust_cover * (0.55 + 0.9 * breakup.g), 0.0, 1.0) * (1.0 - mud);
	// Water kills loose dust and darkens / glosses what is underneath.
	dust *= 1.0 - 0.8 * wetness;

	// --- compose ---
	albedo = mix(albedo, dust_color, dust * 0.75);
	roughness = mix(roughness, 0.95, dust * 0.8);
	metallic *= 1.0 - dust * 0.7;

	vec3 wet_mud = mud_color * 0.6;
	albedo = mix(albedo, mix(mud_color, wet_mud, wetness), mud);
	roughness = mix(roughness, mix(mud_roughness_dry, mud_roughness_wet, wetness), mud);
	metallic *= 1.0 - mud;
	ao = mix(ao, ao * 0.85, mud);

	// Wet clean surfaces: slightly darker and glossier.
	float wet_clean = wetness * (1.0 - mud);
	albedo *= 1.0 - 0.18 * wet_clean * (1.0 - metallic);
	roughness = mix(roughness, roughness * 0.55, wet_clean);

	ALBEDO = albedo;
	ROUGHNESS = roughness;
	METALLIC = metallic;
	AO = ao;
	AO_LIGHT_AFFECT = ao_light_affect;
	NORMAL_MAP = texture(normal_texture, UV).rgb;
	// Caked mud hides the fine normal detail of the part underneath.
	NORMAL_MAP_DEPTH = normal_scale * (1.0 - 0.7 * mud);
}

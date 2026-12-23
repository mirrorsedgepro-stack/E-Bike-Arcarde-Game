// Procedural trees of the world dressing (game/world/chunk_dressing_meshes.gd), drawn as MultiMesh instances.
// Vertex colour rgb = albedo (sRGB) x the instance tint, a = sway weight (0 on bark). An instance further than
// lod_distance from the MAIN camera collapses to a point: the impostor card takes over at exactly that distance
// (chunk_dressing_impostor.gdshader), per instance and also in the shadow passes.
shader_type spatial;
// shadows_disabled: the crowns cast shadows but take none (their smooth fake normals make shadow acne; the
// vertex colours already darken the underside).
render_mode cull_back, diffuse_burley, specular_schlick_ggx, shadows_disabled;

uniform float lod_distance = 90.0;
uniform float sway = 0.05;
uniform float roughness = 0.9;

void vertex() {
	vec3 origin = MODEL_MATRIX[3].xyz;
	vec3 cam = MAIN_CAM_INV_VIEW_MATRIX[3].xyz;
	if (distance(origin, cam) > lod_distance) {
		VERTEX = vec3(0.0);
	} else {
		float phase = origin.x * 0.37 + origin.z * 0.23;
		float w = COLOR.a * sway * VERTEX.y;
		VERTEX.x += sin(TIME * 1.1 + phase + VERTEX.y * 0.35) * w;
		VERTEX.z += cos(TIME * 0.83 + phase * 1.3 + VERTEX.x * 0.3) * w * 0.7;
	}
	COLOR.rgb = pow(COLOR.rgb, vec3(2.2));
}

void fragment() {
	ALBEDO = COLOR.rgb;
	ROUGHNESS = roughness;
	SPECULAR = 0.2;
	METALLIC = 0.0;
}

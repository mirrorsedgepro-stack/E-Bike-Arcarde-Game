// Road signs of the world dressing: a pole (vertex colour) and a plate whose face comes from a small atlas
// (4 x 2 faces drawn by chunk_dressing_meshes.gd). Instance colour r = face index / 8. UV2.x: 0 = pole and
// plate back (vertex colour only), 1 = plate front.
shader_type spatial;
render_mode cull_disabled, diffuse_burley;

uniform sampler2D face_tex : source_color, filter_linear_mipmap_anisotropic, repeat_disable;

varying float face;
varying float front;

void vertex() {
	face = floor(COLOR.r * 8.0 + 0.5);
	front = UV2.x;
	COLOR.rgb = vec3(1.0);
}

void fragment() {
	vec2 cell = vec2(mod(face, 4.0), floor(face / 4.0));
	vec4 tex = texture(face_tex, (cell + UV) / vec2(4.0, 2.0));
	if (front > 0.5) {
		if (tex.a < 0.5) {
			discard;
		}
		ALBEDO = FRONT_FACING ? tex.rgb : vec3(0.42, 0.43, 0.44);
		ROUGHNESS = 0.55;
	} else {
		ALBEDO = vec3(0.42, 0.43, 0.44);
		ROUGHNESS = 0.6;
	}
	METALLIC = 0.0;
	SPECULAR = 0.4;
}

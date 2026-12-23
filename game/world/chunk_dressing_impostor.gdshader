// Impostor cards of the dressing trees: one card per tree that turns to the camera about the vertical axis,
// textured from an atlas that chunk_dressing_meshes.gd rasterises from the very tree meshes (albedo + normal,
// four views around each species: the card shows the view nearest to the direction it is seen from, and is lit
// with that view's normals turned into world space). Instance colour rgb = tint, a = species / 2.
// An instance nearer than lod_distance to the main camera collapses (the mesh is drawn instead); in the last
// stretch before far_distance it shrinks to nothing.
shader_type spatial;
render_mode cull_disabled, diffuse_burley, specular_disabled, shadows_disabled, world_vertex_coords;

uniform sampler2D albedo_tex : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D normal_tex : filter_linear_mipmap, repeat_disable;
uniform vec2 species_size[3];
uniform float lod_distance = 90.0;
uniform float far_distance = 650.0;
uniform float roughness = 0.9;

varying vec3 axis_x;
varying vec3 axis_y;
varying vec3 axis_z;

void vertex() {
	float species = floor(COLOR.a * 2.0 + 0.5);
	vec2 size = species_size[int(species)];
	mat3 basis = mat3(MODEL_MATRIX);
	vec3 origin = MODEL_MATRIX[3].xyz;
	float scale_x = length(basis[0]);
	float scale_y = length(basis[1]);
	vec3 local_x = basis[0] / scale_x;
	vec3 local_z = normalize(basis[2]);
	vec3 to_cam = MAIN_CAM_INV_VIEW_MATRIX[3].xyz - origin;
	float d = length(to_cam);
	float grow = 1.0 - smoothstep(far_distance * 0.86, far_distance, d);
	if (d <= lod_distance) {
		grow = 0.0;
	}
	vec3 flat_dir = normalize(vec3(to_cam.x, 0.0, to_cam.z) + vec3(0.0, 0.0, 1.0e-5));
	vec3 right = vec3(flat_dir.z, 0.0, -flat_dir.x);
	// The baked view nearest to where the camera stands, in the tree's own frame.
	float view = mod(floor(atan(dot(flat_dir, local_x), dot(flat_dir, local_z)) / (PI * 0.5) + 0.5), 4.0);
	VERTEX = origin + right * (UV2.x * size.x * scale_x * grow) + vec3(0.0, UV2.y * size.y * scale_y * grow, 0.0);
	NORMAL = flat_dir;
	UV = (vec2(view, species) + UV) / vec2(4.0, 3.0);
	float a = view * PI * 0.5;
	mat3 to_view = mat3(VIEW_MATRIX);
	axis_x = to_view * (local_x * cos(a) - local_z * sin(a));
	axis_y = to_view * vec3(0.0, 1.0, 0.0);
	axis_z = to_view * (local_z * cos(a) + local_x * sin(a));
	COLOR.rgb = pow(COLOR.rgb, vec3(2.2));
}

void fragment() {
	vec4 tex = texture(albedo_tex, UV);
	// Mip levels average the alpha away: lift it with the level so thin crowns keep their cover.
	float lod = textureQueryLod(albedo_tex, UV).x;
	if (tex.a * (1.0 + 0.45 * lod) < 0.5) {
		discard;
	}
	vec3 n = texture(normal_tex, UV).rgb * 2.0 - 1.0;
	NORMAL = normalize(axis_x * n.x + axis_y * n.y + axis_z * n.z);
	ALBEDO = tex.rgb * COLOR.rgb;
	ROUGHNESS = roughness;
	METALLIC = 0.0;
}

// Velocity-stretched HDR spark streak for GPUParticles3D.
// Requires ParticleProcessMaterial.particle_flag_align_y = true: the particle's
// Y axis is its velocity direction and its length is the particle scale. The
// quad is rebuilt in world space as a camera-facing ribbon along that axis, so
// no trail buffers are needed (cheaper than particle trails on an iGPU).
shader_type spatial;
render_mode unshaded, blend_add, cull_disabled, depth_draw_never, shadows_disabled, world_vertex_coords;

uniform float streak_length = 0.35;   // metres at particle scale 1
uniform float streak_width = 0.012;   // metres
uniform float hdr_energy = 7.0;       // > 1 feeds Glow/Bloom

void vertex() {
	vec3 center = MODEL_MATRIX[3].xyz;
	vec3 axis = MODEL_MATRIX[1].xyz;                  // velocity direction * scale
	vec3 to_cam = CAMERA_POSITION_WORLD - center;
	vec3 side = cross(axis, to_cam);
	float side_len = length(side);
	side = side_len > 0.00001 ? side / side_len : vec3(1.0, 0.0, 0.0);
	// QuadMesh UVs: x across the streak, y from head (0) to tail (1).
	VERTEX = center + axis * ((0.5 - UV.y) * streak_length) + side * ((UV.x - 0.5) * streak_width);
}

void fragment() {
	float across = 1.0 - abs(UV.x - 0.5) * 2.0;
	float along = 1.0 - UV.y;                         // bright head, fading tail
	ALBEDO = COLOR.rgb * hdr_energy;
	ALPHA = COLOR.a * across * along;
}

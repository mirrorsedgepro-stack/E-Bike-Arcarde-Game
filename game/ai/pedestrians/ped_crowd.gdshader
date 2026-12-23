// Crowd figure for PedCrowdRenderer: the box pedestrian of PedFigureMesh,
// animated entirely in the vertex stage. No skeleton, no textures.
//
// Per-instance inputs (MultiMesh):
//   COLOR.rgb          shirt colour
//   COLOR.a            appearance seed 0..1 (skin tone, trousers, hair, time offsets)
//   INSTANCE_CUSTOM.x  walk phase offset, radians: phase = x + rate * u_time
//   INSTANCE_CUSTOM.y  walk rate, rad/s (speed / stride * TAU; ~6 walking, ~15 running),
//                      + 100 when the figure was moving before the last change
//   INSTANCE_CUSTOM.z  pose: floor = target pose, fract * 32 = previous pose
//   INSTANCE_CUSTOM.w  u_time of the last pose / start / stop change (blend over blend_s)
// The CPU only rewrites these when the pose or the speed changes, not per frame.
// Per-vertex: UV.x = body part, UV2.x = material class (see PedFigureMesh).
shader_type spatial;
render_mode cull_back, diffuse_lambert, specular_disabled;

uniform float u_time = 0.0;
uniform float blend_s = 0.25;
uniform float roughness = 0.9;

const vec3 SHOULDER = vec3(0.2, 1.43, 0.0);
const float ELBOW_Y = 1.14;
const vec3 HIP = vec3(0.09, 0.92, 0.0);
const float KNEE_Y = 0.5;
const float NECK_Y = 1.5;

const int P_NONE = 0;      // locomotion only
const int P_PHONE = 1;     // one hand at the ear
const int P_CHEER = 2;     // arms up, bouncing
const int P_FILM = 3;      // phone held up in front
const int P_DODGE_L = 4;
const int P_DODGE_R = 5;
const int P_STUMBLE = 6;
const int P_ANGRY = 7;     // fist shake
const int P_KNOCKED = 8;   // lying on the back
const int P_GETUP = 9;
const int P_SIT = 10;
const int P_LIE = 11;
const int P_POINT = 12;
const int P_WAIT = 13;     // weight shift at the kerb
const int P_CLAP = 14;     // calm spectator
const int P_JUMP = 15;     // cheering hard

varying vec3 v_albedo;

struct Pose {
	vec4 arm;      // l swing, r swing, l raise (outwards), r raise
	vec2 elbow;    // l, r flex
	vec4 leg;      // l swing, r swing, l knee, r knee
	vec4 body;     // lean forward, lean right, y offset, lie (0..1)
	float head;    // nod
};

float hash11(float p) {
	return fract(sin(p * 127.1 + 11.7) * 43758.5453);
}

Pose pose_of(int id, float t, float seed) {
	Pose p;
	p.arm = vec4(0.0, 0.0, 0.04, 0.04);
	p.elbow = vec2(0.12);
	p.leg = vec4(0.0);
	p.body = vec4(0.0);
	p.head = 0.0;
	float ts = t + seed * 17.0;
	if (id == P_NONE) {
		p.body.y = sin(ts * 0.7) * 0.015;          // idle sway
	} else if (id == P_PHONE) {
		p.arm.y = 0.55; p.arm.w = 0.25; p.elbow.y = 2.25;
		p.head = 0.12; p.body.y = sin(ts * 0.5) * 0.02;
	} else if (id == P_CHEER || id == P_JUMP) {
		float f = (id == P_JUMP) ? 7.0 : 4.5;
		float b = sin(ts * f);
		p.arm.x = 2.75 + 0.2 * b; p.arm.y = 2.75 - 0.2 * b;
		p.arm.z = 0.3 + 0.1 * b; p.arm.w = 0.3 - 0.1 * b;
		p.elbow = vec2(0.25 + 0.2 * b);
		p.body.z = (id == P_JUMP) ? max(b, 0.0) * 0.16 : abs(b) * 0.03;
		p.leg.zw = vec2((id == P_JUMP) ? max(-b, 0.0) * 0.5 : 0.0);
		p.head = -0.15;
	} else if (id == P_FILM) {
		p.arm.x = 1.25; p.arm.y = 1.25; p.arm.z = -0.12; p.arm.w = -0.12;
		p.elbow = vec2(0.9);
		p.head = -0.05;
	} else if (id == P_DODGE_L || id == P_DODGE_R) {
		float s = (id == P_DODGE_R) ? 1.0 : -1.0;
		p.body.y = 0.42 * s; p.body.x = 0.12; p.body.z = -0.06;
		p.arm.z = 0.5 + 0.4 * max(-s, 0.0); p.arm.w = 0.5 + 0.4 * max(s, 0.0);
		p.arm.x = 0.3; p.arm.y = 0.3;
		p.leg.x = 0.25 * s; p.leg.y = -0.2 * s; p.leg.zw = vec2(0.35);
	} else if (id == P_STUMBLE) {
		float w = sin(ts * 9.0);
		p.body.x = 0.3 + 0.08 * w; p.body.y = 0.1 * w; p.body.z = -0.07;
		p.arm.z = 0.8 + 0.2 * w; p.arm.w = 0.8 - 0.2 * w; p.arm.x = 0.35; p.arm.y = 0.35;
		p.leg.zw = vec2(0.45, 0.3); p.leg.x = 0.3; p.leg.y = -0.25;
	} else if (id == P_ANGRY) {
		float w = sin(ts * 11.0);
		p.arm.y = 2.2 + 0.25 * w; p.elbow.y = 1.0 + 0.3 * w; p.arm.w = 0.25;
		p.body.x = 0.1; p.head = -0.1;
		p.arm.z = 0.15;
	} else if (id == P_KNOCKED) {
		p.body.w = 1.0;
		p.arm.z = 0.9; p.arm.w = 0.7; p.arm.x = 0.3;
		p.leg.x = 0.15; p.leg.y = -0.1; p.leg.z = 0.35; p.leg.w = 0.1;
	} else if (id == P_GETUP) {
		p.body.x = 0.75; p.body.z = -0.42;
		p.leg.x = 1.25; p.leg.z = 2.0; p.leg.y = -0.2; p.leg.w = 1.5;
		p.arm.x = 0.9; p.arm.y = 0.9; p.elbow = vec2(0.3);
	} else if (id == P_SIT) {
		p.body.z = -0.8; p.body.x = -0.12;
		p.leg.x = 1.35; p.leg.y = 1.45; p.leg.z = 0.45; p.leg.w = 0.3;
		p.arm.x = -0.45; p.arm.y = 0.9; p.arm.z = 0.35; p.arm.w = 0.1; p.elbow = vec2(0.2, 1.1);
		p.head = sin(ts * 0.3) * 0.08;
	} else if (id == P_LIE) {
		p.body.w = 1.0;
		p.arm.z = 0.25; p.arm.w = 0.25; p.arm.x = 2.6; p.elbow.x = 2.0;
		p.leg.y = 0.5; p.leg.w = 1.0;
	} else if (id == P_POINT) {
		p.arm.y = 1.45; p.elbow.y = 0.05; p.arm.w = 0.1;
		p.head = -0.06;
	} else if (id == P_WAIT) {
		float w = sin(ts * 1.3);
		p.body.y = 0.05 * w; p.leg.z = max(w, 0.0) * 0.25; p.leg.w = max(-w, 0.0) * 0.25;
		p.arm.x = 0.1; p.arm.y = 0.1; p.elbow = vec2(0.5);
	} else if (id == P_CLAP) {
		float c = step(0.6, sin(ts * 0.8 + seed * 40.0)) * sin(ts * 12.0);   // claps now and then
		p.arm.x = 0.9; p.arm.y = 0.9; p.elbow = vec2(1.35);
		p.arm.z = -0.32 + 0.1 * c; p.arm.w = -0.32 + 0.1 * c;
		p.body.y = sin(ts * 0.6) * 0.02;
	}
	return p;
}

Pose mix_pose(Pose a, Pose b, float k) {
	Pose p;
	p.arm = mix(a.arm, b.arm, k);
	p.elbow = mix(a.elbow, b.elbow, k);
	p.leg = mix(a.leg, b.leg, k);
	p.body = mix(a.body, b.body, k);
	p.head = mix(a.head, b.head, k);
	return p;
}

// Rotation about +X through `pivot` (positive swings a hanging limb forward, -Z).
void rot_x(inout vec3 v, inout vec3 n, vec3 pivot, float a) {
	float c = cos(a);
	float s = sin(a);
	vec3 d = v - pivot;
	v = pivot + vec3(d.x, d.y * c - d.z * s, d.y * s + d.z * c);
	n = vec3(n.x, n.y * c - n.z * s, n.y * s + n.z * c);
}

// Rotation about +Z through `pivot` (positive raises a hanging limb towards +X).
void rot_z(inout vec3 v, inout vec3 n, vec3 pivot, float a) {
	float c = cos(a);
	float s = sin(a);
	vec3 d = v - pivot;
	v = pivot + vec3(d.x * c - d.y * s, d.x * s + d.y * c, d.z);
	n = vec3(n.x * c - n.y * s, n.x * s + n.y * c, n.z);
}

void vertex() {
	int part = int(UV.x * 16.0);
	int cls = int(UV2.x * 8.0);
	float seed = COLOR.a;
	bool was_moving = INSTANCE_CUSTOM.y >= 50.0;
	float rate = INSTANCE_CUSTOM.y - (was_moving ? 100.0 : 0.0);
	float phase = INSTANCE_CUSTOM.x + rate * u_time;
	int pose_to = int(floor(INSTANCE_CUSTOM.z + 0.001));
	int pose_from = int(floor(fract(INSTANCE_CUSTOM.z + 0.001) * 32.0 + 0.5));
	float k = smoothstep(0.0, 1.0, clamp((u_time - INSTANCE_CUSTOM.w) / blend_s, 0.0, 1.0));
	Pose p = mix_pose(pose_of(pose_from, u_time, seed), pose_of(pose_to, u_time, seed), k);

	// --- locomotion on top of the pose --------------------------------------
	float walk_to = clamp(rate / 5.0, 0.0, 1.0);
	float walk = mix(was_moving ? max(walk_to, 0.8) : 0.0, walk_to, k);
	float run = clamp((rate - 9.5) / 5.0, 0.0, 1.0) * walk;
	float sw = sin(phase);
	float amp = walk * (0.48 + 0.35 * run);
	p.leg.x += sw * amp;
	p.leg.y -= sw * amp;
	// the knee folds while its leg swings forward
	p.leg.z += max(cos(phase), 0.0) * walk * (0.7 + 0.6 * run) + walk * 0.05;
	p.leg.w += max(-cos(phase), 0.0) * walk * (0.7 + 0.6 * run) + walk * 0.05;
	float arm_amp = walk * (0.4 + 0.5 * run) * (1.0 - clamp(abs(p.arm.x) + abs(p.arm.y), 0.0, 1.0));
	p.arm.x -= sw * arm_amp;
	p.arm.y += sw * arm_amp;
	p.elbow += vec2(run * 1.2 * walk);
	p.body.x += 0.04 * walk + 0.16 * run;
	p.body.z += abs(cos(phase)) * 0.025 * walk;

	vec3 v = VERTEX;
	vec3 n = NORMAL;
	bool left = (part == 2 || part == 3 || part == 6 || part == 7);
	float side = left ? -1.0 : 1.0;
	// --- limbs --------------------------------------------------------------
	if (part >= 2 && part <= 5) {
		vec3 sh = vec3(SHOULDER.x * side, SHOULDER.y, 0.0);
		float swing = left ? p.arm.x : p.arm.y;
		float raise = (left ? p.arm.z : p.arm.w) * side;
		if (part == 3 || part == 5) {
			rot_x(v, n, vec3(sh.x, ELBOW_Y, 0.0), left ? p.elbow.x : p.elbow.y);
		}
		rot_z(v, n, sh, raise);
		rot_x(v, n, sh, swing);
	} else if (part >= 6) {
		vec3 hp = vec3(HIP.x * side, HIP.y, 0.0);
		if (part == 7 || part == 9) {
			rot_x(v, n, vec3(hp.x, KNEE_Y, 0.0), -(left ? p.leg.z : p.leg.w));
		}
		rot_x(v, n, hp, left ? p.leg.x : p.leg.y);
	} else if (part == 1) {
		rot_x(v, n, vec3(0.0, NECK_Y, 0.0), p.head);
	}
	// --- upper body lean (torso, head, arms) about the hips -----------------
	if (part <= 5) {
		rot_x(v, n, vec3(0.0, HIP.y, 0.0), -p.body.x);
		rot_z(v, n, vec3(0.0, HIP.y, 0.0), -p.body.y);
	}
	v.y += p.body.z;
	// --- lying down: tip the whole figure onto its back ----------------------
	if (p.body.w > 0.001) {
		rot_x(v, n, vec3(0.0, 0.0, 0.0), 1.5708 * p.body.w);
		v.y += 0.11 * p.body.w;
		v.z -= 0.85 * p.body.w;
	}
	VERTEX = v;
	NORMAL = n;

	// --- colours ---------------------------------------------------------------
	const vec3 skin[6] = vec3[6](vec3(0.96, 0.80, 0.69), vec3(0.89, 0.69, 0.55), vec3(0.78, 0.57, 0.42),
			vec3(0.62, 0.43, 0.30), vec3(0.45, 0.30, 0.20), vec3(0.30, 0.20, 0.14));
	const vec3 pants[6] = vec3[6](vec3(0.12, 0.14, 0.22), vec3(0.22, 0.26, 0.38), vec3(0.10, 0.10, 0.10),
			vec3(0.45, 0.40, 0.32), vec3(0.30, 0.30, 0.32), vec3(0.55, 0.52, 0.45));
	const vec3 hair[5] = vec3[5](vec3(0.08, 0.06, 0.05), vec3(0.25, 0.15, 0.08), vec3(0.50, 0.35, 0.15),
			vec3(0.75, 0.72, 0.68), vec3(0.15, 0.12, 0.10));
	vec3 col = COLOR.rgb;
	if (cls == 0) {
		col = skin[int(hash11(seed * 3.1) * 5.99)];
	} else if (cls == 2) {
		col = pants[int(hash11(seed * 7.7 + 0.3) * 5.99)];
	} else if (cls == 3) {
		col = mix(vec3(0.08), vec3(0.85, 0.85, 0.82), step(0.6, hash11(seed * 5.3 + 0.9)));
	} else if (cls == 4) {
		col = hair[int(hash11(seed * 9.4 + 0.6) * 4.99)];
	}
	v_albedo = col;
}

void fragment() {
	ALBEDO = v_albedo;
	ROUGHNESS = roughness;
}

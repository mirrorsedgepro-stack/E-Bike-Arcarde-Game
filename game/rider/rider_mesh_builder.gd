class_name RiderMeshBuilder
extends RefCounted
## Builds the procedural rider as ONE smooth-skinned ArrayMesh (one surface,
## one draw call): lofted tubes of elliptical rings along the bones of
## RiderRig's skeleton. Elbows, knees, waist and neck are skinned to two bones
## (linear blend), shoulders, hips, wrists and ankles are a ball around the
## joint that belongs to the limb, so no pose opens a gap.
##
## Riding gear: full-face helmet with visor and peak, jersey, pants with knee
## guards, gloves (with a separate fingers bone), tall boots. Vertex colour =
## albedo (linear), vertex alpha = roughness; see `make_material()`.
##
## Everything is authored in the rest pose (RiderRig.REST_POS, metres for a
## 1.78 m rider, facing -Z) and multiplied by `scale`.
## LOD 0 is ~4.5 k triangles, LOD 1 (distance) ~1.1 k.

## Colour presets: jersey, accent (panels / guards), pants, gloves, boots,
## helmet, visor. No logos.
const KITS: Array[Dictionary] = [
	{"name": "Cobalt", "jersey": Color(0.10, 0.24, 0.62), "accent": Color(0.92, 0.93, 0.95), "pants": Color(0.09, 0.09, 0.11),
		"gloves": Color(0.07, 0.07, 0.08), "boots": Color(0.06, 0.06, 0.07), "helmet": Color(0.90, 0.90, 0.92), "visor": Color(0.02, 0.025, 0.035)},
	{"name": "Ember", "jersey": Color(0.78, 0.16, 0.10), "accent": Color(0.10, 0.10, 0.11), "pants": Color(0.12, 0.12, 0.13),
		"gloves": Color(0.75, 0.15, 0.10), "boots": Color(0.05, 0.05, 0.06), "helmet": Color(0.10, 0.10, 0.11), "visor": Color(0.25, 0.12, 0.03)},
	{"name": "Lime", "jersey": Color(0.55, 0.80, 0.12), "accent": Color(0.08, 0.09, 0.10), "pants": Color(0.20, 0.21, 0.23),
		"gloves": Color(0.10, 0.10, 0.11), "boots": Color(0.85, 0.85, 0.82), "helmet": Color(0.50, 0.76, 0.12), "visor": Color(0.02, 0.03, 0.03)},
	{"name": "Sand", "jersey": Color(0.72, 0.62, 0.44), "accent": Color(0.25, 0.17, 0.10), "pants": Color(0.30, 0.24, 0.17),
		"gloves": Color(0.22, 0.15, 0.09), "boots": Color(0.20, 0.13, 0.08), "helmet": Color(0.80, 0.74, 0.60), "visor": Color(0.05, 0.04, 0.03)},
	{"name": "Violet", "jersey": Color(0.42, 0.20, 0.62), "accent": Color(0.95, 0.75, 0.15), "pants": Color(0.10, 0.09, 0.13),
		"gloves": Color(0.95, 0.75, 0.15), "boots": Color(0.08, 0.07, 0.10), "helmet": Color(0.38, 0.18, 0.58), "visor": Color(0.03, 0.02, 0.05)},
	{"name": "Slate", "jersey": Color(0.36, 0.40, 0.44), "accent": Color(0.95, 0.45, 0.10), "pants": Color(0.16, 0.17, 0.19),
		"gloves": Color(0.12, 0.12, 0.13), "boots": Color(0.10, 0.10, 0.11), "helmet": Color(0.95, 0.45, 0.10), "visor": Color(0.02, 0.02, 0.03)},
]

const SHADER_CODE := "shader_type spatial;
// Rider kit: vertex colour = albedo (linear), vertex alpha = roughness.
// Dirt: VfxDirtAccumulator pushes the instance parameters (0 = clean). Height
// is taken in the bike's frame (coat_plane), so boots and shins coat first;
// the breakup is a per-vertex hash, which stays put while the limbs move.
uniform vec3 mud_color : source_color = vec3(0.27, 0.17, 0.11);
uniform vec3 dust_color : source_color = vec3(0.62, 0.45, 0.33);
instance uniform float mud_amount : hint_range(0.0, 1.0) = 0.0;
instance uniform float dust_amount : hint_range(0.0, 1.0) = 0.0;
instance uniform float wetness : hint_range(0.0, 1.0) = 0.0;
instance uniform vec4 coat_plane = vec4(0.0, 1.0, 0.0, 0.0);
varying vec2 coat;      // x = 1 low .. 0 high, y = breakup 0..1

void vertex() {
	float h = dot(coat_plane.xyz, VERTEX) + coat_plane.w;
	coat = vec2(1.0 - smoothstep(-0.6, 0.45, h), fract(sin(float(VERTEX_ID) * 12.9898) * 43758.5453));
}

void fragment() {
	vec3 col = COLOR.rgb;
	float rough = COLOR.a;
	if (mud_amount + dust_amount + wetness > 0.001) {
		float mud = smoothstep(coat.y - 0.15, coat.y + 0.15, mud_amount * (0.25 + 1.3 * coat.x) * 1.1) * step(0.001, mud_amount);
		float dust = clamp(dust_amount * (0.4 + 0.9 * coat.x) * (0.55 + 0.9 * coat.y), 0.0, 1.0) * (1.0 - mud) * (1.0 - 0.8 * wetness);
		col = mix(col, dust_color, dust * 0.7);
		rough = mix(rough, 0.95, dust * 0.8);
		col = mix(col, mix(mud_color, mud_color * 0.6, wetness), mud);
		rough = mix(rough, mix(0.95, 0.4, wetness), mud);
		float wet_clean = wetness * (1.0 - mud);
		col *= 1.0 - 0.15 * wet_clean;
		rough = mix(rough, rough * 0.6, wet_clean);
	}
	ALBEDO = col;
	ROUGHNESS = rough;
	METALLIC = 0.0;
	SPECULAR = 0.45;
}
"

static var _material: ShaderMaterial
static var _cache: Dictionary = {}

var _verts := PackedVector3Array()
var _normals := PackedVector3Array()
var _colors := PackedColorArray()
var _bones := PackedInt32Array()
var _weights := PackedFloat32Array()
var _indices := PackedInt32Array()
var _scale := 1.0
var _lod := 0

# Rings of the loft being assembled.
var _rc: Array[Vector3] = []
var _rbasis: Array[Basis] = []
var _rr := PackedFloat32Array()      # rx, rf, rb, exponent per ring
var _rbone := PackedInt32Array()     # bone a, bone b per ring
var _rw := PackedFloat32Array()      # weight of bone b
var _rcol := PackedColorArray()
var _rkey := PackedByteArray()       # 1 = keep at LOD 1


## The shared material for every rider mesh (one shader, no textures).
static func make_material() -> ShaderMaterial:
	if _material == null:
		var shader := Shader.new()
		shader.code = SHADER_CODE
		_material = ShaderMaterial.new()
		_material.shader = shader
	return _material


static func kit(index: int) -> Dictionary:
	return KITS[posmod(index, KITS.size())]


## Kit from four colours (the rig's export colours).
static func custom_kit(jersey: Color, pants: Color, boots: Color, helmet: Color) -> Dictionary:
	return {"name": "Custom", "jersey": jersey, "accent": jersey.lightened(0.55), "pants": pants,
		"gloves": boots.lightened(0.06), "boots": boots, "helmet": helmet, "visor": Color(0.02, 0.025, 0.035)}


## Cached build: riders with the same size, kit and LOD share one mesh.
static func get_mesh(scale: float, colours: Dictionary, lod: int) -> ArrayMesh:
	var key := "%.3f|%d|%s|%s|%s|%s|%s|%s|%s" % [scale, lod, colours.jersey.to_html(false), colours.accent.to_html(false),
			colours.pants.to_html(false), colours.gloves.to_html(false), colours.boots.to_html(false),
			colours.helmet.to_html(false), colours.visor.to_html(false)]
	var mesh: ArrayMesh = _cache.get(key)
	if mesh == null:
		mesh = RiderMeshBuilder.new().build_kit(scale, colours, lod)
		_cache[key] = mesh
	return mesh


## Old entry point (four colours, LOD 0).
func build(scale: float, jersey: Color, pants: Color, boots: Color, helmet: Color) -> ArrayMesh:
	return build_kit(scale, custom_kit(jersey, pants, boots, helmet), 0)


func build_kit(scale: float, colours: Dictionary, lod := 0) -> ArrayMesh:
	_scale = scale
	_lod = lod
	_verts.clear(); _normals.clear(); _colors.clear(); _bones.clear(); _weights.clear(); _indices.clear()
	var b := RiderRig.B
	var r := RiderRig.REST_POS
	var jersey := _col(colours.jersey, 0.88)
	var pants := _col(colours.pants, 0.90)
	var gloves := _col(colours.gloves, 0.72)
	var boots := _col(colours.boots, 0.55)
	var sole := _col(Color(0.025, 0.025, 0.03), 0.95)
	var helmet := _col(colours.helmet, 0.22)
	var visor := _col(colours.visor, 0.06)
	var dark := _col(Color(0.03, 0.03, 0.035), 0.9)
	var guard := _col(Color(colours.accent).lerp(Color(0.05, 0.05, 0.06), 0.45), 0.5)
	var panel := _col(Color(colours.jersey).lerp(Color(colours.accent), 0.45), 0.88)

	var seg_torso := 16 if lod == 0 else 8
	var seg_head := 20 if lod == 0 else 12
	var seg_arm := 10 if lod == 0 else 6
	var seg_leg := 12 if lod == 0 else 6
	var seg_hand := 8 if lod == 0 else 4

	# ---- torso + neck: one tube, pelvis -> spine -> chest -> neck -----------
	# y, rx, r front, r back, bone a, bone b, weight b, colour, exponent, key
	_begin()
	_ring(Vector3(0, 0.868, 0.005), 0.050, 0.045, 0.055, b.PELVIS, b.PELVIS, 0.0, pants, 2.0, true)
	_ring(Vector3(0, 0.893, 0.005), 0.140, 0.090, 0.108, b.PELVIS, b.PELVIS, 0.0, pants, 2.3)
	_ring(Vector3(0, 0.940, 0.005), 0.168, 0.106, 0.128, b.PELVIS, b.PELVIS, 0.0, pants, 2.4, true)
	_ring(Vector3(0, 0.990, 0.004), 0.164, 0.106, 0.118, b.PELVIS, b.PELVIS, 0.0, pants, 2.4)
	_ring(Vector3(0, 1.040, 0.002), 0.151, 0.102, 0.104, b.PELVIS, b.SPINE, 0.25, pants, 2.4, true)
	_ring(Vector3(0, 1.040, 0.002), 0.151, 0.102, 0.104, b.PELVIS, b.SPINE, 0.25, jersey, 2.4, true)
	_ring(Vector3(0, 1.090, 0.000), 0.142, 0.099, 0.097, b.PELVIS, b.SPINE, 0.55, jersey, 2.4, true)
	_ring(Vector3(0, 1.150, 0.000), 0.144, 0.102, 0.100, b.PELVIS, b.SPINE, 0.90, jersey, 2.4)
	_ring(Vector3(0, 1.205, 0.000), 0.152, 0.108, 0.106, b.SPINE, b.CHEST, 0.25, jersey, 2.4, true)
	_ring(Vector3(0, 1.250, 0.000), 0.160, 0.114, 0.110, b.SPINE, b.CHEST, 0.55, jersey, 2.4)
	_ring(Vector3(0, 1.310, 0.000), 0.169, 0.122, 0.116, b.SPINE, b.CHEST, 0.90, jersey, 2.5, true)
	_ring(Vector3(0, 1.370, 0.002), 0.176, 0.122, 0.122, b.CHEST, b.CHEST, 0.0, jersey, 2.5)
	_ring(Vector3(0, 1.420, 0.004), 0.178, 0.110, 0.120, b.CHEST, b.CHEST, 0.0, jersey, 2.4, true)
	_ring(Vector3(0, 1.458, 0.008), 0.150, 0.092, 0.108, b.CHEST, b.CHEST, 0.0, jersey, 2.2)
	_ring(Vector3(0, 1.486, 0.010), 0.092, 0.068, 0.082, b.CHEST, b.NECK, 0.30, jersey, 2.0, true)
	_ring(Vector3(0, 1.500, 0.010), 0.062, 0.056, 0.064, b.CHEST, b.NECK, 0.60, jersey, 2.0, true)
	_ring(Vector3(0, 1.500, 0.010), 0.062, 0.056, 0.064, b.CHEST, b.NECK, 0.60, dark, 2.0, true)
	_ring(Vector3(0, 1.540, 0.006), 0.056, 0.054, 0.058, b.NECK, b.HEAD, 0.35, dark, 2.0)
	_ring(Vector3(0, 1.610, 0.000), 0.054, 0.054, 0.056, b.NECK, b.HEAD, 0.90, dark, 2.0, true)
	_loft(seg_torso)
	# Jersey panels: accent on the flanks (strips over the same rings).
	if lod == 0:
		_begin()
		_ring(Vector3(0, 1.150, 0.000), 0.146, 0.104, 0.102, b.PELVIS, b.SPINE, 0.90, panel, 2.4)
		_ring(Vector3(0, 1.205, 0.000), 0.154, 0.110, 0.108, b.SPINE, b.CHEST, 0.25, panel, 2.4)
		_ring(Vector3(0, 1.250, 0.000), 0.162, 0.116, 0.112, b.SPINE, b.CHEST, 0.55, panel, 2.4)
		_ring(Vector3(0, 1.310, 0.000), 0.171, 0.124, 0.118, b.SPINE, b.CHEST, 0.90, panel, 2.5)
		_ring(Vector3(0, 1.370, 0.002), 0.178, 0.124, 0.124, b.CHEST, b.CHEST, 0.0, panel, 2.5)
		_loft(seg_torso, -1, 1, false)
		_loft(seg_torso, 7, 9, false)

	# ---- helmet ---------------------------------------------------------------
	var hc := 0.0          # helmet centre z (slightly forward of the neck)
	var hy := r[b.HEAD].y  # 1.56
	var shell: Array = [
		# dy, rx, front, back, exponent
		[-0.030, 0.078, 0.112, 0.082, 2.2],
		[-0.012, 0.104, 0.146, 0.104, 2.3],
		[0.022, 0.116, 0.160, 0.120, 2.4],
		[0.062, 0.122, 0.154, 0.132, 2.4],     # visor bottom edge
		[0.105, 0.125, 0.146, 0.138, 2.3],
		[0.150, 0.123, 0.140, 0.139, 2.2],     # visor top edge
		[0.190, 0.113, 0.128, 0.130, 2.1],
		[0.222, 0.092, 0.104, 0.106, 2.0],
		[0.244, 0.058, 0.066, 0.068, 2.0],
		[0.254, 0.022, 0.026, 0.028, 2.0],
	]
	_begin()
	for i in shell.size():
		var row: Array = shell[i]
		_ring(Vector3(0, hy + row[0], hc), row[1], row[2], row[3], b.HEAD, b.HEAD, 0.0, helmet, row[4], i % 2 == 1 or i == 0 or i == shell.size() - 1)
	# Below the visor, the band beside / behind it, above it.
	var v0 := 3
	var v1 := 5
	var quarter := seg_head / 4
	var visor_half := maxi(1, roundi(seg_head * 0.17))
	var front := 3 * quarter      # column facing -Z
	_loft(seg_head, 0, seg_head, true, 0, v0, true, false)
	_loft(seg_head, 0, seg_head, true, v1, shell.size() - 1, false, true)
	_loft(seg_head, front + visor_half, front - visor_half + seg_head, false, v0, v1)
	# Visor: same surface, dark and glossy.
	for i in range(v0, v1 + 1):
		_rcol[i] = visor
	_loft(seg_head, front - visor_half, front + visor_half, false, v0, v1)
	# Peak.
	_begin()
	var peak_dir := Vector3(0, 0.18, -0.98).normalized()
	var peak_axis := Basis(Vector3.RIGHT, peak_dir, Vector3.RIGHT.cross(peak_dir))
	_ring(Vector3(0, hy + 0.172, -0.095), 0.098, 0.016, 0.014, b.HEAD, b.HEAD, 0.0, helmet, 3.0, true, peak_axis)
	_ring(Vector3(0, hy + 0.184, -0.160), 0.092, 0.011, 0.010, b.HEAD, b.HEAD, 0.0, helmet, 3.0, false, peak_axis)
	_ring(Vector3(0, hy + 0.194, -0.215), 0.078, 0.008, 0.007, b.HEAD, b.HEAD, 0.0, helmet, 3.0, true, peak_axis)
	_loft(8 if lod == 0 else 6)

	for side: int in 2:
		var o := 0 if side == 0 else 3      # left bones, then right
		var sx := -1.0 if side == 0 else 1.0
		var ua := b.UPPER_ARM_L + o
		var la := b.LOWER_ARM_L + o
		var hand := b.HAND_L + o
		var fingers := b.FINGERS_L + side
		var shoulder := r[ua]
		var elbow := r[la]
		var wrist := r[hand]

		# ---- arm: deltoid ball -> upper arm -> elbow -> forearm ---------------
		_begin()
		_ring(shoulder + Vector3(0, 0.060, 0), 0.016, 0.016, 0.016, ua, ua, 0.0, jersey, 2.0, true)
		_ring(shoulder + Vector3(0, 0.048, 0), 0.042, 0.042, 0.042, ua, ua, 0.0, jersey, 2.0)
		_ring(shoulder + Vector3(0, 0.024, 0), 0.058, 0.058, 0.058, ua, ua, 0.0, jersey, 2.0, true)
		_ring(shoulder + Vector3(sx * 0.002, -0.010, 0), 0.062, 0.062, 0.062, ua, ua, 0.0, jersey, 2.0)
		_ring(shoulder.lerp(elbow, 0.22), 0.056, 0.058, 0.058, ua, ua, 0.0, jersey, 2.0, true)
		_ring(shoulder.lerp(elbow, 0.50), 0.052, 0.054, 0.053, ua, ua, 0.0, jersey, 2.0)
		_ring(shoulder.lerp(elbow, 0.78), 0.047, 0.048, 0.049, ua, la, 0.10, jersey, 2.0, true)
		_ring(shoulder.lerp(elbow, 0.92), 0.045, 0.045, 0.049, ua, la, 0.32, jersey, 2.0)
		_ring(elbow, 0.045, 0.044, 0.050, ua, la, 0.50, jersey, 2.0, true)
		_ring(elbow.lerp(wrist, 0.10), 0.046, 0.046, 0.048, ua, la, 0.72, jersey, 2.0)
		_ring(elbow.lerp(wrist, 0.26), 0.046, 0.047, 0.046, ua, la, 0.94, jersey, 2.0, true)
		_ring(elbow.lerp(wrist, 0.55), 0.040, 0.041, 0.040, la, la, 0.0, jersey, 2.0)
		_ring(elbow.lerp(wrist, 0.86), 0.033, 0.034, 0.033, la, la, 0.0, jersey, 2.0, true)
		_ring(elbow.lerp(wrist, 0.86), 0.035, 0.036, 0.035, la, la, 0.0, gloves, 2.0, true)
		_ring(elbow.lerp(wrist, 1.02), 0.032, 0.034, 0.033, la, la, 0.0, gloves, 2.0, true)
		_loft(seg_arm)
		if lod == 0:
			# Elbow guard: back half of the elbow rings.
			_begin()
			_ring(shoulder.lerp(elbow, 0.86), 0.049, 0.046, 0.054, ua, la, 0.20, guard, 2.0)
			_ring(elbow, 0.050, 0.046, 0.058, ua, la, 0.50, guard, 2.0)
			_ring(elbow.lerp(wrist, 0.16), 0.050, 0.048, 0.053, ua, la, 0.85, guard, 2.0)
			_loft(seg_arm, 1, seg_arm / 2 - 1, false)

		# ---- glove: cuff ball, palm (faces the body), thumb, fingers ----------
		# Rest pose: fingers point down, palm faces -sx (medial), thumb forward.
		var back := sx * 0.030       # the hand's slab sits on the back-of-hand side of the grip
		_begin()
		_ring(wrist + Vector3(0, 0.030, 0), 0.014, 0.014, 0.014, hand, hand, 0.0, gloves, 2.0, true)
		_ring(wrist + Vector3(0, 0.020, 0), 0.031, 0.033, 0.032, hand, hand, 0.0, gloves, 2.0)
		_ring(wrist + Vector3(sx * 0.004, 0.000, 0), 0.034, 0.037, 0.035, hand, hand, 0.0, gloves, 2.0, true)
		_ring(wrist + Vector3(sx * 0.014, -0.024, 0), 0.024, 0.042, 0.037, hand, hand, 0.0, gloves, 2.4)
		_ring(wrist + Vector3(sx * 0.024, -0.055, 0), 0.017, 0.049, 0.042, hand, hand, 0.0, gloves, 2.6, true)
		_ring(wrist + Vector3(back, -0.085, 0), 0.015, 0.049, 0.044, hand, hand, 0.0, gloves, 2.6)
		_ring(wrist + Vector3(back, -0.106, 0), 0.014, 0.046, 0.042, hand, hand, 0.0, gloves, 2.4, true)
		_ring(wrist + Vector3(back, -0.112, 0), 0.006, 0.036, 0.034, hand, hand, 0.0, gloves, 2.0, true)
		_loft(seg_hand)
		if lod == 0:
			# Knuckle guard on the back of the hand.
			_begin()
			_ring(wrist + Vector3(sx * 0.026, -0.060, 0), 0.019, 0.047, 0.040, hand, hand, 0.0, guard, 2.6)
			_ring(wrist + Vector3(back + sx * 0.003, -0.085, 0), 0.017, 0.047, 0.042, hand, hand, 0.0, guard, 2.6)
			_ring(wrist + Vector3(back + sx * 0.003, -0.104, 0), 0.016, 0.044, 0.040, hand, hand, 0.0, guard, 2.4)
			if sx > 0.0:
				_loft(seg_hand, -1, 1, false)
			else:
				_loft(seg_hand, seg_hand / 2 - 1, seg_hand / 2 + 1, false)
			# Thumb: from the palm's front edge, wrapping under the bar.
			_tube(wrist + Vector3(sx * 0.018, -0.040, -0.036), wrist + Vector3(sx * 0.004, -0.072, -0.058), 0.013, 0.011, hand, gloves, 6)
			_tube(wrist + Vector3(sx * 0.004, -0.072, -0.058), wrist + Vector3(-sx * 0.022, -0.090, -0.056), 0.011, 0.009, hand, gloves, 6)
		# Fingers (own bone, pivot at the knuckles): two phalanx slabs, relaxed curl.
		var knuckle := wrist + RiderRig.FINGER_PIVOT * Vector3(sx, 1.0, 1.0)
		var mid_joint := knuckle + Vector3(-sx * 0.010, -0.046, 0.0)
		var tip := mid_joint + Vector3(-sx * 0.030, -0.030, 0.0)
		_slab(knuckle + Vector3(0, 0.006, 0), mid_joint, 0.0125, 0.044, 0.040, fingers, gloves, seg_hand, sx)
		_slab(mid_joint, tip, 0.0115, 0.041, 0.037, fingers, gloves, seg_hand, sx)

		# ---- leg: hip ball -> thigh -> knee -> shin -----------------------------
		var ul := b.UPPER_LEG_L + o
		var ll := b.LOWER_LEG_L + o
		var foot := b.FOOT_L + o
		var hip := r[ul]
		var knee := r[ll]
		var ankle := r[foot]
		_begin()
		_ring(hip + Vector3(0, 0.086, 0), 0.020, 0.020, 0.022, ul, ul, 0.0, pants, 2.0, true)
		_ring(hip + Vector3(0, 0.066, 0), 0.062, 0.064, 0.070, ul, ul, 0.0, pants, 2.0)
		_ring(hip + Vector3(0, 0.028, 0), 0.085, 0.088, 0.098, ul, ul, 0.0, pants, 2.0, true)
		_ring(hip + Vector3(0, -0.020, 0), 0.088, 0.092, 0.102, ul, ul, 0.0, pants, 2.1)
		_ring(hip.lerp(knee, 0.22), 0.086, 0.092, 0.094, ul, ul, 0.0, pants, 2.1, true)
		_ring(hip.lerp(knee, 0.48), 0.077, 0.083, 0.080, ul, ul, 0.0, pants, 2.1)
		_ring(hip.lerp(knee, 0.74), 0.066, 0.070, 0.066, ul, ll, 0.06, pants, 2.1, true)
		_ring(hip.lerp(knee, 0.90), 0.061, 0.066, 0.060, ul, ll, 0.28, pants, 2.1)
		_ring(knee, 0.059, 0.066, 0.058, ul, ll, 0.50, pants, 2.1, true)
		_ring(knee.lerp(ankle, 0.09), 0.056, 0.060, 0.059, ul, ll, 0.74, pants, 2.1)
		_ring(knee.lerp(ankle, 0.22), 0.055, 0.052, 0.066, ul, ll, 0.95, pants, 2.1, true)
		_ring(knee.lerp(ankle, 0.36), 0.053, 0.048, 0.064, ll, ll, 0.0, pants, 2.1, true)
		# Boot shaft (rigid on the shin), wider than the leg at its top.
		_ring(knee.lerp(ankle, 0.36), 0.060, 0.058, 0.068, ll, ll, 0.0, boots, 2.4, true)
		_ring(knee.lerp(ankle, 0.42), 0.061, 0.060, 0.068, ll, ll, 0.0, boots, 2.4)
		_ring(knee.lerp(ankle, 0.70), 0.055, 0.058, 0.060, ll, ll, 0.0, boots, 2.4, true)
		_ring(knee.lerp(ankle, 0.94), 0.050, 0.056, 0.054, ll, ll, 0.0, boots, 2.4, true)
		_ring(knee.lerp(ankle, 1.06), 0.030, 0.034, 0.032, ll, ll, 0.0, boots, 2.0, true)
		_loft(seg_leg)
		if lod == 0:
			# Knee guard: front of the knee.
			_begin()
			_ring(hip.lerp(knee, 0.86), 0.058, 0.072, 0.050, ul, ll, 0.20, guard, 2.4)
			_ring(knee, 0.060, 0.076, 0.050, ul, ll, 0.50, guard, 2.4)
			_ring(knee.lerp(ankle, 0.12), 0.057, 0.068, 0.050, ul, ll, 0.80, guard, 2.4)
			_ring(knee.lerp(ankle, 0.30), 0.052, 0.054, 0.050, ll, ll, 0.0, guard, 2.4)
			_loft(seg_leg, seg_leg * 3 / 4 - 2, seg_leg * 3 / 4 + 2, false)

		# ---- boot foot: ankle ball + heel -> toe (bone: foot) -------------------
		_ball(ankle + Vector3(0, 0.004, 0.004), 0.057, foot, boots, 8 if lod == 0 else 6)
		var along := Basis(Vector3.RIGHT, Vector3.BACK, Vector3.DOWN)   # loft axis = -Z... rings in the XY plane
		var ay := ankle.y
		_begin()
		# centre, half width, up (= "front" of the ring), down ("back"), exponent
		_ring(Vector3(ankle.x, ay - 0.040, 0.082), 0.022, 0.020, 0.030, foot, foot, 0.0, boots, 2.6, true, along)
		_ring(Vector3(ankle.x, ay - 0.036, 0.066), 0.040, 0.046, 0.046, foot, foot, 0.0, boots, 2.8, false, along)
		_ring(Vector3(ankle.x, ay - 0.034, 0.030), 0.046, 0.066, 0.049, foot, foot, 0.0, boots, 2.8, true, along)
		_ring(Vector3(ankle.x, ay - 0.034, -0.030), 0.048, 0.062, 0.049, foot, foot, 0.0, boots, 2.8, false, along)
		_ring(Vector3(ankle.x, ay - 0.036, -0.085), 0.051, 0.040, 0.047, foot, foot, 0.0, boots, 2.8, true, along)
		_ring(Vector3(ankle.x, ay - 0.038, -0.145), 0.053, 0.027, 0.045, foot, foot, 0.0, boots, 2.8, false, along)
		_ring(Vector3(ankle.x, ay - 0.040, -0.195), 0.047, 0.022, 0.042, foot, foot, 0.0, boots, 2.8, true, along)
		_ring(Vector3(ankle.x, ay - 0.044, -0.222), 0.026, 0.012, 0.034, foot, foot, 0.0, boots, 2.4, true, along)
		_loft(10 if lod == 0 else 6)
		if lod == 0:
			# Sole: the underside strip.
			_begin()
			_ring(Vector3(ankle.x, ay - 0.036, 0.066), 0.042, 0.010, 0.050, foot, foot, 0.0, sole, 3.2, false, along)
			_ring(Vector3(ankle.x, ay - 0.034, 0.030), 0.048, 0.010, 0.053, foot, foot, 0.0, sole, 3.2, false, along)
			_ring(Vector3(ankle.x, ay - 0.034, -0.030), 0.050, 0.010, 0.053, foot, foot, 0.0, sole, 3.2, false, along)
			_ring(Vector3(ankle.x, ay - 0.036, -0.085), 0.053, 0.010, 0.051, foot, foot, 0.0, sole, 3.2, false, along)
			_ring(Vector3(ankle.x, ay - 0.038, -0.145), 0.055, 0.010, 0.049, foot, foot, 0.0, sole, 3.2, false, along)
			_ring(Vector3(ankle.x, ay - 0.040, -0.195), 0.049, 0.010, 0.046, foot, foot, 0.0, sole, 3.2, false, along)
			_loft(10, 1, 4, false)

	_finish_normals()
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _verts
	arrays[Mesh.ARRAY_NORMAL] = _normals
	arrays[Mesh.ARRAY_COLOR] = _colors
	arrays[Mesh.ARRAY_BONES] = _bones
	arrays[Mesh.ARRAY_WEIGHTS] = _weights
	arrays[Mesh.ARRAY_INDEX] = _indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	# Skinned: the rest-pose box is not where the rider is. One generous box.
	mesh.custom_aabb = AABB(Vector3(-1.3, -0.6, -1.3) * scale, Vector3(2.6, 3.0, 2.6) * scale)
	return mesh


func get_vertex_count() -> int:
	return _verts.size()


func get_triangle_count() -> int:
	return _indices.size() / 3


static func triangle_count(mesh: Mesh) -> int:
	var total := 0
	for s in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		var idx: Variant = arrays[Mesh.ARRAY_INDEX]
		total += (idx.size() if idx != null else (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()) / 3
	return total


# ------------------------------------------------------------------ lofts ---

static func _col(color: Color, roughness: float) -> Color:
	var lin := color.srgb_to_linear()
	return Color(lin.r, lin.g, lin.b, roughness)


func _begin() -> void:
	_rc.clear(); _rbasis.clear(); _rr.clear(); _rbone.clear(); _rw.clear(); _rcol.clear(); _rkey.clear()


## A cross-section. `basis`: ring plane = its X / Z axes (X = the rx axis,
## -Z = "front" radius rf, +Z = "back" radius rb); identity = horizontal ring.
func _ring(center: Vector3, rx: float, rf: float, rb: float, bone_a: int, bone_b: int, weight_b: float,
		color: Color, exponent := 2.0, key := false, basis := Basis.IDENTITY) -> void:
	_rc.append(center)
	_rbasis.append(basis)
	_rr.append(rx); _rr.append(rf); _rr.append(rb); _rr.append(exponent)
	_rbone.append(bone_a); _rbone.append(bone_b)
	_rw.append(weight_b)
	_rcol.append(color)
	_rkey.append(1 if key else 0)


## Skins the current rings. Columns j_from..j_to of `segs` (0..segs = the
## whole way round; other ranges give an open strip, negative values wrap).
## ring_from / ring_to limit the rows; caps close the tube ends with a fan.
func _loft(segs: int, j_from := 0, j_to := -999, caps := true, ring_from := 0, ring_to := -1,
		cap_start := true, cap_end := true) -> void:
	if j_to == -999:
		j_to = segs
	if ring_to < 0:
		ring_to = _rc.size() - 1
	var closed := (j_to - j_from) >= segs
	var cols := segs if closed else (j_to - j_from + 1)
	# LOD 1: drop the rings not marked as key (never the first / last).
	var rows := PackedInt32Array()
	for i in range(ring_from, ring_to + 1):
		if _lod == 0 or _rkey[i] == 1 or i == ring_from or i == ring_to:
			rows.append(i)
	var mid := Vector3.ZERO
	for i in rows:
		mid += _rc[i]
	mid /= float(rows.size())
	var base := _verts.size()
	for i in rows:
		var c := _rc[i]
		var bs := _rbasis[i]
		var rx := _rr[i * 4]
		var rf := _rr[i * 4 + 1]
		var rb := _rr[i * 4 + 2]
		var pw := 2.0 / _rr[i * 4 + 3]
		for k in cols:
			var a := TAU * float(j_from + k) / float(segs)
			var cs := cos(a)
			var sn := sin(a)
			var px := rx * signf(cs) * pow(absf(cs), pw)
			var pz := (rb if sn >= 0.0 else rf) * signf(sn) * pow(absf(sn), pw)
			_add_vertex(c + bs * Vector3(px, 0.0, pz), _rbone[i * 2], _rbone[i * 2 + 1], _rw[i], _rcol[i])
	for n in rows.size() - 1:
		var i0 := rows[n]
		var i1 := rows[n + 1]
		if _rc[i0].is_equal_approx(_rc[i1]) and is_equal_approx(_rr[i0 * 4], _rr[i1 * 4]):
			continue      # colour seam: coincident rings
		var ref := (_rc[i0] + _rc[i1]) * 0.5
		var quads := cols if closed else cols - 1
		for k in quads:
			var k1 := (k + 1) % cols
			var a := base + n * cols + k
			var b := base + n * cols + k1
			var c := base + (n + 1) * cols + k1
			var d := base + (n + 1) * cols + k
			_tri(a, b, c, ref)
			_tri(a, c, d, ref)
	if closed and caps:
		if cap_start:
			_cap(base, cols, rows[0], mid)
		if cap_end:
			_cap(base + (rows.size() - 1) * cols, cols, rows[rows.size() - 1], mid)


func _cap(first: int, cols: int, ring: int, mid: Vector3) -> void:
	var center := _verts.size()
	_add_vertex(_rc[ring], _rbone[ring * 2], _rbone[ring * 2 + 1], _rw[ring], _rcol[ring])
	for k in cols:
		_tri(center, first + k, first + (k + 1) % cols, mid)


## Round tube from a to b (rest space), one bone.
func _tube(a: Vector3, b: Vector3, ra: float, rb: float, bone: int, color: Color, segs: int) -> void:
	var y := (b - a).normalized()
	var x := y.cross(Vector3.BACK)
	if x.length_squared() < 1e-4:
		x = y.cross(Vector3.RIGHT)
	x = x.normalized()
	var bs := Basis(x, y, x.cross(y))
	_begin()
	_ring(a - y * ra * 0.8, ra * 0.5, ra * 0.5, ra * 0.5, bone, bone, 0.0, color, 2.0, true, bs)
	_ring(a, ra, ra, ra, bone, bone, 0.0, color, 2.0, true, bs)
	_ring(b, rb, rb, rb, bone, bone, 0.0, color, 2.0, true, bs)
	_ring(b + y * rb * 0.8, rb * 0.5, rb * 0.5, rb * 0.5, bone, bone, 0.0, color, 2.0, true, bs)
	_loft(segs)


## Flat finger slab from a to b: thin along the hand's X, wide along Z.
func _slab(a: Vector3, b: Vector3, thick: float, wide_front: float, wide_back: float, bone: int, color: Color,
		segs: int, _sx: float) -> void:
	var y := (b - a).normalized()
	var z := Vector3.BACK
	var x := y.cross(z).normalized()
	var bs := Basis(x, y, z)
	_begin()
	_ring(a - y * 0.004, thick * 0.7, wide_front * 0.9, wide_back * 0.9, bone, bone, 0.0, color, 2.6, true, bs)
	_ring(a + y * 0.004, thick, wide_front, wide_back, bone, bone, 0.0, color, 2.6, true, bs)
	_ring(b - y * 0.004, thick, wide_front * 0.96, wide_back * 0.96, bone, bone, 0.0, color, 2.6, true, bs)
	_ring(b + y * 0.006, thick * 0.6, wide_front * 0.85, wide_back * 0.85, bone, bone, 0.0, color, 2.4, true, bs)
	_loft(segs)


func _ball(center: Vector3, radius: float, bone: int, color: Color, segs: int) -> void:
	_begin()
	var steps := 5 if _lod == 0 else 3
	for i in steps + 1:
		var a := PI * (float(i) / float(steps) - 0.5)
		var rr := maxf(cos(a) * radius, radius * 0.08)
		_ring(center + Vector3(0, sin(a) * radius, 0), rr, rr, rr, bone, bone, 0.0, color, 2.0, true)
	_loft(segs)


func _add_vertex(p: Vector3, bone_a: int, bone_b: int, weight_b: float, color: Color) -> void:
	_verts.append(p * _scale)
	_colors.append(color)
	_bones.append(bone_a)
	_bones.append(bone_b)
	_bones.append(0)
	_bones.append(0)
	_weights.append(1.0 - weight_b)
	_weights.append(weight_b)
	_weights.append(0.0)
	_weights.append(0.0)


## Adds a triangle facing away from `inside` (Godot: clockwise = front).
func _tri(a: int, b: int, c: int, inside: Vector3) -> void:
	var pa := _verts[a]
	var pb := _verts[b]
	var pc := _verts[c]
	var n := (pb - pa).cross(pc - pa)
	if n.length_squared() < 1e-14:
		return
	var out := (pa + pb + pc) / 3.0 - inside * _scale
	if n.dot(out) > 0.0:
		# counter-clockwise seen from outside: flip
		_indices.append(a); _indices.append(c); _indices.append(b)
	else:
		_indices.append(a); _indices.append(b); _indices.append(c)


## Smooth normals, merged across coincident vertices (colour seams, strips).
func _finish_normals() -> void:
	var acc: Dictionary = {}
	var keys: Array[Vector3i] = []
	keys.resize(_verts.size())
	for i in _verts.size():
		var p := _verts[i]
		keys[i] = Vector3i(roundi(p.x * 5000.0), roundi(p.y * 5000.0), roundi(p.z * 5000.0))
	for t in range(0, _indices.size(), 3):
		var a := _indices[t]
		var b := _indices[t + 1]
		var c := _indices[t + 2]
		# Clockwise front face: the outward normal is (c - a) x (b - a).
		var n := (_verts[c] - _verts[a]).cross(_verts[b] - _verts[a])
		for v: int in [a, b, c]:
			acc[keys[v]] = (acc.get(keys[v], Vector3.ZERO) as Vector3) + n
	_normals.resize(_verts.size())
	for i in _verts.size():
		var n: Vector3 = acc.get(keys[i], Vector3.UP)
		_normals[i] = n.normalized() if n.length_squared() > 1e-20 else Vector3.UP

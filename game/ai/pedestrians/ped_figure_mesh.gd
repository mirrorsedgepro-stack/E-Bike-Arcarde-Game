class_name PedFigureMesh
extends RefCounted
## Builds the procedural low-poly placeholder pedestrian: 12 boxes, 144
## triangles, no skeleton. The crowd shader (ped_crowd.gdshader) animates it
## from two per-vertex ids:
##
##   UV.x  = (part + 0.5) / 16   body part (constants below) -> which joints move it
##   UV2.x = (class + 0.5) / 8   material class -> colour picked per instance
##
## The figure stands on y = 0, faces -Z, is 1.75 m tall at scale 1. Joint
## positions are fixed proportions mirrored in the shader (JOINTS below); the
## `build` parameters only change girth, so every build shares one shader.

enum { TORSO, HEAD, L_UPPER_ARM, L_FOREARM, R_UPPER_ARM, R_FOREARM, L_THIGH, L_SHIN, R_THIGH, R_SHIN }
enum { SKIN, SHIRT, PANTS, SHOES, HAIR }

const HEIGHT := 1.75
const SHOULDER := Vector3(0.2, 1.43, 0.0)      ## right side; left is mirrored in x
const ELBOW_Y := 1.14
const HAND_Y := 0.84
const HIP := Vector3(0.09, 0.92, 0.0)
const KNEE_Y := 0.5
const NECK_Y := 1.5


## `girth` scales torso / limb thickness (0.85 slim .. 1.2 stocky);
## `long_top` true = shirt reaches the hips (coat, dress silhouette).
static func build(girth: float = 1.0, long_top: bool = false) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var g := girth
	# torso (tapered to the waist) and pelvis
	_box(st, Vector3(0.0, 1.22, 0.0), Vector3(0.36 * g, 0.52, 0.2 * g), TORSO, SHIRT, 0.82)
	_box(st, Vector3(0.0, 0.93, 0.0), Vector3(0.3 * g, 0.16 if not long_top else 0.3, 0.19 * g), TORSO, PANTS if not long_top else SHIRT, 1.0)
	# head, hair cap
	_box(st, Vector3(0.0, 1.615, -0.005), Vector3(0.165, 0.215, 0.185), HEAD, SKIN, 1.1)
	_box(st, Vector3(0.0, 1.715, 0.012), Vector3(0.18, 0.075, 0.205), HEAD, HAIR, 0.9)
	for side: float in [-1.0, 1.0]:
		var left := side < 0.0
		var sx := side * (SHOULDER.x + 0.035 * g)
		var arm_w := 0.085 * g
		_box(st, Vector3(sx, (SHOULDER.y + ELBOW_Y) * 0.5 + 0.01, 0.0), Vector3(arm_w, SHOULDER.y - ELBOW_Y + 0.05, arm_w),
				L_UPPER_ARM if left else R_UPPER_ARM, SHIRT, 0.9)
		_box(st, Vector3(sx, (ELBOW_Y + HAND_Y) * 0.5, 0.0), Vector3(arm_w * 0.85, ELBOW_Y - HAND_Y, arm_w * 0.85),
				L_FOREARM if left else R_FOREARM, SKIN, 0.85)
		var hx := side * HIP.x
		var leg_w := 0.125 * g
		_box(st, Vector3(hx, (HIP.y + KNEE_Y) * 0.5, 0.0), Vector3(leg_w, HIP.y - KNEE_Y + 0.02, leg_w * 1.05),
				L_THIGH if left else R_THIGH, PANTS, 0.85)
		_box(st, Vector3(hx, KNEE_Y * 0.5 + 0.035, 0.0), Vector3(leg_w * 0.82, KNEE_Y - 0.07, leg_w * 0.85),
				L_SHIN if left else R_SHIN, PANTS, 0.8)
		_box(st, Vector3(hx, 0.035, -0.045), Vector3(0.095, 0.07, 0.25),
				L_SHIN if left else R_SHIN, SHOES, 1.0)
	var mesh := st.commit()
	mesh.custom_aabb = AABB(Vector3(-1.3, -0.3, -1.9), Vector3(2.6, 2.6, 3.8))   # covers arms up and lying down
	return mesh


# Axis-aligned box with flat normals; `taper` scales the BOTTOM face in x/z.
static func _box(st: SurfaceTool, centre: Vector3, size: Vector3, part: int, cls: int, taper: float) -> void:
	var h := size * 0.5
	var uv := Vector2((part + 0.5) / 16.0, 0.5)
	var uv2 := Vector2((cls + 0.5) / 8.0, 0.5)
	var c: Array[Vector3] = []
	for i: int in 8:
		var sx := -1.0 if (i & 1) == 0 else 1.0
		var sy := -1.0 if (i & 2) == 0 else 1.0
		var sz := -1.0 if (i & 4) == 0 else 1.0
		var k := taper if sy < 0.0 else 1.0
		c.append(centre + Vector3(sx * h.x * k, sy * h.y, sz * h.z * k))
	# faces as corner indices, counter-clockwise seen from outside
	var faces := [
		[0, 2, 3, 1],   # -Z
		[5, 7, 6, 4],   # +Z
		[4, 6, 2, 0],   # -X
		[1, 3, 7, 5],   # +X
		[2, 6, 7, 3],   # +Y
		[4, 0, 1, 5],   # -Y
	]
	for f: Array in faces:
		var a := c[f[0]]
		var b := c[f[1]]
		var d := c[f[2]]
		var e := c[f[3]]
		var n := (b - a).cross(d - a).normalized()
		if n.dot(((a + b + d + e) * 0.25) - centre) < 0.0:
			n = -n
			var tmp := b
			b = e
			e = tmp
		# Godot front faces are clockwise.
		for v: Vector3 in [a, d, b, a, e, d]:
			st.set_normal(n)
			st.set_uv(uv)
			st.set_uv2(uv2)
			st.add_vertex(v)

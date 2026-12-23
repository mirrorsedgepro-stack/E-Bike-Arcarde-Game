class_name PedFigureMesh
extends RefCounted
## Builds the procedural crowd pedestrian. No skeleton: the crowd shader
## (ped_crowd.gdshader) animates rigid body parts from per-vertex ids:
##
##   UV.x  = (part + 0.5) / 16    body part (constants below) -> which joints move it
##   UV2.x = (class + 0.5) / 8    material class -> colour picked per instance
##   UV2.y = (group + 0.5) / 8    optional geometry (hat, skirt, long hair): the
##                                shader collapses groups an instance does not wear
##
## Two generations share the shader:
##   * `build_smooth()`: the figure the game draws. Smooth lofted limbs, torso
##     and head (the technique of RiderMeshBuilder: tubes of elliptical rings,
##     smooth normals), every limb segment ending in a dome around its joint so
##     no pose opens a gap. 700 - 800 triangles, one surface.
##   * `build()`: the original 14-box figure (168 triangles), kept as the
##     cheapest possible skin and for tests.
##
## The figure stands on y = 0, faces -Z, is 1.75 m tall at scale 1 (1.775 m
## with a hat). Joint positions are fixed proportions mirrored in the shader;
## the build parameters only change girth, so every build shares one shader.

enum { TORSO, HEAD, L_UPPER_ARM, L_FOREARM, R_UPPER_ARM, R_FOREARM, L_THIGH, L_SHIN, R_THIGH, R_SHIN, L_FOOT, R_FOOT }
## SLEEVE = forearm (skin or shirt), SHIN = lower leg (trousers or skin),
## EXTRA = hat. The outfit of the instance decides (see the shader).
enum { SKIN, SHIRT, PANTS, SHOES, HAIR, SLEEVE, SHIN, EXTRA }
## Optional geometry groups. G_ALWAYS is 4 because the box figure writes UV2.y = 0.5.
enum { G_HAT = 0, G_SKIRT = 1, G_LONG_HAIR = 2, G_ALWAYS = 4 }
## Outfits picked per instance by the shader (PedCrowdRenderer.outfit_of mirrors it).
enum { OUTFIT_TEE_TROUSERS, OUTFIT_TEE_SHORTS, OUTFIT_HOODIE, OUTFIT_HIVIS, OUTFIT_DRESS, OUTFIT_SKIRT, OUTFIT_COUNT }
const OUTFIT_NAMES: PackedStringArray = ["tee + trousers", "tee + shorts", "hoodie + trousers", "hi-vis worker", "dress", "top + skirt"]
## Outfit per (seed index & 15): the same table is in the shader.
const OUTFIT_TABLE: PackedInt32Array = [0, 1, 2, 4, 0, 2, 5, 1, 2, 0, 3, 4, 1, 2, 5, 0]

const HEIGHT := 1.75
const SHOULDER := Vector3(0.2, 1.43, 0.0)      ## right side; left is mirrored in x
const ELBOW_Y := 1.14
const HAND_Y := 0.84
const HIP := Vector3(0.09, 0.92, 0.0)
const KNEE_Y := 0.5
const NECK_Y := 1.5
const ANKLE_Y := 0.08
const ARM_X := 0.208


## Smooth figure. `girth` scales torso / limb thickness (0.85 slim .. 1.2
## stocky); `skirt` adds the skirt + long hair geometry (worn by the instances
## whose outfit asks for it, collapsed on the others); `hat` adds the cap /
## hard hat geometry. Triangles: 734 without skirt, 794 with.
static func build_smooth(girth: float = 1.0, skirt: bool = false, hat: bool = true) -> ArrayMesh:
	var b := _Loft.new()
	var g := girth
	var gl := lerpf(1.0, girth, 0.6)          # limbs thicken less than the trunk
	# --- trunk -----------------------------------------------------------------
	b.begin(TORSO, SHIRT, G_ALWAYS, 10)
	b.ring(0.955, 0.158 * g, 0.105 * g, 0.112 * g)
	b.ring(1.10, 0.150 * g, 0.106 * g, 0.100 * g)
	b.ring(1.30, 0.180 * g, 0.124 * g, 0.114 * g)
	b.ring(1.435, 0.186 * lerpf(1.0, g, 0.5), 0.092 * g, 0.104 * g)
	b.ring(1.482, 0.098, 0.068, 0.080)
	b.end()
	b.begin(TORSO, SKIN, G_ALWAYS, 10)
	b.ring(1.470, 0.056, 0.058, 0.060)
	b.ring(1.565, 0.050, 0.052, 0.056)
	b.end()
	b.begin(TORSO, PANTS, G_ALWAYS, 10)
	b.pole(Vector3(0.0, 0.745, 0.0))
	b.ring(0.80, 0.130 * g, 0.085 * g, 0.100 * g)
	b.ring(0.90, 0.160 * g, 0.104 * g, 0.120 * g)
	b.ring(0.99, 0.150 * g, 0.099 * g, 0.105 * g)
	b.end()
	if skirt:
		b.begin(TORSO, PANTS, G_SKIRT, 10)
		b.ring(0.57, 0.245 * g, 0.195 * g, 0.210 * g)
		b.ring(0.89, 0.205 * g, 0.152 * g, 0.165 * g)
		b.ring(1.005, 0.163 * g, 0.112 * g, 0.118 * g)
		b.end()
	# --- head, hair, hat -------------------------------------------------------
	b.begin(HEAD, SKIN, G_ALWAYS, 10)
	b.pole(Vector3(0.0, 1.522, -0.022))
	b.ring(1.555, 0.048, 0.068, 0.046, -0.006)
	b.ring(1.612, 0.070, 0.092, 0.084)
	b.ring(1.672, 0.078, 0.094, 0.100)
	b.ring(1.718, 0.066, 0.080, 0.088)
	b.pole(Vector3(0.0, 1.742, 0.004))
	b.end()
	b.begin(HEAD, HAIR, G_ALWAYS, 10)
	b.ring(1.652, 0.084, 0.099, 0.108, 0.0, -0.46)
	b.ring(1.716, 0.073, 0.087, 0.096, 0.0, -0.12)
	b.pole(Vector3(0.0, 1.75, 0.006))
	b.end()
	if skirt:
		# long hair: a curtain behind the head down to the shoulder blades
		b.begin(HEAD, HAIR, G_LONG_HAIR, 10)
		b.arc(-0.45, PI + 0.45)
		b.ring(1.36, 0.086, 0.07, 0.094, 0.035)
		b.ring(1.52, 0.093, 0.085, 0.100, 0.022)
		b.ring(1.675, 0.090, 0.10, 0.112, 0.0)
		b.end()
	if hat:
		b.begin(HEAD, EXTRA, G_HAT, 10)
		b.ring(1.682, 0.089, 0.103, 0.111, 0.0, -0.22)
		b.ring(1.742, 0.076, 0.088, 0.094, 0.0, -0.08)
		b.pole(Vector3(0.0, 1.775, 0.004))
		b.end()
		b.slab(Vector3(-0.078, 1.712, -0.07), Vector3(0.078, 1.712, -0.07), Vector3(0.056, 1.702, -0.215), Vector3(-0.056, 1.702, -0.215), 0.016)
	# --- arms ------------------------------------------------------------------
	for side: float in [-1.0, 1.0]:
		var left := side < 0.0
		var ax := side * ARM_X
		b.begin(L_UPPER_ARM if left else R_UPPER_ARM, SHIRT, G_ALWAYS, 6, ax)
		b.pole(Vector3(ax, ELBOW_Y - 0.036, 0.0))
		b.ring(ELBOW_Y, 0.042 * gl, 0.044 * gl, 0.044 * gl)
		b.ring(1.31, 0.049 * gl, 0.052 * gl, 0.052 * gl)
		b.ring(SHOULDER.y - 0.01, 0.051 * gl, 0.055 * gl, 0.055 * gl)
		b.ring(SHOULDER.y + 0.026, 0.036 * gl, 0.040 * gl, 0.040 * gl)
		b.pole(Vector3(ax - side * 0.012, SHOULDER.y + 0.042, 0.0))
		b.end()
		b.begin(L_FOREARM if left else R_FOREARM, SLEEVE, G_ALWAYS, 6, ax)
		b.ring(0.885, 0.027 * gl, 0.030 * gl, 0.030 * gl)
		b.ring(1.02, 0.039 * gl, 0.041 * gl, 0.041 * gl)
		b.ring(ELBOW_Y, 0.041 * gl, 0.043 * gl, 0.043 * gl)
		b.pole(Vector3(ax, ELBOW_Y + 0.034, 0.0))
		b.end()
		b.begin(L_FOREARM if left else R_FOREARM, SKIN, G_ALWAYS, 6, ax)
		b.pole(Vector3(ax, 0.758, -0.006))
		b.ring(0.79, 0.016, 0.034, 0.028)
		b.ring(0.84, 0.021, 0.042, 0.036)
		b.ring(0.89, 0.026 * gl, 0.029 * gl, 0.029 * gl)
		b.end()
		# --- legs ----------------------------------------------------------------
		var hx := side * HIP.x
		b.begin(L_THIGH if left else R_THIGH, PANTS, G_ALWAYS, 6, hx)
		b.pole(Vector3(hx, KNEE_Y - 0.045, 0.0))
		b.ring(KNEE_Y, 0.055 * gl, 0.058 * gl, 0.056 * gl)
		b.ring(0.72, 0.072 * g, 0.076 * g, 0.080 * g)
		b.ring(HIP.y, 0.080 * g, 0.084 * g, 0.092 * g)
		b.pole(Vector3(hx, HIP.y + 0.07, 0.0))
		b.end()
		b.begin(L_SHIN if left else R_SHIN, SHIN, G_ALWAYS, 6, hx)
		b.ring(0.07, 0.035 * gl, 0.037 * gl, 0.040 * gl)
		b.ring(0.35, 0.050 * gl, 0.046 * gl, 0.060 * gl)
		b.ring(KNEE_Y, 0.054 * gl, 0.057 * gl, 0.055 * gl)
		b.pole(Vector3(hx, KNEE_Y + 0.046, 0.0))
		b.end()
		# shoe: rings stand in the XY plane, lofted heel -> toe
		b.begin(L_FOOT if left else R_FOOT, SHOES, G_ALWAYS, 6, hx)
		b.along_z = true
		b.pole(Vector3(hx, 0.04, 0.078))
		b.ring(0.052, 0.040, 0.050, 0.052, 0.045)
		b.ring(0.045, 0.047, 0.043, 0.045, -0.07)
		b.ring(0.030, 0.043, 0.026, 0.030, -0.15)
		b.pole(Vector3(hx, 0.018, -0.19))
		b.end()
	var mesh := b.commit()
	mesh.custom_aabb = AABB(Vector3(-1.3, -0.3, -1.9), Vector3(2.6, 2.6, 3.8))   # covers arms up and lying down
	return mesh


## Triangles of surface 0 of `mesh` (indexed or not).
static func triangle_count(mesh: Mesh) -> int:
	var total := 0
	for s: int in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		var idx: Variant = arrays[Mesh.ARRAY_INDEX]
		if idx != null and (idx as PackedInt32Array).size() > 0:
			total += (idx as PackedInt32Array).size() / 3
		else:
			total += (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size() / 3
	return total


## The original box figure: 14 boxes, 168 triangles. `girth` scales torso /
## limb thickness; `long_top` true = shirt reaches the hips (coat silhouette).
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


# Lofts rings into an indexed, smooth-shaded surface. One begin()/end() block =
# one closed tube (or an arc of one) of a single part / class / group.
class _Loft:
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var indices := PackedInt32Array()
	## false: rings lie in the XZ plane at height y (limbs, trunk);
	## true: rings stand in the XY plane at depth z (shoes).
	var along_z := false
	var _uv := Vector2.ZERO
	var _uv2 := Vector2.ZERO
	var _segs := 8
	var _cx := 0.0
	var _a0 := 0.0
	var _a1 := TAU
	var _rows: Array[PackedInt32Array] = []
	var _centres := PackedVector3Array()
	var _first := 0

	func begin(part: int, cls: int, group: int, segs: int, centre_x: float = 0.0) -> void:
		_uv = Vector2((part + 0.5) / 16.0, 0.5)
		_uv2 = Vector2((cls + 0.5) / 8.0, (group + 0.5) / 8.0)
		_segs = segs
		_cx = centre_x
		_a0 = 0.0
		_a1 = TAU
		along_z = false
		_rows.clear()
		_centres.clear()
		_first = verts.size()

	## Only the angles a0..a1 of every ring (0 = +X, PI/2 = back): an open sheet.
	func arc(a0: float, a1: float) -> void:
		_a0 = a0
		_a1 = a1

	## along_z false: ring at height `h`, half width rx, depth rf towards the
	## front (-Z) and rb towards the back, centre shifted by `off` in z, tilted
	## by `tilt` (y per metre of z).
	## along_z true: ring at depth `off`, centred on height `h`, half width rx,
	## rf above and rb below the centre.
	func ring(h: float, rx: float, rf: float, rb: float, off: float = 0.0, tilt: float = 0.0) -> void:
		var row := PackedInt32Array()
		var closed := is_equal_approx(_a1 - _a0, TAU)
		var n := _segs if closed else _segs + 1
		for k: int in n:
			# half a step of offset puts one column exactly at the front and one at the back
			var a := (_a0 + (_a1 - _a0) * (float(k) + 0.5) / float(_segs)) if closed else lerpf(_a0, _a1, float(k) / float(_segs))
			var c := cos(a)
			var s := sin(a)
			var p: Vector3
			if along_z:
				p = Vector3(_cx + rx * c, h + (rf if s > 0.0 else rb) * s, off)
			else:
				var z := (rb if s > 0.0 else rf) * s
				p = Vector3(_cx + rx * c, h + tilt * z, off + z)
			row.append(_add(p))
		_rows.append(row)
		_centres.append(Vector3(_cx, h, off))

	func pole(p: Vector3) -> void:
		_rows.append(PackedInt32Array([_add(p)]))
		_centres.append(p)

	func end() -> void:
		var mid := Vector3.ZERO
		for c: Vector3 in _centres:
			mid += c
		mid /= float(_centres.size())
		var closed := is_equal_approx(_a1 - _a0, TAU)
		for r: int in _rows.size() - 1:
			var lo := _rows[r]
			var hi := _rows[r + 1]
			var ref := (_centres[r] + _centres[r + 1]) * 0.5
			var cols := maxi(lo.size(), hi.size())
			var quads := cols if closed else cols - 1
			for k: int in quads:
				var k1 := (k + 1) % cols
				if lo.size() == 1:
					_tri(lo[0], hi[k], hi[k1], ref)
				elif hi.size() == 1:
					_tri(lo[k], lo[k1], hi[0], ref)
				else:
					_tri(lo[k], lo[k1], hi[k1], ref)
					_tri(lo[k], hi[k1], hi[k], ref)
		_smooth(_first, mid)

	## Thin two-sided plate a-b-c-d (cap brim).
	func slab(a: Vector3, b: Vector3, c: Vector3, d: Vector3, thick: float) -> void:
		_uv = Vector2((PedFigureMesh.HEAD + 0.5) / 16.0, 0.5)
		_uv2 = Vector2((PedFigureMesh.EXTRA + 0.5) / 8.0, (PedFigureMesh.G_HAT + 0.5) / 8.0)
		var mid := (a + b + c + d) * 0.25
		for sgn: float in [1.0, -1.0]:
			_first = verts.size()
			var o := Vector3(0.0, thick * 0.5 * sgn, 0.0)
			var i0 := _add(a + o)
			var i1 := _add(b + o)
			var i2 := _add(c + o)
			var i3 := _add(d + o)
			var inside := mid - Vector3(0.0, sgn, 0.0)
			_tri(i0, i1, i2, inside)
			_tri(i0, i2, i3, inside)
			_smooth(_first, inside)

	func commit() -> ArrayMesh:
		var arrays := []
		arrays.resize(Mesh.ARRAY_MAX)
		arrays[Mesh.ARRAY_VERTEX] = verts
		arrays[Mesh.ARRAY_NORMAL] = normals
		arrays[Mesh.ARRAY_TEX_UV] = uvs
		arrays[Mesh.ARRAY_TEX_UV2] = uv2s
		arrays[Mesh.ARRAY_INDEX] = indices
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
		return mesh

	func _add(p: Vector3) -> int:
		verts.append(p)
		normals.append(Vector3.ZERO)
		uvs.append(_uv)
		uv2s.append(_uv2)
		return verts.size() - 1

	# Triangle facing away from `inside` (Godot: clockwise = front face).
	func _tri(a: int, b: int, c: int, inside: Vector3) -> void:
		var pa := verts[a]
		var n := (verts[b] - pa).cross(verts[c] - pa)
		if n.length_squared() < 1e-16:
			return
		if n.dot((pa + verts[b] + verts[c]) / 3.0 - inside) > 0.0:
			indices.append_array(PackedInt32Array([a, c, b]))
		else:
			indices.append_array(PackedInt32Array([a, b, c]))

	# Smooth normals for the vertices added since `first`.
	func _smooth(first: int, mid: Vector3) -> void:
		for t: int in range(0, indices.size(), 3):
			var a := indices[t]
			if a < first:
				continue
			var b := indices[t + 1]
			var c := indices[t + 2]
			var n := (verts[c] - verts[a]).cross(verts[b] - verts[a])
			normals[a] += n
			normals[b] += n
			normals[c] += n
		for i: int in range(first, verts.size()):
			var n := normals[i]
			normals[i] = n.normalized() if n.length_squared() > 1e-20 else (verts[i] - mid).normalized()

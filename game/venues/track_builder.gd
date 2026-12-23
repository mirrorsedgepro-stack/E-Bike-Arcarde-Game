class_name TrackBuilder
extends RefCounted
## Shared venue kit: turns TrackPath + per-station cross-sections ("ribbons")
## into visual meshes and per-surface trimesh colliders, plus the ground,
## painted overlays and simple props. Everything is generated in code and is
## deterministic.
##
## Ribbon = a grid of rows (stations) x columns (lateral offsets u, absolute
## heights h). The quad between columns j and j+1 of rows k and k+1 is a
## "band" quad with ONE surface id (ebike::Surface) and an optional tint, so
## kerbs, edge lines, ruts, runoff and berm walls are just bands.
##
## Colliders: one StaticBody3D per (chunk of rows, surface), meta `surface`,
## ConcavePolygonShape3D with backface collision off. Visuals: one ArrayMesh
## per chunk, vertices duplicated per quad (crisp surface edges), smooth
## normals along the track, vertex colours = surface colour x terrain noise.

const LAYER_WORLD := 1
const HOLE := 255
const ASPHALT := 0
const WET := 1
const PAINT := 2
const PUMP := 3
const HARDPACK := 4
const GRAVEL := 5
const MUD := 6
const SAND := 7
const GRASS := 8
const WOOD := 9

var root: Node3D
var palette: Array[Color] = [
	Color(0.215, 0.215, 0.235), Color(0.10, 0.12, 0.16), Color(0.86, 0.86, 0.82), Color(0.50, 0.51, 0.53),
	Color(0.56, 0.34, 0.21), Color(0.60, 0.58, 0.53), Color(0.25, 0.165, 0.10), Color(0.84, 0.74, 0.50),
	Color(0.27, 0.46, 0.20), Color(0.62, 0.44, 0.24),
]
## Brightness noise amplitude per surface.
var shade := PackedFloat32Array([0.07, 0.05, 0.03, 0.05, 0.16, 0.12, 0.14, 0.10, 0.16, 0.08])
var chunk_rows := 96
var ribbons: Array[Ribbon] = []
var marshal_posts: Array[Transform3D] = []
var spectator_zones: Array[PackedVector3Array] = []
var stats := {"tris": 0, "collision_tris": 0, "colliders": 0, "meshes": 0, "degenerate_skipped": 0, "prop_instances": 0}
var tris_by_surface := PackedInt32Array()

var _noise := FastNoiseLite.new()
var _mat_rough: StandardMaterial3D
var _mat_paint: StandardMaterial3D
var _mat_prop: StandardMaterial3D
var _ov := {}                    # overlay buffers
var _boxes: Array = []           # [Transform3D (scaled), Color]
var _cyls: Array = []
var _prop_body: StaticBody3D
var _ground := {}                # rect, cell, nx, nz, heights
var _ground_terrain := Callable()


class Ribbon:
	extends RefCounted
	var name := "Ribbon"
	var path: TrackPath
	var i0 := 0
	var rows := 0
	var cols := 0
	var u := PackedFloat32Array()
	var h := PackedFloat32Array()
	var surf := PackedByteArray()
	var tint := PackedColorArray()
	var loop := false
	## Columns whose points push the ground mesh down (exclude the apron edge).
	var core_from := 0
	var core_to := 0

	## Rows cover stations first .. first + row_count - 1 of `p` (row_count < 0:
	## the whole path; a closed path gets one extra row that repeats row 0).
	func _init(p: TrackPath, columns: int, ribbon_name := "Ribbon", first := 0, row_count := -1) -> void:
		path = p
		name = ribbon_name
		cols = columns
		i0 = first
		loop = p.closed and row_count < 0
		rows = row_count if row_count >= 0 else (p.n + 1 if p.closed else p.n)
		u.resize(rows * cols)
		h.resize(rows * cols)
		surf.resize(rows * (cols - 1))
		surf.fill(255)
		tint.resize(rows * (cols - 1))
		tint.fill(Color(0, 0, 0, 0))
		core_to = cols - 1

	func station(k: int) -> int:
		return path.wrap_i(i0 + k)

	## Lateral offset (m, + = right) and absolute height of column j in row k.
	## Offsets are clamped so a column can never cross the corner's centre.
	func set_col(k: int, j: int, lateral: float, height: float) -> void:
		lateral = clamped(k, lateral)
		u[k * cols + j] = lateral
		h[k * cols + j] = height

	func clamped(k: int, lateral: float) -> float:
		var c := path.curv[station(k)]
		return 0.8 / c if c * lateral > 0.8 else lateral

	func set_band(k: int, j: int, surface: int, color := Color(0, 0, 0, 0)) -> void:
		surf[k * (cols - 1) + j] = surface
		tint[k * (cols - 1) + j] = color

	func vertex(k: int, j: int) -> Vector3:
		var st := station(k)
		var c := path.pos[st]
		var r := path.right[st]
		var uu := u[k * cols + j]
		return Vector3(c.x + r.x * uu, h[k * cols + j], c.z + r.y * uu)

	## Fractional row of a fractional station index, or -1 outside the ribbon.
	func row_of(sf: float) -> float:
		var kf := sf - i0
		if path.closed:
			kf = fposmod(kf, float(path.n))
		if kf < 0.0 or kf > rows - 1:
			return -1.0
		return kf

	func _row_sample(k: int, lateral: float) -> Vector2:   # (height, band)
		var base := k * cols
		if lateral <= u[base]:
			return Vector2(h[base], 0)
		for j in cols - 1:
			var a := u[base + j]
			var b := u[base + j + 1]
			if lateral <= b:
				var f := 0.0 if b - a < 1e-5 else (lateral - a) / (b - a)
				return Vector2(lerpf(h[base + j], h[base + j + 1], f), j)
		return Vector2(h[base + cols - 1], cols - 2)

	## Surface height at (fractional station index, lateral offset); NAN outside.
	func height_at(sf: float, lateral: float) -> float:
		var kf := row_of(sf)
		if kf < 0.0:
			return NAN
		var k := mini(int(kf), rows - 2)
		var f := kf - k
		return lerpf(_row_sample(k, lateral).x, _row_sample(k + 1, lateral).x, f)

	func surface_at(sf: float, lateral: float) -> int:
		var kf := row_of(sf)
		if kf < 0.0:
			return 255
		var k := mini(int(kf), rows - 2)
		return surf[k * (cols - 1) + int(_row_sample(k, lateral).y)]

	## Point on the surface at arc length s, lateral offset, plus a lift.
	func surface_point(s: float, lateral: float, lift := 0.0) -> Vector3:
		var p := path.point(s, lateral)
		var y := height_at(path.wrap_s(s) / path.ds, lateral)
		p.y = (0.0 if is_nan(y) else y) + lift
		return p

	func half_extent(k: int) -> Vector2:
		return Vector2(u[k * cols], u[k * cols + cols - 1])


func _init(parent_root: Node3D) -> void:
	root = parent_root
	tris_by_surface.resize(10)
	_noise.seed = 1337
	_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX
	_noise.frequency = 0.09
	_noise.fractal_octaves = 3
	var detail := FastNoiseLite.new()
	detail.seed = 7
	detail.frequency = 0.06
	detail.fractal_octaves = 4
	var img := detail.get_seamless_image(128, 128)
	img.convert(Image.FORMAT_RGB8)
	for y in 128:
		for x in 128:
			var v := 0.80 + 0.20 * img.get_pixel(x, y).r
			img.set_pixel(x, y, Color(v, v, v))
	img.generate_mipmaps()
	var tex := ImageTexture.create_from_image(img)
	_mat_rough = StandardMaterial3D.new()
	_mat_rough.vertex_color_use_as_albedo = true
	_mat_rough.vertex_color_is_srgb = true
	_mat_rough.albedo_texture = tex
	_mat_rough.uv1_triplanar = true
	_mat_rough.uv1_world_triplanar = true
	_mat_rough.uv1_scale = Vector3(0.22, 0.22, 0.22)
	_mat_rough.roughness = 0.93
	_mat_rough.metallic_specular = 0.25
	_mat_rough.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS_ANISOTROPIC
	_mat_paint = StandardMaterial3D.new()
	_mat_paint.vertex_color_use_as_albedo = true
	_mat_paint.vertex_color_is_srgb = true
	_mat_paint.roughness = 0.5
	_mat_paint.metallic_specular = 0.4
	_mat_prop = StandardMaterial3D.new()
	_mat_prop.vertex_color_use_as_albedo = true
	_mat_prop.vertex_color_is_srgb = true
	_mat_prop.roughness = 0.8
	_ov = {"v": PackedVector3Array(), "n": PackedVector3Array(), "c": PackedColorArray(), "f": {}}


# ---------------------------------------------------------------- helpers ---

## Lateral columns of a banked / bermed cross-section, measured from the
## inside edge outwards: `n_cols` points over an arc length `arc`, the bank
## angle rising from beta0 to beta1 (rad) with exponent `power`.
## Returns [offsets (m from the inside edge), heights (m above it)].
static func bank_profile(n_cols: int, arc: float, beta0: float, beta1: float, power := 1.3) -> Array:
	var us := PackedFloat32Array()
	var hs := PackedFloat32Array()
	us.resize(n_cols)
	hs.resize(n_cols)
	var x := 0.0
	var y := 0.0
	us[0] = 0.0
	hs[0] = 0.0
	var sub := 4
	for j in range(1, n_cols):
		for q in sub:
			var a := (float(j - 1) + (q + 0.5) / sub) / float(n_cols - 1)
			var beta := beta0 + (beta1 - beta0) * pow(a, power)
			var da := arc / float(n_cols - 1) / sub
			x += cos(beta) * da
			y += sin(beta) * da
		us[j] = x
		hs[j] = y
	return [us, hs]


## 1 for u inside [u0, u1], fading to 0 over `blend` outside it.
static func lane_mask(lateral: float, u0: float, u1: float, blend: float) -> float:
	if lateral < u0:
		return 1.0 - smoothstep(0.0, blend, u0 - lateral)
	if lateral > u1:
		return 1.0 - smoothstep(0.0, blend, lateral - u1)
	return 1.0


func noise_at(x: float, z: float) -> float:
	return _noise.get_noise_2d(x, z)


func _tinted(c: Color, amount: float, nv: float) -> Color:
	var k := 1.0 + amount * nv
	return Color(c.r * k, c.g * k, c.b * k, 1.0)


func _new_body(body_name: String, surface: int) -> StaticBody3D:
	var body := StaticBody3D.new()
	body.name = body_name
	body.collision_layer = LAYER_WORLD
	body.collision_mask = 0
	body.set_meta(&"surface", surface)
	root.add_child(body)
	stats.colliders += 1
	return body


func _add_trimesh(body_name: String, surface: int, faces: PackedVector3Array) -> void:
	if faces.is_empty():
		return
	var body := _new_body(body_name, surface)
	var shape := ConcavePolygonShape3D.new()
	shape.backface_collision = false
	shape.set_faces(faces)
	var col := CollisionShape3D.new()
	col.shape = shape
	body.add_child(col)
	stats.collision_tris += faces.size() / 3


func _add_mesh(mesh_name: String, arrays_by_mat: Array, cast_shadow := true) -> void:
	var mesh := ArrayMesh.new()
	var mats: Array[Material] = [_mat_rough, _mat_paint]
	for m in arrays_by_mat.size():
		var a: Array = arrays_by_mat[m]
		if (a[0] as PackedVector3Array).is_empty():
			continue
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = a[0]
		arr[Mesh.ARRAY_NORMAL] = a[1]
		arr[Mesh.ARRAY_COLOR] = a[2]
		arr[Mesh.ARRAY_TEX_UV] = a[3]
		arr[Mesh.ARRAY_INDEX] = a[4]
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		mesh.surface_set_material(mesh.get_surface_count() - 1, mats[m])
		stats.tris += (a[4] as PackedInt32Array).size() / 3
	if mesh.get_surface_count() == 0:
		return
	var mi := MeshInstance3D.new()
	mi.name = mesh_name
	mi.mesh = mesh
	if not cast_shadow:
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	root.add_child(mi)
	stats.meshes += 1


# ---------------------------------------------------------------- ribbons ---

func build_ribbon(rb: Ribbon) -> void:
	ribbons.append(rb)
	var rows := rb.rows
	var cols := rb.cols
	if rb.loop:
		for j in cols:
			rb.u[(rows - 1) * cols + j] = rb.u[j]
			rb.h[(rows - 1) * cols + j] = rb.h[j]
	var pts := PackedVector3Array()
	pts.resize(rows * cols)
	var nz := PackedFloat32Array()
	nz.resize(rows * cols)
	for k in rows:
		for j in cols:
			var p := rb.vertex(k, j)
			pts[k * cols + j] = p
			nz[k * cols + j] = _noise.get_noise_2d(p.x, p.z)
	var ds := rb.path.ds
	var k0 := 0
	var chunk := 0
	while k0 < rows - 1:
		var k1 := mini(k0 + chunk_rows, rows - 1)
		var mats := [_new_arrays(), _new_arrays()]
		var faces := {}
		for k in range(k0, k1):
			var kp := k - 1
			var kn := k + 2
			if kp < 0:
				kp = rows - 2 if rb.loop else 0
			if kn > rows - 1:
				kn = 1 if rb.loop else rows - 1
			for j in cols - 1:
				var s := rb.surf[k * (cols - 1) + j]
				if s == HOLE:
					continue
				var ia := k * cols + j
				var ib := ia + 1
				var id := ia + cols
				var ic := id + 1
				var a := pts[ia]
				var b := pts[ib]
				var c := pts[ic]
				var d := pts[id]
				var ok1 := (c - a).cross(d - a).length_squared() > 1e-9
				var ok2 := (b - a).cross(c - a).length_squared() > 1e-9
				if not ok1 and not ok2:
					stats.degenerate_skipped += 1
					continue
				var m: Array = mats[1 if s == PAINT else 0]
				var vv: PackedVector3Array = m[0]
				var base := vv.size()
				var col := rb.tint[k * (cols - 1) + j]
				if col.a <= 0.0:
					col = palette[s]
				var amt := shade[s]
				# lateral tangents of this band at the two rows
				var w0 := b - a
				var w1 := c - d
				if w0.length_squared() < 1e-8:
					w0 = w1
				if w1.length_squared() < 1e-8:
					w1 = w0
				var n_a := w0.cross(d - pts[kp * cols + j]).normalized()
				var n_b := w0.cross(c - pts[kp * cols + j + 1]).normalized()
				var n_c := w1.cross(pts[kn * cols + j + 1] - b).normalized()
				var n_d := w1.cross(pts[kn * cols + j] - a).normalized()
				m[0].append(a); m[0].append(b); m[0].append(c); m[0].append(d)
				m[1].append(n_a); m[1].append(n_b); m[1].append(n_c); m[1].append(n_d)
				m[2].append(_tinted(col, amt, nz[ia])); m[2].append(_tinted(col, amt, nz[ib]))
				m[2].append(_tinted(col, amt, nz[ic])); m[2].append(_tinted(col, amt, nz[id]))
				var v0 := (rb.i0 + k) * ds * 0.25
				var v1 := v0 + ds * 0.25
				m[3].append(Vector2(rb.u[ia] * 0.25, v0)); m[3].append(Vector2(rb.u[ib] * 0.25, v0))
				m[3].append(Vector2(rb.u[ic] * 0.25, v1)); m[3].append(Vector2(rb.u[id] * 0.25, v1))
				if not faces.has(s):
					faces[s] = PackedVector3Array()
				var f: PackedVector3Array = faces[s]
				if ok1:
					m[4].append(base); m[4].append(base + 3); m[4].append(base + 2)
					f.append(a); f.append(d); f.append(c)
					tris_by_surface[s] += 1
				if ok2:
					m[4].append(base); m[4].append(base + 2); m[4].append(base + 1)
					f.append(a); f.append(c); f.append(b)
					tris_by_surface[s] += 1
				faces[s] = f
		_add_mesh("%s_mesh_%d" % [rb.name, chunk], mats)
		var keys := faces.keys()
		keys.sort()
		for s: int in keys:
			_add_trimesh("%s_col_%d_s%d" % [rb.name, chunk, s], s, faces[s])
		k0 = k1
		chunk += 1


func _new_arrays() -> Array:
	return [PackedVector3Array(), PackedVector3Array(), PackedColorArray(), PackedVector2Array(), PackedInt32Array()]


# ----------------------------------------------------------------- ground ---

## Grid of `cell` metres over `rect` (x, z) following terrain(x, z) - sink.
## Wherever an already-built ribbon lies over a cell, the cell's corners are
## pushed `drop` below the ribbon so the ground can never poke through it.
## Ribbons should end in an apron whose outer edge sits at terrain - 0.02 at
## least two cell diagonals outside their core columns.
func build_ground(rect: Rect2, cell: float, terrain: Callable, surface := GRASS, drop := 0.4, sink := 0.12) -> void:
	var nx := int(ceil(rect.size.x / cell))
	var nzc := int(ceil(rect.size.y / cell))
	var w := nx + 1
	var heights := PackedFloat32Array()
	heights.resize(w * (nzc + 1))
	for iz in nzc + 1:
		for ix in w:
			heights[iz * w + ix] = terrain.call(rect.position.x + ix * cell, rect.position.y + iz * cell) - sink
	for rb in ribbons:
		var stride := maxi(1, int(cell * 0.4 / rb.path.ds))
		var k := 0
		while k < rb.rows:
			for j in range(rb.core_from, rb.core_to):
				var a := rb.vertex(k, j)
				var b := rb.vertex(k, j + 1)
				var steps := maxi(1, int(ceil(a.distance_to(b) / (cell * 0.5))))
				for q in steps + 1:
					var p := a.lerp(b, float(q) / steps)
					var cx := int(floor((p.x - rect.position.x) / cell))
					var cz := int(floor((p.z - rect.position.y) / cell))
					if cx < 0 or cz < 0 or cx >= nx or cz >= nzc:
						continue
					var low := p.y - drop
					for o: int in [cz * w + cx, cz * w + cx + 1, (cz + 1) * w + cx, (cz + 1) * w + cx + 1]:
						if heights[o] > low:
							heights[o] = low
			k += stride
	_ground = {"rect": rect, "cell": cell, "nx": nx, "nz": nzc, "h": heights}
	_ground_terrain = terrain
	var col := palette[surface]
	var amt := shade[surface]
	var faces := PackedVector3Array()
	const TILE := 40
	var tz := 0
	while tz < nzc:
		var tx := 0
		while tx < nx:
			var arr := _new_arrays()
			var x1 := mini(tx + TILE, nx)
			var z1 := mini(tz + TILE, nzc)
			var tw := x1 - tx + 1
			for iz in range(tz, z1 + 1):
				for ix in range(tx, x1 + 1):
					var hx0 := heights[iz * w + maxi(ix - 1, 0)]
					var hx1 := heights[iz * w + mini(ix + 1, nx)]
					var hz0 := heights[maxi(iz - 1, 0) * w + ix]
					var hz1 := heights[mini(iz + 1, nzc) * w + ix]
					var p := Vector3(rect.position.x + ix * cell, heights[iz * w + ix], rect.position.y + iz * cell)
					arr[0].append(p)
					arr[1].append(Vector3(hx0 - hx1, 2.0 * cell, hz0 - hz1).normalized())
					arr[2].append(_tinted(col, amt, _noise.get_noise_2d(p.x, p.z)))
					arr[3].append(Vector2(p.x, p.z) * 0.25)
			for iz in range(tz, z1):
				for ix in range(tx, x1):
					var i00 := (iz - tz) * tw + (ix - tx)
					var i10 := i00 + 1
					var i01 := i00 + tw
					var i11 := i01 + 1
					# (x right, z towards the viewer): clockwise from above
					arr[4].append(i00); arr[4].append(i10); arr[4].append(i11)
					arr[4].append(i00); arr[4].append(i11); arr[4].append(i01)
					var v: PackedVector3Array = arr[0]
					faces.append(v[i00]); faces.append(v[i10]); faces.append(v[i11])
					faces.append(v[i00]); faces.append(v[i11]); faces.append(v[i01])
			_add_mesh("Ground_%d_%d" % [tx / TILE, tz / TILE], [arr, _new_arrays()], false)
			tx += TILE
		tz += TILE
	tris_by_surface[surface] += faces.size() / 3
	_add_trimesh("Ground_col", surface, faces)


## Height of the built ground mesh at (x, z) (bilinear); terrain outside it.
func ground_height(x: float, z: float) -> float:
	if _ground.is_empty():
		return 0.0
	var rect: Rect2 = _ground.rect
	var cell: float = _ground.cell
	var fx := (x - rect.position.x) / cell
	var fz := (z - rect.position.y) / cell
	var nx: int = _ground.nx
	var nzc: int = _ground.nz
	if fx < 0.0 or fz < 0.0 or fx >= nx or fz >= nzc:
		return _ground_terrain.call(x, z) if _ground_terrain.is_valid() else 0.0
	var ix := int(fx)
	var iz := int(fz)
	var h: PackedFloat32Array = _ground.h
	var w := nx + 1
	var a := lerpf(h[iz * w + ix], h[iz * w + ix + 1], fx - ix)
	var b := lerpf(h[(iz + 1) * w + ix], h[(iz + 1) * w + ix + 1], fx - ix)
	return lerpf(a, b, fz - iz)


# --------------------------------------------------------------- overlays ---

## Painted strip lying on a ribbon between arc lengths s0..s1 and lateral
## offsets u0..u1, `lift` above it. PaintMetal by default (its own collider).
func add_strip(rb: Ribbon, s0: float, s1: float, u0: float, u1: float, color: Color, surface := PAINT, lift := 0.012, step := 0.5) -> void:
	var count := maxi(1, int(ceil((s1 - s0) / step)))
	var lat := maxi(1, int(ceil(absf(u1 - u0) / 2.5)))
	var v: PackedVector3Array = _ov.v
	var nn: PackedVector3Array = _ov.n
	var cc: PackedColorArray = _ov.c
	if not _ov.f.has(surface):
		_ov.f[surface] = PackedVector3Array()
	var f: PackedVector3Array = _ov.f[surface]
	for i in count:
		var sa := lerpf(s0, s1, float(i) / count)
		var sb := lerpf(s0, s1, float(i + 1) / count)
		for q in lat:
			var ua := lerpf(u0, u1, float(q) / lat)
			var ub := lerpf(u0, u1, float(q + 1) / lat)
			var a := rb.surface_point(sa, ua, lift)
			var b := rb.surface_point(sa, ub, lift)
			var c := rb.surface_point(sb, ub, lift)
			var d := rb.surface_point(sb, ua, lift)
			var nrm := (b - a).cross(d - a).normalized()
			for tri: Array in [[a, d, c], [a, c, b]]:
				for p: Vector3 in tri:
					v.append(p)
					nn.append(nrm)
					cc.append(color)
					f.append(p)
	_ov.f[surface] = f


## Chequered band across the track (start / finish line).
func add_chequer(rb: Ribbon, s: float, u0: float, u1: float, length := 1.0, square := 0.5) -> void:
	var nu := int(round((u1 - u0) / square))
	var ns := maxi(1, int(round(length / square)))
	for i in ns:
		for q in nu:
			var col := Color(0.92, 0.92, 0.9) if (i + q) % 2 == 0 else Color(0.06, 0.06, 0.07)
			add_strip(rb, s + i * square, s + (i + 1) * square, u0 + q * square, u0 + (q + 1) * square, col)


# ------------------------------------------------------------------ props ---

func _prop_collider() -> StaticBody3D:
	if _prop_body == null:
		_prop_body = _new_body("Props_col", WOOD)
	return _prop_body


## Box prop (one MultiMesh for all of them). `xf` origin = box centre.
func add_box(xf: Transform3D, size: Vector3, color: Color, collide := false) -> void:
	_boxes.append([xf * Transform3D(Basis.from_scale(size), Vector3.ZERO), color])
	if collide:
		var shape := BoxShape3D.new()
		shape.size = size
		var col := CollisionShape3D.new()
		col.shape = shape
		col.transform = xf
		_prop_collider().add_child(col)


func add_cylinder(xf: Transform3D, radius: float, height: float, color: Color) -> void:
	_cyls.append([xf * Transform3D(Basis.from_scale(Vector3(radius * 2.0, height, radius * 2.0)), Vector3.ZERO), color])


## Stacked-tyre barrier along a ribbon edge between s0 and s1 at offset u.
func add_tyre_wall(rb: Ribbon, s0: float, s1: float, lateral: float, spacing := 0.7) -> void:
	var count := maxi(1, int((s1 - s0) / spacing))
	for i in count + 1:
		var s := s0 + (s1 - s0) * i / float(count)
		var p := rb.surface_point(s, lateral)
		p.y = minf(p.y, _edge_ground(rb, s, lateral))
		var col := Color(0.07, 0.07, 0.08) if i % 6 != 0 else Color(0.85, 0.85, 0.82)
		add_cylinder(Transform3D(Basis.IDENTITY, p + Vector3.UP * 0.4), 0.33, 0.8, col)
	var seg := 2.4
	var segs := maxi(1, int(ceil((s1 - s0) / seg)))
	for i in segs:
		var s := s0 + (s1 - s0) * (i + 0.5) / float(segs)
		var xf := rb.path.frame(s, lateral)
		xf.origin.y = _edge_ground(rb, s, lateral) + 0.4
		var shape := BoxShape3D.new()
		shape.size = Vector3(0.66, 0.8, (s1 - s0) / segs + 0.1)
		var col := CollisionShape3D.new()
		col.shape = shape
		col.transform = xf
		_prop_collider().add_child(col)


func _edge_ground(rb: Ribbon, s: float, lateral: float) -> float:
	var y := rb.height_at(rb.path.wrap_s(s) / rb.path.ds, lateral)
	if is_nan(y):
		var p := rb.path.point(s, lateral)
		return ground_height(p.x, p.z)
	return y


## Row of hay bales along a ribbon edge (box colliders).
func add_hay_bales(rb: Ribbon, s0: float, s1: float, lateral: float, spacing := 1.25) -> void:
	var count := maxi(1, int((s1 - s0) / spacing))
	for i in count + 1:
		var s := s0 + (s1 - s0) * i / float(count)
		var xf := rb.path.frame(s, lateral)
		xf.origin.y = _edge_ground(rb, s, lateral) + 0.24
		add_box(xf, Vector3(0.5, 0.48, 1.1), Color(0.80, 0.68, 0.32), true)


## Post-and-rail fence (visual only).
func add_fence(rb: Ribbon, s0: float, s1: float, lateral: float, height := 1.1, color := Color(0.85, 0.85, 0.85), spacing := 3.0) -> void:
	var count := maxi(1, int(ceil((s1 - s0) / spacing)))
	var prev := Vector3.ZERO
	for i in count + 1:
		var s := s0 + (s1 - s0) * i / float(count)
		var p := rb.path.point(s, lateral)
		p.y = _edge_ground(rb, s, lateral)
		add_box(Transform3D(Basis.IDENTITY, p + Vector3.UP * height * 0.5), Vector3(0.07, height, 0.07), color)
		if i > 0:
			var mid := (p + prev) * 0.5
			var dir := p - prev
			if dir.length() > 0.05:
				var basis := Basis.looking_at(dir.normalized(), Vector3.UP)
				for frac: float in [0.55, 0.95]:
					add_box(Transform3D(basis, mid + Vector3.UP * height * frac), Vector3(0.04, 0.06, dir.length()), color)
		prev = p


## Start / finish gantry spanning the track at s.
func add_gantry(rb: Ribbon, s: float, u0: float, u1: float, color := Color(0.12, 0.12, 0.14), height := 5.0) -> void:
	var xf := rb.path.frame(s)
	for lateral: float in [u0, u1]:
		var p := rb.surface_point(s, lateral)
		add_box(Transform3D(xf.basis, p + Vector3.UP * height * 0.5), Vector3(0.35, height, 0.35), color, true)
	var a := rb.surface_point(s, u0)
	var b := rb.surface_point(s, u1)
	var mid := (a + b) * 0.5
	mid.y = maxf(a.y, b.y) + height
	add_box(Transform3D(xf.basis, mid), Vector3(absf(u1 - u0) + 0.6, 0.7, 0.5), color)
	add_box(Transform3D(xf.basis, mid + xf.basis.z * 0.26), Vector3(absf(u1 - u0) * 0.6, 0.45, 0.03), Color(0.9, 0.9, 0.9))


func add_flag_pole(p: Vector3, color: Color, height := 5.0) -> void:
	add_box(Transform3D(Basis.IDENTITY, p + Vector3.UP * height * 0.5), Vector3(0.06, height, 0.06), Color(0.8, 0.8, 0.8))
	add_box(Transform3D(Basis.IDENTITY, p + Vector3(0.48, height - 0.35, 0.0)), Vector3(0.9, 0.55, 0.02), color)


## Marshal post: a small hut with a box collider; recorded for VenueInfo.
func add_marshal_post(xf: Transform3D) -> void:
	add_box(xf * Transform3D(Basis.IDENTITY, Vector3(0, 0.15, 0)), Vector3(1.8, 0.3, 1.8), Color(0.45, 0.45, 0.45), true)
	add_box(xf * Transform3D(Basis.IDENTITY, Vector3(0, 0.85, 0.8)), Vector3(1.8, 1.1, 0.08), Color(0.95, 0.45, 0.05), true)
	add_box(xf * Transform3D(Basis.IDENTITY, Vector3(0, 2.4, 0)), Vector3(2.0, 0.08, 2.0), Color(0.9, 0.9, 0.9))
	for sx: float in [-0.85, 0.85]:
		for sz: float in [-0.85, 0.85]:
			add_box(xf * Transform3D(Basis.IDENTITY, Vector3(sx, 1.3, sz)), Vector3(0.07, 2.2, 0.07), Color(0.3, 0.3, 0.3))
	marshal_posts.append(xf)


## Spectator area: a polygon on the ground (recorded for the pedestrian
## system) drawn as a pale pad.
func add_spectator_zone(polygon: PackedVector3Array, color := Color(0.55, 0.52, 0.42)) -> void:
	spectator_zones.append(polygon)
	var v: PackedVector3Array = _ov.v
	var nn: PackedVector3Array = _ov.n
	var cc: PackedColorArray = _ov.c
	for i in range(1, polygon.size() - 1):
		var tri := [polygon[0], polygon[i], polygon[i + 1]]
		var nrm: Vector3 = (tri[2] - tri[0]).cross(tri[1] - tri[0])
		if nrm.y < 0.0:
			tri = [polygon[0], polygon[i + 1], polygon[i]]
		for p: Vector3 in tri:
			v.append(p + Vector3.UP * 0.05)
			nn.append(Vector3.UP)
			cc.append(color)


## Rectangular spectator zone beside a ribbon: s0..s1, lateral u0..u1.
func add_spectator_strip(rb: Ribbon, s0: float, s1: float, u0: float, u1: float) -> void:
	var poly := PackedVector3Array()
	var count := maxi(1, int(ceil((s1 - s0) / 6.0)))
	for i in count + 1:
		var s := lerpf(s0, s1, float(i) / count)
		var p := rb.path.point(s, u0)
		p.y = ground_height(p.x, p.z)
		poly.append(p)
	for i in count + 1:
		var s := lerpf(s1, s0, float(i) / count)
		var p := rb.path.point(s, u1)
		p.y = ground_height(p.x, p.z)
		poly.append(p)
	# a strip along a curve is not convex: store it whole, draw it as quads
	spectator_zones.append(poly)
	var v: PackedVector3Array = _ov.v
	var nn: PackedVector3Array = _ov.n
	var cc: PackedColorArray = _ov.c
	var m := count + 1
	for i in count:
		var a := poly[i]
		var b := poly[i + 1]
		var c := poly[2 * m - 2 - i]
		var d := poly[2 * m - 1 - i]
		for tri: Array in [[a, b, c], [a, c, d]]:
			var t0: Vector3 = tri[0]
			var t1: Vector3 = tri[1]
			var t2: Vector3 = tri[2]
			if (t2 - t0).cross(t1 - t0).y < 0.0:
				var tmp := t1
				t1 = t2
				t2 = tmp
			for p: Vector3 in [t0, t1, t2]:
				v.append(p + Vector3.UP * 0.2)
				nn.append(Vector3.UP)
				cc.append(Color(0.55, 0.52, 0.42))


func add_label(text: String, p: Vector3, font_size := 96) -> void:
	var label := Label3D.new()
	label.text = text
	label.position = p
	label.font_size = font_size
	label.pixel_size = 0.01
	label.outline_size = font_size / 6
	label.billboard = BaseMaterial3D.BILLBOARD_FIXED_Y
	label.outline_modulate = Color(0, 0, 0, 0.9)
	root.add_child(label)


# ----------------------------------------------------------------- finish ---

## Flush overlays and props. Call once, after the last ribbon / ground.
func finish() -> void:
	var v: PackedVector3Array = _ov.v
	if not v.is_empty():
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = v
		arr[Mesh.ARRAY_NORMAL] = _ov.n
		arr[Mesh.ARRAY_COLOR] = _ov.c
		var mesh := ArrayMesh.new()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		mesh.surface_set_material(0, _mat_paint)
		var mi := MeshInstance3D.new()
		mi.name = "Overlay_mesh"
		mi.mesh = mesh
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		root.add_child(mi)
		stats.tris += v.size() / 3
		stats.meshes += 1
		var keys: Array = _ov.f.keys()
		keys.sort()
		for s: int in keys:
			tris_by_surface[s] += (_ov.f[s] as PackedVector3Array).size() / 3
			_add_trimesh("Overlay_col_s%d" % s, s, _ov.f[s])
	_flush_multimesh("PropBoxes", _boxes, BoxMesh.new())
	var cyl := CylinderMesh.new()
	cyl.top_radius = 0.5
	cyl.bottom_radius = 0.5
	cyl.height = 1.0
	cyl.radial_segments = 8
	cyl.rings = 1
	_flush_multimesh("PropCylinders", _cyls, cyl)


func _flush_multimesh(node_name: String, items: Array, mesh: Mesh) -> void:
	if items.is_empty():
		return
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = mesh
	mm.instance_count = items.size()
	for i in items.size():
		mm.set_instance_transform(i, items[i][0])
		mm.set_instance_color(i, items[i][1])
	var node := MultiMeshInstance3D.new()
	node.name = node_name
	node.multimesh = mm
	node.material_override = _mat_prop
	root.add_child(node)
	stats.prop_instances += items.size()
	stats.tris += items.size() * (12 if mesh is BoxMesh else 32)
	stats.meshes += 1

class_name TrafficCarMesh
extends RefCounted
## Procedural low-poly traffic cars: what traffic looks like when the user's
## car models are not installed (fresh clone). Five generic body styles built
## from a side profile (bumpers, bonnet, wheel arches, deck) extruded across the
## width with chamfered edges, a tapered glasshouse, window, light and grille
## panels, and four wheels.
##
## * 300 - 330 triangles per body, 60 per wheel: 540 - 570 per car, one surface.
## * ONE shared material for every car of every style (`material()`). Parts
##   are told apart by a per-vertex class in UV.x; the paint colour is per
##   instance: the `paint` instance uniform on a MeshInstance3D, or the
##   instance colour of a MultiMesh. Lights: the `lights` instance uniform or
##   INSTANCE_CUSTOM.xy. No per-car material, so cars batch.
## * Same frame as the processed models: -Z forward, y = 0 ground, origin
##   under the middle of the wheelbase, metres.
##
## As separate nodes with turning wheels (what TrafficCarVisual needs):
##
##     var built := TrafficCarMesh.build_into(self, info, paint)
##     # built.body: MeshInstance3D, built.wheels: Array[Node3D] (FL FR RL RR),
##     # built.wheel_rest: Array[Basis], built.front: Array[bool], built.style
##     TrafficCarMesh.set_lights(built.body, headlights_on, braking)
##
## As one mesh for a MultiMesh (far traffic, parked cars):
##
##     mm.mesh = TrafficCarMesh.combined_mesh(info, TrafficCarMesh.SUV)
##     mmi.material_override = TrafficCarMesh.material()
##     mm.set_instance_color(i, paint)
##
## `info` is a TrafficModels.get_model() dictionary (length, width, height,
## wheelbase, track, wheel_radius, kind) or `default_info(style)`.

enum { SEDAN, HATCH, SUV, UTE, VAN, STYLE_COUNT }
const STYLE_NAMES: PackedStringArray = ["sedan", "hatch", "suv", "ute", "van"]

## Vertex classes (UV.x = (class + 0.5) / 8).
enum { C_PAINT, C_GLASS, C_HEAD, C_TAIL, C_TRIM, C_TYRE, C_RIM, C_RIM_DARK }

const WHEEL_SEGMENTS := 10
const WHEEL_WIDTH := 0.22

const SHADER_CODE := "shader_type spatial;
// Procedural traffic car (TrafficCarMesh): UV.x = part class, paint per instance.
render_mode cull_back;

instance uniform vec4 paint : source_color = vec4(1.0, 1.0, 1.0, 1.0);
// x: headlights 0..1, y: tail light energy 0..1 (1 = braking)
instance uniform vec2 lights = vec2(0.0, 0.0);

varying vec3 v_albedo;
varying vec3 v_pbr;        // roughness, metallic, specular
varying vec3 v_emission;

void vertex() {
	int cls = int(UV.x * 8.0);
	vec2 lit = max(lights, INSTANCE_CUSTOM.xy);
	vec3 col = paint.rgb * COLOR.rgb;        // COLOR carries the MultiMesh instance colour
	vec3 pbr = vec3(0.36, 0.35, 0.5);
	vec3 em = vec3(0.0);
	if (cls == 1) {
		col = vec3(0.045, 0.055, 0.07); pbr = vec3(0.08, 0.0, 0.7);
	} else if (cls == 2) {
		col = vec3(0.86, 0.87, 0.85); pbr = vec3(0.25, 0.0, 0.6);
		em = vec3(1.0, 0.96, 0.86) * 3.0 * lit.x;
	} else if (cls == 3) {
		col = vec3(0.42, 0.02, 0.02); pbr = vec3(0.3, 0.0, 0.5);
		em = vec3(1.0, 0.05, 0.03) * 4.0 * lit.y;
	} else if (cls == 4) {
		col = vec3(0.035, 0.035, 0.04); pbr = vec3(0.75, 0.0, 0.3);
	} else if (cls == 5) {
		col = vec3(0.028, 0.028, 0.03); pbr = vec3(0.9, 0.0, 0.2);
	} else if (cls == 6) {
		col = vec3(0.56, 0.57, 0.6); pbr = vec3(0.35, 0.8, 0.5);
	} else if (cls == 7) {
		col = vec3(0.10, 0.10, 0.11); pbr = vec3(0.5, 0.5, 0.4);
	}
	v_albedo = col;
	v_pbr = pbr;
	v_emission = em;
}

void fragment() {
	ALBEDO = v_albedo;
	ROUGHNESS = v_pbr.x;
	METALLIC = v_pbr.y;
	SPECULAR = v_pbr.z;
	EMISSION = v_emission;
}
"

static var _material: ShaderMaterial
static var _cache: Dictionary = {}

# Mesh being assembled: flat triangle soup, normals smoothed in _commit().
var _v := PackedVector3Array()
var _cls := PackedInt32Array()


## The one material every procedural car and wheel uses.
static func material() -> ShaderMaterial:
	if _material == null:
		var shader := Shader.new()
		shader.code = SHADER_CODE
		_material = ShaderMaterial.new()
		_material.shader = shader
	return _material


## Drops the cached meshes and the shared material (tests; map unload).
static func clear_cache() -> void:
	_cache.clear()
	_material = null


## Body style for a registry model: its `kind`, with some sedans drawn as
## hatchbacks and some SUVs as vans (picked from the paint so every client
## agrees) for variety when only three ids exist.
static func style_for(info: Dictionary, paint: Color = Color(0, 0, 0, 0)) -> int:
	var alt := paint.a > 0.0 and (int(paint.r8) + int(paint.g8) * 3 + int(paint.b8) * 5) % 3 == 0
	match String(info.get("kind", "sedan")):
		"hatch":
			return HATCH
		"suv", "wagon":
			return VAN if alt else SUV
		"ute":
			return UTE
		"van":
			return VAN
	return HATCH if alt else SEDAN


## Typical dimensions of a style (same keys as TrafficModels.get_model()).
static func default_info(style: int) -> Dictionary:
	match style:
		HATCH:
			return {"kind": "hatch", "length": 4.25, "width": 1.79, "height": 1.46, "wheelbase": 2.62, "track": 1.54, "wheel_radius": 0.32}
		SUV:
			return {"kind": "suv", "length": 4.82, "width": 1.90, "height": 1.78, "wheelbase": 2.81, "track": 1.64, "wheel_radius": 0.38}
		UTE:
			return {"kind": "ute", "length": 5.05, "width": 1.91, "height": 1.79, "wheelbase": 3.04, "track": 1.65, "wheel_radius": 0.38}
		VAN:
			return {"kind": "van", "length": 5.2, "width": 1.95, "height": 2.0, "wheelbase": 3.2, "track": 1.68, "wheel_radius": 0.36}
	return {"kind": "sedan", "length": 4.71, "width": 1.83, "height": 1.44, "wheelbase": 2.72, "track": 1.56, "wheel_radius": 0.33}


## Body without wheels (cached per style + dimensions).
static func body_mesh(info: Dictionary, style: int) -> ArrayMesh:
	var key := "b%d|%s" % [style, _dims_key(info)]
	var mesh: ArrayMesh = _cache.get(key)
	if mesh == null:
		var b := TrafficCarMesh.new()
		b._body(info, style)
		mesh = b._commit()
		_cache[key] = mesh
	return mesh


## One wheel, axle along X through the origin, outer face towards -X (`left`)
## or +X. 60 triangles.
static func wheel_mesh(radius: float, width: float = WHEEL_WIDTH, left: bool = true) -> ArrayMesh:
	var key := "w%.3f|%.3f|%d" % [radius, width, int(left)]
	var mesh: ArrayMesh = _cache.get(key)
	if mesh == null:
		var b := TrafficCarMesh.new()
		b._wheel(Vector3.ZERO, radius, width, -1.0 if left else 1.0)
		mesh = b._commit()
		_cache[key] = mesh
	return mesh


## Body and four wheels in one mesh (MultiMesh use: wheels do not turn).
static func combined_mesh(info: Dictionary, style: int) -> ArrayMesh:
	var key := "c%d|%s" % [style, _dims_key(info)]
	var mesh: ArrayMesh = _cache.get(key)
	if mesh == null:
		var b := TrafficCarMesh.new()
		b._body(info, style)
		for spot: Array in wheel_spots(info, style):
			b._wheel(spot[0], float(info.wheel_radius), WHEEL_WIDTH, signf((spot[0] as Vector3).x))
		mesh = b._commit()
		_cache[key] = mesh
	return mesh


## [[position, is_front]] for FL, FR, RL, RR.
static func wheel_spots(info: Dictionary, style: int) -> Array:
	var r := float(info.wheel_radius)
	var half_wb := float(info.wheelbase) * 0.5
	var x := minf(float(info.track) * 0.5, _half_width(info, style) - WHEEL_WIDTH * 0.5 + 0.015)
	return [[Vector3(-x, r, -half_wb), true], [Vector3(x, r, -half_wb), true],
			[Vector3(-x, r, half_wb), false], [Vector3(x, r, half_wb), false]]


## Adds the body and four wheel nodes under `parent` and returns
## { body: MeshInstance3D, wheels: Array[Node3D], wheel_rest: Array[Basis],
##   front: Array[bool], style: int }. `style` < 0 = from the info and paint.
static func build_into(parent: Node3D, info: Dictionary, paint: Color, style: int = -1) -> Dictionary:
	if style < 0:
		style = style_for(info, paint)
	var mat := material()
	var body := MeshInstance3D.new()
	body.name = "ProcBody"
	body.mesh = body_mesh(info, style)
	body.material_override = mat
	body.set_instance_shader_parameter(&"paint", Color(paint.r, paint.g, paint.b) if paint.a > 0.0 else Color(0.45, 0.47, 0.5))
	parent.add_child(body)
	var wheels: Array[Node3D] = []
	var rest: Array[Basis] = []
	var front: Array[bool] = []
	var names: PackedStringArray = ["Wheel_FL", "Wheel_FR", "Wheel_RL", "Wheel_RR"]
	var spots := wheel_spots(info, style)
	for i: int in spots.size():
		var pos: Vector3 = spots[i][0]
		var wheel := MeshInstance3D.new()
		wheel.name = names[i]
		wheel.mesh = wheel_mesh(float(info.wheel_radius), WHEEL_WIDTH, pos.x < 0.0)
		wheel.material_override = mat
		wheel.position = pos
		wheel.visibility_range_end = 110.0
		wheel.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		parent.add_child(wheel)
		wheels.append(wheel)
		rest.append(wheel.basis)
		front.append(spots[i][1])
	return {"body": body, "wheels": wheels, "wheel_rest": rest, "front": front, "style": style}


## Head / tail light emission of a body made by build_into().
static func set_lights(body: GeometryInstance3D, head: bool, brake: bool) -> void:
	if body != null:
		body.set_instance_shader_parameter(&"lights", Vector2(1.0 if head else 0.0, 1.0 if brake else (0.2 if head else 0.0)))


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


static func _dims_key(info: Dictionary) -> String:
	return "%.2f|%.2f|%.2f|%.2f|%.2f|%.3f" % [float(info.length), float(info.width), float(info.height),
			float(info.wheelbase), float(info.track), float(info.wheel_radius)]


static func _half_width(info: Dictionary, _style: int) -> float:
	return float(info.width) * 0.5


# ------------------------------------------------------------------ body ----

func _body(info: Dictionary, style: int) -> void:
	var length := float(info.length) * (0.92 if style == HATCH and String(info.get("kind", "")) != "hatch" else 1.0)
	var hw := _half_width(info, style)
	var height := float(info.height)
	var r := float(info.wheel_radius)
	var half_wb := float(info.wheelbase) * 0.5
	var overhang := maxf(length - half_wb * 2.0, 1.0)
	var front_share := 0.46
	match style:
		HATCH:
			front_share = 0.54
		VAN:
			front_share = 0.44
		UTE:
			front_share = 0.42
	var zf := -half_wb - overhang * front_share        # nose
	var zr := half_wb + overhang * (1.0 - front_share)  # tail
	var gc := r * 0.62                                   # sill height
	var belt := height * 0.60                           # bottom of the glass
	var nose := height * 0.50                           # bonnet leading edge
	var arch := r + 0.065
	# Glasshouse corner points along z: base of the windscreen, roof front,
	# roof rear, base of the rear screen.
	var c0 := zf + length * 0.30
	var c1 := zf + length * 0.41
	var c2 := zf + length * 0.70
	var c3 := zf + length * 0.84
	var tuck := 0.15                                    # how far the roof is narrower than the body
	var deck := belt                                    # height of the body behind the cabin
	match style:
		HATCH:
			c0 = zf + length * 0.29
			c1 = zf + length * 0.41
			c2 = zr - length * 0.17
			c3 = zr - length * 0.035
		SUV:
			belt = height * 0.60
			nose = height * 0.54
			c0 = zf + length * 0.27
			c1 = zf + length * 0.36
			c2 = zr - length * 0.10
			c3 = zr - length * 0.02
			tuck = 0.12
		UTE:
			belt = height * 0.60
			nose = height * 0.54
			c0 = zf + length * 0.26
			c1 = zf + length * 0.34
			c2 = zf + length * 0.58
			c3 = zf + length * 0.615
			tuck = 0.12
			deck = belt - 0.03
		VAN:
			belt = height * 0.56
			nose = height * 0.47
			c0 = zf + length * 0.13
			c1 = zf + length * 0.245
			c2 = zr - 0.10
			c3 = zr - 0.02
			tuck = 0.07
	var cowl := belt
	# --- side profile (z, y), clockwise seen from the car's right-hand side:
	# front bottom, up the nose, along the bonnet, the deck, down the tail,
	# back along the sill with the two wheel arches.
	# pts: [z, y, inset_z, inset_y, class of the edge that STARTS here]
	var pts: Array = []
	pts.append([zf + 0.10, gc, 0.10, 0.0, C_TRIM])
	pts.append([zf, gc + 0.10, 0.13, 0.0, C_TRIM])
	pts.append([zf, gc + 0.26, 0.13, 0.0, C_PAINT])
	pts.append([zf + 0.03, nose - 0.07, 0.11, -0.02, C_PAINT])
	pts.append([zf + 0.16, nose, 0.05, -0.05, C_PAINT])
	pts.append([c0, cowl, 0.0, -0.05, C_PAINT])
	if style == UTE:
		pts.append([c3, cowl, 0.0, -0.05, C_PAINT])
		pts.append([c3 + 0.02, deck, 0.0, -0.035, C_PAINT])
		pts.append([zr - 0.02, deck, -0.05, -0.035, C_PAINT])
	else:
		pts.append([c3, cowl, -0.02 if c3 > zr - 0.3 else 0.0, -0.05, C_PAINT])
		if c3 < zr - 0.3:
			pts.append([zr - 0.10, belt - 0.03, -0.06, -0.05, C_PAINT])
	pts.append([zr, belt - 0.14, -0.12, -0.02, C_PAINT])
	pts.append([zr, gc + 0.26, -0.13, 0.0, C_TRIM])
	pts.append([zr, gc + 0.10, -0.13, 0.0, C_TRIM])
	pts.append([zr - 0.10, gc, -0.10, 0.0, C_TRIM])
	for wz: float in [half_wb, -half_wb]:
		var a0 := asin(clampf((gc - r) / arch, -1.0, 1.0))
		for k: int in 6:
			var a := lerpf(a0, PI - a0, float(k) / 5.0)
			pts.append([wz + arch * cos(a), r + arch * sin(a), 0.0, 0.0, C_TRIM])
	var n := pts.size()
	var chamfer := 0.075
	var xi := hw - chamfer
	var centre := PackedVector2Array()
	var side := PackedVector2Array()
	for p: Array in pts:
		centre.append(Vector2(p[0], p[1]))
		side.append(Vector2(float(p[0]) + float(p[2]), float(p[1]) + float(p[3])))
	var mid := Vector3(0.0, (gc + belt) * 0.5, (zf + zr) * 0.5)
	# side panels
	var tri := Geometry2D.triangulate_polygon(side)
	for sx: float in [-1.0, 1.0]:
		for t: int in range(0, tri.size(), 3):
			var a := side[tri[t]]
			var b := side[tri[t + 1]]
			var c := side[tri[t + 2]]
			_tri(Vector3(sx * hw, a.y, a.x), Vector3(sx * hw, b.y, b.x), Vector3(sx * hw, c.y, c.x), mid, C_PAINT)
		# chamfer strip between the side panel and the centre section
		for i: int in n:
			var j := (i + 1) % n
			var cls: int = pts[i][4]
			_quad(Vector3(sx * hw, side[i].y, side[i].x), Vector3(sx * hw, side[j].y, side[j].x),
					Vector3(sx * xi, centre[j].y, centre[j].x), Vector3(sx * xi, centre[i].y, centre[i].x), mid, cls)
	# centre section: one quad per profile edge (the bit under the cabin is hidden)
	for i: int in n:
		var j := (i + 1) % n
		var cls: int = pts[i][4]
		_quad(Vector3(-xi, centre[i].y, centre[i].x), Vector3(-xi, centre[j].y, centre[j].x),
				Vector3(xi, centre[j].y, centre[j].x), Vector3(xi, centre[i].y, centre[i].x), mid, cls)
	# --- glasshouse ------------------------------------------------------------
	var wb := xi + 0.02                # half width at the belt
	var wt := hw - tuck - 0.04         # half width at the roof
	var top := height
	var gmid := Vector3(0.0, (belt + top) * 0.5, (c0 + c3) * 0.5)
	var base := cowl - 0.03
	var a_l := Vector3(-wb, base, c0)
	var a_r := Vector3(wb, base, c0)
	var b_l := Vector3(-wt, top - 0.035, c1)
	var b_r := Vector3(wt, top - 0.035, c1)
	var bm_l := Vector3(-wt + 0.05, top, c1 + 0.18)
	var bm_r := Vector3(wt - 0.05, top, c1 + 0.18)
	var cm_l := Vector3(-wt + 0.05, top, c2 - 0.14)
	var cm_r := Vector3(wt - 0.05, top, c2 - 0.14)
	var c_l := Vector3(-wt, top - 0.035, c2)
	var c_r := Vector3(wt, top - 0.035, c2)
	var d_l := Vector3(-wb, base, c3)
	var d_r := Vector3(wb, base, c3)
	_quad(a_l, a_r, b_r, b_l, gmid, C_PAINT)          # windscreen frame
	_quad(b_l, b_r, bm_r, bm_l, gmid, C_PAINT)        # roof front edge
	_quad(bm_l, bm_r, cm_r, cm_l, gmid, C_PAINT)      # roof
	_quad(cm_l, cm_r, c_r, c_l, gmid, C_PAINT)        # roof rear edge
	_quad(c_l, c_r, d_r, d_l, gmid, C_PAINT)          # rear screen frame
	for sx: float in [-1.0, 1.0]:
		var a := a_l if sx < 0.0 else a_r
		var b := b_l if sx < 0.0 else b_r
		var c := c_l if sx < 0.0 else c_r
		var d := d_l if sx < 0.0 else d_r
		var bm := bm_l if sx < 0.0 else bm_r
		var cm := cm_l if sx < 0.0 else cm_r
		_quad(a, b, c, d, gmid, C_PAINT)              # side frame
		_quad(b, bm, cm, c, gmid, C_PAINT)            # roof rail
	# --- glass: panels standing 8 mm proud of their frames -----------------------
	_panel(a_l, a_r, b_r, b_l, 0.06, 0.09, 0.06, gmid, C_GLASS)
	_panel(d_r, d_l, c_l, c_r, 0.08 if style != VAN else 0.25, 0.10 if style != VAN else 0.2, 0.07, gmid, C_GLASS)
	# side windows: slices of the side frame between z fractions
	var windows: Array = [[0.0, 0.47], [0.53, 1.0]]
	match style:
		HATCH:
			windows = [[0.0, 0.50], [0.56, 1.0]]
		SUV:
			windows = [[0.0, 0.36], [0.41, 0.69], [0.74, 1.0]]
		UTE:
			windows = [[0.0, 0.54], [0.62, 1.0]]
		VAN:
			windows = [[0.0, 0.27]]
	for sx: float in [-1.0, 1.0]:
		var a := a_l if sx < 0.0 else a_r
		var b := b_l if sx < 0.0 else b_r
		var c := c_l if sx < 0.0 else c_r
		var d := d_l if sx < 0.0 else d_r
		_side_windows(a, b, c, d, windows, gmid)
	# --- lights, grille, plates ---------------------------------------------------
	# Each lamp is a panel on the flat of the nose / tail plus a piece that
	# wraps round the chamfered corner.
	var lamp_w := hw * 0.30
	var lamp_y := nose - 0.15
	var tail_y := belt - 0.24
	var corner_n := Vector2(0.13, chamfer).normalized()       # (x, z) outward normal of the corner chamfer
	for sx: float in [-1.0, 1.0]:
		for rear: bool in [false, true]:
			var zs := 1.0 if rear else -1.0
			var z_face := (zr if rear else zf + 0.02) + zs * 0.008
			var y := tail_y if rear else lamp_y
			var half_h := 0.065 if rear else 0.055
			var cls := C_TAIL if rear else C_HEAD
			var x_in := sx * (xi - lamp_w)
			var x_edge := sx * (xi - 0.004)
			_quad(Vector3(x_in, y + half_h, z_face), Vector3(x_edge, y + half_h, z_face),
					Vector3(x_edge, y - half_h, z_face), Vector3(x_in, y - half_h, z_face), mid, cls)
			var off := Vector3(sx * corner_n.x, 0.0, zs * corner_n.y) * 0.008
			var p0 := Vector3(sx * xi, y, (zr if rear else zf + 0.02)) + off
			var p1 := Vector3(sx * (xi + chamfer * 0.62), y, (zr if rear else zf + 0.02) - zs * 0.13 * 0.62) + off
			_quad(p0 + Vector3(0.0, half_h, 0.0), p1 + Vector3(0.0, half_h * 0.8, 0.0),
					p1 - Vector3(0.0, half_h * 0.8, 0.0), p0 - Vector3(0.0, half_h, 0.0), mid, cls)
	var gy := gc + 0.26
	_quad(Vector3(-hw * 0.40, lamp_y + 0.035, zf + 0.012), Vector3(hw * 0.40, lamp_y + 0.035, zf + 0.012),
			Vector3(hw * 0.40, gy + 0.05, zf - 0.008), Vector3(-hw * 0.40, gy + 0.05, zf - 0.008), mid, C_TRIM)
	_quad(Vector3(-0.22, gc + 0.38, zr + 0.008), Vector3(0.22, gc + 0.38, zr + 0.008),
			Vector3(0.22, gc + 0.27, zr + 0.008), Vector3(-0.22, gc + 0.27, zr + 0.008), mid, C_RIM)
	if style == UTE:
		# the open tray: a dark floor panel inside the deck's rim
		var y := deck + 0.008
		_quad(Vector3(-xi + 0.05, y, c3 + 0.12), Vector3(xi - 0.05, y, c3 + 0.12),
				Vector3(xi - 0.05, y, zr - 0.12), Vector3(-xi + 0.05, y, zr - 0.12), mid - Vector3(0.0, 5.0, 0.0), C_TRIM)


# Height of the glasshouse side at depth z: up the screen a->b, flat b->c, down c->d.
func _top_at(a: Vector3, b: Vector3, c: Vector3, d: Vector3, z: float) -> Vector3:
	if z < b.z:
		return a.lerp(b, clampf((z - a.z) / maxf(b.z - a.z, 0.001), 0.0, 1.0))
	if z > c.z:
		return d.lerp(c, clampf((d.z - z) / maxf(d.z - c.z, 0.001), 0.0, 1.0))
	return b.lerp(c, (z - b.z) / maxf(c.z - b.z, 0.001))


# Side windows of the glasshouse side a (screen base) - b (roof front) - c (roof
# rear) - d (rear screen base): the frame is shrunk to leave pillars, sill and
# roof rail, then cut into the z ranges `windows` ([from, to] fractions).
func _side_windows(a: Vector3, b: Vector3, c: Vector3, d: Vector3, windows: Array, inside: Vector3) -> void:
	var n := (d - a).cross(b - a).normalized()
	if n.dot((a + b + c + d) * 0.25 - inside) < 0.0:
		n = -n
	var rise := maxf(b.y - a.y, 0.01)
	var a2 := a.lerp(b, 0.07 / rise) + Vector3(0.0, 0.0, 0.07)
	var b2 := a.lerp(b, 1.0 - 0.055 / rise) + Vector3(0.0, 0.0, 0.07)
	var c2 := d.lerp(c, 1.0 - 0.055 / rise) - Vector3(0.0, 0.0, 0.07)
	var d2 := d.lerp(c, 0.07 / rise) - Vector3(0.0, 0.0, 0.07)
	if c2.z < b2.z + 0.05:
		var m := (b2.z + c2.z) * 0.5
		b2.z = m - 0.025
		c2.z = m + 0.025
	for w: Array in windows:
		var z0 := lerpf(a2.z, d2.z, w[0])
		var z1 := lerpf(a2.z, d2.z, w[1])
		var poly: Array[Vector3] = [a2.lerp(d2, w[0]), a2.lerp(d2, w[1]), _top_at(a2, b2, c2, d2, z1)]
		if c2.z > z0 + 0.01 and c2.z < z1 - 0.01:
			poly.append(c2)
		if b2.z > z0 + 0.01 and b2.z < z1 - 0.01:
			poly.append(b2)
		poly.append(_top_at(a2, b2, c2, d2, z0))
		for i: int in range(1, poly.size() - 1):
			_tri(poly[0] + n * 0.008, poly[i] + n * 0.008, poly[i + 1] + n * 0.008, inside, C_GLASS)


# Quad lo0-lo1-hi1-hi0 shrunk by margins (sides, bottom, top; metres) and
# pushed 8 mm out of its plane, away from `inside`.
func _panel(lo0: Vector3, lo1: Vector3, hi1: Vector3, hi0: Vector3, m_side: float, m_bottom: float, m_top: float,
		inside: Vector3, cls: int) -> void:
	var n := (lo1 - lo0).cross(hi0 - lo0).normalized()
	if n.dot((lo0 + lo1 + hi0 + hi1) * 0.25 - inside) < 0.0:
		n = -n
	var up0 := hi0 - lo0
	var up1 := hi1 - lo1
	var h0 := maxf(up0.length(), 0.001)
	var h1 := maxf(up1.length(), 0.001)
	# a window never gets shorter than 5 cm where the frame pinches (screen corners)
	var p0 := lo0 + up0 * minf(m_bottom / h0, 0.45)
	var p1 := lo1 + up1 * minf(m_bottom / h1, 0.45)
	var q0 := hi0 - up0 * minf(m_top / h0, 0.45)
	var q1 := hi1 - up1 * minf(m_top / h1, 0.45)
	var wl := maxf((p1 - p0).length(), 0.001)
	var wu := maxf((q1 - q0).length(), 0.001)
	var a := p0.lerp(p1, minf(m_side / wl, 0.4)) + n * 0.008
	var b := p1.lerp(p0, minf(m_side / wl, 0.4)) + n * 0.008
	var c := q1.lerp(q0, minf(m_side / wu, 0.4)) + n * 0.008
	var d := q0.lerp(q1, minf(m_side / wu, 0.4)) + n * 0.008
	_quad(a, b, c, d, inside, cls)


# ----------------------------------------------------------------- wheel ----

func _wheel(centre: Vector3, radius: float, width: float, outer: float) -> void:
	var half := width * 0.5
	var rim := radius * 0.62
	var xo := centre.x + outer * half
	var xin := centre.x - outer * half
	var hub_o := Vector3(xo - outer * 0.03, centre.y, centre.z)
	var hub_i := Vector3(xin, centre.y, centre.z)
	for k: int in WHEEL_SEGMENTS:
		var a0 := TAU * float(k) / float(WHEEL_SEGMENTS)
		var a1 := TAU * float(k + 1) / float(WHEEL_SEGMENTS)
		var d0 := Vector3(0.0, cos(a0), sin(a0))
		var d1 := Vector3(0.0, cos(a1), sin(a1))
		var o0 := Vector3(xo, centre.y, centre.z) + d0 * radius
		var o1 := Vector3(xo, centre.y, centre.z) + d1 * radius
		var i0 := Vector3(xin, centre.y, centre.z) + d0 * radius
		var i1 := Vector3(xin, centre.y, centre.z) + d1 * radius
		var r0 := Vector3(xo - outer * 0.012, centre.y, centre.z) + d0 * rim
		var r1 := Vector3(xo - outer * 0.012, centre.y, centre.z) + d1 * rim
		_quad(o0, o1, i1, i0, centre, C_TYRE)                              # tread
		_quad(o0, o1, r1, r0, centre, C_TYRE)                              # outer side wall
		_tri(r0, r1, hub_o, centre, C_RIM if (k % 2) == 0 else C_RIM_DARK)  # rim: alternating spokes show the spin
		_tri(i0, i1, hub_i, centre, C_TYRE)                                # inner face


# ------------------------------------------------------------- assembly ----

# Triangle facing away from the point `inside`.
func _tri(a: Vector3, b: Vector3, c: Vector3, inside: Vector3, cls: int) -> void:
	var n := (b - a).cross(c - a)
	if n.length_squared() < 1e-12:
		return
	var out := (a + b + c) / 3.0 - inside
	# Godot front faces are clockwise: (c - a) x (b - a) points outwards.
	if n.dot(out) > 0.0:
		_v.append(a); _v.append(c); _v.append(b)
	else:
		_v.append(a); _v.append(b); _v.append(c)
	_cls.append(cls)


func _quad(a: Vector3, b: Vector3, c: Vector3, d: Vector3, inside: Vector3, cls: int) -> void:
	_tri(a, b, c, inside, cls)
	_tri(a, c, d, inside, cls)


# Normals: averaged over the faces of the same class that meet at a vertex
# within 40 degrees (chamfers and arches round off, panels stay crisp).
func _commit() -> ArrayMesh:
	var count := _v.size()
	var face_n := PackedVector3Array()
	for t: int in range(0, count, 3):
		face_n.append((_v[t + 2] - _v[t]).cross(_v[t + 1] - _v[t]))
	var at: Dictionary = {}
	for i: int in count:
		var p := _v[i]
		var key := Vector3i(roundi(p.x * 2000.0), roundi(p.y * 2000.0), roundi(p.z * 2000.0))
		if not at.has(key):
			at[key] = PackedInt32Array()
		(at[key] as PackedInt32Array).append(i / 3)
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	normals.resize(count)
	uvs.resize(count)
	for i: int in count:
		var f := i / 3
		var own := face_n[f].normalized()
		var p := _v[i]
		var key := Vector3i(roundi(p.x * 2000.0), roundi(p.y * 2000.0), roundi(p.z * 2000.0))
		var sum := Vector3.ZERO
		for g: int in at[key]:
			if _cls[g] == _cls[f] and face_n[g].normalized().dot(own) > 0.766:
				sum += face_n[g]
		normals[i] = sum.normalized() if sum.length_squared() > 1e-20 else own
		uvs[i] = Vector2((_cls[f] + 0.5) / 8.0, 0.5)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _v
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh

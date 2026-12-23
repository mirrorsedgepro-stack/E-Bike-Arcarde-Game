class_name ProceduralBikeMesh
extends RefCounted
## Builds a whole bike as ONE rigid-skinned ArrayMesh: one surface, one
## material (ProceduralBikeMesh.make_material), so a bike is one draw call.
## Six bones (Bone) carry the moving groups: chassis, steering (fork uppers,
## crowns, bars, front plate), fork lowers, both wheels and the swingarm.
## Every bone's rest transform is identity and the vertices are in the bike's
## body frame (origin = centre of mass, +X right, +Y up, -Z forward) with the
## wheels at their rest positions - ProceduralBikeVisual poses the bones.
##
## Geometry is driven by the bike spec (wheelbase, wheel radii, tyre widths,
## head angle, fork offset, travel, com height) plus a style:
##   mtb      tier 1  hardtail MTB hub conversion (bottle / triangle / box pack)
##   light    tier 2  light e-moto
##   cruiser  tier 2  moped-style cruiser (bench seat, twin shocks, low guards)
##   perf     tier 3  performance e-moto (shrouds, number plates)
##   mx       tier 4  full-size MX
##
## Vertex data: COLOR rgb = albedo (white where the paint shows through),
## COLOR a = roughness, UV = (metallic, emission), CUSTOM0 = (rest z, height
## above ground, paint mask 0 none / 1 paint / 2 accent, 0).
##
##     var built := ProceduralBikeMesh.build(ProceduralBikeMesh.params_from_spec(spec, "light"))
##     built.mesh, built.mounts (RiderMounts), built.steer_point, built.swing_pivot ...

enum Bone { CHASSIS, STEER, FORK_LOWER, FRONT_WHEEL, REAR_WHEEL, SWINGARM, COUNT }

const STYLES: PackedStringArray = ["mtb", "light", "cruiser", "perf", "mx"]
const PATTERNS: PackedStringArray = ["factory", "solid", "stripe", "two_tone", "camo", "stars"]

const SHADER_CODE := "shader_type spatial;
render_mode cull_disabled;
// Procedural bike: vertex colour = albedo, alpha = roughness, UV = (metallic,
// emission), CUSTOM0 = (rest z, height, paint mask, -). Paint and the wrap
// pattern come from the uniforms, so one mesh serves every livery.
uniform vec3 paint_color : source_color = vec3(0.9, 0.4, 0.1);
uniform vec3 accent_color : source_color = vec3(0.1, 0.1, 0.1);
uniform int pattern = 0;
// Dirt (VfxDirtAccumulator pushes these per instance; 0 = clean). Same idea
// as res://vfx/shaders/dirt_accumulation.gdshader without its textures: the
// breakup is noise over the rest position, low parts coat first.
uniform vec3 mud_color : source_color = vec3(0.27, 0.17, 0.11);
uniform vec3 dust_color : source_color = vec3(0.62, 0.45, 0.33);
instance uniform float mud_amount : hint_range(0.0, 1.0) = 0.0;
instance uniform float dust_amount : hint_range(0.0, 1.0) = 0.0;
instance uniform float wetness : hint_range(0.0, 1.0) = 0.0;
instance uniform vec4 coat_plane = vec4(0.0, 1.0, 0.0, 0.0);
varying vec4 rest;

float hash21(vec2 p) {
	p = fract(p * vec2(123.34, 456.21));
	p += dot(p, p + 45.32);
	return fract(p.x * p.y);
}

float vnoise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash21(i), hash21(i + vec2(1.0, 0.0)), f.x),
			mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), f.x), f.y);
}

void vertex() {
	rest = CUSTOM0;
}

void fragment() {
	vec3 col = COLOR.rgb;
	float rough = COLOR.a;
	float metal = UV.x;
	float mask = rest.z;
	if (mask > 0.5) {
		vec3 paint = paint_color;
		vec2 p = rest.xy;
		if (mask > 1.5) {
			paint = accent_color;
		} else if (pattern == 2) {
			// racing stripes: a fat diagonal band and a pinstripe, repeating along the bike
			float d = fract((p.y + p.x * 0.55) / 0.46) * 0.46 - 0.23;
			float band = step(abs(d), 0.05) + step(abs(d + 0.09), 0.012);
			paint = mix(paint, accent_color, clamp(band, 0.0, 1.0));
		} else if (pattern == 3) {
			// two-tone: accent below a rising line
			paint = mix(accent_color, paint, smoothstep(-0.004, 0.004, p.y - 0.70 + p.x * 0.22));
		} else if (pattern == 4) {
			// camouflage: three tones of blobs
			float n = vnoise(p * 11.0) * 0.65 + vnoise(p * 23.0 + 7.0) * 0.35;
			paint = mix(paint, accent_color, step(0.56, n));
			paint = mix(paint, paint_color * 0.55 + accent_color * 0.2, step(n, 0.34));
		} else if (pattern == 5) {
			// dark chrome with a star field
			vec2 cell = floor(p * 26.0);
			vec2 f = fract(p * 26.0) - 0.5;
			float h = hash21(cell);
			float star = step(0.82, h) * smoothstep(0.16 + 0.12 * fract(h * 7.0), 0.04, length(f));
			paint = mix(paint, accent_color, star);
			metal = mix(0.92, 0.3, star);
			rough = mix(0.16, 0.4, star);
		}
		col *= paint;
	}
	vec3 glow = col * UV.y;
	if (mud_amount + dust_amount + wetness > 0.001) {
		// rest.y = height above the ground at rest (m): tyres, lowers and the belly coat first
		float low = 1.0 - smoothstep(0.12, 1.05, rest.y);
		float n = vnoise(rest.xy * 19.0) * 0.6 + vnoise(rest.xy * 47.0 + 3.1) * 0.4;
		float mud = smoothstep(n - 0.12, n + 0.12, mud_amount * (0.35 + 1.4 * low) * 1.15) * step(0.001, mud_amount);
		float dust = clamp(dust_amount * (0.5 + 0.9 * low) * (0.55 + 0.9 * n), 0.0, 1.0) * (1.0 - mud) * (1.0 - 0.8 * wetness);
		col = mix(col, dust_color, dust * 0.75);
		rough = mix(rough, 0.95, dust * 0.8);
		metal *= 1.0 - dust * 0.7;
		col = mix(col, mix(mud_color, mud_color * 0.6, wetness), mud);
		rough = mix(rough, mix(0.95, 0.35, wetness), mud);
		metal *= 1.0 - mud;
		float wet_clean = wetness * (1.0 - mud);
		col *= 1.0 - 0.18 * wet_clean * (1.0 - metal);
		rough = mix(rough, rough * 0.55, wet_clean);
		glow *= 1.0 - 0.85 * mud;
	}
	ALBEDO = col;
	ROUGHNESS = rough;
	METALLIC = metal;
	SPECULAR = 0.5;
	EMISSION = glow;
}
"

# Fixed materials: [albedo, roughness, metallic, emission, paint mask].
const M_PAINT := [Color(1, 1, 1), 0.38, 0.25, 0.0, 1.0]
const M_PAINT_DIM := [Color(0.82, 0.82, 0.82), 0.45, 0.2, 0.0, 1.0]
const M_ACCENT := [Color(1, 1, 1), 0.42, 0.2, 0.0, 2.0]
const M_PLASTIC := [Color(0.045, 0.045, 0.05), 0.62, 0.0, 0.0, 0.0]
const M_RUBBER := [Color(0.022, 0.022, 0.024), 0.93, 0.0, 0.0, 0.0]
const M_SEAT := [Color(0.06, 0.06, 0.065), 0.82, 0.0, 0.0, 0.0]
const M_STEEL := [Color(0.74, 0.75, 0.78), 0.30, 0.9, 0.0, 0.0]
const M_ALLOY := [Color(0.55, 0.56, 0.58), 0.42, 0.8, 0.0, 0.0]
const M_DARK := [Color(0.13, 0.13, 0.145), 0.48, 0.7, 0.0, 0.0]
const M_GOLD := [Color(0.80, 0.60, 0.22), 0.32, 0.9, 0.0, 0.0]
const M_TI := [Color(0.62, 0.58, 0.70), 0.28, 0.95, 0.0, 0.0]
const M_SPRING := [Color(0.85, 0.12, 0.08), 0.45, 0.3, 0.0, 0.0]
const M_BATT := [Color(0.10, 0.105, 0.115), 0.55, 0.3, 0.0, 0.0]
const M_HEAD := [Color(1.0, 0.97, 0.88), 0.25, 0.0, 2.6, 0.0]
const M_TAIL := [Color(1.0, 0.08, 0.04), 0.3, 0.0, 2.4, 0.0]
const M_SCREEN := [Color(0.03, 0.04, 0.055), 0.10, 0.35, 0.0, 0.0]
const M_CHAIN := [Color(0.30, 0.29, 0.27), 0.5, 0.8, 0.0, 0.0]

static var _shader: Shader
static var _cache: Dictionary = {}

var _verts := PackedVector3Array()
var _normals := PackedVector3Array()
var _colors := PackedColorArray()
var _uvs := PackedVector2Array()
var _custom := PackedFloat32Array()
var _bones := PackedInt32Array()
var _weights := PackedFloat32Array()
var _indices := PackedInt32Array()

var _bone := 0
var _col := Color.WHITE
var _metal := 0.0
var _emis := 0.0
var _mask := 0.0

# Layout (body frame).
var _p: Dictionary
var _com := 0.7
var _f := Vector3.ZERO           # front axle
var _r := Vector3.ZERO           # rear axle
var _axis := Vector3.UP          # steering axis, pointing up the head tube
var _perp := Vector3.FORWARD     # perpendicular to it, forward and up
var _s0 := Vector3.ZERO          # point on the steering axis level with the axle
var _rf := 0.33
var _rr := 0.33
var _wf := 0.07
var _wr := 0.08
var _pivot := Vector3.ZERO
var _mounts: RiderMounts


## A new material for one bike (the shader is shared).
static func make_material(paint: Color, accent: Color, pattern: String) -> ShaderMaterial:
	if _shader == null:
		_shader = Shader.new()
		_shader.code = SHADER_CODE
	var mat := ShaderMaterial.new()
	mat.shader = _shader
	set_livery(mat, paint, accent, pattern)
	return mat


static func set_livery(mat: ShaderMaterial, paint: Color, accent: Color, pattern: String) -> void:
	mat.set_shader_parameter(&"paint_color", Color(paint.r, paint.g, paint.b))
	mat.set_shader_parameter(&"accent_color", Color(accent.r, accent.g, accent.b))
	mat.set_shader_parameter(&"pattern", maxi(PATTERNS.find(pattern), 0))


## Geometry parameters from a spec dictionary (EBikeBody3D.get_spec() shape).
## `extra` adds / overrides: variant ints, scrape_bar, stunt_pegs, bars, ...
static func params_from_spec(spec: Dictionary, style: String, extra: Dictionary = {}) -> Dictionary:
	var geo: Dictionary = spec.get("geo", {})
	var fw: Dictionary = spec.get("front_wheel", {})
	var rw: Dictionary = spec.get("rear_wheel", {})
	var wheelbase := clampf(float(geo.get("wheelbase", 1.26)), 0.8, 2.2)
	var com := clampf(float(geo.get("com_height", 0.7)), 0.3, 1.3)
	var bias := clampf(float(geo.get("com_rear_bias", 0.55)), 0.3, 0.7)
	var rf := clampf(float(fw.get("radius", 0.33)), 0.15, 0.6)
	var rr := clampf(float(rw.get("radius", 0.33)), 0.15, 0.6)
	var p := {
		"style": style if STYLES.has(style) else "light",
		"wheelbase": wheelbase, "com_height": com,
		"front_radius": rf, "rear_radius": rr,
		"front_width": clampf(float(fw.get("tire_width", 0.07)), 0.03, 0.3),
		"rear_width": clampf(float(rw.get("tire_width", 0.08)), 0.03, 0.3),
		"front_tire": int(fw.get("tire", 1)), "rear_tire": int(rw.get("tire", 1)),
		"head_angle_deg": clampf(float(geo.get("head_angle_deg", 64.0)), 45.0, 80.0),
		"fork_offset": float(geo.get("fork_offset", 0.04)),
		"front_travel": clampf(float((spec.get("front_susp", {}) as Dictionary).get("travel", 0.2)), 0.02, 0.45),
		"rear_travel": clampf(float((spec.get("rear_susp", {}) as Dictionary).get("travel", 0.2)), 0.0, 0.45),
		"hub_drive": int((spec.get("power", {}) as Dictionary).get("drive", 1)) == 0,
		"front_rest": Vector3(0.0, -com + rf, -bias * wheelbase),
		"rear_rest": Vector3(0.0, -com + rr, (1.0 - bias) * wheelbase),
		"variant": 0, "scrape_bar": false, "stunt_pegs": false, "bars": "",
	}
	for key: Variant in extra:
		p[key] = extra[key]
	return p


## Same, with the axles and steering axis the native body really uses.
static func params_from_bike(bike: Node, style: String, extra: Dictionary = {}) -> Dictionary:
	var p := params_from_spec(bike.call(&"get_spec"), style, extra)
	if bike.has_method(&"get_wheel_rest_position"):
		p["front_rest"] = bike.call(&"get_wheel_rest_position", 0)
		p["rear_rest"] = bike.call(&"get_wheel_rest_position", 1)
	if bike.has_method(&"get_wheel_radius"):
		p["front_radius"] = float(bike.call(&"get_wheel_radius", 0))
		p["rear_radius"] = float(bike.call(&"get_wheel_radius", 1))
	if bike.has_method(&"get_steer_axis"):
		var axis: Vector3 = bike.call(&"get_steer_axis")
		if axis.length_squared() > 0.01:
			p["steer_axis"] = axis.normalized() * (1.0 if axis.y >= 0.0 else -1.0)
	return p


## {mesh, mounts, steer_point, steer_axis, swing_pivot, front_axle, rear_axle,
## triangles}. Cached per parameter set: do not modify the result.
static func build(p: Dictionary) -> Dictionary:
	var key := var_to_str(p)
	if not _cache.has(key):
		if _cache.size() > 48:
			_cache.clear()
		_cache[key] = ProceduralBikeMesh.new()._build(p)
	return _cache[key]


static func triangle_count(mesh: Mesh) -> int:
	var total := 0
	for s in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		var idx: Variant = arrays[Mesh.ARRAY_INDEX]
		total += (idx.size() if idx != null else (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()) / 3
	return total


# ------------------------------------------------------------------ build ---

func _build(p: Dictionary) -> Dictionary:
	_p = p
	_com = p.com_height
	_f = p.front_rest
	_r = p.rear_rest
	_rf = p.front_radius
	_rr = p.rear_radius
	_wf = p.front_width
	_wr = p.rear_width
	var head := deg_to_rad(float(p.head_angle_deg))
	_axis = p.get("steer_axis", Vector3(0.0, sin(head), cos(head)))
	_perp = Vector3(0.0, _axis.z, -_axis.y)
	_s0 = _f - _perp * float(p.fork_offset)
	_mounts = RiderMounts.new()
	_mounts.steer_pivot = _s0
	_mounts.steer_axis = _axis
	_mounts.grips_follow_front_axle = false
	if p.style == "mtb":
		_build_mtb()
	else:
		_build_moto()
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _verts
	arrays[Mesh.ARRAY_NORMAL] = _normals
	arrays[Mesh.ARRAY_COLOR] = _colors
	arrays[Mesh.ARRAY_TEX_UV] = _uvs
	arrays[Mesh.ARRAY_CUSTOM0] = _custom
	arrays[Mesh.ARRAY_BONES] = _bones
	arrays[Mesh.ARRAY_WEIGHTS] = _weights
	arrays[Mesh.ARRAY_INDEX] = _indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {},
			Mesh.ARRAY_CUSTOM_RGBA_FLOAT << Mesh.ARRAY_FORMAT_CUSTOM0_SHIFT)
	# Skinned: one generous box (wheels move, the fork turns).
	mesh.custom_aabb = AABB(Vector3(-0.7, -_com - 0.1, _f.z - 0.6), Vector3(1.4, _com + 1.0, (_r.z - _f.z) + 1.3))
	return {
		"mesh": mesh, "mounts": _mounts, "steer_point": _s0, "steer_axis": _axis,
		"swing_pivot": _pivot, "front_axle": _f, "rear_axle": _r,
		"triangles": _indices.size() / 3,
	}


# Point in the frame plane: z along the bike (body frame), h above the ground.
func _g(z: float, h: float, x := 0.0) -> Vector3:
	return Vector3(x, h - _com, z)


func _h(v: Vector3) -> float:
	return v.y + _com


# Point `t` metres up the steering axis from the axle level, `fwd` ahead of it.
func _s(t: float, fwd := 0.0, x := 0.0) -> Vector3:
	return _s0 + _axis * t + _perp * fwd + Vector3(x, 0.0, 0.0)


# -------------------------------------------------------------- tier 1 ------

func _build_mtb() -> void:
	var variant: int = _p.variant          # 0 bottle pack, 1 triangle pack, 2 box pack + stout frame
	var stout := variant == 2
	var tube := 0.019 if not stout else 0.023
	var travel: float = _p.front_travel
	var t_arch := _rf + 0.035
	var t_low := _rf + 0.05 + travel
	var t_top := t_low + (0.13 if not stout else 0.15)
	var bb := _g(_r.z - 0.435, 0.315)
	_pivot = bb
	var seat_top := _g(bb.z + 0.125, 0.70)
	var saddle := _g(bb.z + 0.185, 0.875)
	var hb := _s(t_low + 0.015)
	var ht := _s(t_top)

	# --- frame (chassis)
	_use(Bone.CHASSIS, M_PAINT)
	_tube(hb, ht, 0.028, 0.028, 10)
	_tube(_s(t_top - 0.035), seat_top + Vector3(0, -0.03, 0), tube, tube * 0.9, 8)        # top tube
	_tube(_s(t_low + 0.035), bb, tube * 1.35, tube * 1.25, 8)                           # down tube
	_tube(bb, seat_top, tube * 1.1, tube * 1.05, 8)                                     # seat tube
	_use(Bone.CHASSIS, M_DARK)
	_tube(bb + Vector3(-0.045, 0, 0), bb + Vector3(0.045, 0, 0), 0.026, 0.026, 10, true)   # bottom bracket shell
	_use(Bone.CHASSIS, M_STEEL)
	_tube(seat_top, saddle + Vector3(0, -0.035, 0), 0.0135, 0.0135, 8)                  # seatpost
	_use(Bone.CHASSIS, M_SEAT)
	_loft([
		_sec(saddle.z - 0.14, 0.895, 0.87, 0.018, 0.014, 0.008),
		_sec(saddle.z - 0.04, 0.90, 0.865, 0.045, 0.035, 0.012),
		_sec(saddle.z + 0.07, 0.905, 0.865, 0.072, 0.06, 0.014),
		_sec(saddle.z + 0.13, 0.91, 0.88, 0.055, 0.045, 0.012),
	])
	# --- rear triangle (moves with the axle about the bottom bracket)
	_use(Bone.SWINGARM, M_PAINT)
	var drop := 0.068
	for side: float in [-1.0, 1.0]:
		var axle := _r + Vector3(side * drop, 0, 0)
		_tube(bb + Vector3(side * 0.04, 0, 0.02), axle, tube * 0.8, tube * 0.6, 6)              # chain stay
		_tube(seat_top + Vector3(side * 0.025, -0.05, 0.0), axle, tube * 0.7, tube * 0.55, 6)  # seat stay
	_use(Bone.SWINGARM, M_DARK)
	for side: float in [-1.0, 1.0]:
		_box(_r + Vector3(side * drop, 0, 0), Basis.IDENTITY, Vector3(0.008, 0.05, 0.06))
	# --- drivetrain: cranks level, right pedal forward
	_use(Bone.CHASSIS, M_ALLOY)
	var crank := 0.17
	for side: float in [-1.0, 1.0]:
		var c0 := bb + Vector3(side * 0.06, 0, 0)
		var c1 := bb + Vector3(side * 0.085, 0, -side * crank)
		_tube(c0, c1, 0.014, 0.011, 6, true)
	_tube(bb + Vector3(0.048, 0, 0), bb + Vector3(0.054, 0, 0), 0.092, 0.092, 18, true)     # chainring
	_use(Bone.CHASSIS, M_PLASTIC)
	for side: float in [-1.0, 1.0]:
		var pedal := bb + Vector3(side * 0.135, 0, -side * crank)
		_box(pedal, Basis.IDENTITY, Vector3(0.095, 0.018, 0.085))
	_mounts.peg_right = bb + Vector3(0.135, 0.012, -crank)
	_mounts.peg_left = bb + Vector3(-0.135, 0.012, crank)
	_use(Bone.SWINGARM, M_CHAIN)
	var cog := 0.04
	_chain(bb + Vector3(0.051, 0, 0), 0.09, _r + Vector3(0.051, 0, 0), cog)
	_use(Bone.REAR_WHEEL, M_STEEL)
	_tube(_r + Vector3(0.046, 0, 0), _r + Vector3(0.056, 0, 0), cog, cog, 12, true)

	# --- battery, controller, wiring
	var dt_dir := (bb - _s(t_low + 0.035)).normalized()
	var dt_mid := _s(t_low + 0.035).lerp(bb, 0.52)
	var dt_up := Vector3(0, dt_dir.z, -dt_dir.y)
	if dt_up.y < 0.0:
		dt_up = -dt_up
	if variant == 0:
		# bottle pack on the down tube, zip-tied
		_use(Bone.CHASSIS, M_BATT)
		var c := dt_mid + dt_up * 0.068
		_tube(c - dt_dir * 0.16, c + dt_dir * 0.16, 0.043, 0.043, 12, true)
		_use(Bone.CHASSIS, M_ACCENT)
		_tube(c - dt_dir * 0.165, c - dt_dir * 0.13, 0.045, 0.045, 12, true)
		_use(Bone.CHASSIS, [Color(0.9, 0.9, 0.85), 0.6, 0.0, 0.0, 0.0])
		for k: float in [-0.09, 0.03, 0.12]:
			var z := c + dt_dir * k - dt_up * 0.034
			_tube(z - dt_dir * 0.004, z + dt_dir * 0.004, 0.058, 0.058, 10, true)
	else:
		# triangle / box pack filling the front triangle
		var a := _s(t_low + 0.035).lerp(bb, 0.16) + dt_up * 0.03
		var b := _s(t_low + 0.035).lerp(bb, 0.90) + dt_up * 0.03
		var top_dir := (seat_top + Vector3(0, -0.03, 0) - _s(t_top - 0.035))
		var c := _s(t_top - 0.035) + top_dir * (0.80 if variant == 1 else 0.86) - Vector3(0, 0.035, 0)
		var d := _s(t_top - 0.035) + top_dir * 0.20 - Vector3(0, 0.04, 0)
		var hw := 0.038 if variant == 1 else 0.052
		_use(Bone.CHASSIS, M_BATT)
		_prism([a, b, c, d], hw)
		_use(Bone.CHASSIS, M_ACCENT)
		var inset := (a + b + c + d) * 0.25
		_prism([a.lerp(inset, 0.3), b.lerp(inset, 0.3), c.lerp(inset, 0.3), d.lerp(inset, 0.3)], hw + 0.003, true)
		if stout:
			_use(Bone.CHASSIS, M_STEEL)
			for q: Array in [[a, b], [b, c], [c, d], [d, a]]:
				for side: float in [-1.0, 1.0]:
					_tube(q[0] + Vector3(side * (hw + 0.006), 0, 0), q[1] + Vector3(side * (hw + 0.006), 0, 0), 0.006, 0.006, 5)
	# controller behind the seat tube + cable to the hub
	_use(Bone.CHASSIS, M_ALLOY)
	var ctrl := bb.lerp(seat_top, 0.55) + Vector3(0, 0, 0.045)
	_box(ctrl, Basis(Vector3.RIGHT, -0.3), Vector3(0.06, 0.13, 0.035))
	_use(Bone.SWINGARM, M_PLASTIC)
	_path([ctrl + Vector3(-0.03, -0.05, 0), bb + Vector3(-0.05, 0.03, 0.06), _r + Vector3(-0.075, 0.02, -0.06), _r + Vector3(-0.06, 0, 0)], 0.005, 4)

	# --- fork
	var leg_x := _wf * 0.5 + 0.034
	for side: float in [-1.0, 1.0]:
		var x := Vector3(side * leg_x, 0, 0)
		_use(Bone.STEER, M_STEEL)
		_tube(_f + _axis * (t_arch - 0.04) + x, _f + _axis * t_low + x, 0.0155, 0.0155, 8)              # stanchion
		_use(Bone.FORK_LOWER, M_DARK if not stout else M_ACCENT)
		_tube(_f + _axis * -0.025 + x, _f + _axis * (t_arch + 0.03) + x, 0.019, 0.022, 8, true)        # lower
	_use(Bone.FORK_LOWER, M_DARK if not stout else M_ACCENT)
	_path([_f + _axis * (t_arch + 0.01) + Vector3(-leg_x, 0, 0), _f + _axis * (t_arch + 0.03) + _perp * 0.03,
			_f + _axis * (t_arch + 0.01) + Vector3(leg_x, 0, 0)], 0.012, 6)                               # arch
	_use(Bone.STEER, M_DARK)
	_box(_f + _axis * t_low, Basis(Vector3.RIGHT, _axis, Vector3.RIGHT.cross(_axis)), Vector3(leg_x * 2.0 + 0.04, 0.03, 0.045))
	_tube(_s(t_low), _f + _axis * t_low, 0.02, 0.02, 6)
	_tube(_s(t_top), _s(t_top + 0.05), 0.017, 0.017, 8, true)                                            # spacers
	var stem_len := 0.06
	var clamp_pt := _s(t_top + 0.035, stem_len)
	_tube(_s(t_top + 0.035), clamp_pt, 0.017, 0.017, 8, true)
	_bars(clamp_pt, 0.36 if not stout else 0.375, 0.025, 0.03, 0.011, false)
	# small bar light + rear light
	_use(Bone.STEER, M_PLASTIC)
	_box(clamp_pt + _perp * 0.05 + _axis * 0.02, Basis.IDENTITY, Vector3(0.04, 0.035, 0.05))
	_use(Bone.STEER, M_HEAD)
	_box(clamp_pt + _perp * 0.05 + _axis * 0.02 + Vector3(0, 0, -0.027), Basis.IDENTITY, Vector3(0.032, 0.028, 0.006))
	_use(Bone.CHASSIS, M_TAIL)
	_box(seat_top.lerp(saddle, 0.6) + Vector3(0, 0, 0.022), Basis.IDENTITY, Vector3(0.03, 0.045, 0.018))
	if variant >= 1:
		# rear guard on the seat tube (the triangle packs get wet otherwise)
		_use(Bone.CHASSIS, M_PLASTIC)
		var g0 := seat_top + Vector3(0, -0.02, 0.02)
		_loft([
			_sec_at(g0, Vector3.UP, 0.02, 0.02, 0.008, 0.0, 0.003),
			_sec_at(g0 + Vector3(0, 0.035, 0.22), Vector3.UP, 0.035, 0.035, 0.008, 0.0, 0.003),
			_sec_at(g0 + Vector3(0, 0.03, 0.52), Vector3.UP, 0.04, 0.04, 0.008, 0.0, 0.003),
		])

	# --- wheels
	var hub_r := [0.085, 0.105, 0.125][clampi(variant, 0, 2)] as float
	_wheel(Bone.FRONT_WHEEL, _f, _rf, _wf, int(_p.front_tire), "spoke_bicycle", 0.0, 0.08, -1.0)
	_wheel(Bone.REAR_WHEEL, _r, _rr, _wr, int(_p.rear_tire), "spoke_bicycle", hub_r if _p.hub_drive else 0.0, 0.08, -1.0)
	# brake calipers
	_use(Bone.FORK_LOWER, M_DARK)
	_box(_f + Vector3(-(leg_x - 0.012), 0.03, 0.075), Basis.IDENTITY, Vector3(0.025, 0.05, 0.03))
	_use(Bone.SWINGARM, M_DARK)
	_box(_r + Vector3(-0.05, 0.06, -0.06), Basis.IDENTITY, Vector3(0.025, 0.03, 0.05))

	if _p.stunt_pegs:
		_axle_pegs(Bone.REAR_WHEEL, _r, drop + 0.012, 0.085)
		_axle_pegs(Bone.FRONT_WHEEL, _f, leg_x + 0.022, 0.07)
	var tail := _g(_r.z + 0.20, _rr * 2.0 + 0.10)
	if _p.scrape_bar:
		_use(Bone.CHASSIS, M_TI)
		var from := seat_top + Vector3(0, -0.06, 0.02)
		_path([from + Vector3(-0.03, 0, 0), _g(_r.z - 0.02, _h(tail) + 0.03, -0.06), tail + Vector3(-0.06, 0, 0),
				tail + Vector3(-0.045, -0.03, 0.045), tail + Vector3(0.045, -0.03, 0.045), tail + Vector3(0.06, 0, 0),
				_g(_r.z - 0.02, _h(tail) + 0.03, 0.06), from + Vector3(0.03, 0, 0)], 0.011, 6)
		_box(tail + Vector3(0, -0.035, 0.045), Basis(Vector3.RIGHT, 0.5), Vector3(0.10, 0.012, 0.05))
	_mounts.seat = _g(saddle.z + 0.02, 0.90)
	_mounts.tail_grab = _g(saddle.z + 0.12, 0.90)


# ---------------------------------------------------------- tiers 2 - 4 -----

func _build_moto() -> void:
	var style: String = _p.style
	var variant: int = _p.variant
	var cruiser := style == "cruiser"
	var mx := style == "mx"
	var perf := style == "perf"
	var light := style == "light"
	# The three "perf" bikes are three machines, not three paint jobs:
	#   0 enduro: high front guard, wire wheels, long flat tail, hand guards
	#   1 naked street: round headlight, wheel-hugging guard, cast wheels, short kicked-up tail
	#   2 faired sport: nose cowl with a screen, side fairings + belly pan, cast wheels, seat hump
	var naked := perf and variant == 1
	var faired := perf and variant == 2
	var street := naked or faired
	var travel: float = _p.front_travel
	var wb: float = _r.z - _f.z
	var seat_h: float = {"light": 0.83, "cruiser": 0.745, "perf": 0.875, "mx": 0.945}[style]
	var pv_h: float = {"light": 0.40, "cruiser": 0.36, "perf": 0.42, "mx": 0.45}[style]
	var peg_h: float = {"light": 0.36, "cruiser": 0.31, "perf": 0.385, "mx": 0.42}[style]
	var batt_hw: float = {"light": 0.075, "cruiser": 0.095, "perf": 0.095, "mx": 0.105}[style]
	var sa_len := clampf(wb * 0.44, 0.50, 0.66)
	_pivot = _g(_r.z - sa_len, pv_h)
	var t_low := _rf + 0.065 + travel * 0.92
	var t_top := t_low + (0.19 if not cruiser else 0.17)
	var hb := _s(t_low + 0.02)
	var ht := _s(t_top - 0.01)
	var seat_z := _pivot.z + (0.20 if not cruiser else 0.24)
	var tail_z := _r.z + (0.26 if mx else (0.20 if perf else (0.16 if light else 0.24)))
	var tail_h := seat_h + (0.07 if mx else (0.05 if perf else (0.03 if light else -0.02)))
	if naked:
		tail_z = _r.z + 0.02
		tail_h = seat_h + 0.10
	elif faired:
		tail_z = _r.z + 0.10
		tail_h = seat_h + 0.13
	var seat_front_z := hb.z + (0.24 if not cruiser else 0.34)
	var seat_front_h := seat_h + (0.10 if mx else (0.08 if perf else (0.04 if light else 0.0)))

	# --- frame
	_use(Bone.CHASSIS, M_DARK if (light and variant == 0) or cruiser else M_PAINT_DIM)
	_tube(hb, ht, 0.034, 0.034, 10, true)
	# twin spars from the head to the pivot plates
	var spar_end := _g(_pivot.z - 0.01, pv_h + 0.20)
	for side: float in [-1.0, 1.0]:
		var x := Vector3(side * (batt_hw + 0.012), 0, 0)
		_beam(hb.lerp(ht, 0.6) + x * 0.35, spar_end + x, 0.022, 0.06, 0.05)
		_beam(spar_end + x, _pivot + x + Vector3(0, -0.07, 0.01), 0.022, 0.07, 0.07)
	# cradle under the battery
	var belly := pv_h - 0.105
	_use(Bone.CHASSIS, M_DARK)
	for side: float in [-1.0, 1.0]:
		var x := Vector3(side * 0.05, 0, 0)
		_path([hb + x * 0.5, _g(hb.z + 0.16, belly + 0.06) + x, _g(_pivot.z - 0.10, belly) + x, _pivot + x + Vector3(0, -0.07, 0.0)], 0.014, 6)
	# skid plate
	_use(Bone.CHASSIS, M_PLASTIC)
	_loft([
		_sec(hb.z + 0.13, belly + 0.10, belly + 0.085, 0.06, 0.06, 0.004),
		_sec(hb.z + 0.20, belly + 0.0, belly - 0.016, 0.075, 0.075, 0.004),
		_sec(_pivot.z - 0.06, belly - 0.014, belly - 0.03, 0.075, 0.075, 0.004),
	])
	# subframe
	_use(Bone.CHASSIS, M_DARK if not mx else M_PAINT_DIM)
	var sub_top := _g(_pivot.z + 0.02, seat_h - 0.09)
	for side: float in [-1.0, 1.0]:
		var x := Vector3(side * 0.075, 0, 0)
		_tube(spar_end + x, sub_top + x, 0.014, 0.014, 6)
		_tube(sub_top + x, _g(tail_z - 0.10, tail_h - 0.07) + x * 0.8, 0.013, 0.012, 6)
		_tube(_pivot + x + Vector3(0, 0.06, 0.02), _g(_r.z - 0.10, seat_h - 0.10) + x * 0.9, 0.012, 0.011, 6)

	# --- battery / motor
	var b_front := hb.z + 0.11
	var b_rear := _pivot.z - 0.075
	var b_top := seat_h - (0.15 if not cruiser else 0.12)
	var b_bot := belly + 0.035
	_use(Bone.CHASSIS, M_BATT)
	_loft([
		_sec(b_front, b_top - 0.02, b_bot + 0.16, batt_hw * 0.8, batt_hw * 0.8, 0.012),
		_sec(b_front + 0.09, b_top, b_bot + 0.02, batt_hw, batt_hw, 0.015),
		_sec(b_rear - 0.03, b_top, b_bot, batt_hw, batt_hw, 0.015),
		_sec(b_rear, b_top - 0.015, b_bot + 0.10, batt_hw * 0.9, batt_hw * 0.9, 0.012),
	])
	# battery side panels (accent) with cooling ribs
	for side: float in [-1.0, 1.0]:
		_use(Bone.CHASSIS, M_ACCENT)
		var cz := (b_front + 0.09 + b_rear) * 0.5
		var ch := (b_top + b_bot) * 0.5 + 0.02
		_box(_g(cz, ch, side * (batt_hw + 0.002)), Basis.IDENTITY, Vector3(0.006, (b_top - b_bot) * 0.42, (b_rear - b_front) * 0.62))
		_use(Bone.CHASSIS, M_DARK)
		for k in 3:
			_box(_g(cz + (k - 1) * 0.055, ch, side * (batt_hw + 0.006)), Basis.IDENTITY, Vector3(0.005, (b_top - b_bot) * 0.34, 0.012))
	# motor
	var motor := _g(_pivot.z - 0.125, pv_h - 0.005)
	var motor_r := 0.078 if light or cruiser else (0.09 if perf else 0.10)
	_use(Bone.CHASSIS, M_ALLOY)
	_tube(motor + Vector3(-batt_hw - 0.005, 0, 0), motor + Vector3(batt_hw + 0.005, 0, 0), motor_r, motor_r, 16, true)
	_use(Bone.CHASSIS, M_DARK)
	_tube(motor + Vector3(batt_hw + 0.004, 0, 0), motor + Vector3(batt_hw + 0.022, 0, 0), motor_r * 0.62, motor_r * 0.5, 12, true)
	for k in 5:
		_tube(motor + Vector3((k - 2) * batt_hw * 0.36 - 0.004, 0, 0), motor + Vector3((k - 2) * batt_hw * 0.36 + 0.004, 0, 0), motor_r + 0.008, motor_r + 0.008, 14, true)
	# controller under the seat
	_use(Bone.CHASSIS, M_ALLOY)
	_box(_g(_pivot.z + 0.07, seat_h - 0.20), Basis.IDENTITY, Vector3(0.11, 0.05, 0.14))

	# --- drive (left side): sprockets, chain, guard
	var drive_x := -(_wr * 0.5 + 0.045)
	var sprocket_r := 0.105 if not cruiser else 0.09
	var front_sprocket := motor + Vector3(drive_x, 0, 0.0)
	front_sprocket.x = drive_x
	_use(Bone.CHASSIS, M_STEEL)
	_tube(front_sprocket + Vector3(-0.004, 0, 0), front_sprocket + Vector3(0.004, 0, 0), 0.034, 0.034, 10, true)
	_use(Bone.REAR_WHEEL, M_STEEL if not mx else M_GOLD)
	_tube(_r + Vector3(drive_x - 0.004, 0, 0), _r + Vector3(drive_x + 0.004, 0, 0), sprocket_r, sprocket_r, 20, true)
	if not _p.hub_drive:
		_use(Bone.SWINGARM, M_CHAIN)
		_chain(front_sprocket, 0.034, _r + Vector3(drive_x, 0, 0), sprocket_r)
		_use(Bone.SWINGARM, M_PLASTIC)
		var cg0 := _pivot.lerp(_r, 0.18) + Vector3(drive_x, 0.075, 0)
		var cg1 := _pivot.lerp(_r, 0.80) + Vector3(drive_x, sprocket_r + 0.03, 0)
		_beam(cg0, cg1, 0.03, 0.012, 0.012)

	# --- swingarm
	var arm_x := _wr * 0.5 + 0.03
	_use(Bone.SWINGARM, M_ALLOY if not cruiser else M_DARK)
	for side: float in [-1.0, 1.0]:
		var x := Vector3(side * arm_x, 0, 0)
		_beam(_pivot + Vector3(side * (batt_hw - 0.01), 0, 0), _pivot.lerp(_r, 0.38) + x, 0.03, 0.075, 0.07)
		_beam(_pivot.lerp(_r, 0.38) + x, _r + x + (_r - _pivot).normalized() * 0.03, 0.028, 0.07, 0.05)
	_beam(_pivot.lerp(_r, 0.22) + Vector3(-arm_x, 0, 0), _pivot.lerp(_r, 0.22) + Vector3(arm_x, 0, 0), 0.05, 0.05, 0.05)
	_use(Bone.CHASSIS, M_STEEL)
	_tube(_pivot + Vector3(-batt_hw - 0.03, 0, 0), _pivot + Vector3(batt_hw + 0.03, 0, 0), 0.016, 0.016, 8, true)
	# rear caliper (right) + mud flap
	_use(Bone.SWINGARM, M_DARK)
	_box(_r + Vector3(arm_x - 0.02, 0.05, -0.10), Basis.IDENTITY, Vector3(0.03, 0.045, 0.07))

	# --- shocks: body + spring on the chassis, shaft on the swingarm
	if cruiser:
		for side: float in [-1.0, 1.0]:
			var lo := _r + Vector3(side * (arm_x + 0.03), 0.02, -0.07)
			var hi := _g(_r.z - 0.16, seat_h - 0.12, side * (arm_x + 0.03))
			_shock(hi, lo, 0.026)
	else:
		var lo := _pivot.lerp(_r, 0.24) + Vector3(0, 0.035, 0)
		var hi := _g(_pivot.z + 0.045, seat_h - 0.14)
		_shock(hi, lo, 0.034 if not light else 0.03)

	# --- bodywork
	var seat_hw := 0.085 if light else (0.13 if cruiser else 0.095)
	if cruiser:
		# long flat bench with a pillion step
		_use(Bone.CHASSIS, M_SEAT)
		_loft([
			_sec(seat_front_z, seat_h - 0.005, seat_h - 0.07, seat_hw * 0.6, seat_hw * 0.75, 0.02),
			_sec(seat_front_z + 0.10, seat_h + 0.01, seat_h - 0.075, seat_hw, seat_hw, 0.03),
			_sec(seat_z + 0.10, seat_h + 0.005, seat_h - 0.075, seat_hw, seat_hw, 0.03),
			_sec(seat_z + 0.20, seat_h + 0.04, seat_h - 0.07, seat_hw, seat_hw, 0.03),
			_sec(tail_z - 0.08, seat_h + 0.045, seat_h - 0.06, seat_hw * 0.95, seat_hw * 0.95, 0.03),
			_sec(tail_z, seat_h + 0.03, seat_h - 0.04, seat_hw * 0.7, seat_hw * 0.7, 0.02),
		])
		# tank-shaped cover over the battery
		_use(Bone.CHASSIS, M_PAINT)
		_loft([
			_sec(ht.z + 0.05, _h(ht) - 0.03, _h(ht) - 0.15, 0.045, 0.05, 0.015),
			_sec(ht.z + 0.16, _h(ht) + 0.005, b_top - 0.03, 0.10, 0.11, 0.035),
			_sec(seat_front_z - 0.04, seat_h + 0.07, b_top - 0.03, 0.115, 0.12, 0.04),
			_sec(seat_front_z + 0.06, seat_h - 0.0, b_top - 0.03, 0.09, 0.11, 0.03),
		])
		# side covers under the seat
		for side: float in [-1.0, 1.0]:
			_use(Bone.CHASSIS, M_PAINT)
			_panel([_g(seat_front_z + 0.06, seat_h - 0.07), _g(seat_z + 0.22, seat_h - 0.07), _g(seat_z + 0.16, seat_h - 0.27), _g(seat_front_z + 0.10, seat_h - 0.30)], side * (seat_hw - 0.01), 0.012)
		# deep rear guard over the wheel
		_use(Bone.CHASSIS, M_PAINT)
		_fender(Bone.CHASSIS, _r + Vector3(0, float(_p.rear_travel) * 0.55, 0), _rr + 0.035 + float(_p.rear_travel) * 0.4, deg_to_rad(-25.0), deg_to_rad(88.0), _wr * 0.5 + 0.025, 9)
	else:
		# seat: flat MX-style, rising onto the "tank"
		_use(Bone.CHASSIS, M_SEAT)
		_loft([
			_sec(seat_front_z, seat_front_h, seat_front_h - 0.05, seat_hw * 0.55, seat_hw * 0.7, 0.02),
			_sec(lerpf(seat_front_z, seat_z, 0.5), lerpf(seat_front_h, seat_h, 0.75) + 0.005, seat_h - 0.065, seat_hw * 0.85, seat_hw, 0.025),
			_sec(seat_z - 0.06, seat_h + 0.005, seat_h - 0.07, seat_hw, seat_hw * 1.05, 0.028),
			_sec(lerpf(seat_z, tail_z, 0.6), lerpf(seat_h, tail_h, 0.5) + 0.005, lerpf(seat_h, tail_h, 0.5) - 0.06, seat_hw * 0.95, seat_hw, 0.025),
			_sec(tail_z - 0.07, tail_h, tail_h - 0.045, seat_hw * 0.7, seat_hw * 0.8, 0.018),
		])
		# tank cover between the head and the seat
		_use(Bone.CHASSIS, M_PAINT)
		_loft([
			_sec(ht.z + 0.045, _h(ht) - 0.02, _h(ht) - 0.13, 0.04, 0.045, 0.012),
			_sec(ht.z + 0.13, _h(ht) + 0.0, b_top - 0.02, batt_hw * 0.9, batt_hw * 1.05, 0.03),
			_sec(seat_front_z + 0.015, seat_front_h + 0.004, b_top - 0.02, seat_hw * 0.75, batt_hw * 1.1, 0.028),
			_sec(seat_front_z + 0.13, lerpf(seat_front_h, seat_h, 0.4) - 0.045, b_top - 0.02, seat_hw * 0.6, batt_hw * 1.05, 0.02),
		])
		# shrouds flaring out beside the fork
		var wing := 0.0 if light or naked else (0.075 if faired else (0.045 if perf else 0.06))
		for side: float in [-1.0, 1.0]:
			_use(Bone.CHASSIS, M_PAINT)
			var x0 := side * (batt_hw + 0.012)
			var tip_z := hb.z + (0.10 if not light else 0.14)
			var tip_h := _h(hb) - (0.10 if not light else 0.02)
			_loft([
				_sec_at(_g(tip_z, tip_h, x0 + side * wing), Vector3.UP, 0.008, 0.008, 0.05, -0.05, 0.004),
				_sec_at(_g(tip_z + 0.13, tip_h + 0.07, x0 + side * (wing * 0.8 + 0.012)), Vector3.UP, 0.01, 0.01, 0.055, -0.13, 0.005),
				_sec_at(_g(seat_front_z + 0.02, seat_front_h - 0.12, x0 + side * 0.012), Vector3.UP, 0.01, 0.01, 0.06, -0.10, 0.005),
				_sec_at(_g(seat_front_z + 0.20, seat_h - 0.14, x0 + side * 0.004), Vector3.UP, 0.008, 0.008, 0.06, -0.06, 0.004),
			])
			if faired:
				# side fairing: from the shroud down to the belly pan
				_use(Bone.CHASSIS, M_PAINT)
				_loft([
					_sec_at(_g(tip_z - 0.02, tip_h - 0.02, x0 + side * (wing + 0.004)), Vector3.UP, 0.008, 0.008, 0.07, -0.10, 0.004),
					_sec_at(_g(tip_z + 0.10, tip_h - 0.04, x0 + side * (wing + 0.012)), Vector3.UP, 0.01, 0.01, 0.06, -0.26, 0.005),
					_sec_at(_g(tip_z + 0.26, tip_h - 0.10, x0 + side * (wing * 0.7 + 0.012)), Vector3.UP, 0.01, 0.01, 0.04, -0.24, 0.005),
					_sec_at(_g(_pivot.z - 0.14, belly + 0.16, x0 + side * 0.02), Vector3.UP, 0.008, 0.008, 0.05, -0.08, 0.004),
				])
			if not light and not naked:
				_use(Bone.CHASSIS, M_ACCENT)
				_panel([_g(tip_z + 0.06, tip_h + 0.06), _g(tip_z + 0.19, tip_h + 0.13), _g(tip_z + 0.21, tip_h + 0.01), _g(tip_z + 0.09, tip_h - 0.02)],
						x0 + side * (wing * 0.8 + 0.022), 0.004)
		# tail / rear guard and side number plates
		_use(Bone.CHASSIS, M_PAINT)
		var kick := 0.05 if mx else (0.03 if perf else 0.01)
		if street:
			kick = 0.07
		if faired:
			# seat hump (cowl) behind the rider
			_loft([
				_sec(seat_z + 0.19, seat_h + 0.02, seat_h - 0.05, seat_hw * 0.8, seat_hw * 1.0, 0.02),
				_sec(seat_z + 0.26, lerpf(seat_h, tail_h, 0.7) + 0.035, seat_h - 0.03, seat_hw * 0.95, seat_hw * 1.05, 0.03),
				_sec(tail_z + 0.02, tail_h + 0.03, tail_h - 0.05, seat_hw * 0.8, seat_hw * 0.9, 0.025),
				_sec(tail_z + 0.16, tail_h + 0.045, tail_h + 0.0, seat_hw * 0.35, seat_hw * 0.4, 0.012),
			])
		_loft([
			_sec(seat_z + 0.10, seat_h - 0.06, seat_h - 0.085, seat_hw * 1.0, seat_hw * 0.9, 0.01),
			_sec(lerpf(seat_z, tail_z, 0.65), lerpf(seat_h, tail_h, 0.55) - 0.05, lerpf(seat_h, tail_h, 0.55) - 0.075, seat_hw * 1.05, seat_hw * 0.95, 0.01),
			_sec(tail_z - 0.05, tail_h - 0.035, tail_h - 0.06, seat_hw * 0.95, seat_hw * 0.85, 0.01),
			_sec(tail_z + 0.10, tail_h - 0.02 + kick * 0.5, tail_h - 0.04 + kick * 0.5, seat_hw * 0.8, seat_hw * 0.7, 0.008),
			_sec(tail_z + (0.15 if light or street else 0.22), tail_h - 0.015 + kick, tail_h - 0.03 + kick, seat_hw * 0.5, seat_hw * 0.45, 0.006),
		])
		for side: float in [-1.0, 1.0]:
			_use(Bone.CHASSIS, M_ACCENT if not light else M_PAINT)
			_panel([_g(seat_z + 0.05, seat_h - 0.07), _g(_r.z - 0.02, lerpf(seat_h, tail_h, 0.6) - 0.07), _g(_r.z - 0.10, seat_h - 0.20), _g(seat_z + 0.06, seat_h - 0.27)],
					side * (seat_hw + 0.012), 0.008)
	# tail light + plate hanger
	_use(Bone.CHASSIS, M_TAIL)
	_box(_g(tail_z + (0.0 if not cruiser else 0.02), tail_h - (0.075 if not cruiser else 0.01)), Basis.IDENTITY, Vector3(0.09, 0.03, 0.03))

	# --- fork
	var leg_x := _wf * 0.5 + 0.062
	var upper_r := 0.027 if not light else 0.024
	for side: float in [-1.0, 1.0]:
		var x := Vector3(side * leg_x, 0, 0)
		if cruiser:
			# conventional: chrome stanchions above, fat lowers on the axle
			_use(Bone.STEER, M_STEEL)
			_tube(_f + _axis * (_rf * 0.75) + x, _f + _axis * (t_top + 0.01) + x, 0.019, 0.019, 8, true)
			_use(Bone.STEER, M_RUBBER)
			_tube(_f + _axis * (t_low - 0.16) + x, _f + _axis * (t_low - 0.02) + x, 0.027, 0.024, 8)       # gaiter
			_use(Bone.FORK_LOWER, M_DARK)
			_tube(_f + _axis * -0.03 + x, _f + _axis * (_rf * 0.95) + x, 0.024, 0.027, 8, true)
		else:
			# inverted: fat uppers in the crowns, chrome sliders on the axle
			_use(Bone.STEER, M_GOLD if (perf and variant > 0) or mx else M_DARK)
			_tube(_f + _axis * (t_low - 0.24 - travel * 0.25) + x, _f + _axis * (t_top + 0.012) + x, upper_r, upper_r, 10, true)
			_use(Bone.FORK_LOWER, M_STEEL)
			_tube(_f + _axis * 0.03 + x, _f + _axis * (t_low - 0.16) + x, upper_r - 0.006, upper_r - 0.006, 8)
			_use(Bone.FORK_LOWER, M_DARK)
			_tube(_f + _axis * -0.035 + x, _f + _axis * 0.07 + x, upper_r + 0.002, upper_r - 0.002, 8, true)   # axle lug
			if not light:
				_use(Bone.FORK_LOWER, M_PLASTIC if not mx else M_ACCENT)
				_beam(_f + _axis * 0.06 + x + _perp * 0.03, _f + _axis * (t_low - 0.20) + x + _perp * 0.03, 0.035, 0.012, 0.012)  # fork guard
	_use(Bone.STEER, M_DARK)
	var crown_basis := Basis(Vector3.RIGHT, _axis, Vector3.RIGHT.cross(_axis))
	_box(_f + _axis * t_low + _perp * -0.012, crown_basis, Vector3(leg_x * 2.0 + 0.07, 0.035, 0.085))
	_box(_f + _axis * t_top + _perp * -0.012, crown_basis, Vector3(leg_x * 2.0 + 0.07, 0.028, 0.085))
	# brake caliper on the left lower
	_use(Bone.FORK_LOWER, M_DARK)
	_box(_f + Vector3(-(leg_x - 0.022), 0.03, 0.085), Basis.IDENTITY, Vector3(0.03, 0.07, 0.04))
	# front guard
	_use(Bone.STEER if not (cruiser or street) else Bone.FORK_LOWER, M_PAINT)
	if cruiser:
		_fender(Bone.FORK_LOWER, _f, _rf + 0.03, deg_to_rad(-55.0), deg_to_rad(65.0), _wf * 0.5 + 0.02, 9)
	elif street:
		# short guard hugging the tyre, on the fork lowers
		_fender(Bone.FORK_LOWER, _f, _rf + 0.022, deg_to_rad(-48.0), deg_to_rad(40.0), _wf * 0.5 + 0.016, 8)
		_use(Bone.FORK_LOWER, M_DARK)
		for side: float in [-1.0, 1.0]:
			_beam(_f + _axis * 0.09 + Vector3(side * leg_x, 0, 0), _f + Vector3(side * (_wf * 0.5 + 0.012), _rf + 0.02, 0.0), 0.012, 0.02, 0.02)
	else:
		var base := _f + _axis * (t_low - 0.035)
		var fhw := 0.075 if not light else 0.065
		_loft([
			_sec_at(base - _perp * 0.20 - _axis * 0.04, _axis, fhw * 0.7, fhw * 0.7, 0.012, 0.0, 0.004),
			_sec_at(base - _perp * 0.06, _axis, fhw, fhw, 0.016, 0.0, 0.005),
			_sec_at(base + _perp * 0.14, _axis, fhw * 1.05, fhw * 1.05, 0.016, 0.0, 0.005),
			_sec_at(base + _perp * 0.32 - _axis * 0.02, _axis, fhw * 0.85, fhw * 0.85, 0.012, 0.0, 0.004),
			_sec_at(base + _perp * (0.46 if not light else 0.40) - _axis * 0.06, _axis, fhw * 0.5, fhw * 0.5, 0.008, 0.0, 0.003),
		])
	# front plate / headlight
	var plate_c := _f + _axis * ((t_low + t_top) * 0.5 + 0.01) + _perp * 0.085
	if cruiser or naked:
		if naked:
			plate_c += _axis * 0.03 + _perp * 0.02
		_use(Bone.STEER, M_DARK)
		_tube(plate_c + Vector3(0, 0, 0.05), plate_c + Vector3(0, 0, -0.05), 0.085, 0.095, 14, true)
		_use(Bone.STEER, M_HEAD)
		_tube(plate_c + Vector3(0, 0, -0.05), plate_c + Vector3(0, 0, -0.056), 0.082, 0.078, 14, true)
		if naked:
			# small instrument pod and a bikini plate in the accent colour over the lamp
			_use(Bone.STEER, M_ACCENT)
			_box(plate_c + Vector3(0, 0.115, 0.0), Basis(Vector3.RIGHT, -0.5), Vector3(0.17, 0.012, 0.13))
			_use(Bone.STEER, M_DARK)
			_box(plate_c + Vector3(0, 0.125, 0.075), Basis(Vector3.RIGHT, -0.9), Vector3(0.10, 0.05, 0.02))
	elif faired:
		# nose cowl on the fork: twin lamps, a raked dark screen above
		var tilt := Basis(Vector3.RIGHT, _axis.rotated(Vector3.RIGHT, 0.30), Vector3.RIGHT.cross(_axis.rotated(Vector3.RIGHT, 0.30)))
		var nose := plate_c + _perp * 0.05
		_use(Bone.STEER, M_PAINT)
		_loft([
			_sec_at(nose - tilt.y * 0.17, -tilt.z, 0.07, 0.07, 0.03, -0.02, 0.01),
			_sec_at(nose - tilt.y * 0.06, -tilt.z, 0.135, 0.135, 0.075, -0.03, 0.02),
			_sec_at(nose + tilt.y * 0.07, -tilt.z, 0.15, 0.15, 0.06, -0.05, 0.02),
			_sec_at(nose + tilt.y * 0.15, -tilt.z, 0.125, 0.125, 0.025, -0.05, 0.01),
		])
		_use(Bone.STEER, M_HEAD)
		for side: float in [-1.0, 1.0]:
			_box(nose - tilt.y * 0.035 - tilt.z * 0.078 + Vector3(side * 0.06, 0, 0), tilt, Vector3(0.075, 0.04, 0.008))
		_use(Bone.STEER, M_SCREEN)
		_loft([
			_sec_at(nose + tilt.y * 0.13 - tilt.z * 0.01, -tilt.z, 0.115, 0.115, 0.012, -0.004, 0.004),
			_sec_at(nose + tilt.y * 0.22 + tilt.z * 0.02, -tilt.z, 0.105, 0.105, 0.010, -0.002, 0.004),
			_sec_at(nose + tilt.y * 0.31 + tilt.z * 0.07, -tilt.z, 0.075, 0.075, 0.008, 0.0, 0.003),
		])
	else:
		_use(Bone.STEER, M_ACCENT if mx or (perf and variant > 0) else M_PLASTIC)
		var tilt := Basis(Vector3.RIGHT, _axis.rotated(Vector3.RIGHT, 0.12), Vector3.RIGHT.cross(_axis.rotated(Vector3.RIGHT, 0.12)))
		_loft([
			_sec_at(plate_c - tilt.y * 0.13, -tilt.z, 0.075, 0.075, 0.012, 0.0, 0.004),
			_sec_at(plate_c - tilt.y * 0.04, -tilt.z, 0.115, 0.115, 0.02, 0.0, 0.006),
			_sec_at(plate_c + tilt.y * 0.09, -tilt.z, 0.12, 0.12, 0.016, 0.0, 0.006),
			_sec_at(plate_c + tilt.y * 0.15, -tilt.z, 0.085, 0.085, 0.01, 0.0, 0.004),
		])
		_use(Bone.STEER, M_HEAD)
		_box(plate_c + tilt.y * 0.03 - tilt.z * 0.022, tilt, Vector3(0.13 if not mx else 0.09, 0.07 if not mx else 0.045, 0.008))
	# bars
	var bars: String = _p.bars
	var hw := 0.385 if not cruiser else 0.36
	var rise := 0.085 if mx or perf else (0.06 if light else 0.15)
	var sweep := 0.045 if not cruiser else 0.13
	if bars == "bars_wide":
		hw += 0.03
	elif bars == "bars_stunt":
		rise += 0.07
	var clamp_pt := _f + _axis * (t_top + 0.05) + _perp * -0.012
	_use(Bone.STEER, M_DARK)
	for side: float in [-1.0, 1.0]:
		_tube(_f + _axis * (t_top + 0.01) + _perp * -0.012 + Vector3(side * 0.05, 0, 0), clamp_pt + Vector3(side * 0.05, 0, 0), 0.016, 0.018, 6, true)
	_bars(clamp_pt, hw, rise, sweep, 0.0125 if bars != "bars_damper" else 0.015, mx or perf or bars == "bars_stunt")
	if mx or (perf and variant == 0):
		# hand guards
		_use(Bone.STEER, M_ACCENT if mx else M_PAINT)
		for side: float in [-1.0, 1.0]:
			var grip: Vector3 = _mounts.grip_left if side < 0.0 else _mounts.grip_right
			_loft([
				_sec_at(grip + _perp * 0.075 + Vector3(-side * 0.11, 0, 0), _axis, 0.006, 0.006, 0.03, -0.035, 0.003, _perp),
				_sec_at(grip + _perp * 0.095 + Vector3(-side * 0.02, 0, 0), _axis, 0.006, 0.006, 0.045, -0.05, 0.003, _perp),
				_sec_at(grip + _perp * 0.07 + Vector3(side * 0.075, 0, 0), _axis, 0.006, 0.006, 0.03, -0.035, 0.003, _perp),
			])
	if perf and variant == 2:
		# belly fairing under the battery
		_use(Bone.CHASSIS, M_PAINT)
		_loft([
			_sec(hb.z + 0.16, belly + 0.17, belly + 0.09, batt_hw * 0.8, batt_hw * 0.6, 0.02),
			_sec(hb.z + 0.26, belly + 0.13, belly - 0.02, batt_hw + 0.02, batt_hw * 0.8, 0.03),
			_sec(_pivot.z - 0.10, belly + 0.09, belly - 0.035, batt_hw + 0.02, batt_hw * 0.8, 0.03),
			_sec(_pivot.z + 0.02, belly + 0.05, belly - 0.02, batt_hw * 0.8, batt_hw * 0.6, 0.02),
		])
	if bars == "bars_damper":
		_use(Bone.STEER, M_GOLD)
		_tube(clamp_pt + Vector3(-0.07, 0.03, 0.03), clamp_pt + Vector3(0.07, 0.03, 0.03), 0.012, 0.012, 6, true)

	# --- pegs
	var peg_z := _pivot.z + (0.035 if not cruiser else -0.20)
	var peg_x := batt_hw + 0.10
	var peg_len := 0.085 if not _p.stunt_pegs else 0.11
	for side: float in [-1.0, 1.0]:
		var root := _g(peg_z, peg_h - 0.012, side * (batt_hw + 0.02))
		var tip := _g(peg_z, peg_h - 0.012, side * (batt_hw + 0.02 + peg_len + 0.03))
		_use(Bone.CHASSIS, M_DARK)
		_beam(_pivot + Vector3(side * (batt_hw + 0.012), -0.06, 0.0) if not cruiser else _g(peg_z + 0.04, belly + 0.02, side * 0.06), root, 0.02, 0.03, 0.02)
		_use(Bone.CHASSIS, M_STEEL)
		_beam(root, tip, 0.05 if not _p.stunt_pegs else 0.065, 0.02, 0.02)
	_mounts.peg_left = _g(peg_z, peg_h, -peg_x)
	_mounts.peg_right = _g(peg_z, peg_h, peg_x)
	# rear brake pedal (right) and side stand stub (left)
	_use(Bone.CHASSIS, M_STEEL)
	_path([_g(peg_z + 0.02, peg_h - 0.04, batt_hw + 0.03), _g(peg_z - 0.10, peg_h - 0.03, batt_hw + 0.06), _g(peg_z - 0.12, peg_h - 0.02, batt_hw + 0.10)], 0.008, 5)
	_path([_g(_pivot.z - 0.02, belly + 0.01, -0.07), _g(_pivot.z + 0.20, belly - 0.01, -0.13), _g(_pivot.z + 0.24, belly - 0.015, -0.16)], 0.009, 5)

	# --- wheels
	var wheel_kind := "cast" if cruiser or street else "spoke_moto"
	var disc_f := 0.13 if mx or perf else 0.11
	_wheel(Bone.FRONT_WHEEL, _f, _rf, _wf, int(_p.front_tire), wheel_kind, 0.0, disc_f, -1.0)
	_wheel(Bone.REAR_WHEEL, _r, _rr, _wr, int(_p.rear_tire), wheel_kind, 0.11 if _p.hub_drive else 0.0, disc_f - 0.015, 1.0)

	if _p.stunt_pegs:
		_axle_pegs(Bone.REAR_WHEEL, _r, arm_x + 0.022, 0.10)
	if _p.scrape_bar:
		# titanium loop under the tail with a skid block
		_use(Bone.CHASSIS, M_TI)
		var sb_h := tail_h - (0.13 if not cruiser else 0.10)
		var sb_z := tail_z + (0.10 if not cruiser else 0.14)
		var from_z := tail_z - 0.20
		_path([_g(from_z, tail_h - 0.07, -0.07), _g(sb_z - 0.07, sb_h + 0.02, -0.075), _g(sb_z, sb_h, -0.06), _g(sb_z + 0.03, sb_h - 0.012, 0.0),
				_g(sb_z, sb_h, 0.06), _g(sb_z - 0.07, sb_h + 0.02, 0.075), _g(from_z, tail_h - 0.07, 0.07)], 0.012, 6)
		_box(_g(sb_z + 0.022, sb_h - 0.02), Basis(Vector3.RIGHT, 0.45), Vector3(0.11, 0.014, 0.06))
	_mounts.seat = _g(seat_z, seat_h + 0.005)
	_mounts.tail_grab = _g(tail_z - 0.10, tail_h)


# ------------------------------------------------------------ assemblies ----

# Handlebar through the clamp: rises `rise`, sweeps back `sweep`, grips, levers.
func _bars(clamp_pt: Vector3, hw: float, rise: float, sweep: float, radius: float, crossbar: bool) -> void:
	_use(Bone.STEER, M_ALLOY if radius < 0.012 else M_DARK)
	var up := _axis
	var back := -_perp
	var pts: Array = []
	for side: float in [-1.0, 1.0]:
		var half: Array = [
			clamp_pt + Vector3(side * 0.055, 0, 0),
			clamp_pt + Vector3(side * minf(0.17, hw * 0.45), 0, 0) + up * rise * 0.85 + back * sweep * 0.25,
			clamp_pt + Vector3(side * (hw - 0.14), 0, 0) + up * rise + back * sweep * 0.6,
			clamp_pt + Vector3(side * hw, 0, 0) + up * (rise + 0.005) + back * sweep,
		]
		if side < 0.0:
			half.reverse()
		pts.append_array(half)
	_path(pts, radius, 8)
	var grip_l: Vector3 = pts[0]
	var grip_r: Vector3 = pts[pts.size() - 1]
	var in_l: Vector3 = (pts[1] - pts[0]).normalized()
	var in_r: Vector3 = (pts[pts.size() - 2] - pts[pts.size() - 1]).normalized()
	_use(Bone.STEER, M_RUBBER)
	_tube(grip_l - in_l * 0.004, grip_l + in_l * 0.125, 0.0175, 0.0175, 8, true)
	_tube(grip_r - in_r * 0.004, grip_r + in_r * 0.125, 0.0175, 0.0175, 8, true)
	_mounts.grip_left = grip_l + in_l * 0.06
	_mounts.grip_right = grip_r + in_r * 0.06
	# levers and perches
	for side: float in [-1.0, 1.0]:
		var grip: Vector3 = grip_l if side < 0.0 else grip_r
		var inward: Vector3 = in_l if side < 0.0 else in_r
		_use(Bone.STEER, M_DARK)
		_box(grip + inward * 0.15 + _perp * 0.012, Basis.IDENTITY, Vector3(0.03, 0.028, 0.03))
		_use(Bone.STEER, M_ALLOY)
		_path([grip + inward * 0.15 + _perp * 0.03, grip + inward * 0.10 + _perp * 0.062 - up * 0.008, grip + inward * 0.005 + _perp * 0.058 - up * 0.012], 0.005, 4)
	if crossbar:
		_use(Bone.STEER, M_DARK)
		var a: Vector3 = pts[1].lerp(pts[2], 0.3)
		var b: Vector3 = pts[pts.size() - 2].lerp(pts[pts.size() - 3], 0.3)
		_tube(a, b, 0.008, 0.008, 6)
		_use(Bone.STEER, M_ACCENT)
		_tube(a.lerp(b, 0.22), a.lerp(b, 0.78), 0.022, 0.022, 8, true)


# One wheel on its axle: tyre, rim, hub (or hub motor), spokes, brake disc.
func _wheel(bone: int, c: Vector3, radius: float, width: float, tire: int, kind: String, hub_motor_r: float,
		disc_r: float, disc_side: float) -> void:
	var bicycle := kind == "spoke_bicycle"
	var th := clampf(width + 0.005, 0.05, 0.105) if not bicycle else width
	var rim_r := radius - th
	var hw := width * 0.5
	var segs := 28
	# tyre: slick is round, knobby is square-shouldered
	var sq := [0.30, 0.38, 0.47][clampi(tire, 0, 2)] as float
	_use(bone, M_RUBBER)
	var tyre: Array = [
		Vector2(rim_r - 0.004, -hw * 0.62), Vector2(rim_r + th * 0.40, -hw), Vector2(radius - th * 0.22, -hw * (0.55 + sq)),
		Vector2(radius - 0.002, -hw * sq), Vector2(radius - 0.002, hw * sq), Vector2(radius - th * 0.22, hw * (0.55 + sq)),
		Vector2(rim_r + th * 0.40, hw), Vector2(rim_r - 0.004, hw * 0.62),
	]
	_revolve(c, tyre, segs, false)
	if tire == 2:
		# knobs: a ring of blocks on each shoulder (cheap, reads as tread)
		for k in 22:
			var ang := TAU * k / 22.0
			for side: float in [-1.0, 1.0]:
				var a2 := ang + (0.0 if side < 0.0 else PI / 22.0)
				var dir := Vector3(0, cos(a2), sin(a2))
				_box(c + dir * (radius - 0.004) + Vector3(side * hw * 0.52, 0, 0), Basis(Vector3.RIGHT, dir, Vector3.RIGHT.cross(dir)), Vector3(hw * 0.5, 0.012, 0.03))
	# rim
	_use(bone, M_ALLOY if not bicycle else M_DARK)
	var rim_d := 0.022 if bicycle else 0.03
	var rim: Array = [
		Vector2(rim_r + 0.006, -hw * 0.70), Vector2(rim_r + 0.006, hw * 0.70), Vector2(rim_r - rim_d * 0.5, hw * 0.62),
		Vector2(rim_r - rim_d, hw * 0.22), Vector2(rim_r - rim_d, -hw * 0.22), Vector2(rim_r - rim_d * 0.5, -hw * 0.62),
	]
	_revolve(c, rim, segs, true)
	# hub
	var hub_hw := 0.045 if bicycle else maxf(hw + 0.02, 0.06)
	var hub_r := 0.022 if bicycle else 0.038
	if kind == "cast":
		hub_r = 0.055
	_use(bone, M_DARK)
	if hub_motor_r > 0.0:
		_revolve(c, [Vector2(hub_r, -hub_hw), Vector2(hub_motor_r * 0.92, -hub_hw * 0.72), Vector2(hub_motor_r, -hub_hw * 0.45),
				Vector2(hub_motor_r, hub_hw * 0.45), Vector2(hub_motor_r * 0.92, hub_hw * 0.72), Vector2(hub_r, hub_hw)], 18, false)
		hub_r = hub_motor_r * 0.96
	else:
		_tube(c + Vector3(-hub_hw, 0, 0), c + Vector3(hub_hw, 0, 0), hub_r, hub_r, 10, true)
	# spokes
	var inner := rim_r - rim_d + 0.004
	if kind == "cast":
		_use(bone, M_ALLOY)
		for k in 6:
			var ang := TAU * k / 6.0
			var dir := Vector3(0, cos(ang), sin(ang))
			_beam(c + dir * hub_r * 0.8, c + dir * inner, 0.03, 0.028, 0.045, 0.022, 0.03)
	else:
		_use(bone, M_STEEL)
		var count := 24 if bicycle else 28
		var flange := hub_r * (1.0 if hub_motor_r > 0.0 else 1.5)
		if hub_motor_r <= 0.0:
			for side: float in [-1.0, 1.0]:
				_tube(c + Vector3(side * hub_hw * 0.62, 0, 0), c + Vector3(side * hub_hw * 0.72, 0, 0), flange, flange, 10, true)
		for k in count:
			var side := -1.0 if k % 2 == 0 else 1.0
			var a0 := TAU * k / float(count)
			var a1 := a0 + (0.42 if (k / 2) % 2 == 0 else -0.42) * (0.35 if hub_motor_r > 0.0 else 1.0)
			var from := c + Vector3(side * hub_hw * 0.66, cos(a1) * flange, sin(a1) * flange)
			var to := c + Vector3(side * 0.006, cos(a0) * inner, sin(a0) * inner)
			_tube(from, to, 0.0022 if bicycle else 0.003, 0.0022 if bicycle else 0.003, 3)
	# brake disc
	if disc_r > 0.0:
		_use(bone, M_STEEL)
		var dx := disc_side * (hub_hw * 0.9 if hub_motor_r <= 0.0 else hub_hw + 0.006)
		_revolve(c + Vector3(dx, 0, 0), [Vector2(disc_r * 0.62, -0.002), Vector2(disc_r, -0.002), Vector2(disc_r, 0.002), Vector2(disc_r * 0.62, 0.002)], 18, true)
		_use(bone, M_DARK)
		for k in 5:
			var ang := TAU * k / 5.0
			var dir := Vector3(0, cos(ang), sin(ang))
			_beam(c + Vector3(dx, 0, 0) + dir * hub_r * 0.7, c + Vector3(dx, 0, 0) + dir * disc_r * 0.66, 0.004, 0.014, 0.014)


# Chain / belt: two straight runs between the sprockets (same x).
func _chain(a: Vector3, ra: float, b: Vector3, rb: float) -> void:
	var dir := (b - a).normalized()
	var up := Vector3(0, dir.z, -dir.y)
	if up.y < 0.0:
		up = -up
	_beam(a + up * ra, b + up * rb, 0.008, 0.012, 0.012)
	_beam(a - up * ra, b - up * rb, 0.008, 0.012, 0.012)


# Coil-over: body and spring fixed at `hi` (chassis), shaft fixed at `lo` (swingarm).
func _shock(hi: Vector3, lo: Vector3, spring_r: float) -> void:
	var mid := hi.lerp(lo, 0.68)
	_use(Bone.CHASSIS, M_DARK)
	_tube(hi, mid, spring_r * 0.62, spring_r * 0.62, 8, true)
	_use(Bone.CHASSIS, M_SPRING)
	var n := 6
	for k in n:
		var a := hi.lerp(mid, (k + 0.25) / float(n))
		var b := hi.lerp(mid, (k + 0.75) / float(n))
		_tube(a, b, spring_r, spring_r, 8, true)
	_use(Bone.SWINGARM, M_STEEL)
	_tube(hi.lerp(lo, 0.45), lo, spring_r * 0.36, spring_r * 0.36, 6, true)
	_use(Bone.SWINGARM, M_DARK)
	_tube(lo + Vector3(-0.02, 0, 0), lo + Vector3(0.02, 0, 0), spring_r * 0.6, spring_r * 0.6, 8, true)


# Knurled stunt pegs on an axle, both sides.
func _axle_pegs(bone: int, c: Vector3, x0: float, length: float) -> void:
	for side: float in [-1.0, 1.0]:
		_use(bone, M_STEEL)
		_tube(c + Vector3(side * x0, 0, 0), c + Vector3(side * (x0 + length), 0, 0), 0.019, 0.019, 10, true)
		_use(bone, M_DARK)
		for k in 3:
			var x := x0 + length * (0.25 + 0.25 * k)
			_tube(c + Vector3(side * (x - 0.004), 0, 0), c + Vector3(side * (x + 0.004), 0, 0), 0.021, 0.021, 10, true)


# Guard following the tyre: an arc of thin sections about the axle.
# Angles are measured from straight up, positive towards the rear.
func _fender(bone: int, c: Vector3, radius: float, a0: float, a1: float, hw: float, segs: int) -> void:
	_bone = bone
	var rings: Array = []
	for k in segs + 1:
		var a := lerpf(a0, a1, k / float(segs))
		var dir := Vector3(0, cos(a), sin(a))
		var taper := 1.0 - 0.25 * absf(k / float(segs) - 0.5) * 2.0
		rings.append(_sec_at(c + dir * radius, dir, hw * taper * 0.8, hw * taper, 0.012, -0.02, 0.006))
	_loft(rings)


# ------------------------------------------------------------ primitives ----

func _use(bone: int, mat: Array) -> void:
	_bone = bone
	var c: Color = mat[0]
	_col = Color(c.r, c.g, c.b, float(mat[1]))
	_metal = mat[2]
	_emis = mat[3]
	_mask = mat[4]


func _v(p: Vector3, n: Vector3) -> int:
	_verts.append(p)
	_normals.append(n)
	_colors.append(_col)
	_uvs.append(Vector2(_metal, _emis))
	_custom.append(p.z)
	_custom.append(p.y + _com)
	_custom.append(_mask)
	_custom.append(0.0)
	_bones.append(_bone); _bones.append(0); _bones.append(0); _bones.append(0)
	_weights.append(1.0); _weights.append(0.0); _weights.append(0.0); _weights.append(0.0)
	return _verts.size() - 1


# Triangle facing away from `inside` (Godot: clockwise = front).
func _tri(a: int, b: int, c: int, inside: Vector3) -> void:
	var pa := _verts[a]
	var n := (_verts[b] - pa).cross(_verts[c] - pa)
	if n.length_squared() < 1e-16:
		return
	if n.dot((pa + _verts[b] + _verts[c]) / 3.0 - inside) > 0.0:
		_indices.append(a); _indices.append(c); _indices.append(b)
	else:
		_indices.append(a); _indices.append(b); _indices.append(c)


static func _side_of(dir: Vector3) -> Vector3:
	var ref := Vector3.RIGHT if absf(dir.x) < 0.9 else Vector3.UP
	return dir.cross(ref).normalized()


func _tube(a: Vector3, b: Vector3, ra: float, rb: float, sides: int, caps := false) -> void:
	var dir := b - a
	var length := dir.length()
	if length < 1e-5:
		return
	dir /= length
	var u := _side_of(dir)
	var w := dir.cross(u)
	var slope := (ra - rb) / length
	var first := _verts.size()
	for k in sides:
		var ang := TAU * k / float(sides)
		var radial := u * cos(ang) + w * sin(ang)
		var n := (radial + dir * slope).normalized()
		_v(a + radial * ra, n)
		_v(b + radial * rb, n)
	var mid := (a + b) * 0.5
	for k in sides:
		var i0 := first + k * 2
		var i1 := first + ((k + 1) % sides) * 2
		_tri(i0, i1, i1 + 1, mid)
		_tri(i0, i1 + 1, i0 + 1, mid)
	if caps:
		_disc(a, -dir, u, w, ra, sides, mid)
		_disc(b, dir, u, w, rb, sides, mid)


func _disc(c: Vector3, n: Vector3, u: Vector3, w: Vector3, radius: float, sides: int, inside: Vector3) -> void:
	var first := _verts.size()
	_v(c, n)
	for k in sides:
		var ang := TAU * k / float(sides)
		_v(c + (u * cos(ang) + w * sin(ang)) * radius, n)
	for k in sides:
		_tri(first, first + 1 + k, first + 1 + (k + 1) % sides, inside)


# Round tube through a list of points (mitred joints, end caps).
func _path(points: Array, radius: float, sides: int) -> void:
	var count := points.size()
	if count < 2:
		return
	var u := _side_of(((points[1] as Vector3) - (points[0] as Vector3)).normalized())
	var first := _verts.size()
	for i in count:
		var p: Vector3 = points[i]
		var t_in: Vector3 = (p - (points[i - 1] as Vector3)).normalized() if i > 0 else Vector3.ZERO
		var t_out: Vector3 = ((points[i + 1] as Vector3) - p).normalized() if i < count - 1 else Vector3.ZERO
		var t := (t_in + t_out).normalized()
		# keep the frame from twisting: project the previous side vector
		u = (u - t * u.dot(t)).normalized()
		var w := t.cross(u)
		var stretch := 1.0 / maxf(0.5, t.dot(t_out if i < count - 1 else t_in))
		for k in sides:
			var ang := TAU * k / float(sides)
			var radial := u * cos(ang) + w * sin(ang)
			_v(p + radial * radius * stretch, radial)
	for i in count - 1:
		var mid: Vector3 = ((points[i] as Vector3) + (points[i + 1] as Vector3)) * 0.5
		for k in sides:
			var a := first + i * sides + k
			var b := first + i * sides + (k + 1) % sides
			_tri(a, b, b + sides, mid)
			_tri(a, b + sides, a + sides, mid)


func _box(center: Vector3, basis: Basis, size: Vector3) -> void:
	var h := size * 0.5
	for axis in 3:
		for sgn: float in [-1.0, 1.0]:
			var n := basis[axis] * sgn
			var u := basis[(axis + 1) % 3] * h[(axis + 1) % 3]
			var w := basis[(axis + 2) % 3] * h[(axis + 2) % 3]
			var c := center + n * h[axis]
			var i := _v(c - u - w, n)
			_v(c + u - w, n)
			_v(c + u + w, n)
			_v(c - u + w, n)
			_tri(i, i + 1, i + 2, center)
			_tri(i, i + 2, i + 3, center)


# Box-section beam from a to b: `wide` across the bike (X), `deep` in the
# frame plane; optional different section at b.
func _beam(a: Vector3, b: Vector3, wide: float, deep: float, deep_b := -1.0, wide_b := -1.0, _unused := 0.0) -> void:
	var dir := b - a
	if dir.length_squared() < 1e-10:
		return
	dir = dir.normalized()
	var x := Vector3.RIGHT
	if absf(dir.x) > 0.9:
		x = Vector3.BACK
	var up := x.cross(dir).normalized()
	x = dir.cross(up).normalized()
	if deep_b < 0.0:
		deep_b = deep
	if wide_b < 0.0:
		wide_b = wide
	var rings: Array = []
	for end in 2:
		var o: Vector3 = a if end == 0 else b
		var hw := (wide if end == 0 else wide_b) * 0.5
		var hd := (deep if end == 0 else deep_b) * 0.5
		rings.append(PackedVector3Array([o - x * hw + up * hd, o + x * hw + up * hd, o + x * hw - up * hd, o - x * hw - up * hd]))
	_loft(rings, true, true)


# Cross-section in a vertical plane across the bike at body z, heights above
# the ground: rounded rectangle / trapezium, 8 points.
func _sec(z: float, top: float, bot: float, hw_top: float, hw_bot: float, rd: float) -> PackedVector3Array:
	return _sec_at(_g(z, 0.0), Vector3.UP, hw_top, hw_bot, top, bot, rd)


# Same in any plane: `o` + X * x + up * y.
func _sec_at(o: Vector3, up: Vector3, hw_top: float, hw_bot: float, top: float, bot: float, rd: float,
		x := Vector3.RIGHT) -> PackedVector3Array:
	rd = minf(rd, minf(minf(hw_top, hw_bot) * 0.9, (top - bot) * 0.45))
	return PackedVector3Array([
		o + x * (-hw_top + rd) + up * top, o + x * (hw_top - rd) + up * top,
		o + x * hw_top + up * (top - rd), o + x * hw_bot + up * (bot + rd),
		o + x * (hw_bot - rd) + up * bot, o + x * (-hw_bot + rd) + up * bot,
		o + x * -hw_bot + up * (bot + rd), o + x * -hw_top + up * (top - rd),
	])


# Skin over closed rings (same point count each). Smooth normals inside the
# loft unless `flat`; flat end caps.
func _loft(rings: Array, caps := true, flat := false) -> void:
	var n: int = (rings[0] as PackedVector3Array).size()
	var centres := PackedVector3Array()
	for ring: PackedVector3Array in rings:
		var c := Vector3.ZERO
		for p in ring:
			c += p
		centres.append(c / float(n))
	if flat:
		for i in rings.size() - 1:
			var r0: PackedVector3Array = rings[i]
			var r1: PackedVector3Array = rings[i + 1]
			var inside := (centres[i] + centres[i + 1]) * 0.5
			for j in n:
				var k := (j + 1) % n
				var nrm := (r1[j] - r0[j]).cross(r0[k] - r0[j])
				if nrm.dot((r0[j] + r0[k] + r1[j] + r1[k]) * 0.25 - inside) < 0.0:
					nrm = -nrm
				nrm = nrm.normalized()
				var a := _v(r0[j], nrm)
				_v(r0[k], nrm)
				_v(r1[k], nrm)
				_v(r1[j], nrm)
				_tri(a, a + 1, a + 2, inside)
				_tri(a, a + 2, a + 3, inside)
	else:
		var first := _verts.size()
		var first_index := _indices.size()
		for ring: PackedVector3Array in rings:
			for p in ring:
				_v(p, Vector3.ZERO)
		for i in rings.size() - 1:
			var inside := (centres[i] + centres[i + 1]) * 0.5
			for j in n:
				var a := first + i * n + j
				var b := first + i * n + (j + 1) % n
				_tri(a, b, b + n, inside)
				_tri(a, b + n, a + n, inside)
		_smooth(first, first_index)
	if caps:
		for end in 2:
			var ring: PackedVector3Array = rings[0] if end == 0 else rings[rings.size() - 1]
			var c := centres[0] if end == 0 else centres[centres.size() - 1]
			var other := centres[1] if end == 0 else centres[centres.size() - 2]
			var nrm := (c - other).normalized()
			var i0 := _v(c, nrm)
			for p in ring:
				_v(p, nrm)
			for j in n:
				_tri(i0, i0 + 1 + j, i0 + 1 + (j + 1) % n, other)


# Accumulated smooth normals for the vertices from `first` on, using the
# triangles from `first_index` on.
func _smooth(first: int, first_index: int) -> void:
	for t in range(first_index, _indices.size(), 3):
		var a := _indices[t]
		var b := _indices[t + 1]
		var c := _indices[t + 2]
		var nrm := (_verts[c] - _verts[a]).cross(_verts[b] - _verts[a])
		_normals[a] += nrm
		_normals[b] += nrm
		_normals[c] += nrm
	for i in range(first, _verts.size()):
		var nrm := _normals[i]
		_normals[i] = nrm.normalized() if nrm.length_squared() > 1e-20 else Vector3.UP


# Surface of revolution about the X axis through `c`. Profile points are
# (radius, x); `closed` joins the last profile point to the first.
func _revolve(c: Vector3, profile: Array, segs: int, closed: bool) -> void:
	var n := profile.size()
	var first := _verts.size()
	var first_index := _indices.size()
	var mid := Vector2.ZERO
	for q: Vector2 in profile:
		mid += q
	mid /= float(n)
	for k in segs:
		var ang := TAU * k / float(segs)
		for q: Vector2 in profile:
			_v(c + Vector3(q.y, cos(ang) * q.x, sin(ang) * q.x), Vector3.ZERO)
	var last := n if closed else n - 1
	for k in segs:
		var k1 := (k + 1) % segs
		var ang := TAU * (k + 0.5) / float(segs)
		var inside := c + Vector3(mid.y, cos(ang) * mid.x, sin(ang) * mid.x)
		for j in last:
			var a := first + k * n + j
			var b := first + k * n + (j + 1) % n
			var a1 := first + k1 * n + j
			var b1 := first + k1 * n + (j + 1) % n
			_tri(a, b, b1, inside)
			_tri(a, b1, a1, inside)
	_smooth(first, first_index)


# Flat-sided prism: polygon in the frame plane (points with x = 0), extruded
# to +-hw. `faces_only` skips the rim (decal panels).
func _prism(poly: Array, hw: float, faces_only := false) -> void:
	var centre := Vector3.ZERO
	for q: Vector3 in poly:
		centre += q
	centre /= float(poly.size())
	var n := poly.size()
	for side: float in [-1.0, 1.0]:
		var nrm := Vector3(side, 0, 0)
		var i0 := _v(centre + nrm * hw, nrm)
		for q: Vector3 in poly:
			_v(q + nrm * hw, nrm)
		for j in n:
			_tri(i0, i0 + 1 + j, i0 + 1 + (j + 1) % n, centre)
	if faces_only:
		return
	for j in n:
		var a: Vector3 = poly[j]
		var b: Vector3 = poly[(j + 1) % n]
		var edge := b - a
		var nrm := Vector3(0, edge.z, -edge.y).normalized()
		if nrm.dot((a + b) * 0.5 - centre) < 0.0:
			nrm = -nrm
		var i := _v(a + Vector3(-hw, 0, 0), nrm)
		_v(a + Vector3(hw, 0, 0), nrm)
		_v(b + Vector3(hw, 0, 0), nrm)
		_v(b + Vector3(-hw, 0, 0), nrm)
		_tri(i, i + 1, i + 2, centre)
		_tri(i, i + 2, i + 3, centre)


# Thin side panel: polygon in the frame plane placed at x, `thick` wide.
func _panel(poly: Array, x: float, thick: float) -> void:
	var moved: Array = []
	for q: Vector3 in poly:
		moved.append(q)
	var keep := _verts.size()
	_prism(moved, thick * 0.5)
	for i in range(keep, _verts.size()):
		_verts[i].x += x

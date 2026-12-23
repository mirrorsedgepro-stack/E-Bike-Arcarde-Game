class_name TrafficCarVisual
extends Node3D
## Visual of one traffic car: -Z forward, origin on the ground under the
## middle of the wheelbase. Uses the processed model when installed, else a
## placeholder box car of the same size (fresh clone).
##
##     var car := TrafficCarVisual.new()
##     car.model_id = TrafficModels.pick(rng)
##     car.paint = TrafficModels.PAINTS[rng.randi() % TrafficModels.PAINTS.size()]
##     add_child(car)
##     car.set_wheel_state(spin_radians, steer_radians)   # every frame, cheap
##     car.set_lights(headlights_on, braking, indicator)  # on change

# Preloaded (not the global class name) so this also works before the editor has
# rescanned the project for new class_names.
const Models := preload("res://vehicles/traffic_models.gd")

const INDICATOR_OFF := 0
const INDICATOR_LEFT := 1
const INDICATOR_RIGHT := 2

@export var model_id := "sedan_n"
## Body colour. Transparent = keep the model's own paint.
@export var paint := Color(0, 0, 0, 0)

var info: Dictionary = {}

var _loaded := false
var _wheels: Array[Node3D] = []
var _wheel_rest: Array[Basis] = []
var _front: Array[bool] = []
var _body_lods: Array[MeshInstance3D] = []
var _mat_head: StandardMaterial3D
var _proc_body: GeometryInstance3D     ## body of the procedural fallback car (TrafficCarMesh)
var _mat_tail: StandardMaterial3D

static var _paint_cache: Dictionary = {}


func _ready() -> void:
	info = Models.get_model(model_id)
	if info.is_empty():
		info = Models.get_model("sedan_n")
	if info.get("installed", false):
		_build_model()
	if not _loaded:
		_build_placeholder()
	set_lights(false, false, INDICATOR_OFF)


func is_model_loaded() -> bool:
	return _loaded


func get_wheel_count() -> int:
	return _wheels.size()


func get_triangle_count(lod := 0) -> int:
	var total := 0
	if lod < _body_lods.size() and _body_lods[lod].mesh != null:
		total += _count(_body_lods[lod].mesh)
	if lod < 2:
		for wheel in _wheels:
			if wheel is MeshInstance3D and (wheel as MeshInstance3D).mesh != null:
				total += _count((wheel as MeshInstance3D).mesh)
	return total


## Half extents box list for a physics proxy: [{centre: Vector3, size: Vector3}].
func get_collision_boxes() -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var boxes: Array = (info.get("collision", {}) as Dictionary).get("boxes", [])
	for box: Dictionary in boxes:
		out.append({"centre": _v3(box.get("centre")), "size": _v3(box.get("size"))})
	if out.is_empty():
		var h := float(info.height)
		out.append({"centre": Vector3(0.0, h * 0.5 + 0.08, 0.0), "size": Vector3(float(info.width), h - 0.16, float(info.length))})
	return out


## spin: wheel rotation in radians (accumulated distance / radius); steer: front wheel angle, + = left.
func set_wheel_state(spin: float, steer: float) -> void:
	for i in _wheels.size():
		var basis := Basis(Vector3.RIGHT, -spin)
		if _front[i]:
			basis = Basis(Vector3.UP, steer) * basis
		_wheels[i].basis = _wheel_rest[i] * basis


func set_lights(head: bool, brake: bool, _indicator := INDICATOR_OFF) -> void:
	if _proc_body != null:
		TrafficCarMesh.set_lights(_proc_body, head, brake)
	if _mat_head != null:
		_mat_head.emission_enabled = head
		_mat_head.emission = Color(1.0, 0.96, 0.86)
		_mat_head.emission_energy_multiplier = 3.0
	if _mat_tail != null:
		_mat_tail.emission_enabled = head or brake
		_mat_tail.emission = Color(1.0, 0.05, 0.03)
		_mat_tail.emission_energy_multiplier = 4.0 if brake else 0.8


func _build_model() -> void:
	var scene := load(Models.glb_path(model_id)) as PackedScene
	if scene == null:
		return
	var root := scene.instantiate() as Node3D
	if root == null:
		return
	add_child(root)
	var lod_at: Array = info.get("lod_distances_m", [0.0, 35.0, 110.0])
	var body_mat: StandardMaterial3D = null
	for lod in 3:
		var mi := root.find_child("Body_LOD%d" % lod, true, false) as MeshInstance3D
		if mi == null:
			continue
		mi.visibility_range_begin = float(lod_at[lod])
		mi.visibility_range_end = float(lod_at[lod + 1]) if lod + 1 < lod_at.size() else 0.0
		_body_lods.append(mi)
		for s in mi.mesh.get_surface_count():
			var mat := mi.mesh.surface_get_material(s) as StandardMaterial3D
			if mat == null:
				continue
			match String(mat.resource_name):
				Models.MATERIAL_HEAD:
					if _mat_head == null:
						_mat_head = mat.duplicate()
					mi.set_surface_override_material(s, _mat_head)
				Models.MATERIAL_TAIL:
					if _mat_tail == null:
						_mat_tail = mat.duplicate()
					mi.set_surface_override_material(s, _mat_tail)
				_:
					if body_mat == null:
						body_mat = _painted(mat)
					if body_mat != null:
						mi.set_surface_override_material(s, body_mat)
	var hide_at := float(info.get("wheels_hidden_beyond_m", 110.0))
	for wheel_name in Models.WHEEL_NODES:
		var wheel := root.find_child(wheel_name, true, false) as Node3D
		if wheel == null:
			continue
		if wheel is GeometryInstance3D:
			(wheel as GeometryInstance3D).visibility_range_end = hide_at
		_wheels.append(wheel)
		_wheel_rest.append(wheel.basis)
		_front.append(wheel_name in Models.FRONT_WHEELS)
	_loaded = not _body_lods.is_empty()


# Body material with the paint colour swapped in through the paint mask
# (one cached texture per model + colour, shared by every car using it).
#
# The material is returned at once with the model's own albedo; the painted
# texture is produced on a WorkerThreadPool thread and swapped in when it is
# ready (a frame or two with a warm disk cache, ~0.1 s per colour the first
# time), so no frame pays for it. Before: the 1024 x 1024 blend loop ran on
# the main thread, one colour per frame for the first seconds on a map.
# Disk cache: user://cache/paint/<model>_<colour>_<signature>.png.
func _painted(mat: StandardMaterial3D) -> StandardMaterial3D:
	if paint.a <= 0.0 or not info.has("paint_mask"):
		return null
	var key := "%s#%s" % [model_id, paint.to_html(false)]
	if _paint_cache.has(key):
		return _paint_cache[key]
	var src := _model_pixels(mat)
	if src.is_empty():
		return null
	var copy := mat.duplicate() as StandardMaterial3D
	_paint_cache[key] = copy
	var path := "%s/%s_%s_%s.png" % [PAINT_CACHE_DIR, model_id, paint.to_html(false), src["sig"]]
	if sync_paint:
		var tex := _bake(src, paint, path)
		if tex != null:
			copy.albedo_texture = tex
	else:
		paints_pending += 1
		var task := [0]
		# Static callable with copies: this node may be freed before the task runs.
		task[0] = WorkerThreadPool.add_task(TrafficCarVisual._bake_task.bind(src, paint, path, copy, task), false, "car paint")
	return copy


## Tests / tools: bake on the calling thread instead of a worker.
static var sync_paint := false
## Paint textures still being produced on worker threads.
static var paints_pending := 0
const PAINT_CACHE_DIR := "user://cache/paint"
const PAINT_CACHE_VERSION := 1
static var _model_src: Dictionary = {}     ## model id -> {a, m, w, h, sig} or {}


# Main thread, once per model: the albedo and the mask as raw bytes.
func _model_pixels(mat: StandardMaterial3D) -> Dictionary:
	if _model_src.has(model_id):
		return _model_src[model_id]
	var out := {}
	_model_src[model_id] = out
	var mask_path := "%s/%s/%s" % [Models.CARS_DIR, model_id, info.paint_mask]
	var mask_tex := load(mask_path) as Texture2D
	var albedo_tex := mat.albedo_texture
	if mask_tex == null or albedo_tex == null:
		return out
	var albedo := albedo_tex.get_image()
	var mask := mask_tex.get_image()
	if albedo == null or mask == null or albedo.is_empty() or mask.is_empty():
		return out
	albedo.decompress()
	mask.decompress()
	albedo.clear_mipmaps()
	mask.clear_mipmaps()
	albedo.convert(Image.FORMAT_RGB8)
	mask.convert(Image.FORMAT_L8)
	if mask.get_size() != albedo.get_size():
		mask.resize(albedo.get_width(), albedo.get_height(), Image.INTERPOLATE_BILINEAR)
	out["a"] = albedo.get_data()
	out["m"] = mask.get_data()
	out["w"] = albedo.get_width()
	out["h"] = albedo.get_height()
	out["sig"] = "%08x" % (hash([PAINT_CACHE_VERSION, out["w"], out["h"], hash(out["a"]), hash(out["m"])]) & 0xFFFFFFFF)
	return out


# Any thread. The painted albedo as a texture: from the disk cache, else
# blended here and written to it.
static func _bake(src: Dictionary, colour: Color, cache_path: String) -> ImageTexture:
	var w: int = src["w"]
	var h: int = src["h"]
	var img: Image = null
	if FileAccess.file_exists(cache_path):
		img = Image.load_from_file(cache_path)
		if img != null and (img.get_width() != w or img.get_height() != h):
			img = null
		if img != null and img.get_format() != Image.FORMAT_RGB8:
			img.convert(Image.FORMAT_RGB8)
	if img == null:
		var a: PackedByteArray = (src["a"] as PackedByteArray).duplicate()
		var m: PackedByteArray = src["m"]
		var r := int(colour.r8)
		var g := int(colour.g8)
		var b := int(colour.b8)
		for i in m.size():
			var wgt := m[i]
			if wgt > 8:
				var j := i * 3
				a[j] = (a[j] * (255 - wgt) + r * wgt) / 255
				a[j + 1] = (a[j + 1] * (255 - wgt) + g * wgt) / 255
				a[j + 2] = (a[j + 2] * (255 - wgt) + b * wgt) / 255
		img = Image.create_from_data(w, h, false, Image.FORMAT_RGB8, a)
		DirAccess.make_dir_recursive_absolute(PAINT_CACHE_DIR)
		img.save_png(cache_path)
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


static func _bake_task(src: Dictionary, colour: Color, cache_path: String, copy: StandardMaterial3D, task: Array) -> void:
	var tex := _bake(src, colour, cache_path)
	TrafficCarVisual._bake_done.call_deferred(copy, tex, task)


static func _bake_done(copy: StandardMaterial3D, tex: ImageTexture, task: Array) -> void:
	WorkerThreadPool.wait_for_task_completion(int(task[0]))
	paints_pending -= 1
	if tex != null:
		copy.albedo_texture = tex


# No user model installed: the procedural car of TrafficCarMesh (docs/ASSETS.md
# "Procedural NPC looks"). One shared material for every fallback car; paint
# and lights are per-instance shader parameters.
func _build_placeholder() -> void:
	var built := TrafficCarMesh.build_into(self, info, paint)
	_proc_body = built["body"]
	_wheels.assign(built["wheels"])
	_wheel_rest.assign(built["wheel_rest"])
	_front.assign(built["front"])


static func _count(mesh: Mesh) -> int:
	var total := 0
	for s in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		var idx: Variant = arrays[Mesh.ARRAY_INDEX]
		total += (idx.size() if idx != null else (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()) / 3
	return total


static func _v3(value: Variant) -> Vector3:
	if value is Array and (value as Array).size() >= 3:
		return Vector3(float(value[0]), float(value[1]), float(value[2]))
	return Vector3.ZERO

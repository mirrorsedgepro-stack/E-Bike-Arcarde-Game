class_name ModelBikeVisual
extends Node3D
## Shows a processed user bike model (scripts/models/process_user_models.sh)
## on an EBikeBody3D instead of PlayerBike's placeholder boxes.
##
##     var v := ModelBikeVisual.new()
##     v.model_id = "ronny"          # res://assets/models/bikes/ronny/ronny.glb + .json
##     bike.add_child(v)
##
## ASSET-OPTIONAL: when the files are not installed (fresh clone) the node
## does nothing and the placeholder stays; `is_model_loaded()` says which.
## The model's parts (Frame, Fork, ForkLower, FrontWheel, RearWheel, Swingarm)
## are posed every frame from the body's wheel transforms and steer angle.

const BIKES_DIR := "res://assets/models/bikes"
const PARTS: PackedStringArray = ["Frame", "Fork", "ForkLower", "FrontWheel", "RearWheel", "Swingarm"]

## Folder name under res://assets/models/bikes.
@export var model_id := ""
## Apply the model's measured wheelbase / wheel radii / head angle to the bike
## (set_spec + rebuild) so the physics matches what is drawn.
@export var override_spec := false
## Hide PlayerBike's placeholder ("Visual", except its Rider) while the model shows.
@export var hide_placeholder := true
## Multiplied into materials the model's json flags as tintable. White = as authored.
@export var tint := Color.WHITE: set = set_tint
## Hand-tuned rider mounts in the model frame ({grip_left: [x, y, z], ...,
## seat, tail, peg_left, peg_right}); they replace the measured ones in the
## model's json (BikeData.MODEL_BIKES carries them per roster bike).
var mounts_override: Dictionary = {}
## Uniform scale of the whole model about its origin (ground, midway between
## the axles). The processed files carry an ASSUMED size (their wheelbase comes
## from a config); a roster row corrects it here without re-processing, and
## sets the matching wheelbase / wheel radii in its spec overrides. Everything
## measured in the model's json (axles, pivots, mounts) is scaled with it;
## `mounts_override` and `fit` are in final metres.
var model_scale := 1.0
## Rider hardware the model lacks, drawn in code so the rider visibly holds
## and stands on something (BikeData.MODEL_BIKES `fit`):
##   handlebar   true: a bar with grips and levers through the grip mounts,
##               on a stem down to `bar_pivot`
##   bar_pivot   [x, y, z] a point on the steering column of that bar
##   bar_axis    [x, y, z] its direction (up the column). With these the
##               hands and the bar turn about the column instead of the
##               wheel's own steering axis (hub-centre steering).
##   bar_ratio   bar angle / wheel steer angle (default 1)
##   pegs        true: a footpeg under each peg mount
##   grips_on_chassis   true: the grips do not ride up and down with the front axle
var fit: Dictionary = {}

var info: Dictionary = {}

var _bike: Node3D
var _parts: Dictionary = {}
var _loaded := false
var _frame_offset := Vector3.ZERO
var _axle_front := Vector3.ZERO
var _axle_rear := Vector3.ZERO
var _steer_point := Vector3.ZERO
var _steer_axis := Vector3.UP
var _swing_pivot := Vector3.ZERO
var _tint_materials: Array[BaseMaterial3D] = []
var _mounts: RiderMounts
var _mount_timer := 0.0
var _hardware: Node3D            # procedural bar + pegs (fit)
var _bars: Node3D
var _bar_pivot := Vector3.ZERO
var _bar_axis := Vector3.UP
var _bar_ratio := 1.0
var _fit_key := ""


static func model_dir(id: String) -> String:
	return "%s/%s" % [BIKES_DIR, id]


static func is_installed(id: String) -> bool:
	return id != "" and ResourceLoader.exists("%s/%s.glb" % [model_dir(id), id]) \
			and FileAccess.file_exists("%s/%s.json" % [model_dir(id), id])


## Ids of the bike models installed in this project (empty on a fresh clone).
static func available_models() -> PackedStringArray:
	var out: PackedStringArray = []
	var dir := DirAccess.open(BIKES_DIR)
	if dir == null:
		return out
	for sub in dir.get_directories():
		if is_installed(sub):
			out.append(sub)
	out.sort()
	return out


static func read_info(id: String) -> Dictionary:
	var path := "%s/%s.json" % [model_dir(id), id]
	if not FileAccess.file_exists(path):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	return parsed if parsed is Dictionary else {}


func _ready() -> void:
	name = "ModelBike"
	_bike = get_parent() as Node3D
	_load()


func is_model_loaded() -> bool:
	return _loaded


func get_part(part: String) -> Node3D:
	return _parts.get(part) as Node3D


## Geometry measured from the model, as a patch for EBikeBody3D.get_spec():
## {wheelbase, head_angle_deg, fork_offset, front_wheel_radius, rear_wheel_radius}.
func get_spec_override() -> Dictionary:
	var patch: Dictionary = (info.get("spec_override", {}) as Dictionary).duplicate()
	if not is_equal_approx(model_scale, 1.0):
		for key: String in ["wheelbase", "fork_offset", "front_wheel_radius", "rear_wheel_radius"]:
			if patch.has(key):
				patch[key] = float(patch[key]) * model_scale
	return patch


## Where the model's axle sits in the bike's local frame (compare with
## get_wheel_rest_position: they agree when the spec override is applied).
func get_wheel_axle_local(wheel: int) -> Vector3:
	return _frame_offset + (_axle_front if wheel == 0 else _axle_rear)


func get_triangle_count(lod := 0) -> int:
	var total := 0
	for part: String in _parts:
		var mi := (_parts[part] as Node3D).get_node_or_null("%s_LOD%d" % [part, lod]) as MeshInstance3D
		if mi != null and mi.mesh != null:
			for s in mi.mesh.get_surface_count():
				var arrays := mi.mesh.surface_get_arrays(s)
				var idx: Variant = arrays[Mesh.ARRAY_INDEX]
				total += (idx.size() if idx != null else (arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array).size()) / 3
	return total


## Rider contact points in the bike's local frame, measured on the model.
func get_rider_mounts() -> RiderMounts:
	if not _loaded:
		return null
	if _mounts != null:
		return _mounts      # one instance, so a RiderRig can tell it already has it
	var m := RiderMounts.new()
	var src := _mount_points()
	m.grip_left = _frame_offset + src["grip_left"]
	m.grip_right = _frame_offset + src["grip_right"]
	m.peg_left = _frame_offset + src["peg_left"]
	m.peg_right = _frame_offset + src["peg_right"]
	m.seat = _frame_offset + src["seat"]
	m.tail_grab = _frame_offset + src["tail"]
	m.steer_pivot = _frame_offset + _steer_point
	m.steer_axis = _steer_axis
	m.grips_follow_front_axle = not _parts.has("ForkLower")
	if fit.has("bar_pivot"):
		# The bar has its own column: the hands turn about it, on the chassis.
		m.steer_pivot = _frame_offset + _v3(fit.get("bar_pivot"))
		m.steer_axis = _v3(fit.get("bar_axis"), _steer_axis).normalized()
		m.grips_follow_front_axle = false
	if fit.get("grips_on_chassis", false):
		m.grips_follow_front_axle = false
	_mounts = m
	return m


# Mount points in the (scaled) model frame: the measured ones times the scale,
# then the roster's hand-tuned ones (final metres).
func _mount_points() -> Dictionary:
	var out := {}
	var measured: Dictionary = info.get("mounts", {})
	for key: String in ["grip_left", "grip_right", "peg_left", "peg_right", "seat", "tail"]:
		out[key] = _v3(measured.get(key)) * model_scale
	for key: Variant in mounts_override:
		if out.has(str(key)):
			out[str(key)] = _v3(mounts_override[key])
	return out


## Re-seats the model on the bike after its spec changed (wheel rest
## positions moved) and re-derives the rider mounts.
func refit() -> void:
	if not _loaded:
		return
	var old := _mounts
	_mounts = null
	_place_frame()
	_build_hardware()
	if _bike != null:
		BikeVisuals.release_mounts(_bike, old)
		BikeVisuals.push_mounts(_bike, get_rider_mounts())
		if _bike.has_method(&"get_wheel_transform"):
			apply_pose(_bike.get_wheel_transform(0), _bike.get_wheel_transform(1), _bike.get_steer_angle())


func set_tint(value: Color) -> void:
	tint = value
	for mat in _tint_materials:
		mat.albedo_color = value


## Poses the parts. Transforms are in the bike's local frame, as returned by
## EBikeBody3D.get_wheel_transform(); `steer` is get_steer_angle().
func apply_pose(front: Transform3D, rear: Transform3D, steer: float) -> void:
	if not _loaded:
		return
	var turn := Basis(_steer_axis, -steer)
	var axle_to_pivot := _steer_point - _axle_front
	var k := model_scale
	if _parts.has("FrontWheel"):
		(_parts["FrontWheel"] as Node3D).transform = Transform3D(front.basis.scaled(Vector3(k, k, k)), front.origin)
	if _parts.has("RearWheel"):
		(_parts["RearWheel"] as Node3D).transform = Transform3D(rear.basis.scaled(Vector3(k, k, k)), rear.origin)
	var turn_k := turn.scaled(Vector3(k, k, k))
	var follow := Transform3D(turn_k, front.origin + turn * axle_to_pivot)
	if _parts.has("ForkLower"):
		# Telescopic fork: the lowers ride with the axle, the uppers and bars stay on the frame.
		(_parts["ForkLower"] as Node3D).transform = follow
		if _parts.has("Fork"):
			(_parts["Fork"] as Node3D).transform = Transform3D(turn_k, _frame_offset + _steer_point)
	elif _parts.has("Fork"):
		(_parts["Fork"] as Node3D).transform = follow
	if _parts.has("Swingarm"):
		var pivot := _frame_offset + _swing_pivot
		var rest := _axle_rear - _swing_pivot
		var now := rear.origin - pivot
		var angle := atan2(now.y, now.z) - atan2(rest.y, rest.z)
		(_parts["Swingarm"] as Node3D).transform = Transform3D(Basis(Vector3.RIGHT, -angle).scaled(Vector3(k, k, k)), pivot)
	if _bars != null:
		var bar_turn := Basis(_bar_axis, -steer * _bar_ratio)
		var bar_pivot := _frame_offset + _bar_pivot
		_bars.transform = Transform3D(bar_turn, bar_pivot - bar_turn * bar_pivot)


func _process(delta: float) -> void:
	if _loaded and _bike != null and _bike.has_method(&"get_wheel_transform"):
		apply_pose(_bike.get_wheel_transform(0), _bike.get_wheel_transform(1), _bike.get_steer_angle())
		if hide_placeholder:
			_hide_placeholder()
		_mount_timer -= delta
		if _mount_timer <= 0.0 and (_mounts != null or not mounts_override.is_empty()):
			# Roster bike: keep the RiderRig on the tuned mounts (it may be added after us).
			_mount_timer = 0.25
			BikeVisuals.push_mounts(_bike, get_rider_mounts())


func _load() -> void:
	_loaded = false
	if not is_installed(model_id):
		return
	info = read_info(model_id)
	var scene := load("%s/%s.glb" % [model_dir(model_id), model_id]) as PackedScene
	if scene == null or info.is_empty():
		return
	var root := scene.instantiate() as Node3D
	if root == null:
		return
	add_child(root)
	var lod_at: Array = info.get("lod_distances_m", [0.0, 18.0, 60.0])
	var tintable := {}
	var mats: Dictionary = info.get("materials", {})
	for mat_name: String in mats:
		if (mats[mat_name] as Dictionary).get("tintable", false):
			tintable[mat_name] = true
	for part in PARTS:
		var node := root.find_child(part, true, false) as Node3D
		if node == null:
			continue
		# Re-parent under this node so poses are plain local transforms.
		node.get_parent().remove_child(node)
		add_child(node)
		_parts[part] = node
		for lod in 3:
			var mi := node.get_node_or_null("%s_LOD%d" % [part, lod]) as MeshInstance3D
			if mi == null:
				continue
			mi.visibility_range_begin = float(lod_at[lod]) if lod < lod_at.size() else 0.0
			mi.visibility_range_end = float(lod_at[lod + 1]) if lod + 1 < lod_at.size() else 0.0
			if not tintable.is_empty() and mi.mesh != null:
				for s in mi.mesh.get_surface_count():
					var mat := mi.mesh.surface_get_material(s) as BaseMaterial3D
					if mat != null and tintable.has(String(mat.resource_name)):
						var copy := _tint_copy(mat)
						mi.set_surface_override_material(s, copy)
	root.queue_free()
	var axles: Dictionary = info.get("axles", {})
	_axle_front = _v3(axles.get("front")) * model_scale
	_axle_rear = _v3(axles.get("rear")) * model_scale
	var sa: Dictionary = info.get("steer_axis", {})
	_steer_point = _v3(sa.get("point")) * model_scale
	_steer_axis = _v3(sa.get("direction"), Vector3.UP).normalized()
	_swing_pivot = _v3(info.get("swing_pivot")) * model_scale
	_loaded = not _parts.is_empty()
	if not _loaded:
		return
	if override_spec and _bike != null and _bike.has_method(&"set_spec"):
		_apply_spec()
	_place_frame()
	_build_hardware()
	set_tint(tint)
	if _bike != null and not has_meta(BikeVisuals.MANAGED):
		BikeVisuals.refresh(_bike)      # added by hand: the procedural bike steps aside
	if _bike != null and _bike.has_method(&"get_wheel_transform"):
		apply_pose(_bike.get_wheel_transform(0), _bike.get_wheel_transform(1), _bike.get_steer_angle())


func _tint_copy(mat: BaseMaterial3D) -> BaseMaterial3D:
	for existing in _tint_materials:
		if existing.resource_name == mat.resource_name:
			return existing
	var copy := mat.duplicate() as BaseMaterial3D
	_tint_materials.append(copy)
	return copy


func _apply_spec() -> void:
	var spec: Dictionary = _bike.get_spec()
	var patch := get_spec_override()
	var geo: Dictionary = spec.get("geo", {})
	for key: String in ["wheelbase", "head_angle_deg", "fork_offset"]:
		if patch.has(key):
			geo[key] = float(patch[key])
	spec["geo"] = geo
	for pair: Array in [["front_wheel", "front_wheel_radius"], ["rear_wheel", "rear_wheel_radius"]]:
		if patch.has(pair[1]) and spec.has(pair[0]):
			var wheel: Dictionary = spec[pair[0]]
			wheel["radius"] = float(patch[pair[1]])
			spec[pair[0]] = wheel
	_bike.set_spec(spec)
	if _bike.has_method(&"rebuild"):
		_bike.rebuild()


# Frame placement: the model's axles onto the physics wheels' rest positions.
func _place_frame() -> void:
	_frame_offset = Vector3.ZERO
	if _bike != null and _bike.has_method(&"get_wheel_rest_position"):
		var front: Vector3 = _bike.get_wheel_rest_position(0)
		var rear: Vector3 = _bike.get_wheel_rest_position(1)
		_frame_offset = (front + rear) * 0.5 - (_axle_front + _axle_rear) * 0.5
		_frame_offset.x = 0.0
	if _parts.has("Frame"):
		(_parts["Frame"] as Node3D).transform = Transform3D(Basis.from_scale(Vector3.ONE * model_scale), _frame_offset)


# ------------------------------------------------------------- hardware -----

# The bar and pegs of `fit`, built from the mounts (so the hands and feet are
# on them by construction). A handful of primitive meshes, two materials.
func _build_hardware() -> void:
	var key := var_to_str([fit, mounts_override, model_scale, _frame_offset])
	if key == _fit_key:
		return
	_fit_key = key
	if _hardware != null:
		remove_child(_hardware)
		_hardware.queue_free()
		_hardware = null
		_bars = null
	if not fit.get("handlebar", false) and not fit.get("pegs", false):
		return
	_hardware = Node3D.new()
	_hardware.name = "RiderHardware"
	add_child(_hardware)
	var src := _mount_points()
	var metal := StandardMaterial3D.new()
	metal.albedo_color = Color(0.12, 0.12, 0.13)
	metal.metallic = 0.7
	metal.roughness = 0.42
	var rubber := StandardMaterial3D.new()
	rubber.albedo_color = Color(0.03, 0.03, 0.032)
	rubber.roughness = 0.92
	var steel := StandardMaterial3D.new()
	steel.albedo_color = Color(0.72, 0.73, 0.76)
	steel.metallic = 0.9
	steel.roughness = 0.3
	if fit.get("handlebar", false):
		_bars = Node3D.new()
		_bars.name = "Bars"
		_hardware.add_child(_bars)
		var gl: Vector3 = _frame_offset + src["grip_left"]
		var gr: Vector3 = _frame_offset + src["grip_right"]
		_bar_pivot = _v3(fit.get("bar_pivot"), _steer_point)
		_bar_axis = _v3(fit.get("bar_axis"), _steer_axis).normalized()
		_bar_ratio = float(fit.get("bar_ratio", 1.0))
		var pivot := _frame_offset + _bar_pivot
		var centre := (gl + gr) * 0.5
		# the clamp: the point of the column nearest to the bar's centre
		var clamp_pt := pivot + _bar_axis * (centre - pivot).dot(_bar_axis)
		var fwd := Vector3.RIGHT.cross(_bar_axis).normalized()      # along the bike, in the column's plane
		if fwd.z > 0.0:
			fwd = -fwd
		for side: float in [-1.0, 1.0]:
			var grip: Vector3 = gl if side < 0.0 else gr
			var outward := Vector3(side, 0.0, 0.0)
			var inner := grip - outward * 0.075          # inner end of the grip rubber
			var bend := clamp_pt + outward * 0.05 + (inner - clamp_pt) * Vector3(0.45, 0.9, 0.9)
			_rod(_bars, clamp_pt + outward * 0.02, bend, 0.013, metal)
			_rod(_bars, bend, inner, 0.012, metal)
			_rod(_bars, inner, grip + outward * 0.065, 0.0175, rubber)        # the grip: 14 cm, centred on the mount
			_rod(_bars, grip + outward * 0.065, grip + outward * 0.073, 0.02, metal)     # bar end
			# perch + lever in front of the grip
			var perch := inner - outward * 0.02
			_rod(_bars, perch - outward * 0.012, perch + outward * 0.012, 0.019, metal)
			_rod(_bars, perch + fwd * 0.03, grip + outward * 0.03 + fwd * 0.058 - _bar_axis * 0.01, 0.005, steel)
		# clamp block and stem down the column
		_rod(_bars, clamp_pt - Vector3(0.045, 0, 0), clamp_pt + Vector3(0.045, 0, 0), 0.024, metal)
		_rod(_bars, clamp_pt, pivot, 0.02, metal)
	if fit.get("pegs", false):
		for name_key: String in ["peg_left", "peg_right"]:
			var peg: Vector3 = _frame_offset + src[name_key]
			var side := signf(peg.x) if absf(peg.x) > 0.001 else 1.0
			var top := peg - Vector3(0.0, 0.014, 0.0)          # the mount is the top of the peg
			var root := Vector3(side * maxf(absf(peg.x) - 0.11, 0.03), top.y - 0.02, top.z)
			_rod(_hardware, root, top - Vector3(side * 0.045, 0, 0), 0.012, metal)
			_rod(_hardware, top - Vector3(side * 0.045, 0, 0), top + Vector3(side * 0.05, 0, 0), 0.014, steel)
			_rod(_hardware, top + Vector3(side * 0.05, 0, 0), top + Vector3(side * 0.056, 0, 0), 0.018, metal)


func _rod(parent: Node3D, a: Vector3, b: Vector3, radius: float, mat: Material) -> void:
	var length := a.distance_to(b)
	if length < 0.0005:
		return
	var mesh := CylinderMesh.new()
	mesh.top_radius = radius
	mesh.bottom_radius = radius
	mesh.height = length
	mesh.radial_segments = 10
	mesh.rings = 1
	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	mi.material_override = mat
	mi.visibility_range_end = 45.0
	var y := (b - a) / length
	var x := y.cross(Vector3.FORWARD)
	if x.length_squared() < 0.001:
		x = y.cross(Vector3.RIGHT)
	x = x.normalized()
	mi.transform = Transform3D(Basis(x, y, x.cross(y)), (a + b) * 0.5)
	parent.add_child(mi)


func _hide_placeholder() -> void:
	_set_placeholder_visible(false)


func _exit_tree() -> void:
	if _loaded and _bike != null and is_instance_valid(_bike):
		BikeVisuals.release_mounts(_bike, _mounts)
	if _loaded and hide_placeholder and _bike != null:
		_set_placeholder_visible(true)
	if _loaded and _bike != null and is_instance_valid(_bike) and not has_meta(BikeVisuals.MANAGED) and _bike.is_inside_tree():
		_loaded = false
		BikeVisuals.refresh.call_deferred(_bike)


# PlayerBike names its placeholder root "Visual"; after a rebuild() the new one
# is auto-renamed (the old one is still in the tree, queued for deletion), so
# also recognise it by its WheelFront child.
func _set_placeholder_visible(shown: bool) -> void:
	for node in _bike.get_children():
		if node == self or not (node is Node3D) or node.is_queued_for_deletion():
			continue
		if not String(node.name).contains("Visual") and node.get_node_or_null(^"WheelFront") == null:
			continue
		for child in node.get_children():
			if child is Node3D and child.name != &"Rider" and (child as Node3D).visible != shown:
				(child as Node3D).visible = shown


static func _v3(value: Variant, fallback := Vector3.ZERO) -> Vector3:
	if value is Array and (value as Array).size() >= 3:
		return Vector3(float(value[0]), float(value[1]), float(value[2]))
	return fallback

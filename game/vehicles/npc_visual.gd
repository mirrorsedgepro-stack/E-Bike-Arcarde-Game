class_name NpcVisual
extends Node3D
## What one replicated NPC looks like: built by NpcVisual.build(proxy) (the
## NetWorldView.npc_visual_builder hook) and driven every frame by
## update_from_proxy(). Same node for the in-process world and for a server.
##
##   NPC_CAR         TrafficCarVisual, model + paint from the id hash
##   NPC_VAN / BUS   primitive body with the same wheel / light behaviour
##   NPC_POLICE_CAR  car in a white / blue two-tone with a strobing roof bar
##   NPC_POLICE_HWP  darker, lower "pursuit" variant of the same
##   NPC_POLICE_BIKE trail bike + rider from primitives, small strobe
##   NPC_POLICE_HELI fuselage, boom, spinning rotor (PursuitClient adds the HeliSearchlight)
##   NPC_ROADBLOCK   one parked police car, angled across the lane
##   NPC_PEDESTRIAN  nothing here: PedCrowdRenderer draws them
##
## The livery is generic (plain colour blocks, no crest, no wording).
## Record flags: NF_LIGHTS = headlights (traffic) / roof bar (police),
## NF_BRAKE, NF_INDICATOR_L/R, NF_SIREN (two-tone audio), NF_SPOTLIGHT.

const P := preload("res://net/net_protocol.gd")
const LIGHTBAR := preload("res://vfx/police_lightbar.gd")
const INDICATOR_HZ := 1.5
## Projected strobe lights (two OmniLight3D per bar) only this close.
const SIREN_MAX_DISTANCE := 220.0

static var _shared: Dictionary = {}          ## name -> Material / Mesh / AudioStream
## Live sirens; only the nearest few are audible (set by NpcPresenter).
static var sirens_playing := 0
const MAX_SIRENS := 3
const POLICE_WHITE := Color(0.93, 0.94, 0.95)
const POLICE_DARK := Color(0.1, 0.13, 0.2)

var npc_type := -1
var entity_id := 0
var car: TrafficCarVisual
var lightbar: Node3D

var _info: Dictionary = {}
var _wheels: Array[Node3D] = []
var _front: Array[bool] = []
var _wheel_radius := 0.33
var _spin := 0.0
var _mat_head: StandardMaterial3D
var _mat_tail: StandardMaterial3D
var _ind_l: Array[MeshInstance3D] = []
var _ind_r: Array[MeshInstance3D] = []
var _rotor: Node3D
var _tail_rotor: Node3D
var _siren: AudioStreamPlayer3D
var _siren_on := false
var _flags := -1
var _blink := 0.0
var _blink_on := false


## NetWorldView.npc_visual_builder: `view.npc_visual_builder = NpcVisual.build`.
static func build(proxy: NpcProxy) -> Node3D:
	if proxy.npc_type == P.NPC_PEDESTRIAN:
		return null
	var v := NpcVisual.new()
	v.npc_type = proxy.npc_type
	v.entity_id = proxy.entity_id
	v.name = "Visual"
	v._construct()
	return v


## Stable per-id pseudo random number (models, paints): the same NPC looks
## the same on every client.
static func id_hash(id: int, salt: int = 0) -> int:
	var h := (id * 2654435761 + salt * 40503 + 0x9E3779B9) & 0xFFFFFFFF
	h ^= h >> 15
	h = (h * 2246822519) & 0xFFFFFFFF
	h ^= h >> 13
	return h


## Traffic model id for an NPC id: weighted like TrafficModels.pick().
static func model_for(id: int) -> String:
	var ids := TrafficModels.ids()
	var total := 0.0
	for m: String in ids:
		total += float(TrafficModels.get_model(m).get("weight", 1.0))
	var roll := (id_hash(id, 1) % 10000) / 10000.0 * total
	for m: String in ids:
		roll -= float(TrafficModels.get_model(m).get("weight", 1.0))
		if roll <= 0.0:
			return m
	return ids[0]


## Asks for one not yet built (model, paint) body texture per call. Call once
## per frame after loading, under `parent`, until it returns false. The
## texture itself is baked on a worker thread (TrafficCarVisual._painted, with
## a disk cache), so a step costs one hidden car instance, not 0.1 s.
static func prewarm_step(parent: Node) -> bool:
	var combos: Array = _shared.get("prewarm", [])
	if not _shared.has("prewarm"):
		for m: String in TrafficModels.installed_ids():
			for c: Color in TrafficModels.PAINTS:
				combos.append([m, c])
		if TrafficModels.is_installed("sedan_n"):
			combos.append(["sedan_n", POLICE_WHITE])
			combos.append(["sedan_n", POLICE_DARK])
		_shared["prewarm"] = combos
	if combos.is_empty():
		return _prewarm_type(parent)
	var combo: Array = combos.pop_back()
	var v := TrafficCarVisual.new()
	v.model_id = combo[0]
	v.paint = combo[1]
	v.visible = false
	parent.add_child(v)          # _ready builds the model and fills the paint cache
	v.queue_free()
	return true


# After the paints: one visual of every type that is not on the street at the
# start (police units, van, bus), built and DRAWN once - 1 : 100, 25 m in front
# of the camera, lights on, for a few frames. Its meshes, materials and render
# pipelines are then on the GPU and the siren stream exists; without this the
# first patrol car of the first pursuit cost 10 - 13 ms of construction and a
# 45 - 50 ms frame when it was first drawn (docs/PERFORMANCE.md).
static func _prewarm_type(parent: Node) -> bool:
	if not _shared.has("prewarm_types"):
		_shared["prewarm_types"] = [P.NPC_POLICE_HELI, P.NPC_POLICE_BIKE, P.NPC_POLICE_HWP, P.NPC_BUS, P.NPC_VAN, P.NPC_POLICE_CAR]
	var types: Array = _shared["prewarm_types"]
	if types.is_empty() or DisplayServer.get_name() == "headless":
		return false
	var cam := parent.get_viewport().get_camera_3d() if parent.is_inside_tree() else null
	if cam == null:
		return true                 # no camera yet: try again next frame
	var v := NpcVisual.new()
	v.npc_type = types.pop_back()
	v.entity_id = 1
	v.name = "Prewarm"
	v._construct()
	v.top_level = true
	parent.add_child(v)
	v.global_transform = Transform3D(Basis.IDENTITY.scaled(Vector3.ONE * 0.01),
			cam.global_position - cam.global_transform.basis.z * 25.0)
	if v.lightbar != null:
		v.lightbar.set(&"running", true)
	parent.get_tree().create_timer(0.25).timeout.connect(v.queue_free)
	return not types.is_empty()


func _construct() -> void:
	match npc_type:
		P.NPC_CAR:
			_add_car(model_for(entity_id), TrafficModels.PAINTS[id_hash(entity_id, 2) % TrafficModels.PAINTS.size()])
		P.NPC_VAN:
			_build_boxy(Vector3(1.95, 2.0, 5.2), 0.36, 3.2, [Color(0.9, 0.9, 0.88), Color(0.55, 0.57, 0.6), Color(0.15, 0.25, 0.45)][id_hash(entity_id, 2) % 3], false)
		P.NPC_BUS:
			_build_boxy(Vector3(2.5, 3.0, 11.2), 0.48, 5.9, [Color(0.82, 0.3, 0.12), Color(0.2, 0.45, 0.3), Color(0.85, 0.82, 0.7)][id_hash(entity_id, 2) % 3], true)
		P.NPC_POLICE_CAR, P.NPC_ROADBLOCK:
			_add_car("sedan_n", POLICE_WHITE)
			_add_livery(Color(0.07, 0.2, 0.55))
			_add_lightbar(Vector3(0.0, float(_info.height) + 0.06, 0.15), 1.1)
		P.NPC_POLICE_HWP:
			_add_car("sedan_n", POLICE_DARK)
			_add_livery(Color(0.85, 0.75, 0.1))
			_add_lightbar(Vector3(0.0, float(_info.height) + 0.06, 0.15), 1.1)
		P.NPC_POLICE_BIKE:
			_build_trail_bike()
		P.NPC_POLICE_HELI:
			_build_heli()
	if npc_type >= P.NPC_POLICE_CAR and npc_type != P.NPC_ROADBLOCK:
		_siren = AudioStreamPlayer3D.new()
		_siren.stream = _siren_stream()
		_siren.unit_size = 14.0 if npc_type != P.NPC_POLICE_HELI else 40.0
		_siren.max_distance = SIREN_MAX_DISTANCE
		_siren.volume_db = -9.0
		# With the audio director (game/audio/game_audio.gd) this player is the
		# fallback only: the director voices sirens itself and turns this one down.
		if AudioServer.get_bus_index(&"SFX") >= 0:
			_siren.bus = &"SFX"
		_siren.attenuation_filter_cutoff_hz = 6000.0
		_siren.doppler_tracking = AudioStreamPlayer3D.DOPPLER_TRACKING_DISABLED
		add_child(_siren)


func _exit_tree() -> void:
	if _siren_on:
		_siren_on = false
		sirens_playing -= 1


# ------------------------------------------------------------- per frame ----

func update_from_proxy(proxy: NpcProxy, delta: float) -> void:
	var speed := proxy.speed
	if not _wheels.is_empty() or car != null:
		_spin = fposmod(_spin + speed * delta / _wheel_radius, TAU)
		if car != null:
			car.set_wheel_state(_spin, proxy.steer)
		else:
			for i: int in _wheels.size():
				var b := Basis(Vector3.RIGHT, -_spin)
				if _front[i]:
					b = Basis(Vector3.UP, proxy.steer) * b
				_wheels[i].basis = b
	if _rotor != null:
		_rotor.rotate_y(delta * 38.0)
		_tail_rotor.rotate_x(delta * 60.0)
	var flags := proxy.flags
	if flags != _flags:
		_flags = flags
		_apply_flags(flags)
	if (flags & (P.NF_INDICATOR_L | P.NF_INDICATOR_R)) != 0:
		_blink += delta * INDICATOR_HZ
		if _blink >= 1.0:
			_blink -= 1.0
		var on := _blink < 0.5
		if on != _blink_on:
			_blink_on = on
			_show_indicators(flags, on)


func _apply_flags(flags: int) -> void:
	var police := npc_type >= P.NPC_POLICE_CAR
	var lights := (flags & P.NF_LIGHTS) != 0
	var brake := (flags & P.NF_BRAKE) != 0
	# Police: NF_LIGHTS is the roof bar; their headlights follow it.
	if car != null:
		car.set_lights(lights, brake)
	elif _mat_head != null:
		_mat_head.emission_energy_multiplier = 3.0 if lights else 0.0
		_mat_tail.emission_energy_multiplier = 4.0 if brake else (0.8 if lights else 0.0)
	if lightbar != null:
		var run := police and (flags & (P.NF_LIGHTS | P.NF_SIREN)) != 0
		lightbar.set(&"running", run)
	if _siren != null:
		var want := (flags & P.NF_SIREN) != 0
		if want and not _siren_on and sirens_playing < MAX_SIRENS:
			_siren_on = true
			sirens_playing += 1
			_siren.play(fmod(entity_id * 0.37, 1.2))
		elif not want and _siren_on:
			_siren_on = false
			sirens_playing -= 1
			_siren.stop()
	if (flags & (P.NF_INDICATOR_L | P.NF_INDICATOR_R)) == 0:
		_blink = 0.0
		_blink_on = false
		_show_indicators(0, false)


func _show_indicators(flags: int, on: bool) -> void:
	var l := on and (flags & P.NF_INDICATOR_L) != 0
	var r := on and (flags & P.NF_INDICATOR_R) != 0
	for m: MeshInstance3D in _ind_l:
		m.visible = l
	for m: MeshInstance3D in _ind_r:
		m.visible = r


# ----------------------------------------------------------------- build ----

func _add_car(model_id: String, paint: Color) -> void:
	car = TrafficCarVisual.new()
	car.model_id = model_id
	car.paint = paint
	add_child(car)                 # not in the tree yet: TrafficCarVisual builds in _ready
	_info = TrafficModels.get_model(model_id)
	_wheel_radius = float(_info.get("wheel_radius", 0.33))
	_add_indicators(float(_info.get("width", 1.83)), float(_info.get("length", 4.7)), float(_info.get("height", 1.45)) * 0.46)


func _add_indicators(width: float, length: float, y: float) -> void:
	var mesh: BoxMesh = _shared.get("ind_mesh")
	if mesh == null:
		mesh = BoxMesh.new()
		mesh.size = Vector3(0.16, 0.1, 0.08)
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(1.0, 0.55, 0.0)
		mat.emission_enabled = true
		mat.emission = Color(1.0, 0.5, 0.0)
		mat.emission_energy_multiplier = 5.0
		mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
		mesh.material = mat
		_shared["ind_mesh"] = mesh
	# Forward is -Z; the vehicle's left is -X.
	for side: int in [-1, 1]:
		for end: int in [-1, 1]:
			var mi := MeshInstance3D.new()
			mi.mesh = mesh
			mi.position = Vector3(side * (width * 0.5 - 0.1), y, end * (length * 0.5 + 0.01))
			mi.visible = false
			mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			mi.visibility_range_end = 90.0
			add_child(mi)
			if side < 0:
				_ind_l.append(mi)
			else:
				_ind_r.append(mi)


# Colour band along both sides + bonnet block: reads as "police" from any angle.
func _add_livery(colour: Color) -> void:
	var key := "livery_%s" % colour.to_html(false)
	var mat: StandardMaterial3D = _shared.get(key)
	if mat == null:
		mat = StandardMaterial3D.new()
		mat.albedo_color = colour
		mat.roughness = 0.45
		_shared[key] = mat
	var w := float(_info.width)
	var l := float(_info.length)
	var h := float(_info.height)
	for side: int in [-1, 1]:
		_box(Vector3(0.03, h * 0.16, l * 0.62), Vector3(side * (w * 0.5 + 0.005), h * 0.47, 0.05), mat, 120.0)
	_box(Vector3(w * 0.7, 0.02, l * 0.16), Vector3(0.0, h * 0.63, -l * 0.33), mat, 120.0)


func _add_lightbar(pos: Vector3, width: float) -> void:
	var bar := LIGHTBAR.new() as Node3D
	bar.position = pos
	bar.scale = Vector3(width / 1.1, 1.0, 1.0)
	bar.set(&"running", false)
	bar.set(&"light_cull_distance", 70.0)
	add_child(bar)
	lightbar = bar


func _build_boxy(size: Vector3, wheel_r: float, wheelbase: float, colour: Color, bus: bool) -> void:
	_wheel_radius = wheel_r
	var body := StandardMaterial3D.new()
	body.albedo_color = colour
	body.roughness = 0.5
	body.metallic = 0.1
	var glass: StandardMaterial3D = _shared.get("glass")
	if glass == null:
		glass = StandardMaterial3D.new()
		glass.albedo_color = Color(0.05, 0.07, 0.09)
		glass.roughness = 0.15
		_shared["glass"] = glass
	_mat_head = StandardMaterial3D.new()
	_mat_head.albedo_color = Color(0.9, 0.9, 0.88)
	_mat_head.emission_enabled = true
	_mat_head.emission = Color(1.0, 0.96, 0.86)
	_mat_head.emission_energy_multiplier = 0.0
	_mat_tail = StandardMaterial3D.new()
	_mat_tail.albedo_color = Color(0.45, 0.02, 0.02)
	_mat_tail.emission_enabled = true
	_mat_tail.emission = Color(1.0, 0.05, 0.03)
	_mat_tail.emission_energy_multiplier = 0.0
	var floor_y := wheel_r * 0.9
	var h := size.y - floor_y
	_box(Vector3(size.x, h, size.z), Vector3(0.0, floor_y + h * 0.5, 0.0), body, 0.0)
	if bus:
		# window band down both sides + windscreen
		for side: int in [-1, 1]:
			_box(Vector3(0.03, h * 0.32, size.z * 0.86), Vector3(side * (size.x * 0.5 + 0.005), floor_y + h * 0.62, 0.0), glass, 150.0)
		_box(Vector3(size.x * 0.9, h * 0.42, 0.03), Vector3(0.0, floor_y + h * 0.6, -size.z * 0.5 - 0.005), glass, 150.0)
	else:
		# cab glass: windscreen + side windows on the front third
		_box(Vector3(size.x * 0.88, h * 0.3, 0.03), Vector3(0.0, floor_y + h * 0.7, -size.z * 0.5 - 0.005), glass, 150.0)
		for side: int in [-1, 1]:
			_box(Vector3(0.03, h * 0.26, size.z * 0.2), Vector3(side * (size.x * 0.5 + 0.005), floor_y + h * 0.7, -size.z * 0.33), glass, 150.0)
	for side: int in [-1, 1]:
		_box(Vector3(0.3, 0.14, 0.04), Vector3(side * (size.x * 0.5 - 0.3), floor_y + 0.35, -size.z * 0.5 - 0.01), _mat_head, 0.0)
		_box(Vector3(0.24, 0.2, 0.04), Vector3(side * (size.x * 0.5 - 0.25), floor_y + 0.5, size.z * 0.5 + 0.01), _mat_tail, 0.0)
	var wheel_mesh := _wheel_mesh(wheel_r, 0.28)
	for spot: Array in [[-1, -1, true], [1, -1, true], [-1, 1, false], [1, 1, false]]:
		var pivot := Node3D.new()
		pivot.position = Vector3(spot[0] * (size.x * 0.5 - 0.16), wheel_r, spot[1] * wheelbase * 0.5)
		add_child(pivot)
		var mi := MeshInstance3D.new()
		mi.mesh = wheel_mesh
		mi.rotation = Vector3(0.0, 0.0, PI * 0.5)
		mi.visibility_range_end = 110.0
		pivot.add_child(mi)
		_wheels.append(pivot)
		_front.append(spot[2])
	_add_indicators(size.x, size.z, floor_y + 0.75)


func _build_trail_bike() -> void:
	_wheel_radius = 0.33
	var white: StandardMaterial3D = _mat("pbike_white", Color(0.92, 0.93, 0.95), 0.5)
	var dark: StandardMaterial3D = _mat("pbike_dark", Color(0.06, 0.07, 0.09), 0.7)
	var blue: StandardMaterial3D = _mat("pbike_blue", Color(0.07, 0.2, 0.55), 0.5)
	var wheel_mesh := _wheel_mesh(0.33, 0.1)
	for z: float in [-0.72, 0.72]:
		var pivot := Node3D.new()
		pivot.position = Vector3(0.0, 0.33, z)
		add_child(pivot)
		var mi := MeshInstance3D.new()
		mi.mesh = wheel_mesh
		mi.rotation = Vector3(0.0, 0.0, PI * 0.5)
		pivot.add_child(mi)
		_wheels.append(pivot)
		_front.append(z < 0.0)
	_box(Vector3(0.22, 0.34, 1.0), Vector3(0.0, 0.72, 0.0), white, 0.0)          # tank + seat
	_box(Vector3(0.16, 0.12, 0.5), Vector3(0.0, 0.95, 0.42), dark, 80.0)          # seat / tail
	_box(Vector3(0.7, 0.04, 0.05), Vector3(0.0, 1.12, -0.48), dark, 80.0)         # bars
	_box(Vector3(0.24, 0.3, 0.06), Vector3(0.0, 1.0, -0.62), white, 80.0)         # number board
	# rider: torso leaning forward, head, arms
	var torso := _box(Vector3(0.4, 0.62, 0.26), Vector3(0.0, 1.34, 0.08), blue, 0.0)
	torso.rotation.x = -0.35
	_box(Vector3(0.26, 0.28, 0.28), Vector3(0.0, 1.78, -0.1), white, 0.0)         # helmet
	_box(Vector3(0.5, 0.12, 0.5), Vector3(0.0, 1.3, -0.3), blue, 80.0)            # arms
	for side: int in [-1, 1]:
		_box(Vector3(0.14, 0.5, 0.2), Vector3(side * 0.2, 0.78, 0.12), dark, 80.0)   # legs
	_add_lightbar(Vector3(0.0, 1.2, 0.62), 0.3)
	lightbar.set(&"light_range", 8.0)


func _build_heli() -> void:
	var white: StandardMaterial3D = _mat("heli_white", Color(0.9, 0.91, 0.93), 0.4)
	var blue: StandardMaterial3D = _mat("pbike_blue", Color(0.07, 0.2, 0.55), 0.5)
	var dark: StandardMaterial3D = _mat("pbike_dark", Color(0.06, 0.07, 0.09), 0.7)
	var body := MeshInstance3D.new()
	var cap := CapsuleMesh.new()
	cap.radius = 1.0
	cap.height = 4.6
	cap.radial_segments = 12
	cap.rings = 4
	cap.material = white
	body.mesh = cap
	body.rotation.x = PI * 0.5
	body.position = Vector3(0.0, 0.0, -0.3)
	add_child(body)
	_box(Vector3(1.7, 0.9, 1.1), Vector3(0.0, 0.25, -1.75), dark, 0.0)              # canopy glass
	_box(Vector3(0.34, 0.4, 5.2), Vector3(0.0, 0.45, 4.2), white, 0.0)              # tail boom
	_box(Vector3(0.1, 1.5, 0.7), Vector3(0.0, 1.1, 6.5), blue, 0.0)                 # fin
	_box(Vector3(2.02, 0.5, 2.4), Vector3(0.0, -0.1, 0.2), blue, 0.0)               # colour band
	for side: int in [-1, 1]:
		_box(Vector3(0.1, 0.1, 3.4), Vector3(side * 0.95, -1.35, -0.3), dark, 300.0)  # skids
	_rotor = Node3D.new()
	_rotor.position = Vector3(0.0, 1.25, -0.2)
	add_child(_rotor)
	for i: int in 2:
		var blade := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(10.4, 0.04, 0.3)
		bm.material = dark
		blade.mesh = bm
		blade.rotation.y = i * PI * 0.5
		_rotor.add_child(blade)
	_tail_rotor = Node3D.new()
	_tail_rotor.position = Vector3(0.22, 0.9, 6.5)
	add_child(_tail_rotor)
	var tb := MeshInstance3D.new()
	var tbm := BoxMesh.new()
	tbm.size = Vector3(0.04, 1.8, 0.14)
	tbm.material = dark
	tb.mesh = tbm
	_tail_rotor.add_child(tb)
	# navigation strobe so it is findable in the night sky
	_add_lightbar(Vector3(0.0, -0.75, 0.6), 0.5)
	lightbar.set(&"projected_lights", false)


func _box(size: Vector3, pos: Vector3, mat: Material, range_end: float) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mesh.material = mat
	mi.mesh = mesh
	mi.position = pos
	if range_end > 0.0:
		mi.visibility_range_end = range_end
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)
	return mi


static func _mat(key: String, colour: Color, roughness: float) -> StandardMaterial3D:
	var m: StandardMaterial3D = _shared.get(key)
	if m == null:
		m = StandardMaterial3D.new()
		m.albedo_color = colour
		m.roughness = roughness
		_shared[key] = m
	return m


static func _wheel_mesh(radius: float, width: float) -> CylinderMesh:
	var key := "wheel_%.2f_%.2f" % [radius, width]
	var m: CylinderMesh = _shared.get(key)
	if m == null:
		m = CylinderMesh.new()
		m.top_radius = radius
		m.bottom_radius = radius
		m.height = width
		m.radial_segments = 12
		m.rings = 1
		m.material = _mat("tyre", Color(0.03, 0.03, 0.03), 0.9)
		_shared[key] = m
	return m


# Two-tone "hi-lo" siren, generated once: 1.2 s loop, 16 kHz mono 16 bit.
# A square-ish tone (fundamental + odd harmonics) so it cuts through engine noise.
static func _siren_stream() -> AudioStreamWAV:
	var s: AudioStreamWAV = _shared.get("siren")
	if s != null:
		return s
	var rate := 16000
	var n := int(rate * 1.2)
	var data := PackedByteArray()
	data.resize(n * 2)
	var phase := 0.0
	for i: int in n:
		var t := float(i) / rate
		var hi := fmod(t, 1.2) < 0.6
		var f := 660.0 if hi else 495.0
		phase = fmod(phase + f / rate, 1.0)
		var a := sin(TAU * phase) + 0.33 * sin(TAU * 3.0 * phase) + 0.2 * sin(TAU * 5.0 * phase)
		# short fade at each tone change: no clicks
		var edge := minf(fmod(t, 0.6), 0.6 - fmod(t, 0.6))
		a *= clampf(edge / 0.01, 0.0, 1.0) * 0.5
		data.encode_s16(i * 2, clampi(int(a * 20000.0), -32768, 32767))
	s = AudioStreamWAV.new()
	s.format = AudioStreamWAV.FORMAT_16_BITS
	s.mix_rate = rate
	s.stereo = false
	s.data = data
	s.loop_mode = AudioStreamWAV.LOOP_FORWARD
	s.loop_begin = 0
	s.loop_end = n
	_shared["siren"] = s
	return s

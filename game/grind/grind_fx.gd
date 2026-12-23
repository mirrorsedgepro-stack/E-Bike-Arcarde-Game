class_name GrindFx
extends Node3D
## Sparks, debris, light, sound and the Arcade rail highlight for the player's
## grinds. Listens to a GrindController; particles are budgeted through the
## VfxDirector's shared cap (one external slot, priority just under the scrape
## sparks), so the 1,500 - 3,000 particle limit of the project holds.
##
##   stainless        bright orange-white HDR sparks, crisp ring
##   painted_steel    medium sparks + paint chips, hollow clang
##   waxed_concrete   fine dust + sparse dull sparks, gritty scrape
##
## Key G cycles the rail highlight: auto (on in Arcade) / on / off.

const SPARK_SHADER := preload("res://vfx/shaders/spark_streak.gdshader")
const SPARKS := 110
const DEBRIS := 70
const ACTION := &"toggle_rail_highlight"
const LIGHT_ENERGY := 1.8

var controller: GrindController
## 0..1 of the last frame (tests, HUD).
var intensity := 0.0
var audio_enabled := true
var input_enabled := true

var _sparks: GPUParticles3D
var _debris: GPUParticles3D
var _spark_pm: ParticleProcessMaterial
var _debris_pm: ParticleProcessMaterial
var _spark_mat: ShaderMaterial
var _debris_mat: StandardMaterial3D
var _light: OmniLight3D
var _loop: AudioStreamPlayer
var _hit: AudioStreamPlayer
var _slot: VfxBudget.Slot
var _director: VfxDirector
var _material: StringName = &""
var _flicker := 0.0
var _find_t := 0.0
var _highlight := 0.0
var _hud: Node


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_PAUSABLE
	if not InputMap.has_action(ACTION):
		InputMap.add_action(ACTION)
		var k := InputEventKey.new()
		k.physical_keycode = KEY_G
		InputMap.action_add_event(ACTION, k)
	_build()


func _exit_tree() -> void:
	if _slot != null and is_instance_valid(_director):
		_director.remove_external_slot(_slot)
	_slot = null
	GrindLook.set_highlight(0.0, Vector3.ZERO)


func bind(p_controller: GrindController) -> void:
	if controller != null and is_instance_valid(controller):
		controller.grind_started.disconnect(_on_started)
		controller.grind_ended.disconnect(_on_ended)
		controller.kink_crossed.disconnect(_on_kink)
	controller = p_controller
	if controller != null:
		controller.grind_started.connect(_on_started)
		controller.grind_ended.connect(_on_ended)
		controller.kink_crossed.connect(_on_kink)


func _build() -> void:
	_spark_pm = ParticleProcessMaterial.new()
	_spark_pm.spread = 24.0
	_spark_pm.initial_velocity_min = 2.0
	_spark_pm.initial_velocity_max = 7.0
	_spark_pm.gravity = Vector3(0.0, -9.81, 0.0)
	_spark_pm.particle_flag_align_y = true
	_spark_pm.scale_min = 0.45
	_spark_pm.scale_max = 1.2
	_spark_pm.lifetime_randomness = 0.5
	var grad := Gradient.new()
	grad.offsets = PackedFloat32Array([0.0, 0.25, 0.65, 1.0])
	grad.colors = PackedColorArray([Color(1.0, 0.97, 0.88, 1.0), Color(1.0, 0.82, 0.4, 1.0), Color(1.0, 0.45, 0.1, 0.85),
			Color(0.8, 0.2, 0.02, 0.0)])
	var ramp := GradientTexture1D.new()
	ramp.gradient = grad
	_spark_pm.color_ramp = ramp
	_spark_mat = ShaderMaterial.new()
	_spark_mat.shader = SPARK_SHADER
	_sparks = _layer("GrindSparks", SPARKS, 0.5, _spark_pm, _spark_mat, Vector2.ONE)

	_debris_pm = ParticleProcessMaterial.new()
	_debris_pm.spread = 38.0
	_debris_pm.initial_velocity_min = 0.8
	_debris_pm.initial_velocity_max = 3.2
	_debris_pm.gravity = Vector3(0.0, -7.0, 0.0)
	_debris_pm.angle_min = 0.0
	_debris_pm.angle_max = 360.0
	_debris_pm.scale_min = 0.5
	_debris_pm.scale_max = 1.6
	_debris_pm.lifetime_randomness = 0.4
	_debris_mat = StandardMaterial3D.new()
	_debris_mat.shading_mode = BaseMaterial3D.SHADING_MODE_PER_VERTEX
	_debris_mat.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	_debris_mat.vertex_color_use_as_albedo = true
	_debris_mat.roughness = 1.0
	_debris = _layer("GrindDebris", DEBRIS, 0.8, _debris_pm, _debris_mat, Vector2(0.022, 0.022))

	_light = OmniLight3D.new()
	_light.name = "GrindSparkLight"
	_light.top_level = true
	_light.light_color = Color(1.0, 0.66, 0.3)
	_light.light_energy = 0.0
	_light.omni_range = 3.0
	_light.omni_attenuation = 1.5
	_light.shadow_enabled = false
	_light.visible = false
	add_child(_light)

	_loop = AudioStreamPlayer.new()
	_loop.name = "GrindLoop"
	_loop.volume_db = -60.0
	add_child(_loop)
	_hit = AudioStreamPlayer.new()
	_hit.name = "GrindHit"
	add_child(_hit)


func _layer(layer_name: String, amount: int, lifetime: float, pm: ParticleProcessMaterial, mat: Material,
		quad_size: Vector2) -> GPUParticles3D:
	var p := GPUParticles3D.new()
	p.name = layer_name
	p.top_level = true
	p.amount = amount
	p.lifetime = lifetime
	p.local_coords = false
	p.emitting = false
	p.fixed_fps = 60
	p.interpolate = true
	p.process_material = pm
	var quad := QuadMesh.new()
	quad.size = quad_size
	quad.material = mat
	p.draw_pass_1 = quad
	p.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	p.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	p.visibility_aabb = AABB(Vector3(-40.0, -4.0, -40.0), Vector3(80.0, 10.0, 80.0))
	add_child(p)
	return p


func _unhandled_input(event: InputEvent) -> void:
	if input_enabled and event.is_action_pressed(ACTION):
		var v := GrindSettings.cycle_rail_highlight()
		if _hud == null or not is_instance_valid(_hud):
			_hud = get_tree().get_first_node_in_group(&"bike_hud")
		if _hud != null and &"message" in _hud:
			_hud.set(&"message", "RAIL HIGHLIGHT: %s" % v.to_upper())


func _physics_process(dt: float) -> void:
	if controller == null or not is_instance_valid(controller):
		_find_t -= dt
		if _find_t <= 0.0:
			_find_t = 0.5
			var c := get_tree().get_first_node_in_group(GrindController.GROUP) as GrindController
			if c != null:
				bind(c)
		_quiet()
		return
	_update_highlight(dt)
	if not controller.is_grinding():
		_quiet()
		return
	var st := controller.get_grind_state()
	var p := GrindMaterials.params(st["material"])
	var speed: float = st["speed"]
	var k := clampf(speed / 12.0, 0.15, 1.0)
	intensity = k
	var pos: Vector3 = st["position"]
	var tangent: Vector3 = st["tangent"]
	if _slot == null:
		_bind_budget()
	var want_s := k * float(p["spark_rate"])
	var want_d := k * float(p["debris_rate"])
	var grant := 1.0
	if _slot != null:
		_slot.demand = want_s * SPARKS + want_d * DEBRIS
		grant = _slot.grant if _slot.demand > 0.0 else 0.0
	_emit(_sparks, want_s * grant)
	_emit(_debris, want_d * grant)
	_sparks.global_position = pos
	_debris.global_position = pos
	# Sparks trail behind the contact, fanned upward.
	_spark_pm.direction = (-tangent + Vector3.UP * 0.4).normalized()
	_spark_pm.initial_velocity_max = clampf(speed * 0.7, 3.0, 12.0)
	_spark_pm.initial_velocity_min = _spark_pm.initial_velocity_max * 0.3
	_debris_pm.direction = (-tangent * 0.6 + Vector3.UP * 0.8).normalized()
	_flicker += dt
	var f := 0.65 + 0.2 * sin(_flicker * 61.0) + 0.15 * sin(_flicker * 143.0 + 1.3)
	_light.global_position = pos + Vector3.UP * 0.12
	_light.light_energy = LIGHT_ENERGY * want_s * f
	_light.visible = want_s > 0.05
	if audio_enabled and _loop.playing:
		_loop.volume_db = lerpf(-22.0, -5.0, k)
		_loop.pitch_scale = lerpf(0.75, 1.35, clampf(speed / 18.0, 0.0, 1.0))


func _emit(p: GPUParticles3D, ratio: float) -> void:
	if ratio > 0.02:
		p.amount_ratio = clampf(ratio, 0.0, 1.0)
		if not p.emitting:
			p.emitting = true
	elif p.emitting:
		p.emitting = false


func _quiet() -> void:
	intensity = 0.0
	if _slot != null:
		_slot.demand = 0.0
	if _sparks.emitting:
		_sparks.emitting = false
	if _debris.emitting:
		_debris.emitting = false
	if _light.visible:
		_light.visible = false
	if _loop.playing:
		_loop.stop()


func _bind_budget() -> void:
	_director = get_tree().get_first_node_in_group(&"vfx_director") as VfxDirector
	if _director != null:
		_slot = _director.add_external_slot(&"grind", 85, SPARKS + DEBRIS, 0.8)


func _on_started(st: Dictionary) -> void:
	_material = st["material"]
	var p := GrindMaterials.params(_material)
	var c: Color = p["spark_color"]
	_spark_mat.set_shader_parameter(&"hdr_energy", maxf(c.r, 1.0) * 2.2)
	_light.light_color = Color(c.r, c.g, c.b).lightened(0.2) / maxf(c.r, 1.0)
	_debris_pm.color = p["debris_color"]
	var concrete := _material == GrindMaterials.WAXED_CONCRETE
	(_debris.draw_pass_1 as QuadMesh).size = Vector2(0.014, 0.014) if concrete else Vector2(0.024, 0.024)
	_debris_pm.gravity = Vector3(0.0, -2.5 if concrete else -8.0, 0.0)      # dust hangs, chips drop
	if not audio_enabled or DisplayServer.get_name() == "headless":
		return
	GrindAudio.request()
	if GrindAudio.is_ready():
		_loop.stream = GrindAudio.loop_for(_material)
		_loop.play()
		_clank(-6.0, 1.0 + 0.35 * float(p["ring"]) - 0.3 * float(p["hollow"]))


func _on_ended(_st: Dictionary, reason: StringName) -> void:
	if reason == &"fall" or reason == &"pop":
		_clank(-10.0, 0.8)
	_quiet()


func _on_kink(angle: float) -> void:
	_clank(-8.0 + minf(angle * 8.0, 6.0), 1.2)


func _clank(db: float, pitch: float) -> void:
	if not audio_enabled or not GrindAudio.is_ready() or DisplayServer.get_name() == "headless":
		return
	_hit.stream = GrindAudio.clank()
	_hit.volume_db = db
	_hit.pitch_scale = pitch
	_hit.play()


# Arcade rail highlight: glow on the wear strip of rails within 25 m, only
# while there is a rail in that range at all.
func _update_highlight(dt: float) -> void:
	var target := 0.0
	var pos := Vector3.ZERO
	if controller.bike != null and is_instance_valid(controller.bike) \
			and GrindSettings.highlight_enabled(controller.handling_mode()):
		pos = controller.bike.global_position
		target = 1.0
	_highlight = move_toward(_highlight, target, dt * 3.0)
	GrindLook.set_highlight(_highlight, pos)


func highlight_strength() -> float:
	return _highlight

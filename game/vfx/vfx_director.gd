class_name VfxDirector
extends Node3D
## Physics-driven VFX hub for the e-bike.
##
## Attach (one line):  add_child(VfxDirector.new())
## It finds the node in group "player_bike" (or use set_target()), reads
## get_telemetry() ONCE per physics frame into a typed VfxBikeState, runs every
## effect's trigger, arbitrates the global particle budget, applies distance
## culling against the active camera and integrates the dirt/mud state.
##
## Budget: `particle_cap` (1500-3000, default 2200) estimated live particles
## across all effects. See VfxBudget for the shedding rules.

## Emitted once per touchdown that produced a burst. `strength` 0..1,
## `clean` = low lateral slip at touchdown.
signal landing_burst(strength: float, clean: bool)

const GROUP_BIKE := &"player_bike"
const GROUP_DIRECTOR := &"vfx_director"
const _STAT_TOTAL := &"total"
const _STAT_CAP := &"cap"
const _STAT_ACTIVE := &"active_emitters"
const _STAT_DECALS := &"decals"
const _STAT_EFFECTS := &"effects"
const _STAT_CULLED := &"culled_effects"
const _STAT_LENS := &"lens_droplets"
const _STAT_CAMERA_DISTANCE := &"camera_distance"

@export_group("Budget")
## Global cap on estimated live particles (clamped to 1500..3000).
@export_range(1500, 3000, 50) var particle_cap := 2200:
	set(v):
		particle_cap = clampi(v, VfxBudget.CAP_MIN, VfxBudget.CAP_MAX)
		if budget != null:
			budget.cap = particle_cap
## Multiplies every effect's cull range (lower on weak hardware).
@export_range(0.25, 2.0) var cull_range_scale := 1.0

@export_group("Quality")
## Heat haze reads the screen texture (a back-buffer copy on the 680M).
@export var enable_heat_haze := true
## Build the screen-space lens droplet overlay.
@export var enable_lens_droplets := true
## Build the ground collision slab used by gravel chips and sparks.
@export var enable_particle_collision := true

@export_group("Target")
## Look for a node in group "player_bike" when no target is set.
@export var auto_find_target := true
## Scrape point in bike space (matches GeometrySpec tail_*; +Z = behind).
@export var tail_local_offset := Vector3(0.0, 0.13, 0.8)
## Motor / controller position in bike space (heat haze + smoke origin).
@export var motor_local_offset := Vector3(0.0, -0.2, 0.15)
## Tyre widths in metres (front, rear): skid mark width.
@export var tire_widths := Vector2(0.07, 0.09)

@export_group("Art")
## Real textures; empty slots fall back to procedural placeholders.
@export var texture_set: VfxTextureSet

## Set by game code while the camera rides in another vehicle's spray
## (traffic / police ahead on a wet road). Enables the lens droplets.
var following_vehicle_spray := false
## Strength of that spray, 0..1.
var following_spray_amount := 1.0
## Rain intensity 0..1. Above `rain_wet_threshold` sealed surfaces count as wet.
var rain := 0.0:
	set(v):
		rain = clampf(v, 0.0, 1.0)
		_refresh_wet_mask()
var rain_wet_threshold := 0.3
## Optional camera override (replays, tests). Null = viewport's active camera.
var camera_override: Node3D

## Test hook: false skips the load-time prewarm (to measure first-use costs).
static var prewarm_enabled := true

var budget := VfxBudget.new()
var state := VfxBikeState.new()
var dirt: VfxDirtAccumulator
var lens: VfxLensDroplets
var ground_collider: GPUParticlesCollisionBox3D

var roost: VfxFxRoost
var wet_spray: VfxFxWetSpray
var burnout: VfxFxBurnout
var gravel: VfxFxGravel
var sand: VfxFxSand
var sparks: VfxFxSparks
var landing: VfxFxLanding
var thermal: VfxFxThermal
var brake: VfxFxBrake

var _target: Node3D
var _effects: Array[VfxEffect] = []
var _by_name: Dictionary = {}
var _wet_mask := VfxSurface.ALWAYS_WET_MASK
var _extra_wet_mask := 0
var _tint_override := Color(0, 0, 0, 0)
var _has_tint_override := false
var _camera_distance := 0.0
var _culled := 0
var _find_timer := 0.0
var _stats: Dictionary = {}
var _stats_effects: Dictionary = {}
var _built := false
var _dirt_sync := 0.0
var _prewarm_state := 0          # 0 not started, 1 running, 2 done
var _prewarm_left := 0.0


func _ready() -> void:
	add_to_group(GROUP_DIRECTOR)
	add_to_group(&"quality_listener")
	# The exported default is the MINI_PC budget: only another preset overrides it.
	var quality := get_node_or_null(^"/root/Quality")
	if quality != null and int(quality.get(&"current")) != 0 and auto_find_target:
		apply_quality()
	_build()


func _physics_process(delta: float) -> void:
	step(delta)


# ------------------------------------------------------------------ public --

## Use `bike` as the telemetry source (must expose get_telemetry()).
func set_target(bike: Node3D) -> void:
	_target = bike


func get_target() -> Node3D:
	return _target if is_instance_valid(_target) else null


## Runs one VFX tick. Called from _physics_process; tests call it directly.
func step(dt: float) -> void:
	if not _built:
		return
	if not is_instance_valid(_target):
		_target = null
		_find_timer -= dt
		if auto_find_target and _find_timer <= 0.0:
			_find_timer = 0.5
			_target = _find_bike()

	if _target == null or not state.read(_target, _wet_mask):
		_idle(dt)
		return
	_dirt_sync -= dt
	if _dirt_sync <= 0.0:
		_dirt_sync = 0.5
		_sync_dirt_meshes()
	if _prewarm_state != 2:
		_prewarm_step(dt)
		if _prewarm_state == 1:
			return

	_camera_distance = _measure_camera_distance()
	_culled = 0
	for e: VfxEffect in _effects:
		if _camera_distance > e.cull_range * cull_range_scale:
			e.silence()
			_culled += 1
		else:
			e.update(state, dt)
		e.slot.demand = e.demand()

	budget.arbitrate(dt)
	for e: VfxEffect in _effects:
		e.apply_grant(e.slot.grant)

	dirt.integrate(state, rain, dt)
	if lens != null:
		lens.set_intensity(wet_spray.lens_droplets)


## HUD / debug numbers. The returned Dictionary is reused between calls (do
## not hold on to it across frames):
##   total, cap            : estimated live particles / the cap
##   effects               : { effect_name: estimated live particles }
##   active_emitters       : GPUParticles3D currently emitting
##   decals                : skid marks alive (0..256)
##   culled_effects        : effects disabled by camera distance this frame
##   lens_droplets         : 0..1
##   camera_distance       : metres from the active camera to the bike
func get_stats() -> Dictionary:
	var active := 0
	for e: VfxEffect in _effects:
		active += e.active_emitter_count()
	for s: VfxBudget.Slot in budget.slots:
		_stats_effects[s.name] = int(ceilf(s.live))
	_stats[_STAT_TOTAL] = int(ceilf(budget.total_live))
	_stats[_STAT_CAP] = budget.cap
	_stats[_STAT_ACTIVE] = active
	_stats[_STAT_DECALS] = burnout.marks.get_count() if burnout != null else 0
	_stats[_STAT_EFFECTS] = _stats_effects
	_stats[_STAT_CULLED] = _culled
	_stats[_STAT_LENS] = wet_spray.lens_droplets if wet_spray != null else 0.0
	_stats[_STAT_CAMERA_DISTANCE] = _camera_distance
	return _stats


## Effect by name: roost, wet_spray, burnout, gravel, sand, sparks, landing,
## thermal, brake_steam.
func get_effect(effect_name: StringName) -> VfxEffect:
	return _by_name.get(effect_name)


## 0..1 trigger strength of an effect (0 when unknown).
func get_intensity(effect_name: StringName) -> float:
	var e: VfxEffect = _by_name.get(effect_name)
	return e.intensity if e != null else 0.0


## Emissive strength 0..1 of the brake rotor on wheel `i` (0 front, 1 rear).
func get_rotor_glow(i: int) -> float:
	return brake.glow[i]


## HDR emission colour for the rotor material on wheel `i`.
func get_rotor_glow_color(i: int) -> Color:
	return brake.glow_color(i)


## 0..1 drive for the screen-space lens droplets.
func get_lens_droplets() -> float:
	return wet_spray.lens_droplets


## Overrides the per-surface tint table with a colour sampled from the terrain
## (vertex colour / splat map) under the rear wheel. Call every frame you have
## a sample; clear_terrain_tint() returns to the table.
func set_terrain_tint(color: Color) -> void:
	_tint_override = color
	_has_tint_override = true


func clear_terrain_tint() -> void:
	_has_tint_override = false


func terrain_tint(surface: int) -> Color:
	return _tint_override if _has_tint_override else VfxSurface.tint(surface)


## Flags an arbitrary surface id as wet (puddle zones, sprinklers, creek beds).
func set_surface_wet(surface: int, is_wet: bool) -> void:
	if is_wet:
		_extra_wet_mask |= 1 << surface
	else:
		_extra_wet_mask &= ~(1 << surface)
	_refresh_wet_mask()


func is_surface_wet(surface: int) -> bool:
	return VfxSurface.in_mask(surface, _wet_mask)


## Registers a bike / rider mesh using the dirt accumulation shader.
func register_dirt_mesh(mesh: GeometryInstance3D) -> void:
	dirt.register_mesh(mesh, get_target())


# What is drawn on the bike changes at run time (garage, bike swap, a rider
# added later): twice a second, register the meshes its visuals offer through
# get_dirt_meshes() (ProceduralBikeVisual, RiderRig). Already known ones cost
# one array lookup each.
func _sync_dirt_meshes() -> void:
	for child in _target.get_children():
		if child.has_method(&"get_dirt_meshes") and not child.is_queued_for_deletion():
			for mesh: GeometryInstance3D in child.call(&"get_dirt_meshes"):
				if mesh != null and mesh.is_inside_tree():
					dirt.register_mesh(mesh, _target)


## Budget slot for emitters that live outside the director (helicopter rotor
## wash, traffic effects): set `slot.demand` each frame, multiply your
## amount_ratio by `slot.grant`.
func add_external_slot(slot_name: StringName, priority: int, max_particles: int, lifetime: float) -> VfxBudget.Slot:
	return budget.add_slot(slot_name, priority, max_particles, lifetime, 0.35)


func remove_external_slot(slot: VfxBudget.Slot) -> void:
	budget.remove_slot(slot)


# --------------------------------------------------- helpers for the effects --

func tail_position(s: VfxBikeState) -> Vector3:
	return s.xform * tail_local_offset


func motor_position(s: VfxBikeState) -> Vector3:
	return s.xform * motor_local_offset


func tire_width(i: int) -> float:
	return tire_widths.x if i == 0 else tire_widths.y


## Moves the shared ground collision slab under `point`. One box serves every
## colliding emitter: they are all within a metre of the rear contact patch.
func place_ground_collider(point: Vector3, normal: Vector3) -> void:
	if ground_collider == null:
		return
	var b := Basis(Quaternion(Vector3.UP, normal)) if normal.dot(Vector3.UP) < 0.999 else Basis.IDENTITY
	ground_collider.global_transform = Transform3D(b, point - normal * (ground_collider.size.y * 0.5))


## Quality ladder hook (group "quality_listener", settings/quality.gd): the
## particle budget of the local rider's director. Directors of remote riders
## (NetWorldView creates them with auto_find_target off) keep their own cap.
func apply_quality(preset: int = -1) -> void:
	var quality := get_node_or_null(^"/root/Quality")
	if quality == null or not quality.has_method(&"settings") or not auto_find_target:
		return
	particle_cap = int((quality.call(&"settings", preset) as Dictionary).get("particles", particle_cap))


# ----------------------------------------------------------------- private --

func _build() -> void:
	if _built:
		return
	if texture_set == null:
		texture_set = VfxTextureSet.new()
	budget.cap = particle_cap

	sparks = VfxFxSparks.new()
	_add_effect(sparks, "Sparks")
	roost = VfxFxRoost.new()
	_add_effect(roost, "Roost")
	burnout = VfxFxBurnout.new()
	_add_effect(burnout, "Burnout")
	landing = VfxFxLanding.new()
	_add_effect(landing, "Landing")
	wet_spray = VfxFxWetSpray.new()
	_add_effect(wet_spray, "WetSpray")
	sand = VfxFxSand.new()
	_add_effect(sand, "Sand")
	gravel = VfxFxGravel.new()
	_add_effect(gravel, "Gravel")
	thermal = VfxFxThermal.new()
	_add_effect(thermal, "Thermal")
	brake = VfxFxBrake.new()
	_add_effect(brake, "Brake")

	dirt = VfxDirtAccumulator.new()
	dirt.name = "DirtAccumulator"
	add_child(dirt)

	if enable_particle_collision:
		# A flat slab following the contact patch is far cheaper than a
		# GPUParticlesCollisionHeightField3D (which re-renders a depth map) and
		# is exact wherever the ground is locally planar.
		ground_collider = GPUParticlesCollisionBox3D.new()
		ground_collider.name = "GroundSlab"
		ground_collider.top_level = true
		ground_collider.size = Vector3(30.0, 1.0, 30.0)
		add_child(ground_collider)

	if enable_lens_droplets:
		lens = VfxLensDroplets.new()
		lens.name = "LensDroplets"
		add_child(lens)

	_built = true


func _add_effect(e: VfxEffect, node_name: String) -> void:
	e.name = node_name
	e.director = self
	add_child(e)
	e.build(texture_set)
	e.slot = budget.add_slot(e.fx_name, e.priority, e.total_amount(), e.max_lifetime(), e.max_share)
	_effects.append(e)
	_by_name[e.fx_name] = e


# First use of an emitter compiles its particle shader and draw pipeline: the
# first skid, the first sparks, the first landing puff each cost a frame
# (the "render" half of the first-crash hitch, docs/PERFORMANCE.md). So the
# first third of a second after the bike is found, every emitter runs once,
# 4 m under the bike at 5 % speed (nothing gets above the ground), and is
# then cleared. Rendered runs of the local rider's director only.
func _prewarm_step(dt: float) -> void:
	if _prewarm_state == 0:
		if not prewarm_enabled or not auto_find_target or DisplayServer.get_name() == "headless":
			_prewarm_state = 2
			return
		_prewarm_state = 1
		_prewarm_left = 0.35
		var at := _target.global_position + Vector3(0.0, -4.0, 0.0)
		for e: VfxEffect in _effects:
			e.silence()
			for p: GPUParticles3D in e.emitters:
				p.global_position = at
				p.speed_scale = 0.05
				p.amount_ratio = 1.0
				p.emitting = true
		return
	_prewarm_left -= dt
	if _prewarm_left > 0.0:
		return
	_prewarm_state = 2
	for e: VfxEffect in _effects:
		for i: int in e.emitters.size():
			var p := e.emitters[i]
			p.emitting = false
			p.speed_scale = 1.0
			p.restart()
			p.emitting = false
		e.reset_applied()
		e.slot.demand = 0.0


func _idle(dt: float) -> void:
	for e: VfxEffect in _effects:
		e.silence()
		e.slot.demand = 0.0
	budget.arbitrate(dt)
	for e: VfxEffect in _effects:
		e.apply_grant(0.0)
	if lens != null:
		lens.set_intensity(wet_spray.lens_droplets)


func _find_bike() -> Node3D:
	var parent := get_parent()
	if parent is Node3D and parent.has_method(&"get_telemetry"):
		return parent as Node3D
	if not is_inside_tree():
		return null
	return get_tree().get_first_node_in_group(GROUP_BIKE) as Node3D


func _measure_camera_distance() -> float:
	var cam: Node3D = camera_override
	if cam == null:
		var vp := get_viewport()
		if vp != null:
			cam = vp.get_camera_3d()
	if cam == null:
		return 0.0
	return cam.global_position.distance_to(state.xform.origin)


func _refresh_wet_mask() -> void:
	_wet_mask = VfxSurface.ALWAYS_WET_MASK | _extra_wet_mask
	if rain >= rain_wet_threshold:
		_wet_mask |= VfxSurface.RAIN_WETTABLE_MASK

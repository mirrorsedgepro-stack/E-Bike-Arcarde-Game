class_name VfxFxBrake
extends VfxEffect
## Brake rotor heat and steam.
## Glow  : per-wheel 0..1 emissive intensity from rotor_temp, for the bike's
##         rotor material (director.get_rotor_glow(i) / get_rotor_glow_color(i)).
##         No particles, no lights.
## Steam : brief soft puffs when a hot rotor's wheel is on a wet surface.

## Rotor temperature (degC) where the glow starts / saturates.
const GLOW_START := 380.0
const GLOW_FULL := 720.0
## Rotor temperature above which water flashes to steam.
const STEAM_TEMP := 160.0
## One puff lasts this long, then the wheel must leave the water (or wait the
## cooldown) before the next: "brief puffs", not a smoke machine.
const PUFF_TIME := 0.5
const PUFF_COOLDOWN := 1.2
const _GLOW_COOL := Color(1.0, 0.12, 0.02)
const _GLOW_HOT := Color(1.0, 0.55, 0.12)

var glow := PackedFloat32Array([0.0, 0.0])

var _steam: Array[int] = [0, 0]
var _puff := PackedFloat32Array([0.0, 0.0])
var _cooldown := PackedFloat32Array([0.0, 0.0])


func build(textures: VfxTextureSet) -> void:
	fx_name = &"brake_steam"
	priority = 20
	cull_range = 40.0

	var mat := billboard_material(textures.get_mist(), textures.soft_frames, MODE_SOFT)
	var names: Array[String] = ["RotorSteamFront", "RotorSteamRear"]
	for i: int in 2:
		var pm := base_process(30.0, 0.5, 1.4, Vector3(0.0, 1.2, 0.0))
		pm.scale_min = 0.6
		pm.scale_max = 1.1
		pm.scale_curve = curve_texture(PackedVector2Array([Vector2(0.0, 0.3), Vector2(1.0, 1.0)]))
		pm.color_ramp = ramp_texture(PackedFloat32Array([0.0, 0.15, 1.0]),
				PackedColorArray([Color(1, 1, 1, 0.0), Color(1, 1, 1, 0.45), Color(1, 1, 1, 0.0)]))
		pm.angle_min = -180.0
		pm.angle_max = 180.0
		pm.damping_min = 1.0
		pm.damping_max = 2.0
		play_flipbook(pm)
		_steam[i] = add_layer(names[i], 12, 0.7, pm, mat, Vector2(0.4, 0.4), 2.0, 3.0)


func update(s: VfxBikeState, dt: float) -> void:
	var strongest := 0.0
	for i: int in 2:
		var temp := s.rotor_temp[i]
		glow[i] = smoothstep(GLOW_START, GLOW_FULL, temp)
		_cooldown[i] = maxf(0.0, _cooldown[i] - dt)
		var quench := temp > STEAM_TEMP and s.grounded[i] and s.wet[i]
		if quench and _puff[i] <= 0.0 and _cooldown[i] <= 0.0:
			_puff[i] = PUFF_TIME
			_cooldown[i] = PUFF_TIME + PUFF_COOLDOWN
		if _puff[i] > 0.0:
			_puff[i] -= dt
			var k := clampf((temp - STEAM_TEMP) / 250.0, 0.3, 1.0)
			want[_steam[i]] = k
			strongest = maxf(strongest, k)
			emitters[_steam[i]].global_position = s.center[i]
		else:
			want[_steam[i]] = 0.0
		if not quench and _puff[i] <= 0.0:
			_cooldown[i] = 0.0      # left the water: re-arm immediately
	intensity = strongest


## Glow is a material output, not particles: keep it valid even when culled.
func silence() -> void:
	super()
	_puff[0] = 0.0
	_puff[1] = 0.0


## HDR emission colour for the rotor material (deep red -> orange, energy > 1
## at full glow so Glow/Bloom picks it up).
func glow_color(i: int) -> Color:
	var g := glow[i]
	var c := _GLOW_COOL.lerp(_GLOW_HOT, g)
	var energy := g * g * 4.0
	return Color(c.r * energy, c.g * energy, c.b * energy, 1.0)

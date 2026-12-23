class_name VfxTextures
extends RefCounted
## Procedural placeholder textures (no binary assets in the repo). Built once,
## cached for the process lifetime. All are tiny on purpose (<= 256x256); the
## shipping art replaces them through VfxTextureSet.

const ATLAS_SIZE := 256
const FRAMES := 4

static var _cache: Dictionary = {}


## 4x4 soft puff flipbook: frame 0 = tight/dense, frame 15 = wide/thin.
static func puff_flipbook() -> Texture2D:
	return _cached(&"puff", _build_puff)


## 4x4 atlas of hard-edged irregular chunks for alpha-scissor debris.
static func chunk_atlas() -> Texture2D:
	return _cached(&"chunk", _build_chunks)


## 32x32 soft round dot.
static func soft_dot() -> Texture2D:
	return _cached(&"dot", _build_dot)


## Seamless 256x256 breakup noise (same value in RGB) for the dirt shader.
static func noise_mask() -> Texture2D:
	return _cached(&"noise", _build_noise)


## 1x1 neutral ORM (AO 1, roughness 0.5, metallic 0).
static func neutral_orm() -> Texture2D:
	return _cached(&"orm", _build_orm)


static func _cached(key: StringName, builder: Callable) -> Texture2D:
	var cached: Variant = _cache.get(key)
	if cached != null:
		return cached
	var tex: Texture2D = builder.call()
	_cache[key] = tex
	return tex


static func _noise(seed_value: int, frequency: float) -> FastNoiseLite:
	var n := FastNoiseLite.new()
	n.seed = seed_value
	n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	n.frequency = frequency
	n.fractal_octaves = 3
	return n


static func _finish(data: PackedByteArray, size: int, mipmaps: bool) -> Texture2D:
	var img := Image.create_from_data(size, size, false, Image.FORMAT_RGBA8, data)
	if mipmaps:
		img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


static func _build_puff() -> Texture2D:
	@warning_ignore("integer_division")
	var cell := ATLAS_SIZE / FRAMES
	var data := PackedByteArray()
	data.resize(ATLAS_SIZE * ATLAS_SIZE * 4)
	var n := _noise(1337, 0.035)
	var half := float(cell) * 0.5
	for y: int in ATLAS_SIZE:
		@warning_ignore("integer_division")
		var fy := y / cell
		var ly := (float(y % cell) + 0.5 - half) / half
		for x: int in ATLAS_SIZE:
			@warning_ignore("integer_division")
			var fx := x / cell
			var frame := fy * FRAMES + fx
			var age := float(frame) / float(FRAMES * FRAMES - 1)
			var lx := (float(x % cell) + 0.5 - half) / half
			var d := sqrt(lx * lx + ly * ly)
			var breakup := n.get_noise_3d(float(x % cell), float(y % cell), float(frame) * 11.0)
			var radius := lerpf(0.55, 0.95, age)
			var a := clampf((radius - d) / 0.45 + breakup * 0.6, 0.0, 1.0)
			a *= clampf((1.0 - d) * 4.0, 0.0, 1.0)      # never touch the cell edge
			a *= lerpf(1.0, 0.45, age)
			var shade := clampf(0.82 + breakup * 0.3, 0.0, 1.0)
			var o := (y * ATLAS_SIZE + x) * 4
			var v := int(shade * 255.0)
			data[o] = v
			data[o + 1] = v
			data[o + 2] = v
			data[o + 3] = int(a * 255.0)
	return _finish(data, ATLAS_SIZE, true)


static func _build_chunks() -> Texture2D:
	var size := 128
	@warning_ignore("integer_division")
	var cell := size / FRAMES
	var data := PackedByteArray()
	data.resize(size * size * 4)
	var n := _noise(4242, 0.09)
	var half := float(cell) * 0.5
	for y: int in size:
		@warning_ignore("integer_division")
		var fy := y / cell
		var ly := (float(y % cell) + 0.5 - half) / half
		for x: int in size:
			@warning_ignore("integer_division")
			var fx := x / cell
			var frame := fy * FRAMES + fx
			var lx := (float(x % cell) + 0.5 - half) / half
			var d := sqrt(lx * lx + ly * ly)
			var breakup := n.get_noise_3d(float(x % cell), float(y % cell), float(frame) * 17.0)
			var inside := d < 0.6 + breakup * 0.32
			var shade := clampf(0.7 + breakup * 0.5 - ly * 0.15, 0.2, 1.0)
			var o := (y * size + x) * 4
			var v := int(shade * 255.0)
			data[o] = v
			data[o + 1] = v
			data[o + 2] = v
			data[o + 3] = 255 if inside else 0
	return _finish(data, size, true)


static func _build_dot() -> Texture2D:
	var size := 32
	var data := PackedByteArray()
	data.resize(size * size * 4)
	var half := float(size) * 0.5
	for y: int in size:
		var ly := (float(y) + 0.5 - half) / half
		for x: int in size:
			var lx := (float(x) + 0.5 - half) / half
			var a := clampf(1.0 - sqrt(lx * lx + ly * ly), 0.0, 1.0)
			var o := (y * size + x) * 4
			data[o] = 255
			data[o + 1] = 255
			data[o + 2] = 255
			data[o + 3] = int(a * a * 255.0)
	return _finish(data, size, true)


static func _build_noise() -> Texture2D:
	var n := _noise(90210, 0.02)
	var img := n.get_seamless_image(256, 256)
	img.convert(Image.FORMAT_RGBA8)
	img.generate_mipmaps()
	return ImageTexture.create_from_image(img)


static func _build_orm() -> Texture2D:
	var img := Image.create(1, 1, false, Image.FORMAT_RGBA8)
	img.set_pixel(0, 0, Color(1.0, 0.5, 0.0, 1.0))
	return ImageTexture.create_from_image(img)

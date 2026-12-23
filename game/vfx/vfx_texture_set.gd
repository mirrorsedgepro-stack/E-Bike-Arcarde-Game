class_name VfxTextureSet
extends Resource
## Drop-in points for the real art. Leave a slot empty to keep the procedural
## placeholder from VfxTextures. Expected authoring format (see README):
## 512x512, 4x4 flipbook (8x8 allowed: set the matching *_frames), BC7/BPTC
## for soft RGBA sheets, mipmaps on.

@export_group("Soft flipbooks (alpha blended)")
## 4x4 dust plume, greyscale + alpha; tinted at runtime by the terrain colour.
@export var dust_flipbook: Texture2D
## 4x4 curling rubber smoke.
@export var smoke_flipbook: Texture2D
## 4x4 water mist / steam.
@export var mist_flipbook: Texture2D
## Frames per row/column of the soft flipbooks above (4 or 8).
@export_range(1, 8) var soft_frames := 4

@export_group("Alpha-clipped atlases (opaque pass)")
## 4x4 atlas of clay / mud clods, 1-bit style alpha.
@export var clod_atlas: Texture2D
## 4x4 atlas of stone chips / sand grains.
@export var chip_atlas: Texture2D
## 4x4 atlas of leaves / bark litter for rotor wash.
@export var leaf_atlas: Texture2D
@export_range(1, 8) var clip_frames := 4

@export_group("Single sprites")
## Small round water droplet (additive).
@export var droplet: Texture2D

@export_group("Dirt accumulation")
## Seamless tri-planar breakup mask: R = mud, G = dust. 512x512, BC4/BC7.
@export var dirt_mask: Texture2D


func get_dust() -> Texture2D:
	return dust_flipbook if dust_flipbook != null else VfxTextures.puff_flipbook()


func get_smoke() -> Texture2D:
	return smoke_flipbook if smoke_flipbook != null else VfxTextures.puff_flipbook()


func get_mist() -> Texture2D:
	return mist_flipbook if mist_flipbook != null else VfxTextures.puff_flipbook()


func get_clods() -> Texture2D:
	return clod_atlas if clod_atlas != null else VfxTextures.chunk_atlas()


func get_chips() -> Texture2D:
	return chip_atlas if chip_atlas != null else VfxTextures.chunk_atlas()


func get_leaves() -> Texture2D:
	return leaf_atlas if leaf_atlas != null else VfxTextures.chunk_atlas()


func get_droplet() -> Texture2D:
	return droplet if droplet != null else VfxTextures.soft_dot()


func get_dirt_mask() -> Texture2D:
	return dirt_mask if dirt_mask != null else VfxTextures.noise_mask()

class_name VfxSurface
extends RefCounted
## Surface ids mirror `ebike::Surface` in native/core/include/ebike/api.hpp.
## Pure lookup tables: no state, no allocations.

const DRY_ASPHALT := 0
const WET_ASPHALT := 1
const PAINT_METAL := 2
const PUMP_TARMAC := 3
const HARDPACK := 4
const GRAVEL := 5
const MUD := 6
const SAND := 7
const GRASS := 8
const WOOD := 9
const COUNT := 10

## Dirt that roosts (sand has its own fan effect).
const ROOST_MASK := (1 << HARDPACK) | (1 << GRAVEL) | (1 << MUD) | (1 << GRASS)
## Dry sealed surfaces that make rubber smoke and take skid marks.
const BURNOUT_MASK := (1 << DRY_ASPHALT) | (1 << PUMP_TARMAC)
## Hard surfaces that throw sparks from a dragging subframe.
const SPARK_MASK := (1 << DRY_ASPHALT) | (1 << WET_ASPHALT) | (1 << PUMP_TARMAC) | (1 << PAINT_METAL)
## Surfaces that become "wet-flagged" when it rains (WET_ASPHALT is always wet).
const RAIN_WETTABLE_MASK := (1 << DRY_ASPHALT) | (1 << PAINT_METAL) | (1 << PUMP_TARMAC) | (1 << WOOD)
const ALWAYS_WET_MASK := 1 << WET_ASPHALT
## Off-road surfaces that dust the bike.
const DUSTY_MASK := (1 << HARDPACK) | (1 << GRAVEL) | (1 << SAND) | (1 << GRASS)

## How much material the tyre throws as roost (0..1), per surface.
const ROOST_AMOUNT: Array[float] = [0.0, 0.0, 0.0, 0.0, 0.65, 0.3, 1.0, 0.0, 0.5, 0.0]
## Fraction of the roost that is chunky clods (rest is the dust plume).
const CLOD_SHARE: Array[float] = [0.0, 0.0, 0.0, 0.0, 0.7, 0.0, 1.0, 0.0, 0.8, 0.0]
## Fraction of the roost that is airborne dust (mud is too wet to dust).
const DUST_SHARE: Array[float] = [0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 0.25, 0.0, 0.45, 0.0]

## Surfaces a dragging tail raises dust on (the soft ones: no sparks there).
const SCRAPE_DUST_MASK := (1 << HARDPACK) | (1 << GRAVEL) | (1 << SAND) | (1 << GRASS) | (1 << MUD)

## Tyre marks, every surface: how dark a full-strength mark is (dry sealed
## surfaces take black rubber; wet and painted ones barely; loose ones a rut).
const MARK_ALPHA: Array[float] = [1.0, 0.3, 0.3, 1.0, 0.75, 0.5, 0.9, 0.55, 0.7, 0.4]
## Mark width relative to the tyre (a rut in loose ground is wider than the tread).
const MARK_WIDTH: Array[float] = [1.0, 1.0, 1.0, 1.0, 1.3, 1.5, 1.5, 1.7, 1.25, 1.0]
## Loose surfaces whose mark is disturbed ground (terrain colour, darker), not rubber.
const RUT_MASK := (1 << HARDPACK) | (1 << GRAVEL) | (1 << MUD) | (1 << SAND) | (1 << GRASS)
const RUBBER := Color(0.015, 0.015, 0.016)

## Placeholder terrain tint per surface (linear-ish sRGB picks for Sydney basin
## materials). Replaced at runtime by VfxDirector.set_terrain_tint() once the
## terrain exposes vertex-colour sampling.
const TINT: Array[Color] = [
	Color(0.36, 0.35, 0.34),  # dry asphalt dust
	Color(0.30, 0.31, 0.33),  # wet asphalt
	Color(0.75, 0.75, 0.72),  # paint / metal
	Color(0.48, 0.47, 0.45),  # pump tarmac / concrete
	Color(0.55, 0.31, 0.19),  # NSW red-brown clay hardpack
	Color(0.52, 0.47, 0.40),  # fire-trail gravel
	Color(0.27, 0.17, 0.11),  # wet clay mud
	Color(0.86, 0.72, 0.46),  # Bondi sand
	Color(0.33, 0.36, 0.17),  # grass + topsoil
	Color(0.50, 0.38, 0.25),  # timber
]


static func in_mask(surface: int, mask: int) -> bool:
	return ((mask >> surface) & 1) == 1


static func tint(surface: int) -> Color:
	if surface < 0 or surface >= COUNT:
		return TINT[0]
	return TINT[surface]

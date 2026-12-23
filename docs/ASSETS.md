# Phase 0: asset retrieval and ingestion

How every third-party texture, sky, sprite, model and map layer gets into
`game/assets/` (`res://assets`), what is automated, what has to be clicked
through by a person, and what each category costs on disk and in shared
memory. Credits are in [ATTRIBUTION.md](ATTRIBUTION.md), which is generated
from the manifests described here.

Nothing downloaded is committed: `.gitignore` excludes everything under
`game/assets/` except the directory skeleton, and the raw download cache
`assets_cache/`.

**Status key used below.** *Verified* means the step was run on the target
machine (CachyOS, Godot 4.8, Radeon 680M) on 2026-12-23 and its output was
imported in Godot. *Not run* means the code exists but was not exercised at
that scale. Sizes marked *measured* are byte counts from those runs; all other
sizes are estimates.

---

## 1. Quick start

```sh
sudo scripts/install-deps-sudo.sh        # once: engine, GDAL, pyosmium, numpy, Blender ... (the only root step)
scripts/setup-arch.sh --assets           # check commands and Python modules (no root)

scripts/assets/fetch_all.sh --dry-run    # sizes and plans, nothing is downloaded
scripts/assets/fetch_all.sh              # everything -> game/assets  (about 1 GB of downloads for the full map)
godot --headless --path game --import    # compress the new textures (BC7 / BC5 / BC6H)
```

Smaller bites:

```sh
scripts/assets/fetch_all.sh --textures --hdri --vfx          # no map data
scripts/assets/fetch_all.sh --map -- --chunks 7,5,8,6        # 2 km x 2 km around the CBD
scripts/assets/fetch_all.sh --dest assets_cache/out --vfx    # keep it out of the Godot project
python3 -m unittest discover -s scripts/assets/tests         # 43 unit tests, no network
```

`fetch_all.sh` options: `--textures` `--hdri` `--map` `--vfx` `--models`
(none = all), `--dest DIR`, `--hdri-res 1K|2K`, `--dry-run`; everything after
`--` goes to `build_map_data.py`.

### Dependencies

`scripts/install-deps-sudo.sh` is the single root installer; package lists
live only there. What the asset scripts use from it:

| Need | pacman package | Used by |
|---|---|---|
| Pillow | `python-pillow` | ORM packing, flipbooks, liveries, height tiles |
| numpy | `python-numpy` | map pipeline, flipbook generator |
| pyproj, shapely | `python-pyproj` `python-shapely` | map pipeline |
| GDAL + Python binding | `gdal` `python-gdal` | reading DEM GeoTIFFs |
| pyosmium | `python-osmium` | only for `.osm.pbf` input (`--osm-source geofabrik` / `file`) |
| Blender | `blender` | `blender_lod.py` |
| Krita, GIMP, QGIS | `krita` `gimp` `qgis` | authoring and inspecting, not called by scripts |

Not in the official repositories (checked with `pacman -Si`): `osmium-tool`,
`python-rasterio`, `material-maker`. None is required: GDAL's binding does
what rasterio would, pyosmium does what the osmium CLI would, and Material
Maker is an optional authoring tool (AUR / Flatpak / itch.io).

**Without root:** `scripts/setup-arch.sh --venv` creates `.venv/` and installs
`numpy pyproj shapely Pillow rasterio osmium` from wheels (all six have wheels
for Python 3.14). `fetch_all.sh` uses the system interpreter when it has the
modules and `.venv/bin/python` otherwise. Both routes were run here and
produce byte-identical map output.

Every script degrades with a message that names the missing package instead
of a traceback, and the fetchers themselves (`fetch_textures.py` needs Pillow,
`fetch_hdris.py` and `gen_attribution.py` nothing) use only the standard
library for HTTP.

### Layout

```
scripts/assets/
  fetch_all.sh            orchestrator
  common.py               resumable, verified, rate-limited downloads
  godot_resources.py      .import sidecars, ORMMaterial3D and Environment .tres writers
  texture_manifest.json   PBR slots -> source asset ids          fetch_textures.py  pack_orm.py
  hdri_manifest.json      four lighting states                   fetch_hdris.py
  vfx_manifest.json       sprite sources, exclusions             fetch_vfx.py  flipbook_tool.py
  models_manifest.json    ledger of third-party models           fetch_models.py  blender_lod.py
  map_zones.json          world layout: zones -> real-world windows
  build_map_data.py       mapdata_dem.py  mapdata_osm.py  surfaces.py
  gen_liveries.py         procedural Battenburg / chevrons / road markings
  gen_attribution.py      manifests -> docs/ATTRIBUTION.md
  examples/               load_chunk_paths.gd  import_terrain3d.gd
  tests/                  unit tests
assets_cache/             raw downloads, DEM tiles, Overpass responses (git-ignored)
game/assets/              engine-ready output = res://assets (git-ignored except READMEs)
  textures/ hdri/ vfx/ models/ map_data/
```

All fetchers share `--dest` (default `game/assets`), `--cache` (default
`assets_cache`), `--res-prefix` (default `res://assets`) and `--dry-run`.
Downloads resume from a `.part` file with an HTTP `Range` request, are checked
against the size and (where the source publishes one) the MD5, and are skipped
when the verified file is already in the cache. Requests carry the User-Agent
`ebike-sim-asset-pipeline/0.1 (open-source game asset fetch script; python-urllib)`
and are spaced per host (0.5 s Poly Haven, 1 s ambientCG, 5 s Overpass).

---

## 2. PBR textures → `res://assets/textures/`

```sh
scripts/assets/fetch_textures.py --list
scripts/assets/fetch_textures.py --dry-run
scripts/assets/fetch_textures.py                                   # all 19 slots
scripts/assets/fetch_textures.py --only asphalt_dry --only asphalt_wet --res 1K
scripts/assets/fetch_textures.py --format png                      # lossless sources, about 2.3x the download
scripts/assets/gen_liveries.py                                     # Battenburg, chevrons, road markings
```

### APIs as they actually are (checked 2026-12-23)

| Source | Endpoint used | Notes |
|---|---|---|
| ambientCG | `GET https://ambientcg.com/api/v2/full_json?id=<AssetId>&include=downloadData` | Download list is at `foundAssets[0].downloadFolders.default.downloadFiletypeCategories.zip.downloads[]`, each with `attribute` (`2K-JPG`, `1K-PNG`, ...), `downloadLink`, `size`. No checksum is published: the zip is verified by size and by a CRC test of every member. One zip holds all maps, including `NormalDX`, which is never extracted |
| Poly Haven | `GET https://api.polyhaven.com/files/<id>` | Keys `Diffuse`, `nor_gl`, `nor_dx`, `Rough`, `AO`, `Displacement`, `arm` ... → `<res>` (`1k`, `2k`) → `jpg`/`png`/`exr` → `url`, `size`, `md5`. Files are downloaded one by one from `dl.polyhaven.org`; `nor_dx` is never requested |
| Poly Haven | `GET https://api.polyhaven.com/assets?t=textures` / `?t=hdris`, `/info/<id>` | Used to choose the assets and their authors; not called at fetch time |

### Slots

`texture_manifest.json` is the single list. Resolution follows
ARCHITECTURE §8.1: 2K for primary roads and hero bike parts, 1K for the rest.

| Slot | Source asset | Res | `ebike::Surface` |
|---|---|---|---|
| `asphalt_dry` | Poly Haven `asphalt_01` | 2K | DryAsphalt |
| `asphalt_cracked` | Poly Haven `asphalt_02` | 2K | DryAsphalt |
| `pump_tarmac` | Poly Haven `asphalt_track` | 2K | PumpTarmac |
| `asphalt_wet` | derived from `asphalt_dry` | 2K | WetAsphalt |
| `road_marking_base` | ambientCG `Paint001` | 1K | PaintMetal |
| `metal_grate` | ambientCG `Grate002` (has opacity) | 1K | PaintMetal |
| `concrete_cbd` | Poly Haven `concrete_floor_worn_001` | 1K | PumpTarmac |
| `clay_mx` | Poly Haven `red_mud_stones` | 2K | Hardpack |
| `mud` | Poly Haven `brown_mud_03` | 2K | Mud |
| `gravel_firetrail` | Poly Haven `leaf_scattered_gravel` | 2K | Gravel |
| `sand_bondi` | ambientCG `Ground080` | 1K | Sand |
| `sandstone` | Poly Haven `sandstone_cracks` | 2K | PumpTarmac (no rock surface in the enum yet) |
| `grass` | ambientCG `Grass004` | 1K | Grass |
| `wood_ramp` | ambientCG `Planks040` | 1K | Wood |
| `bike_carbon` | ambientCG `Fabric004` | 2K | — |
| `bike_aluminium` | ambientCG `Metal009` | 2K | — |
| `bike_steel` | ambientCG `Metal038` | 2K | — |
| `bike_rubber` | ambientCG `Rubber004` | 2K | — |
| `bike_plastic_mx` | ambientCG `Plastic010` | 2K | — |

The ids were picked from API metadata (names, tags, descriptions), not by
eye: **an artist should look at each one** and swap ids in the manifest where
a better match exists (alternatives are noted per slot, for example
`red_laterite_soil_stones` for ironstone gravel). All are CC0.

### What comes out

```
textures/<slot>/<slot>_albedo.png    sRGB; alpha only when the source ships opacity
textures/<slot>/<slot>_normal.png    OpenGL (+Y) tangent-space normal
textures/<slot>/<slot>_orm.png       R = AO, G = roughness, B = metallic (linear)
textures/<slot>/<slot>_height.png    only with "keep_height": true in the manifest
textures/<slot>/<slot>.tres          ORMMaterial3D (metadata: slot, surface, licence, tile_size_m)
textures/<slot>/*.png.import         import settings, see below
textures/textures.lock.json          what was fetched, from where, sizes, MD5s
```

`pack_orm.py` rules: missing AO → 255, missing metallic → 0 or the manifest's
`metallic_const`, a gloss map is inverted into roughness, every map is
resampled to the slot size, non-square or non-power-of-two sets are rejected,
and a file whose name says DirectX (`NormalDX`, `nor_dx`) is refused unless
`--flip-normal-y` is given. It is also a stand-alone CLI for hand-made sets.

**Import settings without an importer plugin.** Each PNG gets a minimal
`.import` sidecar that names the `texture` importer and its `[params]` only.
On the first `godot --import` the engine honours those parameters and
completes the file (uid, cache path). Verified result in Godot 4.8:

| Map | Sidecar | Imported format (verified) |
|---|---|---|
| albedo, ORM | `compress/mode=2`, `compress/high_quality=true`, `mipmaps/generate=true` | `FORMAT_BPTC_RGBA` (BC7), mipmaps |
| normal | `compress/mode=2`, `compress/normal_map=1` | `FORMAT_RGTC_RG` (BC5), mipmaps |
| height, wet mask | `compress/mode=2`, high quality off | S3TC (BC1) |
| HDRI `.exr` | `compress/mode=2`, `compress/high_quality=true` | `FORMAT_BPTC_RGBFU` (BC6H) |

`detect_3d/compress_to=0` stops the editor from rewriting the settings later.
The project setting `rendering/textures/vram_compression/import_s3tc_bptc`
must be on (it is pinned in ARCHITECTURE §11.1). A sidecar that Godot has
already completed (it contains a `uid=`) is never overwritten.

`ORMMaterial3D` exists in Godot 4.8 and loads from the generated `.tres`
(verified). AO is enabled; the height map is never enabled by default
(parallax is too expensive on the iGPU); roads set
`texture_filter = linear mipmap anisotropic`; sets with opacity use alpha
scissor so they stay in the opaque pass.

### Wet asphalt: the roughness-mask approach

There is no separate download for `asphalt_wet`. `pack_orm.derive_wet_variant`
builds it from the packed dry set:

1. albedo × 0.62 (wet aggregate is darker);
2. roughness × 0.45 everywhere (water film);
3. a **puddle mask** from the low end of the height map (soft threshold,
   blurred): inside it roughness → 0.05 and the normal is flattened to
   (0, 0, 1);
4. the mask is also saved as `asphalt_wet_wetmask.png`.

Two ways to use it: swap the material when a collider is `WetAsphalt` (works
today), or blend dry → wet in a shader by a global wetness value using the
mask (the Phase 3 weather plan; the mask is what ARCHITECTURE §8.3 calls the
puddle mask, kept as its own texture instead of the albedo alpha so the albedo
stays opaque). ambientCG `Asphalt025C` is a ready-made wet set if a
photographed one is preferred.

### Liveries, graphics kits, road markings

`gen_liveries.py` writes eight 1024² RGBA textures with `.tres` materials into
`textures/generated/`: a Battenburg chequer band, rear chevrons, dashed /
solid / double / yellow lines, zebra bars and give-way triangles. They are
starting points for Krita, GIMP or Material Maker.

**Rule for everything in this category:** real brand logos, product graphics,
number-plate formats, agency names, crests and police insignia are never
copied or traced. Liveries and graphics kits are original designs "in the
style of". The Battenburg chequer and chevrons are generic safety patterns
and fine to use; a specific force's colour scheme combined with its wording
or crest is not.

---

## 3. HDRIs → `res://assets/hdri/`

```sh
scripts/assets/fetch_hdris.py --dry-run
scripts/assets/fetch_hdris.py                  # four 1K .exr, about 20 MiB
scripts/assets/fetch_hdris.py --res 2K --only midday
```

Endpoint: `GET https://api.polyhaven.com/files/<id>` → `hdri` → `1k`/`2k` →
`exr`/`hdr` → `url`, `size`, `md5`.

| State | Asset | Why |
|---|---|---|
| `midday` sunny coastal | `kloofendal_43d_clear_puresky` | clear sky, crisp sun |
| `sunset` golden hour | `belfast_sunset_puresky` | warm horizon, violet-blue fill |
| `overcast` wet weather | `overcast_soil_puresky` | flat diffuse light; ships with light fog |
| `night` urban night | `kloppenheim_02_puresky` | clear moonlit sky |

**Deviation from the brief, on purpose:** all four are *pure sky* panoramas.
An HDRI photographed at a beach or in a city carries that place's horizon
(South African coast, a German street, the Shanghai skyline) and would show
behind the generated Sydney. "Coastal" and "urban" therefore come from the
world geometry and from emissive lights, not from the sky texture. Poly
Haven's urban night panoramas remain useful as reflection sources for the
garage.

Each state gets `<state>_env.tres`: `Environment` (background = sky, ambient
and reflections from the sky, filmic tonemap, SSR / SSAO / SSIL / SDFGI /
volumetric fog off) with a `Sky` (radiance 128 px, incremental filtering so a
time-of-day change does not hitch) and a `PanoramaSkyMaterial`. Verified to
load in 4.8 with the panorama imported as BC6H.

---

## 4. Map data → `res://assets/map_data/`

### 4.0 Primary map: Oran Park at 1:1 (verified, whole map built)

The game's main multiplayer map is now a true-scale 16 km × 16 km square centred on Oran Park, NSW. It has
its own pipeline under `tools/` and its own document, **[ORAN_PARK.md](ORAN_PARK.md)**, which holds the
coordinate system, the file formats, the ELVIS download checklist for this area and the measurements.

```sh
tools/fetch_oran_park_osm.sh                         # Geofabrik extract -> clip -> EPSG:7856 layers
python3 tools/fetch_oran_park_footprints.py          # optional footprint supplement
python3 tools/build_oran_park_terrain.py             # height tiles (EXR + r16), surface rasters, server height fields
python3 tools/build_oran_park_roads.py               # lane graph, chunk JSON, road meshes
python3 tools/build_oran_park_chunks.py --jobs 8     # buildings: visual + collision GLB per chunk
python3 tools/fetch_oran_park_textures.py --all      # 19 CC0 sets, trim atlas, shared materials
python3 tools/build_oran_park_index.py
tools/install_oran_park.sh                           # assets_cache/oran_park -> game/assets (then godot --import)
```

| Output | Location after install | Size (measured, whole map) |
|---|---|---:|
| Height tiles, EXR and r16 | `map_data/heightmaps/` | 202.7 + 128.0 MiB |
| Surface rasters | `map_data/surface/` | 1.4 MiB |
| Server height fields | `map_data/server/heightfields/` | 3.2 MiB |
| Chunk JSON | `map_data/chunks/` | 34.8 MiB |
| Road meshes | `map_data/chunks/roads/` | 146.8 MiB |
| Buildings: visual, collision, footprints | `map_data/chunks/visual/`, `…/collision/` | 443.5 + 22.0 + 15.6 MiB |
| Lane graph | `map_data/road_graph.json`, `.bin` | 23.1 + 10.7 MiB |
| Oran Park textures and materials | `textures/oran_park/` | 322 MiB |

Unlike the Phase 0 tools, these write to `assets_cache/oran_park/` and are installed by a separate step, so a
build never touches a Godot project that is open or importing. The elevation in the current build is the 30 m
fallback (`low_res_fallback: true` in every output) until the NSW LiDAR is ordered: see ORAN_PARK.md §3.

The remainder of this section describes the Phase 0 Sydney tool (`build_map_data.py`). It still works and its
parsers are reused by the Oran Park pipeline, but the condensed-Sydney map is no longer the plan
(ARCHITECTURE §6.0). Both write `map_data/chunks/chunk_XX_YY.json` and `map_data/heightmaps/tiles.json`:
install one map or the other, not both.

### 4.1 Sydney (Phase 0 tool, superseded as the primary map)

```sh
scripts/assets/build_map_data.py --list-zones
scripts/assets/build_map_data.py --dry-run --chunks 7,5,8,6
scripts/assets/build_map_data.py --chunks 7,5,8,6 --r16      # 2 km x 2 km CBD, verified
scripts/assets/build_map_data.py --osm-source geofabrik --yes --r16   # the whole 16 km x 16 km
scripts/assets/build_map_data.py --preset condensed --chunks 5,1
```

### The world rectangle

`map_zones.json` holds the layout. Chunk `(cx, cz)` covers
`x = cx·1000 − 8000 … +1000` (east) and `z = cz·1000 − 8000 … +1000` (south),
as in ARCHITECTURE §6.1. Real-world coordinates are handled in
**EPSG:7856, GDA2020 / MGA zone 56** (verified with pyproj: valid 150°E–156°E).

- **Preset `simple` (default, first milestone):** one contiguous real
  16 km × 16 km box, scale 1, centred on 151.2150°E 33.8850°S. Geographic
  extent W 151.1270 / S −33.9583 / E 151.3029 / N −33.8116: Harbour Bridge and
  North Sydney at the top, the CBD in chunks (7, 5)–(7, 6), Newtown (4, 9),
  Bondi Beach (13, 8) with about 2 km of ocean beyond it, the airport (4, 14),
  Five Dock / Ashfield on the west edge.
- **Preset `condensed` (draft):** the window-and-stitch idea of ARCHITECTURE
  §6.3 reduced to rectangles: CBD and harbour, Bondi / Eastern Suburbs, Inner
  West, a Western Sydney arterial window, and two bush fire-trail bands, each a
  real window at scale 1 placed into a block of chunks. The mechanism (anchor,
  scale, rotation, height exaggeration per zone) is implemented and tested;
  **the anchors are placeholders and seams between zones are not blended or
  connected yet**. Roads simply end at a zone edge.

### Elevation

Two sources, composed per sample in this order:

1. **Your LiDAR GeoTIFFs** from ELVIS (below), any CRS, finest pixel first;
2. **Fallback, automatic:** Copernicus DEM GLO-30 from the AWS Open Data
   bucket, no login:
   `https://copernicus-dem-30m.s3.amazonaws.com/Copernicus_DSM_COG_10_S34_00_E151_00_DEM/Copernicus_DSM_COG_10_S34_00_E151_00_DEM.tif`
   (19.9 MiB, *measured*; tile name = floor of latitude / longitude).

The fallback is labelled everywhere (`low_res_fallback: true` in `tiles.json`,
`index.json` and every chunk file) because it is **not** good terrain:

- 30 m posts resampled to 1.95 m: no kerbs, cuttings, cliffs or stairs;
- it is a *surface* model: roofs and tree canopy are in it. The script applies
  a crude bare-earth filter to fallback-only tiles (grey opening, radius 90 m,
  `--dem-ground-filter`), which removes single buildings but not a district of
  towers: George Street still reads 30–60 m where the real street is near
  20 m. Good enough to test the pipeline, not to ride.

#### ELVIS checklist (manual: the portal e-mails download links)

<https://elevation.fsdf.org.au/> is an interactive map application; there is
no API and no direct link, so this cannot be scripted.

- [ ] Open the portal, search "Sydney", zoom so the 16 km box is visible.
- [ ] Draw the area of interest (rectangle tool) around W 151.127, S −33.958,
      E 151.303, N −33.812. The portal limits the area of one order; if it
      refuses, order the box as four quadrants.
- [ ] In the result list open **NSW Government – Spatial Services** and tick
      the **1 metre DEM** (LiDAR-derived) tiles. Where 1 m does not cover,
      add the **2 metre DEM**; the **5 metre DEM** fills the rest. Do not pick
      "Point Clouds" (LAS/LAZ) or the national 1 second SRTM products.
- [ ] Format as offered: GeoTIFF (some deliveries are ESRI ASCII grid `.asc`
      in a zip: convert with `gdal_translate in.asc out.tif -a_srs EPSG:28356`).
      Projection as delivered: MGA zone 56 on GDA94 (EPSG:28356) or GDA2020
      (EPSG:7856). Either is fine, the script reprojects.
- [ ] Enter an e-mail address and the industry field, submit, wait for the
      mail (minutes to hours), download and unzip.
- [ ] Put every `.tif` (sub-folders are fine) in `assets_cache/dem/elvis/`, or
      pass `--dem-dir <folder>`.
- [ ] Keep the licence / metadata file that comes with the delivery: it holds
      the exact attribution wording for ATTRIBUTION.md (CC BY 4.0, State of
      New South Wales, Spatial Services).
- [ ] Re-run `build_map_data.py`; the log must say
      `N user GeoTIFF(s)` and tiles must report `elvis_user_dem` in
      `tiles.json`. Add `--no-fallback-dem` to fail instead of silently
      mixing in the 30 m model.

The product names above are from the portal as it was known when this was
written; the portal page could not be read by an automated fetch (it is a
JavaScript application), so **confirm the labels on screen**. Ingestion itself
is verified: a synthetic 2 m GeoTIFF in EPSG:28356 with nodata holes was
picked up, reprojected and took priority over the fallback.

Expect roughly 4–6 GB of 1 m tiles for the full box (estimate: 256 km² at
4 bytes per m², before compression).

### OpenStreetMap

| `--osm-source` | What | When |
|---|---|---|
| `overpass` (default) | Overpass API JSON for exactly the bounding boxes needed, in pieces of about 4.5 km, cached under `assets_cache/osm/overpass/` | Small areas. 2 × 2 km of CBD is one request, 9.7 MiB (*measured*) |
| `geofabrik` | `australia-latest.osm.pbf`, **984,478,734 bytes** (*measured by HEAD request*), resumable, MD5 checked against the `.md5` file, needs `--yes`; read with pyosmium | The full world. **Not run here** at that size |
| `file` | `--osm-file x.osm.pbf` (pyosmium) or a saved Overpass `.json` | Your own extract |

- The brief's address `…/australia-oceania/australia-latest.osm.pbf` now
  answers with a redirect to `…/australia-oceania/australia/australia-latest.osm.pbf`;
  the script uses the new one. Geofabrik has no New South Wales sub-extract.
- **Overpass etiquette:** the public instance asks for a real User-Agent,
  modest volume and no parallel hammering. The script sends one request at a
  time, at least 5 s apart, and never repeats a cached query. The whole 16 km
  box would be 16 requests and an estimated 300–500 MiB; that is at the upper
  end of what the public server is meant for, so **use `geofabrik` for a full
  build** and Overpass for iteration.
- The `.pbf` reader was verified on a 546 KB PBF written from the same data:
  identical roads, paths, intersections and edges; fewer buildings and areas
  only because that test file had no multipolygon relations. Reading the
  full Australian file filters by tag key in C++ and by bounding box in
  Python; expect several minutes and a few GB of RAM for the node-location
  index (estimate).

### Processing and output

1. DEM: for every chunk a 513 × 513 grid (1.953125 m) is projected through
   the zone transform into EPSG:7856, then into each raster's own CRS with
   pyproj, and sampled bilinearly (GDAL reads the pixel window; rasterio is
   the fallback backend and gives byte-identical tiles). Sea and uncovered
   cells become 0 m.
2. Heights are stored as 16-bit with one **global** range, −32 m … 480 m
   (7.8 mm steps), so tiles are seamless and can be rebuilt one at a time.
3. OSM ways are projected the same way, cut exactly at chunk borders (the cut
   point is inserted in both pieces), and given a height from the tile.
4. Everything is written per chunk; polygon output is normalised so results
   do not depend on the GEOS build (system and venv runs hash identically).

```
map_data/heightmaps/h_XX_YY.png   513 x 513, 16-bit grey; last row / column shared with the neighbour
map_data/heightmaps/h_XX_YY.r16   512 x 512 little-endian uint16, no header (--r16; one Terrain3D region)
map_data/heightmaps/tiles.json    height_min_m, height_max_m, metres_per_pixel, origin, per-tile min/max/source
map_data/surface/s_XX_YY.png      256 x 256, 8-bit: ebike::Surface id per 3.9 m cell, 255 = water
map_data/chunks/chunk_XX_YY.json  see below
map_data/index.json               zones, counts, byte sizes, timing, attribution
map_data/ATTRIBUTION.txt
```

`heightmaps/` and `surface/` contain a `.gdignore`: they are importer input,
and Godot would otherwise import 512 PNGs as 8-bit textures.

`chunk_XX_YY.json` (global game metres, +x east, +z south, +y up):

| Key | Content |
|---|---|
| `roads[]` | `highway` classes that carry motor traffic. `id`, `piece`, `class`, `name`, `ref`, `surface` (enum int) + `surface_name` + raw `surface_tag` + `surface_source`, `oneway`, `lanes{}`, `width_m`, `maxspeed_kmh` + `maxspeed_source`, `bridge`, `tunnel`, `layer`, `lit`, `access`, `laneway` (service alley / driveway), `roundabout`, `car_passable`, `length_m`, `points[[x, y, z]]`, `nodes[]` (OSM node id per point, 0 for inserted cut points) |
| `paths[]` | footway, path, cycleway, pedestrian, **steps** (`step_count`, `ramp`), **track** (`tracktype`, `fire_trail`), bridleway, corridor: the network a pursuit car cannot follow (`car_passable` is false except on tracks) |
| `lanes{}` | `driving_side: "left"`, `total`, `forward`, `backward`, `lane_width_m`, `centres[{dir, index, offset_m}]`. Offsets are from the centre-line, **negative = left of the way direction**; lanes travelling with the way are on the left; index 0 is the kerb lane. `oneway=-1` ways are reversed so `oneway` is always "along the points" |
| `intersections[]` | graph nodes inside the chunk: `id` (OSM node), `pos`, `degree`, `ways[]`, `kind` (`junction` / `join` / `dead_end`), `signals`, `control` (stop / give_way) |
| `edges[]` | way sections between graph nodes that start in this chunk: `way`, `from`, `to` (node ids, valid across chunks), `length_m`, `oneway`, `car_passable`, `maxspeed_kmh` |
| `buildings[]` | `footprint[[x, z]]`, `holes`, `height_m` (from `height`, else `building:levels` × 3.2 m, else null), `height_source`, `levels`, `min_height_m`, `ground_y`, `kind`, `name`; assigned to the chunk of the centroid |
| `areas[]` | park, grass, wood, beach, water, rock, wetland, pitch, skatepark, parking, pier, construction: `ring`, `holes`, `surface`, clipped to the chunk |
| `points[]` | traffic signals, crossings, bollards, gates, kerbs |
| `coastlines[]` | `natural=coastline` lines (the harbour is not a polygon in OSM) |

OSM → `ebike::Surface` lives in `surfaces.py` (`OSM_SURFACE`, `way_surface`,
`area_class`) and follows ARCHITECTURE §6.4; a unit test parses
`native/core/include/ebike/api.hpp` and fails if the enum and the table drift
apart. Untagged sealed roads are DryAsphalt, untagged footways PumpTarmac
(concrete footpath), untagged tracks Gravel (fire trail), `tracktype`
grade1–2 Hardpack, bush paths Hardpack. Wetness is a run-time state, so
nothing maps to WetAsphalt.

Known gaps: bridges and tunnels get the terrain height (use `bridge`,
`tunnel`, `layer`), harbour water is not yet a polygon (coastline lines and
DEM ≤ 0 are what there is), turn restrictions and signal phasing are not
extracted, default lane counts are guesses where `lanes` is untagged
(`lanes.source` says which).

### Measured on the 2 km × 2 km CBD test (chunks 7,5 – 8,6)

| | Value |
|---|---|
| Overpass response | 12,752 elements, 9.7 MiB; parsed 6,485 ways, 3,577 areas, 2,566 tagged nodes |
| Output counts | 1,454 road pieces, 4,426 path pieces, 7,530 graph nodes (4,346 junctions), 10,124 edges, 2,000 buildings, 782 areas, 2,239 points |
| Chunk JSON | 7,508,625 bytes total: 2.60 / 2.41 / 0.76 / 1.74 MB |
| Height tiles | PNG 16-bit 302 KiB total (about 76 KiB each, fallback DEM); `.r16` 524,288 bytes each |
| Surface maps | 6–9 KiB each |
| Time | first run 36 s (13 s DEM download, 18 s Overpass); cached re-run 2.8 s |

Extrapolation to 256 chunks (**estimates**): the CBD is the densest part of
the map, so 1.8 MiB per chunk is a ceiling (460 MiB); a bush chunk measured
126 KiB. Expect 150–300 MiB of JSON, about 20 MiB of fallback height PNGs
(100+ MiB with LiDAR detail), 128 MiB of `.r16`, and a few minutes of
processing once the inputs are cached. The JSON is an interchange format for
the Phase 3 importer, which bakes it into binary chunk resources; it is not
meant to be parsed at run time in this form.

### Godot side

`scripts/assets/examples/load_chunk_paths.gd` (`ChunkPathLoader`) turns one
chunk file into `Path3D` nodes with `Curve3D` centre-lines and the OSM fields
as metadata, and `lane_curve()` derives a lane's own curve from `offset_m`.
Verified headless: 1,548 Path3D nodes from `chunk_07_06.json`, baked length
equal to the JSON's `length_m`. It lives outside `game/` this round; copy it
to `game/world/` when Phase 3 starts.

### Terrain3D

Terrain3D **v1.1.0** (2026-10-30, MIT) states support for Godot 4.5–4.8, and
its Linux GDExtension binary loads in the 4.8 engine used here (verified in a
scratch project; nothing was added to `game/`).

How the tiles map onto it, exactly:

- one 1 km chunk = one Terrain3D region: `region_size = 512`,
  `vertex_spacing = 1.953125`; regions do not share edge samples, hence the
  512 × 512 `.r16` next to the 513 × 513 PNG;
- Terrain3D addresses regions −16…15, so chunk `(cx, cz)` is region
  `(cx − 8, cz − 8)`; 256 regions of the 1,024 available;
- Godot cannot read 16-bit PNG as height, so the import uses `.r16`:
  `Terrain3DUtil.load_image(path, CACHE_MODE_IGNORE, Vector2(-32, 480), Vector2i(512, 512))`
  returns real metres, then
  `terrain.data.import_images([height, control, null], Vector3(x0, 0, z0), 0.0, 1.0)`;
- the surface raster becomes the control map: base texture id = surface id
  (`Terrain3DUtil.enc_base`), so the texture list must be ordered like the
  enum.

`scripts/assets/examples/import_terrain3d.gd` does all of that headless and
checks itself. Verified: 4 regions written (0.3–0.65 MB each), heights and
`get_control_base_id()` read back correctly. Not verified: rendering, the
clipmap on the 680M, collision cost. See ARCHITECTURE §6.10.

---

## 5. VFX sprites and flipbooks → `res://assets/vfx/`

```sh
scripts/assets/fetch_vfx.py --dry-run
scripts/assets/fetch_vfx.py                    # Kenney pack + procedural set
scripts/assets/fetch_vfx.py --opengameart      # also cache the optional CC0 smoke sheets
scripts/assets/flipbook_tool.py validate game/assets/vfx/*_flipbook_*.png
scripts/assets/flipbook_tool.py assemble frames/*.png --grid 4 -o smoke_4x4.png
scripts/assets/flipbook_tool.py assemble strip.png --src-grid 15x1 --grid 4 -o smoke_4x4.png
scripts/assets/flipbook_tool.py generate --kind smoke --grid 8 -o smoke_8x8.png
```

**Kenney Particle Pack (CC0).** The brief's AssetLib id is wrong: asset
**678 is the "Third Person Shooter (TPS) Demo"**. The particle pack is asset
**784** (Godot 4; 783 for Godot 3), packaged by Calinou. `fetch_vfx.py` asks
`https://godotengine.org/asset-library/api/asset/784`, refuses to continue if
the answer is not a CC0 asset with "Kenney" in its title, downloads the pinned
commit `7e801dc5…` from GitHub (5,029,543 bytes, *measured*) and unpacks 96
PNGs + the licence into `res://addons/kenney_particle_pack/`.
`game/addons/` is **not** git-ignored: either add it to `.gitignore` or
commit the CC0 files deliberately.

**Unity VisualEffectGraph-Samples: not used.** Its `LICENSE.md` puts the
repository under the *Unity Companion License*, which only permits use with
Unity. Its flipbooks cannot ship in a Godot game, so the script does not
touch it. Verified CC0 alternatives:

| Source | Licence (checked on the page) | Use |
|---|---|---|
| Procedural set from `flipbook_tool.py generate-set` | project | default: dust, smoke, mist 4×4 (or 8×8) at 512², dirt mask, droplet |
| OpenGameArt "Smoke Aura" by tehwave | CC0 | animated smoke sheets, re-slice with `assemble --src-grid` |
| OpenGameArt "Smoke particle assets" (Kenney) | CC0 | single puffs to sequence |
| Kenney "Smoke Particles" <https://kenney.nl/assets/smoke-particles> | CC0 | manual download (no stable URL) |
| The game's own `game/vfx/vfx_textures.gd` | project | run-time placeholders when a slot is empty |

The procedural sheets are placeholders with correct format, not final art.

**Drop-in points** (from `game/vfx/README.md`): assign
`res://assets/vfx/vfx_texture_set.tres` (written by `fetch_vfx.py`, a
`VfxTextureSet`) to `VfxDirector.texture_set` and
`HeliSearchlight.texture_set`. It fills `dust_flipbook`, `smoke_flipbook`,
`mist_flipbook`, `dirt_mask` and `droplet`; `clod_atlas`, `chip_atlas` and
`leaf_atlas` stay empty (procedural run-time placeholders) until an artist
makes 4×4 hard-alpha atlases, which `flipbook_tool.py validate --hard-alpha`
checks. For 8×8 sheets generate with `--grid 8`; the resource then sets
`soft_frames = 8`. Flipbook contract: 512 × 512, frame 0 top-left, reading
order, RGB greyscale + alpha, BC7, mipmaps; the validator also warns when
alpha touches a cell border (mip bleeding).

---

## 6. 3D models and animations → `res://assets/models/`

```sh
scripts/assets/fetch_models.py                 # print the checklist
scripts/assets/fetch_models.py check           # ledger, licences, triangle budgets
scripts/assets/fetch_models.py tris a.glb      # triangle count without Blender
blender --background --python scripts/assets/blender_lod.py -- in.glb out.glb --category traffic_car
```

Nothing in this category downloads automatically. What was checked:

| Source | Licence | Why manual |
|---|---|---|
| Kenney 3D kits <https://kenney.nl/assets/category:3D> | CC0 (stated on each asset page) | the download button resolves to a generated link; no stable zip URL in the page |
| Quaternius <https://quaternius.com/> | CC0 (stated on each pack page) | downloads go through an inline dialog / external hosting |
| Sketchfab | per model: only **CC0** and **CC BY** are acceptable | `GET /v3/models/<uid>/download` answers 401 without a user token; licences are per upload and must be read by a person |
| Mixamo | Adobe terms | Adobe ID required, no public API |

### Checklist

- [ ] **Kenney:** City Kit (Roads), City Kit (Commercial), City Kit
      (Suburban), Car Kit, Nature Kit → unzip each GLB folder to
      `game/assets/models/kits/kenney_<kit>/`.
- [ ] **Quaternius:** a pedestrian pack (Ultimate Modular Men / Women or
      Animated Men / Women), Cars, Downtown City → `models/kits/quaternius_<pack>/`.
- [ ] **Sketchfab search filters:** *Downloadable* on; *Licence*: CC0, then
      CC BY. Never NC, ND, SA, "Standard", "Free Standard" or "Editorial".
      (API equivalent: `/v3/search?type=models&downloadable=true&license=cc0`
      or `license=by`, plus `max_face_count=`.) Needed: MTB frame, MX / e-moto
      frame, sedan, SUV, ute, a patrol-style sedan, a light helicopter.
- [ ] Download as glTF (`.glb`). Remove every real logo, badge, number plate
      and marking; replace liveries with original ones (§2).
- [ ] Run `blender_lod.py` with the right `--category`, save into the folder
      for that category.
- [ ] Add the model to `scripts/assets/models_manifest.json` (copy the
      `template` entry): source URL, author, licence, the attribution sentence
      for CC BY, what was modified.
- [ ] **Mixamo:** upload the rider and pedestrian meshes, auto-rig, download
      walk, run, a dodge / jump-aside, cheer and idle (FBX, "With Skin" once,
      then "Without Skin"), convert to `.glb` in Blender, store under
      `game/assets/models/_private/`, add ledger entries with
      `"source": "mixamo", "redistributable": false`.
- [ ] `scripts/assets/fetch_models.py check && scripts/assets/gen_attribution.py`

### Triangle budgets (LOD0)

| Category | Budget | Folder |
|---|---:|---|
| `hero_bike` | 25,000 | `models/bikes/` |
| `rider` | 20,000 | `models/people/` |
| `traffic_car` | 5,000 | `models/traffic/` |
| `police_car`, `helicopter` | 8,000 | `models/police/` |
| `pedestrian` | 3,000 | `models/people/` |
| `prop` | 1,500 | `models/props/` |
| `kit` | not checked | `models/kits/` |

The first and third rows are the brief's numbers; the others are proposals to
match (the rider budget is consistent with ARCHITECTURE §1.6).
`fetch_models.py check` counts triangles straight from the `.glb` (nodes named
`*_LOD1`, `*_LOD2` … are excluded) and fails on anything over budget, on any
licence outside CC0 / CC BY / project, on Mixamo files outside `_private/`,
and on model files that have no ledger entry.

`blender_lod.py` imports `.glb` / `.fbx` / `.obj`, triangulates, merges
doubles, decimates all meshes by one ratio down to the budget, adds `_LOD1`
and `_LOD2` copies (default 50 % and 20 %) and exports `.glb`. Verified with
Blender 5.3.1: a 26,624-triangle test scene came out at 4,998 / 2,498 / 998
triangles and imported in Godot 4.8. Godot also builds automatic mesh LODs on
import; pass `--lods ""` to only enforce the budget. Collapse decimation does
not preserve UV seams perfectly: check textured models by eye.

Naming: lower-case snake case, `<what>_<variant>.glb`
(`sedan_a.glb`, `ute_tray.glb`, `emoto_frame_apex.glb`); one model per file;
materials named after the texture slot they use.

### Mixamo and redistribution

The Adobe FAQ page for Mixamo refused automated access from this machine
(HTTP 403), so its current wording was **not re-verified**. The working rule
until someone reads it in a browser, and the one the checker enforces:

- Mixamo characters and animations may be used in the built game;
- the raw files (FBX / GLB clips) are **never committed** to this repository
  or redistributed on their own: they stay in the git-ignored
  `game/assets/models/_private/` and are listed with
  `"redistributable": false`;
- a public build of the repository must therefore work without them
  (procedural IK or CC0 Quaternius animations as the fallback).

Read <https://helpx.adobe.com/creative-cloud/faq/mixamo-faq.html> and the
Adobe General Terms before a public release and record the date in the
ledger notes.

---

## 7. Licences at a glance

| Category | Source | Licence | Obligation |
|---|---|---|---|
| Textures, HDRIs | Poly Haven, ambientCG | CC0 1.0 | none (listed in ATTRIBUTION.md anyway) |
| Particle sprites | Kenney via Godot AssetLib 784, OpenGameArt | CC0 1.0 | none |
| Flipbooks from Unity samples | — | Unity Companion License | **not usable**, not fetched |
| Kits | Kenney, Quaternius | CC0 1.0 | none |
| Individual models | Sketchfab | CC0 or CC BY 4.0 only | CC BY: credit with title, author, link, licence, changes |
| Animations | Mixamo | Adobe terms | in-game use only; never commit or redistribute raw files |
| Roads, buildings, land use | OpenStreetMap | ODbL 1.0 | visible credit; derived database must be offered under ODbL |
| Elevation fallback | Copernicus DEM GLO-30 | Copernicus DEM licence (free use) | credit line (confirm the wording against the licence text) |
| Elevation, LiDAR | NSW Spatial Services via ELVIS | CC BY 4.0 per delivery | credit as the metadata says |
| Terrain add-on | Terrain3D | MIT | licence file with the add-on |

In-game: the OpenStreetMap line must be on the credits screen and on the map
screen; ATTRIBUTION.md contains a ready-made block for the credits UI.
`scripts/assets/gen_attribution.py --check` fails when ATTRIBUTION.md is
older than the manifests (a unit test does the same).

---

## 8. Disk and memory budget

Targets from ARCHITECTURE §8.1: 2048² hero bike and primary roads, 1024²
terrain layers / traffic / props, 512² flipbooks, BC7 (1 byte per texel),
full mip chain (× 1.33).

| Texture | In memory, measured `.ctex` | |
|---|---:|---|
| 2048² BC7 or BC5 | 5,592,484 bytes (5.33 MiB) | a 3-map set = 16 MiB |
| 1024² BC7 or BC5 | 1,398,180 bytes (1.33 MiB) | a 3-map set = 4 MiB |
| 512² BC7 flipbook | 0.33 MiB | |
| 1K HDRI, BC6H | 699,140 bytes | 2K: about 2.8 MiB |

| Category | Download | On disk in `game/assets` | Imported (`.godot/imported`) = shared memory when resident | Budget (ARCHITECTURE §8.2) |
|---|---:|---:|---:|---:|
| Textures, all 19 slots | 198 MiB (JPG sources, *from the dry run*) | about 270 MiB of PNG (estimate from 5 measured sets: 2K photographic set 21–22 MB, 1K set 3 MB) | 13 sets × 16 MiB + 6 × 4 MiB = **232 MiB** (+ 2.7 MiB wet mask) | roads 128 + terrain 32 + bike 96 = 256 MiB |
| Generated liveries / markings | 0 | 0.1 MiB | 8 × 1.33 MiB = 11 MiB | inside "props / police" |
| HDRIs, four at 1K | 19.9 MiB | 19.9 MiB | 2.7 MiB (one resident: 0.7 MiB) | sky share of 40 MiB |
| VFX: procedural set | 0 | 0.5 MiB | 5 × 0.33 MiB | 8 MiB for flipbooks and masks |
| VFX: Kenney pack | 4.8 MiB | 4.8 MiB | 96 sprites at 512²: only what a scene references is loaded | same |
| Map data, full world | DEM 20 MiB + OSM 0.3–1 GB | 150–300 MiB JSON + 20–130 MiB tiles (estimate) | none: importer input, baked in Phase 3 | n/a |
| LiDAR DEM (manual) | 4–6 GB (estimate) | stays in `assets_cache/` | none | n/a |
| Models | manual | per model | per model | §1.6 geometry budgets |

Not every bike material and every road is resident at once, so the 232 MiB is
a ceiling for this category. The first `godot --import` after a full fetch
compresses about 60 textures at high quality: on the target machine five sets
plus an HDRI took 14–16 s wall time on 16 threads, so allow one to two
minutes for everything.

Where to save more if the budget tightens: fetch `--res 1K` for the terrain
slots that are only ever seen at speed (`clay_mx`, `mud`, `gravel_firetrail`,
`sandstone`: −48 MiB), and drop the separate `asphalt_wet` set in favour of
the run-time blend with the wet mask (−16 MiB).

---

## 9. What was actually downloaded and verified

On 2026-12-23, into `assets_cache/` (never into `game/`):

| Item | Bytes |
|---|---:|
| Poly Haven `asphalt_01` 2K JPG, 5 maps (MD5 verified) | 15,001,716 |
| Poly Haven `concrete_floor_worn_001` 1K JPG, 4 maps (MD5 verified) | 536,641 |
| ambientCG `Fabric004_2K-JPG.zip` | 6,278,724 |
| ambientCG `Grate002_1K-JPG.zip` | 5,234,045 |
| Poly Haven HDRI `kloofendal_43d_clear_puresky_1k.exr` (MD5 verified) | 5,044,339 |
| Copernicus GLO-30 tile S34 E151 | 20,882,213 |
| Overpass response, CBD 2 × 2 km (+ one bush chunk) | 10,629,241 |
| Kenney Particle Pack archive | 5,029,543 |
| Terrain3D v1.1.0 release zip (scratch project only) | 45,665,295 |

Packed, generated and then imported headless with Godot 4.8 in a scratch
project, with **0 import errors**: 5 texture slots (`asphalt_dry`,
`asphalt_wet`, `bike_carbon`, `metal_grate`, `concrete_cbd`), 8 generated
liveries / markings, 1 HDRI + environment, the procedural VFX set +
`VfxTextureSet`, the Kenney pack, a Blender-decimated `.glb`, 4 map chunks.
A script then `load()`ed all 15 generated `.tres` files and printed their
types and texture formats (table in §2). The other 14 texture slots and 3
HDRIs were resolved against the APIs by `--dry-run` (ids exist, sizes known)
but not downloaded.

---

## 10. Player bike visuals (procedural, no assets)

Nothing downloaded. `game/vehicles/procedural_bike_mesh.gd`
(`ProceduralBikeMesh`) builds every roster bike in code as one rigid-skinned
`ArrayMesh`: one surface, one shader material (vertex colour = albedo, alpha =
roughness, UV = metallic / emission, CUSTOM0 = rest position + paint mask), so
a bike is one draw call and 3,600 - 6,300 triangles (budget 8,000). Paint,
accent and the wrap pattern are shader uniforms, so one mesh serves every
livery; meshes are cached per geometry. `ProceduralBikeVisual` poses its six
bones from the physics wheels; `BikeVisuals` chooses between it and a user
model (`ModelBikeVisual`) and supplies the rider's grips / pegs / seat.
Details, the per-bike table and the garage hook-up: `game/garage/README.md`,
"Bike visuals". Test: `game/tests/bike_visuals_test.gd` (headless);
pictures: `game/tests/bike_visual_shots.sh` -> `build/asset_shots/bikes/`.

The three tier-3 bikes share the "perf" style but not the shape (variant in
`BikeData.VISUALS`): 0 an enduro (high front guard, wire wheels, long tail,
hand guards), 1 a naked street bike (round headlight with a small plate,
tyre-hugging front fender, cast wheels, short kicked tail), 2 a faired sport
bike (nose cowl with twin lamps and a dark screen, side fairings, belly pan,
seat hump, cast wheels). 4,988 - 5,276 triangles each.

Dirt: the bike shader and the rider shader (`rider_mesh_builder.gd`) take the
instance uniforms `mud_amount`, `dust_amount`, `wetness` and `coat_plane`
that `VfxDirtAccumulator` pushes (mud climbs from the wheels up, dust is an
even film, wet darkens and smooths). `VfxDirector` registers what the bike's
children return from `get_dirt_meshes()` (`ProceduralBikeVisual`, `RiderRig`)
twice a second, so the dirt follows a bike or rider that was rebuilt. A user
model (`ModelBikeVisual`) keeps its own materials and shows no dirt.

User models (`BikeData.MODEL_BIKES`, see `docs/USER_MODELS.md`) can carry
`model_scale` (uniform scale; the row's wheelbase and wheel radii have to
match) and `fit` (`handlebar` / `pegs`: build a bar with grips, levers and a
stem, and footpegs, at the rider mounts, for a model that has nothing there;
`bar_pivot` / `bar_axis`: what that bar turns about). The step-through model
uses both: scale 1.0625 (wheelbase 1.70 m, the catalog limit) and a bar and
pegs of its own.

In-game pictures: `game/tests/ride_shots.tscn` (needs a display; usage in the
script) rides a roster bike on a map through idle / cruise / steer / lean /
wheelie / crouch / brake / crash and, on the testbed, over each of the ten
surface strips, writes a sheet per step from the chase camera, the side and
the front, and reports what draws the rider (a visible placeholder capsule is
a failure) and what the VFX director shows. `game/tests/hitch_probe.tscn`
times the frames around the first crashes.

Tyre marks and dust per surface (`VfxSurface`, test "every one of the 10
surfaces ..." in `vfx_logic_test.gd`): a sliding or spinning wheel leaves a
mark on every surface (black rubber on dry asphalt and pump tarmac, a faint
smear on wet road, paint and timber, a dark rut in the ground's colour on
hardpack, gravel, mud, sand and grass); smoke on the dry sealed ones, spray
on wet, roost / chips / sand fan on the loose ones (also for a braked slide
or a drift, not only wheelspin); a dragging tail sparks on hard surfaces and
raises dust on loose ones; landing puffs everywhere, in the surface's colour.

---

## Audio (procedural, no asset files)

All game sound is synthesised at run time by `game/audio` (`AudioBank` +
`AudioSynthLib` + `AudioMusicLib`): 36 short mono 16 bit buffers (motor loops
per drive type, tyre roll per surface, skids, wind, chain, impacts, UI clicks,
city / suburb ambience, generic wail / yelp / two-tone sirens, one traffic-car
loop), 1.24 MB in memory, and three music loops (menu 24 s, ride 35 s, pursuit
27 s at 22.05 kHz mono), 3.63 MB, all built on worker threads. Nothing is
downloaded, stored or committed as a binary, so there is no licence entry.
The mixer layout is `game/default_bus_layout.tres` (Master / Music / SFX /
Ambience; the four volumes are the settings sliders, the mix balance is in
the source trims). Details, the measured levels and spectra, budgets and the
menu API: `game/audio/README.md`. To inspect the sounds as files,
`godot --headless --path game -s res://audio/tools/render_audio_preview.gd`
writes WAVs to `build/audio_preview/` (git-ignored) and
`python3 game/audio/tools/spectro_summary.py build/audio_preview` analyses
them (levels, clipping, DC, loop seams, band shares, pitch tracking, loudness
table).

**None of it has been listened to.** It was analysed and retuned from
measurements only: no clipping, no DC, no seam click, no aliasing; the motor
loops at the top of their pitch range now keep 8-14 % of their energy in the
2-5 kHz band (69 % / 56 % before); the ambience bed sits at -30 dBFS RMS, 9 dB
under the bike at a 50 km/h cruise (it was as loud as the bike); music plays
at -25 dBFS under a ride and ducks 4-10 dB under engine load, close sirens and
crashes. Whether it sounds good is still open.

---

## Procedural NPC looks: crowd pedestrians and fallback traffic cars

Nothing downloaded: both are built in code at load time, so a fresh clone
draws them and nothing here is git-ignored.

### Pedestrians (`game/ai/pedestrians/`)

`PedFigureMesh.build_smooth(girth, skirt, hat)` replaces the box figure as the
default crowd skin (this supersedes the "box figure, 168 triangles" wording in
`docs/PEDESTRIANS.md` "Renderer"; instance channels, poses and the
`PedCrowdRenderer` / `PedSkin` API are unchanged). Technique of
`RiderMeshBuilder`: tubes of elliptical rings with smooth normals, but rigid
parts instead of a skeleton - every limb segment ends in a dome around its
joint, so the vertex shader can rotate parts without opening gaps.

| Default skin (one MultiMesh each) | Triangles | Vertices |
|---|---:|---:|
| 0 average build | 714 | 439 |
| 1 slim build + skirt + long hair geometry | 794 | 502 |
| 2 stocky build | 714 | 439 |
| `PedCrowdRenderer.box_skins()` (the old figure, still available) | 168 | 504 |

Per vertex: `UV.x` body part (12: the ten of before + two feet), `UV2.x`
material class (8: skin, shirt, trousers, shoes, hair, sleeve, shin, hat),
`UV2.y` optional geometry group (hat, skirt, long hair). The shader
(`ped_crowd.gdshader`) derives the look of an instance from its appearance
seed (`COLOR.a`, quantised to 1024 steps so `floor(seed * 1024)` is exact;
`PedCrowdRenderer.outfit_of()` mirrors it):

- outfit (table of 16): tee + trousers, tee + shorts, hoodie + trousers,
  hi-vis worker (yellow or orange top with two reflective bands drawn in the
  fragment stage, navy trousers, boots, hard hat), dress, top + skirt. Dress /
  skirt only exist on the skin with the skirt geometry (`PedSkin.has_skirt`,
  the `has_skirt` uniform); elsewhere they become trousers / shorts;
- cap (about a quarter of the others), long or short hair, and as before skin
  tone, trouser, shoe and hair colours; shirt colour stays `COLOR.rgb`;
- geometry an instance does not wear is collapsed to a point inside the body
  (zero-area triangles), so one batch holds every outfit of a build.

Draw calls are unchanged: three MultiMeshes. Heights are now 1.60 - 1.85 m
(scale 0.915 - 1.057 of the 1.75 m figure; was 1.58 - 1.92 m).

Walk cycle (same instance data as before): the legs follow a rounded triangle
wave so the stance foot travels back at constant speed (step = stride / 2, no
sliding at the default `stride_m` 1.45), the knee folds on the swing, the shoe
counter-rotates at the ankle to stay level, and the hips drop by exactly what
the bent stance leg loses, so the lower foot stays on the ground. The skirt
hem follows the leading and trailing thigh. Idle, wait, cheer, jump, film,
point, dodge, stumble, angry, knocked, get-up, sit and lie poses are the ones
of before.

### Fallback traffic cars (`game/vehicles/traffic_car_mesh.gd`)

`TrafficCarMesh`: five generic body styles (sedan, hatch, SUV / wagon, ute,
van) from a side profile with wheel arches extruded across the width with
chamfered edges, a tapered glasshouse, glass / light / grille panels and four
wheels.

| Style | Triangles (body + 4 wheels) |
|---|---:|
| sedan | 478 (238 + 4 x 60) |
| hatch | 470 |
| suv | 474 |
| ute | 488 |
| van | 466 |

One shared `ShaderMaterial` for every car and wheel; parts are a class in
`UV.x`; paint is per instance (`paint` instance uniform on a MeshInstance3D,
or the MultiMesh instance colour), lights likewise (`lights` instance uniform
or `INSTANCE_CUSTOM.xy`). `build_into(parent, info, paint)` gives a body and
four wheel nodes named like the processed models (`Wheel_FL` ...);
`combined_mesh(info, style)` gives one mesh for a MultiMesh.
`style_for(info, paint)` maps the registry `kind` to a style and turns some
sedans into hatches and some SUVs into vans so three ids give five shapes.

`TrafficModels.set_assets_disabled(true)` (or `-- --no-car-models` on the
command line) makes every model report "not installed", to look at / test the
fallback with the user's models in place.

**Wiring.** Applied: `TrafficCarVisual._build_placeholder()` calls
`TrafficCarMesh.build_into(self, info, paint)` and `set_lights()` forwards to
`TrafficCarMesh.set_lights` for that body, so a clone without user car models
draws the procedural cars (one shared material, paint and lights as instance
parameters). `game/tests/npc_assets_test.gd` prints which of the two it found.

### Checks

```
godot --headless --path game -s res://tests/npc_assets_test.gd                              # NPC ASSETS: PASS
godot --headless --path game --fixed-fps 120 res://tests/npc_traffic_models_test.tscn       # NPC TRAFFIC MODELS: PASS
godot --headless --path game --fixed-fps 120 res://tests/npc_traffic_models_test.tscn -- --no-car-models
game/tests/npc_asset_shots.sh                                                               # PNGs in build/asset_shots/npc (GPU)
```

`npc_traffic_models_test` loads every installed map with a living world and
checks each car visual the presenter builds: with the user's car models
installed all of them must be drawn with their model, without them none may
claim one.

## World dressing: trees, street lights, signs, fences (procedural, no asset files)

Oran Park's trees and street furniture are placed by a pipeline stage and
drawn from meshes that the game builds itself. Nothing is downloaded.

**Placement** (`scripts/assets/oranpark_dressing.py`, run by
`tools/extract_oran_park_dressing.py --chunks all`, about 15 s, 16 processes;
`--verify` checks the result against the installed map). Sources, all seeded
(`DEFAULTS["seed"]`) and deterministic per chunk:

| what | from |
|---|---|
| trees | `natural=tree`, `natural=tree_row`, street trees along the kerbs (per-street fill, some streets bare), roadside gums in the country, scatter by ground type (wood, scrub, park, garden, golf, cemetery, housing, retail, industry, farm, open country) |
| street lights | `highway=street_lamp`, otherwise every 36 - 55 m by road class, both sides on wide roads, arm toward the road |
| signs | mapped `highway=stop` / `give_way` / `traffic_sign=maxspeed`, otherwise a share of the minor-into-major approaches and speed signs on collectors. Generic faces, no authority artwork |
| fences | `barrier=fence` ways cut into panels (solid) or post-and-wire spans |

Nothing is placed on a carriageway or path, in a building footprint, in
water, on a venue or hero pad, or within 12 m of an intersection; heights are
sampled from the conformed height grid like the rails stage.

**Sidecar** `map_data/chunks/dressing/chunk_XX_YY_dressing.bin` + `index.json`
(git-ignored with the rest of the map): 10 bytes per instance, sorted by a
0 - 255 priority within each kind. The whole map is 461,799 instances in
4.5 MiB (largest chunk 82 KiB). Without the directory the game shows no
dressing and reports nothing.

**In the game** `ChunkDressingLoader.install(world, streamer, map_dir)`
(`game/world/chunk_dressing_loader.gd`, meshes in `chunk_dressing_meshes.gd`):
a worker thread decodes a chunk, the main thread adds MultiMeshInstance3D
nodes within 0.5 ms a frame; trees are a mesh up close (268 - 466 triangles)
and a camera-facing card further out (2 triangles, 4 baked views per species,
rasterised from the meshes and cached in `user://cache`), switched per
instance in the shaders. No physics bodies, no per-frame script work.

| preset | density | tree mesh | impostor | lights | shadows |
|---|---|---|---|---|---|
| low | 0.35 | 60 m | 420 m | 220 m | off |
| medium (default; Quality MINI_PC) | 0.60 | 90 m | 650 m | 320 m | on |
| high (Quality BALANCED) | 0.85 | 120 m | 850 m | 420 m | on |
| ultra (Quality HIGH) | 1.00 | 160 m | 1000 m | 520 m | on |

`ChunkDressingLoader.set_quality("low" | "medium" | "high" | "ultra")`,
`set_quality_index(Quality preset)`, `set_density(0..1)`; on the command line
`-- --dressing=<preset|off>` or `--no-dressing`. Thinning is deterministic:
a lower density shows a subset of the higher one.

`ChunkDressingLawn.soften(world)` fades the saturated lawn of the embedded
venues into the dry terrain colour along their rectangle (vertex colours of
the venue ground meshes only).

### Checks

```
python3 -m unittest scripts/assets/tests/test_oran_park_dressing.py                   # synthetic worlds, no map data
python3 tools/extract_oran_park_dressing.py --verify                                  # needs the built map
godot --headless --path game res://tests/chunk_dressing_test.tscn                     # CHUNK DRESSING: PASS (SKIPs part 6 without the map)
game/tests/dressing_shots.sh                                                          # PNGs in build/asset_shots/dressing (GPU)
game/tests/dressing_shots.sh "" --mode=bench --tag=on                                 # frame cost; compare with --no-dressing
```

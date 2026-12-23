#!/usr/bin/env python3
"""Terrain of the Oran Park 1:1 map: DEM -> conformed height tiles, surface maps, server heightfields.

    tools/build_oran_park_terrain.py                 # everything (256 chunks)
    tools/build_oran_park_terrain.py --chunks 7,7,9,9
    tools/build_oran_park_terrain.py --force-base    # re-read raw_data/dem after new ELVIS files arrive
    tools/build_oran_park_terrain.py --osm-only      # ignore the Microsoft footprint supplement for pads

Inputs : raw_data/osm/oran_park_16km.osm.pbf (tools/fetch_oran_park_osm.sh)
         raw_data/dem/*.tif  ELVIS 1 m / 2 m LiDAR DEMs when present (docs/ORAN_PARK.md section 4),
         otherwise the Copernicus GLO-30 fallback (30 m SURFACE model; every output is flagged low_res_fallback)
Outputs: raw_data/dem/oran_park_16km_2m.tif          EPSG:7856, exact 16000 m square, 8000 x 8000 px
         raw_data/work/height_{base,conformed,client}.npy   8193^2 node grids
         assets_cache/oran_park/map_data/heightmaps/chunk_XX_YY.exr + .r16 + tiles.json
         assets_cache/oran_park/map_data/surface/s_XX_YY.png
         assets_cache/oran_park/map_data/server/heightfields/chunk_XX_YY.h16 + .s8 + index.json
"""
from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts" / "assets"))
import numpy as np  # noqa: E402

import common  # noqa: E402
from common import human, log  # noqa: E402
import oranpark  # noqa: E402
import oranpark_buildings as bld  # noqa: E402
import oranpark_roads as roads  # noqa: E402
import oranpark_terrain as terrain  # noqa: E402
import surfaces as sf  # noqa: E402


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--chunks", help="x0,z0,x1,z1 inclusive (tiles to write; the conforming pass is always global)")
    ap.add_argument("--force-base", action="store_true", help="rebuild the base DEM from raw_data/dem")
    ap.add_argument("--osm-only", action="store_true", help="building pads from OSM footprints only")
    ap.add_argument("--no-conform", action="store_true", help="write the bare DEM (debugging)")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    t0 = time.monotonic()
    try:
        chunks = cfg.parse_chunks(a.chunks)
        base, base_info = terrain.build_base(cfg, force=a.force_base)
        data = oranpark.load_osm(cfg)
    except (ValueError, FileNotFoundError, common.FetchError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    ways = roads.collect_ways(cfg, data)
    log(f"{len(ways)} ways ({sum(1 for w in ways if w['kind'] == 'road')} roads, "
        f"{sum(1 for w in ways if w['kind'] == 'path')} paths)")
    if a.no_conform:
        T, client = base, base
        cinfo = {"road_sink_m": 0.0, "skipped": True}
    else:
        pads = [(b["poly"], "building") for b in bld.load_footprints(cfg, data, osm_only=a.osm_only)]
        from shapely.geometry import Polygon
        for area in data["areas"]:
            cls = sf.area_class(area["tags"])
            if cls and cls[0] == "water":
                for outer, _ in area["polygons"]:
                    c = np.asarray(outer, dtype=np.float64)
                    p = Polygon(np.column_stack(cfg.lonlat_to_game(c[:, 0], c[:, 1])))
                    if p.is_valid and p.area > 60.0:
                        pads.append((p, "water"))
        T, client, cinfo = terrain.conform(cfg, base, ways, pads, bool(base_info.get("low_res_fallback")))
    np.save(cfg.work_dir / "height_conformed.npy", T)
    np.save(cfg.work_dir / "height_client.npy", client)
    surface = terrain.surface_raster(cfg, data, ways)
    np.save(cfg.work_dir / "surface.npy", surface)
    res = terrain.write_tiles(cfg, T, client, surface, chunks, base_info, cinfo)
    hist = np.bincount(surface.reshape(-1), minlength=256)
    share = {(sf.SURFACES[i] if i < len(sf.SURFACES) else "water"): round(float(v) / surface.size, 4)
             for i, v in enumerate(hist) if v}
    report = {"base": base_info, "conform": cinfo, "tiles": res, "surface_share": share,
              "height_range_m": [round(float(T.min()), 2), round(float(T.max()), 2)],
              "seconds": round(time.monotonic() - t0, 1)}
    common.save_json(cfg.map_dir / "terrain_report.json", report)
    b = res["bytes"]
    log(f"wrote {res['tiles']} tiles: EXR {human(b['exr'])}, r16 {human(b['r16'])}, surface {human(b['surface_png'])}, "
        f"server heightfields {human(b['h16'])}")
    log(f"surface share: {share}")
    log(f"height range {report['height_range_m']} m; low_res_fallback = {base_info.get('low_res_fallback')}; "
        f"{report['seconds']} s")
    if base_info.get("low_res_fallback"):
        log("NOTE: terrain comes from the 30 m fallback surface model. Real terrain needs the ELVIS LiDAR "
            "GeoTIFFs in raw_data/dem (docs/ORAN_PARK.md section 4).")
    return 0


if __name__ == "__main__":
    sys.exit(main())

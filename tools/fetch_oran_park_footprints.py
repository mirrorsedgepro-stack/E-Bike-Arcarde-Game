#!/usr/bin/env python3
"""OPTIONAL supplement: machine-detected building footprints for the Oran Park square.

Why: OpenStreetMap has only ~9,400 buildings in the 16 km square (mostly
schools, shops and the older suburbs); most houses of Oran Park, Gregory Hills
and Harrington Park are not mapped. Microsoft's GlobalMLBuildingFootprints
(detected from aerial imagery, licence CDLA-Permissive-2.0) fills the gap.

    tools/fetch_oran_park_footprints.py            # download (~73 MB), filter, write the layer
    tools/fetch_oran_park_footprints.py --dry-run

Output: raw_data/footprints/ms_buildings.geojson (EPSG:7856), properties
{"ms_height": metres or null, "source": "microsoft_ml"}. tools/build_oran_park_chunks.py
and tools/build_oran_park_terrain.py pick the file up automatically and use a
footprint only where it does not touch an OSM building. Delete the file (or
pass --osm-only to the build tools) for a pure OpenStreetMap build.

These footprints are NOT part of the OSM-derived database: keep the two
sources apart in attribution (docs/ATTRIBUTION.md).
"""
from __future__ import annotations

import argparse
import csv
import gzip
import json
import math
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts" / "assets"))
import common  # noqa: E402
from common import human, log  # noqa: E402
import oranpark  # noqa: E402

LINKS = "https://minedbuildings.z5.web.core.windows.net/global-buildings/dataset-links.csv"
REGION = "Australia"
ZOOM = 9


def quadkey(lon: float, lat: float, zoom: int) -> str:
    x = int((lon + 180.0) / 360.0 * 2 ** zoom)
    s = math.sin(math.radians(lat))
    y = int((0.5 - math.log((1 + s) / (1 - s)) / (4 * math.pi)) * 2 ** zoom)
    q = ""
    for i in range(zoom, 0, -1):
        m = 1 << (i - 1)
        q += str((1 if x & m else 0) + (2 if y & m else 0))
    return q


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    import numpy as np
    from shapely.geometry import Polygon, box, mapping
    w, s, e, n = cfg.envelope_wsen()
    keys = sorted({quadkey(lo, la, ZOOM) for lo in np.linspace(w, e, 9) for la in np.linspace(s, n, 9)})
    d = cfg.raw_dir / "footprints" / "ms"
    d.mkdir(parents=True, exist_ok=True)
    links = d / "dataset-links.csv"
    if not links.is_file():
        if a.dry_run:
            log(f"would download {LINKS}")
            return 0
        common.download(LINKS, links)
    rows = [r for r in csv.DictReader(open(links, encoding="utf-8")) if r["Location"] == REGION and r["QuadKey"] in keys]
    log(f"quadkeys {keys}: {len(rows)} file(s): " + ", ".join(f"{r['QuadKey']} {r['Size']}" for r in rows))
    if a.dry_run or not rows:
        return 0 if rows else 1
    emin, nmin, emax, nmax = cfg.square_en()
    m = cfg.raw.get("envelope_margin_m", 300.0)
    keep = box(emin - m, nmin - m, emax + m, nmax + m)
    feats, seen = [], 0
    for r in rows:
        f = d / f"au_{r['QuadKey']}.csv.gz"
        common.download(r["Url"], f)
        with gzip.open(f, "rt", encoding="utf-8") as fh:
            for line in fh:
                seen += 1
                # Cheap reject on the first coordinate before parsing the JSON.
                k = line.find('"coordinates": [[[')
                if k > 0:
                    try:
                        lon = float(line[k + 18:line.index(",", k + 18)])
                    except ValueError:
                        lon = w
                    if lon < w - 0.01 or lon > e + 0.01:
                        continue
                feat = json.loads(line)
                g = feat["geometry"]
                if g["type"] != "Polygon":
                    continue
                c = np.asarray(g["coordinates"][0], dtype=np.float64)
                if c[:, 1].max() < s or c[:, 1].min() > n or c[:, 0].max() < w or c[:, 0].min() > e:
                    continue
                x, z = cfg.lonlat_to_game(c[:, 0], c[:, 1])
                en = np.column_stack(cfg.game_to_en(x, z)).round(2)
                try:
                    poly = Polygon(en)
                except ValueError:
                    continue
                if not poly.is_valid:
                    poly = poly.buffer(0)
                if poly.is_empty or poly.geom_type != "Polygon" or poly.area < 10.0 or not poly.centroid.within(keep):
                    continue
                h = feat["properties"].get("height")
                feats.append({"type": "Feature",
                              "properties": {"ms_height": round(h, 2) if isinstance(h, (int, float)) and h > 0 else None,
                                             "source": "microsoft_ml", "area_m2": round(poly.area, 1)},
                              "geometry": mapping(poly)})
    out = cfg.raw_dir / "footprints" / "ms_buildings.geojson"
    with open(out, "w", encoding="utf-8") as fh:
        json.dump({"type": "FeatureCollection", "name": "ms_buildings",
                   "crs": {"type": "name", "properties": {"name": "urn:ogc:def:crs:EPSG::7856"}},
                   "license": "CDLA-Permissive-2.0", "source": "https://github.com/microsoft/GlobalMLBuildingFootprints",
                   "features": feats}, fh, separators=(",", ":"))
    with_h = sum(1 for f in feats if f["properties"]["ms_height"])
    log(f"wrote {out}: {len(feats)} footprints of {seen} read ({human(out.stat().st_size)}), {with_h} with a height estimate")
    return 0


if __name__ == "__main__":
    sys.exit(main())

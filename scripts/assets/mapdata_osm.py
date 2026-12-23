"""OpenStreetMap input for build_map_data.py.

Three sources, all normalised to the same in-memory shape:

    {"ways":  [{"id", "tags", "coords": [(lon, lat), ...], "nodes": [id, ...]}],   # highway=* and coastline
     "areas": [{"id", "tags", "polygons": [(outer, [inner, ...]), ...]}],           # buildings, land use
     "nodes": [{"id", "tags", "lon", "lat"}]}                                       # signals, crossings, bollards

  * overpass  (default): only the bounding boxes that are needed, as JSON,
              pure standard library. Respects the public instance's policy:
              one request at a time, >= 5 s apart, a real User-Agent, results
              cached on disk so a re-run never asks twice.
  * geofabrik: australia-latest.osm.pbf (about 1 GB), resumable download,
              read with pyosmium (pacman: python-osmium).
  * file:     any .osm.pbf / .osm you already have (pyosmium), or a saved
              Overpass JSON.

OpenStreetMap data is (c) OpenStreetMap contributors, ODbL 1.0.
"""
from __future__ import annotations

import hashlib
import json
import urllib.parse
from pathlib import Path

import common
from common import FetchError, human, log, warn

OVERPASS_URL = "https://overpass-api.de/api/interpreter"
# The older .../australia-oceania/australia-latest.osm.pbf address answers with a
# 301 to this one (checked 2026-12-23).
GEOFABRIK_URL = "https://download.geofabrik.de/australia-oceania/australia/australia-latest.osm.pbf"
GEOFABRIK_APPROX_BYTES = 985_000_000  # measured 2026-12-23: 984,478,734
OVERPASS_MAX_SPAN_DEG = 0.045          # about 4-5 km per request around Sydney

AREA_KEYS = ("building", "landuse", "natural", "leisure", "amenity", "man_made", "waterway")
NODE_HIGHWAY = "traffic_signals|crossing|stop|give_way|mini_roundabout|turning_circle"
NODE_BARRIER = "bollard|gate|lift_gate|cycle_barrier|block|kerb|stile"


def overpass_query(bbox: tuple[float, float, float, float]) -> str:
    w, s, e, n = bbox
    return f"""[out:json][timeout:180][maxsize:536870912][bbox:{s:.6f},{w:.6f},{n:.6f},{e:.6f}];
(
  way["highway"];
  way["building"];
  way["landuse"];
  way["natural"];
  way["leisure"];
  way["amenity"="parking"];
  way["man_made"="pier"];
  way["waterway"~"riverbank|dock"];
  relation["type"="multipolygon"]["building"];
  relation["type"="multipolygon"]["landuse"];
  relation["type"="multipolygon"]["natural"];
  relation["type"="multipolygon"]["leisure"];
  node["highway"~"{NODE_HIGHWAY}"];
  node["barrier"~"{NODE_BARRIER}"];
);
out body geom qt;
"""


def split_bbox(bbox, max_span=OVERPASS_MAX_SPAN_DEG):
    w, s, e, n = bbox
    nx = max(1, int(-(-(e - w) // max_span)))
    ny = max(1, int(-(-(n - s) // max_span)))
    for iy in range(ny):
        for ix in range(nx):
            yield (w + (e - w) * ix / nx, s + (n - s) * iy / ny,
                   w + (e - w) * (ix + 1) / nx, s + (n - s) * (iy + 1) / ny)


def fetch_overpass(bbox, cache: Path, dry_run: bool = False) -> list[Path]:
    """Fetch bbox (west, south, east, north) in polite pieces; -> cached JSON files."""
    files = []
    parts = list(split_bbox(bbox))
    for i, part in enumerate(parts, 1):
        q = overpass_query(part)
        key = hashlib.sha1(q.encode()).hexdigest()[:16]
        path = cache / "osm" / "overpass" / f"overpass_{key}.json"
        if path.is_file() and path.stat().st_size > 0:
            log(f"  overpass {i}/{len(parts)}: cached {path.name} ({human(path.stat().st_size)})")
            files.append(path)
            continue
        if dry_run:
            log(f"  overpass {i}/{len(parts)}: would query bbox {part[0]:.4f},{part[1]:.4f},{part[2]:.4f},{part[3]:.4f}")
            continue
        log(f"  overpass {i}/{len(parts)}: querying bbox {part[0]:.4f},{part[1]:.4f},{part[2]:.4f},{part[3]:.4f}")
        body = common.http_get(OVERPASS_URL, data=urllib.parse.urlencode({"data": q}).encode(),
                               timeout=240.0, retries=4)
        try:
            doc = json.loads(body)
        except ValueError as e:
            raise FetchError(f"Overpass returned something that is not JSON ({body[:120]!r})") from e
        if "remark" in doc and "error" in str(doc["remark"]).lower():
            raise FetchError(f"Overpass error: {doc['remark']}")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(body)
        log(f"    {len(doc.get('elements', []))} elements, {human(len(body))}")
        files.append(path)
    return files


def _ring_from_member_lines(lines: list[list[tuple[float, float]]]) -> list[list[tuple[float, float]]]:
    """Stitch multipolygon member ways into closed rings by matching end points."""
    rings, pool = [], [list(l) for l in lines if len(l) >= 2]
    while pool:
        ring = pool.pop()
        changed = True
        while ring[0] != ring[-1] and changed:
            changed = False
            for i, seg in enumerate(pool):
                if seg[0] == ring[-1]:
                    ring += seg[1:]
                elif seg[-1] == ring[-1]:
                    ring += seg[-2::-1]
                elif seg[-1] == ring[0]:
                    ring = seg[:-1] + ring
                elif seg[0] == ring[0]:
                    ring = seg[:0:-1] + ring
                else:
                    continue
                pool.pop(i)
                changed = True
                break
        if ring[0] == ring[-1] and len(ring) >= 4:
            rings.append(ring)
    return rings


def _point_in_ring(pt, ring) -> bool:
    x, y = pt
    inside = False
    for (x1, y1), (x2, y2) in zip(ring, ring[1:]):
        if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
            inside = not inside
    return inside


def parse_overpass(files: list[Path]) -> dict:
    ways, areas, nodes = {}, {}, {}
    for path in files:
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        for el in doc.get("elements", []):
            tags = el.get("tags") or {}
            t = el.get("type")
            if t == "node":
                nodes[el["id"]] = {"id": el["id"], "tags": tags, "lon": el["lon"], "lat": el["lat"]}
            elif t == "way":
                geom = el.get("geometry") or []
                coords = [(g["lon"], g["lat"]) for g in geom if g]
                ids = el.get("nodes") or []
                if len(coords) < 2 or len(coords) != len(geom):
                    continue
                if len(ids) != len(coords):
                    ids = [0] * len(coords)
                is_area_way = coords[0] == coords[-1] and len(coords) >= 4 and tags.get("area") != "no"
                if "highway" in tags and not (is_area_way and tags.get("area") == "yes"):
                    ways[el["id"]] = {"id": el["id"], "tags": tags, "coords": coords, "nodes": ids}
                elif tags.get("natural") == "coastline":
                    ways[el["id"]] = {"id": el["id"], "tags": tags, "coords": coords, "nodes": ids}
                elif is_area_way and any(k in tags for k in AREA_KEYS):
                    areas[("w", el["id"])] = {"id": el["id"], "tags": tags, "polygons": [(coords, [])]}
            elif t == "relation":
                outer_lines, inner_lines = [], []
                for m in el.get("members", []):
                    if m.get("type") != "way" or not m.get("geometry"):
                        continue
                    line = [(g["lon"], g["lat"]) for g in m["geometry"] if g]
                    (inner_lines if m.get("role") == "inner" else outer_lines).append(line)
                outers = _ring_from_member_lines(outer_lines)
                inners = _ring_from_member_lines(inner_lines)
                polys = [(o, [i for i in inners if _point_in_ring(i[0], o)]) for o in outers]
                if polys:
                    areas[("r", el["id"])] = {"id": el["id"], "tags": tags, "polygons": polys, "relation": True}
    return {"ways": list(ways.values()), "areas": list(areas.values()), "nodes": list(nodes.values())}


def read_pbf(path: Path, bbox) -> dict:
    """Read a .osm.pbf / .osm with pyosmium, keeping only objects touching bbox."""
    try:
        import osmium
    except ImportError as e:
        raise RuntimeError("reading .osm.pbf needs pyosmium: sudo pacman -S python-osmium "
                           "(or .venv/bin/pip install osmium). The default --osm-source overpass "
                           "needs no extra package.") from e
    w, s, e, n = bbox
    ways, areas, nodes = [], [], []

    def touches(coords) -> bool:
        xs = [c[0] for c in coords]
        ys = [c[1] for c in coords]
        return not (max(xs) < w or min(xs) > e or max(ys) < s or min(ys) > n)

    fp = (osmium.FileProcessor(str(path))
          .with_locations()
          .with_areas()
          .with_filter(osmium.filter.KeyFilter("highway", "barrier", *AREA_KEYS)))
    for obj in fp:
        tags = {t.k: t.v for t in obj.tags}
        if obj.is_node():
            if ("highway" in tags or "barrier" in tags) and w <= obj.location.lon <= e and s <= obj.location.lat <= n:
                nodes.append({"id": obj.id, "tags": tags, "lon": obj.location.lon, "lat": obj.location.lat})
        elif obj.is_way():
            if "highway" not in tags and tags.get("natural") != "coastline":
                continue
            coords, ids = [], []
            for nd in obj.nodes:
                if nd.location.valid():
                    coords.append((nd.location.lon, nd.location.lat))
                    ids.append(nd.ref)
            if len(coords) >= 2 and touches(coords):
                ways.append({"id": obj.id, "tags": tags, "coords": coords, "nodes": ids})
        elif obj.is_area():
            if not any(k in tags for k in AREA_KEYS) or ("highway" in tags and "building" not in tags):
                continue
            polys = []
            for outer in obj.outer_rings():
                oc = [(nd.lon, nd.lat) for nd in outer if nd.location.valid()]
                if len(oc) < 4:
                    continue
                inn = [[(nd.lon, nd.lat) for nd in inner] for inner in obj.inner_rings(outer)]
                polys.append((oc, inn))
            if polys and touches([c for p in polys for c in p[0]]):
                areas.append({"id": obj.orig_id(), "tags": tags, "polygons": polys,
                              "relation": not obj.from_way()})
    return {"ways": ways, "areas": areas, "nodes": nodes}


def fetch_geofabrik(cache: Path, dry_run: bool = False, assume_yes: bool = False) -> Path | None:
    dest = cache / "osm" / "australia-latest.osm.pbf"
    if dest.is_file():
        return dest
    warn(f"the Geofabrik Australia extract is about {human(GEOFABRIK_APPROX_BYTES)}; "
         "the default --osm-source overpass fetches only the area that is needed")
    if dry_run:
        log(f"  would download {GEOFABRIK_URL}")
        return None
    if not assume_yes:
        raise FetchError("refusing to download ~1 GB without --yes")
    md5 = None
    try:
        md5 = common.http_get(GEOFABRIK_URL + ".md5").decode().split()[0]
    except (FetchError, IndexError):
        warn("could not read the .md5 file; the download will only be size-checked by the server")
    common.download(GEOFABRIK_URL, dest, md5=md5)
    return dest


def load(source: str, bbox, cache: Path, *, osm_file: Path | None = None, dry_run: bool = False,
         assume_yes: bool = False) -> dict | None:
    """bbox = (west, south, east, north) in degrees. Returns None on a dry run."""
    if source == "overpass":
        files = fetch_overpass(bbox, cache, dry_run)
        return None if dry_run else parse_overpass(files)
    if source == "geofabrik":
        pbf = fetch_geofabrik(cache, dry_run, assume_yes)
        return None if pbf is None or dry_run else read_pbf(pbf, bbox)
    if source == "file":
        if osm_file is None or not osm_file.is_file():
            raise FetchError("--osm-source file needs --osm-file <path>")
        if dry_run:
            return None
        if osm_file.suffix == ".json":
            return parse_overpass([osm_file])
        return read_pbf(osm_file, bbox)
    raise FetchError(f"unknown OSM source '{source}'")

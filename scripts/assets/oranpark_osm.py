#!/usr/bin/env python3
"""OSM steps of the Oran Park pipeline (called by tools/fetch_oran_park_osm.sh).

    oranpark_osm.py clip      australia-latest.osm.pbf -> oran_park_16km.osm.pbf   (pyosmium)
    oranpark_osm.py overpass  quick mode: the envelope through the Overpass API    (no big download)
    oranpark_osm.py layers    clip -> GeoJSON layers in EPSG:7856 + counts report

`clip` is the stand-in for `osmium extract --strategy complete_ways` (the
osmium command-line tool is not packaged for Arch): every node inside the
envelope, every way that uses one of them with ALL of its nodes, and every
multipolygon relation that uses one of those ways with all of its member ways.
Route, boundary and other relation types are dropped on purpose (a state
boundary would drag in half of New South Wales).

Layers (GeoJSON, coordinates in EPSG:7856 metres, properties = OSM tags):
    buildings.geojson  Polygon / MultiPolygon
    roads.geojson      LineString, every highway=* way (cars, paths, tracks, steps)
    landuse.geojson    landuse / natural / leisure / water polygons
    barriers.geojson   fences, walls, hedges, guard rails (lines)
    points.geojson     signals, crossings, give-way / stop signs, mini-roundabouts, bollards
"""
from __future__ import annotations

import argparse
import json
import sys
import time
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import common  # noqa: E402
from common import human, log  # noqa: E402
import oranpark  # noqa: E402

BUILDING_PROPS = ("building", "building:levels", "height", "roof:shape", "roof:material", "roof:colour",
                  "roof:levels", "building:material", "building:colour", "building:use", "name", "amenity",
                  "shop", "office", "leisure", "tourism", "addr:housenumber", "addr:street", "min_height",
                  "start_date", "source")
ROAD_PROPS = ("highway", "lanes", "lanes:forward", "lanes:backward", "oneway", "maxspeed", "junction", "surface",
              "bridge", "tunnel", "layer", "name", "ref", "turn:lanes", "turn:lanes:forward",
              "turn:lanes:backward", "sidewalk", "sidewalk:left", "sidewalk:right", "cycleway", "cycleway:left",
              "cycleway:right", "lit", "width", "service", "access", "motor_vehicle", "bicycle", "foot",
              "tracktype", "footway", "crossing", "segregated", "smoothness", "maxspeed:type", "zone:maxspeed",
              "hazard", "traffic_calming", "step_count", "incline", "living_street", "bus")
AREA_PROPS = ("landuse", "natural", "leisure", "water", "waterway", "amenity", "parking", "surface", "name",
              "sport", "man_made", "golf", "access")
BARRIER_PROPS = ("barrier", "fence_type", "height", "material", "name", "access")
POINT_PROPS = ("highway", "barrier", "crossing", "crossing:markings", "traffic_signals", "direction",
               "traffic_signals:direction", "kerb", "name", "traffic_calming")


def clip(cfg: oranpark.Config, src: Path, dst: Path) -> dict:
    import osmium
    w, s, e, n = cfg.envelope_wsen()
    log(f"clip {src.name} ({human(src.stat().st_size)}) to W {w:.5f} S {s:.5f} E {e:.5f} N {n:.5f}")
    t0 = time.monotonic()
    tracker = osmium.IdTracker()
    n_nodes = seen = 0
    for obj in osmium.FileProcessor(str(src), osmium.osm.NODE):
        seen += 1
        loc = obj.location
        if w <= loc.lon <= e and s <= loc.lat <= n:
            tracker.add_node(obj.id)
            n_nodes += 1
    log(f"  pass 1: {n_nodes} of {seen} nodes inside ({time.monotonic() - t0:.0f} s)")
    # Ways that touch the envelope (relation_depth -1: do not follow relations here).
    tracker.complete_forward_references(str(src), relation_depth=-1)
    # Multipolygon relations that use one of those ways, plus their other member ways.
    n_rel = 0
    way_ids_before = None
    for obj in osmium.FileProcessor(str(src), osmium.osm.RELATION):
        if obj.tags.get("type") not in ("multipolygon",):
            continue
        if not any(k in obj.tags for k in ("building", "landuse", "natural", "leisure", "water", "amenity")):
            continue
        if tracker.contains_any_references(obj):
            tracker.add_relation(obj.id)
            tracker.add_references(obj)
            n_rel += 1
    del way_ids_before
    # All nodes of the kept ways (complete ways).
    tracker.complete_backward_references(str(src), relation_depth=0)
    log(f"  pass 2-4: references completed, {n_rel} multipolygon relations ({time.monotonic() - t0:.0f} s)")
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".tmp.osm.pbf")
    tmp.unlink(missing_ok=True)
    counts = Counter()
    with osmium.SimpleWriter(str(tmp)) as wr:
        for obj in osmium.FileProcessor(str(src)).with_filter(tracker.id_filter()):
            wr.add(obj)
            counts["nodes" if obj.is_node() else "ways" if obj.is_way() else "relations"] += 1
    tmp.replace(dst)
    stats = {"source": src.name, "source_bytes": src.stat().st_size, "envelope_wsen": [w, s, e, n],
             "bytes": dst.stat().st_size, "seconds": round(time.monotonic() - t0, 1), **counts}
    log(f"  wrote {dst} ({human(dst.stat().st_size)}): {counts['nodes']} nodes, {counts['ways']} ways, "
        f"{counts['relations']} relations in {stats['seconds']} s")
    common.save_json(dst.with_suffix(".json"), stats)
    return stats


def overpass(cfg: oranpark.Config) -> Path:
    """Quick mode: fetch the envelope from Overpass (polite, cached) and merge it into one JSON."""
    import mapdata_osm
    files = mapdata_osm.fetch_overpass(cfg.envelope_wsen(), cfg.raw_dir)
    elements, seen = [], set()
    for f in files:
        for el in common.load_json(f).get("elements", []):
            key = (el.get("type"), el.get("id"))
            if key not in seen:
                seen.add(key)
                elements.append(el)
    out = cfg.raw_dir / "osm" / "oran_park_overpass.json"
    with open(out, "w", encoding="utf-8") as f:
        json.dump({"elements": elements}, f)
    log(f"wrote {out}: {len(elements)} elements ({human(out.stat().st_size)})")
    return out


def _read_barriers(cfg: oranpark.Config, src: Path) -> list[dict]:
    if src.suffix == ".json":
        return []
    import osmium
    out = []
    fp = osmium.FileProcessor(str(src), osmium.osm.NODE | osmium.osm.WAY).with_locations() \
        .with_filter(osmium.filter.KeyFilter("barrier"))
    for obj in fp:
        if obj.is_way() and "highway" not in obj.tags and "building" not in obj.tags:
            coords = [(nd.location.lon, nd.location.lat) for nd in obj.nodes if nd.location.valid()]
            if len(coords) >= 2:
                out.append({"id": obj.id, "tags": {t.k: t.v for t in obj.tags}, "coords": coords})
    return out


def layers(cfg: oranpark.Config) -> dict:
    import numpy as np
    from shapely.geometry import LineString, MultiPolygon, Point, Polygon, box, mapping
    import shapely
    data = oranpark.load_osm(cfg)
    clip_path = cfg.p(cfg.raw["osm"]["clip"])
    src = clip_path if clip_path.is_file() else cfg.raw_dir / "osm" / "oran_park_overpass.json"
    out_dir = cfg.p(cfg.raw["osm"]["layers"])
    out_dir.mkdir(parents=True, exist_ok=True)
    e0, n0 = cfg.origin_en
    emin, nmin, emax, nmax = cfg.square_en()
    m = cfg.raw.get("envelope_margin_m", 300.0)
    keep = box(emin - m, nmin - m, emax + m, nmax + m)
    square = box(emin, nmin, emax, nmax)

    def en(coords):
        a = np.asarray(coords, dtype=np.float64)
        x, z = cfg.lonlat_to_game(a[:, 0], a[:, 1])
        e, n = cfg.game_to_en(x, z)
        return np.column_stack([np.round(e, 2), np.round(n, 2)])

    def props(tags, keys, osm_id, extra=None):
        p = {"osm_id": osm_id}
        p.update({k: tags[k] for k in keys if k in tags})
        if extra:
            p.update(extra)
        return p

    feats = {k: [] for k in ("buildings", "roads", "landuse", "barriers", "points")}
    rep = {"buildings": Counter(), "roads_by_class": Counter(), "road_km_by_class": Counter(),
           "landuse": Counter(), "points": Counter()}
    in_square = Counter()
    for way in data["ways"]:
        tags = way["tags"]
        if "highway" not in tags:
            continue
        line = LineString(en(way["coords"]))
        if not line.intersects(keep):
            continue
        feats["roads"].append({"type": "Feature", "properties": props(tags, ROAD_PROPS, way["id"]),
                               "geometry": mapping(line)})
        inside = line.intersection(square)
        if not inside.is_empty:
            rep["roads_by_class"][tags["highway"]] += 1
            rep["road_km_by_class"][tags["highway"]] += inside.length / 1000.0
            if tags.get("junction") in ("roundabout", "circular"):
                in_square["roundabout_ways"] += 1
            for k in ("lanes", "maxspeed", "surface", "sidewalk", "lit", "turn:lanes", "width"):
                if k in tags:
                    in_square[f"roads_with_{k}"] += 1
            if tags.get("bridge") not in (None, "no"):
                in_square["bridge_ways"] += 1
            if tags.get("tunnel") not in (None, "no"):
                in_square["tunnel_ways"] += 1
    for area in data["areas"]:
        tags = area["tags"]
        polys = []
        for outer, inners in area["polygons"]:
            try:
                p = Polygon(en(outer), [en(i) for i in inners if len(i) >= 4])
            except (ValueError, shapely.errors.GEOSException):
                continue
            if not p.is_valid:
                p = p.buffer(0)
            polys += [g for g in getattr(p, "geoms", [p]) if g.geom_type == "Polygon" and g.area > 0.5]
        if not polys:
            continue
        geom = polys[0] if len(polys) == 1 else MultiPolygon(polys)
        if not geom.intersects(keep):
            continue
        is_building = "building" in tags and tags["building"] != "no"
        layer = "buildings" if is_building else "landuse"
        keys = BUILDING_PROPS if is_building else AREA_PROPS
        if not is_building and not any(k in tags for k in ("landuse", "natural", "leisure", "water", "waterway",
                                                           "amenity", "man_made")):
            continue
        feats[layer].append({"type": "Feature",
                             "properties": props(tags, keys, area["id"], {"osm_type": "relation" if area.get("relation") else "way",
                                                                          "area_m2": round(geom.area, 1)}),
                             "geometry": mapping(geom)})
        if geom.centroid.within(square):
            if is_building:
                rep["buildings"][tags["building"]] += 1
                for k in ("height", "building:levels", "roof:shape", "roof:material", "building:material", "name"):
                    if k in tags:
                        in_square[f"buildings_with_{k}"] += 1
            else:
                kind = next((f"{k}={tags[k]}" for k in ("landuse", "natural", "leisure", "waterway", "amenity") if k in tags), "?")
                rep["landuse"][kind] += 1
    for nd in data["nodes"]:
        x, z = cfg.lonlat_to_game(nd["lon"], nd["lat"])
        e, n = cfg.game_to_en(x, z)
        pt = Point(round(float(e), 2), round(float(n), 2))
        if not pt.within(keep):
            continue
        feats["points"].append({"type": "Feature", "properties": props(nd["tags"], POINT_PROPS, nd["id"]),
                                "geometry": mapping(pt)})
        if pt.within(square):
            rep["points"][nd["tags"].get("highway") or "barrier=" + nd["tags"].get("barrier", "?")] += 1
    for b in _read_barriers(cfg, src):
        line = LineString(en(b["coords"]))
        if line.intersects(keep):
            feats["barriers"].append({"type": "Feature", "properties": props(b["tags"], BARRIER_PROPS, b["id"]),
                                      "geometry": mapping(line)})
            if line.intersects(square):
                in_square["barrier_ways"] += 1
                in_square["barrier_km"] += line.intersection(square).length / 1000.0

    crs = {"type": "name", "properties": {"name": "urn:ogc:def:crs:EPSG::7856"}}
    sizes = {}
    for name, fs in feats.items():
        path = out_dir / f"{name}.geojson"
        with open(path, "w", encoding="utf-8") as f:
            json.dump({"type": "FeatureCollection", "name": name, "crs": crs, "features": fs}, f,
                      separators=(",", ":"), ensure_ascii=False)
        sizes[name] = {"features": len(fs), "bytes": path.stat().st_size}
        log(f"  {path.name:18s} {len(fs):7d} features  {human(path.stat().st_size)}")
    report = {
        "crs": cfg.crs, "origin_en": [round(e0, 3), round(n0, 3)], "square_en": [round(v, 3) for v in cfg.square_en()],
        "note": "counts are for features inside the playable 16 km square (buildings by centroid); the files keep a 300 m margin",
        "files": sizes,
        "buildings_total": sum(rep["buildings"].values()),
        "buildings_by_type": dict(rep["buildings"].most_common()),
        "road_ways_by_class": dict(rep["roads_by_class"].most_common()),
        "road_km_by_class": {k: round(v, 1) for k, v in rep["road_km_by_class"].most_common()},
        "landuse": dict(rep["landuse"].most_common(40)),
        "points": dict(rep["points"].most_common()),
        "tag_coverage": {k: (round(v, 1) if isinstance(v, float) else v) for k, v in sorted(in_square.items())},
        "attribution": oranpark.OSM_CREDIT,
    }
    common.save_json(out_dir / "report.json", report)
    log(f"buildings in the square: {report['buildings_total']}; road ways: {sum(rep['roads_by_class'].values())}; "
        f"roundabout ways: {in_square['roundabout_ways']}")
    log("  roads by class: " + ", ".join(f"{k} {v}" for k, v in rep["roads_by_class"].most_common(12)))
    return report


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("step", choices=["clip", "overpass", "layers", "envelope"])
    ap.add_argument("--config", type=Path)
    ap.add_argument("--pbf", type=Path, help="source .osm.pbf (default: osm.pbf in the config)")
    a = ap.parse_args(argv)
    cfg = oranpark.Config(a.config)
    if a.step == "envelope":
        print(",".join(f"{v:.5f}" for v in cfg.envelope_wsen()))
    elif a.step == "clip":
        clip(cfg, a.pbf or cfg.p(cfg.raw["osm"]["pbf"]), cfg.p(cfg.raw["osm"]["clip"]))
    elif a.step == "overpass":
        overpass(cfg)
    else:
        layers(cfg)
    return 0


if __name__ == "__main__":
    sys.exit(main())

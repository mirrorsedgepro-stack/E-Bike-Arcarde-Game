"""OSM tags -> game metadata: surface enum, road classes, left-hand-traffic lanes.

The numeric values mirror `enum class Surface` in
native/core/include/ebike/api.hpp. tests/test_map_data.py parses that header
and fails when the two drift apart.
"""
from __future__ import annotations

import math
import re

# ebike::Surface (api.hpp). Keep order and values identical to the header.
SURFACES = ["DryAsphalt", "WetAsphalt", "PaintMetal", "PumpTarmac", "Hardpack",
            "Gravel", "Mud", "Sand", "Grass", "Wood"]
SURFACE_ID = {name: i for i, name in enumerate(SURFACES)}
SURFACE_NONE = 255  # water / not rideable, only used in the surface raster

DRIVING_SIDE = "left"  # New South Wales

# OSM `surface=*` -> ebike::Surface. Wetness is a run-time state, so nothing
# maps to WetAsphalt here.
OSM_SURFACE = {
    "asphalt": "DryAsphalt", "paved": "DryAsphalt", "chipseal": "DryAsphalt", "bitumen": "DryAsphalt",
    "concrete": "PumpTarmac", "concrete:plates": "PumpTarmac", "concrete:lanes": "PumpTarmac",
    "paving_stones": "PumpTarmac", "sett": "PumpTarmac", "cobblestone": "PumpTarmac",
    "unhewn_cobblestone": "PumpTarmac", "bricks": "PumpTarmac", "brick": "PumpTarmac",
    "stone": "PumpTarmac", "rock": "PumpTarmac", "tiles": "PumpTarmac", "tartan": "PumpTarmac",
    "acrylic": "PumpTarmac", "rubber": "PumpTarmac",
    "metal": "PaintMetal", "metal_grid": "PaintMetal", "steel": "PaintMetal",
    "wood": "Wood", "woodchips": "Hardpack",
    "dirt": "Hardpack", "earth": "Hardpack", "ground": "Hardpack", "compacted": "Hardpack",
    "clay": "Hardpack", "dirt/sand": "Hardpack",
    "gravel": "Gravel", "fine_gravel": "Gravel", "unpaved": "Gravel", "pebblestone": "Gravel",
    "shells": "Gravel",
    "mud": "Mud",
    "sand": "Sand",
    "grass": "Grass", "grass_paver": "Grass", "artificial_turf": "Grass",
}

# highway classes that carry motor traffic (lane graph) vs. everything a bike
# can use but a pursuit car cannot (the evasion network).
ROAD_CLASSES = {
    "motorway", "motorway_link", "trunk", "trunk_link", "primary", "primary_link",
    "secondary", "secondary_link", "tertiary", "tertiary_link", "unclassified",
    "residential", "living_street", "service", "road", "busway",
}
PATH_CLASSES = {"footway", "path", "cycleway", "pedestrian", "steps", "track", "bridleway", "corridor"}
SKIP_CLASSES = {"proposed", "construction", "abandoned", "platform", "raceway", "elevator",
                "bus_stop", "rest_area", "services", "razed", "planned", "disused", "via_ferrata"}

# class -> (default lanes for a two-way way, lane width m, default limit km/h)
# NSW defaults: 50 km/h built-up, 110 km/h motorway; arterials are signposted.
ROAD_DEFAULTS = {
    "motorway": (2, 3.5, 110), "motorway_link": (1, 3.5, 80),
    "trunk": (2, 3.5, 80), "trunk_link": (1, 3.5, 60),
    "primary": (2, 3.3, 60), "primary_link": (1, 3.3, 60),
    "secondary": (2, 3.3, 60), "secondary_link": (1, 3.3, 50),
    "tertiary": (2, 3.2, 50), "tertiary_link": (1, 3.2, 50),
    "unclassified": (2, 3.0, 50), "residential": (2, 3.0, 50), "road": (2, 3.0, 50),
    "living_street": (1, 3.0, 10), "service": (1, 2.75, 20), "busway": (1, 3.5, 60),
}
PATH_WIDTH = {"footway": 1.8, "path": 1.2, "cycleway": 2.5, "pedestrian": 5.0, "steps": 2.0,
              "track": 3.0, "bridleway": 2.0, "corridor": 2.0}


def way_surface(tags: dict) -> tuple[str, str]:
    """-> (ebike::Surface name, reason). reason is 'tag' or the fallback rule used."""
    s = (tags.get("surface") or "").strip().lower()
    if s in OSM_SURFACE:
        return OSM_SURFACE[s], "tag"
    hw = tags.get("highway", "")
    if hw == "track":
        grade = tags.get("tracktype", "")
        if grade in ("grade1", "grade2"):
            return "Hardpack", "track grade1-2"
        return "Gravel", "track (fire trail)"
    if hw in ("path", "bridleway"):
        return "Hardpack", f"{hw} default"
    if hw in ("footway", "pedestrian", "steps", "corridor"):
        if tags.get("bridge") == "boardwalk" or tags.get("man_made") == "pier":
            return "Wood", "boardwalk"
        return "PumpTarmac", f"{hw} default (concrete footpath)"
    return "DryAsphalt", "sealed road default"


def area_class(tags: dict) -> tuple[str, int] | None:
    """Land-use polygon -> (kind, surface id) or None when the game ignores it."""
    nat, lu, lei = tags.get("natural"), tags.get("landuse"), tags.get("leisure")
    explicit = OSM_SURFACE.get((tags.get("surface") or "").lower())
    sid = lambda n: SURFACE_ID[explicit or n]  # noqa: E731
    if nat in ("water", "bay", "strait") or lu in ("reservoir", "basin") \
            or tags.get("waterway") in ("riverbank", "dock") or lei == "swimming_pool":
        return "water", SURFACE_NONE
    if nat in ("beach", "sand", "dune"):
        return "beach", SURFACE_ID["Sand"]
    if nat in ("wetland", "mud"):
        return "wetland", SURFACE_ID["Mud"]
    if nat in ("bare_rock", "rock", "scree", "cliff"):
        return "rock", SURFACE_ID["PumpTarmac"]
    if nat == "wood" or lu == "forest":
        return "wood", sid("Hardpack")
    if lei in ("skatepark",) or tags.get("cycling") == "pump_track" \
            or (lei == "track" and tags.get("sport") in ("bmx", "cycling", "skateboard")):
        return "skatepark", sid("PumpTarmac")
    if lei == "pitch":
        return "pitch", sid("Grass")
    if lei in ("park", "garden", "playground", "golf_course", "dog_park", "nature_reserve", "common") \
            or lu in ("grass", "recreation_ground", "meadow", "village_green", "cemetery", "greenfield") \
            or nat in ("grassland", "scrub", "heath"):
        return ("park" if lei else "grass"), sid("Grass")
    if tags.get("amenity") == "parking" and tags.get("parking", "surface") in ("surface", "street_side", "lane"):
        return "parking", sid("DryAsphalt")
    if lu in ("construction", "brownfield", "quarry", "landfill"):
        return "construction", sid("Gravel")
    if tags.get("man_made") == "pier":
        return "pier", sid("Wood")
    return None


_NUM = re.compile(r"[-+]?\d+(?:\.\d+)?")


def parse_float(v, default=None):
    if v is None:
        return default
    m = _NUM.search(str(v).replace(",", "."))
    return float(m.group()) if m else default


def parse_length_m(v) -> float | None:
    """OSM width/height: '12', '12 m', '40 ft', \"12'6\\\"\" -> metres."""
    if v is None:
        return None
    s = str(v).strip().lower()
    n = parse_float(s)
    if n is None:
        return None
    if "ft" in s or "'" in s or "feet" in s:
        return n * 0.3048
    return n


def parse_maxspeed(tags: dict, highway: str) -> tuple[int, str]:
    v = tags.get("maxspeed")
    n = parse_float(v)
    if n is not None and n > 0:
        if "mph" in str(v):
            n *= 1.609344
        return int(round(n)), "tag"
    if highway in ROAD_DEFAULTS:
        if highway == "service" and tags.get("service") in ("parking_aisle", "driveway", "alley"):
            return 10, "default"
        return ROAD_DEFAULTS[highway][2], "default"
    return (25 if highway in ("cycleway", "track") else 10), "default"


def oneway_direction(tags: dict) -> int:
    """1 = one-way along the way, -1 = one-way against it, 0 = two-way."""
    v = (tags.get("oneway") or "").lower()
    if v in ("yes", "true", "1"):
        return 1
    if v in ("-1", "reverse"):
        return -1
    if v in ("no", "false", "0"):
        return 0
    if tags.get("junction") in ("roundabout", "circular") or tags.get("highway") in ("motorway", "motorway_link"):
        return 1
    return 0


def lane_layout(tags: dict, highway: str, oneway: int) -> dict:
    """Lane metadata for left-hand traffic.

    Offsets are lateral distances from the way's centre-line in metres,
    NEGATIVE = left of the way's direction, POSITIVE = right of it. In
    left-hand traffic the lanes that travel WITH the way sit on its LEFT half.
    Lane index 0 is the kerbside lane of its direction.
    `oneway` must already be normalised to 0 or 1 (reverse the points of a
    oneway=-1 way before calling).
    """
    d_lanes, d_width, _ = ROAD_DEFAULTS.get(highway, (1, 3.0, 50))
    n = parse_float(tags.get("lanes"))
    source = "tag"
    if n is None or n < 1 or n > 12:
        source = "default"
        if not oneway or highway in ("motorway", "trunk"):
            n = d_lanes  # dual carriageways are mapped as two one-way ways
        else:
            n = max(1, math.ceil(d_lanes / 2))
    n = int(n)
    if oneway:
        fwd, back = n, 0
    else:
        f, b = parse_float(tags.get("lanes:forward")), parse_float(tags.get("lanes:backward"))
        if f is not None and b is not None and f + b <= n:
            fwd, back = int(f), int(b)
        elif n == 1:
            fwd, back = 1, 0  # single shared lane, both directions use it
        else:
            fwd = int(math.ceil(n / 2))
            back = n - fwd
    total_w = parse_length_m(tags.get("width"))
    if total_w and 1.5 <= total_w / n <= 6.0:
        lane_w, w_source = total_w / n, "tag"
    else:
        lane_w, w_source = d_width, "default"
    carriage = (fwd + back) * lane_w
    centres = []
    for i in range(fwd):   # left half, kerb first
        centres.append({"dir": 1, "index": i, "offset_m": round(-carriage / 2 + (i + 0.5) * lane_w, 3)})
    for i in range(back):  # right half; their kerb is the way's right edge
        centres.append({"dir": -1, "index": i, "offset_m": round(carriage / 2 - (i + 0.5) * lane_w, 3)})
    return {
        "driving_side": DRIVING_SIDE, "total": n, "forward": fwd, "backward": back,
        "shared_single_lane": bool(not oneway and n == 1),
        "lane_width_m": round(lane_w, 2), "carriageway_width_m": round(carriage, 2),
        "source": source, "width_source": w_source, "centres": centres,
        "turn_lanes": tags.get("turn:lanes") or tags.get("turn:lanes:forward"),
        "bus_lane": any(k in tags for k in ("lanes:bus", "bus:lanes", "busway")),
    }


def building_height(tags: dict) -> tuple[float | None, str]:
    h = parse_length_m(tags.get("height") or tags.get("building:height"))
    if h and h > 0:
        return round(h, 1), "height"
    lv = parse_float(tags.get("building:levels"))
    if lv and lv > 0:
        return round(lv * 3.2 + parse_float(tags.get("roof:levels"), 0.0) * 3.0, 1), "levels"
    return None, "missing"  # the importer applies the zone default

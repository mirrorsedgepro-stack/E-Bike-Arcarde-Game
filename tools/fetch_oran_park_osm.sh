#!/usr/bin/env bash
# OpenStreetMap for the Oran Park 1:1 map: download, clip, extract layers.
#
#   tools/fetch_oran_park_osm.sh              # Geofabrik Australia (~1 GB, resumable) -> clip -> layers
#   tools/fetch_oran_park_osm.sh --overpass   # quick mode: only the 17 x 16.6 km envelope via Overpass (~20 polite requests)
#   tools/fetch_oran_park_osm.sh --layers     # only rebuild the GeoJSON layers + report from the existing clip
#   tools/fetch_oran_park_osm.sh --force      # download again even when the md5 matches
#
# Output (raw_data/ is git-ignored):
#   raw_data/osm/australia-latest.osm.pbf     Geofabrik extract, md5-verified
#   raw_data/osm/oran_park_16km.osm.pbf       clip (complete ways, multipolygons)
#   raw_data/osm/layers/{buildings,roads,landuse,barriers,points}.geojson   EPSG:7856
#   raw_data/osm/layers/report.json           counts for the 16 km square
#
# The brief used `osmium extract` / `osmium tags-filter`. osmium-tool is not in
# the Arch repositories, so the clip is done with pyosmium (python-osmium) in
# scripts/assets/oranpark_osm.py; the result is the same kind of file.
# Data (c) OpenStreetMap contributors, ODbL 1.0.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PY="${PYTHON:-python3}"
OSM_DIR="${ROOT}/raw_data/osm"
URL="$(jq -r .osm.geofabrik_url "${ROOT}/tools/oran_park.json")"
PBF="${OSM_DIR}/$(basename "$URL")"
UA="ebike-sim-asset-pipeline/0.1 (open-source game asset fetch script; curl)"
MODE=geofabrik
FORCE=0
for arg in "$@"; do
    case "$arg" in
        --overpass) MODE=overpass ;;
        --layers) MODE=layers ;;
        --force) FORCE=1 ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done
for tool in curl jq md5sum "$PY"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done
"$PY" -c "import osmium, shapely, pyproj, numpy" 2>/dev/null || {
    echo "missing Python modules: sudo pacman -S python-osmium python-shapely python-pyproj python-numpy" >&2; exit 1; }
mkdir -p "$OSM_DIR"

echo "==> download envelope (W,S,E,N): $("$PY" "${ROOT}/scripts/assets/oranpark_osm.py" envelope)"

if [[ "$MODE" == overpass ]]; then
    "$PY" "${ROOT}/scripts/assets/oranpark_osm.py" overpass
elif [[ "$MODE" == geofabrik ]]; then
    echo "==> ${URL}"
    curl -fsSL -A "$UA" -o "${PBF}.md5.new" "${URL}.md5"
    WANT="$(cut -d' ' -f1 "${PBF}.md5.new")"
    HAVE=""
    # A finished file is recognised by its recorded md5; anything else is resumed.
    if [[ -f "$PBF" && -f "${PBF}.md5" && "$FORCE" == 0 && "$(cut -d' ' -f1 "${PBF}.md5")" == "$WANT" && -f "${PBF}.ok" ]]; then
        HAVE="$WANT"
        echo "    up to date (md5 ${WANT})"
    fi
    if [[ "$HAVE" != "$WANT" && -f "$PBF" && "$FORCE" == 0 && "$(md5sum "$PBF" | cut -d' ' -f1)" == "$WANT" ]]; then
        # Complete file from an earlier run (or a manual download): nothing to fetch.
        mv "${PBF}.md5.new" "${PBF}.md5"; touch "${PBF}.ok"; HAVE="$WANT"
        echo "    already complete, md5 ok (${WANT}), $(stat -c %s "$PBF") bytes"
    fi
    if [[ "$HAVE" != "$WANT" ]]; then
        # Geofabrik replaces the file daily: a partial download of yesterday's file cannot be resumed.
        if [[ -f "${PBF}.md5" && "$(cut -d' ' -f1 "${PBF}.md5")" != "$WANT" ]] || [[ "$FORCE" == 1 ]]; then
            rm -f "$PBF" "${PBF}.ok"
        fi
        mv "${PBF}.md5.new" "${PBF}.md5"
        curl -fL -C - --retry 8 --retry-delay 10 -A "$UA" -o "$PBF" "$URL"
        GOT="$(md5sum "$PBF" | cut -d' ' -f1)"
        if [[ "$GOT" != "$WANT" ]]; then
            echo "md5 mismatch: got ${GOT}, Geofabrik says ${WANT}. Delete ${PBF} and run again." >&2
            exit 1
        fi
        touch "${PBF}.ok"
        echo "    md5 ok (${GOT}), $(stat -c %s "$PBF") bytes"
    fi
    rm -f "${PBF}.md5.new"
    CLIP="${ROOT}/$(jq -r .osm.clip "${ROOT}/tools/oran_park.json")"
    if [[ ! -f "$CLIP" || "$PBF" -nt "$CLIP" ]]; then
        "$PY" "${ROOT}/scripts/assets/oranpark_osm.py" clip --pbf "$PBF"
    else
        echo "==> clip is up to date: ${CLIP}"
    fi
fi

echo "==> layers (EPSG:7856)"
"$PY" "${ROOT}/scripts/assets/oranpark_osm.py" layers
echo "==> done. Next: tools/build_oran_park_terrain.py"

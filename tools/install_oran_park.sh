#!/usr/bin/env bash
# Install the built Oran Park map into a Godot project's res://assets.
#
#   tools/install_oran_park.sh                       # copy into game/assets
#   tools/install_oran_park.sh --dest /path/to/project/assets
#   tools/install_oran_park.sh --link                # symlink the two directories instead of copying
#   tools/install_oran_park.sh --chunks "6,6,9,9"    # only these chunks (same syntax as the build tools)
#   tools/install_oran_park.sh --server              # only what the headless ARM64 server needs (height fields,
#                                                    # building collision, lane graph, rail JSON + rail collision)
#   tools/install_oran_park.sh --dry-run
#
# Source: assets_cache/oran_park (built by tools/build_oran_park_*.py and tools/fetch_oran_park_textures.py).
# Installs  map_data/  ->  <dest>/map_data/            (heightmaps, surface, server, chunks, road_graph, indexes)
#           textures/oran_park/ -> <dest>/textures/oran_park/
# Nothing else under <dest> is touched; files that disappeared from the source are NOT deleted from <dest>.
# After installing, run `godot --headless --path game --import` once.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${ROOT}/$(jq -r .paths.out "${ROOT}/tools/oran_park.json")"
DEST="${ROOT}/$(jq -r .paths.install "${ROOT}/tools/oran_park.json")"
MODE=copy; CHUNKS=""; SERVER=0; DRY=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dest) DEST="$(realpath -m "$2")"; shift 2 ;;
        --link) MODE=link; shift ;;
        --chunks) CHUNKS="$2"; shift 2 ;;
        --server) SERVER=1; shift ;;
        --dry-run) DRY=(--dry-run); shift ;;
        -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[[ -d "${SRC}/map_data" ]] || { echo "nothing built yet: ${SRC}/map_data is missing" >&2; exit 1; }
command -v rsync >/dev/null 2>&1 || { echo "rsync is required" >&2; exit 1; }
[[ ${#DRY[@]} -gt 0 ]] || mkdir -p "$DEST"

if [[ "$MODE" == link ]]; then
    for d in map_data textures/oran_park; do
        [[ -d "${SRC}/${d}" ]] || continue
        mkdir -p "$(dirname "${DEST}/${d}")"
        if [[ -e "${DEST}/${d}" && ! -L "${DEST}/${d}" ]]; then
            # A real directory. Replacing it is refused; when it holds nothing but placeholders (README.md,
            # .gitkeep, as the tracked game/assets/map_data does) or links from an earlier --link run, every
            # entry of the source is linked INSIDE it instead.
            if [[ -n "$(find "${DEST}/${d}" -mindepth 1 -maxdepth 1 ! -name README.md ! -name .gitkeep ! -type l -print -quit)" ]]; then
                echo "refusing to link into ${DEST}/${d}: it contains real files (remove them or install by copy)" >&2; exit 1
            fi
            for e in "${SRC}/${d}"/*; do
                [[ -e "$e" ]] || continue
                [[ "$(basename "$e")" == README.md ]] && continue
                [[ ${#DRY[@]} -gt 0 ]] && { echo "would link ${DEST}/${d}/$(basename "$e") -> $e"; continue; }
                ln -sfn "$e" "${DEST}/${d}/$(basename "$e")"
            done
            [[ ${#DRY[@]} -gt 0 ]] || echo "linked the entries of ${SRC}/${d} into ${DEST}/${d}"
            continue
        fi
        [[ ${#DRY[@]} -gt 0 ]] && { echo "would link ${DEST}/${d} -> ${SRC}/${d}"; continue; }
        ln -sfn "${SRC}/${d}" "${DEST}/${d}"
        echo "linked ${DEST}/${d} -> ${SRC}/${d}"
    done
    exit 0
fi

FILTER=()
if [[ -n "$CHUNKS" ]]; then
    # Per-chunk files are selected by their stem; shared files (indexes, graph, materials) always go.
    mapfile -t STEMS < <(cd "$ROOT" && python3 -c '
import sys
sys.path.insert(0, "scripts/assets")
import oranpark
for cx, cz in oranpark.Config().parse_chunks(sys.argv[1]):
    print(f"{cx:02d}_{cz:02d}")' "$CHUNKS")
    for s in "${STEMS[@]}"; do
        FILTER+=(--include "chunk_${s}*" --include "s_${s}.png")
    done
    FILTER+=(--include '*/' --include '*.json' --include '*.bin' --include '.gdignore' --include 'README.md'
             --include 'ATTRIBUTION.txt' --exclude 'chunk_*' --exclude 's_*.png')
fi
if [[ "$SERVER" == 1 ]]; then
    # Headless server: heightfields, collision prisms, footprints, lane graph, grind rails (splines, index and
    # collision; never the visual chunk_XX_YY_rails.glb). No visuals, no textures.
    rsync -a "${DRY[@]}" --info=stats1 --exclude 'chunks/rails/*.glb' "${FILTER[@]}" \
        --include 'server/***' --include 'chunks/' --include 'chunks/collision/***' \
        --include 'chunks/rails/' --include 'chunks/rails/*.json' --include 'chunks/rails/col/***' \
        --include 'road_graph.json' --include 'road_graph.bin' --include 'index.json' --include 'ATTRIBUTION.txt' \
        --exclude '*' "${SRC}/map_data/" "${DEST}/map_data/"
    [[ ${#DRY[@]} -gt 0 ]] && echo "dry run: nothing was copied" || echo "installed the server subset into ${DEST}/map_data"
    exit 0
fi
( cd "$ROOT" && rsync -a "${DRY[@]}" --info=stats1 "${FILTER[@]}" "${SRC}/map_data/" "${DEST}/map_data/" )
if [[ -d "${SRC}/textures/oran_park" ]]; then
    [[ ${#DRY[@]} -gt 0 ]] || mkdir -p "${DEST}/textures"
    rsync -a "${DRY[@]}" --info=stats1 "${SRC}/textures/oran_park/" "${DEST}/textures/oran_park/"
fi
if [[ ${#DRY[@]} -gt 0 ]]; then echo "dry run: nothing was copied"; else
    echo "installed into ${DEST} (map_data, textures/oran_park). Now: godot --headless --path <project> --import"
fi

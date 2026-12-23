#!/usr/bin/env bash
# Turns the user's model archives in "3d models/" into game-ready files under
# assets_cache/processed/ (git-ignored). Nothing is written into game/: run
# install_user_models.sh afterwards.
#
#   scripts/models/process_user_models.sh [what...] [options]
#     what            any of: extract inventory tokyo bikes cars   (default: all)
#     --extent-m N    Tokyo: side of the extended map in metres (default 1000)
#     --seed N        Tokyo: layout seed (default 7)
#     --world-scale S Tokyo: scale the game applies to the scene (default 2.0, see docs/USER_MODELS.md)
#     --debadge       cars: drop logo / badge / lettering nodes before processing
#     --previews      also render preview pictures (previews/ next to each output)
#
# The archives are untrusted input: they are only unpacked (path-checked) into
# assets_cache/user_models/<name>/ and read as data; nothing in them is executed.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S="${ROOT}/scripts/models"
SRC="${ROOT}/3d models"
U="${ROOT}/assets_cache/user_models"
P="${ROOT}/assets_cache/processed"
EXTENT=1000; SEED=7; SCALE=2.0; DEBADGE=(); PREVIEWS=(); WHAT=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --extent-m) EXTENT="$2"; shift ;;
        --seed) SEED="$2"; shift ;;
        --world-scale) SCALE="$2"; shift ;;
        --debadge) DEBADGE=(--debadge) ;;
        --previews) PREVIEWS=(--previews) ;;
        extract|inventory|tokyo|bikes|cars) WHAT+=("$1") ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[[ ${#WHAT[@]} -eq 0 ]] && WHAT=(extract inventory tokyo bikes cars)
command -v blender >/dev/null || { echo "blender not found" >&2; exit 1; }
bl() { blender --background --python-exit-code 1 --python "$@" 2>&1 | grep -E "^(tokyo|bike_scan|bike_parts|car|bl_tokyo)[a-z_]*:|Error|Traceback|^  File " || true; }
need() { [[ -e "$1" ]] || { echo "  skipped: $2 not found ($1)"; return 1; }; }

for what in "${WHAT[@]}"; do
    case "${what}" in
    extract)
        echo "==> extract"
        python3 -I "${S}/extract_user_models.py" "${SRC}" "${U}" ;;
    inventory)
        echo "==> inventory"
        mkdir -p "${P}/inventory"
        python3 -I "${S}/inspect_models.py" "${U}" --nodes --json "${P}/inventory/inventory.json"
        echo "  ${P}/inventory/inventory.json" ;;
    tokyo)
        echo "==> tokyo"
        T="$(find "${U}/tokyo-scene-gameready" -name '*.glb' 2>/dev/null | head -n 1)"
        need "${T:-missing}" "Tokyo scene" || continue
        O="${P}/maps/tokyo"; mkdir -p "${O}"
        python3 -I "${S}/tokyo_collision.py" "${T}" "${O}"
        bl "${S}/bl_tokyo.py" -- "${T}" "${O}" "${PREVIEWS[@]}"
        python3 -I "${S}/tokyo_layout.py" "${O}" --extent-m "${EXTENT}" --seed "${SEED}" --world-scale "${SCALE}" ;;
    bikes)
        echo "==> bikes"
        for cfg in "${S}"/bikes/*.json; do
            id="$(basename "${cfg}" .json)"
            kind="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("kind","parts"))' "${cfg}")"
            rel="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["source"])' "${cfg}")"
            need "${U}/${rel}" "bike ${id}" || continue
            mkdir -p "${P}/bikes/${id}"
            bl "${S}/bl_bike_${kind}.py" -- "${cfg}" "${U}" "${P}/bikes/${id}" "${PREVIEWS[@]}"
        done ;;
    cars)
        echo "==> cars"
        car() {   # <archive dir> <id> <title>
            local g; g="$(find "${U}/$1" -name '*.glb' 2>/dev/null | head -n 1)"
            need "${g:-missing}" "car $2" || return 0
            mkdir -p "${P}/cars/$2"
            bl "${S}/bl_car.py" -- "${g}" "${P}/cars/$2" "$2" --title "$3" "${DEBADGE[@]}" "${PREVIEWS[@]}"
        }
        car hyundai-elantra-n-2026  sedan_n  "Sedan (Hyundai Elantra N 2026)"
        car hyundai-santa-fe-2026   suv_fe   "SUV (Hyundai Santa Fe 2026)"
        car hyundai-santa-cruz-2024 ute_cruz "Ute (Hyundai Santa Cruz 2024)" ;;
    esac
done
echo "done. Next: scripts/models/install_user_models.sh   (then: godot --headless --path game --import)"

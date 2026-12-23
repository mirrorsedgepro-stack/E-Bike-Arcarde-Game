#!/usr/bin/env bash
# fetch_all.sh — Phase 0: fetch, generate and convert every asset category.
#
#   scripts/assets/fetch_all.sh                    # everything -> game/assets
#   scripts/assets/fetch_all.sh --dry-run          # show sizes and plans only
#   scripts/assets/fetch_all.sh --textures --hdri  # just those categories
#   scripts/assets/fetch_all.sh --map -- --chunks 7,5,8,6
#   scripts/assets/fetch_all.sh --dest assets_cache/out
#
# Arguments after `--` are passed to build_map_data.py.
# Root packages come from `sudo scripts/install-deps-sudo.sh`; without them a
# project-local venv (.venv/) is used when it exists. See docs/ASSETS.md.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/../.." && pwd)"

DO_TEXTURES=0; DO_HDRI=0; DO_MAP=0; DO_VFX=0; DO_MODELS=0; ANY=0
DRY_RUN=0
DEST=""
HDRI_RES="1K"
MAP_ARGS=()

usage() { sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while (( $# > 0 )); do
    case "$1" in
        --textures) DO_TEXTURES=1; ANY=1 ;;
        --hdri)     DO_HDRI=1; ANY=1 ;;
        --map)      DO_MAP=1; ANY=1 ;;
        --vfx)      DO_VFX=1; ANY=1 ;;
        --models)   DO_MODELS=1; ANY=1 ;;
        --dry-run)  DRY_RUN=1 ;;
        --dest)     [[ $# -ge 2 ]] || { echo "error: --dest needs a directory" >&2; exit 2; }
                    DEST="$2"; shift ;;
        --dest=*)   DEST="${1#--dest=}" ;;
        --hdri-res) [[ $# -ge 2 ]] || { echo "error: --hdri-res needs 1K or 2K" >&2; exit 2; }
                    HDRI_RES="$2"; shift ;;
        -h|--help)  usage; exit 0 ;;
        --)         shift; MAP_ARGS=("$@"); break ;;
        *)          usage >&2; echo "error: unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done
if (( ANY == 0 )); then
    DO_TEXTURES=1; DO_HDRI=1; DO_MAP=1; DO_VFX=1; DO_MODELS=1
fi

# Pick an interpreter that has the modules: system python first (pacman
# packages), the project venv second.
have_modules() { "$1" -c "import $2" >/dev/null 2>&1; }
pick_python() {
    local mods="$1" cand
    for cand in python3 "${ROOT}/.venv/bin/python"; do
        if command -v "$cand" >/dev/null 2>&1 && have_modules "$cand" "$mods"; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}
need_python() {
    local what="$1" mods="$2"
    if ! pick_python "$mods"; then
        {
            echo "error: no Python with the modules needed for ${what} (${mods})."
            echo "  Arch / CachyOS:  sudo scripts/install-deps-sudo.sh"
            echo "  without root:    python3 -m venv .venv && .venv/bin/pip install numpy pyproj shapely Pillow rasterio osmium"
        } >&2
        return 1
    fi
}

COMMON=()
[[ -n "$DEST" ]] && COMMON+=(--dest "$DEST")
(( DRY_RUN == 1 )) && COMMON+=(--dry-run)

FAILED=()
step() {
    local name="$1"; shift
    printf '\n\033[1;34m==>\033[0m %s\n' "$name"
    printf '    $'; printf ' %q' "$@"; printf '\n'
    if ! "$@"; then
        FAILED+=("$name")
    fi
}

if (( DO_TEXTURES == 1 )); then
    if PY="$(need_python "textures" "PIL")"; then
        step "PBR textures" "$PY" "${HERE}/fetch_textures.py" "${COMMON[@]}"
        step "Liveries and road markings" "$PY" "${HERE}/gen_liveries.py" "${COMMON[@]}"
    else FAILED+=("PBR textures"); fi
fi
if (( DO_HDRI == 1 )); then
    step "HDRIs" python3 "${HERE}/fetch_hdris.py" --res "$HDRI_RES" "${COMMON[@]}"
fi
if (( DO_VFX == 1 )); then
    if PY="$(need_python "VFX flipbooks" "PIL, numpy")"; then
        step "VFX sprites and flipbooks" "$PY" "${HERE}/fetch_vfx.py" "${COMMON[@]}"
    else FAILED+=("VFX"); fi
fi
if (( DO_MAP == 1 )); then
    if PY="$(need_python "the map pipeline" "numpy, pyproj, shapely, PIL")"; then
        if ! have_modules "$PY" "osgeo.gdal" && ! have_modules "$PY" "rasterio"; then
            echo "error: the map pipeline needs GDAL's Python binding (pacman: python-gdal) or rasterio (venv)" >&2
            FAILED+=("Sydney map data")
        else
            step "Sydney map data" "$PY" "${HERE}/build_map_data.py" --r16 "${COMMON[@]}" "${MAP_ARGS[@]}"
        fi
    else FAILED+=("Sydney map data"); fi
fi
if (( DO_MODELS == 1 )); then
    step "3D models: manual checklist" python3 "${HERE}/fetch_models.py" "${COMMON[@]}" checklist
    if (( DRY_RUN == 0 )); then
        step "3D models: ledger check" python3 "${HERE}/fetch_models.py" "${COMMON[@]}" check
    fi
fi
if (( DRY_RUN == 0 )); then
    step "Attribution file" python3 "${HERE}/gen_attribution.py"
fi

printf '\n'
if (( ${#FAILED[@]} > 0 )); then
    printf '\033[1;31mfailed:\033[0m %s\n' "${FAILED[*]}" >&2
    exit 1
fi
if (( DRY_RUN == 1 )); then
    echo "dry run finished: nothing was downloaded or written."
else
    echo "done. Next: godot --headless --path game --import   (compresses the new textures; takes a few minutes)"
    echo "Manual downloads that remain (ELVIS LiDAR, Sketchfab, Mixamo, Kenney / Quaternius kits): docs/ASSETS.md"
fi

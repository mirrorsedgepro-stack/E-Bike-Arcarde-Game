#!/usr/bin/env bash
# install_user_models.sh — copy the processed user models into the game.
#
#   scripts/models/install_user_models.sh [--dry-run] [--dest <godot project dir>] [what...]
#
#   what      any of: tokyo bikes cars   (default: everything that has been processed)
#   --dest    Godot project to install into (default: <repo>/game)
#   --dry-run only print what would be copied
#
# Source:  <repo>/assets_cache/processed/{maps/tokyo,bikes/<id>,cars/<id>}
# Target:  <dest>/assets/models/{maps/tokyo,bikes/<id>,cars/<id>}
# Only game files are copied (.glb .json .png .jpg); previews and intermediate
# files stay in the cache. Idempotent: unchanged files are skipped (size+mtime).
# The target directory is git-ignored; these models are third-party and must
# not be committed (see docs/USER_MODELS.md).
# Afterwards run:  scripts/import_project.sh   (or `godot --headless --path game --import`)
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC="${ROOT}/assets_cache/processed"
DEST="${ROOT}/game"
DRY=0
WHAT=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY=1 ;;
        --dest) DEST="$(realpath -m "$2")"; shift ;;
        -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        tokyo|bikes|cars) WHAT+=("$1") ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[[ ${#WHAT[@]} -eq 0 ]] && WHAT=(tokyo bikes cars)
[[ -f "${DEST}/project.godot" ]] || { echo "not a Godot project: ${DEST}" >&2; exit 1; }
[[ -d "${SRC}" ]] || { echo "nothing processed yet: run scripts/models/process_user_models.sh" >&2; exit 1; }

copied=0; skipped=0; bytes=0
install_dir() {   # $1 = source dir, $2 = target dir
    local from="$1" to="$2" f rel size
    [[ -d "$from" ]] || return 0
    while IFS= read -r -d '' f; do
        rel="${f#"$from"/}"
        case "$rel" in
            previews/*|*/previews/*|tokyo_group_boxes.json|tokyo_visual.json|*_report.json) continue ;;
        esac
        size=$(stat -c %s "$f")
        if [[ -f "$to/$rel" && "$(stat -c '%s %Y' "$f")" == "$(stat -c '%s %Y' "$to/$rel")" ]]; then
            skipped=$((skipped + 1)); continue
        fi
        printf '  %-58s %8.2f MB\n' "${to#"$DEST"/}/$rel" "$(awk "BEGIN{print $size/1048576}")"
        if [[ $DRY -eq 0 ]]; then
            mkdir -p "$(dirname "$to/$rel")"
            cp -p "$f" "$to/$rel"
        fi
        copied=$((copied + 1)); bytes=$((bytes + size))
    done < <(find "$from" -type f \( -name '*.glb' -o -name '*.json' -o -name '*.png' -o -name '*.jpg' \) -print0 | sort -z)
}

for w in "${WHAT[@]}"; do
    case "$w" in
        tokyo) echo "==> maps/tokyo"; install_dir "${SRC}/maps/tokyo" "${DEST}/assets/models/maps/tokyo" ;;
        bikes) echo "==> bikes"; install_dir "${SRC}/bikes" "${DEST}/assets/models/bikes" ;;
        cars)  echo "==> cars";  install_dir "${SRC}/cars"  "${DEST}/assets/models/cars" ;;
    esac
done
verb="copied"; [[ $DRY -eq 1 ]] && verb="would copy"
printf '%s %d files (%.1f MB), %d already up to date -> %s/assets/models\n' \
    "$verb" "$copied" "$(awk "BEGIN{print $bytes/1048576}")" "$skipped" "$DEST"
[[ $DRY -eq 1 || $copied -eq 0 ]] || echo "next: godot --headless --path '${DEST}' --import"

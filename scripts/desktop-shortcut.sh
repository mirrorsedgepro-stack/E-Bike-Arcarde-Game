#!/usr/bin/env bash
# desktop-shortcut.sh — desktop launchers for frozen test builds and the final game.
#
#   scripts/desktop-shortcut.sh test  "<label>" [commit]   frozen copy of a commit + a desktop shortcut
#   scripts/desktop-shortcut.sh final [commit]             remove every test shortcut/copy, leave one final shortcut
#   scripts/desktop-shortcut.sh list
#
# A test build is a separate checkout of one commit under ~/Games/ebike-sim/,
# so work going on in the project folder cannot break it. Assets that are not
# in git (models, map data) and the built extension are linked/copied from the
# project folder. Run as your normal user; no sudo.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILDS="${EBIKE_BUILDS_DIR:-${HOME}/Games/ebike-sim}"
DESKTOP="$(xdg-user-dir DESKTOP 2>/dev/null || echo "${HOME}/Desktop")"
GODOT="${GODOT:-}"
if [[ -z "${GODOT}" ]]; then
    if [[ -x "${ROOT}/tools/godot" ]]; then GODOT="${ROOT}/tools/godot"; else GODOT="$(command -v godot)"; fi
fi
TEST_PREFIX="E-Bike Sim (Test"
FINAL_NAME="E-Bike Sim"

make_copy() {   # $1 = destination dir, $2 = commit
    local dest="$1" commit="$2"
    rm -rf "${dest}"
    mkdir -p "${dest}"
    git -C "${ROOT}" archive "${commit}" | tar -x -C "${dest}"
    mkdir -p "${dest}/game/bin" "${dest}/game/assets"
    cp "${ROOT}"/game/bin/*.so "${dest}/game/bin/"
    local entry name
    for entry in "${ROOT}"/game/assets/*; do
        name="$(basename -- "${entry}")"
        [[ -e "${dest}/game/assets/${name}" ]] || ln -s "${entry}" "${dest}/game/assets/${name}"
    done
    if [[ -d "${ROOT}/game/addons" ]]; then
        [[ -e "${dest}/game/addons" ]] || ln -s "${ROOT}/game/addons" "${dest}/game/addons"
    fi
    echo "importing ${dest} (first time takes a minute or two)"
    "${GODOT}" --headless --path "${dest}/game" --import >"${dest}/import.log" 2>&1 || true
    if grep -Eq 'SCRIPT ERROR|Parse Error' "${dest}/import.log"; then
        echo "warning: import reported script errors, see ${dest}/import.log" >&2
    fi
    cat >"${dest}/play.sh" <<EOF
#!/usr/bin/env bash
# Starts this build. Extra arguments go to the game, e.g. --map=oran_park --env=dusk
map_args=("\$@")
[[ \${#map_args[@]} -eq 0 ]] && map_args=(--map=tokyo)
exec "${GODOT}" --path "${dest}/game" res://maps/map_launcher.tscn -- "\${map_args[@]}"
EOF
    chmod +x "${dest}/play.sh"
}

write_launcher() {   # $1 = file name (without .desktop), $2 = build dir, $3 = comment
    local file="${DESKTOP}/$1.desktop"
    cat >"${file}" <<EOF
[Desktop Entry]
Type=Application
Name=$1
Comment=$3
Exec="$2/play.sh"
Path=$2
Icon=applications-games
Terminal=false
Categories=Game;
EOF
    chmod +x "${file}"
    gio set "${file}" metadata::trusted true 2>/dev/null || true
    echo "shortcut: ${file}"
}

cmd="${1:-list}"
case "${cmd}" in
test)
    label="${2:?usage: desktop-shortcut.sh test \"<label>\" [commit]}"
    commit="$(git -C "${ROOT}" rev-parse --short "${3:-HEAD}")"
    n=1
    while compgen -G "${DESKTOP}/${TEST_PREFIX} ${n} *.desktop" >/dev/null || [[ -d "${BUILDS}/test-${n}" ]]; do n=$((n + 1)); done
    dest="${BUILDS}/test-${n}"
    make_copy "${dest}" "${commit}"
    write_launcher "${TEST_PREFIX} ${n} - ${label})" "${dest}" "Test build ${n}, commit ${commit}: ${label}"
    ;;
final)
    commit="$(git -C "${ROOT}" rev-parse --short "${2:-HEAD}")"
    dest="${BUILDS}/final"
    make_copy "${dest}" "${commit}"
    shopt -s nullglob
    for f in "${DESKTOP}/${TEST_PREFIX} "*.desktop; do rm -f -- "${f}"; echo "removed: ${f}"; done
    for d in "${BUILDS}"/test-*; do rm -rf -- "${d}"; echo "removed: ${d}"; done
    write_launcher "${FINAL_NAME}" "${dest}" "E-Bike Simulator, commit ${commit}"
    ;;
list)
    shopt -s nullglob
    for f in "${DESKTOP}/${TEST_PREFIX} "*.desktop "${DESKTOP}/${FINAL_NAME}.desktop"; do echo "${f}"; done
    ;;
*)
    echo "usage: desktop-shortcut.sh test \"<label>\" [commit] | final [commit] | list" >&2
    exit 2
    ;;
esac

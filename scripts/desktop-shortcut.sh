#!/usr/bin/env bash
# desktop-shortcut.sh — desktop launchers for frozen test builds and the final game.
#
#   scripts/desktop-shortcut.sh test  "<label>" [commit]   frozen copy of a commit + a desktop shortcut
#   scripts/desktop-shortcut.sh final [commit]             remove every test shortcut/copy, leave one final shortcut
#   scripts/desktop-shortcut.sh list
#
# `final` without a commit prefers a packaged build (scripts/package.sh) when
# one exists under build/dist/: the newest package folder is copied to
# ~/Games/ebike-sim/final and the shortcut starts its launcher, with the
# package's own icon. Build the package first with
# `scripts/package.sh --with-user-assets` to keep your local models and maps
# (that build is for this machine only). With a commit, or when no package
# exists, `final` makes a frozen checkout as the test builds do.
#
# A test build is a separate checkout of one commit under ~/Games/ebike-sim/,
# so work going on in the project folder cannot break it. Assets that are not
# in git (models, map data) and the built extension are linked/copied from the
# project folder. Run as your normal user; no sudo.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILDS="${EBIKE_BUILDS_DIR:-${HOME}/Games/ebike-sim}"
DESKTOP="${EBIKE_DESKTOP_DIR:-$(xdg-user-dir DESKTOP 2>/dev/null || echo "${HOME}/Desktop")}"
DIST="${EBIKE_DIST_DIR:-${ROOT}/build/dist}"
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
    # Symlink every asset file that is not in git (tracked folders already exist).
    cp -Rsn "${ROOT}/game/assets/." "${dest}/game/assets/"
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
# Starts this build. No arguments: the main menu. Extra arguments go to the
# game, e.g. --map=oran_park --env=dusk starts straight in that map.
# (A build from before the main menu existed opens its default map instead.)
game_args=("\$@")
[[ \${#game_args[@]} -eq 0 ]] && game_args=(--menu)
exec "${GODOT}" --path "${dest}/game" res://maps/map_launcher.tscn -- "\${game_args[@]}"
EOF
    chmod +x "${dest}/play.sh"
}

# Newest packaged build folder under build/dist (empty when there is none).
newest_package() {
    local d best="" best_t=0 t
    shopt -s nullglob
    for d in "${DIST}"/ebike-sim-*-linux-x86_64*/; do
        d="${d%/}"
        [[ -x "${d}/ebike-sim.sh" && -x "${d}/ebike-sim.x86_64" && -f "${d}/ebike-sim.pck" ]] || continue
        t="$(stat -c %Y "${d}/ebike-sim.pck")"
        if [[ ${t} -gt ${best_t} ]]; then best_t=${t}; best="${d}"; fi
    done
    shopt -u nullglob
    echo "${best}"
}

write_launcher() {   # $1 = file name (without .desktop), $2 = build dir, $3 = comment, [$4 = launcher, $5 = icon]
    local file="${DESKTOP}/$1.desktop" launcher="${4:-play.sh}" icon="${5:-applications-games}"
    mkdir -p "${DESKTOP}"
    cat >"${file}" <<EOF
[Desktop Entry]
Type=Application
Name=$1
Comment=$3
Exec="$2/${launcher}"
Path=$2
Icon=${icon}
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
    dest="${BUILDS}/final"
    package=""
    [[ -n "${2:-}" ]] || package="$(newest_package)"
    if [[ -n "${package}" ]]; then
        stamp="$(head -n 1 "${package}/VERSION" 2>/dev/null || basename "${package}")"
        head_commit="$(git -C "${ROOT}" rev-parse --short=7 HEAD 2>/dev/null || echo "")"
        if [[ -n "${head_commit}" && "${stamp}" != *"${head_commit}"* ]]; then
            echo "note: the packaged build (${stamp}) is not from the current commit ${head_commit}; run scripts/package.sh to refresh it" >&2
        fi
        echo "using the packaged build ${package}"
        rm -rf "${dest}"
        mkdir -p "${BUILDS}"
        cp -R "${package}" "${dest}"
    else
        commit="$(git -C "${ROOT}" rev-parse --short "${2:-HEAD}")"
        make_copy "${dest}" "${commit}"
    fi
    shopt -s nullglob
    for f in "${DESKTOP}/${TEST_PREFIX} "*.desktop; do rm -f -- "${f}"; echo "removed: ${f}"; done
    for d in "${BUILDS}"/test-*; do rm -rf -- "${d}"; echo "removed: ${d}"; done
    if [[ -n "${package}" ]]; then
        icon="applications-games"
        [[ -f "${dest}/ebike-sim.png" ]] && icon="${dest}/ebike-sim.png"
        write_launcher "${FINAL_NAME}" "${dest}" "E-Bike Simulator ${stamp}" "ebike-sim.sh" "${icon}"
    else
        write_launcher "${FINAL_NAME}" "${dest}" "E-Bike Simulator, commit ${commit}"
    fi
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

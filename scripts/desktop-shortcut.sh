#!/usr/bin/env bash
# desktop-shortcut.sh — desktop launchers for frozen test builds and the final game.
#
#   scripts/desktop-shortcut.sh test  "<label>" [commit]   frozen copy of a commit + a desktop shortcut
#   scripts/desktop-shortcut.sh final [commit]             remove every test shortcut/copy, leave one final shortcut
#   scripts/desktop-shortcut.sh final --package=DIR        the same, with this packaged build
#   scripts/desktop-shortcut.sh list
#
# `final` without a commit uses a packaged build (scripts/package.sh) when one
# exists under build/dist/: the newest PRIVATE package (`*-private`, made by
# `scripts/package.sh --with-user-assets`, the one with your local models and
# maps) or, when there is no private one, the newest package of any kind. The
# folder is copied to ~/Games/ebike-sim/final and the shortcut starts its
# launcher, with the package's own icon. With a commit, or when no package
# exists, `final` makes a frozen checkout as the test builds do.
#
# `final` leaves exactly one "E-Bike Sim.desktop" on the desktop and removes
# "E-Bike Sim (Test N - ...).desktop" and ~/Games/ebike-sim/test-*. A menu
# entry made earlier by a package's install-desktop.sh is pointed at the final
# copy too, so no entry keeps starting an older build. Nothing else is touched.
#
# A test build is a separate checkout of one commit under ~/Games/ebike-sim/,
# so work going on in the project folder cannot break it. Assets that are not
# in git (models, map data) and the built extension are linked/copied from the
# project folder. Run as your normal user; no sudo.
#
# Environment: EBIKE_BUILDS_DIR (default ~/Games/ebike-sim), EBIKE_DESKTOP_DIR
# (default: xdg-user-dir DESKTOP, else ~/Desktop), EBIKE_DIST_DIR (default
# build/dist), GODOT.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILDS="${EBIKE_BUILDS_DIR:-${HOME}/Games/ebike-sim}"
DESKTOP="${EBIKE_DESKTOP_DIR:-$(xdg-user-dir DESKTOP 2>/dev/null || echo "${HOME}/Desktop")}"
DIST="${EBIKE_DIST_DIR:-${ROOT}/build/dist}"
GODOT="${GODOT:-}"
if [[ -z "${GODOT}" ]]; then
    # Only the frozen checkouts need the editor binary; a packaged build does not.
    if [[ -x "${ROOT}/tools/godot" ]]; then GODOT="${ROOT}/tools/godot"; else GODOT="$(command -v godot || true)"; fi
fi
TEST_PREFIX="E-Bike Sim (Test"
FINAL_NAME="E-Bike Sim"

die() { echo "desktop-shortcut: $*" >&2; exit 1; }

[[ "${BUILDS}" == /* && "${DESKTOP}" == /* ]] \
    || die "the builds and desktop folders must be absolute paths (${BUILDS:-?}, ${DESKTOP:-?})"

make_copy() {   # $1 = destination dir, $2 = commit
    local dest="$1" commit="$2"
    [[ -n "${GODOT}" && -x "${GODOT}" ]] || die "no Godot editor binary (tools/godot, PATH or \$GODOT)"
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
    cat >"${dest}/play.sh" <<PLAY_EOF
#!/usr/bin/env bash
# Starts this build. No arguments: the main menu. Extra arguments go to the
# game, e.g. --map=oran_park --env=dusk starts straight in that map.
# (A build from before the main menu existed opens its default map instead.)
game_args=("\$@")
[[ \${#game_args[@]} -eq 0 ]] && game_args=(--menu)
# glibc gives every worker thread its own malloc arena and never shrinks one:
# without these two the game's memory climbs by 40 - 50 MiB per map load for a
# long time although nothing is held (docs/KNOWN_ISSUES.md W4). Yours win.
export MALLOC_ARENA_MAX="\${MALLOC_ARENA_MAX:-2}" MALLOC_MMAP_THRESHOLD_="\${MALLOC_MMAP_THRESHOLD_:-262144}"
exec "${GODOT}" --path "${dest}/game" res://maps/map_launcher.tscn -- "\${game_args[@]}"
PLAY_EOF
    chmod +x "${dest}/play.sh"
}

is_package() {   # $1 = folder
    [[ -x "$1/ebike-sim.sh" && -x "$1/ebike-sim.x86_64" && -f "$1/ebike-sim.pck" ]]
}

# The packaged build `final` uses: the newest private one under build/dist,
# else the newest of any flavour (empty when there is none). "Newest" is the
# time the pack was written. Half-written exports (NAME.tmp) are skipped.
newest_package() {
    local d t best="" best_t=0 priv="" priv_t=0
    shopt -s nullglob
    for d in "${DIST}"/ebike-sim-*-linux-x86_64*/; do
        d="${d%/}"
        [[ "${d}" != *.tmp ]] || continue
        is_package "${d}" || continue
        t="$(stat -c %Y "${d}/ebike-sim.pck")"
        if [[ ${t} -gt ${best_t} ]]; then best_t=${t}; best="${d}"; fi
        if [[ "${d}" == *-private && ${t} -gt ${priv_t} ]]; then priv_t=${t}; priv="${d}"; fi
    done
    shopt -u nullglob
    echo "${priv:-${best}}"
}

# Exec= value: the path as one quoted argument (desktop entry specification:
# backslash, double quote, backtick and dollar are escaped, % is doubled).
exec_quote() {
    local v="$1"
    v="${v//\\/\\\\}"
    v="${v//\"/\\\"}"
    v="${v//\`/\\\`}"
    v="${v//\$/\\\$}"
    v="${v//%/%%}"
    printf '"%s"' "${v}"
}

write_launcher() {   # $1 = entry name, $2 = build dir, $3 = comment, [$4 = launcher, $5 = icon, $6 = extra lines]
    local base="${1//\//-}" launcher="${4:-play.sh}" icon="${5:-applications-games}" extra="${6:-}"
    local file="${DESKTOP}/${base}.desktop"
    mkdir -p "${DESKTOP}"
    {
        echo "[Desktop Entry]"
        echo "Type=Application"
        echo "Name=$1"
        echo "Comment=$3"
        echo "Exec=$(exec_quote "$2/${launcher}")"
        echo "Path=$2"
        echo "Icon=${icon}"
        echo "Terminal=false"
        echo "Categories=Game;"
        [[ -z "${extra}" ]] || printf '%s\n' "${extra}"
    } >"${file}.new"
    # Plasma starts a desktop file without asking only when it is executable;
    # the gio flag is what GNOME-based desktops look at.
    chmod 0755 "${file}.new"
    mv -f -- "${file}.new" "${file}"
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
    package=""; package_arg=""; commit_arg=""
    for arg in "${@:2}"; do
        case "${arg}" in
            --package=*) package_arg="${arg#*=}" ;;
            -*) echo "unknown option: ${arg}" >&2; exit 2 ;;
            *) commit_arg="${arg}" ;;
        esac
    done
    if [[ -n "${package_arg}" ]]; then
        [[ -z "${commit_arg}" ]] || { echo "desktop-shortcut: give a commit or --package=, not both" >&2; exit 2; }
        package="$(cd -- "${package_arg}" 2>/dev/null && pwd)" || die "no such folder: ${package_arg}"
        is_package "${package}" || die "${package} is not a packaged build (ebike-sim.sh, ebike-sim.x86_64, ebike-sim.pck)"
    elif [[ -z "${commit_arg}" ]]; then
        package="$(newest_package)"
    fi
    if [[ -n "${package}" ]]; then
        stamp="$(head -n 1 "${package}/VERSION" 2>/dev/null || true)"
        [[ -n "${stamp}" ]] || stamp="$(basename "${package}")"
        head_commit="$(git -C "${ROOT}" rev-parse --short=7 HEAD 2>/dev/null || echo "")"
        if [[ -n "${head_commit}" && "${stamp}" != *"${head_commit}"* ]]; then
            echo "note: the packaged build (${stamp}) is not from the current commit ${head_commit}; run scripts/package.sh --with-user-assets to refresh it" >&2
        fi
        if [[ ! -f "${package}/PRIVATE_BUILD_DO_NOT_SHARE.txt" ]]; then
            echo "note: ${package} is a distributable build without your local models and maps; scripts/package.sh --with-user-assets makes the private one" >&2
        fi
        echo "using the packaged build ${package}"
        mkdir -p "${BUILDS}"
        # Copy first, swap afterwards: a failed copy leaves the old final build in place.
        incoming="${BUILDS}/.final.incoming"
        rm -rf "${incoming}"
        cp -R --reflink=auto "${package}" "${incoming}"
        is_package "${incoming}" || { rm -rf "${incoming}"; die "the copy of ${package} is incomplete"; }
        rm -rf "${dest}"
        mv "${incoming}" "${dest}"
    else
        commit="$(git -C "${ROOT}" rev-parse --short "${commit_arg:-HEAD}")"
        make_copy "${dest}" "${commit}"
    fi
    shopt -s nullglob
    for f in "${DESKTOP}/${TEST_PREFIX} "*.desktop; do rm -f -- "${f}"; echo "removed: ${f}"; done
    for d in "${BUILDS}"/test-*; do rm -rf -- "${d}"; echo "removed: ${d}"; done
    shopt -u nullglob
    if [[ -n "${package}" ]]; then
        icon="applications-games"
        [[ -f "${dest}/ebike-sim.png" ]] && icon="${dest}/ebike-sim.png"
        # X-EBike-Package marks the shortcut as ours for install-desktop.sh --uninstall.
        write_launcher "${FINAL_NAME}" "${dest}" "E-Bike Simulator ${stamp}" "ebike-sim.sh" "${icon}" \
            "StartupWMClass=${FINAL_NAME}"$'\n'"X-EBike-Package=${dest}"
        # A menu entry from an earlier install-desktop.sh would keep starting the build it was made from.
        menu_entry="${XDG_DATA_HOME:-${HOME}/.local/share}/applications/ebike-sim.desktop"
        if [[ -f "${menu_entry}" && -x "${dest}/install-desktop.sh" ]]; then
            EBIKE_DESKTOP_DIR="${DESKTOP}" "${dest}/install-desktop.sh" >/dev/null
            echo "menu entry now starts ${dest}: ${menu_entry}"
        fi
    else
        write_launcher "${FINAL_NAME}" "${dest}" "E-Bike Simulator, commit ${commit}"
    fi
    ;;
list)
    shopt -s nullglob
    for f in "${DESKTOP}/${TEST_PREFIX} "*.desktop "${DESKTOP}/${FINAL_NAME}.desktop"; do
        if [[ -e "${f}" ]]; then echo "${f}"; fi
    done
    ;;
*)
    echo "usage: desktop-shortcut.sh test \"<label>\" [commit] | final [commit | --package=DIR] | list" >&2
    exit 2
    ;;
esac

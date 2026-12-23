#!/usr/bin/env bash
# package.sh — export the game for Linux x86_64 as a self-contained folder and
# a .tar.zst under build/dist/.
#
#   scripts/package.sh                     # distributable build: nothing git-ignored goes in
#   scripts/package.sh --with-user-assets  # PRIVATE build for this machine: also packs the local,
#                                          # git-ignored models / map data / fetched textures
#   scripts/package.sh --no-archive        # folder only, no .tar.zst
#   scripts/package.sh --check             # only report what is missing (templates, library), exit 0/3
#   scripts/package.sh --scene=res://...   # scene the launcher starts (default: see below)
#   scripts/package.sh --keep-stage        # leave build/package/stage for inspection
#
# Result (NAME = ebike-sim-<version>-<commit>-linux-x86_64[-private]):
#   build/dist/NAME/ebike-sim.x86_64       Godot release template (the engine)
#   build/dist/NAME/ebike-sim.pck          scripts, scenes, shaders, committed assets, build_info.json
#   build/dist/NAME/libebike.linux.template_release.x86_64.so   the GDExtension (physics core)
#   build/dist/NAME/ebike-sim.sh           launcher; install-desktop.sh; icon; README.txt; VERSION
#   build/dist/NAME/licenses/              engine + third-party licences, docs/ATTRIBUTION.md
#   build/dist/NAME/assets/...             (--with-user-assets only) raw map tiles from .gdignore folders
#   build/dist/NAME.tar.zst
#
# The default build contains only files that are (or could be) committed, so
# it runs with the procedural fallbacks: no user models, no downloaded map
# data. A --with-user-assets build may contain third-party models of unknown
# licence and maker badges: it is named "-private", carries a
# PRIVATE_BUILD_DO_NOT_SHARE.txt and must stay on the owner's machine.
#
# Needs: the release extension (scripts/build.sh release), the Godot editor
# binary (tools/godot, PATH or $GODOT) and the Linux export template of the
# same version. Templates are looked for in $EBIKE_TEMPLATES_DIR,
# ~/.local/share/godot/export_templates/<ver>/ and
# assets_cache/export_templates/<ver>/; when missing, the command to install
# them is printed (no sudo anywhere).
#
# The project folder is not modified: game/ is copied to build/package/stage
# and exported from there with scripts/export_presets.client.cfg.
#
# Start scene: the project's main scene, unless that is still the physics
# testbed, in which case the map launcher (res://maps/map_launcher.tscn). It
# is written into the staged project.godot (release templates do not accept a
# scene on the command line).
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
GODOT="${GODOT:-}"
if [[ -z "${GODOT}" ]]; then
    if [[ -x "${ROOT}/tools/godot" ]]; then GODOT="${ROOT}/tools/godot"; else GODOT="$(command -v godot || true)"; fi
fi
DIST="${EBIKE_DIST_DIR:-${ROOT}/build/dist}"
WORK="${ROOT}/build/package"
STAGE="${WORK}/stage"
PRESET="Linux Client x86_64"
APP="ebike-sim"
LIB="libebike.linux.template_release.x86_64.so"

WITH_USER=0; ARCHIVE=1; CHECK=0; KEEP_STAGE=0; SCENE=""
for arg in "$@"; do
    case "${arg}" in
        --with-user-assets) WITH_USER=1 ;;
        --no-archive) ARCHIVE=0 ;;
        --check) CHECK=1 ;;
        --keep-stage) KEEP_STAGE=1 ;;
        --scene=*) SCENE="${arg#*=}" ;;
        -h|--help) sed -n '2,37p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done

# Every step line carries the time since the start, so a log shows where it went.
T0="$(date +%s.%N)"
say() { printf '==> [%6.1f s] %s\n' "$(awk -v a="${T0}" -v b="$(date +%s.%N)" 'BEGIN { print b - a }')" "$*"; }
die() { echo "package: $*" >&2; exit 1; }

# ---- prerequisites ----------------------------------------------------------
missing=0
[[ -n "${GODOT}" && -x "${GODOT}" ]] || die "no Godot editor binary (tools/godot, PATH or \$GODOT)"
# "4.8.stable.official.6b1d9928d" -> "4.8.stable"
ENGINE_VER="$("${GODOT}" --version 2>/dev/null | head -n 1 | awk -F. '{print $1 "." $2 "." $3}')"
[[ "${ENGINE_VER}" =~ ^[0-9]+\.[0-9]+\.[a-z0-9]+$ ]] || die "cannot read the engine version from ${GODOT}"

TEMPLATE=""
for dir in "${EBIKE_TEMPLATES_DIR:-}" \
           "${XDG_DATA_HOME:-${HOME}/.local/share}/godot/export_templates/${ENGINE_VER}" \
           "${ROOT}/assets_cache/export_templates/${ENGINE_VER}"; do
    if [[ -n "${dir}" && -f "${dir}/linux_release.x86_64" ]]; then TEMPLATE="${dir}/linux_release.x86_64"; break; fi
done
if [[ -z "${TEMPLATE}" ]]; then
    missing=1
    cat >&2 <<EOF
package: the Godot ${ENGINE_VER} Linux export template is not installed.
Install it (about 1.3 GB download, 150 MB kept, SHA-512 verified, no sudo) with:

    GODOT_VERSION=${ENGINE_VER/.stable/-stable} "${ROOT}/scripts/fetch_export_templates.sh"

or, to keep it inside the project folder (git-ignored assets_cache/):

    GODOT_VERSION=${ENGINE_VER/.stable/-stable} "${ROOT}/scripts/fetch_export_templates.sh" --local

or in the Godot editor: Editor > Manage Export Templates > Download and Install.
EOF
fi
if [[ ! -f "${ROOT}/game/bin/${LIB}" ]]; then
    missing=1
    cat >&2 <<EOF
package: game/bin/${LIB} is not built. Build it with:

    "${ROOT}/scripts/build.sh" release
EOF
fi
for tool in tar zstd python3; do
    command -v "${tool}" >/dev/null 2>&1 || { echo "package: missing tool: ${tool}" >&2; missing=1; }
done
if [[ ${CHECK} -eq 1 ]]; then
    [[ ${missing} -eq 0 ]] && { echo "package: ready (template ${TEMPLATE})"; exit 0; }
    exit 3
fi
[[ ${missing} -eq 0 ]] || exit 3

# ---- version stamp ----------------------------------------------------------
VERSION="$(sed -n 's/^config\/version="\(.*\)"$/\1/p' "${ROOT}/game/project.godot" | head -n 1)"
[[ -n "${VERSION}" ]] || VERSION="0.0.0"
COMMIT=""; DIRTY=false
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    COMMIT="$(git -C "${ROOT}" rev-parse --short=7 HEAD)"
    [[ -z "$(git -C "${ROOT}" status --porcelain 2>/dev/null)" ]] || DIRTY=true
fi
BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
FLAVOUR="release"; SUFFIX=""
if [[ ${WITH_USER} -eq 1 ]]; then FLAVOUR="private"; SUFFIX="-private"; fi
NAME="${APP}-${VERSION}${COMMIT:+-${COMMIT}}-linux-x86_64${SUFFIX}"
OUT="${DIST}/${NAME}"

# ---- stage a copy of game/ --------------------------------------------------
say "staging game/ in ${STAGE} (${FLAVOUR})"
rm -rf "${STAGE}"
mkdir -p "${STAGE}/game"
if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    # Tracked and new files, never git-ignored ones.
    (cd "${ROOT}" && git ls-files -z --cached --others --exclude-standard -- game) \
        | (cd "${ROOT}" && while IFS= read -r -d '' f; do if [[ -e "${f}" ]]; then printf '%s\0' "${f}"; fi; done) \
        | (cd "${ROOT}" && tar --null -T - -cf -) | tar -xf - -C "${STAGE}"
else
    [[ ${WITH_USER} -eq 1 ]] || die "not a git checkout: cannot tell committed files from local assets (use --with-user-assets or package from a clone)"
    mkdir -p "${STAGE}/game"
    tar -C "${ROOT}/game" --exclude=./.godot --exclude=./bin -cf - . | tar -xf - -C "${STAGE}/game"
fi
if [[ ${WITH_USER} -eq 1 ]]; then
    say "adding local git-ignored assets (links followed)"
    # cp -L follows the links tools/install_oran_park.sh --link makes.
    cp -RL "${ROOT}/game/assets/." "${STAGE}/game/assets/"
    if [[ -d "${ROOT}/game/addons" ]]; then cp -RL "${ROOT}/game/addons" "${STAGE}/game/"; fi
fi
mkdir -p "${STAGE}/game/bin" "${STAGE}/game/.godot"
cp "${ROOT}"/game/bin/libebike.linux.*.x86_64.so "${STAGE}/game/bin/"
# Reuse the import cache of the project folder: saves re-compressing textures.
if [[ -d "${ROOT}/game/.godot/imported" ]]; then
    cp -R "${ROOT}/game/.godot/imported" "${STAGE}/game/.godot/"
fi
echo "res://ebike.gdextension" >"${STAGE}/game/.godot/extension_list.cfg"

cat >"${STAGE}/game/build_info.json" <<EOF
{"version": "${VERSION}", "commit": "${COMMIT}", "dirty": ${DIRTY}, "date": "${BUILD_DATE}", "flavour": "${FLAVOUR}"}
EOF

# The editor must not touch the player's settings or saves while packaging.
# (Sourced only here: the export templates above are looked up in the real
# XDG_DATA_HOME.)
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
ebike_use_home "${WORK}/xdg"

# The build is assembled in NAME.tmp and renamed at the end; a failed run
# must not leave that half-made folder among the finished packages.
cleanup_tmp() { rm -rf "${OUT}.tmp"; ebike_safe_cleanup; }
trap cleanup_tmp EXIT
rm -rf "${OUT}.tmp"; mkdir -p "${OUT}.tmp"
sed -e "s|@EXPORT_PATH@|${OUT}.tmp/${APP}.x86_64|" -e "s|@TEMPLATE_RELEASE@|${TEMPLATE}|" \
    "${ROOT}/scripts/export_presets.client.cfg" >"${STAGE}/game/export_presets.cfg"


say "importing the staged project"
timeout 3600 "${GODOT}" --headless --path "${STAGE}/game" --import >"${WORK}/import.log" 2>&1 || true
if grep -Eq 'SCRIPT ERROR|Parse Error' "${WORK}/import.log"; then
    grep -E 'SCRIPT ERROR|Parse Error' "${WORK}/import.log" | head -n 20 >&2
    die "the staged project has script errors (${WORK}/import.log)"
fi

# Official release templates refuse a scene path on the command line, so the
# scene the build starts with is written into the STAGED project.godot.
MAIN_SCENE="$(sed -n 's/^run\/main_scene="\(.*\)"$/\1/p' "${STAGE}/game/project.godot" | head -n 1)"
if [[ -z "${SCENE}" ]]; then
    if [[ -z "${MAIN_SCENE}" || "${MAIN_SCENE}" == "res://testbed/testbed.tscn" ]]; then
        SCENE="res://maps/map_launcher.tscn"
    else
        SCENE="${MAIN_SCENE}"
    fi
fi
[[ -f "${STAGE}/game/${SCENE#res://}" ]] || die "start scene ${SCENE} is not in the project"
if [[ "${SCENE}" != "${MAIN_SCENE}" ]]; then
    grep -q '^run/main_scene=' "${STAGE}/game/project.godot" || die "project.godot has no run/main_scene line"
    sed -i "s|^run/main_scene=.*$|run/main_scene=\"${SCENE}\"|" "${STAGE}/game/project.godot"
fi
say "start scene: ${SCENE}"

say "exporting \"${PRESET}\" with ${TEMPLATE}"
timeout 3600 "${GODOT}" --headless --path "${STAGE}/game" --export-release "${PRESET}" "${OUT}.tmp/${APP}.x86_64" \
    >"${WORK}/export.log" 2>&1 || { tail -n 40 "${WORK}/export.log" >&2; die "export failed (${WORK}/export.log)"; }
[[ -x "${OUT}.tmp/${APP}.x86_64" && -f "${OUT}.tmp/${APP}.pck" ]] \
    || { tail -n 40 "${WORK}/export.log" >&2; die "export produced no binary / pack (${WORK}/export.log)"; }
# Godot copies the library next to the binary; make sure it is the release one.
[[ -f "${OUT}.tmp/${LIB}" ]] || cp "${ROOT}/game/bin/${LIB}" "${OUT}.tmp/"
rm -f "${OUT}.tmp"/libebike.linux.template_debug.*.so

# Folders marked with .gdignore (raw height / surface tiles, chunk sidecars)
# are invisible to the exporter. The game reads them through res://, which in
# an exported build falls back to plain files relative to the working
# directory, so they ship loose next to the binary (the launcher cds there).
if [[ ${WITH_USER} -eq 1 ]]; then
    say "copying raw map tiles (.gdignore folders) next to the binary"
    while IFS= read -r -d '' marker; do
        rel="$(dirname "${marker#"${STAGE}/game/"}")"
        mkdir -p "${OUT}.tmp/$(dirname "${rel}")"
        cp -R "${STAGE}/game/${rel}" "${OUT}.tmp/$(dirname "${rel}")/"
    done < <(find "${STAGE}/game" -path "${STAGE}/game/.godot" -prune -o -name .gdignore -print0)
fi

# ---- launcher, icon, licences -----------------------------------------------
say "writing the launcher, icon and licence texts"
cat >"${OUT}.tmp/${APP}.sh" <<EOF
#!/usr/bin/env bash
# Starts the game from wherever this folder is.
#
#   ./${APP}.sh                          main menu
#   ./${APP}.sh --map=oran_park --env=dusk
#   ./${APP}.sh --headless --quit-after 600 -- --map=testbed
#
# With a "--" on the command line, what stands before it goes to the engine
# and what follows to the game; without one, every argument goes to the game.
# Starts ${SCENE} (fixed at packaging time).
HERE="\$(cd -- "\$(dirname -- "\${BASH_SOURCE[0]}")" && pwd)"
engine_args=(); game_args=(); seen=0
for a in "\$@"; do
    if [[ "\${a}" == "--" && \${seen} -eq 0 ]]; then seen=1; engine_args=("\${game_args[@]}"); game_args=(); continue; fi
    game_args+=("\${a}")
done
cd "\${HERE}" || exit 1
# glibc gives every worker thread its own malloc arena and never shrinks one:
# without these two the game's memory climbs by 40 - 50 MiB per map load for a
# long time although nothing is held (docs/KNOWN_ISSUES.md W4). Yours win.
export MALLOC_ARENA_MAX="\${MALLOC_ARENA_MAX:-2}" MALLOC_MMAP_THRESHOLD_="\${MALLOC_MMAP_THRESHOLD_:-262144}"
exec "\${HERE}/${APP}.x86_64" "\${engine_args[@]}" -- "\${game_args[@]}"
EOF
chmod +x "${OUT}.tmp/${APP}.sh"
install -m 0755 "${ROOT}/scripts/install-desktop.sh" "${OUT}.tmp/install-desktop.sh"
python3 "${ROOT}/scripts/gen_icon.py" "${OUT}.tmp/${APP}.png" --size 256 --svg "${OUT}.tmp/${APP}.svg"

mkdir -p "${OUT}.tmp/licenses"
cp "${ROOT}/docs/ATTRIBUTION.md" "${OUT}.tmp/licenses/ATTRIBUTION.md"
timeout 120 "${GODOT}" --headless --path "${STAGE}/game" -s "${ROOT}/scripts/dump_engine_licenses.gd" -- \
    "${OUT}.tmp/licenses/GODOT_ENGINE_AND_THIRD_PARTY.txt" >"${WORK}/licenses.log" 2>&1 \
    || die "could not write the engine licence text (${WORK}/licenses.log)"
[[ -s "${OUT}.tmp/licenses/GODOT_ENGINE_AND_THIRD_PARTY.txt" ]] || die "engine licence text is empty"
for lic in "${ROOT}"/build/template_release/_deps/godot-cpp-src/LICENSE.md \
           "${ROOT}"/build/template_debug/_deps/godot-cpp-src/LICENSE.md; do
    if [[ -f "${lic}" ]]; then cp "${lic}" "${OUT}.tmp/licenses/GODOT_CPP_LICENSE.md"; break; fi
done
if [[ ${WITH_USER} -eq 1 ]]; then
    [[ -f "${ROOT}/game/assets/map_data/ATTRIBUTION.txt" ]] \
        && cp -L "${ROOT}/game/assets/map_data/ATTRIBUTION.txt" "${OUT}.tmp/licenses/MAP_DATA_ATTRIBUTION.txt"
    cat >"${OUT}.tmp/PRIVATE_BUILD_DO_NOT_SHARE.txt" <<EOF
This build was made with --with-user-assets: it contains locally supplied 3D
models and map data that are not part of the repository. Their licences have
not been recorded and some models show real manufacturers' badges. Keep this
folder on the machine it was built on; do not upload or pass it on. For a
build you can share, run scripts/package.sh without --with-user-assets.
EOF
fi
printf '%s\n' "${VERSION}${COMMIT:+ ${COMMIT}}$([[ ${DIRTY} == true ]] && echo '+') ${BUILD_DATE} ${FLAVOUR}" >"${OUT}.tmp/VERSION"
cat >"${OUT}.tmp/README.txt" <<EOF
E-Bike Sim ${VERSION}${COMMIT:+ (${COMMIT}$([[ ${DIRTY} == true ]] && echo '+'))}, Linux x86_64, built ${BUILD_DATE}

Run:        ./${APP}.sh            (options: ./${APP}.sh --map=tokyo | oran_park | testbed)
Menu entry: ./install-desktop.sh   (add --desktop for a desktop shortcut, --uninstall to remove)

Needs a Vulkan-capable GPU and driver. Nothing is installed outside this
folder unless you run install-desktop.sh; saves and settings are in
~/.local/share/godot/app_userdata/E-Bike Sim/.

Contents: ${APP}.x86_64 (Godot ${ENGINE_VER} engine), ${APP}.pck (game data),
${LIB} (physics core), licenses/ (engine, third-party and asset credits).
$([[ ${WITH_USER} -eq 1 ]] && echo "
PRIVATE BUILD: see PRIVATE_BUILD_DO_NOT_SHARE.txt." || echo "
This build has no third-party models or map data: maps that need them are
replaced by their procedural fallbacks.")
EOF

rm -rf "${OUT}"
mv "${OUT}.tmp" "${OUT}"
[[ ${KEEP_STAGE} -eq 1 ]] || rm -rf "${STAGE}"

if [[ ${ARCHIVE} -eq 1 ]]; then
    say "compressing ${NAME}.tar.zst"
    tar -C "${DIST}" --zstd -cf "${DIST}/${NAME}.tar.zst" "${NAME}"
fi

say "done"
du -sh "${OUT}" | awk '{print "folder:  " $2 "  (" $1 ")"}'
[[ ${ARCHIVE} -eq 1 ]] && du -h "${DIST}/${NAME}.tar.zst" | awk '{print "archive: " $2 "  (" $1 ")"}'
echo "run:     ${OUT}/${APP}.sh"

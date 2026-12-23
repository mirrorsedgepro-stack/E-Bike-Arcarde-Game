#!/usr/bin/env bash
# test_packaging.sh — checks packaged builds made by scripts/package.sh: what
# is in them, that they start, and that they report the right version.
#
#   scripts/test_packaging.sh                    newest distributable and newest private build under build/dist
#   scripts/test_packaging.sh DIR [DIR...]       these package folders
#   scripts/test_packaging.sh --frames N         frames each headless start runs (default 300)
#
# Per package:
#   * layout: engine, pack, library, launcher, installer, icon, licences, VERSION
#   * VERSION, folder name and PRIVATE_BUILD_DO_NOT_SHARE.txt agree on the flavour
#   * pack contents (read straight from the .pck directory): no tests/, tools/,
#     *.md, *.sh, export_presets.cfg, no absolute path of the build machine;
#     a distributable pack holds nothing from game/assets/ that is not tracked
#     in git and has no loose assets/ folder; a private pack holds the Tokyo
#     and Oran Park data
#   * headless starts through ebike-sim.sh: main menu, --map=testbed,
#     --map=tokyo, --map=oran_park: exit 0, no engine error line; the private
#     build must load the real maps (no "not installed" fallback), the
#     distributable one must fall back
#   * BuildInfo inside the running build matches VERSION. A release template
#     runs neither `-s script` nor a scene path, so a hard-linked copy of the
#     package gets an override.cfg whose main scene is a small loose probe
#     scene (res:// falls back to plain files next to the binary).
#
# Saves, settings and logs of every start go to build/package/test/ (own
# XDG_* folders, --save-dir): the player's files are never touched.
#
# Prints "PACKAGING TEST: PASS" (exit 0) or the failed checks (exit 1). With
# no package to test: "SKIP: ..." and exit 0.
set -uo pipefail
export EBIKE_NO_HAPTICS=1      # automated runs never rumble a connected controller (game/feedback/haptics_gate.gd)

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="${EBIKE_DIST_DIR:-${ROOT}/build/dist}"
WORK="${EBIKE_PACKAGE_TEST_DIR:-${ROOT}/build/package/test}"
FRAMES=300
PACKAGES=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --frames) FRAMES="${2:?--frames needs a number}"; shift ;;
        --frames=*) FRAMES="${1#*=}" ;;
        -h|--help) sed -n '2,29p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "unknown argument: $1" >&2; exit 2 ;;
        *) PACKAGES+=("$(cd -- "$1" 2>/dev/null && pwd)") || { echo "no such folder: $1" >&2; exit 2; } ;;
    esac
    shift
done

newest() {   # $1 = 1: private packages, 0: distributable ones
    local d best="" best_t=0 t
    shopt -s nullglob
    for d in "${DIST}"/ebike-sim-*-linux-x86_64*/; do
        d="${d%/}"
        [[ "${d}" != *.tmp && -f "${d}/ebike-sim.pck" ]] || continue
        if [[ "$1" -eq 1 ]]; then [[ "${d}" == *-private ]] || continue; else [[ "${d}" != *-private ]] || continue; fi
        t="$(stat -c %Y "${d}/ebike-sim.pck")"
        if [[ ${t} -gt ${best_t} ]]; then best_t=${t}; best="${d}"; fi
    done
    shopt -u nullglob
    echo "${best}"
}
if [[ ${#PACKAGES[@]} -eq 0 ]]; then
    for flavour in 0 1; do
        p="$(newest "${flavour}")"
        [[ -z "${p}" ]] || PACKAGES+=("${p}")
    done
fi
if [[ ${#PACKAGES[@]} -eq 0 ]]; then
    echo "SKIP: no packaged build under ${DIST} (scripts/package.sh, scripts/package.sh --with-user-assets)"
    exit 0
fi

FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); }
bad() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok; else bad "${what}"; fi; }
check_not() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then bad "${what}"; else ok; fi; }

rm -rf "${WORK}"
mkdir -p "${WORK}"
unset DISPLAY WAYLAND_DISPLAY

# "size path" for every file in a Godot 4 pack (format 2 to 4).
list_pack() {
    python3 - "$1" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as f:
    if f.read(4) != b"GDPC":
        sys.exit("not a Godot pack")
    version, _major, _minor, _patch = struct.unpack("<4I", f.read(16))
    _flags, = struct.unpack("<I", f.read(4))
    f.read(8)                                   # file base
    if version >= 3:
        directory, = struct.unpack("<Q", f.read(8))
        f.seek(directory)
    else:
        f.read(16 * 4)
    count, = struct.unpack("<I", f.read(4))
    for _ in range(count):
        length, = struct.unpack("<I", f.read(4))
        path = f.read(length).rstrip(b"\0").decode("utf-8", "replace")
        _offset, size = struct.unpack("<QQ", f.read(16))
        f.read(16 + 4)                          # md5, flags
        print(size, path)
PY
}

run_headless() {   # $1 = launcher folder, $2 = log, rest = game arguments
    local dir="$1" log="$2"; shift 2
    XDG_DATA_HOME="${WORK}/xdg/data" XDG_CONFIG_HOME="${WORK}/xdg/config" XDG_CACHE_HOME="${WORK}/xdg/cache" \
        timeout 300 "${dir}/ebike-sim.sh" --headless --audio-driver Dummy --quit-after "${FRAMES}" -- \
        "$@" --no-first-run "--save-dir=${WORK}/saves" >"${log}" 2>&1
}

test_package() {
    local pkg="$1" name private=0 f listing files rc log start
    name="$(basename "${pkg}")"
    [[ "${name}" == *-private ]] && private=1
    echo "== ${name} ($(du -sh "${pkg}" | cut -f1), pack $(du -h "${pkg}/ebike-sim.pck" | cut -f1))"

    # ---- layout ----
    for f in ebike-sim.x86_64 ebike-sim.sh install-desktop.sh; do
        check "${name}: ${f} is executable" test -x "${pkg}/${f}"
    done
    for f in ebike-sim.pck libebike.linux.template_release.x86_64.so ebike-sim.png ebike-sim.svg README.txt VERSION \
             licenses/ATTRIBUTION.md licenses/GODOT_ENGINE_AND_THIRD_PARTY.txt; do
        check "${name}: ${f} exists and is not empty" test -s "${pkg}/${f}"
    done
    check_not "${name}: no debug library" compgen -G "${pkg}/libebike.linux.template_debug.*"
    check "${name}: install-desktop.sh is the current scripts/install-desktop.sh" cmp -s "${ROOT}/scripts/install-desktop.sh" "${pkg}/install-desktop.sh"
    local version_line flavour
    version_line="$(head -n 1 "${pkg}/VERSION" 2>/dev/null)"
    flavour="${version_line##* }"
    if [[ ${private} -eq 1 ]]; then
        check "${name}: VERSION says private (${version_line})" test "${flavour}" = "private"
        check "${name}: PRIVATE_BUILD_DO_NOT_SHARE.txt is there" test -s "${pkg}/PRIVATE_BUILD_DO_NOT_SHARE.txt"
        check "${name}: README names the private build" grep -q "PRIVATE BUILD" "${pkg}/README.txt"
    else
        check "${name}: VERSION says release (${version_line})" test "${flavour}" = "release"
        check_not "${name}: no private marker in a distributable build" test -e "${pkg}/PRIVATE_BUILD_DO_NOT_SHARE.txt"
        check_not "${name}: no loose assets/ folder in a distributable build" test -e "${pkg}/assets"
    fi
    check "${name}: folder name carries the version" test "${name#ebike-sim-"${version_line%% *}"}" != "${name}"

    # ---- pack contents ----
    listing="${WORK}/${name}.pck.txt"
    if list_pack "${pkg}/ebike-sim.pck" >"${listing}" 2>"${WORK}/${name}.pck.err"; then ok; else bad "${name}: cannot read the pack directory ($(head -n 1 "${WORK}/${name}.pck.err"))"; fi
    files="$(wc -l <"${listing}")"
    echo "   pack: ${files} files"
    check "${name}: the pack has files" test "${files}" -gt 100
    check "${name}: build_info.json is in the pack" grep -q ' build_info\.json$' "${listing}"
    check "${name}: the main menu scene is in the pack" grep -qE ' shell/main_menu\.tscn(\.remap)?$' "${listing}"
    f="$(grep -E ' (tests|tools|audio/tools)/|\.(md|sh|blend|blend1)$| export_presets\.cfg$' "${listing}" | head -n 5)"
    [[ -z "${f}" ]] && ok || bad "${name}: development files in the pack: ${f}"
    f="$(grep -iE '3d models|raw_data|assets_cache' "${listing}" | head -n 5)"
    [[ -z "${f}" ]] && ok || bad "${name}: source-asset folders in the pack: ${f}"
    # Absolute paths of the build machine (export_presets.cfg used to carry them).
    if grep -aqF -e "${ROOT}" -e "${HOME}/" "${pkg}/ebike-sim.pck"; then bad "${name}: the pack contains absolute paths of this machine"; else ok; fi
    if [[ ${private} -eq 0 ]]; then
        if git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            # Everything under assets/ must be a file git knows (or its .import / .remap).
            f="$(awk '{ $1 = ""; sub(/^ /, ""); print }' "${listing}" | grep '^assets/' | sed -E 's/\.(import|remap)$//' | sort -u \
                | comm -23 - <(git -C "${ROOT}" ls-files --cached --others --exclude-standard -- game/assets | sed 's|^game/||' | sort -u) | head -n 5)"
            [[ -z "${f}" ]] && ok || bad "${name}: git-ignored asset files in a distributable pack: ${f}"
        fi
        f="$(grep -E ' \.godot/imported/' "${listing}" | wc -l)"
        echo "   pack: ${f} imported resources"
        check "${name}: a distributable pack stays small (under 20 MB)" test "$(stat -c %s "${pkg}/ebike-sim.pck")" -lt 20000000
    else
        check "${name}: Tokyo models are in the pack" grep -q ' assets/models/maps/tokyo/' "${listing}"
        check "${name}: Oran Park chunks are in the pack" grep -q ' assets/map_data/chunks/' "${listing}"
        check "${name}: raw height tiles ship loose next to the binary" compgen -G "${pkg}/assets/map_data/heightmaps/*.r16"
    fi

    # ---- headless starts ----
    for target in menu testbed tokyo oran_park; do
        log="${WORK}/${name}.${target}.log"
        start=${SECONDS}
        if [[ "${target}" == menu ]]; then run_headless "${pkg}" "${log}" --menu; else run_headless "${pkg}" "${log}" "--map=${target}"; fi
        rc=$?
        echo "   ${target}: exit ${rc}, $((SECONDS - start)) s, $(grep -cE '^(SCRIPT )?ERROR' "${log}") error lines, $(grep -c '^WARNING' "${log}") warnings"
        [[ ${rc} -eq 0 ]] && ok || { bad "${name}: ${target} exits ${rc}"; tail -n 15 "${log}"; }
        check "${name}: ${target} starts the engine" grep -q '^Godot Engine' "${log}"
        if grep -Eq '^(SCRIPT )?ERROR' "${log}"; then bad "${name}: ${target} prints engine errors"; grep -E -A2 '^(SCRIPT )?ERROR' "${log}" | head -n 12; else ok; fi
        if [[ "${target}" == tokyo || "${target}" == oran_park ]]; then
            if [[ ${private} -eq 1 ]]; then
                check_not "${name}: ${target} is the real map, not the fallback pad" grep -Eq 'not installed|empty pad' "${log}"
            else
                check "${name}: ${target} falls back to the empty pad" grep -Eq 'not installed' "${log}"
            fi
        fi
    done

    # ---- BuildInfo from inside the running build ----
    local probe="${WORK}/${name}.probe"
    rm -rf "${probe}"
    if cp -al "${pkg}" "${probe}" 2>/dev/null || cp -R --reflink=auto "${pkg}" "${probe}"; then
        mkdir -p "${probe}/qa_probe"
        cat >"${probe}/qa_probe/probe.gd" <<'PROBE_EOF'
extends Node

func _ready() -> void:
	var d := BuildInfo.info()
	print("PROBE version=%s commit=%s dirty=%s date=%s flavour=%s packaged=%s" % [d["version"], d["commit"], d["dirty"], d["date"], d["flavour"], d["packaged"]])
	print("PROBE string=", BuildInfo.version_string())
	print("PROBE feature_template=", OS.has_feature("template"), " release=", OS.has_feature("release"), " client=", OS.has_feature("ebike_client"))
	get_tree().quit(0)
PROBE_EOF
        printf '[gd_scene load_steps=2 format=3]\n\n[ext_resource type="Script" path="res://qa_probe/probe.gd" id="1"]\n\n[node name="Probe" type="Node"]\nscript = ExtResource("1")\n' >"${probe}/qa_probe/probe.tscn"
        printf '[application]\nrun/main_scene="res://qa_probe/probe.tscn"\n' >"${probe}/override.cfg"
        log="${WORK}/${name}.probe.log"
        FRAMES=600 run_headless "${probe}" "${log}"
        rc=$?
        [[ ${rc} -eq 0 ]] && ok || { bad "${name}: the BuildInfo probe exits ${rc}"; tail -n 15 "${log}"; }
        local want_version want_commit want_dirty=false want_date
        read -r want_version want_commit want_date _ <<<"${version_line}"
        if [[ "${want_commit}" == *+ ]]; then want_dirty=true; want_commit="${want_commit%+}"; fi
        grep '^PROBE' "${log}" | sed 's/^/   /'
        check "${name}: BuildInfo matches VERSION (${version_line})" \
            grep -qxF "PROBE version=${want_version} commit=${want_commit} dirty=${want_dirty} date=${want_date} flavour=${flavour} packaged=true" "${log}"
        if [[ ${private} -eq 1 ]]; then
            check "${name}: version text says private" grep -qE '^PROBE string=.*, private\)$' "${log}"
        else
            check_not "${name}: version text of a distributable build names no flavour" grep -qE '^PROBE string=.*(private|dev)' "${log}"
        fi
        check "${name}: runs on a release template with the client feature" grep -qx 'PROBE feature_template=true release=true client=true' "${log}"
        rm -rf "${probe}"
    else
        bad "${name}: cannot copy the package for the BuildInfo probe"
    fi
}

for pkg in "${PACKAGES[@]}"; do
    test_package "${pkg}"
done

echo "packaging test: ${#PACKAGES[@]} package(s), ${CHECKS} checks, ${FAILS} failed (logs: ${WORK})"
if [[ ${FAILS} -eq 0 ]]; then
    echo "PACKAGING TEST: PASS"
    exit 0
fi
echo "PACKAGING TEST: FAIL"
exit 1

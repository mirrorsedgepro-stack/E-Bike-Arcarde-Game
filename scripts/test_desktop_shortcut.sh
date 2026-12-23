#!/usr/bin/env bash
# test_desktop_shortcut.sh — checks scripts/desktop-shortcut.sh (`final`, `list`)
# and scripts/install-desktop.sh against a throw-away HOME.
#
#   scripts/test_desktop_shortcut.sh                 stub packages only (a second or two; what CI runs)
#   scripts/test_desktop_shortcut.sh --real          also the newest private package under build/dist:
#                                                    copied by `final`, started headless from the shortcut
#   scripts/test_desktop_shortcut.sh --package DIR   also this packaged build (given to `final --package=`)
#   scripts/test_desktop_shortcut.sh --tmp DIR       where the throw-away HOME goes (default $TMPDIR or /tmp;
#                                                    a real private package is 1.5 GB: pick a disk, not a tmpfs)
#   scripts/test_desktop_shortcut.sh --keep          leave the throw-away HOME for inspection
#
# Nothing is written outside the temporary folder: HOME and every XDG_*
# variable point into it, `gio` is replaced by a recorder (the real one would
# talk to the session's metadata daemon), and the script refuses to start when
# the desktop / data folders it resolves are not inside that folder. The real
# desktop, ~/Games/ebike-sim and menu entry are listed before and after and
# must be unchanged.
#
# Prints "DESKTOP SHORTCUT TEST: PASS" and exits 0, or the failed checks and 1.
set -uo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# No rumble, private saves and config (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
SHORTCUT_SH="${ROOT}/scripts/desktop-shortcut.sh"
INSTALL_SH="${ROOT}/scripts/install-desktop.sh"

REAL_PKG=""; USE_REAL=0; KEEP=0; TMP_BASE="${TMPDIR:-/tmp}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --real) USE_REAL=1 ;;
        --package) REAL_PKG="${2:?--package needs a folder}"; shift ;;
        --package=*) REAL_PKG="${1#*=}" ;;
        --tmp) TMP_BASE="${2:?--tmp needs a folder}"; shift ;;
        --tmp=*) TMP_BASE="${1#*=}" ;;
        --keep) KEEP=1 ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

# ---- the real home: only ever listed ------------------------------------------
REAL_HOME="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)"
[[ -n "${REAL_HOME}" ]] || REAL_HOME="${HOME}"
REAL_DESKTOP="$(HOME="${REAL_HOME}" xdg-user-dir DESKTOP 2>/dev/null || echo "${REAL_HOME}/Desktop")"
real_listing() {
    # Name, type, size and modification time of everything these scripts could touch.
    {
        find "${REAL_DESKTOP}" -maxdepth 1 -name 'E-Bike Sim*' -printf '%p %y %s %T@\n' 2>/dev/null
        find "${REAL_HOME}/Games/ebike-sim" -maxdepth 1 -printf '%p %y %T@\n' 2>/dev/null
        find "${REAL_HOME}/.local/share/applications" -maxdepth 1 -name 'ebike-sim*' -printf '%p %y %s %T@\n' 2>/dev/null
        find "${REAL_HOME}/.local/share/icons/hicolor" -name 'ebike-sim*' -printf '%p %y %s %T@\n' 2>/dev/null
    } | sort
}
REAL_BEFORE="$(real_listing)"

# ---- throw-away home ---------------------------------------------------------
mkdir -p "${TMP_BASE}" || exit 2
T="$(mktemp -d "${TMP_BASE%/}/ebike-shortcut-test.XXXXXX")" || exit 2
T="$(cd -- "${T}" && pwd -P)"
cleanup() {
    if [[ ${KEEP} -eq 1 ]]; then echo "kept: ${T}"; return 0; fi
    [[ -n "${T}" && -d "${T}" && "$(basename "${T}")" == ebike-shortcut-test.* ]] && rm -rf -- "${T}"
    return 0
}
trap 'cleanup; ebike_safe_cleanup' EXIT

# Spaces on purpose: Exec= / Path= quoting has to cope with them.
FAKE="${T}/home dir"
STUB_DIST="${T}/dist dir"
BIN="${T}/bin"
mkdir -p "${FAKE}/.config" "${FAKE}/.local/share" "${FAKE}/.cache" "${STUB_DIST}" "${BIN}"

unset EBIKE_DESKTOP_DIR EBIKE_BUILDS_DIR EBIKE_DIST_DIR XDG_DESKTOP_DIR DISPLAY WAYLAND_DISPLAY
export HOME="${FAKE}"
# A whole fake home in the usual layout (the shortcut scripts are tested against
# it), in place of the private folders of safe_env.sh; ${T} is absolute.
export XDG_DATA_HOME="${FAKE}/.local/share" XDG_CONFIG_HOME="${FAKE}/.config" XDG_CACHE_HOME="${FAKE}/.cache"
# shellcheck disable=SC2016  # $HOME is expanded by xdg-user-dir, not here
echo 'XDG_DESKTOP_DIR="$HOME/Desktop"' >"${FAKE}/.config/user-dirs.dirs"

# gio would reach the session's metadata daemon over D-Bus: record the call instead.
cat >"${BIN}/gio" <<GIO_EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${T}/gio.log"
GIO_EOF
chmod +x "${BIN}/gio"
export PATH="${BIN}:${PATH}"

RESOLVED_DESKTOP="$(xdg-user-dir DESKTOP 2>/dev/null || echo "${HOME}/Desktop")"
for p in "${HOME}" "${RESOLVED_DESKTOP}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}"; do
    if [[ "${p}" != "${T}/"* || "${p}" == "${REAL_HOME}" || "${p}" == "${REAL_DESKTOP}" ]]; then
        echo "test_desktop_shortcut: refusing to run, ${p} is not inside the temporary folder ${T}" >&2
        exit 2
    fi
done
if [[ "${REAL_HOME}" == "${T}"* || "${T}" == "${REAL_HOME}" ]]; then
    echo "test_desktop_shortcut: refusing to run, the temporary folder is the real home" >&2
    exit 2
fi

FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); }
bad() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
check() {   # check "what" command...
    local what="$1"; shift
    if "$@" >/dev/null 2>&1; then ok; else bad "${what}"; fi
}
check_not() {
    local what="$1"; shift
    if "$@" >/dev/null 2>&1; then bad "${what}"; else ok; fi
}
entry_get() { sed -n "s/^$2=//p" "$1" | head -n 1; }
# Exec= value -> the program path (the scripts write one quoted argument).
entry_exec() { local v; v="$(entry_get "$1" Exec)"; v="${v#\"}"; v="${v%\"}"; printf '%s' "${v}"; }
have_validate=0
command -v desktop-file-validate >/dev/null 2>&1 && have_validate=1
validate() {   # the entry must be valid; a missing validator is not a failure
    [[ ${have_validate} -eq 1 ]] || return 0
    local out
    out="$(desktop-file-validate "$1" 2>&1)" || { echo "      ${out}"; return 1; }
    [[ -z "${out}" ]] || { echo "      ${out}"; return 1; }
}
tree_listing() {   # path, type, mode, size (regular files) of everything in the fake home
    (cd "${FAKE}" && find . -mindepth 1 \( -type f -printf '%p f %m %s\n' \) -o \( -type d -printf '%p d %m\n' \) -o -printf '%p %y\n' | sort)
}
file_listing() { (cd "${FAKE}" && find . -type f -o -type l | sort); }

# ---- stub packages -------------------------------------------------------------
make_stub_package() {   # $1 = folder name, $2 = version text, $3 = private (0/1), $4 = pack time (touch -d)
    local dir="${STUB_DIST}/$1"
    mkdir -p "${dir}/licenses"
    cat >"${dir}/ebike-sim.sh" <<'STUB_EOF'
#!/usr/bin/env bash
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
echo "STUB LAUNCH $(head -n 1 "${HERE}/VERSION") cwd=$(pwd) args=$*"
STUB_EOF
    printf '#!/bin/sh\nexit 0\n' >"${dir}/ebike-sim.x86_64"
    chmod +x "${dir}/ebike-sim.sh" "${dir}/ebike-sim.x86_64"
    echo "stub pack $1" >"${dir}/ebike-sim.pck"
    echo "$2" >"${dir}/VERSION"
    printf 'PNG-placeholder %s\n' "$1" >"${dir}/ebike-sim.png"
    echo '<svg xmlns="http://www.w3.org/2000/svg"/>' >"${dir}/ebike-sim.svg"
    install -m 0755 "${INSTALL_SH}" "${dir}/install-desktop.sh"
    [[ "$3" -eq 1 ]] && echo "private" >"${dir}/PRIVATE_BUILD_DO_NOT_SHARE.txt"
    touch -d "$4" "${dir}/ebike-sim.pck"
}

populate_home() {   # test entries and copies as `desktop-shortcut.sh test` leaves them, plus unrelated files
    local n label
    mkdir -p "${FAKE}/Desktop" "${FAKE}/Games/ebike-sim/final" "${FAKE}/Games/other" "${FAKE}/Games/ebike-sim/keep-me" \
        "${XDG_DATA_HOME}/applications"
    for pair in "1:physics" "12:shell" "3:menu (and) air stunts"; do
        n="${pair%%:*}"; label="${pair#*:}"
        mkdir -p "${FAKE}/Games/ebike-sim/test-${n}/game"
        printf '#!/bin/sh\nexit 0\n' >"${FAKE}/Games/ebike-sim/test-${n}/play.sh"
        chmod +x "${FAKE}/Games/ebike-sim/test-${n}/play.sh"
        cat >"${FAKE}/Desktop/E-Bike Sim (Test ${n} - ${label}).desktop" <<TEST_ENTRY_EOF
[Desktop Entry]
Type=Application
Name=E-Bike Sim (Test ${n} - ${label})
Comment=Test build ${n}, commit 0000000: ${label}
Exec="${FAKE}/Games/ebike-sim/test-${n}/play.sh"
Path=${FAKE}/Games/ebike-sim/test-${n}
Icon=applications-games
Terminal=false
Categories=Game;
TEST_ENTRY_EOF
        chmod +x "${FAKE}/Desktop/E-Bike Sim (Test ${n} - ${label}).desktop"
    done
    echo "old final build" >"${FAKE}/Games/ebike-sim/final/OLD_MARKER"
    cat >"${FAKE}/Desktop/E-Bike Sim.desktop" <<OLD_ENTRY_EOF
[Desktop Entry]
Type=Application
Name=E-Bike Sim
Comment=E-Bike Simulator, commit 0000000
Exec="${FAKE}/Games/ebike-sim/final/play.sh"
Path=${FAKE}/Games/ebike-sim/final
Icon=applications-games
Terminal=false
Categories=Game;
OLD_ENTRY_EOF
    # Unrelated: must survive untouched.
    printf '[Desktop Entry]\nType=Application\nName=Other Game\nExec=/bin/true\n' >"${FAKE}/Desktop/Other Game.desktop"
    echo "notes" >"${FAKE}/Desktop/E-Bike Sim (Test notes).txt"
    echo "keep" >"${FAKE}/Games/other/keep.txt"
    echo "keep" >"${FAKE}/Games/ebike-sim/keep-me/file.txt"
    echo "keep" >"${FAKE}/Games/ebike-sim/testing-notes.txt"
    printf '[Desktop Entry]\nType=Application\nName=Other App\nExec=/bin/true\n' >"${XDG_DATA_HOME}/applications/other-app.desktop"
}
survivors_ok() {
    [[ -f "${FAKE}/Desktop/Other Game.desktop" && -f "${FAKE}/Desktop/E-Bike Sim (Test notes).txt" \
        && -f "${FAKE}/Games/other/keep.txt" && -f "${FAKE}/Games/ebike-sim/keep-me/file.txt" \
        && -f "${FAKE}/Games/ebike-sim/testing-notes.txt" && -f "${XDG_DATA_HOME}/applications/other-app.desktop" ]]
}
reset_home() {
    rm -rf -- "${FAKE:?}/Desktop" "${FAKE:?}/Games" "${XDG_DATA_HOME:?}/applications" "${XDG_DATA_HOME:?}/icons"
    : >"${T}/gio.log"
}

# Checks shared by the stub and the real package run. $1 = label, $2 = package `final` must have used.
check_final_result() {
    local label="$1" package="$2" final="${FAKE}/Games/ebike-sim/final" entry="${FAKE}/Desktop/E-Bike Sim.desktop"
    local count=0 f exe
    shopt -s nullglob
    for f in "${FAKE}/Desktop"/E-Bike\ Sim*.desktop; do count=$((count + 1)); done
    shopt -u nullglob
    [[ ${count} -eq 1 ]] && ok || bad "${label}: ${count} \"E-Bike Sim*.desktop\" files on the desktop, expected exactly 1"
    check "${label}: the entry is E-Bike Sim.desktop" test -f "${entry}"
    [[ -f "${entry}" ]] || return 0
    check "${label}: Name=E-Bike Sim" test "$(entry_get "${entry}" Name)" = "E-Bike Sim"
    exe="$(entry_exec "${entry}")"
    check "${label}: Exec points at the final copy's launcher (${exe})" test "${exe}" = "${final}/ebike-sim.sh"
    check "${label}: Exec exists and is executable" test -x "${exe}"
    check "${label}: Path= is the final copy" test "$(entry_get "${entry}" Path)" = "${final}"
    check "${label}: Path= exists" test -d "$(entry_get "${entry}" Path)"
    check "${label}: Icon= is an existing file inside the final copy" test -f "$(entry_get "${entry}" Icon)"
    check "${label}: Icon= is inside the final copy" test "$(entry_get "${entry}" Icon)" = "${final}/ebike-sim.png"
    check "${label}: the entry is executable (Plasma starts it without asking)" test -x "${entry}"
    check "${label}: the entry is a regular file owned by the user" test -O "${entry}" -a ! -L "${entry}"
    check "${label}: gio metadata::trusted was requested for the entry" grep -qF "set ${entry} metadata::trusted true" "${T}/gio.log"
    if validate "${entry}"; then ok; else bad "${label}: desktop-file-validate rejects the entry"; fi
    check "${label}: Terminal=false" test "$(entry_get "${entry}" Terminal)" = "false"
    check "${label}: the final copy is the expected package ($(basename "${package}"))" cmp -s "${package}/VERSION" "${final}/VERSION"
    check "${label}: the pack was copied whole" cmp -s "${package}/ebike-sim.pck" "${final}/ebike-sim.pck"
    check_not "${label}: the old final build is gone" test -e "${final}/OLD_MARKER"
    check_not "${label}: no half-copied folder is left" test -e "${FAKE}/Games/ebike-sim/.final.incoming"
    check_not "${label}: test copies are gone" compgen -G "${FAKE}/Games/ebike-sim/test-*"
    check "${label}: unrelated files survived" survivors_ok
    check "${label}: \`list\` prints exactly the final entry" test "$("${SHORTCUT_SH}" list)" = "${entry}"
    # No "E-Bike Sim" entry anywhere may start something else.
    while IFS= read -r -d '' f; do
        grep -q '^Name=E-Bike Sim' "${f}" || continue
        [[ "$(entry_exec "${f}")" == "${final}/ebike-sim.sh" ]] && ok || bad "${label}: ${f} starts $(entry_exec "${f}"), not the final copy"
    done < <(find "${FAKE}/Desktop" "${XDG_DATA_HOME}/applications" -name '*.desktop' -print0 2>/dev/null)
}

# ---- 1. `final` picks the newest private stub package ---------------------------
make_stub_package "ebike-sim-0.0.1-aaaaaaa-linux-x86_64-private" "0.0.1 aaaaaaa 2026-01-01T00:00:00Z private" 1 "2026-01-01 00:00:00"
make_stub_package "ebike-sim-0.0.2-bbbbbbb-linux-x86_64-private" "0.0.2 bbbbbbb 2026-01-02T00:00:00Z private" 1 "2026-01-02 00:00:00"
make_stub_package "ebike-sim-0.0.3-ccccccc-linux-x86_64" "0.0.3 ccccccc 2026-01-03T00:00:00Z release" 0 "2026-01-03 00:00:00"
# Newer than everything, but half-written / not a package: must be ignored.
make_stub_package "ebike-sim-0.0.4-ddddddd-linux-x86_64-private.tmp" "0.0.4 ddddddd 2026-01-04T00:00:00Z private" 1 "2026-01-04 00:00:00"
mkdir -p "${STUB_DIST}/ebike-sim-0.0.5-eeeeeee-linux-x86_64-private"
echo "x" >"${STUB_DIST}/ebike-sim-0.0.2-bbbbbbb-linux-x86_64-private.tar.zst"
EXPECTED="${STUB_DIST}/ebike-sim-0.0.2-bbbbbbb-linux-x86_64-private"
export EBIKE_DIST_DIR="${STUB_DIST}"

check "\`list\` prints nothing on an empty desktop" test -z "$("${SHORTCUT_SH}" list)"
populate_home
check "\`list\` prints the three test entries and the old final one" test "$("${SHORTCUT_SH}" list | wc -l)" -eq 4
# A menu entry from an earlier install-desktop.sh run of an older package.
"${STUB_DIST}/ebike-sim-0.0.1-aaaaaaa-linux-x86_64-private/install-desktop.sh" >/dev/null 2>&1
check "setup: the stale menu entry exists" test -f "${XDG_DATA_HOME}/applications/ebike-sim.desktop"
: >"${T}/gio.log"

OUT1="$("${SHORTCUT_SH}" final 2>&1)"; RC=$?
[[ ${RC} -eq 0 ]] && ok || { bad "final exits ${RC}"; echo "${OUT1}"; }
check "final says which package it used" grep -qF "using the packaged build ${EXPECTED}" <<<"${OUT1}"
check_final_result "final" "${EXPECTED}"
for n in 1 12 3; do
    check "final reports removing test copy ${n}" grep -qF "removed: ${FAKE}/Games/ebike-sim/test-${n}" <<<"${OUT1}"
done
MENU="${XDG_DATA_HOME}/applications/ebike-sim.desktop"
check "final re-points the stale menu entry" test "$(entry_exec "${MENU}")" = "${FAKE}/Games/ebike-sim/final/ebike-sim.sh"
LAUNCH="$(cd "$(entry_get "${FAKE}/Desktop/E-Bike Sim.desktop" Path)" && "$(entry_exec "${FAKE}/Desktop/E-Bike Sim.desktop")" --flag 2>&1)"
check "the shortcut starts the copied build (${LAUNCH})" test "${LAUNCH}" = "STUB LAUNCH 0.0.2 bbbbbbb 2026-01-02T00:00:00Z private cwd=${FAKE}/Games/ebike-sim/final args=--flag"

# ---- 2. idempotent ---------------------------------------------------------------
SNAP1="$(tree_listing)"; SUM1="$(sha256sum "${FAKE}/Desktop/E-Bike Sim.desktop" "${MENU}" 2>/dev/null)"
OUT2="$("${SHORTCUT_SH}" final 2>&1)"; RC=$?
[[ ${RC} -eq 0 ]] && ok || { bad "second final exits ${RC}"; echo "${OUT2}"; }
SNAP2="$(tree_listing)"; SUM2="$(sha256sum "${FAKE}/Desktop/E-Bike Sim.desktop" "${MENU}" 2>/dev/null)"
if [[ "${SNAP1}" == "${SNAP2}" ]]; then ok; else bad "running final twice changes the tree"; diff <(echo "${SNAP1}") <(echo "${SNAP2}") | head -n 20; fi
check "running final twice leaves the same entries" test "${SUM1}" = "${SUM2}"
check_final_result "final (second run)" "${EXPECTED}"

# ---- 3. no private package: newest of any flavour, with a note -------------------
reset_home; populate_home
mv "${STUB_DIST}/ebike-sim-0.0.1-aaaaaaa-linux-x86_64-private" "${STUB_DIST}/ebike-sim-0.0.2-bbbbbbb-linux-x86_64-private" "${T}/"
make_stub_package "ebike-sim-0.0.0-9999999-linux-x86_64" "0.0.0 9999999 2025-12-01T00:00:00Z release" 0 "2025-12-01 00:00:00"
OUT3="$("${SHORTCUT_SH}" final 2>&1)"; RC=$?
[[ ${RC} -eq 0 ]] && ok || { bad "final without a private package exits ${RC}"; echo "${OUT3}"; }
check "without a private package the newest distributable one is used" cmp -s "${STUB_DIST}/ebike-sim-0.0.3-ccccccc-linux-x86_64/VERSION" "${FAKE}/Games/ebike-sim/final/VERSION"
check "and a note says it has no local models" grep -q "distributable build without your local models" <<<"${OUT3}"
mv "${T}/ebike-sim-0.0.1-aaaaaaa-linux-x86_64-private" "${T}/ebike-sim-0.0.2-bbbbbbb-linux-x86_64-private" "${STUB_DIST}/"

# ---- 4. --package=, and a bad one changes nothing ---------------------------------
reset_home; populate_home
SNAP_A="$(tree_listing)"
check_not "final --package=<not a package> fails" "${SHORTCUT_SH}" final "--package=${STUB_DIST}/ebike-sim-0.0.5-eeeeeee-linux-x86_64-private"
check_not "final --package=<missing folder> fails" "${SHORTCUT_SH}" final "--package=${T}/nowhere"
check "a refused package leaves the home untouched" test "${SNAP_A}" = "$(tree_listing)"
OUT4="$("${SHORTCUT_SH}" final "--package=${STUB_DIST}/ebike-sim-0.0.1-aaaaaaa-linux-x86_64-private" 2>&1)"; RC=$?
[[ ${RC} -eq 0 ]] && ok || { bad "final --package= exits ${RC}"; echo "${OUT4}"; }
check_final_result "final --package=" "${STUB_DIST}/ebike-sim-0.0.1-aaaaaaa-linux-x86_64-private"

# ---- 5. install-desktop.sh: install, --desktop, twice, --uninstall ----------------
check_install() {   # $1 = label, $2 = package folder, $3 = how to call the installer (array name)
    local label="$1" pkg="$2"; shift 2
    local -a run=("$@")
    local apps="${XDG_DATA_HOME}/applications" icons="${XDG_DATA_HOME}/icons/hicolor" menu shortcut before after extra out rc
    menu="${apps}/ebike-sim.desktop"; shortcut="${FAKE}/Desktop/E-Bike Sim.desktop"
    reset_home
    mkdir -p "${FAKE}/Desktop" "${apps}" "${icons}/256x256/apps" "${icons}/scalable/apps"
    printf '[Desktop Entry]\nType=Application\nName=Other Game\nExec=/bin/true\n' >"${FAKE}/Desktop/Other Game.desktop"
    printf '[Desktop Entry]\nType=Application\nName=Other App\nExec=/bin/true\n' >"${apps}/other-app.desktop"
    echo "png" >"${icons}/256x256/apps/other-app.png"
    echo "svg" >"${icons}/scalable/apps/other-app.svg"
    before="$(file_listing)"; local sums_before; sums_before="$(cd "${FAKE}" && find . -type f -exec sha256sum {} + | sort)"

    out="$("${run[@]}" 2>&1)"; rc=$?
    [[ ${rc} -eq 0 ]] && ok || { bad "${label}: install exits ${rc}"; echo "${out}"; }
    check "${label}: menu entry written" test -f "${menu}"
    [[ -f "${menu}" ]] || return 0
    if validate "${menu}"; then ok; else bad "${label}: desktop-file-validate rejects the menu entry"; fi
    check "${label}: menu Exec is the package launcher" test "$(entry_exec "${menu}")" = "${pkg}/ebike-sim.sh"
    check "${label}: menu Exec is executable" test -x "$(entry_exec "${menu}")"
    check "${label}: menu Path= is the package" test "$(entry_get "${menu}" Path)" = "${pkg}"
    check "${label}: menu Icon= is the themed name" test "$(entry_get "${menu}" Icon)" = "ebike-sim"
    check "${label}: PNG icon installed" cmp -s "${pkg}/ebike-sim.png" "${icons}/256x256/apps/ebike-sim.png"
    check "${label}: SVG icon installed" cmp -s "${pkg}/ebike-sim.svg" "${icons}/scalable/apps/ebike-sim.svg"
    check "${label}: StartupWMClass matches the window's app id" test "$(entry_get "${menu}" StartupWMClass)" = "E-Bike Sim"
    check_not "${label}: no desktop shortcut without --desktop" test -e "${shortcut}"

    out="$("${run[@]}" --desktop 2>&1)"; rc=$?
    [[ ${rc} -eq 0 ]] && ok || { bad "${label}: install --desktop exits ${rc}"; echo "${out}"; }
    check "${label}: desktop shortcut written" test -f "${shortcut}"
    if [[ -f "${shortcut}" ]]; then
        if validate "${shortcut}"; then ok; else bad "${label}: desktop-file-validate rejects the shortcut"; fi
        check "${label}: shortcut is executable" test -x "${shortcut}"
        check "${label}: shortcut Exec is the package launcher" test "$(entry_exec "${shortcut}")" = "${pkg}/ebike-sim.sh"
        check "${label}: shortcut Icon= is an existing file" test -f "$(entry_get "${shortcut}" Icon)"
        check "${label}: gio metadata::trusted was requested" grep -qF "set ${shortcut} metadata::trusted true" "${T}/gio.log"
    fi
    local snap sums
    snap="$(tree_listing)"; sums="$(sha256sum "${menu}" "${shortcut}" 2>/dev/null)"
    "${run[@]}" --desktop >/dev/null 2>&1
    check "${label}: installing twice changes nothing" test "${snap}" = "$(tree_listing)" -a "${sums}" = "$(sha256sum "${menu}" "${shortcut}" 2>/dev/null)"

    out="$("${run[@]}" --uninstall 2>&1)"; rc=$?
    [[ ${rc} -eq 0 ]] && ok || { bad "${label}: --uninstall exits ${rc}"; echo "${out}"; }
    after="$(file_listing)"
    # Index files that update-desktop-database / gtk-update-icon-cache keep (mimeinfo.cache,
    # intent.cache, icon-theme.cache) are not ours to remove.
    extra="$(comm -13 <(echo "${before}") <(echo "${after}") | grep -vE '/(mimeinfo\.cache|intent\.cache|icon-theme\.cache)$' || true)"
    [[ -z "${extra}" ]] && ok || bad "${label}: --uninstall left files behind: ${extra}"
    extra="$(comm -23 <(echo "${before}") <(echo "${after}"))"
    [[ -z "${extra}" ]] && ok || bad "${label}: --uninstall removed files it did not create: ${extra}"
    check "${label}: unrelated files are unchanged" test "${sums_before}" = "$(cd "${FAKE}" && find . -type f ! -name mimeinfo.cache ! -name intent.cache ! -name icon-theme.cache -exec sha256sum {} + | sort)"
    "${run[@]}" --uninstall >/dev/null 2>&1; rc=$?
    [[ ${rc} -eq 0 ]] && ok || bad "${label}: a second --uninstall exits ${rc}"

    # A desktop file of the same name that this script did not write is left alone.
    printf '[Desktop Entry]\nType=Application\nName=E-Bike Sim\nExec=/bin/true\n' >"${shortcut}"
    "${run[@]}" >/dev/null 2>&1; "${run[@]}" --uninstall >/dev/null 2>&1
    check "${label}: --uninstall keeps a shortcut it did not write" grep -q '^Exec=/bin/true$' "${shortcut}"
    rm -f -- "${shortcut}"
}
STUB_PKG="${STUB_DIST}/ebike-sim-0.0.2-bbbbbbb-linux-x86_64-private"
check_install "install-desktop (shipped copy)" "${STUB_PKG}" "${STUB_PKG}/install-desktop.sh"
check_install "install-desktop --dir=" "${STUB_PKG}" "${INSTALL_SH}" "--dir=${STUB_PKG}"
reset_home
check_not "install-desktop refuses a folder that is not a package" "${INSTALL_SH}" "--dir=${STUB_DIST}/ebike-sim-0.0.5-eeeeeee-linux-x86_64-private"
check_not "and writes no menu entry then" test -e "${XDG_DATA_HOME}/applications/ebike-sim.desktop"
check_not "install-desktop rejects unknown arguments" "${INSTALL_SH}" --bogus

# ---- 6. a real package --------------------------------------------------------------
if [[ ${USE_REAL} -eq 1 || -n "${REAL_PKG}" ]]; then
    reset_home; populate_home
    if [[ -n "${REAL_PKG}" ]]; then
        REAL_PKG="$(cd -- "${REAL_PKG}" && pwd)" || exit 2
        OUT6="$("${SHORTCUT_SH}" final "--package=${REAL_PKG}" 2>&1)"; RC=$?
    else
        unset EBIKE_DIST_DIR
        # Independent of the script's own loop: newest pack among the private folders.
        REAL_PKG="$(find "${ROOT}/build/dist" -maxdepth 2 -path '*-private/ebike-sim.pck' -printf '%T@ %h\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2-)"
        if [[ -z "${REAL_PKG}" ]]; then
            echo "FAIL  --real: no private package under ${ROOT}/build/dist (scripts/package.sh --with-user-assets)"; FAILS=$((FAILS + 1))
        fi
        OUT6="$("${SHORTCUT_SH}" final 2>&1)"; RC=$?
    fi
    echo "real package: ${REAL_PKG}"
    [[ ${RC} -eq 0 ]] && ok || { bad "real: final exits ${RC}"; echo "${OUT6}"; }
    if [[ -n "${REAL_PKG}" && ${RC} -eq 0 ]]; then
        check_final_result "real" "${REAL_PKG}"
        if [[ "${REAL_PKG}" == *-private ]]; then
            check "real: the build is marked private" test -f "${FAKE}/Games/ebike-sim/final/PRIVATE_BUILD_DO_NOT_SHARE.txt"
        fi
        cmp -s "${INSTALL_SH}" "${FAKE}/Games/ebike-sim/final/install-desktop.sh" \
            || echo "note: the package's install-desktop.sh differs from scripts/install-desktop.sh (package made before the script changed)"
        ENTRY="${FAKE}/Desktop/E-Bike Sim.desktop"
        LOG="${T}/real_launch.log"
        (cd "$(entry_get "${ENTRY}" Path)" && timeout 180 "$(entry_exec "${ENTRY}")" --headless --audio-driver Dummy --quit-after 120 -- \
            --menu --no-first-run "--save-dir=${T}/saves") >"${LOG}" 2>&1
        RC=$?
        [[ ${RC} -eq 0 ]] && ok || { bad "real: the copied build exits ${RC} when started headless from the shortcut"; tail -n 20 "${LOG}"; }
        check_not "real: no engine error lines in the headless start" grep -Eq '^(SCRIPT )?ERROR' "${LOG}"
        check "real: the engine started" grep -q '^Godot Engine' "${LOG}"
        # check_install starts from an empty home: keep the copied build outside it.
        mv "${FAKE}/Games/ebike-sim/final" "${T}/real package"
        check_install "real: install-desktop (shipped copy)" "${T}/real package" "${T}/real package/install-desktop.sh"
    fi
fi

# ---- 7. the real home is as it was ------------------------------------------------
REAL_AFTER="$(real_listing)"
if [[ "${REAL_BEFORE}" == "${REAL_AFTER}" ]]; then ok; else
    bad "the real desktop / ~/Games/ebike-sim / menu entry changed while the test ran"
    diff <(echo "${REAL_BEFORE}") <(echo "${REAL_AFTER}") | head -n 20
fi

echo "desktop shortcut test: ${CHECKS} checks, ${FAILS} failed"
if [[ ${FAILS} -eq 0 ]]; then
    echo "DESKTOP SHORTCUT TEST: PASS"
    exit 0
fi
echo "DESKTOP SHORTCUT TEST: FAIL"
exit 1

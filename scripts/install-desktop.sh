#!/usr/bin/env bash
# install-desktop.sh — application-menu entry (and optionally a desktop
# shortcut) for a packaged build. Lives next to ebike-sim.sh inside the
# package made by scripts/package.sh; run it from there. No sudo: everything
# goes under your home directory.
#
#   ./install-desktop.sh               menu entry + icon
#   ./install-desktop.sh --desktop     also a shortcut on the desktop
#   ./install-desktop.sh --uninstall   remove both again
#   ./install-desktop.sh --dir=/path/to/package    use another package folder
#
# Installs:
#   ~/.local/share/applications/ebike-sim.desktop
#   ~/.local/share/icons/hicolor/256x256/apps/ebike-sim.png  (+ scalable/apps/ebike-sim.svg)
# The entry points at this folder: move the folder and run this again.
#
# Environment: EBIKE_DESKTOP_DIR (desktop folder, default from xdg-user-dir).
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
APP="ebike-sim"
NAME="E-Bike Sim"
PKG="${HERE}"
ON_DESKTOP=0; UNINSTALL=0
for arg in "$@"; do
    case "${arg}" in
        --desktop) ON_DESKTOP=1 ;;
        --uninstall) UNINSTALL=1 ;;
        --dir=*) PKG="$(cd -- "${arg#*=}" && pwd)" ;;
        -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: ${arg}" >&2; exit 2 ;;
    esac
done

DATA="${XDG_DATA_HOME:-${HOME}/.local/share}"
APPS="${DATA}/applications"
ICONS="${DATA}/icons/hicolor"
DESKTOP="${EBIKE_DESKTOP_DIR:-$(xdg-user-dir DESKTOP 2>/dev/null || echo "${HOME}/Desktop")}"
ENTRY="${APPS}/${APP}.desktop"
SHORTCUT="${DESKTOP}/${NAME}.desktop"

refresh() {
    command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q "${APPS}" 2>/dev/null || true
    command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "${ICONS}" 2>/dev/null || true
}

if [[ ${UNINSTALL} -eq 1 ]]; then
    rm -f -- "${ENTRY}" "${ICONS}/256x256/apps/${APP}.png" "${ICONS}/scalable/apps/${APP}.svg"
    # Only remove a desktop shortcut that this script wrote.
    if [[ -f "${SHORTCUT}" ]] && grep -q "^X-EBike-Package=" "${SHORTCUT}"; then rm -f -- "${SHORTCUT}"; fi
    refresh
    echo "removed the menu entry and icon"
    exit 0
fi

[[ -x "${PKG}/${APP}.sh" && -x "${PKG}/${APP}.x86_64" ]] \
    || { echo "install-desktop: ${PKG} is not a packaged build (no ${APP}.sh / ${APP}.x86_64)" >&2; exit 1; }
VERSION_TEXT="$(head -n 1 "${PKG}/VERSION" 2>/dev/null || echo "")"

mkdir -p "${APPS}" "${ICONS}/256x256/apps" "${ICONS}/scalable/apps"
ICON_VALUE="applications-games"
if [[ -f "${PKG}/${APP}.png" ]]; then
    install -m 0644 "${PKG}/${APP}.png" "${ICONS}/256x256/apps/${APP}.png"
    ICON_VALUE="${APP}"
fi
[[ -f "${PKG}/${APP}.svg" ]] && install -m 0644 "${PKG}/${APP}.svg" "${ICONS}/scalable/apps/${APP}.svg"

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

write_entry() {   # $1 = file, $2 = icon value
    cat >"$1" <<ENTRY_EOF
[Desktop Entry]
Type=Application
Name=${NAME}
Comment=Electric bike stunt and street riding simulator${VERSION_TEXT:+ (${VERSION_TEXT})}
Exec=$(exec_quote "${PKG}/${APP}.sh")
Path=${PKG}
Icon=$2
Terminal=false
Categories=Game;Simulation;
StartupWMClass=${NAME}
X-EBike-Package=${PKG}
ENTRY_EOF
}

write_entry "${ENTRY}" "${ICON_VALUE}"
chmod 0644 "${ENTRY}"
echo "menu entry: ${ENTRY}"
if [[ ${ON_DESKTOP} -eq 1 ]]; then
    mkdir -p "${DESKTOP}"
    # An absolute icon path works on desktops that do not rescan the icon theme at once.
    if [[ -f "${PKG}/${APP}.png" ]]; then write_entry "${SHORTCUT}" "${PKG}/${APP}.png"; else write_entry "${SHORTCUT}" "${ICON_VALUE}"; fi
    chmod 0755 "${SHORTCUT}"
    gio set "${SHORTCUT}" metadata::trusted true 2>/dev/null || true
    echo "shortcut:   ${SHORTCUT}"
fi
refresh

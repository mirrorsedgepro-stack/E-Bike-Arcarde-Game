#!/usr/bin/env bash
# install-server.sh — install the e-bike LAN dedicated server on this machine
# (Arch Linux ARM, Debian / Ubuntu / Raspberry Pi OS 64-bit; x86_64 works too).
#
#   sudo deploy/install-server.sh [options]
#   deploy/install-server.sh --dry-run [options]     # print every step, change nothing
#
# Options:
#   --dry-run            show what would be done (no root needed)
#   --godot=PATH         engine binary to run (default: `godot` from PATH; a
#                        headless-capable Godot 4.8 for this CPU architecture)
#   --pck=PATH           exported server pack (ebike-server.pck); if absent the
#                        project directory game/ is installed and run with --path
#   --prefix=DIR         install directory            (default /opt/ebike-server)
#   --firewall=nft|ufw|none   install firewall rules scoped to the detected LAN
#                        interface + subnet via firewall-apply.sh (default none: only
#                        prints the command; a firewall change is your decision)
#   --no-start           install and enable, but do not start the service
#   --uninstall          stop + disable the service and remove the installed
#                        files (keeps /var/lib/ebike-server and /etc/ebike-server)
#
# Idempotent: running it again updates the files in place and restarts the
# service; an existing /etc/ebike-server/server.cfg is never overwritten.
#
# What it does:
#   1. system user `ebike` (no login, no home)
#   2. PREFIX/{ebike-server-run.sh, game/ or ebike-server.pck, godot -> binary}
#   3. /etc/ebike-server/{server.cfg, environment}
#   4. /etc/systemd/system/ebike-server.service, daemon-reload, enable (+ start)
#   5. optional firewall rules
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${HERE}/.." && pwd)"
DRY=0
GODOT_BIN=""
PCK=""
PREFIX="/opt/ebike-server"
FIREWALL="none"
START=1
UNINSTALL=0
ETC="/etc/ebike-server"
UNIT="/etc/systemd/system/ebike-server.service"
SVC_USER="ebike"

for arg in "$@"; do
    case "${arg}" in
        --dry-run) DRY=1 ;;
        --godot=*) GODOT_BIN="${arg#*=}" ;;
        --pck=*) PCK="${arg#*=}" ;;
        --prefix=*) PREFIX="${arg#*=}" ;;
        --firewall=*) FIREWALL="${arg#*=}" ;;
        --no-start) START=0 ;;
        --uninstall) UNINSTALL=1 ;;
        -h|--help) sed -n '2,31p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: ${arg}" >&2; exit 2 ;;
    esac
done
case "${FIREWALL}" in nft|ufw|none) ;; *) echo "--firewall must be nft, ufw or none" >&2; exit 2 ;; esac

say() { echo "==> $*"; }
run() {   # run a command, or print it in dry-run mode
    if [[ ${DRY} -eq 1 ]]; then
        printf '    [dry-run]'; printf ' %q' "$@"; printf '\n'
    else
        "$@"
    fi
}
write_file() {   # write_file <path> <mode>   (content on stdin)
    local path="$1" mode="$2" tmp
    if [[ ${DRY} -eq 1 ]]; then
        echo "    [dry-run] write ${path} (mode ${mode}):"; sed 's/^/        | /'
    else
        tmp="$(mktemp "${path}.XXXXXX")"
        cat > "${tmp}"
        chmod "${mode}" "${tmp}"
        mv -f "${tmp}" "${path}"
    fi
}

if [[ ${DRY} -eq 0 && ${EUID} -ne 0 ]]; then
    echo "This script changes system files: run it with sudo, or use --dry-run to preview." >&2
    exit 1
fi

if [[ ${UNINSTALL} -eq 1 ]]; then
    say "stopping and removing the service"
    if systemctl list-unit-files ebike-server.service >/dev/null 2>&1; then
        run systemctl disable --now ebike-server.service || true
    fi
    run rm -f "${UNIT}"
    run systemctl daemon-reload
    case "${PREFIX}" in
        /opt/*|/usr/local/*|/srv/*) run rm -rf -- "${PREFIX}" ;;
        *) echo "    not removing unusual prefix ${PREFIX}; delete it yourself" ;;
    esac
    echo "kept: ${ETC}, /var/lib/ebike-server, user ${SVC_USER}, firewall rules"
    echo "      (nft delete table inet ebike   /   deploy/ufw-ebike.sh --remove)"
    exit 0
fi

# ---------------------------------------------------------------- checks ---
ARCH="$(uname -m)"
say "machine: ${ARCH}, $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown OS}")"

if [[ -z "${GODOT_BIN}" ]]; then
    GODOT_BIN="$(command -v godot || command -v godot4 || true)"
fi
if [[ -z "${GODOT_BIN}" || ! -x "${GODOT_BIN}" ]]; then
    cat >&2 <<MSG
No Godot binary found. Install Godot 4.8 for ${ARCH} and pass --godot=PATH:
    Arch Linux ARM:   sudo pacman -S godot
    Debian / Ubuntu:  download the official "Linux arm64" 4.8 build from
                      godotengine.org (distribution packages are usually older)
    or use the exported server binary from deploy/README.md §3.
MSG
    [[ ${DRY} -eq 1 ]] || exit 3
    GODOT_BIN="/usr/bin/godot"
else
    GODOT_BIN="$(readlink -f "${GODOT_BIN}")"
    ver="$("${GODOT_BIN}" --version 2>/dev/null | head -1 || true)"
    say "engine: ${GODOT_BIN} (${ver:-version unknown})"
    case "${ver}" in
        4.8*) ;;
        *) echo "    warning: the project targets Godot 4.8; this is '${ver}'" ;;
    esac
fi
if [[ -n "${PCK}" && ! -f "${PCK}" ]]; then
    echo "pack not found: ${PCK}" >&2; exit 3
fi
if [[ -z "${PCK}" && ! -f "${ROOT}/game/project.godot" ]]; then
    echo "neither --pck given nor ${ROOT}/game/project.godot present" >&2; exit 3
fi

# ------------------------------------------------------------------ user ---
say "system user ${SVC_USER}"
if id -u "${SVC_USER}" >/dev/null 2>&1; then
    echo "    exists"
else
    run useradd --system --no-create-home --home-dir /var/lib/ebike-server --shell /usr/sbin/nologin "${SVC_USER}"
fi

# ----------------------------------------------------------------- files ---
say "files in ${PREFIX}"
run install -d -m 0755 "${PREFIX}"
run install -m 0755 "${HERE}/ebike-server-run.sh" "${PREFIX}/ebike-server-run.sh"
[[ -f "${HERE}/README.md" ]] && run install -m 0644 "${HERE}/README.md" "${PREFIX}/README.md"
# The unit runs with ProtectHome=true: an engine binary that lives under a
# home directory (deploy.sh puts it in ~/ebike-server) must be copied.
case "${GODOT_BIN}" in
    /usr/*|/opt/*) run ln -sfn "${GODOT_BIN}" "${PREFIX}/godot" ;;
    *) run rm -f "${PREFIX}/godot"; run install -m 0755 "${GODOT_BIN}" "${PREFIX}/godot" ;;
esac
if [[ -n "${PCK}" ]]; then
    run install -m 0644 "${PCK}" "${PREFIX}/ebike-server.pck"
    # GDExtension libraries are loaded from bin/ next to the pack.
    if compgen -G "$(dirname "${PCK}")/bin/*.so" >/dev/null; then
        run install -d -m 0755 "${PREFIX}/bin"
        run cp -f "$(dirname "${PCK}")"/bin/*.so "${PREFIX}/bin/"
    fi
else
    # Project-directory mode: copy game/ without the editor cache, tests and
    # client-only directories; the engine re-imports what it needs on first start.
    run install -d -m 0755 "${PREFIX}/game"
    if command -v rsync >/dev/null 2>&1; then
        run rsync -a --delete --exclude '.godot/' --exclude 'tests/' --exclude 'demo/' --exclude 'testbed/' \
            --exclude '*.blend' --exclude '*.blend1' "${ROOT}/game/" "${PREFIX}/game/"
    else
        run cp -a "${ROOT}/game/." "${PREFIX}/game/"
        run rm -rf "${PREFIX}/game/.godot" "${PREFIX}/game/tests"
    fi
    # The import cache (.godot/) must be writable once, at install time.
    say "building the import cache (one-off, as root, then read-only for the service)"
    run env HOME=/tmp "${GODOT_BIN}" --headless --path "${PREFIX}/game" --import
fi

say "configuration in ${ETC}"
run install -d -m 0755 "${ETC}"
if [[ -f "${ETC}/server.cfg" ]]; then
    echo "    ${ETC}/server.cfg exists: kept"
else
    run install -m 0644 "${HERE}/server.cfg.example" "${ETC}/server.cfg"
fi
{
    echo "# Written by install-server.sh. Read by ebike-server.service (EnvironmentFile)."
    echo "EBIKE_GODOT=${PREFIX}/godot"
    if [[ -n "${PCK}" ]]; then
        echo "EBIKE_PCK=${PREFIX}/ebike-server.pck"
    else
        echo "EBIKE_GAME_DIR=${PREFIX}/game"
    fi
} | write_file "${ETC}/environment" 0644

# --------------------------------------------------------------- systemd ---
say "systemd unit ${UNIT}"
if [[ "${PREFIX}" == "/opt/ebike-server" ]]; then
    run install -m 0644 "${HERE}/ebike-server.service" "${UNIT}"
else
    sed "s|/opt/ebike-server|${PREFIX}|g" "${HERE}/ebike-server.service" | write_file "${UNIT}" 0644
fi
run systemctl daemon-reload
run systemctl enable ebike-server.service
if [[ ${START} -eq 1 ]]; then
    run systemctl restart ebike-server.service
    if [[ ${DRY} -eq 0 ]]; then
        sleep 2
        systemctl --no-pager --lines=5 status ebike-server.service || true
    fi
fi

# -------------------------------------------------------------- firewall ---
say "firewall (${FIREWALL})"
case "${FIREWALL}" in
    nft)
        if [[ ${DRY} -eq 1 ]]; then
            echo "    [dry-run] ${HERE}/firewall-apply.sh --backend=nft --persist   (rules it would load:)"
            "${HERE}/firewall-apply.sh" --backend=nft --dry-run 2>&1 | sed 's/^/        | /' || true
        else
            "${HERE}/firewall-apply.sh" --backend=nft --persist
        fi
        ;;
    ufw)
        if [[ ${DRY} -eq 1 ]]; then
            echo "    [dry-run] ${HERE}/firewall-apply.sh --backend=ufw"
            "${HERE}/firewall-apply.sh" --backend=ufw --dry-run 2>&1 | sed 's/^/        | /' || true
        else
            "${HERE}/firewall-apply.sh" --backend=ufw
        fi
        ;;
    none)
        echo "    not touched. Recommended (LAN-only is enforced by the firewall, not by the game):"
        echo "        sudo ${HERE}/firewall-apply.sh --persist      # or: --backend=ufw   (--dry-run to preview)"
        ;;
esac

say "done. Logs: journalctl -u ebike-server -f    Config: ${ETC}/server.cfg"

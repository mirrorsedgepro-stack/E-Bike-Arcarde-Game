#!/usr/bin/env bash
# server-ctl.sh — run the e-bike server WITHOUT root from its install
# directory (default: the directory this script's parent lives in, normally
# ~/ebike-server). Meant for the first LAN smoke test and for hosts where a
# system service is not wanted. Runs on the server; deploy.sh calls it.
#
#   ~/ebike-server/deploy/server-ctl.sh start            # nohup, pid file, log file
#   ~/ebike-server/deploy/server-ctl.sh start --user-unit   # systemd --user service instead
#   ~/ebike-server/deploy/server-ctl.sh status | stop | restart | logs [-f] | info
#
# Layout it expects (deploy.sh creates it):
#   <dir>/godot                 engine binary
#   <dir>/ebike-server.pck      exported server pack    (or <dir>/game/ project directory)
#   <dir>/server.cfg            settings (created from server.cfg.example on first start)
#   <dir>/state/                leaderboards, shutdown.request, server.pid, server.log
#
# Stop is graceful: clients get a shutdown notice (via state/shutdown.request).
# Extra arguments after `start` are passed to the server (e.g. --name="Shed").
# This script never uses sudo. The firewall is a separate, root step:
#   sudo <dir>/deploy/firewall-apply.sh --persist
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DIR="${EBIKE_DIR:-$(cd -- "${HERE}/.." && pwd)}"
STATE="${DIR}/state"
PIDFILE="${STATE}/server.pid"
LOG="${STATE}/server.log"
UNIT="ebike-server.service"
UNIT_PATH="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user/${UNIT}"

cmd="${1:-status}"; shift || true

export_env() {
    export EBIKE_GODOT="${DIR}/godot"
    export EBIKE_STATE_DIR="${STATE}"
    export EBIKE_CONFIG="${DIR}/server.cfg"
    if [[ -f "${DIR}/ebike-server.pck" ]]; then
        export EBIKE_PCK="${DIR}/ebike-server.pck"
    else
        export EBIKE_GAME_DIR="${DIR}/game"
    fi
}

prepare() {
    [[ -x "${DIR}/godot" ]] || { echo "missing engine binary ${DIR}/godot" >&2; exit 3; }
    [[ -f "${DIR}/ebike-server.pck" || -f "${DIR}/game/project.godot" ]] \
        || { echo "neither ${DIR}/ebike-server.pck nor ${DIR}/game/ present" >&2; exit 3; }
    mkdir -p "${STATE}"
    if [[ ! -f "${DIR}/server.cfg" ]]; then
        cp "${HERE}/server.cfg.example" "${DIR}/server.cfg"
        echo "created ${DIR}/server.cfg from the example"
    fi
    if [[ ! -f "${DIR}/ebike-server.pck" && ! -d "${DIR}/game/.godot" ]]; then
        echo "first start from a project directory: building the import cache..."
        "${DIR}/godot" --headless --path "${DIR}/game" --import >/dev/null 2>&1 || true
    fi
}

is_unit_mode() { [[ -f "${UNIT_PATH}" ]] && grep -q "${DIR}/deploy/ebike-server-run.sh" "${UNIT_PATH}" 2>/dev/null; }
running_pid() {
    [[ -f "${PIDFILE}" ]] || return 1
    local p; p="$(cat "${PIDFILE}" 2>/dev/null || true)"
    [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && echo "${p}"
}

start_nohup() {
    if p="$(running_pid)"; then echo "already running (pid ${p})"; return 0; fi
    export_env
    rm -f "${STATE}/shutdown.request"
    [[ -s "${LOG}" ]] && mv -f "${LOG}" "${LOG}.1"       # keep one previous log
    # setsid: survives the SSH session; the wrapper turns SIGTERM into a graceful stop.
    nohup setsid "${HERE}/ebike-server-run.sh" "$@" >> "${LOG}" 2>&1 < /dev/null &
    echo $! > "${PIDFILE}"
    for _ in $(seq 1 50); do
        if grep -q "evt=server_listening" "${LOG}" 2>/dev/null && running_pid >/dev/null; then break; fi
        running_pid >/dev/null || break
        sleep 0.2
    done
    if ! running_pid >/dev/null; then
        echo "server failed to start; last log lines:" >&2; tail -n 20 "${LOG}" >&2 || true; exit 4
    fi
    echo "started (pid $(cat "${PIDFILE}")), log: ${LOG}"
    grep -E "evt=(lan_network|server_listening|discovery_started|bind_auto_failed|lan_not_found|server_failed)" "${LOG}" | tail -n 4
}

start_unit() {
    command -v systemctl >/dev/null 2>&1 || { echo "systemctl not found; use plain 'start'" >&2; exit 3; }
    mkdir -p "$(dirname "${UNIT_PATH}")"
    local extra=""
    [[ $# -gt 0 ]] && extra="$(printf ' %q' "$@")"
    cat > "${UNIT_PATH}" <<UNITEOF
# Written by ${HERE}/server-ctl.sh (user service, no root).
[Unit]
Description=E-Bike Simulator LAN dedicated server (user service)
After=network-online.target

[Service]
Type=exec
Environment=EBIKE_GODOT=${DIR}/godot
Environment=EBIKE_STATE_DIR=${STATE}
Environment=EBIKE_CONFIG=${DIR}/server.cfg
$( [[ -f "${DIR}/ebike-server.pck" ]] && echo "Environment=EBIKE_PCK=${DIR}/ebike-server.pck" || echo "Environment=EBIKE_GAME_DIR=${DIR}/game" )
ExecStart=${DIR}/deploy/ebike-server-run.sh${extra}
KillMode=mixed
TimeoutStopSec=15
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
LockPersonality=true
RestrictRealtime=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK AF_UNIX
SystemCallArchitectures=native

[Install]
WantedBy=default.target
UNITEOF
    systemctl --user daemon-reload
    systemctl --user enable --now "${UNIT}"
    sleep 1
    systemctl --user --no-pager --lines=6 status "${UNIT}" || true
    if command -v loginctl >/dev/null 2>&1 && [[ "$(loginctl show-user "${USER}" -p Linger --value 2>/dev/null)" != "yes" ]]; then
        echo "NOTE: without lingering the user service stops when you log out. To keep it running (needs root once):"
        echo "      sudo loginctl enable-linger ${USER}"
    fi
}

stop_any() {
    if is_unit_mode && systemctl --user is-active --quiet "${UNIT}" 2>/dev/null; then
        systemctl --user stop "${UNIT}"; echo "stopped user unit"; return 0
    fi
    local p
    if ! p="$(running_pid)"; then echo "not running"; rm -f "${PIDFILE}"; return 0; fi
    : > "${STATE}/shutdown.request"
    for _ in $(seq 1 60); do kill -0 "${p}" 2>/dev/null || break; sleep 0.2; done
    if kill -0 "${p}" 2>/dev/null; then
        echo "no graceful exit after 12 s: sending SIGTERM to the launcher (pid ${p})"
        kill -TERM "${p}" 2>/dev/null || true
        sleep 2
    fi
    rm -f "${PIDFILE}" "${STATE}/shutdown.request"
    echo "stopped"
}

case "${cmd}" in
    start)
        unit=0; args=()
        for a in "$@"; do if [[ "${a}" == "--user-unit" ]]; then unit=1; else args+=("${a}"); fi; done
        prepare
        if [[ ${unit} -eq 1 ]]; then start_unit "${args[@]}"; else start_nohup "${args[@]}"; fi
        ;;
    stop) stop_any ;;
    restart) stop_any; prepare; if is_unit_mode; then systemctl --user start "${UNIT}"; else start_nohup "$@"; fi ;;
    status)
        if is_unit_mode; then systemctl --user --no-pager --lines=5 status "${UNIT}" || true
        elif p="$(running_pid)"; then echo "running (pid ${p})"; grep "evt=stats" "${LOG}" 2>/dev/null | tail -n 1 || true
        else echo "not running"; exit 1; fi
        ;;
    logs)
        if is_unit_mode; then journalctl --user -u "${UNIT}" --no-pager -n 50 "$@"
        elif [[ "${1:-}" == "-f" ]]; then tail -n 50 -f "${LOG}"; else tail -n 50 "${LOG}"; fi
        ;;
    info)
        echo "dir=${DIR}"
        echo "arch=$(uname -m)"
        echo "engine=$("${DIR}/godot" --version 2>/dev/null | head -1 || echo missing)"
        echo "content=$([[ -f "${DIR}/ebike-server.pck" ]] && echo pack || echo project-dir)"
        echo "lan=$("${HERE}/lan-detect.sh" 2>&1 || true)"
        ;;
    uninstall-user-unit)
        systemctl --user disable --now "${UNIT}" 2>/dev/null || true
        rm -f "${UNIT_PATH}"; systemctl --user daemon-reload 2>/dev/null || true; echo "user unit removed"
        ;;
    *) echo "usage: $0 start [--user-unit] [server args] | stop | restart | status | logs [-f] | info | uninstall-user-unit" >&2; exit 2 ;;
esac

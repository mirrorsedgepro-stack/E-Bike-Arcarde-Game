#!/usr/bin/env bash
# ebike-server-run.sh — launch the headless dedicated server and turn
# SIGINT / SIGTERM into a graceful shutdown.
#
# Why a wrapper: headless Godot 4.8 does not deliver NOTIFICATION_WM_CLOSE_REQUEST
# on SIGTERM/SIGINT (the process is simply killed), so the server polls for
# the file <state_dir>/shutdown.request instead. This script traps the
# signals, creates that file, and waits for the server to say goodbye to its
# clients, save the leaderboards and exit.
#
# Usage:
#   deploy/ebike-server-run.sh [server options]         e.g. --port=42421 --name="Shed"
#
# Environment:
#   EBIKE_GODOT      engine binary                 (default: godot)
#   EBIKE_GAME_DIR   project directory (--path)    (default: ../game next to this script)
#   EBIKE_PCK        exported server pack; if set it is used instead of the project dir
#   EBIKE_STATE_DIR  state directory               (default: $STATE_DIRECTORY from systemd,
#                                                   else ~/.local/state/ebike-server)
#   EBIKE_STOP_TIMEOUT  seconds to wait before SIGKILL (default 10)
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
GODOT="${EBIKE_GODOT:-godot}"
GAME_DIR="${EBIKE_GAME_DIR:-${HERE}/../game}"
STATE_DIR="${EBIKE_STATE_DIR:-${STATE_DIRECTORY:-${XDG_STATE_HOME:-${HOME}/.local/state}/ebike-server}}"
STOP_TIMEOUT="${EBIKE_STOP_TIMEOUT:-10}"

mkdir -p "${STATE_DIR}"
rm -f "${STATE_DIR}/shutdown.request"
export EBIKE_STATE_DIR="${STATE_DIR}"

args=(--headless --display-driver headless --audio-driver Dummy)
if [[ -n "${EBIKE_PCK:-}" ]]; then
    # GDExtension libraries of a pack (res://bin/*.so) are opened relative to
    # the working directory: run from the directory that holds pack + bin/.
    EBIKE_PCK="$(readlink -f "${EBIKE_PCK}")"
    cd "$(dirname "${EBIKE_PCK}")"
    args+=(--main-pack "${EBIKE_PCK}")
else
    args+=(--path "${GAME_DIR}")
fi
args+=(res://server/server_main.tscn -- "$@")

"${GODOT}" "${args[@]}" &
pid=$!

stopping=0
request_stop() {
    if [[ ${stopping} -eq 0 ]]; then
        stopping=1
        : > "${STATE_DIR}/shutdown.request"
        ( sleep "${STOP_TIMEOUT}"; kill -KILL "${pid}" 2>/dev/null || true ) &
        watchdog=$!
    fi
}
trap request_stop INT TERM

# `wait` returns early when a trapped signal arrives: loop until the child is gone.
status=0
while true; do
    if wait "${pid}"; then status=0; else status=$?; fi
    kill -0 "${pid}" 2>/dev/null || break
done
if [[ -n "${watchdog:-}" ]]; then
    kill "${watchdog}" 2>/dev/null || true
fi
rm -f "${STATE_DIR}/shutdown.request"
# 0 after a graceful stop; the engine's own status (or 137 from the watchdog) otherwise.
exit "${status}"

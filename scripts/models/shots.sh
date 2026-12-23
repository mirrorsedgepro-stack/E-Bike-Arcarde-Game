#!/usr/bin/env bash
# shots.sh — screenshots + frame-time sample of a map without a monitor.
#
#   scripts/models/shots.sh <map id> <out dir> [extra args for models_shots.gd ...]
#
# Runs game/tests/models_shots.gd at 1920x1080 inside a private virtual KWin
# Wayland compositor (set EBIKE_USE_SESSION=1 to use the running desktop).
# Env: GAME_DIR (default <repo>/game), RES (default 1920x1080), GODOT.
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
GAME_DIR="${GAME_DIR:-${ROOT}/game}"
MAP="${1:?map id}"; OUT="$(realpath -m "${2:?output dir}")"; shift 2
RES="${RES:-1920x1080}"
GODOT="${GODOT:-godot}"
KWIN_PID=""
cleanup() { [[ -n "$KWIN_PID" ]] && kill "$KWIN_PID" 2>/dev/null || true; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-shots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "$SOCKET" --width "${RES%x*}" --height "${RES#*x}" >/dev/null 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start" >&2; exit 1; }
    export WAYLAND_DISPLAY="$SOCKET"
    unset DISPLAY
fi
mkdir -p "$OUT"
timeout 600 "$GODOT" --path "$GAME_DIR" --display-driver wayland --resolution "$RES" \
    -s res://tests/models_shots.gd -- "--map=${MAP}" "--out=${OUT}" "$@" 2>&1 | grep -E "SHOTS|ERROR|WARNING|error" || true

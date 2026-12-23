#!/usr/bin/env bash
# Rendered screenshots of every roster bike with the rider mounted.
#
#   game/tests/bike_visual_shots.sh [out dir] [extra args, e.g. --only=yakka_1000,extras]
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as game/tests/join_ui_shots.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Default out dir: build/asset_shots/bikes.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="${1:-${ROOT}/build/asset_shots/bikes}"
shift || true
LOGS="${ROOT}/build/bike_visual_shots"
RES="${RES:-1600x1000}"
mkdir -p "${LOGS}" "${OUT}"
KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-bike-shots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${LOGS}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${LOGS}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi
timeout 600 "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/bike_visual_shots.tscn -- --out="${OUT}" "$@" > "${LOGS}/game.log" 2>&1
code=$?
grep -E "^BIKE |saved " "${LOGS}/game.log"
grep -E "SCRIPT ERROR|Parse Error|ERROR:" -A3 "${LOGS}/game.log" | head -40
echo "bike_visual_shots: exit ${code}, images in ${OUT}"
exit "${code}"

#!/usr/bin/env bash
# Rendered check of remote players: screenshots of eight riders on their
# roster bikes (overview, close-up, air trick, crash) and the frame-time cost
# of drawing them (real bikes vs. placeholder boxes vs. nobody).
#
#   game/tests/net_remote_visual_shots.sh [out dir]
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as game/tests/bike_visual_shots.sh); EBIKE_USE_SESSION=1 uses the
# running desktop session instead. Default out dir: build/net_remote_shots.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="${1:-${ROOT}/build/net_remote_shots}"
RES="${RES:-1920x1080}"
mkdir -p "${OUT}"
KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-net-shots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${OUT}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${OUT}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi
timeout 600 "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    --disable-vsync res://tests/net_remote_visual_test.tscn -- --shots="${OUT}" --bench > "${OUT}/game.log" 2>&1
code=$?
grep -E "^PASS|^FAIL|^BENCH|^NET REMOTE|saved " "${OUT}/game.log"
grep -E "SCRIPT ERROR|Parse Error|ERROR:" -A3 "${OUT}/game.log" | head -40
echo "net_remote_visual_shots: exit ${code}, images in ${OUT}"
exit "${code}"

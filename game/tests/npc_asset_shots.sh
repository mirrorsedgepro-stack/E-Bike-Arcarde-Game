#!/usr/bin/env bash
# Rendered screenshots of the procedural pedestrians and traffic cars.
#
#   game/tests/npc_asset_shots.sh [out dir]      (default build/asset_shots/npc)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as join_ui_shots.sh); EBIKE_USE_SESSION=1 uses the running desktop
# session instead. Log: build/asset_shots/npc/shots.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="$(realpath -m "${1:-${ROOT}/build/asset_shots/npc}")"
RES="${RES:-1920x1080}"
SCRIPT="${SCRIPT:-res://tests/npc_asset_shots.gd}"
mkdir -p "${OUT}"
KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-npc-shots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${OUT}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${OUT}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi
"${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    -s "${SCRIPT}" -- --out="${OUT}" "${@:2}" > "${OUT}/shots.log" 2>&1 &
GAME_PID=$!
# The engine can sit in its shutdown under the virtual compositor after the
# script has finished: wait for the script's last line, then for the exit.
code=124
for _ in $(seq $(( ${TIMEOUT:-300} * 2 ))); do
    if ! kill -0 "${GAME_PID}" 2>/dev/null; then wait "${GAME_PID}"; code=$?; break; fi
    if grep -qE "${DONE:-NPC ASSET SHOTS: done}" "${OUT}/shots.log" 2>/dev/null; then
        for _ in $(seq 20); do kill -0 "${GAME_PID}" 2>/dev/null || break; sleep 0.5; done
        if kill -0 "${GAME_PID}" 2>/dev/null; then kill "${GAME_PID}" 2>/dev/null; code=0; else wait "${GAME_PID}"; code=$?; fi
        break
    fi
    sleep 0.5
done
kill -0 "${GAME_PID}" 2>/dev/null && kill -KILL "${GAME_PID}" 2>/dev/null
grep -E "screenshot|DRAW CALLS|TRAFFIC STREET|SKIP|done|figures|PASS|FAIL|passed" "${OUT}/shots.log"
grep -E "SCRIPT ERROR|Parse Error|(^|[^A-Z])ERROR:" -A3 "${OUT}/shots.log" | head -30
echo "npc_asset_shots: exit ${code}, images in ${OUT}"
exit "${code}"

#!/usr/bin/env bash
# Rendered screenshots of the keyboard + mouse layer (HUD prompts per device,
# six cameras, drone camera, pause / controls / remap screens, Spot Builder).
#
#   game/tests/kbm_shots.sh [out dir]      (default build/kbm_shots)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as scripts/record_demo.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Log: <out dir>/game.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
[[ -x "${GODOT}" ]] || GODOT="godot"
OUT="${1:-${ROOT}/build/kbm_shots}"
RES="${RES:-1920x1080}"
mkdir -p "${OUT}"

KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT

if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-kbm-shots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${OUT}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${OUT}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi

timeout 240 "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/kbm_shots.tscn -- --out="${OUT}" --no-spots --input-defaults > "${OUT}/game.log" 2>&1
rc=$?
grep -E "^(MOUSE|SHOT|KBM SHOTS|builder|drone|pause|resumed|after drone|camera after)" "${OUT}/game.log"
grep -E "ERROR|SCRIPT ERROR" "${OUT}/game.log" | head -20
grep -q "KBM SHOTS: DONE" "${OUT}/game.log" || { echo "kbm_shots: did not finish (exit ${rc})" >&2; exit 1; }

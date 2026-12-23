#!/usr/bin/env bash
# Rendered screenshots of every shell screen (main menu, first run, map select,
# settings tabs, slot picker, garage, LAN browser, loading, pause menu, minimap,
# big map), taken while tests/shell_menu_test.gd drives the real game with
# synthetic input.
#
#   game/tests/shell_shots.sh [out dir] [maps]     (default build/shell_shots, tokyo,oran_park)
#
# RES=1280x720 renders at another size (default 1920x1080).
# SCRIPT=tutorial_test.gd takes the tutorial's screenshots instead (one per
# step and handling mode, while the scripted rider rides it).
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as tests/join_ui_shots.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. The player's saves are not touched: the run keeps
# its saves in build/shell_shots_logs/saves. Log: build/shell_shots_logs/game.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="${1:-${ROOT}/build/shell_shots}"
MAPS="${2-tokyo,oran_park}"
LOGS="${LOGS:-${ROOT}/build/shell_shots_logs}"
RES="${RES:-1920x1080}"
SCRIPT="${SCRIPT:-shell_menu_test.gd}"
rm -rf "${LOGS}"; mkdir -p "${LOGS}/saves" "${OUT}"

KWIN_PID=""
GAME_PID=""
cleanup() {
    [[ -n "${GAME_PID}" ]] && kill -0 "${GAME_PID}" 2>/dev/null && kill -TERM "${GAME_PID}" 2>/dev/null
    [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null
}
trap cleanup EXIT

if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-shell-shots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${LOGS}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${LOGS}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi

"${GODOT}" --path "${GAME_DIR}" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    -s "res://tests/${SCRIPT}" -- --shots="${OUT}" --ride="${MAPS}" --save-dir="${LOGS}/saves" --no-spots \
    > "${LOGS}/game.log" 2>&1 &
GAME_PID=$!
code=124
done_ticks=0
for _ in $(seq 1 6000); do
    if ! kill -0 "${GAME_PID}" 2>/dev/null; then wait "${GAME_PID}" 2>/dev/null; code=$?; break; fi
    # The verdict is in the log; do not wait on a slow engine shutdown.
    if grep -Eq "^[A-Z ]+ TEST: (PASS|FAIL)" "${LOGS}/game.log" 2>/dev/null; then
        done_ticks=$((done_ticks + 1))
        if (( done_ticks > 150 )); then
            echo "shell_shots: the game did not exit within 15 s of its verdict; stopping it" >&2
            kill -TERM "${GAME_PID}" 2>/dev/null; sleep 0.5; kill -KILL "${GAME_PID}" 2>/dev/null
            grep -Eq "^[A-Z ]+ TEST: PASS" "${LOGS}/game.log" && code=0 || code=1
            break
        fi
    fi
    sleep 0.1
done
grep -E "evt=|^FAIL|^[A-Z ]+ TEST: " "${LOGS}/game.log"
grep -E "SCRIPT ERROR|Parse Error" -A3 "${LOGS}/game.log" | head -30
echo "shell_shots: exit ${code}, images in ${OUT}"
exit "${code}"

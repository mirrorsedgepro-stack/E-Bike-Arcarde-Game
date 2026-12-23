#!/usr/bin/env bash
# Rendered screenshots / frame-cost measurement of the world dressing (trees, lights, signs, fences).
#
#   game/tests/dressing_shots.sh [out dir] [args for dressing_shots.gd ...]
#       default out dir: build/asset_shots/dressing; e.g.  --mode=bench --tag=on
#                                                          --mode=bench --tag=off --no-dressing
#                                                          --mode=lawn --tag=before --no-lawn-fix
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same method as game/tests/rail_shots.sh);
# EBIKE_USE_SESSION=1 uses the running desktop session instead. Log: <out dir>/logs/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="$(realpath -m "${1:-${ROOT}/build/asset_shots/dressing}")"
shift || true
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"
LOG="${LOGS}/run_$$.log"

KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-dressing-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${LOGS}/kwin_$$.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${LOGS}/kwin_$$.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi
timeout "${SHOT_TIMEOUT:-420}" "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/dressing_shots.tscn -- --out="${OUT}" "$@" > "${LOG}" 2>&1 &
RUN_PID=$!
# The engine sometimes does not come back from its shutdown here (all threads asleep, cause not found; seen with
# and without the dressing): once the script has printed its last line, give it 15 s and then end it.
done_at=0
while kill -0 "${RUN_PID}" 2>/dev/null; do
    sleep 1
    if grep -q "^DRESSING SHOTS: " "${LOG}" 2>/dev/null; then
        done_at=$((done_at + 1))
        if (( done_at > 15 )); then
            echo "dressing_shots: engine did not exit after its last line; ending it" >&2
            pkill -P "${RUN_PID}" 2>/dev/null; kill "${RUN_PID}" 2>/dev/null
            STUCK=1
            break
        fi
    fi
done
wait "${RUN_PID}" 2>/dev/null
rc=$?
[[ "${STUCK:-0}" == "1" ]] && rc=0
grep -E "DRESSING|SKIP|SCRIPT ERROR|Parse Error|ERROR:" -A2 "${LOG}" | head -60
echo "dressing_shots: exit ${rc}, images in ${OUT}, log ${LOG}"
exit "${rc}"

#!/usr/bin/env bash
# Rendered screenshots of the air stunts mid-flight (whip, scrub, flips, 360).
#
#   game/tests/air_stunt_shots.sh [out dir]     (default build/feel_shots)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as scripts/record_demo.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Logs: <out dir>/logs/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="$(realpath -m "${1:-${ROOT}/build/feel_shots}")"
shift || true
MAPS=("$@")
MAPS=(air)
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"

KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-airshots-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${LOGS}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${LOGS}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi
status=0
for map in "${MAPS[@]}"; do
    timeout "${SHOT_TIMEOUT:-420}" "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
        res://tests/air_stunt_shots.tscn -- --out="${OUT}" > "${LOGS}/air_stunts.log" 2>&1
    rc=$?
    grep -E "AIR STUNT SHOTS|problem:|shot |SCRIPT ERROR|Parse Error" "${LOGS}/air_stunts.log" | head -30
    [[ ${rc} -ne 0 ]] && status=1
done
echo "air_stunt_shots: exit ${status}, images in ${OUT}"
exit "${status}"

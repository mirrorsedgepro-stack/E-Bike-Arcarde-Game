#!/usr/bin/env bash
# Rendered screenshots of the five wheelie stances and the three grind
# stances (game/rider/README.md "Stances").
#
#   game/tests/feel_stance_shots.sh [out dir] [extra args for the scene, e.g. --mirror --pitch=55 --preset=2]
#
# Default out dir: build/feel_shots (stance_<id>.png, grind_<stance>.png).
# Renders off-screen in a private `kwin_wayland --virtual` compositor (the
# method of rail_shots.sh); EBIKE_USE_SESSION=1 uses the running desktop
# session instead. Log: <out dir>/logs/feel_stance_shots.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
OUT="$(realpath -m "${1:-${ROOT}/build/feel_shots}")"
shift || true
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"

KWIN_PID=""
cleanup() { [[ -n "${KWIN_PID}" ]] && kill "${KWIN_PID}" 2>/dev/null; }
trap cleanup EXIT
if [[ "${EBIKE_USE_SESSION:-0}" != "1" ]]; then
    command -v kwin_wayland >/dev/null 2>&1 || { echo "kwin_wayland is required (or set EBIKE_USE_SESSION=1)" >&2; exit 2; }
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="ebike-feel-stance-$$"
    kwin_wayland --virtual --no-lockscreen --socket "${SOCKET}" --width "${RES%x*}" --height "${RES#*x}" > "${LOGS}/kwin.log" 2>&1 &
    KWIN_PID=$!
    for _ in $(seq 50); do [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] && break; sleep 0.1; done
    [[ -S "${XDG_RUNTIME_DIR}/${SOCKET}" ]] || { echo "virtual compositor did not start:" >&2; cat "${LOGS}/kwin.log" >&2; exit 2; }
    export WAYLAND_DISPLAY="${SOCKET}"
    unset DISPLAY
fi
timeout "${SHOT_TIMEOUT:-300}" "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/feel_stance_shots.tscn -- --out="${OUT}" "$@" > "${LOGS}/feel_stance_shots.log" 2>&1
rc=$?
grep -E "^stance |^grind |FEEL STANCE SHOTS|problem:|SCRIPT ERROR|Parse Error" -A1 "${LOGS}/feel_stance_shots.log" | head -60
echo "feel_stance_shots: exit ${rc}, images in ${OUT}"
exit "${rc}"

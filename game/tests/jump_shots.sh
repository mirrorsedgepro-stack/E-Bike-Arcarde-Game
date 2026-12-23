#!/usr/bin/env bash
# Rendered screenshots of the jumps: the testbed JUMP LINE and the venue jumps.
#
#   game/tests/jump_shots.sh [out dir] [what...]     (default build/feel_shots; what: testbed mx_track pump_track)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as scripts/record_demo.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Logs: <out dir>/logs/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(realpath -m "${1:-${ROOT}/build/feel_shots}")"
shift || true
MAPS=("$@")
[[ ${#MAPS[@]} -eq 0 ]] && MAPS=(testbed mx_track pump_track)
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"

ebike_start_kwin "jumps" "${RES}" "${LOGS}/kwin.log" || exit 2
status=0
for map in "${MAPS[@]}"; do
    timeout "${SHOT_TIMEOUT:-420}" "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
        res://tests/jump_shots.tscn -- --what="${map}" --out="${OUT}" > "${LOGS}/jump_${map}.log" 2>&1
    rc=$?
    grep -E "JUMP SHOTS|problem:|SCRIPT ERROR|Parse Error" -A2 "${LOGS}/jump_${map}.log" | head -30
    [[ ${rc} -ne 0 ]] && status=1
done
echo "jump_shots: exit ${status}, images in ${OUT}"
exit "${status}"

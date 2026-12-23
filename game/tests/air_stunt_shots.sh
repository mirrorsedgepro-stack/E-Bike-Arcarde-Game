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
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(realpath -m "${1:-${ROOT}/build/feel_shots}")"
shift || true
MAPS=("$@")
MAPS=(air)
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"

ebike_start_kwin "airshots" "${RES}" "${LOGS}/kwin.log" || exit 2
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

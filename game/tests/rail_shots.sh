#!/usr/bin/env bash
# Rendered screenshots of the grind rails (docs/GRIND_RAILS.md).
#
#   game/tests/rail_shots.sh [out dir] [maps...]     (default build/rail_shots; maps: testbed oran_park tokyo pump_track mx_track)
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
OUT="$(realpath -m "${1:-${ROOT}/build/rail_shots}")"
shift || true
MAPS=("$@")
[[ ${#MAPS[@]} -eq 0 ]] && MAPS=(testbed oran_park)
RES="${RES:-1920x1080}"
LOGS="${OUT}/logs"
mkdir -p "${LOGS}"

ebike_start_kwin "rails" "${RES}" "${LOGS}/kwin.log" || exit 2
status=0
for map in "${MAPS[@]}"; do
    timeout "${SHOT_TIMEOUT:-420}" "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
        res://tests/rail_shots.tscn -- --map="${map}" --no-sim --out="${OUT}" > "${LOGS}/${map}.log" 2>&1
    rc=$?
    grep -E "RAIL SHOTS|problem:|SCRIPT ERROR|Parse Error" -A2 "${LOGS}/${map}.log" | head -30
    [[ ${rc} -ne 0 ]] && status=1
done
echo "rail_shots: exit ${status}, images in ${OUT}"
exit "${status}"

#!/usr/bin/env bash
# Rendered screenshots of every roster bike with the rider mounted.
#
#   game/tests/bike_visual_shots.sh [out dir] [extra args, e.g. --only=yakka_1000,extras]
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as game/tests/join_ui_shots.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Default out dir: build/asset_shots/bikes.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(ebike_abs "${1:-${ROOT}/build/asset_shots/bikes}")"
shift || true
LOGS="${ROOT}/build/bike_visual_shots"
RES="${RES:-1600x1000}"
mkdir -p "${LOGS}" "${OUT}"
ebike_start_kwin "bike-shots" "${RES}" "${LOGS}/kwin.log" || exit 2
timeout 600 "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/bike_visual_shots.tscn -- --out="${OUT}" "$@" > "${LOGS}/game.log" 2>&1
code=$?
grep -E "^BIKE |saved " "${LOGS}/game.log"
grep -E "SCRIPT ERROR|Parse Error|ERROR:" -A3 "${LOGS}/game.log" | head -40
echo "bike_visual_shots: exit ${code}, images in ${OUT}"
exit "${code}"

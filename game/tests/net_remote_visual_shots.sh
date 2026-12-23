#!/usr/bin/env bash
# Rendered check of remote players: screenshots of eight riders on their
# roster bikes (overview, close-up, air trick, crash) and the frame-time cost
# of drawing them (real bikes vs. placeholder boxes vs. nobody).
#
#   game/tests/net_remote_visual_shots.sh [out dir]
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as game/tests/bike_visual_shots.sh); EBIKE_USE_SESSION=1 uses the
# running desktop session instead. Default out dir: build/net_remote_shots.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(ebike_abs "${1:-${ROOT}/build/net_remote_shots}")"
RES="${RES:-1920x1080}"
mkdir -p "${OUT}"
ebike_start_kwin "net-shots" "${RES}" "${OUT}/kwin.log" || exit 2
timeout 600 "${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    --disable-vsync res://tests/net_remote_visual_test.tscn -- --shots="${OUT}" --bench > "${OUT}/game.log" 2>&1
code=$?
grep -E "^PASS|^FAIL|^BENCH|^NET REMOTE|saved " "${OUT}/game.log"
grep -E "SCRIPT ERROR|Parse Error|ERROR:" -A3 "${OUT}/game.log" | head -40
echo "net_remote_visual_shots: exit ${code}, images in ${OUT}"
exit "${code}"

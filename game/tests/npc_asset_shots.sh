#!/usr/bin/env bash
# Rendered screenshots of the procedural pedestrians and traffic cars.
#
#   game/tests/npc_asset_shots.sh [out dir]      (default build/asset_shots/npc)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as join_ui_shots.sh); EBIKE_USE_SESSION=1 uses the running desktop
# session instead. Log: build/asset_shots/npc/shots.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(realpath -m "${1:-${ROOT}/build/asset_shots/npc}")"
RES="${RES:-1920x1080}"
SCRIPT="${SCRIPT:-res://tests/npc_asset_shots.gd}"
mkdir -p "${OUT}"
ebike_start_kwin "npc-shots" "${RES}" "${OUT}/kwin.log" || exit 2
"${GODOT}" --path "${ROOT}/game" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    -s "${SCRIPT}" -- --out="${OUT}" "${@:2}" > "${OUT}/shots.log" 2>&1 &
GAME_PID=$!
# The engine can sit in its shutdown under the virtual compositor after the
# script has finished: wait for the script's last line, then for the exit.
code=124
for _ in $(seq $(( ${TIMEOUT:-300} * 2 ))); do
    if ! kill -0 "${GAME_PID}" 2>/dev/null; then wait "${GAME_PID}"; code=$?; break; fi
    if grep -qE "${DONE:-NPC ASSET SHOTS: done}" "${OUT}/shots.log" 2>/dev/null; then
        for _ in $(seq 20); do kill -0 "${GAME_PID}" 2>/dev/null || break; sleep 0.5; done
        if kill -0 "${GAME_PID}" 2>/dev/null; then kill "${GAME_PID}" 2>/dev/null; code=0; else wait "${GAME_PID}"; code=$?; fi
        break
    fi
    sleep 0.5
done
kill -0 "${GAME_PID}" 2>/dev/null && kill -KILL "${GAME_PID}" 2>/dev/null
grep -E "screenshot|DRAW CALLS|TRAFFIC STREET|SKIP|done|figures|PASS|FAIL|passed" "${OUT}/shots.log"
grep -E "SCRIPT ERROR|Parse Error|(^|[^A-Z])ERROR:" -A3 "${OUT}/shots.log" | head -30
echo "npc_asset_shots: exit ${code}, images in ${OUT}"
exit "${code}"

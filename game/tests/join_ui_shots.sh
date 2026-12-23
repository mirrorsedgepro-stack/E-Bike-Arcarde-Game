#!/usr/bin/env bash
# Rendered screenshots of the map picker, the mode picker and the scoreboard,
# taken on the real game joined to a real dedicated server in its lobby.
#
#   game/tests/join_ui_shots.sh [out dir]      (default build/integration_shots)
#
# Renders off-screen in a private `kwin_wayland --virtual` compositor (same
# method as scripts/record_demo.sh); EBIKE_USE_SESSION=1 uses the running
# desktop session instead. Logs: build/join_ui_shots/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves, config and compositor; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="$(ebike_abs "${1:-${ROOT}/build/integration_shots}")"
LOGS="${ROOT}/build/join_ui_shots"
RES="${RES:-1920x1080}"
rm -rf "${LOGS}"; mkdir -p "${LOGS}/state" "${OUT}"

PIDS=()
cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -TERM "${p}" 2>/dev/null; done
    sleep 0.3
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -KILL "${p}" 2>/dev/null; done
    ebike_safe_cleanup
}
trap cleanup EXIT

port_free() { ! ss -Hlnu 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
PORT=0
for i in $(seq 1 50); do
    p=$((43000 + (RANDOM % 5000) * 2))
    if port_free "${p}" && port_free "$((p + 1))"; then PORT=${p}; break; fi
done
[[ "${PORT}" == "0" ]] && { echo "no free port"; exit 2; }
SERVER_LOG="${LOGS}/server.log"
HEADLESS=("${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}")

"${HEADLESS[@]}" res://server/server_main.tscn -- --port="${PORT}" --discovery-port="$((PORT + 1))" \
    --beacon-targets=127.0.0.1 --state-dir="${LOGS}/state" --quit-after-s=400 --name="Shed LAN" \
    --map-select=first_player --map=tokyo > "${SERVER_LOG}" 2>&1 &
PIDS+=($!)
for i in $(seq 1 100); do grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && break; sleep 0.1; done

ebike_start_kwin "shots" "${RES}" "${LOGS}/kwin.log" || exit 2

"${GODOT}" --path "${GAME_DIR}" --display-driver wayland --audio-driver Dummy --resolution "${RES}" \
    res://tests/join_ui_shots.tscn -- --map=tokyo --join="127.0.0.1:${PORT}" --out="${OUT}" > "${LOGS}/game.log" 2>&1 &
GAME_PID=$!
PIDS+=("${GAME_PID}")

# The game is the first player (the picker). Two headless riders follow it in.
for i in $(seq 1 1500); do grep -q "evt=player_joined" "${SERVER_LOG}" && break; kill -0 "${GAME_PID}" 2>/dev/null || break; sleep 0.1; done
"${HEADLESS[@]}" res://tests/net_lobby_client.tscn -- --role=waiter --name=Bo --port="${PORT}" --run-s=300 > "${LOGS}/bo.log" 2>&1 &
PIDS+=($!)
for i in $(seq 1 1200); do grep -q "evt=map_selected" "${SERVER_LOG}" && break; kill -0 "${GAME_PID}" 2>/dev/null || break; sleep 0.1; done
"${HEADLESS[@]}" res://tests/net_lobby_client.tscn -- --role=late --name=Cy --port="${PORT}" --run-s=300 > "${LOGS}/cy.log" 2>&1 &
PIDS+=($!)

code=124
for i in $(seq 1 3000); do
    if ! kill -0 "${GAME_PID}" 2>/dev/null; then wait "${GAME_PID}" 2>/dev/null; code=$?; break; fi
    sleep 0.1
done
grep "evt=" "${LOGS}/game.log"
grep -E "SCRIPT ERROR|Parse Error" -A3 "${LOGS}/game.log" | head -20
echo "join_ui_shots: exit ${code}, images in ${OUT}"
exit "${code}"

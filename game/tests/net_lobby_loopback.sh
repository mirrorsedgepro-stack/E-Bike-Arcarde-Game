#!/usr/bin/env bash
# Real-socket loopback run of the join flow: one headless dedicated server
# (map_select=first_player) and headless clients over ENet on 127.0.0.1.
#
#   game/tests/net_lobby_loopback.sh [map]        (default map: tokyo)
#
# lobby -> first player is offered the picker, second waits (and is refused
# when it tries to choose) -> picker selects the map -> both ride on it, bank
# combos, the scoreboard orders them -> a late joiner gets the map directly ->
# everyone leaves -> the server returns to its lobby after lobby_grace_s ->
# the next player picks again and the board is empty.
# Exit code 0 = every check passed. Logs: build/net_lobby/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
MAP="${1:-tokyo}"
OUT="${ROOT}/build/net_lobby"
rm -rf "${OUT}"; mkdir -p "${OUT}/state"

PIDS=()
FAILS=0
PASSES=0
pass() { PASSES=$((PASSES + 1)); echo "PASS  $*"; }
fail() { FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "${what}"; else fail "${what}"; fi; }
cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -TERM "${p}" 2>/dev/null; done
    sleep 0.3
    for p in "${PIDS[@]:-}"; do [[ -n "${p}" ]] && kill -0 "${p}" 2>/dev/null && kill -KILL "${p}" 2>/dev/null; done
}
trap 'cleanup; ebike_safe_cleanup' EXIT
trap 'echo "interrupted"; exit 130' INT TERM

port_free() { ! ss -Hlnu 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
PORT=0
for i in $(seq 1 50); do
    p=$((43000 + (RANDOM % 5000) * 2))
    if port_free "${p}" && port_free "$((p + 1))"; then PORT=${p}; break; fi
done
[[ "${PORT}" == "0" ]] && { echo "no free port"; exit 2; }
DPORT=$((PORT + 1))
SERVER_LOG="${OUT}/server.log"

"${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
    res://server/server_main.tscn -- --port="${PORT}" --discovery-port="${DPORT}" --beacon-targets=127.0.0.1 \
    --state-dir="${OUT}/state" --stats-interval-s=1 --quit-after-s=90 --name=LobbyShed \
    --map-select=first_player --map="${MAP}" --lobby-grace-s=2 > "${SERVER_LOG}" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
for i in $(seq 1 100); do
    grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && break
    kill -0 "${SERVER_PID}" 2>/dev/null || { echo "server died:"; cat "${SERVER_LOG}"; exit 2; }
    sleep 0.1
done

client() { # client <tag> <role> <name> <run s>; sets CLIENT_PID
    "${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://tests/net_lobby_client.tscn -- --role="$2" --name="$3" --port="${PORT}" --map="${MAP}" --run-s="$4" \
        > "${OUT}/$1.log" 2>&1 &
    CLIENT_PID=$!
    PIDS+=("${CLIENT_PID}")
}
wait_pid() { # wait_pid <pid> <timeout s>
    local pid="$1" limit="$2" i
    for i in $(seq 1 $((limit * 10))); do
        if ! kill -0 "${pid}" 2>/dev/null; then wait "${pid}" 2>/dev/null; return $?; fi
        sleep 0.1
    done
    kill -KILL "${pid}" 2>/dev/null
    return 124
}
client_ok() { # client_ok <tag> <exit code> <description>
    if [[ "$2" == "0" ]] && grep -q "evt=RESULT.* ok=true" "${OUT}/$1.log"; then
        pass "$3"
    else
        fail "$3 (exit $2): $(grep -o 'failures="[^"]*"' "${OUT}/$1.log" | tail -1)"
        grep -E "ERROR|SCRIPT" -A3 "${OUT}/$1.log" | head -12
    fi
    echo "      $(grep 'evt=RESULT' "${OUT}/$1.log" | tail -1 | sed 's/ failures=.*//')"
}

echo "== join flow on map '${MAP}', server 127.0.0.1:${PORT}   logs: ${OUT}"
check "server boots in the lobby (no map loaded)" grep -q "evt=lobby_ready" "${SERVER_LOG}"
check "server lists '${MAP}' among its maps" bash -c "grep 'evt=server_listening' '${SERVER_LOG}' | grep -q 'maps=[^ ]*${MAP}'"

client ana picker Ana 14; PA=${CLIENT_PID}
sleep 1.2
client bo waiter Bo 11.5; PB=${CLIENT_PID}
sleep 7
client cy late Cy 3; PC=${CLIENT_PID}
wait_pid "${PC}" 30; client_ok cy $? "late joiner: map in WELCOME, no picker, full scoreboard"
wait_pid "${PB}" 30; client_ok bo $? "second player: waits for the picker, own MAP_SELECT refused, map arrives, tops the board"
wait_pid "${PA}" 30; client_ok ana $? "first player: picker, unknown id refused, picks ${MAP}, NPCs arrive, best-only score"

check "server logged map_selected for ${MAP}" grep -q "evt=map_selected.*map=${MAP}" "${SERVER_LOG}"
check "server refused the non-picker" bash -c "grep 'evt=map_select_rejected' '${SERVER_LOG}' | grep -q 'another player'"
check "server refused the unknown map id" bash -c "grep 'evt=map_select_rejected' '${SERVER_LOG}' | grep -q 'does not offer'"
check "server logged the handling-mode change" grep -q "evt=player_mode" "${SERVER_LOG}"
check "server stats carried the top score" bash -c "grep 'evt=stats' '${SERVER_LOG}' | grep -q 'top_score=30000'"

for i in $(seq 1 80); do grep -q "evt=map_unloaded" "${SERVER_LOG}" && break; sleep 0.1; done
check "empty server returned to the lobby after the grace period" grep -q "evt=map_unloaded" "${SERVER_LOG}"

client di again Di 5; PD=${CLIENT_PID}
wait_pid "${PD}" 30; client_ok di $? "next player after the unload: lobby again, picks, empty board"
check "two map loads in this run" bash -c "[[ \$(grep -c 'evt=map_selected' '${SERVER_LOG}') == 2 ]]"

: > "${OUT}/state/shutdown.request"
wait_pid "${SERVER_PID}" 15; code=$?
check "server shut down cleanly (exit ${code})" test "${code}" == "0"
check "no script errors in the server log" bash -c "! grep -qE 'SCRIPT ERROR|Parse Error|ERROR:' '${SERVER_LOG}'"
for tag in ana bo cy di; do
    check "no script errors in client ${tag}" bash -c "! grep -qE 'SCRIPT ERROR|Parse Error|ERROR:' '${OUT}/${tag}.log'"
done

echo "net_lobby_loopback: ${PASSES} passed, ${FAILS} failed"
exit $(( FAILS > 0 ? 1 : 0 ))

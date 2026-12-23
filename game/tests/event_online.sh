#!/usr/bin/env bash
# Events while connected to a server: one headless dedicated server on Tokyo
# (real ENet on 127.0.0.1) and one game client that joins it and rides a grind
# challenge, a stunt session and a time trial with the scripted rider, in real time (a
# --fixed-fps client runs faster than the clock and is kicked for its send rate). The events run locally:
# the client stays connected, the results are paid and stored in its save, and
# the server sees no event traffic (no SPOT_RESULT violation, no error).
#
#   game/tests/event_online.sh
#
# Exit code 0 = every check passed. Logs: build/event_online/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="${ROOT}/build/event_online"
rm -rf "${OUT}"; mkdir -p "${OUT}/state"
FAILS=0; PASSES=0
pass() { PASSES=$((PASSES + 1)); echo "PASS  $*"; }
fail() { FAILS=$((FAILS + 1)); echo "FAIL  $*"; }
SERVER_PID=""
cleanup() { [[ -n "${SERVER_PID}" ]] && kill -0 "${SERVER_PID}" 2>/dev/null && kill -TERM "${SERVER_PID}" 2>/dev/null; }
trap 'cleanup; ebike_safe_cleanup' EXIT

port_free() { ! ss -Hlnu 2>/dev/null | awk '{print $4}' | grep -q ":$1\$"; }
PORT=0
for i in $(seq 1 50); do
    p=$((43000 + (RANDOM % 5000) * 2))
    if port_free "${p}" && port_free "$((p + 1))"; then PORT=${p}; break; fi
done
[[ "${PORT}" == "0" ]] && { echo "no free port"; exit 2; }

SERVER_LOG="${OUT}/server.log"
"${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
    res://server/server_main.tscn -- --port="${PORT}" --discovery-port="$((PORT + 1))" --beacon-targets=127.0.0.1 \
    --state-dir="${OUT}/state" --quit-after-s=400 --name=EventShed --map-select=fixed --map=tokyo --npc-mode=off > "${SERVER_LOG}" 2>&1 &
SERVER_PID=$!
for i in $(seq 1 150); do
    grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && break
    kill -0 "${SERVER_PID}" 2>/dev/null || break
    sleep 0.1
done
grep -q "evt=server_listening" "${SERVER_LOG}" || { echo "server did not start:"; cat "${SERVER_LOG}"; exit 2; }

CLIENT_LOG="${OUT}/client.log"
ebike_run_in_home "${OUT}/xdg" timeout 420 "${GODOT}" --headless --audio-driver Dummy --path "${GAME_DIR}" \
    res://tests/event_ride_test.tscn -- --map=tokyo --only=tokyo_kerb_grind,tokyo_street_session,tokyo_cross_town --join="127.0.0.1:${PORT}" --expect-online > "${CLIENT_LOG}" 2>&1
code=$?
grep -E "^(PASS|FAIL|INFO)" "${CLIENT_LOG}" | sed 's/^/  client: /'
if [[ "${code}" == "0" ]] && grep -Eq "EVENT RIDE TEST: [0-9]+ passed, 0 failed" "${CLIENT_LOG}"; then
    pass "the client rode the three events while connected"
else
    fail "client run (exit ${code}): $(grep -E 'EVENT RIDE TEST|FAILED' "${CLIENT_LOG}" | tr '\n' ' ')"
fi
if grep -q "connected to the server given with --join=" "${CLIENT_LOG}" && grep -q "^PASS  still connected after the events" "${CLIENT_LOG}"; then
    pass "connected before the first event and after the last"
else
    fail "the client was not online throughout"
fi
if grep -qE "SCRIPT ERROR|Parse Error" "${CLIENT_LOG}"; then fail "script errors in the client log"; grep -E "SCRIPT ERROR" -A3 "${CLIENT_LOG}" | head -8; else pass "no script errors in the client log"; fi
if grep -qE "evt=(client_joined|player_joined|join)" "${SERVER_LOG}"; then pass "the server logged the join"; else fail "no join in the server log"; fi
# A grind on a Tokyo hero rail sends a normal rail spot result; this bare test
# server (npc_mode=off: no map loaded, no rail_map) has no rail table. It says
# so once when it starts and ignores the results: no violation of any kind.
if [[ "$(grep -c "evt=rail_table_missing" "${SERVER_LOG}")" == "1" ]]; then pass "the server warned once that it has no rail table"; else fail "expected one rail_table_missing line, got $(grep -c "evt=rail_table_missing" "${SERVER_LOG}")"; fi
BAD='evt=player_kicked|evt=violation|evt=spot_rejected|evt=sanity_violation|SCRIPT ERROR|event:[a-z]'
if grep -qE "${BAD}" "${SERVER_LOG}"; then fail "the server log has a kick, a violation, an error or an event id"; grep -E "${BAD}" "${SERVER_LOG}" | head -5 | cut -c1-200; else pass "server log: no kick, no violation, no error, no event id"; fi
echo "event_online: ${PASSES} passed, ${FAILS} failed"
[[ "${FAILS}" == "0" ]]

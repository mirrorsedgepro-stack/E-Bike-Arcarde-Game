#!/usr/bin/env bash
# Real-socket loopback run of the rail-spot records ("king of the rail"): one
# headless dedicated server and headless clients over ENet on 127.0.0.1.
#
#   game/tests/net_spot_loopback.sh
#
# Client A (riding at the spot) sets a record, with the XP of its combo as a
# second result -> client B receives exactly what its banner would show
# (holder = A, distance, XP, [SIM]) and its own, better result is refused
# because B is a kilometre from the spot -> an ARCADE rider sets a separate
# arcade record -> the server stops and saves -> a second server on the same
# state directory sends the table to a late joiner -> a protocol-2 client is
# refused. Exit code 0 = every check passed. Logs: build/net_spot/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="${ROOT}/build/net_spot"
SPOT="test_ledge_01"
rm -rf "${OUT}"; mkdir -p "${OUT}/state" "${OUT}/raildata/chunks/rails"

# The server's rail spot table: what chunks/rails/index.json holds for a map.
# test_ledge_01 is where the scripted rider "A" circles (500, 500).
cat > "${OUT}/raildata/chunks/rails/index.json" <<JSON
{"schema": 1, "chunks": {}, "totals": {"rails": 2, "spots": 2}, "spots": [
 {"spot_id": "${SPOT}", "rail_id": "r_08_08_001", "length_m": 30.0, "material_type": "stainless", "kind": "flat", "difficulty_tier": 2, "mid": [500.0, 0.6, 500.0], "chunk": [8, 8]},
 {"spot_id": "far_rail_02", "rail_id": "r_02_02_001", "length_m": 12.0, "material_type": "painted_steel", "kind": "flat", "difficulty_tier": 1, "mid": [-5500.0, 0.6, -5500.0], "chunk": [2, 2]}]}
JSON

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

start_server() { # start_server <tag>; sets SERVER_PID, SERVER_LOG. The state directory is kept between runs.
    SERVER_LOG="${OUT}/$1-server.log"
    "${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://server/server_main.tscn -- --port="${PORT}" --discovery-port="${DPORT}" --beacon-targets=127.0.0.1 \
        --state-dir="${OUT}/state" --stats-interval-s=1 --quit-after-s=60 --name=RailShed --map-select=fixed \
        --npc-mode=off --rail-map=oran_park --rail-dir="${OUT}/raildata" > "${SERVER_LOG}" 2>&1 &
    SERVER_PID=$!
    PIDS+=("${SERVER_PID}")
    local i
    for i in $(seq 1 100); do
        grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && return 0
        kill -0 "${SERVER_PID}" 2>/dev/null || break
        sleep 0.1
    done
    echo "server did not start:"; cat "${SERVER_LOG}"; exit 2
}
start_client() { # start_client <tag> [client args...]; sets CLIENT_PID
    local tag="$1"; shift
    "${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://tests/net_test_client.tscn -- --port="${PORT}" "$@" > "${OUT}/${tag}.log" 2>&1 &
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
stop_server() { : > "${OUT}/state/shutdown.request"; wait_pid "${SERVER_PID}" 10; }
field() { grep "evt=RESULT" "$1" 2>/dev/null | tail -1 | grep -o " $2=[^ ]*" | head -1 | cut -d= -f2; }
client_ok() { # client_ok <tag> <exit code> <description>
    local tag="$1" code="$2" what="$3"
    if [[ "${code}" == "0" && "$(field "${OUT}/${tag}.log" ok)" == "true" ]]; then
        pass "${what}"
    else
        fail "${what} (exit ${code}): $(grep -o 'failures="[^"]*"' "${OUT}/${tag}.log" | tail -1)"
        grep -E "ERROR|SCRIPT" -A3 "${OUT}/${tag}.log" | head -12
    fi
}
no_script_errors() { ! grep -qE "SCRIPT ERROR|Parse Error|ERROR:" "$1"; }
banner() { local f="${OUT}/$1.log"; echo "$(field "$f" spot_heading) $(field "$f" spot_holder) $(field "$f" spot_dist)m $(field "$f" spot_xp)xp $(field "$f" spot_tag) show=$(field "$f" spot_show) taken=$(field "$f" spot_taken)"; }

echo "logs: ${OUT}"
echo "== run 1: A sets the record, B sees it, B's far-away claim is refused, arcade is separate"
start_server run1
check "server built the rail spot table from rail_dir (2 spots)" grep -q "evt=rails_loaded map=oran_park spots=2" "${SERVER_LOG}"
start_client A --name=A --bench --run-s=10 --spot="${SPOT}" --spot-grind=12.5:1.4:900 --spot-at=4 --spot-expect=YOU:12.5:900:0 --spot-taken=2; pa=${CLIENT_PID}
start_client B --name=B --bench --run-s=10 --spot="${SPOT}" --spot-grind=25:2.5:0 --spot-at=6.5 --spot-expect=A:12.5:900:1 --spot-taken=0; pb=${CLIENT_PID}
start_client P1 --name=P1 --bench --run-s=10 --mode=arcade --spot="${SPOT}" --spot-grind=8:1:0 --spot-at=5 --spot-expect=YOU:8:0:0 --spot-taken=1; pc=${CLIENT_PID}
wait_pid "${pa}" 30; client_ok A $? "client A: both its results came back as records it took (distance, then combo XP); no banner for its own record"
wait_pid "${pb}" 30; client_ok B $? "client B: its banner data is holder=A, 12.5 m, 900 XP, shown"
wait_pid "${pc}" 30; client_ok P1 $? "client P1 (arcade): holds the separate arcade record, 8.0 m"
echo "      A : $(banner A)"
echo "      B : $(banner B)"
echo "      P1: $(banner P1)"
check "B's banner is tagged [SIM] and headed KING OF THE RAIL" test "$(field "${OUT}/B.log" spot_tag)/$(field "${OUT}/B.log" spot_heading)" = "[SIM]/KING_OF_THE_RAIL"
check "P1's view is tagged [ARCADE]" test "$(field "${OUT}/P1.log" spot_tag)" = "[ARCADE]"
check "server recorded A's distance under spot:oran_park:realistic:dist:${SPOT}" grep -q "evt=spot_record key=spot:oran_park:realistic:dist:${SPOT} holder=A value=1250" "${SERVER_LOG}"
check "server recorded A's combo XP under ...:xp:${SPOT}" grep -q "evt=spot_record key=spot:oran_park:realistic:xp:${SPOT} holder=A value=900" "${SERVER_LOG}"
check "server recorded P1's arcade distance separately" grep -q "evt=spot_record key=spot:oran_park:arcade:dist:${SPOT} holder=P1 value=800" "${SERVER_LOG}"
check "B's 25 m claim from 1 km away was refused (reason=position)" grep -q "evt=spot_rejected .*name=B .*reason=position" "${SERVER_LOG}"
check "exactly one result was refused" test "$(grep -c "evt=spot_rejected" "${SERVER_LOG}")" = "1"
check "exactly three record changes were broadcast" test "$(grep "evt=stats" "${SERVER_LOG}" | tail -1 | grep -o " spot_records=[^ ]*" | cut -d= -f2)" = "3"
stop_server; check "server exits 0 on shutdown.request" test "$?" = "0"
check "records were saved in leaderboards.json (section spots)" bash -c "grep -q '\"spots\"' '${OUT}/state/leaderboards.json' && grep -q '\"${SPOT}\"' '${OUT}/state/leaderboards.json' && grep -q '\"dist_by\": \"A\"' '${OUT}/state/leaderboards.json'"
check "no script errors in the server log" no_script_errors "${SERVER_LOG}"
for c in A B P1; do check "no script errors in client ${c}'s log" no_script_errors "${OUT}/${c}.log"; done

echo "== run 2: a new server on the same state directory; a late joiner gets the table; protocol 2 is refused"
start_server run2
check "the new server loaded the leaderboard file" grep -q "evt=leaderboards_loaded" "${SERVER_LOG}"
start_client P2 --name=P2 --bench --run-s=5 --spot="${SPOT}" --spot-expect=A:12.5:900:1 --spot-taken=0; pd=${CLIENT_PID}
start_client P3 --name=P3 --bench --run-s=5 --mode=arcade --spot="${SPOT}" --spot-expect=P1:8:0:1 --spot-taken=0; pe=${CLIENT_PID}
start_client old --name=Old --proto=2 --run-s=8; po=${CLIENT_PID}
wait_pid "${pd}" 25; client_ok P2 $? "late joiner P2 (realistic): banner data is holder=A, 12.5 m, 900 XP after the restart"
wait_pid "${pe}" 25; client_ok P3 $? "late joiner P3 (arcade): banner data is holder=P1, 8.0 m"
wait_pid "${po}" 25; client_ok old $? "a protocol-2 client is refused with REJECT_PROTOCOL"
echo "      P2: $(banner P2)"
echo "      P3: $(banner P3)"
check "server logged the protocol mismatch" grep -q "evt=handshake_rejected.*protocol version mismatch" "${SERVER_LOG}"
check "the protocol-2 client was told the server speaks protocol 5" grep -q "server protocol 5" "${OUT}/old.log"
stop_server; check "server exits 0" test "$?" = "0"
check "no script errors in the server log" no_script_errors "${SERVER_LOG}"

echo "net_spot_loopback: ${PASSES} passed, ${FAILS} failed   logs: ${OUT}"
[[ ${FAILS} -eq 0 ]]

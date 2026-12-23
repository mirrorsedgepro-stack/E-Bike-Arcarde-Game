#!/usr/bin/env bash
# Real-socket loopback run of Spot Builder replication (protocol 5): one
# headless dedicated server and headless clients over ENet on 127.0.0.1.
#
#   game/tests/net_piece_loopback.sh
#
# Run 1 (2 pieces per player, 3 per map): D places two pieces, is refused a
# third too close to its own bike and a fourth over its share, then removes
# one; A places one and may not remove D's; B, a kilometre away, sees every
# piece and is refused (range, logged as a violation with its rule and name).
# The server stops and saves. Run 2, a new server on the same state directory:
# D gets its piece back as its own and fills the map; a new player's piece
# then evicts the oldest piece of somebody who is not connected; a protocol-4
# client is refused. Exit code 0 = every check passed. Logs: build/net_piece/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
OUT="${ROOT}/build/net_piece"
rm -rf "${OUT}"; mkdir -p "${OUT}/state"
FILE="${OUT}/state/spots/oran_park.json"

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
        --state-dir="${OUT}/state" --stats-interval-s=1 --quit-after-s=60 --name=BuildShed --map-select=fixed \
        --npc-mode=off --rail-map=oran_park --spot-pieces-per-player=2 --spot-pieces-per-map=3 > "${SERVER_LOG}" 2>&1 &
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
stat() { grep "evt=stats" "${SERVER_LOG}" | tail -1 | grep -o " $1=[^ ]*" | cut -d= -f2; }
table() { local f="${OUT}/$1.log"; echo "pieces=$(field "$f" pieces) mine=$(field "$f" pieces_mine) caps=$(field "$f" piece_caps) refusals=$(field "$f" piece_refusals)"; }

echo "logs: ${OUT}"
echo "== run 1: place, refuse, remove; everyone has the same table"
start_server run1
check "server opened the piece table of its map" grep -q "evt=spot_pieces_loaded map=oran_park pieces=0 per_player=2 per_map=3" "${SERVER_LOG}"
start_client D --name=D --uid=0d --bench --run-s=10 --piece-add="1:500:0.6:470;6:510:0.6:470;0:500:0.6:451;0:520:0.6:470" --piece-at=3 \
    --piece-remove=own --piece-remove-at=6.5 --piece-count=2 --piece-mine=1 --piece-refusals=too_close,player_cap; pd=${CLIENT_PID}
start_client A --name=A --uid=0a --bench --run-s=10 --piece-add="5:500:0.6:500" --piece-at=4.5 \
    --piece-remove=other --piece-remove-at=5.5 --piece-count=2 --piece-mine=1 --piece-refusals=not_owner; pa=${CLIENT_PID}
start_client B --name=B --uid=0b --bench --run-s=10 --piece-add="0:500:0.6:520" --piece-at=4 \
    --piece-count=2 --piece-mine=0 --piece-refusals=range; pb=${CLIENT_PID}
wait_pid "${pd}" 30; client_ok D $? "client D: two placed, 'too close' and 'your share' refused, one removed -> 1 of 2 pieces is its own"
wait_pid "${pa}" 30; client_ok A $? "client A: its ledge is placed; removing D's piece is refused (not the owner)"
wait_pid "${pb}" 30; client_ok B $? "client B (1 km away): has both pieces, its own request is refused (range)"
for c in D A B; do echo "      ${c}: $(table "${c}")"; done
check "every client was told the server's caps (2 per player, 3 per map)" test "$(field "${OUT}/D.log" piece_caps)$(field "${OUT}/A.log" piece_caps)$(field "${OUT}/B.log" piece_caps)" = "2/32/32/3"
check "server logged three placed pieces" test "$(grep -c "evt=spot_piece_added" "${SERVER_LOG}")" = "3"
check "server logged one removed piece" test "$(grep -c "evt=spot_piece_removed" "${SERVER_LOG}")" = "1"
check "server logged four refusals with their reasons" test "$(grep -c "evt=spot_piece_refused" "${SERVER_LOG}")" = "4"
check "B's out-of-range request is a violation with its rule and the peer" grep -q "evt=violation rule=spot_piece_range .*name=B addr=127.0.0.1" "${SERVER_LOG}"
check "the stats line names the rule in its per-rule tally" bash -c "grep 'evt=stats' '${SERVER_LOG}' | tail -1 | grep -q 'violation_rules=\"[^\"]*spot_piece_range=1'"
check "the stats line counts the pieces" test "$(stat spot_pieces)" = "2"
stop_server; check "server exits 0 on shutdown.request" test "$?" = "0"
check "pieces were saved per map (state/spots/oran_park.json, 2 pieces)" test "$(grep -c '"type"' "${FILE}")" = "2"
check "no script errors in the server log" no_script_errors "${SERVER_LOG}"
for c in D A B; do check "no script errors in client ${c}'s log" no_script_errors "${OUT}/${c}.log"; done

echo "== run 2: a new server on the same state directory; ownership, map cap with eviction, protocol 4 refused"
start_server run2
check "the new server restored both pieces" grep -q "evt=spot_pieces_loaded map=oran_park pieces=2" "${SERVER_LOG}"
start_client D2 --name=D --uid=0d --bench --run-s=8 --piece-add="0:520:0.6:470" --piece-at=2.5 --piece-count=3 --piece-mine=2 --piece-refusals=; pd=${CLIENT_PID}
start_client E --name=D --uid=0e --bench --run-s=8 --piece-add="2:530:0.6:470" --piece-at=4.5 --piece-count=3 --piece-mine=1 --piece-refusals=; pe=${CLIENT_PID}
start_client old --name=Old --proto=4 --run-s=6; po=${CLIENT_PID}
wait_pid "${pd}" 25; client_ok D2 $? "D is the owner of its saved piece again and places one more (map full: 3)"
wait_pid "${pe}" 25; client_ok E $? "a new player's piece makes room: the absent A's piece is evicted, the table stays at 3"
wait_pid "${po}" 25; client_ok old $? "a protocol-4 client is refused with REJECT_PROTOCOL"
for c in D2 E; do echo "      ${c}: $(table "${c}")"; done
check "server logged the eviction" grep -q "evt=spot_pieces_evicted map=oran_park count=1" "${SERVER_LOG}"
check "the protocol-4 client was told the server speaks protocol 5" grep -q "server protocol 5" "${OUT}/old.log"
check "no violations in run 2" test "$(stat violations)" = "0"
stop_server; check "server exits 0" test "$?" = "0"
check "three pieces on file, none of them A's" bash -c "test \"\$(grep -c '\"type\"' '${FILE}')\" = 3 && ! grep -q '0a0a0a0a' '${FILE}'"
check "no script errors in the server log" no_script_errors "${SERVER_LOG}"
for c in D2 E; do check "no script errors in client ${c}'s log" no_script_errors "${OUT}/${c}.log"; done

echo "net_piece_loopback: ${PASSES} passed, ${FAILS} failed   logs: ${OUT}"
[[ ${FAILS} -eq 0 ]]

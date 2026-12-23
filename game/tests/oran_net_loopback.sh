#!/usr/bin/env bash
# Real-socket loopback run of Oran Park online: one headless dedicated server
# (map_select=first_player) and headless scripted riders over ENet on 127.0.0.1.
#
#   game/tests/oran_net_loopback.sh           # two riders in different chunks, pass/fail
#   game/tests/oran_net_loopback.sh bench     # 8 riders spread over the map, prints measurements
#
# The first rider picks oran_park in the lobby; the second (16 km of map away
# from being a neighbour) gets the map too; each must be shown traffic and
# pedestrians of its OWN 3 x 3 chunks and none of the other's.
# Needs res://assets/sim/oran_park.simmap.json (+ .rgc):
#   godot --headless --path game -s res://sim/export_sim_bundle.gd -- --map=oran_park
# Exit code 0 = every check passed (or SKIP without the bundle). Logs: build/oran_net/.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/../.." && pwd)"
GAME_DIR="${ROOT}/game"
GODOT="${GODOT:-${ROOT}/tools/godot}"
# Private saves and config; no rumble (scripts/lib/safe_env.sh).
# shellcheck source=scripts/lib/safe_env.sh
source "${ROOT}/scripts/lib/safe_env.sh"
MODE="${1:-test}"
OUT="${ROOT}/build/oran_net"
rm -rf "${OUT}"; mkdir -p "${OUT}/state"

if [[ ! -f "${GAME_DIR}/assets/sim/oran_park.simmap.json" ]]; then
    echo "SKIP  no game/assets/sim/oran_park.simmap.json (export the bundle first)"
    exit 0
fi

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
    --state-dir="${OUT}/state" --stats-interval-s=1 --quit-after-s=120 --name=OranShed \
    --map-select=first_player --map=oran_park --lobby-grace-s=2 > "${SERVER_LOG}" 2>&1 &
SERVER_PID=$!
PIDS+=("${SERVER_PID}")
for i in $(seq 1 100); do
    grep -q "evt=server_listening" "${SERVER_LOG}" 2>/dev/null && break
    kill -0 "${SERVER_PID}" 2>/dev/null || { echo "server died:"; cat "${SERVER_LOG}"; exit 2; }
    sleep 0.1
done

client() { # client <tag> <name> <x,z> <run s> [extra args]; sets CLIENT_PID
    local tag="$1" name="$2" at="$3" run="$4"; shift 4
    "${GODOT}" --headless --display-driver headless --audio-driver Dummy --path "${GAME_DIR}" \
        res://tests/oran_net_client.tscn -- --name="${name}" --port="${PORT}" --map=oran_park --at="${at}" --run-s="${run}" "$@" \
        > "${OUT}/${tag}.log" 2>&1 &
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
result() { grep 'evt=RESULT' "${OUT}/$1.log" | tail -1; }
field() { result "$1" | tr ' ' '\n' | grep "^$2=" | head -1 | cut -d= -f2- | tr -d '"'; }
client_ok() { # client_ok <tag> <exit code> <description>
    if [[ "$2" == "0" ]] && grep -q "evt=RESULT.* ok=true" "${OUT}/$1.log"; then
        pass "$3"
    else
        fail "$3 (exit $2): $(grep -o 'failures="[^"]*"' "${OUT}/$1.log" | tail -1)"
        grep -E "ERROR|SCRIPT" -A3 "${OUT}/$1.log" | head -12
    fi
    echo "      $(result "$1" | sed 's/ failures=.*//' | sed 's/^.*evt=RESULT //')"
}
stop_server() {
    : > "${OUT}/state/shutdown.request"
    wait_pid "${SERVER_PID}" 15
}
no_errors() { ! grep -qE 'SCRIPT ERROR|Parse Error|ERROR:' "$1"; }

if [[ "${MODE}" == "bench" ]]; then
    echo "== bench: 8 riders spread over Oran Park, server 127.0.0.1:${PORT}   logs: ${OUT}"
    SPOTS=("0,0" "572,-4100" "-3800,820" "491,6432" "1483,4430" "-6143,-2514" "5274,-5550" "6426,5550")
    pids=()
    for i in 0 1 2 3 4 5 6 7; do
        client "bench-P${i}" "P${i}" "${SPOTS[$i]}" 40 --bench
        pids+=("${CLIENT_PID}")
        [[ "${i}" == "0" ]] && sleep 2.5      # the picker loads the map first
    done
    for p in "${pids[@]}"; do wait_pid "${p}" 70 >/dev/null; done
    echo "      $(grep 'evt=map_selected' "${SERVER_LOG}" | sed 's/^.*evt=map_selected //')"
    grep "evt=stats" "${SERVER_LOG}" | grep " players=8 " | tail -n +9 | awk '
        function val(k,   i, kv) { for (i = 1; i <= NF; i++) { split($i, kv, "="); if (kv[1] == k) return kv[2] } return 0 }
        { n++; tick += val("tick_ms_avg"); if (val("tick_ms_max") > tmax) tmax = val("tick_ms_max");
          cpu += val("cpu_pct"); out += val("wire_out_bps"); npcs = val("npcs_awake"); mem = val("mem_mb"); ch = val("active_chunks") }
        END { if (n == 0) { print "BENCH no samples"; exit }
              printf "BENCH samples=%d players=8 active_chunks=%d npcs_awake=%d tick_ms_avg=%.3f tick_ms_max=%.3f cpu_pct_of_one_core=%.1f wire_out_bps=%.0f out_per_player_bps=%.0f mem_mb=%.0f\n",
                     n, ch, npcs, tick / n, tmax, cpu / n, out / n, out / n / 8, mem }'
    echo "      server RSS: $(awk '/VmRSS/ {printf "%.0f MiB", $2 / 1024} /VmHWM/ {printf " (peak %.0f MiB) ", $2 / 1024}' "/proc/${SERVER_PID}/status" 2>/dev/null)"
    for i in 0 1 2 3 4 5 6 7; do
        echo "      P${i}: $(result "bench-P${i}" | grep -o 'chunk=.*wire_in_bps=[^ ]*' | sed 's/ y_err_max=[^ ]*//; s/ radar=[^ ]*//; s/ bikes=[^ ]*//')"
    done
    stop_server; code=$?
    check "bench: server shut down cleanly (exit ${code})" test "${code}" == "0"
    check "bench: no script errors in the server log" no_errors "${SERVER_LOG}"
    echo "oran_net_loopback bench: ${PASSES} passed, ${FAILS} failed"
    exit $(( FAILS > 0 ? 1 : 0 ))
fi

echo "== Oran Park online, server 127.0.0.1:${PORT}   logs: ${OUT}"
check "server boots in the lobby (no map loaded)" grep -q "evt=lobby_ready" "${SERVER_LOG}"
check "server lists oran_park among its maps" bash -c "grep 'evt=server_listening' '${SERVER_LOG}' | grep -q 'maps=[^ ]*oran_park'"

client ana Ana "150,200" 22 --radius=40; PA=${CLIENT_PID}      # town centre, chunk (8,8)
sleep 3
client bo Bo "491,6432" 18 --radius=40; PB=${CLIENT_PID}       # estate, chunk (8,14): 6 chunks south
wait_pid "${PB}" 40; client_ok bo $? "second rider in the southern estate: map arrives, traffic and pedestrians of its own chunks"
wait_pid "${PA}" 40; client_ok ana $? "first rider in the town centre: picks oran_park, traffic and pedestrians of its own chunks"

check "server logged map_selected for oran_park" grep -q "evt=map_selected.*map=oran_park" "${SERVER_LOG}"
check "server opened the collision subset (line of sight from height fields + buildings)" grep -q "evt=world_collision_ready" "${SERVER_LOG}"
CA="$(field ana chunk)"; CB="$(field bo chunk)"
check "the riders are in different, non-adjacent chunks (${CA} / ${CB})" test "${CA}" != "${CB}"
SHARED="$(comm -12 <(field ana ids | tr ',' '\n' | sort) <(field bo ids | tr ',' '\n' | sort) | grep -c .)"
check "no chunk NPC was shown to both riders (${SHARED} shared ids)" test "${SHARED}" == "0"
check "the server ran two separate bubbles (18 active chunks)" bash -c "grep 'evt=stats' '${SERVER_LOG}' | grep ' players=2 ' | grep -q 'active_chunks=18 '"
LOAD="$(grep 'evt=map_selected' "${SERVER_LOG}" | tr ' ' '\n' | grep '^load_ms=' | cut -d= -f2)"
check "map loaded in under 8 s (${LOAD:-?} ms)" test "${LOAD:-99999}" -lt 8000

stop_server; code=$?
check "server shut down cleanly (exit ${code})" test "${code}" == "0"
check "no script errors in the server log" no_errors "${SERVER_LOG}"
for tag in ana bo; do
    check "no script errors in client ${tag}" no_errors "${OUT}/${tag}.log"
done
echo "oran_net_loopback: ${PASSES} passed, ${FAILS} failed"
exit $(( FAILS > 0 ? 1 : 0 ))
